const std = @import("std");
const builtin = @import("builtin");
const debug_trace = @import("debug_trace.zig");
const os_errors = @import("os_errors.zig");

const posix = std.posix;
const net = std.Io.net;
const Threaded = std.Io.Threaded;

const supported = switch (builtin.target.os.tag) {
    .macos, .linux => true,
    else => false,
};

pub const cancel_check_ms = 20;

var wrapped_vtable: std.Io.VTable = undefined;
var wrapped_inner: ?*const std.Io.VTable = null;

pub fn wrap(inner: std.Io) std.Io {
    if (comptime !supported) return inner;
    if (wrapped_inner) |vtable| {
        std.debug.assert(vtable == inner.vtable);
    } else {
        wrapped_vtable = inner.vtable.*;
        wrapped_vtable.netConnectIp = netConnectIp;
        wrapped_inner = inner.vtable;
    }
    return .{ .userdata = inner.userdata, .vtable = &wrapped_vtable };
}

pub const tunnels_supported = supported;

pub const tunnel_host = "100::";
const tunnel_ip6: [16]u8 = .{ 0x01, 0x00 } ++ @as([14]u8, @splat(0));

const TunnelSlot = struct { port: u16, socket: net.Socket };
const max_tunnels = 32;
var tunnel_lock: std.Io.Mutex = .init;
var tunnel_slots: [max_tunnels]?TunnelSlot = @splat(null);

pub fn putTunnel(io: std.Io, socket: net.Socket) error{TooManyTunnels}!u16 {
    tunnel_lock.lockUncancelable(io);
    defer tunnel_lock.unlock(io);
    const free = for (&tunnel_slots) |*slot| {
        if (slot.* == null) break slot;
    } else return error.TooManyTunnels;
    const port = while (true) {
        var bytes: [2]u8 = undefined;
        io.random(&bytes);
        const candidate = std.mem.readInt(u16, &bytes, .little);
        if (candidate != 0 and !tunnelPortInUse(candidate)) break candidate;
    };
    free.* = .{ .port = port, .socket = socket };
    return port;
}

fn tunnelPortInUse(port: u16) bool {
    for (tunnel_slots) |slot| {
        if (slot) |kept| if (kept.port == port) return true;
    }
    return false;
}

fn takeTunnel(io: std.Io, port: u16) ?net.Socket {
    tunnel_lock.lockUncancelable(io);
    defer tunnel_lock.unlock(io);
    for (&tunnel_slots) |*slot| {
        const kept = slot.* orelse continue;
        if (kept.port != port) continue;
        slot.* = null;
        return kept.socket;
    }
    return null;
}

pub fn dropTunnel(io: std.Io, port: u16) void {
    const socket = takeTunnel(io, port) orelse return;
    socket.close(io);
    debug_trace.logf("proxy", "event=tunnel_dropped port={d} reason=not_taken", .{port});
}

fn isTunnelAddress(address: *const net.IpAddress) ?u16 {
    return switch (address.*) {
        .ip6 => |a| if (std.mem.eql(u8, &a.bytes, &tunnel_ip6)) a.port else null,
        .ip4 => null,
    };
}

fn netConnectIp(
    userdata: ?*anyopaque,
    address: *const net.IpAddress,
    options: net.IpAddress.ConnectOptions,
) net.IpAddress.ConnectError!net.Socket {
    const inner = wrapped_inner.?;
    const io: std.Io = .{ .userdata = userdata, .vtable = inner };
    if (isTunnelAddress(address)) |port| {
        if (takeTunnel(io, port)) |socket| return socket;
        debug_trace.logf("proxy", "event=tunnel_connect_refused port={d} reason=no_tunnel", .{port});
        return error.ConnectionRefused;
    }
    if (options.timeout != .none or !std.options.networking) return inner.netConnectIp(userdata, address, options);
    unexpected_errno = 0;
    return connect(io, address, options) catch |err| {
        if (err == error.Unexpected) os_errors.note(io, .connect, unexpected_errno);
        return err;
    };
}

threadlocal var unexpected_errno: u16 = 0;

