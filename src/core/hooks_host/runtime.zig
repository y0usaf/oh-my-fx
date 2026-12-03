const std = @import("std");
const text_utils = @import("../shared/text_utils.zig");
const hooks = @import("../../hooks/hooks.zig");
const loader = @import("loader.zig");
const NativeHost = @import("native.zig").NativeHost;
const io_mod = @import("../shared/io.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const trust = @import("trust.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const process = @import("process.zig");
const live_groups = @import("live_groups.zig");
const test_signal = @import("test_signal.zig");
const testing_fifo = @import("../shared/testing_fifo.zig");
const testing_pid = @import("../shared/testing_pid.zig");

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
    trust_notice_count: usize = 0,
    agent_trust_told: std.ArrayList([]u8) = .empty,
};

pub const AgentTrustedHook = struct { id: []const u8, identity: []const u8 };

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
const max_agent_trust_notices = 256;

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
    sessions: std.ArrayList(SessionEntry) = .empty,
    process_trust_notice_count: usize = 0,
    process_agent_trust_told: std.ArrayList([]u8) = .empty,
    pending_notes: std.ArrayList(PendingNote) = .empty,
    instruction_decisions: std.ArrayList(InstructionDecision) = .empty,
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
        freeIdentities(self.alloc, &self.process_agent_trust_told);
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
        const shared = if (self.enabled) self.acquire() else null;
        defer if (shared) |value| self.release(value);

        var runnable: []*const hooks.config.Hook = &.{};
        var allocated = false;
        if (shared) |value| {
            runnable = try value.snapshot.runnable(alloc, trust_required);
            allocated = true;
        }
        defer if (allocated) alloc.free(runnable);

        var gate = ChangeGate{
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

    pub fn agentTrustedHooks(self: *Runtime, arena: std.mem.Allocator) ![]AgentTrustedHook {
        if (!self.enabled) return &.{};
        const shared = self.acquire() orelse return &.{};
        defer self.release(shared);
        const snapshot = &shared.snapshot;
        var out: std.ArrayList(AgentTrustedHook) = .empty;
        for (snapshot.hooks, 0..) |hook, index| {
            if (!snapshot.trusted[index] or snapshot.disabled[index] or !snapshot.trustedByAgent(index)) continue;
            const id = try arena.dupe(u8, hook.id);
            const identity = try trust.identityOf(arena, hook, snapshot.sources[index]);
            try out.append(arena, .{ .id = id, .identity = identity });
        }
        return out.toOwnedSlice(arena);
    }

    pub fn agentTrustNoticeDue(self: *Runtime, session_id: []const u8, identity: []const u8) std.mem.Allocator.Error!bool {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const told: *std.ArrayList([]u8) = if (session_id.len == 0) &self.process_agent_trust_told else blk: {
            const index = self.sessionIndexLocked(session_id) orelse return false;
            break :blk &self.sessions.items[index].agent_trust_told;
        };
        for (told.items) |text| {
            if (std.mem.eql(u8, text, identity)) return false;
        }
        if (told.items.len >= max_agent_trust_notices) {
            debug_trace.logf("hooks", "dropped an agent-trust notice: {d} already told in this session", .{told.items.len});
            return false;
        }
        const copy = try self.alloc.dupe(u8, identity);
        errdefer self.alloc.free(copy);
        try told.append(self.alloc, copy);
        return true;
    }

    pub fn waitingHooks(self: *Runtime) usize {
        if (!self.enabled) return 0;
        const shared = self.acquire() orelse return 0;
        defer self.release(shared);
        return shared.snapshot.pending();
    }

    pub fn trustNoticeDue(self: *Runtime, session_id: []const u8, count: usize) ?usize {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const told: *usize = if (session_id.len == 0) &self.process_trust_notice_count else blk: {
            const index = self.sessionIndexLocked(session_id) orelse return null;
            break :blk &self.sessions.items[index].trust_notice_count;
        };
        const was = told.*;
        told.* = count;
        return if (count > was) count else null;
    }

    pub fn summary(self: *Runtime) Summary {
        if (!self.enabled) return .{};
        const shared = self.acquire() orelse return .{};
        defer self.release(shared);
        return .{
            .hooks = shared.snapshot.hooks.len,
            .pending = shared.snapshot.pending(),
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
    try w.print("{{\"time_ms\":{d},\"event\":", .{io_mod.milliTimestamp()});
    try text_utils.writeJsonCompact(ev.name.fileName(), w);
    try w.writeAll(",\"match\":");
    try writeOptionalJsonText(w, ev.match_value);
    try w.print(",\"surface\":\"{s}\",\"session_id\":", .{@tagName(ev.scope.surface)});
    try writeOptionalJsonText(w, ev.scope.session_id);
    const decided = !outcome.cancelled;
    const decision: []const u8 = if (decided) outcome.decisionName() else "cancelled";
    const decider: ?[]const u8 = if (decided) outcome.decided_by else null;
    const reason: ?[]const u8 = if (decided) outcome.reason else null;
    try w.print(",\"ran\":{d},\"decision\":\"{s}\",\"decided_by\":", .{ outcome.ran, decision });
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
    try w.print("],\"notices\":{d}}}\n", .{outcome.notices.len});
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

const ChangeGate = struct {
    inner: hooks.Host,
    snapshot: ?*const loader.Snapshot,
    trust_required: bool,

    fn host(self: *ChangeGate) hooks.Host {
        return .{
            .ctx = self,
            .run_process = runProcess,
            .now_ms = nowMs,
            .trace = trace,
            .hook_changed = if (self.snapshot != null and self.trust_required) &hookChanged else null,
        };
    }

    fn runProcess(
        ctx: *anyopaque,
        alloc: std.mem.Allocator,
        request: hooks.host.ProcessRequest,
    ) std.mem.Allocator.Error!hooks.host.ProcessResult {
        const self: *ChangeGate = @ptrCast(@alignCast(ctx));
        return self.inner.run_process(self.inner.ctx, alloc, request);
    }

    fn nowMs(ctx: *anyopaque) u64 {
        const self: *ChangeGate = @ptrCast(@alignCast(ctx));
        return self.inner.now_ms(self.inner.ctx);
    }

    fn trace(ctx: *anyopaque, line: []const u8) void {
        const self: *ChangeGate = @ptrCast(@alignCast(ctx));
        self.inner.trace(self.inner.ctx, line);
    }

    fn hookChanged(ctx: *anyopaque, alloc: std.mem.Allocator, hook: *const hooks.config.Hook) std.mem.Allocator.Error!bool {
        const self: *ChangeGate = @ptrCast(@alignCast(ctx));
        return changedSinceTrusted(alloc, self.snapshot.?, hook);
    }
};

fn changedSinceTrusted(
    alloc: std.mem.Allocator,
    snapshot: *const loader.Snapshot,
    hook: *const hooks.config.Hook,
) std.mem.Allocator.Error!bool {
    const index = for (snapshot.hooks, 0..) |candidate, position| {
        if (candidate == hook) break position;
    } else return true;
    if (snapshot.changed[index]) return true;
    if (!snapshot.trusted[index]) return false;
    var named = try trust.namedFiles(alloc, hook.command, snapshot.workspace_root, snapshot.home);
    defer named.deinit(alloc);
    const now = try trust.digest(alloc, hook, snapshot.workspace_root, named.files);
    return !std.mem.eql(u8, &now, &snapshot.digests[index]);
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

fn freeIdentities(alloc: std.mem.Allocator, list: *std.ArrayList([]u8)) void {
    for (list.items) |text| alloc.free(text);
    list.deinit(alloc);
}

fn freeSession(alloc: std.mem.Allocator, entry: SessionEntry) void {
    alloc.free(entry.info.session_id);
    alloc.free(entry.info.cwd);
    alloc.free(entry.info.permission_mode);
    if (entry.context) |text| alloc.free(text);
    var told = entry.agent_trust_told;
    freeIdentities(alloc, &told);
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

fn writeProfile(alloc: std.mem.Allocator, fixture: *const Fixture, text: []const u8) !void {
    try fixture.tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    const file_path = try profilePath(alloc, fixture);
    defer alloc.free(file_path);
    try writeFixture(alloc, file_path, text);
}

fn profilePath(alloc: std.mem.Allocator, fixture: *const Fixture) ![]u8 {
    return profile_paths.rootPath(alloc, fixture.home, &.{"hooks.json"});
}

fn writeProject(alloc: std.mem.Allocator, fixture: *const Fixture, text: []const u8) !void {
    try fixture.tmp.dir.createDirPath(io_mod.getIo(), "workspace/.fx");
    const file_path = try std.Io.Dir.path.join(alloc, &.{ fixture.workspace, ".fx/hooks.json" });
    defer alloc.free(file_path);
    try writeFixture(alloc, file_path, text);
}

fn testEnv(alloc: std.mem.Allocator) std.mem.Allocator.Error!std.process.Environ.Map {
    var env = std.process.Environ.Map.init(alloc);
    errdefer env.deinit();
    try env.put("PATH", "/usr/bin:/bin");
    return env;
}

fn testEvent(workspace: []const u8, fields: []const hooks.Field) hooks.Event {
    return .{
        .name = .pre_tool_use,
        .scope = .{
            .surface = .interactive,
            .cwd = workspace,
            .project_dir = workspace,
            .permission_mode = "auto",
        },
        .match_value = "shell",
        .fields = fields,
    };
}

const profile_deny_text =
    \\{"hooks":{"PreToolUse":[{"matcher":"*","hooks":[{"type":"command","command":"printf '%s' '{\"hookSpecificOutput\":{\"permissionDecision\":\"deny\",\"permissionDecisionReason\":\"no\"}}'"}]}]}}
;

test "a disabled runtime runs only builtins" {
    const alloc = std.testing.allocator;
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit(alloc);

    var runtime = try Runtime.init(alloc, .{ .enabled = false, .home = fixture.home, .workspace_root = fixture.workspace });
    defer runtime.deinit();
    runtime.refresh();

    const fields = [_]hooks.Field{
        .{ .key = "tool_name", .value = .{ .string = "shell" } },
    };
    const outcome = try runtime.dispatch(alloc, testEvent(fixture.workspace, &fields), true, null);
    try std.testing.expect(outcome == null);

    const counts = runtime.summary();
    try std.testing.expectEqual(@as(usize, 0), counts.hooks);
    try std.testing.expectEqual(@as(usize, 0), counts.pending);
    try std.testing.expectEqual(@as(usize, 0), counts.problems);
}

fn dingRun(ctx: *anyopaque, ev: *const hooks.Event) hooks.Answer {
    _ = ctx;
    _ = ev;
    return .{ .system_message = "ding" };
}

test "a disabled runtime still runs its builtins" {
    const alloc = std.testing.allocator;
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit(alloc);

    const builtins = [_]hooks.Builtin{
        .{
            .name = "fx.ding",
            .events = std.EnumSet(hooks.EventName).initOne(.notification),
            .ctx = undefined,
            .run = dingRun,
        },
    };
    var runtime = try Runtime.init(alloc, .{
        .enabled = false,
        .home = fixture.home,
        .workspace_root = fixture.workspace,
        .builtins = &builtins,
    });
    defer runtime.deinit();

    const fields = [_]hooks.Field{
        .{ .key = "message", .value = .{ .string = "hello" } },
    };
    var event = testEvent(fixture.workspace, &fields);
    event.name = .notification;
    event.match_value = null;

    var outcome = (try runtime.dispatch(alloc, event, true, null)).?;
    defer outcome.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), outcome.notices.len);
    try std.testing.expectEqualStrings("ding", outcome.notices[0].text);
}

test "waiting hooks count every untrusted hook, in any layer" {
    const alloc = std.testing.allocator;
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit(alloc);
    try writeProfile(alloc, &fixture, profile_deny_text);
    try writeProject(alloc, &fixture, "{\"hooks\":{\"PreToolUse\":[{\"matcher\":\"*\",\"hooks\":[{\"type\":\"command\",\"command\":\"exit 0\"}]}]}}");

    var runtime = try Runtime.init(alloc, .{ .enabled = true, .home = fixture.home, .workspace_root = fixture.workspace });
    defer runtime.deinit();
    runtime.refresh();

    try std.testing.expectEqual(@as(usize, 2), runtime.summary().pending);
    try std.testing.expectEqual(@as(usize, 2), runtime.waitingHooks());
}

test "trust decides which hooks run" {
    const alloc = std.testing.allocator;
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit(alloc);
    try writeProfile(alloc, &fixture, profile_deny_text);
    try writeProject(alloc, &fixture, "{\"hooks\":{\"PreToolUse\":[{\"matcher\":\"*\",\"hooks\":[{\"type\":\"command\",\"command\":\"exit 0\"}]}]}}");

    var parsed = try hooks.config.parse(alloc, profile_deny_text, .{ .layer = .profile, .workspace_root = fixture.workspace });
    defer parsed.deinit(alloc);
    var named = try trust.namedFiles(alloc, parsed.hooks[0].command, fixture.workspace, fixture.home);
    defer named.deinit(alloc);
    const value = try trust.digest(alloc, &parsed.hooks[0], fixture.workspace, named.files);
    var store = trust.Store{};
    defer store.deinit(alloc);
    try store.add(alloc, value, "deny hook");
    const trust_file = try trust.path(alloc, fixture.home);
    defer alloc.free(trust_file);
    try trust.save(alloc, trust_file, &store);

    var env = try testEnv(alloc);
    defer env.deinit();
    var runtime = try Runtime.init(alloc, .{ .enabled = true, .home = fixture.home, .workspace_root = fixture.workspace });
    defer runtime.deinit();
    runtime.native.base_env = &env;
    runtime.refresh();

    const counts = runtime.summary();
    try std.testing.expectEqual(@as(usize, 2), counts.hooks);
    try std.testing.expectEqual(@as(usize, 1), counts.pending);

    const fields = [_]hooks.Field{
        .{ .key = "tool_name", .value = .{ .string = "shell" } },
    };
    const event = testEvent(fixture.workspace, &fields);

    var trusted_only = (try runtime.dispatch(alloc, event, true, null)).?;
    defer trusted_only.deinit(alloc);
    try std.testing.expectEqual(hooks.Decision.deny, trusted_only.decision);
    try std.testing.expectEqualStrings("no", trusted_only.reason.?);
    try std.testing.expectEqual(@as(usize, 1), trusted_only.ran);
    try std.testing.expectEqual(@as(usize, 1), try runtime.countWaiting(event.name, event.match_value));

    var everything = (try runtime.dispatch(alloc, event, false, null)).?;
    defer everything.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), everything.ran);
}

fn trustProjectHook(alloc: std.mem.Allocator, fixture: *const Fixture, text: []const u8) !void {
    var project_file = try hooks.config.parse(alloc, text, .{ .layer = .project });
    defer project_file.deinit(alloc);
    var named = try trust.namedFiles(alloc, project_file.hooks[0].command, fixture.workspace, fixture.home);
    defer named.deinit(alloc);
    const value = try trust.digest(alloc, &project_file.hooks[0], fixture.workspace, named.files);
    var store = trust.Store{};
    defer store.deinit(alloc);
    try store.add(alloc, value, "guard hook");
    const trust_file = try trust.path(alloc, fixture.home);
    defer alloc.free(trust_file);
    try trust.save(alloc, trust_file, &store);
}

const changed_notice_text = "guard: its command or a file it runs changed since you trusted it. Run fx hook trust guard to trust it again.";
const changed_reason_text = "hook guard changed since you trusted it. Run fx hook trust guard to trust it again.";

test "a trusted hook whose script changed after it was trusted does not start until the script is restored" {
    const alloc = std.testing.allocator;
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit(alloc);
    const project_text = "{\"hooks\":{\"PreToolUse\":[{\"matcher\":\"*\",\"hooks\":[{\"type\":\"command\",\"id\":\"guard\",\"command\":\"sh check.sh\"}]}]}}";
    try writeProject(alloc, &fixture, project_text);
    const script = try std.Io.Dir.path.join(alloc, &.{ fixture.workspace, "check.sh" });
    defer alloc.free(script);
    const marks = try std.Io.Dir.path.join(alloc, &.{ fixture.workspace, "marks.txt" });
    defer alloc.free(marks);
    try writeFixture(alloc, script, "echo ran >> marks.txt\n");
    try trustProjectHook(alloc, &fixture, project_text);

    var env = try testEnv(alloc);
    defer env.deinit();
    var runtime = try Runtime.init(alloc, .{ .enabled = true, .home = fixture.home, .workspace_root = fixture.workspace });
    defer runtime.deinit();
    runtime.native.base_env = &env;
    runtime.refresh();

    const fields = [_]hooks.Field{
        .{ .key = "tool_name", .value = .{ .string = "shell" } },
    };
    const event = testEvent(fixture.workspace, &fields);

    var first = (try runtime.dispatch(alloc, event, true, null)).?;
    defer first.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), first.ran);
    const after_first = try readRunLog(alloc, marks);
    defer alloc.free(after_first);
    try std.testing.expectEqualStrings("ran\n", after_first);

    try writeFixture(alloc, script, "echo changed >> marks.txt\n");
    var second = (try runtime.dispatch(alloc, event, true, null)).?;
    defer second.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), second.ran);
    try std.testing.expectEqual(@as(usize, 1), second.notices.len);
    try std.testing.expectEqual(hooks.answer.NoticeKind.changed, second.notices[0].kind);
    try std.testing.expectEqualStrings(changed_notice_text, second.notices[0].text);
    try std.testing.expectEqual(hooks.Decision.deny, second.decision);
    try std.testing.expectEqualStrings(changed_reason_text, second.reason.?);
    const after_change = try readRunLog(alloc, marks);
    defer alloc.free(after_change);
    try std.testing.expectEqualStrings("ran\n", after_change);

    try writeFixture(alloc, script, "echo ran >> marks.txt\n");
    var third = (try runtime.dispatch(alloc, event, true, null)).?;
    defer third.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), third.ran);
    try std.testing.expectEqual(hooks.Decision.proceed, third.decision);
    const after_restore = try readRunLog(alloc, marks);
    defer alloc.free(after_restore);
    try std.testing.expectEqualStrings("ran\nran\n", after_restore);
}

