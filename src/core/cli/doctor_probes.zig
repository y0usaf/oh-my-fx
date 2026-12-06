const std = @import("std");
const builtin = @import("builtin");
const model_catalog = @import("../gateway/model_catalog.zig");
const gateway_provider = @import("../gateway/gateway_provider.zig");
const credentials = @import("../auth/credentials.zig");
const model_provider = @import("../config/model_provider.zig");
const mcp_runtime = @import("../mcp_host/runtime.zig");
const output_contracts = @import("../output/output_contracts.zig");
const process_tree = @import("../execution/process_tree.zig");
const command_lex = @import("../shell_command/command_lex.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const fmt_rt = @import("../shared/fmt_rt.zig");
const io_mod = @import("../shared/io.zig");
const process_group = @import("../shared/process_group.zig");
const testing_close_hold = @import("../shared/testing_close_hold.zig");
const testing_pid = @import("../shared/testing_pid.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const doctor_runtime = @import("doctor_runtime.zig");
const child_status = @import("doctor_child_status.zig");

const Allocator = std.mem.Allocator;
const Check = doctor_runtime.Check;
const CheckStatus = doctor_runtime.CheckStatus;
const ServerResult = output_contracts.McpServerResult;
const ChildStatusReader = child_status.ChildStatusReader;
const appendCheck = doctor_runtime.appendCheckOwnedFix;
const appendStaticFix = doctor_runtime.appendCheckOwnedStaticFix;

const default_deadline_ms: i64 = 5_000;
const max_test_deadline_ms: i64 = 60_000;
const reap_grace_ms: i64 = 1_000;
const stop_land_ms: i64 = 100;
const poll_ms: u64 = 5;
const min_server_checks: usize = 4;
const max_server_checks: usize = 16;
const max_check_share_ms: i64 = 1_000;
const check_share_divisor: i64 = 4;
const gh_auth_required: u8 = 4;

pub fn deadlineMs() i64 {
    return parseDeadlineMs(io_mod.getenv("FX_TEST_DOCTOR_DEADLINE_MS"));
}

fn parseDeadlineMs(raw: ?[]const u8) i64 {
    const value = std.fmt.parseInt(i64, raw orelse return default_deadline_ms, 10) catch return default_deadline_ms;
    if (value < 0 or value > max_test_deadline_ms) return default_deadline_ms;
    return value;
}

pub const CatalogOutcome = union(enum) {
    loaded: struct {
        has_model: bool,
        refused_key: bool,
        public_only: ?credentials.CatalogPublicOnlyReason,
    },
    failed: model_catalog.FailureCategory,
};

pub const CatalogProbe = struct {
    provider: gateway_provider.CliModelCatalogProvider,
    access: credentials.CatalogAccess,
    endpoint: []const u8,
    model: []const u8,
    cancel: std.atomic.Value(bool) = .init(false),
    done: std.atomic.Value(bool) = .init(false),
    in_time: bool = false,
    start_error: ?anyerror = null,
    outcome: CatalogOutcome = .{ .failed = .runtime },
    task: ?std.Io.Future(void) = null,

    fn run(self: *CatalogProbe) void {
        const result = self.provider.fetch(std.heap.c_allocator, .{
            .access = self.access,
            .endpoint = self.endpoint,
            .cancel_flag = &self.cancel,
        });
        self.outcome = switch (result) {
            .loaded => |loaded| .{ .loaded = .{
                .has_model = contains(loaded.ids.items, self.model),
                .refused_key = if (loaded.provenance.fallback_failure) |f| f.category == .authentication else false,
                .public_only = loaded.provenance.access.public_only_reason,
            } },
            .failure => |failed| .{ .failed = failed.failure.category },
        };
        self.done.store(true, .release);
    }

    pub fn start(self: *CatalogProbe) void {
        self.task = io_mod.getIo().concurrent(run, .{self}) catch |err| {
            debug_trace.logf("doctor", "provider check could not start err={s}", .{@errorName(err)});
            self.start_error = err;
            self.done.store(true, .release);
            return;
        };
    }

    fn finish(self: *CatalogProbe, io: std.Io) void {
        self.in_time = self.done.load(.acquire);
        var task = self.task orelse return;
        self.task = null;
        if (self.in_time) return task.await(io);
        self.cancel.store(true, .release);
        task.cancel(io);
        debug_trace.logf("doctor", "provider check did not finish by the deadline; its late result is dropped", .{});
    }
};

fn contains(ids: []const []u8, model: []const u8) bool {
    for (ids) |id| if (std.mem.eql(u8, id, model)) return true;
    return false;
}

pub const ProcessProbe = struct {
    name: []const u8,
    argv: []const []const u8 = &.{},
    child: std.process.Child = undefined,
    slot: process_group.Slot = undefined,
    pid: std.posix.pid_t = 0,
    spawn_error: ?anyerror = null,
    not_started: bool = false,
    start_cutoff: bool = false,
    stopped: std.atomic.Value(bool) = .init(false),
    done: std.atomic.Value(bool) = .init(false),
    term: ?std.process.Child.Term = null,
    status: ?*ChildStatusReader = null,
    stop_landed: bool = false,
    started_at: i64 = 0,
    stopped_after_ms: i64 = 0,

    fn create(alloc: Allocator, name: []const u8, argv: []const []const u8, status: ?*ChildStatusReader) !*ProcessProbe {
        const probe = try alloc.create(ProcessProbe);
        probe.* = .{ .name = name, .argv = argv, .status = status };
        return probe;
    }

    fn spawn(self: *ProcessProbe, waiters: *std.Io.Group, environ_map: ?*const std.process.Environ.Map) void {
        installStopHandler();
        debug_trace.logf("doctor", "starting check {s}", .{self.name});
        const io = io_mod.getIo();
        self.started_at = io_mod.milliTimestamp();
        const spawned = process_group.spawn(io, .{
            .argv = self.argv,
            .environ_map = environ_map,
            .stdin = .ignore,
            .stdout = if (self.status != null) .pipe else .ignore,
            .stderr = .ignore,
            .pgid = 0,
        }, .{}) catch |err| {
            self.spawn_error = err;
            self.done.store(true, .release);
            return;
        };
        self.child = spawned.child;
        self.slot = spawned.slot;
        self.pid = self.child.id.?;
        waiters.concurrent(io, waitForExit, .{self}) catch |err| {
            debug_trace.logf("doctor", "check {s} has no task to wait for it err={s}; killing it with what it started", .{ self.name, @errorName(err) });
            stopTrees(&.{self});
            process_group.release(self.slot);
            self.child.kill(io);
            self.spawn_error = err;
            self.done.store(true, .release);
        };
    }

    fn waitForExit(self: *ProcessProbe) void {
        const io = io_mod.getIo();
        if (self.child.stdout) |file| {
            var chunk: [4096]u8 = undefined;
            while (true) {
                const n = file.readStreaming(io, &.{&chunk}) catch |err| {
                    if (err == error.Canceled) debug_trace.logf("doctor", "check {s}: stopped reading its output, which a process outside its group held open", .{self.name});
                    break;
                };
                if (n == 0) break;
                if (self.status) |reader| reader.feed(chunk[0..n]);
            }
        }
        if (self.status) |reader| reader.end();
        const protection = io.swapCancelProtection(.blocked);
        self.term = self.child.wait(io) catch null;
        _ = io.swapCancelProtection(protection);
        process_group.release(self.slot);
        std.posix.kill(-self.pid, .KILL) catch {};
        self.done.store(true, .release);
    }
};

fn stopTrees(probes: []const *ProcessProbe) void {
    for (probes) |p| if (!p.done.load(.acquire) and p.pid != 0) std.posix.kill(-p.pid, .STOP) catch {};
    const limit = io_mod.milliTimestamp() + stop_land_ms;
    while (true) {
        var waiting = false;
        for (probes) |p| {
            if (p.stop_landed or p.pid == 0) continue;
            if (p.done.load(.acquire) or (process_tree.processIsStopped(std.heap.c_allocator, p.pid) catch false)) {
                p.stop_landed = true;
            } else {
                waiting = true;
            }
        }
        if (!waiting or io_mod.milliTimestamp() >= limit) break;
        io_mod.sleep(std.time.ns_per_ms);
    }
    for (probes) |p| {
        if (p.done.load(.acquire) or p.pid == 0) continue;
        if (!p.stop_landed) debug_trace.logf("doctor", "check {s} did not stop within {d} ms; killing it with what it started anyway", .{ p.name, stop_land_ms });
        killTree(p.pid);
    }
}

var test_after_listing: if (builtin.is_test) ?*const fn (root: std.posix.pid_t) void else void = if (builtin.is_test) null else {};

var test_after_stop: if (builtin.is_test) ?*const fn (root: std.posix.pid_t) void else void = if (builtin.is_test) null else {};

var test_after_relisting: if (builtin.is_test) ?*const fn (root: std.posix.pid_t) void else void = if (builtin.is_test) null else {};

const max_stop_rounds: usize = 8;

fn killTree(pid: std.posix.pid_t) void {
    var tree = process_tree.Tracker.init(std.heap.c_allocator) catch return killGroup(pid);
    defer tree.deinit();
    tree.refresh(pid) catch |err| debug_trace.logf("doctor", "check {d}: could not list the processes it started err={s}", .{ pid, @errorName(err) });
    if (builtin.is_test) if (test_after_listing) |hook| hook(pid);
    const outside_group = tree.processes.items.len > 0;
    if (outside_group) stopUntilNoneNew(&tree, pid);
    killGroup(pid);
    if (!outside_group) return;
    const outside = tree.signalOutsideProcessGroupChecked(.KILL, pid);
    if (outside.incomplete) debug_trace.logf("doctor", "check {d}: some processes it started outside its group could not be killed", .{pid});
}

fn killGroup(pid: std.posix.pid_t) void {
    std.posix.kill(-pid, .KILL) catch std.posix.kill(pid, .KILL) catch {};
}

fn stopUntilNoneNew(tree: *process_tree.Tracker, pid: std.posix.pid_t) void {
    for (0..max_stop_rounds) |_| {
        tree.stopAll();
        if (builtin.is_test) if (test_after_stop) |hook| hook(pid);
        waitForStops(tree);
        const known = tree.processes.items.len;
        tree.refresh(pid) catch |err| debug_trace.logf("doctor", "check {d}: could not list the processes it started again err={s}", .{ pid, @errorName(err) });
        if (builtin.is_test) if (test_after_relisting) |hook| hook(pid);
        if (tree.processes.items.len == known) return;
    }
    debug_trace.logf("doctor", "check {d}: what it started still started more after {d} stops; killing what doctor found", .{ pid, max_stop_rounds });
}

fn waitForStops(tree: *const process_tree.Tracker) void {
    const limit = io_mod.milliTimestamp() + stop_land_ms;
    while (true) {
        const landed = for (tree.processes.items) |process| {
            if (process.exited) continue;
            if (!(process_tree.processIsStopped(std.heap.c_allocator, process.pid) catch false)) break false;
        } else true;
        if (landed or io_mod.milliTimestamp() >= limit) return;
        io_mod.sleep(std.time.ns_per_ms);
    }
}

const ending_signals = [_]std.posix.SIG{ .INT, .TERM, .HUP };
var stop_signal: std.atomic.Value(@typeInfo(std.posix.SIG).@"enum".tag_type) = .init(0);
var previous_actions: [ending_signals.len]std.posix.Sigaction = undefined;
var handles_ending_signals = false;

fn installStopHandler() void {
    if (handles_ending_signals or builtin.is_test) return;
    handles_ending_signals = true;
    const action: std.posix.Sigaction = .{
        .handler = .{ .handler = recordStopSignal },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    for (ending_signals, &previous_actions) |sig, *previous| {
        std.posix.sigaction(sig, &action, previous);
        if (previous.handler.handler == std.posix.SIG.IGN) std.posix.sigaction(sig, previous, null);
    }
}

fn restoreSignalActions() void {
    if (!handles_ending_signals) return;
    handles_ending_signals = false;
    for (ending_signals, previous_actions) |sig, previous| std.posix.sigaction(sig, &previous, null);
}

fn recordStopSignal(sig: std.posix.SIG) callconv(.c) void {
    _ = stop_signal.cmpxchgStrong(0, @backingInt(sig), .seq_cst, .seq_cst);
}

pub fn stopRequested() bool {
    return stop_signal.load(.seq_cst) != 0;
}

fn stopping(hung_up: *const std.atomic.Value(bool)) bool {
    return stopRequested() or hung_up.load(.seq_cst);
}

const terminal_open: std.atomic.Value(bool) = .init(false);

pub fn endBySignal(sig: std.posix.SIG) void {
    _ = std.c.raise(sig);
}

fn readsAsOption(name: []const u8) bool {
    return name.len > 0 and name[0] == '-';
}

pub fn serverCap() usize {
    return serverCapFor(std.Thread.getCpuCount() catch min_server_checks);
}

fn serverCapFor(cpus: usize) usize {
    return std.math.clamp(cpus, min_server_checks, max_server_checks);
}

fn checkShareMs(limit_ms: i64) i64 {
    return @min(max_check_share_ms, @divTrunc(limit_ms, check_share_divisor));
}

const DropReason = enum { cutoff, limit, signal, hang_up };

pub const ServerChecks = struct {
    probes: []const *ProcessProbe = &.{},
    next: usize = 0,
    cap: usize = 1,
    last_start: i64 = std.math.maxInt(i64),
    hung_up: *const std.atomic.Value(bool) = &terminal_open,

    pub fn startMore(self: *ServerChecks, waiters: *std.Io.Group, deadline: i64) void {
        while (self.next < self.probes.len and self.running() < self.cap) {
            if (io_mod.milliTimestamp() >= self.last_start) return self.dropQueued(.cutoff);
            if (stopping(self.hung_up) or io_mod.milliTimestamp() >= deadline) return;
            self.probes[self.next].spawn(waiters, null);
            self.next += 1;
        }
    }

    fn running(self: *const ServerChecks) usize {
        var count: usize = 0;
        for (self.probes[0..self.next]) |p| {
            if (!p.done.load(.acquire)) count += 1;
        }
        return count;
    }

    fn dropQueued(self: *ServerChecks, reason: DropReason) void {
        const why = switch (reason) {
            .cutoff => "too little of doctor's limit was left to start it",
            .limit => "doctor's limit came while it waited for a slot",
            .signal => "doctor got a signal first",
            .hang_up => "doctor's terminal hung up first",
        };
        for (self.probes[self.next..]) |p| {
            debug_trace.logf("doctor", "check {s} was never started, since {s}; dropping it", .{ p.name, why });
            p.start_cutoff = reason == .cutoff;
            p.not_started = true;
            p.done.store(true, .release);
        }
        self.next = self.probes.len;
    }
};

pub fn startServerChildren(
    alloc: Allocator,
    waiters: *std.Io.Group,
    processes: *std.ArrayList(*ProcessProbe),
    statuses: []const mcp_runtime.Status,
    self_exe: []const u8,
    deadline: i64,
    limit_ms: i64,
    cap: usize,
    hung_up: *const std.atomic.Value(bool),
) !ServerChecks {
    const first = processes.items.len;
    for (statuses) |status| {
        if (status.state != .idle or readsAsOption(status.name)) continue;
        try processes.ensureUnusedCapacity(alloc, 1);
        const name = try alloc.dupe(u8, status.name);
        const argv = try alloc.dupe([]const u8, &.{ self_exe, "mcp", "show", name, "--json" });
        const reader = try alloc.create(ChildStatusReader);
        reader.init();
        processes.appendAssumeCapacity(try ProcessProbe.create(alloc, name, argv, reader));
    }
    var servers: ServerChecks = .{
        .probes = try alloc.dupe(*ProcessProbe, processes.items[first..]),
        .cap = @max(1, cap),
        .last_start = deadline - checkShareMs(limit_ms),
        .hung_up = hung_up,
    };
    servers.startMore(waiters, deadline);
    return servers;
}

pub fn startGh(alloc: Allocator, waiters: *std.Io.Group, processes: *std.ArrayList(*ProcessProbe), hung_up: *const std.atomic.Value(bool)) !?*ProcessProbe {
    if (stopping(hung_up)) {
        const why = if (stopRequested()) "doctor got a signal first" else "doctor's terminal hung up first";
        debug_trace.logf("doctor", "check gh was never started, since {s}", .{why});
        return null;
    }
    try processes.ensureUnusedCapacity(alloc, 1);
    const probe = try ProcessProbe.create(alloc, "gh", &.{ "gh", "repo", "view", "--json", "url" }, null);
    processes.appendAssumeCapacity(probe);
    var environ = io_mod.cloneEnvironMap(alloc) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            probe.spawn_error = err;
            probe.done.store(true, .release);
            return probe;
        },
    };
    defer environ.deinit();
    try environ.put("GH_PROMPT_DISABLED", "1");
    try environ.put("GH_NO_UPDATE_NOTIFIER", "1");
    probe.spawn(waiters, &environ);
    return probe;
}

fn allDone(catalog: ?*CatalogProbe, processes: []const *ProcessProbe) bool {
    if (catalog) |c| if (!c.done.load(.acquire)) return false;
    for (processes) |p| if (!p.done.load(.acquire)) return false;
    return true;
}

pub fn wait(deadline: i64, catalog: ?*CatalogProbe, processes: []const *ProcessProbe, waiters: *std.Io.Group, servers: ?*ServerChecks, hung_up: *const std.atomic.Value(bool)) ?std.posix.SIG {
    const io = io_mod.getIo();
    while (true) {
        if (servers) |queue| queue.startMore(waiters, deadline);
        if (io_mod.milliTimestamp() >= deadline or allDone(catalog, processes) or stopping(hung_up)) break;
        io_mod.sleep(poll_ms * std.time.ns_per_ms);
    }
    const reason: DropReason = if (stopRequested()) .signal else if (hung_up.load(.seq_cst)) .hang_up else .limit;
    if (servers) |queue| queue.dropQueued(reason);
    const why = switch (reason) {
        .signal => "before doctor got a signal",
        .hang_up => "before doctor's terminal hung up",
        .limit, .cutoff => "by the deadline",
    };
    if (catalog) |c| c.finish(io);
    const stopped_at = io_mod.milliTimestamp();
    for (processes) |p| if (!p.done.load(.acquire) and p.pid != 0) {
        debug_trace.logf("doctor", "check {s} did not finish {s}; killing it with what it started and dropping its late result", .{ p.name, why });
        p.stopped_after_ms = stopped_at - p.started_at;
        p.stopped.store(true, .release);
    };
    stopTrees(processes);
    const reap_deadline = io_mod.milliTimestamp() + reap_grace_ms;
    while (io_mod.milliTimestamp() < reap_deadline and !allDone(null, processes)) {
        io_mod.sleep(poll_ms * std.time.ns_per_ms);
    }
    for (processes) |p| if (!p.done.load(.acquire)) {
        debug_trace.logf("doctor", "check {s} was not reaped within the grace; cancelling its waiter", .{p.name});
    };
    waiters.cancel(io);
    restoreSignalActions();
    const raw = stop_signal.load(.seq_cst);
    if (raw == 0) return null;
    return @fromBackingInt(raw);
}

pub const Waiting = struct {
    provider: ?model_provider.ProviderId = null,
    mcp_servers: usize = 0,
    gh: enum { not_checked, checking } = .not_checked,
};

pub fn waitNotice(alloc: Allocator, waiting: Waiting, deadline_ms: i64) Allocator.Error!?[]u8 {
    var parts: std.ArrayList([]const u8) = .empty;
    defer parts.deinit(alloc);
    var server_text: ?[]u8 = null;
    defer if (server_text) |text| alloc.free(text);
    if (waiting.provider) |id| try parts.append(alloc, providerLabel(id));
    if (waiting.mcp_servers > 0) {
        server_text = try fmt_rt.allocPrint(alloc, "{d} MCP server{s}", .{ waiting.mcp_servers, if (waiting.mcp_servers == 1) "" else "s" });
        try parts.append(alloc, server_text.?);
    }
    if (waiting.gh == .checking) try parts.append(alloc, "gh");
    const limit = seconds(deadline_ms);
    const p = parts.items;
    return switch (p.len) {
        0 => null,
        1 => try fmt_rt.allocPrint(alloc, "checking {s} (up to {d} s)...\n", .{ p[0], limit }),
        2 => try fmt_rt.allocPrint(alloc, "checking {s} and {s} (up to {d} s)...\n", .{ p[0], p[1], limit }),
        else => try fmt_rt.allocPrint(alloc, "checking {s}, {s}, and {s} (up to {d} s)...\n", .{ p[0], p[1], p[2], limit }),
    };
}

fn providerLabel(provider: model_provider.ProviderId) []const u8 {
    return switch (provider) {
        .gateway => "AI Gateway",
        .codex => "ChatGPT",
        .grok => "Grok",
        .google => "Google",
        .configured => "the configured provider",
    };
}

pub fn catalogChecks(
    checks: *std.ArrayList(Check),
    alloc: Allocator,
    probe: *const CatalogProbe,
    provider: model_provider.ProviderId,
    deadline_ms: i64,
) !void {
    const label = providerLabel(provider);
    const login = doctor_runtime.loginCommand(provider);
    if (probe.start_error) |err| {
        try appendStaticFix(checks, alloc, "provider", .fail, try fmt_rt.allocPrint(alloc, "fx could not start the check of {s} ({s})", .{ label, @errorName(err) }), "run fx doctor again");
        return;
    }
    if (!probe.in_time) {
        try appendStaticFix(checks, alloc, "provider", .fail, try fmt_rt.allocPrint(alloc, "could not reach {s} in {d} s", .{ label, seconds(deadline_ms) }), "check the network connection, then run fx doctor again");
        return;
    }
    switch (probe.outcome) {
        .failed => |category| switch (category) {
            .authentication => try appendStaticFix(checks, alloc, "auth", .fail, try fmt_rt.allocPrint(alloc, "{s} refused the credential", .{label}), login),
            .rate_limited => try appendStaticFix(checks, alloc, "provider", .warn, try fmt_rt.allocPrint(alloc, "{s} rate-limited the check, so the credential is not confirmed", .{label}), "run fx doctor again in a minute"),
            .malformed_response => try appendStaticFix(checks, alloc, "provider", .fail, try fmt_rt.allocPrint(alloc, "{s} sent a model list fx cannot read", .{label}), "run fx doctor again later"),
            .resource_exhausted => try appendStaticFix(checks, alloc, "provider", .fail, try alloc.dupe(u8, "fx ran out of memory reading the model list"), "close other programs, then run fx doctor again"),
            .gateway_unavailable, .http_status => try appendStaticFix(checks, alloc, "provider", .fail, try fmt_rt.allocPrint(alloc, "{s} answered the check with an error", .{label}), "run fx doctor again later"),
            .cancellation, .transport, .runtime => try appendStaticFix(checks, alloc, "provider", .fail, try fmt_rt.allocPrint(alloc, "could not reach {s}", .{label}), "check the network connection, then run fx doctor again"),
        },
        .loaded => |loaded| {
            if (loaded.refused_key) {
                try appendStaticFix(checks, alloc, "auth", .fail, try fmt_rt.allocPrint(alloc, "{s} refused the credential", .{label}), login);
            } else if (loaded.public_only) |reason| {
                const fix = if (reason == .fx_login_team_required) "fx teams" else login;
                try appendStaticFix(checks, alloc, "auth", .warn, try fmt_rt.allocPrint(alloc, "{s} sent only its public model list, so the credential is not confirmed", .{label}), fix);
            } else {
                try appendCheck(checks, alloc, "auth", .ok, try fmt_rt.allocPrint(alloc, "{s} accepted the credential", .{label}), null);
            }
            if (loaded.has_model) {
                try appendCheck(checks, alloc, "model", .ok, try fmt_rt.allocPrint(alloc, "{s} is available", .{probe.model}), null);
            } else if (loaded.public_only != null) {
                try appendStaticFix(checks, alloc, "model", .warn, try fmt_rt.allocPrint(alloc, "{s} is not in the models fx can see", .{probe.model}), "fx models");
            } else {
                try appendStaticFix(checks, alloc, "model", .fail, try fmt_rt.allocPrint(alloc, "{s} is not an available model", .{probe.model}), "fx models");
            }
        },
    }
}

fn seconds(ms: i64) i64 {
    return @max(1, @divCeil(ms, 1000));
}

pub fn serverChildChecks(
    checks: *std.ArrayList(Check),
    results: *std.ArrayList(ServerResult),
    alloc: Allocator,
    children: []const *ProcessProbe,
    deadline_ms: i64,
) !void {
    for (children) |c| {
        try results.ensureUnusedCapacity(alloc, 1);
        const found = try serverChildCheck(checks, alloc, c, deadline_ms);
        results.appendAssumeCapacity(.{ .name = c.name, .connection = found.connection, .authentication = found.authentication });
    }
}

const Found = struct {
    connection: ServerResult.Connection,
    authentication: ServerResult.Authentication = .not_checked,
};

fn mcpCommand(alloc: Allocator, verb: []const u8, name: []const u8) Allocator.Error![]u8 {
    const quoted = try command_lex.quoteWord(alloc, name);
    defer alloc.free(quoted);
    return fmt_rt.allocPrint(alloc, "fx mcp {s} {s}", .{ verb, quoted });
}

fn appendMcpCheck(checks: *std.ArrayList(Check), alloc: Allocator, status: CheckStatus, detail: []u8, verb: []const u8, name: []const u8) !void {
    const fix = mcpCommand(alloc, verb, name) catch |err| {
        alloc.free(detail);
        return err;
    };
    try appendCheck(checks, alloc, "mcp", status, detail, fix);
}

fn serverChildCheck(checks: *std.ArrayList(Check), alloc: Allocator, c: *const ProcessProbe, deadline_ms: i64) !Found {
    const failed: Found = .{ .connection = .failed };
    const timed_out: Found = .{ .connection = .timed_out };
    if (c.not_started) {
        const detail = if (c.start_cutoff)
            try fmt_rt.allocPrint(alloc, "{s} was not checked: too little of doctor's {d} s limit was left to start it", .{ c.name, seconds(deadline_ms) })
        else
            try fmt_rt.allocPrint(alloc, "{s} was not checked: doctor reached its {d} s limit before it could start the check", .{ c.name, seconds(deadline_ms) });
        try appendMcpCheck(checks, alloc, .fail, detail, "show", c.name);
        return timed_out;
    }
    if (c.stopped.load(.acquire)) {
        const tenths = @divTrunc(c.stopped_after_ms + 50, 100);
        try appendMcpCheck(checks, alloc, .fail, try fmt_rt.allocPrint(alloc, "{s} did not answer in {d}.{d} s, when doctor's {d} s limit ended", .{ c.name, @divTrunc(tenths, 10), @mod(tenths, 10), seconds(deadline_ms) }), "show", c.name);
        return timed_out;
    }
    if (c.spawn_error) |err| {
        try appendMcpCheck(checks, alloc, .fail, try fmt_rt.allocPrint(alloc, "{s} could not be checked: fx could not start a check ({s})", .{ c.name, @errorName(err) }), "show", c.name);
        return failed;
    }
    const term = c.term orelse {
        try appendMcpCheck(checks, alloc, .fail, try fmt_rt.allocPrint(alloc, "{s} could not be checked: fx lost its check", .{c.name}), "show", c.name);
        return failed;
    };
    if (term != .exited) {
        try appendMcpCheck(checks, alloc, .fail, try alloc.print("{s}: fx crashed while checking it ({f})", .{ c.name, term }), "show", c.name);
        return failed;
    }
    const parsed = c.status.?.result() catch {
        try appendMcpCheck(checks, alloc, .fail, try fmt_rt.allocPrint(alloc, "{s}: fx could not read its check", .{c.name}), "show", c.name);
        return failed;
    };
    const word = std.meta.stringToEnum(ChildWord, parsed.status) orelse return wordFailure(checks, alloc, c.name, parsed.status, parsed.err);
    switch (word) {
        .ready => {
            try appendCheck(checks, alloc, "mcp", .ok, try fmt_rt.allocPrint(alloc, "{s} ready, {d} tool{s}", .{ c.name, parsed.tools, if (parsed.tools == 1) "" else "s" }), null);
            return .{ .connection = .ready, .authentication = .ok };
        },
        .needs_login => {
            try appendMcpCheck(checks, alloc, .fail, try fmt_rt.allocPrint(alloc, "{s} needs sign-in", .{c.name}), "login", c.name);
            return .{ .connection = .failed, .authentication = .needs_login };
        },
        .connecting, .retrying, .not_started => {
            try appendMcpCheck(checks, alloc, .fail, try fmt_rt.allocPrint(alloc, "{s} did not start", .{c.name}), "show", c.name);
            return failed;
        },
        .saved_login => return .{ .connection = .not_checked },
        .failed => return wordFailure(checks, alloc, c.name, parsed.status, parsed.err),
        .disabled, .waiting_for_approval, .rejected, .not_supported, .missing_env, .invalid_env => return wordFailure(checks, alloc, c.name, parsed.status, parsed.err),
    }
}

const ChildWord = enum {
    ready,
    needs_login,
    connecting,
    retrying,
    not_started,
    saved_login,
    failed,
    disabled,
    waiting_for_approval,
    rejected,
    not_supported,
    missing_env,
    invalid_env,
};

fn wordFailure(checks: *std.ArrayList(Check), alloc: Allocator, name: []const u8, word: []const u8, err: ?[]const u8) !Found {
    try appendMcpCheck(checks, alloc, .fail, try fmt_rt.allocPrint(alloc, "{s} {s}: {s}", .{ name, word, err orelse "no detail" }), "show", name);
    return .{ .connection = .failed };
}

pub fn serverStatusChecks(checks: *std.ArrayList(Check), alloc: Allocator, statuses: []const mcp_runtime.Status) !void {
    for (statuses) |s| {
        const status, const detail = (try statusLine(alloc, s)) orelse continue;
        const fix = statusFix(alloc, s) catch |err| {
            alloc.free(detail);
            return err;
        };
        try appendCheck(checks, alloc, "mcp", status, detail, fix);
    }
}

fn statusLine(alloc: Allocator, s: mcp_runtime.Status) Allocator.Error!?struct { CheckStatus, []u8 } {
    return switch (s.state) {
        .idle => if (readsAsOption(s.name)) .{ .warn, try fmt_rt.allocPrint(alloc, "{s} was not checked: fx mcp show reads a name that starts with \"-\" as an option", .{s.name}) } else null,
        .waiting_for_approval => .{ .warn, try fmt_rt.allocPrint(alloc, "{s} is waiting for approval", .{s.name}) },
        .missing_env, .invalid_env => .{ .fail, try fmt_rt.allocPrint(alloc, "{s} needs {s}", .{ s.name, s.missing orelse "an environment variable" }) },
        .unsupported => .{ .warn, try fmt_rt.allocPrint(alloc, "{s} uses a transport fx does not support", .{s.name}) },
        .failed => .{ .fail, try fmt_rt.allocPrint(alloc, "{s} failed: {s}", .{ s.name, s.last_error orelse "no detail" }) },
        .connecting, .ready, .retrying, .rejected, .disabled => null,
    };
}

fn statusFix(alloc: Allocator, s: mcp_runtime.Status) Allocator.Error![]u8 {
    if (readsAsOption(s.name)) {
        const file = try configFile(alloc, s);
        defer alloc.free(file);
        return fmt_rt.allocPrint(alloc, "rename the server in {s} so its name does not start with \"-\"", .{file});
    }
    return switch (s.state) {
        .waiting_for_approval => mcpCommand(alloc, "approve", s.name),
        .missing_env, .invalid_env => {
            const variable = if (s.missing) |name| try command_lex.quoteWord(alloc, name) else try alloc.dupe(u8, "the variable");
            defer alloc.free(variable);
            return fmt_rt.allocPrint(alloc, "set {s}, then run fx doctor again", .{variable});
        },
        .unsupported => {
            const quoted = try command_lex.quoteWord(alloc, s.name);
            defer alloc.free(quoted);
            if (s.source == .mod) {
                const file = try configFile(alloc, s);
                defer alloc.free(file);
                return fmt_rt.allocPrint(alloc, "give {s} a stdio command or an HTTP URL in {s}", .{ quoted, file });
            }
            return fmt_rt.allocPrint(alloc, "give {s} a stdio command or an HTTP URL, or run fx mcp remove {s}", .{ quoted, quoted });
        },
        .idle, .failed, .connecting, .ready, .retrying, .rejected, .disabled => mcpCommand(alloc, "show", s.name),
    };
}

fn configFile(alloc: Allocator, s: mcp_runtime.Status) Allocator.Error![]u8 {
    return switch (s.source) {
        .workspace => alloc.dupe(u8, ".mcp.json"),
        .profile, .acp => alloc.dupe(u8, profile_paths.displayText("~/.fx/mcp.json")),
        .mod => fmt_rt.allocPrint(alloc, "{s}/mods/{s}/mod.json", .{ profile_paths.displayRoot(), s.mod_name orelse "unknown" }),
    };
}

pub fn ghCheck(checks: *std.ArrayList(Check), alloc: Allocator, probe: ?*const ProcessProbe, deadline_ms: i64) !void {
    const p = probe orelse return;
    const see_why = "run gh repo view to see why";
    if (p.spawn_error) |err| {
        const why = "fx pr --create and fx issue --create need it";
        if (err == error.FileNotFound) {
            return appendStaticFix(checks, alloc, "gh", .warn, try fmt_rt.allocPrint(alloc, "GitHub CLI not found on PATH; {s}", .{why}), "install gh from https://cli.github.com");
        }
        return appendStaticFix(checks, alloc, "gh", .warn, try fmt_rt.allocPrint(alloc, "GitHub CLI could not start ({s}); {s}", .{ @errorName(err), why }), "gh --version");
    }
    if (p.stopped.load(.acquire)) {
        return appendStaticFix(checks, alloc, "gh", .warn, try fmt_rt.allocPrint(alloc, "gh repo view did not answer in {d} s", .{seconds(deadline_ms)}), see_why);
    }
    const term = p.term orelse return appendStaticFix(checks, alloc, "gh", .warn, try alloc.dupe(u8, "gh repo view gave no result"), see_why);
    debug_trace.logf("doctor", "gh repo view ended {f}", .{term});
    switch (term) {
        .exited => |code| switch (code) {
            0 => try appendCheck(checks, alloc, "gh", .ok, try alloc.dupe(u8, "gh can use this repository"), null),
            gh_auth_required => try appendStaticFix(checks, alloc, "gh", .warn, try alloc.dupe(u8, "gh is not signed in for this repository"), "gh auth login"),
            else => try appendStaticFix(checks, alloc, "gh", .warn, try alloc.dupe(u8, "gh could not use this repository"), see_why),
        },
        else => try appendStaticFix(checks, alloc, "gh", .warn, try alloc.print("gh repo view ended early ({f})", .{term}), see_why),
    }
}

fn freeChecks(alloc: Allocator, checks: *std.ArrayList(Check)) void {
    for (checks.items) |*entry| entry.deinit(alloc);
    checks.deinit(alloc);
}

fn answer(reader: *ChildStatusReader, bytes: []const u8) void {
    reader.init();
    reader.feed(bytes);
    reader.end();
}

test "catalog checks cover every outcome the slot can hold after wait" {
    const alloc = std.testing.allocator;
    var probe: CatalogProbe = .{
        .provider = undefined,
        .access = .{ .public_only = .no_credential },
        .endpoint = "",
        .model = "m/one",
    };
    const Case = struct { done: bool, outcome: CatalogOutcome, want: []const struct { []const u8, CheckStatus } };
    const cases = [_]Case{
        .{ .done = false, .outcome = .{ .loaded = .{ .has_model = true, .refused_key = false, .public_only = null } }, .want = &.{.{ "provider", .fail }} },
        .{ .done = true, .outcome = .{ .failed = .authentication }, .want = &.{.{ "auth", .fail }} },
        .{ .done = true, .outcome = .{ .failed = .rate_limited }, .want = &.{.{ "provider", .warn }} },
        .{ .done = true, .outcome = .{ .failed = .transport }, .want = &.{.{ "provider", .fail }} },
        .{ .done = true, .outcome = .{ .failed = .resource_exhausted }, .want = &.{.{ "provider", .fail }} },
        .{ .done = true, .outcome = .{ .loaded = .{ .has_model = true, .refused_key = false, .public_only = null } }, .want = &.{ .{ "auth", .ok }, .{ "model", .ok } } },
        .{ .done = true, .outcome = .{ .loaded = .{ .has_model = true, .refused_key = true, .public_only = .authenticated_credential_rejected } }, .want = &.{ .{ "auth", .fail }, .{ "model", .ok } } },
        .{ .done = true, .outcome = .{ .loaded = .{ .has_model = false, .refused_key = false, .public_only = null } }, .want = &.{ .{ "auth", .ok }, .{ "model", .fail } } },
        .{ .done = true, .outcome = .{ .loaded = .{ .has_model = false, .refused_key = false, .public_only = .fx_login_team_required } }, .want = &.{ .{ "auth", .warn }, .{ "model", .warn } } },
        .{ .done = true, .outcome = .{ .loaded = .{ .has_model = true, .refused_key = false, .public_only = .no_credential } }, .want = &.{ .{ "auth", .warn }, .{ "model", .ok } } },
    };
    for (cases) |case| {
        probe.in_time = case.done;
        probe.outcome = case.outcome;
        var checks: std.ArrayList(Check) = .empty;
        defer freeChecks(alloc, &checks);
        try catalogChecks(&checks, alloc, &probe, .gateway, 5_000);
        try std.testing.expectEqual(case.want.len, checks.items.len);
        for (case.want, checks.items) |want, got| {
            try std.testing.expectEqualStrings(want[0], got.name);
            try std.testing.expectEqual(want[1], got.status);
            try std.testing.expectEqual(got.status != .ok, got.fix != null);
        }
    }
}

test "a public list asks for the step that would let the provider answer" {
    const alloc = std.testing.allocator;
    var probe: CatalogProbe = .{ .provider = undefined, .access = .{ .public_only = .no_credential }, .endpoint = "", .model = "m", .in_time = true };
    const Case = struct { provider: model_provider.ProviderId, reason: credentials.CatalogPublicOnlyReason, fix: []const u8 };
    for ([_]Case{
        .{ .provider = .gateway, .reason = .fx_login_team_required, .fix = "fx teams" },
        .{ .provider = .gateway, .reason = .fx_login_refresh_required, .fix = "fx login" },
        .{ .provider = .codex, .reason = .chatgpt_subscription, .fix = "fx login codex" },
        .{ .provider = .grok, .reason = .grok_subscription, .fix = "fx login grok" },
    }) |case| {
        probe.outcome = .{ .loaded = .{ .has_model = true, .refused_key = false, .public_only = case.reason } };
        var checks: std.ArrayList(Check) = .empty;
        defer freeChecks(alloc, &checks);
        try catalogChecks(&checks, alloc, &probe, case.provider, 5_000);
        try std.testing.expectEqual(CheckStatus.warn, checks.items[0].status);
        try std.testing.expect(std.mem.endsWith(u8, checks.items[0].detail, "so the credential is not confirmed"));
        try std.testing.expectEqualStrings(case.fix, checks.items[0].fix.?);
    }
}

test "a refused key never reads as accepted" {
    const alloc = std.testing.allocator;
    var probe: CatalogProbe = .{ .provider = undefined, .access = .{ .public_only = .no_credential }, .endpoint = "", .model = "m", .in_time = true };
    probe.outcome = .{ .loaded = .{ .has_model = true, .refused_key = true, .public_only = .authenticated_credential_rejected } };
    var checks: std.ArrayList(Check) = .empty;
    defer freeChecks(alloc, &checks);
    try catalogChecks(&checks, alloc, &probe, .gateway, 5_000);
    try std.testing.expectEqual(CheckStatus.fail, checks.items[0].status);
    try std.testing.expectEqualStrings("fx login", checks.items[0].fix.?);
}

test "deadline override accepts only a bounded number that is not negative" {
    try std.testing.expectEqual(default_deadline_ms, parseDeadlineMs(null));
    try std.testing.expectEqual(@as(i64, 0), parseDeadlineMs("0"));
    try std.testing.expectEqual(@as(i64, 1), parseDeadlineMs("1"));
    try std.testing.expectEqual(max_test_deadline_ms, parseDeadlineMs("60000"));
    for ([_][]const u8{ "-1", "abc", "", "60001" }) |raw| {
        try std.testing.expectEqual(default_deadline_ms, parseDeadlineMs(raw));
    }
    try std.testing.expectEqual(@as(i64, 1), seconds(1));
    try std.testing.expectEqual(@as(i64, 5), seconds(5_000));
    try std.testing.expectEqual(@as(i64, 2), seconds(1_001));
}

const HungCatalog = struct {
    returned: std.atomic.Value(bool) = .init(false),
    fn fetch(raw: ?*anyopaque, _: Allocator, input: gateway_provider.CliModelCatalogInput) gateway_provider.CliModelCatalogResult {
        const self: *@This() = @ptrCast(@alignCast(raw.?));
        while (!input.cancel_flag.?.load(.acquire)) io_mod.sleep(std.time.ns_per_ms);
        self.returned.store(true, .release);
        return .{ .failure = .{ .access = .init(input.access), .anonymous_fallback_used = false, .failure = .{ .category = .cancellation } } };
    }
};

test "a terminal hang-up ends doctor's wait long before its deadline and starts no other check" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    var hung: HungCatalog = .{};
    var probe: CatalogProbe = .{
        .provider = .{ .context = &hung, .fetch_fn = HungCatalog.fetch },
        .access = .{ .public_only = .no_credential },
        .endpoint = "",
        .model = "m",
    };
    probe.start();
    try std.testing.expect(probe.start_error == null);
    var hung_up = std.atomic.Value(bool).init(true);
    const alloc = std.heap.c_allocator;
    var waiters: std.Io.Group = .init;
    var processes: std.ArrayList(*ProcessProbe) = .empty;
    const queued = [_]mcp_runtime.Status{.{ .name = "queued", .source = .profile, .transport = .stdio, .state = .idle }};
    const far = io_mod.milliTimestamp() + 60_000;
    var servers = try startServerChildren(alloc, &waiters, &processes, &queued, "/nonexistent/fx", far, 60_000, 4, &hung_up);
    try std.testing.expectEqual(@as(usize, 0), servers.next);
    try std.testing.expect(try startGh(alloc, &waiters, &processes, &hung_up) == null);
    const started = io_mod.milliTimestamp();
    try std.testing.expect(wait(far, &probe, processes.items, &waiters, &servers, &hung_up) == null);
    try std.testing.expect(io_mod.milliTimestamp() - started < reap_grace_ms);
    try std.testing.expect(hung.returned.load(.acquire));
    try std.testing.expect(!probe.in_time);
    try std.testing.expect(processes.items[0].not_started);
    try std.testing.expectEqual(@as(std.posix.pid_t, 0), processes.items[0].pid);
}

