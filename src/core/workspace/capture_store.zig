const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const collections = @import("../shared/collections.zig");
const text_utils = @import("../shared/text_utils.zig");
const builtin = @import("builtin");
const io_mod = @import("../shared/io.zig");
const testing_fifo = @import("../shared/testing_fifo.zig");
const safe_git = @import("../shell_command/safe_git.zig");
const indexer = @import("../indexer/indexer.zig");
const policy = @import("workspace_capture.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const sort_utils = @import("../shared/sort_utils.zig");
const session_adapter = @import("../session/session_adapter.zig");

const Allocator = std.mem.Allocator;

pub const Repository = struct {
    work_tree: []const u8,
    git_dir: []const u8,
    common_dir: []const u8,
};

pub const Phase = enum { start, end };

pub const Request = struct {
    profile_root: []const u8,
    path: []const u8,
    session_id: []const u8,
    phase: Phase,
    unix_seconds: i64,
    deadline: std.Io.Clock.Timestamp,
    limits: policy.Limits = .{},
    scan_allocator: Allocator,
    cancel: ?*const std.atomic.Value(bool) = null,
    home: ?[]const u8 = null,
};

pub const Status = enum { complete, partial, failed, unavailable };

pub const Head = union(enum) { unknown, unborn, commit: []const u8 };

pub const Listing = enum { indexer, git };

pub const IndexStart = enum { copied, rebuilt, persisted };

pub const Outcome = struct {
    status: Status,
    reason: ?policy.Reason = null,
    repository: ?Repository = null,
    ref: ?[]const u8 = null,
    head: Head = .unknown,
    object_format: ?safe_git.ObjectFormat = null,
    listing: ?Listing = null,
    index: ?IndexStart = null,
    tree: ?[]const u8 = null,
    commit: ?[]const u8 = null,
    comparable: bool = false,
    excluded: []const policy.Exclusion = &.{},
    trigger_tool: ?[]const u8 = null,
};

const first_capture_budget_ms: i64 = 10_000;

fn effectiveFirstCaptureBudgetMs() i64 {
    return if (builtin.is_test) test_hooks.first_capture_budget_ms_override orelse first_capture_budget_ms else first_capture_budget_ms;
}

fn setupDeadline(started: std.Io.Clock.Timestamp, deadline: std.Io.Clock.Timestamp, first: bool) std.Io.Clock.Timestamp {
    if (!first) return deadline;
    const budget_end = started.addDuration(.{ .raw = .fromMilliseconds(effectiveFirstCaptureBudgetMs()), .clock = deadline.clock });
    return if (budget_end.compare(.gt, deadline)) budget_end else deadline;
}

const stale_lock_ms: i64 = 2 * std.time.ms_per_min;

pub fn capture(arena: Allocator, request: Request) Allocator.Error!Outcome {
    if (!session_adapter.validSessionId(request.session_id)) return .{ .status = .failed, .reason = .invalid_request };
    for ([_][]const u8{ request.profile_root, request.path }) |path| {
        if (!std.Io.Dir.path.isAbsolute(path)) return .{ .status = .failed, .reason = .invalid_request };
    }
    var run: Run = .{ .arena = arena, .io = io_mod.getIo(), .request = request, .deadline = request.deadline };
    if (try run.resolve()) |done| return done;
    if (try run.checkPrivateRoot()) |done| return done;
    if (try run.findProfile()) |done| return done;
    if (try run.lockWorktree()) |done| return done;
    defer if (run.lock) |*lock| lock.close(run.io);
    if (try run.clearStaleLocks()) |done| return done;
    if (try run.setUp()) |done| return done;
    if (try run.select()) |done| return done;
    if (try run.apply()) |done| return done;
    return run.commit();
}

const Run = struct {
    arena: Allocator,
    io: std.Io,
    request: Request,
    deadline: std.Io.Clock.Timestamp,
    outcome: Outcome = .{ .status = .complete },
    ready: safe_git.Ready = undefined,
    store_ready: safe_git.StoreReady = undefined,
    facts: safe_git.RepositoryFacts = undefined,
    canonical: Repository = undefined,
    worktree: []const u8 = undefined,
    ref: []const u8 = undefined,
    store_dir: []const u8 = undefined,
    store: safe_git.Store = undefined,
    progress_file: []const u8 = undefined,
    lock: ?Lock = null,
    tracked: []const Staged = &.{},
    captured: []const Staged = &.{},
    tracked_paths: std.StringHashMapUnmanaged(Staged) = .empty,
    selection: policy.Selection = undefined,
    profile: ?[]const u8 = null,
    profile_exclusion: ?policy.Exclusion = null,
    copy_base: []const []const u8 = &.{},

    fn limits(self: *const Run) safe_git.Limits {
        return .{ .deadline = self.deadline, .cancel = self.request.cancel };
    }

    fn fail(self: *const Run, status: Status, reason: policy.Reason) Outcome {
        return withFailure(self.outcome, status, reason);
    }

    fn stoppedOr(self: *const Run, outcome: Outcome) Outcome {
        if (self.request.cancel) |flag| if (flag.load(.acquire)) return withFailure(outcome, .unavailable, .cancelled);
        return deadlineOr(self.io, self.deadline, outcome);
    }

    fn gitFail(self: *const Run, failure: safe_git.Failure) Outcome {
        return withGitFailure(self.outcome, failure);
    }

    fn ioFail(self: *const Run, step: []const u8, path: []const u8, err: anyerror) Outcome {
        if (err == error.Canceled) {
            self.io.recancel();
            return self.fail(.unavailable, .cancelled);
        }
        logIoError(step, path, err);
        return self.fail(.failed, .io_error);
    }

    fn resolve(self: *Run) Allocator.Error!?Outcome {
        const arena = self.arena;
        self.ready = switch (try safe_git.prepareWithin(arena, self.request.path, self.limits())) {
            .ready => |value| value,
            .refused => return self.stoppedOr(.{ .status = .unavailable, .reason = .git_refused }),
        };
        if (self.ready.git_dir == null) return .{ .status = .unavailable, .reason = .not_git };
        self.store_ready = switch (try safe_git.prepareStore(arena, self.limits())) {
            .ready => |value| value,
            .refused => return self.stoppedOr(.{ .status = .unavailable, .reason = .git_refused }),
        };
        self.facts = switch (try safe_git.repositoryFacts(arena, self.ready, self.request.path, self.limits())) {
            .ok => |facts| facts,
            .failed => |failure| {
                debug_trace.logf("workspace", "event=workspace_capture_facts_failed kind={s}", .{@tagName(failure)});
                return self.stoppedOr(.{ .status = .failed, .reason = .io_error });
            },
        };
        self.outcome = .{
            .status = .complete,
            .head = if (self.facts.head) |oid| .{ .commit = oid } else .unborn,
            .object_format = self.facts.object_format,
        };
        self.canonical = .{
            .work_tree = try resolvedPath(arena, self.facts.work_tree) orelse return self.ioFail("resolve", self.facts.work_tree, error.Unresolvable),
            .git_dir = try resolvedPath(arena, self.facts.git_dir) orelse return self.ioFail("resolve", self.facts.git_dir, error.Unresolvable),
            .common_dir = try resolvedPath(arena, self.facts.common_dir) orelse return self.ioFail("resolve", self.facts.common_dir, error.Unresolvable),
        };
        if (!try ownsGitDir(arena, self.io, self.canonical, self.request.path)) {
            return .{ .status = .unavailable, .reason = .foreign_git_dir };
        }
        self.outcome.repository = self.canonical;
        self.worktree = try worktreeIdentity(arena, self.canonical);
        self.ref = try sessionRefName(arena, self.request.session_id, self.worktree);
        self.outcome.ref = self.ref;
        if (self.facts.sparse_index) return self.fail(.unavailable, .index_sparse);
        return null;
    }

    fn lockWorktree(self: *Run) Allocator.Error!?Outcome {
        const arena = self.arena;
        const store_dir = try storeDir(arena, self.request.profile_root, self.canonical.common_dir);
        self.store_dir = store_dir;
        const worktree_dir = try worktreeDir(arena, store_dir, self.worktree);
        const scratch_dir = try std.Io.Dir.path.join(arena, &.{ worktree_dir, "scratch" });
        for ([_][]const u8{ try std.Io.Dir.path.join(arena, &.{ self.request.profile_root, "captures" }), store_dir, try std.Io.Dir.path.join(arena, &.{ store_dir, "worktrees" }), worktree_dir, scratch_dir }) |dir| {
            ensurePrivateDir(self.io, dir) catch |err| return self.ioFail("private_dir", dir, err);
        }
        const lock_path = try std.Io.Dir.path.join(arena, &.{ worktree_dir, "lock" });
        const store_head = try std.Io.Dir.path.join(arena, &.{ try storeGitDir(arena, store_dir), "HEAD" });
        const store_exists = isPresent(self.io, store_head) catch |err| blk: {
            keepCancel(self.io, err);
            break :blk false;
        };
        const store_lock: ?[]const u8 = if (store_exists) try initLockPath(arena, store_dir) else null;
        self.lock = .{ .file = lockWorktreeUntil(self.io, lock_path, store_lock, self.deadline, self.request.cancel) catch |err| return switch (err) {
            error.Busy => self.fail(.unavailable, .capture_locked),
            error.Unavailable => self.fail(.failed, .io_error),
            error.Canceled => self.fail(.unavailable, .cancelled),
        } };
        self.store = .{
            .git_dir = try storeGitDir(arena, store_dir),
            .index_file = try std.Io.Dir.path.join(arena, &.{ worktree_dir, worktree_index_name }),
            .work_tree = self.canonical.work_tree,
            .scratch_dir = scratch_dir,
            .conversions = self.facts.conversions,
        };
        self.progress_file = try std.Io.Dir.path.join(arena, &.{ worktree_dir, worktree_progress_name });
        return null;
    }

    fn clearStaleLocks(self: *Run) Allocator.Error!?Outcome {
        const locks = [_][]const u8{
            try fmt_rt.allocPrint(self.arena, "{s}.lock", .{self.store.index_file}),
            try fmt_rt.allocPrint(self.arena, "{s}/{s}.lock", .{ self.store.git_dir, self.ref }),
        };
        for (locks) |path| if (try self.clearStaleLock(path)) |done| return done;
        return null;
    }

    fn clearStaleLock(self: *Run, path: []const u8) Allocator.Error!?Outcome {
        const stat = std.Io.Dir.cwd().statFile(self.io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => return null,
            error.Canceled => return self.ioFail("lock_stat", path, err),
            else => return self.fail(.unavailable, .capture_locked),
        };
        const age_ms = std.Io.Timestamp.now(self.io, .real).toMilliseconds() - stat.mtime.toMilliseconds();
        if (age_ms < stale_lock_ms) return self.fail(.unavailable, .capture_locked);
        std.Io.Dir.deleteFileAbsolute(self.io, path) catch |err| switch (err) {
            error.FileNotFound => {},
            error.Canceled => return self.ioFail("lock_remove", path, err),
            else => return self.fail(.unavailable, .capture_locked),
        };
        debug_trace.logf("workspace", "event=workspace_capture_stale_lock_removed lock={s} age_ms={d}", .{ path, age_ms });
        return null;
    }

    fn setUp(self: *Run) Allocator.Error!?Outcome {
        const arena = self.arena;
        const io = self.io;
        const clock = self.deadline.clock;
        const store_head = try std.Io.Dir.path.join(arena, &.{ self.store.git_dir, "HEAD" });
        const store_missing = !(isPresent(io, store_head) catch |err| return self.ioFail("store_check", store_head, err));
        const index_missing = !(isPresent(io, self.store.index_file) catch |err| return self.ioFail("index_check", self.store.index_file, err));
        const started: std.Io.Clock.Timestamp = .now(io, clock);
        if (builtin.is_test and test_hooks.expire_run_deadline_at_setup) {
            self.deadline = started;
        }
        const setup_deadline = setupDeadline(started, self.deadline, store_missing or index_missing);
        const store_wait: std.Io.Clock.Timestamp = .fromNow(io, .{ .clock = clock, .raw = .fromMilliseconds(existing_store_wait_ms) });
        const store_deadline = if (store_missing) setup_deadline else if (self.deadline.compare(.lte, store_wait)) self.deadline else store_wait;
        if (try ensureStore(arena, io, self.store_ready, self.store_dir, self.store.git_dir, self.canonical.common_dir, self.facts.object_format, .{ .deadline = store_deadline, .cancel = self.request.cancel }, store_deadline)) |failure| {
            if (!store_missing and failure == .timeout) return self.fail(.unavailable, .capture_locked);
            return self.gitFail(failure);
        }
        self.store_ready = switch (safe_git.scopeStore(arena, self.store_ready, self.store, .{ .deadline = setup_deadline, .cancel = self.request.cancel }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidArgument => return self.gitFail(.path_rejected),
        }) {
            .ready => |scoped| scoped,
            .failed => |failure| return self.gitFail(failure),
        };
        if (!store_missing) {
            const refs = switch (try storeOutput(arena, self.store_ready, self.store, .list_refs, .{ .deadline = setup_deadline, .cancel = self.request.cancel })) {
                .ok => |stdout| stdout,
                .failed => |failure| return self.gitFail(failure),
            };
            self.copy_base = try newestCaptures(arena, refs, self.facts.object_format);
        }
        const first = store_missing or index_missing or self.copy_base.len == 0;
        if (builtin.is_test) test_hooks.first_budget = first;
        const first_deadline = setupDeadline(started, self.deadline, first);
        self.outcome.index = .persisted;
        if (index_missing) {
            self.endCatchUp();
            const user_index = try std.Io.Dir.path.join(arena, &.{ self.canonical.git_dir, "index" });
            if (self.facts.split_index or try hasSharedIndex(io, self.canonical.git_dir) or !copyableIndex(io, user_index)) {
                if (try runStore(arena, self.store_ready, self.store, .{ .read_tree = self.facts.head }, .{ .deadline = first_deadline, .cancel = self.request.cancel })) |failure| return self.gitFail(failure);
                self.outcome.index = .rebuilt;
            } else {
                copyPreservingTime(arena, io, user_index, self.store.index_file) catch |err| return self.ioFail("index_copy", user_index, err);
                self.outcome.index = .copied;
            }
        }
        if (first) {
            self.deadline = first_deadline;
            const took = started.durationTo(.now(io, clock));
            debug_trace.logf("workspace", "event=workspace_capture_setup store_created={} index={s} captures={d} ms={d} budget_ms={d}", .{ store_missing, @tagName(self.outcome.index.?), self.copy_base.len, took.raw.toMilliseconds(), effectiveFirstCaptureBudgetMs() });
        }
        return null;
    }

    fn select(self: *Run) Allocator.Error!?Outcome {
        const arena = self.arena;
        const io = self.io;
        const tracked_listing = switch (try safe_git.listRepository(arena, self.ready, self.canonical.work_tree, .tracked, null, self.limits())) {
            .ok => |stdout| stdout,
            .failed => |failure| return self.gitFail(failure),
        };
        self.tracked = try self.leaveOutProfile(safe_git.parseStageListing(arena, tracked_listing) catch return self.fail(.failed, .inconsistent));
        const index_listing = switch (try storeOutput(arena, self.store_ready, self.store, .list_index, self.limits())) {
            .ok => |stdout| stdout,
            .failed => |failure| return self.gitFail(failure),
        };
        self.captured = safe_git.parseStageListing(arena, index_listing) catch return self.fail(.failed, .inconsistent);

        for (self.tracked) |entry| try self.tracked_paths.put(arena, entry.path, entry);
        const untracked = switch (try listUntracked(arena, self.request.scan_allocator, self.ready, self.facts, self.profile, self.limits(), &self.tracked_paths, &self.outcome)) {
            .listed => |value| value,
            .stopped => return self.fail(.unavailable, .untracked_timeout),
            .cancelled => return self.fail(.unavailable, .cancelled),
            .failed => return deadlineOr(io, self.deadline, self.fail(.failed, .io_error)),
        };
        if (pastDeadline(io, self.deadline)) return self.fail(.unavailable, .timeout);

        var candidates: std.ArrayList(policy.Candidate) = .empty;
        var disk: Disk = .{ .arena = arena, .io = io, .work_tree = self.canonical.work_tree };
        var sensitive: std.ArrayList([]const u8) = .empty;
        for (self.tracked) |entry| if (policy.isSensitive(entry.path)) try sensitive.append(arena, entry.path);
        const in_head = try self.headPaths(sensitive.items);
        for (self.tracked, 0..) |entry, i| {
            if (i % 1024 == 1023 and pastDeadline(io, self.deadline)) return self.fail(.unavailable, .timeout);
            const found = disk.lstat(entry.path) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Unreadable => return self.fail(.failed, .io_error),
                error.Canceled => return self.fail(.unavailable, .cancelled),
            };
            const present = found.present and ((entry.mode == .gitlink) or found.kind != .gitlink);
            const new_in_index = policy.isSensitive(entry.path) and !in_head.contains(entry.path);
            try candidates.append(arena, .{
                .path = entry.path,
                .tracked = true,
                .present = present,
                .skip_worktree = entry.skip_worktree,
                .new_in_index = new_in_index,
                .bytes = found.bytes,
                .kind = if ((entry.mode == .gitlink)) .gitlink else found.kind,
            });
        }
        for (untracked.files, 0..) |path, i| {
            if (i % 1024 == 1023 and pastDeadline(io, self.deadline)) return self.fail(.unavailable, .timeout);
            const found = disk.lstat(path) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Unreadable => return self.fail(.failed, .io_error),
                error.Canceled => return self.fail(.unavailable, .cancelled),
            };
            const holds_key = found.present and found.kind == .file and found.bytes <= self.request.limits.untracked_file_bytes and (disk.holdsPrivateKey(path) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Canceled => return self.fail(.unavailable, .cancelled),
            });
            try candidates.append(arena, .{ .path = path, .tracked = false, .present = found.present, .bytes = found.bytes, .kind = found.kind, .holds_private_key = holds_key });
        }
        for (untracked.nested) |path| {
            try candidates.append(arena, .{ .path = path, .tracked = false, .present = true, .kind = .gitlink });
        }
        var previous: std.ArrayList([]const u8) = .empty;
        for (self.captured) |entry| try previous.append(arena, entry.path);
        self.selection = policy.select(arena, candidates.items, previous.items, self.request.limits) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidPath, error.DuplicatePath => return self.fail(.failed, .inconsistent),
        };
        if (self.profile_exclusion) |exclusion| {
            self.selection.excluded = try std.mem.concat(arena, policy.Exclusion, &.{ self.selection.excluded, &.{exclusion} });
        }
        return null;
    }

    fn findProfile(self: *Run) Allocator.Error!?Outcome {
        self.profile = try profileWithin(self.arena, self.canonical.work_tree, self.request.profile_root);
        if (self.profile) |profile| if (profile.len == 0) return self.fail(.unavailable, .private_root);
        return null;
    }

    fn headPaths(self: *Run, paths: []const []const u8) Allocator.Error!std.StringHashMapUnmanaged(void) {
        var set: std.StringHashMapUnmanaged(void) = .empty;
        const head = self.facts.head orelse return set;
        const found = try safe_git.pathsInTree(self.arena, self.ready, self.canonical.work_tree, head, paths, self.limits()) orelse {
            debug_trace.logf("workspace", "event=workspace_capture_head_paths_failed paths={d} dropped=committed_sensitive_files", .{paths.len});
            return set;
        };
        for (found) |path| try set.put(self.arena, path, {});
        return set;
    }

    fn checkPrivateRoot(self: *Run) Allocator.Error!?Outcome {
        if (try isPrivateRoot(self.arena, self.canonical.work_tree, &.{ io_mod.getenv("HOME"), self.request.home })) return self.fail(.unavailable, .private_root);
        return null;
    }

    fn leaveOutProfile(self: *Run, tracked: []const Staged) Allocator.Error![]const Staged {
        const profile = self.profile orelse return tracked;
        var kept: std.ArrayList(Staged) = .empty;
        for (tracked) |entry| if (!isUnder(profile, entry.path)) try kept.append(self.arena, entry);
        if (kept.items.len < tracked.len) self.profile_exclusion = .{ .path = profile, .reason = .sensitive };
        return kept.items;
    }

    fn apply(self: *Run) Allocator.Error!?Outcome {
        const arena = self.arena;
        const selection = self.selection;
        {
            var inherited: std.StringHashMapUnmanaged(Staged) = .empty;
            for (self.captured) |entry| if (entry.assume_unchanged or entry.skip_worktree) try inherited.put(arena, entry.path, entry);
            var assume: std.ArrayList([]const u8) = .empty;
            var skip: std.ArrayList([]const u8) = .empty;
            for (selection.read) |path| if (inherited.get(path)) |entry| {
                if (entry.assume_unchanged) try assume.append(arena, path);
                if (entry.skip_worktree) try skip.append(arena, path);
            };
            if (assume.items.len > 0) {
                if (try runStore(arena, self.store_ready, self.store, .{ .clear_flag = .{ .flag = .assume_unchanged, .paths = assume.items } }, self.limits())) |failure| return self.gitFail(failure);
            }
            if (skip.items.len > 0) {
                if (try runStore(arena, self.store_ready, self.store, .{ .clear_flag = .{ .flag = .skip_worktree, .paths = skip.items } }, self.limits())) |failure| return self.gitFail(failure);
            }
        }
        if (selection.keep_index.len > 0) {
            var entries: std.ArrayList(safe_git.IndexEntry) = .empty;
            for (selection.keep_index) |path| {
                const entry = self.tracked_paths.get(path) orelse return self.fail(.failed, .inconsistent);
                try entries.append(arena, .{ .mode = entry.mode, .oid = entry.oid, .path = path });
            }
            if (try runStore(arena, self.store_ready, self.store, .{ .index_info = entries.items }, self.limits())) |failure| return self.gitFail(failure);
        }
        if (selection.remove.len > 0) {
            if (try runStore(arena, self.store_ready, self.store, .{ .force_remove = selection.remove }, self.limits())) |failure| return self.gitFail(failure);
        }
        return self.addPaths(selection.read);
    }

    fn addPaths(self: *Run, paths: []const []const u8) Allocator.Error!?Outcome {
        if (builtin.is_test) test_hooks.index_batched_paths = 0;
        var batches: usize = 0;
        const catching_up = self.catchUpProgress();
        if (catching_up) |progress| {
            var start = @min(progress.done, paths.len);
            debug_trace.logf("workspace", "event=workspace_capture_index_catch_up from={d} paths={d} batch={d}", .{ start, paths.len, progress.batch });
            while (start < paths.len) : (batches += 1) {
                const left_ms = self.timeLeftMs();
                if (left_ms <= 0) return self.fail(.unavailable, .timeout);
                const end = @min(paths.len, start +| progress.batch);
                const forced = builtin.is_test and test_hooks.index_batches_before_timeout != null and batches == test_hooks.index_batches_before_timeout.?;
                const failure: ?safe_git.Failure = if (forced) .timeout else try runStore(self.arena, self.store_ready, self.store, .{ .add_remove = paths[start..end] }, self.limits());
                if (failure) |value| {
                    if (value == .timeout and batches == 0 and left_ms >= min_judged_run_ms and progress.batch > 1) {
                        self.recordCatchUp(.{ .done = start, .batch = progress.batch / 2 });
                        debug_trace.logf("workspace", "event=workspace_capture_index_batch_halved batch={d}", .{progress.batch / 2});
                    }
                    return self.gitFail(value);
                }
                if (builtin.is_test) test_hooks.index_batched_paths += end - start;
                start = end;
                self.recordCatchUp(.{ .done = start, .batch = progress.batch });
            }
        }
        if (paths.len > 0) {
            const left_ms = self.timeLeftMs();
            if (left_ms <= 0) return self.fail(.unavailable, .timeout);
            const forced = builtin.is_test and test_hooks.index_pass_timeouts > 0;
            if (forced) test_hooks.index_pass_timeouts -= 1;
            const failure: ?safe_git.Failure = if (forced) .timeout else try runStore(self.arena, self.store_ready, self.store, .{ .add_remove = paths }, self.limits());
            if (failure) |value| {
                if (value == .timeout and batches == 0 and left_ms >= min_judged_run_ms) {
                    const batch = if (catching_up) |progress| progress.batch else CatchUp.firstBatch();
                    self.recordCatchUp(.{ .done = 0, .batch = batch });
                    debug_trace.logf("workspace", "event=workspace_capture_index_catch_up_started paths={d}", .{paths.len});
                }
                return self.gitFail(value);
            }
        }
        self.endCatchUp();
        return null;
    }

    fn timeLeftMs(self: *const Run) i64 {
        if (builtin.is_test) if (test_hooks.index_time_left_ms) |left| return left;
        return std.Io.Clock.Timestamp.now(self.io, self.deadline.clock).durationTo(self.deadline).raw.toMilliseconds();
    }

    fn catchUpProgress(self: *Run) ?CatchUp {
        var file = io_mod.openExistingReadOnlyRegularFile(std.Io.Dir.cwd(), self.progress_file, .no_follow) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => {
                keepCancel(self.io, err);
                debug_trace.logf("workspace", "event=workspace_capture_index_progress_unreadable err={s}", .{@errorName(err)});
                return null;
            },
        };
        defer file.close(self.io);
        var buf: [64]u8 = undefined;
        const n = file.readPositionalAll(self.io, &buf, 0) catch |err| {
            keepCancel(self.io, err);
            debug_trace.logf("workspace", "event=workspace_capture_index_progress_unreadable err={s}", .{@errorName(err)});
            return null;
        };
        return CatchUp.parse(buf[0..n]);
    }

    fn recordCatchUp(self: *Run, progress: CatchUp) void {
        var buf: [64]u8 = undefined;
        const text = std.mem.print(&buf, "{d} {d}\n", .{ progress.done, progress.batch }) catch return;
        const temporary = self.arena.print("{s}.tmp-{d}", .{ self.progress_file, io_mod.nanoTimestamp() }) catch return;
        std.Io.Dir.cwd().writeFile(self.io, .{ .sub_path = temporary, .data = text, .flags = .{ .permissions = .fromMode(0o600) } }) catch |err| {
            keepCancel(self.io, err);
            removeTemporaryProgress(self.io, temporary);
            debug_trace.logf("workspace", "event=workspace_capture_index_progress_unsaved err={s}", .{@errorName(err)});
            return;
        };
        std.Io.Dir.renameAbsolute(temporary, self.progress_file, self.io) catch |err| {
            keepCancel(self.io, err);
            removeTemporaryProgress(self.io, temporary);
            debug_trace.logf("workspace", "event=workspace_capture_index_progress_unsaved err={s}", .{@errorName(err)});
        };
    }

    fn removeTemporaryProgress(io: std.Io, path: []const u8) void {
        const protection = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(protection);
        std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    }

    fn endCatchUp(self: *Run) void {
        std.Io.Dir.deleteFileAbsolute(self.io, self.progress_file) catch |err| switch (err) {
            error.FileNotFound => {},
            else => {
                keepCancel(self.io, err);
                debug_trace.logf("workspace", "event=workspace_capture_index_progress_kept err={s}", .{@errorName(err)});
            },
        };
    }

    fn commit(self: *Run) Allocator.Error!Outcome {
        const arena = self.arena;
        const format = self.facts.object_format;
        const tree = switch (try storeOutput(arena, self.store_ready, self.store, .write_tree, self.limits())) {
            .ok => |stdout| std.mem.trimEnd(u8, stdout, "\n"),
            .failed => |failure| return self.gitFail(failure),
        };
        if (!safe_git.isOid(tree, format)) return self.fail(.failed, .inconsistent);
        const parent_out = switch (try storeOutput(arena, self.store_ready, self.store, .{ .resolve_ref = self.ref }, self.limits())) {
            .ok => |stdout| std.mem.trimEnd(u8, stdout, "\n"),
            .failed => |failure| return self.gitFail(failure),
        };
        const parent: ?[]const u8 = if (parent_out.len == 0) null else parent_out;
        const message = try fmt_rt.allocPrint(arena, "fx capture {s} {s}\n", .{ self.request.session_id, @tagName(self.request.phase) });
        const commit_oid = switch (try storeOutput(arena, self.store_ready, self.store, .{ .commit_tree = .{ .tree = tree, .parent = parent, .message = message, .unix_seconds = self.request.unix_seconds } }, self.limits())) {
            .ok => |stdout| std.mem.trimEnd(u8, stdout, "\n"),
            .failed => |failure| return self.gitFail(failure),
        };
        if (!safe_git.isOid(commit_oid, format)) return self.fail(.failed, .inconsistent);
        const except: []const []const u8 = if (parent) |oid| try arena.dupe([]const u8, &.{oid}) else self.copy_base;
        if (try copyObjects(arena, self.request.scan_allocator, self.store_ready, self.store, format, tree, except, self.limits())) |failure| return self.gitFail(failure);
        if (try runStore(arena, self.store_ready, self.store, .{ .update_ref = .{ .ref = self.ref, .new = commit_oid, .old = parent } }, self.limits())) |failure| return self.gitFail(failure);

        var outcome = self.outcome;
        outcome.tree = tree;
        outcome.commit = commit_oid;
        outcome.excluded = self.selection.excluded;
        const repository_conversions = self.ready.filter_names.len > 0 or
            presentOr(self.io, try std.Io.Dir.path.join(arena, &.{ self.canonical.git_dir, "info", "attributes" }), true) or
            presentOr(self.io, try std.Io.Dir.path.join(arena, &.{ self.canonical.common_dir, "info", "attributes" }), true);
        outcome.comparable = self.selection.canCompareTrees(repository_conversions);
        if (lossReason(self.selection.excluded)) |reason| {
            outcome.status = .partial;
            outcome.reason = reason;
        }
        return outcome;
    }
};

fn ownsGitDir(arena: Allocator, io: std.Io, repo: Repository, path: []const u8) Allocator.Error!bool {
    const folder = try resolvedPath(arena, path) orelse return false;
    if (!isWithin(repo.work_tree, folder)) return false;
    const dot_git = try std.Io.Dir.path.join(arena, &.{ repo.work_tree, ".git" });
    const stat = std.Io.Dir.cwd().statFile(io, dot_git, .{ .follow_symlinks = false }) catch |err| {
        keepCancel(io, err);
        return false;
    };
    switch (stat.kind) {
        .directory => {
            const real = try resolvedPath(arena, dot_git) orelse return false;
            return std.mem.eql(u8, real, repo.git_dir);
        },
        .file => {
            if (!std.mem.eql(u8, repo.git_dir, repo.common_dir)) {
                const gitdir_file = try std.Io.Dir.path.join(arena, &.{ repo.git_dir, "gitdir" });
                const recorded = try readSmallRegularFile(arena, io, gitdir_file, std.Io.Dir.max_path_bytes) orelse return false;
                const trimmed = std.mem.trimEnd(u8, recorded, "\r\n");
                const target = if (std.Io.Dir.path.isAbsolute(trimmed)) trimmed else try std.Io.Dir.path.join(arena, &.{ repo.git_dir, trimmed });
                const real_target = try resolvedPath(arena, target) orelse return false;
                const real_dot_git = try resolvedPath(arena, dot_git) orelse return false;
                return std.mem.eql(u8, real_target, real_dot_git);
            }
            const parent = std.Io.Dir.path.dirname(repo.git_dir) orelse return false;
            if (std.mem.eql(u8, std.Io.Dir.path.basename(repo.git_dir), ".git")) return std.mem.eql(u8, parent, repo.work_tree);
            return true;
        },
        else => return false,
    }
}

fn worktreeIdentity(arena: Allocator, repo: Repository) Allocator.Error![]const u8 {
    const own_dot_git = std.mem.eql(u8, std.Io.Dir.path.basename(repo.git_dir), ".git") and
        std.mem.eql(u8, std.Io.Dir.path.dirname(repo.git_dir) orelse "", repo.work_tree);
    if (own_dot_git) return repo.git_dir;
    return fmt_rt.allocPrint(arena, "{s}\x00{s}", .{ repo.git_dir, repo.work_tree });
}

fn readSmallRegularFile(arena: Allocator, io: std.Io, path: []const u8, max_bytes: usize) Allocator.Error!?[]const u8 {
    const stat = std.Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch |err| {
        keepCancel(io, err);
        return null;
    };
    if (stat.kind != .file or stat.size > max_bytes) {
        debug_trace.logf("workspace", "event=workspace_capture_file_skipped path={s} kind={s} bytes={d}", .{ path, @tagName(stat.kind), stat.size });
        return null;
    }
    return std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(max_bytes)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            keepCancel(io, err);
            return null;
        },
    };
}

fn copyableIndex(io: std.Io, path: []const u8) bool {
    const stat = io_mod.statFileWithIo(io, std.Io.Dir.cwd(), path, .{ .follow_symlinks = false }) catch |err| {
        keepCancel(io, err);
        if (err != error.FileNotFound) logIoError("index_stat", path, err);
        return false;
    };
    if (stat.kind == .file and stat.size <= max_index_bytes) return true;
    debug_trace.logf("workspace", "event=workspace_capture_index_rebuilt path={s} kind={s} bytes={d}", .{ path, @tagName(stat.kind), stat.size });
    return false;
}

fn logIoError(step: []const u8, path: []const u8, err: anyerror) void {
    debug_trace.logf("workspace", "event=workspace_capture_failed step={s} path={s} err={s}", .{ step, path, @errorName(err) });
}

pub fn isWithin(root: []const u8, path: []const u8) bool {
    if (!std.mem.startsWith(u8, path, root)) return false;
    return path.len == root.len or root[root.len - 1] == '/' or path[root.len] == '/';
}

pub fn isPrivateRoot(arena: Allocator, root: []const u8, homes: []const ?[]const u8) Allocator.Error!bool {
    if (std.mem.trimEnd(u8, root, "/").len == 0) return true;
    for (homes) |maybe| {
        const home = maybe orelse continue;
        if (home.len == 0) continue;
        const real = try resolvedPath(arena, home) orelse continue;
        if (isWithin(root, real)) return true;
    }
    return false;
}

fn profileWithin(arena: Allocator, work_tree: []const u8, profile_root: []const u8) Allocator.Error!?[]const u8 {
    const resolved = try resolvedPath(arena, profile_root) orelse return null;
    if (!isWithin(work_tree, resolved)) return null;
    return std.mem.trimStart(u8, resolved[@min(work_tree.len, resolved.len)..], "/");
}

fn isUnder(folder: []const u8, path: []const u8) bool {
    if (folder.len == 0) return true;
    if (!std.mem.startsWith(u8, path, folder)) return false;
    return path.len == folder.len or path[folder.len] == '/';
}

fn resolvedPath(arena: Allocator, path: []const u8) Allocator.Error!?[]const u8 {
    return io_mod.realpathAlloc(arena, path) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
}

fn sessionRefName(arena: Allocator, session_id: []const u8, worktree: []const u8) Allocator.Error![]const u8 {
    return fmt_rt.allocPrint(arena, "refs/fx/sessions/{s}/{s}", .{ try sessionKey(arena, session_id), try pathKey(arena, worktree) });
}

pub fn sessionKey(arena: Allocator, session_id: []const u8) Allocator.Error![]const u8 {
    return pathKey(arena, session_id);
}

pub fn pastDeadline(io: std.Io, deadline: std.Io.Clock.Timestamp) bool {
    return deadline.compare(.lte, .now(io, deadline.clock));
}

fn ensurePrivateDir(io: std.Io, path: []const u8) !void {
    try std.Io.Dir.cwd().createDirPath(io, path);
    var dir = try std.Io.Dir.openDirAbsolute(io, path, .{ .iterate = true, .follow_symlinks = false });
    defer dir.close(io);
    try dir.setPermissions(io, .fromMode(0o700));
}

fn withFailure(base: Outcome, status: Status, reason: policy.Reason) Outcome {
    var outcome = base;
    outcome.status = status;
    outcome.reason = reason;
    outcome.tree = null;
    outcome.commit = null;
    return outcome;
}

fn withGitFailure(base: Outcome, failure: safe_git.Failure) Outcome {
    return switch (failure) {
        .timeout => withFailure(base, .unavailable, .timeout),
        .cancelled => withFailure(base, .unavailable, .cancelled),
        .path_rejected => withFailure(base, .failed, .inconsistent),
        .hooks_refused => withFailure(base, .unavailable, .git_refused),
        .spawn_failed, .input_failed, .read_failed, .output_too_large, .exited_nonzero, .terminated => withFailure(base, .failed, .io_error),
    };
}

fn deadlineOr(io: std.Io, deadline: std.Io.Clock.Timestamp, outcome: Outcome) Outcome {
    if (pastDeadline(io, deadline)) return withFailure(outcome, .unavailable, .timeout);
    return outcome;
}

pub fn storeOutput(arena: Allocator, ready: safe_git.StoreReady, store: safe_git.Store, command: safe_git.StoreCommand, limits: safe_git.Limits) Allocator.Error!safe_git.Outcome {
    return safe_git.runStore(arena, ready, store, command, limits) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidArgument => return .{ .failed = .path_rejected },
    };
}

fn runStore(arena: Allocator, ready: safe_git.StoreReady, store: safe_git.Store, command: safe_git.StoreCommand, limits: safe_git.Limits) Allocator.Error!?safe_git.Failure {
    return switch (try storeOutput(arena, ready, store, command, limits)) {
        .ok => null,
        .failed => |failure| failure,
    };
}

const max_copy_exclusions = 16;

const copy_batch_objects: usize = 20_000;

const index_batch_paths: usize = 4096;

const min_judged_run_ms: i64 = 500;

