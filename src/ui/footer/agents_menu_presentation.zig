const std = @import("std");
const display_width = @import("../../core/shared/display_width.zig");
const picker_presentation = @import("picker_presentation.zig");
const render_input = @import("render_input.zig");
const row_text = @import("row_text.zig");
const shared_theme = @import("../../core/shared/theme.zig");
const text_utils = @import("../../core/shared/text_utils.zig");
const ui_render = @import("../render.zig");

const Allocator = std.mem.Allocator;
const AgentsMenuProjection = render_input.AgentsMenuProjection;
const AgentsMenuRow = render_input.AgentsMenuRow;

const heading_rows: u16 = 2;
const max_agent_rows: u16 = 10;
pub const max_inline_rows: u16 = heading_rows + max_agent_rows;
const agents_beside_heading: usize = 3;

const untitled = "new session";

fn branchWidth(row: AgentsMenuRow) usize {
    if (!row.subagent) return 0;
    return if (row.nested) 2 * branch_width else branch_width;
}

fn lastOnBranch(rows: []const AgentsMenuRow, index: usize) bool {
    const nested = rows[index].nested;
    for (rows[index + 1 ..]) |next| {
        if (!next.subagent) return true;
        if (next.nested == nested) return false;
        if (nested) return true;
    }
    return true;
}

fn parentRow(rows: []const AgentsMenuRow, index: usize) usize {
    var at = index;
    while (at > 0 and rows[at].nested) at -= 1;
    return at;
}
const column_gap: usize = 2;
const branch_width: usize = 2;
const max_state_width: usize = 14;
const max_name_width: usize = 22;
const max_profile_width: usize = 16;
const max_model_width: usize = 24;
const model_label_bytes = 160;
const min_title_width: usize = 14;

fn indentWidth(width: u16) usize {
    return if (width > 4) 2 else 0;
}

fn headingRowCount(projection: AgentsMenuProjection, row_budget: u16) u16 {
    const beside = @min(projection.rows.len, agents_beside_heading);
    return if (row_budget >= heading_rows + beside) heading_rows else 0;
}

pub fn menuRowCount(projection: AgentsMenuProjection, row_budget: u16) u16 {
    if (!projection.active()) return 0;
    return @intCast(@min(row_budget, headingRowCount(projection, row_budget) + projection.rows.len));
}

pub fn windowStart(projection: AgentsMenuProjection, row_budget: u16) usize {
    return picker_presentation.updateEdgeScrollPickerWindowStart(
        projection.window_start,
        projection.rows.len,
        projection.selected,
        row_budget - headingRowCount(projection, row_budget),
    );
}

fn titleOf(row: AgentsMenuRow) []const u8 {
    if (row.title.len > 0) return row.title;
    return if (row.purpose.len > 0) row.purpose else untitled;
}

fn modelLabel(row: AgentsMenuRow, buf: *[model_label_bytes]u8) []const u8 {
    if (row.model.len == 0) return "";
    var compact_buf: [96]u8 = undefined;
    const model = ui_render.compactModelLabel(row.model, &compact_buf);
    const separator = if (row.effort.len > 0) " " else "";
    return std.mem.print(buf, "{s}{s}{s}", .{ model, separator, row.effort }) catch row.model;
}

const Columns = struct {
    name: usize,
    title: usize,
    state: usize,
    profile: usize,
    model: usize,

    fn of(projection: AgentsMenuProjection, width: usize, indent: usize) Columns {
        var name: usize = 0;
        var title: usize = 0;
        var state: usize = 0;
        var profile: usize = 0;
        var model: usize = 0;
        for (projection.rows) |row| {
            const branch = branchWidth(row);
            name = @max(name, branch + text_utils.terminalSafeVisibleWidth(row.name));
            title = @max(title, text_utils.terminalSafeVisibleWidth(titleOf(row)));
            state = @max(state, text_utils.terminalSafeVisibleWidth(row.state));
            profile = @max(profile, text_utils.terminalSafeVisibleWidth(row.profile));
            var model_buf: [model_label_bytes]u8 = undefined;
            model = @max(model, text_utils.terminalSafeVisibleWidth(modelLabel(row, &model_buf)));
        }
        name = @min(name, max_name_width);
        state = @min(state, max_state_width);
        profile = @min(profile, max_profile_width);
        model = @min(model, max_model_width);

        const fixed = indent + name + column_gap + column_gap + state;
        const room = (width -| 1) -| fixed;
        const title_floor = @min(title, min_title_width);
        if (room < title_floor + columnRoom(profile) + columnRoom(model)) profile = 0;
        if (room < title_floor + columnRoom(profile) + columnRoom(model)) model = 0;
        return .{
            .name = name,
            .title = @min(title, room -| (columnRoom(profile) + columnRoom(model))),
            .state = state,
            .profile = profile,
            .model = model,
        };
    }

    fn columnRoom(width: usize) usize {
        return if (width > 0) column_gap + width else 0;
    }

    fn titleStart(self: Columns, indent: usize) usize {
        return indent + self.name + column_gap;
    }

    fn stateStart(self: Columns, indent: usize) usize {
        return self.titleStart(indent) + columnRoom(self.title);
    }

    fn modelStart(self: Columns, indent: usize) usize {
        return self.stateStart(indent) + self.state + column_gap;
    }

    fn profileStart(self: Columns, indent: usize) usize {
        return self.modelStart(indent) + columnRoom(self.model);
    }
};

