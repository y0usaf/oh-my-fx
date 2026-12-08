const std = @import("std");

const io_mod = @import("../shared/io.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const git_config = @import("git_config.zig");
const git_index = @import("git_index.zig");
const ignore = @import("ignore.zig");
const layout_mod = @import("layout.zig");
const sources = @import("sources.zig");
const tree_mod = @import("tree.zig");

const Allocator = std.mem.Allocator;

pub const default_skipped_names = [_][]const u8{ ".git", ".zig-cache", "zig-out", "node_modules", ".next", "dist", "build", "coverage" };

pub const Kind = tree_mod.Kind;
pub const Entry = tree_mod.Entry;

pub const Options = struct {
    candidate_cap: usize = 100_000,
    max_path_bytes: usize = 2048,
    skipped_names: []const []const u8 = &default_skipped_names,
    max_workers: usize = 8,
    stop_at_ns: ?i64 = null,
};

pub const Result = struct {
    arena: std.heap.ArenaAllocator,
    tree: tree_mod.Tree,

    pub fn deinit(self: *Result) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

pub const Error = error{ OutOfMemory, Canceled, RootUnavailable };

const collect_factor: usize = 4;
const parallel_threshold: usize = 16;

const Rules = struct {
    repository: bool,
    fold_case: bool,
    prefix: []const u8,
    tracked_files: std.StringHashMapUnmanaged(void) = .empty,
    tracked_dirs: std.StringHashMapUnmanaged(void) = .empty,
    gitlinks: std.StringHashMapUnmanaged(void) = .empty,
    index_bytes: []const u8 = &.{},
    skipped_names: []const []const u8,
    max_path_bytes: usize,
    sources: std.ArrayList(SourceRequest) = .empty,

    fn skipped(self: *const Rules, name: []const u8) bool {
        for (self.skipped_names) |skip| if (std.mem.eql(u8, skip, name)) return true;
        return false;
    }
};

const SourceRequest = struct {
    path: []const u8,
    identity_only: bool,
    follow_symlinks: bool = false,
};

const Job = struct {
    rel: []const u8,
    rule_path: []const u8,
    lists: []const *const ignore.PatternList,
    excluded: bool,
    tracked: bool,
};

const ChildState = enum { boundary, entered };

const Child = struct { rel: []const u8, state: ChildState };

const Listing = struct {
    rel: []const u8,
    tracked: bool,
    excluded: bool,
    boundary: bool = false,
    has_entries: bool = false,
    unlisted: bool = false,
    stamp: ?tree_mod.FolderStamp = null,
    ignore_file: ?[]const u8 = null,
    files: []const []const u8 = &.{},
    children: []const Child = &.{},
    skipped: []const []const u8 = &.{},
};

const Worker = struct {
    arena: std.heap.ArenaAllocator,
    listings: std.ArrayList(Listing) = .empty,
    thread: ?std.Thread = null,
};

const Shared = struct {
    alloc: Allocator,
    root_dir: std.Io.Dir,
    root_abs: []const u8,
    rules: *const Rules,
    stop: ?*const std.atomic.Value(bool),
    stop_at_ns: ?i64 = null,
    collect_limit: usize,
    scan_started_ns: i64,

    lock: std.Io.Mutex = .init,
    wake: std.Io.Condition = .init,
    queue: std.ArrayList(Job) = .empty,
    outstanding: usize = 0,
    failure: ?Error = null,

    collected: std.atomic.Value(usize) = .init(0),
    incomplete: std.atomic.Value(bool) = .init(false),
    limit_reached: std.atomic.Value(bool) = .init(false),
    overlong: std.atomic.Value(usize) = .init(0),
    expired: std.atomic.Value(bool) = .init(false),
    checks: std.atomic.Value(u32) = .init(0),

    fn canceled(self: *Shared) bool {
        if (self.stop) |flag| if (flag.load(.acquire)) return true;
        const at = self.stop_at_ns orelse return false;
        if (self.expired.load(.acquire)) return true;
        if (self.checks.fetchAdd(1, .monotonic) % 64 != 0) return false;
        if (tree_mod.nowNs() < at) return false;
        self.expired.store(true, .release);
        return true;
    }

    fn canceledNow(self: *Shared) bool {
        if (self.stop) |flag| if (flag.load(.acquire)) return true;
        const at = self.stop_at_ns orelse return false;
        if (self.expired.load(.acquire)) return true;
        if (tree_mod.nowNs() < at) return false;
        self.expired.store(true, .release);
        return true;
    }

    fn fail(self: *Shared, err: Error) void {
        const io = io_mod.getIo();
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);
        if (self.failure == null) self.failure = err;
        self.wake.broadcast(io);
    }

    fn take(self: *Shared) ?Job {
        const io = io_mod.getIo();
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);
        while (true) {
            if (self.failure != null) return null;
            if (self.queue.pop()) |job| return job;
            if (self.outstanding == 0) return null;
            self.wake.waitUncancelable(io, &self.lock);
        }
    }

    fn finish(self: *Shared, children: []const Job) Allocator.Error!void {
        const io = io_mod.getIo();
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);
        try self.queue.appendSlice(self.alloc, children);
        self.outstanding = self.outstanding + children.len - 1;
        self.wake.broadcast(io);
    }

    fn queued(self: *Shared) usize {
        const io = io_mod.getIo();
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);
        return self.queue.items.len;
    }
};

