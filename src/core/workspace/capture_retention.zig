const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const collections = @import("../shared/collections.zig");
const io_mod = @import("../shared/io.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const safe_git = @import("../shell_command/safe_git.zig");
const sort_utils = @import("../shared/sort_utils.zig");
const capture_store = @import("capture_store.zig");

const Allocator = std.mem.Allocator;

pub const budget_bytes: u64 = 5 << 30;
pub const target_bytes: u64 = 4 << 30;
pub const measure_interval_ms: i64 = 10 * std.time.ms_per_min;
const racy_ms: i64 = 2 * std.time.ms_per_s;
const future_ms: i64 = std.time.ms_per_day;
const max_usage_bytes = 1 << 20;
const max_journal_bytes: u64 = 1 << 20;
const block_bytes: u64 = 4096;
const key_len = 32;
pub const prune_marker = "prune.pending";
const repack_loose_objects: usize = 1024;
const prune_share_percent = 50;
const repack_share_percent = 50;

pub const Sessions = struct {
    ctx: *anyopaque,
    exists: *const fn (ctx: *anyopaque, key: []const u8) bool,
    busy: *const fn (ctx: *anyopaque, key: []const u8) bool,

    pub const unknown: Sessions = .{ .ctx = undefined, .exists = always, .busy = always };

    fn always(_: *anyopaque, _: []const u8) bool {
        return true;
    }
};

pub const Config = struct {
    profile_root: []const u8,
    current_key: []const u8,
    sessions: Sessions,
    now_ms: i64,
    deadline: std.Io.Clock.Timestamp,
    budget: u64 = budget_bytes,
    target: u64 = target_bytes,
    repack_loose: usize = repack_loose_objects,
    cancel: ?*const std.atomic.Value(bool) = null,
};

pub const EvictionReason = enum { orphan, budget };

pub const Eviction = struct {
    key: []const u8,
    reason: EvictionReason,
    refs: usize,
};

pub const Refusal = enum {
    over_budget,
    measure_failed,
    busy,
    git_refused,
    maintenance_failed,
};

pub const Admission = struct {
    admit: bool,
    refusal: ?Refusal = null,
    used: ?u64 = null,
    maintained: bool = false,
    evicted: []const Eviction = &.{},
    due: bool = false,
};

pub fn check(arena: Allocator, config: Config) Allocator.Error!Admission {
    return switch (try measureNow(arena, config)) {
        .decided => |admission| admission,
        .due => |over| .{ .admit = false, .refusal = .over_budget, .used = over.usage.total, .due = true },
    };
}

pub fn admit(arena: Allocator, config: Config) Allocator.Error!Admission {
    return switch (try measureNow(arena, config)) {
        .decided => |admission| if (admission.admit) packLooseStores(arena, io_mod.getIo(), config, admission) else admission,
        .due => |over| maintain(arena, io_mod.getIo(), config, over.captures, over.usage_path, over.usage),
    };
}

fn packLooseStores(arena: Allocator, io: std.Io, config: Config, admission: Admission) Allocator.Error!Admission {
    const captures = try std.Io.Dir.path.join(arena, &.{ config.profile_root, "captures" });
    if (!capture_store.exists(io, captures)) return admission;
    const lock_path = try std.Io.Dir.path.join(arena, &.{ captures, "maintenance.lock" });
    const lock = std.Io.Dir.createFileAbsolute(io, lock_path, .{ .truncate = false, .read = true }) catch |err| {
        capture_store.keepCancel(io, err);
        return admission;
    };
    defer lock.close(io);
    if (!(lock.tryLock(io, .exclusive) catch |err| refused: {
        capture_store.keepCancel(io, err);
        break :refused false;
    })) return admission;
    removeStaleUsageTemps(io, captures, config.now_ms);
    const ready = switch (try safe_git.prepareStore(arena, .{ .deadline = config.deadline })) {
        .ready => |value| value,
        .refused => return admission,
    };
    const pass: Pass = .{
        .arena = arena,
        .io = io,
        .ready = ready,
        .stores = try capture_store.listStoreDirs(arena, io, captures),
        .journal = try std.Io.Dir.path.join(arena, &.{ captures, "evictions.jsonl" }),
        .now_ms = config.now_ms,
        .deadline = config.deadline,
        .cancel = config.cancel,
    };
    if (!try pass.packLoose(config.deadline, config.repack_loose)) return admission;
    const usage_path = try std.Io.Dir.path.join(arena, &.{ captures, "usage" });
    const cached = try readUsage(arena, io, usage_path, config.now_ms);
    const fresh = try refresh(arena, io, captures, cached, config.now_ms, config.deadline) orelse return admission;
    var usage = fresh.usage;
    usage.maintained_ms = if (cached) |value| value.maintained_ms else 0;
    writeUsage(arena, io, usage_path, usage, config.now_ms);
    var measured = admission;
    measured.used = usage.total;
    measured.due = false;
    return measured;
}

const Measured = union(enum) {
    decided: Admission,
    due: struct { captures: []const u8, usage_path: []const u8, usage: Usage },
};

fn measureNow(arena: Allocator, config: Config) Allocator.Error!Measured {
    const io = io_mod.getIo();
    const captures = try std.Io.Dir.path.join(arena, &.{ config.profile_root, "captures" });
    if (!capture_store.exists(io, captures)) return .{ .decided = .{ .admit = true, .used = 0 } };
    const usage_path = try std.Io.Dir.path.join(arena, &.{ captures, "usage" });
    const cached = try readUsage(arena, io, usage_path, config.now_ms);
    const fresh = try refresh(arena, io, captures, cached, config.now_ms, config.deadline) orelse {
        const late = capture_store.pastDeadline(io, config.deadline);
        debug_trace.logf("workspace", "event=workspace_capture_measure_failed captures={s} deadline={}", .{ captures, late });
        return .{ .decided = .{ .admit = false, .refusal = .measure_failed, .due = late } };
    };
    var usage = fresh.usage;
    usage.maintained_ms = if (cached) |value| value.maintained_ms else 0;
    if (fresh.changed) writeUsage(arena, io, usage_path, usage, config.now_ms);
    var pack_due = false;
    for (fresh.walked) |store| {
        if (try countLoose(arena, io, store, config.repack_loose) >= config.repack_loose) pack_due = true;
    }
    if (usage.total <= config.budget) return .{ .decided = .{ .admit = true, .used = usage.total, .due = pack_due } };
    if (maintainedWithin(config.now_ms, usage.maintained_ms)) return .{ .decided = .{ .admit = false, .refusal = .over_budget, .used = usage.total } };
    return .{ .due = .{ .captures = captures, .usage_path = usage_path, .usage = usage } };
}

fn maintainedWithin(now_ms: i64, maintained_ms: i64) bool {
    const since = now_ms -| maintained_ms;
    return since >= 0 and since < measure_interval_ms;
}

const Stop = enum { deadline, cancelled, mark_failed, journal_failed, prune_failed, measure_failed };

fn halted(io: std.Io, config: Config) ?Stop {
    if (config.cancel) |flag| if (flag.load(.acquire)) return .cancelled;
    if (capture_store.pastDeadline(io, config.deadline)) return .deadline;
    return null;
}

fn maintain(arena: Allocator, io: std.Io, config: Config, captures: []const u8, usage_path: []const u8, measured: Usage) Allocator.Error!Admission {
    const lock_path = try std.Io.Dir.path.join(arena, &.{ captures, "maintenance.lock" });
    const lock = std.Io.Dir.createFileAbsolute(io, lock_path, .{ .truncate = false, .read = true }) catch |err| {
        capture_store.keepCancel(io, err);
        debug_trace.logf("workspace", "event=workspace_capture_maintenance_failed reason=lock_unavailable", .{});
        return .{ .admit = false, .refusal = .maintenance_failed, .used = measured.total };
    };
    defer lock.close(io);
    if (!(lock.tryLock(io, .exclusive) catch |err| refused: {
        capture_store.keepCancel(io, err);
        break :refused false;
    })) return .{ .admit = false, .refusal = .busy, .used = measured.total };
    removeStaleUsageTemps(io, captures, config.now_ms);
    if (try readUsage(arena, io, usage_path, config.now_ms)) |latest| {
        if (maintainedWithin(config.now_ms, latest.maintained_ms)) {
            const fits = latest.total <= config.budget;
            return .{ .admit = fits, .refusal = if (fits) null else .over_budget, .used = latest.total };
        }
    }

    const ready = switch (try safe_git.prepareStore(arena, .{ .deadline = config.deadline })) {
        .ready => |value| value,
        .refused => {
            debug_trace.logf("workspace", "event=workspace_capture_maintenance_failed reason=git_refused", .{});
            return .{ .admit = false, .refusal = .git_refused, .used = measured.total };
        },
    };
    const pass: Pass = .{
        .arena = arena,
        .io = io,
        .ready = ready,
        .stores = try capture_store.listStoreDirs(arena, io, captures),
        .journal = try std.Io.Dir.path.join(arena, &.{ captures, "evictions.jsonl" }),
        .now_ms = config.now_ms,
        .deadline = config.deadline,
        .cancel = config.cancel,
    };
    var usage = measured;
    var stopped: ?Stop = null;
    if (try pass.finishPrunes(partway(io, config.deadline, prune_share_percent))) {
        if (try refresh(arena, io, captures, usage, config.now_ms, config.deadline)) |fresh| usage = fresh.usage else stopped = .measure_failed;
    }
    var prune_pending: std.ArrayList(usize) = .empty;
    for (pass.stores, 0..) |store, index| {
        if (capture_store.exists(io, try markerPath(arena, store))) try prune_pending.append(arena, index);
    }
    if (stopped == null) stopped = halted(io, config);
    if (stopped == null and usage.total > config.target) {
        if (try pass.packLoose(partway(io, config.deadline, repack_share_percent), config.repack_loose)) {
            if (try refresh(arena, io, captures, usage, config.now_ms, config.deadline)) |fresh| usage = fresh.usage else stopped = .measure_failed;
        }
    }

    var evicted: collections.List(Eviction) = .empty;
    if (stopped == null) stopped = halted(io, config);
    if (stopped == null and usage.total > config.target) {
        const candidates = try inventory(arena, ready, pass.stores, config.current_key, .{ .deadline = config.deadline });
        for (candidates) |*candidate| candidate.orphan = !config.sessions.exists(config.sessions.ctx, candidate.key);
        sort_utils.sort(Candidate, candidates, {}, Candidate.before);
        for (candidates) |candidate| {
            if (usage.total <= config.target) break;
            if (halted(io, config)) |why| {
                stopped = why;
                break;
            }
            var pending = false;
            for (candidate.refs.items) |ref| {
                if (std.mem.findScalar(usize, prune_pending.items, ref.store) != null) pending = true;
            }
            if (pending) {
                debug_trace.logf("workspace", "event=workspace_capture_eviction_skipped session_key={s} reason=prune_pending", .{candidate.key});
                continue;
            }
            if (config.sessions.busy(config.sessions.ctx, candidate.key)) continue;
            const result = try pass.evict(candidate);
            if (result.eviction) |eviction| try evicted.append(arena, eviction);
            stopped = result.stopped;
            if (stopped != null) break;
            usage = (try refresh(arena, io, captures, usage, config.now_ms, config.deadline) orelse {
                stopped = .measure_failed;
                break;
            }).usage;
        }
    }
    if (stopped != null) if (config.cancel) |flag| if (flag.load(.acquire)) {
        stopped = .cancelled;
    };
    if (stopped) |why| debug_trace.logf("workspace", "event=workspace_capture_maintenance_stopped reason={s} used={d}", .{ @tagName(why), usage.total });
    usage.maintained_ms = if (stopped == .cancelled) measured.maintained_ms else config.now_ms;
    writeUsage(arena, io, usage_path, usage, config.now_ms);
    const fits = usage.total <= config.budget;
    const refusal: ?Refusal = if (fits) null else if (stopped) |why| switch (why) {
        .deadline, .cancelled => .over_budget,
        .measure_failed => .measure_failed,
        .mark_failed, .journal_failed, .prune_failed => .maintenance_failed,
    } else .over_budget;
    return .{ .admit = fits, .refusal = refusal, .used = usage.total, .maintained = true, .evicted = evicted.items };
}

fn partway(io: std.Io, deadline: std.Io.Clock.Timestamp, comptime percent: comptime_int) std.Io.Clock.Timestamp {
    comptime std.debug.assert(percent > 0 and percent <= 100);
    const now: std.Io.Clock.Timestamp = .now(io, deadline.clock);
    const left = now.durationTo(deadline);
    return now.addDuration(.{ .raw = .fromNanoseconds(@divTrunc(@max(left.raw.nanoseconds, 0) * percent, 100)), .clock = deadline.clock });
}

const Pass = struct {
    arena: Allocator,
    io: std.Io,
    ready: safe_git.StoreReady,
    stores: []const []const u8,
    journal: []const u8,
    now_ms: i64,
    deadline: std.Io.Clock.Timestamp,
    cancel: ?*const std.atomic.Value(bool) = null,

    fn cancelled(pass: Pass) bool {
        const flag = pass.cancel orelse return false;
        return flag.load(.acquire);
    }

    fn finishPrunes(pass: Pass, deadline: std.Io.Clock.Timestamp) Allocator.Error!bool {
        var pruned = false;
        for (pass.stores) |store| {
            if (pass.cancelled()) break;
            if (!capture_store.exists(pass.io, try markerPath(pass.arena, store))) continue;
            if (try collect(pass.arena, pass.io, pass.ready, store, deadline, pass.cancel)) pruned = true;
        }
        return pruned;
    }

    fn packLoose(pass: Pass, deadline: std.Io.Clock.Timestamp, threshold: usize) Allocator.Error!bool {
        var ran = false;
        for (pass.stores) |store| {
            if (pass.cancelled() or capture_store.pastDeadline(pass.io, deadline)) break;
            if (try countLoose(pass.arena, pass.io, store, threshold) < threshold) continue;
            ran = true;
            _ = try pack(pass.arena, pass.io, pass.ready, store, deadline, pass.cancel);
        }
        return ran;
    }

    const Evicted = struct {
        eviction: ?Eviction = null,
        stopped: ?Stop = null,
    };

    fn evict(pass: Pass, candidate: Candidate) Allocator.Error!Evicted {
        const arena = pass.arena;
        const limits: safe_git.Limits = .{ .deadline = pass.deadline };
        var marked: std.ArrayList(usize) = .empty;
        for (candidate.refs.items) |ref| {
            if (std.mem.findScalar(usize, marked.items, ref.store) == null) try marked.append(arena, ref.store);
        }
        var created: std.ArrayList(usize) = .empty;
        for (marked.items) |index| {
            switch (try mark(arena, pass.io, pass.stores[index])) {
                .created => try created.append(arena, index),
                .existed => {},
                .failed => return .{ .stopped = .mark_failed },
            }
        }
        const reason: EvictionReason = if (candidate.orphan) .orphan else .budget;
        const line: JournalLine = .{ .phase = .intent, .at_ms = pass.now_ms, .key = candidate.key, .reason = reason, .refs = candidate.refs.items.len };
        appendJournal(arena, pass.io, pass.journal, line) catch |err| {
            capture_store.keepCancel(pass.io, err);
            return .{ .stopped = .journal_failed };
        };
        var deleted: usize = 0;
        var kept: usize = 0;
        var left: std.ArrayList(usize) = .empty;
        for (candidate.refs.items) |ref| {
            switch (try capture_store.storeOutput(arena, pass.ready, try capture_store.refStore(arena, pass.stores[ref.store]), .{ .delete_ref = .{ .ref = ref.name, .old = ref.oid } }, limits)) {
                .ok => {
                    deleted += 1;
                    if (std.mem.findScalar(usize, left.items, ref.store) == null) try left.append(arena, ref.store);
                },
                .failed => |failure| {
                    if (failure == .exited_nonzero) kept += 1;
                    debug_trace.logf("workspace", "event=workspace_capture_ref_kept ref={s} failure={s}", .{ ref.name, @tagName(failure) });
                },
            }
        }
        var done = line;
        done.phase = .done;
        done.refs = deleted;
        done.kept = kept;
        done.failed = candidate.refs.items.len - deleted - kept;
        const recorded = if (appendJournal(arena, pass.io, pass.journal, done)) true else |err| unrecorded: {
            capture_store.keepCancel(pass.io, err);
            break :unrecorded false;
        };
        var result: Evicted = .{};
        if (deleted > 0) {
            debug_trace.logf("workspace", "event=workspace_capture_evicted session_key={s} reason={s} refs={d}", .{ candidate.key, @tagName(reason), deleted });
            result.eviction = .{ .key = candidate.key, .reason = reason, .refs = deleted };
        }
        if (!recorded) {
            result.stopped = .journal_failed;
            return result;
        }
        for (marked.items) |index| {
            const store = pass.stores[index];
            if (std.mem.findScalar(usize, left.items, index) == null) {
                if (std.mem.findScalar(usize, created.items, index) != null) {
                    std.Io.Dir.deleteFileAbsolute(pass.io, try markerPath(arena, store)) catch |err| capture_store.keepCancel(pass.io, err);
                }
            } else if (!try collect(arena, pass.io, pass.ready, store, pass.deadline, pass.cancel)) {
                result.stopped = .prune_failed;
                return result;
            }
        }
        return result;
    }
};

fn markerPath(arena: Allocator, store_dir: []const u8) Allocator.Error![]const u8 {
    return std.Io.Dir.path.join(arena, &.{ store_dir, prune_marker });
}

const Marked = enum { created, existed, failed };

fn mark(arena: Allocator, io: std.Io, store_dir: []const u8) Allocator.Error!Marked {
    const path = try markerPath(arena, store_dir);
    var result: Marked = .created;
    const file = std.Io.Dir.createFileAbsolute(io, path, .{ .exclusive = true, .permissions = .fromMode(0o600) }) catch |err| switch (err) {
        error.PathAlreadyExists => existing: {
            result = .existed;
            break :existing io_mod.openExistingRegularFile(std.Io.Dir.cwd(), path, .read_only) catch |existing_err| {
                capture_store.keepCancel(io, existing_err);
                return .failed;
            };
        },
        else => {
            capture_store.keepCancel(io, err);
            return .failed;
        },
    };
    defer file.close(io);
    file.sync(io) catch |err| {
        capture_store.keepCancel(io, err);
        return .failed;
    };
    return result;
}

const Ref = struct { store: usize, name: []const u8, oid: []const u8 };

const Candidate = struct {
    key: []const u8,
    last: i64,
    orphan: bool = false,
    refs: collections.List(Ref) = .empty,

    fn before(_: void, a: Candidate, b: Candidate) bool {
        if (a.orphan != b.orphan) return a.orphan;
        if (a.last != b.last) return a.last < b.last;
        return std.mem.order(u8, a.key, b.key) == .lt;
    }
};

fn inventory(arena: Allocator, ready: safe_git.StoreReady, stores: []const []const u8, current_key: []const u8, limits: safe_git.Limits) Allocator.Error![]Candidate {
    var by_key: collections.StringArrayMap(Candidate) = .empty;
    for (stores, 0..) |store, index| {
        const listing = switch (try capture_store.storeOutput(arena, ready, try capture_store.refStore(arena, store), .list_refs, limits)) {
            .ok => |stdout| stdout,
            .failed => |failure| {
                debug_trace.logf("workspace", "event=workspace_capture_inventory_skipped store={s} failure={s}", .{ store, @tagName(failure) });
                continue;
            },
        };
        var lines = std.mem.splitScalar(u8, listing, '\n');
        while (lines.next()) |line| {
            const parsed = capture_store.parseRefLine(line) orelse continue;
            if (std.mem.eql(u8, parsed.key, current_key)) continue;
            const entry = try by_key.getOrPut(arena, parsed.key);
            if (!entry.found_existing) entry.value_ptr.* = .{ .key = parsed.key, .last = parsed.seconds };
            entry.value_ptr.last = @max(entry.value_ptr.last, parsed.seconds);
            try entry.value_ptr.refs.append(arena, .{ .store = index, .name = parsed.name, .oid = parsed.oid });
        }
    }
    return by_key.values();
}

fn isKey(text: []const u8) bool {
    return isLowerHex(text, key_len);
}

fn isLowerHex(text: []const u8, len: usize) bool {
    if (text.len != len) return false;
    for (text) |c| switch (c) {
        '0'...'9', 'a'...'f' => {},
        else => return false,
    };
    return true;
}

fn collect(arena: Allocator, io: std.Io, ready: safe_git.StoreReady, store_dir: []const u8, deadline: std.Io.Clock.Timestamp, cancel: ?*const std.atomic.Value(bool)) Allocator.Error!bool {
    var locks: collections.List(std.Io.File) = .empty;
    defer for (locks.items) |file| file.close(io);
    const names = try lockStore(arena, io, &locks, store_dir, deadline, cancel) orelse return false;
    const locked_unix_seconds = @divFloor(io_mod.milliTimestamp(), std.time.ms_per_s);
    const worktrees = try capture_store.worktreesDir(arena, store_dir);
    for (names) |name| {
        const index = try std.Io.Dir.path.join(arena, &.{ worktrees, name, capture_store.worktree_index_name });
        std.Io.Dir.deleteFileAbsolute(io, index) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => {
                capture_store.keepCancel(io, err);
                return false;
            },
        };
        debug_trace.logf("workspace", "event=workspace_capture_index_dropped store={s} worktree={s} reason=prune", .{ store_dir, name });
    }
    switch (try capture_store.storeOutput(arena, ready, try capture_store.refStore(arena, store_dir), gcCommand(locked_unix_seconds), .{ .deadline = deadline, .cancel = cancel })) {
        .ok => {
            std.Io.Dir.deleteFileAbsolute(io, try markerPath(arena, store_dir)) catch |err| capture_store.keepCancel(io, err);
            return true;
        },
        .failed => |failure| {
            debug_trace.logf("workspace", "event=workspace_capture_gc_failed store={s} failure={s}", .{ store_dir, @tagName(failure) });
            return false;
        },
    }
}

