const std = @import("std");
const usage = @import("../../usage/usage.zig");
const usage_menu = @import("../../core/session/usage_menu.zig");
const display_width = @import("../../core/shared/display_width.zig");
const list_window = @import("../../core/shared/list_window.zig");
const text_utils = @import("../../core/shared/text_utils.zig");
const row_text = @import("row_text.zig");
const ui_render = @import("../render.zig");

pub const no_matching_models_text = "No matching models";
const no_matching_products_text = "No matching products";

const Allocator = std.mem.Allocator;
const ModelRow = usage.report.ModelRow;
const Period = usage.Period;

pub const max_model_rows: usize = 10;

pub const Projection = struct {
    active: bool = false,
    period: Period = .month,
    selected_model: usize = 0,
    model_window_start: usize = 0,
    detail: bool = false,
    query: []const u8 = "",
    snapshot: ?*const usage.Snapshot = null,
};

const Line = union(enum) {
    heading,
    blank,
    message,
    period_header,
    period_row: Period,
    budget_header,
    budget_row,
    model_header,
    model_row: usize,
    more_row: usize,
    no_models,
    detail_period_header,
    detail_period_row: Period,
    tokens_header,
    tokens_row: Period,
    perf_header,
    perf_row: Period,
    codex_plan_header,
    codex_plan_row,
    codex_limit_header,
    codex_limit_row: usize,
    codex_tokens_header,
    codex_tokens_row: CodexSpan,
    codex_model_header,
    codex_model_line: usize,
    codex_where_header,
    codex_where_row,
    codex_record_header,
    codex_record_row,
    codex_habits_header,
    codex_habits_row,
    grok_note,
    grok_limit_header,
    grok_limit_row,
    grok_product_header,
    grok_product_row: usize,
    grok_no_products,
    grok_plan_header,
    grok_plan_row,
};

const max_lines = 40;

fn rawModels(p: Projection) []const ModelRow {
    const s = p.snapshot orelse return &.{};
    return s.of(p.period).models;
}

fn modelFilter(p: Projection) usage_menu.NameFilter {
    return usage_menu.modelFilter(rawModels(p), p.query);
}

fn listedModelCount(p: Projection) usize {
    return usage_menu.filterCount(modelFilter(p));
}

fn clampedSelectedModel(p: Projection, count: usize) usize {
    return if (count == 0) 0 else @min(p.selected_model, count - 1);
}

fn hasBudget(p: Projection) bool {
    const s = p.snapshot orelse return false;
    return s.budget() != null;
}

fn messageOnly(p: Projection) bool {
    const s = p.snapshot orelse return true;
    if (s.status == .unavailable) return true;
    if (s.scope == .codex) return s.codex_usage == null;
    if (s.scope == .grok) return s.grok_usage == null;
    for (s.views) |v| if (!v.empty()) return false;
    return s.status != .ready;
}

pub fn isCodex(p: Projection) bool {
    const s = p.snapshot orelse return false;
    return s.scope == .codex;
}

pub fn isGrok(p: Projection) bool {
    const s = p.snapshot orelse return false;
    return s.scope == .grok;
}

pub fn isPlan(p: Projection) bool {
    return isCodex(p) or isGrok(p);
}

fn serviceName(p: Projection) []const u8 {
    if (isCodex(p)) return "ChatGPT";
    if (isGrok(p)) return "Grok";
    return "AI Gateway";
}

pub fn showsTables(p: Projection) bool {
    return !messageOnly(p);
}

fn tableRows(p: Projection) usize {
    return 2 + 4 + 1 + (if (hasBudget(p)) @as(usize, 3) else 0) + 1;
}

const detail_rows: usize = 2 + 4 + 1 + 4 + 1 + 4;

pub fn desiredRowCount(p: Projection) usize {
    if (messageOnly(p)) return 3;
    if (isCodex(p)) return codexRows(p, codexSections(p, max_lines));
    if (isGrok(p)) return grokRows(grokSections(p, max_lines));
    if (p.detail) return detail_rows;
    const models = listedModelCount(p);
    if (models == 0) return tableRows(p) + 1;
    return tableRows(p) + @min(models, max_model_rows) + @intFromBool(models > max_model_rows);
}

pub fn visibleModelItems(p: Projection, visible_rows: u16) usize {
    if (isCodex(p)) return codexModelWindow(p, visible_rows).items;
    const models = listedModelCount(p);
    const area = @as(usize, visible_rows) -| tableRows(p);
    if (models <= @min(area, max_model_rows)) return @max(models, 1);
    return @max(@min(area -| 1, max_model_rows), 1);
}

fn layout(p: Projection, visible_rows: usize, buf: *[max_lines]Line) []const Line {
    var n: usize = 0;
    const push = struct {
        fn f(b: *[max_lines]Line, i: *usize, line: Line) void {
            if (i.* < b.len) {
                b[i.*] = line;
                i.* += 1;
            }
        }
    }.f;
    push(buf, &n, .heading);
    push(buf, &n, .blank);
    if (messageOnly(p)) {
        push(buf, &n, .message);
        return buf[0..n];
    }
    if (isCodex(p)) {
        const sections = codexSections(p, visible_rows);
        if (codexProfile(p) != null) {
            push(buf, &n, .codex_tokens_header);
            for (CodexSpan.all) |span| push(buf, &n, .{ .codex_tokens_row = span });
            push(buf, &n, .blank);
        }
        if (sections.model_table) {
            push(buf, &n, .codex_model_header);
            for (0..sections.model_rows) |slot| push(buf, &n, .{ .codex_model_line = slot });
            push(buf, &n, .blank);
        }
        if (sections.where) {
            push(buf, &n, .codex_where_header);
            push(buf, &n, .codex_where_row);
            push(buf, &n, .blank);
        }
        if (sections.record) {
            push(buf, &n, .codex_record_header);
            push(buf, &n, .codex_record_row);
            push(buf, &n, .blank);
        }
        if (sections.habits) {
            push(buf, &n, .codex_habits_header);
            push(buf, &n, .codex_habits_row);
            push(buf, &n, .blank);
        }
        push(buf, &n, .codex_plan_header);
        push(buf, &n, .codex_plan_row);
        const windows = codexWindowCount(p);
        if (windows > 0) {
            push(buf, &n, .blank);
            push(buf, &n, .codex_limit_header);
            for (0..windows) |i| push(buf, &n, .{ .codex_limit_row = i });
        }
        return buf[0..n];
    }
    if (isGrok(p)) {
        const sections = grokSections(p, visible_rows);
        if (sections.note) {
            push(buf, &n, .grok_note);
            push(buf, &n, .blank);
        }
        if (sections.limit) {
            push(buf, &n, .grok_limit_header);
            push(buf, &n, .grok_limit_row);
            push(buf, &n, .blank);
        }
        if (sections.products > 0) {
            push(buf, &n, .grok_product_header);
            for (0..sections.products) |i| push(buf, &n, .{ .grok_product_row = i });
            push(buf, &n, .blank);
        } else if (sections.no_products) {
            push(buf, &n, .grok_product_header);
            push(buf, &n, .grok_no_products);
            push(buf, &n, .blank);
        }
        push(buf, &n, .grok_plan_header);
        push(buf, &n, .grok_plan_row);
        return buf[0..n];
    }
    if (p.detail) {
        push(buf, &n, .detail_period_header);
        for (Period.all) |period| push(buf, &n, .{ .detail_period_row = period });
        push(buf, &n, .blank);
        push(buf, &n, .tokens_header);
        for (Period.all) |period| push(buf, &n, .{ .tokens_row = period });
        push(buf, &n, .blank);
        push(buf, &n, .perf_header);
        for (Period.all) |period| push(buf, &n, .{ .perf_row = period });
        return buf[0..n];
    }
    push(buf, &n, .period_header);
    for (Period.all) |period| push(buf, &n, .{ .period_row = period });
    push(buf, &n, .blank);
    if (hasBudget(p)) {
        push(buf, &n, .budget_header);
        push(buf, &n, .budget_row);
        push(buf, &n, .blank);
    }
    push(buf, &n, .model_header);
    const models = listedModelCount(p);
    if (models == 0) {
        push(buf, &n, .no_models);
        return buf[0..n];
    }
    const visible = visibleModelItems(p, @intCast(@min(visible_rows, std.math.maxInt(u16))));
    const selected = clampedSelectedModel(p, models);
    const start = list_window.updateEdgeStart(
        p.model_window_start,
        models,
        selected,
        @intCast(@min(visible, std.math.maxInt(u16))),
    );
    const end = @min(start + visible, models);
    for (start..end) |index| push(buf, &n, .{ .model_row = index });
    if (end < models) push(buf, &n, .{ .more_row = end });
    return buf[0..n];
}

