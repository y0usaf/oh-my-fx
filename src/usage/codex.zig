const std = @import("std");
const fmt_rt = @import("../core/shared/fmt_rt.zig");
const collections = @import("../core/shared/collections.zig");
const report = @import("report.zig");
const sort_utils = @import("../core/shared/sort_utils.zig");

const Allocator = std.mem.Allocator;

pub const path = "/backend-api/wham/usage";
pub const profile_path = "/backend-api/wham/profiles/me";
pub const breakdown_path = "/backend-api/wham/usage/daily-token-usage-breakdown";

pub const max_body_bytes: usize = 256 * 1024;
const max_limits: usize = 16;
const max_text_bytes: usize = 64;
const max_days: usize = 62;
pub const max_shares: usize = 32;

pub const Window = struct {
    used_percent: f64,
    window_seconds: i64,
    resets_at_ms: ?i64 = null,
};

pub const Limit = struct {
    name: []const u8,
    reached: bool = false,
    primary: ?Window = null,
    secondary: ?Window = null,
};

pub const Credits = struct {
    has_credits: bool,
    unlimited: bool,
    balance: ?[]const u8 = null,
};

pub const Day = struct {
    day: i64,
    tokens: u64,
};

pub const Profile = struct {
    name: ?[]const u8 = null,
    as_of_day: ?i64 = null,
    lifetime_tokens: ?u64 = null,
    peak_day_tokens: ?u64 = null,
    longest_turn_seconds: ?u64 = null,
    streak_days: ?u64 = null,
    best_streak_days: ?u64 = null,
    chats: ?u64 = null,
    fast_mode_percent: ?f64 = null,
    reasoning: ?[]const u8 = null,
    reasoning_percent: ?f64 = null,
    days: []const Day = &.{},

    pub fn tokensBetween(self: Profile, first_day: i64, last_day: i64) ?u64 {
        if (self.days.len == 0) return null;
        if (self.as_of_day) |as_of| if (as_of < first_day) return null;
        var sum: u64 = 0;
        for (self.days) |d| {
            if (d.day >= first_day and d.day <= last_day) sum +|= d.tokens;
        }
        return sum;
    }

    pub fn clone(self: Profile, alloc: Allocator) Allocator.Error!Profile {
        var copy = self;
        copy.name = if (self.name) |n| try alloc.dupe(u8, n) else null;
        copy.reasoning = if (self.reasoning) |r| try alloc.dupe(u8, r) else null;
        copy.days = try alloc.dupe(Day, self.days);
        return copy;
    }

    pub fn valid(self: Profile) bool {
        if (self.days.len > max_days) return false;
        inline for (.{ self.name, self.reasoning }) |t| {
            if (t) |v| if (v.len == 0 or v.len > max_text_bytes) return false;
        }
        inline for (.{ self.fast_mode_percent, self.reasoning_percent }) |pct| {
            if (pct) |v| if (!std.math.isFinite(v) or v < 0 or v > 100) return false;
        }
        return true;
    }
};

pub const ModelValue = struct {
    model: []const u8,
    speed: []const u8,
    value: f64,
};

pub const SurfaceValue = struct {
    surface: []const u8,
    value: f64,
};

pub const BreakdownDay = struct {
    day: i64,
    models: []const ModelValue = &.{},
    surfaces: []const SurfaceValue = &.{},
};

pub const Share = struct {
    name: []const u8,
    speed: []const u8 = "",
    percent: f64,
};

