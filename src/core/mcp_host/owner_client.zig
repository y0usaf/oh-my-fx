const std = @import("std");
const builtin = @import("builtin");
const io_mod = @import("../shared/io.zig");
const child_wait = @import("../shared/child_wait.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const process_group = @import("../shared/process_group.zig");
const net_connect = @import("../shared/net_connect.zig");
const poll_once = @import("../shared/poll_once.zig");
const self_exe = @import("../shared/self_exe.zig");
const owner = @import("owner.zig");
const owner_test_controls = @import("owner_test_controls.zig");
const wire = @import("owner_wire.zig");

const Allocator = std.mem.Allocator;

pub const max_socket_path = 103;
pub const initial_retry_ms: u64 = 5;
pub const max_retry_ms: u64 = 100;
pub const spawn_retry_ms = 1000;

pub const Error = Allocator.Error || std.Io.net.UnixAddress.InitError || error{
    SharingUnavailable,
    Closed,
};

pub const Wake = struct {
    context: *anyopaque,
    wake: *const fn (context: *anyopaque) void,
};

pub const Client = struct {
    io: std.Io,
    gpa: Allocator,
    fx_home: []const u8,
    spawn_owner: bool,
    socket_path: []u8,
    wake: Wake,
    mutex: std.Io.Mutex = .init,
    write_mutex: std.Io.Mutex = .init,
    queue: std.ArrayList([]u8) = .empty,
    queued_bytes: usize = 0,
    stream: ?std.Io.net.Stream = null,
    reader: ?std.Io.Future(std.Io.Cancelable!void) = null,
    closed: bool = false,
    last_spawn_ms: i64 = 0,
    spawned: std.ArrayList(std.c.pid_t) = .empty,
    connection_slot: ?process_group.Slot = null,

    pub fn init(io: std.Io, gpa: Allocator, fx_home: []const u8, spawn_owner: bool, wake: Wake) Error!Client {
        const socket_path = try std.Io.Dir.path.join(gpa, &.{ fx_home, owner.run_dir_name, owner.socket_name });
        errdefer gpa.free(socket_path);
        if (socket_path.len > max_socket_path) {
            debug_trace.logf("mcp-owner", "sharing unavailable reason=socket path over {d} bytes", .{max_socket_path});
            return error.SharingUnavailable;
        }
        return .{ .io = io, .gpa = gpa, .fx_home = fx_home, .spawn_owner = spawn_owner, .socket_path = socket_path, .wake = wake };
    }

    pub fn deinit(c: *Client) void {
        c.close();
        c.reapSpawned();
        c.spawned.deinit(c.gpa);
        c.gpa.free(c.socket_path);
        if (c.queue.items.len != 0) {
            debug_trace.logf("mcp-owner", "owner frames dropped reason=client ended frames={d} bytes={d}", .{ c.queue.items.len, c.queued_bytes });
        }
        for (c.queue.items) |frame| c.gpa.free(frame);
        c.queue.deinit(c.gpa);
        c.queued_bytes = 0;
    }

    fn now(c: *const Client) i64 {
        if (comptime builtin.is_test) {
            if (owner_test_controls.now_ms_hook) |hook| return hook();
        }
        return std.Io.Clock.awake.now(c.io).toMilliseconds();
    }

    fn sleepBackoff(pause_ms: u64) void {
        if (comptime builtin.is_test) {
            if (owner_test_controls.sleep_ms_hook) |hook| {
                hook(pause_ms);
                return;
            }
        }
        io_mod.sleep(pause_ms * std.time.ns_per_ms);
    }

    pub fn ensureReady(c: *Client, startup_timeout_ms: u32) Error!void {
        c.reapSpawned();
        if (c.stream != null) {
            if (!c.isClosed()) return;
            c.close();
        }
        const deadline = c.now() + startup_timeout_ms;
        var backoff_ms: u64 = initial_retry_ms;
        while (true) {
            c.connect(deadline) catch {};
            if (comptime builtin.is_test) {
                if (owner_test_controls.on_connect_attempt) |hook| hook(c.stream != null);
            }
            if (c.stream != null) return;
            var ready_pipe: ?std.Io.File = null;
            defer if (ready_pipe) |pipe| pipe.close(c.io);
            if (c.spawn_owner and c.now() - c.last_spawn_ms >= spawn_retry_ms) {
                c.last_spawn_ms = c.now();
                ready_pipe = c.spawn();
            }
            if (ready_pipe) |pipe| {
                ready_pipe = null;
                const outcome = c.waitReadyPipe(pipe, deadline);
                if (comptime builtin.is_test) {
                    if (owner_test_controls.on_ready_outcome) |hook| hook(outcome);
                }
                switch (outcome) {
                    .ready => {
                        backoff_ms = initial_retry_ms;
                        continue;
                    },
                    .eof, .timeout => {},
                }
            }
            const left = deadline - c.now();
            if (left <= 0) {
                debug_trace.logf("mcp-owner", "sharing unavailable reason=no owner within {d} ms", .{startup_timeout_ms});
                return error.SharingUnavailable;
            }
            const pause_ms: u64 = @min(backoff_ms, @as(u64, @intCast(left)));
            sleepBackoff(pause_ms);
            backoff_ms = nextRetryMs(backoff_ms);
        }
    }

    const ReadyOutcome = owner_test_controls.ReadyOutcome;

    fn nextRetryMs(current_ms: u64) u64 {
        if (current_ms == 0) return initial_retry_ms;
        return @min(current_ms *| 2, max_retry_ms);
    }

    fn waitReadyPipe(c: *Client, pipe: std.Io.File, deadline: i64) ReadyOutcome {
        var close_pipe = true;
        defer if (close_pipe) pipe.close(c.io);
        while (true) {
            const left = deadline - c.now();
            if (left <= 0) {
                debug_trace.logf("mcp-owner", "event=owner_ready_dropped reason=timeout", .{});
                return .timeout;
            }
            var fds = [_]std.posix.pollfd{.{
                .fd = pipe.handle,
                .events = std.posix.POLL.IN,
                .revents = 0,
            }};
            const outcome = poll_once.pollOnce(&fds, left) catch |err| {
                debug_trace.logf("mcp-owner", "event=owner_ready_dropped reason=poll err={s}", .{@errorName(err)});
                return .eof;
            };
            switch (outcome) {
                .interrupted => continue,
                .timed_out => {
                    debug_trace.logf("mcp-owner", "event=owner_ready_dropped reason=timeout", .{});
                    return .timeout;
                },
                .ready => {},
            }
            if (fds[0].revents & (std.posix.POLL.IN | std.posix.POLL.HUP | std.posix.POLL.ERR | std.posix.POLL.NVAL) != 0) {
                if (fds[0].revents & std.posix.POLL.NVAL != 0) {
                    close_pipe = false;
                    debug_trace.logf("mcp-owner", "event=owner_ready_eof reason=nval", .{});
                    return .eof;
                }
                var byte: [1]u8 = undefined;
                const rc = std.c.read(pipe.handle, &byte, 1);
                if (rc == 1) {
                    debug_trace.logf("mcp-owner", "event=owner_ready byte={d}", .{byte[0]});
                    return .ready;
                }
                if (rc < 0 and std.c.errno(rc) == .INTR) continue;
                if (rc == 0) {
                    debug_trace.logf("mcp-owner", "event=owner_ready_eof", .{});
                    return .eof;
                }
                debug_trace.logf("mcp-owner", "event=owner_ready_dropped reason=read errno={d}", .{@backingInt(std.c.errno(rc))});
                return .eof;
            }
        }
    }

    fn spawn(c: *Client) ?std.Io.File {
        if (comptime builtin.is_test) {
            if (owner_test_controls.spawn_hook) |hook| {
                var fds: [2]std.c.fd_t = undefined;
                if (std.c.pipe(&fds) != 0) return null;
                net_connect.setCloexec(fds[0]) catch {};
                net_connect.setCloexec(fds[1]) catch {};
                if (hook(c.io, c.fx_home, fds[1])) |pid| {
                    c.spawned.append(c.gpa, pid) catch |err| {
                        debug_trace.logf("mcp-owner", "owner pid not kept reason={s} pid={d}", .{ @errorName(err), pid });
                    };
                }
                return .{ .handle = fds[0], .flags = .{ .nonblocking = false } };
            }
        }
        const exe = self_exe.pathForPeerReexec(c.gpa) catch |err| {
            debug_trace.logf("mcp-owner", "owner not started reason=self path err={s}", .{@errorName(err)});
            return null;
        };
        defer c.gpa.free(exe);
        var argv = [_][]const u8{ exe, owner.mode, c.fx_home };
        const child = process_group.spawnOutliving(c.io, .{
            .argv = &argv,
            .stdin = .ignore,
            .stdout = .pipe,
            .stderr = .ignore,
            .pgid = 0,
        }, .mcp_owner) catch |err| {
            debug_trace.logf("mcp-owner", "owner not started err={s}", .{@errorName(err)});
            return null;
        };
        const pid = child.id orelse {
            debug_trace.logf("mcp-owner", "owner started without a pid", .{});
            if (child.stdout) |out| out.close(c.io);
            return null;
        };
        c.spawned.append(c.gpa, pid) catch |err| {
            debug_trace.logf("mcp-owner", "owner pid not kept reason={s} pid={d}", .{ @errorName(err), pid });
        };
        debug_trace.logf("mcp-owner", "owner started pid={d}", .{pid});
        if (child.stdout) |out| {
            net_connect.setCloexec(out.handle) catch {};
            return out;
        }
        return null;
    }

    fn reapSpawned(c: *Client) void {
        var system: child_wait.SystemWaitpid = .{};
        dropReaped(&c.spawned, &system);
    }

    fn connect(c: *Client, deadline: i64) !void {
        const address = std.Io.net.UnixAddress.init(c.socket_path) catch return error.SharingUnavailable;
        process_group.beginConnection() catch return error.SharingUnavailable;
        const stream = address.connect(c.io) catch {
            process_group.abandonConnection();
            return error.SharingUnavailable;
        };
        const slot = process_group.listConnection(stream.socket.handle) orelse {
            stream.close(c.io);
            return error.SharingUnavailable;
        };
        errdefer {
            process_group.releaseConnection(slot);
            stream.close(c.io);
        }
        var client = c;
        c.write_mutex.lockUncancelable(c.io);
        const sent = client.sendOn(stream, .{ .hello = .{ .pid = @intCast(std.c.getpid()) } });
        c.write_mutex.unlock(c.io);
        try sent;
        var header: [wire.header_bytes]u8 = undefined;
        try c.waitReadable(stream, deadline);
        readExact(c.io, stream, &header) catch return error.SharingUnavailable;
        const length = wire.readLength(&header) catch return error.SharingUnavailable;
        var buffer: [1024]u8 = undefined;
        if (length > buffer.len) return error.SharingUnavailable;
        try c.waitReadable(stream, deadline);
        readExact(c.io, stream, buffer[0..length]) catch return error.SharingUnavailable;
        var arena: std.heap.ArenaAllocator = .init(c.gpa);
        defer arena.deinit();
        const message = wire.decode(arena.allocator(), buffer[0..length]) catch return error.SharingUnavailable;
        switch (message) {
            .owner => |welcome| switch (welcome) {
                .welcome => {},
                else => return error.SharingUnavailable,
            },
            .client => return error.SharingUnavailable,
        }
        c.stream = stream;
        c.closed = false;
        c.reader = c.io.concurrent(readerTask, .{ c, stream }) catch |err| {
            debug_trace.logf("mcp-owner", "owner reader not started socket={s} err={s}", .{ c.socket_path, @errorName(err) });
            c.stream = null;
            c.closed = true;
            return error.SharingUnavailable;
        };
        c.mutex.lockUncancelable(c.io);
        c.connection_slot = slot;
        c.mutex.unlock(c.io);
        debug_trace.logf("mcp-owner", "owner connected socket={s}", .{c.socket_path});
    }

    fn waitReadable(c: *Client, stream: std.Io.net.Stream, deadline: i64) !void {
        while (true) {
            const left = deadline - c.now();
            if (left <= 0) return error.SharingUnavailable;
            var fds = [_]std.posix.pollfd{.{ .fd = stream.socket.handle, .events = std.posix.POLL.IN, .revents = 0 }};
            const outcome = poll_once.pollOnce(&fds, left) catch return error.SharingUnavailable;
            if (outcome == .ready) return;
        }
    }

    pub fn send(c: *Client, message: wire.ClientMessage) Error!void {
        c.write_mutex.lockUncancelable(c.io);
        defer c.write_mutex.unlock(c.io);
        if (c.isClosed()) return error.Closed;
        const stream = c.stream orelse return error.Closed;
        return c.sendOn(stream, message);
    }

    fn sendOn(c: *Client, stream: std.Io.net.Stream, message: wire.ClientMessage) Error!void {
        const frame = wire.encode(c.gpa, message) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.TooLarge => return error.SharingUnavailable,
        };
        defer c.gpa.free(frame);
        var buffer: [4096]u8 = undefined;
        var writer = stream.writer(c.io, &buffer);
        writer.interface.writeAll(frame) catch {
            c.markClosed();
            return error.Closed;
        };
        writer.interface.flush() catch {
            c.markClosed();
            return error.Closed;
        };
    }

    pub fn takeFrames(c: *Client, out: *std.ArrayList([]u8)) void {
        c.mutex.lockUncancelable(c.io);
        defer c.mutex.unlock(c.io);
        const taken = c.queue;
        c.queue = out.*;
        out.* = taken;
        c.queued_bytes = 0;
    }

    pub fn isClosed(c: *Client) bool {
        c.mutex.lockUncancelable(c.io);
        defer c.mutex.unlock(c.io);
        return c.closed;
    }

    fn markClosed(c: *Client) void {
        c.mutex.lockUncancelable(c.io);
        c.closed = true;
        c.mutex.unlock(c.io);
        c.wake.wake(c.wake.context);
    }

    pub fn close(c: *Client) void {
        c.mutex.lockUncancelable(c.io);
        const stream = c.stream;
        c.stream = null;
        c.closed = true;
        const slot = c.connection_slot;
        c.connection_slot = null;
        c.mutex.unlock(c.io);
        if (c.reader) |*reader| {
            reader.cancel(c.io) catch {};
            c.reader = null;
        }
        if (slot) |listed| process_group.releaseConnection(listed);
        if (stream) |open| open.close(c.io);
    }
};

