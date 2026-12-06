const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const collections = @import("../shared/collections.zig");
const builtin = @import("builtin");
const build_options = @import("build_options");
const io_mod = @import("../shared/io.zig");
const testing_threads = @import("../shared/testing_threads.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const capture_store = @import("capture_store.zig");
const capture_retention = @import("capture_retention.zig");
const capture_policy = @import("workspace_capture.zig");
const session_adapter = @import("../session/session_adapter.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const repo_root = @import("repo_root.zig");
const test_controls = @import("turn_capture_test_controls.zig");

const Allocator = std.mem.Allocator;
const Session = session_adapter.Session;

pub const supported = !build_options.libfx_kernel and !builtin.single_threaded and switch (builtin.target.os.tag) {
    .wasi, .freestanding => false,
    else => true,
};

pub const deadline_ms: i64 = 2000;

pub const maintenance_deadline_ms: i64 = 30_000;

pub const exit_grace_ms: i64 = 3000;

const cancel_poll_ms: i64 = 10;

pub const Context = struct {
    session: *Session,
    home: []const u8,
    path: []const u8,
    alloc: Allocator,
    cancel: ?*const std.atomic.Value(bool) = null,
};

pub const Target = struct {
    home: []const u8,
    path: []const u8,

    pub fn context(target: Target, session: *Session, cancel: ?*const std.atomic.Value(bool)) Context {
        return .{ .session = session, .home = target.home, .path = target.path, .alloc = std.heap.c_allocator, .cancel = cancel };
    }
};

pub const max_reached = 8;

const Recorder = fn (context: Context, turn: Session.CaptureTurn, phase: capture_store.Phase, lock: *std.Io.Mutex, trigger_tool: ?[]const u8, skip: ?capture_policy.Reason) void;

const Reached = struct {
    root: []u8,
    saving: bool,
};

pub const TurnCapture = struct {
    mutex: std.Io.Mutex = .init,
    settled: std.Io.Condition = .init,
    current: ?Session.CaptureTurn = null,
    start_pending: bool = false,
    start_task: ?std.Io.Future(void) = null,
    start_running: bool = false,
    ended: bool = false,
    main_root: ?[]u8 = null,
    main_private: bool = false,
    reached: std.ArrayList(Reached) = .empty,
    generation: u64 = 0,
    recorder: ?*const Recorder = null,

    pub fn begin(self: *TurnCapture, context: Context, fresh: bool) void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        if (!fresh and self.current != null and !self.ended) {
            self.mutex.unlock(io);
            return;
        }
        self.mutex.unlock(io);
        self.settle();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const ended_turn = if (self.ended) self.current else null;
        self.forgetLocked();
        self.current = context.session.beginCaptureTurnKeeping(ended_turn);
        self.ended = false;
        self.start_pending = true;
    }

    pub fn start(self: *TurnCapture, context: Context, lock: *std.Io.Mutex) void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        const turn = self.current orelse {
            self.mutex.unlock(io);
            return;
        };
        const pending = self.start_pending;
        self.start_pending = false;
        self.mutex.unlock(io);
        if (!pending) return;
        const root = worktreeRoot(context.path);
        const private = if (root) |value| isPrivateRoot(value, &.{ io_mod.getenv("HOME"), context.home }) else false;
        self.mutex.lockUncancelable(io);
        if (self.current == turn and self.main_root == null) {
            self.main_root = root;
            self.main_private = private;
        } else if (root) |value| std.heap.c_allocator.free(value);
        self.mutex.unlock(io);
        if (private) debug_trace.logf("workspace", "event=workspace_capture_private session={s} reason=private_root", .{context.session.id()});
        const skip: ?capture_policy.Reason = if (private) .private_root else null;
        const job = StartJob.init(self, context, turn, lock, skip) orelse {
            traceStartInPlace(context, "OutOfMemory");
            return self.capture(context, turn, .start, lock, null, skip);
        };
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.start_task = io.concurrent(StartJob.run, .{job}) catch |err| {
            self.mutex.unlock(io);
            traceStartInPlace(context, @errorName(err));
            job.run();
            self.mutex.lockUncancelable(io);
            return;
        };
        self.start_running = true;
    }

    pub fn settle(self: *TurnCapture) void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.start_task) |task| {
            var running = task;
            self.start_task = null;
            self.mutex.unlock(io);
            running.await(io);
            self.mutex.lockUncancelable(io);
            self.start_running = false;
            self.settled.broadcast(io);
            return;
        }
        while (self.start_running) self.settled.waitUncancelable(io, &self.mutex);
    }

    pub fn reach(self: *TurnCapture, context: Context, dir: []const u8, tool: []const u8, lock: *std.Io.Mutex) void {
        const io = io_mod.getIo();
        self.settle();
        const root = worktreeRoot(dir) orelse {
            traceReachSkipped(context, tool, "no_repository");
            return;
        };
        defer std.heap.c_allocator.free(root);
        const private = isPrivateRoot(root, &.{ io_mod.getenv("HOME"), context.home });
        self.mutex.lockUncancelable(io);
        const Claim = struct { turn: Session.CaptureTurn, generation: u64 };
        var skipped: ?[]const u8 = null;
        const claim: ?Claim = while (true) {
            const turn = self.current orelse {
                skipped = "no_turn";
                break null;
            };
            if (self.ended) {
                skipped = "turn_ended";
                break null;
            }
            if (self.main_root) |main| if (std.mem.eql(u8, main, root)) break null;
            if (self.findLocked(root)) |known| {
                if (!known.saving) break null;
                self.settled.waitUncancelable(io, &self.mutex);
                continue;
            }
            if (private) {
                skipped = "private_root";
                break null;
            }
            if (self.reached.items.len >= max_reached) {
                skipped = "limit";
                break null;
            }
            const owned = std.heap.c_allocator.dupe(u8, root) catch break null;
            self.reached.append(std.heap.c_allocator, .{ .root = owned, .saving = true }) catch {
                std.heap.c_allocator.free(owned);
                break null;
            };
            break .{ .turn = turn, .generation = self.generation };
        };
        self.mutex.unlock(io);
        if (skipped) |reason| traceReachSkipped(context, tool, reason);
        const claimed = claim orelse return;
        var reached_context = context;
        reached_context.path = root;
        self.capture(reached_context, claimed.turn, .start, lock, tool, null);
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.generation == claimed.generation) {
            if (self.findLocked(root)) |known| known.saving = false;
        }
        self.settled.broadcast(io);
    }

    pub fn end(self: *TurnCapture, context: Context, lock: *std.Io.Mutex) ?Session.CaptureTurn {
        const io = io_mod.getIo();
        self.settle();
        self.mutex.lockUncancelable(io);
        const turn = self.current orelse {
            self.mutex.unlock(io);
            return null;
        };
        if (self.ended) {
            self.mutex.unlock(io);
            return turn;
        }
        while (self.anySavingLocked()) self.settled.waitUncancelable(io, &self.mutex);
        self.ended = true;
        const private = self.main_private;
        var roots: std.ArrayList([]u8) = .empty;
        defer {
            for (roots.items) |root| std.heap.c_allocator.free(root);
            roots.deinit(std.heap.c_allocator);
        }
        for (self.reached.items) |known| {
            const copy = std.heap.c_allocator.dupe(u8, known.root) catch continue;
            roots.append(std.heap.c_allocator, copy) catch std.heap.c_allocator.free(copy);
        }
        self.mutex.unlock(io);
        debug_trace.logf("workspace", "event=workspace_capture_end session={s} reached={d} thread={d}", .{ context.session.id(), roots.items.len, std.Thread.getCurrentId() });
        self.capture(context, turn, .end, lock, null, if (private) .private_root else null);
        for (roots.items) |root| {
            var reached_context = context;
            reached_context.path = root;
            self.capture(reached_context, turn, .end, lock, null, null);
        }
        return turn;
    }

    pub fn token(self: *TurnCapture) ?Session.CaptureTurn {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return if (self.ended) self.current else null;
    }

    pub fn committed(self: *TurnCapture, used: ?Session.CaptureTurn) void {
        const turn = used orelse return;
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.current != turn) return;
        self.current = null;
        self.ended = false;
        self.start_pending = false;
        self.forgetLocked();
    }

    pub fn deinit(self: *TurnCapture) void {
        self.settle();
        self.forgetLocked();
        self.reached.deinit(std.heap.c_allocator);
        self.* = .{};
    }

    fn capture(self: *const TurnCapture, context: Context, turn: Session.CaptureTurn, phase: capture_store.Phase, lock: *std.Io.Mutex, trigger_tool: ?[]const u8, skip: ?capture_policy.Reason) void {
        (self.recorder orelse &record)(context, turn, phase, lock, trigger_tool, skip);
    }

    fn findLocked(self: *TurnCapture, root: []const u8) ?*Reached {
        for (self.reached.items) |*known| if (std.mem.eql(u8, known.root, root)) return known;
        return null;
    }

    fn anySavingLocked(self: *const TurnCapture) bool {
        for (self.reached.items) |known| if (known.saving) return true;
        return false;
    }

    fn forgetLocked(self: *TurnCapture) void {
        if (self.main_root) |root| std.heap.c_allocator.free(root);
        self.main_root = null;
        self.main_private = false;
        for (self.reached.items) |known| std.heap.c_allocator.free(known.root);
        self.reached.clearRetainingCapacity();
        self.generation +%= 1;
        self.settled.broadcast(io_mod.getIo());
    }
};

const StartJob = struct {
    turn_capture: *const TurnCapture,
    context: Context,
    turn: Session.CaptureTurn,
    lock: *std.Io.Mutex,
    skip: ?capture_policy.Reason,

    fn init(turn_capture: *const TurnCapture, context: Context, turn: Session.CaptureTurn, lock: *std.Io.Mutex, skip: ?capture_policy.Reason) ?StartJob {
        const home = std.heap.c_allocator.dupe(u8, context.home) catch return null;
        const path = std.heap.c_allocator.dupe(u8, context.path) catch {
            std.heap.c_allocator.free(home);
            return null;
        };
        var owned = context;
        owned.home = home;
        owned.path = path;
        return .{ .turn_capture = turn_capture, .context = owned, .turn = turn, .lock = lock, .skip = skip };
    }

    fn run(job: StartJob) void {
        defer std.heap.c_allocator.free(job.context.home);
        defer std.heap.c_allocator.free(job.context.path);
        test_controls.holdStartCapture();
        job.turn_capture.capture(job.context, job.turn, .start, job.lock, null, job.skip);
    }
};

