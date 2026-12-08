const std = @import("std");
const fmt_rt = @import("../../shared/fmt_rt.zig");
const collections = @import("../../shared/collections.zig");
const io_mod = @import("../../shared/io.zig");
const indexer = @import("../../indexer/indexer.zig");
const config_write = @import("../config_write.zig");
const sandbox = @import("sandbox.zig");
const attempt = @import("attempt.zig");

const Allocator = std.mem.Allocator;
const flate = std.compress.flate;

pub const max_push_bytes: u64 = 512 * 1024 * 1024;
pub const max_chunk_input_bytes: u64 = 32 * 1024 * 1024;
pub const max_include_entries: usize = 10_000;
pub const include_budget_ms: i64 = 5_000;

const io_buffer_bytes: usize = 64 * 1024;
pub const lock_name = "lock";
const chunk_name = "push.chunk.tmp";
const max_run_id_bytes: usize = 64;
pub const busy_detail = "another remote run in this repository did not finish its file sync within 60 s";

pub const Options = struct {
    run_id: []const u8,
    include: []const []const u8 = &.{},
    bring_back: []const []const u8 = &.{},
    lock_wait_ms: u64 = config_write.lock_wait_ms,
    push_cap_bytes: u64 = max_push_bytes,
    chunk_input_bytes: u64 = max_chunk_input_bytes,
    include_entries: usize = max_include_entries,
    include_budget_ms: i64 = include_budget_ms,
};

pub const Result = struct {
    sent_files: usize,
    deleted_files: usize,
    scan_complete: bool,
    missing_include: []const []const u8,
    generation_reset: bool,
    session: sandbox.Session,
    size_note: sandbox.SizeNote,
};

pub fn push(ctx: *sandbox.Context, options: Options) sandbox.Outcome(Result) {
    return sandbox.settle(Result, ctx, pushInner(ctx, options));
}

fn pushInner(ctx: *sandbox.Context, options: Options) sandbox.Error!Result {
    if (!validRunId(options.run_id)) return sandbox.refuse(ctx, "push", 0, "the run id is not valid");
    var lock = io_mod.acquireTimedAdvisoryLockCancellable(ctx.state_dir, lock_name, options.lock_wait_ms, ctx.cancel) catch |err| return switch (err) {
        error.LockBusy => sandbox.refuse(ctx, "lock", 0, busy_detail),
        error.Cancelled => sandbox.refuse(ctx, "lock", 0, "Cancelled"),
        else => sandbox.refuseError(ctx, "lock", err),
    };
    defer lock.release();
    try sandbox.foldJournal(ctx);
    removeChunk(ctx, chunk_name);
    config_write.removeStaleTemps(ctx.state_dir, sandbox.manifest_temp_prefix, @divFloor(io_mod.milliTimestamp(), 1000));
    var session = try sandbox.establish(ctx);
    return pushAttempts(ctx, options, &session);
}

pub fn pushIsolated(ctx: *sandbox.Context, options: Options, session: *sandbox.Session) sandbox.Outcome(Result) {
    return sandbox.settle(Result, ctx, pushIsolatedInner(ctx, options, session));
}

fn pushIsolatedInner(ctx: *sandbox.Context, options: Options, session: *sandbox.Session) sandbox.Error!Result {
    if (!validRunId(options.run_id)) return sandbox.refuse(ctx, "push", 0, "the run id is not valid");
    return pushAttempts(ctx, options, session);
}

fn pushAttempts(ctx: *sandbox.Context, options: Options, session: *sandbox.Session) sandbox.Error!Result {
    while (true) {
        switch (try pushAttempt(ctx, options, session)) {
            .done => |result| return result,
            .refused => |outcome| switch (attempt.plan(.push, ctx.mode, outcome, ctx.used)) {
                .repair => {
                    ctx.used.repaired = true;
                    switch (ctx.mode) {
                        .remote => try sandbox.repairRoot(ctx, session),
                        .isolated => try sandbox.prepareIsolatedRoot(ctx, session),
                    }
                },
                .resume_session => {
                    ctx.used.recovered = true;
                    try sandbox.recover(ctx, session);
                },
                .refuse => |reason| return refusePush(ctx, reason, outcome),
                .done => unreachable,
            },
        }
    }
}

