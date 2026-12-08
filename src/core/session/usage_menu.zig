const std = @import("std");
const usage = @import("../../usage/usage.zig");
const fuzzy_match = @import("../shared/fuzzy_match.zig");
const list_window = @import("../shared/list_window.zig");

const NameMatches = struct {
    source: union(enum) {
        models: []const usage.report.ModelRow,
        shares: []const usage.codex.Share,
        products: []const usage.grok.Product,
    },
    query: []const u8,

    pub fn matchAt(self: NameMatches, position: usize) ?fuzzy_match.Match {
        const text = switch (self.source) {
            .models => |items| items[position].model,
            .shares => |items| items[position].name,
            .products => |items| items[position].name,
        };
        return fuzzy_match.match(self.query, &.{.{ .text = text }});
    }
};

pub const NameFilter = fuzzy_match.Filter(NameMatches);

pub fn modelFilter(models: []const usage.report.ModelRow, query: []const u8) NameFilter {
    return .init(.{ .source = .{ .models = models }, .query = query }, models.len);
}

fn codexModelFilter(shares: []const usage.codex.Share, query: []const u8) NameFilter {
    return .init(.{ .source = .{ .shares = shares }, .query = query }, shares.len);
}

pub fn grokProductFilter(products: []const usage.grok.Product, query: []const u8) NameFilter {
    return .init(.{ .source = .{ .products = products }, .query = query }, products.len);
}

pub fn filterCount(filter: NameFilter) usize {
    return filter.count();
}

pub fn filterAtWithCount(filter: NameFilter, display_index: usize) struct { count: usize, raw_index: ?usize } {
    var count: usize = 0;
    var raw_index: ?usize = null;
    for (0..filter.len) |position| {
        if (!filter.keeps(position)) continue;
        if (count == display_index) raw_index = position;
        count += 1;
    }
    return .{ .count = count, .raw_index = raw_index };
}

pub fn filterAt(filter: NameFilter, display_index: usize) ?usize {
    return filter.at(display_index);
}

pub fn filterKeeps(filter: NameFilter, raw_index: usize) bool {
    return filter.keeps(raw_index);
}

pub fn codexModelCount(
    snapshot: *const usage.Snapshot,
    period: usage.Period,
    query: []const u8,
) usize {
    var raw_buf: [usage.codex.max_shares]usage.codex.Share = undefined;
    const raw = snapshot.codexModelShares(period, &raw_buf);
    return filterCount(codexModelFilter(raw, query));
}

pub fn filteredCodexShares(
    snapshot: *const usage.Snapshot,
    period: usage.Period,
    query: []const u8,
    buf: *[usage.codex.max_shares]usage.codex.Share,
) []usage.codex.Share {
    var raw_buf: [usage.codex.max_shares]usage.codex.Share = undefined;
    const raw = snapshot.codexModelShares(period, &raw_buf);
    const filter = codexModelFilter(raw, query);
    var count: usize = 0;
    for (0..raw.len) |i| {
        if (!filterKeeps(filter, i)) continue;
        buf[count] = raw[i];
        count += 1;
    }
    return buf[0..count];
}

