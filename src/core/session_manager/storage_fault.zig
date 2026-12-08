const std = @import("std");
const Io = std.Io;
const storage = @import("storage.zig");

pub const Fault = struct {
    gpa: std.mem.Allocator,
    io: Io,
    prng: std.Random.DefaultPrng,
    dead: bool = false,
    next_write: ?WritePlan = null,
    fail_next_sync: bool = false,
    fail_next_read: bool = false,
    fail_error: storage.Error = error.Io,
    files: std.ArrayList(Tracked) = .empty,
    ops: std.ArrayList(NameOp) = .empty,
    writers: std.ArrayList(std.posix.fd_t) = .empty,
    steps: std.atomic.Value(u64) = .init(0),
    kill_at_step: ?u64 = null,
    power_at_step: ?u64 = null,
    closed_unsynced: usize = 0,

    pub const WritePlan = struct {
        after_calls: usize = 0,
        keep: usize,
        then: enum { fail, die },
    };

    const Tracked = struct {
        inode: Io.File.INode,
        dup: Io.File,
        synced: u64,
    };

    const NameOp = struct {
        kind: enum { create, rename },
        parent: []u8,
        path: []u8,
        from: []u8,
    };

    pub fn init(gpa: std.mem.Allocator, io: Io, seed: u64) Fault {
        return .{ .gpa = gpa, .io = io, .prng = .init(seed) };
    }

    pub fn deinit(f: *Fault) void {
        f.forget();
        f.files.deinit(f.gpa);
        f.ops.deinit(f.gpa);
        f.writers.deinit(f.gpa);
    }

    pub fn kill(f: *Fault) void {
        f.dead = true;
    }

    pub fn restart(f: *Fault) void {
        f.dead = false;
    }

    pub fn powerLoss(f: *Fault) usize {
        const random = f.prng.random();
        var damaged: usize = 0;
        for (f.files.items) |tracked| {
            if (cutUnsynced(f.io, random, tracked)) damaged += 1;
        }
        var i = f.ops.items.len;
        while (i > 0) {
            i -= 1;
            if (random.boolean()) undo(f.io, f.ops.items[i]);
        }
        f.dead = true;
        return damaged;
    }

    pub fn reboot(f: *Fault) void {
        f.forget();
        f.dead = false;
    }

    pub fn isDurable(f: *Fault, dir: storage.Dir, name: []const u8, len: u64) bool {
        const st = dir.handle.statFile(f.io, name, .{ .follow_symlinks = false }) catch return false;
        const tracked = f.find(st.inode) orelse return st.size >= len;
        return tracked.synced >= len;
    }

    pub fn isNamePending(f: *Fault, dir: storage.Dir, name: []const u8) bool {
        const parent = realPath(f.gpa, f.io, dir) catch return false;
        defer f.gpa.free(parent);
        const path = join(f.gpa, parent, name) catch return false;
        defer f.gpa.free(path);
        for (f.ops.items) |op| {
            if (std.mem.eql(u8, op.path, path)) return true;
        }
        return false;
    }

    pub fn mutate(f: *Fault) bool {
        const step = f.steps.fetchAdd(1, .monotonic) + 1;
        if (f.kill_at_step) |n| if (step == n) {
            std.posix.kill(std.c.getpid(), .KILL) catch {};
        };
        if (f.power_at_step) |n| if (step == n) {
            _ = f.powerLoss();
            return true;
        };
        return false;
    }

    pub fn planWrite(f: *Fault, len: usize) struct { allowed: usize, outcome: storage.WriteOutcome } {
        const plan = f.next_write orelse return .{ .allowed = len, .outcome = .complete };
        if (plan.after_calls > 0) {
            f.next_write.?.after_calls -= 1;
            return .{ .allowed = len, .outcome = .complete };
        }
        f.next_write = null;
        return .{
            .allowed = @min(plan.keep, len),
            .outcome = switch (plan.then) {
                .fail => .fail,
                .die => .die,
            },
        };
    }

    pub fn takeSyncFailure(f: *Fault) bool {
        defer f.fail_next_sync = false;
        return f.fail_next_sync;
    }

    pub fn takeReadFailure(f: *Fault) bool {
        defer f.fail_next_read = false;
        return f.fail_next_read;
    }

    pub fn noteBeforeWrite(f: *Fault, s: storage.Storage, file: storage.File) storage.Error!void {
        if (std.mem.findScalar(std.posix.fd_t, f.writers.items, file.handle.handle) == null) {
            f.writers.append(f.gpa, file.handle.handle) catch return error.Io;
        }
        const st = file.handle.stat(s.io) catch return error.Io;
        if (f.find(st.inode) != null) return;
        const fd = std.c.dup(file.handle.handle);
        if (fd < 0) return error.Io;
        const dup: Io.File = .{ .handle = fd, .flags = file.handle.flags };
        f.files.append(f.gpa, .{ .inode = st.inode, .dup = dup, .synced = st.size }) catch {
            dup.close(f.io);
            return error.Io;
        };
    }

    pub fn noteSync(f: *Fault, s: storage.Storage, file: storage.File) storage.Error!void {
        const st = file.handle.stat(s.io) catch return error.Io;
        if (f.find(st.inode)) |tracked| tracked.synced = st.size;
    }

    pub fn noteSetLength(f: *Fault, file: storage.File, new_length: u64) void {
        const st = file.handle.stat(f.io) catch return;
        if (f.find(st.inode)) |tracked| tracked.synced = @min(tracked.synced, new_length);
    }

    pub fn forgetWriter(f: *Fault, file: storage.File) void {
        const index = std.mem.findScalar(std.posix.fd_t, f.writers.items, file.handle.handle) orelse return;
        _ = f.writers.swapRemove(index);
    }

    pub fn noteClose(f: *Fault, s: storage.Storage, file: storage.File) void {
        const index = std.mem.findScalar(std.posix.fd_t, f.writers.items, file.handle.handle) orelse return;
        _ = f.writers.swapRemove(index);
        const st = file.handle.stat(s.io) catch return;
        if (f.find(st.inode)) |tracked| {
            if (st.size > tracked.synced) f.closed_unsynced += 1;
        }
    }

    pub fn noteCreate(f: *Fault, s: storage.Storage, dir: storage.Dir, name: []const u8) storage.Error!void {
        const parent = try realPath(f.gpa, s.io, dir);
        errdefer f.gpa.free(parent);
        const path = try join(f.gpa, parent, name);
        errdefer f.gpa.free(path);
        f.ops.append(f.gpa, .{ .kind = .create, .parent = parent, .path = path, .from = &.{} }) catch
            return error.Io;
    }

    pub fn noteRename(
        f: *Fault,
        s: storage.Storage,
        old_dir: storage.Dir,
        old_name: []const u8,
        new_dir: storage.Dir,
        new_name: []const u8,
    ) storage.Error!void {
        const old_parent = try realPath(f.gpa, s.io, old_dir);
        defer f.gpa.free(old_parent);
        const from = try join(f.gpa, old_parent, old_name);
        errdefer f.gpa.free(from);
        const parent = try realPath(f.gpa, s.io, new_dir);
        errdefer f.gpa.free(parent);
        const path = try join(f.gpa, parent, new_name);
        errdefer f.gpa.free(path);
        f.ops.append(f.gpa, .{ .kind = .rename, .parent = parent, .path = path, .from = from }) catch
            return error.Io;
    }

    pub fn noteDirSync(f: *Fault, s: storage.Storage, dir: storage.Dir) storage.Error!void {
        const synced = try realPath(f.gpa, s.io, dir);
        defer f.gpa.free(synced);
        var i: usize = 0;
        while (i < f.ops.items.len) {
            if (std.mem.eql(u8, f.ops.items[i].parent, synced)) {
                freeOp(f.gpa, f.ops.orderedRemove(i));
            } else i += 1;
        }
    }

    fn find(f: *Fault, inode: Io.File.INode) ?*Tracked {
        for (f.files.items) |*tracked| {
            if (tracked.inode == inode) return tracked;
        }
        return null;
    }

    fn forget(f: *Fault) void {
        for (f.files.items) |tracked| tracked.dup.close(f.io);
        f.files.clearRetainingCapacity();
        for (f.ops.items) |op| freeOp(f.gpa, op);
        f.ops.clearRetainingCapacity();
    }
};

