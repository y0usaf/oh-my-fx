const std = @import("std");
const fmt_rt = @import("../core/shared/fmt_rt.zig");
const report = @import("report.zig");
const codex = @import("codex.zig");
const grok = @import("grok.zig");
const json_decode = @import("../core/shared/json_decode.zig");
const durable_model = @import("../core/shared/durable_model.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const dir_name = "usage-cache";
pub const schema_version: u32 = 2;
const max_file_bytes: usize = 4 * 1024 * 1024;

pub const Identity = [64]u8;

pub fn identityOf(scope: report.Scope, subject: []const u8, team: []const u8) Identity {
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    hash.update("fx-usage-cache-v1\x00");
    hash.update(@tagName(scope));
    hash.update("\x00");
    hash.update(subject);
    hash.update("\x00");
    hash.update(team);
    return std.fmt.bytesToHex(hash.finalResult(), .lower);
}

pub const Today = struct {
    day: i64,
    at_ms: i64,
    models: []const report.ModelRow,
};

pub const Finished = struct {
    day: i64,
    at_ms: i64,
    days_7: []const report.ModelRow,
    month: []const report.ModelRow,
};

pub const Budget = struct {
    at_ms: i64,
    value: report.Budget,
};

pub const Codex = struct {
    at_ms: i64,
    value: codex.Usage,
};

pub const Grok = struct {
    at_ms: i64,
    value: grok.Usage,
};

pub const Entry = struct {
    today: ?Today = null,
    finished: ?Finished = null,
    budget: ?Budget = null,
    codex: ?Codex = null,
    grok: ?Grok = null,
};

pub const Owned = struct {
    arena: std.heap.ArenaAllocator,
    entry: Entry,

    pub fn deinit(self: *Owned) void {
        self.arena.deinit();
    }
};

pub fn merge(stored: Entry, fetched: Entry, now_ms: i64) Entry {
    const s: Entry = .{
        .today = notAfter(Today, stored.today, now_ms),
        .finished = finishedBy(stored.finished, now_ms),
        .budget = notAfter(Budget, stored.budget, now_ms),
        .codex = notAfter(Codex, stored.codex, now_ms),
        .grok = notAfter(Grok, stored.grok, now_ms),
    };
    return .{
        .today = newer(Today, s.today, fetched.today, todayKey),
        .finished = newer(Finished, s.finished, finishedBy(fetched.finished, now_ms), finishedKey),
        .budget = newer(Budget, s.budget, fetched.budget, budgetKey),
        .codex = mergeCodex(s.codex, fetched.codex),
        .grok = mergeGrok(s.grok, fetched.grok),
    };
}

pub fn finishedBy(part: ?Finished, now_ms: i64) ?Finished {
    const f = part orelse return null;
    return if (f.day > report.utcDay(now_ms)) null else f;
}

fn notAfter(comptime T: type, part: ?T, now_ms: i64) ?T {
    const p = part orelse return null;
    return if (p.at_ms > now_ms) null else p;
}

fn mergeGrok(stored: ?Grok, fetched: ?Grok) ?Grok {
    var result = newer(Grok, stored, fetched, grokKey) orelse return null;
    if (stored) |s| if (result.value.settings == null) {
        result.value.settings = s.value.settings;
    };
    return result;
}

fn grokKey(g: Grok) i64 {
    return g.at_ms;
}

fn mergeCodex(stored: ?Codex, fetched: ?Codex) ?Codex {
    var result = newer(Codex, stored, fetched, codexKey) orelse return null;
    if (stored) |s| {
        if (result.value.profile == null) result.value.profile = s.value.profile;
        if (result.value.breakdown == null) result.value.breakdown = s.value.breakdown;
    }
    return result;
}

fn codexKey(c: Codex) i64 {
    return c.at_ms;
}

fn todayKey(t: Today) i64 {
    return t.at_ms;
}

fn finishedKey(f: Finished) i64 {
    return f.day;
}

fn budgetKey(b: Budget) i64 {
    return b.at_ms;
}

fn newer(comptime T: type, stored: ?T, fetched: ?T, key: fn (T) i64) ?T {
    const s = stored orelse return fetched;
    const f = fetched orelse return s;
    return if (key(f) >= key(s)) f else s;
}

const Wire = struct {
    schema_version: u32,
    identity: []const u8,
    today: ?Today = null,
    finished: ?Finished = null,
    budget: ?Budget = null,
    codex: ?Codex = null,
    grok: ?Grok = null,
};

pub fn encode(alloc: Allocator, identity: Identity, entry: Entry) ![]u8 {
    var out: Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    try std.json.Stringify.value(Wire{
        .schema_version = schema_version,
        .identity = &identity,
        .today = entry.today,
        .finished = entry.finished,
        .budget = entry.budget,
        .codex = entry.codex,
        .grok = entry.grok,
    }, .{}, &out.writer);
    return out.toOwnedSlice();
}

pub fn decode(gpa: Allocator, identity: Identity, bytes: []const u8) ?Owned {
    var arena = std.heap.ArenaAllocator.init(gpa);
    const wire = json_decode.text_only.parseFromSliceLeaky(Wire, arena.allocator(), bytes, .{ .allocate = .alloc_always }) catch {
        arena.deinit();
        return null;
    };
    if (wire.schema_version != schema_version or
        !std.mem.eql(u8, wire.identity, &identity) or
        !validEntry(.{ .today = wire.today, .finished = wire.finished, .budget = wire.budget, .codex = wire.codex, .grok = wire.grok }))
    {
        arena.deinit();
        return null;
    }
    return .{ .arena = arena, .entry = .{ .today = wire.today, .finished = wire.finished, .budget = wire.budget, .codex = wire.codex, .grok = wire.grok } };
}

fn validRows(rows: []const report.ModelRow) bool {
    if (rows.len > report.max_models) return false;
    for (rows) |row| {
        if (row.model.len == 0 or row.model.len > durable_model.max_bytes) return false;
        if (!row.totals.valid()) return false;
    }
    return true;
}

fn validMoney(value: f64) bool {
    return std.math.isFinite(value) and value >= 0;
}

fn validEntry(entry: Entry) bool {
    if (entry.today) |t| if (!validRows(t.models)) return false;
    if (entry.finished) |f| if (!validRows(f.days_7) or !validRows(f.month)) return false;
    if (entry.budget) |b| if (!validMoney(b.value.limit) or !validMoney(b.value.spent)) return false;
    if (entry.codex) |c| if (!c.value.valid()) return false;
    if (entry.grok) |g| if (!g.value.valid()) return false;
    return true;
}

fn fileName(buf: *[80]u8, identity: Identity, suffix: []const u8) []const u8 {
    return fmt_rt.bufPrint(buf, "{s}{s}", .{ &identity, suffix }) catch unreachable;
}

pub fn read(gpa: Allocator, io: Io, fx_dir: Io.Dir, identity: Identity) ?Owned {
    var dir = fx_dir.openDir(io, dir_name, .{}) catch return null;
    defer dir.close(io);
    var name_buf: [80]u8 = undefined;
    const bytes = dir.readFileAlloc(io, fileName(&name_buf, identity, ".json"), gpa, .limited(max_file_bytes)) catch return null;
    defer gpa.free(bytes);
    return decode(gpa, identity, bytes);
}

pub fn own(gpa: Allocator, identity: Identity, entry: Entry) !Owned {
    if (!validEntry(entry)) return error.InvalidCache;
    const bytes = try encode(gpa, identity, entry);
    defer gpa.free(bytes);
    return decode(gpa, identity, bytes) orelse error.InvalidCache;
}

pub fn store(gpa: Allocator, io: Io, fx_dir: Io.Dir, identity: Identity, fetched: Entry, now_ms: i64, held: ?Entry) !Owned {
    fx_dir.createDir(io, dir_name, .fromMode(0o700)) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };
    var dir = try fx_dir.openDir(io, dir_name, .{});
    defer dir.close(io);

    var name_buf: [80]u8 = undefined;
    var lock = try dir.createFile(io, fileName(&name_buf, identity, ".lock"), .{
        .truncate = false,
        .lock = .exclusive,
        .permissions = .fromMode(0o600),
    });
    defer lock.close(io);

    var stored = read(gpa, io, fx_dir, identity);
    defer if (stored) |*s| s.deinit();
    const base: Entry = if (stored) |s| (if (held) |h| merge(h, s.entry, now_ms) else s.entry) else held orelse .{};
    const merged = merge(base, fetched, now_ms);
    if (!validEntry(merged)) return error.InvalidCache;

    const bytes = try encode(gpa, identity, merged);
    defer gpa.free(bytes);
    var tmp_buf: [80]u8 = undefined;
    const tmp_name = fileName(&tmp_buf, identity, ".tmp");
    try dir.writeFile(io, .{ .sub_path = tmp_name, .data = bytes, .flags = .{ .permissions = .fromMode(0o600) } });
    try dir.rename(tmp_name, dir, fileName(&name_buf, identity, ".json"), io);

    return decode(gpa, identity, bytes) orelse error.InvalidCache;
}

const testing = std.testing;
