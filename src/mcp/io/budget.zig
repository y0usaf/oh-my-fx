const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const spare_min = 64 * 1024;

pub const Read = struct {
    held: usize = 0,
    counted: usize = 0,
    large: bool = false,
    node: std.DoublyLinkedList.Node = .{},
};

pub const Budget = struct {
    mutex: Io.Mutex = .init,
    room: Io.Condition = .init,
    line: std.DoublyLinkedList = .{},
    used: usize = 0,
    max: usize,
    allowance: usize = 64 * 1024,
    large: ?*Read = null,
    spare: ?[]u8 = null,

    pub fn deinit(b: *Budget, gpa: Allocator) void {
        if (b.spare) |s| gpa.free(s);
        b.spare = null;
    }

    pub fn take(b: *Budget, io: Io, n: usize) Io.Cancelable!void {
        try b.mutex.lock(io);
        defer b.mutex.unlock(io);
        var me: std.DoublyLinkedList.Node = .{};
        b.line.append(&me);
        defer {
            b.line.remove(&me);
            b.room.broadcast(io);
        }
        while (b.line.first != &me or (b.used != 0 and b.used + n > b.max)) try b.room.wait(io, &b.mutex);
        b.used += n;
    }

    pub fn copy(b: *Budget, io: Io, gpa: Allocator, bytes: []const u8) Io.Cancelable!?[]u8 {
        try b.take(io, bytes.len);
        if (bytes.len >= spare_min) if (b.swap(io, null)) |s| {
            if (gpa.resize(s, bytes.len)) {
                const out = s.ptr[0..bytes.len];
                @memcpy(out, bytes);
                return out;
            }
            gpa.free(s);
        };
        return gpa.dupe(u8, bytes) catch {
            b.give(io, bytes.len);
            return null;
        };
    }

    pub fn recycle(b: *Budget, io: Io, gpa: Allocator, bytes: []u8) void {
        if (bytes.len < spare_min) return gpa.free(bytes);
        b.mutex.lockUncancelable(io);
        const keep = if (b.spare) |s| bytes.len >= s.len else true;
        const out = if (keep) b.spare else bytes;
        if (keep) b.spare = bytes;
        b.mutex.unlock(io);
        if (out) |o| gpa.free(o);
    }

    fn swap(b: *Budget, io: Io, next: ?[]u8) ?[]u8 {
        b.mutex.lockUncancelable(io);
        defer b.mutex.unlock(io);
        const old = b.spare;
        b.spare = next;
        return old;
    }

    pub fn give(b: *Budget, io: Io, n: usize) void {
        if (n == 0) return;
        b.mutex.lockUncancelable(io);
        defer b.mutex.unlock(io);
        b.used -= n;
        b.room.broadcast(io);
    }

    pub fn grow(b: *Budget, io: Io, r: *Read, held: usize) Io.Cancelable!void {
        if (held <= r.held) return;
        if (held <= b.allowance) {
            r.held = held;
            return;
        }
        try b.mutex.lock(io);
        defer b.mutex.unlock(io);
        if (!r.large) {
            b.line.append(&r.node);
            defer {
                b.line.remove(&r.node);
                b.room.broadcast(io);
            }
            while (b.line.first != &r.node or b.large != null) try b.room.wait(io, &b.mutex);
            b.large = r;
            r.large = true;
        }
        const more = held - @max(r.held, b.allowance);
        while (b.used + more > b.max) try b.room.wait(io, &b.mutex);
        b.used += more;
        r.counted += more;
        r.held = held;
    }

    pub fn post(b: *Budget, io: Io, r: *Read, len: usize) Io.Cancelable!void {
        try b.mutex.lock(io);
        defer b.mutex.unlock(io);
        if (r.large) {
            while (b.used - r.counted + len > b.max) try b.room.wait(io, &b.mutex);
            b.used = b.used - r.counted + len;
            b.large = null;
        } else {
            b.line.append(&r.node);
            defer b.line.remove(&r.node);
            while (b.line.first != &r.node or b.used + len + b.reserve() > b.max) try b.room.wait(io, &b.mutex);
            b.used += len;
        }
        r.* = .{};
        b.room.broadcast(io);
    }

    pub fn drop(b: *Budget, io: Io, r: *Read) void {
        if (r.large) {
            b.mutex.lockUncancelable(io);
            defer b.mutex.unlock(io);
            b.used -= r.counted;
            b.large = null;
            b.room.broadcast(io);
        }
        r.* = .{};
    }

    fn reserve(b: *const Budget) usize {
        return if (b.large != null) 2 * b.allowance else 0;
    }

    pub fn adopt(b: *Budget, io: Io, gpa: Allocator, list: *std.ArrayList(u8)) void {
        const s = b.swap(io, null) orelse return;
        if (s.len <= list.capacity) return b.recycle(io, gpa, s);
        @memcpy(s[0..list.items.len], list.items);
        const len = list.items.len;
        list.deinit(gpa);
        list.* = .fromOwnedSlice(s);
        list.items.len = len;
    }
};

const testing = std.testing;
