const std = @import("std");
const builtin = @import("builtin");
const schema = @import("schema.zig");
const storage = @import("storage.zig");
const log_mod = @import("log.zig");
const fold = @import("fold.zig");
const diag = @import("diag.zig");
const lock_wait = @import("lock_wait.zig");
const testing_corpus = @import("testing_corpus.zig");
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

test "a fault code round trips every I/O fault, and none is no fault" {
    const faults = [_]storage.IoFault{ error.Io, error.NoSpaceLeft, error.AccessDenied, error.ReadOnlyFileSystem, error.FileTooBig };
    for (faults) |fault| try std.testing.expectEqual(fault, faultFromCode(@backingInt(faultCode(fault))).?);
    try std.testing.expectEqual(@as(?storage.IoFault, null), faultFromCode(@backingInt(FaultCode.none)));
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

test "a saved workspace that is not text leaves line 1's workspace in effect" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var state: fold.State = .{};
    for ([_][]const u8{ "[255]", "[47,120]", "\"/w\x8f\"" }) |raw| {
        state.workspace = try arena.dupe(u8, raw);
        try std.testing.expectEqualStrings("/w", try currentWorkspace(&state, "/w", arena));
    }
    state.workspace = try arena.dupe(u8, "\"/elsewhere\"");
    try std.testing.expectEqualStrings("/elsewhere", try currentWorkspace(&state, "/w", arena));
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

fn openFork(env: *const Env, options: ForkOptions) ForkError!*Session {
    const forked = try openForkWithChildren(env, options, &.{});
    env.gpa.free(forked.copies);
    return forked.session;
}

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

const session_tests = struct {
    const session_mod = @import("session.zig");

    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    const Fault = storage.Fault;
    const testing_allocator = @import("testing_allocator.zig");

    const TestEnv = struct {
        tmp: testing.TmpDir,
        fault: if (hooks) Fault else void,
        recorder: diag.Recorder,
        env: session_mod.Env,
        crashed: bool = false,

        fn init(t: *TestEnv, options: session_mod.Options) void {
            t.crashed = false;
            t.tmp = testing.tmpDir(.{ .iterate = true });
            t.recorder = .{ .gpa = gpa, .io = io };
            if (hooks) t.fault = .init(gpa, io, 1);
            t.env = .{
                .gpa = gpa,
                .s = if (hooks) .{ .io = io, .fault = &t.fault } else .{ .io = io },
                .root = .{ .handle = t.tmp.dir },
                .options = options,
                .diagnostics = t.recorder.sink(),
            };
        }

        fn deinit(t: *TestEnv) void {
            if (hooks) {
                if (!t.crashed) testing.expectEqual(@as(usize, 0), t.fault.closed_unsynced) catch @panic("a written file was closed unsynced");
                t.fault.deinit();
            }
            t.recorder.deinit();
            t.tmp.cleanup();
        }

        fn kinds(t: *TestEnv, id: []const u8) ![]schema.Kind {
            var page = try session_mod.readPage(&t.env, gpa, id, .start, .forward, 1 << 20);
            defer page.deinit();
            const out = try gpa.alloc(schema.Kind, page.entries.len);
            for (page.entries, 0..) |entry, i| {
                try testing.expectEqual(@as(u64, i + 1), entry.seq);
                out[i] = entry.kind.?;
            }
            return out;
        }
    };

    fn crash(t: *TestEnv, s: *Session) void {
        t.crashed = true;
        s.abandon();
    }

    fn expectKinds(t: *TestEnv, id: []const u8, expected: []const schema.Kind) !void {
        const got = try t.kinds(id);
        defer gpa.free(got);
        try testing.expectEqualSlices(schema.Kind, expected, got);
    }

    fn newRoot(t: *TestEnv) !*Session {
        return session_mod.openNew(&t.env, .{ .workspace = "/w", .host = .app });
    }

    fn resumeRoot(t: *TestEnv, id: []const u8) !*Session {
        return session_mod.openResume(&t.env, .{ .id = id, .workspace = "/w", .host = .app });
    }

    fn closeAndDestroy(s: *Session) !void {
        try s.close();
        s.destroy();
    }

    fn deleteWithoutIndex(env: *const session_mod.Env, id: []const u8) session_mod.DeleteError!void {
        const children = try session_mod.childrenOf(env, id);
        defer {
            for (children) |c| env.gpa.free(c);
            env.gpa.free(children);
        }
        for (children) |child| deleteWithoutIndex(env, child) catch |err| switch (err) {
            error.NotFound => {},
            else => return err,
        };
        try session_mod.trashSession(env, id);
        try session_mod.purgeTrashed(env, id);
    }

    const item: fold.Event = .{ .item = .{ .type = "assistant", .data = "{\"text\":\"piece\"}" } };

    test "a session that never starts a turn leaves nothing on disk" {
        var t: TestEnv = undefined;
        t.init(.{});
        defer t.deinit();
        const s = try newRoot(&t);
        _ = try s.append(&.{.{ .set = .{ .key = .title, .value = "\"draft\"" } }});
        try testing.expectError(error.InvalidTransition, s.append(&.{item}));
        try closeAndDestroy(s);
        var listing = t.env.s.list(t.env.root);
        try testing.expectEqual(@as(?storage.Entry, null), try listing.next());
        try testing.expectEqual(@as(usize, 1), t.recorder.count(.held_lines_dropped));
    }

    test "the first turn publishes line 1, the held settings and the batch" {
        var t: TestEnv = undefined;
        t.init(.{});
        defer t.deinit();
        const s = try newRoot(&t);
        _ = try s.append(&.{.{ .set = .{ .key = .title, .value = "\"hello\"" } }});
        try testing.expectEqual(@as(u64, 4), try s.append(&.{ .turn_started, item }));
        const dir = try t.env.s.openDir(t.env.root, s.id());
        defer t.env.s.closeDir(dir);
        try testing.expectEqual(storage.Kind.file, (try t.env.s.stat(dir, "lock")).kind);
        try testing.expectEqual(storage.Kind.directory, (try t.env.s.stat(dir, "blobs")).kind);
        const tmp = try t.env.s.openDir(t.env.root, ".tmp");
        defer t.env.s.closeDir(tmp);
        var listing = t.env.s.list(tmp);
        try testing.expectEqual(@as(?storage.Entry, null), try listing.next());

        try expectKinds(&t, s.id(), &.{ .session_created, .set, .turn_started, .item });
        _ = try s.append(&.{.turn_committed});
        var state = try s.stateCopy(gpa);
        defer state.deinit(gpa);
        try testing.expectEqualStrings("\"hello\"", state.title.?);
        try testing.expectEqual(@as(u64, 1), state.committed);
        const id = try gpa.dupe(u8, s.id());
        defer gpa.free(id);
        try closeAndDestroy(s);
        try expectKinds(&t, id, &.{ .session_created, .set, .turn_started, .item, .turn_committed, .closed });
    }

    test "a refused batch writes nothing" {
        var t: TestEnv = undefined;
        t.init(.{});
        defer t.deinit();
        const s = try newRoot(&t);
        defer closeAndDestroy(s) catch {};
        _ = try s.append(&.{.turn_started});
        try testing.expectError(error.InvalidTransition, s.append(&.{ item, .turn_started }));
        try testing.expectError(error.InvalidTransition, s.append(&.{ .turn_committed, .turn_committed }));
        try expectKinds(&t, s.id(), &.{ .session_created, .turn_started });
    }

    test "a crash leaves an open turn, and resume interrupts it" {
        var t: TestEnv = undefined;
        t.init(.{});
        defer t.deinit();
        const s = try newRoot(&t);
        _ = try s.append(&.{ .turn_started, item });
        const id = try gpa.dupe(u8, s.id());
        defer gpa.free(id);
        crash(&t, s);

        const r = try resumeRoot(&t, id);
        var state = try r.stateCopy(gpa);
        defer state.deinit(gpa);
        try testing.expectEqual(@as(?u64, null), state.open_turn);
        try testing.expectEqual(schema.Reason.crash, state.last_interrupted.?.reason);
        try testing.expect(!state.clean_exit);
        _ = try r.append(&.{ .turn_started, item, .turn_committed });
        var after = try r.stateCopy(gpa);
        defer after.deinit(gpa);
        try testing.expectEqual(@as(u64, 2), after.last_turn);
        try closeAndDestroy(r);
        try expectKinds(&t, id, &.{ .session_created, .turn_started, .item, .turn_interrupted, .turn_started, .item, .turn_committed, .closed });
    }

    test "a turn the person cancelled stays cancelled through a crash: resume ends it as a cancel (D108)" {
        var t: TestEnv = undefined;
        t.init(.{});
        defer t.deinit();
        const s = try newRoot(&t);
        _ = try s.append(&.{ .turn_started, item });
        const marked_seq = try s.append(&.{.turn_cancelling});
        s.sync_mutex.lockUncancelable(io);
        const synced = s.synced_seq;
        s.sync_mutex.unlock(io);
        try testing.expect(synced >= marked_seq);
        _ = try s.append(&.{item});
        var open = try s.stateCopy(gpa);
        defer open.deinit(gpa);
        try testing.expectEqual(@as(?u64, 1), open.open_turn);
        try testing.expect(open.open_turn_cancelling);
        const id = try gpa.dupe(u8, s.id());
        defer gpa.free(id);
        crash(&t, s);

        const r = try resumeRoot(&t, id);
        var state = try r.stateCopy(gpa);
        defer state.deinit(gpa);
        try testing.expectEqual(@as(?u64, null), state.open_turn);
        try testing.expect(!state.open_turn_cancelling);
        try testing.expectEqual(schema.Reason.cancel, state.last_interrupted.?.reason);
        try closeAndDestroy(r);
        try expectKinds(&t, id, &.{ .session_created, .turn_started, .item, .turn_cancelling, .item, .turn_interrupted, .closed });
    }

    test "close ends a turn the person cancelled as a cancel, not as closed (D108)" {
        var t: TestEnv = undefined;
        t.init(.{});
        defer t.deinit();
        const s = try newRoot(&t);
        _ = try s.append(&.{ .turn_started, item, .turn_cancelling });
        const id = try gpa.dupe(u8, s.id());
        defer gpa.free(id);
        try closeAndDestroy(s);
        try expectKinds(&t, id, &.{ .session_created, .turn_started, .item, .turn_cancelling, .turn_interrupted, .closed });
        const r = try resumeRoot(&t, id);
        var state = try r.stateCopy(gpa);
        defer state.deinit(gpa);
        try testing.expectEqual(schema.Reason.cancel, state.last_interrupted.?.reason);
        try closeAndDestroy(r);
    }

    test "a cancel mark needs an open turn, once per turn (D108)" {
        var t: TestEnv = undefined;
        t.init(.{});
        defer t.deinit();
        const s = try newRoot(&t);
        _ = try s.append(&.{ .turn_started, .turn_committed });
        try testing.expectError(error.InvalidTransition, s.append(&.{.turn_cancelling}));
        _ = try s.append(&.{ .turn_started, .turn_cancelling });
        try testing.expectError(error.InvalidTransition, s.append(&.{.turn_cancelling}));
        _ = try s.append(&.{.{ .turn_interrupted = .cancel }});
        try closeAndDestroy(s);
    }

    fn nextMillisecond() !void {
        const start = std.Io.Timestamp.now(io, .real).toMilliseconds();
        while (std.Io.Timestamp.now(io, .real).toMilliseconds() == start) try io.sleep(.fromMilliseconds(1), .awake);
    }

    test "only messages move the updated time, read back past a later snapshot (D110)" {
        var t: TestEnv = undefined;
        t.init(.{ .snapshot_every_bytes = 1, .message_types = &.{ "user", "assistant", "steering" } });
        defer t.deinit();
        const s = try newRoot(&t);
        _ = try s.append(&.{ .turn_started, item });
        var worked = try s.stateCopy(gpa);
        defer worked.deinit(gpa);
        const id = try gpa.dupe(u8, s.id());
        defer gpa.free(id);
        crash(&t, s);

        try nextMillisecond();
        const r = try session_mod.openResume(&t.env, .{ .id = id, .workspace = "/x", .host = .app });
        _ = try r.append(&.{.{ .set = .{ .key = .title, .value = "\"later\"" } }});
        var reopened = try r.stateCopy(gpa);
        defer reopened.deinit(gpa);
        try testing.expectEqual(worked.updated_ms, reopened.updated_ms);
        try closeAndDestroy(r);
        var listed = try session_mod.readSummary(&t.env, id);
        defer listed.deinit(gpa);
        try testing.expectEqual(worked.updated_ms, listed.updated_ms);

        try nextMillisecond();
        const again = try resumeRoot(&t, id);
        _ = try again.append(&.{ .turn_started, item, .turn_committed });
        var turned = try again.stateCopy(gpa);
        defer turned.deinit(gpa);
        try testing.expect(turned.updated_ms > worked.updated_ms);
        try closeAndDestroy(again);
        var relisted = try session_mod.readSummary(&t.env, id);
        defer relisted.deinit(gpa);
        try testing.expectEqual(turned.updated_ms, relisted.updated_ms);
    }

    test "a second writer gets Busy while the first holds the session" {
        var t: TestEnv = undefined;
        t.init(.{ .lock_wait_ms = 30 });
        defer t.deinit();
        const s = try newRoot(&t);
        defer closeAndDestroy(s) catch {};
        _ = try s.append(&.{ .turn_started, .turn_committed });
        try testing.expectError(error.Busy, resumeRoot(&t, s.id()));
        try testing.expectError(error.NotFound, resumeRoot(&t, "missing"));
    }

    test "close interrupts an open turn, and later calls get SessionClosed" {
        var t: TestEnv = undefined;
        t.init(.{});
        defer t.deinit();
        const s = try newRoot(&t);
        _ = try s.append(&.{ .turn_started, item });
        try s.close();
        try testing.expectError(error.SessionClosed, s.append(&.{item}));
        try s.close();
        try expectKinds(&t, s.id(), &.{ .session_created, .turn_started, .item, .turn_interrupted, .closed });
        const r = try resumeRoot(&t, s.id());
        var state = try r.stateCopy(gpa);
        defer state.deinit(gpa);
        try testing.expectEqual(schema.Reason.closed, state.last_interrupted.?.reason);
        try testing.expect(state.clean_exit);
        try closeAndDestroy(r);
        s.destroy();
    }

    test "resuming from another workspace records it once" {
        var t: TestEnv = undefined;
        t.init(.{});
        defer t.deinit();
        const s = try newRoot(&t);
        _ = try s.append(&.{ .turn_started, .turn_committed });
        const id = try gpa.dupe(u8, s.id());
        defer gpa.free(id);
        try closeAndDestroy(s);
        const moved = try session_mod.openResume(&t.env, .{ .id = id, .workspace = "/other \"place\"", .host = .app });
        try closeAndDestroy(moved);
        const again = try session_mod.openResume(&t.env, .{ .id = id, .workspace = "/other \"place\"", .host = .ask });
        var state = try again.stateCopy(gpa);
        defer state.deinit(gpa);
        try testing.expectEqualStrings("\"/other \\\"place\\\"\"", state.workspace.?);
        try closeAndDestroy(again);
        try expectKinds(&t, id, &.{ .session_created, .turn_started, .turn_committed, .closed, .set, .closed, .closed });
    }

    test "a child session resumes only with its parent" {
        var t: TestEnv = undefined;
        t.init(.{});
        defer t.deinit();
        const c = try session_mod.openNew(&t.env, .{ .workspace = "/w", .host = .child, .role = .child, .parent = "p1" });
        _ = try c.append(&.{ .turn_started, .turn_committed });
        const id = try gpa.dupe(u8, c.id());
        defer gpa.free(id);
        try closeAndDestroy(c);
        try testing.expectError(error.ChildSession, resumeRoot(&t, id));
        try testing.expectError(error.ChildSession, session_mod.openResume(&t.env, .{ .id = id, .workspace = "/w", .host = .child, .parent = "p2" }));
        const ok = try session_mod.openResume(&t.env, .{ .id = id, .workspace = "/w", .host = .child, .parent = "p1" });
        try closeAndDestroy(ok);
    }

    fn fullFold(t: *TestEnv, id: []const u8) !fold.State {
        var page = try session_mod.readPage(&t.env, gpa, id, .start, .forward, 1 << 20);
        defer page.deinit();
        var state: fold.State = .{};
        errdefer state.deinit(gpa);
        for (page.entries) |entry| {
            const body = entry.body.?;
            if (body == .snapshot) {
                state.last_seq = entry.seq;
                state.clean_exit = false;
                continue;
            }
            try fold.apply(gpa, &state, 0, .{ .seq = entry.seq, .offset = entry.offset, .body = body });
        }
        return state;
    }

    test "resume from snapshots equals a full fold" {
        var t: TestEnv = undefined;
        t.init(.{ .snapshot_every_bytes = 1024 });
        defer t.deinit();
        const s = try newRoot(&t);
        var prng = std.Random.DefaultPrng.init(3);
        const random = prng.random();
        var value_buffer: [32]u8 = undefined;
        for (0..60) |turn| {
            _ = try s.append(&.{ .turn_started, item, item });
            const value = try std.mem.print(&value_buffer, "{{\"model\":\"m{d}\"}}", .{turn});
            _ = try s.append(&.{.{ .set = .{ .key = .prefs, .value = value } }});
            if (random.boolean()) {
                _ = try s.append(&.{.turn_committed});
            } else {
                _ = try s.append(&.{.{ .turn_interrupted = .cancel }});
            }
            if (turn % 17 == 0) _ = try s.append(&.{.{ .compacted = "{\"summary\":\"...\"}" }});
        }
        _ = try s.append(&.{ .turn_started, item });
        const id = try gpa.dupe(u8, s.id());
        defer gpa.free(id);
        crash(&t, s);

        const r = try resumeRoot(&t, id);
        var resumed = try r.stateCopy(gpa);
        defer resumed.deinit(gpa);
        try closeAndDestroy(r);
        var reference = try fullFold(&t, id);
        defer reference.deinit(gpa);
        try testing.expect(reference.clean_exit);
        reference.clean_exit = false;
        reference.last_seq -= 1;
        try testing.expect(resumed.eql(&reference));
        try testing.expectEqualStrings("{\"model\":\"m59\"}", resumed.prefs.?);

        const all = try t.kinds(id);
        defer gpa.free(all);
        var snapshots: usize = 0;
        for (all) |k| {
            if (k == .snapshot) snapshots += 1;
        }
        try testing.expect(snapshots >= 5);
    }

    test "a compaction is followed by a snapshot" {
        var t: TestEnv = undefined;
        t.init(.{});
        defer t.deinit();
        const s = try newRoot(&t);
        defer closeAndDestroy(s) catch {};
        _ = try s.append(&.{ .turn_started, .{ .compacted = "{}" } });
        try expectKinds(&t, s.id(), &.{ .session_created, .turn_started, .compacted, .snapshot });
        var state = try s.stateCopy(gpa);
        defer state.deinit(gpa);
        try testing.expectEqual(@as(?u64, 3), state.last_compaction_seq);
    }

    const Worker = struct {
        session: *Session,
        count: usize,
        durable: bool,
        failed: bool = false,

        fn run(w: *Worker) void {
            for (0..w.count) |_| {
                if (w.durable) {
                    const seq = w.session.append(&.{.{ .set = .{ .key = .permissions, .value = "{\"allow\":[]}" } }}) catch {
                        w.failed = true;
                        return;
                    };
                    w.session.sync_mutex.lockUncancelable(io);
                    const synced = w.session.synced_seq;
                    w.session.sync_mutex.unlock(io);
                    if (synced < seq) w.failed = true;
                } else {
                    _ = w.session.append(&.{item}) catch {
                        w.failed = true;
                        return;
                    };
                }
            }
        }
    };

    test "set usage returns after its own sync; set prefs does not sync" {
        var t: TestEnv = undefined;
        t.init(.{});
        defer t.deinit();
        const s = try newRoot(&t);
        _ = try s.append(&.{.turn_started});
        const usage_seq = try s.append(&.{.{ .set = .{ .key = .usage, .value = "{\"n\":1}" } }});
        const prefs_seq = try s.append(&.{.{ .set = .{ .key = .prefs, .value = "{}" } }});
        s.sync_mutex.lockUncancelable(io);
        const synced = s.synced_seq;
        s.sync_mutex.unlock(io);
        try testing.expect(synced >= usage_seq);
        try testing.expect(synced < prefs_seq);
        try closeAndDestroy(s);
    }

    test "threads appending at once get contiguous seqs in file order" {
        var t: TestEnv = undefined;
        t.init(.{});
        defer t.deinit();
        const s = try newRoot(&t);
        _ = try s.append(&.{.turn_started});
        var workers: [8]Worker = undefined;
        var threads: [8]std.Thread = undefined;
        {
            var started: usize = 0;
            defer for (threads[0..started]) |thread| thread.join();
            for (&workers, &threads, 0..) |*w, *thread, i| {
                w.* = .{ .session = s, .count = 50, .durable = i % 2 == 0 };
                thread.* = try std.Thread.spawn(.{}, Worker.run, .{w});
                started += 1;
            }
        }
        for (workers) |w| try testing.expect(!w.failed);
        _ = try s.append(&.{.turn_committed});
        const id = try gpa.dupe(u8, s.id());
        defer gpa.free(id);
        try closeAndDestroy(s);
        const all = try t.kinds(id);
        defer gpa.free(all);
        var items: usize = 0;
        var sets: usize = 0;
        for (all) |k| switch (k) {
            .item => items += 1,
            .set => sets += 1,
            else => {},
        };
        try testing.expectEqual(@as(usize, 200), items);
        try testing.expectEqual(@as(usize, 200), sets);
    }

    test "paging backward and forward returns every line once, stable across appends" {
        var t: TestEnv = undefined;
        t.init(.{ .snapshot_every_bytes = 1 << 30 });
        defer t.deinit();
        const s = try newRoot(&t);
        defer closeAndDestroy(s) catch {};
        _ = try s.append(&.{.turn_started});
        for (0..20) |_| _ = try s.append(&.{item});
        var seen: std.ArrayList(u64) = .empty;
        defer seen.deinit(gpa);
        var from: session_mod.From = .end;
        var first = true;
        while (true) {
            var page = try session_mod.readPage(&t.env, gpa, s.id(), from, .backward, 5);
            defer page.deinit();
            for (page.entries) |e| try seen.append(gpa, e.seq);
            if (first) {
                _ = try s.append(&.{ item, item });
                first = false;
            }
            from = .{ .at = page.next orelse break };
        }
        try testing.expectEqual(@as(usize, 22), seen.items.len);
        for (seen.items, 0..) |seq, i| try testing.expectEqual(@as(u64, 22 - i), seq);

        var forward: std.ArrayList(u64) = .empty;
        defer forward.deinit(gpa);
        var at: session_mod.From = .start;
        while (true) {
            var page = try session_mod.readPage(&t.env, gpa, s.id(), at, .forward, 7);
            defer page.deinit();
            for (page.entries) |e| try forward.append(gpa, e.seq);
            at = .{ .at = page.next orelse break };
        }
        try testing.expectEqual(@as(usize, 24), forward.items.len);
        for (forward.items, 0..) |seq, i| try testing.expectEqual(@as(u64, i + 1), seq);
    }

    test "a torn tail is cut once and a damaged middle refuses to resume, each reported once" {
        if (!hooks) return error.SkipZigTest;
        var t: TestEnv = undefined;
        t.init(.{});
        defer t.deinit();
        const s = try newRoot(&t);
        _ = try s.append(&.{ .turn_started, item, .turn_committed });
        const id = try gpa.dupe(u8, s.id());
        defer gpa.free(id);
        _ = try s.append(&.{.turn_started});
        t.fault.next_write = .{ .keep = 20, .then = .die };
        try testing.expectError(error.Io, s.append(&.{item}));
        crash(&t, s);
        t.fault.restart();
        const r = try resumeRoot(&t, id);
        try closeAndDestroy(r);
        try testing.expectEqual(@as(usize, 1), t.recorder.count(.torn_tail_cut));

        const dir = try t.env.s.openDir(t.env.root, id);
        defer t.env.s.closeDir(dir);
        var path_buffer: [300]u8 = undefined;
        const path = try std.mem.print(&path_buffer, "{s}/log.jsonl", .{id});
        const bytes = try t.tmp.dir.readFileAlloc(io, path, gpa, .limited(1 << 20));
        defer gpa.free(bytes);
        const line2 = std.mem.findScalar(u8, bytes, '\n').? + 1;
        try @import("storage_fault.zig").flipBit(io, dir, "log.jsonl", line2 + 4, 1);
        try testing.expectError(error.Corrupt, resumeRoot(&t, id));
        try testing.expectEqual(@as(usize, 1), t.recorder.count(.opened_read_only));
        var page = try session_mod.readPage(&t.env, gpa, id, .start, .forward, 100);
        defer page.deinit();
        try testing.expect(page.damaged);
        try testing.expectEqual(@as(usize, 1), page.entries.len);
    }

    test "a failed read of a log's last line reports its OS cause, not a corrupt session" {
        if (!hooks) return error.SkipZigTest;
        var t: TestEnv = undefined;
        t.init(.{});
        defer t.deinit();
        const s = try newRoot(&t);
        _ = try s.append(&.{ .turn_started, item, .turn_committed });
        const id = try gpa.dupe(u8, s.id());
        defer gpa.free(id);
        try closeAndDestroy(s);

        t.fault.fail_error = error.Refused;
        t.fault.fail_next_read = true;
        try testing.expectError(error.AccessDenied, session_mod.verifySession(&t.env, id, .{}));
        t.fault.fail_next_read = true;
        try testing.expectError(error.AccessDenied, session_mod.readSummary(&t.env, id));
        t.fault.fail_next_read = true;
        try testing.expectError(error.AccessDenied, session_mod.openFork(&t.env, .{ .source = id, .at = .last_good, .workspace = "/w", .host = .app }));
        const verified = try session_mod.verifySession(&t.env, id, .{});
        try testing.expect(verified.damaged_at == null);
    }

    test "a failed write or sync reports its OS cause, and every later call reports it too (D40)" {
        if (!hooks) return error.SkipZigTest;
        var t: TestEnv = undefined;
        t.init(.{});
        defer t.deinit();

        const s = try newRoot(&t);
        _ = try s.append(&.{ .turn_started, item, .turn_committed });
        const id = try gpa.dupe(u8, s.id());
        defer gpa.free(id);
        t.fault.fail_error = error.NoSpace;
        t.fault.next_write = .{ .keep = 0, .then = .fail };
        try testing.expectError(error.NoSpaceLeft, s.append(&.{.turn_started}));
        try testing.expectError(error.NoSpaceLeft, s.append(&.{.turn_started}));
        try testing.expectError(error.NoSpaceLeft, s.putBlob("after the full disk"));
        try closeAndDestroy(s);
        try expectKinds(&t, id, &.{ .session_created, .turn_started, .item, .turn_committed });

        const r = try resumeRoot(&t, id);
        _ = try r.append(&.{ .turn_started, item });
        t.fault.fail_error = error.ReadOnly;
        t.fault.fail_next_sync = true;
        try testing.expectError(error.ReadOnlyFileSystem, r.append(&.{.turn_committed}));
        try testing.expectError(error.ReadOnlyFileSystem, r.append(&.{.turn_started}));
        try closeAndDestroy(r);
        try testing.expectEqual(@as(usize, 1), t.fault.closed_unsynced);
        t.fault.closed_unsynced = 0;

        const n = try newRoot(&t);
        t.fault.fail_error = error.Refused;
        t.fault.next_write = .{ .keep = 0, .then = .fail };
        try testing.expectError(error.AccessDenied, n.append(&.{ .turn_started, item }));
        try testing.expectError(error.AccessDenied, n.append(&.{.turn_started}));
        try closeAndDestroy(n);
    }

    test "a close after a failed sync writes nothing and does not sync again (D40)" {
        if (!hooks) return error.SkipZigTest;
        var t: TestEnv = undefined;
        t.init(.{});
        defer t.deinit();

        const s = try newRoot(&t);
        const id = try gpa.dupe(u8, s.id());
        defer gpa.free(id);
        _ = try s.append(&.{ .turn_started, item });
        t.fault.fail_error = error.ReadOnly;
        t.fault.fail_next_sync = true;
        try testing.expectError(error.ReadOnlyFileSystem, s.append(&.{.turn_committed}));
        const was_live = s.closeReport();
        s.destroy();
        const unsynced = t.fault.closed_unsynced;
        t.fault.closed_unsynced = 0;
        try testing.expect(!(try was_live));
        try testing.expectEqual(@as(usize, 1), unsynced);
        try expectKinds(&t, id, &.{ .session_created, .turn_started, .item, .turn_committed });
    }

    test "a sync after another call's failed sync reports that sync's cause (D40)" {
        if (!hooks) return error.SkipZigTest;
        var t: TestEnv = undefined;
        t.init(.{});
        defer t.deinit();

        const s = try newRoot(&t);
        defer {
            closeAndDestroy(s) catch {};
            t.fault.closed_unsynced = 0;
        }
        _ = try s.append(&.{ .turn_started, item });
        t.fault.fail_error = error.ReadOnly;
        t.fault.fail_next_sync = true;
        try testing.expectError(error.ReadOnlyFileSystem, s.append(&.{.turn_committed}));
        try testing.expectError(error.ReadOnlyFileSystem, s.syncThrough(s.state.last_seq));
        try s.syncThrough(s.synced_seq);
        try testing.expect(!(try s.closeReport()));
        try testing.expectEqual(@as(usize, 1), t.fault.closed_unsynced);
    }

    test "a blob stored after a failed sync reports the sync's cause and writes nothing (D40)" {
        if (!hooks) return error.SkipZigTest;
        var t: TestEnv = undefined;
        t.init(.{});
        defer t.deinit();

        const s = try newRoot(&t);
        defer {
            closeAndDestroy(s) catch {};
            t.fault.closed_unsynced = 0;
        }
        _ = try s.append(&.{ .turn_started, item });
        t.fault.fail_error = error.ReadOnly;
        t.fault.fail_next_sync = true;
        try testing.expectError(error.ReadOnlyFileSystem, s.append(&.{.turn_committed}));
        const hash = schema.blobHash("after the failed sync");
        try testing.expectError(error.ReadOnlyFileSystem, s.putBlob("after the failed sync"));
        try testing.expectError(error.NotFound, session_mod.readBlob(&t.env, gpa, s.id(), &hash));
        try testing.expectError(error.ReadOnlyFileSystem, s.append(&.{.turn_started}));
    }

    test "failedCause names the fault of a failed session, and nothing once the session is closed (D40)" {
        if (!hooks) return error.SkipZigTest;
        var t: TestEnv = undefined;
        t.init(.{});
        defer t.deinit();

        const s = try newRoot(&t);
        _ = try s.append(&.{ .turn_started, item, .turn_committed });
        try testing.expectEqual(@as(?storage.IoFault, null), s.failedCause());
        t.fault.fail_error = error.NoSpace;
        t.fault.next_write = .{ .keep = 0, .then = .fail };
        try testing.expectError(error.NoSpaceLeft, s.append(&.{.turn_started}));
        try testing.expectEqual(@as(?storage.IoFault, error.NoSpaceLeft), s.failedCause());
        try closeAndDestroy(s);

        const c = try newRoot(&t);
        defer {
            c.destroy();
            t.fault.closed_unsynced = 0;
        }
        _ = try c.append(&.{ .turn_started, item, .turn_committed });
        t.fault.fail_error = error.ReadOnly;
        t.fault.fail_next_sync = true;
        try testing.expectError(error.ReadOnlyFileSystem, c.close());
        try testing.expectError(error.SessionClosed, c.append(&.{.turn_started}));
        try testing.expectEqual(@as(?storage.IoFault, null), c.failedCause());
    }

    fn itemWith(refs: []const []const u8) fold.Event {
        return .{ .item = .{ .type = "tool_result", .data = "{\"tool\":\"read\"}", .blobs = refs } };
    }

    test "blobs: stored once, checked on read, required before a line refers to them" {
        var t: TestEnv = undefined;
        t.init(.{});
        defer t.deinit();
        const s = try newRoot(&t);
        defer closeAndDestroy(s) catch {};
        try testing.expectError(error.InvalidTransition, s.putBlob("too early"));
        _ = try s.append(&.{.turn_started});
        const hash = try s.putBlob("tool output");
        try testing.expectEqualSlices(u8, &hash, &(try s.putBlob("tool output")));
        const refs = [_][]const u8{&hash};
        _ = try s.append(&.{itemWith(&refs)});
        const missing = schema.blobHash("never stored");
        const missing_refs = [_][]const u8{&missing};
        try testing.expectError(error.InvalidTransition, s.append(&.{itemWith(&missing_refs)}));
        const bad_refs = [_][]const u8{"../../etc/passwd"};
        try testing.expectError(error.InvalidTransition, s.append(&.{itemWith(&bad_refs)}));

        const bytes = try session_mod.readBlob(&t.env, gpa, s.id(), &hash);
        defer gpa.free(bytes);
        try testing.expectEqualStrings("tool output", bytes);
        try testing.expectError(error.NotFound, session_mod.readBlob(&t.env, gpa, s.id(), &missing));

        if (hooks) {
            const dir = try t.env.s.openDir(t.env.root, s.id());
            defer t.env.s.closeDir(dir);
            const blobs = try t.env.s.openDir(dir, "blobs");
            defer t.env.s.closeDir(blobs);
            try @import("storage_fault.zig").flipBit(io, blobs, &hash, 3, 0);
            try testing.expectError(error.Corrupt, session_mod.readBlob(&t.env, gpa, s.id(), &hash));
        }
    }

    fn forkSource(t: *TestEnv) !struct { id: []u8, hash: [64]u8 } {
        const s = try newRoot(t);
        _ = try s.append(&.{ .turn_started, item, .turn_committed });
        _ = try s.append(&.{.turn_started});
        const hash = try s.putBlob("shared body");
        const refs = [_][]const u8{&hash};
        _ = try s.append(&.{ itemWith(&refs), .turn_committed });
        _ = try s.append(&.{ .turn_started, item, .turn_committed });
        _ = try s.append(&.{ .turn_started, item });
        const id = try gpa.dupe(u8, s.id());
        try closeAndDestroy(s);
        return .{ .id = id, .hash = hash };
    }

    test "fork at a turn boundary copies the prefix and survives its source" {
        var t: TestEnv = undefined;
        t.init(.{});
        defer t.deinit();
        const source = try forkSource(&t);
        defer gpa.free(source.id);
        const before = try t.kinds(source.id);
        defer gpa.free(before);

        const f = try session_mod.openFork(&t.env, .{ .source = source.id, .at = .{ .turn = 2 }, .workspace = "/w", .host = .app });
        var state = try f.stateCopy(gpa);
        defer state.deinit(gpa);
        try testing.expectEqual(@as(u64, 2), state.committed);
        try testing.expectEqual(@as(?u64, null), state.open_turn);
        try testing.expectEqualStrings(source.id, f.identity.forked_from.?.id);
        _ = try f.append(&.{ .turn_started, item, .turn_committed });
        const fork_id = try gpa.dupe(u8, f.id());
        defer gpa.free(fork_id);
        try closeAndDestroy(f);

        const fork_kinds = try t.kinds(fork_id);
        defer gpa.free(fork_kinds);
        try testing.expectEqualSlices(schema.Kind, before[1..7], fork_kinds[1..7]);
        const after = try t.kinds(source.id);
        defer gpa.free(after);
        try testing.expectEqualSlices(schema.Kind, before, after);

        try deleteWithoutIndex(&t.env, source.id);
        try testing.expectError(error.NotFound, session_mod.readPage(&t.env, gpa, source.id, .start, .forward, 10));
        const bytes = try session_mod.readBlob(&t.env, gpa, fork_id, &source.hash);
        defer gpa.free(bytes);
        try testing.expectEqualStrings("shared body", bytes);
        const r = try resumeRoot(&t, fork_id);
        try closeAndDestroy(r);
    }

    test "a fork after a compaction and snapshots verifies clean and resumes at its own offsets" {
        var t: TestEnv = undefined;
        t.init(.{ .snapshot_every_bytes = 256 });
        defer t.deinit();
        const s = try newRoot(&t);
        const big: fold.Event = .{ .item = .{ .type = "assistant", .data = "{\"text\":\"" ++ &@as([200]u8, @splat('x')) ++ "\"}" } };
        _ = try s.append(&.{ .turn_started, big, .turn_committed });
        _ = try s.append(&.{ .turn_started, .{ .compacted = "{}" }, big, .turn_committed });
        _ = try s.append(&.{ .turn_started, big, .turn_committed });
        const id = try gpa.dupe(u8, s.id());
        defer gpa.free(id);
        try closeAndDestroy(s);

        const f = try session_mod.openFork(&t.env, .{ .source = id, .at = .{ .turn = 3 }, .workspace = "/w", .host = .app });
        const fork_id = try gpa.dupe(u8, f.id());
        defer gpa.free(fork_id);
        try closeAndDestroy(f);
        const verified = try session_mod.verifySession(&t.env, fork_id, .{});
        try testing.expectEqual(@as(?u64, null), verified.damaged_at);
        try testing.expectEqual(@as(u64, 0), verified.bad_snapshots);

        var page = try session_mod.readPage(&t.env, gpa, fork_id, .start, .forward, 100);
        defer page.deinit();
        var compacted_at: ?u64 = null;
        var snapshots: usize = 0;
        for (page.entries) |entry| {
            if (entry.kind == .compacted) compacted_at = entry.offset;
            if (entry.kind == .snapshot) snapshots += 1;
        }
        try testing.expect(snapshots >= 2);
        const r = try resumeRoot(&t, fork_id);
        var state = try r.stateCopy(gpa);
        defer state.deinit(gpa);
        try testing.expectEqual(compacted_at, state.compaction_offset);
        try closeAndDestroy(r);
    }

    test "fork points: turn 0, and never inside a turn" {
        var t: TestEnv = undefined;
        t.init(.{});
        defer t.deinit();
        const source = try forkSource(&t);
        defer gpa.free(source.id);
        try testing.expectError(error.InvalidForkPoint, session_mod.openFork(&t.env, .{ .source = source.id, .at = .{ .turn = 5 }, .workspace = "/w", .host = .app }));
        const four = try session_mod.openFork(&t.env, .{ .source = source.id, .at = .{ .turn = 4 }, .workspace = "/w", .host = .app });
        try closeAndDestroy(four);
        const zero = try session_mod.openFork(&t.env, .{ .source = source.id, .at = .{ .turn = 0 }, .workspace = "/w", .host = .app });
        const zero_id = try gpa.dupe(u8, zero.id());
        defer gpa.free(zero_id);
        try closeAndDestroy(zero);
        try expectKinds(&t, zero_id, &.{ .session_created, .closed });
        try testing.expectError(error.NotFound, session_mod.openFork(&t.env, .{ .source = "missing", .at = .last_good, .workspace = "/w", .host = .app }));
    }

    test "recover: a damaged source forks up to its last good turn, untouched" {
        if (!hooks) return error.SkipZigTest;
        var t: TestEnv = undefined;
        t.init(.{});
        defer t.deinit();
        const source = try forkSource(&t);
        defer gpa.free(source.id);
        var path_buffer: [300]u8 = undefined;
        const path = try std.mem.print(&path_buffer, "{s}/log.jsonl", .{source.id});
        const bytes = try t.tmp.dir.readFileAlloc(io, path, gpa, .limited(1 << 20));
        defer gpa.free(bytes);
        var line_start: usize = 0;
        for (0..8) |_| line_start = std.mem.findScalarPos(u8, bytes, line_start, '\n').? + 1;
        const dir = try t.env.s.openDir(t.env.root, source.id);
        defer t.env.s.closeDir(dir);
        try @import("storage_fault.zig").flipBit(io, dir, "log.jsonl", line_start + 10, 2);
        const damaged = try t.tmp.dir.readFileAlloc(io, path, gpa, .limited(1 << 20));
        defer gpa.free(damaged);

        try testing.expectError(error.Corrupt, resumeRoot(&t, source.id));
        const f = try session_mod.openFork(&t.env, .{ .source = source.id, .at = .last_good, .workspace = "/w", .host = .app });
        var state = try f.stateCopy(gpa);
        defer state.deinit(gpa);
        try testing.expectEqual(@as(u64, 2), state.committed);
        try closeAndDestroy(f);
        const unchanged = try t.tmp.dir.readFileAlloc(io, path, gpa, .limited(1 << 20));
        defer gpa.free(unchanged);
        try testing.expectEqualSlices(u8, damaged, unchanged);
    }

    fn childOf(t: *TestEnv, parent: []const u8) !*Session {
        return session_mod.openNew(&t.env, .{ .workspace = "/w", .host = .child, .role = .child, .parent = parent });
    }

    test "children: finished through the parent, and repaired as lost or interrupted" {
        var t: TestEnv = undefined;
        t.init(.{});
        defer t.deinit();
        const p = try newRoot(&t);
        _ = try p.append(&.{.turn_started});
        const parent_id = try gpa.dupe(u8, p.id());
        defer gpa.free(parent_id);

        const c1 = try childOf(&t, parent_id);
        _ = try p.append(&.{.{ .child_spawned = .{ .child = c1.id(), .work_id = "w1" } }});
        _ = try c1.append(&.{ .turn_started, item, .turn_committed });
        _ = try p.append(&.{.{ .child_finished = .{ .child = c1.id(), .work_id = "w1", .outcome = .ok } }});
        try closeAndDestroy(c1);
        const c2 = try childOf(&t, parent_id);
        const c3 = try childOf(&t, parent_id);
        _ = try p.append(&.{ .{ .child_spawned = .{ .child = c2.id(), .work_id = "w1" } }, .{ .child_spawned = .{ .child = c3.id(), .work_id = "w1" } } });
        _ = try c2.append(&.{.turn_started});
        const c2_id = try gpa.dupe(u8, c2.id());
        defer gpa.free(c2_id);
        crash(&t, c2);
        try c3.close();
        c3.destroy();
        crash(&t, p);

        const r = try resumeRoot(&t, parent_id);
        var state = try r.stateCopy(gpa);
        defer state.deinit(gpa);
        try testing.expectEqual(@as(usize, 3), state.children.items.len);
        const want = [_]schema.Outcome{ .ok, .interrupted, .lost };
        for (state.children.items, want) |child, outcome| {
            try testing.expect(!child.open);
            try testing.expectEqual(@as(?schema.Outcome, outcome), child.outcome);
        }
        try closeAndDestroy(r);
        var page = try session_mod.readPage(&t.env, gpa, parent_id, .start, .forward, 100);
        defer page.deinit();
        var outcomes: std.ArrayList(schema.Outcome) = .empty;
        defer outcomes.deinit(gpa);
        for (page.entries) |e| if (e.body) |body| switch (body) {
            .child_finished => |f| try outcomes.append(gpa, f.outcome),
            else => {},
        };
        try testing.expectEqualSlices(schema.Outcome, &.{ .ok, .interrupted, .lost }, outcomes.items);

        const again = try session_mod.openResume(&t.env, .{ .id = c2_id, .workspace = "/w", .host = .child, .parent = parent_id });
        try testing.expectError(error.Busy, deleteWithoutIndex(&t.env, parent_id));
        try closeAndDestroy(again);
        try deleteWithoutIndex(&t.env, parent_id);
        try testing.expectError(error.NotFound, session_mod.readPage(&t.env, gpa, c2_id, .start, .forward, 1));
        try testing.expectError(error.NotFound, deleteWithoutIndex(&t.env, parent_id));
        const trash = try t.env.s.openDir(t.env.root, ".trash");
        defer t.env.s.closeDir(trash);
        var listing = t.env.s.list(trash);
        try testing.expectEqual(@as(?storage.Entry, null), try listing.next());
    }

    test "a fork owns none of its source's children" {
        var t: TestEnv = undefined;
        t.init(.{});
        defer t.deinit();
        const p = try newRoot(&t);
        _ = try p.append(&.{ .turn_started, .{ .child_spawned = .{ .child = "kid", .work_id = "w" } }, .turn_committed });
        const id = try gpa.dupe(u8, p.id());
        defer gpa.free(id);
        try closeAndDestroy(p);
        const f = try session_mod.openFork(&t.env, .{ .source = id, .at = .{ .turn = 1 }, .workspace = "/w", .host = .app });
        const fork_id = try gpa.dupe(u8, f.id());
        defer gpa.free(fork_id);
        crash(&t, f);
        const r = try resumeRoot(&t, fork_id);
        var state = try r.stateCopy(gpa);
        defer state.deinit(gpa);
        try testing.expectEqual(@as(usize, 0), state.children.items.len);
        try closeAndDestroy(r);
        const kinds = try t.kinds(fork_id);
        defer gpa.free(kinds);
        for (kinds) |k| try testing.expect(k != .child_finished);
    }

    fn newChild(t: *TestEnv, parent: []const u8) !*Session {
        return session_mod.openNew(&t.env, .{ .workspace = "/w", .role = .child, .host = .child, .parent = parent });
    }

    fn waitPast(t: *TestEnv, ms: u64) void {
        while (t.env.nowMs() <= ms) std.atomic.spinLoopHint();
    }

    const ParentWithChild = struct { parent: []u8, kid: []u8 };

    fn parentWithChild(t: *TestEnv, open: bool) !ParentWithChild {
        const p = try newRoot(t);
        _ = try p.append(&.{.turn_started});
        const k = try newChild(t, p.id());
        _ = try p.append(&.{.{ .child_spawned = .{ .child = k.id(), .work_id = "w1", .data = "{\"agent\":\"kid\"}" } }});
        _ = try k.append(&.{ .turn_started, item });
        if (!open) _ = try k.append(&.{.turn_committed});
        _ = try p.append(&.{ .{ .child_finished = .{ .child = k.id(), .work_id = "w1", .outcome = .ok } }, .turn_committed });
        waitPast(t, t.env.nowMs());
        if (open) _ = try k.append(&.{ item, .turn_committed });
        _ = try p.append(&.{ .turn_started, .{ .child_spawned = .{ .child = k.id(), .work_id = "w2" } } });
        _ = try k.append(&.{ .turn_started, item, .turn_committed });
        _ = try p.append(&.{ .{ .child_finished = .{ .child = k.id(), .work_id = "w2", .outcome = .failed } }, .turn_committed });
        const ids: ParentWithChild = .{ .parent = try gpa.dupe(u8, p.id()), .kid = try gpa.dupe(u8, k.id()) };
        try closeAndDestroy(k);
        try closeAndDestroy(p);
        return ids;
    }

    test "a fork copies each child it is given up to the fork point and registers the copies after it (D97)" {
        var t: TestEnv = undefined;
        t.init(.{});
        defer t.deinit();
        const made = try parentWithChild(&t, false);
        defer gpa.free(made.parent);
        defer gpa.free(made.kid);
        const kid_before = try t.kinds(made.kid);
        defer gpa.free(kid_before);

        var at = try session_mod.stateAt(&t.env, made.parent, .{ .turn = 1 });
        defer at.deinit(gpa);
        try testing.expectEqual(@as(usize, 1), at.children.items.len);
        const kid = at.children.items[0];
        try testing.expectEqualStrings("w1", kid.work_id);
        try testing.expect(!kid.open);
        try testing.expectEqual(@as(?schema.Outcome, .ok), kid.outcome);

        const forked = try session_mod.openForkWithChildren(&t.env, .{ .source = made.parent, .at = .{ .turn = 1 }, .workspace = "/w", .host = .app }, &.{
            .{ .id = kid.id, .work_id = kid.work_id, .outcome = kid.outcome.?, .spawn_data = kid.spawn_data },
        });
        defer gpa.free(forked.copies);
        try testing.expectEqual(@as(usize, 1), forked.copies.len);
        const copy = forked.copies[0];
        const copy_id = try gpa.dupe(u8, copy.id());
        defer gpa.free(copy_id);
        try testing.expectEqual(schema.Role.child, copy.identity.role);
        try testing.expectEqualStrings(forked.session.id(), copy.identity.parent.?);
        try testing.expectEqualStrings(made.kid, copy.identity.forked_from.?.id);
        try closeAndDestroy(copy);
        try expectKinds(&t, copy_id, &.{ .session_created, .turn_started, .item, .turn_committed, .closed });

        var state = try forked.session.stateCopy(gpa);
        defer state.deinit(gpa);
        try testing.expectEqual(@as(usize, 1), state.children.items.len);
        const owned = state.children.items[0];
        try testing.expectEqualStrings(copy_id, owned.id);
        try testing.expect(!owned.open);
        try testing.expectEqual(@as(?schema.Outcome, .ok), owned.outcome);
        try testing.expectEqualStrings("{\"agent\":\"kid\"}", owned.spawn_data.?);
        const fork_id = try gpa.dupe(u8, forked.session.id());
        defer gpa.free(fork_id);
        try closeAndDestroy(forked.session);

        const r = try resumeRoot(&t, fork_id);
        var reopened = try r.stateCopy(gpa);
        defer reopened.deinit(gpa);
        try testing.expectEqual(@as(usize, 1), reopened.children.items.len);
        try testing.expect(!reopened.children.items[0].open);
        try closeAndDestroy(r);
        const kid_after = try t.kinds(made.kid);
        defer gpa.free(kid_after);
        try testing.expectEqualSlices(schema.Kind, kid_before, kid_after);
    }

    test "deleting a fork deletes the child copies it owns and leaves its source's children" {
        var t: TestEnv = undefined;
        t.init(.{});
        defer t.deinit();
        const made = try parentWithChild(&t, false);
        defer gpa.free(made.parent);
        defer gpa.free(made.kid);

        const plain = try session_mod.openFork(&t.env, .{ .source = made.parent, .at = .{ .turn = 2 }, .workspace = "/w", .host = .app });
        const plain_id = try gpa.dupe(u8, plain.id());
        defer gpa.free(plain_id);
        try closeAndDestroy(plain);
        const none = try session_mod.childrenOf(&t.env, plain_id);
        defer {
            for (none) |c| gpa.free(c);
            gpa.free(none);
        }
        try testing.expectEqual(@as(usize, 0), none.len);
        try deleteWithoutIndex(&t.env, plain_id);
        _ = try session_mod.verifySession(&t.env, made.kid, .{});

        var at = try session_mod.stateAt(&t.env, made.parent, .{ .turn = 1 });
        defer at.deinit(gpa);
        const kid = at.children.items[0];
        const forked = try session_mod.openForkWithChildren(&t.env, .{ .source = made.parent, .at = .{ .turn = 1 }, .workspace = "/w", .host = .app }, &.{
            .{ .id = kid.id, .work_id = kid.work_id, .outcome = kid.outcome.?, .spawn_data = kid.spawn_data },
        });
        defer gpa.free(forked.copies);
        const copy_id = try gpa.dupe(u8, forked.copies[0].id());
        defer gpa.free(copy_id);
        try closeAndDestroy(forked.copies[0]);
        const fork_id = try gpa.dupe(u8, forked.session.id());
        defer gpa.free(fork_id);
        try closeAndDestroy(forked.session);
        const owned = try session_mod.childrenOf(&t.env, fork_id);
        defer {
            for (owned) |c| gpa.free(c);
            gpa.free(owned);
        }
        try testing.expectEqual(@as(usize, 1), owned.len);
        try testing.expectEqualStrings(copy_id, owned[0]);
        try deleteWithoutIndex(&t.env, fork_id);
        try testing.expectError(error.NotFound, session_mod.verifySession(&t.env, copy_id, .{}));
        _ = try session_mod.verifySession(&t.env, made.kid, .{});
        _ = try session_mod.verifySession(&t.env, made.parent, .{});
    }

    const RawLine = struct { kind: schema.Kind, body: []const u8 };

    fn closedRootId(t: *TestEnv) ![]u8 {
        const s = try newRoot(t);
        _ = try s.append(&.{ .turn_started, item, .turn_committed });
        const id = try gpa.dupe(u8, s.id());
        try closeAndDestroy(s);
        return id;
    }

    fn writeRawLog(t: *TestEnv, id: []const u8, lines: []const RawLine) !void {
        var bytes: std.ArrayList(u8) = .empty;
        defer bytes.deinit(gpa);
        for (lines, 0..) |line, i| try log_mod.appendLine(gpa, &bytes, i + 1, 1000 + i, line.kind, line.body);
        const path = try gpa.print("{s}/log.jsonl", .{id});
        defer gpa.free(path);
        try t.tmp.dir.writeFile(io, .{ .sub_path = path, .data = bytes.items });
    }

    test "a log whose line 1 is not session_created owns no children" {
        var t: TestEnv = undefined;
        t.init(.{});
        defer t.deinit();
        const id = try closedRootId(&t);
        defer gpa.free(id);
        try writeRawLog(&t, id, &.{
            .{ .kind = .turn_started, .body = ",\"turn\":1" },
            .{ .kind = .child_spawned, .body = ",\"child\":\"kid\",\"work_id\":\"w1\"" },
        });
        const children = try session_mod.childrenOf(&t.env, id);
        defer {
            for (children) |c| gpa.free(c);
            gpa.free(children);
        }
        try testing.expectEqual(@as(usize, 0), children.len);
    }

    test "a later session_created line does not move the fork point" {
        var t: TestEnv = undefined;
        t.init(.{});
        defer t.deinit();
        const id = try closedRootId(&t);
        defer gpa.free(id);
        try writeRawLog(&t, id, &.{
            .{ .kind = .session_created, .body = ",\"id\":\"fork\",\"workspace\":\"/w\",\"role\":\"root\",\"host\":\"app\",\"forked_from\":{\"id\":\"source\",\"seq\":5}" },
            .{ .kind = .session_created, .body = ",\"id\":\"fork\",\"workspace\":\"/w\",\"role\":\"root\",\"host\":\"app\",\"forked_from\":{\"id\":\"source\",\"seq\":0}" },
            .{ .kind = .child_spawned, .body = ",\"child\":\"kid\",\"work_id\":\"w1\"" },
        });
        const children = try session_mod.childrenOf(&t.env, id);
        defer {
            for (children) |c| gpa.free(c);
            gpa.free(children);
        }
        try testing.expectEqual(@as(usize, 0), children.len);
    }

    test "a fork whose session_created cannot be read owns no children" {
        var t: TestEnv = undefined;
        t.init(.{});
        defer t.deinit();
        const id = try closedRootId(&t);
        defer gpa.free(id);
        try writeRawLog(&t, id, &.{
            .{ .kind = .session_created, .body = ",\"id\":\"fork\"" },
            .{ .kind = .child_spawned, .body = ",\"child\":\"kid\",\"work_id\":\"w1\"" },
        });
        const children = try session_mod.childrenOf(&t.env, id);
        defer {
            for (children) |c| gpa.free(c);
            gpa.free(children);
        }
        try testing.expectEqual(@as(usize, 0), children.len);
    }

    test "stateAt takes the fork point from line 1, so a later session_created does not count the source's child as the fork's" {
        var t: TestEnv = undefined;
        t.init(.{});
        defer t.deinit();
        const id = try closedRootId(&t);
        defer gpa.free(id);
        try writeRawLog(&t, id, &.{
            .{ .kind = .session_created, .body = ",\"id\":\"fork\",\"workspace\":\"/w\",\"role\":\"root\",\"host\":\"app\",\"forked_from\":{\"id\":\"source\",\"seq\":5}" },
            .{ .kind = .session_created, .body = ",\"id\":\"fork\",\"workspace\":\"/w\",\"role\":\"root\",\"host\":\"app\",\"forked_from\":{\"id\":\"source\",\"seq\":0}" },
            .{ .kind = .turn_started, .body = ",\"turn\":1" },
            .{ .kind = .child_spawned, .body = ",\"child\":\"kid\",\"work_id\":\"w1\"" },
            .{ .kind = .turn_committed, .body = ",\"turn\":1" },
        });
        var state = try session_mod.stateAt(&t.env, id, .{ .turn = 1 });
        defer state.deinit(gpa);
        try testing.expectEqual(@as(usize, 0), state.children.items.len);
    }

    test "verifySession takes the fork point from line 1, so a later session_created does not move it" {
        var t: TestEnv = undefined;
        t.init(.{});
        defer t.deinit();
        const id = try closedRootId(&t);
        defer gpa.free(id);
        try writeRawLog(&t, id, &.{
            .{ .kind = .session_created, .body = ",\"id\":\"fork\",\"workspace\":\"/w\",\"role\":\"root\",\"host\":\"app\",\"forked_from\":{\"id\":\"source\",\"seq\":5}" },
            .{ .kind = .session_created, .body = ",\"id\":\"fork\",\"workspace\":\"/w\",\"role\":\"root\",\"host\":\"app\",\"forked_from\":{\"id\":\"source\",\"seq\":0}" },
            .{ .kind = .turn_started, .body = ",\"turn\":1" },
            .{ .kind = .child_spawned, .body = ",\"child\":\"kid\",\"work_id\":\"w1\"" },
            .{ .kind = .snapshot, .body = ",\"covers_seq\":4,\"state\":{\"open_turn\":1,\"last_turn\":1,\"committed\":0,\"interrupted\":0,\"last_interrupted\":null,\"children\":[],\"last_compaction_seq\":null,\"compaction_offset\":null}" },
        });
        const verified = try session_mod.verifySession(&t.env, id, .{});
        try testing.expectEqual(@as(?u64, null), verified.damaged_at);
        try testing.expectEqual(@as(u64, 0), verified.bad_snapshots);
    }

    test "a read fault while collecting a parent's children fails the delete, and orphans no child" {
        if (!hooks) return error.SkipZigTest;
        var t: TestEnv = undefined;
        t.init(.{});
        defer t.deinit();
        const made = try parentWithChild(&t, false);
        defer gpa.free(made.parent);
        defer gpa.free(made.kid);

        t.fault.fail_error = error.Refused;
        t.fault.fail_next_read = true;
        try testing.expectError(error.AccessDenied, deleteWithoutIndex(&t.env, made.parent));
        const parent_kinds = try t.kinds(made.parent);
        defer gpa.free(parent_kinds);
        const kid_kinds = try t.kinds(made.kid);
        defer gpa.free(kid_kinds);
    }

    test "a fork point inside a fork's copied history offers the fork's copies, and a fork of the fork copies them again (D97)" {
        var t: TestEnv = undefined;
        t.init(.{});
        defer t.deinit();
        const made = try parentWithChild(&t, false);
        defer gpa.free(made.parent);
        defer gpa.free(made.kid);

        var at2 = try session_mod.stateAt(&t.env, made.parent, .{ .turn = 2 });
        defer at2.deinit(gpa);
        const kid = at2.children.items[0];
        const f1 = try session_mod.openForkWithChildren(&t.env, .{ .source = made.parent, .at = .{ .turn = 2 }, .workspace = "/w", .host = .app }, &.{
            .{ .id = kid.id, .work_id = kid.work_id, .outcome = kid.outcome.?, .spawn_data = kid.spawn_data },
        });
        defer gpa.free(f1.copies);
        const c1 = try gpa.dupe(u8, f1.copies[0].id());
        defer gpa.free(c1);
        try closeAndDestroy(f1.copies[0]);
        _ = try f1.session.append(&.{ .turn_started, item, .turn_committed });
        const f1_id = try gpa.dupe(u8, f1.session.id());
        defer gpa.free(f1_id);
        try closeAndDestroy(f1.session);

        var f1_at2 = try session_mod.stateAt(&t.env, f1_id, .{ .turn = 2 });
        defer f1_at2.deinit(gpa);
        try testing.expectEqual(@as(usize, 1), f1_at2.children.items.len);
        try testing.expectEqualStrings(c1, f1_at2.children.items[0].id);
        try testing.expectEqualStrings("w2", f1_at2.children.items[0].work_id);
        try testing.expectEqual(@as(?schema.Outcome, .failed), f1_at2.children.items[0].outcome);
        var f1_at1 = try session_mod.stateAt(&t.env, f1_id, .{ .turn = 1 });
        defer f1_at1.deinit(gpa);
        try testing.expectEqual(@as(usize, 1), f1_at1.children.items.len);
        const c1_at1 = f1_at1.children.items[0];
        try testing.expectEqualStrings(c1, c1_at1.id);
        try testing.expectEqualStrings("w1", c1_at1.work_id);
        try testing.expect(!c1_at1.open);
        try testing.expectEqual(@as(?schema.Outcome, .ok), c1_at1.outcome);
        try testing.expectEqualStrings("{\"agent\":\"kid\"}", c1_at1.spawn_data.?);
        var f1_at0 = try session_mod.stateAt(&t.env, f1_id, .{ .turn = 0 });
        defer f1_at0.deinit(gpa);
        try testing.expectEqual(@as(usize, 0), f1_at0.children.items.len);

        const f2 = try session_mod.openForkWithChildren(&t.env, .{ .source = f1_id, .at = .{ .turn = 1 }, .workspace = "/w", .host = .app }, &.{
            .{ .id = c1_at1.id, .work_id = c1_at1.work_id, .outcome = c1_at1.outcome.?, .spawn_data = c1_at1.spawn_data },
        });
        defer gpa.free(f2.copies);
        const c2 = try gpa.dupe(u8, f2.copies[0].id());
        defer gpa.free(c2);
        try testing.expectEqualStrings(c1, f2.copies[0].identity.forked_from.?.id);
        try closeAndDestroy(f2.copies[0]);
        try expectKinds(&t, c2, &.{ .session_created, .turn_started, .item, .turn_committed, .closed });
        const f2_id = try gpa.dupe(u8, f2.session.id());
        defer gpa.free(f2_id);
        try closeAndDestroy(f2.session);

        var f2_at1 = try session_mod.stateAt(&t.env, f2_id, .{ .turn = 1 });
        defer f2_at1.deinit(gpa);
        try testing.expectEqual(@as(usize, 1), f2_at1.children.items.len);
        try testing.expectEqualStrings(c2, f2_at1.children.items[0].id);
        try testing.expectEqual(@as(?schema.Outcome, .ok), f2_at1.children.items[0].outcome);
    }

    fn escapedItem(buf: []u8, n: usize) fold.Event {
        const head = "{\"text\":\"";
        const escaped_a = "\\u0061";
        @memcpy(buf[0..head.len], head);
        var len: usize = head.len;
        for (0..n) |_| {
            @memcpy(buf[len..][0..escaped_a.len], escaped_a);
            len += escaped_a.len;
        }
        @memcpy(buf[len..][0..2], "\"}");
        return .{ .item = .{ .type = "assistant", .data = buf[0 .. len + 2] } };
    }

    test "readSummary reports running out of memory while it reads the activity, snapshot and tail lines" {
        var t: TestEnv = undefined;
        t.init(.{ .snapshot_every_bytes = 4096 });
        defer t.deinit();
        const s = try newRoot(&t);
        var title_buf: [6002]u8 = undefined;
        title_buf[0] = '"';
        @memset(title_buf[1..6001], 'a');
        title_buf[6001] = '"';
        var first_buf: [8192]u8 = undefined;
        _ = try s.append(&.{ .{ .set = .{ .key = .title, .value = title_buf[0..] } }, .turn_started, escapedItem(&first_buf, 800) });
        var tail_buf: [4096]u8 = undefined;
        _ = try s.append(&.{escapedItem(&tail_buf, 520)});
        const id = try gpa.dupe(u8, s.id());
        defer gpa.free(id);
        try closeAndDestroy(s);
        var listed = try session_mod.readSummary(&t.env, id);
        defer listed.deinit(gpa);

        const Case = struct {
            fn run(allocator: std.mem.Allocator, from: *const session_mod.Env, id_: []const u8, want: *const session_mod.Summary) !void {
                var env = from.*;
                env.gpa = allocator;
                var summary = try session_mod.readSummary(&env, id_);
                defer summary.deinit(allocator);
                try testing.expectEqualStrings(id_, summary.identity.id);
                try testing.expectEqualStrings("/w", summary.identity.workspace);
                try testing.expectEqual(want.created_ms, summary.created_ms);
                try testing.expectEqual(want.updated_ms, summary.updated_ms);
                try testing.expectEqual(@as(u64, 1), summary.state.last_turn);
                try testing.expectEqual(@as(?u64, null), summary.state.open_turn);
                try testing.expectEqual(@as(u64, 1), summary.state.interrupted);
                try testing.expectEqual(want.state.last_seq, summary.state.last_seq);
                try testing.expectEqual(want.state.clean_exit, summary.state.clean_exit);
                try testing.expectEqualStrings(want.state.title.?, summary.state.title.?);
            }
        };
        try testing_allocator.expectOutOfMemoryNotLost(testing_allocator.no_resize, Case.run, .{ &t.env, id, &listed });
    }

    test "verifySession reports running out of memory while it checks a snapshot" {
        var t: TestEnv = undefined;
        t.init(.{ .snapshot_every_bytes = 1 });
        defer t.deinit();
        const s = try newRoot(&t);
        _ = try s.append(&.{ .turn_started, item, .turn_committed });
        const id = try gpa.dupe(u8, s.id());
        defer gpa.free(id);
        try closeAndDestroy(s);
        const want = try session_mod.verifySession(&t.env, id, .{});

        const Case = struct {
            fn run(allocator: std.mem.Allocator, from: *const session_mod.Env, id_: []const u8, lines: u64) !void {
                var env = from.*;
                env.gpa = allocator;
                const verified = try session_mod.verifySession(&env, id_, .{});
                try testing.expectEqual(@as(?u64, null), verified.damaged_at);
                try testing.expectEqual(@as(u64, 0), verified.bad_snapshots);
                try testing.expectEqual(@as(u64, 0), verified.bad_blobs);
                try testing.expectEqual(@as(?u64, null), verified.stopped_at);
                try testing.expectEqual(lines, verified.lines);
            }
        };
        try testing_allocator.expectOutOfMemoryNotLost(testing_allocator.no_resize, Case.run, .{ &t.env, id, want.lines });
    }

    test "childrenOf reports running out of memory while it reads a parent's child lines" {
        var t: TestEnv = undefined;
        t.init(.{});
        defer t.deinit();
        const p = try newRoot(&t);
        _ = try p.append(&.{.turn_started});
        const k = try newChild(&t, p.id());
        _ = try p.append(&.{.{ .child_spawned = .{ .child = k.id(), .work_id = "w1", .data = "{\"agent\":\"kid\"}" } }});
        const kid = try gpa.dupe(u8, k.id());
        defer gpa.free(kid);
        try closeAndDestroy(k);
        const parent = try gpa.dupe(u8, p.id());
        defer gpa.free(parent);
        try closeAndDestroy(p);

        const Case = struct {
            fn run(allocator: std.mem.Allocator, from: *const session_mod.Env, id_: []const u8, child: []const u8) !void {
                var env = from.*;
                env.gpa = allocator;
                const children = try session_mod.childrenOf(&env, id_);
                defer {
                    for (children) |c| allocator.free(c);
                    allocator.free(children);
                }
                try testing.expectEqual(@as(usize, 1), children.len);
                try testing.expectEqualStrings(child, children[0]);
            }
        };
        try testing_allocator.expectOutOfMemoryNotLost(testing_allocator.no_resize, Case.run, .{ &t.env, parent, kid });
    }

    test "childrenOf reports running out of memory for a fork's copied child, with the copy's id" {
        var t: TestEnv = undefined;
        t.init(.{});
        defer t.deinit();
        const made = try parentWithChild(&t, false);
        defer gpa.free(made.parent);
        defer gpa.free(made.kid);
        var at = try session_mod.stateAt(&t.env, made.parent, .{ .turn = 1 });
        defer at.deinit(gpa);
        const kid = at.children.items[0];
        const forked = try session_mod.openForkWithChildren(&t.env, .{ .source = made.parent, .at = .{ .turn = 1 }, .workspace = "/w", .host = .app }, &.{
            .{ .id = kid.id, .work_id = kid.work_id, .outcome = kid.outcome.?, .spawn_data = kid.spawn_data },
        });
        defer gpa.free(forked.copies);
        const copy = try gpa.dupe(u8, forked.copies[0].id());
        defer gpa.free(copy);
        try closeAndDestroy(forked.copies[0]);
        const fork = try gpa.dupe(u8, forked.session.id());
        defer gpa.free(fork);
        try closeAndDestroy(forked.session);

        const Case = struct {
            fn run(allocator: std.mem.Allocator, from: *const session_mod.Env, id_: []const u8, want: []const u8) !void {
                var env = from.*;
                env.gpa = allocator;
                const children = try session_mod.childrenOf(&env, id_);
                defer {
                    for (children) |c| allocator.free(c);
                    allocator.free(children);
                }
                try testing.expectEqual(@as(usize, 1), children.len);
                try testing.expectEqualStrings(want, children[0]);
            }
        };
        try testing_allocator.expectOutOfMemoryNotLost(testing_allocator.no_resize, Case.run, .{ &t.env, fork, copy });
    }

    test "stateAt reports running out of memory at a fork point in a fork's copied history, with the fork's copies (D97)" {
        var t: TestEnv = undefined;
        t.init(.{});
        defer t.deinit();
        const made = try parentWithChild(&t, false);
        defer gpa.free(made.parent);
        defer gpa.free(made.kid);

        var at2 = try session_mod.stateAt(&t.env, made.parent, .{ .turn = 2 });
        defer at2.deinit(gpa);
        const kid = at2.children.items[0];
        const f1 = try session_mod.openForkWithChildren(&t.env, .{ .source = made.parent, .at = .{ .turn = 2 }, .workspace = "/w", .host = .app }, &.{
            .{ .id = kid.id, .work_id = kid.work_id, .outcome = kid.outcome.?, .spawn_data = kid.spawn_data },
        });
        defer gpa.free(f1.copies);
        try closeAndDestroy(f1.copies[0]);
        _ = try f1.session.append(&.{ .turn_started, item, .turn_committed });
        const f1_id = try gpa.dupe(u8, f1.session.id());
        defer gpa.free(f1_id);
        try closeAndDestroy(f1.session);

        var f1_at1 = try session_mod.stateAt(&t.env, f1_id, .{ .turn = 1 });
        defer f1_at1.deinit(gpa);
        const c1 = f1_at1.children.items[0];
        const f2 = try session_mod.openForkWithChildren(&t.env, .{ .source = f1_id, .at = .{ .turn = 1 }, .workspace = "/w", .host = .app }, &.{
            .{ .id = c1.id, .work_id = c1.work_id, .outcome = c1.outcome.?, .spawn_data = c1.spawn_data },
        });
        defer gpa.free(f2.copies);
        const f2_id = try gpa.dupe(u8, f2.session.id());
        defer gpa.free(f2_id);
        const c2 = try gpa.dupe(u8, f2.copies[0].id());
        defer gpa.free(c2);
        try closeAndDestroy(f2.copies[0]);
        try closeAndDestroy(f2.session);

        const Case = struct {
            fn run(allocator: std.mem.Allocator, from: *const session_mod.Env, source: []const u8, want: []const u8) !void {
                var env = from.*;
                env.gpa = allocator;
                var state = try session_mod.stateAt(&env, source, .{ .turn = 1 });
                defer state.deinit(allocator);
                try testing.expectEqual(@as(u64, 1), state.last_turn);
                try testing.expectEqual(@as(u64, 1), state.committed);
                try testing.expectEqual(@as(usize, 1), state.children.items.len);
                const child = state.children.items[0];
                try testing.expectEqualStrings(want, child.id);
                try testing.expectEqualStrings("w1", child.work_id);
                try testing.expect(!child.open);
                try testing.expectEqual(@as(?schema.Outcome, .ok), child.outcome);
            }
        };
        try testing_allocator.expectOutOfMemoryNotLost(testing_allocator.no_resize, Case.run, .{ &t.env, f2_id, c2 });
    }

    test "a fork reports running out of memory while it copies the source's lines and a child's lines (D97)" {
        var t: TestEnv = undefined;
        t.init(.{});
        defer t.deinit();
        const made = try parentWithChild(&t, false);
        defer gpa.free(made.parent);
        defer gpa.free(made.kid);
        var at1 = try session_mod.stateAt(&t.env, made.parent, .{ .turn = 1 });
        defer at1.deinit(gpa);
        const kid = at1.children.items[0];
        const kids = [_]session_mod.ChildCopy{.{ .id = kid.id, .work_id = kid.work_id, .outcome = kid.outcome.?, .spawn_data = kid.spawn_data }};

        const Case = struct {
            fn run(allocator: std.mem.Allocator, from: *const session_mod.Env, source: []const u8, children: []const session_mod.ChildCopy) !void {
                var env = from.*;
                env.gpa = allocator;
                const forked = try session_mod.openForkWithChildren(&env, .{ .source = source, .at = .{ .turn = 1 }, .workspace = "/w", .host = .app }, children);
                defer allocator.free(forked.copies);
                const checked = check(allocator, forked, source, children);
                for (forked.copies) |copy| try closeAndDestroy(copy);
                try closeAndDestroy(forked.session);
                try checked;
            }

            fn check(allocator: std.mem.Allocator, forked: session_mod.Forked, source: []const u8, children: []const session_mod.ChildCopy) !void {
                try testing.expectEqual(children.len, forked.copies.len);
                try testing.expectEqualStrings(source, forked.session.identity.forked_from.?.id);
                try testing.expectEqualStrings("/w", forked.session.identity.workspace);
                try testing.expectEqualStrings(children[0].id, forked.copies[0].identity.forked_from.?.id);
                var state = try forked.session.stateCopy(allocator);
                defer state.deinit(allocator);
                try testing.expectEqual(children.len, state.children.items.len);
                try testing.expectEqualStrings(forked.copies[0].id(), state.children.items[0].id);
                try testing.expectEqualStrings(children[0].work_id, state.children.items[0].work_id);
                try testing.expectEqual(@as(?schema.Outcome, children[0].outcome), state.children.items[0].outcome);
            }
        };
        try testing_allocator.expectOutOfMemoryNotLost(testing_allocator.no_resize, Case.run, .{ &t.env, made.parent, kids[0..] });

        const Plain = struct {
            fn run(allocator: std.mem.Allocator, from: *const session_mod.Env, source: []const u8) !void {
                var env = from.*;
                env.gpa = allocator;
                const forked = try session_mod.openFork(&env, .{ .source = source, .at = .{ .turn = 1 }, .workspace = "/w", .host = .app });
                try testing.expectEqualStrings(source, forked.identity.forked_from.?.id);
                try testing.expectEqualStrings("/w", forked.identity.workspace);
                try closeAndDestroy(forked);
            }
        };
        try testing_allocator.expectOutOfMemoryNotLost(testing_allocator.no_resize, Plain.run, .{ &t.env, made.parent });

        const items_src = try newRoot(&t);
        _ = try items_src.append(&.{ .turn_started, item, .turn_committed });
        const items_id = try gpa.dupe(u8, items_src.id());
        defer gpa.free(items_id);
        try closeAndDestroy(items_src);
        try testing_allocator.expectOutOfMemoryNotLost(testing_allocator.no_resize, Plain.run, .{ &t.env, items_id });
    }

    test "a fork made without copies offers none inside its copied history (D97)" {
        var t: TestEnv = undefined;
        t.init(.{});
        defer t.deinit();
        const made = try parentWithChild(&t, false);
        defer gpa.free(made.parent);
        defer gpa.free(made.kid);
        const forked = try session_mod.openForkWithChildren(&t.env, .{ .source = made.parent, .at = .{ .turn = 2 }, .workspace = "/w", .host = .app }, &.{});
        defer gpa.free(forked.copies);
        const fork_id = try gpa.dupe(u8, forked.session.id());
        defer gpa.free(fork_id);
        try closeAndDestroy(forked.session);
        for ([_]u64{ 0, 1, 2 }) |turn| {
            var at = try session_mod.stateAt(&t.env, fork_id, .{ .turn = turn });
            defer at.deinit(gpa);
            try testing.expectEqual(@as(usize, 0), at.children.items.len);
        }
    }

    test "a copy cut inside a child's open turn ends that turn as cancelled (D97)" {
        var t: TestEnv = undefined;
        t.init(.{});
        defer t.deinit();
        const made = try parentWithChild(&t, true);
        defer gpa.free(made.parent);
        defer gpa.free(made.kid);
        const forked = try session_mod.openForkWithChildren(&t.env, .{ .source = made.parent, .at = .{ .turn = 1 }, .workspace = "/w", .host = .app }, &.{
            .{ .id = made.kid, .work_id = "w1", .outcome = .cancelled },
        });
        defer gpa.free(forked.copies);
        const copy = forked.copies[0];
        var copy_state = try copy.stateCopy(gpa);
        defer copy_state.deinit(gpa);
        try testing.expectEqual(@as(?u64, null), copy_state.open_turn);
        try testing.expectEqual(schema.Reason.cancel, copy_state.last_interrupted.?.reason);
        const copy_id = try gpa.dupe(u8, copy.id());
        defer gpa.free(copy_id);
        try closeAndDestroy(copy);
        try closeAndDestroy(forked.session);
        try expectKinds(&t, copy_id, &.{ .session_created, .turn_started, .item, .turn_interrupted, .closed });
    }

    fn otherRoots(t: *TestEnv, except: []const u8) ![][]u8 {
        var out: std.ArrayList([]u8) = .empty;
        errdefer {
            for (out.items) |id| gpa.free(id);
            out.deinit(gpa);
        }
        var it = t.tmp.dir.iterate();
        while (try it.next(io)) |entry| {
            if (entry.kind != .directory or entry.name[0] == '.' or std.mem.eql(u8, entry.name, except)) continue;
            var page = session_mod.readPage(&t.env, gpa, entry.name, .start, .forward, 1) catch continue;
            defer page.deinit();
            if (page.entries.len == 0) continue;
            if (page.entries[0].body.?.session_created.role == .root) try out.append(gpa, try gpa.dupe(u8, entry.name));
        }
        return out.toOwnedSlice(gpa);
    }

    const power_loss_tests = struct {
        test "a power loss at any step of a fork with a child copy leaves the source whole and the fork with all its copies or none (D97)" {
            var step: u64 = 1;
            while (true) : (step += 1) {
                var t: TestEnv = undefined;
                t.init(.{});
                defer t.deinit();
                t.crashed = true;
                const made = try parentWithChild(&t, true);
                defer gpa.free(made.parent);
                defer gpa.free(made.kid);
                const parent_before = try t.kinds(made.parent);
                defer gpa.free(parent_before);
                const kid_before = try t.kinds(made.kid);
                defer gpa.free(kid_before);

                const base = t.fault.steps.load(.monotonic);
                t.fault.power_at_step = base + step;
                if (session_mod.openForkWithChildren(&t.env, .{ .source = made.parent, .at = .{ .turn = 1 }, .workspace = "/w", .host = .app }, &.{
                    .{ .id = made.kid, .work_id = "w1", .outcome = .cancelled },
                })) |forked| {
                    for (forked.copies) |copy| {
                        copy.close() catch {};
                        copy.destroy();
                    }
                    gpa.free(forked.copies);
                    forked.session.close() catch {};
                    forked.session.destroy();
                } else |_| {}
                const reached = t.fault.steps.load(.monotonic) >= base + step;
                t.fault.power_at_step = null;
                t.fault.reboot();

                const parent_after = try t.kinds(made.parent);
                defer gpa.free(parent_after);
                try testing.expectEqualSlices(schema.Kind, parent_before, parent_after);
                const kid_after = try t.kinds(made.kid);
                defer gpa.free(kid_after);
                try testing.expectEqualSlices(schema.Kind, kid_before, kid_after);
                const forks = try otherRoots(&t, made.parent);
                defer {
                    for (forks) |id| gpa.free(id);
                    gpa.free(forks);
                }
                try testing.expect(forks.len <= 1);
                for (forks) |fork_id| {
                    var page = try session_mod.readPage(&t.env, gpa, fork_id, .start, .forward, 1 << 20);
                    defer page.deinit();
                    const point = page.entries[0].body.?.session_created.forked_from.?.seq;
                    var named: usize = 0;
                    for (page.entries) |entry| if (entry.seq > point and entry.kind == .child_spawned) {
                        named += 1;
                        var copy = try session_mod.readPage(&t.env, gpa, entry.body.?.child_spawned.child, .start, .forward, 1);
                        copy.deinit();
                    };
                    try testing.expectEqual(@as(usize, 1), named);
                }
                if (!reached) break;
            }
            try testing.expect(step > 5);
        }
    };

    test {
        if (hooks) _ = power_loss_tests;
    }

    const CopyLine = struct { kind: schema.Kind, ts: u64, reason: ?schema.Reason };

    fn copyLines(t: *TestEnv, id: []const u8) ![]CopyLine {
        var page = try session_mod.readPage(&t.env, gpa, id, .start, .forward, 1 << 20);
        defer page.deinit();
        const out = try gpa.alloc(CopyLine, page.entries.len);
        for (page.entries, out) |entry, *line| line.* = .{
            .kind = entry.kind.?,
            .ts = entry.ts_ms,
            .reason = if (entry.body.? == .turn_interrupted) entry.body.?.turn_interrupted.reason else null,
        };
        return out;
    }

    test "property: a fork's child copies are each child's log up to the fork point, for seeds 0 to 11 (D97)" {
        var seed: u64 = 0;
        while (seed < 12) : (seed += 1) {
            errdefer std.debug.print("fork child copy property failed at seed={d}\n", .{seed});
            var prng = std.Random.DefaultPrng.init(seed);
            const random = prng.random();
            var t: TestEnv = undefined;
            t.init(.{});
            defer t.deinit();
            const Kid = struct { s: *Session, id: []u8, turn_open: bool = false, work_open: bool = false, works: usize = 0 };
            var kids: std.ArrayList(Kid) = .empty;
            defer {
                for (kids.items) |kid| gpa.free(kid.id);
                kids.deinit(gpa);
            }
            var work_buf: [16]u8 = undefined;
            const p = try newRoot(&t);
            const parent = try gpa.dupe(u8, p.id());
            defer gpa.free(parent);
            var parent_open = true;
            var ended: u64 = 0;
            _ = try p.append(&.{.turn_started});
            var op: usize = 0;
            while (op < 40) : (op += 1) {
                switch (random.uintLessThan(u8, 6)) {
                    0 => {
                        _ = try p.append(&.{if (parent_open) .turn_committed else .turn_started});
                        if (parent_open) ended += 1;
                        parent_open = !parent_open;
                    },
                    1, 2 => if (kids.items.len < 3 and parent_open and random.boolean()) {
                        const k = try newChild(&t, parent);
                        try kids.append(gpa, .{ .s = k, .id = try gpa.dupe(u8, k.id()) });
                    } else if (kids.items.len > 0) {
                        const kid = &kids.items[random.uintLessThan(usize, kids.items.len)];
                        if (!kid.work_open and parent_open) {
                            kid.works += 1;
                            const work = try std.mem.print(&work_buf, "w{d}", .{kid.works});
                            _ = try p.append(&.{.{ .child_spawned = .{ .child = kid.s.id(), .work_id = work } }});
                            kid.work_open = true;
                        }
                    },
                    3 => if (kids.items.len > 0) {
                        const kid = &kids.items[random.uintLessThan(usize, kids.items.len)];
                        if (!kid.turn_open) {
                            _ = try kid.s.append(&.{ .turn_started, item });
                            kid.turn_open = true;
                        } else if (random.boolean()) {
                            _ = try kid.s.append(&.{item});
                        } else {
                            _ = try kid.s.append(&.{.turn_committed});
                            kid.turn_open = false;
                        }
                    },
                    4 => if (kids.items.len > 0) {
                        const kid = &kids.items[random.uintLessThan(usize, kids.items.len)];
                        if (kid.work_open) {
                            const work = try std.mem.print(&work_buf, "w{d}", .{kid.works});
                            const outcomes = [_]schema.Outcome{ .ok, .failed, .cancelled };
                            _ = try p.append(&.{.{ .child_finished = .{ .child = kid.s.id(), .work_id = work, .outcome = outcomes[random.uintLessThan(usize, 3)] } }});
                            kid.work_open = false;
                        }
                    },
                    else => waitPast(&t, t.env.nowMs()),
                }
            }
            waitPast(&t, t.env.nowMs());
            for (kids.items) |kid| try closeAndDestroy(kid.s);
            try closeAndDestroy(p);
            if (ended == 0) continue;
            const at = 1 + random.uintLessThan(u64, ended);

            var state = try session_mod.stateAt(&t.env, parent, .{ .turn = at });
            defer state.deinit(gpa);
            var copies_asked: std.ArrayList(session_mod.ChildCopy) = .empty;
            defer copies_asked.deinit(gpa);
            for (state.children.items) |child| try copies_asked.append(gpa, .{
                .id = child.id,
                .work_id = child.work_id,
                .outcome = if (child.open) .cancelled else child.outcome orelse .cancelled,
            });
            const forked = try session_mod.openForkWithChildren(&t.env, .{ .source = parent, .at = .{ .turn = at }, .workspace = "/w", .host = .app }, copies_asked.items);
            defer gpa.free(forked.copies);
            const point_seq = forked.session.identity.forked_from.?.seq;
            try closeAndDestroy(forked.session);

            const parent_lines = try copyLines(&t, parent);
            defer gpa.free(parent_lines);
            const point_ms = parent_lines[point_seq - 1].ts;
            var page = try session_mod.readPage(&t.env, gpa, parent, .start, .forward, 1 << 20);
            defer page.deinit();
            for (kids.items) |kid| {
                var spawned_by_point = false;
                for (page.entries) |entry| if (entry.seq <= point_seq and entry.kind == .child_spawned and std.mem.eql(u8, entry.body.?.child_spawned.child, kid.id)) {
                    spawned_by_point = true;
                };
                var offered = false;
                for (state.children.items) |child| if (std.mem.eql(u8, child.id, kid.id)) {
                    offered = true;
                };
                try testing.expectEqual(spawned_by_point, offered);
            }
            for (forked.copies, copies_asked.items) |copy, asked| {
                const copy_id = try gpa.dupe(u8, copy.id());
                defer gpa.free(copy_id);
                try closeAndDestroy(copy);
                const theirs = try copyLines(&t, asked.id);
                defer gpa.free(theirs);
                const mine = try copyLines(&t, copy_id);
                defer gpa.free(mine);
                var k: usize = 1;
                while (k < mine.len and k < theirs.len and mine[k].kind == theirs[k].kind and mine[k].ts == theirs[k].ts and mine[k].kind != .closed) : (k += 1) {}
                for (mine[1..k]) |line| try testing.expect(line.ts <= point_ms);
                if (k < theirs.len) try testing.expect(theirs[k].ts >= point_ms);
                var starts: usize = 0;
                var ends: usize = 0;
                for (mine[1..k]) |line| switch (line.kind) {
                    .turn_started => starts += 1,
                    .turn_committed, .turn_interrupted => ends += 1,
                    else => {},
                };
                if (starts > ends) {
                    try testing.expectEqual(schema.Kind.turn_interrupted, mine[k].kind);
                    try testing.expectEqual(@as(?schema.Reason, .cancel), mine[k].reason);
                    k += 1;
                }
                try testing.expectEqual(schema.Kind.closed, mine[k].kind);
                try testing.expectEqual(mine.len, k + 1);
            }
        }
    }

    test "a child copy of a child log with arbitrary bytes after its lines never panics and copies whole lines (D97)" {
        try testing.fuzz({}, fuzzChildCopy, .{ .corpus = &(.{""} ++ @import("build_options").fuzz_corpus_session_child_copy.*) });
    }

    test "every saved input of the session_child_copy fuzz target starts with the length of the bytes it holds, within its buffer" {
        try testing_corpus.expectSavedSlicesWithin(@import("build_options").fuzz_corpus_session_child_copy, child_copy_buffer_bytes);
    }

    const child_copy_buffer_bytes = 512;

    fn fuzzChildCopy(_: void, smith: *testing.Smith) anyerror!void {
        var buffer: [child_copy_buffer_bytes]u8 = undefined;
        const len = smith.slice(&buffer);
        const tail = buffer[0..len];
        var t: TestEnv = undefined;
        t.init(.{});
        defer t.deinit();
        const p = try newRoot(&t);
        defer closeAndDestroy(p) catch {};
        const k = try newChild(&t, p.id());
        _ = try k.append(&.{ .turn_started, item, .turn_committed });
        _ = try k.append(&.{ .turn_started, item });
        const kid = try gpa.dupe(u8, k.id());
        defer gpa.free(kid);
        try closeAndDestroy(k);
        {
            const dir = try t.env.s.openDir(t.env.root, kid);
            defer t.env.s.closeDir(dir);
            const file = try t.env.s.openFile(dir, "log.jsonl", .read_write);
            defer t.env.s.closeFile(file);
            try t.env.s.writeAt(file, tail, try t.env.s.length(file));
            try t.env.s.sync(file);
        }
        const cut: u64 = if (len == 0 or tail[0] < 64) 0 else if (tail[0] < 128) std.math.maxInt(u64) else t.env.nowMs();
        const copy = openChildCopy(&t.env, .{ .source = kid, .parent = p.id(), .workspace = "/w", .cut_ms = cut }) catch return;
        const copy_id = try gpa.dupe(u8, copy.id());
        defer gpa.free(copy_id);
        try closeAndDestroy(copy);
        var page = try session_mod.readPage(&t.env, gpa, copy_id, .start, .forward, 1 << 20);
        defer page.deinit();
        try testing.expect(!page.damaged);
        try testing.expectEqual(schema.Kind.closed, page.entries[page.entries.len - 1].kind.?);
    }

    test "a fork whose child copy fails is not made, so it never has some of its copies (D97)" {
        var t: TestEnv = undefined;
        t.init(.{});
        defer t.deinit();
        const made = try parentWithChild(&t, false);
        defer gpa.free(made.parent);
        defer gpa.free(made.kid);
        try testing.expectError(error.NotFound, session_mod.openForkWithChildren(&t.env, .{ .source = made.parent, .at = .{ .turn = 1 }, .workspace = "/w", .host = .app }, &.{
            .{ .id = made.kid, .work_id = "w1", .outcome = .ok },
            .{ .id = "missingchild", .work_id = "w9", .outcome = .ok },
        }));
        var roots: usize = 0;
        var sessions: usize = 0;
        var it = t.tmp.dir.iterate();
        while (try it.next(io)) |entry| {
            if (entry.kind != .directory or entry.name[0] == '.') continue;
            sessions += 1;
            var page = try session_mod.readPage(&t.env, gpa, entry.name, .start, .forward, 1);
            defer page.deinit();
            if (page.entries[0].body.?.session_created.role == .root) roots += 1;
        }
        try testing.expectEqual(@as(usize, 1), roots);
        try testing.expectEqual(@as(usize, 2), sessions);
    }

    fn expectLockStatus(env: *const session_mod.Env, id: []const u8, want: LockStatus) !void {
        try testing.expectEqual(want, try lockStatus(env, id));
    }

    fn lockFileLength(t: *TestEnv, id: []const u8) !u64 {
        const dir = try t.env.s.openDir(t.env.root, id);
        defer t.env.s.closeDir(dir);
        const file = try t.env.s.openFile(dir, "lock", .read_only);
        defer t.env.s.closeFile(file);
        return t.env.s.length(file);
    }

    test "lockStatus names the writer's PID while a session is open, and is free after a close or a crash" {
        var t: TestEnv = undefined;
        t.init(.{});
        defer t.deinit();
        const writer = try newRoot(&t);
        _ = try writer.append(&.{ .turn_started, .turn_committed });
        const id = try gpa.dupe(u8, writer.id());
        defer gpa.free(id);
        try expectLockStatus(&t.env, id, .{ .busy = currentPid() });
        try closeAndDestroy(writer);
        try expectLockStatus(&t.env, id, .free);
        try testing.expectEqual(@as(u64, 0), try lockFileLength(&t, id));

        {
            const dir = try t.env.s.openDir(t.env.root, id);
            defer t.env.s.closeDir(dir);
            const holder = try t.env.s.openFile(dir, "lock", .read_write);
            defer t.env.s.closeFile(holder);
            try testing.expect(try t.env.s.tryLock(holder));
            try expectLockStatus(&t.env, id, .{ .busy = null });
            try t.env.s.writeAt(holder, "not-a-pid\n", 0);
            try t.env.s.sync(holder);
            try expectLockStatus(&t.env, id, .{ .busy = null });
            t.env.s.unlock(holder);
        }

        const again = try resumeRoot(&t, id);
        try expectLockStatus(&t.env, id, .{ .busy = currentPid() });
        crash(&t, again);
        try expectLockStatus(&t.env, id, .free);
        try testing.expect(try lockFileLength(&t, id) > 0);
    }

    test "raw log with input_accepted, input_delivered, and input_withdrawn lines reads as known kinds" {
        var t: TestEnv = undefined;
        t.init(.{});
        defer t.deinit();

        const id = "rawinputtest";
        const dir = try t.env.s.ensureDir(t.env.root, id);
        defer t.env.s.closeDir(dir);
        const blobs = try t.env.s.ensureDir(dir, "blobs");
        t.env.s.closeDir(blobs);

        var bytes: std.ArrayList(u8) = .empty;
        defer bytes.deinit(gpa);
        const payloads = [_][]const u8{
            "{\"v\":1,\"seq\":1,\"ts\":1,\"kind\":\"session_created\",\"id\":\"rawinputtest\",\"workspace\":\"/w\",\"role\":\"root\",\"host\":\"app\"",
            "{\"v\":1,\"seq\":2,\"ts\":2,\"kind\":\"input_accepted\",\"id\":1,\"text\":\"queued\"",
            "{\"v\":1,\"seq\":3,\"ts\":3,\"kind\":\"turn_started\",\"turn\":1",
            "{\"v\":1,\"seq\":4,\"ts\":4,\"kind\":\"item\",\"turn\":1,\"type\":\"user\",\"data\":{\"text\":\"hi\"}",
            "{\"v\":1,\"seq\":5,\"ts\":5,\"kind\":\"input_delivered\",\"id\":1",
            "{\"v\":1,\"seq\":6,\"ts\":6,\"kind\":\"input_withdrawn\",\"id\":2",
            "{\"v\":1,\"seq\":7,\"ts\":7,\"kind\":\"turn_committed\",\"turn\":1",
            "{\"v\":1,\"seq\":8,\"ts\":8,\"kind\":\"closed\"",
        };
        for (payloads) |p| try log_mod.appendFramed(gpa, &bytes, p);

        const log_file = try t.env.s.createFile(dir, "log.jsonl");
        try t.env.s.writeAt(log_file, bytes.items, 0);
        try t.env.s.sync(log_file);
        t.env.s.closeFile(log_file);
        const lock_file = try t.env.s.createFile(dir, "lock");
        t.env.s.closeFile(lock_file);

        const s = try resumeRoot(&t, id);
        try closeAndDestroy(s);
        var page = try session_mod.readPage(&t.env, gpa, id, .start, .forward, 20);
        defer page.deinit();
        try testing.expectEqual(@as(usize, 9), page.entries.len);
        for (page.entries) |entry| {
            try testing.expect(entry.kind != null);
            try testing.expect(entry.body != null);
        }
    }

    test "input records are held before turn 1, published on turn 1, and do not sync" {
        try testing.expect(!session_mod.needsSync(&.{.{ .input_accepted = .{ .id = 1, .text = "hi" } }}));
        try testing.expect(!session_mod.needsSync(&.{.{ .input_delivered = .{ .id = 1 } }}));
        try testing.expect(!session_mod.needsSync(&.{.{ .input_withdrawn = .{ .id = 2 } }}));

        var t: TestEnv = undefined;
        t.init(.{});
        defer t.deinit();
        const s = try newRoot(&t);
        _ = try s.append(&.{
            .{ .input_accepted = .{ .id = 1, .text = "before turn 1" } },
            .{ .input_withdrawn = .{ .id = 1 } },
            .{ .input_accepted = .{ .id = 2, .text = "for turn 1" } },
        });
        try testing.expectError(error.InvalidTransition, s.append(&.{item}));
        _ = try s.append(&.{ .turn_started, item, .{ .input_delivered = .{ .id = 2 } }, .turn_committed });

        const accepted_seq = try s.append(&.{.{ .input_accepted = .{ .id = 3, .text = "after turn 1" } }});
        const delivered_seq = try s.append(&.{.{ .input_delivered = .{ .id = 3 } }});
        const withdrawn_seq = try s.append(&.{.{ .input_withdrawn = .{ .id = 4 } }});
        s.sync_mutex.lockUncancelable(io);
        const synced = s.synced_seq;
        s.sync_mutex.unlock(io);
        try testing.expect(synced < accepted_seq);
        try testing.expect(synced < delivered_seq);
        try testing.expect(synced < withdrawn_seq);

        const id = try gpa.dupe(u8, s.id());
        defer gpa.free(id);
        try closeAndDestroy(s);
        try expectKinds(&t, id, &.{
            .session_created,
            .input_accepted,
            .input_withdrawn,
            .input_accepted,
            .turn_started,
            .item,
            .input_delivered,
            .turn_committed,
            .input_accepted,
            .input_delivered,
            .input_withdrawn,
            .closed,
        });
    }
};

test {
    _ = session_tests;
}

const session_model_tests = struct {
    const session_mod = @import("session.zig");
    const Fault = @import("storage_fault.zig").Fault;

    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    const Io = std.Io;

    fn readLog(root: Io.Dir, id: []const u8) !?[]u8 {
        var path: [300]u8 = undefined;
        const visible = try std.mem.print(&path, "{s}/log.jsonl", .{id});
        if (root.readFileAlloc(io, visible, gpa, .limited(8 << 20))) |bytes| return bytes else |_| {}
        const staged = try std.mem.print(&path, ".tmp/{s}/log.jsonl", .{id});
        if (root.readFileAlloc(io, staged, gpa, .limited(8 << 20))) |bytes| return bytes else |_| {}
        return null;
    }

    const DiskLine = struct { seq: u64, kind: ?schema.Kind, body: ?schema.Body };

    fn diskLines(arena: std.mem.Allocator, bytes: []const u8) ![]DiskLine {
        var out: std.ArrayList(DiskLine) = .empty;
        var at: usize = 0;
        while (std.mem.findScalarPos(u8, bytes, at, '\n')) |nl| : (at = nl + 1) {
            const line = bytes[at .. nl + 1];
            const header = log_mod.checkLine(line) catch {
                try out.append(arena, .{ .seq = 0, .kind = null, .body = null });
                continue;
            };
            const body: ?schema.Body = if (header.kind) |k|
                schema.parseBody(arena, k, log_mod.lineBody(line, header)) catch null
            else
                null;
            try out.append(arena, .{ .seq = header.seq, .kind = header.kind, .body = body });
        }
        return out.items;
    }

    fn exists(root: Io.Dir, path: []const u8) bool {
        _ = root.statFile(io, path, .{ .follow_symlinks = false }) catch return false;
        return true;
    }

    fn testEnv(tmp: *testing.TmpDir, fault: *Fault, options: session_mod.Options) session_mod.Env {
        return .{
            .gpa = gpa,
            .s = .{ .io = io, .fault = fault },
            .root = .{ .handle = tmp.dir },
            .options = options,
        };
    }

    fn runTurnTrace(case: []const u8, planted: trace.Planted) !void {
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        var fault = Fault.init(gpa, io, 1);
        defer fault.deinit();
        var tracer: trace.TurnTraces = .{ .gpa = gpa, .io = io, .root = tmp.dir, .dir = trace.default_dir, .case = case };
        defer tracer.deinit();
        var env = testEnv(&tmp, &fault, .{});
        env.observer = tracer.observer();
        env.planted = planted;
        const item: fold.Event = .{ .item = .{ .type = "assistant", .data = "{}" } };

        const s = try session_mod.openNew(&env, .{ .workspace = "/w", .host = .app });
        _ = try s.append(&.{.{ .set = .{ .key = .title, .value = "\"t\"" } }});
        _ = try s.append(&.{ .turn_started, item, item });
        try testing.expectError(error.InvalidTransition, s.append(&.{.turn_started}));
        _ = try s.append(&.{ .{ .compacted = "{}" }, .turn_committed });
        if (planted == .accept_item_outside_turn) _ = try s.append(&.{item});
        _ = try s.append(&.{ .turn_started, item });
        const id = try gpa.dupe(u8, s.id());
        defer gpa.free(id);
        s.abandon();
        tracer.crash(id);

        const r = try session_mod.openResume(&env, .{ .id = id, .workspace = "/moved", .host = .app });
        _ = try r.append(&.{ .turn_started, item });
        try r.close();
        r.destroy();

        const again = try session_mod.openResume(&env, .{ .id = id, .workspace = "/moved", .host = .ask });
        _ = try again.append(&.{ .{ .set = .{ .key = .prefs, .value = "{}" } }, .turn_started, .{ .turn_interrupted = .cancel } });
        try again.close();
        again.destroy();
        try testing.expectEqual(@as(usize, 1), tracer.traced().len);
        try tracer.finish();
    }

    test "TurnLifecycle trace: turns, a refusal, a crash, reopen, close" {
        try runTurnTrace("turns-crash-reopen-close", .none);
    }

    test "TurnLifecycle trace: planted bug, an item outside a turn" {
        try runTurnTrace("planted-accept_item_outside_turn", .accept_item_outside_turn);
    }

    const LifecycleTracer = struct {
        trace: trace.Trace,
        root: Io.Dir,
        fault: *Fault,
        ids: [2]?[]u8 = .{ null, null },
        step: [2][]const u8 = .{ "idle", "idle" },
        acked: [2]bool = .{ false, false },

        const labels = [2][]const u8{ "s1", "s2" };

        fn observer(t: *LifecycleTracer) session_mod.Observer {
            return .{ .context = t, .notify = notify };
        }

        fn deinit(t: *LifecycleTracer) void {
            for (t.ids) |maybe| if (maybe) |id| gpa.free(id);
        }

        fn slot(t: *LifecycleTracer, id: []const u8) usize {
            for (t.ids, 0..) |maybe, i| {
                if (maybe) |known| if (std.mem.eql(u8, known, id)) return i;
            }
            for (&t.ids, 0..) |*maybe, i| if (maybe.* == null) {
                maybe.* = gpa.dupe(u8, id) catch @panic("oom");
                return i;
            };
            @panic("more than two traced sessions");
        }

        fn notify(context: *anyopaque, session: *Session, what: session_mod.Observed) void {
            const t: *LifecycleTracer = @ptrCast(@alignCast(context));
            const i = t.slot(session.id());
            const move: ?struct { []const u8, []const u8 } = switch (what) {
                .opened_new => .{ "mem", "OpenNew" },
                .made_tmp => .{ "tmpdir", "MkTmp" },
                .wrote_line => |w| if (w.seq == 1) .{ "written", "WriteLine1" } else null,
                .publish_synced => .{ "synced", "FsyncLog" },
                .renamed => .{ "renamed", "Rename" },
                .published => .{ "done", "FsyncDirAndAck" },
                else => null,
            };
            const m = move orelse return;
            t.step[i] = m[0];
            if (std.mem.eql(u8, m[0], "done")) t.acked[i] = true;
            t.emit(m[1], labels[i]);
        }

        fn crashed(t: *LifecycleTracer, event: []const u8) void {
            for (&t.step) |*step| {
                if (!std.mem.eql(u8, step.*, "idle") and !std.mem.eql(u8, step.*, "done")) step.* = "dead";
            }
            t.emit(event, null);
        }

        fn sweep(t: *LifecycleTracer, s: storage.Storage, i: usize) !void {
            const tmp = try s.openDir(.{ .handle = t.root }, ".tmp");
            defer s.closeDir(tmp);
            try s.deleteTree(tmp, t.ids[i].?);
            t.emit("Sweep", labels[i]);
        }

        fn where(t: *LifecycleTracer, i: usize) []const u8 {
            const id = t.ids[i] orelse return "none";
            var path: [300]u8 = undefined;
            if (exists(t.root, id)) return "visible";
            if (exists(t.root, std.mem.print(&path, ".tmp/{s}", .{id}) catch return "none")) return "tmp";
            return "none";
        }

        fn line1(t: *LifecycleTracer, i: usize) []const u8 {
            const id = t.ids[i] orelse return "none";
            const folder = t.where(i);
            if (std.mem.eql(u8, folder, "none")) return "none";
            var path: [300]u8 = undefined;
            const dir_path = if (std.mem.eql(u8, folder, "visible")) id else std.mem.print(&path, ".tmp/{s}", .{id}) catch return "none";
            var dir = t.root.openDir(io, dir_path, .{}) catch return "none";
            defer dir.close(io);
            const bytes = dir.readFileAlloc(io, "log.jsonl", gpa, .limited(1 << 20)) catch return "none";
            defer gpa.free(bytes);
            const nl = std.mem.findScalar(u8, bytes, '\n') orelse return "none";
            return if (t.fault.isDurable(.{ .handle = dir }, "log.jsonl", nl + 1)) "durable" else "cached";
        }

        fn emit(t: *LifecycleTracer, event: []const u8, s: ?[]const u8) void {
            const Per = struct { s1: []const u8, s2: []const u8 };
            const PerBool = struct { s1: bool, s2: bool };
            const step: Per = .{ .s1 = t.step[0], .s2 = t.step[1] };
            const where_: Per = .{ .s1 = t.where(0), .s2 = t.where(1) };
            const line1_: Per = .{ .s1 = t.line1(0), .s2 = t.line1(1) };
            const acked: PerBool = .{ .s1 = t.acked[0], .s2 = t.acked[1] };
            if (s) |label| {
                t.trace.write(.{ .event = event, .s = label, .step = step, .where = where_, .line1 = line1_, .acked = acked });
            } else {
                t.trace.write(.{ .event = event, .step = step, .where = where_, .line1 = line1_, .acked = acked });
            }
        }
    };

    const KillAt = struct {
        inner: session_mod.Observer,
        fault: *Fault,
        at: std.meta.Tag(session_mod.Observed),
        fired: bool = false,

        fn observer(k: *KillAt) session_mod.Observer {
            return .{ .context = k, .notify = notify };
        }

        fn notify(context: *anyopaque, session: *Session, what: session_mod.Observed) void {
            const k: *KillAt = @ptrCast(@alignCast(context));
            k.inner.notify(k.inner.context, session, what);
            if (!k.fired and what == k.at) {
                k.fired = true;
                k.fault.kill();
            }
        }
    };

    fn runLifecycleTrace(case: []const u8, planted: trace.Planted, power_loss: bool) !void {
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        var fault = Fault.init(gpa, io, 5);
        defer fault.deinit();
        var tracer: LifecycleTracer = .{ .trace = try trace.Trace.create(gpa, io, "Lifecycle", case), .root = tmp.dir, .fault = &fault };
        defer tracer.deinit();
        var killer: KillAt = .{ .inner = tracer.observer(), .fault = &fault, .at = .renamed };
        var env = testEnv(&tmp, &fault, .{});
        env.observer = killer.observer();
        env.planted = planted;

        const s1 = try session_mod.openNew(&env, .{ .workspace = "/w", .host = .app });
        _ = try s1.append(&.{.{ .set = .{ .key = .title, .value = "\"one\"" } }});
        try testing.expectError(error.Io, s1.append(&.{.turn_started}));
        s1.abandon();
        if (power_loss) {
            _ = fault.powerLoss();
            tracer.crashed("PowerLoss");
            fault.reboot();
        } else {
            tracer.crashed("ProcessCrash");
            fault.restart();
        }
        if (std.mem.eql(u8, tracer.where(0), "tmp")) try tracer.sweep(env.s, 0);

        killer.fired = true;
        const s2 = try session_mod.openNew(&env, .{ .workspace = "/w", .host = .app });
        _ = try s2.append(&.{ .turn_started, .turn_committed });
        try s2.close();
        s2.destroy();
        try tracer.trace.finish();
    }

    test "Lifecycle trace: a crash mid-publish, a sweep, then a full publish" {
        try runLifecycleTrace("crash-after-rename", .none, false);
    }

    test "Lifecycle trace: a power loss mid-publish" {
        try runLifecycleTrace("power-loss-after-rename", .none, true);
    }

    test "Lifecycle trace: planted bug, rename before the log sync" {
        try runLifecycleTrace("planted-rename_before_fsync", .rename_before_fsync, false);
    }

    const SnapTracer = struct {
        trace: trace.Trace,
        root: Io.Dir,

        fn observer(t: *SnapTracer) session_mod.Observer {
            return .{ .context = t, .notify = notify };
        }

        fn notify(context: *anyopaque, session: *Session, what: session_mod.Observed) void {
            const t: *SnapTracer = @ptrCast(@alignCast(context));
            const w = switch (what) {
                .wrote_line => |w| w,
                else => return,
            };
            const event: []const u8 = switch (w.kind) {
                .set => "Set",
                .turn_started => "Start",
                .turn_committed => "Commit",
                .snapshot => "Snapshot",
                else => return,
            };
            t.emit(session.id(), event, w.seq);
        }

        const St = struct { pref: []const u8, turns: u64, open: bool };
        const TestEntry = struct { k: []const u8, v: []const u8, st: St };
        const empty: St = .{ .pref = "none", .turns = 0, .open = false };

        fn emit(t: *SnapTracer, id: []const u8, event: []const u8, upto_seq: u64) void {
            var arena_state = std.heap.ArenaAllocator.init(gpa);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            const bytes = (readLog(t.root, id) catch null) orelse return;
            defer gpa.free(bytes);
            const lines = diskLines(arena, bytes) catch return;
            var entries: std.ArrayList(TestEntry) = .empty;
            for (lines) |line| {
                if (line.seq > upto_seq) break;
                const body = line.body orelse continue;
                const entry: TestEntry = switch (body) {
                    .set => |s| .{ .k = "set", .v = unquote(s.value), .st = empty },
                    .turn_started => .{ .k = "start", .v = "none", .st = empty },
                    .turn_committed => .{ .k = "commit", .v = "none", .st = empty },
                    .snapshot => |snap| blk: {
                        var state = fold.decodeState(gpa, arena, snap.state) catch return;
                        defer state.deinit(gpa);
                        const pref = if (state.prefs) |p| arena.dupe(u8, unquote(p)) catch return else "none";
                        break :blk .{ .k = "snap", .v = "none", .st = .{ .pref = pref, .turns = state.committed, .open = state.open_turn != null } };
                    },
                    else => continue,
                };
                entries.append(arena, entry) catch return;
            }
            const last = entries.items[entries.items.len - 1];
            if (std.mem.eql(u8, event, "Set")) {
                t.trace.write(.{ .event = event, .v = last.v, .log = entries.items });
            } else {
                t.trace.write(.{ .event = event, .log = entries.items });
            }
        }

        fn unquote(raw: []const u8) []const u8 {
            return if (raw.len >= 2 and raw[0] == '"') raw[1 .. raw.len - 1] else raw;
        }
    };

    fn runSnapshotTrace(case: []const u8, planted: trace.Planted) !void {
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        var fault = Fault.init(gpa, io, 1);
        defer fault.deinit();
        var tracer: SnapTracer = .{ .trace = try trace.Trace.create(gpa, io, "ResumeSnapshot", case), .root = tmp.dir };
        var env = testEnv(&tmp, &fault, .{ .snapshot_every_bytes = 1 });
        env.observer = tracer.observer();
        env.planted = planted;
        const v1: fold.Event = .{ .set = .{ .key = .prefs, .value = "\"v1\"" } };
        const v2: fold.Event = .{ .set = .{ .key = .prefs, .value = "\"v2\"" } };

        const s = try session_mod.openNew(&env, .{ .workspace = "/w", .host = .app });
        _ = try s.append(&.{ v1, .turn_started });
        _ = try s.append(&.{v2});
        _ = try s.append(&.{.turn_committed});
        _ = try s.append(&.{ .turn_started, v1 });
        _ = try s.append(&.{ .turn_committed, .turn_started });
        const id = try gpa.dupe(u8, s.id());
        defer gpa.free(id);
        s.abandon();
        env.observer = null;
        const r = try session_mod.openResume(&env, .{ .id = id, .workspace = "/w", .host = .app });
        var state = try r.stateCopy(gpa);
        defer state.deinit(gpa);
        try r.close();
        r.destroy();
        if (planted == .none) {
            try testing.expectEqualStrings("\"v1\"", state.prefs.?);
            try testing.expectEqual(@as(u64, 2), state.committed);
        }
        try tracer.trace.finish();
    }

    test "ResumeSnapshot trace: a snapshot after every batch" {
        try runSnapshotTrace("snapshot-every-batch", .none);
    }

    test "ResumeSnapshot trace: planted bug, snapshots drop prefs" {
        try runSnapshotTrace("planted-snapshot_drops_field", .snapshot_drops_field);
    }

    threadlocal var thread_label: []const u8 = "t1";

    const LockTracer = struct {
        trace: trace.Trace,
        root: Io.Dir,
        id: []const u8,
        base: u64,
        mutex: Io.Mutex = .init,
        holder: []const u8 = "none",
        alive: [2]bool = .{ true, true },
        opened: [2]bool = .{ false, false },
        next_seq: [2]u64 = .{ 1, 1 },
        inside: [2][]const u8 = .{ "none", "none" },

        const labels = [2][]const u8{ "p1", "p2" };

        const Proc = struct {
            tracer: *LockTracer,
            p: usize,

            fn observer(proc: *Proc) session_mod.Observer {
                return .{ .context = proc, .notify = notify };
            }

            fn notify(context: *anyopaque, session: *Session, what: session_mod.Observed) void {
                const proc: *Proc = @ptrCast(@alignCast(context));
                const t = proc.tracer;
                t.mutex.lockUncancelable(io);
                defer t.mutex.unlock(io);
                switch (what) {
                    .mutex_acquired => {
                        t.inside[proc.p] = thread_label;
                        t.emitLocked("Acquire", proc.p, thread_label);
                    },
                    .mutex_releasing => {
                        t.inside[proc.p] = "none";
                        t.next_seq[proc.p] = t.relative(session.state.last_seq + 1);
                        t.emitLocked("WriteAndRelease", proc.p, thread_label);
                    },
                    else => {},
                }
            }
        };

        fn relative(t: *LockTracer, seq: u64) u64 {
            const bytes = (readLog(t.root, t.id) catch null) orelse return 0;
            defer gpa.free(bytes);
            var arena_state = std.heap.ArenaAllocator.init(gpa);
            defer arena_state.deinit();
            const lines = diskLines(arena_state.allocator(), bytes) catch return 0;
            var skipped: u64 = 0;
            for (lines) |line| {
                if (line.seq > t.base and line.seq < seq and line.kind == .closed) skipped += 1;
            }
            return seq - t.base - skipped;
        }

        fn event(t: *LockTracer, name: []const u8, p: usize, session: ?*Session) void {
            t.mutex.lockUncancelable(io);
            defer t.mutex.unlock(io);
            if (std.mem.eql(u8, name, "Open")) {
                t.holder = labels[p];
                t.opened[p] = true;
                t.next_seq[p] = t.relative(session.?.state.last_seq + 1);
            } else if (std.mem.eql(u8, name, "Close")) {
                t.holder = "none";
                t.opened[p] = false;
            } else if (std.mem.eql(u8, name, "Crash")) {
                t.alive[p] = false;
                t.opened[p] = false;
                t.inside[p] = "none";
                if (std.mem.eql(u8, t.holder, labels[p])) t.holder = "none";
            } else if (std.mem.eql(u8, name, "Restart")) {
                t.alive[p] = true;
            }
            t.emitLocked(name, p, null);
        }

        fn emitLocked(t: *LockTracer, name: []const u8, p: usize, thread: ?[]const u8) void {
            var arena_state = std.heap.ArenaAllocator.init(gpa);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            const Line = struct { seq: u64, by: []const u8 };
            var file: std.ArrayList(Line) = .empty;
            if (readLog(t.root, t.id) catch null) |bytes| {
                defer gpa.free(bytes);
                const lines = diskLines(arena, bytes) catch return;
                var skipped: u64 = 0;
                for (lines) |line| {
                    if (line.seq <= t.base) continue;
                    if (line.kind == .closed) {
                        skipped += 1;
                        continue;
                    }
                    const by: []const u8 = if (line.body) |body| switch (body) {
                        .set => |s| byOf(arena, s.value),
                        else => "?",
                    } else "?";
                    file.append(arena, .{ .seq = line.seq - t.base - skipped, .by = by }) catch return;
                }
            }
            const Bools = struct { p1: bool, p2: bool };
            const Nums = struct { p1: u64, p2: u64 };
            const Names = struct { p1: []const u8, p2: []const u8 };
            const state = .{
                .holder = t.holder,
                .alive = Bools{ .p1 = t.alive[0], .p2 = t.alive[1] },
                .opened = Bools{ .p1 = t.opened[0], .p2 = t.opened[1] },
                .nextSeq = Nums{ .p1 = t.next_seq[0], .p2 = t.next_seq[1] },
                .mutex = Names{ .p1 = t.inside[0], .p2 = t.inside[1] },
            };
            if (thread) |label| {
                t.trace.write(.{ .event = name, .p = labels[p], .t = label, .holder = state.holder, .alive = state.alive, .opened = state.opened, .nextSeq = state.nextSeq, .mutex = state.mutex, .file = file.items });
            } else {
                t.trace.write(.{ .event = name, .p = labels[p], .holder = state.holder, .alive = state.alive, .opened = state.opened, .nextSeq = state.nextSeq, .mutex = state.mutex, .file = file.items });
            }
        }

        fn byOf(arena: std.mem.Allocator, value: []const u8) []const u8 {
            const Parsed = struct { by: []const u8 };
            const parsed = std.json.parseFromSliceLeaky(Parsed, arena, value, .{}) catch return "?";
            return parsed.by;
        }
    };

    const LockWorker = struct {
        session: *Session,
        label: []const u8,
        value: []const u8,
        count: usize,
        failed: bool = false,

        fn run(w: *LockWorker) void {
            thread_label = w.label;
            for (0..w.count) |_| {
                _ = w.session.append(&.{.{ .set = .{ .key = .prefs, .value = w.value } }}) catch {
                    w.failed = true;
                    return;
                };
            }
        }
    };

    fn writeFromTwoThreads(s: *Session, value: []const u8) !void {
        var workers = [_]LockWorker{
            .{ .session = s, .label = "t1", .value = value, .count = 3 },
            .{ .session = s, .label = "t2", .value = value, .count = 3 },
        };
        var threads: [2]std.Thread = undefined;
        {
            var started: usize = 0;
            defer for (threads[0..started]) |thread| thread.join();
            for (&workers, &threads) |*w, *thread| {
                thread.* = try std.Thread.spawn(.{}, LockWorker.run, .{w});
                started += 1;
            }
        }
        for (workers) |w| try testing.expect(!w.failed);
    }

    fn runLockTrace(case: []const u8, planted: trace.Planted) !void {
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        var fault1 = Fault.init(gpa, io, 1);
        defer fault1.deinit();
        var fault2 = Fault.init(gpa, io, 2);
        defer fault2.deinit();
        var env1 = testEnv(&tmp, &fault1, .{ .lock_wait_ms = 20 });
        var env2 = testEnv(&tmp, &fault2, .{ .lock_wait_ms = 20 });
        env2.planted = planted;

        const setup = try session_mod.openNew(&env1, .{ .workspace = "/w", .host = .app });
        _ = try setup.append(&.{ .turn_started, .turn_committed });
        const id = try gpa.dupe(u8, setup.id());
        defer gpa.free(id);
        try setup.close();
        const base = setup.state.last_seq;
        setup.destroy();

        var tracer: LockTracer = .{ .trace = try trace.Trace.create(gpa, io, "WriterLock", case), .root = tmp.dir, .id = id, .base = base };
        var proc1: LockTracer.Proc = .{ .tracer = &tracer, .p = 0 };
        var proc2: LockTracer.Proc = .{ .tracer = &tracer, .p = 1 };
        env1.observer = proc1.observer();
        env2.observer = proc2.observer();
        const options: session_mod.ResumeOptions = .{ .id = id, .workspace = "/w", .host = .app };

        const a = try session_mod.openResume(&env1, options);
        tracer.event("Open", 0, a);
        if (planted == .skip_flock) {
            const b = try session_mod.openResume(&env2, options);
            tracer.event("Open", 1, b);
            b.abandon();
        } else {
            try testing.expectError(error.Busy, session_mod.openResume(&env2, options));
        }
        try writeFromTwoThreads(a, "{\"by\":\"p1\"}");
        a.abandon();
        tracer.event("Crash", 0, null);

        const b = try session_mod.openResume(&env2, options);
        tracer.event("Open", 1, b);
        try writeFromTwoThreads(b, "{\"by\":\"p2\"}");
        try b.close();
        tracer.event("Close", 1, null);
        b.destroy();

        tracer.event("Restart", 0, null);
        const c = try session_mod.openResume(&env1, options);
        tracer.event("Open", 0, c);
        try writeFromTwoThreads(c, "{\"by\":\"p1\"}");
        try c.close();
        tracer.event("Close", 0, null);
        c.destroy();
        try tracer.trace.finish();
    }

    test "WriterLock trace: two processes, two threads each, a crash and a takeover" {
        try runLockTrace("two-processes-two-threads", .none);
    }

    test "WriterLock trace: planted bug, resume skips the flock" {
        try runLockTrace("planted-skip_flock", .skip_flock);
    }

    const ForkTracer = struct {
        trace: trace.Trace,
        root: Io.Dir,
        ids: [3]?[]u8 = .{ null, null, null },
        st: [3][]const u8 = .{ "none", "none", "none" },
        published: [3]bool = .{ false, false, false },
        base: [3][]const Lg = .{ &.{}, &.{}, &.{} },
        base_arena: std.heap.ArenaAllocator,
        blob_hashes: [2][64]u8,
        horizon: ?struct { id: []const u8, seq: u64 } = null,

        const labels = [3][]const u8{ "s1", "s2", "s3" };
        const blob_labels = [2][]const u8{ "b1", "b2" };
        const Lg = struct { k: []const u8, b: []const u8 };

        fn init(t: *ForkTracer, case: []const u8, root: Io.Dir) !void {
            t.* = .{
                .trace = try trace.Trace.create(gpa, io, "Fork", case),
                .root = root,
                .base_arena = .init(gpa),
                .blob_hashes = .{ schema.blobHash("b1"), schema.blobHash("b2") },
            };
        }

        fn deinit(t: *ForkTracer) void {
            for (t.ids) |maybe| if (maybe) |id| gpa.free(id);
            t.base_arena.deinit();
        }

        fn observer(t: *ForkTracer) session_mod.Observer {
            return .{ .context = t, .notify = notify };
        }

        fn slot(t: *ForkTracer, id: []const u8) usize {
            for (t.ids, 0..) |maybe, i| {
                if (maybe) |known| if (std.mem.eql(u8, known, id)) return i;
            }
            for (&t.ids, 0..) |*maybe, i| if (maybe.* == null) {
                maybe.* = gpa.dupe(u8, id) catch @panic("oom");
                return i;
            };
            @panic("more than three traced sessions");
        }

        fn notify(context: *anyopaque, session: *Session, what: session_mod.Observed) void {
            const t: *ForkTracer = @ptrCast(@alignCast(context));
            const i = t.slot(session.id());
            if (session.identity.forked_from != null and !t.published[i]) {
                const origin = session.identity.forked_from.?;
                if (what != .published) return;
                t.published[i] = true;
                const src = t.slot(origin.id);
                var arena_state = std.heap.ArenaAllocator.init(gpa);
                defer arena_state.deinit();
                const source_lg = t.lgOf(arena_state.allocator(), src) catch return;
                const copied = source_lg[1..@intCast(origin.seq)];
                const kept = t.base_arena.allocator().alloc(Lg, copied.len) catch return;
                for (copied, kept) |from, *to| to.* = .{
                    .k = t.base_arena.allocator().dupe(u8, from.k) catch return,
                    .b = t.base_arena.allocator().dupe(u8, from.b) catch return,
                };
                t.base[i] = kept;
                t.st[i] = "live";
                t.emit("Fork", .{ .src = labels[src], .f = labels[i], .at = origin.seq });
                return;
            }
            const w = switch (what) {
                .wrote_line => |w| w,
                else => return,
            };
            t.horizon = .{ .id = session.id(), .seq = w.seq };
            defer t.horizon = null;
            switch (w.kind) {
                .session_created => {
                    t.st[i] = "live";
                    t.emit("Create", .{ .s = labels[i] });
                },
                .turn_started => t.emit("Start", .{ .s = labels[i] }),
                .turn_committed => t.emit("Commit", .{ .s = labels[i] }),
                .item => {
                    var arena_state = std.heap.ArenaAllocator.init(gpa);
                    defer arena_state.deinit();
                    const lg = t.lgOf(arena_state.allocator(), i) catch return;
                    t.emit("Item", .{ .s = labels[i], .b = lg[lg.len - 1].b });
                },
                else => {},
            }
        }

        fn putBlob(t: *ForkTracer, s: *Session, content: []const u8) ![64]u8 {
            const hash = try s.putBlob(content);
            t.emit("PutBlob", .{ .s = labels[t.slot(s.id())], .b = t.blobLabel(&hash) });
            return hash;
        }

        fn deleted(t: *ForkTracer, id: []const u8) void {
            const i = t.slot(id);
            t.st[i] = "deleted";
            t.emit("Delete", .{ .s = labels[i] });
        }

        fn blobLabel(t: *ForkTracer, hash: []const u8) []const u8 {
            for (t.blob_hashes, blob_labels) |known, label| {
                if (std.mem.eql(u8, &known, hash)) return label;
            }
            return "?";
        }

        fn folder(t: *ForkTracer, buffer: []u8, i: usize) ?[]const u8 {
            const id = t.ids[i] orelse return null;
            if (exists(t.root, id)) return id;
            const staged = std.mem.print(buffer, ".tmp/{s}", .{id}) catch return null;
            return if (exists(t.root, staged)) staged else null;
        }

        fn lgOf(t: *ForkTracer, arena: std.mem.Allocator, i: usize) ![]Lg {
            var out: std.ArrayList(Lg) = .empty;
            const id = t.ids[i] orelse return out.items;
            const bytes = (try readLog(t.root, id)) orelse return out.items;
            defer gpa.free(bytes);
            for (try diskLines(arena, bytes)) |line| {
                if (t.horizon) |h| if (std.mem.eql(u8, h.id, id) and line.seq > h.seq) break;
                const body = line.body orelse continue;
                const entry: Lg = switch (body) {
                    .session_created => .{ .k = "created", .b = "none" },
                    .turn_started => .{ .k = "start", .b = "none" },
                    .turn_committed => .{ .k = "commit", .b = "none" },
                    .item => |piece| .{ .k = "item", .b = if (piece.blobs.len > 0) t.blobLabel(piece.blobs[0]) else "none" },
                    else => continue,
                };
                try out.append(arena, entry);
            }
            return out.items;
        }

        fn linksOf(t: *ForkTracer, arena: std.mem.Allocator, i: usize) ![]const []const u8 {
            var out: std.ArrayList([]const u8) = .empty;
            var buffer: [300]u8 = undefined;
            const path = t.folder(&buffer, i) orelse return out.items;
            var dir = t.root.openDir(io, path, .{}) catch return out.items;
            defer dir.close(io);
            var blobs = dir.openDir(io, "blobs", .{ .iterate = true }) catch return out.items;
            defer blobs.close(io);
            var it = blobs.iterate();
            while (try it.next(io)) |entry| {
                if (!schema.validBlobHash(entry.name)) continue;
                try out.append(arena, t.blobLabel(entry.name));
            }
            std.mem.sort([]const u8, out.items, {}, lessString);
            return out.items;
        }

        fn lessString(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }

        fn emit(t: *ForkTracer, event: []const u8, args: anytype) void {
            var arena_state = std.heap.ArenaAllocator.init(gpa);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            const Set = struct { @"$set": []const []const u8 };
            const PerLg = struct { s1: []const Lg, s2: []const Lg, s3: []const Lg };
            const PerSet = struct { s1: Set, s2: Set, s3: Set };
            const PerSt = struct { s1: []const u8, s2: []const u8, s3: []const u8 };
            var lg: [3][]const Lg = undefined;
            var links: [3]Set = undefined;
            for (0..3) |i| {
                lg[i] = t.lgOf(arena, i) catch return;
                links[i] = .{ .@"$set" = t.linksOf(arena, i) catch return };
            }
            const state = .{
                .st = PerSt{ .s1 = t.st[0], .s2 = t.st[1], .s3 = t.st[2] },
                .lg = PerLg{ .s1 = lg[0], .s2 = lg[1], .s3 = lg[2] },
                .links = PerSet{ .s1 = links[0], .s2 = links[1], .s3 = links[2] },
                .base = PerLg{ .s1 = t.base[0], .s2 = t.base[1], .s3 = t.base[2] },
            };
            const Args = @TypeOf(args);
            if (@hasField(Args, "src")) {
                t.trace.write(.{ .event = event, .src = args.src, .f = args.f, .at = args.at, .st = state.st, .lg = state.lg, .links = state.links, .base = state.base });
            } else if (@hasField(Args, "b")) {
                t.trace.write(.{ .event = event, .s = args.s, .b = args.b, .st = state.st, .lg = state.lg, .links = state.links, .base = state.base });
            } else {
                t.trace.write(.{ .event = event, .s = args.s, .st = state.st, .lg = state.lg, .links = state.links, .base = state.base });
            }
        }
    };

    fn runForkTrace(case: []const u8, planted: trace.Planted) !void {
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        var fault = Fault.init(gpa, io, 1);
        defer fault.deinit();
        var tracer: ForkTracer = undefined;
        try tracer.init(case, tmp.dir);
        defer tracer.deinit();
        var env = testEnv(&tmp, &fault, .{});
        env.observer = tracer.observer();
        env.planted = planted;

        const s1 = try session_mod.openNew(&env, .{ .workspace = "/w", .host = .app });
        _ = try s1.append(&.{.turn_started});
        const b1 = try tracer.putBlob(s1, "b1");
        const r1 = [_][]const u8{&b1};
        _ = try s1.append(&.{ .{ .item = .{ .type = "tool_result", .data = "{}", .blobs = &r1 } }, .turn_committed });
        _ = try s1.append(&.{.turn_started});
        const b2 = try tracer.putBlob(s1, "b2");
        const r2 = [_][]const u8{&b2};
        _ = try s1.append(&.{ .{ .item = .{ .type = "tool_result", .data = "{}", .blobs = &r2 } }, .turn_committed });

        const s2 = try session_mod.openFork(&env, .{ .source = s1.id(), .at = .{ .turn = 1 }, .workspace = "/w", .host = .app });
        if (planted == .fork_skips_blob_link) {
            var missing: usize = 0;
            for ([_][]const u8{ &b1, &b2 }) |hash| {
                if (session_mod.readBlob(&env, gpa, s2.id(), hash)) |bytes| gpa.free(bytes) else |err| {
                    try testing.expectEqual(error.NotFound, err);
                    missing += 1;
                }
            }
            try testing.expectEqual(@as(usize, 1), missing);
            s1.abandon();
            s2.abandon();
            return tracer.trace.finish();
        }
        _ = try s2.append(&.{.turn_started});
        _ = try s2.append(&.{ .{ .item = .{ .type = "tool_result", .data = "{}", .blobs = &r2 } }, .turn_committed });

        const s1_id = try gpa.dupe(u8, s1.id());
        defer gpa.free(s1_id);
        s1.abandon();
        try session_tests.deleteWithoutIndex(&env, s1_id);
        tracer.deleted(s1_id);
        _ = try s2.append(&.{ .turn_started, .{ .item = .{ .type = "tool_result", .data = "{}", .blobs = &r1 } }, .turn_committed });

        const s3 = try session_mod.openFork(&env, .{ .source = s2.id(), .at = .{ .turn = 2 }, .workspace = "/w", .host = .app });
        _ = try s3.append(&.{ .turn_started, .turn_committed });
        s2.abandon();
        s3.abandon();
        try tracer.trace.finish();
    }

    test "Fork trace: fork, delete the source, fork the fork" {
        try runForkTrace("fork-delete-source-fork-again", .none);
    }

    test "Fork trace: planted bug, a fork skips a blob link" {
        try runForkTrace("planted-fork_skips_blob_link", .fork_skips_blob_link);
    }

    const SubTracer = struct {
        trace: trace.Trace,
        root: Io.Dir,
        parent: ?[]u8 = null,
        children: [2]?[]u8 = .{ null, null },
        published: [2]bool = .{ false, false },
        thread: [2][]const u8 = .{ "none", "none" },
        up: bool = true,
        repairing: bool = false,
        horizon: ?u64 = null,

        const labels = [2][]const u8{ "c1", "c2" };
        const Plog = struct { k: []const u8, c: []const u8, w: u64, o: []const u8 };

        fn deinit(t: *SubTracer) void {
            if (t.parent) |p| gpa.free(p);
            for (t.children) |maybe| if (maybe) |c| gpa.free(c);
        }

        fn observer(t: *SubTracer) session_mod.Observer {
            return .{ .context = t, .notify = notify };
        }

        fn slot(t: *SubTracer, child: []const u8) usize {
            for (t.children, 0..) |maybe, i| {
                if (maybe) |known| if (std.mem.eql(u8, known, child)) return i;
            }
            for (&t.children, 0..) |*maybe, i| if (maybe.* == null) {
                maybe.* = gpa.dupe(u8, child) catch @panic("oom");
                return i;
            };
            @panic("more than two traced children");
        }

        fn notify(context: *anyopaque, session: *Session, what: session_mod.Observed) void {
            const t: *SubTracer = @ptrCast(@alignCast(context));
            if (session.identity.role == .child) {
                const i = t.slot(session.id());
                switch (what) {
                    .published => {
                        t.published[i] = true;
                        t.thread[i] = "running";
                        t.emit("ChildStart", labels[i]);
                    },
                    .wrote_line => |w| if (w.kind == .turn_started and t.published[i] and
                        std.mem.eql(u8, t.thread[i], "starting"))
                    {
                        t.thread[i] = "running";
                        t.emit("ChildStart", labels[i]);
                    },
                    else => {},
                }
                return;
            }
            if (t.parent == null) t.parent = gpa.dupe(u8, session.id()) catch @panic("oom");
            switch (what) {
                .reopened => {
                    t.up = true;
                    t.repairing = true;
                    t.emit("Reopen", null);
                },
                .wrote_line => |w| {
                    if (w.kind != .child_spawned and w.kind != .child_finished) return;
                    t.horizon = w.seq;
                    defer t.horizon = null;
                    var arena_state = std.heap.ArenaAllocator.init(gpa);
                    defer arena_state.deinit();
                    const plog = t.plogOf(arena_state.allocator()) catch return;
                    const last = plog[plog.len - 1];
                    const i = t.slot(t.children[labelIndex(last.c)].?);
                    switch (w.kind) {
                        .child_spawned => {
                            t.thread[i] = "starting";
                            t.emit("Spawn", labels[i]);
                        },
                        else => if (w.cause == .child_repair) {
                            t.emit("RepairChild", labels[i]);
                        } else {
                            t.thread[i] = "none";
                            t.emit(if (std.mem.eql(u8, last.o, "cancelled")) "Cancel" else "ChildFinish", labels[i]);
                        },
                    }
                },
                else => {},
            }
        }

        fn labelIndex(label: []const u8) usize {
            return if (std.mem.eql(u8, label, "c1")) 0 else 1;
        }

        fn spawnable(t: *SubTracer, child: []const u8) void {
            _ = t.slot(child);
        }

        fn crash(t: *SubTracer) void {
            t.up = false;
            t.repairing = false;
            t.thread = .{ "none", "none" };
            t.emit("Crash", null);
        }

        fn repairDone(t: *SubTracer) void {
            t.repairing = false;
            t.emit("RepairDone", null);
        }

        fn plogOf(t: *SubTracer, arena: std.mem.Allocator) ![]Plog {
            var out: std.ArrayList(Plog) = .empty;
            const parent = t.parent orelse return out.items;
            const bytes = (try readLog(t.root, parent)) orelse return out.items;
            defer gpa.free(bytes);
            var works: [2]u64 = .{ 0, 0 };
            for (try diskLines(arena, bytes)) |line| {
                if (t.horizon) |h| if (line.seq > h) break;
                const body = line.body orelse continue;
                switch (body) {
                    .child_spawned => |c| {
                        const i = t.slot(c.child);
                        works[i] += 1;
                        try out.append(arena, .{ .k = "spawned", .c = labels[i], .w = works[i], .o = "none" });
                    },
                    .child_finished => |c| {
                        const i = t.slot(c.child);
                        try out.append(arena, .{ .k = "finished", .c = labels[i], .w = works[i], .o = @tagName(c.outcome) });
                    },
                    else => {},
                }
            }
            return out.items;
        }

        fn emit(t: *SubTracer, event: []const u8, c: ?[]const u8) void {
            var arena_state = std.heap.ArenaAllocator.init(gpa);
            defer arena_state.deinit();
            const plog = t.plogOf(arena_state.allocator()) catch return;
            var path: [300]u8 = undefined;
            var has_log: [2]bool = .{ false, false };
            for (t.children, 0..) |maybe, i| if (maybe) |child| {
                has_log[i] = exists(t.root, std.mem.print(&path, "{s}/log.jsonl", .{child}) catch continue);
            };
            const Bools = struct { c1: bool, c2: bool };
            const Names = struct { c1: []const u8, c2: []const u8 };
            const child_log: Bools = .{ .c1 = has_log[0], .c2 = has_log[1] };
            const thread: Names = .{ .c1 = t.thread[0], .c2 = t.thread[1] };
            if (c) |label| {
                t.trace.write(.{ .event = event, .c = label, .plog = plog, .childLog = child_log, .thread = thread, .up = t.up, .repairing = t.repairing });
            } else {
                t.trace.write(.{ .event = event, .plog = plog, .childLog = child_log, .thread = thread, .up = t.up, .repairing = t.repairing });
            }
        }
    };

    fn runSubagentsTrace(case: []const u8, planted: trace.Planted, finish_first: bool) !void {
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        var fault = Fault.init(gpa, io, 1);
        defer fault.deinit();
        var tracer: SubTracer = .{ .trace = try trace.Trace.create(gpa, io, "Subagents", case), .root = tmp.dir };
        defer tracer.deinit();
        var env = testEnv(&tmp, &fault, .{});
        env.observer = tracer.observer();
        env.planted = planted;

        const p = try session_mod.openNew(&env, .{ .workspace = "/w", .host = .app });
        _ = try p.append(&.{.turn_started});
        const parent_id = try gpa.dupe(u8, p.id());
        defer gpa.free(parent_id);

        const c1 = try session_mod.openNew(&env, .{ .workspace = "/w", .host = .child, .role = .child, .parent = parent_id });
        tracer.spawnable(c1.id());
        _ = try p.append(&.{.{ .child_spawned = .{ .child = c1.id(), .work_id = "w1" } }});
        _ = try c1.append(&.{ .turn_started, .turn_committed });
        if (finish_first) {
            _ = try p.append(&.{.{ .child_finished = .{ .child = c1.id(), .work_id = "w1", .outcome = .ok } }});
        }
        const c2 = try session_mod.openNew(&env, .{ .workspace = "/w", .host = .child, .role = .child, .parent = parent_id });
        tracer.spawnable(c2.id());
        _ = try p.append(&.{.{ .child_spawned = .{ .child = c2.id(), .work_id = "w1" } }});

        c1.abandon();
        c2.abandon();
        p.abandon();
        tracer.crash();

        const r = try session_mod.openResume(&env, .{ .id = parent_id, .workspace = "/w", .host = .app });
        tracer.repairDone();
        r.abandon();
        try tracer.trace.finish();
    }

    test "Subagents trace: one child finishes, one is lost in a crash" {
        try runSubagentsTrace("finish-then-lost", .none, true);
    }

    test "Subagents trace: a crash leaves one child interrupted and one lost" {
        try runSubagentsTrace("interrupted-and-lost", .none, false);
    }

    test "Subagents trace: planted bug, repair finishes a child twice" {
        try runSubagentsTrace("planted-repair_marks_child_twice", .repair_marks_child_twice, false);
    }

    test "Subagents trace: a named child fails, works again, is cancelled; a crash interrupts another" {
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        var fault = Fault.init(gpa, io, 1);
        defer fault.deinit();
        var tracer: SubTracer = .{ .trace = try trace.Trace.create(gpa, io, "Subagents", "second-work-cancel-interrupt"), .root = tmp.dir };
        defer tracer.deinit();
        var env = testEnv(&tmp, &fault, .{});
        env.observer = tracer.observer();

        const p = try session_mod.openNew(&env, .{ .workspace = "/w", .host = .app });
        _ = try p.append(&.{.turn_started});
        const parent_id = try gpa.dupe(u8, p.id());
        defer gpa.free(parent_id);

        const c1 = try session_mod.openNew(&env, .{ .workspace = "/w", .host = .child, .role = .child, .parent = parent_id });
        tracer.spawnable(c1.id());
        _ = try p.append(&.{.{ .child_spawned = .{ .child = c1.id(), .work_id = "w1", .data = "{\"name\":\"reviewer\"}" } }});
        _ = try c1.append(&.{ .turn_started, .turn_committed });
        _ = try p.append(&.{.{ .child_finished = .{ .child = c1.id(), .work_id = "w1", .outcome = .failed, .data = "{\"error\":\"e\"}" } }});
        _ = try p.append(&.{.{ .child_spawned = .{ .child = c1.id(), .work_id = "w2" } }});
        _ = try c1.append(&.{.turn_started});
        _ = try p.append(&.{.{ .child_finished = .{ .child = c1.id(), .work_id = "w2", .outcome = .cancelled } }});
        _ = try c1.append(&.{.{ .turn_interrupted = .cancel }});

        const c2 = try session_mod.openNew(&env, .{ .workspace = "/w", .host = .child, .role = .child, .parent = parent_id });
        tracer.spawnable(c2.id());
        _ = try p.append(&.{.{ .child_spawned = .{ .child = c2.id(), .work_id = "w1" } }});
        _ = try c2.append(&.{.turn_started});
        c1.abandon();
        c2.abandon();
        p.abandon();
        tracer.crash();

        const r = try session_mod.openResume(&env, .{ .id = parent_id, .workspace = "/w", .host = .app });
        tracer.repairDone();
        var state = try r.stateCopy(gpa);
        defer state.deinit(gpa);
        r.abandon();
        try tracer.trace.finish();

        try testing.expectEqual(@as(usize, 2), state.children.items.len);
        const named = state.children.items[0];
        try testing.expectEqualStrings("w2", named.work_id);
        try testing.expectEqual(@as(?schema.Outcome, .cancelled), named.outcome);
        try testing.expectEqual(@as(?[]u8, null), named.spawn_data);
        try testing.expectEqual(@as(?[]u8, null), named.finish_data);
        try testing.expectEqual(@as(?schema.Outcome, .interrupted), state.children.items[1].outcome);
        try testing.expect(!state.children.items[1].open);
    }
};

test {
    if (@import("storage.zig").hooks) _ = session_model_tests;
}