fn gcCommand(locked_unix_seconds: i64) safe_git.StoreCommand {
    return .{ .gc_locked = .{ .locked_unix = locked_unix_seconds } };
}

fn pack(arena: Allocator, io: std.Io, ready: safe_git.StoreReady, store_dir: []const u8, deadline: std.Io.Clock.Timestamp, cancel: ?*const std.atomic.Value(bool)) Allocator.Error!bool {
    var locks: collections.List(std.Io.File) = .empty;
    defer for (locks.items) |file| file.close(io);
    _ = try lockStore(arena, io, &locks, store_dir, deadline, cancel) orelse return false;
    switch (try capture_store.storeOutput(arena, ready, try capture_store.refStore(arena, store_dir), .repack, .{ .deadline = deadline, .cancel = cancel })) {
        .ok => return true,
        .failed => |failure| {
            debug_trace.logf("workspace", "event=workspace_capture_repack_failed store={s} failure={s}", .{ store_dir, @tagName(failure) });
            return false;
        },
    }
}

fn lockStore(arena: Allocator, io: std.Io, locks: *collections.List(std.Io.File), store_dir: []const u8, deadline: std.Io.Clock.Timestamp, cancel: ?*const std.atomic.Value(bool)) Allocator.Error!?[]const []const u8 {
    if (!try lockFile(arena, io, locks, try capture_store.initLockPath(arena, store_dir), store_dir, deadline, cancel)) return null;
    const worktrees = try capture_store.worktreesDir(arena, store_dir);
    var names: std.ArrayList([]const u8) = .empty;
    if (std.Io.Dir.openDirAbsolute(io, worktrees, .{ .iterate = true })) |dir_value| {
        var dir = dir_value;
        defer dir.close(io);
        var entries = dir.iterate();
        while (entries.next(io) catch |err| {
            capture_store.keepCancel(io, err);
            debug_trace.logf("workspace", "event=workspace_capture_worktrees_unlisted store={s} err={s}", .{ store_dir, @errorName(err) });
            return null;
        }) |entry| {
            if (entry.kind == .directory) try names.append(arena, try arena.dupe(u8, entry.name));
        }
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => {
            capture_store.keepCancel(io, err);
            debug_trace.logf("workspace", "event=workspace_capture_worktrees_unlisted store={s} err={s}", .{ store_dir, @errorName(err) });
            return null;
        },
    }
    sort_utils.sort([]const u8, names.items, {}, lessThan);
    for (names.items) |name| {
        if (!try lockFile(arena, io, locks, try std.Io.Dir.path.join(arena, &.{ worktrees, name, capture_store.worktree_lock_name }), store_dir, deadline, cancel)) return null;
    }
    return names.items;
}

