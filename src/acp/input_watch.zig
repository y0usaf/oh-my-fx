const std = @import("std");
const builtin = @import("builtin");
const jsonrpc = @import("jsonrpc.zig");
const debug_trace = @import("../core/shared/debug_trace.zig");
const io_mod = @import("../core/shared/io.zig");

const Allocator = std.mem.Allocator;

pub const Watch = struct {
    alloc: Allocator,
    reader: ?*jsonrpc.Reader,
    request: ?*const jsonrpc.Message,
    cancelled: std.atomic.Value(bool) = .init(false),
    task: ?std.Io.Future(void) = null,
    stop_pipe: [2]std.posix.fd_t = .{ -1, -1 },

    pub fn start(self: *Watch) void {
        const reader = self.reader orelse return;
        if (reader.ended) {
            self.cancelled.store(true, .seq_cst);
            return;
        }
        if (comptime builtin.single_threaded) return;
        if (reader.fd == null) return;
        self.stop_pipe = std.Io.Threaded.pipe2(.{ .CLOEXEC = true }) catch |err| {
            debug_trace.logf("acp", "input watch not started err={s}", .{@errorName(err)});
            return;
        };
        self.task = std.Io.concurrent(io_mod.getIo(), run, .{self}) catch |err| {
            debug_trace.logf("acp", "input watch not started err={s}", .{@errorName(err)});
            self.closeStopPipe();
            return;
        };
    }

    pub fn stop(self: *Watch) void {
        const task = if (self.task) |*task| task else return;
        const byte = [1]u8{0};
        _ = std.c.write(self.stop_pipe[1], &byte, 1);
        task.await(io_mod.getIo());
        self.task = null;
        self.closeStopPipe();
    }

    fn closeStopPipe(self: *Watch) void {
        _ = std.c.close(self.stop_pipe[0]);
        _ = std.c.close(self.stop_pipe[1]);
        self.stop_pipe = .{ -1, -1 };
    }

    fn run(self: *Watch) void {
        const reader = self.reader.?;
        var checked: usize = 0;
        while (true) {
            const rest = reader.unread()[checked..];
            var lines = rest;
            while (std.mem.findScalar(u8, lines, '\n')) |end| {
                if (cancels(self.alloc, lines[0..end], self.request)) {
                    debug_trace.logf("acp", "input watch: the waiting request was cancelled", .{});
                    self.cancelled.store(true, .seq_cst);
                    return;
                }
                lines = lines[end + 1 ..];
            }
            checked += rest.len - lines.len;

            var fds = [_]std.posix.pollfd{
                .{ .fd = reader.fd.?, .events = std.posix.POLL.IN, .revents = 0 },
                .{ .fd = self.stop_pipe[0], .events = std.posix.POLL.IN, .revents = 0 },
            };
            _ = std.posix.poll(&fds, -1) catch |err| {
                debug_trace.logf("acp", "input watch stopped err={s}", .{@errorName(err)});
                return;
            };
            if (fds[1].revents != 0) return;
            if (fds[0].revents == 0) continue;
            if (fds[0].revents & std.posix.POLL.NVAL != 0) {
                debug_trace.logf("acp", "input watch stopped: the input cannot be polled", .{});
                return;
            }
            switch (reader.readAhead(self.alloc)) {
                .read => {},
                .ended => {
                    debug_trace.logf("acp", "input watch: the input ended", .{});
                    self.cancelled.store(true, .seq_cst);
                    return;
                },
                .full => {
                    debug_trace.logf("acp", "input watch stopped: the read ahead is full bytes={d}", .{reader.unread().len});
                    return;
                },
            }
        }
    }
};

fn cancels(alloc: Allocator, line: []const u8, request: ?*const jsonrpc.Message) bool {
    const waiting = request orelse return false;
    if (std.mem.find(u8, line, "cancel") == null) return false;
    var message = jsonrpc.parseMessage(alloc, line) catch return false;
    defer jsonrpc.freeMessage(alloc, &message);
    if (message.id != null) return false;
    const raw = message.params_raw orelse return false;
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, raw, .{}) catch return false;
    defer parsed.deinit();
    if (parsed.value != .object) return false;
    const params = parsed.value.object;
    if (std.mem.eql(u8, message.method, "$/cancel_request")) {
        const named = jsonrpc.RequestId.fromJson(params.get("requestId") orelse return false) orelse return false;
        const id = waiting.id orelse return false;
        return id.eql(named);
    }
    if (std.mem.eql(u8, message.method, "session/cancel")) {
        const named = params.get("sessionId") orelse return false;
        if (named != .string) return false;
        return opensSession(alloc, waiting, named.string);
    }
    return false;
}

