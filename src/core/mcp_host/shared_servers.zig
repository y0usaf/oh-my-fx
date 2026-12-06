const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const collections = @import("../shared/collections.zig");
const text_utils = @import("../shared/text_utils.zig");
const mcp = @import("../../mcp/mcp.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const owner_client = @import("owner_client.zig");
const owner_wire = @import("owner_wire.zig");
const share_key = @import("share_key.zig");
const json_decode = @import("../shared/json_decode.zig");

const Allocator = std.mem.Allocator;
const engine = mcp.engine;
const tools = mcp.tools;
const wire = owner_wire;

const empty_list: tools.List = .{};

const owner_start_wait_ms: u32 = 3_000;

const handle_base: engine.Handle = 0x8000_0000;

pub const Error = Allocator.Error || error{
    SharingUnavailable,
};

pub const Options = struct {
    io: std.Io,
    gpa: Allocator,
    fx_home: []const u8,
    spawn_owner: bool = true,
    ask_form: bool = true,
    ask_url: bool = true,
    wake: owner_client.Wake,
};

pub const Slot = struct {
    name: []const u8,
    key: share_key.Key,
    config: engine.Config,
    registered: bool = false,
    phase: engine.Phase = .idle,
    version: ?[]u8 = null,
    last_error: ?[]u8 = null,
    stderr_tail: ?[]u8 = null,
    instructions: ?[]u8 = null,
    list_refusal: ?[]u8 = null,
    tools_pending: bool = false,
    dropped: tools.Dropped = .{},
    exit: ?mcp.stdio.Exit = null,
    stray_line: ?[]u8 = null,
    tools_store: tools.Store = .{},
    needing: bool = false,
    refused: bool = false,
};

pub const Shared = struct {
    io: std.Io,
    gpa: Allocator,
    options: Options,
    client: owner_client.Client,
    slots: collections.List(Slot) = .empty,
    calls: std.array_hash_map.Auto(u32, usize) = .empty,
    next_id: u32 = 1,
    pending: collections.List(engine.Event) = .empty,
    arena: std.heap.ArenaAllocator,
    disconnected: bool = false,
    refused: collections.List([]u8) = .empty,

    pub fn init(options: Options) Error!Shared {
        var client = owner_client.Client.init(options.io, options.gpa, options.fx_home, options.spawn_owner, options.wake) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.SharingUnavailable,
        };
        errdefer client.deinit();
        return .{
            .io = options.io,
            .gpa = options.gpa,
            .options = options,
            .client = client,
            .arena = .init(options.gpa),
        };
    }

    pub fn add(s: *Shared, name: []const u8, config: engine.Config) Allocator.Error!void {
        try s.slots.append(s.gpa, .{ .name = name, .key = share_key.of(config), .config = config });
    }

    pub fn has(s: *const Shared, name: []const u8) bool {
        return s.index(name) != null;
    }

    pub fn owns(s: *Shared, handle: engine.Handle) bool {
        return s.slotOfHandle(handle) != null;
    }

    pub fn keyOf(s: *const Shared, name: []const u8) ?share_key.Key {
        for (s.slots.items) |slot| if (std.mem.eql(u8, slot.name, name)) return slot.key;
        return null;
    }

    pub fn configOf(s: *const Shared, name: []const u8) ?engine.Config {
        for (s.slots.items) |slot| if (std.mem.eql(u8, slot.name, name)) return slot.config;
        return null;
    }

    pub fn remove(s: *Shared, name: []const u8) void {
        const i = s.index(name) orelse return;
        const slot = &s.slots.items[i];
        if (slot.registered and !s.disconnected) s.client.send(.{ .unregister = .{ .key = slot.key } }) catch |err| {
            debug_trace.logf("mcp", "shared unregister not sent server={s} err={s}", .{ name, @errorName(err) });
        };
        while (true) {
            var found: ?u32 = null;
            var it = s.calls.iterator();
            while (it.next()) |entry| if (entry.value_ptr.* == i) {
                found = entry.key_ptr.*;
                break;
            };
            const id = found orelse break;
            _ = s.calls.swapRemove(id);
            s.appendPending(.{ .server = slot.name, .kind = .{ .called = .{
                .call = handle_base | id,
                .outcome = .cancelled,
                .maybe_ran = true,
                .timed_out = false,
                .answer = null,
            } } });
        }
        slot.tools_store.deinit(s.gpa);
        if (slot.version) |v| s.gpa.free(v);
        if (slot.last_error) |v| s.gpa.free(v);
        if (slot.stderr_tail) |v| s.gpa.free(v);
        if (slot.instructions) |v| s.gpa.free(v);
        if (slot.list_refusal) |v| s.gpa.free(v);
        if (slot.stray_line) |v| s.gpa.free(v);
        _ = s.slots.orderedRemove(i);
        for (s.calls.values()) |*v| if (v.* > i) {
            v.* -= 1;
        };
    }

    fn index(s: *const Shared, name: []const u8) ?usize {
        for (s.slots.items, 0..) |slot, i| if (std.mem.eql(u8, slot.name, name)) return i;
        return null;
    }

    fn slotOf(s: *Shared, name: []const u8) ?*Slot {
        const i = s.index(name) orelse return null;
        return &s.slots.items[i];
    }

    fn slotOfHandle(s: *Shared, handle: engine.Handle) ?*Slot {
        if (handle & handle_base == 0) return null;
        const id: u32 = @intCast(handle & (handle_base - 1));
        const i = s.calls.get(id) orelse return null;
        return &s.slots.items[i];
    }

    fn ensure(s: *Shared, name: []const u8) Error!*Slot {
        const i = s.index(name) orelse return error.SharingUnavailable;
        const slot = &s.slots.items[i];
        if (slot.refused) return error.SharingUnavailable;
        s.handleDisconnect();
        if (slot.registered and !s.disconnected) return slot;
        s.client.ensureReady(owner_start_wait_ms) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                debug_trace.logf("mcp", "shared server unavailable server={s} reason={s}", .{ name, @errorName(err) });
                return error.SharingUnavailable;
            },
        };
        s.disconnected = false;
        var arena: std.heap.ArenaAllocator = .init(s.gpa);
        defer arena.deinit();
        const config = try wireConfig(arena.allocator(), slot.config);
        s.client.send(.{ .register = .{
            .key = slot.key,
            .config = config,
            .ask_form = s.options.ask_form,
            .ask_url = s.options.ask_url,
        } }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.SharingUnavailable,
        };
        slot.registered = true;
        return slot;
    }

    pub fn needTools(s: *Shared, name: []const u8) Error!void {
        const slot = try s.ensure(name);
        slot.needing = true;
        s.client.send(.{ .need = .{ .key = slot.key } }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.SharingUnavailable,
        };
    }

    pub fn reconnect(s: *Shared, name: []const u8) Error!void {
        return s.needTools(name);
    }

    pub fn toolList(s: *Shared, name: []const u8) *const tools.List {
        const slot = s.slotOf(name) orelse return &empty_list;
        return &slot.tools_store.current;
    }

    pub fn call(s: *Shared, name: []const u8, tool: []const u8, arguments: ?[]const u8) Error!engine.Handle {
        const slot = try s.ensure(name);
        const id = s.next_id;
        s.next_id += 1;
        try s.calls.put(s.gpa, id, s.index(name).?);
        errdefer _ = s.calls.swapRemove(id);
        s.client.send(.{ .call = .{ .key = slot.key, .id = id, .tool = tool, .arguments = arguments } }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                _ = s.calls.swapRemove(id);
                return error.SharingUnavailable;
            },
        };
        return handle_base | id;
    }

    pub fn callSent(_: *const Shared, _: engine.Handle) bool {
        return true;
    }

    pub fn cancel(s: *Shared, handle: engine.Handle) void {
        const id = sharedId(handle) orelse return;
        s.client.send(.{ .cancel = .{ .id = id } }) catch |err| {
            debug_trace.logf("mcp", "shared cancel not sent id={d} err={s}", .{ id, @errorName(err) });
        };
    }

    pub fn respond(s: *Shared, alloc: Allocator, handle: engine.Handle, values: []const []const u8) Allocator.Error!void {
        const id = sharedId(handle) orelse return;
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        text_utils.writeJsonCompact(values, &out.writer) catch return error.OutOfMemory;
        s.client.send(.{ .respond = .{ .id = id, .values = out.written() } }) catch |err| {
            debug_trace.logf("mcp", "shared respond not sent id={d} err={s}", .{ id, @errorName(err) });
        };
    }

    pub fn answerElicitation(s: *Shared, name: []const u8, id: mcp.core.elicitation.Id, answer: mcp.elicitation.Answer) void {
        const slot = s.slotOf(name) orelse return;
        s.client.send(.{ .answer = .{ .key = slot.key, .slot = id.slot, .n = id.n, .action = answer.action, .content = answer.content } }) catch |err| {
            debug_trace.logf("mcp", "shared answer not sent server={s} err={s}", .{ name, @errorName(err) });
        };
    }

    pub fn status(s: *Shared, name: []const u8) engine.Status {
        const slot = s.slotOf(name) orelse unreachable;
        return .{
            .name = name,
            .transport = .stdio,
            .phase = slot.phase,
            .version = slot.version,
            .tools = slot.tools_store.current.len(),
            .last_error = slot.last_error,
            .list_refusal = slot.list_refusal,
            .tools_pending = slot.tools_pending,
            .dropped = slot.dropped,
            .exit = slot.exit,
            .stray_line = slot.stray_line,
        };
    }

    pub fn stderrTail(s: *Shared, name: []const u8, out: *[mcp.stdio.tail_max]u8) ?[]const u8 {
        _ = out;
        const slot = s.slotOf(name) orelse return null;
        return slot.stderr_tail;
    }

    pub fn instructions(s: *Shared, name: []const u8) ?[]const u8 {
        const slot = s.slotOf(name) orelse return null;
        return slot.instructions;
    }

    pub fn nextRefused(s: *Shared) ?[]u8 {
        if (s.refused.items.len == 0) return null;
        return s.refused.orderedRemove(0);
    }

    pub fn take(s: *Shared) ?engine.Event {
        while (true) {
            if (s.pending.items.len > 0) return s.pending.orderedRemove(0);
            _ = s.arena.reset(.retain_capacity);
            s.pending.clearRetainingCapacity();
            var frames: std.ArrayList([]u8) = .empty;
            s.client.takeFrames(&frames);
            defer frames.deinit(s.gpa);
            if (frames.items.len == 0) {
                s.handleDisconnect();
                if (s.pending.items.len > 0) continue;
                return null;
            }
            for (frames.items) |payload| {
                defer s.gpa.free(payload);
                s.frame(payload);
            }
        }
    }

    fn handleDisconnect(s: *Shared) void {
        if (!s.client.isClosed() or s.disconnected) return;
        s.disconnected = true;
        for (s.slots.items) |*slot| slot.registered = false;
        s.buildSlackEvents();
        s.options.wake.wake(s.options.wake.context);
    }

    fn buildSlackEvents(s: *Shared) void {
        var it = s.calls.iterator();
        while (it.next()) |entry| {
            s.appendPending(.{
                .server = s.slots.items[entry.value_ptr.*].name,
                .kind = .{
                    .called = .{
                        .call = handle_base | entry.key_ptr.*,
                        .outcome = .lost,
                        .maybe_ran = true,
                        .timed_out = false,
                        .answer = null,
                        .lost_why = .link_down,
                    },
                },
            });
        }
        s.calls.clearRetainingCapacity();
        for (s.slots.items) |*slot| {
            slot.tools_pending = false;
            if (!slot.needing) continue;
            slot.needing = false;
            s.appendPending(.{ .server = slot.name, .kind = .{ .server = .{ .tools = .{ .ok = false, .fresh = false } } } });
        }
    }

    fn appendPending(s: *Shared, event: engine.Event) void {
        s.pending.append(s.gpa, event) catch |err| {
            debug_trace.logf("mcp", "shared event dropped server={s} kind={s} reason=out of memory err={s}", .{ event.server, @tagName(event.kind), @errorName(err) });
        };
    }

    fn frame(s: *Shared, payload: []const u8) void {
        const a = s.arena.allocator();
        const message = wire.decode(a, payload) catch {
            debug_trace.logf("mcp", "shared server frame dropped kind=unknown reason=malformed", .{});
            return;
        };
        const said = switch (message) {
            .owner => |from_owner| from_owner,
            .client => {
                debug_trace.logf("mcp", "shared server frame dropped kind=client reason=wrong direction", .{});
                return;
            },
        };
        switch (said) {
            .welcome => {},
            .phase => |update| {
                const i = s.indexByKey(update.key) orelse {
                    debug_trace.logf("mcp", "shared server frame dropped kind=phase reason=unknown key", .{});
                    return;
                };
                const slot = &s.slots.items[i];
                slot.phase = update.phase;
                s.appendPending(.{ .server = slot.name, .kind = .{ .phase = update.phase } });
            },
            .status => |update| {
                const i = s.indexByKey(update.key) orelse {
                    debug_trace.logf("mcp", "shared server frame dropped kind=status reason=unknown key", .{});
                    return;
                };
                const slot = &s.slots.items[i];
                slot.phase = update.phase;
                replace(s.gpa, &slot.version, update.version);
                replace(s.gpa, &slot.last_error, update.last_error);
                replace(s.gpa, &slot.stderr_tail, update.stderr_tail);
                replace(s.gpa, &slot.instructions, update.instructions);
                slot.exit = if (update.exit_code) |code| .{ .code = code } else if (update.exit_signal) |signal| .{ .signal = signal } else null;
                replace(s.gpa, &slot.stray_line, update.stray_line);
                replace(s.gpa, &slot.list_refusal, update.list_refusal);
                slot.tools_pending = update.tools_pending;
            },
            .tools => |page| {
                const i = s.indexByKey(page.key) orelse {
                    debug_trace.logf("mcp", "shared server frame dropped kind=tools reason=unknown key", .{});
                    return;
                };
                const slot = &s.slots.items[i];
                replace(s.gpa, &slot.list_refusal, page.list_refusal);
                slot.tools_pending = false;
                if (page.ok) {
                    slot.tools_store.discard();
                    const result = fmt_rt.allocPrint(a, "{{\"tools\":{s}}}", .{page.tools}) catch null;
                    const parsed = if (result) |text| tools.parsePage(text) catch null else null;
                    if (parsed) |parsed_page| {
                        if (slot.tools_store.addPage(s.gpa, parsed_page)) |_| {
                            slot.tools_store.publish();
                            slot.dropped = page.dropped;
                        } else |err| {
                            debug_trace.logf("mcp", "shared tool list dropped server={s} reason=out of memory err={s}", .{ slot.name, @errorName(err) });
                        }
                    } else {
                        debug_trace.logf("mcp", "shared tool list dropped server={s} reason=unreadable page", .{slot.name});
                    }
                }
                slot.needing = false;
                s.appendPending(.{ .server = slot.name, .kind = .{ .server = .{ .tools = .{ .ok = page.ok, .fresh = page.fresh, .needs_auth = page.needs_auth } } } });
            },
            .called => |called| {
                const i = s.calls.get(called.id) orelse {
                    debug_trace.logf("mcp", "shared server frame dropped kind=called reason=unknown call id={d}", .{called.id});
                    return;
                };
                _ = s.calls.swapRemove(called.id);
                const slot = &s.slots.items[i];
                var answer: ?tools.Call = null;
                var unreadable = false;
                if (called.answer) |text| {
                    if (json_decode.parseFromSlice(tools.Call, a, text, .{})) |parsed| {
                        answer = parsed.value;
                    } else |err| {
                        debug_trace.logf("mcp", "shared call answer dropped server={s} reason=malformed answer err={s}", .{ slot.name, @errorName(err) });
                        unreadable = true;
                    }
                }
                s.appendPending(.{
                    .server = slot.name,
                    .kind = .{
                        .called = .{
                            .call = handle_base | called.id,
                            .outcome = if (unreadable) .malformed else called.outcome,
                            .maybe_ran = if (unreadable) true else called.maybe_ran,
                            .timed_out = called.timed_out,
                            .answer = answer,
                            .oversized = called.oversized,
                            .refused_bytes = called.refused_bytes,
                            .refused_body = called.refused_body,
                            .lost_why = called.lost_why,
                        },
                    },
                });
            },
            .progress => |progress| {
                const i = s.calls.get(progress.id) orelse {
                    debug_trace.logf("mcp", "shared server frame dropped kind=progress reason=unknown call id={d}", .{progress.id});
                    return;
                };
                s.appendPending(.{ .server = s.slots.items[i].name, .kind = .{ .progress = .{
                    .call = handle_base | progress.id,
                    .progress = progress.progress,
                    .total = progress.total,
                    .message = progress.message,
                } } });
            },
            .input => |input| {
                const i = s.calls.get(input.id) orelse {
                    debug_trace.logf("mcp", "shared server frame dropped kind=input reason=unknown call id={d}", .{input.id});
                    return;
                };
                const parsed = json_decode.parseFromSlice([]mcp.mrtr.Request, a, input.requests, .{}) catch {
                    debug_trace.logf("mcp", "shared server frame dropped kind=input reason=malformed requests", .{});
                    return;
                };
                s.appendPending(.{ .server = s.slots.items[i].name, .kind = .{ .input = .{
                    .call = handle_base | input.id,
                    .requests = parsed.value,
                } } });
            },
            .question => |question| {
                const i = s.indexByKey(question.key) orelse {
                    debug_trace.logf("mcp", "shared server frame dropped kind=question reason=unknown key", .{});
                    return;
                };
                s.appendPending(.{ .server = s.slots.items[i].name, .kind = .{ .server = .{ .elicit = .{
                    .id = .{ .slot = question.slot, .n = question.n },
                    .params = question.params,
                    .required = question.required,
                } } } });
            },
            .elicitation_complete => |done| {
                const i = s.indexByKey(done.key) orelse {
                    debug_trace.logf("mcp", "shared server frame dropped kind=elicitation_complete reason=unknown key", .{});
                    return;
                };
                s.appendPending(.{ .server = s.slots.items[i].name, .kind = .{ .server = .{ .elicitation_complete = done.slot } } });
            },
            .elicit_withdrawn => |gone| {
                const i = s.indexByKey(gone.key) orelse {
                    debug_trace.logf("mcp", "shared server frame dropped kind=elicit_withdrawn reason=unknown key", .{});
                    return;
                };
                s.appendPending(.{ .server = s.slots.items[i].name, .kind = .{ .server = .{ .elicit_withdrawn = gone.slot } } });
            },
            .stopped_idle => |stopped| {
                const i = s.indexByKey(stopped.key) orelse {
                    debug_trace.logf("mcp", "shared server frame dropped kind=stopped_idle reason=unknown key", .{});
                    return;
                };
                s.appendPending(.{ .server = s.slots.items[i].name, .kind = .stopped_idle });
            },
            .refused => |refused| {
                if (refused.call) |id| {
                    const i = s.calls.get(id) orelse {
                        debug_trace.logf("mcp", "shared refusal dropped reason=unknown call id={d}", .{id});
                        return;
                    };
                    _ = s.calls.swapRemove(id);
                    const slot = &s.slots.items[i];
                    s.appendPending(.{ .server = slot.name, .kind = .{ .called = .{
                        .call = handle_base | id,
                        .outcome = .transport_failed,
                        .maybe_ran = false,
                        .timed_out = false,
                        .answer = null,
                    } } });
                    return;
                }
                const key = refused.key orelse {
                    debug_trace.logf("mcp", "shared refusal dropped reason=unknown key reason={s}", .{@tagName(refused.reason)});
                    return;
                };
                const i = s.indexByKey(key) orelse {
                    debug_trace.logf("mcp", "shared refusal dropped reason=unknown key", .{});
                    return;
                };
                const slot = &s.slots.items[i];
                slot.refused = true;
                slot.registered = false;
                slot.needing = false;
                slot.tools_pending = false;
                const name = s.gpa.dupe(u8, slot.name) catch |err| {
                    debug_trace.logf("mcp", "shared refusal dropped server={s} reason=out of memory err={s}", .{ slot.name, @errorName(err) });
                    return;
                };
                s.refused.append(s.gpa, name) catch |err| {
                    s.gpa.free(name);
                    debug_trace.logf("mcp", "shared refusal dropped server={s} reason=out of memory err={s}", .{ slot.name, @errorName(err) });
                };
            },
        }
    }

    fn indexByKey(s: *Shared, key: share_key.Key) ?usize {
        for (s.slots.items, 0..) |slot, i| if (std.mem.eql(u8, &slot.key, &key)) return i;
        return null;
    }

    pub fn deinit(s: *Shared) void {
        s.client.deinit();
        for (s.refused.items) |name| s.gpa.free(name);
        s.refused.deinit(s.gpa);
        for (s.slots.items) |*slot| {
            slot.tools_store.deinit(s.gpa);
            if (slot.version) |v| s.gpa.free(v);
            if (slot.last_error) |v| s.gpa.free(v);
            if (slot.stderr_tail) |v| s.gpa.free(v);
            if (slot.instructions) |v| s.gpa.free(v);
            if (slot.list_refusal) |v| s.gpa.free(v);
            if (slot.stray_line) |v| s.gpa.free(v);
        }
        s.slots.deinit(s.gpa);
        s.calls.deinit(s.gpa);
        s.pending.deinit(s.gpa);
        s.arena.deinit();
    }
};

