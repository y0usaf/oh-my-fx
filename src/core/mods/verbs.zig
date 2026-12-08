const std = @import("std");
const builtin_commands = @import("../../builtins/commands.zig");
const cli_flags = @import("../cli/cli_flags.zig");
const settings_messages = @import("../cli/settings_messages.zig");
const configured_provider = @import("../config/configured_provider.zig");
const output_contracts = @import("../output/output_contracts.zig");
const profiles = @import("../profiles/profiles.zig");
const command_specs = @import("../slash_commands/command_specs.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const io_mod = @import("../shared/io.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const sort_utils = @import("../shared/sort_utils.zig");
const text_utils = @import("../shared/text_utils.zig");
const terminal_hangup = @import("../shared/terminal_hangup.zig");
const themes = @import("../themes/themes.zig");
const mods = @import("mods.zig");
const mcp_config = mods.mcp_config;

const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const OptionDoc = command_specs.OptionDoc;

pub const Surface = enum {
    cli,
    shell,

    fn prog(s: Surface) []const u8 {
        return switch (s) {
            .cli => "fx mod",
            .shell => "/mods",
        };
    }

    fn progWithArticle(s: Surface) []const u8 {
        return switch (s) {
            .cli => "an fx mod",
            .shell => "a /mods",
        };
    }
};

pub const Verb = enum { list, show, add, update, enable, disable, remove };

const verb_names = [_][]const u8{ "list", "show", "add", "update", "enable", "disable", "remove" };
const shell_apply_note = " Skills, agent profiles, and MCP servers apply now. Model connections and themes apply the next time fx starts.";
const cli_apply_note = " Running fx sessions pick up skills, agent profiles, and MCP servers on their next message. Model connections and themes apply when fx starts.";
const max_scanned_assets: usize = 256;

pub const Command = union(enum) {
    help: ?Verb,
    list: struct { json: bool = false },
    show: struct { name: []const u8, json: bool = false },
    add: struct { source: []const u8, yes: bool = false },
    update: struct { name: ?[]const u8 = null, yes: bool = false },
    enable: []const u8,
    disable: []const u8,
    remove: []const u8,
};

pub const Parsed = union(enum) {
    command: Command,
    usage: struct { verb: ?Verb, message: []const u8 },
};

pub const PromptVerb = enum { add, update };

pub const PromptOps = struct {
    ctx: ?*anyopaque = null,
    is_tty: *const fn (?*anyopaque) error{TerminalHungUp}!bool = defaultIsTty,
    confirm: *const fn (?*anyopaque, *Writer, PromptVerb, []const u8) anyerror!bool = defaultConfirm,
};

pub const HangUpProbe = struct {
    ctx: *const anyopaque,
    check: *const fn (*const anyopaque) bool,
};

pub const Context = struct {
    gpa: Allocator,
    out: *Writer,
    err: *Writer,
    surface: Surface,
    home: []const u8,
    cancel: ?*const std.atomic.Value(bool) = null,
    prompt: PromptOps = .{},
    changed: ?*bool = null,
    err_hung_up: ?HangUpProbe = null,

    fn markChanged(self: Context) void {
        if (self.changed) |flag| flag.* = true;
    }

    fn errHungUp(self: Context) bool {
        const probe = self.err_hung_up orelse return false;
        return probe.check(probe.ctx);
    }
};

fn stdinTtyOrHungUp(fd: std.posix.fd_t) error{TerminalHungUp}!bool {
    if (terminal_hangup.terminalHungUp(fd)) return error.TerminalHungUp;
    return (std.Io.File{ .handle = fd, .flags = .{ .nonblocking = false } }).isTty(io_mod.getIo()) catch false;
}

fn defaultIsTty(_: ?*anyopaque) error{TerminalHungUp}!bool {
    return stdinTtyOrHungUp(std.posix.STDIN_FILENO);
}

fn defaultConfirm(_: ?*anyopaque, err_writer: *Writer, verb: PromptVerb, mod_name: []const u8) anyerror!bool {
    const label = switch (verb) {
        .add => "Install ",
        .update => "Update ",
    };
    try err_writer.print("\n{s}{f}? [y/N] ", .{ label, text_utils.terminalSafe(mod_name) });
    try err_writer.flush();

    return readConfirmAnswer(std.Io.File.stdin());
}

fn readConfirmAnswer(file: std.Io.File) anyerror!bool {
    var read_buf: [256]u8 = undefined;
    var reader = file.reader(io_mod.getIo(), &read_buf);
    const line = reader.interface.takeDelimiter('\n') catch |err| {
        if (terminal_hangup.lineReadGone(file.handle, err, reader.err)) return error.TerminalHungUp;
        return false;
    };
    if (line == null and terminal_hangup.terminalInputGone(file.handle)) return error.TerminalHungUp;
    const answer = std.mem.trim(u8, line orelse "", " \t\r\n");
    return answer.len == 1 and (answer[0] == 'y' or answer[0] == 'Y');
}

fn parseVerbToken(token: []const u8) ?Verb {
    if (std.mem.eql(u8, token, "ls")) return .list;
    if (std.mem.eql(u8, token, "rm")) return .remove;
    if (std.mem.eql(u8, token, "on")) return .enable;
    if (std.mem.eql(u8, token, "off")) return .disable;
    return std.meta.stringToEnum(Verb, token);
}

fn isHelp(a: []const u8) bool {
    return std.mem.eql(u8, a, "-h") or std.mem.eql(u8, a, "--help");
}

const Flag = enum { yes, json };
const VerbFlags = struct { docs: command_specs.PackedOptionList, ids: []const Flag };

fn verbFlagsFor(comptime docs: command_specs.PackedOptionList) VerbFlags {
    const ids = comptime ids: {
        var ids: [docs.items.len]Flag = undefined;
        for (0..docs.items.len) |i| {
            const name = cli_flags.flagName(docs.flag(i))[2..];
            var field: [name.len]u8 = undefined;
            for (name, &field) |c, *f| f.* = if (c == '-') '_' else c;
            const final = field;
            ids[i] = @field(Flag, &final);
        }
        break :ids ids;
    };
    return .{ .docs = docs, .ids = &ids };
}

fn verbFlags(verb: Verb, surface: Surface) VerbFlags {
    return switch (verb) {
        .add, .update => verbFlagsFor(builtin_commands.mod_add_options),
        .list => if (surface == .cli) verbFlagsFor(builtin_commands.mod_list_options) else verbFlagsFor(.empty),
        .show => if (surface == .cli) verbFlagsFor(builtin_commands.mod_show_options) else verbFlagsFor(.empty),
        .enable, .disable, .remove => verbFlagsFor(.empty),
    };
}

pub noinline fn parse(arena: Allocator, surface: Surface, args: []const []const u8) Allocator.Error!Parsed {
    const p = surface.prog();
    if (args.len == 0) return .{ .command = .{ .list = .{ .json = false } } };
    if (isHelp(args[0]) or std.mem.eql(u8, args[0], "help")) return .{ .command = .{ .help = null } };

    const verb = parseVerbToken(args[0]) orelse {
        const old = args[0];
        const command = surface.progWithArticle();
        if (settings_messages.closest(old, &verb_names)) |near| {
            return usage(arena, null, "'{f}' isn't {s} command; did you mean {s}?", .{ text_utils.terminalSafe(old), command, near });
        }
        return usage(arena, null, "'{f}' isn't {s} command.", .{ text_utils.terminalSafe(old), command });
    };

    const rest = args[1..];
    for (rest) |a| if (isHelp(a)) return .{ .command = .{ .help = verb } };

    const words = try arena.alloc([:0]const u8, rest.len);
    for (rest, words) |a, *word| word.* = try arena.dupeSentinel(u8, a, 0);
    const flags = verbFlags(verb, surface);
    var parser: cli_flags.Parser = .init(flags.docs, words);
    var positionals: std.ArrayList([]const u8) = .empty;
    var json = false;
    var yes = false;

    while (true) {
        const item = parser.next() catch {
            var text: Writer.Allocating = .init(arena);
            parser.failure.?.write(&text.writer) catch return error.OutOfMemory;
            return usage(arena, verb, "{s} {s}: {s}", .{ p, @tagName(verb), text.written() });
        } orelse break;
        const match = switch (item) {
            .positional => |word| {
                try positionals.append(arena, word);
                continue;
            },
            .option => |match| match,
        };
        switch (flags.ids[match.index]) {
            .json => json = true,
            .yes => yes = true,
        }
    }

    const pos = positionals.items;
    return switch (verb) {
        .list => {
            if (pos.len > 0) return usage(arena, verb, "{s} list takes no arguments.", .{p});
            return .{ .command = .{ .list = .{ .json = json } } };
        },
        .show => {
            if (pos.len != 1) return usage(arena, verb, "{s} show needs one mod NAME.", .{p});
            return .{ .command = .{ .show = .{ .name = pos[0], .json = json } } };
        },
        .add => {
            if (pos.len != 1) return usage(arena, verb, "{s} add needs one folder or git URL.", .{p});
            return .{ .command = .{ .add = .{ .source = pos[0], .yes = yes } } };
        },
        .update => {
            if (pos.len > 1) return usage(arena, verb, "{s} update takes at most one mod NAME.", .{p});
            return .{ .command = .{ .update = .{ .name = if (pos.len == 1) pos[0] else null, .yes = yes } } };
        },
        .enable, .disable, .remove => {
            if (pos.len != 1) return usage(arena, verb, "{s} {s} needs one mod NAME.", .{ p, @tagName(verb) });
            return .{ .command = switch (verb) {
                .enable => .{ .enable = pos[0] },
                .disable => .{ .disable = pos[0] },
                .remove => .{ .remove = pos[0] },
                else => unreachable,
            } };
        },
    };
}

fn usage(arena: Allocator, verb: ?Verb, comptime fmt: []const u8, args: anytype) Allocator.Error!Parsed {
    return .{ .usage = .{ .verb = verb, .message = try arena.print(fmt, args) } };
}

pub noinline fn writeUsage(w: *Writer, surface: Surface, verb: ?Verb) Writer.Error!void {
    const p = surface.prog();
    const json = if (surface == .cli) " [--json]" else "";
    const v = verb orelse {
        try w.print(
            \\usage: {s} <command> ...
            \\
            \\  list{s:<24}list installed mods
            \\  show NAME{s:<19}show details for an installed mod
            \\  add SOURCE [--yes]          install from a folder or git URL[@ref]
            \\  update [NAME] [--yes]       update one mod, or every installed mod
            \\  enable NAME                 enable an installed mod (alias: on)
            \\  disable NAME                disable an installed mod (alias: off)
            \\  remove NAME                 remove an installed mod
            \\
        , .{ p, json, json });
        return;
    };
    try w.writeAll("usage: ");
    try w.writeAll(p);
    try w.writeByte(' ');
    switch (v) {
        .list => {
            try w.writeAll("list");
            try w.writeAll(json);
        },
        .show => {
            try w.writeAll("show NAME");
            try w.writeAll(json);
        },
        .add => try w.writeAll("add [--yes] <folder|git URL[@ref]>"),
        .update => try w.writeAll("update [--yes] [NAME]"),
        .enable => try w.writeAll("enable NAME"),
        .disable => try w.writeAll("disable NAME"),
        .remove => try w.writeAll("remove NAME"),
    }
    try w.writeByte('\n');
}

pub fn run(c: Context, args: []const []const u8) u8 {
    var arena_state: std.heap.ArenaAllocator = .init(c.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const code = runParsed(c, arena, args) catch |err| code: {
        debug_trace.logf("mods", "mod verb failed err={s}", .{@errorName(err)});
        if (err == error.TerminalHungUp) break :code output_contracts.terminal_hung_up_exit_code;
        c.err.print("{s}: {s}\n", .{ c.surface.prog(), describeError(err) }) catch {};
        break :code 1;
    };
    c.out.flush() catch {};
    c.err.flush() catch {};
    return code;
}

fn jsonUsageKind(surface: Surface, verb: ?Verb, args: []const []const u8) ?[]const u8 {
    if (surface != .cli or args.len == 0) return null;
    const kind: []const u8 = switch (verb orelse return null) {
        .list => "mod_list",
        .show => "mod_show",
        else => return null,
    };
    for (args[1..]) |arg| {
        if (std.mem.eql(u8, arg, "--json")) return kind;
    }
    return null;
}

fn writeJsonUsage(arena: Allocator, w: *Writer, kind: []const u8, prefix: []const u8, message: []const u8) !void {
    const text = if (std.mem.startsWith(u8, message, prefix)) message[prefix.len..] else message;
    const rendered = try (output_contracts.CommandFailureSnapshot{
        .kind = kind,
        .message = text,
        .code = "InvalidLocalSurfaceArgs",
    }).renderJson(arena);
    try w.writeAll(rendered);
    try w.writeByte('\n');
}

fn runParsed(c: Context, arena: Allocator, args: []const []const u8) !u8 {
    const command = switch (try parse(arena, c.surface, args)) {
        .command => |cmd| cmd,
        .usage => |u| {
            if (jsonUsageKind(c.surface, u.verb, args)) |kind| {
                const prefix = try arena.print("{s} {s}: ", .{ c.surface.prog(), args[0] });
                try writeJsonUsage(arena, c.out, kind, prefix, u.message);
                return 2;
            }
            try c.err.print("{s}\n", .{u.message});
            try writeUsage(c.err, c.surface, u.verb);
            return 2;
        },
    };
    switch (command) {
        .help => |verb| {
            try writeUsage(c.out, c.surface, verb);
            return 0;
        },
        else => if (!std.Io.Dir.path.isAbsolute(c.home)) return error.HomeNotSet,
    }
    const root = try profile_paths.modsDir(arena, c.home);
    return switch (command) {
        .help => unreachable,
        .list => |l| runList(c, arena, root, l.json),
        .show => |s| runShow(c, arena, root, s.name, s.json),
        .add => |a| runAdd(c, arena, root, a.source, a.yes),
        .update => |u| runUpdate(c, arena, root, u.name, u.yes),
        .enable => |name| runSetOn(c, root, name, true),
        .disable => |name| runSetOn(c, root, name, false),
        .remove => |name| runRemove(c, root, name),
    };
}

noinline fn runList(c: Context, arena: Allocator, root: []const u8, json: bool) !u8 {
    var listing = try mods.list(arena, root);
    defer listing.deinit(arena);

    const entries = try arena.alloc(output_contracts.ModEntrySnapshot, listing.mods.len);
    for (listing.mods, entries) |item, *entry| {
        const record = readOptionalSourceRecord(arena, root, item.name);
        const status: []const u8 = if (item.problem != null) "broken" else if (item.on) "on" else "off";
        entry.* = .{
            .name = item.name,
            .version = item.version,
            .status = status,
            .on = item.on,
            .source = if (record) |r| r.source else null,
            .ref = if (record) |r| r.ref else null,
            .commit = if (record) |r| r.commit else null,
            .pinned = if (record) |r| r.pinned else false,
            .path = item.path,
            .err = if (item.problem) |p| modProblemText(p) else null,
        };
    }

    const snapshot: output_contracts.ModListSnapshot = .{
        .mods = entries,
        .over_limit = listing.over_limit,
        .empty_hint = c.surface.prog(),
    };
    const rendered = try snapshot.render(arena, if (json) .json else .text);
    try c.out.writeAll(rendered);
    if (json) try c.out.writeByte('\n');
    return 0;
}

noinline fn runShow(c: Context, arena: Allocator, root: []const u8, name: []const u8, json: bool) !u8 {
    if (!mods.manifest.validName(name)) {
        return writeShowMissing(c, arena, name, json, "Mod name must use lowercase letters, digits, and hyphens only.");
    }

    var loaded = try mods.load(arena, root, name);
    defer loaded.deinit(arena);

    const record = readOptionalSourceRecord(arena, root, name);

    switch (loaded) {
        .none => return writeShowMissing(c, arena, name, json, null),
        .bad => |bad| return writeShowBroken(c, arena, name, bad.on, record, modProblemText(bad.problem), json),
        .mod => |m| {
            var pinned_opt: ?mods.Pin = null;
            defer if (pinned_opt) |*p| p.release(arena, io_mod.getIo());
            const details_dir = if (m.on) blk: {
                switch (try mods.pin(arena, root, name)) {
                    .pinned => |p| {
                        pinned_opt = p;
                        break :blk p.path;
                    },
                    .not_installed => return writeShowMissing(c, arena, name, json, null),
                    .bad_link => return writeShowBroken(c, arena, name, m.on, record, modProblemText(.dangling), json),
                    .busy => {
                        const msg = try arena.print("another fx is changing mod '{f}'; try again.", .{text_utils.terminalSafe(name)});
                        if (json) {
                            const rendered = try (output_contracts.CommandFailureSnapshot{
                                .kind = "mod_show",
                                .message = msg,
                                .code = "ModBusy",
                            }).renderJson(arena);
                            try c.out.writeAll(rendered);
                            try c.out.writeByte('\n');
                        } else {
                            try writeErrLine(c, "show", msg);
                        }
                        return 1;
                    },
                }
            } else m.path;

            const detail = readModDetails(arena, root, name, details_dir);
            const snapshot: output_contracts.ModShowSnapshot = .{
                .name = name,
                .version = m.version,
                .status = if (m.on) "on" else "off",
                .on = m.on,
                .description = detail.description,
                .source = if (record) |r| r.source else null,
                .ref = if (record) |r| r.ref else null,
                .commit = if (record) |r| r.commit else null,
                .pinned = if (record) |r| r.pinned else false,
                .path = m.path,
                .err = detail.err,
                .providers = detail.providers,
                .assets = detail.assets,
            };
            const rendered = try snapshot.render(arena, if (json) .json else .text);
            try c.out.writeAll(rendered);
            if (json) try c.out.writeByte('\n');
            return 0;
        },
    }
}

noinline fn writeShowBroken(
    c: Context,
    arena: Allocator,
    name: []const u8,
    on: bool,
    record: ?mods.source.Record,
    err_msg: []const u8,
    json: bool,
) !u8 {
    const snapshot: output_contracts.ModShowSnapshot = .{
        .name = name,
        .status = "broken",
        .on = on,
        .source = if (record) |r| r.source else null,
        .ref = if (record) |r| r.ref else null,
        .commit = if (record) |r| r.commit else null,
        .pinned = if (record) |r| r.pinned else false,
        .err = err_msg,
    };
    const rendered = try snapshot.render(arena, if (json) .json else .text);
    try c.out.writeAll(rendered);
    if (json) try c.out.writeByte('\n');
    return 1;
}

noinline fn writeShowMissing(c: Context, arena: Allocator, name: []const u8, json: bool, custom_msg: ?[]const u8) !u8 {
    const msg = custom_msg orelse try arena.print("No mod named {f}. Run {s} list to see installed mods.", .{ text_utils.terminalSafe(name), c.surface.prog() });
    if (json) {
        const rendered = try (output_contracts.CommandFailureSnapshot{
            .kind = "mod_show",
            .message = msg,
            .code = "ModNotFound",
        }).renderJson(arena);
        try c.out.writeAll(rendered);
        try c.out.writeByte('\n');
    } else {
        try writeErrLine(c, null, msg);
    }
    return 1;
}

noinline fn runAdd(c: Context, arena: Allocator, root: []const u8, arg: []const u8, yes: bool) !u8 {
    var prep = switch (try mods.prepareInstall(arena, root, arg, c.cancel)) {
        .prepared => |p| p,
        .not_a_folder => |path| {
            try writeErrSafeLine(c, "add", "", path, " is not a folder.");
            return 1;
        },
        .source_invalid => |problem| {
            try writeErrLine(c, "add", sourceProblemText(problem));
            return 1;
        },
        .fetch_failed => |failed| {
            try writeFetchFailure(c, "add", arg, failed);
            return 1;
        },
        .no_manifest => {
            try writeErrLine(c, "add", "mod.json is missing.");
            return 1;
        },
        .not_regular_manifest => {
            try writeErrLine(c, "add", "mod.json must be a regular file, not a link or special file.");
            return 1;
        },
        .bad_manifest => |err| {
            try writeErrLine(c, "add", mods.manifest.message(err));
            return 1;
        },
        .bad_providers => |bad| {
            try writeBadProviders(c, "add", bad.path, bad.err);
            return 1;
        },
        .bad_mcp => |bad| {
            try writeBadMcp(c, "add", bad.server, bad.reason);
            return 1;
        },
    };
    defer prep.discard(arena);

    const preview = try buildInstallPreview(arena, &prep);
    const preview_text = try preview.renderText(arena);

    if (yes) {
        if (c.surface == .shell) {
            try c.out.writeAll(preview_text);
        } else {
            c.err.writeAll(preview_text) catch {};
            c.err.flush() catch {};
        }
        if (c.errHungUp()) return error.TerminalHungUp;
    } else {
        if (c.surface == .shell) {
            try c.out.writeAll(preview_text);
            try c.out.print("\nRun /mods add {f} --yes to install.\n", .{text_utils.terminalSafe(arg)});
            return 0;
        }
        if (!(try c.prompt.is_tty(c.prompt.ctx))) {
            try c.err.writeAll(preview_text);
            try c.err.writeAll("\nCannot confirm installation without a terminal. Re-run with --yes to install.\n");
            return 1;
        }
        try c.err.writeAll(preview_text);
        const confirmed = try c.prompt.confirm(c.prompt.ctx, c.err, .add, prep.manifest.name);
        if (!confirmed) {
            try c.err.writeAll("Cancelled.\n");
            return 1;
        }
    }

    switch (try mods.commitInstall(arena, root, &prep)) {
        .installed => |inst| {
            c.markChanged();
            try c.out.print("Installed {f} ({f}).", .{
                text_utils.terminalSafe(inst.name),
                text_utils.terminalSafe(inst.version),
            });
            try writeOutRestartEnd(c);
            return 0;
        },
        .refused => |outcome| {
            try writeOutcomeFailure(c, "add", prep.manifest.name, outcome);
            return 1;
        },
        else => unreachable,
    }
}

noinline fn writeBadProviders(c: Context, verb_name: []const u8, path: []const u8, err: anyerror) !void {
    const advice = configured_provider.mod_failure_advice(err) orelse "could not parse providers";
    try writeErrPrefix(c, verb_name);
    if (path.len > 0) {
        try c.err.print("providers.{f}: {s}.\n", .{ text_utils.terminalSafe(path), advice });
    } else {
        try c.err.print("providers: {s}.\n", .{advice});
    }
}

noinline fn writeBadMcp(c: Context, verb_name: []const u8, server: []const u8, reason: []const u8) !void {
    try writeErrPrefix(c, verb_name);
    if (server.len > 0) {
        try c.err.print("mcp.{f}: {s}.\n", .{ text_utils.terminalSafe(server), reason });
    } else {
        try c.err.print("mcp: {s}.\n", .{reason});
    }
}

noinline fn runUpdate(c: Context, arena: Allocator, root: []const u8, maybe_name: ?[]const u8, yes: bool) !u8 {
    if (maybe_name) |name| {
        if (!mods.manifest.validName(name)) {
            try writeErrSafeLine(c, "update", "invalid mod name '", name, "'.");
            return 1;
        }
        return switch (try runSingleUpdate(c, arena, root, name, yes, false)) {
            .ok, .changed => 0,
            .shell_pending => 0,
            .failed => 1,
        };
    }

    var listing = try mods.list(arena, root);
    defer listing.deinit(arena);
    if (listing.mods.len == 0) {
        try c.out.writeAll("No mods installed.\n");
        return 0;
    }

    var any_failed = false;
    var any_changed = false;
    for (listing.mods) |item| {
        if (c.errHungUp()) return error.TerminalHungUp;
        switch (try runSingleUpdate(c, arena, root, item.name, yes, true)) {
            .ok, .shell_pending => {},
            .changed => any_changed = true,
            .failed => any_failed = true,
        }
    }
    if (any_changed) {
        c.markChanged();
        try writeRestartLine(c);
    }
    return if (any_failed) 1 else 0;
}

const SingleUpdateOutcome = enum { ok, changed, shell_pending, failed };

noinline fn runSingleUpdate(
    c: Context,
    arena: Allocator,
    root: []const u8,
    name: []const u8,
    yes: bool,
    batch: bool,
) !SingleUpdateOutcome {
    const prep_res = try mods.prepareUpdate(arena, root, name, c.cancel);
    switch (prep_res) {
        .prepared => |prep_const| {
            var prep = prep_const;
            defer prep.discard(arena);

            const old_views = try providerViews(arena, prep.old_providers);
            const new_views = try providerViews(arena, prep.install.providers);
            const diff = diffUpdateSafety(old_views, new_views, prep.old_mcp.items, prep.new_mcp.items, prep.files_changed);

            if (diff.needsConfirm()) {
                const preview = try buildInstallPreview(arena, &prep.install);
                const preview_text = try preview.renderText(arena);
                if (yes) {
                    if (c.surface == .shell) {
                        try writeUpdatePreview(c.out, preview_text, diff);
                    } else {
                        writeUpdatePreview(c.err, preview_text, diff) catch {};
                        c.err.flush() catch {};
                    }
                    if (c.errHungUp()) return error.TerminalHungUp;
                } else if (c.surface == .shell) {
                    try c.out.writeAll(preview_text);
                    try c.out.writeByte('\n');
                    try writeUpdateChanges(c.out, diff);
                    try c.out.print("\nRun /mods update {f} --yes to update.\n", .{text_utils.terminalSafe(name)});
                    return .shell_pending;
                } else if (!(try c.prompt.is_tty(c.prompt.ctx))) {
                    if (batch) {
                        try c.err.print(
                            "{f}: update adds or changes what the mod runs or sends; run fx mod update {f} --yes\n",
                            .{ text_utils.terminalSafe(name), text_utils.terminalSafe(name) },
                        );
                    } else {
                        try c.err.writeAll(preview_text);
                        try c.err.writeByte('\n');
                        try writeUpdateChanges(c.err, diff);
                        try c.err.writeAll("\nCannot confirm update without a terminal. Re-run with --yes to update.\n");
                    }
                    return .failed;
                } else {
                    try c.err.writeAll(preview_text);
                    try c.err.writeByte('\n');
                    try writeUpdateChanges(c.err, diff);
                    const confirmed = try c.prompt.confirm(c.prompt.ctx, c.err, .update, name);
                    if (!confirmed) {
                        if (batch) {
                            try c.err.print("{f}: cancelled\n", .{text_utils.terminalSafe(name)});
                        } else {
                            try c.err.writeAll("Cancelled.\n");
                        }
                        return .failed;
                    }
                }
            }

            const res = try mods.commitUpdate(arena, root, &prep);
            const ok = try writeRefreshResult(c, name, res, batch);
            if (!ok) return .failed;
            if (res == .updated or res == .folder_copied) {
                if (!batch) c.markChanged();
                return .changed;
            }
            return .ok;
        },
        .up_to_date => |commit| {
            _ = try writeRefreshResult(c, name, .{ .up_to_date = commit }, batch);
            return .ok;
        },
        .pinned => |ref| {
            _ = try writeRefreshResult(c, name, .{ .pinned = ref }, batch);
            return .ok;
        },
        .not_installed => {
            try writeRefreshFailure(c, name, .not_installed);
            return .failed;
        },
        .bad_mod => {
            try writeRefreshFailure(c, name, .bad_mod);
            return .failed;
        },
        .no_record => {
            try writeRefreshFailure(c, name, .no_record);
            return .failed;
        },
        .bad_record => {
            try writeRefreshFailure(c, name, .bad_record);
            return .failed;
        },
        .source_missing => |path| {
            try writeRefreshFailure(c, name, .{ .source_missing = path });
            return .failed;
        },
        .fetch_failed => |failed| {
            try writeRefreshFailure(c, name, .{ .fetch_failed = failed });
            return .failed;
        },
        .refused => |outcome| {
            try writeRefreshFailure(c, name, .{ .refused = outcome });
            return .failed;
        },
        .no_manifest => {
            try writeErrLine(c, "update", "mod.json is missing.");
            return .failed;
        },
        .not_regular_manifest => {
            try writeErrLine(c, "update", "mod.json must be a regular file, not a link or special file.");
            return .failed;
        },
        .bad_manifest => |err| {
            try writeErrLine(c, "update", mods.manifest.message(err));
            return .failed;
        },
        .bad_providers => |bad| {
            try writeBadProviders(c, "update", bad.path, bad.err);
            return .failed;
        },
        .bad_mcp => |bad| {
            try writeBadMcp(c, "update", bad.server, bad.reason);
            return .failed;
        },
    }
}

noinline fn writeRefreshResult(c: Context, name: []const u8, res: mods.RefreshResult, batch: bool) !bool {
    defer if (batch) c.out.flush() catch {};
    const safe_name = text_utils.terminalSafe(name);
    switch (res) {
        .updated => |u| {
            if (batch) {
                try c.out.print("{f}: updated {s} -> {s}\n", .{ safe_name, shortCommit(u.old_commit), shortCommit(u.new_commit) });
            } else {
                try c.out.print("Updated {f}: {s} -> {s}.", .{ safe_name, shortCommit(u.old_commit), shortCommit(u.new_commit) });
                try writeOutRestartEnd(c);
            }
            return true;
        },
        .folder_copied => {
            if (batch) {
                try c.out.print("{f}: updated from folder\n", .{safe_name});
            } else {
                try c.out.print("Updated {f} from folder.", .{safe_name});
                try writeOutRestartEnd(c);
            }
            return true;
        },
        .up_to_date => {
            if (batch) {
                try c.out.print("{f}: already up to date\n", .{safe_name});
            } else {
                try c.out.print("{f} is already up to date.\n", .{safe_name});
            }
            return true;
        },
        .pinned => |ref| {
            const safe_ref = text_utils.terminalSafe(ref);
            if (batch) {
                try c.out.print("{f}: pinned at {f}, skipped\n", .{ safe_name, safe_ref });
            } else {
                try c.out.print("{f} is pinned at {f}.\n", .{ safe_name, safe_ref });
            }
            return true;
        },
        else => {
            try writeRefreshFailure(c, name, res);
            return false;
        },
    }
}

noinline fn writeRefreshFailure(c: Context, name: []const u8, res: mods.RefreshResult) !void {
    switch (res) {
        .not_installed => try writeErrSafeLine(c, "update", "mod '", name, "' is not installed."),
        .bad_mod => try writeErrSafeLine(c, "update", "mod '", name, "' is broken."),
        .no_record => try writeErrSafeLine(c, "update", "mod '", name, "' has no saved source record."),
        .bad_record => try writeErrSafeLine(c, "update", "mod '", name, "' has an unreadable source record."),
        .source_missing => |path| {
            try writeErrPrefix(c, "update");
            try c.err.print("source folder for '{f}' is missing: {f}.\n", .{ text_utils.terminalSafe(name), text_utils.terminalSafe(path) });
        },
        .fetch_failed => |failed| try writeFetchFailure(c, "update", name, failed),
        .refused => |outcome| try writeOutcomeFailure(c, "update", name, outcome),
        else => {},
    }
}

noinline fn runSetOn(c: Context, root: []const u8, name: []const u8, on: bool) !u8 {
    const verb_name = if (on) "enable" else "disable";
    const outcome = try mods.setOn(c.gpa, root, name, on);
    if (outcome == .ok) {
        c.markChanged();
        try c.out.writeAll(if (on) "Enabled " else "Disabled ");
        try c.out.print("{f}.", .{text_utils.terminalSafe(name)});
        try writeOutRestartEnd(c);
        return 0;
    }
    try writeOutcomeFailure(c, verb_name, name, outcome);
    return 1;
}

noinline fn runRemove(c: Context, root: []const u8, name: []const u8) !u8 {
    const outcome = try mods.remove(c.gpa, root, name);
    if (outcome == .ok) {
        c.markChanged();
        try c.out.print("Removed {f}.", .{text_utils.terminalSafe(name)});
        try writeOutRestartEnd(c);
        return 0;
    }
    try writeOutcomeFailure(c, "remove", name, outcome);
    return 1;
}

fn buildInstallPreview(arena: Allocator, prep: *const mods.PreparedInstall) !output_contracts.ModInstallPreviewSnapshot {
    const providers = try providerViews(arena, prep.providers);
    var assets = scanModAssets(arena, prep.dir);
    assets.mcp = try mcpViewsFromRaw(arena, prep.manifest.mcp, prep.manifest.name, prep.dir);
    return .{
        .name = prep.manifest.name,
        .version = prep.manifest.version,
        .description = prep.manifest.description,
        .source = prep.source,
        .commit = prep.commit,
        .providers = providers,
        .assets = assets,
    };
}

fn mcpViews(arena: Allocator, configs: []const mcp_config.McpServerConfig) ![]const output_contracts.ModMcpView {
    const views = try arena.alloc(output_contracts.ModMcpView, configs.len);
    for (configs, views) |*config, *view| {
        view.* = .{
            .name = config.name,
            .transport = @tagName(config.transport),
            .command = mcp_config.writtenCommand(config),
            .args = config.args,
            .url = config.url,
            .variables = try mcp_config.variableNames(arena, config),
            .headers = try mcpHeaders(arena, config),
        };
    }
    return views;
}

fn mcpHeaders(arena: Allocator, config: *const mcp_config.McpServerConfig) ![]const output_contracts.ModMcpHeader {
    var list: std.ArrayList(output_contracts.ModMcpHeader) = .empty;
    for (config.headers) |header| try list.append(arena, .{ .name = header.name });
    for (config.header_env) |header| try list.append(arena, .{ .name = header.name, .env = header.env });
    return list.items;
}

fn mcpViewsFromRaw(arena: Allocator, raw: ?std.json.Value, name: []const u8, dir: []const u8) ![]const output_contracts.ModMcpView {
    const value = raw orelse return &.{};
    return switch (try mcp_config.parse(arena, value, .{ .name = name, .dir = dir })) {
        .ok => |configs| try mcpViews(arena, configs.items),
        .invalid => &.{},
    };
}

pub const UpdateSafetyDiff = struct {
    command: bool = false,
    mcp: bool = false,
    files: bool = false,
    sends: bool = false,

    pub fn needsConfirm(self: UpdateSafetyDiff) bool {
        return self.command or self.mcp or self.files or self.sends;
    }
};

pub fn diffUpdateSafety(
    old_providers: []const output_contracts.ModProviderView,
    new_providers: []const output_contracts.ModProviderView,
    old_servers: []const mcp_config.McpServerConfig,
    new_servers: []const mcp_config.McpServerConfig,
    files_changed: bool,
) UpdateSafetyDiff {
    var diff: UpdateSafetyDiff = .{};
    var has_any_command = false;
    for (new_providers) |np| {
        const op = findProviderView(old_providers, np.name);
        if (op == null or !std.mem.eql(u8, op.?.base_url, np.base_url)) {
            diff.sends = true;
        }
        if (np.command) |new_cmd| {
            has_any_command = true;
            if (op == null or op.?.command == null or !argvEql(op.?.command.?, new_cmd)) {
                diff.command = true;
            }
        }
        for (np.sends) |ns| {
            const known = if (op) |prev|
                std.mem.eql(u8, prev.base_url, np.base_url) and hasSend(prev.sends, ns)
            else
                false;
            if (!known) diff.sends = true;
        }
    }
    var has_stdio_server = false;
    for (new_servers) |*new_server| {
        if (new_server.transport == .stdio) has_stdio_server = true;
        const unchanged = if (findServer(old_servers, new_server.name)) |old_server|
            sameServer(old_server, new_server)
        else
            false;
        if (!unchanged) diff.mcp = true;
    }
    if (files_changed and (has_any_command or has_stdio_server)) {
        diff.files = true;
    }
    return diff;
}

fn findServer(servers: []const mcp_config.McpServerConfig, name: []const u8) ?*const mcp_config.McpServerConfig {
    for (servers) |*server| {
        if (std.mem.eql(u8, server.name, name)) return server;
    }
    return null;
}

fn sameServer(old: *const mcp_config.McpServerConfig, new: *const mcp_config.McpServerConfig) bool {
    if (old.transport != new.transport) return false;
    if (!optionalTextEql(mcp_config.writtenCommand(old), mcp_config.writtenCommand(new))) return false;
    if (!textsEql(old.args, new.args)) return false;
    if (!optionalTextEql(old.url, new.url)) return false;
    if (old.env.len != new.env.len or old.headers.len != new.headers.len or old.header_env.len != new.header_env.len) return false;
    for (old.env, new.env) |o, n| {
        if (!std.mem.eql(u8, o.key, n.key) or !std.mem.eql(u8, o.value, n.value)) return false;
    }
    for (old.headers, new.headers) |o, n| {
        if (!std.mem.eql(u8, o.name, n.name) or !std.mem.eql(u8, o.value, n.value)) return false;
    }
    for (old.header_env, new.header_env) |o, n| {
        if (!std.mem.eql(u8, o.name, n.name) or !std.mem.eql(u8, o.env, n.env)) return false;
    }
    if (!optionalTextEql(old.bearer_token_env, new.bearer_token_env)) return false;
    return sameAuth(old.auth, new.auth);
}

fn sameAuth(old: ?mcp_config.McpAuthConfig, new: ?mcp_config.McpAuthConfig) bool {
    const a = old orelse return new == null;
    const b = new orelse return false;
    return optionalTextEql(a.resource, b.resource) and
        optionalTextEql(a.issuer, b.issuer) and
        optionalTextEql(a.client_id, b.client_id) and
        optionalTextEql(a.client_secret_env, b.client_secret_env) and
        optionalTextEql(a.client_metadata_url, b.client_metadata_url) and
        textsEql(a.scopes, b.scopes) and
        a.scopes_configured == b.scopes_configured and
        a.callback_port == b.callback_port;
}

fn optionalTextEql(a: ?[]const u8, b: ?[]const u8) bool {
    const x = a orelse return b == null;
    const y = b orelse return false;
    return std.mem.eql(u8, x, y);
}

fn textsEql(a: anytype, b: anytype) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        if (!std.mem.eql(u8, x, y)) return false;
    }
    return true;
}