pub fn composeRow(alloc: Allocator, p: Projection, row_index: u16, visible_rows: u16, width: u16) !std.ArrayList(u8) {
    var buf: [max_lines]Line = undefined;
    const lines = layout(p, visible_rows, &buf);
    if (row_index >= lines.len or row_index >= visible_rows) return .empty;
    const limit: usize = width;
    return switch (lines[row_index]) {
        .heading => composeHeading(alloc, p, limit),
        .blank => .empty,
        .message => composeMessage(alloc, p, limit),
        .period_header => composeCells(alloc, &period_header, .header, "", limit),
        .period_row => |period| composePeriodRow(alloc, p, period, limit),
        .budget_header => composeBudgetHeader(alloc, limit),
        .budget_row => composeBudgetRow(alloc, p, limit),
        .model_header => composeModelHeader(alloc, p, limit),
        .model_row => |index| composeModelRow(alloc, p, index, limit),
        .more_row => |first| composeMoreRow(alloc, p, first, limit),
        .no_models => row_text.composeTextRow(
            alloc,
            if (rawModels(p).len > 0) no_matching_models_text else noModelsRowText(p),
            width,
            ui_render.dim_style,
            2,
        ),
        .detail_period_header => composeCells(alloc, &detail_period_header, .header, "", limit),
        .detail_period_row => |period| composeDetailPeriodRow(alloc, p, period, limit),
        .tokens_header => composeCells(alloc, if (limit >= wideTokensWidth()) &tokens_header_wide else &tokens_header_narrow, .header, "", limit),
        .tokens_row => |period| composeTokensRow(alloc, p, period, limit),
        .perf_header => composeCells(alloc, if (limit >= widePerfWidth()) &perf_header_wide else &perf_header_narrow, .header, "", limit),
        .perf_row => |period| composePerfRow(alloc, p, period, limit),
        .codex_plan_header => composeCodexPlanHeader(alloc, p, limit),
        .codex_plan_row => composeCodexPlanRow(alloc, p, limit),
        .codex_limit_header => composeCodexLimitHeader(alloc, p, limit),
        .codex_limit_row => |index| composeCodexLimitRow(alloc, p, index, limit),
        .codex_tokens_header => composeCells(alloc, &codex_tokens_header, .header, "", limit),
        .codex_tokens_row => |span| composeCodexTokensRow(alloc, p, span, limit),
        .codex_model_header => composeCodexModelHeader(alloc, p, limit),
        .codex_model_line => |slot| composeCodexModelLine(alloc, p, slot, visible_rows, limit),
        .codex_where_header => composeCodexWhere(alloc, p, .header, limit),
        .codex_where_row => composeCodexWhere(alloc, p, .data, limit),
        .codex_record_header => composeColumns(alloc, &record_columns, null, limit),
        .codex_record_row => composeCodexRecordRow(alloc, p, limit),
        .codex_habits_header => composeColumns(alloc, &habits_columns, null, limit),
        .codex_habits_row => composeCodexHabitsRow(alloc, p, limit),
        .grok_note => composeGrokNote(alloc, p, limit),
        .grok_limit_header => composeCells(alloc, &grok_limit_header, .header, "", limit),
        .grok_limit_row => composeGrokLimitRow(alloc, p, limit),
        .grok_product_header => composeGrokProductHeader(alloc, p, limit),
        .grok_product_row => |index| composeGrokProductRow(alloc, p, index, limit),
        .grok_no_products => row_text.composeTextRow(alloc, no_matching_products_text, width, ui_render.dim_style, 2),
        .grok_plan_header => composeGrokPlanHeader(alloc, p, limit),
        .grok_plan_row => composeGrokPlanRow(alloc, p, limit),
    };
}

const Cell = struct {
    text: []const u8,
    width: usize,
    left: bool = false,
};

const Kind = enum {
    header,
    header_labels,
    data,
};

fn composeCells(alloc: Allocator, cells: []const Cell, kind: Kind, row_style: []const u8, limit: usize) !std.ArrayList(u8) {
    var row: std.ArrayList(u8) = .empty;
    errdefer row.deinit(alloc);
    if (row_style.len > 0) try row.appendSlice(alloc, row_style);
    _ = try appendCells(alloc, &row, cells, kind, 0, limit);
    if (row_style.len > 0) try row.appendSlice(alloc, ui_render.reset_style);
    return row;
}

fn appendCells(alloc: Allocator, row: *std.ArrayList(u8), cells: []const Cell, kind: Kind, used_start: usize, limit: usize) !usize {
    var used = used_start;
    for (cells, 0..) |cell, i| {
        if (used + cell.width > limit) break;
        const pad = cell.width -| display_width.visibleWidth(cell.text);
        const style: []const u8 = switch (kind) {
            .header => if (i == 0) ui_render.bold_style else ui_render.dim_style,
            .header_labels => ui_render.dim_style,
            .data => "",
        };
        if (!cell.left) try row.appendNTimes(alloc, ' ', pad);
        if (style.len > 0) try row.appendSlice(alloc, style);
        try row.appendSlice(alloc, cell.text);
        if (style.len > 0) try row.appendSlice(alloc, ui_render.reset_style);
        if (cell.left) try row.appendNTimes(alloc, ' ', pad);
        used += cell.width;
    }
    return used;
}

fn safeText(buf: []u8, text: []const u8) []const u8 {
    var in: usize = 0;
    var out: usize = 0;
    while (in < text.len) {
        const len = std.unicode.utf8ByteSequenceLength(text[in]) catch 1;
        const end = @min(in + len, text.len);
        const piece = text[in..end];
        const keep = piece.len == len and text_utils.isTerminalSafe(piece);
        const n = if (keep) piece.len else 1;
        if (out + n > buf.len) break;
        if (keep) @memcpy(buf[out..][0..n], piece) else buf[out] = '?';
        out += n;
        in = end;
    }
    return buf[0..out];
}

fn headingShowsCatalogTabs(p: Projection) bool {
    if (messageOnly(p) or p.detail) return false;
    if (isCodex(p)) return codexHasPeriods(p);
    return !isGrok(p);
}

fn headingListCount(p: Projection) ?usize {
    if (messageOnly(p) or p.detail) return null;
    if (isCodex(p)) {
        if (!codexHasPeriods(p)) return null;
        return usage_menu.codexModelCount(p.snapshot.?, p.period, p.query);
    }
    if (isGrok(p)) {
        const u = grokUsage(p) orelse return null;
        if (grokTeamUrl(u) != null or !u.hasBilling() or u.products.len == 0) return null;
        return usage_menu.filterCount(usage_menu.grokProductFilter(u.products, p.query));
    }
    return listedModelCount(p);
}

fn appendStyled(alloc: Allocator, row: *std.ArrayList(u8), style: []const u8, text: []const u8) !void {
    try row.appendSlice(alloc, style);
    try row.appendSlice(alloc, text);
    try row.appendSlice(alloc, ui_render.reset_style);
}

fn appendHeadingTabs(alloc: Allocator, row: *std.ArrayList(u8), active_period: Period, compact_only: bool) !void {
    for (Period.all) |period| {
        const active = period == active_period;
        if (compact_only and !active) continue;
        const style = if (active) ui_render.selected_completion_style else ui_render.dim_style;
        try row.appendSlice(alloc, "  ");
        try row.appendSlice(alloc, style);
        if (active) try row.append(alloc, '[');
        try row.appendSlice(alloc, period.label());
        if (active) try row.append(alloc, ']');
        try row.appendSlice(alloc, ui_render.reset_style);
    }
}

fn appendHeadingStatus(alloc: Allocator, row: *std.ArrayList(u8), p: Projection, status: []const u8) !void {
    const failed = if (p.snapshot) |snap| snap.status == .failed else false;
    if (failed) {
        try row.appendSlice(alloc, status);
    } else {
        try appendStyled(alloc, row, ui_render.dim_style, status);
    }
}

const HeadingRightPlan = struct {
    account_room: usize = 0,
    show_status: bool = false,
};

fn tryFitHeadingRight(left_width: usize, account_width: usize, status_width: usize, limit: usize) ?HeadingRightPlan {
    if (left_width > limit) return null;
    const show_status = status_width > 0;
    const status_gap: usize = if (show_status) 3 + status_width else 0;
    if (account_width > 0) {
        const full_needed = left_width + 2 + account_width + status_gap;
        if (full_needed <= limit) {
            return .{ .account_room = account_width, .show_status = show_status };
        }
        const min_needed = left_width + 2 + status_gap;
        if (limit > min_needed) {
            const room = limit - min_needed;
            if (room >= @min(account_width, 8)) {
                return .{ .account_room = room, .show_status = show_status };
            }
        }
    }
    if (left_width + (if (show_status) 2 + status_width else 0) <= limit) {
        return .{ .show_status = show_status };
    }
    return null;
}

fn appendHeadingLeft(alloc: Allocator, out: *std.ArrayList(u8), title: []const u8, show_tabs: bool, period: Period, compact_only: bool) !void {
    try appendStyled(alloc, out, ui_render.selected_completion_style, title);
    if (show_tabs) try appendHeadingTabs(alloc, out, period, compact_only);
}

fn headingLeftWidth(title: []const u8, show_tabs: bool, active_period: Period, compact_only: bool) usize {
    var width = title.len;
    if (!show_tabs) return width;
    for (Period.all) |period| {
        const active = period == active_period;
        if (compact_only and !active) continue;
        width += 2 + period.label().len + if (active) @as(usize, 2) else 0;
    }
    return width;
}