fn sharedId(handle: engine.Handle) ?u32 {
    if (handle & handle_base == 0) return null;
    return @intCast(handle & (handle_base - 1));
}

fn replace(gpa: Allocator, field: *?[]u8, text: ?[]const u8) void {
    const next = dupOrNull(gpa, text);
    if (field.*) |old| gpa.free(old);
    field.* = next;
}

fn dupOrNull(gpa: Allocator, text: ?[]const u8) ?[]u8 {
    const value = text orelse return null;
    return gpa.dupe(u8, value) catch null;
}

fn wireConfig(a: Allocator, config: engine.Config) Allocator.Error!wire.ServerConfig {
    const stdio = config.transport.stdio;
    var env: collections.List(wire.ServerConfig.Entry) = .empty;
    if (stdio.environ_map) |map| {
        var it = map.iterator();
        while (it.next()) |entry| try env.append(a, .{ .name = try a.dupe(u8, entry.key_ptr.*), .value = try a.dupe(u8, entry.value_ptr.*) });
    }
    return .{
        .argv = try a.dupe([]const u8, stdio.argv),
        .env = env.items,
        .cwd = if (stdio.cwd) |cwd| try a.dupe(u8, cwd) else null,
        .timeouts = if (config.timeouts) |t| .{
            .start_ms = t.start_ms,
            .idle_ms = t.idle_ms,
            .hard_ms = t.hard_ms,
            .reset_idle_on_progress = t.reset_idle_on_progress,
            .refresh_ms = t.refresh_ms,
            .refused_ms = t.refused_ms,
        } else null,
        .auth = .{
            .client_id = if (config.auth.client_id) |v| try a.dupe(u8, v) else null,
            .client_secret = if (config.auth.client_secret) |v| try a.dupe(u8, v) else null,
            .client_metadata_url = if (config.auth.client_metadata_url) |v| try a.dupe(u8, v) else null,
            .resource = if (config.auth.resource) |v| try a.dupe(u8, v) else null,
            .scopes = if (config.auth.scopes) |v| try a.dupe(u8, v) else null,
            .client_name = try a.dupe(u8, config.auth.client_name),
        },
    };
}

