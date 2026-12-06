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

fn semantic_exit_annotation(command_text: []const u8, exit_code: i64, stderr_text: []const u8) ?[]const u8 {
    if (exit_code == 0) return null;

    var buffer: [max_joined_command_bytes]u8 = undefined;
    for (analysisTails(joinLineContinuations(command_text, &buffer))) |analysis| {
        if (exitAnnotationFor(analysis, exit_code, stderr_text)) |note| return note;
    }
    return null;
}

fn exitAnnotationFor(analysis: []const u8, exit_code: i64, stderr_text: []const u8) ?[]const u8 {
    const terminal = command_classification.terminal_exit_segment(analysis) orelse return null;
    var buffer: [max_joined_command_bytes]u8 = undefined;
    const base = command_classification.base_command_token(joinLineContinuations(terminal, &buffer)) orelse return null;

    if (is_pattern_matcher(base)) {
        return if (exit_code == 1) "note: no matches found" else null;
    }
    if (std.mem.eql(u8, base, "find")) {
        if (exit_code != 1 or !looks_like_find_access_issue(stderr_text)) return null;
        return "note: some paths could not be read";
    }
    if (std.mem.eql(u8, base, "diff") or std.mem.eql(u8, base, "cmp")) {
        return if (exit_code == 1) "note: compared files differ" else null;
    }
    if (std.mem.eql(u8, base, "test") or std.mem.eql(u8, base, "[")) {
        return if (exit_code == 1) "note: condition evaluated false" else null;
    }
    return null;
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

fn looks_like_find_access_issue(stderr_text: []const u8) bool {
    return contains_ascii_ignore_case(stderr_text, "permission denied") or
        contains_ascii_ignore_case(stderr_text, "operation not permitted");
}

fn contains_ascii_ignore_case(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (haystack.len < needle.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (ascii_eql_ignore_case(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

fn ascii_eql_ignore_case(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |left, right| {
        if (std.ascii.toLower(left) != std.ascii.toLower(right)) return false;
    }
    return true;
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

test "command risk note detects git hard reset" {
    try std.testing.expectEqualStrings("note: command may discard version-control state", command_risk_note_for("git reset --hard").?);
}

test "command safer alternative explains risky commands" {
    try std.testing.expectEqualStrings("safer: inspect git status first and revert only the intended files", command_safer_alternative_for("git reset --hard").?);
    try std.testing.expectEqualStrings("safer: inspect targets first", command_safer_alternative_for("rm -rf /tmp/x").?);
}

test "command safer alternative maps shell inspection to dedicated tools" {
    try std.testing.expectEqualStrings("safer: use read_file for file inspection", command_safer_alternative_for("cat src/main.zig").?);
    try std.testing.expectEqualStrings("safer: use glob_files for discovery", command_safer_alternative_for("ls src").?);
    try std.testing.expectEqualStrings("safer: use grep_files for exact local search", command_safer_alternative_for("rg needle src").?);
    try std.testing.expectEqualStrings("safer: use glob_files for discovery", command_safer_alternative_for("find src -name '*.zig'").?);
}

test "command safer alternative stays conservative for compound commands" {
    try std.testing.expect(command_safer_alternative_for("cat src/main.zig | wc -l") == null);
    try std.testing.expect(command_safer_alternative_for("git status") == null);
}

test "command risk note stays narrow for ordinary git operations" {
    try std.testing.expect(command_risk_note_for("git status") == null);
    try std.testing.expect(command_risk_note_for("git log --oneline") == null);
    try std.testing.expect(command_risk_note_for("git commit --no-verify -m ok") == null);
}

test "command risk note detects forceful removal" {
    try std.testing.expectEqualStrings("note: command may remove files forcefully", command_risk_note_for("rm -rf /tmp/x").?);
}

test "command risk note detects direct destructive effects only" {
    for ([_][]const u8{
        "rm scratch.txt",
        "rmdir generated",
        "unlink stale-link",
        "shred secret.txt",
        "git clean -fd",
        "git rm tracked.txt",
        "/bin/rm scratch.txt",
        "/usr/bin/git clean -fd",
        "git -C nested clean -fd",
        "git --git-dir=.git rm tracked.txt",
    }) |command| {
        try std.testing.expectEqual(
            DestructiveEffect.remove_files,
            destructive_effect_for(command).?,
        );
        try std.testing.expectEqualStrings(
            "note: command may remove files forcefully",
            command_risk_note_for(command).?,
        );
    }

    try std.testing.expect(command_risk_note_for("git clean --dry-run") == null);
    try std.testing.expect(command_risk_note_for("git clean -nd") == null);
    try std.testing.expect(command_risk_note_for("git clean -nfeignored") == null);
    try std.testing.expect(command_risk_note_for("git -C nested clean --dry-run") == null);
    try std.testing.expect(command_risk_note_for("git rm --dry-run tracked.txt") == null);
    try std.testing.expect(command_risk_note_for("git rm -n -- tracked.txt") == null);
    try std.testing.expect(command_risk_note_for("git rm --help") == null);
    try std.testing.expect(command_risk_note_for("git clean --help") == null);
    try std.testing.expect(command_risk_note_for("git clean -h") == null);
    try std.testing.expect(command_risk_note_for("git clean -hf") == null);
    try std.testing.expect(command_risk_note_for("git clean -fh") == null);
    try std.testing.expect(command_risk_note_for("git rm -h tracked.txt") == null);
    try std.testing.expect(command_risk_note_for("git rm -hf tracked.txt") == null);
    try std.testing.expect(command_risk_note_for("git reset -h --hard") == null);
    try std.testing.expect(command_risk_note_for("git reset -hq --hard") == null);
    try std.testing.expect(command_risk_note_for("git -C clean status") == null);
    try std.testing.expect(command_risk_note_for("git --unknown clean -fd") == null);
    try std.testing.expect(command_risk_note_for("rtk rm -rf generated") == null);
    try std.testing.expectEqual(
        DestructiveEffect.remove_files,
        destructive_effect_for("git rm -- -n").?,
    );
    try std.testing.expectEqual(
        DestructiveEffect.remove_files,
        destructive_effect_for("git clean -f -- -n").?,
    );
    for ([_][]const u8{
        "git clean -f -e --dry-run",
        "git clean -f --exclude --dry-run",
        "git clean -f -e-n",
        "git clean -fe-n",
        "git clean -f --exclude=--dry-run",
        "git clean -f -ehelp",
        "git clean -f -fehelp",
    }) |command| {
        try std.testing.expectEqual(
            DestructiveEffect.remove_files,
            destructive_effect_for(command).?,
        );
    }
    try std.testing.expectEqual(
        DestructiveEffect.discard_version_control_state,
        destructive_effect_for("git reset --hard HEAD~1").?,
    );
}

test "command destructive effect leaves unsupported and targetless removal unresolved" {
    for ([_][]const u8{
        "rm",
        "rm -f",
        "rm --help",
        "rm --version",
        "rm # no target",
        "rm -- # no target",
        "rmdir --verbose",
        "unlink --help",
        "shred -n 3",
        "git rm # no target",
        "git rm -- # no target",
        "git reset # --hard",
        "rm -f; printf ok",
        "git rm --dry-run; printf ok",
        "rm -f < input.txt",
        "rm victim > output.txt",
        "printf ok # harmless; rm victim",
        "cat <<EOF\nrm victim\nEOF",
    }) |command| {
        try std.testing.expect(command_risk_note_for(command) == null);
    }

    try std.testing.expectEqual(
        DestructiveEffect.remove_files,
        destructive_effect_for("rm -- -n").?,
    );
    try std.testing.expectEqual(
        DestructiveEffect.remove_files,
        destructive_effect_for("git clean -f # --dry-run").?,
    );
    try std.testing.expectEqual(
        DestructiveEffect.remove_files,
        destructive_effect_for("printf ok # ignored; rm first\nrm second").?,
    );
    try std.testing.expectEqual(
        DestructiveEffect.remove_files,
        destructive_effect_for("printf foo\\ #bar; rm victim").?,
    );
    try std.testing.expectEqual(
        DestructiveEffect.remove_files,
        destructive_effect_for("printf foo\\;#bar; rm victim").?,
    );
    try std.testing.expectEqual(
        DestructiveEffect.remove_files,
        destructive_effect_for("printf foo\\" ++ "\n#bar; rm victim").?,
    );
    try std.testing.expect(
        destructive_effect_for("printf \\" ++ "\n# comment; rm ignored") == null,
    );
    try std.testing.expectEqual(
        DestructiveEffect.discard_version_control_state,
        destructive_effect_for("git reset --hard; printf ok").?,
    );
    try std.testing.expectEqual(
        DestructiveEffect.remove_files,
        destructive_effect_for("rm victim; printf ok").?,
    );
}

test "command risk note detects privilege-wrapped removal" {
    try std.testing.expectEqualStrings("note: command may remove files forcefully", command_risk_note_for("sudo rm -rf /tmp").?);
    try std.testing.expectEqualStrings("note: command may remove files forcefully", command_risk_note_for("doas rm -rf /tmp").?);
}

test "command risk note detects privilege-wrapped git reset" {
    try std.testing.expectEqualStrings("note: command may discard version-control state", command_risk_note_for("sudo git reset --hard").?);
}

test "command risk note sees past quoted and escaped assignment values" {
    for ([_][]const u8{
        "CI='x ls' rm -rf /tmp/x",
        "CI=\"x ls\" rm -rf /tmp/x",
        "CI=x\\ ls rm -rf /tmp/x",
        "env CI=x\\ ls rm -rf /tmp/x",
        "sudo CI='x ls' rm -rf /tmp/x",
    }) |command| {
        try std.testing.expectEqualStrings("note: command may remove files forcefully", command_risk_note_for(command).?);
        try std.testing.expectEqualStrings("safer: inspect targets first", command_safer_alternative_for(command).?);
    }
    try std.testing.expectEqualStrings("note: command may discard version-control state", command_risk_note_for("CI='x ls' git reset --hard").?);
    try std.testing.expect(command_risk_note_for("CI='x ls rm -rf /tmp/x") == null);
}

test "command risk note sees past substitutions in safe assignment values" {
    for ([_][]const u8{
        "CI=$(echo a b) rm -rf /tmp/x",
        "CI=\"$(echo a b)\" rm -rf /tmp/x",
        "CI=${X:-a b} rm -rf /tmp/x",
        "CI=`echo a b` rm -rf /tmp/x",
        "env CI=$(echo a b) rm -rf /tmp/x",
    }) |command| {
        try std.testing.expectEqualStrings("note: command may remove files forcefully", command_risk_note_for(command).?);
        try std.testing.expectEqualStrings("safer: inspect targets first", command_safer_alternative_for(command).?);
    }
    try std.testing.expect(command_risk_note_for("X=$(date +%s) rm -rf /tmp/x") == null);
    try std.testing.expectEqualStrings(
        "note: command may remove files forcefully",
        command_risk_note_for("CI=$(echo a\n# 1) step\necho b) rm -rf /tmp/x").?,
    );
}

test "command risk note reads a carriage return as part of a word" {
    for ([_][]const u8{
        "CI=$(echo a\r# ) rm -rf /tmp/x",
        "printf a\r#x; rm -rf /tmp/x",
    }) |command| {
        try std.testing.expectEqualStrings("note: command may remove files forcefully", command_risk_note_for(command).?);
        try std.testing.expectEqualStrings("safer: inspect targets first", command_safer_alternative_for(command).?);
    }
    try std.testing.expect(command_risk_note_for("printf a\r\n# x; rm -rf /tmp/x") == null);
}

test "command risk note keeps a carriage return inside a top-level word" {
    for ([_][]const u8{
        "\r#x; rm -rf /tmp/x",
        "rm -rf \r# /tmp/x",
        "rm -rf \r--help /tmp/x",
        "git clean -fd \r--dry-run .",
        "CI=a\r#b rm -rf /tmp/x",
        "CI=$(echo a)\r#b rm -rf /tmp/x",
        "sudo CI=a\r#b rm -rf /tmp/x",
    }) |command| {
        try std.testing.expectEqualStrings("note: command may remove files forcefully", command_risk_note_for(command).?);
    }
    try std.testing.expect(command_risk_note_for("CI=x\rrm -rf /tmp/x") == null);
}

test "command risk note sees a removal after an unspaced operator" {
    for ([_][]const u8{
        "CI=a;rm -rf /tmp/x",
        "CI=a&rm -rf /tmp/x",
        "CI=a\r;rm -rf /tmp/x",
        "CI=a\r&&rm -rf /tmp/x",
        "CI=a\r|rm -rf /tmp/x",
        "env CI=a\r;rm -rf /tmp/x",
        "nice -n 5\r;rm -rf /tmp/x",
        "stdbuf -oL\r;rm -rf /tmp/x",
    }) |command| {
        try std.testing.expectEqualStrings("note: command may remove files forcefully", command_risk_note_for(command).?);
    }
    try std.testing.expectEqualStrings("note: command may remove files forcefully", command_risk_note_for("CI=a>out rm -rf /tmp/x").?);
}

test "command risk note sees a removal after a redirection in a skipped word" {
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
        try std.testing.expectEqualStrings("note: command may remove files forcefully", command_risk_note_for(command).?);
        try std.testing.expectEqualStrings("safer: inspect targets first", command_safer_alternative_for(command).?);
    }
    try std.testing.expectEqualStrings("note: command may discard version-control state", command_risk_note_for("CI=a>&2 git reset --hard").?);
    try std.testing.expectEqualStrings("note: compared files differ", semantic_exit_annotation("CI=a>&2 diff a b", 1, "").?);
}

test "command notes skip a command after a syntax error next to a redirection" {
    for ([_][]const u8{ "CI=a)>out rm -rf /tmp/x", "CI=a>; rm -rf /tmp/x", "CI=a<; rm -rf /tmp/x" }) |command| {
        try std.testing.expect(command_risk_note_for(command) == null);
        try std.testing.expect(command_safer_alternative_for(command) == null);
    }
    try std.testing.expect(semantic_exit_annotation("CI=a)>out diff a b", 1, "") == null);
    try std.testing.expect(semantic_exit_annotation("CI=a>) grep foo", 1, "") == null);
}

test "command notes skip a command after a two-byte redirection with no target" {
    for ([_][]const u8{
        "CI=a>&; rm -rf /tmp/x",
        "CI=a<&; rm -rf /tmp/x",
        "CI=a>|; rm -rf /tmp/x",
        "CI=a>&& rm -rf /tmp/x",
        "CI=a>&&>out rm -rf /tmp/x",
        "env CI=a>&; rm -rf /tmp/x",
        "nice -5>&; rm -rf /tmp/x",
        "stdbuf -oL>&; rm -rf /tmp/x",
    }) |command| {
        try std.testing.expect(command_risk_note_for(command) == null);
        try std.testing.expect(command_safer_alternative_for(command) == null);
    }
    for ([_][]const u8{ "CI=a>&; grep foo", "CI=a<&; grep foo", "CI=a>|; grep foo", "CI=a>; grep foo", "CI=a>&&>out diff a b" }) |command| {
        try std.testing.expect(semantic_exit_annotation(command, 1, "") == null);
    }
    try std.testing.expectEqualStrings("note: command may remove files forcefully", command_risk_note_for("CI=a>&2; rm -rf /tmp/x").?);
}

test "command notes skip a command after a redirection the shell rejects, and keep a pipe split by a newline" {
    for ([_][]const u8{
        "CI=a>&\nrm -rf /tmp/x",
        "CI=a>\nrm -rf /tmp/x",
        "CI=a>&>out rm -rf /tmp/x",
        "CI=a>>>out rm -rf /tmp/x",
        "CI=a><out rm -rf /tmp/x",
    }) |command| {
        try std.testing.expect(command_risk_note_for(command) == null);
    }
    for ([_][]const u8{ "grep foo >", "diff a b ># comment\ngrep foo", "diff a b >); grep foo", "CI=a>\n grep foo" }) |command| {
        try std.testing.expect(semantic_exit_annotation(command, 1, "") == null);
    }
    try std.testing.expectEqualStrings("note: no matches found", semantic_exit_annotation("diff a b |\ngrep foo", 1, "").?);
}

test "command notes skip a command after a redirection that a comment, the end, or <<- leaves without a target" {
    for ([_][]const u8{
        "CI=a>#note\nrm -rf /tmp/x",
        "CI=a>&#note\nrm -rf /tmp/x",
        "CI=a>#note rm -rf /tmp/x",
        "CI=a<<-; rm -rf /tmp/x",
        "CI=a<<-\nrm -rf /tmp/x",
        "CI=a<<->out rm -rf /tmp/x",
    }) |command| {
        try std.testing.expect(command_risk_note_for(command) == null);
    }
    for ([_][]const u8{
        "CI=a>#note\ngrep foo",
        "diff a b <<-; grep foo",
        "grep foo <<-",
        "diff a b <<-# note\ngrep foo",
        "diff a b <<-); grep foo",
    }) |command| {
        try std.testing.expect(semantic_exit_annotation(command, 1, "") == null);
    }
    for ([_][]const u8{ "CI=a>\\#note rm -rf /tmp/x", "CI=a>\"#note\" rm -rf /tmp/x" }) |command| {
        try std.testing.expectEqualStrings("note: command may remove files forcefully", command_risk_note_for(command).?);
    }
}

test "command notes read nice's and stdbuf's arguments past their redirections" {
    for ([_][]const u8{
        "nice -n > out rm -rf /tmp/x",
        "nice -n < /dev/null rm -rf /tmp/x",
        "nice -n 2> out rm -rf /tmp/x",
        "nice -n 5> out rm -rf /tmp/x",
        "nice -n 2>& 1 rm -rf /tmp/x",
        "nice -n &> out rm -rf /tmp/x",
        "stdbuf -o> out rm -rf /tmp/x",
    }) |command| {
        std.testing.expect(command_risk_note_for(command) == null) catch |err| {
            std.debug.print("command: {s}\n", .{command});
            return err;
        };
    }
    for ([_][]const u8{ "nice -n > out grep foo", "nice -n 2> out grep foo", "nice -n 5> out grep foo", "nice -n 2>& 1 grep foo", "nice -n &> out grep foo", "stdbuf -o> out grep foo" }) |command| {
        try std.testing.expect(semantic_exit_annotation(command, 1, "") == null);
    }
    for ([_][]const u8{ "nice -n > out 5 rm -rf /tmp/x", "nice -5> out rm -rf /tmp/x", "stdbuf -o L rm -rf /tmp/x" }) |command| {
        try std.testing.expectEqualStrings("note: command may remove files forcefully", command_risk_note_for(command).?);
    }
    try std.testing.expectEqualStrings("note: no matches found", semantic_exit_annotation("nice -n > out 5 grep foo", 1, "").?);
}

test "command notes read two or more digits before a redirection as an argument, as dash does" {
    for ([_][]const u8{
        "nice -n 10>/dev/null rm -rf /tmp/x",
        "stdbuf -o 10>/dev/null rm -rf /tmp/x",
        "timeout 10>/dev/null rm -rf /tmp/x",
    }) |command| {
        const note = command_risk_note_for(command) orelse {
            std.debug.print("command: {s}\n", .{command});
            return error.TestExpectedNote;
        };
        try std.testing.expectEqualStrings("note: command may remove files forcefully", note);
    }
    try std.testing.expectEqualStrings("note: no matches found", semantic_exit_annotation("nice -n 10>/dev/null grep foo", 1, "").?);
}

test "command notes read two or more digits before a redirection as bash does too" {
    const commands = [_][]const u8{
        "nice -n 5 10>/dev/null ",
        "nice 10>/dev/null ",
        "nice 10>/dev/null -n 5 ",
        "nice -n 10>/dev/null 5 ",
        "stdbuf -oL 10>/dev/null ",
        "stdbuf -o 10>/dev/null L ",
        "timeout 10>/dev/null 5 ",
        "env 10>/dev/null CI=1 ",
    };
    inline for (commands) |prefix| {
        const removal = prefix ++ "rm -rf /tmp/x";
        std.testing.expectEqualStrings("note: command may remove files forcefully", command_risk_note_for(removal) orelse "none") catch |err| {
            std.debug.print("command: {s}\n", .{removal});
            return err;
        };
        try std.testing.expectEqualStrings("safer: inspect targets first", command_safer_alternative_for(removal).?);
        const grep = prefix ++ "grep foo";
        std.testing.expectEqualStrings("note: no matches found", semantic_exit_annotation(grep, 1, "") orelse "none") catch |err| {
            std.debug.print("command: {s}\n", .{grep});
            return err;
        };
    }
    try std.testing.expectEqualStrings("note: command may remove files forcefully", command_risk_note_for("CI=$(echo 1) timeout 1\\\n0>/dev/null rm -rf /tmp/x").?);
    try std.testing.expectEqualStrings("note: no matches found", semantic_exit_annotation("timeout 1\\\n0>/dev/null grep $HOME", 1, "").?);
    try std.testing.expect(command_risk_note_for("nice -n 2>/dev/null rm -rf /tmp/x") == null);
}

test "command notes read the program after env's assignment or timeout's duration and their redirections" {
    const commands = [_][]const u8{
        "env CI=1 >/dev/null ",
        "env CI=1 2>&1 ",
        "timeout 5 >/dev/null ",
        "timeout 5 2>/dev/null ",
        "env C\\\nI=1 ",
        "env CI=1 10>/dev/null ",
        "timeout 5 10>/dev/null ",
    };
    inline for (commands) |prefix| {
        const removal = prefix ++ "rm -rf /tmp/x";
        std.testing.expectEqualStrings("note: command may remove files forcefully", command_risk_note_for(removal) orelse "none") catch |err| {
            std.debug.print("command: {s}\n", .{removal});
            return err;
        };
        try std.testing.expectEqualStrings("safer: inspect targets first", command_safer_alternative_for(removal).?);
        const grep = prefix ++ "grep foo";
        std.testing.expectEqualStrings("note: no matches found", semantic_exit_annotation(grep, 1, "") orelse "none") catch |err| {
            std.debug.print("command: {s}\n", .{grep});
            return err;
        };
    }
    try std.testing.expectEqualStrings("note: command may remove files forcefully", command_risk_note_for("CI=$(echo 1) env C\\\nI=1 rm -rf /tmp/x").?);
    try std.testing.expectEqualStrings("note: no matches found", semantic_exit_annotation("env C\\\nI=1 grep $HOME", 1, "").?);
}

test "nice's and stdbuf's arguments end at a newline, a comment, or an operator, so the next command is read" {
    const removal = "note: command may remove files forcefully";
    for ([_][]const u8{
        "nice -n > out\nrm -rf /tmp/x",
        "stdbuf -o\nrm -rf /tmp/x",
        "stdbuf -o> out\nrm -rf /tmp/x",
        "stdbuf -i\nrm -rf /tmp/x",
        "stdbuf -e\nrm -rf /tmp/x",
        "stdbuf --output\nrm -rf /tmp/x",
        "stdbuf -o # -o\nrm -rf /tmp/x",
        "nice -n # c\nrm -rf /tmp/x",
        "nice -n > out; rm -rf /tmp/x",
        "nice -n 2> out; rm -rf /tmp/x",
        "nice -n 2>&1; rm -rf /tmp/x",
        "nice -n &> out; rm -rf /tmp/x",
        "nice -n < /dev/null; rm -rf /tmp/x",
        "nice -n > out || rm -rf /tmp/x",
        "stdbuf -oL > out; rm -rf /tmp/x",
        "stdbuf > out; rm -rf /tmp/x",
        "stdbuf -o L > out; rm -rf /tmp/x",
        "stdbuf -oL > out || rm -rf /tmp/x",
    }) |command| {
        const note = command_risk_note_for(command) orelse {
            std.debug.print("no note for: {s}\n", .{command});
            return error.TestExpectedRiskNote;
        };
        try std.testing.expectEqualStrings(removal, note);
    }
    for ([_][]const u8{ "nice -n > out\ngrep foo", "stdbuf -o\ngrep foo", "stdbuf -o > out\ngrep foo" }) |command| {
        try std.testing.expectEqualStrings("note: no matches found", semantic_exit_annotation(command, 1, "").?);
    }
}

test "command notes read no command in the here-document of a nice or stdbuf redirection" {
    for ([_][]const u8{
        "stdbuf -oL << EOF\nrm -rf /tmp/x\nEOF",
        "stdbuf << EOF\nrm -rf /tmp/x\nEOF",
        "stdbuf -o L << EOF\ngit reset --hard\nEOF",
        "stdbuf -oL <<- EOF\n\trm -rf /tmp/x\nEOF",
        "stdbuf -oL << EOF cat\nrm -rf /tmp/x\nEOF",
        "stdbuf -oL<<EOF cat\nrm -rf /tmp/x\nEOF",
        "nice -n << EOF 5 cat\nrm -rf /tmp/x\nEOF",
    }) |command| {
        std.testing.expect(command_risk_note_for(command) == null) catch |err| {
            std.debug.print("command: {s}\n", .{command});
            return err;
        };
    }
    try std.testing.expectEqualStrings("note: command may remove files forcefully", command_risk_note_for("stdbuf -oL <<< x rm -rf /tmp/x").?);
}

test "command notes read nice's and stdbuf's arguments past line continuations the join leaves" {
    for ([_][]const u8{ "CI=$(echo 1) nice -n 2\\\n> out rm -rf /tmp/x", "CI=$(echo 1) stdbuf -o\\\n> out rm -rf /tmp/x" }) |command| {
        try std.testing.expect(command_risk_note_for(command) == null);
    }
    for ([_][]const u8{ "nice -n 2\\\n> out grep $HOME", "stdbuf -o\\\n> out grep $HOME" }) |command| {
        try std.testing.expect(semantic_exit_annotation(command, 1, "") == null);
    }
    try std.testing.expectEqualStrings("note: command may remove files forcefully", command_risk_note_for("CI=$(echo 1) nice -n\\\n > out 5 rm -rf /tmp/x").?);
}

test "command notes read the next line after nice or stdbuf fails at a newline" {
    for ([_][]const u8{
        "nice -n > out\nMY_SECRET=1 rm -rf /tmp/x",
        "stdbuf -o > out\nMY_SECRET=1 rm -rf /tmp/x",
        "nice -n > out\nenv -u FOO; rm -rf /tmp/x",
        "stdbuf -o > out\ntimeout bad; rm -rf /tmp/x",
    }) |command| {
        std.testing.expectEqualStrings("note: command may remove files forcefully", command_risk_note_for(command) orelse "none") catch |err| {
            std.debug.print("command: {s}\n", .{command});
            return err;
        };
    }
}

test "command notes find a here-document after a quote that a substitution or $'...' holds" {
    for ([_][]const u8{
        "stdbuf -o \"$(echo '\"')\"<<EOF\nrm -rf /tmp/x\nEOF",
        "nice -n \"$(echo '\"')\"<<EOF\nrm -rf /tmp/x\nEOF",
        "stdbuf -o $'\\''<<EOF\nrm -rf /tmp/x\nEOF",
        "nice -n $'\\''<<EOF\nrm -rf /tmp/x\nEOF",
        "stdbuf -o \"${X:-\"'\"}\"<<EOF\nrm -rf /tmp/x\nEOF",
    }) |command| {
        std.testing.expect(command_risk_note_for(command) == null) catch |err| {
            std.debug.print("command: {s}\n", .{command});
            return err;
        };
    }
    try std.testing.expect(semantic_exit_annotation("stdbuf -o \"$(echo '\"')\"<<grep\nhello\ngrep", 1, "") == null);
    try std.testing.expect(semantic_exit_annotation("cat <<grep\nhello\ngrep", 1, "") == null);
}

test "command notes read past the redirections after nice's own arguments" {
    for ([_][]const u8{
        "nice > out; rm -rf /tmp/x",
        "nice > out\nrm -rf /tmp/x",
        "nice > out rm -rf /tmp/x",
        "nice -5 > out; rm -rf /tmp/x",
        "nice -n 5 > out; rm -rf /tmp/x",
        "nice -n 5 > out rm -rf /tmp/x",
    }) |command| {
        std.testing.expectEqualStrings("note: command may remove files forcefully", command_risk_note_for(command) orelse "none") catch |err| {
            std.debug.print("command: {s}\n", .{command});
            return err;
        };
    }
    try std.testing.expectEqualStrings("note: no matches found", semantic_exit_annotation("nice -n 5 > out grep foo", 1, "").?);
    try std.testing.expectEqualStrings("note: no matches found", semantic_exit_annotation("nice > out grep foo", 1, "").?);
}

test "the exit note skips a here-document's body but reads past a comment" {
    try std.testing.expectEqualStrings("note: no matches found", semantic_exit_annotation("grep foo # <<bar", 1, "").?);
    try std.testing.expectEqualStrings("note: no matches found", semantic_exit_annotation("# <<bar\ngrep foo", 1, "").?);
    for ([_][]const u8{
        "# don't\ncat <<grep\nhello\ngrep",
        "echo ok # it's fine\ncat <<grep\nhello\ngrep",
        "# \"\ncat <<grep\nhello\ngrep",
        "# $(\ncat <<grep\nhello\ngrep",
        "# don't\ncat <<grep\nhello\ngrep\n# won't",
        "CI=1<<grep\nhello\ngrep",
        "env CI=1<<grep\nhello\ngrep",
    }) |command| {
        std.testing.expect(semantic_exit_annotation(command, 1, "") == null) catch |err| {
            std.debug.print("command: {s}\n", .{command});
            return err;
        };
    }
}

test "command notes read no command in the here-document of an assignment" {
    for ([_][]const u8{ "CI=1<<EOF\nrm -rf /tmp/x\nEOF", "env CI=1<<EOF\nrm -rf /tmp/x\nEOF" }) |command| {
        std.testing.expect(command_risk_note_for(command) == null) catch |err| {
            std.debug.print("command: {s}\n", .{command});
            return err;
        };
    }
}

test "command notes read no command in the here-document of an assignment in an su -c script" {
    for ([_][]const u8{
        "su -c 'CI=1<<EOF\nrm -rf /tmp/x\nEOF'",
        "su -c \"CI=1<<EOF\nrm -rf /tmp/x\nEOF\"",
        "su -c 'CI=1 A=2<<-EOF\nrm -rf /tmp/x\nEOF'",
        "su -c 'sudo CI=1<<EOF\nrm -rf /tmp/x\nEOF'",
        "su -c 'doas CI=1<<EOF\nrm -rf /tmp/x\nEOF'",
    }) |command| {
        std.testing.expect(command_risk_note_for(command) == null) catch |err| {
            std.debug.print("command: {s}\n", .{command});
            return err;
        };
    }
    for ([_][]const u8{
        "su -c 'CI=1 rm -rf /tmp/x'",
        "su -c 'sudo CI=1 rm -rf /tmp/x'",
        "su -c 'CI=1<<<word rm -rf /tmp/x'",
    }) |command| {
        std.testing.expectEqualStrings("note: command may remove files forcefully", command_risk_note_for(command) orelse "none") catch |err| {
            std.debug.print("command: {s}\n", .{command});
            return err;
        };
    }
}

test "an su -c script's first command ends with its first line, and a here-document after it is data" {
    for ([_][]const u8{
        "su -c 'sudo -n<<EOF\nrm -rf /tmp/x\nEOF'",
        "su -c 'sudo -u root<<EOF\nrm -rf /tmp/x\nEOF'",
        "su -c 'sudo -u\nroot rm -rf /tmp/x'",
        "su -c 'git reset -q<<EOF\n--hard\nEOF'",
        "su -c 'git reset\n--hard'",
        "su -c 'rm -rf<<EOF\nfoo\nEOF'",
        "su -c 'rm -rf\nfoo'",
        "su -c \"su -c\n'rm -rf /tmp/x'\"",
        "su -c 'sudo -u # root\nroot rm -rf /tmp/x'",
    }) |command| {
        std.testing.expect(command_risk_note_for(command) == null) catch |err| {
            std.debug.print("command: {s}\n", .{command});
            return err;
        };
    }
    for ([_][]const u8{
        "su -c 'rm -rf \"/tmp/a\nb\"'",
        "su -c 'sudo -u root rm -rf /tmp/x\necho done'",
        "su -c 'sudo -u \\\nroot rm -rf /tmp/x'",
    }) |command| {
        std.testing.expectEqualStrings("note: command may remove files forcefully", command_risk_note_for(command) orelse "none") catch |err| {
            std.debug.print("command: {s}\n", .{command});
            return err;
        };
    }
    try std.testing.expectEqualStrings("note: command may discard version-control state", command_risk_note_for("su -c 'git reset --hard\necho done'").?);
}

test "an su -c script's first command starts past blank lines and comments, and ends at a comment, an operator, or a word that never closes" {
    const removal = "note: command may remove files forcefully";
    const discard = "note: command may discard version-control state";
    for ([_][2][]const u8{
        .{ "su -c '\nrm -rf /tmp/x'", removal },
        .{ "su -c '   \nrm -rf /tmp/x'", removal },
        .{ "su -c '# note\nrm -rf /tmp/x'", removal },
        .{ "su -c '\n\ngit reset --hard'", discard },
    }) |case| {
        std.testing.expectEqualStrings(case[1], command_risk_note_for(case[0]) orelse "none") catch |err| {
            std.debug.print("command: {s}\n", .{case[0]});
            return err;
        };
    }
    for ([_][]const u8{
        "su -c 'sudo -u # rm -rf /tmp/x'",
        "su -c 'sudo -u # rm -rf /tmp/x\necho ok'",
        "su -c 'doas -u # rm -rf /tmp/x'",
        "su -c \"su # -c 'rm -rf /tmp/x'\"",
        "su -c 'rm -rf; foo'",
        "su -c 'rm -rf | cat'",
        "su -c \"su -x; -c 'rm -rf /tmp/x'\"",
        "su -c 'git reset <(echo 1)\n--hard'",
        "su -c 'su -x <(echo 1)\n-c \"rm -rf /tmp/x\"'",
        "su -c 'git reset >\n--hard'",
        "su -c 'git reset >#note\n--hard'",
        "su -c 'sudo -u >\nrm -rf /tmp/x'",
        "su -c 'sudo -u >;\nrm -rf /tmp/x'",
        "su -c \"git reset '\n--hard\"",
        "su -c \"sudo -u '\nrm -rf /tmp/x\"",
    }) |command| {
        std.testing.expect(command_risk_note_for(command) == null) catch |err| {
            std.debug.print("command: {s}\n", .{command});
            return err;
        };
    }
    var deep: [192]u8 = undefined;
    var len: usize = 0;
    for ("su -c 'git reset ") |byte| {
        deep[len] = byte;
        len += 1;
    }
    for (0..35) |_| {
        deep[len] = '$';
        deep[len + 1] = '(';
        len += 2;
    }
    for ("\n--hard'") |byte| {
        deep[len] = byte;
        len += 1;
    }
    try std.testing.expect(command_risk_note_for(deep[0..len]) == null);
}

test "an su -c script's first command keeps an &> redirection, a process substitution in a word or as a target, and a backslash at its end" {
    const removal = "note: command may remove files forcefully";
    const discard = "note: command may discard version-control state";
    for ([_][2][]const u8{
        .{ "su -c 'rm -rf &>/dev/null /tmp/x'", removal },
        .{ "su -c 'rm -rf &>>/dev/null /tmp/x'", removal },
        .{ "su -c 'git reset &>/dev/null --hard'", discard },
        .{ "su -c 'git reset &> /dev/null --hard'", discard },
        .{ "su -c 'git reset &>>/dev/null --hard'", discard },
        .{ "su -c 'git reset &\\\n>/dev/null --hard'", discard },
        .{ "su -c 'sudo --prompt=<(pwd) rm -rf /tmp/x'", removal },
        .{ "su -c 'sudo -p x<(pwd) rm -rf /tmp/x'", removal },
        .{ "su -c 'sudo -p <(pwd)a<(pwd) rm -rf /tmp/x'", removal },
        .{ "su -c 'sudo -p a<(pwd)#2 rm -rf /tmp/x'", removal },
        .{ "su -c 'rm -rf a<(echo 1)'", removal },
        .{ "su -c 'git reset --hard a<(echo 1)'", discard },
        .{ "su -c 'rm -rf > >(cat) /tmp/x'", removal },
        .{ "su -c 'git reset > >(cat) --hard'", discard },
        .{ "su -c 'git reset < <(echo 1) --hard'", discard },
        .{ "su -c 'git reset 2> >(cat) --hard'", discard },
        .{ "su -c 'rm -rf /tmp/x \\'", removal },
        .{ "su -c 'git reset --hard \\'", discard },
        .{ "su -c 'rm -rf /tmp/x > \\'", removal },
        .{ "su -c 'rm -rf /tmp/x >\\'", removal },
        .{ "su -c 'rm -rf /tmp/x &> \\'", removal },
        .{ "su -c 'git reset --hard > \\'", discard },
        .{ "su -c 'git reset --hard &>\\'", discard },
        .{ "su -c 'git reset &><(echo 1) --hard'", discard },
    }) |case| {
        std.testing.expectEqualStrings(case[1], command_risk_note_for(case[0]) orelse "none") catch |err| {
            std.debug.print("command: {s}\n", .{case[0]});
            return err;
        };
    }
    for ([_][]const u8{
        "su -c 'rm -rf & foo'",
        "su -c 'rm -rf && foo'",
        "su -c 'git reset &>(cat) --hard'",
        "su -c 'git reset &>>(cat) --hard'",
        "su -c 'git reset <>(cat) --hard'",
        "su -c 'git reset &>(echo 1\n) --hard'",
        "su -c 'rm -rf <>(cat) /tmp/x'",
    }) |command| {
        std.testing.expect(command_risk_note_for(command) == null) catch |err| {
            std.debug.print("command: {s}\n", .{command});
            return err;
        };
    }
}

test "timeout's and env's arguments end at a newline" {
    try std.testing.expect(command_risk_note_for("timeout\n5 rm -rf /tmp/x") == null);
    try std.testing.expect(semantic_exit_annotation("timeout\n5 grep foo", 1, "") == null);
    for ([_][]const u8{
        "timeout\nrm -rf /tmp/x",
        "timeout 5\nrm -rf /tmp/x",
        "env\nCI=1 rm -rf /tmp/x",
    }) |command| {
        std.testing.expectEqualStrings("note: command may remove files forcefully", command_risk_note_for(command) orelse "none") catch |err| {
            std.debug.print("command: {s}\n", .{command});
            return err;
        };
    }
    try std.testing.expectEqualStrings("note: no matches found", semantic_exit_annotation("env\nCI=1 grep foo", 1, "").?);
    try std.testing.expectEqualStrings("note: no matches found", semantic_exit_annotation("timeout 5 grep foo", 1, "").?);
}

test "command notes read the prefixes of each line" {
    for ([_][]const u8{
        "nice -n > out\nnice -n > out2\nrm -rf /tmp/x",
        "nice -n > out\nnice rm -rf /tmp/x",
        "stdbuf -o > out\nstdbuf -oL rm -rf /tmp/x",
        "CI=1\nnice rm -rf /tmp/x",
        "CI=1\nstdbuf -oL rm -rf /tmp/x",
        "CI=1\ntimeout 5 rm -rf /tmp/x",
        "CI=1\nnohup rm -rf /tmp/x",
        "CI=1\nenv NODE_ENV=prod rm -rf /tmp/x",
        "CI=1\nnice -n > out\nrm -rf /tmp/x",
        "nice\nstdbuf -oL rm -rf /tmp/x",
    }) |command| {
        std.testing.expectEqualStrings("note: command may remove files forcefully", command_risk_note_for(command) orelse "none") catch |err| {
            std.debug.print("command: {s}\n", .{command});
            return err;
        };
    }
    try std.testing.expectEqualStrings("note: no matches found", semantic_exit_annotation("CI=1\nnice grep foo", 1, "").?);
}

test "command notes read the word after a redirection and its blanks as the target" {
    for ([_][]const u8{
        "CI=a> #note\nrm -rf /tmp/x",
        "CI=a>& #note\nrm -rf /tmp/x",
        "CI=a<<- #note\nrm -rf /tmp/x",
        "CI=a<<- ; rm -rf /tmp/x",
        "CI=a<<- \nrm -rf /tmp/x",
        "CI=a> ; rm -rf /tmp/x",
        "CI=a> \nrm -rf /tmp/x",
        "CI=a> rm -rf /tmp/x",
    }) |command| {
        try std.testing.expect(command_risk_note_for(command) == null);
    }
    try std.testing.expectEqualStrings("note: command may remove files forcefully", command_risk_note_for("CI=a> out rm -rf /tmp/x").?);
    for ([_][]const u8{ "CI=a> #note\ngrep foo", "CI=a> \ngrep foo", "CI=a<<- \ngrep foo", "CI=a> grep foo", "diff a b > ; grep foo", "grep foo > " }) |command| {
        try std.testing.expect(semantic_exit_annotation(command, 1, "") == null);
    }
}

test "command risk note sees a removal after a skipped word with a substitution" {
    for ([_][]const u8{
        "CI=$(echo a); rm -rf /tmp/x",
        "CI=$(echo a);rm -rf /tmp/x",
        "CI=$(echo a)&&rm -rf /tmp/x",
        "CI=$(echo a)|rm -rf /tmp/x",
        "CI=${X:-a}; rm -rf /tmp/x",
        "CI=`echo a`; rm -rf /tmp/x",
        "CI=a>out; rm -rf /tmp/x",
        "env CI=$(echo a); rm -rf /tmp/x",
        "CI=$(echo a) CI=2;rm -rf /tmp/x",
    }) |command| {
        try std.testing.expectEqualStrings("note: command may remove files forcefully", command_risk_note_for(command).?);
    }
    try std.testing.expectEqualStrings("note: command may discard version-control state", command_risk_note_for("CI=$(echo a); git reset --hard").?);
}

test "command risk note sees a removal after quoted nice and stdbuf arguments" {
    for ([_][]const u8{ "nice -n '5 6';rm -rf /tmp/x", "nice -5' ';rm -rf /tmp/x", "stdbuf -o'L ';rm -rf /tmp/x" }) |command| {
        try std.testing.expectEqualStrings("note: command may remove files forcefully", command_risk_note_for(command).?);
    }
}

test "command risk note detects quoted su command payload" {
    try std.testing.expectEqualStrings("note: command may remove files forcefully", command_risk_note_for("su -c 'rm -rf /tmp'").?);
    try std.testing.expectEqualStrings("note: command may discard version-control state", command_risk_note_for("su -c \"git reset --hard\"").?);
    try std.testing.expectEqualStrings("note: command may remove files forcefully", command_risk_note_for("su root -c 'rm -rf /tmp'").?);
}

test "command risk note fails closed for malformed su command payload" {
    try std.testing.expect(command_risk_note_for("su -c 'rm -rf /tmp") == null);
    try std.testing.expect(command_risk_note_for("su -c \"git reset --hard") == null);
}

test "command risk note detects process-control wrapped removal" {
    try std.testing.expect(command_risk_note_for("nice rm -rf /tmp") != null);
}

test "command risk note detects timeout wrapped git reset" {
    try std.testing.expect(command_risk_note_for("timeout 5 git reset --hard") != null);
}

test "command risk note detects safe env wrapped git reset" {
    try std.testing.expect(command_risk_note_for("env NODE_ENV=prod git reset --hard") != null);
}

test "command risk note sees removal after unknown env prefix" {
    try std.testing.expectEqualStrings("note: command may remove files forcefully", command_risk_note_for("MY_SECRET=x rm -rf /tmp").?);
}

test "command risk note ignores quoted command text" {
    try std.testing.expect(command_risk_note_for("echo 'rm -rf /tmp'") == null);
}

test "command risk note ignores command text in argument string" {
    try std.testing.expect(command_risk_note_for("git commit -m \"rm -rf /tmp\"") == null);
}

test "command risk note detects command after sequence boundary" {
    try std.testing.expect(command_risk_note_for("echo ok; rm -f scratch") != null);
}

test "semantic annotation explains grep exit one" {
    try std.testing.expectEqualStrings("note: no matches found", semantic_exit_annotation("grep foo bar", 1, "").?);
}

test "semantic annotation sees past substitutions in assignment values" {
    for ([_][]const u8{
        "CI=$(echo a b) grep foo .",
        "CI=\"$(echo a b)\" grep foo .",
        "CI=${X:-a b} grep foo .",
        "CI=`echo a b` grep foo .",
        "env CI=$(echo a b) grep foo .",
    }) |command| {
        try std.testing.expectEqualStrings("note: no matches found", semantic_exit_annotation(command, 1, "").?);
    }
    try std.testing.expect(semantic_exit_annotation("CI=$(echo a b grep foo .", 1, "") == null);
}

test "semantic annotation leaves grep real errors alone" {
    try std.testing.expect(semantic_exit_annotation("grep foo bar", 2, "") == null);
}

test "semantic annotation leaves zero exits alone" {
    try std.testing.expect(semantic_exit_annotation("grep foo bar", 0, "") == null);
}

test "semantic annotation explains find partial access" {
    try std.testing.expectEqualStrings("note: some paths could not be read", semantic_exit_annotation("find /tmp -name foo", 1, "find: /tmp/private: Permission denied").?);
    try std.testing.expectEqualStrings("note: some paths could not be read", semantic_exit_annotation("find /tmp -name foo", 1, "find: /tmp/private: Operation not permitted").?);
}

test "semantic annotation leaves find usage errors alone" {
    try std.testing.expect(semantic_exit_annotation("find /tmp -bad", 1, "find: -bad: unknown primary or operator") == null);
    try std.testing.expect(semantic_exit_annotation("find /tmp -name", 1, "find: -name: requires additional arguments") == null);
}

test "semantic annotation explains diff differences" {
    try std.testing.expectEqualStrings("note: compared files differ", semantic_exit_annotation("diff a b", 1, "").?);
}

test "semantic annotation explains test false" {
    try std.testing.expectEqualStrings("note: condition evaluated false", semantic_exit_annotation("test -f foo", 1, "").?);
}

test "semantic annotation explains bracket alias false" {
    try std.testing.expectEqualStrings("note: condition evaluated false", semantic_exit_annotation("[ -f foo ]", 1, "").?);
}

test "semantic annotation handles wrapped grep" {
    try std.testing.expectEqualStrings("note: no matches found", semantic_exit_annotation("timeout 5 grep foo bar.txt", 1, "").?);
}

test "semantic annotation uses last pipe segment" {
    try std.testing.expectEqualStrings("note: no matches found", semantic_exit_annotation("diff a b | grep changed", 1, "").?);
}

test "semantic annotation uses last sequence segment" {
    try std.testing.expectEqualStrings("note: no matches found", semantic_exit_annotation("ls -la; grep foo bar.txt", 1, "").?);
}

test "semantic annotation uses last newline segment" {
    try std.testing.expectEqualStrings("note: no matches found", semantic_exit_annotation("ls -la\ngrep foo bar.txt", 1, "").?);
}

test "semantic annotation ignores default last pipe segment" {
    try std.testing.expect(semantic_exit_annotation("grep foo bar | wc -l", 1, "") == null);
}

test "semantic annotation declines short circuit commands" {
    try std.testing.expect(semantic_exit_annotation("grep foo bar && echo done", 1, "") == null);
}

test "semantic annotation declines background commands" {
    try std.testing.expect(semantic_exit_annotation("true & grep foo bar", 1, "") == null);
}

test "semantic annotation ignores quoted pipe" {
    try std.testing.expectEqualStrings("note: no matches found", semantic_exit_annotation("grep 'foo|bar' baz", 1, "").?);
}

test "semantic annotation reads the command a comment leaves" {
    try std.testing.expect(semantic_exit_annotation("ls # ; grep foo", 1, "") == null);
    try std.testing.expectEqualStrings("note: compared files differ", semantic_exit_annotation("diff a b # | grep x", 1, "").?);
}

test "semantic annotation sees past operators inside substitutions" {
    try std.testing.expectEqualStrings("note: no matches found", semantic_exit_annotation("grep $(echo a; echo b) file", 1, "").?);
    try std.testing.expect(semantic_exit_annotation("ls $\\\n(echo a; grep foo)", 1, "") == null);
}

test "semantic annotation reads the last command before a trailing comment line" {
    try std.testing.expectEqualStrings("note: compared files differ", semantic_exit_annotation("diff a b\n# note", 1, "").?);
}

test "semantic annotation reads line continuations as the shell does" {
    try std.testing.expectEqualStrings("note: compared files differ", semantic_exit_annotation("diff a b\n\\\n# note", 1, "").?);
    try std.testing.expect(semantic_exit_annotation("false |\\\n| grep foo", 1, "") == null);
}

test "semantic annotation joins the last command's lines after a $" {
    try std.testing.expectEqualStrings("note: no matches found", semantic_exit_annotation("CI=$(echo 1) gr\\\nep foo", 1, "").?);
    try std.testing.expectEqualStrings("note: no matches found", semantic_exit_annotation("echo $HOME; gr\\\nep foo", 1, "").?);
    try std.testing.expectEqualStrings("note: compared files differ", semantic_exit_annotation("CI=$(echo 1) di\\\nff a b", 1, "").?);
}

test "semantic annotation reads a redirection to stdout as part of the command" {
    try std.testing.expectEqualStrings("note: no matches found", semantic_exit_annotation("grep foo bar 2>&1", 1, "").?);
    try std.testing.expectEqualStrings("note: no matches found", semantic_exit_annotation("grep foo bar &>out", 1, "").?);
    try std.testing.expectEqualStrings("note: compared files differ", semantic_exit_annotation("diff a b <&0", 1, "").?);
    try std.testing.expect(semantic_exit_annotation("ls >| grep", 1, "") == null);
    try std.testing.expectEqualStrings("note: no matches found", semantic_exit_annotation("echo ok; >/dev/null grep foo", 1, "").?);
    try std.testing.expectEqualStrings("note: no matches found", semantic_exit_annotation("CI=1 grep>/dev/null foo", 1, "").?);
}

test "command risk note sees a substitution opened across a line continuation" {
    try std.testing.expectEqualStrings("note: command may remove files forcefully", command_risk_note_for("CI=$\\\n(echo a b) rm -rf /tmp/x").?);
}

test "command risk note reads words that line continuations split or separate" {
    const remove = "note: command may remove files forcefully";
    const discard = "note: command may discard version-control state";
    for ([_]struct { []const u8, ?[]const u8 }{
        .{ "\\\nnice rm -rf /tmp/x", remove },
        .{ "sudo \\\n-u root rm -rf /tmp/x", remove },
        .{ "su -c \\\n'rm -rf /tmp/x'", remove },
        .{ "rm\\\n -rf /tmp/x", remove },
        .{ "r\\\nm -rf /tmp/x", remove },
        .{ "echo \"a\\\nb\"; rm -rf /tmp/x", remove },
        .{ "\\\ntimeout 5 git reset --hard", discard },
        .{ "\\\nenv NODE_ENV=prod git reset --hard", discard },
        .{ "CI=1 \\\ntimeout 5 git reset --hard", discard },
        .{ "git \\\nreset --hard", discard },
        .{ "git reset \\\n--hard", discard },
        .{ "rm \\\n--help", null },
        .{ "rm \\\n", null },
        .{ "echo a \\\n# rm -rf /tmp/x", null },
        .{ "\\\\\\\nrm -rf /tmp/x", null },
    }) |case| {
        const note = command_risk_note_for(case[0]);
        if (case[1]) |expected| {
            try std.testing.expectEqualStrings(expected, note.?);
        } else {
            try std.testing.expect(note == null);
        }
    }
}

test "safer path and exit note read words that line continuations split" {
    try std.testing.expectEqualStrings("safer: use read_file for file inspection", command_safer_alternative_for("cat \\\nREADME.md").?);
    try std.testing.expectEqualStrings("note: no matches found", semantic_exit_annotation("gr\\\nep foo \\\nbar", 1, "").?);
}

test "a # in a pattern or glob qualifier or right after its ) starts no comment, so the line continuations after it join" {
    var buffer: [max_joined_command_bytes]u8 = undefined;
    for ([_][2][]const u8{
        .{ "echo @(#a|b); gr\\\nep foo bar", "echo @(#a|b); grep foo bar" },
        .{ "echo @(a|b)#2; gr\\\nep foo bar", "echo @(a|b)#2; grep foo bar" },
        .{ "echo test(N)#2; gr\\\nep foo bar", "echo test(N)#2; grep foo bar" },
        .{ "echo @(a|*(#b)); gr\\\nep foo bar", "echo @(a|*(#b)); grep foo bar" },
        .{ "echo @(a|')'#); gr\\\nep foo bar", "echo @(a|')'#); grep foo bar" },
    }) |case| {
        std.testing.expectEqualStrings(case[1], joinLineContinuations(case[0], &buffer)) catch |err| {
            std.debug.print("command: {s}\n", .{case[0]});
            return err;
        };
        try std.testing.expectEqualStrings("note: no matches found", semantic_exit_annotation(case[0], 1, "").?);
    }
    for ([_][]const u8{ "a=(1 2) #x\\\ngrep foo", "f()# x\\\ngrep foo" }) |command| {
        try std.testing.expectEqualStrings(command, joinLineContinuations(command, &buffer));
    }
    for ([_][]const u8{
        "CI=$(printf %s @(a|b)#2 | wc -c) rm -rf /tmp/x",
        "CI=$(printf %s test(N)#2 | wc -c) rm -rf /tmp/x",
        "CI=$(echo @(#a|b)) rm -rf /tmp/x",
    }) |command| {
        std.testing.expectEqualStrings("note: command may remove files forcefully", command_risk_note_for(command) orelse "none") catch |err| {
            std.debug.print("command: {s}\n", .{command});
            return err;
        };
    }
}

test "a ( after a comment's last \\ or after a quoted blank, a $( ), or a qualifier is read as the shell reads it" {
    const remove = "note: command may remove files forcefully";
    for ([_][]const u8{
        "CI=$(\n# note\\\n(echo # )\n)) rm -rf /tmp/x",
        "CI=$(\n# note!\\\na=(1 # )\n)) rm -rf /tmp/x",
        "CI=$(printf %s /tmp\\ (N)#2 | wc -c) rm -rf /tmp/x",
        "CI=$(printf %s /tmp(N)(.)#2 | wc -c) rm -rf /tmp/x",
        "CI=$(printf %s $(echo /tmp)(N)#2 | wc -c) rm -rf /tmp/x",
    }) |command| {
        std.testing.expectEqualStrings(remove, command_risk_note_for(command) orelse "none") catch |err| {
            std.debug.print("command: {s}\n", .{command});
            return err;
        };
    }
    try std.testing.expectEqualStrings("note: no matches found", semantic_exit_annotation("# note!\\\na=(1 # x\\\n2); gr\\\nep foo bar", 1, "").?);
    try std.testing.expectEqualStrings("note: no matches found", semantic_exit_annotation("echo /tmp(N)(.)#2; gr\\\nep foo bar", 1, "").?);
    try std.testing.expectEqualStrings("note: no matches found", semantic_exit_annotation("echo /tmp\\ (N)#2; gr\\\nep foo bar", 1, "").?);
}

test "a removal after an assignment or a redirection whose word holds a pattern gets its note" {
    for ([_][]const u8{
        "CI=@(a|b) rm -rf /tmp/x",
        "CI=@(a|b)#2 rm -rf /tmp/x",
        "CI=test(N) rm -rf /tmp/x",
        "env CI=@(a|b) rm -rf /tmp/x",
        "CI=1 >out_@(a|b) rm -rf /tmp/x",
        "su -c 'CI=@(a|b) rm -rf /tmp/x'",
    }) |command| {
        std.testing.expectEqualStrings("note: command may remove files forcefully", command_risk_note_for(command) orelse "none") catch |err| {
            std.debug.print("command: {s}\n", .{command});
            return err;
        };
    }
}

test "a removal after a redirection whose target name=( ) holds a pattern gets its note, also after a blank" {
    for ([_][]const u8{
        "CI=1 > a=(a|b) rm -rf /tmp/x",
        "CI=a> b=(a|b) rm -rf /tmp/x",
        "CI=1 >| a=(a|b) rm -rf /tmp/x",
        "su -c 'CI=1 > a=(a|b) rm -rf /tmp/x'",
    }) |command| {
        std.testing.expectEqualStrings("note: command may remove files forcefully", command_risk_note_for(command) orelse "none") catch |err| {
            std.debug.print("command: {s}\n", .{command});
            return err;
        };
    }
    try std.testing.expectEqualStrings("note: no matches found", semantic_exit_annotation("echo hi > a=(x)#2; gr\\\nep foo bar", 1, "").?);
}

test "an option word that holds a pattern is read whole, so a > in it hides none of its letters" {
    for ([_][2][]const u8{
        .{ "git clean -f -@(a>n)", "git clean -f -@(a|n)" },
        .{ "git clean -f -@(a>h)", "git clean -f -@(a|h)" },
        .{ "su -c 'git clean -f -@(a>n)'", "su -c 'git clean -f -@(a|n)'" },
    }) |pair| {
        std.testing.expectEqualDeep(command_risk_note_for(pair[1]), command_risk_note_for(pair[0])) catch |err| {
            std.debug.print("command: {s}\n", .{pair[0]});
            return err;
        };
    }
}

test "command notes read a command as written when its line continuations cannot be joined" {
    try std.testing.expect(semantic_exit_annotation("cat <<E\n\\\nE\ngr\\\nep foo bar", 1, "") == null);
    try std.testing.expect(semantic_exit_annotation("gr\\\nep $'a\\\nb' bar", 1, "") == null);
    try std.testing.expectEqualStrings("note: no matches found", semantic_exit_annotation("echo $'a\\\nb'; gr\\\nep foo bar", 1, "").?);

    const alloc = std.testing.allocator;
    const long = try std.mem.concat(alloc, u8, &.{ "echo ", &@as([max_joined_command_bytes]u8, @splat('a')), ";\\\nrm -rf /tmp/x" });
    defer alloc.free(long);
    try std.testing.expectEqualStrings("note: command may remove files forcefully", command_risk_note_for(long).?);
}

test "a line continuation anywhere in a command with no quotes or comments leaves its notes unchanged" {
    for ([_][]const u8{
        "nice rm -rf /tmp/x",
        "sudo -u root rm -rf /tmp/x",
        "su -c rm",
        "CI=1 timeout 5 git reset --hard",
        "env NODE_ENV=prod git clean -fd",
        "rm --help",
        "cat README.md",
        "grep foo bar",
    }) |command| {
        for (0..command.len + 1) |at| {
            var buffer: [64]u8 = undefined;
            var split: std.Io.Writer = .fixed(&buffer);
            try split.print("{s}\\\n{s}", .{ command[0..at], command[at..] });
            const continued = split.buffered();
            try std.testing.expectEqual(destructive_effect_for(command), destructive_effect_for(continued));
            try expectSameNote(command_safer_alternative_for(command), command_safer_alternative_for(continued));
            try expectSameNote(semantic_exit_annotation(command, 1, ""), semantic_exit_annotation(continued, 1, ""));
        }
    }
}

fn expectSameNote(expected: ?[]const u8, actual: ?[]const u8) !void {
    const text = expected orelse return std.testing.expect(actual == null);
    try std.testing.expectEqualStrings(text, actual orelse return error.TestUnexpectedResult);
}

test "command notes read a command with a substitution, a $'...' quote, or a here-document as written" {
    for ([_][]const u8{
        "CI=\"$(echo '\"')\" echo \"'\" # foo \\\nrm -rf /tmp/x",
        "CI=\"${x:-\"'\"}\" echo \"'\" # foo \\\nrm -rf /tmp/x",
        "CI=$\\\n'a\\'' echo \"'\" # foo \\\nrm -rf /tmp/x",
        "CI=\"`echo '\"'`\" echo \"'\" # foo \\\nrm -rf /tmp/x",
    }) |command| {
        try std.testing.expectEqualStrings("note: command may remove files forcefully", command_risk_note_for(command).?);
        try std.testing.expectEqualStrings("safer: inspect targets first", command_safer_alternative_for(command).?);
    }
    for ([_][]const u8{ "cat <\\\n<E\necho \\\nE\ngr\\\nep foo bar", "cat <\\\n<E\n\\\nE\ngr\\\nep foo bar" }) |command| {
        try std.testing.expect(semantic_exit_annotation(command, 1, "") == null);
    }
}

test "an su -c script is read as bash and as dash and zsh read 10>, and su's words go past quotes and redirections" {
    for ([_][]const u8{
        "su -c '10>/dev/null rm -rf /tmp/x'",
        "su -c '00>/dev/null rm -rf /tmp/x'",
        "su -c 'sudo 10>/dev/null rm -rf /tmp/x'",
        "su -c 'sudo -u 10>/dev/null root rm -rf /tmp/x'",
        "su -c 'git 10>/dev/null reset --hard'",
        "su -c 'git -C 10>/dev/null /tmp reset --hard'",
        "su -c 'git clean -e 10>/dev/null -n -fd'",
        "su -c 'rm -rf 10>/dev/null'",
        "su -s \"a -c b\" -c \"rm -rf /tmp/x\"",
        "su -s \"a -c b\" -c 'rm -rf /tmp/x'",
        "su -c 'su -c >/dev/null \"rm -rf /tmp/x\"'",
        "su -c 'su -c>/dev/null \"rm -rf /tmp/x\"'",
        "su -c 'su -c &>/dev/null \"rm -rf /tmp/x\"'",
    }) |command| {
        std.testing.expect(command_risk_note_for(command) != null) catch |err| {
            std.debug.print("command: {s}\n", .{command});
            return err;
        };
    }
    for ([_][]const u8{
        "su -c 'CI=$(echo 1) NODE\\\n_ENV=test rm -rf /tmp/x'",
        "su -c 'sudo NODE\\\n_ENV=test CI=$(echo 1) rm -rf /tmp/x'",
    }) |command| {
        std.testing.expect(command_risk_note_for(command) != null) catch |err| {
            std.debug.print("command: {s}\n", .{command});
            return err;
        };
    }
    try std.testing.expect(command_risk_note_for("su -c 'echo 10>/dev/null rm -rf /tmp/x'") == null);
    try std.testing.expect(command_risk_note_for("su -c 'git clean -e x 10>/dev/null -n -fd'") == null);
}

test "command risk note joins the line continuations of an su -c script" {
    try std.testing.expectEqualStrings("note: command may remove files forcefully", command_risk_note_for("su -c 'r\\\nm -rf /tmp/x'").?);
    try std.testing.expectEqualStrings("note: command may discard version-control state", command_risk_note_for("su -c 'git \\\nreset --hard'").?);
    try std.testing.expect(command_risk_note_for("su -c 'rm \\\n--help'") == null);
    try std.testing.expect(command_risk_note_for("su -c 'rm \\\n'") == null);
}

test "command risk note reads names and options that line continuations split after a $" {
    const remove = "note: command may remove files forcefully";
    const discard = "note: command may discard version-control state";
    for ([_]struct { []const u8, ?[]const u8 }{
        .{ "CI=$(echo 1) r\\\nm -rf /tmp/x", remove },
        .{ "CI=$(echo 1) /bin/r\\\nm -rf /tmp/x", remove },
        .{ "su -c 'CI=$(echo 1) s\\\nudo rm -rf /tmp/x'", remove },
        .{ "su -c 'CI=$(echo 1) sudo -\\\nu root rm -rf /tmp/x'", remove },
        .{ "su -c 'CI=$(echo 1) sudo -\\\n- r\\\nm -rf /tmp/x'", remove },
        .{ "su -c 'CI=$(echo 1) s\\\nu -\\\nc \"rm -rf /tmp/x\"'", remove },
        .{ "CI=$(echo 1) g\\\nit reset -\\\n-hard", discard },
        .{ "CI=$(echo 1) git cl\\\nean -f\\\nd", remove },
        .{ "CI=$(echo 1) git -\\\nC /tmp/r reset --hard", discard },
        .{ "CI=$(echo 1) shred -\\\nn 3", null },
        .{ "CI=$(echo 1) r\\\nm -\\\n-help", null },
        .{ "CI=$(echo 1) git reset -\\\n-soft", null },
        .{ "CI=$(echo 1) git clean -\\\nn", null },
        .{ "su -c 'CI=$(echo 1) sudo -\\\nu root'", null },
        .{ "CI=$(echo 1) 'r\\\nm' -rf /tmp/x", null },
    }) |case| {
        const note = command_risk_note_for(case[0]);
        std.testing.expectEqualStrings(case[1] orelse "none", note orelse "none") catch |err| {
            std.debug.print("command: {s}\n", .{case[0]});
            return err;
        };
    }

    const alloc = std.testing.allocator;
    const long = try std.mem.concat(alloc, u8, &.{ "CI=$(echo 1) rm -rf /tmp/", &@as([max_joined_word_bytes]u8, @splat('a')), "\\\nb" });
    defer alloc.free(long);
    try std.testing.expectEqualStrings(remove, command_risk_note_for(long).?);
}

test "an su -c script's line with no program leaves its first command to the next line" {
    const remove = "note: command may remove files forcefully";
    for ([_]struct { []const u8, ?[]const u8 }{
        .{ "su -c '>/dev/null\nrm -rf /tmp/x'", remove },
        .{ "su -c 'CI=1 # quiet\nrm -rf /tmp/x'", remove },
        .{ "su -c 'CI=1\nrm -rf /tmp/x'", remove },
        .{ "su -c '2>&1 </dev/null\nCI=1\n# a\nsudo rm -rf /tmp/x'", remove },
        .{ "su -c \">/dev/null\nrm -rf /tmp/x\"", remove },
        .{ "su -c 'CI=1\nsu -c \"rm -rf /tmp/x\"'", remove },
        .{ "su -c 'CI=$(echo 1) >/dev/null\nr\\\nm -rf /tmp/x'", remove },
        .{ "su -c '>/dev/null <<EOF\nrm -rf /tmp/x\nEOF'", null },
        .{ "su -c 'CI=1 # rm -rf /tmp/x'", null },
    }) |case| {
        const note = command_risk_note_for(case[0]);
        std.testing.expectEqualStrings(case[1] orelse "none", note orelse "none") catch |err| {
            std.debug.print("command: {s}\n", .{case[0]});
            return err;
        };
    }
}

test "command risk note reads a double-quoted su -c script as the outer shell passes it on" {
    try std.testing.expectEqualStrings("note: command may remove files forcefully", command_risk_note_for("su -c \"r\\\\\nm -rf /tmp/x\"").?);
    try std.testing.expectEqualStrings("note: command may discard version-control state", command_risk_note_for("su -c \"git \\\\\nreset --hard\"").?);
    try std.testing.expect(command_risk_note_for("su -c \"rm \\\\\n--help\"") == null);
    try std.testing.expectEqualStrings("note: command may remove files forcefully", command_risk_note_for("su -c \"r\\\nm -rf /tmp/x\"").?);
    try std.testing.expect(command_risk_note_for("su -c 'r\\\\\nm -rf /tmp/x'") == null);
}

test "a double-quoted su -c script gets the notes of its single-quoted twin" {
    for ([_][2][]const u8{
        .{ "su -c \"rm -rf \\\"/tmp/x\\\"\"", "su -c 'rm -rf \"/tmp/x\"'" },
        .{ "su -c \"rm -rf /tmp/\\$x\"", "su -c 'rm -rf /tmp/$x'" },
        .{ "su -c \"rm -rf /tmp/\\`echo x\\`\"", "su -c 'rm -rf /tmp/`echo x`'" },
        .{ "su -c \"rm -rf /tmp/\\a\"", "su -c 'rm -rf /tmp/\\a'" },
    }) |pair| {
        try expectSameNote(command_risk_note_for(pair[1]), command_risk_note_for(pair[0]));
    }
    try std.testing.expectEqualStrings("note: command may remove files forcefully", command_risk_note_for("su -c \"rm -rf \\\"/tmp/x\\\"\"").?);
    try std.testing.expectEqualStrings("note: command may remove files forcefully", command_risk_note_for("su -c \"rm -rf /tmp/\\a\"").?);

    const gpa = std.testing.allocator;
    const blanks = try gpa.alloc(u8, max_joined_command_bytes);
    defer gpa.free(blanks);
    @memset(blanks, ' ');
    const long = try std.mem.concat(gpa, u8, &.{ "su -c \"rm -rf /tmp/x", blanks, "\"" });
    defer gpa.free(long);
    try std.testing.expectEqualStrings("note: command may remove files forcefully", command_risk_note_for(long).?);
}

fn nestInSuScripts(gpa: std.mem.Allocator, depth: usize, opening: []const u8, innermost: []const u8) ![]u8 {
    var text = try gpa.dupe(u8, innermost);
    errdefer gpa.free(text);
    for (0..depth) |_| {
        var outer: std.ArrayList(u8) = .empty;
        errdefer outer.deinit(gpa);
        try outer.appendSlice(gpa, opening);
        for (text) |ch| {
            if (std.mem.findScalar(u8, "\"\\$`", ch) != null) try outer.append(gpa, '\\');
            try outer.append(gpa, ch);
        }
        try outer.append(gpa, '"');
        gpa.free(text);
        text = try outer.toOwnedSlice(gpa);
    }
    return text;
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

test "command notes read a deep nest of su -c, sudo, and doas on a 1 MiB stack" {
    const gpa = std.testing.allocator;
    var commands: std.ArrayList([]const u8) = .empty;
    defer {
        for (commands.items) |command| gpa.free(command);
        commands.deinit(gpa);
    }
    try commands.ensureUnusedCapacity(gpa, 7);
    commands.appendAssumeCapacity(try nestInSuScripts(gpa, 8, "su -c \"", "rm -rf /tmp/x"));
    commands.appendAssumeCapacity(try nestInSuScripts(gpa, 14, "su -c \"", "rm -rf /tmp/x"));
    commands.appendAssumeCapacity(try nestInSuScripts(gpa, 8, "su -c \"", "r\\\nm -rf /tmp/x"));
    commands.appendAssumeCapacity(try nestInSuScripts(gpa, 2, "su -c \"", "su -c 'r\\\nm -rf /tmp/x'"));
    commands.appendAssumeCapacity(try nestInSuScripts(gpa, 6, "su \\\n-c \"", "rm -rf /tmp/x"));
    commands.appendAssumeCapacity(try nestInSuScripts(gpa, 3, "su -c \"", "sudo doas sudo doas sudo doas rm -rf /tmp/x"));
    var wrappers: std.ArrayList(u8) = .empty;
    defer wrappers.deinit(gpa);
    for (0..10_000) |_| try wrappers.appendSlice(gpa, "sudo doas ");
    try wrappers.appendSlice(gpa, "rm -rf /tmp/x");
    commands.appendAssumeCapacity(try wrappers.toOwnedSlice(gpa));

    var notes: SmallStackNotes = .{ .commands = commands.items };
    const thread = try std.Thread.spawn(.{ .stack_size = 1024 * 1024 }, SmallStackNotes.run, .{&notes});
    thread.join();
    for (commands.items, 0..) |command, i| {
        errdefer std.debug.print("command {d}, {d} bytes\n", .{ i, command.len });
        try std.testing.expectEqualStrings("note: command may remove files forcefully", notes.notes[i] orelse "none");
        try std.testing.expectEqualStrings("safer: inspect targets first", notes.safer[i] orelse "none");
    }
}

test "command risk note sees a removal after a line continuation at the start of a command" {
    for ([_][]const u8{
        "\\\nrm -rf /tmp/x",
        "echo a;\\\nrm -rf /tmp/x",
        "echo a |\\\n rm -rf /tmp/x",
        "echo a &&\\\n\\\n rm -rf /tmp/x",
        "CI=1 \\\nrm -rf /tmp/x",
        "FOO=1 \\\nrm -rf /tmp/x",
        "sudo \\\nrm -rf /tmp/x",
    }) |command| {
        try std.testing.expectEqualStrings("note: command may remove files forcefully", command_risk_note_for(command).?);
    }
    try std.testing.expectEqualStrings("note: command may discard version-control state", command_risk_note_for("echo a;\\\ngit reset --hard").?);
}

test "command risk note reads line continuations only where the shell removes them" {
    for ([_][]const u8{
        "echo 'a;\\\nrm -rf /tmp/x'",
        "echo \"a;\\\nrm -rf /tmp/x\"",
        "FOO=1\\\nrm -rf /tmp/x",
        "\\\\\\\nrm -rf /tmp/x",
        "\\\n",
        "\\\n\\\n",
    }) |command| {
        try std.testing.expect(command_risk_note_for(command) == null);
        try std.testing.expect(command_safer_alternative_for(command) == null);
        try std.testing.expect(semantic_exit_annotation(command, 1, "") == null);
    }
    for ([_][]const u8{
        "\\\\\nrm -rf /tmp/x",
        "FOO=1 BAR=2 \\\nrm -rf /tmp/x",
        "FOO=1 \\\nBAR=2 \\\nrm -rf /tmp/x",
        "FOO=1\\\n BAR=2 rm -rf /tmp/x",
        "rm -rf /tmp/x \\\n",
        "# a \\\nrm -rf /tmp/x",
        "echo a #\\\nrm -rf /tmp/x",
    }) |command| {
        try std.testing.expectEqualStrings("note: command may remove files forcefully", command_risk_note_for(command).?);
    }
}

test "the join reads a # right after a process substitution's ) as part of the word" {
    var buffer: [256]u8 = undefined;
    for ([_][2][]const u8{
        .{ "cat <(echo 1)#2 \\\n| grep foo", "cat <(echo 1)#2 | grep foo" },
        .{ "cat >(cat)#2 r\\\nm", "cat >(cat)#2 rm" },
        .{ "cat <\\\n(echo 1)#2 r\\\nm", "cat <(echo 1)#2 rm" },
        .{ "cat <( (echo 1) )#2 r\\\nm", "cat <( (echo 1) )#2 rm" },
    }) |case| {
        std.testing.expectEqualStrings(case[1], joinLineContinuations(case[0], &buffer)) catch |err| {
            std.debug.print("command: {s}\n", .{case[0]});
            return err;
        };
    }
    for ([_][]const u8{ "(echo 1)#2 r\\\nm", "cat <(echo 1) #2 r\\\nm" }) |command| {
        try std.testing.expectEqualStrings(command, joinLineContinuations(command, &buffer));
    }
    const here_document = "r\\\nm <(echo 1)#2 <<EOF\nx\\\ny\nEOF";
    try std.testing.expectEqualStrings(here_document, joinLineContinuations(here_document, &buffer));
    try std.testing.expectEqualStrings("note: command may remove files forcefully", command_risk_note_for("su -c 'r\\\nm -rf /tmp/x <(echo 1)#2'").?);
    for ([_][]const u8{ "su -c 'sudo -p <(pwd)#2 r\\\nm -rf /tmp/x'", "su -c 'sudo -p a#2 r\\\nm -rf /tmp/x'" }) |command| {
        const note = command_risk_note_for(command) orelse {
            std.debug.print("command: {s}\n", .{command});
            return error.TestExpectedNote;
        };
        try std.testing.expectEqualStrings("note: command may remove files forcefully", note);
    }
    try std.testing.expect(command_risk_note_for("su -c 'sudo -p <(pwd) #2 r\\\nm -rf /tmp/x'") == null);
}

test "the join holds a nest of 64 parentheses, and a ) that closes nothing or hides in quotes keeps it in step" {
    var buffer: [512]u8 = undefined;
    var command_buffer: [512]u8 = undefined;
    var expected_buffer: [512]u8 = undefined;
    for ([_]usize{ 64, 65 }) |depth| {
        var command: std.Io.Writer = .fixed(&command_buffer);
        try command.writeAll("cat ");
        for (0..depth) |_| try command.writeAll("<(");
        try command.writeAll("echo 1");
        for (0..depth) |_| try command.writeAll(")");
        try command.writeAll("#2 r\\\nm");
        const written = command.buffered();
        var expected: std.Io.Writer = .fixed(&expected_buffer);
        if (depth == 64) {
            try expected.print("{s}rm", .{written[0 .. written.len - "r\\\nm".len]});
        } else {
            try expected.writeAll(written);
        }
        std.testing.expectEqualStrings(expected.buffered(), joinLineContinuations(written, &buffer)) catch |err| {
            std.debug.print("depth: {d}\n", .{depth});
            return err;
        };
    }
    for ([_][2][]const u8{
        .{ "case x in x) cat <(echo 1)#2 r\\\nm;; esac", "case x in x) cat <(echo 1)#2 rm;; esac" },
        .{ "cat >\\\n(cat)#2 r\\\nm", "cat >(cat)#2 rm" },
        .{ "cat <\\\n\\\n(echo 1)#2 r\\\nm", "cat <(echo 1)#2 rm" },
        .{ "cat <(echo ')')#2 r\\\nm", "cat <(echo ')')#2 rm" },
        .{ "cat <(echo \")\")#2 r\\\nm", "cat <(echo \")\")#2 rm" },
        .{ "cat <(echo 1 # )\n)#2 r\\\nm", "cat <(echo 1 # )\n)#2 rm" },
    }) |case| {
        std.testing.expectEqualStrings(case[1], joinLineContinuations(case[0], &buffer)) catch |err| {
            std.debug.print("command: {s}\n", .{case[0]});
            return err;
        };
    }
}

test "semantic annotation ignores unknown base command" {
    try std.testing.expect(semantic_exit_annotation("python3 myscript.py", 1, "") == null);
}

test "semantic annotation ignores default nonzero command" {
    try std.testing.expect(semantic_exit_annotation("ls -z", 1, "") == null);
}

test "semantic annotation handles empty and malformed input" {
    try std.testing.expect(semantic_exit_annotation("", 1, "") == null);
    try std.testing.expect(semantic_exit_annotation("grep 'unterminated", 1, "") == null);
}

const fuzz_fragments = [_][]const u8{
    " ",      "\t",    "\n",     "\r",       "\\\n", "\\",     "'",       "\"",
    "#",      ";",     "|",      "||",       "&",    "&&",     ">",       "<",
    "2>&1",   "$(",    ")",      "`",        "=",    "-",      "--",      "rm",
    "-rf",    "rmdir", "unlink", "shred",    "-n",   "/tmp/x", "git",     "reset",
    "--hard", "clean", "-fd",    "checkout", ".",    "-C",     "sudo",    "doas",
    "su",     "-c",    "-u",     "root",     "env",  "nice",   "timeout", "5",
    "CI=1",   "FOO=",  "--help", "grep",     "find", "diff",   "test",    "[",
    "cat",    "ls",    "stdbuf", "<<",       "<<-",  "<<<",    "$'",      "(",
    "<(",     ">(",    "&>",     "10>",      "@(",
};

const fuzz_exit_codes = [_]i64{ 0, 1, 2, 127, -1 };

const fuzz_stderr = [_][]const u8{ "", "find: 'x': Permission denied", "Operation not permitted", "grep: x: No such file" };

fn writeFuzzCommand(smith: *std.testing.Smith, out: *std.Io.Writer) std.Io.Writer.Error!void {
    for (0..smith.valueRangeAtMost(u8, 0, 24)) |_| {
        if (smith.boolWeighted(7, 1)) {
            try out.writeAll(fuzz_fragments[smith.index(fuzz_fragments.len)]);
            continue;
        }
        var raw: [4]u8 = undefined;
        try out.writeAll(raw[0..smith.slice(&raw)]);
    }
}

fn expectNoPolicyText(command: []const u8, stderr_text: []const u8) !void {
    try std.testing.expect(destructive_effect_for(command) == null);
    try std.testing.expect(command_safer_alternative_for(command) == null);
    try std.testing.expect(semantic_exit_annotation(command, 1, stderr_text) == null);
}

fn fuzzPolicy(_: void, smith: *std.testing.Smith) !void {
    var buffer: [256]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    writeFuzzCommand(smith, &writer) catch |err| switch (err) {
        error.WriteFailed => {},
    };
    const command = writer.buffered();
    const exit_code = fuzz_exit_codes[smith.index(fuzz_exit_codes.len)];
    const stderr_text = fuzz_stderr[smith.index(fuzz_stderr.len)];

    if (destructive_effect_for(command)) |risk| {
        try std.testing.expectEqualStrings(risk_note_for(risk), command_risk_note_for(command).?);
        try std.testing.expectEqualStrings(safer_alternative_for_risk(risk), command_safer_alternative_for(command).?);
    } else {
        try std.testing.expect(command_risk_note_for(command) == null);
    }

    if (semantic_exit_annotation(command, exit_code, stderr_text)) |annotation| {
        try std.testing.expectEqual(1, exit_code);
        if (std.mem.eql(u8, annotation, "note: some paths could not be read")) {
            try std.testing.expect(looks_like_find_access_issue(stderr_text));
        }
    }

    var wrapped_buffer: [buffer.len + 8]u8 = undefined;
    if (std.mem.findScalar(u8, command, '\'') == null) {
        var wrapped: std.Io.Writer = .fixed(&wrapped_buffer);
        try wrapped.print("echo '{s}'", .{command});
        try expectNoPolicyText(wrapped.buffered(), stderr_text);
    }
    if (std.mem.findScalar(u8, command, '\n') == null) {
        var wrapped: std.Io.Writer = .fixed(&wrapped_buffer);
        try wrapped.print("# {s}", .{command});
        try expectNoPolicyText(wrapped.buffered(), stderr_text);
    }
}

test "an su -c script's command reads its words past redirections and with process substitutions" {
    const removal = "note: command may remove files forcefully";
    const discard = "note: command may discard version-control state";
    for ([_][2][]const u8{
        .{ "su -c 'CI=a<(echo 1) rm -rf /tmp/x'", removal },
        .{ "su -c 'sudo CI=a<(echo 1) rm -rf /tmp/x'", removal },
        .{ "su -c 'sudo --prompt=<(echo hello) rm -rf /tmp/x'", removal },
        .{ "su -c 'sudo -p <(echo hello) rm -rf /tmp/x'", removal },
        .{ "su -c 'sudo &>/dev/null rm -rf /tmp/x'", removal },
        .{ "su -c '&>/dev/null rm -rf /tmp/x'", removal },
        .{ "su -c 'rm 2>/dev/null -rf /tmp/x'", removal },
        .{ "su -c 'git &>/dev/null reset --hard'", discard },
        .{ "su -c '>/dev/null git reset --hard'", discard },
        .{ "su -c 'git -C /tmp >/dev/null reset --hard'", discard },
        .{ "su -c 'git rm 2>/dev/null x'", removal },
        .{ "su -c 'rm -rf 10>/dev/null'", removal },
        .{ "git -c 'user.name=a b' reset --hard", discard },
    }) |case| {
        std.testing.expectEqualStrings(case[1], command_risk_note_for(case[0]) orelse "none") catch |err| {
            std.debug.print("command: {s}\n", .{case[0]});
            return err;
        };
    }
    for ([_][]const u8{
        "su -c 'rm -rf &>/dev/null'",
        "su -c 'rm -rf >/dev/null'",
        "su -c 'rm -rf 2>&1'",
        "su -c 'git rm >/dev/null'",
    }) |command| {
        std.testing.expect(command_risk_note_for(command) == null) catch |err| {
            std.debug.print("command: {s}\n", .{command});
            return err;
        };
    }
}

test "policy notes on generated commands agree and never come from quoted or comment text" {
    try std.testing.fuzz({}, fuzzPolicy, .{
        .corpus = &(.{""} ++ @import("fuzz_corpus").command_policy.*),
    });
}
