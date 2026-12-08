const std = @import("std");
const builtin = @import("builtin");
const schema = @import("schema.zig");
const storage = @import("storage.zig");
const log_mod = @import("log.zig");
const fold = @import("fold.zig");
const diag = @import("diag.zig");
const lock_wait = @import("lock_wait.zig");
const trace = if (storage.hooks) @import("trace.zig") else struct {};

const hooks = storage.hooks;
const Log = log_mod.Log;

pub const default_snapshot_every_bytes: u64 = 64 << 10;

const session_lock_retry_ms: u64 = 10;

const Options = struct {
    lock_wait_ms: u64 = 2000,
    snapshot_every_bytes: u64 = default_snapshot_every_bytes,
    index_compact_bytes: u64 = 1 << 20,
    message_types: []const []const u8 = &.{},
};

pub const Env = struct {
    gpa: std.mem.Allocator,
    s: storage.Storage,
    root: storage.Dir,
    options: Options = .{},
    diagnostics: ?diag.Sink = null,
    observer: if (hooks) ?Observer else void = if (hooks) null else {},
    catalog_observer: if (hooks) ?CatalogObserver else void = if (hooks) null else {},
    planted: if (hooks) trace.Planted else void = if (hooks) .none else {},

    pub fn observeCatalog(env: *const Env, id: []const u8, what: CatalogStep) void {
        if (hooks) {
            const observer = env.catalog_observer orelse return;
            observer.notify(observer.context, id, what);
        }
    }

    fn nowMs(env: *const Env) u64 {
        return std.math.cast(u64, std.Io.Timestamp.now(env.s.io, .real).toMilliseconds()) orelse 0;
    }

    pub fn isPlanted(env: *const Env, bug: anytype) bool {
        return if (hooks) env.planted == bug else false;
    }
};

pub const Observed = union(enum) {
    opened_new,
    made_tmp,
    wrote_line: struct { seq: u64, kind: schema.Kind, cause: Cause },
    publish_synced,
    renamed,
    published,
    reopened,
    closed,
    mutex_acquired,
    mutex_releasing,
    unlocked,
};

pub const CatalogStep = enum { index_put, index_del, trashed, purged, healed, rebuilt };

pub const CatalogObserver = struct {
    context: *anyopaque,
    notify: *const fn (context: *anyopaque, id: []const u8, what: CatalogStep) void,
};

const Cause = enum { header, host, snapshot, close, interrupt_repair, child_repair, workspace_repair };

pub const Observer = struct {
    context: *anyopaque,
    notify: *const fn (context: *anyopaque, session: *Session, what: Observed) void,
};

const AppendError = error{ InvalidTransition, SessionClosed, TooLarge, OutOfMemory } || storage.IoFault;
const OpenError = error{ NotFound, Busy, ChildSession, Corrupt, UnsupportedVersion, OutOfMemory } || storage.IoFault;

const Identity = struct {
    id: []u8,
    workspace: []u8,
    role: schema.Role,
    host: schema.Host,
    parent: ?[]u8 = null,
    forked_from: ?Origin = null,

    const Origin = struct { id: []u8, seq: u64 };

    fn fromCreated(gpa: std.mem.Allocator, c: schema.Body.Created) error{OutOfMemory}!Identity {
        var identity: Identity = .{
            .id = try gpa.dupe(u8, c.id),
            .workspace = &.{},
            .role = c.role,
            .host = c.host,
        };
        errdefer identity.deinit(gpa);
        identity.workspace = try gpa.dupe(u8, c.workspace);
        if (c.parent) |parent| identity.parent = try gpa.dupe(u8, parent);
        if (c.forked_from) |origin| {
            const origin_id = try gpa.dupe(u8, origin.id);
            identity.forked_from = .{ .id = origin_id, .seq = origin.seq };
        }
        return identity;
    }

    fn created(identity: *const Identity) schema.Body.Created {
        return .{
            .id = identity.id,
            .workspace = identity.workspace,
            .role = identity.role,
            .host = identity.host,
            .parent = identity.parent,
            .forked_from = if (identity.forked_from) |o| .{ .id = o.id, .seq = o.seq } else null,
        };
    }

    fn forkSeq(identity: *const Identity) u64 {
        return if (identity.forked_from) |o| o.seq else 0;
    }

    fn deinit(identity: *Identity, gpa: std.mem.Allocator) void {
        gpa.free(identity.id);
        gpa.free(identity.workspace);
        if (identity.parent) |parent| gpa.free(parent);
        if (identity.forked_from) |origin| gpa.free(origin.id);
    }
};

const Live = struct {
    dir: storage.Dir,
    log: Log,
    lock: storage.File,
};

const Phase = union(enum) {
    held,
    live: Live,
    failed: ?Live,
    closed,
};

const SeqCell = if (@bitSizeOf(usize) >= 64) struct {
    value: std.atomic.Value(u64) = .init(0),

    fn store(cell: *@This(), _: std.Io, seq: u64) void {
        cell.value.store(seq, .release);
    }

    fn load(cell: *@This(), _: std.Io) u64 {
        return cell.value.load(.acquire);
    }
} else struct {
    mutex: std.Io.Mutex = .init,
    value: u64 = 0,

    fn store(cell: *@This(), io: std.Io, seq: u64) void {
        cell.mutex.lockUncancelable(io);
        defer cell.mutex.unlock(io);
        cell.value = seq;
    }

    fn load(cell: *@This(), io: std.Io) u64 {
        cell.mutex.lockUncancelable(io);
        defer cell.mutex.unlock(io);
        return cell.value;
    }
};