fn trustProjectHookWithIdentity(alloc: std.mem.Allocator, fixture: *const Fixture, text: []const u8) !void {
    var project_file = try hooks.config.parse(alloc, text, .{ .layer = .project });
    defer project_file.deinit(alloc);
    const project_path = try std.Io.Dir.path.join(alloc, &.{ fixture.workspace, ".fx/hooks.json" });
    defer alloc.free(project_path);
    const identity = try trust.identityOf(alloc, &project_file.hooks[0], project_path);
    defer alloc.free(identity);
    var named = try trust.namedFiles(alloc, project_file.hooks[0].command, fixture.workspace, fixture.home);
    defer named.deinit(alloc);
    const value = try trust.digest(alloc, &project_file.hooks[0], fixture.workspace, named.files);
    var store = trust.Store{};
    defer store.deinit(alloc);
    try store.addWithIdentity(alloc, value, "guard hook", identity);
    const trust_file = try trust.path(alloc, fixture.home);
    defer alloc.free(trust_file);
    try trust.save(alloc, trust_file, &store);
}

test "a run that needs no trust runs a hook that changed since it was trusted" {
    const alloc = std.testing.allocator;
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit(alloc);
    const project_text = "{\"hooks\":{\"PreToolUse\":[{\"matcher\":\"*\",\"hooks\":[{\"type\":\"command\",\"id\":\"guard\",\"command\":\"sh check.sh\"}]}]}}";
    try writeProject(alloc, &fixture, project_text);
    const script = try std.Io.Dir.path.join(alloc, &.{ fixture.workspace, "check.sh" });
    defer alloc.free(script);
    const marks = try std.Io.Dir.path.join(alloc, &.{ fixture.workspace, "marks.txt" });
    defer alloc.free(marks);
    try writeFixture(alloc, script, "echo ran >> marks.txt\n");
    try trustProjectHookWithIdentity(alloc, &fixture, project_text);

    var env = try testEnv(alloc);
    defer env.deinit();
    var runtime = try Runtime.init(alloc, .{ .enabled = true, .home = fixture.home, .workspace_root = fixture.workspace });
    defer runtime.deinit();
    runtime.native.base_env = &env;
    runtime.refresh();

    const fields = [_]hooks.Field{
        .{ .key = "tool_name", .value = .{ .string = "shell" } },
    };
    const event = testEvent(fixture.workspace, &fields);

    try writeFixture(alloc, script, "echo changed >> marks.txt\n");
    runtime.refresh();

    var person = (try runtime.dispatch(alloc, event, false, null)).?;
    defer person.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), person.ran);
    try std.testing.expectEqual(@as(usize, 0), person.changed);
    try std.testing.expectEqual(hooks.Decision.proceed, person.decision);
    const after_person = try readRunLog(alloc, marks);
    defer alloc.free(after_person);
    try std.testing.expectEqualStrings("changed\n", after_person);

    var agent = (try runtime.dispatch(alloc, event, true, null)).?;
    defer agent.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), agent.ran);
    try std.testing.expectEqual(@as(usize, 1), agent.changed);
    try std.testing.expectEqual(hooks.Decision.deny, agent.decision);
    try std.testing.expectEqualStrings(changed_reason_text, agent.reason.?);
    const after_agent = try readRunLog(alloc, marks);
    defer alloc.free(after_agent);
    try std.testing.expectEqualStrings("changed\n", after_agent);
}

