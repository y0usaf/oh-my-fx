const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const builtin = @import("builtin");
const debug_trace = @import("../shared/debug_trace.zig");
const host_target = @import("../hosts/target.zig");
const io_mod = @import("../shared/io.zig");
const local_time = @import("../shared/local_time.zig");
const profile_paths = @import("../shared/profile_paths.zig");

const testing = std.testing;

pub const Send = struct {
    target_call_id: []const u8,
    attempt: usize,
    review: []const u8,
    model: []const u8,
    payload: []const u8,
    result: []const u8,
    answer: []const u8,
    elapsed_ms: u32,
};

const Line = struct {
    v: u8,
    at_ms: i64,
    target_call_id: []const u8,
    attempt: usize,
    review: []const u8,
    model: []const u8,
    result: []const u8,
    elapsed_ms: u32,
    answer: []const u8,
    payload: []const u8,
};

const format_version: u8 = 1;

var write_mutex: std.Io.Mutex = .init;

pub fn enabled() bool {
    if (comptime host_target.is_wasm) return false;
    return isOn(io_mod.getenv("FX_DEBUG_REVIEW_RECORD"));
}

fn isOn(value: ?[]const u8) bool {
    const text = value orelse return false;
    return std.mem.eql(u8, text, "1");
}

pub fn append(send: Send) void {
    if (comptime host_target.is_wasm) return;
    if (!enabled()) return;
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const zio = io_mod.getIo();

    const home = homeFolder() orelse {
        logDropped(send, "home folder", "NoHomeFolder");
        return;
    };
    const dir_path = profile_paths.reviewRecordsDir(alloc, home) catch |err| {
        logDropped(send, "folder path", @errorName(err));
        return;
    };
    ensureReviewRecordsDir(zio, dir_path) catch |err| {
        logDropped(send, "create folder", @errorName(err));
        return;
    };
    var dir = std.Io.Dir.openDirAbsolute(zio, dir_path, .{}) catch |err| {
        logDropped(send, "open folder", @errorName(err));
        return;
    };
    defer dir.close(zio);
    const at_ms = io_mod.milliTimestamp();
    const file_name = fileNameFor(alloc, at_ms, currentProcessId()) catch |err| {
        logDropped(send, "file name", @errorName(err));
        return;
    };
    appendIn(zio, dir, file_name, send, at_ms) catch |err| {
        logDropped(send, "write", @errorName(err));
    };
}

fn logDropped(send: Send, step: []const u8, err_name: []const u8) void {
    debug_trace.logf(
        "review_record",
        "review record dropped call={s} attempt={d} step={s} err={s}",
        .{ send.target_call_id, send.attempt, step, err_name },
    );
}

fn homeFolder() ?[]const u8 {
    const value = io_mod.homeDir() orelse return null;
    const trimmed = std.mem.trim(u8, value, " \t\r\n");
    return if (trimmed.len > 0) trimmed else null;
}

fn ensureReviewRecordsDir(io: std.Io, path: []const u8) !void {
    if (std.Io.Dir.path.dirname(path)) |parent| try io_mod.makeDirRecursive(parent);
    std.Io.Dir.createDirAbsolute(io, path, .fromMode(0o700)) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };
}

fn fileNameFor(alloc: std.mem.Allocator, at_ms: i64, pid: i64) ![]u8 {
    if (at_ms > local_time.max_timestamp_ms) return error.TimestampOutOfRange;
    const secs: u64 = @intCast(@max(@divFloor(at_ms, 1000), 0));
    const epoch = std.time.epoch.EpochSeconds{ .secs = secs };
    const year_day = epoch.getEpochDay().calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    return fmt_rt.allocPrint(alloc, "{d:0>4}-{d:0>2}-{d:0>2}-{d}.jsonl", .{
        year_day.year,
        @backingInt(month_day.month),
        month_day.day_index + 1,
        pid,
    });
}

fn currentProcessId() i64 {
    if (comptime host_target.is_wasm or builtin.target.os.tag == .windows) return 0;
    return std.c.getpid();
}

fn appendIn(io: std.Io, dir: std.Io.Dir, file_name: []const u8, send: Send, at_ms: i64) !void {
    write_mutex.lockUncancelable(io);
    defer write_mutex.unlock(io);

    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    var line: std.Io.Writer.Allocating = .init(arena.allocator());
    try std.json.Stringify.value(Line{
        .v = format_version,
        .at_ms = at_ms,
        .target_call_id = send.target_call_id,
        .attempt = send.attempt,
        .review = send.review,
        .model = send.model,
        .result = send.result,
        .elapsed_ms = send.elapsed_ms,
        .answer = send.answer,
        .payload = send.payload,
    }, .{}, &line.writer);
    try line.writer.writeByte('\n');

    var file = try dir.createFile(io, file_name, .{
        .truncate = false,
        .permissions = .fromMode(0o600),
    });
    defer file.close(io);
    try file.writePositionalAll(io, line.writer.buffered(), try file.length(io));
}
