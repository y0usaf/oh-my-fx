const std = @import("std");
const fmt_rt = @import("../core/shared/fmt_rt.zig");
const collections = @import("../core/shared/collections.zig");
const sort_utils = @import("../core/shared/sort_utils.zig");
const durable_model = @import("../core/shared/durable_model.zig");

const Allocator = std.mem.Allocator;

pub const max_body_bytes: usize = 1024 * 1024;
pub const max_models: usize = 256;
const max_model_name_bytes: usize = durable_model.max_bytes;

pub const Scope = enum {
    member,
    api_key,
    codex,
    grok,

    pub fn readsReports(self: Scope) bool {
        return self == .member or self == .api_key;
    }
};

pub const Totals = struct {
    request_count: u64 = 0,
    input_tokens: u64 = 0,
    output_tokens: u64 = 0,
    cache_read_tokens: u64 = 0,
    cache_write_tokens: u64 = 0,
    reasoning_tokens: u64 = 0,
    total_cost: f64 = 0,
    cache_hit_requests: f64 = 0,
    failed_requests: f64 = 0,
    ttft_weighted: f64 = 0,
    ttft_requests: u64 = 0,
    tps_weighted: f64 = 0,
    tps_requests: u64 = 0,

    pub fn totalTokens(self: Totals) u64 {
        return self.input_tokens +| self.output_tokens +| self.cache_read_tokens +| self.cache_write_tokens;
    }

    pub fn add(self: *Totals, other: Totals) void {
        self.request_count +|= other.request_count;
        self.input_tokens +|= other.input_tokens;
        self.output_tokens +|= other.output_tokens;
        self.cache_read_tokens +|= other.cache_read_tokens;
        self.cache_write_tokens +|= other.cache_write_tokens;
        self.reasoning_tokens +|= other.reasoning_tokens;
        self.total_cost += other.total_cost;
        self.cache_hit_requests += other.cache_hit_requests;
        self.failed_requests += other.failed_requests;
        self.ttft_weighted += other.ttft_weighted;
        self.ttft_requests +|= other.ttft_requests;
        self.tps_weighted += other.tps_weighted;
        self.tps_requests +|= other.tps_requests;
    }

    pub fn cacheHitPct(self: Totals) ?f64 {
        return percentOf(self.cache_hit_requests, self.request_count);
    }

    pub fn errorPct(self: Totals) ?f64 {
        return percentOf(self.failed_requests, self.request_count);
    }

    pub fn p90TtftMs(self: Totals) ?f64 {
        if (self.ttft_requests == 0) return null;
        return self.ttft_weighted / @as(f64, @floatFromInt(self.ttft_requests));
    }

    pub fn p90Tps(self: Totals) ?f64 {
        if (self.tps_requests == 0) return null;
        return self.tps_weighted / @as(f64, @floatFromInt(self.tps_requests));
    }

    pub fn valid(self: Totals) bool {
        inline for (.{ self.total_cost, self.cache_hit_requests, self.failed_requests, self.ttft_weighted, self.tps_weighted }) |v| {
            if (!std.math.isFinite(v) or v < 0) return false;
        }
        return true;
    }
};

fn percentOf(part: f64, whole: u64) ?f64 {
    if (whole == 0) return null;
    return @min(part / @as(f64, @floatFromInt(whole)) * 100, 100);
}

pub const ModelRow = struct {
    model: []const u8,
    totals: Totals,
};

pub const Rows = struct {
    arena: std.heap.ArenaAllocator,
    models: []const ModelRow,

    pub fn deinit(self: *Rows) void {
        self.arena.deinit();
    }
};

pub const RefreshPeriod = enum { daily, weekly, monthly, none };

pub const Budget = struct {
    limit: f64,
    spent: f64,
    period: RefreshPeriod,
};

pub fn civilDay(y: i64, m: i64, d: i64) i64 {
    const year = if (m <= 2) y - 1 else y;
    const era = @divFloor(year, 400);
    const year_of_era = year - era * 400;
    const day_of_year = @divFloor(153 * @mod(m + 9, 12) + 2, 5) + d - 1;
    const day_of_era = year_of_era * 365 + @divFloor(year_of_era, 4) - @divFloor(year_of_era, 100) + day_of_year;
    return era * 146097 + day_of_era - 719468;
}

