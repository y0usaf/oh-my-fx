const std = @import("std");
const builtin = @import("builtin");
const debug_trace = @import("../shared/debug_trace.zig");
const image_attachments = @import("image_attachments.zig");
const io_mod = @import("../shared/io.zig");

const Allocator = std.mem.Allocator;
const CaptureBudget = image_attachments.CaptureBudget;
const ClipboardImageAttachment = image_attachments.ClipboardImageAttachment;

pub const default_timeout: std.Io.Clock.Duration = .{ .clock = .awake, .raw = .fromSeconds(5) };

pub const Outcome = union(enum) {
    image: ClipboardImageAttachment,
    no_image,
    timed_out,
    failed: anyerror,

    pub fn deinit(self: *Outcome, alloc: Allocator) void {
        switch (self.*) {
            .image => |*loaded| loaded.deinit(alloc),
            .no_image, .timed_out, .failed => {},
        }
        self.* = undefined;
    }

    fn of(result: anyerror!ClipboardImageAttachment) Outcome {
        const loaded = result catch |err| return switch (err) {
            error.NoClipboardImage => .no_image,
            error.TimedOut => .timed_out,
            else => .{ .failed = err },
        };
        return .{ .image = loaded };
    }
};

pub const NoImage = enum { notice, paste_text };

pub const Finished = struct {
    requester: ?*const anyopaque,
    on_no_image: NoImage,
    outcome: Outcome,
};

pub const Loader = struct {
    ctx: ?*anyopaque = null,
    load: *const fn (?*anyopaque, Allocator, CaptureBudget) anyerror!ClipboardImageAttachment,
    supported: bool = true,
};

pub const system_loader: Loader = .{
    .load = loadSystemClipboard,
    .supported = builtin.target.os.tag == .macos,
};

fn loadSystemClipboard(_: ?*anyopaque, alloc: Allocator, budget: CaptureBudget) anyerror!ClipboardImageAttachment {
    return image_attachments.loadClipboardImageAttachment(alloc, budget);
}

pub const Start = enum { started, busy, unsupported };

const Phase = enum { idle, reading, done };

pub const Runtime = struct {
    loader: Loader = system_loader,
    timeout: std.Io.Clock.Duration = default_timeout,
    mutex: std.Io.Mutex = .init,
    phase: Phase = .idle,
    outcome: ?Outcome = null,
    cancel: std.atomic.Value(bool) = .init(false),
    task: ?std.Io.Future(void) = null,
    requester: ?*const anyopaque = null,
    on_no_image: NoImage = .notice,
    test_spawn_error: if (builtin.is_test) ?anyerror else void = if (builtin.is_test) null else {},

    pub fn start(self: *Runtime, alloc: Allocator, requester: *const anyopaque, on_no_image: NoImage) !Start {
        if (comptime builtin.single_threaded) return .unsupported;
        if (!self.loader.supported) return .unsupported;
        return self.startWithin(alloc, requester, on_no_image, .{
            .deadline = std.Io.Clock.Timestamp.fromNow(io_mod.getIo(), self.timeout),
        });
    }

    fn startWithin(self: *Runtime, alloc: Allocator, requester: *const anyopaque, on_no_image: NoImage, budget: CaptureBudget) !Start {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        if (self.phase != .idle) {
            self.mutex.unlock(io);
            debug_trace.logf("images", "event=clipboard_read_busy", .{});
            return .busy;
        }
        self.phase = .reading;
        self.mutex.unlock(io);

        var within = budget;
        within.cancel_flag = &self.cancel;
        self.task = self.startTask(alloc, within) catch |err| {
            self.mutex.lockUncancelable(io);
            self.phase = .idle;
            self.mutex.unlock(io);
            debug_trace.logf("images", "event=clipboard_read_spawn_failed err={s}", .{@errorName(err)});
            return err;
        };
        self.requester = requester;
        self.on_no_image = on_no_image;
        debug_trace.logf("images", "event=clipboard_read_started on_no_image={s}", .{@tagName(on_no_image)});
        return .started;
    }

    fn startTask(self: *Runtime, alloc: Allocator, budget: CaptureBudget) !std.Io.Future(void) {
        if (comptime builtin.is_test) {
            if (self.test_spawn_error) |err| return err;
        }
        return io_mod.getIo().concurrent(run, .{ self, alloc, budget });
    }

    fn run(self: *Runtime, alloc: Allocator, budget: CaptureBudget) void {
        const outcome = Outcome.of(self.loader.load(self.loader.ctx, alloc, budget));
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.outcome = outcome;
        self.phase = .done;
    }

    pub fn take(self: *Runtime) ?Finished {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        if (self.phase != .done) {
            self.mutex.unlock(io);
            return null;
        }
        const outcome = self.outcome.?;
        self.outcome = null;
        self.phase = .idle;
        self.mutex.unlock(io);
        if (self.task) |*task| task.await(io);
        self.task = null;
        const requester = self.requester;
        self.requester = null;
        const on_no_image = self.on_no_image;
        self.on_no_image = .notice;
        debug_trace.logf("images", "event=clipboard_read_taken outcome={s} requester={s} on_no_image={s}", .{
            @tagName(outcome),
            if (requester == null) "closed" else "open",
            @tagName(on_no_image),
        });
        return .{ .requester = requester, .on_no_image = on_no_image, .outcome = outcome };
    }

    pub fn forget(self: *Runtime, agent: *const anyopaque) void {
        if (self.requester != agent) return;
        self.requester = null;
        debug_trace.logf("images", "event=clipboard_read_requester_closed", .{});
    }

    pub fn deinit(self: *Runtime, alloc: Allocator) void {
        self.cancel.store(true, .seq_cst);
        if (self.task) |*task| task.await(io_mod.getIo());
        if (self.outcome) |*outcome| {
            debug_trace.logf("images", "event=clipboard_read_dropped reason=shutdown outcome={s}", .{switch (outcome.*) {
                .failed => |err| @errorName(err),
                else => @tagName(outcome.*),
            }});
            outcome.deinit(alloc);
        }
        const loader = self.loader;
        const timeout = self.timeout;
        self.* = .{ .loader = loader, .timeout = timeout };
    }
};

