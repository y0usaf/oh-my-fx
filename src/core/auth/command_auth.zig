const std = @import("std");
const command_helper = @import("command_helper.zig");
const command_token = @import("command_token.zig");
const configured_provider = @import("../config/configured_provider.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const io_mod = @import("../shared/io.zig");
const secret = @import("secret.zig");

const expiry_margin_s: i64 = 60;
const wait_poll_ms: i64 = 25;

pub const Connection = struct {
    identity: [32]u8,
    argv: []const []const u8,
    cwd: ?[]const u8 = null,
};

pub const Lease = struct {
    token: []u8,
    gen: command_token.Gen,
    headers: []command_helper.Header,

    pub fn deinit(self: *Lease, alloc: std.mem.Allocator) void {
        secret.zeroAndFree(alloc, self.token);
        freeHeaders(alloc, self.headers);
        alloc.free(self.headers);
        self.* = undefined;
    }
};

pub const TokenError = error{
    OutOfMemory,
    Cancelled,
    Timeout,
    HelperFailed,
    TooManyConnections,
};

const Entry = struct {
    occupied: bool = false,
    identity: [32]u8 = @splat(0),
    state: command_token.State = .{},
    held_token: ?[]u8 = null,
    held_expires_at_s: ?i64 = null,
    held_headers: ?[]command_helper.Header = null,
    held_gen: command_token.Gen = 0,
    task_argv: ?[][]u8 = null,
    task_cwd: ?[]u8 = null,
    task: ?std.Io.Future(void) = null,
    awaiting_old_task: u32 = 0,
    run_cancel: std.atomic.Value(bool) = .init(false),
    changed: std.Io.Condition = .init,
    completions: u64 = 0,
    active_run_id: u64 = 0,
    last_run_succeeded: bool = false,
    failure_message: ?[]u8 = null,

    fn replaceHeld(
        self: *Entry,
        new_token: []u8,
        new_expires_at_s: ?i64,
        new_headers: []command_helper.Header,
        gen: command_token.Gen,
    ) void {
        self.clearHeld();
        self.held_token = new_token;
        self.held_expires_at_s = new_expires_at_s;
        self.held_headers = new_headers;
        self.held_gen = gen;
    }

    fn clearHeld(self: *Entry) void {
        const alloc = std.heap.c_allocator;
        if (self.held_token) |old_token| {
            secret.zeroAndFree(alloc, old_token);
            self.held_token = null;
        }
        if (self.held_headers) |old_headers| {
            freeHeaders(alloc, old_headers);
            alloc.free(old_headers);
            self.held_headers = null;
        }
        self.held_expires_at_s = null;
        self.held_gen = 0;
    }

    fn freeTaskInputs(self: *Entry) void {
        const alloc = std.heap.c_allocator;
        if (self.task_argv) |argv| {
            freeArgv(alloc, argv);
            self.task_argv = null;
        }
        if (self.task_cwd) |cwd| {
            alloc.free(cwd);
            self.task_cwd = null;
        }
    }

    fn setFailureMessage(self: *Entry, message: ?[]u8) void {
        const alloc = std.heap.c_allocator;
        if (self.failure_message) |old| alloc.free(old);
        self.failure_message = message;
    }

    fn clear(self: *Entry) void {
        self.clearHeld();
        self.freeTaskInputs();
        self.setFailureMessage(null);
        self.* = .{};
    }
};

var mutex: std.Io.Mutex = .init;
var entries: [configured_provider.max_providers]Entry = @splat(.{});
var closing: bool = false;

pub fn token(
    alloc: std.mem.Allocator,
    connection: Connection,
    cancel_flag: *const std.atomic.Value(bool),
    deadline: ?std.Io.Clock.Timestamp,
) TokenError!Lease {
    const io = io_mod.getIo();
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);

    if (closing) return error.HelperFailed;
    const entry = try findOrCreateEntryLocked(connection.identity);
    while (true) {
        expireIfNeededLocked(entry, io);
        if (try executePlanLocked(alloc, entry, io, connection, command_token.need(&entry.state), cancel_flag, deadline)) |lease| {
            return lease;
        }
    }
}