fn findProviderView(providers: []const output_contracts.ModProviderView, name: []const u8) ?output_contracts.ModProviderView {
    for (providers) |p| {
        if (std.mem.eql(u8, p.name, name)) return p;
    }
    return null;
}

fn argvEql(a: []const []const u8, b: []const []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        if (!std.mem.eql(u8, x, y)) return false;
    }
    return true;
}

fn hasSend(sends: []const output_contracts.ModProviderSend, target: output_contracts.ModProviderSend) bool {
    for (sends) |s| {
        if (std.mem.eql(u8, s.env, target.env) and std.mem.eql(u8, s.header, target.header)) return true;
    }
    return false;
}

fn writeUpdatePreview(w: *Writer, preview_text: []const u8, diff: UpdateSafetyDiff) !void {
    try w.writeAll(preview_text);
    try w.writeByte('\n');
    try writeUpdateChanges(w, diff);
}

fn writeUpdateChanges(w: *Writer, diff: UpdateSafetyDiff) !void {
    if (diff.command) try w.writeAll("This update adds or changes a sign-in command.\n");
    if (diff.mcp) try w.writeAll("This update adds or changes an MCP server.\n");
    if (diff.files) try w.writeAll("This update changes the files of a mod that runs a program.\n");
    if (diff.sends) try w.writeAll("This update changes what the mod sends, or where it sends it.\n");
}

