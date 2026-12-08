const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const format = @import("format.zig");

comptime {
    std.debug.assert(builtin.target.cpu.arch.endian() == .little);
}

pub const name_buf_bytes: usize = 64;

const max_racing_reservations: u32 = 1 << 16;
pub const max_file_bytes: usize = @as(usize, format.max_cursor_count - max_racing_reservations) * format.frameBytes(0);

const f_allocateall: u32 = 4;
const f_peofposmode: c_int = 3;
const fstore_t = extern struct {
    fst_flags: u32,
    fst_posmode: c_int,
    fst_offset: std.c.off_t,
    fst_length: std.c.off_t,
    fst_bytesalloc: std.c.off_t,
};

pub const ParsedName = struct {
    instance: u64,
    index: u64,
};

pub fn openFileName(buf: *[name_buf_bytes]u8, instance: u64, index: u64) []const u8 {
    return std.mem.print(buf, "{x:0>16}-{d:0>8}.open", .{ instance, index }) catch unreachable;
}

pub fn sealedFileName(buf: *[name_buf_bytes]u8, instance: u64, index: u64) []const u8 {
    return std.mem.print(buf, "{x:0>16}-{d:0>8}.seg", .{ instance, index }) catch unreachable;
}

pub const SegmentName = struct {
    instance: u64,
    index: u64,
    sealed: bool,
};

pub fn parseSegmentName(name: []const u8) ?SegmentName {
    const sealed = std.mem.endsWith(u8, name, ".seg");
    if (!sealed and !std.mem.endsWith(u8, name, ".open")) return null;
    const suffix_len: usize = if (sealed) ".seg".len else ".open".len;
    const stem = name[0 .. name.len - suffix_len];
    const dash = std.mem.findScalar(u8, stem, '-') orelse return null;
    if (dash != 16) return null;
    const instance = std.fmt.parseInt(u64, stem[0..dash], 16) catch return null;
    const index_str = stem[dash + 1 ..];
    if (index_str.len == 0) return null;
    const index = std.fmt.parseInt(u64, index_str, 10) catch return null;
    return .{ .instance = instance, .index = index, .sealed = sealed };
}

pub fn parseSealedName(name: []const u8) ?ParsedName {
    const parsed = parseSegmentName(name) orelse return null;
    if (!parsed.sealed) return null;
    return .{ .instance = parsed.instance, .index = parsed.index };
}

fn mayBeRegularFile(kind: std.Io.File.Kind) bool {
    return kind == .file or kind == .unknown;
}

pub fn regularFileStat(dir: std.Io.Dir, io: std.Io, name: []const u8, kind: std.Io.File.Kind) ?std.Io.File.Stat {
    if (!mayBeRegularFile(kind)) return null;
    const stat = dir.statFile(io, name, .{ .follow_symlinks = false }) catch return null;
    if (stat.kind != .file) return null;
    return stat;
}

const Opened = struct {
    file: std.Io.File,
    size: u64,
};

fn openNoFollow(dir: std.Io.Dir, name: []const u8, flags: std.posix.O, mode: std.posix.mode_t) !std.Io.File {
    var no_follow = flags;
    no_follow.NOFOLLOW = true;
    const path = try std.posix.toPosixPath(name);
    const fd = try openat(dir.handle, &path, no_follow, mode);
    return .{ .handle = fd, .flags = .{ .nonblocking = false } };
}

const OpenError = std.Io.File.OpenError || error{NotRegularFile};

fn openat(dirfd: std.posix.fd_t, path: [*:0]const u8, flags: std.posix.O, mode: std.posix.mode_t) OpenError!std.posix.fd_t {
    while (true) {
        switch (builtin.target.os.tag) {
            .macos => {
                const rc = std.c.openat(dirfd, path, flags, @as(c_uint, mode));
                if (rc != -1) return rc;
                const err = std.c.errno(rc);
                if (err == .INTR) continue;
                return openError(err);
            },
            else => {
                const rc = std.os.linux.openat(dirfd, path, flags, mode);
                switch (std.os.linux.errno(rc)) {
                    .SUCCESS => return @intCast(rc),
                    .INTR => continue,
                    else => |err| return openError(err),
                }
            },
        }
    }
}