pub const Breakdown = struct {
    days: []const BreakdownDay = &.{},

    pub fn modelShares(self: Breakdown, first_day: i64, last_day: i64, out: *[max_shares]Share) []Share {
        var n: usize = 0;
        for (self.days) |d| {
            if (d.day < first_day or d.day > last_day) continue;
            for (d.models) |m| n = tally(out, n, m.model, m.speed, m.value);
        }
        return finish(out[0..n]);
    }

    pub fn surfaceShares(self: Breakdown, first_day: i64, last_day: i64, out: *[max_shares]Share) []Share {
        var n: usize = 0;
        for (self.days) |d| {
            if (d.day < first_day or d.day > last_day) continue;
            for (d.surfaces) |s| n = tally(out, n, surfaceLabel(s.surface), "", s.value);
        }
        return finish(out[0..n]);
    }

    pub fn clone(self: Breakdown, alloc: Allocator) Allocator.Error!Breakdown {
        const days = try alloc.alloc(BreakdownDay, self.days.len);
        for (days, self.days) |*to, from| {
            const models = try alloc.alloc(ModelValue, from.models.len);
            for (models, from.models) |*m, f| m.* = .{ .model = try alloc.dupe(u8, f.model), .speed = try alloc.dupe(u8, f.speed), .value = f.value };
            const surfaces = try alloc.alloc(SurfaceValue, from.surfaces.len);
            for (surfaces, from.surfaces) |*s, f| s.* = .{ .surface = try alloc.dupe(u8, f.surface), .value = f.value };
            to.* = .{ .day = from.day, .models = models, .surfaces = surfaces };
        }
        return .{ .days = days };
    }

    pub fn valid(self: Breakdown) bool {
        if (self.days.len > max_days) return false;
        for (self.days) |d| {
            if (d.models.len > max_shares or d.surfaces.len > max_shares) return false;
            for (d.models) |m| {
                if (!shortText(m.model) or !shortText(m.speed) or !validValue(m.value)) return false;
            }
            for (d.surfaces) |s| {
                if (!shortText(s.surface) or !validValue(s.value)) return false;
            }
        }
        return true;
    }
};

fn shortText(t: []const u8) bool {
    return t.len > 0 and t.len <= max_text_bytes;
}

fn validValue(v: f64) bool {
    return std.math.isFinite(v) and v >= 0;
}

fn tally(out: *[max_shares]Share, n: usize, name: []const u8, speed: []const u8, value: f64) usize {
    for (out[0..n]) |*s| {
        if (std.mem.eql(u8, s.name, name) and std.mem.eql(u8, s.speed, speed)) {
            s.percent += value;
            return n;
        }
    }
    if (n == out.len) return n;
    out[n] = .{ .name = name, .speed = speed, .percent = value };
    return n + 1;
}

fn finish(shares: []Share) []Share {
    var total: f64 = 0;
    for (shares) |s| total += s.percent;
    if (total <= 0) return shares[0..0];
    var n: usize = 0;
    for (shares) |s| {
        if (s.percent <= 0) continue;
        shares[n] = .{ .name = s.name, .speed = s.speed, .percent = s.percent / total * 100 };
        n += 1;
    }
    sort_utils.sort(Share, shares[0..n], {}, struct {
        fn lessThan(_: void, a: Share, b: Share) bool {
            if (a.percent != b.percent) return a.percent > b.percent;
            const by_name = std.mem.order(u8, a.name, b.name);
            if (by_name != .eq) return by_name == .lt;
            return std.mem.order(u8, a.speed, b.speed) == .lt;
        }
    }.lessThan);
    return shares[0..n];
}

pub fn formatShare(buf: *[8]u8, percent: f64) []const u8 {
    if (percent > 0 and percent < 0.05) return "<0.1%";
    return std.mem.print(buf, "{d:.1}%", .{percent}) catch "-";
}

pub fn surfaceLabel(key: []const u8) []const u8 {
    const names = [_]struct { []const u8, []const u8 }{
        .{ "desktop_app", "desktop app" },
        .{ "work_desktop", "desktop app" },
        .{ "work_web", "web" },
        .{ "work_mobile", "mobile" },
        .{ "vscode", "vs code" },
        .{ "github_code_review", "code review" },
        .{ "agent_identity", "agents" },
        .{ "unknown", "other" },
    };
    for (names) |n| if (std.mem.eql(u8, key, n[0])) return n[1];
    return key;
}

pub fn breakdownPath(buf: []u8, first_day: i64) error{ NoSpaceLeft, YearOutOfRange }![]const u8 {
    if (first_day > report.last_formattable_day) return error.YearOutOfRange;
    const epoch: std.time.epoch.EpochDay = .{ .day = @intCast(@max(first_day, 0)) };
    const year_day = epoch.calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    return fmt_rt.bufPrint(buf, "{s}?start_date={d}-{d:0>2}-{d:0>2}", .{
        breakdown_path,
        year_day.year,
        month_day.month.numeric(),
        @as(u8, month_day.day_index) + 1,
    });
}