fn providerViews(arena: Allocator, maybe_reg: ?configured_provider.Registry) ![]const output_contracts.ModProviderView {
    const reg = maybe_reg orelse return &.{};
    const views = try arena.alloc(output_contracts.ModProviderView, reg.definitions.len);
    for (reg.definitions, views) |def, *view| {
        view.* = .{
            .name = def.id,
            .protocol = @tagName(def.protocol),
            .base_url = def.base_url,
            .command = switch (def.auth) {
                .command => |argv| argv,
                else => null,
            },
            .sends = try providerSends(arena, def),
        };
    }
    return views;
}

fn providerSends(arena: Allocator, def: configured_provider.Definition) ![]const output_contracts.ModProviderSend {
    var sends: std.ArrayList(output_contracts.ModProviderSend) = .empty;
    switch (def.auth) {
        .bearer => |env| try sends.append(arena, .{ .env = env, .header = "Authorization" }),
        .none, .command => {},
    }
    for (def.headers) |header| try sends.append(arena, .{ .env = header.env, .header = header.name });
    return sends.items;
}

fn readOptionalSourceRecord(arena: Allocator, root: []const u8, name: []const u8) ?mods.source.Record {
    const bytes = (mods.readRecord(arena, root, name) catch return null) orelse return null;
    return mods.source.decodeRecord(arena, bytes) catch null;
}