pub fn refused(identity: [32]u8, sent: command_token.Gen) void {
    const io = io_mod.getIo();
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);

    const entry = findEntryLocked(identity) orelse return;
    const had_cached = entry.state.cached != 0;
    command_token.refused(&entry.state, sent);
    const cleared = had_cached and entry.state.cached == 0;
    if (cleared) entry.clearHeld();
    debug_trace.logf("command_auth", "event=token_refused conn={x} gen={d} cleared={}", .{
        entry.identity[0..4],
        sent,
        cleared,
    });
}

pub fn lastFailure(alloc: std.mem.Allocator, identity: [32]u8) std.mem.Allocator.Error!?[]u8 {
    const io = io_mod.getIo();
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);

    const entry = findEntryLocked(identity) orelse return null;
    const message = entry.failure_message orelse return null;
    return try alloc.dupe(u8, message);
}

pub fn shutdown() void {
    const io = io_mod.getIo();
    var tasks: [configured_provider.max_providers]?std.Io.Future(void) = @splat(null);
    {
        mutex.lockUncancelable(io);
        defer mutex.unlock(io);
        closing = true;
        for (&entries, 0..) |*entry, i| {
            _ = command_token.shutdown(&entry.state);
            entry.run_cancel.store(true, .release);
            entry.changed.broadcast(io);
            tasks[i] = entry.task;
            entry.task = null;
        }
        for (&entries) |*entry| {
            while (entry.awaiting_old_task > 0) {
                entry.changed.waitTimeout(io, &mutex, .{
                    .duration = .{ .raw = .fromMilliseconds(wait_poll_ms), .clock = .awake },
                }) catch |err| switch (err) {
                    error.Timeout, error.Canceled => {},
                };
            }
        }
    }
    for (&tasks) |*maybe_task| {
        if (maybe_task.*) |*task| task.await(io);
    }
}

fn executePlanLocked(
    alloc: std.mem.Allocator,
    entry: *Entry,
    io: std.Io,
    connection: Connection,
    plan: command_token.Plan,
    cancel_flag: *const std.atomic.Value(bool),
    deadline: ?std.Io.Clock.Timestamp,
) TokenError!?Lease {
    return switch (plan) {
        .send => |gen| @as(?Lease, try buildHeldLeaseLocked(alloc, entry, gen)),
        .start_and_wait => blk: {
            const start_completions = entry.completions;
            try startRunLocked(entry, io, connection, cancel_flag, deadline);
            break :blk waitLocked(alloc, entry, io, start_completions, cancel_flag, deadline);
        },
        .wait => waitLocked(alloc, entry, io, entry.completions, cancel_flag, deadline),
        .fail => |reason| switch (reason) {
            .helper => error.HelperFailed,
        },
        .deliver, .fail_waiters, .stop_run, .none => error.HelperFailed,
    };
}

fn findEntryLocked(identity: [32]u8) ?*Entry {
    for (&entries) |*entry| {
        if (entry.occupied and std.mem.eql(u8, &entry.identity, &identity)) return entry;
    }
    return null;
}

fn findOrCreateEntryLocked(identity: [32]u8) TokenError!*Entry {
    var free_slot: ?*Entry = null;
    for (&entries) |*entry| {
        if (entry.occupied) {
            if (std.mem.eql(u8, &entry.identity, &identity)) return entry;
        } else if (free_slot == null) {
            free_slot = entry;
        }
    }
    const slot = free_slot orelse return error.TooManyConnections;
    slot.* = .{ .occupied = true, .identity = identity };
    return slot;
}

fn expireIfNeededLocked(entry: *Entry, io: std.Io) void {
    if (entry.state.cached == 0 or entry.state.cached_expired) return;
    const expires_at_s = entry.held_expires_at_s orelse return;
    const now_s = std.math.cast(
        i64,
        @divFloor(std.Io.Clock.real.now(io).nanoseconds, std.time.ns_per_s),
    ) orelse std.math.maxInt(i64);
    if (expires_at_s -| expiry_margin_s <= now_s) {
        command_token.expired(&entry.state, entry.state.cached);
        debug_trace.logf("command_auth", "event=token_expired conn={x} gen={d}", .{
            entry.identity[0..4],
            entry.state.cached,
        });
    }
}