const CatchUp = struct {
    done: usize,
    batch: usize,

    fn firstBatch() usize {
        return @max(1, if (builtin.is_test) test_hooks.index_batch_paths orelse index_batch_paths else index_batch_paths);
    }

    fn parse(text: []const u8) CatchUp {
        var fields = std.mem.tokenizeAny(u8, text, " \n");
        const done = std.fmt.parseInt(usize, fields.next() orelse "", 10) catch return .{ .done = 0, .batch = firstBatch() };
        const batch = std.fmt.parseInt(usize, fields.next() orelse "", 10) catch firstBatch();
        return .{ .done = done, .batch = if (batch == 0 or batch > firstBatch()) firstBatch() else batch };
    }
};

const test_hooks = struct {
    var first_capture_budget_ms_override: ?i64 = null;
    var expire_run_deadline_at_setup: bool = false;
    var copy_batch_objects: ?usize = null;
    var copy_packs_before_timeout: ?usize = null;
    var index_batch_paths: ?usize = null;
    var index_batches_before_timeout: ?usize = null;
    var index_pass_timeouts: usize = 0;
    var index_batched_paths: usize = 0;
    var index_time_left_ms: ?i64 = null;
    var access_denied_suffix: ?[]const u8 = null;
    var first_budget: ?bool = null;
    var copied_objects: usize = 0;
};

fn copyObjects(
    arena: Allocator,
    scratch: Allocator,
    ready: safe_git.StoreReady,
    store: safe_git.Store,
    format: safe_git.ObjectFormat,
    tree: []const u8,
    except: []const []const u8,
    limits: safe_git.Limits,
) Allocator.Error!?safe_git.Failure {
    const io = io_mod.getIo();
    const started: std.Io.Clock.Timestamp = .now(io, .awake);
    if (builtin.is_test) test_hooks.copied_objects = 0;
    const listing = switch (try storeOutput(arena, ready, store, .{ .list_objects = .{ .tree = tree, .except = except } }, limits)) {
        .ok => |stdout| stdout,
        .failed => |failure| return failure,
    };
    var packs = OwnPacks.load(arena, scratch, io, store.git_dir, format) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Canceled => return .cancelled,
    };
    defer packs.deinit(io);
    var objects: std.ArrayList([]const u8) = .empty;
    var loose: usize = 0;
    var held: usize = 0;
    var lines = std.mem.splitScalar(u8, listing, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        if (!safe_git.isOid(line, format)) return .path_rejected;
        if (packs.contains(io, line) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Canceled => return .cancelled,
        }) {
            held += 1;
            continue;
        }
        const loose_path = try fmt_rt.allocPrint(arena, "{s}/objects/{s}/{s}", .{ store.git_dir, line[0..2], line[2..] });
        if (isPresent(io, loose_path) catch |err| switch (err) {
            error.Canceled => {
                io.recancel();
                return .cancelled;
            },
            else => false,
        }) {
            loose += 1;
            continue;
        }
        try objects.append(arena, line);
    }
    const batch = @max(1, if (builtin.is_test) test_hooks.copy_batch_objects orelse copy_batch_objects else copy_batch_objects);
    var start: usize = 0;
    var written: usize = 0;
    while (start < objects.items.len) : (written += 1) {
        if (builtin.is_test) if (test_hooks.copy_packs_before_timeout) |limit| if (written == limit) return .timeout;
        const end = @min(objects.items.len, start + batch);
        if (try runStore(arena, ready, store, .{ .pack_objects = objects.items[start..end] }, limits)) |failure| return failure;
        if (builtin.is_test) test_hooks.copied_objects += end - start;
        start = end;
    }
    debug_trace.logf("workspace", "event=workspace_capture_objects_copied objects={d} packs={d} loose={d} packed={d} excluded={d} ms={d}", .{
        objects.items.len,
        written,
        loose,
        held,
        except.len,
        started.durationTo(.now(io, .awake)).raw.toMilliseconds(),
    });
    return null;
}

const OwnPacks = struct {
    scratch: Allocator,
    indexes: []PackIndex,

    const Error = Allocator.Error || error{Canceled};

    fn load(arena: Allocator, scratch: Allocator, io: std.Io, git_dir: []const u8, format: safe_git.ObjectFormat) Error!OwnPacks {
        var indexes: std.ArrayList(PackIndex) = .empty;
        const pack_dir = try std.Io.Dir.path.join(arena, &.{ git_dir, "objects", "pack" });
        var dir = std.Io.Dir.openDirAbsolute(io, pack_dir, .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound => return .{ .scratch = scratch, .indexes = indexes.items },
            error.Canceled => {
                io.recancel();
                return error.Canceled;
            },
            else => {
                logIoError("pack_list", pack_dir, err);
                return .{ .scratch = scratch, .indexes = indexes.items };
            },
        };
        defer dir.close(io);
        const now_ms = std.Io.Timestamp.now(io, .real).toMilliseconds();
        var entries = dir.iterate();
        while (entries.next(io) catch |err| {
            if (err == error.Canceled) {
                io.recancel();
                return error.Canceled;
            }
            logIoError("pack_list", pack_dir, err);
            return .{ .scratch = scratch, .indexes = indexes.items };
        }) |entry| {
            if (std.mem.startsWith(u8, entry.name, "tmp_")) {
                removeStaleTemporaryPack(io, dir, pack_dir, entry.name, now_ms);
                continue;
            }
            if (!std.mem.startsWith(u8, entry.name, "pack-") or !std.mem.endsWith(u8, entry.name, ".idx")) continue;
            const pack_name = try fmt_rt.allocPrint(arena, "{s}.pack", .{entry.name[0 .. entry.name.len - ".idx".len]});
            if (PackIndex.open(io, dir, entry.name, pack_name, format)) |index| {
                try indexes.append(arena, index);
            } else |err| switch (err) {
                error.Canceled => {
                    io.recancel();
                    return error.Canceled;
                },
                else => debug_trace.logf("workspace", "event=workspace_capture_pack_skipped dir={s} name={s} err={s}", .{ pack_dir, entry.name, @errorName(err) }),
            }
        }
        return .{ .scratch = scratch, .indexes = indexes.items };
    }

    fn deinit(self: *OwnPacks, io: std.Io) void {
        for (self.indexes) |*index| index.close(io, self.scratch);
    }

    fn contains(self: *OwnPacks, io: std.Io, oid: []const u8) Error!bool {
        var raw_buffer: [32]u8 = undefined;
        const raw = std.fmt.hexToBytes(raw_buffer[0 .. oid.len / 2], oid) catch return false;
        for (self.indexes) |*index| {
            if (index.contains(io, self.scratch, raw) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Canceled => {
                    io.recancel();
                    return error.Canceled;
                },
                else => {
                    index.count = 0;
                    continue;
                },
            }) return true;
        }
        return false;
    }
};

fn removeStaleTemporaryPack(io: std.Io, dir: std.Io.Dir, pack_dir: []const u8, name: []const u8, now_ms: i64) void {
    const stat = dir.statFile(io, name, .{ .follow_symlinks = false }) catch |err| {
        keepCancel(io, err);
        return;
    };
    if (stat.kind != .file) return;
    const age_ms = now_ms - stat.mtime.toMilliseconds();
    if (age_ms < stale_lock_ms) return;
    if (dir.deleteFile(io, name)) {
        debug_trace.logf("workspace", "event=workspace_capture_temp_pack_removed dir={s} name={s} age_ms={d}", .{ pack_dir, name, age_ms });
    } else |err| {
        keepCancel(io, err);
        debug_trace.logf("workspace", "event=workspace_capture_temp_pack_remove_failed dir={s} name={s} err={s}", .{ pack_dir, name, @errorName(err) });
    }
}

const PackIndex = struct {
    file: std.Io.File,
    fanout: [256]u32,
    count: u32,
    hash_len: usize,
    table: ?[]u8 = null,
    lookups: usize = 0,

    const header_len = 8;
    const table_offset = header_len + 256 * 4;
    const lookups_before_read = 64;

    fn open(io: std.Io, dir: std.Io.Dir, name: []const u8, pack_name: []const u8, format: safe_git.ObjectFormat) !PackIndex {
        _ = try dir.statFile(io, pack_name, .{ .follow_symlinks = false });
        const file = try dir.openFile(io, name, .{});
        errdefer file.close(io);
        var header: [table_offset]u8 = undefined;
        if (try file.readPositionalAll(io, &header, 0) != header.len) return error.Truncated;
        if (!std.mem.eql(u8, header[0..4], "\xfftOc") or std.mem.readInt(u32, header[4..8], .big) != 2) return error.UnsupportedIndex;
        var index: PackIndex = .{ .file = file, .fanout = undefined, .count = 0, .hash_len = switch (format) {
            .sha1 => 20,
            .sha256 => 32,
        } };
        var previous: u32 = 0;
        for (&index.fanout, 0..) |*slot, i| {
            slot.* = std.mem.readInt(u32, header[header_len + i * 4 ..][0..4], .big);
            if (slot.* < previous) return error.Corrupt;
            previous = slot.*;
        }
        index.count = index.fanout[255];
        const minimum = table_offset + @as(u64, index.count) * (index.hash_len + 8) + 2 * index.hash_len;
        if (try file.length(io) < minimum) return error.Truncated;
        return index;
    }

    fn close(self: *PackIndex, io: std.Io, scratch: Allocator) void {
        if (self.table) |table| scratch.free(table);
        self.file.close(io);
    }

    fn contains(self: *PackIndex, io: std.Io, scratch: Allocator, raw: []const u8) !bool {
        if (self.count == 0 or raw.len != self.hash_len) return false;
        self.lookups += 1;
        if (self.table == null and self.lookups > lookups_before_read) {
            const table = try scratch.alloc(u8, @as(usize, self.count) * self.hash_len);
            errdefer scratch.free(table);
            if (try self.file.readPositionalAll(io, table, table_offset) != table.len) return error.Truncated;
            self.table = table;
        }
        var low: usize = if (raw[0] == 0) 0 else self.fanout[raw[0] - 1];
        var high: usize = self.fanout[raw[0]];
        var buffer: [32]u8 = undefined;
        while (low < high) {
            const middle = low + (high - low) / 2;
            const entry = if (self.table) |table| table[middle * self.hash_len ..][0..self.hash_len] else blk: {
                const slot = buffer[0..self.hash_len];
                if (try self.file.readPositionalAll(io, slot, table_offset + middle * self.hash_len) != slot.len) return error.Truncated;
                break :blk slot;
            };
            switch (std.mem.order(u8, entry, raw)) {
                .eq => return true,
                .lt => low = middle + 1,
                .gt => high = middle,
            }
        }
        return false;
    }
};

pub const RefLine = struct {
    name: []const u8,
    key: []const u8,
    worktree: []const u8,
    oid: []const u8,
    seconds: i64,
};

const ref_key_len = 32;

pub fn parseRefLine(line: []const u8) ?RefLine {
    var fields = std.mem.splitScalar(u8, line, ' ');
    const name = fields.next() orelse return null;
    const oid = fields.next() orelse return null;
    const seconds = std.fmt.parseInt(i64, fields.next() orelse return null, 10) catch return null;
    if (fields.next() != null) return null;
    const prefix = "refs/fx/sessions/";
    if (!std.mem.startsWith(u8, name, prefix)) return null;
    var segments = std.mem.splitScalar(u8, name[prefix.len..], '/');
    const key = segments.next() orelse return null;
    const worktree = segments.next() orelse return null;
    if (segments.next() != null or !isRefKey(key) or !isRefKey(worktree)) return null;
    if (!safe_git.isOid(oid, .sha1) and !safe_git.isOid(oid, .sha256)) return null;
    return .{ .name = name, .key = key, .worktree = worktree, .oid = oid, .seconds = seconds };
}

fn isRefKey(text: []const u8) bool {
    if (text.len != ref_key_len) return false;
    for (text) |c| switch (c) {
        '0'...'9', 'a'...'f' => {},
        else => return false,
    };
    return true;
}

fn newestCaptures(arena: Allocator, refs: []const u8, format: safe_git.ObjectFormat) Allocator.Error![]const []const u8 {
    const Entry = struct { commit: []const u8, seconds: i64 };
    var entries: std.ArrayList(Entry) = .empty;
    var lines = std.mem.splitScalar(u8, refs, '\n');
    while (lines.next()) |line| {
        const parsed = parseRefLine(line) orelse continue;
        if (!safe_git.isOid(parsed.oid, format)) continue;
        try entries.append(arena, .{ .commit = parsed.oid, .seconds = parsed.seconds });
    }
    sort_utils.sort(Entry, entries.items, {}, struct {
        fn newer(_: void, a: Entry, b: Entry) bool {
            return a.seconds > b.seconds;
        }
    }.newer);
    const kept = entries.items[0..@min(entries.items.len, max_copy_exclusions)];
    const commits = try arena.alloc([]const u8, kept.len);
    for (kept, commits) |entry, *commit| commit.* = entry.commit;
    return commits;
}

fn lossReason(excluded: []const policy.Exclusion) ?policy.Reason {
    const ranked = [_]struct { policy.Reason, @FieldType(policy.Exclusion, "reason") }{
        .{ .inconsistent, .missing },
        .{ .too_large, .too_large },
        .{ .file_limit, .file_limit },
        .{ .sensitive, .sensitive },
        .{ .submodule, .submodule },
    };
    var best: ?usize = null;
    for (excluded) |entry| {
        for (ranked, 0..) |rank, i| {
            if (entry.reason == rank[1] and (best == null or i < best.?)) best = i;
        }
    }
    return if (best) |i| ranked[i][0] else null;
}

pub const EncodeError = Allocator.Error || error{InvalidOutcome};

const max_sample_paths = 32;
const max_sample_bytes = 32 * 1024;

const ExclusionReason = @FieldType(policy.Exclusion, "reason");

pub fn encodeRecord(alloc: Allocator, phase: Phase, outcome: Outcome) EncodeError![]u8 {
    try checkOutcome(outcome);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var by_reason: Counts = .{};
    var sample: std.ArrayList(Sample) = .empty;
    var sample_bytes: usize = 0;
    var truncated = false;
    for (outcome.excluded) |entry| {
        switch (entry.reason) {
            .sensitive => by_reason.sensitive += 1,
            .too_large => by_reason.too_large += 1,
            .file_limit => by_reason.file_limit += 1,
            .missing => by_reason.missing += 1,
            .submodule => by_reason.submodule += 1,
        }
        const utf8 = std.unicode.utf8ValidateSlice(entry.path);
        const cost = if (utf8) entry.path.len else entry.path.len * 2;
        if (sample.items.len == max_sample_paths or sample_bytes + cost > max_sample_bytes) {
            truncated = true;
            continue;
        }
        sample_bytes += cost;
        try sample.append(arena, if (utf8)
            .{ .path = entry.path, .reason = entry.reason }
        else
            .{ .path_hex = try fmt_rt.allocPrint(arena, "{x}", .{entry.path}), .reason = entry.reason });
    }
    const record: RecordJson = .{
        .phase = phase,
        .status = outcome.status,
        .reason = outcome.reason,
        .work_tree = if (outcome.repository) |repo| repo.work_tree else null,
        .ref = outcome.ref,
        .head_state = outcome.head,
        .head = switch (outcome.head) {
            .commit => |oid| oid,
            else => null,
        },
        .tree = outcome.tree,
        .commit = outcome.commit,
        .object_format = outcome.object_format,
        .listing = outcome.listing,
        .index = outcome.index,
        .comparable = outcome.comparable,
        .trigger_tool = outcome.trigger_tool,
        .excluded = .{ .total = outcome.excluded.len, .by_reason = by_reason, .sample = sample.items, .sample_truncated = truncated },
    };
    var writer: std.Io.Writer.Allocating = .init(alloc);
    defer writer.deinit();
    text_utils.writeJsonCompact(record, &writer.writer) catch return error.OutOfMemory;
    return writer.toOwnedSlice();
}

const RecordJson = struct {
    v: u8 = 1,
    phase: Phase,
    status: Status,
    reason: ?policy.Reason,
    work_tree: ?[]const u8,
    ref: ?[]const u8,
    head_state: std.meta.Tag(Head),
    head: ?[]const u8,
    tree: ?[]const u8,
    commit: ?[]const u8,
    object_format: ?safe_git.ObjectFormat,
    listing: ?Listing,
    index: ?IndexStart,
    comparable: bool,
    trigger_tool: ?[]const u8,
    excluded: struct {
        total: usize,
        by_reason: Counts,
        sample: []const Sample,
        sample_truncated: bool,
    },
};

const Counts = struct {
    sensitive: usize = 0,
    too_large: usize = 0,
    file_limit: usize = 0,
    missing: usize = 0,
    submodule: usize = 0,
};

const Sample = struct {
    path: ?[]const u8 = null,
    path_hex: ?[]const u8 = null,
    reason: ExclusionReason,
};

fn checkOutcome(outcome: Outcome) error{InvalidOutcome}!void {
    switch (outcome.status) {
        .complete => if (outcome.reason != null or outcome.tree == null or outcome.commit == null) return error.InvalidOutcome,
        .partial => if (outcome.reason == null or outcome.tree == null or outcome.commit == null) return error.InvalidOutcome,
        .failed, .unavailable => if (outcome.reason == null or outcome.tree != null or outcome.commit != null) return error.InvalidOutcome,
    }
    if (outcome.reason) |reason| {
        const allowed = switch (reason) {
            .sensitive, .too_large, .file_limit, .submodule => outcome.status == .partial,
            .timeout, .not_git, .git_refused, .index_sparse, .capture_locked, .foreign_git_dir, .cancelled, .budget, .private_root, .untracked_timeout => outcome.status == .unavailable,
            .inconsistent => outcome.status == .partial or outcome.status == .failed,
            .io_error, .invalid_request => outcome.status == .failed,
        };
        if (!allowed) return error.InvalidOutcome;
    }
    const oids = [_]?[]const u8{ outcome.tree, outcome.commit, switch (outcome.head) {
        .commit => |oid| oid,
        else => null,
    } };
    for (oids) |maybe| if (maybe) |oid| {
        const format = outcome.object_format orelse return error.InvalidOutcome;
        if (!safe_git.isOid(oid, format)) return error.InvalidOutcome;
    };
}

const Lock = struct {
    file: std.Io.File,

    fn close(self: *Lock, io: std.Io) void {
        self.file.close(io);
    }
};

pub fn acquireLock(io: std.Io, path: []const u8, deadline: std.Io.Clock.Timestamp, cancel: ?*const std.atomic.Value(bool)) error{ Busy, Unavailable }!Lock {
    return .{ .file = lockUntil(io, path, deadline, cancel) catch |err| return switch (err) {
        error.Canceled => error.Unavailable,
        else => |other| other,
    } };
}

const lock_poll_ns: u64 = 10 * std.time.ns_per_ms;

const existing_store_wait_ms: i64 = 250;

fn lockUntil(io: std.Io, path: []const u8, deadline: std.Io.Clock.Timestamp, cancel: ?*const std.atomic.Value(bool)) error{ Busy, Unavailable, Canceled }!std.Io.File {
    const file = std.Io.Dir.createFileAbsolute(io, path, .{ .truncate = false, .read = true }) catch |err| return lockFailed(io, path, err);
    errdefer file.close(io);
    while (!(file.tryLock(io, .exclusive) catch |err| return lockFailed(io, path, err))) {
        if (pastDeadline(io, deadline)) return error.Busy;
        if (cancel) |flag| if (flag.load(.acquire)) return error.Canceled;
        io.sleep(.fromNanoseconds(lock_poll_ns), .awake) catch |err| return lockFailed(io, path, err);
    }
    return file;
}

fn lockFailed(io: std.Io, path: []const u8, err: anyerror) error{ Unavailable, Canceled } {
    if (err == error.Canceled) {
        io.recancel();
        return error.Canceled;
    }
    logIoError("lock", path, err);
    return error.Unavailable;
}

fn lockWorktreeUntil(io: std.Io, path: []const u8, store_lock: ?[]const u8, deadline: std.Io.Clock.Timestamp, cancel: ?*const std.atomic.Value(bool)) error{ Busy, Unavailable, Canceled }!std.Io.File {
    const file = std.Io.Dir.createFileAbsolute(io, path, .{ .truncate = false, .read = true }) catch |err| return lockFailed(io, path, err);
    errdefer file.close(io);
    var maintenance_until: ?std.Io.Clock.Timestamp = null;
    while (!(file.tryLock(io, .exclusive) catch |err| return lockFailed(io, path, err))) {
        if (pastDeadline(io, deadline)) return error.Busy;
        if (cancel) |flag| if (flag.load(.acquire)) return error.Canceled;
        if (store_lock) |store_path| {
            if (try lockHeld(io, store_path)) {
                const until = maintenance_until orelse std.Io.Clock.Timestamp.fromNow(io, .{ .clock = deadline.clock, .raw = .fromMilliseconds(existing_store_wait_ms) });
                maintenance_until = until;
                if (pastDeadline(io, until)) return error.Busy;
            } else maintenance_until = null;
        }
        io.sleep(.fromNanoseconds(lock_poll_ns), .awake) catch |err| return lockFailed(io, path, err);
    }
    return file;
}

fn lockHeld(io: std.Io, path: []const u8) error{ Unavailable, Canceled }!bool {
    const file = std.Io.Dir.createFileAbsolute(io, path, .{ .truncate = false, .read = true }) catch |err| return lockFailed(io, path, err);
    defer file.close(io);
    return !(file.tryLock(io, .exclusive) catch |err| return lockFailed(io, path, err));
}

fn isPresent(io: std.Io, path: []const u8) std.Io.Dir.AccessError!bool {
    const denied = builtin.is_test and test_hooks.access_denied_suffix != null and std.mem.endsWith(u8, path, test_hooks.access_denied_suffix.?);
    const access: std.Io.Dir.AccessError!void = if (denied) error.AccessDenied else std.Io.Dir.accessAbsolute(io, path, .{});
    access catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    return true;
}

fn presentOr(io: std.Io, path: []const u8, fallback: bool) bool {
    return isPresent(io, path) catch |err| {
        keepCancel(io, err);
        return fallback;
    };
}

pub fn exists(io: std.Io, path: []const u8) bool {
    return presentOr(io, path, false);
}

pub fn keepCancel(io: std.Io, err: anyerror) void {
    if (err == error.Canceled) io.recancel();
}

fn hasSharedIndex(io: std.Io, git_dir: []const u8) Allocator.Error!bool {
    var dir = std.Io.Dir.openDirAbsolute(io, git_dir, .{ .iterate = true }) catch |err| {
        keepCancel(io, err);
        return true;
    };
    defer dir.close(io);
    var entries = dir.iterate();
    while (entries.next(io) catch |err| {
        keepCancel(io, err);
        return true;
    }) |entry| {
        if (std.mem.startsWith(u8, entry.name, "sharedindex.")) return true;
    }
    return false;
}

fn ensureStore(
    arena: Allocator,
    io: std.Io,
    ready: safe_git.StoreReady,
    store_dir: []const u8,
    git_dir: []const u8,
    common_dir: []const u8,
    format: safe_git.ObjectFormat,
    limits: safe_git.Limits,
    deadline: std.Io.Clock.Timestamp,
) Allocator.Error!?safe_git.Failure {
    const init_lock_path = try std.Io.Dir.path.join(arena, &.{ store_dir, "init.lock" });
    const init_lock = lockUntil(io, init_lock_path, deadline, limits.cancel) catch |err| return switch (err) {
        error.Busy => .timeout,
        error.Unavailable => .read_failed,
        error.Canceled => .cancelled,
    };
    defer init_lock.close(io);
    const alternates_line = try fmt_rt.allocPrint(arena, "{s}\n", .{try std.Io.Dir.path.join(arena, &.{ common_dir, "objects" })});
    const head = try std.Io.Dir.path.join(arena, &.{ git_dir, "HEAD" });
    if (isPresent(io, head) catch |err| return storeFailed(io, "store_check", head, err)) {
        const alternates = try std.Io.Dir.path.join(arena, &.{ git_dir, "objects", "info", "alternates" });
        if (!(isPresent(io, alternates) catch |err| return storeFailed(io, "store_check", alternates, err))) {
            writeAlternates(io, alternates, alternates_line) catch |err| return storeFailed(io, "store_alternates", alternates, err);
        }
        return null;
    }
    if (isPresent(io, git_dir) catch |err| return storeFailed(io, "store_check", git_dir, err)) {
        const aside = try arena.print("{s}.tmp-aside-{d}", .{ git_dir, io_mod.nanoTimestamp() });
        std.Io.Dir.renameAbsolute(git_dir, aside, io) catch |err| return storeFailed(io, "store_set_aside", git_dir, err);
        debug_trace.logf("workspace", "event=workspace_capture_store_set_aside path={s} aside={s} reason=no_head", .{ git_dir, aside });
    }
    removeTemporaryStores(io, store_dir);
    const temporary = try arena.print("{s}.tmp-{d}", .{ git_dir, io_mod.nanoTimestamp() });
    switch (safe_git.initStore(arena, ready, temporary, format, limits) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidArgument => return .spawn_failed,
    }) {
        .ok => {},
        .failed => |failure| return failure,
    }
    const info = try std.Io.Dir.path.join(arena, &.{ temporary, "objects", "info" });
    std.Io.Dir.cwd().createDirPath(io, info) catch |err| return storeFailed(io, "store_info", info, err);
    const alternates = try std.Io.Dir.path.join(arena, &.{ info, "alternates" });
    writeAlternates(io, alternates, alternates_line) catch |err| return storeFailed(io, "store_alternates", alternates, err);
    ensurePrivateDir(io, temporary) catch |err| return storeFailed(io, "store_private_dir", temporary, err);
    std.Io.Dir.renameAbsolute(temporary, git_dir, io) catch |err| return storeFailed(io, "store_rename", temporary, err);
    return null;
}

fn storeFailed(io: std.Io, step: []const u8, path: []const u8, err: anyerror) safe_git.Failure {
    if (err == error.Canceled) {
        io.recancel();
        return .cancelled;
    }
    logIoError(step, path, err);
    return .read_failed;
}

fn writeAlternates(io: std.Io, path: []const u8, line: []const u8) !void {
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = line, .flags = .{ .permissions = .fromMode(0o600) } });
}

fn removeTemporaryStores(io: std.Io, store_dir: []const u8) void {
    var dir = std.Io.Dir.openDirAbsolute(io, store_dir, .{ .iterate = true }) catch |err| {
        keepCancel(io, err);
        logIoError("temp_store_list", store_dir, err);
        return;
    };
    defer dir.close(io);
    var entries = dir.iterate();
    while (entries.next(io) catch |err| {
        keepCancel(io, err);
        logIoError("temp_store_list", store_dir, err);
        return;
    }) |entry| {
        if (entry.kind == .directory and std.mem.startsWith(u8, entry.name, "store.git.tmp-")) {
            if (dir.deleteTree(io, entry.name)) {
                debug_trace.logf("workspace", "event=workspace_capture_temp_store_removed store={s} name={s}", .{ store_dir, entry.name });
            } else |err| {
                keepCancel(io, err);
                debug_trace.logf("workspace", "event=workspace_capture_temp_store_remove_failed store={s} name={s} err={s}", .{ store_dir, entry.name, @errorName(err) });
            }
        }
    }
}

fn copyPreservingTime(arena: Allocator, io: std.Io, from: []const u8, to: []const u8) !void {
    var source = try io_mod.openExistingReadOnlyRegularFile(std.Io.Dir.cwd(), from, .follow);
    defer source.close(io);
    const stat = try source.stat(io);
    const bytes = try io_mod.readFileToEnd(arena, &source, max_index_bytes);
    const temporary = try fmt_rt.allocPrint(arena, "{s}.tmp", .{to});
    {
        var copy = try std.Io.Dir.createFileAbsolute(io, temporary, .{});
        defer copy.close(io);
        try copy.writeStreamingAll(io, bytes);
        try copy.setTimestamps(io, .{ .modify_timestamp = .{ .new = stat.mtime } });
    }
    try std.Io.Dir.renameAbsolute(temporary, to, io);
}

const max_index_bytes: usize = 1 << 30;

const Staged = safe_git.StagedEntry;

const Untracked = struct {
    files: []const []const u8,
    nested: []const []const u8,
};

const UntrackedListing = union(enum) {
    listed: Untracked,
    stopped,
    failed,
    cancelled,
};

fn listUntracked(
    arena: Allocator,
    scan_allocator: Allocator,
    ready: safe_git.Ready,
    facts: safe_git.RepositoryFacts,
    skip_folder: ?[]const u8,
    limits: safe_git.Limits,
    tracked: *const std.StringHashMapUnmanaged(Staged),
    outcome: *Outcome,
) Allocator.Error!UntrackedListing {
    const io = io_mod.getIo();
    const deadline = limits.deadline.?;
    if (pastDeadline(io, deadline)) return .stopped;
    if (skip_folder == null) if (try listWithIndexer(arena, scan_allocator, facts, deadline, limits.cancel, tracked)) |listing| {
        if (listing == .listed) outcome.listing = .indexer;
        return listing;
    };
    if (pastDeadline(io, deadline)) return .stopped;
    const listing = try listWithGit(arena, ready, facts.work_tree, skip_folder, limits);
    if (listing == .listed) outcome.listing = .git;
    return listing;
}

fn listWithIndexer(
    arena: Allocator,
    scan_allocator: Allocator,
    facts: safe_git.RepositoryFacts,
    deadline: std.Io.Clock.Timestamp,
    cancel: ?*const std.atomic.Value(bool),
    tracked: *const std.StringHashMapUnmanaged(Staged),
) Allocator.Error!?UntrackedListing {
    const io = io_mod.getIo();
    var folded: std.StringHashMapUnmanaged(void) = .empty;
    if (facts.ignore_case) {
        var it = tracked.keyIterator();
        while (it.next()) |path| try folded.put(arena, try std.ascii.allocLowerString(arena, path.*), {});
    }
    const remaining_ns = std.Io.Clock.Timestamp.now(io, deadline.clock).durationTo(deadline).raw.toNanoseconds();
    const stop_at_ns: i64 = @intCast(std.math.clamp(@as(i128, io_mod.nanoTimestamp()) + remaining_ns, std.math.minInt(i64), std.math.maxInt(i64)));
    var result = indexer.scan(scan_allocator, facts.work_tree, .{ .candidate_cap = max_listed_paths, .stop_at_ns = stop_at_ns }, cancel) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Canceled => {
            if (cancel) |flag| if (flag.load(.acquire)) return .cancelled;
            return .stopped;
        },
        error.RootUnavailable => return null,
    };
    defer result.deinit();
    if (pastDeadline(io, deadline)) return .stopped;
    const listing = result.tree;
    if (listing.incomplete or listing.cap_reached or listing.skipped_overlong > 0 or !listing.repository) return null;
    var files: std.ArrayList([]const u8) = .empty;
    var nested: std.ArrayList([]const u8) = .empty;
    for (listing.folders) |folder| {
        if (folder.boundary and !tracked.contains(folder.rel)) try nested.append(arena, try arena.dupe(u8, folder.rel));
    }
    for (listing.entries, 0..) |entry, i| {
        if (i % 4096 == 4095 and pastDeadline(io, deadline)) return .stopped;
        if (tracked.contains(entry.path)) continue;
        if (facts.precompose_unicode and !isAscii(entry.path)) return null;
        switch (entry.kind) {
            .file => {
                if (facts.ignore_case and folded.contains(try std.ascii.allocLowerString(arena, entry.path))) continue;
                try files.append(arena, try arena.dupe(u8, entry.path));
            },
            .directory => {},
        }
    }
    return .{ .listed = .{ .files = files.items, .nested = nested.items } };
}

fn listWithGit(arena: Allocator, ready: safe_git.Ready, work_tree: []const u8, skip_folder: ?[]const u8, limits: safe_git.Limits) Allocator.Error!UntrackedListing {
    const listing = switch (try safe_git.listRepository(arena, ready, work_tree, .untracked, skip_folder, limits)) {
        .ok => |stdout| stdout,
        .failed => |failure| return switch (failure) {
            .timeout => .stopped,
            .cancelled => .cancelled,
            else => .failed,
        },
    };
    var files: std.ArrayList([]const u8) = .empty;
    var nested: std.ArrayList([]const u8) = .empty;
    var records = std.mem.splitScalar(u8, listing, 0);
    while (records.next()) |record| {
        if (record.len == 0) continue;
        if (record[record.len - 1] == '/') {
            try nested.append(arena, record[0 .. record.len - 1]);
        } else {
            try files.append(arena, record);
        }
    }
    return .{ .listed = .{ .files = files.items, .nested = nested.items } };
}

fn isAscii(text: []const u8) bool {
    for (text) |c| if (c >= 0x80) return false;
    return true;
}

const max_listed_paths: usize = 1_000_000;

const Found = struct {
    present: bool,
    bytes: u64 = 0,
    kind: @FieldType(policy.Candidate, "kind") = .file,
};

const not_on_disk: Found = .{ .present = false };

const Disk = struct {
    arena: Allocator,
    io: std.Io,
    work_tree: []const u8,
    parents: std.StringHashMapUnmanaged(bool) = .empty,

    fn lstat(self: *Disk, path: []const u8) (Allocator.Error || error{ Unreadable, Canceled })!Found {
        var end: usize = 0;
        while (std.mem.findScalarPos(u8, path, end, '/')) |slash| : (end = slash + 1) {
            const parent = path[0..slash];
            const real = self.parents.get(parent) orelse blk: {
                const found = try self.statOne(parent);
                const is_dir = found.present and found.kind == .gitlink;
                try self.parents.put(self.arena, parent, is_dir);
                break :blk is_dir;
            };
            if (!real) return not_on_disk;
        }
        return self.statOne(path);
    }

    fn statOne(self: *Disk, path: []const u8) (Allocator.Error || error{ Unreadable, Canceled })!Found {
        const absolute = try std.Io.Dir.path.join(self.arena, &.{ self.work_tree, path });
        const stat = std.Io.Dir.cwd().statFile(self.io, absolute, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => return not_on_disk,
            error.Canceled => {
                self.io.recancel();
                return error.Canceled;
            },
            else => {
                logIoError("stat", absolute, err);
                return error.Unreadable;
            },
        };
        return switch (stat.kind) {
            .sym_link => .{ .present = true, .bytes = stat.size, .kind = .symlink },
            .file => .{ .present = true, .bytes = stat.size, .kind = .file },
            .directory => .{ .present = true, .kind = .gitlink },
            else => not_on_disk,
        };
    }

    fn holdsPrivateKey(self: *Disk, path: []const u8) (Allocator.Error || error{Canceled})!bool {
        const absolute = try std.Io.Dir.path.join(self.arena, &.{ self.work_tree, path });
        var file = io_mod.openExistingReadOnlyRegularFile(std.Io.Dir.cwd(), absolute, .no_follow) catch |err| switch (err) {
            error.Canceled => {
                self.io.recancel();
                return error.Canceled;
            },
            else => return false,
        };
        defer file.close(self.io);
        var buf: [4096]u8 = undefined;
        const n = file.readPositionalAll(self.io, &buf, 0) catch |err| switch (err) {
            error.Canceled => {
                self.io.recancel();
                return error.Canceled;
            },
            else => return false,
        };
        return std.mem.find(u8, buf[0..n], "PRIVATE KEY-----") != null;
    }
};

fn storeDir(arena: Allocator, profile_root: []const u8, common_dir: []const u8) Allocator.Error![]const u8 {
    return std.Io.Dir.path.join(arena, &.{ profile_root, "captures", try pathKey(arena, common_dir) });
}

pub fn storeGitDir(arena: Allocator, store_dir: []const u8) Allocator.Error![]const u8 {
    return std.Io.Dir.path.join(arena, &.{ store_dir, "store.git" });
}

fn worktreeDir(arena: Allocator, store_dir: []const u8, worktree: []const u8) Allocator.Error![]const u8 {
    return std.Io.Dir.path.join(arena, &.{ store_dir, "worktrees", try pathKey(arena, worktree) });
}

fn pathKey(arena: Allocator, path: []const u8) Allocator.Error![]const u8 {
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(path, &digest, .{});
    return fmt_rt.allocPrint(arena, "{x}", .{digest[0..16]});
}

pub const CopyRequest = struct {
    profile_root: []const u8,
    from_session_id: []const u8,
    to_session_id: []const u8,
    deadline: std.Io.Clock.Timestamp,
};

pub const CopyResult = struct {
    copied: usize = 0,
    existing: usize = 0,
    conflicting: usize = 0,
    failed_refs: usize = 0,
    failed_stores: usize = 0,
};

pub const CopyError = Allocator.Error || error{InvalidRequest};

pub fn copySessionRefs(arena: Allocator, request: CopyRequest) CopyError!CopyResult {
    if (!session_adapter.validSessionId(request.from_session_id) or !session_adapter.validSessionId(request.to_session_id) or
        std.mem.eql(u8, request.from_session_id, request.to_session_id) or
        !std.Io.Dir.path.isAbsolute(request.profile_root)) return error.InvalidRequest;
    const io = io_mod.getIo();
    var result: CopyResult = .{};
    const stores = try listStoreDirs(arena, io, try std.Io.Dir.path.join(arena, &.{ request.profile_root, "captures" }));
    if (stores.len == 0) return result;
    const limits: safe_git.Limits = .{ .deadline = request.deadline };
    const ready = switch (try safe_git.prepareStore(arena, limits)) {
        .ready => |value| value,
        .refused => {
            result.failed_stores = stores.len;
            return result;
        },
    };
    const from_prefix = try fmt_rt.allocPrint(arena, "refs/fx/sessions/{s}/", .{try sessionKey(arena, request.from_session_id)});
    const to_key = try sessionKey(arena, request.to_session_id);
    for (stores) |store_dir| {
        if (!try copyStoreRefs(arena, io, ready, store_dir, from_prefix, to_key, request.deadline, &result)) result.failed_stores += 1;
    }
    return result;
}