const testing = std.testing;
const owner = @import("owner.zig");
const fake_server = @import("fake_server.zig");

fn removeTestDir(path: []const u8) void {
    std.Io.Dir.cwd().deleteTree(testing.io, path) catch {};
}

fn shortHome(alloc: Allocator, tag: []const u8) ![]u8 {
    const path = try fmt_rt.allocPrint(alloc, "/tmp/fx-shared-{s}-{d}", .{ tag, std.c.getpid() });
    removeTestDir(path);
    try std.Io.Dir.cwd().createDir(testing.io, path, .fromMode(0o700));
    return path;
}

fn serveOnThread(io: std.Io, gpa: Allocator, home: []const u8, stop: *std.atomic.Value(bool)) void {
    owner.serve(io, gpa, home, stop, owner.test_client_version) catch {};
}

fn waitForSocket(alloc: Allocator, home: []const u8) ![]u8 {
    const path = try std.Io.Dir.path.join(alloc, &.{ home, owner.run_dir_name, owner.socket_name });
    const deadline = std.Io.Clock.awake.now(testing.io).toMilliseconds() + 5_000;
    while (std.Io.Clock.awake.now(testing.io).toMilliseconds() < deadline) {
        const address = std.Io.net.UnixAddress.init(path) catch return error.NameTooLong;
        if (address.connect(testing.io)) |stream| {
            stream.close(testing.io);
            return path;
        } else |_| {
            testing.io.sleep(.fromMilliseconds(20), .awake) catch {};
        }
    }
    return error.SocketNeverAppeared;
}