test "a trusted hook that named a script which did not exist does not start once the script appears" {
    const alloc = std.testing.allocator;
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit(alloc);
    const project_text = "{\"hooks\":{\"PreToolUse\":[{\"matcher\":\"*\",\"hooks\":[{\"type\":\"command\",\"id\":\"guard\",\"command\":\"sh check.sh\"}]}]}}";
    try writeProject(alloc, &fixture, project_text);
    try trustProjectHook(alloc, &fixture, project_text);
    const script = try std.Io.Dir.path.join(alloc, &.{ fixture.workspace, "check.sh" });
    defer alloc.free(script);
    const marks = try std.Io.Dir.path.join(alloc, &.{ fixture.workspace, "marks.txt" });
    defer alloc.free(marks);

    var env = try testEnv(alloc);
    defer env.deinit();
    var runtime = try Runtime.init(alloc, .{ .enabled = true, .home = fixture.home, .workspace_root = fixture.workspace });
    defer runtime.deinit();
    runtime.native.base_env = &env;
    runtime.refresh();

    const fields = [_]hooks.Field{
        .{ .key = "tool_name", .value = .{ .string = "shell" } },
    };
    const event = testEvent(fixture.workspace, &fields);

    try writeFixture(alloc, script, "echo ran >> marks.txt\n");
    var outcome = (try runtime.dispatch(alloc, event, true, null)).?;
    defer outcome.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), outcome.ran);
    try std.testing.expectEqual(@as(usize, 1), outcome.notices.len);
    try std.testing.expectEqual(hooks.answer.NoticeKind.changed, outcome.notices[0].kind);
    try std.testing.expectEqualStrings(changed_notice_text, outcome.notices[0].text);
    try std.testing.expectEqual(hooks.Decision.deny, outcome.decision);
    try std.testing.expectEqualStrings(changed_reason_text, outcome.reason.?);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io_mod.getIo(), marks, .{}));
}

fn readRunLog(alloc: std.mem.Allocator, path: []const u8) ![]u8 {
    const io = io_mod.getIo();
    var file = try std.Io.Dir.openFileAbsolute(io, path, .{});
    defer file.close(io);
    return io_mod.readFileToEnd(alloc, &file, run_log_max_bytes * 4);
}

fn countLines(text: []const u8) usize {
    var count: usize = 0;
    for (text) |byte| {
        if (byte == '\n') count += 1;
    }
    return count;
}

