const std = @import("std");
const io_mod = @import("../shared/io.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const text_utils = @import("../shared/text_utils.zig");
const json_depth = @import("../shared/json_depth.zig");
const types = @import("../shared/types.zig");
const fuzzy_match = @import("../shared/fuzzy_match.zig");
const cli_flags = @import("cli_flags.zig");
const builtin_commands = @import("../../builtins/commands.zig");
const command_specs = @import("../slash_commands/command_specs.zig");
const output_contracts = @import("../output/output_contracts.zig");
const hooks_host = @import("../hooks_host/hooks_host.zig");
const folder_trust = hooks_host.folder_trust;
const config_runtime = @import("../config/config_runtime.zig");
const hook_engine = @import("../../hooks/hooks.zig");

const Allocator = std.mem.Allocator;

pub const Context = struct {
    gpa: Allocator,
    out: *std.Io.Writer,
    err: *std.Io.Writer,
    home: ?[]const u8,
    workspace_root: []const u8,
    hooks_enabled: bool,
    agent_is_fx: bool,
    cancel: ?*const std.atomic.Value(bool) = null,
};

const exit_ok: u8 = 0;
const exit_failure: u8 = 1;
const exit_usage: u8 = output_contracts.usage_exit_code;

fn writeStdout(ctx: Context, text: []const u8) !void {
    try ctx.out.writeAll(text);
}

fn writeStderr(ctx: Context, text: []const u8) !void {
    try ctx.err.writeAll(text);
}

fn writeJsonLine(ctx: Context, text: []const u8) !void {
    try writeStdout(ctx, text);
    try writeStdout(ctx, "\n");
}

fn writeFormattedOutput(ctx: Context, text: []const u8, format: output_contracts.OutputFormat) !void {
    switch (format) {
        .text => try writeStdout(ctx, text),
        .json => try writeJsonLine(ctx, text),
    }
}

fn writeJsonCommandFailureCode(alloc: Allocator, ctx: Context, kind: []const u8, code: []const u8, message: []const u8) !void {
    const json = try (output_contracts.CommandFailureSnapshot{
        .kind = kind,
        .message = message,
        .code = code,
    }).renderJson(alloc);
    defer alloc.free(json);
    try writeJsonLine(ctx, json);
}

fn writeUsage(ctx: Context) !void {
    try writeStderr(ctx, "usage: fx ");
    try writeStderr(ctx, command_specs.topLevelUsage(builtin_commands.top_level_registry, .hook));
    try writeStderr(ctx, "\n");
}

fn flagProblem(alloc: Allocator, args: []const [:0]const u8) !?[]u8 {
    const parser: cli_flags.Parser = .init(builtin_commands.hook_parse_options, args);
    var writer: std.Io.Writer.Allocating = .init(alloc);
    defer writer.deinit();
    if (cli_flags.failureOf(parser)) |failure| {
        try failure.write(&writer.writer);
    } else if (!try cli_flags.writeRangeFailure(&writer.writer, parser)) {
        return null;
    }
    return try writer.toOwnedSlice();
}

fn writeFlagProblem(alloc: Allocator, ctx: Context, args: []const [:0]const u8) !void {
    const problem = try flagProblem(alloc, args) orelse return;
    defer alloc.free(problem);
    try writeStderr(ctx, "fx hook: ");
    try writeStderr(ctx, problem);
    try writeStderr(ctx, "\n");
}

fn requestsJson(args: []const [:0]const u8) bool {
    for (args) |arg| {
        var parser: cli_flags.Parser = .init(builtin_commands.hook_parse_options, &.{arg});
        const item = (parser.next() catch null) orelse continue;
        switch (item) {
            .option => |found| if (hook_flag_ids[found.index].? == .json) return true,
            .positional => {},
        }
    }
    return false;
}

const HookTest = struct {
    event: ?hook_engine.EventName,
    event_word: []const u8,
    match: ?[]const u8 = null,
    input: ?[]const u8 = null,
};

const HookLog = struct { limit: usize };

pub const verb_words = [_][]const u8{ "list", "show", "trust", "untrust", "enable", "disable", "test", "log" };

const HookOptions = struct {
    command: union(enum) {
        list,
        show: []const u8,
        trust,
        untrust,
        enable: []const u8,
        disable: []const u8,
        @"test": HookTest,
        log: HookLog,
    },
    json: bool = false,
};

const HookFlag = enum { json, match, input, limit };
const hook_flag_ids = cli_flags.idTable(HookFlag, builtin_commands.hook_parse_options);

pub fn parseHookArgs(args: []const [:0]const u8) error{ InvalidHookFlag, HookNeedsCommand, UnknownHookCommand, HookNeedsId, HookTrustTakesNoId, HookTestNeedsEvent, InvalidHookLimit, TooManyHookArgs }!HookOptions {
    var positional: [2][]const u8 = undefined;
    var positional_len: usize = 0;
    var json = false;
    var match_value: ?[]const u8 = null;
    var input_value: ?[]const u8 = null;
    var limit_value: ?[]const u8 = null;
    var parser: cli_flags.Parser = .init(builtin_commands.hook_parse_options, args);
    while (parser.next() catch return error.InvalidHookFlag) |item| switch (item) {
        .option => |found| switch (hook_flag_ids[found.index].?) {
            .json => json = true,
            .match => match_value = found.value,
            .input => input_value = found.value,
            .limit => limit_value = found.value,
        },
        .positional => |arg| {
            if (positional_len >= positional.len) return error.TooManyHookArgs;
            positional[positional_len] = arg;
            positional_len += 1;
        },
    };
    if (positional_len == 0) return error.HookNeedsCommand;
    const word = positional[0];
    const is_test = std.mem.eql(u8, word, "test");
    const is_log = std.mem.eql(u8, word, "log");
    if ((match_value != null or input_value != null) and !is_test) return error.InvalidHookFlag;
    if (limit_value != null and !is_log) return error.InvalidHookFlag;
    if (is_log) {
        if (positional_len != 1) return error.TooManyHookArgs;
        return .{ .command = .{ .log = .{ .limit = try parseHookLimit(limit_value) } }, .json = json };
    }
    if (is_test) {
        if (positional_len == 1) return error.HookTestNeedsEvent;
        if (positional_len != 2) return error.TooManyHookArgs;
        return .{ .command = .{ .@"test" = .{
            .event = hookEventNamed(positional[1]),
            .event_word = positional[1],
            .match = match_value,
            .input = input_value,
        } }, .json = json };
    }
    if (std.mem.eql(u8, word, "trust")) {
        if (positional_len != 1) return error.HookTrustTakesNoId;
        return .{ .command = .trust, .json = json };
    }
    if (std.mem.eql(u8, word, "untrust")) {
        if (positional_len != 1) return error.TooManyHookArgs;
        return .{ .command = .untrust, .json = json };
    }
    if (std.mem.eql(u8, word, "list") or std.mem.eql(u8, word, "ls")) {
        if (positional_len != 1) return error.TooManyHookArgs;
        return .{ .command = .list, .json = json };
    }
    if (std.mem.eql(u8, word, "show")) {
        if (positional_len == 1) return error.HookNeedsId;
        if (positional_len != 2) return error.TooManyHookArgs;
        return .{ .command = .{ .show = positional[1] }, .json = json };
    }
    if (std.mem.eql(u8, word, "enable")) {
        if (positional_len == 1) return error.HookNeedsId;
        if (positional_len != 2) return error.TooManyHookArgs;
        return .{ .command = .{ .enable = positional[1] }, .json = json };
    }
    if (std.mem.eql(u8, word, "disable")) {
        if (positional_len == 1) return error.HookNeedsId;
        if (positional_len != 2) return error.TooManyHookArgs;
        return .{ .command = .{ .disable = positional[1] }, .json = json };
    }
    return error.UnknownHookCommand;
}

fn firstHookWord(args: []const [:0]const u8) ?[]const u8 {
    for (args) |arg| {
        if (!std.mem.startsWith(u8, arg, "-")) return arg;
    }
    return null;
}

pub fn hookWordSuggestion(word: []const u8) ?[]const u8 {
    if (word.len == 0) return null;
    for (verb_words) |candidate| {
        if (fuzzy_match.match(word, &.{.{ .text = candidate }}) != null) return candidate;
    }
    return null;
}

fn hookOutputKind(args: []const [:0]const u8) []const u8 {
    const word = firstHookWord(args) orelse return "hook";
    if (std.mem.eql(u8, word, "list") or std.mem.eql(u8, word, "ls")) return "hook_list";
    if (std.mem.eql(u8, word, "show")) return "hook_show";
    if (std.mem.eql(u8, word, "trust")) return "hook_trust";
    if (std.mem.eql(u8, word, "untrust")) return "hook_untrust";
    if (std.mem.eql(u8, word, "test")) return "hook_test";
    if (std.mem.eql(u8, word, "log")) return "hook_log";
    if (std.mem.eql(u8, word, "enable") or std.mem.eql(u8, word, "disable")) return "hook_state";
    return "hook";
}

noinline fn concatText(alloc: Allocator, parts: []const []const u8) Allocator.Error![]u8 {
    return std.mem.concat(alloc, u8, parts);
}

noinline fn encodeSafe(alloc: Allocator, raw: []const u8) Allocator.Error![]u8 {
    return (try text_utils.encodeTerminalSafe(alloc, raw, std.math.maxInt(usize))).bytes;
}

fn hookUsageMessage(alloc: Allocator, args: []const [:0]const u8, err: anyerror) ![]u8 {
    return switch (err) {
        error.HookNeedsCommand => alloc.dupe(u8, "needs a command: list, show, trust, untrust, enable, disable, test, or log"),
        error.UnknownHookCommand => blk: {
            const word = firstHookWord(args) orelse "";
            const shown = try encodeSafe(alloc, word);
            defer alloc.free(shown);
            if (hookWordSuggestion(word)) |suggestion| {
                break :blk concatText(alloc, &.{ "unknown command ", shown, " (did you mean ", suggestion, "?)" });
            }
            break :blk concatText(alloc, &.{ "unknown command ", shown });
        },
        error.HookNeedsId => concatText(alloc, &.{ firstHookWord(args) orelse "show", " needs the hook ID" }),
        error.HookTrustTakesNoId => alloc.dupe(u8, "trust takes no hook ID: it trusts every hook in this folder"),
        error.HookTestNeedsEvent => alloc.dupe(u8, "test needs an event name, such as PreToolUse"),
        error.InvalidHookLimit => alloc.dupe(u8, "--limit must be a positive whole number"),
        error.TooManyHookArgs => alloc.dupe(u8, "got too many arguments"),
        else => alloc.dupe(u8, "unknown flag"),
    };
}

fn hookStatus(loaded: *const hooks_host.loader.Snapshot, index: usize) output_contracts.HookStatus {
    if (loaded.disabled[index]) return .disabled;
    return switch (loaded.stateOf(index)) {
        .runs => .trusted,
        .waits_for_trust => .waiting,
        .changed => .changed,
    };
}

fn hookRow(arena: Allocator, loaded: *const hooks_host.loader.Snapshot, index: usize) !output_contracts.HookRow {
    const hook = loaded.hooks[index];
    return .{
        .id = hook.id,
        .event = hook.event.fileName(),
        .matcher = if (hook.matcher_text.len == 0) null else @as([]const u8, hook.matcher_text),
        .command = try folder_trust.commandText(arena, hook.command),
        .layer = @tagName(hook.layer),
        .file = loaded.sources[index],
        .status = hookStatus(loaded, index),
    };
}

pub fn loadSummary(
    arena: Allocator,
    enabled: bool,
    home: []const u8,
    workspace_root: []const u8,
) !output_contracts.HooksSummary {
    var loaded = try hooks_host.loader.load(arena, .{ .home = home, .workspace_root = workspace_root });
    defer loaded.deinit(arena);
    var summary: output_contracts.HooksSummary = .{
        .enabled = enabled,
        .count = loaded.hooks.len,
        .trusted = 0,
        .waiting = 0,
        .disabled = 0,
        .trust_refused = loaded.trust_refused,
        .problems = &.{},
    };
    for (0..loaded.hooks.len) |index| switch (hookStatus(&loaded, index)) {
        .trusted => summary.trusted += 1,
        .waiting => summary.waiting += 1,
        .changed => summary.changed += 1,
        .disabled => summary.disabled += 1,
    };
    const problems = try arena.alloc(output_contracts.HookProblem, loaded.problems.len);
    for (problems, loaded.problems) |*problem, source| {
        problem.* = .{
            .file = try arena.dupe(u8, source.path),
            .where = try arena.dupe(u8, source.where),
            .message = try arena.dupe(u8, source.message),
        };
    }
    summary.problems = problems;
    return summary;
}

pub fn statusHooks(arena: Allocator, enabled: bool, home: ?[]const u8, workspace_root: []const u8) output_contracts.HooksStatus {
    const home_path = home orelse {
        debug_trace.logf("hooks", "status did not read the hooks: no home folder", .{});
        return .unavailable;
    };
    const summary = loadSummary(arena, enabled, home_path, workspace_root) catch |err| {
        debug_trace.logf("hooks", "status did not read the hooks: {t}", .{err});
        return .unavailable;
    };
    return .{ .summary = summary };
}

fn hookIndex(loaded: *const hooks_host.loader.Snapshot, id: []const u8) ?usize {
    for (loaded.hooks, 0..) |hook, index| {
        if (std.mem.eql(u8, hook.id, id)) return index;
    }
    return null;
}

fn hookListSnapshot(
    arena: Allocator,
    enabled: bool,
    workspace_root: []const u8,
    home: []const u8,
    loaded: *const hooks_host.loader.Snapshot,
) !output_contracts.HookListSnapshot {
    const rows = try arena.alloc(output_contracts.HookRow, loaded.hooks.len);
    for (rows, 0..) |*row, index| row.* = try hookRow(arena, loaded, index);
    const problems = try arena.alloc(output_contracts.HookProblem, loaded.problems.len);
    for (problems, loaded.problems) |*problem, source| {
        problem.* = .{ .file = source.path, .where = source.where, .message = source.message };
    }
    const checked = try arena.alloc([]const u8, 2);
    checked[0] = try profile_paths.rootPath(arena, home, &.{"hooks.json"});
    checked[1] = try std.Io.Dir.path.join(arena, &.{ workspace_root, ".fx/hooks.json" });
    return .{
        .enabled = enabled,
        .workspace = workspace_root,
        .trust_refused = loaded.trust_refused,
        .hooks = rows,
        .problems = problems,
        .checked_files = checked,
    };
}

fn hookShowSnapshot(arena: Allocator, loaded: *const hooks_host.loader.Snapshot, index: usize) !output_contracts.HookShowSnapshot {
    const hook = loaded.hooks[index];
    return .{
        .hook = try hookRow(arena, loaded, index),
        .timeout_ms = hook.timeout_ms,
        .on_failure = @tagName(hook.on_failure),
    };
}

fn writeRendered(alloc: Allocator, ctx: Context, snapshot: anytype, format: output_contracts.OutputFormat) !u8 {
    const text = try snapshot.render(alloc, format);
    defer alloc.free(text);
    try writeFormattedOutput(ctx, text, format);
    return exit_ok;
}

fn hookEventList(alloc: Allocator) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    for (hook_engine.event.user_events, 0..) |event, index| {
        if (index > 0) try out.appendSlice(alloc, ", ");
        try out.appendSlice(alloc, event.fileName());
    }
    return out.toOwnedSlice(alloc);
}

