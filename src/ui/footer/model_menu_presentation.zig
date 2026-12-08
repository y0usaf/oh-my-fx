const std = @import("std");
const list_window = @import("../../core/shared/list_window.zig");
const model_cache_runtime = @import("../../core/app/model_cache_runtime.zig");
const model_capabilities = @import("../../core/config/model_capabilities.zig");
const token_pass = @import("../../core/gateway/token_pass.zig");
const ui_render = @import("../render.zig");
const render_input = @import("render_input.zig");
const menu_frame = @import("menu_frame.zig");
const row_text = @import("row_text.zig");

const Allocator = std.mem.Allocator;
const ModelMenuProjection = render_input.ModelMenuProjection;

const header_rows: u16 = 1;
const roomy_top_gap_rows: u16 = 1;
const item_rows: u16 = 1;
const status_gap_rows: u16 = 1;
pub const max_visible_items: u16 = 20;
pub const max_inline_rows: u16 = header_rows + roomy_top_gap_rows + max_visible_items + status_gap_rows + 1;

const group_heading_rows: u16 = 3;

const ModelMenuLayout = struct {
    match_count: usize = 0,
    selected: usize = 0,
    visible_items: u16 = 0,
    body_rows: u16 = 0,
    token_pass_rows: ?usize = null,
    first_item_row: u16 = header_rows,
    item_stride: u16 = item_rows,
    show_header: bool = true,
    state_row: ?u16 = null,
    status_row: ?u16 = null,
    row_count: u16 = 0,

    fn build(projection: ModelMenuProjection, row_budget: u16) ModelMenuLayout {
        if (row_budget == 0) return .{};

        const match_count = projection.filteredItemCount();
        const selected = if (match_count > 0) projection.selected_index % match_count else 0;
        if (projection.load_state != .ready or match_count == 0) {
            const state_row: u16 = if (row_budget == 1)
                0
            else if (row_budget == 2)
                1
            else
                header_rows + roomy_top_gap_rows;
            var row_count = state_row + 1;
            const show_status = projection.load_state == .ready and
                loadedCatalogStatusText(projection.catalog_state) != null and
                row_budget >= row_count + status_gap_rows + 1;
            const status_row = if (show_status) row_count + status_gap_rows else null;
            if (status_row) |row| row_count = row + 1;
            return .{
                .match_count = match_count,
                .selected = selected,
                .show_header = row_budget > 1,
                .state_row = state_row,
                .status_row = status_row,
                .row_count = row_count,
            };
        }
        if (row_budget == 1) {
            return .{
                .match_count = match_count,
                .selected = selected,
                .visible_items = 1,
                .body_rows = 1,
                .first_item_row = 0,
                .show_header = false,
                .row_count = 1,
            };
        }
        if (row_budget == 2) {
            return .{
                .match_count = match_count,
                .selected = selected,
                .visible_items = 1,
                .body_rows = 1,
                .first_item_row = 1,
                .row_count = 2,
            };
        }
        const first_item_row = header_rows + roomy_top_gap_rows;
        const item_budget = @max(row_budget - first_item_row, 1);
        var token_pass_rows = tokenPassLeadCount(projection, match_count);
        var body_rows: u16 = @intCast(@min(match_count, item_budget, max_visible_items));
        var visible_items = body_rows;
        if (token_pass_rows != null) {
            const grouped_rows: u16 = @intCast(@min(match_count + group_heading_rows, item_budget, max_visible_items));
            if (grouped_rows >= group_heading_rows + 2) {
                body_rows = grouped_rows;
                visible_items = grouped_rows - group_heading_rows;
            } else {
                token_pass_rows = null;
            }
        }
        const show_status = loadedCatalogStatusText(projection.catalog_state) != null and item_budget - body_rows >= status_gap_rows + 1;
        const status_row = if (show_status) first_item_row + body_rows + status_gap_rows else null;
        return .{
            .match_count = match_count,
            .selected = selected,
            .visible_items = visible_items,
            .body_rows = body_rows,
            .token_pass_rows = token_pass_rows,
            .first_item_row = first_item_row,
            .item_stride = item_rows,
            .status_row = status_row,
            .row_count = first_item_row + body_rows + @intFromBool(show_status) * (status_gap_rows + 1),
        };
    }
};

fn tokenPassLeadCount(projection: ModelMenuProjection, match_count: usize) ?usize {
    if (!projection.token_pass or projection.query.len > 0) return null;
    var count: usize = 0;
    while (count < match_count) : (count += 1) {
        const item = projection.itemAt(count) orelse break;
        if (!item.token_pass) break;
    }
    if (count == 0 or count == match_count) return null;
    return count;
}

