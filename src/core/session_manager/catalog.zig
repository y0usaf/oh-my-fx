const std = @import("std");
const schema = @import("schema.zig");
const storage = @import("storage.zig");
const log_mod = @import("log.zig");
const session_mod = @import("session.zig");
const diag = @import("diag.zig");
const lock_wait = @import("lock_wait.zig");
const testing_corpus = @import("testing_corpus.zig");

const index_name = "index.jsonl";
const index_tmp_name = "index.jsonl.tmp";
const lock_name = "index.lock";
const index_lock_retry_ms: u64 = 5;

const sweep_after_ms: i64 = 60 * 60 * 1000;

const host_count = @typeInfo(schema.Host).@"enum".field_names.len;

pub const Summary = struct {
    id: []const u8,
    role: schema.Role,
    host: schema.Host,
    workspace: []const u8,
    title: ?[]const u8 = null,
    language: ?[]const u8 = null,
    parent: ?[]const u8 = null,
    created_ms: u64,
    updated_ms: u64,
    turns: u64,
    opened_ms: [host_count]u64 = @splat(0),
    log: session_mod.LogStamp = .{},
};

const Record = union(enum) {
    put: Summary,
    opened: struct { id: []const u8, host: schema.Host, ts_ms: u64 },
    del: struct { id: []const u8, ts_ms: u64 },
};

fn encodeRecord(gpa: std.mem.Allocator, out: *std.ArrayList(u8), record: Record) log_mod.FrameError!void {
    var payload: std.ArrayList(u8) = .empty;
    defer payload.deinit(gpa);
    switch (record) {
        .put => |p| {
            try payload.appendSlice(gpa, "{\"op\":\"put\",\"id\":");
            try schema.appendJsonString(gpa, &payload, p.id);
            try payload.print(gpa, ",\"role\":\"{s}\",\"host\":\"{s}\",\"workspace\":", .{ @tagName(p.role), @tagName(p.host) });
            try schema.appendJsonString(gpa, &payload, p.workspace);
            if (p.title) |title| {
                try payload.appendSlice(gpa, ",\"title\":");
                try payload.appendSlice(gpa, title);
            }
            if (p.language) |language| {
                try payload.appendSlice(gpa, ",\"language\":");
                try payload.appendSlice(gpa, language);
            }
            if (p.parent) |parent| {
                try payload.appendSlice(gpa, ",\"parent\":");
                try schema.appendJsonString(gpa, &payload, parent);
            }
            try payload.print(gpa, ",\"created\":{d},\"updated\":{d},\"turns\":{d},\"opened\":[", .{ p.created_ms, p.updated_ms, p.turns });
            for (p.opened_ms, 0..) |ts, i| {
                if (i > 0) try payload.append(gpa, ',');
                try payload.print(gpa, "{d}", .{ts});
            }
            try payload.append(gpa, ']');
            try payload.print(gpa, ",\"log\":{d},\"log_mtime\":{d},\"updated_key\":\"{s}\"", .{ p.log.len, p.log.mtime_ms, updated_key });
        },
        .opened => |o| {
            try payload.appendSlice(gpa, "{\"op\":\"opened\",\"id\":");
            try schema.appendJsonString(gpa, &payload, o.id);
            try payload.print(gpa, ",\"host\":\"{s}\",\"ts\":{d}", .{ @tagName(o.host), o.ts_ms });
        },
        .del => |d| {
            try payload.appendSlice(gpa, "{\"op\":\"del\",\"id\":");
            try schema.appendJsonString(gpa, &payload, d.id);
            try payload.print(gpa, ",\"ts\":{d}", .{d.ts_ms});
        },
    }
    try log_mod.appendFramed(gpa, out, payload.items);
}

const updated_key = "message";

pub fn decodeRecord(arena: std.mem.Allocator, line: []const u8) error{OutOfMemory}!?Record {
    const payload = log_mod.checkFrame(line) catch return null;
    const object = try std.mem.concat(arena, u8, &.{ payload, "}" });
    const f = schema.Fields.parseObject(arena, object) catch |err| return unreadable(err);
    const op = f.req([]const u8, "op") catch |err| return unreadable(err);
    const id = f.req([]const u8, "id") catch |err| return unreadable(err);
    if (!schema.validId(id)) return null;
    if (std.mem.eql(u8, op, "put")) {
        var summary: Summary = .{
            .id = id,
            .role = f.req(schema.Role, "role") catch |err| return unreadable(err),
            .host = f.req(schema.Host, "host") catch |err| return unreadable(err),
            .workspace = f.req([]const u8, "workspace") catch |err| return unreadable(err),
            .title = f.raw("title"),
            .language = f.raw("language"),
            .parent = f.opt([]const u8, "parent") catch |err| return unreadable(err),
            .created_ms = f.req(u64, "created") catch |err| return unreadable(err),
            .updated_ms = f.req(u64, "updated") catch |err| return unreadable(err),
            .turns = f.req(u64, "turns") catch |err| return unreadable(err),
        };
        const log_len: ?u64 = f.opt(u64, "log") catch |err| return unreadable(err);
        const log_mtime: ?u64 = f.opt(u64, "log_mtime") catch |err| return unreadable(err);
        if ((log_len == null) != (log_mtime == null)) return null;
        const key = f.opt([]const u8, "updated_key") catch |err| return unreadable(err);
        const current_key = if (key) |name| std.mem.eql(u8, name, updated_key) else false;
        if (log_len) |len| {
            if (current_key) summary.log = .{ .len = len, .mtime_ms = log_mtime.? };
        }
        const opened = f.raw("opened") orelse return null;
        summary.opened_ms = plainTimes(opened) orelse blk: {
            const times = f.req([]const u64, "opened") catch |err| return unreadable(err);
            if (times.len != host_count) return null;
            break :blk times[0..host_count].*;
        };
        return .{ .put = summary };
    }
    if (std.mem.eql(u8, op, "opened")) {
        return .{ .opened = .{
            .id = id,
            .host = f.req(schema.Host, "host") catch |err| return unreadable(err),
            .ts_ms = f.req(u64, "ts") catch |err| return unreadable(err),
        } };
    }
    if (std.mem.eql(u8, op, "del")) {
        return .{ .del = .{ .id = id, .ts_ms = f.req(u64, "ts") catch |err| return unreadable(err) } };
    }
    return null;
}

fn unreadable(err: schema.BodyError) error{OutOfMemory}!?Record {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.BadBody => null,
    };
}

fn plainTimes(raw: []const u8) ?[host_count]u64 {
    if (raw.len < 2 or raw[0] != '[' or raw[raw.len - 1] != ']') return null;
    var times: [host_count]u64 = undefined;
    var it = std.mem.splitScalar(u8, raw[1 .. raw.len - 1], ',');
    for (&times) |*time| {
        const digits = it.next() orelse return null;
        if (digits.len == 0 or digits.len > 19 or (digits.len > 1 and digits[0] == '0')) return null;
        for (digits) |c| if (c < '0' or c > '9') return null;
        time.* = std.fmt.parseInt(u64, digits, 10) catch return null;
    }
    return if (it.next() == null) times else null;
}

const Entry = struct {
    summary: Summary,
    deleted: bool,
};