fn unexpected(err: posix.E) error{Unexpected} {
    unexpected_errno = @backingInt(err);
    return posix.unexpectedErrno(err);
}

fn connect(
    io: std.Io,
    address: *const net.IpAddress,
    options: net.IpAddress.ConnectOptions,
) net.IpAddress.ConnectError!net.Socket {
    return connectWith(startConnect, io, address, options);
}

fn startConnect(fd: posix.fd_t, address: *const posix.sockaddr, length: posix.socklen_t) posix.E {
    return posix.errno(posix.system.connect(fd, address, length));
}

fn connectWith(
    comptime start: anytype,
    io: std.Io,
    address: *const net.IpAddress,
    options: net.IpAddress.ConnectOptions,
) net.IpAddress.ConnectError!net.Socket {
    try io.checkCancel();
    const fd = try openSocket(Threaded.posixAddressFamily(address), options);
    const socket = connectOpened(start, io, fd, address) catch |err| {
        traceConnect(fd, "done", resultName(err));
        Threaded.closeFd(fd);
        return err;
    };
    traceConnect(fd, "done", "ok");
    return socket;
}

fn connectOpened(
    comptime start: anytype,
    io: std.Io,
    fd: posix.fd_t,
    address: *const net.IpAddress,
) net.IpAddress.ConnectError!net.Socket {
    var storage: Threaded.PosixAddress = undefined;
    const length = Threaded.addressToPosix(address, &storage);
    traceConnect(fd, "start", null);
    switch (start(fd, &storage.any, length)) {
        .SUCCESS => {},
        .INTR => {
            traceConnect(fd, "intr", null);
            try awaitConnected(io, fd);
        },
        .INPROGRESS => try awaitConnected(io, fd),
        else => |err| return connectError(err),
    }
    try setBlocking(fd);
    return .{ .handle = fd, .address = try localAddress(fd) };
}

fn traceConnect(fd: posix.fd_t, comptime event: []const u8, result: ?[]const u8) void {
    if (result) |name| {
        debug_trace.logf("net", "connect fd={d} event=" ++ event ++ " result={s}", .{ fd, name });
    } else {
        debug_trace.logf("net", "connect fd={d} event=" ++ event, .{fd});
    }
}

fn resultName(err: net.IpAddress.ConnectError) []const u8 {
    return switch (err) {
        error.Canceled => "canceled",
        error.ConnectionRefused => "refused",
        else => "other",
    };
}

fn awaitConnected(io: std.Io, fd: posix.fd_t) net.IpAddress.ConnectError!void {
    while (true) {
        var fds = [_]posix.pollfd{.{ .fd = fd, .events = posix.POLL.OUT, .revents = 0 }};
        const ready = posix.system.poll(&fds, fds.len, cancel_check_ms);
        switch (posix.errno(ready)) {
            .SUCCESS => if (ready > 0) return socketError(fd),
            .INTR => traceConnect(fd, "intr", null),
            .AGAIN, .NOMEM => return error.SystemResources,
            else => |err| return unexpected(err),
        }
        try io.checkCancel();
    }
}

fn socketError(fd: posix.fd_t) net.IpAddress.ConnectError!void {
    var value: c_int = 0;
    var length: posix.socklen_t = @sizeOf(c_int);
    switch (posix.errno(posix.system.getsockopt(fd, posix.SOL.SOCKET, posix.SO.ERROR, @ptrCast(&value), &length))) {
        .SUCCESS => {},
        else => |err| return unexpected(err),
    }
    if (value == 0) return;
    return socketErrorFromCode(value);
}

fn socketErrorFromCode(code: c_int) net.IpAddress.ConnectError!void {
    const err = errnoFromCode(code) orelse return error.Unexpected;
    return connectError(err);
}

fn errnoFromCode(code: c_int) ?posix.E {
    const Backing = @typeInfo(posix.E).@"enum".tag_type;
    const backing = std.math.cast(Backing, code) orelse return null;
    return @fromBackingInt(backing);
}