fn opensSession(alloc: Allocator, request: *const jsonrpc.Message, session_id: []const u8) bool {
    if (!std.mem.eql(u8, request.method, "session/load") and !std.mem.eql(u8, request.method, "session/resume")) return false;
    const raw = request.params_raw orelse return false;
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, raw, .{}) catch return false;
    defer parsed.deinit();
    if (parsed.value != .object) return false;
    const opened = parsed.value.object.get("sessionId") orelse return false;
    return opened == .string and std.mem.eql(u8, opened.string, session_id);
}

const PipeInput = struct {
    fds: [2]std.posix.fd_t,
    reader: jsonrpc.Reader,
    reads: std.atomic.Value(usize) = .init(0),
    hold: bool = false,
    in_read: std.atomic.Value(bool) = .init(false),
    release: std.atomic.Value(bool) = .init(false),

    fn init(self: *PipeInput) !void {
        self.* = .{ .fds = try std.Io.Threaded.pipe2(.{ .CLOEXEC = true }), .reader = undefined };
        self.reader = jsonrpc.Reader.initCallback(self, read);
        self.reader.fd = self.fds[0];
    }

    fn deinit(self: *PipeInput) void {
        self.reader.deinit();
        _ = std.c.close(self.fds[0]);
        if (self.fds[1] >= 0) _ = std.c.close(self.fds[1]);
    }

    fn read(raw: ?*anyopaque, destination: []u8) usize {
        const self: *PipeInput = @ptrCast(@alignCast(raw.?));
        if (self.hold) {
            self.in_read.store(true, .seq_cst);
            awaitFlag(&self.release) catch {
                self.in_read.store(false, .seq_cst);
                return 0;
            };
        }
        const count = std.posix.read(self.fds[0], destination) catch 0;
        _ = self.reads.fetchAdd(1, .seq_cst);
        self.in_read.store(false, .seq_cst);
        return count;
    }

    fn awaitFlag(flag: *const std.atomic.Value(bool)) !void {
        const deadline_ms = io_mod.milliTimestamp() + 10_000;
        while (!flag.load(.seq_cst)) {
            if (io_mod.milliTimestamp() > deadline_ms) return error.TestFlagNotSet;
            std.Thread.yield() catch {};
        }
    }

    fn awaitReads(self: *PipeInput, count: usize) !void {
        const deadline_ms = io_mod.milliTimestamp() + 10_000;
        while (self.reads.load(.seq_cst) < count) {
            if (io_mod.milliTimestamp() > deadline_ms) return error.TestWatchDidNotRead;
            std.Thread.yield() catch {};
        }
    }

    fn send(self: *PipeInput, bytes: []const u8) !void {
        var rest = bytes;
        while (rest.len > 0) {
            const written = std.c.write(self.fds[1], rest.ptr, rest.len);
            if (written <= 0) return error.TestUnexpectedResult;
            rest = rest[@intCast(written)..];
        }
    }

    fn end(self: *PipeInput) void {
        _ = std.c.close(self.fds[1]);
        self.fds[1] = -1;
    }

    fn expectLine(self: *PipeInput, alloc: Allocator, expected: []const u8) !void {
        const got = (try self.reader.readLine(alloc)) orelse return error.TestExpectedLine;
        switch (got) {
            .line => |line| {
                defer alloc.free(line);
                try std.testing.expectEqualStrings(expected, line);
            },
            .overflow => return error.TestUnexpectedResult,
        }
    }
};

const CountingIo = struct {
    previous: ?std.Io,

    var vtable: std.Io.VTable = undefined;
    var base: std.Io = undefined;
    var refuse: bool = false;
    var asked: std.atomic.Value(u32) = .init(0);
    var awaited: std.atomic.Value(u32) = .init(0);

    fn install(options: struct { refuse: bool = false }) CountingIo {
        base = io_mod.getIo();
        vtable = base.vtable.*;
        vtable.concurrent = concurrent;
        vtable.await = countAwait;
        refuse = options.refuse;
        asked.store(0, .seq_cst);
        awaited.store(0, .seq_cst);
        return .{ .previous = io_mod.replaceIoForTest(.{ .userdata = base.userdata, .vtable = &vtable }) };
    }

    fn deinit(self: *CountingIo) void {
        io_mod.restoreIoForTest(self.previous);
    }

    fn concurrent(
        userdata: ?*anyopaque,
        result_len: usize,
        result_alignment: std.mem.Alignment,
        context: []const u8,
        context_alignment: std.mem.Alignment,
        start: *const fn (context: *const anyopaque, result: *anyopaque) void,
    ) std.Io.ConcurrentError!*std.Io.AnyFuture {
        _ = asked.fetchAdd(1, .seq_cst);
        if (refuse) return error.ConcurrencyUnavailable;
        return base.vtable.concurrent(userdata, result_len, result_alignment, context, context_alignment, start);
    }

    fn countAwait(userdata: ?*anyopaque, any_future: *std.Io.AnyFuture, result: []u8, result_alignment: std.mem.Alignment) void {
        _ = awaited.fetchAdd(1, .seq_cst);
        base.vtable.await(userdata, any_future, result, result_alignment);
    }
};