pub const Session = struct {
    env: *const Env,
    mutex: std.Io.Mutex = .init,
    sync_mutex: std.Io.Mutex = .init,

    identity: Identity,
    state: fold.State = .{},
    phase: Phase,
    import_ts: ?u64 = null,
    import: bool = false,
    staged: ?storage.Dir = null,
    created_ms: ?u64 = null,
    updated_ms: u64 = 0,
    worked: bool = false,
    closed_log: ?LogStamp = null,

    held: std.ArrayList(u8) = .empty,
    held_lines: u64 = 0,
    batch: std.ArrayList(u8) = .empty,
    bounds: std.ArrayList(usize) = .empty,
    bodies: std.ArrayList(schema.Body) = .empty,
    snapshot_base: u64 = 0,

    sync_file: ?storage.File = null,
    synced_seq: u64 = 0,
    written_seq: SeqCell = .{},
    sync_fault: std.atomic.Value(u8) = .init(@backingInt(FaultCode.none)),
    fault: ?storage.IoFault = null,

    pub fn id(session: *const Session) []const u8 {
        return session.identity.id;
    }

    pub fn onDisk(session: *Session) bool {
        const io = session.env.s.io;
        session.mutex.lockUncancelable(io);
        defer session.mutex.unlock(io);
        return switch (session.phase) {
            .held, .closed => false,
            .live => true,
            .failed => |live| live != null,
        };
    }

    const IndexSnapshot = struct {
        state: fold.State,
        worked: bool,
        log: LogStamp,
    };

    pub fn indexSnapshot(session: *Session, gpa: std.mem.Allocator) error{OutOfMemory}!IndexSnapshot {
        const io = session.env.s.io;
        session.mutex.lockUncancelable(io);
        defer session.mutex.unlock(io);
        var copy = try session.state.clone(gpa);
        copy.created_ms = session.created_ms orelse 0;
        copy.updated_ms = session.updated_ms;
        return .{ .state = copy, .worked = session.worked, .log = session.stampLocked() };
    }

    fn stampLocked(session: *Session) LogStamp {
        const live = switch (session.phase) {
            .live => |live| live,
            .failed => |maybe_live| maybe_live orelse return .{},
            .closed => return session.closed_log orelse .{},
            .held => return .{},
        };
        return stampOfLog(session.env.s, live.log.file);
    }

    pub fn staysHeld(session: *Session, events: []const fold.Event) bool {
        const io = session.env.s.io;
        session.mutex.lockUncancelable(io);
        defer session.mutex.unlock(io);
        if (session.phase != .held) return false;
        if (session.import) return true;
        return !startsTurn(events);
    }

    pub fn readPage(
        session: *Session,
        gpa: std.mem.Allocator,
        from: From,
        direction: Direction,
        limit: usize,
    ) (error{ SessionClosed, OutOfMemory } || storage.IoFault)!Page {
        const io = session.env.s.io;
        session.mutex.lockUncancelable(io);
        defer session.mutex.unlock(io);
        const log: *const Log = switch (session.phase) {
            .held => return .{ .arena = .init(gpa), .entries = &.{}, .next = null, .damaged = false },
            .live => |*live| &live.log,
            .failed => |*maybe| if (maybe.*) |*live| &live.log else return error.SessionClosed,
            .closed => return error.SessionClosed,
        };
        return readLines(session.env.s, gpa, log.file, log.end, from, direction, limit);
    }

    pub fn stateCopy(session: *Session, gpa: std.mem.Allocator) error{OutOfMemory}!fold.State {
        const io = session.env.s.io;
        session.mutex.lockUncancelable(io);
        defer session.mutex.unlock(io);
        var copy = try session.state.clone(gpa);
        copy.created_ms = session.created_ms orelse 0;
        copy.updated_ms = session.updated_ms;
        return copy;
    }

    fn wrote(session: *Session, ts: u64) void {
        session.moveTime(ts);
        session.worked = true;
    }

    fn moveTime(session: *Session, ts: u64) void {
        session.updated_ms = @max(ts, session.created_ms orelse 0);
    }

    fn wroteBodies(session: *Session, bodies: []const schema.Body, ts: u64, cause: Cause) void {
        if (hasMessage(session.env.options.message_types, bodies)) session.moveTime(ts);
        if (cause == .host and hasActivity(bodies)) session.worked = true;
    }

    fn append(session: *Session, events: []const fold.Event) AppendError!u64 {
        return (try session.appendReport(events, null)).last_seq;
    }

    const Appended = struct {
        last_seq: u64,
        published: bool,
        listing_changed: bool,
        turn_started: bool,
        turn_ended: bool,
    };

    pub fn appendReport(session: *Session, events: []const fold.Event, ts_ms: ?u64) AppendError!Appended {
        const io = session.env.s.io;
        var sync_through: ?u64 = null;
        const result = blk: {
            session.mutex.lockUncancelable(io);
            defer session.mutex.unlock(io);
            session.observe(.mutex_acquired);
            const was_held = session.phase == .held;
            const turns_before = session.state.committed + session.state.interrupted;
            session.import_ts = ts_ms;
            const last = try session.appendLocked(events, &sync_through);
            session.observe(.mutex_releasing);
            const live = session.phase == .live;
            break :blk Appended{
                .last_seq = last,
                .published = was_held and live,
                .listing_changed = live and changesListing(events),
                .turn_started = live and startsTurn(events),
                .turn_ended = live and session.state.committed + session.state.interrupted != turns_before,
            };
        };
        if (sync_through) |seq| try session.syncThrough(seq);
        return result;
    }

    fn appendLocked(session: *Session, events: []const fold.Event, sync_through: *?u64) AppendError!u64 {
        switch (session.phase) {
            .closed => return error.SessionClosed,
            .failed => return session.fault orelse error.Io,
            .held, .live => {},
        }
        if (faultFromCode(session.sync_fault.load(.acquire))) |cause| {
            session.markFailed(cause);
            return cause;
        }
        if (events.len == 0) return session.state.last_seq;
        const gpa = session.env.gpa;
        try session.bodies.resize(gpa, events.len);
        const bodies = session.bodies.items;
        fold.plan(&session.state, events, bodies) catch |err| {
            if (!session.plantedItemOutsideTurn(events, bodies)) return err;
        };
        const ts = session.timestamp();
        switch (session.phase) {
            .held => if (session.import) try session.holdImport(bodies, ts) else {
                if (hasBlobRefs(bodies)) return error.InvalidTransition;
                if (!hasTurnStart(bodies)) {
                    try session.hold(bodies, ts);
                } else {
                    try session.publish(bodies, ts);
                    try session.maybeSnapshot(&session.phase.live, bodies, ts);
                }
            },
            .live => |*live| {
                try session.checkBlobRefs(live, bodies);
                try session.writeBodies(live, bodies, ts, .host);
                try session.maybeSnapshot(live, bodies, ts);
                if (needsSync(bodies)) sync_through.* = session.state.last_seq;
            },
            .failed, .closed => unreachable,
        }
        return session.state.last_seq;
    }

    fn plantedItemOutsideTurn(session: *Session, events: []const fold.Event, bodies: []schema.Body) bool {
        if (!session.env.isPlanted(.accept_item_outside_turn)) return false;
        if (events.len != 1 or events[0] != .item or session.phase != .live) return false;
        bodies[0] = .{ .item = .{ .turn = session.state.last_turn, .type = events[0].item.type, .data = events[0].item.data } };
        return true;
    }

    fn hold(session: *Session, bodies: []const schema.Body, ts: u64) AppendError!void {
        for (bodies) |body| switch (body) {
            .set, .input_accepted, .input_delivered, .input_withdrawn => {},
            else => return error.InvalidTransition,
        };
        const gpa = session.env.gpa;
        const start = session.held.items.len;
        errdefer session.held.shrinkRetainingCapacity(start);
        for (bodies, 0..) |body, i| {
            try session.frame(&session.held, 2 + session.held_lines + i, ts, body);
        }
        for (bodies, 0..) |body, i| {
            try fold.apply(gpa, &session.state, 0, .{ .seq = 2 + session.held_lines + i, .offset = 0, .body = body });
        }
        session.held_lines += bodies.len;
    }

    fn holdImport(session: *Session, bodies: []const schema.Body, ts: u64) AppendError!void {
        const gpa = session.env.gpa;
        if (session.bounds.items.len == 0) {
            const created = session.created_ms orelse ts;
            try session.frameMarked(1, created, .{ .session_created = session.identity.created() });
            session.created_ms = created;
        }
        if (hasBlobRefs(bodies)) {
            const dir = session.staged orelse return error.InvalidTransition;
            try session.checkBlobRefsIn(dir, bodies);
        }
        const first: usize = session.bounds.items.len;
        const kept_bytes = session.batch.items.len;
        errdefer {
            session.batch.shrinkRetainingCapacity(kept_bytes);
            session.bounds.shrinkRetainingCapacity(first);
        }
        for (bodies, 0..) |body, i| try session.frameMarked(first + 1 + i, ts, body);
        for (bodies, 0..) |body, i| {
            try fold.apply(gpa, &session.state, 0, .{
                .seq = first + 1 + i,
                .offset = session.bounds.items[first + i - 1],
                .body = body,
            });
        }
        if (hasMessage(session.env.options.message_types, bodies)) session.moveTime(ts);
    }

    pub fn publishImport(session: *Session) AppendError!void {
        const io = session.env.s.io;
        session.mutex.lockUncancelable(io);
        defer session.mutex.unlock(io);
        if (!session.import or session.phase != .held or session.bounds.items.len < 2) return error.InvalidTransition;
        const live = session.stage(null) catch |err| {
            session.phase = .{ .failed = null };
            if (session.fault == null) session.fault = asIoFault(err);
            return err;
        };
        session.phase = .{ .live = live };
        session.written_seq.store(io, session.state.last_seq);
        session.setSyncFile(live.log.file, session.state.last_seq);
        try session.maybeSnapshot(&session.phase.live, &.{}, session.timestamp());
        if (session.updated_ms == 0) session.updated_ms = session.created_ms orelse 0;
    }

    pub fn awaitsPublish(session: *Session) bool {
        const io = session.env.s.io;
        session.mutex.lockUncancelable(io);
        defer session.mutex.unlock(io);
        return session.import and session.phase == .held;
    }

    fn publish(session: *Session, bodies: []const schema.Body, ts: u64) AppendError!void {
        session.writeFirstTurn(bodies, ts) catch |err| {
            session.phase = .{ .failed = null };
            if (session.fault == null) session.fault = asIoFault(err);
            return err;
        };
    }

    fn writeFirstTurn(session: *Session, bodies: []const schema.Body, ts: u64) AppendError!void {
        const gpa = session.env.gpa;

        session.batch.clearRetainingCapacity();
        session.bounds.clearRetainingCapacity();
        const created = session.created_ms orelse ts;
        try session.frameMarked(1, created, .{ .session_created = session.identity.created() });
        session.created_ms = created;
        var at: usize = 0;
        while (at < session.held.items.len) {
            const nl = std.mem.findScalarPos(u8, session.held.items, at, '\n').?;
            try session.batch.appendSlice(gpa, session.held.items[at .. nl + 1]);
            try session.bounds.append(gpa, session.batch.items.len);
            at = nl + 1;
        }
        const first_batch_seq = 2 + session.held_lines;
        for (bodies, 0..) |body, i| try session.frameMarked(first_batch_seq + i, ts, body);

        const live = try session.stage(null);

        for (bodies, 0..) |body, i| {
            const line_index: usize = @intCast(1 + session.held_lines + i);
            try fold.apply(gpa, &session.state, 0, .{
                .seq = first_batch_seq + i,
                .offset = session.bounds.items[line_index - 1],
                .body = body,
            });
        }
        session.phase = .{ .live = live };
        session.worked = true;
        if (hasMessage(session.env.options.message_types, bodies)) session.moveTime(ts);
        session.held.clearAndFree(gpa);
        session.held_lines = 0;
        session.written_seq.store(session.env.s.io, session.state.last_seq);
        session.setSyncFile(live.log.file, session.state.last_seq);
    }

    fn stage(session: *Session, source_blobs: ?storage.Dir) AppendError!Live {
        const env = session.env;
        const s = env.s;
        const tmp = s.ensureDir(env.root, ".tmp") catch |io_err| return storage.ioFault(io_err);
        defer s.closeDir(tmp);
        const dir = if (session.staged) |staged| staged else try session.makeStaging(tmp);
        session.staged = null;
        errdefer s.closeDir(dir);
        {
            const blobs = s.ensureDir(dir, "blobs") catch |io_err| return storage.ioFault(io_err);
            defer s.closeDir(blobs);
            if (source_blobs) |source| {
                try session.linkBlobs(source, blobs);
                s.syncDir(blobs) catch |io_err| return storage.ioFault(io_err);
            }
        }
        var log = Log.create(s, dir, "log.jsonl", .{}) catch |io_err| return storage.ioFault(io_err);
        errdefer log.close();
        session.writeFramed(&log, 1, .header) catch |io_err| return storage.ioFault(io_err);

        const rename_first = env.isPlanted(.rename_before_fsync);
        if (rename_first) try session.publishRename(tmp);
        s.sync(log.file) catch |io_err| return storage.ioFault(io_err);
        session.observe(.publish_synced);
        const lock = s.createFile(dir, "lock") catch |io_err| return storage.ioFault(io_err);
        errdefer s.closeFile(lock);
        if (!(s.tryLock(lock) catch |io_err| return storage.ioFault(io_err))) return error.Io;
        s.writeLockPid(lock, currentPid());
        s.syncDir(dir) catch |io_err| return storage.ioFault(io_err);
        if (!rename_first) try session.publishRename(tmp);
        s.syncDir(env.root) catch |io_err| return storage.ioFault(io_err);
        session.observe(.published);
        return .{ .dir = dir, .log = log, .lock = lock };
    }

    fn makeStaging(session: *Session, tmp: storage.Dir) AppendError!storage.Dir {
        const s = session.env.s;
        const id_ = session.identity.id;
        s.makeDir(tmp, id_) catch |err| switch (err) {
            error.AlreadyExists => {
                s.deleteTree(tmp, id_) catch |io_err| return storage.ioFault(io_err);
                s.makeDir(tmp, id_) catch |io_err| return storage.ioFault(io_err);
            },
            else => |io_err| return storage.ioFault(io_err),
        };
        session.observe(.made_tmp);
        return s.openDir(tmp, id_) catch |io_err| return storage.ioFault(io_err);
    }

    fn stagedBlobs(session: *Session) AppendError!storage.Dir {
        const s = session.env.s;
        const staged = session.staged orelse blk: {
            const tmp = s.ensureDir(session.env.root, ".tmp") catch |io_err| return storage.ioFault(io_err);
            defer s.closeDir(tmp);
            const made = try session.makeStaging(tmp);
            session.staged = made;
            break :blk made;
        };
        return s.ensureDir(staged, "blobs") catch |io_err| return storage.ioFault(io_err);
    }

    fn linkBlobs(session: *Session, source: storage.Dir, target: storage.Dir) AppendError!void {
        const s = session.env.s;
        var skipped_one = false;
        var listing = s.list(source);
        while (listing.next() catch |io_err| return storage.ioFault(io_err)) |entry| {
            if (entry.kind != .file or !schema.validBlobHash(entry.name)) continue;
            if (session.env.isPlanted(.fork_skips_blob_link) and !skipped_one) {
                skipped_one = true;
                continue;
            }
            s.link(source, entry.name, target, entry.name) catch |err| switch (err) {
                error.AlreadyExists => {},
                error.NoSpace => return error.NoSpaceLeft,
                else => try copyBlob(session.env, source, target, entry.name),
            };
        }
    }

    pub fn putBlob(session: *Session, bytes: []const u8) AppendError![schema.blob_hash_len]u8 {
        if (bytes.len > max_blob_bytes) return error.TooLarge;
        return session.storeBlob(.{ .bytes = bytes });
    }

    pub fn putBlobFile(session: *Session, file: std.Io.File, len: u64) AppendError![schema.blob_hash_len]u8 {
        if (len > max_blob_bytes) return error.TooLarge;
        return session.storeBlob(.{ .file = .{ .file = file, .len = len } });
    }

    const BlobSource = union(enum) {
        bytes: []const u8,
        file: struct { file: std.Io.File, len: u64 },
    };

    const blob_copy_chunk_bytes = 256 * 1024;

    fn storeBlob(session: *Session, source: BlobSource) AppendError![schema.blob_hash_len]u8 {
        const env = session.env;
        const s = env.s;
        const io = s.io;
        const dir = blk: {
            session.mutex.lockUncancelable(io);
            defer session.mutex.unlock(io);
            switch (session.phase) {
                .held, .live => if (faultFromCode(session.sync_fault.load(.acquire))) |cause| {
                    session.markFailed(cause);
                    return cause;
                },
                .failed, .closed => {},
            }
            switch (session.phase) {
                .live => |live| break :blk s.openDir(live.dir, "blobs") catch |io_err| return storage.ioFault(io_err),
                .held => if (session.import) break :blk try session.stagedBlobs() else return error.InvalidTransition,
                .failed => return session.fault orelse error.Io,
                .closed => return error.SessionClosed,
            }
        };
        defer s.closeDir(dir);
        const known: ?[schema.blob_hash_len]u8 = switch (source) {
            .bytes => |bytes| schema.blobHash(bytes),
            .file => null,
        };
        if (known) |hash| if (s.stat(dir, &hash)) |_| return hash else |_| {};
        var suffix: [8]u8 = undefined;
        io.random(&suffix);
        const tmp_name = ".pending.".* ++ std.fmt.bytesToHex(suffix, .lower) ++ ".tmp".*;
        const name: []const u8 = &tmp_name;
        const file = s.createReadOnlyFile(dir, name) catch |io_err| return storage.ioFault(io_err);
        var file_open = true;
        defer if (file_open) s.closeFile(file);
        var renamed = false;
        defer if (!renamed) s.deleteFile(dir, name) catch {};
        const hash = switch (source) {
            .bytes => |bytes| blk: {
                s.writeAt(file, bytes, 0) catch |io_err| return storage.ioFault(io_err);
                break :blk known.?;
            },
            .file => |from| try copyBlobFrom(env, file, from.file, from.len),
        };
        s.sync(file) catch |io_err| return storage.ioFault(io_err);
        s.closeFile(file);
        file_open = false;
        if (known == null) if (s.stat(dir, &hash)) |_| return hash else |_| {};
        s.rename(dir, name, dir, &hash) catch |io_err| return storage.ioFault(io_err);
        renamed = true;
        s.syncDir(dir) catch |io_err| return storage.ioFault(io_err);
        return hash;
    }

    fn checkBlobRefs(session: *Session, live: *Live, bodies: []const schema.Body) AppendError!void {
        if (!hasBlobRefs(bodies)) return;
        try session.checkBlobRefsIn(live.dir, bodies);
    }

    fn checkBlobRefsIn(session: *Session, folder: storage.Dir, bodies: []const schema.Body) AppendError!void {
        const s = session.env.s;
        const dir = s.openDir(folder, "blobs") catch |io_err| return storage.ioFault(io_err);
        defer s.closeDir(dir);
        for (bodies) |body| for (body.blobRefs()) |hash| {
            if (!schema.validBlobHash(hash)) return error.InvalidTransition;
            _ = s.stat(dir, hash) catch return error.InvalidTransition;
        };
    }

    fn publishRename(session: *Session, tmp: storage.Dir) AppendError!void {
        session.env.s.rename(tmp, session.identity.id, session.env.root, session.identity.id) catch |io_err| return storage.ioFault(io_err);
        session.observe(.renamed);
    }

    fn writeBodies(session: *Session, live: *Live, bodies: []const schema.Body, ts: u64, cause: Cause) AppendError!void {
        const gpa = session.env.gpa;
        const first_seq = live.log.next_seq;
        const base = live.log.end;
        session.batch.clearRetainingCapacity();
        session.bounds.clearRetainingCapacity();
        for (bodies, 0..) |body, i| try session.frameMarked(first_seq + i, ts, body);
        session.writeFramed(&live.log, first_seq, cause) catch |err| {
            const fault = storage.ioFault(err);
            session.markFailed(fault);
            return fault;
        };
        const fork_seq = session.identity.forkSeq();
        for (bodies, 0..) |body, i| {
            const offset = base + if (i == 0) 0 else session.bounds.items[i - 1];
            try fold.apply(gpa, &session.state, fork_seq, .{ .seq = first_seq + i, .offset = offset, .body = body });
        }
        session.wroteBodies(bodies, ts, cause);
        session.written_seq.store(session.env.s.io, session.state.last_seq);
    }

    fn writeFramed(session: *Session, log: *Log, first_seq: u64, cause: Cause) log_mod.AppendError!void {
        try log.append(session.batch.items, session.bounds.items.len);
        if (!session.observing()) return;
        var start: usize = 0;
        for (session.bounds.items, 0..) |end, i| {
            const line = session.batch.items[start..end];
            const header = log_mod.checkLine(line) catch return error.Io;
            const line_cause: Cause = if (cause != .header) cause else if (i == 0) .header else .host;
            session.observe(.{ .wrote_line = .{ .seq = first_seq + i, .kind = header.kind.?, .cause = line_cause } });
            start = end;
        }
    }

    fn maybeSnapshot(session: *Session, live: *Live, bodies: []const schema.Body, ts: u64) AppendError!void {
        var compacted = false;
        for (bodies) |body| {
            if (body == .compacted) compacted = true;
        }
        if (!compacted and live.log.end - session.snapshot_base < session.env.options.snapshot_every_bytes) return;
        try session.writeSnapshot(live, ts);
    }

    fn writeSnapshot(session: *Session, live: *Live, ts: u64) AppendError!void {
        const gpa = session.env.gpa;
        var encoded: std.ArrayList(u8) = .empty;
        defer encoded.deinit(gpa);
        const body = try session.snapshotBody(&encoded);
        session.writeBodies(live, &.{body}, ts, .snapshot) catch |err| switch (err) {
            error.TooLarge => diag.report(session.env.diagnostics, .{
                .kind = .snapshot_skipped,
                .session_id = session.identity.id,
                .count = encoded.items.len,
            }),
            else => return err,
        };
        session.snapshot_base = live.log.end;
    }

    fn snapshotBody(session: *Session, encoded: *std.ArrayList(u8)) error{OutOfMemory}!schema.Body {
        const gpa = session.env.gpa;
        if (session.env.isPlanted(.snapshot_drops_field)) {
            var copy = try session.state.clone(gpa);
            defer copy.deinit(gpa);
            if (copy.prefs) |p| gpa.free(p);
            copy.prefs = null;
            try fold.encodeState(gpa, encoded, &copy);
        } else {
            try fold.encodeState(gpa, encoded, &session.state);
        }
        return .{ .snapshot = .{
            .covers_seq = session.state.last_seq,
            .state = encoded.items,
            .compaction_offset = session.state.compaction_offset,
        } };
    }

    fn frame(session: *Session, out: *std.ArrayList(u8), seq: u64, ts: u64, body: schema.Body) AppendError!void {
        const gpa = session.env.gpa;
        var fields: std.ArrayList(u8) = .empty;
        defer fields.deinit(gpa);
        try schema.appendBody(gpa, &fields, body);
        log_mod.appendLine(gpa, out, seq, ts, std.meta.activeTag(body), fields.items) catch |err| switch (err) {
            error.TooLarge => return error.TooLarge,
            error.OutOfMemory => return error.OutOfMemory,
        };
    }

    fn frameMarked(session: *Session, seq: u64, ts: u64, body: schema.Body) AppendError!void {
        try session.frame(&session.batch, seq, ts, body);
        try session.bounds.append(session.env.gpa, session.batch.items.len);
    }

    fn frameFolded(session: *Session, seq: u64, ts: u64, body: schema.Body, fork_seq: u64) AppendError!void {
        const start = session.batch.items.len;
        try session.frameMarked(seq, ts, body);
        try fold.apply(session.env.gpa, &session.state, fork_seq, .{ .seq = seq, .offset = start, .body = body });
    }

    fn syncThrough(session: *Session, seq: u64) AppendError!void {
        const io = session.env.s.io;
        session.sync_mutex.lockUncancelable(io);
        defer session.sync_mutex.unlock(io);
        if (session.synced_seq >= seq) return;
        if (faultFromCode(session.sync_fault.load(.acquire))) |cause| return cause;
        const file = session.sync_file orelse return error.SessionClosed;
        const target = session.written_seq.load(io);
        std.debug.assert(target >= seq);
        session.env.s.sync(file) catch |err| {
            const fault = storage.ioFault(err);
            _ = session.sync_fault.cmpxchgStrong(@backingInt(FaultCode.none), @backingInt(faultCode(fault)), .release, .monotonic);
            return fault;
        };
        session.synced_seq = target;
    }

    fn setSyncFile(session: *Session, file: ?storage.File, synced: u64) void {
        const io = session.env.s.io;
        session.sync_mutex.lockUncancelable(io);
        defer session.sync_mutex.unlock(io);
        session.sync_file = file;
        session.synced_seq = synced;
    }

    pub fn failedCause(session: *Session) ?storage.IoFault {
        const io = session.env.s.io;
        session.mutex.lockUncancelable(io);
        defer session.mutex.unlock(io);
        return switch (session.phase) {
            .failed => session.fault orelse error.Io,
            .closed => null,
            .held, .live => faultFromCode(session.sync_fault.load(.acquire)),
        };
    }

    fn markFailed(session: *Session, cause: storage.IoFault) void {
        switch (session.phase) {
            .live => |live| session.phase = .{ .failed = live },
            else => {},
        }
        if (session.fault == null) session.fault = cause;
    }

    fn timestamp(session: *const Session) u64 {
        return session.import_ts orelse session.env.nowMs();
    }

    fn observing(session: *const Session) bool {
        return if (hooks) session.env.observer != null else false;
    }

    fn observe(session: *Session, what: Observed) void {
        if (hooks) {
            const observer = session.env.observer orelse return;
            observer.notify(observer.context, session, what);
        }
    }

    fn close(session: *Session) AppendError!void {
        _ = try session.closeReport();
    }

    pub fn closeReport(session: *Session) AppendError!bool {
        const io = session.env.s.io;
        session.mutex.lockUncancelable(io);
        defer session.mutex.unlock(io);
        if (session.phase == .live) {
            if (faultFromCode(session.sync_fault.load(.acquire))) |cause| session.markFailed(cause);
        }
        const was_live = session.phase == .live;
        try session.closeLocked();
        return was_live;
    }

    fn closeLocked(session: *Session) AppendError!void {
        switch (session.phase) {
            .closed => return,
            .held => {
                if (session.held_lines > 0) diag.report(session.env.diagnostics, .{
                    .kind = .held_lines_dropped,
                    .session_id = session.identity.id,
                    .count = session.held_lines,
                });
                session.held.clearAndFree(session.env.gpa);
                session.held_lines = 0;
                if (session.staged) |staged| session.env.s.closeDir(staged);
                session.staged = null;
                session.phase = .closed;
            },
            .failed => |maybe_live| {
                if (maybe_live) |live| {
                    session.env.s.clearLockPid(live.lock);
                    session.release(live);
                }
                session.phase = .closed;
            },
            .live => |*live| {
                var result: AppendError!void = {};
                var bodies_buffer: [2]schema.Body = undefined;
                var n: usize = 0;
                if (session.state.open_turn) |turn| {
                    bodies_buffer[n] = .{ .turn_interrupted = .{ .turn = turn, .reason = endReason(&session.state, .closed) } };
                    n += 1;
                }
                bodies_buffer[n] = .closed;
                n += 1;
                if (session.writeBodies(live, bodies_buffer[0..n], session.timestamp(), .close)) {
                    session.observe(.closed);
                    result = session.syncThrough(session.state.last_seq);
                } else |err| result = err;
                const resources = switch (session.phase) {
                    .live => |l| l,
                    .failed => |l| l.?,
                    else => unreachable,
                };
                session.closed_log = stampOfLog(session.env.s, resources.log.file);
                session.env.s.clearLockPid(resources.lock);
                session.release(resources);
                session.phase = .closed;
                return result;
            },
        }
    }

    fn release(session: *Session, live: Live) void {
        const s = session.env.s;
        session.setSyncFile(null, session.synced_seq);
        var log = live.log;
        s.unlock(live.lock);
        session.observe(.unlocked);
        s.closeFile(live.lock);
        log.close();
        s.closeDir(live.dir);
    }

    pub fn abandon(session: *Session) void {
        switch (session.phase) {
            .live => |live| session.release(live),
            .failed => |maybe_live| if (maybe_live) |live| session.release(live),
            .held, .closed => {},
        }
        session.phase = .closed;
        session.destroy();
    }

    pub fn destroy(session: *Session) void {
        std.debug.assert(session.phase == .closed);
        const gpa = session.env.gpa;
        session.identity.deinit(gpa);
        session.state.deinit(gpa);
        session.held.deinit(gpa);
        session.batch.deinit(gpa);
        session.bounds.deinit(gpa);
        session.bodies.deinit(gpa);
        gpa.destroy(session);
    }
};