test "a catalog request still out at the deadline is cancelled and joined before wait returns" {
    var hung: HungCatalog = .{};
    var probe: CatalogProbe = .{
        .provider = .{ .context = &hung, .fetch_fn = HungCatalog.fetch },
        .access = .{ .public_only = .no_credential },
        .endpoint = "",
        .model = "m",
    };
    probe.start();
    try std.testing.expect(probe.start_error == null);
    var waiters: std.Io.Group = .init;
    const started = io_mod.milliTimestamp();
    try std.testing.expect(wait(started + 50, &probe, &.{}, &waiters, null, &terminal_open) == null);
    try std.testing.expect(hung.returned.load(.acquire));
    try std.testing.expect(probe.task == null);
    try std.testing.expect(!probe.in_time);
    try std.testing.expect(io_mod.milliTimestamp() - started < 50 + reap_grace_ms);

    const alloc = std.testing.allocator;
    var checks: std.ArrayList(Check) = .empty;
    defer freeChecks(alloc, &checks);
    try catalogChecks(&checks, alloc, &probe, .gateway, 50);
    try std.testing.expectEqualStrings("could not reach AI Gateway in 1 s", checks.items[0].detail);
}

fn groupProbeSettled(err: std.posix.KillError) !bool {
    return switch (err) {
        error.ProcessNotFound => true,
        error.PermissionDenied => false,
        else => err,
    };
}