const Index = struct {
    arena: std.heap.ArenaAllocator,
    entries: std.array_hash_map.String(Entry) = .empty,
    damaged_lines: u64 = 0,
    lines: u64 = 0,

    fn deinit(index: *Index) void {
        index.arena.deinit();
    }

    fn liveBytes(index: *const Index, folded_bytes: usize) usize {
        if (index.lines == 0) return 0;
        return @intCast(@as(u128, folded_bytes) * @min(index.entries.count(), index.lines) / index.lines);
    }

    fn fold(gpa: std.mem.Allocator, bytes: []const u8) error{OutOfMemory}!Index {
        var index: Index = .{ .arena = .init(gpa) };
        errdefer index.deinit();
        const arena = index.arena.allocator();
        var at: usize = 0;
        while (std.mem.findScalarPos(u8, bytes, at, '\n')) |nl| : (at = nl + 1) {
            const record = (try decodeRecord(arena, bytes[at .. nl + 1])) orelse {
                index.damaged_lines += 1;
                continue;
            };
            index.lines += 1;
            try index.apply(record);
        }
        return index;
    }

    fn apply(index: *Index, record: Record) error{OutOfMemory}!void {
        const arena = index.arena.allocator();
        switch (record) {
            .put => |summary| {
                const slot = try index.entries.getOrPut(arena, summary.id);
                if (slot.found_existing) {
                    if (slot.value_ptr.deleted) return;
                    var merged = summary;
                    for (&merged.opened_ms, slot.value_ptr.summary.opened_ms) |*ts, old| ts.* = @max(ts.*, old);
                    slot.value_ptr.summary = merged;
                } else {
                    slot.value_ptr.* = .{ .summary = summary, .deleted = false };
                }
            },
            .opened => |o| if (index.entries.getPtr(o.id)) |entry| {
                const i = @backingInt(o.host);
                entry.summary.opened_ms[i] = @max(entry.summary.opened_ms[i], o.ts_ms);
            },
            .del => |d| {
                const slot = try index.entries.getOrPut(arena, d.id);
                if (!slot.found_existing) {
                    slot.value_ptr.summary = .{ .id = d.id, .role = .root, .host = .app, .workspace = "", .created_ms = d.ts_ms, .updated_ms = d.ts_ms, .turns = 0 };
                }
                slot.value_ptr.deleted = true;
            },
        }
    }

    fn isDeleted(index: *const Index, id: []const u8) bool {
        const entry = index.entries.get(id) orelse return false;
        return entry.deleted;
    }
};

const Error = error{ Busy, OutOfMemory } || storage.IoFault;

pub const Filter = union(enum) { all, workspace: []const u8 };

pub const Cursor = struct {
    updated_ms: u64,
    id_buffer: [255]u8 = undefined,
    id_len: usize = 0,

    fn id(c: *const Cursor) []const u8 {
        return c.id_buffer[0..c.id_len];
    }
};

pub const Page = struct {
    arena: std.heap.ArenaAllocator,
    items: []Summary,
    next: ?Cursor,

    pub fn deinit(page: *Page) void {
        page.arena.deinit();
    }
};

pub const Target = union(enum) {
    last,
    last_opened: schema.Host,
};

pub const Rebuilt = struct { sessions: u64, swept: u64 };

pub const IndexLock = struct {
    mutex: std.Io.Mutex = .init,
    file: ?storage.File = null,
    baseline_bytes: std.atomic.Value(usize) = .init(0),

    pub fn close(lock: *IndexLock, s: storage.Storage) void {
        if (lock.file) |file| s.closeFile(file);
        lock.file = null;
    }
};

