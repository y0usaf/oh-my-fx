const std = @import("std");
const collections = @import("../core/shared/collections.zig");
const report = @import("report.zig");
const cache = @import("cache.zig");
const sort_utils = @import("../core/shared/sort_utils.zig");

const Allocator = std.mem.Allocator;

pub const Period = enum {
    today,
    days_7,
    month,

    pub const all = [_]Period{ .today, .days_7, .month };

    pub fn label(self: Period) []const u8 {
        return switch (self) {
            .today => "today",
            .days_7 => "7d",
            .month => "month",
        };
    }

    pub fn next(self: Period) Period {
        return switch (self) {
            .today => .days_7,
            .days_7 => .month,
            .month => .today,
        };
    }

    pub fn previous(self: Period) Period {
        return switch (self) {
            .today => .month,
            .days_7 => .today,
            .month => .days_7,
        };
    }
};

pub const View = struct {
    arena: std.heap.ArenaAllocator,
    period: Period,
    models: []const report.ModelRow,
    totals: report.Totals,
    today_current: bool,
    finished_current: bool,
    fetched_at_ms: ?i64,
    budget: ?report.Budget,

    pub fn deinit(self: *View) void {
        self.arena.deinit();
    }

    pub fn empty(self: View) bool {
        return !self.today_current and (self.period == .today or !self.finished_current) and self.models.len == 0;
    }
};

pub const Availability = struct {
    days_7: bool = true,
    month: bool = true,
};

pub fn build(gpa: Allocator, entry: ?cache.Entry, period: Period, now_ms: i64) Allocator.Error!View {
    return buildParts(gpa, entry, period, now_ms, .{});
}

pub fn buildParts(gpa: Allocator, entry: ?cache.Entry, period: Period, now_ms: i64, available: Availability) Allocator.Error!View {
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const alloc = arena.allocator();
    const day = report.utcDay(now_ms);
    const e = entry orelse cache.Entry{};

    const today: ?cache.Today = if (e.today) |t| (if (t.day == day) t else null) else null;
    const visible_finished = cache.finishedBy(e.finished, now_ms);
    const finished_today = if (visible_finished) |f| f.day == day else false;
    const period_available = switch (period) {
        .today => true,
        .days_7 => available.days_7 and visible_finished != null,
        .month => available.month and visible_finished != null,
    };
    const finished: []const report.ModelRow = if (!period_available) &.{} else switch (period) {
        .today => &.{},
        .days_7 => if (visible_finished) |f| f.days_7 else &.{},
        .month => if (visible_finished) |f| f.month else &.{},
    };
    const show_today = period == .today or (period_available and finished_today);
    const today_rows: []const report.ModelRow = if (show_today and today != null) today.?.models else &.{};

    var merged: collections.List(report.ModelRow) = .empty;
    var totals: report.Totals = .{};
    for ([_][]const report.ModelRow{ finished, today_rows }) |part| {
        for (part) |row| {
            totals.add(row.totals);
            if (find(merged.items, row.model)) |existing| {
                existing.totals.add(row.totals);
            } else {
                try merged.append(alloc, .{ .model = try alloc.dupe(u8, row.model), .totals = row.totals });
            }
        }
    }
    sort_utils.sort(report.ModelRow, merged.items, {}, costDescending);

    return .{
        .arena = arena,
        .period = period,
        .models = merged.items,
        .totals = totals,
        .today_current = today != null and show_today,
        .finished_current = period_available and finished_today,
        .fetched_at_ms = if (today != null and show_today) today.?.at_ms else null,
        .budget = if (e.budget) |b| b.value else null,
    };
}

fn find(rows: []report.ModelRow, model: []const u8) ?*report.ModelRow {
    for (rows) |*row| if (std.mem.eql(u8, row.model, model)) return row;
    return null;
}

fn costDescending(_: void, a: report.ModelRow, b: report.ModelRow) bool {
    if (a.totals.total_cost != b.totals.total_cost) return a.totals.total_cost > b.totals.total_cost;
    return std.mem.lessThan(u8, a.model, b.model);
}

const testing = std.testing;