pub fn utcDay(ms: i64) i64 {
    return @divFloor(ms, std.time.ms_per_day);
}

pub const MonthDay = struct {
    year: u16,
    month: u4,
    day: u5,
};

pub fn monthDay(day: i64) MonthDay {
    const epoch_day: std.time.epoch.EpochDay = .{ .day = @intCast(std.math.clamp(day, 0, last_formattable_day)) };
    const year_day = epoch_day.calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    return .{ .year = year_day.year, .month = month_day.month.numeric(), .day = @as(u5, month_day.day_index) + 1 };
}

pub fn monthStart(day: i64) i64 {
    return day - (monthDay(day).day - 1);
}

pub fn nextMonthStart(day: i64) i64 {
    var d = monthStart(day) + 27;
    while (d <= last_formattable_day and monthDay(d).day != 1) d += 1;
    return d;
}

pub fn budgetResetDay(period: RefreshPeriod, today: i64) ?i64 {
    return switch (period) {
        .daily => today + 1,
        .monthly => nextMonthStart(today),
        .weekly, .none => null,
    };
}

pub const last_formattable_day: i64 = 2_932_896;

fn formatDay(buf: *[10]u8, day: i64) error{YearOutOfRange}![]const u8 {
    if (day > last_formattable_day) return error.YearOutOfRange;
    const epoch_day: std.time.epoch.EpochDay = .{ .day = @intCast(@max(day, 0)) };
    const year_day = epoch_day.calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    return fmt_rt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2}", .{
        year_day.year,
        month_day.month.numeric(),
        @as(u32, month_day.day_index) + 1,
    }) catch error.YearOutOfRange;
}

pub fn reportPath(buf: []u8, scope: Scope, first: i64, last: i64) ![]const u8 {
    var a: [10]u8 = undefined;
    var b: [10]u8 = undefined;
    const filter = switch (scope) {
        .member => "metered_scope=user",
        .api_key => "api_key_id=self",
        .codex, .grok => return error.NotAiGateway,
    };
    return fmt_rt.bufPrint(buf, "/v1/report?start_date={s}&end_date={s}&group_by=model&{s}", .{
        try formatDay(&a, first),
        try formatDay(&b, last),
        filter,
    });
}

pub fn budgetPath(buf: []u8, team_id: []const u8, day: i64) ![]const u8 {
    var d: [10]u8 = undefined;
    const date = try formatDay(&d, day);
    return fmt_rt.bufPrint(buf, "/ai-gateway/usage-report?teamId={s}&scope=user&start={s}&end={s}", .{ team_id, date, date });
}

pub const ParseError = error{ InvalidResponse, OutOfMemory };