pub const max_blob_bytes: usize = 512 << 20;

const FaultCode = enum(u8) { none, io, no_space, access_denied, read_only, too_big };

fn faultCode(fault: storage.IoFault) FaultCode {
    return switch (fault) {
        error.Io => .io,
        error.NoSpaceLeft => .no_space,
        error.AccessDenied => .access_denied,
        error.ReadOnlyFileSystem => .read_only,
        error.FileTooBig => .too_big,
    };
}

fn asIoFault(err: AppendError) ?storage.IoFault {
    return switch (err) {
        error.Io => error.Io,
        error.NoSpaceLeft => error.NoSpaceLeft,
        error.AccessDenied => error.AccessDenied,
        error.ReadOnlyFileSystem => error.ReadOnlyFileSystem,
        error.FileTooBig => error.FileTooBig,
        else => null,
    };
}

fn faultFromCode(code: u8) ?storage.IoFault {
    return switch (std.enums.fromInt(FaultCode, code) orelse .io) {
        .none => null,
        .io => error.Io,
        .no_space => error.NoSpaceLeft,
        .access_denied => error.AccessDenied,
        .read_only => error.ReadOnlyFileSystem,
        .too_big => error.FileTooBig,
    };
}

fn hasBlobRefs(bodies: []const schema.Body) bool {
    for (bodies) |body| {
        if (body.blobRefs().len > 0) return true;
    }
    return false;
}