pub const Usage = struct {
    plan: []const u8,
    limits: []const Limit = &.{},
    credits: ?Credits = null,
    spend_limit_reached: bool = false,
    profile: ?Profile = null,
    breakdown: ?Breakdown = null,

    pub fn hasWindows(self: Usage) bool {
        for (self.limits) |limit| if (limit.primary != null or limit.secondary != null) return true;
        return false;
    }

    pub fn clone(self: Usage, alloc: Allocator) Allocator.Error!Usage {
        const limits = try alloc.alloc(Limit, self.limits.len);
        for (limits, self.limits) |*to, from| {
            to.* = from;
            to.name = try alloc.dupe(u8, from.name);
        }
        return .{
            .plan = try alloc.dupe(u8, self.plan),
            .limits = limits,
            .credits = if (self.credits) |c| .{
                .has_credits = c.has_credits,
                .unlimited = c.unlimited,
                .balance = if (c.balance) |b| try alloc.dupe(u8, b) else null,
            } else null,
            .spend_limit_reached = self.spend_limit_reached,
            .profile = if (self.profile) |p| try p.clone(alloc) else null,
            .breakdown = if (self.breakdown) |b| try b.clone(alloc) else null,
        };
    }

    pub fn valid(self: Usage) bool {
        if (self.plan.len == 0 or self.plan.len > max_text_bytes or self.limits.len > max_limits) return false;
        for (self.limits) |limit| {
            if (limit.name.len == 0 or limit.name.len > max_text_bytes) return false;
            inline for (.{ limit.primary, limit.secondary }) |window| {
                if (window) |w| if (!std.math.isFinite(w.used_percent) or w.used_percent < 0 or w.window_seconds < 0) return false;
            }
        }
        if (self.credits) |c| if (c.balance) |b| if (b.len > max_text_bytes) return false;
        if (self.profile) |p| if (!p.valid()) return false;
        if (self.breakdown) |b| if (!b.valid()) return false;
        return true;
    }
};

pub const Owned = struct {
    arena: std.heap.ArenaAllocator,
    usage: Usage,

    pub fn deinit(self: *Owned) void {
        self.arena.deinit();
    }
};

pub const ParseError = error{ InvalidResponse, OutOfMemory };

pub fn parse(gpa: Allocator, body: []const u8, now_ms: i64) ParseError!Owned {
    if (body.len > max_body_bytes) return error.InvalidResponse;
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const alloc = arena.allocator();
    const root = std.json.parseFromSliceLeaky(std.json.Value, alloc, body, .{ .allocate = .alloc_always }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidResponse,
    };
    if (root != .object) return error.InvalidResponse;
    const plan = try text(root.object.get("plan_type") orelse return error.InvalidResponse);

    var limits: collections.List(Limit) = .empty;
    if (try limitOf(root.object.get("rate_limit"), "codex", now_ms)) |limit| try limits.append(alloc, limit);
    if (try limitOf(root.object.get("code_review_rate_limit"), "code review", now_ms)) |limit| try limits.append(alloc, limit);
    if (root.object.get("additional_rate_limits")) |extra| switch (extra) {
        .null => {},
        .array => |items| for (items.items) |item| {
            if (item != .object) return error.InvalidResponse;
            if (limits.items.len == max_limits) break;
            const name = try text(item.object.get("limit_name") orelse return error.InvalidResponse);
            if (try limitOf(item.object.get("rate_limit"), name, now_ms)) |limit| try limits.append(alloc, limit);
        },
        else => return error.InvalidResponse,
    };

    var credits: ?Credits = null;
    if (root.object.get("credits")) |value| switch (value) {
        .null => {},
        .object => |o| credits = .{
            .has_credits = try flag(o.get("has_credits")),
            .unlimited = try flag(o.get("unlimited")),
            .balance = if (o.get("balance")) |b| switch (b) {
                .null => null,
                .string => try text(b),
                .integer, .float => try alloc.print("{d}", .{try number(b)}),
                else => return error.InvalidResponse,
            } else null,
        },
        else => return error.InvalidResponse,
    };

    var spend_limit_reached = false;
    if (root.object.get("spend_control")) |value| switch (value) {
        .null => {},
        .object => |o| spend_limit_reached = try flag(o.get("reached")),
        else => return error.InvalidResponse,
    };

    const usage: Usage = .{
        .plan = plan,
        .limits = limits.items,
        .credits = credits,
        .spend_limit_reached = spend_limit_reached,
    };
    if (!usage.valid()) return error.InvalidResponse;
    return .{ .arena = arena, .usage = usage };
}

fn limitOf(value: ?std.json.Value, name: []const u8, now_ms: i64) ParseError!?Limit {
    const v = value orelse return null;
    if (v == .null) return null;
    if (v != .object) return error.InvalidResponse;
    return .{
        .name = name,
        .reached = try flag(v.object.get("limit_reached")),
        .primary = try windowOf(v.object.get("primary_window"), now_ms),
        .secondary = try windowOf(v.object.get("secondary_window"), now_ms),
    };
}