fn hookEventNamed(name: []const u8) ?hook_engine.EventName {
    for (hook_engine.event.user_events) |event| {
        if (std.mem.eql(u8, event.fileName(), name)) return event;
    }
    return null;
}

fn parseHookInput(arena: Allocator, text: []const u8) ![]hook_engine.Field {
    if (json_depth.exceedsDepth(text, json_depth.stringify_max_depth)) return error.HookInputTooDeep;
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidHookInput,
    };
    if (parsed != .object) return error.InvalidHookInput;
    const fields = try arena.alloc(hook_engine.Field, parsed.object.count());
    var index: usize = 0;
    var entries = parsed.object.iterator();
    while (entries.next()) |entry| : (index += 1) {
        var out: std.Io.Writer.Allocating = .init(arena);
        try text_utils.writeJsonCompact(entry.value_ptr.*, &out.writer);
        fields[index] = .{ .key = entry.key_ptr.*, .value = .{ .json = try out.toOwnedSlice() } };
    }
    return fields;
}

fn runHookTest(
    alloc: Allocator,
    ctx: Context,
    arena: Allocator,
    json: bool,
    test_opts: HookTest,
    home: []const u8,
    workspace_root: []const u8,
    trust_refused: bool,
    format: output_contracts.OutputFormat,
) !u8 {
    const name = test_opts.event orelse {
        const events = try hookEventList(arena);
        const shown = try encodeSafe(arena, test_opts.event_word);
        const message = try concatText(arena, &.{ "fx hook test: unknown event \"", shown, "\". The events are: ", events });
        _ = try writeHookFailure(alloc, ctx, json, "hook_test", "UnknownHookEvent", message);
        return exit_usage;
    };
    const fields = parseHookInput(arena, test_opts.input orelse "{}") catch |err| switch (err) {
        error.InvalidHookInput => {
            _ = try writeHookFailure(alloc, ctx, json, "hook_test", "InvalidHookInput", "fx hook test: --input must be a JSON object");
            return exit_usage;
        },
        error.HookInputTooDeep => {
            _ = try writeHookFailure(alloc, ctx, json, "hook_test", "HookInputTooDeep", "fx hook test: --input nests too deeply");
            return exit_usage;
        },
        else => return err,
    };

    var runtime = try hooks_host.Runtime.init(alloc, .{ .enabled = true, .home = home, .workspace_root = workspace_root });
    defer runtime.deinit();
    runtime.refresh();
    const event: hook_engine.Event = .{
        .name = name,
        .scope = .{ .surface = .ask, .cwd = workspace_root, .project_dir = workspace_root, .permission_mode = "" },
        .match_value = test_opts.match,
        .fields = fields,
    };
    const trust_required = ctx.agent_is_fx;
    const skipped_waiting = if (trust_required) try runtime.countWaiting(name, test_opts.match) else 0;
    var outcome = (try runtime.dispatch(alloc, event, trust_required, ctx.cancel)) orelse hook_engine.Outcome{};
    defer outcome.deinit(alloc);
    if (ctx.cancel) |flag| {
        if (flag.load(.acquire)) return exit_failure;
    }

    const notices = try arena.alloc(output_contracts.HookNoticeRow, outcome.notices.len);
    for (notices, outcome.notices) |*row, notice| {
        row.* = .{ .kind = @tagName(notice.kind), .hook_id = notice.hook_id, .text = notice.text };
    }
    const snapshot: output_contracts.HookTestSnapshot = .{
        .event = name.fileName(),
        .match = test_opts.match,
        .ran = outcome.ran,
        .trust_refused = trust_refused,
        .skipped_waiting = skipped_waiting,
        .decision = outcome.decisionName(),
        .reason = outcome.reason,
        .decided_by = outcome.decided_by,
        .updated_input = outcome.updated_input,
        .updated_input_is_json = name == .pre_tool_use,
        .additional_context = outcome.additional_context,
        .continue_reason = outcome.continue_reason,
        .stop_reason = outcome.stop_reason,
        .updated_output = outcome.updated_output,
        .retry = outcome.retry,
        .notices = notices,
    };
    return writeRendered(alloc, ctx, snapshot, format);
}

