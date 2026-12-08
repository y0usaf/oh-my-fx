const builtin = @import("builtin");
const std = @import("std");
const debug_trace = @import("../../core/shared/debug_trace.zig");
const io_mod = @import("../../core/shared/io.zig");
const record_tape = @import("../../core/workspace/record_tape.zig");
const types = @import("../../core/shared/types.zig");
const terminal_diff = @import("../render_engine/terminal_diff.zig");
const terminal_hangup = @import("../../core/shared/terminal_hangup.zig");
const vt_emulator = @import("../../core/terminal/engine.zig");

const Allocator = std.mem.Allocator;
const Metrics = types.Metrics;

pub fn enableShadowVt(shell: anytype, alloc: Allocator) !void {
    if (shell.shadow_vt != null) return;
    const cols: u16 = if (shell.layout.cols > 0) shell.layout.cols else 80;
    const rows: u16 = if (shell.layout.rows > 0) shell.layout.rows else 24;
    const grid = try alloc.create(vt_emulator.Grid);
    errdefer alloc.destroy(grid);
    grid.* = try vt_emulator.Grid.init(alloc, cols, rows);
    grid.defer_sync_updates = false;
    grid.autowrap = false;
    shell.shadow_vt = grid;
    shell.shadow_vt_alloc = alloc;
}

pub fn disableShadowVt(shell: anytype) void {
    if (shell.shadow_vt) |grid| {
        grid.deinit();
        if (shell.shadow_vt_alloc) |alloc| alloc.destroy(grid);
        shell.shadow_vt = null;
        shell.shadow_vt_alloc = null;
    }
}

pub const OwedKind = enum { event, terminal_progress };

pub const OwedBytes = struct {
    pub const capacity = 16 * 1024;
    const max_segments = 64;

    const Segment = struct {
        kind: OwedKind,
        len: usize,
        started: bool,
    };

    buf: [capacity]u8 = undefined,
    len: usize = 0,
    segments: [max_segments]Segment = undefined,
    segment_count: usize = 0,
    frame_cut_open: bool = false,
    would_block: bool = false,

    pub fn append(self: *OwedBytes, kind: OwedKind, bytes: []const u8) bool {
        return self.appendSegment(kind, bytes, false);
    }

    fn appendRest(self: *OwedBytes, kind: OwedKind, rest: []const u8) bool {
        return self.appendSegment(kind, rest, true);
    }

    fn appendSegment(self: *OwedBytes, kind: OwedKind, bytes: []const u8, started: bool) bool {
        if (bytes.len == 0) return true;
        const older = if (kind == .event or started) null else self.waitingCopy(kind);
        const freed = if (older) |index| self.segments[index].len else 0;
        if (bytes.len > capacity - (self.len - freed)) return false;
        if (older == null and self.segment_count == max_segments) return false;
        if (older) |index| self.remove(index);
        @memcpy(self.buf[self.len..][0..bytes.len], bytes);
        self.len += bytes.len;
        self.segments[self.segment_count] = .{ .kind = kind, .len = bytes.len, .started = started };
        self.segment_count += 1;
        return true;
    }

    pub fn oweCleanup(self: *OwedBytes, bytes: []const u8) bool {
        if (!self.frame_cut_open) return true;
        if (!self.append(.event, bytes)) return false;
        self.frame_cut_open = false;
        return true;
    }

    pub fn count(self: *const OwedBytes, kind: OwedKind) usize {
        var n: usize = 0;
        for (self.segments[0..self.segment_count]) |segment| {
            if (segment.kind == kind) n += 1;
        }
        return n;
    }

    fn waitingCopy(self: *const OwedBytes, kind: OwedKind) ?usize {
        for (self.segments[0..self.segment_count], 0..) |segment, index| {
            if (segment.kind == kind and !segment.started) return index;
        }
        return null;
    }

    fn remove(self: *OwedBytes, index: usize) void {
        var start: usize = 0;
        for (self.segments[0..index]) |segment| start += segment.len;
        const len = self.segments[index].len;
        @memmove(self.buf[start .. self.len - len], self.buf[start + len .. self.len]);
        self.len -= len;
        @memmove(self.segments[index .. self.segment_count - 1], self.segments[index + 1 .. self.segment_count]);
        self.segment_count -= 1;
    }

    fn pending(self: *const OwedBytes) []const u8 {
        return self.buf[0..self.len];
    }

    fn consume(self: *OwedBytes, written: usize) void {
        @memmove(self.buf[0 .. self.len - written], self.buf[written..self.len]);
        self.len -= written;
        var left = written;
        while (left > 0) {
            const head = &self.segments[0];
            if (left < head.len) {
                head.len -= left;
                head.started = true;
                return;
            }
            left -= head.len;
            @memmove(self.segments[0 .. self.segment_count - 1], self.segments[1..self.segment_count]);
            self.segment_count -= 1;
        }
    }
};