pub fn scan(alloc: Allocator, root: []const u8, options: Options, stop: ?*const std.atomic.Value(bool)) Error!Result {
    const scan_started_ns = tree_mod.nowNs();
    var result_arena = std.heap.ArenaAllocator.init(alloc);
    errdefer result_arena.deinit();
    const arena = result_arena.allocator();
    var scratch_arena = std.heap.ArenaAllocator.init(alloc);
    defer scratch_arena.deinit();
    const scratch = scratch_arena.allocator();
    if (!std.Io.Dir.path.isAbsolute(root)) return error.RootUnavailable;
    const io = io_mod.getIo();
    var root_dir = std.Io.Dir.openDirAbsolute(io, root, .{ .iterate = true }) catch return error.RootUnavailable;
    defer root_dir.close(io);
    const root_stat = root_dir.stat(io) catch return error.RootUnavailable;

    var rules: Rules = .{
        .repository = false,
        .fold_case = false,
        .prefix = "",
        .skipped_names = options.skipped_names,
        .max_path_bytes = options.max_path_bytes,
    };
    defer alloc.free(rules.index_bytes);
    var incomplete = false;
    var root_lists: []const *const ignore.PatternList = &.{};
    if (try repositoryRules(scratch, alloc, root, &rules, &incomplete)) |lists| root_lists = lists;

    var shared: Shared = .{
        .alloc = alloc,
        .root_dir = root_dir,
        .root_abs = root,
        .rules = &rules,
        .stop = stop,
        .stop_at_ns = options.stop_at_ns,
        .collect_limit = std.math.mul(usize, options.candidate_cap, collect_factor) catch std.math.maxInt(usize),
        .scan_started_ns = scan_started_ns,
    };
    defer shared.queue.deinit(alloc);
    try shared.queue.append(alloc, .{
        .rel = "",
        .rule_path = rules.prefix,
        .lists = root_lists,
        .excluded = false,
        .tracked = true,
    });
    shared.outstanding = 1;

    const worker_count = @max(1, @min(options.max_workers, std.Thread.getCpuCount() catch 1));
    const workers = try alloc.alloc(Worker, worker_count);
    defer alloc.free(workers);
    for (workers) |*worker| worker.* = .{ .arena = std.heap.ArenaAllocator.init(alloc) };
    defer for (workers) |*worker| {
        worker.listings.deinit(alloc);
        worker.arena.deinit();
    };

    runMain(&shared, workers);
    if (shared.failure) |err| return err;
    if (shared.canceledNow()) return error.Canceled;

    var listing_count: usize = 0;
    for (workers) |*worker| listing_count += worker.listings.items.len;
    const listings = try scratch.alloc(*const Listing, listing_count);
    var cursor: usize = 0;
    for (workers) |*worker| {
        for (worker.listings.items) |*listing| {
            listings[cursor] = listing;
            cursor += 1;
        }
    }

    var entries: std.ArrayList(Entry) = .empty;
    try assemble(arena, scratch, &shared, listings, rules.repository, &entries);
    if (shared.canceledNow()) return error.Canceled;
    std.mem.sortUnstable(Entry, entries.items, {}, entryLessThan);
    if (shared.canceledNow()) return error.Canceled;
    var cap_reached = false;
    if (capCut(entries.items, options.candidate_cap)) |len| {
        entries.shrinkRetainingCapacity(len);
        cap_reached = true;
    }
    if (shared.limit_reached.load(.acquire)) cap_reached = true;
    incomplete = incomplete or shared.limit_reached.load(.acquire) or shared.incomplete.load(.acquire);

    var folders: std.ArrayList(tree_mod.FolderStamp) = .empty;
    try folders.ensureTotalCapacityPrecise(arena, listings.len);
    for (listings) |listing| {
        const stamp = listing.stamp orelse continue;
        folders.appendAssumeCapacity(.{ .rel = try arena.dupe(u8, stamp.rel), .inode = stamp.inode, .mtime_ns = stamp.mtime_ns, .ctime_ns = stamp.ctime_ns, .reusable = stamp.reusable, .boundary = listing.boundary, .excluded = listing.excluded });
        if (listing.ignore_file) |path| try rules.sources.append(scratch, .{ .path = path, .identity_only = false });
    }
    const stamps = try arena.alloc(tree_mod.SourceStamp, rules.sources.items.len);
    for (rules.sources.items, stamps) |request, *stamp| stamp.* = tree_mod.sourceStamp(try arena.dupe(u8, request.path), request.identity_only, request.follow_symlinks, scan_started_ns);
    const skipped_names = try arena.alloc([]const u8, options.skipped_names.len);
    for (options.skipped_names, skipped_names) |name, *copy| copy.* = try arena.dupe(u8, name);
    var skipped_count: usize = 0;
    for (listings) |listing| skipped_count += listing.skipped.len;
    const skipped = try arena.alloc([]const u8, skipped_count);
    var skipped_at: usize = 0;
    for (listings) |listing| {
        for (listing.skipped) |path| {
            skipped[skipped_at] = try arena.dupe(u8, path);
            skipped_at += 1;
        }
    }
    std.mem.sortUnstable([]const u8, skipped, {}, pathLessThan);

    const root_copy = try arena.dupe(u8, root);
    return .{
        .arena = result_arena,
        .tree = .{
            .root = root_copy,
            .root_inode = @intCast(root_stat.inode),
            .scan_started_ns = scan_started_ns,
            .repository = rules.repository,
            .incomplete = incomplete,
            .cap_reached = cap_reached,
            .skipped_overlong = shared.overlong.load(.acquire),
            .skipped_names = skipped_names,
            .skipped = skipped,
            .entries = entries.items,
            .folders = folders.items,
            .sources = stamps,
        },
    };
}

