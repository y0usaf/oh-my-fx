const std = @import("std");
const io_mod = @import("io.zig");
const net_connect = @import("net_connect.zig");

const posix = std.posix;
const Threaded = std.Io.Threaded;
const log = std.log.scoped(.testing_listener);

const stop_check_ms = 10;

pub const AcceptError = posix.PollError || std.Io.net.Server.AcceptError;

pub fn acceptUnlessStopping(
    server: *std.Io.net.Server,
    io: std.Io,
    stopping: *const std.atomic.Value(bool),
) AcceptError!?std.Io.net.Stream {
    return acceptUntilStop(server, io, stopping, .report);
}

const OnGone = enum { report, wait };

fn acceptUntilStop(
    server: *std.Io.net.Server,
    io: std.Io,
    stopping: *const std.atomic.Value(bool),
    on_gone: OnGone,
) AcceptError!?std.Io.net.Stream {
    var fds = [_]posix.pollfd{.{
        .fd = server.socket.handle,
        .events = posix.POLL.IN,
        .revents = 0,
    }};
    while (!stopping.load(.seq_cst)) {
        fds[0].revents = 0;
        if (try posix.poll(&fds, stop_check_ms) == 0) continue;
        switch (try acceptWaiting(server, io)) {
            .stream => |stream| return stream,
            .gone => |errno| if (on_gone == .report) {
                reportGone(server.socket.address.getPort(), fds[0].revents, errno);
            },
        }
    }
    return null;
}

const gone_message_max = 160;

fn reportGone(port: u16, revents: i16, errno: posix.E) void {
    var buffer: [gone_message_max]u8 = undefined;
    const text = goneMessage(&buffer, port, revents, errno) catch "poll reported a connection, but accept found none";
    log.err("{s}", .{text});
}

fn goneMessage(buffer: []u8, port: u16, revents: i16, errno: posix.E) error{NoSpaceLeft}![]const u8 {
    return std.mem.print(buffer, "poll reported a connection on port {d} (revents 0x{x}), but accept found none ({s})", .{
        port,
        @as(u16, @bitCast(revents)),
        @tagName(errno),
    });
}

pub fn acceptIfWaiting(server: *std.Io.net.Server, io: std.Io) AcceptError!?std.Io.net.Stream {
    return switch (try acceptWaiting(server, io)) {
        .stream => |stream| stream,
        .gone => null,
    };
}

const Waiting = union(enum) {
    stream: std.Io.net.Stream,
    gone: posix.E,
};

fn acceptWaiting(server: *std.Io.net.Server, io: std.Io) AcceptError!Waiting {
    const listener = server.socket.handle;
    try net_connect.setNonblocking(listener);
    var storage: Threaded.PosixAddress = undefined;
    var length: posix.socklen_t = @sizeOf(Threaded.PosixAddress);
    const fd: posix.fd_t = while (true) {
        const rc = if (Threaded.socket_flags_unsupported)
            posix.system.accept(listener, &storage.any, &length)
        else
            posix.system.accept4(listener, &storage.any, &length, posix.SOCK.CLOEXEC);
        switch (posix.errno(rc)) {
            .SUCCESS => break @intCast(rc),
            .INTR => continue,
            .AGAIN, .CONNABORTED => |errno| return .{ .gone = errno },
            .MFILE => return error.ProcessFdQuotaExceeded,
            .NFILE => return error.SystemFdQuotaExceeded,
            .NOBUFS, .NOMEM => return error.SystemResources,
            else => |err| return posix.unexpectedErrno(err),
        }
    };
    const stream: std.Io.net.Stream = .{ .socket = .{
        .handle = fd,
        .address = Threaded.addressFromPosix(&storage),
    } };
    if (Threaded.socket_flags_unsupported) {
        errdefer stream.close(io);
        try net_connect.setCloexec(fd);
        try net_connect.setBlocking(fd);
    }
    return .{ .stream = stream };
}

pub fn listenIpv6Loopback(io: std.Io) !std.Io.net.Server {
    var address: std.Io.net.IpAddress = .{ .ip6 = .loopback(0) };
    return address.listen(io, .{ .reuse_address = true }) catch |err| switch (err) {
        error.AddressFamilyUnsupported, error.AddressUnavailable => error.SkipZigTest,
        else => err,
    };
}