pub const Catalog = struct {
    env: *const session_mod.Env,
    lock: *IndexLock,

    pub fn put(cat: Catalog, summary: Summary) Error!void {
        try cat.append(.{ .put = summary });
        cat.env.observeCatalog(summary.id, .index_put);
    }

    pub fn del(cat: Catalog, id: []const u8, ts_ms: u64) Error!void {
        try cat.append(.{ .del = .{ .id = id, .ts_ms = ts_ms } });
        cat.env.observeCatalog(id, .index_del);
    }

    fn load(cat: Catalog, gpa: std.mem.Allocator, write_allowed: *bool) Error!Index {
        const bytes = try cat.readIndex(gpa);
        defer gpa.free(bytes);
        var index = try Index.fold(gpa, bytes);
        errdefer index.deinit();
        cat.lock.baseline_bytes.store(index.liveBytes(bytes.len), .monotonic);
        if (index.damaged_lines > 0) {
            cat.rewriteDamaged(&index) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {
                    write_allowed.* = false;
                    diag.report(cat.env.diagnostics, .{ .kind = .index_stale, .session_id = "" });
                },
            };
        }
        return index;
    }

    fn rewriteDamaged(cat: Catalog, index: *Index) Error!void {
        const lock = try cat.acquireIndexLock();
        defer cat.releaseIndexLock(lock);
        try cat.writeFresh(index);
        diag.report(cat.env.diagnostics, .{ .kind = .index_healed, .session_id = "", .count = index.damaged_lines });
        index.damaged_lines = 0;
    }

    pub fn list(cat: Catalog, gpa: std.mem.Allocator, filter: Filter, cursor: ?Cursor, limit: usize) Error!Page {
        var write_allowed = true;
        var index = try cat.load(gpa, &write_allowed);
        defer index.deinit();
        var page: Page = .{ .arena = .init(gpa), .items = &.{}, .next = null };
        errdefer page.deinit();
        const arena = page.arena.allocator();
        try cat.refreshStale(arena, &index, &write_allowed);
        const candidates = try sorted(arena, &index, filter, cursor);
        var items: std.ArrayList(Summary) = .empty;
        var i: usize = 0;
        while (i < candidates.len and items.items.len < limit) : (i += 1) {
            if (!try cat.healIfGone(candidates[i].id, &write_allowed)) continue;
            try items.append(arena, try copySummary(arena, candidates[i].*));
        }
        if (i < candidates.len and items.items.len == limit) {
            const last = items.items[items.items.len - 1];
            var next: Cursor = .{ .updated_ms = last.updated_ms, .id_len = last.id.len };
            @memcpy(next.id_buffer[0..last.id.len], last.id);
            page.next = next;
        }
        page.items = items.items;
        return page;
    }

    pub fn resolve(cat: Catalog, gpa: std.mem.Allocator, workspace: []const u8, target: Target) Error!?[]u8 {
        var write_allowed = true;
        var index = try cat.load(gpa, &write_allowed);
        defer index.deinit();
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        try cat.refreshStale(arena_state.allocator(), &index, &write_allowed);
        while (true) {
            var best: ?*const Summary = null;
            var best_key: u64 = 0;
            var it = index.entries.iterator();
            while (it.next()) |kv| {
                const entry = kv.value_ptr;
                if (entry.deleted or entry.summary.role != .root) continue;
                if (!std.mem.eql(u8, entry.summary.workspace, workspace)) continue;
                const key = switch (target) {
                    .last => entry.summary.updated_ms,
                    .last_opened => |host| entry.summary.opened_ms[@backingInt(host)],
                };
                if (key == 0 and target == .last_opened) continue;
                const better = best == null or key > best_key or
                    (key == best_key and std.mem.lessThan(u8, entry.summary.id, best.?.id));
                if (better) {
                    best = &entry.summary;
                    best_key = key;
                }
            }
            const found = best orelse return null;
            if (try cat.healIfGone(found.id, &write_allowed)) return try gpa.dupe(u8, found.id);
            index.entries.getPtr(found.id).?.deleted = true;
        }
    }

    pub fn isDeleted(cat: Catalog, gpa: std.mem.Allocator, id: []const u8) Error!bool {
        var write_allowed = true;
        var index = try cat.load(gpa, &write_allowed);
        defer index.deinit();
        return index.isDeleted(id);
    }

    pub fn rebuild(cat: Catalog, gpa: std.mem.Allocator) Error!Rebuilt {
        const env = cat.env;
        const s = env.s;
        const lock = try cat.acquireIndexLock();
        defer cat.releaseIndexLock(lock);
        const old_bytes = try cat.readIndex(gpa);
        defer gpa.free(old_bytes);
        var old = try Index.fold(gpa, old_bytes);
        defer old.deinit();

        var fresh: Index = .{ .arena = .init(gpa) };
        defer fresh.deinit();
        const arena = fresh.arena.allocator();
        var sessions: u64 = 0;
        var listing = s.list(env.root);
        while (listing.next() catch |io_err| return storage.ioFault(io_err)) |entry| {
            if (entry.kind != .directory or !schema.validId(entry.name)) continue;
            const id = try arena.dupe(u8, entry.name);
            var summary = session_mod.readSummary(env, id) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {
                    try fresh.apply(.{ .put = .{ .id = id, .role = .root, .host = .app, .workspace = "", .created_ms = 0, .updated_ms = 0, .turns = 0 } });
                    sessions += 1;
                    continue;
                },
            };
            defer summary.deinit(gpa);
            var derived = try summaryFrom(arena, &summary);
            if (old.entries.get(id)) |known| derived.opened_ms = known.summary.opened_ms;
            if (old.isDeleted(id)) continue;
            try fresh.apply(.{ .put = derived });
            sessions += 1;
        }
        if (env.isPlanted(.rebuild_resurrects)) try cat.plantedResurrect(&fresh);
        var it = old.entries.iterator();
        while (it.next()) |kv| {
            if (kv.value_ptr.deleted) try fresh.apply(.{ .del = .{ .id = try arena.dupe(u8, kv.key_ptr.*), .ts_ms = kv.value_ptr.summary.updated_ms } });
        }
        try cat.writeFresh(&fresh);
        const swept = try cat.sweep();
        if (swept > 0) diag.report(env.diagnostics, .{ .kind = .rebuild_swept, .session_id = "", .count = swept });
        env.observeCatalog("", .rebuilt);
        return .{ .sessions = sessions, .swept = swept };
    }

    fn plantedResurrect(cat: Catalog, fresh: *Index) Error!void {
        const s = cat.env.s;
        const trash = s.openDir(cat.env.root, ".trash") catch return;
        defer s.closeDir(trash);
        var listing = s.list(trash);
        while (listing.next() catch |io_err| return storage.ioFault(io_err)) |entry| {
            if (!schema.validId(entry.name)) continue;
            const id = try fresh.arena.allocator().dupe(u8, entry.name);
            try fresh.apply(.{ .put = .{ .id = id, .role = .root, .host = .app, .workspace = "/w", .created_ms = 0, .updated_ms = 0, .turns = 0 } });
        }
    }

    fn append(cat: Catalog, record: Record) Error!void {
        const env = cat.env;
        const s = env.s;
        const gpa = env.gpa;
        var line: std.ArrayList(u8) = .empty;
        defer line.deinit(gpa);
        encodeRecord(gpa, &line, record) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.TooLarge => error.Io,
        };
        const lock = try cat.acquireIndexLock();
        defer cat.releaseIndexLock(lock);
        const file = s.openFile(env.root, index_name, .read_write) catch |err| switch (err) {
            error.NotFound => s.createFile(env.root, index_name) catch |io_err| return storage.ioFault(io_err),
            else => |io_err| return storage.ioFault(io_err),
        };
        defer s.closeDerived(file);
        const len = s.length(file) catch |io_err| return storage.ioFault(io_err);
        const end = log_mod.lastLineEnd(s, file, len) catch |io_err| return storage.ioFault(io_err);
        if (end != len) s.setLength(file, end) catch |io_err| return storage.ioFault(io_err);
        s.writeAt(file, line.items, end) catch |io_err| return storage.ioFault(io_err);
        const size = end + line.items.len;
        if (size <= env.options.index_compact_bytes or size <= 2 * cat.lock.baseline_bytes.load(.monotonic)) return;
        const bytes = try cat.readIndex(gpa);
        defer gpa.free(bytes);
        var index = try Index.fold(gpa, bytes);
        defer index.deinit();
        if (bytes.len >= 2 * index.liveBytes(bytes.len)) try cat.writeFresh(&index) else cat.lock.baseline_bytes.store(bytes.len, .monotonic);
    }

    fn writeFresh(cat: Catalog, index: *const Index) Error!void {
        const env = cat.env;
        const s = env.s;
        const gpa = env.gpa;
        var bytes: std.ArrayList(u8) = .empty;
        defer bytes.deinit(gpa);
        var it = index.entries.iterator();
        while (it.next()) |kv| {
            const entry = kv.value_ptr;
            const record: Record = if (entry.deleted)
                .{ .del = .{ .id = entry.summary.id, .ts_ms = entry.summary.updated_ms } }
            else
                .{ .put = entry.summary };
            encodeRecord(gpa, &bytes, record) catch |err| return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                error.TooLarge => error.Io,
            };
        }
        s.deleteFile(env.root, index_tmp_name) catch |err| switch (err) {
            error.NotFound => {},
            else => |io_err| return storage.ioFault(io_err),
        };
        const file = s.createFile(env.root, index_tmp_name) catch |io_err| return storage.ioFault(io_err);
        defer s.closeFile(file);
        if (bytes.items.len > 0) s.writeAt(file, bytes.items, 0) catch |io_err| return storage.ioFault(io_err);
        s.sync(file) catch |io_err| return storage.ioFault(io_err);
        s.rename(env.root, index_tmp_name, env.root, index_name) catch |io_err| return storage.ioFault(io_err);
        cat.lock.baseline_bytes.store(bytes.items.len, .monotonic);
        s.syncDir(env.root) catch |io_err| return storage.ioFault(io_err);
    }

    fn readIndex(cat: Catalog, gpa: std.mem.Allocator) Error![]u8 {
        const s = cat.env.s;
        const file = s.openFile(cat.env.root, index_name, .read_only) catch |err| return switch (err) {
            error.NotFound => try gpa.alloc(u8, 0),
            else => |io_err| storage.ioFault(io_err),
        };
        defer s.closeFile(file);
        const len = s.length(file) catch |io_err| return storage.ioFault(io_err);
        var bytes: std.ArrayList(u8) = .empty;
        errdefer bytes.deinit(gpa);
        try bytes.resize(gpa, @intCast(len));
        const n = s.readAt(file, bytes.items, 0) catch |io_err| return storage.ioFault(io_err);
        bytes.shrinkRetainingCapacity(n);
        return bytes.toOwnedSlice(gpa);
    }

    fn acquireIndexLock(cat: Catalog) Error!storage.File {
        const env = cat.env;
        const s = env.s;
        cat.lock.mutex.lockUncancelable(s.io);
        errdefer cat.lock.mutex.unlock(s.io);
        const file = cat.lock.file orelse blk: {
            const opened_file = s.openFile(env.root, lock_name, .read_write) catch |err| switch (err) {
                error.NotFound => s.createFile(env.root, lock_name) catch |create_err| switch (create_err) {
                    error.AlreadyExists => s.openFile(env.root, lock_name, .read_write) catch |io_err| return storage.ioFault(io_err),
                    else => |io_err| return storage.ioFault(io_err),
                },
                else => |io_err| return storage.ioFault(io_err),
            };
            cat.lock.file = opened_file;
            break :blk opened_file;
        };
        const wait: lock_wait.Wait = .{ .budget_ms = env.options.lock_wait_ms, .retry_ms = index_lock_retry_ms };
        const started = std.Io.Timestamp.now(s.io, .awake);
        var sleeps: u64 = 0;
        while (!(s.tryLock(file) catch |io_err| return storage.ioFault(io_err))) : (sleeps += 1) {
            const elapsed_ms = lock_wait.elapsedMs(started, std.Io.Timestamp.now(s.io, .awake));
            switch (lock_wait.afterFailedTry(wait, elapsed_ms, sleeps)) {
                .give_up => return error.Busy,
                .sleep_ms => |ms| s.io.sleep(.fromMilliseconds(@intCast(ms)), .awake) catch return error.Busy,
            }
        }
        return file;
    }

    fn releaseIndexLock(cat: Catalog, file: storage.File) void {
        cat.env.s.unlock(file);
        cat.lock.mutex.unlock(cat.env.s.io);
    }

    fn refreshStale(cat: Catalog, arena: std.mem.Allocator, index: *Index, write_allowed: *bool) error{OutOfMemory}!void {
        var stale: std.ArrayList([]const u8) = .empty;
        var it = index.entries.iterator();
        while (it.next()) |kv| {
            const entry = kv.value_ptr;
            if (entry.deleted or entry.summary.role != .root) continue;
            const stamp = cat.logStamp(entry.summary.id) orelse continue;
            if (stamp.same(entry.summary.log)) continue;
            try stale.append(arena, kv.key_ptr.*);
        }
        for (stale.items) |id| {
            const before = index.entries.getPtr(id) orelse continue;
            var summary = session_mod.readSummary(cat.env, id) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => continue,
            };
            defer summary.deinit(cat.env.gpa);
            var fixed = summaryFrom(arena, &summary) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
            };
            fixed.opened_ms = before.summary.opened_ms;
            try index.apply(.{ .put = fixed });
            if (!write_allowed.*) {
                diag.report(cat.env.diagnostics, .{ .kind = .index_stale, .session_id = id });
                continue;
            }
            cat.put(fixed) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {
                    write_allowed.* = false;
                    diag.report(cat.env.diagnostics, .{ .kind = .index_stale, .session_id = id });
                },
            };
        }
    }

    fn logStamp(cat: Catalog, id: []const u8) ?session_mod.LogStamp {
        if (!schema.validId(id)) return null;
        const s = cat.env.s;
        const dir = s.openDir(cat.env.root, id) catch |err| switch (err) {
            error.NotFound => return null,
            else => {
                diag.report(cat.env.diagnostics, .{ .kind = .index_unreadable, .session_id = id });
                return null;
            },
        };
        defer s.closeDir(dir);
        const st = s.stat(dir, "log.jsonl") catch |err| switch (err) {
            error.NotFound => return null,
            else => {
                diag.report(cat.env.diagnostics, .{ .kind = .index_unreadable, .session_id = id });
                return null;
            },
        };
        if (st.kind != .file) return null;
        return .{ .len = st.size, .mtime_ms = std.math.cast(u64, st.mtime_ms) orelse 0 };
    }

    fn healIfGone(cat: Catalog, id: []const u8, write_allowed: *bool) Error!bool {
        const s = cat.env.s;
        const present = if (s.stat(cat.env.root, id)) |st| st.kind == .directory else |err| switch (err) {
            error.NotFound => false,
            else => |io_err| return storage.ioFault(io_err),
        };
        if (present) return true;
        if (!write_allowed.*) {
            diag.report(cat.env.diagnostics, .{ .kind = .index_stale, .session_id = id });
            return false;
        }
        cat.del(id, nowMs(cat.env)) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                write_allowed.* = false;
                diag.report(cat.env.diagnostics, .{ .kind = .index_stale, .session_id = id });
                return false;
            },
        };
        diag.report(cat.env.diagnostics, .{ .kind = .index_healed, .session_id = id, .count = 1 });
        cat.env.observeCatalog(id, .healed);
        return false;
    }

    fn sorted(arena: std.mem.Allocator, index: *const Index, filter: Filter, cursor: ?Cursor) error{OutOfMemory}![]const *const Summary {
        var out: std.ArrayList(*const Summary) = .empty;
        for (index.entries.values()) |*entry| {
            if (entry.deleted or entry.summary.role != .root) continue;
            switch (filter) {
                .all => {},
                .workspace => |w| if (!std.mem.eql(u8, entry.summary.workspace, w)) continue,
            }
            if (cursor) |c| if (!isAfter(entry.summary, c)) continue;
            try out.append(arena, &entry.summary);
        }
        std.mem.sortUnstable(*const Summary, out.items, {}, newerFirst);
        return out.items;
    }

    fn sweep(cat: Catalog) Error!u64 {
        const env = cat.env;
        const s = env.s;
        var swept: u64 = 0;
        const now = std.math.cast(i64, nowMs(env)) orelse std.math.maxInt(i64);
        for ([_][]const u8{ ".trash", ".tmp" }) |folder| {
            const dir = s.openDir(env.root, folder) catch |err| switch (err) {
                error.NotFound => continue,
                else => |io_err| return storage.ioFault(io_err),
            };
            defer s.closeDir(dir);
            var names: std.ArrayList([]u8) = .empty;
            defer {
                for (names.items) |n| env.gpa.free(n);
                names.deinit(env.gpa);
            }
            var listing = s.list(dir);
            while (listing.next() catch |io_err| return storage.ioFault(io_err)) |entry| {
                try names.append(env.gpa, try env.gpa.dupe(u8, entry.name));
            }
            for (names.items) |name| {
                if (!schema.validId(name)) continue;
                if (std.mem.eql(u8, folder, ".tmp")) {
                    const st = s.stat(dir, name) catch continue;
                    if (now - st.mtime_ms < sweep_after_ms) continue;
                }
                s.deleteTree(dir, name) catch |io_err| return storage.ioFault(io_err);
                swept += 1;
            }
        }
        return swept;
    }
};