pub const State = struct {
    active: bool = false,
    period: usage.Period = .month,
    selected_model: usize = 0,
    model_window_start: usize = 0,
    detail: bool = false,
    snapshot: ?usage.Snapshot = null,
    generation: u64 = 0,

    pub fn open(self: *State, snapshot: usage.Snapshot, generation: u64) void {
        if (self.snapshot) |*old| old.deinit();
        self.* = .{
            .active = true,
            .period = self.period,
            .snapshot = snapshot,
            .generation = generation,
        };
    }

    pub fn replace(self: *State, snapshot: usage.Snapshot, generation: u64, query: []const u8) void {
        const old_selected = self.selectedModelName(query);
        const models = snapshot.of(self.period).models;
        const filter = modelFilter(models, query);
        const count = filterCount(filter);
        const found = findFilteredModel(models, filter, old_selected);
        const selected = found orelse @min(self.selected_model, count -| 1);
        const keeps_scroll = snapshot.scope == .codex;
        if (self.snapshot) |*old| old.deinit();
        self.snapshot = snapshot;
        self.generation = generation;
        self.selected_model = selected;
        if (!keeps_scroll) self.model_window_start = @min(self.model_window_start, selected);
        if (found == null) self.detail = false;
    }

    pub fn close(self: *State) void {
        if (self.snapshot) |*old| old.deinit();
        self.* = .{ .period = self.period };
    }

    pub fn setPeriod(self: *State, period: usage.Period) bool {
        if (!self.active or self.detail or period == self.period) return false;
        self.period = period;
        self.selected_model = 0;
        self.model_window_start = 0;
        return true;
    }

    pub fn resetForQuery(self: *State) void {
        if (!self.active) return;
        self.detail = false;
        self.selected_model = 0;
        self.model_window_start = 0;
    }

    pub fn preserveSelectionAfterQueryClear(self: *State, prev_name: ?[]const u8) void {
        if (!self.active) return;
        const models = self.listedModels();
        const selected = findModel(models, prev_name) orelse 0;
        self.selected_model = selected;
        self.model_window_start = @min(self.model_window_start, selected);
    }

    pub fn moveModel(self: *State, delta: i32, visible_model_rows: usize, query: []const u8) bool {
        if (!self.active or delta == 0) return false;
        if (self.snapshot) |*s| if (s.scope == .codex) return self.scrollCodex(s, delta, visible_model_rows, query);
        const count = self.filteredModelCount(query);
        if (count == 0) return false;
        const clamped = @min(self.selected_model, count - 1);
        self.keepSelectionVisible(count, visible_model_rows);
        const next = if (delta > 0)
            @min(clamped +| 1, count - 1)
        else
            clamped -| 1;
        if (next == self.selected_model) return false;
        self.selected_model = next;
        self.keepSelectionVisible(count, visible_model_rows);
        return true;
    }

    pub fn openDetail(self: *State, query: []const u8) bool {
        if (!self.active or self.detail) return false;
        const count = self.filteredModelCount(query);
        if (count == 0) return false;
        self.selected_model = @min(self.selected_model, count - 1);
        self.detail = true;
        return true;
    }

    pub fn closeDetail(self: *State) bool {
        if (!self.detail) return false;
        self.detail = false;
        return true;
    }

    fn listedModels(self: *const State) []const usage.report.ModelRow {
        return if (self.snapshot) |*s| s.of(self.period).models else &.{};
    }

    fn filteredModelCount(self: *const State, query: []const u8) usize {
        return filterCount(modelFilter(self.listedModels(), query));
    }

    pub fn selectedModelName(self: *const State, query: []const u8) ?[]const u8 {
        const models = self.listedModels();
        if (models.len == 0) return null;
        const filter = modelFilter(models, query);
        const info = filterAtWithCount(filter, self.selected_model);
        if (info.count == 0) return null;
        const raw_index = info.raw_index orelse filter.at(info.count - 1) orelse return null;
        return models[raw_index].model;
    }

    fn scrollCodex(self: *State, snapshot: *const usage.Snapshot, delta: i32, visible_model_rows: usize, query: []const u8) bool {
        var buf: [usage.codex.max_shares]usage.codex.Share = undefined;
        const total = filteredCodexShares(snapshot, self.period, query, &buf).len;
        const last_start = total -| @max(visible_model_rows, 1);
        const start = @min(self.model_window_start, last_start);
        const next = if (delta > 0) @min(start +| 1, last_start) else start -| 1;
        if (next == self.model_window_start) return false;
        self.model_window_start = next;
        return true;
    }

    fn keepSelectionVisible(self: *State, count: usize, visible_model_rows: usize) void {
        const visible: u16 = @intCast(@min(@max(visible_model_rows, 1), std.math.maxInt(u16)));
        self.model_window_start = list_window.updateEdgeStart(self.model_window_start, count, self.selected_model, visible);
    }
};

fn findModel(models: []const usage.report.ModelRow, target: ?[]const u8) ?usize {
    const name = target orelse return null;
    for (models, 0..) |model, index| {
        if (std.mem.eql(u8, model.model, name)) return index;
    }
    return null;
}

fn findFilteredModel(
    models: []const usage.report.ModelRow,
    filter: NameFilter,
    target: ?[]const u8,
) ?usize {
    const name = target orelse return null;
    var display_index: usize = 0;
    for (models, 0..) |model, raw_index| {
        if (!filterKeeps(filter, raw_index)) continue;
        if (std.mem.eql(u8, model.model, name)) return display_index;
        display_index += 1;
    }
    return null;
}