fn countLoose(arena: Allocator, io: std.Io, store_dir: []const u8, limit: usize) Allocator.Error!usize {
    const objects = try std.Io.Dir.path.join(arena, &.{ try capture_store.storeGitDir(arena, store_dir), "objects" });
    var dir = std.Io.Dir.openDirAbsolute(io, objects, .{ .iterate = true }) catch |err| {
        capture_store.keepCancel(io, err);
        return 0;
    };
    defer dir.close(io);
    var count: usize = 0;
    var entries = dir.iterate();
    while (entries.next(io) catch |err| {
        capture_store.keepCancel(io, err);
        return count;
    }) |entry| {
        if (entry.kind != .directory or !isLowerHex(entry.name, 2)) continue;
        var fan_out = dir.openDir(io, entry.name, .{ .iterate = true }) catch |err| {
            capture_store.keepCancel(io, err);
            continue;
        };
        defer fan_out.close(io);
        var files = fan_out.iterate();
        while (files.next(io) catch |err| listed: {
            capture_store.keepCancel(io, err);
            break :listed null;
        }) |file| {
            if (file.kind != .file) continue;
            count += 1;
            if (count >= limit) return count;
        }
    }
    return count;
}

fn lockFile(arena: Allocator, io: std.Io, locks: *collections.List(std.Io.File), path: []const u8, store_dir: []const u8, deadline: std.Io.Clock.Timestamp, cancel: ?*const std.atomic.Value(bool)) Allocator.Error!bool {
    const lock = capture_store.acquireLock(io, path, deadline, cancel) catch |err| {
        capture_store.keepCancel(io, err);
        if (err == error.Busy) debug_trace.logf("workspace", "event=workspace_capture_store_busy store={s}", .{store_dir});
        return false;
    };
    locks.append(arena, lock.file) catch |err| {
        lock.file.close(io);
        return err;
    };
    return true;
}

fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

const StoreUsage = struct {
    name: []const u8,
    bytes: u64,
    at_ms: i64,
    fingerprint: u64,

    fn before(_: void, a: StoreUsage, b: StoreUsage) bool {
        return std.mem.order(u8, a.name, b.name) == .lt;
    }
};

const Usage = struct {
    total: u64,
    maintained_ms: i64 = 0,
    stores: []const StoreUsage,
};

const Refreshed = struct {
    usage: Usage,
    changed: bool,
    walked: []const []const u8,
};

fn refresh(arena: Allocator, io: std.Io, captures: []const u8, cached: ?Usage, now_ms: i64, deadline: std.Io.Clock.Timestamp) Allocator.Error!?Refreshed {
    var dir = std.Io.Dir.openDirAbsolute(io, captures, .{ .iterate = true }) catch |err| {
        capture_store.keepCancel(io, err);
        return null;
    };
    defer dir.close(io);
    var stores: collections.List(StoreUsage) = .empty;
    var beside: u64 = 0;
    var walked = false;
    var walked_paths: std.ArrayList([]const u8) = .empty;
    var entries = dir.iterate();
    while (entries.next(io) catch |err| {
        capture_store.keepCancel(io, err);
        return null;
    }) |entry| {
        switch (entry.kind) {
            .file => {
                const stat = dir.statFile(io, entry.name, .{ .follow_symlinks = false }) catch |err| {
                    capture_store.keepCancel(io, err);
                    continue;
                };
                beside +|= std.mem.alignForward(u64, stat.size, block_bytes);
                continue;
            },
            .directory => {},
            else => continue,
        }
        const path = try std.Io.Dir.path.join(arena, &.{ captures, entry.name });
        if (!isKey(entry.name)) {
            beside +|= measure(arena, io, path, deadline) orelse return null;
            continue;
        }
        const fingerprint = try fingerprintStore(arena, io, path);
        if (reusable(cached, entry.name, fingerprint, now_ms)) |kept| {
            try stores.append(arena, kept);
            continue;
        }
        walked = true;
        try walked_paths.append(arena, path);
        try stores.append(arena, .{
            .name = try arena.dupe(u8, entry.name),
            .bytes = measure(arena, io, path, deadline) orelse return null,
            .at_ms = now_ms,
            .fingerprint = fingerprint,
        });
    }
    sort_utils.sort(StoreUsage, stores.items, {}, StoreUsage.before);
    var total = beside;
    for (stores.items) |store| total +|= store.bytes;
    const changed = if (cached) |value| walked or value.stores.len != stores.items.len or value.total != total else true;
    return .{ .usage = .{ .total = total, .stores = stores.items }, .changed = changed, .walked = walked_paths.items };
}