fn nowMs(env: *const session_mod.Env) u64 {
    return std.math.cast(u64, std.Io.Timestamp.now(env.s.io, .real).toMilliseconds()) orelse 0;
}

fn newerFirst(_: void, a: *const Summary, b: *const Summary) bool {
    if (a.updated_ms != b.updated_ms) return a.updated_ms > b.updated_ms;
    return std.mem.lessThan(u8, a.id, b.id);
}

fn isAfter(s: Summary, c: Cursor) bool {
    if (s.updated_ms != c.updated_ms) return s.updated_ms < c.updated_ms;
    return std.mem.lessThan(u8, c.id(), s.id);
}

fn copySummary(arena: std.mem.Allocator, s: Summary) error{OutOfMemory}!Summary {
    var copy = s;
    copy.id = try arena.dupe(u8, s.id);
    copy.workspace = try arena.dupe(u8, s.workspace);
    if (s.title) |t| copy.title = try arena.dupe(u8, t);
    if (s.language) |l| copy.language = try arena.dupe(u8, l);
    if (s.parent) |p| copy.parent = try arena.dupe(u8, p);
    return copy;
}

fn summaryFrom(arena: std.mem.Allocator, summary: *const session_mod.Summary) error{OutOfMemory}!Summary {
    const identity = &summary.identity;
    const state = &summary.state;
    const workspace = if (state.workspace) |raw|
        (try schema.jsonText(arena, raw)) orelse identity.workspace
    else
        identity.workspace;
    return .{
        .id = try arena.dupe(u8, identity.id),
        .role = identity.role,
        .host = identity.host,
        .workspace = try arena.dupe(u8, workspace),
        .title = if (state.title) |t| try arena.dupe(u8, t) else null,
        .language = if (state.language) |l| try arena.dupe(u8, l) else null,
        .parent = if (identity.parent) |p| try arena.dupe(u8, p) else null,
        .created_ms = summary.created_ms,
        .updated_ms = summary.updated_ms,
        .turns = state.committed + state.interrupted,
        .log = summary.log,
    };
}

const testing = std.testing;
const testing_allocator = @import("testing_allocator.zig");

fn sample(id: []const u8, updated: u64) Summary {
    return .{ .id = id, .role = .root, .host = .app, .workspace = "/w", .created_ms = 1, .updated_ms = updated, .turns = 2 };
}

test "records round trip" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var out: std.ArrayList(u8) = .empty;
    var summary = sample("abc", 7);
    summary.title = "\"a \\\"title\\\"\"";
    summary.parent = "p";
    summary.opened_ms[@backingInt(schema.Host.ask)] = 9;
    try encodeRecord(arena.allocator(), &out, .{ .put = summary });
    try encodeRecord(arena.allocator(), &out, .{ .opened = .{ .id = "abc", .host = .acp, .ts_ms = 10 } });
    try encodeRecord(arena.allocator(), &out, .{ .del = .{ .id = "abc", .ts_ms = 11 } });
    var lines = std.mem.splitScalar(u8, out.items, '\n');
    const put = (try decodeRecord(arena.allocator(), try std.mem.concat(arena.allocator(), u8, &.{ lines.next().?, "\n" }))).?.put;
    try testing.expectEqualStrings("\"a \\\"title\\\"\"", put.title.?);
    try testing.expectEqual(@as(u64, 9), put.opened_ms[@backingInt(schema.Host.ask)]);
    const opened = (try decodeRecord(arena.allocator(), try std.mem.concat(arena.allocator(), u8, &.{ lines.next().?, "\n" }))).?.opened;
    try testing.expectEqual(schema.Host.acp, opened.host);
    const del = (try decodeRecord(arena.allocator(), try std.mem.concat(arena.allocator(), u8, &.{ lines.next().?, "\n" }))).?.del;
    try testing.expectEqual(@as(u64, 11), del.ts_ms);
}

test "a put names the rule of its time, and one that names no rule or another is re-read (D110)" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var summary = sample("abc", 7);
    summary.log = .{ .len = 40, .mtime_ms = 9 };
    var out: std.ArrayList(u8) = .empty;
    try encodeRecord(a, &out, .{ .put = summary });
    try testing.expect(std.mem.find(u8, out.items, "\"updated_key\":\"message\"") != null);
    const written = (try decodeRecord(a, out.items)).?.put;
    try testing.expectEqual(@as(u64, 40), written.log.len);
    try testing.expectEqual(@as(u64, 9), written.log.mtime_ms);

    const prefix = "{\"op\":\"put\",\"id\":\"abc\",\"role\":\"root\",\"host\":\"app\",\"workspace\":\"/w\",\"created\":1,\"updated\":7,\"turns\":2,\"opened\":[0,0,0,0,0],\"log\":40,\"log_mtime\":9";
    for ([_][]const u8{ "", ",\"updated_key\":\"activity\"" }) |rule| {
        var older: std.ArrayList(u8) = .empty;
        try log_mod.appendFramed(a, &older, try std.mem.concat(a, u8, &.{ prefix, rule }));
        const put = (try decodeRecord(a, older.items)).?.put;
        try testing.expectEqual(@as(u64, 7), put.updated_ms);
        try testing.expect(!put.log.same(.{ .len = 40, .mtime_ms = 9 }));
    }
}

