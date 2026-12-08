const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const collections = @import("../shared/collections.zig");
const text_utils = @import("../shared/text_utils.zig");
const hooks = @import("../../hooks/hooks.zig");
const loader = @import("loader.zig");
const NativeHost = @import("native.zig").NativeHost;
const io_mod = @import("../shared/io.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const close_latch = @import("../shared/close_latch.zig");
const trust = @import("trust.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const process = @import("process.zig");
const live_groups = @import("live_groups.zig");

pub const Options = struct {
    enabled: bool,
    home: ?[]const u8,
    workspace_root: []const u8,
    builtins: []const hooks.Builtin = &.{},
};

pub const Summary = struct { hooks: usize = 0, pending: usize = 0, problems: usize = 0, disabled: usize = 0 };

pub const SessionInfo = struct {
    session_id: []const u8,
    surface: hooks.Surface,
    cwd: []const u8,
    permission_mode: []const u8,
    trust_required: bool,
};

const SessionEntry = struct {
    info: SessionInfo,
    context: ?[]u8 = null,
    held_notice_key: u64 = 0,
};

pub const Held = struct {
    waiting_hooks: usize = 0,
    waiting_files: []const []const u8 = &.{},
    changed_files: []const []const u8 = &.{},
};

const PendingNote = struct {
    session_id: []u8,
    text: []u8,
};

const InstructionDecision = struct {
    session_id: []u8,
    path: []u8,
    stamp: u64,
    allow: bool,
};

const Shared = struct { snapshot: loader.Snapshot, refs: u32 = 0 };

const max_pending_notes: usize = 64;

const max_instruction_decisions: usize = 512;

const max_detached_runs: usize = 8;

const session_end_exit_budget_ms: i64 = 1500;

pub const Runtime = struct {
    alloc: std.mem.Allocator,
    enabled: bool,
    home: ?[]u8,
    workspace_root: []u8,
    builtins: []const hooks.Builtin,
    native: NativeHost = .{},
    mutex: std.Io.Mutex = .init,
    log_mutex: std.Io.Mutex = .init,
    current: ?*Shared = null,
    dirty: bool = true,
    sessions: collections.List(SessionEntry) = .empty,
    process_held_notice_key: u64 = 0,
    pending_notes: collections.List(PendingNote) = .empty,
    instruction_decisions: collections.List(InstructionDecision) = .empty,
    detached_running: usize = 0,
    detached_group: std.Io.Group = .init,
    exiting: std.atomic.Value(bool) = .init(false),
    exit_deadline_ms: std.atomic.Value(i64) = .init(0),

    pub fn init(alloc: std.mem.Allocator, options: Options) std.mem.Allocator.Error!Runtime {
        const workspace_root = try alloc.dupe(u8, options.workspace_root);
        errdefer alloc.free(workspace_root);
        const home = if (options.home) |path| try alloc.dupe(u8, path) else null;
        return .{
            .alloc = alloc,
            .enabled = options.enabled,
            .home = home,
            .workspace_root = workspace_root,
            .builtins = options.builtins,
            .native = .{ .owner = live_groups.newOwner() },
        };
    }

    fn exitDeadline(self: *Runtime, reason: []const u8) ?i64 {
        if (!std.mem.eql(u8, reason, "exit")) return null;
        const proposed = awakeMs() + session_end_exit_budget_ms;
        if (self.exit_deadline_ms.cmpxchgStrong(0, proposed, .acq_rel, .acquire)) |set| return set;
        return proposed;
    }

    pub fn deinit(self: *Runtime) void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        self.exiting.store(true, .release);
        self.mutex.unlock(io);
        self.waitDetached();
        self.endOpenSessions();
        live_groups.killOwned(self.native.owner);
        self.freePendingNotes();
        self.freeInstructionDecisions();
        if (self.current) |shared| {
            std.debug.assert(shared.refs == 0);
            shared.snapshot.deinit(self.alloc);
            self.alloc.destroy(shared);
        }
        if (self.home) |path| self.alloc.free(path);
        self.alloc.free(self.workspace_root);
        self.* = undefined;
    }

    pub fn refresh(self: *Runtime) void {
        if (!self.enabled) return;
        const io = io_mod.getIo();

        var dirty = false;
        var current: ?*Shared = null;
        self.mutex.lockUncancelable(io);
        dirty = self.dirty;
        current = self.current;
        if (current) |shared| shared.refs += 1;
        self.mutex.unlock(io);

        var need = false;
        if (current) |shared| {
            need = dirty or loader.changed(&shared.snapshot);
            self.release(shared);
        } else {
            need = true;
        }
        if (!need) return;

        var home_copy: ?[]u8 = null;
        var root_copy: ?[]u8 = null;
        self.mutex.lockUncancelable(io);
        copyPaths(self.alloc, self.home, self.workspace_root, &home_copy, &root_copy) catch {
            self.mutex.unlock(io);
            debug_trace.logf("hooks", "could not reload hook files: out of memory; keeping the last ones", .{});
            return;
        };
        self.mutex.unlock(io);
        defer if (home_copy) |text| self.alloc.free(text);
        defer if (root_copy) |text| self.alloc.free(text);

        var snapshot = loader.load(self.alloc, .{
            .home = home_copy,
            .workspace_root = root_copy.?,
        }) catch {
            debug_trace.logf("hooks", "could not reload hook files: out of memory; keeping the last ones", .{});
            return;
        };

        var dropped = false;
        var out_of_memory = false;
        var old: ?*Shared = null;
        var free_old = false;
        self.mutex.lockUncancelable(io);
        if (!std.mem.eql(u8, self.workspace_root, root_copy.?)) {
            dropped = true;
        } else if (self.alloc.create(Shared)) |shared| {
            shared.* = .{ .snapshot = snapshot };
            old = self.current;
            self.current = shared;
            self.dirty = false;
            free_old = if (old) |value| value.refs == 0 else false;
        } else |_| {
            out_of_memory = true;
        }
        self.mutex.unlock(io);

        if (dropped) {
            snapshot.deinit(self.alloc);
            return;
        }
        if (out_of_memory) {
            snapshot.deinit(self.alloc);
            debug_trace.logf("hooks", "could not reload hook files: out of memory; keeping the last ones", .{});
            return;
        }
        if (free_old) {
            const finished = old.?;
            finished.snapshot.deinit(self.alloc);
            self.alloc.destroy(finished);
        }
    }

    pub fn setWorkspace(self: *Runtime, workspace_root: []const u8) std.mem.Allocator.Error!void {
        const copy = try self.alloc.dupe(u8, workspace_root);
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        const old = self.workspace_root;
        self.workspace_root = copy;
        self.dirty = true;
        self.mutex.unlock(io);
        self.alloc.free(old);
    }

    pub fn wants(self: *Runtime, name: hooks.EventName, match_value: ?[]const u8, trust_required: bool) bool {
        if (!self.enabled) return builtinWants(self.builtins, name);

        const shared = self.acquire() orelse return builtinWants(self.builtins, name);
        defer self.release(shared);

        const runnable = shared.snapshot.runnable(self.alloc, trust_required) catch {
            debug_trace.logf("hooks", "could not list runnable hooks: out of memory", .{});
            return true;
        };
        defer self.alloc.free(runnable);

        var engine = hooks.Engine{ .host = self.native.host(), .builtins = self.builtins };
        return engine.wants(runnable, name, match_value);
    }

    pub fn hasTrustedMatch(self: *Runtime, name: hooks.EventName, match_value: ?[]const u8) std.mem.Allocator.Error!bool {
        if (!self.enabled) return false;
        const shared = self.acquire() orelse return false;
        defer self.release(shared);
        const trusted = try shared.snapshot.runnable(self.alloc, true);
        defer self.alloc.free(trusted);
        return hooks.Engine.countMatching(trusted, name, match_value) > 0;
    }

    pub fn countWaiting(self: *Runtime, name: hooks.EventName, match_value: ?[]const u8) std.mem.Allocator.Error!usize {
        const shared = if (self.enabled) self.acquire() else null;
        defer if (shared) |value| self.release(value);
        const value = shared orelse return 0;

        const all = try value.snapshot.runnable(self.alloc, false);
        defer self.alloc.free(all);
        const trusted = try value.snapshot.runnable(self.alloc, true);
        defer self.alloc.free(trusted);
        return hooks.Engine.countMatching(all, name, match_value) - hooks.Engine.countMatching(trusted, name, match_value);
    }

    pub fn dispatch(
        self: *Runtime,
        alloc: std.mem.Allocator,
        ev: hooks.Event,
        trust_required: bool,
        cancel: ?*const std.atomic.Value(bool),
    ) std.mem.Allocator.Error!?hooks.Outcome {
        return self.dispatchOn(alloc, ev, trust_required, cancel, self.native.host());
    }

    fn dispatchOn(
        self: *Runtime,
        alloc: std.mem.Allocator,
        ev: hooks.Event,
        trust_required: bool,
        cancel: ?*const std.atomic.Value(bool),
        host: hooks.Host,
    ) std.mem.Allocator.Error!?hooks.Outcome {
        close_latch.holdWhileClosing("hook");
        const shared = if (self.enabled) self.acquire() else null;
        defer if (shared) |value| self.release(value);

        var runnable: []*const hooks.config.Hook = &.{};
        var allocated = false;
        if (shared) |value| {
            runnable = try value.snapshot.runnable(alloc, trust_required);
            allocated = true;
        }
        defer if (allocated) alloc.free(runnable);

        var gate = TrustGate{
            .inner = host,
            .snapshot = if (shared) |value| &value.snapshot else null,
            .trust_required = trust_required,
        };
        var engine = hooks.Engine{ .host = gate.host(), .builtins = self.builtins };
        if (!engine.wants(runnable, ev.name, ev.match_value)) return null;
        const outcome = try engine.run(alloc, runnable, ev, cancel);
        if (outcome.ran > 0 or outcome.changed > 0) self.logRun(ev, &outcome);
        return outcome;
    }

    fn logRun(self: *Runtime, ev: hooks.Event, outcome: *const hooks.Outcome) void {
        const home = self.home orelse {
            debug_trace.logf("hooks", "dropped hook run log line: no home directory", .{});
            return;
        };
        const line = runLogLine(self.alloc, ev, outcome) catch |err| {
            debug_trace.logf("hooks", "dropped hook run log line: {s}", .{@errorName(err)});
            return;
        };
        defer self.alloc.free(line);

        const io = io_mod.getIo();
        self.log_mutex.lockUncancelable(io);
        defer self.log_mutex.unlock(io);
        appendRunLog(self.alloc, home, line) catch |err| {
            if (err == error.TrustFileBusy) {
                debug_trace.logf("hooks", "dropped kind=run log line bytes={d} reason=busy", .{line.len});
                return;
            }
            if (err == error.DurablePathUnsafe) {
                debug_trace.logf("hooks", "dropped kind=run log line bytes={d} reason=not a regular file", .{line.len});
                return;
            }
            debug_trace.logf("hooks", "dropped hook run log line: {s}", .{@errorName(err)});
        };
    }

    pub fn dispatchDetached(self: *Runtime, ev: hooks.Event, trust_required: bool) void {
        if (!self.wants(ev.name, ev.match_value, trust_required)) return;
        const label = ev.name.fileName();

        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.exiting.load(.acquire)) {
            debug_trace.logf("hooks", "dropped background {s} hooks: the runtime is exiting", .{label});
            return;
        }
        if (self.detached_running >= max_detached_runs) {
            debug_trace.logf("hooks", "dropped kind=background hook run event={s} bytes={d} reason=too many running", .{ label, eventBytes(ev) });
            return;
        }

        const job = self.alloc.create(DetachedJob) catch {
            debug_trace.logf("hooks", "dropped background {s} hooks: out of memory", .{label});
            return;
        };
        job.arena = std.heap.ArenaAllocator.init(self.alloc);
        job.event = copyEvent(job.arena.allocator(), ev) catch {
            job.arena.deinit();
            self.alloc.destroy(job);
            debug_trace.logf("hooks", "dropped background {s} hooks: out of memory", .{label});
            return;
        };
        job.trust_required = trust_required;

        self.detached_running += 1;
        self.detached_group.concurrent(io, detachedMain, .{ self, job }) catch |err| {
            self.detached_running -= 1;
            job.arena.deinit();
            self.alloc.destroy(job);
            debug_trace.logf("hooks", "dropped background {s} hooks: {s}", .{ label, @errorName(err) });
            return;
        };
    }

    pub fn waitDetached(self: *Runtime) void {
        self.detached_group.await(io_mod.getIo()) catch {};
    }

    pub fn queueSessionNote(self: *Runtime, session_id: []const u8, note: []const u8) std.mem.Allocator.Error!void {
        const cut = hooks.limits.cutChars(note, hooks.limits.text_chars);
        if (cut.was_cut) debug_trace.logf("hooks", "note for {s} cut to {d} characters", .{ session_id, hooks.limits.text_chars });
        const owned_id = try self.alloc.dupe(u8, session_id);
        errdefer self.alloc.free(owned_id);
        const owned_text = try self.alloc.dupe(u8, cut.text);
        errdefer self.alloc.free(owned_text);

        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.pending_notes.items.len >= max_pending_notes) {
            self.alloc.free(owned_id);
            self.alloc.free(owned_text);
            debug_trace.logf("hooks", "dropped kind=queued hook note bytes={d} reason=queue full", .{note.len});
            return;
        }
        try self.pending_notes.append(self.alloc, .{ .session_id = owned_id, .text = owned_text });
    }

    pub fn takeSessionNotes(self: *Runtime, alloc: std.mem.Allocator, session_id: []const u8) std.mem.Allocator.Error!?[]u8 {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);

        var joined: std.ArrayList(u8) = .empty;
        errdefer joined.deinit(alloc);
        var found = false;
        for (self.pending_notes.items) |note| {
            if (!std.mem.eql(u8, note.session_id, session_id)) continue;
            if (found) try joined.appendSlice(alloc, "\n\n");
            try joined.appendSlice(alloc, note.text);
            found = true;
        }
        if (!found) {
            joined.deinit(alloc);
            return null;
        }
        const text = try joined.toOwnedSlice(alloc);
        _ = self.removeSessionNotesLocked(session_id);
        return text;
    }

    pub fn instructionDecision(self: *Runtime, session_id: []const u8, path: []const u8, stamp: u64) ?bool {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        for (self.instruction_decisions.items) |decision| {
            if (!std.mem.eql(u8, decision.session_id, session_id)) continue;
            if (!std.mem.eql(u8, decision.path, path)) continue;
            return if (decision.stamp == stamp) decision.allow else null;
        }
        return null;
    }

    pub fn rememberInstructionDecision(self: *Runtime, session_id: []const u8, path: []const u8, stamp: u64, allow: bool) std.mem.Allocator.Error!void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        for (self.instruction_decisions.items) |*decision| {
            if (!std.mem.eql(u8, decision.session_id, session_id)) continue;
            if (!std.mem.eql(u8, decision.path, path)) continue;
            decision.stamp = stamp;
            decision.allow = allow;
            return;
        }
        const owned_session = try self.alloc.dupe(u8, session_id);
        errdefer self.alloc.free(owned_session);
        const owned_path = try self.alloc.dupe(u8, path);
        errdefer self.alloc.free(owned_path);
        try self.instruction_decisions.append(self.alloc, .{
            .session_id = owned_session,
            .path = owned_path,
            .stamp = stamp,
            .allow = allow,
        });
        if (self.instruction_decisions.items.len > max_instruction_decisions) {
            const oldest = self.instruction_decisions.orderedRemove(0);
            debug_trace.logf("hooks", "dropped kind=instruction answer bytes={d} reason=cache full", .{oldest.path.len});
            freeInstructionDecision(self.alloc, oldest);
        }
    }

    fn removeSessionNotesLocked(self: *Runtime, session_id: []const u8) usize {
        var removed: usize = 0;
        var index: usize = 0;
        while (index < self.pending_notes.items.len) {
            if (std.mem.eql(u8, self.pending_notes.items[index].session_id, session_id)) {
                freePendingNote(self.alloc, self.pending_notes.orderedRemove(index));
                removed += 1;
            } else {
                index += 1;
            }
        }
        return removed;
    }

    fn removeInstructionDecisionsLocked(self: *Runtime, session_id: []const u8) usize {
        var removed: usize = 0;
        var index: usize = 0;
        while (index < self.instruction_decisions.items.len) {
            if (std.mem.eql(u8, self.instruction_decisions.items[index].session_id, session_id)) {
                freeInstructionDecision(self.alloc, self.instruction_decisions.orderedRemove(index));
                removed += 1;
            } else {
                index += 1;
            }
        }
        return removed;
    }

    fn dropSessionStateLocked(self: *Runtime, session_id: []const u8) void {
        const notes = self.removeSessionNotesLocked(session_id);
        const decisions = self.removeInstructionDecisionsLocked(session_id);
        if (notes + decisions > 0) {
            debug_trace.logf("hooks", "ended session dropped {d} queued notes and {d} instruction answers", .{ notes, decisions });
        }
    }

    fn freeInstructionDecisions(self: *Runtime) void {
        for (self.instruction_decisions.items) |decision| freeInstructionDecision(self.alloc, decision);
        self.instruction_decisions.deinit(self.alloc);
    }

    fn freePendingNotes(self: *Runtime) void {
        for (self.pending_notes.items) |note| freePendingNote(self.alloc, note);
        self.pending_notes.deinit(self.alloc);
    }

    pub fn heldHooks(self: *Runtime, arena: std.mem.Allocator) std.mem.Allocator.Error!Held {
        if (!self.enabled) return .{};
        const shared = self.acquire() orelse return .{};
        defer self.release(shared);
        const snapshot = &shared.snapshot;
        if (snapshot.trust_refused) return .{};
        var held: Held = .{ .waiting_hooks = snapshot.countInState(.waits_for_trust) };
        var waiting: collections.List([]const u8) = .empty;
        var changed_files: collections.List([]const u8) = .empty;
        for (snapshot.hooks, 0..) |_, index| {
            if (snapshot.disabled[index]) continue;
            const list = switch (snapshot.stateOf(index)) {
                .runs => continue,
                .waits_for_trust => &waiting,
                .changed => &changed_files,
            };
            const shown = try loader.shownName(arena, snapshot.sources[index], snapshot.workspace_root);
            if (!containsText(list.items, shown)) try list.append(arena, shown);
        }
        held.waiting_files = waiting.items;
        held.changed_files = changed_files.items;
        return held;
    }

    pub fn heldNoticeDue(self: *Runtime, session_id: []const u8, key: u64) bool {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const told: *u64 = if (session_id.len == 0) &self.process_held_notice_key else blk: {
            const index = self.sessionIndexLocked(session_id) orelse return false;
            break :blk &self.sessions.items[index].held_notice_key;
        };
        const was = told.*;
        told.* = key;
        return key != 0 and key != was;
    }

    pub fn summary(self: *Runtime) Summary {
        if (!self.enabled) return .{};
        const shared = self.acquire() orelse return .{};
        defer self.release(shared);
        return .{
            .hooks = shared.snapshot.hooks.len,
            .pending = shared.snapshot.countInState(.waits_for_trust),
            .problems = shared.snapshot.problems.len,
            .disabled = shared.snapshot.disabledCount(),
        };
    }

    pub fn beginSession(self: *Runtime, info: SessionInfo) std.mem.Allocator.Error!bool {
        const entry = try copySession(self.alloc, info);
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        if (self.sessionIndexLocked(info.session_id) != null) {
            self.mutex.unlock(io);
            freeSession(self.alloc, entry);
            return false;
        }
        self.sessions.append(self.alloc, entry) catch |err| {
            self.mutex.unlock(io);
            freeSession(self.alloc, entry);
            return err;
        };
        self.mutex.unlock(io);
        return true;
    }

    pub fn setSessionContext(self: *Runtime, session_id: []const u8, context: []const u8) std.mem.Allocator.Error!void {
        const cut = hooks.limits.cutChars(context, hooks.limits.text_chars);
        if (cut.was_cut) debug_trace.logf("hooks", "session context for {s} cut to {d} characters", .{ session_id, hooks.limits.text_chars });
        const copy = try self.alloc.dupe(u8, cut.text);
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        const index = self.sessionIndexLocked(session_id) orelse {
            self.mutex.unlock(io);
            self.alloc.free(copy);
            debug_trace.logf("hooks", "dropped session context: {s} did not start in this process", .{session_id});
            return;
        };
        const old = self.sessions.items[index].context;
        self.sessions.items[index].context = copy;
        self.mutex.unlock(io);
        if (old) |text| self.alloc.free(text);
    }

    pub fn sessionContext(self: *Runtime, alloc: std.mem.Allocator, session_id: []const u8) std.mem.Allocator.Error!?[]u8 {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const index = self.sessionIndexLocked(session_id) orelse return null;
        const text = self.sessions.items[index].context orelse return null;
        return try alloc.dupe(u8, text);
    }

    pub fn endSession(self: *Runtime, session_id: []const u8, reason: []const u8) void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        const index = self.sessionIndexLocked(session_id) orelse {
            self.mutex.unlock(io);
            return;
        };
        const entry = self.sessions.swapRemove(index);
        self.dropSessionStateLocked(session_id);
        const project_dir = self.alloc.dupe(u8, self.workspace_root);
        self.mutex.unlock(io);
        defer if (project_dir) |text| self.alloc.free(text) else |_| {};
        self.finishSession(entry, project_dir, reason, self.exitDeadline(reason));
    }

    fn endOpenSessions(self: *Runtime) void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        var open = self.sessions;
        self.sessions = .empty;
        const project_dir = self.alloc.dupe(u8, self.workspace_root);
        self.mutex.unlock(io);
        defer if (project_dir) |text| self.alloc.free(text) else |_| {};
        defer open.deinit(self.alloc);
        const deadline = self.exitDeadline("exit");
        for (open.items) |entry| self.finishSession(entry, project_dir, "exit", deadline);
    }

    fn finishSession(self: *Runtime, entry: SessionEntry, project_dir: std.mem.Allocator.Error![]u8, reason: []const u8, deadline: ?i64) void {
        defer freeSession(self.alloc, entry);
        if (entry.info.surface == .subagent) return;
        if (!self.enabled) return;
        const project = project_dir catch |err| {
            debug_trace.logf("hooks", "dropped SessionEnd hooks for {s}: {s}", .{ entry.info.session_id, @errorName(err) });
            return;
        };
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const fields = [_]hooks.Field{.{ .key = "reason", .value = .{ .string = reason } }};
        const event = hooks.Event{
            .name = .session_end,
            .scope = .{
                .surface = entry.info.surface,
                .session_id = entry.info.session_id,
                .cwd = entry.info.cwd,
                .project_dir = project,
                .permission_mode = entry.info.permission_mode,
            },
            .match_value = reason,
            .fields = &fields,
        };
        if (deadline == null) {
            self.dispatchDetached(event, entry.info.trust_required);
            return;
        }
        var budget = ExitBudget{ .inner = self.native.host(), .deadline_ms = deadline.? };
        const outcome = self.dispatchOn(arena.allocator(), event, entry.info.trust_required, null, budget.host()) catch |err| {
            debug_trace.logf("hooks", "dropped SessionEnd hooks for {s}: {s}", .{ entry.info.session_id, @errorName(err) });
            return;
        };
        if (outcome) |value| {
            for (value.notices) |notice| debug_trace.logf("hooks", "SessionEnd notice for {s}: kind={s} bytes={d}", .{ entry.info.session_id, @tagName(notice.kind), notice.text.len });
        }
    }

    fn sessionIndexLocked(self: *const Runtime, session_id: []const u8) ?usize {
        for (self.sessions.items, 0..) |entry, index| {
            if (std.mem.eql(u8, entry.info.session_id, session_id)) return index;
        }
        return null;
    }

    fn acquire(self: *Runtime) ?*Shared {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const shared = self.current orelse return null;
        shared.refs += 1;
        return shared;
    }

    fn release(self: *Runtime, shared: *Shared) void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        shared.refs -= 1;
        const free_now = shared.refs == 0 and shared != self.current;
        self.mutex.unlock(io);
        if (free_now) {
            shared.snapshot.deinit(self.alloc);
            self.alloc.destroy(shared);
        }
    }
};

