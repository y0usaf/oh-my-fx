const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const builtin = @import("builtin");
const hooks = @import("../../hooks/hooks.zig");
const io_mod = @import("../shared/io.zig");
const test_signal = @import("test_signal.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const live_groups = @import("live_groups.zig");
const process_group = @import("../shared/process_group.zig");
const close_latch = @import("../shared/close_latch.zig");
const testing_pid = @import("../shared/testing_pid.zig");
const test_markers = @import("../shared/test_markers.zig");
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

fn closeChildPipes(io: std.Io, child: *std.process.Child) void {
    if (child.stdin) |file| file.close(io);
    child.stdin = null;
    if (child.stdout) |file| file.close(io);
    child.stdout = null;
    if (child.stderr) |file| file.close(io);
    child.stderr = null;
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

fn testEnv(alloc: std.mem.Allocator) std.mem.Allocator.Error!std.process.Environ.Map {
    var env = std.process.Environ.Map.init(alloc);
    errdefer env.deinit();
    try env.put("PATH", "/usr/bin:/bin");
    return env;
}

fn freeResult(alloc: std.mem.Allocator, result: hooks.host.ProcessResult) void {
    switch (result) {
        .exited => |exited| {
            alloc.free(exited.stdout);
            alloc.free(exited.stderr);
        },
        .signaled => |signaled| alloc.free(signaled.stderr),
        .spawn_failed => |text| alloc.free(text),
        .timed_out, .cancelled => {},
    }
}

const started_deadline_ms = 5000;

const StartWatch = struct {
    flag: *std.atomic.Value(bool),
    signal: *test_signal.Signal,
    pid: ?std.posix.pid_t = null,
};

fn cancelWhenSignaled(watch: *StartWatch) void {
    var buf: [64]u8 = undefined;
    const line = watch.signal.waitLine(&buf, started_deadline_ms) catch {
        watch.flag.store(true, .release);
        return;
    };
    watch.pid = parsePid(line);
    watch.flag.store(true, .release);
}

fn parsePid(line: []const u8) ?std.posix.pid_t {
    return testing_pid.parse(line) catch null;
}

test "a hook reads its input and both streams come back" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var env = try testEnv(alloc);
    defer env.deinit();

    const result = try run(alloc, io, &env, live_groups.newOwner(), .{
        .argv = &.{ "/bin/sh", "-c", "cat; printf err >&2; exit 3" },
        .stdin = "hello",
        .cwd = "/tmp",
        .env = &.{},
        .timeout_ms = 5000,
        .stdout_limit = 1024 * 1024,
        .stderr_limit = 64 * 1024,
        .cancel = null,
    });
    defer freeResult(alloc, result);

    const exited = result.exited;
    try std.testing.expectEqual(@as(u8, 3), exited.code);
    try std.testing.expectEqualStrings("hello", exited.stdout);
    try std.testing.expectEqualStrings("err", exited.stderr);
}

test "no hook process starts once a close saved" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    close_latch.resetForTest();
    defer close_latch.resetForTest();
    var env = try testEnv(alloc);
    defer env.deinit();
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    const dir_path = try io_mod.dirRealpathAlloc(alloc, dir.dir, ".");
    defer alloc.free(dir_path);
    const marker = try std.Io.Dir.path.join(alloc, &.{ dir_path, "ran" });
    defer alloc.free(marker);
    const script = try alloc.print("touch '{s}'", .{marker});
    defer alloc.free(script);

    close_latch.close();
    const Hook = struct {
        fn start(a: std.mem.Allocator, hook_io: std.Io, hook_env: *const std.process.Environ.Map, argv: []const []const u8, done: *std.atomic.Value(bool)) void {
            const result = run(a, hook_io, hook_env, live_groups.newOwner(), .{
                .argv = argv,
                .stdin = "",
                .cwd = "/tmp",
                .env = &.{},
                .timeout_ms = 5000,
                .stdout_limit = 1024,
                .stderr_limit = 1024,
                .cancel = null,
            }) catch return;
            freeResult(a, result);
            done.store(true, .seq_cst);
        }
    };
    var done: std.atomic.Value(bool) = .init(false);
    const argv = [_][]const u8{ "/bin/sh", "-c", script };
    const thread = try std.Thread.spawn(.{}, Hook.start, .{ alloc, io, &env, &argv, &done });
    while (close_latch.heldForTest() == 0) std.Thread.yield() catch {};
    const ran_while_closing = test_markers.pathExists(marker);
    const returned_while_closing = done.load(.seq_cst);
    close_latch.resetForTest();
    thread.join();
    try std.testing.expect(!ran_while_closing);
    try std.testing.expect(!returned_while_closing);
}

