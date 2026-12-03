const std = @import("std");
const builtin = @import("builtin");

pub const supported = builtin.link_libc and switch (builtin.target.os.tag) {
    .macos, .linux => true,
    else => false,
};

pub const capacity = 16;

pub const Call = enum {
    lookup,
    connect,
    read,
    write,
    receive,
    send,
};

pub const Note = struct {
    at_ms: i64 = 0,
    call: Call = .read,
    errno: u16 = 0,

    pub fn errnoName(self: Note) ?[]const u8 {
        if (comptime !supported) return null;
        if (self.errno == 0) return null;
        const err = std.enums.fromInt(std.posix.E, self.errno) orelse return null;
        return std.enums.tagName(std.posix.E, err);
    }
};

var mutex: std.Io.Mutex = .init;
var notes: [capacity]Note = @splat(.{});
var head: usize = 0;
var stored: usize = 0;
var total: u64 = 0;

pub fn note(io: std.Io, call: Call, errno: u16) void {
    if (comptime !supported) return;
    const now = std.Io.Timestamp.now(io, .real);
    const entry: Note = .{
        .at_ms = @intCast(@divFloor(now.nanoseconds, std.time.ns_per_ms)),
        .call = call,
        .errno = errno,
    };
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    notes[head] = entry;
    head = (head + 1) % capacity;
    if (stored < capacity) stored += 1;
    total +|= 1;
}

pub fn snapshot(io: std.Io, out: []Note) usize {
    if (comptime !supported) return 0;
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    const n = @min(stored, out.len);
    for (out[0..n], 0..) |*slot, i| slot.* = notes[(head + capacity - n + i) % capacity];
    return n;
}

pub fn count(io: std.Io) u64 {
    if (comptime !supported) return 0;
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    return total;
}

pub fn reset(io: std.Io) void {
    if (comptime !supported) return;
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    head = 0;
    stored = 0;
    total = 0;
}

pub fn errnoAfterUnexpected() u16 {
    if (comptime !supported or std.options.unexpected_error_tracing) return 0;
    return std.math.cast(u16, std.c._errno().*) orelse 0;
}

var wrapped_vtable: std.Io.VTable = undefined;
var wrapped_inner: ?*const std.Io.VTable = null;

pub fn wrap(inner: std.Io) std.Io {
    if (comptime !supported) return inner;
    if (wrapped_inner) |vtable| {
        std.debug.assert(vtable == inner.vtable);
    } else {
        wrapped_vtable = inner.vtable.*;
        wrapped_vtable.operate = operate;
        wrapped_vtable.netLookup = netLookup;
        wrapped_inner = inner.vtable;
    }
    return .{ .userdata = inner.userdata, .vtable = &wrapped_vtable };
}

fn operate(userdata: ?*anyopaque, operation: std.Io.Operation) std.Io.Cancelable!std.Io.Operation.Result {
    const inner = wrapped_inner.?;
    const result = try inner.operate(userdata, operation);
    if (unexpectedCall(result)) |call| note(.{ .userdata = userdata, .vtable = inner }, call, errnoAfterUnexpected());
    return result;
}

fn netLookup(
    userdata: ?*anyopaque,
    host_name: std.Io.net.HostName,
    resolved: *std.Io.Queue(std.Io.net.HostName.LookupResult),
    options: std.Io.net.HostName.LookupOptions,
) std.Io.net.HostName.LookupError!void {
    const inner = wrapped_inner.?;
    return inner.netLookup(userdata, host_name, resolved, options) catch |err| {
        if (err == error.Unexpected) note(.{ .userdata = userdata, .vtable = inner }, .lookup, 0);
        return err;
    };
}

fn unexpectedCall(result: std.Io.Operation.Result) ?Call {
    return switch (result) {
        .net_read => |r| if (r) |_| null else |err| if (err == error.Unexpected) .read else null,
        .net_write => |r| if (r) |_| null else |err| if (err == error.Unexpected) .write else null,
        .net_receive => |r| if (r[0]) |err| if (err == error.Unexpected) .receive else null else null,
        .net_send => |r| if (r[0]) |err| if (err == error.Unexpected) .send else null else null,
        else => null,
    };
}

test "notes keep the call and errno and drop the oldest past capacity" {
    if (comptime !supported) return error.SkipZigTest;
    const io = std.testing.io;
    reset(io);
    defer reset(io);
    note(io, .connect, @backingInt(std.posix.E.HOSTDOWN));
    for (0..capacity) |_| note(io, .read, @backingInt(std.posix.E.INVAL));

    var out: [capacity]Note = undefined;
    try std.testing.expectEqual(@as(usize, capacity), snapshot(io, &out));
    try std.testing.expectEqual(@as(u64, capacity + 1), count(io));
    for (out) |kept| {
        try std.testing.expectEqual(Call.read, kept.call);
        try std.testing.expectEqualStrings("INVAL", kept.errnoName().?);
        try std.testing.expect(kept.at_ms > 0);
    }
}

test "an errno without a name has no name" {
    try std.testing.expectEqual(@as(?[]const u8, null), (Note{ .errno = 0 }).errnoName());
    try std.testing.expectEqual(@as(?[]const u8, null), (Note{ .errno = std.math.maxInt(u16) }).errnoName());
}

test "only network results that are error.Unexpected are noted" {
    try std.testing.expectEqual(@as(?Call, .read), unexpectedCall(.{ .net_read = error.Unexpected }));
    try std.testing.expectEqual(@as(?Call, null), unexpectedCall(.{ .net_read = error.ConnectionResetByPeer }));
    try std.testing.expectEqual(@as(?Call, null), unexpectedCall(.{ .net_read = .{ .data_len = 1 } }));
    try std.testing.expectEqual(@as(?Call, .write), unexpectedCall(.{ .net_write = error.Unexpected }));
    try std.testing.expectEqual(@as(?Call, null), unexpectedCall(.{ .net_write = 3 }));
    try std.testing.expectEqual(@as(?Call, .receive), unexpectedCall(.{ .net_receive = .{ error.Unexpected, 0 } }));
    try std.testing.expectEqual(@as(?Call, null), unexpectedCall(.{ .net_receive = .{ null, 1 } }));
    try std.testing.expectEqual(@as(?Call, .send), unexpectedCall(.{ .net_send = .{ error.Unexpected, 0 } }));
    try std.testing.expectEqual(@as(?Call, null), unexpectedCall(.{ .file_read_streaming = error.Unexpected }));
}
