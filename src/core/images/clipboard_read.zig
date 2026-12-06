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

fn waitEntered(loader: *ScriptedLoader) !void {
    var waited_ms: usize = 0;
    while (loader.entered.load(.seq_cst) == 0) : (waited_ms += 1) {
        if (waited_ms > 10_000) return error.TestTimedOut;
        io_mod.sleep(std.time.ns_per_ms);
    }
}

fn waitTake(runtime: *Runtime) !Finished {
    var waited_ms: usize = 0;
    while (true) : (waited_ms += 1) {
        if (runtime.take()) |finished| return finished;
        if (waited_ms > 10_000) return error.TestTimedOut;
        io_mod.sleep(std.time.ns_per_ms);
    }
}

const agent_a: u8 = 'a';
const agent_b: u8 = 'b';

test "a clipboard read returns at once while the export blocks, refuses a second start, and is taken once with what it was started for" {
    var scripted: ScriptedLoader = .{};
    var runtime: Runtime = .{ .loader = scripted.loader() };
    defer runtime.deinit(std.testing.allocator);

    try std.testing.expectEqual(Start.started, try runtime.start(std.testing.allocator, &agent_a, .notice));
    try waitEntered(&scripted);
    try std.testing.expect(runtime.take() == null);
    try std.testing.expectEqual(Start.busy, try runtime.start(std.testing.allocator, &agent_b, .notice));
    try std.testing.expectEqual(@as(u32, 1), scripted.entered.load(.seq_cst));

    scripted.finish(.no_image);
    var finished = try waitTake(&runtime);
    defer finished.outcome.deinit(std.testing.allocator);
    try std.testing.expect(finished.outcome == .no_image);
    try std.testing.expectEqual(@as(?*const anyopaque, &agent_a), finished.requester);
    try std.testing.expectEqual(NoImage.notice, finished.on_no_image);
    try std.testing.expect(runtime.take() == null);
    try std.testing.expect(runtime.task == null);

    try std.testing.expectEqual(Start.started, try runtime.start(std.testing.allocator, &agent_b, .paste_text));
    scripted.finish(.timed_out);
    var second = try waitTake(&runtime);
    defer second.outcome.deinit(std.testing.allocator);
    try std.testing.expect(second.outcome == .timed_out);
    try std.testing.expectEqual(@as(?*const anyopaque, &agent_b), second.requester);
    try std.testing.expectEqual(NoImage.paste_text, second.on_no_image);

    try std.testing.expectEqual(Start.started, try runtime.start(std.testing.allocator, &agent_a, .paste_text));
    try std.testing.expectEqual(Start.busy, try runtime.start(std.testing.allocator, &agent_b, .notice));
    scripted.finish(.no_image);
    var third = try waitTake(&runtime);
    defer third.outcome.deinit(std.testing.allocator);
    try std.testing.expectEqual(NoImage.paste_text, third.on_no_image);
}

test "shutdown cancels a blocked clipboard read and joins its worker" {
    var scripted: ScriptedLoader = .{};
    var runtime: Runtime = .{ .loader = scripted.loader() };
    try std.testing.expectEqual(Start.started, try runtime.start(std.testing.allocator, &agent_a, .notice));
    try waitEntered(&scripted);

    runtime.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u32, 1), scripted.cancelled.load(.seq_cst));
    try std.testing.expect(runtime.task == null);
    try std.testing.expect(runtime.outcome == null);
    try std.testing.expect(!runtime.cancel.load(.seq_cst));
}