fn copyStoreRefs(
    arena: Allocator,
    io: std.Io,
    ready: safe_git.StoreReady,
    store_dir: []const u8,
    from_prefix: []const u8,
    to_key: []const u8,
    deadline: std.Io.Clock.Timestamp,
    result: *CopyResult,
) Allocator.Error!bool {
    const lock = lockUntil(io, try initLockPath(arena, store_dir), deadline, null) catch return false;
    defer lock.close(io);
    const limits: safe_git.Limits = .{ .deadline = deadline };
    const store = try refStore(arena, store_dir);
    const listing = switch (try storeOutput(arena, ready, store, .list_refs, limits)) {
        .ok => |stdout| stdout,
        .failed => return false,
    };
    const Source = struct { worktree: []const u8, oid: []const u8 };
    var sources: std.ArrayList(Source) = .empty;
    var existing: collections.StringArrayMap([]const u8) = .empty;
    var lines = std.mem.splitScalar(u8, listing, '\n');
    while (lines.next()) |line| {
        const parsed = parseRefLine(line) orelse continue;
        if (std.mem.startsWith(u8, parsed.name, from_prefix)) {
            try sources.append(arena, .{ .worktree = parsed.worktree, .oid = parsed.oid });
        } else {
            try existing.put(arena, parsed.name, parsed.oid);
        }
    }
    for (sources.items) |source| {
        const target = try fmt_rt.allocPrint(arena, "refs/fx/sessions/{s}/{s}", .{ to_key, source.worktree });
        if (existing.get(target)) |oid| {
            if (std.mem.eql(u8, oid, source.oid)) result.existing += 1 else result.conflicting += 1;
            continue;
        }
        switch (try storeOutput(arena, ready, store, .{ .update_ref = .{ .ref = target, .new = source.oid, .old = null } }, limits)) {
            .ok => result.copied += 1,
            .failed => |failure| {
                result.failed_refs += 1;
                debug_trace.logf("workspace", "event=workspace_capture_ref_copy_failed store={s} ref={s} failure={s}", .{ store_dir, target, @tagName(failure) });
            },
        }
    }
    return true;
}

pub fn refStore(arena: Allocator, store_dir: []const u8) Allocator.Error!safe_git.Store {
    return .{
        .git_dir = try storeGitDir(arena, store_dir),
        .index_file = try std.Io.Dir.path.join(arena, &.{ store_dir, "refs.index" }),
        .work_tree = store_dir,
        .scratch_dir = store_dir,
    };
}

pub fn listStoreDirs(arena: Allocator, io: std.Io, captures: []const u8) Allocator.Error![]const []const u8 {
    var stores: std.ArrayList([]const u8) = .empty;
    var dir = std.Io.Dir.openDirAbsolute(io, captures, .{ .iterate = true }) catch |err| {
        keepCancel(io, err);
        return stores.items;
    };
    defer dir.close(io);
    var entries = dir.iterate();
    while (entries.next(io) catch |err| blk: {
        keepCancel(io, err);
        break :blk null;
    }) |entry| {
        if (entry.kind != .directory or entry.name.len != 32) continue;
        const store_dir = try std.Io.Dir.path.join(arena, &.{ captures, entry.name });
        if (exists(io, try std.Io.Dir.path.join(arena, &.{ store_dir, "store.git", "HEAD" }))) try stores.append(arena, store_dir);
    }
    sort_utils.sort([]const u8, stores.items, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lessThan);
    return stores.items;
}

pub fn initLockPath(arena: Allocator, store_dir: []const u8) Allocator.Error![]const u8 {
    return std.Io.Dir.path.join(arena, &.{ store_dir, "init.lock" });
}

pub fn worktreesDir(arena: Allocator, store_dir: []const u8) Allocator.Error![]const u8 {
    return std.Io.Dir.path.join(arena, &.{ store_dir, "worktrees" });
}

pub const worktree_lock_name = "lock";
pub const worktree_index_name = "index";
const worktree_progress_name = "index.progress";

const testing = std.testing;

const test_git = "/usr/bin/git";
const test_unix_seconds: i64 = 1_700_000_000;
const test_deadline_ms: i64 = 20_000;
const fixture_identity = [_][]const u8{ "-c", "user.name=fixture", "-c", "user.email=fixture@example.invalid" };
const oracle_overrides = [_][]const u8{ "-c", "core.fsmonitor=false", "-c", "core.hooksPath=/dev/null" };

const EnvPair = struct { []const u8, []const u8 };

const TestRepos = struct {
    arena: Allocator,
    root: []const u8,
    home: []const u8,
    profile: []const u8,
    global_config: []const u8,
    sentinel: []const u8,
    sentinel_log: []const u8,
    env: *std.process.Environ.Map,

    fn init(arena: Allocator, dir: std.Io.Dir) !TestRepos {
        if (builtin.target.os.tag == .windows) return error.SkipZigTest;
        std.Io.Dir.accessAbsolute(testing.io, test_git, .{}) catch return error.SkipZigTest;
        switch (try safe_git.prepareStore(arena, .{})) {
            .ready => {},
            .refused => return error.SkipZigTest,
        }
        const root = try io_mod.dirRealpathAlloc(arena, dir, ".");
        const home = try std.Io.Dir.path.join(arena, &.{ root, "home" });
        const env = try arena.create(std.process.Environ.Map);
        env.* = std.process.Environ.Map.init(arena);
        const self: TestRepos = .{
            .arena = arena,
            .root = root,
            .home = home,
            .profile = try std.Io.Dir.path.join(arena, &.{ root, "profile" }),
            .global_config = try std.Io.Dir.path.join(arena, &.{ home, ".gitconfig" }),
            .sentinel = try std.Io.Dir.path.join(arena, &.{ root, "sentinel.sh" }),
            .sentinel_log = try std.Io.Dir.path.join(arena, &.{ root, "sentinel.log" }),
            .env = env,
        };
        try std.Io.Dir.cwd().createDirPath(testing.io, home);
        try std.Io.Dir.cwd().createDirPath(testing.io, self.profile);
        try writeAbsolute(self.global_config, "[init]\n\tdefaultBranch = main\n[protocol \"file\"]\n\tallow = always\n");
        try env.put("HOME", home);
        try env.put("XDG_CONFIG_HOME", try std.Io.Dir.path.join(arena, &.{ home, ".config" }));
        try env.put("GIT_CONFIG_GLOBAL", self.global_config);
        try env.put("GIT_CONFIG_NOSYSTEM", "1");
        if (!try self.fixtureGitSupported()) return error.SkipZigTest;
        io_mod.setEnvironMap(env);
        return self;
    }

    fn deinit(self: TestRepos) void {
        _ = self;
        io_mod.resetEnvironForTest();
    }

    fn fixtureGitSupported(self: TestRepos) !bool {
        const result = try self.run(self.root, &.{ test_git, "--version" }, &.{});
        switch (result.term) {
            .exited => |code| if (code != 0) return false,
            else => return false,
        }
        const prefix = "git version ";
        if (!std.mem.startsWith(u8, result.stdout, prefix)) return false;
        var parts = std.mem.splitScalar(u8, std.mem.trimEnd(u8, result.stdout[prefix.len..], "\n"), '.');
        const major = std.fmt.parseInt(u32, parts.next() orelse return false, 10) catch return false;
        const minor_text = parts.next() orelse return false;
        var end: usize = 0;
        while (end < minor_text.len and std.ascii.isDigit(minor_text[end])) end += 1;
        const minor = std.fmt.parseInt(u32, minor_text[0..end], 10) catch return false;
        return major > 2 or (major == 2 and minor >= 32);
    }

    fn path(self: TestRepos, sub_path: []const u8) ![]const u8 {
        return std.Io.Dir.path.join(self.arena, &.{ self.root, sub_path });
    }

    fn writeAbsolute(absolute: []const u8, data: []const u8) !void {
        if (std.Io.Dir.path.dirname(absolute)) |parent| try std.Io.Dir.cwd().createDirPath(testing.io, parent);
        try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = absolute, .data = data });
    }

    fn write(self: TestRepos, sub_path: []const u8, data: []const u8) !void {
        try writeAbsolute(try self.path(sub_path), data);
    }

    fn append(self: TestRepos, sub_path: []const u8, data: []const u8) !void {
        const old = self.read(sub_path) catch |err| switch (err) {
            error.FileNotFound => "",
            else => return err,
        };
        try self.write(sub_path, try std.mem.concat(self.arena, u8, &.{ old, data }));
    }

    fn read(self: TestRepos, sub_path: []const u8) ![]const u8 {
        return readAbsolute(self.arena, try self.path(sub_path));
    }

    fn readAbsolute(arena: Allocator, absolute: []const u8) ![]const u8 {
        return std.Io.Dir.cwd().readFileAlloc(testing.io, absolute, arena, .limited(64 * 1024 * 1024));
    }

    fn chmod(self: TestRepos, sub_path: []const u8, mode: std.posix.mode_t) !void {
        try std.Io.Dir.cwd().setFilePermissions(testing.io, try self.path(sub_path), .fromMode(mode), .{});
    }

    fn remove(self: TestRepos, sub_path: []const u8) !void {
        try std.Io.Dir.deleteFileAbsolute(testing.io, try self.path(sub_path));
    }

    fn rename(self: TestRepos, old: []const u8, new: []const u8) !void {
        try std.Io.Dir.renameAbsolute(try self.path(old), try self.path(new), testing.io);
    }

    fn symlink(self: TestRepos, target: []const u8, sub_path: []const u8) !void {
        try std.Io.Dir.cwd().symLink(testing.io, target, try self.path(sub_path), .{});
    }

    fn exists(self: TestRepos, sub_path: []const u8) !bool {
        return existsAbsolute(try self.path(sub_path));
    }

    fn existsAbsolute(absolute: []const u8) !bool {
        _ = std.Io.Dir.cwd().statFile(testing.io, absolute, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => return false,
            else => return err,
        };
        return true;
    }

    fn deleteIfPresent(absolute: []const u8) !void {
        std.Io.Dir.deleteFileAbsolute(testing.io, absolute) catch |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        };
    }

    fn setModified(self: TestRepos, sub_path: []const u8, unix_seconds: i64) !void {
        const at: std.Io.Timestamp = .{ .nanoseconds = @as(i96, unix_seconds) * std.time.ns_per_s };
        try std.Io.Dir.cwd().setTimestamps(testing.io, try self.path(sub_path), .{ .access_timestamp = .{ .new = at }, .modify_timestamp = .{ .new = at } });
    }

    fn copyKeepingTime(self: TestRepos, source: []const u8, dest: []const u8) !void {
        try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = dest, .data = try readAbsolute(self.arena, source) });
        const stat = try std.Io.Dir.cwd().statFile(testing.io, source, .{});
        try std.Io.Dir.cwd().setTimestamps(testing.io, dest, .{ .access_timestamp = .init(stat.atime), .modify_timestamp = .{ .new = stat.mtime } });
    }

    fn randomBytes(self: TestRepos, len: usize, seed: u64) ![]const u8 {
        const bytes = try self.arena.alloc(u8, len);
        var prng = std.Random.DefaultPrng.init(seed);
        prng.random().bytes(bytes);
        return bytes;
    }

    fn run(self: TestRepos, cwd: []const u8, argv: []const []const u8, extra: []const EnvPair) !std.process.RunResult {
        var env = std.process.Environ.Map.init(self.arena);
        try env.put("PATH", "/usr/bin:/bin");
        try env.put("LC_ALL", "C");
        try env.put("GIT_TERMINAL_PROMPT", "0");
        try env.put("GIT_CEILING_DIRECTORIES", self.root);
        var keys = self.env.iterator();
        while (keys.next()) |entry| try env.put(entry.key_ptr.*, entry.value_ptr.*);
        for (extra) |pair| try env.put(pair[0], pair[1]);
        return std.process.run(self.arena, testing.io, .{
            .argv = argv,
            .cwd = .{ .path = cwd },
            .environ_map = &env,
            .stdout_limit = .limited(16 * 1024 * 1024),
            .stderr_limit = .limited(1024 * 1024),
        });
    }

    fn gitArgv(self: TestRepos, args: []const []const u8) ![]const []const u8 {
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.append(self.arena, test_git);
        try argv.appendSlice(self.arena, args);
        return argv.items;
    }

    fn gitEnv(self: TestRepos, cwd: []const u8, args: []const []const u8, extra: []const EnvPair) ![]const u8 {
        const result = try self.run(cwd, try self.gitArgv(args), extra);
        switch (result.term) {
            .exited => |code| if (code == 0) return std.mem.trimEnd(u8, result.stdout, "\n"),
            else => {},
        }
        std.debug.print("fixture git", .{});
        for (args) |arg| std.debug.print(" {s}", .{arg});
        std.debug.print(" failed in {s}: {s}\n", .{ cwd, result.stderr });
        return error.FixtureGitFailed;
    }

    fn git(self: TestRepos, cwd: []const u8, args: []const []const u8) ![]const u8 {
        return self.gitEnv(cwd, args, &.{});
    }

    fn gitIn(self: TestRepos, sub_path: []const u8, args: []const []const u8) ![]const u8 {
        return self.git(try self.path(sub_path), args);
    }

    fn commit(self: TestRepos, sub_path: []const u8, message: []const u8) !void {
        _ = try self.gitIn(sub_path, &(fixture_identity ++ [_][]const u8{ "commit", "-q", "-m", message }));
    }

    fn commitAll(self: TestRepos, sub_path: []const u8, message: []const u8) !void {
        _ = try self.gitIn(sub_path, &(fixture_identity ++ [_][]const u8{ "commit", "-q", "-am", message }));
    }

    fn initRepo(self: TestRepos, sub_path: []const u8) !void {
        try std.Io.Dir.cwd().createDirPath(testing.io, try self.path(sub_path));
        _ = try self.gitIn(sub_path, &.{ "init", "-q", "-b", "main" });
    }

    fn repository(self: TestRepos, sub_path: []const u8) !Repository {
        const out = try self.gitIn(sub_path, &.{ "rev-parse", "--path-format=absolute", "--show-toplevel", "--git-dir", "--git-common-dir" });
        var lines = std.mem.splitScalar(u8, out, '\n');
        return .{
            .work_tree = lines.next() orelse return error.FixtureGitFailed,
            .git_dir = lines.next() orelse return error.FixtureGitFailed,
            .common_dir = lines.next() orelse return error.FixtureGitFailed,
        };
    }

    fn request(self: TestRepos, repo: Repository, session_id: []const u8, limits: policy.Limits) Request {
        return .{
            .profile_root = self.profile,
            .path = repo.work_tree,
            .session_id = session_id,
            .phase = .start,
            .unix_seconds = test_unix_seconds,
            .deadline = .fromNow(testing.io, .{ .clock = .awake, .raw = .fromMilliseconds(test_deadline_ms) }),
            .limits = limits,
            .scan_allocator = testing.allocator,
        };
    }

    fn captureRepo(self: TestRepos, repo: Repository, session_id: []const u8) !Outcome {
        return capture(self.arena, self.request(repo, session_id, .{}));
    }

    fn sessionRef(self: TestRepos, repo: Repository, session_id: []const u8) ![]const u8 {
        return sessionRefName(self.arena, session_id, try worktreeIdentity(self.arena, repo));
    }

    fn store(self: TestRepos, repo: Repository) ![]const u8 {
        return storeGitDir(self.arena, try storeDir(self.arena, self.profile, repo.common_dir));
    }

    fn storeGit(self: TestRepos, repo: Repository, args: []const []const u8) ![]const u8 {
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(self.arena, &.{ "--git-dir", try self.store(repo) });
        try argv.appendSlice(self.arena, args);
        return self.git(self.root, argv.items);
    }

    fn storedFile(self: TestRepos, repo: Repository, tree: []const u8, file: []const u8) ![]const u8 {
        return self.storeGit(repo, &.{ "cat-file", "blob", try self.arena.print("{s}:{s}", .{ tree, file }) });
    }

    fn treeHas(self: TestRepos, repo: Repository, tree: []const u8, file: []const u8) !bool {
        return (try self.storeGit(repo, &.{ "ls-tree", "--name-only", tree, "--", file })).len != 0;
    }

    fn storeRef(self: TestRepos, repo: Repository, ref: []const u8) !?[]const u8 {
        const store_dir = try self.store(repo);
        if (!try existsAbsolute(store_dir)) return null;
        const result = try self.run(self.root, try self.gitArgv(&.{ "--git-dir", store_dir, "rev-parse", "-q", "--verify", ref }), &.{});
        return switch (result.term) {
            .exited => |code| if (code == 0) std.mem.trimEnd(u8, result.stdout, "\n") else null,
            else => null,
        };
    }

    fn storeRefs(self: TestRepos, repo: Repository) ![]const u8 {
        if (!try existsAbsolute(try self.store(repo))) return "";
        return self.storeGit(repo, &.{ "for-each-ref", "--format=%(refname) %(objectname)" });
    }

    fn storeAlone(self: TestRepos, repo: Repository, args: []const []const u8) ![]const u8 {
        const alternates = try std.Io.Dir.path.join(self.arena, &.{ try self.store(repo), "objects", "info", "alternates" });
        const aside = try self.path("alternates.aside");
        try std.Io.Dir.renameAbsolute(alternates, aside, testing.io);
        defer std.Io.Dir.renameAbsolute(aside, alternates, testing.io) catch {};
        return self.storeGit(repo, args);
    }

    fn userHas(self: TestRepos, repo: Repository, oid: []const u8) !bool {
        return self.succeeds(repo.work_tree, &.{ "cat-file", "-e", oid });
    }

    fn storeAloneHas(self: TestRepos, repo: Repository, oid: []const u8) !bool {
        const alternates = try std.Io.Dir.path.join(self.arena, &.{ try self.store(repo), "objects", "info", "alternates" });
        const aside = try self.path("alternates.aside");
        try std.Io.Dir.renameAbsolute(alternates, aside, testing.io);
        defer std.Io.Dir.renameAbsolute(aside, alternates, testing.io) catch {};
        return self.succeeds(self.root, &.{ "--git-dir", try self.store(repo), "cat-file", "-e", oid });
    }

    fn succeeds(self: TestRepos, cwd: []const u8, args: []const []const u8) !bool {
        const result = try self.run(cwd, try self.gitArgv(args), &.{});
        return switch (result.term) {
            .exited => |code| code == 0,
            else => false,
        };
    }

    fn expectSelfSufficient(self: TestRepos, repo: Repository, tree: []const u8, file: []const u8, content: []const u8) !void {
        _ = try self.storeAlone(repo, &.{ "fsck", "--connectivity-only", "--no-dangling", "--no-progress" });
        try testing.expectEqualStrings(std.mem.trimEnd(u8, content, "\n"), try self.storeAlone(repo, &.{ "cat-file", "blob", try self.arena.print("{s}:{s}", .{ tree, file }) }));
    }

    fn pruneUser(self: TestRepos, sub_path: []const u8) !void {
        _ = try self.gitIn(sub_path, &.{ "reflog", "expire", "--expire=now", "--all" });
        _ = try self.gitIn(sub_path, &.{ "gc", "-q", "--prune=now" });
        _ = try self.gitIn(sub_path, &.{ "prune", "--expire=now" });
    }

    fn expectedTree(self: TestRepos, repo: Repository, excluded: []const []const u8) ![]const u8 {
        const index_file = try self.path("oracle.index");
        try deleteIfPresent(index_file);
        const user_index = try std.Io.Dir.path.join(self.arena, &.{ repo.git_dir, "index" });
        if (try existsAbsolute(user_index)) try self.copyKeepingTime(user_index, index_file);
        const objects = try self.path("oracle-objects");
        try std.Io.Dir.cwd().deleteTree(testing.io, objects);
        try std.Io.Dir.cwd().createDirPath(testing.io, objects);
        const env = [_]EnvPair{
            .{ "GIT_INDEX_FILE", index_file },
            .{ "GIT_OBJECT_DIRECTORY", objects },
            .{ "GIT_ALTERNATE_OBJECT_DIRECTORIES", try std.Io.Dir.path.join(self.arena, &.{ repo.common_dir, "objects" }) },
        };
        _ = try self.gitEnv(repo.work_tree, &(oracle_overrides ++ [_][]const u8{ "add", "-A" }), &env);
        for (excluded) |excluded_path| {
            _ = try self.gitEnv(repo.work_tree, &(oracle_overrides ++ [_][]const u8{ "rm", "-q", "--cached", "--ignore-unmatch", "--", excluded_path }), &env);
        }
        return self.gitEnv(repo.work_tree, &(oracle_overrides ++ [_][]const u8{"write-tree"}), &env);
    }

    fn userState(self: TestRepos, repo: Repository) ![]const u8 {
        const no_locks = [_]EnvPair{.{ "GIT_OPTIONAL_LOCKS", "0" }};
        var out: std.Io.Writer.Allocating = .init(self.arena);
        const w = &out.writer;
        try w.print("status:\n{s}\n", .{try self.gitEnv(repo.work_tree, &(oracle_overrides ++ [_][]const u8{ "status", "--porcelain=v1", "-uall" }), &no_locks)});
        try w.print("index:\n{s}\n", .{try self.gitEnv(repo.work_tree, &(oracle_overrides ++ [_][]const u8{ "ls-files", "-s", "-v" }), &no_locks)});
        try w.print("refs:\n{s}\n", .{try self.gitEnv(repo.work_tree, &.{ "for-each-ref", "--format=%(refname) %(objectname)" }, &no_locks)});
        for ([_][]const u8{ "index", "HEAD" }) |name| {
            const file = try std.Io.Dir.path.join(self.arena, &.{ repo.git_dir, name });
            if (!try existsAbsolute(file)) {
                try w.print("{s}: none\n", .{name});
                continue;
            }
            var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(try readAbsolute(self.arena, file), &digest, .{});
            const stat = try std.Io.Dir.cwd().statFile(testing.io, file, .{});
            try w.print("{s}: {x} {d}\n", .{ name, digest, stat.mtime.nanoseconds });
        }
        const config = try std.Io.Dir.path.join(self.arena, &.{ repo.common_dir, "config" });
        try w.print("config:\n{s}\n", .{try readAbsolute(self.arena, config)});
        return out.written();
    }

    fn expectRestores(self: TestRepos, repo: Repository, tree: []const u8, paths: []const []const u8) !void {
        const out = try self.path("restore");
        try std.Io.Dir.cwd().deleteTree(testing.io, out);
        try std.Io.Dir.cwd().createDirPath(testing.io, out);
        const index_file = try self.path("restore.index");
        try deleteIfPresent(index_file);
        const env = [_]EnvPair{.{ "GIT_INDEX_FILE", index_file }};
        const store_dir = try self.store(repo);
        _ = try self.gitEnv(self.root, &.{ "--git-dir", store_dir, "--work-tree", out, "read-tree", tree }, &env);
        _ = try self.gitEnv(self.root, &.{ "--git-dir", store_dir, "--work-tree", out, "checkout-index", "-a", "-f" }, &env);
        for (paths) |rel| {
            const source = try std.Io.Dir.path.join(self.arena, &.{ repo.work_tree, rel });
            const restored = try std.Io.Dir.path.join(self.arena, &.{ out, rel });
            const source_stat = try std.Io.Dir.cwd().statFile(testing.io, source, .{ .follow_symlinks = false });
            const restored_stat = std.Io.Dir.cwd().statFile(testing.io, restored, .{ .follow_symlinks = false }) catch |err| {
                std.debug.print("restore is missing {s}\n", .{rel});
                return err;
            };
            try testing.expectEqual(source_stat.kind, restored_stat.kind);
            if (source_stat.kind == .sym_link) {
                var source_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
                var restored_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
                const source_len = try std.Io.Dir.cwd().readLink(testing.io, source, &source_buf);
                const restored_len = try std.Io.Dir.cwd().readLink(testing.io, restored, &restored_buf);
                try testing.expectEqualStrings(source_buf[0..source_len], restored_buf[0..restored_len]);
                continue;
            }
            try testing.expectEqualSlices(u8, try readAbsolute(self.arena, source), try readAbsolute(self.arena, restored));
            try testing.expectEqual(source_stat.permissions.toMode() & 0o100, restored_stat.permissions.toMode() & 0o100);
        }
    }

    fn sentinelRuns(self: TestRepos) !usize {
        const data = readAbsolute(self.arena, self.sentinel_log) catch |err| switch (err) {
            error.FileNotFound => return 0,
            else => return err,
        };
        try std.Io.Dir.deleteFileAbsolute(testing.io, self.sentinel_log);
        return std.mem.count(u8, data, "ran\n");
    }

    fn in(self: TestRepos, repo_name: []const u8, rel: []const u8) ![]const u8 {
        return std.Io.Dir.path.join(self.arena, &.{ repo_name, rel });
    }

    fn makeShapes(self: TestRepos, name: []const u8) !void {
        try self.initRepo(name);
        const files = [_]EnvPair{
            .{ "a.txt", "one\n" },
            .{ "dir/b.txt", "b\n" },
            .{ "space name.txt", "space\n" },
            .{ "\xc3\xb1and\xc3\xba.txt", "unicode\n" },
            .{ "nested/.gitignore", "tmp/\n" },
            .{ "nested/c.txt", "c\n" },
            .{ "todelete.txt", "delete me\n" },
            .{ "torename.txt", "rename me\n" },
            .{ ".gitignore", "*.log\n" },
            .{ "keep.log", "tracked but ignored\n" },
            .{ "exec.sh", "#!/bin/sh\necho hi\n" },
        };
        for (files) |file| try self.write(try self.in(name, file[0]), file[1]);
        try self.chmod(try self.in(name, "exec.sh"), 0o755);
        try self.symlink("a.txt", try self.in(name, "link"));
        try self.write(try self.in(name, "bin.dat"), try self.randomBytes(4096, 1));
        _ = try self.gitIn(name, &.{ "add", "-A" });
        _ = try self.gitIn(name, &.{ "add", "-f", "keep.log" });
        try self.commit(name, "base");
    }

    fn dirtyShapes(self: TestRepos, name: []const u8) !void {
        try self.append(try self.in(name, "a.txt"), "two\n");
        try self.append(try self.in(name, "dir/b.txt"), "staged\n");
        _ = try self.gitIn(name, &.{ "add", "dir/b.txt" });
        try self.append(try self.in(name, "dir/b.txt"), "unstaged\n");
        try self.chmod(try self.in(name, "exec.sh"), 0o644);
        try self.remove(try self.in(name, "todelete.txt"));
        try self.rename(try self.in(name, "torename.txt"), try self.in(name, "renamed.txt"));
        try self.remove(try self.in(name, "link"));
        try self.symlink("dir/b.txt", try self.in(name, "link"));
        try self.write(try self.in(name, "new.txt"), "new\n");
        try self.write(try self.in(name, "newdir/x.txt"), "x\n");
        try self.write(try self.in(name, "new.bin"), try self.randomBytes(1000, 2));
        try self.write(try self.in(name, "debug.log"), "ignored\n");
        try self.write(try self.in(name, "nested/tmp/t.txt"), "t\n");
        try self.write(try self.in(name, "local.txt"), "local\n");
        try self.append(try self.in(name, ".git/info/exclude"), "local.txt\n");
        try self.write(try self.in(name, ".env"), "SECRET=1\n");
        try self.write(try self.in(name, "big.bin"), try self.randomBytes(100 * 1024, 3));
        try self.append(try self.in(name, "keep.log"), "more tracked-ignored\n");
    }

    fn makeTwoWorktrees(self: TestRepos) !void {
        try self.initRepo("wt-main");
        try self.write("wt-main/in/a", "i\n");
        try self.write("wt-main/out/b", "main\n");
        _ = try self.gitIn("wt-main", &.{ "add", "-A" });
        try self.commit("wt-main", "base");
        _ = try self.gitIn("wt-main", &.{ "worktree", "add", "-q", "-b", "side", try self.path("wt-side") });
        try self.write("wt-side/out/b", "side\n");
        try self.commitAll("wt-side", "side");
        _ = try self.gitIn("wt-side", &.{ "sparse-checkout", "set", "--cone", "in" });
        _ = try self.gitIn("wt-main", &.{ "sparse-checkout", "set", "--cone", "in" });
    }
};

const shapes_limits: policy.Limits = .{ .untracked_file_bytes = 64 * 1024 };
const shapes_excluded = [_][]const u8{ ".env", "big.bin" };
const shapes_restored = [_][]const u8{
    "a.txt",       "dir/b.txt", "exec.sh", "link",         "bin.dat",  "space name.txt", "\xc3\xb1and\xc3\xba.txt",
    "renamed.txt", "new.txt",   "new.bin", "newdir/x.txt", "keep.log", "nested/c.txt",   "nested/.gitignore",
};

fn printOutcome(outcome: Outcome) void {
    std.debug.print("capture outcome: status={s} reason={s} tree={s}\n", .{
        @tagName(outcome.status),
        if (outcome.reason) |reason| @tagName(reason) else "none",
        outcome.tree orelse "none",
    });
}

fn expectStored(outcome: Outcome) ![]const u8 {
    switch (outcome.status) {
        .complete, .partial => {},
        .failed, .unavailable => {
            printOutcome(outcome);
            return error.TestExpectedStoredCapture;
        },
    }
    const tree = outcome.tree orelse return error.TestExpectedTree;
    if (outcome.commit == null) return error.TestExpectedCommit;
    if (outcome.status == .partial and outcome.reason == null) return error.TestExpectedReason;
    return tree;
}

fn expectComplete(outcome: Outcome) ![]const u8 {
    const tree = try expectStored(outcome);
    if (outcome.status != .complete) printOutcome(outcome);
    try testing.expectEqual(Status.complete, outcome.status);
    try testing.expect(outcome.reason == null);
    return tree;
}

fn expectNotStored(outcome: Outcome) !void {
    if (outcome.status == .complete or outcome.status == .partial) {
        printOutcome(outcome);
        return error.TestExpectedNoCapture;
    }
    try testing.expect(outcome.reason != null);
    try testing.expect(outcome.tree == null);
    try testing.expect(outcome.commit == null);
}

fn exclusionReason(outcome: Outcome, path: []const u8) ?ExclusionReason {
    for (outcome.excluded) |entry| {
        if (std.mem.eql(u8, entry.path, path)) return entry.reason;
    }
    return null;
}

fn expectExcluded(outcome: Outcome, path: []const u8, reason: ExclusionReason) !void {
    const found = exclusionReason(outcome, path) orelse {
        std.debug.print("{s} is not in the capture's exclusions\n", .{path});
        return error.TestExpectedExclusion;
    };
    try testing.expectEqual(reason, found);
}

const CaptureJob = struct {
    arena_state: std.heap.ArenaAllocator,
    request: Request,
    outcome: ?Outcome = null,

    fn run(job: *CaptureJob) void {
        job.outcome = capture(job.arena_state.allocator(), job.request) catch null;
    }
};

fn captureConcurrently(jobs: []CaptureJob) !void {
    var threads: [2]std.Thread = undefined;
    std.debug.assert(jobs.len <= threads.len);
    var started: usize = 0;
    defer for (threads[0..started]) |thread| thread.join();
    for (jobs) |*job| {
        threads[started] = try std.Thread.spawn(.{}, CaptureJob.run, .{job});
        started += 1;
    }
}

fn makeStale(absolute: []const u8) !void {
    const now = std.Io.Timestamp.now(testing.io, .real);
    const old: std.Io.Timestamp = .{ .nanoseconds = now.nanoseconds - (stale_lock_ms + 60_000) * std.time.ns_per_ms };
    try std.Io.Dir.cwd().setTimestamps(testing.io, absolute, .{ .access_timestamp = .{ .new = old }, .modify_timestamp = .{ .new = old } });
}

fn replaceWithFifo(repos: TestRepos, absolute: []const u8) !void {
    const mkfifo = "/usr/bin/mkfifo";
    std.Io.Dir.accessAbsolute(testing.io, mkfifo, .{}) catch return error.SkipZigTest;
    try TestRepos.deleteIfPresent(absolute);
    const result = try repos.run(repos.root, &.{ mkfifo, absolute }, &.{});
    switch (result.term) {
        .exited => |code| if (code == 0) return,
        else => {},
    }
    return error.FixtureMkfifoFailed;
}

const FifoGuard = struct {
    path: [:0]const u8,
    after_ms: i64,
    done: std.atomic.Value(bool) = .init(false),

    fn run(self: *FifoGuard) void {
        const started: std.Io.Clock.Timestamp = .now(testing.io, .awake);
        while (!self.done.load(.acquire)) {
            if (started.durationTo(.now(testing.io, .awake)).raw.toMilliseconds() >= self.after_ms) {
                const fd = std.c.open(self.path, .{ .ACCMODE = .WRONLY, .NONBLOCK = true });
                if (fd >= 0) _ = std.c.close(fd);
            }
            io_mod.sleep(20 * std.time.ns_per_ms);
        }
    }
};

const fifo_guard_ms: i64 = first_capture_budget_ms + 4_000;

fn captureBesideFifo(repos: TestRepos, repo: Repository, fifo: []const u8, budget_ms: i64, guard_ms: i64) !struct { Outcome, i64 } {
    var guard: FifoGuard = .{ .path = try repos.arena.dupeSentinel(u8, fifo, 0), .after_ms = guard_ms };
    const thread = try std.Thread.spawn(.{}, FifoGuard.run, .{&guard});
    defer {
        guard.done.store(true, .release);
        thread.join();
    }
    var request = repos.request(repo, "pipe", .{});
    request.deadline = .fromNow(testing.io, .{ .clock = .awake, .raw = .fromMilliseconds(budget_ms) });
    const started: std.Io.Clock.Timestamp = .now(testing.io, .awake);
    const outcome = try capture(repos.arena, request);
    return .{ outcome, started.durationTo(.now(testing.io, .awake)).raw.toMilliseconds() };
}

test "FXC-2533: copyPreservingTime refuses a FIFO index at once instead of waiting for a writer" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const fifo = try std.Io.Dir.path.joinZ(alloc, &.{ root, "index.fifo" });
    defer alloc.free(fifo);
    try testing_fifo.makeFifo(fifo.ptr);
    const to = try std.Io.Dir.path.join(alloc, &.{ root, "index.copy" });
    defer alloc.free(to);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    var guard: testing_fifo.WriterGuard = .{};
    try guard.start(fifo.ptr);
    defer guard.finish();

    const result = copyPreservingTime(arena_state.allocator(), std.testing.io, fifo, to);
    if (guard.fired.load(.seq_cst)) return error.FifoOpenBlocked;
    try std.testing.expectError(error.DurablePathUnsafe, result);
}

test "capture store: dirty worktree matches the user's git, restores byte for byte and leaves the repository untouched" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const repos = try TestRepos.init(arena_state.allocator(), tmp.dir);
    defer repos.deinit();
    try repos.makeShapes("repo");
    try repos.dirtyShapes("repo");
    const repo = try repos.repository("repo");
    const before = try repos.userState(repo);
    const expected = try repos.expectedTree(repo, &shapes_excluded);
    const head = try repos.gitIn("repo", &.{ "rev-parse", "HEAD" });

    const outcome = try capture(repos.arena, repos.request(repo, "one", shapes_limits));
    const tree = try expectStored(outcome);
    try testing.expectEqualStrings(expected, tree);
    try testing.expectEqual(Status.partial, outcome.status);
    try testing.expect(outcome.reason.? == .sensitive or outcome.reason.? == .too_large);
    try testing.expect(!outcome.comparable);
    try expectExcluded(outcome, ".env", .sensitive);
    try expectExcluded(outcome, "big.bin", .too_large);
    for (outcome.excluded) |entry| {
        try testing.expect(std.mem.eql(u8, entry.path, ".env") or std.mem.eql(u8, entry.path, "big.bin"));
    }
    try testing.expectEqualStrings(head, outcome.head.commit);
    try testing.expectEqual(@as(?safe_git.ObjectFormat, .sha1), outcome.object_format);
    try testing.expectEqual(@as(?IndexStart, .copied), outcome.index);
    try testing.expectEqual(@as(?Listing, .indexer), outcome.listing);
    try testing.expectEqualStrings(outcome.commit.?, (try repos.storeRef(repo, try repos.sessionRef(repo, "one"))).?);
    try testing.expectEqualStrings("tree", try repos.storeGit(repo, &.{ "cat-file", "-t", tree }));

    try testing.expect(try repos.treeHas(repo, tree, "keep.log"));
    for ([_][]const u8{ "local.txt", "todelete.txt", "torename.txt", "debug.log", "nested/tmp", ".env", "big.bin" }) |absent| {
        try testing.expect(!try repos.treeHas(repo, tree, absent));
    }
    try testing.expectEqualStrings("100644", (try repos.storeGit(repo, &.{ "ls-tree", tree, "exec.sh" }))[0..6]);
    try testing.expectEqualStrings("120000", (try repos.storeGit(repo, &.{ "ls-tree", tree, "link" }))[0..6]);
    try repos.expectRestores(repo, tree, &shapes_restored);
    try testing.expectEqualStrings(before, try repos.userState(repo));
}

test "capture store: an untracked package folder past the file limit leaves the user's own new files in the tree" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const repos = try TestRepos.init(arena_state.allocator(), tmp.dir);
    defer repos.deinit();
    try repos.initRepo("repo");
    try repos.write("repo/README.md", "readme\n");
    _ = try repos.gitIn("repo", &.{ "add", "-A" });
    try repos.commit("repo", "base");
    var file: usize = 0;
    while (file < 5) : (file += 1) {
        try repos.write(try repos.arena.print("repo/node_modules/pkg/f{d}.js", .{file}), "module.exports = 1;\n");
    }
    try repos.write("repo/package.json", "{}\n");
    try repos.write("repo/src/index.ts", "export {};\n");
    const repo = try repos.repository("repo");

    const outcome = try capture(repos.arena, repos.request(repo, "s", .{ .untracked_count = 4 }));
    const tree = try expectStored(outcome);
    try testing.expectEqual(Status.partial, outcome.status);
    try testing.expectEqual(policy.Reason.file_limit, outcome.reason.?);
    try testing.expectEqualStrings("{}", try repos.storedFile(repo, tree, "package.json"));
    try testing.expectEqualStrings("export {};", try repos.storedFile(repo, tree, "src/index.ts"));
    try testing.expect(try repos.treeHas(repo, tree, "README.md"));
    try testing.expect(try repos.treeHas(repo, tree, "node_modules/pkg/f0.js"));
    try testing.expect(try repos.treeHas(repo, tree, "node_modules/pkg/f1.js"));
    for ([_][]const u8{ "node_modules/pkg/f2.js", "node_modules/pkg/f3.js", "node_modules/pkg/f4.js" }) |path| {
        try testing.expect(!try repos.treeHas(repo, tree, path));
        try expectExcluded(outcome, path, .file_limit);
    }
}

