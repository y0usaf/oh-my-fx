const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const builtin = @import("builtin");
const hooks = @import("../../hooks/hooks.zig");
const io_mod = @import("../shared/io.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const live_groups = @import("live_groups.zig");
const process_group = @import("../shared/process_group.zig");
const child_env = @import("../child_env/child_env.zig");
const session_layout = @import("../session/session_layout.zig");
const self_exe = @import("../shared/self_exe.zig");

const Stop = enum { none, cancelled, timed_out, too_much_output };

const inline_stdin_bytes = 16 * 1024;

const poll_ms = 50;
const read_room_bytes = 256;

pub fn run(
    alloc: std.mem.Allocator,
    io: std.Io,
    base_env: ?*const std.process.Environ.Map,
    owner: live_groups.Owner,
    request: hooks.host.ProcessRequest,
) std.mem.Allocator.Error!hooks.host.ProcessResult {
    if (builtin.target.os.tag == .wasi or builtin.single_threaded) {
        return .{ .spawn_failed = try alloc.dupe(u8, "this fx build cannot run hook processes") };
    }
    if (request.cancel) |flag| {
        if (flag.load(.acquire)) return .cancelled;
    }

    if (!process_group.hasRoom()) return refuseFull(alloc, request.argv);

    var env = if (base_env) |map|
        try map.clone(alloc)
    else
        io_mod.cloneEnvironMap(alloc) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return .{ .spawn_failed = try alloc.dupe(u8, "fx could not read its environment") },
        };
    defer env.deinit();
    try child_env.apply(&env, .{
        .parent_session_id = session_layout.outerChat(),
        .executable = self_exe.programPath(),
    });
    for (request.env) |entry| try env.put(entry.name, entry.value);

    const spawned = process_group.spawn(io, .{
        .argv = request.argv,
        .cwd = .{ .path = request.cwd },
        .environ_map = &env,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .pipe,
        .pgid = 0,
    }, .{ .owner = owner }) catch |err| switch (err) {
        error.TooManyChildren => return refuseFull(alloc, request.argv),
        else => return .{ .spawn_failed = try fmt_rt.allocPrint(alloc, "{s}: {s}", .{ request.argv[0], @errorName(err) }) },
    };
    var child = spawned.child;
    const slot = spawned.slot;
    const pid = child.id.?;

    const stdin_file = child.stdin.?;
    child.stdin = null;
    var tasks: std.Io.Group = .init;
    tasks.concurrent(io, writeInput, .{ io, stdin_file, request.stdin }) catch |err| {
        if (request.stdin.len <= inline_stdin_bytes) {
            writeInput(io, stdin_file, request.stdin);
        } else {
            stdin_file.close(io);
            stopGroup(pid, request.argv[0], "no task to write its input");
            process_group.release(slot);
            _ = reap(io, &child, &tasks);
            debug_trace.logf("hooks", "could not start a task to write hook input err={s}", .{@errorName(err)});
            return .{ .spawn_failed = try alloc.dupe(u8, "fx could not start a task to write the hook's input") };
        }
    };

    var multi_reader_buffer: std.Io.File.MultiReader.Buffer(2) = undefined;
    var multi_reader: std.Io.File.MultiReader = undefined;
    multi_reader.init(alloc, io, multi_reader_buffer.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer multi_reader.deinit();
    const stdout_reader = multi_reader.reader(0);
    const stderr_reader = multi_reader.reader(1);

    const deadline = std.Io.Clock.awake.now(io).toMilliseconds() + @as(i64, request.timeout_ms);
    var stop: Stop = .none;
    while (true) {
        if (request.cancel) |flag| {
            if (flag.load(.acquire)) {
                stop = .cancelled;
                break;
            }
        }
        const now = std.Io.Clock.awake.now(io).toMilliseconds();
        if (now >= deadline) {
            stop = .timed_out;
            break;
        }
        const wait_ms = @min(poll_ms, deadline - now);
        multi_reader.fill(read_room_bytes, .{ .duration = .{
            .clock = .awake,
            .raw = .fromMilliseconds(wait_ms),
        } }) catch |err| switch (err) {
            error.Timeout => continue,
            error.EndOfStream => break,
            error.Canceled => {
                stop = .cancelled;
                break;
            },
            else => break,
        };
        if (stdout_reader.buffered().len > request.stdout_limit or
            stderr_reader.buffered().len > request.stderr_limit)
        {
            stop = .too_much_output;
            break;
        }
    }

    var exit_term: ?std.process.Child.Term = null;
    var reaped = false;
    if (stop == .none) {
        stop = watchExit(io, pid, request.cancel, deadline, &exit_term);
        reaped = stop == .none;
    }
    if (stop != .none) {
        stopGroup(pid, request.argv[0], @tagName(stop));
    }
    process_group.release(slot);
    multi_reader.batch.cancel(io);
    const term = if (reaped) finishPolled(io, &child, &tasks, exit_term) else reap(io, &child, &tasks);

    switch (stop) {
        .timed_out => return .timed_out,
        .cancelled => return .cancelled,
        .too_much_output => {
            const out = try takeOutputs(alloc, &multi_reader, request.stdout_limit, request.stderr_limit);
            return .{ .exited = .{
                .code = exitCodeOf(term),
                .stdout = out.stdout,
                .stderr = out.stderr,
                .stdout_overflow = true,
            } };
        },
        .none => {},
    }

    if (term == null) {
        return .{ .spawn_failed = try alloc.dupe(u8, "fx could not wait for the hook process") };
    }

    const out = try takeOutputs(alloc, &multi_reader, request.stdout_limit, request.stderr_limit);
    return switch (term.?) {
        .exited => |code| .{ .exited = .{ .code = code, .stdout = out.stdout, .stderr = out.stderr } },
        .signal => |sig| signaled: {
            alloc.free(out.stdout);
            break :signaled .{ .signaled = .{ .signal = @backingInt(sig), .stderr = out.stderr } };
        },
        .stopped, .unknown => signaled: {
            alloc.free(out.stdout);
            break :signaled .{ .signaled = .{ .signal = 0, .stderr = out.stderr } };
        },
    };
}

fn writeInput(io: std.Io, file: std.Io.File, stdin: []const u8) void {
    file.writeStreamingAll(io, stdin) catch {};
    file.close(io);
}

fn stopGroup(pid: std.posix.pid_t, argv0: []const u8, reason: []const u8) void {
    std.posix.kill(-pid, .KILL) catch std.posix.kill(pid, .KILL) catch {};
    debug_trace.logf("hooks", "stopped hook process {s} pid={d}: {s}", .{ argv0, pid, reason });
}

fn refuseFull(alloc: std.mem.Allocator, argv: []const []const u8) std.mem.Allocator.Error!hooks.host.ProcessResult {
    debug_trace.logf("hooks", "refused kind=hook process bytes={d} reason=too many live groups", .{argvBytes(argv)});
    return .{ .spawn_failed = try alloc.dupe(u8, "fx could not start the hook: too many hook processes are running") };
}

pub fn argvBytes(argv: []const []const u8) usize {
    var total: usize = 0;
    for (argv) |arg| total += arg.len;
    return total;
}

const Poll = union(enum) {
    running,
    exited: std.process.Child.Term,
    failed: std.posix.E,
};

fn pollExit(pid: std.posix.pid_t) Poll {
    var status: if (builtin.link_libc) c_int else i32 = undefined;
    while (true) {
        const rc = std.posix.system.wait4(pid, &status, std.posix.W.NOHANG, null);
        switch (std.posix.errno(rc)) {
            .SUCCESS => {
                if (rc == 0) return .running;
                return .{ .exited = statusToTerm(@bitCast(status)) };
            },
            .INTR => continue,
            else => |err| return .{ .failed = err },
        }
    }
}

fn statusToTerm(status: u32) std.process.Child.Term {
    return if (std.posix.W.IFEXITED(status))
        .{ .exited = std.posix.W.EXITSTATUS(status) }
    else if (std.posix.W.IFSIGNALED(status))
        .{ .signal = std.posix.W.TERMSIG(status) }
    else if (std.posix.W.IFSTOPPED(status))
        .{ .stopped = std.posix.W.STOPSIG(status) }
    else
        .{ .unknown = status };
}

fn watchExit(
    io: std.Io,
    pid: std.posix.pid_t,
    cancel: ?*const std.atomic.Value(bool),
    deadline: i64,
    exit_term: *?std.process.Child.Term,
) Stop {
    while (true) {
        if (cancel) |flag| {
            if (flag.load(.acquire)) return .cancelled;
        }
        const now = std.Io.Clock.awake.now(io).toMilliseconds();
        if (now >= deadline) return .timed_out;
        switch (pollExit(pid)) {
            .running => {},
            .exited => |term| {
                exit_term.* = term;
                return .none;
            },
            .failed => |err| {
                debug_trace.logf("hooks", "could not poll hook process pid={d} err={s}", .{ pid, @tagName(err) });
                return .none;
            },
        }
        const wait_ms = @min(poll_ms, deadline - now);
        io_mod.sleep(@as(u64, @intCast(wait_ms)) * std.time.ns_per_ms);
    }
}

fn finishPolled(
    io: std.Io,
    child: *std.process.Child,
    tasks: *std.Io.Group,
    exit_term: ?std.process.Child.Term,
) ?std.process.Child.Term {
    if (child.stdout) |file| {
        file.close(io);
        child.stdout = null;
    }
    if (child.stderr) |file| {
        file.close(io);
        child.stderr = null;
    }
    child.id = null;
    tasks.cancel(io);
    return exit_term;
}

fn reap(io: std.Io, child: *std.process.Child, tasks: *std.Io.Group) ?std.process.Child.Term {
    const protection = io.swapCancelProtection(.blocked);
    const term = child.wait(io) catch |err| blk: {
        debug_trace.logf("hooks", "could not wait for hook process err={s}", .{@errorName(err)});
        break :blk null;
    };
    _ = io.swapCancelProtection(protection);
    tasks.cancel(io);
    return term;
}

const Outputs = struct { stdout: []u8, stderr: []u8 };

fn takeOutputs(
    alloc: std.mem.Allocator,
    multi_reader: *std.Io.File.MultiReader,
    stdout_limit: usize,
    stderr_limit: usize,
) std.mem.Allocator.Error!Outputs {
    const raw_stdout = try multi_reader.toOwnedSlice(0);
    const stdout = cutOwned(alloc, raw_stdout, stdout_limit) catch |err| {
        alloc.free(raw_stdout);
        return err;
    };
    errdefer alloc.free(stdout);
    const raw_stderr = try multi_reader.toOwnedSlice(1);
    const stderr = cutOwned(alloc, raw_stderr, stderr_limit) catch |err| {
        alloc.free(raw_stderr);
        return err;
    };
    return .{ .stdout = stdout, .stderr = stderr };
}

fn cutOwned(alloc: std.mem.Allocator, bytes: []u8, limit: usize) std.mem.Allocator.Error![]u8 {
    if (bytes.len <= limit) return bytes;
    const short = alloc.dupe(u8, bytes[0..limit]) catch |err| {
        alloc.free(bytes);
        return err;
    };
    alloc.free(bytes);
    return short;
}

fn exitCodeOf(term: ?std.process.Child.Term) u8 {
    const ended = term orelse return 0;
    return switch (ended) {
        .exited => |code| code,
        else => 0,
    };
}