test "a finished clipboard image nobody took is freed at shutdown" {
    const ImageLoader = struct {
        fn load(_: ?*anyopaque, alloc: Allocator, _: CaptureBudget) anyerror!ClipboardImageAttachment {
            const dir = try image_attachments.createTempSnapshotDir(alloc);
            errdefer alloc.free(dir);
            const path = try std.Io.Dir.path.join(alloc, &.{ dir, "clipboard.png" });
            errdefer alloc.free(path);
            try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = "\x89PNG\r\n\x1a\nimage" });
            return .{
                .attachment = .{ .path = path, .media_type = try alloc.dupe(u8, "image/png") },
                .source_dir = dir,
            };
        }
    };
    var runtime: Runtime = .{ .loader = .{ .load = ImageLoader.load } };
    try std.testing.expectEqual(Start.started, try runtime.start(std.testing.allocator, &agent_a, .notice));
    var waited_ms: usize = 0;
    while (true) : (waited_ms += 1) {
        runtime.mutex.lockUncancelable(std.testing.io);
        const done = runtime.phase == .done;
        runtime.mutex.unlock(std.testing.io);
        if (done) break;
        try std.testing.expect(waited_ms < 10_000);
        io_mod.sleep(std.time.ns_per_ms);
    }
    const dir = try std.testing.allocator.dupe(u8, runtime.outcome.?.image.source_dir);
    defer std.testing.allocator.free(dir);

    runtime.deinit(std.testing.allocator);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.accessAbsolute(std.testing.io, dir, .{}));
}

test "a clipboard read started by an agent that closed is taken without it" {
    var scripted: ScriptedLoader = .{};
    var runtime: Runtime = .{ .loader = scripted.loader() };
    defer runtime.deinit(std.testing.allocator);

    try std.testing.expectEqual(Start.started, try runtime.start(std.testing.allocator, &agent_a, .notice));
    runtime.forget(&agent_b);
    try std.testing.expectEqual(@as(?*const anyopaque, &agent_a), runtime.requester);
    runtime.forget(&agent_a);
    scripted.finish(.no_image);
    var finished = try waitTake(&runtime);
    defer finished.outcome.deinit(std.testing.allocator);
    try std.testing.expect(finished.requester == null);
}

test "a failed worker spawn leaves no read running and the next paste starts one" {
    var scripted: ScriptedLoader = .{};
    var runtime: Runtime = .{ .loader = scripted.loader(), .test_spawn_error = error.SystemResources };
    defer runtime.deinit(std.testing.allocator);

    try std.testing.expectError(error.SystemResources, runtime.start(std.testing.allocator, &agent_a, .notice));
    try std.testing.expect(runtime.phase == .idle);
    try std.testing.expect(runtime.task == null);
    try std.testing.expect(runtime.requester == null);
    try std.testing.expect(runtime.take() == null);

    runtime.test_spawn_error = null;
    try std.testing.expectEqual(Start.started, try runtime.start(std.testing.allocator, &agent_a, .notice));
    scripted.finish(.no_image);
    var finished = try waitTake(&runtime);
    defer finished.outcome.deinit(std.testing.allocator);
    try std.testing.expect(finished.outcome == .no_image);
}

test "a clipboard read is silent where clipboard images are unsupported" {
    var runtime: Runtime = .{ .loader = .{ .load = ScriptedLoader.load, .supported = false } };
    defer runtime.deinit(std.testing.allocator);
    try std.testing.expectEqual(Start.unsupported, try runtime.start(std.testing.allocator, &agent_a, .notice));
    try std.testing.expect(runtime.task == null);
    try std.testing.expect(runtime.take() == null);
}

const TickClock = struct {
    ticks: std.atomic.Value(u32) = .init(0),
    deadline_tick: u32,

    fn check(ctx: *anyopaque) anyerror!void {
        const self: *TickClock = @ptrCast(@alignCast(ctx));
        const tick = self.ticks.fetchAdd(1, .seq_cst) + 1;
        if (tick >= self.deadline_tick) return error.TimedOut;
    }
};

