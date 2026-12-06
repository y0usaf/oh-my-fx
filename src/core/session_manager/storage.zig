const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const Io = std.Io;

pub const hooks = build_options.hooks;
pub const Fault = if (hooks) @import("storage_fault.zig").Fault else void;

const folder_mode: std.posix.mode_t = 0o700;
pub const file_mode: std.posix.mode_t = 0o600;
pub const blob_mode: std.posix.mode_t = 0o400;

pub const Error = error{
    NotFound,
    AlreadyExists,
    Refused,
    NoSpace,
    ReadOnly,
    TooBig,
    Io,
    Canceled,
};

pub const IoFault = error{ Io, NoSpaceLeft, AccessDenied, ReadOnlyFileSystem, FileTooBig };

pub fn ioFault(err: anyerror) IoFault {
    return switch (err) {
        error.NoSpace, error.NoSpaceLeft => error.NoSpaceLeft,
        error.Refused, error.AccessDenied => error.AccessDenied,
        error.ReadOnly, error.ReadOnlyFileSystem => error.ReadOnlyFileSystem,
        error.TooBig, error.FileTooBig => error.FileTooBig,
        else => error.Io,
    };
}

pub const Dir = struct { handle: Io.Dir };
pub const File = struct { handle: Io.File };

pub const Access = enum { read_only, read_write };

pub const Kind = enum { file, directory, other };

const Stat = struct {
    size: u64,
    kind: Kind,
    mode: std.posix.mode_t,
    mtime_ms: i64,
};

pub const Entry = struct {
    name: []const u8,
    kind: Kind,
};