fn repositoryRules(arena: Allocator, index_alloc: Allocator, root: []const u8, rules: *Rules, incomplete: *bool) Allocator.Error!?[]const *const ignore.PatternList {
    const maybe_found = layout_mod.discover(arena, root) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidGitFile => blk: {
            debug_trace.logf("indexer", "scan uses plain rules reason=invalid_git_file root={s}", .{root});
            break :blk null;
        },
    };
    const top = if (maybe_found) |found| found.worktree_root else "/";
    var ancestor = root;
    while (true) {
        try rules.sources.append(arena, .{ .path = try std.Io.Dir.path.join(arena, &.{ ancestor, ".git" }), .identity_only = true });
        if (std.mem.eql(u8, ancestor, top)) break;
        ancestor = std.Io.Dir.path.dirname(ancestor) orelse break;
    }
    const found = maybe_found orelse return null;
    const context = try git_config.Context.fromEnvironment(arena, found);
    const loaded = try git_config.loadAll(arena, &context);
    const settings = try git_config.ignoreSettings(arena, loaded, &context);
    if (loaded.unavailable.len > 0 or settings.invalid.len > 0) incomplete.* = true;
    const wide = try sources.loadRepositoryWide(arena, found, settings);
    if (wide.unavailable.len > 0) incomplete.* = true;
    for (loaded.paths) |read| try rules.sources.append(arena, .{ .path = read.path, .identity_only = false, .follow_symlinks = read.follow_symlinks });
    if (settings.excludes_file) |path| try rules.sources.append(arena, .{ .path = path, .identity_only = false, .follow_symlinks = settings.excludes_file_follows_symlinks });
    try rules.sources.append(arena, .{ .path = try sources.infoExcludePath(arena, found.common_dir), .identity_only = false });
    for ([_][]const u8{ "index", "HEAD", "commondir" }) |name| try rules.sources.append(arena, .{ .path = try std.Io.Dir.path.join(arena, &.{ found.git_dir, name }), .identity_only = false });

    var lists: std.ArrayList(*const ignore.PatternList) = .empty;
    try lists.appendSlice(arena, wide.lists);
    if (found.prefix.len > 0) {
        var ancestors: std.ArrayList([]const u8) = .empty;
        try ancestors.append(arena, "");
        var start: usize = 0;
        while (std.mem.findScalarPos(u8, found.prefix, start, '/')) |slash| : (start = slash + 1) {
            try ancestors.append(arena, found.prefix[0..slash]);
        }
        for (ancestors.items) |rule_dir| {
            const absolute = if (rule_dir.len == 0) found.worktree_root else try std.Io.Dir.path.join(arena, &.{ found.worktree_root, rule_dir });
            var dir = std.Io.Dir.openDirAbsolute(io_mod.getIo(), absolute, .{}) catch {
                incomplete.* = true;
                continue;
            };
            defer dir.close(io_mod.getIo());
            try rules.sources.append(arena, .{ .path = try std.Io.Dir.path.join(arena, &.{ absolute, ".gitignore" }), .identity_only = false });
            switch (try sources.loadDirectory(arena, dir, rule_dir)) {
                .list => |list| try lists.append(arena, list),
                .absent => {},
                .unavailable => incomplete.* = true,
            }
        }
        if (ignore.isPathExcluded(lists.items, found.prefix, true, settings.ignore_case)) {
            debug_trace.logf("indexer", "scan uses plain rules reason=ignored_root root={s}", .{root});
            return null;
        }
    }

    rules.repository = true;
    rules.fold_case = settings.ignore_case;
    rules.prefix = found.prefix;
    const index_path = try std.Io.Dir.path.join(arena, &.{ found.git_dir, "index" });
    const hash: git_index.HashFormat = if (settings.object_format == .sha256) .sha256 else .sha1;
    switch (try git_index.read(arena, index_alloc, index_path, hash)) {
        .missing => {},
        .unavailable => |reason| {
            debug_trace.logf("indexer", "scan index unavailable reason={s} root={s}", .{ reason, root });
            incomplete.* = true;
        },
        .index => |index| {
            rules.index_bytes = index.data;
            for (index.entries) |entry| {
                if (entry.gitlink) {
                    try rules.gitlinks.put(arena, entry.path, {});
                } else {
                    try rules.tracked_files.put(arena, entry.path, {});
                }
                var slash = std.mem.findScalarLast(u8, entry.path, '/');
                while (slash) |end| {
                    const parent = entry.path[0..end];
                    const slot = try rules.tracked_dirs.getOrPut(arena, parent);
                    if (slot.found_existing) break;
                    slash = std.mem.findScalarLast(u8, parent, '/');
                }
            }
        },
    }
    return lists.items;
}

