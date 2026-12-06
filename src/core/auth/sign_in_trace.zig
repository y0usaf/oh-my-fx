const std = @import("std");
const io_mod = @import("../shared/io.zig");
const text_utils = @import("../shared/text_utils.zig");

pub const ring_capacity = 32;
pub const failure_ring_capacity = 32;
const max_detail_bytes = 256;

pub const Kind = enum {
    lock_wait,
    refresh,
    issuer,
    prompt,
    team_list,
    team_check,
    team_sso,
};

pub const Event = struct {
    sequence: u64 = 0,
    timestamp_ms: i64 = 0,
    failed: bool = false,
    kind: Kind = .refresh,
    detail_len: u16 = 0,
    truncated: bool = false,
    detail_buf: [max_detail_bytes + 1]u8 = @splat(0),

    pub fn name(self: *const Event) []const u8 {
        return @tagName(self.kind);
    }

    pub fn detail(self: *const Event) []const u8 {
        return self.detail_buf[0..self.detail_len];
    }
};

fn Ring(comptime capacity: usize) type {
    return struct {
        const Self = @This();

        events: [capacity]Event = std.mem.zeroes([capacity]Event),
        head: usize = 0,
        stored: usize = 0,
        total: u64 = 0,

        fn append(self: *Self, event: Event) void {
            self.keep(event);
            self.events[(self.head + capacity - 1) % capacity].sequence = self.total;
        }

        fn keep(self: *Self, event: Event) void {
            self.total +|= 1;
            self.events[self.head] = event;
            self.head = (self.head + 1) % capacity;
            self.stored = @min(self.stored + 1, capacity);
        }

        fn newest(self: *const Self) ?*const Event {
            if (self.stored == 0) return null;
            return &self.events[(self.head + capacity - 1) % capacity];
        }

        fn snapshot(self: *const Self, out: []Event) usize {
            const count = @min(self.stored, out.len);
            for (out[0..count], 0..) |*event, index| {
                event.* = self.events[(self.head + capacity - count + index) % capacity];
            }
            return count;
        }

        fn clear(self: *Self) void {
            self.head = 0;
            self.stored = 0;
            self.total = 0;
        }
    };
}

pub fn screenName(agent: anytype) []const u8 {
    const Agent = @TypeOf(agent.*);
    if (comptime !@hasField(Agent, "role")) return "main";
    return if (agent.role == .subagent) "subagent" else "main";
}

pub fn recordPromptWaitsForSignIn(agent: anytype, turn_id: u64) void {
    record(.prompt, true, "outcome=waits_for_sign_in screen={s} turn_id={d}", .{ screenName(agent), turn_id });
}

var mutex: std.Io.Mutex = .init;
var ring: Ring(ring_capacity) = std.mem.zeroes(Ring(ring_capacity));
var failures: Ring(failure_ring_capacity) = std.mem.zeroes(Ring(failure_ring_capacity));

pub fn record(kind: Kind, failed: bool, comptime fmt: []const u8, args: anytype) void {
    var event: Event = .{
        .timestamp_ms = io_mod.milliTimestamp(),
        .failed = failed,
        .kind = kind,
    };
    var writer: std.Io.Writer = .fixed(&event.detail_buf);
    writer.print(fmt, args) catch {
        event.truncated = true;
    };
    keepDetail(&event, writer.buffered().len);
    const io = io_mod.getIo();
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    ring.append(event);
    if (event.failed) failures.keep(ring.newest().?.*);
}

fn keepDetail(event: *Event, written: usize) void {
    const kept = text_utils.utf8PrefixByBytes(event.detail_buf[0..written], max_detail_bytes);
    if (kept.len < written) event.truncated = true;
    event.detail_len = @intCast(kept.len);
}

pub fn snapshot(out: []Event) usize {
    const io = io_mod.getIo();
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    return ring.snapshot(out);
}

pub fn snapshotFailures(out: []Event) usize {
    const io = io_mod.getIo();
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    return failures.snapshot(out);
}

pub fn total() u64 {
    const io = io_mod.getIo();
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    return ring.total;
}

pub fn failureCount() u64 {
    const io = io_mod.getIo();
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    return failures.total;
}

pub fn reset() void {
    const io = io_mod.getIo();
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    ring.clear();
    failures.clear();
}

