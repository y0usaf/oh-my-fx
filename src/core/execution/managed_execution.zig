const std = @import("std");
const builtin = @import("builtin");
const host_target = @import("../hosts/target.zig");
const command_admission = @import("../permissions/command_admission.zig");
const command_contract = @import("command_contract.zig");
const command_environment = @import("command_environment.zig");
const command_runner = @import("command_runner.zig");
const child_env = @import("../child_env/child_env.zig");
const contract = @import("managed_execution_contract.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const execution_router = @import("router.zig");
const sandbox_launch = @import("../runner/runner.zig");
const io_mod = @import("../shared/io.zig");
const process_tree = @import("process_tree.zig");
const types = @import("../shared/types.zig");
const command_replay_store = @import("../session/command_replay_store.zig");
const quiet_notice = @import("quiet_notice.zig");
const session_child_store = @import("../session/session_child_store.zig");
const text_utils = @import("../shared/text_utils.zig");
const yield_test_controls = @import("yield_test_controls.zig");

const Allocator = std.mem.Allocator;
const max_entries = contract.max_live_entries + contract.max_tombstones;
const captured_stop_settle_timeout_ms: i64 = if (builtin.is_test)
    100
else
    command_runner.termination_settle_timeout_ms + 1_000;
const captured_wait_poll_ms: i64 = 10;
var test_captured_wait_poll_ms: ?i64 = null;

fn capturedWaitPollMs() i64 {
    if (builtin.is_test) {
        if (test_captured_wait_poll_ms) |ms| return ms;
    }
    return captured_wait_poll_ms;
}

fn traceDroppedCrossing(
    quiet_wait: quiet_notice.Wait,
    now_ms: i64,
    last_output_ms: i64,
    limit_ms: u64,
    execution_id: []const u8,
    reason: []const u8,
) void {
    if (!quiet_notice.crossedAt(quiet_wait, now_ms, last_output_ms, limit_ms)) return;
    debug_trace.logf(
        "managed-execution",
        "event=quiet_crossing_dropped reason={s} execution={s} quiet_ms={d}",
        .{ reason, execution_id, quiet_notice.quietMs(now_ms, last_output_ms) },
    );
}

fn quietLimitMs() u64 {
    return quiet_notice.limitFromValue(io_mod.getenv("FX_TEST_SHELL_QUIET_NOTICE_MS"));
}

const default_steer_yield_grace_ms: i64 = 1_000;

pub fn steerYieldGraceMs() i64 {
    return steerYieldGraceFromValue(io_mod.getenv("FX_TEST_STEER_YIELD_GRACE_MS"));
}

fn steerYieldGraceFromValue(value: ?[]const u8) i64 {
    const raw = value orelse return default_steer_yield_grace_ms;
    const parsed = std.fmt.parseInt(i64, raw, 10) catch return default_steer_yield_grace_ms;
    return if (parsed < 0) default_steer_yield_grace_ms else parsed;
}

pub fn steerYieldDue(
    flag: ?*const std.atomic.Value(bool),
    started_ms: i64,
    now_ms: i64,
    grace_ms: i64,
) bool {
    const yield_flag = flag orelse return false;
    if (!yield_flag.load(.seq_cst)) return false;
    return now_ms - started_ms >= grace_ms;
}

pub const StartCapturedInput = struct {
    execution_id: []const u8,
    command: []const u8,
    cwd: []const u8,
    environment: command_environment.Environment,
    authority: command_admission.CommandExecutionAuthority,
    sandbox: ?*const sandbox_launch.Launch = null,
    max_output_bytes: usize,
    timeout_ms: ?usize,
    command_artifact_dir: ?[]const u8,
    replay_capability: ?*const session_child_store.SessionChildCapability = null,
    output_chunk_lifecycle_id: ?types.ToolLifecycleId = null,
    output_chunk_ctx: ?*anyopaque = null,
    on_output_chunk: ?command_runner.CommandOutputCallback = null,
    yield_time_ms: u32 = contract.default_yield_time_ms,
    cancel_flag: ?*std.atomic.Value(bool) = null,
    tool_yield_flag: ?*const std.atomic.Value(bool) = null,
    identity: child_env.Identity = .{},
    extra_environment: []const command_runner.EnvironmentVariable = &.{},
    end_notice: ?EndNotice = null,
};

pub const EndNotice = struct {
    id: u64,
    notify: *const fn (id: u64) void,

    fn send(self: EndNotice) void {
        self.notify(self.id);
    }
};

pub const TtyCursor = struct {
    segment: u64 = 1,
    offset: u64 = 0,

    fn validate(self: TtyCursor) !void {
        if (self.segment == 0) return error.InvalidTtyCursor;
    }
};

pub const TtyUpdate = struct {
    execution_id: []const u8,
    command: []const u8,
    cwd: ?[]const u8 = null,
    state: SnapshotState,
    output: []const u8 = "",
    replay_output: ?[]const u8 = null,
    next_cursor: ?TtyCursor = null,
    output_incomplete: bool = false,
    error_name: ?[]const u8 = null,
    max_output_bytes: usize,
    published_running: bool,
    capacity_reserved: bool = false,
    replay_capability: ?*const session_child_store.SessionChildCapability = null,
};

pub const SnapshotState = union(enum) {
    running,
    completed: command_contract.CommandStatus,
    stopped: ?command_contract.CommandStatus,
    lost,
};

pub const Snapshot = struct {
    execution_id: []u8,
    command: []u8,
    cwd: []u8,
    retained: bool,
    state: SnapshotState,
    backend: contract.Backend = .captured,
    persistence: contract.Persistence = .process,
    output_delta: []u8,
    output_truncated: bool,
    output_incomplete: bool = false,
    duration_ms: ?u64 = null,
    output_file: ?[]u8 = null,
    output_framed_bytes: usize = 0,
    stdout_bytes: usize = 0,
    stderr_bytes: usize = 0,
    error_name: ?[]u8 = null,
    running_ms: ?u64 = null,
    quiet_ms: ?u64 = null,
    quiet_notice: bool = false,
    quiet_activity: quiet_notice.Activity = .{},
    quiet_crossed: bool = false,

    pub fn deinit(self: *Snapshot, alloc: Allocator) void {
        alloc.free(self.execution_id);
        alloc.free(self.command);
        alloc.free(self.cwd);
        alloc.free(self.output_delta);
        if (self.output_file) |value| alloc.free(value);
        if (self.error_name) |value| alloc.free(value);
        self.* = undefined;
    }
};

pub const HostNote = union(enum) {
    timed_out: usize,
    force_stopped,
};

fn timeoutNote(placement: command_environment.Placement, timeout_ms: ?usize) ?HostNote {
    if (comptime host_target.is_wasm) return null;
    if (placement == .local) return null;
    return .{ .timed_out = timeout_ms orelse return null };
}

fn forceStopNote(placement: command_environment.Placement) ?HostNote {
    if (comptime host_target.is_wasm) return null;
    return if (placement == .local) null else .force_stopped;
}

pub const PreparedSnapshot = struct {
    snapshot: Snapshot,
    reservation_id: u64,

    pub fn deinit(self: *PreparedSnapshot, alloc: Allocator) void {
        self.snapshot.deinit(alloc);
        self.* = undefined;
    }
};

pub fn modelOutputDelta(
    alloc: Allocator,
    encoded: []const u8,
) Allocator.Error!?[]u8 {
    var parsed = std.json.parseFromSlice(
        std.json.Value,
        alloc,
        encoded,
        .{},
    ) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => null,
    };
    defer parsed.deinit();
    const object = switch (parsed.value) {
        .object => |value| value,
        else => return null,
    };
    const output_delta = switch (object.get("output_delta") orelse return null) {
        .string => |value| value,
        else => return null,
    };
    return try alloc.dupe(u8, output_delta);
}

pub const ListItem = struct {
    execution_id: []u8,
    command: []u8,
    state: SnapshotState,
    backend: contract.Backend,
    persistence: contract.Persistence,

    pub fn deinit(self: *ListItem, alloc: Allocator) void {
        alloc.free(self.execution_id);
        alloc.free(self.command);
        self.* = undefined;
    }
};

const CapturedAuthority = struct {
    route: execution_router.PreparedCommandRoute,
};

const TtyAuthority = struct {
    session_id: []const u8,
    cursor: TtyCursor,
};

const BackendState = union(enum) {
    captured: CapturedAuthority,
    tty: TtyAuthority,
    tombstone,
};