fn welcomingOwner(io: std.Io, path: []const u8, stop: *std.Io.Event) void {
    const address = std.Io.net.UnixAddress.init(path) catch return;
    var server = address.listen(io, .{}) catch return;
    defer server.deinit(io);
    const probe = server.accept(io) catch return;
    probe.close(io);
    const stream = server.accept(io) catch return;
    defer stream.close(io);
    var storage: [256]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&storage);
    const welcome: wire.OwnerMessage = .{ .welcome = .{ .owner = 1 } };
    const frame = wire.encode(fixed.allocator(), welcome) catch return;
    var buffer: [4096]u8 = undefined;
    var writer = stream.writer(io, &buffer);
    writer.interface.writeAll(frame) catch return;
    writer.interface.flush() catch return;
    stop.waitUncancelable(io);
}

fn wakeNothing(_: *anyopaque) void {}

fn sharedFor(alloc: Allocator, home: []const u8, woken: *u8) !Shared {
    return Shared.init(.{
        .io = testing.io,
        .gpa = alloc,
        .fx_home = home,
        .spawn_owner = false,
        .wake = .{ .context = woken, .wake = wakeNothing },
    });
}

fn takeFor(s: *Shared, name: []const u8, deadline_ms: i64) ?engine.Event {
    const deadline = std.Io.Clock.awake.now(testing.io).toMilliseconds() + deadline_ms;
    while (std.Io.Clock.awake.now(testing.io).toMilliseconds() < deadline) {
        if (s.take()) |event| {
            if (std.mem.eql(u8, event.server, name)) return event;
        } else {
            testing.io.sleep(.fromMilliseconds(10), .awake) catch {};
        }
    }
    return null;
}