fn startRunLocked(
    entry: *Entry,
    io: std.Io,
    connection: Connection,
    cancel_flag: *const std.atomic.Value(bool),
    deadline: ?std.Io.Clock.Timestamp,
) TokenError!void {
    if (entry.task) |*existing| {
        var old_task = existing.*;
        entry.task = null;
        entry.awaiting_old_task += 1;
        mutex.unlock(io);
        old_task.await(io);
        mutex.lockUncancelable(io);
        entry.awaiting_old_task -= 1;
        entry.changed.broadcast(io);
        if (closing) return error.HelperFailed;
    }

    if (entry.state.waiters == 1) {
        if (cancel_flag.load(.acquire)) {
            cancelWaiterLocked(entry);
            return error.Cancelled;
        }
        if (deadlineExpired(io, deadline)) {
            cancelWaiterLocked(entry);
            return error.Timeout;
        }
    }

    entry.freeTaskInputs();
    const c_alloc = std.heap.c_allocator;
    const argv_copy = dupeArgv(c_alloc, connection.argv) catch {
        failRunLocked(entry, io, null);
        return error.OutOfMemory;
    };
    const cwd_copy = if (connection.cwd) |cwd|
        c_alloc.dupe(u8, cwd) catch {
            freeArgv(c_alloc, argv_copy);
            failRunLocked(entry, io, null);
            return error.OutOfMemory;
        }
    else
        null;

    entry.task_argv = argv_copy;
    entry.task_cwd = cwd_copy;
    entry.run_cancel.store(false, .release);
    entry.active_run_id +%= 1;
    const run_id = entry.active_run_id;

    entry.task = std.Io.concurrent(io, runTask, .{ entry, run_id }) catch {
        entry.freeTaskInputs();
        const message = c_alloc.dupe(u8, "fx could not start the sign-in helper") catch null;
        failRunLocked(entry, io, message);
        return error.HelperFailed;
    };
    debug_trace.logf("command_auth", "event=run_started conn={x}", .{entry.identity[0..4]});
}

fn waitLocked(
    alloc: std.mem.Allocator,
    entry: *Entry,
    io: std.Io,
    start_completions: u64,
    cancel_flag: *const std.atomic.Value(bool),
    deadline: ?std.Io.Clock.Timestamp,
) TokenError!?Lease {
    while (true) {
        if (closing) return error.HelperFailed;
        if (entry.completions > start_completions) {
            if (!entry.last_run_succeeded) return error.HelperFailed;
            if (!command_token.deliverable(&entry.state, entry.held_token != null)) return null;
            return @as(?Lease, try buildHeldLeaseLocked(alloc, entry, entry.held_gen));
        }
        if (cancel_flag.load(.acquire)) {
            cancelWaiterLocked(entry);
            return error.Cancelled;
        }
        if (deadlineExpired(io, deadline)) {
            cancelWaiterLocked(entry);
            return error.Timeout;
        }
        entry.changed.waitTimeout(io, &mutex, .{
            .duration = .{ .raw = .fromMilliseconds(wait_poll_ms), .clock = .awake },
        }) catch |err| switch (err) {
            error.Timeout => {},
            error.Canceled => {
                cancelWaiterLocked(entry);
                return error.Cancelled;
            },
        };
    }
}

fn cancelWaiterLocked(entry: *Entry) void {
    if (command_token.cancelled(&entry.state, true) == .stop_run) {
        entry.active_run_id +%= 1;
        entry.run_cancel.store(true, .release);
        debug_trace.logf("command_auth", "event=run_stopped conn={x}", .{entry.identity[0..4]});
    }
}