const DetachedJob = struct {
    arena: std.heap.ArenaAllocator,
    event: hooks.Event,
    trust_required: bool,
};

const run_log_max_bytes: u64 = 1024 * 1024;
const run_log_name = "hooks.jsonl";
const run_log_lock_wait_ms: u32 = 0;
const run_log_old_name = "hooks.jsonl.1";
const run_log_reason_chars: usize = 200;

pub fn logPath(alloc: std.mem.Allocator, home: []const u8) ![]u8 {
    const dir = try profile_paths.logsDir(alloc, home);
    defer alloc.free(dir);
    return std.Io.Dir.path.join(alloc, &.{ dir, run_log_name });
}

pub fn oldLogPath(alloc: std.mem.Allocator, home: []const u8) ![]u8 {
    const dir = try profile_paths.logsDir(alloc, home);
    defer alloc.free(dir);
    return std.Io.Dir.path.join(alloc, &.{ dir, run_log_old_name });
}

fn runLogLine(alloc: std.mem.Allocator, ev: hooks.Event, outcome: *const hooks.Outcome) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    const w = &out.writer;
    try fmt_rt.print(w, "{{\"time_ms\":{d},\"event\":", .{io_mod.milliTimestamp()});
    try text_utils.writeJsonCompact(ev.name.fileName(), w);
    try w.writeAll(",\"match\":");
    try writeOptionalJsonText(w, ev.match_value);
    try fmt_rt.print(w, ",\"surface\":\"{s}\",\"session_id\":", .{@tagName(ev.scope.surface)});
    try writeOptionalJsonText(w, ev.scope.session_id);
    const decided = !outcome.cancelled;
    const decision: []const u8 = if (decided) outcome.decisionName() else "cancelled";
    const decider: ?[]const u8 = if (decided) outcome.decided_by else null;
    const reason: ?[]const u8 = if (decided) outcome.reason else null;
    try fmt_rt.print(w, ",\"ran\":{d},\"decision\":\"{s}\",\"decided_by\":", .{ outcome.ran, decision });
    try writeOptionalJsonText(w, decider);
    try w.writeAll(",\"reason\":");
    if (reason) |text| {
        try text_utils.writeJsonCompact(hooks.limits.cutChars(text, run_log_reason_chars).text, w);
    } else {
        try w.writeAll("null");
    }
    try w.writeAll(",\"changed\":[");
    var first_changed = true;
    for (outcome.notices) |notice| {
        if (notice.kind != .changed) continue;
        if (!first_changed) try w.writeAll(",");
        first_changed = false;
        try text_utils.writeJsonCompact(notice.hook_id, w);
    }
    try fmt_rt.print(w, "],\"notices\":{d}}}\n", .{outcome.notices.len});
    return try out.toOwnedSlice();
}