fn takeTools(s: *Shared, name: []const u8) !bool {
    const deadline = std.Io.Clock.awake.now(testing.io).toMilliseconds() + 10_000;
    while (std.Io.Clock.awake.now(testing.io).toMilliseconds() < deadline) {
        const event = takeFor(s, name, 200) orelse continue;
        switch (event.kind) {
            .server => |server| switch (server) {
                .tools => |tools_event| return tools_event.ok,
                else => {},
            },
            else => {},
        }
    }
    return error.NoToolsEvent;
}

fn takeCalled(s: *Shared, name: []const u8, handle: engine.Handle) !engine.Event {
    const deadline = std.Io.Clock.awake.now(testing.io).toMilliseconds() + 10_000;
    while (std.Io.Clock.awake.now(testing.io).toMilliseconds() < deadline) {
        const event = takeFor(s, name, 200) orelse continue;
        switch (event.kind) {
            .called => |called| if (called.call == handle) return event,
            else => {},
        }
    }
    return error.NoCalledEvent;
}

fn resultContent(event: engine.Event) ![]const u8 {
    return switch (event.kind.called.answer.?) {
        .result => |result| result.content,
        else => error.NotAResult,
    };
}

fn pidOf(content: []const u8) ![]const u8 {
    const at = std.mem.find(u8, content, "pid=") orelse return error.NoPid;
    const rest = content[at + 4 ..];
    const end = std.mem.findNone(u8, rest, "0123456789") orelse rest.len;
    return rest[0..end];
}

