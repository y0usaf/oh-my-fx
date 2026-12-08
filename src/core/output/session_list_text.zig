const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const Allocator = std.mem.Allocator;
const display_width = @import("../shared/display_width.zig");
const local_time = @import("../shared/local_time.zig");
const sort_utils = @import("../shared/sort_utils.zig");
const text_utils = @import("../shared/text_utils.zig");
const session_catalog = @import("../session/session_catalog.zig");
const session_display_metadata = @import("../session/session_display_metadata.zig");
const session_store = @import("../session/session_store.zig");

pub const Style = struct {
    color: bool = false,
    columns: ?usize = null,
    now_ms: i64 = 0,
    home: ?[]const u8 = null,
};

pub const Saved = struct {
    sessions: []const session_store.SessionSummary,
    has_more: bool = false,
    next_cursor: ?[]const u8 = null,
    skipped_invalid: usize = 0,
    all_workspaces: bool = false,
};

const gap = "  ";
const min_title_width = 20;
const hint_label_width = 18;
const relative_age_limit_ms = 7 * std.time.ms_per_day;

const Paint = enum { plain, bold, dim, green, yellow };

fn ansi(paint: Paint) []const u8 {
    return switch (paint) {
        .plain => "",
        .bold => "\x1b[1m",
        .dim => "\x1b[2m",
        .green => "\x1b[32m",
        .yellow => "\x1b[33m",
    };
}

fn writePainted(writer: *std.Io.Writer, color: bool, paint: Paint, parts: []const []const u8) !void {
    const painted = color and paint != .plain;
    if (painted) try writer.writeAll(ansi(paint));
    for (parts) |part| try writer.writeAll(part);
    if (painted) try writer.writeAll("\x1b[0m");
}

const Cell = struct {
    text: []const u8 = "",
    paint: Paint = .plain,
    tree: []const u8 = "",

    fn width(cell: Cell) usize {
        return display_width.visibleWidth(cell.tree) + display_width.visibleWidth(cell.text);
    }

    fn isEmpty(cell: Cell) bool {
        return cell.text.len == 0 and cell.tree.len == 0;
    }
};

const Row = struct {
    cells: []const Cell,
    gap_before: bool = false,
};

const Column = struct {
    head: []const u8,
    right: bool = false,
};

fn writeTable(writer: *std.Io.Writer, alloc: Allocator, style: Style, columns: []const Column, rows: []const Row) !void {
    const widths = try alloc.alloc(usize, columns.len);
    defer alloc.free(widths);
    for (columns, widths) |column, *w| w.* = display_width.visibleWidth(column.head);
    for (rows) |row| {
        for (row.cells, widths) |cell, *w| w.* = @max(w.*, cell.width());
    }
    if (style.columns) |available| {
        var others: usize = 0;
        for (widths[1..]) |w| others += gap.len + w;
        widths[0] = @max(@min(widths[0], min_title_width), @min(widths[0], available -| others));
    }

    const heads = try alloc.alloc(Cell, columns.len);
    defer alloc.free(heads);
    for (columns, heads) |column, *head| head.* = .{ .text = column.head, .paint = .dim };
    try writeRow(writer, style.color, columns, widths, heads);
    for (rows) |row| {
        if (row.gap_before) try writer.writeByte('\n');
        try writeRow(writer, style.color, columns, widths, row.cells);
    }
}

fn writeRow(writer: *std.Io.Writer, color: bool, columns: []const Column, widths: []const usize, cells: []const Cell) !void {
    var last: usize = 0;
    for (cells, 0..) |cell, i| {
        if (!cell.isEmpty()) last = i;
    }
    for (cells[0 .. last + 1], columns[0 .. last + 1], widths[0 .. last + 1], 0..) |cell, column, w, i| {
        if (i > 0) try writer.writeAll(gap);
        const ends = i == last;
        if (i == 0) {
            try writeTitle(writer, color, cell, w, ends);
            continue;
        }
        const pad = w -| cell.width();
        if (column.right) try writer.splatByteAll(' ', pad);
        try writePainted(writer, color, cell.paint, &.{cell.text});
        if (!column.right and !ends) try writer.splatByteAll(' ', pad);
    }
    try writer.writeByte('\n');
}

