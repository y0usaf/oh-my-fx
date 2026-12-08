const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const collections = @import("../shared/collections.zig");
const text_utils = @import("../shared/text_utils.zig");
const builtin = @import("builtin");
const io_mod = @import("../shared/io.zig");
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

const CaptureJob = struct {
    arena_state: std.heap.ArenaAllocator,
    request: Request,
    outcome: ?Outcome = null,

    fn run(job: *CaptureJob) void {
        job.outcome = capture(job.arena_state.allocator(), job.request) catch null;
    }
};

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