test "FXC-2261: doctor group probe retries PermissionDenied and settles on ProcessNotFound" {
    try std.testing.expectEqual(false, try groupProbeSettled(error.PermissionDenied));
    try std.testing.expectEqual(true, try groupProbeSettled(error.ProcessNotFound));
}

test "FXC-2431: doctor group probe reports an unexpected kill error instead of settling" {
    try std.testing.expectError(error.Unexpected, groupProbeSettled(error.Unexpected));
}

test "a child still running at the deadline is killed with its group and its waiter joined" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const alloc = std.heap.c_allocator;
    var waiters: std.Io.Group = .init;
    var reader: ChildStatusReader = undefined;
    reader.init();
    const probe = try ProcessProbe.create(alloc, "hung", &.{ "/bin/sh", "-c", "sleep 30 & sleep 30" }, &reader);
    probe.spawn(&waiters, null);
    const started = io_mod.milliTimestamp();
    try std.testing.expect(wait(started + 50, null, &.{probe}, &waiters, null, &terminal_open) == null);
    try std.testing.expect(io_mod.milliTimestamp() - started < 50 + reap_grace_ms);
    try std.testing.expect(probe.done.load(.acquire));
    try std.testing.expect(probe.stopped.load(.acquire));
    try std.testing.expect(probe.term.? == .signal);
    const settle_max_polls = 200;
    const settle_poll_ms = 5;
    var left = true;
    for (0..settle_max_polls) |_| {
        std.posix.kill(-probe.pid, @fromBackingInt(@intCast(0))) catch |err| {
            if (try groupProbeSettled(err)) {
                left = false;
                break;
            }
            io_mod.sleep(settle_poll_ms * std.time.ns_per_ms);
            continue;
        };
        io_mod.sleep(settle_poll_ms * std.time.ns_per_ms);
    }
    try std.testing.expect(!left);
}