fn composeHeading(alloc: Allocator, p: Projection, limit: usize) !std.ArrayList(u8) {
    var row: std.ArrayList(u8) = .empty;
    errdefer row.deinit(alloc);
    var status_buf: [96]u8 = undefined;
    const status = headingStatus(&status_buf, p);
    const status_width = display_width.visibleWidth(status);

    if (headingListCount(p)) |count| {
        const show_tabs = headingShowsCatalogTabs(p);
        var account_buf: [256]u8 = undefined;
        const account = headingSourceText(&account_buf, p);
        const account_width = display_width.visibleWidth(account);

        var title_buf: [32]u8 = undefined;
        const title = std.mem.print(&title_buf, "Usage {d}", .{count}) catch "Usage";

        var chosen_compact = false;
        var left_width: usize = 0;
        var right_plan: ?HeadingRightPlan = null;

        for ([_]bool{ false, true }) |compact_only| {
            if (compact_only and !show_tabs) break;
            chosen_compact = compact_only;
            left_width = headingLeftWidth(title, show_tabs, p.period, compact_only);
            if (tryFitHeadingRight(left_width, account_width, status_width, limit)) |plan| {
                right_plan = plan;
                break;
            }
        }
        if (right_plan == null and left_width <= limit) {
            right_plan = .{};
        }

        if (right_plan) |plan| {
            try appendHeadingLeft(alloc, &row, title, show_tabs, p.period, chosen_compact);
            const shown_account = if (plan.account_room > 0) @min(account_width, plan.account_room) else 0;
            const sep_width: usize = if (plan.account_room > 0 and plan.show_status) 3 else 0;
            const right_width = shown_account + sep_width + (if (plan.show_status) status_width else 0);
            if (right_width > 0) {
                try row.appendNTimes(alloc, ' ', limit - left_width - right_width);
                if (plan.account_room > 0) {
                    try row.appendSlice(alloc, ui_render.dim_style);
                    try row_text.appendSingleLineEllipsized(alloc, &row, account, plan.account_room);
                    if (plan.show_status) try row.appendSlice(alloc, " · ");
                    try row.appendSlice(alloc, ui_render.reset_style);
                }
                if (plan.show_status) {
                    try appendHeadingStatus(alloc, &row, p, status);
                }
            }
            return row;
        }
        return row_text.composeTextRow(alloc, title, @intCast(@min(limit, std.math.maxInt(u16))), ui_render.selected_completion_style, 0);
    }

    var left_buf: [320]u8 = undefined;
    const left = headingLeft(&left_buf, p);
    const prefix_width: usize = "Usage: ".len;
    const min_left: usize = 12;
    const show_status = status_width > 0 and prefix_width + min_left + 2 + status_width <= limit;
    const left_room = if (show_status) limit - prefix_width - 2 - status_width else limit -| prefix_width;

    try appendStyled(alloc, &row, ui_render.selected_completion_style, "Usage:");
    try row.append(alloc, ' ');
    const left_start = row.items.len;
    if (p.detail) {
        try row_text.appendSingleLineMiddleEllipsized(alloc, &row, left, left_room);
    } else {
        try row_text.appendSingleLineEllipsized(alloc, &row, left, left_room);
    }
    if (show_status) {
        const used = prefix_width + display_width.visibleWidth(row.items[left_start..]);
        try row.appendNTimes(alloc, ' ', limit - used - status_width);
        try appendHeadingStatus(alloc, &row, p, status);
    }
    return row;
}

fn headingSourceText(buf: []u8, p: Projection) []const u8 {
    const s = p.snapshot orelse return "AI Gateway";
    if (s.label.len == 0) return "AI Gateway";
    if (codexProfile(p)) |profile| if (profile.name) |name| {
        var label_buf: [128]u8 = undefined;
        var name_buf: [64]u8 = undefined;
        const label = safeText(&label_buf, s.label);
        return std.mem.print(buf, "{s}, {s}", .{ label, safeText(&name_buf, name) }) catch safeText(buf, s.label);
    };
    return safeText(buf, s.label);
}

fn headingLeft(buf: []u8, p: Projection) []const u8 {
    const s = p.snapshot orelse return "AI Gateway";
    if (s.status == .unavailable) return switch (s.status.unavailable) {
        .no_gateway_sign_in => "not signed in to AI Gateway",
        .no_team => "fx login has no team",
        .unsupported_provider => "this provider's usage isn't shown yet",
        .refresh_needed => "the sign-in needs a refresh",
    };
    if (p.detail) {
        const models = rawModels(p);
        const filter = modelFilter(p);
        const count = usage_menu.filterCount(filter);
        const selected = clampedSelectedModel(p, count);
        if (usage_menu.filterAt(filter, selected)) |raw_index| {
            var name_buf: [256]u8 = undefined;
            const name = safeText(&name_buf, models[raw_index].model);
            return std.mem.print(buf, "{s}, model {d} of {d}", .{ name, selected + 1, count }) catch name;
        }
    }
    return headingSourceText(buf, p);
}

fn headingStatus(buf: []u8, p: Projection) []const u8 {
    const s = p.snapshot orelse return "fetching…";
    var ago_buf: [32]u8 = undefined;
    const ago: ?[]const u8 = if (s.fetchedAtMs()) |at| agoText(&ago_buf, s.now_ms - at) else null;
    return switch (s.status) {
        .fetching => if (messageOnly(p)) "fetching…" else "updating…",
        .ready => if (ago) |a| std.mem.print(buf, "updated {s}", .{a}) catch "" else "nothing fetched today",
        .failed => |f| blk: {
            var failure_buf: [64]u8 = undefined;
            const failure = failureText(&failure_buf, p, f);
            break :blk if (ago) |a|
                std.mem.print(buf, "{s}, last updated {s}", .{ failure, a }) catch failure
            else
                std.mem.print(buf, "{s}", .{failure}) catch failure;
        },
        .unavailable => "",
    };
}

fn agoText(buf: []u8, elapsed_ms: i64) []const u8 {
    const minutes = @divFloor(@max(elapsed_ms, 0), std.time.ms_per_min);
    if (minutes < 1) return "just now";
    const value: u64 = @intCast(if (minutes < 60) minutes else if (minutes < 24 * 60) @divFloor(minutes, 60) else @divFloor(minutes, 24 * 60));
    const unit: []const u8 = if (minutes < 60) "m" else if (minutes < 24 * 60) "h" else "d";
    return std.mem.print(buf, "{d}{s} ago", .{ value, unit }) catch "";
}

fn failureText(buf: []u8, p: Projection, failure: usage.Failure) []const u8 {
    const service = serviceName(p);
    return switch (failure) {
        .network => std.mem.print(buf, "couldn't reach {s}", .{service}) catch "",
        .refused => std.mem.print(buf, "{s} refused this sign-in", .{service}) catch "",
        .not_available => if (isPlan(p)) "usage isn't available for this plan" else "usage reports aren't available for this team",
        .rate_limited => "rate limited, try again shortly",
        .server => std.mem.print(buf, "{s} error", .{service}) catch "",
        .bad_response => std.mem.print(buf, "unexpected {s} response", .{service}) catch "",
        .cache => "couldn't save the usage cache",
    };
}

fn composeMessage(alloc: Allocator, p: Projection, limit: usize) !std.ArrayList(u8) {
    var fetching_buf: [48]u8 = undefined;
    const text: []const u8 = blk: {
        const s = p.snapshot orelse break :blk "fetching usage from AI Gateway";
        break :blk switch (s.status) {
            .unavailable => |u| switch (u) {
                .no_gateway_sign_in => "(use /login, or set AI_GATEWAY_API_KEY)",
                .no_team => "(use /login to pick a team)",
                .unsupported_provider => "(use /provider and pick AI Gateway to see AI Gateway usage)",
                .refresh_needed => "(send a message to renew it, then reopen /usage)",
            },
            .fetching => std.mem.print(&fetching_buf, "fetching usage from {s}", .{serviceName(p)}) catch "fetching usage",
            .failed => "(press ctrl+r to retry)",
            .ready => "no usage yet",
        };
    };
    return row_text.composeTextRow(alloc, text, @intCast(@min(limit, std.math.maxInt(u16))), ui_render.dim_style, 2);
}

fn periodHasData(p: Projection, period: Period) bool {
    const s = p.snapshot orelse return false;
    return !s.of(period).empty();
}

fn noModelsRowText(p: Projection) []const u8 {
    if (!periodHasData(p, p.period)) {
        const s = p.snapshot.?;
        if (s.status == .fetching) return switch (p.period) {
            .today => "fetching today's usage…",
            .days_7 => "fetching 7d usage…",
            .month => "fetching month usage…",
        };
        return switch (p.period) {
            .today => "today's usage unavailable",
            .days_7 => "7d usage unavailable",
            .month => "month usage unavailable",
        };
    }
    return noModelsText(p.period);
}

fn noModelsText(period: Period) []const u8 {
    return switch (period) {
        .today => "no usage today (UTC)",
        .days_7 => "no usage in the last 7 days",
        .month => "no usage this month",
    };
}

const period_header = [_]Cell{
    .{ .text = "period", .width = 8, .left = true },
    .{ .text = "spent", .width = 11 },
    .{ .text = "requests", .width = 10 },
    .{ .text = "tokens", .width = 8 },
};