fn runMain(shared: *Shared, workers: []Worker) void {
    var started = false;
    while (shared.take()) |job| {
        process(shared, &workers[0], job);
        if (!started and workers.len > 1 and shared.queued() >= parallel_threshold) {
            started = true;
            for (workers[1..]) |*worker| {
                worker.thread = std.Thread.spawn(.{}, runHelper, .{ shared, worker }) catch |err| blk: {
                    debug_trace.logf("indexer", "scan worker not started err={s}", .{@errorName(err)});
                    break :blk null;
                };
            }
        }
    }
    for (workers[1..]) |*worker| if (worker.thread) |thread| thread.join();
}

fn runHelper(shared: *Shared, worker: *Worker) void {
    while (shared.take()) |job| process(shared, worker, job);
}

fn process(shared: *Shared, worker: *Worker, job: Job) void {
    var children: std.ArrayList(Job) = .empty;
    listDirectory(shared, worker, job, &children) catch |err| switch (err) {
        error.OutOfMemory => return shared.fail(error.OutOfMemory),
        error.Canceled => return shared.fail(error.Canceled),
    };
    shared.finish(children.items) catch shared.fail(error.OutOfMemory);
}

fn listDirectory(shared: *Shared, worker: *Worker, job: Job, children: *std.ArrayList(Job)) (Allocator.Error || error{Canceled})!void {
    const arena = worker.arena.allocator();
    const io = io_mod.getIo();
    const rules = shared.rules;
    var listing: Listing = .{ .rel = job.rel, .tracked = job.tracked, .excluded = job.excluded };
    defer worker.listings.append(shared.alloc, listing) catch shared.fail(error.OutOfMemory);
    if (shared.canceled()) return error.Canceled;
    if (shared.limit_reached.load(.acquire)) return;

    var dir = shared.root_dir.openDir(io, if (job.rel.len == 0) "." else job.rel, .{ .iterate = true, .follow_symlinks = false }) catch |err| {
        debug_trace.logf("indexer", "scan folder unreadable err={s} bytes={d}", .{ @errorName(err), job.rel.len });
        shared.incomplete.store(true, .release);
        return;
    };
    defer dir.close(io);
    if (dir.stat(io)) |stat| {
        listing.stamp = tree_mod.folderStamp(job.rel, stat, shared.scan_started_ns);
    } else |_| shared.incomplete.store(true, .release);

    var lists = job.lists;
    if (!job.excluded) {
        const loaded = try sources.loadDirectory(arena, dir, job.rule_path);
        if (loaded != .absent) listing.ignore_file = try std.Io.Dir.path.join(arena, &.{ shared.root_abs, job.rel, ".gitignore" });
        switch (loaded) {
            .list => |list| {
                const extended = try arena.alloc(*const ignore.PatternList, lists.len + 1);
                @memcpy(extended[0..lists.len], lists);
                extended[lists.len] = list;
                lists = extended;
            },
            .absent => {},
            .unavailable => |reason| {
                debug_trace.logf("indexer", "scan ignore file unavailable reason={s} bytes={d}", .{ reason, job.rel.len });
                shared.incomplete.store(true, .release);
            },
        }
    }

    const shares_rule_path = !rules.repository or std.mem.eql(u8, job.rule_path, job.rel);
    var files: std.ArrayList([]const u8) = .empty;
    var child_entries: std.ArrayList(Child) = .empty;
    var skipped: std.ArrayList([]const u8) = .empty;
    var saw_dot_git = false;
    var iterator = dir.iterate();
    while (true) {
        if (shared.canceled()) return error.Canceled;
        const entry = iterator.next(io) catch |err| {
            debug_trace.logf("indexer", "scan folder read stopped err={s} bytes={d}", .{ @errorName(err), job.rel.len });
            shared.incomplete.store(true, .release);
            break;
        } orelse break;
        if (std.mem.eql(u8, entry.name, ".git")) {
            saw_dot_git = true;
            continue;
        }
        listing.has_entries = true;
        if (!rules.repository and rules.skipped(entry.name)) {
            const skipped_rel = try joinPath(arena, job.rel, entry.name);
            if (skipped_rel.len > rules.max_path_bytes) {
                _ = shared.overlong.fetchAdd(1, .acq_rel);
            } else {
                try skipped.append(arena, skipped_rel);
            }
            continue;
        }

        const rel = try joinPath(arena, job.rel, entry.name);
        const rule_path = if (shares_rule_path) rel else try joinPath(arena, job.rule_path, entry.name);
        const overlong = rel.len > rules.max_path_bytes;
        var kind = entry.kind;
        if (kind == .unknown) {
            kind = (dir.statFile(io, entry.name, .{ .follow_symlinks = false }) catch continue).kind;
        }
        switch (kind) {
            .file, .sym_link => {
                const tracked = rules.repository and rules.tracked_files.contains(rule_path);
                if (!tracked and (job.excluded or excludedPath(lists, rule_path, false, rules.fold_case))) continue;
                if (overlong) {
                    _ = shared.overlong.fetchAdd(1, .acq_rel);
                    listing.unlisted = true;
                    continue;
                }
                try files.append(arena, rel);
            },
            .directory => {
                const gitlink = rules.repository and rules.gitlinks.contains(rule_path);
                const tracked = rules.repository and rules.tracked_dirs.contains(rule_path);
                const excluded = !gitlink and (job.excluded or excludedPath(lists, rule_path, true, rules.fold_case));
                if (excluded and !tracked) continue;
                if (overlong) {
                    _ = shared.overlong.fetchAdd(1, .acq_rel);
                    listing.unlisted = true;
                    continue;
                }
                if (gitlink) {
                    try child_entries.append(arena, .{ .rel = rel, .state = .boundary });
                    continue;
                }
                try children.append(arena, .{ .rel = rel, .rule_path = rule_path, .lists = lists, .excluded = excluded, .tracked = tracked });
                try child_entries.append(arena, .{ .rel = rel, .state = .entered });
            },
            else => {},
        }
    }

    if (rules.repository and saw_dot_git and !job.tracked and job.rel.len > 0) {
        const absolute = try std.Io.Dir.path.join(arena, &.{ shared.root_abs, job.rel });
        if (try layout_mod.hasOwnRepository(arena, absolute)) {
            listing.boundary = true;
            children.clearRetainingCapacity();
            return;
        }
    }
    listing.files = files.items;
    listing.children = child_entries.items;
    listing.skipped = skipped.items;
    const total = shared.collected.fetchAdd(files.items.len + child_entries.items.len, .acq_rel) + files.items.len + child_entries.items.len;
    if (total > shared.collect_limit) {
        if (!shared.limit_reached.swap(true, .acq_rel)) {
            debug_trace.logf("indexer", "scan collection limit reached limit={d} dropped_folders={d}", .{ shared.collect_limit, children.items.len });
        }
        children.clearRetainingCapacity();
    }
}