fn spawnAwaitingPid(alloc: Allocator, probe: *ProcessProbe, waiters: *std.Io.Group, dir: std.Io.Dir, name: []const u8) !std.posix.pid_t {
    probe.spawn(waiters, null);
    errdefer _ = wait(io_mod.milliTimestamp(), null, &.{probe}, waiters, null, &terminal_open);
    for (0..2_000) |_| {
        if (dir.readFileAlloc(io_mod.getIo(), name, alloc, .limited(32))) |text| {
            defer alloc.free(text);
            if (std.fmt.parseInt(std.posix.pid_t, text, 10)) |pid| {
                return testing_pid.check(pid) catch error.PidNotPositive;
            } else |_| {}
        } else |_| {}
        io_mod.sleep(5 * std.time.ns_per_ms);
    }
    return error.PidNotWritten;
}

test "a check whose pid file holds a pid that names no one process is stopped and its waiter joined before the test fails" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const alloc = std.heap.c_allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);
    const cases = [_]struct { bad: []const u8, name: []const u8 }{ .{ .bad = "0", .name = "zero.pid" }, .{ .bad = "-1", .name = "minus.pid" }, .{ .bad = "1", .name = "one.pid" } };
    for (cases) |case| {
        const pid_file = try std.Io.Dir.path.join(alloc, &.{ dir, case.name });
        defer alloc.free(pid_file);
        var waiters: std.Io.Group = .init;
        var reader: ChildStatusReader = undefined;
        reader.init();
        const probe = try ProcessProbe.create(alloc, "bad", &.{ "/bin/sh", "-c", "printf %s \"$1\" > \"$0\"; exec sleep 20", pid_file, case.bad }, &reader);
        const started = io_mod.milliTimestamp();
        try std.testing.expectError(error.PidNotPositive, spawnAwaitingPid(alloc, probe, &waiters, tmp.dir, case.name));
        try std.testing.expect(io_mod.milliTimestamp() - started < reap_grace_ms + 1_000);
        try std.testing.expect(probe.done.load(.acquire));
        try std.testing.expect(probe.term.? == .signal);
    }
}

test "a waiter blocked by a process that left the group is cancelled after the grace and still reaps" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const alloc = std.heap.c_allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);
    const pid_file = try std.Io.Dir.path.join(alloc, &.{ dir, "escaped.pid" });
    defer alloc.free(pid_file);
    const script = "perl -MPOSIX -e 'POSIX::setsid(); open(F, \">\", $ARGV[0]) or exit 1; print F $$; close F; sleep 20' \"$0\" & exit 0";
    var waiters: std.Io.Group = .init;
    var reader: ChildStatusReader = undefined;
    reader.init();
    const probe = try ProcessProbe.create(alloc, "escaped", &.{ "/bin/sh", "-c", script, pid_file }, &reader);
    const escaped = try spawnAwaitingPid(alloc, probe, &waiters, tmp.dir, "escaped.pid");
    defer std.posix.kill(escaped, .KILL) catch {};
    const started = io_mod.milliTimestamp();
    try std.testing.expect(wait(started + 50, null, &.{probe}, &waiters, null, &terminal_open) == null);
    const took = io_mod.milliTimestamp() - started;
    try std.testing.expect(probe.done.load(.acquire));
    try std.testing.expect(probe.term.? == .exited);
    try std.testing.expect(took >= reap_grace_ms and took < 50 + reap_grace_ms + 1_000);
}