fn composePeriodRow(alloc: Allocator, p: Projection, period: Period, limit: usize) !std.ArrayList(u8) {
    const ready = periodHasData(p, period);
    const t = p.snapshot.?.of(period).totals;
    var spent: [32]u8 = undefined;
    var requests: [32]u8 = undefined;
    var tokens: [16]u8 = undefined;
    const cells = [_]Cell{
        .{ .text = period.label(), .width = 8, .left = true },
        .{ .text = if (ready) money(&spent, t.total_cost) else "-", .width = 11 },
        .{ .text = if (ready) grouped(&requests, t.request_count) else "-", .width = 10 },
        .{ .text = if (ready) compact(&tokens, t.totalTokens()) else "-", .width = 8 },
    };
    return composeCells(alloc, &cells, .data, "", limit);
}

const BudgetColumns = enum { full, no_resets, small };

fn budgetColumns(limit: usize) BudgetColumns {
    if (limit >= 55) return .full;
    if (limit >= 47) return .no_resets;
    return .small;
}

fn composeBudgetHeader(alloc: Allocator, limit: usize) !std.ArrayList(u8) {
    const full = [_]Cell{
        .{ .text = "budget", .width = 6, .left = true },
        .{ .text = "size", .width = 12 },
        .{ .text = "used", .width = 11 },
        .{ .text = "avail", .width = 12 },
        .{ .text = "use%", .width = 6 },
        .{ .text = "", .width = 2 },
        .{ .text = "resets", .width = 6, .left = true },
    };
    const small = [_]Cell{
        .{ .text = "budget", .width = 6, .left = true },
        .{ .text = "used", .width = 11 },
        .{ .text = "avail", .width = 12 },
        .{ .text = "use%", .width = 6 },
    };
    return switch (budgetColumns(limit)) {
        .full => composeCells(alloc, &full, .header, "", limit),
        .no_resets => composeCells(alloc, full[0..5], .header, "", limit),
        .small => composeCells(alloc, &small, .header, "", limit),
    };
}

fn composeBudgetRow(alloc: Allocator, p: Projection, limit: usize) !std.ArrayList(u8) {
    const s = p.snapshot.?;
    const b = s.budget().?;
    var size: [32]u8 = undefined;
    var used: [32]u8 = undefined;
    var avail: [32]u8 = undefined;
    var pct_buf: [16]u8 = undefined;
    var resets_buf: [16]u8 = undefined;
    const pct: u64 = if (b.limit > 0) @intFromFloat(@min(@round(b.spent / b.limit * 100), 999)) else 0;
    const resets: []const u8 = if (s.budgetResetDay()) |day| shortDay(&resets_buf, day) else "-";
    const full = [_]Cell{
        .{ .text = "user", .width = 6, .left = true },
        .{ .text = money(&size, b.limit), .width = 12 },
        .{ .text = money(&used, b.spent), .width = 11 },
        .{ .text = money(&avail, @max(b.limit - b.spent, 0)), .width = 12 },
        .{ .text = std.mem.print(&pct_buf, "{d}%", .{pct}) catch "", .width = 6 },
        .{ .text = "", .width = 2 },
        .{ .text = resets, .width = 6, .left = true },
    };
    const small = [_]Cell{ full[0], full[2], full[3], full[4] };
    return switch (budgetColumns(limit)) {
        .full => composeCells(alloc, &full, .data, "", limit),
        .no_resets => composeCells(alloc, full[0..5], .data, "", limit),
        .small => composeCells(alloc, &small, .data, "", limit),
    };
}

fn shortDay(buf: []u8, day: i64) []const u8 {
    const months = [_][]const u8{ "jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec" };
    const md = usage.report.monthDay(day);
    return std.mem.print(buf, "{s} {d}", .{ months[md.month - 1], md.day }) catch "";
}

const ModelColumns = enum { full, no_share, small };

const ModelLayout = struct {
    columns: ModelColumns,
    name_width: usize,
};

const gutter: usize = 2;

fn modelColumnsWidth(columns: ModelColumns) usize {
    return switch (columns) {
        .full => 11 + 8 + 10 + 8,
        .no_share => 11 + 10 + 8,
        .small => 11 + 10,
    };
}

fn modelLayout(p: Projection, limit: usize) ModelLayout {
    var name_width = display_width.visibleWidth("model");
    var safe_buf: [256]u8 = undefined;
    for (rawModels(p)) |model| name_width = @max(name_width, display_width.visibleWidth(safeText(&safe_buf, model.model)));
    const room = limit -| gutter;
    for ([_]ModelColumns{ .full, .no_share, .small }) |columns| {
        if (name_width + modelColumnsWidth(columns) <= room) return .{ .columns = columns, .name_width = name_width };
    }
    return .{ .columns = .small, .name_width = @max(room -| modelColumnsWidth(.small), 8) };
}

fn modelCells(columns: ModelColumns, spent: []const u8, share: []const u8, requests: []const u8, tokens: []const u8, out: *[4]Cell) []const Cell {
    out[0] = .{ .text = spent, .width = 11 };
    switch (columns) {
        .full => {
            out[1] = .{ .text = share, .width = 8 };
            out[2] = .{ .text = requests, .width = 10 };
            out[3] = .{ .text = tokens, .width = 8 };
            return out[0..4];
        },
        .no_share => {
            out[1] = .{ .text = requests, .width = 10 };
            out[2] = .{ .text = tokens, .width = 8 };
            return out[0..3];
        },
        .small => {
            out[1] = .{ .text = requests, .width = 10 };
            return out[0..2];
        },
    }
}

fn composeModelHeader(alloc: Allocator, p: Projection, limit: usize) !std.ArrayList(u8) {
    const l = modelLayout(p, limit);
    var rest: [4]Cell = undefined;
    const numbers = modelCells(l.columns, "spent", "share", "requests", "tokens", &rest);
    var row: std.ArrayList(u8) = .empty;
    errdefer row.deinit(alloc);
    try row.appendNTimes(alloc, ' ', gutter);
    const name = [_]Cell{.{ .text = "model", .width = l.name_width, .left = true }};
    const used = try appendCells(alloc, &row, &name, .header, gutter, limit);
    _ = try appendCells(alloc, &row, numbers, .header_labels, used, limit);
    return row;
}

fn composeModelRow(alloc: Allocator, p: Projection, index: usize, limit: usize) !std.ArrayList(u8) {
    const models = rawModels(p);
    const info = usage_menu.filterAtWithCount(modelFilter(p), index);
    const model = models[info.raw_index orelse return .empty];
    const total = p.snapshot.?.of(p.period).totals.total_cost;
    const l = modelLayout(p, limit);
    var spent: [32]u8 = undefined;
    var share: [16]u8 = undefined;
    var requests: [32]u8 = undefined;
    var tokens: [16]u8 = undefined;
    var rest: [4]Cell = undefined;
    const numbers = modelCells(
        l.columns,
        money(&spent, model.totals.total_cost),
        percent(&share, shareOf(model.totals.total_cost, total)),
        grouped(&requests, model.totals.request_count),
        compact(&tokens, model.totals.totalTokens()),
        &rest,
    );
    const selected = index == clampedSelectedModel(p, info.count);
    var row: std.ArrayList(u8) = .empty;
    errdefer row.deinit(alloc);
    try row.appendNTimes(alloc, ' ', gutter);
    try row.appendSlice(alloc, if (selected) ui_render.selected_completion_style else ui_render.dim_style);
    try appendName(alloc, &row, model.model, l.name_width);
    _ = try appendCells(alloc, &row, numbers, .data, gutter + l.name_width, limit);
    try row.appendSlice(alloc, ui_render.reset_style);
    return row;
}

fn appendName(alloc: Allocator, row: *std.ArrayList(u8), name: []const u8, name_width: usize) !void {
    var safe_buf: [256]u8 = undefined;
    const safe = safeText(&safe_buf, name);
    const start = row.items.len;
    try row_text.appendSingleLineMiddleEllipsized(alloc, row, safe, name_width);
    const shown = display_width.visibleWidth(row.items[start..]);
    try row.appendNTimes(alloc, ' ', name_width -| shown);
}

fn composeMoreRow(alloc: Allocator, p: Projection, first: usize, limit: usize) !std.ArrayList(u8) {
    const models = rawModels(p);
    const filter = modelFilter(p);
    var sum: usage.report.Totals = .{};
    var count: usize = 0;
    var display_index: usize = 0;
    for (models, 0..) |model, raw_index| {
        if (!usage_menu.filterKeeps(filter, raw_index)) continue;
        if (display_index >= first) sum.add(model.totals);
        display_index += 1;
        count += 1;
    }
    const total = p.snapshot.?.of(p.period).totals.total_cost;
    const l = modelLayout(p, limit);
    var label_buf: [32]u8 = undefined;
    var spent: [32]u8 = undefined;
    var share: [16]u8 = undefined;
    var requests: [32]u8 = undefined;
    var tokens: [16]u8 = undefined;
    var rest: [4]Cell = undefined;
    const numbers = modelCells(
        l.columns,
        money(&spent, sum.total_cost),
        percent(&share, shareOf(sum.total_cost, total)),
        grouped(&requests, sum.request_count),
        compact(&tokens, sum.totalTokens()),
        &rest,
    );
    var row: std.ArrayList(u8) = .empty;
    errdefer row.deinit(alloc);
    try row.appendSlice(alloc, ui_render.dim_style);
    try row.appendNTimes(alloc, ' ', gutter);
    try appendName(alloc, &row, std.mem.print(&label_buf, "{d} more", .{count -| first}) catch "more", l.name_width);
    _ = try appendCells(alloc, &row, numbers, .data, gutter + l.name_width, limit);
    try row.appendSlice(alloc, ui_render.reset_style);
    return row;
}

