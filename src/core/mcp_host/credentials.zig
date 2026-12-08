const std = @import("std");
const builtin = @import("builtin");
const io_mod = @import("../shared/io.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const native_keychain = @import("../hosts/native_keychain.zig");
const leased_lock = @import("../shared/leased_lock.zig");
const secret = @import("../auth/secret.zig");
const json_decode = @import("../shared/json_decode.zig");

const Allocator = std.mem.Allocator;

const file_name = "credentials-v3.json";
const lock_file_name = "credentials-v3.lock";
const lock_deadline_ms: u64 = 2_000;
const call_budget_ms: i64 = native_keychain.keychain_call_ms;
const hold_slack_ms: i64 = leased_lock.slack_ms;
const max_store_bytes: usize = 1024 * 1024;

pub const Backend = enum { keychain, file };

pub const Key = struct {
    name: []const u8,
    url: []const u8,
    workspace: ?[]const u8 = null,
    mod_name: ?[]const u8 = null,

    fn matches(k: Key, e: Entry) bool {
        return optEql(k.workspace, e.workspace) and optEql(k.mod_name, e.mod_name) and std.mem.eql(u8, e.name, k.name) and std.mem.eql(u8, e.url, k.url);
    }

    fn optEql(a: ?[]const u8, b: ?[]const u8) bool {
        return if (a) |av| (if (b) |bv| std.mem.eql(u8, av, bv) else false) else b == null;
    }
};

pub const Store = struct {
    home: []const u8,
    backend: Backend,

    pub fn detect(alloc: Allocator, home: []const u8) Store {
        const keychain = builtin.target.os.tag == .macos and !native_keychain.isDisabled() and
            (native_keychain.userDefaultKeychainAvailable(alloc) catch false);
        return .{ .home = home, .backend = if (keychain) .keychain else .file };
    }

    pub fn place(s: Store) []const u8 {
        return switch (s.backend) {
            .file => "~/" ++ profile_paths.root_dir_name ++ "/" ++ profile_paths.mcp_credentials_dir_name ++ "/" ++ file_name,
            .keychain => "the Keychain item " ++ native_keychain.mcp_host_credentials_service_name,
        };
    }

    pub fn writeFailure(s: Store, buffer: []u8, err: anyerror) []const u8 {
        return std.mem.print(buffer, "{s} couldn't be written: {s}", .{ s.place(), cause(err, "write") }) catch "the saved MCP sign-ins couldn't be written";
    }

    pub fn readFailure(s: Store, buffer: []u8, err: anyerror) []const u8 {
        return std.mem.print(buffer, "{s} couldn't be read: {s}", .{ s.place(), cause(err, "read") }) catch "the saved MCP sign-ins couldn't be read";
    }

    fn cause(err: anyerror, comptime verb: []const u8) []const u8 {
        return switch (err) {
            error.CredentialStoreUnreadable, error.StreamTooLong => "a newer fx saved it, or it's damaged",
            error.LockBusy => "another fx kept it busy",
            error.AccessDenied => "fx isn't allowed to " ++ verb ++ " it",
            error.PrivateStatePermissionsUnsupported => "its permissions let others read it, or fx can't make them private",
            error.DurablePathUnsafe => "it isn't a plain file",
            error.NoSpaceLeft, error.DiskQuota => "the disk is full",
            error.ReadOnlyFileSystem => "its disk is read-only",
            error.KeychainReadFailed, error.KeychainWriteFailed, error.KeychainDeleteFailed => "the Keychain refused it or didn't answer",
            else => @errorName(err),
        };
    }

    pub fn get(s: Store, alloc: Allocator, key: Key) !?[]u8 {
        return s.lookup(alloc, key) catch |err| switch (err) {
            error.CredentialStoreUnreadable => null,
            else => err,
        };
    }

    pub fn lookup(s: Store, alloc: Allocator, key: Key) !?[]u8 {
        var locked = try s.lock();
        defer locked.release();
        var doc = try s.read(alloc, &locked);
        defer doc.deinit(alloc);
        const i = doc.find(key) orelse return null;
        return try alloc.dupe(u8, doc.entries.items[i].credential);
    }

    pub fn snapshot(s: Store, alloc: Allocator) !Snapshot {
        var locked = try s.lock();
        defer locked.release();
        return .{ .doc = try s.read(alloc, &locked) };
    }

    pub fn check(s: Store, alloc: Allocator) !void {
        var locked = try s.lock();
        defer locked.release();
        var doc = try s.read(alloc, &locked);
        doc.deinit(alloc);
    }

    pub fn put(s: Store, alloc: Allocator, key: Key, credential: []const u8) !void {
        var locked = try s.lock();
        defer locked.release();
        var doc = try s.read(alloc, &locked);
        defer doc.deinit(alloc);
        if (doc.find(key)) |i| {
            const entry = &doc.entries.items[i];
            const copy = try alloc.dupe(u8, credential);
            secret.zeroAndFree(alloc, entry.credential);
            entry.credential = copy;
        } else {
            try doc.entries.ensureUnusedCapacity(alloc, 1);
            doc.entries.appendAssumeCapacity(try Entry.of(alloc, key, credential));
        }
        try s.write(alloc, &locked, doc);
    }

    pub fn remove(s: Store, alloc: Allocator, key: Key) !bool {
        var locked = try s.lock();
        defer locked.release();
        var doc = try s.read(alloc, &locked);
        defer doc.deinit(alloc);
        const i = doc.find(key) orelse return false;
        var entry = doc.entries.orderedRemove(i);
        entry.deinit(alloc);
        try s.write(alloc, &locked, doc);
        return true;
    }

    pub fn removeIfSame(s: Store, alloc: Allocator, key: Key, own: [32]u8) !bool {
        var locked = try s.lock();
        defer locked.release();
        var doc = try s.read(alloc, &locked);
        defer doc.deinit(alloc);
        const i = doc.find(key) orelse return false;
        if (!std.mem.eql(u8, &digest(doc.entries.items[i].credential), &own)) return false;
        var entry = doc.entries.orderedRemove(i);
        entry.deinit(alloc);
        try s.write(alloc, &locked, doc);
        return true;
    }

    pub fn tryRefreshLock(s: Store, key: Key) !?Locked {
        var dir = try s.openDir();
        errdefer dir.close();
        const name = refreshLockName(key);
        const advisory = io_mod.acquireTimedAdvisoryLock(&dir, &name, 0) catch |err| switch (err) {
            error.LockBusy => {
                dir.close();
                return null;
            },
            else => return err,
        };
        const now = io_mod.awakeMilliTimestamp();
        leased_lock.writeStamp(advisory.file, now, "mcp");
        debug_trace.logf("mcp", "MCP refresh lock taken stamp={d}", .{now});
        return .{ .dir = dir, .lock = advisory, .lease = .{ .kind = .refresh, .stamp_ms = now } };
    }

    pub fn refreshHolderStopped(s: Store, key: Key, started_ms: i64, step_ms: i64) bool {
        var dir = s.openDir() catch return true;
        defer dir.close();
        const name = refreshLockName(key);
        return refreshWaitExpired(leased_lock.readStamp(&dir, &name), leased_lock.readStamp(&dir, lock_file_name), started_ms, io_mod.awakeMilliTimestamp(), step_ms);
    }

    pub const Locked = struct {
        dir: io_mod.VerifiedDir,
        lock: io_mod.TimedAdvisoryLock,
        lease: ?Lease = null,

        pub const Lease = struct { kind: enum { store, refresh }, stamp_ms: i64 };

        pub fn restamp(l: *Locked) void {
            const lease = if (l.lease) |*lease| lease else return;
            lease.stamp_ms = leased_lock.restamp(l.lock.file, "mcp", switch (lease.kind) {
                .store => "MCP store",
                .refresh => "MCP refresh",
            });
        }

        pub fn release(l: *Locked) void {
            if (l.lease) |lease| debug_trace.logf("mcp", "MCP {s} lock released stamp={d} at={d}", .{
                @tagName(lease.kind),
                lease.stamp_ms,
                io_mod.awakeMilliTimestamp(),
            });
            l.lock.release();
            l.dir.close();
        }
    };

    fn openDir(s: Store) !io_mod.VerifiedDir {
        var home = io_mod.VerifiedDir{ .dir = try std.Io.Dir.openDirAbsolute(io_mod.getIo(), profile_paths.rootParent(s.home), .{ .iterate = true }) };
        defer home.close();
        var root = try io_mod.openOrCreateVerifiedPrivateDir(&home, profile_paths.rootName());
        defer root.close();
        return io_mod.openOrCreateVerifiedPrivateDir(&root, profile_paths.mcp_credentials_dir_name);
    }

    fn lock(s: Store) !Locked {
        var dir = try s.openDir();
        errdefer dir.close();
        if (s.backend == .file) return .{
            .dir = dir,
            .lock = try io_mod.acquireTimedAdvisoryLock(&dir, lock_file_name, lock_deadline_ms),
        };
        const taken = try leased_lock.acquire(&dir, lock_file_name, io_mod.awakeMilliTimestamp(), call_budget_ms + hold_slack_ms, .{}, "mcp", "MCP store");
        return .{ .dir = dir, .lock = taken.lock, .lease = .{ .kind = .store, .stamp_ms = taken.stamp_ms } };
    }

    fn read(s: Store, alloc: Allocator, locked: *Locked) !Doc {
        locked.restamp();
        const bytes = (switch (s.backend) {
            .keychain => native_keychain.loadMcpHostCredentials(alloc) catch |err| switch (err) {
                error.KeychainItemNotFound => null,
                else => return err,
            },
            .file => try readFile(alloc, &locked.dir),
        }) orelse return .{};
        defer secret.zeroAndFree(alloc, bytes);
        return Doc.parse(alloc, bytes) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                debug_trace.logf("mcp", "MCP credential store unreadable, left as it is err={s}", .{@errorName(err)});
                return error.CredentialStoreUnreadable;
            },
        };
    }

    fn write(s: Store, alloc: Allocator, locked: *Locked, doc: Doc) !void {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer {
            std.crypto.secureZero(u8, out.writer.buffer);
            out.deinit();
        }
        try doc.encode(&out.writer);
        locked.restamp();
        switch (s.backend) {
            .keychain => try native_keychain.storeMcpHostCredentials(out.written()),
            .file => try io_mod.durableReplaceVerified(alloc, &locked.dir, file_name, out.written()),
        }
    }
};

