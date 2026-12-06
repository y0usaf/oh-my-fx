const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const collections = @import("../shared/collections.zig");
const text_utils = @import("../shared/text_utils.zig");
const json_decode = @import("../shared/json_decode.zig");
const builtin = @import("builtin");
const io_mod = @import("../shared/io.zig");
const child_wait = @import("../shared/child_wait.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const tls_roots = @import("../shared/tls_roots.zig");
const net_proxy = @import("../shared/net_proxy.zig");
const mcp = @import("../../mcp/mcp.zig");
const core = @import("owner_core.zig");
const owner_test_controls = @import("owner_test_controls.zig");
const wire = @import("owner_wire.zig");
const idle_control = @import("idle_control.zig");
const dropped_tools = @import("dropped_tools.zig");
const process_door = @import("process_door.zig");

const Allocator = std.mem.Allocator;
const engine = mcp.engine;

pub const mode = "--fx-internal-mcp-owner";
pub const run_dir_name = "run";
pub const socket_name = std.fmt.comptimePrint("mcp-owner-v{d}.sock", .{wire.version});
pub const lock_name = std.fmt.comptimePrint("mcp-owner-v{d}.lock", .{wire.version});
pub const exit_grace_ms: i64 = 500;
const poll_ms = 20;

const max_pending_events: usize = 4096;

pub fn isModeRaw(raw_args: []const [*:0]const u8) bool {
    return raw_args.len == 3 and std.mem.eql(u8, std.mem.sliceTo(raw_args[1], 0), mode);
}

var signal_stop = std.atomic.Value(bool).init(false);

fn onSignal(_: std.posix.SIG) callconv(.c) void {
    signal_stop.store(true, .release);
}

fn installSignals() void {
    const action: std.posix.Sigaction = .{
        .handler = .{ .handler = onSignal },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(std.posix.SIG.TERM, &action, null);
    std.posix.sigaction(std.posix.SIG.INT, &action, null);
}

pub fn run(alloc: Allocator, fx_home: []const u8, client_version: []const u8) !void {
    _ = std.c.setsid();
    _ = std.c.chdir("/");
    installSignals();
    var stop = std.atomic.Value(bool).init(false);
    serveInternal(io_mod.getIo(), alloc, fx_home, &stop, client_version, true) catch |err| switch (err) {
        error.LockBusy => return,
        else => return err,
    };
}

const ShellEvent = union(enum) {
    core: core.Event,
    register: struct { registered: core.Registered, config: OwnedConfig },
    call: struct { client: core.ClientId, id: u32, key: core.Key, tool: []u8, arguments: ?[]u8 },
    respond: struct { client: core.ClientId, id: u32, values: []u8 },
    answer: struct { client: core.ClientId, key: core.Key, slot: u8, n: u32, action: mcp.elicitation.Action, content: ?[]u8 },

    fn event(e: *const ShellEvent) core.Event {
        return switch (e.*) {
            .core => |only| only,
            .register => |register| .{ .registered = register.registered },
            .call => |call| .{ .call = .{ .client = call.client, .id = call.id, .key = call.key, .tool = call.tool, .arguments = call.arguments } },
            .respond => |respond| .{ .respond = .{ .client = respond.client, .id = respond.id, .values = respond.values } },
            .answer => |answer| .{ .answer = .{ .client = answer.client, .key = answer.key, .slot = answer.slot, .n = answer.n, .action = answer.action, .content = answer.content } },
        };
    }

    fn acceptedConfig(e: *ShellEvent, effects: []const core.Effect) ?*OwnedConfig {
        const register = switch (e.*) {
            .register => |*r| r,
            else => return null,
        };
        for (effects) |effect| switch (effect) {
            .register_slot => |slot| {
                if (std.mem.eql(u8, &slot.key, &register.registered.key)) return &register.config;
            },
            else => {},
        };
        return null;
    }

    fn deinit(e: *ShellEvent, gpa: Allocator) void {
        switch (e.*) {
            .core => {},
            .register => |*register| register.config.deinit(gpa),
            .call => |call| {
                gpa.free(call.tool);
                if (call.arguments) |arguments| gpa.free(arguments);
            },
            .respond => |respond| gpa.free(respond.values),
            .answer => |answer| if (answer.content) |content| gpa.free(content),
        }
        e.* = undefined;
    }
};

const Connection = struct {
    owner: *Owner,
    id: core.ClientId,
    stream: std.Io.net.Stream,
    tasks: std.Io.Group = .init,
    running: std.atomic.Value(u8) = .init(0),
    mutex: std.Io.Mutex = .init,
    changed: std.Io.Condition = .init,
    queue: std.ArrayList([]u8) = .empty,
    queued_bytes: usize = 0,
    closed: bool = false,
    gone: bool = false,
    left_applied: bool = false,
    cancelled: bool = false,

    fn endTask(c: *Connection) void {
        _ = c.running.fetchSub(1, .acq_rel);
    }
};

const Owner = struct {
    io: std.Io,
    gpa: Allocator,
    stop: *std.atomic.Value(bool),
    client_version: []const u8,
    fail_task_start: ?Task = null,
    mutex: std.Io.Mutex = .init,
    events: std.ArrayList(ShellEvent) = .empty,
    connections: [core.max_clients]?*Connection = @splat(null),
    open: u32 = 0,
    last_open_ms: i64 = 0,
    configs: collections.StringArrayMap(OwnedConfig) = .empty,
    configs_mutex: std.Io.Mutex = .init,
    engine_configs: std.ArrayList(EngineEntry) = .empty,

    fn stopping(o: *Owner) bool {
        return o.stop.load(.acquire) or signal_stop.load(.acquire);
    }

    fn now(o: *const Owner) i64 {
        _ = o;
        return std.Io.Clock.awake.now(io_mod.getIo()).toMilliseconds();
    }

    fn push(o: *Owner, event: ShellEvent) void {
        var dropped = event;
        const leave = leaveOf(event);
        o.mutex.lockUncancelable(o.io);
        if (leave) |id| {
            for (o.events.items) |pending| if (leaveOf(pending)) |held| if (held == id) {
                o.mutex.unlock(o.io);
                dropped.deinit(o.gpa);
                return;
            };
        }
        if (o.events.items.len < max_pending_events or leave != null) {
            o.events.append(o.gpa, event) catch |err| {
                o.mutex.unlock(o.io);
                dropped.deinit(o.gpa);
                debug_trace.logf("mcp-owner", "owner event dropped reason=out of memory client={?d} err={s}", .{ if (clientOf(event)) |id| @backingInt(id) else null, @errorName(err) });
                return;
            };
            o.mutex.unlock(o.io);
            return;
        }
        const pending = o.events.items.len;
        o.mutex.unlock(o.io);
        const client = clientOf(dropped);
        dropped.deinit(o.gpa);
        debug_trace.logf("mcp-owner", "owner event dropped reason=pending events at their cap client={?d} pending={d}", .{ if (client) |id| @backingInt(id) else null, pending });
        if (client) |id| if (o.connectionOf(id)) |conn| o.disconnect(conn);
    }

    fn leaveOf(event: ShellEvent) ?core.ClientId {
        return switch (event) {
            .core => |e| switch (e) {
                .gone => |id| id,
                else => null,
            },
            else => null,
        };
    }

    fn clientOf(event: ShellEvent) ?core.ClientId {
        return switch (event) {
            .call => |c| c.client,
            .respond => |r| r.client,
            .answer => |a| a.client,
            .register => |r| r.registered.client,
            .core => |e| switch (e) {
                .hello => |id| id,
                .registered => |r| r.client,
                .unregister => |u| u.client,
                .gone => |id| id,
                .bye => |id| id,
                .need => |n| n.client,
                .call => |c| c.client,
                .cancel => |c| c.client,
                .respond => |r| r.client,
                .answer => |a| a.client,
                else => null,
            },
        };
    }

    fn takeEvents(o: *Owner, into: *std.ArrayList(ShellEvent)) void {
        o.mutex.lockUncancelable(o.io);
        defer o.mutex.unlock(o.io);
        const taken = o.events;
        o.events = into.*;
        into.* = taken;
    }

    fn connectionOf(o: *Owner, id: core.ClientId) ?*Connection {
        const index = @backingInt(id);
        if (index == 0 or index > core.max_clients) return null;
        o.mutex.lockUncancelable(o.io);
        defer o.mutex.unlock(o.io);
        return o.connections[index - 1];
    }

    fn addConnection(o: *Owner, stream: std.Io.net.Stream) !void {
        const conn = o.gpa.create(Connection) catch |err| {
            stream.close(o.io);
            return err;
        };
        var mine = true;
        errdefer if (mine) o.gpa.destroy(conn);
        conn.* = .{ .owner = o, .id = undefined, .stream = stream };

        o.mutex.lockUncancelable(o.io);
        const slot = o.freeSlotLocked() orelse {
            o.mutex.unlock(o.io);
            stream.close(o.io);
            return error.TooManyClients;
        };
        conn.id = @fromBackingInt(@intCast(slot + 1));
        o.connections[slot] = conn;
        o.open += 1;
        o.last_open_ms = o.now();
        o.mutex.unlock(o.io);
        mine = false;

        if (wire.encode(o.gpa, wire.OwnerMessage{ .welcome = .{ .owner = @intCast(std.c.getpid()) } })) |frame| {
            o.enqueue(conn, frame, "welcome");
        } else |_| {}

        o.startTasks(conn);
    }

    const Task = enum { reader, writer };

    fn startTasks(o: *Owner, conn: *Connection) void {
        conn.running.store(2, .release);
        if (o.fail_task_start == .reader) {
            o.fail_task_start = null;
            return o.taskStartFailed(conn, .reader, "test");
        }
        conn.tasks.concurrent(o.io, readerTask, .{conn}) catch |err| return o.taskStartFailed(conn, .reader, @errorName(err));
        if (o.fail_task_start == .writer) {
            o.fail_task_start = null;
            return o.taskStartFailed(conn, .writer, "test");
        }
        conn.tasks.concurrent(o.io, writerTask, .{conn}) catch |err| return o.taskStartFailed(conn, .writer, @errorName(err));
    }

    fn taskStartFailed(o: *Owner, conn: *Connection, which: Task, why: []const u8) void {
        debug_trace.logf("mcp-owner", "owner connection task not started client={d} which={s} err={s}", .{ @backingInt(conn.id), @tagName(which), why });
        switch (which) {
            .reader => {
                _ = conn.running.fetchSub(2, .acq_rel);
                o.disconnect(conn);
            },
            .writer => {
                o.mutex.lockUncancelable(o.io);
                const cancel = !conn.cancelled;
                conn.cancelled = true;
                o.mutex.unlock(o.io);
                if (cancel) conn.tasks.cancel(o.io);
                _ = conn.running.fetchSub(1, .acq_rel);
                o.disconnect(conn);
            },
        }
    }

    fn freeSlotLocked(o: *Owner) ?usize {
        for (o.connections, 0..) |maybe, index| if (maybe == null) return index;
        return null;
    }

    fn reapConnections(o: *Owner) void {
        var reaped: [core.max_clients]*Connection = undefined;
        var count: usize = 0;
        o.mutex.lockUncancelable(o.io);
        for (o.connections, 0..) |maybe, index| {
            const conn = maybe orelse continue;
            if (!conn.left_applied or conn.running.load(.acquire) != 0) continue;
            o.connections[index] = null;
            reaped[count] = conn;
            count += 1;
        }
        o.mutex.unlock(o.io);
        for (reaped[0..count]) |conn| {
            conn.tasks.await(o.io) catch {};
            for (conn.queue.items) |frame| o.gpa.free(frame);
            conn.queue.deinit(o.gpa);
            conn.stream.close(o.io);
            o.gpa.destroy(conn);
        }
        if (comptime builtin.is_test) {
            if (count > 0) {
                if (owner_test_controls.on_connections_reaped) |hook| hook(o.io, count);
            }
        }
    }

    fn markLeft(o: *Owner, id: core.ClientId) void {
        var ended: ?*Connection = null;
        o.mutex.lockUncancelable(o.io);
        const index = @backingInt(id);
        if (index != 0 and index <= core.max_clients) if (o.connections[index - 1]) |conn| {
            conn.left_applied = true;
            if (!conn.cancelled and conn.running.load(.acquire) != 0) {
                conn.cancelled = true;
                ended = conn;
            }
        };
        o.mutex.unlock(o.io);
        if (ended) |conn| conn.tasks.cancel(o.io);
    }

    fn disconnect(o: *Owner, conn: *Connection) void {
        var tell = false;
        conn.mutex.lockUncancelable(o.io);
        if (!conn.gone) {
            conn.gone = true;
            tell = true;
        }
        conn.closed = true;
        conn.changed.broadcast(o.io);
        conn.mutex.unlock(o.io);
        if (!tell) return;
        o.push(.{ .core = .{ .gone = conn.id } });
        o.mutex.lockUncancelable(o.io);
        o.open -|= 1;
        o.last_open_ms = o.now();
        o.mutex.unlock(o.io);
    }

    fn enqueue(o: *Owner, conn: *Connection, frame: []u8, what: []const u8) void {
        conn.mutex.lockUncancelable(o.io);
        const over = conn.queued_bytes + frame.len > 2 * wire.max_frame_bytes;
        if (conn.closed or over) {
            if (!conn.closed and over) debug_trace.logf("mcp-owner", "owner client disconnected reason=write queue over its cap client={d} frame={s} bytes={d}", .{ @backingInt(conn.id), what, frame.len });
            conn.closed = true;
            conn.changed.broadcast(o.io);
            conn.mutex.unlock(o.io);
            o.gpa.free(frame);
            if (over) o.disconnect(conn);
            return;
        }
        conn.queue.append(o.gpa, frame) catch |err| {
            conn.mutex.unlock(o.io);
            o.gpa.free(frame);
            debug_trace.logf("mcp-owner", "owner frame dropped reason=queue append err={s} client={d} frame={s} bytes={d}", .{ @errorName(err), @backingInt(conn.id), what, frame.len });
            return;
        };
        conn.queued_bytes += frame.len;
        conn.changed.signal(o.io);
        conn.mutex.unlock(o.io);
    }

    fn closeAll(o: *Owner) void {
        var conns: [core.max_clients]*Connection = undefined;
        var count: usize = 0;
        o.mutex.lockUncancelable(o.io);
        for (o.connections) |maybe| {
            const conn = maybe orelse continue;
            conns[count] = conn;
            count += 1;
        }
        o.connections = @splat(null);
        o.mutex.unlock(o.io);
        for (conns[0..count]) |conn| {
            conn.tasks.cancel(o.io);
            for (conn.queue.items) |frame| o.gpa.free(frame);
            conn.queue.deinit(o.gpa);
            conn.stream.close(o.io);
            o.gpa.destroy(conn);
        }
    }

    fn deinit(o: *Owner) void {
        const gpa = o.gpa;
        for (o.engine_configs.items) |*entry| entry.deinit();
        o.engine_configs.deinit(gpa);
        for (o.events.items) |*event| event.deinit(gpa);
        o.events.deinit(gpa);
        var iterator = o.configs.iterator();
        while (iterator.next()) |entry| {
            gpa.free(entry.key_ptr.*);
            entry.value_ptr.deinit(gpa);
        }
        o.configs.deinit(gpa);
    }
};

const EngineEntry = struct {
    config: engine.Config,
    arena: std.heap.ArenaAllocator,

    fn deinit(entry: *EngineEntry) void {
        entry.arena.deinit();
        entry.* = undefined;
    }
};

const OwnedConfig = struct {
    argv: [][]u8,
    env: [][2][]u8,
    cwd: ?[]u8,
    timeouts: ?wire.ServerConfig.Timeouts,
    auth: struct {
        client_id: ?[]u8 = null,
        client_secret: ?[]u8 = null,
        client_metadata_url: ?[]u8 = null,
        resource: ?[]u8 = null,
        scopes: ?[]u8 = null,
        client_name: []u8,
    },

    fn deinit(c: *OwnedConfig, gpa: Allocator) void {
        for (c.argv) |arg| gpa.free(arg);
        gpa.free(c.argv);
        for (c.env) |pair| {
            gpa.free(pair[0]);
            gpa.free(pair[1]);
        }
        gpa.free(c.env);
        if (c.cwd) |cwd| gpa.free(cwd);
        inline for (.{ "client_id", "client_secret", "client_metadata_url", "resource", "scopes" }) |field| {
            if (@field(c.auth, field)) |value| gpa.free(value);
        }
        gpa.free(c.auth.client_name);
        c.* = undefined;
    }

    fn take(c: *OwnedConfig) OwnedConfig {
        const held = c.*;
        c.* = .{ .argv = &.{}, .env = &.{}, .cwd = null, .timeouts = null, .auth = .{ .client_name = &.{} } };
        return held;
    }
};

fn ownConfig(gpa: Allocator, config: wire.ServerConfig) Allocator.Error!OwnedConfig {
    var owned: OwnedConfig = .{
        .argv = &.{},
        .env = &.{},
        .cwd = null,
        .timeouts = config.timeouts,
        .auth = .{ .client_name = &.{} },
    };
    errdefer owned.deinit(gpa);
    owned.argv = try gpa.alloc([]u8, config.argv.len);
    for (config.argv, owned.argv) |arg, *copy| copy.* = try gpa.dupe(u8, arg);
    owned.env = try gpa.alloc([2][]u8, config.env.len);
    for (config.env, owned.env) |entry, *pair| {
        pair.* = .{ try gpa.dupe(u8, entry.name), try gpa.dupe(u8, entry.value) };
    }
    if (config.cwd) |cwd| owned.cwd = try gpa.dupe(u8, cwd);
    inline for (.{ "client_id", "client_secret", "client_metadata_url", "resource", "scopes" }) |field| {
        if (@field(config.auth, field)) |value| @field(owned.auth, field) = try gpa.dupe(u8, value);
    }
    owned.auth.client_name = try gpa.dupe(u8, config.auth.client_name);
    return owned;
}

fn engineConfig(arena: Allocator, key: core.Key, config: *const OwnedConfig) Allocator.Error!engine.Config {
    const argv = try arena.alloc([]const u8, config.argv.len);
    for (config.argv, argv) |arg, *copy| copy.* = try arena.dupe(u8, arg);
    const map = try arena.create(std.process.Environ.Map);
    map.* = .init(arena);
    for (config.env) |pair| try map.put(try arena.dupe(u8, pair[0]), try arena.dupe(u8, pair[1]));
    var auth: @FieldType(engine.Config, "auth") = .{ .client_name = try arena.dupe(u8, config.auth.client_name) };
    inline for (.{ "client_id", "client_secret", "client_metadata_url", "resource", "scopes" }) |field| {
        @field(auth, field) = if (@field(config.auth, field)) |value| try arena.dupe(u8, value) else null;
    }
    const timeouts: ?mcp.core.request.Timeouts = if (config.timeouts) |t| .{
        .start_ms = t.start_ms,
        .idle_ms = t.idle_ms,
        .hard_ms = t.hard_ms,
        .reset_idle_on_progress = t.reset_idle_on_progress,
        .refresh_ms = t.refresh_ms,
        .refused_ms = t.refused_ms,
    } else null;
    return .{
        .name = try arena.dupe(u8, &key),
        .transport = .{ .stdio = .{ .argv = argv, .environ_map = map, .cwd = if (config.cwd) |cwd| try arena.dupe(u8, cwd) else null } },
        .auth = auth,
        .timeouts = timeouts,
    };
}

fn allowAll(_: *anyopaque, _: []const u8, _: []const u8, _: ?[]const u8) bool {
    return true;
}

fn logStderr(_: *anyopaque, server: []const u8, line: []const u8) void {
    debug_trace.logf("mcp", "MCP server stderr server={s} line={s}", .{ server, line[0..@min(line.len, 512)] });
}

fn keyFromName(name: []const u8) ?core.Key {
    if (name.len != 32) return null;
    var key: core.Key = undefined;
    @memcpy(&key, name);
    return key;
}

fn slotOf(owner: *Owner, key: core.Key) ?usize {
    for (owner.engine_configs.items, 0..) |entry, index| {
        if (std.mem.eql(u8, entry.config.name, &key)) return index;
    }
    return null;
}

fn liveSlotOf(owner: *Owner, engine_value: *const engine.Engine, key: core.Key) ?usize {
    const index = slotOf(owner, key) orelse return null;
    if (index >= engine_value.len()) return null;
    return index;
}

fn reloadEngine(owner: *Owner, engine_value: *engine.Engine, a: Allocator) void {
    const configs = a.alloc(engine.Config, owner.engine_configs.items.len) catch {
        debug_trace.logf("mcp-owner", "owner engine not reloaded reason=out of memory configs={d}", .{owner.engine_configs.items.len});
        return;
    };
    for (owner.engine_configs.items, configs) |entry, *config| config.* = entry.config;
    engine_value.reload(configs) catch |err| {
        debug_trace.logf("mcp-owner", "owner engine not reloaded reason={s} configs={d}", .{ @errorName(err), configs.len });
    };
}

fn removeEngineConfig(owner: *Owner, engine_value: *engine.Engine, a: Allocator, key: core.Key) bool {
    const index = slotOf(owner, key) orelse return false;
    const configs = a.alloc(engine.Config, owner.engine_configs.items.len - 1) catch return false;
    var at: usize = 0;
    for (owner.engine_configs.items, 0..) |entry, i| {
        if (i == index) continue;
        configs[at] = entry.config;
        at += 1;
    }
    engine_value.reload(configs) catch |err| {
        debug_trace.logf("mcp-owner", "owner engine slot not dropped reason={s} key={s}", .{ @errorName(err), key[0..] });
        return false;
    };
    var removed = owner.engine_configs.orderedRemove(index);
    removed.deinit();
    return true;
}

fn storeConfig(owner: *Owner, key: core.Key, config: OwnedConfig) void {
    const name = owner.gpa.dupe(u8, &key) catch {
        var copy = config;
        copy.deinit(owner.gpa);
        debug_trace.logf("mcp-owner", "owner config dropped reason=out of memory key={s}", .{key[0..]});
        return;
    };
    owner.configs_mutex.lockUncancelable(owner.io);
    defer owner.configs_mutex.unlock(owner.io);
    if (owner.configs.contains(&key)) {
        owner.gpa.free(name);
        var copy = config;
        copy.deinit(owner.gpa);
        return;
    }
    owner.configs.put(owner.gpa, name, config) catch {
        owner.gpa.free(name);
        var copy = config;
        copy.deinit(owner.gpa);
        debug_trace.logf("mcp-owner", "owner config dropped reason=out of memory key={s}", .{key[0..]});
    };
}
fn forgetConfig(owner: *Owner, key: core.Key) void {
    owner.configs_mutex.lockUncancelable(owner.io);
    defer owner.configs_mutex.unlock(owner.io);
    const name = owner.configs.getKeyPtr(&key) orelse return;
    const value = owner.configs.getPtr(&key) orelse return;
    const stored_name = name.*;
    var stored = value.*;
    _ = owner.configs.swapRemove(&key);
    owner.gpa.free(stored_name);
    stored.deinit(owner.gpa);
}

const ready_byte = [_]u8{1};

fn signalReadyOnFd(io: std.Io, fd: std.posix.fd_t) void {
    const file: std.Io.File = .{ .handle = fd, .flags = .{ .nonblocking = false } };
    const stat = file.stat(io) catch |err| {
        debug_trace.logf("mcp-owner", "event=owner_ready_skipped reason=stat err={s}", .{@errorName(err)});
        return;
    };
    if (stat.kind != .named_pipe) return;
    var saved_pipe: std.posix.Sigaction = undefined;
    const ignore_pipe: std.posix.Sigaction = .{
        .handler = .{ .handler = std.posix.SIG.IGN },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(std.posix.SIG.PIPE, &ignore_pipe, &saved_pipe);
    {
        defer std.posix.sigaction(std.posix.SIG.PIPE, &saved_pipe, null);
        while (true) {
            const rc = std.c.write(fd, &ready_byte, 1);
            if (rc == 1) break;
            const err = std.c.errno(rc);
            if (rc < 0 and err == .INTR) continue;
            if (rc < 0 and err == .PIPE) {
                debug_trace.logf("mcp-owner", "event=owner_ready_dropped reason=reader gone", .{});
            } else {
                debug_trace.logf(
                    "mcp-owner",
                    "event=owner_ready_signal_failed reason=write errno={d}",
                    .{if (rc < 0) @backingInt(err) else 0},
                );
            }
            break;
        }
    }
    const dev_null = std.c.open("/dev/null", .{ .ACCMODE = .WRONLY });
    if (dev_null < 0) {
        debug_trace.logf("mcp-owner", "event=owner_stdout_redirect_failed reason=open errno={d}", .{@backingInt(std.c.errno(dev_null))});
        return;
    }
    defer if (dev_null != fd) {
        _ = std.c.close(dev_null);
    };
    if (dev_null != fd) {
        while (true) {
            const rc = std.c.dup2(dev_null, fd);
            if (rc >= 0) break;
            if (std.c.errno(rc) == .INTR) continue;
            debug_trace.logf("mcp-owner", "event=owner_stdout_redirect_failed reason=dup2 errno={d}", .{@backingInt(std.c.errno(rc))});
            return;
        }
    }
}

pub fn serve(io: std.Io, gpa: Allocator, fx_home: []const u8, stop: *std.atomic.Value(bool), client_version: []const u8) !void {
    return serveInternal(io, gpa, fx_home, stop, client_version, false);
}

fn serveInternal(
    io: std.Io,
    gpa: Allocator,
    fx_home: []const u8,
    stop: *std.atomic.Value(bool),
    client_version: []const u8,
    signal_stdout: bool,
) !void {
    const run_dir = try std.Io.Dir.path.join(gpa, &.{ fx_home, run_dir_name });
    defer gpa.free(run_dir);
    std.Io.Dir.cwd().createDir(io, run_dir, .fromMode(0o700)) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };
    var dir: io_mod.VerifiedDir = .{ .dir = try std.Io.Dir.openDirAbsolute(io, run_dir, .{ .iterate = true }) };
    defer dir.close();
    var held = io_mod.acquireTimedAdvisoryLock(&dir, lock_name, 0) catch |err| switch (err) {
        error.LockBusy => return error.LockBusy,
        else => return err,
    };
    defer held.release();

    const socket_path = try std.Io.Dir.path.join(gpa, &.{ run_dir, socket_name });
    defer gpa.free(socket_path);
    std.Io.Dir.cwd().deleteFile(io, socket_path) catch {};
    var address = try std.Io.net.UnixAddress.init(socket_path);
    var listener = try address.listen(io, .{});
    var listening = true;
    defer if (listening) listener.deinit(io);
    std.Io.Dir.cwd().setFilePermissions(io, socket_path, .fromMode(0o600), .{ .follow_symlinks = false }) catch |err| {
        debug_trace.logf("mcp-owner", "owner socket not private reason=set mode err={s}", .{@errorName(err)});
    };
    if (comptime builtin.is_test) {
        if (owner_test_controls.on_listening_hook) |hook| hook(io);
    }
    if (signal_stdout) signalReadyOnFd(io, std.posix.STDOUT_FILENO);

    var owner: Owner = .{ .io = io, .gpa = gpa, .stop = stop, .client_version = client_version };
    owner.last_open_ms = owner.now();
    var loop = io.concurrent(ownerLoopTask, .{&owner}) catch |err| {
        listener.deinit(io);
        listening = false;
        std.Io.Dir.cwd().deleteFile(io, socket_path) catch {};
        return err;
    };

    while (!owner.stopping()) {
        var fds = [_]std.posix.pollfd{.{ .fd = listener.socket.handle, .events = std.posix.POLL.IN, .revents = 0 }};
        const ready = std.posix.poll(&fds, poll_ms) catch 0;
        if (ready == 0) continue;
        const stream = listener.accept(io) catch |err| {
            if (owner.stopping()) break;
            debug_trace.logf("mcp-owner", "owner accept failed err={s}", .{@errorName(err)});
            continue;
        };
        owner.addConnection(stream) catch |err| {
            debug_trace.logf("mcp-owner", "owner connection refused err={s}", .{@errorName(err)});
        };
    }

    listener.deinit(io);
    listening = false;
    owner.stop.store(true, .release);
    loop.await(io) catch {};
    owner.closeAll();
    std.Io.Dir.cwd().deleteFile(io, socket_path) catch {};
    owner.deinit();
}

fn ownerLoopTask(owner: *Owner) std.Io.Cancelable!void {
    ownerLoop(owner);
}

fn startKey(event: *const ShellEvent) ?core.Key {
    return switch (event.*) {
        .register => |r| r.registered.key,
        .call => |c| c.key,
        .core => |e| switch (e) {
            .need => |n| n.key,
            else => null,
        },
        else => null,
    };
}

fn stepShellEvent(owner: *Owner, state: *core.State, engine_value: *engine.Engine, scratch: *std.heap.ArenaAllocator, shell_event: *ShellEvent) bool {
    if (startKey(shell_event)) |key| if (engine_value.stopping(&key)) return false;
    const event = shell_event.event();
    if (event == .gone) owner.markLeft(event.gone);
    var output: core.Output = undefined;
    output.reset();
    core.step(state, event, &output);
    if (shell_event.acceptedConfig(output.effects())) |config| storeConfig(owner, shell_event.register.registered.key, config.take());
    _ = scratch.reset(.retain_capacity);
    apply(owner, state, engine_value, scratch, output.effects());
    return true;
}

fn holdEvent(owner: *Owner, held: *std.ArrayList(ShellEvent), event: ShellEvent) void {
    var dropped = event;
    if (held.items.len < max_pending_events) {
        held.append(owner.gpa, event) catch |err| {
            dropped.deinit(owner.gpa);
            debug_trace.logf("mcp-owner", "owner event dropped reason=out of memory waiting={d} err={s}", .{ held.items.len, @errorName(err) });
        };
        return;
    }
    dropped.deinit(owner.gpa);
    debug_trace.logf("mcp-owner", "owner event dropped reason=pending events at their cap waiting={d}", .{held.items.len});
}

fn ownerLoop(owner: *Owner) void {
    const io = owner.io;
    const gpa = owner.gpa;
    var engine_value: engine.Engine = undefined;
    const proxies = net_proxy.proxies();
    engine_value.init(io, gpa, .{ .context = owner, .prepare_tls = &tls_roots.prepareAnyClient, .allow = allowAll, .log = logStderr, .proxy = .{ .http = proxies.http, .https = proxies.https, .request = net_proxy.open }, .spawner = process_door.spawner }, .{
        .client = .{ .info = .{ .name = "fx", .version = owner.client_version }, .capabilities = "{\"elicitation\":{\"form\":{},\"url\":{}}}" },
        .gate = mcp.core.engine.limitsFor(idle_control.idleMs()),
        .judge = dropped_tools.judge(&owner.gpa),
    }, &.{}) catch |err| {
        debug_trace.logf("mcp-owner", "owner engine did not start err={s}", .{@errorName(err)});
        owner.stop.store(true, .release);
        return;
    };
    defer engine_value.deinit();
    const state = gpa.create(core.State) catch |err| {
        debug_trace.logf("mcp-owner", "owner route table did not allocate err={s}", .{@errorName(err)});
        owner.stop.store(true, .release);
        return;
    };
    defer gpa.destroy(state);
    state.init();
    var taken: std.ArrayList(ShellEvent) = .empty;
    defer taken.deinit(gpa);
    var held: std.ArrayList(ShellEvent) = .empty;
    defer {
        for (held.items) |*event| event.deinit(gpa);
        held.deinit(gpa);
    }
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    while (!owner.stopping()) {
        var retry = held;
        held = .empty;
        for (retry.items) |*shell_event| {
            if (stepShellEvent(owner, state, &engine_value, &scratch, shell_event)) {
                shell_event.deinit(gpa);
                continue;
            }
            holdEvent(owner, &held, shell_event.*);
        }
        retry.deinit(gpa);
        while (true) {
            taken.clearRetainingCapacity();
            owner.takeEvents(&taken);
            if (taken.items.len == 0) break;
            for (taken.items) |*shell_event| {
                if (stepShellEvent(owner, state, &engine_value, &scratch, shell_event)) {
                    shell_event.deinit(gpa);
                    continue;
                }
                holdEvent(owner, &held, shell_event.*);
            }
        }
        const loop_poll_ms: u32 = if (comptime builtin.is_test) owner_test_controls.poll_ms_override orelse poll_ms else poll_ms;
        if (engine_value.next(loop_poll_ms)) |maybe| {
            if (maybe) |event| {
                stepEngineEvent(owner, state, &engine_value, &scratch, event);
            }
        } else |err| {
            debug_trace.logf("mcp-owner", "owner engine step failed err={s}", .{@errorName(err)});
        }
        owner.reapConnections();
        if (comptime builtin.is_test) {
            if (owner_test_controls.held_configs) |watch| watch.store(owner.engine_configs.items.len, .release);
        }
        owner.mutex.lockUncancelable(io);
        const open = owner.open;
        const last = owner.last_open_ms;
        owner.mutex.unlock(io);
        if (open == 0 and owner.now() - last >= exit_grace_ms) owner.stop.store(true, .release);
    }
}

fn frameAbout(a: Allocator, message: wire.OwnerMessage) Allocator.Error![]const u8 {
    return switch (message) {
        .welcome => |m| fmt_rt.allocPrint(a, "owner={d}", .{m.owner}),
        .phase => |m| fmt_rt.allocPrint(a, "key={s}", .{m.key[0..]}),
        .tools => |m| fmt_rt.allocPrint(a, "key={s}", .{m.key[0..]}),
        .question => |m| fmt_rt.allocPrint(a, "key={s} slot={d}", .{ m.key[0..], m.slot }),
        .elicitation_complete => |m| fmt_rt.allocPrint(a, "key={s} slot={d}", .{ m.key[0..], m.slot }),
        .elicit_withdrawn => |m| fmt_rt.allocPrint(a, "key={s} slot={d}", .{ m.key[0..], m.slot }),
        .stopped_idle => |m| fmt_rt.allocPrint(a, "key={s}", .{m.key[0..]}),
        .refused => |m| if (m.key) |key| fmt_rt.allocPrint(a, "key={s} reason={s}", .{ key[0..], @tagName(m.reason) }) else a.print("call={?d} reason={s}", .{ m.call, @tagName(m.reason) }),
        .status => |m| fmt_rt.allocPrint(a, "key={s}", .{m.key[0..]}),
        .called => |m| fmt_rt.allocPrint(a, "call={d}", .{m.id}),
        .progress => |m| fmt_rt.allocPrint(a, "call={d}", .{m.id}),
        .input => |m| fmt_rt.allocPrint(a, "call={d}", .{m.id}),
    };
}

fn frameThatEndsTheCall(message: wire.OwnerMessage) ?wire.OwnerMessage {
    return switch (message) {
        .called => |m| .{
            .called = .{
                .id = m.id,
                .outcome = .malformed,
                .maybe_ran = m.maybe_ran or m.outcome == .result or m.outcome == .failure,
                .timed_out = false,
            },
        },
        else => null,
    };
}

fn sendFrame(owner: *Owner, conn: *Connection, message: wire.OwnerMessage, a: Allocator) void {
    const what = @tagName(std.meta.activeTag(message));
    const frame = wire.encode(owner.gpa, message) catch |err| {
        debug_trace.logf("mcp-owner", "owner frame dropped kind={s} {s} err={s}", .{ what, frameAbout(a, message) catch "?", @errorName(err) });
        const end = frameThatEndsTheCall(message) orelse return;
        const small = wire.encode(owner.gpa, end) catch return;
        owner.enqueue(conn, small, "called");
        return;
    };
    owner.enqueue(conn, frame, what);
}

fn apply(owner: *Owner, state: *core.State, engine_value: *engine.Engine, scratch: *std.heap.ArenaAllocator, effects: []const core.Effect) void {
    const a = scratch.allocator();
    for (effects) |effect| switch (effect) {
        .send => |send| {
            const conn = owner.connectionOf(send.to) orelse {
                continue;
            };
            sendFrame(owner, conn, send.message, a);
        },
        .broadcast => |broadcast| {
            const clients = core.clientsOf(state, broadcast.key) orelse continue;
            var index: usize = 0;
            while (index < core.max_clients) : (index += 1) {
                if (!clients.isSet(index)) continue;
                const id: core.ClientId = @fromBackingInt(@as(u32, @intCast(index + 1)));
                const conn = owner.connectionOf(id) orelse continue;
                const message = broadcastMessage(owner, engine_value, a, broadcast.key, broadcast.what) orelse continue;
                sendFrame(owner, conn, message, a);
            }
        },
        .register_slot => |slot| {
            if (slotOf(owner, slot.key) != null) continue;
            owner.configs_mutex.lockUncancelable(owner.io);
            const config = owner.configs.getPtr(&slot.key) orelse {
                owner.configs_mutex.unlock(owner.io);
                continue;
            };
            var entry: EngineEntry = .{ .config = undefined, .arena = .init(owner.gpa) };
            entry.config = engineConfig(entry.arena.allocator(), slot.key, config) catch {
                entry.arena.deinit();
                owner.configs_mutex.unlock(owner.io);
                debug_trace.logf("mcp-owner", "owner server not registered reason=out of memory key={s}", .{slot.key[0..]});
                continue;
            };
            owner.configs_mutex.unlock(owner.io);
            owner.engine_configs.append(owner.gpa, entry) catch {
                var copy = entry;
                copy.deinit();
                debug_trace.logf("mcp-owner", "owner server not registered reason=out of memory key={s}", .{slot.key[0..]});
                continue;
            };
            reloadEngine(owner, engine_value, a);
        },
        .need => |need| {
            engine_value.needTools(&need.key) catch |err| {
                debug_trace.logf("mcp-owner", "owner tool list not started err={s}", .{@errorName(err)});
                continue;
            };
            const index = liveSlotOf(owner, engine_value, need.key) orelse continue;
            if (engine_value.status(index).tools_pending) owner.push(.{ .core = .{ .engine_status = .{ .key = need.key } } });
        },
        .call => |call| {
            const handle = engine_value.call(&call.key, call.tool, call.arguments) catch |err| {
                debug_trace.logf("mcp-owner", "owner call not issued err={s}", .{@errorName(err)});
                owner.push(.{ .core = .{ .issue_failed = .{ .call = call.call } } });
                continue;
            };
            owner.push(.{ .core = .{ .issued = .{ .call = call.call, .handle = handle } } });
        },
        .cancel => |cancel| {
            engine_value.cancel(cancel.handle) catch |err| {
                debug_trace.logf("mcp-owner", "owner cancel not sent err={s}", .{@errorName(err)});
            };
        },
        .respond => |respond| {
            const values = json_decode.parseFromSliceLeaky([]const []const u8, a, respond.values, .{}) catch |err| {
                debug_trace.logf("mcp-owner", "owner respond dropped reason=malformed values handle={d} err={s}", .{ respond.handle, @errorName(err) });
                engine_value.cancel(respond.handle) catch |cancel_err| {
                    debug_trace.logf("mcp-owner", "owner cancel not sent handle={d} err={s}", .{ respond.handle, @errorName(cancel_err) });
                };
                continue;
            };
            engine_value.respond(respond.handle, values) catch |err| {
                debug_trace.logf("mcp-owner", "owner respond not sent err={s}", .{@errorName(err)});
            };
        },
        .answer => |answer| engine_value.answerElicitation(&answer.key, .{ .slot = answer.slot, .n = answer.n }, .{ .action = answer.action, .content = answer.content }) catch |err| {
            debug_trace.logf("mcp-owner", "owner answer not sent err={s}", .{@errorName(err)});
        },
        .disconnect => |disconnect| {
            forgetConfig(owner, disconnect.key);
            if (removeEngineConfig(owner, engine_value, a, disconnect.key)) continue;
            engine_value.disconnect(&disconnect.key) catch |err| {
                debug_trace.logf("mcp-owner", "owner server not disconnected err={s}", .{@errorName(err)});
            };
        },
        .refuse => |refuse| {
            const conn = owner.connectionOf(refuse.to) orelse continue;
            debug_trace.logf("mcp-owner", "owner request refused reason={s} client={d} key={?s}", .{ @tagName(refuse.reason), @backingInt(refuse.to), if (refuse.key) |key| key[0..] else null });
            sendFrame(owner, conn, .{ .refused = .{
                .reason = refuse.reason,
                .key = refuse.key,
                .call = refuse.call,
            } }, scratch.allocator());
        },
        .log => |log| debug_trace.logf("mcp-owner", "owner dropped user state what={s} client={?d}", .{ @tagName(log.what), if (log.client) |c| @backingInt(c) else null }),
    };
}

fn broadcastMessage(owner: *Owner, engine_value: *engine.Engine, a: Allocator, key: core.Key, what: core.Broadcast) ?wire.OwnerMessage {
    return switch (what) {
        .phase => |phase| .{ .phase = .{ .key = key, .phase = phase } },
        .tools => |tools| .{
            .tools = .{
                .key = key,
                .ok = tools.ok,
                .fresh = tools.fresh,
                .needs_auth = tools.needs_auth,
                .list_refusal = refusalMessage(owner, engine_value, a, key),
                .dropped = droppedMessage(owner, engine_value, key),
                .tools = toolsJson(owner, engine_value, a, key),
            },
        },
        .status => statusMessage(owner, engine_value, a, key) orelse return null,
        .stopped_idle => .{ .stopped_idle = .{ .key = key } },
        .elicitation_complete => |slot| .{ .elicitation_complete = .{ .key = key, .slot = slot } },
        .elicit_withdrawn => |slot| .{ .elicit_withdrawn = .{ .key = key, .slot = slot } },
    };
}

fn statusMessage(owner: *Owner, engine_value: *engine.Engine, a: Allocator, key: core.Key) ?wire.OwnerMessage {
    const index = liveSlotOf(owner, engine_value, key) orelse {
        debug_trace.logf("mcp-owner", "owner status dropped reason=no engine slot yet", .{});
        return null;
    };
    const status = engine_value.status(index);
    var tail_buf: [mcp.stdio.tail_max]u8 = undefined;
    const tail = engine_value.stderrTail(index, &tail_buf);
    return .{ .status = .{
        .key = key,
        .phase = status.phase,
        .version = if (status.version) |v| a.dupe(u8, v) catch null else null,
        .last_error = if (status.last_error) |e| a.dupe(u8, e) catch null else null,
        .stderr_tail = if (tail) |t| a.dupe(u8, t) catch null else null,
        .instructions = if (engine_value.instructions(&key)) |text| a.dupe(u8, text) catch null else null,
        .exit_code = if (status.exit) |e| (switch (e) {
            .code => |c| c,
            .signal => null,
        }) else null,
        .exit_signal = if (status.exit) |e| (switch (e) {
            .signal => |n| n,
            .code => null,
        }) else null,
        .stray_line = if (status.stray_line) |line| a.dupe(u8, line) catch null else null,
        .list_refusal = if (status.list_refusal) |words| a.dupe(u8, words) catch null else null,
        .tools_pending = status.tools_pending,
    } };
}

fn refusalMessage(owner: *Owner, engine_value: *engine.Engine, a: Allocator, key: core.Key) ?[]const u8 {
    const index = liveSlotOf(owner, engine_value, key) orelse return null;
    const words = engine_value.status(index).list_refusal orelse return null;
    return a.dupe(u8, words) catch null;
}

fn droppedMessage(owner: *Owner, engine_value: *engine.Engine, key: core.Key) mcp.tools.Dropped {
    const index = liveSlotOf(owner, engine_value, key) orelse return .{};
    return engine_value.status(index).dropped;
}

fn toolsJson(owner: *Owner, engine_value: *engine.Engine, a: Allocator, key: core.Key) []const u8 {
    _ = owner;
    const list = engine_value.toolList(&key) catch return "[]";
    var out: std.ArrayList(u8) = .empty;
    out.append(a, '[') catch return "[]";
    for (0..list.len()) |i| {
        if (i > 0) out.append(a, ',') catch return "[]";
        out.appendSlice(a, list.get(i).raw) catch return "[]";
    }
    out.append(a, ']') catch return "[]";
    return out.items;
}

fn stepEngineEvent(owner: *Owner, state: *core.State, engine_value: *engine.Engine, scratch: *std.heap.ArenaAllocator, event: engine.Event) void {
    _ = scratch.reset(.retain_capacity);
    const a = scratch.allocator();
    const key = keyFromName(event.server) orelse return;
    var status_output: core.Output = undefined;
    status_output.reset();
    core.step(state, .{ .engine_status = .{ .key = key } }, &status_output);
    apply(owner, state, engine_value, scratch, status_output.effects());
    var core_event: ?core.Event = null;
    switch (event.kind) {
        .phase => |phase| core_event = .{ .engine_phase = .{ .key = key, .phase = phase } },
        .called => |called| {
            var answer: ?[]const u8 = null;
            if (called.answer) |call| {
                answer = std.json.Stringify.valueAlloc(a, call, .{}) catch |err| blk: {
                    debug_trace.logf("mcp-owner", "owner call answer dropped reason=out of memory err={s}", .{@errorName(err)});
                    break :blk null;
                };
            }
            core_event = .{
                .engine_called = .{
                    .handle = called.call,
                    .outcome = called.outcome,
                    .maybe_ran = called.maybe_ran,
                    .timed_out = called.timed_out,
                    .oversized = called.oversized,
                    .answer = answer,
                    .refused_bytes = called.refused_bytes,
                    .refused_body = called.refused_body,
                    .lost_why = called.lost_why,
                },
            };
        },
        .progress => |progress| core_event = .{ .engine_progress = .{
            .handle = progress.call,
            .progress = progress.progress,
            .total = progress.total,
            .message = if (progress.message) |message| a.dupe(u8, message) catch null else null,
        } },
        .input => |input| core_event = .{ .engine_input = .{ .handle = input.call, .requests = requestsJson(a, input.requests) } },
        .server => |server| switch (server) {
            .tools => |tools| core_event = .{ .engine_tools = .{ .key = key, .ok = tools.ok, .fresh = tools.fresh, .needs_auth = tools.needs_auth } },
            .elicit => |elicit| {
                const version = if (liveSlotOf(owner, engine_value, key)) |index| engine_value.status(index).version else null;
                var form: mcp.elicitation.Form = undefined;
                const kind = questionKind(elicit.params, &form) orelse {
                    debug_trace.logf("mcp-owner", "owner question declined reason=unreadable params key={s} slot={d} n={d}", .{ key[0..], elicit.id.slot, elicit.id.n });
                    engine_value.answerElicitation(&key, .{ .slot = elicit.id.slot, .n = elicit.id.n }, .{ .action = .cancel, .content = null }) catch |err| {
                        debug_trace.logf("mcp-owner", "owner question not declined reason={s} key={s}", .{ @errorName(err), key[0..] });
                    };
                    return;
                };
                core_event = .{ .engine_question = .{
                    .key = key,
                    .slot = elicit.id.slot,
                    .n = elicit.id.n,
                    .kind = kind,
                    .params = a.dupe(u8, elicit.params) catch {
                        debug_trace.logf("mcp-owner", "owner question dropped reason=out of memory key={s} slot={d} n={d}", .{ key[0..], elicit.id.slot, elicit.id.n });
                        return;
                    },
                    .version = if (version) |v| a.dupe(u8, v) catch null else null,
                    .required = elicit.required,
                } };
            },
            .elicitation_complete => |slot| core_event = .{ .engine_elicitation_complete = .{ .key = key, .slot = slot } },
            .elicit_withdrawn => |slot| core_event = .{ .engine_elicitation_withdrawn = .{ .key = key, .slot = slot } },
            else => {},
        },
        .stopped_idle => core_event = .{ .engine_stopped_idle = .{ .key = key } },
    }
    if (core_event) |e| {
        status_output.reset();
        core.step(state, e, &status_output);
        apply(owner, state, engine_value, scratch, status_output.effects());
    }
}

fn questionKind(params: []const u8, form: *mcp.elicitation.Form) ?core.QuestionKind {
    const request = mcp.elicitation.parse(params, form) catch return null;
    return switch (request.mode) {
        .form => .form,
        .url => .url,
    };
}

fn requestsJson(a: Allocator, requests: []const mcp.mrtr.Request) []const u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    text_utils.writeJsonCompact(requests, &out.writer) catch return "[]";
    return out.written();
}

fn readerTask(conn: *Connection) std.Io.Cancelable!void {
    defer conn.endTask();
    readerLoop(conn) catch |err| {
        if (err == error.Canceled) return error.Canceled;
        conn.owner.disconnect(conn);
    };
}

fn readerLoop(conn: *Connection) !void {
    const owner = conn.owner;
    var header: [wire.header_bytes]u8 = undefined;
    while (true) {
        try readExact(conn, &header);
        const length = wire.readLength(&header) catch return error.Malformed;
        const payload = owner.gpa.alloc(u8, length) catch return error.OutOfMemory;
        defer owner.gpa.free(payload);
        try readExact(conn, payload);
        var arena = std.heap.ArenaAllocator.init(owner.gpa);
        defer arena.deinit();
        const message = wire.decode(arena.allocator(), payload) catch return error.Malformed;
        switch (message) {
            .client => |client| switch (client) {
                .hello => owner.push(.{ .core = .{ .hello = conn.id } }),
                .register => |register| {
                    const owned = ownConfig(owner.gpa, register.config) catch {
                        debug_trace.logf("mcp-owner", "owner registration dropped reason=out of memory client={d}", .{@backingInt(conn.id)});
                        return error.OutOfMemory;
                    };
                    owner.push(.{ .register = .{
                        .registered = .{ .client = conn.id, .key = register.key, .ask_form = register.ask_form, .ask_url = register.ask_url },
                        .config = owned,
                    } });
                },
                .need => |need| owner.push(.{ .core = .{ .need = .{ .client = conn.id, .key = need.key } } }),
                .unregister => |left| owner.push(.{ .core = .{ .unregister = .{ .client = conn.id, .key = left.key } } }),
                .call => |call| {
                    const tool = owner.gpa.dupe(u8, call.tool) catch return error.OutOfMemory;
                    const arguments = if (call.arguments) |args| owner.gpa.dupe(u8, args) catch {
                        owner.gpa.free(tool);
                        return error.OutOfMemory;
                    } else null;
                    owner.push(.{ .call = .{ .client = conn.id, .id = call.id, .key = call.key, .tool = tool, .arguments = arguments } });
                },
                .cancel => |cancel| owner.push(.{ .core = .{ .cancel = .{ .client = conn.id, .id = cancel.id } } }),
                .respond => |respond| {
                    const values = owner.gpa.dupe(u8, respond.values) catch return error.OutOfMemory;
                    owner.push(.{ .respond = .{ .client = conn.id, .id = respond.id, .values = values } });
                },
                .answer => |answer| {
                    const content = if (answer.content) |text| owner.gpa.dupe(u8, text) catch return error.OutOfMemory else null;
                    owner.push(.{ .answer = .{ .client = conn.id, .key = answer.key, .slot = answer.slot, .n = answer.n, .action = answer.action, .content = content } });
                },
                .bye => {
                    owner.push(.{ .core = .{ .bye = conn.id } });
                    return error.Left;
                },
            },
            .owner => return error.WrongDirection,
        }
    }
}

fn writerTask(conn: *Connection) std.Io.Cancelable!void {
    defer conn.endTask();
    const owner = conn.owner;
    const io = owner.io;
    var buffer: [4096]u8 = undefined;
    while (true) {
        conn.mutex.lockUncancelable(io);
        while (conn.queue.items.len == 0 and !conn.closed) {
            conn.changed.wait(io, &conn.mutex) catch |err| {
                conn.mutex.unlock(io);
                return err;
            };
        }
        if (conn.queue.items.len == 0 and conn.closed) {
            conn.mutex.unlock(io);
            return;
        }
        const frame = conn.queue.orderedRemove(0);
        conn.queued_bytes -= frame.len;
        conn.mutex.unlock(io);
        defer owner.gpa.free(frame);
        var writer = conn.stream.writer(io, &buffer);
        writer.interface.writeAll(frame) catch {
            const cause = writer.err orelse error.WriteFailed;
            if (cause == error.Canceled) return error.Canceled;
            debug_trace.logf("mcp-owner", "owner write failed client={d} err={s}", .{ @backingInt(conn.id), @errorName(cause) });
            owner.disconnect(conn);
            return;
        };
        writer.interface.flush() catch {
            const cause = writer.err orelse error.WriteFailed;
            if (cause == error.Canceled) return error.Canceled;
            debug_trace.logf("mcp-owner", "owner write failed client={d} err={s}", .{ @backingInt(conn.id), @errorName(cause) });
            owner.disconnect(conn);
            return;
        };
    }
}

fn readExact(conn: *Connection, buffer: []u8) !void {
    const io = conn.owner.io;
    var read: usize = 0;
    while (read < buffer.len) {
        var data = [_][]u8{buffer[read..]};
        const result = try conn.stream.readWithControl(io, &data, &.{});
        if (result.data_len == 0) return error.Closed;
        read += result.data_len;
    }
}

const testing = std.testing;
const testing_pid = @import("../shared/testing_pid.zig");
const fake_server = @import("fake_server.zig");

const test_key: core.Key = "00112233445566778899aabbccddeeff".*;
pub const test_client_version = "0.0.0-test";

fn socketPath(alloc: Allocator, home: []const u8) ![]u8 {
    return std.Io.Dir.path.join(alloc, &.{ home, run_dir_name, socket_name });
}

fn serveThread(io: std.Io, gpa: Allocator, home: []const u8, stop: *std.atomic.Value(bool)) void {
    serve(io, gpa, home, stop, test_client_version) catch |err| {
        debug_trace.logf("mcp-owner", "test owner ended err={s}", .{@errorName(err)});
    };
}

const TestClient = struct {
    stream: std.Io.net.Stream,
    closed: bool = false,
    next: u32 = 1,

    fn connect(path: []const u8) !TestClient {
        const address = try std.Io.net.UnixAddress.init(path);
        return .{ .stream = try address.connect(testing.io) };
    }

    fn send(c: *TestClient, message: wire.ClientMessage) !void {
        const frame = try wire.encode(testing.allocator, message);
        defer testing.allocator.free(frame);
        try writeAllFd(c.stream.socket.handle, frame);
    }

    fn receive(c: *TestClient, arena: Allocator, timeout_ms: i64) !wire.Message {
        const deadline = std.Io.Clock.awake.now(testing.io).toMilliseconds() + timeout_ms;
        while (true) {
            const left = deadline - std.Io.Clock.awake.now(testing.io).toMilliseconds();
            if (left <= 0) return error.Timeout;
            var fds = [_]std.posix.pollfd{.{ .fd = c.stream.socket.handle, .events = std.posix.POLL.IN, .revents = 0 }};
            const ready = try std.posix.poll(&fds, @intCast(@min(left, 50)));
            if (ready == 0) continue;
            break;
        }
        var header: [wire.header_bytes]u8 = undefined;
        try readExactFd(c.stream.socket.handle, &header);
        const length = try wire.readLength(&header);
        const payload = try arena.alloc(u8, length);
        try readExactFd(c.stream.socket.handle, payload);
        return try wire.decode(arena, payload);
    }

    fn called(c: *TestClient, arena: Allocator, id: u32, timeout_ms: i64) !wire.OwnerMessage {
        const deadline = std.Io.Clock.awake.now(testing.io).toMilliseconds() + timeout_ms;
        while (true) {
            const left = deadline - std.Io.Clock.awake.now(testing.io).toMilliseconds();
            if (left <= 0) return error.Timeout;
            const message = c.receive(arena, left) catch |err| return err;
            switch (message) {
                .owner => |owner| switch (owner) {
                    .called => |call| if (call.id == id) return owner,
                    .welcome => continue,
                    else => {},
                },
                .client => return error.UnexpectedMessage,
            }
        }
    }

    fn close(c: *TestClient) void {
        if (c.closed) return;
        c.closed = true;
        c.stream.close(testing.io);
    }
};

fn readExactFd(fd: std.posix.socket_t, buffer: []u8) !void {
    var read: usize = 0;
    while (read < buffer.len) {
        const n = std.posix.read(fd, buffer[read..]) catch |err| switch (err) {
            error.WouldBlock => continue,
            else => return err,
        };
        if (n == 0) return error.Closed;
        read += n;
    }
}

fn writeAllFd(fd: std.posix.socket_t, bytes: []const u8) !void {
    var written: usize = 0;
    while (written < bytes.len) {
        const rc = std.c.write(fd, bytes[written..].ptr, bytes.len - written);
        if (rc < 0) {
            const errno = std.posix.errno(rc);
            if (errno == .INTR or errno == .AGAIN) continue;
            return error.WriteFailed;
        }
        if (rc == 0) return error.Closed;
        written += @intCast(rc);
    }
}

var home_count = std.atomic.Value(u32).init(0);

var socket_count = std.atomic.Value(u32).init(0);

fn testSocketPair(tag: []const u8) !struct { server: std.Io.net.Stream, peer: std.Io.net.Stream } {
    const io = testing.io;
    const n = socket_count.fetchAdd(1, .monotonic);
    var buffer: [129]u8 = undefined;
    const path = try fmt_rt.bufPrint(buffer[0..128], "/tmp/fx-owner-{s}-{d}-{d}.sock", .{ tag, std.c.getpid(), n });
    buffer[path.len] = 0;
    const path_z = buffer[0..path.len :0];
    std.Io.Dir.cwd().deleteFile(io, path) catch {};
    defer std.Io.Dir.cwd().deleteFile(io, path) catch {};
    var address = try std.Io.net.UnixAddress.init(path_z);
    var listener = try address.listen(io, .{});
    defer listener.deinit(io);
    const peer = try address.connect(io);
    const server = listener.accept(io) catch |err| {
        peer.close(io);
        return err;
    };
    return .{ .server = server, .peer = peer };
}

fn shortHome(alloc: Allocator) ![]u8 {
    const n = home_count.fetchAdd(1, .monotonic);
    const path = try fmt_rt.allocPrint(alloc, "/tmp/fx-owner-test-{d}-{d}", .{ std.c.getpid(), n });
    std.Io.Dir.cwd().deleteTree(testing.io, path) catch {};
    try std.Io.Dir.cwd().createDir(testing.io, path, .fromMode(0o700));
    return path;
}

fn removeHome(alloc: Allocator, path: []u8) void {
    std.Io.Dir.cwd().deleteTree(testing.io, path) catch {};
    alloc.free(path);
}

fn waitForSocket(path: []const u8) !void {
    const deadline = std.Io.Clock.awake.now(testing.io).toMilliseconds() + 5_000;
    while (std.Io.Clock.awake.now(testing.io).toMilliseconds() < deadline) {
        const address = std.Io.net.UnixAddress.init(path) catch |err| return err;
        if (address.connect(testing.io)) |stream| {
            stream.close(testing.io);
            return;
        } else |_| {
            testing.io.sleep(.fromMilliseconds(20), .awake) catch {};
        }
    }
    return error.SocketNeverAppeared;
}

fn pidFromAnswer(answer: []const u8) !std.posix.pid_t {
    const at = std.mem.find(u8, answer, "pid=") orelse return error.NoPid;
    const digits = answer[at + 4 ..];
    const end = std.mem.findNone(u8, digits, "0123456789") orelse digits.len;
    return testing_pid.parse(digits[0..end]);
}

fn running(pid: std.posix.pid_t) !bool {
    std.posix.kill(try testing_pid.check(pid), @fromBackingInt(@intCast(0))) catch |err| switch (err) {
        error.ProcessNotFound => return false,
        else => return err,
    };
    return true;
}

test "a pid a fake server reports must name one process before a test probes it" {
    try testing.expectEqual(@as(std.posix.pid_t, 4242), try pidFromAnswer("pid=4242 ok"));
    try testing.expectError(error.NotOneProcess, pidFromAnswer("pid=1"));
    try testing.expectError(error.NotOneProcess, pidFromAnswer("pid=0 ok"));
    try testing.expectError(error.NotOneProcess, pidFromAnswer("pid="));
}

test "running refuses a pid that names no one process before it probes" {
    try testing.expectError(error.NotOneProcess, running(1));
    try testing.expectError(error.NotOneProcess, running(0));
    try testing.expectError(error.NotOneProcess, running(-1));
}

fn registerFor(c: *TestClient, server: []const u8) !void {
    try c.send(.{ .hello = .{ .pid = 1 } });
    try c.send(.{ .register = .{
        .key = test_key,
        .config = .{ .argv = &.{server}, .timeouts = .{ .start_ms = 15_000 } },
        .ask_form = true,
        .ask_url = true,
    } });
}

test "cancelling a connection's reader ends it without closing the socket" {
    const io = testing.io;
    const path = "/tmp/fx-owner-cancel-test.sock";
    std.Io.Dir.cwd().deleteFile(io, path) catch {};
    defer std.Io.Dir.cwd().deleteFile(io, path) catch {};
    var address = try std.Io.net.UnixAddress.init(path);
    var listener = try address.listen(io, .{});
    defer listener.deinit(io);
    const peer = try address.connect(io);
    defer peer.close(io);
    const stream = try listener.accept(io);
    var closed = false;
    defer if (!closed) stream.close(io);

    const Attempt = struct {
        err: ?anyerror = null,
        in_read: std.atomic.Value(bool) = .init(false),

        fn run(s: std.Io.net.Stream, attempt: *@This()) void {
            var buffer: [64]u8 = undefined;
            var data = [_][]u8{buffer[0..]};
            attempt.in_read.store(true, .release);
            _ = s.readWithControl(testing.io, &data, &.{}) catch |err| {
                attempt.err = err;
                return;
            };
        }
    };
    var attempt: Attempt = .{};
    var task = try io.concurrent(Attempt.run, .{ stream, &attempt });
    errdefer task.cancel(io);
    const deadline = std.Io.Clock.awake.now(io).toMilliseconds() + 5_000;
    while (!attempt.in_read.load(.acquire)) {
        if (std.Io.Clock.awake.now(io).toMilliseconds() > deadline) return error.ReaderNeverStarted;
        try io.sleep(.fromMilliseconds(5), .awake);
    }
    try io.sleep(.fromMilliseconds(100), .awake);
    const started = std.Io.Clock.awake.now(io).toMilliseconds();
    task.cancel(io);
    try testing.expect(std.Io.Clock.awake.now(io).toMilliseconds() - started < 2_000);
    try testing.expect(attempt.err != null and attempt.err.? == error.Canceled);
    try testing.expect(std.c.write(peer.socket.handle, "hi".ptr, 2) == 2);
    var buffer: [8]u8 = undefined;
    var data = [_][]u8{buffer[0..]};
    const result = try stream.readWithControl(io, &data, &.{});
    try testing.expectEqualStrings("hi", buffer[0..result.data_len]);
    closed = true;
    stream.close(io);
}

test "an owner takes 300 connections in turn and still serves a new one" {
    const alloc = testing.allocator;
    const home = try shortHome(alloc);
    defer removeHome(alloc, home);
    var fixture: fake_server.Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const reap_timeout_ms: i64 = 5_000;
    const ListeningSignal = struct {
        var mutex: std.Io.Mutex = .init;
        var cond: std.Io.Condition = .init;
        var ready: bool = false;

        fn onListening(io: std.Io) void {
            mutex.lockUncancelable(io);
            ready = true;
            cond.broadcast(io);
            mutex.unlock(io);
        }
    };
    const ReapSignal = struct {
        var mutex: std.Io.Mutex = .init;
        var cond: std.Io.Condition = .init;
        var reaped_total: usize = 0;

        fn onReaped(io: std.Io, reaped: usize) void {
            mutex.lockUncancelable(io);
            reaped_total += reaped;
            cond.broadcast(io);
            mutex.unlock(io);
        }
    };
    ListeningSignal.mutex.lockUncancelable(testing.io);
    ListeningSignal.ready = false;
    ListeningSignal.mutex.unlock(testing.io);
    ReapSignal.mutex.lockUncancelable(testing.io);
    ReapSignal.reaped_total = 0;
    ReapSignal.mutex.unlock(testing.io);
    owner_test_controls.on_listening_hook = ListeningSignal.onListening;
    owner_test_controls.on_connections_reaped = ReapSignal.onReaped;
    owner_test_controls.poll_ms_override = 1;
    defer {
        owner_test_controls.on_listening_hook = null;
        owner_test_controls.on_connections_reaped = null;
        owner_test_controls.poll_ms_override = null;
    }

    var stop = std.atomic.Value(bool).init(false);
    const thread = try std.Thread.spawn(.{}, serveThread, .{ testing.io, alloc, home, &stop });
    var joined = false;
    defer if (!joined) {
        stop.store(true, .release);
        thread.join();
    };
    const path = try socketPath(alloc, home);
    defer alloc.free(path);
    const listen_deadline = std.Io.Clock.awake.now(testing.io).toMilliseconds() + reap_timeout_ms;
    ListeningSignal.mutex.lockUncancelable(testing.io);
    while (!ListeningSignal.ready) {
        const now_ms = std.Io.Clock.awake.now(testing.io).toMilliseconds();
        if (now_ms >= listen_deadline) {
            ListeningSignal.mutex.unlock(testing.io);
            return error.SocketNeverAppeared;
        }
        ListeningSignal.cond.waitTimeout(testing.io, &ListeningSignal.mutex, .{ .duration = .{
            .raw = .fromMilliseconds(listen_deadline - now_ms),
            .clock = .awake,
        } }) catch |err| switch (err) {
            error.Timeout => {
                ListeningSignal.mutex.unlock(testing.io);
                return error.SocketNeverAppeared;
            },
            error.Canceled => {
                ListeningSignal.mutex.unlock(testing.io);
                return err;
            },
        };
    }
    ListeningSignal.mutex.unlock(testing.io);

    ReapSignal.mutex.lockUncancelable(testing.io);
    const reaped_before_loop = ReapSignal.reaped_total;
    ReapSignal.mutex.unlock(testing.io);
    try testing.expectEqual(@as(usize, 0), reaped_before_loop);

    for (0..300) |i| {
        var client = try TestClient.connect(path);
        defer client.close();
        try registerFor(&client, fixture.server);
        try client.send(.bye);
        const expected = i + 1;
        const reap_deadline = std.Io.Clock.awake.now(testing.io).toMilliseconds() + reap_timeout_ms;
        ReapSignal.mutex.lockUncancelable(testing.io);
        defer ReapSignal.mutex.unlock(testing.io);
        while (ReapSignal.reaped_total < expected) {
            const now_ms = std.Io.Clock.awake.now(testing.io).toMilliseconds();
            if (now_ms >= reap_deadline) return error.ConnectionNeverReaped;
            ReapSignal.cond.waitTimeout(testing.io, &ReapSignal.mutex, .{ .duration = .{
                .raw = .fromMilliseconds(reap_deadline - now_ms),
                .clock = .awake,
            } }) catch |err| switch (err) {
                error.Timeout => return error.ConnectionNeverReaped,
                error.Canceled => return err,
            };
        }
    }

    ReapSignal.mutex.lockUncancelable(testing.io);
    const reaped_after_loop = ReapSignal.reaped_total;
    ReapSignal.mutex.unlock(testing.io);
    try testing.expectEqual(@as(usize, 300), reaped_after_loop);

    var client = try TestClient.connect(path);
    defer client.close();
    try registerFor(&client, fixture.server);
    var arena: std.heap.ArenaAllocator = .init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    try client.send(.{ .call = .{ .key = test_key, .id = 1, .tool = "echo", .arguments = "{\"text\":\"pid\"}" } });
    const called = try client.called(a, 1, 10_000);
    try testing.expectEqual(engine.Outcome.result, called.called.outcome);

    client.close();
    stop.store(true, .release);
    thread.join();
    joined = true;
}

test "reapConnections with nothing to reap does not invoke on_connections_reaped" {
    const alloc = testing.allocator;
    const Counter = struct {
        var calls: usize = 0;

        fn onReaped(_: std.Io, _: usize) void {
            calls += 1;
        }
    };
    Counter.calls = 0;
    owner_test_controls.on_connections_reaped = Counter.onReaped;
    defer owner_test_controls.on_connections_reaped = null;

    var stop = std.atomic.Value(bool).init(false);
    var owner: Owner = .{ .io = testing.io, .gpa = alloc, .stop = &stop, .client_version = test_client_version };
    defer owner.deinit();
    owner.reapConnections();
    try testing.expectEqual(@as(usize, 0), Counter.calls);
}

test "the event list's cap drops the frame and still takes the connection's leave" {
    const alloc = testing.allocator;
    var stop = std.atomic.Value(bool).init(false);
    var owner: Owner = .{ .io = testing.io, .gpa = alloc, .stop = &stop, .client_version = test_client_version };
    defer owner.deinit();
    const pair = try testSocketPair("cap");
    defer pair.peer.close(testing.io);
    const conn = try alloc.create(Connection);
    conn.* = .{ .owner = &owner, .id = @fromBackingInt(1), .stream = pair.server };
    owner.connections[0] = conn;

    for (0..max_pending_events) |_| owner.push(.{ .core = .{ .hello = conn.id } });
    try testing.expectEqual(max_pending_events, owner.events.items.len);
    try testing.expect(!conn.gone);
    owner.push(.{ .core = .{ .hello = conn.id } });
    try testing.expect(conn.gone and conn.closed);
    try testing.expectEqual(max_pending_events + 1, owner.events.items.len);
    try testing.expectEqual(conn.id, switch (owner.events.items[max_pending_events]) {
        .core => |e| switch (e) {
            .gone => |id| id,
            else => return error.NotALeave,
        },
        else => return error.NotALeave,
    });
    owner.push(.{ .core = .{ .gone = conn.id } });
    try testing.expectEqual(max_pending_events + 1, owner.events.items.len);

    owner.markLeft(conn.id);
    conn.running.store(0, .release);
    owner.reapConnections();
    try testing.expect(owner.connections[0] == null);
}

test "a connection whose reader cannot start is reaped, not freed under the table" {
    const alloc = testing.allocator;
    var stop = std.atomic.Value(bool).init(false);
    var owner: Owner = .{ .io = testing.io, .gpa = alloc, .stop = &stop, .client_version = test_client_version };
    owner.fail_task_start = .reader;
    defer owner.deinit();
    const pair = try testSocketPair("no-reader");
    defer pair.peer.close(testing.io);

    try owner.addConnection(pair.server);
    const conn = owner.connections[0] orelse return error.ConnectionGone;
    try testing.expect(conn.gone and conn.closed);
    try testing.expectEqual(@as(u8, 0), conn.running.load(.acquire));
    owner.markLeft(conn.id);
    owner.reapConnections();
    try testing.expect(owner.connections[0] == null);
}

test "a connection whose writer cannot start ends its reader and is reaped" {
    const alloc = testing.allocator;
    var stop = std.atomic.Value(bool).init(false);
    var owner: Owner = .{ .io = testing.io, .gpa = alloc, .stop = &stop, .client_version = test_client_version };
    owner.fail_task_start = .writer;
    defer owner.deinit();
    const pair = try testSocketPair("no-writer");
    defer pair.peer.close(testing.io);

    try owner.addConnection(pair.server);
    const conn = owner.connections[0] orelse return error.ConnectionGone;
    try testing.expect(conn.gone and conn.closed);
    try testing.expect(conn.cancelled);
    try testing.expectEqual(@as(u8, 0), conn.running.load(.acquire));
    owner.markLeft(conn.id);
    owner.reapConnections();
    try testing.expect(owner.connections[0] == null);
}

test "a client the owner disconnects is ended, reaped, and its id used again" {
    const alloc = testing.allocator;
    var stop = std.atomic.Value(bool).init(false);
    var owner: Owner = .{ .io = testing.io, .gpa = alloc, .stop = &stop, .client_version = test_client_version };
    defer owner.deinit();
    const first = try testSocketPair("owner-drop-1");
    defer first.peer.close(testing.io);
    try owner.addConnection(first.server);
    const conn = owner.connections[0] orelse return error.ConnectionGone;

    for (0..max_pending_events) |_| owner.push(.{ .core = .{ .hello = conn.id } });
    owner.push(.{ .core = .{ .hello = conn.id } });
    try testing.expect(conn.gone and conn.closed);

    owner.markLeft(conn.id);
    const deadline = std.Io.Clock.awake.now(testing.io).toMilliseconds() + 5_000;
    while (conn.running.load(.acquire) != 0) {
        if (std.Io.Clock.awake.now(testing.io).toMilliseconds() > deadline) return error.TasksNeverEnded;
        try testing.io.sleep(.fromMilliseconds(10), .awake);
    }
    owner.reapConnections();
    try testing.expect(owner.connections[0] == null);
    var buffer: [64]u8 = undefined;
    const eof_deadline = std.Io.Clock.awake.now(testing.io).toMilliseconds() + 5_000;
    while (true) {
        var data = [_][]u8{buffer[0..]};
        const read = try first.peer.readWithControl(testing.io, &data, &.{});
        if (read.data_len == 0) break;
        if (std.Io.Clock.awake.now(testing.io).toMilliseconds() > eof_deadline) return error.NoEof;
    }

    const second = try testSocketPair("owner-drop-2");
    defer second.peer.close(testing.io);
    try owner.addConnection(second.server);
    const next = owner.connections[0] orelse return error.ConnectionGone;
    try testing.expectEqual(@as(usize, 1), @backingInt(next.id));
    owner.markLeft(next.id);
    owner.reapConnections();
    try testing.expect(owner.connections[0] == null);
}

test "a registration the route table refuses stores no config, so the map stays at the key limit" {
    const alloc = testing.allocator;
    var stop = std.atomic.Value(bool).init(false);
    var owner: Owner = .{ .io = testing.io, .gpa = alloc, .stop = &stop, .client_version = test_client_version };
    defer owner.deinit();
    const id: core.ClientId = @fromBackingInt(1);
    var state: core.State = .{};
    var hello: core.Output = .{};
    core.step(&state, .{ .hello = id }, &hello);
    for (0..core.max_keys_per_client + 2) |n| {
        var key: core.Key = undefined;
        @memcpy(&key, &test_key);
        std.mem.writeInt(u32, key[28..32], @intCast(n), .big);
        var event: ShellEvent = .{ .register = .{
            .registered = .{ .client = id, .key = key, .ask_form = true, .ask_url = true },
            .config = try ownConfig(alloc, .{ .argv = &.{"server"} }),
        } };
        var output: core.Output = .{};
        core.step(&state, event.event(), &output);
        if (event.acceptedConfig(output.effects())) |config| storeConfig(&owner, key, config.take());
        event.deinit(alloc);
    }
    try testing.expectEqual(@as(usize, core.max_keys_per_client), owner.configs.count());
}

test "an event still queued when the owner stops is freed with its strings" {
    const alloc = testing.allocator;
    var stop = std.atomic.Value(bool).init(false);
    var owner: Owner = .{ .io = testing.io, .gpa = alloc, .stop = &stop, .client_version = test_client_version };
    const tool = try alloc.dupe(u8, "echo");
    const arguments = try alloc.dupe(u8, "{}");
    owner.push(.{ .call = .{ .client = @fromBackingInt(1), .id = 1, .key = test_key, .tool = tool, .arguments = arguments } });
    owner.deinit();
}

test "a question's kind comes from its JSON mode, not from its text" {
    var form: mcp.elicitation.Form = undefined;
    const schema = "\"requestedSchema\":{\"type\":\"object\",\"properties\":{\"name\":{\"type\":\"string\"}}}";
    try testing.expectEqual(core.QuestionKind.url, questionKind("{\"mode\":\"url\",\"message\":\"m\",\"url\":\"https://x.example/\"}", &form).?);
    try testing.expectEqual(core.QuestionKind.url, questionKind("{\"mode\": \"url\", \"message\": \"m\", \"url\": \"https://x.example/\"}", &form).?);
    try testing.expectEqual(core.QuestionKind.form, questionKind("{\"mode\":\"form\",\"message\":\"Type \\\"mode\\\":\\\"url\\\" to continue\"," ++ schema ++ "}", &form).?);
    try testing.expectEqual(core.QuestionKind.form, questionKind("{\"message\":\"m\"," ++ schema ++ "}", &form).?);
    try testing.expectEqual(@as(?core.QuestionKind, null), questionKind("not json", &form));
    try testing.expectEqual(@as(?core.QuestionKind, null), questionKind("{\"mode\":\"popup\",\"message\":\"m\"}", &form));
}

fn testKey(n: usize) core.Key {
    var key = test_key;
    const digits = "0123456789abcdef";
    for (0..8) |i| key[24 + i] = digits[(n >> @intCast((7 - i) * 4)) & 0xf];
    return key;
}

test "every key a session leaves is free for the next one, past the slot limit" {
    const alloc = testing.allocator;
    const home = try shortHome(alloc);
    defer removeHome(alloc, home);
    var fixture: fake_server.Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var stop = std.atomic.Value(bool).init(false);
    var held = std.atomic.Value(usize).init(std.math.maxInt(usize));
    owner_test_controls.held_configs = &held;
    defer owner_test_controls.held_configs = null;
    const thread = try std.Thread.spawn(.{}, serveThread, .{ testing.io, alloc, home, &stop });
    defer {
        stop.store(true, .release);
        thread.join();
    }
    const path = try socketPath(alloc, home);
    defer alloc.free(path);
    try waitForSocket(path);

    var client = try TestClient.connect(path);
    defer client.close();
    try client.send(.{ .hello = .{ .pid = 1 } });
    const count = core.max_keys + 44;
    for (0..count - 1) |n| {
        const key = testKey(n);
        const argv = [_][]const u8{"true"};
        try client.send(.{ .register = .{ .key = key, .config = .{ .argv = &argv }, .ask_form = true, .ask_url = true } });
        try client.send(.{ .unregister = .{ .key = key } });
    }
    const drained = std.Io.Clock.awake.now(testing.io).toMilliseconds() + 10_000;
    while (held.load(.acquire) != 0) {
        if (std.Io.Clock.awake.now(testing.io).toMilliseconds() > drained) return error.ConfigsNeverLeft;
        testing.io.sleep(.fromMilliseconds(10), .awake) catch {};
    }
    const last = testKey(count - 1);
    const argv = [_][]const u8{"true"};
    try client.send(.{ .register = .{ .key = last, .config = .{ .argv = &argv }, .ask_form = true, .ask_url = true } });
    try client.send(.{ .need = .{ .key = last } });
    var arena: std.heap.ArenaAllocator = .init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    var seen = false;
    for (0..200) |_| {
        const message = client.receive(a, 100) catch continue;
        const said = switch (message) {
            .owner => |owner_message| owner_message,
            .client => continue,
        };
        const key = switch (said) {
            .phase => |m| m.key,
            .status => |m| m.key,
            .refused => |m| m.key orelse continue,
            else => continue,
        };
        if (!std.mem.eql(u8, &key, &last)) continue;
        try testing.expect(said != .refused);
        seen = true;
        break;
    }
    try testing.expect(seen);
    const grew = std.Io.Clock.awake.now(testing.io).toMilliseconds() + 10_000;
    while (held.load(.acquire) != 1) {
        if (std.Io.Clock.awake.now(testing.io).toMilliseconds() > grew) return error.NewConfigNotHeld;
        testing.io.sleep(.fromMilliseconds(10), .awake) catch {};
    }
}

test "a key's config goes when its last client leaves, and its engine slot stays" {
    const alloc = testing.allocator;
    var stop = std.atomic.Value(bool).init(false);
    var owner: Owner = .{ .io = testing.io, .gpa = alloc, .stop = &stop, .client_version = test_client_version };
    defer owner.deinit();
    storeConfig(&owner, test_key, try ownConfig(alloc, .{ .argv = &.{"server"} }));
    try testing.expectEqual(@as(usize, 1), owner.configs.count());
    forgetConfig(&owner, test_key);
    try testing.expectEqual(@as(usize, 0), owner.configs.count());
    forgetConfig(&owner, test_key);
    try testing.expectEqual(@as(usize, 0), owner.configs.count());
}

test "two clients registered for one key share one server process" {
    const alloc = testing.allocator;
    const home = try shortHome(alloc);
    defer removeHome(alloc, home);
    var fixture: fake_server.Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var stop = std.atomic.Value(bool).init(false);
    const thread = try std.Thread.spawn(.{}, serveThread, .{ testing.io, alloc, home, &stop });
    var joined = false;
    defer if (!joined) {
        stop.store(true, .release);
        thread.join();
    };
    const path = try socketPath(alloc, home);
    defer alloc.free(path);
    try waitForSocket(path);

    var first = try TestClient.connect(path);
    defer first.close();
    var second = try TestClient.connect(path);
    defer second.close();
    try registerFor(&first, fixture.server);
    try registerFor(&second, fixture.server);
    var arena: std.heap.ArenaAllocator = .init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    testing.io.sleep(.fromMilliseconds(100), .awake) catch {};
    try first.send(.{ .call = .{ .key = test_key, .id = first.next, .tool = "echo", .arguments = "{\"text\":\"pid\"}" } });
    const one = try first.called(a, first.next, 10_000);
    try second.send(.{ .call = .{ .key = test_key, .id = 1, .tool = "echo", .arguments = "{\"text\":\"pid\"}" } });
    const two = try second.called(a, 1, 10_000);
    const first_pid = try pidFromAnswer(one.called.answer.?);
    const second_pid = try pidFromAnswer(two.called.answer.?);
    try testing.expectEqual(first_pid, second_pid);

    first.close();
    second.close();
    stop.store(true, .release);
    thread.join();
    joined = true;
}

test "a client's 33rd key is refused for that key, and the connection keeps the rest" {
    const alloc = testing.allocator;
    const home = try shortHome(alloc);
    defer removeHome(alloc, home);
    var fixture: fake_server.Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var stop = std.atomic.Value(bool).init(false);
    const thread = try std.Thread.spawn(.{}, serveThread, .{ testing.io, alloc, home, &stop });
    defer {
        stop.store(true, .release);
        thread.join();
    }
    const path = try socketPath(alloc, home);
    defer alloc.free(path);
    try waitForSocket(path);

    var client = try TestClient.connect(path);
    defer client.close();
    try client.send(.{ .hello = .{ .pid = 1 } });

    const hex = "0123456789abcdef";
    var keys: [core.max_keys_per_client]core.Key = undefined;
    var buffer: [40]u8 = undefined;
    for (&keys, 0..) |*key, i| {
        key.* = "00000000000000000000000000000000".*;
        key.*[30] = hex[i / 16];
        key.*[31] = hex[i % 16];
        const server = if (i == 0) fixture.server else try std.mem.print(&buffer, "/nonexistent/server-{d}", .{i});
        try client.send(.{ .register = .{
            .key = key.*,
            .config = .{ .argv = &.{server}, .timeouts = .{ .start_ms = 15_000 } },
            .ask_form = false,
            .ask_url = false,
        } });
    }
    const extra: core.Key = "ffffffffffffffffffffffffffffffff".*;
    try client.send(.{ .register = .{
        .key = extra,
        .config = .{ .argv = &.{"/nonexistent/server-extra"}, .timeouts = .{ .start_ms = 15_000 } },
        .ask_form = false,
        .ask_url = false,
    } });

    var arena: std.heap.ArenaAllocator = .init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    var refused = false;
    const refusal_deadline = std.Io.Clock.awake.now(testing.io).toMilliseconds() + 15_000;
    refusal: while (std.Io.Clock.awake.now(testing.io).toMilliseconds() < refusal_deadline) {
        const message = client.receive(a, 1_000) catch |err| switch (err) {
            error.Timeout => continue,
            else => return err,
        };
        switch (message) {
            .owner => |owner| switch (owner) {
                .refused => |said| {
                    try testing.expectEqual(wire.Refused.too_many_keys, said.reason);
                    try testing.expectEqual(extra, said.key.?);
                    refused = true;
                    break :refusal;
                },
                else => {},
            },
            .client => return error.UnexpectedMessage,
        }
    }
    try testing.expect(refused);

    try client.send(.{ .need = .{ .key = keys[0] } });
    var answered = false;
    const served_deadline = std.Io.Clock.awake.now(testing.io).toMilliseconds() + 20_000;
    served: while (std.Io.Clock.awake.now(testing.io).toMilliseconds() < served_deadline) {
        const message = client.receive(a, 1_000) catch |err| switch (err) {
            error.Timeout => continue,
            else => return err,
        };
        switch (message) {
            .owner => |owner| switch (owner) {
                .tools => |page| if (std.mem.eql(u8, &page.key, &keys[0])) {
                    try testing.expect(page.ok);
                    answered = true;
                    break :served;
                },
                else => {},
            },
            .client => return error.UnexpectedMessage,
        }
    }
    try testing.expect(answered);
}

test "a client that leaves during a slow call does not end the other client's call" {
    const alloc = testing.allocator;
    const home = try shortHome(alloc);
    defer removeHome(alloc, home);
    var fixture: fake_server.Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var stop = std.atomic.Value(bool).init(false);
    const thread = try std.Thread.spawn(.{}, serveThread, .{ testing.io, alloc, home, &stop });
    var joined = false;
    defer if (!joined) {
        stop.store(true, .release);
        thread.join();
    };
    const path = try socketPath(alloc, home);
    defer alloc.free(path);
    try waitForSocket(path);

    var caller = try TestClient.connect(path);
    defer caller.close();
    var leaving = try TestClient.connect(path);
    try registerFor(&caller, fixture.server);
    try registerFor(&leaving, fixture.server);
    testing.io.sleep(.fromMilliseconds(100), .awake) catch {};
    try caller.send(.{ .call = .{ .key = test_key, .id = 1, .tool = "echo", .arguments = "{\"text\":\"slow\"}" } });
    testing.io.sleep(.fromMilliseconds(200), .awake) catch {};
    leaving.close();
    var arena: std.heap.ArenaAllocator = .init(alloc);
    defer arena.deinit();
    _ = caller.called(arena.allocator(), 1, 400) catch |err| switch (err) {
        error.Timeout => {},
        else => return err,
    };
    try caller.send(.{ .cancel = .{ .id = 1 } });
    const ended = try caller.called(arena.allocator(), 1, 5_000);
    try testing.expectEqual(engine.Outcome.cancelled, ended.called.outcome);

    caller.close();
    stop.store(true, .release);
    thread.join();
    joined = true;
}

test "a server stops when its last client leaves, and the owner returns" {
    const alloc = testing.allocator;
    const home = try shortHome(alloc);
    defer removeHome(alloc, home);
    var fixture: fake_server.Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var stop = std.atomic.Value(bool).init(false);
    const thread = try std.Thread.spawn(.{}, serveThread, .{ testing.io, alloc, home, &stop });
    const path = try socketPath(alloc, home);
    defer alloc.free(path);
    try waitForSocket(path);

    var client = try TestClient.connect(path);
    try registerFor(&client, fixture.server);
    var arena: std.heap.ArenaAllocator = .init(alloc);
    defer arena.deinit();
    try client.send(.{ .call = .{ .key = test_key, .id = 1, .tool = "echo", .arguments = "{\"text\":\"pid\"}" } });
    const called = try client.called(arena.allocator(), 1, 10_000);
    const pid = try pidFromAnswer(called.called.answer.?);

    try client.send(.bye);
    client.close();
    const deadline = std.Io.Clock.awake.now(testing.io).toMilliseconds() + 5_000;
    while (try running(pid)) {
        if (std.Io.Clock.awake.now(testing.io).toMilliseconds() > deadline) return error.ServerStillRunning;
        testing.io.sleep(.fromMilliseconds(20), .awake) catch {};
    }
    const before = std.Io.Clock.awake.now(testing.io).toMilliseconds();
    thread.join();
    try testing.expect(std.Io.Clock.awake.now(testing.io).toMilliseconds() - before <= 2_000);
}

test "a second owner on one fx home returns at once with the lock busy" {
    const alloc = testing.allocator;
    const home = try shortHome(alloc);
    defer removeHome(alloc, home);
    var stop = std.atomic.Value(bool).init(false);
    const thread = try std.Thread.spawn(.{}, serveThread, .{ testing.io, alloc, home, &stop });
    var joined = false;
    defer if (!joined) {
        stop.store(true, .release);
        thread.join();
    };
    const path = try socketPath(alloc, home);
    defer alloc.free(path);
    try waitForSocket(path);

    var second = std.atomic.Value(bool).init(false);
    const started = std.Io.Clock.awake.now(testing.io).toMilliseconds();
    try testing.expectError(error.LockBusy, serve(testing.io, alloc, home, &second, test_client_version));
    try testing.expect(std.Io.Clock.awake.now(testing.io).toMilliseconds() - started < 1_000);

    stop.store(true, .release);
    thread.join();
    joined = true;
}

test "stopping the owner with a connected client returns within 2 s, and the client sees the connection end" {
    const alloc = testing.allocator;
    const home = try shortHome(alloc);
    defer removeHome(alloc, home);
    var stop = std.atomic.Value(bool).init(false);
    const thread = try std.Thread.spawn(.{}, serveThread, .{ testing.io, alloc, home, &stop });
    const path = try socketPath(alloc, home);
    defer alloc.free(path);
    try waitForSocket(path);
    var client = try TestClient.connect(path);
    defer _ = std.c.close(client.stream.socket.handle);
    try client.send(.{ .hello = .{ .pid = 1 } });
    var arena: std.heap.ArenaAllocator = .init(alloc);
    defer arena.deinit();
    _ = try client.receive(arena.allocator(), 5_000);

    const started = std.Io.Clock.awake.now(testing.io).toMilliseconds();
    stop.store(true, .release);
    thread.join();
    try testing.expect(std.Io.Clock.awake.now(testing.io).toMilliseconds() - started <= 2_000);
    var byte: [1]u8 = undefined;
    try testing.expectEqual(0, try std.posix.read(client.stream.socket.handle, &byte));
}

test "a registered client hears connecting and ready before the tool list" {
    const alloc = testing.allocator;
    const home = try shortHome(alloc);
    defer removeHome(alloc, home);
    var fixture: fake_server.Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var stop = std.atomic.Value(bool).init(false);
    const thread = try std.Thread.spawn(.{}, serveThread, .{ testing.io, alloc, home, &stop });
    var joined = false;
    defer if (!joined) {
        stop.store(true, .release);
        thread.join();
    };
    const path = try socketPath(alloc, home);
    defer alloc.free(path);
    try waitForSocket(path);

    var client = try TestClient.connect(path);
    defer client.close();
    try registerFor(&client, fixture.server);
    try client.send(.{ .need = .{ .key = test_key } });
    var arena: std.heap.ArenaAllocator = .init(alloc);
    defer arena.deinit();
    var saw_connecting = false;
    var saw_ready = false;
    const deadline = std.Io.Clock.awake.now(testing.io).toMilliseconds() + 10_000;
    while (std.Io.Clock.awake.now(testing.io).toMilliseconds() < deadline) {
        const message = client.receive(arena.allocator(), 200) catch |err| switch (err) {
            error.Timeout => continue,
            else => return err,
        };
        switch (message) {
            .owner => |owner| switch (owner) {
                .phase => |phase| {
                    if (phase.phase == .connecting) saw_connecting = true;
                    if (phase.phase == .ready) saw_ready = true;
                },
                .tools => {
                    try testing.expect(saw_connecting);
                    try testing.expect(saw_ready);
                    client.close();
                    stop.store(true, .release);
                    thread.join();
                    joined = true;
                    return;
                },
                else => {},
            },
            .client => {},
        }
    }
    return error.NoToolsFrame;
}

const refuse_then_gate_script =
    \\#!/bin/sh
    \\lists=0
    \\while IFS= read -r line; do
    \\  id=$(printf '%s' "$line" | sed -n 's/.*"id":\([0-9][0-9]*\).*/\1/p')
    \\  case "$line" in
    \\    *'"method":"server/discover"'*) printf '{"jsonrpc":"2.0","id":%s,"error":{"code":-32601,"message":"Method not found"}}\n' "$id" ;;
    \\    *'"method":"initialize"'*) printf '{"jsonrpc":"2.0","id":%s,"result":{"protocolVersion":"2025-11-25","capabilities":{"tools":{}},"serverInfo":{"name":"refuser","version":"1"}}}\n' "$id" ;;
    \\    *'"method":"tools/list"'*)
    \\      lists=$((lists + 1))
    \\      if [ "$lists" = 1 ]; then
    \\        printf '{"jsonrpc":"2.0","id":%s,"error":{"code":-32601,"message":"no list yet"}}\n' "$id"
    \\      else
    \\        while [ ! -e "$0.go" ]; do sleep 0.02; done
    \\        printf '{"jsonrpc":"2.0","id":%s,"result":{"tools":[{"name":"echo","description":"Echoes","inputSchema":{"type":"object"}}]}}\n' "$id"
    \\      fi ;;
    \\  esac
    \\done
    \\