fn readerTask(c: *Client, stream: std.Io.net.Stream) std.Io.Cancelable!void {
    var header: [wire.header_bytes]u8 = undefined;
    while (true) {
        readExact(c.io, stream, &header) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => return c.markClosed(),
        };
        const length = wire.readLength(&header) catch return c.markClosed();
        const payload = c.gpa.alloc(u8, length) catch return c.markClosed();
        readExact(c.io, stream, payload) catch |err| {
            c.gpa.free(payload);
            if (err == error.Canceled) return error.Canceled;
            return c.markClosed();
        };
        c.mutex.lockUncancelable(c.io);
        if (c.queued_bytes + payload.len > max_queue_bytes) {
            const queued = c.queued_bytes;
            c.mutex.unlock(c.io);
            c.gpa.free(payload);
            debug_trace.logf("mcp-owner", "owner frame dropped reason=queue over its cap bytes={d} queued={d}", .{ length, queued });
            return c.markClosed();
        }
        c.queue.append(c.gpa, payload) catch |err| {
            c.mutex.unlock(c.io);
            c.gpa.free(payload);
            debug_trace.logf("mcp-owner", "owner frame dropped reason=queue append bytes={d} err={s}", .{ length, @errorName(err) });
            return c.markClosed();
        };
        c.queued_bytes += payload.len;
        c.mutex.unlock(c.io);
        c.wake.wake(c.wake.context);
    }
}