fn selectedName(p: Projection) ?[]const u8 {
    const models = rawModels(p);
    const filter = modelFilter(p);
    const count = usage_menu.filterCount(filter);
    const raw_index = usage_menu.filterAt(filter, clampedSelectedModel(p, count)) orelse return null;
    return models[raw_index].model;
}

fn detailRow(p: Projection, period: Period) ?ModelRow {
    const name = selectedName(p) orelse return null;
    for (p.snapshot.?.of(period).models) |model| {
        if (std.mem.eql(u8, model.model, name)) return model;
    }
    return null;
}

const detail_period_header = [_]Cell{
    .{ .text = "period", .width = 8, .left = true },
    .{ .text = "spent", .width = 11 },
    .{ .text = "share", .width = 8 },
    .{ .text = "requests", .width = 10 },
    .{ .text = "tokens", .width = 8 },
};

fn composeDetailPeriodRow(alloc: Allocator, p: Projection, period: Period, limit: usize) !std.ArrayList(u8) {
    const row = detailRow(p, period);
    const total = p.snapshot.?.of(period).totals.total_cost;
    var spent: [32]u8 = undefined;
    var share: [16]u8 = undefined;
    var requests: [32]u8 = undefined;
    var tokens: [16]u8 = undefined;
    const cells = [_]Cell{
        .{ .text = period.label(), .width = 8, .left = true },
        .{ .text = if (row) |r| money(&spent, r.totals.total_cost) else "-", .width = 11 },
        .{ .text = if (row) |r| percent(&share, shareOf(r.totals.total_cost, total)) else "-", .width = 8 },
        .{ .text = if (row) |r| grouped(&requests, r.totals.request_count) else "-", .width = 10 },
        .{ .text = if (row) |r| compact(&tokens, r.totals.totalTokens()) else "-", .width = 8 },
    };
    return composeCells(alloc, &cells, .data, "", limit);
}

const tokens_header_wide = [_]Cell{
    .{ .text = "tokens", .width = 8, .left = true },
    .{ .text = "input", .width = 9 },
    .{ .text = "output", .width = 9 },
    .{ .text = "reasoning", .width = 11 },
    .{ .text = "cache read", .width = 12 },
    .{ .text = "cache write", .width = 13 },
};

const tokens_header_narrow = [_]Cell{
    .{ .text = "tokens", .width = 6, .left = true },
    .{ .text = "in", .width = 7 },
    .{ .text = "out", .width = 7 },
    .{ .text = "reason", .width = 8 },
    .{ .text = "cache rd", .width = 10 },
    .{ .text = "cache wr", .width = 10 },
};

fn cellsWidth(cells: []const Cell) usize {
    var w: usize = 0;
    for (cells) |cell| w += cell.width;
    return w;
}

fn wideTokensWidth() usize {
    return cellsWidth(&tokens_header_wide);
}

fn composeTokensRow(alloc: Allocator, p: Projection, period: Period, limit: usize) !std.ArrayList(u8) {
    const header: []const Cell = if (limit >= wideTokensWidth()) &tokens_header_wide else &tokens_header_narrow;
    const row = detailRow(p, period);
    var bufs: [5][16]u8 = undefined;
    const values = if (row) |r| [5]u64{
        r.totals.input_tokens,
        r.totals.output_tokens,
        r.totals.reasoning_tokens,
        r.totals.cache_read_tokens,
        r.totals.cache_write_tokens,
    } else null;
    var cells: [6]Cell = undefined;
    cells[0] = .{ .text = period.label(), .width = header[0].width, .left = true };
    for (1..6) |i| {
        cells[i] = .{
            .text = if (values) |v| compact(&bufs[i - 1], v[i - 1]) else "-",
            .width = header[i].width,
        };
    }
    return composeCells(alloc, &cells, .data, "", limit);
}

const perf_header_wide = [_]Cell{
    .{ .text = "perf", .width = 8, .left = true },
    .{ .text = "cache hit", .width = 11 },
    .{ .text = "p90 ttft", .width = 10 },
    .{ .text = "p90 tok/s", .width = 11 },
    .{ .text = "errors", .width = 8 },
};

const perf_header_narrow = [_]Cell{
    .{ .text = "perf", .width = 5, .left = true },
    .{ .text = "cache hit", .width = 10 },
    .{ .text = "p90 ttft", .width = 9 },
    .{ .text = "tok/s", .width = 7 },
    .{ .text = "errors", .width = 7 },
};

fn widePerfWidth() usize {
    return cellsWidth(&perf_header_wide);
}

fn composePerfRow(alloc: Allocator, p: Projection, period: Period, limit: usize) !std.ArrayList(u8) {
    const header: []const Cell = if (limit >= widePerfWidth()) &perf_header_wide else &perf_header_narrow;
    const t: ?usage.report.Totals = if (detailRow(p, period)) |r| r.totals else null;
    var hit: [16]u8 = undefined;
    var ttft: [16]u8 = undefined;
    var tps: [16]u8 = undefined;
    var errors: [16]u8 = undefined;
    const cells = [_]Cell{
        .{ .text = period.label(), .width = header[0].width, .left = true },
        .{ .text = optionalPercent(&hit, if (t) |v| v.cacheHitPct() else null), .width = header[1].width },
        .{ .text = duration(&ttft, if (t) |v| v.p90TtftMs() else null), .width = header[2].width },
        .{ .text = if (t) |v| (if (v.p90Tps()) |x| std.mem.print(&tps, "{d:.0}", .{x}) catch "-" else "-") else "-", .width = header[3].width },
        .{ .text = optionalPercent(&errors, if (t) |v| v.errorPct() else null), .width = header[4].width },
    };
    return composeCells(alloc, &cells, .data, "", limit);
}

const CodexWindow = struct {
    limit: *const usage.codex.Limit,
    window: usage.codex.Window,
};

fn codexUsage(p: Projection) ?usage.codex.Usage {
    const s = p.snapshot orelse return null;
    return s.codex_usage;
}

fn codexWindowCount(p: Projection) usize {
    const u = codexUsage(p) orelse return 0;
    var n: usize = 0;
    for (u.limits) |limit| n += @as(usize, @intFromBool(limit.primary != null)) + @intFromBool(limit.secondary != null);
    return n;
}

fn codexWindowAt(p: Projection, index: usize) ?CodexWindow {
    const u = codexUsage(p) orelse return null;
    var n: usize = 0;
    for (u.limits) |*limit| {
        for ([_]?usage.codex.Window{ limit.primary, limit.secondary }) |maybe| {
            const window = maybe orelse continue;
            if (n == index) return .{ .limit = limit, .window = window };
            n += 1;
        }
    }
    return null;
}

fn codexPlanWidth(p: Projection) usize {
    const u = codexUsage(p) orelse return 10;
    return std.math.clamp(display_width.visibleWidth(u.plan) + 2, 10, 24);
}

fn composeCodexPlanHeader(alloc: Allocator, p: Projection, limit: usize) !std.ArrayList(u8) {
    const cells = [_]Cell{
        .{ .text = "plan", .width = codexPlanWidth(p), .left = true },
        .{ .text = "credits", .width = 11 },
        .{ .text = "spend limit", .width = 14 },
    };
    return composeCells(alloc, &cells, .header, "", limit);
}

fn composeCodexPlanRow(alloc: Allocator, p: Projection, limit: usize) !std.ArrayList(u8) {
    const u = codexUsage(p).?;
    const plan_width = codexPlanWidth(p);
    var plan_buf: [64]u8 = undefined;
    var balance_buf: [64]u8 = undefined;
    const plan = safeText(&plan_buf, u.plan);
    const credits: []const u8 = if (u.credits) |c|
        (if (c.unlimited) "unlimited" else if (c.balance) |b| safeText(&balance_buf, b) else if (c.has_credits) "yes" else "none")
    else
        "-";
    const cells = [_]Cell{
        .{ .text = plan[0..@min(plan.len, plan_width - 1)], .width = plan_width, .left = true },
        .{ .text = credits[0..@min(credits.len, 10)], .width = 11 },
        .{ .text = if (u.spend_limit_reached) "reached" else "not reached", .width = 14 },
    };
    return composeCells(alloc, &cells, .data, "", limit);
}

fn codexNameWidth(p: Projection) usize {
    var width: usize = "limit".len;
    if (codexUsage(p)) |u| for (u.limits) |l| {
        width = @max(width, display_width.visibleWidth(l.name));
    };
    return @min(width, 32) + 2;
}

fn composeCodexLimitHeader(alloc: Allocator, p: Projection, limit: usize) !std.ArrayList(u8) {
    const cells = [_]Cell{
        .{ .text = "limit", .width = codexNameWidth(p), .left = true },
        .{ .text = "window", .width = 6 },
        .{ .text = "used", .width = 7 },
        .{ .text = "", .width = 2 },
        .{ .text = "resets", .width = 10, .left = true },
    };
    return composeCells(alloc, &cells, .header, "", limit);
}