const Entry = struct {
    runtime: *Runtime,
    arena: *std.heap.ArenaAllocator,
    execution_id: []const u8,
    command: []const u8,
    cwd: []const u8,
    environment: command_environment.Environment,
    max_output_bytes: usize,
    timeout_ms: ?usize,
    command_artifact_dir: ?[]const u8,
    backend_kind: contract.Backend,
    persistence_kind: contract.Persistence,
    mutex: std.Io.Mutex = .init,
    state: contract.State = .starting,
    barrier: contract.CompletionBarrier = .{},
    backend_state: BackendState,
    output: std.ArrayList(u8) = .empty,
    output_gap_at: usize = 0,
    output_dropped: u64 = 0,
    replay_capture: ?*command_replay_store.Capture = null,
    replay_capability: ?*session_child_store.SessionChildCapability = null,
    output_chunk_lifecycle_id: ?types.ToolLifecycleId = null,
    output_mutex: std.Io.Mutex = .init,
    forwards_output: bool = false,
    output_chunk_ctx: ?*anyopaque = null,
    on_output_chunk: ?command_runner.CommandOutputCallback = null,
    identity: child_env.Identity = .{},
    extra_environment: []const command_runner.EnvironmentVariable = &.{},
    output_handle: ?[]const u8 = null,
    output_framed_bytes: usize = 0,
    stdout_bytes: usize = 0,
    stderr_bytes: usize = 0,
    output_truncated: bool = false,
    output_incomplete: bool = false,
    started_ms: i64 = 0,
    last_output_ms: i64 = 0,
    process_pid: ?std.posix.pid_t = null,
    process_include_root: bool = true,
    activity_tracker: ?process_tree.Tracker = null,
    activity_sample: ?process_tree.ActivitySample = null,
    activity_sampled_output_ms: ?i64 = null,
    delivery: contract.DeliveryState = .{},
    active_waiter: ?u64 = null,
    preempted_waiter: ?u64 = null,
    result: ?command_contract.RunCommandResult = null,
    error_name: ?[]const u8 = null,
    cancel: std.atomic.Value(bool) = .init(false),
    force_cancel: std.atomic.Value(bool) = .init(false),
    start_gate: std.Io.Event = .unset,
    worker_done: std.Io.Event = .unset,
    thread: ?std.Thread = null,
    join_mutex: std.Io.Mutex = .init,
    published_running: bool = false,
    steering_detached_turn_id: ?u64 = null,
    tombstone_sequence: std.atomic.Value(u32) = .init(0),
    active_operations: usize = 0,
    pending_delete: bool = false,
    placement: command_environment.Placement = .local,
    host_note: ?HostNote = null,
    end_notice: ?EndNotice = null,

    fn init(runtime: *Runtime, input: StartCapturedInput) !*Entry {
        const entry = try runtime.alloc.create(Entry);
        errdefer runtime.alloc.destroy(entry);
        const arena = try runtime.alloc.create(std.heap.ArenaAllocator);
        arena.* = std.heap.ArenaAllocator.init(runtime.alloc);
        errdefer {
            arena.deinit();
            runtime.alloc.destroy(arena);
        }
        const owned = arena.allocator();
        const command = try owned.dupe(u8, input.command);
        const cwd = try owned.dupe(u8, input.cwd);
        const execution_id = try owned.dupe(u8, input.execution_id);
        const environment = try dupeEnvironment(owned, input.environment);
        const identity = try input.identity.dupe(owned);
        const extra_environment = try owned.alloc(command_runner.EnvironmentVariable, input.extra_environment.len);
        for (input.extra_environment, extra_environment) |source, *target| {
            target.* = .{ .name = try owned.dupe(u8, source.name), .value = try owned.dupe(u8, source.value) };
        }
        const command_artifact_dir = if (input.command_artifact_dir) |path|
            try owned.dupe(u8, path)
        else
            null;
        const command_ctx = try entryCommandContext(owned, input, command, cwd, environment);
        const authority = rebindAuthority(input.authority, command_ctx);
        var route = try execution_router.prepareAuthorizedRoute(
            owned,
            command_ctx,
            authority,
        );
        errdefer route.deinit(owned);
        const replay_capability = try duplicateReplayCapability(
            runtime,
            input.replay_capability,
        );
        errdefer deinitReplayCapability(runtime, replay_capability);
        const replay_capture = if (replay_capability) |capability|
            try command_replay_store.Capture.create(owned, 0, capability)
        else
            try command_replay_store.Capture.createEphemeral(
                owned,
                0,
                &runtime.replay_store,
            );
        const output_chunk_lifecycle_id = if (input.output_chunk_lifecycle_id) |id|
            types.ToolLifecycleId{
                .turn_id = id.turn_id,
                .call_id = try owned.dupe(u8, id.call_id),
            }
        else
            null;
        entry.* = .{
            .runtime = runtime,
            .arena = arena,
            .execution_id = execution_id,
            .command = command,
            .cwd = cwd,
            .environment = environment,
            .max_output_bytes = input.max_output_bytes,
            .timeout_ms = input.timeout_ms,
            .command_artifact_dir = command_artifact_dir,
            .backend_kind = .captured,
            .persistence_kind = .process,
            .backend_state = .{ .captured = .{ .route = route } },
            .placement = command_ctx.placement,
            .replay_capture = replay_capture,
            .replay_capability = replay_capability,
            .output_chunk_lifecycle_id = output_chunk_lifecycle_id,
            .output_chunk_ctx = input.output_chunk_ctx,
            .on_output_chunk = input.on_output_chunk,
            .forwards_output = input.on_output_chunk != null,
            .identity = identity,
            .extra_environment = extra_environment,
            .end_notice = input.end_notice,
        };
        entry.started_ms = io_mod.milliTimestamp();
        entry.last_output_ms = entry.started_ms;
        return entry;
    }

    fn initTty(runtime: *Runtime, input: TtyUpdate) !*Entry {
        if (input.next_cursor) |cursor| try cursor.validate();
        const entry = try runtime.alloc.create(Entry);
        errdefer runtime.alloc.destroy(entry);
        const arena = try runtime.alloc.create(std.heap.ArenaAllocator);
        arena.* = std.heap.ArenaAllocator.init(runtime.alloc);
        errdefer {
            arena.deinit();
            runtime.alloc.destroy(arena);
        }
        const owned = arena.allocator();
        const execution_id = try owned.dupe(u8, input.execution_id);
        const command = try owned.dupe(u8, input.command);
        const cwd = try owned.dupe(u8, input.cwd orelse "");
        const replay_capability = try duplicateReplayCapability(
            runtime,
            input.replay_capability,
        );
        errdefer deinitReplayCapability(runtime, replay_capability);
        const replay_capture = if (replay_capability) |capability|
            try command_replay_store.Capture.create(owned, 0, capability)
        else
            try command_replay_store.Capture.createEphemeral(
                owned,
                0,
                &runtime.replay_store,
            );
        const raw_output = input.replay_output orelse input.output;
        if (raw_output.len != 0) {
            replay_capture.appendAccepted(owned, .stdout, raw_output);
        }
        const error_name = if (input.error_name) |value|
            try owned.dupe(u8, value)
        else
            null;
        entry.* = .{
            .runtime = runtime,
            .arena = arena,
            .execution_id = execution_id,
            .command = command,
            .cwd = cwd,
            .environment = .legacy,
            .max_output_bytes = input.max_output_bytes,
            .timeout_ms = null,
            .command_artifact_dir = null,
            .backend_kind = .tty,
            .persistence_kind = .session,
            .state = contractStateFromSnapshot(input.state),
            .backend_state = .{ .tty = .{
                .session_id = execution_id,
                .cursor = input.next_cursor orelse .{},
            } },
            .replay_capture = replay_capture,
            .replay_capability = replay_capability,
            .published_running = input.published_running,
            .output_incomplete = input.output_incomplete,
            .stdout_bytes = raw_output.len,
            .error_name = error_name,
        };
        errdefer entry.output.deinit(runtime.alloc);
        try entry.appendBoundedOutput(input.output);
        if (entry.isTerminal()) entry.finalizeReplayLocked();
        return entry;
    }

    fn deinit(self: *Entry) void {
        std.debug.assert(self.active_operations == 0);
        std.debug.assert(self.thread == null);
        switch (self.backend_state) {
            .captured => |*captured| captured.route.deinit(self.arena.allocator()),
            .tty, .tombstone => {},
        }
        if (self.replay_capture) |capture| {
            capture.releaseRetained(self.arena.allocator());
        }
        if (self.activity_tracker) |*tracker| tracker.deinit();
        deinitReplayCapability(self.runtime, self.replay_capability);
        self.output.deinit(self.runtime.alloc);
        self.arena.deinit();
        self.runtime.alloc.destroy(self.arena);
        self.runtime.alloc.destroy(self);
    }

    fn matchesCapturedInput(self: *const Entry, input: StartCapturedInput) bool {
        return self.backend_kind == .captured and
            std.mem.eql(u8, self.command, input.command) and
            std.mem.eql(u8, self.cwd, input.cwd) and
            self.environment.eql(input.environment) and
            self.max_output_bytes == input.max_output_bytes and
            self.timeout_ms == input.timeout_ms and
            optionalStringEql(self.command_artifact_dir, input.command_artifact_dir) and
            self.identity.eql(input.identity);
    }

    fn statusSnapshot(self: *Entry) SnapshotState {
        return switch (self.state) {
            .starting, .running, .stopping => .running,
            .completed => |status| .{ .completed = status },
            .stopped => |status| .{ .stopped = status },
            .lost => .lost,
        };
    }

    fn isTerminal(self: *Entry) bool {
        return self.state.isTerminal();
    }

    fn backend(self: *const Entry) contract.Backend {
        return self.backend_kind;
    }

    fn persistence(self: *const Entry) contract.Persistence {
        return self.persistence_kind;
    }

    fn appendBoundedOutput(self: *Entry, chunk: []const u8) !void {
        if (chunk.len == 0) return;
        const alloc = self.runtime.alloc;
        if (self.output_dropped == 0 and
            chunk.len <= self.max_output_bytes -| self.output.items.len)
        {
            return self.output.appendSlice(alloc, chunk);
        }
        try self.output.ensureTotalCapacity(alloc, self.max_output_bytes);
        var rest = chunk;
        if (self.output_dropped == 0) {
            const head_limit = (self.max_output_bytes + 1) / 2;
            if (self.output.items.len < head_limit) {
                const take = head_limit - self.output.items.len;
                self.output.appendSliceAssumeCapacity(rest[0..take]);
                rest = rest[take..];
            }
            self.output_gap_at = head_limit;
        }
        const tail_limit = self.max_output_bytes - self.output_gap_at;
        const tail_len = self.output.items.len - self.output_gap_at;
        if (rest.len >= tail_limit) {
            self.output_dropped += tail_len + (rest.len - tail_limit);
            self.output.items.len = self.output_gap_at;
            self.output.appendSliceAssumeCapacity(rest[rest.len - tail_limit ..]);
        } else {
            const drop = (tail_len + rest.len) -| tail_limit;
            if (drop != 0) {
                const tail = self.output.items[self.output_gap_at..];
                @memmove(tail[0 .. tail.len - drop], tail[drop..]);
                self.output.items.len -= drop;
                self.output_dropped += drop;
            }
            self.output.appendSliceAssumeCapacity(rest);
        }
        self.output_truncated = true;
    }

    fn pendingOutputBytes(self: *const Entry) u64 {
        return @as(u64, self.output.items.len) + self.output_dropped;
    }

    fn removeDeliveredOutput(self: *Entry, delivered: u64) error{InvalidOutputRange}!void {
        if (delivered > self.pendingOutputBytes()) return error.InvalidOutputRange;
        const len = self.output.items.len;
        const gap_at: u64 = if (self.output_dropped == 0) len else self.output_gap_at;
        const gap_end = gap_at + self.output_dropped;
        var removed: usize = undefined;
        if (delivered <= gap_at) {
            removed = @intCast(delivered);
            self.output_gap_at = @intCast(gap_at - delivered);
        } else if (delivered >= gap_end) {
            removed = @intCast(delivered - self.output_dropped);
            self.output_gap_at = 0;
            self.output_dropped = 0;
        } else {
            removed = @intCast(gap_at);
            self.output_gap_at = 0;
            self.output_dropped = gap_end - delivered;
        }
        @memmove(self.output.items[0 .. len - removed], self.output.items[removed..]);
        self.output.items.len -= removed;
    }

    fn outputDeltaAlloc(self: *const Entry, alloc: Allocator) ![]u8 {
        if (self.output_dropped == 0) return alloc.dupe(u8, self.output.items);
        const kept_head = self.output.items[0..self.output_gap_at];
        const head = withoutCutSequence(kept_head);
        const kept_tail = self.output.items[self.output_gap_at..];
        const tail = kept_tail[text_utils.utf8ForwardBoundary(kept_tail, 0)..];
        const omitted = self.output_dropped + (kept_head.len - head.len) + (kept_tail.len - tail.len);
        const line_break = if (head.len == 0 or std.mem.endsWith(u8, head, "\n")) "" else "\n";
        return alloc.print("{s}{s}[... {d} bytes truncated ...]\n{s}", .{ head, line_break, omitted, tail });
    }

    fn appendOutput(raw: *anyopaque, _: ?@import("../shared/types.zig").ToolLifecycleId, stream: command_contract.CommandOutputStream, chunk: []const u8) !void {
        const self: *Entry = @ptrCast(@alignCast(raw));
        if (chunk.len == 0) return;
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        defer self.mutex.unlock(zio);
        self.last_output_ms = io_mod.milliTimestamp();
        if (self.replay_capture) |capture| {
            capture.appendAccepted(self.arena.allocator(), stream, chunk);
        }
        switch (stream) {
            .stdout => self.stdout_bytes +|= chunk.len,
            .stderr => self.stderr_bytes +|= chunk.len,
        }
        try self.appendBoundedOutput(chunk);
    }

    fn forwardOutputChunk(
        raw: *anyopaque,
        lifecycle_id: ?types.ToolLifecycleId,
        stream: command_contract.CommandOutputStream,
        chunk: []const u8,
    ) anyerror!void {
        const self: *Entry = @ptrCast(@alignCast(raw));
        const zio = io_mod.getIo();
        self.output_mutex.lockUncancelable(zio);
        defer self.output_mutex.unlock(zio);
        const ctx = self.output_chunk_ctx orelse return;
        const callback = self.on_output_chunk orelse return;
        try callback(ctx, lifecycle_id, stream, chunk);
    }

    fn outputTargetIs(self: *Entry, ctx: *anyopaque) bool {
        const zio = io_mod.getIo();
        self.output_mutex.lockUncancelable(zio);
        defer self.output_mutex.unlock(zio);
        const target = self.output_chunk_ctx orelse return false;
        return target == ctx;
    }

    fn workerMain(self: *Entry) void {
        self.start_gate.waitUncancelable(io_mod.getIo());
        const captured = switch (self.backend_state) {
            .captured => |*value| value,
            .tty, .tombstone => return,
        };
        const started_ms = io_mod.milliTimestamp();
        const routed = execution_router.executePreparedRoute(.{
            .max_command_output_bytes = self.max_output_bytes,
            .cancel_flag = &self.cancel,
            .force_cancel_flag = &self.force_cancel,
            .output_chunk_lifecycle_id = self.output_chunk_lifecycle_id,
            .output_chunk_ctx = if (self.forwards_output) @as(*anyopaque, self) else null,
            .on_output_chunk = if (self.forwards_output) forwardOutputChunk else null,
            .accepted_output_chunk_ctx = self,
            .on_accepted_output_chunk = appendOutput,
            .callback_projection = .raw,
            .timeout_ms = self.timeout_ms,
            .timeout_started_ms = started_ms,
            .command_artifact_dir = self.command_artifact_dir,
            .identity = self.identity,
            .extra_environment = self.extra_environment,
            .process_observer_ctx = self,
            .on_process_started = onProcessStarted,
            .on_process_exited = onProcessExited,
        }, self.arena.allocator(), captured.route) catch |err| {
            const zio = io_mod.getIo();
            self.mutex.lockUncancelable(zio);
            self.finalizeReplayLocked();
            self.error_name = @errorName(err);
            if (err == error.TimeoutExpired) self.host_note = timeoutNote(self.placement, self.timeout_ms);
            self.state = state_for_worker_error(err, self.state);
            debug_trace.logf(
                "core",
                "managed execution worker failed boundary=worker_route execution_id={s} err={s} state={s}",
                .{ self.execution_id, @errorName(err), @tagName(self.state) },
            );
            self.barrier.output_drained = true;
            self.mutex.unlock(zio);
            self.worker_done.set(zio);
            if (self.end_notice) |notice| notice.send();
            return;
        };

        const status = statusFromResult(self.execution_id, routed.result);
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        self.finalizeReplayLocked();
        self.result = routed.result;
        var next = contract.transition(
            self.state,
            self.barrier,
            .{ .process_terminated = status },
        );
        next = contract.transition(next.state, next.barrier, .output_drained);
        self.state = next.state;
        self.barrier = next.barrier;
        self.mutex.unlock(zio);
        self.worker_done.set(zio);
        if (self.end_notice) |notice| notice.send();
    }

    fn waitForWorkerOrPoll(self: *Entry, io: std.Io, poll_ms: i64) void {
        self.worker_done.waitTimeout(io, .{ .duration = .{
            .raw = .fromMilliseconds(poll_ms),
            .clock = .awake,
        } }) catch |err| switch (err) {
            error.Timeout, error.Canceled => {},
        };
    }

    fn finalizeReplayLocked(self: *Entry) void {
        if (self.output_handle != null) return;
        const capture = self.replay_capture orelse return;
        const replay = capture.retain(self.arena.allocator()) orelse return;
        switch (replay) {
            .available => |descriptor| {
                self.output_handle = self.arena.allocator().dupe(
                    u8,
                    descriptor.handle,
                ) catch null;
                self.output_framed_bytes = descriptor.framed_bytes;
            },
            .unavailable => {},
        }
        capture.releaseRetained(self.arena.allocator());
    }

    fn onProcessStarted(raw: ?*anyopaque, pid: std.posix.pid_t, include_root: bool) void {
        const self: *Entry = @ptrCast(@alignCast(raw orelse return));
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        defer self.mutex.unlock(zio);
        if (self.activity_tracker) |*tracker| {
            tracker.deinit();
            self.activity_tracker = null;
        }
        self.process_pid = pid;
        self.process_include_root = include_root;
        self.activity_sample = null;
        self.activity_sampled_output_ms = null;
    }

    fn onProcessExited(raw: ?*anyopaque) void {
        const self: *Entry = @ptrCast(@alignCast(raw orelse return));
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        defer self.mutex.unlock(zio);
        self.process_pid = null;
    }

    fn sampleProcessActivityLocked(self: *Entry) ?process_tree.ActivitySample {
        const pid = self.process_pid orelse return null;
        if (self.isTerminal()) return null;
        if (self.activity_tracker == null) {
            self.activity_tracker = process_tree.Tracker.init(self.runtime.alloc) catch return null;
        }
        return self.activity_tracker.?.sampleActivity(pid, self.process_include_root);
    }

    fn refreshActivityBaselineLocked(self: *Entry, output_ms: i64) void {
        const sample = self.sampleProcessActivityLocked() orelse return;
        self.activity_sample = sample;
        self.activity_sampled_output_ms = output_ms;
    }

    fn maybeRefreshActivityBaselineLocked(self: *Entry, active: bool, now_ms: i64, limit_ms: u64) void {
        if (active and self.process_pid != null and
            self.activity_sampled_output_ms != self.last_output_ms and
            quiet_notice.quietMs(now_ms, self.last_output_ms) >= limit_ms / 2)
        {
            self.refreshActivityBaselineLocked(self.last_output_ms);
        }
    }

    fn sampleQuietActivityLocked(self: *Entry, output_ms: i64) quiet_notice.Activity {
        const current = self.sampleProcessActivityLocked() orelse return .{};
        const previous = self.activity_sample;
        self.activity_sample = current;
        self.activity_sampled_output_ms = output_ms;
        const prev = previous orelse return .{};
        const growth = process_tree.compareActivity(prev, current);
        return .{ .cpu = growth.cpu, .writes = growth.writes };
    }
};

