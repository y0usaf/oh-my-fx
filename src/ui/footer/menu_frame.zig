const std = @import("std");
const display_width = @import("../../core/shared/display_width.zig");
const list_window = @import("../../core/shared/list_window.zig");
const row_text = @import("row_text.zig");
const ui_render = @import("../render.zig");

const Allocator = std.mem.Allocator;

pub const max_columns = 4;
const cell_buffer_len = 256;
const row_indent: usize = 2;
const widest_column_gap: usize = 6;
const narrowest_column_gap: usize = 2;
const min_flex_width: usize = 16;
const header_rows: u16 = 2;
const tab_gap = "   ";

pub const CellFn = *const fn (ctx: *const anyopaque, item: usize, column: usize, buf: []u8) []const u8;

pub const Spec = struct {
    title: []const u8,
    active_tab: ?[]const u8 = null,
    ctx: *const anyopaque,
    item_count: usize,
    column_count: usize,
    cell: CellFn,
    flex_column: ?usize = null,
    selected: usize = 0,
    window_start: usize = 0,
    list_cap: u16,
    empty_message: []const u8 = "",
    empty_hint: []const u8 = "",
};

pub const Layout = struct {
    show_header: bool = false,
    row_count: u16 = 0,
    list_rows: u16 = 0,
    visible_items: u16 = 0,
    window_start: usize = 0,
    hidden_below: usize = 0,
};

pub fn layout(spec: Spec, row_budget: u16) Layout {
    return listLayout(spec.item_count, spec.selected, spec.window_start, spec.list_cap, row_budget);
}

pub fn listLayout(item_count: usize, selected: usize, window_start: usize, list_cap: u16, row_budget: u16) Layout {
    if (row_budget == 0) return .{};
    const show_header = row_budget > header_rows;
    const header: u16 = if (show_header) header_rows else 0;
    const list_rows = @min(@max(list_cap, 1), row_budget - header);

    var result: Layout = .{
        .show_header = show_header,
        .row_count = header + list_rows,
        .list_rows = list_rows,
    };
    if (item_count == 0) return result;

    const visible = list_window.visibleRowsWithMore(item_count, list_rows);
    const clamped_selection = @min(selected, item_count - 1);
    const start = list_window.updateEdgeStart(window_start, item_count, clamped_selection, visible);
    result.visible_items = visible;
    result.window_start = start;
    result.hidden_below = item_count -| (start + visible);
    return result;
}

pub const Prepared = struct {
    layout: Layout,
    fit: ColumnFit,
    width: u16,
};

pub fn prepare(spec: Spec, width: u16, row_count: u16) Prepared {
    return prepareMeasured(spec, measureColumns(spec), width, row_count);
}

pub const ColumnWidths = [max_columns]usize;

pub fn measureColumns(spec: Spec) ColumnWidths {
    var widths: ColumnWidths = @splat(0);
    var buf: [cell_buffer_len]u8 = undefined;
    for (0..spec.item_count) |item| {
        for (0..@min(spec.column_count, max_columns)) |column| {
            const cell = spec.cell(spec.ctx, item, column, &buf);
            widths[column] = @max(widths[column], row_text.terminalSafeSingleLineWidth(cell));
        }
    }
    return widths;
}

pub fn prepareMeasured(spec: Spec, widths: ColumnWidths, width: u16, row_count: u16) Prepared {
    const budget = contentWidth(width);
    return .{
        .layout = layout(spec, row_count),
        .fit = fitColumns(spec, widths, budget -| rowIndent(budget)),
        .width = width,
    };
}

pub fn composeRow(alloc: Allocator, spec: Spec, index: u16, width: u16, row_count: u16) !std.ArrayList(u8) {
    return composePreparedRow(alloc, spec, prepare(spec, width, row_count), index);
}

pub fn composePreparedRow(alloc: Allocator, spec: Spec, prepared: Prepared, index: u16) !std.ArrayList(u8) {
    var row: std.ArrayList(u8) = .empty;
    errdefer row.deinit(alloc);
    const width = prepared.width;
    const frame = prepared.layout;
    if (width == 0 or index >= frame.row_count) return row;

    var list_index = index;
    if (frame.show_header) {
        if (index == 0) {
            try appendTitle(alloc, &row, spec, width);
            return row;
        }
        if (index == 1) return row;
        list_index = index - header_rows;
    }

    if (spec.item_count == 0) {
        const text = switch (list_index) {
            0 => spec.empty_message,
            1 => spec.empty_hint,
            else => "",
        };
        if (text.len > 0) try appendDimLine(alloc, &row, text, width);
        return row;
    }

    if (list_index < frame.visible_items) {
        try appendItem(alloc, &row, spec, prepared.fit, frame.window_start + list_index, width);
        return row;
    }

    if (list_index + 1 == frame.list_rows and frame.hidden_below > 0) {
        var buf: [48]u8 = undefined;
        const more = std.mem.print(&buf, "↓ {d} more", .{frame.hidden_below}) catch "↓ more";
        try appendDimLine(alloc, &row, more, width);
    }
    return row;
}

fn contentWidth(width: u16) usize {
    return @as(usize, width) -| 1;
}

fn rowIndent(budget: usize) usize {
    return if (budget > row_indent) row_indent else 0;
}

fn appendTitle(alloc: Allocator, row: *std.ArrayList(u8), spec: Spec, width: u16) !void {
    try appendTitleText(alloc, row, spec.title, spec.active_tab, width);
}

