const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const collections = @import("../shared/collections.zig");
const builtin = @import("builtin");
const build_options = @import("build_options");
const io_mod = @import("../shared/io.zig");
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