test "a shared server lists its tools through the owner" {
    const alloc = testing.allocator;
    const home = try shortHome(alloc, "tools");
    defer {
        removeTestDir(home);
        alloc.free(home);
    }
    var fixture: fake_server.Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var stop = std.atomic.Value(bool).init(false);
    const thread = try std.Thread.spawn(.{}, serveOnThread, .{ testing.io, alloc, home, &stop });
    var joined = false;
    defer if (!joined) {
        stop.store(true, .release);
        thread.join();
    };
    const path = try waitForSocket(alloc, home);
    defer alloc.free(path);

    var woken: u8 = 0;
    var shared = try sharedFor(alloc, home, &woken);
    defer shared.deinit();
    const argv = [_][]const u8{fixture.server};
    try shared.add("fake", .{ .name = "fake", .transport = .{ .stdio = .{ .argv = &argv } }, .timeouts = .{ .start_ms = 15_000 } });
    try shared.needTools("fake");
    try testing.expect(try takeTools(&shared, "fake"));
    try testing.expect(shared.toolList("fake").find("echo") != null);
    while (shared.take()) |_| {}
    try testing.expectEqual(engine.Phase.ready, shared.status("fake").phase);

    stop.store(true, .release);
    thread.join();
    joined = true;
}

fn feedOwner(s: *Shared, a: Allocator, message: wire.OwnerMessage) !void {
    const encoded = try wire.encode(a, message);
    s.frame(encoded[wire.header_bytes..]);
}

test "a refused tool list's words reach this session's status, and an accepted list clears them" {
    const alloc = testing.allocator;
    const home = try shortHome(alloc, "refusal");
    defer {
        removeTestDir(home);
        alloc.free(home);
    }
    var woken: u8 = 0;
    var shared = try sharedFor(alloc, home, &woken);
    defer shared.deinit();
    const argv = [_][]const u8{"true"};
    try shared.add("fake", .{ .name = "fake", .transport = .{ .stdio = .{ .argv = &argv } } });
    const key = shared.slots.items[0].key;
    var arena: std.heap.ArenaAllocator = .init(alloc);
    defer arena.deinit();
    const a = arena.allocator();

    const refused: wire.OwnerMessage = .{ .tools = .{ .key = key, .ok = false, .fresh = false, .needs_auth = false, .list_refusal = "\"tools\" is not a list" } };
    try feedOwner(&shared, a, refused);
    try testing.expectEqualStrings("\"tools\" is not a list", shared.status("fake").list_refusal.?);

    const refusing: wire.OwnerMessage = .{ .status = .{ .key = key, .phase = .ready, .list_refusal = "a field is written twice" } };
    try feedOwner(&shared, a, refusing);
    try testing.expectEqualStrings("a field is written twice", shared.status("fake").list_refusal.?);

    const accepted: wire.OwnerMessage = .{ .tools = .{ .key = key, .ok = true, .fresh = true, .needs_auth = false, .tools = "[]" } };
    try feedOwner(&shared, a, accepted);
    try testing.expectEqual(@as(?[]const u8, null), shared.status("fake").list_refusal);
}

test "a shared server that waits for its first tool list shows as pending until the list comes or the owner goes" {
    const alloc = testing.allocator;
    const home = try shortHome(alloc, "pending");
    defer {
        removeTestDir(home);
        alloc.free(home);
    }
    var woken: u8 = 0;
    var shared = try sharedFor(alloc, home, &woken);
    defer shared.deinit();
    const argv = [_][]const u8{"true"};
    try shared.add("fake", .{ .name = "fake", .transport = .{ .stdio = .{ .argv = &argv } } });
    const key = shared.slots.items[0].key;
    var arena: std.heap.ArenaAllocator = .init(alloc);
    defer arena.deinit();
    const a = arena.allocator();

    try testing.expect(!shared.status("fake").tools_pending);
    try feedOwner(&shared, a, .{ .status = .{ .key = key, .phase = .ready, .tools_pending = true } });
    try testing.expect(shared.status("fake").tools_pending);
    try feedOwner(&shared, a, .{ .tools = .{ .key = key, .ok = true, .fresh = true, .needs_auth = false, .tools = "[]" } });
    try testing.expect(!shared.status("fake").tools_pending);

    try feedOwner(&shared, a, .{ .status = .{ .key = key, .phase = .ready, .tools_pending = true } });
    try testing.expect(shared.status("fake").tools_pending);
    shared.client.close();
    while (shared.take()) |_| {}
    try testing.expect(!shared.status("fake").tools_pending);
}

test "a shared server the owner refuses stops showing its tool list as pending" {
    const alloc = testing.allocator;
    const home = try shortHome(alloc, "refusedpending");
    defer {
        removeTestDir(home);
        alloc.free(home);
    }
    var woken: u8 = 0;
    var shared = try sharedFor(alloc, home, &woken);
    defer shared.deinit();
    const argv = [_][]const u8{"true"};
    try shared.add("fake", .{ .name = "fake", .transport = .{ .stdio = .{ .argv = &argv } } });
    const key = shared.slots.items[0].key;
    var arena: std.heap.ArenaAllocator = .init(alloc);
    defer arena.deinit();
    const a = arena.allocator();

    try feedOwner(&shared, a, .{ .status = .{ .key = key, .phase = .ready, .tools_pending = true } });
    try testing.expect(shared.status("fake").tools_pending);
    try feedOwner(&shared, a, .{ .refused = .{ .reason = .too_many_keys, .key = key } });
    try testing.expect(!shared.status("fake").tools_pending);
}