pub const Storage = struct {
    io: Io,
    fault: if (hooks) ?*Fault else void = if (hooks) null else {},

    pub fn openRoot(s: Storage, path: []const u8) Error!Dir {
        try s.alive();
        const parent_path = std.Io.Dir.path.dirname(path) orelse ".";
        const name = std.Io.Dir.path.basename(path);
        const cwd = Io.Dir.cwd();
        _ = cwd.createDirPathStatus(s.io, parent_path, .fromMode(folder_mode)) catch |err| return translate(err);
        var parent = cwd.openDir(s.io, parent_path, .{}) catch |err| return translate(err);
        defer parent.close(s.io);
        return s.ensureDir(.{ .handle = parent }, name);
    }

    pub fn rootExists(s: Storage, path: []const u8) Error!bool {
        try s.alive();
        const parent_path = std.Io.Dir.path.dirname(path) orelse ".";
        var parent = Io.Dir.cwd().openDir(s.io, parent_path, .{}) catch |err| return switch (translate(err)) {
            error.NotFound => false,
            else => |e| e,
        };
        defer parent.close(s.io);
        _ = s.stat(.{ .handle = parent }, std.Io.Dir.path.basename(path)) catch |err| return switch (err) {
            error.NotFound => false,
            else => err,
        };
        return true;
    }

    pub fn ensureDir(s: Storage, parent: Dir, name: []const u8) Error!Dir {
        s.makeDir(parent, name) catch |err| switch (err) {
            error.AlreadyExists => {},
            else => return err,
        };
        return s.openDir(parent, name);
    }

    pub fn openDir(s: Storage, parent: Dir, name: []const u8) Error!Dir {
        try s.alive();
        assertComponent(name);
        const handle = parent.handle.openDir(s.io, name, .{
            .iterate = true,
            .follow_symlinks = false,
        }) catch |err| return translate(err);
        return .{ .handle = handle };
    }

    pub fn closeDir(s: Storage, dir: Dir) void {
        dir.handle.close(s.io);
    }

    pub fn makeDir(s: Storage, parent: Dir, name: []const u8) Error!void {
        try s.alive();
        try s.mutate();
        assertComponent(name);
        parent.handle.createDir(s.io, name, .fromMode(folder_mode)) catch |err|
            return translate(err);
        if (hooks) if (s.fault) |f| try f.noteCreate(s, parent, name);
    }

    pub fn createFile(s: Storage, dir: Dir, name: []const u8) Error!File {
        return s.createFileMode(dir, name, file_mode);
    }

    pub fn createReadOnlyFile(s: Storage, dir: Dir, name: []const u8) Error!File {
        return s.createFileMode(dir, name, blob_mode);
    }

    fn createFileMode(s: Storage, dir: Dir, name: []const u8, mode: std.posix.mode_t) Error!File {
        try s.alive();
        try s.mutate();
        assertComponent(name);
        const handle = dir.handle.createFile(s.io, name, .{
            .read = true,
            .truncate = false,
            .exclusive = true,
            .permissions = .fromMode(mode),
            .resolve_beneath = true,
        }) catch |err| return translate(err);
        if (hooks) if (s.fault) |f| {
            f.noteCreate(s, dir, name) catch |err| {
                handle.close(s.io);
                return err;
            };
        };
        return .{ .handle = handle };
    }

    pub fn openFile(s: Storage, dir: Dir, name: []const u8, access: Access) Error!File {
        try s.alive();
        assertComponent(name);
        if (comptime builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) {
            const handle = dir.handle.openFile(s.io, name, .{
                .mode = switch (access) {
                    .read_only => .read_only,
                    .read_write => .read_write,
                },
                .allow_directory = false,
                .follow_symlinks = false,
                .resolve_beneath = true,
            }) catch |err| return translate(err);
            return .{ .handle = handle };
        }
        var flags: std.posix.O = .{
            .ACCMODE = switch (access) {
                .read_only => .RDONLY,
                .read_write => .RDWR,
            },
            .NOFOLLOW = true,
            .NONBLOCK = true,
        };
        if (@hasField(std.posix.O, "CLOEXEC")) flags.CLOEXEC = true;
        if (@hasField(std.posix.O, "NOCTTY")) flags.NOCTTY = true;
        if (@hasField(std.posix.O, "LARGEFILE")) flags.LARGEFILE = true;
        if (@hasField(std.posix.O, "RESOLVE_BENEATH")) flags.RESOLVE_BENEATH = true;
        const fd = try openAt(dir.handle.handle, name, flags);
        const handle: Io.File = .{ .handle = fd, .flags = .{ .nonblocking = true } };
        errdefer handle.close(s.io);
        const st = handle.stat(s.io) catch |err| return translate(err);
        if (st.kind != .file) return error.Refused;
        try clearNonblocking(fd);
        return .{ .handle = .{ .handle = fd, .flags = .{ .nonblocking = false } } };
    }

    pub fn closeFile(s: Storage, file: File) void {
        if (hooks) if (s.fault) |f| f.noteClose(s, file);
        file.handle.close(s.io);
    }

    pub fn closeDerived(s: Storage, file: File) void {
        if (hooks) if (s.fault) |f| f.forgetWriter(file);
        file.handle.close(s.io);
    }

    pub fn length(s: Storage, file: File) Error!u64 {
        try s.alive();
        return file.handle.length(s.io) catch |err| translate(err);
    }

    pub fn statFile(s: Storage, file: File) Error!Stat {
        try s.alive();
        const st = file.handle.stat(s.io) catch |err| return translate(err);
        return .{
            .size = st.size,
            .kind = switch (st.kind) {
                .file => .file,
                .directory => .directory,
                else => .other,
            },
            .mode = st.permissions.toMode() & 0o777,
            .mtime_ms = st.mtime.toMilliseconds(),
        };
    }

    pub fn readAt(s: Storage, file: File, buffer: []u8, offset: u64) Error!usize {
        try s.alive();
        if (hooks) if (s.fault) |f| if (f.takeReadFailure()) return f.fail_error;
        var done: usize = 0;
        while (done < buffer.len) {
            const n = file.handle.readPositional(s.io, &.{buffer[done..]}, offset + done) catch |err|
                return translate(err);
            if (n == 0) break;
            done += n;
        }
        return done;
    }

    pub fn writeAt(s: Storage, file: File, bytes: []const u8, offset: u64) Error!void {
        try s.alive();
        try s.mutate();
        var allowed = bytes.len;
        var outcome: WriteOutcome = .complete;
        if (hooks) if (s.fault) |f| {
            try f.noteBeforeWrite(s, file);
            const plan = f.planWrite(bytes.len);
            allowed = plan.allowed;
            outcome = plan.outcome;
        };
        file.handle.writePositionalAll(s.io, bytes[0..allowed], offset) catch |err|
            return translate(err);
        switch (outcome) {
            .complete => {},
            .fail => {
                if (hooks) if (s.fault) |f| return f.fail_error;
                return error.Io;
            },
            .die => {
                if (hooks) if (s.fault) |f| f.kill();
                return error.Io;
            },
        }
    }

    pub fn sync(s: Storage, file: File) Error!void {
        try s.alive();
        try s.mutate();
        if (hooks) if (s.fault) |f| if (f.takeSyncFailure()) return f.fail_error;
        file.handle.sync(s.io) catch |err| return translate(err);
        if (hooks) if (s.fault) |f| try f.noteSync(s, file);
    }

    pub fn syncDir(s: Storage, dir: Dir) Error!void {
        try s.alive();
        try s.mutate();
        const as_file: Io.File = .{ .handle = dir.handle.handle, .flags = .{ .nonblocking = false } };
        as_file.sync(s.io) catch |err| return translate(err);
        if (hooks) if (s.fault) |f| try f.noteDirSync(s, dir);
    }

    pub fn setLength(s: Storage, file: File, new_length: u64) Error!void {
        try s.alive();
        try s.mutate();
        file.handle.setLength(s.io, new_length) catch |err| return translate(err);
        if (hooks) if (s.fault) |f| f.noteSetLength(file, new_length);
    }

    pub fn tryLock(s: Storage, file: File) Error!bool {
        try s.alive();
        return file.handle.tryLock(s.io, .exclusive) catch |err| translate(err);
    }

    pub fn unlock(s: Storage, file: File) void {
        file.handle.unlock(s.io);
    }

    pub fn writeLockPid(s: Storage, file: File, pid: i64) void {
        if (pid <= 0) return;
        var buf: [lock_pid_max_bytes]u8 = undefined;
        const text = std.mem.print(&buf, "{d}\n", .{pid}) catch return;
        file.handle.writePositionalAll(s.io, text, 0) catch return;
        file.handle.setLength(s.io, text.len) catch return;
    }

    pub fn clearLockPid(s: Storage, file: File) void {
        file.handle.setLength(s.io, 0) catch return;
    }

    pub fn readLockPid(s: Storage, file: File) ?i64 {
        var buf: [lock_pid_max_bytes]u8 = undefined;
        var done: usize = 0;
        while (done < buf.len) {
            const n = file.handle.readPositional(s.io, &.{buf[done..]}, done) catch return null;
            if (n == 0) break;
            done += n;
        }
        return parseLockPid(buf[0..done]);
    }

    pub fn rename(s: Storage, old_dir: Dir, old_name: []const u8, new_dir: Dir, new_name: []const u8) Error!void {
        try s.alive();
        try s.mutate();
        assertComponent(old_name);
        assertComponent(new_name);
        Io.Dir.rename(old_dir.handle, old_name, new_dir.handle, new_name, s.io) catch |err|
            return translate(err);
        if (hooks) if (s.fault) |f| try f.noteRename(s, old_dir, old_name, new_dir, new_name);
    }

    pub fn link(s: Storage, old_dir: Dir, old_name: []const u8, new_dir: Dir, new_name: []const u8) Error!void {
        try s.alive();
        try s.mutate();
        assertComponent(old_name);
        assertComponent(new_name);
        Io.Dir.hardLink(old_dir.handle, old_name, new_dir.handle, new_name, s.io, .{
            .follow_symlinks = false,
        }) catch |err| return translate(err);
        if (hooks) if (s.fault) |f| try f.noteCreate(s, new_dir, new_name);
    }

    pub fn deleteFile(s: Storage, dir: Dir, name: []const u8) Error!void {
        try s.alive();
        try s.mutate();
        assertComponent(name);
        dir.handle.deleteFile(s.io, name) catch |err| return translate(err);
    }

    pub fn deleteTree(s: Storage, dir: Dir, name: []const u8) Error!void {
        try s.alive();
        try s.mutate();
        assertComponent(name);
        dir.handle.deleteTree(s.io, name) catch |err| return translate(err);
    }

    pub fn stat(s: Storage, dir: Dir, name: []const u8) Error!Stat {
        try s.alive();
        assertComponent(name);
        const st = dir.handle.statFile(s.io, name, .{ .follow_symlinks = false }) catch |err|
            return translate(err);
        return .{
            .size = st.size,
            .kind = switch (st.kind) {
                .file => .file,
                .directory => .directory,
                else => .other,
            },
            .mode = st.permissions.toMode() & 0o777,
            .mtime_ms = st.mtime.toMilliseconds(),
        };
    }

    pub fn list(s: Storage, dir: Dir) Listing {
        return .{ .io = s.io, .iterator = dir.handle.iterate() };
    }

    fn mutate(s: Storage) Error!void {
        if (hooks) if (s.fault) |f| if (f.mutate()) return error.Io;
    }

    fn alive(s: Storage) Error!void {
        if (hooks) if (s.fault) |f| if (f.dead) return error.Io;
    }
};