test "a server whose name fx mcp would read as an option gets no child and a rename fix in every state" {
    const alloc = std.testing.allocator;
    var checks: std.ArrayList(Check) = .empty;
    defer freeChecks(alloc, &checks);
    const statuses = [_]mcp_runtime.Status{
        .{ .name = "-x", .source = .profile, .transport = .stdio, .state = .idle },
        .{ .name = "--help", .source = .workspace, .transport = .stdio, .state = .idle },
        .{ .name = "normal", .source = .profile, .transport = .stdio, .state = .idle },
        .{ .name = "-w", .source = .workspace, .transport = .stdio, .state = .waiting_for_approval },
        .{ .name = "-u", .source = .profile, .transport = .sse, .state = .unsupported },
        .{ .name = "-f", .source = .profile, .transport = .stdio, .state = .failed, .last_error = "boom" },
        .{ .name = "-m", .source = .profile, .transport = .http, .state = .missing_env, .missing = "TOKEN" },
        .{ .name = "-i", .source = .workspace, .transport = .stdio, .state = .invalid_env },
    };
    try serverStatusChecks(&checks, alloc, &statuses);
    try std.testing.expectEqual(@as(usize, 7), checks.items.len);
    try std.testing.expectEqual(CheckStatus.warn, checks.items[0].status);
    try std.testing.expectEqualStrings("-x was not checked: fx mcp show reads a name that starts with \"-\" as an option", checks.items[0].detail);
    const profile_fix = "rename the server in ~/.fx/mcp.json so its name does not start with \"-\"";
    const project_fix = "rename the server in .mcp.json so its name does not start with \"-\"";
    try std.testing.expectEqualStrings(profile_fix, checks.items[0].fix.?);
    try std.testing.expectEqualStrings(project_fix, checks.items[1].fix.?);
    try std.testing.expectEqualStrings("-w is waiting for approval", checks.items[2].detail);
    try std.testing.expectEqualStrings(project_fix, checks.items[2].fix.?);
    try std.testing.expectEqualStrings("-u uses a transport fx does not support", checks.items[3].detail);
    try std.testing.expectEqualStrings(profile_fix, checks.items[3].fix.?);
    try std.testing.expectEqualStrings("-f failed: boom", checks.items[4].detail);
    try std.testing.expectEqualStrings(profile_fix, checks.items[4].fix.?);
    try std.testing.expectEqualStrings("-m needs TOKEN", checks.items[5].detail);
    try std.testing.expectEqualStrings(profile_fix, checks.items[5].fix.?);
    try std.testing.expectEqualStrings("-i needs an environment variable", checks.items[6].detail);
    try std.testing.expectEqualStrings(project_fix, checks.items[6].fix.?);

    var mod_checks: std.ArrayList(Check) = .empty;
    defer freeChecks(alloc, &mod_checks);
    try serverStatusChecks(&mod_checks, alloc, &.{
        .{ .name = "-mod", .source = .mod, .mod_name = "alpha", .transport = .stdio, .state = .idle },
        .{ .name = "old-sse", .source = .mod, .mod_name = "alpha", .transport = .sse, .state = .unsupported },
    });
    try std.testing.expectEqual(@as(usize, 2), mod_checks.items.len);
    try std.testing.expectEqualStrings("rename the server in ~/.fx/mods/alpha/mod.json so its name does not start with \"-\"", mod_checks.items[0].fix.?);
    try std.testing.expectEqualStrings("give old-sse a stdio command or an HTTP URL in ~/.fx/mods/alpha/mod.json", mod_checks.items[1].fix.?);

    var waiters: std.Io.Group = .init;
    var processes: std.ArrayList(*ProcessProbe) = .empty;
    defer processes.deinit(std.heap.c_allocator);
    var servers = try startServerChildren(std.heap.c_allocator, &waiters, &processes, &statuses, "/nonexistent/fx", 0, 5_000, 4, &terminal_open);
    try std.testing.expectEqual(@as(usize, 1), processes.items.len);
    try std.testing.expectEqualStrings("normal", processes.items[0].name);
    try std.testing.expect(wait(0, null, processes.items, &waiters, &servers, &terminal_open) == null);
    try std.testing.expect(processes.items[0].not_started);
}

test "every fix line passes a name from a config file to a shell as one word" {
    const alloc = std.testing.allocator;
    const hostile = "x; touch /tmp/p #";
    var checks: std.ArrayList(Check) = .empty;
    defer freeChecks(alloc, &checks);
    try serverStatusChecks(&checks, alloc, &.{
        .{ .name = hostile, .source = .workspace, .transport = .stdio, .state = .waiting_for_approval },
        .{ .name = "it's", .source = .profile, .transport = .sse, .state = .unsupported },
        .{ .name = "$(id)", .source = .profile, .transport = .stdio, .state = .failed },
        .{ .name = "env", .source = .profile, .transport = .stdio, .state = .missing_env, .missing = "A`id`" },
        .{ .name = "unnamed", .source = .profile, .transport = .stdio, .state = .invalid_env },
    });
    var login_reader: ChildStatusReader = undefined;
    answer(&login_reader, "{\"status\":\"needs_login\"}");
    var login: ProcessProbe = .{ .name = "a b", .term = .{ .exited = 0 }, .status = &login_reader };
    var unstarted: ProcessProbe = .{ .name = "`id`", .not_started = true };
    var results: std.ArrayList(ServerResult) = .empty;
    defer results.deinit(alloc);
    try serverChildChecks(&checks, &results, alloc, &.{ &login, &unstarted }, 5_000);
    const want = [_][]const u8{
        "fx mcp approve 'x; touch /tmp/p #'",
        "give 'it'\\''s' a stdio command or an HTTP URL, or run fx mcp remove 'it'\\''s'",
        "fx mcp show '$(id)'",
        "set 'A`id`', then run fx doctor again",
        "set the variable, then run fx doctor again",
        "fx mcp login 'a b'",
        "fx mcp show '`id`'",
    };
    try std.testing.expectEqual(want.len, checks.items.len);
    for (want, checks.items) |fix, check| try std.testing.expectEqualStrings(fix, check.fix.?);
}

test "doctor reads each status word that fx mcp show can write" {
    const alloc = std.testing.allocator;
    const Row = struct {
        word: []const u8,
        check: ?CheckStatus = .fail,
        connection: ServerResult.Connection = .failed,
        authentication: ServerResult.Authentication = .not_checked,
    };
    const rows = [_]Row{
        .{ .word = "ready", .check = .ok, .connection = .ready, .authentication = .ok },
        .{ .word = "needs_login", .authentication = .needs_login },
        .{ .word = "connecting" },
        .{ .word = "retrying" },
        .{ .word = "not_started" },
        .{ .word = "failed" },
        .{ .word = "saved_login", .check = null, .connection = .not_checked },
        .{ .word = "disabled" },
        .{ .word = "waiting_for_approval" },
        .{ .word = "rejected" },
        .{ .word = "not_supported" },
        .{ .word = "missing_env" },
        .{ .word = "invalid_env" },
        .{ .word = "a_word_from_a_newer_fx" },
    };
    for (rows) |row| {
        const body = try alloc.print("{{\"status\":\"{s}\",\"error\":null,\"tools\":[]}}", .{row.word});
        defer alloc.free(body);
        var reader: ChildStatusReader = undefined;
        answer(&reader, body);
        var probe: ProcessProbe = .{ .name = "server", .term = .{ .exited = 0 }, .status = &reader };
        var checks: std.ArrayList(Check) = .empty;
        defer freeChecks(alloc, &checks);
        var results: std.ArrayList(ServerResult) = .empty;
        defer results.deinit(alloc);
        try serverChildChecks(&checks, &results, alloc, &.{&probe}, 5_000);
        try std.testing.expectEqual(@as(usize, if (row.check == null) 0 else 1), checks.items.len);
        if (row.check) |status| try std.testing.expectEqual(status, checks.items[0].status);
        try std.testing.expectEqual(@as(usize, 1), results.items.len);
        try std.testing.expectEqual(row.connection, results.items[0].connection);
        try std.testing.expectEqual(row.authentication, results.items[0].authentication);
    }
}

fn checkEveryServerChildCheck(alloc: Allocator) !void {
    inline for (std.enums.values(ChildWord)) |word| try checkChildWord(alloc, @tagName(word));
    try checkChildWord(alloc, "a_word_from_a_newer_fx");
    var unreadable_reader: ChildStatusReader = undefined;
    answer(&unreadable_reader, "not json");
    var unreadable: ProcessProbe = .{ .name = "unreadable", .term = .{ .exited = 0 }, .status = &unreadable_reader };
    try runServerChildCheck(alloc, &unreadable);
    var cut_off: ProcessProbe = .{ .name = "cut_off", .not_started = true, .start_cutoff = true };
    try runServerChildCheck(alloc, &cut_off);
    var not_reached: ProcessProbe = .{ .name = "not_reached", .not_started = true };
    try runServerChildCheck(alloc, &not_reached);
    var stopped: ProcessProbe = .{ .name = "stopped", .stopped_after_ms = 1_234 };
    stopped.stopped.store(true, .release);
    try runServerChildCheck(alloc, &stopped);
    var no_spawn: ProcessProbe = .{ .name = "no_spawn", .spawn_error = error.FileNotFound };
    try runServerChildCheck(alloc, &no_spawn);
    var lost: ProcessProbe = .{ .name = "lost" };
    try runServerChildCheck(alloc, &lost);
    var crashed: ProcessProbe = .{ .name = "crashed", .term = .{ .signal = .SEGV } };
    try runServerChildCheck(alloc, &crashed);
}

fn checkChildWord(alloc: Allocator, comptime word: []const u8) !void {
    var reader: ChildStatusReader = undefined;
    answer(&reader, "{\"status\":\"" ++ word ++ "\",\"error\":\"why\",\"tools\":[]}");
    var probe: ProcessProbe = .{ .name = "server", .term = .{ .exited = 0 }, .status = &reader };
    try runServerChildCheck(alloc, &probe);
}

fn runServerChildCheck(alloc: Allocator, probe: *ProcessProbe) !void {
    var checks: std.ArrayList(Check) = .empty;
    defer freeChecks(alloc, &checks);
    var results: std.ArrayList(ServerResult) = .empty;
    defer results.deinit(alloc);
    try serverChildChecks(&checks, &results, alloc, &.{probe}, 5_000);
}

test "a server check that runs out of memory at any allocation leaks nothing, whatever the child said" {
    const testing_allocator = @import("../shared/testing_allocator.zig");
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, checkEveryServerChildCheck, .{});
}

fn checkEveryCatalogOutcome(alloc: Allocator) !void {
    const reasons = [_]?credentials.CatalogPublicOnlyReason{ null, .fx_login_team_required, .no_credential };
    const providers = [_]model_provider.ProviderId{ .gateway, .codex, .grok, .google, .{ .configured = .{ .len = 0 } } };
    for (providers) |provider| {
        var started: CatalogProbe = .{ .provider = undefined, .access = undefined, .endpoint = "", .model = "m", .start_error = error.SystemResources };
        try runCatalogChecks(alloc, &started, provider);
        var late: CatalogProbe = .{ .provider = undefined, .access = undefined, .endpoint = "", .model = "m" };
        try runCatalogChecks(alloc, &late, provider);
        inline for (std.enums.values(model_catalog.FailureCategory)) |category| {
            var failed: CatalogProbe = .{ .provider = undefined, .access = undefined, .endpoint = "", .model = "m", .in_time = true, .outcome = .{ .failed = category } };
            try runCatalogChecks(alloc, &failed, provider);
        }
        for ([_]bool{ false, true }) |refused| for ([_]bool{ false, true }) |has_model| for (reasons) |reason| {
            var loaded: CatalogProbe = .{
                .provider = undefined,
                .access = undefined,
                .endpoint = "",
                .model = "m",
                .in_time = true,
                .outcome = .{ .loaded = .{ .has_model = has_model, .refused_key = refused, .public_only = reason } },
            };
            try runCatalogChecks(alloc, &loaded, provider);
        };
    }
}

fn runCatalogChecks(alloc: Allocator, probe: *const CatalogProbe, provider: model_provider.ProviderId) !void {
    var checks: std.ArrayList(Check) = .empty;
    defer freeChecks(alloc, &checks);
    try catalogChecks(&checks, alloc, probe, provider, 5_000);
    try std.testing.expect(checks.items.len >= 1);
}

test "the provider and model checks that run out of memory at any allocation leak nothing, whatever the outcome" {
    const testing_allocator = @import("../shared/testing_allocator.zig");
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, checkEveryCatalogOutcome, .{});
}