test "capture store: successive captures chain on the session ref and follow the worktree" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const repos = try TestRepos.init(arena_state.allocator(), tmp.dir);
    defer repos.deinit();
    try repos.makeShapes("repo");
    try repos.dirtyShapes("repo");
    const repo = try repos.repository("repo");
    const ref = try repos.sessionRef(repo, "one");
    const ref_parent = try repos.arena.print("{s}^", .{ref});

    const first = try capture(repos.arena, repos.request(repo, "one", shapes_limits));
    _ = try expectStored(first);

    try repos.remove("repo/new.txt");
    try repos.append("repo/.gitignore", "newdir/\n");
    try repos.write("repo/later.txt", "later\n");
    const expected_second = try repos.expectedTree(repo, &shapes_excluded);
    const second = try capture(repos.arena, repos.request(repo, "one", shapes_limits));
    const second_tree = try expectStored(second);
    try testing.expectEqualStrings(expected_second, second_tree);
    try testing.expectEqual(@as(?IndexStart, .persisted), second.index);
    try testing.expect(!try repos.treeHas(repo, second_tree, "new.txt"));
    try testing.expect(!try repos.treeHas(repo, second_tree, "newdir"));
    try testing.expect(try repos.treeHas(repo, second_tree, "later.txt"));
    try testing.expectEqualStrings("2", try repos.storeGit(repo, &.{ "rev-list", "--count", ref }));
    try testing.expectEqualStrings(second.commit.?, (try repos.storeRef(repo, ref)).?);
    try testing.expectEqualStrings(first.commit.?, try repos.storeGit(repo, &.{ "rev-parse", ref_parent }));

    try repos.remove("repo/.env");
    try repos.remove("repo/big.bin");
    _ = try repos.gitIn("repo", &.{ "add", "-A" });
    try repos.commit("repo", "work");
    const third = try repos.captureRepo(repo, "one");
    try testing.expectEqualStrings(try repos.gitIn("repo", &.{ "rev-parse", "HEAD^{tree}" }), try expectComplete(third));
    try testing.expect(third.comparable);
    try testing.expectEqualStrings(try repos.gitIn("repo", &.{ "rev-parse", "HEAD" }), third.head.commit);
    try testing.expectEqualStrings("3", try repos.storeGit(repo, &.{ "rev-list", "--count", ref }));
    try testing.expectEqualStrings(second.commit.?, try repos.storeGit(repo, &.{ "rev-parse", ref_parent }));
    try testing.expect(!try TestRepos.existsAbsolute(try std.Io.Dir.path.join(repos.arena, &.{ try repos.store(repo), "logs", "refs", "fx" })));
}

test "capture store: captures on the session ref survive gc --prune=now in the store" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const repos = try TestRepos.init(arena_state.allocator(), tmp.dir);
    defer repos.deinit();
    try repos.makeShapes("repo");
    try repos.dirtyShapes("repo");
    const repo = try repos.repository("repo");

    const first_tree = try expectStored(try capture(repos.arena, repos.request(repo, "one", shapes_limits)));
    const first_blob = try repos.storeGit(repo, &.{ "rev-parse", try repos.arena.print("{s}:new.txt", .{first_tree}) });
    try repos.write("repo/new.txt", "changed after the first capture\n");
    const second_tree = try expectStored(try capture(repos.arena, repos.request(repo, "one", shapes_limits)));

    _ = try repos.storeGit(repo, &.{ "gc", "-q", "--prune=now" });
    try testing.expectEqualStrings("tree", try repos.storeGit(repo, &.{ "cat-file", "-t", first_tree }));
    try testing.expectEqualStrings("blob", try repos.storeGit(repo, &.{ "cat-file", "-t", first_blob }));
    try testing.expectEqualStrings("tree", try repos.storeGit(repo, &.{ "cat-file", "-t", second_tree }));
    try repos.expectRestores(repo, second_tree, &shapes_restored);
}

test "capture store: a staged blob the user drops and prunes stays readable from the store" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const repos = try TestRepos.init(arena_state.allocator(), tmp.dir);
    defer repos.deinit();
    try repos.makeShapes("repo");
    const repo = try repos.repository("repo");
    _ = try expectComplete(try repos.captureRepo(repo, "s"));
    try repos.write("repo/staged.txt", "staged once\n");
    _ = try repos.gitIn("repo", &.{ "add", "staged.txt" });
    const tree = try expectComplete(try repos.captureRepo(repo, "s"));
    const blob = try repos.storeGit(repo, &.{ "rev-parse", try repos.arena.print("{s}:staged.txt", .{tree}) });

    try repos.write("repo/staged.txt", "staged twice\n");
    _ = try repos.gitIn("repo", &.{ "add", "staged.txt" });
    _ = try repos.gitIn("repo", &.{ "rm", "-q", "--cached", "staged.txt" });
    try repos.remove("repo/staged.txt");
    try repos.pruneUser("repo");
    try testing.expect(!try repos.userHas(repo, blob));

    try repos.expectSelfSufficient(repo, tree, "staged.txt", "staged once\n");
    try repos.expectSelfSufficient(repo, tree, "a.txt", "one\n");
}

test "capture store: a file of a branch the user deletes and prunes stays readable from the store" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const repos = try TestRepos.init(arena_state.allocator(), tmp.dir);
    defer repos.deinit();
    try repos.makeShapes("repo");
    const repo = try repos.repository("repo");
    _ = try expectComplete(try repos.captureRepo(repo, "a"));
    _ = try repos.gitIn("repo", &.{ "checkout", "-q", "-b", "feature" });
    try repos.write("repo/feature.txt", "only on the branch\n");
    _ = try repos.gitIn("repo", &.{ "add", "feature.txt" });
    try repos.commit("repo", "feature");
    const tree = try expectComplete(try repos.captureRepo(repo, "b"));
    const blob = try repos.storeGit(repo, &.{ "rev-parse", try repos.arena.print("{s}:feature.txt", .{tree}) });

    _ = try repos.gitIn("repo", &.{ "checkout", "-q", "main" });
    _ = try repos.gitIn("repo", &.{ "branch", "-q", "-D", "feature" });
    try repos.pruneUser("repo");
    try testing.expect(!try repos.userHas(repo, blob));

    try repos.expectSelfSufficient(repo, tree, "feature.txt", "only on the branch\n");
}

test "capture store: the object copy stops at the deadline, and a failed copy leaves the ref alone" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const repos = try TestRepos.init(arena_state.allocator(), tmp.dir);
    defer repos.deinit();
    try repos.makeShapes("repo");
    const repo = try repos.repository("repo");
    const first = try repos.captureRepo(repo, "s");
    _ = try expectComplete(first);

    try repos.write("repo/late.txt", "late\n");
    _ = try repos.gitIn("repo", &.{ "add", "late.txt" });
    const tree = try repos.gitIn("repo", &.{"write-tree"});
    const ready = switch (try safe_git.prepareStore(repos.arena, .{})) {
        .ready => |value| value,
        .refused => return error.SkipZigTest,
    };
    const scratch = try repos.path("copy-scratch");
    try std.Io.Dir.cwd().createDirPath(testing.io, scratch);
    const store: safe_git.Store = .{
        .git_dir = try repos.store(repo),
        .index_file = try repos.path("copy-index"),
        .work_tree = repo.work_tree,
        .scratch_dir = scratch,
    };
    const expired: safe_git.Limits = .{ .deadline = .fromNow(testing.io, .{ .clock = .awake, .raw = .fromMilliseconds(-1) }) };
    try testing.expectEqual(safe_git.Failure.timeout, (try copyObjects(repos.arena, testing.allocator, ready, store, .sha1, tree, &.{first.commit.?}, expired)).?);
    try testing.expect(!try repos.storeAloneHas(repo, tree));
    try testing.expect(try copyObjects(repos.arena, testing.allocator, ready, store, .sha1, tree, &.{first.commit.?}, .{}) == null);
    try testing.expect(try repos.storeAloneHas(repo, tree));
    try testing.expect(try repos.storeAloneHas(repo, try repos.arena.print("{s}:late.txt", .{tree})));

    if (std.c.getuid() == 0) return;
    const pack_dir = try std.Io.Dir.path.join(repos.arena, &.{ store.git_dir, "objects", "pack" });
    try std.Io.Dir.cwd().setFilePermissions(testing.io, pack_dir, .fromMode(0o500), .{});
    defer std.Io.Dir.cwd().setFilePermissions(testing.io, pack_dir, .fromMode(0o700), .{}) catch {};
    try repos.write("repo/later.txt", "later\n");
    _ = try repos.gitIn("repo", &.{ "add", "later.txt" });
    const failed = try repos.captureRepo(repo, "s");
    try expectNotStored(failed);
    try testing.expectEqual(policy.Reason.io_error, failed.reason.?);
    try testing.expectEqualStrings(first.commit.?, (try repos.storeRef(repo, try repos.sessionRef(repo, "s"))).?);
    try std.Io.Dir.cwd().setFilePermissions(testing.io, pack_dir, .fromMode(0o700), .{});
    _ = try expectComplete(try repos.captureRepo(repo, "s"));
}

test "capture store: repository without commits captures its files with no head" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const repos = try TestRepos.init(arena_state.allocator(), tmp.dir);
    defer repos.deinit();
    try repos.initRepo("unborn");
    try repos.write("unborn/u.txt", "u\n");
    try repos.write("unborn/d/v.txt", "v\n");
    const repo = try repos.repository("unborn");
    const expected = try repos.expectedTree(repo, &.{});

    const outcome = try repos.captureRepo(repo, "u");
    try testing.expectEqualStrings(expected, try expectComplete(outcome));
    try testing.expect(outcome.head == .unborn);
    try repos.expectRestores(repo, outcome.tree.?, &.{ "u.txt", "d/v.txt" });
}

test "capture store: linked worktree has its own capture index and shares the repository's store" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const repos = try TestRepos.init(arena_state.allocator(), tmp.dir);
    defer repos.deinit();
    try repos.makeShapes("repo");
    _ = try repos.gitIn("repo", &.{ "worktree", "add", "-q", try repos.path("linked"), "-b", "side" });
    try repos.append("linked/a.txt", "wt change\n");
    try repos.write("linked/wt.txt", "wt new\n");
    try repos.write("repo/main-only.txt", "main\n");
    const main = try repos.repository("repo");
    const linked = try repos.repository("linked");
    try testing.expectEqualStrings(main.common_dir, linked.common_dir);
    try testing.expect(!std.mem.eql(u8, main.git_dir, linked.git_dir));
    const expected_linked = try repos.expectedTree(linked, &.{});
    const expected_main = try repos.expectedTree(main, &.{});

    const linked_outcome = try repos.captureRepo(linked, "w");
    try testing.expectEqualStrings(expected_linked, try expectComplete(linked_outcome));
    try testing.expectEqualStrings(try repos.gitIn("linked", &.{ "rev-parse", "HEAD" }), linked_outcome.head.commit);
    const main_outcome = try repos.captureRepo(main, "m");
    try testing.expectEqualStrings(expected_main, try expectComplete(main_outcome));
    try testing.expect(!try repos.treeHas(main, main_outcome.tree.?, "wt.txt"));
    try testing.expect(!try repos.treeHas(linked, linked_outcome.tree.?, "main-only.txt"));

    const store_dir = try repos.store(linked);
    try testing.expectEqualStrings(store_dir, try repos.store(main));
    const alternates = try TestRepos.readAbsolute(repos.arena, try std.Io.Dir.path.join(repos.arena, &.{ store_dir, "objects", "info", "alternates" }));
    try testing.expectEqualStrings(try std.Io.Dir.path.join(repos.arena, &.{ linked.common_dir, "objects" }), std.mem.trimEnd(u8, alternates, "\n"));
    const repo_dir = try storeDir(repos.arena, repos.profile, linked.common_dir);
    const linked_dir = try worktreeDir(repos.arena, repo_dir, try worktreeIdentity(repos.arena, linked));
    const main_dir = try worktreeDir(repos.arena, repo_dir, try worktreeIdentity(repos.arena, main));
    try testing.expect(!std.mem.eql(u8, linked_dir, main_dir));
    try testing.expect(try TestRepos.existsAbsolute(linked_dir));
    try testing.expect(try TestRepos.existsAbsolute(main_dir));
}

test "capture store: submodule is recorded as a gitlink at its new HEAD and reported partial" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const repos = try TestRepos.init(arena_state.allocator(), tmp.dir);
    defer repos.deinit();
    try repos.initRepo("subsrc");
    try repos.write("subsrc/s.txt", "s1\n");
    _ = try repos.gitIn("subsrc", &.{ "add", "-A" });
    try repos.commit("subsrc", "s1");
    try repos.initRepo("withsub");
    try repos.write("withsub/m.txt", "m\n");
    _ = try repos.gitIn("withsub", &.{ "-c", "protocol.file.allow=always", "submodule", "-q", "add", try repos.path("subsrc"), "sub" });
    try repos.commit("withsub", "with sub");
    try repos.append("withsub/sub/s.txt", "s2\n");
    try repos.commitAll("withsub/sub", "s2");
    try repos.append("withsub/sub/s.txt", "dirty inside\n");
    const sub_head = try repos.gitIn("withsub/sub", &.{ "rev-parse", "HEAD" });
    const repo = try repos.repository("withsub");
    const expected = try repos.expectedTree(repo, &.{});

    const outcome = try repos.captureRepo(repo, "m");
    const tree = try expectStored(outcome);
    try testing.expectEqualStrings(expected, tree);
    try testing.expectEqualStrings(try repos.arena.print("160000 commit {s}\tsub", .{sub_head}), try repos.storeGit(repo, &.{ "ls-tree", tree, "sub" }));
    try testing.expectEqual(Status.partial, outcome.status);
    try testing.expectEqual(policy.Reason.submodule, outcome.reason.?);
    try expectExcluded(outcome, "sub", .submodule);
    try testing.expect(!outcome.comparable);
}

test "capture store: concurrent captures of one worktree both finish in turn and never corrupt the store" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const repos = try TestRepos.init(arena_state.allocator(), tmp.dir);
    defer repos.deinit();
    try repos.makeShapes("conc");
    try repos.dirtyShapes("conc");
    const repo = try repos.repository("conc");
    _ = try expectStored(try capture(repos.arena, repos.request(repo, "c1", shapes_limits)));
    try repos.append("conc/a.txt", "race\n");
    const expected = try repos.expectedTree(repo, &shapes_excluded);

    var jobs = [_]CaptureJob{
        .{ .arena_state = .init(testing.allocator), .request = repos.request(repo, "c1", shapes_limits) },
        .{ .arena_state = .init(testing.allocator), .request = repos.request(repo, "c2", shapes_limits) },
    };
    defer for (&jobs) |*job| job.arena_state.deinit();
    try captureConcurrently(&jobs);

    var stored: usize = 0;
    for (jobs) |job| {
        const outcome = job.outcome orelse return error.TestCaptureReturnedError;
        switch (outcome.status) {
            .complete, .partial => {
                stored += 1;
                try testing.expectEqualStrings(expected, try expectStored(outcome));
                const ref = try repos.sessionRef(repo, job.request.session_id);
                try testing.expectEqualStrings(outcome.commit.?, (try repos.storeRef(repo, ref)).?);
            },
            .unavailable, .failed => {
                printOutcome(outcome);
                return error.TestUnexpectedFailedCapture;
            },
        }
    }
    try testing.expectEqual(@as(usize, 2), stored);
    const fsck = try repos.run(repos.root, try repos.gitArgv(&.{ "--git-dir", try repos.store(repo), "fsck", "--no-dangling" }), &.{});
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, fsck.term);
    for ([_][]const u8{ "error", "missing", "broken" }) |word| {
        try testing.expect(std.mem.find(u8, fsck.stdout, word) == null);
        try testing.expect(std.mem.find(u8, fsck.stderr, word) == null);
    }
    try testing.expectEqualStrings(expected, try expectStored(try capture(repos.arena, repos.request(repo, "c1", shapes_limits))));
}

test "capture store: repository core.autocrlf is applied, so the tree matches the user's and stays comparable" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const repos = try TestRepos.init(arena_state.allocator(), tmp.dir);
    defer repos.deinit();
    try repos.initRepo("eol");
    try repos.write("eol/base.txt", "base\n");
    _ = try repos.gitIn("eol", &.{ "add", "-A" });
    try repos.commit("eol", "base");
    _ = try repos.gitIn("eol", &.{ "config", "core.autocrlf", "input" });
    try repos.write("eol/base.txt", "base\r\nmore\r\n");
    try repos.write("eol/crlf.txt", "a\r\nb\r\n");
    const repo = try repos.repository("eol");
    const expected = try repos.expectedTree(repo, &.{});

    const outcome = try repos.captureRepo(repo, "e");
    const tree = try expectComplete(outcome);
    try testing.expectEqualStrings(expected, tree);
    try testing.expect(outcome.comparable);
    try testing.expectEqualStrings("a\nb", try repos.storedFile(repo, tree, "crlf.txt"));
    try testing.expectEqualStrings("base\nmore", try repos.storedFile(repo, tree, "base.txt"));
}

test "capture store: repository filters, fsmonitor and hooks never run during a capture" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const repos = try TestRepos.init(arena_state.allocator(), tmp.dir);
    defer repos.deinit();
    try repos.makeShapes("trap");
    try repos.dirtyShapes("trap");
    try TestRepos.writeAbsolute(repos.sentinel, try repos.arena.print("#!/bin/sh\necho ran >> '{s}'\ncat\n", .{repos.sentinel_log}));
    try std.Io.Dir.cwd().setFilePermissions(testing.io, repos.sentinel, .fromMode(0o755), .{});
    try repos.write("trap/.gitattributes", "*.txt filter=evil\n");
    _ = try repos.gitIn("trap", &.{ "config", "filter.evil.clean", repos.sentinel });
    _ = try repos.gitIn("trap", &.{ "config", "filter.evil.process", repos.sentinel });
    _ = try repos.gitIn("trap", &.{ "config", "core.fsmonitor", repos.sentinel });
    try std.Io.Dir.cwd().createDirPath(testing.io, try repos.path("trap/.git/hooks"));
    for ([_][]const u8{ "post-index-change", "reference-transaction", "pre-commit", "post-checkout" }) |hook| {
        try repos.symlink(repos.sentinel, try repos.arena.print("trap/.git/hooks/{s}", .{hook}));
    }
    const repo = try repos.repository("trap");
    _ = try repos.sentinelRuns();

    _ = try expectStored(try capture(repos.arena, repos.request(repo, "x", shapes_limits)));
    try testing.expectEqual(@as(usize, 0), try repos.sentinelRuns());

    _ = try repos.run(repo.work_tree, try repos.gitArgv(&.{ "add", "-A" }), &.{});
    _ = try repos.run(repo.work_tree, try repos.gitArgv(&.{ "reset", "-q" }), &.{});
    try testing.expect(try repos.sentinelRuns() > 0);
}

test "capture store: sparse checkout keeps tracked files that are off disk on purpose" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const repos = try TestRepos.init(arena_state.allocator(), tmp.dir);
    defer repos.deinit();
    try repos.initRepo("sparse");
    try repos.write("sparse/in/a", "i\n");
    try repos.write("sparse/out/b", "o\n");
    _ = try repos.gitIn("sparse", &.{ "add", "-A" });
    try repos.commit("sparse", "base");
    _ = try repos.gitIn("sparse", &.{ "sparse-checkout", "set", "--cone", "in" });
    try testing.expect(!try repos.exists("sparse/out/b"));
    const repo = try repos.repository("sparse");
    const before = try repos.userState(repo);

    const clean = try repos.captureRepo(repo, "sp");
    try testing.expectEqualStrings(try repos.gitIn("sparse", &.{ "rev-parse", "HEAD^{tree}" }), try expectComplete(clean));
    try testing.expectEqualStrings(before, try repos.userState(repo));

    try repos.append("sparse/in/a", "edited\n");
    const expected = try repos.expectedTree(repo, &.{});
    const tree = try expectComplete(try repos.captureRepo(repo, "sp"));
    try testing.expectEqualStrings(expected, tree);
    try testing.expectEqualStrings("o", try repos.storedFile(repo, tree, "out/b"));
}

test "capture store: split index rebuilds the capture index from HEAD and lists with git" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const repos = try TestRepos.init(arena_state.allocator(), tmp.dir);
    defer repos.deinit();
    try repos.initRepo("split");
    _ = try repos.gitIn("split", &.{ "config", "core.splitIndex", "true" });
    try repos.write("split/x", "x\n");
    try repos.write("split/d/y", "y\n");
    _ = try repos.gitIn("split", &.{ "add", "-A" });
    try repos.commit("split", "base");
    try repos.append("split/x", "more\n");
    try repos.write("split/n.txt", "new\n");
    var git_dir = try std.Io.Dir.cwd().openDir(testing.io, try repos.path("split/.git"), .{ .iterate = true });
    defer git_dir.close(testing.io);
    var entries = git_dir.iterate();
    var shared = false;
    while (try entries.next(testing.io)) |entry| {
        if (std.mem.startsWith(u8, entry.name, "sharedindex.")) shared = true;
    }
    try testing.expect(shared);
    const repo = try repos.repository("split");
    const expected = try repos.expectedTree(repo, &.{});

    const outcome = try repos.captureRepo(repo, "si");
    try testing.expectEqualStrings(expected, try expectComplete(outcome));
    try testing.expectEqual(@as(?IndexStart, .rebuilt), outcome.index);
    try testing.expectEqual(@as(?Listing, .git), outcome.listing);
}

test "capture store: sparse index is unavailable with index_sparse and writes no tree" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const repos = try TestRepos.init(arena_state.allocator(), tmp.dir);
    defer repos.deinit();
    try repos.initRepo("sparseidx");
    try repos.write("sparseidx/in/a", "i\n");
    try repos.write("sparseidx/out/b", "o\n");
    _ = try repos.gitIn("sparseidx", &.{ "add", "-A" });
    try repos.commit("sparseidx", "base");
    _ = try repos.gitIn("sparseidx", &.{ "sparse-checkout", "set", "--cone", "--sparse-index", "in" });
    const repo = try repos.repository("sparseidx");
    const before = try repos.userState(repo);

    const outcome = try repos.captureRepo(repo, "sx");
    try expectNotStored(outcome);
    try testing.expectEqual(Status.unavailable, outcome.status);
    try testing.expectEqual(policy.Reason.index_sparse, outcome.reason.?);
    try testing.expect(try repos.storeRef(repo, try repos.sessionRef(repo, "sx")) == null);
    try testing.expectEqualStrings(before, try repos.userState(repo));
}

test "capture store: assume-unchanged and present skip-worktree files are captured from disk and the user's bits stay" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const repos = try TestRepos.init(arena_state.allocator(), tmp.dir);
    defer repos.deinit();
    try repos.initRepo("flags");
    for ([_][]const u8{ "flags/au.txt", "flags/sw.txt", "flags/plain.txt" }) |file| try repos.write(file, "one\n");
    _ = try repos.gitIn("flags", &.{ "add", "-A" });
    try repos.commit("flags", "base");
    _ = try repos.gitIn("flags", &.{ "update-index", "--assume-unchanged", "au.txt" });
    _ = try repos.gitIn("flags", &.{ "update-index", "--skip-worktree", "sw.txt" });
    try repos.write("flags/au.txt", "two\n");
    try repos.write("flags/sw.txt", "two\n");
    const repo = try repos.repository("flags");
    const before = try repos.userState(repo);

    const tree = try expectComplete(try repos.captureRepo(repo, "fl"));
    try testing.expectEqualStrings("two", try repos.storedFile(repo, tree, "au.txt"));
    try testing.expectEqualStrings("two", try repos.storedFile(repo, tree, "sw.txt"));
    try testing.expectEqualStrings("one", try repos.storedFile(repo, tree, "plain.txt"));
    try repos.expectRestores(repo, tree, &.{ "au.txt", "sw.txt", "plain.txt" });
    try testing.expectEqualStrings("h au.txt\nS sw.txt", try repos.gitIn("flags", &.{ "ls-files", "-v", "au.txt", "sw.txt" }));
    try testing.expectEqualStrings(before, try repos.userState(repo));
}

test "capture store: sparse checkout that changes between captures takes HEAD's version off disk and the disk's on disk" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const repos = try TestRepos.init(arena_state.allocator(), tmp.dir);
    defer repos.deinit();
    try repos.initRepo("sl");
    try repos.write("sl/in/a", "i\n");
    try repos.write("sl/out/b", "old\n");
    _ = try repos.gitIn("sl", &.{ "add", "-A" });
    try repos.commit("sl", "base");
    _ = try repos.gitIn("sl", &.{ "sparse-checkout", "set", "--cone", "in" });
    const repo = try repos.repository("sl");
    _ = try expectComplete(try repos.captureRepo(repo, "sl"));

    _ = try repos.gitIn("sl", &.{ "sparse-checkout", "disable" });
    try repos.write("sl/out/b", "new\n");
    try repos.commitAll("sl", "update");
    _ = try repos.gitIn("sl", &.{ "sparse-checkout", "set", "--cone", "in" });
    try testing.expect(!try repos.exists("sl/out/b"));
    const moved = try expectComplete(try repos.captureRepo(repo, "sl"));
    try testing.expectEqualStrings(try repos.gitIn("sl", &.{ "rev-parse", "HEAD^{tree}" }), moved);
    try testing.expectEqualStrings("new", try repos.storedFile(repo, moved, "out/b"));

    _ = try repos.gitIn("sl", &.{ "sparse-checkout", "disable" });
    try repos.write("sl/out/b", "edited\n");
    const expected = try repos.expectedTree(repo, &.{});
    const back = try expectComplete(try repos.captureRepo(repo, "sl"));
    try testing.expectEqualStrings(expected, back);
    try testing.expectEqualStrings("edited", try repos.storedFile(repo, back, "out/b"));
}

test "capture store: two worktrees of one repository each capture their own branch" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const repos = try TestRepos.init(arena_state.allocator(), tmp.dir);
    defer repos.deinit();
    try repos.makeTwoWorktrees();
    const main = try repos.repository("wt-main");
    const side = try repos.repository("wt-side");
    const main_head_tree = try repos.gitIn("wt-main", &.{ "rev-parse", "HEAD^{tree}" });
    const side_head_tree = try repos.gitIn("wt-side", &.{ "rev-parse", "HEAD^{tree}" });
    try testing.expect(!std.mem.eql(u8, main_head_tree, side_head_tree));

    try testing.expectEqualStrings(main_head_tree, try expectComplete(try repos.captureRepo(main, "wm")));
    try testing.expectEqualStrings(side_head_tree, try expectComplete(try repos.captureRepo(side, "ws")));
    try testing.expectEqualStrings(main_head_tree, try expectComplete(try repos.captureRepo(main, "wm")));
}

test "capture store: with core.checkStat=minimal two worktrees with equal size and time capture their own file" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const repos = try TestRepos.init(arena_state.allocator(), tmp.dir);
    defer repos.deinit();
    try repos.append("home/.gitconfig", "[core]\n\tcheckStat = minimal\n");
    try repos.initRepo("cs-main");
    try repos.write("cs-main/f", "main\n");
    _ = try repos.gitIn("cs-main", &.{ "add", "-A" });
    try repos.commit("cs-main", "base");
    _ = try repos.gitIn("cs-main", &.{ "worktree", "add", "-q", "-b", "side", try repos.path("cs-side") });
    try repos.write("cs-side/f", "side\n");
    try repos.commitAll("cs-side", "side");
    try repos.setModified("cs-main/f", 1_577_836_800);
    try repos.setModified("cs-side/f", 1_577_836_800);
    const main = try repos.repository("cs-main");
    const side = try repos.repository("cs-side");

    const main_tree = try expectComplete(try repos.captureRepo(main, "cm"));
    const side_tree = try expectComplete(try repos.captureRepo(side, "cs"));
    try testing.expectEqualStrings("main", try repos.storedFile(main, main_tree, "f"));
    try testing.expectEqualStrings("side", try repos.storedFile(side, side_tree, "f"));
}

test "capture store: branch switch between captures is followed by the persistent capture index" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const repos = try TestRepos.init(arena_state.allocator(), tmp.dir);
    defer repos.deinit();
    try repos.initRepo("switch");
    try repos.write("switch/f", "a\n");
    try repos.write("switch/k", "keep\n");
    _ = try repos.gitIn("switch", &.{ "add", "-A" });
    try repos.commit("switch", "base");
    _ = try repos.gitIn("switch", &.{ "checkout", "-q", "-b", "other" });
    try repos.write("switch/f", "b\n");
    try repos.write("switch/g", "extra\n");
    _ = try repos.gitIn("switch", &.{ "add", "-A" });
    try repos.commit("switch", "other");
    _ = try repos.gitIn("switch", &.{ "checkout", "-q", "main" });
    try repos.append("switch/k", "dirty\n");
    const repo = try repos.repository("switch");
    const expected_first = try repos.expectedTree(repo, &.{});
    try testing.expectEqualStrings(expected_first, try expectComplete(try repos.captureRepo(repo, "bs")));

    _ = try repos.gitIn("switch", &.{ "checkout", "-q", "--", "k" });
    _ = try repos.gitIn("switch", &.{ "checkout", "-q", "other" });
    try repos.write("switch/h.txt", "wip\n");
    const expected = try repos.expectedTree(repo, &.{});
    const second = try repos.captureRepo(repo, "bs");
    try testing.expectEqualStrings(expected, try expectComplete(second));
    try testing.expectEqual(@as(?IndexStart, .persisted), second.index);
    try testing.expectEqualStrings(try repos.gitIn("switch", &.{ "rev-parse", "HEAD" }), second.head.commit);
}

test "capture store: same-size change in the index's own second is captured because the index copy keeps its time" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const repos = try TestRepos.init(arena_state.allocator(), tmp.dir);
    defer repos.deinit();
    try repos.initRepo("racy");
    const now_ns = std.Io.Timestamp.now(testing.io, .real).nanoseconds;
    const into_second: u64 = @intCast(@mod(now_ns, std.time.ns_per_s));
    io_mod.sleep(std.time.ns_per_s - into_second + 20 * std.time.ns_per_ms);
    try repos.write("racy/f", "one\n");
    _ = try repos.gitIn("racy", &.{ "add", "f" });
    try repos.commit("racy", "base");
    try repos.write("racy/f", "two\n");
    io_mod.sleep(1200 * std.time.ns_per_ms);
    const repo = try repos.repository("racy");
    try testing.expectEqualStrings(" M f", try repos.gitEnv(repo.work_tree, &.{ "status", "--porcelain" }, &.{.{ "GIT_OPTIONAL_LOCKS", "0" }}));

    const tree = try expectComplete(try repos.captureRepo(repo, "rc"));
    try testing.expectEqualStrings("two", try repos.storedFile(repo, tree, "f"));
    try repos.expectRestores(repo, tree, &.{"f"});
}

test "capture store: captures of two worktrees running at the same time each record their own worktree" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const repos = try TestRepos.init(arena_state.allocator(), tmp.dir);
    defer repos.deinit();
    try repos.makeTwoWorktrees();
    const main = try repos.repository("wt-main");
    const side = try repos.repository("wt-side");
    _ = try expectComplete(try repos.captureRepo(main, "wm"));
    _ = try expectComplete(try repos.captureRepo(side, "ws"));

    var round: usize = 0;
    while (round < 4) : (round += 1) {
        try repos.write(try repos.arena.print("wt-main/in/main-{d}.txt", .{round}), "main\n");
        try repos.write(try repos.arena.print("wt-side/in/side-{d}.txt", .{round}), "side side\n");
        try repos.append("wt-main/in/a", "main edit\n");
        try repos.append("wt-side/in/a", "side edit\n");
        const expected_main = try repos.expectedTree(main, &.{});
        const expected_side = try repos.expectedTree(side, &.{});
        var jobs = [_]CaptureJob{
            .{ .arena_state = .init(testing.allocator), .request = repos.request(main, "wm", .{}) },
            .{ .arena_state = .init(testing.allocator), .request = repos.request(side, "ws", .{}) },
        };
        defer for (&jobs) |*job| job.arena_state.deinit();
        try captureConcurrently(&jobs);
        try testing.expectEqualStrings(expected_main, try expectComplete(jobs[0].outcome orelse return error.TestCaptureReturnedError));
        try testing.expectEqualStrings(expected_side, try expectComplete(jobs[1].outcome orelse return error.TestCaptureReturnedError));
    }
}

test "capture store: untracked limits and sensitive names make a partial capture that lists what it left out" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const repos = try TestRepos.init(arena_state.allocator(), tmp.dir);
    defer repos.deinit();
    try repos.initRepo("limits");
    try repos.write("limits/tracked.txt", "tracked\n");
    try repos.write("limits/tracked-big.bin", try repos.randomBytes(8 * 1024, 4));
    _ = try repos.gitIn("limits", &.{ "add", "-A" });
    try repos.commit("limits", "base");
    try repos.write("limits/.env", "SECRET=1\n");
    try repos.write("limits/big.dat", try repos.randomBytes(4 * 1024, 5));
    try repos.write("limits/keep1.txt", "admitted\n");
    try repos.write("limits/keep2.txt", "over the count\n");
    try repos.append("limits/tracked-big.bin", "grows past the untracked limit\n");
    const repo = try repos.repository("limits");
    const expected = try repos.expectedTree(repo, &.{ ".env", "big.dat", "keep2.txt" });

    const limits: policy.Limits = .{ .untracked_file_bytes = 1024, .untracked_count = 1 };
    const outcome = try capture(repos.arena, repos.request(repo, "lim", limits));
    const tree = try expectStored(outcome);
    try testing.expectEqualStrings(expected, tree);
    try testing.expectEqual(Status.partial, outcome.status);
    const reason = outcome.reason.?;
    try testing.expect(reason == .sensitive or reason == .too_large or reason == .file_limit);
    try testing.expect(!outcome.comparable);
    try expectExcluded(outcome, ".env", .sensitive);
    try expectExcluded(outcome, "big.dat", .too_large);
    try expectExcluded(outcome, "keep2.txt", .file_limit);
    try testing.expect(exclusionReason(outcome, "tracked-big.bin") == null);
    try testing.expect(try repos.treeHas(repo, tree, "tracked-big.bin"));
    try testing.expect(try repos.treeHas(repo, tree, "keep1.txt"));
}

test "capture store: a staged new .env and an untracked private key stay out of the store" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const repos = try TestRepos.init(arena_state.allocator(), tmp.dir);
    defer repos.deinit();
    try repos.initRepo("repo");
    try repos.write("repo/readme.txt", "this file mentions PRIVATE KEY but holds none\n");
    try repos.write("repo/.env", "SECRET=1\n");
    _ = try repos.gitIn("repo", &.{ "add", ".env" });
    try repos.write("repo/deploy.txt", "-----BEGIN OPENSSH PRIVATE KEY-----\nabc\n-----END OPENSSH PRIVATE KEY-----\n");
    const repo = try repos.repository("repo");

    const outcome = try repos.captureRepo(repo, "secrets");
    const tree = try expectStored(outcome);
    try testing.expectEqual(Status.partial, outcome.status);
    try expectExcluded(outcome, ".env", .sensitive);
    try expectExcluded(outcome, "deploy.txt", .sensitive);
    try testing.expect(try repos.treeHas(repo, tree, "readme.txt"));
    try testing.expect(!try repos.treeHas(repo, tree, ".env"));
    try testing.expect(!try repos.treeHas(repo, tree, "deploy.txt"));
}

test "capture store: a committed file with a sensitive name is still captured" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const repos = try TestRepos.init(arena_state.allocator(), tmp.dir);
    defer repos.deinit();
    try repos.initRepo("repo");
    try repos.write("repo/.env.example", "KEY=\n");
    _ = try repos.gitIn("repo", &.{ "add", ".env.example" });
    try repos.commitAll("repo", "base");
    try repos.write("repo/.env.example", "KEY=x\n");
    const repo = try repos.repository("repo");

    const outcome = try repos.captureRepo(repo, "committed");
    const tree = try expectStored(outcome);
    try testing.expect(try repos.treeHas(repo, tree, ".env.example"));
    try testing.expect(exclusionReason(outcome, ".env.example") == null);
}

test "capture store: invalid session id writes nothing and is reported as an outcome" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const repos = try TestRepos.init(arena_state.allocator(), tmp.dir);
    defer repos.deinit();
    try repos.makeShapes("repo");
    try repos.write("repo/new.txt", "new\n");
    const repo = try repos.repository("repo");
    const before = try repos.userState(repo);
    const too_long = try repos.arena.alloc(u8, 256);
    @memset(too_long, 'a');

    for ([_][]const u8{ "", "../escape", "a/b", "a b", ".hidden", "refs/heads/main", "x\n", too_long }) |session_id| {
        const outcome = try repos.captureRepo(repo, session_id);
        try expectNotStored(outcome);
        try testing.expectEqual(Status.failed, outcome.status);
        try testing.expectEqual(policy.Reason.invalid_request, outcome.reason.?);
    }
    try testing.expect(!try TestRepos.existsAbsolute(try std.Io.Dir.path.join(repos.arena, &.{ repos.profile, "captures" })));
    try testing.expectEqualStrings("", try repos.storeRefs(repo));
    try testing.expectEqualStrings(before, try repos.userState(repo));
    const valid = try repos.captureRepo(repo, "Valid_id-1");
    _ = try expectComplete(valid);
    try testing.expectEqualStrings(try repos.arena.print("{s} {s}", .{ try repos.sessionRef(repo, "Valid_id-1"), valid.commit.? }), try repos.storeRefs(repo));
}