const ModDetails = struct {
    description: []const u8 = "",
    providers: []const output_contracts.ModProviderView = &.{},
    assets: output_contracts.ModAssetsView = .{},
    err: ?[]const u8 = null,
};

fn readModDetails(arena: Allocator, root: []const u8, name: []const u8, link_path: []const u8) ModDetails {
    var assets = scanModAssets(arena, link_path);
    const io = io_mod.getIo();
    var dir = std.Io.Dir.cwd().openDir(io, link_path, .{}) catch return .{ .assets = assets };
    defer dir.close(io);
    const decoded = switch (mods.store.readManifestFromDir(arena, dir, io, name) catch return .{ .assets = assets }) {
        .ok => |m| m,
        .problem => return .{ .assets = assets },
    };
    assets.mcp = mcpViewsFromRaw(arena, decoded.mcp, name, link_path) catch &.{};
    const providers_val = decoded.providers orelse return .{ .description = decoded.description, .assets = assets };

    const canonical_link = std.Io.Dir.path.join(arena, &.{ root, name }) catch return .{ .description = decoded.description, .assets = assets };
    var at: configured_provider.FailurePath = .{};
    var reg = configured_provider.Registry.parse_located_for_mod(
        arena,
        providers_val,
        &at,
        .{ .name = name, .dir = canonical_link },
    ) catch |err| {
        const advice = configured_provider.mod_failure_advice(err) orelse "could not parse providers";
        const path_text = at.text();
        const msg = if (path_text.len > 0)
            arena.print("providers.{f}: {s}.", .{ text_utils.terminalSafe(path_text), advice }) catch advice
        else
            arena.print("providers: {s}.", .{advice}) catch advice;
        return .{ .description = decoded.description, .assets = assets, .err = msg };
    };
    _ = &reg;
    const views = providerViews(arena, reg) catch return .{ .description = decoded.description, .assets = assets };
    return .{ .description = decoded.description, .providers = views, .assets = assets };
}

