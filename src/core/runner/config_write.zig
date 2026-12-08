const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const config = @import("config.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const io_mod = @import("../shared/io.zig");
const local_time = @import("../shared/local_time.zig");
const remote_slot = @import("remote_slot.zig");
const setup = @import("setup.zig");

pub const lock_wait_ms: u64 = 60 * 1000;

pub const stale_temp_age_s: i64 = 60 * 60;

const sandbox_name = "sandbox";
const config_name = "config.json";
const lock_name = "config.lock";
const temp_prefix = ".config.json.tmp.";
const symlink_text = "{s} is a symbolic link; fx does not write through links. Replace it with a regular file, or add the remote section by hand.";

pub const Paths = struct {
    fx_home: []const u8,
    home: []const u8,
};

pub fn writeRemote(
    alloc: std.mem.Allocator,
    paths: Paths,
    loaded: config.Fingerprint,
    loaded_remote: ?remote_slot.Destination,
    destination: setup.Destination,
    cancel_flag: *const std.atomic.Value(bool),
    now_s: i64,
) setup.WriteResult {
    return writeWithLockLimit(alloc, paths, loaded, loaded_remote, destination, cancel_flag, now_s, lock_wait_ms);
}

fn writeWithLockLimit(
    alloc: std.mem.Allocator,
    paths: Paths,
    loaded: config.Fingerprint,
    loaded_remote: ?remote_slot.Destination,
    destination: setup.Destination,
    cancel_flag: *const std.atomic.Value(bool),
    now_s: i64,
    lock_limit_ms: u64,
) setup.WriteResult {
    const result = writeLocked(alloc, paths, loaded, loaded_remote, destination, cancel_flag, now_s, lock_limit_ms);
    traceResult(result);
    return result;
}

fn writeLocked(
    alloc: std.mem.Allocator,
    paths: Paths,
    loaded: config.Fingerprint,
    loaded_remote: ?remote_slot.Destination,
    destination: setup.Destination,
    cancel_flag: *const std.atomic.Value(bool),
    now_s: i64,
    lock_limit_ms: u64,
) setup.WriteResult {
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const confirmed_at = isoTime(arena, now_s) catch return failed(.write_failed);

    const zio = io_mod.getIo();
    var home_dir = io_mod.openDirAbsoluteNoFollow(paths.fx_home, .{ .iterate = true }) catch return failed(.write_failed);
    defer home_dir.close(zio);
    var sandbox = io_mod.openOrCreateVerifiedPrivateDirFromDir(home_dir, sandbox_name) catch return failed(.write_failed);
    defer sandbox.close();

    var lock = io_mod.acquireTimedAdvisoryLockCancellable(&sandbox, lock_name, lock_limit_ms, cancel_flag) catch |err| return switch (err) {
        error.LockBusy => failed(.write_lock_busy),
        error.Cancelled => .canceled,
        else => failed(.write_failed),
    };
    defer lock.release();

    return writeUnderLock(alloc, arena, paths, loaded, loaded_remote, destination, &sandbox, confirmed_at, now_s);
}

fn writeUnderLock(
    alloc: std.mem.Allocator,
    arena: std.mem.Allocator,
    paths: Paths,
    loaded: config.Fingerprint,
    loaded_remote: ?remote_slot.Destination,
    destination: setup.Destination,
    sandbox: *io_mod.VerifiedDir,
    confirmed_at: []const u8,
    now_s: i64,
) setup.WriteResult {
    const config_path = std.Io.Dir.path.join(arena, &.{ paths.fx_home, sandbox_name, config_name }) catch return failed(.write_failed);
    if (isSymbolicLink(sandbox)) return invalid(alloc, symlink_text, .{config_path});

    const text = readConfigText(arena, sandbox) catch |err| switch (err) {
        error.OutOfMemory => return failed(.write_failed),
        else => return invalid(alloc, "{s}: could not be read: {s}", .{ config_path, @errorName(err) }),
    };

    var diagnostic: config.Diagnostic = .{};
    var current: config.Config = .{};
    if (text) |bytes| {
        current = config.parse(arena, bytes, paths.home, &diagnostic) catch |err| switch (err) {
            error.OutOfMemory => return failed(.write_failed),
            error.InvalidSandboxConfig => return invalid(alloc, "{s}: {s}", .{ config_path, diagnostic.message }),
        };
    }

    const fingerprint = config.fingerprintWithoutRemote(arena, text) catch |err| switch (err) {
        error.OutOfMemory => return failed(.write_failed),
        error.InvalidSandboxConfig => return invalid(alloc, "{s}: the keys could not be read", .{config_path}),
    };
    if (!std.mem.eql(u8, &fingerprint, &loaded)) return .config_changed;

    if (current.remote) |remote| {
        const has_loaded_remote = if (loaded_remote) |known|
            sameIds(remote.team_id, remote.project_id, remote.user_id, known.team_id, known.project_id, known.user_id)
        else
            false;
        if (!has_loaded_remote) {
            const same = sameIds(remote.team_id, remote.project_id, remote.user_id, destination.team.id, destination.project.id, destination.user_id);
            return if (same) .kept else .config_changed;
        }
    }

    const bytes = configWithRemote(arena, text, destination, confirmed_at) catch |err| switch (err) {
        error.OutOfMemory => return failed(.write_failed),
        error.InvalidSandboxConfig => return invalid(alloc, "{s}: the keys could not be read", .{config_path}),
    };
    var check: config.Diagnostic = .{};
    _ = config.parse(arena, bytes, paths.home, &check) catch return failed(.write_failed);

    io_mod.durableReplaceVerified(arena, sandbox, config_name, bytes) catch return failed(.write_failed);
    removeStaleTemps(sandbox, temp_prefix, now_s);
    return .written;
}

fn sameIds(team_a: []const u8, project_a: []const u8, user_a: []const u8, team_b: []const u8, project_b: []const u8, user_b: []const u8) bool {
    return std.mem.eql(u8, team_a, team_b) and
        std.mem.eql(u8, project_a, project_b) and
        std.mem.eql(u8, user_a, user_b);
}

fn isSymbolicLink(sandbox: *io_mod.VerifiedDir) bool {
    const stat = sandbox.dir.statFile(io_mod.getIo(), config_name, .{ .follow_symlinks = false }) catch return false;
    return stat.kind == .sym_link;
}

fn invalid(alloc: std.mem.Allocator, comptime format: []const u8, args: anytype) setup.WriteResult {
    const message = alloc.print(format, args) catch return failed(.write_failed);
    return .{ .invalid = message };
}

const WithRemoteError = error{ OutOfMemory, InvalidSandboxConfig };

fn configWithRemote(
    arena: std.mem.Allocator,
    text: ?[]const u8,
    destination: setup.Destination,
    confirmed_at: []const u8,
) WithRemoteError![]const u8 {
    var root: std.json.Value = .{ .object = .empty };
    if (text) |bytes| {
        root = std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidSandboxConfig,
        };
    }
    if (root != .object) return error.InvalidSandboxConfig;
    try root.object.put(arena, "remote", try remoteValue(arena, destination, confirmed_at));

    var out: std.Io.Writer.Allocating = .init(arena);
    std.json.Stringify.value(root, .{ .whitespace = .indent_2 }, &out.writer) catch return error.OutOfMemory;
    out.writer.writeByte('\n') catch return error.OutOfMemory;
    return out.written();
}

