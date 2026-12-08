const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const builtin = @import("builtin");
const build_options = @import("build_options");
const observation = @import("../agent/runtime/observation.zig");
const mcp = @import("../../mcp/mcp.zig");
const process_door = @import("process_door.zig");
const tls_roots = @import("../shared/tls_roots.zig");
const mcp_contract = @import("../mcp/mcp_contract.zig");
const io_mod = @import("../shared/io.zig");
const host_target = @import("../hosts/target.zig");
const mods = if (build_options.libfx) struct {} else @import("../mods/mods.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const net_proxy = @import("../shared/net_proxy.zig");
const text_utils = @import("../shared/text_utils.zig");
const url_opener = @import("../hosts/url_opener.zig");
const secret = @import("../auth/secret.zig");
const config = @import("config.zig");
const credentials = @import("credentials.zig");
const kept_sign_outs = @import("kept_sign_outs.zig");
const login_words = @import("login_words.zig");
const sign_in_events = @import("sign_in_events.zig");
const loopback = @import("login.zig");
const elicitation = @import("../mcp/elicitation.zig");
const core_mrtr = @import("../mcp/mrtr.zig");
const tool_mcp_runtime = @import("../tooling/tool_mcp_runtime.zig");
const json_decode = @import("../shared/json_decode.zig");
const json_depth = @import("../shared/json_depth.zig");
const shared_servers = @import("shared_servers.zig");
const dropped_tools = @import("dropped_tools.zig");
const share_key = @import("share_key.zig");

const Allocator = std.mem.Allocator;
const engine = mcp.engine;

const login_timeout_ms: i64 = 5 * 60 * 1000;
const confirm_wait_ms: i64 = 45 * 1000;
const refusal_pickup_ms: i64 = 30 * 1000;
const idle_wait_ms: u32 = 1000;
const revoke_wait_ms: i64 = 2000;
const refresh_answer_ms: i64 = (@FieldType(mcp.engine.Options, "timeouts"){}).refresh_ms;
const refresh_retry_ms: u32 = 20;

pub fn signalServersForExit() void {
    if (comptime host_target.is_wasm) return;
    mcp.stdio.signalAllForExit(io_mod.getIo());
}

var retiring: std.atomic.Value(u32) = .init(0);
const retiring_wait_ms: u32 = 50;

fn retireStarted() void {
    _ = retiring.fetchAdd(1, .acq_rel);
}

pub fn retireEnded() void {
    _ = retiring.fetchSub(1, .acq_rel);
}

const retire_poll_ms: u32 = 5;

pub fn waitRetired() void {
    while (retiring.load(.acquire) != 0) io_mod.sleep(@as(u64, retire_poll_ms) * std.time.ns_per_ms);
}

pub fn retiredGoneWithin(limit_ms: u32) bool {
    if (!builtin.is_test) @compileError("retiredGoneWithin is for tests");
    var waited: u32 = 0;
    while (retiring.load(.acquire) != 0) : (waited += retire_poll_ms) {
        if (waited >= limit_ms) return false;
        io_mod.sleep(@as(u64, retire_poll_ms) * std.time.ns_per_ms);
    }
    return true;
}

pub const State = enum {
    idle,
    connecting,
    ready,
    retrying,
    failed,
    disabled,
    waiting_for_approval,
    rejected,
    unsupported,
    missing_env,
    invalid_env,
};

pub const Status = struct {
    name: []const u8,
    source: mcp_contract.ConfigSource,
    mod_name: ?[]const u8 = null,
    transport: mcp_contract.McpTransport,
    state: State,
    version: ?[]const u8 = null,
    tools: usize = 0,
    last_error: ?[]const u8 = null,
    tools_error: ?[]const u8 = null,
    tools_unavailable: u16 = 0,
    tools_pending: bool = false,
    dropped: mcp.tools.Dropped = .{},
    needs_login: bool = false,
    signed_in: bool = false,
    signing_in: bool = false,
    reason: login_words.Reason = .{},
    missing: ?[]const u8 = null,
    instructions: ?[]const u8 = null,
};

pub const Tool = struct { name: []const u8, raw: []const u8 };

pub const Logout = struct {
    kept: ?anyerror = null,
    revocation: Revocation = .none,
    retry_later: bool = false,

    pub const Revocation = enum {
        none,
        confirmed,
        unconfirmed,
    };
};

pub const ToolsResult = union(enum) {
    tools: []Tool,
    needs_login,
    failed: []const u8,
    unknown_server,
};

pub const CallResult = union(enum) {
    result: struct { content: []const u8, structured: ?[]const u8, is_error: bool },
    failure: struct { code: i64, message: []const u8, data: ?[]const u8 = null },
    ended: struct { outcome: engine.Outcome, maybe_ran: bool, timed_out: bool, why: ?[]const u8 = null },
    unknown_server,
};

pub const Question = struct {
    server: []const u8,
    input_requests_json: []const u8,
    requests: []const core_mrtr.RawRequest = &.{},
    version: ?[]const u8,
    url_wait: ?*const tool_mcp_runtime.LegacyUrlCompletionSignal = null,
};

pub const Asker = struct {
    context: *anyopaque,
    ask: *const fn (context: *anyopaque, alloc: Allocator, question: Question) anyerror!?[]u8,
};

pub const Notice = union(enum) {
    authorize: struct { server: []const u8, url: []const u8 },
    signed_in: []const u8,
    signed_in_unchecked: []const u8,
    sign_in_failed: struct { server: []const u8, reason: []const u8 },
    needs_login: []const u8,
    not_saved: struct { server: []const u8, reason: []const u8 },
};

pub const Notify = struct {
    context: *anyopaque,
    notice: *const fn (context: *anyopaque, notice: Notice) void,
};

const LibfxNone = struct {};
pub const ModPinsArg = if (build_options.libfx) LibfxNone else ?*mods.ModPins;
pub const ModsRootArg = if (build_options.libfx) LibfxNone else ?[]const u8;

pub const Options = struct {
    client_version: []const u8,
    credentials: union(enum) { detect: []const u8, store: credentials.Store },
    workspace_root: []const u8 = "",
    notify: ?Notify = null,
    questions: elicitation.Capabilities = .{},
    url_completions: ?tool_mcp_runtime.LegacyUrlCompletionSink = null,
    slash_commands: bool = false,
    idle_ms: u32 = 0,
    share: ?Share = null,
    mod_pins: ModPinsArg = if (build_options.libfx) .{} else null,
    mods_root: ModsRootArg = if (build_options.libfx) .{} else null,
};

pub const Share = struct {
    fx_home: []const u8,
    spawn_owner: bool = true,
};

pub const Error = Allocator.Error || error{
    UnknownServer,
    NotHttp,
    Held,
    NotSigningIn,
    Stopped,
    Cancelled,
    TerminalHungUp,
    Failed,
    ServerFull,
    CredentialStoreUnreadable,
    CallbackPortInUse,
};

const PendingLogout = struct {
    server: usize,
    request: *Request,
    deadline_ms: i64,
    kept: ?KeptSignOut = null,
};

const KeptSignOut = struct {
    token: []u8,
    lease: kept_sign_outs.Lease,

    fn deinit(k: KeptSignOut, gpa: Allocator) void {
        secret.zeroAndFree(gpa, k.token);
    }
};

const Request = struct {
    observation: ?observation.McpCall = null,
    kind: Kind,
    alloc: Allocator,
    done: std.Io.Event = .unset,
    result: Outcome = .none,
    owned: bool = false,
    owned_url: ?[]u8 = null,
    asker: ?Asker = null,
    progress: ?mcp_contract.ProgressSink = null,
    note: ?mcp_contract.Progress = null,
    question: ?Pending = null,
    logout_kept: ?anyerror = null,
    logout_revocation: Logout.Revocation = .none,
    logout_retry_later: bool = false,
    logout_failed_lease: kept_sign_outs.FailedLease = .hold,
    declined: bool = false,
    urls: std.ArrayList(UrlNeed) = .empty,
    url_phase: enum { none, consent, waiting } = .none,
    url_server: usize = 0,
    url_failure: ?CallResult = null,
    url_signal: tool_mcp_runtime.LegacyUrlCompletionSignal = .{},

    const Kind = union(enum) {
        tools: []const u8,
        need: []const u8,
        call: struct { server: []const u8, tool: []const u8, arguments: ?[]const u8 },
        cancel: *Request,
        login: struct { server: []const u8, open_browser: bool },
        finish_login: struct { server: []const u8, url: []const u8 },
        logout: []const u8,
        pick_up,
        answer: struct { pending: Pending, json: ?[]u8, hung_up: bool = false },
        reload: struct {
            configs: []const mcp_contract.McpServerConfig,
            inherited: *const std.process.Environ.Map,
            mod_pins: ModPinsArg = if (build_options.libfx) .{} else null,
            mods_root: ModsRootArg = if (build_options.libfx) .{} else null,
        },

        fn mayStart(k: Kind) bool {
            return switch (k) {
                .tools, .need, .call, .login, .finish_login, .pick_up => true,
                .cancel, .logout, .answer, .reload => false,
            };
        }

        fn starts(k: Kind) ?[]const u8 {
            return switch (k) {
                .tools => |name| name,
                .need => |name| name,
                .call => |c| c.server,
                .login => |l| l.server,
                .finish_login => |f| f.server,
                .pick_up, .cancel, .logout, .answer, .reload => null,
            };
        }
    };

    const Outcome = union(enum) {
        none,
        ok,
        failed: Error,
        tools: ToolsResult,
        call: CallResult,
        reloaded: Reloaded,
    };
};

const Pending = struct {
    name: []const u8,
    server: u64,
    json: []u8,
    version: ?[]u8,
    reply: union(enum) {
        input: struct { call: engine.Handle, requests: []core_mrtr.RawRequest, bytes: []u8 },
        elicit: mcp.core.elicitation.Id,
        url_consent: *Request,
        url_wait: *Request,
    },

    fn deinit(p: *Pending, gpa: Allocator) void {
        gpa.free(p.json);
        if (p.version) |v| gpa.free(v);
        switch (p.reply) {
            .input => |input| {
                gpa.free(input.requests);
                gpa.free(input.bytes);
            },
            .elicit, .url_consent, .url_wait => {},
        }
        p.* = undefined;
    }
};

const UrlNeed = struct {
    id: mcp.core.elicitation.Id,
    params: []u8,
    seen: bool = false,
    dropped: bool = false,
};

const url_elicitation_required: i64 = -32042;

const Login = struct {
    runtime: *Runtime,
    server: usize,
    name: []const u8,
    listener: loopback.Listener,
    group: std.Io.Group = .init,
    deadline_ms: i64,
    open_browser: bool,
    callback: ?[]u8 = null,
    url: ?[]u8 = null,
    confirming: bool = false,
};

const SignInEnd = union(enum) { accepted, unchecked, refused: login_words.Reason };

pub const Reloaded = struct {
    kept: []const bool,
    dropped: bool,
};

pub const Runtime = struct {
    gpa: Allocator,
    io: std.Io,
    options: Options,
    arena: std.heap.ArenaAllocator,
    resolved: config.Resolved,
    engine: engine.Engine,
    shared: ?shared_servers.Shared = null,
    flags: []Flags,
    ids: []u64,
    next_id: u64 = 1,
    tools_epochs: []std.atomic.Value(u64),
    holding: bool = false,
    thread: ?std.Thread = null,
    retired: std.atomic.Value(bool) = .init(false),

    mutex: std.Io.Mutex = .init,
    queue: std.ArrayList(*Request) = .empty,
    stopping: bool = false,
    active: std.atomic.Value(u32) = .init(0),
    snapshot: []Status = &.{},
    snapshot_arena: std.heap.ArenaAllocator,
    credentials_restored: std.Io.Event = .unset,
    store_unread: ?anyerror = null,

    calls: std.AutoHashMapUnmanaged(engine.Handle, *Request) = .empty,
    tool_waiters: std.ArrayList(struct { server: usize, request: *Request }) = .empty,
    logins: std.ArrayList(*Login) = .empty,
    url_questions: std.ArrayList(struct { server: usize, slot: u8, id: []u8 }) = .empty,
    required: std.ArrayList(struct { server: usize, need: UrlNeed }) = .empty,
    held: std.ArrayList(*Request) = .empty,
    logouts: std.ArrayList(PendingLogout) = .empty,
    refreshes: std.ArrayList(Refresh) = .empty,
    finished: std.ArrayList(*Request) = .empty,
    pin_tracker: PinTracker = .{},

    const PinTracker = if (build_options.libfx) struct {
        fn deinit(_: *@This(), _: Allocator) void {}
        fn releaseAll(_: *@This(), _: Allocator, _: bool) void {}
        fn onSlotDestroyed(_: *@This(), _: Allocator, _: u64) void {}
        fn prepare(_: *@This(), _: Allocator, _: std.Io, _: ModPinsArg, _: ModsRootArg, _: []mcp.engine.Config, _: []const usize, _: []const config.Server, _: ?*const mcp.engine.Engine) !void {}
        fn rollback(_: *@This(), _: Allocator) void {}
        fn commit(_: *@This(), _: Allocator, _: ModPinsArg) void {}
    } else struct {
        io: std.Io = undefined,
        mods_root: ?[]u8 = null,
        held_versions: std.ArrayList(HeldVersion) = .empty,
        slot_tags: std.ArrayList(SlotTag) = .empty,
        next_tag: u64 = 1,
        staged_tags_start: usize = 0,
        staged_root: ?[]u8 = null,

        const HeldVersion = struct {
            pin: mods.Pin,
            in_list: bool = false,
            slots: usize = 0,
        };

        const SlotTag = struct {
            tag: u64,
            mod_name: []u8,
            token: [mods.pins.token_hex_bytes]u8,
        };

        fn deinit(pt: *@This(), gpa: Allocator) void {
            pt.rollback(gpa);
            for (pt.slot_tags.items) |st| gpa.free(st.mod_name);
            pt.slot_tags.deinit(gpa);
            for (pt.held_versions.items) |*hv| hv.pin.release(gpa, pt.io);
            pt.held_versions.deinit(gpa);
            if (pt.mods_root) |root| gpa.free(root);
            pt.* = .{};
        }

        fn releaseAll(pt: *@This(), gpa: Allocator, collect: bool) void {
            for (pt.held_versions.items) |*hv| hv.in_list = false;
            pt.sweepUnused(gpa, collect);
        }

        fn prepare(
            pt: *@This(),
            gpa: Allocator,
            io: std.Io,
            next_pins_opt: ?*mods.ModPins,
            next_mods_root: ?[]const u8,
            local_configs: []mcp.engine.Config,
            local_servers: []const usize,
            resolved_servers: []const config.Server,
            existing_engine: ?*const mcp.engine.Engine,
        ) Allocator.Error!void {
            pt.io = io;
            pt.staged_tags_start = pt.slot_tags.items.len;
            errdefer pt.rollback(gpa);

            if (next_mods_root) |root| {
                if (pt.mods_root == null or !std.mem.eql(u8, pt.mods_root.?, root)) {
                    pt.staged_root = try gpa.dupe(u8, root);
                }
            }

            if (next_pins_opt) |np| {
                try pt.held_versions.ensureUnusedCapacity(gpa, np.pins.len);
                for (local_configs, local_servers) |*c, j| {
                    if (resolved_servers[j].source != .mod or c.transport != .stdio) continue;
                    if (existing_engine) |eng| if (eng.keeps(c.*)) continue;
                    const mod_name = resolved_servers[j].mod_name orelse continue;
                    const pin_entry = for (np.pins) |p| {
                        if (std.mem.eql(u8, p.name, mod_name)) break p;
                    } else continue;
                    const tag = pt.next_tag;
                    const owned_name = try gpa.dupe(u8, mod_name);
                    errdefer gpa.free(owned_name);
                    try pt.slot_tags.append(gpa, .{
                        .tag = tag,
                        .mod_name = owned_name,
                        .token = pin_entry.token,
                    });
                    c.host_tag = tag;
                    pt.next_tag += 1;
                }
            }
        }

        fn rollback(pt: *@This(), gpa: Allocator) void {
            if (pt.staged_root) |root| {
                gpa.free(root);
                pt.staged_root = null;
            }
            while (pt.slot_tags.items.len > pt.staged_tags_start) {
                const st = pt.slot_tags.pop().?;
                gpa.free(st.mod_name);
            }
        }

        fn commit(pt: *@This(), gpa: Allocator, next_pins_opt: ?*mods.ModPins) void {
            if (pt.staged_root) |root| {
                if (pt.mods_root) |old| gpa.free(old);
                pt.mods_root = root;
                pt.staged_root = null;
            }
            for (pt.held_versions.items) |*hv| hv.in_list = false;
            if (next_pins_opt) |np| {
                for (np.pins) |*p| {
                    if (pt.findHeld(p.name, &p.token)) |hv| {
                        hv.in_list = true;
                        p.release(gpa, np.io);
                    } else {
                        pt.held_versions.appendAssumeCapacity(.{
                            .pin = p.*,
                            .in_list = true,
                            .slots = 0,
                        });
                    }
                }
                if (np.pins.len > 0) gpa.free(np.pins);
                for (np.problems) |msg| gpa.free(msg);
                if (np.problems.len > 0) gpa.free(np.problems);
                if (np.resolved_root) |rr| gpa.free(rr);
                np.* = .{};
            }
            for (pt.slot_tags.items[pt.staged_tags_start..]) |st| {
                if (pt.findHeld(st.mod_name, &st.token)) |hv| hv.slots += 1;
            }
            pt.staged_tags_start = pt.slot_tags.items.len;
            pt.sweepUnused(gpa, true);
        }

        fn onSlotDestroyed(pt: *@This(), gpa: Allocator, tag: u64) void {
            if (tag == 0) return;
            const idx = for (pt.slot_tags.items, 0..) |st, i| {
                if (st.tag == tag) break i;
            } else return;
            const st = pt.slot_tags.swapRemove(idx);
            defer gpa.free(st.mod_name);
            if (pt.findHeld(st.mod_name, &st.token)) |hv| {
                if (hv.slots > 0) hv.slots -= 1;
            }
            pt.sweepUnused(gpa, true);
        }

        fn findHeld(pt: *@This(), mod_name: []const u8, token: *const [mods.pins.token_hex_bytes]u8) ?*HeldVersion {
            for (pt.held_versions.items) |*hv| {
                if (std.mem.eql(u8, hv.pin.name, mod_name) and std.mem.eql(u8, &hv.pin.token, token)) return hv;
            }
            return null;
        }

        fn sweepUnused(pt: *@This(), gpa: Allocator, collect: bool) void {
            const bg_alloc = std.heap.c_allocator;
            var names: std.ArrayList([]u8) = .empty;
            var cleanup_ok = collect and pt.mods_root != null;

            var i: usize = 0;
            while (i < pt.held_versions.items.len) {
                const hv = &pt.held_versions.items[i];
                if (hv.in_list or hv.slots > 0) {
                    i += 1;
                    continue;
                }
                var removed = pt.held_versions.swapRemove(i);
                if (cleanup_ok) {
                    const seen = for (names.items) |existing| {
                        if (std.mem.eql(u8, existing, removed.pin.name)) break true;
                    } else false;
                    if (!seen) {
                        if (bg_alloc.dupe(u8, removed.pin.name)) |name_copy| {
                            names.append(bg_alloc, name_copy) catch {
                                bg_alloc.free(name_copy);
                                cleanup_ok = false;
                            };
                        } else |_| {
                            cleanup_ok = false;
                        }
                    }
                }
                removed.pin.release(gpa, pt.io);
            }

            if (!cleanup_ok or names.items.len == 0) {
                for (names.items) |n| bg_alloc.free(n);
                names.deinit(bg_alloc);
                if (collect and pt.mods_root != null and !cleanup_ok) {
                    debug_trace.logf("mods", "mod cleanup not started: out of memory; the next change of the mod collects", .{});
                }
                return;
            }
            const root_copy = bg_alloc.dupe(u8, pt.mods_root.?) catch {
                for (names.items) |n| bg_alloc.free(n);
                names.deinit(bg_alloc);
                debug_trace.logf("mods", "mod cleanup not started: out of memory; the next change of the mod collects", .{});
                return;
            };
            const owned_names = names.toOwnedSlice(bg_alloc) catch {
                bg_alloc.free(root_copy);
                for (names.items) |n| bg_alloc.free(n);
                names.deinit(bg_alloc);
                debug_trace.logf("mods", "mod cleanup not started: out of memory; the next change of the mod collects", .{});
                return;
            };
            mods.mod_pins.collectDetached(bg_alloc, root_copy, owned_names, mods.realModPinsOps());
        }
    };

    const Flags = struct {
        needs_login: bool = false,
        signed_in: bool = false,
        tried: ?[32]u8 = null,
        not_saved: bool = false,
        relisting: bool = false,
        login: login_words.Held = .{},
        refused_new_ms: ?i64 = null,
        read_here: dropped_tools.Reading = .{},
        dropped_key: ?u64 = null,
    };

    const Refresh = struct {
        server: usize,
        lock: ?credentials.Store.Locked = null,
        sent: bool = false,
        started_ms: i64,
    };

    pub fn start(
        r: *Runtime,
        gpa: Allocator,
        io: std.Io,
        configs: []const mcp_contract.McpServerConfig,
        inherited: *const std.process.Environ.Map,
        options: Options,
    ) !void {
        return r.startOwner(gpa, io, configs, inherited, options, true);
    }

    fn startOwner(
        r: *Runtime,
        gpa: Allocator,
        io: std.Io,
        configs: []const mcp_contract.McpServerConfig,
        inherited: *const std.process.Environ.Map,
        options: Options,
        comptime owner_thread: bool,
    ) !void {
        r.* = .{
            .gpa = gpa,
            .io = io,
            .options = options,
            .arena = .init(gpa),
            .resolved = undefined,
            .engine = undefined,
            .flags = &.{},
            .ids = &.{},
            .tools_epochs = &.{},
            .snapshot_arena = .init(gpa),
        };
        errdefer r.arena.deinit();
        errdefer r.snapshot_arena.deinit();
        const arena = r.arena.allocator();
        r.options.workspace_root = try arena.dupe(u8, options.workspace_root);
        r.options.credentials = switch (options.credentials) {
            .detect => |home| .{ .detect = try arena.dupe(u8, home) },
            .store => |store| .{ .store = .{
                .home = try arena.dupe(u8, store.home),
                .backend = store.backend,
            } },
        };
        var scratch: std.heap.ArenaAllocator = .init(gpa);
        defer scratch.deinit();
        const resolved = try config.resolve(scratch.allocator(), configs, inherited, r.options.workspace_root, io_mod.homeDir());
        const n = resolved.servers.len;
        const routing = r.options.share != null;
        const kept_engine: []mcp.engine.Config = if (routing) try config.keepEngineConfigs(arena, resolved.engine) else try arena.alloc(mcp.engine.Config, 0);
        r.resolved = .{ .servers = try config.keepServers(arena, resolved.servers, &.{}), .shared = try arena.dupe(bool, resolved.shared), .engine = &.{}, .engine_server = &.{} };
        r.flags = try gpa.alloc(Flags, n);
        errdefer gpa.free(r.flags);
        for (r.flags) |*f| f.* = .{};
        r.ids = try gpa.alloc(u64, n);
        errdefer gpa.free(r.ids);
        for (r.ids) |*id| id.* = r.newId();
        r.tools_epochs = try gpa.alloc(std.atomic.Value(u64), n);
        errdefer gpa.free(r.tools_epochs);
        for (r.tools_epochs) |*e| e.* = .init(0);
        if (r.options.share) |share| {
            r.options.share = .{ .fx_home = try arena.dupe(u8, share.fx_home), .spawn_owner = share.spawn_owner };
            r.shared = shared_servers.Shared.init(.{
                .io = io,
                .gpa = gpa,
                .fx_home = r.options.share.?.fx_home,
                .spawn_owner = share.spawn_owner,
                .ask_form = options.questions.form,
                .ask_url = options.questions.url,
                .wake = .{ .context = r, .wake = wakeEngine },
            }) catch |err| blk: {
                debug_trace.logf("mcp", "MCP servers run in this session reason={s}", .{@errorName(err)});
                break :blk null;
            };
        }
        errdefer if (r.shared) |*s| s.deinit();
        if (r.shared) |*s| for (kept_engine, resolved.engine_server) |c, i| {
            if (!resolved.shared[i]) continue;
            try s.add(r.resolved.servers[i].name, c);
        };
        var local_engine: std.ArrayList(mcp.engine.Config) = .empty;
        defer local_engine.deinit(scratch.allocator());
        var local_servers: std.ArrayList(usize) = .empty;
        defer local_servers.deinit(scratch.allocator());
        if (routing) {
            const on_owner = r.shared != null;
            for (kept_engine, resolved.engine_server) |c, i| {
                if (on_owner and resolved.shared[i]) continue;
                try local_engine.append(scratch.allocator(), c);
                try local_servers.append(scratch.allocator(), i);
            }
            r.resolved.engine = try arena.dupe(mcp.engine.Config, local_engine.items);
            r.resolved.engine_server = try arena.dupe(usize, local_servers.items);
        } else {
            try local_engine.appendSlice(scratch.allocator(), resolved.engine);
            r.resolved.engine_server = try arena.dupe(usize, resolved.engine_server);
        }
        try r.pin_tracker.prepare(gpa, io, options.mod_pins, options.mods_root, local_engine.items, r.resolved.engine_server, r.resolved.servers, null);
        errdefer r.pin_tracker.deinit(gpa);
        const proxies = net_proxy.proxies();
        try r.engine.init(io, gpa, .{ .context = r, .prepare_tls = &tls_roots.prepareAnyClient, .allow = allow, .log = log, .slot_destroyed = onSlotDestroyed, .proxy = .{ .http = proxies.http, .https = proxies.https, .request = net_proxy.open }, .spawner = process_door.spawner }, .{
            .client = .{ .info = .{ .name = "fx", .version = options.client_version }, .capabilities = declaredCapabilities(options.questions) },
            .gate = mcp.core.engine.limitsFor(options.idle_ms),
            .judge = dropped_tools.judge(&r.gpa),
        }, local_engine.items);
        errdefer r.engine.deinit();
        r.pin_tracker.commit(gpa, options.mod_pins);
        try r.publish();
        if (owner_thread) r.thread = try std.Thread.spawn(.{}, run, .{r});
    }

    pub fn retire(r: *Runtime) void {
        if (!r.retired.swap(true, .acq_rel)) retireStarted();
    }

    fn waitsForRetired(r: *const Runtime) bool {
        return !r.retired.load(.acquire) and retiring.load(.acquire) != 0;
    }

    pub fn deinit(r: *Runtime) void {
        if (r.teardown()) retireEnded();
    }

    pub fn teardown(r: *Runtime) bool {
        r.mutex.lockUncancelable(r.io);
        r.stopping = true;
        r.mutex.unlock(r.io);
        r.engine.wake();
        if (r.thread) |t| t.join() else if (builtin.is_test) r.shutdown();
        while (r.active.load(.acquire) != 0) std.Io.sleep(r.io, .fromMilliseconds(1), .awake) catch {};
        r.queue.deinit(r.gpa);
        r.calls.deinit(r.gpa);
        r.tool_waiters.deinit(r.gpa);
        r.logins.deinit(r.gpa);
        for (r.logouts.items) |l| if (l.kept) |kept| kept.deinit(r.gpa);
        r.logouts.deinit(r.gpa);
        r.refreshes.deinit(r.gpa);
        for (r.url_questions.items) |q| r.gpa.free(q.id);
        r.url_questions.deinit(r.gpa);
        for (r.required.items) |q| r.gpa.free(q.need.params);
        r.required.deinit(r.gpa);
        r.held.deinit(r.gpa);
        r.finished.deinit(r.gpa);
        r.gpa.free(r.flags);
        r.gpa.free(r.ids);
        r.gpa.free(r.tools_epochs);
        r.snapshot_arena.deinit();
        r.arena.deinit();
        r.pin_tracker.deinit(r.gpa);
        const was_retired = r.retired.load(.acquire);
        r.* = undefined;
        return was_retired;
    }

    pub fn statuses(r: *Runtime, alloc: Allocator) Allocator.Error![]Status {
        _ = r.active.fetchAdd(1, .acq_rel);
        defer _ = r.active.fetchSub(1, .acq_rel);
        r.credentials_restored.waitUncancelable(r.io);
        return r.statusesNow(alloc);
    }

    pub fn statusesNow(r: *Runtime, alloc: Allocator) Allocator.Error![]Status {
        _ = r.active.fetchAdd(1, .acq_rel);
        defer _ = r.active.fetchSub(1, .acq_rel);
        r.mutex.lockUncancelable(r.io);
        defer r.mutex.unlock(r.io);
        const out = try alloc.alloc(Status, r.snapshot.len);
        for (r.snapshot, out) |s, *o| {
            o.* = s;
            o.name = try alloc.dupe(u8, s.name);
            if (s.mod_name) |m| o.mod_name = try alloc.dupe(u8, m);
            if (s.version) |v| o.version = try alloc.dupe(u8, v);
            if (s.last_error) |e| o.last_error = try alloc.dupe(u8, e);
            if (s.tools_error) |t| o.tools_error = try alloc.dupe(u8, t);
            if (s.missing) |m| o.missing = try alloc.dupe(u8, m);
            if (s.instructions) |t| o.instructions = try alloc.dupe(u8, t);
            o.reason = try login_words.copy(alloc, s.reason);
        }
        return out;
    }

    pub fn refusedLogin(r: *Runtime, alloc: Allocator, name: []const u8) Allocator.Error!?[]const u8 {
        _ = r.active.fetchAdd(1, .acq_rel);
        defer _ = r.active.fetchSub(1, .acq_rel);
        r.mutex.lockUncancelable(r.io);
        defer r.mutex.unlock(r.io);
        for (r.snapshot) |s| if (std.mem.eql(u8, s.name, name)) {
            if (!s.needs_login or s.reason.kind != .login_refused) return null;
            return try alloc.dupe(u8, s.last_error orelse return null);
        };
        return null;
    }

    pub fn instructions(r: *Runtime, alloc: Allocator, name: []const u8) Allocator.Error!?[]const u8 {
        _ = r.active.fetchAdd(1, .acq_rel);
        defer _ = r.active.fetchSub(1, .acq_rel);
        r.mutex.lockUncancelable(r.io);
        defer r.mutex.unlock(r.io);
        for (r.snapshot) |s| if (std.mem.eql(u8, s.name, name)) {
            const text = s.instructions orelse return null;
            return try alloc.dupe(u8, text);
        };
        return null;
    }

    pub fn toolsEpoch(r: *Runtime, name: []const u8) u64 {
        r.mutex.lockUncancelable(r.io);
        defer r.mutex.unlock(r.io);
        const i = r.serverIndex(name) orelse return 0;
        return r.tools_epochs[i].load(.acquire);
    }

    pub fn servers(r: *Runtime) []const config.Server {
        r.mutex.lockUncancelable(r.io);
        defer r.mutex.unlock(r.io);
        return r.resolved.servers;
    }

    pub fn tools(r: *Runtime, alloc: Allocator, server: []const u8, cancel: ?*const std.atomic.Value(bool)) Error!ToolsResult {
        var req: Request = .{ .kind = .{ .tools = server }, .alloc = alloc };
        try r.submit(&req, cancel);
        return switch (req.result) {
            .tools => |t| t,
            .failed => |err| err,
            else => unreachable,
        };
    }

    pub fn prepare(r: *Runtime, name: []const u8) Error!void {
        const req = try r.gpa.create(Request);
        req.* = .{ .kind = .{ .need = name }, .alloc = r.gpa, .owned = true };
        r.post(req) catch |err| {
            r.gpa.destroy(req);
            return err;
        };
    }

    pub fn reload(r: *Runtime, configs: []const mcp_contract.McpServerConfig, inherited: *const std.process.Environ.Map) Error!Reloaded {
        return r.reloadWithPins(configs, inherited, if (build_options.libfx) .{} else null, if (build_options.libfx) .{} else null);
    }

    pub fn reloadWithPins(
        r: *Runtime,
        configs: []const mcp_contract.McpServerConfig,
        inherited: *const std.process.Environ.Map,
        mod_pins: ModPinsArg,
        mods_root: ModsRootArg,
    ) Error!Reloaded {
        var req: Request = .{ .kind = .{ .reload = .{ .configs = configs, .inherited = inherited, .mod_pins = mod_pins, .mods_root = mods_root } }, .alloc = r.gpa };
        try r.submit(&req, null);
        return switch (req.result) {
            .reloaded => |done| done,
            .failed => |err| err,
            else => unreachable,
        };
    }

    pub fn call(
        r: *Runtime,
        alloc: Allocator,
        server: []const u8,
        tool: []const u8,
        arguments: ?[]const u8,
        cancel: ?*const std.atomic.Value(bool),
        asker: ?Asker,
    ) Error!CallResult {
        return r.callObserved(alloc, server, tool, arguments, cancel, asker, null, null);
    }

    pub fn callObserved(r: *Runtime, alloc: Allocator, server: []const u8, tool: []const u8, arguments: ?[]const u8, cancel: ?*const std.atomic.Value(bool), asker: ?Asker, progress: ?mcp_contract.ProgressSink, observed: ?observation.McpCall) Error!CallResult {
        var req: Request = .{ .kind = .{ .call = .{ .server = server, .tool = tool, .arguments = arguments } }, .alloc = alloc, .asker = asker, .progress = progress, .observation = observed };
        try r.submit(&req, cancel);
        return switch (req.result) {
            .call => |c| c,
            .failed => |err| err,
            else => unreachable,
        };
    }

    pub fn login(r: *Runtime, server: []const u8, open_browser: bool) Error!void {
        var req: Request = .{ .kind = .{ .login = .{ .server = server, .open_browser = open_browser } }, .alloc = r.gpa };
        try r.submitOk(&req);
    }

    pub fn finishLogin(r: *Runtime, server: []const u8, url: []const u8) Error!void {
        var req: Request = .{ .kind = .{ .finish_login = .{ .server = server, .url = url } }, .alloc = r.gpa };
        try r.submitOk(&req);
    }

    pub fn logout(r: *Runtime, server: []const u8, failed_lease: kept_sign_outs.FailedLease) Error!Logout {
        var req: Request = .{ .kind = .{ .logout = server }, .alloc = r.gpa, .logout_failed_lease = failed_lease };
        try r.submitOk(&req);
        return .{ .kept = req.logout_kept, .revocation = req.logout_revocation, .retry_later = req.logout_retry_later };
    }

    pub fn pickUpLogins(r: *Runtime) Error!void {
        var req: Request = .{ .kind = .pick_up, .alloc = r.gpa };
        try r.submitOk(&req);
    }

    fn submitOk(r: *Runtime, req: *Request) Error!void {
        try r.submit(req, null);
        switch (req.result) {
            .ok => {},
            .failed => |err| return err,
            else => unreachable,
        }
    }

    fn submit(r: *Runtime, req: *Request, cancel: ?*const std.atomic.Value(bool)) Error!void {
        _ = r.active.fetchAdd(1, .acq_rel);
        defer _ = r.active.fetchSub(1, .acq_rel);
        const io = r.io;
        try r.post(req);
        var cancel_req: Request = .{ .kind = .{ .cancel = req }, .alloc = r.gpa };
        var cancel_tried = false;
        var cancel_sent = false;
        var hung_up = false;
        while (!req.done.isSet()) {
            req.done.waitTimeout(io, .{ .duration = .{ .raw = .fromMilliseconds(100), .clock = .awake } }) catch {};
            if (req.asker) |asker| {
                r.askWaiting(req, if (hung_up) null else asker) catch {
                    hung_up = true;
                };
            }
            if (req.progress) |sink| r.reportProgress(req, sink);
            const cancelled = if (cancel) |flag| flag.load(.acquire) else false;
            if (!cancel_tried and (hung_up or cancelled)) {
                cancel_tried = true;
                cancel_sent = if (r.post(&cancel_req)) |_| true else |err| blk: {
                    if (err != error.Stopped) debug_trace.logf("mcp", "MCP cancel not sent server={s} reason={s}", .{ req.kind.starts() orelse "none", dropReason(err) });
                    break :blk false;
                };
            }
        }
        if (cancel_sent) cancel_req.done.waitUncancelable(io);
        if (req.progress) |sink| r.reportProgress(req, sink);
        if (hung_up) return error.TerminalHungUp;
    }

    fn reportProgress(r: *Runtime, req: *Request, sink: mcp_contract.ProgressSink) void {
        r.mutex.lockUncancelable(r.io);
        const note = req.note orelse {
            r.mutex.unlock(r.io);
            return;
        };
        req.note = null;
        r.mutex.unlock(r.io);
        defer if (note.message) |m| r.gpa.free(m);
        sink.callback(sink.context, note);
    }

    fn askWaiting(r: *Runtime, req: *Request, asker: ?Asker) error{TerminalHungUp}!void {
        r.mutex.lockUncancelable(r.io);
        var pending = req.question orelse {
            r.mutex.unlock(r.io);
            return;
        };
        req.question = null;
        r.mutex.unlock(r.io);
        var scratch: std.heap.ArenaAllocator = .init(r.gpa);
        defer scratch.deinit();
        var hung_up = asker == null;
        var answer: ?[]u8 = null;
        if (asker) |a| {
            answer = a.ask(a.context, scratch.allocator(), .{
                .server = pending.name,
                .input_requests_json = pending.json,
                .requests = switch (pending.reply) {
                    .input => |input| input.requests,
                    else => &.{},
                },
                .version = pending.version,
                .url_wait = if (pending.reply == .url_wait) &req.url_signal else null,
            }) catch |err| blk: {
                debug_trace.logf("mcp", "MCP question not answered server={s} err={s}", .{ pending.name, @errorName(err) });
                if (err == error.TerminalHungUp) hung_up = true;
                break :blk null;
            };
        }
        const reply = r.gpa.create(Request) catch {
            debug_trace.logf("mcp", "MCP answer dropped server={s} reason=out of memory", .{pending.name});
            pending.deinit(r.gpa);
            if (hung_up) return error.TerminalHungUp;
            return;
        };
        reply.* = .{ .kind = .{ .answer = .{ .pending = pending, .json = null, .hung_up = hung_up } }, .alloc = r.gpa, .owned = true };
        if (answer) |text| reply.kind.answer.json = r.gpa.dupe(u8, text) catch blk: {
            debug_trace.logf("mcp", "MCP answer text dropped server={s} reason=out of memory", .{pending.name});
            break :blk null;
        };
        r.post(reply) catch |err| {
            debug_trace.logf("mcp", "MCP answer not queued server={s} reason={s}", .{ pending.name, dropReason(err) });
            r.finish(reply, .ok);
        };
        if (hung_up) return error.TerminalHungUp;
    }

    fn post(r: *Runtime, req: *Request) Error!void {
        r.mutex.lockUncancelable(r.io);
        defer r.mutex.unlock(r.io);
        if (r.stopping) return error.Stopped;
        try r.queue.append(r.gpa, req);
        r.engine.wake();
    }

    fn run(r: *Runtime) void {
        r.restoreCredentials();
        while (true) {
            const stopping = r.drain();
            r.flush();
            if (stopping) break;
            const event = r.engine.next(r.waitMs()) catch |err| {
                debug_trace.logf("mcp", "MCP engine step failed err={s}", .{@errorName(err)});
                std.Io.sleep(r.io, .fromMilliseconds(50), .awake) catch {};
                continue;
            };
            if (event) |e| r.onEvent(e) catch |err| {
                debug_trace.logf("mcp", "MCP event handling failed server={s} err={s}", .{ e.server, @errorName(err) });
            };
            if (r.shared) |*s| {
                while (s.take()) |e| {
                    r.onEvent(e) catch |err| debug_trace.logf("mcp", "MCP shared event handling failed server={s} err={s}", .{ e.server, @errorName(err) });
                }
                while (s.nextRefused()) |refused| {
                    defer r.gpa.free(refused);
                    r.runHere(refused) catch |err| {
                        debug_trace.logf("mcp", "MCP server not run in this session server={s} reason=owner refused it err={s}", .{ refused, @errorName(err) });
                        continue;
                    };
                    r.engine.needTools(refused) catch |err| {
                        debug_trace.logf("mcp", "MCP tool list not started server={s} err={s}", .{ refused, @errorName(err) });
                    };
                }
            }
            r.expireLogins();
            r.endLogouts();
            r.retryRefreshes();
            r.flush();
        }
        r.shutdown();
    }

    fn flush(r: *Runtime) void {
        r.publish() catch |err| debug_trace.logf("mcp", "MCP status not published err={s}", .{@errorName(err)});
        for (r.finished.items) |req| req.done.set(r.io);
        r.finished.clearRetainingCapacity();
    }

    fn drain(r: *Runtime) bool {
        r.holding = false;
        while (true) {
            r.mutex.lockUncancelable(r.io);
            const stopping = r.stopping;
            var taken = r.queue;
            r.queue = .empty;
            var after_reload = false;
            if (!stopping) {
                var batch = taken.items.len;
                for (taken.items, 0..) |req, k| if (req.kind == .reload) {
                    batch = k + 1;
                    break;
                };
                const retiring_now = r.waitsForRetired();
                var kept: usize = 0;
                for (taken.items[0..batch]) |req| {
                    const dropped_stopping = if (req.kind.starts()) |name| r.engine.stopping(name) else false;
                    if ((retiring_now and req.kind.mayStart()) or dropped_stopping) held: {
                        r.queue.append(r.gpa, req) catch break :held;
                        r.holding = true;
                        continue;
                    }
                    taken.items[kept] = req;
                    kept += 1;
                }
                const rest = taken.items[batch..];
                if (rest.len > 0) {
                    if (r.queue.appendSlice(r.gpa, rest)) |_| {
                        after_reload = true;
                    } else |_| {
                        @memmove(taken.items[kept..][0..rest.len], rest);
                        kept += rest.len;
                    }
                }
                taken.shrinkRetainingCapacity(kept);
            }
            r.mutex.unlock(r.io);
            defer taken.deinit(r.gpa);
            for (taken.items) |req| {
                if (stopping) {
                    if (req.owned) switch (req.kind) {
                        .answer => |a| debug_trace.logf("mcp", "MCP request dropped kind=answer server={s} reason=stopped", .{a.pending.name}),
                        .finish_login => |f| debug_trace.logf("mcp", "MCP request dropped kind=finish_login server={s} reason=stopped", .{f.server}),
                        else => {},
                    };
                    r.finish(req, .{ .failed = error.Stopped });
                    continue;
                }
                r.handle(req) catch |err| {
                    debug_trace.logf("mcp", "MCP request failed kind={s} err={s}", .{ @tagName(req.kind), @errorName(err) });
                    r.finish(req, .{ .failed = switch (err) {
                        error.OutOfMemory => error.OutOfMemory,
                        error.TooManyCalls => error.ServerFull,
                        else => error.Failed,
                    } });
                };
            }
            if (stopping or !after_reload) return stopping;
        }
    }

    fn unqueue(r: *Runtime, req: *Request) bool {
        r.mutex.lockUncancelable(r.io);
        defer r.mutex.unlock(r.io);
        for (r.queue.items, 0..) |queued, k| if (queued == req) {
            _ = r.queue.orderedRemove(k);
            return true;
        };
        return false;
    }

    fn handle(r: *Runtime, req: *Request) !void {
        switch (req.kind) {
            .tools => |name| {
                const i = r.serverIndex(name) orelse return r.finish(req, .{ .tools = .unknown_server });
                if (r.heldReason(req.alloc, i)) |why| return r.finish(req, .{ .tools = .{ .failed = try why } });
                if (r.flags[i].needs_login and r.loginFor(i) == null and !try r.pickUpLogin(i)) {
                    if (try r.unreadText(req.alloc, i)) |why| return r.finish(req, .{ .tools = .{ .failed = why } });
                    return r.finish(req, .{ .tools = .needs_login });
                }
                try r.tool_waiters.ensureUnusedCapacity(r.gpa, 1);
                try r.needToolsOf(r.resolved.servers[i].name);
                r.tool_waiters.appendAssumeCapacity(.{ .server = i, .request = req });
            },
            .pick_up => {
                for (r.flags, 0..) |f, i| if (f.needs_login) {
                    _ = try r.pickUpLogin(i);
                };
                r.finish(req, .ok);
            },
            .need => |name| {
                if (r.engineServer(name) != null) r.needToolsOf(name) catch |err| {
                    debug_trace.logf("mcp", "MCP tool list not started server={s} err={s}", .{ name, @errorName(err) });
                };
                r.finish(req, .ok);
            },
            .reload => |c| r.finish(req, .{ .reloaded = try r.applyReload(c.configs, c.inherited, c.mod_pins, c.mods_root) }),
            .call => |c| {
                const i = r.serverIndex(c.server) orelse return r.finish(req, .{ .call = .unknown_server });
                if (r.resolved.servers[i].held != null) return r.finish(req, .{ .failed = error.Held });
                if (r.flags[i].needs_login) _ = try r.pickUpLogin(i);
                try r.send(req, i);
            },
            .cancel => |target| {
                if (r.unqueue(target)) {
                    r.finish(target, switch (target.kind) {
                        .call => .{ .call = .{ .ended = .{ .outcome = .cancelled, .maybe_ran = false, .timed_out = false } } },
                        else => .{ .failed = error.Cancelled },
                    });
                    return r.finish(req, .ok);
                }
                var it = r.calls.iterator();
                while (it.next()) |entry| if (entry.value_ptr.* == target) {
                    try r.cancelCall(entry.key_ptr.*);
                    break;
                };
                if (r.isHeld(target)) r.endHeld(target, .{ .call = .{ .ended = .{ .outcome = .cancelled, .maybe_ran = false, .timed_out = false } } });
                for (r.tool_waiters.items, 0..) |w, k| if (w.request == target) {
                    _ = r.tool_waiters.swapRemove(k);
                    r.finish(target, .{ .failed = error.Cancelled });
                    break;
                };
                for (r.logouts.items, 0..) |l, k| if (l.request == target) {
                    _ = r.logouts.swapRemove(k);
                    r.endLogout(l, .unanswered);
                    break;
                };
                r.finish(req, .ok);
            },
            .login => |l| try r.startLogin(req, l.server, l.open_browser),
            .finish_login => |f| {
                const i = r.engineServer(f.server) orelse {
                    if (req.owned) debug_trace.logf("mcp", "MCP sign-in callback dropped server={s} reason=unknown server", .{f.server});
                    return r.finish(req, .{ .failed = error.UnknownServer });
                };
                const l = r.loginFor(i) orelse {
                    if (req.owned) debug_trace.logf("mcp", "MCP sign-in callback dropped server={s} reason=not signing in", .{f.server});
                    return r.finish(req, .{ .failed = error.NotSigningIn });
                };
                const url = req.owned_url orelse try r.gpa.dupe(u8, f.url);
                req.owned_url = null;
                if (l.callback) |old| r.gpa.free(old);
                l.callback = url;
                try r.engine.finishSignIn(r.resolved.servers[i].name, url);
                r.finish(req, .ok);
            },
            .answer => |a| {
                defer r.finish(req, .ok);
                const name = a.pending.name;
                var scratch: std.heap.ArenaAllocator = .init(r.gpa);
                defer scratch.deinit();
                switch (a.pending.reply) {
                    .input => |input| {
                        const values = if (a.json) |json| inputValuesOf(scratch.allocator(), json, input.requests) else null;
                        if (values) |v| r.respondCall(input.call, v) catch |err| {
                            debug_trace.logf("mcp", "MCP answer not sent server={s} err={s}", .{ name, @errorName(err) });
                        } else {
                            if (r.calls.get(input.call)) |asking| asking.declined = true;
                            r.cancelCall(input.call) catch |err| {
                                debug_trace.logf("mcp", "MCP declined input cancel not sent server={s} err={s}", .{ name, @errorName(err) });
                            };
                        }
                    },
                    .elicit => |id| {
                        if (r.serverById(a.pending.server) == null) {
                            debug_trace.logf("mcp", "MCP elicitation answer dropped server={s} reason=the server was reloaded", .{name});
                            return;
                        }
                        const answer = elicitAnswer(scratch.allocator(), a.json) orelse mcp.elicitation.Answer{ .action = .decline };
                        r.answerOn(name, id, answer) catch |err| {
                            debug_trace.logf("mcp", "MCP elicitation answer not sent server={s} err={s}", .{ name, @errorName(err) });
                        };
                    },
                    .url_consent => |held| if (r.isHeld(held) and held.url_phase == .consent) {
                        const choice = urlChoice(scratch.allocator(), a.json, held.urls.items.len);
                        const action: @FieldType(mcp.elicitation.Answer, "action") = switch (choice) {
                            .accepted => .accept,
                            .declined => .decline,
                            .cancelled => .cancel,
                        };
                        for (held.urls.items) |need| if (!need.dropped) r.answerOn(name, need.id, .{ .action = action }) catch |err| {
                            debug_trace.logf("mcp", "MCP elicitation answer not sent server={s} err={s}", .{ name, @errorName(err) });
                        };
                        held.url_phase = .none;
                        if (choice != .accepted) return r.endHeld(held, null);
                        held.url_signal.status.store(.pending, .release);
                        held.url_signal.wake.store(false, .release);
                        r.askUrls(held, .waiting) catch |err| {
                            logUrlCallEnded(name, "wait", err);
                            r.endHeld(held, null);
                        };
                    },
                    .url_wait => |held| if (r.isHeld(held) and held.url_phase == .waiting) {
                        if (a.hung_up) return r.endHeld(held, null);
                        const completed = held.url_signal.status.load(.acquire) == .completed;
                        if (!completed and urlChoice(scratch.allocator(), a.json, held.urls.items.len) != .accepted) return r.endHeld(held, null);
                        r.callAgain(held);
                    },
                }
            },
            .logout => |name| {
                const i = r.engineServer(name) orelse return r.finish(req, .{ .failed = error.UnknownServer });
                const s = r.resolved.servers[i];
                if (s.transport != .http) return r.finish(req, .{ .failed = error.NotHttp });
                const saved = r.ensureCredentialStore().lookup(r.gpa, s.credentialKey()) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.CredentialStoreUnreadable => return r.finish(req, .{ .failed = error.CredentialStoreUnreadable }),
                    else => blk: {
                        debug_trace.logf("mcp", "MCP saved login not read server={s} err={s}", .{ s.name, @errorName(err) });
                        break :blk null;
                    },
                };
                defer if (saved) |c| secret.zeroAndFree(r.gpa, c);
                var held_token = try r.keepHeldSignOut(i);
                defer if (held_token) |kept| kept.deinit(r.gpa);
                const revokes_saved = if (saved) |c| !r.holds(i, c) else false;
                var saved_token = if (revokes_saved) r.keepSignOut(saved.?, s.url.?) else null;
                defer if (saved_token) |kept| kept.deinit(r.gpa);
                if (r.ensureCredentialStore().remove(r.gpa, s.credentialKey())) |_| {} else |err| switch (err) {
                    error.CredentialStoreUnreadable => {
                        if (held_token) |kept| kept_sign_outs.forget(r.gpa, r.ensureCredentialStore(), kept.token);
                        if (saved_token) |kept| kept_sign_outs.forget(r.gpa, r.ensureCredentialStore(), kept.token);
                        return r.finish(req, .{ .failed = error.CredentialStoreUnreadable });
                    },
                    else => {
                        debug_trace.logf("mcp", "MCP credential not removed server={s} err={s}", .{ s.name, @errorName(err) });
                        req.logout_kept = err;
                    },
                }
                try r.engine.signOut(s.name);
                var last = &held_token;
                if (saved) |c| if (revokes_saved and try r.engine.adoptCredential(s.name, c)) {
                    debug_trace.logf("mcp", "MCP logout also revokes server={s} reason=another fx saved a newer login", .{s.name});
                    try r.engine.signOut(s.name);
                    last = &saved_token;
                };
                if (r.confirmingLogin(i)) {
                    debug_trace.logf("mcp", "MCP login dropped server={s} reason=signed out while it waited for the server", .{s.name});
                    r.endLogin(i);
                    r.signInEnded(.{ .sign_in_failed = .{ .server = s.name, .reason = "signed out before the server answered" } }, .{ .host = .signed_out });
                }
                r.flags[i] = .{};
                if (!r.engine.revoking(s.name)) {
                    if (last.*) |kept| {
                        req.logout_revocation = .unconfirmed;
                        req.logout_retry_later = true;
                        kept_sign_outs.endSent(r.gpa, r.ensureCredentialStore(), kept.token, kept.lease, .refused, req.logout_failed_lease);
                    }
                    return r.finish(req, .ok);
                }
                req.logout_revocation = .unconfirmed;
                try r.logouts.append(r.gpa, .{ .server = i, .request = req, .deadline_ms = r.nowMs() + revoke_wait_ms, .kept = last.* });
                last.* = null;
            },
        }
    }

    fn startLogin(r: *Runtime, req: *Request, name: []const u8, open_browser: bool) !void {
        const i = r.engineServer(name) orelse return r.finish(req, .{ .failed = if (r.serverIndex(name) == null) error.UnknownServer else error.Held });
        const s = r.resolved.servers[i];
        if (s.transport != .http) return r.finish(req, .{ .failed = error.NotHttp });
        if (r.loginFor(i)) |l| {
            if (l.confirming) return r.finish(req, .ok);
            l.open_browser = l.open_browser or open_browser;
            if (l.url) |url| {
                r.notify(.{ .authorize = .{ .server = s.name, .url = url } });
                if (open_browser) r.openBrowser(s.name, url);
            }
            return r.finish(req, .ok);
        }
        r.ensureCredentialStore().check(r.gpa) catch |err| switch (err) {
            error.CredentialStoreUnreadable => return r.finish(req, .{ .failed = error.CredentialStoreUnreadable }),
            else => debug_trace.logf("mcp", "MCP credential store not checked server={s} err={s}", .{ s.name, @errorName(err) }),
        };
        var listener = loopback.Listener.open(r.io, s.callback_port) catch |err| switch (err) {
            error.AddressInUse => if (s.callback_port != null) return r.finish(req, .{ .failed = error.CallbackPortInUse }) else return err,
            else => return err,
        };
        const l = r.gpa.create(Login) catch |err| {
            listener.close(r.io);
            return err;
        };
        l.* = .{
            .runtime = r,
            .server = i,
            .name = s.name,
            .listener = listener,
            .deadline_ms = r.nowMs() + login_timeout_ms,
            .open_browser = open_browser,
        };
        l.listener.localhost = s.slack_app;
        r.logins.append(r.gpa, l) catch |err| {
            l.listener.close(r.io);
            r.gpa.destroy(l);
            return err;
        };
        l.group.concurrent(r.io, awaitBrowser, .{l}) catch |err| {
            _ = r.logins.pop();
            l.listener.close(r.io);
            r.gpa.destroy(l);
            return err;
        };
        var buffer: [64]u8 = undefined;
        r.engine.signIn(s.name, l.listener.redirectUri(&buffer)) catch |err| {
            r.endLogin(i);
            return err;
        };
        r.finish(req, .ok);
    }

    fn confirmingLogin(r: *const Runtime, server: usize) bool {
        const l = r.loginFor(server) orelse return false;
        return l.confirming;
    }

    fn reasonOf(required: anytype) login_words.Reason {
        if (required.step_up) return .{ .kind = .more_scopes };
        if (required.refused) |refused| return .{ .kind = .refresh_refused, .code = refused.code };
        if (required.rejected) |rejected| return .{ .kind = .login_refused, .code = rejected.code, .description = rejected.description };
        return .{};
    }

    fn logCode(code: ?[]const u8) []const u8 {
        const text = code orelse return "unnamed";
        return if (login_words.isLogSafeCode(text)) text else "unnamed";
    }

    fn concludeSignIn(r: *Runtime, i: usize, how: SignInEnd) !void {
        if (!r.confirmingLogin(i)) return;
        const name = r.resolved.servers[i].name;
        switch (how) {
            .accepted, .unchecked => {
                if (how == .unchecked) debug_trace.logf("mcp", "MCP login kept server={s} reason=the check request didn't show whether the server takes the token", .{name});
                try r.saveCredential(i);
                r.flags[i] = .{ .signed_in = true };
                r.endLogin(i);
                r.signInEnded(if (how == .accepted) .{ .signed_in = name } else .{ .signed_in_unchecked = name }, .none);
            },
            .refused => |reason| {
                debug_trace.logf("mcp", "MCP new login dropped server={s} reason=server refused the new login status=401 error={s}", .{ name, logCode(reason.code) });
                var arena: std.heap.ArenaAllocator = .init(r.gpa);
                defer arena.deinit();
                const words = (login_words.refusal(arena.allocator(), name, reason, .new) catch null) orelse "the server refused the new login";
                var buffer: [login_words.max_failure_bytes]u8 = undefined;
                const text = fmt_rt.bufPrint(&buffer, "{s}", .{words}) catch words[0..@min(words.len, buffer.len)];
                r.engine.discardLogin(name) catch |err| debug_trace.logf("mcp", "MCP new login not forgotten server={s} err={s}", .{ name, @errorName(err) });
                r.flags[i] = .{ .needs_login = true, .refused_new_ms = r.nowMs() };
                r.endLogin(i);
                r.signInEnded(.{ .sign_in_failed = .{ .server = name, .reason = text } }, .{ .login = reason.kind });
                r.endToolWaiters(i, .needs_login);
            },
        }
    }

    fn checkFailed(r: *Runtime, i: usize) !void {
        const name = r.resolved.servers[i].name;
        const rejected = r.engine.loginRejected(name) orelse return r.concludeSignIn(i, .unchecked);
        debug_trace.logf("mcp", "MCP login check ended without an answer but the server had refused the token server={s} status={d} error={s}", .{ name, rejected.status, logCode(rejected.code) });
        try r.concludeSignIn(i, .{ .refused = .{ .kind = .login_refused, .code = rejected.code, .description = rejected.description } });
    }

    fn awaitBrowser(l: *Login) std.Io.Cancelable!void {
        const r = l.runtime;
        const url = l.listener.accept(r.io, r.gpa) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => {
                debug_trace.logf("mcp", "MCP login listener failed server={s} err={s}", .{ l.name, @errorName(err) });
                return;
            },
        };
        const req = r.gpa.create(Request) catch |err| {
            debug_trace.logf("mcp", "MCP sign-in callback dropped server={s} reason={s}", .{ l.name, dropReason(err) });
            r.gpa.free(url);
            return;
        };
        req.* = .{
            .kind = .{ .finish_login = .{ .server = l.name, .url = url } },
            .alloc = r.gpa,
            .owned = true,
            .owned_url = url,
        };
        r.post(req) catch |err| {
            debug_trace.logf("mcp", "MCP sign-in callback dropped server={s} reason={s}", .{ l.name, dropReason(err) });
            r.gpa.free(url);
            r.gpa.destroy(req);
        };
    }

    fn openBrowser(r: *Runtime, name: []const u8, url: []const u8) void {
        const opened = url_opener.native_opener.open(r.gpa, url) catch false;
        if (!opened) debug_trace.logf("mcp", "browser not opened for MCP login server={s}", .{name});
    }

    fn loginFor(r: *const Runtime, server: usize) ?*Login {
        for (r.logins.items) |l| if (l.server == server) return l;
        return null;
    }

    fn endLogin(r: *Runtime, server: usize) void {
        for (r.logins.items, 0..) |l, k| if (l.server == server) {
            l.group.cancel(r.io);
            l.listener.close(r.io);
            if (l.callback) |url| r.gpa.free(url);
            if (l.url) |url| r.gpa.free(url);
            r.gpa.destroy(l);
            _ = r.logins.swapRemove(k);
            return;
        };
    }

    fn expireLogins(r: *Runtime) void {
        const now = r.nowMs();
        var k: usize = 0;
        while (k < r.logins.items.len) {
            const l = r.logins.items[k];
            if (l.deadline_ms > now) {
                k += 1;
                continue;
            }
            const name = r.resolved.servers[l.server].name;
            if (l.confirming) {
                debug_trace.logf("mcp", "MCP login check ended server={s} reason=no answer in time", .{name});
                r.checkFailed(l.server) catch |err| {
                    debug_trace.logf("mcp", "MCP login not concluded server={s} err={s}", .{ name, @errorName(err) });
                    r.endLogin(l.server);
                };
                continue;
            }
            r.engine.cancelSignIn(name) catch {};
            r.signInEnded(.{ .sign_in_failed = .{ .server = name, .reason = "the browser didn't come back within 5 minutes" } }, .{ .host = .browser_timeout });
            r.endLogin(l.server);
        }
    }

    fn endLogouts(r: *Runtime) void {
        const now = r.nowMs();
        var k: usize = 0;
        while (k < r.logouts.items.len) {
            const l = r.logouts.items[k];
            const name = r.resolved.servers[l.server].name;
            const on_its_way = r.engine.revoking(name);
            if (l.deadline_ms > now and on_its_way) {
                k += 1;
                continue;
            }
            _ = r.logouts.swapRemove(k);
            r.endLogout(l, sentEnd(r.engine.revocationAnswer(name), on_its_way));
        }
    }

    fn sentEnd(answer: ?u16, on_its_way: bool) kept_sign_outs.SentEnd {
        if (answer) |status| if (status >= 200 and status < 300) return .confirmed;
        return if (on_its_way) .unanswered else .refused;
    }

    fn endLogout(r: *Runtime, l: PendingLogout, end: kept_sign_outs.SentEnd) void {
        if (end == .confirmed) l.request.logout_revocation = .confirmed;
        if (l.kept) |kept| {
            kept_sign_outs.endSent(r.gpa, r.ensureCredentialStore(), kept.token, kept.lease, end, l.request.logout_failed_lease);
            l.request.logout_retry_later = end != .confirmed;
            kept.deinit(r.gpa);
        }
        r.finish(l.request, .ok);
    }

    fn onEvent(r: *Runtime, event: engine.Event) !void {
        const found = r.serverIndex(event.server);
        const i = found orelse {
            if (event.kind == .called) return r.onCalled(event.kind.called, null);
            return;
        };
        switch (event.kind) {
            .phase => |phase| if (explainsFailure(phase)) {
                r.endToolWaiters(i, .failed);
                try r.checkFailed(i);
            },
            .called => |c| try r.onCalled(c, i),
            .progress => |p| {
                const req = r.calls.get(p.call) orelse return;
                if (req.progress == null) return;
                const message = if (p.message) |m| try r.gpa.dupe(u8, m) else null;
                r.mutex.lockUncancelable(r.io);
                defer r.mutex.unlock(r.io);
                if (req.note) |old| if (old.message) |m| r.gpa.free(m);
                req.note = .{ .progress = p.progress, .total = p.total, .message = message };
            },
            .input => |q| {
                const req = r.calls.get(q.call) orelse return r.cancelCall(q.call);
                if (req.asker == null) {
                    debug_trace.logf("mcp", "MCP input request declined server={s} reason=no question UI", .{event.server});
                    req.declined = true;
                    return r.cancelCall(q.call);
                }
                var pending = r.inputQuestion(i, q.call, q.requests) catch |err| {
                    try r.cancelCall(q.call);
                    return err;
                };
                if (!r.offer(req, pending)) {
                    pending.deinit(r.gpa);
                    req.declined = true;
                    try r.cancelCall(q.call);
                }
            },
            .server => |s| try r.onServer(i, event.server, s),
            .stopped_idle => debug_trace.logf("mcp", "MCP server stopped while idle server={s} idle_ms={d}", .{ event.server, r.options.idle_ms }),
        }
    }

    fn onCalled(r: *Runtime, c: anytype, i: ?usize) !void {
        const entry = r.calls.fetchRemove(c.call) orelse {
            if (i) |index| r.releaseRequired(index);
            return;
        };
        const req = entry.value;
        var result = copyCall(r.gpa, req.alloc, c) catch |err| {
            if (i) |index| r.releaseRequired(index);
            return r.finish(req, .{ .failed = err });
        };
        if (req.declined and result == .ended and result.ended.outcome == .cancelled) result.ended.outcome = .unsupported_input;
        if (i) |index| {
            if (c.oversized and result == .ended) {
                const s = r.resolved.servers[index];
                debug_trace.logf("mcp", "MCP call reply dropped server={s} transport={s} reason=too_large", .{ s.name, @tagName(s.transport) });
                result.ended.why = if (s.transport == .stdio)
                    "its reply was larger than fx reads in one message, so fx restarted the server"
                else
                    "its reply was larger than fx reads in one message, so fx dropped it";
            }
            if (result == .ended and result.ended.outcome == .transport_failed) {
                const down = if (r.enginePhase(index)) |p| explainsFailure(p) else false;
                if (down) result.ended.why = r.failureText(req.alloc, index) catch null;
            }
            if (result == .ended and result.ended.outcome == .malformed and (c.refused_body or c.refused_bytes > 0)) {
                const s = r.resolved.servers[index];
                debug_trace.logf("mcp", "MCP call ended server={s} transport={s} code=malformed reason={s} bytes={d}", .{ s.name, @tagName(s.transport), if (c.refused_body) "unreadable_body" else "unreadable_line", c.refused_bytes });
            }
            if (c.outcome == .lost and !c.oversized) {
                const s = r.resolved.servers[index];
                var line_buf: [lost_call_line_max_bytes]u8 = undefined;
                const why = if (c.lost_why) |w| @tagName(w) else "unknown";
                debug_trace.logf("mcp", "{s}", .{lostCallLine(&line_buf, s.name, @tagName(s.transport), why, c.protocol, c.status, c.restarted)});
            }
            if (r.holdForUrls(index, req, result)) return;
        }
        r.finish(req, .{ .call = result });
    }

    fn onServer(r: *Runtime, i: usize, name: []const u8, event: mcp.server.Event) !void {
        switch (event) {
            .tools => |t| {
                if (r.flags[i].relisting) {
                    r.flags[i].relisting = false;
                    if (!t.ok and t.needs_auth) return;
                }
                var k: usize = 0;
                while (k < r.tool_waiters.items.len) {
                    const w = r.tool_waiters.items[k];
                    if (w.server != i) {
                        k += 1;
                        continue;
                    }
                    _ = r.tool_waiters.swapRemove(k);
                    const result: Allocator.Error!ToolsResult = if (t.ok)
                        if (r.copyTools(w.request.alloc, name)) |list| .{ .tools = list } else |err| err
                    else if (t.needs_auth)
                        .needs_login
                    else if (r.lastError(w.request.alloc, i)) |why| .{ .failed = why } else |err| err;
                    r.finish(w.request, if (result) |ok| .{ .tools = ok } else |err| .{ .failed = err });
                }
                if (r.confirmingLogin(i)) {
                    if (t.ok) try r.concludeSignIn(i, .accepted) else if (!t.needs_auth) try r.checkFailed(i);
                }
            },
            .failed => |why| if (r.confirmingLogin(i)) switch (why) {
                .needs_auth => {},
                else => try r.checkFailed(i),
            },
            .auth_required => |required| {
                if (r.confirmingLogin(i)) {
                    if (required.step_up) try r.concludeSignIn(i, .accepted) else return r.concludeSignIn(i, .{ .refused = reasonOf(required) });
                }
                if (!required.step_up and r.store_unread != null) {
                    if (try r.pickUpLogin(i)) {
                        debug_trace.logf("mcp", "MCP saved login read again server={s} reason=the store wasn't read at the start", .{name});
                        r.flags[i].relisting = true;
                        return r.needToolsOf(name);
                    }
                    if (r.store_unread) |err| {
                        r.flags[i].needs_login = true;
                        r.flags[i].signed_in = false;
                        r.flags[i].login.set(reasonOf(required));
                        sign_in_events.record(name, .needs_login, .{ .host = .store_unreadable });
                        debug_trace.logf("mcp", "MCP login not asked for server={s} reason=saved logins not read err={s}", .{ name, @errorName(err) });
                        return r.endToolWaiters(i, .failed);
                    }
                }
                r.flags[i].needs_login = true;
                if (!required.step_up) r.flags[i].signed_in = false;
                const reason = reasonOf(required);
                r.flags[i].login.set(reason);
                if (required.refused) |refused| {
                    debug_trace.logf("mcp", "MCP login dropped server={s} reason=refresh refused status={d} error={s}", .{ name, refused.status, refused.code });
                } else if (required.rejected) |rejected| {
                    debug_trace.logf("mcp", "MCP login refused server={s} reason=server refused the saved login status={d} error={s}", .{ name, rejected.status, logCode(rejected.code) });
                } else {
                    debug_trace.logf("mcp", "MCP login needed server={s} reason={s}", .{ name, if (required.step_up) "more scopes" else "sign-in required" });
                }
                r.signInEnded(.{ .needs_login = name }, .{ .login = reason.kind });
                r.endToolWaiters(i, .needs_login);
            },
            .authorize => |authorize| {
                r.notify(.{ .authorize = .{ .server = name, .url = authorize } });
                for (r.logins.items) |l| if (l.server == i) {
                    l.listener.expect(r.io, authorize);
                    if (r.gpa.dupe(u8, authorize)) |url| {
                        if (l.url) |old| r.gpa.free(old);
                        l.url = url;
                    } else |_| {}
                    if (l.open_browser) r.openBrowser(name, authorize);
                };
            },
            .signed_in => {
                const l = r.loginFor(i) orelse {
                    try r.saveCredential(i);
                    r.flags[i] = .{ .signed_in = true };
                    return r.signInEnded(.{ .signed_in = name }, .none);
                };
                l.confirming = true;
                l.deadline_ms = r.nowMs() + confirm_wait_ms;
                r.reconnectOf(name) catch |err| {
                    debug_trace.logf("mcp", "MCP login check not sent server={s} err={s}", .{ name, @errorName(err) });
                    try r.concludeSignIn(i, .unchecked);
                };
            },
            .sign_in_failed => |f| {
                if (r.loginFor(i) == null) return debug_trace.logf("mcp", "MCP late sign-in end dropped server={s} why={s}", .{ name, @tagName(f.why) });
                var buffer: [512]u8 = undefined;
                const reason = signInFailure(&buffer, f.why, f.message);
                r.endLogin(i);
                r.signInEnded(.{ .sign_in_failed = .{ .server = name, .reason = reason } }, .{ .failure = f.why });
            },
            .tools_stale => _ = r.tools_epochs[i].fetchAdd(1, .release),
            .credential => if (!r.confirmingLogin(i)) try r.saveCredential(i),
            .refresh_due => try r.refreshDue(i),
            .refresh_ended => r.endRefresh(i),
            .elicit => |x| {
                r.dropUrlSlot(i, x.id.slot);
                if (x.required) {
                    const params = try r.gpa.dupe(u8, x.params);
                    r.required.append(r.gpa, .{ .server = i, .need = .{ .id = x.id, .params = params } }) catch |err| {
                        r.gpa.free(params);
                        return err;
                    };
                } else {
                    const cancel: mcp.elicitation.Answer = .{ .action = .cancel };
                    const req = r.callAsking(name) orelse {
                        debug_trace.logf("mcp", "MCP elicitation answered cancel server={s} reason=no call can ask", .{name});
                        return r.answerOn(name, x.id, cancel);
                    };
                    const json = try fmt_rt.allocPrint(r.gpa, "{{\"elicitation\":{{\"method\":\"elicitation/create\",\"params\":{s}}}}}", .{x.params});
                    var pending: Pending = .{ .name = r.resolved.servers[i].name, .server = r.ids[i], .json = json, .version = r.versionCopy(i), .reply = .{ .elicit = x.id } };
                    if (!r.offer(req, pending)) {
                        pending.deinit(r.gpa);
                        return r.answerOn(name, x.id, cancel);
                    }
                }
                try r.holdUrl(i, x.id.slot, x.params);
            },
            .elicitation_complete => |slot| {
                r.urlCompleted(i, slot);
                r.endUrl(i, slot, true);
            },
            .elicit_withdrawn => |slot| {
                r.dropWithdrawn(i, slot);
                r.dropUrlSlot(i, slot);
                r.endUrl(i, slot, false);
            },
            else => {},
        }
    }

    fn dropWithdrawn(r: *Runtime, i: usize, slot: u8) void {
        r.mutex.lockUncancelable(r.io);
        defer r.mutex.unlock(r.io);
        var it = r.calls.valueIterator();
        while (it.next()) |req| if (req.*.question) |*q| {
            if (q.server != r.ids[i] or q.reply != .elicit or q.reply.elicit.slot != slot) continue;
            debug_trace.logf("mcp", "MCP question dropped server={s} reason=withdrawn before it was shown", .{r.resolved.servers[i].name});
            q.deinit(r.gpa);
            req.*.question = null;
            return;
        };
    }

    fn holdUrl(r: *Runtime, i: usize, slot: u8, params: []const u8) !void {
        if (r.options.url_completions == null) return;
        var form: mcp.elicitation.Form = .{};
        const request = mcp.elicitation.parse(params, &form) catch return;
        const raw = request.elicitation_id orelse return;
        const parsed = json_decode.parseFromSlice([]const u8, r.gpa, raw, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return,
        };
        defer parsed.deinit();
        const id = try r.gpa.dupe(u8, parsed.value);
        errdefer r.gpa.free(id);
        r.endUrl(i, slot, false);
        try r.url_questions.append(r.gpa, .{ .server = i, .slot = slot, .id = id });
    }

    fn endUrl(r: *Runtime, i: usize, slot: u8, completed: bool) void {
        for (r.url_questions.items, 0..) |q, k| if (q.server == i and q.slot == slot) {
            _ = r.url_questions.swapRemove(k);
            defer r.gpa.free(q.id);
            if (completed) if (r.options.url_completions) |sink| sink.complete(.{
                .server_name = r.resolved.servers[i].name,
                .elicitation_id = q.id,
                .connection_generation = 0,
                .client_generation = 0,
                .auth_generation = 0,
            });
            return;
        };
    }

    fn holdForUrls(r: *Runtime, i: usize, req: *Request, result: CallResult) bool {
        const listed = for (r.required.items) |q| {
            if (q.server == i) break true;
        } else false;
        if (!listed) return false;
        const name = r.resolved.servers[i].name;
        if (req.asker == null or result != .failure or result.failure.code != url_elicitation_required) {
            debug_trace.logf("mcp", "MCP elicitation answered cancel server={s} reason=no call can ask", .{name});
            r.releaseRequired(i);
            return false;
        }
        r.holdUrls(i, req, result) catch |err| {
            logUrlCallEnded(name, "hold", err);
            r.unhold(req);
            r.releaseRequired(i);
            return false;
        };
        return true;
    }

    fn holdUrls(r: *Runtime, i: usize, req: *Request, result: CallResult) Allocator.Error!void {
        try r.held.ensureUnusedCapacity(r.gpa, 1);
        req.url_server = i;
        r.held.appendAssumeCapacity(req);
        var k: usize = 0;
        while (k < r.required.items.len) {
            if (r.required.items[k].server != i) {
                k += 1;
                continue;
            }
            try req.urls.append(r.gpa, r.required.items[k].need);
            _ = r.required.orderedRemove(k);
        }
        req.url_failure = result;
        try r.askUrls(req, .consent);
    }

    fn askUrls(r: *Runtime, req: *Request, phase: @FieldType(Request, "url_phase")) Allocator.Error!void {
        var out: std.Io.Writer.Allocating = .init(r.gpa);
        defer out.deinit();
        out.writer.writeByte('{') catch return error.OutOfMemory;
        for (req.urls.items, 0..) |need, n| {
            if (n > 0) out.writer.writeByte(',') catch return error.OutOfMemory;
            const key = [_]u8{ '"', 'a' + @as(u8, @intCast(n)), '"' };
            out.writer.writeAll(&key) catch return error.OutOfMemory;
            out.writer.writeAll(":{\"method\":\"elicitation/create\",\"params\":") catch return error.OutOfMemory;
            out.writer.writeAll(need.params) catch return error.OutOfMemory;
            out.writer.writeByte('}') catch return error.OutOfMemory;
        }
        out.writer.writeByte('}') catch return error.OutOfMemory;
        const pending: Pending = .{
            .name = r.resolved.servers[req.url_server].name,
            .server = r.ids[req.url_server],
            .json = try out.toOwnedSlice(),
            .version = r.versionCopy(req.url_server),
            .reply = if (phase == .consent) .{ .url_consent = req } else .{ .url_wait = req },
        };
        r.mutex.lockUncancelable(r.io);
        var stale = req.question;
        req.question = pending;
        r.mutex.unlock(r.io);
        if (stale) |*p| p.deinit(r.gpa);
        req.url_phase = phase;
    }

    fn isHeld(r: *const Runtime, req: *Request) bool {
        return std.mem.findScalar(*Request, r.held.items, req) != null;
    }

    fn endHeld(r: *Runtime, req: *Request, result: ?Request.Outcome) void {
        const failure: Request.Outcome = if (req.url_failure) |f| .{ .call = f } else .{ .failed = error.Cancelled };
        r.unhold(req);
        r.finish(req, result orelse failure);
    }

    fn unhold(r: *Runtime, req: *Request) void {
        if (std.mem.findScalar(*Request, r.held.items, req)) |k| _ = r.held.orderedRemove(k);
        const name = r.resolved.servers[req.url_server].name;
        for (req.urls.items) |need| {
            if (!need.dropped and !need.seen) r.answerOn(name, need.id, .{ .action = .cancel }) catch {};
            r.gpa.free(need.params);
        }
        req.urls.clearAndFree(r.gpa);
        if (req.url_phase == .waiting) {
            req.url_signal.status.store(.cancelled, .release);
            req.url_signal.wake.store(true, .release);
        }
        req.url_phase = .none;
    }

    fn callAgain(r: *Runtime, req: *Request) void {
        const failure = req.url_failure orelse CallResult{ .ended = .{ .outcome = .cancelled, .maybe_ran = false, .timed_out = false } };
        req.url_failure = null;
        r.unhold(req);
        r.send(req, req.url_server) catch |err| {
            logUrlCallEnded(r.resolved.servers[req.url_server].name, "again", err);
            r.finish(req, .{ .call = failure });
        };
    }

    fn send(r: *Runtime, req: *Request, i: usize) !void {
        const c = req.kind.call;
        try r.calls.ensureUnusedCapacity(r.gpa, 1);
        const handle_ = try r.callOnServer(r.resolved.servers[i].name, c.tool, c.arguments);
        if (req.observation) |call_| call_.engineRequest(handle_);
        r.calls.putAssumeCapacity(handle_, req);
    }

    fn releaseRequired(r: *Runtime, i: usize) void {
        var k: usize = 0;
        while (k < r.required.items.len) {
            const q = r.required.items[k];
            if (q.server != i) {
                k += 1;
                continue;
            }
            _ = r.required.orderedRemove(k);
            r.answerOn(r.resolved.servers[i].name, q.need.id, .{ .action = .cancel }) catch |err| {
                debug_trace.logf("mcp", "MCP required question cancel not sent server={s} err={s}", .{ r.resolved.servers[i].name, @errorName(err) });
            };
            r.gpa.free(q.need.params);
        }
    }

    fn dropUrlSlot(r: *Runtime, i: usize, slot: u8) void {
        for (r.held.items) |req| if (req.url_server == i) {
            for (req.urls.items) |*need| if (need.id.slot == slot and !need.seen) {
                need.dropped = true;
            };
        };
    }

    fn urlCompleted(r: *Runtime, i: usize, slot: u8) void {
        for (r.held.items) |req| if (req.url_server == i) {
            var all = true;
            for (req.urls.items) |*need| {
                if (need.id.slot == slot and !need.dropped) need.seen = true;
                all = all and need.seen;
            }
            if (all and req.url_phase == .waiting) {
                req.url_signal.status.store(.completed, .release);
                req.url_signal.wake.store(true, .release);
            }
        };
    }

    fn saveCredential(r: *Runtime, i: usize) !void {
        const s = r.resolved.servers[i];
        if (s.url == null) return;
        var out: std.Io.Writer.Allocating = .init(r.gpa);
        defer {
            std.crypto.secureZero(u8, out.writer.buffer);
            out.deinit();
        }
        if (try r.engine.saveCredential(s.name, &out.writer)) {
            for (r.refreshes.items) |*f| if (f.server == i) if (f.lock) |*l| l.restamp();
            if (r.ensureCredentialStore().put(r.gpa, s.credentialKey(), out.written())) {
                r.flags[i].tried = credentials.digest(out.written());
                r.flags[i].not_saved = false;
            } else |err| {
                debug_trace.logf("mcp", "MCP credential not saved server={s} err={s}", .{ s.name, @errorName(err) });
                if (r.flags[i].not_saved) return;
                r.flags[i].not_saved = true;
                var buf: [320]u8 = undefined;
                r.signInEnded(.{ .not_saved = .{ .server = s.name, .reason = r.ensureCredentialStore().writeFailure(&buf, err) } }, .{ .host = .store_write_failed });
            }
        } else {
            r.flags[i].signed_in = false;
            const own = r.flags[i].tried orelse return debug_trace.logf("mcp", "MCP login dropped server={s} saved=none", .{s.name});
            const removed = r.ensureCredentialStore().removeIfSame(r.gpa, s.credentialKey(), own) catch |err| {
                return debug_trace.logf("mcp", "MCP credential not removed server={s} err={s}", .{ s.name, @errorName(err) });
            };
            debug_trace.logf("mcp", "MCP login dropped server={s} saved={s}", .{ s.name, if (removed) "removed" else "kept, another fx saved a newer one" });
        }
    }

    fn applyReload(
        r: *Runtime,
        configs: []const mcp_contract.McpServerConfig,
        inherited: *const std.process.Environ.Map,
        mod_pins: ModPinsArg,
        mods_root: ModsRootArg,
    ) !Reloaded {
        var scratch: std.heap.ArenaAllocator = .init(r.gpa);
        defer scratch.deinit();
        const s = scratch.allocator();
        const next = try config.resolve(s, configs, inherited, r.options.workspace_root, io_mod.homeDir());
        const n = next.servers.len;
        const routing = r.options.share != null and r.shared != null;
        const arena = r.arena.allocator();
        const kept_servers = try config.keepServers(arena, next.servers, r.resolved.servers);
        const shared = try arena.dupe(bool, next.shared);
        const kept_next_engine: []mcp.engine.Config = if (routing) try config.keepEngineConfigs(arena, next.engine) else &.{};
        const kept = try arena.alloc(bool, n);
        @memset(kept, false);
        const kept_shared = try s.alloc(bool, n);
        @memset(kept_shared, false);
        var dropped = false;
        var local_configs: std.ArrayList(mcp.engine.Config) = .empty;
        defer local_configs.deinit(s);
        var local_servers: std.ArrayList(usize) = .empty;
        defer local_servers.deinit(s);
        if (routing) {
            const sh = &r.shared.?;
            for (next.servers, 0..) |server, j| {
                if (!next.shared[j]) continue;
                const key = sh.keyOf(server.name) orelse continue;
                const c = kept_next_engine[std.mem.findScalar(usize, next.engine_server, j) orelse continue];
                if (std.mem.eql(u8, &key, &share_key.ofMod(c, server.mod_name))) kept_shared[j] = true;
            }
            var k: usize = sh.slots.items.len;
            while (k > 0) {
                k -= 1;
                const slot = sh.slots.items[k];
                var keep = false;
                for (next.servers, kept_shared) |server, keep_now| {
                    if (keep_now and std.mem.eql(u8, server.name, slot.name)) keep = true;
                }
                if (keep) continue;
                if (r.serverIndex(slot.name)) |old| {
                    r.requeueToolWaiters(old);
                    r.endServerQuestions(old);
                }
                dropped = true;
                sh.remove(slot.name);
            }
            for (kept_next_engine, next.engine_server) |c, j| {
                if (next.shared[j]) continue;
                try local_configs.append(s, c);
                try local_servers.append(s, j);
            }
            for (kept_next_engine, next.engine_server) |c, j| kept[j] = if (next.shared[j]) kept_shared[j] else r.engine.keeps(c);
            for (kept_next_engine, next.engine_server) |c, j| {
                if (!next.shared[j] or kept_shared[j]) continue;
                try sh.add(kept_servers[j].name, c);
            }
        } else {
            try local_configs.appendSlice(s, next.engine);
            try local_servers.appendSlice(s, next.engine_server);
            for (next.engine, next.engine_server) |c, j| kept[j] = r.engine.keeps(c);
        }
        const engine_server = try arena.dupe(usize, local_servers.items);
        const engine_configs: []mcp.engine.Config = if (routing) try arena.dupe(mcp.engine.Config, local_configs.items) else &.{};
        const from = try s.alloc(?usize, n);
        for (next.servers, kept, from) |server, k, *f| f.* = if (k) r.serverIndex(server.name) else null;
        const to = try s.alloc(?usize, r.resolved.servers.len);
        @memset(to, null);
        for (from, 0..) |f, j| if (f) |i| {
            to[i] = j;
        };
        const flags = try r.gpa.alloc(Flags, n);
        errdefer r.gpa.free(flags);
        const ids = try r.gpa.alloc(u64, n);
        errdefer r.gpa.free(ids);
        const epochs = try r.gpa.alloc(std.atomic.Value(u64), n);
        errdefer r.gpa.free(epochs);
        for (from, flags, ids, epochs) |f, *flag, *id, *epoch| {
            flag.* = if (f) |i| r.flags[i] else .{};
            id.* = if (f) |i| r.ids[i] else r.newId();
            epoch.* = .init(if (f) |i| r.tools_epochs[i].load(.acquire) else 0);
        }

        for (r.resolved.engine_server) |i| if (to[i] == null) {
            dropped = true;
            r.dropServer(i, next.servers);
        };
        try r.pin_tracker.prepare(r.gpa, r.io, mod_pins, mods_root, local_configs.items, local_servers.items, next.servers, &r.engine);
        errdefer r.pin_tracker.rollback(r.gpa);
        try r.engine.reload(local_configs.items);
        r.pin_tracker.commit(r.gpa, mod_pins);
        r.moveServers(to);
        r.mutex.lockUncancelable(r.io);
        const old_flags = r.flags;
        const old_ids = r.ids;
        const old_epochs = r.tools_epochs;
        r.resolved = .{ .servers = kept_servers, .shared = shared, .engine = engine_configs, .engine_server = engine_server };
        r.flags = flags;
        r.ids = ids;
        r.tools_epochs = epochs;
        r.mutex.unlock(r.io);
        r.gpa.free(old_flags);
        r.gpa.free(old_ids);
        r.gpa.free(old_epochs);
        var added: usize = 0;
        if (routing) {
            for (from, next.servers) |f, server| {
                if (f == null and server.held == null) added += 1;
            }
        } else {
            for (next.engine_server) |j| {
                if (from[j] == null) added += 1;
            }
        }
        for (engine_server) |j| if (from[j] == null) r.adoptSaved(j);
        var same: usize = 0;
        for (kept) |k| same += @intFromBool(k);
        debug_trace.logf("mcp", "MCP config reloaded servers={d} kept={d} fresh={d} dropped={s}", .{ n, same, added, if (dropped) "yes" else "no" });
        return .{ .kept = kept, .dropped = dropped };
    }

    fn requeueToolWaiters(r: *Runtime, i: usize) void {
        var k: usize = 0;
        while (k < r.tool_waiters.items.len) {
            const w = r.tool_waiters.items[k];
            if (w.server != i) {
                k += 1;
                continue;
            }
            _ = r.tool_waiters.swapRemove(k);
            r.mutex.lockUncancelable(r.io);
            const queued = if (r.queue.append(r.gpa, w.request)) |_| true else |_| false;
            r.mutex.unlock(r.io);
            if (queued) r.engine.wake() else r.finish(w.request, .{ .failed = error.OutOfMemory });
        }
    }

    fn dropServer(r: *Runtime, i: usize, next: []const config.Server) void {
        const name = r.resolved.servers[i].name;
        const successor: ?config.Server = for (next) |s| {
            if (std.mem.eql(u8, s.name, name)) break s;
        } else null;
        const why = if (successor == null) "removed" else if (successor.?.held != null) "held back" else "changed";
        debug_trace.logf("mcp", "MCP server stops for a reload server={s} reason={s}", .{ name, why });
        while (r.callOn(name)) |waiting| {
            _ = r.calls.remove(waiting.handle);
            r.finish(waiting.request, .{ .call = .{ .ended = .{
                .outcome = .cancelled,
                .maybe_ran = r.callSentOf(waiting.handle),
                .timed_out = false,
                .why = "the MCP config changed, and fx stopped the server",
            } } });
        }
        r.requeueToolWaiters(i);
        if (r.loginFor(i) != null) {
            var buf: [320]u8 = undefined;
            const reason = if (successor != null and successor.?.held == null)
                fmt_rt.bufPrint(&buf, "the MCP config changed before the browser came back; run /mcp login {s} again", .{name}) catch "the MCP config changed before the browser came back"
            else
                "the MCP config changed before the browser came back";
            r.signInEnded(.{ .sign_in_failed = .{ .server = name, .reason = reason } }, .{ .host = .config_changed });
            r.endLogin(i);
        }
        var k: usize = 0;
        while (k < r.logouts.items.len) {
            const l = r.logouts.items[k];
            if (l.server != i) {
                k += 1;
                continue;
            }
            _ = r.logouts.swapRemove(k);
            r.endLogout(l, .unanswered);
        }
        r.endRefresh(i);
        r.endServerQuestions(i);
    }

    fn endServerQuestions(r: *Runtime, i: usize) void {
        var k: usize = 0;
        while (k < r.held.items.len) {
            const req = r.held.items[k];
            if (req.url_server != i) {
                k += 1;
                continue;
            }
            r.endHeld(req, .{ .call = .{ .ended = .{ .outcome = .cancelled, .maybe_ran = false, .timed_out = false, .why = "the MCP config changed, and fx stopped the server" } } });
        }
        k = 0;
        while (k < r.required.items.len) {
            if (r.required.items[k].server != i) {
                k += 1;
                continue;
            }
            r.gpa.free(r.required.orderedRemove(k).need.params);
        }
        k = 0;
        while (k < r.url_questions.items.len) {
            if (r.url_questions.items[k].server != i) {
                k += 1;
                continue;
            }
            r.gpa.free(r.url_questions.swapRemove(k).id);
        }
    }

    fn moveServers(r: *Runtime, to: []const ?usize) void {
        for (r.tool_waiters.items) |*w| w.server = to[w.server].?;
        for (r.logins.items) |l| l.server = to[l.server].?;
        for (r.logouts.items) |*l| l.server = to[l.server].?;
        for (r.refreshes.items) |*f| f.server = to[f.server].?;
        for (r.held.items) |req| req.url_server = to[req.url_server].?;
        for (r.required.items) |*q| q.server = to[q.server].?;
        for (r.url_questions.items) |*q| q.server = to[q.server].?;
    }

    fn adoptSaved(r: *Runtime, i: usize) void {
        const s = r.resolved.servers[i];
        if (s.url == null) return;
        const found = r.ensureCredentialStore().lookup(r.gpa, s.credentialKey()) catch |err| {
            if (err != error.OutOfMemory) r.store_unread = err;
            return debug_trace.logf("mcp", "MCP saved login not read server={s} err={s}", .{ s.name, @errorName(err) });
        };
        r.store_unread = null;
        const saved = found orelse return;
        defer secret.zeroAndFree(r.gpa, saved);
        r.engine.restoreCredential(s.name, saved) catch |err| {
            return debug_trace.logf("mcp", "MCP credential not loaded server={s} err={s}", .{ s.name, @errorName(err) });
        };
        r.flags[i].signed_in = true;
        r.flags[i].tried = credentials.digest(saved);
    }

    fn callOn(r: *Runtime, name: []const u8) ?struct { handle: engine.Handle, request: *Request } {
        var it = r.calls.iterator();
        while (it.next()) |entry| {
            if (std.mem.eql(u8, entry.value_ptr.*.kind.call.server, name)) return .{ .handle = entry.key_ptr.*, .request = entry.value_ptr.* };
        }
        return null;
    }

    fn serverById(r: *const Runtime, id: u64) ?usize {
        return std.mem.findScalar(u64, r.ids, id);
    }

    fn newId(r: *Runtime) u64 {
        defer r.next_id += 1;
        return r.next_id;
    }

    fn shutdown(r: *Runtime) void {
        while (r.logins.items.len > 0) {
            const server = r.logins.items[0].server;
            const name = r.resolved.servers[server].name;
            var buf: [320]u8 = undefined;
            const reason = fmt_rt.bufPrint(&buf, "the MCP config changed before the browser came back; run /mcp login {s} again", .{name}) catch
                "the MCP config changed before the browser came back; sign in again";
            r.signInEnded(.{ .sign_in_failed = .{ .server = name, .reason = reason } }, .{ .host = .config_changed });
            r.endLogin(server);
        }
        if (r.shared) |*s| {
            var waiting = r.calls.iterator();
            while (waiting.next()) |entry| if (s.owns(entry.key_ptr.*)) s.cancel(entry.key_ptr.*);
        }
        var it = r.calls.valueIterator();
        while (it.next()) |req| r.finish(req.*, .{ .failed = error.Stopped });
        r.calls.clearRetainingCapacity();
        while (r.held.items.len > 0) r.endHeld(r.held.items[0], .{ .failed = error.Stopped });
        for (r.required.items) |q| r.gpa.free(q.need.params);
        r.required.clearRetainingCapacity();
        for (r.tool_waiters.items) |w| r.finish(w.request, .{ .failed = error.Stopped });
        r.tool_waiters.clearRetainingCapacity();
        for (r.logouts.items) |l| r.endLogout(l, .unanswered);
        r.logouts.clearRetainingCapacity();
        for (r.refreshes.items) |*f| if (f.lock) |*l| l.release();
        r.refreshes.clearRetainingCapacity();
        _ = r.drain();
        r.flush();
        if (r.shared) |*s| s.deinit();
        r.engine.deinit();
        r.pin_tracker.releaseAll(r.gpa, r.retired.load(.acquire));
    }

    fn publish(r: *Runtime) Allocator.Error!void {
        var next_arena: std.heap.ArenaAllocator = .init(r.gpa);
        errdefer next_arena.deinit();
        const a = next_arena.allocator();
        const out = try a.alloc(Status, r.resolved.servers.len);
        for (r.resolved.servers, out, 0..) |s, *o, i| {
            o.* = .{ .name = s.name, .source = s.source, .mod_name = s.mod_name, .transport = s.transport, .state = .idle, .missing = s.missing };
            if (s.held) |h| {
                o.state = switch (h) {
                    .disabled => .disabled,
                    .waiting_for_approval => .waiting_for_approval,
                    .rejected => .rejected,
                    .unsupported => .unsupported,
                    .missing_env => .missing_env,
                    .invalid_env => .invalid_env,
                };
                continue;
            }
            const st = r.statusOf(i) orelse continue;
            o.state = switch (st.phase) {
                .idle => .idle,
                .connecting => .connecting,
                .ready => .ready,
                .backoff => .retrying,
                .failed => .failed,
            };
            o.version = if (st.version) |v| try a.dupe(u8, v) else null;
            o.tools = st.tools;
            o.last_error = if (explainsFailure(st.phase)) try r.failureText(a, i) else null;
            const on_owner = if (r.shared) |*sh| sh.has(s.name) else false;
            if (!on_owner) {
                o.needs_login = r.flags[i].needs_login;
                o.signed_in = r.flags[i].signed_in;
                o.signing_in = r.loginFor(i) != null;
                if (try r.unreadText(a, i)) |why| {
                    o.state = .failed;
                    o.needs_login = false;
                    o.last_error = why;
                }
                if (o.needs_login) {
                    o.reason = try login_words.copy(a, r.flags[i].login.view());
                    if (try login_words.errorText(a, s.name, o.reason)) |text| o.last_error = text;
                }
            }
            if (o.state == .ready and !o.needs_login) {
                o.tools_error = if (st.list_refusal) |words| try a.dupe(u8, words) else null;
                o.tools_unavailable = if (o.tools_error != null) st.list_unavailable else 0;
            }
            if (o.state == .ready) {
                o.tools_pending = st.tools_pending;
                o.dropped = st.dropped;
                if (r.hostReading(i, s.name)) |read| {
                    o.dropped.merge(read.dropped);
                    o.tools = read.kept;
                }
            }
            if (r.instructionsOf(s.name)) |t| o.instructions = try a.dupe(u8, t);
        }
        r.mutex.lockUncancelable(r.io);
        defer r.mutex.unlock(r.io);
        r.snapshot_arena.deinit();
        r.snapshot_arena = next_arena;
        r.snapshot = out;
    }

    fn waitMs(r: *const Runtime) u32 {
        var wait: i64 = idle_wait_ms;
        const now = r.nowMs();
        for (r.logins.items) |l| wait = @min(wait, @max(0, l.deadline_ms - now));
        for (r.logouts.items) |l| wait = @min(wait, @max(0, l.deadline_ms - now));
        for (r.refreshes.items) |f| if (!f.sent) {
            wait = @min(wait, refresh_retry_ms);
        };
        if (r.waitsForRetired() or r.holding) wait = @min(wait, retiring_wait_ms);
        return @intCast(wait);
    }

    fn nowMs(r: *const Runtime) i64 {
        return std.Io.Clock.awake.now(r.io).toMilliseconds();
    }

    fn finish(r: *Runtime, req: *Request, result: Request.Outcome) void {
        if (req.owned) {
            if (req.owned_url) |url| r.gpa.free(url);
            switch (req.kind) {
                .answer => |*a| {
                    a.pending.deinit(r.gpa);
                    if (a.json) |json| r.gpa.free(json);
                },
                else => {},
            }
            return r.gpa.destroy(req);
        }
        r.mutex.lockUncancelable(r.io);
        var question = req.question;
        req.question = null;
        r.mutex.unlock(r.io);
        if (question) |*p| p.deinit(r.gpa);
        req.result = result;
        r.finished.append(r.gpa, req) catch req.done.set(r.io);
    }

    fn offer(r: *Runtime, req: *Request, pending: Pending) bool {
        r.mutex.lockUncancelable(r.io);
        defer r.mutex.unlock(r.io);
        if (req.question != null) return false;
        req.question = pending;
        return true;
    }

    fn callAsking(r: *Runtime, name: []const u8) ?*Request {
        r.mutex.lockUncancelable(r.io);
        defer r.mutex.unlock(r.io);
        var it = r.calls.valueIterator();
        while (it.next()) |req| {
            if (req.*.asker == null or req.*.question != null) continue;
            if (std.mem.eql(u8, req.*.kind.call.server, name)) return req.*;
        }
        return null;
    }

    fn inputQuestion(r: *Runtime, i: usize, call_handle: engine.Handle, requests: []const mcp.mrtr.Request) Allocator.Error!Pending {
        const kept = try keepRequests(r.gpa, requests);
        errdefer kept.free(r.gpa);
        const json = try r.gpa.alloc(u8, 0);
        return .{ .name = r.resolved.servers[i].name, .server = r.ids[i], .json = json, .version = r.versionCopy(i), .reply = .{ .input = .{ .call = call_handle, .requests = kept.requests, .bytes = kept.bytes } } };
    }

    fn versionCopy(r: *Runtime, i: usize) ?[]u8 {
        const version = (r.statusOf(i) orelse return null).version orelse return null;
        return r.gpa.dupe(u8, version) catch null;
    }

    fn notify(r: *Runtime, notice: Notice) void {
        if (r.options.notify) |n| n.notice(n.context, notice);
    }

    fn signInEnded(r: *Runtime, notice: Notice, reason: sign_in_events.Reason) void {
        if (signInEvent(notice)) |event| sign_in_events.record(event.server, event.kind, reason);
        r.notify(notice);
    }

    fn serverIndex(r: *const Runtime, name: []const u8) ?usize {
        for (r.resolved.servers, 0..) |s, i| if (std.mem.eql(u8, s.name, name)) return i;
        return null;
    }

    fn engineServer(r: *const Runtime, name: []const u8) ?usize {
        const i = r.serverIndex(name) orelse return null;
        return if (r.resolved.servers[i].held == null) i else null;
    }

    fn needToolsOf(r: *Runtime, name: []const u8) (engine.Error || shared_servers.Error)!void {
        if (r.shared) |*s| if (s.has(name)) {
            s.needTools(name) catch |err| {
                if (err != error.SharingUnavailable) return err;
                try r.runHere(name);
                return r.engine.needTools(name);
            };
            return;
        };
        return r.engine.needTools(name);
    }

    fn hostReading(r: *Runtime, i: usize, name: []const u8) ?dropped_tools.Reading {
        const list = r.toolListOf(name) catch return null;
        const key = list.fingerprint();
        const flags = &r.flags[i];
        if (flags.dropped_key == key) return flags.read_here;
        flags.read_here = dropped_tools.reading(r.gpa, list) catch |err| {
            debug_trace.logf("mcp", "MCP left-out tools not counted server={s} err={s}", .{ name, @errorName(err) });
            flags.dropped_key = null;
            return null;
        };
        flags.dropped_key = key;
        return flags.read_here;
    }

    fn toolListOf(r: *Runtime, name: []const u8) engine.Error!*const mcp.tools.List {
        if (r.shared) |*s| if (s.has(name)) return s.toolList(name);
        return r.engine.toolList(name);
    }

    fn callOnServer(r: *Runtime, name: []const u8, tool: []const u8, arguments: ?[]const u8) (engine.Error || shared_servers.Error)!engine.Handle {
        if (r.shared) |*s| if (s.has(name)) {
            const handle_ = s.call(name, tool, arguments) catch |err| {
                if (err != error.SharingUnavailable) return err;
                try r.runHere(name);
                return r.engine.call(name, tool, arguments);
            };
            return handle_;
        };
        return r.engine.call(name, tool, arguments);
    }

    fn callSentOf(r: *Runtime, handle_: engine.Handle) bool {
        if (r.shared) |*s| if (s.owns(handle_)) return s.callSent(handle_);
        return r.engine.callSent(handle_);
    }

    fn cancelCall(r: *Runtime, handle_: engine.Handle) engine.Error!void {
        if (r.shared) |*s| if (s.owns(handle_)) return s.cancel(handle_);
        return r.engine.cancel(handle_);
    }

    fn respondCall(r: *Runtime, handle_: engine.Handle, values: []const []const u8) (engine.Error || shared_servers.Error)!void {
        if (r.shared) |*s| if (s.owns(handle_)) return s.respond(r.gpa, handle_, values);
        return r.engine.respond(handle_, values);
    }

    fn answerOn(r: *Runtime, name: []const u8, id: mcp.core.elicitation.Id, answer: mcp.elicitation.Answer) engine.Error!void {
        if (r.shared) |*s| if (s.has(name)) return s.answerElicitation(name, id, answer);
        return r.engine.answerElicitation(name, id, answer);
    }

    fn statusOf(r: *Runtime, i: usize) ?engine.Status {
        const name = r.resolved.servers[i].name;
        if (r.shared) |*s| if (s.has(name)) return s.status(name);
        const k = std.mem.findScalar(usize, r.resolved.engine_server, i) orelse return null;
        return r.engine.status(k);
    }

    fn stderrTailOf(r: *Runtime, i: usize, out: *[mcp.stdio.tail_max]u8) ?[]const u8 {
        const name = r.resolved.servers[i].name;
        if (r.shared) |*s| if (s.has(name)) return s.stderrTail(name, out);
        const k = std.mem.findScalar(usize, r.resolved.engine_server, i) orelse return null;
        return r.engine.stderrTail(k, out);
    }

    fn instructionsOf(r: *Runtime, name: []const u8) ?[]const u8 {
        if (r.shared) |*s| if (s.has(name)) return s.instructions(name);
        return r.engine.instructions(name);
    }

    fn reconnectOf(r: *Runtime, name: []const u8) (engine.Error || shared_servers.Error)!void {
        if (r.shared) |*s| if (s.has(name)) return s.reconnect(name);
        return r.engine.reconnect(name);
    }

    fn runHere(r: *Runtime, name: []const u8) !void {
        const s = if (r.shared) |*sh| sh else return error.SharingUnavailable;
        const config_ = s.configOf(name) orelse return error.SharingUnavailable;
        const i = r.serverIndex(name) orelse return error.SharingUnavailable;
        var configs: std.ArrayList(mcp.engine.Config) = .empty;
        defer configs.deinit(r.gpa);
        try configs.appendSlice(r.gpa, r.resolved.engine);
        try configs.append(r.gpa, config_);
        var server_indexes: std.ArrayList(usize) = .empty;
        defer server_indexes.deinit(r.gpa);
        try server_indexes.appendSlice(r.gpa, r.resolved.engine_server);
        try server_indexes.append(r.gpa, i);
        try r.engine.reload(configs.items);
        _ = s.remove(name);
        const arena = r.arena.allocator();
        const engine_configs = try arena.dupe(mcp.engine.Config, configs.items);
        const engine_servers = try arena.dupe(usize, server_indexes.items);
        r.mutex.lockUncancelable(r.io);
        r.resolved.engine = engine_configs;
        r.resolved.engine_server = engine_servers;
        r.mutex.unlock(r.io);
        debug_trace.logf("mcp", "MCP server runs in this session server={s} reason=owner unavailable", .{name});
    }

    fn endToolWaiters(r: *Runtime, i: usize, how: enum { failed, needs_login }) void {
        var k: usize = 0;
        while (k < r.tool_waiters.items.len) {
            const w = r.tool_waiters.items[k];
            if (w.server != i) {
                k += 1;
                continue;
            }
            _ = r.tool_waiters.swapRemove(k);
            if (how == .needs_login) {
                r.finish(w.request, .{ .tools = .needs_login });
                continue;
            }
            const why = r.lastError(w.request.alloc, i);
            r.finish(w.request, if (why) |text| .{ .tools = .{ .failed = text } } else |err| .{ .failed = err });
        }
    }

    fn enginePhase(r: *Runtime, i: usize) ?engine.Phase {
        return if (r.statusOf(i)) |st| st.phase else null;
    }

    fn lastError(r: *Runtime, alloc: Allocator, i: usize) Allocator.Error![]u8 {
        if (try r.unreadText(alloc, i)) |why| return why;
        if (r.statusOf(i)) |st| switch (saysWhy(st.phase, st.last_error != null, st.list_refusal != null)) {
            .failure => if (try r.failureText(alloc, i)) |why| return why,
            .refusal => if (try r.refusalText(alloc, i)) |why| return why,
            .none => {},
        };
        return try alloc.dupe(u8, "the server is unavailable");
    }

    fn refusalText(r: *Runtime, alloc: Allocator, i: usize) Allocator.Error!?[]u8 {
        const st = r.statusOf(i) orelse return null;
        return if (st.list_refusal) |words| try alloc.dupe(u8, words) else null;
    }

    fn unreadText(r: *const Runtime, alloc: Allocator, i: usize) Allocator.Error!?[]u8 {
        const err = r.store_unread orelse return null;
        if (!r.flags[i].needs_login) return null;
        const store = switch (r.options.credentials) {
            .store => |s| s,
            .detect => return null,
        };
        var buffer: [256]u8 = undefined;
        return try alloc.dupe(u8, store.readFailure(&buffer, err));
    }

    fn failureText(r: *Runtime, alloc: Allocator, i: usize) Allocator.Error!?[]u8 {
        const st = r.statusOf(i) orelse return null;
        const why = st.last_error orelse return null;
        var tail_buf: [mcp.stdio.tail_max]u8 = undefined;
        const tail = r.stderrTailOf(i, &tail_buf);
        var out: std.Io.Writer.Allocating = .init(alloc);
        errdefer out.deinit();
        writeFailure(&out.writer, why, st.exit, st.stray_line, tail) catch return error.OutOfMemory;
        return try out.toOwnedSlice();
    }

    fn heldReason(r: *const Runtime, alloc: Allocator, i: usize) ?Allocator.Error![]u8 {
        const s = r.resolved.servers[i];
        const held = s.held orelse return null;
        return switch (held) {
            .disabled => alloc.dupe(u8, "the server is disabled"),
            .waiting_for_approval => alloc.dupe(u8, "the project server is waiting for approval"),
            .rejected => alloc.dupe(u8, "the project server was rejected"),
            .unsupported => alloc.dupe(u8, if (s.transport == .sse)
                "HTTP+SSE servers are not supported"
            else
                "servers of \"type\": \"acp\" are not supported: ACP v1 defines stdio, HTTP, and SSE"),
            .missing_env => fmt_rt.allocPrint(alloc, "{s} is not set", .{s.missing orelse "a variable"}),
            .invalid_env => fmt_rt.allocPrint(alloc, "{s} holds a line break or another character a header can't carry", .{s.missing orelse "a variable"}),
        };
    }

    fn copyTools(r: *Runtime, alloc: Allocator, name: []const u8) Allocator.Error![]Tool {
        const list = r.toolListOf(name) catch return &.{};
        var out: std.ArrayList(Tool) = .empty;
        var scratch: std.heap.ArenaAllocator = .init(r.gpa);
        defer scratch.deinit();
        for (0..list.len()) |k| {
            const tool = list.get(k);
            _ = scratch.reset(.retain_capacity);
            switch (try dropped_tools.read(scratch.allocator(), tool.raw)) {
                .tool => {},
                .left_out => |left_out| {
                    debug_trace.logf("mcp", "MCP tool left out server={s} tool={s} err={s}", .{ name, tool.name, @errorName(left_out.err) });
                    continue;
                },
            }
            try out.append(alloc, .{ .name = try alloc.dupe(u8, tool.name), .raw = try alloc.dupe(u8, tool.raw) });
        }
        return out.items;
    }

    fn pickUpLogin(r: *Runtime, i: usize) !bool {
        const s = r.resolved.servers[i];
        if (s.transport != .http or s.held != null or r.loginFor(i) != null) return false;
        if (!try r.takeSaved(i)) return false;
        const after_refusal = refusalRecent(r.flags[i].refused_new_ms, r.nowMs());
        r.flags[i].needs_login = false;
        r.flags[i].login.clear();
        r.flags[i].signed_in = true;
        r.flags[i].refused_new_ms = null;
        if (after_refusal) {
            debug_trace.logf("mcp", "MCP saved login taken again after a refused new login server={s}", .{s.name});
            return true;
        }
        debug_trace.logf("mcp", "MCP login saved by another fx taken server={s}", .{s.name});
        r.signInEnded(.{ .signed_in = s.name }, .none);
        return true;
    }

    fn refreshDue(r: *Runtime, i: usize) !void {
        r.endRefresh(i);
        try r.refreshes.append(r.gpa, .{ .server = i, .started_ms = r.nowMs() });
        try r.tryRefresh(&r.refreshes.items[r.refreshes.items.len - 1]);
    }

    fn tryRefresh(r: *Runtime, f: *Refresh) !void {
        const s = r.resolved.servers[f.server];
        const store = r.ensureCredentialStore();
        if (store.tryRefreshLock(s.credentialKey())) |maybe| {
            if (maybe) |lock| {
                f.lock = lock;
            } else if (!store.refreshHolderStopped(s.credentialKey(), f.started_ms, refresh_answer_ms)) {
                return;
            } else debug_trace.logf("mcp", "MCP refresh went ahead server={s} reason=another fx stopped refreshing started={d} at={d}", .{ s.name, f.started_ms, r.nowMs() });
        } else |err| debug_trace.logf("mcp", "MCP refresh went ahead server={s} reason=no refresh lock err={s}", .{ s.name, @errorName(err) });
        f.sent = true;
        const saved = store.lookup(r.gpa, s.credentialKey()) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                debug_trace.logf("mcp", "MCP saved login not read server={s} err={s}", .{ s.name, @errorName(err) });
                return r.sendRefresh(f);
            },
        };
        if (saved) |c| {
            defer secret.zeroAndFree(r.gpa, c);
            if (try r.take(f.server, c)) debug_trace.logf("mcp", "MCP refresh replaced server={s} reason=another fx refreshed", .{s.name});
        } else if (r.flags[f.server].tried != null) {
            debug_trace.logf("mcp", "MCP login ended server={s} reason=signed out in another fx", .{s.name});
            if (f.lock) |*l| l.release();
            f.lock = null;
            try r.engine.signOut(s.name);
            r.flags[f.server] = .{};
            return;
        }
        try r.sendRefresh(f);
    }

    fn sendRefresh(r: *Runtime, f: *Refresh) !void {
        if (f.lock) |*l| l.restamp();
        try r.engine.refresh(r.resolved.servers[f.server].name);
    }

    fn keepHeldSignOut(r: *Runtime, i: usize) !?KeptSignOut {
        const s = r.resolved.servers[i];
        var out: std.Io.Writer.Allocating = .init(r.gpa);
        defer {
            std.crypto.secureZero(u8, out.writer.buffer);
            out.deinit();
        }
        if (!try r.engine.writeSignOutCredential(s.name, &out.writer)) return null;
        return r.keepSignOut(out.written(), s.url.?);
    }

    fn keepSignOut(r: *Runtime, saved: []const u8, url: []const u8) ?KeptSignOut {
        var arena: std.heap.ArenaAllocator = .init(r.gpa);
        defer arena.deinit();
        const found = kept_sign_outs.tokensOf(arena.allocator(), saved, url) catch |err| {
            debug_trace.logf("mcp", "MCP sign-out not kept err={s}", .{@errorName(err)});
            return null;
        };
        const tokens = found orelse {
            debug_trace.logf("mcp", "MCP sign-out not kept reason=its login has no revocation endpoint fx may use", .{});
            return null;
        };
        const lease = kept_sign_outs.keep(r.gpa, r.ensureCredentialStore(), tokens) orelse return null;
        const token = r.gpa.dupe(u8, tokens.refresh_token) catch {
            debug_trace.logf("mcp", "MCP kept sign-out not tracked reason=out of memory", .{});
            return null;
        };
        return .{ .token = token, .lease = lease };
    }

    fn holds(r: *const Runtime, i: usize, saved: []const u8) bool {
        const tried = r.flags[i].tried orelse return false;
        return std.mem.eql(u8, &tried, &credentials.digest(saved));
    }

    fn retryRefreshes(r: *Runtime) void {
        for (r.refreshes.items) |*f| if (!f.sent) r.tryRefresh(f) catch |err| {
            debug_trace.logf("mcp", "MCP refresh not started server={s} err={s}", .{ r.resolved.servers[f.server].name, @errorName(err) });
        };
    }

    fn endRefresh(r: *Runtime, i: usize) void {
        for (r.refreshes.items, 0..) |*f, k| if (f.server == i) {
            if (f.lock) |*l| l.release();
            _ = r.refreshes.swapRemove(k);
            return;
        };
    }

    fn takeSaved(r: *Runtime, i: usize) !bool {
        const s = r.resolved.servers[i];
        const saved = r.ensureCredentialStore().lookup(r.gpa, s.credentialKey()) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                debug_trace.logf("mcp", "MCP saved login not read server={s} err={s}", .{ s.name, @errorName(err) });
                if (r.store_unread != null) r.store_unread = err;
                return false;
            },
        };
        r.store_unread = null;
        const c = saved orelse return false;
        defer secret.zeroAndFree(r.gpa, c);
        return r.take(i, c);
    }

    fn take(r: *Runtime, i: usize, saved: []const u8) !bool {
        const s = r.resolved.servers[i];
        if (r.holds(i, saved)) return false;
        r.flags[i].tried = credentials.digest(saved);
        if (!try r.engine.useCredential(s.name, saved)) {
            debug_trace.logf("mcp", "MCP saved login not usable, ignored server={s}", .{s.name});
            return false;
        }
        return true;
    }

    fn hasHttpServer(r: *const Runtime) bool {
        for (r.resolved.engine_server) |i| {
            if (r.resolved.servers[i].url != null) return true;
        }
        return false;
    }

    fn ensureCredentialStore(r: *Runtime) credentials.Store {
        switch (r.options.credentials) {
            .store => |s| return s,
            .detect => |home| {
                const store = credentials.Store.detect(r.gpa, home);
                r.options.credentials = .{ .store = store };
                return store;
            },
        }
    }

    fn restoreCredentials(r: *Runtime) void {
        defer r.credentials_restored.set(r.io);
        if (!r.hasHttpServer()) return;
        const store = r.ensureCredentialStore();
        var saved = store.snapshot(r.gpa) catch |err| {
            debug_trace.logf("mcp", "MCP credentials not loaded err={s}", .{@errorName(err)});
            r.store_unread = err;
            return;
        };
        defer saved.deinit(r.gpa);
        for (r.resolved.engine_server) |i| {
            const s = r.resolved.servers[i];
            if (s.url == null) continue;
            const credential = saved.get(s.credentialKey()) orelse continue;
            r.engine.restoreCredential(s.name, credential) catch |err| {
                debug_trace.logf("mcp", "MCP credential not loaded server={s} err={s}", .{ s.name, @errorName(err) });
                continue;
            };
            r.flags[i].signed_in = true;
            r.flags[i].tried = credentials.digest(credential);
        }
        r.publish() catch |err| debug_trace.logf("mcp", "MCP status not published err={s}", .{@errorName(err)});
    }

    fn allow(_: *anyopaque, _: []const u8, _: []const u8, _: ?[]const u8) bool {
        return true;
    }

    fn log(_: *anyopaque, server: []const u8, line: []const u8) void {
        debug_trace.logf("mcp", "MCP server stderr server={s} line={s}", .{ server, line[0..@min(line.len, 512)] });
    }

    fn onSlotDestroyed(context: *anyopaque, host_tag: u64) void {
        const r: *Runtime = @ptrCast(@alignCast(context));
        r.pin_tracker.onSlotDestroyed(r.gpa, host_tag);
    }
};