fn connectError(err: posix.E) net.IpAddress.ConnectError {
    return switch (err) {
        .ADDRNOTAVAIL => error.AddressUnavailable,
        .AFNOSUPPORT => error.AddressFamilyUnsupported,
        .AGAIN => error.WouldBlock,
        .CONNREFUSED => error.ConnectionRefused,
        .CONNRESET => error.ConnectionResetByPeer,
        .HOSTUNREACH => error.HostUnreachable,
        .NETUNREACH => error.NetworkUnreachable,
        .TIMEDOUT => error.Timeout,
        .ACCES, .PERM => error.AccessDenied,
        .NETDOWN => error.NetworkDown,
        .NOBUFS, .NOMEM => error.SystemResources,
        else => unexpected(err),
    };
}

fn openSocket(family: posix.sa_family_t, options: net.IpAddress.ConnectOptions) net.IpAddress.ConnectError!posix.fd_t {
    const mode, const protocol = try Threaded.posixSocketModeProtocol(family, options.mode, options.protocol);
    const flags: u32 = mode | if (Threaded.socket_flags_unsupported) 0 else posix.SOCK.CLOEXEC;
    while (true) {
        const rc = posix.system.socket(family, flags, protocol);
        switch (posix.errno(rc)) {
            .SUCCESS => {
                const fd: posix.fd_t = @intCast(rc);
                errdefer Threaded.closeFd(fd);
                if (Threaded.socket_flags_unsupported) try setCloexec(fd);
                try setNonblocking(fd);
                return fd;
            },
            .INTR => continue,
            .AFNOSUPPORT => return error.AddressFamilyUnsupported,
            .INVAL => return error.ProtocolUnsupportedBySystem,
            .MFILE => return error.ProcessFdQuotaExceeded,
            .NFILE => return error.SystemFdQuotaExceeded,
            .NOBUFS, .NOMEM => return error.SystemResources,
            .PROTONOSUPPORT => return error.ProtocolUnsupportedByAddressFamily,
            .PROTOTYPE => return error.SocketModeUnsupported,
            else => |err| return unexpected(err),
        }
    }
}

const nonblock_flag: usize = @as(usize, 1) << @bitOffsetOf(posix.O, "NONBLOCK");

pub fn setCloexec(fd: posix.fd_t) error{Unexpected}!void {
    _ = try fcntl(fd, posix.F.SETFD, posix.FD_CLOEXEC);
}

pub fn setNonblocking(fd: posix.fd_t) error{Unexpected}!void {
    const flags = try fcntl(fd, posix.F.GETFL, 0);
    _ = try fcntl(fd, posix.F.SETFL, flags | nonblock_flag);
}

pub fn setBlocking(fd: posix.fd_t) error{Unexpected}!void {
    const flags = try fcntl(fd, posix.F.GETFL, 0);
    _ = try fcntl(fd, posix.F.SETFL, flags & ~nonblock_flag);
}

fn fcntl(fd: posix.fd_t, command: c_int, arg: usize) error{Unexpected}!usize {
    while (true) {
        const rc = posix.system.fcntl(fd, command, arg);
        switch (posix.errno(rc)) {
            .SUCCESS => return @intCast(rc),
            .INTR => continue,
            else => |err| return unexpected(err),
        }
    }
}

fn localAddress(fd: posix.fd_t) error{Unexpected}!net.IpAddress {
    var storage: Threaded.PosixAddress = undefined;
    var length: posix.socklen_t = @sizeOf(Threaded.PosixAddress);
    while (true) switch (posix.errno(posix.system.getsockname(fd, &storage.any, &length))) {
        .SUCCESS => return Threaded.addressFromPosix(&storage),
        .INTR => continue,
        else => |err| return unexpected(err),
    };
}

const testing = std.testing;
const io_mod = @import("io.zig");

fn loopback(port: u16) net.IpAddress {
    return .{ .ip4 = .loopback(port) };
}

fn isNonblocking(fd: posix.fd_t) !bool {
    return try fcntl(fd, posix.F.GETFL, 0) & nonblock_flag != 0;
}

