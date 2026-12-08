const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const testing_pid = @import("../shared/testing_pid.zig");
const builtin = @import("builtin");
const host_target = @import("../hosts/target.zig");
const contracts = @import("contracts.zig");
const operation = @import("operation.zig");
const native_session = @import("native_session.zig");
const terminal_store = @import("store.zig");
const io_mod = @import("../shared/io.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const process_group = @import("../shared/process_group.zig");
const json_decode = @import("../shared/json_decode.zig");
const process_provider_mod = @import(
    "../execution/process_provider.zig",
);
const process_identity = @import("../execution/process_identity.zig");
const process_tree = @import("../execution/process_tree.zig");
const ui_projection = @import("ui_projection.zig");

const Allocator = std.mem.Allocator;
const max_active_requests: usize = 32;
const queue_capacity: usize = 16;
const outcome_capacity: usize = 32;
const desired_file_descriptor_limit: u64 = 1024;

pub const AdmissionError =
    contracts.RequestValidationError ||
    Allocator.Error ||
    error{
        DuplicateCorrelation,
        QueueFull,
        RuntimeStopping,
        TerminalUnavailable,
        WorkerStartFailed,
        InvalidCorrelationId,
    };

pub const CompletionKind = enum {
    response,
    cancelled,
    disconnected,
    unavailable,
};

const OwnedResponse = struct {
    alloc: Allocator,
    value: contracts.OwnedResult,
};

pub const Completion = struct {
    kind: CompletionKind,
    correlation_id: ?contracts.CorrelationId = null,
    response: ?OwnedResponse = null,

    pub fn deinit(self: *Completion) void {
        if (self.response) |*response| response.value.deinit(response.alloc);
        self.* = undefined;
    }
};

const Intent = struct {
    correlation_id: contracts.CorrelationId,
    request: contracts.OwnedActionRequest,

    fn deinit(self: *Intent, alloc: Allocator) void {
        self.request.deinit(alloc);
        self.* = undefined;
    }
};

const Queue = struct {
    values: [queue_capacity]?Intent = @splat(null),
    len: usize = 0,

    fn admit(self: *Queue, intent: Intent, stopping: bool) AdmissionError!void {
        if (stopping) return error.RuntimeStopping;
        if (self.len >= self.values.len) return error.QueueFull;
        self.values[self.len] = intent;
        self.len += 1;
    }

    fn take(self: *Queue) ?Intent {
        return self.removeAt(0);
    }

    fn cancel(
        self: *Queue,
        correlation_id: contracts.CorrelationId,
    ) ?Intent {
        for (self.values[0..self.len], 0..) |entry, index| {
            const intent = entry.?;
            if (intent.correlation_id.value != correlation_id.value) continue;
            return self.removeAt(index);
        }
        return null;
    }

    fn removeAt(self: *Queue, index: usize) ?Intent {
        if (index >= self.len) return null;
        const intent = self.values[index].?;
        var shift_index = index;
        while (shift_index + 1 < self.len) : (shift_index += 1) {
            self.values[shift_index] = self.values[shift_index + 1];
        }
        self.len -= 1;
        self.values[self.len] = null;
        return intent;
    }
};

const CompletionSink = struct {
    values: [outcome_capacity]?Completion = @splat(null),
    len: usize = 0,
    correlated_len: usize = 0,

    fn push(self: *CompletionSink, completion: Completion) void {
        std.debug.assert(completion.correlation_id != null);
        std.debug.assert(self.correlated_len < outcome_capacity);
        self.correlated_len += 1;
        std.debug.assert(self.len < self.values.len);
        self.values[self.len] = completion;
        self.len += 1;
    }

    fn take(self: *CompletionSink) ?Completion {
        return self.removeAt(0);
    }

    fn takeForCorrelation(
        self: *CompletionSink,
        correlation_id: contracts.CorrelationId,
    ) ?Completion {
        for (self.values[0..self.len], 0..) |entry, index| {
            const completion = entry.?;
            const candidate = completion.correlation_id orelse continue;
            if (candidate.value == correlation_id.value) {
                return self.removeAt(index);
            }
        }
        return null;
    }

    fn removeAt(self: *CompletionSink, index: usize) ?Completion {
        if (index >= self.len) return null;
        const completion = self.values[index].?;
        var shift_index = index;
        while (shift_index + 1 < self.len) : (shift_index += 1) {
            self.values[shift_index] = self.values[shift_index + 1];
        }
        self.len -= 1;
        self.values[self.len] = null;
        self.correlated_len -= 1;
        return completion;
    }
};

const PendingRequests = struct {
    values: [outcome_capacity]?contracts.CorrelationId = @splat(null),

    fn add(
        self: *PendingRequests,
        correlation_id: contracts.CorrelationId,
    ) error{ DuplicateCorrelation, CapacityExceeded }!void {
        correlation_id.validate() catch return error.DuplicateCorrelation;
        var free_index: ?usize = null;
        for (self.values, 0..) |entry, index| {
            if (entry) |existing| {
                if (existing.value == correlation_id.value) {
                    return error.DuplicateCorrelation;
                }
            } else if (free_index == null) {
                free_index = index;
            }
        }
        self.values[free_index orelse return error.CapacityExceeded] = correlation_id;
    }

    fn contains(
        self: *const PendingRequests,
        correlation_id: contracts.CorrelationId,
    ) bool {
        for (self.values) |entry| {
            if (entry) |existing| {
                if (existing.value == correlation_id.value) return true;
            }
        }
        return false;
    }

    fn remove(
        self: *PendingRequests,
        correlation_id: contracts.CorrelationId,
    ) bool {
        for (&self.values) |*entry| {
            const existing = entry.* orelse continue;
            if (existing.value != correlation_id.value) continue;
            entry.* = null;
            return true;
        }
        return false;
    }
};

const OrderedMutations = struct {
    mutex: std.Io.Mutex = .init,
    changed: std.Io.Condition = .init,
    next_ticket: u64 = 0,
    serving_ticket: u64 = 0,

    fn issue(self: *OrderedMutations) u64 {
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        defer self.mutex.unlock(zio);
        const ticket = self.next_ticket;
        self.next_ticket += 1;
        return ticket;
    }

    fn wait(self: *OrderedMutations, ticket: u64) void {
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        defer self.mutex.unlock(zio);
        while (self.serving_ticket != ticket) {
            self.changed.waitUncancelable(zio, &self.mutex);
        }
    }

    fn complete(self: *OrderedMutations, ticket: u64) void {
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        defer self.mutex.unlock(zio);
        std.debug.assert(self.serving_ticket == ticket);
        self.serving_ticket += 1;
        self.changed.broadcast(zio);
    }
};

const Backend = struct {
    store: terminal_store.ProfileStore,
    registry: native_session.Registry,
    owner_identity_bytes: [terminal_store.max_owner_identity_bytes]u8,
    process_owner: contracts.ProcessOwner,
    open_node: std.DoublyLinkedList.Node = .{},
};

const open_backends = struct {
    var mutex: std.Io.Mutex = .init;
    var list: std.DoublyLinkedList = .{};
};

pub fn closeEveryTerminal() void {
    const zio = io_mod.getIo();
    open_backends.mutex.lockUncancelable(zio);
    defer open_backends.mutex.unlock(zio);
    var node = open_backends.list.first;
    var closed: usize = 0;
    while (node) |current| : (node = current.next) {
        const backend: *Backend = @fieldParentPtr("open_node", current);
        _ = backend.registry.closeAllForExit();
        closed += 1;
    }
    debug_trace.logf("terminal_client", "event=close_terminals_ended backends={d}", .{closed});
}

fn listOpenBackend(backend: *Backend) void {
    process_group.setTerminalStop(closeEveryTerminal);
    const zio = io_mod.getIo();
    open_backends.mutex.lockUncancelable(zio);
    defer open_backends.mutex.unlock(zio);
    open_backends.list.append(&backend.open_node);
}

fn unlistOpenBackend(backend: *Backend) void {
    const zio = io_mod.getIo();
    open_backends.mutex.lockUncancelable(zio);
    defer open_backends.mutex.unlock(zio);
    open_backends.list.remove(&backend.open_node);
}

pub const Runtime = struct {
    process_provider: process_provider_mod.Provider =
        process_provider_mod.unavailable_provider,
    profile_home: ?[]const u8 = null,
    mutex: std.Io.Mutex = .init,
    wake: std.Io.Condition = .init,
    queue: Queue = .{},
    completions: CompletionSink = .{},
    live_correlations: PendingRequests = .{},
    thread: ?std.Thread = null,
    alloc: ?Allocator = null,
    stopping: bool = false,
    stop_requested: std.atomic.Value(bool) = .init(false),
    active: [max_active_requests]?*RequestWorker = @splat(null),
    active_count: usize = 0,
    next_correlation_value: u64 = 1,
    projection: ui_projection.Store = .{},
    ordered: OrderedMutations = .{},
    backend_mutex: std.Io.Mutex = .init,
    backend: ?*Backend = null,
    backend_closed: bool = false,
    backend_drained: bool = true,

    pub fn nextCorrelationId(self: *Runtime) contracts.CorrelationId {
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        defer self.mutex.unlock(zio);
        const result = contracts.CorrelationId{
            .value = self.next_correlation_value,
        };
        self.next_correlation_value +%= 1;
        if (self.next_correlation_value == 0) self.next_correlation_value = 1;
        return result;
    }

    pub fn init(
        process_provider: process_provider_mod.Provider,
    ) Runtime {
        return .{ .process_provider = process_provider };
    }

    pub fn admit(
        self: *Runtime,
        alloc: Allocator,
        correlation_id: contracts.CorrelationId,
        request: contracts.ActionRequest,
    ) AdmissionError!void {
        if (comptime host_target.is_wasm) return error.TerminalUnavailable;
        try correlation_id.validate();
        var intent = Intent{
            .correlation_id = correlation_id,
            .request = try contracts.OwnedActionRequest.init(alloc, request),
        };

        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        defer self.mutex.unlock(zio);
        if (self.alloc) |existing| {
            if (existing.ptr != alloc.ptr or existing.vtable != alloc.vtable) {
                intent.deinit(alloc);
                return error.RuntimeStopping;
            }
        } else {
            self.alloc = alloc;
        }
        self.admitIntentLocked(intent) catch |err| {
            intent.deinit(alloc);
            return err;
        };
        if (self.thread == null) {
            self.thread = std.Thread.spawn(.{}, workerMain, .{self}) catch {
                var rollback = self.rollbackAdmissionLocked(correlation_id);
                rollback.deinit(alloc);
                return error.WorkerStartFailed;
            };
        }
        self.wake.signal(zio);
    }

    pub fn cancel(
        self: *Runtime,
        correlation_id: contracts.CorrelationId,
    ) bool {
        correlation_id.validate() catch return false;
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        defer self.mutex.unlock(zio);
        if (self.queue.cancel(correlation_id)) |intent_value| {
            var intent = intent_value;
            intent.deinit(self.alloc.?);
            self.completions.push(.{
                .kind = .cancelled,
                .correlation_id = correlation_id,
            });
            return true;
        }
        for (self.active) |entry| {
            const worker = entry orelse continue;
            if (worker.intent.correlation_id.value != correlation_id.value) {
                continue;
            }
            worker.cancelled.store(true, .release);
            return true;
        }
        return false;
    }

    pub fn takeCompletion(self: *Runtime) ?Completion {
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        defer self.mutex.unlock(zio);
        const completion = self.completions.take() orelse return null;
        self.consumeCompletionLocked(completion);
        return completion;
    }

    pub fn takeCompletionFor(
        self: *Runtime,
        correlation_id: contracts.CorrelationId,
    ) ?Completion {
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        defer self.mutex.unlock(zio);
        const completion = self.completions.takeForCorrelation(correlation_id) orelse
            return null;
        self.consumeCompletionLocked(completion);
        return completion;
    }

    pub fn terminalProjection(
        self: *Runtime,
        alloc: Allocator,
    ) Allocator.Error!ui_projection.Snapshot {
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        defer self.mutex.unlock(zio);
        return self.projection.snapshot(alloc);
    }

    pub fn clearTerminalProjection(self: *Runtime) bool {
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        defer self.mutex.unlock(zio);
        const alloc = self.alloc orelse return false;
        return self.projection.clear(alloc);
    }

    pub fn endStart(self: *Runtime, session_id: []const u8) void {
        const zio = io_mod.getIo();
        self.backend_mutex.lockUncancelable(zio);
        const backend = self.backend;
        self.backend_mutex.unlock(zio);
        if (backend) |value| value.store.end_start(session_id);
    }

    pub fn closeOwnedTerminals(self: *Runtime) void {
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        self.stopping = true;
        self.stop_requested.store(true, .release);
        for (self.active) |entry| {
            const worker = entry orelse continue;
            worker.cancelled.store(true, .release);
        }
        self.wake.broadcast(zio);
        self.mutex.unlock(zio);

        self.backend_mutex.lockUncancelable(zio);
        defer self.backend_mutex.unlock(zio);
        if (self.backend_closed) return;
        self.backend_closed = true;
        const backend = self.backend orelse return;
        self.backend_drained = backend.registry.closeAllForExit();
    }

    pub fn hasRunningSession(self: *Runtime) bool {
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        const pending = self.active_count > 0 or self.queue.len > 0;
        self.mutex.unlock(zio);
        if (pending) return true;

        self.backend_mutex.lockUncancelable(zio);
        const backend = self.backend;
        self.backend_mutex.unlock(zio);
        if (backend) |value| return value.registry.hasLiveSession();
        return false;
    }

    pub fn joinExitDrainForTest(self: *Runtime, timeout_ms: i64) void {
        const zio = io_mod.getIo();
        self.backend_mutex.lockUncancelable(zio);
        defer self.backend_mutex.unlock(zio);
        if (self.backend_drained) return;
        const backend = self.backend orelse return;
        self.backend_drained = backend.registry.joinDrainingBackendsBefore(
            io_mod.milliTimestamp() + timeout_ms,
        );
    }

    pub fn deinit(self: *Runtime) void {
        self.closeOwnedTerminals();
        if (self.thread) |thread| thread.join();
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        while (self.active_count != 0) {
            self.wake.waitUncancelable(zio, &self.mutex);
        }
        self.mutex.unlock(zio);
        const alloc = self.alloc orelse {
            self.resetDrainedState();
            return;
        };
        while (self.queue.take()) |intent_value| {
            var intent = intent_value;
            self.releaseCorrelationLocked(intent.correlation_id);
            intent.deinit(alloc);
        }
        while (self.completions.take()) |completion_value| {
            var completion = completion_value;
            self.consumeCompletionLocked(completion);
            completion.deinit();
        }
        self.projection.deinit(alloc);
        if (self.backend) |backend| {
            unlistOpenBackend(backend);
            if (self.backend_drained) {
                backend.registry.deinit();
                backend.store.deinit();
                alloc.destroy(backend);
            } else {
                debug_trace.logf(
                    "terminal_client",
                    "terminal backend left allocated: threads still draining",
                    .{},
                );
            }
        }
        self.resetDrainedState();
    }

    noinline fn resetDrainedState(self: *Runtime) void {
        self.process_provider = process_provider_mod.unavailable_provider;
        self.profile_home = null;
        self.mutex = .init;
        self.wake = .init;
        self.queue.len = 0;
        self.completions.len = 0;
        self.completions.correlated_len = 0;
        self.thread = null;
        self.alloc = null;
        self.stopping = false;
        self.stop_requested = .init(false);
        self.active_count = 0;
        self.next_correlation_value = 1;
        self.projection = .{};
        self.ordered = .{};
        self.backend_mutex = .init;
        self.backend = null;
        self.backend_closed = false;
        self.backend_drained = true;
    }

    fn consumeCompletionLocked(self: *Runtime, completion: Completion) void {
        const correlation_id = completion.correlation_id orelse return;
        self.releaseCorrelationLocked(correlation_id);
    }

    fn admitIntentLocked(
        self: *Runtime,
        intent: Intent,
    ) AdmissionError!void {
        if (self.live_correlations.contains(intent.correlation_id)) {
            return error.DuplicateCorrelation;
        }
        self.live_correlations.add(intent.correlation_id) catch |err| switch (err) {
            error.DuplicateCorrelation => return error.DuplicateCorrelation,
            error.CapacityExceeded => return error.QueueFull,
        };
        self.queue.admit(intent, self.stopping) catch |err| {
            self.releaseCorrelationLocked(intent.correlation_id);
            return err;
        };
    }

    fn rollbackAdmissionLocked(
        self: *Runtime,
        correlation_id: contracts.CorrelationId,
    ) Intent {
        const intent = self.queue.cancel(correlation_id) orelse unreachable;
        self.releaseCorrelationLocked(correlation_id);
        return intent;
    }

    fn releaseCorrelationLocked(
        self: *Runtime,
        correlation_id: contracts.CorrelationId,
    ) void {
        std.debug.assert(self.live_correlations.remove(correlation_id));
    }

    fn finishActive(
        self: *Runtime,
        worker: *RequestWorker,
        completion: Completion,
    ) void {
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        defer self.mutex.unlock(zio);
        std.debug.assert(self.active[worker.slot] == worker);
        self.active[worker.slot] = null;
        self.active_count -= 1;
        self.observeProjectionLocked(worker.intent.request.value, completion);
        self.completions.push(completion);
        const alloc = self.alloc.?;
        worker.intent.deinit(alloc);
        alloc.destroy(worker);
        self.wake.broadcast(zio);
    }

    fn observeProjectionLocked(
        self: *Runtime,
        request: contracts.ActionRequest,
        completion: Completion,
    ) void {
        const response = completion.response orelse return;
        self.projection.observe(self.alloc.?, request, response.value.view()) catch |err| {
            debug_trace.logf(
                "terminal_client",
                "ui projection update failed err={s}",
                .{@errorName(err)},
            );
        };
    }

    fn registerWorkerLocked(self: *Runtime, worker: *RequestWorker) ?usize {
        for (&self.active, 0..) |*entry, index| {
            if (entry.* != null) continue;
            entry.* = worker;
            self.active_count += 1;
            return index;
        }
        return null;
    }

    fn openBackend(self: *Runtime) !*Backend {
        const zio = io_mod.getIo();
        self.backend_mutex.lockUncancelable(zio);
        defer self.backend_mutex.unlock(zio);
        if (self.backend) |backend| return backend;
        if (self.backend_closed) return error.RuntimeStopping;
        const alloc = self.alloc.?;
        const home = self.profile_home orelse io_mod.homeDir() orelse
            return error.HomeNotSet;

        const pid = std.c.getpid();
        var pid_buffer: [32]u8 = undefined;
        const pid_text = try fmt_rt.bufPrint(&pid_buffer, "{d}", .{pid});
        const token = try self.process_provider.captureToken(alloc, pid_text);
        var instance_bytes: [16]u8 = undefined;
        zio.random(&instance_bytes);
        const instance = std.fmt.bytesToHex(instance_bytes, .lower);

        const backend = try alloc.create(Backend);
        errdefer alloc.destroy(backend);
        backend.process_owner = try contracts.ProcessOwner.init(pid, token.view());
        const owner_identity = try terminal_store.formatOwnerIdentity(
            &backend.owner_identity_bytes,
            &instance,
            pid,
            token,
        );
        backend.store = try terminal_store.ProfileStore.init(
            alloc,
            home,
            self.process_provider,
        );
        backend.registry = native_session.Registry.init(
            alloc,
            .{ .context = null, .update_fn = ignoreLiveWork },
            &backend.store,
            owner_identity,
        );
        backend.open_node = .{};
        self.backend = backend;
        listOpenBackend(backend);
        debug_trace.logf(
            "terminal_client",
            "terminal backend opened pid={d}",
            .{pid},
        );
        return backend;
    }
};

fn ignoreLiveWork(_: ?*anyopaque, _: bool) void {}

var test_after_take: if (builtin.is_test) ?*const fn (runtime: *Runtime, correlation_id: contracts.CorrelationId) void else void = if (builtin.is_test) null else {};

fn workerMain(runtime: *Runtime) void {
    const alloc = runtime.alloc.?;
    while (true) {
        const spare = alloc.create(RequestWorker) catch null;
        const worker = switch (takeAndRegister(runtime, spare)) {
            .stopped => return,
            .unstarted => continue,
            .started => |started| started,
        };
        if (builtin.is_test) if (test_after_take) |hook| hook(runtime, worker.intent.correlation_id);
        if (operation.requiresOrderedMutation(worker.intent.request.value)) {
            worker.ordered_ticket = runtime.ordered.issue();
        }
        var thread = std.Thread.spawn(.{}, RequestWorker.run, .{worker}) catch {
            if (worker.ordered_ticket) |ticket| {
                runtime.ordered.wait(ticket);
                runtime.ordered.complete(ticket);
            }
            runtime.finishActive(worker, .{
                .kind = .disconnected,
                .correlation_id = worker.intent.correlation_id,
            });
            continue;
        };
        thread.detach();
    }
}

const RequestWorker = struct {
    runtime: *Runtime,
    intent: Intent,
    slot: usize = 0,
    ordered_ticket: ?u64 = null,
    cancelled: std.atomic.Value(bool) = .init(false),

    fn run(self: *RequestWorker) void {
        const completion = self.complete(self.runtime.alloc.?);
        self.runtime.finishActive(self, completion);
    }

    fn complete(self: *RequestWorker, alloc: Allocator) Completion {
        const correlation_id = self.intent.correlation_id;
        if (self.ordered_ticket) |ticket| self.runtime.ordered.wait(ticket);
        defer if (self.ordered_ticket) |ticket| self.runtime.ordered.complete(ticket);
        if (self.runtime.stop_requested.load(.acquire) or
            self.cancelled.load(.acquire))
        {
            return .{ .kind = .cancelled, .correlation_id = correlation_id };
        }
        const backend = self.runtime.openBackend() catch |err| {
            debug_trace.logf(
                "terminal_client",
                "terminal backend unavailable err={s}",
                .{@errorName(err)},
            );
            return .{ .kind = .unavailable, .correlation_id = correlation_id };
        };
        var request = self.intent.request.value;
        operation.attachProcessOwner(&request, backend.process_owner);
        if (request == .start) ensureFileDescriptorBudget();
        var result = execute(alloc, backend, request, &self.cancelled) catch |err| {
            debug_trace.logf(
                "terminal_client",
                "request failed correlation={d} action={s} err={s}",
                .{ correlation_id.value, @tagName(request.action()), @errorName(err) },
            );
            return .{ .kind = .disconnected, .correlation_id = correlation_id };
        };
        if (self.cancelled.load(.acquire)) {
            closeCancelledStart(alloc, backend, request, result.view());
            result.deinit(alloc);
            persistCancellation(backend, request);
            return .{ .kind = .cancelled, .correlation_id = correlation_id };
        }
        return .{
            .kind = .response,
            .correlation_id = correlation_id,
            .response = .{ .alloc = alloc, .value = result },
        };
    }
};

fn execute(
    alloc: Allocator,
    backend: *Backend,
    request: contracts.ActionRequest,
    cancelled: *const std.atomic.Value(bool),
) !contracts.OwnedResult {
    return operation.execute(&backend.registry, request, cancelled) catch |err| switch (err) {
        error.MissingTerminalAuthority,
        error.InvalidAuthorityClaim,
        error.InvalidAuthorityGeneration,
        error.InvalidPrincipal,
        => contracts.OwnedResult.init(alloc, .{ .failure = .{
            .action = request.action(),
            .code = .authority_denied,
        } }),
        else => err,
    };
}

fn closeCancelledStart(
    alloc: Allocator,
    backend: *Backend,
    request: contracts.ActionRequest,
    result: contracts.Result,
) void {
    const start = switch (request) {
        .start => |value| value,
        else => return,
    };
    const persistence = start.persistence orelse return;
    const session_id = switch (result) {
        .success => |success| switch (success) {
            .start => |value| value.session.session_id,
            else => return,
        },
        .failure => return,
    };
    defer if (start.retain_in_flight) backend.store.end_start(session_id);
    var close_request: contracts.ActionRequest = .{ .close = .{
        .session_id = session_id,
        .policy = .force,
        .authority = .{
            .principal = persistence.grant.principal,
            .actor = persistence.grant.actor,
            .generation = persistence.grant.generation,
            .proof = persistence.proof,
        },
    } };
    operation.attachProcessOwner(&close_request, backend.process_owner);
    const not_cancelled: std.atomic.Value(bool) = .init(false);
    var closed = execute(alloc, backend, close_request, &not_cancelled) catch |err| {
        debug_trace.logf(
            "terminal_client",
            "cancelled start close failed session={s} err={s}",
            .{ session_id, @errorName(err) },
        );
        return;
    };
    defer closed.deinit(alloc);
    switch (closed.view()) {
        .success => debug_trace.logf(
            "terminal_client",
            "cancelled start closed session={s}",
            .{session_id},
        ),
        .failure => |refused| debug_trace.logf(
            "terminal_client",
            "cancelled start close refused session={s} code={s}",
            .{ session_id, @tagName(refused.code) },
        ),
    }
}

fn persistCancellation(backend: *Backend, request: contracts.ActionRequest) void {
    const claim = operation.claim(request) orelse return;
    const session_id = operation.authoritySessionId(request) orelse return;
    backend.registry.cancelAuthorized(session_id, claim) catch |err| {
        debug_trace.logf(
            "terminal_client",
            "cancellation persistence failed session={s} err={s}",
            .{ session_id, @errorName(err) },
        );
    };
}

const Taken = union(enum) {
    stopped,
    unstarted,
    started: *RequestWorker,
};

fn takeAndRegister(runtime: *Runtime, spare: ?*RequestWorker) Taken {
    const alloc = runtime.alloc.?;
    const zio = io_mod.getIo();
    runtime.mutex.lockUncancelable(zio);
    defer runtime.mutex.unlock(zio);
    while (runtime.queue.len == 0 and !runtime.stopping) {
        runtime.wake.waitUncancelable(zio, &runtime.mutex);
    }
    const intent = (if (runtime.stopping) null else runtime.queue.take()) orelse {
        if (spare) |worker| alloc.destroy(worker);
        return .stopped;
    };
    const worker = spare orelse return finishUnstartedLocked(runtime, intent, "allocation failed");
    worker.* = .{ .runtime = runtime, .intent = intent };
    if (runtime.registerWorkerLocked(worker)) |index| {
        worker.slot = index;
        return .{ .started = worker };
    }
    alloc.destroy(worker);
    return finishUnstartedLocked(runtime, intent, "no free worker slot");
}

fn finishUnstartedLocked(runtime: *Runtime, intent_value: Intent, reason: []const u8) Taken {
    var intent = intent_value;
    const correlation_id = intent.correlation_id;
    debug_trace.logf(
        "terminal_client",
        "request dropped unstarted correlation={d} reason={s}",
        .{ correlation_id.value, reason },
    );
    intent.deinit(runtime.alloc.?);
    runtime.completions.push(.{
        .kind = .disconnected,
        .correlation_id = correlation_id,
    });
    return .unstarted;
}

var file_descriptor_budget_checked: std.atomic.Value(bool) = .init(false);

fn ensureFileDescriptorBudget() void {
    if (comptime builtin.target.os.tag != .macos and builtin.target.os.tag != .linux) return;
    if (file_descriptor_budget_checked.swap(true, .acq_rel)) return;
    var limits = std.posix.getrlimit(.NOFILE) catch |err| {
        debug_trace.logf(
            "terminal_client",
            "file descriptor limit unavailable err={s}",
            .{@errorName(err)},
        );
        return;
    };
    const target = fileDescriptorLimitTarget(
        @intCast(limits.cur),
        @intCast(limits.max),
    ) orelse return;
    limits.cur = @intCast(target);
    std.posix.setrlimit(.NOFILE, limits) catch |err| {
        debug_trace.logf(
            "terminal_client",
            "file descriptor limit unchanged target={d} err={s}",
            .{ target, @errorName(err) },
        );
        return;
    };
    debug_trace.logf(
        "terminal_client",
        "file descriptor limit raised soft={d}",
        .{target},
    );
}

fn fileDescriptorLimitTarget(current: u64, maximum: u64) ?u64 {
    const target = @min(maximum, desired_file_descriptor_limit);
    return if (current < target) target else null;
}

const LiveTerminalFixture = struct {
    const owner_session_id = "terminal-client-owner";
    const action_executor = @import("action_executor.zig");

    tmp: std.testing.TmpDir,
    home: []u8,
    runtime: Runtime,
    persistence: ?operation.PreparedAuthority = null,

    fn init(fixture: *LiveTerminalFixture) !void {
        const host_capabilities = @import("../hosts/host.zig");
        if (comptime !host_capabilities.terminalSupportForOs(builtin.target.os.tag).isSupported()) {
            return error.SkipZigTest;
        }
        const alloc = std.testing.allocator;
        fixture.tmp = std.testing.tmpDir(.{});
        errdefer fixture.tmp.cleanup();
        fixture.home = try io_mod.dirRealpathAlloc(alloc, fixture.tmp.dir, ".");
        errdefer alloc.free(fixture.home);
        var root = io_mod.VerifiedDir{ .dir = try fixture.tmp.dir.openDir(
            std.testing.io,
            ".",
            .{ .iterate = true, .follow_symlinks = false },
        ) };
        defer root.close();
        var fx_dir = try io_mod.openOrCreateVerifiedPrivateDir(&root, ".fx");
        defer fx_dir.close();
        var sessions = try io_mod.openOrCreateVerifiedPrivateDir(&fx_dir, "sessions");
        defer sessions.close();
        var owner = try io_mod.openOrCreateVerifiedPrivateDir(&sessions, owner_session_id);
        owner.close();
        fixture.runtime = Runtime.init(
            @import("../../tools/shell/process_provider.zig").provider,
        );
        fixture.runtime.profile_home = fixture.home;
        fixture.persistence = null;
    }

    fn deinit(fixture: *LiveTerminalFixture) void {
        fixture.runtime.closeOwnedTerminals();
        fixture.runtime.joinExitDrainForTest(10_000);
        fixture.runtime.deinit();
        if (fixture.persistence) |*persistence| persistence.deinit();
        std.testing.allocator.free(fixture.home);
        fixture.tmp.cleanup();
    }

    fn run(
        fixture: *LiveTerminalFixture,
        request: contracts.ActionRequest,
    ) !contracts.OwnedResult {
        return action_executor.execute(.{
            .alloc = std.testing.allocator,
            .lifecycle_allocator = std.testing.allocator,
            .runtime = &fixture.runtime,
        }, request);
    }

    fn start(fixture: *LiveTerminalFixture, command: []const u8) ![]u8 {
        return fixture.startInShell("/bin/bash", command);
    }

    fn startInShell(
        fixture: *LiveTerminalFixture,
        shell_path: []const u8,
        command: []const u8,
    ) ![]u8 {
        const alloc = std.testing.allocator;
        try fixture.preparePersistence();
        var started = try fixture.run(.{ .start = .{
            .cwd = fixture.home,
            .command = command,
            .shell = .{ .executable = .{ .path = shell_path, .clean_start = true } },
            .backend = .native,
            .return_when = .started,
            .wait_ceiling_ms = 15_000,
            .persistence = fixture.persistence.?.view(),
        } });
        defer started.deinit(alloc);
        const value = switch (started.view()) {
            .success => |success| switch (success) {
                .start => |start_value| start_value,
                else => return error.TestUnexpectedResult,
            },
            .failure => return error.TestTerminalStartFailed,
        };
        try std.testing.expectEqual(contracts.Lifecycle.running, value.session.lifecycle);
        return alloc.dupe(u8, value.session.session_id);
    }

    fn preparePersistence(fixture: *LiveTerminalFixture) !void {
        if (fixture.persistence) |*previous| previous.deinit();
        fixture.persistence = null;
        fixture.persistence = try operation.prepareStartPersistence(std.testing.allocator, .{
            .profile_user = "terminal-client-user",
            .durable_session_id = owner_session_id,
            .workspace_root = fixture.home,
            .cwd = fixture.home,
            .transport_role = .interactive,
            .backend = .native,
            .actor = .agent,
            .controls = .full(),
            .lifetime = .session,
        });
    }

    fn waitForOnlyRecordedSession(
        fixture: *LiveTerminalFixture,
        timeout_ms: i64,
    ) ![]u8 {
        const state_path = ".fx/sessions/" ++ owner_session_id ++ "/terminal/state";
        const deadline = io_mod.milliTimestamp() + timeout_ms;
        while (io_mod.milliTimestamp() < deadline) : (io_mod.sleep(10 * std.time.ns_per_ms)) {
            var dir = fixture.tmp.dir.openDir(
                std.testing.io,
                state_path,
                .{ .iterate = true },
            ) catch continue;
            defer dir.close(std.testing.io);
            var it = dir.iterate();
            while (try it.next(std.testing.io)) |entry| {
                if (entry.kind != .file) continue;
                if (!std.mem.startsWith(u8, entry.name, "record-")) continue;
                if (!std.mem.endsWith(u8, entry.name, ".json")) continue;
                const session_id = entry.name["record-".len .. entry.name.len - ".json".len];
                return std.testing.allocator.dupe(u8, session_id);
            }
        }
        return error.TestMissingTerminalRecord;
    }

    fn awaitCompletion(
        fixture: *LiveTerminalFixture,
        correlation_id: contracts.CorrelationId,
        timeout_ms: i64,
    ) !Completion {
        const deadline = io_mod.milliTimestamp() + timeout_ms;
        while (io_mod.milliTimestamp() < deadline) {
            if (fixture.runtime.takeCompletionFor(correlation_id)) |completion| {
                return completion;
            }
            io_mod.sleep(10 * std.time.ns_per_ms);
        }
        return error.TestCompletionTimedOut;
    }

    fn claim(fixture: *const LiveTerminalFixture) contracts.AuthorityClaim {
        const persistence = fixture.persistence.?.view();
        return .{
            .principal = persistence.grant.principal,
            .actor = persistence.grant.actor,
            .generation = persistence.grant.generation,
            .proof = persistence.proof,
        };
    }

    fn waitForExit(
        fixture: *LiveTerminalFixture,
        session_id: []const u8,
    ) !contracts.ReturnOutcome {
        var waited = try fixture.run(.{ .wait = .{
            .session_id = session_id,
            .return_when = .exit,
            .safety_ceiling_ms = 15_000,
            .authority = fixture.claim(),
        } });
        defer waited.deinit(std.testing.allocator);
        return switch (waited.view()) {
            .success => |success| switch (success) {
                .wait => |value| value.outcome,
                else => error.TestUnexpectedResult,
            },
            .failure => error.TestUnexpectedResult,
        };
    }

    fn waitForMatch(
        fixture: *LiveTerminalFixture,
        session_id: []const u8,
        pattern: []const u8,
    ) !void {
        var waited = try fixture.run(.{ .wait = .{
            .session_id = session_id,
            .return_when = .{ .match = pattern },
            .safety_ceiling_ms = 15_000,
            .authority = fixture.claim(),
        } });
        defer waited.deinit(std.testing.allocator);
        const outcome = switch (waited.view()) {
            .success => |success| switch (success) {
                .wait => |value| value.outcome,
                else => return error.TestUnexpectedResult,
            },
            .failure => return error.TestUnexpectedResult,
        };
        if (outcome != .condition_met) return error.TestUnexpectedResult;
    }

    fn write(
        fixture: *LiveTerminalFixture,
        session_id: []const u8,
        lease: contracts.WriteLeaseIntent,
        payload: ?contracts.WritePayload,
    ) !void {
        var written = try fixture.run(.{ .write = .{
            .session_id = session_id,
            .payload = payload,
            .lease = lease,
            .authority = fixture.claim(),
        } });
        defer written.deinit(std.testing.allocator);
        if (written.view() != .success) return error.TestTerminalWriteFailed;
    }

    fn shellPid(fixture: *LiveTerminalFixture, session_id: []const u8) !std.posix.pid_t {
        const alloc = std.testing.allocator;
        const name = try alloc.print("record-{s}.json", .{session_id});
        defer alloc.free(name);
        const path = try std.Io.Dir.path.join(alloc, &.{
            ".fx", "sessions", owner_session_id, "terminal", "state", name,
        });
        defer alloc.free(path);
        const bytes = try fixture.tmp.dir.readFileAlloc(
            std.testing.io,
            path,
            alloc,
            .limited(1024 * 1024),
        );
        defer alloc.free(bytes);
        const Record = struct { pid: ?[]const u8 = null, lifecycle: contracts.Lifecycle };
        const parsed = try json_decode.parseFromSlice(Record, alloc, bytes, .{
            .ignore_unknown_fields = true,
        });
        defer parsed.deinit();
        return testing_pid.parse(parsed.value.pid orelse
            return error.TestMissingPid);
    }

    fn recordedLifecycle(
        fixture: *LiveTerminalFixture,
        session_id: []const u8,
    ) !contracts.Lifecycle {
        const alloc = std.testing.allocator;
        const name = try alloc.print("record-{s}.json", .{session_id});
        defer alloc.free(name);
        const path = try std.Io.Dir.path.join(alloc, &.{
            ".fx", "sessions", owner_session_id, "terminal", "state", name,
        });
        defer alloc.free(path);
        const bytes = try fixture.tmp.dir.readFileAlloc(
            std.testing.io,
            path,
            alloc,
            .limited(1024 * 1024),
        );
        defer alloc.free(bytes);
        const Record = struct { lifecycle: contracts.Lifecycle };
        const parsed = try json_decode.parseFromSlice(Record, alloc, bytes, .{
            .ignore_unknown_fields = true,
        });
        defer parsed.deinit();
        return parsed.value.lifecycle;
    }
};

const LaunchSignal = struct {
    const fifo_c = struct {
        extern "c" fn mkfifo(path: [*:0]const u8, mode: std.c.mode_t) c_int;
    };

    const name = "launched";

    read_fd: std.posix.fd_t,
    write_fd: std.posix.fd_t,

    fn init(signal: *LaunchSignal, dir: []const u8) !void {
        var path_buf: [std.posix.PATH_MAX]u8 = undefined;
        const fifo = try std.mem.printSentinel(&path_buf, "{s}/" ++ name, .{dir}, 0);
        if (fifo_c.mkfifo(fifo, 0o600) != 0) return error.TestLaunchSignalFailed;
        signal.read_fd = std.c.open(fifo, .{ .ACCMODE = .RDONLY, .NONBLOCK = true, .CLOEXEC = true });
        if (signal.read_fd < 0) return error.TestLaunchSignalFailed;
        errdefer _ = std.c.close(signal.read_fd);
        signal.write_fd = std.c.open(fifo, .{ .ACCMODE = .WRONLY, .CLOEXEC = true });
        if (signal.write_fd < 0) return error.TestLaunchSignalFailed;
    }

    fn deinit(signal: *LaunchSignal) void {
        _ = std.c.close(signal.write_fd);
        _ = std.c.close(signal.read_fd);
    }

    fn wait(signal: *LaunchSignal, timeout_ms: i32) !void {
        var fds = [_]std.posix.pollfd{.{ .fd = signal.read_fd, .events = std.posix.POLL.IN, .revents = 0 }};
        if ((try std.posix.poll(&fds, timeout_ms)) == 0) return error.TestLaunchSignalTimedOut;
        var byte: [1]u8 = undefined;
        if ((try std.posix.read(signal.read_fd, &byte)) != 1) return error.TestLaunchSignalFailed;
    }
};

const GoSignal = struct {
    const name = "go";

    read_fd: std.posix.fd_t,
    write_fd: std.posix.fd_t,

    fn init(signal: *GoSignal, dir: []const u8) !void {
        var path_buf: [std.posix.PATH_MAX]u8 = undefined;
        const fifo = try std.mem.printSentinel(&path_buf, "{s}/" ++ name, .{dir}, 0);
        if (LaunchSignal.fifo_c.mkfifo(fifo, 0o600) != 0) return error.TestGoSignalFailed;
        signal.read_fd = std.c.open(fifo, .{ .ACCMODE = .RDONLY, .NONBLOCK = true, .CLOEXEC = true });
        if (signal.read_fd < 0) return error.TestGoSignalFailed;
        errdefer _ = std.c.close(signal.read_fd);
        signal.write_fd = std.c.open(fifo, .{ .ACCMODE = .WRONLY, .CLOEXEC = true });
        if (signal.write_fd < 0) return error.TestGoSignalFailed;
    }

    fn deinit(signal: *GoSignal) void {
        _ = std.c.close(signal.write_fd);
        _ = std.c.close(signal.read_fd);
    }

    fn send(signal: *GoSignal) !void {
        if (std.c.write(signal.write_fd, "x\n", 2) != 2) return error.TestGoSignalFailed;
    }
};

const real_process_provider = @import("../../tools/shell/process_provider.zig").provider;

const LifeSignal = struct {
    const late_child = "alive";
    const daemon = "daemon-alive";

    read_fd: std.posix.fd_t,

    fn init(signal: *LifeSignal, dir: []const u8, name: []const u8) !void {
        var path_buf: [std.posix.PATH_MAX]u8 = undefined;
        const fifo = try std.mem.printSentinel(&path_buf, "{s}/{s}", .{ dir, name }, 0);
        if (LaunchSignal.fifo_c.mkfifo(fifo, 0o600) != 0) return error.TestLifeSignalFailed;
        signal.read_fd = std.c.open(fifo, .{ .ACCMODE = .RDONLY, .NONBLOCK = true, .CLOEXEC = true });
        if (signal.read_fd < 0) return error.TestLifeSignalFailed;
    }

    fn deinit(signal: *LifeSignal) void {
        _ = std.c.close(signal.read_fd);
    }

    fn waitStarted(signal: *LifeSignal, timeout_ms: i32) !void {
        var fds = [_]std.posix.pollfd{.{ .fd = signal.read_fd, .events = std.posix.POLL.IN, .revents = 0 }};
        if ((try std.posix.poll(&fds, timeout_ms)) == 0) return error.TestLifeSignalTimedOut;
        var byte: [1]u8 = undefined;
        if ((try std.posix.read(signal.read_fd, &byte)) != 1) return error.TestLifeSignalFailed;
    }

    fn waitGone(signal: *LifeSignal, timeout_ms: i32) !void {
        if (!try readableOrAtEnd(signal.read_fd, timeout_ms)) return error.TestProcessStillRuns;
        var byte: [1]u8 = undefined;
        if ((try std.posix.read(signal.read_fd, &byte)) != 0) return error.TestLifeSignalFailed;
    }
};

fn readableOrAtEnd(fd: std.posix.fd_t, timeout_ms: i32) !bool {
    if (comptime builtin.target.os.tag != .macos) {
        var fds = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
        return (try std.posix.poll(&fds, timeout_ms)) != 0;
    }
    const system = struct {
        const FdSet = extern struct { bits: [32]u32 };
        extern "c" fn select(
            count: c_int,
            read_set: *FdSet,
            write_set: ?*FdSet,
            error_set: ?*FdSet,
            timeout: *std.c.timeval,
        ) c_int;
    };
    const fd_set_bits = @bitSizeOf(@FieldType(system.FdSet, "bits"));
    if (fd < 0 or fd >= fd_set_bits) return error.TestFdOutsideSelectRange;
    const index: usize = @intCast(@divFloor(fd, 32));
    const bit = @as(u32, 1) << @intCast(@mod(fd, 32));
    var timeout: std.c.timeval = .{
        .sec = @divFloor(timeout_ms, 1000),
        .usec = @mod(timeout_ms, 1000) * 1000,
    };
    var ready: c_int = undefined;
    while (true) {
        var read_set: system.FdSet = .{ .bits = @splat(0) };
        read_set.bits[index] = bit;
        ready = system.select(fd + 1, &read_set, null, null, &timeout);
        if (ready >= 0 or std.c.errno(ready) != .INTR) break;
    }
    if (ready < 0) return error.TestSelectFailed;
    return ready > 0;
}

const TestProcess = struct {
    pid: std.posix.pid_t,
    token: ?process_identity.ProcessInstanceToken,

    fn init(pid: std.posix.pid_t) TestProcess {
        var buffer: [32]u8 = undefined;
        const text = std.mem.print(&buffer, "{d}", .{pid}) catch return .{ .pid = pid, .token = null };
        return .{
            .pid = pid,
            .token = real_process_provider.captureToken(
                std.testing.allocator,
                text,
            ) catch null,
        };
    }

    fn isSame(process: TestProcess) bool {
        var buffer: [32]u8 = undefined;
        const text = std.mem.print(&buffer, "{d}", .{process.pid}) catch return false;
        const token = process.token orelse return false;
        return real_process_provider.matchToken(
            std.testing.allocator,
            text,
            token,
        ) == .matched;
    }

    fn isRunning(process: TestProcess) bool {
        if (!process.isSame()) return false;
        return process_tree.processIsAlive(std.testing.allocator, process.pid) catch true;
    }

    fn end(process: TestProcess) void {
        if (!process.isRunning()) return;
        std.posix.kill(process.pid, std.posix.SIG.KILL) catch {};
    }
};