pub fn parseModelRows(gpa: Allocator, body: []const u8) ParseError!Rows {
    if (body.len > max_body_bytes) return error.InvalidResponse;
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const alloc = arena.allocator();

    const root = std.json.parseFromSliceLeaky(std.json.Value, alloc, body, .{ .allocate = .alloc_always }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidResponse,
    };
    if (root != .object) return error.InvalidResponse;
    const results = root.object.get("results") orelse return error.InvalidResponse;
    if (results != .array) return error.InvalidResponse;

    var rows: collections.List(ModelRow) = .empty;
    for (results.array.items) |item| {
        if (item != .object) return error.InvalidResponse;
        const model_value = item.object.get("model") orelse return error.InvalidResponse;
        if (model_value != .string) return error.InvalidResponse;
        const model = model_value.string;
        if (model.len == 0 or model.len > max_model_name_bytes) return error.InvalidResponse;
        const requests = try count(item.object.get("request_count"));
        const requests_f: f64 = @floatFromInt(requests);
        const hit_pct = try optionalNumber(item.object.get("cache_hit_pct"));
        const failure_pct = (try optionalNumber(item.object.get("http_failure_pct")) orelse 0) +
            (try optionalNumber(item.object.get("malformed_response_pct")) orelse 0);
        const ttft = try optionalNumber(item.object.get("p90_ttft_ms"));
        const tps = try optionalNumber(item.object.get("p90_tps"));
        const totals: Totals = .{
            .request_count = requests,
            .input_tokens = try count(item.object.get("input_tokens")),
            .output_tokens = try count(item.object.get("output_tokens")),
            .cache_read_tokens = try count(item.object.get("cached_input_tokens")),
            .cache_write_tokens = try count(item.object.get("cache_creation_input_tokens")),
            .reasoning_tokens = try count(item.object.get("reasoning_tokens")),
            .total_cost = try money(item.object.get("total_cost") orelse return error.InvalidResponse),
            .cache_hit_requests = (hit_pct orelse 0) / 100 * requests_f,
            .failed_requests = failure_pct / 100 * requests_f,
            .ttft_weighted = if (ttft) |v| v * requests_f else 0,
            .ttft_requests = if (ttft != null) requests else 0,
            .tps_weighted = if (tps) |v| v * requests_f else 0,
            .tps_requests = if (tps != null) requests else 0,
        };
        if (!totals.valid()) return error.InvalidResponse;
        if (findRow(rows.items, model)) |row| {
            row.totals.add(totals);
            if (!row.totals.valid()) return error.InvalidResponse;
            continue;
        }
        if (rows.items.len == max_models) return error.InvalidResponse;
        try rows.append(alloc, .{ .model = model, .totals = totals });
    }
    sort_utils.sort(ModelRow, rows.items, {}, costDescending);
    return .{ .arena = arena, .models = rows.items };
}

pub fn parseBudget(gpa: Allocator, body: []const u8) ParseError!?Budget {
    if (body.len > max_body_bytes) return error.InvalidResponse;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), body, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidResponse,
    };
    if (root != .object) return error.InvalidResponse;
    const users = root.object.get("users") orelse return null;
    if (users != .array) return error.InvalidResponse;
    if (users.array.items.len == 0) return null;
    const user = users.array.items[0];
    if (user != .object) return error.InvalidResponse;
    const budget = user.object.get("budget") orelse return null;
    if (budget == .null) return null;
    if (budget != .object) return error.InvalidResponse;
    const period_value = budget.object.get("refreshPeriod") orelse return error.InvalidResponse;
    if (period_value != .string) return error.InvalidResponse;
    return .{
        .limit = try money(budget.object.get("limitAmount") orelse return error.InvalidResponse),
        .spent = try money(budget.object.get("currentSpend") orelse return error.InvalidResponse),
        .period = std.meta.stringToEnum(RefreshPeriod, period_value.string) orelse return error.InvalidResponse,
    };
}

fn findRow(rows: []ModelRow, model: []const u8) ?*ModelRow {
    for (rows) |*row| if (std.mem.eql(u8, row.model, model)) return row;
    return null;
}

fn costDescending(_: void, a: ModelRow, b: ModelRow) bool {
    if (a.totals.total_cost != b.totals.total_cost) return a.totals.total_cost > b.totals.total_cost;
    return std.mem.lessThan(u8, a.model, b.model);
}

fn count(value: ?std.json.Value) ParseError!u64 {
    const v = value orelse return 0;
    return switch (v) {
        .null => 0,
        .integer => |i| if (i < 0) error.InvalidResponse else @intCast(i),
        .float => |f| if (!std.math.isFinite(f) or f < 0 or f > 1e18) error.InvalidResponse else @intFromFloat(f),
        else => error.InvalidResponse,
    };
}

fn optionalNumber(value: ?std.json.Value) ParseError!?f64 {
    const v = value orelse return null;
    if (v == .null) return null;
    return try money(v);
}

fn money(value: std.json.Value) ParseError!f64 {
    const f: f64 = switch (value) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        else => return error.InvalidResponse,
    };
    if (!std.math.isFinite(f) or f < 0) return error.InvalidResponse;
    return f;
}

const testing = std.testing;