fn writeOptionalJsonText(writer: *std.Io.Writer, text: ?[]const u8) !void {
    if (text) |value| {
        try text_utils.writeJsonCompact(value, writer);
    } else {
        try writer.writeAll("null");
    }
}

fn appendRunLog(alloc: std.mem.Allocator, home: []const u8, line: []const u8) !void {
    const io = io_mod.getIo();
    const dir = try profile_paths.logsDir(alloc, home);
    defer alloc.free(dir);
    try io_mod.makeDirRecursive(dir);
    const log_path = try std.Io.Dir.path.join(alloc, &.{ dir, run_log_name });
    defer alloc.free(log_path);

    const lock = try trust.lockWriters(alloc, log_path, run_log_lock_wait_ms);
    defer lock.release();

    if (runLogTooLarge(io, log_path)) {
        const old_path = try std.Io.Dir.path.join(alloc, &.{ dir, run_log_old_name });
        defer alloc.free(old_path);
        try std.Io.Dir.renameAbsolute(log_path, old_path, io);
    }
    var file = try io_mod.openRegularFileForAppendAbsolute(log_path, .follow);
    defer file.close(io);
    _ = std.c.lseek(file.handle, 0, std.posix.SEEK.END);
    try file.writeStreamingAll(io, line);
}

fn runLogTooLarge(io: std.Io, path: []const u8) bool {
    const stat = std.Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return stat.size > run_log_max_bytes;
}

