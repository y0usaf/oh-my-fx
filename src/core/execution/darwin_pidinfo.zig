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
