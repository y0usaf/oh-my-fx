const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const io_mod = @import("../shared/io.zig");
const session_child_store = @import("session_child_store.zig");

const Allocator = std.mem.Allocator;

pub const relative_dir = "artifacts/web-fetch";
pub const default_max_bytes: usize = 50 * 1024 * 1024;
pub const default_max_files: usize = 1024;

pub const Limits = struct {
    max_bytes: usize = default_max_bytes,
    max_files: usize = default_max_files,
};

pub const Artifact = struct {
    handle: []u8,
    mime_type: []u8,
    byte_count: usize,
    retention_scope: []const u8 = "session",
    display_path: []u8,

    pub fn deinit(self: *Artifact, alloc: Allocator) void {
        alloc.free(self.handle);
        alloc.free(self.mime_type);
        alloc.free(self.display_path);
        self.* = undefined;
    }
};

pub const Store = struct {
    allocator: Allocator,
    dir: []u8,
    store_id: []u8,
    limits: Limits,
    mutex: std.Io.Mutex = .init,
    ready: bool = false,
    used_bytes: usize = 0,
    file_count: usize = 0,
    blobs: ?session_child_store.SessionChildCapability = null,

    pub fn init(alloc: Allocator, session_dir: []const u8) !Store {
        return initWithLimits(alloc, session_dir, .{});
    }

    pub fn initBlobs(alloc: Allocator, capability: *const session_child_store.SessionChildCapability, session_id: []const u8) !Store {
        std.debug.assert(capability.holdsBlobs());
        var owned = try capability.duplicate(alloc);
        errdefer owned.deinit();
        const dir = try alloc.dupe(u8, "");
        errdefer alloc.free(dir);
        const store_id = try fmt_rt.allocPrint(alloc, "sessions-v2:{s}", .{session_id});
        return .{
            .allocator = alloc,
            .dir = dir,
            .store_id = store_id,
            .limits = .{},
            .ready = true,
            .blobs = owned,
        };
    }

    pub fn initWithLimits(alloc: Allocator, session_dir: []const u8, limits: Limits) !Store {
        const dir = try std.Io.Dir.path.join(alloc, &.{ session_dir, relative_dir });
        errdefer alloc.free(dir);
        const store_id = try alloc.dupe(u8, dir);

        return .{
            .allocator = alloc,
            .dir = dir,
            .store_id = store_id,
            .limits = limits,
        };
    }

    pub fn deinit(self: *Store) void {
        if (self.blobs) |*capability| capability.deinit();
        self.allocator.free(self.dir);
        self.allocator.free(self.store_id);
        self.* = undefined;
    }

    pub fn id(self: *const Store) []const u8 {
        return self.store_id;
    }

    pub fn write(self: *Store, alloc: Allocator, mime_type: []const u8, bytes: []const u8) !Artifact {
        const ext = extensionForMime(mime_type);
        if (self.blobs) |*capability| return self.writeBlob(alloc, capability, ext, mime_type, bytes);
        const handle = try makeHandle(alloc, ext);
        return try self.writeWithOwnedHandle(alloc, handle, mime_type, bytes);
    }

    fn writeBlob(
        self: *Store,
        alloc: Allocator,
        capability: *session_child_store.SessionChildCapability,
        ext: []const u8,
        mime_type: []const u8,
        bytes: []const u8,
    ) !Artifact {
        try self.reserve(bytes.len);
        var committed = false;
        errdefer if (!committed) self.rollback(bytes.len);
        const hash = try capability.putBlob(bytes);
        const handle = try fmt_rt.allocPrint(alloc, "artifact-{s}.{s}", .{ &hash, ext });
        errdefer alloc.free(handle);
        const display_path = try capability.blobPath(alloc, .browser_artifacts, handle);
        errdefer alloc.free(display_path);
        const normalized_mime = try normalizedMime(alloc, mime_type);
        committed = true;
        return .{
            .handle = handle,
            .mime_type = normalized_mime,
            .byte_count = bytes.len,
            .display_path = display_path,
        };
    }

    pub fn read(self: *Store, alloc: Allocator, handle: []const u8, max_bytes: usize) ![]u8 {
        if (self.blobs) |*capability| {
            try validateHandle(handle);
            return capability.readBlob(alloc, .browser_artifacts, handle, max_bytes) catch |err| switch (err) {
                error.BlobNotFound => error.ArtifactNotFound,
                error.BlobTooLarge => error.StreamTooLong,
                else => err,
            };
        }
        try validateHandle(handle);
        var dir = self.openStoreDir() catch |err| switch (err) {
            error.FileNotFound => return error.ArtifactNotFound,
            else => return err,
        };
        defer dir.close(io_mod.getIo());
        var file = try openArtifactFile(dir, handle);
        defer file.close(io_mod.getIo());
        return io_mod.readFileToEnd(alloc, &file, max_bytes);
    }

    fn openStoreDir(self: *const Store) !std.Io.Dir {
        const zio = io_mod.getIo();
        const artifacts_path = std.Io.Dir.path.dirname(self.dir) orelse return error.CorruptArtifactStore;
        const session_path = std.Io.Dir.path.dirname(artifacts_path) orelse return error.CorruptArtifactStore;
        var session = try std.Io.Dir.openDirAbsolute(zio, session_path, .{});
        defer session.close(zio);
        var artifacts = try openManagedChild(session, std.Io.Dir.path.basename(artifacts_path));
        defer artifacts.close(zio);
        return openManagedChild(artifacts, std.Io.Dir.path.basename(self.dir));
    }

    fn openArtifactFile(dir: std.Io.Dir, handle: []const u8) !std.Io.File {
        return io_mod.openExistingReadOnlyRegularFile(dir, handle, .no_follow) catch |err| switch (err) {
            error.FileNotFound => return error.ArtifactNotFound,
            error.DurablePathUnsafe => return error.CorruptArtifactStore,
            else => return err,
        };
    }

    pub fn contains(self: *Store, handle: []const u8) !bool {
        try validateHandle(handle);
        if (self.blobs) |*capability| {
            const path = capability.blobPath(self.allocator, .browser_artifacts, handle) catch |err| return switch (err) {
                error.BlobNotFound => false,
                else => err,
            };
            self.allocator.free(path);
            return true;
        }
        var dir = self.openStoreDir() catch |err| switch (err) {
            error.FileNotFound => return false,
            else => return err,
        };
        defer dir.close(io_mod.getIo());
        var iter = dir.iterate();
        while (try iter.next(io_mod.getIo())) |entry| {
            if (!std.mem.eql(u8, entry.name, handle)) continue;
            return switch (entry.kind) {
                .file => true,
                .sym_link => error.CorruptArtifactStore,
                else => error.CorruptArtifactStore,
            };
        }
        return false;
    }

    fn reconcile(self: *Store) !void {
        var dir = try self.openStoreDir();
        defer dir.close(io_mod.getIo());

        var used_bytes: usize = 0;
        var file_count: usize = 0;
        var iter = dir.iterate();
        while (try iter.next(io_mod.getIo())) |entry| {
            if (isTempName(entry.name)) {
                try dir.deleteFile(io_mod.getIo(), entry.name);
                continue;
            }

            switch (entry.kind) {
                .file => {},
                .sym_link => return error.CorruptArtifactStore,
                else => return error.CorruptArtifactStore,
            }
            try validateHandle(entry.name);
            const stat = try dir.statFile(io_mod.getIo(), entry.name, .{ .follow_symlinks = false });
            if (stat.kind != .file) return error.CorruptArtifactStore;
            used_bytes = checkedAdd(used_bytes, stat.size) catch return error.ArtifactQuotaExceeded;
            file_count += 1;
            if (used_bytes > self.limits.max_bytes or file_count > self.limits.max_files) {
                return error.ArtifactQuotaExceeded;
            }
        }

        self.used_bytes = used_bytes;
        self.file_count = file_count;
    }

    fn writeWithHandleForTest(self: *Store, alloc: Allocator, handle: []const u8, mime_type: []const u8, bytes: []const u8) !Artifact {
        return try self.writeWithOwnedHandle(alloc, try alloc.dupe(u8, handle), mime_type, bytes);
    }

    fn writeWithOwnedHandle(self: *Store, alloc: Allocator, handle: []u8, mime_type: []const u8, bytes: []const u8) !Artifact {
        errdefer alloc.free(handle);
        try validateHandle(handle);
        try self.ensureReady();

        const normalized_mime = try normalizedMime(alloc, mime_type);
        errdefer alloc.free(normalized_mime);
        const display_path = try self.pathForHandle(alloc, handle);
        errdefer alloc.free(display_path);
        const temp_name = try alloc.print("{s}.tmp.{d}", .{ handle, io_mod.nanoTimestamp() });
        defer alloc.free(temp_name);
        const zio = io_mod.getIo();
        var dir = try self.openStoreDir();
        defer dir.close(zio);

        try self.reserve(bytes.len);
        var committed = false;
        errdefer if (!committed) self.rollback(bytes.len);

        var cleanup_temp = false;
        defer if (cleanup_temp) dir.deleteFile(zio, temp_name) catch {};

        {
            var file = try dir.createFile(zio, temp_name, .{ .exclusive = true });
            cleanup_temp = true;
            defer file.close(zio);
            try file.writeStreamingAll(zio, bytes);
            try file.sync(zio);
        }

        try std.Io.Dir.rename(dir, temp_name, dir, handle, zio);
        cleanup_temp = false;
        committed = true;

        return .{
            .handle = handle,
            .mime_type = normalized_mime,
            .byte_count = bytes.len,
            .display_path = display_path,
        };
    }

    fn reserve(self: *Store, byte_count: usize) !void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (byte_count > self.limits.max_bytes) return error.ArtifactQuotaExceeded;
        if (self.used_bytes > self.limits.max_bytes - byte_count) return error.ArtifactQuotaExceeded;
        if (self.file_count >= self.limits.max_files) return error.ArtifactFileCapExceeded;
        self.used_bytes += byte_count;
        self.file_count += 1;
    }

    fn ensureReady(self: *Store) !void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (self.ready) return;
        const session_dir = std.Io.Dir.path.dirname(self.dir) orelse
            return error.CorruptArtifactStore;
        const root = std.Io.Dir.path.dirname(session_dir) orelse
            return error.CorruptArtifactStore;
        try ensureArtifactDir(root);
        try self.reconcile();
        self.ready = true;
    }

    fn rollback(self: *Store, byte_count: usize) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        self.used_bytes -= @min(self.used_bytes, byte_count);
        if (self.file_count > 0) self.file_count -= 1;
    }

    fn pathForHandle(self: *const Store, alloc: Allocator, handle: []const u8) ![]u8 {
        try validateHandle(handle);
        return std.Io.Dir.path.join(alloc, &.{ self.dir, handle });
    }

    fn usedBytesForTest(self: *Store) usize {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        return self.used_bytes;
    }

    fn fileCountForTest(self: *Store) usize {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        return self.file_count;
    }

    fn reserveForTest(self: *Store, byte_count: usize) !void {
        try self.reserve(byte_count);
    }

    fn rollbackForTest(self: *Store, byte_count: usize) void {
        self.rollback(byte_count);
    }
};