const ScriptedLoader = struct {
    entered: std.atomic.Value(u32) = .init(0),
    release: std.atomic.Value(bool) = .init(false),
    cancelled: std.atomic.Value(u32) = .init(0),
    verdict: std.atomic.Value(u8) = .init(@backingInt(Verdict.no_image)),
    max_wait_ms: u32 = 10_000,

    const Verdict = enum(u8) { no_image, timed_out, failed };

    fn loader(self: *ScriptedLoader) Loader {
        return .{ .ctx = self, .load = load };
    }

    fn finish(self: *ScriptedLoader, verdict: Verdict) void {
        self.verdict.store(@backingInt(verdict), .seq_cst);
        self.release.store(true, .seq_cst);
    }

    fn load(ctx: ?*anyopaque, _: Allocator, budget: CaptureBudget) anyerror!ClipboardImageAttachment {
        const self: *ScriptedLoader = @ptrCast(@alignCast(ctx.?));
        _ = self.entered.fetchAdd(1, .seq_cst);
        var waited_ms: u32 = 0;
        while (!self.release.load(.seq_cst)) : (waited_ms += 1) {
            budget.check() catch |err| {
                if (err == error.Cancelled) _ = self.cancelled.fetchAdd(1, .seq_cst);
                return err;
            };
            if (waited_ms >= self.max_wait_ms) return error.TestLoaderNotReleased;
            io_mod.sleep(std.time.ns_per_ms);
        }
        self.release.store(false, .seq_cst);
        return switch (@as(Verdict, @fromBackingInt(self.verdict.load(.seq_cst)))) {
            .no_image => error.NoClipboardImage,
            .timed_out => error.TimedOut,
            .failed => error.TestLoaderFailed,
        };
    }
};

const TickClock = struct {
    ticks: std.atomic.Value(u32) = .init(0),
    deadline_tick: u32,

    fn check(ctx: *anyopaque) anyerror!void {
        const self: *TickClock = @ptrCast(@alignCast(ctx));
        const tick = self.ticks.fetchAdd(1, .seq_cst) + 1;
        if (tick >= self.deadline_tick) return error.TimedOut;
    }
};

const SmithSteps = struct {
    smith: *std.testing.Smith,

    fn step(self: SmithSteps) ?u8 {
        if (self.smith.eos()) return null;
        return self.smith.value(u8);
    }
    fn flag(self: SmithSteps) bool {
        return self.smith.boolWeighted(1, 1);
    }
    fn pick(self: SmithSteps, n: u8) u8 {
        return self.smith.valueRangeAtMost(u8, 0, n - 1);
    }
};

const RandomSteps = struct {
    random: std.Random,
    left: usize,

    fn step(self: *RandomSteps) ?u8 {
        if (self.left == 0) return null;
        self.left -= 1;
        return self.random.int(u8);
    }
    fn flag(self: *RandomSteps) bool {
        return self.random.boolean();
    }
    fn pick(self: *RandomSteps, n: u8) u8 {
        return self.random.uintLessThan(u8, n);
    }
};

const PlayedSteps = struct {
    inner: SmithSteps,
    steps: [64]u8 = undefined,
    len: usize = 0,

    fn step(self: *PlayedSteps) ?u8 {
        const number = self.inner.step() orelse return null;
        if (self.len < self.steps.len) {
            self.steps[self.len] = number;
            self.len += 1;
        }
        return number;
    }
    fn flag(self: *PlayedSteps) bool {
        return self.inner.flag();
    }
    fn pick(self: *PlayedSteps, n: u8) u8 {
        return self.inner.pick(n);
    }
};

const JitterLoader = struct {
    prng: std.Random.DefaultPrng,
    mutex: std.Io.Mutex = .init,

    fn load(ctx: ?*anyopaque, _: Allocator, budget: CaptureBudget) anyerror!ClipboardImageAttachment {
        const self: *JitterLoader = @ptrCast(@alignCast(ctx.?));
        self.mutex.lockUncancelable(std.testing.io);
        const delay_us = self.prng.random().uintLessThan(u64, 300);
        self.mutex.unlock(std.testing.io);
        io_mod.sleep(delay_us * std.time.ns_per_us);
        try budget.check();
        return error.NoClipboardImage;
    }
};