fn writeTitle(writer: *std.Io.Writer, color: bool, cell: Cell, w: usize, ends: bool) !void {
    try writePainted(writer, color, .dim, &.{cell.tree});
    const room = w -| display_width.visibleWidth(cell.tree);
    var shown = display_width.visibleWidth(cell.text);
    if (shown > room) {
        const cut = display_width.prefixByWidth(cell.text, room -| 1);
        try writePainted(writer, color, cell.paint, &.{ cut, "…" });
        shown = display_width.visibleWidth(cut) + 1;
    } else {
        try writePainted(writer, color, cell.paint, &.{cell.text});
    }
    if (!ends) try writer.splatByteAll(' ', room -| shown);
}

fn writeHint(writer: *std.Io.Writer, alloc: Allocator, color: bool, label: []const u8, command: []const u8) !void {
    const line = try alloc.alloc(u8, @max(hint_label_width, label.len) + command.len);
    defer alloc.free(line);
    @memset(line, ' ');
    @memcpy(line[0..label.len], label);
    @memcpy(line[line.len - command.len ..], command);
    try writePainted(writer, color, .dim, &.{line});
    try writer.writeByte('\n');
}

fn plural(count: usize) []const u8 {
    return if (count == 1) "" else "s";
}

fn safe(arena: Allocator, raw: []const u8) ![]const u8 {
    return (try text_utils.encodeTerminalSafe(arena, raw, std.math.maxInt(usize))).bytes;
}

fn age(arena: Allocator, updated_ms: i64, now_ms: i64) ![]const u8 {
    if (now_ms -| updated_ms < relative_age_limit_ms) {
        var buf: [32]u8 = undefined;
        return arena.dupe(u8, session_catalog.relativeActivityAge(&buf, updated_ms, now_ms));
    }
    const reading = local_time.local(updated_ms) orelse return "unknown";
    return fmt_rt.allocPrint(arena, "{d:0>4}-{d:0>2}-{d:0>2}", .{ reading.year, reading.month.numeric(), reading.day });
}

fn workspace(arena: Allocator, summary: session_store.SessionSummary, home: ?[]const u8) ![]const u8 {
    const root = summary.workspace_root orelse summary.origin_workspace_root orelse return "";
    if (home) |dir| if (dir.len > 0 and std.mem.startsWith(u8, root, dir)) {
        if (root.len == dir.len) return "~";
        if (root[dir.len] == '/') return safe(arena, try std.mem.concat(arena, u8, &.{ "~", root[dir.len..] }));
    };
    return safe(arena, root);
}

fn stateCell(state: session_store.LiveState) Cell {
    return .{ .text = @tagName(state), .paint = switch (state) {
        .working => .green,
        .idle => .dim,
        .unknown => .yellow,
    } };
}

fn liveFirst(sessions: []const session_store.LiveSession, a: usize, b: usize) bool {
    const rank_a = stateRank(sessions[a].state);
    const rank_b = stateRank(sessions[b].state);
    if (rank_a != rank_b) return rank_a < rank_b;
    return sessions[a].summary.updated_at_ms > sessions[b].summary.updated_at_ms;
}

fn stateRank(state: session_store.LiveState) u2 {
    return switch (state) {
        .working => 0,
        .unknown => 1,
        .idle => 2,
    };
}

fn commonModel(sessions: []const session_store.LiveSession, order: []const usize) ?[]const u8 {
    var best: ?[]const u8 = null;
    var best_count: usize = 0;
    for (order) |index| {
        const model = sessions[index].saved_model orelse continue;
        var count: usize = 0;
        for (sessions) |other| {
            if (other.saved_model) |m| {
                if (std.mem.eql(u8, m, model)) count += 1;
            }
        }
        if (count > best_count) {
            best = model;
            best_count = count;
        }
    }
    return best;
}

