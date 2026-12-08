const std = @import("std");
const profile_paths = @import("../../core/shared/profile_paths.zig");
const display_width = @import("../../core/shared/display_width.zig");
const menu = @import("../../core/mcp_host/menu.zig");
const verbs = @import("../../core/mcp_host/verbs.zig");
const menu_frame = @import("menu_frame.zig");
const row_text = @import("row_text.zig");
const text_utils = @import("../../core/shared/text_utils.zig");
const ui_render = @import("../render.zig");

const Allocator = std.mem.Allocator;
const Row = std.ArrayList(u8);

const title_rows: u16 = 2;

pub const max_inline_rows: u16 = menu.server_window + title_rows;

pub fn maxInlineRows(p: Projection) u16 {
    if (p.active() and p.state.screen == .confirm and !asksInPlace(p)) return std.math.maxInt(u16);
    return max_inline_rows;
}

pub fn serverWindow(row_budget: u16) usize {
    return std.math.clamp(@as(usize, row_budget) -| title_rows, 1, menu.server_window);
}

const fact_col: usize = 12;

pub const Projection = struct {
    state: menu.State = .{},
    rows: []const menu.Row = &.{},
    filter: []const u8 = "",
    tools: menu.Tools = .loading,
    notes: usize = 0,
    sign_in_url: ?[]const u8 = null,
    project_file: []const u8 = ".mcp.json",
    marker_phase: i16 = 0,

    pub fn active(p: Projection) bool {
        return p.state.active;
    }

    pub fn showsLoading(p: Projection) bool {
        if (!p.active()) return false;
        switch (p.state.screen) {
            .list => {
                var buf: [256]menu.Row = undefined;
                for (menu.viewOf(&p.state, p.rows, p.filter, p.tools, &buf).rows) |r| {
                    if (loads(r)) return true;
                }
                return false;
            },
            .server => {},
            .confirm => if (!asksInPlace(p)) return false,
        }
        const r = p.openRow() orelse return false;
        return loads(r) or menu.toolsFor(r, p.tools) == .loading;
    }

    pub fn openRow(p: Projection) ?menu.Row {
        return menu.viewOf(&p.state, p.rows, "", p.tools, &.{}).open;
    }

    pub fn layout(p: Projection, r: menu.Row) menu.Layout {
        return menu.serverLayout(r, p.tools, p.filter, menu.server_window);
    }

    fn screenLayout(p: Projection, r: menu.Row, width: u16) menu.Layout {
        var l = p.layout(r);
        l.waiting = p.waitingLines(r, width);
        return l;
    }

    fn waitingAddress(p: Projection, r: menu.Row) ?[]const u8 {
        const url = p.sign_in_url orelse return null;
        if (url.len == 0 or menu.toolsFor(r, p.tools) == .ready) return null;
        return url;
    }

    fn waitingLines(p: Projection, r: menu.Row, width: u16) usize {
        const url = p.waitingAddress(r) orelse return 0;
        if (headingLinks(url, width)) return 0;
        const w = addressWidth(width);
        return (url.len + w - 1) / w;
    }

    fn fileOf(p: Projection, r: menu.Row, buf: *[128]u8) []const u8 {
        return switch (r.status.source) {
            .workspace => p.project_file,
            .profile, .acp => profile_paths.displayText("~/.fx/mcp.json"),
            .mod => std.mem.print(buf, "mod {s}", .{r.status.mod_name orelse "unknown"}) catch "mod",
        };
    }
};

pub fn menuRowCount(p: Projection, width: u16, budget: u16) u16 {
    if (!p.active() or budget == 0) return 0;
    const wanted: usize = switch (p.state.screen) {
        .list => blk: {
            var buf: [256]menu.Row = undefined;
            const shown = @max(listLines(menu.viewOf(&p.state, p.rows, "", p.tools, &buf)), 1);
            break :blk 1 + (if (p.rows.len == 0) 2 else shown) + @as(usize, @intFromBool(p.notes > 0));
        },
        .server => if (p.openRow()) |r| serverRows(p, r, width) else 1,
        .confirm => if (p.openRow()) |r| (if (asksInPlace(p))
            serverRows(p, r, width)
        else
            1 + confirmLineCount(p, r, width)) else 1,
    };
    return @intCast(@min(wanted + @intFromBool(hasTitleGap(p)), budget));
}