test "hook environment adds AI_AGENT and the request entries win" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var env = try testEnv(alloc);
    defer env.deinit();

    const result = try run(alloc, io, &env, live_groups.newOwner(), .{
        .argv = &.{ "/bin/sh", "-c", "printf %s \"$FX_HOOK_EVENT:$AI_AGENT\"" },
        .stdin = "",
        .cwd = "/tmp",
        .env = &.{.{ .name = "FX_HOOK_EVENT", .value = "PreToolUse" }},
        .timeout_ms = 5000,
        .stdout_limit = 1024 * 1024,
        .stderr_limit = 64 * 1024,
        .cancel = null,
    });
    defer freeResult(alloc, result);

    try std.testing.expectEqualStrings("PreToolUse:fx", result.exited.stdout);
}

test "a hook sees the session its event names, never one fx inherited" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var env = try testEnv(alloc);
    defer env.deinit();
    try env.put("FX_SESSION_ID", "outer-session");
    const print_session = [_][]const u8{ "/bin/sh", "-c", "printf %s \"${FX_SESSION_ID-unset}\"" };

    const without = try run(alloc, io, &env, live_groups.newOwner(), .{
        .argv = &print_session,
        .stdin = "",
        .cwd = "/tmp",
        .env = &.{},
        .timeout_ms = 5000,
        .stdout_limit = 1024 * 1024,
        .stderr_limit = 64 * 1024,
        .cancel = null,
    });
    defer freeResult(alloc, without);
    try std.testing.expectEqualStrings("unset", without.exited.stdout);

    const with = try run(alloc, io, &env, live_groups.newOwner(), .{
        .argv = &print_session,
        .stdin = "",
        .cwd = "/tmp",
        .env = &.{.{ .name = "FX_SESSION_ID", .value = "own-session" }},
        .timeout_ms = 5000,
        .stdout_limit = 1024 * 1024,
        .stderr_limit = 64 * 1024,
        .cancel = null,
    });
    defer freeResult(alloc, with);
    try std.testing.expectEqualStrings("own-session", with.exited.stdout);
}

test "a hook starts in the directory it is given" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var env = try testEnv(alloc);
    defer env.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(path);

    const result = try run(alloc, io, &env, live_groups.newOwner(), .{
        .argv = &.{"/bin/pwd"},
        .stdin = "",
        .cwd = path,
        .env = &.{},
        .timeout_ms = 5000,
        .stdout_limit = 1024 * 1024,
        .stderr_limit = 64 * 1024,
        .cancel = null,
    });
    defer freeResult(alloc, result);

    const expected = try alloc.print("{s}\n", .{path});
    defer alloc.free(expected);
    try std.testing.expectEqualStrings(expected, result.exited.stdout);
}

test "a hook that runs too long is stopped" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var env = try testEnv(alloc);
    defer env.deinit();

    const started = io_mod.milliTimestamp();
    const result = try run(alloc, io, &env, live_groups.newOwner(), .{
        .argv = &.{ "/bin/sh", "-c", "sleep 5" },
        .stdin = "",
        .cwd = "/tmp",
        .env = &.{},
        .timeout_ms = 200,
        .stdout_limit = 1024 * 1024,
        .stderr_limit = 64 * 1024,
        .cancel = null,
    });
    const elapsed = io_mod.milliTimestamp() - started;
    defer freeResult(alloc, result);

    try std.testing.expect(result == .timed_out);
    try std.testing.expect(elapsed < 3000);
}

test "an already cancelled hook never starts" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var env = try testEnv(alloc);
    defer env.deinit();
    var flag = std.atomic.Value(bool).init(true);

    const result = try run(alloc, io, &env, live_groups.newOwner(), .{
        .argv = &.{ "/bin/sh", "-c", "exit 0" },
        .stdin = "",
        .cwd = "/tmp",
        .env = &.{},
        .timeout_ms = 5000,
        .stdout_limit = 1024 * 1024,
        .stderr_limit = 64 * 1024,
        .cancel = &flag,
    });
    defer freeResult(alloc, result);

    try std.testing.expect(result == .cancelled);
}