const lock_pid_max_bytes: usize = 32;

fn parseLockPid(bytes: []const u8) ?i64 {
    const trimmed = std.mem.trim(u8, bytes, " \t\r\n");
    if (trimmed.len == 0) return null;
    for (trimmed) |byte| if (!std.ascii.isDigit(byte)) return null;
    const pid = std.fmt.parseInt(i64, trimmed, 10) catch return null;
    if (pid <= 0) return null;
    return pid;
}

const Listing = struct {
    io: Io,
    iterator: Io.Dir.Iterator,

    pub fn next(l: *Listing) Error!?Entry {
        const entry = (l.iterator.next(l.io) catch |err| return translate(err)) orelse return null;
        return .{
            .name = entry.name,
            .kind = switch (entry.kind) {
                .file => .file,
                .directory => .directory,
                else => .other,
            },
        };
    }
};

pub const WriteOutcome = enum { complete, fail, die };

fn assertComponent(name: []const u8) void {
    std.debug.assert(name.len > 0);
    std.debug.assert(std.mem.findScalar(u8, name, '/') == null);
    std.debug.assert(!std.mem.eql(u8, name, ".") and !std.mem.eql(u8, name, ".."));
}

fn openAt(dir_fd: std.posix.fd_t, name: []const u8, flags: std.posix.O) Error!std.posix.fd_t {
    const path = std.posix.toPosixPath(name) catch return error.Io;
    while (true) {
        if (comptime builtin.target.os.tag == .linux) {
            const rc = std.os.linux.openat(dir_fd, &path, flags, 0);
            switch (std.os.linux.errno(rc)) {
                .SUCCESS => return @intCast(rc),
                .INTR => continue,
                else => |err| return openErrno(err),
            }
        } else {
            const rc = std.c.openat(dir_fd, &path, flags, @as(c_uint, 0));
            if (rc != -1) return rc;
            const err = std.c.errno(rc);
            if (err == .INTR) continue;
            return openErrno(err);
        }
    }
}