fn composeCodexLimitRow(alloc: Allocator, p: Projection, index: usize, limit: usize) !std.ArrayList(u8) {
    const w = codexWindowAt(p, index) orelse return .empty;
    const name_width = codexNameWidth(p);
    var name_buf: [64]u8 = undefined;
    var window_buf: [16]u8 = undefined;
    var used_buf: [16]u8 = undefined;
    var resets_buf: [24]u8 = undefined;
    const name = safeText(&name_buf, w.limit.name);
    const now = p.snapshot.?.now_ms;
    const cells = [_]Cell{
        .{ .text = name[0..@min(name.len, name_width - 2)], .width = name_width, .left = true },
        .{ .text = windowLength(&window_buf, w.window.window_seconds), .width = 6 },
        .{ .text = std.mem.print(&used_buf, "{d:.0}%", .{w.window.used_percent}) catch "-", .width = 7 },
        .{ .text = "", .width = 2 },
        .{ .text = if (w.window.resets_at_ms) |at| resetsIn(&resets_buf, at - now) else "-", .width = 10, .left = true },
    };
    return composeCells(alloc, &cells, .data, "", limit);
}

fn grokUsage(p: Projection) ?usage.grok.Usage {
    const s = p.snapshot orelse return null;
    return s.grok_usage;
}

const GrokSections = struct {
    note: bool = false,
    limit: bool = false,
    products: usize = 0,
    no_products: bool = false,
};

fn grokRows(sections: GrokSections) usize {
    var rows: usize = 2 + 2;
    if (sections.note) rows += 2;
    if (sections.limit) rows += 3;
    if (sections.products > 0) rows += 2 + sections.products;
    if (sections.no_products) rows += 3;
    return rows;
}

fn grokSections(p: Projection, visible_rows: usize) GrokSections {
    const u = grokUsage(p) orelse return .{};
    if (grokTeamUrl(u) != null or !u.hasBilling()) return .{ .note = true };
    const matched = if (u.products.len > 0) usage_menu.filterCount(usage_menu.grokProductFilter(u.products, p.query)) else 0;
    var sections: GrokSections = .{
        .limit = u.used_percent != null,
        .products = matched,
        .no_products = u.products.len > 0 and matched == 0,
    };
    if (grokRows(sections) > visible_rows) {
        sections.products = 0;
        sections.no_products = false;
    }
    return sections;
}

fn grokTeamUrl(u: usage.grok.Usage) ?[]const u8 {
    const s = u.settings orelse return null;
    return s.usage_url;
}

fn composeGrokNote(alloc: Allocator, p: Projection, limit: usize) !std.ArrayList(u8) {
    const u = grokUsage(p).?;
    var buf: [600]u8 = undefined;
    var url_buf: [512]u8 = undefined;
    const text = if (grokTeamUrl(u)) |url|
        std.mem.print(&buf, "usage is managed by your team: {s}", .{safeText(&url_buf, url)}) catch "usage is managed by your team"
    else
        "no billing data for this plan";
    return row_text.composeTextRow(alloc, text, @intCast(@min(limit, std.math.maxInt(u16))), ui_render.dim_style, 2);
}

const grok_limit_header = [_]Cell{
    .{ .text = "limit", .width = 7, .left = true },
    .{ .text = "window", .width = 6 },
    .{ .text = "used", .width = 7 },
    .{ .text = "", .width = 2 },
    .{ .text = "resets", .width = 10, .left = true },
};

fn composeGrokLimitRow(alloc: Allocator, p: Projection, limit: usize) !std.ArrayList(u8) {
    const u = grokUsage(p).?;
    var used_buf: [16]u8 = undefined;
    var resets_buf: [24]u8 = undefined;
    const cells = [_]Cell{
        .{ .text = "grok", .width = 7, .left = true },
        .{ .text = if (u.period) |kind| switch (kind) {
            .weekly => "7d",
            .monthly => "month",
        } else "-", .width = 6 },
        .{ .text = std.mem.print(&used_buf, "{d:.0}%", .{@floor(u.used_percent orelse 0)}) catch "-", .width = 7 },
        .{ .text = "", .width = 2 },
        .{ .text = if (u.resets_at_ms) |at| resetsIn(&resets_buf, at - p.snapshot.?.now_ms) else "-", .width = 10, .left = true },
    };
    return composeCells(alloc, &cells, .data, "", limit);
}

fn grokProductNameWidth(u: usage.grok.Usage) usize {
    var width: usize = "product".len;
    for (u.products) |product| width = @max(width, display_width.visibleWidth(product.name));
    return @min(width, 24) + 2;
}

fn composeGrokProductHeader(alloc: Allocator, p: Projection, limit: usize) !std.ArrayList(u8) {
    const cells = [_]Cell{
        .{ .text = "product", .width = grokProductNameWidth(grokUsage(p).?), .left = true },
        .{ .text = "used", .width = 7 },
    };
    return composeCells(alloc, &cells, .header, "", limit);
}

fn composeGrokProductRow(alloc: Allocator, p: Projection, index: usize, limit: usize) !std.ArrayList(u8) {
    const u = grokUsage(p).?;
    const raw_index = usage_menu.filterAt(usage_menu.grokProductFilter(u.products, p.query), index) orelse return .empty;
    const product = u.products[raw_index];
    const name_width = grokProductNameWidth(u);
    var name_buf: [64]u8 = undefined;
    var used_buf: [8]u8 = undefined;
    const name = safeText(&name_buf, product.name);
    const cells = [_]Cell{
        .{ .text = name[0..@min(name.len, name_width - 2)], .width = name_width, .left = true },
        .{ .text = usage.codex.formatShare(&used_buf, product.used_percent), .width = 7 },
    };
    return composeCells(alloc, &cells, .data, "", limit);
}

fn grokPlanWidth(u: usage.grok.Usage) usize {
    const plan = u.plan() orelse "-";
    return std.math.clamp(display_width.visibleWidth(plan) + 2, 10, 24);
}

fn centsText(buf: []u8, cents: i64) []const u8 {
    const magnitude: u64 = @intCast(@max(cents, 0));
    var whole: [24]u8 = undefined;
    return std.mem.print(buf, "${s}.{d:0>2}", .{ grouped(&whole, magnitude / 100), magnitude % 100 }) catch "-";
}

fn grokPayg(buf: *[64]u8, u: usage.grok.Usage) []const u8 {
    const cap = u.on_demand_cap_cents orelse 0;
    const turned_off = if (u.settings) |s| (if (s.on_demand_enabled) |on| !on else false) else false;
    if (cap <= 0 or turned_off) return "off";
    var used_buf: [24]u8 = undefined;
    var cap_buf: [24]u8 = undefined;
    return std.mem.print(buf, "{s} of {s}", .{ centsText(&used_buf, u.on_demand_used_cents orelse 0), centsText(&cap_buf, cap) }) catch "-";
}

fn grokPaygWidth(u: usage.grok.Usage) usize {
    var buf: [64]u8 = undefined;
    return @max(display_width.visibleWidth(grokPayg(&buf, u)), "pay as you go".len);
}

fn composeGrokPlanHeader(alloc: Allocator, p: Projection, limit: usize) !std.ArrayList(u8) {
    const u = grokUsage(p).?;
    const cells = [_]Cell{
        .{ .text = "plan", .width = grokPlanWidth(u), .left = true },
        .{ .text = "credits", .width = 11 },
        .{ .text = "", .width = 3 },
        .{ .text = "pay as you go", .width = grokPaygWidth(u), .left = true },
    };
    return composeCells(alloc, &cells, .header, "", limit);
}

fn composeGrokPlanRow(alloc: Allocator, p: Projection, limit: usize) !std.ArrayList(u8) {
    const u = grokUsage(p).?;
    const plan_width = grokPlanWidth(u);
    var plan_buf: [64]u8 = undefined;
    var credits_buf: [24]u8 = undefined;
    var payg_buf: [64]u8 = undefined;
    const plan = safeText(&plan_buf, u.plan() orelse "-");
    const credits: []const u8 = if (u.prepaid_cents) |c| (if (c > 0) centsText(&credits_buf, c) else "none") else "-";
    const payg = grokPayg(&payg_buf, u);
    const cells = [_]Cell{
        .{ .text = plan[0..@min(plan.len, plan_width - 1)], .width = plan_width, .left = true },
        .{ .text = credits, .width = 11 },
        .{ .text = "", .width = 3 },
        .{ .text = payg, .width = grokPaygWidth(u), .left = true },
    };
    return composeCells(alloc, &cells, .data, "", limit);
}

const CodexSpan = enum {
    today,
    days_7,
    month,
    lifetime,

    const all = [_]CodexSpan{ .today, .days_7, .month, .lifetime };

    fn label(self: CodexSpan) []const u8 {
        return switch (self) {
            .today => "today",
            .days_7 => "7d",
            .month => "month",
            .lifetime => "lifetime",
        };
    }
};

const Share = usage.codex.Share;
const max_shares = usage.codex.max_shares;

fn codexProfile(p: Projection) ?usage.codex.Profile {
    const u = codexUsage(p) orelse return null;
    return u.profile;
}

pub fn codexHasPeriods(p: Projection) bool {
    const s = p.snapshot orelse return false;
    return isCodex(p) and s.codexBreakdown() != null;
}

fn rawModelShares(p: Projection, buf: *[max_shares]Share) []Share {
    const s = p.snapshot orelse return buf[0..0];
    return s.codexModelShares(p.period, buf);
}