fn traceStartInPlace(context: Context, reason: []const u8) void {
    debug_trace.logf("workspace", "event=workspace_capture_start_in_place session={s} reason={s}", .{ context.session.id(), reason });
}

fn traceReachSkipped(context: Context, tool: []const u8, reason: []const u8) void {
    debug_trace.logf("workspace", "event=workspace_capture_reach_skipped session={s} tool={s} reason={s}", .{ context.session.id(), tool, reason });
}

fn isPrivateRoot(root: []const u8, homes: []const ?[]const u8) bool {
    var arena_state = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena_state.deinit();
    return capture_store.isPrivateRoot(arena_state.allocator(), root, homes) catch true;
}

const ForkPair = struct { from: []const u8, to: []const u8 };

const ForkPlan = struct { profile_root: []const u8, pairs: []const ForkPair };

fn forkPlan(arena: Allocator, home: []const u8, source_id: []const u8, fork: *Session, copies: []const Session.ChildCopy) ?ForkPlan {
    const built = buildForkPlan(arena, home, source_id, fork, copies) catch |err| {
        debug_trace.logf("workspace", "event=workspace_capture_fork_refs_failed from={s} to={s} err={s}", .{ source_id, fork.id(), @errorName(err) });
        return null;
    };
    return built;
}

fn buildForkPlan(arena: Allocator, home: []const u8, source_id: []const u8, fork: *Session, copies: []const Session.ChildCopy) !ForkPlan {
    const profile_root = try profile_paths.rootDir(arena, home);
    var pairs: std.ArrayList(ForkPair) = .empty;
    try pairs.append(arena, .{ .from = try arena.dupe(u8, source_id), .to = try arena.dupe(u8, fork.id()) });
    if (copies.len > 0) {
        const forked = try fork.children(arena);
        for (copies) |copy| {
            for (forked) |child| if (std.mem.eql(u8, child.work_id, copy.work_id)) {
                try pairs.append(arena, .{ .from = try arena.dupe(u8, copy.id), .to = child.id });
                break;
            };
        }
    }
    return .{ .profile_root = profile_root, .pairs = pairs.items };
}

pub const ForkCopy = struct {
    arena: std.heap.ArenaAllocator,
    plan: ForkPlan,
    cancel: std.atomic.Value(bool) = .init(false),
    finished: std.atomic.Value(bool) = .init(false),
    future: std.Io.Future(void) = undefined,

    pub fn start(home: []const u8, source_id: []const u8, fork: *Session, copies: []const Session.ChildCopy) ?*ForkCopy {
        const task = std.heap.c_allocator.create(ForkCopy) catch |err| {
            debug_trace.logf("workspace", "event=workspace_capture_fork_refs_failed from={s} to={s} err={s}", .{ source_id, fork.id(), @errorName(err) });
            return null;
        };
        task.* = .{ .arena = .init(std.heap.c_allocator), .plan = undefined };
        task.plan = forkPlan(task.arena.allocator(), home, source_id, fork, copies) orelse {
            task.arena.deinit();
            std.heap.c_allocator.destroy(task);
            return null;
        };
        task.future = io_mod.getIo().concurrent(run, .{task}) catch |err| {
            debug_trace.logf("workspace", "event=workspace_capture_fork_refs_failed from={s} to={s} err={s}", .{ source_id, fork.id(), @errorName(err) });
            task.arena.deinit();
            std.heap.c_allocator.destroy(task);
            return null;
        };
        return task;
    }

    fn run(self: *ForkCopy) void {
        defer self.finished.store(true, .release);
        for (self.plan.pairs) |pair| {
            if (self.cancel.load(.acquire)) {
                debug_trace.logf("workspace", "event=workspace_capture_fork_refs_failed from={s} to={s} err=Canceled", .{ pair.from, pair.to });
                continue;
            }
            var scratch = std.heap.ArenaAllocator.init(std.heap.c_allocator);
            defer scratch.deinit();
            copyRefs(scratch.allocator(), self.plan.profile_root, pair.from, pair.to);
        }
    }

    pub fn done(self: *const ForkCopy) bool {
        return self.finished.load(.acquire);
    }

    pub fn finish(self: *ForkCopy) void {
        self.cancel.store(true, .release);
        self.future.await(io_mod.getIo());
        self.arena.deinit();
        std.heap.c_allocator.destroy(self);
    }
};

fn copyRefs(arena: Allocator, profile_root: []const u8, from: []const u8, to: []const u8) void {
    const copied = capture_store.copySessionRefs(arena, .{
        .profile_root = profile_root,
        .from_session_id = from,
        .to_session_id = to,
        .deadline = .fromNow(io_mod.getIo(), .{ .clock = .awake, .raw = .fromMilliseconds(deadline_ms) }),
    }) catch |err| {
        debug_trace.logf("workspace", "event=workspace_capture_fork_refs_failed from={s} to={s} err={s}", .{ from, to, @errorName(err) });
        return;
    };
    debug_trace.logf("workspace", "event=workspace_capture_fork_refs from={s} to={s} copied={d} existing={d} conflicting={d} failed_refs={d} failed_stores={d}", .{ from, to, copied.copied, copied.existing, copied.conflicting, copied.failed_refs, copied.failed_stores });
}

