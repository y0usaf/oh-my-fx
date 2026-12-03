const std = @import("std");

pub const bsd_info_flavor: c_int = 3;

pub const BsdInfo = extern struct {
    pbi_flags: u32,
    pbi_status: u32,
    pbi_xstatus: u32,
    pbi_pid: u32,
    pbi_ppid: u32,
    pbi_uid: u32,
    pbi_gid: u32,
    pbi_ruid: u32,
    pbi_rgid: u32,
    pbi_svuid: u32,
    pbi_svgid: u32,
    rfu_1: u32,
    pbi_comm: [16]u8,
    pbi_name: [32]u8,
    pbi_nfiles: u32,
    pbi_pgid: u32,
    pbi_pjobc: u32,
    e_tdev: u32,
    e_tpgid: u32,
    pbi_nice: i32,
    pbi_start_tvsec: u64,
    pbi_start_tvusec: u64,
};

pub const Read = struct {
    len: c_int,
    errno: std.c.E,
};

pub const Libc = struct {
    pub extern "c" fn proc_pidinfo(
        pid: c_int,
        flavor: c_int,
        arg: u64,
        buffer: *anyopaque,
        buffersize: c_int,
    ) c_int;

    extern "c" fn proc_pidfdinfo(
        pid: c_int,
        fd: c_int,
        flavor: c_int,
        buffer: *anyopaque,
        buffersize: c_int,
    ) c_int;

    fn call(pid: std.posix.pid_t, flavor: c_int, arg: u64, buffer: []u8) c_int {
        return proc_pidinfo(pid, flavor, arg, buffer.ptr, @intCast(buffer.len));
    }

    fn fdCall(pid: std.posix.pid_t, fd: std.posix.fd_t, flavor: c_int, buffer: []u8) c_int {
        return proc_pidfdinfo(pid, fd, flavor, buffer.ptr, @intCast(buffer.len));
    }

    fn clearErrno() void {
        std.c._errno().* = 0;
    }

    fn readErrno() c_int {
        return std.c._errno().*;
    }
};

pub fn read(
    comptime Raw: type,
    pid: std.posix.pid_t,
    flavor: c_int,
    arg: u64,
    buffer: []u8,
) Read {
    Raw.clearErrno();
    const len = Raw.call(pid, flavor, arg, buffer);
    return finish(Raw, len);
}

pub fn readFd(
    comptime Raw: type,
    pid: std.posix.pid_t,
    fd: std.posix.fd_t,
    flavor: c_int,
    buffer: []u8,
) Read {
    Raw.clearErrno();
    const len = Raw.fdCall(pid, fd, flavor, buffer);
    return finish(Raw, len);
}

fn finish(comptime Raw: type, len: c_int) Read {
    const errno: std.c.E = if (len <= 0) errnoFromCode(Raw.readErrno()) else .SUCCESS;
    return .{ .len = len, .errno = errno };
}

fn errnoFromCode(code: c_int) std.c.E {
    const Backing = @typeInfo(std.c.E).@"enum".tag_type;
    const backing = std.math.cast(Backing, code) orelse return .SUCCESS;
    return @fromBackingInt(backing);
}

const FakeRaw = struct {
    var next_len: c_int = 0;
    var errno_value: c_int = 0;
    var set_on_call: ?c_int = null;

    fn call(_: std.posix.pid_t, _: c_int, _: u64, buffer: []u8) c_int {
        @memset(buffer, 0);
        if (set_on_call) |code| errno_value = code;
        return next_len;
    }

    fn fdCall(_: std.posix.pid_t, _: std.posix.fd_t, _: c_int, buffer: []u8) c_int {
        @memset(buffer, 0);
        if (set_on_call) |code| errno_value = code;
        return next_len;
    }

    fn clearErrno() void {
        errno_value = 0;
    }

    fn readErrno() c_int {
        return errno_value;
    }
};