pub const Runtime = struct {
    alloc: Allocator,
    mutex: std.Io.Mutex = .init,
    entries: [max_entries]?*Entry = @splat(null),
    next_reservation_id: u64 = 1,
    next_generated_id: u64 = 1,
    next_tombstone_sequence: std.atomic.Value(u32) = .init(1),
    shutting_down: bool = false,
    replay_store: command_replay_store.EphemeralStore,
    pending_admissions: usize = 0,
    background: std.Io.Group = .init,
    background_cancel: std.atomic.Value(bool) = .init(false),

    pub fn init(alloc: Allocator) Runtime {
        return .{
            .alloc = alloc,
            .replay_store = command_replay_store.EphemeralStore.init(alloc),
        };
    }

    pub fn deinit(self: *Runtime) void {
        self.shutdown();
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        for (&self.entries) |*slot| {
            const entry = slot.* orelse continue;
            std.debug.assert(entry.active_operations == 0);
            slot.* = null;
            self.joinEntry(entry);
            entry.deinit();
        }
        self.replay_store.deinit();
        self.mutex.unlock(zio);
        self.* = undefined;
    }

    pub fn generatedId(self: *Runtime, buffer: []u8) ![]const u8 {
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        defer self.mutex.unlock(zio);
        const value = self.next_generated_id;
        self.next_generated_id +%= 1;
        if (self.next_generated_id == 0) self.next_generated_id = 1;
        return std.mem.print(buffer, "shell-{d}", .{value});
    }

    pub fn replayStore(
        self: *Runtime,
    ) *command_replay_store.EphemeralStore {
        return &self.replay_store;
    }

    pub fn detachOutputContext(self: *Runtime, ctx: *anyopaque) void {
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        defer self.mutex.unlock(zio);
        for (self.entries) |candidate| {
            const entry = candidate orelse continue;
            entry.output_mutex.lockUncancelable(zio);
            defer entry.output_mutex.unlock(zio);
            const target = entry.output_chunk_ctx orelse continue;
            if (target != ctx) continue;
            entry.output_chunk_ctx = null;
            entry.on_output_chunk = null;
        }
    }

    pub fn commandRunningForOutputContext(self: *Runtime, ctx: *anyopaque, call_id: []const u8) bool {
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        defer self.mutex.unlock(zio);
        for (self.entries) |candidate| {
            const entry = candidate orelse continue;
            const lifecycle = entry.output_chunk_lifecycle_id orelse continue;
            if (!std.mem.eql(u8, lifecycle.call_id, call_id)) continue;
            if (!entry.outputTargetIs(ctx)) continue;
            entry.mutex.lockUncancelable(zio);
            defer entry.mutex.unlock(zio);
            if (!entry.isTerminal()) return true;
        }
        return false;
    }

    pub fn startCaptured(
        self: *Runtime,
        alloc: Allocator,
        input: StartCapturedInput,
    ) !PreparedSnapshot {
        if (input.yield_time_ms > contract.max_wait_ceiling_ms) {
            if (input.end_notice) |notice| notice.send();
            return error.InvalidYieldTime;
        }
        const admission = self.admitCaptured(input) catch |err| {
            if (input.end_notice) |notice| notice.send();
            return err;
        };
        const entry = admission.entry;
        var published = false;
        errdefer if (admission.created and !published) {
            self.cancelUnpublished(entry.execution_id);
        };

        if (!admission.created) {
            if (input.end_notice) |notice| notice.send();
            published = true;
            return self.prepareSnapshot(alloc, entry.execution_id);
        }

        if (input.yield_time_ms == 0) {
            const prepared = try self.prepareSnapshot(alloc, entry.execution_id);
            const zio = io_mod.getIo();
            entry.mutex.lockUncancelable(zio);
            entry.published_running = true;
            entry.mutex.unlock(zio);
            published = true;
            entry.start_gate.set(zio);
            return prepared;
        }

        entry.start_gate.set(io_mod.getIo());

        const started_ms = io_mod.milliTimestamp();
        const yield_grace_ms = if (input.tool_yield_flag != null) steerYieldGraceMs() else 0;
        const poll_ms = capturedWaitPollMs();
        const zio = io_mod.getIo();
        const limit_ms = quietLimitMs();
        entry.mutex.lockUncancelable(zio);
        var quiet_wait = quiet_notice.beginWait(started_ms, entry.last_output_ms, input.yield_time_ms, limit_ms);
        if (!quiet_wait.armed and entry.activity_sampled_output_ms != entry.last_output_ms) {
            entry.refreshActivityBaselineLocked(entry.last_output_ms);
        }
        entry.mutex.unlock(zio);
        var quiet_crossed = false;
        while (true) {
            entry.mutex.lockUncancelable(zio);
            const terminal = entry.isTerminal();
            const last_output_ms = entry.last_output_ms;
            entry.maybeRefreshActivityBaselineLocked(!terminal, io_mod.milliTimestamp(), limit_ms);
            entry.mutex.unlock(zio);
            if (terminal) break;
            if (input.cancel_flag) |flag| {
                if (flag.load(.seq_cst)) {
                    traceDroppedCrossing(
                        quiet_wait,
                        io_mod.milliTimestamp(),
                        last_output_ms,
                        limit_ms,
                        entry.execution_id,
                        "cancelled",
                    );
                    entry.cancel.store(true, .seq_cst);
                    self.joinEntry(entry);
                    const prepared = try self.prepareSnapshot(
                        alloc,
                        entry.execution_id,
                    );
                    published = true;
                    return prepared;
                }
            }
            const now_ms = io_mod.milliTimestamp();
            const elapsed = now_ms - started_ms;
            const step = quiet_notice.poll(quiet_wait, now_ms, last_output_ms, limit_ms);
            quiet_wait = step.wait;
            if (step.end == .ceiling) {
                quiet_crossed = step.crossed;
                yield_test_controls.holdTimedYield();
                break;
            }
            if (steerYieldDue(input.tool_yield_flag, started_ms, now_ms, yield_grace_ms)) {
                quiet_crossed = quiet_notice.crossedAt(quiet_wait, now_ms, last_output_ms, limit_ms);
                debug_trace.logf("managed-execution", "run yielded for steering execution={s} elapsed_ms={d}", .{ entry.execution_id, elapsed });
                break;
            }
            entry.waitForWorkerOrPoll(zio, poll_ms);
        }

        var prepared = try self.prepareSnapshot(alloc, entry.execution_id);
        if (quiet_crossed) prepared.snapshot.quiet_crossed = prepared.snapshot.quiet_notice;
        entry.mutex.lockUncancelable(zio);
        if (!entry.isTerminal()) entry.published_running = true;
        entry.mutex.unlock(zio);
        published = true;
        return prepared;
    }

    pub fn endNoticeId(self: *Runtime, execution_id: []const u8) ?u64 {
        const entry = self.acquireEntry(execution_id) orelse return null;
        defer self.releaseEntry(entry);
        const notice = entry.end_notice orelse return null;
        const zio = io_mod.getIo();
        entry.mutex.lockUncancelable(zio);
        defer entry.mutex.unlock(zio);
        if (entry.isTerminal()) return null;
        return notice.id;
    }

    pub fn registerTty(
        self: *Runtime,
        alloc: Allocator,
        input: TtyUpdate,
    ) !PreparedSnapshot {
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        if (self.shutting_down) {
            self.mutex.unlock(zio);
            return error.RuntimeStopping;
        }
        if (self.findEntryLocked(input.execution_id)) |existing| {
            if (input.capacity_reserved and self.pending_admissions != 0) {
                self.pending_admissions -= 1;
            }
            existing.active_operations += 1;
            self.mutex.unlock(zio);
            defer self.releaseEntry(existing);
            return self.updateTtyEntry(alloc, existing, input);
        }
        if (input.capacity_reserved) {
            if (self.pending_admissions == 0) {
                self.mutex.unlock(zio);
                return error.InvalidCapacityReservation;
            }
        } else if (contract.decideAdmission(
            self.liveCountLocked() + self.pending_admissions,
        ) == .capacity_exhausted) {
            self.mutex.unlock(zio);
            return error.ExecutionCapacityExceeded;
        }
        self.evictOldestTombstoneLocked();
        const slot = self.emptySlotLocked() orelse {
            self.mutex.unlock(zio);
            return error.ExecutionCapacityExceeded;
        };
        const entry = Entry.initTty(self, input) catch |err| {
            self.mutex.unlock(zio);
            return err;
        };
        entry.active_operations = 1;
        self.entries[slot] = entry;
        if (input.capacity_reserved) self.pending_admissions -= 1;
        self.mutex.unlock(zio);
        defer self.releaseEntry(entry);
        return self.prepareSnapshotForEntry(alloc, entry);
    }

    pub fn reserveTtyCapacity(self: *Runtime) !void {
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        defer self.mutex.unlock(zio);
        if (self.shutting_down) return error.RuntimeStopping;
        if (contract.decideAdmission(
            self.liveCountLocked() + self.pending_admissions,
        ) == .capacity_exhausted) {
            return error.ExecutionCapacityExceeded;
        }
        self.pending_admissions += 1;
    }

    pub fn releaseTtyCapacity(self: *Runtime) void {
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        defer self.mutex.unlock(zio);
        if (self.pending_admissions != 0) self.pending_admissions -= 1;
    }

    pub fn updateTty(
        self: *Runtime,
        alloc: Allocator,
        input: TtyUpdate,
    ) !PreparedSnapshot {
        const entry = self.acquireEntry(input.execution_id) orelse
            return error.ExecutionNotFound;
        defer self.releaseEntry(entry);
        return self.updateTtyEntry(alloc, entry, input);
    }

    pub fn observeTtyState(
        self: *Runtime,
        execution_id: []const u8,
        state: SnapshotState,
    ) void {
        const entry = self.acquireEntry(execution_id) orelse return;
        defer self.releaseEntry(entry);
        const zio = io_mod.getIo();
        entry.mutex.lockUncancelable(zio);
        if (entry.backend() != .tty or entry.backend_state == .tombstone) {
            entry.mutex.unlock(zio);
            return;
        }
        entry.state = contractStateFromSnapshot(state);
        entry.mutex.unlock(zio);
    }

    pub fn backendFor(
        self: *Runtime,
        execution_id: []const u8,
    ) ?contract.Backend {
        const entry = self.acquireEntry(execution_id) orelse return null;
        defer self.releaseEntry(entry);
        const zio = io_mod.getIo();
        entry.mutex.lockUncancelable(zio);
        defer entry.mutex.unlock(zio);
        return entry.backend();
    }

    pub fn captured_command_alloc(
        self: *Runtime,
        alloc: Allocator,
        execution_id: []const u8,
    ) Allocator.Error!?[]u8 {
        const entry = self.acquireEntry(execution_id) orelse return null;
        defer self.releaseEntry(entry);
        const zio = io_mod.getIo();
        entry.mutex.lockUncancelable(zio);
        defer entry.mutex.unlock(zio);
        if (entry.backend() != .captured) return null;
        return try alloc.dupe(u8, entry.command);
    }

    pub fn stateFor(
        self: *Runtime,
        execution_id: []const u8,
    ) ?SnapshotState {
        const entry = self.acquireEntry(execution_id) orelse return null;
        defer self.releaseEntry(entry);
        const zio = io_mod.getIo();
        entry.mutex.lockUncancelable(zio);
        defer entry.mutex.unlock(zio);
        return entry.statusSnapshot();
    }

    pub fn pendingOutputBytesFor(
        self: *Runtime,
        execution_id: []const u8,
    ) ?u64 {
        const entry = self.acquireEntry(execution_id) orelse return null;
        defer self.releaseEntry(entry);
        const zio = io_mod.getIo();
        entry.mutex.lockUncancelable(zio);
        defer entry.mutex.unlock(zio);
        return entry.pendingOutputBytes();
    }

    pub fn ttyCursorFor(
        self: *Runtime,
        execution_id: []const u8,
    ) ?TtyCursor {
        const entry = self.acquireEntry(execution_id) orelse return null;
        defer self.releaseEntry(entry);
        const zio = io_mod.getIo();
        entry.mutex.lockUncancelable(zio);
        defer entry.mutex.unlock(zio);
        return switch (entry.backend_state) {
            .tty => |tty| tty.cursor,
            .captured, .tombstone => null,
        };
    }

    pub fn refreshTty(
        self: *Runtime,
        input: TtyUpdate,
    ) !void {
        const entry = self.acquireEntry(input.execution_id) orelse
            return error.ExecutionNotFound;
        defer self.releaseEntry(entry);
        const zio = io_mod.getIo();
        entry.mutex.lockUncancelable(zio);
        defer entry.mutex.unlock(zio);
        try applyTtyUpdateLocked(entry, input);
    }

    pub fn retainedTerminalSnapshot(
        self: *Runtime,
        alloc: Allocator,
        execution_id: []const u8,
    ) !?PreparedSnapshot {
        const entry = self.acquireEntry(execution_id) orelse
            return error.ExecutionNotFound;
        defer self.releaseEntry(entry);
        const zio = io_mod.getIo();
        entry.mutex.lockUncancelable(zio);
        const tombstone = entry.backend_state == .tombstone;
        entry.mutex.unlock(zio);
        if (!tombstone) return null;
        return try self.prepareSnapshotForEntry(alloc, entry);
    }

    pub fn isTombstone(
        self: *Runtime,
        execution_id: []const u8,
    ) bool {
        const entry = self.acquireEntry(execution_id) orelse return false;
        defer self.releaseEntry(entry);
        const zio = io_mod.getIo();
        entry.mutex.lockUncancelable(zio);
        defer entry.mutex.unlock(zio);
        return entry.backend_state == .tombstone;
    }

    pub fn reserveExternalWait(
        self: *Runtime,
        execution_id: []const u8,
    ) !u64 {
        const entry = self.acquireEntry(execution_id) orelse
            return error.ExecutionNotFound;
        defer self.releaseEntry(entry);
        const waiter_id = self.nextReservationId();
        const zio = io_mod.getIo();
        entry.mutex.lockUncancelable(zio);
        defer entry.mutex.unlock(zio);
        if (entry.active_waiter != null or entry.delivery.reservation != null) {
            return error.ExecutionBusy;
        }
        entry.active_waiter = waiter_id;
        return waiter_id;
    }

    pub fn externalWaitPreempted(
        self: *Runtime,
        execution_id: []const u8,
        waiter_id: u64,
    ) bool {
        const entry = self.acquireEntry(execution_id) orelse return true;
        defer self.releaseEntry(entry);
        const zio = io_mod.getIo();
        entry.mutex.lockUncancelable(zio);
        defer entry.mutex.unlock(zio);
        return entry.preempted_waiter == waiter_id;
    }

    pub fn releaseExternalWait(
        self: *Runtime,
        execution_id: []const u8,
        waiter_id: u64,
    ) void {
        const entry = self.acquireEntry(execution_id) orelse return;
        defer self.releaseEntry(entry);
        self.clearActiveWaiter(entry, waiter_id);
    }

    pub fn preemptWait(
        self: *Runtime,
        execution_id: []const u8,
    ) void {
        const entry = self.acquireEntry(execution_id) orelse return;
        defer self.releaseEntry(entry);
        const zio = io_mod.getIo();
        entry.mutex.lockUncancelable(zio);
        if (entry.active_waiter) |waiter_id| {
            entry.preempted_waiter = waiter_id;
        }
        entry.mutex.unlock(zio);
    }

    pub fn wait(
        self: *Runtime,
        alloc: Allocator,
        execution_id: []const u8,
        wait_ceiling_ms: u32,
        cancel_flag: ?*std.atomic.Value(bool),
    ) !PreparedSnapshot {
        return self.waitOrYield(alloc, execution_id, wait_ceiling_ms, cancel_flag, null);
    }

    pub fn waitOrYield(
        self: *Runtime,
        alloc: Allocator,
        execution_id: []const u8,
        wait_ceiling_ms: u32,
        cancel_flag: ?*std.atomic.Value(bool),
        tool_yield_flag: ?*const std.atomic.Value(bool),
    ) !PreparedSnapshot {
        if (wait_ceiling_ms > contract.max_wait_ceiling_ms) {
            return error.InvalidWaitCeiling;
        }
        const entry = self.acquireEntry(execution_id) orelse return error.ExecutionNotFound;
        defer self.releaseEntry(entry);
        const zio = io_mod.getIo();
        const waiter_id = self.nextReservationId();
        entry.mutex.lockUncancelable(zio);
        const captured = entry.backend() == .captured;
        if (!captured) {
            entry.mutex.unlock(zio);
            return error.TtyEffectRequired;
        }
        if (entry.active_waiter != null or entry.delivery.reservation != null) {
            entry.mutex.unlock(zio);
            return error.ExecutionBusy;
        }
        entry.active_waiter = waiter_id;
        const limit_ms = quietLimitMs();
        const wait_started_ms = io_mod.milliTimestamp();
        const yield_grace_ms = if (tool_yield_flag != null) steerYieldGraceMs() else 0;
        var quiet_wait = quiet_notice.beginWait(wait_started_ms, entry.last_output_ms, wait_ceiling_ms, limit_ms);
        if (!quiet_wait.armed and entry.activity_sampled_output_ms != entry.last_output_ms) {
            entry.refreshActivityBaselineLocked(entry.last_output_ms);
        }
        entry.mutex.unlock(zio);
        defer self.clearActiveWaiter(entry, waiter_id);
        const poll_ms = capturedWaitPollMs();
        var quiet_crossed = false;
        while (true) {
            entry.mutex.lockUncancelable(zio);
            const terminal = entry.isTerminal();
            const preempted = entry.preempted_waiter == waiter_id;
            const last_output_ms = entry.last_output_ms;
            entry.maybeRefreshActivityBaselineLocked(!terminal and !preempted, io_mod.milliTimestamp(), limit_ms);
            entry.mutex.unlock(zio);
            if (preempted) {
                traceDroppedCrossing(
                    quiet_wait,
                    io_mod.milliTimestamp(),
                    last_output_ms,
                    limit_ms,
                    execution_id,
                    "preempted",
                );
                return error.WaitPreempted;
            }
            if (terminal) break;
            if (cancel_flag) |flag| {
                if (flag.load(.seq_cst)) {
                    traceDroppedCrossing(
                        quiet_wait,
                        io_mod.milliTimestamp(),
                        last_output_ms,
                        limit_ms,
                        execution_id,
                        "cancelled",
                    );
                    return error.Cancelled;
                }
            }
            const now_ms = io_mod.milliTimestamp();
            if (steerYieldDue(tool_yield_flag, wait_started_ms, now_ms, yield_grace_ms)) {
                quiet_crossed = quiet_notice.crossedAt(quiet_wait, now_ms, last_output_ms, limit_ms);
                debug_trace.logf("managed-execution", "wait yielded for steering execution={s} elapsed_ms={d}", .{ execution_id, now_ms - wait_started_ms });
                break;
            }
            const step = quiet_notice.poll(quiet_wait, now_ms, last_output_ms, limit_ms);
            quiet_wait = step.wait;
            if (step.end == .ceiling) {
                quiet_crossed = step.crossed;
                break;
            }
            entry.waitForWorkerOrPoll(zio, poll_ms);
        }
        var prepared = try self.prepareSnapshotForEntry(alloc, entry);
        if (quiet_crossed) prepared.snapshot.quiet_crossed = prepared.snapshot.quiet_notice;
        return prepared;
    }

    pub fn takeHostNote(self: *Runtime, execution_id: []const u8) ?HostNote {
        const entry = self.acquireEntry(execution_id) orelse return null;
        defer self.releaseEntry(entry);
        const zio = io_mod.getIo();
        entry.mutex.lockUncancelable(zio);
        defer entry.mutex.unlock(zio);
        const note = entry.host_note;
        entry.host_note = null;
        return note;
    }

    pub fn takeHostNoteAtEnd(self: *Runtime, execution_id: []const u8, state: SnapshotState) ?HostNote {
        if (std.meta.activeTag(state) == .running) return null;
        return self.takeHostNote(execution_id);
    }

    pub fn stop(
        self: *Runtime,
        alloc: Allocator,
        execution_id: []const u8,
        force: bool,
    ) !PreparedSnapshot {
        return self.stop_with_ceiling(
            alloc,
            execution_id,
            force,
            captured_stop_settle_timeout_ms,
        );
    }

    fn stop_with_ceiling(
        self: *Runtime,
        alloc: Allocator,
        execution_id: []const u8,
        force: bool,
        settle_timeout_ms: i64,
    ) !PreparedSnapshot {
        const entry = self.acquireEntry(execution_id) orelse return error.ExecutionNotFound;
        defer self.releaseEntry(entry);
        const zio = io_mod.getIo();
        entry.mutex.lockUncancelable(zio);
        if (entry.backend() != .captured) {
            entry.mutex.unlock(zio);
            return error.TtyEffectRequired;
        }
        if (!entry.isTerminal()) {
            const next = contract.transition(entry.state, entry.barrier, .stop_requested);
            entry.state = next.state;
            entry.barrier = next.barrier;
            if (force and !entry.force_cancel.load(.seq_cst)) entry.host_note = forceStopNote(entry.placement);
            if (force) entry.force_cancel.store(true, .seq_cst);
            entry.cancel.store(true, .seq_cst);
            if (entry.active_waiter) |waiter_id| {
                entry.preempted_waiter = waiter_id;
            }
        }
        entry.mutex.unlock(zio);
        const started_ms = io_mod.milliTimestamp();
        const poll_ms = capturedWaitPollMs();
        while (true) {
            entry.mutex.lockUncancelable(zio);
            const terminal = entry.isTerminal();
            entry.mutex.unlock(zio);
            if (terminal) break;
            const now_ms = io_mod.milliTimestamp();
            if (stop_wait_expired(started_ms, now_ms, settle_timeout_ms)) {
                debug_trace.logf(
                    "core",
                    "managed execution stop became lost boundary=settle_deadline execution_id={s} force={s}",
                    .{ execution_id, if (force) "true" else "false" },
                );
                var prepared = try self.prepareSnapshotForEntry(alloc, entry);
                if (prepared.snapshot.state == .running) {
                    prepared.snapshot.state = .lost;
                    prepared.snapshot.output_incomplete = true;
                    prepared.snapshot.running_ms = null;
                    prepared.snapshot.quiet_ms = null;
                    prepared.snapshot.quiet_notice = false;
                    if (prepared.snapshot.error_name) |name| alloc.free(name);
                    prepared.snapshot.error_name = try alloc.dupe(
                        u8,
                        "StopSettlementTimedOut",
                    );
                }
                return prepared;
            }
            entry.waitForWorkerOrPoll(zio, poll_ms);
        }
        return self.prepareSnapshotForEntry(alloc, entry);
    }

    pub fn list(self: *Runtime, alloc: Allocator) ![]ListItem {
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        defer self.mutex.unlock(zio);
        var result: std.ArrayList(ListItem) = .empty;
        errdefer {
            for (result.items) |*item| item.deinit(alloc);
            result.deinit(alloc);
        }
        for (self.entries) |candidate| {
            const entry = candidate orelse continue;
            entry.mutex.lockUncancelable(zio);
            defer entry.mutex.unlock(zio);
            if (entry.isTerminal() and
                (entry.backend() != .tty or entry.backend_state == .tombstone))
            {
                continue;
            }
            try result.append(alloc, .{
                .execution_id = try alloc.dupe(u8, entry.execution_id),
                .command = try alloc.dupe(u8, entry.command),
                .state = entry.statusSnapshot(),
                .backend = entry.backend(),
                .persistence = entry.persistence(),
            });
        }
        return result.toOwnedSlice(alloc);
    }

    pub fn markSteeringDetached(
        self: *Runtime,
        execution_id: []const u8,
        turn_id: u64,
    ) void {
        const entry = self.acquireEntry(execution_id) orelse return;
        defer self.releaseEntry(entry);
        const zio = io_mod.getIo();
        entry.mutex.lockUncancelable(zio);
        defer entry.mutex.unlock(zio);
        if (entry.isTerminal()) return;
        entry.steering_detached_turn_id = turn_id;
    }

    pub fn takeSteeringDetached(
        self: *Runtime,
        alloc: Allocator,
        turn_id: u64,
    ) Allocator.Error![][]u8 {
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        defer self.mutex.unlock(zio);
        var result: std.ArrayList([]u8) = .empty;
        errdefer {
            for (result.items) |id| alloc.free(id);
            result.deinit(alloc);
        }
        for (self.entries) |candidate| {
            const entry = candidate orelse continue;
            entry.mutex.lockUncancelable(zio);
            defer entry.mutex.unlock(zio);
            const marked = entry.steering_detached_turn_id orelse continue;
            if (marked != turn_id) continue;
            if (entry.isTerminal()) {
                entry.steering_detached_turn_id = null;
                continue;
            }
            try result.ensureUnusedCapacity(alloc, 1);
            result.appendAssumeCapacity(try alloc.dupe(u8, entry.execution_id));
            entry.steering_detached_turn_id = null;
        }
        return result.toOwnedSlice(alloc);
    }

    pub fn commitDelivery(
        self: *Runtime,
        execution_id: []const u8,
        reservation_id: u64,
    ) !void {
        const entry = self.acquireEntry(execution_id) orelse return error.ExecutionNotFound;
        defer self.releaseEntry(entry);
        return self.commitEntryDelivery(entry, reservation_id);
    }

    fn commitEntryDelivery(
        self: *Runtime,
        entry: *Entry,
        reservation_id: u64,
    ) !void {
        const zio = io_mod.getIo();
        entry.mutex.lockUncancelable(zio);
        const reservation = entry.delivery.reservation orelse {
            entry.mutex.unlock(zio);
            return error.UnknownReservation;
        };
        const next = entry.delivery.commit(reservation_id) catch |err| {
            entry.mutex.unlock(zio);
            return err;
        };
        entry.removeDeliveredOutput(reservation.range.end - reservation.range.start) catch |err| {
            entry.mutex.unlock(zio);
            return err;
        };
        entry.delivery = next;
        entry.output_truncated = entry.output_dropped != 0;
        const terminal = entry.isTerminal();
        const should_remove = terminal and !entry.published_running;
        if (terminal and entry.published_running) self.clearAuthorityLocked(entry);
        entry.mutex.unlock(zio);
        if (should_remove) self.markDelete(entry);
    }

    pub fn cancelDelivery(
        self: *Runtime,
        execution_id: []const u8,
        reservation_id: u64,
    ) !void {
        const entry = self.acquireEntry(execution_id) orelse return error.ExecutionNotFound;
        defer self.releaseEntry(entry);
        return self.cancelEntryDelivery(entry, reservation_id);
    }

    fn cancelEntryDelivery(
        _: *Runtime,
        entry: *Entry,
        reservation_id: u64,
    ) !void {
        const zio = io_mod.getIo();
        entry.mutex.lockUncancelable(zio);
        defer entry.mutex.unlock(zio);
        entry.delivery = try entry.delivery.cancel(reservation_id);
    }

    pub fn commitReservation(
        self: *Runtime,
        reservation_id: u64,
    ) !void {
        const entry = self.acquireEntryForReservation(reservation_id) orelse
            return error.UnknownReservation;
        defer self.releaseEntry(entry);
        return self.commitEntryDelivery(entry, reservation_id);
    }

    pub fn cancelReservation(
        self: *Runtime,
        reservation_id: u64,
    ) !void {
        const entry = self.acquireEntryForReservation(reservation_id) orelse
            return error.UnknownReservation;
        defer self.releaseEntry(entry);
        return self.cancelEntryDelivery(entry, reservation_id);
    }

    pub fn shutdown(self: *Runtime) void {
        self.stopAllAndJoin(.cooperative);
    }

    pub fn terminateForProcessExit(self: *Runtime) void {
        self.stopAllAndJoin(.force);
    }

    const StopMode = enum { cooperative, force };

    pub fn startBackground(
        self: *Runtime,
        function: anytype,
        args: std.meta.ArgsTuple(@TypeOf(function)),
    ) error{ RuntimeStopping, ConcurrencyUnavailable }!void {
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        defer self.mutex.unlock(zio);
        if (self.shutting_down) return error.RuntimeStopping;
        return self.background.concurrent(zio, function, args);
    }

    pub fn backgroundCancelFlag(self: *Runtime) *std.atomic.Value(bool) {
        return &self.background_cancel;
    }

    pub fn backgroundCancelled(self: *const Runtime) bool {
        return self.background_cancel.load(.acquire);
    }

    pub fn hasRunningExecution(self: *Runtime) bool {
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        defer self.mutex.unlock(zio);
        if (self.pending_admissions > 0) return true;
        for (self.entries) |candidate| {
            const entry = candidate orelse continue;
            entry.mutex.lockUncancelable(zio);
            const running = !entry.isTerminal();
            entry.mutex.unlock(zio);
            if (running) return true;
        }
        return false;
    }

    fn stopAllAndJoin(self: *Runtime, mode: StopMode) void {
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        if (self.shutting_down) {
            self.mutex.unlock(zio);
            return;
        }
        self.shutting_down = true;
        if (mode == .force) self.background_cancel.store(true, .release);
        var live: [contract.max_live_entries]*Entry = undefined;
        var live_len: usize = 0;
        for (self.entries) |candidate| {
            const entry = candidate orelse continue;
            entry.mutex.lockUncancelable(zio);
            if (!entry.isTerminal()) {
                if (mode == .force) entry.force_cancel.store(true, .seq_cst);
                entry.cancel.store(true, .seq_cst);
                entry.start_gate.set(zio);
                live[live_len] = entry;
                live_len += 1;
            }
            entry.mutex.unlock(zio);
        }
        self.mutex.unlock(zio);
        self.background.await(zio) catch |err| debug_trace.logf(
            "shell",
            "background command work awaited at shutdown err={s}",
            .{@errorName(err)},
        );
        for (live[0..live_len]) |entry| self.joinEntry(entry);
    }

    const AdmissionResult = struct {
        entry: *Entry,
        created: bool,
    };

    fn admitCaptured(self: *Runtime, input: StartCapturedInput) !AdmissionResult {
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        defer self.mutex.unlock(zio);
        if (self.shutting_down) return error.RuntimeStopping;
        if (self.findEntryLocked(input.execution_id)) |existing| {
            if (!existing.matchesCapturedInput(input)) {
                return error.ExecutionIdentityConflict;
            }
            return .{ .entry = existing, .created = false };
        }
        const live_count = self.liveCountLocked() + self.pending_admissions;
        if (contract.decideAdmission(live_count) == .capacity_exhausted) {
            return error.ExecutionCapacityExceeded;
        }
        self.evictOldestTombstoneLocked();
        const slot = self.emptySlotLocked() orelse return error.ExecutionCapacityExceeded;
        const entry = try Entry.init(self, input);
        self.entries[slot] = entry;
        if (comptime builtin.single_threaded) {
            self.entries[slot] = null;
            entry.deinit();
            return error.ManagedExecutionUnavailable;
        } else {
            entry.thread = std.Thread.spawn(.{}, Entry.workerMain, .{entry}) catch |err| {
                self.entries[slot] = null;
                entry.deinit();
                return err;
            };
        }
        const next = contract.transition(entry.state, entry.barrier, .child_started);
        entry.state = next.state;
        entry.barrier = next.barrier;
        return .{ .entry = entry, .created = true };
    }

    fn prepareSnapshot(
        self: *Runtime,
        alloc: Allocator,
        execution_id: []const u8,
    ) !PreparedSnapshot {
        const entry = self.acquireEntry(execution_id) orelse return error.ExecutionNotFound;
        defer self.releaseEntry(entry);
        return self.prepareSnapshotForEntry(alloc, entry);
    }

    fn prepareSnapshotForEntry(
        self: *Runtime,
        alloc: Allocator,
        entry: *Entry,
    ) !PreparedSnapshot {
        const reservation_id = self.nextReservationId();
        const zio = io_mod.getIo();
        entry.mutex.lockUncancelable(zio);
        defer entry.mutex.unlock(zio);
        entry.delivery = try entry.delivery.prepare(
            reservation_id,
            entry.delivery.committed + entry.pendingOutputBytes(),
        );
        errdefer entry.delivery = entry.delivery.cancel(reservation_id) catch entry.delivery;
        const metadata = if (entry.result) |result|
            result.command_result orelse return error.InvalidCommandResult
        else
            null;
        const execution_id = try alloc.dupe(u8, entry.execution_id);
        errdefer alloc.free(execution_id);
        const command = try alloc.dupe(u8, entry.command);
        errdefer alloc.free(command);
        const cwd = try alloc.dupe(u8, entry.cwd);
        errdefer alloc.free(cwd);
        const output_delta = try entry.outputDeltaAlloc(alloc);
        errdefer alloc.free(output_delta);
        const output_file = if (entry.output_handle) |handle|
            try alloc.dupe(u8, handle)
        else
            null;
        errdefer if (output_file) |value| alloc.free(value);
        const error_name = if (entry.error_name) |name|
            try alloc.dupe(u8, name)
        else
            null;
        const times = if (entry.backend() == .captured)
            quiet_notice.timesFor(
                !entry.isTerminal(),
                io_mod.milliTimestamp(),
                entry.started_ms,
                entry.last_output_ms,
                quietLimitMs(),
            )
        else
            null;
        const quiet_activity: quiet_notice.Activity = if (times) |value|
            if (value.notice) entry.sampleQuietActivityLocked(entry.last_output_ms) else .{}
        else
            .{};
        return .{
            .reservation_id = reservation_id,
            .snapshot = .{
                .execution_id = execution_id,
                .command = command,
                .cwd = cwd,
                .retained = entry.published_running or !entry.isTerminal(),
                .state = entry.statusSnapshot(),
                .backend = entry.backend(),
                .persistence = entry.persistence(),
                .output_delta = output_delta,
                .output_truncated = entry.output_truncated or
                    if (metadata) |value| value.truncated else false,
                .output_incomplete = entry.output_incomplete or
                    if (metadata) |value| value.output_incomplete else false,
                .duration_ms = if (metadata) |value| value.duration_ms else null,
                .output_file = output_file,
                .output_framed_bytes = entry.output_framed_bytes,
                .stdout_bytes = if (metadata) |value|
                    value.stdout_bytes
                else
                    entry.stdout_bytes,
                .stderr_bytes = if (metadata) |value|
                    value.stderr_bytes
                else
                    entry.stderr_bytes,
                .error_name = error_name,
                .running_ms = if (times) |value| value.running_ms else null,
                .quiet_ms = if (times) |value| value.quiet_ms else null,
                .quiet_notice = if (times) |value| value.notice else false,
                .quiet_activity = quiet_activity,
            },
        };
    }

    fn updateTtyEntry(
        self: *Runtime,
        alloc: Allocator,
        entry: *Entry,
        input: TtyUpdate,
    ) !PreparedSnapshot {
        const zio = io_mod.getIo();
        entry.mutex.lockUncancelable(zio);
        if (entry.backend() != .tty or entry.backend_state == .tombstone) {
            entry.mutex.unlock(zio);
            return error.InvalidBackend;
        }
        applyTtyUpdateLocked(entry, input) catch |err| {
            entry.mutex.unlock(zio);
            return err;
        };
        entry.mutex.unlock(zio);
        return self.prepareSnapshotForEntry(alloc, entry);
    }

    fn nextReservationId(self: *Runtime) u64 {
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        defer self.mutex.unlock(zio);
        const result = self.next_reservation_id;
        self.next_reservation_id +%= 1;
        if (self.next_reservation_id == 0) self.next_reservation_id = 1;
        return result;
    }

    fn clearActiveWaiter(
        _: *Runtime,
        entry: *Entry,
        waiter_id: u64,
    ) void {
        const zio = io_mod.getIo();
        entry.mutex.lockUncancelable(zio);
        if (entry.active_waiter == waiter_id) entry.active_waiter = null;
        if (entry.preempted_waiter == waiter_id) entry.preempted_waiter = null;
        entry.mutex.unlock(zio);
    }

    fn cancelUnpublished(self: *Runtime, execution_id: []const u8) void {
        const entry = self.acquireEntry(execution_id) orelse return;
        entry.cancel.store(true, .seq_cst);
        entry.start_gate.set(io_mod.getIo());
        self.joinEntry(entry);
        self.markDelete(entry);
        self.releaseEntry(entry);
    }

    fn acquireEntry(self: *Runtime, execution_id: []const u8) ?*Entry {
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        defer self.mutex.unlock(zio);
        const entry = self.findEntryLocked(execution_id) orelse return null;
        entry.active_operations += 1;
        return entry;
    }

    fn acquireEntryForReservation(
        self: *Runtime,
        reservation_id: u64,
    ) ?*Entry {
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        defer self.mutex.unlock(zio);
        for (self.entries) |candidate| {
            const entry = candidate orelse continue;
            entry.mutex.lockUncancelable(zio);
            const matches = if (entry.delivery.reservation) |reservation|
                reservation.waiter_id == reservation_id
            else
                false;
            entry.mutex.unlock(zio);
            if (matches) {
                entry.active_operations += 1;
                return entry;
            }
        }
        return null;
    }

    fn releaseEntry(self: *Runtime, entry: *Entry) void {
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        std.debug.assert(entry.active_operations > 0);
        entry.active_operations -= 1;
        const destroy = entry.active_operations == 0 and entry.pending_delete;
        if (destroy) self.removeEntryLocked(entry);
        self.mutex.unlock(zio);
        if (destroy) {
            self.joinEntry(entry);
            entry.deinit();
        }
    }

    fn markDelete(self: *Runtime, entry: *Entry) void {
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        entry.pending_delete = true;
        self.mutex.unlock(zio);
    }

    fn clearAuthorityLocked(self: *Runtime, entry: *Entry) void {
        if (entry.backend_state == .tombstone) return;
        self.joinEntry(entry);
        switch (entry.backend_state) {
            .captured => |*captured| captured.route.deinit(entry.arena.allocator()),
            .tty => {},
            .tombstone => unreachable,
        }
        if (entry.replay_capture) |capture| {
            capture.releaseRetained(entry.arena.allocator());
            entry.replay_capture = null;
        }
        deinitReplayCapability(self, entry.replay_capability);
        entry.replay_capability = null;
        entry.backend_state = .tombstone;
        entry.tombstone_sequence.store(
            self.next_tombstone_sequence.fetchAdd(1, .seq_cst),
            .seq_cst,
        );
    }

    fn joinEntry(_: *Runtime, entry: *Entry) void {
        const zio = io_mod.getIo();
        entry.join_mutex.lockUncancelable(zio);
        defer entry.join_mutex.unlock(zio);
        if (entry.thread) |thread| {
            thread.join();
            entry.thread = null;
        }
    }

    fn findEntryLocked(self: *Runtime, execution_id: []const u8) ?*Entry {
        for (self.entries) |candidate| {
            const entry = candidate orelse continue;
            if (std.mem.eql(u8, entry.execution_id, execution_id)) return entry;
        }
        return null;
    }

    fn liveCountLocked(self: *Runtime) usize {
        var count: usize = 0;
        const zio = io_mod.getIo();
        for (self.entries) |candidate| {
            const entry = candidate orelse continue;
            entry.mutex.lockUncancelable(zio);
            if (entry.backend_state != .tombstone) count += 1;
            entry.mutex.unlock(zio);
        }
        return count;
    }

    fn emptySlotLocked(self: *Runtime) ?usize {
        for (self.entries, 0..) |entry, index| {
            if (entry == null) return index;
        }
        return null;
    }

    fn evictOldestTombstoneLocked(self: *Runtime) void {
        var tombstone_count: usize = 0;
        var oldest: ?*Entry = null;
        for (self.entries) |candidate| {
            const entry = candidate orelse continue;
            if (entry.backend_state != .tombstone) continue;
            tombstone_count += 1;
            if (entry.active_operations != 0) continue;
            if (oldest == null or
                entry.tombstone_sequence.load(.seq_cst) <
                    oldest.?.tombstone_sequence.load(.seq_cst))
            {
                oldest = entry;
            }
        }
        if (tombstone_count < contract.max_tombstones) return;
        const entry = oldest orelse return;
        self.removeEntryLocked(entry);
        entry.deinit();
    }

    fn removeEntryLocked(self: *Runtime, entry: *Entry) void {
        for (&self.entries) |*slot| {
            if (slot.* != entry) continue;
            slot.* = null;
            return;
        }
        unreachable;
    }
};