test "a hook is stopped when it is cancelled while running" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var env = try testEnv(alloc);
    defer env.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);
    var pid_signal = try test_signal.Signal.create(alloc, dir, "pid");
    defer pid_signal.deinit(alloc);
    const script = try alloc.print("echo $$ > '{s}'; exec sleep 5", .{pid_signal.path});
    defer alloc.free(script);
    var flag = std.atomic.Value(bool).init(false);
    var watch: StartWatch = .{ .flag = &flag, .signal = &pid_signal };
    const canceller = try std.Thread.spawn(.{}, cancelWhenSignaled, .{&watch});
    defer canceller.join();

    const started = io_mod.milliTimestamp();
    const result = try run(alloc, io, &env, live_groups.newOwner(), .{
        .argv = &.{ "/bin/sh", "-c", script },
        .stdin = "",
        .cwd = "/tmp",
        .env = &.{},
        .timeout_ms = 10000,
        .stdout_limit = 1024 * 1024,
        .stderr_limit = 64 * 1024,
        .cancel = &flag,
    });
    const elapsed = io_mod.milliTimestamp() - started;
    defer freeResult(alloc, result);

    try std.testing.expect(result == .cancelled);
    try std.testing.expect(elapsed < 3000);
    try std.testing.expect(watch.pid != null);
}

test "a hook that finds the list full does not start" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var env = try testEnv(alloc);
    defer env.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);
    const marker = try alloc.print("{s}/started", .{dir});
    defer alloc.free(marker);
    const script = try alloc.print("touch '{s}'", .{marker});
    defer alloc.free(script);

    var taken: [process_group.capacity]process_group.Slot = undefined;
    const count = process_group.fillForTest(&taken);
    defer for (taken[0..count]) |slot| process_group.release(slot);

    const result = try run(alloc, io, &env, live_groups.newOwner(), .{
        .argv = &.{ "/bin/sh", "-c", script },
        .stdin = "",
        .cwd = "/tmp",
        .env = &.{},
        .timeout_ms = 5000,
        .stdout_limit = 1024,
        .stderr_limit = 1024,
        .cancel = null,
    });
    defer freeResult(alloc, result);

    try std.testing.expect(result == .spawn_failed);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.openFileAbsolute(io, marker, .{}));
}

test "a hook run frees its group slot on success, on timeout, and on cancel" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var env = try testEnv(alloc);
    defer env.deinit();
    const before = process_group.listedCount();

    const exited = try run(alloc, io, &env, live_groups.newOwner(), .{
        .argv = &.{ "/bin/sh", "-c", "exit 0" },
        .stdin = "",
        .cwd = "/tmp",
        .env = &.{},
        .timeout_ms = 5000,
        .stdout_limit = 1024,
        .stderr_limit = 1024,
        .cancel = null,
    });
    defer freeResult(alloc, exited);
    try std.testing.expect(exited == .exited);
    try std.testing.expectEqual(before, process_group.listedCount());

    const timed_out = try run(alloc, io, &env, live_groups.newOwner(), .{
        .argv = &.{ "/bin/sh", "-c", "exec sleep 30" },
        .stdin = "",
        .cwd = "/tmp",
        .env = &.{},
        .timeout_ms = 300,
        .stdout_limit = 1024,
        .stderr_limit = 1024,
        .cancel = null,
    });
    try std.testing.expect(timed_out == .timed_out);
    try std.testing.expectEqual(before, process_group.listedCount());

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);
    var pid_signal = try test_signal.Signal.create(alloc, dir, "pid");
    defer pid_signal.deinit(alloc);
    const script = try alloc.print("echo $$ > '{s}'; exec sleep 30", .{pid_signal.path});
    defer alloc.free(script);
    var flag = std.atomic.Value(bool).init(false);
    var watch: StartWatch = .{ .flag = &flag, .signal = &pid_signal };
    const canceller = try std.Thread.spawn(.{}, cancelWhenSignaled, .{&watch});
    defer canceller.join();
    const cancelled = try run(alloc, io, &env, live_groups.newOwner(), .{
        .argv = &.{ "/bin/sh", "-c", script },
        .stdin = "",
        .cwd = "/tmp",
        .env = &.{},
        .timeout_ms = 10000,
        .stdout_limit = 1024,
        .stderr_limit = 1024,
        .cancel = &flag,
    });
    try std.testing.expect(cancelled == .cancelled);
    try std.testing.expect(watch.pid != null);
    try std.testing.expectEqual(before, process_group.listedCount());
}