const hook_log_default_limit: usize = 20;

fn parseHookLimit(text: ?[]const u8) error{InvalidHookLimit}!usize {
    const value = text orelse return hook_log_default_limit;
    const limit = std.fmt.parseInt(usize, value, 10) catch return error.InvalidHookLimit;
    if (limit == 0) return error.InvalidHookLimit;
    return limit;
}

const hook_log_max_bytes: usize = 16 * 1024 * 1024;

fn readRunLogLines(arena: Allocator, path: []const u8, lines: *std.ArrayList([]const u8)) !void {
    const io = io_mod.getIo();
    var file = std.Io.Dir.openFileAbsolute(io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer file.close(io);
    const text = try io_mod.readFileToEnd(arena, &file, hook_log_max_bytes);
    var rows = std.mem.splitScalar(u8, text, '\n');
    while (rows.next()) |row| {
        if (row.len == 0) continue;
        try lines.append(arena, row);
    }
}

fn runLogReadFailure(alloc: Allocator, ctx: Context, json: bool, arena: Allocator, err: anyerror) !u8 {
    const message = try concatText(arena, &.{ "could not read the run log: ", @errorName(err) });
    return writeHookFailure(alloc, ctx, json, "hook_log", @errorName(err), message);
}

fn runHookLog(
    alloc: Allocator,
    ctx: Context,
    arena: Allocator,
    json: bool,
    limit: usize,
    home: []const u8,
    format: output_contracts.OutputFormat,
) !u8 {
    const current_path = try hooks_host.logPath(arena, home);
    const older_path = try hooks_host.oldLogPath(arena, home);
    var lines: std.ArrayList([]const u8) = .empty;
    readRunLogLines(arena, older_path, &lines) catch |err| {
        if (err == error.OutOfMemory) return err;
        return runLogReadFailure(alloc, ctx, json, arena, err);
    };
    readRunLogLines(arena, current_path, &lines) catch |err| {
        if (err == error.OutOfMemory) return err;
        return runLogReadFailure(alloc, ctx, json, arena, err);
    };
    const start = if (lines.items.len > limit) lines.items.len - limit else 0;
    var entries: std.ArrayList(output_contracts.HookLogEntry) = .empty;
    var skipped: usize = 0;
    for (lines.items[start..]) |line| {
        if (try parseHookLogLine(arena, line)) |entry| {
            try entries.append(arena, entry);
        } else {
            skipped += 1;
        }
    }
    const snapshot: output_contracts.HookLogSnapshot = .{
        .file = current_path,
        .entries = entries.items,
        .skipped_lines = skipped,
    };
    return writeRendered(alloc, ctx, snapshot, format);
}

pub fn parseHookLogLine(arena: Allocator, line: []const u8) !?output_contracts.HookLogEntry {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, line, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (parsed != .object) return null;
    return readHookLogEntry(parsed.object) catch null;
}

const LogFieldError = error{MalformedLogField};

fn readHookLogEntry(object: std.json.ObjectMap) LogFieldError!output_contracts.HookLogEntry {
    return .{
        .time_ms = try logInteger(object, "time_ms"),
        .event = try logText(object, "event"),
        .match = try logOptionalText(object, "match"),
        .surface = try logText(object, "surface"),
        .session_id = try logOptionalText(object, "session_id"),
        .ran = try logCount(object, "ran"),
        .decision = try logText(object, "decision"),
        .decided_by = try logOptionalText(object, "decided_by"),
        .reason = try logOptionalText(object, "reason"),
        .notices = try logCount(object, "notices"),
    };
}

fn logValue(object: std.json.ObjectMap, key: []const u8) LogFieldError!std.json.Value {
    return object.get(key) orelse error.MalformedLogField;
}

fn logText(object: std.json.ObjectMap, key: []const u8) LogFieldError![]const u8 {
    const value = try logValue(object, key);
    if (value != .string) return error.MalformedLogField;
    return value.string;
}

fn logOptionalText(object: std.json.ObjectMap, key: []const u8) LogFieldError!?[]const u8 {
    const value = try logValue(object, key);
    return switch (value) {
        .null => null,
        .string => |text| text,
        else => error.MalformedLogField,
    };
}

fn logInteger(object: std.json.ObjectMap, key: []const u8) LogFieldError!i64 {
    const value = try logValue(object, key);
    if (value != .integer) return error.MalformedLogField;
    return value.integer;
}

fn logCount(object: std.json.ObjectMap, key: []const u8) LogFieldError!usize {
    const number = try logInteger(object, key);
    return std.math.cast(usize, number) orelse error.MalformedLogField;
}

fn writesTrustFile(command: anytype) bool {
    return switch (command) {
        .list, .show, .@"test", .log => false,
        .trust, .untrust, .enable, .disable => true,
    };
}

fn agentRefusedWord(command: anytype) ?[]const u8 {
    return switch (command) {
        .trust => "trust",
        .untrust => "untrust",
        .enable => "enable",
        .disable => "disable",
        else => null,
    };
}

fn writeHookFailure(alloc: Allocator, ctx: Context, json: bool, kind: []const u8, code: []const u8, message: []const u8) !u8 {
    if (json) {
        try writeJsonCommandFailureCode(alloc, ctx, kind, code, message);
    } else {
        try writeStderr(ctx, message);
        try writeStderr(ctx, "\n");
    }
    return exit_failure;
}

fn writeUnknownHook(alloc: Allocator, ctx: Context, json: bool, kind: []const u8, id: []const u8) !u8 {
    const shown = try encodeSafe(alloc, id);
    defer alloc.free(shown);
    const message = try concatText(alloc, &.{ "No hook with id \"", shown, "\" for this workspace." });
    defer alloc.free(message);
    return writeHookFailure(alloc, ctx, json, kind, "UnknownHook", message);
}

fn trustRefusedMessage(alloc: Allocator, loaded: *const hooks_host.loader.Snapshot, trust_file: []const u8) ![]u8 {
    for (loaded.problems) |problem| {
        if (std.mem.eql(u8, problem.path, trust_file)) {
            const shown = try encodeSafe(alloc, problem.message);
            defer alloc.free(shown);
            return concatText(alloc, &.{ "The trust file was refused: ", shown });
        }
    }
    return alloc.dupe(u8, "The trust file was refused.");
}

const TrustLock = union(enum) {
    locked: hooks_host.trust.WriteLock,
    failed: u8,
};

fn lockTrustFile(
    alloc: Allocator,
    ctx: Context,
    arena: Allocator,
    json: bool,
    command: []const u8,
    trust_file: []const u8,
) !TrustLock {
    const lock = hooks_host.trust.lockWriters(alloc, trust_file, folder_trust.trust_lock_wait_ms) catch |err| {
        if (err == error.OutOfMemory) return err;
        if (err == error.TrustFileBusy) {
            return .{ .failed = try writeHookFailure(alloc, ctx, json, command, "TrustFileBusy", "the trust file is busy; try again") };
        }
        const message = try concatText(arena, &.{ "could not lock the trust file: ", @errorName(err) });
        return .{ .failed = try writeHookFailure(alloc, ctx, json, command, @errorName(err), message) };
    };
    return .{ .locked = lock };
}

fn trustSaveMessage(arena: Allocator, trust_file: []const u8, err: anyerror) ![]const u8 {
    if (err == error.NoFreeTempName) {
        const folder = std.Io.Dir.path.dirname(trust_file) orelse trust_file;
        const shown = try encodeSafe(arena, folder);
        return concatText(arena, &.{ "could not save the trust file: no free temporary name in ", shown });
    }
    var words: [128]u8 = undefined;
    return concatText(arena, &.{ "could not save the trust file: ", types.plainErrorText(@errorName(err), &words) });
}

const project_mcp_file = ".mcp.json";

fn runHookTrust(alloc: Allocator, ctx: Context, arena: Allocator, json: bool, home: []const u8, trust_file: []const u8, format: output_contracts.OutputFormat) !u8 {
    var listed = try folder_trust.review(alloc, .{ .home = home, .workspace_root = ctx.workspace_root });
    defer listed.deinit();
    if (listed.refusal) |refusal| {
        return writeHookFailure(alloc, ctx, json, "hook_trust", "FolderRefused", folder_trust.refusalText(refusal));
    }
    if (listed.trust_refused) return writeTrustStepFailure(alloc, ctx, json, "hook_trust", error.TrustRefused);
    const has_mcp = projectMcpExists(arena, ctx.workspace_root);
    if (!listed.isEmpty()) {
        _ = folder_trust.apply(alloc, home, &listed) catch |err| return writeTrustStepFailure(alloc, ctx, json, "hook_trust", err);
    }
    if (has_mcp) {
        var attempt = config_runtime.attemptProjectMcpMutation(arena, ctx.workspace_root, .approve_all);
        defer attempt.deinit(arena);
        switch (attempt) {
            .failure => |failure| {
                const message = try concatText(arena, &.{ "trusted the hooks, but could not trust the servers in ", project_mcp_file, ": ", @errorName(failure.err) });
                return writeHookFailure(alloc, ctx, json, "hook_trust", "McpTrustNotSaved", message);
            },
            .outcome => {},
        }
    }
    var trusted: std.ArrayList([]const u8) = .empty;
    for (listed.files) |file| for (file.hooks) |listed_hook| try trusted.append(arena, listed_hook.id);
    const snapshot: output_contracts.HookTrustSnapshot = .{
        .trusted = trusted.items,
        .file = trust_file,
        .folder = ctx.workspace_root,
        .files = listed.files,
        .mcp = has_mcp,
    };
    return writeRendered(alloc, ctx, snapshot, format);
}

fn projectMcpExists(arena: Allocator, workspace_root: []const u8) bool {
    const file_path = std.Io.Dir.path.join(arena, &.{ workspace_root, project_mcp_file }) catch return false;
    const stat = io_mod.statFile(std.Io.Dir.cwd(), file_path, .{}) catch return false;
    return stat.kind == .file;
}

fn runHookUntrust(alloc: Allocator, ctx: Context, arena: Allocator, json: bool, home: []const u8, trust_file: []const u8, format: output_contracts.OutputFormat) !u8 {
    const removed = folder_trust.untrust(alloc, home, ctx.workspace_root) catch |err| return writeTrustStepFailure(alloc, ctx, json, "hook_untrust", err);
    var attempt = config_runtime.attemptProjectMcpMutation(arena, ctx.workspace_root, .revoke_all);
    defer attempt.deinit(arena);
    const mcp = switch (attempt) {
        .failure => |failure| {
            const message = try concatText(arena, &.{ "took back the hooks' trust, but could not take back the servers in ", project_mcp_file, ": ", @errorName(failure.err) });
            return writeHookFailure(alloc, ctx, json, "hook_untrust", "McpTrustNotSaved", message);
        },
        .outcome => |outcome| outcome != .unchanged,
    };
    const snapshot: output_contracts.HookUntrustSnapshot = .{ .folder = ctx.workspace_root, .removed = removed or mcp, .mcp = mcp, .file = trust_file };
    return writeRendered(alloc, ctx, snapshot, format);
}

fn writeTrustStepFailure(alloc: Allocator, ctx: Context, json: bool, kind: []const u8, err: folder_trust.ApplyError) !u8 {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.TrustRefused => writeHookFailure(alloc, ctx, json, kind, "TrustFileRefused", "The trust file was refused: fx could not read it"),
        error.TrustFileBusy => writeHookFailure(alloc, ctx, json, kind, "TrustFileBusy", "the trust file is busy; try again"),
        error.HooksChanged => writeHookFailure(alloc, ctx, json, kind, "HooksChanged", "a hook file changed while fx read it; run the command again"),
        error.TrustFileNotSaved => writeHookFailure(alloc, ctx, json, kind, "TrustFileNotSaved", "could not save the trust file"),
    };
}