fn openErrno(err: anytype) Error {
    if (comptime builtin.target.os.tag.isDarwin()) {
        if (@backingInt(err) == 102) return error.Refused;
    }
    return switch (err) {
        .NOENT, .SRCH => error.NotFound,
        .EXIST => error.AlreadyExists,
        .LOOP, .ISDIR, .NOTDIR, .ACCES, .PERM, .INVAL, .ILSEQ, .NXIO, .NODEV => error.Refused,
        .NOSPC => error.NoSpace,
        .ROFS => error.ReadOnly,
        .FBIG, .OVERFLOW => error.TooBig,
        else => error.Io,
    };
}

fn clearNonblocking(fd: std.posix.fd_t) Error!void {
    const nonblock = @as(usize, 1) << @bitOffsetOf(std.posix.O, "NONBLOCK");
    const current: usize = while (true) {
        const rc = std.posix.system.fcntl(fd, std.posix.F.GETFL, @as(usize, 0));
        switch (std.posix.errno(rc)) {
            .SUCCESS => break @intCast(rc),
            .INTR => continue,
            else => return error.Io,
        }
    };
    while (true) {
        const rc = std.posix.system.fcntl(fd, std.posix.F.SETFL, current & ~nonblock);
        switch (std.posix.errno(rc)) {
            .SUCCESS => return,
            .INTR => continue,
            else => return error.Io,
        }
    }
}