;

test "a need that lists a ready server's tools again tells its clients the list is pending, and its end clears it" {
    const alloc = testing.allocator;
    const home = try shortHome(alloc);
    defer removeHome(alloc, home);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "server", .data = refuse_then_gate_script, .flags = .{ .permissions = .executable_file } });
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);
    const server = try std.Io.Dir.path.join(alloc, &.{ dir, "server" });
    defer alloc.free(server);

    var stop = std.atomic.Value(bool).init(false);
    const thread = try std.Thread.spawn(.{}, serveThread, .{ testing.io, alloc, home, &stop });
    var joined = false;
    defer if (!joined) {
        stop.store(true, .release);
        thread.join();
    };
    const path = try socketPath(alloc, home);
    defer alloc.free(path);
    try waitForSocket(path);
    var client = try TestClient.connect(path);
    defer client.close();
    try registerFor(&client, server);
    var arena: std.heap.ArenaAllocator = .init(alloc);
    defer arena.deinit();

    try client.send(.{ .need = .{ .key = test_key } });
    const refused = try nextOwnerFrame(&client, arena.allocator(), .tools);
    try testing.expect(!refused.tools.ok);

    try client.send(.{ .need = .{ .key = test_key } });
    while (true) {
        switch (try nextOwnerFrame(&client, arena.allocator(), null)) {
            .status => |status| if (status.tools_pending) break,
            .tools => return error.ListEndedBeforePendingStatus,
            else => {},
        }
    }

    try tmp.dir.writeFile(testing.io, .{ .sub_path = "server.go", .data = "" });
    var cleared = false;
    while (true) {
        switch (try nextOwnerFrame(&client, arena.allocator(), null)) {
            .status => |status| cleared = !status.tools_pending,
            .tools => |tools| {
                try testing.expect(tools.ok);
                try testing.expect(cleared);
                break;
            },
            else => {},
        }
    }
    client.close();
    stop.store(true, .release);
    thread.join();
    joined = true;
}