fn refusePush(ctx: *sandbox.Context, reason: attempt.Refusal, outcome: attempt.Outcome) sandbox.Error {
    return switch (reason) {
        .folder_missing => sandbox.refuse(ctx, "push", 400, "the sandbox folder is still missing"),
        .session_ended => sandbox.refuse(ctx, "push", goneStatusOf(outcome), "the sandbox session ended"),
        .not_sent, .failed => sandbox.refuse(ctx, "push", 0, "the push was refused"),
    };
}

fn goneStatusOf(outcome: attempt.Outcome) u16 {
    return switch (outcome) {
        .gone => |status| status,
        else => 0,
    };
}

const Answer = union(enum) {
    done: Result,
    refused: attempt.Outcome,
};

fn pushAttempt(ctx: *sandbox.Context, options: Options, session: *sandbox.Session) sandbox.Error!Answer {
    const mode = ctx.mode;
    const io = io_mod.getIo();
    var root = io_mod.openDirAbsoluteNoFollow(ctx.repo_root, .{ .iterate = true }) catch |err| return sandbox.refuseError(ctx, "scan", err);
    defer root.close(io);
    const chunk = if (mode == .isolated) try fmt_rt.allocPrint(ctx.alloc, ".fx-chunk-{s}", .{options.run_id}) else chunk_name;
    const repo: Repo = .{ .ctx = ctx, .root = root, .chunk = chunk };
    var manifest = if (mode == .isolated) sandbox.emptyManifest() else try sandbox.readManifest(ctx);
    const listing = try listTree(repo, options);
    var candidates: std.ArrayList(Candidate) = .empty;
    try planChanges(repo, &manifest, &listing, &candidates);
    const deletions = try deletionsOf(ctx.alloc, &manifest, &listing);
    const excludes = try excludesFor(ctx.alloc, &manifest, &listing);
    const roots = try rootsFor(ctx.alloc, &manifest, options.bring_back);
    const pending = if (mode == .remote) try pendingFor(ctx.alloc, &manifest, session.generation == .reset) else PendingNames{ .write = null, .hex = null };
    const pending_range = mode == .remote and (manifest.pending_back.len > 0 or mayHavePending(ctx));
    const sent: ?[]const u8 = if (pending_range and candidates.items.len > 0) try sentNames(ctx.alloc, candidates.items) else null;
    if (candidates.items.len == 0 and deletions.len == 0 and excludes.write == null and roots.write == null and pending.write == null) return .{ .done = resultOf(0, 0, &listing, session) };

    var total: u64 = 0;
    for (candidates.items) |candidate| total += candidate.node.size;
    if (total > options.push_cap_bytes) {
        const detail = try fmt_rt.allocPrint(ctx.alloc, "more than {d} bytes in one push", .{options.push_cap_bytes});
        return sandbox.refuse(ctx, "push", 0, detail);
    }

    const generation: ?[]const u8 = if (candidates.items.len > 0 and mode == .remote) try sandbox.freshGeneration(ctx) else null;
    var next = try nextFiles(ctx.alloc, &manifest, candidates.items, deletions);
    const list_changed = deletions.len > 0 or addsFiles(&manifest, candidates.items);
    var metadata = try metadataFor(ctx, options.run_id, deletions, &next, list_changed, generation, excludes.write, roots.write);
    metadata.pending_back = pending.write;
    metadata.sent = sent;
    metadata.sent_name = try fmt_rt.allocPrint(ctx.alloc, ".git/fx-sent-{s}", .{options.run_id});

    if (mode == .remote) try refuseUnreadableRecord(ctx, &manifest, next, excludes.hex, roots.hex, generation orelse manifest.generation orelse "");

    var start: usize = 0;
    while (true) {
        var end = start;
        var bytes: u64 = 0;
        while (end < candidates.items.len) : (end += 1) {
            const size = candidates.items[end].node.size;
            if (end > start and bytes + size > options.chunk_input_bytes) break;
            bytes += size;
        }
        const last = end == candidates.items.len;
        switch (try sendChunk(repo, session, candidates.items[start..end], if (last) metadata else null)) {
            .ok => {},
            else => |outcome| return .{ .refused = outcome },
        }
        if (last) break;
        start = end;
    }

    if (mode == .isolated) return .{ .done = resultOf(candidates.items.len, deletions.len, &listing, session) };
    const committed = generation orelse manifest.generation orelse return sandbox.refuse(ctx, "manifest", 0, "the manifest has no generation");
    const committed_manifest: sandbox.Manifest = .{
        .generation = committed,
        .files = next,
        .excludes = excludes.hex,
        .pending_back = manifest.pending_back,
        .brought = manifest.brought,
        .skipped = manifest.skipped,
        .bring_back_roots = roots.hex,
        .pending_sha = pending.hex,
    };
    try sandbox.commitManifest(ctx, &committed_manifest);
    return .{ .done = resultOf(candidates.items.len, deletions.len, &listing, session) };
}