fn cutUnsynced(io: Io, random: std.Random, tracked: Fault.Tracked) bool {
    const len = tracked.dup.length(io) catch return false;
    if (len <= tracked.synced) return false;
    var keep = random.intRangeAtMost(u64, tracked.synced, len);
    if (random.uintLessThan(u8, 3) == 0) keep = lastLineEnd(io, tracked, keep);
    tracked.dup.setLength(io, keep) catch return false;
    if (keep < len and random.uintLessThan(u8, 4) == 0) {
        const zeros_len = random.intRangeAtMost(u64, 1, @min(len - keep, 64));
        const zeros: [64]u8 = @splat(0);
        tracked.dup.writePositionalAll(io, zeros[0..@intCast(zeros_len)], keep) catch {};
    }
    return true;
}

fn lastLineEnd(io: Io, tracked: Fault.Tracked, limit: u64) u64 {
    var buffer: [4096]u8 = undefined;
    var end = limit;
    while (end > tracked.synced) {
        const start = @max(tracked.synced, end -| buffer.len);
        const len: usize = @intCast(end - start);
        const n = tracked.dup.readPositional(io, &.{buffer[0..len]}, start) catch return limit;
        if (std.mem.findScalarLast(u8, buffer[0..n], '\n')) |at| return start + at + 1;
        end = start;
    }
    return tracked.synced;
}