fn record(context: Context, turn: Session.CaptureTurn, phase: capture_store.Phase, lock: *std.Io.Mutex, trigger_tool: ?[]const u8, skip: ?capture_policy.Reason) void {
    const io = io_mod.getIo();
    var arena_state = std.heap.ArenaAllocator.init(context.alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const id = context.session.id();
    const profile_root = profile_paths.rootDir(arena, context.home) catch |err| {
        debug_trace.logf("workspace", "event=workspace_capture_skipped session={s} phase={s} err={s}", .{ id, @tagName(phase), @errorName(err) });
        return;
    };
    const deadline: std.Io.Clock.Timestamp = .fromNow(io, .{ .clock = .awake, .raw = .fromMilliseconds(deadline_ms) });
    const refused: ?capture_policy.Reason = skip orelse if (cancelRequested(context.cancel)) .cancelled else admitCapture(arena, &process_maintenance, .{
        .home = context.home,
        .profile_root = profile_root,
        .session_id = id,
        .deadline = deadline,
    });
    const outcome: capture_store.Outcome = if (refused) |reason| .{ .status = .unavailable, .reason = reason } else runCapture(arena, context.cancel, .{
        .profile_root = profile_root,
        .path = context.path,
        .session_id = id,
        .phase = phase,
        .unix_seconds = @divFloor(io_mod.milliTimestamp(), std.time.ms_per_s),
        .deadline = deadline,
        .scan_allocator = context.alloc,
    }, &capture_store.capture) catch |err| {
        debug_trace.logf("workspace", "event=workspace_capture_skipped session={s} phase={s} err={s}", .{ id, @tagName(phase), @errorName(err) });
        return;
    };
    debug_trace.logf("workspace", "event=workspace_capture session={s} phase={s} status={s} reason={s} commit={s}", .{
        id, @tagName(phase), @tagName(outcome.status), if (outcome.reason) |reason| @tagName(reason) else "none", outcome.commit orelse "none",
    });
    var triggered = outcome;
    triggered.trigger_tool = trigger_tool;
    const payload = capture_store.encodeRecord(arena, phase, triggered) catch |err| {
        debug_trace.logf("workspace", "event=workspace_capture_unsaved session={s} phase={s} err={s}", .{ id, @tagName(phase), @errorName(err) });
        return;
    };
    lock.lockUncancelable(io);
    defer lock.unlock(io);
    _ = context.session.saveWorkspaceCapture(turn, payload, switch (phase) {
        .start => .start,
        .end => .end,
    }) catch |err| {
        debug_trace.logf("workspace", "event=workspace_capture_unsaved session={s} phase={s} err={s}", .{ id, @tagName(phase), @errorName(err) });
    };
}

fn cancelRequested(cancel: ?*const std.atomic.Value(bool)) bool {
    const flag = cancel orelse return false;
    return flag.load(.acquire);
}

const Capturer = fn (arena: Allocator, request: capture_store.Request) Allocator.Error!capture_store.Outcome;

const CaptureJob = struct {
    arena: Allocator,
    request: capture_store.Request,
    capturer: *const Capturer,
    done: std.Io.Event = .unset,

    fn run(job: *CaptureJob) Allocator.Error!capture_store.Outcome {
        defer job.done.set(io_mod.getIo());
        return job.capturer(job.arena, job.request);
    }
};

fn runCapture(arena: Allocator, cancel: ?*const std.atomic.Value(bool), request_in: capture_store.Request, capturer: *const Capturer) Allocator.Error!capture_store.Outcome {
    const flag = cancel orelse return capturer(arena, request_in);
    var request = request_in;
    request.cancel = flag;
    if (flag.load(.acquire)) return .{ .status = .unavailable, .reason = .cancelled };
    const io = io_mod.getIo();
    var job: CaptureJob = .{ .arena = arena, .request = request, .capturer = capturer };
    var future = io.concurrent(CaptureJob.run, .{&job}) catch return capturer(arena, request);
    var cancelled = false;
    while (!job.done.isSet()) {
        if (flag.load(.acquire)) {
            cancelled = true;
            break;
        }
        job.done.waitTimeout(io, .{ .duration = .{ .raw = .fromMilliseconds(cancel_poll_ms), .clock = .awake } }) catch |err| switch (err) {
            error.Timeout => {},
            error.Canceled => {
                io.recancel();
                cancelled = true;
                break;
            },
        };
    }
    var outcome = try (if (cancelled) future.cancel(io) else future.await(io));
    if (cancelled and outcome.commit == null) {
        debug_trace.logf("workspace", "event=workspace_capture_cancelled session={s} phase={s} reason={s}", .{
            request.session_id, @tagName(request.phase), if (outcome.reason) |reason| @tagName(reason) else "none",
        });
        outcome.status = .unavailable;
        outcome.reason = .cancelled;
        outcome.tree = null;
    }
    return outcome;
}

fn worktreeRoot(dir: []const u8) ?[]u8 {
    if (!std.Io.Dir.path.isAbsolute(dir)) return null;
    const found = (repo_root.find(std.heap.c_allocator, dir) catch |err| {
        capture_store.keepCancel(io_mod.getIo(), err);
        return null;
    }) orelse return null;
    defer std.heap.c_allocator.free(found.git_dir);
    return io_mod.realpathAlloc(std.heap.c_allocator, found.root) catch |err| {
        capture_store.keepCancel(io_mod.getIo(), err);
        return null;
    };
}

const Admit = struct {
    home: []const u8,
    profile_root: []const u8,
    session_id: []const u8,
    deadline: std.Io.Clock.Timestamp,
};

fn admitCapture(arena: Allocator, maintenance: *Maintenance, request: Admit) ?capture_policy.Reason {
    const id = request.session_id;
    if (maintenance.running()) {
        debug_trace.logf("workspace", "event=workspace_capture_budget session={s} admit=false refusal=maintenance_running", .{id});
        return .budget;
    }
    const key = capture_store.sessionKey(arena, id) catch return .budget;
    const admission = capture_retention.check(arena, .{
        .profile_root = request.profile_root,
        .current_key = key,
        .sessions = .unknown,
        .now_ms = io_mod.milliTimestamp(),
        .deadline = request.deadline,
        .budget = maintenance.budget,
        .target = maintenance.target,
    }) catch return .budget;
    if (admission.due) {
        const started = maintenance.start(request.home, request.profile_root, key);
        debug_trace.logf("workspace", "event=workspace_capture_maintenance session={s} maintenance={s} refusal={s} used={?d}", .{
            id, @tagName(started), if (admission.refusal) |why| @tagName(why) else "none", admission.used,
        });
    } else if (!admission.admit) {
        debug_trace.logf("workspace", "event=workspace_capture_budget session={s} admit=false refusal={s} used={?d}", .{
            id, if (admission.refusal) |why| @tagName(why) else "none", admission.used,
        });
    }
    if (admission.admit) return null;
    return switch (admission.refusal orelse .over_budget) {
        .over_budget, .busy, .maintenance_failed => .budget,
        .measure_failed => if (admission.due) .timeout else .io_error,
        .git_refused => .git_refused,
    };
}

const Started = enum { started, already_running, failed };

const Maintenance = struct {
    mutex: std.Io.Mutex = .init,
    task: ?*MaintenanceTask = null,
    budget: u64 = capture_retention.budget_bytes,
    target: u64 = capture_retention.target_bytes,
    work: *const fn (arena: Allocator, config: capture_retention.Config) Allocator.Error!capture_retention.Admission = &capture_retention.admit,

    fn running(self: *Maintenance) bool {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const task = self.task orelse return false;
        return !task.finished.load(.acquire);
    }

    fn start(self: *Maintenance, home: []const u8, profile_root: []const u8, key: []const u8) Started {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.task) |task| {
            if (!task.finished.load(.acquire)) return .already_running;
            self.task = null;
            task.reap();
        }
        const task = MaintenanceTask.create(self, home, profile_root, key) catch return .failed;
        task.future = io.concurrent(MaintenanceTask.run, .{task}) catch |err| {
            debug_trace.logf("workspace", "event=workspace_capture_maintenance_failed reason=task err={s}", .{@errorName(err)});
            task.destroy();
            return .failed;
        };
        self.task = task;
        return .started;
    }

    fn finish(self: *Maintenance, grace_ms: i64) void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        const task = self.task orelse {
            self.mutex.unlock(io);
            return;
        };
        self.task = null;
        self.mutex.unlock(io);
        const until: std.Io.Clock.Timestamp = .fromNow(io, .{ .clock = .awake, .raw = .fromMilliseconds(grace_ms) });
        while (!task.finished.load(.acquire) and !capture_store.pastDeadline(io, until)) {
            task.done.waitTimeout(io, .{ .deadline = until }) catch |err| switch (err) {
                error.Timeout => {},
                error.Canceled => {
                    io.recancel();
                    break;
                },
            };
        }
        if (!task.finished.load(.acquire)) debug_trace.logf("workspace", "event=workspace_capture_maintenance_cancelled", .{});
        task.cancel.store(true, .release);
        task.future.cancel(io);
        task.destroy();
    }
};

var process_maintenance: Maintenance = .{};

pub fn finishMaintenance() void {
    if (comptime !supported) return;
    process_maintenance.finish(exit_grace_ms);
}

const MaintenanceTask = struct {
    arena: std.heap.ArenaAllocator,
    home: []const u8,
    profile_root: []const u8,
    key: []const u8,
    budget: u64,
    target: u64,
    work: *const fn (arena: Allocator, config: capture_retention.Config) Allocator.Error!capture_retention.Admission,
    cancel: std.atomic.Value(bool) = .init(false),
    finished: std.atomic.Value(bool) = .init(false),
    done: std.Io.Event = .unset,
    future: std.Io.Future(void) = undefined,

    fn create(owner: *const Maintenance, home: []const u8, profile_root: []const u8, key: []const u8) Allocator.Error!*MaintenanceTask {
        const task = try std.heap.c_allocator.create(MaintenanceTask);
        task.* = .{ .arena = .init(std.heap.c_allocator), .home = "", .profile_root = "", .key = "", .budget = owner.budget, .target = owner.target, .work = owner.work };
        errdefer task.destroy();
        const arena = task.arena.allocator();
        task.home = try arena.dupe(u8, home);
        task.profile_root = try arena.dupe(u8, profile_root);
        task.key = try arena.dupe(u8, key);
        return task;
    }

    fn destroy(task: *MaintenanceTask) void {
        task.arena.deinit();
        std.heap.c_allocator.destroy(task);
    }

    fn reap(task: *MaintenanceTask) void {
        task.future.await(io_mod.getIo());
        task.destroy();
    }

    fn run(task: *MaintenanceTask) void {
        const io = io_mod.getIo();
        defer {
            task.finished.store(true, .release);
            task.done.set(io);
        }
        const arena = task.arena.allocator();
        var store = session_adapter.Store.open(std.heap.c_allocator, task.home) catch |err| {
            debug_trace.logf("workspace", "event=workspace_capture_maintenance_failed reason=sessions err={s}", .{@errorName(err)});
            return;
        };
        defer store.deinit(std.heap.c_allocator);
        var lookup: SessionLookup = .{ .store = &store, .arena = arena };
        const admission = task.work(arena, .{
            .profile_root = task.profile_root,
            .current_key = task.key,
            .sessions = lookup.view(),
            .now_ms = io_mod.milliTimestamp(),
            .deadline = .fromNow(io, .{ .clock = .awake, .raw = .fromMilliseconds(maintenance_deadline_ms) }),
            .budget = task.budget,
            .target = task.target,
            .cancel = &task.cancel,
        }) catch |err| {
            debug_trace.logf("workspace", "event=workspace_capture_maintenance_failed reason=memory err={s}", .{@errorName(err)});
            return;
        };
        debug_trace.logf("workspace", "event=workspace_capture_maintenance_done admit={} refusal={s} used={?d} maintained={} evicted={d}", .{
            admission.admit, if (admission.refusal) |why| @tagName(why) else "none", admission.used, admission.maintained, admission.evicted.len,
        });
    }
};

const SessionLookup = struct {
    store: *session_adapter.Store,
    arena: Allocator,
    ids: collections.StringArrayMap([]const u8) = .empty,
    loaded: bool = false,
    relisted: bool = false,
    unknown: bool = false,

    fn view(self: *SessionLookup) capture_retention.Sessions {
        return .{ .ctx = self, .exists = exists, .busy = busy };
    }

    fn load(self: *SessionLookup) void {
        if (self.loaded) return;
        self.loaded = true;
        const ids = self.store.sessionIds(self.arena) orelse {
            self.unknown = true;
            return;
        };
        for (ids) |id| {
            const key = capture_store.sessionKey(self.arena, id) catch {
                self.unknown = true;
                return;
            };
            self.ids.put(self.arena, key, id) catch {
                self.unknown = true;
                return;
            };
        }
    }

    fn idFor(self: *SessionLookup, key: []const u8) ?[]const u8 {
        self.load();
        if (self.ids.get(key)) |id| return id;
        if (self.relisted) return null;
        self.relisted = true;
        self.loaded = false;
        self.load();
        return self.ids.get(key);
    }

    fn exists(ctx: *anyopaque, key: []const u8) bool {
        const self: *SessionLookup = @ptrCast(@alignCast(ctx));
        return self.unknown or self.idFor(key) != null;
    }

    fn busy(ctx: *anyopaque, key: []const u8) bool {
        const self: *SessionLookup = @ptrCast(@alignCast(ctx));
        const id = self.idFor(key) orelse return self.unknown;
        if (self.unknown) return true;
        return self.store.sessionBusy(id);
    }
};

const TestSession = struct {
    tmp: std.testing.TmpDir,
    home: []u8,
    store: session_adapter.Store,
    session: *Session,
    model: [1]u8 = "m".*,

    fn init(t: *TestSession) !void {
        t.tmp = std.testing.tmpDir(.{ .iterate = true });
        errdefer t.tmp.cleanup();
        t.home = try io_mod.dirRealpathAlloc(std.testing.allocator, t.tmp.dir, ".");
        errdefer std.testing.allocator.free(t.home);
        t.store = try session_adapter.Store.open(std.testing.allocator, t.home);
        errdefer t.store.deinit(std.testing.allocator);
        t.model = "m".*;
        t.session = try Session.create(std.testing.allocator, &t.store, "/w", .ask, .{
            .preferences = .{ .model = &t.model, .effort = .auto, .fast_mode = false },
            .language = @import("../shared/types.zig").ConversationLanguage.default(),
            .permission_state = .{},
        });
    }

    fn deinit(t: *TestSession) void {
        t.session.close();
        t.store.deinit(std.testing.allocator);
        std.testing.allocator.free(t.home);
        t.tmp.cleanup();
    }

    fn repository(t: *TestSession, name: []const u8) ![]u8 {
        var buf: [256]u8 = undefined;
        try t.tmp.dir.createDirPath(std.testing.io, try fmt_rt.bufPrint(&buf, "repos/{s}/.git", .{name}));
        try t.tmp.dir.createDirPath(std.testing.io, try fmt_rt.bufPrint(&buf, "repos/{s}/src", .{name}));
        return std.Io.Dir.path.join(std.testing.allocator, &.{ t.home, "repos", name, "src" });
    }

    fn context(t: *TestSession) Context {
        return .{ .session = t.session, .home = "/nonexistent-fx-test-home", .path = t.home, .alloc = std.heap.c_allocator };
    }
};