fn wakeEngine(context: *anyopaque) void {
    const r: *Runtime = @ptrCast(@alignCast(context));
    r.engine.wake();
}

fn dropReason(err: anyerror) []const u8 {
    return switch (err) {
        error.OutOfMemory => "out of memory",
        error.Stopped => "stopped",
        else => @errorName(err),
    };
}

fn declaredCapabilities(questions: elicitation.Capabilities) []const u8 {
    if (questions.form and questions.url) return "{\"elicitation\":{\"form\":{},\"url\":{}}}";
    if (questions.form) return "{\"elicitation\":{\"form\":{}}}";
    if (questions.url) return "{\"elicitation\":{\"url\":{}}}";
    return "{}";
}

fn signInEvent(notice: Notice) ?struct { server: []const u8, kind: sign_in_events.Kind } {
    return switch (notice) {
        .authorize => null,
        .signed_in => |server| .{ .server = server, .kind = .signed_in },
        .signed_in_unchecked => |server| .{ .server = server, .kind = .signed_in_unchecked },
        .sign_in_failed => |failed| .{ .server = failed.server, .kind = .sign_in_failed },
        .needs_login => |server| .{ .server = server, .kind = .needs_login },
        .not_saved => |saved| .{ .server = saved.server, .kind = .not_saved },
    };
}