const GroupedLine = union(enum) {
    token_pass_heading,
    gap,
    others_heading,
    item: usize,
};

fn groupedLine(line: usize, token_pass_rows: usize) GroupedLine {
    if (line == 0) return .token_pass_heading;
    if (line <= token_pass_rows) return .{ .item = line - 1 };
    if (line == token_pass_rows + 1) return .gap;
    if (line == token_pass_rows + 2) return .others_heading;
    return .{ .item = line - group_heading_rows };
}

fn groupedFirstLine(window_start: usize, token_pass_rows: usize, match_count: usize, body_rows: u16) usize {
    const line = if (window_start == 0)
        0
    else if (window_start < token_pass_rows)
        window_start + 1
    else if (window_start == token_pass_rows)
        token_pass_rows + 2
    else
        window_start + group_heading_rows;
    return @min(line, (match_count + group_heading_rows) -| body_rows);
}

pub fn menuRowCount(projection: ModelMenuProjection, _: u16, max_rows: u16) u16 {
    var whole = projection;
    whole.query = "";
    whole.provider_index = @backingInt(model_cache_runtime.ModelProviderFilter.all);
    return ModelMenuLayout.build(whole, max_rows).row_count;
}

pub fn visibleNavigationItemsForBudget(projection: ModelMenuProjection, row_budget: u16) u16 {
    return ModelMenuLayout.build(projection, menuRowCount(projection, 0, row_budget)).visible_items;
}

pub inline fn composeModelMenuRow(
    alloc: Allocator,
    projection: ModelMenuProjection,
    row_index: u16,
    width: u16,
    row_count: u16,
) !std.ArrayList(u8) {
    const row: std.ArrayList(u8) = .empty;
    if (width == 0 or row_index >= row_count) return row;

    const layout = ModelMenuLayout.build(projection, row_count);
    if (layout.show_header and row_index == 0) return composeHeaderRow(alloc, projection, width);
    if (projection.load_state != .ready or layout.match_count == 0) {
        if (layout.state_row == row_index) return composeStateRow(alloc, projection, width);
        if (layout.status_row == row_index) {
            const text = loadedCatalogStatusText(projection.catalog_state) orelse return row;
            return menu_frame.composeMessageRow(alloc, text, width);
        }
        return row;
    }
    if (layout.status_row) |status_row| {
        if (row_index == status_row) {
            const text = loadedCatalogStatusText(projection.catalog_state) orelse return row;
            return menu_frame.composeMessageRow(alloc, text, width);
        }
    }
    if (row_index < layout.first_item_row) return row;

    const body_offset = row_index - layout.first_item_row;
    if (body_offset >= layout.body_rows) return row;
    const window_start = list_window.updateEdgeStart(
        projection.window_start,
        layout.match_count,
        layout.selected,
        layout.visible_items,
    );
    const item_row: u16, const display_index: usize = if (layout.token_pass_rows) |token_pass_rows| blk: {
        const line = groupedFirstLine(window_start, token_pass_rows, layout.match_count, layout.body_rows) + body_offset;
        switch (groupedLine(line, token_pass_rows)) {
            .token_pass_heading => return composeGroupHeading(alloc, "Token Pass", width),
            .gap => return row,
            .others_heading => return composeGroupHeading(alloc, "All Models", width),
            .item => |index| break :blk .{ 0, index },
        }
    } else .{ body_offset % layout.item_stride, window_start + body_offset / layout.item_stride };
    const item = projection.itemAt(display_index) orelse return row;

    if (item_row == 0) {
        return composeTitleRow(
            alloc,
            item.*,
            projection.itemLabel(item.*),
            display_index == layout.selected,
            FactColumns.build(projection, width, if (layout.token_pass_rows != null) .shown else .hidden),
            width,
        );
    }
    return row;
}

fn composeHeaderRow(alloc: Allocator, projection: ModelMenuProjection, width: u16) !std.ArrayList(u8) {
    const tabs = ProviderTabs.build(projection.items);
    const active_index = tabs.indices[tabs.activePosition(projection.provider_index)];
    return menu_frame.composeTitleRow(alloc, "models", providerTabLabel(active_index), width);
}

pub fn hasOtherProvider(projection: ModelMenuProjection) bool {
    return projection.load_state == .ready and ProviderTabs.build(projection.items).len > 1;
}