test "a tools page fx cannot read leaves the last good list in place" {
    const alloc = testing.allocator;
    const home = try shortHome(alloc, "badpage");
    defer {
        removeTestDir(home);
        alloc.free(home);
    }
    var woken: u8 = 0;
    var shared = try sharedFor(alloc, home, &woken);
    defer shared.deinit();
    const argv = [_][]const u8{"true"};
    try shared.add("fake", .{ .name = "fake", .transport = .{ .stdio = .{ .argv = &argv } } });
    const key = shared.slots.items[0].key;
    var arena: std.heap.ArenaAllocator = .init(alloc);
    defer arena.deinit();
    const a = arena.allocator();

    const good: wire.OwnerMessage = .{ .tools = .{ .key = key, .ok = true, .fresh = true, .needs_auth = false, .tools = "[{\"name\":\"echo\",\"inputSchema\":{\"type\":\"object\"}}]" } };
    try feedOwner(&shared, a, good);
    try testing.expectEqual(@as(usize, 1), shared.toolList("fake").len());

    const bad: wire.OwnerMessage = .{ .tools = .{ .key = key, .ok = true, .fresh = true, .needs_auth = false, .tools = "7" } };
    try feedOwner(&shared, a, bad);
    try testing.expectEqual(@as(usize, 1), shared.toolList("fake").len());

    const worse: wire.OwnerMessage = .{ .tools = .{ .key = key, .ok = true, .fresh = true, .needs_auth = false, .tools = "{\"name\":\"echo\"}" } };
    try feedOwner(&shared, a, worse);
    try testing.expectEqual(@as(usize, 1), shared.toolList("fake").len());

    const empty: wire.OwnerMessage = .{ .tools = .{ .key = key, .ok = true, .fresh = true, .needs_auth = false, .tools = "[]" } };
    try feedOwner(&shared, a, empty);
    try testing.expectEqual(@as(usize, 0), shared.toolList("fake").len());
}

test "a call in flight when the connection closes ends as lost, and its server registers again on the next owner" {
    const alloc = testing.allocator;
    const home = try shortHome(alloc, "redial");
    defer {
        removeTestDir(home);
        alloc.free(home);
    }
    var fixture: fake_server.Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var stop = std.atomic.Value(bool).init(false);
    const first_owner = try std.Thread.spawn(.{}, serveOnThread, .{ testing.io, alloc, home, &stop });
    var first_joined = false;
    defer if (!first_joined) {
        stop.store(true, .release);
        first_owner.join();
    };
    const path = try waitForSocket(alloc, home);
    defer alloc.free(path);

    var woken: u8 = 0;
    var shared = try sharedFor(alloc, home, &woken);
    defer shared.deinit();
    const argv = [_][]const u8{fixture.server};
    try shared.add("a", .{ .name = "a", .transport = .{ .stdio = .{ .argv = &argv } }, .timeouts = .{ .start_ms = 15_000 } });
    try shared.add("b", .{ .name = "b", .transport = .{ .stdio = .{ .argv = &argv } }, .timeouts = .{ .start_ms = 15_000 } });
    try shared.needTools("a");
    try testing.expect(try takeTools(&shared, "a"));

    const handle = try shared.call("a", "slow", "{}");
    const slow_deadline = std.Io.Clock.awake.now(testing.io).toMilliseconds() + 10_000;
    while (fixture.slowCalls() == 0) {
        if (std.Io.Clock.awake.now(testing.io).toMilliseconds() > slow_deadline) return error.CallNeverReachedServer;
        testing.io.sleep(.fromMilliseconds(10), .awake) catch {};
    }

    stop.store(true, .release);
    first_owner.join();
    first_joined = true;
    const closed_deadline = std.Io.Clock.awake.now(testing.io).toMilliseconds() + 5_000;
    while (!shared.client.isClosed()) {
        if (std.Io.Clock.awake.now(testing.io).toMilliseconds() > closed_deadline) return error.ClientNeverClosed;
        testing.io.sleep(.fromMilliseconds(10), .awake) catch {};
    }

    var stop_next = std.atomic.Value(bool).init(false);
    const next_owner = try std.Thread.spawn(.{}, serveOnThread, .{ testing.io, alloc, home, &stop_next });
    defer {
        stop_next.store(true, .release);
        next_owner.join();
    }
    const next_path = try waitForSocket(alloc, home);
    alloc.free(next_path);

    try shared.needTools("b");
    var ended = false;
    for (0..100) |_| {
        const event = takeFor(&shared, "a", 200) orelse continue;
        if (event.kind != .called) continue;
        if (event.kind.called.call != handle) continue;
        ended = event.kind.called.outcome == .lost;
        break;
    }
    try testing.expect(ended);

    try shared.needTools("a");
    try testing.expect(try takeTools(&shared, "a"));
}

