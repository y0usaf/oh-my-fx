const std = @import("std");
const io_mod = @import("../shared/io.zig");
const json_decode = @import("../shared/json_decode.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const sort_utils = @import("../shared/sort_utils.zig");

const Allocator = std.mem.Allocator;

pub const format_version: u32 = 1;
pub const group_id_len = 16;
const max_record_bytes = 64 * 1024;

pub const max_records = 100;
const max_id_len = 128;

pub const Record = struct {
    group_id: []const u8,
    updated_ms: i64,
    sessions: []const []const u8,
    profiles: []const ?[]const u8 = &.{},
};

pub const Member = struct {
    id: []const u8,
    profile: ?[]const u8,
};

pub const Restore = struct {
    group_id: []const u8,
    profile: ?[]const u8,
    others: []const Member,

    pub fn deinit(self: *Restore, alloc: Allocator) void {
        alloc.free(self.others);
        self.* = undefined;
    }
};

pub fn chooseRestore(alloc: Allocator, records: []const Record, resumed: []const u8) !?Restore {
    var chosen: ?usize = null;
    for (records, 0..) |record, index| {
        if (!lists(record, resumed)) continue;
        if (chosen) |best| if (!newer(record, records[best])) continue;
        chosen = index;
    }
    const pick = records[chosen orelse return null];
    var profile: ?[]const u8 = null;
    var found = false;
    var others: std.ArrayList(Member) = .empty;
    errdefer others.deinit(alloc);
    for (pick.sessions, 0..) |id, index| {
        if (std.mem.eql(u8, id, resumed)) {
            if (!found) profile = profileAt(pick, index);
            found = true;
            continue;
        }
        if (listsMember(others.items, id)) continue;
        if (movedOn(records, pick, id)) continue;
        try others.append(alloc, .{ .id = id, .profile = profileAt(pick, index) });
    }
    return .{ .group_id = pick.group_id, .profile = profile, .others = try others.toOwnedSlice(alloc) };
}

fn profileAt(record: Record, index: usize) ?[]const u8 {
    return if (index < record.profiles.len) record.profiles[index] else null;
}

fn listsMember(members: []const Member, id: []const u8) bool {
    for (members) |member| if (std.mem.eql(u8, member.id, id)) return true;
    return false;
}

fn newer(a: Record, b: Record) bool {
    if (a.updated_ms != b.updated_ms) return a.updated_ms > b.updated_ms;
    return std.mem.order(u8, a.group_id, b.group_id) == .gt;
}

fn lists(record: Record, id: []const u8) bool {
    return listsOne(record.sessions, id);
}

fn listsOne(ids: []const []const u8, id: []const u8) bool {
    for (ids) |value| if (std.mem.eql(u8, value, id)) return true;
    return false;
}

fn movedOn(records: []const Record, pick: Record, id: []const u8) bool {
    for (records) |record| {
        if (newer(record, pick) and lists(record, id)) return true;
    }
    return false;
}

pub fn isValidId(id: []const u8) bool {
    if (id.len == 0 or id.len > max_id_len) return false;
    for (id) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '-' and byte != '_') return false;
    }
    return true;
}

const Wire = struct {
    version: u32,
    updated_ms: i64,
    sessions: []const []const u8,
    profiles: ?[]const ?[]const u8 = null,
};

pub fn encode(alloc: Allocator, record: Record) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try std.json.Stringify.value(Wire{
        .version = format_version,
        .updated_ms = record.updated_ms,
        .sessions = record.sessions,
        .profiles = if (record.profiles.len > 0) record.profiles else null,
    }, .{ .emit_null_optional_fields = false }, &out.writer);
    try out.writer.writeByte('\n');
    return out.toOwnedSlice();
}

pub fn decode(arena: Allocator, group_id: []const u8, bytes: []const u8) !Record {
    if (!isValidId(group_id)) return error.InvalidHostRecord;
    const wire = json_decode.text_only.parseFromSliceLeaky(Wire, arena, bytes, .{ .ignore_unknown_fields = true }) catch
        return error.InvalidHostRecord;
    if (wire.version != format_version) return error.InvalidHostRecord;
    const sessions = try arena.alloc([]const u8, wire.sessions.len);
    for (wire.sessions, sessions) |id, *copy| {
        if (!isValidId(id)) return error.InvalidHostRecord;
        copy.* = try arena.dupe(u8, id);
    }
    const names = wire.profiles orelse &.{};
    if (wire.profiles != null and names.len != sessions.len) return error.InvalidHostRecord;
    const profiles = try arena.alloc(?[]const u8, names.len);
    for (names, profiles) |name, *copy| {
        copy.* = if (name) |value| copy: {
            if (!isValidId(value)) return error.InvalidHostRecord;
            break :copy try arena.dupe(u8, value);
        } else null;
    }
    return .{
        .group_id = try arena.dupe(u8, group_id),
        .updated_ms = wire.updated_ms,
        .sessions = sessions,
        .profiles = profiles,
    };
}