fn nextOwnerFrame(client: *TestClient, a: Allocator, kind: ?std.meta.Tag(wire.OwnerMessage)) !wire.OwnerMessage {
    const deadline = std.Io.Clock.awake.now(testing.io).toMilliseconds() + 10_000;
    while (std.Io.Clock.awake.now(testing.io).toMilliseconds() < deadline) {
        const message = client.receive(a, 200) catch |err| switch (err) {
            error.Timeout => continue,
            else => return err,
        };
        const owner = switch (message) {
            .owner => |owner| owner,
            .client => continue,
        };
        if (kind == null or std.meta.activeTag(owner) == kind.?) return owner;
    }
    return error.NoOwnerFrame;
}

test "the owner's list holds the first tool that passes both checks, and its count has the tool the reading refused" {
    const alloc = testing.allocator;
    const home = try shortHome(alloc);
    defer removeHome(alloc, home);
    var fixture: fake_server.Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = "server", .data = fake_server.meaningless_first_script, .flags = .{ .permissions = .executable_file } });
    var stop = std.atomic.Value(bool).init(false);
    const thread = try std.Thread.spawn(.{}, serveThread, .{ testing.io, alloc, home, &stop });
    defer {
        stop.store(true, .release);
        thread.join();
    }
    const path = try socketPath(alloc, home);
    defer alloc.free(path);
    try waitForSocket(path);

    var client = try TestClient.connect(path);
    defer client.close();
    try registerFor(&client, fixture.server);
    try client.send(.{ .need = .{ .key = test_key } });
    var arena: std.heap.ArenaAllocator = .init(alloc);
    defer arena.deinit();
    const deadline = std.Io.Clock.awake.now(testing.io).toMilliseconds() + 10_000;
    while (std.Io.Clock.awake.now(testing.io).toMilliseconds() < deadline) {
        const message = client.receive(arena.allocator(), 200) catch |err| switch (err) {
            error.Timeout => continue,
            else => return err,
        };
        switch (message) {
            .owner => |owner| switch (owner) {
                .tools => |page| {
                    try testing.expect(page.ok);
                    try testing.expect(std.mem.find(u8, page.tools, "Echoes") != null);
                    try testing.expect(std.mem.find(u8, page.tools, "meaningless") == null);
                    try testing.expectEqual(@as(u32, 1), page.dropped.total());
                    try testing.expectEqual(@as(u32, 1), page.dropped.counts[@backingInt(mcp.tools.Drop.unusable)]);
                    return;
                },
                else => {},
            },
            .client => {},
        }
    }
    return error.NoToolsFrame;
}