test "a call through the owner answers, and two sessions get one process" {
    const alloc = testing.allocator;
    const home = try shortHome(alloc, "call");
    defer {
        removeTestDir(home);
        alloc.free(home);
    }
    var fixture: fake_server.Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var stop = std.atomic.Value(bool).init(false);
    const thread = try std.Thread.spawn(.{}, serveOnThread, .{ testing.io, alloc, home, &stop });
    var joined = false;
    defer if (!joined) {
        stop.store(true, .release);
        thread.join();
    };
    const path = try waitForSocket(alloc, home);
    defer alloc.free(path);

    var woken_a: u8 = 0;
    var woken_b: u8 = 0;
    var first = try sharedFor(alloc, home, &woken_a);
    var second = try sharedFor(alloc, home, &woken_b);
    const argv = [_][]const u8{fixture.server};
    try first.add("fake", .{ .name = "fake", .transport = .{ .stdio = .{ .argv = &argv } }, .timeouts = .{ .start_ms = 15_000 } });
    try second.add("fake", .{ .name = "fake", .transport = .{ .stdio = .{ .argv = &argv } }, .timeouts = .{ .start_ms = 15_000 } });
    const first_call = try first.call("fake", "echo", "{\"text\":\"pid\"}");
    const first_event = try takeCalled(&first, "fake", first_call);
    const second_call = try second.call("fake", "echo", "{\"text\":\"pid\"}");
    const second_event = try takeCalled(&second, "fake", second_call);
    try testing.expectEqualStrings(try pidOf(try resultContent(first_event)), try pidOf(try resultContent(second_event)));

    first.deinit();
    second.deinit();
    stop.store(true, .release);
    thread.join();
    joined = true;
}

test "an owner that goes away ends a call in flight as lost" {
    const alloc = testing.allocator;
    const home = try shortHome(alloc, "lost");
    defer {
        removeTestDir(home);
        alloc.free(home);
    }
    var fixture: fake_server.Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var stop = std.atomic.Value(bool).init(false);
    const thread = try std.Thread.spawn(.{}, serveOnThread, .{ testing.io, alloc, home, &stop });
    const path = try waitForSocket(alloc, home);
    defer alloc.free(path);

    var woken: u8 = 0;
    var shared = try sharedFor(alloc, home, &woken);
    defer shared.deinit();
    const argv = [_][]const u8{fixture.server};
    try shared.add("fake", .{ .name = "fake", .transport = .{ .stdio = .{ .argv = &argv } }, .timeouts = .{ .start_ms = 15_000 } });
    const handle = try shared.call("fake", "echo", "{\"text\":\"slow\"}");
    testing.io.sleep(.fromMilliseconds(200), .awake) catch {};
    stop.store(true, .release);
    thread.join();

    const deadline = std.Io.Clock.awake.now(testing.io).toMilliseconds() + 10_000;
    var lost = false;
    while (std.Io.Clock.awake.now(testing.io).toMilliseconds() < deadline) {
        if (shared.take()) |event| {
            switch (event.kind) {
                .called => |called| if (called.call == handle) {
                    try testing.expectEqual(engine.Outcome.lost, called.outcome);
                    lost = called.maybe_ran;
                },
                else => {},
            }
            if (lost) break;
        } else {
            testing.io.sleep(.fromMilliseconds(10), .awake) catch {};
        }
    }
    try testing.expect(lost);
}

test "a refused call ends as never run, and the other calls stay in flight" {
    const alloc = testing.allocator;
    const home = try shortHome(alloc, "refcall");
    defer {
        removeTestDir(home);
        alloc.free(home);
    }
    const run = try std.Io.Dir.path.join(alloc, &.{ home, owner.run_dir_name });
    defer alloc.free(run);
    try std.Io.Dir.cwd().createDir(testing.io, run, .fromMode(0o700));
    const path = try std.Io.Dir.path.join(alloc, &.{ home, owner.run_dir_name, owner.socket_name });
    defer alloc.free(path);
    var stop: std.Io.Event = .unset;
    const thread = try std.Thread.spawn(.{}, welcomingOwner, .{ testing.io, path, &stop });
    var joined = false;
    defer if (!joined) {
        stop.set(testing.io);
        thread.join();
    };
    const socket = try waitForSocket(alloc, home);
    alloc.free(socket);

    var woken: u8 = 0;
    var shared = try sharedFor(alloc, home, &woken);
    defer shared.deinit();
    const argv = [_][]const u8{"true"};
    try shared.add("fake", .{ .name = "fake", .transport = .{ .stdio = .{ .argv = &argv } } });
    const key = shared.slots.items[0].key;

    const first = try shared.call("fake", "slow", "{}");
    const second = try shared.call("fake", "slow", "{}");
    try testing.expectEqual(@as(usize, 2), shared.calls.count());

    var arena: std.heap.ArenaAllocator = .init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const refused: wire.OwnerMessage = .{ .refused = .{ .reason = .too_many_calls, .key = key, .call = sharedId(first).? } };
    try feedOwner(&shared, a, refused);
    const ended = try takeCalled(&shared, "fake", first);
    try testing.expectEqual(engine.Outcome.transport_failed, ended.kind.called.outcome);
    try testing.expect(!ended.kind.called.maybe_ran);
    try testing.expect(!ended.kind.called.timed_out);
    try testing.expect(ended.kind.called.answer == null);

    try testing.expectEqual(@as(usize, 1), shared.calls.count());
    try testing.expect(shared.calls.get(sharedId(second).?) != null);
    const answered: wire.OwnerMessage = .{ .called = .{
        .id = sharedId(second).?,
        .outcome = .result,
        .maybe_ran = true,
        .timed_out = false,
    } };
    try feedOwner(&shared, a, answered);
    const done = try takeCalled(&shared, "fake", second);
    try testing.expectEqual(engine.Outcome.result, done.kind.called.outcome);
    try testing.expectEqual(@as(usize, 0), shared.calls.count());

    try testing.expect(shared.slots.items[0].registered);
    try testing.expect(!shared.slots.items[0].refused);
    try testing.expect(shared.nextRefused() == null);

    stop.set(testing.io);
    thread.join();
    joined = true;
}

test "an fx home whose socket path is too long cannot share" {
    const long = "/tmp/xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx/home";
    var woken: u8 = 0;
    try testing.expectError(error.SharingUnavailable, sharedFor(testing.allocator, long, &woken));
}