fn refuseUnreadableRecord(ctx: *sandbox.Context, manifest: *const sandbox.Manifest, files: sandbox.FileMap, excludes: ?[]const u8, roots: ?[]const u8, generation: []const u8) sandbox.Error!void {
    const record: sandbox.Manifest = .{
        .generation = generation,
        .files = files,
        .excludes = excludes,
        .pending_back = manifest.pending_back,
        .brought = manifest.brought,
        .skipped = manifest.skipped,
        .bring_back_roots = roots,
    };
    const detail = (try sandbox.sizeRefusal(ctx.alloc, &record)) orelse return;
    return sandbox.refuse(ctx, "push", 0, detail);
}

fn resultOf(sent: usize, deleted: usize, listing: *const Listing, session: *const sandbox.Session) Result {
    return .{
        .sent_files = sent,
        .deleted_files = deleted,
        .scan_complete = listing.complete,
        .missing_include = listing.missing,
        .generation_reset = session.generation == .reset,
        .session = session.*,
        .size_note = session.size_note,
    };
}

const Repo = struct {
    ctx: *sandbox.Context,
    root: std.Io.Dir,
    chunk: []const u8 = chunk_name,
};

const Node = struct {
    link: bool,
    size: u64,
    mtime_ns: i64,
    mode: u32,
};

const NodeMap = collections.StringArrayMap(Node);

const Listing = struct {
    nodes: NodeMap,
    missing: []const []const u8,
    complete: bool,
    excludes: indexer.IgnoreFiles,
};

const Candidate = struct {
    rel: []const u8,
    node: Node,
    sha256: []const u8,
    target: []const u8,
};

const Digest = struct {
    sha256: []const u8,
    target: []const u8,
};

fn listTree(repo: Repo, options: Options) sandbox.Error!Listing {
    const ctx = repo.ctx;
    var scanned = indexer.scan(ctx.alloc, ctx.repo_root, .{}, ctx.cancel) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Canceled => sandbox.refuse(ctx, "scan", 0, "Cancelled"),
        error.RootUnavailable => sandbox.refuse(ctx, "scan", 0, "the repository folder is unavailable"),
    };
    defer scanned.deinit();
    var listing: Listing = .{
        .nodes = .empty,
        .missing = &.{},
        .complete = !(scanned.tree.incomplete or scanned.tree.cap_reached),
        .excludes = try indexer.ignoreFiles(ctx.alloc, ctx.repo_root),
    };
    listing.complete = listing.complete and !listing.excludes.unavailable;
    for (scanned.tree.entries) |entry| {
        if (entry.kind != .file) continue;
        try addPath(repo, &listing.nodes, entry.path);
    }
    var missing: std.ArrayList([]const u8) = .empty;
    var walk: Walk = .{
        .started_ms = io_mod.milliTimestamp(),
        .budget_ms = options.include_budget_ms,
        .limit = options.include_entries,
    };
    for (options.include) |path| try addInclude(repo, &listing.nodes, &missing, &walk, path);
    listing.missing = try missing.toOwnedSlice(ctx.alloc);
    listing.complete = listing.complete and !walk.incomplete;
    return listing;
}

fn addPath(repo: Repo, nodes: *NodeMap, rel: []const u8) sandbox.Error!void {
    if (!safeRelative(rel)) return sandbox.refuse(repo.ctx, "scan", 0, "a listed path is not a safe relative path");
    const stat = statNoFollow(repo.root, rel) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return pathFailure(repo.ctx, "scan", err),
    };
    switch (stat.kind) {
        .file, .sym_link => {},
        else => return,
    }
    try addNode(repo, nodes, rel, stat);
}