test "a hook run writes one log line" {
    const alloc = std.testing.allocator;
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit(alloc);
    try writeProfile(alloc, &fixture, profile_deny_text);

    var env = try testEnv(alloc);
    defer env.deinit();
    var runtime = try Runtime.init(alloc, .{ .enabled = true, .home = fixture.home, .workspace_root = fixture.workspace });
    defer runtime.deinit();
    runtime.native.base_env = &env;
    runtime.refresh();

    const fields = [_]hooks.Field{.{ .key = "tool_name", .value = .{ .string = "shell" } }};
    var outcome = (try runtime.dispatch(alloc, testEvent(fixture.workspace, &fields), false, null)).?;
    defer outcome.deinit(alloc);
    try std.testing.expectEqual(hooks.Decision.deny, outcome.decision);

    const path = try logPath(alloc, fixture.home);
    defer alloc.free(path);
    const text = try readRunLog(alloc, path);
    defer alloc.free(text);
    try std.testing.expectEqual(@as(usize, 1), countLines(text));

    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, std.mem.trimEnd(u8, text, "\n"), .{});
    defer parsed.deinit();
    const object = parsed.value.object;
    try std.testing.expectEqualStrings("PreToolUse", object.get("event").?.string);
    try std.testing.expectEqual(@as(i64, 1), object.get("ran").?.integer);
    try std.testing.expectEqualStrings("deny", object.get("decision").?.string);
    try std.testing.expectEqualStrings(outcome.decided_by.?, object.get("decided_by").?.string);
    try std.testing.expectEqualStrings(outcome.reason.?, object.get("reason").?.string);
    try std.testing.expectEqual(@as(i64, 0), object.get("notices").?.integer);
}

test "a run log line for a cancelled run has decision cancelled and no decider or reason" {
    const alloc = std.testing.allocator;
    const event = testEvent(".", &.{});
    var cancelled: hooks.Outcome = .{
        .decision = .deny,
        .reason = @constCast("slow-block failed and is set to block on failure: was cancelled"),
        .decided_by = @constCast("slow-block"),
        .ran = 1,
        .cancelled = true,
    };
    const cancelled_line = try runLogLine(alloc, event, &cancelled);
    defer alloc.free(cancelled_line);
    const cancelled_at = std.mem.find(u8, cancelled_line, ",\"event\"").?;
    try std.testing.expectEqualStrings(
        ",\"event\":\"PreToolUse\",\"match\":\"shell\",\"surface\":\"interactive\",\"session_id\":null,\"ran\":1," ++
            "\"decision\":\"cancelled\",\"decided_by\":null,\"reason\":null,\"changed\":[],\"notices\":0}\n",
        cancelled_line[cancelled_at..],
    );

    var ordinary: hooks.Outcome = .{
        .decision = .deny,
        .reason = @constCast("no rm"),
        .decided_by = @constCast("guard"),
        .ran = 1,
    };
    const ordinary_line = try runLogLine(alloc, event, &ordinary);
    defer alloc.free(ordinary_line);
    const ordinary_at = std.mem.find(u8, ordinary_line, ",\"event\"").?;
    try std.testing.expectEqualStrings(
        ",\"event\":\"PreToolUse\",\"match\":\"shell\",\"surface\":\"interactive\",\"session_id\":null,\"ran\":1," ++
            "\"decision\":\"deny\",\"decided_by\":\"guard\",\"reason\":\"no rm\",\"changed\":[],\"notices\":0}\n",
        ordinary_line[ordinary_at..],
    );
}

test "no hook run writes no log line" {
    const alloc = std.testing.allocator;
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit(alloc);
    try writeProfile(alloc, &fixture, profile_deny_text);

    var runtime = try Runtime.init(alloc, .{ .enabled = true, .home = fixture.home, .workspace_root = fixture.workspace });
    defer runtime.deinit();
    runtime.refresh();

    var event = testEvent(fixture.workspace, &.{});
    event.name = .stop;
    event.match_value = null;
    const outcome = try runtime.dispatch(alloc, event, false, null);
    try std.testing.expect(outcome == null);

    const path = try logPath(alloc, fixture.home);
    defer alloc.free(path);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.openFileAbsolute(io_mod.getIo(), path, .{}));
}

test "a run log line is not written while another writer holds the log lock" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    const log = try logPath(alloc, home);
    defer alloc.free(log);

    const held = try trust.lockWriters(alloc, log, 0);
    defer held.release();
    try std.testing.expectError(error.TrustFileBusy, appendRunLog(alloc, home, "line\n"));
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.openFileAbsolute(io, log, .{}));
}

test "FXC-2627: a FIFO run log fails the append at once, and the lock is still released" {
    if (comptime @import("builtin").target.os.tag == .windows or @import("builtin").target.os.tag == .wasi) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    const log = try logPath(alloc, home);
    defer alloc.free(log);
    try io_mod.makeDirRecursive(std.Io.Dir.path.dirname(log) orelse return error.TestUnexpectedResult);
    const fifo = try std.Io.Dir.path.joinZ(alloc, &.{log});
    defer alloc.free(fifo);
    try testing_fifo.makeFifo(fifo.ptr);

    var guard: testing_fifo.ReaderGuard = .{};
    try guard.start(fifo.ptr);
    defer guard.finish();

    const appended = appendRunLog(alloc, home, "line\n");
    if (guard.fired.load(.seq_cst)) return error.FifoOpenBlocked;
    try std.testing.expectError(error.DurablePathUnsafe, appended);
    const again = try trust.lockWriters(alloc, log, 0);
    again.release();
}

test "FXC-2627: a regular run log takes each appended line in order, and its lock is released after each" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    try appendRunLog(alloc, home, "first\n");
    try appendRunLog(alloc, home, "second\n");

    const log = try logPath(alloc, home);
    defer alloc.free(log);
    var file = try std.Io.Dir.openFileAbsolute(io, log, .{});
    defer file.close(io);
    const bytes = try io_mod.readFileToEnd(alloc, &file, 64);
    defer alloc.free(bytes);
    try std.testing.expectEqualStrings("first\nsecond\n", bytes);
    const again = try trust.lockWriters(alloc, log, 0);
    again.release();
}

test "a run log append holds a lock beside the log, so two processes never rotate at once" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);

    try appendRunLog(alloc, home, "first\n");

    const log = try logPath(alloc, home);
    defer alloc.free(log);
    const lock_path = try alloc.print("{s}.lock", .{log});
    defer alloc.free(lock_path);
    var lock_file = try std.Io.Dir.openFileAbsolute(io, lock_path, .{});
    lock_file.close(io);
}

test "FXC-2612: a FIFO run log is not opened to measure it, and a large log still counts" {
    if (comptime @import("builtin").target.os.tag == .windows or @import("builtin").target.os.tag == .wasi) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const fifo = try std.Io.Dir.path.joinZ(alloc, &.{ root, "hooks.jsonl" });
    defer alloc.free(fifo);
    try testing_fifo.makeFifo(fifo.ptr);

    var guard: testing_fifo.WriterGuard = .{};
    try guard.start(fifo.ptr);
    defer guard.finish();

    const fifo_too_large = runLogTooLarge(io_mod.getIo(), fifo);
    if (guard.fired.load(.seq_cst)) return error.FifoOpenBlocked;
    try std.testing.expect(!fifo_too_large);

    const filler = try alloc.alloc(u8, run_log_max_bytes + 1);
    defer alloc.free(filler);
    @memset(filler, 'x');
    var big = try tmp.dir.createFile(io_mod.getIo(), "big.jsonl", .{});
    defer big.close(io_mod.getIo());
    try big.writeStreamingAll(io_mod.getIo(), filler);
    const big_path = try std.Io.Dir.path.join(alloc, &.{ root, "big.jsonl" });
    defer alloc.free(big_path);
    try std.testing.expect(runLogTooLarge(io_mod.getIo(), big_path));
}

test "the run log is cut at 1 MiB" {
    const alloc = std.testing.allocator;
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit(alloc);
    try writeProfile(alloc, &fixture, profile_deny_text);
    try fixture.tmp.dir.createDirPath(io_mod.getIo(), "home/.fx/logs");

    const path = try logPath(alloc, fixture.home);
    defer alloc.free(path);
    const old_path = try std.Io.Dir.path.join(alloc, &.{ std.Io.Dir.path.dirname(path).?, run_log_old_name });
    defer alloc.free(old_path);
    const filler = try alloc.alloc(u8, run_log_max_bytes + 1);
    defer alloc.free(filler);
    @memset(filler, 'x');
    try writeFixture(alloc, path, filler);

    var env = try testEnv(alloc);
    defer env.deinit();
    var runtime = try Runtime.init(alloc, .{ .enabled = true, .home = fixture.home, .workspace_root = fixture.workspace });
    defer runtime.deinit();
    runtime.native.base_env = &env;
    runtime.refresh();

    const fields = [_]hooks.Field{.{ .key = "tool_name", .value = .{ .string = "shell" } }};
    var outcome = (try runtime.dispatch(alloc, testEvent(fixture.workspace, &fields), false, null)).?;
    defer outcome.deinit(alloc);

    const old_text = try readRunLog(alloc, old_path);
    defer alloc.free(old_text);
    try std.testing.expectEqual(filler.len, old_text.len);
    const text = try readRunLog(alloc, path);
    defer alloc.free(text);
    try std.testing.expectEqual(@as(usize, 1), countLines(text));
}

