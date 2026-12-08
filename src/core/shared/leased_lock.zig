const std = @import("std");
const builtin = @import("builtin");
const io_mod = @import("io.zig");
const debug_trace = @import("debug_trace.zig");

pub var test_busy_event: std.atomic.Value(?*std.Io.Event) = .init(null);

pub const slack_ms: i64 = 2_000;

pub const Taken = struct { lock: io_mod.TimedAdvisoryLock, stamp_ms: i64 };

pub fn acquire(
    dir: *io_mod.VerifiedDir,
    name: []const u8,
    started: i64,
    wait_ms: i64,
    ops: io_mod.LockOps,
    scope: []const u8,
    label: []const u8,
) !Taken {
    var waited = false;
    while (true) {
        if (io_mod.acquireTimedAdvisoryLockWithOps(dir, name, 0, ops)) |advisory| {
            const now = io_mod.awakeMilliTimestamp();
            writeStamp(advisory.file, now, scope);
            debug_trace.logfDynamic(scope, "{s} lock taken stamp={d} started={d}", .{ label, now, started });
            return .{ .lock = advisory, .stamp_ms = now };
        } else |err| if (err != error.LockBusy) return err;
        const stamp = readStamp(dir, name);
        const now = io_mod.awakeMilliTimestamp();
        if (expired(stamp, started, now, wait_ms)) {
            debug_trace.logfDynamic(scope, "{s} lock given up stamp={?d} started={d} at={d}", .{ label, stamp, started, now });
            return error.LockBusy;
        }
        if (!waited) {
            waited = true;
            debug_trace.logfDynamic(scope, "{s} lock waiting started={d}", .{ label, started });
        }
        if (comptime builtin.is_test) {
            if (test_busy_event.load(.acquire)) |ev| ev.set(io_mod.getIo());
        }
        io_mod.sleep(10 * std.time.ns_per_ms);
    }
}

pub fn restamp(file: std.Io.File, scope: []const u8, label: []const u8) i64 {
    const now = io_mod.awakeMilliTimestamp();
    writeStamp(file, now, scope);
    debug_trace.logfDynamic(scope, "{s} lock stamped stamp={d}", .{ label, now });
    return now;
}

pub fn writeStamp(file: std.Io.File, now_ms: i64, scope: []const u8) void {
    var bytes: [8]u8 = undefined;
    std.mem.writeInt(i64, &bytes, now_ms, .little);
    file.writePositionalAll(io_mod.getIo(), &bytes, 0) catch |err|
        debug_trace.logfDynamic(scope, "lock stamp not written err={s}", .{@errorName(err)});
}

pub fn readStamp(dir: *io_mod.VerifiedDir, name: []const u8) ?i64 {
    const io = io_mod.getIo();
    var file = dir.dir.openFile(io, name, .{
        .mode = .read_only,
        .allow_directory = false,
        .follow_symlinks = false,
        .resolve_beneath = true,
    }) catch return null;
    defer file.close(io);
    var bytes: [8]u8 = undefined;
    const n = file.readPositionalAll(io, &bytes, 0) catch return null;
    if (n != bytes.len) return null;
    return std.mem.readInt(i64, &bytes, .little);
}

pub fn stampFrom(stamp_ms: ?i64, started_ms: i64, now_ms: i64) i64 {
    const t = stamp_ms orelse return started_ms;
    return if (t > started_ms and t <= now_ms) t else started_ms;
}

pub fn expired(stamp_ms: ?i64, started_ms: i64, now_ms: i64, wait_ms: i64) bool {
    return now_ms -| stampFrom(stamp_ms, started_ms, now_ms) >= wait_ms;
}

const testing = std.testing;