fn copyBlobFrom(env: *const Env, to: storage.File, from: std.Io.File, len: u64) AppendError![schema.blob_hash_len]u8 {
    const s = env.s;
    const buffer = try env.gpa.alloc(u8, @intCast(@min(len, Session.blob_copy_chunk_bytes)));
    defer env.gpa.free(buffer);
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    var offset: u64 = 0;
    while (offset < len) {
        const want: usize = @intCast(@min(len - offset, buffer.len));
        const got = from.readPositional(s.io, &.{buffer[0..want]}, offset) catch return error.Io;
        if (got == 0) return error.Io;
        hasher.update(buffer[0..got]);
        s.writeAt(to, buffer[0..got], offset) catch |io_err| return storage.ioFault(io_err);
        offset += got;
    }
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    return std.fmt.bytesToHex(digest, .lower);
}

fn copyBlob(env: *const Env, source: storage.Dir, target: storage.Dir, name: []const u8) AppendError!void {
    const s = env.s;
    const gpa = env.gpa;
    const from = s.openFile(source, name, .read_only) catch |io_err| return storage.ioFault(io_err);
    defer s.closeFile(from);
    const len = s.length(from) catch |io_err| return storage.ioFault(io_err);
    if (len > max_blob_bytes) return error.Io;
    const bytes = try gpa.alloc(u8, @intCast(len));
    defer gpa.free(bytes);
    if ((s.readAt(from, bytes, 0) catch |io_err| return storage.ioFault(io_err)) != bytes.len) return error.Io;
    const to = s.createReadOnlyFile(target, name) catch |io_err| return storage.ioFault(io_err);
    defer s.closeFile(to);
    s.writeAt(to, bytes, 0) catch |io_err| return storage.ioFault(io_err);
    s.sync(to) catch |io_err| return storage.ioFault(io_err);
}

fn isActivity(body: schema.Body) bool {
    return switch (body) {
        .turn_interrupted => |interrupted| interrupted.reason != .crash,
        else => isActivityKind(body),
    };
}

fn isActivityKind(kind: schema.Kind) bool {
    return switch (kind) {
        .turn_started, .item, .turn_committed, .turn_cancelling => true,
        else => false,
    };
}

fn changesListing(events: []const fold.Event) bool {
    for (events) |event| switch (event) {
        .set => |s| if (s.key == .title or s.key == .workspace or s.key == .language) return true,
        else => {},
    };
    return false;
}

fn isMessage(message_types: []const []const u8, body: schema.Body) bool {
    return switch (body) {
        .item => |piece| isMessageType(message_types, piece.type),
        else => false,
    };
}

fn isMessageType(message_types: []const []const u8, item_type: []const u8) bool {
    for (message_types) |name| {
        if (std.mem.eql(u8, name, item_type)) return true;
    }
    return false;
}

fn hasMessage(message_types: []const []const u8, bodies: []const schema.Body) bool {
    for (bodies) |body| {
        if (isMessage(message_types, body)) return true;
    }
    return false;
}

fn hasActivity(bodies: []const schema.Body) bool {
    for (bodies) |body| {
        if (isActivity(body)) return true;
    }
    return false;
}

fn startsTurn(events: []const fold.Event) bool {
    for (events) |event| {
        if (event == .turn_started) return true;
    }
    return false;
}

fn hasTurnStart(bodies: []const schema.Body) bool {
    for (bodies) |body| {
        if (body == .turn_started) return true;
    }
    return false;
}

fn needsSync(bodies: []const schema.Body) bool {
    for (bodies) |body| switch (body) {
        .turn_committed, .turn_interrupted, .turn_cancelling, .child_spawned, .child_finished => return true,
        .set => |s| switch (s.key) {
            .permissions, .usage, .moved_files => return true,
            .prefs, .title, .workspace, .language, .client_prompt, .tool_identities, .compaction_records, .v1_source => {},
        },
        .input_accepted, .input_delivered, .input_withdrawn => {},
        else => {},
    };
    return false;
}

const NewOptions = struct {
    workspace: []const u8,
    role: schema.Role = .root,
    host: schema.Host,
    parent: ?[]const u8 = null,
    forked_from: ?schema.ForkOrigin = null,
    id: ?[]const u8 = null,
    created_ms: ?u64 = null,
    import: bool = false,
};

pub fn openNew(env: *const Env, options: NewOptions) error{OutOfMemory}!*Session {
    const gpa = env.gpa;
    var fresh_id: [schema.new_id_len]u8 = undefined;
    const id_ = options.id orelse blk: {
        schema.newId(env.s.io, &fresh_id);
        break :blk &fresh_id;
    };
    var identity = try Identity.fromCreated(gpa, .{
        .id = id_,
        .workspace = options.workspace,
        .role = options.role,
        .host = options.host,
        .parent = options.parent,
        .forked_from = options.forked_from,
    });
    errdefer identity.deinit(gpa);
    const session = try gpa.create(Session);
    session.* = .{ .env = env, .identity = identity, .phase = .held, .created_ms = options.created_ms, .import = options.import };
    session.observe(.opened_new);
    return session;
}

const ResumeOptions = struct {
    id: []const u8,
    workspace: []const u8,
    host: schema.Host,
    parent: ?[]const u8 = null,
    lock_wait_ms: ?u64 = null,
};

pub fn openResume(env: *const Env, options: ResumeOptions) OpenError!*Session {
    var parts = try openParts(env, options);
    const session = env.gpa.create(Session) catch {
        parts.deinit(env);
        return error.OutOfMemory;
    };
    session.* = .{
        .env = env,
        .identity = parts.loaded.identity,
        .state = parts.loaded.state,
        .phase = .{ .live = .{ .dir = parts.dir, .log = parts.log, .lock = parts.lock } },
        .snapshot_base = parts.loaded.snapshot_end,
        .created_ms = parts.loaded.created_ms,
        .updated_ms = parts.loaded.updated_ms,
    };
    session.written_seq.store(session.env.s.io, session.state.last_seq);
    session.setSyncFile(parts.log.file, session.state.last_seq);
    repair(session, options.workspace) catch |err| {
        session.abandon();
        return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => |io_err| storage.ioFault(io_err),
        };
    };
    return session;
}

const Parts = struct {
    dir: storage.Dir,
    lock: storage.File,
    log: Log,
    loaded: Loaded,

    fn deinit(p: *Parts, env: *const Env) void {
        p.loaded.deinit(env.gpa);
        p.log.close();
        env.s.closeFile(p.lock);
        env.s.closeDir(p.dir);
    }
};

fn openParts(env: *const Env, options: ResumeOptions) OpenError!Parts {
    const s = env.s;
    const gpa = env.gpa;
    if (!schema.validId(options.id)) return error.NotFound;
    const dir = s.openDir(env.root, options.id) catch |err| return switch (err) {
        error.NotFound => error.NotFound,
        else => |io_err| storage.ioFault(io_err),
    };
    errdefer s.closeDir(dir);
    const lock = s.openFile(dir, "lock", .read_write) catch |err| return switch (err) {
        error.NotFound => error.Corrupt,
        else => |io_err| storage.ioFault(io_err),
    };
    errdefer s.closeFile(lock);
    const locked = !env.isPlanted(.skip_flock);
    if (locked) {
        try acquireLock(env, lock, options.lock_wait_ms orelse env.options.lock_wait_ms);
        s.writeLockPid(lock, currentPid());
    }
    errdefer if (locked) s.clearLockPid(lock);

    var opened = Log.open(gpa, s, dir, "log.jsonl", .read_write, .{}) catch |err| return switch (err) {
        error.NotFound => error.Corrupt,
        error.OutOfMemory => error.OutOfMemory,
        else => |io_err| storage.ioFault(io_err),
    };
    errdefer opened.log.close();
    if (opened.cut_bytes > 0) diag.report(env.diagnostics, .{
        .kind = .torn_tail_cut,
        .session_id = options.id,
        .count = opened.cut_bytes,
        .offset = opened.log.end,
    });
    switch (opened.verdict) {
        .clean, .torn => {},
        .corrupt => |c| {
            diag.report(env.diagnostics, .{ .kind = .opened_read_only, .session_id = options.id, .offset = c.at });
            return error.Corrupt;
        },
        .newer_version => |n| {
            diag.report(env.diagnostics, .{ .kind = .opened_read_only, .session_id = options.id, .offset = n.at });
            return error.UnsupportedVersion;
        },
    }
    if (opened.log.lineCount() == 0) return error.Corrupt;

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    var damaged_at: u64 = 0;
    var loaded = loadFolded(env, &arena_state, opened.log.file, opened.log.end, &damaged_at) catch |err| {
        if (err == error.Corrupt) diag.report(env.diagnostics, .{
            .kind = .opened_read_only,
            .session_id = options.id,
            .offset = damaged_at,
        });
        return err;
    };
    errdefer loaded.deinit(gpa);
    if (!std.mem.eql(u8, loaded.identity.id, options.id)) return error.Corrupt;
    if (loaded.identity.role == .child) {
        const parent = options.parent orelse return error.ChildSession;
        const own = loaded.identity.parent orelse return error.ChildSession;
        if (!std.mem.eql(u8, parent, own)) return error.ChildSession;
    }
    return .{ .dir = dir, .lock = lock, .log = opened.log, .loaded = loaded };
}

fn acquireLock(env: *const Env, lock: storage.File, wait_ms: u64) OpenError!void {
    const io = env.s.io;
    const wait: lock_wait.Wait = .{ .budget_ms = wait_ms, .retry_ms = session_lock_retry_ms };
    const started = std.Io.Timestamp.now(io, .awake);
    var sleeps: u64 = 0;
    while (true) : (sleeps += 1) {
        if (env.s.tryLock(lock) catch |io_err| return storage.ioFault(io_err)) return;
        const elapsed_ms = lock_wait.elapsedMs(started, std.Io.Timestamp.now(io, .awake));
        switch (lock_wait.afterFailedTry(wait, elapsed_ms, sleeps)) {
            .give_up => return error.Busy,
            .sleep_ms => |ms| io.sleep(.fromMilliseconds(@intCast(ms)), .awake) catch return error.Busy,
        }
    }
}