pub const Loaded = struct {
    arena: std.heap.ArenaAllocator,
    records: []const Record,

    pub fn deinit(self: *Loaded) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

pub fn loadAll(alloc: Allocator, dir_path: []const u8) !Loaded {
    const io = io_mod.getIo();
    var loaded: Loaded = .{ .arena = .init(alloc), .records = &.{} };
    errdefer loaded.arena.deinit();
    const arena = loaded.arena.allocator();
    var dir = std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return loaded,
        else => return err,
    };
    defer dir.close(io);
    var records: std.ArrayList(Record) = .empty;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".json")) continue;
        const group_id = entry.name[0 .. entry.name.len - ".json".len];
        const bytes = dir.readFileAlloc(io, entry.name, arena, .limited(max_record_bytes)) catch |err| {
            debug_trace.logf("host", "host_record_skipped file={s} err={s}", .{ entry.name, @errorName(err) });
            continue;
        };
        const record = decode(arena, group_id, bytes) catch |err| {
            debug_trace.logf("host", "host_record_skipped file={s} err={s}", .{ entry.name, @errorName(err) });
            continue;
        };
        try records.append(arena, record);
    }
    loaded.records = records.items;
    return loaded;
}

pub fn write(alloc: Allocator, dir_path: []const u8, record: Record) !void {
    if (!isValidId(record.group_id)) return error.InvalidHostRecord;
    for (record.sessions) |id| if (!isValidId(id)) return error.InvalidHostRecord;
    if (record.profiles.len > 0 and record.profiles.len != record.sessions.len) return error.InvalidHostRecord;
    for (record.profiles) |name| if (name) |value| if (!isValidId(value)) return error.InvalidHostRecord;
    try std.Io.Dir.cwd().createDirPath(io_mod.getIo(), dir_path);
    const path = try filePath(alloc, dir_path, record.group_id);
    defer alloc.free(path);
    const bytes = try encode(alloc, record);
    defer alloc.free(bytes);
    try io_mod.writeFileAtomic(alloc, path, bytes);
}

pub fn staleGroups(alloc: Allocator, records: []const Record, keep: usize, keep_group: ?[]const u8) ![]const []const u8 {
    const order = try alloc.alloc(usize, records.len);
    defer alloc.free(order);
    for (order, 0..) |*slot, index| slot.* = index;
    sort_utils.sort(usize, order, records, struct {
        fn lessThan(list: []const Record, a: usize, b: usize) bool {
            return newer(list[a], list[b]);
        }
    }.lessThan);
    var stale: std.ArrayList([]const u8) = .empty;
    errdefer stale.deinit(alloc);
    var kept: usize = 0;
    for (order) |index| {
        const record = records[index];
        if (keep_group) |group| if (std.mem.eql(u8, record.group_id, group)) continue;
        if (kept < keep) {
            kept += 1;
            continue;
        }
        try stale.append(alloc, record.group_id);
    }
    std.mem.reverse([]const u8, stale.items);
    return stale.toOwnedSlice(alloc);
}

pub fn pruneOldest(alloc: Allocator, dir_path: []const u8, records: []const Record, keep_group: ?[]const u8) !usize {
    const stale = try staleGroups(alloc, records, max_records, keep_group);
    defer alloc.free(stale);
    var removed: usize = 0;
    for (stale) |group| {
        remove(alloc, dir_path, group) catch |err| {
            debug_trace.logf("host", "host_record_prune_failed group={s} err={s}", .{ group, @errorName(err) });
            continue;
        };
        removed += 1;
    }
    if (removed > 0) debug_trace.eventf("host", "host_records_pruned", .{}, "removed={d} kept={d}", .{ removed, records.len - removed });
    return removed;
}

pub fn remove(alloc: Allocator, dir_path: []const u8, group_id: []const u8) !void {
    if (!isValidId(group_id)) return error.InvalidHostRecord;
    const path = try filePath(alloc, dir_path, group_id);
    defer alloc.free(path);
    std.Io.Dir.deleteFileAbsolute(io_mod.getIo(), path) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
}

fn filePath(alloc: Allocator, dir_path: []const u8, group_id: []const u8) ![]u8 {
    return alloc.print("{s}/{s}.json", .{ dir_path, group_id });
}

pub fn newGroupId() [group_id_len]u8 {
    var bytes: [group_id_len / 2]u8 = undefined;
    io_mod.getIo().random(&bytes);
    return std.fmt.bytesToHex(bytes, .lower);
}