fn runOutputClosingHook(
    alloc: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    dir: []const u8,
    timeout_ms: u32,
    cancel: ?*std.atomic.Value(bool),
) std.mem.Allocator.Error!hooks.host.ProcessResult {
    const script = try alloc.print("echo $$ > '{s}/pid'; exec >/dev/null 2>&1; exec sleep 5", .{dir});
    defer alloc.free(script);
    return run(alloc, io, env, live_groups.newOwner(), .{
        .argv = &.{ "/bin/sh", "-c", script },
        .stdin = "",
        .cwd = "/tmp",
        .env = &.{},
        .timeout_ms = timeout_ms,
        .stdout_limit = 1024 * 1024,
        .stderr_limit = 64 * 1024,
        .cancel = cancel,
    });
}

fn hookGroup(alloc: std.mem.Allocator, io: std.Io, dir: std.Io.Dir) !std.posix.pid_t {
    var file = try dir.openFile(io, "pid", .{});
    defer file.close(io);
    const bytes = try io_mod.readFileToEnd(alloc, &file, 64);
    defer alloc.free(bytes);
    return testing_pid.parse(bytes);
}

test "a hook that closes its output is still stopped at its timeout" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var env = try testEnv(alloc);
    defer env.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);

    const started = io_mod.milliTimestamp();
    const result = try runOutputClosingHook(alloc, io, &env, dir, 300, null);
    const elapsed = io_mod.milliTimestamp() - started;
    defer freeResult(alloc, result);

    try std.testing.expect(result == .timed_out);
    try std.testing.expect(elapsed < 2000);
    try std.testing.expect(test_signal.groupGone(try hookGroup(alloc, io, tmp.dir)));
}

test "a hook that closes its output is stopped by a cancel" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var env = try testEnv(alloc);
    defer env.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);
    var flag = std.atomic.Value(bool).init(false);
    var pid_signal = try test_signal.Signal.create(alloc, dir, "pid");
    defer pid_signal.deinit(alloc);
    var watch: StartWatch = .{ .flag = &flag, .signal = &pid_signal };
    const canceller = try std.Thread.spawn(.{}, cancelWhenSignaled, .{&watch});
    defer canceller.join();

    const started = io_mod.milliTimestamp();
    const result = try runOutputClosingHook(alloc, io, &env, dir, 10000, &flag);
    const elapsed = io_mod.milliTimestamp() - started;
    defer freeResult(alloc, result);

    try std.testing.expect(result == .cancelled);
    try std.testing.expect(elapsed < 2000);
    try std.testing.expect(watch.pid != null);
    try std.testing.expect(test_signal.groupGone(watch.pid.?));
}

test "a hook that closes its output and exits at once keeps its exit code" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var env = try testEnv(alloc);
    defer env.deinit();

    const started = io_mod.milliTimestamp();
    const result = try run(alloc, io, &env, live_groups.newOwner(), .{
        .argv = &.{ "/bin/sh", "-c", "exec >/dev/null 2>&1; exit 0" },
        .stdin = "",
        .cwd = "/tmp",
        .env = &.{},
        .timeout_ms = 5000,
        .stdout_limit = 1024 * 1024,
        .stderr_limit = 64 * 1024,
        .cancel = null,
    });
    const elapsed = io_mod.milliTimestamp() - started;
    defer freeResult(alloc, result);

    try std.testing.expect(result == .exited);
    try std.testing.expectEqual(@as(u8, 0), result.exited.code);
    try std.testing.expect(elapsed < 2000);
}

test "too much stdout stops the hook and keeps the first bytes" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var env = try testEnv(alloc);
    defer env.deinit();

    const result = try run(alloc, io, &env, live_groups.newOwner(), .{
        .argv = &.{ "/bin/sh", "-c", "head -c 300000 /dev/zero" },
        .stdin = "",
        .cwd = "/tmp",
        .env = &.{},
        .timeout_ms = 10000,
        .stdout_limit = 100000,
        .stderr_limit = 64 * 1024,
        .cancel = null,
    });
    defer freeResult(alloc, result);

    const exited = result.exited;
    try std.testing.expect(exited.stdout_overflow);
    try std.testing.expectEqual(@as(usize, 100000), exited.stdout.len);
}

test "a hook that cannot start says why" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var env = try testEnv(alloc);
    defer env.deinit();

    const result = try run(alloc, io, &env, live_groups.newOwner(), .{
        .argv = &.{"/nonexistent/fx-hook"},
        .stdin = "",
        .cwd = "/tmp",
        .env = &.{},
        .timeout_ms = 5000,
        .stdout_limit = 1024 * 1024,
        .stderr_limit = 64 * 1024,
        .cancel = null,
    });
    defer freeResult(alloc, result);

    try std.testing.expect(std.mem.find(u8, result.spawn_failed, "/nonexistent/fx-hook") != null);
}