fn signInFailure(buffer: []u8, why: mcp.auth.client.Failure, message: ?[]const u8) []const u8 {
    const what = switch (why) {
        .discovery => "fx couldn't find how to sign in to it",
        .registration => "it didn't register fx as a client; set oauth.client_id for it in mcp.json",
        .response => "the sign-in page returned an error",
        .mismatch => "the answer that came back wasn't for this sign-in",
        .redemption => "it didn't accept the sign-in",
        .cancelled => "the sign-in was cancelled",
        .refused => "fx has tried to sign in to it too many times; restart fx to try again",
        .insecure_endpoint => "its sign-in server uses plain HTTP, not HTTPS",
        .internal_endpoint => "its sign-in server points at an internal address fx won't contact",
        .metadata_not_json => "its sign-in metadata isn't JSON",
    };
    const ends = "." ++ std.ascii.whitespace;
    var said = std.mem.trimEnd(u8, std.mem.trimStart(u8, message orelse return what, &std.ascii.whitespace), ends);
    if (said.len > 300) {
        var end: usize = 300;
        while (end > 0 and said[end] & 0xC0 == 0x80) end -= 1;
        said = std.mem.trimEnd(u8, said[0..end], ends);
    }
    if (said.len == 0) return what;
    return fmt_rt.bufPrint(buffer, "{s} ({s})", .{ what, said }) catch what;
}