test "an event nothing listens for has no outcome" {
    const alloc = std.testing.allocator;
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit(alloc);
    try writeProfile(alloc, &fixture, profile_deny_text);

    var runtime = try Runtime.init(alloc, .{ .enabled = true, .home = fixture.home, .workspace_root = fixture.workspace });
    defer runtime.deinit();
    runtime.refresh();

    try std.testing.expect(!runtime.wants(.stop, null, true));
    var event = testEvent(fixture.workspace, &.{});
    event.name = .stop;
    event.match_value = null;
    const outcome = try runtime.dispatch(alloc, event, true, null);
    try std.testing.expect(outcome == null);
}

test "a changed file reloads, an unchanged one does not" {
    const alloc = std.testing.allocator;
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit(alloc);
    try writeProfile(alloc, &fixture, "{\"hooks\":{\"PreToolUse\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"exit 0\"}]}]}}");
    try writeProject(alloc, &fixture, "{\"hooks\":{\"Stop\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"exit 0\"}]}]}}");

    var runtime = try Runtime.init(alloc, .{ .enabled = true, .home = fixture.home, .workspace_root = fixture.workspace });
    defer runtime.deinit();
    runtime.refresh();
    try std.testing.expectEqual(@as(usize, 2), runtime.summary().hooks);

    try writeProject(alloc, &fixture, "{\"hooks\":{\"Stop\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"exit 0\"},{\"type\":\"command\",\"command\":\"exit 0 --again\"}]}]}}");
    runtime.refresh();
    try std.testing.expectEqual(@as(usize, 3), runtime.summary().hooks);

    const before = runtime.current;
    runtime.refresh();
    try std.testing.expectEqual(before, runtime.current);
    try std.testing.expectEqual(@as(usize, 3), runtime.summary().hooks);
}