fn windowOf(value: ?std.json.Value, now_ms: i64) ParseError!?Window {
    const v = value orelse return null;
    if (v == .null) return null;
    if (v != .object) return error.InvalidResponse;
    const o = v.object;
    const used = try number(o.get("used_percent") orelse return error.InvalidResponse);
    const seconds = try number(o.get("limit_window_seconds") orelse return error.InvalidResponse);
    const reset_at = if (o.get("reset_at")) |r| (if (r == .null) null else try number(r)) else null;
    const reset_after = if (o.get("reset_after_seconds")) |r| (if (r == .null) null else try number(r)) else null;
    const resets_at_ms: ?i64 = if (reset_at) |at|
        @intFromFloat(at * std.time.ms_per_s)
    else if (reset_after) |after|
        now_ms + @as(i64, @intFromFloat(after * std.time.ms_per_s))
    else
        null;
    return .{ .used_percent = used, .window_seconds = @intFromFloat(seconds), .resets_at_ms = resets_at_ms };
}

pub const ProfileOwned = struct {
    arena: std.heap.ArenaAllocator,
    profile: Profile,

    pub fn deinit(self: *ProfileOwned) void {
        self.arena.deinit();
    }
};

pub fn parseProfile(gpa: Allocator, body: []const u8) ParseError!ProfileOwned {
    if (body.len > max_profile_bytes) return error.InvalidResponse;
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const alloc = arena.allocator();
    const root = std.json.parseFromSliceLeaky(std.json.Value, alloc, body, .{ .allocate = .alloc_always }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidResponse,
    };
    if (root != .object) return error.InvalidResponse;
    const stats_value = root.object.get("stats") orelse return error.InvalidResponse;
    if (stats_value != .object) return error.InvalidResponse;
    const stats = stats_value.object;

    var profile: Profile = .{
        .lifetime_tokens = try count(stats.get("lifetime_tokens")),
        .peak_day_tokens = try count(stats.get("peak_daily_tokens")),
        .longest_turn_seconds = try count(stats.get("longest_running_turn_sec")),
        .streak_days = try count(stats.get("current_streak_days")),
        .best_streak_days = try count(stats.get("longest_streak_days")),
        .chats = try count(stats.get("total_threads")),
        .fast_mode_percent = try share(stats.get("fast_mode_usage_percentage")),
        .reasoning = try optionalText(stats.get("most_used_reasoning_effort")),
        .reasoning_percent = try share(stats.get("most_used_reasoning_effort_percentage")),
    };
    if (root.object.get("profile")) |who| if (who == .object) {
        profile.name = try optionalText(who.object.get("display_name")) orelse try optionalText(who.object.get("username"));
    };
    if (root.object.get("metadata")) |meta| if (meta == .object) {
        if (meta.object.get("stats_as_of")) |as_of| if (as_of == .string) {
            profile.as_of_day = dayOf(as_of.string);
        };
    };

    if (stats.get("daily_usage_buckets")) |buckets| switch (buckets) {
        .null => {},
        .array => |items| {
            var days: collections.List(Day) = .empty;
            for (items.items) |item| {
                if (item != .object) return error.InvalidResponse;
                const date = item.object.get("start_date") orelse return error.InvalidResponse;
                if (date != .string) return error.InvalidResponse;
                const day = dayOf(date.string) orelse return error.InvalidResponse;
                const tokens = try count(item.object.get("tokens")) orelse 0;
                try days.append(alloc, .{ .day = day, .tokens = tokens });
            }
            sort_utils.sort(Day, days.items, {}, struct {
                fn lessThan(_: void, a: Day, b: Day) bool {
                    return a.day < b.day;
                }
            }.lessThan);
            profile.days = days.items[days.items.len -| max_days..];
        },
        else => return error.InvalidResponse,
    };

    if (!profile.valid()) return error.InvalidResponse;
    return .{ .arena = arena, .profile = profile };
}

pub const BreakdownOwned = struct {
    arena: std.heap.ArenaAllocator,
    breakdown: Breakdown,

    pub fn deinit(self: *BreakdownOwned) void {
        self.arena.deinit();
    }
};