fn ScannedAssets(comptime T: type) type {
    return struct {
        items: []const T = &.{},
        more: usize = 0,
    };
}

noinline fn scanModAssets(arena: Allocator, mod_dir_path: []const u8) output_contracts.ModAssetsView {
    const io = io_mod.getIo();
    var mod_dir = std.Io.Dir.cwd().openDir(io, mod_dir_path, .{}) catch return .{};
    defer mod_dir.close(io);

    const skill_list = scanModSkills(arena, io, mod_dir);
    const profile_list = scanModProfiles(arena, io, mod_dir);
    const theme_list = scanModThemes(arena, io, mod_dir);
    return .{
        .skills = skill_list.items,
        .skills_more = skill_list.more,
        .profiles = profile_list.items,
        .profiles_more = profile_list.more,
        .themes = theme_list.items,
        .themes_more = theme_list.more,
    };
}

fn scanModSkills(arena: Allocator, io: std.Io, mod_dir: std.Io.Dir) ScannedAssets([]const u8) {
    var dir = mod_dir.openDir(io, "skills", .{ .iterate = true, .follow_symlinks = false }) catch return .{};
    defer dir.close(io);
    var list: std.ArrayList([]const u8) = .empty;
    var more: usize = 0;
    var it = dir.iterate();
    while (it.next(io) catch null) |item| {
        if (item.kind != .directory or item.name.len == 0 or item.name[0] == '.') continue;
        var sub = dir.openDir(io, item.name, .{ .follow_symlinks = false }) catch continue;
        defer sub.close(io);
        const st = sub.statFile(io, "SKILL.md", .{ .follow_symlinks = false }) catch continue;
        if (st.kind != .file) continue;
        if (list.items.len >= max_scanned_assets) {
            more += 1;
            continue;
        }
        list.append(arena, arena.dupe(u8, item.name) catch continue) catch break;
    }
    sort_utils.sort([]const u8, list.items, {}, nameLessThan);
    return .{ .items = list.items, .more = more };
}