test "the fold keeps the newest put, merges open times, and a tombstone is final" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var out: std.ArrayList(u8) = .empty;
    const a = arena.allocator();
    try encodeRecord(a, &out, .{ .put = sample("s1", 1) });
    try encodeRecord(a, &out, .{ .opened = .{ .id = "s1", .host = .app, .ts_ms = 5 } });
    var newer = sample("s1", 3);
    newer.turns = 4;
    try encodeRecord(a, &out, .{ .put = newer });
    try encodeRecord(a, &out, .{ .put = sample("s2", 2) });
    try encodeRecord(a, &out, .{ .del = .{ .id = "s2", .ts_ms = 4 } });
    try encodeRecord(a, &out, .{ .put = sample("s2", 9) });
    try out.appendSlice(a, "{\"op\":\"put\",\"id\":\"torn");
    var index = try Index.fold(testing.allocator, out.items);
    defer index.deinit();
    try testing.expectEqual(@as(u64, 0), index.damaged_lines);
    const s1 = index.entries.get("s1").?.summary;
    try testing.expectEqual(@as(u64, 4), s1.turns);
    try testing.expectEqual(@as(u64, 5), s1.opened_ms[@backingInt(schema.Host.app)]);
    try testing.expect(index.isDeleted("s2"));

    out.items[20] ^= 1;
    var damaged = try Index.fold(testing.allocator, out.items);
    defer damaged.deinit();
    try testing.expectEqual(@as(u64, 1), damaged.damaged_lines);
}

test "open times decode without a second parse as written, and any other spelling as JSON" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqual([host_count]u64{ 1791248460854, 0, 7, 0, 0 }, plainTimes("[1791248460854,0,7,0,0]").?);
    for ([_][]const u8{ "[1,0,0,0]", "[1,0,0,0,0,0]", "[01,0,0,0,0]", "[1, 0,0,0,0]", "[-1,0,0,0,0]", "[1,0,0,0,]", "[]", "1" }) |raw| {
        try testing.expect(plainTimes(raw) == null);
    }
    var out: std.ArrayList(u8) = .empty;
    try log_mod.appendFramed(a, &out, "{\"op\":\"put\",\"id\":\"s1\",\"role\":\"root\",\"host\":\"app\",\"workspace\":\"/w\",\"created\":1,\"updated\":2,\"turns\":1,\"opened\":[3, 0, 0, 0, 9]");
    const put = (try decodeRecord(a, out.items)).?.put;
    try testing.expectEqual([host_count]u64{ 3, 0, 0, 0, 9 }, put.opened_ms);
}

test "decodeRecord reports running out of memory, never an unreadable line" {
    const payloads = [_][]const u8{
        "{\"op\":\"p\\u0075t\",\"id\":\"\\u0061bc\",\"role\":\"r\\u006fot\",\"host\":\"\\u0061pp\",\"workspace\":\"\\u002fw\",\"parent\":\"\\u0070\",\"created\":1,\"updated\":2,\"turns\":1,\"opened\":[3, 0, 0, 0, 9]",
        "{\"op\":\"\\u006fpened\",\"id\":\"\\u0061bc\",\"host\":\"\\u0061cp\",\"ts\":10",
        "{\"op\":\"d\\u0065l\",\"id\":\"\\u0061bc\",\"ts\":11",
    };
    const Case = struct {
        fn run(arena: std.mem.Allocator, line: []const u8) !void {
            const record = (try decodeRecord(arena, line)) orelse return error.TestUnexpectedResult;
            switch (record) {
                .put => |put| {
                    try testing.expectEqualStrings("abc", put.id);
                    try testing.expectEqualStrings("/w", put.workspace);
                    try testing.expectEqualStrings("p", put.parent.?);
                },
                .opened => |opened| try testing.expectEqual(schema.Host.acp, opened.host),
                .del => |del| try testing.expectEqual(@as(u64, 11), del.ts_ms),
            }
        }
    };
    var arena = std.heap.ArenaAllocator.init(testing_allocator.no_resize);
    defer arena.deinit();
    for (payloads) |payload| {
        var line: std.ArrayList(u8) = .empty;
        try log_mod.appendFramed(arena.allocator(), &line, payload);
        try testing_allocator.expectOutOfMemoryNotLost(arena.allocator(), Case.run, .{line.items});
    }
}

test "summaryFrom reports running out of memory while it reads the set workspace" {
    var id = "abc".*;
    var created_in = "/w".*;
    var set_workspace = "\"\\u002fset\"".*;
    const summary: session_mod.Summary = .{
        .identity = .{ .id = &id, .workspace = &created_in, .role = .root, .host = .app },
        .state = .{ .workspace = &set_workspace },
        .created_ms = 1,
        .updated_ms = 2,
    };
    const Case = struct {
        fn run(arena: std.mem.Allocator, from: *const session_mod.Summary) !void {
            const got = try summaryFrom(arena, from);
            try testing.expectEqualStrings("/set", got.workspace);
        }
    };
    var arena = std.heap.ArenaAllocator.init(testing_allocator.no_resize);
    defer arena.deinit();
    try testing_allocator.expectOutOfMemoryNotLost(arena.allocator(), Case.run, .{&summary});
}

test "the live size is the share of folded lines still the newest of their id" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var out: std.ArrayList(u8) = .empty;
    for (0..3) |_| try encodeRecord(a, &out, .{ .put = sample("s1", 1) });
    try encodeRecord(a, &out, .{ .put = sample("s2", 1) });
    var index = try Index.fold(testing.allocator, out.items);
    defer index.deinit();
    try testing.expectEqual(@as(u64, 4), index.lines);
    try testing.expectEqual(out.items.len / 2, index.liveBytes(out.items.len));
    var empty = try Index.fold(testing.allocator, "");
    defer empty.deinit();
    try testing.expectEqual(@as(usize, 0), empty.liveBytes(0));
}

const index_record_buffer_bytes = 512;

fn fuzzRecord(_: void, smith: *testing.Smith) anyerror!void {
    var buffer: [index_record_buffer_bytes]u8 = undefined;
    const len = smith.slice(&buffer);
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const raw = buffer[0..len];
    try checkRecord(a, raw);
    const payload = std.mem.trimEnd(u8, raw, schema.json_space);
    const body = if (payload.len > 0 and payload[payload.len - 1] == '}')
        payload[0 .. payload.len - 1]
    else
        payload;
    if (body.len > 0 and body[0] == '{') {
        var framed: std.ArrayList(u8) = .empty;
        defer framed.deinit(a);
        try log_mod.appendFramed(a, &framed, body);
        try checkRecord(a, framed.items);
    }
}

fn checkRecord(a: std.mem.Allocator, bytes: []const u8) !void {
    const record = (try decodeRecord(a, bytes)) orelse return;
    const id = switch (record) {
        .put => |summary| summary.id,
        .opened => |opened| opened.id,
        .del => |deleted| deleted.id,
    };
    try testing.expect(schema.validId(id));
    var reencoded: std.ArrayList(u8) = .empty;
    defer reencoded.deinit(a);
    try encodeRecord(a, &reencoded, record);
    const again = (try decodeRecord(a, reencoded.items)).?;
    const again_id = switch (again) {
        .put => |summary| summary.id,
        .opened => |opened| opened.id,
        .del => |deleted| deleted.id,
    };
    try testing.expectEqualStrings(id, again_id);
}

