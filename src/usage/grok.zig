const std = @import("std");
const collections = @import("../core/shared/collections.zig");
const report = @import("report.zig");

const Allocator = std.mem.Allocator;

pub const billing_path = "/billing?format=credits";
pub const settings_path = "/settings";

pub const max_body_bytes: usize = 256 * 1024;
const max_products: usize = 16;
const max_text_bytes: usize = 64;
const max_url_bytes: usize = 512;
const max_percent: f64 = 10_000;
const max_cents: i64 = 100_000_000_000;

pub const PeriodKind = enum { weekly, monthly };

pub const Product = struct {
    name: []const u8,
    used_percent: f64,
};

pub const Settings = struct {
    plan: ?[]const u8 = null,
    on_demand_enabled: ?bool = null,
    usage_url: ?[]const u8 = null,
};

pub const Usage = struct {
    used_percent: ?f64 = null,
    period: ?PeriodKind = null,
    resets_at_ms: ?i64 = null,
    products: []const Product = &.{},
    prepaid_cents: ?i64 = null,
    on_demand_used_cents: ?i64 = null,
    on_demand_cap_cents: ?i64 = null,
    settings: ?Settings = null,

    pub fn hasBilling(self: Usage) bool {
        return self.used_percent != null or self.products.len > 0 or self.prepaid_cents != null or
            self.on_demand_used_cents != null or self.on_demand_cap_cents != null;
    }

    pub fn plan(self: Usage) ?[]const u8 {
        const s = self.settings orelse return null;
        return s.plan;
    }

    pub fn clone(self: Usage, alloc: Allocator) Allocator.Error!Usage {
        const products = try alloc.alloc(Product, self.products.len);
        for (products, self.products) |*to, from| to.* = .{ .name = try alloc.dupe(u8, from.name), .used_percent = from.used_percent };
        var copy = self;
        copy.products = products;
        if (self.settings) |s| copy.settings = .{
            .plan = if (s.plan) |p| try alloc.dupe(u8, p) else null,
            .on_demand_enabled = s.on_demand_enabled,
            .usage_url = if (s.usage_url) |u| try alloc.dupe(u8, u) else null,
        };
        return copy;
    }

    pub fn valid(self: Usage) bool {
        if (self.used_percent) |v| if (!validPercent(v)) return false;
        if (self.products.len > max_products) return false;
        for (self.products) |p| {
            if (p.name.len == 0 or p.name.len > max_text_bytes or !validPercent(p.used_percent)) return false;
        }
        inline for (.{ self.prepaid_cents, self.on_demand_used_cents, self.on_demand_cap_cents }) |amount| {
            if (amount) |c| if (c < 0 or c > max_cents) return false;
        }
        if (self.settings) |s| {
            if (s.plan) |p| if (p.len == 0 or p.len > max_text_bytes) return false;
            if (s.usage_url) |u| if (!validUrl(u)) return false;
        }
        return true;
    }
};

fn validPercent(v: f64) bool {
    return std.math.isFinite(v) and v >= 0 and v <= max_percent;
}

fn validUrl(url: []const u8) bool {
    return url.len <= max_url_bytes and std.mem.startsWith(u8, url, "https://");
}

pub const Owned = struct {
    arena: std.heap.ArenaAllocator,
    usage: Usage,

    pub fn deinit(self: *Owned) void {
        self.arena.deinit();
    }
};

pub const SettingsOwned = struct {
    arena: std.heap.ArenaAllocator,
    settings: Settings,

    pub fn deinit(self: *SettingsOwned) void {
        self.arena.deinit();
    }
};

pub const ParseError = error{ InvalidResponse, OutOfMemory };

pub fn parseBilling(gpa: Allocator, body: []const u8) ParseError!Owned {
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const alloc = arena.allocator();
    const root = try parseObject(alloc, body);
    var usage: Usage = .{};
    const config = switch (root.get("config") orelse .null) {
        .null => return .{ .arena = arena, .usage = usage },
        .object => |o| o,
        else => return error.InvalidResponse,
    };

    usage.used_percent = try percent(config.get("creditUsagePercent"));
    if (config.get("currentPeriod")) |value| switch (value) {
        .null => {},
        .object => |period| {
            if (period.get("type")) |t| if (t == .string) {
                if (std.mem.endsWith(u8, t.string, "_WEEKLY")) usage.period = .weekly;
                if (std.mem.endsWith(u8, t.string, "_MONTHLY")) usage.period = .monthly;
            };
            if (period.get("end")) |end| if (end == .string) {
                usage.resets_at_ms = timeOf(end.string);
            };
        },
        else => return error.InvalidResponse,
    };

    if (usage.used_percent == null) {
        const limit = try cents(config.get("monthlyLimit"));
        const used = try cents(config.get("used"));
        if (limit) |l| if (l > 0) {
            const share = @as(f64, @floatFromInt(@max(used orelse 0, 0))) * 100 / @as(f64, @floatFromInt(l));
            usage.used_percent = @min(share, max_percent);
            if (usage.period == null) usage.period = .monthly;
        };
    }
    if (usage.resets_at_ms == null) if (config.get("billingPeriodEnd")) |end| if (end == .string) {
        usage.resets_at_ms = timeOf(end.string);
    };
    if (usage.used_percent == null and usage.period != null) usage.used_percent = 0;

    if (config.get("productUsage")) |value| switch (value) {
        .null => {},
        .array => |items| {
            var products: collections.List(Product) = .empty;
            for (items.items) |item| {
                if (item != .object) return error.InvalidResponse;
                if (products.items.len == max_products) break;
                const product = item.object.get("product") orelse continue;
                if (product != .string) return error.InvalidResponse;
                const name = try productName(alloc, product.string) orelse continue;
                const used = try percent(item.object.get("usagePercent")) orelse 0;
                try products.append(alloc, .{ .name = name, .used_percent = used });
            }
            usage.products = products.items;
        },
        else => return error.InvalidResponse,
    };

    usage.prepaid_cents = try cents(config.get("prepaidBalance"));
    usage.on_demand_used_cents = try cents(config.get("onDemandUsed"));
    usage.on_demand_cap_cents = try cents(config.get("onDemandCap"));
    if (!usage.valid()) return error.InvalidResponse;
    return .{ .arena = arena, .usage = usage };
}