fn eventBytes(ev: hooks.Event) usize {
    var total: usize = if (ev.match_value) |value| value.len else 0;
    for (ev.fields) |field| {
        total += field.key.len;
        total += switch (field.value) {
            .string, .json => |text| text.len,
            else => 0,
        };
    }
    return total;
}

const ExitBudget = struct {
    inner: hooks.Host,
    deadline_ms: i64,

    fn host(self: *ExitBudget) hooks.Host {
        return .{ .ctx = self, .run_process = runProcess, .now_ms = nowMs, .trace = trace };
    }

    fn runProcess(
        ctx: *anyopaque,
        alloc: std.mem.Allocator,
        request: hooks.host.ProcessRequest,
    ) std.mem.Allocator.Error!hooks.host.ProcessResult {
        const self: *ExitBudget = @ptrCast(@alignCast(ctx));
        const left_ms = self.deadline_ms - awakeMs();
        if (left_ms <= 0) {
            debug_trace.logf("hooks", "dropped kind=session end hook bytes={d} reason=exit budget spent", .{process.argvBytes(request.argv)});
            return .timed_out;
        }
        var capped = request;
        capped.timeout_ms = @intCast(@min(left_ms, request.timeout_ms));
        return self.inner.run_process(self.inner.ctx, alloc, capped);
    }

    fn nowMs(ctx: *anyopaque) u64 {
        const self: *ExitBudget = @ptrCast(@alignCast(ctx));
        return self.inner.now_ms(self.inner.ctx);
    }

    fn trace(ctx: *anyopaque, line: []const u8) void {
        const self: *ExitBudget = @ptrCast(@alignCast(ctx));
        self.inner.trace(self.inner.ctx, line);
    }
};

