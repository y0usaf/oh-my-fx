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

fn killStarted(pids: []const std.posix.pid_t) void {
    for (pids) |pid| {
        const group = testing_pid.group(pid) catch continue;
        std.posix.kill(group, .KILL) catch {};
        std.posix.kill(pid, .KILL) catch {};
    }
}
