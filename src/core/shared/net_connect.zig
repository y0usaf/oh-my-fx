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

fn loopback(port: u16) net.IpAddress {
    return .{ .ip4 = .loopback(port) };
}

fn closeWithReset(fd: posix.fd_t) void {
    const linger: std.c.linger = .{ .onoff = 1, .linger = 0 };
    _ = posix.system.setsockopt(fd, posix.SOL.SOCKET, posix.SO.LINGER, @ptrCast(&linger), @sizeOf(std.c.linger));
    Threaded.closeFd(fd);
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