fn hasTitleGap(p: Projection) bool {
    return switch (p.state.screen) {
        .list, .server => true,
        .confirm => asksInPlace(p),
    };
}

fn serverRows(p: Projection, r: menu.Row, width: u16) usize {
    var unfiltered = p;
    unfiltered.filter = "";
    const l = unfiltered.screenLayout(r, width);
    return 1 + @min(l.lines(), menu.server_window + l.waiting);
}

fn addressWidth(width: u16) usize {
    return @max(@as(usize, width) -| 4, 16);
}

const sign_in_link_width = 2 + menu.sign_in_link_label.len + 1;

fn headingLinks(url: []const u8, width: u16) bool {
    return text_utils.isLinkTarget(url) and width >= sign_in_link_width;
}

fn signInLinkRow(alloc: Allocator, url: []const u8, width: u16) !Row {
    const leads = [_][]const u8{ "Waiting for the browser. Didn't open? ", "Didn't open? ", "" };
    const lead = for (leads) |candidate| {
        if (sign_in_link_width + candidate.len <= width) break candidate;
    } else "";
    var row: Row = .empty;
    errdefer row.deinit(alloc);
    try row.appendSlice(alloc, "  ");
    try row.appendSlice(alloc, ui_render.dim_style);
    try row.appendSlice(alloc, lead);
    try row.appendSlice(alloc, ui_render.reset_style);
    try row.appendSlice(alloc, "\x1b]8;id=fx-mcp-sign-in;");
    try row.appendSlice(alloc, url);
    try row.appendSlice(alloc, "\x1b\\\x1b[4m" ++ menu.sign_in_link_label ++ "\x1b[24m\x1b]8;;\x1b\\");
    try row.appendSlice(alloc, ui_render.dim_style);
    try row.appendSlice(alloc, ".");
    try row.appendSlice(alloc, ui_render.reset_style);
    return row;
}

fn listLines(v: menu.View) usize {
    return v.rows.len + headingLines(v);
}

fn headingLines(v: menu.View) usize {
    const start = v.attention_start orelse return 0;
    return if (start > 0) 2 else 1;
}

fn lineOfRow(v: menu.View, i: usize) usize {
    const start = v.attention_start orelse return i;
    return if (i >= start) i + headingLines(v) else i;
}

pub fn composeRow(alloc: Allocator, p: Projection, index: u16, width: u16, row_count: u16) !Row {
    if (width == 0 or index >= row_count or !p.active()) return .empty;
    var arena_state: std.heap.ArenaAllocator = .init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    if (hasTitleGap(p)) {
        if (index == 1) return .empty;
        const shifted = if (index > 1) index - 1 else index;
        const rows = row_count - 1;
        return switch (p.state.screen) {
            .list => listRow(alloc, arena, p, shifted, width, rows),
            .server, .confirm => serverRow(alloc, arena, p, shifted, width, rows),
        };
    }
    return confirmRow(alloc, arena, p, index, width, row_count);
}

fn title(alloc: Allocator, text: []const u8, width: u16) !Row {
    return menu_frame.composeTitleRow(alloc, text, null, width);
}

fn listHeading(alloc: Allocator, name: []const u8, width: u16) !Row {
    var row: Row = .empty;
    errdefer row.deinit(alloc);
    if (width > 2) try row.appendSlice(alloc, "  ");
    try row.appendSlice(alloc, ui_render.selected_completion_style);
    try row_text.appendTerminalSafeSingleLine(alloc, &row, name, @as(usize, width) -| 3);
    try row.appendSlice(alloc, ui_render.reset_style);
    return row;
}