pub fn parseSettings(gpa: Allocator, body: []const u8) ParseError!SettingsOwned {
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const root = try parseObject(arena.allocator(), body);
    const settings: Settings = .{
        .plan = try shortText(root.get("subscription_tier_display")) orelse try shortText(root.get("subscription_tier")),
        .on_demand_enabled = switch (root.get("on_demand_enabled") orelse .null) {
            .null => null,
            .bool => |b| b,
            else => return error.InvalidResponse,
        },
        .usage_url = switch (root.get("usage_billing_redirect_url") orelse .null) {
            .string => |u| if (validUrl(u)) u else null,
            else => null,
        },
    };
    return .{ .arena = arena, .settings = settings };
}

fn parseObject(alloc: Allocator, body: []const u8) ParseError!std.json.ObjectMap {
    if (body.len > max_body_bytes) return error.InvalidResponse;
    const root = std.json.parseFromSliceLeaky(std.json.Value, alloc, body, .{ .allocate = .alloc_always }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidResponse,
    };
    if (root != .object) return error.InvalidResponse;
    return root.object;
}

fn productName(alloc: Allocator, raw: []const u8) ParseError!?[]const u8 {
    const bare = if (std.mem.startsWith(u8, raw, "PRODUCT_")) raw["PRODUCT_".len..] else raw;
    if (bare.len == 0 or bare.len > max_text_bytes or std.mem.eql(u8, bare, "UNSPECIFIED")) return null;
    const name = try alloc.alloc(u8, bare.len);
    for (bare, name) |from, *to| to.* = if (from == '_') ' ' else std.ascii.toLower(from);
    return name;
}

fn percent(value: ?std.json.Value) ParseError!?f64 {
    const v = value orelse return null;
    const f: f64 = switch (v) {
        .null => return null,
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        else => return error.InvalidResponse,
    };
    if (!validPercent(f)) return error.InvalidResponse;
    return f;
}

fn cents(value: ?std.json.Value) ParseError!?i64 {
    const v = value orelse return null;
    const object = switch (v) {
        .null => return null,
        .object => |o| o,
        else => return error.InvalidResponse,
    };
    const n: i64 = switch (object.get("val") orelse .null) {
        .null => 0,
        .integer => |i| i,
        .float => |f| if (std.math.isFinite(f) and @abs(f) <= max_cents) @intFromFloat(f) else return error.InvalidResponse,
        .string, .number_string => |s| std.fmt.parseInt(i64, s, 10) catch return error.InvalidResponse,
        else => return error.InvalidResponse,
    };
    if (n < -max_cents or n > max_cents) return error.InvalidResponse;
    return @intCast(@abs(n));
}

fn shortText(value: ?std.json.Value) ParseError!?[]const u8 {
    return switch (value orelse .null) {
        .null => null,
        .string => |s| if (s.len == 0 or s.len > max_text_bytes) null else s,
        else => error.InvalidResponse,
    };
}

fn timeOf(t: []const u8) ?i64 {
    if (t.len < 20 or t[4] != '-' or t[7] != '-' or (t[10] != 'T' and t[10] != 't') or t[13] != ':' or t[16] != ':') return null;
    const y = digits(t[0..4]) orelse return null;
    const m = digits(t[5..7]) orelse return null;
    const d = digits(t[8..10]) orelse return null;
    const hh = digits(t[11..13]) orelse return null;
    const mm = digits(t[14..16]) orelse return null;
    const ss = digits(t[17..19]) orelse return null;
    if (m < 1 or m > 12 or d < 1 or d > 31 or hh > 23 or mm > 59 or ss > 60) return null;
    var i: usize = 19;
    var ms: i64 = 0;
    if (t[i] == '.') {
        i += 1;
        var places: usize = 0;
        while (i < t.len and std.ascii.isDigit(t[i])) : (i += 1) {
            if (places < 3) {
                ms = ms * 10 + (t[i] - '0');
                places += 1;
            }
        }
        if (places == 0) return null;
        while (places < 3) : (places += 1) ms *= 10;
    }
    if (i >= t.len) return null;
    var offset_minutes: i64 = 0;
    switch (t[i]) {
        'Z', 'z' => if (i + 1 != t.len) return null,
        '+', '-' => {
            if (t.len != i + 6 or t[i + 3] != ':') return null;
            const oh = digits(t[i + 1 .. i + 3]) orelse return null;
            const om = digits(t[i + 4 .. i + 6]) orelse return null;
            offset_minutes = oh * 60 + om;
            if (t[i] == '-') offset_minutes = -offset_minutes;
        },
        else => return null,
    }
    const seconds = report.civilDay(y, m, d) * std.time.s_per_day + hh * 3600 + mm * 60 + ss - offset_minutes * 60;
    return seconds * std.time.ms_per_s + ms;
}

fn digits(s: []const u8) ?i64 {
    for (s) |c| if (!std.ascii.isDigit(c)) return null;
    return std.fmt.parseInt(i64, s, 10) catch null;
}

const testing = std.testing;