pub fn waitFor(flag: *const std.atomic.Value(bool), limit_ms: u32) bool {
    const io = io_mod.getIo();
    const started = std.Io.Clock.Timestamp.now(io, .awake);
    while (!flag.load(.seq_cst)) {
        const waited = started.durationTo(std.Io.Clock.Timestamp.now(io, .awake));
        if (waited.raw.toMilliseconds() >= limit_ms) return false;
        io_mod.sleep(std.time.ns_per_ms);
    }
    return true;
}

pub const ServerThread = struct {
    thread: ?std.Thread = null,
    stopping: std.atomic.Value(bool) = .init(false),
    done: std.atomic.Value(bool) = .init(false),
    mutex: std.Io.Mutex = .init,
    connection: ?std.Io.net.Stream = null,
    shut_down: bool = false,

    pub fn accept(
        self: *ServerThread,
        server: *std.Io.net.Server,
        io: std.Io,
    ) AcceptError!?std.Io.net.Stream {
        const stream = (try acceptUnlessStopping(server, io, &self.stopping)) orelse return null;
        const lock_io = io_mod.getIo();
        self.mutex.lockUncancelable(lock_io);
        defer self.mutex.unlock(lock_io);
        self.connection = stream;
        if (self.shut_down) stream.shutdown(lock_io, .both) catch {};
        return stream;
    }

    pub fn close(self: *ServerThread, io: std.Io, stream: std.Io.net.Stream) void {
        const lock_io = io_mod.getIo();
        self.mutex.lockUncancelable(lock_io);
        self.connection = null;
        self.mutex.unlock(lock_io);
        stream.close(io);
    }

    pub fn stop(
        self: *ServerThread,
        server: *std.Io.net.Server,
        limit_ms: u32,
    ) error{TestThreadStillWaiting}!void {
        self.stopping.store(true, .seq_cst);
        return self.join(server, limit_ms);
    }

    pub fn join(
        self: *ServerThread,
        server: *std.Io.net.Server,
        limit_ms: u32,
    ) error{TestThreadStillWaiting}!void {
        const thread = self.thread orelse return;
        self.thread = null;
        if (waitFor(&self.done, limit_ms)) {
            thread.join();
            return;
        }
        self.shutDown();
        connectOnce(server) catch {};
        thread.join();
        return error.TestThreadStillWaiting;
    }

    fn shutDown(self: *ServerThread) void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.shut_down = true;
        if (self.connection) |stream| stream.shutdown(io, .both) catch {};
    }
};

const Waiter = struct {
    backend: std.Io.Threaded = .init_single_threaded,
    server: std.Io.net.Server = undefined,
    serving: ServerThread = .{},
    ignores_stop: bool = false,
    ipv6: bool = false,
    started: std.atomic.Value(bool) = .init(false),
    accepted: bool = false,
    failure: ?AcceptError = null,

    fn start(self: *Waiter) !void {
        const zio = self.backend.io();
        if (self.ipv6) {
            self.server = try listenIpv6Loopback(zio);
        } else {
            var address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
            self.server = try address.listen(zio, .{ .reuse_address = true });
        }
        errdefer self.server.deinit(zio);
        self.serving.thread = try std.Thread.spawn(.{}, run, .{self});
    }

    fn run(self: *Waiter) void {
        defer self.serving.done.store(true, .seq_cst);
        const zio = self.backend.io();
        self.started.store(true, .seq_cst);
        if (self.ignores_stop) {
            const stream = self.server.accept(zio) catch |err| {
                self.failure = err;
                return;
            };
            self.accepted = true;
            stream.close(zio);
            return;
        }
        const stream = self.serving.accept(&self.server, zio) catch |err| {
            self.failure = err;
            return;
        };
        if (stream) |accepted| {
            self.accepted = true;
            self.serving.close(zio, accepted);
        }
    }

    fn finish(self: *Waiter, limit_ms: u32) !void {
        defer self.server.deinit(self.backend.io());
        try self.serving.join(&self.server, limit_ms);
    }

    fn waitUntilStarted(self: *Waiter) void {
        while (!self.started.load(.seq_cst)) io_mod.sleep(std.time.ns_per_ms);
        io_mod.sleep(50 * std.time.ns_per_ms);
    }
};