fn closeWithReset(fd: posix.fd_t) void {
    const linger: std.c.linger = .{ .onoff = 1, .linger = 0 };
    _ = posix.system.setsockopt(fd, posix.SOL.SOCKET, posix.SO.LINGER, @ptrCast(&linger), @sizeOf(std.c.linger));
    Threaded.closeFd(fd);
}

fn waitForClose(fd: posix.fd_t) void {
    var byte: [1]u8 = undefined;
    while (true) {
        const rc = posix.system.read(fd, &byte, byte.len);
        switch (posix.errno(rc)) {
            .SUCCESS => if (rc == 0) return,
            .INTR => {},
            else => return,
        }
    }
}

var sigio_count: std.atomic.Value(u32) = .init(0);

fn countSignal(_: posix.SIG) callconv(.c) void {
    _ = sigio_count.fetchAdd(1, .monotonic);
}

const SigioHandler = struct {
    previous: posix.Sigaction,

    fn install() SigioHandler {
        sigio_count.store(0, .monotonic);
        const action: posix.Sigaction = .{
            .handler = .{ .handler = countSignal },
            .mask = posix.sigemptyset(),
            .flags = 0,
        };
        var previous: posix.Sigaction = undefined;
        posix.sigaction(.IO, &action, &previous);
        return .{ .previous = previous };
    }

    fn restore(h: SigioHandler) void {
        posix.sigaction(.IO, &h.previous, null);
    }
};

const StalledPair = struct {
    fds: [2]posix.fd_t,

    fn open() !StalledPair {
        var fds: [2]posix.fd_t = undefined;
        if (posix.errno(posix.system.socketpair(posix.AF.UNIX, posix.SOCK.STREAM, 0, &fds)) != .SUCCESS) return error.Unexpected;
        errdefer for (fds) |fd| Threaded.closeFd(fd);
        for (fds) |fd| try setNonblocking(fd);
        const chunk: [4096]u8 = @splat(0);
        for ([_]usize{ chunk.len, 1 }) |size| {
            while (posix.errno(posix.system.write(fds[0], &chunk, size)) == .SUCCESS) {}
        }
        return .{ .fds = fds };
    }

    fn drain(p: StalledPair) !void {
        var buffer: [4096]u8 = undefined;
        while (true) {
            const rc = posix.system.read(p.fds[1], &buffer, buffer.len);
            switch (posix.errno(rc)) {
                .SUCCESS => if (rc == 0) return error.Unexpected,
                .INTR => {},
                .AGAIN => return,
                else => return error.Unexpected,
            }
        }
    }

    fn close(p: StalledPair) void {
        for (p.fds) |fd| Threaded.closeFd(fd);
    }
};

const Acceptor = struct {
    server: *net.Server,
    done: std.atomic.Value(bool) = .init(false),
    thread: std.Thread = undefined,

    fn start(a: *Acceptor) !void {
        a.thread = try std.Thread.spawn(.{}, run, .{a});
    }

    fn run(a: *Acceptor) void {
        while (!a.done.load(.acquire)) {
            const stream = a.server.accept(testing.io) catch continue;
            stream.close(testing.io);
        }
    }

    fn stop(a: *Acceptor) void {
        a.done.store(true, .release);
        if (connect(testing.io, &a.server.socket.address, .{ .mode = .stream })) |socket| closeWithReset(socket.handle) else |_| {}
        a.thread.join();
    }
};

test "connect reaches a local listener and returns a blocking socket" {
    const io = testing.io;
    const address = loopback(0);
    var server = try address.listen(io, .{});
    defer server.deinit(io);

    const socket = try connect(io, &server.socket.address, .{ .mode = .stream });
    defer Threaded.closeFd(socket.handle);
    const accepted = try server.accept(io);
    defer accepted.close(io);

    try testing.expect(!try isNonblocking(socket.handle));
    try testing.expect(socket.address.getPort() != 0);
    try testing.expect(socket.address.getPort() != server.socket.address.getPort());
}

fn tunnelAddress(port: u16) !net.IpAddress {
    return net.IpAddress.parse(tunnel_host, port);
}