fn ensureArtifactDir(session_path: []const u8) !void {
    const zio = io_mod.getIo();
    var session = try std.Io.Dir.openDirAbsolute(zio, session_path, .{ .iterate = true });
    defer session.close(zio);
    var artifacts = try ensureManagedDir(session, "artifacts");
    defer artifacts.close(zio);
    var web_fetch = try ensureManagedDir(artifacts, "web-fetch");
    web_fetch.close(zio);
}

fn ensureManagedDir(parent: std.Io.Dir, child_name: []const u8) !std.Io.Dir {
    const zio = io_mod.getIo();
    for (0..2) |_| {
        var child = openManagedChild(parent, child_name) catch |err| switch (err) {
            error.FileNotFound => {
                parent.createDir(zio, child_name, std.Io.File.Permissions.fromMode(0o700)) catch |create_err| switch (create_err) {
                    error.PathAlreadyExists => continue,
                    error.NotDir, error.SymLinkLoop => return error.CorruptArtifactStore,
                    else => return create_err,
                };
                io_mod.syncVerifiedDir(parent) catch return error.CorruptArtifactStore;
                continue;
            },
            else => return err,
        };
        errdefer child.close(zio);
        child.setPermissions(zio, std.Io.File.Permissions.fromMode(0o700)) catch
            return error.CorruptArtifactStore;
        const stat = try child.stat(zio);
        if (stat.kind != .directory or stat.permissions.toMode() & 0o777 != 0o700) {
            return error.CorruptArtifactStore;
        }
        return child;
    }
    return error.CorruptArtifactStore;
}

