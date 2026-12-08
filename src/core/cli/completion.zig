const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const cold_blob = @import("../shared/cold_blob.zig");
const command_specs = @import("../slash_commands/command_specs.zig");
const cli_config = @import("cli_config.zig");
const cli_flags = @import("cli_flags.zig");
const settings_keys = @import("../config/settings_keys.zig");

const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const OptionDoc = command_specs.OptionDoc;
const PackedOptionList = command_specs.PackedOptionList;
const PackedSubcommand = command_specs.PackedSubcommand;

pub const Shell = enum { bash, zsh, fish };

pub fn parseShell(name: []const u8) ?Shell {
    return std.meta.stringToEnum(Shell, name);
}

const Entry = struct {
    name: []const u8,
    description: []const u8,
};

const Node = struct {
    path: []const u8,
    words: std.ArrayList(Entry) = .empty,
    flags: std.ArrayList(Entry) = .empty,
    keys: KeyList = .none,
};

const KeyList = enum { none, all, settable };

const ValueList = struct {
    flag: []const u8,
    values: []const []const u8,
};

const Model = struct {
    nodes: std.ArrayList(Node) = .empty,
    value_flags: std.ArrayList([]const u8) = .empty,
    values: std.ArrayList(ValueList) = .empty,
    setting_keys: std.ArrayList([]const u8) = .empty,
    settable_keys: std.ArrayList([]const u8) = .empty,

    fn addSettingKey(self: *Model, arena: Allocator, key: []const u8) !void {
        try self.setting_keys.append(arena, key);
        if (cli_config.settable(key)) try self.settable_keys.append(arena, key);
    }

    fn node(self: *Model, arena: Allocator, path: []const u8) !*Node {
        for (self.nodes.items) |*existing| {
            if (std.mem.eql(u8, existing.path, path)) return existing;
        }
        try self.nodes.append(arena, .{ .path = path });
        return &self.nodes.items[self.nodes.items.len - 1];
    }

    fn noteFlag(self: *Model, arena: Allocator, name: []const u8, takes_value: bool, values: []const []const u8) !void {
        if (takes_value and !contains(self.value_flags.items, name)) try self.value_flags.append(arena, name);
        if (values.len == 0) return;
        for (self.values.items) |entry| {
            if (std.mem.eql(u8, entry.flag, name)) return;
        }
        try self.values.append(arena, .{ .flag = name, .values = values });
    }
};

fn contains(list: []const []const u8, item: []const u8) bool {
    for (list) |existing| {
        if (std.mem.eql(u8, existing, item)) return true;
    }
    return false;
}

fn addEntry(arena: Allocator, list: *std.ArrayList(Entry), entry: Entry) !void {
    for (list.items) |existing| {
        if (std.mem.eql(u8, existing.name, entry.name)) return;
    }
    try list.append(arena, entry);
}

pub fn fixedValues(arena: Allocator, doc: OptionDoc) ![]const []const u8 {
    if (doc.values.len > 0) return doc.values;
    return placeholderValues(arena, doc.flag);
}

fn placeholderValues(arena: Allocator, usage: []const u8) ![]const []const u8 {
    const space = std.mem.findScalarLast(u8, usage, ' ') orelse return &.{};
    var placeholder = usage[space + 1 ..];
    if (placeholder.len < 2) return &.{};
    const open = placeholder[0];
    const close = placeholder[placeholder.len - 1];
    if (!((open == '<' and close == '>') or (open == '[' and close == ']'))) return &.{};
    placeholder = placeholder[1 .. placeholder.len - 1];
    if (std.mem.findScalar(u8, placeholder, '|') == null) return &.{};
    var list: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, placeholder, '|');
    while (it.next()) |alternative| {
        if (alternative.len == 0 or std.mem.findAny(u8, alternative, "<>[] ") != null) continue;
        try list.append(arena, alternative);
    }
    return list.items;
}

