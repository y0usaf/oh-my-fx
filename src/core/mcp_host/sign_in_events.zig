const std = @import("std");
const mcp = @import("../../mcp/mcp.zig");
const io_mod = @import("../shared/io.zig");
const text_utils = @import("../shared/text_utils.zig");
const login_words = @import("login_words.zig");

const Allocator = std.mem.Allocator;

pub const capacity = 32;
const max_server_bytes = 64;

pub const Kind = enum {
    signed_in,
    signed_in_unchecked,
    sign_in_failed,
    needs_login,
    not_saved,
};

pub const HostReason = enum {
    browser_timeout,
    signed_out,
    config_changed,
    store_unreadable,
    store_write_failed,
};

pub const Reason = union(enum) {
    none,
    login: login_words.Reason.Kind,
    failure: mcp.auth.client.Failure,
    host: HostReason,

    pub fn name(reason: Reason) []const u8 {
        return switch (reason) {
            .none => "none",
            .login => |kind| if (kind == .none) "no_login" else @tagName(kind),
            .failure => |failure| @tagName(failure),
            .host => |host| @tagName(host),
        };
    }
};

pub const Event = struct {
    sequence: u64 = 0,
    at_ms: i64 = 0,
    kind: Kind = .signed_in,
    reason: Reason = .none,
    server_len: u8 = 0,
    server_buf: [max_server_bytes]u8 = @splat(0),

    pub fn server(event: *const Event) []const u8 {
        return event.server_buf[0..event.server_len];
    }
};

pub const Log = struct {
    events: [capacity]Event = undefined,
    head: usize = 0,
    stored: usize = 0,
    total: u64 = 0,

    pub fn push(log: *Log, server: []const u8, kind: Kind, reason: Reason, at_ms: i64) void {
        var event: Event = .{ .at_ms = at_ms, .kind = kind, .reason = reason };
        const kept = text_utils.utf8PrefixByBytes(server, max_server_bytes);
        @memcpy(event.server_buf[0..kept.len], kept);
        event.server_len = @intCast(kept.len);
        log.total +|= 1;
        event.sequence = log.total;
        log.events[log.head] = event;
        log.head = (log.head + 1) % capacity;
        log.stored = @min(log.stored + 1, capacity);
    }

    pub fn dropped(log: *const Log) u64 {
        return log.total - log.stored;
    }

    pub fn snapshot(log: *const Log, out: []Event) usize {
        const count = @min(log.stored, out.len);
        for (out[0..count], 0..) |*event, index| {
            event.* = log.events[(log.head + capacity - count + index) % capacity];
        }
        return count;
    }

    pub fn clear(log: *Log) void {
        log.head = 0;
        log.stored = 0;
        log.total = 0;
    }
};

pub const Snapshot = struct {
    events: []const Event,
    dropped: u64,
    capacity: usize = capacity,

    pub fn latestWhy(snap: Snapshot, server: []const u8) ?Event {
        var index = snap.events.len;
        while (index > 0) {
            index -= 1;
            const event = snap.events[index];
            if (event.kind != .needs_login and event.kind != .sign_in_failed) continue;
            if (std.mem.eql(u8, event.server(), server)) return event;
        }
        return null;
    }
};

var mutex: std.Io.Mutex = .init;
var process_log: Log = .{};

pub fn record(server: []const u8, kind: Kind, reason: Reason) void {
    const at_ms = io_mod.milliTimestamp();
    const io = io_mod.getIo();
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    process_log.push(server, kind, reason, at_ms);
}

pub fn snapshot(alloc: Allocator) Allocator.Error!Snapshot {
    const events = try alloc.alloc(Event, capacity);
    const io = io_mod.getIo();
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    const count = process_log.snapshot(events);
    return .{ .events = events[0..count], .dropped = process_log.dropped() };
}

pub fn reset() void {
    const io = io_mod.getIo();
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    process_log.clear();
}

const testing = std.testing;