fn undo(io: Io, op: Fault.NameOp) void {
    const cwd = Io.Dir.cwd();
    switch (op.kind) {
        .create => cwd.deleteTree(io, op.path) catch {},
        .rename => Io.Dir.rename(cwd, op.path, cwd, op.from, io) catch {},
    }
}

fn freeOp(gpa: std.mem.Allocator, op: Fault.NameOp) void {
    gpa.free(op.parent);
    gpa.free(op.path);
    gpa.free(op.from);
}

fn realPath(gpa: std.mem.Allocator, io: Io, dir: storage.Dir) storage.Error![]u8 {
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const n = dir.handle.realPath(io, &buffer) catch return error.Io;
    return gpa.dupe(u8, buffer[0..n]) catch error.Io;
}

fn join(gpa: std.mem.Allocator, parent: []const u8, name: []const u8) storage.Error![]u8 {
    return std.Io.Dir.path.join(gpa, &.{ parent, name }) catch error.Io;
}

pub fn flipBit(io: Io, dir: storage.Dir, name: []const u8, offset: u64, bit: u3) !void {
    const before = try dir.handle.statFile(io, name, .{ .follow_symlinks = false });
    const read_only = before.permissions.toMode() & 0o200 == 0;
    if (read_only) try dir.handle.setFilePermissions(io, name, .fromMode(storage.file_mode), .{ .follow_symlinks = false });
    defer if (read_only) dir.handle.setFilePermissions(io, name, before.permissions, .{ .follow_symlinks = false }) catch {};
    var file = try dir.handle.openFile(io, name, .{ .mode = .read_write, .follow_symlinks = false });
    defer file.close(io);
    var byte: [1]u8 = undefined;
    if (try file.readPositional(io, &.{&byte}, offset) != 1) return error.EndOfFile;
    byte[0] ^= @as(u8, 1) << bit;
    try file.writePositionalAll(io, &byte, offset);
}

const testing = std.testing;