const Loaded = struct {
    identity: Identity,
    state: fold.State,
    snapshot_end: u64,
    created_ms: u64,
    updated_ms: u64,

    fn deinit(l: *Loaded, gpa: std.mem.Allocator) void {
        l.identity.deinit(gpa);
        l.state.deinit(gpa);
    }
};

fn loadFolded(env: *const Env, arena_state: *std.heap.ArenaAllocator, file: storage.File, end: u64, damaged_at: *u64) OpenError!Loaded {
    const gpa = env.gpa;
    const arena = arena_state.allocator();
    var first = log_mod.ForwardReader.init(gpa, env.s, file, 0, end, 1);
    defer first.deinit();
    const line1 = (first.next() catch |err| {
        damaged_at.* = first.damaged_at orelse 0;
        return mapRead(err);
    }) orelse return error.Corrupt;
    if (line1.header.kind != .session_created) return error.Corrupt;
    const created = schema.parseBody(arena, .session_created, line1.body()) catch |err| return corruptBody(err);
    var identity = try Identity.fromCreated(gpa, created.session_created);
    errdefer identity.deinit(gpa);
    const line1_end = line1.offset + line1.bytes.len;

    var line_arena = std.heap.ArenaAllocator.init(gpa);
    defer line_arena.deinit();
    var snapshot: ?struct { seq: u64, end: u64, state: []const u8 } = null;
    var message_ms: ?u64 = null;
    {
        var back = log_mod.BackwardReader.init(gpa, env.s, file, end);
        defer back.deinit();
        while (back.next() catch |err| {
            damaged_at.* = back.damaged_at orelse 0;
            return mapRead(err);
        }) |line| {
            if (line.offset < line1_end) break;
            const kind = line.header.kind orelse continue;
            if (message_ms == null and kind == .item) {
                _ = line_arena.reset(.retain_capacity);
                const body = schema.parseBody(line_arena.allocator(), .item, line.body()) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.BadBody => if (snapshot == null) return error.Corrupt else continue,
                };
                if (isMessage(env.options.message_types, body)) message_ms = line.header.ts_ms;
            }
            if (snapshot == null and kind == .snapshot) {
                const body = schema.parseBody(arena, .snapshot, line.body()) catch |err| return corruptBody(err);
                snapshot = .{ .seq = line.header.seq, .end = line.offset + line.bytes.len, .state = body.snapshot.state };
            }
            if (snapshot != null and message_ms != null) break;
        }
    }

    var state: fold.State = .{};
    errdefer state.deinit(gpa);
    const fork_seq = identity.forkSeq();
    var from = line1_end;
    var expected: u64 = 2;
    state.last_seq = 1;
    if (snapshot) |snap| {
        state = fold.decodeState(gpa, arena, snap.state) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.BadBody => error.Corrupt,
        };
        if (snap.seq <= fork_seq) state.clearChildren(gpa);
        state.last_seq = snap.seq;
        from = snap.end;
        expected = snap.seq + 1;
    }
    const created_ms = line1.header.ts_ms;
    var tail = log_mod.ForwardReader.init(gpa, env.s, file, from, end, expected);
    defer tail.deinit();
    while (tail.next() catch |err| {
        damaged_at.* = tail.damaged_at orelse 0;
        return mapRead(err);
    }) |line| {
        _ = line_arena.reset(.retain_capacity);
        const kind = line.header.kind orelse {
            state.last_seq = line.header.seq;
            state.clean_exit = false;
            continue;
        };
        const body = schema.parseBody(line_arena.allocator(), kind, line.body()) catch |err| return corruptBody(err);
        try fold.apply(gpa, &state, fork_seq, .{ .seq = line.header.seq, .offset = line.offset, .body = body });
    }
    return .{
        .identity = identity,
        .state = state,
        .snapshot_end = if (snapshot) |snap| snap.end else 0,
        .created_ms = created_ms,
        .updated_ms = @max(message_ms orelse created_ms, created_ms),
    };
}

fn corruptBody(err: schema.BodyError) error{ Corrupt, OutOfMemory } {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.BadBody => error.Corrupt,
    };
}

fn mapRead(err: log_mod.ReadError) OpenError {
    return switch (err) {
        error.Corrupt => error.Corrupt,
        error.OutOfMemory => error.OutOfMemory,
        else => |io_err| storage.ioFault(io_err),
    };
}

fn endReason(state: *const fold.State, otherwise: schema.Reason) schema.Reason {
    return if (state.open_turn_cancelling) .cancel else otherwise;
}

fn repair(session: *Session, workspace: []const u8) AppendError!void {
    const gpa = session.env.gpa;
    const live = &session.phase.live;
    const ts = session.timestamp();
    if (session.state.open_turn) |turn| {
        try session.writeBodies(live, &.{.{ .turn_interrupted = .{ .turn = turn, .reason = endReason(&session.state, .crash) } }}, ts, .interrupt_repair);
    }
    session.observe(.reopened);
    var finished: std.ArrayList(schema.Body) = .empty;
    defer finished.deinit(gpa);
    for (session.state.children.items) |child| {
        if (!child.open) continue;
        const has_log = childHasLog(session.env, child.id);
        try finished.append(gpa, .{ .child_finished = .{
            .child = child.id,
            .work_id = child.work_id,
            .outcome = if (has_log) .interrupted else .lost,
        } });
    }
    if (finished.items.len > 0) {
        var copies = std.heap.ArenaAllocator.init(gpa);
        defer copies.deinit();
        for (finished.items) |*body| {
            body.child_finished.child = try copies.allocator().dupe(u8, body.child_finished.child);
            body.child_finished.work_id = try copies.allocator().dupe(u8, body.child_finished.work_id);
        }
        if (session.env.isPlanted(.repair_marks_child_twice)) {
            const twice = finished.items[0];
            try finished.append(gpa, twice);
        }
        try session.writeBodies(live, finished.items, ts, .child_repair);
    }
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const saved = try savedWorkspace(&session.state, scratch.allocator());
    const unreadable = saved == null and session.state.workspace != null;
    if (unreadable or !std.mem.eql(u8, saved orelse session.identity.workspace, workspace)) {
        var value: std.ArrayList(u8) = .empty;
        defer value.deinit(gpa);
        try schema.appendJsonString(gpa, &value, workspace);
        try session.writeBodies(live, &.{.{ .set = .{ .key = .workspace, .value = value.items } }}, ts, .workspace_repair);
    }
    try session.syncThrough(session.state.last_seq);
}

pub fn currentWorkspace(state: *const fold.State, created_in: []const u8, arena: std.mem.Allocator) error{OutOfMemory}![]const u8 {
    return (try savedWorkspace(state, arena)) orelse created_in;
}

fn savedWorkspace(state: *const fold.State, arena: std.mem.Allocator) error{OutOfMemory}!?[]const u8 {
    const raw = state.workspace orelse return null;
    return schema.jsonText(arena, raw);
}

fn childHasLog(env: *const Env, child: []const u8) bool {
    if (!schema.validId(child)) return false;
    const dir = env.s.openDir(env.root, child) catch return false;
    defer env.s.closeDir(dir);
    _ = env.s.stat(dir, "log.jsonl") catch return false;
    return true;
}

pub const Cursor = struct {
    offset: u64,
    seq: u64,
};

pub const From = union(enum) { start, end, at: Cursor };
pub const Direction = enum { forward, backward };

pub const Entry = struct {
    seq: u64,
    offset: u64,
    ts_ms: u64,
    kind: ?schema.Kind,
    kind_name: []const u8,
    body: ?schema.Body,
};

pub const Page = struct {
    arena: std.heap.ArenaAllocator,
    entries: []Entry,
    next: ?Cursor,
    damaged: bool,

    pub fn deinit(page: *Page) void {
        page.arena.deinit();
    }
};

const ReadError = error{ NotFound, OutOfMemory } || storage.IoFault;

pub fn readPage(
    env: *const Env,
    gpa: std.mem.Allocator,
    id_: []const u8,
    from: From,
    direction: Direction,
    limit: usize,
) ReadError!Page {
    const s = env.s;
    if (!schema.validId(id_)) return error.NotFound;
    const dir = s.openDir(env.root, id_) catch |err| return switch (err) {
        error.NotFound => error.NotFound,
        else => |io_err| storage.ioFault(io_err),
    };
    defer s.closeDir(dir);
    const file = s.openFile(dir, "log.jsonl", .read_only) catch |err| return switch (err) {
        error.NotFound => error.NotFound,
        else => |io_err| storage.ioFault(io_err),
    };
    defer s.closeFile(file);
    const len = s.length(file) catch |io_err| return storage.ioFault(io_err);
    const end = log_mod.lastLineEnd(s, file, len) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => |io_err| storage.ioFault(io_err),
    };
    return readLines(s, gpa, file, end, from, direction, limit);
}

const max_raw_page_entries = 1024;

fn readLines(
    s: storage.Storage,
    gpa: std.mem.Allocator,
    file: storage.File,
    end: u64,
    from: From,
    direction: Direction,
    limit: usize,
) (error{OutOfMemory} || storage.IoFault)!Page {
    var page: Page = .{ .arena = .init(gpa), .entries = &.{}, .next = null, .damaged = false };
    errdefer page.arena.deinit();
    const arena = page.arena.allocator();
    const first_capacity: usize = @min(limit, max_raw_page_entries);
    const first_memory = arena.rawAlloc(first_capacity * @sizeOf(Entry), .of(Entry), @returnAddress()) orelse return error.OutOfMemory;
    const first_entries: [*]Entry = @ptrCast(@alignCast(first_memory));
    var entries: std.ArrayList(Entry) = .initBuffer(first_entries[0..first_capacity]);
    switch (direction) {
        .forward => {
            const at: Cursor = switch (from) {
                .start => .{ .offset = 0, .seq = 1 },
                .end => return page,
                .at => |c| c,
            };
            var reader = log_mod.ForwardReader.init(gpa, s, file, at.offset, end, at.seq);
            defer reader.deinit();
            var last: ?Cursor = null;
            while (entries.items.len < limit) {
                const line = reader.next() catch |err| switch (err) {
                    error.Corrupt => {
                        page.damaged = true;
                        break;
                    },
                    error.OutOfMemory => return error.OutOfMemory,
                    else => |io_err| return storage.ioFault(io_err),
                } orelse break;
                try entries.append(arena, try copyEntry(arena, line));
                last = .{ .offset = line.offset + line.bytes.len, .seq = line.header.seq + 1 };
            }
            if (!page.damaged and entries.items.len == limit) {
                if (last) |c| if (c.offset < end) {
                    page.next = c;
                };
            }
        },
        .backward => {
            var reader = switch (from) {
                .start => return page,
                .end => log_mod.BackwardReader.init(gpa, s, file, end),
                .at => |c| blk: {
                    var r = log_mod.BackwardReader.init(gpa, s, file, c.offset);
                    r.expected_seq = if (c.seq > 1) c.seq - 1 else null;
                    break :blk r;
                },
            };
            defer reader.deinit();
            var oldest: ?Cursor = null;
            while (entries.items.len < limit) {
                const line = reader.next() catch |err| switch (err) {
                    error.Corrupt => {
                        page.damaged = true;
                        break;
                    },
                    error.OutOfMemory => return error.OutOfMemory,
                    else => |io_err| return storage.ioFault(io_err),
                } orelse break;
                try entries.append(arena, try copyEntry(arena, line));
                oldest = .{ .offset = line.offset, .seq = line.header.seq };
            }
            if (!page.damaged and entries.items.len == limit) {
                if (oldest) |c| if (c.offset > 0) {
                    page.next = c;
                };
            }
        },
    }
    page.entries = entries.items;
    return page;
}