fn checkEveryGhOutcome(alloc: Allocator) !void {
    var not_found: ProcessProbe = .{ .name = "gh", .spawn_error = error.FileNotFound };
    var cannot_start: ProcessProbe = .{ .name = "gh", .spawn_error = error.AccessDenied };
    var slow: ProcessProbe = .{ .name = "gh" };
    slow.stopped.store(true, .release);
    var no_result: ProcessProbe = .{ .name = "gh" };
    var signalled: ProcessProbe = .{ .name = "gh", .term = .{ .signal = .SEGV } };
    var usable: ProcessProbe = .{ .name = "gh", .term = .{ .exited = 0 } };
    var signed_out: ProcessProbe = .{ .name = "gh", .term = .{ .exited = gh_auth_required } };
    var other: ProcessProbe = .{ .name = "gh", .term = .{ .exited = 1 } };
    for ([_]*ProcessProbe{ &not_found, &cannot_start, &slow, &no_result, &signalled, &usable, &signed_out, &other }) |probe| {
        var checks: std.ArrayList(Check) = .empty;
        defer freeChecks(alloc, &checks);
        try ghCheck(&checks, alloc, probe, 5_000);
        try std.testing.expectEqual(@as(usize, 1), checks.items.len);
    }
}

test "the gh check that runs out of memory at any allocation leaks nothing, however gh ended" {
    const testing_allocator = @import("../shared/testing_allocator.zig");
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, checkEveryGhOutcome, .{});
}

test "doctor knows every status word that fx mcp list and show can write" {
    const mcp_verbs = @import("../mcp_host/verbs.zig");
    for (std.enums.values(mcp_runtime.State)) |state| {
        for ([_]bool{ false, true }) |needs_login| {
            for ([_]bool{ false, true }) |signed_in| {
                const status: mcp_runtime.Status = .{ .name = "x", .source = .profile, .transport = .http, .state = state, .needs_login = needs_login, .signed_in = signed_in };
                const word = mcp_verbs.statusToken(status);
                std.testing.expect(std.meta.stringToEnum(ChildWord, word) != null) catch |err| {
                    std.debug.print("doctor does not know the status word {s}\n", .{word});
                    return err;
                };
            }
        }
    }
}

test "each checked server's result matches its line" {
    const alloc = std.testing.allocator;
    var ready_reader: ChildStatusReader = undefined;
    answer(&ready_reader, "{\"status\":\"ready\",\"tools\":[{}]}");
    var login_reader: ChildStatusReader = undefined;
    answer(&login_reader, "{\"status\":\"needs_login\",\"error\":null,\"tools\":[]}");
    var ready: ProcessProbe = .{ .name = "ready", .term = .{ .exited = 0 }, .status = &ready_reader };
    var login: ProcessProbe = .{ .name = "login", .term = .{ .exited = 0 }, .status = &login_reader };
    var late: ProcessProbe = .{ .name = "late" };
    late.stopped.store(true, .release);
    var unstarted: ProcessProbe = .{ .name = "unstarted", .not_started = true };
    var crashed: ProcessProbe = .{ .name = "crashed", .term = .{ .signal = .SEGV } };
    var checks: std.ArrayList(Check) = .empty;
    defer freeChecks(alloc, &checks);
    var results: std.ArrayList(ServerResult) = .empty;
    defer results.deinit(alloc);
    try serverChildChecks(&checks, &results, alloc, &.{ &ready, &login, &late, &unstarted, &crashed }, 5_000);
    const want = [_]struct { CheckStatus, ServerResult.Connection, ServerResult.Authentication }{
        .{ .ok, .ready, .ok },
        .{ .fail, .failed, .needs_login },
        .{ .fail, .timed_out, .not_checked },
        .{ .fail, .timed_out, .not_checked },
        .{ .fail, .failed, .not_checked },
    };
    for (want, checks.items, results.items) |w, check, result| {
        try std.testing.expectEqual(w[0], check.status);
        try std.testing.expectEqual(w[1], result.connection);
        try std.testing.expectEqual(w[2], result.authentication);
    }
}

test "a check killed at the deadline takes with it what it started in a group of its own" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const alloc = std.heap.c_allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);
    const pid_file = try std.Io.Dir.path.join(alloc, &.{ dir, "server.pid" });
    defer alloc.free(pid_file);
    const script = "perl -MPOSIX -e '$SIG{HUP} = \"IGNORE\"; $SIG{TERM} = \"IGNORE\"; POSIX::setpgid(0, 0); open(F, \">\", $ARGV[0]) or exit 1; print F $$; close F; sleep 20' \"$0\" & wait";
    var waiters: std.Io.Group = .init;
    var reader: ChildStatusReader = undefined;
    reader.init();
    const probe = try ProcessProbe.create(alloc, "server", &.{ "/bin/sh", "-c", script, pid_file }, &reader);
    const server = try spawnAwaitingPid(alloc, probe, &waiters, tmp.dir, "server.pid");
    var server_alive = true;
    defer if (server_alive) std.posix.kill(server, .KILL) catch {};
    const started = io_mod.milliTimestamp();
    try std.testing.expect(wait(started + 50, null, &.{probe}, &waiters, null, &terminal_open) == null);
    try std.testing.expect(io_mod.milliTimestamp() - started < 50 + reap_grace_ms);
    try std.testing.expect(probe.stopped.load(.acquire));
    var gone = false;
    for (0..200) |_| {
        if (!try process_tree.processIsAlive(alloc, server)) {
            server_alive = false;
            gone = true;
            break;
        }
        io_mod.sleep(5 * std.time.ns_per_ms);
    }
    try std.testing.expect(gone);
}

const stop_bound_ms: i64 = 10_000;

const StopWatchdog = struct {
    pids: []const std.posix.pid_t,
    over: std.Io.Event = .unset,
    fired: bool = false,
    thread: ?std.Thread = null,

    fn arm(self: *StopWatchdog) !void {
        self.thread = try std.Thread.spawn(.{}, run, .{self});
    }

    fn disarm(self: *StopWatchdog) bool {
        self.over.set(io_mod.getIo());
        if (self.thread) |thread| thread.join();
        self.thread = null;
        return self.fired;
    }

    fn run(self: *StopWatchdog) void {
        const limit = io_mod.milliTimestamp() + stop_bound_ms;
        while (!self.over.isSet()) {
            const left = limit - io_mod.milliTimestamp();
            if (left <= 0) {
                self.fired = true;
                killStarted(self.pids);
                return;
            }
            self.over.waitTimeout(io_mod.getIo(), .{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(left) } }) catch {};
        }
    }
};

const stop_path_hung_fmt = "{s} had not returned after {d} ms, so the watchdog killed the processes it waited on: the stop path did not end them\n";

fn killStarted(pids: []const std.posix.pid_t) void {
    for (pids) |pid| {
        const group = testing_pid.group(pid) catch continue;
        std.posix.kill(group, .KILL) catch {};
        std.posix.kill(pid, .KILL) catch {};
    }
}

fn killUnreaped(pid: std.posix.pid_t, done: *const std.atomic.Value(bool)) void {
    if (!done.load(.acquire)) killStarted(&.{pid});
}

test "an ending signal during the fan-out stops what started, starts nothing more, and is returned" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const alloc = std.heap.c_allocator;
    defer stop_signal.store(0, .seq_cst);
    var waiters: std.Io.Group = .init;
    var processes: std.ArrayList(*ProcessProbe) = .empty;
    const first = try ProcessProbe.create(alloc, "first", &.{ "/bin/sh", "-c", "sleep 30" }, null);
    first.spawn(&waiters, null);
    var waited = false;
    var servers_opt: ?*ServerChecks = null;
    errdefer if (!waited) {
        _ = wait(io_mod.milliTimestamp(), null, processes.items, &waiters, servers_opt, &terminal_open);
    };
    defer killUnreaped(first.pid, &first.done);
    try processes.append(alloc, first);
    recordStopSignal(.TERM);
    const later = [_]mcp_runtime.Status{.{ .name = "later", .source = .profile, .transport = .stdio, .state = .idle }};
    var servers = try startServerChildren(alloc, &waiters, &processes, &later, "/nonexistent/fx", io_mod.milliTimestamp() + 60_000, 60_000, 4, &terminal_open);
    servers_opt = &servers;
    try std.testing.expectEqual(@as(usize, 0), servers.next);
    try std.testing.expect(try startGh(alloc, &waiters, &processes, &terminal_open) == null);
    const started = io_mod.milliTimestamp();
    const first_pids = [_]std.posix.pid_t{first.pid};
    var watchdog: StopWatchdog = .{ .pids = &first_pids };
    try watchdog.arm();
    defer _ = watchdog.disarm();
    const stopped_by = wait(started + 60_000, null, processes.items, &waiters, &servers, &terminal_open);
    waited = true;
    try std.testing.expectEqual(std.posix.SIG.TERM, stopped_by.?);
    if (watchdog.disarm()) {
        std.debug.print(stop_path_hung_fmt, .{ "wait", stop_bound_ms });
        return error.StopPathHung;
    }
    try std.testing.expect(io_mod.milliTimestamp() - started < reap_grace_ms);
    try std.testing.expect(first.stopped.load(.acquire));
    try std.testing.expect(first.term.? == .signal);
    try std.testing.expect(processes.items[1].not_started);
    try std.testing.expectEqual(@as(std.posix.pid_t, 0), processes.items[1].pid);
}

test "an early cleanup with server checks queued drops each one, starts none, and returns well under the grace" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const alloc = std.heap.c_allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try startTraceForTest(alloc, tmp);
    defer debug_trace.resetForTest();
    var waiters: std.Io.Group = .init;
    var processes: std.ArrayList(*ProcessProbe) = .empty;
    for ([_][]const u8{ "first", "second", "third", "fourth", "fifth" }) |name| try processes.append(alloc, try ProcessProbe.create(alloc, name, &.{ "/bin/sh", "-c", "sleep 30" }, null));
    var servers: ServerChecks = .{ .probes = processes.items, .cap = 2 };
    servers.startMore(&waiters, io_mod.milliTimestamp() + 30_000);
    var waited = false;
    errdefer if (!waited) {
        _ = wait(io_mod.milliTimestamp(), null, processes.items, &waiters, &servers, &terminal_open);
    };
    try std.testing.expectEqual(@as(usize, 2), servers.next);
    const started = io_mod.milliTimestamp();
    const stopped_by = wait(started, null, processes.items, &waiters, &servers, &terminal_open);
    waited = true;
    try std.testing.expect(stopped_by == null);
    try std.testing.expect(io_mod.milliTimestamp() - started < 500);
    try std.testing.expectEqual(processes.items.len, servers.next);
    for (processes.items, 0..) |p, i| {
        try std.testing.expect(p.done.load(.acquire));
        if (i < 2) {
            try std.testing.expect(p.stopped.load(.acquire) and p.term.? == .signal);
        } else {
            try std.testing.expect(p.not_started and !p.start_cutoff);
            try std.testing.expectEqual(@as(std.posix.pid_t, 0), p.pid);
        }
    }
    const trace = try readTraceForTest(alloc, tmp);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, trace, "starting check "));
    for (processes.items[2..]) |p| {
        const line = try alloc.print("check {s} was never started, since doctor's limit came while it waited for a slot; dropping it", .{p.name});
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, trace, line));
    }
}

test "no more server checks run at once than the cap, and the next starts when one ends" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const alloc = std.heap.c_allocator;
    var waiters: std.Io.Group = .init;
    var processes: std.ArrayList(*ProcessProbe) = .empty;
    for (0..5) |_| try processes.append(alloc, try ProcessProbe.create(alloc, "slow", &.{ "/bin/sh", "-c", "sleep 0.2" }, null));
    var servers: ServerChecks = .{ .probes = processes.items, .cap = 2 };
    const far = io_mod.milliTimestamp() + 30_000;
    servers.startMore(&waiters, far);
    var waited = false;
    errdefer if (!waited) {
        _ = wait(io_mod.milliTimestamp(), null, processes.items, &waiters, &servers, &terminal_open);
    };
    try std.testing.expectEqual(@as(usize, 2), servers.next);
    servers.startMore(&waiters, far);
    try std.testing.expectEqual(@as(usize, 2), servers.next);
    const started = io_mod.milliTimestamp();
    const stopped_by = wait(far, null, processes.items, &waiters, &servers, &terminal_open);
    waited = true;
    try std.testing.expect(stopped_by == null);
    for (processes.items) |p| {
        try std.testing.expect(!p.not_started and !p.stopped.load(.acquire));
        try std.testing.expect(p.term.? == .exited);
    }
    try std.testing.expect(io_mod.milliTimestamp() - started >= 350);
}

fn startTraceForTest(alloc: Allocator, tmp: std.testing.TmpDir) !void {
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const path = try std.Io.Dir.path.join(alloc, &.{ root, "trace.log" });
    defer alloc.free(path);
    debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, path, "doctor");
}

fn readTraceForTest(alloc: Allocator, tmp: std.testing.TmpDir) ![]u8 {
    debug_trace.shutdown();
    return tmp.dir.readFileAlloc(io_mod.getIo(), "trace.log", alloc, .limited(1 << 20));
}