pub fn writeFrameBytes(shell: anytype, metrics: *Metrics, bytes: []const u8) terminal_diff.FrameSinkWriteResult {
    const Shell = @TypeOf(shell.*);
    var accepted_bytes: usize = 0;
    while (true) {
        const owed = owedBytes(shell);
        if (owed.len == 0 and accepted_bytes == bytes.len) break;
        const rest = bytes[accepted_bytes..];
        const test_tty: ?*TestTty = if (comptime builtin.is_test and @hasField(Shell, "test_tty")) shell.test_tty else null;
        const written = (if (test_tty) |tty|
            tty.write(owed, rest)
        else
            shell.stdout_file.writeStreaming(io_mod.getIo(), &.{}, &.{ owed, rest }, 1)) catch |err|
            return notePartialFrame(shell, metrics, bytes[0..accepted_bytes], writeError(shell, err));
        if (written == 0) return notePartialFrame(shell, metrics, bytes[0..accepted_bytes], error.NoProgress);
        const owed_written = @min(written, owed.len);
        if (comptime @hasField(Shell, "terminal_owed")) {
            if (owed_written > 0) {
                record_tape.recordStdout(owed[0..owed_written]);
                metrics.ansi_bytes += owed_written;
                shell.terminal_owed.consume(owed_written);
                if (shell.terminal_owed.len == 0) debug_trace.logf("terminal", "owed bytes drained", .{});
            }
        }
        accepted_bytes += written - owed_written;
    }
    if (comptime @hasField(Shell, "terminal_owed")) {
        shell.terminal_owed.would_block = false;
        if (bytes.len > 0) shell.terminal_owed.frame_cut_open = false;
    }
    return recordCompleteFrame(metrics, bytes);
}

pub const TestTty = struct {
    file: std.Io.File,
    budget: usize = std.math.maxInt(usize),
    fail: ?anyerror = null,

    fn write(self: *TestTty, owed: []const u8, rest: []const u8) !usize {
        if (self.fail) |err| return err;
        if (self.budget == 0) return error.WouldBlock;
        const from_owed = @min(self.budget, owed.len);
        const from_rest = @min(self.budget - from_owed, rest.len);
        try self.file.writeStreamingAll(io_mod.getIo(), owed[0..from_owed]);
        try self.file.writeStreamingAll(io_mod.getIo(), rest[0..from_rest]);
        self.budget -= from_owed + from_rest;
        return from_owed + from_rest;
    }
};

pub const ControlWrite = enum {
    written,
    owed,
    dropped,
};

pub fn writeControlBytes(shell: anytype, metrics: *Metrics, kind: OwedKind, bytes: []const u8) anyerror!ControlWrite {
    const cut_open = shell.terminal_owed.frame_cut_open;
    defer shell.terminal_owed.frame_cut_open = cut_open;
    const accepted = switch (writeFrameBytes(shell, metrics, bytes)) {
        .complete => return .written,
        .partial => |partial| if (partial.err != error.WouldBlock) return partial.err else partial.accepted_bytes,
    };
    if (accepted > 0) {
        if (shell.terminal_owed.appendRest(kind, bytes[accepted..])) return .owed;
        if (shell.terminal_owed.appendRest(.event, "\x18")) return .dropped;
        return error.TerminalSyncRecoveryFailed;
    }
    return if (shell.terminal_owed.append(kind, bytes)) .owed else .dropped;
}