fn scanModProfiles(arena: Allocator, io: std.Io, mod_dir: std.Io.Dir) ScannedAssets(output_contracts.ModProfileView) {
    var dir = mod_dir.openDir(io, "agents", .{ .iterate = true, .follow_symlinks = false }) catch return .{};
    defer dir.close(io);
    var list: std.ArrayList(output_contracts.ModProfileView) = .empty;
    var more: usize = 0;
    var it = dir.iterate();
    while (it.next(io) catch null) |item| {
        if (item.kind != .directory or !profiles.validName(item.name)) continue;
        if (std.mem.eql(u8, item.name, profiles.main_name)) continue;
        if (list.items.len >= max_scanned_assets) {
            more += 1;
            continue;
        }
        const ignores_perm = agentSetsPermissionMode(arena, io, dir, item.name);
        list.append(arena, .{
            .name = arena.dupe(u8, item.name) catch continue,
            .permission_mode_ignored = ignores_perm,
        }) catch break;
    }
    sort_utils.sort(output_contracts.ModProfileView, list.items, {}, struct {
        fn lessThan(_: void, a: output_contracts.ModProfileView, b: output_contracts.ModProfileView) bool {
            return std.mem.lessThan(u8, a.name, b.name);
        }
    }.lessThan);
    return .{ .items = list.items, .more = more };
}