fn remoteValue(
    arena: std.mem.Allocator,
    destination: setup.Destination,
    confirmed_at: []const u8,
) std.mem.Allocator.Error!std.json.Value {
    var remote: std.json.ObjectMap = .empty;
    try remote.put(arena, "backend", .{ .string = "vercel" });
    try remote.put(arena, "team_id", .{ .string = destination.team.id });
    try remote.put(arena, "team_slug", .{ .string = destination.team.slug });
    try remote.put(arena, "project_id", .{ .string = destination.project.id });
    try remote.put(arena, "project_name", .{ .string = destination.project.name });
    try remote.put(arena, "user_id", .{ .string = destination.user_id });
    try remote.put(arena, "confirmed_at", .{ .string = confirmed_at });
    return .{ .object = remote };
}

fn readConfigText(arena: std.mem.Allocator, sandbox: *io_mod.VerifiedDir) !?[]const u8 {
    var file = io_mod.openExistingReadOnlyRegularFile(sandbox.dir, config_name, .no_follow) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer file.close(io_mod.getIo());
    return try io_mod.readFileToEnd(arena, &file, config.max_bytes);
}

pub fn removeStaleTemps(dir: *io_mod.VerifiedDir, prefix: []const u8, now_s: i64) void {
    const zio = io_mod.getIo();
    const cutoff_s = now_s - stale_temp_age_s;
    var entries = dir.dir.iterate();
    while (entries.next(zio) catch null) |entry| {
        if (!std.mem.startsWith(u8, entry.name, prefix)) continue;
        const stat = dir.dir.statFile(zio, entry.name, .{ .follow_symlinks = false }) catch continue;
        if (stat.kind != .file or stat.nlink != 1) continue;
        if (stat.mtime.toSeconds() > cutoff_s) continue;
        dir.dir.deleteFile(zio, entry.name) catch continue;
    }
}

pub fn isoTime(arena: std.mem.Allocator, now_s: i64) ![]const u8 {
    if (now_s > @divFloor(local_time.max_timestamp_ms, 1000)) return error.InvalidClock;
    const secs = std.math.cast(u64, now_s) orelse return error.InvalidClock;
    const epoch = std.time.epoch.EpochSeconds{ .secs = secs };
    const day = epoch.getDaySeconds();
    const year_day = epoch.getEpochDay().calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    return fmt_rt.allocPrint(arena, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{
        year_day.year,
        @backingInt(month_day.month),
        month_day.day_index + 1,
        day.getHoursIntoDay(),
        day.getMinutesIntoHour(),
        day.getSecondsIntoMinute(),
    });
}

fn failed(reason: setup.Reason) setup.WriteResult {
    return .{ .failed = reason };
}

fn traceResult(result: setup.WriteResult) void {
    switch (result) {
        .failed => |reason| debug_trace.logf("config", "event=remote_write outcome=failed reason={s}", .{@tagName(reason)}),
        else => debug_trace.logf("config", "event=remote_write outcome={s}", .{@tagName(result)}),
    }
}

const testing = std.testing;

const test_now_s: i64 = 1_800_000_000;

const Racer = struct {
    alloc: std.mem.Allocator,
    paths: Paths,
    loaded: config.Fingerprint,
    loaded_remote: ?remote_slot.Destination = null,
    destination: setup.Destination,
    cancel: std.atomic.Value(bool) = .init(false),
    result: setup.WriteResult = .written,

    fn run(self: *Racer) void {
        self.result = writeRemote(self.alloc, self.paths, self.loaded, self.loaded_remote, self.destination, &self.cancel, test_now_s);
    }
};

const CancelWait = struct {
    alloc: std.mem.Allocator,
    paths: Paths,
    loaded: config.Fingerprint,
    destination: setup.Destination,
    cancel: std.atomic.Value(bool) = .init(false),
    entered: std.Io.Event = .unset,
    result: setup.WriteResult = .written,

    fn run(self: *CancelWait) void {
        self.entered.set(io_mod.getIo());
        self.result = writeWithLockLimit(self.alloc, self.paths, self.loaded, null, self.destination, &self.cancel, test_now_s, 5000);
    }
};
