const std = @import("std");
const builtin = @import("builtin");

pub const supported = switch (builtin.target.os.tag) {
    .macos, .linux => true,
    else => false,
};

pub const Address = if (supported) struct {
    storage: std.posix.sockaddr.storage,
    len: std.posix.socklen_t,
} else void;

pub var test_missing: bool = false;

pub fn of(handle: anytype) ?Address {
    if (comptime !supported) return null;
    var address: Address = .{ .storage = undefined, .len = @sizeOf(std.posix.sockaddr.storage) };
    if (std.posix.errno(std.posix.system.getsockname(handle, @ptrCast(&address.storage), &address.len)) != .SUCCESS) return null;
    if (address.storage.family != std.posix.AF.INET and address.storage.family != std.posix.AF.INET6) return null;
    return address;
}

pub fn missing(address: Address) bool {
    if (comptime !supported) return false;
    if (builtin.is_test and test_missing) return true;
    var storage = address.storage;
    if (storage.family == std.posix.AF.INET) {
        @as(*std.posix.sockaddr.in, @ptrCast(&storage)).port = 0;
    } else if (storage.family == std.posix.AF.INET6) {
        @as(*std.posix.sockaddr.in6, @ptrCast(&storage)).port = 0;
    } else return false;
    const flags = std.posix.SOCK.DGRAM | if (builtin.target.os.tag == .linux) std.posix.SOCK.CLOEXEC else 0;
    const rc = std.posix.system.socket(storage.family, flags, 0);
    if (std.posix.errno(rc) != .SUCCESS) return false;
    const fd: std.posix.fd_t = @intCast(rc);
    defer _ = std.posix.system.close(fd);
    if (builtin.target.os.tag != .linux) _ = std.posix.system.fcntl(fd, std.posix.F.SETFD, @as(c_int, std.posix.FD_CLOEXEC));
    while (true) switch (std.posix.errno(std.posix.system.bind(fd, @ptrCast(&storage), address.len))) {
        .INTR => continue,
        .ADDRNOTAVAIL => return true,
        else => return false,
    };
}