test "capture store: an expired deadline reports timeout and leaves the session ref alone" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const repos = try TestRepos.init(arena_state.allocator(), tmp.dir);
    defer repos.deinit();
    try repos.makeShapes("repo");
    const repo = try repos.repository("repo");
    const first = try repos.captureRepo(repo, "d");
    _ = try expectComplete(first);
    try repos.append("repo/a.txt", "after\n");
    const before = try repos.userState(repo);

    for ([_][]const u8{ "d", "fresh" }) |session_id| {
        var expired = repos.request(repo, session_id, .{});
        expired.deadline = .fromNow(testing.io, .{ .clock = .awake, .raw = .fromMilliseconds(-1) });
        const outcome = try capture(repos.arena, expired);
        try expectNotStored(outcome);
        try testing.expectEqual(policy.Reason.timeout, outcome.reason.?);
    }
    try testing.expectEqualStrings(first.commit.?, (try repos.storeRef(repo, try repos.sessionRef(repo, "d"))).?);
    try testing.expect(try repos.storeRef(repo, try repos.sessionRef(repo, "fresh")) == null);
    try testing.expectEqualStrings(before, try repos.userState(repo));
}

test "capture store: a worktree's first capture runs on the one-time budget" {
    const now: std.Io.Clock.Timestamp = .now(testing.io, .awake);
    const soon = now.addDuration(.{ .raw = .fromMilliseconds(2000), .clock = .awake });
    const budget_end = now.addDuration(.{ .raw = .fromMilliseconds(first_capture_budget_ms), .clock = .awake });
    try testing.expect(setupDeadline(now, soon, true).compare(.eq, budget_end));
    try testing.expect(setupDeadline(now, soon, false).compare(.eq, soon));
    const later = now.addDuration(.{ .raw = .fromMilliseconds(first_capture_budget_ms + 1), .clock = .awake });
    try testing.expect(setupDeadline(now, later, true).compare(.eq, later));
}

test "capture store: the first capture of a medium repository finishes on a turn's deadline, and the next keeps it" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const repos = try TestRepos.init(arena_state.allocator(), tmp.dir);
    defer repos.deinit();
    try repos.initRepo("repo");
    var index: usize = 0;
    while (index < 4000) : (index += 1) {
        try repos.write(try repos.arena.print("repo/d{d}/f{d}.txt", .{ index % 40, index }), try repos.arena.print("file {d}\n", .{index}));
    }
    _ = try repos.gitIn("repo", &.{ "add", "-A" });
    try repos.commit("repo", "base");
    index = 0;
    while (index < 400) : (index += 1) {
        try repos.append(try repos.arena.print("repo/d{d}/f{d}.txt", .{ index % 40, index }), "changed\n");
    }
    const repo = try repos.repository("repo");
    var first = repos.request(repo, "d", .{});
    first.deadline = .fromNow(testing.io, .{ .clock = .awake, .raw = .fromMilliseconds(2000) });
    _ = try expectComplete(try capture(repos.arena, first));
    var next = repos.request(repo, "d", .{});
    next.deadline = .fromNow(testing.io, .{ .clock = .awake, .raw = .fromMilliseconds(-1) });
    const outcome = try capture(repos.arena, next);
    try expectNotStored(outcome);
    try testing.expectEqual(policy.Reason.timeout, outcome.reason.?);
}

test "capture store: fx's profile folder inside the work tree is never listed and never enters a tree" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const repos = try TestRepos.init(arena_state.allocator(), tmp.dir);
    defer repos.deinit();
    try repos.makeShapes("repo");
    try repos.write("repo/.fx/sessions/s1/log.jsonl", "prompt\n");
    const repo = try repos.repository("repo");
    var request = repos.request(repo, "d", .{});
    request.profile_root = try std.Io.Dir.path.join(repos.arena, &.{ repo.work_tree, ".fx" });
    const store = try storeGitDir(repos.arena, try storeDir(repos.arena, request.profile_root, repo.common_dir));
    for (0..2) |_| {
        const outcome = try capture(repos.arena, request);
        const tree = try expectStored(outcome);
        try testing.expectEqual(Status.complete, outcome.status);
        try testing.expect(outcome.comparable);
        try testing.expectEqual(@as(usize, 0), outcome.excluded.len);
        try testing.expectEqual(Listing.git, outcome.listing.?);
        const listed = try repos.git(repos.root, &.{ "--git-dir", store, "ls-tree", "-r", "--name-only", tree });
        try testing.expect(std.mem.find(u8, listed, ".fx/") == null);
        try testing.expect(std.mem.find(u8, listed, "a.txt") != null);
    }
    try repos.write("repo/.fx/settings.json", "{\"secret\":true}\n");
    _ = try repos.gitIn("repo", &.{ "add", "-f", ".fx/settings.json" });
    try repos.commit("repo", "profile");
    for (0..2) |_| {
        const outcome = try capture(repos.arena, request);
        const tree = try expectStored(outcome);
        try testing.expectEqual(Status.partial, outcome.status);
        try testing.expectEqual(policy.Reason.sensitive, outcome.reason.?);
        try testing.expectEqual(@as(usize, 1), outcome.excluded.len);
        try expectExcluded(outcome, ".fx", .sensitive);
        const listed = try repos.git(repos.root, &.{ "--git-dir", store, "ls-tree", "-r", "--name-only", tree });
        try testing.expect(std.mem.find(u8, listed, ".fx/") == null);
    }
    try testing.expect((try profileWithin(repos.arena, repo.work_tree, repos.profile)) == null);
    request.profile_root = repo.work_tree;
    const own = try capture(repos.arena, request);
    try testing.expectEqual(Status.unavailable, own.status);
    try testing.expectEqual(policy.Reason.private_root, own.reason.?);
}

test "capture store: a worktree at the host's home or above it is private_root" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const repos = try TestRepos.init(arena_state.allocator(), tmp.dir);
    defer repos.deinit();
    try repos.makeShapes("repo");
    const repo = try repos.repository("repo");
    var request = repos.request(repo, "home", .{});

    request.home = repo.work_tree;
    const at_home = try capture(repos.arena, request);
    try testing.expectEqual(Status.unavailable, at_home.status);
    try testing.expectEqual(policy.Reason.private_root, at_home.reason.?);

    try repos.write("repo/inner/notes.txt", "notes\n");
    request.home = try repos.path("repo/inner");
    const above = try capture(repos.arena, request);
    try testing.expectEqual(Status.unavailable, above.status);
    try testing.expectEqual(policy.Reason.private_root, above.reason.?);

    try repos.write("elsewhere/notes.txt", "notes\n");
    request.home = try repos.path("elsewhere");
    const elsewhere = try capture(repos.arena, request);
    _ = try expectStored(elsewhere);
    if (elsewhere.reason) |reason| try testing.expect(reason != .private_root);
}

test "capture store: the filesystem root is a private root" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expect(try isPrivateRoot(arena, "/", &.{}));
    try testing.expect(!try isPrivateRoot(arena, "/tmp", &.{null}));
}

test "capture store: an untracked nested repository is reported as left out, never dropped" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const repos = try TestRepos.init(arena_state.allocator(), tmp.dir);
    defer repos.deinit();
    try repos.makeShapes("repo");
    try repos.initRepo("repo/vendor/lib");
    try repos.write("repo/vendor/lib/x.txt", "x\n");
    _ = try repos.gitIn("repo/vendor/lib", &.{ "add", "-A" });
    try repos.commit("repo/vendor/lib", "lib");
    const repo = try repos.repository("repo");
    const outcome = try repos.captureRepo(repo, "nested");
    const tree = try expectStored(outcome);
    try testing.expectEqual(Status.partial, outcome.status);
    try testing.expectEqual(policy.Reason.submodule, outcome.reason.?);
    try expectExcluded(outcome, "vendor/lib", .submodule);
    try testing.expect(!try repos.treeHas(repo, tree, "vendor/lib"));
    try testing.expect(!outcome.comparable);
    try testing.expectEqual(@as(?Listing, .indexer), outcome.listing);
}

test "capture store: a nested repository found by git's listing is left out, not a failed capture" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const repos = try TestRepos.init(arena_state.allocator(), tmp.dir);
    defer repos.deinit();
    try repos.makeShapes("repo");
    _ = try repos.gitIn("repo", &.{ "config", "core.splitIndex", "true" });
    _ = try repos.gitIn("repo", &.{ "update-index", "--split-index" });
    try repos.initRepo("repo/vendor/lib");
    try repos.write("repo/vendor/lib/x.txt", "x\n");
    _ = try repos.gitIn("repo/vendor/lib", &.{ "add", "-A" });
    try repos.commit("repo/vendor/lib", "lib");
    const repo = try repos.repository("repo");
    const outcome = try repos.captureRepo(repo, "nested");
    _ = try expectStored(outcome);
    try testing.expectEqual(@as(?Listing, .git), outcome.listing);
    try expectExcluded(outcome, "vendor/lib", .submodule);
}

test "capture store: one session capturing two worktrees of a repository keeps one ref per worktree" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const repos = try TestRepos.init(arena_state.allocator(), tmp.dir);
    defer repos.deinit();
    try repos.makeTwoWorktrees();
    const main_repo = try repos.repository("wt-main");
    const side_repo = try repos.repository("wt-side");
    const main_outcome = try repos.captureRepo(main_repo, "same");
    const side_outcome = try repos.captureRepo(side_repo, "same");
    _ = try expectStored(main_outcome);
    _ = try expectStored(side_outcome);
    try testing.expectEqualStrings(main_outcome.commit.?, (try repos.storeRef(main_repo, try repos.sessionRef(main_repo, "same"))).?);
    try testing.expectEqualStrings(side_outcome.commit.?, (try repos.storeRef(side_repo, try repos.sessionRef(side_repo, "same"))).?);
    try testing.expectEqualStrings("1", try repos.storeGit(main_repo, &.{ "rev-list", "--count", try repos.sessionRef(main_repo, "same") }));
    try testing.expectEqualStrings("1", try repos.storeGit(side_repo, &.{ "rev-list", "--count", try repos.sessionRef(side_repo, "same") }));
}

test "capture store: a fresh capture index lock is reported, and one older than any capture is removed" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const repos = try TestRepos.init(arena_state.allocator(), tmp.dir);
    defer repos.deinit();
    try repos.makeShapes("repo");
    const repo = try repos.repository("repo");
    const first = try repos.captureRepo(repo, "l");
    _ = try expectStored(first);
    const worktree_dir = try worktreeDir(repos.arena, try storeDir(repos.arena, repos.profile, repo.common_dir), repo.git_dir);
    const stale_lock = try std.Io.Dir.path.join(repos.arena, &.{ worktree_dir, "index.lock" });
    try TestRepos.writeAbsolute(stale_lock, "");
    try repos.append("repo/a.txt", "more\n");
    const second = try repos.captureRepo(repo, "l");
    try expectNotStored(second);
    try testing.expectEqual(Status.unavailable, second.status);
    try testing.expectEqual(policy.Reason.capture_locked, second.reason.?);
    try testing.expect(try TestRepos.existsAbsolute(stale_lock));
    try testing.expectEqualStrings(first.commit.?, (try repos.storeRef(repo, try repos.sessionRef(repo, "l"))).?);

    const now = std.Io.Timestamp.now(testing.io, .real);
    const old: std.Io.Timestamp = .{ .nanoseconds = now.nanoseconds - (stale_lock_ms + 60_000) * std.time.ns_per_ms };
    try std.Io.Dir.cwd().setTimestamps(testing.io, stale_lock, .{ .access_timestamp = .{ .new = old }, .modify_timestamp = .{ .new = old } });
    const third = try repos.captureRepo(repo, "l");
    _ = try expectComplete(third);
    try testing.expect(!try TestRepos.existsAbsolute(stale_lock));
    try testing.expectEqualStrings("one\nmore", try repos.storedFile(repo, third.tree.?, "a.txt"));
    try testing.expectEqualStrings(third.commit.?, (try repos.storeRef(repo, try repos.sessionRef(repo, "l"))).?);
}

test "capture store: a fresh session ref lock is reported, and one older than any capture is removed" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const repos = try TestRepos.init(arena_state.allocator(), tmp.dir);
    defer repos.deinit();
    try repos.makeShapes("repo");
    const repo = try repos.repository("repo");
    const first = try repos.captureRepo(repo, "s");
    _ = try expectStored(first);
    const ref = try repos.sessionRef(repo, "s");
    const ref_lock = try repos.arena.print("{s}/{s}.lock", .{ try repos.store(repo), ref });
    try TestRepos.writeAbsolute(ref_lock, "");
    try repos.append("repo/a.txt", "more\n");
    const second = try repos.captureRepo(repo, "s");
    try expectNotStored(second);
    try testing.expectEqual(Status.unavailable, second.status);
    try testing.expectEqual(policy.Reason.capture_locked, second.reason.?);
    try testing.expect(try TestRepos.existsAbsolute(ref_lock));
    try testing.expectEqualStrings(first.commit.?, (try repos.storeRef(repo, ref)).?);

    try makeStale(ref_lock);
    const third = try repos.captureRepo(repo, "s");
    _ = try expectComplete(third);
    try testing.expect(!try TestRepos.existsAbsolute(ref_lock));
    try testing.expectEqualStrings(third.commit.?, (try repos.storeRef(repo, ref)).?);
    try testing.expectEqualStrings(first.commit.?, try repos.storeGit(repo, &.{ "rev-parse", try repos.arena.print("{s}^", .{third.commit.?}) }));
}

test "capture store: a worktree lock held past the deadline reports capture_locked" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const repos = try TestRepos.init(arena_state.allocator(), tmp.dir);
    defer repos.deinit();
    try repos.makeShapes("repo");
    const repo = try repos.repository("repo");
    const first = try repos.captureRepo(repo, "h");
    _ = try expectStored(first);
    const worktree_dir = try worktreeDir(repos.arena, try storeDir(repos.arena, repos.profile, repo.common_dir), repo.git_dir);
    const held = try std.Io.Dir.createFileAbsolute(testing.io, try std.Io.Dir.path.join(repos.arena, &.{ worktree_dir, "lock" }), .{ .truncate = false, .read = true });
    defer held.close(testing.io);
    try testing.expect(try held.tryLock(testing.io, .exclusive));
    const lock_path = try std.Io.Dir.path.join(repos.arena, &.{ worktree_dir, "lock" });
    for ([_]i64{ -1, 0, 50 }) |ms| {
        try testing.expectError(error.Busy, acquireLock(testing.io, lock_path, .fromNow(testing.io, .{ .clock = .awake, .raw = .fromMilliseconds(ms) }), null));
    }
    try repos.append("repo/a.txt", "more\n");
    const deadline_ms: i64 = 2_000;
    var request = repos.request(repo, "h", .{});
    request.deadline = .fromNow(testing.io, .{ .clock = .awake, .raw = .fromMilliseconds(deadline_ms) });
    const started: std.Io.Clock.Timestamp = .now(testing.io, .awake);
    const second = try capture(repos.arena, request);
    const took_ms = started.durationTo(.now(testing.io, .awake)).raw.toMilliseconds();
    try expectNotStored(second);
    try testing.expectEqual(Status.unavailable, second.status);
    try testing.expectEqual(policy.Reason.capture_locked, second.reason.?);
    try testing.expect(took_ms >= deadline_ms);
    try testing.expectEqualStrings(first.commit.?, (try repos.storeRef(repo, try repos.sessionRef(repo, "h"))).?);
}

test "capture store: a store missing its alternates is repaired and half-built stores are removed" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const repos = try TestRepos.init(arena_state.allocator(), tmp.dir);
    defer repos.deinit();
    try repos.makeShapes("repo");
    const repo = try repos.repository("repo");
    const store_dir = try storeDir(repos.arena, repos.profile, repo.common_dir);
    const leftover = try std.Io.Dir.path.join(repos.arena, &.{ store_dir, "store.git.tmp-1" });
    try TestRepos.writeAbsolute(try std.Io.Dir.path.join(repos.arena, &.{ leftover, "HEAD" }), "ref: refs/heads/main\n");
    _ = try expectStored(try repos.captureRepo(repo, "r"));
    try testing.expect(!try TestRepos.existsAbsolute(leftover));

    const alternates = try std.Io.Dir.path.join(repos.arena, &.{ try repos.store(repo), "objects", "info", "alternates" });
    try std.Io.Dir.deleteFileAbsolute(testing.io, alternates);
    try repos.append("repo/a.txt", "more\n");
    const expected = try repos.expectedTree(repo, &.{});
    try testing.expectEqualStrings(expected, try expectComplete(try repos.captureRepo(repo, "r")));
    try testing.expect(try TestRepos.existsAbsolute(alternates));
}

test "capture store: repository-local filters or attributes make a capture not comparable" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const repos = try TestRepos.init(arena_state.allocator(), tmp.dir);
    defer repos.deinit();
    try repos.makeShapes("repo");
    const repo = try repos.repository("repo");
    const plain = try repos.captureRepo(repo, "c");
    _ = try expectComplete(plain);
    try testing.expect(plain.comparable);

    _ = try repos.gitIn("repo", &.{ "config", "filter.local.clean", "cat" });
    const filtered = try repos.captureRepo(repo, "c");
    _ = try expectComplete(filtered);
    try testing.expect(!filtered.comparable);
    _ = try repos.gitIn("repo", &.{ "config", "--unset", "filter.local.clean" });

    try repos.write("repo/.git/info/attributes", "*.txt -text\n");
    const attributed = try repos.captureRepo(repo, "c");
    _ = try expectComplete(attributed);
    try testing.expect(!attributed.comparable);
}

test "capture store: a folder that cannot be read fails the capture instead of dropping its files" {
    if (std.c.getuid() == 0) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const repos = try TestRepos.init(arena_state.allocator(), tmp.dir);
    defer repos.deinit();
    try repos.makeShapes("repo");
    const repo = try repos.repository("repo");
    try repos.chmod("repo/dir", 0o000);
    defer repos.chmod("repo/dir", 0o755) catch {};
    if (std.Io.Dir.openDirAbsolute(testing.io, try repos.path("repo/dir"), .{ .iterate = true })) |opened| {
        var readable = opened;
        readable.close(testing.io);
        return error.SkipZigTest;
    } else |_| {}
    const outcome = try repos.captureRepo(repo, "u");
    try expectNotStored(outcome);
    try testing.expectEqual(Status.failed, outcome.status);
    try testing.expectEqual(policy.Reason.io_error, outcome.reason.?);
}

test "capture store: files under a folder replaced by a symlink are captured as git sees them" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const repos = try TestRepos.init(arena_state.allocator(), tmp.dir);
    defer repos.deinit();
    try repos.makeShapes("repo");
    const repo = try repos.repository("repo");
    try repos.rename("repo/dir", "repo/realdir");
    try repos.symlink("realdir", "repo/dir");
    const expected = try repos.expectedTree(repo, &.{});
    const tree = try expectComplete(try repos.captureRepo(repo, "s"));
    try testing.expectEqualStrings(expected, tree);
    try testing.expectEqualStrings("120000", (try repos.storeGit(repo, &.{ "ls-tree", tree, "dir" }))[0..6]);
}

test "capture store: a folder inside the worktree captures the whole worktree and names it" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const repos = try TestRepos.init(arena_state.allocator(), tmp.dir);
    defer repos.deinit();
    try repos.makeShapes("repo");
    const repo = try repos.repository("repo");
    const expected = try repos.expectedTree(repo, &.{});
    var inside = repo;
    inside.work_tree = try std.Io.Dir.path.join(repos.arena, &.{ repo.work_tree, "dir" });
    const outcome = try repos.captureRepo(inside, "p");
    try testing.expectEqualStrings(expected, try expectComplete(outcome));
    const named = outcome.repository orelse return error.TestExpectedRepository;
    try testing.expectEqualStrings(try io_mod.realpathAlloc(repos.arena, repo.work_tree), named.work_tree);
    try testing.expectEqualStrings(try io_mod.realpathAlloc(repos.arena, repo.git_dir), named.git_dir);
    try testing.expectEqualStrings(try repos.sessionRef(repo, "p"), outcome.ref.?);
    try testing.expectEqualStrings(outcome.commit.?, (try repos.storeRef(repo, outcome.ref.?)).?);
}

test "capture store: a folder no repository holds is unavailable, not a failed capture" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const repos = try TestRepos.init(arena_state.allocator(), tmp.dir);
    defer repos.deinit();
    const plain = try repos.arena.print("/tmp/fx-capture-not-git-{d}", .{io_mod.nanoTimestamp()});
    try std.Io.Dir.cwd().createDirPath(testing.io, plain);
    defer std.Io.Dir.cwd().deleteTree(testing.io, plain) catch {};
    var request = repos.request(.{ .work_tree = plain, .git_dir = plain, .common_dir = plain }, "n", .{});
    request.path = plain;
    const outcome = try capture(repos.arena, request);
    try expectNotStored(outcome);
    try testing.expectEqual(Status.unavailable, outcome.status);
    try testing.expectEqual(policy.Reason.not_git, outcome.reason.?);
    try testing.expect(outcome.repository == null and outcome.head == .unknown and outcome.object_format == null);
}

test "capture store: every session id fx accepts names its own ref" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const repos = try TestRepos.init(arena_state.allocator(), tmp.dir);
    defer repos.deinit();
    try repos.makeShapes("repo");
    const repo = try repos.repository("repo");
    const long = try repos.arena.alloc(u8, 255);
    @memset(long, 'z');
    var refs: std.ArrayList([]const u8) = .empty;
    for ([_][]const u8{ "session.v3", "_-UIdxIkuoLH", long }) |id| {
        const outcome = try repos.captureRepo(repo, id);
        _ = try expectComplete(outcome);
        for (refs.items) |other| try testing.expect(!std.mem.eql(u8, other, outcome.ref.?));
        try refs.append(repos.arena, outcome.ref.?);
        try testing.expectEqualStrings(outcome.commit.?, (try repos.storeRef(repo, outcome.ref.?)).?);
    }
}

test "capture store: every folder the capture creates is private" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const repos = try TestRepos.init(arena_state.allocator(), tmp.dir);
    defer repos.deinit();
    try repos.makeShapes("repo");
    const repo = try repos.repository("repo");
    _ = try expectStored(try repos.captureRepo(repo, "v"));
    const store_dir = try storeDir(repos.arena, repos.profile, repo.common_dir);
    const worktree_dir = try worktreeDir(repos.arena, store_dir, repo.git_dir);
    for ([_][]const u8{
        try std.Io.Dir.path.join(repos.arena, &.{ repos.profile, "captures" }),
        store_dir,
        try repos.store(repo),
        worktree_dir,
        try std.Io.Dir.path.join(repos.arena, &.{ worktree_dir, "scratch" }),
    }) |dir| {
        const stat = try std.Io.Dir.cwd().statFile(testing.io, dir, .{ .follow_symlinks = false });
        try testing.expectEqual(@as(std.posix.mode_t, 0o700), stat.permissions.toMode() & 0o777);
    }
}

test "capture store: a case-only rename on a case-insensitive disk matches the user's git" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const repos = try TestRepos.init(arena_state.allocator(), tmp.dir);
    defer repos.deinit();
    try repos.makeShapes("repo");
    if (!try repos.exists("repo/A.TXT")) return error.SkipZigTest;
    const repo = try repos.repository("repo");
    try repos.rename("repo/a.txt", "repo/A.txt");
    const expected = try repos.expectedTree(repo, &.{});
    try testing.expectEqualStrings(expected, try expectComplete(try repos.captureRepo(repo, "case")));
}

test "capture store: another spelling of the same repository reaches the same store and ref" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const repos = try TestRepos.init(arena_state.allocator(), tmp.dir);
    defer repos.deinit();
    try repos.makeShapes("repo");
    const repo = try repos.repository("repo");
    try repos.symlink(repos.root, "alias");
    const alias = try repos.path("alias");
    const spelled: Repository = .{
        .work_tree = try std.Io.Dir.path.join(repos.arena, &.{ alias, "repo" }),
        .git_dir = try std.Io.Dir.path.join(repos.arena, &.{ alias, "repo", ".git" }),
        .common_dir = try std.Io.Dir.path.join(repos.arena, &.{ alias, "repo", ".git" }),
    };
    const first = try repos.captureRepo(repo, "a");
    _ = try expectStored(first);
    try repos.append("repo/a.txt", "more\n");
    const second = try repos.captureRepo(spelled, "a");
    _ = try expectStored(second);
    try testing.expectEqualStrings(second.commit.?, (try repos.storeRef(repo, try repos.sessionRef(repo, "a"))).?);
    try testing.expectEqualStrings(first.commit.?, try repos.storeGit(repo, &.{ "rev-parse", try repos.arena.print("{s}^", .{second.commit.?}) }));
}

test "capture store: only what git treats as a nested repository is left out" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const repos = try TestRepos.init(arena_state.allocator(), tmp.dir);
    defer repos.deinit();
    try repos.makeShapes("repo");
    try std.Io.Dir.cwd().createDirPath(testing.io, try repos.path("repo/plain/.git"));
    try repos.write("repo/plain/file.txt", "plain\n");
    _ = try repos.gitIn("repo/dir", &.{ "init", "-q", "-b", "main" });
    const repo = try repos.repository("repo");
    const expected = try repos.expectedTree(repo, &.{});
    const outcome = try repos.captureRepo(repo, "g");
    try testing.expectEqualStrings(expected, try expectComplete(outcome));
    try testing.expect(outcome.comparable);
}

test "capture store: precomposed Unicode with a non-ASCII untracked name lists with git" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const repos = try TestRepos.init(arena_state.allocator(), tmp.dir);
    defer repos.deinit();
    try repos.makeShapes("repo");
    _ = try repos.gitIn("repo", &.{ "config", "core.precomposeUnicode", "true" });
    try repos.write("repo/caf\xc3\xa9.txt", "new\n");
    const repo = try repos.repository("repo");
    const expected = try repos.expectedTree(repo, &.{});
    const outcome = try repos.captureRepo(repo, "u");
    try testing.expectEqualStrings(expected, try expectComplete(outcome));
    try testing.expectEqual(@as(?Listing, .git), outcome.listing);
}

test "capture store: a store folder left without HEAD by an interrupted removal is replaced" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const repos = try TestRepos.init(arena_state.allocator(), tmp.dir);
    defer repos.deinit();
    try repos.makeShapes("repo");
    const repo = try repos.repository("repo");
    try TestRepos.writeAbsolute(try std.Io.Dir.path.join(repos.arena, &.{ try repos.store(repo), "objects", "leftover" }), "x");
    const expected = try repos.expectedTree(repo, &.{});
    try testing.expectEqualStrings(expected, try expectComplete(try repos.captureRepo(repo, "h")));
    try testing.expect(!try TestRepos.existsAbsolute(try std.Io.Dir.path.join(repos.arena, &.{ try repos.store(repo), "objects", "leftover" })));
}

test "capture store: the partial reason is the most telling exclusion, whatever the paths' order" {
    const Ex = policy.Exclusion;
    try testing.expectEqual(@as(?policy.Reason, .inconsistent), lossReason(&[_]Ex{
        .{ .path = "a", .reason = .submodule },
        .{ .path = "b", .reason = .sensitive },
        .{ .path = "c", .reason = .missing },
    }));
    try testing.expectEqual(@as(?policy.Reason, .file_limit), lossReason(&[_]Ex{
        .{ .path = ".env", .reason = .sensitive },
        .{ .path = "z", .reason = .file_limit },
    }));
    try testing.expectEqual(@as(?policy.Reason, .sensitive), lossReason(&[_]Ex{
        .{ .path = "a", .reason = .submodule },
        .{ .path = "b", .reason = .sensitive },
    }));
    try testing.expectEqual(@as(?policy.Reason, null), lossReason(&[_]Ex{}));
}

const record_oid = "0123456789abcdef0123456789abcdef01234567";

fn parseRecord(bytes: []const u8) !std.json.Parsed(std.json.Value) {
    try testing.expect(std.mem.findScalar(u8, bytes, '\n') == null);
    try testing.expect(bytes.len <= 256 * 1024);
    return std.json.parseFromSlice(std.json.Value, testing.allocator, bytes, .{});
}

test "capture store: the record of a capture names its repository, ref, head and tree" {
    const outcome: Outcome = .{
        .status = .partial,
        .reason = .sensitive,
        .repository = .{ .work_tree = "/Users/example/repo", .git_dir = "/Users/example/repo/.git", .common_dir = "/Users/example/repo/.git" },
        .ref = "refs/fx/sessions/00/11",
        .head = .{ .commit = record_oid },
        .object_format = .sha1,
        .listing = .indexer,
        .index = .copied,
        .tree = record_oid,
        .commit = record_oid,
        .excluded = &.{.{ .path = ".env", .reason = .sensitive }},
    };
    const bytes = try encodeRecord(testing.allocator, .end, outcome);
    defer testing.allocator.free(bytes);
    const parsed = try parseRecord(bytes);
    defer parsed.deinit();
    const o = parsed.value.object;
    try testing.expectEqual(@as(i64, 1), o.get("v").?.integer);
    try testing.expectEqualStrings("end", o.get("phase").?.string);
    try testing.expectEqualStrings("partial", o.get("status").?.string);
    try testing.expectEqualStrings("sensitive", o.get("reason").?.string);
    try testing.expectEqualStrings("/Users/example/repo", o.get("work_tree").?.string);
    try testing.expectEqualStrings("refs/fx/sessions/00/11", o.get("ref").?.string);
    try testing.expectEqualStrings("commit", o.get("head_state").?.string);
    try testing.expectEqualStrings(record_oid, o.get("head").?.string);
    try testing.expectEqualStrings(record_oid, o.get("tree").?.string);
    try testing.expectEqualStrings("sha1", o.get("object_format").?.string);
    try testing.expectEqualStrings("indexer", o.get("listing").?.string);
    try testing.expectEqualStrings("copied", o.get("index").?.string);
    const excluded = o.get("excluded").?.object;
    try testing.expectEqual(@as(i64, 1), excluded.get("total").?.integer);
    try testing.expectEqual(@as(i64, 1), excluded.get("by_reason").?.object.get("sensitive").?.integer);
    try testing.expectEqualStrings(".env", excluded.get("sample").?.array.items[0].object.get("path").?.string);
}

test "capture store: a record never claims what the capture did not see" {
    const early = try encodeRecord(testing.allocator, .start, .{ .status = .unavailable, .reason = .not_git });
    defer testing.allocator.free(early);
    const parsed = try parseRecord(early);
    defer parsed.deinit();
    const o = parsed.value.object;
    try testing.expectEqualStrings("unknown", o.get("head_state").?.string);
    for ([_][]const u8{ "head", "tree", "commit", "object_format", "listing", "index", "work_tree", "ref" }) |field| {
        try testing.expectEqual(std.json.Value.null, o.get(field).?);
    }
    const unborn = try encodeRecord(testing.allocator, .start, .{ .status = .complete, .head = .unborn, .object_format = .sha1, .tree = record_oid, .commit = record_oid });
    defer testing.allocator.free(unborn);
    const born = try parseRecord(unborn);
    defer born.deinit();
    try testing.expectEqualStrings("unborn", born.value.object.get("head_state").?.string);
}

test "capture store: a record refuses an outcome that contradicts itself" {
    const invalid = [_]Outcome{
        .{ .status = .complete, .object_format = .sha1 },
        .{ .status = .complete, .reason = .timeout, .object_format = .sha1, .tree = record_oid, .commit = record_oid },
        .{ .status = .unavailable, .reason = .not_git, .object_format = .sha1, .tree = record_oid },
        .{ .status = .failed },
        .{ .status = .partial, .object_format = .sha1, .tree = record_oid, .commit = record_oid },
        .{ .status = .partial, .reason = .not_git, .object_format = .sha1, .tree = record_oid, .commit = record_oid },
        .{ .status = .unavailable, .reason = .sensitive },
        .{ .status = .failed, .reason = .file_limit },
        .{ .status = .complete, .object_format = .sha1, .tree = "not-an-oid", .commit = record_oid },
        .{ .status = .complete, .object_format = .sha256, .tree = record_oid, .commit = record_oid },
        .{ .status = .complete, .tree = record_oid, .commit = record_oid },
        .{ .status = .failed, .reason = .io_error, .head = .{ .commit = "zz" }, .object_format = .sha1 },
        .{ .status = .partial, .reason = .budget, .object_format = .sha1, .tree = record_oid, .commit = record_oid },
        .{ .status = .partial, .reason = .untracked_timeout, .object_format = .sha1, .tree = record_oid, .commit = record_oid },
    };
    for (invalid) |outcome| try testing.expectError(error.InvalidOutcome, encodeRecord(testing.allocator, .end, outcome));
    const valid = [_]Outcome{
        .{ .status = .failed, .reason = .io_error },
        .{ .status = .failed, .reason = .invalid_request },
        .{ .status = .failed, .reason = .inconsistent },
        .{ .status = .unavailable, .reason = .budget },
        .{ .status = .unavailable, .reason = .capture_locked },
        .{ .status = .unavailable, .reason = .untracked_timeout },
    };
    for (valid) |outcome| {
        const bytes = try encodeRecord(testing.allocator, .end, outcome);
        testing.allocator.free(bytes);
    }
}

test "capture store: a record of thousands of exclusions and names that are not UTF-8 stays one small JSON line" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var excluded: std.ArrayList(policy.Exclusion) = .empty;
    try excluded.append(arena, .{ .path = "caf\xe9.txt", .reason = .file_limit });
    try excluded.append(arena, .{ .path = "\xff\xfe", .reason = .sensitive });
    for (0..5000) |i| {
        const long = try arena.alloc(u8, 4000);
        @memset(long, 'p');
        try excluded.append(arena, .{ .path = try arena.print("{d}/{s}", .{ i, long }), .reason = .file_limit });
    }
    const bytes = try encodeRecord(testing.allocator, .end, .{
        .status = .partial,
        .reason = .file_limit,
        .object_format = .sha1,
        .tree = record_oid,
        .commit = record_oid,
        .excluded = excluded.items,
    });
    defer testing.allocator.free(bytes);
    try testing.expect(bytes.len <= max_sample_bytes + 4096);
    const parsed = try parseRecord(bytes);
    defer parsed.deinit();
    const out = parsed.value.object.get("excluded").?.object;
    try testing.expectEqual(@as(i64, 5002), out.get("total").?.integer);
    try testing.expectEqual(@as(i64, 5001), out.get("by_reason").?.object.get("file_limit").?.integer);
    try testing.expect(out.get("sample_truncated").?.bool);
    const sample = out.get("sample").?.array.items;
    try testing.expect(sample.len >= 2 and sample.len <= max_sample_paths);
    try testing.expectEqualStrings("636166e92e747874", sample[0].object.get("path_hex").?.string);
    try testing.expectEqual(std.json.Value.null, sample[0].object.get("path").?);
    try testing.expectEqualStrings("fffe", sample[1].object.get("path_hex").?.string);
}

fn encodeRecordCase(alloc: Allocator) !void {
    const bytes = try encodeRecord(alloc, .start, .{
        .status = .partial,
        .reason = .sensitive,
        .object_format = .sha1,
        .tree = record_oid,
        .commit = record_oid,
        .excluded = &.{ .{ .path = ".env", .reason = .sensitive }, .{ .path = "\xff", .reason = .file_limit } },
    });
    alloc.free(bytes);
}

test "capture store: encoding a record releases its memory at every failure point" {
    try testing.checkAllAllocationFailures(@import("../shared/testing_allocator.zig").no_resize, encodeRecordCase, .{});
}

test "capture store: a capture over the untracked limit encodes into a record the session takes" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const repos = try TestRepos.init(arena_state.allocator(), tmp.dir);
    defer repos.deinit();
    try repos.makeShapes("repo");
    for (0..1200) |i| try repos.write(try repos.arena.print("repo/many/{d:0>4}.txt", .{i}), "x\n");
    const repo = try repos.repository("repo");
    const outcome = try repos.captureRepo(repo, "big");
    _ = try expectStored(outcome);
    try testing.expectEqual(Status.partial, outcome.status);
    const bytes = try encodeRecord(testing.allocator, .end, outcome);
    defer testing.allocator.free(bytes);
    const parsed = try parseRecord(bytes);
    defer parsed.deinit();
    const out = parsed.value.object.get("excluded").?.object;
    try testing.expectEqual(@as(i64, @intCast(outcome.excluded.len)), out.get("total").?.integer);
    try testing.expect(out.get("by_reason").?.object.get("file_limit").?.integer > 0);
}

test "capture store: credential files are left out whatever their case, and an ordinary config.json is kept" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const repos = try TestRepos.init(arena_state.allocator(), tmp.dir);
    defer repos.deinit();
    try repos.initRepo("secrets");
    try repos.write("secrets/readme.txt", "readme\n");
    _ = try repos.gitIn("secrets", &.{ "add", "-A" });
    try repos.commit("secrets", "base");
    const sensitive = [_][]const u8{ ".ENV", "ID_RSA", "Credentials", ".docker/config.json", ".aws/credentials" };
    for (sensitive) |name| try repos.write(try repos.in("secrets", name), "SECRET=1\n");
    try repos.write("secrets/config.json", "{}\n");
    const repo = try repos.repository("secrets");
    const expected = try repos.expectedTree(repo, &sensitive);

    const outcome = try repos.captureRepo(repo, "secrets");
    const tree = try expectStored(outcome);
    try testing.expectEqualStrings(expected, tree);
    try testing.expectEqual(Status.partial, outcome.status);
    try testing.expectEqual(policy.Reason.sensitive, outcome.reason.?);
    for (sensitive) |name| {
        try expectExcluded(outcome, name, .sensitive);
        try testing.expect(!try repos.treeHas(repo, tree, name));
    }
    try testing.expectEqual(sensitive.len, outcome.excluded.len);
    try testing.expectEqualStrings("{}", try repos.storedFile(repo, tree, "config.json"));
}