test "a call's end that cannot be built is replaced by one that ends the call" {
    const end = frameThatEndsTheCall(.{ .called = .{ .id = 9, .outcome = .result, .maybe_ran = false, .timed_out = false, .answer = "{}" } }).?;
    try testing.expectEqual(@as(u32, 9), end.called.id);
    try testing.expectEqual(engine.Outcome.malformed, end.called.outcome);
    try testing.expect(end.called.maybe_ran);
    try testing.expect(end.called.answer == null);
    const frame = try wire.encode(testing.allocator, end);
    defer testing.allocator.free(frame);
    try testing.expect(frame.len < 1024);
    try testing.expect(frameThatEndsTheCall(.{ .progress = .{ .id = 9, .progress = 0.5 } }) == null);
}

test "a failing server's status reaches a client before the phase frame that ends its wait" {
    const alloc = testing.allocator;
    const home = try shortHome(alloc);
    defer removeHome(alloc, home);
    var stop = std.atomic.Value(bool).init(false);
    const thread = try std.Thread.spawn(.{}, serveThread, .{ testing.io, alloc, home, &stop });
    var joined = false;
    defer if (!joined) {
        stop.store(true, .release);
        thread.join();
    };
    const path = try socketPath(alloc, home);
    defer alloc.free(path);
    try waitForSocket(path);

    var client = try TestClient.connect(path);
    defer client.close();
    try client.send(.{ .hello = .{ .pid = 1 } });
    try client.send(.{
        .register = .{
            .key = test_key,
            .config = .{ .argv = &.{ "sh", "-c", "exit 7" }, .timeouts = .{ .start_ms = 15_000 } },
            .ask_form = false,
            .ask_url = false,
        },
    });
    try client.send(.{ .need = .{ .key = test_key } });
    var arena: std.heap.ArenaAllocator = .init(alloc);
    defer arena.deinit();
    var status_seen = false;
    const deadline = std.Io.Clock.awake.now(testing.io).toMilliseconds() + 20_000;
    while (std.Io.Clock.awake.now(testing.io).toMilliseconds() < deadline) {
        const message = client.receive(arena.allocator(), 500) catch |err| switch (err) {
            error.Timeout => continue,
            else => return err,
        };
        switch (message) {
            .owner => |owner| switch (owner) {
                .status => |status| {
                    if (std.mem.eql(u8, &status.key, &test_key) and status.last_error != null and status.exit_code != null) status_seen = true;
                },
                .phase => |phase| {
                    if (phase.phase != .backoff and phase.phase != .failed) continue;
                    try testing.expect(status_seen);
                    client.close();
                    stop.store(true, .release);
                    thread.join();
                    joined = true;
                    return;
                },
                else => {},
            },
            .client => {},
        }
    }
    return error.NoFailedPhaseFrame;
}

