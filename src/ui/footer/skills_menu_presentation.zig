const std = @import("std");
const skill_runtime = @import("../../core/skills/skill_runtime.zig");
const menu_frame = @import("menu_frame.zig");
const render_input = @import("render_input.zig");

const Allocator = std.mem.Allocator;
const SkillsMenuProjection = render_input.SkillsMenuProjection;

const header_rows: u16 = 2;

pub const PreparedSkillsMenu = struct {
    projection: SkillsMenuProjection,
    row_budget: u16,
    layout: menu_frame.Layout,
    columns: menu_frame.ColumnWidths,

    pub fn deinit(self: *PreparedSkillsMenu, _: Allocator) void {
        self.* = undefined;
    }

    pub fn rowCount(self: PreparedSkillsMenu) u16 {
        return self.layout.row_count;
    }

    pub fn skillAtVisibleOffset(
        self: PreparedSkillsMenu,
        visible_offset: usize,
    ) ?*const skill_runtime.Skill {
        if (visible_offset >= self.layout.visible_items) return null;
        return self.projection.itemAt(self.layout.window_start + visible_offset);
    }
};

pub fn prepareInlineSkillsMenu(
    _: Allocator,
    projection: SkillsMenuProjection,
    row_budget: u16,
) !PreparedSkillsMenu {
    var empty_buf: [96]u8 = undefined;
    return .{
        .projection = projection,
        .row_budget = row_budget,
        .layout = frameLayout(projection, row_budget),
        .columns = menu_frame.measureColumns(frameSpec(&projection, row_budget, &empty_buf)),
    };
}

pub fn inlineVisibleNavigationRowsForBudget(
    projection: SkillsMenuProjection,
    row_budget: u16,
) u16 {
    return frameLayout(projection, row_budget).visible_items;
}

pub fn inlineMenuRowCount(
    projection: SkillsMenuProjection,
    row_budget: u16,
) u16 {
    return frameLayout(projection, row_budget).row_count;
}

pub fn composeSkillsMenuRow(
    alloc: Allocator,
    prepared: PreparedSkillsMenu,
    row_index: u16,
    width: u16,
) !std.ArrayList(u8) {
    var empty_buf: [96]u8 = undefined;
    const spec = frameSpec(&prepared.projection, prepared.row_budget, &empty_buf);
    const frame = menu_frame.prepareMeasured(spec, prepared.columns, width, prepared.row_budget);
    return menu_frame.composePreparedRow(alloc, spec, frame, row_index);
}

fn listCap(row_budget: u16) u16 {
    return if (row_budget > header_rows) row_budget - header_rows else row_budget;
}

fn selectedIndex(projection: SkillsMenuProjection, count: usize) usize {
    return if (count > 0) projection.selected_index % count else 0;
}

fn frameLayout(projection: SkillsMenuProjection, row_budget: u16) menu_frame.Layout {
    const count = projection.itemCount();
    return menu_frame.listLayout(count, selectedIndex(projection, count), projection.window_start, listCap(row_budget), row_budget);
}

fn frameSpec(projection: *const SkillsMenuProjection, row_budget: u16, empty_buf: []u8) menu_frame.Spec {
    const count = projection.itemCount();
    const empty = emptyText(projection.*, empty_buf);
    return .{
        .title = "skills",
        .active_tab = skill_runtime.skillMenuFilterLabel(projection.source_filter),
        .ctx = projection,
        .item_count = count,
        .column_count = 2,
        .cell = cell,
        .selected = selectedIndex(projection.*, count),
        .window_start = projection.window_start,
        .list_cap = listCap(row_budget),
        .empty_message = empty.message,
        .empty_hint = empty.hint,
    };
}

fn cell(ctx: *const anyopaque, item: usize, column: usize, _: []u8) []const u8 {
    const projection: *const SkillsMenuProjection = @ptrCast(@alignCast(ctx));
    const skill = projection.itemAt(item) orelse return "";
    return if (column == 0) skill.name else (skill.mod_label orelse skillSourceScopeLabel(skill.source));
}

const EmptyText = struct {
    message: []const u8,
    hint: []const u8 = "",
};

fn emptyText(projection: SkillsMenuProjection, buf: []u8) EmptyText {
    if (projection.items.len == 0) return .{ .message = "no skills.", .hint = "add one to ~/.fx/skills." };
    if (projection.query.len > 0) return .{ .message = "no matching skills." };
    if (projection.source_filter == .all) return .{ .message = "no skills." };
    const message = std.mem.print(buf, "no {s} skills.", .{
        skill_runtime.skillMenuFilterLabel(projection.source_filter),
    }) catch "no skills.";
    return .{ .message = message, .hint = "press tab to change the source." };
}

fn skillSourceScopeLabel(source: skill_runtime.SkillSource) []const u8 {
    return switch (source) {
        .global_fx => "fx · Global",
        .workspace_fx => "fx · Workspace",
        .workspace_shared => "fx · Workspace",
        .workspace_opencode => "OpenCode · Workspace",
        .global_opencode => "OpenCode · Global",
        .workspace_codex => "Codex · Workspace",
        .global_codex => "Codex · Global",
        .workspace_claude => "Claude · Workspace",
        .global_claude => "Claude · Global",
        .workspace_agents => "Agents · Workspace",
        .global_agents => "Agents · Global",
        .workspace_claw => "Claw · Workspace",
        .global_claw => "Claw · Global",
        .mod => "Mod",
    };
}