fn refreshWaitExpired(refresh_ms: ?i64, store_ms: ?i64, started_ms: i64, now_ms: i64, step_ms: i64) bool {
    const step_over = leased_lock.stampFrom(refresh_ms, started_ms, now_ms) +| step_ms;
    const lease_over = leased_lock.stampFrom(store_ms, started_ms, now_ms) +| (call_budget_ms + hold_slack_ms);
    return now_ms >= @max(step_over, lease_over) +| hold_slack_ms;
}

pub fn digest(bytes: []const u8) [32]u8 {
    var out: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &out, .{});
    return out;
}

const refresh_lock_prefix = "refresh-v3-";
const refresh_lock_suffix = ".lock";
const RefreshLockName = [refresh_lock_prefix.len + 16 + refresh_lock_suffix.len]u8;

fn refreshLockName(key: Key) RefreshLockName {
    var h: std.crypto.hash.sha2.Sha256 = .init(.{});
    for ([_][]const u8{ key.name, key.url, key.workspace orelse "" }) |part| {
        h.update(part);
        h.update(&.{0});
    }
    if (key.mod_name) |mod_name| {
        h.update(mod_name);
        h.update(&.{0});
    }
    var d: [32]u8 = undefined;
    h.final(&d);
    var name: RefreshLockName = undefined;
    @memcpy(name[0..refresh_lock_prefix.len], refresh_lock_prefix);
    @memcpy(name[refresh_lock_prefix.len..][0..16], &std.fmt.bytesToHex(d[0..8].*, .lower));
    @memcpy(name[refresh_lock_prefix.len + 16 ..], refresh_lock_suffix);
    return name;
}