test "capture store: the untracked listing reports untracked_timeout at once when the deadline has passed" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const repos = try TestRepos.init(arena_state.allocator(), tmp.dir);
    defer repos.deinit();
    try repos.initRepo("repo");
    try repos.write("repo/new.txt", "new\n");
    const repo = try repos.repository("repo");
    const ready = switch (try safe_git.prepareWithin(repos.arena, repo.work_tree, .{})) {
        .ready => |value| value,
        .refused => return error.TestUnexpectedRefusal,
    };
    const facts = switch (try safe_git.repositoryFacts(repos.arena, ready, repo.work_tree, .{})) {
        .ok => |value| value,
        .failed => return error.TestExpectedFacts,
    };
    var tracked: std.StringHashMapUnmanaged(Staged) = .empty;
    var outcome: Outcome = .{ .status = .complete };

    const later: std.Io.Clock.Timestamp = .fromNow(testing.io, .{ .clock = .awake, .raw = .fromMilliseconds(test_deadline_ms) });
    const listed = try listUntracked(repos.arena, testing.allocator, ready, facts, null, .{ .deadline = later }, &tracked, &outcome);
    try testing.expect(listed == .listed);
    try testing.expectEqual(@as(?Listing, .indexer), outcome.listing);

    const expired: std.Io.Clock.Timestamp = .fromNow(testing.io, .{ .clock = .awake, .raw = .fromMilliseconds(-1) });
    const started: std.Io.Clock.Timestamp = .now(testing.io, .awake);
    outcome = .{ .status = .complete };
    const stopped = try listUntracked(repos.arena, testing.allocator, ready, facts, null, .{ .deadline = expired }, &tracked, &outcome);
    const took_ms = started.durationTo(.now(testing.io, .awake)).raw.toMilliseconds();
    try testing.expect(stopped == .stopped);
    try testing.expect(outcome.listing == null);
    try testing.expect(took_ms < 200);
    const record = try encodeRecord(testing.allocator, .start, withFailure(outcome, .unavailable, .untracked_timeout));
    testing.allocator.free(record);
}

test "capture store: a cancel during the untracked listing reports cancelled, not untracked_timeout" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const repos = try TestRepos.init(arena_state.allocator(), tmp.dir);
    defer repos.deinit();
    try repos.initRepo("repo");
    try repos.write("repo/new.txt", "new\n");
    const repo = try repos.repository("repo");
    const ready = switch (try safe_git.prepareWithin(repos.arena, repo.work_tree, .{})) {
        .ready => |value| value,
        .refused => return error.TestUnexpectedRefusal,
    };
    const facts = switch (try safe_git.repositoryFacts(repos.arena, ready, repo.work_tree, .{})) {
        .ok => |value| value,
        .failed => return error.TestExpectedFacts,
    };
    var tracked: std.StringHashMapUnmanaged(Staged) = .empty;
    var outcome: Outcome = .{ .status = .complete };

    var cancel: std.atomic.Value(bool) = .init(true);
    const later: std.Io.Clock.Timestamp = .fromNow(testing.io, .{ .clock = .awake, .raw = .fromMilliseconds(test_deadline_ms) });
    const listed = try listUntracked(repos.arena, testing.allocator, ready, facts, null, .{ .deadline = later, .cancel = &cancel }, &tracked, &outcome);
    try testing.expect(listed == .cancelled);
}

test "capture store: a running untracked scan is ended at the deadline by its stop time" {
    var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const repos = try TestRepos.init(arena_state.allocator(), tmp.dir);
    defer repos.deinit();
    try repos.initRepo("big");
    var folder = try std.Io.Dir.cwd().openDir(testing.io, try repos.path("big"), .{});
    defer folder.close(testing.io);
    const file_count = running_scan_files;
    var name_buf: [64]u8 = undefined;
    for (0..file_count) |i| {
        if (i % 100 == 0) try folder.createDirPath(testing.io, try std.mem.print(&name_buf, "d{d}", .{i / 100}));
        try folder.writeFile(testing.io, .{ .sub_path = try std.mem.print(&name_buf, "d{d}/f{d}", .{ i / 100, i }), .data = "" });
    }
    const repo = try repos.repository("big");
    const ready = switch (try safe_git.prepareWithin(repos.arena, repo.work_tree, .{})) {
        .ready => |value| value,
        .refused => return error.TestUnexpectedRefusal,
    };
    const facts = switch (try safe_git.repositoryFacts(repos.arena, ready, repo.work_tree, .{})) {
        .ok => |value| value,
        .failed => return error.TestExpectedFacts,
    };
    var tracked: std.StringHashMapUnmanaged(Staged) = .empty;

    var full_ms: i64 = std.math.maxInt(i64);
    for (0..3) |_| {
        var outcome: Outcome = .{ .status = .complete };
        const later: std.Io.Clock.Timestamp = .fromNow(testing.io, .{ .clock = .awake, .raw = .fromMilliseconds(60_000) });
        const started: std.Io.Clock.Timestamp = .now(testing.io, .awake);
        const listed = try listUntracked(repos.arena, testing.allocator, ready, facts, null, .{ .deadline = later }, &tracked, &outcome);
        full_ms = @min(full_ms, started.durationTo(.now(testing.io, .awake)).raw.toMilliseconds());
        try testing.expectEqual(file_count, listed.listed.files.len);
        try testing.expectEqual(@as(?Listing, .indexer), outcome.listing);
    }

    const budget_ms = @max(10, @divTrunc(full_ms, 10));
    var outcome: Outcome = .{ .status = .complete };
    const deadline: std.Io.Clock.Timestamp = .fromNow(testing.io, .{ .clock = .awake, .raw = .fromMilliseconds(budget_ms) });
    const started: std.Io.Clock.Timestamp = .now(testing.io, .awake);
    const stopped = try listUntracked(repos.arena, testing.allocator, ready, facts, null, .{ .deadline = deadline }, &tracked, &outcome);
    const took_ms = started.durationTo(.now(testing.io, .awake)).raw.toMilliseconds();
    if (took_ms >= @divTrunc(full_ms, 2)) std.debug.print("running scan: full_ms={d} budget_ms={d} took_ms={d}\n", .{ full_ms, budget_ms, took_ms });
    try testing.expect(stopped == .stopped);
    try testing.expect(outcome.listing == null);
    try testing.expect(took_ms >= budget_ms);
    try testing.expect(took_ms < @divTrunc(full_ms, 2));
}

const running_scan_files: usize = 100_000;

test "capture store: a .git that is a symlink or a gitdir file into another repository is unavailable as foreign_git_dir" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const repos = try TestRepos.init(arena_state.allocator(), tmp.dir);
    defer repos.deinit();
    try repos.makeShapes("other");
    const other = try repos.repository("other");
    try repos.write("linked/mine.txt", "mine\n");
    try repos.symlink(try std.Io.Dir.path.join(repos.arena, &.{ other.work_tree, ".git" }), "linked/.git");
    try repos.write("pointer/mine.txt", "mine\n");
    try repos.write("pointer/.git", try repos.arena.print("gitdir: {s}/.git\n", .{other.work_tree}));
    const before = try repos.userState(other);

    for ([_][]const u8{ "linked", "pointer" }) |name| {
        const folder = try io_mod.realpathAlloc(repos.arena, try repos.path(name));
        const outcome = try capture(repos.arena, repos.request(.{ .work_tree = folder, .git_dir = "", .common_dir = "" }, "foreign", .{}));
        try expectNotStored(outcome);
        try testing.expectEqual(Status.unavailable, outcome.status);
        try testing.expectEqual(policy.Reason.foreign_git_dir, outcome.reason.?);
        try testing.expect(outcome.head == .unknown);
        try testing.expect(outcome.ref == null);
        try testing.expect(outcome.repository == null);
        const record = try encodeRecord(testing.allocator, .start, outcome);
        testing.allocator.free(record);
    }
    try testing.expectEqualStrings("", try repos.storeRefs(other));
    try testing.expectEqualStrings(before, try repos.userState(other));

    try std.Io.Dir.cwd().createDirPath(testing.io, try repos.path("separate"));
    _ = try repos.gitIn("separate", &.{ "init", "-q", "-b", "main", "--separate-git-dir", try repos.path("separate-git") });
    try repos.write("separate/a.txt", "a\n");
    const separate = try repos.repository("separate");
    _ = try expectComplete(try repos.captureRepo(separate, "own"));
}

test "capture store: a gitdir file into another checkout's separate git directory never shares that checkout's chain" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const repos = try TestRepos.init(arena_state.allocator(), tmp.dir);
    defer repos.deinit();
    try std.Io.Dir.cwd().createDirPath(testing.io, try repos.path("other"));
    _ = try repos.gitIn("other", &.{ "init", "-q", "-b", "main", "--separate-git-dir", try repos.path("other-git") });
    try repos.write("other/a.txt", "other\n");
    _ = try repos.gitIn("other", &.{ "add", "-A" });
    try repos.commit("other", "base");
    const other = try repos.repository("other");
    const own = try repos.captureRepo(other, "s");
    _ = try expectComplete(own);

    try repos.write("pointer/mine.txt", "mine\n");
    try repos.write("pointer/.git", try repos.arena.print("gitdir: {s}\n", .{try repos.path("other-git")}));
    const folder = try io_mod.realpathAlloc(repos.arena, try repos.path("pointer"));
    const pointed = try capture(repos.arena, repos.request(.{ .work_tree = folder, .git_dir = "", .common_dir = "" }, "s", .{}));
    const pointed_tree = try expectStored(pointed);
    try testing.expectEqualStrings(folder, pointed.repository.?.work_tree);
    try testing.expect(!std.mem.eql(u8, own.ref.?, pointed.ref.?));
    try testing.expectEqualStrings(own.commit.?, (try repos.storeRef(other, own.ref.?)).?);
    try testing.expectEqualStrings("1", try repos.storeGit(other, &.{ "rev-list", "--count", pointed.commit.? }));
    const store_dir = try storeDir(repos.arena, repos.profile, other.common_dir);
    try testing.expect(!std.mem.eql(u8, try worktreeDir(repos.arena, store_dir, try worktreeIdentity(repos.arena, other)), try worktreeDir(repos.arena, store_dir, try worktreeIdentity(repos.arena, pointed.repository.?))));
    try testing.expect(try repos.treeHas(other, pointed_tree, "mine.txt"));

    try repos.append("other/a.txt", "more\n");
    const next = try repos.captureRepo(other, "s");
    _ = try expectComplete(next);
    try testing.expectEqualStrings(own.commit.?, try repos.storeGit(other, &.{ "rev-parse", try repos.arena.print("{s}^", .{next.commit.?}) }));
    try testing.expect(try repos.treeHas(other, next.tree.?, "a.txt"));
    try testing.expect(!try repos.treeHas(other, next.tree.?, "mine.txt"));
}

test "capture store: a user's index that is a pipe is rebuilt from HEAD, never opened" {
    if (!builtin.link_libc) return error.SkipZigTest;
    defer {
        test_hooks.first_capture_budget_ms_override = null;
        test_hooks.expire_run_deadline_at_setup = false;
    }
    const resolve_budget_ms: i64 = 1_500;
    const pipe_budget_ms: i64 = 1_500;
    const pipe_guard_ms: i64 = 4_000;
    test_hooks.first_capture_budget_ms_override = pipe_budget_ms;
    test_hooks.expire_run_deadline_at_setup = true;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const repos = try TestRepos.init(arena_state.allocator(), tmp.dir);
    defer repos.deinit();
    try repos.makeShapes("repo");
    const repo = try repos.repository("repo");
    const index = try std.Io.Dir.path.join(repos.arena, &.{ repo.git_dir, "index" });
    try replaceWithFifo(repos, index);
    const outcome, const took_ms = try captureBesideFifo(repos, repo, index, resolve_budget_ms, pipe_guard_ms);
    try testing.expect(took_ms < pipe_guard_ms);
    try testing.expectEqual(@as(?IndexStart, .rebuilt), outcome.index);
}

test "capture store: a linked worktree's gitdir record that is a pipe is never opened" {
    if (!builtin.link_libc) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const repos = try TestRepos.init(arena_state.allocator(), tmp.dir);
    defer repos.deinit();
    try repos.makeShapes("repo");
    _ = try repos.gitIn("repo", &.{ "worktree", "add", "-q", "-b", "wt", try repos.path("linked") });
    const linked = try repos.repository("linked");
    const gitdir = try std.Io.Dir.path.join(repos.arena, &.{ linked.git_dir, "gitdir" });
    try replaceWithFifo(repos, gitdir);
    const outcome, const took_ms = try captureBesideFifo(repos, linked, gitdir, 2000, fifo_guard_ms);
    try testing.expect(took_ms < fifo_guard_ms);
    try expectNotStored(outcome);
    try testing.expectEqual(policy.Reason.foreign_git_dir, outcome.reason.?);
}

test "capture store: creating the store runs on its own budget, so a slow first setup still captures" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const repos = try TestRepos.init(arena_state.allocator(), tmp.dir);
    defer repos.deinit();
    try repos.makeShapes("repo");
    try repos.write("repo/new.txt", "new\n");
    const repo = try repos.repository("repo");
    const store_dir = try storeDir(repos.arena, repos.profile, repo.common_dir);
    try std.Io.Dir.cwd().createDirPath(testing.io, store_dir);
    const held = try std.Io.Dir.createFileAbsolute(testing.io, try std.Io.Dir.path.join(repos.arena, &.{ store_dir, "init.lock" }), .{ .truncate = false, .read = true });
    try testing.expect(try held.tryLock(testing.io, .exclusive));
    const Release = struct {
        fn run(file: std.Io.File) void {
            io_mod.sleep(2000 * std.time.ns_per_ms);
            file.close(testing.io);
        }
    };
    const releaser = try std.Thread.spawn(.{}, Release.run, .{held});
    defer releaser.join();

    var request = repos.request(repo, "setup", .{});
    request.deadline = .fromNow(testing.io, .{ .clock = .awake, .raw = .fromMilliseconds(1500) });
    const outcome = try capture(repos.arena, request);
    _ = try expectComplete(outcome);
    try testing.expectEqual(@as(?IndexStart, .copied), outcome.index);
    try testing.expect(try repos.treeHas(repo, outcome.tree.?, "new.txt"));
}
test "capture store: a store or capture index whose check fails fails the capture and keeps the store" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const repos = try TestRepos.init(arena_state.allocator(), tmp.dir);
    defer repos.deinit();
    defer test_hooks.access_denied_suffix = null;
    try repos.makeShapes("repo");
    const repo = try repos.repository("repo");
    const first = try repos.captureRepo(repo, "s");
    _ = try expectComplete(first);
    const ref = try repos.sessionRef(repo, "s");
    const store_dir = try storeDir(repos.arena, repos.profile, repo.common_dir);
    const index = try std.Io.Dir.path.join(repos.arena, &.{ try worktreeDir(repos.arena, store_dir, try worktreeIdentity(repos.arena, repo)), "index" });
    const index_before = try TestRepos.readAbsolute(repos.arena, index);
    try repos.append("repo/a.txt", "more\n");

    for ([_][]const u8{ "store.git/HEAD", index }) |suffix| {
        test_hooks.access_denied_suffix = suffix;
        const failed = try repos.captureRepo(repo, "s");
        test_hooks.access_denied_suffix = null;
        try expectNotStored(failed);
        try testing.expectEqual(Status.failed, failed.status);
        try testing.expectEqual(policy.Reason.io_error, failed.reason.?);
        try testing.expectEqualStrings(first.commit.?, (try repos.storeRef(repo, ref)).?);
        try testing.expectEqualStrings(index_before, try TestRepos.readAbsolute(repos.arena, index));
    }
    var dir = try std.Io.Dir.openDirAbsolute(testing.io, store_dir, .{ .iterate = true });
    defer dir.close(testing.io);
    var entries = dir.iterate();
    while (try entries.next(testing.io)) |entry| try testing.expect(!std.mem.startsWith(u8, entry.name, "store.git.tmp-"));
    const next = try repos.captureRepo(repo, "s");
    _ = try expectComplete(next);
    try testing.expectEqualStrings(first.commit.?, try repos.storeGit(repo, &.{ "rev-parse", try repos.arena.print("{s}^", .{next.commit.?}) }));
}

test "capture store: a copy that runs out of time keeps its packs, so the next capture on the same budget finishes" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const repos = try TestRepos.init(arena_state.allocator(), tmp.dir);
    defer repos.deinit();
    defer {
        test_hooks.copy_batch_objects = null;
        test_hooks.copy_packs_before_timeout = null;
        test_hooks.first_budget = null;
    }
    try repos.initRepo("repo");
    var file: usize = 0;
    while (file < 40) : (file += 1) {
        try repos.write(try repos.arena.print("repo/d{d}/f{d}.txt", .{ file % 4, file }), try repos.arena.print("file {d}\n", .{file}));
    }
    _ = try repos.gitIn("repo", &.{ "add", "-A" });
    try repos.commit("repo", "base");
    const repo = try repos.repository("repo");
    const ref = try repos.sessionRef(repo, "s");
    test_hooks.copy_batch_objects = 4;
    test_hooks.copy_packs_before_timeout = 4;

    const one = try repos.captureRepo(repo, "s");
    try expectNotStored(one);
    try testing.expectEqual(policy.Reason.timeout, one.reason.?);
    try testing.expectEqual(@as(usize, 16), test_hooks.copied_objects);
    try testing.expect((try repos.storeRef(repo, ref)) == null);
    const two = try repos.captureRepo(repo, "s");
    try expectNotStored(two);
    try testing.expectEqual(policy.Reason.timeout, two.reason.?);
    try testing.expectEqual(@as(?bool, true), test_hooks.first_budget);
    try testing.expectEqual(@as(usize, 16), test_hooks.copied_objects);
    const three = try repos.captureRepo(repo, "s");
    const tree = try expectComplete(three);
    try testing.expectEqual(@as(?bool, true), test_hooks.first_budget);
    try testing.expectEqual(@as(usize, 13), test_hooks.copied_objects);
    try testing.expectEqualStrings(three.commit.?, (try repos.storeRef(repo, ref)).?);
    try testing.expect(try repos.storeAloneHas(repo, tree));
    file = 0;
    while (file < 40) : (file += 1) {
        try testing.expect(try repos.storeAloneHas(repo, try repos.arena.print("{s}:d{d}/f{d}.txt", .{ tree, file % 4, file })));
    }
    try repos.append("repo/d0/f0.txt", "more\n");
    _ = try expectComplete(try repos.captureRepo(repo, "s"));
    try testing.expectEqual(@as(?bool, false), test_hooks.first_budget);
}

fn progressPath(repos: TestRepos, repo: Repository) ![]const u8 {
    const dir = try worktreeDir(repos.arena, try storeDir(repos.arena, repos.profile, repo.common_dir), try worktreeIdentity(repos.arena, repo));
    return std.Io.Dir.path.join(repos.arena, &.{ dir, worktree_progress_name });
}

fn catchUpOf(repos: TestRepos, repo: Repository) !?CatchUp {
    const path = try progressPath(repos, repo);
    if (!try TestRepos.existsAbsolute(path)) return null;
    return CatchUp.parse(try std.Io.Dir.cwd().readFileAlloc(testing.io, path, repos.arena, .limited(64)));
}

fn catchUpCount(repos: TestRepos, repo: Repository) !?usize {
    return if (try catchUpOf(repos, repo)) |progress| progress.done else null;
}

fn resetIndexHooks() void {
    test_hooks.index_time_left_ms = null;
    test_hooks.index_batch_paths = null;
    test_hooks.index_batches_before_timeout = null;
    test_hooks.index_pass_timeouts = 0;
}

test "capture store: an index pass that runs out of time catches up in batches that keep their work, so a later capture lands" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const repos = try TestRepos.init(arena_state.allocator(), tmp.dir);
    defer repos.deinit();
    defer resetIndexHooks();
    try repos.initRepo("repo");
    var file: usize = 0;
    while (file < 40) : (file += 1) {
        try repos.write(try repos.arena.print("repo/f{d:0>2}.txt", .{file}), try repos.arena.print("file {d}\n", .{file}));
    }
    _ = try repos.gitIn("repo", &.{ "add", "-A" });
    try repos.commit("repo", "base");
    const repo = try repos.repository("repo");
    const ref = try repos.sessionRef(repo, "s");
    const first = try repos.captureRepo(repo, "s");
    _ = try expectComplete(first);
    try testing.expect((try catchUpCount(repos, repo)) == null);

    file = 0;
    while (file < 40) : (file += 1) try repos.append(try repos.arena.print("repo/f{d:0>2}.txt", .{file}), "changed\n");
    test_hooks.index_pass_timeouts = 1;
    test_hooks.index_batch_paths = 4;
    test_hooks.index_batches_before_timeout = 3;

    const one = try repos.captureRepo(repo, "s");
    try expectNotStored(one);
    try testing.expectEqual(policy.Reason.timeout, one.reason.?);
    try testing.expectEqual(@as(?usize, 0), try catchUpCount(repos, repo));
    try testing.expectEqualStrings(first.commit.?, (try repos.storeRef(repo, ref)).?);

    for ([_]usize{ 12, 24, 36 }) |expected| {
        const outcome = try repos.captureRepo(repo, "s");
        try expectNotStored(outcome);
        try testing.expectEqual(policy.Reason.timeout, outcome.reason.?);
        try testing.expectEqual(@as(usize, 12), test_hooks.index_batched_paths);
        try testing.expectEqual(@as(?usize, expected), try catchUpCount(repos, repo));
    }

    const landed = try repos.captureRepo(repo, "s");
    const tree = try expectComplete(landed);
    try testing.expectEqual(@as(usize, 4), test_hooks.index_batched_paths);
    try testing.expectEqualStrings(try repos.expectedTree(repo, &.{}), tree);
    try testing.expectEqualStrings(landed.commit.?, (try repos.storeRef(repo, ref)).?);
    try testing.expect((try catchUpCount(repos, repo)) == null);

    try repos.append("repo/f00.txt", "more\n");
    _ = try expectComplete(try repos.captureRepo(repo, "s"));
    try testing.expectEqual(@as(usize, 0), test_hooks.index_batched_paths);
}

test "capture store: a catching-up index keeps its progress when only the pass after its batches runs out of time" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const repos = try TestRepos.init(arena_state.allocator(), tmp.dir);
    defer repos.deinit();
    defer resetIndexHooks();
    try repos.initRepo("repo");
    var file: usize = 0;
    while (file < 8) : (file += 1) {
        try repos.write(try repos.arena.print("repo/f{d}.txt", .{file}), try repos.arena.print("file {d}\n", .{file}));
    }
    _ = try repos.gitIn("repo", &.{ "add", "-A" });
    try repos.commit("repo", "base");
    const repo = try repos.repository("repo");
    _ = try expectComplete(try repos.captureRepo(repo, "s"));
    try repos.append("repo/f0.txt", "changed\n");
    test_hooks.index_batch_paths = 4;

    test_hooks.index_pass_timeouts = 1;
    try expectNotStored(try repos.captureRepo(repo, "s"));
    try testing.expectEqual(@as(?usize, 0), try catchUpCount(repos, repo));
    test_hooks.index_pass_timeouts = 1;
    try expectNotStored(try repos.captureRepo(repo, "s"));
    try testing.expectEqual(@as(usize, 8), test_hooks.index_batched_paths);
    try testing.expectEqual(@as(?usize, 8), try catchUpCount(repos, repo));
    test_hooks.index_pass_timeouts = 1;
    try expectNotStored(try repos.captureRepo(repo, "s"));
    try testing.expectEqual(@as(usize, 0), test_hooks.index_batched_paths);
    try testing.expectEqual(@as(?usize, 0), try catchUpCount(repos, repo));
    const tree = try expectComplete(try repos.captureRepo(repo, "s"));
    try testing.expectEqualStrings(try repos.expectedTree(repo, &.{}), tree);
    try testing.expect((try catchUpCount(repos, repo)) == null);
}

test "capture store: a batch that runs out of time before any other in its capture halves the batches after it" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const repos = try TestRepos.init(arena_state.allocator(), tmp.dir);
    defer repos.deinit();
    defer resetIndexHooks();
    try repos.initRepo("repo");
    var file: usize = 0;
    while (file < 8) : (file += 1) {
        try repos.write(try repos.arena.print("repo/f{d}.txt", .{file}), try repos.arena.print("file {d}\n", .{file}));
    }
    _ = try repos.gitIn("repo", &.{ "add", "-A" });
    try repos.commit("repo", "base");
    const repo = try repos.repository("repo");
    _ = try expectComplete(try repos.captureRepo(repo, "s"));
    try repos.append("repo/f0.txt", "changed\n");
    test_hooks.index_batch_paths = 4;
    test_hooks.index_pass_timeouts = 1;
    try expectNotStored(try repos.captureRepo(repo, "s"));
    try testing.expectEqual(@as(usize, 4), (try catchUpOf(repos, repo)).?.batch);

    test_hooks.index_batches_before_timeout = 0;
    for ([_]usize{ 2, 1, 1 }) |expected| {
        try expectNotStored(try repos.captureRepo(repo, "s"));
        const progress = (try catchUpOf(repos, repo)).?;
        try testing.expectEqual(@as(usize, 0), progress.done);
        try testing.expectEqual(expected, progress.batch);
    }
    test_hooks.index_batches_before_timeout = null;
    const tree = try expectComplete(try repos.captureRepo(repo, "s"));
    try testing.expectEqual(@as(usize, 8), test_hooks.index_batched_paths);
    try testing.expectEqualStrings(try repos.expectedTree(repo, &.{}), tree);
    try testing.expect((try catchUpOf(repos, repo)) == null);
}

test "capture store: an index run that starts with little or none of the budget left changes no progress" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const repos = try TestRepos.init(arena_state.allocator(), tmp.dir);
    defer repos.deinit();
    defer resetIndexHooks();
    try repos.initRepo("repo");
    var file: usize = 0;
    while (file < 8) : (file += 1) {
        try repos.write(try repos.arena.print("repo/f{d}.txt", .{file}), try repos.arena.print("file {d}\n", .{file}));
    }
    _ = try repos.gitIn("repo", &.{ "add", "-A" });
    try repos.commit("repo", "base");
    const repo = try repos.repository("repo");
    _ = try expectComplete(try repos.captureRepo(repo, "s"));
    try repos.append("repo/f0.txt", "changed\n");
    test_hooks.index_batch_paths = 4;

    test_hooks.index_time_left_ms = min_judged_run_ms - 1;
    test_hooks.index_pass_timeouts = 1;
    try expectNotStored(try repos.captureRepo(repo, "s"));
    try testing.expect((try catchUpOf(repos, repo)) == null);
    test_hooks.index_time_left_ms = min_judged_run_ms;
    test_hooks.index_pass_timeouts = 1;
    try expectNotStored(try repos.captureRepo(repo, "s"));
    try testing.expectEqual(CatchUp{ .done = 0, .batch = 4 }, (try catchUpOf(repos, repo)).?);
    test_hooks.index_time_left_ms = min_judged_run_ms - 1;
    test_hooks.index_batches_before_timeout = 0;
    try expectNotStored(try repos.captureRepo(repo, "s"));
    try testing.expectEqual(CatchUp{ .done = 0, .batch = 4 }, (try catchUpOf(repos, repo)).?);
    test_hooks.index_time_left_ms = 0;
    test_hooks.index_batches_before_timeout = null;
    const late = try repos.captureRepo(repo, "s");
    try expectNotStored(late);
    try testing.expectEqual(policy.Reason.timeout, late.reason.?);
    try testing.expectEqual(@as(usize, 0), test_hooks.index_batched_paths);
    try testing.expectEqual(CatchUp{ .done = 0, .batch = 4 }, (try catchUpOf(repos, repo)).?);
    test_hooks.index_time_left_ms = null;
    const tree = try expectComplete(try repos.captureRepo(repo, "s"));
    try testing.expectEqualStrings(try repos.expectedTree(repo, &.{}), tree);
    try testing.expect((try catchUpOf(repos, repo)) == null);
}

test "capture store: a progress file batch larger than the usual size is read as the usual size" {
    try testing.expectEqual(CatchUp{ .done = 5, .batch = index_batch_paths }, CatchUp.parse("5 18446744073709551615\n"));
    try testing.expectEqual(CatchUp{ .done = 5, .batch = index_batch_paths }, CatchUp.parse("5 0\n"));
    try testing.expectEqual(CatchUp{ .done = 5, .batch = index_batch_paths }, CatchUp.parse("5\n"));
    try testing.expectEqual(CatchUp{ .done = 0, .batch = index_batch_paths }, CatchUp.parse("not a count"));
    try testing.expectEqual(CatchUp{ .done = 7, .batch = 64 }, CatchUp.parse("7 64\n"));
}

test "capture store: a progress file that cannot be read leaves the capture to its single index run" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const repos = try TestRepos.init(arena_state.allocator(), tmp.dir);
    defer repos.deinit();
    defer resetIndexHooks();
    try repos.makeShapes("repo");
    const repo = try repos.repository("repo");
    _ = try expectComplete(try repos.captureRepo(repo, "s"));
    try std.Io.Dir.cwd().createDirPath(testing.io, try progressPath(repos, repo));
    _ = try expectComplete(try repos.captureRepo(repo, "s"));
    try testing.expectEqual(@as(usize, 0), test_hooks.index_batched_paths);
}

test "capture store: a capture index that is gone drops the progress of the one it replaces" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const repos = try TestRepos.init(arena_state.allocator(), tmp.dir);
    defer repos.deinit();
    defer resetIndexHooks();
    try repos.makeShapes("repo");
    const repo = try repos.repository("repo");
    _ = try expectComplete(try repos.captureRepo(repo, "s"));
    test_hooks.index_pass_timeouts = 1;
    try expectNotStored(try repos.captureRepo(repo, "s"));
    try testing.expectEqual(@as(?usize, 0), try catchUpCount(repos, repo));
    const index = try std.Io.Dir.path.join(repos.arena, &.{ try worktreeDir(repos.arena, try storeDir(repos.arena, repos.profile, repo.common_dir), try worktreeIdentity(repos.arena, repo)), worktree_index_name });
    try std.Io.Dir.deleteFileAbsolute(testing.io, index);
    _ = try expectComplete(try repos.captureRepo(repo, "s"));
    try testing.expectEqual(@as(usize, 0), test_hooks.index_batched_paths);
    try testing.expect((try catchUpCount(repos, repo)) == null);
}

test "capture store: a progress file that is a symlink is replaced, and the file it names is left alone" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const repos = try TestRepos.init(arena_state.allocator(), tmp.dir);
    defer repos.deinit();
    defer resetIndexHooks();
    try repos.makeShapes("repo");
    const repo = try repos.repository("repo");
    _ = try expectComplete(try repos.captureRepo(repo, "s"));
    const root = try io_mod.dirRealpathAlloc(repos.arena, tmp.dir, ".");
    const outside = try std.Io.Dir.path.join(repos.arena, &.{ root, "outside.txt" });
    try TestRepos.writeAbsolute(outside, "outside\n");
    const progress = try progressPath(repos, repo);
    try std.Io.Dir.cwd().symLink(testing.io, outside, progress, .{});
    test_hooks.index_pass_timeouts = 1;
    try expectNotStored(try repos.captureRepo(repo, "s"));
    try testing.expectEqualStrings("outside\n", try TestRepos.readAbsolute(repos.arena, outside));
    const stat = try std.Io.Dir.cwd().statFile(testing.io, progress, .{ .follow_symlinks = false });
    try testing.expectEqual(std.Io.File.Kind.file, stat.kind);
    try testing.expectEqual(@as(std.posix.mode_t, 0o600), stat.permissions.toMode() & 0o777);
    try testing.expectEqual(CatchUp{ .done = 0, .batch = index_batch_paths }, (try catchUpOf(repos, repo)).?);
    var worktree = try std.Io.Dir.openDirAbsolute(testing.io, std.Io.Dir.path.dirname(progress).?, .{ .iterate = true });
    defer worktree.close(testing.io);
    var entries = worktree.iterate();
    while (try entries.next(testing.io)) |entry| try testing.expect(!std.mem.startsWith(u8, entry.name, "index.progress.tmp-"));
}

test "capture store: the temporary files of a pack a killed git left are removed once stale" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const repos = try TestRepos.init(arena_state.allocator(), tmp.dir);
    defer repos.deinit();
    try repos.makeShapes("repo");
    const repo = try repos.repository("repo");
    _ = try expectComplete(try repos.captureRepo(repo, "s"));
    const pack_dir = try std.Io.Dir.path.join(repos.arena, &.{ try repos.store(repo), "objects", "pack" });
    const stale = try std.Io.Dir.path.join(repos.arena, &.{ pack_dir, "tmp_pack_stale" });
    const fresh = try std.Io.Dir.path.join(repos.arena, &.{ pack_dir, "tmp_pack_fresh" });
    try TestRepos.writeAbsolute(stale, "partial pack");
    try TestRepos.writeAbsolute(fresh, "pack being written");
    const long_ago: std.Io.Timestamp = .{ .nanoseconds = @as(i96, test_unix_seconds) * std.time.ns_per_s };
    try std.Io.Dir.cwd().setTimestamps(testing.io, stale, .{ .access_timestamp = .{ .new = long_ago }, .modify_timestamp = .{ .new = long_ago } });
    try repos.write("repo/new.txt", "new\n");
    _ = try expectComplete(try repos.captureRepo(repo, "s"));
    try testing.expect(!try TestRepos.existsAbsolute(stale));
    try testing.expect(try TestRepos.existsAbsolute(fresh));
}

test "capture store: a pack index is searched on disk and in memory alike, and a damaged one is left out" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const repos = try TestRepos.init(arena_state.allocator(), tmp.dir);
    defer repos.deinit();
    try repos.initRepo("repo");
    var file: usize = 0;
    while (file < 200) : (file += 1) {
        try repos.write(try repos.arena.print("repo/f{d}.txt", .{file}), try repos.arena.print("file {d}\n", .{file}));
    }
    _ = try repos.gitIn("repo", &.{ "add", "-A" });
    try repos.commit("repo", "base");
    _ = try repos.gitIn("repo", &.{ "repack", "-a", "-d", "-q" });
    const pack_dir = try repos.path("repo/.git/objects/pack");
    const listed = try repos.gitIn("repo", &.{ "rev-list", "--objects", "--no-object-names", "--all" });
    var objects: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.splitScalar(u8, listed, '\n');
    while (lines.next()) |line| if (line.len > 0) try objects.append(repos.arena, line);
    try testing.expect(objects.items.len > PackIndex.lookups_before_read * 2);
    var packs = try OwnPacks.load(repos.arena, testing.allocator, testing.io, try repos.path("repo/.git"), .sha1);
    defer packs.deinit(testing.io);
    try testing.expectEqual(@as(usize, 1), packs.indexes.len);
    for (objects.items) |oid| try testing.expect(try packs.contains(testing.io, oid));
    try testing.expect(packs.indexes[0].table != null);
    try testing.expect(!try packs.contains(testing.io, "0000000000000000000000000000000000000000"));
    try testing.expect(!try packs.contains(testing.io, "ffffffffffffffffffffffffffffffffffffffff"));

    var dir = try std.Io.Dir.openDirAbsolute(testing.io, pack_dir, .{ .iterate = true });
    defer dir.close(testing.io);
    var idx_name: ?[]const u8 = null;
    var entries = dir.iterate();
    while (try entries.next(testing.io)) |entry| if (std.mem.endsWith(u8, entry.name, ".idx")) {
        idx_name = try repos.arena.dupe(u8, entry.name);
    };
    const idx_path = try std.Io.Dir.path.join(repos.arena, &.{ pack_dir, idx_name.? });
    const bytes = try TestRepos.readAbsolute(repos.arena, idx_path);
    try std.Io.Dir.cwd().setFilePermissions(testing.io, idx_path, .fromMode(0o644), .{});
    try TestRepos.writeAbsolute(idx_path, bytes[0 .. bytes.len / 2]);
    var truncated = try OwnPacks.load(repos.arena, testing.allocator, testing.io, try repos.path("repo/.git"), .sha1);
    defer truncated.deinit(testing.io);
    try testing.expectEqual(@as(usize, 0), truncated.indexes.len);
    try TestRepos.writeAbsolute(idx_path, bytes);
    const pack_path = try repos.arena.print("{s}.pack", .{idx_path[0 .. idx_path.len - ".idx".len]});
    try std.Io.Dir.renameAbsolute(pack_path, try repos.path("moved.pack"), testing.io);
    var without_pack = try OwnPacks.load(repos.arena, testing.allocator, testing.io, try repos.path("repo/.git"), .sha1);
    defer without_pack.deinit(testing.io);
    try testing.expectEqual(@as(usize, 0), without_pack.indexes.len);
}

test "capture store: a capture whose cancel flag is set records cancelled and leaves the ref alone" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const repos = try TestRepos.init(arena_state.allocator(), tmp.dir);
    defer repos.deinit();
    try repos.makeShapes("repo");
    const repo = try repos.repository("repo");
    const first = try repos.captureRepo(repo, "s");
    _ = try expectComplete(first);
    try repos.append("repo/a.txt", "more\n");
    var cancel: std.atomic.Value(bool) = .init(true);
    var request = repos.request(repo, "s", .{});
    request.cancel = &cancel;
    const outcome = try capture(repos.arena, request);
    try expectNotStored(outcome);
    try testing.expectEqual(Status.unavailable, outcome.status);
    try testing.expectEqual(policy.Reason.cancelled, outcome.reason.?);
    try testing.expectEqualStrings(first.commit.?, (try repos.storeRef(repo, try repos.sessionRef(repo, "s"))).?);
}