pub fn composeTitleRow(alloc: Allocator, title: []const u8, active_tab: ?[]const u8, width: u16) !std.ArrayList(u8) {
    var row: std.ArrayList(u8) = .empty;
    errdefer row.deinit(alloc);
    if (width > 0) try appendTitleText(alloc, &row, title, active_tab, width);
    return row;
}

pub fn composeMessageRow(alloc: Allocator, text: []const u8, width: u16) !std.ArrayList(u8) {
    var row: std.ArrayList(u8) = .empty;
    errdefer row.deinit(alloc);
    if (width > 0) try appendDimLine(alloc, &row, text, width);
    return row;
}

fn appendTitleText(alloc: Allocator, row: *std.ArrayList(u8), title: []const u8, active_tab: ?[]const u8, width: u16) !void {
    const budget = contentWidth(width);
    try row.appendSlice(alloc, ui_render.dim_style);
    try row_text.appendTerminalSafeSingleLine(alloc, row, title, budget);
    try row.appendSlice(alloc, ui_render.reset_style);

    const tab = active_tab orelse return;
    const used = display_width.visibleWidthIgnoringAnsi(row.items);
    const decoration = tab_gap.len + 4;
    if (used + decoration >= budget) return;
    try row.appendSlice(alloc, tab_gap);
    try row.appendSlice(alloc, ui_render.selected_completion_style);
    try row.appendSlice(alloc, "< ");
    try row_text.appendTerminalSafeSingleLine(alloc, row, tab, budget - used - decoration);
    try row.appendSlice(alloc, " >");
    try row.appendSlice(alloc, ui_render.reset_style);
}

fn appendDimLine(alloc: Allocator, row: *std.ArrayList(u8), text: []const u8, width: u16) !void {
    const budget = contentWidth(width);
    const indent = rowIndent(budget);
    try row.appendSlice(alloc, ui_render.dim_style);
    try row.appendNTimes(alloc, ' ', indent);
    try row_text.appendTerminalSafeSingleLine(alloc, row, text, budget - indent);
    try row.appendSlice(alloc, ui_render.reset_style);
}

const ColumnFit = struct {
    widths: [max_columns]usize = @splat(0),
    gap: usize = widest_column_gap,
    columns: usize = 0,
};

fn fitColumns(spec: Spec, widths: ColumnWidths, available: usize) ColumnFit {
    const columns = @min(spec.column_count, max_columns);
    var fit: ColumnFit = .{ .columns = columns, .widths = widths };
    if (columns <= 1) {
        fit.widths[0] = @min(fit.widths[0], available);
        return fit;
    }

    while (fit.gap > narrowest_column_gap and neededWidth(fit) > available) fit.gap -= 1;

    const flex = spec.flex_column orelse return fit;
    if (flex >= columns) return fit;
    var needed = neededWidth(fit);
    if (needed <= available) return fit;
    if (flex + 1 < fit.columns and fit.widths[flex] > 0 and fit.widths[flex] -| (needed - available) < min_flex_width) {
        fit.columns -= 1;
        needed = neededWidth(fit);
        if (needed <= available) return fit;
    }
    fit.widths[flex] -|= needed - available;
    return fit;
}

fn neededWidth(fit: ColumnFit) usize {
    var total: usize = 0;
    var drawn: usize = 0;
    for (fit.widths[0..fit.columns]) |column_width| {
        if (column_width == 0) continue;
        total += column_width;
        drawn += 1;
    }
    return total + fit.gap * (drawn -| 1);
}

fn lastDrawnColumn(fit: ColumnFit) ?usize {
    var column = fit.columns;
    while (column > 0) {
        column -= 1;
        if (fit.widths[column] > 0) return column;
    }
    return null;
}

fn appendItem(alloc: Allocator, row: *std.ArrayList(u8), spec: Spec, fit: ColumnFit, item: usize, width: u16) !void {
    const budget = contentWidth(width);
    const indent = rowIndent(budget);

    const style = if (item == @min(spec.selected, spec.item_count - 1))
        ui_render.selected_completion_style
    else
        ui_render.dim_style;
    try row.appendSlice(alloc, style);
    try row.appendNTimes(alloc, ' ', indent);

    const last = lastDrawnColumn(fit) orelse {
        try row.appendSlice(alloc, ui_render.reset_style);
        return;
    };
    var buffers: [max_columns][cell_buffer_len]u8 = undefined;
    var column_start = indent;
    for (0..last + 1) |column| {
        if (fit.widths[column] == 0) continue;
        if (column_start >= budget) break;
        const cell = spec.cell(spec.ctx, item, column, &buffers[column]);
        if (cell.len > 0) {
            try row_text.appendSpacesToColumn(alloc, row, column_start);
            const room = budget - column_start;
            const cell_budget = if (column == last) room else @min(fit.widths[column], room);
            try row_text.appendTerminalSafeSingleLine(alloc, row, cell, cell_budget);
        }
        column_start += fit.widths[column] + fit.gap;
    }
    try row.appendSlice(alloc, ui_render.reset_style);
}

const TestMenu = struct {
    rows: []const []const []const u8,

    fn cell(ctx: *const anyopaque, item: usize, column: usize, _: []u8) []const u8 {
        const menu: *const TestMenu = @ptrCast(@alignCast(ctx));
        const cells = menu.rows[item];
        return if (column < cells.len) cells[column] else "";
    }

    fn spec(menu: *const TestMenu, columns: usize, list_cap: u16) Spec {
        return .{
            .title = "commands",
            .ctx = menu,
            .item_count = menu.rows.len,
            .column_count = columns,
            .cell = cell,
            .list_cap = list_cap,
        };
    }
};