fn listRow(alloc: Allocator, arena: Allocator, p: Projection, index: u16, width: u16, row_count: u16) !Row {
    var buf: [256]menu.Row = undefined;
    const view = menu.viewOf(&p.state, p.rows, p.filter, p.tools, &buf);
    const rows = view.rows;
    if (index == 0) return title(alloc, "MCP servers", width);
    const has_note = p.notes > 0;
    if (has_note and index == row_count - 1) {
        const note = try arena.print("{d} config note{s}: /mcp list shows {s}", .{ p.notes, if (p.notes == 1) "" else "s", if (p.notes == 1) "it" else "them" });
        return row_text.composeTextRow(alloc, note, width, ui_render.dim_style, 2);
    }
    if (p.rows.len == 0) return menu_frame.composeMessageRow(
        alloc,
        if (index == 1) "no MCP servers." else "add one with /mcp add NAME URL or /mcp add NAME -- COMMAND.",
        width,
    );
    const body = row_count - 1 - @as(u16, @intFromBool(has_note));
    if (rows.len == 0) return if (index == 1) menu_frame.composeMessageRow(alloc, "no matching servers.", width) else .empty;
    const selected = p.state.selectedIndex(rows) orelse 0;
    const selected_line = lineOfRow(view, selected);
    const start = if (selected_line < body) 0 else selected_line + 1 - body;
    const line = start + (index - 1);
    if (line >= listLines(view)) return .empty;
    if (view.attention_start) |first| {
        const heading = headingLines(view);
        if (line >= first and line < first + heading) {
            if (line + 1 < first + heading) return .empty;
            return listHeading(alloc, "Needs attention", width);
        }
        const i = if (line > first) line - heading else line;
        return serverListRow(alloc, arena, rows[i], i == selected, width, try statusWidth(arena, rows, width), p.marker_phase);
    }
    return serverListRow(alloc, arena, rows[line], line == selected, width, try statusWidth(arena, rows, width), p.marker_phase);
}

fn nameWidth(width: u16) usize {
    return std.math.clamp(@as(usize, width) / 4, 12, 22);
}

fn statusStart(width: u16) usize {
    return 2 + nameWidth(width) + 2;
}

fn statusWidth(arena: Allocator, rows: []const menu.Row, width: u16) !usize {
    const start = statusStart(width);
    if (width < 64) return @as(usize, width) -| start;
    var want: usize = 22;
    for (rows) |r| {
        if (r.status.tools_error == null) continue;
        const marker_width = if (loads(r)) row_text.loading_marker_width else 0;
        want = @max(want, marker_width + (try verbs.runStatusText(arena, r.status)).len);
    }
    const room = @as(usize, width) -| start -| (2 + 7);
    return @min(want, @max(room, 22));
}

fn loads(r: menu.Row) bool {
    return r.status.signing_in or r.status.tools_pending or r.status.state == .connecting or r.status.state == .retrying;
}

fn serverListRow(alloc: Allocator, arena: Allocator, r: menu.Row, selected: bool, width: u16, status_width: usize, marker_phase: i16) !Row {
    const show_source = width >= 64;
    const name_width = nameWidth(width);
    const status_col = statusStart(width);
    const source_col = status_col + status_width + 2;
    var row: Row = .empty;
    errdefer row.deinit(alloc);
    try row.appendSlice(alloc, if (selected) ui_render.selected_completion_style else ui_render.dim_style);
    try row.appendSlice(alloc, "  ");
    try row_text.appendTerminalSafeSingleLine(alloc, &row, r.status.name, name_width);
    try row_text.appendSpacesToColumn(alloc, &row, status_col);
    const marker_width = if (loads(r)) try row_text.appendLoadingMarker(alloc, &row, marker_phase, status_width) else 0;
    if (marker_width > 0) try row.appendSlice(alloc, if (selected) ui_render.selected_completion_style else ui_render.dim_style);
    const text_width = status_width - marker_width;
    const shown = try verbs.statusThatFits(arena, r.status, text_width);
    try row_text.appendTerminalSafeSingleLine(alloc, &row, shown, text_width);
    if (show_source) {
        try row_text.appendSpacesToColumn(alloc, &row, source_col);
        switch (r.status.source) {
            .workspace => try row.appendSlice(alloc, "project"),
            .profile, .acp => try row.appendSlice(alloc, "profile"),
            .mod => {
                const label = try arena.print("mod {s}", .{r.status.mod_name orelse "unknown"});
                const room = @as(usize, width) -| display_width.visibleWidthIgnoringAnsi(row.items);
                try row_text.appendTerminalSafeSingleLine(alloc, &row, label, @min(room, 28));
            },
        }
    }
    try row.appendSlice(alloc, ui_render.reset_style);
    return row;
}