fn runHookState(
    alloc: Allocator,
    ctx: Context,
    arena: Allocator,
    id: []const u8,
    disabled: bool,
    json: bool,
    loaded: *const hooks_host.loader.Snapshot,
    workspace_root: []const u8,
    trust_file: []const u8,
    format: output_contracts.OutputFormat,
) !u8 {
    const lock = switch (try lockTrustFile(alloc, ctx, arena, json, "hook_state", trust_file)) {
        .locked => |held| held,
        .failed => |code| return code,
    };
    defer lock.release();
    var store = hooks_host.trust.load(alloc, trust_file) catch |err| {
        if (err == error.OutOfMemory) return err;
        return writeHookFailure(alloc, ctx, json, "hook_state", "TrustFileRefused", "The trust file was refused: fx could not read it");
    };
    defer store.deinit(alloc);
    const stranded = !disabled and store.isDisabled(workspace_root, id);
    if (hookIndex(loaded, id) == null and !stranded) return writeUnknownHook(alloc, ctx, json, "hook_state", id);
    if (store.isDisabled(workspace_root, id) != disabled) {
        try store.setDisabled(alloc, workspace_root, id, disabled);
        hooks_host.trust.save(alloc, trust_file, &store) catch |err| {
            const message = try trustSaveMessage(arena, trust_file, err);
            return writeHookFailure(alloc, ctx, json, "hook_state", @errorName(err), message);
        };
    }
    const snapshot: output_contracts.HookStateSnapshot = .{ .id = id, .disabled = disabled, .file = trust_file };
    return writeRendered(alloc, ctx, snapshot, format);
}