test "an index line with a malformed stamp is dropped, not read as unstamped (D107)" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    for ([_][]const u8{
        ",\"log\":\"x\",\"log_mtime\":1",
        ",\"log\":1,\"log_mtime\":\"y\"",
        ",\"log\":1,\"log_mtime\":\"\"",
        ",\"log\":1",
        ",\"log\":-1,\"log_mtime\":1",
        ",\"log_mtime\":1",
        ",\"log\":1,\"log_mtime\":1.5",
    }) |stamp| {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(a);
        const payload = try std.mem.concat(a, u8, &.{
            "{\"op\":\"put\",\"id\":\"abc\",\"role\":\"root\",\"host\":\"app\",\"workspace\":\"/w\",\"created\":1,\"updated\":2,\"turns\":1,\"opened\":[0,0,0,0,0]",
            stamp,
        });
        try log_mod.appendFramed(a, &out, payload);
        if ((try decodeRecord(a, out.items)) != null) {
            std.debug.print("accepted a malformed stamp: {s}\n", .{stamp});
            return error.TestUnexpectedResult;
        }
    }
    var good: std.ArrayList(u8) = .empty;
    defer good.deinit(a);
    try log_mod.appendFramed(a, &good, "{\"op\":\"put\",\"id\":\"abc\",\"role\":\"root\",\"host\":\"app\",\"workspace\":\"/w\",\"created\":1,\"updated\":2,\"turns\":1,\"opened\":[0,0,0,0,0],\"log\":7,\"log_mtime\":9,\"updated_key\":\"message\"");
    const parsed = (try decodeRecord(a, good.items)).?;
    try testing.expectEqual(@as(u64, 7), parsed.put.log.len);
    try testing.expectEqual(@as(u64, 9), parsed.put.log.mtime_ms);
}

test "an index record decodes or is refused on fuzzed bytes" {
    try testing.fuzz({}, fuzzRecord, .{ .corpus = &(.{""} ++ @import("build_options").fuzz_corpus_index_record.*) });
}

test "every saved input of the index_record fuzz target starts with the length of the bytes it holds, within its buffer" {
    try testing_corpus.expectSavedSlicesWithin(@import("build_options").fuzz_corpus_index_record, index_record_buffer_bytes);
}