const SignInNotices = struct {
    failed: usize = 0,

    fn notice(context: *anyopaque, n: Notice) void {
        const counts: *SignInNotices = @ptrCast(@alignCast(context));
        if (n == .sign_in_failed) counts.failed += 1;
    }
};

fn explainsFailure(phase: engine.Phase) bool {
    return switch (phase) {
        .backoff, .failed => true,
        .idle, .connecting, .ready => false,
    };
}

const WhySaid = enum { failure, refusal, none };

fn saysWhy(phase: engine.Phase, has_failure: bool, has_refusal: bool) WhySaid {
    if (has_failure and explainsFailure(phase)) return .failure;
    return if (has_refusal) .refusal else .none;
}

fn writeFailure(w: *std.Io.Writer, why: []const u8, exit: ?mcp.stdio.Exit, stray: ?[]const u8, tail: ?[]const u8) std.Io.Writer.Error!void {
    try w.writeAll(describeFailure(why));
    const own = std.mem.eql(u8, why, "process");
    if (exit) |e| switch (e) {
        .code => |c| try w.print("{s} with code {d}", .{ if (own) "" else "; its process exited", c }),
        .signal => |n| try w.print("{s} on signal {d}", .{ if (own) "" else "; its process exited", n }),
    };
    if (stray) |line| try w.print("; it wrote \"{s}\" instead of MCP", .{line});
    if (tail) |t| try w.print("; its last stderr lines: \"{s}\"", .{t});
}