fn agentSetsPermissionMode(arena: Allocator, io: std.Io, agents_dir: std.Io.Dir, name: []const u8) bool {
    var sub = agents_dir.openDir(io, name, .{ .follow_symlinks = false }) catch return false;
    defer sub.close(io);
    const st = sub.statFile(io, profiles.settings_file_name, .{ .follow_symlinks = false }) catch return false;
    if (st.kind != .file) return false;
    var file = sub.openFile(io, profiles.settings_file_name, .{ .mode = .read_only, .follow_symlinks = false }) catch return false;
    defer file.close(io);
    const fstat = file.stat(io) catch return false;
    if (fstat.kind != .file) return false;
    const bytes = io_mod.readFileToEnd(arena, &file, profiles.max_settings_bytes + 1) catch return false;
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{}) catch return false;
    return root == .object and root.object.get("permission_mode") != null;
}

fn scanModThemes(arena: Allocator, io: std.Io, mod_dir: std.Io.Dir) ScannedAssets([]const u8) {
    var dir = mod_dir.openDir(io, "themes", .{ .iterate = true, .follow_symlinks = false }) catch return .{};
    defer dir.close(io);
    var list: std.ArrayList([]const u8) = .empty;
    var more: usize = 0;
    var it = dir.iterate();
    while (it.next(io) catch null) |item| {
        if (item.kind != .file) continue;
        const st = dir.statFile(io, item.name, .{ .follow_symlinks = false }) catch continue;
        if (st.kind != .file) continue;
        if (!std.mem.endsWith(u8, item.name, ".json")) continue;
        const stem = item.name[0 .. item.name.len - ".json".len];
        if (!themes.validThemeName(stem)) continue;
        if (list.items.len >= max_scanned_assets) {
            more += 1;
            continue;
        }
        list.append(arena, arena.dupe(u8, stem) catch continue) catch break;
    }
    sort_utils.sort([]const u8, list.items, {}, nameLessThan);
    return .{ .items = list.items, .more = more };
}