fn copyEntry(arena: std.mem.Allocator, line: log_mod.Line) error{OutOfMemory}!Entry {
    const bytes = (arena.rawAlloc(line.bytes.len, .@"1", @returnAddress()) orelse return error.OutOfMemory)[0..line.bytes.len];
    @memcpy(bytes, line.bytes);
    var header = line.header;
    header.kind_name = bytes[@intFromPtr(header.kind_name.ptr) - @intFromPtr(line.bytes.ptr) ..][0..header.kind_name.len];
    const kind = header.kind;
    const body: ?schema.Body = if (kind) |k|
        schema.parseLineBody(arena, k, bytes) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.BadBody => null,
        }
    else
        null;
    return .{ .seq = header.seq, .offset = line.offset, .ts_ms = header.ts_ms, .kind = kind, .kind_name = header.kind_name, .body = body };
}

const BlobError = error{ NotFound, Corrupt, OutOfMemory } || storage.IoFault;

pub fn readBlob(env: *const Env, gpa: std.mem.Allocator, id_: []const u8, hash: []const u8) BlobError![]u8 {
    const s = env.s;
    if (!schema.validId(id_) or !schema.validBlobHash(hash)) return error.NotFound;
    const dir = s.openDir(env.root, id_) catch |err| return notFoundOr(err);
    defer s.closeDir(dir);
    const blobs = s.openDir(dir, "blobs") catch |err| return notFoundOr(err);
    defer s.closeDir(blobs);
    return readBlobIn(s, blobs, gpa, hash);
}

fn readBlobIn(s: storage.Storage, blobs: storage.Dir, gpa: std.mem.Allocator, hash: []const u8) BlobError![]u8 {
    const file = s.openFile(blobs, hash, .read_only) catch |err| return notFoundOr(err);
    defer s.closeFile(file);
    const len = s.length(file) catch |io_err| return storage.ioFault(io_err);
    if (len > max_blob_bytes) return error.Corrupt;
    const bytes = try gpa.alloc(u8, @intCast(len));
    errdefer gpa.free(bytes);
    if ((s.readAt(file, bytes, 0) catch |io_err| return storage.ioFault(io_err)) != bytes.len) return error.Io;
    const actual = schema.blobHash(bytes);
    if (!std.mem.eql(u8, &actual, hash)) return error.Corrupt;
    return bytes;
}

pub fn blobExists(env: *const Env, id_: []const u8, hash: []const u8) (error{NotFound} || storage.IoFault)!void {
    const s = env.s;
    if (!schema.validId(id_) or !schema.validBlobHash(hash)) return error.NotFound;
    const dir = s.openDir(env.root, id_) catch |err| return notFoundOr(err);
    defer s.closeDir(dir);
    const blobs = s.openDir(dir, "blobs") catch |err| return notFoundOr(err);
    defer s.closeDir(blobs);
    return blobFileIn(s, blobs, hash);
}

fn blobFileIn(s: storage.Storage, blobs: storage.Dir, hash: []const u8) (error{NotFound} || storage.IoFault)!void {
    const st = s.stat(blobs, hash) catch |err| return notFoundOr(err);
    if (st.kind != .file) return error.NotFound;
}

fn notFoundOr(err: storage.Error) (error{NotFound} || storage.IoFault) {
    return if (err == error.NotFound) error.NotFound else error.Io;
}

fn blobIsWhole(env: *const Env, id_: []const u8, hash: []const u8) (error{OutOfMemory} || storage.IoFault)!bool {
    const bytes = readBlob(env, env.gpa, id_, hash) catch |err| switch (err) {
        error.NotFound, error.Corrupt => return false,
        else => |e| return e,
    };
    env.gpa.free(bytes);
    return true;
}

pub const ForkPoint = union(enum) {
    turn: u64,
    last_good,
};

const ForkOptions = struct {
    source: []const u8,
    at: ForkPoint,
    workspace: []const u8,
    host: schema.Host,
};

pub const ChildCopy = struct {
    id: []const u8,
    work_id: []const u8,
    outcome: schema.Outcome,
    spawn_data: ?[]const u8 = null,
    finish_data: ?[]const u8 = null,
};

const Forked = struct {
    session: *Session,
    copies: []*Session,
};

const ForkError = OpenError || error{InvalidForkPoint};

const SourceLog = struct {
    dir: storage.Dir,
    file: storage.File,
    end: u64,

    fn open(env: *const Env, id_: []const u8) ForkError!SourceLog {
        const s = env.s;
        if (!schema.validId(id_)) return error.NotFound;
        const dir = s.openDir(env.root, id_) catch |err| return notFoundOr(err);
        errdefer s.closeDir(dir);
        const file = s.openFile(dir, "log.jsonl", .read_only) catch |err| return switch (err) {
            error.NotFound => error.Corrupt,
            else => |io_err| storage.ioFault(io_err),
        };
        errdefer s.closeFile(file);
        const len = s.length(file) catch |io_err| return storage.ioFault(io_err);
        const end = log_mod.lastLineEnd(s, file, len) catch |err| return mapRead(err);
        return .{ .dir = dir, .file = file, .end = end };
    }

    fn close(self: SourceLog, s: storage.Storage) void {
        s.closeFile(self.file);
        s.closeDir(self.dir);
    }
};

pub fn openForkWithChildren(env: *const Env, options: ForkOptions, children: []const ChildCopy) ForkError!Forked {
    const s = env.s;
    const gpa = env.gpa;
    const source_log = try SourceLog.open(env, options.source);
    defer source_log.close(s);
    const src_dir = source_log.dir;
    const src = source_log.file;
    const end = source_log.end;
    const point = try findForkPoint(env, options.source, src, end, options.at);

    const session = try openNew(env, .{
        .workspace = options.workspace,
        .host = options.host,
        .forked_from = .{ .id = options.source, .seq = point.seq },
    });
    errdefer {
        session.phase = .closed;
        session.destroy();
    }
    const copies = try gpa.alloc(*Session, children.len);
    var made: usize = 0;
    errdefer {
        const published = if (s.stat(env.root, session.identity.id)) |_| true else |_| false;
        for (copies[0..made]) |copy| {
            if (published) {
                copy.close() catch {};
                copy.destroy();
            } else discardCopy(env, copy);
        }
        gpa.free(copies);
    }
    for (children) |child| {
        copies[made] = try openChildCopy(env, .{
            .source = child.id,
            .parent = session.identity.id,
            .workspace = options.workspace,
            .cut_ms = point.ts_ms,
        });
        made += 1;
    }
    session.batch.clearRetainingCapacity();
    session.bounds.clearRetainingCapacity();
    const created = env.nowMs();
    session.frameMarked(1, created, .{ .session_created = session.identity.created() }) catch |err| return forkError(err);
    session.created_ms = created;
    const copied = try gpa.alloc(u8, @intCast(point.end - point.line1_end));
    defer gpa.free(copied);
    if ((s.readAt(src, copied, point.line1_end) catch |io_err| return storage.ioFault(io_err)) != copied.len) return error.Io;
    var seq = point.seq;
    copyFolded(session, copied, point.seq, &seq, created) catch |err| return forkError(err);
    for (children, copies) |child, copy| {
        const ids: schema.Body.WorkItem = .{ .child = copy.identity.id, .work_id = child.work_id, .data = child.spawn_data };
        seq += 1;
        session.frameFolded(seq, created, .{ .child_spawned = ids }, point.seq) catch |err| return forkError(err);
        seq += 1;
        session.frameFolded(seq, created, .{ .child_finished = .{
            .child = ids.child,
            .work_id = ids.work_id,
            .outcome = child.outcome,
            .data = child.finish_data,
        } }, point.seq) catch |err| return forkError(err);
    }
    const blobs = s.openDir(src_dir, "blobs") catch |err| switch (err) {
        error.NotFound => null,
        else => |io_err| return storage.ioFault(io_err),
    };
    defer if (blobs) |b| s.closeDir(b);
    const live = session.stage(blobs) catch |err| return forkError(err);
    session.phase = .{ .live = live };
    session.wrote(created);
    session.written_seq.store(session.env.s.io, seq);
    session.setSyncFile(live.log.file, seq);
    return .{ .session = session, .copies = copies };
}

fn discardCopy(env: *const Env, copy: *Session) void {
    var id_buffer: [schema.new_id_len]u8 = undefined;
    const id_ = id_buffer[0..copy.identity.id.len];
    @memcpy(id_, copy.identity.id);
    copy.close() catch {};
    copy.destroy();
    trashSession(env, id_) catch return;
    purgeTrashed(env, id_) catch {};
}

const ChildCopyOptions = struct {
    source: []const u8,
    parent: []const u8,
    workspace: []const u8,
    cut_ms: u64,
};

fn openChildCopy(env: *const Env, options: ChildCopyOptions) ForkError!*Session {
    const s = env.s;
    const gpa = env.gpa;
    const source_log = try SourceLog.open(env, options.source);
    defer source_log.close(s);
    const src_dir = source_log.dir;
    const src = source_log.file;
    const end = source_log.end;
    const cut = try findChildCut(env, options.source, src, end, options.cut_ms);

    const session = try openNew(env, .{
        .workspace = options.workspace,
        .role = .child,
        .host = .child,
        .parent = options.parent,
        .forked_from = .{ .id = options.source, .seq = cut.seq },
    });
    errdefer {
        session.phase = .closed;
        session.destroy();
    }
    session.batch.clearRetainingCapacity();
    session.bounds.clearRetainingCapacity();
    const created = env.nowMs();
    session.frameMarked(1, created, .{ .session_created = session.identity.created() }) catch |err| return forkError(err);
    session.created_ms = created;
    const copied = try gpa.alloc(u8, @intCast(cut.end - cut.line1_end));
    defer gpa.free(copied);
    if ((s.readAt(src, copied, cut.line1_end) catch |io_err| return storage.ioFault(io_err)) != copied.len) return error.Io;
    var seq = cut.seq;
    copyFolded(session, copied, cut.seq, &seq, cut.ts_ms) catch |err| return forkError(err);
    if (session.state.open_turn) |turn| {
        seq += 1;
        session.frameFolded(seq, cut.ts_ms, .{ .turn_interrupted = .{ .turn = turn, .reason = .cancel } }, cut.seq) catch |err| return forkError(err);
    }
    const blobs = s.openDir(src_dir, "blobs") catch |err| switch (err) {
        error.NotFound => null,
        else => |io_err| return storage.ioFault(io_err),
    };
    defer if (blobs) |b| s.closeDir(b);
    const live = session.stage(blobs) catch |err| return forkError(err);
    session.phase = .{ .live = live };
    session.wrote(created);
    session.written_seq.store(session.env.s.io, seq);
    session.setSyncFile(live.log.file, seq);
    return session;
}