fn runTask(entry: *Entry, run_id: u64) void {
    const c_alloc = std.heap.c_allocator;
    const io = io_mod.getIo();
    const argv: []const []const u8 = entry.task_argv orelse &.{};
    var result = command_helper.run(
        c_alloc,
        argv,
        entry.task_cwd,
        &entry.run_cancel,
        command_helper.run_timeout_ms,
    ) catch {
        mutex.lockUncancelable(io);
        defer mutex.unlock(io);
        if (run_id != entry.active_run_id) return;
        const message = c_alloc.dupe(u8, "fx ran out of memory running the sign-in helper") catch null;
        failRunLocked(entry, io, message);
        return;
    };
    defer result.deinit(c_alloc);

    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    if (run_id != entry.active_run_id) return;

    switch (result) {
        .ok => |*output| switch (command_token.printed(&entry.state)) {
            .deliver => |gen| {
                entry.replaceHeld(output.token, output.expires_at_s, output.headers, gen);
                output.token = &.{};
                output.headers = &.{};
                entry.setFailureMessage(null);
                entry.last_run_succeeded = true;
                entry.completions += 1;
                entry.changed.broadcast(io);
                debug_trace.logf("command_auth", "event=token_delivered conn={x} gen={d}", .{
                    entry.identity[0..4],
                    gen,
                });
            },
            else => {},
        },
        .failed => |*failed| switch (command_token.runEnded(&entry.state)) {
            .fail_waiters => {
                const message = failed.message;
                failed.message = &.{};
                entry.setFailureMessage(message);
                entry.last_run_succeeded = false;
                entry.completions += 1;
                entry.changed.broadcast(io);
                debug_trace.logf("command_auth", "event=run_failed conn={x} kind={s}", .{
                    entry.identity[0..4],
                    @tagName(failed.failure),
                });
            },
            else => {},
        },
    }
}

fn failRunLocked(entry: *Entry, io: std.Io, message: ?[]u8) void {
    if (command_token.runEnded(&entry.state) == .fail_waiters) {
        entry.setFailureMessage(message);
        entry.last_run_succeeded = false;
        entry.completions += 1;
        entry.changed.broadcast(io);
        debug_trace.logf("command_auth", "event=run_failed conn={x}", .{entry.identity[0..4]});
    } else if (message) |unused| {
        std.heap.c_allocator.free(unused);
    }
}

fn buildHeldLeaseLocked(alloc: std.mem.Allocator, entry: *const Entry, gen: command_token.Gen) TokenError!Lease {
    const held_token = entry.held_token orelse return error.HelperFailed;
    const held_headers = entry.held_headers orelse &.{};
    const token_copy = try alloc.dupe(u8, held_token);
    errdefer secret.zeroAndFree(alloc, token_copy);
    const headers_copy = try dupeHeaders(alloc, held_headers);
    return .{
        .token = token_copy,
        .gen = gen,
        .headers = headers_copy,
    };
}

fn deadlineExpired(io: std.Io, deadline: ?std.Io.Clock.Timestamp) bool {
    const limit = deadline orelse return false;
    const now = std.Io.Clock.Timestamp.now(io, limit.clock);
    return !now.compare(.lt, limit);
}

fn dupeHeaders(alloc: std.mem.Allocator, headers: []const command_helper.Header) std.mem.Allocator.Error![]command_helper.Header {
    const copy = try alloc.alloc(command_helper.Header, headers.len);
    var filled: usize = 0;
    errdefer {
        freeHeaders(alloc, copy[0..filled]);
        alloc.free(copy);
    }
    for (headers) |header| {
        const name = try alloc.dupe(u8, header.name);
        errdefer alloc.free(name);
        const value = try alloc.dupe(u8, header.value);
        copy[filled] = .{ .name = name, .value = value };
        filled += 1;
    }
    return copy;
}

fn freeHeaders(alloc: std.mem.Allocator, headers: []command_helper.Header) void {
    for (headers) |header| {
        alloc.free(header.name);
        secret.zeroAndFree(alloc, header.value);
    }
}

fn dupeArgv(alloc: std.mem.Allocator, argv: []const []const u8) std.mem.Allocator.Error![][]u8 {
    const copy = try alloc.alloc([]u8, argv.len);
    var filled: usize = 0;
    errdefer {
        for (copy[0..filled]) |arg| alloc.free(arg);
        alloc.free(copy);
    }
    for (argv) |arg| {
        copy[filled] = try alloc.dupe(u8, arg);
        filled += 1;
    }
    return copy;
}

fn freeArgv(alloc: std.mem.Allocator, argv: [][]u8) void {
    for (argv) |arg| alloc.free(arg);
    alloc.free(argv);
}

pub fn resetForTest() void {
    shutdown();
    const io = io_mod.getIo();
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    for (&entries) |*entry| entry.clear();
    closing = false;
}