fn refusalRecent(refused_ms: ?i64, now_ms: i64) bool {
    const at = refused_ms orelse return false;
    return now_ms - at <= refusal_pickup_ms;
}

fn describeFailure(why: []const u8) []const u8 {
    const known = [_]struct { []const u8, []const u8 }{
        .{ "no_shared_version", "it supports no MCP version fx speaks" },
        .{ "rejected", "it refused fx's MCP version" },
        .{ "went_quiet", "it stopped answering while starting" },
        .{ "unsupported_version", "it answered with an MCP version fx doesn't support (fx speaks 2025-03-26 and newer)" },
        .{ "initialize_failed", "it refused or never answered fx's initialize request" },
        .{ "session", "its session ended" },
        .{ "initialized_timed_out", "it never answered fx's initialized notification" },
        .{ "needs_auth", "it needs a login" },
        .{ "auth_unavailable", "its login couldn't be renewed: the sign-in server didn't answer; fx tries again" },
        .{ "process", "its process exited" },
        .{ "FileNotFound", "its command was not found" },
        .{ "AccessDenied", "its command could not be run (permission denied)" },
        .{ "SslCertFileUnusable", tls_roots.unusable_file_text },
        .{ "CertificateBundleLoadFailure", tls_roots.load_failed_text },
    };
    for (known) |entry| if (std.mem.eql(u8, entry[0], why)) return entry[1];
    return why;
}