fn packedOptionValues(arena: Allocator, options: PackedOptionList, index: usize) ![]const []const u8 {
    const packed_values = options.valuesBytes(index);
    if (packed_values.len > 0) {
        var list: std.ArrayList([]const u8) = .empty;
        var iter: command_specs.PackedWordIter = .{ .bytes = packed_values };
        while (iter.next()) |word| try list.append(arena, word);
        return list.items;
    }
    return placeholderValues(arena, options.flag(index));
}

fn addOptions(model: *Model, arena: Allocator, target: *Node, options: PackedOptionList) !void {
    for (0..options.len()) |index| {
        if (options.replacement(index) != null or options.hidden(index)) continue;
        const flag = options.flag(index);
        const name = cli_flags.flagName(flag);
        if (!std.mem.startsWith(u8, name, "-") or std.mem.eql(u8, name, "--")) continue;
        try addEntry(arena, &target.flags, .{ .name = name, .description = options.description(index) });
        try model.noteFlag(arena, name, cli_flags.takesValue(flag), try packedOptionValues(arena, options, index));
    }
}

const help_flag: Entry = .{ .name = "--help", .description = "Show help for this command" };

fn addSubcommands(
    model: *Model,
    arena: Allocator,
    registry: command_specs.TopLevelRegistry,
    parent_path: []const u8,
    subcommands: []const PackedSubcommand,
) !void {
    for (subcommands) |sub| {
        const name = sub.name(registry.blob);
        {
            const parent = try model.node(arena, parent_path);
            try addEntry(arena, &parent.words, .{ .name = name, .description = sub.description.slice(registry.blob) });
        }
        const path = try fmt_rt.allocPrint(arena, "{s} {s}", .{ parent_path, name });
        const child = try model.node(arena, path);
        try addOptions(model, arena, child, registry.subcommandOptions(sub));
        try addEntry(arena, &child.flags, help_flag);
        if (sub.takesSettingKey(registry.blob)) child.keys = if (sub.settable_key) .settable else .all;
        try addSubcommands(model, arena, registry, path, registry.subcommandChildren(sub));
    }
}

fn addTopLevelFlag(model: *Model, arena: Allocator, root: *Node, blob: []const u8, flag: command_specs.PackedFlag, values_by_flag: []const ValueList) !void {
    const usage = flag.usage.slice(blob);
    const description = flag.description.slice(blob);
    const takes_value = std.mem.findScalarLast(u8, usage, ' ') != null and
        std.mem.findAny(u8, usage, "<[") != null;
    var values = try placeholderValues(arena, usage);
    var parts = std.mem.splitSequence(u8, usage, ", ");
    while (parts.next()) |part| {
        const end = std.mem.findScalar(u8, part, ' ') orelse part.len;
        const name = part[0..end];
        if (!std.mem.startsWith(u8, name, "-")) continue;
        for (values_by_flag) |entry| {
            if (values.len == 0 and std.mem.eql(u8, entry.flag, name)) values = entry.values;
        }
        if (std.mem.startsWith(u8, name, "--")) {
            try addEntry(arena, &root.flags, .{ .name = name, .description = description });
        }
        try model.noteFlag(arena, name, takes_value, values);
    }
}

fn buildModel(arena: Allocator, registry: command_specs.TopLevelRegistry, launch_options: PackedOptionList) !Model {
    var model: Model = .{};
    _ = try model.node(arena, "");

    for (registry.specs) |spec| {
        if (registry.skipsKind(spec.kind) or spec.hidden_from_top_level_help) continue;
        const token = spec.token.slice(registry.blob);
        {
            const root = try model.node(arena, "");
            try addEntry(arena, &root.words, .{ .name = token, .description = spec.summary.slice(registry.blob) });
        }
        const command = try model.node(arena, token);
        try addOptions(&model, arena, command, registry.specOptions(spec));
        try addEntry(arena, &command.flags, help_flag);
        try addSubcommands(&model, arena, registry, token, registry.specSubcommands(spec));
    }

    var launch_model: Model = .{};
    var scratch: Node = .{ .path = "" };
    try addOptions(&launch_model, arena, &scratch, launch_options);
    const root = try model.node(arena, "");
    for (registry.flags) |flag| try addTopLevelFlag(&model, arena, root, registry.blob, flag, launch_model.values.items);

    for (settings_keys.keys) |key| {
        if (key.deprecated() or key.map or key.kind == .refused or key.where == .editor) continue;
        if (key.children().len == 0) {
            try model.addSettingKey(arena, key.name);
            continue;
        }
        for (key.children()) |child| {
            try model.addSettingKey(arena, try fmt_rt.allocPrint(arena, "{s}.{s}", .{ key.name, child }));
        }
    }
    return model;
}