fn appendCell(
    alloc: Allocator,
    line: *std.ArrayList(u8),
    start: usize,
    text: []const u8,
    width: usize,
    style: []const u8,
) !void {
    if (text.len == 0 or width == 0) return;
    try row_text.appendSpacesToColumn(alloc, line, start);
    try line.appendSlice(alloc, style);
    try row_text.appendTerminalSafeSingleLine(alloc, line, text, width);
    try line.appendSlice(alloc, ui_render.reset_style);
}

fn composeHeadingRow(alloc: Allocator, projection: AgentsMenuProjection, width: u16) !std.ArrayList(u8) {
    var buf: [32]u8 = undefined;
    const text = std.mem.print(&buf, "Agents {d}", .{projection.rows.len}) catch "Agents";
    return row_text.composeTextRow(alloc, text, width, ui_render.selected_completion_style, indentWidth(width));
}

fn composeAgentRow(alloc: Allocator, projection: AgentsMenuProjection, index: usize, width: u16) !std.ArrayList(u8) {
    const rows = projection.rows;
    const row = rows[index];
    const selected = index == projection.selected;
    const indent = indentWidth(width);
    const columns: Columns = .of(projection, width, indent);
    const dim = if (selected) ui_render.selected_completion_style else ui_render.dim_style;
    const plain = if (selected) ui_render.selected_completion_style else "";
    const name_style = if (selected) plain else shared_theme.agentStyle(shared_theme.current(), row.name);
    const state_style = if (selected) ui_render.selected_completion_style else switch (row.state_tone) {
        .needs_user => ui_render.hint_style,
        .active => "",
        .idle => ui_render.dim_style,
    };

    var line: std.ArrayList(u8) = .empty;
    errdefer line.deinit(alloc);
    try line.appendNTimes(alloc, ' ', indent);
    var name_start = indent;
    var name_width = columns.name;
    if (row.subagent) {
        try line.appendSlice(alloc, ui_render.dim_style);
        if (row.nested) try line.appendSlice(alloc, if (lastOnBranch(rows, parentRow(rows, index))) "  " else "│ ");
        try line.appendSlice(alloc, if (lastOnBranch(rows, index)) "└ " else "├ ");
        try line.appendSlice(alloc, ui_render.reset_style);
        name_start += branchWidth(row);
        name_width -|= branchWidth(row);
    }
    try appendCell(alloc, &line, name_start, row.name, name_width, name_style);
    try appendCell(alloc, &line, columns.titleStart(indent), titleOf(row), columns.title, dim);
    try appendCell(alloc, &line, columns.stateStart(indent), row.state, columns.state, state_style);
    var model_buf: [model_label_bytes]u8 = undefined;
    try appendCell(alloc, &line, columns.modelStart(indent), modelLabel(row, &model_buf), columns.model, dim);
    try appendCell(alloc, &line, columns.profileStart(indent), row.profile, columns.profile, dim);
    if (display_width.visibleWidthIgnoringAnsi(line.items) <= width) return line;

    var clipped: std.ArrayList(u8) = .empty;
    errdefer clipped.deinit(alloc);
    try row_text.appendClipped(alloc, &clipped, line.items, width);
    try clipped.appendSlice(alloc, ui_render.reset_style);
    line.deinit(alloc);
    return clipped;
}

pub fn composeAgentsMenuRow(
    alloc: Allocator,
    projection: AgentsMenuProjection,
    row_index: u16,
    width: u16,
    row_budget: u16,
) !std.ArrayList(u8) {
    if (width == 0 or row_index >= menuRowCount(projection, row_budget)) return .empty;
    const heading = headingRowCount(projection, row_budget);
    if (row_index < heading) {
        return if (row_index == 0) composeHeadingRow(alloc, projection, width) else .empty;
    }
    const index = windowStart(projection, row_budget) + (row_index - heading);
    if (index >= projection.rows.len) return .empty;
    return composeAgentRow(alloc, projection, index, width);
}

const hint_variants = [_][]const u8{
    "↑↓ preview     enter switch     esc back",
    "↑↓ preview  enter switch  esc back",
    "↑↓ preview  enter switch  esc",
    "enter switch  esc back",
};

const closable_hint_variants = [_][]const u8{
    "↑↓ preview     enter switch     delete close     esc back",
    "↑↓ preview  enter switch  delete close  esc back",
    "↑↓ preview  enter  delete close  esc",
    "enter switch  esc back",
};

const search_hint_variants = [_][]const u8{
    "↑↓ preview     enter switch     esc clear",
    "↑↓ preview  enter switch  esc clear",
    "↑↓ preview  enter  esc clear",
    "enter switch  esc clear",
};

const armed_hint_variants = [_][]const u8{
    "press delete again to close this subagent",
};

const armed_instance_hint_variants = [_][]const u8{
    "press delete again to close this instance",
};

pub fn hintVariants(projection: AgentsMenuProjection) []const []const u8 {
    if (projection.close_armed) return if (projection.selected_instance) &armed_instance_hint_variants else &armed_hint_variants;
    if (projection.search.len > 0) return &search_hint_variants;
    if (projection.selected_closable) return &closable_hint_variants;
    return &hint_variants;
}