fn inputValuesOf(a: Allocator, json: []const u8, requests: []const core_mrtr.RawRequest) ?[]const []const u8 {
    const keys = a.alloc([]const u8, requests.len) catch return null;
    for (requests, keys) |request, *key| key.* = request.key;
    return inputValues(a, json, keys);
}

fn inputValues(a: Allocator, json: []const u8, keys: []const []const u8) ?[]const []const u8 {
    const values = a.alloc([]const u8, keys.len) catch return null;
    const found = a.alloc(bool, keys.len) catch return null;
    @memset(found, false);
    var fields: mcp.wire.Fields = undefined;
    fields.init(json) catch return null;
    while (fields.next() catch return null) |field| {
        for (keys, values, found) |token, *value, *seen| {
            if (seen.* or !mcp.wire.sameString(token, field.key)) continue;
            value.* = field.value;
            seen.* = true;
            break;
        }
    }
    for (found) |seen| if (!seen) return null;
    return values;
}

const KeptRequests = struct {
    requests: []core_mrtr.RawRequest,
    bytes: []u8,

    fn free(kept: KeptRequests, gpa: Allocator) void {
        gpa.free(kept.requests);
        gpa.free(kept.bytes);
    }
};

fn keepRequests(gpa: Allocator, requests: []const mcp.mrtr.Request) Allocator.Error!KeptRequests {
    var total: usize = 0;
    for (requests) |request| {
        const params: []const u8 = request.params orelse "";
        total += request.key.len + request.raw.len + params.len;
    }
    const bytes = try gpa.alloc(u8, total);
    errdefer gpa.free(bytes);
    const kept = try gpa.alloc(core_mrtr.RawRequest, requests.len);
    var at: usize = 0;
    for (requests, kept) |request, *out| {
        out.* = .{
            .key = copyInto(bytes, &at, request.key),
            .kind = switch (request.kind) {
                .elicitation => .elicitation,
                .sampling => .sampling,
                .roots => .roots,
            },
            .raw = copyInto(bytes, &at, request.raw),
            .params = if (request.params) |params| copyInto(bytes, &at, params) else null,
        };
    }
    return .{ .requests = kept, .bytes = bytes };
}