fn modelShares(p: Projection, buf: *[max_shares]Share) []Share {
    const s = p.snapshot orelse return buf[0..0];
    return usage_menu.filteredCodexShares(s, p.period, p.query, buf);
}

fn surfaceShares(p: Projection, buf: *[max_shares]Share) []Share {
    const s = p.snapshot orelse return buf[0..0];
    return s.codexSurfaceShares(p.period, buf);
}

fn hasRecord(profile: usage.codex.Profile) bool {
    return profile.peak_day_tokens != null or profile.longest_turn_seconds != null or
        profile.streak_days != null or profile.best_streak_days != null or profile.chats != null;
}

fn hasHabits(profile: usage.codex.Profile) bool {
    return profile.fast_mode_percent != null or profile.reasoning != null;
}

const CodexSections = struct {
    model_table: bool = false,
    model_rows: usize = 0,
    where: bool = false,
    record: bool = false,
    habits: bool = false,
};

fn codexMostModels(p: Projection) usize {
    const s = p.snapshot orelse return 1;
    var buf: [max_shares]Share = undefined;
    var most: usize = 1;
    for (Period.all) |period| most = @max(most, s.codexModelShares(period, &buf).len);
    return most;
}

fn codexRows(p: Projection, sections: CodexSections) usize {
    var rows: usize = 2 + 2;
    if (codexProfile(p) != null) rows += 1 + CodexSpan.all.len + 1;
    if (sections.model_table) rows += 1 + sections.model_rows + 1;
    if (sections.where) rows += 3;
    if (sections.record) rows += 3;
    if (sections.habits) rows += 3;
    const windows = codexWindowCount(p);
    if (windows > 0) rows += 2 + windows;
    return rows;
}

fn codexSections(p: Projection, visible_rows: usize) CodexSections {
    var sections: CodexSections = .{};
    if (p.snapshot) |s| if (s.codexBreakdown() != null) {
        var buf: [max_shares]Share = undefined;
        sections.model_table = true;
        sections.model_rows = codexMostModels(p);
        sections.where = s.codexSurfacesAll(&buf).len > 0;
    };
    if (codexProfile(p)) |profile| {
        sections.record = hasRecord(profile);
        sections.habits = hasHabits(profile);
    }
    while (codexRows(p, sections) > visible_rows) {
        if (sections.habits) {
            sections.habits = false;
        } else if (sections.record) {
            sections.record = false;
        } else if (sections.where) {
            sections.where = false;
        } else if (sections.model_rows > 2) {
            sections.model_rows -= 1;
        } else break;
    }
    return sections;
}

const ModelWindow = struct {
    start: usize = 0,
    items: usize = 0,
    more: bool = false,
};

fn codexModelWindow(p: Projection, visible_rows: usize) ModelWindow {
    const s = p.snapshot orelse return .{};
    const count = usage_menu.codexModelCount(s, p.period, p.query);
    const rows = codexSections(p, visible_rows).model_rows;
    if (count <= rows) return .{ .items = count };
    const items = @max(rows -| 1, 1);
    return .{ .start = @min(p.model_window_start, count - items), .items = items, .more = true };
}

const codex_tokens_header = [_]Cell{
    .{ .text = "period", .width = 10, .left = true },
    .{ .text = "tokens", .width = 10 },
};

fn composeCodexTokensRow(alloc: Allocator, p: Projection, span: CodexSpan, limit: usize) !std.ArrayList(u8) {
    const s = p.snapshot.?;
    const value: ?u64 = switch (span) {
        .today => s.codexTokens(.today),
        .days_7 => s.codexTokens(.days_7),
        .month => s.codexTokens(.month),
        .lifetime => codexProfile(p).?.lifetime_tokens,
    };
    var buf: [16]u8 = undefined;
    const cells = [_]Cell{
        .{ .text = span.label(), .width = 10, .left = true },
        .{ .text = if (value) |v| tenths(&buf, v) else "-", .width = 10 },
    };
    return composeCells(alloc, &cells, .data, "", limit);
}

const model_tail_width: usize = 2 + 8 + 7;

fn codexModelNameWidth(p: Projection, limit: usize) usize {
    var width: usize = "model".len;
    if (p.snapshot) |s| {
        var buf: [max_shares]Share = undefined;
        var safe_buf: [64]u8 = undefined;
        for (s.codexModelsAll(&buf)) |m| width = @max(width, display_width.visibleWidth(safeText(&safe_buf, m.name)));
    }
    return @max(@min(width, limit -| model_tail_width), 8);
}

fn composeCodexModelHeader(alloc: Allocator, p: Projection, limit: usize) !std.ArrayList(u8) {
    const cells = [_]Cell{
        .{ .text = "model", .width = codexModelNameWidth(p, limit), .left = true },
        .{ .text = "", .width = 2 },
        .{ .text = "speed", .width = 8, .left = true },
        .{ .text = "share", .width = 7 },
    };
    return composeCells(alloc, &cells, .header, "", limit);
}

fn composeCodexModelLine(alloc: Allocator, p: Projection, slot: usize, visible_rows: usize, limit: usize) !std.ArrayList(u8) {
    var buf: [max_shares]Share = undefined;
    const shares = modelShares(p, &buf);
    if (shares.len == 0) {
        if (slot == 0) {
            var raw_buf: [max_shares]Share = undefined;
            const has_raw = rawModelShares(p, &raw_buf).len > 0;
            const text = if (has_raw) no_matching_models_text else codexEmptyText(p.period);
            return row_text.composeTextRow(alloc, text, @intCast(@min(limit, std.math.maxInt(u16))), ui_render.dim_style, 2);
        }
        return .empty;
    }
    const window = codexModelWindow(p, visible_rows);
    if (slot < window.items) return composeCodexModelRow(alloc, p, shares[window.start + slot], limit);
    if (slot == window.items and window.more) return composeCodexModelMore(alloc, p, shares, window, limit);
    return .empty;
}

fn composeCodexModelRow(alloc: Allocator, p: Projection, share: Share, limit: usize) !std.ArrayList(u8) {
    const name_width = codexModelNameWidth(p, limit);
    var row: std.ArrayList(u8) = .empty;
    errdefer row.deinit(alloc);
    try appendName(alloc, &row, share.name, name_width);
    var speed_buf: [8]u8 = undefined;
    var share_buf: [8]u8 = undefined;
    const cells = [_]Cell{
        .{ .text = "", .width = 2 },
        .{ .text = safeText(&speed_buf, share.speed), .width = 8, .left = true },
        .{ .text = usage.codex.formatShare(&share_buf, share.percent), .width = 7 },
    };
    _ = try appendCells(alloc, &row, &cells, .data, name_width, limit);
    return row;
}

fn composeCodexModelMore(alloc: Allocator, p: Projection, shares: []const Share, window: ModelWindow, limit: usize) !std.ArrayList(u8) {
    var rest: f64 = 0;
    for (shares, 0..) |s, i| {
        if (i < window.start or i >= window.start + window.items) rest += s.percent;
    }
    const arrow = if (window.start + window.items < shares.len) "↓" else "↑";
    var label_buf: [32]u8 = undefined;
    var share_buf: [8]u8 = undefined;
    const cells = [_]Cell{
        .{ .text = std.mem.print(&label_buf, "{s} {d} more", .{ arrow, shares.len - window.items }) catch "more", .width = codexModelNameWidth(p, limit), .left = true },
        .{ .text = "", .width = 2 + 8 },
        .{ .text = usage.codex.formatShare(&share_buf, rest), .width = 7 },
    };
    return composeCells(alloc, &cells, .data, "", limit);
}

fn codexEmptyText(period: Period) []const u8 {
    return switch (period) {
        .today => "no Codex usage reported today",
        .days_7 => "no Codex usage reported in the last 7 days",
        .month => "no Codex usage reported this month",
    };
}

const where_label_width: usize = 16;

fn composeCodexWhere(alloc: Allocator, p: Projection, kind: Kind, limit: usize) !std.ArrayList(u8) {
    const s = p.snapshot.?;
    var column_buf: [max_shares]Share = undefined;
    const columns = s.codexSurfacesAll(&column_buf);
    var current_buf: [max_shares]Share = undefined;
    const current = surfaceShares(p, &current_buf);
    var label_buf: [24]u8 = undefined;
    var name_bufs: [max_shares][64]u8 = undefined;
    var share_bufs: [max_shares][8]u8 = undefined;
    var cells: [max_shares + 1]Cell = undefined;
    cells[0] = .{
        .text = if (kind == .header) (std.mem.print(&label_buf, "where ({s})", .{p.period.label()}) catch "where") else "",
        .width = where_label_width,
        .left = true,
    };
    for (columns, 0..) |column, i| {
        const name = safeText(&name_bufs[i], column.name);
        const value: []const u8 = if (kind == .header) name else blk: {
            for (current) |c| {
                if (std.mem.eql(u8, c.name, column.name)) break :blk usage.codex.formatShare(&share_bufs[i], c.percent);
            }
            break :blk "-";
        };
        cells[i + 1] = .{ .text = value, .width = @max(display_width.visibleWidth(name), 5) + 3 };
    }
    return composeCells(alloc, cells[0 .. columns.len + 1], kind, "", limit);
}

const Column = struct {
    header: []const u8,
    width: usize,
    left: bool = false,
    rank: u8,
};