pub fn writeLive(writer: *std.Io.Writer, alloc: Allocator, sessions: []const session_store.LiveSession, all_workspaces: bool, style: Style) !void {
    if (sessions.len == 0) {
        return writer.writeAll(if (all_workspaces) "No live sessions.\n" else "No live sessions in this workspace.\n");
    }
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const order = try arena.alloc(usize, sessions.len);
    for (order, 0..) |*slot, i| slot.* = i;
    sort_utils.sort(usize, order, sessions, liveFirst);

    var counts = std.enums.EnumArray(session_store.LiveState, usize).initFill(0);
    for (sessions) |entry| counts.getPtr(entry.state).* += 1;
    const common = commonModel(sessions, order);
    const other_models = for (sessions) |entry| {
        if (entry.saved_model) |model| {
            if (!std.mem.eql(u8, model, common.?)) break true;
        }
    } else false;

    try writePainted(writer, style.color, .bold, &.{
        try fmt_rt.allocPrint(arena, "{d} live session{s}", .{ sessions.len, plural(sessions.len) }),
        if (all_workspaces) " in all workspaces" else "",
    });
    for ([_]session_store.LiveState{ .working, .idle, .unknown }) |state| {
        const count = counts.get(state);
        if (count == 0) continue;
        try writer.writeAll("  ·  ");
        try writePainted(writer, style.color, stateCell(state).paint, &.{try fmt_rt.allocPrint(arena, "{d} {s}", .{ count, @tagName(state) })});
    }
    try writer.writeByte('\n');
    if (common) |model| {
        try writePainted(writer, style.color, .dim, &.{
            "Model ",
            try safe(arena, model),
            if (other_models) ", unless the MODEL column names another" else "",
        });
        try writer.writeByte('\n');
    }
    try writer.writeByte('\n');

    var columns: std.ArrayList(Column) = .empty;
    try columns.appendSlice(arena, &.{ .{ .head = "TITLE" }, .{ .head = "STATUS" }, .{ .head = "UPDATED" }, .{ .head = "SESSION ID" } });
    if (all_workspaces) try columns.append(arena, .{ .head = "WORKSPACE" });
    if (other_models) try columns.append(arena, .{ .head = "MODEL" });

    var rows: std.ArrayList(Row) = .empty;
    var previous_working: ?bool = null;
    for (order) |index| {
        const entry = sessions[index];
        const cells = try arena.alloc(Cell, columns.items.len);
        @memset(cells, .{});
        cells[0] = .{ .text = try safe(arena, entry.summary.title orelse session_display_metadata.fallback_title) };
        cells[1] = stateCell(entry.state);
        cells[2] = .{ .text = try age(arena, entry.summary.updated_at_ms, style.now_ms), .paint = .dim };
        cells[3] = .{ .text = try safe(arena, entry.summary.id) };
        var next: usize = 4;
        if (all_workspaces) {
            cells[next] = .{ .text = try workspace(arena, entry.summary, style.home), .paint = .dim };
            next += 1;
        }
        if (other_models) if (entry.saved_model) |model| if (!std.mem.eql(u8, model, common.?)) {
            cells[next] = .{ .text = try safe(arena, model), .paint = .dim };
        };
        const working = entry.state == .working;
        try rows.append(arena, .{ .cells = cells, .gap_before = if (previous_working) |was| was != working else false });
        previous_working = working;
        try appendAgentRows(arena, &rows, entry.agents, "", columns.items.len);
    }
    try writeTable(writer, arena, style, columns.items, rows.items);

    try writer.writeByte('\n');
    try writeHint(writer, arena, style.color, "Read a session", "fx session <session id> --tail 5");
    try writeHint(writer, arena, style.color, "Read a subagent", "fx session <session id>/<name> --tail 5");
    try writeHint(writer, arena, style.color, "Every field", if (all_workspaces) "fx sessions --live --all --json" else "fx sessions --live --json");
}