fn readExact(io: std.Io, stream: std.Io.net.Stream, buffer: []u8) !void {
    var read: usize = 0;
    while (read < buffer.len) {
        var data = [_][]u8{buffer[read..]};
        const result = try stream.readWithControl(io, &data, &.{});
        if (result.data_len == 0) return error.Closed;
        read += result.data_len;
    }
}

fn dropReaped(spawned: *std.ArrayList(std.c.pid_t), waiter: anytype) void {
    var i: usize = 0;
    while (i < spawned.items.len) {
        var status: c_int = undefined;
        switch (child_wait.pollExit(spawned.items[i], &status, waiter)) {
            .still_running => i += 1,
            .exited, .failed => _ = spawned.swapRemove(i),
        }
    }
}

const testing = std.testing;

const FakeOwnerWaitpid = struct {
    replies: []const child_wait.WaitpidResult,
    calls: usize = 0,

    pub fn waitpid(self: *FakeOwnerWaitpid, _: std.posix.pid_t, _: *c_int) child_wait.WaitpidResult {
        self.calls += 1;
        if (self.calls > self.replies.len) return .{ .waited = -1, .err = .CHILD };
        return self.replies[self.calls - 1];
    }
};

const FakeOwnersWaitpid = struct {
    replies: [6][]const child_wait.WaitpidResult,
    calls: [6]usize = @splat(0),

    pub fn waitpid(self: *FakeOwnersWaitpid, pid: std.posix.pid_t, _: *c_int) child_wait.WaitpidResult {
        const index: usize = @intCast(pid);
        self.calls[index] += 1;
        const replies = self.replies[index];
        if (self.calls[index] > replies.len) return .{ .waited = -1, .err = .CHILD };
        return replies[self.calls[index] - 1];
    }
};

const max_queue_bytes = 2 * wire.max_frame_bytes;