fn openManagedChild(parent: std.Io.Dir, child_name: []const u8) !std.Io.Dir {
    return parent.openDir(io_mod.getIo(), child_name, .{
        .iterate = true,
        .follow_symlinks = false,
    }) catch |err| switch (err) {
        error.NotDir, error.SymLinkLoop => return error.CorruptArtifactStore,
        else => return err,
    };
}

fn checkedAdd(a: usize, b: u64) !usize {
    if (b > std.math.maxInt(usize)) return error.Overflow;
    const rhs: usize = @intCast(b);
    if (a > std.math.maxInt(usize) - rhs) return error.Overflow;
    return a + rhs;
}

fn normalizedMime(alloc: Allocator, mime_type: []const u8) ![]u8 {
    const parameter_start = std.mem.findScalar(u8, mime_type, ';') orelse mime_type.len;
    const trimmed = std.mem.trim(u8, mime_type[0..parameter_start], " \t\r\n");
    if (trimmed.len == 0) return alloc.dupe(u8, "application/octet-stream");
    const out = try alloc.alloc(u8, trimmed.len);
    for (trimmed, 0..) |byte, index| out[index] = std.ascii.toLower(byte);
    return out;
}

pub fn extensionForMime(mime_type: []const u8) []const u8 {
    const parameter_start = std.mem.findScalar(u8, mime_type, ';') orelse mime_type.len;
    const trimmed = std.mem.trim(u8, mime_type[0..parameter_start], " \t\r\n");
    if (std.ascii.eqlIgnoreCase(trimmed, "application/pdf")) return "pdf";
    if (std.ascii.eqlIgnoreCase(trimmed, "image/png")) return "png";
    if (std.ascii.eqlIgnoreCase(trimmed, "image/jpeg")) return "jpg";
    if (std.ascii.eqlIgnoreCase(trimmed, "image/gif")) return "gif";
    if (std.ascii.eqlIgnoreCase(trimmed, "image/webp")) return "webp";
    if (std.ascii.eqlIgnoreCase(trimmed, "image/svg+xml")) return "svg";
    if (std.ascii.eqlIgnoreCase(trimmed, "application/zip")) return "zip";
    return "bin";
}