fn addNode(repo: Repo, nodes: *NodeMap, rel: []const u8, stat: std.Io.File.Stat) sandbox.Error!void {
    const ctx = repo.ctx;
    try nodes.put(ctx.alloc, try ctx.alloc.dupe(u8, rel), .{
        .link = stat.kind == .sym_link,
        .size = stat.size,
        .mtime_ns = mtimeNs(stat),
        .mode = stat.permissions.toMode() & 0o7777,
    });
}

fn addInclude(repo: Repo, nodes: *NodeMap, missing: *std.ArrayList([]const u8), walk: *Walk, path: []const u8) sandbox.Error!void {
    const ctx = repo.ctx;
    if (!safeRelative(path)) return markMissing(ctx, missing, path);
    const stat = statNoFollow(repo.root, path) catch |err| switch (err) {
        error.FileNotFound, error.Unsafe => return markMissing(ctx, missing, path),
        else => return pathFailure(ctx, "include", err),
    };
    switch (stat.kind) {
        .file, .sym_link => try addNode(repo, nodes, path, stat),
        .directory => {
            var dir = openDirNoFollow(repo.root, path) catch |err| switch (err) {
                error.FileNotFound, error.Unsafe => return markMissing(ctx, missing, path),
                else => return pathFailure(ctx, "include", err),
            };
            defer dir.close(io_mod.getIo());
            try walkDir(repo, nodes, dir, path, walk);
        },
        else => return markMissing(ctx, missing, path),
    }
}

fn markMissing(ctx: *sandbox.Context, missing: *std.ArrayList([]const u8), path: []const u8) sandbox.Error!void {
    try missing.append(ctx.alloc, try ctx.alloc.dupe(u8, path));
}

fn walkDir(repo: Repo, nodes: *NodeMap, dir: std.Io.Dir, prefix: []const u8, walk: *Walk) sandbox.Error!void {
    const ctx = repo.ctx;
    const io = io_mod.getIo();
    var iterator = dir.iterate();
    while (true) {
        const entry = (iterator.next(io) catch |err| return sandbox.refuseError(ctx, "include", err)) orelse break;
        if (walk.exhausted()) return;
        walk.visited += 1;
        const rel = try ctx.alloc.print("{s}/{s}", .{ prefix, entry.name });
        switch (entry.kind) {
            .directory => {
                if (std.mem.eql(u8, entry.name, ".git")) continue;
                var child = dir.openDir(io, entry.name, .{ .iterate = true, .follow_symlinks = false }) catch |err| return sandbox.refuseError(ctx, "include", err);
                defer child.close(io);
                try walkDir(repo, nodes, child, rel, walk);
            },
            .file, .sym_link => {
                const stat = dir.statFile(io, entry.name, .{ .follow_symlinks = false }) catch |err| return sandbox.refuseError(ctx, "include", err);
                try addNode(repo, nodes, rel, stat);
            },
            else => {},
        }
    }
}

const Walk = struct {
    started_ms: i64,
    budget_ms: i64,
    limit: usize,
    visited: usize = 0,
    incomplete: bool = false,

    fn exhausted(self: *Walk) bool {
        if (self.visited < self.limit and io_mod.milliTimestamp() - self.started_ms <= self.budget_ms) return false;
        self.incomplete = true;
        return true;
    }
};

fn planChanges(repo: Repo, manifest: *const sandbox.Manifest, listing: *const Listing, candidates: *std.ArrayList(Candidate)) sandbox.Error!void {
    var entries = listing.nodes.iterator();
    while (entries.next()) |entry| {
        const rel = entry.key_ptr.*;
        const node = entry.value_ptr.*;
        const record = manifest.files.get(rel);
        if (record) |found| {
            if (found.size == node.size and found.mtime_ns == node.mtime_ns) continue;
        }
        const digest = try digestOf(repo, rel, node);
        if (record) |found| {
            if (std.mem.eql(u8, found.sha256, digest.sha256)) continue;
        }
        try candidates.append(repo.ctx.alloc, .{ .rel = rel, .node = node, .sha256 = digest.sha256, .target = digest.target });
    }
}