fn translate(err: anyerror) Error {
    return switch (err) {
        error.FileNotFound => error.NotFound,
        error.PathAlreadyExists, error.DirNotEmpty => error.AlreadyExists,
        error.SymLinkLoop,
        error.NotDir,
        error.IsDir,
        error.AccessDenied,
        error.PermissionDenied,
        error.BadPathName,
        => error.Refused,
        error.NoSpaceLeft, error.DiskQuota => error.NoSpace,
        error.ReadOnlyFileSystem => error.ReadOnly,
        error.FileTooBig => error.TooBig,
        error.Canceled => error.Canceled,
        else => error.Io,
    };
}

const testing = std.testing;
const testing_corpus = @import("testing_corpus.zig");

fn testRoot(tmp: *testing.TmpDir) Dir {
    return .{ .handle = tmp.dir };
}

test "an I/O failure keeps its OS cause, and only unknown ones become Io (D29)" {
    try testing.expectEqual(error.NoSpaceLeft, ioFault(translate(error.NoSpaceLeft)));
    try testing.expectEqual(error.NoSpaceLeft, ioFault(translate(error.DiskQuota)));
    try testing.expectEqual(error.AccessDenied, ioFault(translate(error.AccessDenied)));
    try testing.expectEqual(error.AccessDenied, ioFault(translate(error.PermissionDenied)));
    try testing.expectEqual(error.ReadOnlyFileSystem, ioFault(translate(error.ReadOnlyFileSystem)));
    try testing.expectEqual(error.FileTooBig, ioFault(translate(error.FileTooBig)));
    try testing.expectEqual(error.Io, ioFault(translate(error.InputOutput)));
    inline for (.{ error.NoSpaceLeft, error.AccessDenied, error.ReadOnlyFileSystem, error.FileTooBig, error.Io }) |kind| {
        try testing.expectEqual(kind, ioFault(ioFault(kind)));
    }
}

test "folders are 0700 and files are 0600" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const s: Storage = .{ .io = testing.io };
    const root = testRoot(&tmp);
    const sub = try s.ensureDir(root, "session");
    defer s.closeDir(sub);
    const file = try s.createFile(sub, "log.jsonl");
    s.closeFile(file);
    try testing.expectEqual(@as(std.posix.mode_t, folder_mode), (try s.stat(root, "session")).mode);
    try testing.expectEqual(@as(std.posix.mode_t, file_mode), (try s.stat(sub, "log.jsonl")).mode);
    try testing.expectEqual(Kind.directory, (try s.stat(root, "session")).kind);
}