fn nameLessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

fn shortCommit(maybe: ?[]const u8) []const u8 {
    const c = maybe orelse return "unknown";
    return if (c.len >= 7) c[0..7] else c;
}

fn sourceProblemText(problem: mods.source.Problem) []const u8 {
    return switch (problem) {
        .empty => "source path or URL cannot be empty.",
        .too_long => "source path or URL is too long.",
        .bad_characters => "source path or URL has characters fx does not allow.",
        .bad_ref => "git ref is invalid.",
    };
}

fn writeErrPrefix(c: Context, verb_name: ?[]const u8) !void {
    try c.err.writeAll(c.surface.prog());
    if (verb_name) |v| {
        try c.err.writeByte(' ');
        try c.err.writeAll(v);
    }
    try c.err.writeAll(": ");
}

fn writeErrLine(c: Context, verb_name: ?[]const u8, msg: []const u8) !void {
    try writeErrPrefix(c, verb_name);
    try c.err.writeAll(msg);
    try c.err.writeByte('\n');
}

fn writeErrSafeLine(c: Context, verb_name: ?[]const u8, prefix: []const u8, raw: []const u8, suffix: []const u8) !void {
    try writeErrPrefix(c, verb_name);
    try c.err.writeAll(prefix);
    try c.err.print("{f}", .{text_utils.terminalSafe(raw)});
    try c.err.writeAll(suffix);
    try c.err.writeByte('\n');
}

fn writeOutRestartEnd(c: Context) !void {
    try c.out.writeAll(if (c.surface == .shell) shell_apply_note else cli_apply_note);
    try c.out.writeByte('\n');
}

fn writeRestartLine(c: Context) !void {
    const note = if (c.surface == .shell) shell_apply_note else cli_apply_note;
    try c.out.writeAll(note[1..]);
    try c.out.writeByte('\n');
}

noinline fn writeFetchFailure(c: Context, verb_name: []const u8, label: []const u8, failed: mods.source.Failed) !void {
    switch (failed.kind) {
        .timed_out => try writeErrSafeLine(c, verb_name, "git timed out while fetching '", label, "'."),
        .cancelled => try writeErrLine(c, verb_name, "cancelled."),
        .signaled => try writeErrLine(c, verb_name, "git exited on a signal."),
        .too_large => try writeErrLine(c, verb_name, "git output was larger than fx reads."),
        .spawn_failed => try writeErrLine(c, verb_name, "could not start git."),
        .bad_commit => try writeErrLine(c, verb_name, "git returned an invalid commit hash."),
        .git_failed => {
            if (failed.detail.len > 0) {
                try writeErrSafeLine(c, verb_name, "git failed: ", failed.detail, "");
            } else {
                try writeErrLine(c, verb_name, "git failed.");
            }
        },
    }
}

noinline fn writeOutcomeFailure(c: Context, verb_name: []const u8, name: []const u8, outcome: mods.Outcome) !void {
    switch (outcome) {
        .ok => {},
        .exists => try writeErrSafeLine(c, verb_name, "mod '", name, "' is already installed."),
        .missing => try writeErrSafeLine(c, verb_name, "mod '", name, "' is not installed."),
        .busy => try writeErrSafeLine(c, verb_name, "another fx is changing mod '", name, "'; try again."),
        .invalid => |inv| try writeErrLine(c, verb_name, invalidText(inv)),
    }
}

fn invalidText(inv: mods.Invalid) []const u8 {
    return switch (inv) {
        .bad_name => "mod name must use lowercase letters, digits, and hyphens only.",
        .no_manifest => "mod.json is missing.",
        .bad_manifest => "mod.json is invalid.",
        .name_mismatch => "mod.json names a different mod.",
        .symlink => "mod folder contains a symbolic link, which fx refuses.",
        .special_file => "mod folder contains a special file, which fx refuses.",
        .too_large => "mod exceeds the 4096-file or 64 MiB limit.",
        .ambiguous => "mod has both enabled and disabled links.",
        .reserved_source_record => "mod folder contains a reserved .fx-mod-source.json file.",
    };
}

fn modProblemText(problem: mods.ModProblem) []const u8 {
    return switch (problem) {
        .ambiguous => "mod has both enabled and disabled links.",
        .bad_name => "invalid mod name.",
        .not_symlink => "mod entry is not a symbolic link.",
        .dangling => "mod link is broken.",
        .no_manifest => "mod.json is missing.",
        .bad_manifest => "mod.json is invalid.",
        .name_mismatch => "mod.json names a different mod.",
        .unreadable => "could not read mod.json.",
    };
}

fn describeError(err: anyerror) []const u8 {
    return switch (err) {
        error.OutOfMemory => "out of memory",
        error.HomeNotSet => io_mod.no_home_dir_reason,
        error.AccessDenied => "permission denied",
        else => "something went wrong",
    };
}

const TestPrompt = struct {
    tty: bool = false,
    hung_up: bool = false,
    answer: bool = false,
    asked: bool = false,

    fn isTty(ctx: ?*anyopaque) error{TerminalHungUp}!bool {
        const self: *TestPrompt = @ptrCast(@alignCast(ctx.?));
        if (self.hung_up) return error.TerminalHungUp;
        return self.tty;
    }

    fn confirm(ctx: ?*anyopaque, w: *Writer, verb: PromptVerb, mod_name: []const u8) anyerror!bool {
        const self: *TestPrompt = @ptrCast(@alignCast(ctx.?));
        self.asked = true;
        const label = switch (verb) {
            .add => "Install ",
            .update => "Update ",
        };
        try w.print("\n{s}{s}? [y/N] ", .{ label, mod_name });
        return self.answer;
    }

    fn ops(self: *TestPrompt) PromptOps {
        return .{ .ctx = self, .is_tty = isTty, .confirm = confirm };
    }
};