fn applyTtyUpdateLocked(entry: *Entry, input: TtyUpdate) !void {
    const tty = switch (entry.backend_state) {
        .tty => |*value| value,
        .captured, .tombstone => return error.InvalidBackend,
    };
    if (input.next_cursor) |cursor| {
        try cursor.validate();
        if (cursor.segment < tty.cursor.segment or
            (cursor.segment == tty.cursor.segment and
                cursor.offset < tty.cursor.offset))
        {
            return error.InvalidTtyCursor;
        }
        tty.cursor = cursor;
    }
    if (!entry.state.isTerminal()) {
        entry.state = contractStateFromSnapshot(input.state);
    }
    entry.published_running = entry.published_running or input.published_running;
    const replay_output = input.replay_output orelse input.output;
    if (replay_output.len != 0) {
        entry.stdout_bytes +|= replay_output.len;
        if (entry.replay_capture) |capture| {
            capture.appendAccepted(
                entry.arena.allocator(),
                .stdout,
                replay_output,
            );
        }
    }
    try entry.appendBoundedOutput(input.output);
    entry.output_truncated = entry.output_truncated or input.output_incomplete;
    entry.output_incomplete = entry.output_incomplete or input.output_incomplete;
    if (input.error_name) |error_name| {
        entry.error_name = try entry.arena.allocator().dupe(u8, error_name);
    }
    if (entry.isTerminal()) entry.finalizeReplayLocked();
}