const FakeRecorder = struct {
    var starts: std.atomic.Value(usize) = .init(0);
    var ends: std.atomic.Value(usize) = .init(0);
    var active: std.atomic.Value(usize) = .init(0);
    var max_active: std.atomic.Value(usize) = .init(0);
    var saved: std.atomic.Value(bool) = .init(false);
    var skipped: std.atomic.Value(usize) = .init(0);
    var wait_for: usize = 1;

    fn reset(concurrent: usize) void {
        starts.store(0, .seq_cst);
        ends.store(0, .seq_cst);
        active.store(0, .seq_cst);
        max_active.store(0, .seq_cst);
        saved.store(false, .seq_cst);
        skipped.store(0, .seq_cst);
        wait_for = concurrent;
    }

    fn record(context: Context, turn: Session.CaptureTurn, phase: capture_store.Phase, lock: *std.Io.Mutex, trigger_tool: ?[]const u8, skip: ?capture_policy.Reason) void {
        _ = .{ context, turn, lock, trigger_tool };
        if (skip != null) _ = skipped.fetchAdd(1, .seq_cst);
        if (phase == .end) {
            _ = ends.fetchAdd(1, .seq_cst);
            return;
        }
        _ = starts.fetchAdd(1, .seq_cst);
        const now = active.fetchAdd(1, .seq_cst) + 1;
        _ = max_active.fetchMax(now, .seq_cst);
        var waited: usize = 0;
        while (active.load(.seq_cst) < wait_for and waited < 2000) : (waited += 1) io_mod.sleep(std.time.ns_per_ms);
        saved.store(true, .seq_cst);
        _ = active.fetchSub(1, .seq_cst);
    }
};

const GateRecorder = struct {
    var open: std.Io.Event = .unset;
    var started: std.Io.Event = .unset;
    var calling: std.Io.Event = .unset;
    var order = std.atomic.Value(u32).init(0);
    var start_at = std.atomic.Value(u32).init(0);
    var end_at = std.atomic.Value(u32).init(0);

    fn reset() void {
        open = .unset;
        started = .unset;
        calling = .unset;
        order.store(0, .seq_cst);
        start_at.store(0, .seq_cst);
        end_at.store(0, .seq_cst);
    }

    fn record(context: Context, turn: Session.CaptureTurn, phase: capture_store.Phase, lock: *std.Io.Mutex, trigger_tool: ?[]const u8, skip: ?capture_policy.Reason) void {
        _ = .{ context, turn, lock, trigger_tool, skip };
        if (phase == .end) {
            end_at.store(next(), .seq_cst);
            return;
        }
        started.set(std.testing.io);
        open.waitUncancelable(std.testing.io);
        start_at.store(next(), .seq_cst);
    }

    fn next() u32 {
        return order.fetchAdd(1, .seq_cst) + 1;
    }

    fn waitStarted() void {
        started.waitUncancelable(std.testing.io);
    }

    fn release() void {
        open.set(std.testing.io);
    }
};

const Settlers = struct {
    var entering = std.atomic.Value(usize).init(0);
    var all_entering: std.Io.Event = .unset;
    var returned_at: [3]std.atomic.Value(u32) = @splat(.init(0));

    fn reset() void {
        entering.store(0, .seq_cst);
        all_entering = .unset;
        for (&returned_at) |*at| at.store(0, .seq_cst);
    }

    fn run(captures: *TurnCapture, index: usize) void {
        if (entering.fetchAdd(1, .seq_cst) + 1 == returned_at.len) all_entering.set(std.testing.io);
        captures.settle();
        returned_at[index].store(GateRecorder.next(), .seq_cst);
    }
};

fn endIn(captures: *TurnCapture, context: Context, lock: *std.Io.Mutex) void {
    GateRecorder.calling.set(std.testing.io);
    _ = captures.end(context, lock);
}

fn releaseOnceCalling() void {
    GateRecorder.waitStarted();
    GateRecorder.calling.waitUncancelable(std.testing.io);
    GateRecorder.release();
}

fn startCaptureBesideSettlers(starter: *testing_threads.Starter) !void {
    var t: TestSession = undefined;
    try t.init();
    defer t.deinit();
    GateRecorder.reset();
    Settlers.reset();
    var lock: std.Io.Mutex = .init;
    var captures: TurnCapture = .{ .recorder = &GateRecorder.record };
    defer captures.deinit();
    defer GateRecorder.release();
    const context = t.context();
    captures.begin(context, true);
    captures.start(context, &lock);
    GateRecorder.waitStarted();
    try std.testing.expectEqual(@as(u32, 0), GateRecorder.start_at.load(.seq_cst));
    var threads: [Settlers.returned_at.len]std.Thread = undefined;
    {
        var started: usize = 0;
        defer for (threads[0..started]) |thread| thread.join();
        errdefer GateRecorder.release();
        for (&threads, 0..) |*thread, index| {
            thread.* = try starter.spawn(Settlers.run, .{ &captures, index });
            started += 1;
        }
        Settlers.all_entering.waitUncancelable(std.testing.io);
        GateRecorder.release();
    }
    const saved = GateRecorder.start_at.load(.seq_cst);
    try std.testing.expect(saved > 0);
    for (&Settlers.returned_at) |*at| try std.testing.expect(at.load(.seq_cst) > saved);
    try std.testing.expect(captures.start_task == null and !captures.start_running);
    captures.settle();
}

test "the start capture runs beside the turn, and each tool's settle waits until it is saved" {
    var starter: testing_threads.Starter = .{};
    try startCaptureBesideSettlers(&starter);
}

test "a settler that cannot start still ends the turn's start capture" {
    for ([_]usize{ 1, 2 }) |fail_at| {
        var starter: testing_threads.Starter = .{ .fail_at = fail_at };
        try std.testing.expectError(error.SystemResources, startCaptureBesideSettlers(&starter));
    }
}

test "the end capture of a turn that ran no tool waits for its start capture" {
    var t: TestSession = undefined;
    try t.init();
    defer t.deinit();
    GateRecorder.reset();
    var lock: std.Io.Mutex = .init;
    var captures: TurnCapture = .{ .recorder = &GateRecorder.record };
    defer captures.deinit();
    defer GateRecorder.release();
    const context = t.context();
    captures.begin(context, true);
    captures.start(context, &lock);
    GateRecorder.waitStarted();
    const ender = try std.Thread.spawn(.{}, endIn, .{ &captures, context, &lock });
    GateRecorder.calling.waitUncancelable(std.testing.io);
    GateRecorder.release();
    ender.join();
    try std.testing.expectEqual(@as(u32, 1), GateRecorder.start_at.load(.seq_cst));
    try std.testing.expectEqual(@as(u32, 2), GateRecorder.end_at.load(.seq_cst));
}

fn nextTurnWaitsForUnsettledStart(starter: *testing_threads.Starter) !void {
    var t: TestSession = undefined;
    try t.init();
    defer t.deinit();
    var lock: std.Io.Mutex = .init;
    const context = t.context();
    {
        GateRecorder.reset();
        var captures: TurnCapture = .{ .recorder = &GateRecorder.record };
        defer captures.deinit();
        defer GateRecorder.release();
        captures.begin(context, true);
        captures.start(context, &lock);
        const opener = try starter.spawn(releaseOnceCalling, .{});
        defer opener.join();
        GateRecorder.calling.set(std.testing.io);
        captures.begin(context, true);
        try std.testing.expectEqual(@as(u32, 1), GateRecorder.start_at.load(.seq_cst));
    }
    {
        GateRecorder.reset();
        var captures: TurnCapture = .{ .recorder = &GateRecorder.record };
        defer captures.deinit();
        defer GateRecorder.release();
        captures.begin(context, true);
        captures.start(context, &lock);
        const opener = try starter.spawn(releaseOnceCalling, .{});
        defer opener.join();
        GateRecorder.calling.set(std.testing.io);
        captures.deinit();
        try std.testing.expectEqual(@as(u32, 1), GateRecorder.start_at.load(.seq_cst));
    }
}

test "the next turn and teardown wait for a start capture a turn never settled" {
    var starter: testing_threads.Starter = .{};
    try nextTurnWaitsForUnsettledStart(&starter);
}

test "a teardown whose opener cannot start still deinits its capture" {
    var starter: testing_threads.Starter = .{ .fail_at = 1 };
    try std.testing.expectError(error.SystemResources, nextTurnWaitsForUnsettledStart(&starter));
}

const CancellableRecorder = struct {
    var began: std.Io.Event = .unset;
    var cancelled = std.atomic.Value(bool).init(false);

    fn reset() void {
        began = .unset;
        cancelled.store(false, .seq_cst);
        SlowCapture.saw_cancel.store(false, .seq_cst);
    }

    fn record(context: Context, turn: Session.CaptureTurn, phase: capture_store.Phase, lock: *std.Io.Mutex, trigger_tool: ?[]const u8, skip: ?capture_policy.Reason) void {
        _ = .{ turn, lock, trigger_tool, skip };
        var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena_state.deinit();
        const outcome = runCapture(arena_state.allocator(), context.cancel, .{
            .profile_root = "/p",
            .path = context.path,
            .session_id = "s",
            .phase = phase,
            .unix_seconds = 1,
            .deadline = .fromNow(std.testing.io, .{ .clock = .awake, .raw = .fromMilliseconds(deadline_ms) }),
            .scan_allocator = std.testing.allocator,
        }, &capture) catch return;
        cancelled.store(outcome.status == .unavailable and outcome.reason == .cancelled, .seq_cst);
    }

    fn capture(arena: Allocator, request: capture_store.Request) Allocator.Error!capture_store.Outcome {
        began.set(std.testing.io);
        return SlowCapture.capture(arena, request);
    }
};

