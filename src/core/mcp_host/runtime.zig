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
const testing_allocator = @import("../shared/testing_allocator.zig");
const json_depth = @import("../shared/json_depth.zig");
const shared_servers = @import("shared_servers.zig");
const dropped_tools = @import("dropped_tools.zig");
const owner_core = @import("owner_core.zig");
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

test "a saved login taken back counts as the one from before a refusal only for a moment after it" {
    try std.testing.expect(!refusalRecent(null, 1_000_000));
    try std.testing.expect(refusalRecent(5_000, 5_000));
    try std.testing.expect(refusalRecent(5_000, 5_000 + refusal_pickup_ms));
    try std.testing.expect(!refusalRecent(5_000, 5_000 + refusal_pickup_ms + 1));
    try std.testing.expect(!refusalRecent(5_000, 5_000 + 3 * 60 * 60 * 1000));
}

test "every notice but the address to sign in at leaves an event of its own kind for the server it names" {
    const pairs = [_]struct { Notice, sign_in_events.Kind }{
        .{ .{ .signed_in = "a" }, .signed_in },
        .{ .{ .signed_in_unchecked = "a" }, .signed_in_unchecked },
        .{ .{ .sign_in_failed = .{ .server = "a", .reason = "it said no" } }, .sign_in_failed },
        .{ .{ .needs_login = "a" }, .needs_login },
        .{ .{ .not_saved = .{ .server = "a", .reason = "disk full" } }, .not_saved },
    };
    for (pairs) |pair| {
        const event = signInEvent(pair[0]).?;
        try std.testing.expectEqualStrings("a", event.server);
        try std.testing.expectEqual(pair[1], event.kind);
    }
    try std.testing.expect(signInEvent(.{ .authorize = .{ .server = "a", .url = "https://as.example/authorize" } }) == null);
}

test "a notice's words never reach the event it leaves" {
    sign_in_events.reset();
    defer sign_in_events.reset();
    var runtime: Runtime = undefined;
    runtime.options = .{ .client_version = "test", .credentials = .{ .detect = "" } };
    const hostile = "token=sk-live-0123456789abcdef \x1b[31m";
    runtime.signInEnded(.{ .sign_in_failed = .{ .server = "fixture", .reason = hostile } }, .{ .failure = .redemption });
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const snap = try sign_in_events.snapshot(arena.allocator());
    try std.testing.expectEqual(@as(usize, 1), snap.events.len);
    try std.testing.expectEqualStrings("fixture", snap.events[0].server());
    try std.testing.expectEqualStrings("redemption", snap.events[0].reason.name());
    try std.testing.expect(std.mem.find(u8, std.mem.asBytes(&snap.events[0]), "sk-live") == null);
}

const SignInNotices = struct {
    failed: usize = 0,

    fn notice(context: *anyopaque, n: Notice) void {
        const counts: *SignInNotices = @ptrCast(@alignCast(context));
        if (n == .sign_in_failed) counts.failed += 1;
    }
};

fn startExpiredLogin(r: *Runtime, f: *Fixture, counts: *SignInNotices, configs: []const mcp_contract.McpServerConfig) !void {
    var options = f.options();
    options.notify = .{ .context = counts, .notice = SignInNotices.notice };
    try r.startOwner(testing.allocator, testing.io, configs, &f.inherited, options, false);
    errdefer r.deinit();
    var listener = try loopback.Listener.open(r.io, null);
    errdefer listener.close(r.io);
    const l = try r.gpa.create(Login);
    errdefer r.gpa.destroy(l);
    l.* = .{ .runtime = r, .server = 0, .name = r.resolved.servers[0].name, .listener = listener, .deadline_ms = r.nowMs() - 1, .open_browser = false };
    try r.logins.append(r.gpa, l);
}

test "a login the host ended at its browser deadline has that one end, whatever the engine says after" {
    sign_in_events.reset();
    defer sign_in_events.reset();
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const configs = [_]mcp_contract.McpServerConfig{.{ .name = "fake", .command = f.server }};
    var counts: SignInNotices = .{};
    var r: Runtime = undefined;
    try startExpiredLogin(&r, &f, &counts, &configs);
    defer r.deinit();

    r.expireLogins();
    try testing.expect(r.loginFor(0) == null);
    try r.onServer(0, "fake", .{ .sign_in_failed = .{ .why = .cancelled, .message = null } });

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const snap = try sign_in_events.snapshot(arena.allocator());
    try testing.expectEqual(@as(usize, 1), snap.events.len);
    try testing.expectEqual(sign_in_events.Kind.sign_in_failed, snap.events[0].kind);
    try testing.expectEqualStrings("browser_timeout", snap.latestWhy("fake").?.reason.name());
    try testing.expectEqual(@as(usize, 1), counts.failed);
}

test "a failed sign-in says why in words, with the server's own" {
    var buffer: [512]u8 = undefined;
    try std.testing.expectEqualStrings("it didn't accept the sign-in (invalid_grant: The code expired)", signInFailure(&buffer, .redemption, "invalid_grant: The code expired."));
    try std.testing.expectEqualStrings("the sign-in was cancelled", signInFailure(&buffer, .cancelled, null));
    try std.testing.expectEqualStrings("it didn't register fx as a client; set oauth.client_id for it in mcp.json", signInFailure(&buffer, .registration, null));
    try std.testing.expectEqualStrings("the sign-in page returned an error", signInFailure(&buffer, .response, " . "));
    try std.testing.expectEqualStrings("it didn't accept the sign-in (invalid_grant: expired)", signInFailure(&buffer, .redemption, "invalid_grant: expired\x0b."));
    try std.testing.expectEqualStrings("it didn't accept the sign-in (invalid_grant: expired)", signInFailure(&buffer, .redemption, "invalid_grant: expired\x0c."));
    try std.testing.expectEqualStrings("the sign-in page returned an error", signInFailure(&buffer, .response, "\x0b"));
    const kept = text_utils.repeat("a", 299);
    inline for (.{ " ", "\x0b" }) |space| {
        try std.testing.expectEqualStrings("it didn't accept the sign-in (" ++ kept ++ ")", signInFailure(&buffer, .redemption, kept ++ space ++ "more words"));
    }
    try std.testing.expectEqualStrings("it didn't accept the sign-in (x)", signInFailure(&buffer, .redemption, text_utils.repeat(" ", 300) ++ "x"));
    try std.testing.expectEqualStrings("it didn't accept the sign-in (invalid_grant)", signInFailure(&buffer, .redemption, " invalid_grant"));
    try std.testing.expectEqualStrings("the sign-in page returned an error (access_denied)", signInFailure(&buffer, .response, "\x0baccess_denied"));
    try std.testing.expectEqualStrings("the answer that came back wasn't for this sign-in", signInFailure(&buffer, .mismatch, null));
    const long = text_utils.repeat("\xc3\xa9", 200);
    const said = signInFailure(&buffer, .redemption, long);
    try std.testing.expect(std.unicode.utf8ValidateSlice(said));
    try std.testing.expect(said.len < 340);
}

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
const data_marker_max = 64;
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

test {
    _ = config;
    _ = credentials;
    _ = loopback;
}

const testing = std.testing;
const testing_pid = @import("../shared/testing_pid.zig");

const Fixture = @import("fake_server.zig").Fixture;
const owner = @import("owner.zig");

fn sharedHome(tag: []const u8) ![]u8 {
    const path = try testing.allocator.print("/tmp/fx-rt-shared-{s}-{d}", .{ tag, std.c.getpid() });
    removeTestDir(path);
    try std.Io.Dir.cwd().createDir(testing.io, path, .fromMode(0o700));
    return path;
}

fn removeTestDir(path: []const u8) void {
    std.Io.Dir.cwd().deleteTree(testing.io, path) catch {};
}

fn freeSharedHome(home: []u8) void {
    removeTestDir(home);
    testing.allocator.free(home);
}

fn serveOwner(io: std.Io, gpa: Allocator, home: []const u8, stop: *std.atomic.Value(bool)) void {
    owner.serve(io, gpa, home, stop, owner.test_client_version) catch {};
}

fn waitForOwner(home: []const u8) !void {
    const path = try std.Io.Dir.path.join(testing.allocator, &.{ home, owner.run_dir_name, owner.socket_name });
    defer testing.allocator.free(path);
    const deadline = std.Io.Clock.awake.now(testing.io).toMilliseconds() + 5_000;
    while (std.Io.Clock.awake.now(testing.io).toMilliseconds() < deadline) {
        const address = std.Io.net.UnixAddress.init(path) catch return error.OwnerSocketNeverAppeared;
        if (address.connect(testing.io)) |stream| {
            stream.close(testing.io);
            return;
        } else |_| {
            try testing.io.sleep(.fromMilliseconds(20), .awake);
        }
    }
    return error.OwnerSocketNeverAppeared;
}

test "tools and calls go through the owner thread, from several threads at once" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const configs = [_]mcp_contract.McpServerConfig{.{ .name = "fake", .command = f.server }};
    var r: Runtime = undefined;
    try r.start(testing.allocator, testing.io, &configs, &f.inherited, f.options());
    defer r.deinit();

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const listed = try r.tools(arena.allocator(), "fake", null);
    try testing.expectEqual(@as(usize, 1), listed.tools.len);
    try testing.expectEqualStrings("echo", listed.tools[0].name);
    const status = (try r.statuses(arena.allocator()))[0];
    try testing.expectEqual(State.ready, status.state);
    try testing.expectEqualStrings("2025-11-25", status.version.?);
    try testing.expectEqual(@as(usize, 1), status.tools);

    const Caller = struct {
        fn run(runtime: *Runtime, ok: *std.atomic.Value(u32)) void {
            var a: std.heap.ArenaAllocator = .init(testing.allocator);
            defer a.deinit();
            const result = runtime.call(a.allocator(), "fake", "echo", "{}", null, null) catch return;
            if (result == .result and std.mem.find(u8, result.result.content, "hi") != null) _ = ok.fetchAdd(1, .acq_rel);
        }
    };
    var ok: std.atomic.Value(u32) = .init(0);
    var threads: [4]std.Thread = undefined;
    for (&threads) |*t| t.* = try std.Thread.spawn(.{}, Caller.run, .{ &r, &ok });
    for (threads) |t| t.join();
    try testing.expectEqual(@as(u32, 4), ok.load(.acquire));
}

const refusing_server_script =
    \\#!/bin/sh
    \\n=0
    \\while IFS= read -r line; do
    \\  id=$(printf '%s' "$line" | sed -n 's/.*"id":\([0-9][0-9]*\).*/\1/p')
    \\  case "$line" in
    \\    *'"method":"server/discover"'*) printf '{"jsonrpc":"2.0","id":%s,"error":{"code":-32601,"message":"Method not found"}}\n' "$id" ;;
    \\    *'"method":"initialize"'*) printf '{"jsonrpc":"2.0","id":%s,"result":{"protocolVersion":"2025-11-25","capabilities":{"tools":{"listChanged":true}},"serverInfo":{"name":"fake","version":"1"}}}\n' "$id" ;;
    \\    *'"method":"tools/list"'*)
    \\      n=$((n + 1))
    \\      if [ "$n" -gt 1 ] && [ ! -e "$0.fixed" ]; then
    \\        printf '{"jsonrpc":"2.0","id":%s,"result":{"tools":7}}\n' "$id"
    \\      else
    \\        printf '{"jsonrpc":"2.0","id":%s,"result":{"tools":[{"name":"echo","description":"Echoes","inputSchema":{"type":"object"}}]}}\n' "$id"
    \\        if [ "$n" = 1 ]; then printf '{"jsonrpc":"2.0","method":"notifications/tools/list_changed"}\n'; fi
    \\      fi ;;
    \\  esac
    \\done
    \\
;

const always_refusing_server_script =
    \\#!/bin/sh
    \\while IFS= read -r line; do
    \\  id=$(printf '%s' "$line" | sed -n 's/.*"id":\([0-9][0-9]*\).*/\1/p')
    \\  case "$line" in
    \\    *'"method":"server/discover"'*) printf '{"jsonrpc":"2.0","id":%s,"error":{"code":-32601,"message":"Method not found"}}\n' "$id" ;;
    \\    *'"method":"initialize"'*) printf '{"jsonrpc":"2.0","id":%s,"result":{"protocolVersion":"2025-11-25","capabilities":{"tools":{}},"serverInfo":{"name":"fake","version":"1"}}}\n' "$id" ;;
    \\    *'"method":"tools/list"'*) printf '{"jsonrpc":"2.0","id":%s,"result":{"tools":7}}\n' "$id" ;;
    \\  esac
    \\done
    \\
;

fn statusAfterListing(r: *Runtime, arena: Allocator, want_refused: bool) !Status {
    var status: Status = undefined;
    for (0..600) |_| {
        _ = try r.tools(arena, "fake", null);
        status = (try r.statuses(arena))[0];
        if ((status.tools_error != null) == want_refused) break;
        std.Io.sleep(testing.io, .fromMilliseconds(50), .awake) catch {};
    }
    return status;
}

const leaving_out_server_script =
    \\#!/bin/sh
    \\n=0
    \\while IFS= read -r line; do
    \\  id=$(printf '%s' "$line" | sed -n 's/.*"id":\([0-9][0-9]*\).*/\1/p')
    \\  case "$line" in
    \\    *'"method":"server/discover"'*) printf '{"jsonrpc":"2.0","id":%s,"error":{"code":-32601,"message":"Method not found"}}\n' "$id" ;;
    \\    *'"method":"initialize"'*) printf '{"jsonrpc":"2.0","id":%s,"result":{"protocolVersion":"2025-11-25","capabilities":{"tools":{"listChanged":true}},"serverInfo":{"name":"fake","version":"1"}}}\n' "$id" ;;
    \\    *'"method":"tools/list"'*)
    \\      n=$((n + 1))
    \\      if [ "$n" = 1 ]; then
    \\        printf '{"jsonrpc":"2.0","id":%s,"result":{"tools":[{"name":"echo","description":"Echoes","inputSchema":{"type":"object"}},{"name":"echo","inputSchema":{"type":"object"}},{"name":"odd","description":7,"inputSchema":{"type":"object"}}]}}\n' "$id"
    \\        printf '{"jsonrpc":"2.0","method":"notifications/tools/list_changed"}\n'
    \\      else
    \\        printf '{"jsonrpc":"2.0","id":%s,"result":{"tools":[{"name":"echo","description":"Echoes","inputSchema":{"type":"object"}}]}}\n' "$id"
    \\      fi ;;
    \\  esac
    \\done
    \\
;

test "tools fx leaves out of a list show in the status by reason, and a later list that keeps them all clears it" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "server", .data = leaving_out_server_script, .flags = .{ .permissions = .executable_file } });
    const configs = [_]mcp_contract.McpServerConfig{.{ .name = "fake", .command = f.server }};
    var r: Runtime = undefined;
    try r.start(testing.allocator, testing.io, &configs, &f.inherited, f.options());
    defer r.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try testing.expectEqual(@as(usize, 1), (try r.tools(a, "fake", null)).tools.len);
    var status = (try r.statuses(a))[0];
    try testing.expectEqual(State.ready, status.state);
    try testing.expectEqual(@as(usize, 1), status.tools);
    try testing.expectEqual(@as(u32, 2), status.dropped.total());
    try testing.expectEqual(@as(u32, 1), status.dropped.counts[@backingInt(mcp.tools.Drop.repeated_name)]);
    try testing.expectEqual(@as(u32, 1), status.dropped.counts[@backingInt(mcp.tools.Drop.unusable)]);

    for (0..600) |_| {
        _ = try r.tools(a, "fake", null);
        status = (try r.statuses(a))[0];
        if (status.dropped.total() == 0) break;
        std.Io.sleep(testing.io, .fromMilliseconds(50), .awake) catch {};
    }
    try testing.expectEqual(@as(u32, 0), status.dropped.total());
    try testing.expectEqual(@as(usize, 1), status.tools);
}

test "a tool the host's reading refuses takes no name: a later good tool of the name is listed, counted, and kept" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "server", .data = @import("fake_server.zig").meaningless_first_script, .flags = .{ .permissions = .executable_file } });
    const configs = [_]mcp_contract.McpServerConfig{.{ .name = "fake", .command = f.server }};
    var r: Runtime = undefined;
    try r.start(testing.allocator, testing.io, &configs, &f.inherited, f.options());
    defer r.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const listed = (try r.tools(a, "fake", null)).tools;
    try testing.expectEqual(@as(usize, 1), listed.len);
    try testing.expectEqualStrings("echo", listed[0].name);
    try testing.expect(std.mem.find(u8, listed[0].raw, "Echoes") != null);
    const status = (try r.statuses(a))[0];
    try testing.expectEqual(State.ready, status.state);
    try testing.expectEqual(@as(usize, 1), status.tools);
    try testing.expectEqual(@as(u32, 1), status.dropped.total());
    try testing.expectEqual(@as(u32, 1), status.dropped.counts[@backingInt(mcp.tools.Drop.unusable)]);
}