fn withoutCutSequence(text: []const u8) []const u8 {
    var start = text.len;
    while (start > 0 and text.len - start < 4) {
        start -= 1;
        if (text[start] & 0b1100_0000 == 0b1000_0000) continue;
        const sequence_len = std.unicode.utf8ByteSequenceLength(text[start]) catch return text;
        return if (text.len - start < sequence_len) text[0..start] else text;
    }
    return text;
}

fn optionalStringEql(left: ?[]const u8, right: ?[]const u8) bool {
    if ((left == null) != (right == null)) return false;
    if (left) |value| return std.mem.eql(u8, value, right.?);
    return true;
}

fn duplicateReplayCapability(
    runtime: *Runtime,
    source: ?*const session_child_store.SessionChildCapability,
) !?*session_child_store.SessionChildCapability {
    const value = source orelse return null;
    const owned = try runtime.alloc.create(
        session_child_store.SessionChildCapability,
    );
    errdefer runtime.alloc.destroy(owned);
    owned.* = try value.duplicate(runtime.alloc);
    return owned;
}

fn deinitReplayCapability(
    runtime: *Runtime,
    capability: ?*session_child_store.SessionChildCapability,
) void {
    const value = capability orelse return;
    value.deinit();
    runtime.alloc.destroy(value);
}