test "capture selection: list_refs lines parse only when well formed, and the newest captures come first" {
    const oid = "0123456789abcdef0123456789abcdef01234567";
    const other = "89abcdef0123456789abcdef0123456789abcdef";
    const key = "00112233445566778899aabbccddeeff";
    const wt = "ffeeddccbbaa99887766554433221100";
    const good = "refs/fx/sessions/" ++ key ++ "/" ++ wt ++ " " ++ oid ++ " 1700000000";
    const parsed = parseRefLine(good).?;
    try testing.expectEqualStrings("refs/fx/sessions/" ++ key ++ "/" ++ wt, parsed.name);
    try testing.expectEqualStrings(key, parsed.key);
    try testing.expectEqualStrings(wt, parsed.worktree);
    try testing.expectEqualStrings(oid, parsed.oid);
    try testing.expectEqual(@as(i64, 1_700_000_000), parsed.seconds);
    const bad = [_][]const u8{
        "",
        "refs/heads/main " ++ oid ++ " 1",
        "refs/fx/sessions/" ++ key ++ " " ++ oid ++ " 1",
        "refs/fx/sessions/" ++ key ++ "/" ++ wt ++ "/x " ++ oid ++ " 1",
        "refs/fx/sessions/" ++ key ++ "/" ++ wt ++ " nothex 1",
        "refs/fx/sessions/" ++ key ++ "/" ++ wt ++ " " ++ oid ++ " soon",
        "refs/fx/sessions/" ++ key ++ "/" ++ wt ++ " " ++ oid ++ " 1 extra",
        "refs/fx/sessions/ABCDEF33445566778899aabbccddeeff/" ++ wt ++ " " ++ oid ++ " 1",
        "refs/fx/sessions/" ++ key ++ "/short " ++ oid ++ " 1",
    };
    for (bad) |line| try testing.expect(parseRefLine(line) == null);

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const listing = "refs/fx/sessions/" ++ key ++ "/" ++ wt ++ " " ++ oid ++ " 5\n" ++
        bad[6] ++ "\n" ++
        "refs/fx/sessions/" ++ wt ++ "/" ++ key ++ " " ++ other ++ " 9\n";
    const newest = try newestCaptures(arena_state.allocator(), listing, .sha1);
    try testing.expectEqual(@as(usize, 2), newest.len);
    try testing.expectEqualStrings(other, newest[0]);
    try testing.expectEqualStrings(oid, newest[1]);
    try testing.expectEqual(@as(usize, 0), (try newestCaptures(arena_state.allocator(), listing, .sha256)).len);
}

test "capture store: copying a session's refs keeps its captures for the copy after the original's are gone" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const repos = try TestRepos.init(arena_state.allocator(), tmp.dir);
    defer repos.deinit();
    try repos.makeTwoWorktrees();
    const main_repo = try repos.repository("wt-main");
    const side_repo = try repos.repository("wt-side");
    try repos.makeShapes("solo");
    const solo = try repos.repository("solo");
    const captured = [_]struct { Repository, Outcome }{
        .{ main_repo, try repos.captureRepo(main_repo, "A") },
        .{ side_repo, try repos.captureRepo(side_repo, "A") },
        .{ solo, try repos.captureRepo(solo, "A") },
    };
    for (captured) |entry| _ = try expectStored(entry[1]);
    _ = try expectStored(try repos.captureRepo(solo, "other"));
    const other_before = (try repos.storeRef(solo, try repos.sessionRef(solo, "other"))).?;

    const copy_request: CopyRequest = .{
        .profile_root = repos.profile,
        .from_session_id = "A",
        .to_session_id = "B",
        .deadline = .fromNow(testing.io, .{ .clock = .awake, .raw = .fromMilliseconds(test_deadline_ms) }),
    };
    const first = try copySessionRefs(repos.arena, copy_request);
    try testing.expectEqual(CopyResult{ .copied = 3 }, first);
    for (captured) |entry| {
        try testing.expectEqualStrings(entry[1].commit.?, (try repos.storeRef(entry[0], try repos.sessionRef(entry[0], "A"))).?);
        try testing.expectEqualStrings(entry[1].commit.?, (try repos.storeRef(entry[0], try repos.sessionRef(entry[0], "B"))).?);
    }
    try testing.expectEqual(CopyResult{ .existing = 3 }, try copySessionRefs(repos.arena, copy_request));
    try testing.expectError(error.InvalidRequest, copySessionRefs(repos.arena, .{ .profile_root = repos.profile, .from_session_id = "A", .to_session_id = "A", .deadline = copy_request.deadline }));
    try testing.expectError(error.InvalidRequest, copySessionRefs(repos.arena, .{ .profile_root = repos.profile, .from_session_id = "../A", .to_session_id = "B", .deadline = copy_request.deadline }));

    for (captured) |entry| {
        _ = try repos.storeGit(entry[0], &.{ "update-ref", "-d", try repos.sessionRef(entry[0], "A") });
    }
    _ = try repos.storeGit(main_repo, &.{ "gc", "--quiet", "--prune=now" });
    _ = try repos.storeGit(solo, &.{ "gc", "--quiet", "--prune=now" });
    for (captured) |entry| {
        try testing.expect(try repos.storeRef(entry[0], try repos.sessionRef(entry[0], "A")) == null);
        try testing.expectEqualStrings("commit", try repos.storeGit(entry[0], &.{ "cat-file", "-t", try repos.sessionRef(entry[0], "B") }));
        try testing.expectEqualStrings(entry[1].tree.?, try repos.storeGit(entry[0], &.{ "rev-parse", try repos.arena.print("{s}^{{tree}}", .{try repos.sessionRef(entry[0], "B")}) }));
    }
    try testing.expectEqualStrings("one", try repos.storedFile(solo, captured[2][1].tree.?, "a.txt"));
    try testing.expectEqualStrings(other_before, (try repos.storeRef(solo, try repos.sessionRef(solo, "other"))).?);
}

test "capture store: a ref the copy cannot create is counted and the store's other refs are still copied" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const repos = try TestRepos.init(arena_state.allocator(), tmp.dir);
    defer repos.deinit();
    try repos.makeTwoWorktrees();
    const main_repo = try repos.repository("wt-main");
    const side_repo = try repos.repository("wt-side");
    const main_a = try repos.captureRepo(main_repo, "A");
    const side_a = try repos.captureRepo(side_repo, "A");
    _ = try expectStored(main_a);
    _ = try expectStored(side_a);
    const pairs = [_]struct { Repository, Repository, Outcome }{ .{ main_repo, side_repo, side_a }, .{ side_repo, main_repo, main_a } };
    for (pairs, [_][]const u8{ "B", "C" }) |pair, fork| {
        const blocked_ref = try repos.sessionRef(pair[0], fork);
        const lock_path = try repos.arena.print("{s}/{s}.lock", .{ try repos.store(main_repo), blocked_ref });
        try TestRepos.writeAbsolute(lock_path, "");
        const result = try copySessionRefs(repos.arena, .{
            .profile_root = repos.profile,
            .from_session_id = "A",
            .to_session_id = fork,
            .deadline = .fromNow(testing.io, .{ .clock = .awake, .raw = .fromMilliseconds(test_deadline_ms) }),
        });
        try testing.expectEqual(CopyResult{ .copied = 1, .failed_refs = 1 }, result);
        try testing.expect(try repos.storeRef(main_repo, blocked_ref) == null);
        try testing.expectEqualStrings(pair[2].commit.?, (try repos.storeRef(main_repo, try repos.sessionRef(pair[1], fork))).?);
    }
}

test "capture store: retention's gc and repack keep every copied object and take in no user history" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const repos = try TestRepos.init(arena_state.allocator(), tmp.dir);
    defer repos.deinit();
    try repos.makeShapes("repo");
    try repos.append("repo/a.txt", "second commit\n");
    try repos.commitAll("repo", "second");
    const repo = try repos.repository("repo");
    try repos.write("repo/staged.txt", "staged\n");
    _ = try repos.gitIn("repo", &.{ "add", "staged.txt" });
    const first = try repos.captureRepo(repo, "s");
    _ = try expectComplete(first);
    try repos.write("repo/new.txt", "new\n");
    const second = try repos.captureRepo(repo, "s");
    const tree = try expectComplete(second);

    const ready = switch (try safe_git.prepareStore(repos.arena, .{})) {
        .ready => |value| value,
        .refused => return error.SkipZigTest,
    };
    const store = try refStore(repos.arena, try storeDir(repos.arena, repos.profile, repo.common_dir));
    for ([_]safe_git.StoreCommand{ .gc, .repack }) |command| {
        switch (try storeOutput(repos.arena, ready, store, command, .{})) {
            .ok => {},
            .failed => |failure| {
                std.debug.print("{s} failed: {s}\n", .{ @tagName(command), @tagName(failure) });
                return error.TestUnexpectedFailure;
            },
        }
        try repos.expectSelfSufficient(repo, tree, "staged.txt", "staged\n");
        try repos.expectSelfSufficient(repo, tree, "new.txt", "new\n");
    }
    for ([_][]const u8{ "HEAD", "HEAD~1" }) |rev| {
        try testing.expect(!try repos.storeAloneHas(repo, try repos.gitIn("repo", &.{ "rev-parse", rev })));
    }
    const reachable = try repos.storeGit(repo, &.{ "rev-list", "--objects", "--all" });
    const packed_count = try repos.storeAlone(repo, &.{ "count-objects", "-v" });
    const in_pack = std.mem.find(u8, packed_count, "in-pack: ") orelse return error.TestUnexpectedResult;
    const count_text = packed_count[in_pack + "in-pack: ".len ..];
    const count = try std.fmt.parseInt(usize, count_text[0 .. std.mem.findScalar(u8, count_text, '\n') orelse count_text.len], 10);
    try testing.expectEqual(std.mem.count(u8, reachable, "\n") + 1, count);
    try testing.expectEqualStrings(second.commit.?, (try repos.storeRef(repo, try repos.sessionRef(repo, "s"))).?);
}

const retention = @import("capture_retention.zig");

const TestSessions = struct {
    arena: Allocator,
    missing: []const []const u8 = &.{},
    busy_ids: []const []const u8 = &.{},
    moved: ?RefMove = null,

    const RefMove = struct { repos: TestRepos, repo: Repository, id: []const u8, to: []const u8 };

    fn listed(self: *TestSessions, ids: []const []const u8, key: []const u8) bool {
        for (ids) |id| if (std.mem.eql(u8, sessionKey(self.arena, id) catch return true, key)) return true;
        return false;
    }

    fn existsFn(ctx: *anyopaque, key: []const u8) bool {
        const self: *TestSessions = @ptrCast(@alignCast(ctx));
        return !self.listed(self.missing, key);
    }

    fn busyFn(ctx: *anyopaque, key: []const u8) bool {
        const self: *TestSessions = @ptrCast(@alignCast(ctx));
        if (self.moved) |move| if (self.listed(&.{move.id}, key)) {
            const ref = move.repos.sessionRef(move.repo, move.id) catch return true;
            _ = move.repos.storeGit(move.repo, &.{ "update-ref", ref, move.to }) catch return true;
        };
        return self.listed(self.busy_ids, key);
    }

    fn view(self: *TestSessions) retention.Sessions {
        return .{ .ctx = self, .exists = existsFn, .busy = busyFn };
    }
};

fn retentionConfig(repos: TestRepos, current_id: []const u8, sessions: *TestSessions, budget: u64, target: u64) !retention.Config {
    return .{
        .profile_root = repos.profile,
        .current_key = try sessionKey(repos.arena, current_id),
        .sessions = sessions.view(),
        .now_ms = io_mod.milliTimestamp(),
        .deadline = .fromNow(testing.io, .{ .clock = .awake, .raw = .fromMilliseconds(test_deadline_ms) }),
        .budget = budget,
        .target = target,
    };
}

fn captureAt(repos: TestRepos, repo: Repository, session_id: []const u8, unix_seconds: i64) ![]const u8 {
    var request = repos.request(repo, session_id, .{});
    request.unix_seconds = unix_seconds;
    _ = try expectStored(try capture(repos.arena, request));
    return (try repos.storeRef(repo, try repos.sessionRef(repo, session_id))).?;
}

fn ageLooseObjects(repos: TestRepos, repo: Repository) !void {
    const objects = try std.Io.Dir.path.join(repos.arena, &.{ try repos.store(repo), "objects" });
    var dir = try std.Io.Dir.openDirAbsolute(testing.io, objects, .{ .iterate = true });
    defer dir.close(testing.io);
    const past: std.Io.File.SetTimestamp = .{ .new = .{ .nanoseconds = (@as(i96, test_unix_seconds) - 3600) * std.time.ns_per_s } };
    var fanout = dir.iterate();
    while (try fanout.next(testing.io)) |entry| {
        if (entry.kind != .directory or entry.name.len != 2) continue;
        var sub = try dir.openDir(testing.io, entry.name, .{ .iterate = true });
        defer sub.close(testing.io);
        var files = sub.iterate();
        while (try files.next(testing.io)) |file| {
            if (file.kind != .file) continue;
            try sub.setTimestamps(testing.io, file.name, .{ .access_timestamp = past, .modify_timestamp = past });
        }
    }
}

fn storeHasObject(repos: TestRepos, repo: Repository, oid: []const u8) !bool {
    const result = try repos.run(repos.root, try repos.gitArgv(&.{ "--git-dir", try repos.store(repo), "cat-file", "-e", oid }), &.{});
    return switch (result.term) {
        .exited => |code| code == 0,
        else => false,
    };
}

fn journalLines(repos: TestRepos) ![]const []const u8 {
    const text = TestRepos.readAbsolute(repos.arena, try std.Io.Dir.path.join(repos.arena, &.{ repos.profile, "captures", "evictions.jsonl" })) catch |err| switch (err) {
        error.FileNotFound => return &.{},
        else => return err,
    };
    var lines: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, text, "\n"), '\n');
    while (it.next()) |line| if (line.len > 0) try lines.append(repos.arena, line);
    return lines.items;
}

fn usagePath(repos: TestRepos) ![]const u8 {
    return std.Io.Dir.path.join(repos.arena, &.{ repos.profile, "captures", "usage" });
}

fn storeName(repos: TestRepos, repo: Repository) ![]const u8 {
    return std.Io.Dir.path.basename(try storeDir(repos.arena, repos.profile, repo.common_dir));
}

fn usageField(repos: TestRepos, first: []const u8, field: usize) !?[]const u8 {
    var lines = std.mem.splitScalar(u8, try TestRepos.readAbsolute(repos.arena, try usagePath(repos)), '\n');
    while (lines.next()) |line| {
        var fields = std.mem.splitScalar(u8, line, ' ');
        if (!std.mem.eql(u8, fields.first(), first)) continue;
        for (1..field) |_| _ = fields.next() orelse return error.TestUnexpectedResult;
        return fields.next() orelse error.TestUnexpectedResult;
    }
    return null;
}

fn setUsageField(repos: TestRepos, first: []const u8, field: usize, value: []const u8) !void {
    var out: std.ArrayList(u8) = .empty;
    var found = false;
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, try TestRepos.readAbsolute(repos.arena, try usagePath(repos)), "\n"), '\n');
    while (lines.next()) |line| {
        var fields = std.mem.splitScalar(u8, line, ' ');
        var index: usize = 0;
        const own = std.mem.eql(u8, fields.first(), first);
        fields.reset();
        while (fields.next()) |text| : (index += 1) {
            if (index > 0) try out.append(repos.arena, ' ');
            try out.appendSlice(repos.arena, if (own and index == field) value else text);
        }
        try out.append(repos.arena, '\n');
        found = found or own;
    }
    if (!found) return error.TestUnexpectedResult;
    try TestRepos.writeAbsolute(try usagePath(repos), out.items);
}

fn settle(repos: TestRepos) !void {
    const past: i96 = @intCast(io_mod.nanoTimestamp() - 3 * std.time.ns_per_s);
    const captures = try std.Io.Dir.path.join(repos.arena, &.{ repos.profile, "captures" });
    for (try listStoreDirs(repos.arena, testing.io, captures)) |store_dir| {
        try setObjectTimes(try std.Io.Dir.path.join(repos.arena, &.{ try storeGitDir(repos.arena, store_dir), "objects" }), past, true);
    }
}

fn setObjectTimes(objects: []const u8, ns: i96, only_later: bool) !void {
    var dir = try std.Io.Dir.openDirAbsolute(testing.io, objects, .{ .iterate = true });
    defer dir.close(testing.io);
    const time: std.Io.File.SetTimestamp = .{ .new = .{ .nanoseconds = ns } };
    var entries = dir.iterate();
    while (try entries.next(testing.io)) |entry| {
        if (entry.kind != .directory) continue;
        if (only_later and (try dir.statFile(testing.io, entry.name, .{})).mtime.nanoseconds <= ns) continue;
        try dir.setTimestamps(testing.io, entry.name, .{ .modify_timestamp = time });
    }
    if (only_later and (try dir.stat(testing.io)).mtime.nanoseconds <= ns) return;
    try dir.setTimestamps(testing.io, ".", .{ .modify_timestamp = time });
}

fn blockedFolder(repos: TestRepos, store_dir: []const u8) !?[]const u8 {
    const path = try std.Io.Dir.path.join(repos.arena, &.{ store_dir, "blocked" });
    try std.Io.Dir.cwd().createDirPath(testing.io, path);
    try setFolderMode(path, 0o000);
    if (std.Io.Dir.openDirAbsolute(testing.io, path, .{ .iterate = true })) |opened| {
        var dir = opened;
        dir.close(testing.io);
        unblock(path);
        return null;
    } else |_| {}
    return path;
}

fn unblock(path: []const u8) void {
    setFolderMode(path, 0o700) catch {};
}

fn setFolderMode(path: []const u8, mode: std.posix.mode_t) !void {
    var parent = try std.Io.Dir.openDirAbsolute(testing.io, std.Io.Dir.path.dirname(path).?, .{});
    defer parent.close(testing.io);
    try parent.setFilePermissions(testing.io, std.Io.Dir.path.basename(path), .fromMode(mode), .{});
}

fn markerPath(repos: TestRepos, repo: Repository) ![]const u8 {
    return std.Io.Dir.path.join(repos.arena, &.{ try storeDir(repos.arena, repos.profile, repo.common_dir), retention.prune_marker });
}

test "capture retention: under the budget a capture is admitted and the measure kept" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const repos = try TestRepos.init(arena_state.allocator(), tmp.dir);
    defer repos.deinit();
    var sessions: TestSessions = .{ .arena = repos.arena };

    const empty = try retention.admit(repos.arena, try retentionConfig(repos, "one", &sessions, 1, 1));
    try testing.expect(empty.admit);
    try testing.expectEqual(@as(?u64, 0), empty.used);

    try repos.initRepo("repo");
    try repos.write("repo/a.txt", "a\n");
    const repo = try repos.repository("repo");
    _ = try captureAt(repos, repo, "one", test_unix_seconds);
    const admission = try retention.admit(repos.arena, try retentionConfig(repos, "one", &sessions, retention.budget_bytes, retention.target_bytes));
    try testing.expect(admission.admit);
    try testing.expect(!admission.maintained);
    try testing.expect(admission.used.? > 0);
    const usage = try TestRepos.readAbsolute(repos.arena, try std.Io.Dir.path.join(repos.arena, &.{ repos.profile, "captures", "usage" }));
    try testing.expect(std.mem.startsWith(u8, usage, try repos.arena.print("v2 {d} ", .{admission.used.?})));
}

test "capture retention: a store's kept measure decides, and maintenance waits its interval over the budget" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const repos = try TestRepos.init(arena_state.allocator(), tmp.dir);
    defer repos.deinit();
    var sessions: TestSessions = .{ .arena = repos.arena };
    try repos.initRepo("repo");
    try repos.write("repo/a.txt", "a\n");
    const repo = try repos.repository("repo");
    _ = try captureAt(repos, repo, "old", test_unix_seconds);
    const name = try storeName(repos, repo);
    try settle(repos);
    _ = try retention.admit(repos.arena, try retentionConfig(repos, "one", &sessions, retention.budget_bytes, retention.target_bytes));
    const real = (try retention.admit(repos.arena, try retentionConfig(repos, "one", &sessions, retention.budget_bytes, retention.target_bytes))).used.?;
    const store_bytes = try std.fmt.parseInt(u64, (try usageField(repos, name, 1)).?, 10);

    try setUsageField(repos, name, 1, "100");
    const kept = try retention.admit(repos.arena, try retentionConfig(repos, "one", &sessions, retention.budget_bytes, retention.target_bytes));
    try testing.expectEqual(real - store_bytes + 100, kept.used.?);

    try setUsageField(repos, "v2", 2, try repos.arena.print("{d}", .{io_mod.milliTimestamp()}));
    const over = try retention.admit(repos.arena, try retentionConfig(repos, "one", &sessions, 1, 1));
    try testing.expect(!over.admit);
    try testing.expect(!over.maintained);
    try testing.expect((try repos.storeRef(repo, try repos.sessionRef(repo, "old"))) != null);

    try setUsageField(repos, name, 2, try repos.arena.print("{d}", .{io_mod.milliTimestamp() - retention.measure_interval_ms - 1}));
    try testing.expectEqual(real, (try retention.admit(repos.arena, try retentionConfig(repos, "one", &sessions, retention.budget_bytes, retention.target_bytes))).used.?);
    try TestRepos.writeAbsolute(try usagePath(repos), "garbage\n");
    try testing.expectEqual(real, (try retention.admit(repos.arena, try retentionConfig(repos, "one", &sessions, retention.budget_bytes, retention.target_bytes))).used.?);
}

test "capture retention: over the budget evicts orphans, then the longest unused, never the current or an open session" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const repos = try TestRepos.init(arena_state.allocator(), tmp.dir);
    defer repos.deinit();
    try repos.initRepo("repo");
    try repos.write("repo/a.txt", "a\n");
    _ = try repos.gitIn("repo", &.{ "add", "-A" });
    try repos.commitAll("repo", "first");
    const repo = try repos.repository("repo");
    try repos.initRepo("other");
    try repos.write("other/b.txt", "b\n");
    const other = try repos.repository("other");

    _ = try captureAt(repos, repo, "open", test_unix_seconds);
    _ = try captureAt(repos, repo, "old", test_unix_seconds + 10);
    _ = try captureAt(repos, other, "old", test_unix_seconds + 20);
    _ = try captureAt(repos, repo, "current", test_unix_seconds + 30);
    _ = try captureAt(repos, repo, "newer", test_unix_seconds + 40);
    _ = try captureAt(repos, repo, "gone", test_unix_seconds + 50);

    var sessions: TestSessions = .{ .arena = repos.arena, .missing = &.{"gone"}, .busy_ids = &.{"open"} };
    const admission = try retention.admit(repos.arena, try retentionConfig(repos, "current", &sessions, 1, 1));
    try testing.expect(admission.maintained);
    try testing.expect(!admission.admit);
    const expected = [_]struct { []const u8, retention.EvictionReason, usize }{
        .{ "gone", .orphan, 1 },
        .{ "old", .budget, 2 },
        .{ "newer", .budget, 1 },
    };
    try testing.expectEqual(expected.len, admission.evicted.len);
    for (expected, admission.evicted) |want, got| {
        try testing.expectEqualStrings(try sessionKey(repos.arena, want[0]), got.key);
        try testing.expectEqual(want[1], got.reason);
        try testing.expectEqual(want[2], got.refs);
    }
    for ([_][]const u8{ "gone", "old", "newer" }) |id| {
        try testing.expect((try repos.storeRef(repo, try repos.sessionRef(repo, id))) == null);
    }
    try testing.expect((try repos.storeRef(other, try repos.sessionRef(other, "old"))) == null);
    for ([_][]const u8{ "current", "open" }) |id| {
        try testing.expect((try repos.storeRef(repo, try repos.sessionRef(repo, id))) != null);
    }
    const lines = try journalLines(repos);
    try testing.expectEqual(expected.len * 2, lines.len);
    for (expected, 0..) |want, i| {
        for ([_][]const u8{ "intent", "done" }, lines[i * 2 ..][0..2]) |phase, line| {
            const parsed = try std.json.parseFromSliceLeaky(std.json.Value, repos.arena, line, .{});
            try testing.expectEqualStrings(phase, parsed.object.get("phase").?.string);
            try testing.expectEqualStrings(try sessionKey(repos.arena, want[0]), parsed.object.get("session_key").?.string);
            try testing.expectEqualStrings(@tagName(want[1]), parsed.object.get("reason").?.string);
            try testing.expectEqual(@as(i64, @intCast(want[2])), parsed.object.get("refs").?.integer);
        }
    }
    const parent = (try repos.storeRef(repo, try repos.sessionRef(repo, "current"))).?;
    try repos.write("repo/a.txt", "changed\n");
    var request = repos.request(repo, "current", .{});
    request.unix_seconds = test_unix_seconds + 60;
    const next = try capture(repos.arena, request);
    _ = try expectStored(next);
    try testing.expectEqual(IndexStart.copied, next.index.?);
    try testing.expectEqualStrings("changed", try repos.storedFile(repo, next.tree.?, "a.txt"));
    try testing.expectEqualStrings(parent, try repos.storeGit(repo, &.{ "rev-parse", try repos.arena.print("{s}^", .{next.commit.?}) }));
}

test "capture retention: an evicted session's own objects leave the store and the space drops" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const repos = try TestRepos.init(arena_state.allocator(), tmp.dir);
    defer repos.deinit();
    try repos.initRepo("repo");
    try repos.write("repo/a.txt", "shared\n");
    _ = try repos.gitIn("repo", &.{ "add", "-A" });
    try repos.commitAll("repo", "first");
    const repo = try repos.repository("repo");

    _ = try captureAt(repos, repo, "kept", test_unix_seconds);
    try repos.write("repo/big.bin", try repos.randomBytes(1024 * 1024, 7));
    _ = try captureAt(repos, repo, "old", test_unix_seconds - 100);
    const blob = std.mem.trimEnd(u8, try repos.storeGit(repo, &.{ "rev-parse", try repos.arena.print("{s}:big.bin", .{(try repos.storeRef(repo, try repos.sessionRef(repo, "old"))).?}) }), "\n");
    try repos.remove("repo/big.bin");
    var sessions: TestSessions = .{ .arena = repos.arena };

    const before = (try retention.admit(repos.arena, try retentionConfig(repos, "kept", &sessions, retention.budget_bytes, retention.target_bytes))).used.?;
    try testing.expect(before > 1024 * 1024);
    std.Io.Dir.deleteFileAbsolute(testing.io, try std.Io.Dir.path.join(repos.arena, &.{ repos.profile, "captures", "usage" })) catch {};
    try ageLooseObjects(repos, repo);
    const admission = try retention.admit(repos.arena, try retentionConfig(repos, "kept", &sessions, before - 1, before - 512 * 1024));
    try testing.expect(admission.maintained);
    try testing.expectEqual(@as(usize, 1), admission.evicted.len);
    try testing.expect(admission.admit);
    try testing.expect(admission.used.? < before - 512 * 1024);
    try testing.expect(!try storeHasObject(repos, repo, blob));
    const kept = (try repos.storeRef(repo, try repos.sessionRef(repo, "kept"))).?;
    try testing.expectEqualStrings("shared", try repos.storedFile(repo, kept, "a.txt"));
}

test "capture retention: a prune a crash stopped is finished, and a held worktree leaves its store unpruned" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const repos = try TestRepos.init(arena_state.allocator(), tmp.dir);
    defer repos.deinit();
    try repos.initRepo("repo");
    try repos.write("repo/a.txt", "a\n");
    _ = try repos.gitIn("repo", &.{ "add", "-A" });
    try repos.commitAll("repo", "first");
    const repo = try repos.repository("repo");
    _ = try captureAt(repos, repo, "current", test_unix_seconds);
    try repos.write("repo/big.bin", try repos.randomBytes(256 * 1024, 9));
    const old_commit = try captureAt(repos, repo, "old", test_unix_seconds);
    const blob = std.mem.trimEnd(u8, try repos.storeGit(repo, &.{ "rev-parse", try repos.arena.print("{s}:big.bin", .{old_commit}) }), "\n");
    try TestRepos.writeAbsolute(try markerPath(repos, repo), "");
    _ = try repos.storeGit(repo, &.{ "update-ref", "-d", try repos.sessionRef(repo, "old") });
    var sessions: TestSessions = .{ .arena = repos.arena };

    const worktree_lock = try std.Io.Dir.path.join(repos.arena, &.{ try worktreeDir(repos.arena, try storeDir(repos.arena, repos.profile, repo.common_dir), repo.git_dir), "lock" });
    {
        const held = try std.Io.Dir.createFileAbsolute(testing.io, worktree_lock, .{ .truncate = false, .read = true });
        defer held.close(testing.io);
        try testing.expect(try held.tryLock(testing.io, .exclusive));
        var config = try retentionConfig(repos, "current", &sessions, 1, 1);
        config.deadline = .fromNow(testing.io, .{ .clock = .awake, .raw = .fromMilliseconds(300) });
        const blocked = try retention.admit(repos.arena, config);
        try testing.expect(blocked.maintained);
        try testing.expect(try storeHasObject(repos, repo, blob));
    }
    {
        const init_lock = try std.Io.Dir.path.join(repos.arena, &.{ try storeDir(repos.arena, repos.profile, repo.common_dir), "init.lock" });
        const held = try std.Io.Dir.createFileAbsolute(testing.io, init_lock, .{ .truncate = false, .read = true });
        defer held.close(testing.io);
        try testing.expect(try held.tryLock(testing.io, .exclusive));
        std.Io.Dir.deleteFileAbsolute(testing.io, try std.Io.Dir.path.join(repos.arena, &.{ repos.profile, "captures", "usage" })) catch {};
        var config = try retentionConfig(repos, "current", &sessions, 1, 1);
        config.deadline = .fromNow(testing.io, .{ .clock = .awake, .raw = .fromMilliseconds(300) });
        _ = try retention.admit(repos.arena, config);
        try testing.expect(try storeHasObject(repos, repo, blob));
    }
    std.Io.Dir.deleteFileAbsolute(testing.io, try std.Io.Dir.path.join(repos.arena, &.{ repos.profile, "captures", "usage" })) catch {};
    try ageLooseObjects(repos, repo);
    const admission = try retention.admit(repos.arena, try retentionConfig(repos, "current", &sessions, 1, 1));
    try testing.expect(admission.maintained);
    try testing.expectEqual(@as(usize, 0), admission.evicted.len);
    try testing.expect(!try storeHasObject(repos, repo, blob));
    try testing.expect(!try TestRepos.existsAbsolute(try markerPath(repos, repo)));
}

test "capture retention: a store that cannot be pruned stops eviction after the session whose refs left it" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const repos = try TestRepos.init(arena_state.allocator(), tmp.dir);
    defer repos.deinit();
    try repos.initRepo("repo");
    try repos.write("repo/a.txt", "a\n");
    _ = try repos.gitIn("repo", &.{ "add", "-A" });
    try repos.commitAll("repo", "first");
    const repo = try repos.repository("repo");
    _ = try captureAt(repos, repo, "oldest", test_unix_seconds - 200);
    _ = try captureAt(repos, repo, "older", test_unix_seconds - 100);
    _ = try captureAt(repos, repo, "current", test_unix_seconds);

    const pack = try std.Io.Dir.path.join(repos.arena, &.{ try repos.store(repo), "objects", "pack" });
    var pack_dir = try std.Io.Dir.openDirAbsolute(testing.io, pack, .{ .iterate = true });
    defer pack_dir.close(testing.io);
    try pack_dir.setPermissions(testing.io, .fromMode(0o500));
    defer pack_dir.setPermissions(testing.io, .fromMode(0o700)) catch {};
    const probe = try std.Io.Dir.path.join(repos.arena, &.{ pack, "probe" });
    if (std.Io.Dir.createFileAbsolute(testing.io, probe, .{})) |file| {
        file.close(testing.io);
        return error.SkipZigTest;
    } else |_| {}

    var sessions: TestSessions = .{ .arena = repos.arena };
    const admission = try retention.admit(repos.arena, try retentionConfig(repos, "current", &sessions, 1, 1));
    try testing.expect(admission.maintained);
    try testing.expect(!admission.admit);
    try testing.expectEqual(@as(usize, 1), admission.evicted.len);
    try testing.expectEqualStrings(try sessionKey(repos.arena, "oldest"), admission.evicted[0].key);
    try testing.expect((try repos.storeRef(repo, try repos.sessionRef(repo, "oldest"))) == null);
    try testing.expect((try repos.storeRef(repo, try repos.sessionRef(repo, "older"))) != null);
    try testing.expectEqual(@as(usize, 2), (try journalLines(repos)).len);
    try testing.expectEqual(@as(?retention.Refusal, .maintenance_failed), admission.refusal);
    try testing.expect(try TestRepos.existsAbsolute(try markerPath(repos, repo)));
    const usage = try TestRepos.readAbsolute(repos.arena, try std.Io.Dir.path.join(repos.arena, &.{ repos.profile, "captures", "usage" }));
    try testing.expect(std.mem.startsWith(u8, usage, try repos.arena.print("v2 {d} ", .{admission.used.?})));
}

test "capture retention: a session a capture reopens keeps its refs, and the journal and result say so" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const repos = try TestRepos.init(arena_state.allocator(), tmp.dir);
    defer repos.deinit();
    try repos.initRepo("repo");
    try repos.write("repo/a.txt", "a\n");
    _ = try repos.gitIn("repo", &.{ "add", "-A" });
    try repos.commitAll("repo", "first");
    const repo = try repos.repository("repo");
    _ = try captureAt(repos, repo, "reopened", test_unix_seconds - 200);
    try repos.write("repo/a.txt", "b\n");
    const newer = try captureAt(repos, repo, "newer", test_unix_seconds - 100);
    _ = try captureAt(repos, repo, "current", test_unix_seconds);

    var sessions: TestSessions = .{ .arena = repos.arena, .moved = .{ .repos = repos, .repo = repo, .id = "reopened", .to = newer } };
    const admission = try retention.admit(repos.arena, try retentionConfig(repos, "current", &sessions, 1, 1));
    try testing.expect(admission.maintained);
    try testing.expectEqual(@as(usize, 1), admission.evicted.len);
    try testing.expectEqualStrings(try sessionKey(repos.arena, "newer"), admission.evicted[0].key);
    try testing.expectEqual(@as(usize, 1), admission.evicted[0].refs);
    try testing.expectEqualStrings(newer, (try repos.storeRef(repo, try repos.sessionRef(repo, "reopened"))).?);

    const expected = [_]struct { []const u8, []const u8, i64, ?i64, ?i64 }{
        .{ "reopened", "intent", 1, null, null },
        .{ "reopened", "done", 0, 1, 0 },
        .{ "newer", "intent", 1, null, null },
        .{ "newer", "done", 1, 0, 0 },
    };
    const lines = try journalLines(repos);
    try testing.expectEqual(expected.len, lines.len);
    for (expected, lines) |want, line| {
        const parsed = (try std.json.parseFromSliceLeaky(std.json.Value, repos.arena, line, .{})).object;
        try testing.expectEqualStrings(try sessionKey(repos.arena, want[0]), parsed.get("session_key").?.string);
        try testing.expectEqualStrings(want[1], parsed.get("phase").?.string);
        try testing.expectEqual(want[2], parsed.get("refs").?.integer);
        try testing.expectEqual(want[3], if (parsed.get("kept")) |kept| kept.integer else null);
        try testing.expectEqual(want[4], if (parsed.get("failed")) |failed| failed.integer else null);
    }
}

test "capture retention: only a store that wrote objects since its measure is walked again" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const repos = try TestRepos.init(arena_state.allocator(), tmp.dir);
    defer repos.deinit();
    var sessions: TestSessions = .{ .arena = repos.arena };
    try repos.initRepo("repo");
    try repos.write("repo/a.txt", "a\n");
    const repo = try repos.repository("repo");
    try repos.initRepo("other");
    try repos.write("other/b.txt", "b\n");
    const other = try repos.repository("other");
    _ = try captureAt(repos, repo, "one", test_unix_seconds);
    _ = try captureAt(repos, other, "one", test_unix_seconds);
    try settle(repos);
    _ = try retention.admit(repos.arena, try retentionConfig(repos, "one", &sessions, retention.budget_bytes, retention.target_bytes));
    const written = try storeName(repos, repo);
    const untouched = try storeName(repos, other);
    const written_before = try std.fmt.parseInt(u64, (try usageField(repos, written, 1)).?, 10);
    try setUsageField(repos, untouched, 1, "4096");

    try repos.write("repo/big.bin", try repos.randomBytes(256 * 1024, 11));
    _ = try captureAt(repos, repo, "one", test_unix_seconds + 1);
    try settle(repos);
    const admission = try retention.admit(repos.arena, try retentionConfig(repos, "one", &sessions, retention.budget_bytes, retention.target_bytes));
    try testing.expect(admission.admit);
    try testing.expectEqualStrings("4096", (try usageField(repos, untouched, 1)).?);
    const written_after = try std.fmt.parseInt(u64, (try usageField(repos, written, 1)).?, 10);
    try testing.expect(written_after >= written_before + 256 * 1024);
    try testing.expect(std.mem.startsWith(u8, try TestRepos.readAbsolute(repos.arena, try usagePath(repos)), try repos.arena.print("v2 {d} ", .{admission.used.?})));
}