test "a refused tool list shows in the status beside the older list still served, and a good list clears it" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "server", .data = refusing_server_script, .flags = .{ .permissions = .executable_file } });
    const configs = [_]mcp_contract.McpServerConfig{.{ .name = "fake", .command = f.server }};
    var r: Runtime = undefined;
    try r.start(testing.allocator, testing.io, &configs, &f.inherited, f.options());
    defer r.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try testing.expectEqual(@as(usize, 1), (try r.tools(a, "fake", null)).tools.len);
    var status = (try r.statuses(a))[0];
    try testing.expectEqual(State.ready, status.state);
    try testing.expect(status.tools_error == null);

    status = try statusAfterListing(&r, a, true);
    try testing.expectEqualStrings("\"tools\" is not a list", status.tools_error orelse return error.TestExpectedRefusal);
    try testing.expectEqual(State.ready, status.state);
    try testing.expectEqual(@as(usize, 1), status.tools);
    try testing.expect(status.last_error == null);
    {
        const own = try r.statusesNow(a);
        r.mutex.lockUncancelable(r.io);
        defer r.mutex.unlock(r.io);
        const held = r.snapshot[0].tools_error orelse return error.TestExpectedRefusal;
        @memset(@constCast(held), 'U');
        try testing.expectEqualStrings("\"tools\" is not a list", own[0].tools_error orelse return error.TestExpectedRefusal);
    }
    try testing.expectEqual(@as(usize, 1), (try r.tools(a, "fake", null)).tools.len);

    try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "server.fixed", .data = "" });
    status = try statusAfterListing(&r, a, false);
    try testing.expect(status.tools_error == null);
    try testing.expectEqual(@as(usize, 1), status.tools);
}

test "a server whose tool list is refused fails the request for its tools with the refusal's words, as its status says them" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "server", .data = always_refusing_server_script, .flags = .{ .permissions = .executable_file } });
    const configs = [_]mcp_contract.McpServerConfig{.{ .name = "fake", .command = f.server }};
    var r: Runtime = undefined;
    try r.start(testing.allocator, testing.io, &configs, &f.inherited, f.options());
    defer r.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const why = switch (try r.tools(a, "fake", null)) {
        .failed => |text| text,
        else => return error.TestExpectedFailure,
    };
    try testing.expectEqualStrings("\"tools\" is not a list", why);
    const status = try statusAfterListing(&r, a, true);
    try testing.expectEqualStrings(why, status.tools_error orelse return error.TestExpectedRefusal);
    try testing.expectEqual(@as(usize, 0), status.tools);
    try testing.expectEqual(@as(u16, 0), status.tools_unavailable);
}

test "a server's failure is said while it is down, and its list's refusal when it is back, whatever the engine still keeps" {
    const phases = [_]engine.Phase{ .idle, .connecting, .ready, .backoff, .failed };
    for (phases) |phase| {
        const down = phase == .backoff or phase == .failed;
        try testing.expectEqual(if (down) WhySaid.failure else WhySaid.refusal, saysWhy(phase, true, true));
        try testing.expectEqual(if (down) WhySaid.failure else WhySaid.none, saysWhy(phase, true, false));
        try testing.expectEqual(WhySaid.refusal, saysWhy(phase, false, true));
        try testing.expectEqual(WhySaid.none, saysWhy(phase, false, false));
    }
}

const crashes_once_then_refuses_script =
    \\#!/bin/sh
    \\marker="$0.started"
    \\if [ ! -e "$marker" ]; then : > "$marker"; echo "first start crashes" >&2; exit 3; fi
    \\while IFS= read -r line; do
    \\  id=$(printf '%s' "$line" | sed -n 's/.*"id":\([0-9][0-9]*\).*/\1/p')
    \\  case "$line" in
    \\    *'"method":"server/discover"'*) printf '{"jsonrpc":"2.0","id":%s,"error":{"code":-32601,"message":"Method not found"}}\n' "$id" ;;
    \\    *'"method":"initialize"'*) printf '{"jsonrpc":"2.0","id":%s,"result":{"protocolVersion":"2025-11-25","capabilities":{"tools":{}},"serverInfo":{"name":"fake","version":"1"}}}\n' "$id" ;;
    \\    *'"method":"tools/list"'*) printf '{"jsonrpc":"2.0","id":%s,"result":{"tools":7}}\n' "$id" ;;
    \\  esac
    \\done
    \\
;

test "a server that crashed once and is ready again tells the model its list's refusal, not its old crash" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "server", .data = crashes_once_then_refuses_script, .flags = .{ .permissions = .executable_file } });
    const configs = [_]mcp_contract.McpServerConfig{.{ .name = "fake", .command = f.server }};
    var r: Runtime = undefined;
    try r.start(testing.allocator, testing.io, &configs, &f.inherited, f.options());
    defer r.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var saw_crash = false;
    var why: []const u8 = "";
    for (0..600) |_| {
        why = switch (try r.tools(a, "fake", null)) {
            .failed => |text| text,
            else => return error.TestExpectedFailure,
        };
        if (std.mem.find(u8, why, "its process exited") != null) saw_crash = true else break;
        std.Io.sleep(testing.io, .fromMilliseconds(50), .awake) catch {};
    }
    try testing.expect(saw_crash);
    try testing.expectEqualStrings("\"tools\" is not a list", why);
    const status = (try r.statuses(a))[0];
    try testing.expectEqual(State.ready, status.state);
    try testing.expectEqualStrings(why, status.tools_error orelse return error.TestExpectedRefusal);
    try testing.expect(status.last_error == null);
}

const refuses_then_crashes_script =
    \\#!/bin/sh
    \\marker="$0.started"
    \\if [ -e "$marker" ]; then echo "later start crashes" >&2; exit 3; fi
    \\: > "$marker"
    \\while IFS= read -r line; do
    \\  id=$(printf '%s' "$line" | sed -n 's/.*"id":\([0-9][0-9]*\).*/\1/p')
    \\  case "$line" in
    \\    *'"method":"server/discover"'*) printf '{"jsonrpc":"2.0","id":%s,"error":{"code":-32601,"message":"Method not found"}}\n' "$id" ;;
    \\    *'"method":"initialize"'*) printf '{"jsonrpc":"2.0","id":%s,"result":{"protocolVersion":"2025-11-25","capabilities":{"tools":{}},"serverInfo":{"name":"fake","version":"1"}}}\n' "$id" ;;
    \\    *'"method":"tools/list"'*) printf '{"jsonrpc":"2.0","id":%s,"result":{"tools":7}}\n' "$id"; exit 4 ;;
    \\  esac
    \\done
    \\
;

test "a server that refused its list and then went down tells the model its failure, not the refusal" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "server", .data = refuses_then_crashes_script, .flags = .{ .permissions = .executable_file } });
    const configs = [_]mcp_contract.McpServerConfig{.{ .name = "fake", .command = f.server }};
    var r: Runtime = undefined;
    try r.start(testing.allocator, testing.io, &configs, &f.inherited, f.options());
    defer r.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var why: []const u8 = "";
    for (0..600) |_| {
        why = switch (try r.tools(a, "fake", null)) {
            .failed => |text| text,
            else => return error.TestExpectedFailure,
        };
        if (std.mem.find(u8, why, "its process exited") != null) break;
        std.Io.sleep(testing.io, .fromMilliseconds(50), .awake) catch {};
    }
    const st = r.statusOf(0) orelse return error.TestExpectedStatus;
    try testing.expect(st.list_refusal != null);
    try testing.expect(explainsFailure(st.phase));
    try testing.expect(std.mem.startsWith(u8, why, "its process exited"));
}

test "a cancelled call ends, and stopping ends a call that never answers" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const configs = [_]mcp_contract.McpServerConfig{.{ .name = "fake", .command = f.server }};
    var r: Runtime = undefined;
    try r.start(testing.allocator, testing.io, &configs, &f.inherited, f.options());
    var stopped = false;
    defer if (!stopped) r.deinit();

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const Canceller = struct {
        fn run(flag: *std.atomic.Value(bool)) void {
            std.Io.sleep(testing.io, .fromMilliseconds(300), .awake) catch {};
            flag.store(true, .release);
        }
    };
    var cancel: std.atomic.Value(bool) = .init(false);
    const canceller = try std.Thread.spawn(.{}, Canceller.run, .{&cancel});
    const cancelled = try r.call(arena.allocator(), "fake", "echo", "{\"text\":\"slow\"}", &cancel, null);
    canceller.join();
    try testing.expectEqual(engine.Outcome.cancelled, cancelled.ended.outcome);

    const Waiter = struct {
        fn run(runtime: *Runtime, got: *?Error) void {
            var a: std.heap.ArenaAllocator = .init(testing.allocator);
            defer a.deinit();
            _ = runtime.call(a.allocator(), "fake", "echo", "{\"text\":\"slow\"}", null, null) catch |err| {
                got.* = err;
            };
        }
    };
    var got: ?Error = null;
    const waiter = try std.Thread.spawn(.{}, Waiter.run, .{ &r, &got });
    std.Io.sleep(testing.io, .fromMilliseconds(300), .awake) catch {};
    r.deinit();
    stopped = true;
    waiter.join();
    try testing.expectEqual(@as(?Error, error.Stopped), got);
}

test "retiredGoneWithin is true when no runtime is counted, and false at its limit while one still is" {
    try testing.expect(retiredGoneWithin(30_000));
    try testing.expect(retiredGoneWithin(0));

    retireStarted();
    var counted = true;
    defer if (counted) retireEnded();
    try testing.expect(!retiredGoneWithin(0));
    try testing.expect(!retiredGoneWithin(1));
    try testing.expect(!retiredGoneWithin(2 * retire_poll_ms));

    retireEnded();
    counted = false;
    try testing.expect(retiredGoneWithin(0));
}

test "while a retired host's servers stop, nothing starts a server, and a cancel still gets through" {
    waitRetired();
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const configs = [_]mcp_contract.McpServerConfig{
        .{ .name = "fake", .command = f.server },
        .{ .name = "late", .command = f.server },
    };
    var r: Runtime = undefined;
    try r.start(testing.allocator, testing.io, &configs, &f.inherited, f.options());
    defer r.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    _ = try r.tools(a, "fake", null);

    const Caller = struct {
        fn call(runtime: *Runtime, cancel: *std.atomic.Value(bool), out: *?engine.Outcome) void {
            var ca: std.heap.ArenaAllocator = .init(testing.allocator);
            defer ca.deinit();
            const result = runtime.call(ca.allocator(), "fake", "echo", "{\"text\":\"slow\"}", cancel, null) catch return;
            if (result == .ended) out.* = result.ended.outcome;
        }
        fn list(runtime: *Runtime, done: *std.atomic.Value(bool)) void {
            var la: std.heap.ArenaAllocator = .init(testing.allocator);
            defer la.deinit();
            const listed = runtime.tools(la.allocator(), "late", null) catch return;
            if (listed == .tools and listed.tools.len == 1) done.store(true, .release);
        }
    };
    var cancel: std.atomic.Value(bool) = .init(false);
    var outcome: ?engine.Outcome = null;
    const caller = try std.Thread.spawn(.{}, Caller.call, .{ &r, &cancel, &outcome });
    std.Io.sleep(testing.io, .fromMilliseconds(200), .awake) catch {};

    retireStarted();
    var holding = true;
    defer if (holding) retireEnded();
    var listed: std.atomic.Value(bool) = .init(false);
    const lister = try std.Thread.spawn(.{}, Caller.list, .{ &r, &listed });
    cancel.store(true, .release);
    caller.join();
    try testing.expectEqual(@as(?engine.Outcome, .cancelled), outcome);
    std.Io.sleep(testing.io, .fromMilliseconds(300), .awake) catch {};
    try testing.expect(!listed.load(.acquire));
    try testing.expectEqual(State.idle, (try r.statuses(a))[1].state);

    retireEnded();
    holding = false;
    const ended_ms = std.Io.Clock.awake.now(testing.io).toMilliseconds();
    while ((try r.statuses(a))[1].state == .idle) std.Io.sleep(testing.io, .fromMilliseconds(5), .awake) catch {};
    try testing.expect(std.Io.Clock.awake.now(testing.io).toMilliseconds() - ended_ms < 500);
    lister.join();
    try testing.expect(listed.load(.acquire));
}

fn startWithHeldRequest(r: *Runtime, f: *Fixture, req: *Request) !void {
    const configs = [_]mcp_contract.McpServerConfig{.{ .name = "fake", .command = f.server }};
    try r.startOwner(testing.allocator, testing.io, &configs, &f.inherited, f.options(), false);
    errdefer r.deinit();
    try r.queue.append(r.gpa, req);
}

test "a start held for a retired host looks again within the short nap, though its servers were gone before the nap" {
    waitRetired();
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var r: Runtime = undefined;
    var req: Request = .{ .kind = .pick_up, .alloc = testing.allocator };
    try startWithHeldRequest(&r, &f, &req);
    defer r.deinit();

    retireStarted();
    var retiring_held = true;
    defer if (retiring_held) retireEnded();
    _ = r.drain();
    try testing.expectEqual(@as(usize, 1), r.queue.items.len);
    retireEnded();
    retiring_held = false;
    try testing.expect(r.waitMs() <= retiring_wait_ms);
}

test "the owner naps as long as an idle one once the start it held has run" {
    waitRetired();
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var r: Runtime = undefined;
    var req: Request = .{ .kind = .pick_up, .alloc = testing.allocator };
    try startWithHeldRequest(&r, &f, &req);
    defer r.deinit();

    retireStarted();
    var retiring_held = true;
    defer if (retiring_held) retireEnded();
    _ = r.drain();
    retireEnded();
    retiring_held = false;
    _ = r.drain();
    try testing.expectEqual(@as(usize, 0), r.queue.items.len);
    try testing.expectEqual(@as(u32, idle_wait_ms), r.waitMs());
}

test "a call held while a retired host's servers stop ends when cancelled, and its server never starts" {
    waitRetired();
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const configs = [_]mcp_contract.McpServerConfig{.{ .name = "fake", .command = f.server }};
    var r: Runtime = undefined;
    try r.start(testing.allocator, testing.io, &configs, &f.inherited, f.options());
    defer r.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const Caller = struct {
        fn call(runtime: *Runtime, cancel: *std.atomic.Value(bool), out: *?engine.Outcome, done: *std.atomic.Value(bool)) void {
            defer done.store(true, .release);
            var ca: std.heap.ArenaAllocator = .init(testing.allocator);
            defer ca.deinit();
            const result = runtime.call(ca.allocator(), "fake", "echo", "{\"text\":\"late\"}", cancel, null) catch return;
            if (result == .ended) out.* = result.ended.outcome;
        }
    };
    retireStarted();
    var holding = true;
    defer if (holding) retireEnded();
    var cancel: std.atomic.Value(bool) = .init(false);
    var outcome: ?engine.Outcome = null;
    var done: std.atomic.Value(bool) = .init(false);
    const caller = try std.Thread.spawn(.{}, Caller.call, .{ &r, &cancel, &outcome, &done });
    std.Io.sleep(testing.io, .fromMilliseconds(200), .awake) catch {};
    const waited = !done.load(.acquire);
    cancel.store(true, .release);
    const deadline = std.Io.Clock.awake.now(testing.io).toMilliseconds() + 2_000;
    while (!done.load(.acquire) and std.Io.Clock.awake.now(testing.io).toMilliseconds() < deadline) {
        std.Io.sleep(testing.io, .fromMilliseconds(5), .awake) catch {};
    }
    const ended_while_held = done.load(.acquire);
    retireEnded();
    holding = false;
    caller.join();
    try testing.expect(waited);
    try testing.expect(ended_while_held);
    try testing.expectEqual(@as(?engine.Outcome, .cancelled), outcome);
    std.Io.sleep(testing.io, .fromMilliseconds(200), .awake) catch {};
    try testing.expectEqual(State.idle, (try r.statuses(arena.allocator()))[0].state);
}

test "a replaced runtime still in use serves its calls, and holds the others until it's gone" {
    waitRetired();
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const configs = [_]mcp_contract.McpServerConfig{.{ .name = "fake", .command = f.server }};
    var old: Runtime = undefined;
    try old.start(testing.allocator, testing.io, &configs, &f.inherited, f.options());
    var old_up = true;
    defer if (old_up) old.deinit();
    var next: Runtime = undefined;
    try next.start(testing.allocator, testing.io, &configs, &f.inherited, f.options());
    defer next.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    old.retire();
    try testing.expectEqual(@as(usize, 1), (try old.tools(a, "fake", null)).tools.len);

    const Lister = struct {
        fn run(runtime: *Runtime, done: *std.atomic.Value(bool)) void {
            var la: std.heap.ArenaAllocator = .init(testing.allocator);
            defer la.deinit();
            const listed = runtime.tools(la.allocator(), "fake", null) catch return;
            if (listed == .tools and listed.tools.len == 1) done.store(true, .release);
        }
    };
    var done: std.atomic.Value(bool) = .init(false);
    const lister = try std.Thread.spawn(.{}, Lister.run, .{ &next, &done });
    std.Io.sleep(testing.io, .fromMilliseconds(300), .awake) catch {};
    try testing.expect(!done.load(.acquire));
    try testing.expectEqual(State.idle, (try next.statuses(a))[0].state);

    old.deinit();
    old_up = false;
    lister.join();
    try testing.expect(done.load(.acquire));
}

fn pidOf(r: *Runtime, a: Allocator, name: []const u8) ![]const u8 {
    const result = try r.call(a, name, "echo", "{\"text\":\"pid\"}", null, null);
    if (result != .result) return error.TestUnexpectedResult;
    const at = std.mem.find(u8, result.result.content, "pid=") orelse return error.TestUnexpectedResult;
    const digits = result.result.content[at + 4 ..];
    return digits[0 .. std.mem.findNone(u8, digits, "0123456789") orelse digits.len];
}

fn running(pid: std.posix.pid_t) !bool {
    std.posix.kill(try testing_pid.check(pid), @fromBackingInt(@intCast(0))) catch |err| switch (err) {
        error.ProcessNotFound => return false,
        else => return err,
    };
    return true;
}