fn dupeEnvironment(
    alloc: Allocator,
    environment: command_environment.Environment,
) !command_environment.Environment {
    return switch (environment) {
        .legacy => .legacy,
        .workspace_clean => .workspace_clean,
        .clean => |path| .{ .clean = try alloc.dupe(u8, path) },
        .user => |path| .{ .user = try alloc.dupe(u8, path) },
    };
}

pub fn admittedFingerprint(
    authority: command_admission.CommandExecutionAuthority,
) command_admission.AdmissionFingerprint {
    return switch (authority) {
        .direct_only => |fingerprint| fingerprint,
        .shell_allowed => |shell| shell.fingerprint,
    };
}

fn entryCommandContext(
    owned: Allocator,
    input: StartCapturedInput,
    command: []const u8,
    cwd: []const u8,
    environment: command_environment.Environment,
) !command_admission.CommandContext {
    var command_ctx: command_admission.CommandContext = .{
        .command = command,
        .resolved_cwd = cwd,
        .target_os = builtin.target.os.tag,
        .environment = environment,
    };
    command_ctx.timeout_ms = input.timeout_ms;
    const approved = admittedFingerprint(input.authority);
    if (approved.placement == .local) return command_ctx;
    command_ctx.placement = approved.placement;
    if (approved.placement_profile) |name| {
        command_ctx.placement_profile = try owned.dupe(u8, name);
    }
    if (comptime !host_target.is_wasm) {
        if (input.sandbox) |source| command_ctx.sandbox = try dupeLaunch(owned, source);
    }
    return command_ctx;
}