test "a spawned owner writes the ready byte when stdout is a FIFO, then points stdout at /dev/null" {
    const alloc = testing.allocator;
    const home = try shortHome(alloc);
    defer removeHome(alloc, home);
    const exe = try @import("../shared/self_exe.zig").pathForPeerReexec(alloc);
    defer alloc.free(exe);

    var argv = [_][]const u8{ exe, mode, home };
    const child = try std.process.spawn(testing.io, .{
        .argv = &argv,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .ignore,
        .pgid = 0,
    });
    defer {
        if (child.id) |pid| {
            _ = std.c.kill(@intCast(pid), std.posix.SIG.TERM);
            child_wait.reapBlocking(@intCast(pid));
        }
    }
    const out = child.stdout orelse return error.MissingStdoutPipe;
    defer out.close(testing.io);

    var fds = [_]std.posix.pollfd{.{ .fd = out.handle, .events = std.posix.POLL.IN, .revents = 0 }};
    const ready = try std.posix.poll(&fds, 1_500);
    try testing.expect(ready > 0);
    var byte: [1]u8 = undefined;
    try testing.expectEqual(@as(isize, 1), std.c.read(out.handle, &byte, 1));
    var eof_fds = [_]std.posix.pollfd{.{ .fd = out.handle, .events = std.posix.POLL.IN, .revents = 0 }};
    try testing.expect((try std.posix.poll(&eof_fds, 500)) > 0);
    try testing.expectEqual(@as(isize, 0), std.c.read(out.handle, &byte, 1));
}