fn statusFact(arena: Allocator, s: menu.Row) ![]const u8 {
    if (s.status.state == .ready and !s.status.needs_login and s.status.tools_error == null) return "ready";
    return verbs.runStatusText(arena, s.status);
}

fn statusFactRow(alloc: Allocator, status: []const u8, server_loads: bool, marker_phase: i16, width: u16) !Row {
    if (!server_loads) return row_text.composeFactRow(alloc, "status", status, width, fact_col, "");
    var row = try row_text.composeFactRow(alloc, "status", "", width, fact_col, "");
    errdefer row.deinit(alloc);
    const room = @as(usize, width) -| fact_col;
    const marker_width = try row_text.appendLoadingMarker(alloc, &row, marker_phase, room);
    try row_text.appendTerminalSafeSingleLine(alloc, &row, status, room - marker_width);
    return row;
}

fn loadingTextRow(alloc: Allocator, text: []const u8, marker_phase: i16, width: u16) !Row {
    var row: Row = .empty;
    errdefer row.deinit(alloc);
    const indent = @min(2, @as(usize, width));
    try row.appendNTimes(alloc, ' ', indent);
    const room = @as(usize, width) - indent;
    const marker_width = try row_text.appendLoadingMarker(alloc, &row, marker_phase, room);
    try row.appendSlice(alloc, ui_render.dim_style);
    try row_text.appendTerminalSafeSingleLine(alloc, &row, text, room - marker_width);
    try row.appendSlice(alloc, ui_render.reset_style);
    return row;
}