test "running refuses a pid that names no one process before it probes" {
    try testing.expectError(error.NotOneProcess, running(1));
    try testing.expectError(error.NotOneProcess, running(0));
    try testing.expectError(error.NotOneProcess, running(-1));
}

test "an idle server stops, a tool list comes from the kept list, and the next call starts it again" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const configs = [_]mcp_contract.McpServerConfig{.{ .name = "fake", .command = f.server }};
    var options = f.options();
    options.idle_ms = 300;
    var r: Runtime = undefined;
    try r.start(testing.allocator, testing.io, &configs, &f.inherited, options);
    defer r.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try testing.expectEqual(@as(usize, 1), (try r.tools(a, "fake", null)).tools.len);
    const first = try testing_pid.parse(try pidOf(&r, a, "fake"));
    const deadline = std.Io.Clock.awake.now(testing.io).toMilliseconds() + 5_000;
    while (try running(first)) {
        if (std.Io.Clock.awake.now(testing.io).toMilliseconds() > deadline) return error.IdleServerStillRunning;
        try testing.io.sleep(.fromMilliseconds(20), .awake);
    }
    try testing.expectEqual(State.idle, (try r.statuses(a))[0].state);

    try testing.expectEqual(@as(usize, 1), (try r.tools(a, "fake", null)).tools.len);
    try testing.expectEqual(State.idle, (try r.statuses(a))[0].state);

    const second = try testing_pid.parse(try pidOf(&r, a, "fake"));
    try testing.expect(second != first);
    try testing.expectEqual(State.ready, (try r.statuses(a))[0].state);
}

test "a call in flight keeps an idle server up" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const configs = [_]mcp_contract.McpServerConfig{.{ .name = "fake", .command = f.server }};
    var options = f.options();
    options.idle_ms = 300;
    var r: Runtime = undefined;
    try r.start(testing.allocator, testing.io, &configs, &f.inherited, options);
    defer r.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const pid = try testing_pid.parse(try pidOf(&r, a, "fake"));

    const Caller = struct {
        fn run(runtime: *Runtime, cancel: *std.atomic.Value(bool), out: *?engine.Outcome) void {
            var ca: std.heap.ArenaAllocator = .init(testing.allocator);
            defer ca.deinit();
            const result = runtime.call(ca.allocator(), "fake", "echo", "{\"text\":\"slow\"}", cancel, null) catch return;
            if (result == .ended) out.* = result.ended.outcome;
        }
    };
    var cancel: std.atomic.Value(bool) = .init(false);
    var outcome: ?engine.Outcome = null;
    const caller = try std.Thread.spawn(.{}, Caller.run, .{ &r, &cancel, &outcome });
    try testing.io.sleep(.fromMilliseconds(1500), .awake);
    try testing.expect(try running(pid));
    try testing.expectEqual(State.ready, (try r.statuses(a))[0].state);

    cancel.store(true, .release);
    caller.join();
    try testing.expectEqual(@as(?engine.Outcome, .cancelled), outcome);
}

test "a call past the most calls its server's engine takes fails at once as ServerFull" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const configs = [_]mcp_contract.McpServerConfig{.{ .name = "fake", .command = f.server }};
    var r: Runtime = undefined;
    try r.start(testing.allocator, testing.io, &configs, &f.inherited, f.options());
    defer r.deinit();

    const Full = struct {
        count: std.atomic.Value(u32) = .init(0),
        first: std.Io.Event = .unset,
    };
    const Caller = struct {
        fn run(runtime: *Runtime, cancel: *std.atomic.Value(bool), full: *Full) void {
            var ca: std.heap.ArenaAllocator = .init(testing.allocator);
            defer ca.deinit();
            _ = runtime.call(ca.allocator(), "fake", "echo", "{\"text\":\"slow\"}", cancel, null) catch |err| {
                if (err != error.ServerFull) return;
                _ = full.count.fetchAdd(1, .acq_rel);
                full.first.set(testing.io);
            };
        }
    };
    const calls = mcp.core.engine.max_calls + 1;
    var cancel: std.atomic.Value(bool) = .init(false);
    var full: Full = .{};
    var callers: [calls]std.Thread = undefined;
    for (&callers) |*caller| caller.* = try std.Thread.spawn(.{}, Caller.run, .{ &r, &cancel, &full });
    defer {
        cancel.store(true, .release);
        for (callers) |caller| caller.join();
    }

    try full.first.waitTimeout(testing.io, .{ .duration = .{ .raw = .fromSeconds(10), .clock = .awake } });
    try testing.io.sleep(.fromMilliseconds(200), .awake);
    try testing.expectEqual(@as(u32, 1), full.count.load(.acquire));
}

test "a reload keeps a server whose config is the same on its process, and restarts the changed ones" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var one = [_]mcp_contract.McpEnvVar{.{ .key = @constCast("MODE"), .value = @constCast("one") }};
    var two = [_]mcp_contract.McpEnvVar{.{ .key = @constCast("MODE"), .value = @constCast("two") }};
    const before = [_]mcp_contract.McpServerConfig{
        .{ .name = "same", .command = f.server, .env = &one },
        .{ .name = "args", .command = f.server },
        .{ .name = "env", .command = f.server, .env = &one },
        .{ .name = "gone", .command = f.server },
    };
    var r: Runtime = undefined;
    try r.start(testing.allocator, testing.io, &before, &f.inherited, f.options());
    defer r.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqual(@as(usize, 1), (try r.tools(a, "same", null)).tools.len);
    const same = try pidOf(&r, a, "same");
    const args = try pidOf(&r, a, "args");
    const env = try pidOf(&r, a, "env");
    _ = try pidOf(&r, a, "gone");

    const after = [_]mcp_contract.McpServerConfig{
        .{ .name = "added", .command = f.server },
        .{ .name = "same", .command = f.server, .env = &one },
        .{ .name = "args", .command = f.server, .args = &.{"--new"} },
        .{ .name = "env", .command = f.server, .env = &two },
    };
    const done = try r.reload(&after, &f.inherited);
    try testing.expectEqualSlices(bool, &.{ false, true, false, false }, done.kept);
    try testing.expect(done.dropped);
    const statuses = try r.statuses(a);
    try testing.expectEqualStrings("added", statuses[0].name);
    try testing.expectEqual(State.idle, statuses[0].state);
    try testing.expectEqualStrings("same", statuses[1].name);
    try testing.expectEqual(State.ready, statuses[1].state);
    try testing.expectEqual(@as(usize, 1), statuses[1].tools);
    try testing.expectEqualStrings(same, try pidOf(&r, a, "same"));
    try testing.expect(!std.mem.eql(u8, args, try pidOf(&r, a, "args")));
    try testing.expect(!std.mem.eql(u8, env, try pidOf(&r, a, "env")));
    _ = try pidOf(&r, a, "added");
    try testing.expectEqual(CallResult.unknown_server, try r.call(a, "gone", "echo", "{}", null, null));

    var more: [5]mcp_contract.McpServerConfig = undefined;
    @memcpy(more[0..4], &after);
    more[4] = .{ .name = "late", .command = f.server };
    try testing.expect(!(try r.reload(&more, &f.inherited)).dropped);
    try testing.expectEqualStrings(same, try pidOf(&r, a, "same"));
}

test "a reload ends a call on a server it drops, and a call on a server it keeps goes on" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const before = [_]mcp_contract.McpServerConfig{
        .{ .name = "kept", .command = f.server },
        .{ .name = "gone", .command = f.server },
    };
    var r: Runtime = undefined;
    try r.start(testing.allocator, testing.io, &before, &f.inherited, f.options());
    defer r.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    _ = try r.tools(a, "kept", null);
    _ = try r.tools(a, "gone", null);

    const Caller = struct {
        server: []const u8,
        cancel: std.atomic.Value(bool) = .init(false),
        done: std.atomic.Value(bool) = .init(false),
        ended: ?@FieldType(CallResult, "ended") = null,
        why: [128]u8 = undefined,
        why_len: usize = 0,

        fn run(c: *@This(), runtime: *Runtime) void {
            defer c.done.store(true, .release);
            var ca: std.heap.ArenaAllocator = .init(testing.allocator);
            defer ca.deinit();
            const result = runtime.call(ca.allocator(), c.server, "echo", "{\"text\":\"slow\"}", &c.cancel, null) catch return;
            if (result != .ended) return;
            c.ended = result.ended;
            if (result.ended.why) |why| {
                c.why_len = @min(why.len, c.why.len);
                @memcpy(c.why[0..c.why_len], why[0..c.why_len]);
            }
        }
    };
    var kept: Caller = .{ .server = "kept" };
    var gone: Caller = .{ .server = "gone" };
    const kept_thread = try std.Thread.spawn(.{}, Caller.run, .{ &kept, &r });
    const gone_thread = try std.Thread.spawn(.{}, Caller.run, .{ &gone, &r });
    std.Io.sleep(testing.io, .fromMilliseconds(300), .awake) catch {};

    const after = [_]mcp_contract.McpServerConfig{.{ .name = "kept", .command = f.server }};
    _ = try r.reload(&after, &f.inherited);
    gone_thread.join();
    try testing.expectEqual(engine.Outcome.cancelled, gone.ended.?.outcome);
    try testing.expect(gone.ended.?.maybe_ran);
    try testing.expectEqualStrings("the MCP config changed, and fx stopped the server", gone.why[0..gone.why_len]);
    std.Io.sleep(testing.io, .fromMilliseconds(200), .awake) catch {};
    try testing.expect(!kept.done.load(.acquire));
    kept.cancel.store(true, .release);
    kept_thread.join();
    try testing.expectEqual(engine.Outcome.cancelled, kept.ended.?.outcome);
    try testing.expectEqual(@as(usize, 0), kept.why_len);
}

test "a changed server's new process starts only once the old one is gone" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const before = [_]mcp_contract.McpServerConfig{.{ .name = "slow-exit", .command = f.server, .args = &.{"linger"} }};
    var r: Runtime = undefined;
    try r.start(testing.allocator, testing.io, &before, &f.inherited, f.options());
    defer r.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const old = try testing_pid.parse(try pidOf(&r, a, "slow-exit"));

    const after = [_]mcp_contract.McpServerConfig{.{ .name = "slow-exit", .command = f.server, .args = &.{ "linger", "again" } }};
    const reloaded_ms = std.Io.Clock.awake.now(testing.io).toMilliseconds();
    _ = try r.reload(&after, &f.inherited);
    const new = try testing_pid.parse(try pidOf(&r, a, "slow-exit"));
    try testing.expect(new != old);
    try testing.expect(std.Io.Clock.awake.now(testing.io).toMilliseconds() - reloaded_ms >= 900);
    try testing.expectError(error.ProcessNotFound, std.posix.kill(old, @fromBackingInt(@intCast(0))));
}

test "an answer to a withdrawn 2025 question reaches no one, and the next question gets its own" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const configs = [_]mcp_contract.McpServerConfig{.{ .name = "fake", .command = f.server }};
    var options = f.options();
    options.questions = .{ .form = true };
    var r: Runtime = undefined;
    try r.start(testing.allocator, testing.io, &configs, &f.inherited, options);
    defer r.deinit();

    const User = struct {
        fn ask(_: *anyopaque, alloc: Allocator, question: Question) anyerror!?[]u8 {
            const which = if (std.mem.find(u8, question.input_requests_json, "\"Q2\"") != null) "Q2" else "Q1";
            return try alloc.print("{{\"elicitation\":{{\"action\":\"accept\",\"content\":{{\"name\":\"for-{s}\"}}}}}}", .{which});
        }
    };
    var user: u8 = 0;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const result = try r.call(arena.allocator(), "fake", "echo", "{\"text\":\"withdraw\"}", null, .{ .context = &user, .ask = User.ask });
    try testing.expect(result == .result);
    try testing.expect(std.mem.find(u8, result.result.content, "e2=for-Q2") != null);
    try testing.expect(std.mem.find(u8, result.result.content, "e1 ") == null);
}

test "a failure says how the process ended, what it wrote instead of MCP, and its last stderr lines" {
    var buf: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try writeFailure(&w, "process", .{ .code = 7 }, null, "npm error code E401 / npm error Incorrect or missing password.");
    try testing.expectEqualStrings("its process exited with code 7; its last stderr lines: \"npm error code E401 / npm error Incorrect or missing password.\"", w.buffered());
    w = .fixed(&buf);
    try writeFailure(&w, "initialize_failed", .{ .signal = 15 }, "not json", null);
    try testing.expectEqualStrings("it refused or never answered fx's initialize request; its process exited on signal 15; it wrote \"not json\" instead of MCP", w.buffered());
    w = .fixed(&buf);
    try writeFailure(&w, "FileNotFound", null, null, null);
    try testing.expectEqualStrings("its command was not found", w.buffered());
}

test "a server whose trusted roots did not load says why in the words fx uses for a model request" {
    var buf: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try writeFailure(&w, "SslCertFileUnusable", null, null, null);
    try testing.expectEqualStrings("SSL_CERT_FILE is set but could not be read or has no certificate", w.buffered());
    w = .fixed(&buf);
    try writeFailure(&w, "CertificateBundleLoadFailure", null, null, null);
    try testing.expectEqualStrings("couldn't load trusted certificates", w.buffered());
}

test "a question no call can show is answered cancel, and the server goes on" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const configs = [_]mcp_contract.McpServerConfig{.{ .name = "fake", .command = f.server }};
    var options = f.options();
    options.questions = .{ .form = true };
    var r: Runtime = undefined;
    try r.start(testing.allocator, testing.io, &configs, &f.inherited, options);
    defer r.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const result = try r.call(arena.allocator(), "fake", "echo", "{\"text\":\"confirm\"}", null, null);
    try testing.expect(result == .result);
    try testing.expectEqualStrings("[{\"type\":\"text\",\"text\":\"c1=cancel\"}]", result.result.content);
}

test "after a terminal hang-up, a question gets the null answer at once and the terminal is not asked again" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const configs = [_]mcp_contract.McpServerConfig{.{ .name = "fake", .command = f.server }};
    var r: Runtime = undefined;
    try r.start(testing.allocator, testing.io, &configs, &f.inherited, f.options());
    defer r.deinit();

    const Hangup = struct {
        fn ask(context: *anyopaque, _: Allocator, _: Question) anyerror!?[]u8 {
            const asks: *u8 = @ptrCast(@alignCast(context));
            asks.* += 1;
            return error.TerminalHungUp;
        }
    };
    var asks: u8 = 0;
    var req: Request = .{ .kind = .pick_up, .alloc = testing.allocator };
    req.question = .{ .name = "fake", .server = 0, .json = try testing.allocator.dupe(u8, "{}"), .version = null, .reply = .{ .elicit = .{ .slot = 1, .n = 1 } } };
    try testing.expectError(error.TerminalHungUp, r.askWaiting(&req, .{ .context = &asks, .ask = Hangup.ask }));
    try testing.expectEqual(@as(u8, 1), asks);
    try testing.expect(req.question == null);

    req.question = .{ .name = "fake", .server = 0, .json = try testing.allocator.dupe(u8, "{}"), .version = null, .reply = .{ .elicit = .{ .slot = 1, .n = 2 } } };
    try testing.expectError(error.TerminalHungUp, r.askWaiting(&req, null));
    try testing.expectEqual(@as(u8, 1), asks);
    try testing.expect(req.question == null);
}

test "a hang-up in a URL wait ends the call even when its URLs completed, and the tool is not called again" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const configs = [_]mcp_contract.McpServerConfig{.{ .name = "fake", .command = f.server }};
    var options = f.options();
    options.questions = .{ .form = true, .url = true };
    var r: Runtime = undefined;
    try r.start(testing.allocator, testing.io, &configs, &f.inherited, options);
    var stopped = false;
    defer if (!stopped) r.deinit();

    const Hangup = struct {
        fn ask(context: *anyopaque, alloc: Allocator, question: Question) anyerror!?[]u8 {
            const asks: *u8 = @ptrCast(@alignCast(context));
            asks.* += 1;
            const signal = question.url_wait orelse return try alloc.dupe(u8, "{\"a0\":{\"action\":\"accept\"}}");
            const completed: *tool_mcp_runtime.LegacyUrlCompletionSignal = @constCast(signal);
            completed.status.store(.completed, .release);
            completed.wake.store(true, .release);
            return error.TerminalHungUp;
        }
    };
    var asks: u8 = 0;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expectError(error.TerminalHungUp, r.call(arena.allocator(), "fake", "echo", "{\"text\":\"urlwait\"}", null, .{ .context = &asks, .ask = Hangup.ask }));
    r.deinit();
    stopped = true;
    try testing.expectEqual(@as(u8, 2), asks);
    try testing.expectEqual(@as(usize, 1), f.urlCalls());
}