test "a clipboard read times out at its deadline and not before" {
    var scripted: ScriptedLoader = .{};
    var runtime: Runtime = .{ .loader = scripted.loader() };
    defer runtime.deinit(std.testing.allocator);

    const passed = std.Io.Clock.Timestamp.now(std.testing.io, .awake);
    try std.testing.expectEqual(Start.started, try runtime.startWithin(std.testing.allocator, &agent_a, .notice, .{ .deadline = passed }));
    var first = try waitTake(&runtime);
    defer first.outcome.deinit(std.testing.allocator);
    try std.testing.expect(first.outcome == .timed_out);

    var clock: TickClock = .{ .deadline_tick = 50 };
    try std.testing.expectEqual(Start.started, try runtime.startWithin(std.testing.allocator, &agent_a, .notice, .{
        .test_hook = .{ .ctx = &clock, .check = TickClock.check },
    }));
    var second = try waitTake(&runtime);
    defer second.outcome.deinit(std.testing.allocator);
    try std.testing.expect(second.outcome == .timed_out);
    try std.testing.expectEqual(clock.deadline_tick, clock.ticks.load(.seq_cst));
}

test "1000 clipboard reads in a row are each started, finished, and taken once" {
    var scripted: ScriptedLoader = .{};
    var runtime: Runtime = .{ .loader = scripted.loader() };
    defer runtime.deinit(std.testing.allocator);
    for (0..1000) |index| {
        try std.testing.expectEqual(Start.started, try runtime.start(std.testing.allocator, &agent_a, .notice));
        try std.testing.expectEqual(Start.busy, try runtime.start(std.testing.allocator, &agent_b, .notice));
        scripted.finish(if (index % 2 == 0) .no_image else .failed);
        var finished = try waitTake(&runtime);
        defer finished.outcome.deinit(std.testing.allocator);
        try std.testing.expect(runtime.take() == null);
    }
    try std.testing.expectEqual(@as(u32, 1000), scripted.entered.load(.seq_cst));
}

fn playSequence(next: anytype) !void {
    var scripted: ScriptedLoader = .{};
    var runtime: Runtime = .{ .loader = scripted.loader() };
    defer runtime.deinit(std.testing.allocator);
    const Expect = enum { idle, reading, done };
    var expect: Expect = .idle;
    var requester: ?*const anyopaque = null;
    var on_no_image: NoImage = .notice;
    var verdict: ScriptedLoader.Verdict = .no_image;
    var steps: usize = 0;
    while (next.step()) |op| : (steps += 1) {
        if (steps >= 64) break;
        switch (op % 5) {
            0 => {
                const who: *const anyopaque = if (next.flag()) &agent_a else &agent_b;
                const asked: NoImage = if (next.flag()) .paste_text else .notice;
                const started = try runtime.start(std.testing.allocator, who, asked);
                if (expect == .idle) {
                    try std.testing.expectEqual(Start.started, started);
                    expect = .reading;
                    requester = who;
                    on_no_image = asked;
                } else try std.testing.expectEqual(Start.busy, started);
            },
            1 => if (expect == .reading) {
                verdict = @fromBackingInt(next.pick(3));
                scripted.finish(verdict);
                expect = .done;
            },
            2 => if (expect == .done) {
                var finished = try waitTake(&runtime);
                defer finished.outcome.deinit(std.testing.allocator);
                try std.testing.expectEqual(requester, finished.requester);
                try std.testing.expectEqual(on_no_image, finished.on_no_image);
                try std.testing.expectEqualStrings(@tagName(verdict), switch (finished.outcome) {
                    .failed => "failed",
                    else => @tagName(finished.outcome),
                });
                try std.testing.expect(runtime.take() == null);
                expect = .idle;
                requester = null;
            } else try std.testing.expect(runtime.take() == null),
            3 => {
                const who: *const anyopaque = if (next.flag()) &agent_a else &agent_b;
                runtime.forget(who);
                if (requester == who) requester = null;
            },
            else => {
                runtime.deinit(std.testing.allocator);
                try std.testing.expect(runtime.task == null);
                try std.testing.expect(runtime.outcome == null);
                expect = .idle;
                requester = null;
                scripted.release.store(false, .seq_cst);
            },
        }
    }
}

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