test "a cancel ends a start capture still running beside the turn's first request" {
    if (!supported) return error.SkipZigTest;
    var t: TestSession = undefined;
    try t.init();
    defer t.deinit();
    CancellableRecorder.reset();
    var cancel: std.atomic.Value(bool) = .init(false);
    var context = t.context();
    context.cancel = &cancel;
    var lock: std.Io.Mutex = .init;
    var captures: TurnCapture = .{ .recorder = &CancellableRecorder.record };
    defer captures.deinit();
    captures.begin(context, true);
    captures.start(context, &lock);
    CancellableRecorder.began.waitUncancelable(std.testing.io);
    cancel.store(true, .seq_cst);
    captures.settle();
    try std.testing.expect(SlowCapture.saw_cancel.load(.seq_cst));
    try std.testing.expect(CancellableRecorder.cancelled.load(.seq_cst));
    try std.testing.expect(captures.start_task == null and !captures.start_running);
}

fn reachIn(captures: *TurnCapture, context: Context, dir: []const u8, lock: *std.Io.Mutex) void {
    captures.reach(context, dir, "write_file", lock);
}

test "the worktree root follows the shared finder and resolves symlinks" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "repo/.git");
    try tmp.dir.createDirPath(std.testing.io, "repo/src");
    const base = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(base);
    const dir = try std.Io.Dir.path.join(std.testing.allocator, &.{ base, "repo/src/new" });
    defer std.testing.allocator.free(dir);
    const got = worktreeRoot(dir).?;
    defer std.heap.c_allocator.free(got);
    const want = try std.Io.Dir.path.join(std.testing.allocator, &.{ base, "repo" });
    defer std.testing.allocator.free(want);
    try std.testing.expectEqualStrings(want, got);
    try std.testing.expect(worktreeRoot("relative/path") == null);
}

test "a reached repository at the filesystem root, the home folder, or above it is private" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "users/me/work");
    const base = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(base);
    const home = try std.Io.Dir.path.join(std.testing.allocator, &.{ base, "users/me" });
    defer std.testing.allocator.free(home);
    const users = try std.Io.Dir.path.join(std.testing.allocator, &.{ base, "users" });
    defer std.testing.allocator.free(users);
    const work = try std.Io.Dir.path.join(std.testing.allocator, &.{ base, "users/me/work" });
    defer std.testing.allocator.free(work);
    const sibling = try std.Io.Dir.path.join(std.testing.allocator, &.{ base, "users/meme" });
    defer std.testing.allocator.free(sibling);
    const homes = [_]?[]const u8{ null, home };
    try std.testing.expect(isPrivateRoot("/", &homes));
    try std.testing.expect(isPrivateRoot(home, &homes));
    try std.testing.expect(isPrivateRoot(users, &homes));
    try std.testing.expect(!isPrivateRoot(work, &homes));
    try std.testing.expect(!isPrivateRoot(sibling, &homes));
}

test "reach skips a repository at the home folder and captures one beside it" {
    var t: TestSession = undefined;
    try t.init();
    defer t.deinit();
    FakeRecorder.reset(1);
    var lock: std.Io.Mutex = .init;
    var captures: TurnCapture = .{ .recorder = &FakeRecorder.record };
    defer captures.deinit();
    var context = t.context();
    const home_dir = try t.repository("home");
    defer std.testing.allocator.free(home_dir);
    const other_dir = try t.repository("other");
    defer std.testing.allocator.free(other_dir);
    context.home = std.Io.Dir.path.dirname(home_dir).?;
    captures.begin(context, true);
    captures.reach(context, home_dir, "write_file", &lock);
    try std.testing.expectEqual(@as(usize, 0), FakeRecorder.starts.load(.seq_cst));
    captures.reach(context, other_dir, "write_file", &lock);
    try std.testing.expectEqual(@as(usize, 1), FakeRecorder.starts.load(.seq_cst));
}

test "parallel reaches of different repositories capture at once" {
    var t: TestSession = undefined;
    try t.init();
    defer t.deinit();
    FakeRecorder.reset(2);
    var lock: std.Io.Mutex = .init;
    var captures: TurnCapture = .{ .recorder = &FakeRecorder.record };
    defer captures.deinit();
    const context = t.context();
    const a = try t.repository("a");
    defer std.testing.allocator.free(a);
    const b = try t.repository("b");
    defer std.testing.allocator.free(b);
    captures.begin(context, true);
    {
        const first = try std.Thread.spawn(.{}, reachIn, .{ &captures, context, a, &lock });
        defer first.join();
        const second = try std.Thread.spawn(.{}, reachIn, .{ &captures, context, b, &lock });
        defer second.join();
    }
    try std.testing.expectEqual(@as(usize, 2), FakeRecorder.max_active.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 2), FakeRecorder.starts.load(.seq_cst));
}

test "a parallel reach of the same repository waits for its one start capture" {
    var t: TestSession = undefined;
    try t.init();
    defer t.deinit();
    FakeRecorder.reset(2);
    var lock: std.Io.Mutex = .init;
    var captures: TurnCapture = .{ .recorder = &FakeRecorder.record };
    defer captures.deinit();
    const context = t.context();
    const a = try t.repository("a");
    defer std.testing.allocator.free(a);
    captures.begin(context, true);
    var saved_when_returned = false;
    {
        const first = try std.Thread.spawn(.{}, reachIn, .{ &captures, context, a, &lock });
        defer first.join();
        while (FakeRecorder.starts.load(.seq_cst) == 0) io_mod.sleep(std.time.ns_per_ms);
        captures.reach(context, a, "write_file", &lock);
        saved_when_returned = FakeRecorder.saved.load(.seq_cst);
    }
    try std.testing.expect(saved_when_returned);
    try std.testing.expectEqual(@as(usize, 1), FakeRecorder.starts.load(.seq_cst));
}

test "a reach racing the turn's commit leaves no repository behind" {
    var t: TestSession = undefined;
    try t.init();
    defer t.deinit();
    FakeRecorder.reset(2);
    var lock: std.Io.Mutex = .init;
    var captures: TurnCapture = .{ .recorder = &FakeRecorder.record };
    defer captures.deinit();
    const context = t.context();
    const a = try t.repository("a");
    defer std.testing.allocator.free(a);
    captures.begin(context, true);
    const turn = captures.current;
    const racer = try std.Thread.spawn(.{}, reachIn, .{ &captures, context, a, &lock });
    while (FakeRecorder.starts.load(.seq_cst) == 0) io_mod.sleep(std.time.ns_per_ms);
    captures.committed(turn);
    racer.join();
    try std.testing.expect(captures.current == null);
    try std.testing.expectEqual(@as(usize, 0), captures.reached.items.len);
    captures.reach(context, a, "write_file", &lock);
    try std.testing.expectEqual(@as(usize, 1), FakeRecorder.starts.load(.seq_cst));
}

test "a turn captures at most max_reached other repositories, and its end captures each" {
    var t: TestSession = undefined;
    try t.init();
    defer t.deinit();
    FakeRecorder.reset(1);
    var lock: std.Io.Mutex = .init;
    var captures: TurnCapture = .{ .recorder = &FakeRecorder.record };
    defer captures.deinit();
    const context = t.context();
    captures.begin(context, true);
    var index: usize = 0;
    while (index < max_reached + 1) : (index += 1) {
        var buf: [16]u8 = undefined;
        const dir = try t.repository(try std.mem.print(&buf, "r{d}", .{index}));
        defer std.testing.allocator.free(dir);
        captures.reach(context, dir, "write_file", &lock);
    }
    try std.testing.expectEqual(@as(usize, max_reached), FakeRecorder.starts.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, max_reached), captures.reached.items.len);
    try std.testing.expect(captures.token() == null);
    _ = captures.end(context, &lock);
    const turn = captures.token();
    try std.testing.expect(turn != null);
    try std.testing.expectEqual(@as(usize, max_reached + 1), FakeRecorder.ends.load(.seq_cst));
    _ = captures.end(context, &lock);
    try std.testing.expectEqual(@as(usize, max_reached + 1), FakeRecorder.ends.load(.seq_cst));
    captures.committed(turn);
    try std.testing.expect(captures.token() == null);
}

test "a steering message after the turn ended begins a new capture turn, and each commit uses the token its end returned" {
    var t: TestSession = undefined;
    try t.init();
    defer t.deinit();
    FakeRecorder.reset(1);
    var lock: std.Io.Mutex = .init;
    var captures: TurnCapture = .{ .recorder = &FakeRecorder.record };
    defer captures.deinit();
    const context = t.context();
    captures.begin(context, true);
    captures.start(context, &lock);
    captures.settle();
    const first = captures.current.?;
    captures.begin(context, false);
    captures.start(context, &lock);
    captures.settle();
    try std.testing.expectEqual(first, captures.current.?);
    try std.testing.expectEqual(@as(usize, 1), FakeRecorder.starts.load(.seq_cst));
    try std.testing.expectEqual(first, captures.end(context, &lock).?);
    try std.testing.expectEqual(first, captures.end(context, &lock).?);
    try std.testing.expectEqual(@as(usize, 1), FakeRecorder.ends.load(.seq_cst));
    captures.begin(context, false);
    captures.start(context, &lock);
    captures.settle();
    const second = captures.current.?;
    try std.testing.expect(second != first);
    try std.testing.expectEqual(@as(usize, 2), FakeRecorder.starts.load(.seq_cst));
    try std.testing.expectEqual(second, captures.end(context, &lock).?);
    captures.committed(first);
    try std.testing.expectEqual(second, captures.current.?);
    try std.testing.expectEqual(second, captures.token().?);
    captures.committed(second);
    try std.testing.expect(captures.token() == null);
    try std.testing.expect(captures.current == null);
}