fn digestOf(repo: Repo, rel: []const u8, node: Node) sandbox.Error!Digest {
    const ctx = repo.ctx;
    if (node.link) {
        const target = readLinkNoFollow(ctx.alloc, repo.root, rel) catch |err| return pathFailure(ctx, "push", err);
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(target, &digest, .{});
        return .{ .sha256 = try hexOf(ctx.alloc, digest), .target = target };
    }
    return .{ .sha256 = try hashFile(repo, rel), .target = "" };
}

fn hashFile(repo: Repo, rel: []const u8) sandbox.Error![]const u8 {
    const ctx = repo.ctx;
    const io = io_mod.getIo();
    var file = openNoFollow(repo.root, rel) catch |err| return pathFailure(ctx, "push", err);
    defer file.close(io);
    var buffer: [io_buffer_bytes]u8 = undefined;
    var reader = file.reader(io, &buffer);
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    var chunk: [io_buffer_bytes]u8 = undefined;
    while (true) {
        const count = reader.interface.readSliceShort(&chunk) catch |err| return sandbox.refuseError(ctx, "push", err);
        hasher.update(chunk[0..count]);
        if (count < chunk.len) break;
    }
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    return hexOf(ctx.alloc, digest);
}

fn deletionsOf(alloc: Allocator, manifest: *const sandbox.Manifest, listing: *const Listing) Allocator.Error![]const []const u8 {
    if (!listing.complete) return &.{};
    var list: std.ArrayList([]const u8) = .empty;
    var entries = manifest.files.iterator();
    while (entries.next()) |entry| {
        if (!listing.nodes.contains(entry.key_ptr.*)) try list.append(alloc, entry.key_ptr.*);
    }
    return list.toOwnedSlice(alloc);
}

fn addsFiles(manifest: *const sandbox.Manifest, candidates: []const Candidate) bool {
    for (candidates) |candidate| {
        if (!manifest.files.contains(candidate.rel)) return true;
    }
    return false;
}

fn nextFiles(alloc: Allocator, manifest: *const sandbox.Manifest, candidates: []const Candidate, deletions: []const []const u8) Allocator.Error!sandbox.FileMap {
    var next: sandbox.FileMap = .empty;
    var entries = manifest.files.iterator();
    while (entries.next()) |entry| try next.put(alloc, entry.key_ptr.*, entry.value_ptr.*);
    for (deletions) |rel| _ = next.swapRemove(rel);
    for (candidates) |candidate| {
        try next.put(alloc, candidate.rel, .{
            .size = candidate.node.size,
            .mtime_ns = candidate.node.mtime_ns,
            .sha256 = candidate.sha256,
        });
    }
    return next;
}

const Metadata = struct {
    delete_name: []const u8,
    deletions: []const u8,
    pushed: ?[]const u8,
    generation: ?[]const u8,
    excludes: ?[]const u8,
    bring_back_roots: ?[]const u8 = null,
    pending_back: ?[]const u8 = null,
    sent: ?[]const u8 = null,
    sent_name: []const u8 = "",
    now_s: u64,
};

const PendingNames = struct {
    write: ?[]const u8,
    hex: ?[]const u8,
};

fn pendingFor(alloc: Allocator, manifest: *const sandbox.Manifest, forced: bool) Allocator.Error!PendingNames {
    const bytes = try nulTerminated(alloc, manifest.pending_back);
    const hex = try sha256Hex(alloc, bytes);
    const stored = manifest.pending_sha orelse try sha256Hex(alloc, "");
    if (!forced and std.mem.eql(u8, stored, hex)) return .{ .write = null, .hex = hex };
    return .{ .write = bytes, .hex = hex };
}

fn mayHavePending(ctx: *sandbox.Context) bool {
    const found = sandbox.readPending(ctx.alloc, ctx) catch return true;
    return found.len > 0;
}

fn sentNames(alloc: Allocator, candidates: []const Candidate) Allocator.Error![]const u8 {
    const rels = try alloc.alloc([]const u8, candidates.len);
    for (candidates, rels) |candidate, *rel| rel.* = candidate.rel;
    return nulTerminated(alloc, rels);
}