const Rivals = struct {
    backend: std.Io.Threaded = .init_single_threaded,
    server: std.Io.net.Server = undefined,
    stopping: std.atomic.Value(bool) = .init(false),
    threads: [2]?std.Thread = @splat(null),
    started: [2]std.atomic.Value(bool) = @splat(.init(false)),
    done: [2]std.atomic.Value(bool) = @splat(.init(false)),
    taken: std.atomic.Value(bool) = .init(false),
    accepted: std.atomic.Value(usize) = .init(0),
    failed: std.atomic.Value(bool) = .init(false),

    fn start(self: *Rivals) !void {
        const zio = self.backend.io();
        var address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
        self.server = try address.listen(zio, .{ .reuse_address = true });
        errdefer self.server.deinit(zio);
        for (&self.threads, 0..) |*thread, index| {
            thread.* = std.Thread.spawn(.{}, run, .{ self, index }) catch |err| {
                self.stopping.store(true, .seq_cst);
                for (self.threads[0..index]) |started| started.?.join();
                return err;
            };
        }
    }

    fn run(self: *Rivals, index: usize) void {
        defer self.done[index].store(true, .seq_cst);
        var backend: std.Io.Threaded = .init_single_threaded;
        const zio = backend.io();
        self.started[index].store(true, .seq_cst);
        const stream = acceptUntilStop(&self.server, zio, &self.stopping, .wait) catch {
            self.failed.store(true, .seq_cst);
            return;
        } orelse return;
        _ = self.accepted.fetchAdd(1, .seq_cst);
        self.taken.store(true, .seq_cst);
        stream.close(zio);
    }

    fn waitUntilStarted(self: *Rivals) void {
        for (&self.started) |*started| {
            while (!started.load(.seq_cst)) io_mod.sleep(std.time.ns_per_ms);
        }
        io_mod.sleep(20 * std.time.ns_per_ms);
    }

    fn finish(self: *Rivals, limit_ms: u32) error{TestThreadStillWaiting}!void {
        defer self.server.deinit(self.backend.io());
        self.stopping.store(true, .seq_cst);
        var still_waiting = false;
        for (&self.threads, &self.done) |*slot, *done| {
            const thread = slot.* orelse continue;
            slot.* = null;
            if (!waitFor(done, limit_ms)) {
                still_waiting = true;
                connectOnce(&self.server) catch {};
            }
            thread.join();
        }
        if (still_waiting) return error.TestThreadStillWaiting;
    }
};

fn connectOnce(server: *std.Io.net.Server) !void {
    var backend: std.Io.Threaded = .init_single_threaded;
    const zio = backend.io();
    const stream = try std.Io.net.IpAddress.connect(&server.socket.address, zio, .{ .mode = .stream });
    stream.close(zio);
}

test "a waiting accept ends when it is stopped though no client connects" {
    var waiter: Waiter = .{};
    try waiter.start();
    waiter.waitUntilStarted();
    waiter.serving.stopping.store(true, .seq_cst);
    try waiter.finish(5_000);
    try std.testing.expect(!waiter.accepted);
    try std.testing.expectEqual(@as(?AcceptError, null), waiter.failure);
}

test "a waiting accept returns the client that connects" {
    var waiter: Waiter = .{};
    try waiter.start();
    connectOnce(&waiter.server) catch |err| {
        waiter.serving.stopping.store(true, .seq_cst);
        waiter.finish(5_000) catch {};
        return err;
    };
    try waiter.finish(5_000);
    try std.testing.expect(waiter.accepted);
    try std.testing.expectEqual(@as(?AcceptError, null), waiter.failure);
}

test "a waiting accept ends at the stop when another thread takes the connection it saw" {
    for (0..10) |_| {
        var rivals: Rivals = .{};
        try rivals.start();
        rivals.waitUntilStarted();
        connectOnce(&rivals.server) catch |err| {
            rivals.finish(5_000) catch {};
            return err;
        };
        const taken = waitFor(&rivals.taken, 5_000);
        try rivals.finish(2_000);
        try std.testing.expect(taken);
        try std.testing.expectEqual(@as(usize, 1), rivals.accepted.load(.seq_cst));
        try std.testing.expect(!rivals.failed.load(.seq_cst));
    }
}