fn appendAgentRows(arena: Allocator, rows: *std.ArrayList(Row), agents: []const session_store.LiveAgent, indent: []const u8, column_count: usize) !void {
    for (agents, 0..) |agent, i| {
        const last = i + 1 == agents.len;
        const cells = try arena.alloc(Cell, column_count);
        @memset(cells, .{});
        cells[0] = .{
            .tree = try std.mem.concat(arena, u8, &.{ indent, if (last) "└─ " else "├─ " }),
            .text = agent.name,
            .paint = if (agent.state == .working) .plain else .dim,
        };
        cells[1] = stateCell(agent.state);
        try rows.append(arena, .{ .cells = cells });
        try appendAgentRows(arena, rows, agent.agents, try std.mem.concat(arena, u8, &.{ indent, if (last) "   " else "│  " }), column_count);
    }
}

pub fn writeSaved(writer: *std.Io.Writer, alloc: Allocator, list: Saved, style: Style) !void {
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const where = if (list.all_workspaces) "in all workspaces" else "in this workspace";

    if (list.sessions.len == 0) {
        try fmt_rt.print(writer, "No {s}saved sessions {s}.\n", .{ if (list.skipped_invalid > 0) "readable " else "", where });
        return writeSkipped(writer, arena, style.color, list.skipped_invalid);
    }

    const count = try fmt_rt.allocPrint(arena, "{d} saved session{s} {s}", .{ list.sessions.len, plural(list.sessions.len), where });
    if (list.has_more) {
        try writePainted(writer, style.color, .bold, &.{ "Newest ", count });
    } else {
        try writePainted(writer, style.color, .bold, &.{count});
        try writePainted(writer, style.color, .dim, &.{", newest first"});
    }
    try writer.writeAll("\n\n");

    var columns: std.ArrayList(Column) = .empty;
    try columns.appendSlice(arena, &.{ .{ .head = "TITLE" }, .{ .head = "TURNS", .right = true }, .{ .head = "UPDATED" }, .{ .head = "SESSION ID" } });
    if (list.all_workspaces) try columns.append(arena, .{ .head = "WORKSPACE" });

    const rows = try arena.alloc(Row, list.sessions.len);
    for (list.sessions, rows) |entry, *row| {
        const cells = try arena.alloc(Cell, columns.items.len);
        cells[0] = .{ .text = try safe(arena, entry.title orelse session_display_metadata.fallback_title) };
        cells[1] = .{ .text = try fmt_rt.allocPrint(arena, "{d}", .{entry.history_len}) };
        cells[2] = .{ .text = try age(arena, entry.updated_at_ms, style.now_ms), .paint = .dim };
        cells[3] = .{ .text = try safe(arena, entry.id) };
        if (list.all_workspaces) cells[4] = .{ .text = try workspace(arena, entry, style.home), .paint = .dim };
        row.* = .{ .cells = cells };
    }
    try writeTable(writer, arena, style, columns.items, rows);

    try writer.writeByte('\n');
    if (list.has_more) if (list.next_cursor) |cursor| {
        try writeHint(writer, arena, style.color, "More", try fmt_rt.allocPrint(arena, "fx sessions {s}--cursor {s}", .{ if (list.all_workspaces) "--all " else "", cursor }));
    };
    try writeHint(writer, arena, style.color, "Read a session", "fx session <session id> --tail 5");
    try writeHint(writer, arena, style.color, "Running now", "fx sessions --live");
    try writeSkipped(writer, arena, style.color, list.skipped_invalid);
}

fn writeSkipped(writer: *std.Io.Writer, arena: Allocator, color: bool, skipped: usize) !void {
    if (skipped == 0) return;
    try writePainted(writer, color, .yellow, &.{try fmt_rt.allocPrint(
        arena,
        "Skipped {d} unreadable saved session{s}; run `fx doctor` for recovery guidance",
        .{ skipped, plural(skipped) },
    )});
    try writer.writeByte('\n');
}

const testing = std.testing;
