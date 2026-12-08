const std = @import("std");
const model_context_encoding = @import("../shared/model_context_encoding.zig");
const text_utils = @import("../shared/text_utils.zig");
const mcp_call_capability = @import("mcp_call_capability.zig");
const core_types = @import("../shared/types.zig");
const skill_contract = @import("../skills/skill_contract.zig");
const tool_dispatch = @import("tool_dispatch.zig");
const tool_args = @import("tool_args.zig");
const build_options = @import("build_options");

const Allocator = std.mem.Allocator;

pub const built = build_options.builtin_tools;

pub const tool_name = "toolbox";

pub const call_name: ?[]const u8 = if (built) tool_name else null;

pub inline fn isCall(name: []const u8) bool {
    if (comptime call_name == null) return false;
    return std.mem.eql(u8, name, call_name.?);
}

pub inline fn isAdvertised(advertised_names: []const []const u8) bool {
    if (comptime !built) return false;
    for (advertised_names) |name| if (isCall(name)) return true;
    return false;
}

pub const replaced = [_][]const u8{ "capability_search", "mcp_select_tool", "skill" };

pub const default_behind = [_][]const u8{"install_skill"};

pub fn lookupOf(
    arena: Allocator,
    call: core_types.ToolCall,
    locations: ?*const skill_contract.Locations,
    servers: []const []const u8,
    registry: tool_dispatch.Registry,
) Allocator.Error!?core_types.ToolboxLookup {
    if (!isCall(call.name)) return null;
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, call.arguments_json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (parsed != .object) return null;
    if (parsed.object.get("search") != null) return .{ .permission = "capability_search", .target = "*" };
    const opened = parsed.object.get("open") orelse return null;
    if (opened != .string or opened.string.len == 0) return null;
    const target = opened.string;
    const kind: ?Kind = if (parsed.object.get("kind")) |value|
        if (value == .string) std.meta.stringToEnum(Kind, value.string) else null
    else
        null;
    if (kind) |chosen| return switch (chosen) {
        .skill => .{ .permission = "skill", .target = (try skillNamed(arena, locations, target)) orelse target },
        .mcp_server => .{ .permission = "mcp_select_tool", .target = target },
        .tool => if (registry.lookup(target) != null) null else .{ .permission = "mcp_select_tool", .target = target },
    };
    if (try skillNamed(arena, locations, target)) |skill| return .{ .permission = "skill", .target = skill };
    if (registry.lookup(target) != null) return null;
    if (core_types.isMcpToolName(target)) return .{ .permission = "mcp_select_tool", .target = target };
    for (servers) |server| {
        if (std.mem.eql(u8, server, target)) return .{ .permission = "mcp_select_tool", .target = target };
    }
    return .{ .permission = "skill", .target = target };
}

fn skillNamed(arena: Allocator, locations: ?*const skill_contract.Locations, target: []const u8) Allocator.Error!?[]const u8 {
    const catalog = if (locations) |value| value.* else skill_contract.Locations{};
    const is_location = std.mem.startsWith(u8, target, "skill:") or std.Io.Dir.path.isAbsolute(target);
    if (!is_location) {
        for (catalog.skills) |skill| if (std.mem.eql(u8, skill.name, target)) return skill.name;
        return null;
    }
    const path = catalog.resolve(arena, target) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return target,
    };
    for (catalog.skills) |skill| if (std.mem.eql(u8, skill.path, path)) return skill.name;
    return target;
}

pub fn runs(tool: tool_dispatch.Tool) bool {
    return tool.executor_kind != .host;
}

pub const Carried = struct {
    name: []const u8,
    arguments_json: []const u8,
    arguments_from_text: bool = false,
};

pub fn runArguments(arena: Allocator, value: std.json.Value) Allocator.Error!?std.json.Value {
    var decoded = value;
    tool_args.normalizeCompositeObjectValue(arena, &decoded) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    return if (decoded == .object) decoded else null;
}

const not_run_keys = [_][]const u8{ "open", "search", "resource", "server", "offset", "kind", "limit", "cursor" };

pub fn carriedCall(arena: Allocator, name: []const u8, arguments_json: []const u8) Allocator.Error!?Carried {
    if (!isCall(name)) return null;
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, arguments_json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (parsed != .object) return null;
    for (not_run_keys) |key| if (parsed.object.get(key) != null) return null;
    const target = parsed.object.get("run") orelse return null;
    if (target != .string or std.mem.trim(u8, target.string, " \t\r\n").len == 0) return null;
    var arguments: std.Io.Writer.Allocating = .init(arena);
    var from_text = false;
    if (parsed.object.get("arguments")) |value| {
        const object = (try runArguments(arena, value)) orelse return null;
        from_text = value == .string;
        text_utils.writeJsonCompact(object, &arguments.writer) catch return error.OutOfMemory;
    } else arguments.writer.writeAll("{}") catch return error.OutOfMemory;
    return .{ .name = target.string, .arguments_json = arguments.written(), .arguments_from_text = from_text };
}