test "a FIFO opens as Refused at once, read-only or read-write, and a regular file still reads and writes" {
    if (builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return error.SkipZigTest;
    const fifo_c = struct {
        extern "c" fn mkfifo(path: [*:0]const u8, mode: std.c.mode_t) c_int;
    };
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const s: Storage = .{ .io = testing.io };
    const root = testRoot(&tmp);
    const base = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(base);
    var fifo_buf: [std.posix.PATH_MAX]u8 = undefined;
    const fifo_path = try std.mem.printSentinel(&fifo_buf, "{s}/log.jsonl", .{base}, 0);
    try testing.expectEqual(@as(c_int, 0), fifo_c.mkfifo(fifo_path, 0o600));
    try testing.expectError(error.Refused, s.openFile(root, "log.jsonl", .read_only));
    try testing.expectError(error.Refused, s.openFile(root, "log.jsonl", .read_write));

    const created = try s.createFile(root, "plain");
    try s.writeAt(created, "abc", 0);
    s.closeFile(created);
    const opened = try s.openFile(root, "plain", .read_write);
    defer s.closeFile(opened);
    try testing.expect(!opened.handle.flags.nonblocking);
    const status = std.posix.system.fcntl(opened.handle.handle, std.posix.F.GETFL, @as(usize, 0));
    try testing.expectEqual(std.posix.E.SUCCESS, std.posix.errno(status));
    const nonblock = @as(usize, 1) << @bitOffsetOf(std.posix.O, "NONBLOCK");
    try testing.expectEqual(@as(usize, 0), @as(usize, @intCast(status)) & nonblock);
    try s.writeAt(opened, "d", 3);
    var buffer: [4]u8 = undefined;
    try testing.expectEqual(@as(usize, 4), try s.readAt(opened, &buffer, 0));
    try testing.expectEqualStrings("abcd", &buffer);
}

test "a Unix socket opens as Refused, read-only or read-write" {
    if (builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return error.SkipZigTest;
    const sys = std.posix.system;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const s: Storage = .{ .io = testing.io };
    const root = testRoot(&tmp);
    const rc = sys.socket(sys.AF.UNIX, sys.SOCK.STREAM, 0);
    try testing.expectEqual(std.posix.E.SUCCESS, std.posix.errno(rc));
    const sock: std.posix.fd_t = @intCast(rc);
    defer _ = sys.close(sock);
    var addr: sys.sockaddr.un = .{ .path = @splat(0) };
    _ = try std.mem.print(addr.path[0 .. addr.path.len - 1], ".zig-cache/tmp/{s}/log.jsonl", .{&tmp.sub_path});
    try testing.expectEqual(std.posix.E.SUCCESS, std.posix.errno(sys.bind(sock, @ptrCast(&addr), @sizeOf(sys.sockaddr.un))));
    try testing.expectEqual(Kind.other, (try s.stat(root, "log.jsonl")).kind);
    try testing.expectError(error.Refused, s.openFile(root, "log.jsonl", .read_only));
    try testing.expectError(error.Refused, s.openFile(root, "log.jsonl", .read_write));
    try testing.expectEqual(error.AccessDenied, ioFault(error.Refused));
}

test "a failed open keeps its cause: EROFS is ReadOnly, and a socket or device is Refused" {
    if (builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return error.SkipZigTest;
    const E = if (builtin.target.os.tag == .linux) std.os.linux.E else std.c.E;
    try testing.expectEqual(error.ReadOnly, openErrno(E.ROFS));
    try testing.expectEqual(error.ReadOnlyFileSystem, ioFault(openErrno(E.ROFS)));
    inline for (.{ E.NXIO, E.NODEV, E.LOOP, E.ISDIR, E.NOTDIR, E.ACCES, E.PERM, E.INVAL, E.ILSEQ }) |errno| {
        try testing.expectEqual(error.Refused, openErrno(errno));
    }
    if (comptime builtin.target.os.tag.isDarwin()) try testing.expectEqual(error.Refused, openErrno(@as(E, @fromBackingInt(@intCast(102)))));
    try testing.expectEqual(error.NotFound, openErrno(E.NOENT));
    try testing.expectEqual(error.AlreadyExists, openErrno(E.EXIST));
    try testing.expectEqual(error.NoSpace, openErrno(E.NOSPC));
    try testing.expectEqual(error.TooBig, openErrno(E.FBIG));
    inline for (.{ E.MFILE, E.NFILE, E.NAMETOOLONG, E.NOMEM, E.BUSY, E.AGAIN, E.TXTBSY }) |errno| {
        try testing.expectEqual(error.Io, openErrno(errno));
    }
}

test "a read-only file is written through its own handle and opens read-only only" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const s: Storage = .{ .io = testing.io };
    const root = testRoot(&tmp);
    const file = try s.createReadOnlyFile(root, "blob");
    try s.writeAt(file, "body", 0);
    try s.sync(file);
    s.closeFile(file);
    try testing.expectEqual(@as(std.posix.mode_t, blob_mode), (try s.stat(root, "blob")).mode);
    try testing.expectError(error.Refused, s.openFile(root, "blob", .read_write));
    const again = try s.openFile(root, "blob", .read_only);
    defer s.closeFile(again);
    var buffer: [4]u8 = undefined;
    try testing.expectEqual(@as(usize, 4), try s.readAt(again, &buffer, 0));
    try testing.expectEqualStrings("body", &buffer);
}

test "openRoot creates the root 0700 and refuses a symlinked root" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = testing.io;
    const s: Storage = .{ .io = io };
    const base = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(base);
    const root_path = try std.Io.Dir.path.join(testing.allocator, &.{ base, "a", "sessions", "v2" });
    defer testing.allocator.free(root_path);
    const root = try s.openRoot(root_path);
    s.closeDir(root);
    const top: Dir = .{ .handle = tmp.dir };
    try testing.expectEqual(@as(std.posix.mode_t, folder_mode), (try s.stat(top, "a")).mode);
    var a = try tmp.dir.openDir(io, "a", .{});
    defer a.close(io);
    try testing.expectEqual(@as(std.posix.mode_t, folder_mode), (try s.stat(.{ .handle = a }, "sessions")).mode);
    var parent = try a.openDir(io, "sessions", .{});
    defer parent.close(io);
    try testing.expectEqual(@as(std.posix.mode_t, folder_mode), (try s.stat(.{ .handle = parent }, "v2")).mode);

    try tmp.dir.createDir(io, "real", .default_dir);
    try tmp.dir.symLink(io, "real", "linked", .{ .is_directory = true });
    const linked_path = try std.Io.Dir.path.join(testing.allocator, &.{ base, "linked" });
    defer testing.allocator.free(linked_path);
    try testing.expectError(error.Refused, s.openRoot(linked_path));
}

test "symlinks under the root are refused" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = testing.io;
    const s: Storage = .{ .io = io };
    const root = testRoot(&tmp);
    try tmp.dir.createDir(io, "elsewhere", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "secret", .data = "keep" });
    try tmp.dir.symLink(io, "elsewhere", "dir_link", .{ .is_directory = true });
    try tmp.dir.symLink(io, "secret", "file_link", .{});

    try testing.expectError(error.Refused, s.openDir(root, "dir_link"));
    try testing.expectError(error.Refused, s.openFile(root, "file_link", .read_write));
    try testing.expectError(error.AlreadyExists, s.createFile(root, "file_link"));
    const kept = try tmp.dir.readFileAlloc(io, "secret", testing.allocator, .limited(16));
    defer testing.allocator.free(kept);
    try testing.expectEqualStrings("keep", kept);
    try testing.expectError(error.Refused, s.openFile(root, "elsewhere", .read_only));
}