fn openError(err: anytype) OpenError {
    if (comptime builtin.target.os.tag == .macos) {
        if (@backingInt(err) == 102) return error.NotRegularFile;
    }
    return switch (err) {
        .LOOP, .NXIO, .NODEV => error.NotRegularFile,
        .NOENT, .SRCH => error.FileNotFound,
        .EXIST => error.PathAlreadyExists,
        .ACCES => error.AccessDenied,
        .PERM => error.PermissionDenied,
        .NOSPC => error.NoSpaceLeft,
        .ROFS => error.ReadOnlyFileSystem,
        .MFILE => error.ProcessFdQuotaExceeded,
        .NFILE => error.SystemFdQuotaExceeded,
        .NAMETOOLONG => error.NameTooLong,
        .NOTDIR => error.NotDir,
        .ISDIR => error.IsDir,
        .NOMEM => error.SystemResources,
        .BUSY => error.DeviceBusy,
        .AGAIN => error.WouldBlock,
        .TXTBSY => error.FileBusy,
        .OPNOTSUPP => error.FileLocksUnsupported,
        .FBIG, .OVERFLOW => error.FileTooBig,
        .INVAL, .ILSEQ, .FAULT => error.BadPathName,
        else => |e| std.posix.unexpectedErrno(e),
    };
}

fn openRegular(dir: std.Io.Dir, io: std.Io, name: []const u8) !Opened {
    var file = try openNoFollow(dir, name, .{ .NONBLOCK = true, .CLOEXEC = true }, 0);
    errdefer file.close(io);
    const stat = try file.stat(io);
    if (stat.kind != .file) return error.NotRegularFile;
    return .{ .file = file, .size = stat.size };
}

pub fn createNewFile(dir: std.Io.Dir, name: []const u8, mode: std.posix.mode_t) !std.Io.File {
    return openNoFollow(dir, name, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .CLOEXEC = true }, mode);
}

pub fn readFileBounded(gpa: std.mem.Allocator, dir: std.Io.Dir, io: std.Io, name: []const u8, max_bytes: usize) ![]u8 {
    const opened = try openRegular(dir, io, name);
    var file = opened.file;
    defer file.close(io);
    const size = std.math.cast(usize, opened.size) orelse return error.FileTooLarge;
    if (size > max_bytes) return error.FileTooLarge;
    const buf = try gpa.alloc(u8, size);
    errdefer gpa.free(buf);
    var total: usize = 0;
    while (total < buf.len) {
        const n = try file.readPositionalAll(io, buf[total..], total);
        if (n == 0) return error.UnexpectedEndOfFile;
        total += n;
    }
    return buf;
}

pub const CreateError = std.Io.File.OpenError || std.Io.File.SetLengthError || std.posix.MMapError || std.mem.Allocator.Error || error{
    CapacityTooSmall,
    NoSpaceLeft,
    OperationUnsupported,
    PreallocateFailed,
    FileTooBig,
};

pub const SyncError = std.posix.MSyncError || std.Io.File.SyncError;
pub const NoReplaceError = error{
    SealTargetExists,
    NoReplaceUnsupported,
    FileNotFound,
    NameTooLong,
    AccessDenied,
    PermissionDenied,
    NoSpaceLeft,
    ReadOnlyFileSystem,
    HardwareFailure,
    DeviceBusy,
    NotDir,
    IsDir,
    CrossDevice,
    Unexpected,
};

pub const SealError = SyncError || NoReplaceError || error{SealFolderSyncFailed};