fn metadataFor(ctx: *sandbox.Context, run_id: []const u8, deletions: []const []const u8, next: *const sandbox.FileMap, list_changed: bool, generation: ?[]const u8, excludes: ?[]const u8, roots: ?[]const u8) Allocator.Error!Metadata {
    return .{
        .delete_name = try fmt_rt.allocPrint(ctx.alloc, ".git/fx-delete-{s}", .{run_id}),
        .deletions = if (deletions.len > 0) try nulTerminated(ctx.alloc, deletions) else "",
        .pushed = if (list_changed) try nulTerminatedKeys(ctx.alloc, next) else null,
        .generation = generation,
        .excludes = excludes,
        .bring_back_roots = roots,
        .now_s = nowSeconds(),
    };
}

const Roots = struct {
    write: ?[]const u8,
    hex: ?[]const u8,
};

fn rootsFor(alloc: Allocator, manifest: *const sandbox.Manifest, roots: []const []const u8) Allocator.Error!Roots {
    const bytes = try nulTerminated(alloc, roots);
    const hex = try sha256Hex(alloc, bytes);
    const stored = manifest.bring_back_roots orelse try sha256Hex(alloc, "");
    if (std.mem.eql(u8, stored, hex)) return .{ .write = null, .hex = hex };
    return .{ .write = bytes, .hex = hex };
}

pub fn bringBackBaseline(ctx: *sandbox.Context, roots: []const []const u8) sandbox.Error![]const sandbox.BringBackFile {
    if (roots.len == 0) return &.{};
    const io = io_mod.getIo();
    var root = io_mod.openDirAbsoluteNoFollow(ctx.repo_root, .{ .iterate = true }) catch |err| return sandbox.refuseError(ctx, "scan", err);
    defer root.close(io);
    const repo: Repo = .{ .ctx = ctx, .root = root };
    var nodes: NodeMap = .empty;
    var missing: std.ArrayList([]const u8) = .empty;
    var walk: Walk = .{ .started_ms = io_mod.milliTimestamp(), .budget_ms = include_budget_ms, .limit = max_include_entries };
    for (roots) |path| try addInclude(repo, &nodes, &missing, &walk, path);
    var files: std.ArrayList(sandbox.BringBackFile) = .empty;
    var entries = nodes.iterator();
    while (entries.next()) |entry| {
        try files.append(ctx.alloc, .{ .rel = entry.key_ptr.*, .size = entry.value_ptr.size, .mtime_ns = entry.value_ptr.mtime_ns });
    }
    return files.toOwnedSlice(ctx.alloc);
}

const Excludes = struct {
    write: ?[]const u8,
    hex: ?[]const u8,
};

fn excludesFor(alloc: Allocator, manifest: *const sandbox.Manifest, listing: *const Listing) Allocator.Error!Excludes {
    if (listing.excludes.unavailable) return .{ .write = null, .hex = manifest.excludes };
    const bytes = try combinedExcludes(alloc, listing.excludes);
    const hex = try sha256Hex(alloc, bytes);
    const stored = manifest.excludes orelse try sha256Hex(alloc, "");
    if (std.mem.eql(u8, stored, hex)) return .{ .write = null, .hex = hex };
    return .{ .write = bytes, .hex = hex };
}

fn combinedExcludes(alloc: Allocator, ignores: indexer.IgnoreFiles) Allocator.Error![]const u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    for ([_]?[]const u8{ ignores.excludes_file, ignores.info_exclude }) |part| {
        const text = part orelse continue;
        out.writer.writeAll(text) catch return error.OutOfMemory;
        if (text.len > 0 and text[text.len - 1] != '\n') out.writer.writeByte('\n') catch return error.OutOfMemory;
    }
    return out.written();
}

fn sha256Hex(alloc: Allocator, bytes: []const u8) Allocator.Error![]const u8 {
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    return hexOf(alloc, digest);
}

fn nulTerminated(alloc: Allocator, paths: []const []const u8) Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    for (paths) |path| {
        out.writer.writeAll(path) catch return error.OutOfMemory;
        out.writer.writeByte(0) catch return error.OutOfMemory;
    }
    return out.written();
}