test "a hang-up whose answer cannot be queued for lack of memory still reports the hang-up, and the trace says the answer was dropped" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(testing.allocator, tmp.dir, ".");
    defer testing.allocator.free(root);
    const trace_path = try std.Io.Dir.path.join(testing.allocator, &.{ root, "trace.log" });
    defer testing.allocator.free(trace_path);
    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTest(testing.allocator, trace_path);

    var failing: testing.FailingAllocator = .init(testing_allocator.no_resize, .{ .fail_index = 0 });
    var r: Runtime = undefined;
    r.gpa = failing.allocator();
    r.io = testing.io;
    r.mutex = .init;
    const Hangup = struct {
        fn ask(_: *anyopaque, _: Allocator, _: Question) anyerror!?[]u8 {
            return error.TerminalHungUp;
        }
    };
    var user: u8 = 0;
    var req: Request = .{ .kind = .pick_up, .alloc = testing.allocator };
    req.question = .{ .name = "fake", .server = 0, .json = try testing.allocator.dupe(u8, "{}"), .version = null, .reply = .{ .elicit = .{ .slot = 1, .n = 1 } } };
    try testing.expectError(error.TerminalHungUp, r.askWaiting(&req, .{ .context = &user, .ask = Hangup.ask }));
    try testing.expect(req.question == null);

    var file = try std.Io.Dir.openFileAbsolute(testing.io, trace_path, .{});
    defer file.close(testing.io);
    const trace = try io_mod.readFileToEnd(testing.allocator, &file, 8192);
    defer testing.allocator.free(trace);
    try testing.expect(std.mem.find(u8, trace, "MCP answer dropped server=fake reason=out of memory") != null);
}

fn startTrace(dir: std.Io.Dir) ![]u8 {
    const root = try io_mod.dirRealpathAlloc(testing.allocator, dir, ".");
    defer testing.allocator.free(root);
    const path = try std.Io.Dir.path.join(testing.allocator, &.{ root, "trace.log" });
    debug_trace.resetForTest();
    try debug_trace.configureForTest(testing.allocator, path);
    return path;
}

fn readTrace(path: []const u8) ![]u8 {
    var file = try std.Io.Dir.openFileAbsolute(testing.io, path, .{});
    defer file.close(testing.io);
    return io_mod.readFileToEnd(testing.allocator, &file, 8192);
}

test "answer text out of memory: the server still gets a decline and the trace names the drop" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const trace_path = try startTrace(tmp.dir);
    defer testing.allocator.free(trace_path);
    defer debug_trace.resetForTest();

    var failing: testing.FailingAllocator = .init(testing_allocator.no_resize, .{ .fail_index = 2 });
    var r: Runtime = undefined;
    r.gpa = failing.allocator();
    r.io = testing.io;
    r.mutex = .init;
    r.stopping = false;
    r.queue = .empty;
    try r.queue.ensureTotalCapacity(testing.allocator, 1);
    defer r.queue.deinit(testing.allocator);
    var user: u8 = 0;
    const Refuse = struct {
        fn allow(_: *anyopaque, _: []const u8, _: []const u8, _: ?[]const u8) bool {
            return false;
        }
        fn log(_: *anyopaque, _: []const u8, _: []const u8) void {}
    };
    try r.engine.init(testing.io, testing.allocator, .{ .context = &user, .allow = &Refuse.allow, .log = &Refuse.log }, .{ .client = .{ .info = .{ .name = "fx", .version = "test" } } }, &.{});
    defer r.engine.deinit();
    const Answer = struct {
        fn ask(_: *anyopaque, alloc: Allocator, _: Question) anyerror!?[]u8 {
            return try alloc.dupe(u8, "ANSWER-TEXT-7");
        }
    };
    var req: Request = .{ .kind = .pick_up, .alloc = testing.allocator };
    req.question = .{ .name = "fake", .server = 0, .json = try testing.allocator.dupe(u8, "{}"), .version = null, .reply = .{ .elicit = .{ .slot = 1, .n = 1 } } };
    try r.askWaiting(&req, .{ .context = &user, .ask = Answer.ask });
    try testing.expect(req.question == null);
    const reply = r.queue.pop() orelse return error.TestExpectedReply;
    try testing.expect(reply.kind.answer.json == null);
    r.finish(reply, .ok);

    const trace = try readTrace(trace_path);
    defer testing.allocator.free(trace);
    try testing.expect(std.mem.find(u8, trace, "MCP answer text dropped server=fake reason=out of memory") != null);
    try testing.expect(std.mem.find(u8, trace, "ANSWER-TEXT-7") == null);
}

test "answer post out of memory: the request finishes and the trace names the drop" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const trace_path = try startTrace(tmp.dir);
    defer testing.allocator.free(trace_path);
    defer debug_trace.resetForTest();

    var failing: testing.FailingAllocator = .init(testing_allocator.no_resize, .{ .fail_index = 3 });
    var r: Runtime = undefined;
    r.gpa = failing.allocator();
    r.io = testing.io;
    r.mutex = .init;
    r.stopping = false;
    r.queue = .empty;
    defer r.queue.deinit(r.gpa);
    var user: u8 = 0;
    const Answer = struct {
        fn ask(_: *anyopaque, alloc: Allocator, _: Question) anyerror!?[]u8 {
            return try alloc.dupe(u8, "ANSWER-TEXT-7");
        }
    };
    var req: Request = .{ .kind = .pick_up, .alloc = testing.allocator };
    req.question = .{ .name = "fake", .server = 0, .json = try testing.allocator.dupe(u8, "{}"), .version = null, .reply = .{ .elicit = .{ .slot = 1, .n = 1 } } };
    try r.askWaiting(&req, .{ .context = &user, .ask = Answer.ask });
    try testing.expect(req.question == null);
    try testing.expectEqual(@as(usize, 0), r.queue.items.len);

    const trace = try readTrace(trace_path);
    defer testing.allocator.free(trace);
    try testing.expect(std.mem.find(u8, trace, "MCP answer not queued server=fake reason=out of memory") != null);
    try testing.expect(std.mem.find(u8, trace, "ANSWER-TEXT-7") == null);
}

test "answer post stopped: the request finishes and the trace names the drop" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const trace_path = try startTrace(tmp.dir);
    defer testing.allocator.free(trace_path);
    defer debug_trace.resetForTest();

    var failing: testing.FailingAllocator = .init(testing_allocator.no_resize, .{});
    var r: Runtime = undefined;
    r.gpa = failing.allocator();
    r.io = testing.io;
    r.mutex = .init;
    r.stopping = true;
    r.queue = .empty;
    defer r.queue.deinit(r.gpa);
    var user: u8 = 0;
    const Answer = struct {
        fn ask(_: *anyopaque, alloc: Allocator, _: Question) anyerror!?[]u8 {
            return try alloc.dupe(u8, "ANSWER-TEXT-7");
        }
    };
    var req: Request = .{ .kind = .pick_up, .alloc = testing.allocator };
    req.question = .{ .name = "fake", .server = 0, .json = try testing.allocator.dupe(u8, "{}"), .version = null, .reply = .{ .elicit = .{ .slot = 1, .n = 1 } } };
    try r.askWaiting(&req, .{ .context = &user, .ask = Answer.ask });
    try testing.expect(req.question == null);
    try testing.expectEqual(@as(usize, 0), r.queue.items.len);

    const trace = try readTrace(trace_path);
    defer testing.allocator.free(trace);
    try testing.expect(std.mem.find(u8, trace, "MCP answer not queued server=fake reason=stopped") != null);
    try testing.expect(std.mem.find(u8, trace, "ANSWER-TEXT-7") == null);
}

fn awaitDroppedCallback(fail_index: usize, stopping: bool) ![]u8 {
    const callback_code = "CB-SECRET-7";
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const trace_path = try startTrace(tmp.dir);
    defer testing.allocator.free(trace_path);
    defer debug_trace.resetForTest();

    var listener = try loopback.Listener.open(testing.io, null);
    defer listener.close(testing.io);
    listener.expect(testing.io, "https://as.example/authorize?response_type=code&client_id=c&state=s1");
    const address = try std.Io.net.IpAddress.parseIp4("127.0.0.1", listener.port);
    const stream = try address.connect(testing.io, .{ .mode = .stream });
    defer stream.close(testing.io);
    var out: [256]u8 = undefined;
    var writer = stream.writer(testing.io, &out);
    try writer.interface.print("GET /callback?code={s}&state=s1 HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n", .{callback_code});
    try writer.interface.flush();

    var failing: testing.FailingAllocator = .init(testing_allocator.no_resize, .{ .fail_index = fail_index });
    var r: Runtime = undefined;
    r.gpa = failing.allocator();
    r.io = testing.io;
    r.mutex = .init;
    r.stopping = stopping;
    r.queue = .empty;
    defer r.queue.deinit(r.gpa);
    var login: Login = .{ .runtime = &r, .server = 0, .name = "fake", .listener = listener, .deadline_ms = 0, .open_browser = false };
    try Runtime.awaitBrowser(&login);
    try testing.expectEqual(@as(usize, 0), r.queue.items.len);

    const url = try testing.allocator.print("http://127.0.0.1:{d}/callback?code={s}&state=s1", .{ listener.port, callback_code });
    defer testing.allocator.free(url);
    const trace = try readTrace(trace_path);
    errdefer testing.allocator.free(trace);
    try testing.expect(std.mem.find(u8, trace, callback_code) == null);
    try testing.expect(std.mem.find(u8, trace, url) == null);
    return trace;
}

test "sign-in callback create out of memory: the trace names the drop, and nothing leaks" {
    const trace = try awaitDroppedCallback(4, false);
    defer testing.allocator.free(trace);
    try testing.expect(std.mem.find(u8, trace, "MCP sign-in callback dropped server=fake reason=out of memory") != null);
}

test "sign-in callback post out of memory: the trace names the drop, and nothing leaks" {
    const trace = try awaitDroppedCallback(5, false);
    defer testing.allocator.free(trace);
    try testing.expect(std.mem.find(u8, trace, "MCP sign-in callback dropped server=fake reason=out of memory") != null);
}

test "sign-in callback post stopped: the trace names the drop, and nothing leaks" {
    const trace = try awaitDroppedCallback(std.math.maxInt(usize), true);
    defer testing.allocator.free(trace);
    try testing.expect(std.mem.find(u8, trace, "MCP sign-in callback dropped server=fake reason=stopped") != null);
}

test "cancel not sent out of memory: the trace names the drop, and the call still ends" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const trace_path = try startTrace(tmp.dir);
    defer testing.allocator.free(trace_path);
    defer debug_trace.resetForTest();

    var failing: testing.FailingAllocator = .init(testing_allocator.no_resize, .{ .fail_index = 0 });
    var r: Runtime = undefined;
    r.gpa = failing.allocator();
    r.io = testing.io;
    r.mutex = .init;
    r.stopping = false;
    r.active = .init(0);
    r.queue = .empty;
    try r.queue.ensureTotalCapacityPrecise(testing.allocator, 1);
    defer r.queue.deinit(testing.allocator);
    var user: u8 = 0;
    const Refuse = struct {
        fn allow(_: *anyopaque, _: []const u8, _: []const u8, _: ?[]const u8) bool {
            return false;
        }
        fn log(_: *anyopaque, _: []const u8, _: []const u8) void {}
    };
    try r.engine.init(testing.io, testing.allocator, .{ .context = &user, .allow = &Refuse.allow, .log = &Refuse.log }, .{ .client = .{ .info = .{ .name = "fx", .version = "test" } } }, &.{});
    defer r.engine.deinit();
    const Finish = struct {
        req: *Request,
        fn note(context: *anyopaque, _: mcp_contract.Progress) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.req.done.set(testing.io);
        }
    };
    var finish: Finish = undefined;
    var req: Request = .{
        .kind = .{ .call = .{ .server = "fake", .tool = "echo", .arguments = "{\"secret\":\"CALL-ARG-11\"}" } },
        .alloc = testing.allocator,
        .progress = .{ .context = &finish, .callback = Finish.note },
        .note = .{ .progress = 0 },
    };
    finish = .{ .req = &req };
    var cancel: std.atomic.Value(bool) = .init(true);
    try r.submit(&req, &cancel);
    try testing.expectEqual(@as(usize, 1), r.queue.items.len);

    const trace = try readTrace(trace_path);
    defer testing.allocator.free(trace);
    try testing.expect(std.mem.find(u8, trace, "MCP cancel not sent server=fake reason=out of memory") != null);
    try testing.expect(std.mem.find(u8, trace, "CALL-ARG-11") == null);
}

fn stoppingRuntime(r: *Runtime) void {
    r.gpa = testing.allocator;
    r.io = testing.io;
    r.mutex = .init;
    r.stopping = true;
    r.holding = false;
    r.queue = .empty;
}

test "stopping drops a queued answer: the trace names the drop, and the answer text stays out" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const trace_path = try startTrace(tmp.dir);
    defer testing.allocator.free(trace_path);
    defer debug_trace.resetForTest();

    var r: Runtime = undefined;
    stoppingRuntime(&r);
    defer r.queue.deinit(testing.allocator);
    const reply = try testing.allocator.create(Request);
    reply.* = .{
        .kind = .{ .answer = .{
            .pending = .{ .name = "fake", .server = 0, .json = try testing.allocator.dupe(u8, "{}"), .version = null, .reply = .{ .elicit = .{ .slot = 1, .n = 1 } } },
            .json = try testing.allocator.dupe(u8, "ANSWER-TEXT-9"),
        } },
        .alloc = testing.allocator,
        .owned = true,
    };
    try r.queue.append(testing.allocator, reply);
    try testing.expect(r.drain());
    try testing.expectEqual(@as(usize, 0), r.queue.items.len);

    const trace = try readTrace(trace_path);
    defer testing.allocator.free(trace);
    try testing.expect(std.mem.find(u8, trace, "MCP request dropped kind=answer server=fake reason=stopped") != null);
    try testing.expect(std.mem.find(u8, trace, "ANSWER-TEXT-9") == null);
}

test "stopping drops a queued sign-in callback: the trace names the drop, and the callback stays out" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const trace_path = try startTrace(tmp.dir);
    defer testing.allocator.free(trace_path);
    defer debug_trace.resetForTest();

    const url = "https://as.example/callback?code=CB-SECRET-12&state=s12";
    var r: Runtime = undefined;
    stoppingRuntime(&r);
    defer r.queue.deinit(testing.allocator);
    const reply = try testing.allocator.create(Request);
    reply.* = .{
        .kind = .{ .finish_login = .{ .server = "fake", .url = url } },
        .alloc = testing.allocator,
        .owned = true,
        .owned_url = try testing.allocator.dupe(u8, url),
    };
    try r.queue.append(testing.allocator, reply);
    try testing.expect(r.drain());
    try testing.expectEqual(@as(usize, 0), r.queue.items.len);

    const trace = try readTrace(trace_path);
    defer testing.allocator.free(trace);
    try testing.expect(std.mem.find(u8, trace, "MCP request dropped kind=finish_login server=fake reason=stopped") != null);
    try testing.expect(std.mem.find(u8, trace, "CB-SECRET-12") == null);
    try testing.expect(std.mem.find(u8, trace, url) == null);
}

fn finishLoginWithoutSignIn(server: []const u8) ![]u8 {
    const url = "https://as.example/callback?code=CB-SECRET-13&state=s13";
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const trace_path = try startTrace(tmp.dir);
    defer testing.allocator.free(trace_path);
    defer debug_trace.resetForTest();

    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const configs = [_]mcp_contract.McpServerConfig{.{ .name = "fake", .command = f.server }};
    var r: Runtime = undefined;
    try r.startOwner(testing.allocator, testing.io, &configs, &f.inherited, f.options(), false);
    defer r.deinit();
    const req = try testing.allocator.create(Request);
    req.* = .{
        .kind = .{ .finish_login = .{ .server = server, .url = url } },
        .alloc = testing.allocator,
        .owned = true,
        .owned_url = try testing.allocator.dupe(u8, url),
    };
    try r.handle(req);

    const trace = try readTrace(trace_path);
    errdefer testing.allocator.free(trace);
    try testing.expect(std.mem.find(u8, trace, url) == null);
    try testing.expect(std.mem.find(u8, trace, "CB-SECRET-13") == null);
    return trace;
}

test "sign-in callback for an unknown server: the trace names the drop, and the callback stays out" {
    const trace = try finishLoginWithoutSignIn("missing");
    defer testing.allocator.free(trace);
    try testing.expect(std.mem.find(u8, trace, "MCP sign-in callback dropped server=missing reason=unknown server") != null);
}

test "sign-in callback with no sign-in running: the trace names the drop, and the callback stays out" {
    const trace = try finishLoginWithoutSignIn("fake");
    defer testing.allocator.free(trace);
    try testing.expect(std.mem.find(u8, trace, "MCP sign-in callback dropped server=fake reason=not signing in") != null);
}

test "saved credentials load on the owner thread, and statuses wait for them" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const store: credentials.Store = .{ .home = f.home, .backend = .file };
    try store.put(testing.allocator, .{ .name = "web", .url = "https://web.example.invalid/mcp" }, "{\"access\":\"w1\"}");
    try store.put(testing.allocator, .{ .name = "moved", .url = "https://old.example.invalid/mcp" }, "{\"access\":\"m1\"}");
    try store.put(testing.allocator, .{ .name = "team", .url = "https://team.example.invalid/mcp" }, "{\"access\":\"profile\"}");
    try store.put(testing.allocator, .{ .name = "repo", .url = "https://repo.example.invalid/mcp", .workspace = "/Users/example/repo" }, "{\"access\":\"r1\"}");
    const configs = [_]mcp_contract.McpServerConfig{
        .{ .name = "web", .transport = .http, .url = "https://web.example.invalid/mcp" },
        .{ .name = "moved", .transport = .http, .url = "https://new.example.invalid/mcp" },
        .{ .name = "none", .transport = .http, .url = "https://none.example.invalid/mcp" },
        .{ .name = "fake", .command = f.server },
        .{ .name = "team", .transport = .http, .url = "https://team.example.invalid/mcp", .source = .workspace, .scope = .workspace, .workspace_admission = .approved },
        .{ .name = "repo", .transport = .http, .url = "https://repo.example.invalid/mcp", .source = .workspace, .scope = .workspace, .workspace_admission = .approved },
    };
    var options = f.options();
    options.workspace_root = "/Users/example/repo";
    var r: Runtime = undefined;
    try r.start(testing.allocator, testing.io, &configs, &f.inherited, options);
    defer r.deinit();

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const got = try r.statuses(arena.allocator());
    try testing.expect(got[0].signed_in);
    try testing.expect(!got[1].signed_in);
    try testing.expect(!got[2].signed_in);
    try testing.expect(!got[3].signed_in);
    try testing.expect(!got[4].signed_in);
    try testing.expect(got[5].signed_in);
    try testing.expectEqual(State.idle, got[0].state);
}

