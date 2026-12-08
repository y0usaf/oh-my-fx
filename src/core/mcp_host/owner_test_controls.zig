const std = @import("std");
const builtin = @import("builtin");

pub const ReadyOutcome = enum { ready, eof, timeout };

pub const SpawnHook = *const fn (
    io: std.Io,
    fx_home: []const u8,
    ready_write_fd: std.posix.fd_t,
) ?std.c.pid_t;

pub var spawn_hook: if (builtin.is_test) ?SpawnHook else void = if (builtin.is_test) null else {};

pub var on_listening_hook: if (builtin.is_test) ?*const fn (io: std.Io) void else void = if (builtin.is_test) null else {};

pub var on_connect_attempt: if (builtin.is_test) ?*const fn (connected: bool) void else void = if (builtin.is_test) null else {};

pub var on_ready_outcome: if (builtin.is_test) ?*const fn (outcome: ReadyOutcome) void else void = if (builtin.is_test) null else {};

pub var now_ms_hook: if (builtin.is_test) ?*const fn () i64 else void = if (builtin.is_test) null else {};

pub var sleep_ms_hook: if (builtin.is_test) ?*const fn (pause_ms: u64) void else void = if (builtin.is_test) null else {};

pub var on_connections_reaped: if (builtin.is_test) ?*const fn (io: std.Io, reaped_count: usize) void else void = if (builtin.is_test) null else {};

pub var poll_ms_override: if (builtin.is_test) ?u32 else void = if (builtin.is_test) null else {};

pub var held_configs: if (builtin.is_test) ?*std.atomic.Value(usize) else void = if (builtin.is_test) null else {};