fn serverLine(alloc: Allocator, arena: Allocator, p: Projection, r: menu.Row, l: menu.Layout, line: usize, width: u16) !Row {
    if (line < l.lead) {
        const facts = l.lead - 1;
        if (line >= facts) return .empty;
        if (line == 0) return row_text.composeFactRow(alloc, if (r.status.transport == .stdio) "runs" else @tagName(r.status.transport), r.target orelse "", width, fact_col, "");
        if (line == 1) {
            var file_buf: [128]u8 = undefined;
            return row_text.composeFactRow(alloc, "file", p.fileOf(r, &file_buf), width, fact_col, "");
        }
        if (line == 2) return statusFactRow(alloc, try statusFact(arena, r), loads(r), p.marker_phase, width);
        var later = line - 3;
        if (try verbs.droppedText(arena, r.status)) |left_out| {
            if (later == 0) return row_text.composeFactRow(alloc, "left out", left_out, width, fact_col, "");
            later -= 1;
        }
        if (r.status.version) |version| {
            if (later == 0) return row_text.composeFactRow(alloc, "protocol", version, width, fact_col, "");
        }
        return row_text.composeFactRow(alloc, "error", r.status.last_error orelse "", width, fact_col, ui_render.hint_style);
    }
    var buf: [menu.max_choices]menu.Choice = undefined;
    const cs = menu.choices(r, &buf);
    const at = line - l.lead;
    if (at < cs.len) {
        const selected = p.state.cursor == at;
        const style = if (selected) ui_render.selected_completion_style else ui_render.dim_style;
        var row: Row = .empty;
        errdefer row.deinit(alloc);
        try row.appendSlice(alloc, style);
        try row.appendSlice(alloc, "  ");
        if (asksInPlace(p) and p.state.confirm.? == cs[at]) {
            const answers = "   yes  no";
            const no = p.state.answer_no;
            try row_text.appendTerminalSafeSingleLine(alloc, &row, try question(arena, p, r, cs[at]), @as(usize, width) -| 2 -| answers.len);
            try row.appendSlice(alloc, ui_render.reset_style);
            try row.appendSlice(alloc, "   ");
            try row.appendSlice(alloc, if (no) ui_render.dim_style else ui_render.selected_completion_style);
            try row.appendSlice(alloc, "yes");
            try row.appendSlice(alloc, ui_render.reset_style);
            try row.appendSlice(alloc, "  ");
            try row.appendSlice(alloc, if (no) ui_render.selected_completion_style else ui_render.dim_style);
            try row.appendSlice(alloc, "no");
            try row.appendSlice(alloc, ui_render.reset_style);
            return row;
        }
        try row.appendSlice(alloc, cs[at].label());
        if (width >= 56) {
            try row_text.appendSpacesToColumn(alloc, &row, 16);
            const command = try arena.print("/mcp {s} {s}", .{ cs[at].verb(), r.status.name });
            try row_text.appendTerminalSafeSingleLine(alloc, &row, command, @as(usize, width) -| 16);
        }
        try row.appendSlice(alloc, ui_render.reset_style);
        return row;
    }
    const after = at - cs.len;
    if (after == 0) return .empty;
    if (after == 1) {
        if (p.waitingAddress(r)) |url| {
            if (headingLinks(url, width)) return signInLinkRow(alloc, url, width);
            return menu_frame.composeMessageRow(alloc, "Waiting for the browser. Didn't open? Go to:", width);
        }
    }
    if (after >= 2 and after < 2 + l.waiting) {
        const url = p.sign_in_url orelse return .empty;
        const w = addressWidth(width);
        const from = @min((after - 2) * w, url.len);
        var row: Row = .empty;
        errdefer row.deinit(alloc);
        try row.appendSlice(alloc, "    ");
        const linked = text_utils.isLinkTarget(url);
        if (linked) {
            try row.appendSlice(alloc, "\x1b]8;id=fx-mcp-sign-in;");
            try row.appendSlice(alloc, url);
            try row.appendSlice(alloc, "\x1b\\\x1b[4m");
        }
        try row_text.appendTerminalSafeSingleLine(alloc, &row, url[from..@min(from + w, url.len)], w);
        if (linked) try row.appendSlice(alloc, "\x1b[24m\x1b]8;;\x1b\\");
        return row;
    }
    if (after == 1 and r.status.signing_in and menu.toolsFor(r, p.tools) != .ready)
        return loadingTextRow(alloc, "Signing in…", p.marker_phase, width);
    if (after == 1) {
        const message: []const u8 = switch (menu.toolsFor(r, p.tools)) {
            .loading => return loadingTextRow(alloc, "loading tools…", p.marker_phase, width),
            .needs_login => "its tools show here once you log in.",
            .needs_approval => "its tools show here once you approve it.",
            .failed => |reason| try arena.print("its tools couldn't load: {s}", .{reason}),
            .ready => |t| if (t.len == 0)
                "it has no tools."
            else if (l.tools == 0)
                "no matching tools."
            else
                return listHeading(alloc, "Tools", width),
        };
        return menu_frame.composeMessageRow(alloc, message, width);
    }
    const tools = switch (p.tools) {
        .ready => |t| t,
        else => return .empty,
    };
    const ti = after - 2 - l.waiting;
    const tool = menu.nthTool(tools, p.filter, ti) orelse return .empty;
    const selected = p.state.cursor == cs.len + ti;
    var row: Row = .empty;
    errdefer row.deinit(alloc);
    try row.appendSlice(alloc, if (selected) ui_render.selected_completion_style else ui_render.dim_style);
    try row.appendSlice(alloc, "  ");
    try row_text.appendTerminalSafeSingleLine(alloc, &row, tool.name, 20);
    try row_text.appendSpacesToColumn(alloc, &row, 24);
    try row_text.appendTerminalSafeSingleLine(alloc, &row, tool.description, @as(usize, width) -| 24);
    try row.appendSlice(alloc, ui_render.reset_style);
    return row;
}