fn renameNoReplace(dir: std.Io.Dir, old: []const u8, new: []const u8) NoReplaceError!void {
    const old_path = try std.posix.toPosixPath(old);
    const new_path = try std.posix.toPosixPath(new);
    switch (builtin.target.os.tag) {
        .linux => {
            const rc = std.os.linux.renameat2(dir.handle, &old_path, dir.handle, &new_path, .{ .NOREPLACE = true });
            switch (std.os.linux.errno(rc)) {
                .SUCCESS => return,
                else => |err| return renameError(err),
            }
        },
        .macos => {
            const rc = std.c.renameatx_np(dir.handle, &old_path, dir.handle, &new_path, .{ .EXCL = true });
            if (rc == 0) return;
            return renameError(std.c.errno(rc));
        },
        else => return error.NoReplaceUnsupported,
    }
}

fn renameError(err: anytype) NoReplaceError {
    return switch (err) {
        .EXIST => error.SealTargetExists,
        .INVAL, .NOSYS, .OPNOTSUPP => error.NoReplaceUnsupported,
        .NOENT => error.FileNotFound,
        .ACCES => error.AccessDenied,
        .PERM => error.PermissionDenied,
        .NOSPC => error.NoSpaceLeft,
        .ROFS => error.ReadOnlyFileSystem,
        .IO => error.HardwareFailure,
        .BUSY => error.DeviceBusy,
        .NOTDIR => error.NotDir,
        .ISDIR => error.IsDir,
        .XDEV => error.CrossDevice,
        .NAMETOOLONG => error.NameTooLong,
        else => |e| std.posix.unexpectedErrno(e),
    };
}

pub fn syncDir(dir: std.Io.Dir, io: std.Io) !void {
    var handle = try dir.openFile(io, ".", .{});
    defer handle.close(io);
    try handle.sync(io);
}

pub const Segment = struct {
    dir: std.Io.Dir,
    io: std.Io,
    file: std.Io.File,
    memory: []align(std.heap.page_size_min) u8,
    instance: u64,
    index: u64,
    capacity: usize,
    in_flight: std.atomic.Value(u32),

    pub fn create(
        gpa: std.mem.Allocator,
        dir: std.Io.Dir,
        io: std.Io,
        instance: u64,
        index: u64,
        capacity: usize,
        wall_ms: u64,
        fail_prealloc_for_test: bool,
    ) CreateError!*Segment {
        if (capacity < format.segment_header_bytes) return error.CapacityTooSmall;

        var name_buf: [name_buf_bytes]u8 = undefined;
        const open_name = openFileName(&name_buf, instance, index);

        var file = try dir.createFile(io, open_name, .{
            .read = true,
            .truncate = false,
            .exclusive = true,
            .permissions = .fromMode(0o600),
        });
        errdefer dir.deleteFile(io, open_name) catch {};
        errdefer file.close(io);

        try preallocate(file, io, capacity, fail_prealloc_for_test);

        const memory = try std.posix.mmap(
            null,
            capacity,
            .{ .READ = true, .WRITE = true },
            .{ .TYPE = .SHARED },
            file.handle,
            0,
        );
        errdefer std.posix.munmap(memory);

        memory[0..format.segment_header_bytes].* = format.encodeSegmentHeader(.{
            .format_version = format.format_version,
            .header_bytes = format.segment_header_bytes,
            .instance = instance,
            .index = index,
            .created_wall_ms = wall_ms,
            .capacity = capacity,
            .cursor = .{ .offset = format.segment_header_bytes, .count = 0 },
            .overflowed = 0,
            .dropped = 0,
        });

        const seg = try gpa.create(Segment);
        seg.* = .{
            .dir = dir,
            .io = io,
            .file = file,
            .memory = memory,
            .instance = instance,
            .index = index,
            .capacity = capacity,
            .in_flight = .init(0),
        };
        return seg;
    }

    pub fn cursorPtr(self: *Segment) *std.atomic.Value(u64) {
        return @ptrCast(@alignCast(self.memory.ptr + format.segment_cursor_at));
    }

    pub fn overflowedPtr(self: *Segment) *std.atomic.Value(u64) {
        return @ptrCast(@alignCast(self.memory.ptr + format.segment_overflowed_at));
    }

    pub fn droppedPtr(self: *Segment) *std.atomic.Value(u64) {
        return @ptrCast(@alignCast(self.memory.ptr + format.segment_dropped_at));
    }

    pub fn canSeal(self: *const Segment) bool {
        return self.in_flight.load(.acquire) == 0;
    }

    pub fn sync(self: *Segment, written_bytes: usize) SyncError!void {
        const len = @min(written_bytes, self.capacity);
        if (len > 0) {
            try std.posix.msync(self.memory[0..len], std.posix.MSF.SYNC);
        }
        try self.file.sync(self.io);
    }

    pub fn seal(self: *Segment, gpa: std.mem.Allocator) SealError!void {
        const cursor = format.unpackCursor(self.cursorPtr().load(.acquire));
        const written = @min(cursor.offset, self.capacity);
        try self.sync(written);

        var open_buf: [name_buf_bytes]u8 = undefined;
        var sealed_buf: [name_buf_bytes]u8 = undefined;
        const open_name = openFileName(&open_buf, self.instance, self.index);
        const sealed_name = sealedFileName(&sealed_buf, self.instance, self.index);
        try renameNoReplace(self.dir, open_name, sealed_name);

        const dir = self.dir;
        const io = self.io;
        self.closeAndUnmap(gpa);
        syncDir(dir, io) catch return error.SealFolderSyncFailed;
    }

    pub fn discardUnsealed(self: *Segment, gpa: std.mem.Allocator) void {
        var open_buf: [name_buf_bytes]u8 = undefined;
        const open_name = openFileName(&open_buf, self.instance, self.index);
        const dir = self.dir;
        const io = self.io;
        self.closeAndUnmap(gpa);
        dir.deleteFile(io, open_name) catch {};
    }

    pub fn closeAndUnmap(self: *Segment, gpa: std.mem.Allocator) void {
        std.posix.munmap(self.memory);
        self.file.close(self.io);
        gpa.destroy(self);
    }
};