fn reusable(cached: ?Usage, name: []const u8, fingerprint: u64, now_ms: i64) ?StoreUsage {
    if (fingerprint == 0) return null;
    const usage = cached orelse return null;
    for (usage.stores) |store| {
        if (!std.mem.eql(u8, store.name, name)) continue;
        const age = now_ms -| store.at_ms;
        if (store.fingerprint != fingerprint or age < 0 or age >= measure_interval_ms) return null;
        return store;
    }
    return null;
}

fn fingerprintStore(arena: Allocator, io: std.Io, store_dir: []const u8) Allocator.Error!u64 {
    const objects = try std.Io.Dir.path.join(arena, &.{ try capture_store.storeGitDir(arena, store_dir), "objects" });
    const now_ns = io_mod.nanoTimestamp();
    var dir = std.Io.Dir.openDirAbsolute(io, objects, .{ .iterate = true }) catch |err| {
        capture_store.keepCancel(io, err);
        return 0;
    };
    defer dir.close(io);
    var newest: i128 = (dir.stat(io) catch |err| {
        capture_store.keepCancel(io, err);
        return 0;
    }).mtime.nanoseconds;
    var sum = folderHash("", newest);
    var entries = dir.iterate();
    while (entries.next(io) catch |err| {
        capture_store.keepCancel(io, err);
        return 0;
    }) |entry| {
        if (entry.kind != .directory) continue;
        const mtime: i128 = (dir.statFile(io, entry.name, .{}) catch |err| {
            capture_store.keepCancel(io, err);
            return 0;
        }).mtime.nanoseconds;
        sum +%= folderHash(entry.name, mtime);
        newest = @max(newest, mtime);
    }
    if (newest >= now_ns - racy_ms * std.time.ns_per_ms) return 0;
    return @max(sum, 1);
}

fn folderHash(name: []const u8, mtime: i128) u64 {
    var hasher = std.hash.Wyhash.init(0);
    hasher.update(name);
    hasher.update(std.mem.asBytes(&mtime));
    return hasher.final();
}

fn measure(arena: Allocator, io: std.Io, root: []const u8, deadline: std.Io.Clock.Timestamp) ?u64 {
    var dir = std.Io.Dir.openDirAbsolute(io, root, .{ .iterate = true }) catch |err| {
        capture_store.keepCancel(io, err);
        return null;
    };
    defer dir.close(io);
    var walker = dir.walk(arena) catch return null;
    defer walker.deinit();
    var total: u64 = 0;
    var seen: usize = 0;
    while (walker.next(io) catch |err| {
        capture_store.keepCancel(io, err);
        return null;
    }) |entry| {
        seen += 1;
        if (seen % 1024 == 0 and capture_store.pastDeadline(io, deadline)) return null;
        if (entry.kind != .file) continue;
        const stat = entry.dir.statFile(io, entry.basename, .{ .follow_symlinks = false }) catch |err| {
            capture_store.keepCancel(io, err);
            continue;
        };
        total +|= std.mem.alignForward(u64, stat.size, block_bytes);
    }
    return total;
}

fn readUsage(arena: Allocator, io: std.Io, path: []const u8, now_ms: i64) Allocator.Error!?Usage {
    var file = io_mod.openExistingReadOnlyRegularFile(std.Io.Dir.cwd(), path, .no_follow) catch |err| {
        capture_store.keepCancel(io, err);
        return null;
    };
    defer file.close(io);
    const text = io_mod.readFileToEnd(arena, &file, max_usage_bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            capture_store.keepCancel(io, err);
            return null;
        },
    };
    return parseUsage(arena, text, now_ms);
}

fn parseUsage(arena: Allocator, text: []const u8, now_ms: i64) Allocator.Error!?Usage {
    if (text.len == 0 or text[text.len - 1] != '\n') return null;
    const latest = now_ms +| future_ms;
    var lines = std.mem.splitScalar(u8, text[0 .. text.len - 1], '\n');
    var header = std.mem.splitScalar(u8, lines.first(), ' ');
    if (!std.mem.eql(u8, header.first(), "v2")) return null;
    const total = std.fmt.parseInt(u64, header.next() orelse return null, 10) catch return null;
    const maintained_ms = parseTime(header.next() orelse return null, latest) orelse return null;
    if (header.next() != null) return null;
    var stores: collections.List(StoreUsage) = .empty;
    var sum: u64 = 0;
    while (lines.next()) |line| {
        var fields = std.mem.splitScalar(u8, line, ' ');
        const name = fields.first();
        if (!isKey(name)) return null;
        if (stores.items.len > 0 and std.mem.order(u8, stores.items[stores.items.len - 1].name, name) != .lt) return null;
        const bytes = std.fmt.parseInt(u64, fields.next() orelse return null, 10) catch return null;
        const at_ms = parseTime(fields.next() orelse return null, latest) orelse return null;
        const fingerprint_text = fields.next() orelse return null;
        if (!isLowerHex(fingerprint_text, 16)) return null;
        const fingerprint = std.fmt.parseInt(u64, fingerprint_text, 16) catch return null;
        if (fields.next() != null) return null;
        sum = std.math.add(u64, sum, bytes) catch return null;
        try stores.append(arena, .{ .name = name, .bytes = bytes, .at_ms = at_ms, .fingerprint = fingerprint });
    }
    if (sum > total) return null;
    return .{ .total = total, .maintained_ms = maintained_ms, .stores = stores.items };
}

fn parseTime(text: []const u8, latest: i64) ?i64 {
    const value = std.fmt.parseInt(i64, text, 10) catch return null;
    if (value < 0 or value > latest) return null;
    return value;
}

fn formatUsage(arena: Allocator, usage: Usage) Allocator.Error![]u8 {
    var text: std.ArrayList(u8) = .empty;
    try text.print(arena, "v2 {d} {d}\n", .{ usage.total, usage.maintained_ms });
    for (usage.stores) |store| try text.print(arena, "{s} {d} {d} {x:0>16}\n", .{ store.name, store.bytes, store.at_ms, store.fingerprint });
    return text.items;
}