fn nulTerminatedKeys(alloc: Allocator, files: *const sandbox.FileMap) Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    var entries = files.iterator();
    while (entries.next()) |entry| {
        out.writer.writeAll(entry.key_ptr.*) catch return error.OutOfMemory;
        out.writer.writeByte(0) catch return error.OutOfMemory;
    }
    return out.written();
}

fn sendChunk(repo: Repo, session: *sandbox.Session, batch: []const Candidate, metadata: ?Metadata) sandbox.Error!attempt.Outcome {
    const ctx = repo.ctx;
    const io = io_mod.getIo();
    var file = openChunk(ctx, repo.chunk) catch |err| return sandbox.refuseError(ctx, "push", err);
    defer file.close(io);
    defer removeChunk(ctx, repo.chunk);
    writeChunk(repo, file, batch, metadata) catch |err| return sandbox.refuseError(ctx, "push", err);
    const length = (file.stat(io) catch |err| return sandbox.refuseError(ctx, "push", err)).size;
    var buffer: [io_buffer_bytes]u8 = undefined;
    var reader = file.reader(io, &buffer);
    reader.seekTo(0) catch |err| return sandbox.refuseError(ctx, "push", err);
    const response = try sandbox.writeArchive(ctx, session, length, &reader.interface);
    if (response.status >= 200 and response.status < 300) return .ok;
    if (sandbox.cannotOpen(ctx.alloc, response)) return .cannot_open;
    switch (attempt.statusOutcome(response.status)) {
        .gone => |status| {
            sandbox.markGone(ctx);
            return .{ .gone = status };
        },
        else => return sandbox.refuseStatus(ctx, "push", response),
    }
}

fn openChunk(ctx: *sandbox.Context, name: []const u8) anyerror!std.Io.File {
    return ctx.state_dir.dir.createFile(io_mod.getIo(), name, .{
        .read = true,
        .exclusive = true,
        .permissions = std.Io.File.Permissions.fromMode(0o600),
    });
}

fn removeChunk(ctx: *sandbox.Context, name: []const u8) void {
    ctx.state_dir.dir.deleteFile(io_mod.getIo(), name) catch {};
}

fn writeChunk(repo: Repo, file: std.Io.File, batch: []const Candidate, metadata: ?Metadata) anyerror!void {
    const io = io_mod.getIo();
    var out_buffer: [io_buffer_bytes]u8 = undefined;
    var out = file.writer(io, &out_buffer);
    var window: [flate.max_window_len]u8 = undefined;
    var compressor = try flate.Compress.init(&out.interface, &window, .gzip, flate.Compress.Options.default);
    var tar: std.tar.Writer = .{ .underlying_writer = &compressor.writer };
    for (batch) |candidate| try writeCandidate(repo, &tar, candidate);
    if (metadata) |found| try writeMetadata(&tar, found);
    try tar.finishPedantically();
    try compressor.finish();
    try out.interface.flush();
}

fn writeCandidate(repo: Repo, tar: *std.tar.Writer, candidate: Candidate) anyerror!void {
    if (repo.ctx.cancel.load(.seq_cst)) return error.Canceled;
    const options: std.tar.Writer.Options = .{
        .mode = candidate.node.mode,
        .mtime = secondsOf(candidate.node.mtime_ns),
    };
    if (candidate.node.link) return tar.writeLink(candidate.rel, candidate.target, options);
    const io = io_mod.getIo();
    var file = try openNoFollow(repo.root, candidate.rel);
    defer file.close(io);
    var buffer: [io_buffer_bytes]u8 = undefined;
    var reader = file.reader(io, &buffer);
    try tar.writeFileStream(candidate.rel, candidate.node.size, &reader.interface, options);
}

fn writeMetadata(tar: *std.tar.Writer, metadata: Metadata) anyerror!void {
    const options: std.tar.Writer.Options = .{ .mode = 0o644, .mtime = metadata.now_s };
    if (metadata.deletions.len > 0) try tar.writeFileBytes(metadata.delete_name, metadata.deletions, options);
    if (metadata.pushed) |pushed| try tar.writeFileBytes(".git/fx-pushed", pushed, options);
    if (metadata.generation) |generation| try tar.writeFileBytes(".git/fx-generation", generation, options);
    if (metadata.excludes) |excludes| try tar.writeFileBytes(".git/info/exclude", excludes, options);
    if (metadata.bring_back_roots) |roots| try tar.writeFileBytes(".git/fx-bring-back", roots, options);
    if (metadata.pending_back) |names| try tar.writeFileBytes(".git/fx-pending-back", names, options);
    if (metadata.sent) |sent| try tar.writeFileBytes(metadata.sent_name, sent, options);
}