fn serverRow(alloc: Allocator, arena: Allocator, shown: Projection, index: u16, width: u16, row_count: u16) !Row {
    const r = shown.openRow() orelse return .empty;
    if (index == 0) return title(alloc, r.status.name, width);
    const l = shown.screenLayout(r, width);
    var p = shown;
    p.state.cursor = @min(p.state.cursor, l.selectable() -| 1);
    const window: usize = row_count - 1;
    if (l.lines() <= window) return serverLine(alloc, arena, p, r, l, index - 1, width);
    const v = scrolled(p.state, l, window);
    const slot: usize = index - 1;
    if (slot < v.lines) return serverLine(alloc, arena, p, r, l, v.top + slot, width);
    if (slot == v.lines and v.below > 0) return menu_frame.composeMessageRow(alloc, try arena.print("↓ {d} more", .{v.below}), width);
    return .empty;
}

const Scrolled = struct { top: usize, lines: usize, below: usize };

fn scrolled(state: menu.State, l: menu.Layout, window: usize) Scrolled {
    const shown = @max(window -| 1, 1);
    var top = @min(state.top, l.lines() - shown);
    const at = l.line(state.cursor);
    if (at < top) top = at;
    if (at >= top + shown) top = at + 1 - shown;
    if (state.cursor == 0) top = 0;
    var lines = window;
    if (top + lines < l.lines()) lines -= 1;
    lines = @min(lines, l.lines() - top);
    return .{ .top = top, .lines = lines, .below = l.lines() - top - lines };
}

const ConfirmLine = struct { text: []const u8, style: enum { question, detail, target } };

const Confirm = struct {
    question_buf: [512]u8 = undefined,
    question: []const u8 = "",
    detail: []const u8 = "",
    target: []const u8 = "",
    question_limit: usize = 16,
    target_limit: usize = 16,
    blank: bool = false,

    fn init(out: *Confirm, p: Projection, r: menu.Row, width: u16) void {
        out.* = .{};
        const c = p.state.confirm orelse return;
        out.blank = true;
        out.question_limit = @max(@as(usize, width) -| 2, 16);
        out.target_limit = @max(@as(usize, width) -| 4, 16);
        const name = r.status.name;
        var file_buf: [128]u8 = undefined;
        out.question = switch (c) {
            .remove => std.mem.print(&out.question_buf, "Remove {s} from {s}?", .{ name, p.fileOf(r, &file_buf) }),
            .approve => std.mem.print(&out.question_buf, "Approve {s} for this project? It {s}:", .{ name, if (r.status.transport == .stdio) "runs" else "connects to" }),
            .reject => std.mem.print(&out.question_buf, "Reject {s}? fx won't start it in this project.", .{name}),
            .login, .logout => std.mem.print(&out.question_buf, "{s} {s}?", .{ c.label(), name }),
        } catch "Are you sure?";
        switch (c) {
            .remove => if (r.status.signed_in) {
                out.detail = "Its saved login is deleted too.";
            },
            .approve => out.target = r.target orelse "",
            else => {},
        }
    }

    fn next(c: *Confirm) ?ConfirmLine {
        if (c.blank) {
            c.blank = false;
            return .{ .text = "", .style = .detail };
        }
        if (c.question.len > 0) return .{ .text = nextWrapped(&c.question, c.question_limit), .style = .question };
        if (c.detail.len > 0) {
            defer c.detail = "";
            return .{ .text = c.detail, .style = .detail };
        }
        if (c.target.len > 0) return .{ .text = nextWrapped(&c.target, c.target_limit), .style = .target };
        return null;
    }
};

