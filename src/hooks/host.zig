const std = @import("std");
const config = @import("config.zig");

pub const EnvVar = struct { name: []const u8, value: []const u8 };

pub const ProcessRequest = struct {
    argv: []const []const u8,
    stdin: []const u8,
    cwd: []const u8,
    env: []const EnvVar,
    timeout_ms: u32,
    stdout_limit: usize,
    stderr_limit: usize,
    cancel: ?*const std.atomic.Value(bool),
};

const Exited = struct {
    code: u8,
    stdout: []u8,
    stderr: []u8,
    stdout_overflow: bool = false,
};

pub const ProcessResult = union(enum) {
    exited: Exited,
    signaled: struct { signal: u32, stderr: []u8 },
    spawn_failed: []u8,
    timed_out,
    cancelled,
};

pub const Host = struct {
    ctx: *anyopaque,
    run_process: *const fn (ctx: *anyopaque, alloc: std.mem.Allocator, request: ProcessRequest) std.mem.Allocator.Error!ProcessResult,
    now_ms: *const fn (ctx: *anyopaque) u64,
    trace: *const fn (ctx: *anyopaque, line: []const u8) void,
    hook_gate: ?*const fn (ctx: *anyopaque, alloc: std.mem.Allocator, hook: *const config.Hook) std.mem.Allocator.Error!Gate = null,
};

pub const Gate = enum {
    run,
    waits,
    changed,
};