fn writeUsage(arena: Allocator, io: std.Io, path: []const u8, usage: Usage, now_ms: i64) void {
    var latest = usage;
    if (readUsage(arena, io, path, now_ms) catch null) |disk| latest.maintained_ms = @max(latest.maintained_ms, disk.maintained_ms);
    const text = formatUsage(arena, latest) catch return;
    const temporary = arena.print("{s}.tmp-{d}", .{ path, io_mod.nanoTimestamp() }) catch return;
    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = temporary, .data = text, .flags = .{ .permissions = .fromMode(0o600) } }) catch |err| {
        capture_store.keepCancel(io, err);
        const protection = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(protection);
        std.Io.Dir.deleteFileAbsolute(io, temporary) catch {};
        return;
    };
    std.Io.Dir.renameAbsolute(temporary, path, io) catch |err| {
        capture_store.keepCancel(io, err);
        const protection = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(protection);
        std.Io.Dir.deleteFileAbsolute(io, temporary) catch {};
    };
}

fn removeStaleUsageTemps(io: std.Io, captures: []const u8, now_ms: i64) void {
    var dir = std.Io.Dir.openDirAbsolute(io, captures, .{ .iterate = true }) catch |err| {
        capture_store.keepCancel(io, err);
        return;
    };
    defer dir.close(io);
    var entries = dir.iterate();
    while (entries.next(io) catch |err| {
        capture_store.keepCancel(io, err);
        return;
    }) |entry| {
        if (entry.kind != .file or !std.mem.startsWith(u8, entry.name, "usage.tmp-")) continue;
        const stat = dir.statFile(io, entry.name, .{ .follow_symlinks = false }) catch |err| {
            capture_store.keepCancel(io, err);
            continue;
        };
        if (stat.mtime.toMilliseconds() > now_ms - std.time.ms_per_min) continue;
        dir.deleteFile(io, entry.name) catch |err| {
            capture_store.keepCancel(io, err);
            continue;
        };
        debug_trace.logf("workspace", "event=workspace_capture_usage_temp_removed name={s}", .{entry.name});
    }
}

const JournalLine = struct {
    phase: enum { intent, done },
    at_ms: i64,
    key: []const u8,
    reason: EvictionReason,
    refs: usize,
    kept: usize = 0,
    failed: usize = 0,
};

fn appendJournal(arena: Allocator, io: std.Io, path: []const u8, entry: JournalLine) !void {
    const head = try fmt_rt.allocPrint(arena, "{{\"v\":1,\"phase\":\"{s}\",\"at_ms\":{d},\"session_key\":\"{s}\",\"reason\":\"{s}\",\"refs\":{d}", .{ @tagName(entry.phase), entry.at_ms, entry.key, @tagName(entry.reason), entry.refs });
    const line = switch (entry.phase) {
        .intent => try fmt_rt.allocPrint(arena, "{s}}}\n", .{head}),
        .done => try fmt_rt.allocPrint(arena, "{s},\"kept\":{d},\"failed\":{d}}}\n", .{ head, entry.kept, entry.failed }),
    };
    var file = std.Io.Dir.createFileAbsolute(io, path, .{ .exclusive = true, .read = true, .permissions = .fromMode(0o600) }) catch |err| switch (err) {
        error.PathAlreadyExists => try io_mod.openExistingRegularFile(std.Io.Dir.cwd(), path, .read_write),
        else => |other| return other,
    };
    defer file.close(io);
    var end = (try file.stat(io)).size;
    if (end > max_journal_bytes) {
        const rotated = try fmt_rt.allocPrint(arena, "{s}.1", .{path});
        const renamed: bool = blk: {
            std.Io.Dir.renameAbsolute(path, rotated, io) catch |err| {
                capture_store.keepCancel(io, err);
                break :blk false;
            };
            break :blk true;
        };
        if (renamed) {
            debug_trace.logf("workspace", "event=workspace_capture_journal_rotated bytes={d}", .{end});
            const next = std.Io.Dir.createFileAbsolute(io, path, .{ .exclusive = true, .read = true, .permissions = .fromMode(0o600) }) catch |err| switch (err) {
                error.PathAlreadyExists => try io_mod.openExistingRegularFile(std.Io.Dir.cwd(), path, .read_write),
                else => |other| return other,
            };
            file.close(io);
            file = next;
            end = (try file.stat(io)).size;
        }
    }
    try file.writePositionalAll(io, line, end);
    try file.sync(io);
}

test "capture retention evicts orphans first, then the longest unused, ties by key" {
    var items = [_]Candidate{
        .{ .key = "b", .last = 10 },
        .{ .key = "a", .last = 10 },
        .{ .key = "c", .last = 5 },
        .{ .key = "d", .last = 99, .orphan = true },
    };
    sort_utils.sort(Candidate, &items, {}, Candidate.before);
    const expected = [_][]const u8{ "d", "c", "a", "b" };
    for (expected, items) |key, item| try std.testing.expectEqualStrings(key, item.key);
}

test "capture retention takes no negative or far future time from usage" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const now: i64 = 1_800_000_000_000;
    const store = "00112233445566778899aabbccddeeff";
    for ([_][]const u8{
        "v2 9999999999 -9223372036854775808\n",
        "v2 9999999999 -1\n",
        "v2 9999999999 9223372036854775807\n",
        "v2 1 0\n" ++ store ++ " 1 -9223372036854775808 0123456789abcdef\n",
        "v2 1 0\n" ++ store ++ " 1 -1 0123456789abcdef\n",
        "v2 1 0\n" ++ store ++ " 1 9223372036854775807 0123456789abcdef\n",
    }) |text| try std.testing.expect((try parseUsage(arena, text, now)) == null);
    const ahead = try arena.print("v2 1 {d}\n{s} 1 {d} 0123456789abcdef\n", .{ now + future_ms, store, now + future_ms });
    const usage = (try parseUsage(arena, ahead, now)).?;
    try std.testing.expectEqual(now + future_ms, usage.maintained_ms);
    try std.testing.expect((try parseUsage(arena, "v2 1 1\n", std.math.maxInt(i64))) != null);
    try std.testing.expect(!maintainedWithin(std.math.maxInt(i64), std.math.minInt(i64)));
    try std.testing.expect(!maintainedWithin(std.math.minInt(i64), std.math.maxInt(i64)));
    const stores = [_]StoreUsage{.{ .name = store, .bytes = 1, .at_ms = std.math.minInt(i64), .fingerprint = 1 }};
    try std.testing.expect(reusable(.{ .total = 1, .stores = &stores }, store, 1, std.math.maxInt(i64)) == null);
}

const TestProfile = struct {
    tmp: std.testing.TmpDir,
    root: []const u8,
    captures: []const u8,
    usage: []const u8,

    const filler_bytes = 8 * block_bytes;

    fn init(arena: Allocator) !TestProfile {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        try tmp.dir.createDirPath(std.testing.io, "captures");
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "captures/filler", .data = &@as([filler_bytes]u8, @splat('x')) });
        const root = try io_mod.dirRealpathAlloc(arena, tmp.dir, ".");
        const captures = try std.Io.Dir.path.join(arena, &.{ root, "captures" });
        return .{ .tmp = tmp, .root = root, .captures = captures, .usage = try std.Io.Dir.path.join(arena, &.{ captures, "usage" }) };
    }

    fn deinit(self: *TestProfile) void {
        self.tmp.cleanup();
    }

    fn config(self: TestProfile, budget: u64) Config {
        return .{
            .profile_root = self.root,
            .current_key = "00112233445566778899aabbccddeeff",
            .sessions = .{ .ctx = undefined, .exists = yes, .busy = yes },
            .now_ms = io_mod.milliTimestamp(),
            .deadline = .fromNow(std.testing.io, .{ .clock = .awake, .raw = .fromMilliseconds(10_000) }),
            .budget = budget,
            .target = budget,
        };
    }

    fn yes(_: *anyopaque, _: []const u8) bool {
        return true;
    }
};