pub const Snapshot = struct {
    doc: Doc,

    pub fn get(s: *const Snapshot, key: Key) ?[]const u8 {
        const i = s.doc.find(key) orelse return null;
        return s.doc.entries.items[i].credential;
    }

    pub fn deinit(s: *Snapshot, alloc: Allocator) void {
        s.doc.deinit(alloc);
        s.* = undefined;
    }
};

fn readFile(alloc: Allocator, dir: *io_mod.VerifiedDir) !?[]u8 {
    var file = io_mod.openExistingReadOnlyRegularFile(dir.dir, file_name, .no_follow) catch |err| switch (err) {
        error.FileNotFound => return null,
        error.DurablePathUnsafe => {
            debug_trace.logf("mcp", "MCP credential store isn't a regular file, left as it is", .{});
            return error.CredentialStoreUnreadable;
        },
        else => return err,
    };
    defer file.close(io_mod.getIo());
    return try io_mod.readFileToEnd(alloc, &file, max_store_bytes);
}

const Entry = struct {
    name: []u8,
    url: []u8,
    workspace: ?[]u8 = null,
    mod_name: ?[]u8 = null,
    credential: []u8,

    fn of(alloc: Allocator, key: Key, credential: []const u8) Allocator.Error!Entry {
        const name = try alloc.dupe(u8, key.name);
        errdefer alloc.free(name);
        const url = try alloc.dupe(u8, key.url);
        errdefer alloc.free(url);
        const workspace = if (key.workspace) |w| try alloc.dupe(u8, w) else null;
        errdefer if (workspace) |w| alloc.free(w);
        const mod_name = if (key.mod_name) |m| try alloc.dupe(u8, m) else null;
        errdefer if (mod_name) |m| alloc.free(m);
        return .{ .name = name, .url = url, .workspace = workspace, .mod_name = mod_name, .credential = try alloc.dupe(u8, credential) };
    }

    fn deinit(e: *Entry, alloc: Allocator) void {
        alloc.free(e.name);
        alloc.free(e.url);
        if (e.workspace) |w| alloc.free(w);
        if (e.mod_name) |m| alloc.free(m);
        secret.zeroAndFree(alloc, e.credential);
    }
};