test "a connect to the tunnel host with no tunnel kept is refused and never connects" {
    if (comptime !supported) return error.SkipZigTest;
    const io = io_mod.getIo();
    const address = try tunnelAddress(9);
    try testing.expectError(error.ConnectionRefused, address.connect(io, .{ .mode = .stream }));
}

test "a kept tunnel socket goes to exactly one connect" {
    if (comptime !supported) return error.SkipZigTest;
    const io = io_mod.getIo();
    var server = try loopback(0).listen(io, .{});
    defer server.deinit(io);
    const client = try connect(io, &server.socket.address, .{ .mode = .stream });
    const accepted = try server.accept(io);
    defer accepted.close(io);

    const port = try putTunnel(io, client);
    const address = try tunnelAddress(port);
    const stream = try address.connect(io, .{ .mode = .stream });
    defer stream.close(io);
    try testing.expectEqual(client.handle, stream.socket.handle);
    try testing.expectError(error.ConnectionRefused, address.connect(io, .{ .mode = .stream }));
}

fn keepAndTakeTunnels(io: std.Io, handle: net.Socket.Handle, failures: *std.atomic.Value(u32)) void {
    for (0..200) |_| {
        const port = putTunnel(io, .{ .handle = handle, .address = loopback(0) }) catch {
            _ = failures.fetchAdd(1, .monotonic);
            continue;
        };
        const taken = takeTunnel(io, port) orelse {
            _ = failures.fetchAdd(1, .monotonic);
            continue;
        };
        if (taken.handle != handle) _ = failures.fetchAdd(1, .monotonic);
    }
}

test "tunnels kept and taken from several threads at once each reach their own taker" {
    if (comptime !supported) return error.SkipZigTest;
    const io = testing.io;
    var failures: std.atomic.Value(u32) = .init(0);
    var threads: [4]std.Thread = undefined;
    for (&threads, 0..) |*thread, i| {
        thread.* = try std.Thread.spawn(.{}, keepAndTakeTunnels, .{ io, @as(net.Socket.Handle, @intCast(10_000 + i)), &failures });
    }
    for (threads) |thread| thread.join();
    try testing.expectEqual(@as(u32, 0), failures.load(.monotonic));
    for (tunnel_slots) |slot| try testing.expect(slot == null);
}

test "a tunnel socket no connect took is closed by dropTunnel" {
    if (comptime !supported) return error.SkipZigTest;
    const io = io_mod.getIo();
    var server = try loopback(0).listen(io, .{});
    defer server.deinit(io);
    const client = try connect(io, &server.socket.address, .{ .mode = .stream });
    const accepted = try server.accept(io);
    defer accepted.close(io);

    const port = try putTunnel(io, client);
    dropTunnel(io, port);
    const address = try tunnelAddress(port);
    try testing.expectError(error.ConnectionRefused, address.connect(io, .{ .mode = .stream }));
    var buf: [1]u8 = undefined;
    var reader = accepted.reader(io, &buf);
    try testing.expectError(error.EndOfStream, reader.interface.takeByte());
}

test "connect reports a port nobody listens on as refused" {
    const io = testing.io;
    const address = loopback(0);
    var server = try address.listen(io, .{});
    const closed = server.socket.address;
    server.deinit(io);

    try testing.expectError(error.ConnectionRefused, connect(io, &closed, .{ .mode = .stream }));
}

test "a connect errno that std has no name for is kept for os_errors" {
    unexpected_errno = 0;
    try testing.expectEqual(error.Unexpected, connectError(.HOSTDOWN));
    try testing.expectEqual(@as(u16, @backingInt(posix.E.HOSTDOWN)), unexpected_errno);
}

test "a connect socket error outside the errno range is Unexpected" {
    try testing.expectError(error.Unexpected, socketErrorFromCode(70000));
    try testing.expectError(error.Unexpected, socketErrorFromCode(-1));
    try testing.expectError(error.ConnectionRefused, socketErrorFromCode(@as(c_int, @backingInt(posix.E.CONNREFUSED))));
}