pub fn mcpToolAlias(arena: Allocator, name: []const u8, arguments_json: ?[]const u8) Allocator.Error!?[]const u8 {
    if (core_types.isMcpToolName(name)) return name;
    const run = (try carriedCall(arena, name, arguments_json orelse return null)) orelse return null;
    return if (core_types.isMcpToolName(run.name)) run.name else null;
}

pub fn shownBuiltinRun(arena: Allocator, registry: tool_dispatch.Registry, call: core_types.ToolCall) Allocator.Error!?core_types.ToolCall {
    const run = (try carriedCall(arena, call.name, call.arguments_json)) orelse return null;
    if (isCall(run.name) or core_types.isMcpToolName(run.name)) return null;
    const tool = registry.lookup(run.name) orelse return null;
    if (!runs(tool.*)) return null;
    var shown = call;
    shown.name = tool.name;
    shown.arguments_json = run.arguments_json;
    shown.carried_by = tool_name;
    return shown;
}

pub fn isReplaced(name: []const u8) bool {
    for (replaced) |item| {
        if (std.mem.eql(u8, item, name)) return true;
    }
    return false;
}

pub const Kind = enum { skill, mcp_server, tool };

pub const Entry = struct {
    kind: Kind,
    name: []const u8,
    description: []const u8 = "",
    tool_count: ?usize = null,
    open_as: ?[]const u8 = null,
};

pub const max_menu_bytes = 32 * 1024;

pub const max_lead_bytes = 512;

pub const Bounded = struct {
    menu: []u8,
    shortened: bool,
};

pub fn renderBounded(alloc: Allocator, entries: []const Entry, limits: Limits) Allocator.Error!Bounded {
    const bound = @min(limits.max_bytes, max_menu_bytes);
    var current = limits;
    while (true) {
        const menu = try render(alloc, entries, current);
        if (menu.len <= bound or current.per_kind == 0) {
            const shortened = current.line_bytes != limits.line_bytes or current.per_kind != limits.per_kind;
            if (menu.len <= bound) return .{ .menu = menu, .shortened = shortened };
            defer alloc.free(menu);
            return .{ .menu = try alloc.dupe(u8, text_utils.utf8PrefixByBytes(menu, bound)), .shortened = true };
        }
        alloc.free(menu);
        if (current.line_bytes > 0) {
            current.line_bytes = if (current.line_bytes > 24) current.line_bytes / 2 else 0;
        } else current.per_kind /= 2;
    }
}

pub const Limits = struct {
    per_kind: usize = 60,
    line_bytes: usize = 100,
    max_bytes: usize = max_menu_bytes,
};

pub const intro =
    "Skills, MCP servers, and tools you can use through the toolbox tool are listed below; they are not in your tool list.\n" ++
    "Use toolbox with open to read a skill's instructions, see a tool's arguments, or list an MCP server's tools; with search to find skills and tools by what you need, each tool with its arguments; with run to run a tool by its name with its arguments. To use an MCP server, search it with its name as server, then run what you find. To open a name listed under two headings, add kind.\n" ++
    "Use named skills and clearly matching skills before substantive work, and read a selected skill completely, including its required references. A listed server is not a reason to use MCP.\n";

const sections = [_]struct { kind: Kind, title: []const u8, noun: []const u8 }{
    .{ .kind = .skill, .title = "Skills", .noun = "skills" },
    .{ .kind = .mcp_server, .title = "MCP servers", .noun = "MCP servers" },
    .{ .kind = .tool, .title = "Tools", .noun = "tools" },
};