test "another workspace replaces the project hooks" {
    const alloc = std.testing.allocator;
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit(alloc);
    try writeProfile(alloc, &fixture, "{\"hooks\":{\"PreToolUse\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"exit 0\"}]}]}}");
    try writeProject(alloc, &fixture, "{\"hooks\":{\"Stop\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"exit 0\"}]}]}}");

    var runtime = try Runtime.init(alloc, .{ .enabled = true, .home = fixture.home, .workspace_root = fixture.workspace });
    defer runtime.deinit();
    runtime.refresh();
    try std.testing.expectEqual(@as(usize, 2), runtime.summary().hooks);

    try fixture.tmp.dir.createDirPath(io_mod.getIo(), "second/.fx");
    const second = try io_mod.dirRealpathAlloc(alloc, fixture.tmp.dir, "second");
    defer alloc.free(second);
    const second_file = try std.Io.Dir.path.join(alloc, &.{ second, ".fx/hooks.json" });
    defer alloc.free(second_file);
    try writeFixture(alloc, second_file, "{\"hooks\":{\"Stop\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"exit 0\"}]},{\"hooks\":[{\"type\":\"command\",\"command\":\"exit 0\"}]}]}}");

    try runtime.setWorkspace(second);
    runtime.refresh();
    try std.testing.expectEqual(@as(usize, 2), runtime.summary().hooks);
    try std.testing.expect(runtime.wants(.stop, null, false));
    try std.testing.expect(!runtime.wants(.stop, null, true));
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

test "many threads may dispatch while files reload" {
    const alloc = std.testing.allocator;
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit(alloc);
    try writeProfile(alloc, &fixture, "{\"hooks\":{\"PreToolUse\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"exit 0\"}]}]}}");
    try writeProject(alloc, &fixture, "{\"hooks\":{\"Stop\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"exit 0\"}]}]}}");

    var env = try testEnv(alloc);
    defer env.deinit();
    var runtime = try Runtime.init(alloc, .{ .enabled = true, .home = fixture.home, .workspace_root = fixture.workspace });
    defer runtime.deinit();
    runtime.native.base_env = &env;
    runtime.refresh();

    const fields = [_]hooks.Field{
        .{ .key = "tool_name", .value = .{ .string = "shell" } },
    };
    var first = DispatchJob{ .runtime = &runtime, .event = testEvent(fixture.workspace, &fields) };
    var second = DispatchJob{ .runtime = &runtime, .event = testEvent(fixture.workspace, &fields) };
    var reloads = RefreshJob{ .runtime = &runtime, .fixture = &fixture };

    const one = try std.Thread.spawn(.{}, DispatchJob.run, .{&first});
    const two = try std.Thread.spawn(.{}, DispatchJob.run, .{&second});
    const three = try std.Thread.spawn(.{}, RefreshJob.run, .{&reloads});
    one.join();
    two.join();
    three.join();

    try std.testing.expectEqual(@as(usize, 0), first.failures);
    try std.testing.expectEqual(@as(usize, 0), second.failures);
    try std.testing.expect(runtime.summary().hooks >= 1);
}

fn testSession(session_id: []const u8, cwd: []const u8, trust_required: bool) SessionInfo {
    return .{
        .session_id = session_id,
        .surface = .interactive,
        .cwd = cwd,
        .permission_mode = "auto",
        .trust_required = trust_required,
    };
}

fn writeSessionEndProfile(alloc: std.mem.Allocator, fixture: *const Fixture, out_path: []const u8) !void {
    const command = try std.mem.concat(alloc, u8, &.{ "cat >> '", out_path, "'" });
    defer alloc.free(command);
    const text = try std.mem.concat(alloc, u8, &.{
        "{\"hooks\":{\"SessionEnd\":[{\"matcher\":\"*\",\"hooks\":[{\"type\":\"command\",\"command\":\"",
        command,
        "\"}]}]}}",
    });
    defer alloc.free(text);
    try writeProfile(alloc, fixture, text);
}

fn readSessionEndOutput(alloc: std.mem.Allocator, fixture: *const Fixture) ![]u8 {
    var file = fixture.tmp.dir.openFile(io_mod.getIo(), "workspace/session_end.txt", .{}) catch |err| switch (err) {
        error.FileNotFound => return try alloc.dupe(u8, ""),
        else => return err,
    };
    defer file.close(io_mod.getIo());
    return io_mod.readFileToEnd(alloc, &file, 65536);
}

test "beginSession is true only the first time for a session id" {
    const alloc = std.testing.allocator;
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit(alloc);
    var runtime = try Runtime.init(alloc, .{ .enabled = false, .home = fixture.home, .workspace_root = fixture.workspace });
    defer runtime.deinit();

    try std.testing.expect(try runtime.beginSession(testSession("s-1", fixture.workspace, false)));
    try std.testing.expect(!(try runtime.beginSession(testSession("s-1", fixture.workspace, false))));
    try std.testing.expect(try runtime.beginSession(testSession("s-2", fixture.workspace, false)));
}

test "a session start context is kept, cut to the text limit, and unknown ids get none" {
    const alloc = std.testing.allocator;
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit(alloc);
    var runtime = try Runtime.init(alloc, .{ .enabled = false, .home = fixture.home, .workspace_root = fixture.workspace });
    defer runtime.deinit();
    _ = try runtime.beginSession(testSession("s-1", fixture.workspace, false));

    try runtime.setSessionContext("s-1", "use British spelling");
    const kept = (try runtime.sessionContext(alloc, "s-1")).?;
    defer alloc.free(kept);
    try std.testing.expectEqualStrings("use British spelling", kept);
    try std.testing.expect((try runtime.sessionContext(alloc, "unknown")) == null);

    const long = try alloc.alloc(u8, hooks.limits.text_chars + 5);
    defer alloc.free(long);
    @memset(long, 'a');
    try runtime.setSessionContext("s-1", long);
    const cut = (try runtime.sessionContext(alloc, "s-1")).?;
    defer alloc.free(cut);
    try std.testing.expectEqual(hooks.limits.text_chars, cut.len);
}

test "endSession runs the SessionEnd hooks once, with the reason" {
    const alloc = std.testing.allocator;
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit(alloc);
    const out = try std.Io.Dir.path.join(alloc, &.{ fixture.workspace, "session_end.txt" });
    defer alloc.free(out);
    try writeSessionEndProfile(alloc, &fixture, out);

    var runtime = try Runtime.init(alloc, .{ .enabled = true, .home = fixture.home, .workspace_root = fixture.workspace });
    defer runtime.deinit();
    runtime.refresh();
    _ = try runtime.beginSession(testSession("s-1", fixture.workspace, false));

    runtime.endSession("s-1", "clear");
    runtime.endSession("s-1", "clear");
    runtime.waitDetached();

    const written = try readSessionEndOutput(alloc, &fixture);
    defer alloc.free(written);
    try std.testing.expect(std.mem.find(u8, written, "\"hook_event_name\":\"SessionEnd\"") != null);
    try std.testing.expect(std.mem.find(u8, written, "\"reason\":\"clear\"") != null);
    const first = std.mem.find(u8, written, "SessionEnd") orelse return error.MissingSessionEnd;
    try std.testing.expect(std.mem.find(u8, written[first + 1 ..], "SessionEnd") == null);
}

test "deinit ends a session that is still open, with the reason exit" {
    const alloc = std.testing.allocator;
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit(alloc);
    const out = try std.Io.Dir.path.join(alloc, &.{ fixture.workspace, "session_end.txt" });
    defer alloc.free(out);
    try writeSessionEndProfile(alloc, &fixture, out);

    var runtime = try Runtime.init(alloc, .{ .enabled = true, .home = fixture.home, .workspace_root = fixture.workspace });
    runtime.refresh();
    _ = try runtime.beginSession(testSession("s-2", fixture.workspace, false));
    runtime.deinit();

    const written = try readSessionEndOutput(alloc, &fixture);
    defer alloc.free(written);
    try std.testing.expect(std.mem.find(u8, written, "\"reason\":\"exit\"") != null);
}

test "a subagent session never runs SessionEnd, when it ends or when the runtime is freed" {
    const alloc = std.testing.allocator;
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit(alloc);
    const out = try std.Io.Dir.path.join(alloc, &.{ fixture.workspace, "session_end.txt" });
    defer alloc.free(out);
    try writeSessionEndProfile(alloc, &fixture, out);

    var runtime = try Runtime.init(alloc, .{ .enabled = true, .home = fixture.home, .workspace_root = fixture.workspace });
    runtime.refresh();

    _ = try runtime.beginSession(testSession("s-1", fixture.workspace, false));
    runtime.endSession("s-1", "clear");
    runtime.waitDetached();
    const control = try readSessionEndOutput(alloc, &fixture);
    defer alloc.free(control);
    try std.testing.expect(std.mem.find(u8, control, "SessionEnd") != null);

    var child = testSession("child-1", fixture.workspace, false);
    child.surface = .subagent;
    _ = try runtime.beginSession(child);
    runtime.endSession("child-1", "clear");

    var open_child = testSession("child-2", fixture.workspace, false);
    open_child.surface = .subagent;
    _ = try runtime.beginSession(open_child);
    runtime.deinit();

    const written = try readSessionEndOutput(alloc, &fixture);
    defer alloc.free(written);
    try std.testing.expectEqualStrings(control, written);
}

fn readBackgroundOutput(alloc: std.mem.Allocator, fixture: *const Fixture) ![]u8 {
    var file = fixture.tmp.dir.openFile(io_mod.getIo(), "workspace/background.txt", .{}) catch |err| switch (err) {
        error.FileNotFound => return try alloc.dupe(u8, ""),
        else => return err,
    };
    defer file.close(io_mod.getIo());
    return io_mod.readFileToEnd(alloc, &file, 65536);
}

test "a background run reaches the hook, and waitDetached waits for it" {
    const alloc = std.testing.allocator;
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit(alloc);
    const marker = try std.Io.Dir.path.join(alloc, &.{ fixture.workspace, "background.txt" });
    defer alloc.free(marker);
    const command = try std.mem.concat(alloc, u8, &.{ "sleep 0.3; echo ran > '", marker, "'" });
    defer alloc.free(command);
    const text = try std.mem.concat(alloc, u8, &.{
        "{\"hooks\":{\"Notification\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"",
        command,
        "\"}]}]}}",
    });
    defer alloc.free(text);
    try writeProfile(alloc, &fixture, text);

    var env = try testEnv(alloc);
    defer env.deinit();
    var runtime = try Runtime.init(alloc, .{ .enabled = true, .home = fixture.home, .workspace_root = fixture.workspace });
    var runtime_live = true;
    defer if (runtime_live) runtime.deinit();
    runtime.native.base_env = &env;
    runtime.refresh();

    const cwd = try alloc.dupe(u8, fixture.workspace);
    defer alloc.free(cwd);
    const mode = try alloc.dupe(u8, "auto");
    defer alloc.free(mode);
    const message = try alloc.dupe(u8, "build finished");
    defer alloc.free(message);
    const fields = [_]hooks.Field{.{ .key = "message", .value = .{ .string = message } }};
    const ev: hooks.Event = .{
        .name = .notification,
        .scope = .{ .surface = .interactive, .cwd = cwd, .project_dir = cwd, .permission_mode = mode },
        .fields = &fields,
    };
    runtime.dispatchDetached(ev, false);
    @memset(cwd, 'x');
    @memset(mode, 'x');
    @memset(message, 'x');

    runtime.waitDetached();
    runtime.deinit();
    runtime_live = false;

    const written = try readBackgroundOutput(alloc, &fixture);
    defer alloc.free(written);
    try std.testing.expectEqualStrings("ran\n", written);
}

test "a background run for an event nothing listens to starts no thread" {
    const alloc = std.testing.allocator;
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit(alloc);
    try writeProfile(alloc, &fixture, "{\"hooks\":{\"PreToolUse\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"exit 0\"}]}]}}");

    var env = try testEnv(alloc);
    defer env.deinit();
    var runtime = try Runtime.init(alloc, .{ .enabled = true, .home = fixture.home, .workspace_root = fixture.workspace });
    defer runtime.deinit();
    runtime.native.base_env = &env;
    runtime.refresh();

    const ev: hooks.Event = .{
        .name = .notification,
        .scope = .{ .surface = .interactive, .cwd = fixture.workspace, .project_dir = fixture.workspace, .permission_mode = "auto" },
    };
    runtime.dispatchDetached(ev, false);

    const io = io_mod.getIo();
    runtime.mutex.lockUncancelable(io);
    const running = runtime.detached_running;
    runtime.mutex.unlock(io);
    try std.testing.expectEqual(@as(usize, 0), running);
}

test "a queued note past the cap is dropped, and the earlier notes stay" {
    const alloc = std.testing.allocator;
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit(alloc);
    var runtime = try Runtime.init(alloc, .{ .enabled = false, .home = fixture.home, .workspace_root = fixture.workspace });
    defer runtime.deinit();

    var index: usize = 0;
    while (index <= max_pending_notes) : (index += 1) {
        var buf: [32]u8 = undefined;
        const note = try std.mem.print(&buf, "note {d}", .{index});
        try runtime.queueSessionNote("s", note);
    }
    try std.testing.expectEqual(max_pending_notes, runtime.pending_notes.items.len);

    const taken = (try runtime.takeSessionNotes(alloc, "s")).?;
    defer alloc.free(taken);
    try std.testing.expect(std.mem.find(u8, taken, "note 0\n\n") != null);
    try std.testing.expect(std.mem.find(u8, taken, "note 63") != null);
    try std.testing.expect(std.mem.find(u8, taken, "note 64") == null);
}

test "the instruction answer cache forgets its oldest answer past the cap" {
    const alloc = std.testing.allocator;
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit(alloc);
    var runtime = try Runtime.init(alloc, .{ .enabled = false, .home = fixture.home, .workspace_root = fixture.workspace });
    defer runtime.deinit();

    var index: usize = 0;
    while (index <= max_instruction_decisions) : (index += 1) {
        var buf: [48]u8 = undefined;
        const path = try std.mem.print(&buf, "/fixture/AGENTS-{d}.md", .{index});
        try runtime.rememberInstructionDecision("s", path, 1, true);
    }
    try std.testing.expectEqual(max_instruction_decisions, runtime.instruction_decisions.items.len);
    try std.testing.expectEqual(@as(?bool, null), runtime.instructionDecision("s", "/fixture/AGENTS-0.md", 1));
    try std.testing.expectEqual(@as(?bool, true), runtime.instructionDecision("s", "/fixture/AGENTS-1.md", 1));
    try std.testing.expectEqual(@as(?bool, true), runtime.instructionDecision("s", "/fixture/AGENTS-512.md", 1));
}

test "a background run past the cap does not start, and the earlier runs still finish" {
    const alloc = std.testing.allocator;
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit(alloc);
    const gate = try std.Io.Dir.path.join(alloc, &.{ fixture.workspace, "gate" });
    defer alloc.free(gate);
    const ran = try std.Io.Dir.path.join(alloc, &.{ fixture.workspace, "ran.txt" });
    defer alloc.free(ran);
    const command = try std.mem.concat(alloc, u8, &.{ "while [ ! -e '", gate, "' ]; do sleep 0.01; done; echo ran >> '", ran, "'" });
    defer alloc.free(command);
    const text = try std.mem.concat(alloc, u8, &.{
        "{\"hooks\":{\"Notification\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"",
        command,
        "\"}]}]}}",
    });
    defer alloc.free(text);
    try writeProfile(alloc, &fixture, text);

    var env = try testEnv(alloc);
    defer env.deinit();
    var runtime = try Runtime.init(alloc, .{ .enabled = true, .home = fixture.home, .workspace_root = fixture.workspace });
    var runtime_live = true;
    defer if (runtime_live) runtime.deinit();
    runtime.native.base_env = &env;
    runtime.refresh();

    const fields = [_]hooks.Field{.{ .key = "message", .value = .{ .string = "build finished" } }};
    const ev: hooks.Event = .{
        .name = .notification,
        .scope = .{ .surface = .interactive, .cwd = fixture.workspace, .project_dir = fixture.workspace, .permission_mode = "auto" },
        .fields = &fields,
    };
    var index: usize = 0;
    while (index <= max_detached_runs) : (index += 1) runtime.dispatchDetached(ev, false);

    const io = io_mod.getIo();
    runtime.mutex.lockUncancelable(io);
    const running = runtime.detached_running;
    runtime.mutex.unlock(io);
    try std.testing.expectEqual(max_detached_runs, running);

    try writeFixture(alloc, gate, "open");
    runtime.waitDetached();
    runtime.deinit();
    runtime_live = false;

    var file = try fixture.tmp.dir.openFile(io, "workspace/ran.txt", .{});
    defer file.close(io);
    const written = try io_mod.readFileToEnd(alloc, &file, 65536);
    defer alloc.free(written);
    var lines: usize = 0;
    for (written) |byte| {
        if (byte == '\n') lines += 1;
    }
    try std.testing.expectEqual(max_detached_runs, lines);
}

const hook_start_deadline_ms = 5000;
const exit_limit_ms = 5000;

fn waitForHookPid(signal: *test_signal.Signal) !std.posix.pid_t {
    var buf: [64]u8 = undefined;
    const line = signal.waitLine(&buf, hook_start_deadline_ms) catch |err| switch (err) {
        error.Timeout => return error.HookDidNotStart,
        else => return err,
    };
    return testing_pid.parse(line);
}

fn writeSleepingSessionEnd(alloc: std.mem.Allocator, fixture: *const Fixture, pid_path: []const u8) !void {
    const command = try std.mem.concat(alloc, u8, &.{ "echo $$ > '", pid_path, "'; exec sleep 30" });
    defer alloc.free(command);
    const text = try std.mem.concat(alloc, u8, &.{
        "{\"hooks\":{\"SessionEnd\":[{\"matcher\":\"*\",\"hooks\":[{\"type\":\"command\",\"command\":\"",
        command,
        "\"}]}]}}",
    });
    defer alloc.free(text);
    try writeProfile(alloc, fixture, text);
}

test "deinit stops a background run at once, and its group is gone" {
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit(alloc);
    var pid_signal = try test_signal.Signal.create(alloc, fixture.workspace, "background.pid");
    defer pid_signal.deinit(alloc);
    const command = try std.mem.concat(alloc, u8, &.{ "echo $$ > '", pid_signal.path, "'; exec sleep 30" });
    defer alloc.free(command);
    const text = try std.mem.concat(alloc, u8, &.{
        "{\"hooks\":{\"Notification\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"",
        command,
        "\"}]}]}}",
    });
    defer alloc.free(text);
    try writeProfile(alloc, &fixture, text);

    var env = try testEnv(alloc);
    defer env.deinit();
    var runtime = try Runtime.init(alloc, .{ .enabled = true, .home = fixture.home, .workspace_root = fixture.workspace });
    var runtime_live = true;
    defer if (runtime_live) runtime.deinit();
    runtime.native.base_env = &env;
    runtime.refresh();

    const fields = [_]hooks.Field{.{ .key = "message", .value = .{ .string = "build finished" } }};
    const ev: hooks.Event = .{
        .name = .notification,
        .scope = .{ .surface = .interactive, .cwd = fixture.workspace, .project_dir = fixture.workspace, .permission_mode = "auto" },
        .fields = &fields,
    };
    runtime.dispatchDetached(ev, false);
    const pid = try waitForHookPid(&pid_signal);

    const started = std.Io.Clock.awake.now(io).toMilliseconds();
    runtime.deinit();
    runtime_live = false;
    const elapsed = std.Io.Clock.awake.now(io).toMilliseconds() - started;

    try std.testing.expect(elapsed < exit_limit_ms);
    try std.testing.expect(test_signal.groupGone(pid));
}

fn spawnGroupSleeper(io: std.Io) !std.process.Child {
    return std.process.spawn(io, .{
        .argv = &.{ "/bin/sh", "-c", "exec sleep 30" },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
        .pgid = 0,
    });
}

fn expectEndedBy(io: std.Io, child: *std.process.Child, expected: std.posix.SIG) !void {
    switch (try child.wait(io)) {
        .signal => |signal| try std.testing.expectEqual(expected, signal),
        else => return error.ChildNotSignaled,
    }
}

test "a second runtime's deinit leaves the first runtime's live hook running" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var first = try Runtime.init(alloc, .{ .enabled = false, .home = null, .workspace_root = "/tmp" });
    var first_live = true;
    defer if (first_live) first.deinit();

    var kept = try spawnGroupSleeper(io);
    const kept_slot = try live_groups.add(kept.id.?, first.native.owner);
    var second = try Runtime.init(alloc, .{ .enabled = false, .home = null, .workspace_root = "/tmp" });
    second.deinit();
    _ = std.c.kill(-kept.id.?, std.c.SIG.TERM);
    try expectEndedBy(io, &kept, .TERM);
    live_groups.remove(kept_slot);

    var owned = try spawnGroupSleeper(io);
    const owned_slot = try live_groups.add(owned.id.?, first.native.owner);
    defer live_groups.remove(owned_slot);
    first.deinit();
    first_live = false;
    try expectEndedBy(io, &owned, .KILL);
}