test "signalReadyOnFd skips a regular file and redirects a FIFO to /dev/null" {
    const alloc = testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const regular = try tmp.dir.createFile(testing.io, "regular.txt", .{ .read = true });
    defer regular.close(testing.io);
    signalReadyOnFd(testing.io, regular.handle);
    const written = try tmp.dir.readFileAlloc(testing.io, "regular.txt", alloc, .limited(64));
    defer alloc.free(written);
    try testing.expectEqual(@as(usize, 0), written.len);

    var fds: [2]std.c.fd_t = undefined;
    try testing.expectEqual(@as(c_int, 0), std.c.pipe(&fds));
    defer _ = std.c.close(fds[0]);
    defer _ = std.c.close(fds[1]);
    signalReadyOnFd(testing.io, fds[1]);

    var byte: [1]u8 = undefined;
    try testing.expectEqual(@as(isize, 1), std.c.read(fds[0], &byte, 1));
    try testing.expectEqual(@as(isize, 0), std.c.read(fds[0], &byte, 1));
    const redirected: std.Io.File = .{ .handle = fds[1], .flags = .{ .nonblocking = false } };
    const stat = try redirected.stat(testing.io);
    try testing.expect(stat.kind != .named_pipe);
}

test "signalReadyOnFd restores SIGPIPE disposition and returns cleanly when the pipe reader already closed" {
    const alloc = testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(tmp_path);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ tmp_path, "trace.log" });
    defer alloc.free(trace_path);
    debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "mcp-owner");
    defer debug_trace.resetForTest();
    defer debug_trace.shutdown();

    var before: std.posix.Sigaction = undefined;
    std.posix.sigaction(std.posix.SIG.PIPE, null, &before);

    var fds: [2]std.c.fd_t = undefined;
    try testing.expectEqual(@as(c_int, 0), std.c.pipe(&fds));
    _ = std.c.close(fds[0]);
    defer _ = std.c.close(fds[1]);

    signalReadyOnFd(testing.io, fds[1]);

    var after: std.posix.Sigaction = undefined;
    std.posix.sigaction(std.posix.SIG.PIPE, null, &after);
    try testing.expectEqual(before.handler.handler, after.handler.handler);

    const redirected: std.Io.File = .{ .handle = fds[1], .flags = .{ .nonblocking = false } };
    const stat = try redirected.stat(testing.io);
    try testing.expect(stat.kind != .named_pipe);

    var trace_file = try std.Io.Dir.openFileAbsolute(testing.io, trace_path, .{});
    defer trace_file.close(testing.io);
    const trace = try io_mod.readFileToEnd(alloc, &trace_file, 16 * 1024);
    defer alloc.free(trace);
    try testing.expect(std.mem.find(u8, trace, "event=owner_ready_dropped reason=reader gone") != null);
}