const Doc = struct {
    entries: std.ArrayList(Entry) = .empty,

    fn deinit(d: *Doc, alloc: Allocator) void {
        for (d.entries.items) |*e| e.deinit(alloc);
        d.entries.deinit(alloc);
    }

    fn encode(d: *const Doc, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try std.json.Stringify.value(.{ .version = 2, .servers = d.entries.items }, .{ .emit_null_optional_fields = false }, w);
    }

    fn find(d: *const Doc, key: Key) ?usize {
        for (d.entries.items, 0..) |e, i| if (key.matches(e)) return i;
        return null;
    }

    fn parse(alloc: Allocator, bytes: []const u8) !Doc {
        const Saved = struct {
            version: u32,
            servers: []const struct { name: json_decode.Text, url: json_decode.Text, workspace: ?[]const u8 = null, mod_name: ?json_decode.Text = null, credential: json_decode.Text },
        };
        var arena: std.heap.ArenaAllocator = .init(alloc);
        defer arena.deinit();
        const saved = try json_decode.parseFromSliceLeaky(Saved, arena.allocator(), bytes, .{ .ignore_unknown_fields = true });
        if (saved.version != 1 and saved.version != 2) return error.UnsupportedVersion;
        var doc: Doc = .{};
        errdefer doc.deinit(alloc);
        try doc.entries.ensureTotalCapacity(alloc, saved.servers.len);
        for (saved.servers) |entry| {
            const mod_name = if (entry.mod_name) |name| name.text else null;
            doc.entries.appendAssumeCapacity(try Entry.of(alloc, .{ .name = entry.name.text, .url = entry.url.text, .workspace = entry.workspace, .mod_name = mod_name }, entry.credential.text));
            std.crypto.secureZero(u8, @constCast(entry.credential.text));
        }
        return doc;
    }
};

const testing = std.testing;

extern "c" fn mkfifo(path: [*:0]const u8, mode: std.c.mode_t) c_int;