pub fn writeScript(
    alloc: Allocator,
    writer: *Writer,
    shell: Shell,
    registry: command_specs.TopLevelRegistry,
    launch_options: PackedOptionList,
) !void {
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const model = try buildModel(arena_state.allocator(), registry, launch_options);
    try writeTemplated(writer, shell, &model);
}

const Slot = enum {
    words,
    flags,
    values,
    takes_value,
    takes_key,
    keys,
    takes_settable_key,
    settable_keys,
};

const slot_markers = [_]struct { marker: []const u8, slot: Slot }{
    .{ .marker = "@@WORDS@@", .slot = .words },
    .{ .marker = "@@FLAGS@@", .slot = .flags },
    .{ .marker = "@@VALUES@@", .slot = .values },
    .{ .marker = "@@TAKES_VALUE@@", .slot = .takes_value },
    .{ .marker = "@@TAKES_KEY@@", .slot = .takes_key },
    .{ .marker = "@@KEYS@@", .slot = .keys },
    .{ .marker = "@@TAKES_SETTABLE_KEY@@", .slot = .takes_settable_key },
    .{ .marker = "@@SETTABLE_KEYS@@", .slot = .settable_keys },
};

fn writeTemplated(w: *Writer, shell: Shell, model: *const Model) !void {
    var rest = cold_blob.completion_scripts.slice(@backingInt(shell));
    for (slot_markers) |entry| {
        const at = std.mem.find(u8, rest, entry.marker) orelse unreachable;
        try w.writeAll(rest[0..at]);
        try writeSlot(w, shell, model, entry.slot);
        rest = rest[at + entry.marker.len ..];
    }
    try w.writeAll(rest);
}

fn writeSlot(w: *Writer, shell: Shell, model: *const Model, slot: Slot) !void {
    switch (slot) {
        .words => for (model.nodes.items) |n| {
            if (n.words.items.len == 0) continue;
            try writeEntryCase(w, shell, n.path, n.words.items);
        },
        .flags => for (model.nodes.items) |n| {
            if (n.flags.items.len == 0) continue;
            try writeEntryCase(w, shell, n.path, n.flags.items);
        },
        .values => for (model.values.items) |entry| {
            switch (shell) {
                .bash => {
                    try fmt_rt.print(w, "        {s}) echo '", .{entry.flag});
                    try writeWords(w, entry.values);
                    try w.writeAll("' ;;\n");
                },
                .zsh => {
                    try fmt_rt.print(w, "        {s}) reply=(", .{entry.flag});
                    try writeWords(w, entry.values);
                    try w.writeAll(") ;;\n");
                },
                .fish => {
                    try fmt_rt.print(w, "        case {s}\n            printf '%s\\n' ", .{entry.flag});
                    try writeWords(w, entry.values);
                    try w.writeByte('\n');
                },
            }
        },
        .takes_value => switch (shell) {
            .bash, .zsh => try writeAlternatives(w, model.value_flags.items, false),
            .fish => try writeWords(w, model.value_flags.items),
        },
        .takes_key => switch (shell) {
            .bash, .zsh => try writeKeyPaths(w, model, true, .all),
            .fish => try writeFishKeyPaths(w, model, .all),
        },
        .keys => try writeWords(w, model.setting_keys.items),
        .takes_settable_key => switch (shell) {
            .bash, .zsh => try writeKeyPaths(w, model, true, .settable),
            .fish => try writeFishKeyPaths(w, model, .settable),
        },
        .settable_keys => try writeWords(w, model.settable_keys.items),
    }
}

