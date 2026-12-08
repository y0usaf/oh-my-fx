const std = @import("std");
const io_mod = @import("../shared/io.zig");
const process_group = @import("../shared/process_group.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const testing_pid = @import("../shared/testing_pid.zig");
const apply = @import("apply.zig");
const process_tree = @import("../execution/process_tree.zig");
const records = @import("records.zig");

pub const default_deadline_ms: u64 = 5000;

const trace_scope = "rex_rule";
const poll_step_ms: u64 = 20;
const read_buf_bytes = 4096;
const max_stdout_bytes = records.max_answer_bytes;

pub const Cli = struct {
    rex_path: []const u8,
    block: []const u8,
    deadline_ms: u64 = default_deadline_ms,
    cancel: *std.atomic.Value(bool),

    pub fn rex(self: *Cli) apply.Rex {
        return .{
            .ctx = self,
            .records = recordsFn,
            .check = checkFn,
            .reload = reloadFn,
            .pause = pauseFn,
        };
    }

    fn from(ctx: *anyopaque) *Cli {
        return @ptrCast(@alignCast(ctx));
    }

    fn recordsFn(ctx: *anyopaque, out: []u8) ?[]const u8 {
        const self = from(ctx);
        const argv = [_][]const u8{ self.rex_path, "block", "call", "-b", self.block, "program_resume_records" };
        const cap = @min(out.len, max_stdout_bytes);
        return self.capture(&argv, out[0..cap]);
    }

    fn checkFn(ctx: *anyopaque, init_path: []const u8) bool {
        const self = from(ctx);
        const argv = [_][]const u8{ self.rex_path, "config", "check", init_path };
        return self.exitsOk(&argv);
    }

    fn reloadFn(ctx: *anyopaque) bool {
        const self = from(ctx);
        const argv = [_][]const u8{ self.rex_path, "config", "reload" };
        return self.exitsOk(&argv);
    }

    fn pauseFn(ctx: *anyopaque, ms: u64) bool {
        const self = from(ctx);
        var remaining = ms;
        while (true) {
            if (self.cancel.load(.acquire)) return false;
            if (remaining == 0) return true;
            const step: u64 = @min(remaining, poll_step_ms);
            io_mod.sleep(step * std.time.ns_per_ms);
            remaining -= step;
        }
    }

    fn exitsOk(self: *Cli, argv: []const []const u8) bool {
        var buf: [max_stdout_bytes]u8 = undefined;
        return self.capture(argv, &buf) != null;
    }

    fn capture(self: *Cli, argv: []const []const u8, out: []u8) ?[]const u8 {
        const io = io_mod.getIo();
        const spawned = process_group.spawn(io, .{
            .argv = argv,
            .stdin = .ignore,
            .stdout = .pipe,
            .stderr = .ignore,
            .pgid = 0,
        }, .{}) catch |err| {
            traceFailure("spawn", err);
            return null;
        };
        var child = spawned.child;
        defer reap(io, &child);
        defer process_group.release(spawned.slot);

        const pid = child.id orelse return null;
        const stdout = child.stdout orelse return null;
        const budget_ms: i64 = std.math.cast(i64, self.deadline_ms) orelse std.math.maxInt(i64);
        var watch: Watch = .{
            .pid = pid,
            .deadline_at_ms = io_mod.awakeMilliTimestamp() +| budget_ms,
            .cancel = self.cancel,
        };
        var watcher = io.concurrent(Watch.run, .{&watch}) catch |err| {
            traceFailure("watch task", err);
            return null;
        };
        const bytes = readBounded(io, stdout, out);
        if (bytes == null) killGroup(pid);
        waitForLeader(pid);
        watch.done.store(true, .release);
        watcher.await(io);

        killGroup(pid);
        const captured = bytes orelse return null;
        const term = child.wait(io) catch |err| {
            traceFailure("wait", err);
            return null;
        };
        return switch (term) {
            .exited => |code| if (code == 0) captured else null,
            .signal, .stopped, .unknown => null,
        };
    }
};

const Watch = struct {
    pid: std.process.Child.Id,
    deadline_at_ms: i64,
    cancel: *const std.atomic.Value(bool),
    done: std.atomic.Value(bool) = .init(false),

    fn run(self: *Watch) void {
        while (!self.done.load(.acquire)) {
            if (self.cancel.load(.acquire) or io_mod.awakeMilliTimestamp() >= self.deadline_at_ms) {
                killGroup(self.pid);
                return;
            }
            io_mod.sleep(poll_step_ms * std.time.ns_per_ms);
        }
    }
};

fn waitForLeader(pid: std.process.Child.Id) void {
    if (process_tree.waitUntilExitedUncollected(pid)) |_| {} else |err| {
        traceFailure("wait for the leader", err);
        killGroup(pid);
    }
}

fn killGroup(pid: std.process.Child.Id) void {
    std.posix.kill(-pid, std.posix.SIG.KILL) catch |err| switch (err) {
        error.ProcessNotFound, error.PermissionDenied => {},
        else => traceFailure("kill group", err),
    };
}

fn reap(io: std.Io, child: *std.process.Child) void {
    if (child.id) |pid| killGroup(pid);
    child.kill(io);
}

fn readBounded(io: std.Io, file: std.Io.File, out: []u8) ?[]const u8 {
    var read_buf: [read_buf_bytes]u8 = undefined;
    var reader = file.readerStreaming(io, &read_buf);
    const got = reader.interface.readSliceShort(out) catch |err| {
        traceFailure("read", err);
        return null;
    };
    if (got < out.len) return out[0..got];
    _ = reader.interface.takeByte() catch |err| switch (err) {
        error.EndOfStream => return out[0..got],
        else => {
            traceFailure("read", err);
            return null;
        },
    };
    debug_trace.logf(trace_scope, "rex output over the cap bytes={d}", .{out.len});
    return null;
}

fn traceFailure(step: []const u8, err: anyerror) void {
    debug_trace.logf(trace_scope, "rex call failed step={s} error={s}", .{ step, @errorName(err) });
}

const testing = std.testing;

const Fake = struct {
    tmp: testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    root: []const u8,

    fn create(script: []const u8) !Fake {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        errdefer arena.deinit();
        const root = try io_mod.dirRealpathAlloc(arena.allocator(), tmp.dir, ".");
        var fake: Fake = .{ .tmp = tmp, .arena = arena, .root = root };
        try fake.writeRex(script);
        return fake;
    }

    fn deinit(self: *Fake) void {
        self.arena.deinit();
        self.tmp.cleanup();
    }

    fn join(self: *Fake, name: []const u8) ![]const u8 {
        return std.Io.Dir.path.join(self.arena.allocator(), &.{ self.root, name });
    }

    fn writeRex(self: *Fake, script: []const u8) !void {
        const io = io_mod.getIo();
        try self.tmp.dir.writeFile(io, .{ .sub_path = "rex", .data = script });
        try self.tmp.dir.setFilePermissions(io, "rex", std.Io.File.Permissions.fromMode(0o755), .{});
    }

    fn cli(self: *Fake, cancel: *std.atomic.Value(bool)) !Cli {
        return .{ .rex_path = try self.join("rex"), .block = "fx.block", .cancel = cancel };
    }

    fn readPid(self: *Fake, name: []const u8) !std.posix.pid_t {
        const text = try self.tmp.dir.readFileAlloc(io_mod.getIo(), name, self.arena.allocator(), .limited(64));
        return testing_pid.parse(text);
    }
};

const CancelLater = struct {
    cancel: *std.atomic.Value(bool),

    fn run(self: *CancelLater) void {
        io_mod.sleep(100 * std.time.ns_per_ms);
        self.cancel.store(true, .release);
    }
};