const TrustGate = struct {
    inner: hooks.Host,
    snapshot: ?*const loader.Snapshot,
    trust_required: bool,

    fn host(self: *TrustGate) hooks.Host {
        return .{
            .ctx = self,
            .run_process = runProcess,
            .now_ms = nowMs,
            .trace = trace,
            .hook_gate = if (self.snapshot != null and self.trust_required) &hookGate else null,
        };
    }

    fn runProcess(
        ctx: *anyopaque,
        alloc: std.mem.Allocator,
        request: hooks.host.ProcessRequest,
    ) std.mem.Allocator.Error!hooks.host.ProcessResult {
        const self: *TrustGate = @ptrCast(@alignCast(ctx));
        return self.inner.run_process(self.inner.ctx, alloc, request);
    }

    fn nowMs(ctx: *anyopaque) u64 {
        const self: *TrustGate = @ptrCast(@alignCast(ctx));
        return self.inner.now_ms(self.inner.ctx);
    }

    fn trace(ctx: *anyopaque, line: []const u8) void {
        const self: *TrustGate = @ptrCast(@alignCast(ctx));
        self.inner.trace(self.inner.ctx, line);
    }

    fn hookGate(ctx: *anyopaque, alloc: std.mem.Allocator, hook: *const hooks.config.Hook) std.mem.Allocator.Error!hooks.host.Gate {
        const self: *TrustGate = @ptrCast(@alignCast(ctx));
        return gateNow(alloc, self.snapshot.?, hook);
    }
};