fn excludedPath(lists: []const *const ignore.PatternList, path: []const u8, is_dir: bool, fold_case: bool) bool {
    return ignore.decide(lists, path, is_dir, fold_case) == .excluded;
}

fn joinPath(arena: Allocator, parent: []const u8, name: []const u8) Allocator.Error![]const u8 {
    if (parent.len == 0) return arena.dupe(u8, name);
    return std.mem.concat(arena, u8, &.{ parent, "/", name });
}

fn assemble(arena: Allocator, scratch: Allocator, shared: *Shared, listings: []const *const Listing, repository: bool, out: *std.ArrayList(Entry)) (Allocator.Error || error{Canceled})!void {
    var by_path: std.StringHashMapUnmanaged(usize) = .empty;
    try by_path.ensureTotalCapacity(scratch, @intCast(listings.len));
    for (listings, 0..) |listing, index| by_path.putAssumeCapacity(listing.rel, index);

    const order = try scratch.alloc(usize, listings.len);
    for (order, 0..) |*slot, index| slot.* = index;
    std.mem.sortUnstable(usize, order, listings, struct {
        fn deeper(items: []const *const Listing, a: usize, b: usize) bool {
            return std.mem.count(u8, items[a].rel, "/") > std.mem.count(u8, items[b].rel, "/");
        }
    }.deeper);
    const visible = try scratch.alloc(bool, listings.len);
    for (order) |index| {
        const listing = listings[index];
        visible[index] = if (!repository or listing.tracked or listing.boundary or !listing.has_entries) true else blk: {
            if (listing.excluded) break :blk false;
            if (listing.files.len > 0 or listing.unlisted) break :blk true;
            for (listing.children) |child| {
                if (child.state == .boundary) break :blk true;
                const child_index = by_path.get(child.rel) orelse break :blk true;
                if (visible[child_index]) break :blk true;
            }
            break :blk false;
        };
    }

    var count: usize = 0;
    for (listings, 0..) |listing, index| {
        if (!visible[index]) continue;
        count += listing.files.len;
        for (listing.children) |child| count += @intFromBool(childShown(child, &by_path, visible));
    }
    try out.ensureTotalCapacityPrecise(arena, out.items.len + count);
    for (listings, 0..) |listing, index| {
        if (shared.canceledNow()) return error.Canceled;
        if (!visible[index]) continue;
        for (listing.files) |path| out.appendAssumeCapacity(.{ .path = try arena.dupe(u8, path), .kind = .file });
        for (listing.children) |child| {
            if (childShown(child, &by_path, visible)) out.appendAssumeCapacity(.{ .path = try arena.dupe(u8, child.rel), .kind = .directory });
        }
    }
}