test "a waiting accept reports a connection that is gone, with the accept error" {
    var backend: std.Io.Threaded = .init_single_threaded;
    const zio = backend.io();
    var address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var server = try address.listen(zio, .{ .reuse_address = true });
    defer server.deinit(zio);
    try connectOnce(&server);
    const taken = posix.system.accept(server.socket.handle, null, null);
    try std.testing.expectEqual(posix.E.SUCCESS, posix.errno(taken));
    _ = posix.system.close(@intCast(taken));
    switch (try acceptWaiting(&server, zio)) {
        .stream => |stream| {
            stream.close(zio);
            return error.TestUnexpectedResult;
        },
        .gone => |errno| try std.testing.expectEqual(posix.E.AGAIN, errno),
    }
}

test "the report of a gone connection names the port, the poll result and the accept error" {
    var buffer: [gone_message_max]u8 = undefined;
    try std.testing.expectEqualStrings(
        "poll reported a connection on port 43210 (revents 0x1), but accept found none (AGAIN)",
        try goneMessage(&buffer, 43210, posix.POLL.IN, .AGAIN),
    );
}

test "a stream the waiting accept returns blocks and is closed on exec" {
    var backend: std.Io.Threaded = .init_single_threaded;
    const zio = backend.io();
    var address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var server = try address.listen(zio, .{ .reuse_address = true });
    defer server.deinit(zio);
    try connectOnce(&server);
    var stopping = std.atomic.Value(bool).init(false);
    const stream = (try acceptUnlessStopping(&server, zio, &stopping)).?;
    defer stream.close(zio);
    const flags = std.posix.system.fcntl(stream.socket.handle, std.posix.F.GETFL, @as(usize, 0));
    try std.testing.expect(flags >= 0);
    const nonblock: usize = @as(usize, 1) << @bitOffsetOf(std.posix.O, "NONBLOCK");
    try std.testing.expectEqual(@as(usize, 0), @as(usize, @intCast(flags)) & nonblock);
    const fd_flags = std.posix.system.fcntl(stream.socket.handle, std.posix.F.GETFD, @as(usize, 0));
    try std.testing.expect(fd_flags >= 0);
    try std.testing.expect(@as(usize, @intCast(fd_flags)) & std.posix.FD_CLOEXEC != 0);
}

test "a stop that the thread ignores fails within its limit" {
    const limit_ms = 300;
    var waiter: Waiter = .{ .ignores_stop = true };
    try waiter.start();
    waiter.waitUntilStarted();
    const io = io_mod.getIo();
    const started = std.Io.Clock.Timestamp.now(io, .awake);
    waiter.serving.stopping.store(true, .seq_cst);
    try std.testing.expectError(error.TestThreadStillWaiting, waiter.finish(limit_ms));
    const elapsed_ms = started.durationTo(std.Io.Clock.Timestamp.now(io, .awake)).raw.toMilliseconds();
    try std.testing.expect(elapsed_ms >= limit_ms);
    try std.testing.expect(elapsed_ms < limit_ms + 1_000);
    try std.testing.expect(waiter.accepted);
}

test "a stop that the thread ignores wakes an IPv6 listener within its limit" {
    const limit_ms = 300;
    var waiter: Waiter = .{ .ignores_stop = true, .ipv6 = true };
    try waiter.start();
    waiter.waitUntilStarted();
    const io = io_mod.getIo();
    const started = std.Io.Clock.Timestamp.now(io, .awake);
    waiter.serving.stopping.store(true, .seq_cst);
    try std.testing.expectError(error.TestThreadStillWaiting, waiter.finish(limit_ms));
    const elapsed_ms = started.durationTo(std.Io.Clock.Timestamp.now(io, .awake)).raw.toMilliseconds();
    try std.testing.expect(elapsed_ms >= limit_ms);
    try std.testing.expect(elapsed_ms < limit_ms + 1_000);
    try std.testing.expect(waiter.accepted);
}