test "sign-in events keep the newest window and every recent failure" {
    reset();
    defer reset();
    record(.refresh, true, "outcome=failed err={s}", .{"Timeout"});
    for (0..ring_capacity) |index| record(.lock_wait, false, "outcome=taken waited_ms={d}", .{index});

    var events: [ring_capacity]Event = undefined;
    try std.testing.expectEqual(@as(usize, ring_capacity), snapshot(&events));
    try std.testing.expectEqualStrings("lock_wait", events[0].name());
    try std.testing.expectEqualStrings("outcome=taken waited_ms=0", events[0].detail());
    try std.testing.expectEqual(@as(u64, 2), events[0].sequence);
    try std.testing.expectEqual(@as(u64, ring_capacity + 1), total());

    var kept: [failure_ring_capacity]Event = undefined;
    try std.testing.expectEqual(@as(usize, 1), snapshotFailures(&kept));
    try std.testing.expectEqualStrings("refresh", kept[0].name());
    try std.testing.expectEqualStrings("outcome=failed err=Timeout", kept[0].detail());
    try std.testing.expectEqual(@as(u64, 1), kept[0].sequence);
    try std.testing.expectEqual(@as(u64, 1), failureCount());
}

test "sign-in failures past the kept ring replace the oldest, and all are counted" {
    reset();
    defer reset();
    for (0..failure_ring_capacity + 2) |index| record(.issuer, true, "outcome=failed n={d}", .{index});

    var kept: [failure_ring_capacity]Event = undefined;
    try std.testing.expectEqual(@as(usize, failure_ring_capacity), snapshotFailures(&kept));
    try std.testing.expectEqualStrings("outcome=failed n=2", kept[0].detail());
    try std.testing.expectEqual(@as(u64, 3), kept[0].sequence);
    try std.testing.expectEqual(@as(u64, failure_ring_capacity + 2), failureCount());
}

test "a screen name says which view the prompt is on" {
    const Role = enum { instance, subagent };
    const WithRole = struct { role: Role };
    const WithoutRole = struct {};
    try std.testing.expectEqualStrings("main", screenName(&WithRole{ .role = .instance }));
    try std.testing.expectEqualStrings("subagent", screenName(&WithRole{ .role = .subagent }));
    try std.testing.expectEqualStrings("main", screenName(&WithoutRole{}));
}

test "sign-in events from several threads at once are all counted, in order" {
    reset();
    defer reset();
    const writers = 4;
    const per_writer = 250;
    const Worker = struct {
        fn write(index: usize) void {
            for (0..per_writer) |n| record(.lock_wait, n % 4 == 0, "writer={d} n={d}", .{ index, n });
        }
        fn read(done: *std.atomic.Value(bool), ordered: *std.atomic.Value(bool)) void {
            var events: [ring_capacity]Event = undefined;
            while (!done.load(.acquire)) {
                const count = snapshot(&events);
                if (count < 2) continue;
                for (1..count) |i| {
                    if (events[i].sequence <= events[i - 1].sequence) ordered.store(false, .release);
                }
            }
        }
    };
    var done: std.atomic.Value(bool) = .init(false);
    var ordered: std.atomic.Value(bool) = .init(true);
    {
        const reader = try std.Thread.spawn(.{}, Worker.read, .{ &done, &ordered });
        defer reader.join();
        defer done.store(true, .release);
        var threads: [writers]std.Thread = undefined;
        var spawned: usize = 0;
        defer for (threads[0..spawned]) |thread| thread.join();
        while (spawned < writers) : (spawned += 1) {
            threads[spawned] = try std.Thread.spawn(.{}, Worker.write, .{spawned});
        }
    }

    try std.testing.expect(ordered.load(.acquire));
    try std.testing.expect(total() >= writers * per_writer);
    try std.testing.expect(failureCount() >= writers * per_writer / 4);
    var events: [ring_capacity]Event = undefined;
    try std.testing.expectEqual(@as(usize, ring_capacity), snapshot(&events));
    try std.testing.expect(events[ring_capacity - 1].sequence >= writers * per_writer);
}

test "sign-in events cut a long detail on a character boundary" {
    reset();
    defer reset();
    const long: [max_detail_bytes + 10]u8 = @splat('x');
    record(.issuer, true, "{s}", .{long});
    var events: [1]Event = undefined;
    try std.testing.expectEqual(@as(usize, 1), snapshot(&events));
    try std.testing.expect(events[0].truncated);
    try std.testing.expectEqual(@as(u16, max_detail_bytes), events[0].detail_len);

    reset();
    try std.testing.expectEqual(@as(usize, 0), snapshot(&events));
    try std.testing.expectEqual(@as(u64, 0), failureCount());
}