test "server checks still queued at the deadline are never started and say so" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const alloc = std.heap.c_allocator;
    var waiters: std.Io.Group = .init;
    var processes: std.ArrayList(*ProcessProbe) = .empty;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try startTraceForTest(alloc, tmp);
    defer debug_trace.resetForTest();
    for ([_][]const u8{ "first", "second", "third" }) |name| try processes.append(alloc, try ProcessProbe.create(alloc, name, &.{ "/bin/sh", "-c", "sleep 30" }, null));
    var servers: ServerChecks = .{ .probes = processes.items, .cap = 1 };
    const started = io_mod.milliTimestamp();
    servers.startMore(&waiters, started + 100);
    try std.testing.expect(wait(started + 100, null, processes.items, &waiters, &servers, &terminal_open) == null);
    try std.testing.expect(processes.items[0].stopped.load(.acquire));
    const trace = try readTraceForTest(alloc, tmp);
    for (processes.items[1..]) |p| {
        try std.testing.expect(p.not_started and !p.start_cutoff);
        try std.testing.expectEqual(@as(std.posix.pid_t, 0), p.pid);
        const line = try alloc.print("check {s} was never started, since doctor's limit came while it waited for a slot; dropping it", .{p.name});
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, trace, line));
    }
    var checks: std.ArrayList(Check) = .empty;
    defer freeChecks(std.testing.allocator, &checks);
    var results: std.ArrayList(ServerResult) = .empty;
    defer results.deinit(std.testing.allocator);
    try serverChildChecks(&checks, &results, std.testing.allocator, processes.items, 1_000);
    try std.testing.expect(std.mem.startsWith(u8, checks.items[0].detail, "first did not answer in 0."));
    try std.testing.expect(std.mem.endsWith(u8, checks.items[0].detail, " s, when doctor's 1 s limit ended"));
    try std.testing.expectEqualStrings("third was not checked: doctor reached its 1 s limit before it could start the check", checks.items[2].detail);
}

test "the cap is one check per CPU, at least 4 and at most 16" {
    for ([_][2]usize{ .{ 1, 4 }, .{ 4, 4 }, .{ 8, 8 }, .{ 16, 16 }, .{ 64, 16 } }) |case| {
        try std.testing.expectEqual(case[1], serverCapFor(case[0]));
    }
}

test "a queued check needs a share of the limit left to start, and one too late is never started" {
    try std.testing.expectEqual(@as(i64, 1_000), checkShareMs(5_000));
    try std.testing.expectEqual(@as(i64, 300), checkShareMs(1_200));
    try std.testing.expectEqual(@as(i64, 0), checkShareMs(1));
    const alloc = std.heap.c_allocator;
    var waiters: std.Io.Group = .init;
    var processes: std.ArrayList(*ProcessProbe) = .empty;
    for ([_][]const u8{ "first", "second" }) |name| try processes.append(alloc, try ProcessProbe.create(alloc, name, &.{ "/bin/sh", "-c", "sleep 30" }, null));
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try startTraceForTest(alloc, tmp);
    defer debug_trace.resetForTest();
    const now = io_mod.milliTimestamp();
    var servers: ServerChecks = .{ .probes = processes.items, .cap = 4, .last_start = now - 1 };
    servers.startMore(&waiters, now + 60_000);
    try std.testing.expectEqual(processes.items.len, servers.next);
    for (processes.items) |p| {
        try std.testing.expect(p.not_started and p.start_cutoff and p.done.load(.acquire));
        try std.testing.expectEqual(@as(std.posix.pid_t, 0), p.pid);
    }
    try std.testing.expect(wait(now + 60_000, null, processes.items, &waiters, &servers, &terminal_open) == null);
    try std.testing.expect(io_mod.milliTimestamp() - now < 1_000);
    const trace = try readTraceForTest(alloc, tmp);
    var checks: std.ArrayList(Check) = .empty;
    defer freeChecks(std.testing.allocator, &checks);
    var results: std.ArrayList(ServerResult) = .empty;
    defer results.deinit(std.testing.allocator);
    try serverChildChecks(&checks, &results, std.testing.allocator, processes.items, 60_000);
    for (processes.items, checks.items) |p, check| {
        const line = try alloc.print("check {s} was never started, since too little of doctor's limit was left to start it; dropping it", .{p.name});
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, trace, line));
        const detail = try alloc.print("{s} was not checked: too little of doctor's 60 s limit was left to start it", .{p.name});
        try std.testing.expectEqualStrings(detail, check.detail);
        const fix = try alloc.print("fx mcp show {s}", .{p.name});
        try std.testing.expectEqualStrings(fix, check.fix.?);
    }
}

test "a signal drops each queued check with a trace line, and gh is never started" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const alloc = std.heap.c_allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try startTraceForTest(alloc, tmp);
    defer debug_trace.resetForTest();
    defer stop_signal.store(0, .seq_cst);
    var waiters: std.Io.Group = .init;
    var processes: std.ArrayList(*ProcessProbe) = .empty;
    const names = [_][]const u8{ "first", "second", "third" };
    for (names) |name| try processes.append(alloc, try ProcessProbe.create(alloc, name, &.{ "/bin/sh", "-c", "sleep 30" }, null));
    var servers: ServerChecks = .{ .probes = processes.items, .cap = 4 };
    recordStopSignal(.TERM);
    try std.testing.expect(try startGh(alloc, &waiters, &processes, &terminal_open) == null);
    try std.testing.expectEqual(std.posix.SIG.TERM, wait(io_mod.milliTimestamp() + 60_000, null, processes.items, &waiters, &servers, &terminal_open).?);
    const trace = try readTraceForTest(alloc, tmp);
    for (names, processes.items) |name, p| {
        try std.testing.expect(p.not_started and !p.start_cutoff);
        try std.testing.expectEqual(@as(std.posix.pid_t, 0), p.pid);
        const line = try alloc.print("check {s} was never started, since doctor got a signal first; dropping it", .{name});
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, trace, line));
    }
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, trace, "check gh was never started, since doctor got a signal first"));
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, trace, "starting check"));
}

test "a check the limit cuts says how long it ran, not the whole limit" {
    const alloc = std.testing.allocator;
    var cut: ProcessProbe = .{ .name = "late", .stopped_after_ms = 1_234 };
    cut.stopped.store(true, .release);
    var whole: ProcessProbe = .{ .name = "hung", .stopped_after_ms = 4_960 };
    whole.stopped.store(true, .release);
    var checks: std.ArrayList(Check) = .empty;
    defer freeChecks(alloc, &checks);
    var results: std.ArrayList(ServerResult) = .empty;
    defer results.deinit(alloc);
    try serverChildChecks(&checks, &results, alloc, &.{ &cut, &whole }, 5_000);
    try std.testing.expectEqualStrings("late did not answer in 1.2 s, when doctor's 5 s limit ended", checks.items[0].detail);
    try std.testing.expectEqualStrings("fx mcp show late", checks.items[0].fix.?);
    try std.testing.expectEqualStrings("hung did not answer in 5.0 s, when doctor's 5 s limit ended", checks.items[1].detail);
    try std.testing.expectEqual(ServerResult.Connection.timed_out, results.items[0].connection);
}

test "the gh line reads only how gh repo view ended" {
    const alloc = std.testing.allocator;
    var ok: ProcessProbe = .{ .name = "gh", .term = .{ .exited = 0 } };
    var signed_out: ProcessProbe = .{ .name = "gh", .term = .{ .exited = gh_auth_required } };
    var failed: ProcessProbe = .{ .name = "gh", .term = .{ .exited = 1 } };
    var crashed: ProcessProbe = .{ .name = "gh", .term = .{ .signal = .SEGV } };
    var late: ProcessProbe = .{ .name = "gh" };
    late.stopped.store(true, .release);
    var missing: ProcessProbe = .{ .name = "gh", .spawn_error = error.FileNotFound, .done = .init(true) };
    var lost: ProcessProbe = .{ .name = "gh" };
    const see_why = "run gh repo view to see why";
    const Case = struct { probe: *const ProcessProbe, status: CheckStatus, detail: []const u8, fix: ?[]const u8 };
    for ([_]Case{
        .{ .probe = &ok, .status = .ok, .detail = "gh can use this repository", .fix = null },
        .{ .probe = &signed_out, .status = .warn, .detail = "gh is not signed in for this repository", .fix = "gh auth login" },
        .{ .probe = &failed, .status = .warn, .detail = "gh could not use this repository", .fix = see_why },
        .{ .probe = &crashed, .status = .warn, .detail = "gh repo view ended early (terminated with signal SEGV)", .fix = see_why },
        .{ .probe = &late, .status = .warn, .detail = "gh repo view did not answer in 5 s", .fix = see_why },
        .{ .probe = &missing, .status = .warn, .detail = "GitHub CLI not found on PATH; fx pr --create and fx issue --create need it", .fix = "install gh from https://cli.github.com" },
        .{ .probe = &lost, .status = .warn, .detail = "gh repo view gave no result", .fix = see_why },
    }) |case| {
        var checks: std.ArrayList(Check) = .empty;
        defer freeChecks(alloc, &checks);
        try ghCheck(&checks, alloc, case.probe, 5_000);
        try std.testing.expectEqual(@as(usize, 1), checks.items.len);
        try std.testing.expectEqual(case.status, checks.items[0].status);
        try std.testing.expectEqualStrings(case.detail, checks.items[0].detail);
        if (case.fix) |fix| try std.testing.expectEqualStrings(fix, checks.items[0].fix.?) else try std.testing.expect(checks.items[0].fix == null);
    }
    var checks: std.ArrayList(Check) = .empty;
    defer freeChecks(alloc, &checks);
    try ghCheck(&checks, alloc, null, 5_000);
    try std.testing.expectEqual(@as(usize, 0), checks.items.len);
}

test "the wait notice names each network check doctor started and the limit" {
    const alloc = std.testing.allocator;
    const Case = struct { waiting: Waiting, want: ?[]const u8 };
    for ([_]Case{
        .{ .waiting = .{ .provider = .gateway, .mcp_servers = 3, .gh = .checking }, .want = "checking AI Gateway, 3 MCP servers, and gh (up to 5 s)...\n" },
        .{ .waiting = .{ .mcp_servers = 1 }, .want = "checking 1 MCP server (up to 5 s)...\n" },
        .{ .waiting = .{ .provider = .grok, .gh = .checking }, .want = "checking Grok and gh (up to 5 s)...\n" },
        .{ .waiting = .{}, .want = null },
    }) |case| {
        const notice = try waitNotice(alloc, case.waiting, 5_000);
        defer if (notice) |text| alloc.free(text);
        if (case.want) |want| try std.testing.expectEqualStrings(want, notice.?) else try std.testing.expect(notice == null);
    }
}

fn entryCount(dir: std.Io.Dir) !usize {
    var count: usize = 0;
    var it = dir.iterate();
    while (try it.next(io_mod.getIo())) |_| count += 1;
    return count;
}

const forker_start_cap: usize = 200;
const forker_start_cap_arg = std.fmt.comptimePrint("{d}", .{forker_start_cap});
const forker_rounds: usize = 5;
const forker_reap_ms: i64 = 1_000;

fn killForkerLeftovers(dir: std.Io.Dir, forkers: []const ?*ProcessProbe) void {
    for (forkers) |forker| {
        const probe = forker orelse continue;
        killUnreaped(probe.pid, &probe.done);
    }
    var it = dir.iterate();
    while (it.next(io_mod.getIo()) catch null) |entry| {
        const pid = testing_pid.parse(entry.name) catch continue;
        if (process_tree.processIsAlive(std.heap.c_allocator, pid) catch true) killStarted(&.{pid});
    }
}

var holding_forker: ?*ProcessProbe = null;
var moved_fd: std.posix.fd_t = -1;
const fifo_c = struct {
    extern "c" fn mkfifo(path: [*:0]const u8, mode: std.c.mode_t) c_int;
};
const moves_to_wait_for: usize = 2;
const moves_wait_ms: i64 = 5_000;

fn movedBytesWithin(timeout_ms: i32) bool {
    var fds = [_]std.posix.pollfd{.{ .fd = moved_fd, .events = std.posix.POLL.IN, .revents = 0 }};
    return (std.posix.poll(&fds, timeout_ms) catch 0) > 0;
}

fn holdUntilForkerMovesMore(root: std.posix.pid_t) void {
    const forker = holding_forker orelse return;
    if (forker.pid != root or forker.stop_landed) return;
    waitForMoves();
}