fn makeHandle(alloc: Allocator, extension: []const u8) ![]u8 {
    var random_bytes: [8]u8 = undefined;
    io_mod.getIo().random(&random_bytes);
    const random_hex = std.fmt.bytesToHex(random_bytes, .lower);
    return alloc.print("artifact-{d}-{s}.{s}", .{ io_mod.nanoTimestamp(), &random_hex, extension });
}

fn isTempName(name: []const u8) bool {
    return std.mem.startsWith(u8, name, ".artifact-") or std.mem.find(u8, name, ".tmp.") != null;
}

fn validateHandle(handle: []const u8) !void {
    if (handle.len == 0 or handle.len > 160) return error.InvalidArtifactHandle;
    if (!std.mem.startsWith(u8, handle, "artifact-")) return error.InvalidArtifactHandle;
    if (std.mem.find(u8, handle, "..") != null) return error.InvalidArtifactHandle;
    for (handle) |byte| {
        const ok = std.ascii.isAlphanumeric(byte) or byte == '-' or byte == '.';
        if (!ok) return error.InvalidArtifactHandle;
    }
    if (!hasAllowedExtension(handle)) return error.InvalidArtifactHandle;
}

fn hasAllowedExtension(handle: []const u8) bool {
    inline for (.{ ".pdf", ".png", ".jpg", ".gif", ".webp", ".svg", ".zip", ".bin" }) |ext| {
        if (std.mem.endsWith(u8, handle, ext)) return true;
    }
    return false;
}

fn createFileAbsolute(path: []const u8, bytes: []const u8) !void {
    var file = try std.Io.Dir.createFileAbsolute(io_mod.getIo(), path, .{ .truncate = true });
    defer file.close(io_mod.getIo());
    try file.writeStreamingAll(io_mod.getIo(), bytes);
}