const SavingRecorder = struct {
    var label: []const u8 = "";

    fn record(context: Context, turn: Session.CaptureTurn, phase: capture_store.Phase, lock: *std.Io.Mutex, trigger_tool: ?[]const u8, skip: ?capture_policy.Reason) void {
        _ = .{ trigger_tool, skip };
        var buf: [64]u8 = undefined;
        const payload = std.mem.print(&buf, "{{\"capture\":\"{s}-{t}\"}}", .{ label, phase }) catch return;
        lock.lockUncancelable(io_mod.getIo());
        defer lock.unlock(io_mod.getIo());
        _ = context.session.saveWorkspaceCapture(turn, payload, switch (phase) {
            .start => .start,
            .end => .end,
        }) catch {};
    }
};

fn committedTurnOf(home: []const u8, id: []const u8, name: []const u8, phase: capture_store.Phase) !usize {
    const path = try std.Io.Dir.path.join(std.testing.allocator, &.{ home, ".fx", "sessions", "v2", id, "log.jsonl" });
    defer std.testing.allocator.free(path);
    const bytes = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, std.testing.allocator, .limited(1 << 20));
    defer std.testing.allocator.free(bytes);
    var needle_buf: [64]u8 = undefined;
    const needle = try std.mem.print(&needle_buf, "\"{s}-{t}\"", .{ name, phase });
    var committed: usize = 0;
    var pending = false;
    var found: usize = 0;
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |line| {
        if (std.mem.find(u8, line, "turn_committed") != null) {
            committed += 1;
            if (pending) found = committed;
            pending = false;
        } else if (std.mem.find(u8, line, "turn_interrupted") != null) {
            pending = false;
        } else if (std.mem.find(u8, line, "workspace_capture") != null and std.mem.find(u8, line, needle) != null) {
            pending = true;
        }
    }
    return found;
}

test "two turns that end before the UI commits the first: each commit writes only its own turn's captures" {
    var t: TestSession = undefined;
    try t.init();
    defer t.deinit();
    var lock: std.Io.Mutex = .init;
    var captures: TurnCapture = .{ .recorder = &SavingRecorder.record };
    defer captures.deinit();
    const context = t.context();
    const language = @import("../shared/types.zig").ConversationLanguage.default();
    const prompts = [_][]const u8{ "A", "B", "C" };
    var tokens: [prompts.len]Session.CaptureTurn = undefined;
    for (prompts, &tokens, 0..) |name, *token, index| {
        captures.begin(context, index == 0);
        try t.session.appendProgress(.{ .text = @constCast(name) }, .{}, .{});
        SavingRecorder.label = name;
        captures.start(context, &lock);
        captures.settle();
        token.* = captures.end(context, &lock).?;
    }
    for (prompts, tokens) |name, token| {
        lock.lockUncancelable(std.testing.io);
        defer lock.unlock(std.testing.io);
        try t.session.commitTurnWithCaptures(.{ .assistant = .{ .user = .{ .text = @constCast(name) }, .assistant = @constCast("ok") } }, language, token);
        captures.committed(token);
    }
    try std.testing.expect(captures.current == null);
    try std.testing.expectEqual(@as(usize, 0), try committedTurnOf(t.home, t.session.id(), "A", .start));
    try std.testing.expectEqual(@as(usize, 0), try committedTurnOf(t.home, t.session.id(), "A", .end));
    try std.testing.expectEqual(@as(usize, 2), try committedTurnOf(t.home, t.session.id(), "B", .start));
    try std.testing.expectEqual(@as(usize, 2), try committedTurnOf(t.home, t.session.id(), "B", .end));
    try std.testing.expectEqual(@as(usize, 3), try committedTurnOf(t.home, t.session.id(), "C", .start));
    try std.testing.expectEqual(@as(usize, 3), try committedTurnOf(t.home, t.session.id(), "C", .end));
}

test "an ordinary prompt after an ended, uncommitted turn keeps that turn's captures for its own commit, and one after an abandoned turn drops them" {
    var t: TestSession = undefined;
    try t.init();
    defer t.deinit();
    var lock: std.Io.Mutex = .init;
    var captures: TurnCapture = .{ .recorder = &SavingRecorder.record };
    defer captures.deinit();
    const context = t.context();
    const language = @import("../shared/types.zig").ConversationLanguage.default();
    SavingRecorder.label = "A";
    captures.begin(context, true);
    try t.session.appendProgress(.{ .text = @constCast("A") }, .{}, .{});
    captures.start(context, &lock);
    captures.settle();
    const a = captures.end(context, &lock).?;
    SavingRecorder.label = "B";
    captures.begin(context, true);
    try t.session.appendProgress(.{ .text = @constCast("B") }, .{}, .{});
    captures.start(context, &lock);
    captures.settle();
    const b = captures.current.?;
    try std.testing.expect(b != a);
    try std.testing.expect(captures.token() == null);
    {
        lock.lockUncancelable(std.testing.io);
        defer lock.unlock(std.testing.io);
        try t.session.commitTurnWithCaptures(.{ .assistant = .{ .user = .{ .text = @constCast("A") }, .assistant = @constCast("ok") } }, language, a);
    }
    captures.committed(a);
    try std.testing.expectEqual(b, captures.current.?);
    SavingRecorder.label = "C";
    captures.begin(context, true);
    try t.session.appendProgress(.{ .text = @constCast("C") }, .{}, .{});
    captures.start(context, &lock);
    captures.settle();
    const c = captures.end(context, &lock).?;
    {
        lock.lockUncancelable(std.testing.io);
        defer lock.unlock(std.testing.io);
        try t.session.commitTurnWithCaptures(.{ .assistant = .{ .user = .{ .text = @constCast("C") }, .assistant = @constCast("ok") } }, language, c);
    }
    captures.committed(c);
    try std.testing.expect(captures.current == null);
    try std.testing.expectEqual(@as(usize, 0), t.session.captures.items.len);
    try std.testing.expectEqual(@as(usize, 1), try committedTurnOf(t.home, t.session.id(), "A", .start));
    try std.testing.expectEqual(@as(usize, 1), try committedTurnOf(t.home, t.session.id(), "A", .end));
    try std.testing.expectEqual(@as(usize, 0), try committedTurnOf(t.home, t.session.id(), "B", .start));
    try std.testing.expectEqual(@as(usize, 0), try committedTurnOf(t.home, t.session.id(), "B", .end));
    try std.testing.expectEqual(@as(usize, 2), try committedTurnOf(t.home, t.session.id(), "C", .start));
    try std.testing.expectEqual(@as(usize, 2), try committedTurnOf(t.home, t.session.id(), "C", .end));
}

test "a session whose folder lies in a private repository records its start and end without capturing" {
    var t: TestSession = undefined;
    try t.init();
    defer t.deinit();
    FakeRecorder.reset(1);
    var lock: std.Io.Mutex = .init;
    var captures: TurnCapture = .{ .recorder = &FakeRecorder.record };
    defer captures.deinit();
    var context = t.context();
    const work_dir = try t.repository("home");
    defer std.testing.allocator.free(work_dir);
    context.home = std.Io.Dir.path.dirname(work_dir).?;
    context.path = work_dir;
    captures.begin(context, true);
    captures.start(context, &lock);
    captures.settle();
    try std.testing.expectEqual(@as(usize, 1), FakeRecorder.skipped.load(.seq_cst));
    captures.reach(context, work_dir, "write_file", &lock);
    try std.testing.expectEqual(@as(usize, 1), FakeRecorder.starts.load(.seq_cst));
    _ = captures.end(context, &lock);
    try std.testing.expectEqual(@as(usize, 2), FakeRecorder.skipped.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 1), FakeRecorder.ends.load(.seq_cst));
    FakeRecorder.reset(1);
    const other_dir = try t.repository("other");
    defer std.testing.allocator.free(other_dir);
    context.path = other_dir;
    captures.begin(context, true);
    captures.start(context, &lock);
    captures.settle();
    _ = captures.end(context, &lock);
    try std.testing.expectEqual(@as(usize, 0), FakeRecorder.skipped.load(.seq_cst));
}

const TestGit = struct {
    arena: Allocator,
    env: *std.process.Environ.Map,

    fn init(arena: Allocator, home: []const u8) !TestGit {
        const env = try arena.create(std.process.Environ.Map);
        env.* = std.process.Environ.Map.init(arena);
        const config = try std.Io.Dir.path.join(arena, &.{ home, ".gitconfig" });
        try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = config, .data = "[init]\n\tdefaultBranch = main\n" });
        try env.put("HOME", home);
        try env.put("GIT_CONFIG_GLOBAL", config);
        try env.put("GIT_CONFIG_NOSYSTEM", "1");
        try env.put("PATH", "/usr/bin:/bin");
        return .{ .arena = arena, .env = env };
    }

    fn runGit(self: TestGit, cwd: []const u8, args: []const []const u8) ![]const u8 {
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(self.arena, &.{ "/usr/bin/git", "-c", "user.name=fx", "-c", "user.email=fx@example.com", "-c", "commit.gpgsign=false" });
        try argv.appendSlice(self.arena, args);
        const result = try std.process.run(self.arena, std.testing.io, .{
            .argv = argv.items,
            .cwd = .{ .path = cwd },
            .environ_map = self.env,
        });
        switch (result.term) {
            .exited => |code| if (code == 0) return std.mem.trimEnd(u8, result.stdout, "\n"),
            else => {},
        }
        std.debug.print("fixture git failed: {s}\n", .{result.stderr});
        return error.FixtureGitFailed;
    }
};