test "a connect that SIGIO interrupts while it waits still connects" {
    const io = testing.io;
    const pair = try StalledPair.open();
    defer pair.close();
    const handler = SigioHandler.install();
    defer handler.restore();

    const Wait = struct {
        fd: posix.fd_t,
        result: net.IpAddress.ConnectError!void = error.Unexpected,
        finished: std.atomic.Value(bool) = .init(false),

        fn run(w: *@This()) void {
            w.result = awaitConnected(testing.io, w.fd);
            w.finished.store(true, .release);
        }
    };
    var wait: Wait = .{ .fd = pair.fds[0] };
    const thread = try std.Thread.spawn(.{}, Wait.run, .{&wait});
    for (1..6) |sent| {
        if (wait.finished.load(.acquire)) break;
        _ = std.c.pthread_kill(thread.getHandle(), .IO);
        for (0..1000) |_| {
            if (sigio_count.load(.monotonic) >= sent) break;
            try io.sleep(.fromMilliseconds(1), .awake);
        } else return error.SignalNotDelivered;
        try io.sleep(.fromMilliseconds(5), .awake);
    }
    const waited_through_signals = !wait.finished.load(.acquire);
    try pair.drain();
    thread.join();

    try testing.expect(waited_through_signals);
    try wait.result;
}

test "connects on worker threads all succeed while another thread sends SIGIO" {
    const io = testing.io;
    const address = loopback(0);
    var server = try address.listen(io, .{ .kernel_backlog = 128 });
    defer server.deinit(io);
    const handler = SigioHandler.install();
    defer handler.restore();

    const workers = 8;
    const connects_per_worker = 300;
    const Shared = struct {
        address: net.IpAddress,
        connected: std.atomic.Value(u32) = .init(0),
        failed: std.atomic.Value(u32) = .init(0),
        first_error: std.atomic.Value(u16) = .init(0),

        fn work(s: *@This()) void {
            for (0..connects_per_worker) |_| {
                const socket = connect(testing.io, &s.address, .{ .mode = .stream }) catch |err| {
                    _ = s.failed.fetchAdd(1, .monotonic);
                    _ = s.first_error.cmpxchgStrong(0, @intFromError(err), .monotonic, .monotonic);
                    continue;
                };
                _ = s.connected.fetchAdd(1, .monotonic);
                waitForClose(socket.handle);
                closeWithReset(socket.handle);
            }
        }
    };
    var shared: Shared = .{ .address = server.socket.address };
    var acceptor: Acceptor = .{ .server = &server };
    try acceptor.start();
    var threads: [workers]std.Thread = undefined;
    var signals: usize = 0;
    {
        defer acceptor.stop();
        var started: usize = 0;
        defer for (threads[0..started]) |t| t.join();
        for (&threads) |*t| {
            t.* = try std.Thread.spawn(.{}, Shared.work, .{&shared});
            started += 1;
        }
        while (shared.connected.load(.monotonic) + shared.failed.load(.monotonic) < workers * connects_per_worker) {
            for (threads) |t| _ = std.c.pthread_kill(t.getHandle(), .IO);
            signals += 1;
            try io.sleep(.fromMicroseconds(50), .awake);
        }
    }

    try testing.expect(signals > 0);
    const first_error = shared.first_error.load(.monotonic);
    if (first_error != 0) return @errorFromInt(first_error);
    try testing.expectEqual(@as(u32, 0), shared.failed.load(.monotonic));
    try testing.expectEqual(@as(u32, workers * connects_per_worker), shared.connected.load(.monotonic));
}

test "waiting for a connect ends promptly when its task is canceled" {
    const io = testing.io;
    const pair = try StalledPair.open();
    defer pair.close();

    var task = try io.concurrent(awaitConnected, .{ io, pair.fds[0] });
    errdefer _ = task.cancel(io) catch {};
    try io.sleep(.fromMilliseconds(100), .awake);
    const started = std.Io.Clock.Timestamp.now(io, .awake);
    const result = task.cancel(io);
    const waited = started.untilNow(io);

    try testing.expectError(error.Canceled, result);
    try testing.expect(waited.raw.toMilliseconds() < 1000);
}

var started_fd: std.atomic.Value(posix.fd_t) = .init(-1);