fn findChildCut(env: *const Env, source: []const u8, src: storage.File, end: u64, cut_ms: u64) ForkError!ForkPointFound {
    const gpa = env.gpa;
    var reader = log_mod.ForwardReader.init(gpa, env.s, src, 0, end, 1);
    defer reader.deinit();
    const line1 = (reader.next() catch |err| return mapRead(err)) orelse return error.Corrupt;
    if (line1.header.kind != .session_created) return error.Corrupt;
    const line1_end = line1.offset + line1.bytes.len;
    var cut: ForkPointFound = .{ .seq = 1, .end = line1_end, .line1_end = line1_end, .ts_ms = line1.header.ts_ms };
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    while (true) {
        const line = (reader.next() catch |err| switch (err) {
            error.Corrupt => break,
            error.OutOfMemory => return error.OutOfMemory,
            else => |io_err| return storage.ioFault(io_err),
        }) orelse break;
        if (line.header.ts_ms > cut_ms) break;
        if (line.header.kind) |kind| switch (kind) {
            .item, .set => {
                _ = arena.reset(.retain_capacity);
                const body = schema.parseBody(arena.allocator(), kind, line.body()) catch |err| return corruptBody(err);
                var whole = true;
                for (body.blobRefs()) |hash| {
                    if (!try blobIsWhole(env, source, hash)) whole = false;
                }
                if (!whole) break;
            },
            else => {},
        };
        cut = .{ .seq = line.header.seq, .end = line.offset + line.bytes.len, .line1_end = line1_end, .ts_ms = line.header.ts_ms };
    }
    return cut;
}

pub fn stateAt(env: *const Env, source: []const u8, at: ForkPoint) ForkError!fold.State {
    const s = env.s;
    const gpa = env.gpa;
    const source_log = try SourceLog.open(env, source);
    defer source_log.close(s);
    const src = source_log.file;
    const end = source_log.end;
    const point = try findForkPoint(env, source, src, end, at);

    var state: fold.State = .{};
    errdefer state.deinit(gpa);
    var reader = log_mod.ForwardReader.init(gpa, s, src, 0, point.end, 1);
    defer reader.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var fork_seq: u64 = 0;
    while (reader.next() catch |err| return mapRead(err)) |line| {
        const kind = line.header.kind orelse continue;
        _ = arena.reset(.retain_capacity);
        const body = schema.parseBody(arena.allocator(), kind, line.body()) catch |err| return corruptBody(err);
        if (line.header.seq == 1 and body == .session_created) {
            if (body.session_created.forked_from) |origin| fork_seq = origin.seq;
        }
        try fold.apply(gpa, &state, fork_seq, .{ .seq = line.header.seq, .offset = line.offset, .body = body });
    }
    if (fork_seq > 0 and point.seq <= fork_seq) try addCopiesAt(env, src, end, point.seq, fork_seq, &state);
    return state;
}

const max_copy_hops = 64;

fn addCopiesAt(env: *const Env, src: storage.File, end: u64, point_seq: u64, fork_seq: u64, state: *fold.State) ForkError!void {
    const gpa = env.gpa;
    var inherited: fold.State = .{};
    defer inherited.deinit(gpa);
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Registered = struct { id: []const u8, seq: u64 };
    var copies: std.ArrayList(Registered) = .empty;
    var line_arena = std.heap.ArenaAllocator.init(gpa);
    defer line_arena.deinit();
    var reader = log_mod.ForwardReader.init(gpa, env.s, src, 0, end, 1);
    defer reader.deinit();
    while (reader.next() catch |err| return mapRead(err)) |line| {
        const seq = line.header.seq;
        if (seq > point_seq and seq <= fork_seq) continue;
        const kind = line.header.kind orelse continue;
        if (seq > fork_seq and kind != .child_spawned and kind != .child_finished) break;
        _ = line_arena.reset(.retain_capacity);
        const body = schema.parseBody(line_arena.allocator(), kind, line.body()) catch |err| return corruptBody(err);
        if (seq <= point_seq) {
            try fold.apply(gpa, &inherited, 0, .{ .seq = seq, .offset = line.offset, .body = body });
        } else if (body == .child_spawned) {
            try copies.append(arena, .{ .id = try arena.dupe(u8, body.child_spawned.child), .seq = seq });
        }
    }
    for (copies.items) |copy| {
        const stood = (try sourceChildOf(env, arena, &inherited, copy.id)) orelse continue;
        try fold.apply(gpa, state, 0, .{ .seq = copy.seq, .offset = 0, .body = .{ .child_spawned = .{ .child = copy.id, .work_id = stood.work_id, .data = stood.spawn_data } } });
        if (!stood.open) {
            try fold.apply(gpa, state, 0, .{ .seq = copy.seq, .offset = 0, .body = .{ .child_finished = .{ .child = copy.id, .work_id = stood.work_id, .outcome = stood.outcome.?, .data = stood.finish_data } } });
        }
    }
}

fn sourceChildOf(env: *const Env, arena: std.mem.Allocator, inherited: *const fold.State, id: []const u8) ForkError!?fold.Child {
    var at = id;
    for (0..max_copy_hops) |_| {
        const from = (try forkedFromOf(env, arena, at)) orelse return null;
        for (inherited.children.items) |child| {
            if (std.mem.eql(u8, child.id, from)) return child;
        }
        at = from;
    }
    return null;
}

fn forkedFromOf(env: *const Env, arena: std.mem.Allocator, id: []const u8) ForkError!?[]const u8 {
    const log = SourceLog.open(env, id) catch |err| switch (err) {
        error.NotFound, error.Corrupt => return null,
        else => |e| return e,
    };
    defer log.close(env.s);
    var reader = log_mod.ForwardReader.init(env.gpa, env.s, log.file, 0, log.end, 1);
    defer reader.deinit();
    const line = (reader.next() catch |err| return mapRead(err)) orelse return null;
    if (line.header.kind != .session_created) return null;
    const body = schema.parseBody(arena, .session_created, line.body()) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.BadBody => return null,
    };
    const origin = body.session_created.forked_from orelse return null;
    return try arena.dupe(u8, origin.id);
}

fn forkError(err: AppendError) ForkError {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.InvalidTransition, error.SessionClosed, error.TooLarge => error.Io,
        else => |io_err| storage.ioFault(io_err),
    };
}

const ForkPointFound = struct {
    seq: u64,
    end: u64,
    line1_end: u64,
    ts_ms: u64,
};

fn findForkPoint(env: *const Env, source: []const u8, src: storage.File, end: u64, at: ForkPoint) ForkError!ForkPointFound {
    const gpa = env.gpa;
    var reader = log_mod.ForwardReader.init(gpa, env.s, src, 0, end, 1);
    defer reader.deinit();
    const line1 = (reader.next() catch |err| return mapRead(err)) orelse return error.Corrupt;
    if (line1.header.kind != .session_created) return error.Corrupt;
    const line1_end = line1.offset + line1.bytes.len;
    var before_first_turn: ForkPointFound = .{ .seq = 1, .end = line1_end, .line1_end = line1_end, .ts_ms = line1.header.ts_ms };
    var turn_seen = false;
    var last_end: ?ForkPointFound = null;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    while (true) {
        const line = (reader.next() catch |err| switch (err) {
            error.Corrupt => break,
            error.OutOfMemory => return error.OutOfMemory,
            else => |io_err| return storage.ioFault(io_err),
        }) orelse break;
        const here: ForkPointFound = .{ .seq = line.header.seq, .end = line.offset + line.bytes.len, .line1_end = line1_end, .ts_ms = line.header.ts_ms };
        const kind = line.header.kind orelse continue;
        switch (kind) {
            .turn_started => turn_seen = true,
            .item, .set => {
                _ = arena.reset(.retain_capacity);
                const body = schema.parseBody(arena.allocator(), kind, line.body()) catch |err| return corruptBody(err);
                var whole = true;
                for (body.blobRefs()) |hash| {
                    if (!try blobIsWhole(env, source, hash)) whole = false;
                }
                if (!whole) break;
            },
            .turn_committed, .turn_interrupted => {
                _ = arena.reset(.retain_capacity);
                const body = schema.parseBody(arena.allocator(), kind, line.body()) catch |err| return corruptBody(err);
                const turn = switch (body) {
                    .turn_committed => |t| t.turn,
                    .turn_interrupted => |t| t.turn,
                    else => unreachable,
                };
                last_end = here;
                if (at == .turn and at.turn == turn) return here;
            },
            else => {},
        }
        if (!turn_seen) before_first_turn = here;
    }
    return switch (at) {
        .turn => |turn| if (turn == 0) before_first_turn else error.InvalidForkPoint,
        .last_good => last_end orelse error.InvalidForkPoint,
    };
}

fn copyFolded(
    session: *Session,
    copied: []const u8,
    fork_seq: u64,
    seq: *u64,
    withdraw_ts_ms: u64,
) AppendError!void {
    const gpa = session.env.gpa;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var encoded: std.ArrayList(u8) = .empty;
    defer encoded.deinit(gpa);
    var accepted_ids: std.ArrayList(u64) = .empty;
    defer accepted_ids.deinit(gpa);
    var settled_ids: std.AutoHashMapUnmanaged(u64, void) = .empty;
    defer settled_ids.deinit(gpa);
    var at: usize = 0;
    while (std.mem.findScalarPos(u8, copied, at, '\n')) |nl| : (at = nl + 1) {
        _ = arena.reset(.retain_capacity);
        const source_line = copied[at .. nl + 1];
        const source_header = log_mod.checkLine(source_line) catch |io_err| return storage.ioFault(io_err);
        const start = session.batch.items.len;
        if (source_header.kind == .snapshot) {
            encoded.clearRetainingCapacity();
            try session.frameMarked(source_header.seq, source_header.ts_ms, try session.snapshotBody(&encoded));
        } else {
            try session.batch.appendSlice(gpa, source_line);
            try session.bounds.append(gpa, session.batch.items.len);
        }
        const line = session.batch.items[start..];
        const header = log_mod.checkLine(line) catch |io_err| return storage.ioFault(io_err);
        if (header.kind) |kind| {
            const body = schema.parseBody(arena.allocator(), kind, log_mod.lineBody(line, header)) catch |err| return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                error.BadBody => error.Io,
            };
            switch (body) {
                .input_accepted => |a| try accepted_ids.append(gpa, a.id),
                .input_delivered, .input_withdrawn => |r| try settled_ids.put(gpa, r.id, {}),
                else => {},
            }
            try fold.apply(gpa, &session.state, fork_seq, .{ .seq = header.seq, .offset = start, .body = body });
            if (kind == .snapshot) session.snapshot_base = session.batch.items.len;
        } else {
            session.state.last_seq = header.seq;
        }
    }
    for (accepted_ids.items) |input_id| {
        const entry = try settled_ids.getOrPut(gpa, input_id);
        if (entry.found_existing) continue;
        seq.* += 1;
        try session.frameFolded(seq.*, withdraw_ts_ms, .{ .input_withdrawn = .{ .id = input_id } }, fork_seq);
    }
    std.debug.assert(session.state.children.items.len == 0);
}

const DeleteError = error{ NotFound, Busy, OutOfMemory } || storage.IoFault;

pub fn childrenOf(env: *const Env, id_: []const u8) DeleteError![][]u8 {
    const s = env.s;
    const gpa = env.gpa;
    if (!schema.validId(id_)) return error.NotFound;
    const dir = s.openDir(env.root, id_) catch |err| return notFoundOr(err);
    defer s.closeDir(dir);
    var children: std.ArrayList([]u8) = .empty;
    errdefer {
        for (children.items) |c| gpa.free(c);
        children.deinit(gpa);
    }
    try collectChildren(env, dir, &children);
    return children.toOwnedSlice(gpa);
}