fn nextWrapped(rest: *[]const u8, limit: usize) []const u8 {
    const text = rest.*;
    var end = @min(text.len, limit);
    if (end < text.len) {
        if (text[end] != ' ') {
            if (std.mem.findScalarLast(u8, text[0..end], ' ')) |space| {
                if (space > 0) end = space;
            }
        }
        while (end > 1 and end < text.len and text[end] & 0xC0 == 0x80) end -= 1;
    }
    const line = std.mem.trimEnd(u8, text[0..end], " ");
    rest.* = std.mem.trimStart(u8, text[end..], " ");
    return if (line.len > 0) line else text[0..end];
}

fn confirmLineCount(p: Projection, r: menu.Row, width: u16) usize {
    var confirm: Confirm = undefined;
    confirm.init(p, r, width);
    var n: usize = 0;
    while (confirm.next()) |_| n += 1;
    return n;
}

fn confirmRow(alloc: Allocator, arena: Allocator, p: Projection, index: u16, width: u16, row_count: u16) !Row {
    const r = p.openRow() orelse return .empty;
    const total = confirmLineCount(p, r, width);
    if (1 + total > row_count and index + 1 == row_count) {
        const shown = row_count -| 2;
        const hidden = total - 1 - (shown -| 1);
        return menu_frame.composeMessageRow(alloc, try arena.print("⋯ {d} {s} hidden · resize to review", .{ hidden, if (hidden == 1) "line" else "lines" }), width);
    }
    if (index == 0) return title(alloc, try arena.print("{s} · {s}", .{ r.status.name, try statusFact(arena, r) }), width);
    var confirm: Confirm = undefined;
    confirm.init(p, r, width);
    var at: u16 = 1;
    const line = while (confirm.next()) |line| : (at += 1) {
        if (at == index) break line;
    } else return .empty;
    return switch (line.style) {
        .question => row_text.composeTextRow(alloc, line.text, width, ui_render.subtitle_style, 2),
        .detail => row_text.composeTextRow(alloc, line.text, width, ui_render.dim_style, 2),
        .target => row_text.composeTextRow(alloc, line.text, width, "", 4),
    };
}

fn asksInPlace(p: Projection) bool {
    const c = p.state.confirm orelse return false;
    return c.asksOnRow();
}

pub fn hintVariants(p: Projection) []const []const u8 {
    return switch (p.state.screen) {
        .list => if (shownServerCount(p) == 0) &.{"esc close"} else &.{ "↑↓ navigate     enter open     esc close", "↑↓ move  enter open  esc", "enter open  esc close", "enter esc" },
        .confirm => if (asksInPlace(p)) serverHints(p) else &.{ "enter confirm     esc cancel", "enter confirm  esc cancel", "enter esc" },
        .server => serverHints(p),
    };
}

fn shownServerCount(p: Projection) usize {
    var buf: [256]menu.Row = undefined;
    return menu.viewOf(&p.state, p.rows, p.filter, p.tools, &buf).rows.len;
}

fn serverHints(p: Projection) []const []const u8 {
    const r = p.openRow() orelse return &.{"esc back"};
    var buf: [menu.max_choices]menu.Choice = undefined;
    if (p.state.cursor >= menu.choices(r, &buf).len) return &.{ "↑↓ navigate     esc back", "↑↓ move  esc back", "esc" };
    return &.{ "↑↓ navigate     enter run     esc back", "↑↓ move  enter run  esc", "enter run  esc back", "enter esc" };
}

fn question(arena: Allocator, p: Projection, r: menu.Row, c: menu.Choice) ![]const u8 {
    const name = r.status.name;
    var file_buf: [128]u8 = undefined;
    return switch (c) {
        .remove => if (r.status.signed_in)
            arena.print("Remove {s} and its login from {s}?", .{ name, p.fileOf(r, &file_buf) })
        else
            arena.print("Remove {s} from {s}?", .{ name, p.fileOf(r, &file_buf) }),
        else => arena.print("Reject {s}? fx won't start it in this project.", .{name}),
    };
}

const testing = std.testing;