const ProviderTabs = struct {
    indices: [model_cache_runtime.model_provider_filter_count]usize = undefined,
    len: usize = 0,

    fn build(items: []const model_cache_runtime.ModelMenuItem) ProviderTabs {
        var tabs: ProviderTabs = .{};
        for (0..model_cache_runtime.model_provider_filter_count) |index| {
            const filter: model_cache_runtime.ModelProviderFilter = @fromBackingInt(@intCast(index));
            if (!model_cache_runtime.modelProviderFilterAvailable(items, filter)) continue;
            tabs.indices[tabs.len] = index;
            tabs.len += 1;
        }
        return tabs;
    }

    fn activePosition(self: ProviderTabs, active_index: usize) usize {
        for (self.indices[0..self.len], 0..) |index, position| {
            if (index == active_index) return position;
        }
        return 0;
    }
};

fn providerTabLabel(index: usize) []const u8 {
    const filter: model_cache_runtime.ModelProviderFilter = @fromBackingInt(@intCast(index));
    return switch (filter) {
        .all => "All",
        .anthropic => "Anthropic",
        .openai => "OpenAI",
        .xai => "xAI",
        .zai => "Z.AI",
        .others => "Others",
    };
}

const fact_gap: usize = 3;
const min_id_width: usize = 20;

const FactColumns = struct {
    start: usize = 0,
    token_pass: bool = false,
    token_pass_team: bool = false,
    context_digits: usize = 0,
    output_digits: usize = 0,
    speed: usize = 0,

    const context_label = " context";
    const output_label = " output";

    const Headings = enum { shown, hidden };

    fn build(projection: ModelMenuProjection, row_width: u16, headings: Headings) ?FactColumns {
        const indent: usize = if (row_width <= 2) 0 else 2;
        const filter = projection.providerFilter();
        var columns: FactColumns = .{ .token_pass_team = projection.token_pass };
        var longest_id: usize = 8;
        var tab_has_token_pass = false;
        for (projection.items) |item| {
            if (!model_cache_runtime.modelProviderFilterKeeps(item, filter)) continue;
            longest_id = @max(longest_id, row_text.terminalSafeSingleLineWidth(projection.itemLabel(item)));
            if (projection.token_pass and item.token_pass) tab_has_token_pass = true;
            var buf: [32]u8 = undefined;
            if (item.capabilities.context_window) |tokens| {
                const text: []const u8 = formatTokenCount(&buf, tokens) catch "";
                columns.context_digits = @max(columns.context_digits, text.len);
            }
            if (item.capabilities.max_output_tokens) |tokens| {
                const text: []const u8 = formatTokenCount(&buf, tokens) catch "";
                columns.output_digits = @max(columns.output_digits, text.len);
            }
            columns.speed = @max(columns.speed, speedFacts(&buf, itemSpeed(item, projection.token_pass)).len);
        }
        columns.token_pass = tab_has_token_pass and headings == .hidden;

        const id_floor = @min(longest_id, min_id_width);
        while (columns.width() > 0 and indent + id_floor + fact_gap + columns.width() > row_width) columns.dropLast();
        if (columns.width() == 0) return null;
        columns.start = @min(indent + longest_id + fact_gap, @as(usize, row_width) - columns.width());
        return columns;
    }

    fn width(self: FactColumns) usize {
        var total: usize = 0;
        var count: usize = 0;
        if (self.token_pass) {
            total += token_pass_fact.len;
            count += 1;
        }
        if (self.context_digits > 0) {
            total += self.context_digits + context_label.len;
            count += 1;
        }
        if (self.output_digits > 0) {
            total += self.output_digits + output_label.len;
            count += 1;
        }
        if (self.speed > 0) {
            total += self.speed;
            count += 1;
        }
        return total + fact_gap * (count -| 1);
    }

    fn dropLast(self: *FactColumns) void {
        if (self.speed > 0) {
            self.speed = 0;
        } else if (self.output_digits > 0) {
            self.output_digits = 0;
        } else if (self.context_digits > 0) {
            self.context_digits = 0;
        } else {
            self.token_pass = false;
        }
    }

    fn appendCells(self: FactColumns, alloc: Allocator, out: *std.ArrayList(u8), item: model_cache_runtime.ModelMenuItem) !void {
        var cells: CellWriter = .{ .alloc = alloc, .out = out };
        if (self.token_pass) {
            try cells.cell(if (item.token_pass) token_pass_fact else "", token_pass_fact.len);
        }
        var buf: [32]u8 = undefined;
        if (self.context_digits > 0) {
            try cells.cell(try tokenCell(&buf, item.capabilities.context_window, self.context_digits, context_label), self.context_digits + context_label.len);
        }
        if (self.output_digits > 0) {
            try cells.cell(try tokenCell(&buf, item.capabilities.max_output_tokens, self.output_digits, output_label), self.output_digits + output_label.len);
        }
        if (self.speed > 0) try cells.cell(speedFacts(&buf, itemSpeed(item, self.token_pass_team)), self.speed);
    }
};