test "FXC-2261: read clears stale errno before proc_pidinfo and handles out-of-range errno" {
    var info: BsdInfo = undefined;
    const bytes = std.mem.asBytes(&info);

    FakeRaw.next_len = 0;
    FakeRaw.errno_value = @backingInt(std.c.E.SRCH);
    FakeRaw.set_on_call = null;
    const cleared = read(FakeRaw, 7, bsd_info_flavor, 0, bytes);
    try std.testing.expectEqual(@as(c_int, 0), cleared.len);
    try std.testing.expectEqual(std.c.E.SUCCESS, cleared.errno);

    FakeRaw.next_len = 0;
    FakeRaw.set_on_call = -1;
    try std.testing.expectEqual(std.c.E.SUCCESS, read(FakeRaw, 7, bsd_info_flavor, 0, bytes).errno);

    FakeRaw.next_len = -1;
    FakeRaw.set_on_call = std.math.maxInt(c_int);
    try std.testing.expectEqual(std.c.E.SUCCESS, read(FakeRaw, 7, bsd_info_flavor, 0, bytes).errno);

    FakeRaw.next_len = 0;
    FakeRaw.set_on_call = std.math.minInt(c_int);
    try std.testing.expectEqual(std.c.E.SUCCESS, read(FakeRaw, 7, bsd_info_flavor, 0, bytes).errno);

    FakeRaw.set_on_call = std.math.maxInt(u16) + 1;
    try std.testing.expectEqual(std.c.E.SUCCESS, read(FakeRaw, 7, bsd_info_flavor, 0, bytes).errno);

    FakeRaw.next_len = 0;
    FakeRaw.set_on_call = @backingInt(std.c.E.SRCH);
    try std.testing.expectEqual(std.c.E.SRCH, read(FakeRaw, 7, bsd_info_flavor, 0, bytes).errno);

    FakeRaw.next_len = @sizeOf(BsdInfo);
    FakeRaw.set_on_call = @backingInt(std.c.E.PERM);
    try std.testing.expectEqual(std.c.E.SUCCESS, read(FakeRaw, 7, bsd_info_flavor, 0, bytes).errno);
}

test "FXC-2261: readFd clears stale errno before proc_pidfdinfo and handles out-of-range errno" {
    var info: BsdInfo = undefined;
    const bytes = std.mem.asBytes(&info);

    FakeRaw.next_len = 0;
    FakeRaw.errno_value = @backingInt(std.c.E.SRCH);
    FakeRaw.set_on_call = null;
    const cleared = readFd(FakeRaw, 7, 3, 6, bytes);
    try std.testing.expectEqual(@as(c_int, 0), cleared.len);
    try std.testing.expectEqual(std.c.E.SUCCESS, cleared.errno);

    FakeRaw.next_len = 0;
    FakeRaw.set_on_call = -1;
    try std.testing.expectEqual(std.c.E.SUCCESS, readFd(FakeRaw, 7, 3, 6, bytes).errno);

    FakeRaw.next_len = -1;
    FakeRaw.set_on_call = std.math.maxInt(c_int);
    try std.testing.expectEqual(std.c.E.SUCCESS, readFd(FakeRaw, 7, 3, 6, bytes).errno);

    FakeRaw.next_len = 0;
    FakeRaw.set_on_call = std.math.minInt(c_int);
    try std.testing.expectEqual(std.c.E.SUCCESS, readFd(FakeRaw, 7, 3, 6, bytes).errno);

    FakeRaw.set_on_call = std.math.maxInt(u16) + 1;
    try std.testing.expectEqual(std.c.E.SUCCESS, readFd(FakeRaw, 7, 3, 6, bytes).errno);

    FakeRaw.next_len = 0;
    FakeRaw.set_on_call = @backingInt(std.c.E.SRCH);
    try std.testing.expectEqual(std.c.E.SRCH, readFd(FakeRaw, 7, 3, 6, bytes).errno);

    FakeRaw.next_len = @sizeOf(BsdInfo);
    FakeRaw.set_on_call = @backingInt(std.c.E.PERM);
    try std.testing.expectEqual(std.c.E.SUCCESS, readFd(FakeRaw, 7, 3, 6, bytes).errno);
}