test "a hook that ignores a large input does not deadlock" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var env = try testEnv(alloc);
    defer env.deinit();
    const big = try alloc.alloc(u8, 200_000);
    defer alloc.free(big);
    @memset(big, 'a');

    const result = try run(alloc, io, &env, live_groups.newOwner(), .{
        .argv = &.{ "/bin/sh", "-c", "exit 0" },
        .stdin = big,
        .cwd = "/tmp",
        .env = &.{},
        .timeout_ms = 5000,
        .stdout_limit = 1024 * 1024,
        .stderr_limit = 64 * 1024,
        .cancel = null,
    });
    defer freeResult(alloc, result);

    try std.testing.expectEqual(@as(u8, 0), result.exited.code);
}

test "a hook stopped by a signal says so" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var env = try testEnv(alloc);
    defer env.deinit();

    const result = try run(alloc, io, &env, live_groups.newOwner(), .{
        .argv = &.{ "/bin/sh", "-c", "kill -9 $$" },
        .stdin = "",
        .cwd = "/tmp",
        .env = &.{},
        .timeout_ms = 5000,
        .stdout_limit = 1024 * 1024,
        .stderr_limit = 64 * 1024,
        .cancel = null,
    });
    defer freeResult(alloc, result);

    try std.testing.expectEqual(@as(u32, 9), result.signaled.signal);
}

test "a background job that holds the output open runs into the deadline" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var env = try testEnv(alloc);
    defer env.deinit();

    const holding = try run(alloc, io, &env, live_groups.newOwner(), .{
        .argv = &.{ "/bin/sh", "-c", "sleep 3 & exit 0" },
        .stdin = "",
        .cwd = "/tmp",
        .env = &.{},
        .timeout_ms = 300,
        .stdout_limit = 1024 * 1024,
        .stderr_limit = 64 * 1024,
        .cancel = null,
    });
    defer freeResult(alloc, holding);
    try std.testing.expect(holding == .timed_out);

    const started = io_mod.milliTimestamp();
    const closed = try run(alloc, io, &env, live_groups.newOwner(), .{
        .argv = &.{ "/bin/sh", "-c", "sleep 3 >/dev/null 2>&1 & exit 0" },
        .stdin = "",
        .cwd = "/tmp",
        .env = &.{},
        .timeout_ms = 2000,
        .stdout_limit = 1024 * 1024,
        .stderr_limit = 64 * 1024,
        .cancel = null,
    });
    const elapsed = io_mod.milliTimestamp() - started;
    defer freeResult(alloc, closed);
    try std.testing.expectEqual(@as(u8, 0), closed.exited.code);
    try std.testing.expect(elapsed < 1500);
}

test "too much stderr stops the hook and keeps the first bytes" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var env = try testEnv(alloc);
    defer env.deinit();

    const result = try run(alloc, io, &env, live_groups.newOwner(), .{
        .argv = &.{ "/bin/sh", "-c", "head -c 100000 /dev/zero >&2" },
        .stdin = "",
        .cwd = "/tmp",
        .env = &.{},
        .timeout_ms = 10000,
        .stdout_limit = 1024 * 1024,
        .stderr_limit = 20000,
        .cancel = null,
    });
    defer freeResult(alloc, result);

    const exited = result.exited;
    try std.testing.expect(exited.stdout_overflow);
    try std.testing.expectEqual(@as(usize, 20000), exited.stderr.len);
}

test "a background job that keeps stdin open does not hang the run" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var env = try testEnv(alloc);
    defer env.deinit();
    const big = try alloc.alloc(u8, 300_000);
    defer alloc.free(big);
    @memset(big, 'a');

    const started = std.Io.Clock.awake.now(io).toMilliseconds();
    const result = try run(alloc, io, &env, live_groups.newOwner(), .{
        .argv = &.{ "/bin/sh", "-c", "sleep 3 >/dev/null 2>&1 & exit 0" },
        .stdin = big,
        .cwd = "/tmp",
        .env = &.{},
        .timeout_ms = 5000,
        .stdout_limit = 1024 * 1024,
        .stderr_limit = 64 * 1024,
        .cancel = null,
    });
    const elapsed = std.Io.Clock.awake.now(io).toMilliseconds() - started;
    defer freeResult(alloc, result);

    try std.testing.expectEqual(@as(u8, 0), result.exited.code);
    try std.testing.expect(elapsed < 1500);
}