const record_columns = [_]Column{
    .{ .header = "record", .width = 12, .left = true, .rank = 0 },
    .{ .header = "peak day", .width = 11, .rank = 1 },
    .{ .header = "longest chat", .width = 15, .rank = 3 },
    .{ .header = "streak", .width = 9, .rank = 2 },
    .{ .header = "best streak", .width = 14, .rank = 5 },
    .{ .header = "chats", .width = 10, .rank = 4 },
};

const habits_columns = [_]Column{
    .{ .header = "habits", .width = 12, .left = true, .rank = 0 },
    .{ .header = "fast mode", .width = 12, .rank = 2 },
    .{ .header = "reasoning", .width = 12, .rank = 1 },
};

const max_columns = 8;

fn fitColumns(columns: []const Column, limit: usize, keep: []bool) void {
    @memset(keep, false);
    var used: usize = 0;
    var rank: u8 = 0;
    while (rank < max_columns) : (rank += 1) {
        for (columns, 0..) |c, i| {
            if (c.rank == rank and used + c.width <= limit) {
                keep[i] = true;
                used += c.width;
            }
        }
    }
}

fn composeColumns(alloc: Allocator, columns: []const Column, values: ?[]const []const u8, limit: usize) !std.ArrayList(u8) {
    var keep: [max_columns]bool = undefined;
    fitColumns(columns, limit, keep[0..columns.len]);
    var cells: [max_columns]Cell = undefined;
    var n: usize = 0;
    for (columns, 0..) |c, i| {
        if (!keep[i]) continue;
        cells[n] = .{ .text = if (values) |v| v[i] else c.header, .width = c.width, .left = c.left };
        n += 1;
    }
    return composeCells(alloc, cells[0..n], if (values == null) .header else .data, "", limit);
}

fn composeCodexRecordRow(alloc: Allocator, p: Projection, limit: usize) !std.ArrayList(u8) {
    const profile = codexProfile(p).?;
    var peak: [16]u8 = undefined;
    var longest: [24]u8 = undefined;
    var streak: [24]u8 = undefined;
    var best: [24]u8 = undefined;
    var chats: [32]u8 = undefined;
    const values = [_][]const u8{
        "",
        if (profile.peak_day_tokens) |v| tenths(&peak, v) else "-",
        turnLength(&longest, profile.longest_turn_seconds),
        dayCount(&streak, profile.streak_days),
        dayCount(&best, profile.best_streak_days),
        if (profile.chats) |v| grouped(&chats, v) else "-",
    };
    return composeColumns(alloc, &record_columns, &values, limit);
}

fn composeCodexHabitsRow(alloc: Allocator, p: Projection, limit: usize) !std.ArrayList(u8) {
    const profile = codexProfile(p).?;
    var fast: [16]u8 = undefined;
    var reasoning: [32]u8 = undefined;
    var effort_buf: [8]u8 = undefined;
    const effort: ?[]const u8 = if (profile.reasoning) |r| safeText(&effort_buf, r[0..@min(r.len, 7)]) else null;
    const values = [_][]const u8{
        "",
        wholePercent(&fast, profile.fast_mode_percent),
        if (effort) |e| (if (profile.reasoning_percent) |pct|
            std.mem.print(&reasoning, "{s} {d:.0}%", .{ e, pct }) catch e
        else
            e) else "-",
    };
    return composeColumns(alloc, &habits_columns, &values, limit);
}

fn tenths(buf: *[16]u8, value: u64) []const u8 {
    const units = [_]struct { div: u64, suffix: []const u8 }{
        .{ .div = 1_000_000_000_000, .suffix = "T" },
        .{ .div = 1_000_000_000, .suffix = "B" },
        .{ .div = 1_000_000, .suffix = "M" },
        .{ .div = 1_000, .suffix = "K" },
    };
    for (units) |u| {
        if (value >= u.div) {
            const scaled = @as(f64, @floatFromInt(value)) / @as(f64, @floatFromInt(u.div));
            return std.mem.print(buf, "{d:.1}{s}", .{ scaled, u.suffix }) catch "";
        }
    }
    return std.mem.print(buf, "{d}", .{value}) catch "";
}

fn turnLength(buf: []u8, seconds: ?u64) []const u8 {
    const s = seconds orelse return "-";
    const minutes = s / 60;
    if (minutes < 60) return std.mem.print(buf, "{d}m", .{minutes}) catch "-";
    return std.mem.print(buf, "{d}h {d}m", .{ minutes / 60, minutes % 60 }) catch "-";
}

fn dayCount(buf: []u8, days: ?u64) []const u8 {
    const d = days orelse return "-";
    return std.mem.print(buf, "{d}d", .{d}) catch "-";
}

fn wholePercent(buf: []u8, value: ?f64) []const u8 {
    const v = value orelse return "-";
    return std.mem.print(buf, "{d:.0}%", .{v}) catch "-";
}

fn windowLength(buf: []u8, seconds: i64) []const u8 {
    const day = 24 * 60 * 60;
    if (seconds >= day and @mod(seconds, day) == 0) return std.mem.print(buf, "{d}d", .{@divFloor(seconds, day)}) catch "-";
    if (seconds >= 3600 and @mod(seconds, 3600) == 0) return std.mem.print(buf, "{d}h", .{@divFloor(seconds, 3600)}) catch "-";
    return std.mem.print(buf, "{d}m", .{@divFloor(seconds + 59, 60)}) catch "-";
}

fn resetsIn(buf: []u8, ms: i64) []const u8 {
    const minutes = @divFloor(ms + std.time.ms_per_min - 1, std.time.ms_per_min);
    if (minutes <= 0) return "now";
    const m: u64 = @intCast(minutes);
    if (m < 60) return std.mem.print(buf, "in {d}m", .{m}) catch "-";
    if (m < 24 * 60) return std.mem.print(buf, "in {d}h {d}m", .{ m / 60, m % 60 }) catch "-";
    return std.mem.print(buf, "in {d}d {d}h", .{ m / (24 * 60), (m % (24 * 60)) / 60 }) catch "-";
}

fn shareOf(part: f64, whole: f64) ?f64 {
    if (whole <= 0) return null;
    return part / whole * 100;
}

fn percent(buf: []u8, value: ?f64) []const u8 {
    return optionalPercent(buf, value);
}

fn optionalPercent(buf: []u8, value: ?f64) []const u8 {
    const v = value orelse return "-";
    return std.mem.print(buf, "{d:.1}%", .{v}) catch "-";
}

fn duration(buf: []u8, ms: ?f64) []const u8 {
    const v = ms orelse return "-";
    if (v < 1000) return std.mem.print(buf, "{d:.0}ms", .{v}) catch "-";
    return std.mem.print(buf, "{d:.1}s", .{v / 1000}) catch "-";
}

fn money(buf: *[32]u8, value: f64) []const u8 {
    if (value < 1) return std.mem.print(buf, "${d:.4}", .{value}) catch "";
    const cents: u64 = @intFromFloat(@round(value * 100));
    var whole: [24]u8 = undefined;
    const dollars = grouped(&whole, cents / 100);
    return std.mem.print(buf, "${s}.{d:0>2}", .{ dollars, cents % 100 }) catch "";
}

fn grouped(buf: []u8, value: u64) []const u8 {
    var digits: [24]u8 = undefined;
    const raw = std.mem.print(&digits, "{d}", .{value}) catch return "";
    var len: usize = 0;
    for (raw, 0..) |c, i| {
        if (i > 0 and (raw.len - i) % 3 == 0) {
            buf[len] = ',';
            len += 1;
        }
        buf[len] = c;
        len += 1;
    }
    return buf[0..len];
}

fn compact(buf: *[16]u8, value: u64) []const u8 {
    const units = [_]struct { div: u64, suffix: []const u8 }{
        .{ .div = 1_000_000_000_000, .suffix = "T" },
        .{ .div = 1_000_000_000, .suffix = "B" },
        .{ .div = 1_000_000, .suffix = "M" },
        .{ .div = 1_000, .suffix = "K" },
    };
    for (units) |u| {
        if (value >= u.div) {
            const scaled = @as(f64, @floatFromInt(value)) / @as(f64, @floatFromInt(u.div));
            return if (scaled < 10)
                std.mem.print(buf, "{d:.1}{s}", .{ scaled, u.suffix }) catch ""
            else
                std.mem.print(buf, "{d:.0}{s}", .{ scaled, u.suffix }) catch "";
        }
    }
    return std.mem.print(buf, "{d}", .{value}) catch "";
}

const testing = std.testing;

const Screen = struct {
    lines: [max_lines][]u8 = undefined,
    count: usize = 0,

    fn deinit(self: *Screen) void {
        for (self.lines[0..self.count]) |line| testing.allocator.free(line);
    }

    fn row(self: *const Screen, index: usize) []const u8 {
        return self.lines[index];
    }

    fn find(self: *const Screen, needle: []const u8) ?usize {
        for (self.lines[0..self.count], 0..) |line, i| {
            if (std.mem.find(u8, line, needle) != null) return i;
        }
        return null;
    }

    fn widest(self: *const Screen) usize {
        return self.widestFrom(0);
    }

    fn widestFrom(self: *const Screen, first: usize) usize {
        var w: usize = 0;
        for (self.lines[first..self.count]) |line| w = @max(w, display_width.visibleWidth(line));
        return w;
    }
};