test "a second exclusive lock on the same file is refused" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const s: Storage = .{ .io = testing.io };
    const root = testRoot(&tmp);
    const first = try s.createFile(root, "lock");
    defer s.closeFile(first);
    const second = try s.openFile(root, "lock", .read_only);
    defer s.closeFile(second);
    try testing.expect(try s.tryLock(first));
    try testing.expect(!try s.tryLock(second));
    s.unlock(first);
    try testing.expect(try s.tryLock(second));
}

test "write, read, cut, rename and link round trip" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const s: Storage = .{ .io = testing.io };
    const root = testRoot(&tmp);
    const file = try s.createFile(root, "a");
    try s.writeAt(file, "hello\n", 0);
    try s.writeAt(file, "world\n", 6);
    try s.sync(file);
    try testing.expectEqual(@as(u64, 12), try s.length(file));
    var buffer: [32]u8 = undefined;
    const n = try s.readAt(file, &buffer, 6);
    try testing.expectEqualStrings("world\n", buffer[0..n]);
    try s.setLength(file, 6);
    try testing.expectEqual(@as(u64, 6), try s.length(file));
    s.closeFile(file);

    try s.rename(root, "a", root, "b");
    try testing.expectError(error.NotFound, s.stat(root, "a"));
    try s.link(root, "b", root, "c");
    try testing.expectError(error.AlreadyExists, s.link(root, "b", root, "c"));
    const linked = try s.openFile(root, "c", .read_only);
    defer s.closeFile(linked);
    try testing.expectEqual(@as(u64, 6), try s.length(linked));
    try s.syncDir(root);
}

test "a folder rename never replaces a non-empty folder" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const s: Storage = .{ .io = testing.io };
    const root = testRoot(&tmp);
    const staged = try s.ensureDir(root, "staged");
    s.closeFile(try s.createFile(staged, "log.jsonl"));
    s.closeDir(staged);
    const taken = try s.ensureDir(root, "taken");
    s.closeFile(try s.createFile(taken, "log.jsonl"));
    s.closeDir(taken);
    try testing.expectError(error.AlreadyExists, s.rename(root, "staged", root, "taken"));
    try s.rename(root, "staged", root, "fresh");
}