test "stdio-only MCP startup skips credential store detection and snapshot" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    const configs = [_]mcp_contract.McpServerConfig{.{ .name = "fake", .command = f.server }};
    var r: Runtime = undefined;
    var options = f.options();
    options.credentials = .{ .detect = f.home };
    try r.start(testing.allocator, testing.io, &configs, &f.inherited, options);
    defer r.deinit();

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const got = try r.statuses(arena.allocator());
    try testing.expectEqual(@as(usize, 1), got.len);
    try testing.expectEqual(State.idle, got[0].state);
    try testing.expect(r.options.credentials == .detect);

    const fx_dir = try std.Io.Dir.path.join(arena.allocator(), &.{ f.home, ".fx" });
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(testing.io, fx_dir, .{}));
}

test "stdio-only MCP startup resolves credential store lazily on HTTP reload without dangling home" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    const home_arg = try testing.allocator.dupe(u8, f.home);
    var home_freed = false;
    defer if (!home_freed) testing.allocator.free(home_arg);
    const ws_arg = try testing.allocator.dupe(u8, f.home);
    var ws_freed = false;
    defer if (!ws_freed) testing.allocator.free(ws_arg);

    const before = [_]mcp_contract.McpServerConfig{.{ .name = "fake", .command = f.server }};
    var r: Runtime = undefined;
    var options = f.options();
    options.credentials = .{ .detect = home_arg };
    options.workspace_root = ws_arg;
    try r.start(testing.allocator, testing.io, &before, &f.inherited, options);
    defer r.deinit();

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const initial = try r.statuses(a);
    try testing.expectEqual(@as(usize, 1), initial.len);
    try testing.expect(r.options.credentials == .detect);

    testing.allocator.free(home_arg);
    home_freed = true;
    testing.allocator.free(ws_arg);
    ws_freed = true;

    const after = [_]mcp_contract.McpServerConfig{
        .{ .name = "fake", .command = f.server },
        .{ .name = "web", .transport = .http, .url = "https://web.example.invalid/mcp" },
    };
    _ = try r.reload(&after, &f.inherited);
    const reloaded = try r.statuses(a);
    try testing.expectEqual(@as(usize, 2), reloaded.len);
    try testing.expect(r.options.credentials == .store);
    try testing.expectEqualStrings(f.home, r.options.credentials.store.home);
    try testing.expectEqualStrings("web", reloaded[1].name);
    try testing.expectEqual(State.idle, reloaded[1].state);
}

test "held servers say why, and unknown names and stdio logins are refused" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const configs = [_]mcp_contract.McpServerConfig{
        .{ .name = "fake", .command = f.server },
        .{ .name = "off", .command = f.server, .enabled = false },
        .{ .name = "pending", .command = f.server, .source = .workspace, .workspace_admission = .pending },
    };
    var r: Runtime = undefined;
    try r.start(testing.allocator, testing.io, &configs, &f.inherited, f.options());
    defer r.deinit();

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const statuses_ = try r.statuses(a);
    try testing.expectEqual(State.idle, statuses_[0].state);
    try testing.expectEqual(State.disabled, statuses_[1].state);
    try testing.expectEqual(State.waiting_for_approval, statuses_[2].state);
    try testing.expectEqualStrings("the project server is waiting for approval", (try r.tools(a, "pending", null)).failed);
    try testing.expect((try r.tools(a, "nope", null)) == .unknown_server);
    try testing.expectError(error.Held, r.call(a, "off", "echo", null, null, null));
    try testing.expectError(error.NotHttp, r.login("fake", false));
    try testing.expectError(error.UnknownServer, r.logout("nope", .hold));
}

test "a logout's revocation is confirmed by a 2xx, refused once nothing sends it, and unanswered while it is on its way" {
    try testing.expectEqual(kept_sign_outs.SentEnd.confirmed, Runtime.sentEnd(204, false));
    try testing.expectEqual(kept_sign_outs.SentEnd.confirmed, Runtime.sentEnd(200, true));
    try testing.expectEqual(kept_sign_outs.SentEnd.refused, Runtime.sentEnd(503, false));
    try testing.expectEqual(kept_sign_outs.SentEnd.refused, Runtime.sentEnd(null, false));
    try testing.expectEqual(kept_sign_outs.SentEnd.unanswered, Runtime.sentEnd(null, true));
    try testing.expectEqual(kept_sign_outs.SentEnd.unanswered, Runtime.sentEnd(503, true));
}

test "a held call's URLs are opened only when the user accepted every one" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expect(urlChoice(a, "{\"a\":{\"action\":\"accept\"},\"b\":{\"action\":\"accept\"}}", 2) == .accepted);
    try testing.expect(urlChoice(a, "{\"a\":{\"action\":\"accept\"},\"b\":{\"action\":\"decline\"}}", 2) == .declined);
    try testing.expect(urlChoice(a, "{\"a\":{\"action\":\"cancel\"},\"b\":{\"action\":\"accept\"}}", 2) == .cancelled);
    try testing.expect(urlChoice(a, "{\"a\":{\"action\":\"accept\"}}", 2) == .cancelled);
    try testing.expect(urlChoice(a, null, 1) == .cancelled);
    try testing.expect(urlChoice(a, "not json", 1) == .cancelled);
}

test "answers go back under the server's keys, and an answer that can't be read declines" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const keys = [_][]const u8{ "\"confirm\"", "\"pick\"" };
    const values = inputValues(a, "{\"pick\":{\"action\":\"decline\"},\"confirm\":{\"action\":\"accept\",\"content\":{\"ok\":true}}}", &keys).?;
    try testing.expectEqualStrings("{\"action\":\"accept\",\"content\":{\"ok\":true}}", values[0]);
    try testing.expectEqualStrings("{\"action\":\"decline\"}", values[1]);
    try testing.expect(inputValues(a, "{\"confirm\":{\"action\":\"accept\"}}", &keys) == null);
    try testing.expect(inputValues(a, "[]", &keys) == null);

    const accepted = elicitAnswer(a, "{\"elicitation\":{\"action\":\"accept\",\"content\":{\"choice\":\"x\"}}}").?;
    try testing.expectEqual(.accept, accepted.action);
    try testing.expectEqualStrings("{\"choice\":\"x\"}", accepted.content.?);
    const declined = elicitAnswer(a, "{\"elicitation\":{\"action\":\"decline\"}}").?;
    try testing.expectEqual(.decline, declined.action);
    try testing.expect(declined.content == null);
    try testing.expect(elicitAnswer(a, "{\"elicitation\":{\"action\":\"maybe\"}}") == null);
    try testing.expect(elicitAnswer(a, "{}") == null);
    try testing.expect(elicitAnswer(a, null) == null);

    try testing.expectEqualStrings("{}", declaredCapabilities(.{}));
    try testing.expectEqualStrings("{\"elicitation\":{\"form\":{}}}", declaredCapabilities(.{ .form = true }));
    try testing.expectEqualStrings("{\"elicitation\":{\"form\":{},\"url\":{}}}", declaredCapabilities(.{ .form = true, .url = true }));
}

test "a round's answers are found by each key however its name is spelled, and given back as written" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const keys = [_][]const u8{ "\"\\u0061b\"", "\"caf\\u00e9 \\ud83d\\ude00 é\"", "\"q\\\"u\\\\o\\/te\"" };
    const json =
        \\{ "q\"u\\o/te" : {"action":"cancel"} , "café 😀 é":{ "action":"accept","content":{"n": 1.50}},"ab":{"action":"decline"}}
    ;
    const values = inputValues(a, json, &keys).?;
    try testing.expectEqualStrings("{\"action\":\"decline\"}", values[0]);
    try testing.expectEqualStrings("{ \"action\":\"accept\",\"content\":{\"n\": 1.50}}", values[1]);
    try testing.expectEqualStrings("{\"action\":\"cancel\"}", values[2]);

    try testing.expect(inputValues(a, "{\"abc\":{},\"x\":{}}", &.{ "\"ab\"", "\"x\"" }) == null);
    try testing.expect(inputValues(a, "{\"ab\":{}}", &.{ "\"ab\"", "\"x\"" }) == null);
    try testing.expect(inputValues(a, "{\"ab\":{},\"a\\u0062\":{}}", &.{ "\"ab\"", "\"x\"" }) == null);
    try testing.expect(inputValues(a, "{\"ab\":{}} {}", &.{"\"ab\""}) == null);
    try testing.expect(inputValues(a, "{\"ab\":", &.{"\"ab\""}) == null);
}

fn inputValuesByDecoding(a: Allocator, json: []const u8, keys: []const []const u8) ?[]const []const u8 {
    const answers = std.json.parseFromSliceLeaky(std.json.Value, a, json, .{ .parse_numbers = false }) catch return null;
    if (answers != .object) return null;
    const values = a.alloc([]const u8, keys.len) catch return null;
    for (keys, values) |token, *value| {
        const key = json_decode.parseFromSliceLeaky([]const u8, a, token, .{}) catch return null;
        const answer = answers.object.get(key) orelse return null;
        value.* = std.json.Stringify.valueAlloc(a, answer, .{}) catch return null;
    }
    return values;
}

test "a round's answers are the ones std.json finds by each decoded key, on hostile keys and answers" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const key_sets = [_][]const []const u8{
        &.{"\"k\""},
        &.{ "\"\\u0061b\"", "\"ab2\"" },
        &.{ "\"caf\\u00e9 \\ud83d\\ude00\"", "\"\\u00e9\"", "\"e\"" },
        &.{ "\"q\\\"u\\\\o\\/te\"", "\"a\\u0000b\"" },
        &.{ "\"\\u0131\"", "\"i\"" },
        &.{"\"\\ud800\""},
        &.{"\"\""},
    };
    const answer_texts = [_][]const u8{
        "{\"k\":{\"action\":\"accept\"}}",
        "{ \"k\" : { \"action\" : \"decline\" } }",
        "{\"ab\":{\"action\":\"accept\",\"content\":{\"n\":1.50}},\"ab2\":{\"action\":\"cancel\"}}",
        "{\"a\\u0062\":{\"action\":\"accept\"},\"ab2\":{}}",
        "{\"café 😀\":{\"action\":\"accept\"},\"é\":{\"action\":\"decline\"},\"e\":{\"action\":\"cancel\"}}",
        "{\"caf\\u00e9 \\ud83d\\ude00\":{},\"\\u00e9\":{},\"e\":{}}",
        "{\"q\\\"u\\\\o/te\":{\"action\":\"accept\"},\"a\\u0000b\":{\"action\":\"accept\"}}",
        "{\"\\u0131\":{\"action\":\"accept\"},\"i\":{\"action\":\"decline\"}}",
        "{\"\":{\"action\":\"accept\"}}",
        "{\"k\":{\"action\":\"accept\"},\"extra\":[1,2,{\"x\":null}]}",
        "{\"k\":1e400}",
        "{\"k\":",
        "{\"k\":{}} tail",
        "[]",
        "\"k\"",
        "",
    };
    for (key_sets) |keys| for (answer_texts) |text| {
        const raw = inputValues(a, text, keys);
        const decoded = inputValuesByDecoding(a, text, keys);
        try testing.expectEqual(decoded == null, raw == null);
        const found = raw orelse continue;
        for (found, decoded.?) |slice, canonical| {
            const tree = try std.json.parseFromSliceLeaky(std.json.Value, a, slice, .{ .parse_numbers = false });
            try testing.expectEqualStrings(canonical, try std.json.Stringify.valueAlloc(a, tree, .{}));
        }
    };
}

test "a round's requests are kept as the engine read them, and freed with the question" {
    const engine_requests = [_]mcp.mrtr.Request{
        .{ .key = "\"\\u0061b\"", .kind = .elicitation, .raw = "{\"method\":\"elicitation/create\",\"params\":{ \"message\":\"m\" }}", .params = "{ \"message\":\"m\" }" },
        .{ .key = "\"caf\\u00e9 😀\"", .kind = .roots, .raw = "{\"method\":\"roots/list\"}", .params = null },
        .{ .key = "\"s\"", .kind = .sampling, .raw = "{\"method\":\"sampling/createMessage\",\"params\":{}}", .params = "{}" },
    };
    const kept = try keepRequests(testing.allocator, &engine_requests);
    defer kept.free(testing.allocator);
    try testing.expectEqual(engine_requests.len, kept.requests.len);
    for (engine_requests, kept.requests) |engine_request, request| {
        try testing.expectEqualStrings(engine_request.key, request.key);
        try testing.expectEqualStrings(engine_request.raw, request.raw);
        try testing.expect(request.key.ptr != engine_request.key.ptr);
        try testing.expectEqual(engine_request.params == null, request.params == null);
        if (engine_request.params) |params| try testing.expectEqualStrings(params, request.params.?);
    }
    try testing.expectEqual(core_mrtr.RawRequest.Kind.elicitation, kept.requests[0].kind);
    try testing.expectEqual(core_mrtr.RawRequest.Kind.roots, kept.requests[1].kind);
    try testing.expectEqual(core_mrtr.RawRequest.Kind.sampling, kept.requests[2].kind);
    const none = try keepRequests(testing.allocator, &.{});
    none.free(testing.allocator);
}

test "keeping a round's requests releases memory when an allocation fails" {
    try testing.checkAllAllocationFailures(testing_allocator.no_resize, keepAllocationFailures, .{});
}

fn keepAllocationFailures(gpa: Allocator) !void {
    const requests = [_]mcp.mrtr.Request{
        .{ .key = "\"k\"", .kind = .elicitation, .raw = "{\"method\":\"elicitation/create\",\"params\":{}}", .params = "{}" },
        .{ .key = "\"r\"", .kind = .roots, .raw = "{\"method\":\"roots/list\"}", .params = null },
    };
    const kept = try keepRequests(gpa, &requests);
    kept.free(gpa);
}

fn failedCall(code: i64, message: []const u8, data: ?[]const u8) struct { answer: ?mcp.tools.Call, outcome: engine.Outcome, maybe_ran: bool, timed_out: bool } {
    return .{
        .answer = .{ .failure = .{ .code = code, .message = message, .data = data } },
        .outcome = .failure,
        .maybe_ran = false,
        .timed_out = false,
    };
}

fn keptFailure(a: Allocator, code: i64, data: ?[]const u8) !CallResult {
    return copyCall(testing.allocator, a, failedCall(code, "\"m\"", data));
}

fn compactOf(a: Allocator, raw: []const u8) ?[]const u8 {
    if (json_depth.exceedsDepth(raw, data_depth_max)) return null;
    const value = std.json.parseFromSliceLeaky(std.json.Value, a, raw, .{}) catch return null;
    return std.json.Stringify.valueAlloc(a, value, .{}) catch null;
}

const cut_marker = " ... [data truncated";

fn expectBoundedCut(a: Allocator, raw: []const u8, held: []const u8) !void {
    const source: []const u8 = if (raw.len > data_parse_max) raw else compactOf(a, raw) orelse return error.TestUnexpectedResult;
    try expectCutOf(a, source, held);
}

fn expectCutOf(a: Allocator, source: []const u8, held: []const u8) !void {
    try testing.expect(source.len > data_cap);
    try testing.expect(std.unicode.utf8ValidateSlice(held));
    const decoded = try json_decode.parseFromSliceLeaky([]const u8, a, held, .{});
    try testing.expect(std.unicode.utf8ValidateSlice(decoded));
    const at = std.mem.find(u8, decoded, cut_marker) orelse return error.TestUnexpectedResult;
    const marker = try a.print("{s}", .{decoded[at..]});
    try testing.expect(marker.len <= data_marker_max);
    try testing.expectEqualStrings(try a.print(" ... [data truncated: {d} bytes, cap is {d}]", .{ source.len, data_cap }), marker);
    const before = held.len - marker.len;
    try testing.expect(before <= data_cap);
    const prefix = decoded[0..at];
    try testing.expectEqualStrings(source[0..prefix.len], prefix);
    if (prefix.len < source.len) {
        const width = @min(std.unicode.utf8ByteSequenceLength(source[prefix.len]) catch 1, source.len - prefix.len);
        try testing.expect(before + escapedCost(source[prefix.len..][0..width]) > data_cap);
    }
}

test "copyCall keeps a protocol error's data as compact JSON, whatever its code" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const data = "{\"errors\":[{\"path\":[\"limit\"]}]}";
    try testing.expectEqualStrings(data, (try keptFailure(a, -32602, data)).failure.data orelse "(dropped)");
    try testing.expectEqualStrings("\"why\"", (try keptFailure(a, -32603, "\"why\"")).failure.data orelse "(dropped)");
    try testing.expectEqualStrings("42", (try keptFailure(a, -32000, "42")).failure.data orelse "(dropped)");
    try testing.expectEqualStrings("{\"a\":[1,2]}", (try keptFailure(a, -32602, "{ \"a\" : [ 1 , 2 ] }")).failure.data orelse "(dropped)");
    try testing.expectEqualStrings("{\"errors\":[{\"path\":[\"limit\"]}]}", (try keptFailure(a, -32602, "{  \"errors\" : [   { \"path\" : [ \"limit\" ] }   ]  }")).failure.data orelse "(dropped)");
    try testing.expectEqualStrings("\"\u{e9}/\"", (try keptFailure(a, -32602, "\"\\u00e9\\/\"")).failure.data orelse "(dropped)");
}