pub fn unlink(dir: std.Io.Dir, io: std.Io, name: []const u8) std.Io.Dir.DeleteFileError!void {
    try dir.deleteFile(io, name);
}

fn preallocate(file: std.Io.File, io: std.Io, capacity: usize, fail_for_test: bool) CreateError!void {
    if (fail_for_test) return error.NoSpaceLeft;
    switch (builtin.target.os.tag) {
        .linux => {
            const len = std.math.cast(std.os.linux.off_t, capacity) orelse return error.FileTooBig;
            while (true) {
                const rc = std.os.linux.fallocate(file.handle, 0, 0, len);
                switch (std.os.linux.errno(rc)) {
                    .SUCCESS => break,
                    .INTR => continue,
                    .NOSPC => return error.NoSpaceLeft,
                    .OPNOTSUPP => return error.OperationUnsupported,
                    else => return error.PreallocateFailed,
                }
            }
        },
        .macos => {
            const len = std.math.cast(std.c.off_t, capacity) orelse return error.FileTooBig;
            var fstore: fstore_t = .{
                .fst_flags = f_allocateall,
                .fst_posmode = f_peofposmode,
                .fst_offset = 0,
                .fst_length = len,
                .fst_bytesalloc = 0,
            };
            while (true) {
                const rc = std.c.fcntl(file.handle, std.c.F.PREALLOCATE, &fstore);
                if (rc != -1) break;
                switch (std.c.errno(rc)) {
                    .INTR => continue,
                    .NOSPC => return error.NoSpaceLeft,
                    .OPNOTSUPP, .NOTTY => return error.OperationUnsupported,
                    else => return error.PreallocateFailed,
                }
            }
            try file.setLength(io, capacity);
        },
        else => {
            try file.setLength(io, capacity);
        },
    }
}