pub fn trashSession(env: *const Env, id_: []const u8) DeleteError!void {
    const s = env.s;
    if (!schema.validId(id_)) return error.NotFound;
    const dir = s.openDir(env.root, id_) catch |err| return notFoundOr(err);
    var dir_open = true;
    defer if (dir_open) s.closeDir(dir);
    const lock = s.openFile(dir, "lock", .read_write) catch |err| switch (err) {
        error.NotFound => null,
        else => |io_err| return storage.ioFault(io_err),
    };
    defer if (lock) |l| s.closeFile(l);
    if (lock) |l| if (!(s.tryLock(l) catch |io_err| return storage.ioFault(io_err))) return error.Busy;
    const trash = s.ensureDir(env.root, ".trash") catch |io_err| return storage.ioFault(io_err);
    defer s.closeDir(trash);
    s.deleteTree(trash, id_) catch |io_err| return storage.ioFault(io_err);
    s.closeDir(dir);
    dir_open = false;
    s.rename(env.root, id_, trash, id_) catch |err| return notFoundOr(err);
    s.syncDir(env.root) catch |io_err| return storage.ioFault(io_err);
    env.observeCatalog(id_, .trashed);
}

pub fn purgeTrashed(env: *const Env, id_: []const u8) DeleteError!void {
    const s = env.s;
    const trash = s.openDir(env.root, ".trash") catch |err| return notFoundOr(err);
    defer s.closeDir(trash);
    s.deleteTree(trash, id_) catch |io_err| return storage.ioFault(io_err);
    env.observeCatalog(id_, .purged);
}

pub fn discardStaging(env: *const Env, id_: []const u8) storage.IoFault!void {
    const s = env.s;
    const tmp = s.openDir(env.root, ".tmp") catch |err| return switch (err) {
        error.NotFound => {},
        else => |io_err| storage.ioFault(io_err),
    };
    defer s.closeDir(tmp);
    s.deleteTree(tmp, id_) catch |io_err| return storage.ioFault(io_err);
}

pub const LockStatus = union(enum) {
    free,
    busy: ?i64,
};

fn currentPid() i64 {
    if (comptime builtin.target.os.tag == .wasi or builtin.target.os.tag == .freestanding) return 0;
    return std.c.getpid();
}

pub fn lockStatus(env: *const Env, id_: []const u8) DeleteError!LockStatus {
    const s = env.s;
    if (!schema.validId(id_)) return error.NotFound;
    const dir = s.openDir(env.root, id_) catch |err| return notFoundOr(err);
    defer s.closeDir(dir);
    const lock = s.openFile(dir, "lock", .read_write) catch |err| return switch (err) {
        error.NotFound => .free,
        else => |io_err| storage.ioFault(io_err),
    };
    defer s.closeFile(lock);
    if (!(s.tryLock(lock) catch |io_err| return storage.ioFault(io_err))) {
        return .{ .busy = s.readLockPid(lock) };
    }
    s.unlock(lock);
    return .free;
}

pub fn isBusy(env: *const Env, id_: []const u8) DeleteError!bool {
    return switch (try lockStatus(env, id_)) {
        .free => false,
        .busy => true,
    };
}

fn collectChildren(env: *const Env, dir: storage.Dir, out: *std.ArrayList([]u8)) DeleteError!void {
    const s = env.s;
    const gpa = env.gpa;
    const file = s.openFile(dir, "log.jsonl", .read_only) catch |err| return switch (err) {
        error.NotFound => {},
        else => |io_err| storage.ioFault(io_err),
    };
    defer s.closeFile(file);
    const len = s.length(file) catch |io_err| return storage.ioFault(io_err);
    var reader = log_mod.ForwardReader.init(gpa, s, file, 0, len, 1);
    defer reader.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const first = (reader.next() catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Corrupt => return,
        else => |io_err| return storage.ioFault(io_err),
    }) orelse return;
    if (first.header.kind != .session_created) return;
    const created = schema.parseBody(arena.allocator(), .session_created, first.body()) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.BadBody => return,
    };
    const fork_seq: u64 = if (created.session_created.forked_from) |origin| origin.seq else 0;
    while (true) {
        const line = (reader.next() catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Corrupt => break,
            else => |io_err| return storage.ioFault(io_err),
        }) orelse break;
        if (line.header.kind != .child_spawned or line.header.seq <= fork_seq) continue;
        _ = arena.reset(.retain_capacity);
        const body = schema.parseBody(arena.allocator(), .child_spawned, line.body()) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.BadBody => continue,
        };
        const child = body.child_spawned.child;
        for (out.items) |known| {
            if (std.mem.eql(u8, known, child)) break;
        } else {
            const copy = try gpa.dupe(u8, child);
            errdefer gpa.free(copy);
            try out.append(gpa, copy);
        }
    }
}

pub const Verified = struct {
    lines: u64,
    damaged_at: ?u64,
    bad_snapshots: u64,
    bad_blobs: u64 = 0,
    stopped_at: ?u64 = null,
};

pub const VerifyOptions = struct {
    blobs: enum { hash, exists } = .hash,
    stop: ?Stop = null,
};

pub const Stop = struct {
    context: *anyopaque,
    requested: *const fn (context: *anyopaque) bool,

    pub fn now(stop: ?Stop) bool {
        const s = stop orelse return false;
        return s.requested(s.context);
    }
};

const BlobChecker = struct {
    s: storage.Storage,
    session_dir: storage.Dir,
    mode: @FieldType(VerifyOptions, "blobs"),
    folder: union(enum) { unopened, missing, open: storage.Dir } = .unopened,
    seen: std.StringHashMapUnmanaged(void) = .empty,
    names: std.heap.ArenaAllocator,

    fn init(gpa: std.mem.Allocator, s: storage.Storage, session_dir: storage.Dir, mode: @FieldType(VerifyOptions, "blobs")) BlobChecker {
        return .{ .s = s, .session_dir = session_dir, .mode = mode, .names = .init(gpa) };
    }

    fn deinit(c: *BlobChecker, gpa: std.mem.Allocator) void {
        if (c.folder == .open) c.s.closeDir(c.folder.open);
        c.seen.deinit(gpa);
        c.names.deinit();
    }

    fn whole(c: *BlobChecker, gpa: std.mem.Allocator, hash: []const u8) (error{OutOfMemory} || storage.IoFault)!bool {
        if (c.seen.contains(hash)) return true;
        try c.seen.put(gpa, try c.names.allocator().dupe(u8, hash), {});
        if (!schema.validBlobHash(hash)) return false;
        const blobs = switch (c.folder) {
            .open => |dir| dir,
            .missing => return false,
            .unopened => blk: {
                const dir = c.s.openDir(c.session_dir, "blobs") catch |err| switch (err) {
                    error.NotFound => {
                        c.folder = .missing;
                        return false;
                    },
                    else => return error.Io,
                };
                c.folder = .{ .open = dir };
                break :blk dir;
            },
        };
        switch (c.mode) {
            .exists => blobFileIn(c.s, blobs, hash) catch |err| switch (err) {
                error.NotFound => return false,
                else => |e| return e,
            },
            .hash => {
                const bytes = readBlobIn(c.s, blobs, gpa, hash) catch |err| switch (err) {
                    error.NotFound, error.Corrupt => return false,
                    else => |e| return e,
                };
                gpa.free(bytes);
            },
        }
        return true;
    }
};

pub fn verifySession(env: *const Env, id_: []const u8, options: VerifyOptions) OpenError!Verified {
    const s = env.s;
    const gpa = env.gpa;
    if (!schema.validId(id_)) return error.NotFound;
    const dir = s.openDir(env.root, id_) catch |err| return notFoundOr(err);
    defer s.closeDir(dir);
    const file = s.openFile(dir, "log.jsonl", .read_only) catch |err| return notFoundOr(err);
    defer s.closeFile(file);
    const len = s.length(file) catch |io_err| return storage.ioFault(io_err);
    const end = log_mod.lastLineEnd(s, file, len) catch |err| return mapRead(err);
    var reader = log_mod.ForwardReader.init(gpa, s, file, 0, end, 1);
    defer reader.deinit();
    var state: fold.State = .{};
    defer state.deinit(gpa);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var blobs = BlobChecker.init(gpa, s, dir, options.blobs);
    defer blobs.deinit(gpa);
    var result: Verified = .{ .lines = 0, .damaged_at = null, .bad_snapshots = 0 };
    var fork_seq: u64 = 0;
    while (true) {
        const line = (reader.next() catch |err| switch (err) {
            error.Corrupt => {
                result.damaged_at = reader.damaged_at;
                break;
            },
            error.OutOfMemory => return error.OutOfMemory,
            else => |io_err| return storage.ioFault(io_err),
        }) orelse break;
        if (Stop.now(options.stop)) {
            result.stopped_at = line.offset;
            break;
        }
        result.lines += 1;
        _ = arena.reset(.retain_capacity);
        const kind = line.header.kind orelse continue;
        const body = schema.parseBody(arena.allocator(), kind, line.body()) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.BadBody => {
                result.damaged_at = line.offset;
                break;
            },
        };
        for (body.blobRefs()) |hash| {
            if (!try blobs.whole(gpa, hash)) result.bad_blobs += 1;
        }
        switch (body) {
            .session_created => |c| if (line.header.seq == 1) {
                fork_seq = if (c.forked_from) |o| o.seq else 0;
            },
            .snapshot => |snap| {
                var decoded = fold.decodeState(gpa, arena.allocator(), snap.state) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.BadBody => {
                        result.bad_snapshots += 1;
                        continue;
                    },
                };
                defer decoded.deinit(gpa);
                decoded.last_seq = state.last_seq;
                decoded.clean_exit = state.clean_exit;
                if (line.header.seq <= fork_seq) decoded.clearChildren(gpa);
                if (!decoded.eql(&state)) result.bad_snapshots += 1;
            },
            else => {},
        }
        try fold.apply(gpa, &state, fork_seq, .{ .seq = line.header.seq, .offset = line.offset, .body = body });
    }
    return result;
}

pub const Summary = struct {
    identity: Identity,
    state: fold.State,
    created_ms: u64,
    updated_ms: u64,
    log: LogStamp = .{},

    pub fn deinit(summary: *Summary, gpa: std.mem.Allocator) void {
        summary.identity.deinit(gpa);
        summary.state.deinit(gpa);
    }
};

pub const LogStamp = struct {
    len: u64 = 0,
    mtime_ms: u64 = 0,

    pub fn same(a: LogStamp, b: LogStamp) bool {
        return a.len == b.len and a.mtime_ms == b.mtime_ms;
    }
};

fn stampOfLog(s: storage.Storage, file: storage.File) LogStamp {
    const st = s.statFile(file) catch return .{};
    return .{ .len = st.size, .mtime_ms = std.math.cast(u64, st.mtime_ms) orelse 0 };
}

pub fn readSummary(env: *const Env, id_: []const u8) OpenError!Summary {
    const s = env.s;
    const gpa = env.gpa;
    if (!schema.validId(id_)) return error.NotFound;
    const dir = s.openDir(env.root, id_) catch |err| return notFoundOr(err);
    defer s.closeDir(dir);
    const file = s.openFile(dir, "log.jsonl", .read_only) catch |err| return notFoundOr(err);
    defer s.closeFile(file);
    const st = s.statFile(file) catch |io_err| return storage.ioFault(io_err);
    const end = log_mod.lastLineEnd(s, file, st.size) catch |err| return mapRead(err);
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    var damaged_at: u64 = 0;
    const loaded = try loadFolded(env, &arena_state, file, end, &damaged_at);
    return .{
        .identity = loaded.identity,
        .state = loaded.state,
        .created_ms = loaded.created_ms,
        .updated_ms = loaded.updated_ms,
        .log = .{ .len = st.size, .mtime_ms = std.math.cast(u64, st.mtime_ms) orelse 0 },
    };
}