test "a fork copy finished at once skips what it has not begun and leaves no task behind" {
    if (!supported) return error.SkipZigTest;
    var t: TestSession = undefined;
    try t.init();
    defer t.deinit();
    var model = "m".*;
    const fork = try Session.create(std.testing.allocator, &t.store, "/w", .ask, .{
        .preferences = .{ .model = &model, .effort = .auto, .fast_mode = false },
        .language = @import("../shared/types.zig").ConversationLanguage.default(),
        .permission_state = .{},
    });
    defer fork.close();
    const task = ForkCopy.start(t.home, t.session.id(), fork, &.{}) orelse return error.TestUnexpectedResult;
    task.finish();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const profile_root = try profile_paths.rootDir(arena, t.home);
    const stores = try capture_store.listStoreDirs(arena, std.testing.io, try std.Io.Dir.path.join(arena, &.{ profile_root, "captures" }));
    try std.testing.expectEqual(@as(usize, 0), stores.len);
}

test "a fork keeps the source's and a copied subagent's captures, even once the source's are evicted" {
    if (!supported) return error.SkipZigTest;
    var t: TestSession = undefined;
    try t.init();
    defer t.deinit();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const git: TestGit = try .init(arena, t.home);
    const repo = try std.Io.Dir.path.join(arena, &.{ t.home, "repo" });
    try std.Io.Dir.cwd().createDirPath(std.testing.io, repo);
    _ = git.runGit(repo, &.{ "init", "-q" }) catch return error.SkipZigTest;
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = try std.Io.Dir.path.join(arena, &.{ repo, "a.txt" }), .data = "one\n" });
    _ = try git.runGit(repo, &.{ "add", "a.txt" });
    _ = try git.runGit(repo, &.{ "commit", "-q", "-m", "one" });

    const profile_root = try profile_paths.rootDir(arena, t.home);
    const source_child = "1786460757753-child";
    const fork_child = "1786460757754-copy";
    var commits: [2][]const u8 = undefined;
    for ([_][]const u8{ t.session.id(), source_child }, &commits) |id, *commit| {
        const outcome = try capture_store.capture(arena, .{
            .profile_root = profile_root,
            .path = repo,
            .session_id = id,
            .phase = .start,
            .unix_seconds = 1,
            .deadline = .fromNow(std.testing.io, .{ .clock = .awake, .raw = .fromMilliseconds(60_000) }),
            .scan_allocator = std.testing.allocator,
        });
        try std.testing.expectEqual(capture_store.Status.complete, outcome.status);
        commit.* = outcome.commit.?;
    }

    var model = "m".*;
    const fork = try Session.create(std.testing.allocator, &t.store, "/w", .ask, .{
        .preferences = .{ .model = &model, .effort = .auto, .fast_mode = false },
        .language = @import("../shared/types.zig").ConversationLanguage.default(),
        .permission_state = .{},
    });
    defer fork.close();
    try fork.commitTurn(.{ .assistant = .{ .user = .{ .text = @constCast("delegate") }, .assistant = @constCast("ok") } }, @import("../shared/types.zig").ConversationLanguage.default());
    try fork.appendChildLines(&.{.{ .spawned = .{ .child = fork_child, .work_id = "w1" } }});
    const task = ForkCopy.start(t.home, t.session.id(), fork, &.{.{ .id = source_child, .work_id = "w1", .outcome = .ok }}) orelse return error.TestUnexpectedResult;
    var waited: usize = 0;
    while (!task.done() and waited < 60_000) : (waited += 1) io_mod.sleep(std.time.ns_per_ms);
    try std.testing.expect(task.done());
    task.finish();

    const stores = try capture_store.listStoreDirs(arena, std.testing.io, try std.Io.Dir.path.join(arena, &.{ profile_root, "captures" }));
    try std.testing.expectEqual(@as(usize, 1), stores.len);
    const store = try capture_store.storeGitDir(arena, stores[0]);
    const prefix = struct {
        fn of(a: Allocator, id: []const u8) ![]const u8 {
            return a.print("refs/fx/sessions/{s}/", .{try capture_store.sessionKey(a, id)});
        }
    }.of;
    const pairs = [_]struct { []const u8, []const u8, []const u8 }{
        .{ t.session.id(), fork.id(), commits[0] },
        .{ source_child, fork_child, commits[1] },
    };
    for (pairs) |pair| {
        try std.testing.expectEqualStrings(pair[2], try git.runGit(t.home, &.{ "--git-dir", store, "for-each-ref", "--format=%(objectname)", try prefix(arena, pair[1]) }));
    }
    for (pairs) |pair| {
        const refs = try git.runGit(t.home, &.{ "--git-dir", store, "for-each-ref", "--format=%(refname)", try prefix(arena, pair[0]) });
        var lines = std.mem.splitScalar(u8, refs, '\n');
        while (lines.next()) |ref| if (ref.len > 0) {
            _ = try git.runGit(t.home, &.{ "--git-dir", store, "update-ref", "-d", ref });
        };
    }
    _ = try git.runGit(t.home, &.{ "--git-dir", store, "reflog", "expire", "--expire=now", "--all" });
    _ = try git.runGit(t.home, &.{ "--git-dir", store, "gc", "--quiet", "--prune=now" });
    for (pairs) |pair| {
        try std.testing.expectEqualStrings("", try git.runGit(t.home, &.{ "--git-dir", store, "for-each-ref", try prefix(arena, pair[0]) }));
        try std.testing.expectEqualStrings("commit", try git.runGit(t.home, &.{ "--git-dir", store, "cat-file", "-t", pair[2] }));
    }
}

test "retention finds a subagent's captures under a saved session, never as an orphan" {
    var t: TestSession = undefined;
    try t.init();
    defer t.deinit();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try t.session.commitTurn(.{ .assistant = .{ .user = .{ .text = @constCast("delegate") }, .assistant = @constCast("ok") } }, @import("../shared/types.zig").ConversationLanguage.default());
    const child = "1786460757753-child";
    try t.session.appendChildLines(&.{.{ .spawned = .{ .child = child, .work_id = "w1" } }});
    var lookup: SessionLookup = .{ .store = &t.store, .arena = arena };
    const sessions = lookup.view();
    try std.testing.expect(sessions.exists(sessions.ctx, try capture_store.sessionKey(arena, t.session.id())));
    try std.testing.expect(sessions.exists(sessions.ctx, try capture_store.sessionKey(arena, child)));
    try std.testing.expect(!lookup.unknown);
    try std.testing.expect(!sessions.exists(sessions.ctx, try capture_store.sessionKey(arena, "1786460757755-gone")));
}

test "workspace capture maintenance finds a session made after its first catalog listing" {
    var t: TestSession = undefined;
    try t.init();
    defer t.deinit();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var lookup: SessionLookup = .{ .store = &t.store, .arena = arena };
    const sessions = lookup.view();
    try t.session.commitTurn(.{ .assistant = .{ .user = .{ .text = @constCast("first") }, .assistant = @constCast("ok") } }, @import("../shared/types.zig").ConversationLanguage.default());
    try std.testing.expect(!lookup.unknown);
    try std.testing.expect(sessions.exists(sessions.ctx, try capture_store.sessionKey(arena, t.session.id())));

    var model = "m".*;
    const later = try Session.create(std.testing.allocator, &t.store, "/w", .ask, .{
        .preferences = .{ .model = &model, .effort = .auto, .fast_mode = false },
        .language = @import("../shared/types.zig").ConversationLanguage.default(),
        .permission_state = .{},
    });
    defer later.close();
    try later.commitTurn(.{ .assistant = .{ .user = .{ .text = @constCast("later") }, .assistant = @constCast("ok") } }, @import("../shared/types.zig").ConversationLanguage.default());
    try std.testing.expect(sessions.exists(sessions.ctx, try capture_store.sessionKey(arena, later.id())));
    try std.testing.expect(lookup.relisted);
}

const TestMaintenance = struct {
    var runs: std.atomic.Value(usize) = .init(0);
    var release: std.atomic.Value(bool) = .init(false);
    var saw_cancel: std.atomic.Value(bool) = .init(false);

    fn reset() void {
        runs.store(0, .seq_cst);
        release.store(false, .seq_cst);
        saw_cancel.store(false, .seq_cst);
    }

    fn work(arena: Allocator, config: capture_retention.Config) Allocator.Error!capture_retention.Admission {
        _ = runs.fetchAdd(1, .seq_cst);
        var waited: usize = 0;
        while (!release.load(.seq_cst) and waited < 10_000) : (waited += 1) {
            if (config.cancel.?.load(.acquire)) {
                saw_cancel.store(true, .seq_cst);
                return .{ .admit = false, .refusal = .over_budget, .maintained = true };
            }
            io_mod.sleep(std.time.ns_per_ms);
        }
        const filler = try std.Io.Dir.path.join(arena, &.{ config.profile_root, "captures", "filler" });
        std.Io.Dir.deleteFileAbsolute(std.testing.io, filler) catch {};
        return capture_retention.admit(arena, config);
    }

    fn waitFor(comptime done: fn (*Maintenance) bool, maintenance: *Maintenance) bool {
        var waited: usize = 0;
        while (!done(maintenance) and waited < 5000) : (waited += 1) io_mod.sleep(std.time.ns_per_ms);
        return done(maintenance);
    }

    fn entered(_: *Maintenance) bool {
        return runs.load(.seq_cst) > 0;
    }

    fn stopped(maintenance: *Maintenance) bool {
        return !maintenance.running();
    }
};

fn overBudgetProfile(arena: Allocator, home: []const u8) ![]const u8 {
    const profile_root = try profile_paths.rootDir(arena, home);
    const captures = try std.Io.Dir.path.join(arena, &.{ profile_root, "captures" });
    try std.Io.Dir.cwd().createDirPath(std.testing.io, captures);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = try std.Io.Dir.path.join(arena, &.{ captures, "filler" }), .data = &@as([64 * 1024]u8, @splat('x')) });
    return profile_root;
}