const CellWriter = struct {
    alloc: Allocator,
    out: *std.ArrayList(u8),
    pending: usize = 0,
    started: bool = false,

    fn cell(self: *CellWriter, text: []const u8, cell_width: usize) !void {
        if (self.started) self.pending += fact_gap;
        self.started = true;
        if (text.len > 0) {
            try self.out.appendNTimes(self.alloc, ' ', self.pending);
            try self.out.appendSlice(self.alloc, text);
            self.pending = 0;
        }
        self.pending += cell_width -| text.len;
    }
};

fn tokenCell(buf: *[32]u8, tokens: ?u32, digits: usize, label: []const u8) ![]const u8 {
    const count = tokens orelse return "";
    var count_buf: [16]u8 = undefined;
    const text = try formatTokenCount(&count_buf, count);
    const pad = digits -| text.len;
    @memset(buf[0..pad], ' ');
    @memcpy(buf[pad..][0..text.len], text);
    @memcpy(buf[pad + text.len ..][0..label.len], label);
    return buf[0 .. pad + text.len + label.len];
}

fn itemSpeed(item: model_cache_runtime.ModelMenuItem, token_pass_team: bool) model_capabilities.Capabilities {
    var capabilities = item.capabilities;
    capabilities.supports_fast_mode = token_pass.offersFastMode(token_pass_team and item.token_pass, capabilities.supports_fast_mode);
    return capabilities;
}

fn speedFacts(buf: *[32]u8, capabilities: model_capabilities.Capabilities) []const u8 {
    var writer: std.Io.Writer = .fixed(buf);
    const facts = [_]struct { on: bool, text: []const u8 }{
        .{ .on = capabilities.intrinsic_fast, .text = fast_fact },
        .{ .on = capabilities.supports_fast_mode, .text = fast_mode_fact },
        .{ .on = capabilities.supports_ultrafast_mode, .text = ultrafast_mode_fact },
    };
    var any = false;
    for (facts) |fact| {
        if (!fact.on) continue;
        if (any) writer.writeAll(", ") catch break;
        writer.writeAll(fact.text) catch break;
        any = true;
    }
    return writer.buffered();
}

fn formatTokenCount(buf: []u8, tokens: u32) ![]const u8 {
    if (tokens < 1000) return std.mem.print(buf, "{d}", .{tokens});
    const unit: u64 = if (tokens % 1024 == 0 and tokens % 1000 != 0) 1024 else 1000;
    const thousands = (@as(u64, tokens) + unit / 2) / unit;
    if (thousands < 1000) return std.mem.print(buf, "{d}K", .{thousands});
    const hundredths = (@as(u64, tokens) * 100 + unit * unit / 2) / (unit * unit);
    const whole = hundredths / 100;
    const fraction = hundredths % 100;
    if (fraction == 0) return std.mem.print(buf, "{d}M", .{whole});
    if (fraction % 10 == 0) return std.mem.print(buf, "{d}.{d}M", .{ whole, fraction / 10 });
    return std.mem.print(buf, "{d}.{d:0>2}M", .{ whole, fraction });
}

fn composeTitleRow(
    alloc: Allocator,
    item: model_cache_runtime.ModelMenuItem,
    label: []const u8,
    selected: bool,
    columns: ?FactColumns,
    width: u16,
) !std.ArrayList(u8) {
    var row: std.ArrayList(u8) = .empty;
    errdefer row.deinit(alloc);
    const indent_width: usize = if (width <= 2) 0 else 2;
    if (indent_width > 0) try row.appendSlice(alloc, "  ");
    try row.appendSlice(alloc, if (selected) ui_render.selected_completion_style else ui_render.dim_style);

    var cells: std.ArrayList(u8) = .empty;
    defer cells.deinit(alloc);
    if (columns) |c| try c.appendCells(alloc, &cells, item);

    const id_budget = if (columns) |c| c.start - indent_width - fact_gap else @as(usize, width) -| indent_width;
    try row_text.appendTerminalSafeSingleLineMiddleEllipsized(alloc, &row, label, id_budget);

    if (cells.items.len > 0) {
        try row_text.appendSpacesToColumn(alloc, &row, columns.?.start);
        try row.appendSlice(alloc, if (selected) ui_render.selected_completion_style else ui_render.dim_style);
        try row.appendSlice(alloc, cells.items);
    }
    try row.appendSlice(alloc, ui_render.reset_style);
    return row;
}