fn gateNow(alloc: std.mem.Allocator, snapshot: *const loader.Snapshot, hook: *const hooks.config.Hook) std.mem.Allocator.Error!hooks.host.Gate {
    const index = for (snapshot.hooks, 0..) |candidate, position| {
        if (candidate == hook) break position;
    } else return .waits;
    return switch (try loader.stateNow(alloc, snapshot, snapshot.hook_file_of[index])) {
        .runs => .run,
        .waits_for_trust => .waits,
        .changed => .changed,
    };
}

fn containsText(items: []const []const u8, wanted: []const u8) bool {
    for (items) |item| {
        if (std.mem.eql(u8, item, wanted)) return true;
    }
    return false;
}

fn awakeMs() i64 {
    return std.Io.Clock.awake.now(io_mod.getIo()).toMilliseconds();
}

fn detachedMain(self: *Runtime, job: *DetachedJob) void {
    const io = io_mod.getIo();
    const label = job.event.name.fileName();
    defer {
        job.arena.deinit();
        self.alloc.destroy(job);
        self.mutex.lockUncancelable(io);
        self.detached_running -= 1;
        self.mutex.unlock(io);
    }

    var run_arena = std.heap.ArenaAllocator.init(self.alloc);
    defer run_arena.deinit();
    const maybe_outcome = self.dispatch(run_arena.allocator(), job.event, job.trust_required, &self.exiting) catch |err| {
        debug_trace.logf("hooks", "dropped background {s} hooks: {s}", .{ label, @errorName(err) });
        return;
    };
    const outcome = maybe_outcome orelse return;
    for (outcome.notices) |notice| debug_trace.logf("hooks", "{s} notice: kind={s} bytes={d}", .{ label, @tagName(notice.kind), notice.text.len });
}