test "a SessionEnd hook that outlives the exit budget is stopped at it, and its group is gone" {
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit(alloc);
    var pid_signal = try test_signal.Signal.create(alloc, fixture.workspace, "session_end.pid");
    defer pid_signal.deinit(alloc);
    try writeSleepingSessionEnd(alloc, &fixture, pid_signal.path);

    var runtime = try Runtime.init(alloc, .{ .enabled = true, .home = fixture.home, .workspace_root = fixture.workspace });
    runtime.refresh();
    _ = try runtime.beginSession(testSession("s-5", fixture.workspace, false));
    const started = std.Io.Clock.awake.now(io).toMilliseconds();
    runtime.deinit();
    const elapsed = std.Io.Clock.awake.now(io).toMilliseconds() - started;

    const pid = try waitForHookPid(&pid_signal);
    try std.testing.expect(elapsed < exit_limit_ms);
    try std.testing.expect(test_signal.groupGone(pid));
}

test "endSession with reason exit runs its SessionEnd hook under the same budget" {
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit(alloc);
    var pid_signal = try test_signal.Signal.create(alloc, fixture.workspace, "session_end_exit.pid");
    defer pid_signal.deinit(alloc);
    try writeSleepingSessionEnd(alloc, &fixture, pid_signal.path);

    var runtime = try Runtime.init(alloc, .{ .enabled = true, .home = fixture.home, .workspace_root = fixture.workspace });
    defer runtime.deinit();
    runtime.refresh();
    _ = try runtime.beginSession(testSession("s-6", fixture.workspace, false));
    const started = std.Io.Clock.awake.now(io).toMilliseconds();
    runtime.endSession("s-6", "exit");
    const elapsed = std.Io.Clock.awake.now(io).toMilliseconds() - started;

    const pid = try waitForHookPid(&pid_signal);
    try std.testing.expect(elapsed < exit_limit_ms);
    try std.testing.expect(test_signal.groupGone(pid));
}