fn recordingStart(fd: posix.fd_t, address: *const posix.sockaddr, length: posix.socklen_t) posix.E {
    started_fd.store(fd, .release);
    return startConnect(fd, address, length);
}

fn failAtOnceStart(fd: posix.fd_t, _: *const posix.sockaddr, _: posix.socklen_t) posix.E {
    started_fd.store(fd, .release);
    return .NETUNREACH;
}

fn holdStart(fd: posix.fd_t, _: *const posix.sockaddr, _: posix.socklen_t) posix.E {
    started_fd.store(fd, .release);
    _ = posix.system.listen(fd, 1);
    return .INPROGRESS;
}

fn looksLeaked(fd: posix.fd_t) bool {
    if (posix.errno(posix.system.fcntl(fd, posix.F.GETFD, @as(usize, 0))) != .SUCCESS) return false;
    var kind: c_int = 0;
    var kind_length: posix.socklen_t = @sizeOf(c_int);
    if (posix.errno(posix.system.getsockopt(fd, posix.SOL.SOCKET, posix.SO.TYPE, @ptrCast(&kind), &kind_length)) != .SUCCESS) return false;
    if (kind != posix.SOCK.STREAM) return false;
    var storage: Threaded.PosixAddress = undefined;
    var length: posix.socklen_t = @sizeOf(Threaded.PosixAddress);
    return posix.errno(posix.system.getpeername(fd, &storage.any, &length)) != .SUCCESS;
}

fn expectFailureClosesSocket(comptime start: anytype, expected: anyerror, address: *const net.IpAddress) !void {
    for (0..20) |_| {
        started_fd.store(-1, .release);
        try testing.expectError(expected, connectWith(start, testing.io, address, .{ .mode = .stream }));
        const fd = started_fd.load(.acquire);
        try testing.expect(fd >= 0);
        try testing.expect(!looksLeaked(fd));
    }
}

test "a refused connect closes its socket" {
    const io = testing.io;
    var server = try loopback(0).listen(io, .{});
    const closed = server.socket.address;
    server.deinit(io);
    try expectFailureClosesSocket(recordingStart, error.ConnectionRefused, &closed);
}

test "a connect that fails at once closes its socket" {
    const address = loopback(9);
    try expectFailureClosesSocket(failAtOnceStart, error.NetworkUnreachable, &address);
}

fn holdConnect(io: std.Io, address: net.IpAddress) net.IpAddress.ConnectError!net.Socket {
    return connectWith(holdStart, io, &address, .{ .mode = .stream });
}

test "a cancel while a connect waits closes its socket and ends within 100 ms" {
    const io = testing.io;
    started_fd.store(-1, .release);
    var task = try io.concurrent(holdConnect, .{ io, loopback(9) });
    errdefer _ = task.cancel(io) catch {};
    var polls: u32 = 0;
    while (started_fd.load(.acquire) < 0 and polls < 5_000) : (polls += 1) try io.sleep(.fromMilliseconds(1), .awake);
    const started = std.Io.Clock.Timestamp.now(io, .awake);
    const result = task.cancel(io);
    const waited = started.untilNow(io);

    if (started_fd.load(.acquire) < 0) {
        std.debug.print("the connect did not start within {d} ms of the test asking for it\n", .{polls});
        return error.ConnectNeverStarted;
    }
    try testing.expectError(error.Canceled, result);
    try testing.expect(waited.raw.toMilliseconds() < 100);
    const fd = started_fd.load(.acquire);
    try testing.expect(fd >= 0);
    try testing.expect(!looksLeaked(fd));
}

fn traceWhileCancelRequested(io: std.Io) error{Canceled}!void {
    var never_set: std.Io.Event = .unset;
    never_set.wait(io) catch |err| switch (err) {
        error.Canceled => {
            io.recancel();
            traceConnect(3, "start", null);
            return io.checkCancel();
        },
    };
    unreachable;
}

test "a trace line does not swallow the cancel that a connect is waiting for" {
    const alloc = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const path = try std.Io.Dir.path.join(alloc, &.{ root, "net.log" });
    defer alloc.free(path);
    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, path, "net");

    var task = try io.concurrent(traceWhileCancelRequested, .{io});
    const result = task.cancel(io);
    try testing.expectError(error.Canceled, result);
}