test "listing names every entry" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const s: Storage = .{ .io = testing.io };
    const root = testRoot(&tmp);
    s.closeFile(try s.createFile(root, "one"));
    s.closeDir(try s.ensureDir(root, "two"));
    var listing = s.list(root);
    var files: usize = 0;
    var dirs: usize = 0;
    while (try listing.next()) |entry| switch (entry.kind) {
        .file => files += 1,
        .directory => dirs += 1,
        .other => {},
    };
    try testing.expectEqual(@as(usize, 1), files);
    try testing.expectEqual(@as(usize, 1), dirs);
}

test "parseLockPid reads a positive PID and refuses every other shape" {
    try testing.expectEqual(@as(?i64, 12345), parseLockPid("12345\n"));
    try testing.expectEqual(@as(?i64, 42), parseLockPid("42"));
    try testing.expectEqual(@as(?i64, 7), parseLockPid(" \t7\r\n"));
    try testing.expectEqual(@as(?i64, null), parseLockPid(""));
    try testing.expectEqual(@as(?i64, null), parseLockPid(" \r\n"));
    try testing.expectEqual(@as(?i64, null), parseLockPid("0\n"));
    try testing.expectEqual(@as(?i64, null), parseLockPid("-1\n"));
    try testing.expectEqual(@as(?i64, null), parseLockPid("+12\n"));
    try testing.expectEqual(@as(?i64, null), parseLockPid("12abc\n"));
    try testing.expectEqual(@as(?i64, null), parseLockPid("1_2\n"));
    try testing.expectEqual(@as(?i64, null), parseLockPid("99999999999999999999999\n"));
}

test "a lock file records its writer's PID, a shorter one replaces it, and a clear empties it" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const s: Storage = .{ .io = testing.io };
    const root = testRoot(&tmp);
    const lock = try s.createFile(root, "lock");
    defer s.closeFile(lock);
    try testing.expect(try s.tryLock(lock));
    try testing.expectEqual(@as(?i64, null), s.readLockPid(lock));

    s.writeLockPid(lock, 1234567);
    try testing.expectEqual(@as(?i64, 1234567), s.readLockPid(lock));
    s.writeLockPid(lock, 42);
    try testing.expectEqual(@as(u64, 3), try s.length(lock));
    try testing.expectEqual(@as(?i64, 42), s.readLockPid(lock));

    s.writeLockPid(lock, 0);
    try testing.expectEqual(@as(?i64, 42), s.readLockPid(lock));
    s.clearLockPid(lock);
    try testing.expectEqual(@as(u64, 0), try s.length(lock));
    try testing.expectEqual(@as(?i64, null), s.readLockPid(lock));
    s.unlock(lock);
}

test "a lock file with bytes that are not a PID reads as no PID" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const s: Storage = .{ .io = testing.io };
    const root = testRoot(&tmp);
    const lock = try s.createFile(root, "lock");
    defer s.closeFile(lock);
    try s.writeAt(lock, "not-a-pid\n", 0);
    try s.sync(lock);
    try testing.expectEqual(@as(?i64, null), s.readLockPid(lock));
}

test "lock pid parsing never panics on arbitrary bytes" {
    try testing.fuzz({}, fuzzLockPid, .{ .corpus = &(.{""} ++ @import("build_options").fuzz_corpus_session_lock_pid.*) });
}

test "every saved input of the session_lock_pid fuzz target starts with the length of the bytes it holds, within its buffer" {
    try testing_corpus.expectSavedSlicesWithin(@import("build_options").fuzz_corpus_session_lock_pid, lock_pid_buffer_bytes);
}

const lock_pid_buffer_bytes = 64;

fn fuzzLockPid(_: void, smith: *testing.Smith) anyerror!void {
    var buffer: [lock_pid_buffer_bytes]u8 = undefined;
    const len = smith.slice(&buffer);
    if (parseLockPid(buffer[0..len])) |pid| {
        try testing.expect(pid > 0);
    }
}
