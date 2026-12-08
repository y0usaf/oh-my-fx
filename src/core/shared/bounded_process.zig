const std = @import("std");
const process_group = @import("process_group.zig");
const select_watch = @import("select_watch.zig");

pub const Options = struct {
    argv: []const []const u8,
    cwd: ?[]const u8 = null,
    environ_map: ?*const std.process.Environ.Map = null,
    stdout_limit: usize,
    stderr_limit: usize,
    timeout_ms: u64,
    cancel: ?*const std.atomic.Value(bool) = null,
    scrub_abandoned_stdout: bool = false,
    run_child: *const fn (alloc: std.mem.Allocator, io: std.Io, options: *const Options) std.process.RunError!std.process.RunResult = runChild,
};

pub const Outcome = union(enum) {
    finished: std.process.RunError!std.process.RunResult,
    cancelled,
    unavailable: std.Io.ConcurrentError,
};

pub fn run(alloc: std.mem.Allocator, io: std.Io, options: Options) Outcome {
    const flag = options.cancel orelse return .{ .finished = dispatchChild(alloc, io, &options) };
    return runCancellable(alloc, io, &options, flag);
}

const CancelCondition = struct {
    flag: *const std.atomic.Value(bool),

    pub fn cancelled(condition: CancelCondition) bool {
        return condition.flag.load(.acquire);
    }

    pub fn expired(_: CancelCondition, _: std.Io) bool {
        return false;
    }
};

const CancelWatch = select_watch.Watch(CancelCondition);

const RunEvent = union(enum) {
    process: std.process.RunError!std.process.RunResult,
    watch: std.Io.Cancelable!select_watch.Outcome,
};

fn runCancellable(
    alloc: std.mem.Allocator,
    io: std.Io,
    options: *const Options,
    flag: *const std.atomic.Value(bool),
) Outcome {
    var watch: CancelWatch = .{};
    var select_buffer: [2]RunEvent = undefined;
    var select: std.Io.Select(RunEvent) = .init(io, &select_buffer);
    select.concurrent(.watch, CancelWatch.run, .{
        &watch,
        select.io,
        CancelCondition{ .flag = flag },
    }) catch |err| return .{ .unavailable = err };
    select.concurrent(.process, dispatchChild, .{ alloc, io, options }) catch |err| {
        watch.finish(&select);
        return .{ .unavailable = err };
    };
    const event = select.await() catch {
        abandonRun(alloc, options.scrub_abandoned_stdout, &select, &watch);
        return .cancelled;
    };
    switch (event) {
        .process => |result| {
            watch.finish(&select);
            return .{ .finished = result };
        },
        .watch => {
            abandonRun(alloc, options.scrub_abandoned_stdout, &select, &watch);
            return .cancelled;
        },
    }
}

fn abandonRun(
    alloc: std.mem.Allocator,
    scrub: bool,
    select: *std.Io.Select(RunEvent),
    watch: *CancelWatch,
) void {
    watch.stop(select.io);
    while (select.cancel()) |item| switch (item) {
        .process => |result| if (result) |late| {
            if (scrub) {
                zeroAndFree(alloc, late.stdout);
            } else {
                alloc.free(late.stdout);
            }
            alloc.free(late.stderr);
        } else |_| {},
        .watch => {},
    };
}

fn zeroAndFree(alloc: std.mem.Allocator, buffer: []u8) void {
    if (buffer.len == 0) return;
    std.crypto.secureZero(u8, @volatileCast(buffer));
    alloc.rawFree(buffer, .@"1", @returnAddress());
}

fn dispatchChild(
    alloc: std.mem.Allocator,
    io: std.Io,
    options: *const Options,
) std.process.RunError!std.process.RunResult {
    return options.run_child(alloc, io, options);
}

fn runChild(
    alloc: std.mem.Allocator,
    io: std.Io,
    options: *const Options,
) std.process.RunError!std.process.RunResult {
    return process_group.run(alloc, io, .{
        .argv = options.argv,
        .cwd = childCwd(options.cwd),
        .environ_map = options.environ_map,
        .stdout_limit = .limited(options.stdout_limit),
        .stderr_limit = .limited(options.stderr_limit),
        .timeout = .{ .duration = .{
            .raw = .fromMilliseconds(@intCast(options.timeout_ms)),
            .clock = .awake,
        } },
    });
}

fn childCwd(cwd: ?[]const u8) std.process.Child.Cwd {
    const path = cwd orelse return .inherit;
    return .{ .path = path };
}

const ZeroCheck = struct {
    frees: usize = 0,
    nonzero_frees: usize = 0,

    const vtable: std.mem.Allocator.VTable = .{
        .alloc = allocFn,
        .resize = resizeFn,
        .remap = remapFn,
        .free = freeFn,
    };

    fn allocator(self: *ZeroCheck) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    fn allocFn(_: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        return std.testing.allocator.rawAlloc(len, alignment, ret_addr);
    }

    fn resizeFn(_: *anyopaque, buf: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        return std.testing.allocator.rawResize(buf, alignment, new_len, ret_addr);
    }

    fn remapFn(_: *anyopaque, buf: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        return std.testing.allocator.rawRemap(buf, alignment, new_len, ret_addr);
    }

    fn freeFn(ctx: *anyopaque, buf: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *ZeroCheck = @ptrCast(@alignCast(ctx));
        self.frees += 1;
        if (holdsNonzero(buf)) self.nonzero_frees += 1;
        std.testing.allocator.rawFree(buf, alignment, ret_addr);
    }
};

fn holdsNonzero(bytes: []const u8) bool {
    for (bytes) |byte| {
        if (byte != 0) return true;
    }
    return false;
}