const Parent = struct {
    dir: std.Io.Dir,
    owned: bool,
    base: []const u8,
};

fn openParent(root: std.Io.Dir, rel: []const u8) anyerror!Parent {
    const io = io_mod.getIo();
    const slash = std.mem.findScalarLast(u8, rel, '/') orelse return .{ .dir = root, .owned = false, .base = rel };
    var dir = root;
    var owned = false;
    var parts = std.mem.splitScalar(u8, rel[0..slash], '/');
    while (parts.next()) |part| {
        const next = dir.openDir(io, part, .{ .iterate = true, .follow_symlinks = false }) catch |err| {
            if (owned) dir.close(io);
            return if (err == error.FileNotFound) error.FileNotFound else error.Unsafe;
        };
        if (owned) dir.close(io);
        dir = next;
        owned = true;
    }
    return .{ .dir = dir, .owned = owned, .base = rel[slash + 1 ..] };
}

fn statNoFollow(root: std.Io.Dir, rel: []const u8) anyerror!std.Io.File.Stat {
    const io = io_mod.getIo();
    const parent = try openParent(root, rel);
    defer if (parent.owned) parent.dir.close(io);
    return parent.dir.statFile(io, parent.base, .{ .follow_symlinks = false });
}

fn openNoFollow(root: std.Io.Dir, rel: []const u8) anyerror!std.Io.File {
    const io = io_mod.getIo();
    const parent = try openParent(root, rel);
    defer if (parent.owned) parent.dir.close(io);
    return io_mod.openExistingReadOnlyRegularFile(parent.dir, parent.base, .no_follow);
}

fn openDirNoFollow(root: std.Io.Dir, rel: []const u8) anyerror!std.Io.Dir {
    const io = io_mod.getIo();
    const parent = try openParent(root, rel);
    defer if (parent.owned) parent.dir.close(io);
    return parent.dir.openDir(io, parent.base, .{ .iterate = true, .follow_symlinks = false }) catch |err| {
        return if (err == error.FileNotFound) error.FileNotFound else error.Unsafe;
    };
}

fn readLinkNoFollow(alloc: Allocator, root: std.Io.Dir, rel: []const u8) anyerror![]u8 {
    const io = io_mod.getIo();
    const parent = try openParent(root, rel);
    defer if (parent.owned) parent.dir.close(io);
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try parent.dir.readLink(io, parent.base, &buffer);
    return alloc.dupe(u8, buffer[0..length]);
}

fn pathFailure(ctx: *sandbox.Context, step: []const u8, err: anyerror) sandbox.Error {
    if (err == error.Unsafe) return sandbox.refuse(ctx, step, 0, "a path crosses a symbolic link");
    return sandbox.refuseError(ctx, step, err);
}

fn safeRelative(path: []const u8) bool {
    if (path.len == 0 or path[0] == '/') return false;
    if (std.mem.findScalar(u8, path, 0) != null) return false;
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return false;
    }
    return true;
}

fn validRunId(run_id: []const u8) bool {
    if (run_id.len == 0 or run_id.len > max_run_id_bytes) return false;
    for (run_id) |byte| switch (byte) {
        'a'...'z', 'A'...'Z', '0'...'9', '-', '_' => {},
        else => return false,
    };
    return true;
}

fn hexOf(alloc: Allocator, digest: [32]u8) Allocator.Error![]const u8 {
    const hex = std.fmt.bytesToHex(digest, .lower);
    return alloc.dupe(u8, &hex);
}

pub fn mtimeNs(stat: std.Io.File.Stat) i64 {
    return std.math.cast(i64, stat.mtime.nanoseconds) orelse 0;
}

fn secondsOf(ns: i64) u64 {
    return @intCast(@divFloor(@max(ns, 0), std.time.ns_per_s));
}

fn nowSeconds() u64 {
    return @intCast(@max(@divFloor(io_mod.milliTimestamp(), 1000), 0));
}

const testing = std.testing;