fn copyEvent(alloc: std.mem.Allocator, ev: hooks.Event) std.mem.Allocator.Error!hooks.Event {
    const fields = try alloc.alloc(hooks.Field, ev.fields.len);
    for (ev.fields, fields) |source, *target| {
        target.* = .{ .key = try alloc.dupe(u8, source.key), .value = try copyValue(alloc, source.value) };
    }
    return .{
        .name = ev.name,
        .scope = .{
            .surface = ev.scope.surface,
            .session_id = try dupeOptional(alloc, ev.scope.session_id),
            .turn_id = ev.scope.turn_id,
            .subagent_id = ev.scope.subagent_id,
            .cwd = try alloc.dupe(u8, ev.scope.cwd),
            .project_dir = try alloc.dupe(u8, ev.scope.project_dir),
            .permission_mode = try alloc.dupe(u8, ev.scope.permission_mode),
            .transcript_path = try dupeOptional(alloc, ev.scope.transcript_path),
        },
        .match_value = try dupeOptional(alloc, ev.match_value),
        .fields = fields,
    };
}

fn copyValue(alloc: std.mem.Allocator, value: hooks.Value) std.mem.Allocator.Error!hooks.Value {
    return switch (value) {
        .string => |text| .{ .string = try alloc.dupe(u8, text) },
        .json => |text| .{ .json = try alloc.dupe(u8, text) },
        .boolean, .integer, .null_value => value,
    };
}