test "capture retention: a second maintainer with a stale usage neither maintains again nor brings back the old time" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var profile = try TestProfile.init(arena);
    defer profile.deinit();
    const io = std.testing.io;

    const config = profile.config(1);
    const stale: Usage = .{ .total = TestProfile.filler_bytes, .maintained_ms = 0, .stores = &.{} };
    const first = try admit(arena, config);
    try std.testing.expect(first.maintained);
    const maintained_ms = (try readUsage(arena, io, profile.usage, config.now_ms)).?.maintained_ms;
    try std.testing.expectEqual(config.now_ms, maintained_ms);

    const second = try maintain(arena, io, config, profile.captures, profile.usage, stale);
    try std.testing.expect(!second.maintained);
    try std.testing.expectEqual(@as(?Refusal, .over_budget), second.refusal);
    writeUsage(arena, io, profile.usage, stale, config.now_ms);
    try std.testing.expectEqual(maintained_ms, (try readUsage(arena, io, profile.usage, config.now_ms)).?.maintained_ms);
    const third = try admit(arena, profile.config(1));
    try std.testing.expect(!third.maintained);
    try std.testing.expectEqual(@as(?Refusal, .over_budget), third.refusal);
}

test "capture retention: check never maintains, and a cancelled maintenance records no time" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var profile = try TestProfile.init(arena);
    defer profile.deinit();
    const io = std.testing.io;

    const checked = try check(arena, profile.config(1));
    try std.testing.expect(!checked.admit);
    try std.testing.expect(checked.due);
    try std.testing.expect(!checked.maintained);
    try std.testing.expectEqual(@as(?Refusal, .over_budget), checked.refusal);
    try std.testing.expectEqual(@as(i64, 0), (try readUsage(arena, io, profile.usage, io_mod.milliTimestamp())).?.maintained_ms);

    var cancel: std.atomic.Value(bool) = .init(true);
    var cancelled_config = profile.config(1);
    cancelled_config.cancel = &cancel;
    const cancelled = try admit(arena, cancelled_config);
    try std.testing.expect(cancelled.maintained);
    try std.testing.expect(!cancelled.admit);
    try std.testing.expectEqual(@as(i64, 0), (try readUsage(arena, io, profile.usage, io_mod.milliTimestamp())).?.maintained_ms);
    try std.testing.expect((try check(arena, profile.config(1))).due);

    const ran = try admit(arena, profile.config(1));
    try std.testing.expect(ran.maintained);
    const after = try check(arena, profile.config(1));
    try std.testing.expect(!after.due);
    try std.testing.expectEqual(@as(?Refusal, .over_budget), after.refusal);
    try std.testing.expect((try check(arena, profile.config(budget_bytes))).admit);
}

test "capture retention: a usage file with times out of range is no cache and nothing overflows" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var profile = try TestProfile.init(arena);
    defer profile.deinit();
    const io = std.testing.io;
    const name = "00112233445566778899aabbccddeeff";
    try profile.tmp.dir.createDirPath(io, "captures/" ++ name ++ "/store.git/objects/pack");
    const old: std.Io.Timestamp = .{ .nanoseconds = @as(i96, io_mod.milliTimestamp() - 60 * std.time.ms_per_s) * std.time.ns_per_ms };
    for ([_][]const u8{ "captures/" ++ name ++ "/store.git/objects", "captures/" ++ name ++ "/store.git/objects/pack" }) |path| {
        try profile.tmp.dir.setTimestamps(io, path, .{ .modify_timestamp = .{ .new = old } });
    }
    const fingerprint = try fingerprintStore(arena, io, try std.Io.Dir.path.join(arena, &.{ profile.captures, name }));
    try std.testing.expect(fingerprint != 0);

    for ([_][]const u8{
        "v2 9999999999 -9223372036854775808\n",
        try arena.print("v2 9999999999 0\n{s} 1 -9223372036854775808 {x:0>16}\n", .{ name, fingerprint }),
        try arena.print("v2 9999999999 0\n{s} 1 9223372036854775807 {x:0>16}\n", .{ name, fingerprint }),
    }) |text| {
        try profile.tmp.dir.writeFile(io, .{ .sub_path = "captures/usage", .data = text });
        const admission = try admit(arena, profile.config(1));
        try std.testing.expect(admission.maintained);
        try std.testing.expect(admission.used.? >= TestProfile.filler_bytes);
    }
}

test "capture retention: a FIFO at captures/usage is no cache and does not block" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var profile = try TestProfile.init(arena);
    defer profile.deinit();
    const made = std.process.run(arena, std.testing.io, .{ .argv = &.{ "mkfifo", profile.usage } }) catch return error.SkipZigTest;
    switch (made.term) {
        .exited => |code| if (code != 0) return error.SkipZigTest,
        else => return error.SkipZigTest,
    }
    try std.testing.expect((try readUsage(arena, std.testing.io, profile.usage, io_mod.milliTimestamp())) == null);
    const admission = try admit(arena, profile.config(budget_bytes));
    try std.testing.expect(admission.admit);
    try std.testing.expect(admission.used.? >= TestProfile.filler_bytes);
}

const CancelInHelper = struct {
    const Helper = enum { refresh, count_loose, measure, read_usage };

    profile: *const TestProfile,
    store: []const u8,
    go: std.atomic.Value(bool) = .init(false),
    saw_cancel: bool = false,

    fn run(self: *CancelInHelper, helper: Helper) void {
        const io = std.testing.io;
        {
            const protection = io.swapCancelProtection(.blocked);
            defer _ = io.swapCancelProtection(protection);
            while (!self.go.load(.acquire)) io.sleep(.fromMilliseconds(5), .awake) catch {};
        }
        var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const deadline: std.Io.Clock.Timestamp = .fromNow(io, .{ .clock = .awake, .raw = .fromMilliseconds(10_000) });
        switch (helper) {
            .refresh => _ = refresh(arena, io, self.profile.captures, null, io_mod.milliTimestamp(), deadline) catch {},
            .count_loose => _ = countLoose(arena, io, self.store, 100) catch {},
            .measure => _ = measure(arena, io, self.store, deadline),
            .read_usage => _ = readUsage(arena, io, self.profile.usage, io_mod.milliTimestamp()) catch {},
        }
        io.sleep(.fromSeconds(10), .awake) catch |err| switch (err) {
            error.Canceled => self.saw_cancel = true,
        };
    }

    fn release(self: *CancelInHelper) void {
        io_mod.sleep(100 * std.time.ns_per_ms);
        self.go.store(true, .release);
    }
};