test "capture retention: a usage file in the one-line format walks every store again" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const repos = try TestRepos.init(arena_state.allocator(), tmp.dir);
    defer repos.deinit();
    var sessions: TestSessions = .{ .arena = repos.arena };
    try repos.initRepo("repo");
    try repos.write("repo/a.txt", "a\n");
    const repo = try repos.repository("repo");
    _ = try captureAt(repos, repo, "one", test_unix_seconds);
    try settle(repos);
    try TestRepos.writeAbsolute(try usagePath(repos), try repos.arena.print("100 {d}\n", .{io_mod.milliTimestamp()}));

    const admission = try retention.admit(repos.arena, try retentionConfig(repos, "one", &sessions, retention.budget_bytes, retention.target_bytes));
    try testing.expect(admission.used.? > 100);
    try testing.expect(std.mem.startsWith(u8, try TestRepos.readAbsolute(repos.arena, try usagePath(repos)), try repos.arena.print("v2 {d} ", .{admission.used.?})));
    try testing.expect((try usageField(repos, try storeName(repos, repo), 1)) != null);
}

test "capture retention: a store that is gone drops out of the space" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const repos = try TestRepos.init(arena_state.allocator(), tmp.dir);
    defer repos.deinit();
    var sessions: TestSessions = .{ .arena = repos.arena };
    try repos.initRepo("repo");
    try repos.write("repo/a.txt", "a\n");
    const repo = try repos.repository("repo");
    try repos.initRepo("other");
    try repos.write("other/big.bin", try repos.randomBytes(256 * 1024, 13));
    const other = try repos.repository("other");
    _ = try captureAt(repos, repo, "one", test_unix_seconds);
    _ = try captureAt(repos, other, "one", test_unix_seconds);
    try settle(repos);
    const before = (try retention.admit(repos.arena, try retentionConfig(repos, "one", &sessions, retention.budget_bytes, retention.target_bytes))).used.?;
    const gone = try storeName(repos, other);
    const gone_bytes = try std.fmt.parseInt(u64, (try usageField(repos, gone, 1)).?, 10);
    try testing.expect(gone_bytes > 0);

    try std.Io.Dir.cwd().deleteTree(testing.io, try storeDir(repos.arena, repos.profile, other.common_dir));
    const after = (try retention.admit(repos.arena, try retentionConfig(repos, "one", &sessions, retention.budget_bytes, retention.target_bytes))).used.?;
    try testing.expect(after + gone_bytes <= before + 4096);
    try testing.expect(after < before);
    try testing.expect((try usageField(repos, gone, 1)) == null);
    try testing.expect((try usageField(repos, try storeName(repos, repo), 1)) != null);
}

test "capture retention: eviction does not wait on stores that lost no refs" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const repos = try TestRepos.init(arena_state.allocator(), tmp.dir);
    defer repos.deinit();
    try repos.initRepo("repo");
    try repos.write("repo/a.txt", "a\n");
    _ = try repos.gitIn("repo", &.{ "add", "-A" });
    try repos.commitAll("repo", "first");
    const repo = try repos.repository("repo");
    try repos.write("repo/big.bin", try repos.randomBytes(256 * 1024, 17));
    const old_commit = try captureAt(repos, repo, "old", test_unix_seconds - 100);
    const blob = std.mem.trimEnd(u8, try repos.storeGit(repo, &.{ "rev-parse", try repos.arena.print("{s}:big.bin", .{old_commit}) }), "\n");
    try repos.remove("repo/big.bin");
    _ = try captureAt(repos, repo, "current", test_unix_seconds);

    var held: std.ArrayList(std.Io.File) = .empty;
    defer for (held.items) |file| file.close(testing.io);
    for ([_][]const u8{ "one", "two", "three" }) |name| {
        try repos.initRepo(name);
        try repos.write(try repos.arena.print("{s}/b.txt", .{name}), "b\n");
        const other = try repos.repository(name);
        _ = try captureAt(repos, other, "current", test_unix_seconds);
        const lock = try std.Io.Dir.createFileAbsolute(testing.io, try initLockPath(repos.arena, try storeDir(repos.arena, repos.profile, other.common_dir)), .{ .truncate = false, .read = true });
        try held.append(repos.arena, lock);
        try testing.expect(try lock.tryLock(testing.io, .exclusive));
    }

    var sessions: TestSessions = .{ .arena = repos.arena };
    var config = try retentionConfig(repos, "current", &sessions, 1, 1);
    config.deadline = .fromNow(testing.io, .{ .clock = .awake, .raw = .fromMilliseconds(5000) });
    try ageLooseObjects(repos, repo);
    const admission = try retention.admit(repos.arena, config);
    try testing.expect(admission.maintained);
    try testing.expectEqual(@as(usize, 1), admission.evicted.len);
    try testing.expectEqualStrings(try sessionKey(repos.arena, "old"), admission.evicted[0].key);
    try testing.expect(!try storeHasObject(repos, repo, blob));
    try testing.expect(!try TestRepos.existsAbsolute(try markerPath(repos, repo)));
    try testing.expect((try repos.storeRef(repo, try repos.sessionRef(repo, "current"))) != null);
}

test "capture retention: a measure that fails after finishing a stopped prune evicts nothing" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const repos = try TestRepos.init(arena_state.allocator(), tmp.dir);
    defer repos.deinit();
    try repos.initRepo("repo");
    try repos.write("repo/a.txt", "a\n");
    _ = try repos.gitIn("repo", &.{ "add", "-A" });
    try repos.commitAll("repo", "first");
    const repo = try repos.repository("repo");
    _ = try captureAt(repos, repo, "old", test_unix_seconds - 100);
    _ = try captureAt(repos, repo, "current", test_unix_seconds);
    var sessions: TestSessions = .{ .arena = repos.arena };
    try settle(repos);
    _ = try retention.admit(repos.arena, try retentionConfig(repos, "current", &sessions, retention.budget_bytes, retention.target_bytes));

    try TestRepos.writeAbsolute(try markerPath(repos, repo), "");
    const blocked = (try blockedFolder(repos, try storeDir(repos.arena, repos.profile, repo.common_dir))) orelse return error.SkipZigTest;
    defer unblock(blocked);
    const admission = try retention.admit(repos.arena, try retentionConfig(repos, "current", &sessions, 1, 1));
    try testing.expect(admission.maintained);
    try testing.expect(!admission.admit);
    try testing.expectEqual(@as(?retention.Refusal, .measure_failed), admission.refusal);
    try testing.expectEqual(@as(usize, 0), admission.evicted.len);
    try testing.expect((try repos.storeRef(repo, try repos.sessionRef(repo, "old"))) != null);
    try testing.expectEqual(@as(usize, 0), (try journalLines(repos)).len);
    try testing.expect(!try TestRepos.existsAbsolute(try markerPath(repos, repo)));
}

test "capture retention: a measure that fails after an eviction stops the next one" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const repos = try TestRepos.init(arena_state.allocator(), tmp.dir);
    defer repos.deinit();
    try repos.initRepo("repo");
    try repos.write("repo/a.txt", "a\n");
    _ = try repos.gitIn("repo", &.{ "add", "-A" });
    try repos.commitAll("repo", "first");
    const repo = try repos.repository("repo");
    _ = try captureAt(repos, repo, "oldest", test_unix_seconds - 200);
    _ = try captureAt(repos, repo, "older", test_unix_seconds - 100);
    _ = try captureAt(repos, repo, "current", test_unix_seconds);
    var sessions: TestSessions = .{ .arena = repos.arena };
    try settle(repos);
    _ = try retention.admit(repos.arena, try retentionConfig(repos, "current", &sessions, retention.budget_bytes, retention.target_bytes));

    const blocked = (try blockedFolder(repos, try storeDir(repos.arena, repos.profile, repo.common_dir))) orelse return error.SkipZigTest;
    defer unblock(blocked);
    const admission = try retention.admit(repos.arena, try retentionConfig(repos, "current", &sessions, 1, 1));
    try testing.expect(admission.maintained);
    try testing.expectEqual(@as(?retention.Refusal, .measure_failed), admission.refusal);
    try testing.expectEqual(@as(usize, 1), admission.evicted.len);
    try testing.expectEqualStrings(try sessionKey(repos.arena, "oldest"), admission.evicted[0].key);
    try testing.expect((try repos.storeRef(repo, try repos.sessionRef(repo, "older"))) != null);
    try testing.expectEqual(@as(usize, 2), (try journalLines(repos)).len);
}

test "capture retention: a held maintenance lock refuses as busy, and a journal that cannot be written stops eviction before any ref goes" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const repos = try TestRepos.init(arena_state.allocator(), tmp.dir);
    defer repos.deinit();
    try repos.initRepo("repo");
    try repos.write("repo/a.txt", "a\n");
    const repo = try repos.repository("repo");
    _ = try captureAt(repos, repo, "old", test_unix_seconds - 100);
    _ = try captureAt(repos, repo, "current", test_unix_seconds);
    var sessions: TestSessions = .{ .arena = repos.arena };
    const captures = try std.Io.Dir.path.join(repos.arena, &.{ repos.profile, "captures" });

    {
        const held = try std.Io.Dir.createFileAbsolute(testing.io, try std.Io.Dir.path.join(repos.arena, &.{ captures, "maintenance.lock" }), .{ .truncate = false, .read = true });
        defer held.close(testing.io);
        try testing.expect(try held.tryLock(testing.io, .exclusive));
        const busy = try retention.admit(repos.arena, try retentionConfig(repos, "current", &sessions, 1, 1));
        try testing.expect(!busy.admit);
        try testing.expect(!busy.maintained);
        try testing.expectEqual(@as(?retention.Refusal, .busy), busy.refusal);
    }

    try std.Io.Dir.cwd().createDirPath(testing.io, try std.Io.Dir.path.join(repos.arena, &.{ captures, "evictions.jsonl" }));
    const admission = try retention.admit(repos.arena, try retentionConfig(repos, "current", &sessions, 1, 1));
    try testing.expect(admission.maintained);
    try testing.expect(!admission.admit);
    try testing.expectEqual(@as(?retention.Refusal, .maintenance_failed), admission.refusal);
    try testing.expectEqual(@as(usize, 0), admission.evicted.len);
    try testing.expect((try repos.storeRef(repo, try repos.sessionRef(repo, "old"))) != null);
}

test "capture retention: a write in the same tick of a coarse file clock is not missed" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const repos = try TestRepos.init(arena_state.allocator(), tmp.dir);
    defer repos.deinit();
    var sessions: TestSessions = .{ .arena = repos.arena };
    try repos.initRepo("repo");
    try repos.write("repo/a.txt", "a\n");
    const repo = try repos.repository("repo");
    _ = try captureAt(repos, repo, "one", test_unix_seconds);
    const name = try storeName(repos, repo);
    const objects = try std.Io.Dir.path.join(repos.arena, &.{ try repos.store(repo), "objects" });

    const tick: i96 = @intCast(io_mod.nanoTimestamp() - std.time.ns_per_s);
    try setObjectTimes(objects, tick, false);
    _ = try retention.admit(repos.arena, try retentionConfig(repos, "one", &sessions, retention.budget_bytes, retention.target_bytes));
    try testing.expectEqualStrings("0000000000000000", (try usageField(repos, name, 3)).?);
    const before = try std.fmt.parseInt(u64, (try usageField(repos, name, 1)).?, 10);

    try TestRepos.writeAbsolute(try std.Io.Dir.path.join(repos.arena, &.{ objects, "pack", "late.pack" }), try repos.randomBytes(256 * 1024, 19));
    try setObjectTimes(objects, tick, false);
    _ = try retention.admit(repos.arena, try retentionConfig(repos, "one", &sessions, retention.budget_bytes, retention.target_bytes));
    try testing.expect(try std.fmt.parseInt(u64, (try usageField(repos, name, 1)).?, 10) >= before + 256 * 1024);
}

test "capture retention: a kept ref leaves a prune a stopped maintenance owes, and the next maintenance finishes it" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const repos = try TestRepos.init(arena_state.allocator(), tmp.dir);
    defer repos.deinit();
    try repos.initRepo("repo");
    try repos.write("repo/a.txt", "a\n");
    _ = try repos.gitIn("repo", &.{ "add", "-A" });
    try repos.commitAll("repo", "first");
    const repo = try repos.repository("repo");
    const current_commit = try captureAt(repos, repo, "current", test_unix_seconds);
    _ = try captureAt(repos, repo, "y", test_unix_seconds - 100);
    try repos.write("repo/big.bin", try repos.randomBytes(256 * 1024, 23));
    const old_commit = try captureAt(repos, repo, "old", test_unix_seconds);
    const blob = std.mem.trimEnd(u8, try repos.storeGit(repo, &.{ "rev-parse", try repos.arena.print("{s}:big.bin", .{old_commit}) }), "\n");
    try TestRepos.writeAbsolute(try markerPath(repos, repo), "");
    _ = try repos.storeGit(repo, &.{ "update-ref", "-d", try repos.sessionRef(repo, "old") });

    var sessions: TestSessions = .{ .arena = repos.arena, .moved = .{ .repos = repos, .repo = repo, .id = "y", .to = current_commit } };
    const worktree_lock = try std.Io.Dir.path.join(repos.arena, &.{ try worktreeDir(repos.arena, try storeDir(repos.arena, repos.profile, repo.common_dir), repo.git_dir), "lock" });
    {
        const held = try std.Io.Dir.createFileAbsolute(testing.io, worktree_lock, .{ .truncate = false, .read = true });
        defer held.close(testing.io);
        try testing.expect(try held.tryLock(testing.io, .exclusive));
        var config = try retentionConfig(repos, "current", &sessions, 1, 1);
        config.deadline = .fromNow(testing.io, .{ .clock = .awake, .raw = .fromMilliseconds(2000) });
        const blocked = try retention.admit(repos.arena, config);
        try testing.expect(blocked.maintained);
        try testing.expectEqual(@as(usize, 0), blocked.evicted.len);
        try testing.expect((try repos.storeRef(repo, try repos.sessionRef(repo, "y"))) != null);
    }
    try testing.expect(try storeHasObject(repos, repo, blob));
    try testing.expect(try TestRepos.existsAbsolute(try markerPath(repos, repo)));

    sessions.moved = null;
    std.Io.Dir.deleteFileAbsolute(testing.io, try usagePath(repos)) catch {};
    try ageLooseObjects(repos, repo);
    const admission = try retention.admit(repos.arena, try retentionConfig(repos, "current", &sessions, 1, 1));
    try testing.expect(admission.maintained);
    try testing.expect(!try storeHasObject(repos, repo, blob));
    try testing.expect(!try TestRepos.existsAbsolute(try markerPath(repos, repo)));
    try testing.expect((try repos.storeRef(repo, try repos.sessionRef(repo, "current"))) != null);
}

fn editingCaptures(repos: TestRepos, repo: Repository, session_id: []const u8, count: usize, first_seconds: i64, seed: u64) ![]const u8 {
    const path = try repos.arena.print("{s}/edited.bin", .{std.Io.Dir.path.basename(repo.work_tree)});
    const bytes = try repos.arena.dupe(u8, try repos.randomBytes(64 * 1024, seed));
    var last: []const u8 = "";
    for (0..count) |i| {
        bytes[(i * 4099) % bytes.len] +%= 1;
        try repos.write(path, bytes);
        last = try captureAt(repos, repo, session_id, first_seconds + @as(i64, @intCast(i)));
    }
    return last;
}

fn storeUnpacked(repos: TestRepos, repo: Repository) !bool {
    return !std.mem.startsWith(u8, try repos.storeGit(repo, &.{ "count-objects", "-v" }), "count: 0\n");
}

test "capture retention: a store of loose objects is packed before eviction, and nothing is evicted when the pack is enough" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const repos = try TestRepos.init(arena_state.allocator(), tmp.dir);
    defer repos.deinit();
    try repos.initRepo("repo");
    try repos.write("repo/a.txt", "a\n");
    _ = try repos.gitIn("repo", &.{ "add", "-A" });
    try repos.commitAll("repo", "first");
    const repo = try repos.repository("repo");
    const old_last = try editingCaptures(repos, repo, "old", 24, test_unix_seconds - 100, 29);
    _ = try captureAt(repos, repo, "current", test_unix_seconds);
    try testing.expect(try storeUnpacked(repos, repo));
    var sessions: TestSessions = .{ .arena = repos.arena };
    const before = (try retention.admit(repos.arena, try retentionConfig(repos, "current", &sessions, retention.budget_bytes, retention.target_bytes))).used.?;
    try testing.expect(before > 24 * 64 * 1024);

    std.Io.Dir.deleteFileAbsolute(testing.io, try usagePath(repos)) catch {};
    var config = try retentionConfig(repos, "current", &sessions, before - 1, before / 2);
    config.repack_loose = 16;
    const admission = try retention.admit(repos.arena, config);
    try testing.expect(admission.maintained);
    try testing.expect(admission.admit);
    try testing.expectEqual(@as(usize, 0), admission.evicted.len);
    try testing.expect(admission.used.? < before / 2);
    try testing.expectEqual(@as(usize, 0), (try journalLines(repos)).len);
    try testing.expect(!try storeUnpacked(repos, repo));
    try testing.expectEqualStrings(old_last, (try repos.storeRef(repo, try repos.sessionRef(repo, "old"))).?);
    _ = try repos.storeGit(repo, &.{ "cat-file", "-e", try repos.arena.print("{s}~23:edited.bin", .{old_last}) });
    try testing.expect(!try TestRepos.existsAbsolute(try markerPath(repos, repo)));
}

test "capture retention: a loose store that cannot be packed evicts only what the measured space needs" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const repos = try TestRepos.init(arena_state.allocator(), tmp.dir);
    defer repos.deinit();
    try repos.initRepo("loose");
    try repos.write("loose/a.txt", "a\n");
    const loose = try repos.repository("loose");
    _ = try editingCaptures(repos, loose, "current", 12, test_unix_seconds, 31);
    try repos.initRepo("repo");
    try repos.write("repo/a.txt", "a\n");
    _ = try repos.gitIn("repo", &.{ "add", "-A" });
    try repos.commitAll("repo", "first");
    const repo = try repos.repository("repo");
    _ = try captureAt(repos, repo, "current", test_unix_seconds);
    try repos.write("repo/older.bin", try repos.randomBytes(512 * 1024, 37));
    _ = try captureAt(repos, repo, "older", test_unix_seconds - 200);
    try repos.remove("repo/older.bin");
    try repos.write("repo/old.bin", try repos.randomBytes(512 * 1024, 41));
    _ = try captureAt(repos, repo, "old", test_unix_seconds - 100);
    try repos.remove("repo/old.bin");
    var sessions: TestSessions = .{ .arena = repos.arena };
    const before = (try retention.admit(repos.arena, try retentionConfig(repos, "current", &sessions, retention.budget_bytes, retention.target_bytes))).used.?;

    const held = try std.Io.Dir.createFileAbsolute(testing.io, try initLockPath(repos.arena, try storeDir(repos.arena, repos.profile, loose.common_dir)), .{ .truncate = false, .read = true });
    defer held.close(testing.io);
    try testing.expect(try held.tryLock(testing.io, .exclusive));
    std.Io.Dir.deleteFileAbsolute(testing.io, try usagePath(repos)) catch {};
    var config = try retentionConfig(repos, "current", &sessions, before - 1, before - 300 * 1024);
    config.deadline = .fromNow(testing.io, .{ .clock = .awake, .raw = .fromMilliseconds(5000) });
    config.repack_loose = 16;
    const admission = try retention.admit(repos.arena, config);
    try testing.expect(admission.maintained);
    try testing.expect(admission.admit);
    try testing.expectEqual(@as(usize, 1), admission.evicted.len);
    try testing.expectEqualStrings(try sessionKey(repos.arena, "older"), admission.evicted[0].key);
    try testing.expect((try repos.storeRef(repo, try repos.sessionRef(repo, "old"))) != null);
    try testing.expect(try storeUnpacked(repos, loose));
    try testing.expect((try repos.storeRef(loose, try repos.sessionRef(loose, "current"))) != null);
}

test "capture retention: a store whose prune keeps failing loses no more sessions" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const repos = try TestRepos.init(arena_state.allocator(), tmp.dir);
    defer repos.deinit();
    try repos.initRepo("repo");
    try repos.write("repo/a.txt", "a\n");
    _ = try repos.gitIn("repo", &.{ "add", "-A" });
    try repos.commitAll("repo", "first");
    const repo = try repos.repository("repo");
    _ = try captureAt(repos, repo, "oldest", test_unix_seconds - 200);
    _ = try captureAt(repos, repo, "older", test_unix_seconds - 100);
    _ = try captureAt(repos, repo, "current", test_unix_seconds);
    var sessions: TestSessions = .{ .arena = repos.arena };
    const worktree_lock = try std.Io.Dir.path.join(repos.arena, &.{ try worktreeDir(repos.arena, try storeDir(repos.arena, repos.profile, repo.common_dir), repo.git_dir), "lock" });
    const held = try std.Io.Dir.createFileAbsolute(testing.io, worktree_lock, .{ .truncate = false, .read = true });
    defer held.close(testing.io);
    try testing.expect(try held.tryLock(testing.io, .exclusive));

    var first_config = try retentionConfig(repos, "current", &sessions, 1, 1);
    first_config.deadline = .fromNow(testing.io, .{ .clock = .awake, .raw = .fromMilliseconds(1000) });
    _ = try retention.admit(repos.arena, first_config);
    try testing.expect((try repos.storeRef(repo, try repos.sessionRef(repo, "oldest"))) == null);
    try testing.expect((try repos.storeRef(repo, try repos.sessionRef(repo, "older"))) != null);

    try setUsageField(repos, "v2", 2, "0");
    var second_config = try retentionConfig(repos, "current", &sessions, 1, 1);
    second_config.deadline = .fromNow(testing.io, .{ .clock = .awake, .raw = .fromMilliseconds(1000) });
    _ = try retention.admit(repos.arena, second_config);
    const older_left = (try repos.storeRef(repo, try repos.sessionRef(repo, "older"))) != null;
    try testing.expect(older_left);
}

test "capture retention: a session open in another process is never evicted, even when the catalog lacks it" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const repos = try TestRepos.init(arena_state.allocator(), tmp.dir);
    defer repos.deinit();
    try repos.initRepo("repo");
    try repos.write("repo/a.txt", "a\n");
    _ = try repos.gitIn("repo", &.{ "add", "-A" });
    try repos.commitAll("repo", "first");
    const repo = try repos.repository("repo");
    _ = try captureAt(repos, repo, "fresh-elsewhere", test_unix_seconds - 100);
    _ = try captureAt(repos, repo, "current", test_unix_seconds);
    var sessions: TestSessions = .{ .arena = repos.arena, .missing = &.{"fresh-elsewhere"}, .busy_ids = &.{"fresh-elsewhere"} };
    _ = try retention.admit(repos.arena, try retentionConfig(repos, "current", &sessions, 1, 1));
    const kept = (try repos.storeRef(repo, try repos.sessionRef(repo, "fresh-elsewhere"))) != null;
    try testing.expect(kept);
}

test "capture retention: a cancel ends a maintenance that waits on a store lock" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const repos = try TestRepos.init(arena_state.allocator(), tmp.dir);
    defer repos.deinit();
    try repos.initRepo("repo");
    try repos.write("repo/a.txt", "a\n");
    _ = try repos.gitIn("repo", &.{ "add", "-A" });
    try repos.commitAll("repo", "first");
    const repo = try repos.repository("repo");
    _ = try captureAt(repos, repo, "old", test_unix_seconds - 100);
    _ = try captureAt(repos, repo, "current", test_unix_seconds);
    try TestRepos.writeAbsolute(try markerPath(repos, repo), "");
    const worktree_lock = try std.Io.Dir.path.join(repos.arena, &.{ try worktreeDir(repos.arena, try storeDir(repos.arena, repos.profile, repo.common_dir), repo.git_dir), "lock" });
    const held = try std.Io.Dir.createFileAbsolute(testing.io, worktree_lock, .{ .truncate = false, .read = true });
    defer held.close(testing.io);
    try testing.expect(try held.tryLock(testing.io, .exclusive));
    var sessions: TestSessions = .{ .arena = repos.arena };
    var flag = std.atomic.Value(bool).init(false);
    var config = try retentionConfig(repos, "current", &sessions, 1, 1);
    config.deadline = .fromNow(testing.io, .{ .clock = .awake, .raw = .fromMilliseconds(8000) });
    config.cancel = &flag;
    const setter = try std.Thread.spawn(.{}, struct {
        fn run(f: *std.atomic.Value(bool)) void {
            io_mod.sleep(200 * std.time.ns_per_ms);
            f.store(true, .release);
        }
    }.run, .{&flag});
    const start = io_mod.milliTimestamp();
    _ = try retention.admit(repos.arena, config);
    const elapsed = io_mod.milliTimestamp() - start;
    setter.join();
    try testing.expect(elapsed < 2000);
}

test "capture retention: symlinks and a planted usage never change the measure or reach a file outside the profile" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const repos = try TestRepos.init(arena_state.allocator(), tmp.dir);
    defer repos.deinit();
    try repos.initRepo("repo");
    try repos.write("repo/a.txt", "a\n");
    _ = try repos.gitIn("repo", &.{ "add", "-A" });
    try repos.commitAll("repo", "first");
    const repo = try repos.repository("repo");
    _ = try captureAt(repos, repo, "old", test_unix_seconds - 100);
    _ = try captureAt(repos, repo, "current", test_unix_seconds);
    var sessions: TestSessions = .{ .arena = repos.arena };
    const big = retention.budget_bytes;
    const before = (try retention.admit(repos.arena, try retentionConfig(repos, "current", &sessions, big, big))).used.?;
    try repos.write("outside/huge.bin", try repos.randomBytes(8 * 1024 * 1024, 3));
    const outside = try repos.path("outside");
    const captures = try std.Io.Dir.path.join(repos.arena, &.{ repos.profile, "captures" });
    try std.Io.Dir.cwd().symLink(testing.io, outside, try std.Io.Dir.path.join(repos.arena, &.{ captures, "0123456789abcdef0123456789abcdef" }), .{});
    try std.Io.Dir.cwd().symLink(testing.io, outside, try std.Io.Dir.path.join(repos.arena, &.{ try storeDir(repos.arena, repos.profile, repo.common_dir), "planted" }), .{});
    try repos.write("outside/usage", "v2 0 0\n");
    std.Io.Dir.deleteFileAbsolute(testing.io, try usagePath(repos)) catch {};
    try std.Io.Dir.cwd().symLink(testing.io, try repos.path("outside/usage"), try usagePath(repos), .{});
    const after = (try retention.admit(repos.arena, try retentionConfig(repos, "current", &sessions, big, big))).used.?;
    std.Io.Dir.deleteFileAbsolute(testing.io, try usagePath(repos)) catch {};
    const line = "v2 0 0\n";
    var huge: std.ArrayList(u8) = .empty;
    try huge.appendSlice(repos.arena, line);
    while (huge.items.len < 2 * 1024 * 1024) try huge.appendSlice(repos.arena, "#");
    try TestRepos.writeAbsolute(try usagePath(repos), huge.items);
    const huge_used = (try retention.admit(repos.arena, try retentionConfig(repos, "current", &sessions, big, big))).used.?;
    try repos.write("outside/victim.txt", "victim\n");
    try std.Io.Dir.cwd().symLink(testing.io, try repos.path("outside/victim.txt"), try std.Io.Dir.path.join(repos.arena, &.{ captures, "evictions.jsonl" }), .{});
    std.Io.Dir.deleteFileAbsolute(testing.io, try usagePath(repos)) catch {};
    _ = try retention.admit(repos.arena, try retentionConfig(repos, "current", &sessions, 1, 1));
    const victim = try repos.read("outside/victim.txt");
    try testing.expect(after < before + 1024 * 1024);
    try testing.expect(huge_used > 0);
    try testing.expectEqualStrings("victim\n", victim);
}

test "capture retention: a store with many loose objects is packed even under the budget" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const repos = try TestRepos.init(arena_state.allocator(), tmp.dir);
    defer repos.deinit();
    try repos.initRepo("repo");
    try repos.write("repo/a.txt", "a\n");
    _ = try repos.gitIn("repo", &.{ "add", "-A" });
    try repos.commitAll("repo", "first");
    try repos.write("repo/new.txt", "new\n");
    const repo = try repos.repository("repo");
    _ = try captureAt(repos, repo, "current", test_unix_seconds);
    var sessions: TestSessions = .{ .arena = repos.arena };
    var config = try retentionConfig(repos, "current", &sessions, retention.budget_bytes, retention.target_bytes);
    config.repack_loose = 1;

    const checked = try retention.check(repos.arena, config);
    try testing.expect(checked.admit);
    try testing.expect(checked.due);
    const admitted = try retention.admit(repos.arena, config);
    try testing.expect(admitted.admit);
    const counted = try repos.storeGit(repo, &.{"count-objects"});
    try testing.expect(std.mem.startsWith(u8, counted, "0 objects"));
}

test "capture store: a capture of an existing store skips at once when maintenance holds the store lock" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const repos = try TestRepos.init(arena_state.allocator(), tmp.dir);
    defer repos.deinit();
    try repos.makeShapes("repo");
    const repo = try repos.repository("repo");
    _ = try expectStored(try repos.captureRepo(repo, "first"));
    const store_dir = try storeDir(repos.arena, repos.profile, repo.common_dir);
    const held = try std.Io.Dir.createFileAbsolute(testing.io, try std.Io.Dir.path.join(repos.arena, &.{ store_dir, "init.lock" }), .{ .truncate = false, .read = true });
    defer held.close(testing.io);
    try testing.expect(try held.tryLock(testing.io, .exclusive));

    var request = repos.request(repo, "second", .{});
    request.deadline = .fromNow(testing.io, .{ .clock = .awake, .raw = .fromMilliseconds(1500) });
    const started = io_mod.milliTimestamp();
    const outcome = try capture(repos.arena, request);
    const took_ms = io_mod.milliTimestamp() - started;
    try testing.expectEqual(Status.unavailable, outcome.status);
    try testing.expectEqual(policy.Reason.capture_locked, outcome.reason.?);
    try testing.expect(took_ms < 1000);
}

test "capture store: a capture skips soon when maintenance holds the store lock and every worktree lock" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const repos = try TestRepos.init(arena_state.allocator(), tmp.dir);
    defer repos.deinit();
    try repos.makeShapes("repo");
    const repo = try repos.repository("repo");
    _ = try expectStored(try repos.captureRepo(repo, "first"));
    const store_dir = try storeDir(repos.arena, repos.profile, repo.common_dir);
    const held = try std.Io.Dir.createFileAbsolute(testing.io, try std.Io.Dir.path.join(repos.arena, &.{ store_dir, "init.lock" }), .{ .truncate = false, .read = true });
    defer held.close(testing.io);
    try testing.expect(try held.tryLock(testing.io, .exclusive));

    var worktree_locks: std.ArrayList(std.Io.File) = .empty;
    defer for (worktree_locks.items) |file| file.close(testing.io);
    const worktrees = try worktreesDir(repos.arena, store_dir);
    var dir = try std.Io.Dir.openDirAbsolute(testing.io, worktrees, .{ .iterate = true });
    defer dir.close(testing.io);
    var entries = dir.iterate();
    while (try entries.next(testing.io)) |entry| {
        if (entry.kind != .directory) continue;
        const lock_path = try std.Io.Dir.path.join(repos.arena, &.{ worktrees, entry.name, worktree_lock_name });
        const file = try std.Io.Dir.createFileAbsolute(testing.io, lock_path, .{ .truncate = false, .read = true });
        errdefer file.close(testing.io);
        try testing.expect(try file.tryLock(testing.io, .exclusive));
        try worktree_locks.append(repos.arena, file);
    }
    try testing.expect(worktree_locks.items.len > 0);

    var request = repos.request(repo, "second", .{});
    request.deadline = .fromNow(testing.io, .{ .clock = .awake, .raw = .fromMilliseconds(1500) });
    const started = io_mod.milliTimestamp();
    const outcome = try capture(repos.arena, request);
    const took_ms = io_mod.milliTimestamp() - started;
    try testing.expectEqual(Status.unavailable, outcome.status);
    try testing.expectEqual(policy.Reason.capture_locked, outcome.reason.?);
    try testing.expect(took_ms < 1000);
}

test "capture store: a capture waits its whole deadline for another capture of its worktree" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const repos = try TestRepos.init(arena_state.allocator(), tmp.dir);
    defer repos.deinit();
    try repos.makeShapes("repo");
    const repo = try repos.repository("repo");
    _ = try expectStored(try repos.captureRepo(repo, "first"));
    const store_dir = try storeDir(repos.arena, repos.profile, repo.common_dir);

    var worktree_locks: std.ArrayList(std.Io.File) = .empty;
    defer for (worktree_locks.items) |file| file.close(testing.io);
    const worktrees = try worktreesDir(repos.arena, store_dir);
    var dir = try std.Io.Dir.openDirAbsolute(testing.io, worktrees, .{ .iterate = true });
    defer dir.close(testing.io);
    var entries = dir.iterate();
    while (try entries.next(testing.io)) |entry| {
        if (entry.kind != .directory) continue;
        const lock_path = try std.Io.Dir.path.join(repos.arena, &.{ worktrees, entry.name, worktree_lock_name });
        const file = try std.Io.Dir.createFileAbsolute(testing.io, lock_path, .{ .truncate = false, .read = true });
        errdefer file.close(testing.io);
        try testing.expect(try file.tryLock(testing.io, .exclusive));
        try worktree_locks.append(repos.arena, file);
    }
    try testing.expect(worktree_locks.items.len > 0);

    var request = repos.request(repo, "second", .{});
    request.deadline = .fromNow(testing.io, .{ .clock = .awake, .raw = .fromMilliseconds(600) });
    const started = io_mod.milliTimestamp();
    const outcome = try capture(repos.arena, request);
    const took_ms = io_mod.milliTimestamp() - started;
    try testing.expectEqual(Status.unavailable, outcome.status);
    try testing.expectEqual(policy.Reason.capture_locked, outcome.reason.?);
    try testing.expect(took_ms >= 550);
}

test "capture retention: a marker left before the intent costs only a prune, and stale usage temps are removed" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const repos = try TestRepos.init(arena_state.allocator(), tmp.dir);
    defer repos.deinit();
    try repos.initRepo("repo");
    try repos.write("repo/a.txt", "a\n");
    _ = try repos.gitIn("repo", &.{ "add", "-A" });
    try repos.commitAll("repo", "first");
    const repo = try repos.repository("repo");
    _ = try captureAt(repos, repo, "old", test_unix_seconds - 100);
    _ = try captureAt(repos, repo, "current", test_unix_seconds);
    var sessions: TestSessions = .{ .arena = repos.arena };
    try TestRepos.writeAbsolute(try markerPath(repos, repo), "");
    const captures = try std.Io.Dir.path.join(repos.arena, &.{ repos.profile, "captures" });
    const past: std.Io.Timestamp = .{ .nanoseconds = @as(i96, test_unix_seconds) * std.time.ns_per_s };
    for (0..3) |i| {
        const temp = try repos.arena.print("{s}/usage.tmp-{d}", .{ captures, i });
        try TestRepos.writeAbsolute(temp, try repos.randomBytes(256 * 1024, i));
        try std.Io.Dir.cwd().setTimestamps(testing.io, temp, .{ .access_timestamp = .{ .new = past }, .modify_timestamp = .{ .new = past } });
    }
    const big = retention.budget_bytes;
    _ = try retention.admit(repos.arena, try retentionConfig(repos, "current", &sessions, big, big));
    const old_kept = (try repos.storeRef(repo, try repos.sessionRef(repo, "old"))) != null;
    std.Io.Dir.deleteFileAbsolute(testing.io, try usagePath(repos)) catch {};
    _ = try retention.admit(repos.arena, try retentionConfig(repos, "current", &sessions, 1, 1));
    const tmp_left = try TestRepos.existsAbsolute(try repos.arena.print("{s}/usage.tmp-0", .{captures}));
    try testing.expect(old_kept);
    try testing.expect(!tmp_left);
}

test "copyableIndex logs NotDir when parent or ancestor is a regular file" {
    const alloc = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "dir");
    try tmp.dir.writeFile(io, .{ .sub_path = "dir/index", .data = "DIRC" });
    try tmp.dir.writeFile(io, .{ .sub_path = "blocker", .data = "x" });

    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "trace.log" });
    defer alloc.free(trace_path);
    const present = try std.Io.Dir.path.join(alloc, &.{ root, "dir", "index" });
    defer alloc.free(present);
    const missing = try std.Io.Dir.path.join(alloc, &.{ root, "missing", "index" });
    defer alloc.free(missing);
    const parent_blocked = try std.Io.Dir.path.join(alloc, &.{ root, "blocker", "index" });
    defer alloc.free(parent_blocked);
    const ancestor_blocked = try std.Io.Dir.path.join(alloc, &.{ root, "blocker", "sub", "index" });
    defer alloc.free(ancestor_blocked);

    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTest(alloc, trace_path);

    try testing.expect(copyableIndex(io, present));
    try testing.expect(!copyableIndex(io, missing));
    try testing.expect(!copyableIndex(io, parent_blocked));
    try testing.expect(!copyableIndex(io, ancestor_blocked));

    const log_bytes = try tmp.dir.readFileAlloc(io, "trace.log", alloc, .limited(64 * 1024));
    defer alloc.free(log_bytes);
    try testing.expect(std.mem.find(u8, log_bytes, missing) == null);
    try testing.expect(std.mem.find(u8, log_bytes, "step=index_stat") != null);
    try testing.expect(std.mem.find(u8, log_bytes, parent_blocked) != null);
    try testing.expect(std.mem.find(u8, log_bytes, ancestor_blocked) != null);
    try testing.expect(std.mem.find(u8, log_bytes, "err=NotDir") != null);
}