fn dupeOptional(alloc: std.mem.Allocator, text: ?[]const u8) std.mem.Allocator.Error!?[]u8 {
    const value = text orelse return null;
    return try alloc.dupe(u8, value);
}

fn copySession(alloc: std.mem.Allocator, info: SessionInfo) std.mem.Allocator.Error!SessionEntry {
    const session_id = try alloc.dupe(u8, info.session_id);
    errdefer alloc.free(session_id);
    const cwd = try alloc.dupe(u8, info.cwd);
    errdefer alloc.free(cwd);
    const permission_mode = try alloc.dupe(u8, info.permission_mode);
    errdefer alloc.free(permission_mode);
    return .{ .info = .{
        .session_id = session_id,
        .surface = info.surface,
        .cwd = cwd,
        .permission_mode = permission_mode,
        .trust_required = info.trust_required,
    } };
}

fn freeInstructionDecision(alloc: std.mem.Allocator, decision: InstructionDecision) void {
    alloc.free(decision.session_id);
    alloc.free(decision.path);
}

fn freePendingNote(alloc: std.mem.Allocator, note: PendingNote) void {
    alloc.free(note.session_id);
    alloc.free(note.text);
}

fn freeSession(alloc: std.mem.Allocator, entry: SessionEntry) void {
    alloc.free(entry.info.session_id);
    alloc.free(entry.info.cwd);
    alloc.free(entry.info.permission_mode);
    if (entry.context) |text| alloc.free(text);
}

fn builtinWants(builtins: []const hooks.Builtin, name: hooks.EventName) bool {
    for (builtins) |builtin| {
        if (builtin.events.contains(name)) return true;
    }
    return false;
}

fn copyPaths(
    alloc: std.mem.Allocator,
    home: ?[]const u8,
    workspace_root: []const u8,
    home_out: *?[]u8,
    root_out: *?[]u8,
) std.mem.Allocator.Error!void {
    if (home) |path| {
        const copied_home = try alloc.dupe(u8, path);
        root_out.* = alloc.dupe(u8, workspace_root) catch |err| {
            alloc.free(copied_home);
            return err;
        };
        home_out.* = copied_home;
    } else {
        root_out.* = try alloc.dupe(u8, workspace_root);
    }
}

const Fixture = struct {
    tmp: std.testing.TmpDir,
    home: []u8,
    workspace: []u8,

    fn init(alloc: std.mem.Allocator) !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        try tmp.dir.createDirPath(io_mod.getIo(), "home");
        try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
        const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
        errdefer alloc.free(home);
        const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
        return .{ .tmp = tmp, .home = home, .workspace = workspace };
    }

    fn deinit(self: *Fixture, alloc: std.mem.Allocator) void {
        alloc.free(self.home);
        alloc.free(self.workspace);
        self.tmp.cleanup();
        self.* = undefined;
    }
};

fn writeFixture(alloc: std.mem.Allocator, file_path: []const u8, text: []const u8) !void {
    try io_mod.writeFileAtomic(alloc, file_path, text);
    try std.Io.Dir.cwd().setFilePermissions(io_mod.getIo(), file_path, std.Io.File.Permissions.fromMode(0o600), .{});
}

fn writeProject(alloc: std.mem.Allocator, fixture: *const Fixture, text: []const u8) !void {
    try fixture.tmp.dir.createDirPath(io_mod.getIo(), "workspace/.fx");
    const file_path = try std.Io.Dir.path.join(alloc, &.{ fixture.workspace, ".fx/hooks.json" });
    defer alloc.free(file_path);
    try writeFixture(alloc, file_path, text);
}

const DispatchJob = struct {
    runtime: *Runtime,
    event: hooks.Event,
    failures: usize = 0,

    fn run(self: *DispatchJob) void {
        var index: usize = 0;
        while (index < 10) : (index += 1) {
            var outcome = self.runtime.dispatch(std.testing.allocator, self.event, false, null) catch {
                self.failures += 1;
                continue;
            };
            if (outcome) |*value| value.deinit(std.testing.allocator);
        }
    }
};

const RefreshJob = struct {
    runtime: *Runtime,
    fixture: *const Fixture,

    fn run(self: *RefreshJob) void {
        var index: usize = 0;
        while (index < 10) : (index += 1) {
            const text = std.testing.allocator.print(
                "{{\"hooks\":{{\"Stop\":[{{\"hooks\":[{{\"type\":\"command\",\"command\":\"exit 0 # {d}\"}}]}}]}}}}",
                .{index},
            ) catch continue;
            defer std.testing.allocator.free(text);
            writeProject(std.testing.allocator, self.fixture, text) catch continue;
            self.runtime.refresh();
        }
    }
};
