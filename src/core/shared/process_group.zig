const std = @import("std");
const builtin = @import("builtin");
const debug_trace = @import("debug_trace.zig");
const close_latch = @import("close_latch.zig");

pub const Options = struct {
    argv: []const []const u8,
    cwd: std.process.Child.Cwd = .inherit,
    environ_map: ?*const std.process.Environ.Map = null,
    stdout_limit: std.Io.Limit = .unlimited,
    stderr_limit: std.Io.Limit = .unlimited,
    timeout: std.Io.Timeout = .none,
};

pub fn run(gpa: std.mem.Allocator, io: std.Io, options: Options) std.process.RunError!std.process.RunResult {
    const deadline = options.timeout.toDeadline(io);
    try enter(io);
    defer leave(io);

    const spawned = spawn(io, .{
        .argv = options.argv,
        .cwd = options.cwd,
        .environ_map = options.environ_map,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
        .pgid = 0,
    }, .{}) catch |err| return switch (err) {
        error.TooManyChildren => error.SystemResources,
        else => |e| e,
    };
    var child = spawned.child;
    const pid = child.id.?;
    const slot = spawned.slot;
    var reaped = false;
    defer if (!reaped) {
        killGroup(pid);
        release(slot);
        child.kill(io);
    };
    if (builtin.is_test) if (test_after_listing) |hook| hook(pid);

    var multi_reader_buffer: std.Io.File.MultiReader.Buffer(2) = undefined;
    var multi_reader: std.Io.File.MultiReader = undefined;
    multi_reader.init(gpa, io, multi_reader_buffer.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer multi_reader.deinit();

    const stdout_reader = multi_reader.reader(0);
    const stderr_reader = multi_reader.reader(1);
    while (multi_reader.fill(64, deadline)) |_| {
        if (options.stdout_limit.toInt()) |limit| {
            if (stdout_reader.buffered().len > limit) return error.StreamTooLong;
        }
        if (options.stderr_limit.toInt()) |limit| {
            if (stderr_reader.buffered().len > limit) return error.StreamTooLong;
        }
    } else |err| switch (err) {
        error.EndOfStream => {},
        else => |e| return e,
    }
    try multi_reader.checkAnyError();

    const term = try child.wait(io);
    reaped = true;
    release(slot);
    killGroup(pid);
    const stdout_slice = try multi_reader.toOwnedSlice(0);
    errdefer gpa.free(stdout_slice);
    const stderr_slice = try multi_reader.toOwnedSlice(1);
    errdefer gpa.free(stderr_slice);
    return .{ .stdout = stdout_slice, .stderr = stderr_slice, .term = term };
}

pub const Stop = enum(u3) {
    process = 1,
    group = 2,
    supervisor = 3,
    terminal = 4,
    connection = 5,
};

pub const supervisor_stop_signal = std.posix.SIG.USR1;

pub const Owner = u32;

pub const owner_limit: Owner = 1 << 28;

pub const How = struct {
    supervisor: bool = false,
    terminal: bool = false,
    owner: Owner = 0,
};

pub const Slot = struct {
    index: usize,
    value: Word,
};

pub const Word = if (@bitSizeOf(usize) >= 64) u64 else usize;

pub const Spawned = struct {
    child: std.process.Child,
    slot: Slot,
};

pub const SpawnError = std.process.SpawnError || error{
    TooManyChildren,
};

pub fn spawn(io: std.Io, options: std.process.SpawnOptions, how: How) SpawnError!Spawned {
    return if (comptime can_start) spawnListed(io, options, how) else error.OperationUnsupported;
}

const can_start = builtin.target.os.tag != .wasi and @bitSizeOf(Word) >= 64;

fn spawnListed(io: std.Io, options: std.process.SpawnOptions, how: How) SpawnError!Spawned {
    const leads_group = if (options.pgid) |group| group == 0 else false;
    const stop: Stop = if (how.supervisor) .supervisor else if (how.terminal) .terminal else if (leads_group) .group else .process;
    std.debug.assert(!(how.supervisor or how.terminal) or options.pgid == null);
    std.debug.assert(!(how.supervisor and how.terminal));
    try takeStart();
    defer endStart();
    const index = reserve() orelse {
        debug_trace.logf("process_group", "refused kind=child reason=every list entry is taken", .{});
        return error.TooManyChildren;
    };
    if (builtin.is_test) if (test_after_slot) |hook| hook();
    const child = std.process.spawn(io, options) catch |err| {
        entries[index].store(0, .seq_cst);
        return err;
    };
    const value = pack(child.id.?, stop, how.owner);
    entries[index].store(value, .seq_cst);
    if (close_latch.isClosing() or stopBegun()) stopEntry(value);
    return .{ .child = child, .slot = .{ .index = index, .value = value } };
}

fn takeStart() error{Canceled}!void {
    while (true) {
        close_latch.holdWhileClosing("process_start");
        var word = door.load(.seq_cst);
        while (true) {
            if (word & door_stopping != 0) return error.Canceled;
            word = door.cmpxchgWeak(word, word + 1, .seq_cst, .seq_cst) orelse break;
        }
        if (!close_latch.isClosing()) return;
        endStart();
    }
}

fn endStart() void {
    _ = door.fetchSub(1, .seq_cst);
}

fn startsInFlight() u32 {
    return door.load(.seq_cst) & ~door_stopping;
}

pub fn release(slot: Slot) void {
    _ = entries[slot.index].cmpxchgStrong(slot.value, 0, .seq_cst, .seq_cst);
}

pub const Outlives = enum {
    mcp_owner,
    mcp_stop_helper,
};

pub fn spawnOutliving(io: std.Io, options: std.process.SpawnOptions, why: Outlives) std.process.SpawnError!std.process.Child {
    try takeStart();
    defer endStart();
    debug_trace.logf("process_group", "start kind=outliving reason={s}", .{@tagName(why)});
    return std.process.spawn(io, options);
}

pub fn runChild(gpa: std.mem.Allocator, io: std.Io, options: std.process.RunOptions) (std.process.RunError || error{TooManyChildren})!std.process.RunResult {
    const spawned = try spawn(io, .{
        .exe = options.exe,
        .argv = options.argv,
        .cwd = options.cwd,
        .environ_map = options.environ_map,
        .expand_arg0 = options.expand_arg0,
        .progress_node = options.progress_node,
        .create_no_window = options.create_no_window,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
    }, .{});
    var child = spawned.child;
    defer {
        release(spawned.slot);
        child.kill(io);
    }

    var multi_reader_buffer: std.Io.File.MultiReader.Buffer(2) = undefined;
    var multi_reader: std.Io.File.MultiReader = undefined;
    multi_reader.init(gpa, io, multi_reader_buffer.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer multi_reader.deinit();
    const stdout_reader = multi_reader.reader(0);
    const stderr_reader = multi_reader.reader(1);
    while (multi_reader.fill(options.reserve_amount, options.timeout)) |_| {
        if (options.stdout_limit.toInt()) |limit| {
            if (stdout_reader.buffered().len > limit) return error.StreamTooLong;
        }
        if (options.stderr_limit.toInt()) |limit| {
            if (stderr_reader.buffered().len > limit) return error.StreamTooLong;
        }
    } else |err| switch (err) {
        error.EndOfStream => {},
        else => |e| return e,
    }
    try multi_reader.checkAnyError();

    const term = try child.wait(io);
    release(spawned.slot);
    const stdout_slice = try multi_reader.toOwnedSlice(0);
    errdefer gpa.free(stdout_slice);
    const stderr_slice = try multi_reader.toOwnedSlice(1);
    errdefer gpa.free(stderr_slice);
    return .{ .stdout = stdout_slice, .stderr = stderr_slice, .term = term };
}

pub fn killLive() void {
    for (&entries) |*entry| stopEntry(entry.load(.seq_cst));
}

pub fn killOwned(owner: Owner) void {
    std.debug.assert(owner != 0);
    for (&entries) |*entry| {
        const value = entry.load(.seq_cst);
        if (value != 0 and value != reserved and ownerOf(value) == owner) stopEntry(value);
    }
}

pub fn killTurnChildren() void {
    for (&entries) |*entry| {
        const value = entry.load(.seq_cst);
        if (value != 0 and value != reserved and ownerOf(value) != 0) stopEntry(value);
    }
}

pub fn hasRoom() bool {
    for (&entries) |*entry| {
        if (entry.load(.seq_cst) == 0) return true;
    }
    return false;
}

pub const Pass = struct {
    terminals: bool = true,
};

pub fn stopEvery(wait_ms: u32, pass: Pass) usize {
    var waited_ms: u32 = 0;
    while (startsInFlight() != 0 and waited_ms < wait_ms) : (waited_ms += stop_poll_ms) pause();
    killLive();
    if (comptime can_start) shutConnections();
    if (pass.terminals) if (terminal_stop.load(.acquire)) |stop| stop();
    while (liveCount(pass.terminals) != 0 and waited_ms < wait_ms) : (waited_ms += stop_poll_ms) {
        pause();
    }
    const left = liveCount(pass.terminals);
    debug_trace.logf("process_group", "event=close_children_stopped left={d} waited_ms={d}", .{ left, waited_ms });
    return left;
}

pub const stop_every_wait_ms: u32 = 2_000;

pub fn setTerminalStop(stop: *const fn () void) void {
    terminal_stop.store(stop, .release);
}

fn liveCount(terminals: bool) usize {
    var count: usize = startsInFlight();
    for (&entries) |*entry| {
        const value = entry.load(.seq_cst);
        if (value == 0) continue;
        if (value == reserved) {
            count += 1;
            continue;
        }
        switch (stopOf(value)) {
            .connection => {},
            .terminal => if (terminals) {
                count += 1;
            },
            else => count += 1,
        }
    }
    return count;
}

fn pause() void {
    const time: std.c.timespec = .{ .sec = 0, .nsec = stop_poll_ms * std.time.ns_per_ms };
    _ = std.c.nanosleep(&time, null);
}

pub fn beginConnection() error{Canceled}!void {
    return takeStart();
}

pub fn abandonConnection() void {
    endStart();
}

pub fn listConnection(fd: std.posix.fd_t) ?Slot {
    defer endStart();
    const index = reserve() orelse {
        debug_trace.logf("process_group", "refused kind=connection reason=every list entry is taken", .{});
        return null;
    };
    const value = pack(fd, .connection, 0);
    entries[index].store(value, .seq_cst);
    if (close_latch.isClosing() or stopBegun()) {
        lockConnections();
        defer unlockConnections();
        _ = shutConnection(value);
    }
    return .{ .index = index, .value = value };
}

pub fn releaseConnection(slot: Slot) void {
    lockConnections();
    defer unlockConnections();
    release(slot);
}

fn shutConnections() void {
    lockConnections();
    defer unlockConnections();
    var ended: usize = 0;
    for (&entries) |*entry| {
        const value = entry.load(.seq_cst);
        if (value == 0 or value == reserved or stopOf(value) != .connection) continue;
        if (shutConnection(value)) ended += 1;
    }
    debug_trace.logf("process_group", "event=close_connections_ended count={d}", .{ended});
}

fn shutConnection(value: Word) bool {
    return std.c.shutdown(pidOf(value), std.c.SHUT.RDWR) == 0;
}

fn lockConnections() void {
    while (connection_lock.cmpxchgWeak(false, true, .acquire, .monotonic) != null) std.Thread.yield() catch {};
}

fn unlockConnections() void {
    connection_lock.store(false, .release);
}

pub fn listedCount() usize {
    var count: usize = 0;
    for (&entries) |*entry| {
        const value = entry.load(.seq_cst);
        if (value != 0 and value != reserved) count += 1;
    }
    return count;
}

pub fn stopAll() void {
    _ = door.fetchOr(door_stopping, .seq_cst);
    killLive();
    var waited_ms: u32 = 0;
    while ((in_flight.load(.seq_cst) != 0 or startsInFlight() != 0) and waited_ms < stop_wait_ms) : (waited_ms += stop_poll_ms) {
        pause();
        killLive();
    }
}

pub fn resetStopForTest() void {
    if (comptime !builtin.is_test) @compileError("resetStopForTest is test-only");
    _ = door.fetchAnd(~door_stopping, .seq_cst);
}

const stop_wait_ms = 500;
const stop_poll_ms = 5;

const ending_signals = [_]std.posix.SIG{ .INT, .TERM, .HUP };
const SigInt = @typeInfo(std.posix.SIG).@"enum".tag_type;

var entries: [max_children]std.atomic.Value(Word) = @splat(.init(0));
const max_children = 512;
const reserved: Word = std.math.maxInt(Word);
var in_flight: std.atomic.Value(u32) = .init(0);
var door: std.atomic.Value(u32) = .init(0);
const door_stopping: u32 = 1 << 31;
var terminal_stop: std.atomic.Value(?*const fn () void) = .init(null);
var connection_lock: std.atomic.Value(bool) = .init(false);
var pending: std.atomic.Value(SigInt) = .init(0);
var forward_mutex: std.Io.Mutex = .init;
var taken: [ending_signals.len]bool = @splat(false);
var exit_hook_set = false;

var test_after_listing: if (builtin.is_test) ?*const fn (std.posix.pid_t) void else void =
    if (builtin.is_test) null else {};
var test_after_slot: if (builtin.is_test) ?*const fn () void else void =
    if (builtin.is_test) null else {};

const forward_handler: ?std.posix.Sigaction.handler_fn = forwardSignal;

fn actionOf(handler: ?std.posix.Sigaction.handler_fn) std.posix.Sigaction {
    return .{ .handler = .{ .handler = handler }, .mask = std.posix.sigemptyset(), .flags = 0 };
}

fn stopBegun() bool {
    return door.load(.seq_cst) & door_stopping != 0 or pending.load(.seq_cst) != 0;
}

fn enter(io: std.Io) error{Canceled}!void {
    forward_mutex.lockUncancelable(io);
    defer forward_mutex.unlock(io);
    if (stopBegun()) return error.Canceled;
    if (in_flight.load(.seq_cst) == 0) {
        for (ending_signals, &taken) |sig, *took| {
            var current: std.posix.Sigaction = undefined;
            std.posix.sigaction(sig, null, &current);
            took.* = current.handler.handler == std.posix.SIG.DFL;
            const forward = actionOf(forward_handler);
            if (took.*) std.posix.sigaction(sig, &forward, null);
        }
    }
    if (!exit_hook_set) {
        exit_hook_set = true;
        if (atexit(stopAllAtExit) != 0) debug_trace.logf("process_group", "the exit hook could not be set; a run still in flight at exit keeps its group", .{});
    }
    _ = in_flight.fetchAdd(1, .seq_cst);
}

fn leave(io: std.Io) void {
    forward_mutex.lockUncancelable(io);
    defer forward_mutex.unlock(io);
    if (in_flight.fetchSub(1, .seq_cst) != 1) return;
    for (ending_signals, &taken) |sig, *took| {
        if (!took.*) continue;
        took.* = false;
        var current: std.posix.Sigaction = undefined;
        std.posix.sigaction(sig, null, &current);
        const default = actionOf(std.posix.SIG.DFL);
        if (current.handler.handler == forward_handler) std.posix.sigaction(sig, &default, null);
    }
    const sig = pending.load(.seq_cst);
    if (sig != 0) endBySignal(@fromBackingInt(sig));
}

fn forwardSignal(sig: std.posix.SIG) callconv(.c) void {
    _ = pending.cmpxchgStrong(0, @backingInt(sig), .seq_cst, .seq_cst);
    killLive();
    if (in_flight.load(.seq_cst) == 0) endBySignal(@fromBackingInt(pending.load(.seq_cst)));
}

fn endBySignal(sig: std.posix.SIG) noreturn {
    const default = actionOf(std.posix.SIG.DFL);
    std.posix.sigaction(sig, &default, null);
    var unblock = std.posix.sigemptyset();
    std.posix.sigaddset(&unblock, sig);
    std.posix.sigprocmask(std.posix.SIG.UNBLOCK, &unblock, null);
    _ = std.c.raise(sig);
    std.c._exit(128 + @as(c_int, @intCast(@backingInt(sig))));
}

fn stopAllAtExit() callconv(.c) void {
    stopAll();
}

extern "c" fn atexit(function: *const fn () callconv(.c) void) c_int;

fn killGroup(pid: std.posix.pid_t) void {
    std.posix.kill(-pid, .KILL) catch {};
}

fn pack(id: std.posix.pid_t, stop: Stop, owner: Owner) Word {
    std.debug.assert((id > 0 or (stop == .connection and id == 0)) and owner < owner_limit);
    return @intCast((@as(u64, owner) << 35) | (@as(u64, @backingInt(stop)) << 32) | @as(u32, @bitCast(id)));
}

fn pidOf(value: Word) std.posix.pid_t {
    return @bitCast(@as(u32, @truncate(value)));
}

fn stopOf(value: Word) Stop {
    return @fromBackingInt(@as(u3, @truncate(@as(u64, value) >> 32)));
}

fn ownerOf(value: Word) Owner {
    return @intCast(@as(u64, value) >> 35);
}

fn reserve() ?usize {
    for (&entries, 0..) |*entry, index| {
        if (entry.cmpxchgStrong(0, reserved, .seq_cst, .seq_cst) == null) return index;
    }
    return null;
}

fn stopEntry(value: Word) void {
    if (comptime can_start) stopListed(value);
}

fn stopListed(value: Word) void {
    if (value == 0 or value == reserved) return;
    const pid = pidOf(value);
    switch (stopOf(value)) {
        .group => _ = std.c.kill(-pid, std.c.SIG.KILL),
        .process => _ = std.c.kill(pid, std.c.SIG.KILL),
        .supervisor => _ = std.c.kill(pid, supervisor_stop_signal),
        .terminal, .connection => {},
    }
}

pub const capacity = max_children;

pub fn fillForTest(out: []Slot) usize {
    if (comptime !builtin.is_test) @compileError("fillForTest is test-only");
    const fake_pid: std.posix.pid_t = 0x7ffffff0;
    var count: usize = 0;
    while (count < out.len) : (count += 1) {
        const index = reserve() orelse break;
        const value = pack(fake_pid, .process, 0);
        entries[index].store(value, .seq_cst);
        out[count] = .{ .index = index, .value = value };
    }
    return count;
}

pub fn stopOfListedForTest(pid: std.posix.pid_t) ?Stop {
    if (comptime !builtin.is_test) @compileError("stopOfListedForTest is test-only");
    for (&entries) |*entry| {
        const value = entry.load(.seq_cst);
        if (value != 0 and value != reserved and pidOf(value) == pid) return stopOf(value);
    }
    return null;
}

extern "c" fn getpgid(pid: std.posix.pid_t) std.posix.pid_t;