fn childShown(child: Child, by_path: *const std.StringHashMapUnmanaged(usize), visible: []const bool) bool {
    return switch (child.state) {
        .boundary => true,
        .entered => if (by_path.get(child.rel)) |child_index| visible[child_index] else true,
    };
}

fn pathLessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

fn entryLessThan(_: void, a: Entry, b: Entry) bool {
    return switch (std.mem.order(u8, a.path, b.path)) {
        .lt => true,
        .gt => false,
        .eq => @backingInt(a.kind) < @backingInt(b.kind),
    };
}

fn capCut(entries: []const Entry, cap: usize) ?usize {
    var files: usize = 0;
    for (entries, 0..) |entry, index| {
        if (entry.kind != .file) continue;
        if (files == cap) return index;
        files += 1;
    }
    return null;
}

const TestTree = struct {
    tmp: std.testing.TmpDir,
    root: []const u8,

    fn init(arena: Allocator) !TestTree {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        return .{ .tmp = tmp, .root = try io_mod.dirRealpathAlloc(arena, tmp.dir, ".") };
    }

    fn file(self: *TestTree, path: []const u8, data: []const u8) !void {
        if (std.Io.Dir.path.dirname(path)) |parent| try self.tmp.dir.createDirPath(std.testing.io, parent);
        try self.tmp.dir.writeFile(std.testing.io, .{ .sub_path = path, .data = data });
    }

    fn dir(self: *TestTree, path: []const u8) !void {
        try self.tmp.dir.createDirPath(std.testing.io, path);
    }

    fn repo(self: *TestTree, arena: Allocator, name: []const u8, tracked: []const git_index.TestEntry) !void {
        try self.file(try arena.print("{s}/.git/HEAD", .{name}), "ref: refs/heads/main\n");
        try self.dir(try arena.print("{s}/.git/objects", .{name}));
        try self.dir(try arena.print("{s}/.git/refs", .{name}));
        try self.file(try arena.print("{s}/.git/index", .{name}), try git_index.buildForTest(arena, 2, .sha1, tracked, ""));
    }
};