pub fn drainOwedBytes(shell: anytype, metrics: *Metrics) void {
    if (shell.terminal_owed.len == 0 or !terminalTakesBytes(shell)) return;
    switch (writeFrameBytes(shell, metrics, "")) {
        .complete => {},
        .partial => |partial| if (partial.err != error.WouldBlock) debug_trace.logf(
            "terminal",
            "owed bytes drain failed owed={d} err={s}",
            .{ shell.terminal_owed.len, @errorName(partial.err) },
        ),
    }
}

pub fn owedOutputHandle(shell: anytype) ?std.posix.fd_t {
    if (shell.terminal_owed.len == 0 or !shell.terminal_owed.would_block) return null;
    return shell.stdout_file.handle;
}

fn notePartialFrame(shell: anytype, metrics: *Metrics, accepted: []const u8, err: anyerror) terminal_diff.FrameSinkWriteResult {
    if (comptime @hasField(@TypeOf(shell.*), "terminal_owed")) {
        shell.terminal_owed.would_block = err == error.WouldBlock;
        if (accepted.len > 0) shell.terminal_owed.frame_cut_open = true;
    }
    return recordPartialFrame(metrics, accepted, err);
}

fn owedBytes(shell: anytype) []const u8 {
    if (comptime !@hasField(@TypeOf(shell.*), "terminal_owed")) return "";
    return shell.terminal_owed.pending();
}

pub fn terminalTakesBytes(shell: anytype) bool {
    if (!shell.terminal_owed.would_block) return true;
    if (comptime builtin.target.os.tag == .wasi) return true;
    var fds = [_]std.posix.pollfd{.{ .fd = shell.stdout_file.handle, .events = std.posix.POLL.OUT, .revents = 0 }};
    const ready = std.posix.poll(&fds, 0) catch return true;
    if (ready == 0) return false;
    shell.terminal_owed.would_block = false;
    return true;
}

fn writeError(shell: anytype, err: anyerror) anyerror {
    return if (terminal_hangup.terminalGone(shell.stdout_file.handle, err)) error.TerminalHungUp else err;
}

pub fn oweFrameBytes(shell: anytype, bytes: []const u8) bool {
    return shell.terminal_owed.oweCleanup(bytes);
}

fn recordPartialFrame(metrics: *Metrics, accepted: []const u8, err: anyerror) terminal_diff.FrameSinkWriteResult {
    record_tape.recordStdout(accepted);
    metrics.ansi_bytes += accepted.len;
    return .{ .partial = .{
        .accepted_bytes = accepted.len,
        .err = err,
    } };
}

fn recordCompleteFrame(metrics: *Metrics, bytes: []const u8) terminal_diff.FrameSinkWriteResult {
    record_tape.recordStdout(bytes);
    metrics.ansi_bytes += bytes.len;
    return .complete;
}

pub fn frameSinkFrom(
    ctx: *anyopaque,
    write_frame: *const fn (*anyopaque, *Metrics, []const u8) terminal_diff.FrameSinkWriteResult,
    owe_bytes: *const fn (*anyopaque, []const u8) bool,
) terminal_diff.FrameSink {
    return .{ .ctx = ctx, .write_frame = write_frame, .owe_bytes = owe_bytes };
}

const BusyShell = struct {
    stdout_file: std.Io.File,
    terminal_owed: OwedBytes = .{},
    test_tty: ?*TestTty = null,

    fn sink(self: *BusyShell) terminal_diff.FrameSink {
        return .{ .ctx = self, .write_frame = writeFrame, .owe_bytes = owe };
    }

    fn writeFrame(ctx: *anyopaque, metrics: *Metrics, bytes: []const u8) terminal_diff.FrameSinkWriteResult {
        const self: *BusyShell = @ptrCast(@alignCast(ctx));
        return writeFrameBytes(self, metrics, bytes);
    }

    fn owe(ctx: *anyopaque, bytes: []const u8) bool {
        const self: *BusyShell = @ptrCast(@alignCast(ctx));
        return oweFrameBytes(self, bytes);
    }
};