pub fn render(alloc: Allocator, entries: []const Entry, limits: Limits) Allocator.Error![]u8 {
    if (entries.len == 0) return alloc.dupe(u8, "");
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    renderTo(&out.writer, entries, limits) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

pub const mcp_call_hint = if (mcp_call_capability.supported)
    "When an MCP tool's result would be large or needs filtering, run it from a shell command instead: fx mcp call TOOL_NAME '<JSON arguments>' > FILE. Only what the command prints returns to you. It works until that command ends, also after the shell call returns.\n"
else
    "";

fn renderTo(w: *std.Io.Writer, entries: []const Entry, limits: Limits) std.Io.Writer.Error!void {
    try w.writeAll(intro);
    for (entries) |entry| {
        if (entry.kind != .mcp_server) continue;
        try w.writeAll(mcp_call_hint);
        break;
    }
    try w.writeAll("<toolbox>\n");
    for (sections) |section| {
        const total = countOf(entries, section.kind);
        if (total == 0) continue;
        try w.print("{s}\n", .{section.title});
        var listed: usize = 0;
        for (entries) |entry| {
            if (entry.kind != section.kind) continue;
            if (listed == limits.per_kind) break;
            listed += 1;
            try w.writeAll("- ");
            try model_context_encoding.writeScalar(w, entry.name);
            if (entry.open_as) |key| {
                try w.writeAll(" (open as ");
                try model_context_encoding.writeScalar(w, key);
                try w.writeByte(')');
            }
            if (entry.tool_count) |count| {
                try w.print(" ({d} tool{s})", .{ count, if (count == 1) "" else "s" });
            }
            const line = shortLine(entry.description, limits.line_bytes);
            if (line.text.len > 0) {
                try w.writeAll(": ");
                try writeLine(w, line.text);
                if (line.cut) try w.writeAll("…");
            }
            try w.writeByte('\n');
        }
        if (total > listed) {
            try w.print("- and {d} more {s}: find them with toolbox search\n", .{ total - listed, section.noun });
        }
    }
    try w.writeAll("</toolbox>\n");
}

pub const max_change_note_bytes = 4 * 1024;

pub fn entriesHash(entries: []const Entry) u64 {
    var hasher = std.hash.Wyhash.init(0);
    for (entries) |entry| {
        hasher.update(@tagName(entry.kind));
        hasher.update(&.{0});
        hasher.update(entry.name);
        hasher.update(&.{0});
    }
    return hasher.final();
}

pub fn renderChangeNote(alloc: Allocator, entries: []const Entry) Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    renderChangeNoteTo(&out.writer, entries) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

fn countOf(entries: []const Entry, kind: Kind) usize {
    var total: usize = 0;
    for (entries) |entry| {
        if (entry.kind == kind) total += 1;
    }
    return total;
}

fn scalarBytes(value: []const u8) std.Io.Writer.Error!usize {
    var counter: std.Io.Writer.Discarding = .init(&.{});
    try model_context_encoding.writeScalar(&counter.writer, value);
    return @intCast(counter.fullCount());
}

fn renderChangeNoteTo(w: *std.Io.Writer, entries: []const Entry) std.Io.Writer.Error!void {
    if (entries.len == 0) {
        try w.writeAll("The toolbox is now empty: nothing the toolbox menu above lists can be opened or run.\n");
        return;
    }
    try w.writeAll("The toolbox now holds something other than the toolbox menu above lists. This is what it holds now, by name; open any of them with toolbox:\n");
    const budget = max_change_note_bytes - 512;
    var used: usize = 0;
    for (sections) |section| {
        const total = countOf(entries, section.kind);
        if (total == 0) continue;
        try w.print("{s}: ", .{section.title});
        var listed: usize = 0;
        for (entries) |entry| {
            if (entry.kind != section.kind) continue;
            const name_bytes = try scalarBytes(entry.name);
            if (used + name_bytes + 2 > budget) break;
            if (listed > 0) try w.writeAll(", ");
            try model_context_encoding.writeScalar(w, entry.name);
            used += name_bytes + 2;
            listed += 1;
        }
        if (total > listed) try w.print("{s}and {d} more: find them with toolbox search", .{ if (listed > 0) ", " else "", total - listed });
        try w.writeByte('\n');
    }
}

fn writeLine(w: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
    var start: usize = 0;
    var index: usize = 0;
    while (index < text.len) : (index += 1) {
        if (!std.ascii.isWhitespace(text[index])) continue;
        try model_context_encoding.writeScalar(w, text[start..index]);
        while (index + 1 < text.len and std.ascii.isWhitespace(text[index + 1])) index += 1;
        if (index + 1 < text.len) try w.writeByte(' ');
        start = index + 1;
    }
    if (start < text.len) try model_context_encoding.writeScalar(w, text[start..]);
}

pub const ShortLine = struct {
    text: []const u8,
    cut: bool,
};

pub fn shortLine(description: []const u8, max_bytes: usize) ShortLine {
    const trimmed = std.mem.trim(u8, description, &std.ascii.whitespace);
    var end = trimmed.len;
    var index: usize = 0;
    while (index < trimmed.len) : (index += 1) {
        if (trimmed[index] != '.') continue;
        if (index + 1 == trimmed.len or std.ascii.isWhitespace(trimmed[index + 1])) {
            end = index + 1;
            break;
        }
    }
    const sentence = trimmed[0..end];
    if (sentence.len <= max_bytes) return .{ .text = sentence, .cut = false };
    const prefix = text_utils.utf8PrefixByBytes(sentence, max_bytes);
    const at_word = if (std.ascii.isWhitespace(sentence[prefix.len]))
        prefix
    else if (std.mem.findLastAny(u8, prefix, &std.ascii.whitespace)) |space|
        if (space > prefix.len / 2) prefix[0..space] else prefix
    else
        prefix;
    return .{ .text = std.mem.trimEnd(u8, at_word, ",;:" ++ std.ascii.whitespace), .cut = true };
}