test "a server process spawned by the owner starts with the default SIGPIPE disposition" {
    if (comptime @import("builtin").target.os.tag != .linux) return;
    const alloc = testing.allocator;
    const home = try shortHome(alloc);
    defer removeHome(alloc, home);
    const sig_path = try std.Io.Dir.path.join(alloc, &.{ home, "sigign.txt" });
    defer alloc.free(sig_path);

    const exe = try @import("../shared/self_exe.zig").pathForPeerReexec(alloc);
    defer alloc.free(exe);
    var argv = [_][]const u8{ exe, mode, home };
    const child = try std.process.spawn(testing.io, .{
        .argv = &argv,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .ignore,
        .pgid = 0,
    });
    defer {
        if (child.id) |pid| {
            _ = std.c.kill(@intCast(pid), std.posix.SIG.TERM);
            child_wait.reapBlocking(@intCast(pid));
        }
    }
    const out = child.stdout orelse return error.MissingStdoutPipe;
    defer out.close(testing.io);

    var fds = [_]std.posix.pollfd{.{ .fd = out.handle, .events = std.posix.POLL.IN, .revents = 0 }};
    try testing.expect((try std.posix.poll(&fds, 2_000)) > 0);
    var byte: [1]u8 = undefined;
    try testing.expectEqual(@as(isize, 1), std.c.read(out.handle, &byte, 1));

    const path = try socketPath(alloc, home);
    defer alloc.free(path);
    var client = try TestClient.connect(path);
    defer client.close();
    try client.send(.{ .hello = .{ .pid = 1 } });
    try client.send(.{
        .register = .{
            .key = test_key,
            .config = .{
                .argv = &.{ "sh", "-c", "grep '^SigIgn:' /proc/self/status > \"$1\"; exit 7", "sh", sig_path },
                .timeouts = .{ .start_ms = 15_000 },
            },
            .ask_form = false,
            .ask_url = false,
        },
    });
    try client.send(.{ .need = .{ .key = test_key } });

    var arena: std.heap.ArenaAllocator = .init(alloc);
    defer arena.deinit();
    const deadline = std.Io.Clock.awake.now(testing.io).toMilliseconds() + 10_000;
    while (std.Io.Clock.awake.now(testing.io).toMilliseconds() < deadline) {
        const message = client.receive(arena.allocator(), 500) catch |err| switch (err) {
            error.Timeout => continue,
            else => return err,
        };
        switch (message) {
            .owner => |owner_msg| switch (owner_msg) {
                .phase => |phase| {
                    if (phase.phase == .backoff or phase.phase == .failed) break;
                },
                else => {},
            },
            .client => {},
        }
    }

    var sig_file = try std.Io.Dir.openFileAbsolute(testing.io, sig_path, .{});
    defer sig_file.close(testing.io);
    const sig_text = try io_mod.readFileToEnd(alloc, &sig_file, 1024);
    defer alloc.free(sig_text);
    const trimmed = std.mem.trim(u8, sig_text, " \t\r\n");
    const colon = std.mem.findScalar(u8, trimmed, ':') orelse return error.MissingSigIgnField;
    const hex = std.mem.trim(u8, trimmed[colon + 1 ..], " \t");
    const mask = try std.fmt.parseInt(u64, hex, 16);
    try testing.expectEqual(@as(u64, 0), mask & (@as(u64, 1) << (13 - 1)));
}