fn writeHookUsageError(ctx: Context, alloc: Allocator, args: []const [:0]const u8, err: anyerror) !void {
    if (requestsJson(args)) {
        if (try flagProblem(alloc, args)) |problem| {
            defer alloc.free(problem);
            return writeJsonCommandFailureCode(alloc, ctx, hookOutputKind(args), @errorName(err), problem);
        }
        const message = try hookUsageMessage(alloc, args, err);
        defer alloc.free(message);
        return writeJsonCommandFailureCode(alloc, ctx, hookOutputKind(args), @errorName(err), message);
    }
    if (err == error.InvalidHookFlag) {
        try writeFlagProblem(alloc, ctx, args);
    } else {
        const message = try hookUsageMessage(alloc, args, err);
        defer alloc.free(message);
        try writeStderr(ctx, "fx hook: ");
        try writeStderr(ctx, message);
        try writeStderr(ctx, "\n");
    }
    try writeUsage(ctx);
}

pub fn needsSettings(args: []const [:0]const u8, agent_is_fx: bool) bool {
    const opts = parseHookArgs(args) catch return false;
    return !(agent_is_fx and agentRefusedWord(opts.command) != null);
}

pub fn run(ctx: Context, args: []const [:0]const u8) u8 {
    return runChecked(ctx, args) catch |err| {
        ctx.err.print("fx hook: {s}\n", .{@errorName(err)}) catch {};
        return exit_failure;
    };
}