test "copyCall keeps nothing for an error without data or with null data, and its code and message as they were" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqual(@as(?[]const u8, null), (try keptFailure(a, -32602, null)).failure.data);
    try testing.expectEqual(@as(?[]const u8, null), (try keptFailure(a, -32602, "null")).failure.data);
    const kept = try keptFailure(a, -32602, "{\"errors\":[]}");
    try testing.expectEqual(@as(i64, -32602), kept.failure.code);
    try testing.expectEqualStrings("\"m\"", kept.failure.message);
}

test "copyCall holds data whose compact text is exactly the cap whole, and cuts one byte more" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const fit = try a.alloc(u8, data_cap);
    @memset(fit, 'x');
    fit[0] = '"';
    fit[data_cap - 1] = '"';
    try testing.expectEqualStrings(fit, (try keptFailure(a, -32602, fit)).failure.data orelse "(dropped)");
    const over = try a.alloc(u8, data_cap + 1);
    @memset(over, 'x');
    over[0] = '"';
    over[data_cap] = '"';
    try expectBoundedCut(a, over, (try keptFailure(a, -32602, over)).failure.data orelse return error.TestUnexpectedResult);
}

test "copyCall counts escapes against the cap: quotes and backslashes cost two bytes, control bytes six" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const quotes = try a.alloc(u8, 2 + 2 * 5000);
    quotes[0] = '"';
    quotes[quotes.len - 1] = '"';
    for (0..5000) |i| {
        quotes[1 + 2 * i] = '\\';
        quotes[2 + 2 * i] = '"';
    }
    const cut = (try keptFailure(a, -32602, quotes)).failure.data orelse return error.TestUnexpectedResult;
    try expectBoundedCut(a, quotes, cut);
    const decoded = try json_decode.parseFromSliceLeaky([]const u8, a, cut, .{});
    const at = std.mem.find(u8, decoded, cut_marker).?;
    try testing.expectEqual(@as(usize, data_cap - 2), 2 * at);
    const bell_text = try a.alloc(u8, 2000);
    @memset(bell_text, 0x07);
    const bells = try std.json.Stringify.valueAlloc(a, bell_text, .{});
    try expectBoundedCut(a, bells, (try keptFailure(a, -32602, bells)).failure.data orelse return error.TestUnexpectedResult);
    const raw_bells = try a.alloc(u8, 20000);
    @memset(raw_bells, 0x07);
    try expectBoundedCut(a, raw_bells, (try keptFailure(a, -32602, raw_bells)).failure.data orelse return error.TestUnexpectedResult);
    const mixed = try a.alloc(u8, 20000);
    for (mixed, 0..) |*byte, i| byte.* = "\"\\\x07\n\ta"[i % 6];
    try expectBoundedCut(a, mixed, (try keptFailure(a, -32602, mixed)).failure.data orelse return error.TestUnexpectedResult);
    var written: std.Io.Writer.Allocating = .init(a);
    for (0..0x80) |byte| {
        written.clearRetainingCapacity();
        try std.json.Stringify.encodeJsonStringChars(&.{@as(u8, @intCast(byte))}, .{}, &written.writer);
        try testing.expectEqual(written.writer.buffered().len, escapedCost(&.{@as(u8, @intCast(byte))}));
    }
}

test "copyCall cuts data that compacts to more than the cap even when its own text is shorter" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const floats = try a.alloc(u8, 7 * 1000);
    for (0..1000) |i| @memcpy(floats[7 * i ..][0..7], "1e-300,");
    floats[floats.len - 1] = ']';
    const raw = try a.print("[{s}", .{floats});
    try testing.expect(raw.len < data_cap);
    try expectBoundedCut(a, raw, (try keptFailure(a, -32602, raw)).failure.data orelse return error.TestUnexpectedResult);
}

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

fn tinyNumbers(a: Allocator) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.append(a, '[');
    for (0..2340) |_| try out.appendSlice(a, "5e-324,");
    try out.appendSlice(a, "0]");
    return out.items;
}

fn nestedArrays(a: Allocator, depth: usize) ![]const u8 {
    const text = try a.alloc(u8, depth * 2);
    @memset(text[0..depth], '[');
    @memset(text[depth..], ']');
    return text;
}

test "copyCall gives the model what it gave for the hostile data a review sent" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const tiny = try tinyNumbers(a);
    try testing.expectEqual(@as(usize, 16383), tiny.len);
    const tiny_kept = (try keptFailure(a, -32602, tiny)).failure.data orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(usize, 8240), tiny_kept.len);
    try testing.expect(std.mem.find(u8, tiny_kept, " ... [data truncated: 765183 bytes, cap is 8192]\"") != null);
    try expectBoundedCut(a, tiny, tiny_kept);
    const deep = try nestedArrays(a, 10_000);
    const deep_kept = (try keptFailure(a, -32602, deep)).failure.data orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(usize, 8239), deep_kept.len);
    try expectBoundedCut(a, deep, deep_kept);
    const at_limit = try nestedArrays(a, 128);
    try testing.expectEqualStrings(at_limit, (try keptFailure(a, -32602, at_limit)).failure.data orelse return error.TestUnexpectedResult);
    try testing.expectEqual(@as(?[]const u8, null), (try keptFailure(a, -32602, try nestedArrays(a, 129))).failure.data);
}

test "copyCall never holds more than the cap of the compact text, even for the moment of the cut" {
    var out: std.heap.ArenaAllocator = .init(testing.allocator);
    defer out.deinit();
    const tiny = try tinyNumbers(out.allocator());
    var tree: PeakAllocator = .{ .backing = testing.allocator };
    {
        var arena: std.heap.ArenaAllocator = .init(tree.allocator());
        defer arena.deinit();
        _ = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), tiny, .{});
    }
    var scratch: PeakAllocator = .{ .backing = testing.allocator };
    const kept = (try boundErrorData(scratch.allocator(), out.allocator(), tiny)).?;
    try expectBoundedCut(out.allocator(), tiny, kept);
    try testing.expectEqual(@as(usize, 0), scratch.live);
    try testing.expect(scratch.peak <= tree.peak + 2 * data_cap);
}

test "copyCall never holds a huge error data whole, and cuts it where a character ends" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const huge = try testing.allocator.alloc(u8, 1024 * 1024);
    defer testing.allocator.free(huge);
    @memset(huge, 'x');
    huge[0] = '"';
    huge[huge.len - 1] = '"';
    const before = arena.queryCapacity();
    const cut = (try keptFailure(a, -32602, huge)).failure.data orelse return error.TestUnexpectedResult;
    try expectBoundedCut(a, huge, cut);
    try testing.expect(arena.queryCapacity() - before < 64 * 1024);
    const letters = [_][]const u8{ "\u{e9}", "\u{20ac}", "\u{1f600}" };
    for (letters) |letter| {
        for (0..letter.len) |shift| {
            const wide = try a.alloc(u8, 3 * data_cap);
            wide[0] = '"';
            var at: usize = 1;
            for (0..shift) |_| {
                wide[at] = 'a';
                at += 1;
            }
            while (at + letter.len < wide.len) : (at += letter.len) @memcpy(wide[at..][0..letter.len], letter);
            while (at < wide.len - 1) : (at += 1) wide[at] = 'a';
            wide[wide.len - 1] = '"';
            try expectBoundedCut(a, wide, (try keptFailure(a, -32602, wide)).failure.data orelse return error.TestUnexpectedResult);
        }
    }
}

test "copyCall leaves out data it cannot read safely: not UTF-8, not JSON, or nested past the limit" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bytes = try a.alloc(u8, 20000);
    @memset(bytes, 0xff);
    try testing.expectEqual(@as(?[]const u8, null), (try keptFailure(a, -32602, bytes)).failure.data);
    try testing.expectEqual(@as(?[]const u8, null), (try keptFailure(a, -32602, bytes[0..100])).failure.data);
    try testing.expectEqual(@as(?[]const u8, null), (try keptFailure(a, -32602, "{\"a\":")).failure.data);
    for ([_]usize{ data_depth_max, data_depth_max + 1, 300, 1900 }) |depth| {
        const nested = try a.alloc(u8, depth * 2);
        @memset(nested[0..depth], '[');
        @memset(nested[depth..], ']');
        const kept = (try keptFailure(a, -32602, nested)).failure.data;
        if (depth <= data_depth_max) {
            try testing.expectEqualStrings(nested, kept orelse "(dropped)");
        } else {
            try testing.expectEqual(@as(?[]const u8, null), kept);
        }
    }
    const brackets = try a.alloc(u8, 2 + 400);
    @memset(brackets, '[');
    brackets[0] = '"';
    brackets[brackets.len - 1] = '"';
    try testing.expectEqualStrings(brackets, (try keptFailure(a, -32602, brackets)).failure.data orelse "(dropped)");
}

test "copyCall writes numbers as std.json does, as core's own round trip would, and leaves out a repeated key" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("0.1", (try keptFailure(a, -32602, "0.1000000000000000055511151231257827")).failure.data orelse return error.TestUnexpectedResult);
    try testing.expectEqualStrings("12345678901234567000", (try keptFailure(a, -32602, "12345678901234567890.5")).failure.data orelse return error.TestUnexpectedResult);
    try testing.expectEqual(@as(?[]const u8, null), (try keptFailure(a, -32602, "{\"a\":1,\"a\":2}")).failure.data);
}

test "copyCall leaves out the data of a -32042 answer: the URLs it lists are the host's to ask about" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const urls = "{\"elicitations\":[{\"mode\":\"url\",\"elicitationId\":\"e1\",\"url\":\"https://example.test/authorize\",\"message\":\"Sign in\"}]}";
    const kept = try keptFailure(a, -32042, urls);
    try testing.expectEqual(@as(i64, -32042), kept.failure.code);
    try testing.expectEqual(@as(?[]const u8, null), kept.failure.data);
}

test "copyCall keeps a successful result and an ended call as they were" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ok = try copyCall(testing.allocator, a, .{
        .answer = @as(?mcp.tools.Call, .{ .result = .{ .content = "[]", .structured = null, .is_error = true } }),
        .outcome = engine.Outcome.result,
        .maybe_ran = false,
        .timed_out = false,
    });
    try testing.expectEqualStrings("[]", ok.result.content);
    try testing.expect(ok.result.is_error);
    const lost = try copyCall(testing.allocator, a, .{
        .answer = @as(?mcp.tools.Call, null),
        .outcome = engine.Outcome.lost,
        .maybe_ran = true,
        .timed_out = false,
    });
    try testing.expectEqual(engine.Outcome.lost, lost.ended.outcome);
}

test "a lost call's trace line names the server, transport, reason, protocol, status, and restart, and nothing else" {
    var buf: [lost_call_line_max_bytes]u8 = undefined;
    try testing.expectEqualStrings(
        "MCP call lost server=web transport=http why=stream_broken protocol=2026-07-28 status=0 restarted=false",
        lostCallLine(&buf, "web", "http", "stream_broken", "2026-07-28", 0, false),
    );
    try testing.expectEqualStrings(
        "MCP call lost server=web transport=http why=resume_refused protocol=2025-11-25 status=503 restarted=false",
        lostCallLine(&buf, "web", "http", "resume_refused", "2025-11-25", 503, false),
    );
    try testing.expectEqualStrings(
        "MCP call lost server=local transport=stdio why=link_down protocol=none status=0 restarted=true",
        lostCallLine(&buf, "local", "stdio", "link_down", null, 0, true),
    );
}

test "many failing calls with a huge error data each stay bounded" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const huge = try testing.allocator.alloc(u8, 300 * 1024);
    defer testing.allocator.free(huge);
    @memset(huge, 'x');
    huge[0] = '"';
    huge[huge.len - 1] = '"';
    const calls = 200;
    const before = arena.queryCapacity();
    for (0..calls) |_| {
        const cut = (try keptFailure(a, -32602, huge)).failure.data orelse return error.TestUnexpectedResult;
        try testing.expect(cut.len <= data_cap + data_marker_max);
    }
    try testing.expect(arena.queryCapacity() - before < calls * (2 * data_cap));
}

const ErrorDataScript = struct {
    bytes: []const u8,
    at: usize = 0,

    fn next(s: *ErrorDataScript) u8 {
        if (s.at >= s.bytes.len) return 0;
        defer s.at += 1;
        return s.bytes[s.at];
    }
};

const json_gaps = [_][]const u8{ "", " ", "\t", "\n", "\r", " \r\n\t" };

fn appendGap(a: Allocator, out: *std.ArrayList(u8), script: *ErrorDataScript) !void {
    try out.appendSlice(a, json_gaps[script.next() % json_gaps.len]);
}

fn appendSecondValue(a: Allocator, out: *std.ArrayList(u8), script: *ErrorDataScript, object: bool) !void {
    try appendGap(a, out, script);
    try out.append(a, ',');
    try appendGap(a, out, script);
    if (object) {
        try out.appendSlice(a, "\"a\"");
        try appendGap(a, out, script);
        try out.append(a, ':');
        try appendGap(a, out, script);
    }
    try out.append(a, '0');
}

fn spacedErrorData(a: Allocator, script: *ErrorDataScript, shape: u8, string: []const u8, second: bool) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try appendGap(a, &out, script);
    switch (shape) {
        2 => try out.appendSlice(a, string),
        3 => {
            try out.append(a, '{');
            try appendGap(a, &out, script);
            try out.appendSlice(a, "\"detail\"");
            try appendGap(a, &out, script);
            try out.append(a, ':');
            try appendGap(a, &out, script);
            try out.appendSlice(a, string);
            if (second) try appendSecondValue(a, &out, script, true);
            try appendGap(a, &out, script);
            try out.append(a, '}');
        },
        else => {
            try out.append(a, '[');
            try appendGap(a, &out, script);
            try out.appendSlice(a, string);
            if (second) try appendSecondValue(a, &out, script, false);
            try appendGap(a, &out, script);
            try out.append(a, ']');
        },
    }
    try appendGap(a, &out, script);
    return out.items;
}

fn fuzzErrorData(_: void, smith: *testing.Smith) !void {
    var buffer: [64]u8 = undefined;
    const len = smith.slice(&buffer);
    var script: ErrorDataScript = .{ .bytes = buffer[0..len] };
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const code: i64 = switch (script.next() % 3) {
        0 => -32602,
        1 => -32603,
        else => -32042,
    };
    const shape = script.next() % 6;
    const mode = script.next() % 4;
    const near_cap: usize = if (shape == 5) data_cap / 2 else data_cap;
    var target: usize = switch (mode) {
        0 => script.next() % 64 + 1,
        1 => near_cap - 24 + @as(usize, script.next() % 48),
        2 => 3 * data_cap,
        else => 100 * 1024,
    };
    const letters = [_][]const u8{ "a", "\u{e9}", "\u{20ac}", "\u{1f600}" };
    const classes = [_][]const u8{ "\"", "\\", "\x07", "\n", "\"\\\x07", "\\\"" };
    const letter = letters[script.next() % letters.len];
    const class = classes[script.next() % classes.len];
    const quoted = script.next() % 2 == 0;
    const heavy = script.next() % 2 == 1;
    const unit = if (shape == 5 or heavy) class else letter;
    if (heavy and shape != 5 and mode == 1) target = data_cap / 2 - 24 + target % 48;
    var text: std.ArrayList(u8) = .empty;
    var count: usize = 0;
    while (text.items.len + unit.len <= target) : (count += 1) {
        if (shape != 5 and !heavy and quoted and count % 7 == 6) {
            try text.append(a, '"');
        } else try text.appendSlice(a, unit);
    }
    const string = try std.json.Stringify.valueAlloc(a, text.items, .{});
    const second = script.next() % 2 == 1;
    const data: ?[]const u8 = switch (shape) {
        0 => null,
        1 => "null",
        2, 3, 4 => try spacedErrorData(a, &script, shape, string, second),
        else => text.items,
    };

    const kept = (try keptFailure(a, code, data)).failure.data;

    if (code == -32042 or shape < 2) {
        try testing.expectEqual(@as(?[]const u8, null), kept);
        return;
    }
    const raw = data.?;
    var source: []const u8 = raw;
    if (raw.len <= data_parse_max) {
        if (!try std.json.validate(a, raw)) {
            try testing.expectEqual(@as(?[]const u8, null), kept);
            return;
        }
        source = try withoutSpaces(a, raw);
        if (source.len <= data_cap) {
            const held = kept orelse return error.TestUnexpectedResult;
            try expectNoSpaceOutsideStrings(held);
            const want = try json_decode.parseFromSliceLeaky(std.json.Value, a, raw, .{});
            const got = try json_decode.parseFromSliceLeaky(std.json.Value, a, held, .{});
            try testing.expect(jsonEqual(want, got));
            return;
        }
    }
    const held = kept orelse {
        try testing.expect(!std.unicode.utf8ValidateSlice(raw));
        return;
    };
    try expectCutOf(a, source, held);
}