pub fn parseBreakdown(gpa: Allocator, body: []const u8) ParseError!BreakdownOwned {
    if (body.len > max_profile_bytes) return error.InvalidResponse;
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const alloc = arena.allocator();
    const root = std.json.parseFromSliceLeaky(std.json.Value, alloc, body, .{ .allocate = .alloc_always }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidResponse,
    };
    if (root != .object) return error.InvalidResponse;
    const data = root.object.get("data") orelse return error.InvalidResponse;
    if (data != .array) return error.InvalidResponse;

    var days: collections.List(BreakdownDay) = .empty;
    for (data.array.items) |item| {
        if (item != .object) return error.InvalidResponse;
        const o = item.object;
        const date = o.get("date") orelse return error.InvalidResponse;
        if (date != .string) return error.InvalidResponse;
        var day: BreakdownDay = .{ .day = dayOf(date.string) orelse return error.InvalidResponse };

        if (o.get("models")) |list| switch (list) {
            .null => {},
            .array => |entries| {
                var models: collections.List(ModelValue) = .empty;
                for (entries.items) |entry| {
                    if (entry != .object) return error.InvalidResponse;
                    const model = try optionalText(entry.object.get("model")) orelse continue;
                    const speed = try optionalText(entry.object.get("speed")) orelse "standard";
                    const value = try number(entry.object.get("credits") orelse continue);
                    if (value == 0 or models.items.len == max_shares) continue;
                    try models.append(alloc, .{ .model = model, .speed = speed, .value = value });
                }
                day.models = models.items;
            },
            else => return error.InvalidResponse,
        };

        if (o.get("product_surface_usage_values")) |values| switch (values) {
            .null => {},
            .object => |map| {
                var surfaces: collections.List(SurfaceValue) = .empty;
                var it = map.iterator();
                while (it.next()) |entry| {
                    const value = try number(entry.value_ptr.*);
                    if (value == 0 or !shortText(entry.key_ptr.*) or surfaces.items.len == max_shares) continue;
                    try surfaces.append(alloc, .{ .surface = entry.key_ptr.*, .value = value });
                }
                day.surfaces = surfaces.items;
            },
            else => return error.InvalidResponse,
        };
        try days.append(alloc, day);
    }
    sort_utils.sort(BreakdownDay, days.items, {}, struct {
        fn lessThan(_: void, a: BreakdownDay, b: BreakdownDay) bool {
            return a.day < b.day;
        }
    }.lessThan);
    const breakdown: Breakdown = .{ .days = days.items[days.items.len -| max_days..] };
    if (!breakdown.valid()) return error.InvalidResponse;
    return .{ .arena = arena, .breakdown = breakdown };
}

const max_profile_bytes: usize = 1024 * 1024;

fn dayOf(date: []const u8) ?i64 {
    if (date.len != 10 or date[4] != '-' or date[7] != '-') return null;
    const y = std.fmt.parseInt(i64, date[0..4], 10) catch return null;
    const m = std.fmt.parseInt(i64, date[5..7], 10) catch return null;
    const d = std.fmt.parseInt(i64, date[8..10], 10) catch return null;
    if (m < 1 or m > 12 or d < 1 or d > 31) return null;
    return report.civilDay(y, m, d);
}

fn count(value: ?std.json.Value) ParseError!?u64 {
    const v = value orelse return null;
    const f: f64 = switch (v) {
        .null => return null,
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        else => return error.InvalidResponse,
    };
    if (!std.math.isFinite(f) or f < 0 or f > 1e17) return error.InvalidResponse;
    return @intFromFloat(f);
}

fn share(value: ?std.json.Value) ParseError!?f64 {
    const v = value orelse return null;
    if (v == .null) return null;
    const f = try number(v);
    if (f > 100) return error.InvalidResponse;
    return f;
}

fn optionalText(value: ?std.json.Value) ParseError!?[]const u8 {
    const v = value orelse return null;
    return switch (v) {
        .null => null,
        .string => |s| if (s.len == 0 or s.len > max_text_bytes) null else s,
        else => error.InvalidResponse,
    };
}

fn text(value: std.json.Value) ParseError![]const u8 {
    if (value != .string or value.string.len == 0 or value.string.len > max_text_bytes) return error.InvalidResponse;
    return value.string;
}

fn flag(value: ?std.json.Value) ParseError!bool {
    const v = value orelse return false;
    return switch (v) {
        .null => false,
        .bool => |b| b,
        else => error.InvalidResponse,
    };
}

fn number(value: std.json.Value) ParseError!f64 {
    const f: f64 = switch (value) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        else => return error.InvalidResponse,
    };
    if (!std.math.isFinite(f) or f < 0 or f > 1e12) return error.InvalidResponse;
    return f;
}

const testing = std.testing;