const fast_fact = "Fast";
const fast_mode_fact = "Fast mode";
const ultrafast_mode_fact = "Ultrafast mode";
const token_pass_fact = "Token Pass";

fn composeStateRow(alloc: Allocator, projection: ModelMenuProjection, width: u16) !std.ArrayList(u8) {
    const text = switch (projection.load_state) {
        .loading => "loading models…",
        .failed => retryableFailureText(projection.catalog_state.failure) orelse "unable to load models.",
        .ready => if (projection.query.len > 0) "no matching models." else "no models.",
    };
    return menu_frame.composeMessageRow(alloc, text, width);
}

fn loadedCatalogStatusText(state: model_cache_runtime.ModelMenuCatalogState) ?[]const u8 {
    if (retryableFailureText(state.failure)) |text| return text;
    if (state.from_profile_settings) return "Models from settings and, with fetch_models, the server; explicit model IDs need no catalog.";
    if (state.private_models_hidden) {
        const reason = state.public_only_reason orelse return "Using the public model catalog.";
        return switch (reason) {
            .no_credential => "Using the public model catalog; sign in or use an API key for team-private models.",
            .fx_login_team_required => "Choose a Vercel team to load its private models.",
            .fx_login_refresh_required => "Vercel sign-in must refresh before team-private models can load.",
            .credential_refresh_required => "The selected sign-in must refresh before authenticated models can load.",
            .credential_refresh_failed => "Vercel sign-in refresh failed; using the public model catalog.",
            .authenticated_credential_rejected => "Your Gateway credential was rejected; using the public model catalog.",
            .chatgpt_subscription => "Codex models require an authenticated Codex catalog.",
            .grok_subscription => "Grok models require an authenticated Grok catalog.",
        };
    }
    if (state.access_level == .authenticated) {
        const source = state.source orelse return "Using an authenticated AI Gateway catalog.";
        return switch (source) {
            .fx_login => "Gateway catalog: authenticated with fx login.",
            .ai_gateway_api_key => "Note: Gateway catalog is authenticated with an API key",
            .vercel_oidc_token => "Gateway catalog: authenticated with the Vercel session.",
            .stored_key => "Gateway catalog: authenticated with the stored API key.",
            .chatgpt_subscription => "Codex catalog: authenticated with a subscription.",
            .grok_subscription => "Grok catalog: authenticated with a subscription.",
            .gemini_api_key => "Google catalog: authenticated with Gemini API key.",
            .google_subscription => "Using your Google AI Ultra plan",
            .host_managed => "Provider catalog: authentication is managed by the host.",
            .configured => "Provider catalog: models from profile settings.",
        };
    }
    return null;
}

fn retryableFailureText(failure: ?model_cache_runtime.ModelMenuCatalogState.Failure) ?[]const u8 {
    const value = failure orelse return null;
    if (!value.retryable) return null;
    return switch (value.category) {
        .rate_limited => "AI Gateway rate limited model discovery; fx retries automatically.",
        .transport, .gateway_unavailable => "Could not reach AI Gateway; fx retries automatically.",
        else => "Could not refresh model catalog; fx retries automatically.",
    };
}

fn composeGroupHeading(alloc: Allocator, name: []const u8, width: u16) !std.ArrayList(u8) {
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(alloc);
    if (width > 2) try text.appendSlice(alloc, "  ");
    try text.appendSlice(alloc, ui_render.selected_completion_style);
    try text.appendSlice(alloc, name);
    try text.appendSlice(alloc, ui_render.reset_style);
    return cloneClippedRow(alloc, text.items, width);
}

fn cloneClippedRow(alloc: Allocator, text: []const u8, width: u16) !std.ArrayList(u8) {
    var row: std.ArrayList(u8) = .empty;
    errdefer row.deinit(alloc);
    try row_text.appendClipped(alloc, &row, text, width);
    try row.appendSlice(alloc, ui_render.reset_style);
    return row;
}
