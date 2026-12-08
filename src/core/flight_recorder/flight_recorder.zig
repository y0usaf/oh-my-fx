const std = @import("std");
const testing = std.testing;

pub const format = @import("format.zig");
pub const reader = @import("reader.zig");
pub const gaps = @import("gaps.zig");
pub const segment = @import("segment.zig");
const writer = @import("writer.zig");

pub const Result = reader.Result;
pub const read = reader.read;
pub const default_max_session_bytes = writer.max_session_bytes;
pub const default_sync_interval_ms = writer.sync_interval_ms;
pub const wake_state_waiting = writer.wake_state_waiting;

pub const Options = struct {
    folder: std.Io.Dir,
    io: std.Io,
    instance: u64,
    segment_bytes: usize = writer.segment_bytes,
    max_session_bytes: u64 = writer.max_session_bytes,
    sync_interval_ms: u32 = writer.sync_interval_ms,
    fail_prealloc_for_test: bool = false,
    fail_seal_for_test: bool = false,
    fault_once_for_test: ?writer.FaultSite = null,
    on_gap_written_for_test: ?writer.GapHook = null,
    on_switch_gap_for_test: ?writer.SwitchGapHook = null,
    on_seal_scan_for_test: ?writer.SealScanHook = null,
    on_sync_for_test: ?writer.SyncHook = null,
    test_ctx: ?*anyopaque = null,
};

pub const Stats = struct {
    sync_failures: u64,
    evict_failures: u64,
    seal_failures: u64,
    prealloc_failures: u64,
    startup_dropped: u64,
};

pub const Recorder = struct {
    inner: writer.Writer,

    pub fn start(gpa: std.mem.Allocator, options: Options) !*Recorder {
        const self = try gpa.create(Recorder);
        errdefer gpa.destroy(self);
        try self.inner.start(gpa, .{
            .folder = options.folder,
            .io = options.io,
            .instance = options.instance,
            .segment_bytes = options.segment_bytes,
            .max_session_bytes = options.max_session_bytes,
            .sync_interval_ms = options.sync_interval_ms,
            .fail_prealloc_from_index = if (options.fail_prealloc_for_test) 1 else null,
            .fail_seal_for_test = options.fail_seal_for_test,
            .fault_once_for_test = options.fault_once_for_test,
            .on_gap_written_for_test = options.on_gap_written_for_test,
            .on_switch_gap_for_test = options.on_switch_gap_for_test,
            .on_seal_scan_for_test = options.on_seal_scan_for_test,
            .on_sync_for_test = options.on_sync_for_test,
            .test_ctx = options.test_ctx,
        });
        return self;
    }

    pub fn emit(self: *Recorder, kind: u16, thread: u32, payload: []const u8) void {
        self.inner.emit(kind, thread, payload);
    }

    pub fn stats(self: *const Recorder) Stats {
        return .{
            .sync_failures = self.inner.sync_failures.load(.monotonic),
            .evict_failures = self.inner.evict_failures.load(.monotonic),
            .seal_failures = self.inner.seal_failures.load(.monotonic),
            .prealloc_failures = self.inner.prealloc_failures.load(.monotonic),
            .startup_dropped = self.inner.startup_dropped.load(.monotonic),
        };
    }

    pub fn stop(self: *Recorder) void {
        const gpa = self.inner.gpa;
        self.inner.stop();
        gpa.destroy(self);
    }
};

const RecorderOwner = struct {
    rec: *Recorder,
    writer_stopped: bool = false,
    freed: bool = false,

    fn stopWriter(self: *RecorderOwner) void {
        if (self.writer_stopped) return;
        self.writer_stopped = true;
        self.rec.inner.stop();
    }

    fn stop(self: *RecorderOwner) void {
        if (self.freed) return;
        self.stopWriter();
        self.freed = true;
        const gpa = self.rec.inner.gpa;
        gpa.destroy(self.rec);
    }
};

const SyncCounter = struct {
    count: std.atomic.Value(u64) = .init(0),

    fn onSync(ctx: ?*anyopaque) void {
        const self: *SyncCounter = @ptrCast(@alignCast(ctx.?));
        _ = self.count.fetchAdd(1, .monotonic);
    }
};

const SwitchPause = struct {
    consumed: std.atomic.Value(bool) = .init(false),
    paused: std.atomic.Value(bool) = .init(false),
    released: std.atomic.Value(bool) = .init(false),

    fn holdFirstSwitch(ctx: ?*anyopaque) void {
        const self: *SwitchPause = @ptrCast(@alignCast(ctx.?));
        if (self.consumed.swap(true, .acq_rel)) return;
        self.paused.store(true, .release);
        while (!self.released.load(.acquire)) {
            std.Thread.yield() catch {};
        }
    }
};

fn stopWriter(w: *writer.Writer) void {
    w.stop();
}

const ScanPause = struct {
    armed: std.atomic.Value(bool) = .init(false),
    paused: std.atomic.Value(bool) = .init(false),
    released: std.atomic.Value(bool) = .init(false),

    fn holdArmedScan(ctx: ?*anyopaque) void {
        const self: *ScanPause = @ptrCast(@alignCast(ctx.?));
        if (!self.armed.load(.acquire)) return;
        if (self.paused.swap(true, .acq_rel)) return;
        while (!self.released.load(.acquire)) {
            std.Thread.yield() catch {};
        }
    }
};