fn runChecked(ctx: Context, args: []const [:0]const u8) !u8 {
    const alloc = ctx.gpa;
    const opts = parseHookArgs(args) catch |err| {
        try writeHookUsageError(ctx, alloc, args, err);
        return exit_usage;
    };
    if (ctx.agent_is_fx) {
        if (agentRefusedWord(opts.command)) |word| {
            const message = try alloc.print("fx hook {s} needs a person, so it does not run inside fx's own agent.", .{word});
            defer alloc.free(message);
            return writeHookFailure(alloc, ctx, opts.json, hookOutputKind(args), "TrustNeedsPerson", message);
        }
    }
    const home = ctx.home orelse {
        try writeStderr(ctx, "fx hook: " ++ io_mod.no_home_dir_reason ++ "\n");
        return exit_failure;
    };
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var loaded = try hooks_host.loader.load(alloc, .{ .home = home, .workspace_root = ctx.workspace_root });
    defer loaded.deinit(alloc);
    const trust_file = try hooks_host.trust.path(alloc, home);
    defer alloc.free(trust_file);
    if (writesTrustFile(opts.command) and loaded.trust_refused) {
        const message = try trustRefusedMessage(alloc, &loaded, trust_file);
        defer alloc.free(message);
        return writeHookFailure(alloc, ctx, opts.json, hookOutputKind(args), "TrustFileRefused", message);
    }
    const format: output_contracts.OutputFormat = if (opts.json) .json else .text;
    switch (opts.command) {
        .list => {
            const snapshot = try hookListSnapshot(arena, ctx.hooks_enabled, ctx.workspace_root, home, &loaded);
            return writeRendered(alloc, ctx, snapshot, format);
        },
        .show => |id| {
            const index = hookIndex(&loaded, id) orelse return writeUnknownHook(alloc, ctx, opts.json, "hook_show", id);
            const snapshot = try hookShowSnapshot(arena, &loaded, index);
            return writeRendered(alloc, ctx, snapshot, format);
        },
        .trust => return runHookTrust(alloc, ctx, arena, opts.json, home, trust_file, format),
        .untrust => return runHookUntrust(alloc, ctx, arena, opts.json, home, trust_file, format),
        .enable => |id| return runHookState(alloc, ctx, arena, id, false, opts.json, &loaded, ctx.workspace_root, trust_file, format),
        .disable => |id| return runHookState(alloc, ctx, arena, id, true, opts.json, &loaded, ctx.workspace_root, trust_file, format),
        .@"test" => |test_opts| return runHookTest(alloc, ctx, arena, opts.json, test_opts, home, ctx.workspace_root, loaded.trust_refused, format),
        .log => |log_opts| return runHookLog(alloc, ctx, arena, opts.json, log_opts.limit, home, format),
    }
}

const TuiLikeRun = struct {
    home: []const u8,
    words: []const [:0]const u8,
    cancel: std.atomic.Value(bool) = .init(false),
    out: std.Io.Writer.Allocating,
    err: std.Io.Writer.Allocating,

    fn go(self: *TuiLikeRun) void {
        _ = run(.{
            .gpa = std.testing.allocator,
            .out = &self.out.writer,
            .err = &self.err.writer,
            .home = self.home,
            .workspace_root = self.home,
            .hooks_enabled = false,
            .agent_is_fx = false,
            .cancel = &self.cancel,
        }, self.words);
    }
};