fn withoutSpaces(a: Allocator, raw: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var in_string = false;
    var escaped = false;
    for (raw) |byte| {
        if (in_string) {
            if (escaped) {
                escaped = false;
            } else if (byte == '\\') {
                escaped = true;
            } else if (byte == '"') in_string = false;
        } else if (byte == '"') {
            in_string = true;
        } else if (std.ascii.isWhitespace(byte)) continue;
        try out.append(a, byte);
    }
    return out.items;
}

fn expectNoSpaceOutsideStrings(text: []const u8) !void {
    var in_string = false;
    var escaped = false;
    for (text) |byte| {
        if (in_string) {
            if (escaped) {
                escaped = false;
            } else if (byte == '\\') {
                escaped = true;
            } else if (byte == '"') in_string = false;
        } else if (byte == '"') {
            in_string = true;
        } else try testing.expect(!std.ascii.isWhitespace(byte));
    }
}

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

test "a failed call's error data is kept whole or cut at a character, within the cap, on fuzzed bytes" {
    try std.testing.fuzz({}, fuzzErrorData, .{
        .corpus = &(.{""} ++ @import("fuzz_corpus").mcp_error_data.*),
    });
}

test "every saved input of the mcp_error_data fuzz target starts with the length of the bytes it holds" {
    try @import("fuzz_seed").expectSavedSlices(@import("fuzz_corpus").mcp_error_data);
}

test "a session past the owner's key limit runs the extra server itself" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const home = try sharedHome("keys");
    defer freeSharedHome(home);
    var stop = std.atomic.Value(bool).init(false);
    const served = try std.Thread.spawn(.{}, serveOwner, .{ testing.io, testing.allocator, home, &stop });
    defer {
        stop.store(true, .release);
        served.join();
    }
    try waitForOwner(home);

    const count = owner_core.max_keys_per_client + 1;
    var names: [count][16]u8 = undefined;
    var configs: [count]mcp_contract.McpServerConfig = undefined;
    for (&configs, &names, 0..) |*server, *name, i| {
        name.* = "srv-000000000000".*;
        name.*[14] = "0123456789abcdef"[i / 16];
        name.*[15] = "0123456789abcdef"[i % 16];
        server.* = .{ .name = name, .command = f.server };
    }
    var options = f.options();
    options.share = .{ .fx_home = home, .spawn_owner = false };
    var r: Runtime = undefined;
    try r.start(testing.allocator, testing.io, &configs, &f.inherited, options);
    defer r.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    for (configs[0..owner_core.max_keys_per_client]) |server| {
        const listed = try r.tools(a, server.name, null);
        try testing.expectEqual(@as(usize, 1), listed.tools.len);
    }
    const extra = try r.tools(a, configs[owner_core.max_keys_per_client].name, null);
    try testing.expectEqual(@as(usize, 1), extra.tools.len);
    const again = try r.tools(a, configs[0].name, null);
    try testing.expectEqual(@as(usize, 1), again.tools.len);
}

test "a login on a shared stdio server is NotHttp, and a saved login passes it by" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const home = try sharedHome("login");
    defer freeSharedHome(home);
    var stop = std.atomic.Value(bool).init(false);
    const served = try std.Thread.spawn(.{}, serveOwner, .{ testing.io, testing.allocator, home, &stop });
    defer {
        stop.store(true, .release);
        served.join();
    }
    try waitForOwner(home);

    const configs = [_]mcp_contract.McpServerConfig{.{ .name = "fake", .command = f.server }};
    var options = f.options();
    options.share = .{ .fx_home = home, .spawn_owner = false };
    var r: Runtime = undefined;
    try r.start(testing.allocator, testing.io, &configs, &f.inherited, options);
    defer r.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try testing.expectEqual(@as(usize, 1), (try r.tools(a, "fake", null)).tools.len);
    try testing.expectError(error.NotHttp, r.login("fake", false));
    try r.pickUpLogins();
}

test "a shared server's status comes from the owner" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const home = try sharedHome("status");
    defer freeSharedHome(home);
    var stop = std.atomic.Value(bool).init(false);
    const served = try std.Thread.spawn(.{}, serveOwner, .{ testing.io, testing.allocator, home, &stop });
    defer {
        stop.store(true, .release);
        served.join();
    }
    try waitForOwner(home);

    const configs = [_]mcp_contract.McpServerConfig{.{ .name = "fake", .command = f.server }};
    var options = f.options();
    options.share = .{ .fx_home = home, .spawn_owner = false };
    var r: Runtime = undefined;
    try r.start(testing.allocator, testing.io, &configs, &f.inherited, options);
    defer r.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const listed = try r.tools(a, "fake", null);
    try testing.expectEqual(@as(usize, 1), listed.tools.len);
    const listed_status = (try r.statuses(a))[0];
    try testing.expectEqual(State.ready, listed_status.state);
    try testing.expectEqual(@as(usize, 1), listed_status.tools);
    try testing.expectEqualStrings("2025-11-25", listed_status.version.?);
    try testing.expect(!listed_status.needs_login and !listed_status.signed_in and !listed_status.signing_in);
}

test "a reload that changes a shared server's env ends this session's call on it, and the next call works" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const home = try sharedHome("reload");
    defer freeSharedHome(home);
    var stop = std.atomic.Value(bool).init(false);
    const served = try std.Thread.spawn(.{}, serveOwner, .{ testing.io, testing.allocator, home, &stop });
    defer {
        stop.store(true, .release);
        served.join();
    }
    try waitForOwner(home);

    var one = [_]mcp_contract.McpEnvVar{.{ .key = @constCast("MODE"), .value = @constCast("one") }};
    var two = [_]mcp_contract.McpEnvVar{.{ .key = @constCast("MODE"), .value = @constCast("two") }};
    const before = [_]mcp_contract.McpServerConfig{.{ .name = "fake", .command = f.server, .env = &one }};
    var options = f.options();
    options.share = .{ .fx_home = home, .spawn_owner = false };
    var r: Runtime = undefined;
    try r.start(testing.allocator, testing.io, &before, &f.inherited, options);
    defer r.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqual(@as(usize, 1), (try r.tools(a, "fake", null)).tools.len);

    const Caller = struct {
        fn run(runtime: *Runtime, out: *?CallResult) void {
            var ca: std.heap.ArenaAllocator = .init(testing.allocator);
            defer ca.deinit();
            out.* = runtime.call(ca.allocator(), "fake", "echo", "{\"text\":\"slow\"}", null, null) catch null;
        }
    };
    var first: ?CallResult = null;
    const caller = try std.Thread.spawn(.{}, Caller.run, .{ &r, &first });
    try testing.io.sleep(.fromMilliseconds(300), .awake);

    const after = [_]mcp_contract.McpServerConfig{.{ .name = "fake", .command = f.server, .env = &two }};
    const done = try r.reload(&after, &f.inherited);
    caller.join();
    const ended = first orelse return error.NoCallResult;
    try testing.expect(ended == .ended and ended.ended.outcome == .cancelled);
    try testing.expect(!done.kept[0]);

    const pid = try pidOf(&r, a, "fake");
    try testing.expect(pid.len > 0);
    try testing.expectEqual(State.ready, (try r.statuses(a))[0].state);
}

test "a reload that removes a shared server ends this session's call on it, and says a server was dropped" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const home = try sharedHome("removed");
    defer freeSharedHome(home);
    var stop = std.atomic.Value(bool).init(false);
    const served = try std.Thread.spawn(.{}, serveOwner, .{ testing.io, testing.allocator, home, &stop });
    defer {
        stop.store(true, .release);
        served.join();
    }
    try waitForOwner(home);

    const before = [_]mcp_contract.McpServerConfig{.{ .name = "fake", .command = f.server }};
    var options = f.options();
    options.share = .{ .fx_home = home, .spawn_owner = false };
    var r: Runtime = undefined;
    try r.start(testing.allocator, testing.io, &before, &f.inherited, options);
    defer r.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqual(@as(usize, 1), (try r.tools(a, "fake", null)).tools.len);

    const Caller = struct {
        fn run(runtime: *Runtime, out: *?CallResult) void {
            var ca: std.heap.ArenaAllocator = .init(testing.allocator);
            defer ca.deinit();
            out.* = runtime.call(ca.allocator(), "fake", "echo", "{\"text\":\"slow\"}", null, null) catch null;
        }
    };
    var first: ?CallResult = null;
    const caller = try std.Thread.spawn(.{}, Caller.run, .{ &r, &first });
    try testing.io.sleep(.fromMilliseconds(300), .awake);

    const done = try r.reload(&.{}, &f.inherited);
    caller.join();
    const ended = first orelse return error.NoCallResult;
    try testing.expect(ended == .ended and ended.ended.outcome == .cancelled);
    try testing.expect(done.dropped);
    try testing.expectEqual(@as(usize, 0), r.resolved.servers.len);
}

test "a shared server runs in this session when no owner can start" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const home = "/tmp/xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx/home";
    const configs = [_]mcp_contract.McpServerConfig{.{ .name = "fake", .command = f.server }};
    var options = f.options();
    options.share = .{ .fx_home = home };
    var r: Runtime = undefined;
    try r.start(testing.allocator, testing.io, &configs, &f.inherited, options);
    defer r.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try testing.expect(r.shared == null);
    try testing.expectEqual(@as(usize, 1), (try r.tools(a, "fake", null)).tools.len);
    const pid = try pidOf(&r, a, "fake");
    try testing.expect(pid.len > 0);
    const status = (try r.statuses(a))[0];
    try testing.expectEqual(State.ready, status.state);
    try testing.expectEqual(@as(usize, 1), status.tools);
}

test "a shared server runs in this session when no owner answers" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const home = try sharedHome("nobody");
    defer freeSharedHome(home);
    const configs = [_]mcp_contract.McpServerConfig{.{ .name = "fake", .command = f.server }};
    var options = f.options();
    options.share = .{ .fx_home = home, .spawn_owner = false };
    var r: Runtime = undefined;
    try r.start(testing.allocator, testing.io, &configs, &f.inherited, options);
    defer r.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const pid = try pidOf(&r, a, "fake");
    try testing.expect(pid.len > 0);
    try testing.expectEqual(State.ready, (try r.statuses(a))[0].state);
    try testing.expect(r.shared != null and !r.shared.?.has("fake"));
}

fn waitReady(r: *Runtime, a: Allocator) !void {
    const deadline = std.Io.Clock.awake.now(testing.io).toMilliseconds() + 2_000;
    while (std.Io.Clock.awake.now(testing.io).toMilliseconds() < deadline) {
        if ((try r.statuses(a))[0].state == .ready) return;
        try testing.io.sleep(.fromMilliseconds(20), .awake);
    }
    return error.ServerNeverReady;
}

test "two runtimes share one server through one owner, and one leaving keeps the other's call working" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const home = try sharedHome("pair");
    defer freeSharedHome(home);
    var stop = std.atomic.Value(bool).init(false);
    const served = try std.Thread.spawn(.{}, serveOwner, .{ testing.io, testing.allocator, home, &stop });
    defer {
        stop.store(true, .release);
        served.join();
    }
    try waitForOwner(home);

    const configs = [_]mcp_contract.McpServerConfig{.{ .name = "fake", .command = f.server }};
    var options = f.options();
    options.share = .{ .fx_home = home, .spawn_owner = false };
    var first: Runtime = undefined;
    try first.start(testing.allocator, testing.io, &configs, &f.inherited, options);
    var first_up = true;
    defer if (first_up) first.deinit();
    var second: Runtime = undefined;
    try second.start(testing.allocator, testing.io, &configs, &f.inherited, options);
    defer second.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const first_pid = try pidOf(&first, a, "fake");
    const second_pid = try pidOf(&second, a, "fake");
    try testing.expectEqualStrings(first_pid, second_pid);
    const pid = try testing_pid.parse(first_pid);

    const Caller = struct {
        fn run(runtime: *Runtime, cancel: *std.atomic.Value(bool), out: *?engine.Outcome) void {
            var ca: std.heap.ArenaAllocator = .init(testing.allocator);
            defer ca.deinit();
            const result = runtime.call(ca.allocator(), "fake", "echo", "{\"text\":\"slow\"}", cancel, null) catch return;
            if (result == .ended) out.* = result.ended.outcome;
        }
    };
    var cancel = std.atomic.Value(bool).init(false);
    var outcome: ?engine.Outcome = null;
    const caller = try std.Thread.spawn(.{}, Caller.run, .{ &second, &cancel, &outcome });
    try testing.io.sleep(.fromMilliseconds(300), .awake);

    try waitReady(&second, a);
    first.deinit();
    first_up = false;
    try testing.expect(try running(pid));
    try waitReady(&second, a);

    cancel.store(true, .release);
    caller.join();
    try testing.expectEqual(@as(?engine.Outcome, .cancelled), outcome);
    try testing.expect(try running(pid));
}

test "an owner that dies ends a call in flight as lost, and the next call starts a new owner" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const home = try sharedHome("orphan");
    defer freeSharedHome(home);
    var stop = std.atomic.Value(bool).init(false);
    var served: ?std.Thread = try std.Thread.spawn(.{}, serveOwner, .{ testing.io, testing.allocator, home, &stop });
    defer {
        stop.store(true, .release);
        if (served) |thread| thread.join();
    }
    try waitForOwner(home);

    const configs = [_]mcp_contract.McpServerConfig{.{ .name = "fake", .command = f.server }};
    var options = f.options();
    options.share = .{ .fx_home = home, .spawn_owner = false };
    var r: Runtime = undefined;
    try r.start(testing.allocator, testing.io, &configs, &f.inherited, options);
    defer r.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const first_pid = try pidOf(&r, a, "fake");

    const Caller = struct {
        fn run(runtime: *Runtime, out: *?CallResult) void {
            var ca: std.heap.ArenaAllocator = .init(testing.allocator);
            defer ca.deinit();
            out.* = runtime.call(ca.allocator(), "fake", "echo", "{\"text\":\"slow\"}", null, null) catch null;
        }
    };
    var in_flight: ?CallResult = null;
    const caller = try std.Thread.spawn(.{}, Caller.run, .{ &r, &in_flight });
    try testing.io.sleep(.fromMilliseconds(300), .awake);

    stop.store(true, .release);
    served.?.join();
    served = null;
    caller.join();
    const ended = in_flight orelse return error.NoCallResult;
    try testing.expect(ended == .ended and ended.ended.maybe_ran);

    stop.store(false, .release);
    served = try std.Thread.spawn(.{}, serveOwner, .{ testing.io, testing.allocator, home, &stop });
    try waitForOwner(home);
    const second_pid = try pidOf(&r, a, "fake");
    try testing.expect(!std.mem.eql(u8, first_pid, second_pid));
}

test "deinit while a shared call waits ends it and returns" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const home = try sharedHome("leaving");
    defer freeSharedHome(home);
    var stop = std.atomic.Value(bool).init(false);
    const served = try std.Thread.spawn(.{}, serveOwner, .{ testing.io, testing.allocator, home, &stop });
    defer {
        stop.store(true, .release);
        served.join();
    }
    try waitForOwner(home);

    const configs = [_]mcp_contract.McpServerConfig{.{ .name = "fake", .command = f.server }};
    var options = f.options();
    options.share = .{ .fx_home = home, .spawn_owner = false };
    var r: Runtime = undefined;
    try r.start(testing.allocator, testing.io, &configs, &f.inherited, options);
    var up = true;
    defer if (up) r.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    _ = try pidOf(&r, arena.allocator(), "fake");

    const Waiter = struct {
        fn run(runtime: *Runtime, err_out: *?Error, outcome: *?engine.Outcome) void {
            var ca: std.heap.ArenaAllocator = .init(testing.allocator);
            defer ca.deinit();
            const result = runtime.call(ca.allocator(), "fake", "echo", "{\"text\":\"slow\"}", null, null) catch |err| {
                err_out.* = err;
                return;
            };
            if (result == .ended) outcome.* = result.ended.outcome;
        }
    };
    var err_out: ?Error = null;
    var outcome: ?engine.Outcome = null;
    const waiter = try std.Thread.spawn(.{}, Waiter.run, .{ &r, &err_out, &outcome });
    try testing.io.sleep(.fromMilliseconds(300), .awake);

    const started = std.Io.Clock.awake.now(testing.io).toMilliseconds();
    r.deinit();
    up = false;
    const took = std.Io.Clock.awake.now(testing.io).toMilliseconds() - started;
    waiter.join();
    try testing.expect(took < 5_000);
    if (outcome) |how| {
        try testing.expectEqual(engine.Outcome.cancelled, how);
    } else if (err_out) |err| {
        try testing.expect(err == error.Stopped or err == error.Cancelled);
    } else return error.TheCallNeverEnded;
}

