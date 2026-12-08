const std = @import("std");
const builtin = @import("builtin");
const io_mod = @import("../shared/io.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const apply = @import("apply.zig");
const gate = @import("gate.zig");
const rex_cli = @import("rex_cli.zig");

pub const StartArgs = struct {
    env: gate.Env,
    workspace_root: []const u8,
    state_dir: []const u8,
    sessions_dir: []const u8,
    exe_path: ?[]const u8,
    setting_on: bool,
    pid: u32,
};

const trace_scope = "rex_rule";

pub const Installer = struct {
    started: bool = false,
    immediate: ?apply.Outcome = null,
    job: ?*Job = null,
    future: ?std.Io.Future(void) = null,
    taken: bool = false,

    pub fn start(self: *Installer, alloc: std.mem.Allocator, args: StartArgs) void {
        if (self.started) return;
        self.started = true;
        if (comptime builtin.single_threaded) {
            self.immediate = .none;
            return;
        }
        const maybe_job = Job.create(alloc, args) catch |err| {
            debug_trace.logf(trace_scope, "installer did not start error={s}", .{@errorName(err)});
            self.immediate = .none;
            return;
        };
        const job = maybe_job orelse {
            self.immediate = .none;
            return;
        };
        self.future = io_mod.getIo().concurrent(Job.run, .{job}) catch |err| {
            debug_trace.logf(trace_scope, "installer task did not start error={s}", .{@errorName(err)});
            job.destroy();
            self.immediate = .none;
            return;
        };
        self.job = job;
    }

    pub fn takeOutcome(self: *Installer) ?apply.Outcome {
        if (self.taken) return null;
        const outcome = if (self.job) |job| blk: {
            if (!job.finished.load(.acquire)) return null;
            break :blk job.outcome;
        } else self.immediate orelse return null;
        self.taken = true;
        return outcome;
    }

    pub fn stopForProcessExit(self: *Installer) void {
        if (comptime builtin.single_threaded) return;
        const job = self.job orelse return;
        job.cancel.store(true, .release);
        if (self.future) |*future| {
            future.await(io_mod.getIo());
            self.future = null;
        }
    }

    pub fn deinit(self: *Installer) void {
        self.stopForProcessExit();
        if (self.job) |job| job.destroy();
        self.job = null;
    }
};

const Job = struct {
    alloc: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    env: gate.EnvPass,
    workspace_root: []const u8,
    state_dir: []const u8,
    sessions_dir: []const u8,
    exe_path: ?[]const u8,
    setting_on: bool,
    pid: u32,
    cancel: std.atomic.Value(bool) = .init(false),
    finished: std.atomic.Value(bool) = .init(false),
    outcome: apply.Outcome = .none,

    fn create(alloc: std.mem.Allocator, args: StartArgs) !?*Job {
        const job = try alloc.create(Job);
        job.* = .{
            .alloc = alloc,
            .arena = std.heap.ArenaAllocator.init(alloc),
            .env = undefined,
            .workspace_root = undefined,
            .state_dir = undefined,
            .sessions_dir = undefined,
            .exe_path = null,
            .setting_on = args.setting_on,
            .pid = args.pid,
        };
        errdefer job.destroy();

        const a = job.arena.allocator();
        job.env = gate.envAllows(a, args.env) orelse {
            job.destroy();
            return null;
        };
        job.workspace_root = try a.dupe(u8, args.workspace_root);
        job.state_dir = try a.dupe(u8, args.state_dir);
        job.sessions_dir = try a.dupe(u8, args.sessions_dir);
        job.exe_path = if (args.exe_path) |exe| try a.dupe(u8, exe) else null;
        return job;
    }

    fn destroy(job: *Job) void {
        const alloc = job.alloc;
        job.arena.deinit();
        alloc.destroy(job);
    }

    fn run(job: *Job) void {
        job.outcome = job.attempt();
        job.finished.store(true, .release);
    }

    fn attempt(job: *Job) apply.Outcome {
        const rex_path = gate.rexPath(job.arena.allocator(), job.env.rex_bin_dir, job.workspace_root) orelse return .none;
        var cli: rex_cli.Cli = .{
            .rex_path = rex_path,
            .block = job.env.block,
            .cancel = &job.cancel,
        };
        return apply.run(job.alloc, cli.rex(), .{
            .config_dir = job.env.config_dir,
            .state_dir = job.state_dir,
            .sessions_dir = job.sessions_dir,
            .exe_path = job.exe_path,
        }, job.pid, job.setting_on);
    }
};

const testing = std.testing;