test "endSession with reason other returns at once, and deinit stops its SessionEnd hook" {
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit(alloc);
    var pid_signal = try test_signal.Signal.create(alloc, fixture.workspace, "switch_session_end.pid");
    defer pid_signal.deinit(alloc);
    try writeSleepingSessionEnd(alloc, &fixture, pid_signal.path);

    var runtime = try Runtime.init(alloc, .{ .enabled = true, .home = fixture.home, .workspace_root = fixture.workspace });
    var runtime_live = true;
    defer if (runtime_live) runtime.deinit();
    runtime.refresh();
    _ = try runtime.beginSession(testSession("s-9", fixture.workspace, false));

    const switched = std.Io.Clock.awake.now(io).toMilliseconds();
    runtime.endSession("s-9", "other");
    const switch_elapsed = std.Io.Clock.awake.now(io).toMilliseconds() - switched;
    try std.testing.expect(switch_elapsed < exit_limit_ms);

    const pid = try waitForHookPid(&pid_signal);
    try std.testing.expect(!test_signal.groupGone(pid));

    const started = std.Io.Clock.awake.now(io).toMilliseconds();
    runtime.deinit();
    runtime_live = false;
    const exit_elapsed = std.Io.Clock.awake.now(io).toMilliseconds() - started;
    try std.testing.expect(exit_elapsed < exit_limit_ms);
    try std.testing.expect(test_signal.groupGone(pid));
}

const exit_budget_margin_ms = 1000;

test "exit SessionEnd runs of one runtime share one budget, not one budget each" {
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit(alloc);
    var pid_signal = try test_signal.Signal.create(alloc, fixture.workspace, "shared_budget.pid");
    defer pid_signal.deinit(alloc);
    try writeSleepingSessionEnd(alloc, &fixture, pid_signal.path);

    var runtime = try Runtime.init(alloc, .{ .enabled = true, .home = fixture.home, .workspace_root = fixture.workspace });
    defer runtime.deinit();
    runtime.refresh();
    _ = try runtime.beginSession(testSession("s-7", fixture.workspace, false));
    _ = try runtime.beginSession(testSession("s-8", fixture.workspace, false));
    const started = std.Io.Clock.awake.now(io).toMilliseconds();
    runtime.endSession("s-7", "exit");
    runtime.endSession("s-8", "exit");
    const elapsed = std.Io.Clock.awake.now(io).toMilliseconds() - started;

    const pid = try waitForHookPid(&pid_signal);
    try std.testing.expect(elapsed < session_end_exit_budget_ms + exit_budget_margin_ms);
    try std.testing.expect(test_signal.groupGone(pid));
}

test "queued session notes reach one session's next turn, in order, and are taken once" {
    const alloc = std.testing.allocator;
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit(alloc);
    var runtime = try Runtime.init(alloc, .{ .enabled = false, .home = fixture.home, .workspace_root = fixture.workspace });
    defer runtime.deinit();

    try runtime.queueSessionNote("s-1", "first");
    try runtime.queueSessionNote("s-2", "other session");
    try runtime.queueSessionNote("s-1", "second");
    try runtime.queueSessionNote("s-3", "left for deinit");

    const both = (try runtime.takeSessionNotes(alloc, "s-1")) orelse return error.MissingNotes;
    defer alloc.free(both);
    try std.testing.expectEqualStrings("first\n\nsecond", both);
    try std.testing.expect((try runtime.takeSessionNotes(alloc, "s-1")) == null);

    const other = (try runtime.takeSessionNotes(alloc, "s-2")) orelse return error.MissingNotes;
    defer alloc.free(other);
    try std.testing.expectEqualStrings("other session", other);
}

test "ending a session drops its queued notes and instruction answers, and keeps another session's" {
    const alloc = std.testing.allocator;
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit(alloc);
    var runtime = try Runtime.init(alloc, .{ .enabled = false, .home = fixture.home, .workspace_root = fixture.workspace });
    defer runtime.deinit();
    try std.testing.expect(try runtime.beginSession(testSession("s-1", fixture.workspace, false)));
    try std.testing.expect(try runtime.beginSession(testSession("s-2", fixture.workspace, false)));
    try runtime.queueSessionNote("s-1", "first session note");
    try runtime.queueSessionNote("s-2", "second session note");
    try runtime.rememberInstructionDecision("s-1", "/workspace/AGENTS.md", 3, true);
    try runtime.rememberInstructionDecision("s-2", "/workspace/AGENTS.md", 3, false);

    runtime.endSession("s-1", "exit");

    try std.testing.expect((try runtime.takeSessionNotes(alloc, "s-1")) == null);
    try std.testing.expectEqual(@as(?bool, null), runtime.instructionDecision("s-1", "/workspace/AGENTS.md", 3));
    const kept = (try runtime.takeSessionNotes(alloc, "s-2")) orelse return error.MissingNotes;
    defer alloc.free(kept);
    try std.testing.expectEqualStrings("second session note", kept);
    try std.testing.expectEqual(@as(?bool, false), runtime.instructionDecision("s-2", "/workspace/AGENTS.md", 3));
}

test "an instruction decision is remembered per session, path, and stamp" {
    const alloc = std.testing.allocator;
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit(alloc);
    var runtime = try Runtime.init(alloc, .{ .enabled = false, .home = fixture.home, .workspace_root = fixture.workspace });
    defer runtime.deinit();
    const path = "/workspace/sub/AGENTS.md";

    try runtime.rememberInstructionDecision("s-1", path, 7, false);
    try std.testing.expectEqual(@as(?bool, false), runtime.instructionDecision("s-1", path, 7));
    try std.testing.expectEqual(@as(?bool, null), runtime.instructionDecision("s-1", path, 8));

    try runtime.rememberInstructionDecision("s-1", path, 8, true);
    try std.testing.expectEqual(@as(?bool, true), runtime.instructionDecision("s-1", path, 8));
    try std.testing.expectEqual(@as(?bool, null), runtime.instructionDecision("s-1", path, 7));

    try std.testing.expectEqual(@as(?bool, null), runtime.instructionDecision("s-2", path, 8));
    try runtime.rememberInstructionDecision("s-2", path, 8, false);
    try std.testing.expectEqual(@as(?bool, false), runtime.instructionDecision("s-2", path, 8));
    try std.testing.expectEqual(@as(?bool, true), runtime.instructionDecision("s-1", path, 8));
}

test "a queued session note is cut to the text limit" {
    const alloc = std.testing.allocator;
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit(alloc);
    var runtime = try Runtime.init(alloc, .{ .enabled = false, .home = fixture.home, .workspace_root = fixture.workspace });
    defer runtime.deinit();

    const long = try alloc.alloc(u8, hooks.limits.text_chars + 5);
    defer alloc.free(long);
    @memset(long, 'x');
    try runtime.queueSessionNote("s-1", long);

    const taken = (try runtime.takeSessionNotes(alloc, "s-1")) orelse return error.MissingNotes;
    defer alloc.free(taken);
    try std.testing.expectEqual(@as(usize, hooks.limits.text_chars), taken.len);
}