fn dupeLaunch(alloc: Allocator, source: *const sandbox_launch.Launch) !*const sandbox_launch.Launch {
    const copy = try alloc.create(sandbox_launch.Launch);
    copy.* = try sandbox_launch.duplicateLaunch(source, alloc);
    return copy;
}

fn rebindAuthority(
    authority: command_admission.CommandExecutionAuthority,
    command_ctx: command_admission.CommandContext,
) command_admission.CommandExecutionAuthority {
    return switch (authority) {
        .direct_only => .{ .direct_only = .init(command_ctx) },
        .shell_allowed => |shell| .{ .shell_allowed = .{
            .fingerprint = .init(command_ctx),
            .source = shell.source,
            .grant_epoch = shell.grant_epoch,
        } },
    };
}

fn statusFromResult(
    execution_id: []const u8,
    result: command_contract.RunCommandResult,
) command_contract.CommandStatus {
    const command = result.command_result orelse {
        debug_trace.logf(
            "core",
            "managed execution termination indeterminate boundary=missing_command_result execution_id={s}",
            .{execution_id},
        );
        return .indeterminate;
    };
    if (command.termination_indeterminate) {
        debug_trace.logf(
            "core",
            "managed execution termination indeterminate boundary=command_result execution_id={s}",
            .{execution_id},
        );
        return .indeterminate;
    }
    if (command.exit_code) |code| return .{ .exit_code = code };
    if (command.signal) |signal| return .{ .signal = signal };
    return .finished;
}

fn state_for_worker_error(err: anyerror, current: contract.State) contract.State {
    if (err == error.TimeoutExpired) return .{ .stopped = null };
    if (err == error.CancelledBeforeExecution and current == .stopping) return .{ .stopped = null };
    return .lost;
}

const GatedRoute = enum {
    shell,
    direct,

    fn command(route: GatedRoute) []const u8 {
        return switch (route) {
            .shell => "trap '' TERM; printf ran",
            .direct => "printf ran",
        };
    }
};

fn stop_wait_expired(started_ms: i64, now_ms: i64, settle_timeout_ms: i64) bool {
    return now_ms >= started_ms and
        now_ms - started_ms >= settle_timeout_ms;
}

fn contractStateFromSnapshot(state: SnapshotState) contract.State {
    return switch (state) {
        .running => .running,
        .completed => |status| .{ .completed = status },
        .stopped => |status| .{ .stopped = status },
        .lost => .lost,
    };
}