fn copyInto(bytes: []u8, at: *usize, from: []const u8) []const u8 {
    const out = bytes[at.*..][0..from.len];
    @memcpy(out, from);
    at.* += from.len;
    return out;
}

fn logUrlCallEnded(server: []const u8, step: []const u8, err: anyerror) void {
    debug_trace.logf("mcp", "MCP URL call ended server={s} step={s} err={s}", .{ server, step, @errorName(err) });
}

fn urlChoice(a: Allocator, json: ?[]const u8, n: usize) enum { accepted, declined, cancelled } {
    const answers = std.json.parseFromSliceLeaky(std.json.Value, a, json orelse return .cancelled, .{ .parse_numbers = false }) catch return .cancelled;
    if (answers != .object or answers.object.count() != n) return .cancelled;
    var declined = false;
    for (answers.object.values()) |reply| {
        if (reply != .object) return .cancelled;
        const action = reply.object.get("action") orelse return .cancelled;
        if (action != .string) return .cancelled;
        if (std.mem.eql(u8, action.string, "decline")) {
            declined = true;
        } else if (!std.mem.eql(u8, action.string, "accept")) return .cancelled;
    }
    return if (declined) .declined else .accepted;
}

fn elicitAnswer(a: Allocator, json: ?[]const u8) ?mcp.elicitation.Answer {
    const answers = std.json.parseFromSliceLeaky(std.json.Value, a, json orelse return null, .{ .parse_numbers = false }) catch return null;
    if (answers != .object) return null;
    const reply = answers.object.get("elicitation") orelse return null;
    if (reply != .object) return null;
    const action_value = reply.object.get("action") orelse return null;
    if (action_value != .string) return null;
    const action = std.meta.stringToEnum(@FieldType(mcp.elicitation.Answer, "action"), action_value.string) orelse return null;
    const content = if (reply.object.get("content")) |c| std.json.Stringify.valueAlloc(a, c, .{}) catch return null else null;
    return .{ .action = action, .content = content };
}