fn writeEntryCase(w: *Writer, shell: Shell, path: []const u8, entries: []const Entry) !void {
    switch (shell) {
        .bash => {
            try fmt_rt.print(w, "        '{s}') echo '", .{path});
            try writeNames(w, entries);
            try w.writeAll("' ;;\n");
        },
        .zsh => {
            try fmt_rt.print(w, "        '{s}') reply=(", .{path});
            try writeZshEntries(w, entries);
            try w.writeAll(") ;;\n");
        },
        .fish => {
            try fmt_rt.print(w, "        case '{s}'\n            printf '%s\\t%s\\n'", .{path});
            try writeFishEntries(w, entries);
            try w.writeByte('\n');
        },
    }
}

fn writeNames(w: *Writer, entries: []const Entry) !void {
    for (entries, 0..) |entry, i| {
        if (i > 0) try w.writeByte(' ');
        try w.writeAll(entry.name);
    }
}

fn writeWords(w: *Writer, words: []const []const u8) !void {
    for (words, 0..) |word, i| {
        if (i > 0) try w.writeByte(' ');
        try w.writeAll(word);
    }
}

fn writeAlternatives(w: *Writer, words: []const []const u8, quote: bool) !void {
    if (words.len == 0) return w.writeAll("''");
    for (words, 0..) |word, i| {
        if (i > 0) try w.writeByte('|');
        if (quote) try fmt_rt.print(w, "'{s}'", .{word}) else try w.writeAll(word);
    }
}

fn writeFishKeyPaths(w: *Writer, model: *const Model, list: KeyList) !void {
    var first = true;
    for (model.nodes.items) |n| {
        if (n.keys != list) continue;
        if (!first) try w.writeByte(' ');
        first = false;
        try fmt_rt.print(w, "'{s}'", .{n.path});
    }
}

fn writeKeyPaths(w: *Writer, model: *const Model, quote: bool, list: KeyList) !void {
    var first = true;
    for (model.nodes.items) |n| {
        if (n.keys != list) continue;
        if (!first) try w.writeByte('|');
        first = false;
        if (quote) try fmt_rt.print(w, "'{s}'", .{n.path}) else try w.writeAll(n.path);
    }
    if (first) try w.writeAll("''");
}

fn writeZshEntries(w: *Writer, entries: []const Entry) !void {
    for (entries, 0..) |entry, i| {
        if (i > 0) try w.writeByte(' ');
        try w.writeByte('\'');
        try writeEscaped(w, entry.name, .zsh_name);
        if (entry.description.len > 0) {
            try w.writeByte(':');
            try writeEscaped(w, entry.description, .zsh);
        }
        try w.writeByte('\'');
    }
}

fn writeFishEntries(w: *Writer, entries: []const Entry) !void {
    for (entries) |entry| {
        try w.writeAll(" '");
        try writeEscaped(w, entry.name, .fish);
        try w.writeAll("' '");
        try writeEscaped(w, entry.description, .fish);
        try w.writeByte('\'');
    }
}

const Quoting = enum { zsh, zsh_name, fish };

fn writeEscaped(w: *Writer, text: []const u8, quoting: Quoting) !void {
    for (text) |byte| switch (quoting) {
        .zsh, .zsh_name => switch (byte) {
            '\'' => try w.writeAll("'\\''"),
            ':' => if (quoting == .zsh_name) try w.writeAll("\\:") else try w.writeByte(':'),
            else => try w.writeByte(byte),
        },
        .fish => switch (byte) {
            '\'' => try w.writeAll("\\'"),
            '\\' => try w.writeAll("\\\\"),
            else => try w.writeByte(byte),
        },
    };
}