test "clipboard reads keep one read at a time on fuzzed step sequences" {
    const fuzz_seed = @import("fuzz_seed");
    const Read = fuzz_seed.Read;
    const yes: Read = .{ .int = 1 };
    const no: Read = .{ .int = 0 };
    const Seed = struct {
        fn step(comptime number: u8) [2]Read {
            return .{ .{ .eos = false }, fuzz_seed.value(u8, number) };
        }
        fn verdict(comptime index: u8) [1]Read {
            return .{fuzz_seed.ranged(u8, index)};
        }
    };
    const seeds = [_][]const u8{
        "",
        fuzz_seed.encode(&(Seed.step(0) ++ [_]Read{ yes, yes } ++ Seed.step(1) ++ Seed.verdict(0) ++ Seed.step(1) ++ Seed.step(0) ++ [_]Read{ no, no } ++ Seed.step(2))),
        fuzz_seed.encode(&(Seed.step(0) ++ [_]Read{ yes, no } ++ Seed.step(0) ++ [_]Read{ no, yes } ++ Seed.step(3) ++ [_]Read{no} ++ Seed.step(0) ++ [_]Read{ yes, yes } ++ Seed.step(1) ++ Seed.verdict(1) ++ Seed.step(2) ++ Seed.step(2))),
        fuzz_seed.encode(&(Seed.step(0) ++ [_]Read{ yes, yes } ++ Seed.step(1) ++ Seed.verdict(2) ++ Seed.step(5) ++ [_]Read{ no, no } ++ Seed.step(4) ++ Seed.step(0) ++ [_]Read{ no, yes } ++ Seed.step(2))),
    };
    try fuzz_seed.expectSeedsReadWhole({}, fuzzClipboardRead, seeds[1..]);
    const plays = [_][]const u8{ &.{ 0, 1, 1, 0, 2 }, &.{ 0, 0, 3, 0, 1, 2, 2 }, &.{ 0, 1, 5, 4, 0, 2 } };
    for (seeds[1..], plays) |seed, play| {
        var smith: std.testing.Smith = .{ .in = seed };
        var played: PlayedSteps = .{ .inner = .{ .smith = &smith } };
        try playSequence(&played);
        try std.testing.expectEqualSlices(u8, play, played.steps[0..played.len]);
    }
    try std.testing.fuzz({}, fuzzClipboardRead, .{ .corpus = &(seeds ++ @import("fuzz_corpus").clipboard_read.*) });
}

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

fn fuzzClipboardRead(_: void, smith: *std.testing.Smith) !void {
    try playSequence(SmithSteps{ .smith = smith });
}

test "clipboard reads keep one read at a time on seeded random step sequences" {
    var prng = std.Random.DefaultPrng.init(0xc11b_0a2d);
    for (0..300) |_| {
        var steps: RandomSteps = .{ .random = prng.random(), .left = 1 + prng.random().uintLessThan(usize, 24) };
        try playSequence(&steps);
    }
}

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

test "clipboard reads survive the worker finishing at any moment around take and shutdown" {
    var jitter: JitterLoader = .{ .prng = std.Random.DefaultPrng.init(0x7a5e_5eed) };
    var prng = std.Random.DefaultPrng.init(0x0dd5_eed5);
    var taken: usize = 0;
    for (0..500) |_| {
        var runtime: Runtime = .{ .loader = .{ .ctx = &jitter, .load = JitterLoader.load } };
        try std.testing.expectEqual(Start.started, try runtime.start(std.testing.allocator, &agent_a, .notice));
        io_mod.sleep(prng.random().uintLessThan(u64, 300) * std.time.ns_per_us);
        if (prng.random().boolean()) {
            if (runtime.take()) |finished| {
                var owned = finished;
                owned.outcome.deinit(std.testing.allocator);
                taken += 1;
                try std.testing.expect(runtime.take() == null);
            }
        }
        runtime.deinit(std.testing.allocator);
        try std.testing.expect(runtime.task == null);
        try std.testing.expect(runtime.outcome == null);
    }
    try std.testing.expect(taken <= 500);
}