test "mod pin lifetime holds version across reload until retired server exits and counts per slot" {
    if (comptime build_options.libfx) return;
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    try f.tmp.dir.createDirPath(testing.io, "mods");
    try f.tmp.dir.createDirPath(testing.io, "src");
    const mods_root = try io_mod.dirRealpathAlloc(testing.allocator, f.tmp.dir, "mods");
    defer testing.allocator.free(mods_root);
    const src_dir = try io_mod.dirRealpathAlloc(testing.allocator, f.tmp.dir, "src");
    defer testing.allocator.free(src_dir);

    const server_body = try f.tmp.dir.readFileAlloc(testing.io, "server", testing.allocator, .limited(64 * 1024));
    defer testing.allocator.free(server_body);
    try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "src/srv", .data = server_body, .flags = .{ .permissions = .executable_file } });
    try f.tmp.dir.writeFile(testing.io, .{
        .sub_path = "src/mod.json",
        .data = "{\"name\":\"alpha\",\"version\":\"1.0.0\",\"mcp\":{\"s1\":{\"command\":\"srv\"},\"s2\":{\"command\":\"srv\"}}}",
    });
    try testing.expectEqual(mods.Outcome.ok, try mods.add(testing.allocator, mods_root, "alpha", src_dir));

    var pins_v1 = try mods.loadModPins(testing.allocator, mods_root);
    defer pins_v1.deinit(testing.allocator);
    const v1_token = pins_v1.pins[0].token;
    const v1_path = try testing.allocator.dupe(u8, pins_v1.pins[0].path);
    defer testing.allocator.free(v1_path);
    const v1_srv = try std.Io.Dir.path.join(testing.allocator, &.{ v1_path, "srv" });
    defer testing.allocator.free(v1_srv);

    const cfgs_v1 = [_]mcp_contract.McpServerConfig{
        .{ .name = "s1", .source = .mod, .scope = .profile, .mod_name = "alpha", .command = v1_srv, .cwd = v1_path },
        .{ .name = "s2", .source = .mod, .scope = .profile, .mod_name = "alpha", .command = v1_srv, .cwd = v1_path },
    };
    var opts = f.options();
    opts.mod_pins = &pins_v1;
    opts.mods_root = mods_root;
    var r: Runtime = undefined;
    try r.start(testing.allocator, testing.io, &cfgs_v1, &f.inherited, opts);
    var up = true;
    defer if (up) r.deinit();

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try testing.expectEqual(@as(usize, 1), (try r.tools(a, "s1", null)).tools.len);
    try testing.expectEqual(@as(usize, 1), (try r.tools(a, "s2", null)).tools.len);

    try f.tmp.dir.writeFile(testing.io, .{
        .sub_path = "src/mod.json",
        .data = "{\"name\":\"alpha\",\"version\":\"2.0.0\",\"mcp\":{\"s1\":{\"command\":\"srv\"}}}",
    });
    try testing.expectEqual(mods.Outcome.ok, try mods.update(testing.allocator, mods_root, "alpha", src_dir));

    var pins_v2 = try mods.loadModPins(testing.allocator, mods_root);
    defer pins_v2.deinit(testing.allocator);
    const v2_path = try testing.allocator.dupe(u8, pins_v2.pins[0].path);
    defer testing.allocator.free(v2_path);
    const v2_srv = try std.Io.Dir.path.join(testing.allocator, &.{ v2_path, "srv" });
    defer testing.allocator.free(v2_srv);

    const cfgs_mid = [_]mcp_contract.McpServerConfig{
        .{ .name = "s1", .source = .mod, .scope = .profile, .mod_name = "alpha", .command = v2_srv, .cwd = v2_path },
        .{ .name = "s2", .source = .mod, .scope = .profile, .mod_name = "alpha", .command = v1_srv, .cwd = v1_path },
    };
    _ = try r.reloadWithPins(&cfgs_mid, &f.inherited, &pins_v2, mods_root);

    try testing.io.sleep(.fromMilliseconds(150), .awake);
    var mods_dir = try std.Io.Dir.cwd().openDir(testing.io, mods_root, .{});
    defer mods_dir.close(testing.io);
    var pins_dir = try mods.pins.openPrivatePinsDirIfPresent(mods_dir, testing.io);
    if (pins_dir) |*pd| {
        defer pd.close(testing.io);
        var folder_buf: [mods.manifest.max_name_bytes + 1 + mods.pins.token_hex_bytes]u8 = undefined;
        const folder_v1 = mods.pins.formatVersionFolder(&folder_buf, "alpha", &v1_token);
        switch (try mods.pins.tryAcquireExclusive(testing.io, pd.*, folder_v1)) {
            .busy => {},
            .acquired => |lf| {
                var f_mut = lf;
                f_mut.unlock(testing.io);
                f_mut.close(testing.io);
                return error.TestUnexpectedResult;
            },
        }
    }

    var pins_v2b = try mods.loadModPins(testing.allocator, mods_root);
    defer pins_v2b.deinit(testing.allocator);
    const cfgs_v2 = [_]mcp_contract.McpServerConfig{
        .{ .name = "s1", .source = .mod, .scope = .profile, .mod_name = "alpha", .command = v2_srv, .cwd = v2_path },
    };
    _ = try r.reloadWithPins(&cfgs_v2, &f.inherited, &pins_v2b, mods_root);

    var cleaned = false;
    for (0..40) |_| {
        std.Io.Dir.accessAbsolute(testing.io, v1_path, .{}) catch {
            cleaned = true;
            break;
        };
        try testing.io.sleep(.fromMilliseconds(50), .awake);
    }
    try testing.expect(cleaned);

    r.deinit();
    up = false;
}

test "reload keeps old mod pin held while retired server is still exiting (ModServe release_on_reload)" {
    if (comptime build_options.libfx) return;
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    try f.tmp.dir.createDirPath(testing.io, "mods");
    try f.tmp.dir.createDirPath(testing.io, "src");
    const mods_root = try io_mod.dirRealpathAlloc(testing.allocator, f.tmp.dir, "mods");
    defer testing.allocator.free(mods_root);
    const src_dir = try io_mod.dirRealpathAlloc(testing.allocator, f.tmp.dir, "src");
    defer testing.allocator.free(src_dir);

    const server_body = try f.tmp.dir.readFileAlloc(testing.io, "server", testing.allocator, .limited(64 * 1024));
    defer testing.allocator.free(server_body);
    const slow_exit_body = try testing.allocator.print("#!/bin/sh\ntrap '' TERM\n{s}\nsleep 0.35\n", .{server_body});
    defer testing.allocator.free(slow_exit_body);
    try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "src/srv", .data = slow_exit_body, .flags = .{ .permissions = .executable_file } });
    try f.tmp.dir.writeFile(testing.io, .{
        .sub_path = "src/mod.json",
        .data = "{\"name\":\"alpha\",\"version\":\"1.0.0\",\"mcp\":{\"s1\":{\"command\":\"srv\"}}}",
    });
    try testing.expectEqual(mods.Outcome.ok, try mods.add(testing.allocator, mods_root, "alpha", src_dir));

    var pins_v1 = try mods.loadModPins(testing.allocator, mods_root);
    defer pins_v1.deinit(testing.allocator);
    const v1_token = pins_v1.pins[0].token;
    const v1_path = try testing.allocator.dupe(u8, pins_v1.pins[0].path);
    defer testing.allocator.free(v1_path);
    const v1_srv = try std.Io.Dir.path.join(testing.allocator, &.{ v1_path, "srv" });
    defer testing.allocator.free(v1_srv);

    const cfgs_v1 = [_]mcp_contract.McpServerConfig{
        .{ .name = "s1", .source = .mod, .scope = .profile, .mod_name = "alpha", .command = v1_srv, .cwd = v1_path },
    };
    var opts = f.options();
    opts.mod_pins = &pins_v1;
    opts.mods_root = mods_root;
    var r: Runtime = undefined;
    try r.start(testing.allocator, testing.io, &cfgs_v1, &f.inherited, opts);
    defer r.deinit();

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqual(@as(usize, 1), (try r.tools(arena.allocator(), "s1", null)).tools.len);

    try f.tmp.dir.writeFile(testing.io, .{
        .sub_path = "src/mod.json",
        .data = "{\"name\":\"alpha\",\"version\":\"2.0.0\",\"mcp\":{\"s1\":{\"command\":\"srv\"}}}",
    });
    try testing.expectEqual(mods.Outcome.ok, try mods.update(testing.allocator, mods_root, "alpha", src_dir));

    var pins_v2 = try mods.loadModPins(testing.allocator, mods_root);
    defer pins_v2.deinit(testing.allocator);
    const v2_path = try testing.allocator.dupe(u8, pins_v2.pins[0].path);
    defer testing.allocator.free(v2_path);
    const v2_srv = try std.Io.Dir.path.join(testing.allocator, &.{ v2_path, "srv" });
    defer testing.allocator.free(v2_srv);
    const cfgs_v2 = [_]mcp_contract.McpServerConfig{
        .{ .name = "s1", .source = .mod, .scope = .profile, .mod_name = "alpha", .command = v2_srv, .cwd = v2_path },
    };

    _ = try r.reloadWithPins(&cfgs_v2, &f.inherited, &pins_v2, mods_root);

    {
        var mods_dir = try std.Io.Dir.cwd().openDir(testing.io, mods_root, .{});
        defer mods_dir.close(testing.io);
        var pins_dir = (try mods.pins.openPrivatePinsDirIfPresent(mods_dir, testing.io)).?;
        defer pins_dir.close(testing.io);
        var folder_buf: [mods.manifest.max_name_bytes + 1 + mods.pins.token_hex_bytes]u8 = undefined;
        const folder_v1 = mods.pins.formatVersionFolder(&folder_buf, "alpha", &v1_token);
        switch (try mods.pins.tryAcquireExclusive(testing.io, pins_dir, folder_v1)) {
            .busy => {},
            .acquired => |lf| {
                var f_mut = lf;
                f_mut.unlock(testing.io);
                f_mut.close(testing.io);
                return error.TestUnexpectedResult;
            },
        }
    }

    var cleaned = false;
    for (0..40) |_| {
        std.Io.Dir.accessAbsolute(testing.io, v1_path, .{}) catch {
            cleaned = true;
            break;
        };
        try testing.io.sleep(.fromMilliseconds(50), .awake);
    }
    try testing.expect(cleaned);
}

test "HTTP mod server with same URL across versions does not pin old version across reload" {
    if (comptime build_options.libfx) return;
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    try f.tmp.dir.createDirPath(testing.io, "mods");
    try f.tmp.dir.createDirPath(testing.io, "src");
    const mods_root = try io_mod.dirRealpathAlloc(testing.allocator, f.tmp.dir, "mods");
    defer testing.allocator.free(mods_root);
    const src_dir = try io_mod.dirRealpathAlloc(testing.allocator, f.tmp.dir, "src");
    defer testing.allocator.free(src_dir);

    try f.tmp.dir.writeFile(testing.io, .{
        .sub_path = "src/mod.json",
        .data = "{\"name\":\"alpha\",\"version\":\"1.0.0\",\"mcp\":{\"web\":{\"type\":\"http\",\"url\":\"https://127.0.0.1:1/mcp\"}}}",
    });
    try testing.expectEqual(mods.Outcome.ok, try mods.add(testing.allocator, mods_root, "alpha", src_dir));

    var pins_v1 = try mods.loadModPins(testing.allocator, mods_root);
    defer pins_v1.deinit(testing.allocator);
    const v1_path = try testing.allocator.dupe(u8, pins_v1.pins[0].path);
    defer testing.allocator.free(v1_path);

    const cfgs_http = [_]mcp_contract.McpServerConfig{
        .{ .name = "web", .source = .mod, .scope = .profile, .mod_name = "alpha", .transport = .http, .url = "https://127.0.0.1:1/mcp" },
    };
    var opts = f.options();
    opts.mod_pins = &pins_v1;
    opts.mods_root = mods_root;
    var r: Runtime = undefined;
    try r.start(testing.allocator, testing.io, &cfgs_http, &f.inherited, opts);
    defer r.deinit();

    try f.tmp.dir.writeFile(testing.io, .{
        .sub_path = "src/mod.json",
        .data = "{\"name\":\"alpha\",\"version\":\"2.0.0\",\"mcp\":{\"web\":{\"type\":\"http\",\"url\":\"https://127.0.0.1:1/mcp\"}}}",
    });
    try testing.expectEqual(mods.Outcome.ok, try mods.update(testing.allocator, mods_root, "alpha", src_dir));

    var pins_v2 = try mods.loadModPins(testing.allocator, mods_root);
    defer pins_v2.deinit(testing.allocator);
    _ = try r.reloadWithPins(&cfgs_http, &f.inherited, &pins_v2, mods_root);

    var cleaned = false;
    for (0..40) |_| {
        std.Io.Dir.accessAbsolute(testing.io, v1_path, .{}) catch {
            cleaned = true;
            break;
        };
        try testing.io.sleep(.fromMilliseconds(50), .awake);
    }
    try testing.expect(cleaned);
}

test "reload releases old pin and runs store cleanup detached without waiting on store lock" {
    if (comptime build_options.libfx) return;
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    try f.tmp.dir.createDirPath(testing.io, "mods");
    try f.tmp.dir.createDirPath(testing.io, "src");
    const mods_root = try io_mod.dirRealpathAlloc(testing.allocator, f.tmp.dir, "mods");
    defer testing.allocator.free(mods_root);
    const src_dir = try io_mod.dirRealpathAlloc(testing.allocator, f.tmp.dir, "src");
    defer testing.allocator.free(src_dir);

    const server_body = try f.tmp.dir.readFileAlloc(testing.io, "server", testing.allocator, .limited(64 * 1024));
    defer testing.allocator.free(server_body);
    try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "src/srv", .data = server_body, .flags = .{ .permissions = .executable_file } });
    try f.tmp.dir.writeFile(testing.io, .{
        .sub_path = "src/mod.json",
        .data = "{\"name\":\"alpha\",\"version\":\"1.0.0\",\"mcp\":{\"s1\":{\"command\":\"srv\"}}}",
    });
    try testing.expectEqual(mods.Outcome.ok, try mods.add(testing.allocator, mods_root, "alpha", src_dir));

    var pins_v1 = try mods.loadModPins(testing.allocator, mods_root);
    defer pins_v1.deinit(testing.allocator);
    const v1_token = pins_v1.pins[0].token;
    const v1_path = try testing.allocator.dupe(u8, pins_v1.pins[0].path);
    defer testing.allocator.free(v1_path);
    const v1_srv = try std.Io.Dir.path.join(testing.allocator, &.{ v1_path, "srv" });
    defer testing.allocator.free(v1_srv);

    const cfgs_v1 = [_]mcp_contract.McpServerConfig{
        .{ .name = "s1", .source = .mod, .scope = .profile, .mod_name = "alpha", .command = v1_srv, .cwd = v1_path },
    };
    var opts = f.options();
    opts.mod_pins = &pins_v1;
    opts.mods_root = mods_root;
    var r: Runtime = undefined;
    try r.start(testing.allocator, testing.io, &cfgs_v1, &f.inherited, opts);
    defer r.deinit();

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqual(@as(usize, 1), (try r.tools(arena.allocator(), "s1", null)).tools.len);

    try f.tmp.dir.writeFile(testing.io, .{
        .sub_path = "src/mod.json",
        .data = "{\"name\":\"alpha\",\"version\":\"2.0.0\",\"mcp\":{\"s1\":{\"command\":\"srv\"}}}",
    });
    try testing.expectEqual(mods.Outcome.ok, try mods.update(testing.allocator, mods_root, "alpha", src_dir));

    const ops = mods.realOps();
    var store_lock = switch (try ops.acquire_lock(ops.ctx, ops.io, mods_root, "alpha", ops.lock_deadline_ms)) {
        .acquired => |lock| lock,
        .busy => return error.TestUnexpectedResult,
    };
    var store_lock_held = true;
    defer if (store_lock_held) store_lock.release(ops.io);

    var pins_v2 = try mods.loadModPins(testing.allocator, mods_root);
    defer pins_v2.deinit(testing.allocator);
    const v2_path = try testing.allocator.dupe(u8, pins_v2.pins[0].path);
    defer testing.allocator.free(v2_path);
    const v2_srv = try std.Io.Dir.path.join(testing.allocator, &.{ v2_path, "srv" });
    defer testing.allocator.free(v2_srv);
    const cfgs_v2 = [_]mcp_contract.McpServerConfig{
        .{ .name = "s1", .source = .mod, .scope = .profile, .mod_name = "alpha", .command = v2_srv, .cwd = v2_path },
    };

    const reload_started = io_mod.milliTimestamp();
    _ = try r.reloadWithPins(&cfgs_v2, &f.inherited, &pins_v2, mods_root);

    var mods_dir = try std.Io.Dir.cwd().openDir(testing.io, mods_root, .{});
    defer mods_dir.close(testing.io);
    var pins_dir = (try mods.pins.openPrivatePinsDirIfPresent(mods_dir, testing.io)).?;
    defer pins_dir.close(testing.io);
    var folder_buf: [mods.manifest.max_name_bytes + 1 + mods.pins.token_hex_bytes]u8 = undefined;
    const folder_v1 = mods.pins.formatVersionFolder(&folder_buf, "alpha", &v1_token);

    var pin_free = false;
    for (0..40) |_| {
        switch (try mods.pins.tryAcquireExclusive(testing.io, pins_dir, folder_v1)) {
            .acquired => |lf| {
                var f_mut = lf;
                f_mut.unlock(testing.io);
                f_mut.close(testing.io);
                pin_free = true;
                break;
            },
            .busy => try testing.io.sleep(.fromMilliseconds(25), .awake),
        }
    }
    try testing.expect(pin_free);

    _ = try r.statuses(arena.allocator());
    const elapsed_ms = io_mod.milliTimestamp() - reload_started;
    try testing.expect(elapsed_ms < @as(i64, @intCast(ops.lock_deadline_ms)));

    try std.Io.Dir.accessAbsolute(testing.io, v1_path, .{});

    store_lock_held = false;
    store_lock.release(ops.io);
    var cleaned = false;
    for (0..40) |_| {
        std.Io.Dir.accessAbsolute(testing.io, v1_path, .{}) catch {
            cleaned = true;
            break;
        };
        try testing.io.sleep(.fromMilliseconds(50), .awake);
    }
    try testing.expect(cleaned);
}