const data_cap = 8 * 1024;
const data_parse_max = 2 * data_cap;
const data_hold_max = 2 * data_cap;
const data_depth_max = 128;

fn boundErrorData(scratch: Allocator, alloc: Allocator, raw: []const u8) Allocator.Error!?[]const u8 {
    if (std.mem.eql(u8, raw, "null")) return null;
    if (raw.len > data_parse_max) return try cutErrorData(alloc, raw, raw.len);
    var arena: std.heap.ArenaAllocator = .init(scratch);
    defer arena.deinit();
    var held: [data_hold_max]u8 = undefined;
    const compact = (try compactText(arena.allocator(), raw, &held)) orelse {
        debug_trace.logf("mcp", "MCP error data left out reason=unreadable bytes={d}", .{raw.len});
        return null;
    };
    if (compact.len <= data_cap) return try alloc.dupe(u8, compact.head);
    return try cutErrorData(alloc, compact.head, compact.len);
}

const CompactText = struct { head: []const u8, len: usize };

fn compactText(a: Allocator, raw: []const u8, buffer: []u8) Allocator.Error!?CompactText {
    if (json_depth.exceedsDepth(raw, data_depth_max)) return null;
    const value = std.json.parseFromSliceLeaky(std.json.Value, a, raw, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    var counted: std.Io.Writer.Discarding = .init(&.{});
    text_utils.writeJsonCompact(value, &counted.writer) catch return error.OutOfMemory;
    var held: std.Io.Writer = .fixed(buffer);
    text_utils.writeJsonCompact(value, &held) catch |err| switch (err) {
        error.WriteFailed => {},
    };
    return .{ .head = held.buffered(), .len = @intCast(counted.fullCount()) };
}

fn escapedCost(char: []const u8) usize {
    if (char.len > 1) return char.len;
    return switch (char[0]) {
        '"', '\\', 0x08, 0x09, 0x0a, 0x0c, 0x0d => 2,
        0x00...0x07, 0x0b, 0x0e...0x1f => 6,
        else => 1,
    };
}

fn cutErrorData(alloc: Allocator, text: []const u8, total: usize) Allocator.Error!?[]const u8 {
    const budget = data_cap - 2;
    var end: usize = 0;
    var used: usize = 0;
    while (end < text.len) {
        const width = @min(std.unicode.utf8ByteSequenceLength(text[end]) catch 1, text.len - end);
        const cost = escapedCost(text[end..][0..width]);
        if (used + cost > budget) break;
        used += cost;
        end += width;
    }
    const prefix = text[0..end];
    if (!std.unicode.utf8ValidateSlice(prefix)) {
        debug_trace.logf("mcp", "MCP error data left out reason=not_utf8 bytes={d}", .{text.len});
        return null;
    }
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    out.writer.writeByte('"') catch return error.OutOfMemory;
    std.json.Stringify.encodeJsonStringChars(prefix, .{}, &out.writer) catch return error.OutOfMemory;
    out.writer.print(" ... [data truncated: {d} bytes, cap is {d}]\"", .{ total, data_cap }) catch return error.OutOfMemory;
    return try out.toOwnedSlice();
}

const lost_call_line_max_bytes: usize = 512;

fn lostCallLine(buf: []u8, server: []const u8, transport: []const u8, why: []const u8, protocol: ?[]const u8, status: u16, restarted: bool) []const u8 {
    var out = std.Io.Writer.fixed(buf);
    out.print("MCP call lost server={s} transport={s} why={s} protocol={s} status={d} restarted={}", .{ server, transport, why, protocol orelse "none", status, restarted }) catch {};
    return out.buffered();
}

fn copyCall(scratch: Allocator, alloc: Allocator, c: anytype) Allocator.Error!CallResult {
    const answer = c.answer orelse return .{ .ended = .{ .outcome = c.outcome, .maybe_ran = c.maybe_ran, .timed_out = c.timed_out } };
    return switch (answer) {
        .result => |res| .{ .result = .{
            .content = try alloc.dupe(u8, res.content),
            .structured = if (res.structured) |s| try alloc.dupe(u8, s) else null,
            .is_error = res.is_error,
        } },
        .failure => |f| .{
            .failure = .{
                .code = f.code,
                .message = try alloc.dupe(u8, f.message),
                .data = if (f.code == url_elicitation_required) null else if (f.data) |data| try boundErrorData(scratch, alloc, data) else null,
            },
        },
        .input_required, .invalid => .{ .ended = .{
            .outcome = if (c.outcome == .result) .malformed else c.outcome,
            .maybe_ran = true,
            .timed_out = false,
        } },
    };
}

const testing = std.testing;

const Fixture = @import("fake_server.zig").Fixture;

const PeakAllocator = struct {
    backing: Allocator,
    live: usize = 0,
    peak: usize = 0,

    fn allocator(self: *PeakAllocator) Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, return_address: usize) ?[*]u8 {
        const self: *PeakAllocator = @ptrCast(@alignCast(ctx));
        const out = self.backing.rawAlloc(len, alignment, return_address) orelse return null;
        self.live += len;
        self.peak = @max(self.peak, self.live);
        return out;
    }

    fn resize(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) bool {
        return false;
    }

    fn remap(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) ?[*]u8 {
        return null;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, return_address: usize) void {
        const self: *PeakAllocator = @ptrCast(@alignCast(ctx));
        self.live -= memory.len;
        self.backing.rawFree(memory, alignment, return_address);
    }
};

const ErrorDataScript = struct {
    bytes: []const u8,
    at: usize = 0,

    fn next(s: *ErrorDataScript) u8 {
        if (s.at >= s.bytes.len) return 0;
        defer s.at += 1;
        return s.bytes[s.at];
    }
};

fn jsonEqual(x: std.json.Value, y: std.json.Value) bool {
    if (std.meta.activeTag(x) != std.meta.activeTag(y)) return false;
    return switch (x) {
        .null => true,
        .bool => |v| v == y.bool,
        .integer => |v| v == y.integer,
        .float => |v| v == y.float,
        .number_string => |v| std.mem.eql(u8, v, y.number_string),
        .string => |v| std.mem.eql(u8, v, y.string),
        .array => |v| {
            if (v.items.len != y.array.items.len) return false;
            for (v.items, y.array.items) |item, other| if (!jsonEqual(item, other)) return false;
            return true;
        },
        .object => |v| {
            if (v.count() != y.object.count()) return false;
            var it = v.iterator();
            while (it.next()) |entry| {
                const other = y.object.get(entry.key_ptr.*) orelse return false;
                if (!jsonEqual(entry.value_ptr.*, other)) return false;
            }
            return true;
        },
    };
}
