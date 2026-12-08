const std = @import("std");
const browser_callback = @import("../auth/browser_callback.zig");

const Allocator = std.mem.Allocator;

var never_canceled: std.atomic.Value(bool) = .init(false);

pub const Listener = struct {
    server: std.Io.net.Server,
    port: u16,
    localhost: bool = false,
    state: struct {
        mutex: std.Io.Mutex = .init,
        buf: [64]u8 = undefined,
        len: usize = 0,
    } = .{},

    pub fn open(io: std.Io, port: ?u16) !Listener {
        const address = try std.Io.net.IpAddress.parseIp4("127.0.0.1", port orelse 0);
        var server = try address.listen(io, .{ .reuse_address = port != null });
        return .{ .port = server.socket.address.getPort(), .server = server };
    }

    pub fn close(l: *Listener, io: std.Io) void {
        l.server.deinit(io);
    }

    pub fn redirectUri(l: *const Listener, buffer: *[64]u8) []const u8 {
        const origin = l.prefix();
        const path = "/callback";
        comptime std.debug.assert("http://127.0.0.1:".len + std.fmt.count("{d}", .{std.math.maxInt(@TypeOf(l.port))}) + path.len <= buffer.len);
        @memcpy(buffer[0..origin.len], origin);
        const port_end = origin.len + std.fmt.printInt(buffer[origin.len..], l.port, 10, .lower, .{});
        buffer[port_end..][0..path.len].* = path.*;
        return buffer[0 .. port_end + path.len];
    }

    fn prefix(l: *const Listener) []const u8 {
        return if (l.localhost) "http://localhost:" else "http://127.0.0.1:";
    }

    pub fn expect(l: *Listener, io: std.Io, authorize: []const u8) void {
        const query_at = std.mem.findScalar(u8, authorize, '?') orelse return;
        const state = param(authorize[query_at + 1 ..], "state") orelse return;
        if (state.len > l.state.buf.len) return;
        l.state.mutex.lockUncancelable(io);
        defer l.state.mutex.unlock(io);
        @memcpy(l.state.buf[0..state.len], state);
        l.state.len = state.len;
    }

    fn isOwn(l: *Listener, io: std.Io, fields: []const u8) bool {
        const state = param(fields, "state") orelse return false;
        l.state.mutex.lockUncancelable(io);
        defer l.state.mutex.unlock(io);
        return l.state.len != 0 and std.mem.eql(u8, state, l.state.buf[0..l.state.len]);
    }

    pub fn accept(l: *Listener, io: std.Io, alloc: Allocator) ![]u8 {
        var waiting: Waiting = .{ .listener = l, .io = io };
        while (true) {
            try io.checkCancel();
            const taken = try browser_callback.await(Return, takeReturn, alloc, &l.server, &waiting, &never_canceled, null);
            var got = taken orelse continue;
            defer got.deinit();
            got.respond(if (got.callback.refused) .failed else .ok) catch {};
            return got.callback.url;
        }
    }
};

const Waiting = struct { listener: *Listener, io: std.Io };

const Return = struct { url: []u8, refused: bool };

fn takeReturn(context: ?*anyopaque, alloc: Allocator, target: []const u8) browser_callback.ParseResult(Return) {
    const w: *Waiting = @ptrCast(@alignCast(context.?));
    const query_at = std.mem.findScalar(u8, target, '?') orelse return .unrelated;
    const query = target[query_at + 1 ..];
    if (!std.mem.eql(u8, target[0..query_at], "/callback") or !w.listener.isOwn(w.io, query)) return .unrelated;
    const url = alloc.print("{s}{d}{s}", .{ w.listener.prefix(), w.listener.port, target }) catch |err| return .{ .failed = err };
    return .{ .accepted = .{ .url = url, .refused = hasParam(query, "error") } };
}

fn param(query: []const u8, name: []const u8) ?[]const u8 {
    var params = std.mem.splitScalar(u8, query, '&');
    while (params.next()) |p| {
        const eq = std.mem.findScalar(u8, p, '=') orelse p.len;
        if (std.mem.eql(u8, p[0..eq], name)) return if (eq < p.len) p[eq + 1 ..] else "";
    }
    return null;
}

fn hasParam(query: []const u8, name: []const u8) bool {
    return param(query, name) != null;
}

const testing = std.testing;

fn connect(port: u16) !std.Io.net.Stream {
    const address = try std.Io.net.IpAddress.parseIp4("127.0.0.1", port);
    return address.connect(testing.io, .{ .mode = .stream });
}