test "capture retention: a cancel that lands in a helper still reaches maintenance's next step" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var profile = try TestProfile.init(arena);
    defer profile.deinit();
    const io = std.testing.io;
    const name = "00112233445566778899aabbccddeeff";
    try profile.tmp.dir.createDirPath(io, "captures/" ++ name ++ "/store.git/objects/ab");
    try profile.tmp.dir.writeFile(io, .{ .sub_path = "captures/" ++ name ++ "/store.git/objects/ab/cdef", .data = "x" });
    try profile.tmp.dir.writeFile(io, .{ .sub_path = "captures/usage", .data = "v2 0 0\n" });
    const store = try std.Io.Dir.path.join(arena, &.{ profile.captures, name });
    for ([_]CancelInHelper.Helper{ .refresh, .count_loose, .measure, .read_usage }) |helper| {
        var task: CancelInHelper = .{ .profile = &profile, .store = store };
        var future = try io.concurrent(CancelInHelper.run, .{ &task, helper });
        errdefer {
            task.go.store(true, .release);
            future.cancel(io);
        }
        const releaser = try std.Thread.spawn(.{}, CancelInHelper.release, .{&task});
        const began = io_mod.milliTimestamp();
        future.cancel(io);
        releaser.join();
        try std.testing.expect(task.saw_cancel);
        try std.testing.expect(io_mod.milliTimestamp() - began < 2000);
    }
}

test "capture retention reads back every ref line and usage it accepts on fuzzed bytes" {
    try std.testing.fuzz({}, fuzzParse, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "refs/fx/sessions/00112233445566778899aabbccddeeff/ffeeddccbbaa99887766554433221100 0123456789abcdef0123456789abcdef01234567 1700000000",
            "refs/fx/sessions/00112233445566778899aabbccddeeff/ffeeddccbbaa99887766554433221100 0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef -0_1",
            "refs/fx/sessions/00112233445566778899aabbccddeeff/ffeeddccbbaa99887766554433221100/x 0123456789abcdef0123456789abcdef01234567 1",
            "refs/fx/sessions/0011/ffee 0123 +1",
            "v2 5368709120 0\n00112233445566778899aabbccddeeff 4096 1700000000000 0123456789abcdef\nffeeddccbbaa99887766554433221100 8192 1700000000001 0000000000000000\n",
            "v2 +1_0 -7\n00112233445566778899aabbccddeeff 1_0 -0 ffffffffffffffff\n",
            "v2 1 0\n00112233445566778899aabbccddeeff 4096 1 0123456789abcdef\n",
            "v2 9000 0\nffeeddccbbaa99887766554433221100 1 1 0123456789abcdef\n00112233445566778899aabbccddeeff 1 1 0123456789abcdef\n",
            "v2 0 0\n",
            "v2 9999999999 -9223372036854775808\n",
            "v2 9999999999 9223372036854775807\n",
            "v2 1 0\n00112233445566778899aabbccddeeff 1 -9223372036854775808 0123456789abcdef\n",
            "v2 1 0\n00112233445566778899aabbccddeeff 1 9223372036854775807 0123456789abcdef\n",
            "v2 1 1800086400000\n",
            "5368709120 1700000000000\n",
            "v2 1 2 3\n",
            " ",
        }) ++ @import("fuzz_corpus").capture_retention_parse.*),
    });
}

test "every saved input of the capture_retention_parse fuzz target starts with the length of the bytes it holds" {
    try @import("fuzz_seed").expectSavedSlices(@import("fuzz_corpus").capture_retention_parse);
}

const fuzz_now_ms: i64 = 1_800_000_000_000;

fn fuzzParse(_: void, smith: *std.testing.Smith) anyerror!void {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var buffer: [1024]u8 = undefined;
    const bytes = buffer[0..@intCast(smith.slice(&buffer))];
    if (capture_store.parseRefLine(bytes)) |parsed| {
        try std.testing.expect(std.mem.startsWith(u8, parsed.name, "refs/fx/sessions/"));
        try std.testing.expectEqualStrings(parsed.key, parsed.name["refs/fx/sessions/".len..][0..key_len]);
        const again = try alloc.print("{s} {s} {d}", .{ parsed.name, parsed.oid, parsed.seconds });
        defer alloc.free(again);
        const reparsed = capture_store.parseRefLine(again) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqualStrings(parsed.name, reparsed.name);
        try std.testing.expectEqualStrings(parsed.key, reparsed.key);
        try std.testing.expectEqualStrings(parsed.oid, reparsed.oid);
        try std.testing.expectEqual(parsed.seconds, reparsed.seconds);
    }
    if (try parseUsage(arena, bytes, fuzz_now_ms)) |usage| {
        var sum: u64 = 0;
        for (usage.stores) |store| {
            sum += store.bytes;
            try std.testing.expect(store.at_ms >= 0 and store.at_ms <= fuzz_now_ms + future_ms);
            _ = reusable(usage, store.name, store.fingerprint, fuzz_now_ms);
        }
        try std.testing.expect(sum <= usage.total);
        try std.testing.expect(usage.maintained_ms >= 0 and usage.maintained_ms <= fuzz_now_ms + future_ms);
        _ = maintainedWithin(fuzz_now_ms, usage.maintained_ms);
        const again = try formatUsage(arena, usage);
        const reparsed = (try parseUsage(arena, again, fuzz_now_ms)) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(usage.total, reparsed.total);
        try std.testing.expectEqual(usage.maintained_ms, reparsed.maintained_ms);
        try std.testing.expectEqual(usage.stores.len, reparsed.stores.len);
        for (usage.stores, reparsed.stores) |a, b| {
            try std.testing.expectEqualStrings(a.name, b.name);
            try std.testing.expectEqual(a.bytes, b.bytes);
            try std.testing.expectEqual(a.at_ms, b.at_ms);
            try std.testing.expectEqual(a.fingerprint, b.fingerprint);
        }
        try std.testing.expectEqualStrings(again, try formatUsage(arena, reparsed));
    }
}

test "capture retention rotates a journal over its limit" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var profile = try TestProfile.init(arena);
    defer profile.deinit();
    const io = std.testing.io;
    const path = try std.Io.Dir.path.join(arena, &.{ profile.captures, "evictions.jsonl" });
    const big = try arena.alloc(u8, @intCast(max_journal_bytes + 1));
    @memset(big, 'x');
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = big });

    try appendJournal(arena, io, path, .{ .phase = .intent, .at_ms = 1, .key = "00112233445566778899aabbccddeeff", .reason = .budget, .refs = 1 });

    var file = try std.Io.Dir.openFileAbsolute(io, path, .{});
    defer file.close(io);
    const text = try io_mod.readFileToEnd(arena, &file, max_usage_bytes);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, text, "\n"));
    try std.testing.expect(std.mem.startsWith(u8, text, "{\"v\":1,"));
    try std.testing.expect(capture_store.exists(io, try arena.print("{s}.1", .{path})));
}

test "capture retention: a store whose worktrees folder cannot be listed is not locked" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    const store_dir = try io_mod.dirRealpathAlloc(arena, tmp.dir, ".");
    try tmp.dir.writeFile(io, .{ .sub_path = "init.lock", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "worktrees", .data = "" });
    var locks: collections.List(std.Io.File) = .empty;
    defer for (locks.items) |file| file.close(io);
    const deadline: std.Io.Clock.Timestamp = .fromNow(io, .{ .clock = .awake, .raw = .fromMilliseconds(1000) });
    const names = try lockStore(arena, io, &locks, store_dir, deadline, null);
    try std.testing.expect(names == null);
}