test "an over-budget capture is refused at once while one maintenance runs in the background, and admitted once it gets under" {
    if (!supported) return error.SkipZigTest;
    var t: TestSession = undefined;
    try t.init();
    defer t.deinit();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const profile_root = try overBudgetProfile(arena, t.home);
    TestMaintenance.reset();
    var maintenance: Maintenance = .{ .budget = 16 * 1024, .target = 16 * 1024, .work = &TestMaintenance.work };
    defer maintenance.finish(0);
    const request: Admit = .{
        .home = t.home,
        .profile_root = profile_root,
        .session_id = t.session.id(),
        .deadline = .fromNow(std.testing.io, .{ .clock = .awake, .raw = .fromMilliseconds(deadline_ms) }),
    };

    const began = io_mod.milliTimestamp();
    try std.testing.expectEqual(@as(?capture_policy.Reason, .budget), admitCapture(arena, &maintenance, request));
    try std.testing.expect(io_mod.milliTimestamp() - began < 500);
    try std.testing.expect(TestMaintenance.waitFor(TestMaintenance.entered, &maintenance));
    try std.testing.expectEqual(@as(?capture_policy.Reason, .budget), admitCapture(arena, &maintenance, request));
    try std.testing.expectEqual(maintenance.start(t.home, profile_root, "k"), .already_running);
    try std.testing.expectEqual(@as(usize, 1), TestMaintenance.runs.load(.seq_cst));

    TestMaintenance.release.store(true, .seq_cst);
    try std.testing.expect(TestMaintenance.waitFor(TestMaintenance.stopped, &maintenance));
    try std.testing.expectEqual(@as(?capture_policy.Reason, null), admitCapture(arena, &maintenance, request));
    try std.testing.expectEqual(@as(usize, 1), TestMaintenance.runs.load(.seq_cst));
}

test "finishing maintenance at teardown cancels one still running and frees it" {
    if (!supported) return error.SkipZigTest;
    var t: TestSession = undefined;
    try t.init();
    defer t.deinit();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const profile_root = try overBudgetProfile(arena, t.home);
    TestMaintenance.reset();
    var maintenance: Maintenance = .{ .budget = 16 * 1024, .target = 16 * 1024, .work = &TestMaintenance.work };
    try std.testing.expectEqual(Started.started, maintenance.start(t.home, profile_root, try capture_store.sessionKey(arena, t.session.id())));
    try std.testing.expect(TestMaintenance.waitFor(TestMaintenance.entered, &maintenance));
    const began = io_mod.milliTimestamp();
    maintenance.finish(50);
    try std.testing.expect(io_mod.milliTimestamp() - began < 1000);
    try std.testing.expect(TestMaintenance.saw_cancel.load(.seq_cst));
    try std.testing.expect(maintenance.task == null);
    maintenance.finish(exit_grace_ms);
}

test "a maintenance that finishes within the grace is awaited, not cancelled" {
    if (!supported) return error.SkipZigTest;
    var t: TestSession = undefined;
    try t.init();
    defer t.deinit();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const profile_root = try overBudgetProfile(arena, t.home);
    TestMaintenance.reset();
    TestMaintenance.release.store(true, .seq_cst);
    var maintenance: Maintenance = .{ .budget = 16 * 1024, .target = 16 * 1024, .work = &TestMaintenance.work };
    try std.testing.expectEqual(Started.started, maintenance.start(t.home, profile_root, try capture_store.sessionKey(arena, t.session.id())));
    maintenance.finish(exit_grace_ms);
    try std.testing.expect(!TestMaintenance.saw_cancel.load(.seq_cst));
    const usage = try std.Io.Dir.path.join(arena, &.{ profile_root, "captures", "usage" });
    try std.Io.Dir.accessAbsolute(std.testing.io, usage, .{});
}

const SlowCapture = struct {
    var saw_cancel: std.atomic.Value(bool) = .init(false);
    var calls: std.atomic.Value(usize) = .init(0);

    fn capture(arena: Allocator, request: capture_store.Request) Allocator.Error!capture_store.Outcome {
        _ = .{ arena, request };
        _ = calls.fetchAdd(1, .seq_cst);
        std.testing.io.sleep(.fromSeconds(10), .awake) catch |err| switch (err) {
            error.Canceled => {
                saw_cancel.store(true, .seq_cst);
                return .{ .status = .failed, .reason = .io_error };
            },
        };
        return .{ .status = .complete, .commit = "0123456789abcdef0123456789abcdef01234567" };
    }

    fn cancelSoon(flag: *std.atomic.Value(bool)) void {
        io_mod.sleep(50 * std.time.ns_per_ms);
        flag.store(true, .seq_cst);
    }
};

test "a cancel ends a capture in flight, recorded as unavailable with reason cancelled" {
    if (!supported) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    SlowCapture.saw_cancel.store(false, .seq_cst);
    var cancel: std.atomic.Value(bool) = .init(false);
    const thread = try std.Thread.spawn(.{}, SlowCapture.cancelSoon, .{&cancel});
    defer thread.join();
    const began = io_mod.milliTimestamp();
    const outcome = try runCapture(arena_state.allocator(), &cancel, .{
        .profile_root = "/p",
        .path = "/w",
        .session_id = "s",
        .phase = .start,
        .unix_seconds = 1,
        .deadline = .fromNow(std.testing.io, .{ .clock = .awake, .raw = .fromMilliseconds(deadline_ms) }),
        .scan_allocator = std.testing.allocator,
    }, &SlowCapture.capture);
    try std.testing.expect(io_mod.milliTimestamp() - began < 1000);
    try std.testing.expect(SlowCapture.saw_cancel.load(.seq_cst));
    try std.testing.expectEqual(capture_store.Status.unavailable, outcome.status);
    try std.testing.expectEqual(@as(?capture_policy.Reason, .cancelled), outcome.reason);
}

const BriefCapture = struct {
    fn capture(arena: Allocator, request: capture_store.Request) Allocator.Error!capture_store.Outcome {
        _ = .{ arena, request };
        std.testing.io.sleep(.fromMilliseconds(300), .awake) catch |err| switch (err) {
            error.Canceled => return .{ .status = .failed, .reason = .io_error },
        };
        return .{ .status = .complete, .commit = "0123456789abcdef0123456789abcdef01234567" };
    }
};

test "a follow-up sent during a capture leaves it running, and the user's cancel still ends it" {
    if (!supported) return error.SkipZigTest;
    const worker_runtime = @import("../agent/worker_runtime.zig");
    const types = @import("../shared/types.zig");
    const Turn = struct {
        fn followUp(worker: *worker_runtime.WorkerRuntime) void {
            io_mod.sleep(50 * std.time.ns_per_ms);
            const alloc = std.testing.allocator;
            const history = alloc.alloc(types.HistoryTurn, 0) catch return;
            const grants = alloc.alloc(types.PermissionGrant, 0) catch return;
            worker.admitInteractivePrompt(alloc, .{
                .author = .user,
                .prompt = alloc.dupe(u8, "follow-up") catch return,
                .images = &.{},
                .model = alloc.dupe(u8, "model") catch return,
                .api_key = alloc.dupe(u8, "key") catch return,
                .permission_mode = .auto,
                .history = history,
                .grants = grants,
            }) catch return;
        }

        fn cancel(worker: *worker_runtime.WorkerRuntime) void {
            io_mod.sleep(50 * std.time.ns_per_ms);
            worker.requestInteractiveCancel();
        }
    };
    inline for (.{ false, true }) |user_cancels| {
        var worker: worker_runtime.WorkerRuntime = .{};
        defer worker.deinit(std.testing.allocator);
        try std.testing.expect(worker.beginDirectProcessing(41));
        defer worker.finishProcessing();
        var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena_state.deinit();
        const thread = try std.Thread.spawn(.{}, if (user_cancels) Turn.cancel else Turn.followUp, .{&worker});
        const outcome = runCapture(arena_state.allocator(), &worker.turn_cancel_requested, .{
            .profile_root = "/p",
            .path = "/w",
            .session_id = "s",
            .phase = .start,
            .unix_seconds = 1,
            .deadline = .fromNow(std.testing.io, .{ .clock = .awake, .raw = .fromMilliseconds(deadline_ms) }),
            .scan_allocator = std.testing.allocator,
        }, &BriefCapture.capture);
        thread.join();
        const finished = try outcome;
        try std.testing.expect(worker.isCancelRequested());
        if (user_cancels) {
            try std.testing.expectEqual(capture_store.Status.unavailable, finished.status);
            try std.testing.expectEqual(@as(?capture_policy.Reason, .cancelled), finished.reason);
        } else {
            try std.testing.expectEqual(capture_store.Status.complete, finished.status);
            try std.testing.expect(finished.commit != null);
        }
    }
}

test "a capture asked for after the cancel never runs" {
    if (!supported) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    SlowCapture.calls.store(0, .seq_cst);
    var cancel: std.atomic.Value(bool) = .init(true);
    const outcome = try runCapture(arena_state.allocator(), &cancel, .{
        .profile_root = "/p",
        .path = "/w",
        .session_id = "s",
        .phase = .end,
        .unix_seconds = 1,
        .deadline = .fromNow(std.testing.io, .{ .clock = .awake, .raw = .fromMilliseconds(deadline_ms) }),
        .scan_allocator = std.testing.allocator,
    }, &SlowCapture.capture);
    try std.testing.expectEqual(@as(usize, 0), SlowCapture.calls.load(.seq_cst));
    try std.testing.expectEqual(@as(?capture_policy.Reason, .cancelled), outcome.reason);
}

test "a capture begun after the turn's cancel saves cancelled without capturing" {
    if (!supported) return error.SkipZigTest;
    var t: TestSession = undefined;
    try t.init();
    defer t.deinit();
    var cancel: std.atomic.Value(bool) = .init(true);
    var context = t.context();
    context.cancel = &cancel;
    var lock: std.Io.Mutex = .init;
    var captures: TurnCapture = .{};
    defer captures.deinit();
    captures.begin(context, true);
    const turn = captures.current.?;
    record(context, turn, .start, &lock, null, null);
    try std.testing.expectEqual(@as(usize, 1), t.session.captures.items.len);
    const saved = t.session.captures.items[0].data;
    try std.testing.expect(std.mem.find(u8, saved, "\"reason\":\"cancelled\"") != null);
    try std.testing.expect(std.mem.find(u8, saved, "\"status\":\"unavailable\"") != null);
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const captures_dir = try std.Io.Dir.path.join(arena, &.{ try profile_paths.rootDir(arena, t.home), "captures" });
    try std.testing.expect(!capture_store.exists(std.testing.io, captures_dir));
}