test "a connect writes one start and one done line to the net trace, and no address" {
    const alloc = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const path = try std.Io.Dir.path.join(alloc, &.{ root, "net.log" });
    defer alloc.free(path);

    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, path, "net");

    var server = try loopback(0).listen(io, .{});
    const listening = server.socket.address;
    const socket = try connect(io, &listening, .{ .mode = .stream });
    Threaded.closeFd(socket.handle);
    const accepted = try server.accept(io);
    accepted.close(io);
    server.deinit(io);
    try testing.expectError(error.ConnectionRefused, connect(io, &listening, .{ .mode = .stream }));

    var file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), path, .{});
    defer file.close(io_mod.getIo());
    const text = try io_mod.readFileToEnd(alloc, &file, 8192);
    defer alloc.free(text);
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, text, "event=start"));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, text, "event=done result=ok"));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, text, "event=done result=refused"));
    try testing.expect(std.mem.find(u8, text, "127.0.0.1") == null);
}

var start_calls: std.atomic.Value(u32) = .init(0);

fn interruptedStart(fd: posix.fd_t, address: *const posix.sockaddr, length: posix.socklen_t) posix.E {
    _ = start_calls.fetchAdd(1, .monotonic);
    return switch (startConnect(fd, address, length)) {
        .SUCCESS, .INPROGRESS => .INTR,
        else => |err| err,
    };
}

fn inProgressStart(fd: posix.fd_t, address: *const posix.sockaddr, length: posix.socklen_t) posix.E {
    _ = start_calls.fetchAdd(1, .monotonic);
    return switch (startConnect(fd, address, length)) {
        .SUCCESS, .INPROGRESS => .INPROGRESS,
        else => |err| err,
    };
}

fn expectStartedOnce(comptime start: anytype) !void {
    const alloc = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const path = try std.Io.Dir.path.join(alloc, &.{ root, "net.log" });
    defer alloc.free(path);
    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, path, "net");

    var server = try loopback(0).listen(io, .{});
    defer server.deinit(io);
    start_calls.store(0, .release);
    const socket = try connectWith(start, io, &server.socket.address, .{ .mode = .stream });
    Threaded.closeFd(socket.handle);
    const accepted = try server.accept(io);
    accepted.close(io);

    try testing.expectEqual(@as(u32, 1), start_calls.load(.acquire));
    var file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), path, .{});
    defer file.close(io_mod.getIo());
    const text = try io_mod.readFileToEnd(alloc, &file, 8192);
    defer alloc.free(text);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, text, "event=start"));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, text, "event=done result=ok"));
}

test "an interrupted connect is not started again, and writes one start line" {
    try expectStartedOnce(interruptedStart);
}

test "a connect that is in progress is not started again, and writes one start line" {
    try expectStartedOnce(inProgressStart);
}

var wait_cpu_us: std.atomic.Value(i64) = .init(-1);

fn awaitMeasured(io: std.Io, fd: posix.fd_t) net.IpAddress.ConnectError!void {
    const before = std.Io.Clock.Timestamp.now(io, .cpu_thread);
    defer wait_cpu_us.store(@intCast(@divTrunc(before.untilNow(io).raw.toNanoseconds(), std.time.ns_per_us)), .release);
    try awaitConnected(io, fd);
}

test "waiting for a connect uses no CPU while it waits" {
    const io = testing.io;
    const pair = try StalledPair.open();
    defer pair.close();

    wait_cpu_us.store(-1, .release);
    var task = try io.concurrent(awaitMeasured, .{ io, pair.fds[0] });
    errdefer _ = task.cancel(io) catch {};
    try io.sleep(.fromMilliseconds(1500), .awake);
    try testing.expectError(error.Canceled, task.cancel(io));
    const cpu_us = wait_cpu_us.load(.acquire);
    try testing.expect(cpu_us >= 0);
    try testing.expect(cpu_us < 150 * std.time.us_per_ms);
}