fn waitForMoves() void {
    var chunk: [64]u8 = undefined;
    while (movedBytesWithin(0)) {
        const n = std.posix.read(moved_fd, &chunk) catch return;
        if (n == 0) return;
    }
    const limit = io_mod.milliTimestamp() + moves_wait_ms;
    var moved: usize = 0;
    while (moved < moves_to_wait_for) {
        const left = limit - io_mod.milliTimestamp();
        if (left <= 0 or !movedBytesWithin(@intCast(left))) return;
        const n = std.posix.read(moved_fd, &chunk) catch return;
        if (n == 0) return;
        moved += n;
    }
}

test "stopping a check that keeps starting processes in groups of their own leaves none of them" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const alloc = std.heap.c_allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);
    var forkers: [forker_rounds]?*ProcessProbe = @splat(null);
    defer killForkerLeftovers(tmp.dir, &forkers);
    test_after_listing = &holdUntilForkerMovesMore;
    defer test_after_listing = null;
    defer holding_forker = null;
    const script =
        \\use Fcntl;
        \\$SIG{HUP} = "IGNORE";
        \\sysopen(W, $ARGV[2], O_WRONLY | O_NONBLOCK) or exit 1;
        \\my $flags = fcntl(W, F_GETFL, 0);
        \\defined $flags and fcntl(W, F_SETFL, $flags & ~O_NONBLOCK) or exit 1;
        \\for (1 .. $ARGV[1]) {
        \\    my $pid = fork();
        \\    exit 1 unless defined $pid;
        \\    if (!$pid) { close W; sleep 30; exit 0 }
        \\    open(F, ">", "$ARGV[0]/$pid") or exit 1;
        \\    close F;
        \\    setpgrp($pid, $pid);
        \\    syswrite(W, "x", 1);
        \\    select(undef, undef, undef, 0.001);
        \\}
        \\1 while wait() != -1;
    ;
    for (&forkers, 0..) |*forker, round| {
        var waiters: std.Io.Group = .init;
        var moved_path_buf: [std.posix.PATH_MAX]u8 = undefined;
        const moved_path = try std.mem.printSentinel(&moved_path_buf, "{s}/moved-{d}", .{ dir, round }, 0);
        if (fifo_c.mkfifo(moved_path, 0o600) != 0) return error.PipeFailed;
        defer _ = std.c.unlink(moved_path);
        const moved_read = std.c.open(moved_path, .{ .ACCMODE = .RDONLY, .NONBLOCK = true, .CLOEXEC = true });
        if (moved_read < 0) return error.PipeFailed;
        defer _ = std.c.close(moved_read);
        const before = try entryCount(tmp.dir);
        const argv = [_][]const u8{ "/usr/bin/perl", "-e", script, dir, forker_start_cap_arg, moved_path };
        const probe = try ProcessProbe.create(alloc, "forker", &argv, null);
        probe.spawn(&waiters, null);
        forker.* = probe;
        var waited = false;
        errdefer if (!waited) {
            killUnreaped(probe.pid, &probe.done);
            waiters.cancel(io_mod.getIo());
        };
        const started_one = for (0..1_000) |_| {
            if (try entryCount(tmp.dir) > before) break true;
            io_mod.sleep(5 * std.time.ns_per_ms);
        } else false;
        io_mod.sleep((5 * round) * std.time.ns_per_ms);
        probe.stopped.store(true, .release);
        holding_forker = probe;
        moved_fd = moved_read;
        stopTrees(&.{probe});
        const forker_pids = [_]std.posix.pid_t{probe.pid};
        var watchdog: StopWatchdog = .{ .pids = &forker_pids };
        try watchdog.arm();
        defer _ = watchdog.disarm();
        waiters.cancel(io_mod.getIo());
        waited = true;
        if (watchdog.disarm()) {
            std.debug.print(stop_path_hung_fmt, .{ "cancelling the forker's waiter", stop_bound_ms });
            return error.StopPathHung;
        }
        try std.testing.expect(started_one);
        try std.testing.expect(probe.done.load(.acquire));
    }
    const left = try recordedLeftAlive(alloc, tmp.dir);
    if (left.alive != 0) std.debug.print("{d} of the {d} processes the forkers started were still alive {d} ms after the stops\n", .{ left.alive, left.started, forker_reap_ms });
    try std.testing.expect(left.alive == 0);
    try std.testing.expect(left.started > 0);
}

fn recordedLeftAlive(alloc: Allocator, dir: std.Io.Dir) !struct { started: usize, alive: usize } {
    var started: usize = 0;
    var alive: usize = 0;
    const reap_limit = io_mod.milliTimestamp() + forker_reap_ms;
    var it = dir.iterate();
    while (try it.next(io_mod.getIo())) |entry| {
        const pid = testing_pid.parse(entry.name) catch continue;
        started += 1;
        while (try process_tree.processIsAlive(alloc, pid)) {
            if (io_mod.milliTimestamp() >= reap_limit) {
                alive += 1;
                break;
            }
            io_mod.sleep(5 * std.time.ns_per_ms);
        }
    }
    return .{ .started = started, .alive = alive };
}

const late_stop_rounds: usize = 10;
const late_start_count: usize = 50;
const late_start_count_arg = std.fmt.comptimePrint("{d}", .{late_start_count});

var late_owner_dir: ?std.Io.Dir = null;
var late_round: usize = 0;
var late_stop_fired = false;

fn lateOwnerPid(dir: std.Io.Dir, round: usize) ?std.posix.pid_t {
    var prefix_buf: [32]u8 = undefined;
    const prefix = std.mem.print(&prefix_buf, "owner-{d}-", .{round}) catch return null;
    var it = dir.iterate();
    while (it.next(io_mod.getIo()) catch null) |entry| {
        if (!std.mem.startsWith(u8, entry.name, prefix)) continue;
        return testing_pid.parse(entry.name[prefix.len..]) catch null;
    }
    return null;
}

fn landLate(root: std.posix.pid_t) void {
    _ = root;
    if (late_stop_fired) return;
    const dir = late_owner_dir orelse return;
    const owner = lateOwnerPid(dir, late_round) orelse return;
    late_stop_fired = true;
    std.posix.kill(owner, .CONT) catch return;
}

fn holdWhileOwnerRuns(root: std.posix.pid_t) void {
    _ = root;
    const dir = late_owner_dir orelse return;
    const owner = lateOwnerPid(dir, late_round) orelse return;
    if (process_tree.processIsStopped(std.heap.c_allocator, owner) catch true) return;
    waitForMoves();
}

test "a process a check started whose stop lands late leaves none of what it starts" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const alloc = std.heap.c_allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);
    var checks: [late_stop_rounds]?*ProcessProbe = @splat(null);
    defer killForkerLeftovers(tmp.dir, &checks);
    test_after_stop = &landLate;
    defer test_after_stop = null;
    test_after_relisting = &holdWhileOwnerRuns;
    defer test_after_relisting = null;
    defer late_owner_dir = null;
    defer moved_fd = -1;
    const script =
        \\use POSIX ();
        \\use Fcntl;
        \\$SIG{HUP} = "IGNORE";
        \\my $go = 0;
        \\my $owner = fork();
        \\exit 1 unless defined $owner;
        \\if (!$owner) {
        \\    $SIG{CONT} = sub { $go = 1 };
        \\    POSIX::setsid() or exit 1;
        \\    sysopen(W, $ARGV[3], O_WRONLY | O_NONBLOCK) or exit 1;
        \\    my $flags = fcntl(W, F_GETFL, 0);
        \\    defined $flags and fcntl(W, F_SETFL, $flags & ~O_NONBLOCK) or exit 1;
        \\    open(F, ">", "$ARGV[0]/$$") or exit 1;
        \\    close F;
        \\    open(F, ">", "$ARGV[0]/owner-$ARGV[2]-$$") or exit 1;
        \\    close F;
        \\    syswrite(W, "r", 1);
        \\    select(undef, undef, undef, 0.005) until $go;
        \\    for (1 .. $ARGV[1]) {
        \\        my $pid = fork();
        \\        exit 1 unless defined $pid;
        \\        if (!$pid) { close W; sleep 30; exit 0 }
        \\        open(F, ">", "$ARGV[0]/$pid") or exit 1;
        \\        close F;
        \\        setpgrp($pid, $pid);
        \\        syswrite(W, "x", 1);
        \\    }
        \\    kill 'STOP', $$;
        \\    1 while wait() != -1;
        \\    exit 0;
        \\}
        \\1 while wait() != -1;
    ;
    for (&checks, 0..) |*check, round| {
        var waiters: std.Io.Group = .init;
        var moved_path_buf: [std.posix.PATH_MAX]u8 = undefined;
        const moved_path = try std.mem.printSentinel(&moved_path_buf, "{s}/late-moved-{d}", .{ dir, round }, 0);
        if (fifo_c.mkfifo(moved_path, 0o600) != 0) return error.PipeFailed;
        defer _ = std.c.unlink(moved_path);
        const moved_read = std.c.open(moved_path, .{ .ACCMODE = .RDONLY, .NONBLOCK = true, .CLOEXEC = true });
        if (moved_read < 0) return error.PipeFailed;
        defer _ = std.c.close(moved_read);
        moved_fd = moved_read;
        late_owner_dir = tmp.dir;
        late_round = round;
        late_stop_fired = false;
        var round_buf: [16]u8 = undefined;
        const round_arg = try std.mem.print(&round_buf, "{d}", .{round});
        const argv = [_][]const u8{ "/usr/bin/perl", "-e", script, dir, late_start_count_arg, round_arg, moved_path };
        const probe = try ProcessProbe.create(alloc, "late-owner", &argv, null);
        probe.spawn(&waiters, null);
        check.* = probe;
        var waited = false;
        errdefer if (!waited) {
            killUnreaped(probe.pid, &probe.done);
            waiters.cancel(io_mod.getIo());
        };
        var ready_byte: [1]u8 = undefined;
        const ready = movedBytesWithin(@intCast(moves_wait_ms)) and (std.posix.read(moved_fd, &ready_byte) catch 0) == 1;
        probe.stopped.store(true, .release);
        stopTrees(&.{probe});
        waiters.cancel(io_mod.getIo());
        waited = true;
        try std.testing.expect(ready);
        try std.testing.expect(late_stop_fired);
        try std.testing.expect(probe.done.load(.acquire));
    }
    const left = try recordedLeftAlive(alloc, tmp.dir);
    if (left.alive != 0) std.debug.print("{d} of the {d} processes the late owners started were still alive {d} ms after the stops\n", .{ left.alive, left.started, forker_reap_ms });
    try std.testing.expect(left.alive == 0);
    try std.testing.expect(left.started > late_stop_rounds);
}

test "a check whose waiter has reaped it is not signalled again, and one it has not is ended" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const io = io_mod.getIo();
    for ([_]bool{ true, false }) |reaped| {
        var child = try std.process.spawn(io, .{ .argv = &.{ "/bin/sleep", "30" }, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore, .pgid = 0 });
        const pid = child.id.?;
        var done: std.atomic.Value(bool) = .init(reaped);
        killUnreaped(pid, &done);
        std.posix.kill(pid, .TERM) catch {};
        const term = try child.wait(io);
        try std.testing.expect(term == .signal);
        try std.testing.expectEqual(if (reaped) std.posix.SIG.TERM else std.posix.SIG.KILL, term.signal);
    }
}

test "a check that has already exited does not hold up the stop of the others" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const alloc = std.heap.c_allocator;
    const io = io_mod.getIo();
    var exited: ProcessProbe = .{ .name = "exited" };
    exited.child = try std.process.spawn(io, .{ .argv = &.{ "/bin/sh", "-c", "exit 0" }, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore, .pgid = 0 });
    exited.pid = exited.child.id.?;
    defer _ = exited.child.wait(io) catch {};
    for (0..1_000) |_| {
        if (!try process_tree.processIsAlive(alloc, exited.pid)) break;
        io_mod.sleep(std.time.ns_per_ms);
    }
    const started = io_mod.milliTimestamp();
    stopTrees(&.{&exited});
    try std.testing.expect(exited.stop_landed);
    try std.testing.expect(io_mod.milliTimestamp() - started < stop_land_ms);
}

test "a check holds at the process door once a close saved" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const HeldCheck = struct {
        fn run() void {
            const alloc = std.heap.c_allocator;
            var waiters: std.Io.Group = .init;
            const probe = ProcessProbe.create(alloc, "held", &.{ "/bin/sh", "-c", "exit 0" }, null) catch return;
            defer alloc.destroy(probe);
            probe.spawn(&waiters, null);
            _ = wait(io_mod.milliTimestamp() + 5_000, null, &.{probe}, &waiters, null, &terminal_open);
        }
    };
    try std.testing.expect(try testing_close_hold.heldAfterSave(HeldCheck.run, .{}));
}