const catalog_model_tests = struct {
    const api = @import("api.zig");
    const catalog_mod = @import("catalog.zig");
    const trace = @import("trace.zig");
    const Fault = @import("storage_fault.zig").Fault;

    const gpa = testing.allocator;
    const io = testing.io;
    const Io = std.Io;

    const CatTracer = struct {
        trace: trace.Trace,
        root: Io.Dir,
        fault: *Fault,
        ids: [3]?[]u8 = .{ null, null, null },
        published: [3]bool = .{ false, false, false },
        pending: [3][]const u8 = .{ "none", "none", "none" },
        ever_deleted: [3]bool = .{ false, false, false },
        kill_after: ?struct { what: enum { published, trashed }, id: []const u8 } = null,

        const labels = [3][]const u8{ "s1", "s2", "s3" };

        fn deinit(t: *CatTracer) void {
            for (t.ids) |maybe| if (maybe) |id| gpa.free(id);
        }

        fn slot(t: *CatTracer, id: []const u8) usize {
            for (t.ids, 0..) |maybe, i| {
                if (maybe) |known| if (std.mem.eql(u8, known, id)) return i;
            }
            for (&t.ids, 0..) |*maybe, i| if (maybe.* == null) {
                maybe.* = gpa.dupe(u8, id) catch @panic("oom");
                return i;
            };
            @panic("more than three traced sessions");
        }

        fn observer(t: *CatTracer) session_mod.Observer {
            return .{ .context = t, .notify = notify };
        }

        fn catalogObserver(t: *CatTracer) session_mod.CatalogObserver {
            return .{ .context = t, .notify = notifyCatalog };
        }

        fn notify(context: *anyopaque, session: *session_mod.Session, what: session_mod.Observed) void {
            const t: *CatTracer = @ptrCast(@alignCast(context));
            if (what != .published) return;
            const i = t.slot(session.id());
            t.published[i] = true;
            t.pending[i] = "put";
            t.emit("Publish", labels[i]);
            t.maybeKill(.published, session.id());
        }

        fn notifyCatalog(context: *anyopaque, id: []const u8, what: session_mod.CatalogStep) void {
            const t: *CatTracer = @ptrCast(@alignCast(context));
            if (what == .rebuilt) {
                t.pending = .{ "none", "none", "none" };
                t.emit("Rebuild", null);
                return;
            }
            const i = t.slot(id);
            switch (what) {
                .index_put => if (std.mem.eql(u8, t.pending[i], "put")) {
                    t.pending[i] = "none";
                    t.emit("IndexPut", labels[i]);
                },
                .index_del => if (std.mem.eql(u8, t.pending[i], "del")) {
                    t.pending[i] = "none";
                    t.emit("IndexDel", labels[i]);
                },
                .trashed => {
                    t.pending[i] = "del";
                    t.ever_deleted[i] = true;
                    t.emit("Trash", labels[i]);
                    t.maybeKill(.trashed, id);
                },
                .purged => t.emit("Purge", labels[i]),
                .healed => t.emit("Heal", labels[i]),
                .rebuilt => unreachable,
            }
        }

        fn maybeKill(t: *CatTracer, what: @TypeOf(t.kill_after.?.what), id: []const u8) void {
            const k = t.kill_after orelse return;
            if (k.what == what and std.mem.eql(u8, k.id, id)) t.fault.kill();
        }

        fn crash(t: *CatTracer) void {
            t.pending = .{ "none", "none", "none" };
            t.emit("Crash", null);
            t.kill_after = null;
            t.fault.restart();
        }

        fn dirOf(t: *CatTracer, i: usize) []const u8 {
            const id = t.ids[i] orelse return "none";
            var path: [300]u8 = undefined;
            if (exists(t.root, id)) return "live";
            if (exists(t.root, std.mem.print(&path, ".trash/{s}", .{id}) catch return "none")) return "trash";
            return if (t.published[i]) "gone" else "none";
        }

        const IndexLine = struct { id: []const u8, op: []const u8 };

        fn indexOf(t: *CatTracer, arena: std.mem.Allocator) ![]IndexLine {
            var out: std.ArrayList(IndexLine) = .empty;
            const bytes = t.root.readFileAlloc(io, "index.jsonl", gpa, .limited(8 << 20)) catch return out.items;
            defer gpa.free(bytes);
            var last_op: [3][]const u8 = .{ "none", "none", "none" };
            var at: usize = 0;
            while (std.mem.findScalarPos(u8, bytes, at, '\n')) |nl| : (at = nl + 1) {
                const record = (try catalog_mod.decodeRecord(arena, bytes[at .. nl + 1])) orelse continue;
                const id, const op = switch (record) {
                    .put => |p| .{ p.id, "put" },
                    .del => |d| .{ d.id, "del" },
                    .opened => continue,
                };
                const i = t.slot(id);
                if (std.mem.eql(u8, op, "put") and std.mem.eql(u8, last_op[i], "put")) continue;
                last_op[i] = op;
                try out.append(arena, .{ .id = labels[i], .op = op });
            }
            return out.items;
        }

        fn emit(t: *CatTracer, event: []const u8, s: ?[]const u8) void {
            var arena_state = std.heap.ArenaAllocator.init(gpa);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            const index = t.indexOf(arena) catch return;
            const Names = struct { s1: []const u8, s2: []const u8, s3: []const u8 };
            var deleted: std.ArrayList([]const u8) = .empty;
            for (t.ever_deleted, labels) |d, label| if (d) deleted.append(arena, label) catch return;
            const Set = struct { @"$set": []const []const u8 };
            const dir: Names = .{ .s1 = t.dirOf(0), .s2 = t.dirOf(1), .s3 = t.dirOf(2) };
            const pending: Names = .{ .s1 = t.pending[0], .s2 = t.pending[1], .s3 = t.pending[2] };
            const ever: Set = .{ .@"$set" = deleted.items };
            if (s) |label| {
                t.trace.write(.{ .event = event, .s = label, .dir = dir, .index = index, .pending = pending, .everDeleted = ever });
            } else {
                t.trace.write(.{ .event = event, .dir = dir, .index = index, .pending = pending, .everDeleted = ever });
            }
        }
    };

    fn exists(root: Io.Dir, path: []const u8) bool {
        _ = root.statFile(io, path, .{ .follow_symlinks = false }) catch return false;
        return true;
    }

    fn publish(m: *api.Manager) ![]u8 {
        const s = try m.openNew(.{ .workspace = "/w", .host = .app });
        _ = try s.append(&.{ .turn_started, .turn_committed });
        const id = try gpa.dupe(u8, s.id());
        s.release();
        return id;
    }

    fn listCount(m: *api.Manager) !usize {
        var page = try m.list(gpa, .all, null, 10);
        defer page.deinit();
        return page.items.len;
    }

    fn listedFacts(m: *api.Manager, id: []const u8) !?struct { updated: u64, turns: u64 } {
        var page = try m.list(gpa, .all, null, 10);
        defer page.deinit();
        for (page.items) |item| {
            if (std.mem.eql(u8, item.id, id)) return .{ .updated = item.updated_ms, .turns = item.turns };
        }
        return null;
    }

    fn indexLineCount(tmp: *testing.TmpDir) !usize {
        const bytes = try tmp.dir.readFileAlloc(io, "sessions/v2/index.jsonl", gpa, .limited(1 << 20));
        defer gpa.free(bytes);
        return std.mem.count(u8, bytes, "\n");
    }

    test "an index line whose id is not a session id is dropped, and a listing survives it (D107)" {
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        for ([_][]const u8{ "../outside", "a/b", "", ".", "with space" }) |bad| {
            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(a);
            var payload: std.ArrayList(u8) = .empty;
            defer payload.deinit(a);
            try payload.appendSlice(a, "{\"op\":\"put\",\"id\":");
            try schema.appendJsonString(a, &payload, bad);
            try payload.appendSlice(a, ",\"role\":\"root\",\"host\":\"app\",\"workspace\":\"/w\",\"created\":1,\"updated\":2,\"turns\":1,\"opened\":[0,0,0,0,0]}");
            try log_mod.appendFramed(a, &out, payload.items[0 .. payload.items.len - 1]);
            try testing.expect((try decodeRecord(a, out.items)) == null);
        }
        var good: std.ArrayList(u8) = .empty;
        defer good.deinit(a);
        try log_mod.appendFramed(a, &good, "{\"op\":\"put\",\"id\":\"abc\",\"role\":\"root\",\"host\":\"app\",\"workspace\":\"/w\",\"created\":1,\"updated\":2,\"turns\":1,\"opened\":[0,0,0,0,0]");
        try testing.expect((try decodeRecord(a, good.items)) != null);
    }

    test "a listing heals an index line that names a folder outside the store (D107)" {
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        defer gpa.free(base);
        const root_path = try std.Io.Dir.path.join(gpa, &.{ base, "sessions", "v2" });
        defer gpa.free(root_path);
        try tmp.dir.createDirPath(io, "sessions/v2");
        const m = try api.Manager.init(gpa, io, .{ .root = root_path, .lock_wait_ms = 50 });
        defer m.deinit();
        const id = try publish(m);
        defer gpa.free(id);

        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(gpa);
        try log_mod.appendFramed(gpa, &out, "{\"op\":\"put\",\"id\":\"../../../etc\",\"role\":\"root\",\"host\":\"app\",\"workspace\":\"/w\",\"created\":1,\"updated\":2,\"turns\":9,\"opened\":[0,0,0,0,0]");
        try tmp.dir.writeFile(io, .{ .sub_path = "sessions/v2/index.jsonl", .data = out.items });

        var page = try m.list(gpa, .all, null, 10);
        defer page.deinit();
        try testing.expectEqual(@as(usize, 0), page.items.len);
    }

    test "a listing returns its answer when the index cannot be written (D107)" {
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        defer gpa.free(base);
        const root_path = try std.Io.Dir.path.join(gpa, &.{ base, "sessions", "v2" });
        defer gpa.free(root_path);
        try tmp.dir.createDirPath(io, "sessions/v2");
        var fault = Fault.init(gpa, io, 1);
        defer fault.deinit();
        const m = try api.Manager.init(gpa, io, .{ .root = root_path, .lock_wait_ms = 50 });
        defer m.deinit();
        m.setFault(&fault);
        const id = try publish(m);
        defer gpa.free(id);
        const truth = (try listedFacts(m, id)).?;

        var stale: std.ArrayList(u8) = .empty;
        defer stale.deinit(gpa);
        const line = try gpa.print(
            "{{\"op\":\"put\",\"id\":\"{s}\",\"role\":\"root\",\"host\":\"app\",\"workspace\":\"/w\",\"created\":{d},\"updated\":{d},\"turns\":0,\"opened\":[0,0,0,0,0],\"log\":1,\"log_mtime\":1",
            .{ id, truth.updated, truth.updated },
        );
        defer gpa.free(line);
        try log_mod.appendFramed(gpa, &stale, line);
        try tmp.dir.writeFile(io, .{ .sub_path = "sessions/v2/index.jsonl", .data = stale.items });

        fault.next_write = .{ .keep = 0, .then = .fail };
        var page = try m.list(gpa, .all, null, 10);
        defer page.deinit();
        try testing.expectEqual(@as(usize, 1), page.items.len);
        try testing.expectEqualStrings(id, page.items[0].id);
        try testing.expectEqual(truth.updated, page.items[0].updated_ms);
        try testing.expectEqual(truth.turns, page.items[0].turns);
        const after = try tmp.dir.readFileAlloc(io, "sessions/v2/index.jsonl", gpa, .limited(1 << 20));
        defer gpa.free(after);
        try testing.expectEqualStrings(stale.items, after);
    }

    fn writeStaleEntries(tmp: *testing.TmpDir, ids: []const []const u8, updated: u64) !std.ArrayList(u8) {
        var out: std.ArrayList(u8) = .empty;
        for (ids) |id| {
            const line = try gpa.print(
                "{{\"op\":\"put\",\"id\":\"{s}\",\"role\":\"root\",\"host\":\"app\",\"workspace\":\"/w\",\"created\":{d},\"updated\":{d},\"turns\":0,\"opened\":[0,0,0,0,0],\"log\":1,\"log_mtime\":1",
                .{ id, updated, updated },
            );
            defer gpa.free(line);
            try log_mod.appendFramed(gpa, &out, line);
        }
        try tmp.dir.writeFile(io, .{ .sub_path = "sessions/v2/index.jsonl", .data = out.items });
        return out;
    }

    test "a listing that cannot write the index tries once, not once per entry (D107, R2.3)" {
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        defer gpa.free(base);
        const root_path = try std.Io.Dir.path.join(gpa, &.{ base, "sessions", "v2" });
        defer gpa.free(root_path);
        try tmp.dir.createDirPath(io, "sessions/v2");
        var fault = Fault.init(gpa, io, 1);
        defer fault.deinit();
        const m = try api.Manager.init(gpa, io, .{ .root = root_path, .lock_wait_ms = 50 });
        defer m.deinit();
        m.setFault(&fault);

        var ids: [3][]u8 = undefined;
        for (&ids) |*id| id.* = try publish(m);
        defer for (ids) |id| gpa.free(id);
        const truth = try listedFacts(m, ids[0]);
        const owned: []const []const u8 = &.{ ids[0], ids[1], ids[2] };
        var stale = try writeStaleEntries(&tmp, owned, truth.?.updated);
        defer stale.deinit(gpa);

        fault.next_write = .{ .keep = 0, .then = .fail };
        var page = try m.list(gpa, .all, null, 10);
        defer page.deinit();
        try testing.expectEqual(@as(usize, 3), page.items.len);
        for (ids) |id| {
            var seen: usize = 0;
            for (page.items) |item| if (std.mem.eql(u8, item.id, id)) {
                seen += 1;
                try testing.expectEqual(truth.?.turns, item.turns);
            };
            try testing.expectEqual(@as(usize, 1), seen);
        }
        const after = try tmp.dir.readFileAlloc(io, "sessions/v2/index.jsonl", gpa, .limited(1 << 20));
        defer gpa.free(after);
        try testing.expectEqualStrings(stale.items, after);
    }

    test "a listing with several gone folders waits out the store once (D107, R2.3)" {
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        defer gpa.free(base);
        const root_path = try std.Io.Dir.path.join(gpa, &.{ base, "sessions", "v2" });
        defer gpa.free(root_path);
        try tmp.dir.createDirPath(io, "sessions/v2");
        var fault = Fault.init(gpa, io, 1);
        defer fault.deinit();
        const m = try api.Manager.init(gpa, io, .{ .root = root_path, .lock_wait_ms = 50 });
        defer m.deinit();
        m.setFault(&fault);
        var ids: [3][]u8 = undefined;
        for (&ids) |*id| id.* = try publish(m);
        defer for (ids) |id| gpa.free(id);
        const index_path = "sessions/v2/index.jsonl";
        const before = try tmp.dir.readFileAlloc(io, index_path, gpa, .limited(1 << 20));
        defer gpa.free(before);
        for (ids) |id| {
            const path = try std.Io.Dir.path.join(gpa, &.{ "sessions", "v2", id });
            defer gpa.free(path);
            try tmp.dir.deleteTree(io, path);
        }

        fault.next_write = .{ .keep = 0, .then = .fail };
        var page = try m.list(gpa, .all, null, 10);
        defer page.deinit();
        try testing.expectEqual(@as(usize, 0), page.items.len);
        const after = try tmp.dir.readFileAlloc(io, index_path, gpa, .limited(1 << 20));
        defer gpa.free(after);
        try testing.expectEqualStrings(before, after);
    }

    test "a listing reads a damaged index it cannot rewrite (D107, R3.1)" {
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        defer gpa.free(base);
        const root_path = try std.Io.Dir.path.join(gpa, &.{ base, "sessions", "v2" });
        defer gpa.free(root_path);
        try tmp.dir.createDirPath(io, "sessions/v2");
        var fault = Fault.init(gpa, io, 1);
        defer fault.deinit();
        const m = try api.Manager.init(gpa, io, .{ .root = root_path, .lock_wait_ms = 50 });
        defer m.deinit();
        m.setFault(&fault);
        const id = try publish(m);
        defer gpa.free(id);

        var damaged: std.ArrayList(u8) = .empty;
        defer damaged.deinit(gpa);
        try log_mod.appendFramed(gpa, &damaged, "{\"op\":\"put\",\"id\":\"abc\",\"role\":\"root\",\"host\":\"app\",\"workspace\":\"/w\",\"created\":1,\"updated\":2,\"turns\":1,\"opened\":[0,0,0,0,0]");
        damaged.items[damaged.items.len - 4] ^= 1;
        const index_path = "sessions/v2/index.jsonl";
        const good = try tmp.dir.readFileAlloc(io, index_path, gpa, .limited(1 << 20));
        defer gpa.free(good);
        var mixed: std.ArrayList(u8) = .empty;
        defer mixed.deinit(gpa);
        try mixed.appendSlice(gpa, damaged.items);
        try mixed.appendSlice(gpa, good);
        try tmp.dir.writeFile(io, .{ .sub_path = index_path, .data = mixed.items });

        fault.next_write = .{ .keep = 0, .then = .fail };
        var page = try m.list(gpa, .all, null, 10);
        defer page.deinit();
        try testing.expectEqual(@as(usize, 1), page.items.len);
        try testing.expectEqualStrings(id, page.items[0].id);
        const after = try tmp.dir.readFileAlloc(io, index_path, gpa, .limited(1 << 20));
        defer gpa.free(after);
        try testing.expectEqualStrings(mixed.items, after);

        var healed = try m.list(gpa, .all, null, 10);
        defer healed.deinit();
        try testing.expectEqual(@as(usize, 1), healed.items.len);
        try testing.expectEqualStrings(id, healed.items[0].id);
        const rewritten = try tmp.dir.readFileAlloc(io, index_path, gpa, .limited(1 << 20));
        defer gpa.free(rewritten);
        try testing.expect(std.mem.find(u8, rewritten, "\"id\":\"abc\"") == null);
    }

    test "a listing drops a session whose folder is gone without its tombstone (D107, R3.1)" {
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        defer gpa.free(base);
        const root_path = try std.Io.Dir.path.join(gpa, &.{ base, "sessions", "v2" });
        defer gpa.free(root_path);
        try tmp.dir.createDirPath(io, "sessions/v2");
        var fault = Fault.init(gpa, io, 1);
        defer fault.deinit();
        const m = try api.Manager.init(gpa, io, .{ .root = root_path, .lock_wait_ms = 50 });
        defer m.deinit();
        m.setFault(&fault);
        const kept = try publish(m);
        defer gpa.free(kept);
        const gone = try publish(m);
        defer gpa.free(gone);
        const path = try std.Io.Dir.path.join(gpa, &.{ "sessions", "v2", gone });
        defer gpa.free(path);
        try tmp.dir.deleteTree(io, path);

        fault.next_write = .{ .keep = 0, .then = .fail };
        var page = try m.list(gpa, .all, null, 10);
        defer page.deinit();
        try testing.expectEqual(@as(usize, 1), page.items.len);
        try testing.expectEqualStrings(kept, page.items[0].id);
    }

    test "an entry that no longer matches its log is repaired by the next list, once (D107)" {
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        defer gpa.free(base);
        const root_path = try std.Io.Dir.path.join(gpa, &.{ base, "sessions", "v2" });
        defer gpa.free(root_path);
        try tmp.dir.createDirPath(io, "sessions/v2");
        const m = try api.Manager.init(gpa, io, .{ .root = root_path, .lock_wait_ms = 50 });
        defer m.deinit();
        const id = try publish(m);
        defer gpa.free(id);

        const truth = (try listedFacts(m, id)).?;
        try testing.expectEqual(@as(u64, 1), truth.turns);

        const Shape = struct { stamp: []const u8, why: []const u8 };
        for ([_]Shape{
            .{ .stamp = "", .why = "an entry an older build wrote" },
            .{ .stamp = ",\"log\":1,\"log_mtime\":1", .why = "an entry a lost write left behind" },
        }) |shape| {
            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(gpa);
            const line = try gpa.print(
                "{{\"op\":\"put\",\"id\":\"{s}\",\"role\":\"root\",\"host\":\"app\",\"workspace\":\"/w\",\"created\":{d},\"updated\":{d},\"turns\":0,\"opened\":[0,0,0,0,0]{s}",
                .{ id, truth.updated + 1000, truth.updated + 5000, shape.stamp },
            );
            defer gpa.free(line);
            try log_mod.appendFramed(gpa, &out, line);
            try tmp.dir.writeFile(io, .{ .sub_path = "sessions/v2/index.jsonl", .data = out.items });

            const repaired = (try listedFacts(m, id)).?;
            try testing.expectEqual(truth.updated, repaired.updated);
            try testing.expectEqual(truth.turns, repaired.turns);

            const lines = try indexLineCount(&tmp);
            _ = try listedFacts(m, id);
            try testing.expectEqual(lines, try indexLineCount(&tmp));
        }
    }

    fn runCatalogTrace(case: []const u8, planted: trace.Planted) !void {
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        defer gpa.free(base);
        const root_path = try std.Io.Dir.path.join(gpa, &.{ base, "sessions", "v2" });
        defer gpa.free(root_path);
        var fault = Fault.init(gpa, io, 1);
        defer fault.deinit();
        const m = try api.Manager.init(gpa, io, .{ .root = root_path, .lock_wait_ms = 50 });
        defer m.deinit();
        m.setFault(&fault);
        try tmp.dir.createDirPath(io, "sessions/v2");
        var root = try tmp.dir.openDir(io, "sessions/v2", .{});
        defer root.close(io);
        var tracer: CatTracer = .{ .trace = try trace.Trace.create(gpa, io, "Catalog", case), .root = root, .fault = &fault };
        defer tracer.deinit();
        m.env.observer = tracer.observer();
        m.env.catalog_observer = tracer.catalogObserver();
        m.env.planted = planted;

        const s1 = try publish(m);
        defer gpa.free(s1);
        const s2 = try publish(m);
        defer gpa.free(s2);

        {
            const s = try m.openNew(.{ .workspace = "/w", .host = .app });
            tracer.kill_after = .{ .what = .published, .id = s.id() };
            _ = try s.append(&.{ .turn_started, .turn_committed });
            s.release();
            tracer.crash();
        }
        try testing.expectEqual(@as(usize, 2), try listCount(m));

        try m.delete(s1);
        tracer.kill_after = .{ .what = .trashed, .id = s2 };
        try testing.expectError(error.Io, m.delete(s2));
        tracer.crash();
        if (planted == .none) try testing.expectEqual(@as(usize, 0), try listCount(m));
        _ = try m.rebuild();
        if (planted == .none) {
            try testing.expectEqual(@as(usize, 1), try listCount(m));
            try testing.expectError(error.NotFound, m.read(gpa, s2, .start, .forward, 1));
        }
        try tracer.trace.finish();
    }

    test "Catalog trace: publish, crash before the index, delete, crash after trash, heal, rebuild" {
        try runCatalogTrace("crashes-heal-rebuild", .none);
    }

    test "Catalog trace: planted bug, rebuild resurrects a trashed id" {
        try runCatalogTrace("planted-rebuild_resurrects", .rebuild_resurrects);
    }
};

test {
    if (@import("storage.zig").hooks) _ = catalog_model_tests;
}
