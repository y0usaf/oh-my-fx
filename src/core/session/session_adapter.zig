const std = @import("std");
const collections = @import("../shared/collections.zig");
const testing_allocator = @import("../shared/testing_allocator.zig");
const builtin = @import("builtin");
const sm = @import("session_manager");
pub const LogCursor = sm.Cursor;
pub const validSessionId = sm.validId;
const debug_trace = @import("../shared/debug_trace.zig");
const write_test_controls = @import("write_test_controls.zig");
const io_mod = @import("../shared/io.zig");
const types = @import("../shared/types.zig");
const recovery_rules = @import("../recovery/recovery.zig");
const agent_frame = @import("../shared/agent_frame.zig");
const image_attachments = @import("../images/image_attachments.zig");
const image_data = @import("../images/image_data.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const session_event = @import("session_event.zig");
const result_store = @import("result_store.zig");
const session_log = @import("session_log.zig");
const session_codec = @import("session_codec.zig");
const session_layout = @import("session_layout.zig");
const session_child_store = @import("session_child_store.zig");
const session_display_metadata = @import("session_display_metadata.zig");
const session_store = @import("session_store.zig");
const session_summary_codec = @import("session_summary_codec.zig");
const v1_conversion = @import("v1_conversion.zig");
const session_catalog_cache = @import("session_catalog_cache.zig");
const child_state = @import("../subagent/child_state.zig");
const subagent_domain = @import("../subagent/domain.zig");
const artifact_digest = @import("artifact_digest.zig");
const session_permission_state = @import("../permissions/session_permission_state.zig");
const model_provider = @import("../config/model_provider.zig");
const text_utils = @import("../shared/text_utils.zig");
const history_range = @import("../shared/history_range.zig");
const json_decode = @import("../shared/json_decode.zig");
const continuation_rule = @import("../continuation/continuation.zig");
const runtime_profile = @import("../hosts/runtime_profile.zig");

const durable_sessions_enabled = runtime_profile.host.durable_sessions;

const Allocator = std.mem.Allocator;
const Event = session_event.ConversationEvent;

const PieceIdentity = struct {
    kind: std.meta.Tag(Event),
    call_id: ?[]u8 = null,
};
const PieceKind = std.meta.Tag(Event);

pub const files_dir_name = profile_paths.session_files_dir_name;
pub const terminal_dir_name = profile_paths.terminal_dir_name;
fn openHome(home: []const u8) !io_mod.VerifiedDir {
    return .{ .dir = try std.Io.Dir.openDirAbsolute(io_mod.getIo(), home, .{ .iterate = true, .follow_symlinks = false }) };
}

const max_inline_piece_bytes: usize = 256 * 1024;
pub const max_child_data_bytes = sm.max_child_data_bytes;
const max_workspace_capture_bytes = max_inline_piece_bytes;
var capture_turns: std.atomic.Value(u64) = .init(1);
const replay_page_lines: usize = 256;

pub const Host = sm.Host;
pub const ChildOutcome = sm.Outcome;

pub const Child = struct {
    id: []u8,
    work_id: []u8,
    open: bool,
    outcome: ?ChildOutcome,
    spawn_data: ?[]u8,
    finish_data: ?[]u8,
    seq: u64,
};

pub fn freeChildren(alloc: Allocator, children: []Child) void {
    for (children) |child| freeChild(alloc, child);
    alloc.free(children);
}

fn freeChild(alloc: Allocator, child: Child) void {
    alloc.free(child.id);
    alloc.free(child.work_id);
    if (child.spawn_data) |data| alloc.free(data);
    if (child.finish_data) |data| alloc.free(data);
}

pub const ReportLine = union(enum) {
    spawned: struct { child: []const u8, work_id: []const u8, data: ?[]const u8 },
    finished: struct { child: []const u8, work_id: []const u8, outcome: ChildOutcome, data: ?[]const u8 },
    taken: struct { child: []const u8, work_id: []const u8 },
};

pub const ChildLine = union(enum) {
    spawned: struct { child: []const u8, work_id: []const u8, data: ?[]const u8 = null },
    finished: struct { child: []const u8, work_id: []const u8, outcome: ChildOutcome, data: ?[]const u8 = null },
};

fn traceWiring(comptime action: []const u8, session_id: []const u8, comptime detail: []const u8, pid: i64) void {
    debug_trace.logf("wiring", "action=" ++ action ++ " session={s}" ++ detail ++ " pid={d}", .{ session_id, pid });
}

fn processId() i64 {
    if (comptime builtin.target.os.tag == .wasi) return 0;
    return std.c.getpid();
}

pub const Store = struct {
    manager: *sm.Manager,
    home: []u8,
    pid: i64,
    problem: v1_conversion.Problem = .{},
    notice: ?Notice = null,

    pub const Notice = struct {
        context: ?*anyopaque,
        emit: *const fn (context: ?*anyopaque, text: []const u8) void,
    };

    pub fn conversionProblem(store: *const Store) ?[]const u8 {
        return if (store.problem.len == 0) null else store.problem.text();
    }

    pub fn open(alloc: Allocator, home: []const u8) !Store {
        const owned_home = io_mod.realpathAlloc(alloc, home) catch |err| blk: {
            debug_trace.logf("session", "event=sessions_v2_home_unresolved err={s} using=given", .{@errorName(err)});
            break :blk try alloc.dupe(u8, home);
        };
        errdefer alloc.free(owned_home);
        try checkSessionsPath(owned_home);
        const root = try profile_paths.rootPath(alloc, home, &.{ profile_paths.sessions_dir_name, session_layout.sessions_v2_dir });
        defer alloc.free(root);
        const manager = try sm.Manager.init(alloc, io_mod.getIo(), .{
            .root = root,
            .diagnostics = .{ .context = null, .emit = traceDiagnostic },
        });
        const pid = processId();
        traceWiring("StoreOpen", "-", "", pid);
        return .{ .manager = manager, .home = owned_home, .pid = pid };
    }

    fn checkSessionsPath(home: []const u8) !void {
        var parent = openHome(profile_paths.rootParent(home)) catch |err| switch (err) {
            error.FileNotFound => return,
            else => return err,
        };
        defer parent.close();
        for ([_][]const u8{ profile_paths.rootName(), profile_paths.sessions_dir_name, session_layout.sessions_v2_dir }) |name| {
            const next = (io_mod.openRealDirIfPresent(&parent, name) catch |err| switch (err) {
                error.DurablePathUnsafe => return error.SessionPathUnsafe,
                else => return err,
            }) orelse return;
            parent.close();
            parent = next;
        }
    }

    pub fn openFromEnv(alloc: Allocator) !Store {
        return open(alloc, io_mod.homeDir() orelse return error.HomeNotSet);
    }

    pub fn deinit(store: *Store, alloc: Allocator) void {
        traceWiring("StoreClose", "-", "", store.pid);
        store.manager.deinit();
        alloc.free(store.home);
        store.* = undefined;
    }

    fn openProfileFolder(store: *Store, name: []const u8) !?io_mod.VerifiedDir {
        var home = try openHome(profile_paths.rootParent(store.home));
        defer home.close();
        _ = home.dir.statFile(io_mod.getIo(), profile_paths.rootName(), .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return err,
        };
        var fx = try io_mod.openOrCreateVerifiedPrivateDir(&home, profile_paths.rootName());
        defer fx.close();
        return io_mod.openVerifiedPrivateDirIfPresent(&fx, name);
    }

    fn makeProfileFolder(store: *Store, name: []const u8) !io_mod.VerifiedDir {
        var home = try openHome(profile_paths.rootParent(store.home));
        defer home.close();
        var fx = try io_mod.openOrCreateVerifiedPrivateDir(&home, profile_paths.rootName());
        defer fx.close();
        return io_mod.openOrCreateVerifiedPrivateDir(&fx, name);
    }

    const outside_folders = [_][]const u8{ terminal_dir_name, files_dir_name };

    fn removeFiles(store: *Store, id: []const u8, why: []const u8) void {
        for (outside_folders) |root_name| {
            var root = (store.openProfileFolder(root_name) catch |err| {
                debug_trace.logf("session", "event=sessions_v2_files_kept session={s} root={s} why={s} err={s}", .{ id, root_name, why, @errorName(err) });
                continue;
            }) orelse continue;
            defer root.close();
            if (root.dir.statFile(io_mod.getIo(), id, .{ .follow_symlinks = false })) |_| {} else |_| continue;
            root.dir.deleteTree(io_mod.getIo(), id) catch |err| {
                debug_trace.logf("session", "event=sessions_v2_files_kept session={s} root={s} why={s} err={s}", .{ id, root_name, why, @errorName(err) });
                continue;
            };
            debug_trace.logf("session", "event=sessions_v2_files_removed session={s} root={s} why={s}", .{ id, root_name, why });
        }
    }

    fn copyFiles(store: *Store, from: []const u8, to: []const u8) bool {
        var complete = true;
        for (outside_folders) |root_name| {
            var root = (store.openProfileFolder(root_name) catch |err| {
                complete = copyFailed(from, err);
                continue;
            }) orelse continue;
            defer root.close();
            var source = (io_mod.openVerifiedPrivateDirIfPresent(&root, from) catch |err| {
                complete = copyFailed(from, err);
                continue;
            }) orelse continue;
            defer source.close();
            var target = io_mod.openOrCreateVerifiedPrivateDir(&root, to) catch |err| {
                complete = copyFailed(from, err);
                continue;
            };
            defer target.close();
            if (!copyTree(io_mod.openVerifiedPrivateDirIfPresent, &source, &target, 0)) complete = false;
        }
        return complete;
    }

    fn sweepFiles(store: *Store, alloc: Allocator, report: *Doctor, now_ms: i64, orphans: OrphanSweep) !void {
        for (outside_folders) |root_name| try store.sweepRoot(alloc, root_name, report, now_ms, orphans);
    }

    fn sweepRoot(store: *Store, alloc: Allocator, root_name: []const u8, report: *Doctor, now_ms: i64, orphans: OrphanSweep) !void {
        var files = try store.openProfileFolder(root_name) orelse return;
        defer files.close();
        var it = files.dir.iterate();
        while (try it.next(io_mod.getIo())) |entry| {
            if (entry.kind != .directory) continue;
            session_layout.validateSessionId(entry.name) catch continue;
            var probe = store.manager.read(alloc, entry.name, .start, .forward, 1) catch |err| switch (err) {
                error.NotFound => null,
                else => continue,
            };
            if (probe) |*page| {
                page.deinit();
                continue;
            }
            const stat = files.dir.statFile(io_mod.getIo(), entry.name, .{ .follow_symlinks = false }) catch {
                report.kept += 1;
                continue;
            };
            const changed_ms: i64 = @intCast(@divFloor(stat.mtime.toNanoseconds(), std.time.ns_per_ms));
            if (now_ms - changed_ms < orphan_min_age_ms) {
                debug_trace.logf("session", "event=sessions_v2_orphan_files_young session={s} root={s}", .{ entry.name, root_name });
                continue;
            }
            if (orphans == .count) {
                report.removable += 1;
                continue;
            }
            files.dir.deleteTree(io_mod.getIo(), entry.name) catch |err| {
                debug_trace.logf("session", "event=sessions_v2_files_kept session={s} root={s} why=orphan err={s}", .{ entry.name, root_name, @errorName(err) });
                report.kept += 1;
                continue;
            };
            debug_trace.logf("session", "event=sessions_v2_files_removed session={s} root={s} why=orphan", .{ entry.name, root_name });
            report.removed += 1;
        }
    }

    pub fn childTitle(store: *Store, alloc: Allocator, child_id: []const u8) !?[]u8 {
        var peeked = try store.manager.peek(alloc, child_id);
        defer peeked.deinit(alloc);
        const raw = peeked.state.title orelse return null;
        var scratch = std.heap.ArenaAllocator.init(alloc);
        defer scratch.deinit();
        return try alloc.dupe(u8, try decodeSavedText(scratch.allocator(), raw));
    }

    pub fn sessionIds(store: *Store, arena: Allocator) ?[]const []const u8 {
        var ids: std.ArrayList([]const u8) = .empty;
        var cursor: ?sm.ListCursor = null;
        while (true) {
            var page = store.manager.list(arena, .all, cursor, 512) catch return null;
            defer page.deinit();
            for (page.items) |item| {
                const id = arena.dupe(u8, item.id) catch return null;
                ids.append(arena, id) catch return null;
            }
            cursor = page.next orelse break;
        }
        var level_start: usize = 0;
        var depth: usize = 0;
        while (level_start < ids.items.len and depth <= 8) : (depth += 1) {
            const level_end = ids.items.len;
            for (level_start..level_end) |index| {
                var peeked = store.manager.peek(arena, ids.items[index]) catch |err| switch (err) {
                    error.NotFound => continue,
                    else => return null,
                };
                defer peeked.deinit(arena);
                for (peeked.state.children.items) |child| {
                    const id = arena.dupe(u8, child.id) catch return null;
                    ids.append(arena, id) catch return null;
                }
            }
            level_start = level_end;
        }
        return ids.items;
    }

    pub fn sessionBusy(store: *Store, id: []const u8) bool {
        return store.manager.isBusy(id) catch true;
    }

    pub fn childHistory(store: *Store, alloc: Allocator, child_id: []const u8) ![]types.HistoryTurn {
        var history: std.ArrayList(types.HistoryTurn) = .empty;
        errdefer {
            for (history.items) |turn| types.freeHistoryTurn(alloc, turn);
            history.deinit(alloc);
        }
        const Sink = struct {
            alloc: Allocator,
            history: *std.ArrayList(types.HistoryTurn),

            fn turn(sink: *@This(), value: types.HistoryTurn, _: ?u64) !void {
                errdefer types.freeHistoryTurn(sink.alloc, value);
                try sink.history.append(sink.alloc, value);
            }

            fn summary(_: *@This(), _: []const u8) !void {}
        };
        var sink: Sink = .{ .alloc = alloc, .history = &history };
        try replay(.{ .store = store, .id = child_id }, alloc, alloc, .start, null, ReplaySink.init(&sink));
        return history.toOwnedSlice(alloc);
    }

    pub fn childTurnYielded(store: *Store, alloc: Allocator, child_id: []const u8) !bool {
        var scan: YieldScan = .{};
        var from: sm.From = .end;
        while (true) {
            var page = store.manager.read(alloc, child_id, from, .backward, replay_page_lines) catch |err| switch (err) {
                error.NotFound => return false,
                else => return err,
            };
            defer page.deinit();
            for (page.entries) |entry| {
                const body = entry.body orelse continue;
                switch (body) {
                    .turn_started => return scan.yielded(),
                    .item => |piece| {
                        scan.item(piece.type);
                        if (scan.done()) return scan.yielded();
                    },
                    else => {},
                }
            }
            from = .{ .at = page.next orelse break };
        }
        return scan.yielded();
    }

    pub fn childPreferences(store: *Store, alloc: Allocator, child_id: []const u8) !session_codec.DurableSessionPreferences {
        var from: sm.From = .end;
        while (true) {
            var page = try store.manager.read(alloc, child_id, from, .backward, replay_page_lines);
            defer page.deinit();
            for (page.entries) |entry| {
                const body = entry.body orelse continue;
                if (body == .set and body.set.key == .prefs) return decodePreferences(alloc, body.set.value);
            }
            from = .{ .at = page.next orelse return error.InvalidSessionFormat };
        }
    }
};

fn traceDiagnostic(_: ?*anyopaque, event: sm.Diagnostic) void {
    debug_trace.logf("session", "event=sessions_v2_diagnostic kind={s} session={s} count={d} offset={d}", .{
        @tagName(event.kind), event.session_id, event.count, event.offset,
    });
}

pub const CommandError = error{
    SessionNotFound,
    InvalidSessionId,
    SessionBusy,
    InvalidSessionFormat,
    UnsupportedSessionSchema,
    SessionRecoveryBoundaryInvalid,
    SessionRecoveryNotNeeded,
    SessionStoreUnavailable,
    DurablePathUnsafe,
    HomeNotSet,
    OutOfMemory,
};

pub fn sessionIdFromProfileFolder(alloc: Allocator, home: ?[]const u8, folder: []const u8) error{ NotSessionFolder, OutOfMemory }![]u8 {
    const profile = home orelse return error.NotSessionFolder;
    const sessions_v2 = try profile_paths.rootPath(alloc, profile, &.{ profile_paths.sessions_dir_name, session_layout.sessions_v2_dir });
    defer alloc.free(sessions_v2);
    return session_layout.sessionIdFromFolder(alloc, sessions_v2, folder);
}

pub fn commandError(err: anyerror) CommandError {
    return switch (err) {
        error.SessionNotFound, error.NotFound, error.ChildSession => error.SessionNotFound,
        error.InvalidArgument, error.InvalidSessionId => error.InvalidSessionId,
        error.Busy, error.SessionBusy => error.SessionBusy,
        error.UnsupportedVersion => error.UnsupportedSessionSchema,
        error.Corrupt => error.InvalidSessionFormat,
        error.InvalidForkPoint => error.SessionRecoveryBoundaryInvalid,
        error.SessionRecoveryNotNeeded => error.SessionRecoveryNotNeeded,
        error.SessionRecoveryBoundaryInvalid, error.SessionRecoveryRequiresCurrentSchema => error.SessionRecoveryBoundaryInvalid,
        error.SessionRecoveryUnsupportedSchema => error.UnsupportedSessionSchema,
        error.DurablePathUnsafe, error.SessionPathUnsafe, error.PrivateStatePermissionsUnsupported => error.DurablePathUnsafe,
        error.HomeNotSet => error.HomeNotSet,
        error.OutOfMemory => error.OutOfMemory,
        error.Io, error.NoSpaceLeft, error.AccessDenied, error.ReadOnlyFileSystem, error.FileTooBig => blk: {
            debug_trace.logf("session", "event=sessions_v2_command_failed kind=store err={s}", .{@errorName(err)});
            break :blk error.SessionStoreUnavailable;
        },
        else => blk: {
            debug_trace.logf("session", "event=sessions_v2_command_failed kind=record err={s}", .{@errorName(err)});
            break :blk error.InvalidSessionFormat;
        },
    };
}

pub fn readSession(store: *Store, alloc: Allocator, id: []const u8) !Resumed {
    var peeked = store.manager.peek(alloc, id) catch |err| return switch (err) {
        error.NotFound, error.InvalidArgument => readV1Session(store, alloc, id),
        else => err,
    };
    defer peeked.deinit(alloc);
    if (peeked.role != .root) return error.SessionNotFound;
    return detailOf(store, alloc, id, peeked);
}

pub fn readChild(store: *Store, alloc: Allocator, id: []const u8) !Resumed {
    var peeked = store.manager.peek(alloc, id) catch |err| return switch (err) {
        error.NotFound, error.InvalidArgument => error.SessionNotFound,
        else => err,
    };
    defer peeked.deinit(alloc);
    if (peeked.role != .child) return error.SessionNotFound;
    return detailOf(store, alloc, id, peeked);
}

fn detailOf(store: *Store, alloc: Allocator, id: []const u8, peeked: sm.Peeked) !Resumed {
    var scratch = std.heap.ArenaAllocator.init(alloc);
    defer scratch.deinit();
    var restored = try settingsFrom(alloc, scratch.allocator(), peeked.state);
    defer restored.deinit(alloc);
    restored.history = try detailHistory(.{ .store = store, .id = id }, alloc);
    return resumedOf(alloc, &restored, id, peeked.workspace);
}

fn readV1Session(store: *Store, alloc: Allocator, id: []const u8) !Resumed {
    store.problem = .{};
    var detail = (v1_conversion.readDetail(alloc, store.home, id, &store.problem) catch |err| switch (err) {
        error.OutOfMemory,
        error.SessionNotFound,
        error.PrivateStatePermissionsUnsupported,
        error.DurablePathUnsafe,
        error.SessionPathUnsafe,
        => return err,
        else => return v1Unreadable(store, alloc, id, err),
    }) orelse return error.SessionNotFound;
    defer detail.summary.deinit(alloc);
    errdefer detail.state.deinit(alloc);
    const title = if (detail.summary.title) |value| try alloc.dupe(u8, value) else null;
    return .{ .state = detail.state, .title = title };
}

fn v1Unreadable(store: *Store, alloc: Allocator, id: []const u8, err: anyerror) error{ OutOfMemory, InvalidSessionFormat } {
    debug_trace.logf("session", "event=v1_detail_unreadable session={s} err={s}", .{ id, @errorName(err) });
    const stuck = (checkV1(store, alloc, id) catch |check_err| switch (check_err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => null,
    }) orelse {
        store.problem = .{};
        return error.InvalidSessionFormat;
    };
    defer {
        alloc.free(stuck.id);
        alloc.free(stuck.reason);
    }
    store.problem = .{};
    return store.problem.set("{s}", .{stuck.reason});
}

pub fn listPage(
    store: *Store,
    alloc: Allocator,
    workspace: ?[]const u8,
    continuation: ?session_store.ResumableSessionContinuation,
    limit: usize,
) !session_store.SessionListPage {
    var v1_roots = try readV1Roots(store, alloc);
    defer v1_roots.deinit(alloc);
    return listPageWithV1Roots(store, alloc, &v1_roots, workspace, continuation, limit);
}

pub const V1Roots = struct {
    catalog: session_catalog_cache.ActionableSessionCatalog,

    pub fn deinit(roots: *V1Roots, alloc: Allocator) void {
        roots.catalog.deinit(alloc);
    }
};

pub fn readV1Roots(store: *Store, alloc: Allocator) !V1Roots {
    const catalog = try v1_conversion.listRoots(alloc, store.home, null, null);
    session_summary_codec.sortSummariesNewestFirst(catalog.summaries.items);
    return .{ .catalog = catalog };
}

pub fn listPageWithV1Roots(
    store: *Store,
    alloc: Allocator,
    v1_roots: *const V1Roots,
    workspace: ?[]const u8,
    continuation: ?session_store.ResumableSessionContinuation,
    limit: usize,
) !session_store.SessionListPage {
    if (limit == 0 or limit > session_store.session_list_max_limit) return error.InvalidSessionListLimit;
    var candidates: std.ArrayList(session_store.SessionSummary) = .empty;
    defer {
        for (candidates.items) |*summary| summary.deinit(alloc);
        candidates.deinit(alloc);
    }
    try v2Window(store, alloc, workspace, continuation, limit + 1, &candidates);
    session_summary_codec.sortSummariesNewestFirst(candidates.items);
    const v2_count = candidates.items.len;

    var added: usize = 0;
    for (v1_roots.catalog.summaries.items) |summary| {
        if (workspace) |root| if (!std.mem.eql(u8, summary.workspace_root orelse continue, root)) continue;
        if (continuation) |position| if (!session_summary_codec.summaryFollowsContinuation(summary, position)) continue;
        if (countBefore(candidates.items[0..v2_count], summary) + added > limit) break;
        if (holdsV2(store, alloc, summary.id)) continue;
        try candidates.ensureUnusedCapacity(alloc, 1);
        candidates.appendAssumeCapacity(try session_summary_codec.cloneSessionSummary(alloc, summary));
        added += 1;
    }
    session_summary_codec.sortSummariesNewestFirst(candidates.items);
    var page = try session_summary_codec.sessionListPageFromSummaries(alloc, candidates.items, workspace, continuation, limit);
    if (workspace != null and continuation == null) {
        for (v1_roots.catalog.summaries.items) |summary| {
            if (summary.workspace_root == null) page.skipped_invalid += 1;
        }
    }
    return page;
}

fn v2Window(
    store: *Store,
    alloc: Allocator,
    workspace: ?[]const u8,
    continuation: ?session_store.ResumableSessionContinuation,
    want: usize,
    out: *std.ArrayList(session_store.SessionSummary),
) !void {
    var scratch = std.heap.ArenaAllocator.init(alloc);
    defer scratch.deinit();
    const filter: sm.Filter = if (workspace) |root| .{ .workspace = root } else .all;
    var cursor: ?sm.ListCursor = if (continuation) |position| .{ .updated_ms = std.math.cast(u64, position.updated_at_ms) orelse return } else null;
    var kept: usize = 0;
    var cut: ?u64 = null;
    while (true) {
        var page = try store.manager.list(alloc, filter, cursor, want);
        defer page.deinit();
        for (page.items) |item| {
            if (cut) |at| if (item.updated_ms != at) return;
            var summary = try summaryOf(alloc, scratch.allocator(), item);
            if (continuation) |position| if (!session_summary_codec.summaryFollowsContinuation(summary, position)) {
                summary.deinit(alloc);
                continue;
            };
            out.append(alloc, summary) catch |err| {
                summary.deinit(alloc);
                return err;
            };
            kept += 1;
            if (kept == want) cut = item.updated_ms;
        }
        cursor = page.next orelse return;
    }
}

fn countBefore(sorted: []const session_store.SessionSummary, summary: session_store.SessionSummary) usize {
    var count: usize = 0;
    while (count < sorted.len and session_summary_codec.summaryFollowsContinuation(summary, .{ .updated_at_ms = sorted[count].updated_at_ms, .id = sorted[count].id })) count += 1;
    return count;
}

const max_agent_depth = 4;

const live_scan_page = 4096;

pub fn listLive(store: *Store, alloc: Allocator, workspace: ?[]const u8) !session_store.LiveSessionList {
    var list: session_store.LiveSessionList = .{ .arena = .init(alloc), .sessions = &.{} };
    errdefer list.arena.deinit();
    const arena = list.arena.allocator();
    var sessions: std.ArrayList(session_store.LiveSession) = .empty;
    var scratch = std.heap.ArenaAllocator.init(alloc);
    defer scratch.deinit();
    const filter: sm.Filter = if (workspace) |root| .{ .workspace = root } else .all;
    var cursor: ?sm.ListCursor = null;
    while (true) {
        var page = try store.manager.list(alloc, filter, cursor, live_scan_page);
        defer page.deinit();
        for (page.items) |item| {
            if (item.role != .root) continue;
            const status = store.manager.lockStatus(item.id) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {
                    debug_trace.logf("session", "event=live_probe_failed session={s} err={s}", .{ item.id, @errorName(err) });
                    continue;
                },
            };
            const pid = switch (status) {
                .free => continue,
                .busy => |owner| owner,
            };
            _ = scratch.reset(.retain_capacity);
            try sessions.append(arena, try liveSession(store, arena, scratch.allocator(), item, pid));
        }
        cursor = page.next orelse break;
    }
    list.sessions = sessions.items;
    return list;
}

fn liveSession(store: *Store, arena: Allocator, scratch: Allocator, item: sm.Summary, pid: ?i64) !session_store.LiveSession {
    const summary = try summaryOf(arena, scratch, item);
    const peeked = store.manager.peek(scratch, item.id) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            debug_trace.logf("session", "event=live_peek_failed session={s} err={s}", .{ item.id, @errorName(err) });
            return .{ .summary = summary, .saved_model = null, .state = .unknown, .agents = &.{}, .pid = pid };
        },
    };
    return .{
        .summary = summary,
        .saved_model = try savedModel(arena, peeked.state.prefs),
        .state = if (peeked.state.open_turn != null) .working else .idle,
        .agents = try liveAgents(store, arena, scratch, item.id, peeked.state.children.items, 1),
        .pid = pid,
    };
}

fn savedModel(arena: Allocator, prefs: ?[]const u8) Allocator.Error!?[]const u8 {
    const raw = prefs orelse return null;
    const Saved = struct { model: ?json_decode.Text = null };
    const saved = json_decode.parseFromSliceLeaky(Saved, arena, raw, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    return if (saved.model) |model| model.text else null;
}

fn decodeUsage(a: Allocator, raw: []const u8) !types.Usage {
    return json_decode.parseFromSliceLeaky(types.Usage, a, raw, .{ .ignore_unknown_fields = true });
}

fn decodeMapRef(a: Allocator, raw: []const u8) error{ OutOfMemory, InvalidSessionFormat }![]const u8 {
    const Value = struct { map: json_decode.Text };
    const value = json_decode.parseFromSliceLeaky(Value, a, raw, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidSessionFormat,
    };
    return value.map.text;
}

fn decodeBlobMap(a: Allocator, bytes: []const u8) error{ OutOfMemory, InvalidSessionFormat }!std.json.ArrayHashMap(json_decode.Text) {
    return json_decode.parseFromSliceLeaky(std.json.ArrayHashMap(json_decode.Text), a, bytes, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidSessionFormat,
    };
}

fn foldedChild(child: sm.Child) Child {
    return .{
        .id = child.id,
        .work_id = child.work_id,
        .open = child.open,
        .outcome = child.outcome,
        .spawn_data = child.spawn_data,
        .finish_data = child.finish_data,
        .seq = child.seq,
    };
}

fn newestNamed(scratch: Allocator, children: []const sm.Child, name: []const u8) Allocator.Error!?sm.Child {
    var best: ?sm.Child = null;
    for (children) |child| {
        const own = (try child_state.foldedName(scratch, foldedChild(child))) orelse continue;
        if (!std.mem.eql(u8, own, name)) continue;
        if (best == null or child.seq > best.?.seq) best = child;
    }
    return best;
}

fn newerOpenNamed(scratch: Allocator, children: []const sm.Child, name: []const u8, seq: u64) Allocator.Error!bool {
    for (children) |child| {
        if (child.seq <= seq) continue;
        const entry = foldedChild(child);
        if (child_state.foldedClosed(entry)) continue;
        const own = (try child_state.foldedName(scratch, entry)) orelse continue;
        if (std.mem.eql(u8, own, name)) return true;
    }
    return false;
}

fn liveAgents(store: *Store, arena: Allocator, scratch: Allocator, parent: []const u8, children: []const sm.Child, depth: usize) ![]const session_store.LiveAgent {
    var agents: std.ArrayList(session_store.LiveAgent) = .empty;
    for (children) |child| {
        const entry = foldedChild(child);
        if (child_state.foldedClosed(entry)) continue;
        const name = (try child_state.foldedName(scratch, entry)) orelse continue;
        if (try newerOpenNamed(scratch, children, name, child.seq)) continue;
        const address = try std.mem.concat(arena, u8, &.{ parent, "/", name });
        var nested: []const session_store.LiveAgent = &.{};
        if (depth < max_agent_depth) {
            if (store.manager.peek(scratch, child.id)) |peeked| {
                nested = try liveAgents(store, arena, scratch, address, peeked.state.children.items, depth + 1);
            } else |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => debug_trace.logf("session", "event=live_agent_peek_failed session={s} err={s}", .{ child.id, @errorName(err) }),
            }
        }
        try agents.append(arena, .{
            .name = try arena.dupe(u8, name),
            .address = address,
            .id = try arena.dupe(u8, child.id),
            .state = if (child.open) .working else .idle,
            .agents = nested,
        });
    }
    return agents.items;
}

pub const AgentAddress = struct {
    root: []const u8,
    names_buffer: [max_agent_depth][]const u8 = undefined,
    depth: usize = 0,

    fn names(address: *const AgentAddress) []const []const u8 {
        return address.names_buffer[0..address.depth];
    }
};

pub const SessionTarget = union(enum) {
    session,
    agent: AgentAddress,
    invalid: AddressProblem,
};

pub const AddressProblem = union(enum) {
    bad_name: []const u8,
    too_deep,

    pub fn describe(problem: AddressProblem, writer: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
        switch (problem) {
            .bad_name => |name| if (name.len == 0)
                try writer.print("{f} has an empty agent name", .{text_utils.terminalSafe(text)})
            else
                try writer.print(
                    "{f} is not an agent name; agent names are lowercase letters, digits, \"_\", and \"-\", start with a letter or digit, and are at most {d} bytes",
                    .{ text_utils.terminalSafe(name), subagent_domain.max_agent_name_bytes },
                ),
            .too_deep => try writer.print("{f} goes more than {d} agents deep", .{ text_utils.terminalSafe(text), max_agent_depth }),
        }
    }
};

pub fn parseSessionTarget(text: []const u8) error{InvalidSessionId}!SessionTarget {
    const slash = std.mem.findScalar(u8, text, '/') orelse return .session;
    var address: AgentAddress = .{ .root = text[0..slash] };
    session_store.validateSessionId(address.root) catch return error.InvalidSessionId;
    var parts = std.mem.splitScalar(u8, text[slash + 1 ..], '/');
    while (parts.next()) |name| {
        if (address.depth == max_agent_depth) return .{ .invalid = .too_deep };
        if (!subagent_domain.validAgentName(name)) return .{ .invalid = .{ .bad_name = name } };
        address.names_buffer[address.depth] = name;
        address.depth += 1;
    }
    return .{ .agent = address };
}

const AgentLookup = union(enum) {
    found: []const u8,
    missing: struct { parent: []const u8, name: []const u8, names: []const []const u8 },
};

pub fn resolveAgent(store: *Store, arena: Allocator, address: AgentAddress) !AgentLookup {
    std.debug.assert(address.depth >= 1);
    var peeked = store.manager.peek(arena, address.root) catch |err| return switch (err) {
        error.NotFound, error.InvalidArgument => error.SessionNotFound,
        else => err,
    };
    if (peeked.role != .root) return error.SessionNotFound;
    var parent: []const u8 = address.root;
    for (address.names(), 0..) |name, index| {
        const children = peeked.state.children.items;
        const child = (try newestNamed(arena, children, name)) orelse
            return .{ .missing = .{ .parent = parent, .name = name, .names = try agentNames(arena, children) } };
        if (index + 1 == address.depth) return .{ .found = child.id };
        parent = try std.mem.concat(arena, u8, &.{ parent, "/", name });
        peeked = store.manager.peek(arena, child.id) catch |err| return switch (err) {
            error.NotFound, error.InvalidArgument => error.SessionNotFound,
            else => err,
        };
    }
    unreachable;
}

fn agentNames(arena: Allocator, children: []const sm.Child) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (children) |child| {
        const entry = foldedChild(child);
        if (child_state.foldedClosed(entry)) continue;
        const name = (try child_state.foldedName(arena, entry)) orelse continue;
        for (out.items) |known| {
            if (std.mem.eql(u8, known, name)) break;
        } else try out.append(arena, name);
    }
    return out.items;
}

test "a session target splits into its root and the names below it" {
    const address = (try parseSessionTarget("abc123/reviewer/helper-2")).agent;
    try std.testing.expectEqualStrings("abc123", address.root);
    try std.testing.expectEqual(@as(usize, 2), address.names().len);
    try std.testing.expectEqualStrings("reviewer", address.names()[0]);
    try std.testing.expectEqualStrings("helper-2", address.names()[1]);
    try std.testing.expectEqual(SessionTarget.session, try parseSessionTarget("abc123"));
    for ([_][2][]const u8{ .{ "abc123/Reviewer", "Reviewer" }, .{ "abc123/a b", "a b" }, .{ "abc123/reviewer/x.y", "x.y" }, .{ "abc123/", "" }, .{ "abc123//reviewer", "" } }) |case| {
        try std.testing.expectEqualStrings(case[1], (try parseSessionTarget(case[0])).invalid.bad_name);
    }
    try std.testing.expectEqual(AddressProblem.too_deep, (try parseSessionTarget("abc123/a/b/c/d/e")).invalid);
    for ([_][]const u8{ "/reviewer", "../x/reviewer", "a b/reviewer" }) |text| {
        try std.testing.expectError(error.InvalidSessionId, parseSessionTarget(text));
    }
    try std.testing.expectEqual(@as(usize, max_agent_depth), (try parseSessionTarget("abc123/a/b/c/d")).agent.depth);
}

test "an address problem names the part at fault and the rule" {
    for ([_][2][]const u8{
        .{ "abc123/Reviewer", "Reviewer is not an agent name; agent names are lowercase letters, digits, \"_\", and \"-\", start with a letter or digit, and are at most 64 bytes" },
        .{ "abc123/reviewer/\x1b]0;x\x07", "\\x1b]0;x\\x07 is not an agent name; agent names are lowercase letters, digits, \"_\", and \"-\", start with a letter or digit, and are at most 64 bytes" },
        .{ "abc123//reviewer", "abc123//reviewer has an empty agent name" },
        .{ "abc123/a/b/c/d/e", "abc123/a/b/c/d/e goes more than 4 agents deep" },
    }) |case| {
        var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer out.deinit();
        try (try parseSessionTarget(case[0])).invalid.describe(&out.writer, case[0]);
        try std.testing.expectEqualStrings(case[1], out.written());
    }
}

test "an agent address parses or is refused on fuzzed bytes" {
    try std.testing.fuzz({}, fuzzAgentAddress, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "abc123/reviewer",
            "abc123/lead/helper",
            "abc123",
            "abc123//x",
            "\xff/\x00",
        }) ++ @import("fuzz_corpus").session_address.*),
    });
}

test "every saved input of the session_address fuzz target starts with the length of the bytes it holds" {
    try @import("fuzz_seed").expectSavedSlices(@import("fuzz_corpus").session_address);
}

fn fuzzAgentAddress(_: void, smith: *std.testing.Smith) anyerror!void {
    var buffer: [512]u8 = undefined;
    const bytes = buffer[0..@intCast(smith.slice(&buffer))];
    const slash = std.mem.findScalar(u8, bytes, '/');
    const target = parseSessionTarget(bytes) catch {
        try std.testing.expect(slash != null);
        try std.testing.expectError(error.InvalidSessionId, session_store.validateSessionId(bytes[0..slash.?]));
        return;
    };
    const names = if (slash) |at| bytes[at + 1 ..] else {
        try std.testing.expectEqual(SessionTarget.session, target);
        return;
    };
    try session_store.validateSessionId(bytes[0..slash.?]);
    switch (target) {
        .session => return error.TestUnexpectedResult,
        .invalid => |problem| switch (problem) {
            .too_deep => try std.testing.expect(std.mem.count(u8, names, "/") >= max_agent_depth),
            .bad_name => |name| {
                try std.testing.expect(!subagent_domain.validAgentName(name));
                var parts = std.mem.splitScalar(u8, names, '/');
                while (parts.next()) |part| {
                    if (part.ptr == name.ptr and part.len == name.len) break;
                    try std.testing.expect(subagent_domain.validAgentName(part));
                } else return error.TestUnexpectedResult;
            },
        },
        .agent => |address| {
            try std.testing.expect(address.depth >= 1 and address.depth <= max_agent_depth);
            var joined: std.ArrayList(u8) = .empty;
            defer joined.deinit(std.testing.allocator);
            try joined.appendSlice(std.testing.allocator, address.root);
            for (address.names()) |name| {
                try std.testing.expect(subagent_domain.validAgentName(name));
                try joined.append(std.testing.allocator, '/');
                try joined.appendSlice(std.testing.allocator, name);
            }
            try std.testing.expectEqualStrings(bytes, joined.items);
        },
    }
}

pub const Recovered = struct {
    id: []u8,
    history_len: usize,
    files_complete: bool,
    permission_rules_dropped: bool = false,

    pub fn deinit(recovered: *Recovered, alloc: Allocator) void {
        alloc.free(recovered.id);
        recovered.* = undefined;
    }
};

pub fn recover(store: *Store, alloc: Allocator, id: []const u8) !Recovered {
    var scratch = std.heap.ArenaAllocator.init(alloc);
    defer scratch.deinit();
    const sa = scratch.allocator();
    var first = store.manager.read(sa, id, .start, .forward, 1) catch |err| return switch (err) {
        error.NotFound, error.InvalidArgument => salvageV1(store, alloc, id),
        else => err,
    };
    defer first.deinit();
    if (first.entries.len == 0) return error.SessionNotFound;
    const created = switch (first.entries[0].body orelse return error.InvalidSessionFormat) {
        .session_created => |value| value,
        else => return error.InvalidSessionFormat,
    };
    if (created.role != .root) return error.SessionNotFound;
    const copy = store.manager.openFork(.{ .source = id, .at = .last_good, .workspace = created.workspace, .host = .ask }) catch |err| return switch (err) {
        error.NotFound, error.ChildSession => error.SessionNotFound,
        else => err,
    };
    defer copy.release();
    var restored = try restoreFrom(.{ .store = store, .id = copy.id(), .handle = copy }, alloc, sa, try copy.state(sa), null);
    defer restored.deinit(alloc);
    const copy_id = try alloc.dupe(u8, copy.id());
    errdefer alloc.free(copy_id);
    copy.close() catch |err| debug_trace.logf("session", "event=sessions_v2_recovered_close_failed session={s} err={s}", .{ copy_id, @errorName(err) });
    return .{ .id = copy_id, .history_len = restored.history.len, .files_complete = store.copyFiles(id, copy_id) };
}

fn salvageV1(store: *Store, alloc: Allocator, id: []const u8) !Recovered {
    var conversion: Conversion = .{ .store = store, .alloc = alloc, .host = .ask, .started = io_mod.nanoTimestamp(), .notice = store.notice };
    defer conversion.deinit();
    return conversion.salvage(id);
}

pub const Forked = struct {
    id: []u8,
    workspace_root: []u8,
    history_len: usize,
    copied_agents: usize,
    files_complete: bool,

    pub fn deinit(forked: *Forked, alloc: Allocator) void {
        alloc.free(forked.id);
        alloc.free(forked.workspace_root);
        forked.* = undefined;
    }
};

pub fn forkSession(store: *Store, alloc: Allocator, id: []const u8) !Forked {
    var scratch = std.heap.ArenaAllocator.init(alloc);
    defer scratch.deinit();
    const sa = scratch.allocator();
    const peeked = try peekRootForFork(store, sa, id);
    const at: sm.ForkPoint = .{ .turn = latestForkTurn(peeked.state) };
    var state_at = try forkStateAt(store, id, at);
    defer state_at.deinit(store.manager.gpa);
    const workspace = try resolveSessionWorkspace(sa, peeked.workspace, peeked.state.workspace);
    const copies = try copyableChildren(sa, &state_at);
    const copy = try openForkCopy(store, id, at, workspace, copies);
    defer copy.release();
    try markForkTitle(sa, copy, peeked.state.title);
    var restored = try restoreFrom(.{ .store = store, .id = copy.id(), .handle = copy }, alloc, sa, try copy.state(sa), null);
    defer restored.deinit(alloc);
    return finishFork(store, alloc, id, copy, workspace, .{
        .history_len = restored.history.len,
        .copied_agents = copies.len,
    });
}

fn peekRootForFork(store: *Store, sa: Allocator, id: []const u8) !sm.Peeked {
    const peeked = store.manager.peek(sa, id) catch |err| return switch (err) {
        error.NotFound => error.SessionNotFound,
        else => err,
    };
    if (peeked.role != .root) return error.SessionNotFound;
    return peeked;
}

fn forkStateAt(store: *Store, id: []const u8, at: sm.ForkPoint) !sm.State {
    return store.manager.stateAt(id, at) catch |err| return switch (err) {
        error.NotFound, error.ChildSession => error.SessionNotFound,
        error.InvalidForkPoint => error.Corrupt,
        else => err,
    };
}

fn openForkCopy(store: *Store, source: []const u8, at: sm.ForkPoint, workspace: []const u8, children: []const sm.ChildCopy) !sm.Session {
    return store.manager.openFork(.{
        .source = source,
        .at = at,
        .workspace = workspace,
        .host = .ask,
        .children = children,
    }) catch |err| return switch (err) {
        error.NotFound, error.ChildSession => error.SessionNotFound,
        error.InvalidForkPoint => error.Corrupt,
        else => err,
    };
}

fn copyableChildren(sa: Allocator, state: *const sm.State) ![]sm.ChildCopy {
    var copies: std.ArrayList(sm.ChildCopy) = .empty;
    for (state.children.items) |child| {
        const entry = foldedChild(child);
        if (!child_state.copyableAtFork(entry)) continue;
        try copies.append(sa, try child_state.forkCopy(sa, entry));
    }
    return copies.toOwnedSlice(sa);
}

fn markForkTitle(sa: Allocator, copy: sm.Session, raw_title: ?[]const u8) !void {
    const title = (try decodeOptionalTitle(sa, raw_title)) orelse return;
    const encoded = try jsonString(sa, try forkTitle(sa, title));
    _ = try copy.append(&.{.{ .set = .{ .key = .title, .value = encoded } }});
}

fn finishFork(store: *Store, alloc: Allocator, source: []const u8, copy: sm.Session, workspace: []const u8, counts: struct { history_len: usize, copied_agents: usize }) !Forked {
    const copy_id = try alloc.dupe(u8, copy.id());
    errdefer alloc.free(copy_id);
    const owned_workspace = try alloc.dupe(u8, workspace);
    errdefer alloc.free(owned_workspace);
    const files_complete = store.copyFiles(source, copy_id);
    copy.close() catch |err| debug_trace.logf("session", "event=sessions_v2_fork_close_failed session={s} err={s}", .{ copy_id, @errorName(err) });
    return .{
        .id = copy_id,
        .workspace_root = owned_workspace,
        .history_len = counts.history_len,
        .copied_agents = counts.copied_agents,
        .files_complete = files_complete,
    };
}

fn latestForkTurn(state: sm.State) u64 {
    if (state.committed + state.interrupted == 0) return 0;
    if (state.open_turn) |open| return if (open > 0) open - 1 else 0;
    return state.last_turn;
}

fn resolveSessionWorkspace(arena: Allocator, line1_workspace: []const u8, state_workspace: ?[]const u8) ![]const u8 {
    const raw = state_workspace orelse return line1_workspace;
    const saved = decodeSavedText(arena, raw) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return line1_workspace,
    };
    if (saved.len == 0) return line1_workspace;
    return saved;
}

fn decodeSavedText(a: Allocator, raw: []const u8) ![]const u8 {
    return (try json_decode.parseFromSliceLeaky(json_decode.Text, a, raw, .{})).text;
}

fn decodeOptionalTitle(arena: Allocator, raw_title: ?[]const u8) error{OutOfMemory}!?[]const u8 {
    const raw = raw_title orelse return null;
    return decodeSavedText(arena, raw) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => null,
    };
}

pub const Doctor = struct {
    sessions: usize = 0,
    latest: ?[]u8 = null,
    checked: usize = 0,
    damaged: std.ArrayList([]u8) = .empty,
    unfinished: usize = 0,
    v1_incomplete: bool = false,
    removed: usize = 0,
    removable: usize = 0,
    kept: usize = 0,
    unconverted: usize = 0,
    keeps_left_out: usize = 0,
    stuck: std.ArrayList(Stuck) = .empty,
    kept_children: []KeptChild = &.{},

    pub const Stuck = struct {
        id: []u8,
        reason: []u8,
        recover: enum { without_rules, good_turns, nothing },
    };

    pub fn deinit(report: *Doctor, alloc: Allocator) void {
        if (report.latest) |id| alloc.free(id);
        for (report.damaged.items) |id| alloc.free(id);
        report.damaged.deinit(alloc);
        for (report.stuck.items) |stuck| {
            alloc.free(stuck.id);
            alloc.free(stuck.reason);
        }
        report.stuck.deinit(alloc);
        freeKeptChildren(alloc, report.kept_children);
        report.* = undefined;
    }
};

const orphan_min_age_ms: i64 = 24 * std.time.ms_per_hour;

pub const OrphanSweep = enum {
    count,
    remove,
};

pub fn doctor(store: *Store, alloc: Allocator, limit: usize, now_ms: i64, orphans: OrphanSweep) !Doctor {
    return doctorWith(store, alloc, .{ .limit = limit, .now_ms = now_ms, .orphans = orphans });
}

pub const DoctorOptions = struct {
    limit: usize,
    now_ms: i64,
    orphans: OrphanSweep,
    blobs: @FieldType(sm.VerifyOptions, "blobs") = .hash,
    stop: ?sm.Stop = null,
    progress: ?Progress = null,

    pub const Progress = struct {
        context: *anyopaque,
        report: *const fn (context: *anyopaque, done: usize, total: usize) void,
    };

    fn stopRequested(options: DoctorOptions) bool {
        return sm.Stop.now(options.stop);
    }

    fn tell(options: DoctorOptions, done: usize, total: usize) void {
        const progress = options.progress orelse return;
        progress.report(progress.context, done, total);
    }
};

pub fn doctorWith(store: *Store, alloc: Allocator, options: DoctorOptions) !Doctor {
    var report: Doctor = .{};
    errdefer report.deinit(alloc);
    var latest_ms: u64 = 0;
    var to_check: std.ArrayList([]u8) = .empty;
    defer {
        for (to_check.items) |id| alloc.free(id);
        to_check.deinit(alloc);
    }
    var cursor: ?sm.ListCursor = null;
    while (true) {
        var page = try store.manager.list(alloc, .all, cursor, list_page_size);
        defer page.deinit();
        for (page.items) |item| {
            if (item.role != .root) continue;
            report.sessions += 1;
            if (report.latest == null or item.updated_ms > latest_ms) {
                const id = try alloc.dupe(u8, item.id);
                if (report.latest) |old| alloc.free(old);
                report.latest = id;
                latest_ms = item.updated_ms;
            }
            if (to_check.items.len == options.limit) continue;
            try to_check.ensureUnusedCapacity(alloc, 1);
            to_check.appendAssumeCapacity(try alloc.dupe(u8, item.id));
        }
        cursor = page.next orelse break;
    }
    for (to_check.items, 0..) |id, done| {
        options.tell(done, to_check.items.len);
        if (options.stopRequested()) {
            report.unfinished += 1;
            continue;
        }
        const verified = store.manager.verifyWith(id, .{ .blobs = options.blobs, .stop = options.stop }) catch |err| switch (err) {
            error.NotFound => {
                report.checked += 1;
                continue;
            },
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                report.checked += 1;
                debug_trace.logf("session", "event=sessions_v2_doctor_unreadable session={s} err={s}", .{ id, @errorName(err) });
                try report.damaged.append(alloc, try alloc.dupe(u8, id));
                continue;
            },
        };
        const damaged = verified.damaged_at != null or verified.bad_snapshots > 0 or verified.bad_blobs > 0;
        if (damaged) try report.damaged.append(alloc, try alloc.dupe(u8, id));
        if (verified.stopped_at != null and !damaged) {
            debug_trace.logf("session", "event=sessions_v2_doctor_stopped session={s} at={d}", .{ id, verified.stopped_at.? });
            report.unfinished += 1;
        } else report.checked += 1;
    }
    options.tell(to_check.items.len, to_check.items.len);
    const limit = options.limit -| report.unfinished;
    try doctorV1(store, alloc, &report, limit, options.stop);
    var kept_complete = true;
    report.kept_children = try keptChildrenUntil(store, alloc, options.stop, &kept_complete);
    if (!kept_complete) report.v1_incomplete = true;
    for (report.kept_children) |child| report.keeps_left_out += @intFromBool(child.keeps);
    try store.sweepFiles(alloc, &report, options.now_ms, options.orphans);
    return report;
}

fn doctorV1(store: *Store, alloc: Allocator, report: *Doctor, limit: usize, stop: ?sm.Stop) !void {
    var complete = true;
    defer if (!complete) {
        report.v1_incomplete = true;
    };
    const roots = v1_conversion.rootIdsUntil(alloc, store.home, stop, &complete) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => {
            debug_trace.logf("session", "event=doctor_v1_unlisted err={s}", .{@errorName(err)});
            return;
        },
    };
    defer {
        for (roots) |root| root.deinit(alloc);
        alloc.free(roots);
    }
    for (roots) |root| {
        if (sm.Stop.now(stop)) {
            complete = false;
            break;
        }
        if (store.manager.peek(alloc, root.id)) |peeked_value| {
            var peeked = peeked_value;
            defer peeked.deinit(alloc);
            var scratch = std.heap.ArenaAllocator.init(alloc);
            defer scratch.deinit();
            const a = scratch.allocator();
            if (try parseV1Source(a, peeked.state.v1_source)) |source| {
                if (source.keeps()) report.keeps_left_out += 1;
            }
            for (peeked.state.children.items) |child| {
                const present = v1_conversion.hasFolder(store.home, child.id) catch |err| {
                    debug_trace.logf("session", "event=doctor_v1_child_unread session={s} err={s}", .{ child.id, @errorName(err) });
                    continue;
                };
                if (!present) continue;
                const child_state_value = store.manager.peek(a, child.id) catch |err| switch (err) {
                    error.OutOfMemory => return err,
                    else => {
                        debug_trace.logf("session", "event=doctor_v1_child_unread session={s} err={s}", .{ child.id, @errorName(err) });
                        continue;
                    },
                };
                if (try parseV1Source(a, child_state_value.state.v1_source)) |source| {
                    if (source.keeps()) report.keeps_left_out += 1;
                }
            }
            continue;
        } else |err| switch (err) {
            error.NotFound, error.InvalidArgument => {},
            error.OutOfMemory => return err,
            else => continue,
        }
        report.unconverted += 1;
        if (report.checked == limit) continue;
        report.checked += 1;
        try report.stuck.ensureUnusedCapacity(alloc, 1);
        if (root.unreadable) |why| {
            report.stuck.appendAssumeCapacity(try stuckRoot(alloc, root.id, why, .nothing));
            continue;
        }
        if (try checkV1(store, alloc, root.id)) |stuck| report.stuck.appendAssumeCapacity(stuck);
    }
}

fn stuckRoot(alloc: Allocator, id: []const u8, reason: []const u8, recover_kind: @FieldType(Doctor.Stuck, "recover")) !Doctor.Stuck {
    const owned_id = try alloc.dupe(u8, id);
    errdefer alloc.free(owned_id);
    return .{ .id = owned_id, .reason = try alloc.dupe(u8, reason), .recover = recover_kind };
}

fn checkV1(store: *Store, alloc: Allocator, root_id: []const u8) !?Doctor.Stuck {
    store.problem = .{};
    var v1 = try session_store.Store.initReadOnlyFromHome(alloc, store.home, "/");
    defer v1.deinit(alloc);
    var locks = v1_conversion.lockFamily(alloc, &v1, root_id, 0, &store.problem) catch |err| switch (err) {
        error.OutOfMemory => return err,
        error.SessionBusy, error.SessionNotFound => return null,
        error.InvalidSessionFormat => return try stuckRoot(alloc, root_id, store.problem.text(), .nothing),
        else => return try stuckRoot(alloc, root_id, if (store.problem.len > 0) store.problem.text() else @errorName(err), .nothing),
    };
    defer locks.release();
    for (locks.members.items) |*locked| {
        var member = v1_conversion.readMember(alloc, &v1, locked, &store.problem, .required) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => break,
        };
        member.deinit();
    } else return null;
    var reason: [v1_conversion.Problem.capacity]u8 = undefined;
    const why = if (store.problem.len > 0) store.problem.text() else "its folder can't be read";
    @memcpy(reason[0..why.len], why);
    const root = &locks.members.items[0];
    const recover_kind: @FieldType(Doctor.Stuck, "recover") = kind: {
        store.problem = .{};
        if (v1_conversion.readMember(alloc, &v1, root, &store.problem, .required)) |whole| {
            var read = whole;
            read.deinit();
            break :kind .nothing;
        } else |err| if (err == error.OutOfMemory) return err;
        store.problem = .{};
        if (v1_conversion.readMember(alloc, &v1, root, &store.problem, .drop_unreadable)) |whole| {
            var read = whole;
            read.deinit();
            break :kind .without_rules;
        } else |err| if (err == error.OutOfMemory) return err;
        store.problem = .{};
        if (v1_conversion.readSalvage(alloc, &v1, root, &store.problem)) |salvaged| {
            var read = salvaged;
            read.deinit();
            break :kind .good_turns;
        } else |err| if (err == error.OutOfMemory) return err;
        break :kind .nothing;
    };
    return try stuckRoot(alloc, root_id, reason[0..why.len], recover_kind);
}

pub const Seed = struct {
    preferences: session_codec.DurableSessionPreferences,
    language: types.ConversationLanguage,
    permission_state: session_permission_state.State,
    instructions: []const u8 = "",
};

pub const Target = union(enum) {
    id: []const u8,
    last,
    last_opened,
};

pub const Restored = struct {
    history: []types.HistoryTurn,
    language: types.ConversationLanguage,
    preferences: ?session_codec.DurableSessionPreferences = null,
    permission_state: ?session_permission_state.State = null,
    title: ?[]u8 = null,
    created_at_ms: i64,
    updated_at_ms: i64 = 0,

    pub fn deinit(restored: *Restored, alloc: Allocator) void {
        types.freeHistoryTurnSlice(alloc, restored.history);
        if (restored.title) |value| alloc.free(value);
        if (restored.preferences) |*value| value.deinit(alloc);
        if (restored.permission_state) |*value| value.deinit(alloc);
        restored.* = undefined;
    }
};

pub const Resumed = struct {
    state: session_codec.DurableSessionState,
    title: ?[]u8,

    pub fn deinit(resumed: *Resumed, alloc: Allocator) void {
        resumed.state.deinit(alloc);
        if (resumed.title) |value| alloc.free(value);
        resumed.* = undefined;
    }
};

const BlobHost = struct {
    alloc: Allocator,
    store: *Store,
    id: []u8,
    life: std.Io.Mutex = .init,
    session: ?sm.Session,
    mutex: std.Io.Mutex = .init,
    write_lock: std.Io.Mutex = .init,
    refs: usize = 1,
    pending: std.ArrayList(Hash) = .empty,
    moved: collections.StringArrayMap(Hash) = .empty,
    records: collections.StringArrayMap(Hash) = .empty,
    records_added: std.ArrayList(Hash) = .empty,
    records_generation: u64 = 0,
    records_written: u64 = 0,

    const Hash = session_child_store.Blobs.Hash;

    const vtable: session_child_store.Blobs.VTable = .{
        .put = put,
        .put_file = putFile,
        .put_record = putRecord,
        .record_names = recordNames,
        .resolve = resolve,
        .get = get,
        .path = path,
        .retain = retain,
        .release = release,
    };

    fn create(alloc: Allocator, store: *Store, handle: sm.Session) !*BlobHost {
        const host = try alloc.create(BlobHost);
        errdefer alloc.destroy(host);
        host.* = .{ .alloc = alloc, .store = store, .id = try alloc.dupe(u8, handle.id()), .session = handle };
        return host;
    }

    fn blobs(host: *BlobHost) session_child_store.Blobs {
        return .{ .ctx = host, .vtable = &vtable };
    }

    fn from(ctx: *anyopaque) *BlobHost {
        return @ptrCast(@alignCast(ctx));
    }

    fn detach(host: *BlobHost) void {
        const io = io_mod.getIo();
        host.life.lockUncancelable(io);
        host.session = null;
        host.life.unlock(io);
        host.mutex.lockUncancelable(io);
        defer host.mutex.unlock(io);
        if (host.pending.items.len > 0) debug_trace.logf("session", "event=sessions_v2_blobs_unlisted session={s} count={d}", .{ host.id, host.pending.items.len });
        if (host.records_generation != host.records_written) debug_trace.logf("session", "event=sessions_v2_records_unlisted session={s} count={d}", .{ host.id, host.records_added.items.len });
    }

    fn readLog(host: *BlobHost, sa: Allocator, from_cursor: sm.From, direction: sm.Direction, limit: usize) !sm.Page {
        const io = io_mod.getIo();
        host.life.lockUncancelable(io);
        defer host.life.unlock(io);
        if (host.session) |handle| return handle.read(sa, from_cursor, direction, limit);
        return host.store.manager.read(sa, host.id, from_cursor, direction, limit);
    }

    fn put(ctx: *anyopaque, bytes: []const u8) session_child_store.BlobError!Hash {
        const host = from(ctx);
        const io = io_mod.getIo();
        host.life.lockUncancelable(io);
        defer host.life.unlock(io);
        const handle = host.session orelse return error.BlobStoreClosed;
        const hash = handle.putBlob(bytes) catch |err| return host.storeFailed(err);
        try host.remember(hash);
        return hash;
    }

    fn putFile(ctx: *anyopaque, file: std.Io.File, len: u64) session_child_store.BlobError!Hash {
        const host = from(ctx);
        const io = io_mod.getIo();
        host.life.lockUncancelable(io);
        defer host.life.unlock(io);
        const handle = host.session orelse return error.BlobStoreClosed;
        const hash = handle.putBlobFile(file, len) catch |err| return host.storeFailed(err);
        try host.remember(hash);
        return hash;
    }

    fn putRecord(ctx: *anyopaque, name: []const u8, bytes: []const u8) session_child_store.BlobError!void {
        const host = from(ctx);
        const io = io_mod.getIo();
        host.life.lockUncancelable(io);
        defer host.life.unlock(io);
        const handle = host.session orelse return error.BlobStoreClosed;
        const hash = handle.putBlob(bytes) catch |err| return host.storeFailed(err);
        host.mutex.lockUncancelable(io);
        defer host.mutex.unlock(io);
        try host.records_added.ensureUnusedCapacity(host.alloc, 1);
        if (host.records.getPtr(name)) |known| {
            known.* = hash;
        } else {
            const key = try host.alloc.dupe(u8, name);
            errdefer host.alloc.free(key);
            try host.records.put(host.alloc, key, hash);
        }
        host.records_added.appendAssumeCapacity(hash);
        host.records_generation += 1;
    }

    fn recordNames(ctx: *anyopaque, arena: Allocator) session_child_store.BlobError![]const []const u8 {
        const host = from(ctx);
        const io = io_mod.getIo();
        host.mutex.lockUncancelable(io);
        defer host.mutex.unlock(io);
        var names: std.ArrayList([]const u8) = .empty;
        try names.ensureTotalCapacity(arena, host.records.count() + host.moved.count());
        for (host.records.keys()) |name| names.appendAssumeCapacity(try arena.dupe(u8, name));
        const prefix = "tool-results/";
        var moved = host.moved.keyIterator();
        while (moved.next()) |key| {
            if (!std.mem.startsWith(u8, key.*, prefix)) continue;
            const name = key.*[prefix.len..];
            if (host.records.contains(name)) continue;
            names.appendAssumeCapacity(try arena.dupe(u8, name));
        }
        return names.items;
    }

    fn recordsDue(host: *BlobHost, a: Allocator) error{OutOfMemory}!?RecordsDue {
        const io = io_mod.getIo();
        host.mutex.lockUncancelable(io);
        defer host.mutex.unlock(io);
        if (host.records_generation == host.records_written) return null;
        var map: collections.StringArrayMap([]const u8) = .empty;
        try map.ensureTotalCapacity(a, host.records.count());
        for (host.records.keys(), host.records.values()) |name, *hash| map.putAssumeCapacity(name, try a.dupe(u8, hash));
        var json: std.Io.Writer.Allocating = .init(a);
        text_utils.writeJsonCompact(map, &json.writer) catch return error.OutOfMemory;
        return .{ .map_json = json.written(), .added = try a.dupe(Hash, host.records_added.items), .generation = host.records_generation };
    }

    fn recordsWritten(host: *BlobHost, due: RecordsDue) void {
        const io = io_mod.getIo();
        host.mutex.lockUncancelable(io);
        defer host.mutex.unlock(io);
        host.records_added.replaceRangeAssumeCapacity(0, due.added.len, &.{});
        host.records_written = due.generation;
    }

    const RecordsDue = struct { map_json: []const u8, added: []const Hash, generation: u64 };

    fn storeFailed(host: *BlobHost, err: sm.AppendError) session_child_store.BlobError {
        if (err == error.InvalidTransition) debug_trace.logf("session", "event=sessions_v2_body_before_turn session={s}", .{host.id});
        return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.TooLarge => error.BlobTooLarge,
            error.SessionClosed => error.BlobStoreClosed,
            error.NoSpaceLeft => error.NoSpaceLeft,
            error.AccessDenied => error.AccessDenied,
            error.ReadOnlyFileSystem => error.ReadOnlyFileSystem,
            error.FileTooBig => error.FileTooBig,
            error.InvalidArgument, error.InvalidTransition, error.Io => error.BlobStoreFailed,
        };
    }

    fn remember(host: *BlobHost, hash: Hash) error{OutOfMemory}!void {
        const io = io_mod.getIo();
        host.mutex.lockUncancelable(io);
        defer host.mutex.unlock(io);
        for (host.pending.items) |*known| if (std.mem.eql(u8, known, &hash)) return;
        try host.pending.append(host.alloc, hash);
    }

    fn pendingCopy(host: *BlobHost, a: Allocator) error{OutOfMemory}![]Hash {
        const io = io_mod.getIo();
        host.mutex.lockUncancelable(io);
        defer host.mutex.unlock(io);
        return a.dupe(Hash, host.pending.items);
    }

    fn listed(host: *BlobHost, hashes: []const Hash) void {
        const io = io_mod.getIo();
        host.mutex.lockUncancelable(io);
        defer host.mutex.unlock(io);
        for (hashes) |*hash| {
            for (host.pending.items, 0..) |*known, index| {
                if (!std.mem.eql(u8, known, hash)) continue;
                _ = host.pending.orderedRemove(index);
                break;
            }
        }
    }

    fn resolve(ctx: *anyopaque, kind: session_child_store.ManagedChildKind, name: []const u8) session_child_store.BlobError!Hash {
        const host = from(ctx);
        if (artifact_digest.blobHash(name)) |hash| return hash[0..artifact_digest.blob_hex_bytes].*;
        if (kind == .tool_results) {
            const io = io_mod.getIo();
            host.mutex.lockUncancelable(io);
            defer host.mutex.unlock(io);
            if (host.records.get(name)) |hash| return hash;
        }
        const folder = movedFolder(kind) orelse return error.BlobNotFound;
        var key_buffer: [movedKeyMax]u8 = undefined;
        const key = std.mem.print(&key_buffer, "{s}/{s}", .{ folder, name }) catch return error.BlobNotFound;
        return host.moved.get(key) orelse error.BlobNotFound;
    }

    fn get(ctx: *anyopaque, alloc: Allocator, hash: []const u8, max_bytes: usize) session_child_store.BlobError![]u8 {
        const host = from(ctx);
        const bytes = host.store.manager.getBlob(alloc, host.id, hash) catch |err| return blobReadFailed(err);
        if (bytes.len > max_bytes) {
            alloc.free(bytes);
            return error.BlobTooLarge;
        }
        return bytes;
    }

    fn path(ctx: *anyopaque, alloc: Allocator, hash: []const u8) session_child_store.BlobError![]u8 {
        const host = from(ctx);
        return host.store.manager.blobPath(alloc, host.id, hash) catch |err| blobReadFailed(err);
    }

    fn blobReadFailed(err: sm.BlobError) session_child_store.BlobError {
        return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.InvalidArgument, error.NotFound => error.BlobNotFound,
            error.Corrupt => error.BlobDamaged,
            error.NoSpaceLeft => error.NoSpaceLeft,
            error.AccessDenied => error.AccessDenied,
            error.ReadOnlyFileSystem => error.ReadOnlyFileSystem,
            error.FileTooBig => error.FileTooBig,
            error.Io => error.BlobStoreFailed,
        };
    }

    fn retain(ctx: *anyopaque) void {
        const host = from(ctx);
        const io = io_mod.getIo();
        host.mutex.lockUncancelable(io);
        defer host.mutex.unlock(io);
        host.refs += 1;
    }

    fn release(ctx: *anyopaque) void {
        const host = from(ctx);
        const io = io_mod.getIo();
        host.mutex.lockUncancelable(io);
        host.refs -= 1;
        const last = host.refs == 0;
        host.mutex.unlock(io);
        if (!last) return;
        var keys = host.moved.keyIterator();
        while (keys.next()) |key| host.alloc.free(key.*);
        host.moved.deinit(host.alloc);
        for (host.records.keys()) |name| host.alloc.free(name);
        host.records.deinit(host.alloc);
        host.records_added.deinit(host.alloc);
        host.pending.deinit(host.alloc);
        host.alloc.free(host.id);
        host.alloc.destroy(host);
    }
};

fn movedFolder(kind: session_child_store.ManagedChildKind) ?[]const u8 {
    return switch (kind) {
        .tool_results => "tool-results",
        .command_artifacts => "logs/commands",
        .browser_artifacts => "artifacts/web-fetch",
        else => null,
    };
}

const movedKeyMax = 256;

pub fn hasInterruptedTurn(store: *Store, alloc: Allocator, workspace: []const u8) bool {
    const id = (store.manager.lastOpened(alloc, workspace, .app) catch return false) orelse return false;
    defer alloc.free(id);
    if (store.manager.isBusy(id) catch true) return false;
    var peeked = store.manager.peek(alloc, id) catch return false;
    defer peeked.deinit(alloc);
    const state = peeked.state;
    if (state.open_turn != null) return true;
    const last = state.last_interrupted orelse return false;
    return last.turn == state.last_turn and (last.reason == .crash or last.reason == .closed);
}

var open_registry_mutex: std.Io.Mutex = .init;
var open_registry: std.DoublyLinkedList = .{};

fn registerOpenTurn(session: *Session) void {
    const io = io_mod.getIo();
    open_registry_mutex.lockUncancelable(io);
    defer open_registry_mutex.unlock(io);
    if (session.open_registered) return;
    open_registry.append(&session.open_node);
    session.open_registered = true;
}

fn unregisterOpenTurn(session: *Session) void {
    const io = io_mod.getIo();
    open_registry_mutex.lockUncancelable(io);
    defer open_registry_mutex.unlock(io);
    if (!session.open_registered) return;
    open_registry.remove(&session.open_node);
    session.open_node = .{};
    session.open_registered = false;
}

pub fn closeOpenTurns() usize {
    const io = io_mod.getIo();
    if (!io_mod.lockWithin(&open_registry_mutex, io_mod.close_wait_ms)) {
        debug_trace.logf("session", "event=sessions_v2_closing_skipped reason=registry_busy", .{});
        return 0;
    }
    defer open_registry_mutex.unlock(io);
    var marked: usize = 0;
    var node = open_registry.first;
    while (node) |current| : (node = current.next) {
        const session: *Session = @fieldParentPtr("open_node", current);
        if (session.markClosing()) marked += 1;
    }
    return marked;
}

pub const Session = struct {
    alloc: Allocator,
    store: *Store,
    handle: sm.Session,
    files_path: []u8,
    host: *BlobHost,
    capability: ?session_child_store.SessionChildCapability = null,
    mutex: std.Io.Mutex = .init,
    streamed: std.ArrayList([]u8) = .empty,
    stored_results: collections.StringArrayMap([]u8) = .empty,
    running: std.ArrayList([]u8) = .empty,
    prompt_blobs: collections.StringArrayMap([]u8) = .empty,
    captures: std.ArrayList(Capture) = .empty,
    capture_turn: u64 = 0,
    ended_turn: u64 = 0,
    turn_token: u64 = 0,
    turn_stale: bool = false,
    turn_open: bool = false,
    turn_closing_marked: bool = false,
    open_node: std.DoublyLinkedList.Node = .{},
    open_registered: bool = false,
    last_turn: u64 = 0,
    continues_yielded: bool = false,
    continued_base: std.ArrayList(PieceIdentity) = .empty,
    continued_extends: bool = false,
    continued_crashes: u8 = 0,
    continued_from: ?u64 = null,
    continued_cut: bool = false,
    open_extends: bool = false,
    open_continued: bool = false,
    open_cut_copy: bool = false,
    supersedes: u64 = 0,
    turn_numbers: std.ArrayList(?u64) = .empty,
    trim: Trim = .{},
    language: ?[]u8 = null,
    fresh: bool,
    root: bool = true,
    titled: bool = false,
    reports_handed_out: bool = false,
    first_title: ?[]u8 = null,
    instructions: ?[]u8 = null,
    import_ts: ?u64 = null,
    usage: ?types.Usage = null,
    next_input_id: u64 = 1,
    last_seq: u64 = 0,
    opened_last_seq: u64 = 0,

    pub fn create(alloc: Allocator, store: *Store, workspace: []const u8, host: Host, seed: Seed) !*Session {
        io_mod.e2eFailIfDurableMutationAttempted();
        const handle = try newHandle(store, workspace, host);
        errdefer handle.release();
        const self = try init(alloc, store, handle, true);
        errdefer self.destroyInner();
        try self.appendSeed(seed);
        traceWiring("Open", self.id(), "", self.store.pid);
        return self;
    }

    fn newHandle(store: *Store, workspace: []const u8, host: Host) !sm.Session {
        for (0..8) |_| {
            const handle = try store.manager.openNew(.{ .workspace = workspace, .host = host });
            const taken = v1_conversion.hasFolder(store.home, handle.id()) catch |err| {
                debug_trace.logf("convert", "action=IdUnchecked session={s} err={s}", .{ handle.id(), @errorName(err) });
                handle.release();
                return error.SessionStoreUnavailable;
            };
            if (!taken) return handle;
            debug_trace.logf("convert", "action=IdTaken session={s}", .{handle.id()});
            handle.release();
        }
        return error.SessionStoreUnavailable;
    }

    fn appendSeed(self: *Session, seed: Seed) !void {
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const a = arena.allocator();
        _ = try self.write(&.{
            .{ .set = .{ .key = .prefs, .value = try encodePreferences(a, seed.preferences, self.instructions) } },
            .{ .set = .{ .key = .permissions, .value = try session_codec.encodePermissionState(a, seed.permission_state) } },
            .{ .set = .{ .key = .language, .value = try jsonString(a, seed.language.view()) } },
        });
        self.language = try self.alloc.dupe(u8, seed.language.view());
    }

    pub fn openChild(alloc: Allocator, store: *Store, parent_id: []const u8, child_id: []const u8, workspace: []const u8, seed: Seed) !*Session {
        io_mod.e2eFailIfDurableMutationAttempted();
        if (store.manager.openResume(.{ .target = .{ .id = child_id }, .workspace = workspace, .host = .child, .parent = parent_id })) |handle| {
            errdefer handle.release();
            const self = try init(alloc, store, handle, false);
            errdefer self.destroyInner();
            self.root = false;
            try self.openMoved();
            var scratch = std.heap.ArenaAllocator.init(alloc);
            defer scratch.deinit();
            const state = try handle.state(scratch.allocator());
            self.last_turn = state.last_turn;
            const raw = state.prefs orelse return error.InvalidSessionFormat;
            self.instructions = try decodeInstructions(alloc, raw);
            if (seed.instructions.len > 0 and !std.mem.eql(u8, seed.instructions, self.childInstructions())) {
                var preferences = try decodePreferences(alloc, raw);
                defer preferences.deinit(alloc);
                try self.replaceInstructions(preferences, seed.instructions);
            }
            return self;
        } else |err| switch (err) {
            error.NotFound => {},
            else => return err,
        }
        const handle = try store.manager.openNew(.{ .workspace = workspace, .host = .child, .role = .child, .parent = parent_id, .id = child_id });
        errdefer handle.release();
        const self = try init(alloc, store, handle, false);
        errdefer self.destroyInner();
        self.root = false;
        if (seed.instructions.len > 0) self.instructions = try alloc.dupe(u8, seed.instructions);
        try self.appendSeed(seed);
        return self;
    }

    pub fn currentPreferences(self: *Session, alloc: Allocator) !session_codec.DurableSessionPreferences {
        var scratch = std.heap.ArenaAllocator.init(alloc);
        defer scratch.deinit();
        const state = try self.handle.state(scratch.allocator());
        return decodePreferences(alloc, state.prefs orelse return error.InvalidSessionFormat);
    }

    pub fn childInstructions(self: *const Session) []const u8 {
        return self.instructions orelse "";
    }

    fn replaceInstructions(self: *Session, preferences: session_codec.DurableSessionPreferences, text: []const u8) !void {
        const owned = try self.alloc.dupe(u8, text);
        errdefer self.alloc.free(owned);
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        _ = try self.write(&.{.{ .set = .{ .key = .prefs, .value = try encodePreferences(arena.allocator(), preferences, owned) } }});
        if (self.instructions) |old| self.alloc.free(old);
        self.instructions = owned;
    }

    pub fn resumeSession(alloc: Allocator, store: *Store, target: Target, workspace: []const u8, host: Host) !*Session {
        return resumeWaiting(alloc, store, target, workspace, host, null, store.notice);
    }

    pub fn resumeSessionWithoutWaiting(alloc: Allocator, store: *Store, target: Target, workspace: []const u8, host: Host) !*Session {
        return resumeWaiting(alloc, store, target, workspace, host, 0, store.notice);
    }

    pub fn resumeSessionOffThread(alloc: Allocator, store: *Store, target: Target, workspace: []const u8, host: Host, notice: Store.Notice) !*Session {
        return resumeWaiting(alloc, store, target, workspace, host, 0, notice);
    }

    fn resumeWaiting(alloc: Allocator, store: *Store, target: Target, workspace: []const u8, host: Host, lock_wait_ms: ?u64, notice: ?Store.Notice) !*Session {
        io_mod.e2eFailIfDurableMutationAttempted();
        store.problem = .{};
        const started = io_mod.nanoTimestamp();
        switch (target) {
            .id => |session_id| return openOrConvert(alloc, store, session_id, workspace, host, lock_wait_ms, started, notice),
            .last => {
                const newest = (try newestListed(store, alloc, workspace)) orelse return noLatestError(store, alloc);
                defer alloc.free(newest);
                return openOrConvert(alloc, store, newest, workspace, host, lock_wait_ms, started, notice);
            },
            .last_opened => {
                if (store.manager.openResume(.{ .target = .{ .last_opened = host }, .workspace = workspace, .host = host, .lock_wait_ms = lock_wait_ms })) |handle| {
                    return opened(alloc, store, handle, true);
                } else |err| switch (err) {
                    error.NotFound => {},
                    else => return resumeError(err, target),
                }
                const remembered = (try v1_conversion.rememberedId(alloc, store.home, workspace)) orelse return error.NoRememberedSession;
                defer alloc.free(remembered);
                return openOrConvert(alloc, store, remembered, workspace, host, lock_wait_ms, started, notice);
            },
        }
    }

    fn openOrConvert(alloc: Allocator, store: *Store, session_id: []const u8, workspace: []const u8, host: Host, lock_wait_ms: ?u64, started: i128, notice: ?Store.Notice) !*Session {
        const target: Target = .{ .id = session_id };
        const resume_options: sm.ResumeOptions = .{ .target = .{ .id = session_id }, .workspace = workspace, .host = host, .lock_wait_ms = lock_wait_ms };
        if (store.manager.openResume(resume_options)) |handle| {
            return opened(alloc, store, handle, true);
        } else |err| switch (err) {
            error.NotFound => {},
            else => return resumeError(err, target),
        }
        var conversion: Conversion = .{ .store = store, .alloc = alloc, .host = host, .started = started, .notice = notice };
        defer conversion.deinit();
        const outcome = try conversion.family(session_id, lock_wait_ms orelse v1_conversion.lock_wait_ms);
        const handle = store.manager.openResume(resume_options) catch |err| return resumeError(err, target);
        const self = try opened(alloc, store, handle, outcome == .held);
        if (outcome == .converted) {
            const ms = @as(f64, @floatFromInt(io_mod.nanoTimestamp() - started)) / std.time.ns_per_ms;
            debug_trace.logf("convert", "action=Opened session={s} members={d} turns={d} files={d} ms={d:.3}", .{ session_id, conversion.members, conversion.turns, conversion.files, ms });
            conversion.tellLeftOut(session_id);
        }
        return self;
    }

    fn opened(alloc: Allocator, store: *Store, handle: sm.Session, clean: bool) !*Session {
        errdefer handle.release();
        const self = try init(alloc, store, handle, false);
        errdefer self.destroyInner();
        try self.openMoved();
        var state = try handle.state(alloc);
        defer state.deinit(alloc);
        self.last_turn = state.last_turn;
        self.opened_last_seq = state.last_seq;
        self.last_seq = state.last_seq;
        if (clean) cleanLeftovers(store, alloc, self.id(), &state);
        traceWiring("Open", self.id(), "", self.store.pid);
        return self;
    }

    fn init(alloc: Allocator, store: *Store, handle: sm.Session, fresh: bool) !*Session {
        const files_path = try profile_paths.rootPath(alloc, store.home, &.{ files_dir_name, handle.id() });
        errdefer alloc.free(files_path);
        const host = try BlobHost.create(alloc, store, handle);
        errdefer BlobHost.release(host);
        const self = try alloc.create(Session);
        self.* = .{ .alloc = alloc, .store = store, .handle = handle, .files_path = files_path, .host = host, .fresh = fresh };
        return self;
    }

    pub fn id(self: *const Session) []const u8 {
        return self.handle.id();
    }

    fn write(self: *Session, events: []const sm.Event) sm.AppendError!u64 {
        self.host.write_lock.lockUncancelable(io_mod.getIo());
        defer self.host.write_lock.unlock(io_mod.getIo());
        return self.writeHeld(events);
    }

    fn writeHeld(self: *Session, events: []const sm.Event) sm.AppendError!u64 {
        var scratch = std.heap.ArenaAllocator.init(self.alloc);
        defer scratch.deinit();
        const a = scratch.allocator();
        const due = try self.host.recordsDue(a);
        if (due) |records| write_test_controls.holdDueRecords(records.added.len);
        const with_records = if (due) |records| try std.mem.concat(a, sm.Event, &.{ try self.recordLines(a, records), events }) else events;
        const pending = try self.host.pendingCopy(a);
        const batch = try listPending(a, with_records, pending);
        write_test_controls.recordWriteBatch(batch.events);
        const seq = if (self.import_ts) |ts| try self.handle.appendAt(batch.events, ts) else try self.handle.append(batch.events);
        if (self.saved()) self.last_seq = @max(self.last_seq, seq);
        if (batch.listed) self.host.listed(pending);
        if (due) |records| self.host.recordsWritten(records);
        if (self.root) for (events) |event| switch (event) {
            .turn_started => traceWiring("BeginTurn", self.id(), "", self.store.pid),
            .turn_committed => traceWiring("EndTurn", self.id(), " end=commit", self.store.pid),
            .turn_interrupted => traceWiring("EndTurn", self.id(), " end=interrupt", self.store.pid),
            .child_spawned => traceWiring("Spawn", self.id(), "", self.store.pid),
            .child_finished => traceWiring("ChildDone", self.id(), "", self.store.pid),
            else => {},
        };
        return seq;
    }

    fn recordLines(self: *Session, a: Allocator, due: BlobHost.RecordsDue) sm.AppendError![]const sm.Event {
        const map_hash = try a.dupe(u8, &(try self.handle.putBlob(due.map_json)));
        const value = try a.print("{{\"map\":\"{s}\"}}", .{map_hash});
        var refs: std.ArrayList([]const u8) = .empty;
        try refs.ensureTotalCapacity(a, due.added.len + 1);
        for (due.added) |*hash| refs.appendAssumeCapacity(hash);
        refs.appendAssumeCapacity(map_hash);
        var lines: std.ArrayList(sm.Event) = .empty;
        var rest = refs.items;
        while (rest.len > 0) {
            const take = @min(rest.len, moved_refs_per_line);
            try lines.append(a, .{ .set = .{ .key = .compaction_records, .value = value, .blobs = rest[0..take] } });
            rest = rest[take..];
        }
        return lines.items;
    }

    pub fn saved(self: *const Session) bool {
        return self.handle.onDisk();
    }

    pub fn folderPath(self: *const Session, alloc: Allocator) ![]u8 {
        return profile_paths.rootPath(alloc, self.store.home, &.{ profile_paths.sessions_dir_name, session_layout.sessions_v2_dir, self.id() });
    }

    pub fn close(self: *Session) void {
        const was_saved = self.saved();
        if (self.turn_open and self.turn_stale) {
            self.mutex.lockUncancelable(io_mod.getIo());
            defer self.mutex.unlock(io_mod.getIo());
            self.supersedeOpenTurn("failed_turn") catch |err| debug_trace.logf("session", "event=sessions_v2_stale_turn_kept session={s} err={s}", .{ self.id(), @errorName(err) });
        }
        self.host.detach();
        self.handle.close() catch |err| debug_trace.logf("session", "event=sessions_v2_close_failed session={s} err={s}", .{ self.id(), @errorName(err) });
        if (self.root) traceWiring("Close", self.id(), "", self.store.pid);
        if (self.turn_open) debug_trace.logf("session", "event=sessions_v2_turn_closed_open session={s} streamed={d}", .{ self.id(), self.streamed.items.len });
        self.traceDroppedCaptures("closed");
        if (!was_saved) self.removeUnsavedFiles();
        self.handle.release();
        self.destroyInner();
    }

    fn removeUnsavedFiles(self: *Session) void {
        var probe = self.store.manager.read(self.alloc, self.id(), .start, .forward, 1) catch |err| switch (err) {
            error.NotFound => null,
            else => {
                debug_trace.logf("session", "event=sessions_v2_unsaved_files_kept session={s} err={s}", .{ self.id(), @errorName(err) });
                return;
            },
        };
        if (probe) |*page| {
            page.deinit();
            return;
        }
        self.store.removeFiles(self.id(), "unsaved");
    }

    fn destroyInner(self: *Session) void {
        unregisterOpenTurn(self);
        const alloc = self.alloc;
        if (self.capability) |*capability| capability.deinit();
        BlobHost.release(self.host);
        self.clearStreamed();
        self.streamed.deinit(alloc);
        self.stored_results.deinit(alloc);
        self.running.deinit(alloc);
        for (self.prompt_blobs.keys(), self.prompt_blobs.values()) |digest, path| {
            alloc.free(digest);
            alloc.free(path);
        }
        self.prompt_blobs.deinit(alloc);
        self.clearCaptures();
        self.captures.deinit(alloc);
        self.clearContinuedBase();
        self.continued_base.deinit(alloc);
        self.turn_numbers.deinit(alloc);
        if (self.language) |value| alloc.free(value);
        if (self.instructions) |value| alloc.free(value);
        if (self.first_title) |value| alloc.free(value);
        alloc.free(self.files_path);
        alloc.destroy(self);
    }

    fn clearStreamed(self: *Session) void {
        for (self.streamed.items) |bytes| self.alloc.free(bytes);
        self.streamed.clearRetainingCapacity();
        var stored = self.stored_results.iterator();
        while (stored.next()) |entry| {
            self.alloc.free(entry.key_ptr.*);
            self.alloc.free(entry.value_ptr.*);
        }
        self.stored_results.clearRetainingCapacity();
        for (self.running.items) |call_id| self.alloc.free(call_id);
        self.running.clearRetainingCapacity();
    }

    pub fn childCapability(self: *Session) !*session_child_store.SessionChildCapability {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        return self.capabilityLocked();
    }

    fn capabilityLocked(self: *Session) !*session_child_store.SessionChildCapability {
        if (self.capability) |*capability| return capability;
        const terminal_path = try profile_paths.rootPath(self.alloc, self.store.home, &.{ terminal_dir_name, self.id() });
        defer self.alloc.free(terminal_path);
        self.capability = try session_child_store.SessionChildCapability.initBlobs(self.alloc, self.host.blobs(), terminal_path, .writable);
        return &self.capability.?;
    }

    fn openTurnLocked(self: *Session, opener: u64) !void {
        if (self.turn_open and !self.turn_stale) return;
        if (self.turn_open) try self.supersedeOpenTurn("failed_turn");
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        var batch: std.ArrayList(sm.Event) = .empty;
        defer batch.deinit(self.alloc);
        try batch.append(self.alloc, .turn_started);
        if (self.continues_yielded) try batch.append(self.alloc, try continuedItem(arena.allocator(), self.continued_extends, self.continued_crashes));
        try self.appendHeldStarts(self.alloc, &batch, opener);
        _ = try self.write(batch.items);
        self.startedTurn(opener);
    }

    pub fn beginTurn(self: *Session) !void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        try self.openTurnLocked(self.capture_turn);
    }

    pub fn prepareTurn(self: *Session, turn: *types.HistoryTurn) !void {
        try self.prepareTurnExecution(turn);
        var saved_turn = types.savedHistoryTurn(turn.*);
        switch (turn.*) {
            .assistant => |*entry| if (entry.saved_execution) |*whole| {
                try self.prepareTurnExecution(&saved_turn);
                whole.* = saved_turn.assistant.execution;
            },
            .interrupted => |*entry| if (entry.saved_execution) |*whole| {
                try self.prepareTurnExecution(&saved_turn);
                whole.* = saved_turn.interrupted.execution;
            },
            .compacted_summary => {},
        }
    }

    fn prepareTurnExecution(self: *Session, turn: *types.HistoryTurn) !void {
        try self.reuseStreamedFiles(turn);
        {
            self.mutex.lockUncancelable(io_mod.getIo());
            defer self.mutex.unlock(io_mod.getIo());
            const stores = switch (turn.*) {
                .assistant => |entry| storesBodies(entry.execution),
                .interrupted => |entry| storesBodies(entry.execution),
                .compacted_summary => false,
            };
            if (stores) try self.openTurnLocked(0);
        }
        try session_log.externalizeConversationTurnResults(self.alloc, turn, try self.childCapability());
    }

    fn reuseStreamedFiles(self: *Session, turn: *types.HistoryTurn) !void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (self.stored_results.count() == 0) return;
        const execution = switch (turn.*) {
            .assistant => |*entry| &entry.execution,
            .interrupted => |*entry| &entry.execution,
            .compacted_summary => return,
        };
        for (execution.tool_steps) |step| for (step.tool_results) |*result| {
            if (result.output_handle != null) continue;
            const stored = self.stored_results.get(result.tool_call_id) orelse continue;
            const handle = try result_store.blobHandle(self.alloc, result.output);
            if (!std.mem.eql(u8, handle, stored)) {
                self.alloc.free(handle);
                continue;
            }
            result.output_handle = handle;
            result.stored_output_bytes = result.output.len;
        };
    }

    pub fn commitTurn(self: *Session, turn: types.HistoryTurn, language: types.ConversationLanguage) !void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        try self.commitTurnLocked(turn, language, 0);
    }

    pub fn commitTurnWithCaptures(self: *Session, turn: types.HistoryTurn, language: types.ConversationLanguage, capture: CaptureTurn) !void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        const token = @backingInt(capture);
        const held = token != 0 and (token == self.capture_turn or token == self.ended_turn);
        if (!held) debug_trace.logf("session", "event=sessions_v2_workspace_captures_dropped session={s} reason=turn_closed held=0", .{self.id()});
        try self.commitTurnLocked(turn, language, if (held) token else 0);
        if (held) {
            self.clearCapturesOf(token);
            if (token == self.capture_turn) self.capture_turn = 0 else self.ended_turn = 0;
        }
    }

    fn commitTurnLocked(self: *Session, turn: types.HistoryTurn, language: types.ConversationLanguage, owner: u64) !void {
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const a = arena.allocator();

        const whole = savedExecutionOf(turn);
        const view: TurnView = .{ .cut = whole != null, .copy = self.open_cut_copy, .supersedes = self.supersedes };
        const whole_pieces = try self.turnPieces(a, types.savedHistoryTurn(turn));
        const cut_pieces = if (view.cut) try self.turnPieces(a, turn) else whole_pieces;
        var all = if (view.keepsCut()) cut_pieces else whole_pieces;
        const end = all.events[all.events.len - 1];
        if (self.othersOpenTurn(owner)) try self.supersedeOpenTurn("other_turn");
        var skip = try self.continuedSkip(all.events);
        const piece_count = all.events.len - 1;
        var start = try self.streamedPrefix(all.encoded[0..piece_count], .commit, countResults(all.events[0..piece_count]));
        if (view.copiesCut(self)) {
            self.traceCutCopy("commit", whole.?, executionOf(turn));
            all = cut_pieces;
            skip = try self.continuedSkip(all.events);
            start = 0;
        }

        var tail: std.ArrayList(sm.Event) = .empty;
        if (owner != 0) {
            if (self.turn_open) for (self.captures.items) |capture| {
                if (capture.turn == owner and capture.place == .start and !capture.written) try tail.append(a, .{ .item = capturePiece(capture.data) });
            };
            for (self.captures.items) |capture| {
                if (capture.turn == owner and capture.place == .end) try tail.append(a, .{ .item = capturePiece(capture.data) });
            }
        }
        switch (end) {
            .turn_completed => try tail.append(a, .turn_committed),
            .interrupted => |interruption| try tail.append(a, .{ .turn_interrupted = switch (interruption.reason) {
                .cancelled => .cancel,
                .failed => .failed,
            } }),
            else => return error.InvalidConversationFrame,
        }
        const language_tag = language.view();
        const language_changed = self.language == null or !std.mem.eql(u8, self.language.?, language_tag);
        if (language_changed) try tail.append(a, .{ .set = .{ .key = .language, .value = try jsonString(a, language_tag) } });
        const derived_title = if (!self.root or self.titled)
            null
        else if (self.first_title) |title|
            title
        else if (self.fresh)
            try deriveTitle(a, &.{turn})
        else
            null;
        if (derived_title) |title| try tail.append(a, .{ .set = .{ .key = .title, .value = try jsonString(a, title) } });

        try self.turn_numbers.ensureUnusedCapacity(self.alloc, 1);
        const owned_language = if (language_changed) try self.alloc.dupe(u8, language_tag) else null;
        errdefer if (owned_language) |owned| self.alloc.free(owned);

        const written = try withoutSkipped(a, all.events, all.encoded, skip);
        try self.writePieces(a, written.events[start..], written.encoded[start..], tail.items, openingAuthor(turn), owner);
        const number = if (self.open_extends) self.continued_from orelse self.last_turn else self.last_turn;
        self.clearContinuedBase();
        self.continued_from = null;
        self.continued_crashes = 0;
        self.continued_cut = false;
        self.turn_numbers.appendAssumeCapacity(number);
        self.turn_open = false;
        unregisterOpenTurn(self);
        self.open_extends = false;
        self.open_continued = false;
        self.open_cut_copy = false;
        self.turn_token = 0;
        self.clearStreamed();
        if (owned_language) |owned| {
            if (self.language) |old| self.alloc.free(old);
            self.language = owned;
        }
        if (derived_title != null) self.titled = true;
        self.fresh = false;
    }

    fn othersOpenTurn(self: *const Session, owner: u64) bool {
        if (!self.turn_open or self.turn_stale) return false;
        const token = self.turn_token;
        if (token == 0 or token == owner) return false;
        if (owner != 0) return true;
        if (self.streamed.items.len != 0) return false;
        for (self.captures.items) |capture| {
            if (capture.turn == token and capture.written) return true;
        }
        return false;
    }

    pub fn savePromptImages(self: *Session, alloc: Allocator, images: []types.ImageAttachment) !void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        for (images) |*image| {
            var loaded: ?[]u8 = null;
            if (image.inline_data == null) {
                const verified = image_attachments.loadVerifiedSnapshot(alloc, image.*, .{}) catch |err| switch (err) {
                    error.OutOfMemory => return err,
                    else => {
                        debug_trace.logf("session", "event=sessions_v2_prompt_image_unreadable session={s} image={d} reason={s}", .{ self.id(), image.id, @errorName(err) });
                        image.blob_path = null;
                        continue;
                    },
                };
                loaded = verified.bytes;
                image.inline_data = verified.bytes;
            }
            image.blob_path = null;
            const bytes = image.inline_data.?;
            const digest = image.snapshot_sha256 orelse continue;
            const path = self.savePromptImageLocked(bytes, digest) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => {
                    debug_trace.logf("session", "event=sessions_v2_prompt_image_inline session={s} image={d} reason={s}", .{ self.id(), image.id, @errorName(err) });
                    continue;
                },
            };
            image.blob_path = try alloc.dupe(u8, path);
            image.inline_data = null;
            if (loaded) |value| alloc.free(value);
        }
    }

    fn savePromptImageLocked(self: *Session, bytes: []const u8, digest: []const u8) ![]const u8 {
        try self.openTurnLocked(self.capture_turn);
        const hash = try BlobHost.put(self.host, bytes);
        if (!std.mem.eql(u8, &hash, digest)) return error.ImageDigestMismatch;
        if (self.prompt_blobs.get(digest)) |path| return path;
        const path = try std.Io.Dir.path.join(self.alloc, &.{ self.store.manager.root_path, self.id(), "blobs", &hash });
        errdefer self.alloc.free(path);
        const key = try self.alloc.dupe(u8, digest);
        errdefer self.alloc.free(key);
        try self.prompt_blobs.put(self.alloc, key, path);
        return path;
    }

    fn encodeEvent(self: *Session, a: Allocator, event: Event) ![]u8 {
        const user = switch (event) {
            .user => |value| value,
            .tool_result => |value| return encodePiece(a, .{ .tool_result = try withoutReviewLines(value) }),
            else => return encodePiece(a, event),
        };
        if (user.images.len == 0) return encodePiece(a, event);
        const images = try a.dupe(types.ImageAttachment, user.images);
        for (images) |*image| {
            const digest = image.snapshot_sha256 orelse {
                image.blob_path = null;
                continue;
            };
            image.blob_path = self.prompt_blobs.get(digest);
        }
        return encodePiece(a, .{ .user = .{ .text = user.text, .images = images, .work_id = user.work_id, .input_id = user.input_id } });
    }

    pub fn appendProgress(
        self: *Session,
        user: types.UserTurn,
        execution: types.ExecutionMemory,
        running: Running,
    ) !void {
        return self.appendProgressWithRecord(user, execution, null, running, .keep);
    }

    pub fn appendProgressWithRecord(
        self: *Session,
        user: types.UserTurn,
        execution: types.ExecutionMemory,
        saved_execution: ?types.ExecutionMemory,
        running: Running,
        record: types.RecoveryRecordWrite,
    ) !void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const a = arena.allocator();
        const whole = saved_execution orelse execution;
        const view: TurnView = .{ .cut = saved_execution != null, .copy = self.open_cut_copy, .supersedes = self.supersedes };
        if (storesBodies(whole)) try self.openTurnLocked(self.capture_turn);
        const whole_pieces = try self.progressPieces(a, user, whole);
        const cut_pieces = if (view.cut) try self.progressPieces(a, user, execution) else whole_pieces;
        var pieces = if (view.keepsCut()) cut_pieces else whole_pieces;
        var skip = try self.continuedSkip(pieces.events);
        var start = try self.streamedPrefix(pieces.encoded, .stream, countResults(pieces.events));
        const copies_cut = view.copiesCut(self);
        if (copies_cut) {
            self.traceCutCopy("stream", whole, execution);
            pieces = cut_pieces;
            skip = try self.continuedSkip(pieces.events);
            start = 0;
        }
        var tail: std.ArrayList(sm.Event) = .empty;
        try self.appendRecoveryItems(a, &tail, record);
        if (!self.turn_open or start < pieces.encoded.len) {
            const written = try withoutSkipped(a, pieces.events, pieces.encoded, skip);
            try self.writePieces(a, written.events[start..], written.encoded[start..], tail.items, user.author, self.capture_turn);
            self.clearContinuedBase();
            try self.streamed.ensureUnusedCapacity(self.alloc, pieces.encoded.len - start);
            for (pieces.encoded[start..]) |bytes| self.streamed.appendAssumeCapacity(try self.alloc.dupe(u8, bytes));
        } else if (tail.items.len > 0) {
            _ = try self.write(tail.items);
        }
        if (copies_cut) self.open_cut_copy = true;
        try self.saveRunning(a, running);
    }

    const EncodedPieces = struct { events: []Event, encoded: [][]u8 };

    fn progressPieces(self: *Session, a: Allocator, user: types.UserTurn, execution: types.ExecutionMemory) !EncodedPieces {
        var events: std.ArrayList(Event) = .empty;
        try events.append(a, .{ .user = .{ .text = user.text, .images = user.images, .work_id = user.work_id, .input_id = user.input_id } });
        session_event.appendExecutionConversationEvents(a, &events, try self.withResultFiles(a, execution)) catch |err| switch (err) {
            error.ConversationArtifactRequired => {},
            else => return err,
        };
        return self.encodePieces(a, events.items);
    }

    fn turnPieces(self: *Session, a: Allocator, turn: types.HistoryTurn) !EncodedPieces {
        var events: std.ArrayList(Event) = .empty;
        try session_event.appendHistoryTurnConversationEvents(a, &events, turn);
        if (events.items.len < 2) return error.InvalidConversationFrame;
        return self.encodePieces(a, events.items);
    }

    fn encodePieces(self: *Session, a: Allocator, events: []Event) !EncodedPieces {
        const encoded = try a.alloc([]u8, events.len);
        for (events, encoded) |event, *bytes| bytes.* = try self.encodeEvent(a, event);
        return .{ .events = events, .encoded = encoded };
    }

    const TurnView = struct {
        cut: bool,
        copy: bool,
        supersedes: u64,

        fn keepsCut(self: TurnView) bool {
            return self.cut and self.copy;
        }

        fn copiesCut(self: TurnView, session: *const Session) bool {
            return self.cut and session.supersedes != self.supersedes;
        }
    };

    fn traceCutCopy(self: *Session, phase: []const u8, whole: types.ExecutionMemory, kept: types.ExecutionMemory) void {
        debug_trace.logf("session", "event=sessions_v2_cut_copy session={s} phase={s} path=superseded_after_cut kept=view_after_cut dropped=summarized_steps tool_steps={d} steering={d}", .{
            self.id(),
            phase,
            whole.tool_steps.len -| kept.tool_steps.len,
            whole.steering.len -| kept.steering.len,
        });
    }

    pub fn saveRecovery(self: *Session, record: types.RecoveryRecordWrite) !bool {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (!self.turn_open or self.turn_stale) return false;
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const a = arena.allocator();
        var items: std.ArrayList(sm.Event) = .empty;
        try self.appendRecoveryItems(a, &items, record);
        if (items.items.len == 0) return false;
        _ = try self.write(items.items);
        return true;
    }

    pub const CapturePlace = enum {
        start,
        end,
    };

    const Capture = struct { data: []u8, place: CapturePlace, turn: u64, written: bool = false };

    pub const CaptureTurn = enum(u64) { _ };

    pub fn beginCaptureTurn(self: *Session) CaptureTurn {
        return self.beginCaptureTurnKeeping(null);
    }

    pub fn beginCaptureTurnKeeping(self: *Session, ended: ?CaptureTurn) CaptureTurn {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        const keep = if (ended) |token| self.capture_turn != 0 and @backingInt(token) == self.capture_turn else false;
        self.dropCapturesOf(self.ended_turn, "superseded_token");
        if (keep) {
            debug_trace.logf("session", "event=sessions_v2_workspace_captures_kept session={s} reason=ended_turn", .{self.id()});
            self.ended_turn = self.capture_turn;
        } else {
            self.ended_turn = 0;
            self.dropCapturesOf(self.capture_turn, "superseded_token");
        }
        self.capture_turn = capture_turns.fetchAdd(1, .monotonic);
        if (self.turn_open and !self.turn_stale and self.turn_token == 0) self.turn_token = if (keep) self.ended_turn else self.capture_turn;
        return @fromBackingInt(self.capture_turn);
    }

    const SaveWorkspaceCaptureError = error{
        InvalidWorkspaceCapture,
        WorkspaceCaptureTooLarge,
        WorkspaceCaptureTurnClosed,
    } || sm.AppendError;

    pub fn saveWorkspaceCapture(self: *Session, turn: CaptureTurn, payload: []const u8, place: CapturePlace) SaveWorkspaceCaptureError!bool {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        const token = @backingInt(turn);
        if (token == 0 or (token != self.capture_turn and token != self.ended_turn)) {
            debug_trace.logf("session", "event=sessions_v2_workspace_captures_dropped session={s} reason=turn_closed held=1", .{self.id()});
            return error.WorkspaceCaptureTurnClosed;
        }
        try checkWorkspaceCapture(self.alloc, payload);
        try self.captures.ensureUnusedCapacity(self.alloc, 1);
        const data = try self.alloc.dupe(u8, payload);
        errdefer self.alloc.free(data);
        const now = place == .start and self.turn_open and !self.turn_stale and self.turn_token == token;
        if (now) _ = try self.write(&.{.{ .item = capturePiece(data) }});
        self.captures.appendAssumeCapacity(.{ .data = data, .place = place, .turn = token, .written = now });
        return now;
    }

    fn appendHeldStarts(self: *const Session, a: Allocator, batch: *std.ArrayList(sm.Event), opener: u64) !void {
        if (opener == 0) return;
        for (self.captures.items) |capture| {
            if (capture.turn == opener and capture.place == .start and !capture.written) try batch.append(a, .{ .item = capturePiece(capture.data) });
        }
    }

    fn clearCaptures(self: *Session) void {
        for (self.captures.items) |capture| self.alloc.free(capture.data);
        self.captures.clearRetainingCapacity();
    }

    fn clearCapturesOf(self: *Session, turn: u64) void {
        var kept: usize = 0;
        for (self.captures.items) |capture| {
            if (capture.turn == turn) {
                self.alloc.free(capture.data);
            } else {
                self.captures.items[kept] = capture;
                kept += 1;
            }
        }
        self.captures.shrinkRetainingCapacity(kept);
    }

    fn dropCapturesOf(self: *Session, turn: u64, reason: []const u8) void {
        if (turn == 0) return;
        self.traceDroppedCapturesOf(turn, reason);
        for (self.captures.items) |capture| {
            if (capture.turn == turn and capture.written and self.turn_open and self.turn_token == turn) self.turn_stale = true;
        }
        self.clearCapturesOf(turn);
    }

    fn traceDroppedCaptures(self: *const Session, reason: []const u8) void {
        self.traceDroppedCapturesOf(null, reason);
    }

    const DroppedCaptures = struct { held: usize, written: usize };

    fn droppedCaptureCounts(self: *const Session, turn: ?u64) DroppedCaptures {
        var counts: DroppedCaptures = .{ .held = 0, .written = 0 };
        for (self.captures.items) |capture| {
            if (turn) |token| if (capture.turn != token) continue;
            if (capture.written) counts.written += 1 else counts.held += 1;
        }
        return counts;
    }

    fn logDroppedCaptures(self: *const Session, reason: []const u8, counts: DroppedCaptures) void {
        if (counts.held + counts.written > 0) debug_trace.logf("session", "event=sessions_v2_workspace_captures_dropped session={s} reason={s} held={d} written={d}", .{ self.id(), reason, counts.held, counts.written });
    }

    fn traceDroppedCapturesOf(self: *const Session, turn: ?u64, reason: []const u8) void {
        if (!debug_trace.isScopeEnabled("session")) return;
        self.logDroppedCaptures(reason, self.droppedCaptureCounts(turn));
    }

    pub fn saveBridgeCall(self: *Session, record: types.BridgeCallRecord) !void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (!self.turn_open) return error.NoOpenTurn;
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const a = arena.allocator();
        _ = try self.write(&.{.{ .item = .{ .type = bridge_call_type, .data = try encodeBridgeCall(a, record) } }});
    }

    pub fn markYielded(self: *Session) !bool {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (!self.turn_open or self.turn_stale) return false;
        _ = try self.write(&.{.{ .item = .{ .type = yielded_type, .data = "{}" } }});
        return true;
    }

    fn markClosing(self: *Session) bool {
        const io = io_mod.getIo();
        if (!io_mod.lockWithin(&self.mutex, io_mod.close_wait_ms)) {
            debug_trace.logf("session", "event=sessions_v2_closing_skipped session={s} reason=session_busy", .{self.id()});
            return false;
        }
        defer self.mutex.unlock(io);
        if (!self.turn_open or self.turn_stale or self.turn_closing_marked) return false;
        if (!io_mod.lockWithin(&self.host.write_lock, io_mod.close_wait_ms)) {
            debug_trace.logf("session", "event=sessions_v2_closing_skipped session={s} reason=write_busy", .{self.id()});
            return false;
        }
        defer self.host.write_lock.unlock(io);
        _ = self.writeHeld(&.{.{ .item = .{ .type = closing_type, .data = "{}" } }}) catch |err| {
            debug_trace.logf("session", "event=sessions_v2_closing_failed session={s} err={s}", .{ self.id(), @errorName(err) });
            return false;
        };
        self.turn_closing_marked = true;
        return true;
    }

    pub fn setContinuesYielded(self: *Session, base: ?*const types.ExecutionMemory, crashes: u8) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        self.clearContinuedBase();
        self.continued_cut = false;
        const execution = base orelse {
            self.continues_yielded = false;
            self.continued_crashes = 0;
            if (self.continued_from) |number| self.turn_numbers.append(self.alloc, number) catch |err|
                debug_trace.logf("session", "event=sessions_v2_continued_number_lost session={s} err={s}", .{ self.id(), @errorName(err) });
            self.continued_from = null;
            return;
        };
        self.continues_yielded = true;
        self.continued_crashes = crashes;
        self.continued_from = null;
        const newest = if (self.turn_numbers.items.len > 0) self.turn_numbers.items[self.turn_numbers.items.len - 1] else null;
        if (newest) |number| {
            _ = self.turn_numbers.pop();
            self.continued_from = number;
        } else {
            debug_trace.logf("session", "event=sessions_v2_continued_number_missing session={s}", .{self.id()});
        }
        const identities = self.baseIdentities(withoutDisplayRecords(execution.*)) catch |err| {
            debug_trace.logf("session", "event=sessions_v2_continued_base_unavailable session={s} err={s} dropped=base", .{ self.id(), @errorName(err) });
            return;
        };
        self.continued_base.deinit(self.alloc);
        self.continued_base = identities;
        self.continued_extends = identities.items.len > 0;
    }

    pub fn endFailedContinuation(self: *Session) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (self.turn_open and self.open_continued) {
            self.dropOpenTurnLocked("failed_continuation") catch |err| {
                debug_trace.logf("session", "event=sessions_v2_failed_continuation_left_open session={s} err={s}", .{ self.id(), @errorName(err) });
                self.turn_stale = true;
            };
        }
        self.clearContinuedBase();
        self.continues_yielded = false;
        self.continued_crashes = 0;
        if (self.continued_cut) {
            if (self.trim.tool_steps != 0 or self.trim.steering != 0) {
                debug_trace.logf("session", "event=sessions_v2_compaction_cut_given_up session={s} turn={?d} tool_steps={d} steering={d}", .{ self.id(), self.trim.turn, self.trim.tool_steps, self.trim.steering });
            }
            self.trim = .{};
        }
        self.continued_cut = false;
        if (self.continued_from) |number| self.turn_numbers.append(self.alloc, number) catch |err|
            debug_trace.logf("session", "event=sessions_v2_continued_number_lost session={s} err={s}", .{ self.id(), @errorName(err) });
        self.continued_from = null;
    }

    pub fn saveModelRecovery(self: *Session, status: types.RouteRecoveryStatus) !void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (!self.turn_open) return error.NoOpenTurn;
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const a = arena.allocator();
        var label_buf: [types.RouteRecoveryStatus.label_max_bytes]u8 = undefined;
        var out: std.Io.Writer.Allocating = .init(a);
        try status.report(&label_buf).writeJson(&out.writer);
        _ = try self.write(&.{.{ .item = .{ .type = model_recovery_type, .data = out.written() } }});
    }

    fn appendRecoveryItems(self: *Session, a: Allocator, items: *std.ArrayList(sm.Event), record: types.RecoveryRecordWrite) !void {
        const bytes: []u8 = switch (record) {
            .keep => return,
            .save => |value| try recoveryRecordData(a, value.record),
            .clear => try a.dupe(u8, "{\"record\":null}"),
        };
        try items.append(a, .{ .item = try self.itemAs(a, recovery_type, bytes) });
        if (record != .save) return;
        const try_number = record.save.own_resend_try orelse return;
        try items.append(a, .{ .item = try self.itemAs(a, own_resend_type, try a.print("{{\"try\":{d}}}", .{try_number})) });
    }

    pub fn ranOnlyIn(self: *Session, workspace: []const u8) !bool {
        return self.handle.ranOnlyIn(self.alloc, workspace);
    }

    pub const PendingAcceptedImage = struct {
        id: usize,
        path: []u8,
        media_type: []u8,
        snapshot_path: []u8,
        snapshot_sha256: []u8,

        pub fn deinit(self: PendingAcceptedImage, alloc: Allocator) void {
            alloc.free(self.path);
            alloc.free(self.media_type);
            alloc.free(self.snapshot_path);
            alloc.free(self.snapshot_sha256);
        }
    };

    pub const PendingAcceptedInputs = struct {
        ids: []u64,
        texts: [][]u8,
        images: [][]PendingAcceptedImage,
        unreadable_ids: []u64 = &.{},

        pub fn deinit(self: *PendingAcceptedInputs, alloc: Allocator) void {
            for (self.texts) |t| alloc.free(t);
            alloc.free(self.texts);
            for (self.images) |list| {
                for (list) |img| img.deinit(alloc);
                alloc.free(list);
            }
            alloc.free(self.images);
            alloc.free(self.ids);
            alloc.free(self.unreadable_ids);
            self.* = undefined;
        }
    };

    pub fn recordInputAccepted(self: *Session, text: []const u8) !u64 {
        return self.recordInputAcceptedWithImages(text, &.{});
    }

    pub fn recordInputAcceptedWithImages(
        self: *Session,
        text: []const u8,
        images: []const types.ImageAttachment,
    ) !u64 {
        if (comptime !durable_sessions_enabled) return 0;
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        const known_last_seq = blk: {
            self.host.write_lock.lockUncancelable(io_mod.getIo());
            defer self.host.write_lock.unlock(io_mod.getIo());
            break :blk self.last_seq;
        };
        const next_from_seq = std.math.add(u64, known_last_seq, 1) catch return error.InvalidArgument;
        const input_id = @max(self.next_input_id, next_from_seq);

        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const a = arena.allocator();
        const image_refs = try buildAcceptedImageRefs(a, images);

        if (text.len > max_inline_piece_bytes) {
            if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidArgument;
            if (self.handle.putBlob(text)) |hash| {
                const refs = [_][]const u8{&hash};
                _ = try self.write(&.{.{ .input_accepted = .{
                    .id = input_id,
                    .text = try blobRefData(a, &hash),
                    .blobs = &refs,
                    .images = image_refs,
                } }});
                self.next_input_id = input_id +| 1;
                return input_id;
            } else |err| switch (err) {
                error.InvalidTransition => {},
                else => return err,
            }
        }
        _ = try self.write(&.{.{ .input_accepted = .{
            .id = input_id,
            .text = text,
            .images = image_refs,
        } }});
        self.next_input_id = input_id +| 1;
        return input_id;
    }

    fn buildAcceptedImageRefs(
        a: Allocator,
        images: []const types.ImageAttachment,
    ) ![]const sm.Body.InputAcceptedImage {
        if (images.len == 0) return &.{};
        var refs: std.ArrayList(sm.Body.InputAcceptedImage) = .empty;
        for (images) |img| {
            const snap_path = img.snapshot_path orelse {
                debug_trace.logf("session", "event=input_accepted_image_skipped id={d} reason=no_snapshot_path", .{img.id});
                continue;
            };
            const snap_sha = img.snapshot_sha256 orelse {
                debug_trace.logf("session", "event=input_accepted_image_skipped id={d} reason=no_snapshot_sha256", .{img.id});
                continue;
            };
            if (img.id == 0 or img.path.len == 0 or img.media_type.len == 0) continue;
            try refs.append(a, .{
                .id = img.id,
                .path = img.path,
                .media_type = img.media_type,
                .snapshot_path = snap_path,
                .snapshot_sha256 = snap_sha,
            });
        }
        return refs.items;
    }

    pub fn recordInputWithdrawn(self: *Session, input_id: u64) !void {
        if (comptime !durable_sessions_enabled) return;
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        _ = try self.write(&.{.{ .input_withdrawn = .{ .id = input_id } }});
    }

    pub fn recordInputsWithdrawn(self: *Session, ids: []const u64) !void {
        if (comptime !durable_sessions_enabled) return;
        if (ids.len == 0) return;
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const events = try arena.allocator().alloc(sm.Event, ids.len);
        for (ids, events) |input_id, *event| event.* = .{ .input_withdrawn = .{ .id = input_id } };
        _ = try self.write(events);
    }

    pub fn pendingInputsReader(self: *Session) PendingInputsReader {
        if (comptime !durable_sessions_enabled) {
            return .{
                .store = self.store,
                .host = self.host,
                .up_to_seq = null,
            };
        }
        BlobHost.retain(self.host);
        return .{
            .store = self.store,
            .host = self.host,
            .up_to_seq = self.opened_last_seq,
        };
    }

    pub fn pendingAcceptedInputs(self: *Session, alloc: Allocator) !PendingAcceptedInputs {
        if (comptime !durable_sessions_enabled) return .{};
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        return scanPendingAcceptedInputs(self.source(), alloc, null, null);
    }

    fn scanPendingAcceptedInputs(
        src: Source,
        alloc: Allocator,
        up_to_seq: ?u64,
        cancel_requested: ?*const std.atomic.Value(bool),
    ) !PendingAcceptedInputs {
        if (comptime !durable_sessions_enabled) return .{};
        const AcceptedItem = struct {
            id: u64,
            text: ?[]u8 = null,
            images: []PendingAcceptedImage = &.{},
            unreadable_err: ?anyerror = null,
        };
        var accepted: std.ArrayList(AcceptedItem) = .empty;
        var moved = false;
        errdefer if (!moved) {
            for (accepted.items) |item_entry| {
                if (item_entry.text) |t| alloc.free(t);
                for (item_entry.images) |img| img.deinit(alloc);
                alloc.free(item_entry.images);
            }
            accepted.deinit(alloc);
        };
        var settled: std.AutoHashMapUnmanaged(u64, void) = .empty;
        defer settled.deinit(alloc);

        var from: sm.From = .start;
        while (true) {
            if (cancel_requested) |flag| {
                if (flag.load(.acquire)) return error.PendingInputRestoreCancelled;
            }
            var page = try src.readTo(alloc, from, .forward, replay_page_lines);
            defer page.deinit();
            var reached_limit = false;
            for (page.entries) |entry| {
                if (up_to_seq) |limit| {
                    if (entry.seq > limit) {
                        reached_limit = true;
                        break;
                    }
                }
                const body = entry.body orelse continue;
                switch (body) {
                    .input_accepted => |a| {
                        if (acceptedInputText(src, alloc, a)) |copy| {
                            if (dupePendingAcceptedImages(alloc, a.images)) |imgs| {
                                accepted.append(alloc, .{ .id = a.id, .text = copy, .images = imgs }) catch |append_err| {
                                    alloc.free(copy);
                                    for (imgs) |img| img.deinit(alloc);
                                    alloc.free(imgs);
                                    return append_err;
                                };
                            } else |err| {
                                alloc.free(copy);
                                switch (err) {
                                    error.InvalidSessionFormat => try accepted.append(alloc, .{ .id = a.id, .unreadable_err = err }),
                                    else => return err,
                                }
                            }
                        } else |err| switch (err) {
                            error.InvalidSessionFormat => try accepted.append(alloc, .{ .id = a.id, .unreadable_err = err }),
                            else => return err,
                        }
                    },
                    .input_delivered, .input_withdrawn => |r| {
                        try settled.put(alloc, r.id, {});
                    },
                    else => {},
                }
            }
            if (reached_limit) break;
            if (page.damaged) return error.Corrupt;
            from = .{ .at = page.next orelse break };
        }

        var pending_count: usize = 0;
        var unreadable_count: usize = 0;
        for (accepted.items) |item_entry| {
            if (settled.contains(item_entry.id)) continue;
            if (item_entry.text != null) {
                pending_count += 1;
            } else {
                unreadable_count += 1;
            }
        }
        const ids = try alloc.alloc(u64, pending_count);
        errdefer alloc.free(ids);
        const texts = try alloc.alloc([]u8, pending_count);
        errdefer alloc.free(texts);
        const images_out = try alloc.alloc([]PendingAcceptedImage, pending_count);
        errdefer alloc.free(images_out);
        const unreadable_ids = try alloc.alloc(u64, unreadable_count);
        moved = true;

        var out: usize = 0;
        var bad_out: usize = 0;
        for (accepted.items) |item_entry| {
            if (settled.contains(item_entry.id)) {
                if (item_entry.text) |t| alloc.free(t);
                for (item_entry.images) |img| img.deinit(alloc);
                alloc.free(item_entry.images);
            } else if (item_entry.text) |t| {
                ids[out] = item_entry.id;
                texts[out] = t;
                images_out[out] = item_entry.images;
                out += 1;
            } else {
                const err = item_entry.unreadable_err orelse error.InvalidSessionFormat;
                debug_trace.logf("session", "event=accepted_input_unreadable id={d} err={s}", .{ item_entry.id, @errorName(err) });
                unreadable_ids[bad_out] = item_entry.id;
                bad_out += 1;
            }
        }
        accepted.deinit(alloc);
        return .{
            .ids = ids,
            .texts = texts,
            .images = images_out,
            .unreadable_ids = unreadable_ids,
        };
    }

    fn dupePendingAcceptedImages(
        alloc: Allocator,
        refs: []const sm.Body.InputAcceptedImage,
    ) ![]PendingAcceptedImage {
        if (refs.len == 0) return &.{};
        const out = try alloc.alloc(PendingAcceptedImage, refs.len);
        var built: usize = 0;
        errdefer {
            for (out[0..built]) |img| img.deinit(alloc);
            alloc.free(out);
        }
        for (refs) |ref| {
            const img_id = std.math.cast(usize, ref.id) orelse return error.InvalidSessionFormat;
            const path = try alloc.dupe(u8, ref.path);
            errdefer alloc.free(path);
            const media_type = try alloc.dupe(u8, ref.media_type);
            errdefer alloc.free(media_type);
            const snapshot_path = try alloc.dupe(u8, ref.snapshot_path);
            errdefer alloc.free(snapshot_path);
            const snapshot_sha256 = try alloc.dupe(u8, ref.snapshot_sha256);
            out[built] = .{
                .id = img_id,
                .path = path,
                .media_type = media_type,
                .snapshot_path = snapshot_path,
                .snapshot_sha256 = snapshot_sha256,
            };
            built += 1;
        }
        return out;
    }

    fn acceptedInputText(src: Source, alloc: Allocator, accepted: sm.Body.InputAccepted) ![]u8 {
        if (blobRefOf(accepted.text)) |hash| {
            const listed = for (accepted.blobs) |ref| {
                if (std.mem.eql(u8, ref, hash)) break true;
            } else false;
            if (listed) {
                return src.store.manager.getBlob(alloc, src.id, hash) catch |err| switch (err) {
                    error.NotFound, error.Corrupt => {
                        debug_trace.logf("session", "event=sessions_v2_blob_unreadable session={s} err={s}", .{ src.id, @errorName(err) });
                        return error.InvalidSessionFormat;
                    },
                    else => |e| return e,
                };
            }
        }
        return alloc.dupe(u8, accepted.text);
    }

    pub fn interruptedRequest(self: *Session) !?InterruptedRequest {
        var state = try self.handle.state(self.alloc);
        defer state.deinit(self.alloc);
        if (state.last_interrupted == null or state.open_turn != null) return null;
        var found: InterruptedRequest = .{ .record = null, .saved_ms = 0 };
        var record_seen = false;
        var has_prompt = false;
        var marked_closed = false;
        var yield_scan: YieldScan = .{};
        var newest_end: ?sm.Body.Interrupted = null;
        var passing: ?u64 = null;
        var stopped: ?sm.Body.Interrupted = null;
        var from: sm.From = .end;
        scan: while (true) {
            var page = try self.source().readTo(self.alloc, from, .backward, replay_page_lines);
            defer page.deinit();
            for (page.entries) |entry| {
                const body = entry.body orelse continue;
                if (stopped == null) {
                    if (passing) |turn| {
                        if (body == .turn_started and body.turn_started.turn == turn) passing = null;
                        continue;
                    }
                    if (newest_end) |ended| {
                        newest_end = null;
                        if (body == .item and std.mem.eql(u8, body.item.type, superseded_type)) {
                            passing = ended.turn;
                            continue;
                        }
                        switch (ended.reason) {
                            .crash, .closed => {},
                            .cancel, .failed => return null,
                        }
                        stopped = ended;
                    } else switch (body) {
                        .turn_interrupted => |ended| {
                            newest_end = ended;
                            continue;
                        },
                        .turn_committed, .turn_started => return null,
                        else => continue,
                    }
                }
                switch (body) {
                    .turn_started => |started| if (started.turn == stopped.?.turn) break :scan,
                    .item => |piece| {
                        yield_scan.item(piece.type);
                        if (found.saved_ms == 0) found.saved_ms = entry.ts_ms;
                        if (std.mem.eql(u8, piece.type, itemType(.turn_completed).?)) return null;
                        if (std.mem.eql(u8, piece.type, itemType(.user).?)) has_prompt = true;
                        if (std.mem.eql(u8, piece.type, closing_type)) marked_closed = true;
                        if (std.mem.eql(u8, piece.type, continued_type)) {
                            found.crashes = continuedCrashes(page.arena.allocator(), try self.source().pieceData(page.arena.allocator(), piece));
                        }
                        if (record_seen or !std.mem.eql(u8, piece.type, recovery_type)) continue;
                        record_seen = true;
                        found.saved_ms = entry.ts_ms;
                        found.record = parseRecoveryRecord(try self.source().pieceData(page.arena.allocator(), piece));
                    },
                    else => {},
                }
            }
            from = .{ .at = page.next orelse break };
        }
        if (!has_prompt) return null;
        found.yielded = yield_scan.yielded();
        const clean_close = if (found.record) |record| recovery_rules.closedCleanly(record) else false;
        const closed = stopped.?.reason == .closed or marked_closed or clean_close;
        const stop: recovery_rules.Stop = if (found.yielded) .yield else if (closed) .close else .crash;
        found.crashes = recovery_rules.crashesAfter(found.crashes, stop);
        return found;
    }

    pub const InterruptedRequest = struct {
        record: ?[32]u8,
        saved_ms: u64,
        yielded: bool = false,
        crashes: u8 = 0,
    };

    pub const Running = struct {
        calls: []const types.ToolCall = &.{},
        assistant: ?[]const u8 = null,
    };

    fn saveRunning(self: *Session, a: Allocator, running: Running) !void {
        var batch: std.ArrayList(sm.Event) = .empty;
        var ids: std.ArrayList([]const u8) = .empty;
        for (running.calls) |call| {
            if (self.isRunning(call.id)) continue;
            const bytes = try encodePiece(a, .{ .tool_call = conversationToolCall(call) });
            try batch.append(a, .{ .item = try self.itemAs(a, running_type, bytes) });
            try ids.append(a, call.id);
        }
        if (batch.items.len == 0) return;
        const text = running.assistant orelse "";
        if (text.len > 0) {
            const bytes = try encodePiece(a, .{ .assistant = .{ .text = text } });
            try batch.insert(a, 0, .{ .item = try self.itemAs(a, running_assistant_type, bytes) });
        }
        _ = try self.write(batch.items);
        try self.running.ensureUnusedCapacity(self.alloc, ids.items.len);
        for (ids.items) |call_id| self.running.appendAssumeCapacity(try self.alloc.dupe(u8, call_id));
    }

    fn isRunning(self: *const Session, call_id: []const u8) bool {
        return containsId(self.running.items, call_id);
    }

    fn withResultFiles(self: *Session, a: Allocator, execution: types.ExecutionMemory) !types.ExecutionMemory {
        var copy = execution;
        copy.tool_steps = try a.dupe(types.ToolExecutionStep, execution.tool_steps);
        for (copy.tool_steps) |*step| {
            step.tool_results = try a.dupe(types.PersistedToolResult, step.tool_results);
            for (step.tool_results) |*result| {
                if (result.preview == null) result.preview = try result_store.previewText(a, result.output, result_store.preview_bytes);
                if (result.output_handle != null) continue;
                const handle = self.stored_results.get(result.tool_call_id) orelse blk: {
                    const stored = try result_store.storeLargeResultManaged(self.alloc, try self.capabilityLocked(), result.tool_call_id, result.tool_name, result.output);
                    errdefer self.alloc.free(stored);
                    const key = try self.alloc.dupe(u8, result.tool_call_id);
                    errdefer self.alloc.free(key);
                    try self.stored_results.put(self.alloc, key, stored);
                    break :blk stored;
                };
                result.output_handle = try a.dupe(u8, handle);
                result.stored_output_bytes = result.output.len;
            }
        }
        return copy;
    }

    fn writePieces(self: *Session, a: Allocator, events: []const Event, encoded: []const []u8, tail: []const sm.Event, author: types.MessageAuthor, opener: u64) !void {
        const reviews = try a.alloc(?[]u8, events.len);
        for (events, reviews) |event, *review| review.* = try encodeFileReview(a, event);
        const displays = try a.alloc(?[]u8, events.len);
        for (events, displays) |event, *display| display.* = try encodeToolDisplayOutput(a, event);
        var batch: std.ArrayList(sm.Event) = .empty;
        if (!self.turn_open) {
            try batch.append(a, .turn_started);
            if (self.continues_yielded) try batch.append(a, try continuedItem(a, self.continued_extends, self.continued_crashes));
            try self.appendHeldStarts(a, &batch, opener);
            const needs_blob = for (encoded, reviews, displays) |bytes, review, display| {
                if (bytes.len > max_inline_piece_bytes) break true;
                if (review) |data| if (data.len > max_inline_piece_bytes) break true;
                if (display) |data| if (data.len > max_inline_piece_bytes) break true;
            } else false;
            if (needs_blob) {
                _ = try self.write(batch.items);
                self.startedTurn(opener);
                batch.clearRetainingCapacity();
            }
        }
        for (events, encoded, reviews, displays) |event, bytes, review, display| {
            if (try encodeCancelledCommand(a, event)) |data| {
                try batch.append(a, .{ .item = try self.itemAs(a, cancelled_command_type, data) });
            }
            if (try encodeCancelledWait(a, event)) |data| {
                try batch.append(a, .{ .item = try self.itemAs(a, cancelled_wait_type, data) });
            }
            try batch.append(a, .{ .item = try self.item(a, std.meta.activeTag(event), bytes) });
            if (comptime durable_sessions_enabled) {
                switch (event) {
                    .user => |u| if (u.input_id) |input_id| try batch.append(a, .{ .input_delivered = .{ .id = input_id } }),
                    .steering => |s| if (s.input_id) |input_id| try batch.append(a, .{ .input_delivered = .{ .id = input_id } }),
                    else => {},
                }
            }
            if (review) |data| try batch.append(a, .{ .item = try self.itemAs(a, file_review_type, data) });
            if (try encodeSubagentStarted(a, event)) |data| {
                try batch.append(a, .{ .item = try self.itemAs(a, subagent_started_type, data) });
            }
            if (try encodeOpenedRecord(a, event)) |data| {
                try batch.append(a, .{ .item = try self.itemAs(a, opened_record_type, data) });
            }
            if (display) |data| {
                try batch.append(a, .{ .item = try self.itemAs(a, tool_display_output_type, data) });
            }
            if (event == .user and author != .user) {
                try batch.append(a, .{ .item = try self.itemAs(a, author_type, try encodeAuthor(a, author)) });
            }
            if (try takenReportData(a, event, author)) |data| {
                try batch.append(a, .{ .item = try self.itemAs(a, child_report_type, data) });
            }
        }
        try batch.appendSlice(a, tail);
        if (batch.items.len == 0) return;
        _ = try self.write(batch.items);
        if (!self.turn_open) self.startedTurn(opener);
    }

    fn startedTurn(self: *Session, opener: u64) void {
        self.last_turn += 1;
        self.turn_open = true;
        self.turn_closing_marked = false;
        registerOpenTurn(self);
        self.turn_token = opener;
        self.open_extends = self.continues_yielded and self.continued_extends;
        self.open_continued = self.continues_yielded;
        self.open_cut_copy = false;
        self.continues_yielded = false;
        if (opener != 0) self.markStartsWritten(opener);
    }

    fn markStartsWritten(self: *Session, opener: u64) void {
        for (self.captures.items) |*capture| {
            if (capture.turn == opener and capture.place == .start) capture.written = true;
        }
    }

    fn continuedItem(a: Allocator, extends: bool, crashes: u8) !sm.Event {
        if (crashes == 0) return .{ .item = .{ .type = continued_type, .data = if (extends) continued_extends_data else "{}" } };
        const data = if (extends)
            try a.print("{{\"extends\":true,\"crashes\":{d}}}", .{crashes})
        else
            try a.print("{{\"crashes\":{d}}}", .{crashes});
        return .{ .item = .{ .type = continued_type, .data = data } };
    }

    fn baseIdentities(self: *Session, base: types.ExecutionMemory) !std.ArrayList(PieceIdentity) {
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const a = arena.allocator();
        var events: std.ArrayList(Event) = .empty;
        session_event.appendExecutionConversationEvents(a, &events, try self.withResultFiles(a, base)) catch |err| switch (err) {
            error.ConversationArtifactRequired => {},
            else => return err,
        };
        var identities: std.ArrayList(PieceIdentity) = .empty;
        errdefer {
            freePieceIdentities(self.alloc, identities.items);
            identities.deinit(self.alloc);
        }
        for (events.items) |event| {
            const identity = try pieceIdentity(self.alloc, event);
            errdefer if (identity.call_id) |call_id| self.alloc.free(call_id);
            try identities.append(self.alloc, identity);
        }
        return identities;
    }

    fn clearContinuedBase(self: *Session) void {
        freePieceIdentities(self.alloc, self.continued_base.items);
        self.continued_base.clearRetainingCapacity();
        self.continued_extends = false;
    }

    fn continuedSkip(self: *Session, events: []const Event) !usize {
        const base = self.continued_base.items;
        if (base.len == 0) return 0;
        if (events.len >= 1 + base.len and samePieces(events[1 .. 1 + base.len], base)) {
            debug_trace.logf("session", "event=sessions_v2_continued_extends session={s} base={d} written={d}", .{ self.id(), base.len, events.len - base.len });
            return base.len;
        }
        debug_trace.logf("session", "event=sessions_v2_continued_mismatch session={s} base={d} events={d} dropped=base_copy", .{ self.id(), base.len, events.len });
        if (self.turn_open) try self.supersedeOpenTurn("continued_mismatch");
        self.clearContinuedBase();
        self.continues_yielded = true;
        return 0;
    }

    fn importFramed(self: *Session, a: Allocator, events: []const Event, open: bool) !void {
        const all = if (open) try std.mem.concat(a, Event, &.{ events, &.{.{ .interrupted = .{ .reason = .failed } }} }) else events;
        try self.importTurn(a, all, .user);
    }

    fn importWhole(self: *Session, a: Allocator, turn: types.HistoryTurn) !void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        var copy = turn;
        const stores = switch (copy) {
            .assistant => |entry| storesBodies(entry.execution),
            .interrupted => |entry| storesBodies(entry.execution),
            .compacted_summary => return error.InvalidConversationFrame,
        };
        if (stores) try self.openTurnLocked(0);
        try session_log.externalizeConversationTurnResults(a, &copy, try self.capabilityLocked());
        var events: std.ArrayList(Event) = .empty;
        try session_event.appendHistoryTurnConversationEvents(a, &events, copy);
        try self.importTurn(a, events.items, openingAuthor(copy));
    }

    fn saveImportedImages(self: *Session, events: []const Event) !void {
        for (events) |event| switch (event) {
            .user => |user| for (user.images) |image| {
                const bytes = image.inline_data orelse continue;
                const digest = image.snapshot_sha256 orelse continue;
                _ = self.savePromptImageLocked(bytes, digest) catch |err| {
                    if (err == error.OutOfMemory) return error.OutOfMemory;
                    debug_trace.logf("session", "event=sessions_v2_prompt_image_inline session={s} image={d} reason={s}", .{ self.id(), image.id, @errorName(err) });
                    continue;
                };
            },
            else => {},
        };
    }

    fn importTurn(self: *Session, a: Allocator, turn_events: []const Event, author: types.MessageAuthor) !void {
        if (turn_events.len < 2) return error.InvalidConversationFrame;
        const events = try a.dupe(Event, turn_events);
        try self.saveImportedImages(events);
        const encoded = try a.alloc([]u8, events.len);
        for (events, encoded) |event, *bytes| bytes.* = try self.encodeEvent(a, event);
        const end: sm.Event = switch (events[events.len - 1]) {
            .turn_completed => .turn_committed,
            .interrupted => |interruption| .{ .turn_interrupted = switch (interruption.reason) {
                .cancelled => .cancel,
                .failed => .failed,
            } },
            else => return error.InvalidConversationFrame,
        };
        try self.writePieces(a, events, encoded, &.{end}, author, 0);
        self.turn_open = false;
        unregisterOpenTurn(self);
        self.open_extends = false;
        self.open_continued = false;
        self.open_cut_copy = false;
        self.turn_token = 0;
    }

    fn dropImport(self: *Session) void {
        self.host.detach();
        self.handle.release();
        self.destroyInner();
    }

    fn streamedPrefix(self: *Session, encoded: []const []u8, phase: StreamPhase, results: usize) !usize {
        if (self.turn_open and self.turn_stale) try self.supersedeOpenTurn("failed_turn");
        const streamed = self.streamed.items;
        const held = if (self.turn_open) streamed.len else 0;
        const reparsed: ?usize = if (self.turn_open) reparsedPrefix(self.alloc, streamed, encoded) else 0;
        debug_trace.logf("session", "event=sessions_v2_stream session={s} phase={s} held={d} kept={d} results={d} reparsed={d}", .{
            self.id(), @tagName(phase), held, if (reparsed != null) held else 0, results, reparsed orelse 0,
        });
        if (!self.turn_open) return 0;
        if (reparsed != null) return streamed.len;
        debug_trace.logf("session", "event=sessions_v2_stream_mismatch session={s} streamed={d} final={d} dropped=stale_turn", .{ self.id(), streamed.len, encoded.len });
        try self.supersedeOpenTurn("stream_mismatch");
        return 0;
    }

    pub fn dropOpenTurn(self: *Session, reason: []const u8) !void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        try self.dropOpenTurnLocked(reason);
    }

    fn dropOpenTurnLocked(self: *Session, reason: []const u8) !void {
        if (!self.turn_open) return;
        const token = self.turn_token;
        const dropped = self.droppedCaptureCounts(token);
        try self.supersedeOpenTurn(reason);
        if (token != 0) {
            self.logDroppedCaptures("dropped_turn", dropped);
            self.clearCapturesOf(token);
            if (self.capture_turn == token) self.capture_turn = 0;
            if (self.ended_turn == token) self.ended_turn = 0;
        }
        self.continues_yielded = false;
    }

    fn supersedeOpenTurn(self: *Session, reason: []const u8) !void {
        debug_trace.logf("session", "event=sessions_v2_turn_superseded session={s} reason={s}", .{ self.id(), reason });
        const continuation = self.open_continued;
        _ = try self.write(&.{
            .{ .item = .{ .type = superseded_type, .data = "{}" } },
            .{ .turn_interrupted = .failed },
        });
        self.supersedes += 1;
        self.turn_open = false;
        unregisterOpenTurn(self);
        self.turn_stale = false;
        self.open_extends = false;
        self.open_continued = false;
        self.open_cut_copy = false;
        self.turn_token = 0;
        self.clearStreamed();
        for (self.captures.items) |*capture| capture.written = false;
        if (continuation) {
            self.clearContinuedBase();
            self.continues_yielded = true;
        }
    }

    fn item(self: *Session, a: Allocator, kind: PieceKind, bytes: []u8) !sm.Piece {
        return self.itemAs(a, itemType(kind) orelse return error.InvalidConversationFrame, bytes);
    }

    fn itemAs(self: *Session, a: Allocator, item_type: []const u8, bytes: []u8) !sm.Piece {
        if (bytes.len <= max_inline_piece_bytes) return .{ .type = item_type, .data = bytes };
        const hash = try self.handle.putBlob(bytes);
        const hash_copy = try a.dupe(u8, &hash);
        const refs = try a.alloc([]const u8, 1);
        refs[0] = hash_copy;
        return .{
            .type = item_type,
            .data = try blobRefData(a, hash_copy),
            .blobs = refs,
        };
    }

    pub fn commitCompaction(
        self: *Session,
        summary: types.CompactedSummaryHistoryTurn,
        active_prefix: bool,
        retained_from: ?types.ContextHistoryCut,
    ) !void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const cut = retained_from orelse types.ContextHistoryCut{ .turns = self.turn_numbers.items.len };
        const first_kept = turnSlot(self.turn_numbers.items, cut.turns);
        var keep_from: ?u64 = null;
        var cut_turn = false;
        for (self.turn_numbers.items[first_kept..], 0..) |number, slot| {
            if (number) |n| {
                keep_from = n;
                cut_turn = slot == 0;
                break;
            }
        }
        const keeps_history = keep_from != null;
        if (keep_from == null and active_prefix and self.turn_open and !self.turn_stale) {
            keep_from = if (self.open_extends) self.continued_from orelse self.last_turn else self.last_turn;
            cut_turn = true;
        }
        const trim: Trim = if (!cut_turn) .{} else if (self.trim.turn == keep_from) .{
            .turn = keep_from,
            .tool_steps = self.trim.tool_steps + cut.tool_steps,
            .steering = self.trim.steering + cut.steering,
        } else .{ .turn = keep_from, .tool_steps = cut.tool_steps, .steering = cut.steering };
        if (trim.tool_steps != 0 or trim.steering != 0) {
            debug_trace.logf("session", "event=sessions_v2_compaction_cut session={s} turn={?d} tool_steps={d} steering={d}", .{ self.id(), trim.turn, trim.tool_steps, trim.steering });
        }
        const data: CompactedData = .{
            .summary = .{ .text = summary.summary },
            .removed_turn_count = summary.removed_turn_count,
            .compaction_count = summary.compaction_count,
            .keep_from_turn = keep_from,
            .keep_tool_steps = trim.tool_steps,
            .keep_steering = trim.steering,
        };
        _ = try self.write(&.{.{ .compacted = try jsonValue(arena.allocator(), data) }});
        self.trim = if (trim.tool_steps != 0 or trim.steering != 0) trim else .{};
        if (self.continued_from != null and !keeps_history) self.continued_cut = true;
        var kept: std.ArrayList(?u64) = .empty;
        errdefer kept.deinit(self.alloc);
        try kept.append(self.alloc, null);
        try kept.appendSlice(self.alloc, self.turn_numbers.items[first_kept..]);
        self.turn_numbers.deinit(self.alloc);
        self.turn_numbers = kept;
    }

    fn turnSlot(numbers: []const ?u64, turn: usize) usize {
        var seen: usize = 0;
        for (numbers, 0..) |number, slot| {
            if (number == null) continue;
            if (seen == turn) return slot;
            seen += 1;
        }
        return numbers.len;
    }

    pub fn setPreferences(self: *Session, preferences: session_codec.DurableSessionPreferences) !void {
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        _ = try self.write(&.{.{ .set = .{ .key = .prefs, .value = try encodePreferences(arena.allocator(), preferences, self.instructions) } }});
    }

    pub fn children(self: *Session, alloc: Allocator) ![]Child {
        var scratch = std.heap.ArenaAllocator.init(alloc);
        defer scratch.deinit();
        const state = try self.handle.state(scratch.allocator());
        return childrenOf(alloc, &state);
    }

    pub fn forkChildren(self: *Session, alloc: Allocator, before_turn: u64) ![]Child {
        if (before_turn == 0) return error.InvalidForkPoint;
        var state = try self.store.manager.stateAt(self.id(), .{ .turn = before_turn - 1 });
        defer state.deinit(self.store.manager.gpa);
        return childrenOf(alloc, &state);
    }

    fn childrenOf(alloc: Allocator, state: *const sm.State) ![]Child {
        const out = try alloc.alloc(Child, state.children.items.len);
        var built: usize = 0;
        errdefer {
            for (out[0..built]) |child| freeChild(alloc, child);
            alloc.free(out);
        }
        for (state.children.items) |child| {
            const id_copy = try alloc.dupe(u8, child.id);
            errdefer alloc.free(id_copy);
            const work_copy = try alloc.dupe(u8, child.work_id);
            errdefer alloc.free(work_copy);
            const spawn_copy = if (child.spawn_data) |data| try alloc.dupe(u8, data) else null;
            errdefer if (spawn_copy) |data| alloc.free(data);
            out[built] = .{
                .id = id_copy,
                .work_id = work_copy,
                .open = child.open,
                .outcome = child.outcome,
                .spawn_data = spawn_copy,
                .finish_data = if (child.finish_data) |data| try alloc.dupe(u8, data) else null,
                .seq = child.seq,
            };
            built += 1;
        }
        return out;
    }

    pub fn appendChildLines(self: *Session, lines: []const ChildLine) !void {
        if (lines.len == 0) return;
        const events = try self.alloc.alloc(sm.Event, lines.len);
        defer self.alloc.free(events);
        for (lines, events) |line, *event| event.* = switch (line) {
            .spawned => |spawned| .{ .child_spawned = .{ .child = spawned.child, .work_id = spawned.work_id, .data = spawned.data } },
            .finished => |finished| .{ .child_finished = .{ .child = finished.child, .work_id = finished.work_id, .outcome = finished.outcome, .data = finished.data } },
        };
        _ = try self.write(events);
    }

    pub fn setPermissions(self: *Session, state: session_permission_state.State) !void {
        const value = try session_codec.encodePermissionState(self.alloc, state);
        defer self.alloc.free(value);
        _ = try self.write(&.{.{ .set = .{ .key = .permissions, .value = value } }});
    }

    pub fn clientPrompt(self: *Session, alloc: Allocator) !?[]u8 {
        var scratch = std.heap.ArenaAllocator.init(self.alloc);
        defer scratch.deinit();
        const sa = scratch.allocator();
        const raw = (try self.handle.state(sa)).client_prompt orelse return null;
        return try alloc.dupe(u8, try decodeSavedText(sa, raw));
    }

    pub fn setClientPrompt(self: *Session, text: []const u8) !void {
        var scratch = std.heap.ArenaAllocator.init(self.alloc);
        defer scratch.deinit();
        try self.putSetting(scratch.allocator(), .client_prompt, try jsonString(scratch.allocator(), text));
    }

    pub fn toolIdentities(self: *Session, alloc: Allocator) !?[]u8 {
        var scratch = std.heap.ArenaAllocator.init(self.alloc);
        defer scratch.deinit();
        const raw = (try self.handle.state(scratch.allocator())).tool_identities orelse return null;
        return try alloc.dupe(u8, raw);
    }

    pub fn setToolIdentities(self: *Session, record_json: []const u8) !void {
        var scratch = std.heap.ArenaAllocator.init(self.alloc);
        defer scratch.deinit();
        try self.putSetting(scratch.allocator(), .tool_identities, record_json);
    }

    fn putSetting(self: *Session, sa: Allocator, key: sm.SetKey, value: []const u8) !void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        const state = try self.handle.state(sa);
        const current = switch (key) {
            .client_prompt => state.client_prompt,
            .tool_identities => state.tool_identities,
            else => unreachable,
        };
        if (current) |stored| if (std.mem.eql(u8, stored, value)) return;
        _ = try self.write(&.{.{ .set = .{ .key = key, .value = value } }});
    }

    pub fn recordUsage(self: *Session, reply: types.Usage) !void {
        if (std.meta.eql(reply, types.Usage{})) return;
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        var scratch = std.heap.ArenaAllocator.init(self.alloc);
        defer scratch.deinit();
        const sa = scratch.allocator();
        var total = self.usage orelse try self.savedUsage(sa);
        total.add(reply);
        const value = try std.json.Stringify.valueAlloc(sa, total, .{});
        _ = try self.write(&.{.{ .set = .{ .key = .usage, .value = value } }});
        self.usage = total;
    }

    fn savedUsage(self: *Session, sa: Allocator) !types.Usage {
        const raw = (try self.handle.state(sa)).usage orelse return .{};
        return decodeUsage(sa, raw) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => {
                debug_trace.logf("session", "event=sessions_v2_usage_reset session={s} reason={s} dropped=saved_usage", .{ self.id(), @errorName(err) });
                return .{};
            },
        };
    }

    pub fn rename(self: *Session, title: []const u8) !void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        const value = try jsonString(self.alloc, title);
        defer self.alloc.free(value);
        _ = try self.write(&.{.{ .set = .{ .key = .title, .value = value } }});
        self.titled = true;
    }

    pub fn installGeneratedTitle(self: *Session, history: []const types.HistoryTurn, title: []const u8) !bool {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const a = arena.allocator();
        var state = try self.handle.state(a);
        defer state.deinit(a);
        if (state.title) |raw| {
            const current = try decodeSavedText(a, raw);
            var display = try session_display_metadata.deriveFromHistory(a, history);
            defer display.deinit(a);
            if (!display.present or !std.mem.eql(u8, current, display.title)) {
                debug_trace.logf("session", "event=title_generation_apply result=dropped reason=user_title_present", .{});
                return false;
            }
        }
        _ = try self.write(&.{.{ .set = .{ .key = .title, .value = try jsonString(a, title) } }});
        self.titled = true;
        return true;
    }

    pub fn restore(self: *Session, alloc: Allocator) !Restored {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        var scratch = std.heap.ArenaAllocator.init(alloc);
        defer scratch.deinit();
        const sa = scratch.allocator();
        const state = try self.handle.state(sa);
        self.last_turn = state.last_turn;
        self.turn_numbers.clearRetainingCapacity();
        var restored = try restoreFrom(self.source(), alloc, sa, state, .{ .alloc = self.alloc, .list = &self.turn_numbers, .trim = &self.trim });
        errdefer restored.deinit(alloc);
        if (self.first_title) |value| self.alloc.free(value);
        self.first_title = null;
        if (self.root and state.title == null) {
            if (try deriveTitle(sa, restored.history)) |title| self.first_title = try self.alloc.dupe(u8, title);
        }
        if (state.language != null) {
            const owned = try self.alloc.dupe(u8, restored.language.view());
            if (self.language) |old| self.alloc.free(old);
            self.language = owned;
        }
        return restored;
    }

    pub fn visitHistory(self: *Session, alloc: Allocator, visitor: anytype) !void {
        var sink: VisitorSink(@TypeOf(visitor), .skip) = .{ .alloc = alloc, .visitor = visitor };
        try replay(self.source(), alloc, alloc, .start, null, ReplaySink.init(&sink));
    }

    const AtSummary = enum {
        skip,
        end_cycle,
    };

    fn VisitorSink(comptime Visitor: type, comptime at_summary: AtSummary) type {
        return struct {
            alloc: Allocator,
            visitor: Visitor,
            turns: usize = 0,

            fn turn(sink: *@This(), value: types.HistoryTurn, _: ?u64) !void {
                defer types.freeHistoryTurn(sink.alloc, value);
                sink.turns += 1;
                try sink.visitor.append(value);
            }

            fn summary(_: *@This(), _: []const u8) !void {
                switch (at_summary) {
                    .skip => {},
                    .end_cycle => return error.CycleEnd,
                }
            }
        };
    }

    pub fn visitHistorySinceCompaction(self: *Session, alloc: Allocator, visitor: anytype) !bool {
        var scratch = std.heap.ArenaAllocator.init(alloc);
        defer scratch.deinit();
        const state = try self.handle.state(scratch.allocator());
        var sink: VisitorSink(@TypeOf(visitor), .skip) = .{ .alloc = alloc, .visitor = visitor };
        const offset = state.compaction_offset orelse {
            try replay(self.source(), alloc, alloc, .start, null, ReplaySink.init(&sink));
            return false;
        };
        const compaction: sm.Cursor = .{ .offset = offset, .seq = state.last_compaction_seq orelse return error.InvalidSessionFormat };
        try replay(self.source(), alloc, alloc, .{ .at = try self.source().cycleStart(scratch.allocator(), compaction) }, offset, ReplaySink.init(&sink));
        if (sink.turns > 0) return false;
        const previous = (try self.previousCompactionCursor(alloc, compaction)).cursor;
        const from: sm.From = if (previous) |cursor| .{ .at = try self.source().cycleStart(scratch.allocator(), cursor) } else .start;
        try replay(self.source(), alloc, alloc, from, if (previous) |cursor| cursor.offset else null, ReplaySink.init(&sink));
        return sink.turns > 0;
    }

    pub const PreviousCompaction = struct {
        cursor: ?sm.Cursor,
        damaged: bool = false,
    };

    pub fn previousCompactionCursor(self: *Session, alloc: Allocator, before: ?sm.Cursor) !PreviousCompaction {
        const end = before orelse {
            var scratch = std.heap.ArenaAllocator.init(alloc);
            defer scratch.deinit();
            const state = try self.handle.state(scratch.allocator());
            const offset = state.compaction_offset orelse return .{ .cursor = null };
            return .{ .cursor = .{ .offset = offset, .seq = state.last_compaction_seq orelse return error.InvalidSessionFormat } };
        };
        const src = self.source();
        var from: sm.From = .{ .at = end };
        while (true) {
            var page = try src.readTo(alloc, from, .backward, replay_page_lines);
            defer page.deinit();
            for (page.entries) |entry| {
                if (entry.offset >= end.offset) continue;
                if (entry.kind == .compacted) return .{ .cursor = .{ .offset = entry.offset, .seq = entry.seq } };
            }
            if (page.damaged) {
                debug_trace.logf("session", "event=sessions_v2_cycle_scan_damaged session={s} before={d} dropped=older_cycles", .{ src.id, end.offset });
                return .{ .cursor = null, .damaged = true };
            }
            from = .{ .at = page.next orelse return .{ .cursor = null } };
        }
    }

    pub fn cycleReader(self: *Session, alloc: Allocator) !CycleReader {
        const files_path = try alloc.dupe(u8, self.files_path);
        errdefer alloc.free(files_path);
        BlobHost.retain(self.host);
        return .{ .alloc = alloc, .store = self.store, .host = self.host, .files_path = files_path };
    }

    pub fn pendingReportLines(self: *Session, arena: Allocator) !?[]ReportLine {
        if (self.reports_handed_out) return null;
        self.reports_handed_out = true;
        const folded = try self.children(arena);
        if (folded.len == 0) return null;
        return try self.reportLines(arena);
    }

    pub fn reportLines(self: *Session, arena: Allocator) ![]ReportLine {
        const src = self.source();
        var lines: std.ArrayList(ReportLine) = .empty;
        var from: sm.From = .start;
        var fork_seq: u64 = 0;
        while (true) {
            var page = try src.read(arena, from, replay_page_lines);
            defer page.deinit();
            for (page.entries) |entry| {
                const body = entry.body orelse continue;
                if (entry.seq == 1 and body == .session_created) {
                    if (body.session_created.forked_from) |origin| fork_seq = origin.seq;
                }
                if (entry.seq <= fork_seq) continue;
                switch (body) {
                    .child_spawned => |line| try lines.append(arena, .{ .spawned = .{
                        .child = try arena.dupe(u8, line.child),
                        .work_id = try arena.dupe(u8, line.work_id),
                        .data = if (line.data) |data| try arena.dupe(u8, data) else null,
                    } }),
                    .child_finished => |line| try lines.append(arena, .{ .finished = .{
                        .child = try arena.dupe(u8, line.child),
                        .work_id = try arena.dupe(u8, line.work_id),
                        .outcome = line.outcome,
                        .data = if (line.data) |data| try arena.dupe(u8, data) else null,
                    } }),
                    .item => |piece| {
                        if (!std.mem.eql(u8, piece.type, child_report_type)) continue;
                        const data = try src.pieceData(arena, piece);
                        const taken = (try decodeChildReport(arena, data)) orelse {
                            debug_trace.logf("session", "event=sessions_v2_child_report_unreadable session={s}", .{src.id});
                            continue;
                        };
                        try lines.append(arena, .{ .taken = .{ .child = taken.child, .work_id = taken.work_id } });
                    },
                    else => {},
                }
            }
            from = .{ .at = page.next orelse break };
        }
        return lines.toOwnedSlice(arena);
    }

    pub const ForkPoint = struct {
        turn: u64,
        prompt: []u8,
    };

    pub fn forkPoints(self: *Session, alloc: Allocator) ![]ForkPoint {
        const Sink = struct {
            alloc: Allocator,
            points: std.ArrayList(ForkPoint) = .empty,

            fn turn(sink: *@This(), value: types.HistoryTurn, number: ?u64) !void {
                defer types.freeHistoryTurn(sink.alloc, value);
                const user = switch (value) {
                    .assistant => |entry| entry.user,
                    .interrupted => |entry| entry.user,
                    .compacted_summary => return,
                };
                if (user.author == .child) return;
                const prompt = try sink.alloc.dupe(u8, user.text);
                errdefer sink.alloc.free(prompt);
                try sink.points.append(sink.alloc, .{ .turn = number orelse return error.InvalidConversationFrame, .prompt = prompt });
            }

            fn summary(_: *@This(), _: []const u8) !void {}
        };
        var sink: Sink = .{ .alloc = alloc };
        errdefer {
            for (sink.points.items) |point| alloc.free(point.prompt);
            sink.points.deinit(alloc);
        }
        try replay(self.source(), alloc, alloc, .start, null, ReplaySink.init(&sink));
        return sink.points.toOwnedSlice(alloc);
    }

    pub fn freeForkPoints(alloc: Allocator, points: []const ForkPoint) void {
        for (points) |point| alloc.free(point.prompt);
        alloc.free(points);
    }

    pub const Fork = struct {
        before_turn: u64,
        workspace: []const u8,
        host: Host,
        title: ?[]const u8 = null,
        children: []const ChildCopy = &.{},
    };

    pub const ChildCopy = sm.ChildCopy;

    pub fn fork(self: *Session, alloc: Allocator, options: Fork) !*Session {
        if (options.before_turn == 0) return error.InvalidForkPoint;
        io_mod.e2eFailIfDurableMutationAttempted();
        const handle = try self.store.manager.openFork(.{
            .source = self.id(),
            .at = .{ .turn = options.before_turn - 1 },
            .workspace = options.workspace,
            .host = options.host,
            .children = options.children,
        });
        errdefer handle.release();
        const copy = try init(alloc, self.store, handle, false);
        errdefer copy.destroyInner();
        try copy.openMoved();
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const state = try handle.state(arena.allocator());
        copy.last_turn = state.last_turn;
        copy.opened_last_seq = state.last_seq;
        copy.last_seq = state.last_seq;
        if (options.title) |title| try copy.rename(try forkTitle(arena.allocator(), title));
        traceWiring("Fork", copy.id(), "", copy.store.pid);
        return copy;
    }

    pub fn durableState(self: *Session, alloc: Allocator, workspace: []const u8) !Resumed {
        var restored = try self.restore(alloc);
        defer restored.deinit(alloc);
        return resumedOf(alloc, &restored, self.id(), workspace);
    }

    pub const Info = struct {
        title: ?[]u8,
        updated_ms: i64,
    };

    pub fn info(self: *Session, alloc: Allocator) !Info {
        var scratch = std.heap.ArenaAllocator.init(alloc);
        defer scratch.deinit();
        const sa = scratch.allocator();
        const st = try self.handle.state(sa);
        const title = if (st.title) |raw| try alloc.dupe(u8, try decodeSavedText(sa, raw)) else null;
        return .{ .title = title, .updated_ms = std.math.cast(i64, st.updated_ms) orelse 0 };
    }

    fn source(self: *Session) Source {
        return .{ .store = self.store, .id = self.id(), .handle = self.handle, .host = self.host, .files_path = self.files_path };
    }

    fn openMoved(self: *Session) !void {
        try self.moveSideFiles();
        try self.loadMovedMap();
        try self.loadRecords();
    }

    fn moveSideFiles(self: *Session) !void {
        var files_root = (try self.store.openProfileFolder(files_dir_name)) orelse return;
        defer files_root.close();
        const bodies = blk: {
            var side = (try io_mod.openVerifiedPrivateDirIfPresent(&files_root, self.id())) orelse return;
            defer side.close();
            break :blk try self.moveOut(&side);
        };
        files_root.dir.deleteTree(io_mod.getIo(), self.id()) catch |err| {
            debug_trace.logf("session", "event=sessions_v2_move_folder_kept session={s} err={s}", .{ self.id(), @errorName(err) });
            return;
        };
        debug_trace.logf("session", "event=sessions_v2_moved session={s} bodies={d}", .{ self.id(), bodies });
    }

    fn moveOut(self: *Session, side: *io_mod.VerifiedDir) !usize {
        var scratch = std.heap.ArenaAllocator.init(self.alloc);
        defer scratch.deinit();
        const lines = try sideFileLines(scratch.allocator(), self.handle, side, &moved_body_folders, &.{}, &.{});
        {
            self.mutex.lockUncancelable(io_mod.getIo());
            defer self.mutex.unlock(io_mod.getIo());
            _ = try self.write(lines.events);
        }

        try self.moveTerminalFolder(side);
        return lines.bodies;
    }

    fn moveTerminalFolder(self: *Session, side: *io_mod.VerifiedDir) !void {
        const io = io_mod.getIo();
        _ = side.dir.statFile(io, terminal_dir_name, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => return,
            else => return err,
        };
        var root = try self.store.makeProfileFolder(terminal_dir_name);
        defer root.close();
        var owner = try io_mod.openOrCreateVerifiedPrivateDir(&root, self.id());
        defer owner.close();
        if (owner.dir.statFile(io, terminal_dir_name, .{ .follow_symlinks = false })) |_| {
            debug_trace.logf("session", "event=sessions_v2_move_terminal_kept session={s} reason=already_moved", .{self.id()});
            return;
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        }
        try std.Io.Dir.rename(side.dir, terminal_dir_name, owner.dir, terminal_dir_name, io);
        io_mod.syncVerifiedDir(owner.dir) catch |err| debug_trace.logf("session", "event=sessions_v2_move_terminal_unsynced session={s} err={s}", .{ self.id(), @errorName(err) });
    }

    fn loadMovedMap(self: *Session) !void {
        var scratch = std.heap.ArenaAllocator.init(self.alloc);
        defer scratch.deinit();
        const sa = scratch.allocator();
        const raw = (try self.handle.state(sa)).moved_files orelse return;
        const map_hash = try decodeMapRef(sa, raw);
        const bytes = self.store.manager.getBlob(sa, self.id(), map_hash) catch |err| switch (err) {
            error.NotFound, error.Corrupt, error.InvalidArgument => {
                debug_trace.logf("session", "event=sessions_v2_moved_map_unreadable session={s} err={s}", .{ self.id(), @errorName(err) });
                return;
            },
            else => |e| return e,
        };
        const map = try decodeBlobMap(sa, bytes);
        const host = self.host;
        try host.moved.ensureUnusedCapacity(host.alloc, @intCast(map.map.count()));
        for (map.map.keys(), map.map.values()) |key, value| {
            const hash = value.text;
            if (key.len > movedKeyMax or hash.len != artifact_digest.blob_hex_bytes) return error.InvalidSessionFormat;
            if (host.moved.contains(key)) continue;
            host.moved.putAssumeCapacity(try host.alloc.dupe(u8, key), hash[0..artifact_digest.blob_hex_bytes].*);
        }
    }

    fn loadRecords(self: *Session) !void {
        var scratch = std.heap.ArenaAllocator.init(self.alloc);
        defer scratch.deinit();
        const sa = scratch.allocator();
        const raw = (try self.handle.state(sa)).compaction_records orelse return;
        const map_hash = try decodeMapRef(sa, raw);
        const bytes = self.store.manager.getBlob(sa, self.id(), map_hash) catch |err| switch (err) {
            error.NotFound, error.Corrupt, error.InvalidArgument => {
                debug_trace.logf("session", "event=sessions_v2_records_map_unreadable session={s} err={s}", .{ self.id(), @errorName(err) });
                return;
            },
            else => |e| return e,
        };
        const map = try decodeBlobMap(sa, bytes);
        const host = self.host;
        host.mutex.lockUncancelable(io_mod.getIo());
        defer host.mutex.unlock(io_mod.getIo());
        try host.records.ensureUnusedCapacity(host.alloc, map.map.count());
        for (map.map.keys(), map.map.values()) |name, value| {
            const hash = value.text;
            session_child_store.SessionChildCapability.validateManagedName(name) catch return error.InvalidSessionFormat;
            if (hash.len != artifact_digest.blob_hex_bytes) return error.InvalidSessionFormat;
            if (host.records.contains(name)) continue;
            host.records.putAssumeCapacity(try host.alloc.dupe(u8, name), hash[0..artifact_digest.blob_hex_bytes].*);
        }
    }
};

const body_folders = [_][]const u8{ "tool-results", "logs/commands", "artifacts/web-fetch" };
const moved_body_folders = body_folders ++ [_][]const u8{"images"};

const SideFileLines = struct {
    events: []const sm.Event,
    bodies: usize,
};

fn storedInline(stored: []const v1_conversion.Stored, handle: []const u8) bool {
    const prefix = "tool-results/";
    for (stored) |entry| {
        if (entry.key.len == prefix.len + handle.len and std.mem.startsWith(u8, entry.key, prefix) and std.mem.endsWith(u8, entry.key, handle)) return true;
    }
    return false;
}

fn sideFileLines(a: Allocator, handle: sm.Session, side: *io_mod.VerifiedDir, folders: []const []const u8, stored: []const v1_conversion.Stored, left_out: []const []const u8) !SideFileLines {
    const io = io_mod.getIo();
    var bodies: std.ArrayList(Body) = .empty;
    var dirs: std.ArrayList(std.Io.Dir) = .empty;
    defer for (dirs.items) |dir| dir.close(io);
    for (folders) |folder| try listFolder(a, handle, side, folder, &dirs, &bodies);
    var kept: usize = 0;
    for (bodies.items) |body| {
        for (left_out) |key| {
            if (std.mem.eql(u8, key, body.key)) break;
        } else {
            bodies.items[kept] = body;
            kept += 1;
        }
    }
    bodies.shrinkRetainingCapacity(kept);
    try putBodies(handle, bodies.items);
    var moved: collections.StringArrayMap([]const u8) = .empty;
    try moved.ensureTotalCapacity(a, bodies.items.len + stored.len);
    for (bodies.items) |body| moved.putAssumeCapacity(body.key, try a.dupe(u8, &body.hash));
    for (stored) |body| moved.putAssumeCapacity(body.key, try a.dupe(u8, &(try handle.putBlob(body.bytes))));
    var map_json: std.Io.Writer.Allocating = .init(a);
    try text_utils.writeJsonCompact(moved, &map_json.writer);
    const map_hash = try a.dupe(u8, &(try handle.putBlob(map_json.written())));

    var events: std.ArrayList(sm.Event) = .empty;
    const value = try a.print("{{\"map\":\"{s}\"}}", .{map_hash});
    var refs: std.ArrayList([]const u8) = .empty;
    try refs.appendSlice(a, moved.values());
    try refs.append(a, map_hash);
    var rest = refs.items;
    while (rest.len > 0) {
        const take = @min(rest.len, moved_refs_per_line);
        try events.append(a, .{ .set = .{ .key = .moved_files, .value = value, .blobs = rest[0..take] } });
        rest = rest[take..];
    }
    if (try readSideFile(a, side, moved_client_prompt_file, moved_client_prompt_max)) |text| {
        if (std.unicode.utf8ValidateSlice(text)) {
            try events.append(a, .{ .set = .{ .key = .client_prompt, .value = try jsonString(a, text) } });
        } else debug_trace.logf("session", "event=sessions_v2_move_dropped session={s} file={s} reason=not_utf8", .{ handle.id(), moved_client_prompt_file });
    }
    if (try readSideFile(a, side, moved_tool_identities_file, moved_tool_identities_max)) |record| {
        if (try isJsonObject(a, record)) {
            try events.append(a, .{ .set = .{ .key = .tool_identities, .value = record } });
        } else debug_trace.logf("session", "event=sessions_v2_move_dropped session={s} file={s} reason=not_a_json_object", .{ handle.id(), moved_tool_identities_file });
    }
    return .{ .events = events.items, .bodies = moved.count() };
}

const Body = struct {
    dir: std.Io.Dir,
    name: []const u8,
    key: []const u8,
    hash: BlobHost.Hash = undefined,
};

fn listFolder(a: Allocator, handle: sm.Session, side: *io_mod.VerifiedDir, folder: []const u8, dirs: *std.ArrayList(std.Io.Dir), bodies: *std.ArrayList(Body)) !void {
    const io = io_mod.getIo();
    try dirs.ensureUnusedCapacity(a, 1);
    const dir = side.dir.openDir(io, folder, .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    dirs.appendAssumeCapacity(dir);
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file or entry.name.len > 160) {
            debug_trace.logf("session", "event=sessions_v2_move_dropped session={s} folder={s} kind={s}", .{ handle.id(), folder, @tagName(entry.kind) });
            continue;
        }
        try bodies.append(a, .{ .dir = dir, .name = try a.dupe(u8, entry.name), .key = try a.print("{s}/{s}", .{ folder, entry.name }) });
    }
}

const PutBodyError = sm.AppendError || OpenRegularError || std.Io.File.StatError;
const OpenRegularError = @typeInfo(@typeInfo(@TypeOf(io_mod.openExistingReadOnlyRegularFile)).@"fn".return_type.?).error_union.error_set;

fn putBodies(handle: sm.Session, bodies: []Body) PutBodyError!void {
    const Putter = struct {
        handle: sm.Session,
        bodies: []Body,
        next: std.atomic.Value(usize) = .init(0),
        failed: std.atomic.Value(bool) = .init(false),
        failure: PutBodyError = undefined,
        mutex: std.Io.Mutex = .init,

        fn run(putter: *@This()) void {
            while (!putter.failed.load(.acquire)) {
                const index = putter.next.fetchAdd(1, .monotonic);
                if (index >= putter.bodies.len) return;
                putter.put(&putter.bodies[index]) catch |err| {
                    putter.mutex.lockUncancelable(io_mod.getIo());
                    defer putter.mutex.unlock(io_mod.getIo());
                    if (!putter.failed.load(.monotonic)) putter.failure = err;
                    putter.failed.store(true, .release);
                };
            }
        }

        fn put(putter: *@This(), body: *Body) PutBodyError!void {
            const io = io_mod.getIo();
            var file = try io_mod.openExistingReadOnlyRegularFile(body.dir, body.name, .no_follow);
            defer file.close(io);
            body.hash = try putter.handle.putBlobFile(file, (try file.stat(io)).size);
        }
    };
    var putter: Putter = .{ .handle = handle, .bodies = bodies };
    var threads: [3]?std.Thread = @splat(null);
    for (&threads, 1..) |*thread, count| {
        if (bodies.len <= count) break;
        thread.* = std.Thread.spawn(.{}, Putter.run, .{&putter}) catch null;
    }
    putter.run();
    for (threads) |thread| if (thread) |value| value.join();
    if (putter.failed.load(.acquire)) return putter.failure;
}
pub const moved_client_prompt_file = "client/system-prompt.txt";
pub const moved_tool_identities_file = "client/mcp-tool-identities.json";
const moved_client_prompt_max = 64 * 1024;
const moved_tool_identities_max = 256 * 1024;
const moved_refs_per_line = 4096;

fn readSideFile(a: Allocator, side: *io_mod.VerifiedDir, name: []const u8, max_bytes: usize) !?[]u8 {
    var file = io_mod.openExistingReadOnlyRegularFile(side.dir, name, .no_follow) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer file.close(io_mod.getIo());
    return io_mod.readFileToEnd(a, &file, max_bytes + 1) catch |err| switch (err) {
        error.StreamTooLong => {
            debug_trace.logf("session", "event=sessions_v2_move_dropped file={s} reason=too_large", .{name});
            return null;
        },
        else => err,
    };
}

fn isJsonObject(a: Allocator, bytes: []const u8) Allocator.Error!bool {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, a, bytes, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    return parsed == .object;
}

const Source = struct {
    store: *Store,
    id: []const u8,
    handle: ?sm.Session = null,
    host: ?*BlobHost = null,
    files_path: ?[]const u8 = null,

    fn read(src: Source, sa: Allocator, from: sm.From, limit: usize) !sm.Page {
        return src.readTo(sa, from, .forward, limit);
    }

    fn readTo(src: Source, sa: Allocator, from: sm.From, direction: sm.Direction, limit: usize) !sm.Page {
        if (builtin.is_test) _ = test_read_to_count.fetchAdd(1, .monotonic);
        if (src.handle) |handle| return handle.read(sa, from, direction, limit);
        if (src.host) |host| return host.readLog(sa, from, direction, limit);
        return src.store.manager.read(sa, src.id, from, direction, limit);
    }

    fn cycleStart(src: Source, sa: Allocator, compaction: sm.Cursor) !sm.Cursor {
        var from: sm.From = .{ .at = compaction };
        while (true) {
            var page = try src.readTo(sa, from, .backward, replay_page_lines);
            defer page.deinit();
            for (page.entries) |entry| {
                if (entry.offset >= compaction.offset) continue;
                const body = entry.body orelse continue;
                switch (body) {
                    .turn_started => return .{ .offset = entry.offset, .seq = entry.seq },
                    .turn_committed, .turn_interrupted => return compaction,
                    else => {},
                }
            }
            from = .{ .at = page.next orelse return compaction };
        }
    }

    fn findTurnStart(src: Source, sa: Allocator, before: sm.Cursor, turn: u64) !sm.Cursor {
        var from: sm.From = .{ .at = before };
        while (true) {
            var page = try src.readTo(sa, from, .backward, replay_page_lines);
            defer page.deinit();
            for (page.entries) |entry| {
                const body = entry.body orelse continue;
                if (body == .turn_started and body.turn_started.turn == turn) return .{ .offset = entry.offset, .seq = entry.seq };
            }
            const next = page.next orelse {
                if (page.damaged) {
                    debug_trace.logf("session", "event=sessions_v2_kept_turn_unreadable session={s} turn={d} reason=damaged_line", .{ src.id, turn });
                    return error.InvalidSessionFormat;
                }
                return error.InvalidConversationFrame;
            };
            from = .{ .at = next };
        }
    }

    fn givenUpStoppedTurn(src: Source, sa: Allocator, line: sm.Cursor, turn: u64) !?u64 {
        var superseded = false;
        var forward: sm.From = .{ .at = line };
        ends: while (true) {
            var page = try src.read(sa, forward, replay_page_lines);
            defer page.deinit();
            for (page.entries) |entry| {
                const body = entry.body orelse continue;
                switch (body) {
                    .item => |piece| if (piece.turn == turn) {
                        superseded = std.mem.eql(u8, piece.type, superseded_type);
                    },
                    .turn_interrupted => |ended| if (ended.turn == turn) {
                        if (!superseded) return null;
                        break :ends;
                    },
                    .turn_committed => |ended| if (ended.turn == turn) return null,
                    .turn_started => return null,
                    else => {},
                }
            }
            forward = .{ .at = page.next orelse return null };
        }
        var continued = false;
        var newest_end: ?sm.Body.Interrupted = null;
        var passing: ?u64 = null;
        var started = false;
        var backward: sm.From = .{ .at = line };
        while (true) {
            var page = try src.readTo(sa, backward, .backward, replay_page_lines);
            defer page.deinit();
            for (page.entries) |entry| {
                const body = entry.body orelse continue;
                if (!started) {
                    switch (body) {
                        .item => |piece| if (piece.turn == turn and std.mem.eql(u8, piece.type, continued_type)) {
                            continued = true;
                        },
                        .turn_started => |opened| if (opened.turn == turn) {
                            if (!continued) return null;
                            started = true;
                        },
                        else => {},
                    }
                    continue;
                }
                if (passing) |skipped| {
                    if (body == .turn_started and body.turn_started.turn == skipped) passing = null;
                    continue;
                }
                if (newest_end) |ended| {
                    if (body == .item and std.mem.eql(u8, body.item.type, superseded_type)) {
                        passing = ended.turn;
                        newest_end = null;
                        continue;
                    }
                    return switch (ended.reason) {
                        .crash, .closed => ended.turn,
                        .cancel, .failed => null,
                    };
                }
                switch (body) {
                    .turn_interrupted => |ended| newest_end = ended,
                    .turn_committed, .turn_started => return null,
                    else => {},
                }
            }
            backward = .{ .at = page.next orelse break };
        }
        if (newest_end) |ended| return switch (ended.reason) {
            .crash, .closed => ended.turn,
            .cancel, .failed => null,
        };
        return null;
    }

    fn withMovedImages(src: Source, pa: Allocator, user: session_event.ConversationUser) !session_event.ConversationUser {
        const host = src.host orelse return user;
        const files_path = src.files_path orelse return user;
        if (host.moved.count() == 0) return user;
        var images: ?[]types.ImageAttachment = null;
        for (user.images, 0..) |image, index| {
            if (image.inline_data != null) continue;
            const path = image.snapshot_path orelse continue;
            if (path.len <= files_path.len + 1 or !std.mem.startsWith(u8, path, files_path) or path[files_path.len] != '/') continue;
            const hash = host.moved.get(path[files_path.len + 1 ..]) orelse continue;
            const blob_path = src.store.manager.blobPath(pa, src.id, &hash) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => {
                    debug_trace.logf("session", "event=sessions_v2_moved_image_unreadable session={s} err={s}", .{ src.id, @errorName(err) });
                    continue;
                },
            };
            if (images == null) images = try pa.dupe(types.ImageAttachment, user.images);
            images.?[index].blob_path = blob_path;
        }
        const list = images orelse return user;
        return .{ .text = user.text, .images = list, .work_id = user.work_id };
    }

    fn decodeUser(src: Source, pa: Allocator, data: []const u8) !session_event.ConversationUser {
        const wire = try json_decode.text_only.parseFromSliceLeaky(WireUser, pa, data, .{ .allocate = .alloc_if_needed });
        const images = try wire.toImages(pa);
        for (wire.images, images) |image, *out| {
            const hash = image.blob orelse continue;
            out.blob_path = src.store.manager.blobPath(pa, src.id, hash) catch |err| return imageBlobFailed(src, image.id, err);
        }
        return .{ .text = wire.text, .images = images, .work_id = wire.work_id };
    }

    fn imageBlobFailed(src: Source, image_id: usize, err: sm.BlobError) (sm.BlobError || error{InvalidSessionFormat}) {
        return switch (err) {
            error.NotFound, error.Corrupt, error.InvalidArgument => {
                debug_trace.logf("session", "event=sessions_v2_prompt_image_unreadable session={s} image={d} err={s}", .{ src.id, image_id, @errorName(err) });
                return error.InvalidSessionFormat;
            },
            else => |e| e,
        };
    }

    fn pieceData(src: Source, pa: Allocator, piece: sm.Body.Piece) ![]const u8 {
        const hash = blobRefOf(piece.data) orelse return piece.data;
        const listed = for (piece.blobs) |ref| {
            if (std.mem.eql(u8, ref, hash)) break true;
        } else false;
        if (!listed) return piece.data;
        return src.store.manager.getBlob(pa, src.id, hash) catch |err| switch (err) {
            error.NotFound, error.Corrupt => {
                debug_trace.logf("session", "event=sessions_v2_blob_unreadable session={s} err={s}", .{ src.id, @errorName(err) });
                return error.InvalidSessionFormat;
            },
            else => |e| return e,
        };
    }
};

pub const CycleReader = struct {
    alloc: Allocator,
    store: *Store,
    host: *BlobHost,
    files_path: []u8,

    pub fn deinit(self: *CycleReader) void {
        self.alloc.free(self.files_path);
        BlobHost.release(self.host);
        self.* = undefined;
    }

    fn source(self: *const CycleReader) Source {
        return .{ .store = self.store, .id = self.host.id, .host = self.host, .files_path = self.files_path };
    }

    pub fn visitHistoryCycle(self: *const CycleReader, alloc: Allocator, start: ?sm.Cursor, visitor: anytype) !bool {
        return visitCycle(self.source(), alloc, start, visitor);
    }
};

pub const PendingInputsReader = struct {
    store: *Store,
    host: *BlobHost,
    up_to_seq: ?u64,

    pub fn deinit(self: *PendingInputsReader) void {
        if (comptime !durable_sessions_enabled) {
            self.* = undefined;
            return;
        }
        BlobHost.release(self.host);
        self.* = undefined;
    }

    fn source(self: *const PendingInputsReader) Source {
        return .{ .store = self.store, .id = self.host.id, .host = self.host };
    }

    pub fn read(
        self: *const PendingInputsReader,
        alloc: Allocator,
        cancel_requested: ?*const std.atomic.Value(bool),
    ) !Session.PendingAcceptedInputs {
        if (comptime !durable_sessions_enabled) return .{};
        return Session.scanPendingAcceptedInputs(self.source(), alloc, self.up_to_seq, cancel_requested);
    }
};

pub fn writeUndeliveredPromptPrefix(writer: *std.Io.Writer, prompt_count: usize) !void {
    if (comptime !durable_sessions_enabled) return;
    if (prompt_count == 1) {
        try writer.writeAll("1 prompt you sent before fx stopped was not delivered");
    } else {
        try writer.print("{d} prompts you sent before fx stopped were not delivered", .{prompt_count});
    }
}

pub fn formatPendingRestoreFailedNotice(alloc: Allocator, err: anyerror) Allocator.Error![]u8 {
    if (comptime !durable_sessions_enabled) return alloc.dupe(u8, "");
    var plain_buf: [96]u8 = undefined;
    return alloc.print(
        "Couldn't restore prompts sent before fx stopped: {s}.",
        .{types.plainErrorText(@errorName(err), &plain_buf)},
    );
}

fn visitCycle(src: Source, alloc: Allocator, start: ?sm.Cursor, visitor: anytype) !bool {
    var sink: Session.VisitorSink(@TypeOf(visitor), .end_cycle) = .{ .alloc = alloc, .visitor = visitor };
    const from: sm.From = if (start) |cursor| .{ .at = try src.cycleStart(alloc, cursor) } else .start;
    const skip_offset: ?u64 = if (start) |cursor| cursor.offset else null;
    var damaged = false;
    var replay_sink = ReplaySink.init(&sink);
    replay_sink.damaged = &damaged;
    replay(src, alloc, alloc, from, skip_offset, replay_sink) catch |err| switch (err) {
        error.CycleEnd => {},
        else => |other| return other,
    };
    return damaged;
}

const slow_conversion_ns: i128 = 150 * std.time.ns_per_ms;
pub const slow_conversion_text = "Converting this session from the previous session format…";

const V1Source = struct {
    fingerprint: json_decode.Text = .{ .text = "" },
    left_out: []const Record = &.{},
    left_out_total: usize = 0,

    const Record = struct { file: json_decode.Text, cause: LeftOut.Cause, bytes: u64 = 0 };
    const max_records = 32;

    fn leftOutCount(source: V1Source) usize {
        return @max(source.left_out_total, source.left_out.len);
    }

    fn keeps(source: V1Source) bool {
        return source.leftOutCount() > 0;
    }
};

pub const LeftOut = struct {
    member: []u8,
    file: []u8,
    bytes: u64,
    cause: Cause,

    pub const Cause = enum {
        too_large,
        not_regular,
        unreadable,
        too_deep,
        unavailable,
    };

    fn deinit(entry: LeftOut, alloc: Allocator) void {
        alloc.free(entry.member);
        alloc.free(entry.file);
    }

    fn note(entry: LeftOut, alloc: Allocator, root_id: []const u8) ![]u8 {
        const why = try entry.reason(alloc);
        defer alloc.free(why);
        if (std.mem.eql(u8, entry.member, root_id))
            return alloc.print("This session was converted without {s} because {s}. Its earlier folder ~/.fx/sessions/{s} keeps it.", .{ entry.file, why, entry.member });
        return alloc.print("This session was converted without {s} of its subagent {s} because {s}. Its earlier folder ~/.fx/sessions/{s} keeps it.", .{ entry.file, entry.member, why, entry.member });
    }

    pub fn reason(entry: LeftOut, alloc: Allocator) ![]u8 {
        return switch (entry.cause) {
            .too_large => alloc.print("it is {d} bytes, more than the {d} the new store keeps in one file", .{ entry.bytes, sm.max_blob_bytes }),
            .not_regular => alloc.dupe(u8, "it is not a file or folder"),
            .unreadable => alloc.dupe(u8, "it can't be read"),
            .too_deep => alloc.dupe(u8, "it is nested deeper than the copy goes"),
            .unavailable => alloc.dupe(u8, "it is missing or not what its result records"),
        };
    }
};

const Conversion = struct {
    store: *Store,
    alloc: Allocator,
    host: Host,
    started: i128,
    notice: ?Store.Notice,
    noticed: bool = false,
    members: usize = 0,
    turns: usize = 0,
    files: usize = 0,
    left_out: std.ArrayList(LeftOut) = .empty,

    const Outcome = enum { converted, held };

    fn deinit(c: *Conversion) void {
        for (c.left_out.items) |entry| entry.deinit(c.alloc);
        c.left_out.deinit(c.alloc);
    }

    const Staged = struct {
        id: []const u8,
        session: ?*Session,
        unchanged: bool = true,
        keeps: bool = false,
    };

    const Checked = union(enum) {
        reused: Staged,
        read: ?v1_conversion.Member,
    };

    fn family(c: *Conversion, root_id: []const u8, wait_ms: u64) !Outcome {
        const store = c.store;
        store.problem = .{};
        var v1 = try session_store.Store.initReadOnlyFromHome(c.alloc, store.home, "/");
        defer v1.deinit(c.alloc);
        const kind = v1_conversion.kindOf(&v1, c.alloc, root_id) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => {
                v1_conversion.kindProblem(&v1, c.alloc, root_id, err, &store.problem) catch {};
                c.traceUnreadable(root_id, root_id);
                return error.InvalidSessionFormat;
            },
        };
        if (kind != .root) return error.SessionNotFound;
        var locks = v1_conversion.lockFamily(c.alloc, &v1, root_id, wait_ms, &store.problem) catch |err| {
            switch (err) {
                error.SessionBusy => debug_trace.logf("convert", "action=Busy session={s}", .{root_id}),
                error.InvalidSessionFormat => c.traceUnreadable(root_id, root_id),
                error.PrivateStatePermissionsUnsupported => {
                    c.traceUnreadable(root_id, root_id);
                    return error.InvalidSessionFormat;
                },
                error.SessionNotFound => if (holdsV2(store, c.alloc, root_id)) return traceHeld(root_id),
                else => {},
            }
            return err;
        };
        defer locks.release();
        if (holdsV2(store, c.alloc, root_id)) return traceHeld(root_id);
        try c.sweep(&v1, &locks);

        const members = locks.members.items;
        var checked: std.ArrayList(Checked) = .empty;
        defer {
            for (checked.items) |*item| if (item.* == .read) if (item.read) |*member| member.deinit();
            checked.deinit(c.alloc);
        }
        try checked.ensureTotalCapacity(c.alloc, members.len);
        for (members, 0..) |*member, index| checked.appendAssumeCapacity(try c.check(&v1, member, root_id, index == 0, members.len == 1));

        var staged: std.ArrayList(Staged) = .empty;
        defer staged.deinit(c.alloc);
        errdefer for (staged.items) |member| c.discard(member);
        defer for (staged.items) |member| if (member.session) |session| session.dropImport();
        try staged.ensureTotalCapacity(c.alloc, members.len);
        for (members[1..], checked.items[1..]) |*member, *item| {
            const instructions = childInstructionsOf(locks.registry, member.id);
            staged.appendAssumeCapacity(try c.stage(&v1, item, member, .{ .child = .{ .parent = root_id, .instructions = instructions } }));
        }
        const has_log = try c.alloc.alloc(bool, locks.registry.children.len);
        defer c.alloc.free(has_log);
        for (locks.registry.children, has_log) |child, *logged| logged.* = locks.isMember(child.id);
        staged.appendAssumeCapacity(try c.stage(&v1, &checked.items[0], &members[0], .{ .root = .{ .registry = &locks.registry, .has_log = has_log } }));
        c.phase();

        for (staged.items, 0..) |member, index| {
            const session = member.session orelse continue;
            try session.handle.publishImport();
            const root = index == staged.items.len - 1;
            debug_trace.logf("convert", "action={s} session={s} member={s}", .{ if (root) "PublishedRoot" else "PublishedChild", root_id, member.id });
        }
        c.phase();
        removeMember(&v1, root_id, staged.items[staged.items.len - 1]);
        for (staged.items[0 .. staged.items.len - 1]) |member| removeMember(&v1, root_id, member);
        c.members = members.len;
        return .converted;
    }

    fn salvage(c: *Conversion, root_id: []const u8) !Recovered {
        const store = c.store;
        store.problem = .{};
        var v1 = try session_store.Store.initReadOnlyFromHome(c.alloc, store.home, "/");
        defer v1.deinit(c.alloc);
        if (try v1_conversion.kindOfRecorded(&v1, c.alloc, root_id, &store.problem) != .root) return error.SessionNotFound;
        var locks = try v1_conversion.lockFamily(c.alloc, &v1, root_id, 0, &store.problem);
        defer locks.release();
        const locked = &locks.members.items[0];
        if (v1_conversion.readMember(c.alloc, &v1, locked, &store.problem, .required)) |whole| {
            var read = whole;
            read.deinit();
            return error.SessionRecoveryNotNeeded;
        } else |err| if (err == error.OutOfMemory) return err;
        store.problem = .{};
        var member = v1_conversion.readMember(c.alloc, &v1, locked, &store.problem, .drop_unreadable) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => salvaged: {
                store.problem = .{};
                break :salvaged try v1_conversion.readSalvage(c.alloc, &v1, locked, &store.problem);
            },
        };
        defer member.deinit();
        try c.findLeftOut(root_id, locked);
        try c.checkKeptFiles(root_id, locked, &member);
        var id: [sm.new_id_len]u8 = undefined;
        sm.newId(io_mod.getIo(), &id);
        const handle = store.manager.openImport(.{ .id = &id, .workspace = member.workspace, .host = c.host, .created_ms = member.created_ms }) catch |err|
            return conversionStorageFailed("salvage", err);
        const session = Session.init(c.alloc, store, handle, false) catch |err| {
            handle.release();
            c.discardStaging(&id);
            return err;
        };
        session.root = false;
        defer session.dropImport();
        errdefer c.discardStaging(&id);
        var arena = std.heap.ArenaAllocator.init(c.alloc);
        defer arena.deinit();
        var registry = try child_state.Registry.init(arena.allocator(), &id);
        try c.writeMember(session, &member, locked, .{ .root = .{ .registry = &registry, .has_log = &.{} } }, &.{}, 0);
        try session.handle.publishImport();
        debug_trace.logf("convert", "action=Salvaged session={s} copy={s} turns={d} rules_dropped={}", .{ root_id, &id, member.turns, member.rules_dropped });
        return .{
            .id = try c.alloc.dupe(u8, &id),
            .history_len = member.steps.len,
            .files_complete = c.left_out.items.len == 0,
            .permission_rules_dropped = member.rules_dropped,
        };
    }

    fn copyTerminalState(c: *Conversion, root_id: []const u8, locked: *v1_conversion.Locked) !void {
        const io = io_mod.getIo();
        var source = (io_mod.openRealDirIfPresent(&locked.dir, terminal_dir_name) catch |err|
            return c.leaveOut(root_id, locked.id, terminal_dir_name, .unreadable, err)) orelse return;
        defer source.close();
        var root = try c.store.makeProfileFolder(terminal_dir_name);
        defer root.close();
        var owner = try io_mod.openOrCreateVerifiedPrivateDir(&root, locked.id);
        defer owner.close();
        try owner.dir.deleteTree(io, terminal_dir_name);
        var target = try io_mod.openOrCreateVerifiedPrivateDir(&owner, terminal_dir_name);
        defer target.close();
        try c.copyTerminalTree(root_id, locked.id, &source, &target, terminal_dir_name, 0);
    }

    fn copyTerminalTree(
        c: *Conversion,
        root_id: []const u8,
        member_id: []const u8,
        source: *io_mod.VerifiedDir,
        target: *io_mod.VerifiedDir,
        path: []const u8,
        depth: usize,
    ) (ConversionStorageError || Allocator.Error)!void {
        const io = io_mod.getIo();
        var it = source.dir.iterate();
        while (it.next(io) catch |err| return c.leaveOut(root_id, member_id, path, .unreadable, err)) |entry| {
            var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const sub = std.mem.print(&buffer, "{s}/{s}", .{ path, entry.name }) catch return conversionStorageFailed("terminal", error.NameTooLong);
            switch (entry.kind) {
                .directory => {
                    if (depth + 1 == max_copy_depth) {
                        try c.leaveOut(root_id, member_id, sub, .too_deep, null);
                        continue;
                    }
                    var from = (io_mod.openRealDirIfPresent(source, entry.name) catch |err| {
                        try c.leaveOut(root_id, member_id, sub, .unreadable, err);
                        continue;
                    }) orelse continue;
                    defer from.close();
                    var to = io_mod.openOrCreateVerifiedPrivateDir(target, entry.name) catch |err| return conversionStorageFailed("terminal", err);
                    defer to.close();
                    try c.copyTerminalTree(root_id, member_id, &from, &to, sub, depth + 1);
                },
                .file => {
                    var file = io_mod.openExistingReadOnlyRegularFile(source.dir, entry.name, .no_follow) catch |err| {
                        try c.leaveOut(root_id, member_id, sub, .unreadable, err);
                        continue;
                    };
                    defer file.close(io);
                    copyOpenedFile(&file, target.dir, entry.name) catch |err| return conversionStorageFailed("terminal", err);
                },
                else => try c.leaveOut(root_id, member_id, sub, .not_regular, null),
            }
        }
    }

    fn addLeftOut(c: *Conversion, member_id: []const u8, file: []u8, bytes: u64, cause: LeftOut.Cause) Allocator.Error!void {
        errdefer c.alloc.free(file);
        try c.left_out.ensureUnusedCapacity(c.alloc, 1);
        const member = try c.alloc.dupe(u8, member_id);
        c.left_out.appendAssumeCapacity(.{ .member = member, .file = file, .bytes = bytes, .cause = cause });
    }

    fn leaveOut(c: *Conversion, root_id: []const u8, member_id: []const u8, file: []const u8, cause: LeftOut.Cause, err: ?anyerror) Allocator.Error!void {
        try c.addLeftOut(member_id, try c.alloc.dupe(u8, file), 0, cause);
        debug_trace.logf("convert", "action=LeftOut session={s} member={s} file={s} cause={s} err={s}", .{ root_id, member_id, file, @tagName(cause), if (err) |value| @errorName(value) else "none" });
    }

    fn traceHeld(root_id: []const u8) Outcome {
        debug_trace.logf("convert", "action=Held session={s}", .{root_id});
        return .held;
    }

    fn removeMember(v1: *session_store.Store, root_id: []const u8, member: Staged) void {
        if (!member.unchanged or member.keeps) {
            debug_trace.logf("convert", "action=KeptV1 session={s} member={s} reason={s}", .{ root_id, member.id, if (member.keeps) "left_out" else "changed" });
            return;
        }
        _ = v1_conversion.removeFolder(v1, member.id, "converted");
    }

    fn sweep(c: *Conversion, v1: *session_store.Store, locks: *const v1_conversion.Family) !void {
        const root_id = locks.members.items[0].id;
        v1_conversion.emptyTrash(c.alloc, v1);
        for (locks.members.items) |member| try c.sweepOne(root_id, member.id);
        for (locks.absent.items) |id| try c.sweepOne(root_id, id);
        debug_trace.logf("convert", "action=Swept session={s} members={d} absent={d}", .{ root_id, locks.members.items.len, locks.absent.items.len });
    }

    fn sweepOne(c: *Conversion, root_id: []const u8, id: []const u8) !void {
        c.store.manager.discardImport(id) catch |err| switch (err) {
            error.InvalidArgument => return c.refuse(root_id, id, "the session id {s} is not one the new store can keep", .{id}),
            else => return conversionStorageFailed("sweep", err),
        };
    }

    const Role = union(enum) {
        root: struct { registry: *const child_state.Registry, has_log: []const bool },
        child: struct { parent: []const u8, instructions: ?[]const u8 },
    };

    fn check(c: *Conversion, v1: *session_store.Store, locked: *v1_conversion.Locked, root_id: []const u8, is_root: bool, keep: bool) !Checked {
        if (!is_root) if (try c.reusedOrphan(locked)) |kept| return .{ .reused = kept };
        var member = try c.load(v1, locked, root_id);
        errdefer member.deinit();
        try c.findLeftOut(root_id, locked);
        c.phase();
        if (keep) return .{ .read = member };
        member.deinit();
        return .{ .read = null };
    }

    fn load(c: *Conversion, v1: *session_store.Store, locked: *v1_conversion.Locked, root_id: []const u8) !v1_conversion.Member {
        return v1_conversion.readMember(c.alloc, v1, locked, &c.store.problem, .required) catch |err| {
            if (err == error.InvalidSessionFormat) c.traceUnreadable(root_id, locked.id);
            return err;
        };
    }

    fn findLeftOut(c: *Conversion, root_id: []const u8, locked: *v1_conversion.Locked) !void {
        const io = io_mod.getIo();
        for (body_folders) |folder| {
            var dir = locked.dir.dir.openDir(io, folder, .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
                error.FileNotFound => continue,
                else => return c.refuse(root_id, locked.id, "{s} can't be opened ({s})", .{ folder, @errorName(err) }),
            };
            defer dir.close(io);
            var it = dir.iterate();
            while (it.next(io) catch |err| return c.refuse(root_id, locked.id, "{s} can't be listed ({s})", .{ folder, @errorName(err) })) |entry| {
                if (entry.kind != .file) continue;
                const stat = dir.statFile(io, entry.name, .{ .follow_symlinks = false }) catch |err|
                    return c.refuse(root_id, locked.id, "{s}/{s} can't be read ({s})", .{ folder, entry.name, @errorName(err) });
                if (stat.size <= sm.max_blob_bytes) continue;
                const file = try c.alloc.print("{s}/{s}", .{ folder, entry.name });
                try c.addLeftOut(locked.id, file, stat.size, .too_large);
                debug_trace.logf("convert", "action=LeftOut session={s} member={s} file={s} bytes={d} limit={d}", .{ root_id, locked.id, file, stat.size, sm.max_blob_bytes });
            }
        }
    }

    fn checkKeptFiles(c: *Conversion, root_id: []const u8, locked: *v1_conversion.Locked, member: *const v1_conversion.Member) !void {
        for (member.steps) |step| switch (step) {
            .framed => |framed| for (framed.events) |event| switch (event) {
                .tool_result => |result| {
                    try c.checkKeptFile(root_id, locked, "tool-results", result.artifact_ref, ".txt", result.stored_bytes);
                    if (result.command_replay_ref) |ref| try c.checkKeptFile(root_id, locked, "logs/commands", ref, ".bin", result.command_replay_bytes);
                },
                else => {},
            },
            .whole => |whole| {
                const execution = switch (whole.turn) {
                    .assistant => |entry| entry.execution,
                    .interrupted => |entry| entry.execution,
                    .compacted_summary => continue,
                };
                for (execution.tool_steps) |tool_step| for (tool_step.tool_results) |result| {
                    const handle = result.output_handle orelse continue;
                    if (storedInline(member.stored, handle)) continue;
                    try c.checkKeptFile(root_id, locked, "tool-results", handle, ".txt", result.stored_output_bytes);
                };
            },
            .compacted => {},
        };
    }

    fn checkKeptFile(c: *Conversion, root_id: []const u8, locked: *v1_conversion.Locked, folder: []const u8, name: []const u8, suffix: []const u8, expected_bytes: ?u64) !void {
        if (name.len == 0) return;
        for (c.left_out.items) |entry| {
            if (std.mem.eql(u8, entry.member, locked.id) and entry.file.len == folder.len + 1 + name.len and
                std.mem.startsWith(u8, entry.file, folder) and std.mem.endsWith(u8, entry.file, name)) return;
        }
        const io = io_mod.getIo();
        const why: []const u8 = why: {
            var dir = locked.dir.dir.openDir(io, folder, .{ .follow_symlinks = false }) catch break :why "missing";
            defer dir.close(io);
            var file = io_mod.openExistingReadOnlyRegularFile(dir, name, .no_follow) catch break :why "missing";
            defer file.close(io);
            const stat = file.stat(io) catch break :why "unreadable";
            if (expected_bytes) |bytes| if (stat.size != bytes) break :why "not the size its result records";
            if (!artifact_digest.hasContentDigest(name, suffix)) return;
            var hash = std.crypto.hash.sha2.Sha256.init(.{});
            var buffer: [16 * 1024]u8 = undefined;
            var offset: u64 = 0;
            while (offset < stat.size) {
                const count: usize = @intCast(@min(buffer.len, stat.size - offset));
                const read = file.readPositionalAll(io, buffer[0..count], offset) catch break :why "unreadable";
                if (read != count) break :why "unreadable";
                hash.update(buffer[0..count]);
                offset += count;
            }
            if (artifact_digest.handleMatchesContentDigest(name, suffix, hash.finalResult())) return;
            break :why "not the bytes its name records";
        };
        const file = try c.alloc.print("{s}/{s}", .{ folder, name });
        try c.addLeftOut(locked.id, file, 0, .unavailable);
        debug_trace.logf("convert", "action=LeftOut session={s} member={s} file={s} reason=\"{s}\"", .{ root_id, locked.id, file, why });
    }

    fn stage(c: *Conversion, v1: *session_store.Store, checked: *Checked, locked: *v1_conversion.Locked, role: Role) !Staged {
        const store = c.store;
        const kept = switch (checked.*) {
            .reused => |reused| return reused,
            .read => |*kept| kept,
        };
        if (kept.* == null) kept.* = try c.load(v1, locked, rootOf(role, locked.id));
        const member = &kept.*.?;
        defer {
            member.deinit();
            kept.* = null;
        }
        const handle = store.manager.openImport(.{
            .id = locked.id,
            .workspace = member.workspace,
            .host = c.host,
            .role = if (role == .root) .root else .child,
            .parent = if (role == .child) role.child.parent else null,
            .created_ms = member.created_ms,
        }) catch |err| switch (err) {
            error.Exists => return c.refuse(rootOf(role, locked.id), locked.id, "the session {s} was deleted from the new store", .{locked.id}),
            error.Busy => return error.SessionBusy,
            else => return conversionStorageFailed("import", err),
        };
        const session = Session.init(c.alloc, store, handle, false) catch |err| {
            handle.release();
            c.discardStaging(locked.id);
            return err;
        };
        session.root = false;
        errdefer {
            session.dropImport();
            c.discardStaging(locked.id);
        }
        try c.copyTerminalState(rootOf(role, locked.id), locked);
        var records: std.ArrayList(V1Source.Record) = .empty;
        defer records.deinit(c.alloc);
        var total: usize = 0;
        for (c.left_out.items) |entry| {
            if (!std.mem.eql(u8, entry.member, locked.id)) continue;
            total += 1;
            if (records.items.len < V1Source.max_records) try records.append(c.alloc, .{ .file = .{ .text = entry.file }, .cause = entry.cause, .bytes = entry.bytes });
        }
        if (total > records.items.len) debug_trace.logf("convert", "action=LeftOutUnnamed member={s} named={d} total={d}", .{ locked.id, records.items.len, total });
        try c.writeMember(session, member, locked, role, records.items, total);
        return .{ .id = locked.id, .session = session, .keeps = total > 0 };
    }

    fn reusedOrphan(c: *Conversion, locked: *v1_conversion.Locked) !?Staged {
        var peeked = c.store.manager.peek(c.alloc, locked.id) catch |err| switch (err) {
            error.NotFound => return null,
            else => return conversionStorageFailed("orphan", err),
        };
        defer peeked.deinit(c.alloc);
        var scratch = std.heap.ArenaAllocator.init(c.alloc);
        defer scratch.deinit();
        const a = scratch.allocator();
        const source = try parseV1Source(a, peeked.state.v1_source);
        const unchanged = if (source) |known| std.mem.eql(u8, known.fingerprint.text, &(try v1_conversion.fingerprintOf(a, &locked.dir))) else false;
        const named: []const V1Source.Record = if (source) |known| known.left_out else &.{};
        const total = if (source) |known| known.leftOutCount() else 0;
        for (named) |record| try c.addLeftOut(locked.id, try c.alloc.dupe(u8, record.file.text), record.bytes, record.cause);
        debug_trace.logf("convert", "action=Reused member={s} v1={s} left_out={d} named={d}", .{ locked.id, if (unchanged) "unchanged" else "kept", total, named.len });
        return .{
            .id = locked.id,
            .session = null,
            .unchanged = unchanged,
            .keeps = total > 0,
        };
    }

    fn writeMember(c: *Conversion, session: *Session, member: *const v1_conversion.Member, locked: *v1_conversion.Locked, role: Role, records: []const V1Source.Record, left_out_total: usize) !void {
        var arena = std.heap.ArenaAllocator.init(c.alloc);
        defer arena.deinit();
        const a = arena.allocator();
        var newest = member.created_ms;
        var turns: std.ArrayList(u64) = .empty;
        try turns.ensureTotalCapacity(a, member.steps.len);
        var step_arena = std.heap.ArenaAllocator.init(c.alloc);
        defer step_arena.deinit();
        for (member.steps) |step| {
            _ = step_arena.reset(.retain_capacity);
            const sa = step_arena.allocator();
            const ts = switch (step) {
                inline else => |value| value.ts_ms,
            };
            newest = @max(newest, ts);
            session.import_ts = newest;
            switch (step) {
                .framed => |turn| try session.importFramed(sa, turn.events, turn.open),
                .whole => |turn| try session.importWhole(sa, turn.turn),
                .compacted => |compacted| {
                    const data: CompactedData = .{
                        .summary = .{ .text = compacted.summary },
                        .removed_turn_count = compacted.removed_turn_count,
                        .compaction_count = compacted.compaction_count,
                        .keep_from_turn = if (compacted.keep_from) |index| turns.items[index] else null,
                        .keep_tool_steps = compacted.keep_tool_steps,
                        .keep_steering = compacted.keep_steering,
                    };
                    _ = try session.write(&.{.{ .compacted = try jsonValue(sa, data) }});
                    continue;
                },
            }
            turns.appendAssumeCapacity(session.last_turn);
        }

        var settings: std.ArrayList(sm.Event) = .empty;
        const instructions = if (role == .child) role.child.instructions else null;
        try settings.append(a, .{ .set = .{ .key = .prefs, .value = try encodePreferences(a, member.preferences, instructions) } });
        try settings.append(a, .{ .set = .{ .key = .permissions, .value = try session_codec.encodePermissionState(a, member.permissions) } });
        try settings.append(a, .{ .set = .{ .key = .language, .value = try jsonString(a, member.language.view()) } });
        if (member.title) |title| try settings.append(a, .{ .set = .{ .key = .title, .value = try jsonString(a, title) } });
        var left_out: std.ArrayList([]const u8) = .empty;
        for (c.left_out.items) |entry| if (std.mem.eql(u8, entry.member, locked.id)) try left_out.append(a, entry.file);
        const side = try sideFileLines(a, session.handle, &locked.dir, &body_folders, member.stored, left_out.items);
        try settings.appendSlice(a, side.events);
        const source: V1Source = .{ .fingerprint = .{ .text = if (left_out_total > 0) "" else &member.fingerprint }, .left_out = records, .left_out_total = left_out_total };
        try settings.append(a, .{ .set = .{ .key = .v1_source, .value = try jsonValue(a, source) } });
        if (role == .root) {
            for (try child_state.v1ImportLines(a, role.root.registry.*, role.root.has_log)) |line| try settings.append(a, switch (line) {
                .spawned => |spawned| .{ .child_spawned = .{ .child = spawned.child, .work_id = spawned.work_id, .data = spawned.data } },
                .finished => |finished| .{ .child_finished = .{ .child = finished.child, .work_id = finished.work_id, .outcome = finished.outcome, .data = finished.data } },
            });
        }
        session.import_ts = @max(newest, member.listed_ms);
        _ = try session.write(settings.items);
        c.turns += member.turns;
        c.files += side.bodies;
    }

    fn tellLeftOut(c: *Conversion, root_id: []const u8) void {
        const notice = c.notice orelse return;
        for (c.left_out.items) |entry| {
            const text = entry.note(c.alloc, root_id) catch continue;
            defer c.alloc.free(text);
            notice.emit(notice.context, text);
        }
    }

    fn phase(c: *Conversion) void {
        if (c.noticed or io_mod.nanoTimestamp() - c.started < slow_conversion_ns) return;
        c.noticed = true;
        const notice = c.notice orelse return;
        notice.emit(notice.context, slow_conversion_text);
    }

    fn discard(c: *Conversion, member: Staged) void {
        if (member.session != null) c.discardStaging(member.id);
    }

    fn discardStaging(c: *Conversion, id: []const u8) void {
        c.store.manager.discardImport(id) catch |err| debug_trace.logf("convert", "action=DiscardFailed member={s} err={s}", .{ id, @errorName(err) });
    }

    fn refuse(c: *Conversion, root_id: []const u8, member_id: []const u8, comptime fmt: []const u8, args: anytype) error{InvalidSessionFormat} {
        const refused = c.store.problem.set(fmt, args);
        c.traceUnreadable(root_id, member_id);
        return refused;
    }

    fn traceUnreadable(c: *Conversion, root_id: []const u8, member_id: []const u8) void {
        debug_trace.logf("convert", "action=Unreadable session={s} member={s} reason=\"{s}\"", .{ root_id, member_id, c.store.problem.text() });
    }

    fn rootOf(role: Role, id: []const u8) []const u8 {
        return switch (role) {
            .root => id,
            .child => |child| child.parent,
        };
    }
};

fn childInstructionsOf(registry: child_state.Registry, id: []const u8) ?[]const u8 {
    for (registry.children) |child| if (std.mem.eql(u8, child.id, id)) return switch (child.kind) {
        .one_off => null,
        .persistent => |persistent| if (persistent.instructions.len == 0) null else persistent.instructions,
    };
    return null;
}

fn holdsV2(store: *Store, alloc: Allocator, id: []const u8) bool {
    var peeked = store.manager.peek(alloc, id) catch |err| switch (err) {
        error.NotFound => return false,
        else => {
            debug_trace.logf("convert", "action=HeldUnknown session={s} err={s}", .{ id, @errorName(err) });
            return true;
        },
    };
    peeked.deinit(alloc);
    return true;
}

fn parseV1Source(a: Allocator, raw: ?[]const u8) Allocator.Error!?V1Source {
    const bytes = raw orelse return null;
    const source = json_decode.parseFromSliceLeaky(V1Source, a, bytes, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (!source.keeps() and source.fingerprint.text.len != 64) return null;
    return source;
}

fn cleanLeftovers(store: *Store, alloc: Allocator, root_id: []const u8, state: *const sm.State) void {
    if (state.v1_source == null) return;
    var scratch = std.heap.ArenaAllocator.init(alloc);
    defer scratch.deinit();
    const a = scratch.allocator();
    var ids: std.ArrayList([]const u8) = .empty;
    var sources: std.ArrayList(?[]const u8) = .empty;
    if (leftFolder(store, root_id)) {
        ids.append(a, root_id) catch return;
        sources.append(a, state.v1_source) catch return;
    }
    for (state.children.items) |child| {
        if (!leftFolder(store, child.id)) continue;
        const peeked = store.manager.peek(a, child.id) catch |err| {
            debug_trace.logf("convert", "action=CleanRefused session={s} err={s}", .{ child.id, @errorName(err) });
            continue;
        };
        ids.append(a, child.id) catch return;
        sources.append(a, peeked.state.v1_source) catch return;
    }
    if (ids.items.len == 0) return;
    var v1 = session_store.Store.initReadOnlyFromHome(alloc, store.home, "/") catch |err| {
        debug_trace.logf("convert", "action=CleanRefused session={s} err={s}", .{ root_id, @errorName(err) });
        return;
    };
    defer v1.deinit(alloc);
    for (ids.items, sources.items) |id, raw| {
        const source = (parseV1Source(a, raw) catch return) orelse {
            debug_trace.logf("convert", "action=Kept session={s} reason=no_source", .{id});
            continue;
        };
        if (source.keeps()) {
            debug_trace.logf("convert", "action=Kept session={s} reason=left_out", .{id});
            continue;
        }
        var locked = (v1_conversion.tryLockLeftover(alloc, &v1, id) catch |err| {
            debug_trace.logf("convert", "action=CleanRefused session={s} err={s}", .{ id, @errorName(err) });
            continue;
        }) orelse {
            debug_trace.logf("convert", "action=Kept session={s} reason=busy", .{id});
            continue;
        };
        defer v1_conversion.releaseLocked(alloc, &locked);
        const fingerprint = v1_conversion.fingerprintOf(a, &locked.dir) catch |err| {
            debug_trace.logf("convert", "action=CleanRefused session={s} err={s}", .{ id, @errorName(err) });
            continue;
        };
        if (!std.mem.eql(u8, &fingerprint, source.fingerprint.text)) {
            debug_trace.logf("convert", "action=Kept session={s} reason=changed", .{id});
            continue;
        }
        if (v1_conversion.removeFolder(&v1, id, "leftover")) debug_trace.logf("convert", "action=Cleaned session={s}", .{id});
    }
}

fn leftFolder(store: *Store, id: []const u8) bool {
    return v1_conversion.hasFolder(store.home, id) catch |err| {
        debug_trace.logf("convert", "action=CleanRefused session={s} err={s}", .{ id, @errorName(err) });
        return false;
    };
}

pub fn noLatestError(store: *Store, alloc: Allocator) error{ OutOfMemory, NoSavedSessions, NoReadableSessions } {
    const unreadable = v1_conversion.hasUnreadable(alloc, store.home) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => false,
    };
    return if (unreadable) error.NoReadableSessions else error.NoSavedSessions;
}

fn newestListed(store: *Store, alloc: Allocator, workspace: []const u8) !?[]u8 {
    var page = try listPage(store, alloc, workspace, null, 1);
    defer page.deinit(alloc);
    if (page.summaries.items.len == 0) return null;
    return try alloc.dupe(u8, page.summaries.items[0].id);
}

pub const ConvertReport = struct {
    converted: usize = 0,
    busy: usize = 0,
    unreadable: usize = 0,
    skipped: std.ArrayList(Skipped) = .empty,
    left_out: std.ArrayList(LeftOutFile) = .empty,
    kept_children: []KeptChild = &.{},

    pub const LeftOutFile = struct {
        id: []u8,
        file: LeftOut,
    };

    pub const file_limit_bytes: u64 = sm.max_blob_bytes;

    pub const Skipped = struct {
        id: []u8,
        code: []const u8,
        reason: ?[]u8,
    };

    pub fn deinit(report: *ConvertReport, alloc: Allocator) void {
        for (report.skipped.items) |skipped| {
            alloc.free(skipped.id);
            if (skipped.reason) |reason| alloc.free(reason);
        }
        report.skipped.deinit(alloc);
        for (report.left_out.items) |entry| {
            alloc.free(entry.id);
            entry.file.deinit(alloc);
        }
        report.left_out.deinit(alloc);
        freeKeptChildren(alloc, report.kept_children);
        report.* = undefined;
    }

    fn skip(report: *ConvertReport, alloc: Allocator, id: []const u8, code: []const u8, reason: ?[]const u8) !void {
        debug_trace.logf("convert", "action=Skipped session={s} code={s} reason=\"{s}\"", .{ id, code, reason orelse "" });
        try report.skipped.ensureUnusedCapacity(alloc, 1);
        const owned_id = try alloc.dupe(u8, id);
        errdefer alloc.free(owned_id);
        const owned_reason = if (reason) |text| try alloc.dupe(u8, text) else null;
        report.skipped.appendAssumeCapacity(.{ .id = owned_id, .code = code, .reason = owned_reason });
        if (std.mem.eql(u8, code, "SessionBusy")) report.busy += 1 else report.unreadable += 1;
    }
};

pub fn convertAll(store: *Store, alloc: Allocator) !ConvertReport {
    io_mod.e2eFailIfDurableMutationAttempted();
    var report: ConvertReport = .{};
    errdefer report.deinit(alloc);
    const roots = try v1_conversion.rootIds(alloc, store.home);
    defer {
        for (roots) |root| root.deinit(alloc);
        alloc.free(roots);
    }
    var reason: [v1_conversion.Problem.capacity]u8 = undefined;
    for (roots) |root| {
        const id = root.id;
        if (store.manager.peek(alloc, id)) |peeked_value| {
            var peeked = peeked_value;
            defer peeked.deinit(alloc);
            cleanLeftovers(store, alloc, id, &peeked.state);
            continue;
        } else |err| switch (err) {
            error.NotFound, error.InvalidArgument => {},
            else => {
                try report.skip(alloc, id, "InvalidSessionFormat", std.mem.print(&reason, "the new store can't read its copy ({s})", .{@errorName(err)}) catch null);
                continue;
            },
        }
        if (root.unreadable) |why| {
            try report.skip(alloc, id, "InvalidSessionFormat", why);
            continue;
        }
        var conversion: Conversion = .{ .store = store, .alloc = alloc, .host = .ask, .started = io_mod.nanoTimestamp(), .notice = store.notice };
        defer conversion.deinit();
        const outcome = conversion.family(id, 0) catch |err| switch (err) {
            error.OutOfMemory, error.NoSpaceLeft, error.ReadOnlyFileSystem => return err,
            error.SessionNotFound => continue,
            error.SessionBusy => {
                try report.skip(alloc, id, "SessionBusy", null);
                continue;
            },
            error.InvalidSessionFormat => {
                try report.skip(alloc, id, "InvalidSessionFormat", store.problem.text());
                continue;
            },
            else => {
                try report.skip(alloc, id, "InvalidSessionFormat", std.mem.print(&reason, "the conversion failed ({s})", .{@errorName(err)}) catch null);
                continue;
            },
        };
        if (outcome == .converted) {
            report.converted += 1;
            const ms = @as(f64, @floatFromInt(io_mod.nanoTimestamp() - conversion.started)) / std.time.ns_per_ms;
            debug_trace.logf("convert", "action=Converted session={s} members={d} turns={d} files={d} ms={d:.3}", .{ id, conversion.members, conversion.turns, conversion.files, ms });
            try report.left_out.ensureUnusedCapacity(alloc, conversion.left_out.items.len);
            for (conversion.left_out.items, 0..) |file, index| {
                const owned_root = alloc.dupe(u8, id) catch |err| {
                    const rest = conversion.left_out.items[index..];
                    @memmove(conversion.left_out.items[0..rest.len], rest);
                    conversion.left_out.shrinkRetainingCapacity(rest.len);
                    return err;
                };
                report.left_out.appendAssumeCapacity(.{ .id = owned_root, .file = file });
            }
            conversion.left_out.clearRetainingCapacity();
        }
    }
    report.kept_children = try keptChildren(store, alloc);
    return report;
}

pub const KeptChild = struct {
    id: []u8,
    reason: []u8,
    keeps: bool = false,
};

pub fn freeKeptChildren(alloc: Allocator, kept: []KeptChild) void {
    for (kept) |child| {
        alloc.free(child.id);
        alloc.free(child.reason);
    }
    alloc.free(kept);
}

fn keptChildren(store: *Store, alloc: Allocator) ![]KeptChild {
    var complete = true;
    return keptChildrenUntil(store, alloc, null, &complete);
}

fn keptChildrenUntil(store: *Store, alloc: Allocator, stop: ?sm.Stop, complete: *bool) ![]KeptChild {
    const strays = v1_conversion.strayChildren(alloc, store.home, stop, complete) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => {
            debug_trace.logf("convert", "action=ChildrenUnlisted err={s}", .{@errorName(err)});
            return &.{};
        },
    };
    defer {
        for (strays) |stray| stray.deinit(alloc);
        alloc.free(strays);
    }
    var kept: std.ArrayList(KeptChild) = .empty;
    errdefer {
        for (kept.items) |child| {
            alloc.free(child.id);
            alloc.free(child.reason);
        }
        kept.deinit(alloc);
    }
    try kept.ensureTotalCapacity(alloc, strays.len);
    for (strays) |stray| {
        const verdict = try strayReason(store, alloc, stray);
        errdefer alloc.free(verdict.reason);
        debug_trace.logf("convert", "action=KeptChild session={s} reason=\"{s}\"", .{ stray.id, verdict.reason });
        kept.appendAssumeCapacity(.{ .id = try alloc.dupe(u8, stray.id), .reason = verdict.reason, .keeps = verdict.keeps });
    }
    return kept.toOwnedSlice(alloc);
}

const StrayVerdict = struct { reason: []u8, keeps: bool = false };

fn strayReason(store: *Store, alloc: Allocator, stray: v1_conversion.Stray) !StrayVerdict {
    if (store.manager.peek(alloc, stray.id)) |peeked_value| {
        var peeked = peeked_value;
        defer peeked.deinit(alloc);
        var scratch = std.heap.ArenaAllocator.init(alloc);
        defer scratch.deinit();
        const source = try parseV1Source(scratch.allocator(), peeked.state.v1_source);
        return .{ .reason = try convertedReason(alloc, source), .keeps = if (source) |known| known.keeps() else false };
    } else |err| switch (err) {
        error.NotFound, error.InvalidArgument => {},
        error.OutOfMemory => return err,
        else => return .{ .reason = try alloc.print("fx can't read its converted copy ({s}), so this folder stays as it is", .{@errorName(err)}) },
    }
    const parent = stray.parent orelse return .{ .reason = try alloc.dupe(u8, "it names no parent session, so no fx opens it") };
    return .{ .reason = try switch (stray.parent_kind) {
        .child => alloc.print("it is a subagent of the earlier subagent {s}, which no fx opens", .{parent}),
        .unreadable => alloc.print("its parent session {s} can't be read, so it stays with it", .{parent}),
        .absent => if (store.manager.peek(alloc, parent)) |peeked_value| blk: {
            var peeked = peeked_value;
            defer peeked.deinit(alloc);
            break :blk switch (peeked.role) {
                .child => alloc.print("it is a subagent of the earlier subagent {s}, which no fx opens", .{parent}),
                .root => alloc.print("its parent {s} does not list it, so no fx opens it", .{parent}),
            };
        } else |_| alloc.print("its parent session {s} is gone, so no fx opens it", .{parent}),
    } };
}

fn convertedReason(alloc: Allocator, source: ?V1Source) ![]u8 {
    const known = source orelse V1Source{};
    const count = known.leftOutCount();
    if (count == 1 and known.left_out.len == 1) return alloc.print("fx converted it already without {s}, so this folder keeps it", .{known.left_out[0].file.text});
    if (count > 0) return alloc.print("fx converted it already without {d} of its files, so this folder keeps them", .{count});
    return alloc.dupe(u8, "fx converted it already, so anything an older fx added since stays only in this folder");
}

const ConversionStorageError = error{ NoSpaceLeft, AccessDenied, ReadOnlyFileSystem, FileTooBig, SessionStoreUnavailable };

fn conversionStorageFailed(comptime step: []const u8, err: anyerror) ConversionStorageError {
    debug_trace.logf("convert", "action=StoreFailed step=" ++ step ++ " err={s}", .{@errorName(err)});
    return switch (err) {
        error.NoSpaceLeft => error.NoSpaceLeft,
        error.AccessDenied, error.PermissionDenied => error.AccessDenied,
        error.ReadOnlyFileSystem => error.ReadOnlyFileSystem,
        error.FileTooBig => error.FileTooBig,
        else => error.SessionStoreUnavailable,
    };
}

fn copyFailed(id: []const u8, err: anyerror) bool {
    debug_trace.logf("session", "event=sessions_v2_files_copy_incomplete session={s} err={s}", .{ id, @errorName(err) });
    return false;
}

const max_copy_depth = 8;

fn copyTree(comptime openSource: anytype, source: *io_mod.VerifiedDir, target: *io_mod.VerifiedDir, depth: usize) bool {
    const io = io_mod.getIo();
    var complete = true;
    var it = source.dir.iterate();
    while (it.next(io) catch |err| return copyFailed("tree", err)) |entry| switch (entry.kind) {
        .directory => {
            if (depth + 1 == max_copy_depth) {
                complete = copyFailed(entry.name, error.TooDeep);
                continue;
            }
            var from = (openSource(source, entry.name) catch |err| {
                complete = copyFailed(entry.name, err);
                continue;
            }) orelse continue;
            defer from.close();
            var to = io_mod.openOrCreateVerifiedPrivateDir(target, entry.name) catch |err| {
                complete = copyFailed(entry.name, err);
                continue;
            };
            defer to.close();
            if (!copyTree(openSource, &from, &to, depth + 1)) complete = false;
        },
        .file => copyFile(source.dir, target.dir, entry.name) catch |err| {
            complete = copyFailed(entry.name, err);
        },
        else => complete = copyFailed(entry.name, error.NotAFile),
    };
    return complete;
}

fn copyFile(from: std.Io.Dir, to: std.Io.Dir, name: []const u8) !void {
    var source = try io_mod.openExistingReadOnlyRegularFile(from, name, .no_follow);
    defer source.close(io_mod.getIo());
    try copyOpenedFile(&source, to, name);
}

fn copyOpenedFile(source: *std.Io.File, to: std.Io.Dir, name: []const u8) !void {
    const io = io_mod.getIo();
    var target = try to.createFile(io, name, .{ .exclusive = true, .permissions = .fromMode(0o600), .resolve_beneath = true });
    defer target.close(io);
    var buffer: [16 * 1024]u8 = undefined;
    var offset: u64 = 0;
    while (true) {
        const n = try source.readPositional(io, &.{&buffer}, offset);
        if (n == 0) break;
        try target.writePositionalAll(io, buffer[0..n], offset);
        offset += n;
    }
}

const TurnNumbers = struct {
    alloc: Allocator,
    list: *std.ArrayList(?u64),
    trim: *Trim,
};

fn restoreFrom(src: Source, alloc: Allocator, sa: Allocator, state: sm.State, numbers: ?TurnNumbers) !Restored {
    var restored = try settingsFrom(alloc, sa, state);
    errdefer restored.deinit(alloc);

    var history: std.ArrayList(types.HistoryTurn) = .empty;
    errdefer {
        for (history.items) |turn| types.freeHistoryTurn(alloc, turn);
        history.deinit(alloc);
    }
    var from: sm.From = .start;
    var skip_offset: ?u64 = null;
    var covered: types.ContextHistoryCut = .{};
    var keep_from_turn: ?u64 = null;
    if (state.compaction_offset) |offset| {
        const cursor: sm.Cursor = .{ .offset = offset, .seq = state.last_compaction_seq.? };
        var page = try src.read(sa, .{ .at = cursor }, 1);
        defer page.deinit();
        const data = compactedData(&page) orelse {
            debug_trace.logf("session", "event=sessions_v2_compaction_unreadable session={s} offset={d}", .{ src.id, offset });
            return error.InvalidSessionFormat;
        };
        const compacted = try decodeCompacted(sa, data);
        const line_turn = page.entries[0].body.?.compacted.turn;
        try history.ensureUnusedCapacity(alloc, 1);
        if (numbers) |n| try n.list.append(n.alloc, null);
        history.appendAssumeCapacity(.{ .compacted_summary = .{
            .summary = try alloc.dupe(u8, compacted.summary.text),
            .removed_turn_count = compacted.removed_turn_count,
            .compaction_count = compacted.compaction_count,
            .root_user_messages_complete = false,
            .permission_feedback_complete = false,
        } });
        skip_offset = offset;
        from = .{ .at = cursor };
        if (compacted.keep_from_turn) |turn| from = .{ .at = try src.findTurnStart(sa, cursor, turn) };
        covered = .{ .tool_steps = compacted.keep_tool_steps, .steering = compacted.keep_steering };
        keep_from_turn = compacted.keep_from_turn;
        if (line_turn) |turn| if (try src.givenUpStoppedTurn(sa, cursor, turn)) |stopped| {
            if (keep_from_turn == null or keep_from_turn.? == turn or keep_from_turn.? == stopped) {
                debug_trace.logf("session", "event=sessions_v2_compaction_cut_given_up session={s} turn={d} kept_whole={d} tool_steps={d} steering={d}", .{ src.id, turn, stopped, covered.tool_steps, covered.steering });
                keep_from_turn = stopped;
                covered = .{};
                from = .{ .at = try src.findTurnStart(sa, cursor, stopped) };
            }
        };
    }
    var sink: RestoreSink = .{ .alloc = alloc, .history = &history, .numbers = numbers };
    var replay_sink = ReplaySink.init(&sink);
    var kept: KeptTurns = .{ .keep_from_turn = keep_from_turn, .keep_tool_steps = covered.tool_steps };
    replay_sink.kept = &kept;
    try replay(src, alloc, sa, from, skip_offset, replay_sink);
    if (skip_offset != null) history.items[0].compacted_summary.kept_turns = kept.count;
    if (numbers) |n| n.trim.* = .{};
    const cut_turn_kept = sink.first_turn == null or sink.first_turn.? == keep_from_turn;
    if ((covered.tool_steps != 0 or covered.steering != 0) and !cut_turn_kept) {
        debug_trace.logf("session", "event=sessions_v2_compaction_cut_superseded session={s} cut_turn={?d} first_kept_turn={?d} tool_steps={d} steering={d}", .{ src.id, keep_from_turn, sink.first_turn, covered.tool_steps, covered.steering });
    } else if (covered.tool_steps != 0 or covered.steering != 0) {
        if (try trimFirstKept(alloc, sa, &history, covered, src.id)) {
            if (numbers) |n| n.trim.* = .{ .turn = n.list.items[1], .tool_steps = covered.tool_steps, .steering = covered.steering };
        }
    }
    restored.history = try history.toOwnedSlice(alloc);
    return restored;
}

fn trimFirstKept(alloc: Allocator, sa: Allocator, history: *std.ArrayList(types.HistoryTurn), covered: types.ContextHistoryCut, id: []const u8) !bool {
    if (history.items.len < 2) return false;
    const kept = history_range.contextHistoryRange(sa, history.items[1..2], covered, null) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            debug_trace.logf("session", "event=sessions_v2_compaction_cut_kept_whole session={s} tool_steps={d} steering={d} reason={s}", .{ id, covered.tool_steps, covered.steering, @errorName(err) });
            return false;
        },
    };
    const owned = try types.dupeHistoryTurn(alloc, kept[0]);
    types.freeHistoryTurn(alloc, history.items[1]);
    history.items[1] = owned;
    return true;
}

fn settingsFrom(alloc: Allocator, sa: Allocator, state: sm.State) !Restored {
    const language = if (state.language) |raw| try decodeLanguage(sa, raw) else types.ConversationLanguage.default();
    var restored: Restored = .{
        .history = &.{},
        .language = language,
        .created_at_ms = std.math.cast(i64, state.created_ms) orelse 0,
        .updated_at_ms = std.math.cast(i64, state.updated_ms) orelse 0,
    };
    errdefer restored.deinit(alloc);
    if (state.title) |raw| restored.title = try alloc.dupe(u8, try decodeSavedText(sa, raw));
    if (state.prefs) |raw| restored.preferences = try decodePreferences(alloc, raw);
    if (state.permissions) |raw| restored.permission_state = try session_codec.decodePermissionState(alloc, raw);
    return restored;
}

fn detailHistory(src: Source, alloc: Allocator) ![]types.HistoryTurn {
    var history: std.ArrayList(types.HistoryTurn) = .empty;
    errdefer {
        for (history.items) |turn| types.freeHistoryTurn(alloc, turn);
        history.deinit(alloc);
    }
    var sink: DetailSink = .{ .alloc = alloc, .history = &history };
    try replay(src, alloc, alloc, .start, null, ReplaySink.init(&sink));
    return history.toOwnedSlice(alloc);
}

const RestoreSink = struct {
    alloc: Allocator,
    history: *std.ArrayList(types.HistoryTurn),
    numbers: ?TurnNumbers,
    first_turn: ?u64 = null,
    restored_any: bool = false,

    fn turn(sink: *RestoreSink, value: types.HistoryTurn, number: ?u64) !void {
        errdefer types.freeHistoryTurn(sink.alloc, value);
        try sink.history.ensureUnusedCapacity(sink.alloc, 1);
        if (sink.numbers) |n| try n.list.append(n.alloc, number);
        if (!sink.restored_any) sink.first_turn = number;
        sink.restored_any = true;
        sink.history.appendAssumeCapacity(value);
    }

    fn summary(_: *RestoreSink, _: []const u8) !void {}
};

const DetailSink = struct {
    alloc: Allocator,
    history: *std.ArrayList(types.HistoryTurn),
    turns: usize = 0,
    compactions: usize = 0,

    fn turn(sink: *DetailSink, value: types.HistoryTurn, _: ?u64) !void {
        errdefer types.freeHistoryTurn(sink.alloc, value);
        try sink.history.append(sink.alloc, value);
        sink.turns += 1;
    }

    fn summary(sink: *DetailSink, data: []const u8) !void {
        var arena = std.heap.ArenaAllocator.init(sink.alloc);
        defer arena.deinit();
        const compacted = try decodeCompacted(arena.allocator(), data);
        const text = try sink.alloc.dupe(u8, compacted.summary.text);
        errdefer sink.alloc.free(text);
        try sink.history.append(sink.alloc, .{ .compacted_summary = .{
            .summary = text,
            .removed_turn_count = sink.turns,
            .compaction_count = sink.compactions + 1,
            .root_user_messages_complete = false,
            .permission_feedback_complete = false,
        } });
        sink.compactions += 1;
    }
};

fn resumedOf(alloc: Allocator, restored: *Restored, id: []const u8, workspace: []const u8) !Resumed {
    const id_copy = try alloc.dupe(u8, id);
    errdefer alloc.free(id_copy);
    const origin = try alloc.dupe(u8, workspace);
    errdefer alloc.free(origin);
    const workspace_copy = try alloc.dupe(u8, workspace);
    errdefer alloc.free(workspace_copy);
    const preferences = restored.preferences orelse return error.InvalidSessionFormat;
    restored.preferences = null;
    const resumed: Resumed = .{
        .state = .{
            .id = id_copy,
            .origin_workspace_root = origin,
            .workspace_root = workspace_copy,
            .created_at_ms = restored.created_at_ms,
            .updated_at_ms = restored.updated_at_ms,
            .conversation_language = restored.language,
            .preferences = preferences,
            .history = restored.history,
            .total_input_tokens = 0,
            .total_output_tokens = 0,
            .permission_state = restored.permission_state orelse .{},
        },
        .title = restored.title,
    };
    restored.history = &.{};
    restored.permission_state = null;
    restored.title = null;
    return resumed;
}

fn lastStarted(entry: sm.Entry) ?u64 {
    return switch (entry.body.?) {
        .item => |piece| piece.turn,
        else => null,
    };
}

const ReplaySink = struct {
    context: *anyopaque,
    turn_fn: *const fn (*anyopaque, types.HistoryTurn, ?u64) anyerror!void,
    summary_fn: *const fn (*anyopaque, []const u8) anyerror!void,
    damaged: ?*bool = null,
    kept: ?*KeptTurns = null,

    fn init(sink: anytype) ReplaySink {
        const SinkPtr = @TypeOf(sink);
        const Callbacks = struct {
            fn turn(context: *anyopaque, value: types.HistoryTurn, number: ?u64) anyerror!void {
                const typed: SinkPtr = @ptrCast(@alignCast(context));
                return typed.turn(value, number);
            }

            fn summary(context: *anyopaque, data: []const u8) anyerror!void {
                const typed: SinkPtr = @ptrCast(@alignCast(context));
                return typed.summary(data);
            }
        };
        return .{ .context = @ptrCast(sink), .turn_fn = Callbacks.turn, .summary_fn = Callbacks.summary };
    }

    fn turn(sink: ReplaySink, value: types.HistoryTurn, number: ?u64) anyerror!void {
        return sink.turn_fn(sink.context, value, number);
    }

    fn summary(sink: ReplaySink, data: []const u8) anyerror!void {
        return sink.summary_fn(sink.context, data);
    }
};

const KeptTurns = struct {
    keep_from_turn: ?u64,
    keep_tool_steps: usize,
    count: usize = 0,

    fn openKept(self: *const KeptTurns, builder: *const session_log.ConversationTurnBuilder, open_turn: ?u64, running_step: bool) bool {
        if (builder.isIdle()) return false;
        const covered = if (open_turn != null and open_turn == self.keep_from_turn) self.keep_tool_steps else 0;
        const open_step = running_step or builder.pending_replay != null or builder.calls.items.len != 0;
        return builder.steps.items.len + @intFromBool(open_step) > covered;
    }
};

fn hasUnfinishedRunning(running: []const session_event.ConversationToolCall, represented: []const []const u8) bool {
    for (running) |call| if (!containsId(represented, call.call_id)) return true;
    return false;
}

const KeptCopy = struct {
    prompt: []const u8,
    call_ids: []const []const u8,
    replies: []const []const u8,

    fn of(arena: Allocator, builder: *const session_log.ConversationTurnBuilder, running: []const session_event.ConversationToolCall) !KeptCopy {
        var ids: std.ArrayList([]const u8) = .empty;
        var replies: std.ArrayList([]const u8) = .empty;
        for (builder.steps.items) |step| {
            for (step.tool_calls) |call| try ids.append(arena, try arena.dupe(u8, call.id));
            if (step.provider_replay) |state| try replies.append(arena, try arena.dupe(u8, &replyDigest(state)));
        }
        for (builder.calls.items) |call| try ids.append(arena, try arena.dupe(u8, call.id));
        for (running) |call| try ids.append(arena, try arena.dupe(u8, call.call_id));
        if (builder.pending_replay) |state| try replies.append(arena, try arena.dupe(u8, &replyDigest(state)));
        const prompt = if (builder.user) |user| user.text else "";
        return .{ .prompt = try arena.dupe(u8, prompt), .call_ids = ids.items, .replies = replies.items };
    }

    fn replyDigest(state: types.ProviderReplay) [std.crypto.hash.sha2.Sha256.digest_length]u8 {
        var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(state.parts_json, &digest, .{});
        return digest;
    }
};

fn forgetKeptCopy(kept_copy: *?KeptCopy, copy_prompt: *bool, arena: *std.heap.ArenaAllocator) void {
    kept_copy.* = null;
    copy_prompt.* = false;
    _ = arena.reset(.retain_capacity);
}

fn countKept(sink: ReplaySink, kept: bool) void {
    if (!kept) return;
    if (sink.kept) |counted| counted.count += 1;
}

const HeldTurn = struct {
    turn: types.HistoryTurn,
    number: u64,
    kept: bool = false,
};

fn sinkHeld(sink: ReplaySink, held: *?HeldTurn) !void {
    const value = held.* orelse return;
    held.* = null;
    countKept(sink, value.kept);
    try sink.turn(value.turn, value.number);
}

fn dropReplaced(alloc: Allocator, replaced: *?HeldTurn) void {
    const value = replaced.* orelse return;
    replaced.* = null;
    types.freeHistoryTurn(alloc, value.turn);
}

fn continuedExtends(a: Allocator, data: []const u8) Allocator.Error!bool {
    const Marker = struct { extends: bool = false };
    const marker = json_decode.parseFromSliceLeaky(Marker, a, data, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    return marker.extends;
}

fn continuedCrashes(a: Allocator, data: []const u8) u8 {
    const Marker = struct { crashes: u64 = 0 };
    const marker = json_decode.parseFromSliceLeaky(Marker, a, data, .{ .ignore_unknown_fields = true }) catch return 0;
    return @intCast(@min(marker.crashes, std.math.maxInt(u8)));
}

const JoinedTurn = struct {
    turn: types.HistoryTurn,
    number: ?u64,
    held_kept: bool = false,
};

fn joinHeld(alloc: Allocator, held: *?HeldTurn, continues_held: *bool, turn: types.HistoryTurn, number: ?u64) !JoinedTurn {
    if (!continues_held.*) return .{ .turn = turn, .number = number };
    continues_held.* = false;
    const value = held.* orelse {
        types.freeHistoryTurn(alloc, turn);
        return error.InvalidConversationFrame;
    };
    held.* = null;
    return .{ .turn = try mergeContinued(alloc, value.turn, turn), .number = value.number, .held_kept = value.kept };
}

fn abandonContinuation(alloc: Allocator, session_id: []const u8, reason: []const u8, builder: *session_log.ConversationTurnBuilder, continues_held: *bool) void {
    if (!continues_held.*) return;
    continues_held.* = false;
    if (!builder.isIdle()) debug_trace.logf("session", "event=sessions_v2_replay_continuation_abandoned session={s} dropped=continuation_pieces reason={s}", .{ session_id, reason });
    builder.deinit();
    builder.* = session_log.ConversationTurnBuilder.init(alloc);
}

fn freeMovedList(comptime T: type, alloc: Allocator, list: []T) void {
    if (list.len > 0) alloc.free(list);
}

fn joinedList(comptime T: type, alloc: Allocator, first: []T, second: []T) ![]T {
    if (first.len + second.len == 0) return &.{};
    const joined = try alloc.alloc(T, first.len + second.len);
    @memcpy(joined[0..first.len], first);
    @memcpy(joined[first.len..], second);
    return joined;
}

fn mergeContinued(alloc: Allocator, earlier: types.HistoryTurn, later: types.HistoryTurn) !types.HistoryTurn {
    var first = earlier;
    var second = later;
    errdefer {
        types.freeHistoryTurn(alloc, first);
        types.freeHistoryTurn(alloc, second);
    }
    if (std.meta.activeTag(first) != .interrupted) return error.InvalidConversationFrame;
    const head: *types.InterruptedHistoryTurn = &first.interrupted;
    const tail: *types.ExecutionMemory = switch (second) {
        .assistant => |*value| &value.execution,
        .interrupted => |*value| &value.execution,
        .compacted_summary => return error.InvalidConversationFrame,
    };
    const head_steps = head.execution.tool_steps.len;

    const tool_steps = try joinedList(types.ToolExecutionStep, alloc, head.execution.tool_steps, tail.tool_steps);
    errdefer freeMovedList(types.ToolExecutionStep, alloc, tool_steps);
    const files = try joinedList(types.FileEvidence, alloc, head.execution.files, tail.files);
    errdefer freeMovedList(types.FileEvidence, alloc, files);
    const steering = try joinedList(types.PersistedSteering, alloc, head.execution.steering, tail.steering);
    errdefer freeMovedList(types.PersistedSteering, alloc, steering);
    const context_notes = try joinedList(types.PersistedContextNote, alloc, head.execution.context_notes, tail.context_notes);
    errdefer freeMovedList(types.PersistedContextNote, alloc, context_notes);
    const model_calls = try joinedList(types.ModelCallRecord, alloc, head.execution.model_calls, tail.model_calls);
    errdefer freeMovedList(types.ModelCallRecord, alloc, model_calls);
    const bridge_calls = try joinedList(types.BridgeCallRecord, alloc, head.execution.bridge_calls, tail.bridge_calls);
    errdefer freeMovedList(types.BridgeCallRecord, alloc, bridge_calls);

    for (steering[head.execution.steering.len..]) |*entry| entry.after_tool_step_count += head_steps;
    for (context_notes[head.execution.context_notes.len..]) |*note| note.after_tool_step_count += head_steps;
    freeMovedList(types.ToolExecutionStep, alloc, head.execution.tool_steps);
    freeMovedList(types.FileEvidence, alloc, head.execution.files);
    freeMovedList(types.PersistedSteering, alloc, head.execution.steering);
    freeMovedList(types.PersistedContextNote, alloc, head.execution.context_notes);
    freeMovedList(types.ModelCallRecord, alloc, head.execution.model_calls);
    freeMovedList(types.BridgeCallRecord, alloc, head.execution.bridge_calls);
    freeMovedList(types.ToolExecutionStep, alloc, tail.tool_steps);
    freeMovedList(types.FileEvidence, alloc, tail.files);
    freeMovedList(types.PersistedSteering, alloc, tail.steering);
    freeMovedList(types.PersistedContextNote, alloc, tail.context_notes);
    freeMovedList(types.ModelCallRecord, alloc, tail.model_calls);
    freeMovedList(types.BridgeCallRecord, alloc, tail.bridge_calls);
    var runtime_context = head.execution.runtime_context;
    if (tail.runtime_context) |texts| {
        if (runtime_context == null) runtime_context = texts else types.freeRuntimeContext(alloc, texts);
    }
    var toolbox_menu = head.execution.toolbox_menu;
    if (tail.toolbox_menu) |menu| {
        if (toolbox_menu == null) toolbox_menu = menu else alloc.free(menu.text);
    }
    const toolbox_noted = tail.toolbox_noted orelse head.execution.toolbox_noted;
    const turn_summary = tail.turn_summary orelse head.execution.turn_summary;
    const execution: types.ExecutionMemory = .{
        .tool_steps = tool_steps,
        .files = files,
        .steering = steering,
        .context_notes = context_notes,
        .runtime_context = runtime_context,
        .toolbox_menu = toolbox_menu,
        .toolbox_noted = toolbox_noted,
        .turn_effort = head.execution.turn_effort orelse tail.turn_effort,
        .effort_update = if (head.execution.turn_effort != null) head.execution.effort_update else tail.effort_update,
        .turn_summary = turn_summary,
        .model_calls = model_calls,
        .bridge_calls = bridge_calls,
    };

    var user = head.user;
    const later_user: *types.UserTurn = switch (second) {
        .assistant => |*value| &value.user,
        .interrupted => |*value| &value.user,
        .compacted_summary => unreachable,
    };
    if (later_user.work_id) |work_id| {
        if (user.work_id) |old| alloc.free(old);
        user.work_id = work_id;
        later_user.work_id = null;
    }
    if (head.assistant) |text| alloc.free(text);
    if (head.tool_call) |call| types.freeToolCall(alloc, call);
    types.freeCompletedToolNames(alloc, head.completed_tool_names);
    if (head.cancelled_command) |presentation| types.freeCancelledCommandPresentation(alloc, presentation);
    if (head.cancelled_wait) |presentation| types.freeCancelledWaitPresentation(alloc, presentation);
    switch (second) {
        .assistant => |value| {
            types.freeUserTurn(alloc, value.user);
            return .{ .assistant = .{
                .user = user,
                .assistant = value.assistant,
                .execution = execution,
                .provider_replay = value.provider_replay,
            } };
        },
        .interrupted => |value| {
            types.freeUserTurn(alloc, value.user);
            return .{ .interrupted = .{
                .user = user,
                .assistant = value.assistant,
                .tool_call = value.tool_call,
                .completed_tool_names = value.completed_tool_names,
                .execution = execution,
                .cancelled_command = value.cancelled_command,
                .cancelled_wait = value.cancelled_wait,
                .terminal_reason = value.terminal_reason,
                .cancellation_origin = value.cancellation_origin,
                .stopped_by_exit = value.stopped_by_exit,
                .yielded = value.yielded,
            } };
        },
        .compacted_summary => unreachable,
    }
}

noinline fn replay(
    src: Source,
    alloc: Allocator,
    sa: Allocator,
    start: sm.From,
    skip_offset: ?u64,
    sink: ReplaySink,
) !void {
    var builder = session_log.ConversationTurnBuilder.init(alloc);
    defer builder.deinit();
    var interrupted_item = false;
    var superseded = false;
    var yield_item = false;
    var continues = false;
    var extends = false;
    var continues_held = false;
    var held: ?HeldTurn = null;
    defer if (held) |value| types.freeHistoryTurn(alloc, value.turn);
    var replaced: ?HeldTurn = null;
    defer if (replaced) |value| types.freeHistoryTurn(alloc, value.turn);
    var passed_skip = false;
    var open_turn: ?u64 = null;
    var open_kept = false;
    var copy_arena = std.heap.ArenaAllocator.init(alloc);
    defer copy_arena.deinit();
    var kept_copy: ?KeptCopy = null;
    var copy_prompt = false;
    var piece_arena = std.heap.ArenaAllocator.init(alloc);
    defer piece_arena.deinit();
    var turn_arena = std.heap.ArenaAllocator.init(alloc);
    defer turn_arena.deinit();
    var running: std.ArrayList(session_event.ConversationToolCall) = .empty;
    var represented: std.ArrayList([]const u8) = .empty;
    var running_text: ?[]const u8 = null;
    var from = start;
    while (true) {
        var page = try src.read(sa, from, replay_page_lines);
        defer page.deinit();
        for (page.entries) |entry| {
            _ = piece_arena.reset(.retain_capacity);
            const pa = piece_arena.allocator();
            if (skip_offset) |offset| if (entry.offset == offset) {
                passed_skip = true;
                const running_step = running_text != null or hasUnfinishedRunning(running.items, represented.items);
                open_kept = if (sink.kept) |counted| counted.openKept(&builder, open_turn, running_step) else false;
                continue;
            };
            const body = entry.body orelse continue;
            switch (body) {
                .turn_started => |started| {
                    dropReplaced(alloc, &replaced);
                    open_turn = started.turn;
                    open_kept = false;
                    copy_prompt = false;
                    interrupted_item = false;
                    superseded = false;
                    yield_item = false;
                    continues = false;
                    extends = false;
                    _ = turn_arena.reset(.retain_capacity);
                    running = .empty;
                    represented = .empty;
                    running_text = null;
                },
                .item => |piece| {
                    if (std.mem.eql(u8, piece.type, yielded_type)) {
                        yield_item = true;
                        continue;
                    }
                    if (std.mem.eql(u8, piece.type, continued_type)) {
                        continues = true;
                        extends = try continuedExtends(pa, try src.pieceData(pa, piece));
                        continue;
                    }
                    const is_record = std.mem.eql(u8, piece.type, recovery_type) or
                        std.mem.eql(u8, piece.type, own_resend_type) or
                        std.mem.eql(u8, piece.type, model_recovery_type) or
                        std.mem.eql(u8, piece.type, closing_type);
                    if (!is_record) yield_item = false;
                    const is_capture = std.mem.eql(u8, piece.type, workspace_capture_type);
                    const is_superseded = std.mem.eql(u8, piece.type, superseded_type);
                    if (held != null and !continues_held and !is_record and !is_capture and !is_superseded and !std.mem.eql(u8, piece.type, itemType(.user).?)) try sinkHeld(sink, &held);
                    if (std.mem.eql(u8, piece.type, superseded_type)) {
                        superseded = true;
                        continue;
                    }
                    if (std.mem.eql(u8, piece.type, recovery_type)) continue;
                    if (std.mem.eql(u8, piece.type, closing_type)) continue;
                    if (std.mem.eql(u8, piece.type, own_resend_type)) {
                        if (try parseOwnResend(pa, try src.pieceData(pa, piece))) |try_number| {
                            builder.noteOwnResend(try_number);
                        } else {
                            debug_trace.logf("session", "event=sessions_v2_own_resend_unreadable session={s} dropped=retry_try", .{src.id});
                        }
                        continue;
                    }
                    if (std.mem.eql(u8, piece.type, workspace_capture_type)) continue;
                    if (std.mem.eql(u8, piece.type, model_recovery_type)) continue;
                    const ta = turn_arena.allocator();
                    if (std.mem.eql(u8, piece.type, running_type)) {
                        const decoded = try decodePiece(ta, .tool_call, try src.pieceData(ta, piece), .alloc_always);
                        var call = decoded.tool_call;
                        const saved = types.savedArguments(call.arguments_json, call.argument_integrity);
                        call.arguments_json = saved.arguments_json;
                        call.argument_integrity = saved.argument_integrity;
                        try running.append(ta, call);
                        if (copy_prompt and containsId(kept_copy.?.call_ids, call.call_id)) open_kept = true;
                        continue;
                    }
                    if (std.mem.eql(u8, piece.type, running_assistant_type)) {
                        const value = try decodePiece(ta, .assistant, try src.pieceData(ta, piece), .alloc_always);
                        running_text = value.assistant.text;
                        continue;
                    }
                    if (std.mem.eql(u8, piece.type, file_review_type)) {
                        try attachFileReview(src, pa, &builder, piece);
                        continue;
                    }
                    if (std.mem.eql(u8, piece.type, bridge_call_type)) {
                        try attachBridgeCall(src, pa, &builder, piece);
                        continue;
                    }
                    if (std.mem.eql(u8, piece.type, cancelled_command_type)) {
                        try noteCancelledCommand(src, pa, &builder, piece);
                        continue;
                    }
                    if (std.mem.eql(u8, piece.type, cancelled_wait_type)) {
                        try noteCancelledWait(src, pa, &builder, piece);
                        continue;
                    }
                    if (std.mem.eql(u8, piece.type, subagent_started_type)) {
                        try noteSubagentStarted(src, pa, &builder, piece);
                        continue;
                    }
                    if (std.mem.eql(u8, piece.type, opened_record_type)) {
                        try noteOpenedRecord(src, pa, &builder, piece);
                        continue;
                    }
                    if (std.mem.eql(u8, piece.type, tool_display_output_type)) {
                        try noteToolDisplayOutput(src, pa, &builder, piece);
                        continue;
                    }
                    if (std.mem.eql(u8, piece.type, author_type)) {
                        try builder.setUserAuthor(try decodeAuthor(pa, try src.pieceData(pa, piece)));
                        continue;
                    }
                    if (std.mem.eql(u8, piece.type, child_report_type)) continue;
                    const kind = pieceKind(piece.type) orelse {
                        debug_trace.logf("session", "event=sessions_v2_unknown_item session={s} type={s} dropped=item", .{ src.id, piece.type });
                        continue;
                    };
                    const data = try src.pieceData(pa, piece);
                    if (kind == .user) {
                        const user = try src.withMovedImages(pa, try src.decodeUser(pa, data));
                        var continued_kept = false;
                        if (held) |value| {
                            if (continues and std.mem.eql(u8, value.turn.interrupted.user.text, user.text)) {
                                if (extends) {
                                    debug_trace.logf("session", "event=sessions_v2_replay_continued session={s} turn={d} merged=held", .{ src.id, value.number });
                                    continues_held = true;
                                } else {
                                    debug_trace.logf("session", "event=sessions_v2_replay_yielded session={s} turn={d} dropped=yielded_turn reason=continued", .{ src.id, value.number });
                                    continued_kept = value.kept;
                                    dropReplaced(alloc, &replaced);
                                    replaced = value;
                                    held = null;
                                }
                            } else try sinkHeld(sink, &held);
                        }
                        open_turn = piece.turn;
                        open_kept = continued_kept;
                        if (kept_copy) |copy| {
                            copy_prompt = std.mem.eql(u8, copy.prompt, user.text);
                            if (!copy_prompt) forgetKeptCopy(&kept_copy, &copy_prompt, &copy_arena);
                        }
                        try builder.begin(user);
                        builder.user.?.sent_at_ms = std.math.cast(i64, entry.ts_ms) orelse 0;
                        continue;
                    }
                    if (kind == .model_call) {
                        if (try decodeModelCall(pa, data)) |record| {
                            try builder.appendModelCall(record);
                        } else {
                            debug_trace.logf("session", "event=sessions_v2_model_call_unreadable session={s} dropped=call_record", .{src.id});
                        }
                        continue;
                    }
                    switch (try decodePiece(pa, kind, data, .alloc_if_needed)) {
                        .user => unreachable,
                        .model_call => unreachable,
                        .assistant => |value| {
                            running_text = null;
                            try builder.appendAssistant(value);
                            if (copy_prompt and value.provider_replay != null) {
                                const digest = KeptCopy.replyDigest(value.provider_replay.?);
                                if (containsId(kept_copy.?.replies, &digest)) open_kept = true;
                            }
                        },
                        .tool_call => |value| {
                            try builder.appendToolCall(value);
                            try represented.append(ta, try ta.dupe(u8, value.call_id));
                            if (copy_prompt and containsId(kept_copy.?.call_ids, value.call_id)) open_kept = true;
                        },
                        .tool_result => |value| {
                            try builder.appendToolResult(value);
                            try represented.append(ta, try ta.dupe(u8, value.call_id));
                        },
                        .steering => |value| try builder.appendSteering(value.text),
                        .context_note => |value| try builder.appendContextNote(value.text, value.sources),
                        .runtime_context => |value| try builder.setRuntimeContext(value.messages),
                        .turn_effort => |value| try builder.setTurnEffort(value.effort, value.update),
                        .toolbox_menu => |value| try builder.setToolboxMenu(value.text, value.entries_hash),
                        .toolbox_noted => |value| try builder.setToolboxNoted(value),
                        .turn_completed => |value| {
                            dropReplaced(alloc, &replaced);
                            const finished = try presentStoredResults(src, alloc, try builder.finishAssistant(value));
                            const joined = try joinHeld(alloc, &held, &continues_held, finished, lastStarted(entry));
                            countKept(sink, !passed_skip or open_kept or joined.held_kept);
                            forgetKeptCopy(&kept_copy, &copy_prompt, &copy_arena);
                            try sink.turn(joined.turn, joined.number);
                        },
                        .interrupted => |value| {
                            interrupted_item = true;
                            dropReplaced(alloc, &replaced);
                            const finished = try presentStoredResults(src, alloc, try builder.finishInterrupted(value));
                            const joined = try joinHeld(alloc, &held, &continues_held, finished, lastStarted(entry));
                            countKept(sink, !passed_skip or open_kept or joined.held_kept);
                            forgetKeptCopy(&kept_copy, &copy_prompt, &copy_arena);
                            try sink.turn(joined.turn, joined.number);
                        },
                        .context_checkpoint => return error.InvalidConversationFrame,
                    }
                },
                .turn_interrupted => |ended| {
                    if (superseded) {
                        debug_trace.logf("session", "event=sessions_v2_replay_superseded session={s} turn={d} dropped=stale_turn", .{ src.id, ended.turn });
                        forgetKeptCopy(&kept_copy, &copy_prompt, &copy_arena);
                        if (open_kept) kept_copy = try KeptCopy.of(copy_arena.allocator(), &builder, running.items);
                        builder.deinit();
                        builder = session_log.ConversationTurnBuilder.init(alloc);
                        continues_held = false;
                        superseded = false;
                        if (replaced) |value| {
                            replaced = null;
                            if (held == null) {
                                debug_trace.logf("session", "event=sessions_v2_replay_continuation_superseded session={s} turn={d} kept=held_turn", .{ src.id, value.number });
                                held = value;
                            } else types.freeHistoryTurn(alloc, value.turn);
                        }
                        continue;
                    }
                    dropReplaced(alloc, &replaced);
                    if (interrupted_item or builder.isIdle()) continue;
                    if (!continues_held) try sinkHeld(sink, &held);
                    var turn = try builder.finishInterrupted(.{ .reason = switch (ended.reason) {
                        .cancel, .closed => .cancelled,
                        .failed, .crash => .failed,
                    } });
                    turn.interrupted.stopped_by_exit = switch (ended.reason) {
                        .crash, .closed => true,
                        .cancel, .failed => false,
                    };
                    const answered = answerRunning(alloc, &turn.interrupted, running.items, represented.items, running_text) catch |err| {
                        types.freeHistoryTurn(alloc, turn);
                        return err;
                    };
                    if (answered > 0) debug_trace.logf("session", "event=sessions_v2_replay_unfinished_tools session={s} turn={d} calls={d}", .{ src.id, ended.turn, answered });
                    var shown = try presentStoredResults(src, alloc, turn);
                    if (ended.reason == .closed or ended.reason == .crash) {
                        shown.interrupted.yielded = yield_item;
                        const joined = try joinHeld(alloc, &held, &continues_held, shown, ended.turn);
                        held = .{ .turn = joined.turn, .number = joined.number orelse ended.turn, .kept = !passed_skip or open_kept or joined.held_kept };
                    } else {
                        const joined = try joinHeld(alloc, &held, &continues_held, shown, ended.turn);
                        countKept(sink, !passed_skip or open_kept or joined.held_kept);
                        try sink.turn(joined.turn, joined.number);
                    }
                    forgetKeptCopy(&kept_copy, &copy_prompt, &copy_arena);
                },
                .compacted => |line| {
                    if (!continues_held) try sinkHeld(sink, &held);
                    try sink.summary(line.data);
                },
                .session_created, .turn_committed, .set, .child_spawned, .child_finished, .snapshot, .closed, .input_accepted, .input_delivered, .input_withdrawn => {},
            }
        }
        if (page.damaged) {
            debug_trace.logf("session", "event=sessions_v2_replay_damaged session={s} dropped=lines_after_damage", .{src.id});
            if (sink.damaged) |flag| flag.* = true;
        }
        from = .{ .at = page.next orelse break };
    }
    abandonContinuation(alloc, src.id, "end_of_log", &builder, &continues_held);
    try sinkHeld(sink, &held);
    if (!builder.isIdle()) debug_trace.logf("session", "event=sessions_v2_replay_open_turn session={s} dropped=unfinished_pieces", .{src.id});
}

fn presentStoredResults(src: Source, alloc: Allocator, turn: types.HistoryTurn) !types.HistoryTurn {
    var shown = turn;
    errdefer types.freeHistoryTurn(alloc, shown);
    const execution = switch (shown) {
        .assistant => |*entry| &entry.execution,
        .interrupted => |*entry| &entry.execution,
        .compacted_summary => return shown,
    };
    for (execution.tool_steps) |*step| for (step.tool_results) |*result| {
        const handle = result.output_handle orelse continue;
        if (!result.truncated and result.output.len == result.stored_output_bytes) continue;
        const body = if (result.truncated)
            try result_store.formatStoredResultOutput(alloc, handle, result.preview orelse "", result.stored_output_bytes)
        else
            (storedBody(src, alloc, handle, result.stored_output_bytes) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => blk: {
                    debug_trace.logf("session", "event=context_result_unavailable session={s} handle={s} err={s}; marking content unavailable", .{ src.id, handle, @errorName(err) });
                    result.truncated = true;
                    break :blk try alloc.dupe(u8, "Saved tool-result content is unavailable. The complete output could not be restored.");
                },
            }) orelse continue;
        alloc.free(result.output);
        result.output = body;
    };
    return shown;
}

fn storedBody(src: Source, alloc: Allocator, handle: []const u8, len: usize) !?[]u8 {
    const hash: [artifact_digest.blob_hex_bytes]u8 = if (artifact_digest.blobHash(handle)) |named|
        named[0..artifact_digest.blob_hex_bytes].*
    else if (src.host) |host|
        try BlobHost.resolve(host, .tool_results, handle)
    else
        return null;
    const bytes = try src.store.manager.getBlob(alloc, src.id, &hash);
    if (bytes.len != len) {
        alloc.free(bytes);
        return error.StoredSizeMismatch;
    }
    return bytes;
}

const StreamPhase = enum { stream, commit };

fn countResults(events: []const Event) usize {
    var count: usize = 0;
    for (events) |event| count += @intFromBool(event == .tool_result);
    return count;
}

fn reparsedPrefix(alloc: Allocator, streamed: []const []const u8, encoded: []const []const u8) ?usize {
    if (streamed.len > encoded.len) return null;
    var reparsed: usize = 0;
    for (streamed, encoded[0..streamed.len]) |held, bytes| {
        if (std.mem.eql(u8, held, bytes)) continue;
        if (!samePiece(alloc, held, bytes)) return null;
        reparsed += 1;
    }
    return reparsed;
}

fn samePiece(alloc: Allocator, streamed: []const u8, final: []const u8) bool {
    if (std.mem.eql(u8, streamed, final)) return true;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const x = withoutCreatedAt(a, streamed) catch return false;
    const y = withoutCreatedAt(a, final) catch return false;
    return std.mem.eql(u8, x, y);
}

fn withoutCreatedAt(a: Allocator, bytes: []const u8) ![]u8 {
    var value = try std.json.parseFromSliceLeaky(std.json.Value, a, bytes, .{});
    if (value != .object) return error.NotAnObject;
    if (!value.object.swapRemove("created_at_ms")) return error.NoCreatedAt;
    return jsonValue(a, value);
}

fn answerRunning(
    alloc: Allocator,
    turn: *types.InterruptedHistoryTurn,
    running: []const session_event.ConversationToolCall,
    represented: []const []const u8,
    text: ?[]const u8,
) !usize {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    var calls: std.ArrayList(types.ToolCall) = .empty;
    var results: std.ArrayList(types.PersistedToolResult) = .empty;
    for (running) |call| {
        if (containsId(represented, call.call_id)) continue;
        try calls.append(a, historyToolCall(call));
        try results.append(a, session_codec.answeredResult(call.call_id, call.tool_name, null));
    }
    if (calls.items.len == 0) return 0;
    const owned_calls = try types.dupeToolCallSlice(alloc, calls.items);
    errdefer types.freeToolCallSlice(alloc, owned_calls);
    const owned_results = try types.dupePersistedToolResults(alloc, results.items);
    errdefer types.freePersistedToolResults(alloc, owned_results);
    const owned_text = if (text) |value| try alloc.dupe(u8, value) else null;
    errdefer if (owned_text) |value| alloc.free(value);
    const old = turn.execution.tool_steps;
    const steps = try alloc.alloc(types.ToolExecutionStep, old.len + 1);
    @memcpy(steps[0..old.len], old);
    steps[old.len] = .{ .assistant = owned_text, .tool_calls = owned_calls, .tool_results = owned_results };
    if (old.len > 0) alloc.free(old);
    turn.execution.tool_steps = steps;
    return calls.items.len;
}

fn containsId(ids: []const []const u8, id: []const u8) bool {
    for (ids) |candidate| if (std.mem.eql(u8, candidate, id)) return true;
    return false;
}

fn conversationToolCall(call: types.ToolCall) session_event.ConversationToolCall {
    return .{
        .call_id = call.id,
        .tool_name = call.name,
        .arguments_json = call.arguments_json,
        .argument_integrity = call.argument_integrity,
        .provisional_id = call.provisional_id,
        .provider_result = call.provider_result,
        .final_identity = call.final_identity,
        .provenance = call.provenance,
    };
}

fn historyToolCall(call: session_event.ConversationToolCall) types.ToolCall {
    return .{
        .id = call.call_id,
        .name = call.tool_name,
        .arguments_json = call.arguments_json,
        .argument_integrity = call.argument_integrity,
        .provisional_id = call.provisional_id,
        .provider_result = call.provider_result,
        .final_identity = call.final_identity,
        .provenance = call.provenance,
    };
}

const list_page_size: usize = 256;

pub fn listSummaries(
    store: *Store,
    alloc: Allocator,
    active_id: ?[]const u8,
    cancel: *const std.atomic.Value(bool),
) !std.ArrayList(session_store.SessionSummary) {
    return listSummariesWith(store, alloc, active_id, cancel, NoFirstListing{});
}

const NoFirstListing = struct {
    pub fn v2Listed(_: NoFirstListing, _: []const session_store.SessionSummary) void {}
};

pub fn listSummariesWith(
    store: *Store,
    alloc: Allocator,
    active_id: ?[]const u8,
    cancel: *const std.atomic.Value(bool),
    first: anytype,
) !std.ArrayList(session_store.SessionSummary) {
    var list: std.ArrayList(session_store.SessionSummary) = .empty;
    errdefer {
        for (list.items) |*summary| summary.deinit(alloc);
        list.deinit(alloc);
    }
    var scratch = std.heap.ArenaAllocator.init(alloc);
    defer scratch.deinit();
    if (cancel.load(.acquire)) return error.Cancelled;
    {
        var page = try store.manager.list(alloc, .all, null, std.math.maxInt(usize));
        defer page.deinit();
        try list.ensureTotalCapacity(alloc, page.items.len);
        for (page.items) |item| {
            if (item.role != .root) continue;
            if (active_id) |active| if (std.mem.eql(u8, active, item.id)) continue;
            list.appendAssumeCapacity(try summaryOf(alloc, scratch.allocator(), item));
        }
    }
    session_summary_codec.sortSummariesNewestFirst(list.items);
    first.v2Listed(list.items);
    if (cancel.load(.acquire)) return error.Cancelled;
    var v1_roots = try v1_conversion.listRoots(alloc, store.home, active_id, cancel);
    defer v1_roots.deinit(alloc);
    var held: collections.StringArrayMap(void) = .empty;
    try held.ensureTotalCapacity(scratch.allocator(), list.items.len);
    for (list.items) |summary| held.putAssumeCapacity(summary.id, {});
    try list.ensureUnusedCapacity(alloc, v1_roots.summaries.items.len);
    var kept: usize = 0;
    for (v1_roots.summaries.items) |summary| {
        if (held.contains(summary.id)) {
            v1_roots.summaries.items[kept] = summary;
            kept += 1;
        } else list.appendAssumeCapacity(summary);
    }
    v1_roots.summaries.shrinkRetainingCapacity(kept);
    session_summary_codec.sortSummariesNewestFirst(list.items);
    return list;
}

fn summaryOf(alloc: Allocator, scratch: Allocator, item: sm.Summary) !session_store.SessionSummary {
    const id = try alloc.dupe(u8, item.id);
    errdefer alloc.free(id);
    const workspace = try alloc.dupe(u8, item.workspace);
    errdefer alloc.free(workspace);
    const origin = try alloc.dupe(u8, item.workspace);
    errdefer alloc.free(origin);
    const title: ?[]u8 = if (item.title) |raw|
        try alloc.dupe(u8, try decodeSavedText(scratch, raw))
    else
        null;
    errdefer if (title) |value| alloc.free(value);
    return .{
        .id = id,
        .workspace_root = workspace,
        .origin_workspace_root = origin,
        .title = title,
        .display_metadata_present = title != null,
        .created_at_ms = std.math.cast(i64, item.created_ms) orelse 0,
        .updated_at_ms = std.math.cast(i64, item.updated_ms) orelse 0,
        .conversation_language = if (item.language) |raw| try decodeLanguage(scratch, raw) else types.ConversationLanguage.default(),
        .history_len = @max(item.turns, 1),
    };
}

pub fn writeMayHaveLanded(err: anyerror) bool {
    inline for (comptime @typeInfo(sm.IoFault).error_set.error_names.?) |fault_name| {
        if (err == @field(sm.IoFault, fault_name)) return true;
    }
    return false;
}

const ResumeError = error{ SessionNotFound, NoSavedSessions, NoRememberedSession, SessionBusy, InvalidSessionFormat, UnsupportedSessionFormat, OneOffSessionNotResumable } || sm.OpenError;

fn resumeError(err: sm.OpenError, target: Target) ResumeError {
    return switch (err) {
        error.NotFound => switch (target) {
            .id => error.SessionNotFound,
            .last => error.NoSavedSessions,
            .last_opened => error.NoRememberedSession,
        },
        error.ChildSession => error.OneOffSessionNotResumable,
        error.Busy => error.SessionBusy,
        error.Corrupt => error.InvalidSessionFormat,
        error.UnsupportedVersion => error.UnsupportedSessionFormat,
        else => err,
    };
}

const superseded_type = "superseded";
const yielded_type = "turn_yielded";
const continued_type = "turn_continued";
const continued_extends_data = "{\"extends\":true}";
const closing_type = "turn_closing";

const YieldScan = struct {
    verdict: ?bool = null,

    fn item(self: *YieldScan, item_type: []const u8) void {
        if (self.verdict != null) return;
        if (std.mem.eql(u8, item_type, model_recovery_type) or std.mem.eql(u8, item_type, closing_type)) return;
        self.verdict = std.mem.eql(u8, item_type, yielded_type);
    }

    fn done(self: YieldScan) bool {
        return self.verdict != null;
    }

    fn yielded(self: YieldScan) bool {
        return self.verdict orelse false;
    }
};

test "a close mark after the yield marker leaves the turn yielded" {
    var scan: YieldScan = .{};
    scan.item(closing_type);
    scan.item(model_recovery_type);
    try testing.expect(!scan.done());
    scan.item(yielded_type);
    try testing.expect(scan.done());
    try testing.expect(scan.yielded());
}

fn withoutDisplayRecords(execution: types.ExecutionMemory) types.ExecutionMemory {
    var copy = execution;
    copy.model_calls = &.{};
    copy.bridge_calls = &.{};
    return copy;
}

fn freePieceIdentities(alloc: Allocator, identities: []const PieceIdentity) void {
    for (identities) |identity| if (identity.call_id) |call_id| alloc.free(call_id);
}

fn pieceIdentity(alloc: Allocator, event: Event) !PieceIdentity {
    return switch (event) {
        .tool_call => |call| .{ .kind = .tool_call, .call_id = try alloc.dupe(u8, call.call_id) },
        .tool_result => |result| .{ .kind = .tool_result, .call_id = try alloc.dupe(u8, result.call_id) },
        else => .{ .kind = std.meta.activeTag(event) },
    };
}

fn samePieces(events: []const Event, base: []const PieceIdentity) bool {
    for (events, base) |event, identity| {
        if (std.meta.activeTag(event) != identity.kind) return false;
        const call_id: ?[]const u8 = switch (event) {
            .tool_call => |call| call.call_id,
            .tool_result => |result| result.call_id,
            else => null,
        };
        if ((call_id == null) != (identity.call_id == null)) return false;
        if (call_id) |got| if (!std.mem.eql(u8, got, identity.call_id.?)) return false;
    }
    return true;
}

const SkippedPieces = struct {
    events: []const Event,
    encoded: []const []u8,
};

fn withoutSkipped(a: Allocator, events: []const Event, encoded: []const []u8, skip: usize) !SkippedPieces {
    if (skip == 0) return .{ .events = events, .encoded = encoded };
    const kept_events = try a.alloc(Event, events.len - skip);
    const kept_encoded = try a.alloc([]u8, events.len - skip);
    kept_events[0] = events[0];
    kept_encoded[0] = encoded[0];
    @memcpy(kept_events[1..], events[1 + skip ..]);
    @memcpy(kept_encoded[1..], encoded[1 + skip ..]);
    return .{ .events = kept_events, .encoded = kept_encoded };
}
const author_type = "author";

const child_report_type = "child_report";

const ChildReportData = struct { child: []const u8, work_id: []const u8 };

fn decodeChildReport(a: Allocator, data: []const u8) Allocator.Error!?ChildReportData {
    return json_decode.text_only.parseFromSliceLeaky(ChildReportData, a, data, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
}

fn takenReportData(a: Allocator, event: Event, author: types.MessageAuthor) !?[]u8 {
    const text = switch (event) {
        .user => |user| if (author == .child) user.text else return null,
        .steering => |steering| steering.text,
        else => return null,
    };
    const sender = (try agent_frame.reportSender(a, text)) orelse return null;
    defer sender.deinit();
    var out: std.Io.Writer.Allocating = .init(a);
    try std.json.Stringify.value(ChildReportData{ .child = sender.value.child_id, .work_id = sender.value.work_id }, .{}, &out.writer);
    return out.written();
}

fn encodeAuthor(a: Allocator, author: types.MessageAuthor) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    try text_utils.writeJsonCompact(.{ .by = author }, &out.writer);
    return out.written();
}

fn decodeAuthor(a: Allocator, data: []const u8) Allocator.Error!types.MessageAuthor {
    const Wire = struct { by: []const u8 };
    const wire = json_decode.text_only.parseFromSliceLeaky(Wire, a, data, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .child,
    };
    if (std.mem.eql(u8, wire.by, "user")) return .user;
    if (std.mem.eql(u8, wire.by, "parent")) return .parent;
    return .child;
}

fn openingAuthor(turn: types.HistoryTurn) types.MessageAuthor {
    return switch (turn) {
        .assistant => |entry| entry.user.author,
        .interrupted => |entry| entry.user.author,
        .compacted_summary => .user,
    };
}

fn executionOf(turn: types.HistoryTurn) types.ExecutionMemory {
    return switch (turn) {
        .assistant => |entry| entry.execution,
        .interrupted => |entry| entry.execution,
        .compacted_summary => .{},
    };
}

fn savedExecutionOf(turn: types.HistoryTurn) ?types.ExecutionMemory {
    return switch (turn) {
        .assistant => |entry| entry.saved_execution,
        .interrupted => |entry| entry.saved_execution,
        .compacted_summary => null,
    };
}

const running_type = "tool_running";
const running_assistant_type = "assistant_running";
const recovery_type = "recovery";
const model_recovery_type = "model_recovery";

const own_resend_type = "own_resend";

fn parseOwnResend(arena: Allocator, data: []const u8) Allocator.Error!?u32 {
    const OwnResend = struct { @"try": u32 };
    const parsed = json_decode.parseFromSliceLeaky(OwnResend, arena, data, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    return if (parsed.@"try" > 1) parsed.@"try" else null;
}
fn recoveryRecordData(a: Allocator, record: [32]u8) ![]u8 {
    return a.print("{{\"record\":\"{x}\"}}", .{&record});
}

fn parseRecoveryRecord(data: []const u8) ?[32]u8 {
    const prefix = "{\"record\":\"";
    if (!std.mem.startsWith(u8, data, prefix)) return null;
    const rest = data[prefix.len..];
    if (rest.len != 64 + 2 or !std.mem.eql(u8, rest[64..], "\"}")) return null;
    var record: [32]u8 = undefined;
    _ = std.fmt.hexToBytes(&record, rest[0..64]) catch return null;
    return record;
}

const workspace_capture_type = "workspace_capture";

fn capturePiece(data: []const u8) sm.Piece {
    return .{ .type = workspace_capture_type, .data = data };
}

fn checkWorkspaceCapture(alloc: Allocator, payload: []const u8) error{ OutOfMemory, InvalidWorkspaceCapture, WorkspaceCaptureTooLarge }!void {
    if (payload.len > max_workspace_capture_bytes) return error.WorkspaceCaptureTooLarge;
    if (payload.len < 2 or payload[0] != '{' or payload[payload.len - 1] != '}') return error.InvalidWorkspaceCapture;
    if (std.mem.findAny(u8, payload, "\r\n") != null) return error.InvalidWorkspaceCapture;
    if (!try std.json.validate(alloc, payload)) return error.InvalidWorkspaceCapture;
}

const bridge_call_type = "mcp_bridge_call";

fn encodeBridgeCall(a: Allocator, record: types.BridgeCallRecord) ![]u8 {
    if (!types.validBridgeCallRecord(record)) return error.InvalidBridgeCall;
    var out: std.Io.Writer.Allocating = .init(a);
    errdefer out.deinit();
    try text_utils.writeJsonCompact(record, &out.writer);
    return try out.toOwnedSlice();
}

fn decodeBridgeCall(arena: Allocator, data: []const u8) Allocator.Error!?types.BridgeCallRecord {
    const record = json_decode.text_only.parseFromSliceLeaky(types.BridgeCallRecord, arena, data, .{
        .allocate = .alloc_always,
        .ignore_unknown_fields = true,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    return if (types.validBridgeCallRecord(record)) record else null;
}

fn attachBridgeCall(src: Source, a: Allocator, builder: *session_log.ConversationTurnBuilder, piece: sm.Body.Piece) !void {
    const data = src.pieceData(a, piece) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            debug_trace.logf("session", "event=sessions_v2_bridge_call_unreadable session={s} err={s} dropped=bridge_call_row", .{ src.id, @errorName(err) });
            return;
        },
    };
    const record = (try decodeBridgeCall(a, data)) orelse {
        debug_trace.logf("session", "event=sessions_v2_bridge_call_invalid session={s} dropped=bridge_call_row", .{src.id});
        return;
    };
    try builder.appendBridgeCall(record);
}

const cancelled_command_type = "cancelled_command";

const CancelledCommandData = struct { call_id: []const u8 };

fn encodeCancelledCommand(a: Allocator, event: Event) !?[]u8 {
    const interruption = switch (event) {
        .interrupted => |value| value,
        else => return null,
    };
    const call_id = interruption.cancelled_command_call_id orelse return null;
    if (call_id.len == 0 or call_id.len > session_event.max_conversation_identity_bytes) return error.InvalidConversationFrame;
    var out: std.Io.Writer.Allocating = .init(a);
    errdefer out.deinit();
    try std.json.Stringify.value(CancelledCommandData{ .call_id = call_id }, .{}, &out.writer);
    return try out.toOwnedSlice();
}

fn noteCancelledCommand(src: Source, a: Allocator, builder: *session_log.ConversationTurnBuilder, piece: sm.Body.Piece) !void {
    const data = src.pieceData(a, piece) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            debug_trace.logf("session", "event=sessions_v2_cancelled_command_unreadable session={s} err={s} dropped=cancelled_command_row", .{ src.id, @errorName(err) });
            return;
        },
    };
    const call_id = (try decodeCancelledCommand(a, data)) orelse {
        debug_trace.logf("session", "event=sessions_v2_cancelled_command_invalid session={s} dropped=cancelled_command_row", .{src.id});
        return;
    };
    try builder.noteCancelledCommand(call_id);
}

fn decodeCancelledCommand(a: Allocator, data: []const u8) Allocator.Error!?[]const u8 {
    const value = json_decode.text_only.parseFromSliceLeaky(CancelledCommandData, a, data, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (value.call_id.len == 0 or value.call_id.len > session_event.max_conversation_identity_bytes) return null;
    return value.call_id;
}

const cancelled_wait_type = "cancelled_wait";

const CancelledWaitData = struct { call_id: []const u8, subagents: ?[]const u8 = null };

const max_cancelled_wait_names_bytes = 1024;

fn validCancelledWaitNames(names: []const u8) bool {
    if (names.len == 0 or names.len > max_cancelled_wait_names_bytes) return false;
    if (!std.unicode.utf8ValidateSlice(names)) return false;
    for (names) |byte| if (byte < 0x20 or byte == 0x7f) return false;
    return true;
}

fn encodeCancelledWait(a: Allocator, event: Event) !?[]u8 {
    const interruption = switch (event) {
        .interrupted => |value| value,
        else => return null,
    };
    const call_id = interruption.cancelled_wait_call_id orelse return null;
    if (call_id.len == 0 or call_id.len > session_event.max_conversation_identity_bytes) return error.InvalidConversationFrame;
    var names = interruption.cancelled_wait_subagents;
    if (names) |text| if (!validCancelledWaitNames(text)) {
        debug_trace.logf("session", "event=sessions_v2_cancelled_wait_names_invalid bytes={d} dropped=cancelled_wait_names", .{text.len});
        names = null;
    };
    var out: std.Io.Writer.Allocating = .init(a);
    errdefer out.deinit();
    try std.json.Stringify.value(CancelledWaitData{ .call_id = call_id, .subagents = names }, .{ .emit_null_optional_fields = false }, &out.writer);
    return try out.toOwnedSlice();
}

fn noteCancelledWait(src: Source, a: Allocator, builder: *session_log.ConversationTurnBuilder, piece: sm.Body.Piece) !void {
    const data = src.pieceData(a, piece) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            debug_trace.logf("session", "event=sessions_v2_cancelled_wait_unreadable session={s} err={s} dropped=cancelled_wait_row", .{ src.id, @errorName(err) });
            return;
        },
    };
    const wait = try decodeCancelledWait(a, data) orelse {
        debug_trace.logf("session", "event=sessions_v2_cancelled_wait_invalid session={s} dropped=cancelled_wait_row", .{src.id});
        return;
    };
    try builder.noteCancelledWait(wait.call_id, wait.subagents);
}

fn decodeCancelledWait(a: Allocator, data: []const u8) error{OutOfMemory}!?CancelledWaitData {
    const value = json_decode.text_only.parseFromSliceLeaky(CancelledWaitData, a, data, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (value.call_id.len == 0 or value.call_id.len > session_event.max_conversation_identity_bytes) return null;
    if (value.subagents) |names| if (!validCancelledWaitNames(names)) return null;
    return value;
}

const subagent_started_type = "subagent_started";

const SubagentStartedData = struct { call_id: []const u8 };

fn encodeSubagentStarted(a: Allocator, event: Event) !?[]u8 {
    const result = switch (event) {
        .tool_result => |value| value,
        else => return null,
    };
    if (!result.subagent_started) return null;
    if (result.call_id.len == 0 or result.call_id.len > session_event.max_conversation_identity_bytes) return error.InvalidConversationFrame;
    var out: std.Io.Writer.Allocating = .init(a);
    errdefer out.deinit();
    try std.json.Stringify.value(SubagentStartedData{ .call_id = result.call_id }, .{}, &out.writer);
    return try out.toOwnedSlice();
}

fn noteSubagentStarted(src: Source, a: Allocator, builder: *session_log.ConversationTurnBuilder, piece: sm.Body.Piece) !void {
    const data = src.pieceData(a, piece) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            debug_trace.logf("session", "event=sessions_v2_subagent_started_unreadable session={s} err={s} dropped=subagent_started", .{ src.id, @errorName(err) });
            return;
        },
    };
    const call_id = try decodeSubagentStarted(a, data) orelse {
        debug_trace.logf("session", "event=sessions_v2_subagent_started_invalid session={s} dropped=subagent_started", .{src.id});
        return;
    };
    if (!builder.markSubagentStarted(call_id)) {
        debug_trace.logf("session", "event=sessions_v2_subagent_started_unmatched session={s} dropped=subagent_started", .{src.id});
    }
}

fn decodeSubagentStarted(a: Allocator, data: []const u8) error{OutOfMemory}!?[]const u8 {
    const value = json_decode.text_only.parseFromSliceLeaky(SubagentStartedData, a, data, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (value.call_id.len == 0 or value.call_id.len > session_event.max_conversation_identity_bytes) return null;
    return value.call_id;
}

const opened_record_type = "opened_record";

const OpenedRecordData = struct { call_id: []const u8, kind: []const u8, target: []const u8 };

fn encodeOpenedRecord(a: Allocator, event: Event) !?[]u8 {
    const result = switch (event) {
        .tool_result => |value| value,
        else => return null,
    };
    const record = result.opened_record orelse return null;
    if (result.call_id.len == 0 or result.call_id.len > session_event.max_conversation_identity_bytes) return error.InvalidConversationFrame;
    var out: std.Io.Writer.Allocating = .init(a);
    errdefer out.deinit();
    try std.json.Stringify.value(OpenedRecordData{ .call_id = result.call_id, .kind = @tagName(record.kind), .target = record.target }, .{}, &out.writer);
    return try out.toOwnedSlice();
}

fn noteOpenedRecord(src: Source, a: Allocator, builder: *session_log.ConversationTurnBuilder, piece: sm.Body.Piece) !void {
    const data = src.pieceData(a, piece) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            debug_trace.logf("session", "event=sessions_v2_opened_record_unreadable session={s} err={s} dropped=opened_record", .{ src.id, @errorName(err) });
            return;
        },
    };
    const value = try decodeOpenedRecord(a, data) orelse {
        debug_trace.logf("session", "event=sessions_v2_opened_record_invalid session={s} dropped=opened_record", .{src.id});
        return;
    };
    if (!try builder.attachOpenedRecord(value.call_id, value.record)) {
        debug_trace.logf("session", "event=sessions_v2_opened_record_unmatched session={s} dropped=opened_record", .{src.id});
    }
}

fn decodeOpenedRecord(a: Allocator, data: []const u8) error{OutOfMemory}!?struct { call_id: []const u8, record: types.OpenedRecord } {
    const value = json_decode.text_only.parseFromSliceLeaky(OpenedRecordData, a, data, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (value.call_id.len == 0 or value.call_id.len > session_event.max_conversation_identity_bytes) return null;
    const kind = std.meta.stringToEnum(types.OpenedRecord.Kind, value.kind) orelse return null;
    if (!types.OpenedRecord.validTarget(value.target)) return null;
    return .{ .call_id = value.call_id, .record = .{ .kind = kind, .target = value.target } };
}

const tool_display_output_type = "tool_display_output";

const ToolDisplayOutputData = struct { call_id: []const u8, display_output: []const u8 };

fn encodeToolDisplayOutput(a: Allocator, event: Event) !?[]u8 {
    const result = switch (event) {
        .tool_result => |value| value,
        else => return null,
    };
    const display = result.display_output orelse return null;
    if (result.status != .failure or display.len == 0) return null;
    if (display.len > session_event.max_conversation_text_bytes or !std.unicode.utf8ValidateSlice(display)) return null;
    if (result.preview) |preview| if (std.mem.eql(u8, display, preview)) return null;
    if (result.call_id.len == 0 or result.call_id.len > session_event.max_conversation_identity_bytes) return error.InvalidConversationFrame;
    var out: std.Io.Writer.Allocating = .init(a);
    errdefer out.deinit();
    try std.json.Stringify.value(ToolDisplayOutputData{ .call_id = result.call_id, .display_output = display }, .{}, &out.writer);
    return try out.toOwnedSlice();
}

fn noteToolDisplayOutput(src: Source, a: Allocator, builder: *session_log.ConversationTurnBuilder, piece: sm.Body.Piece) !void {
    const data = src.pieceData(a, piece) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            debug_trace.logf("session", "event=sessions_v2_tool_display_output_unreadable session={s} err={s} dropped=tool_display_output", .{ src.id, @errorName(err) });
            return;
        },
    };
    const value = try decodeToolDisplayOutput(a, data) orelse {
        debug_trace.logf("session", "event=sessions_v2_tool_display_output_invalid session={s} dropped=tool_display_output", .{src.id});
        return;
    };
    if (!try builder.attachDisplayOutput(value.call_id, value.display_output)) {
        debug_trace.logf("session", "event=sessions_v2_tool_display_output_unmatched session={s} dropped=tool_display_output", .{src.id});
    }
}

fn decodeToolDisplayOutput(a: Allocator, data: []const u8) error{OutOfMemory}!?ToolDisplayOutputData {
    const value = json_decode.text_only.parseFromSliceLeaky(ToolDisplayOutputData, a, data, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (value.call_id.len == 0 or value.call_id.len > session_event.max_conversation_identity_bytes) return null;
    if (value.display_output.len == 0 or value.display_output.len > session_event.max_conversation_text_bytes) return null;
    if (!std.unicode.utf8ValidateSlice(value.display_output)) return null;
    return value;
}

const file_review_type = "file_review";

const FileReview = struct {
    call_id: []const u8,
    lifecycle_id: types.ToolLifecycleId,
    rows: []const types.CommittedFilePresentationLine,
};

fn withoutReviewLines(result: session_event.ConversationToolResult) !session_event.ConversationToolResult {
    var presentation = result.committed_file_presentation orelse return result;
    if (presentation.review_lines == null) return result;
    try session_event.validateConversationEventShape(.{ .tool_result = result }, session_event.conversation_schema_version);
    presentation.review_lines = null;
    presentation.lifecycle_id = null;
    var stripped = result;
    stripped.committed_file_presentation = presentation;
    return stripped;
}

fn encodeFileReview(a: Allocator, event: Event) !?[]u8 {
    const result = switch (event) {
        .tool_result => |value| value,
        else => return null,
    };
    const presentation = result.committed_file_presentation orelse return null;
    const rows = presentation.review_lines orelse return null;
    const lifecycle_id = presentation.lifecycle_id orelse return error.InvalidConversationFrame;
    try session_event.validateCommittedFileReview(result.call_id, lifecycle_id, rows);
    var out: std.Io.Writer.Allocating = .init(a);
    errdefer out.deinit();
    try std.json.Stringify.value(FileReview{ .call_id = result.call_id, .lifecycle_id = lifecycle_id, .rows = rows }, .{}, &out.writer);
    return try out.toOwnedSlice();
}

const FileReviewData = union(enum) {
    review: FileReview,
    invalid: []const u8,
};

fn decodeFileReview(a: Allocator, data: []const u8) Allocator.Error!FileReviewData {
    const review = json_decode.text_only.parseFromSliceLeaky(FileReview, a, data, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .invalid = @errorName(err) },
    };
    session_event.validateCommittedFileReview(review.call_id, review.lifecycle_id, review.rows) catch |err| {
        return .{ .invalid = @errorName(err) };
    };
    return .{ .review = review };
}

fn attachFileReview(src: Source, a: Allocator, builder: *session_log.ConversationTurnBuilder, piece: sm.Body.Piece) !void {
    const data = src.pieceData(a, piece) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            debug_trace.logf("session", "event=sessions_v2_file_review_unreadable session={s} err={s} dropped=file_review", .{ src.id, @errorName(err) });
            return;
        },
    };
    const review = switch (try decodeFileReview(a, data)) {
        .review => |value| value,
        .invalid => |reason| {
            debug_trace.logf("session", "event=sessions_v2_file_review_invalid session={s} err={s} dropped=file_review", .{ src.id, reason });
            return;
        },
    };
    if (!try builder.attachReviewLines(review.call_id, review.lifecycle_id, review.rows)) {
        debug_trace.logf("session", "event=sessions_v2_file_review_unmatched session={s} call_id={s} dropped=file_review", .{ src.id, review.call_id });
    }
}
pub const unfinished_tool_output = continuation_rule.unfinished_call_output;
const blob_ref_key = "$blob";
const blob_ref_prefix = "{\"" ++ blob_ref_key ++ "\":\"";

fn blobRefData(a: Allocator, hash: []const u8) ![]u8 {
    return a.print("{{\"{s}\":\"{s}\"}}", .{ blob_ref_key, hash });
}

fn blobRefOf(data: []const u8) ?[]const u8 {
    if (data.len != blob_ref_prefix.len + artifact_digest.blob_hex_bytes + 2) return null;
    if (!std.mem.startsWith(u8, data, blob_ref_prefix) or !std.mem.endsWith(u8, data, "\"}")) return null;
    return data[blob_ref_prefix.len..][0..artifact_digest.blob_hex_bytes];
}

fn decodeCompacted(a: Allocator, data: []const u8) error{ OutOfMemory, InvalidSessionFormat }!CompactedData {
    return json_decode.parseFromSliceLeaky(CompactedData, a, data, .{}) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidSessionFormat,
    };
}

const CompactedData = struct {
    summary: json_decode.Text,
    removed_turn_count: usize,
    compaction_count: usize,
    keep_from_turn: ?u64 = null,
    keep_tool_steps: usize = 0,
    keep_steering: usize = 0,
};

const Trim = struct {
    turn: ?u64 = null,
    tool_steps: usize = 0,
    steering: usize = 0,
};

fn compactedData(page: *const sm.Page) ?[]const u8 {
    if (page.entries.len == 0) return null;
    const body = page.entries[0].body orelse return null;
    return switch (body) {
        .compacted => |line| line.data,
        else => null,
    };
}

fn itemType(kind: PieceKind) ?[]const u8 {
    return switch (kind) {
        .user => "user",
        .assistant => "assistant",
        .tool_call => "tool_call",
        .tool_result => "tool_result",
        .steering => "steering",
        .turn_completed => "turn_end",
        .interrupted => "interruption",
        .context_checkpoint => null,
        .context_note => "context_note",
        .runtime_context => "runtime_context",
        .toolbox_menu => "toolbox_menu",
        .toolbox_noted => "toolbox_noted",
        .turn_effort => "turn_effort",
        .model_call => "model_call",
    };
}

fn pieceKind(item_type: []const u8) ?PieceKind {
    inline for (@typeInfo(PieceKind).@"enum".field_values) |field_value| {
        const kind: PieceKind = @fromBackingInt(@intCast(field_value));
        if (itemType(kind)) |name| {
            if (std.mem.eql(u8, name, item_type)) return kind;
        }
    }
    return null;
}

fn storesBodies(execution: types.ExecutionMemory) bool {
    for (execution.tool_steps) |step| for (step.tool_results) |result| {
        if (result.output_handle == null) return true;
        if (result.tool_images.len > 0 and result.tool_image_handle == null) return true;
    };
    return false;
}

const ListedBatch = struct {
    events: []const sm.Event,
    listed: bool,
};

fn listPending(a: Allocator, events: []const sm.Event, pending: []const BlobHost.Hash) !ListedBatch {
    if (pending.len == 0) return .{ .events = events, .listed = false };
    const at = for (events, 0..) |event, index| {
        if (event == .item) break index;
    } else return .{ .events = events, .listed = false };
    const copy = try a.dupe(sm.Event, events);
    var refs: std.ArrayList([]const u8) = .empty;
    try refs.appendSlice(a, copy[at].item.blobs);
    for (pending) |*hash| {
        const known = for (refs.items) |ref| {
            if (std.mem.eql(u8, ref, hash)) break true;
        } else false;
        if (!known) try refs.append(a, hash);
    }
    copy[at].item.blobs = refs.items;
    return .{ .events = copy, .listed = true };
}

fn encodePiece(alloc: Allocator, event: Event) ![]u8 {
    try session_event.validateConversationEventShape(event, session_event.conversation_schema_version);
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    switch (event) {
        .user => |user| {
            var scratch = std.heap.ArenaAllocator.init(alloc);
            defer scratch.deinit();
            try std.json.Stringify.value(try WireUser.of(scratch.allocator(), user), .{}, &out.writer);
        },
        .steering => |steering| try std.json.Stringify.value(session_event.ConversationText{ .text = steering.text }, .{}, &out.writer),
        inline else => |payload| try std.json.Stringify.value(payload, .{}, &out.writer),
    }
    return out.toOwnedSlice();
}

fn decodeModelCall(arena: Allocator, data: []const u8) Allocator.Error!?types.ModelCallRecord {
    const record = json_decode.text_only.parseFromSliceLeaky(types.ModelCallRecord, arena, data, .{
        .allocate = .alloc_always,
        .ignore_unknown_fields = true,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    session_event.validateConversationEventShape(.{ .model_call = record }, session_event.conversation_schema_version) catch return null;
    return record;
}

fn decodePiece(arena: Allocator, kind: PieceKind, data: []const u8, allocate: std.json.AllocWhen) !Event {
    const event: Event = switch (kind) {
        .user => .{ .user = try (try json_decode.text_only.parseFromSliceLeaky(WireUser, arena, data, .{ .allocate = allocate })).toUser(arena) },
        .steering => .{ .steering = .{ .text = (try json_decode.text_only.parseFromSliceLeaky(session_event.ConversationText, arena, data, .{ .allocate = allocate })).text } },
        inline else => |tag| @unionInit(Event, @tagName(tag), try json_decode.text_only.parseFromSliceLeaky(
            @FieldType(Event, @tagName(tag)),
            arena,
            data,
            .{ .allocate = allocate },
        )),
    };
    try session_event.validateConversationEventShape(event, session_event.conversation_schema_version);
    return event;
}

test "v2 conversation pieces stay bounded under fuzzed bytes" {
    try std.testing.fuzz({}, fuzzConversationPiece, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "",
            "{}",
            "{\"text\":\"ok\"}",
            "{\"text\":[111,107]}",
            "{\"text\":[27,91,50,74]}",
            "{\"text\":[255]}",
            "{\"messages\":[[27,91,50,74]]}",
            "{\"call_id\":[99]}",
            "{\"text\":\"<scoped-rules from=\\\"sub/AGENTS.md\\\" scope=\\\"sub\\\">\\nR\\n</scoped-rules>\",\"sources\":[{\"path\":\"/w/sub/AGENTS.md\",\"stamp\":7}]}",
            "{\"text\":\"n\",\"sources\":[{\"path\":\"\",\"stamp\":0}]}",
            "{\"messages\":[\"<fx-turn-context>\\ngit_branch: main\\n</fx-turn-context>\",\"Runtime context: permission mode is auto.\"]}",
            "{\"messages\":[]}",
            "{\"at_ms\":1762300000000,\"elapsed_ms\":2140,\"purpose\":\"turn\",\"outcome\":\"completed\",\"provider\":\"gateway\",\"model\":\"anthropic/claude-opus-4.8\",\"served_by\":null,\"generation_id\":\"gen_01JC7P5XQ2M8VZ000000000001\",\"finish\":\"stop\",\"failure\":null,\"retry_after_s\":null,\"input_tokens\":1204,\"output_tokens\":188,\"after_tool_step_count\":0}",
            "{\"at_ms\":1,\"provider\":\"gateway\",\"model\":\"m\",\"cost_usd\":0.01}",
            "{\"at_ms\":1,\"provider\":\"gateway\",\"model\":\"m\",\"generation_id\":\"gen_\\u001b[2J\"}",
            "{\"at_ms\":-5,\"provider\":\"\",\"model\":\"m\",\"outcome\":\"exploded\"}",
            "{\"call_id\":\"call-start\"}",
            "{\"call_id\":\"call-wait\",\"subagents\":\"lander, scout\"}",
            "{\"call_id\":\"call-wait\",\"subagents\":\"lander\\u001b[2J\"}",
            "{\"call_id\":\"call-open\",\"kind\":\"read\",\"target\":\"src/client.rs\"}",
            "{\"call_id\":\"call-open\",\"kind\":\"teleport\",\"target\":\"\\u001b[2J\"}",
            "{\"call_id\":\"call-read\",\"display_output\":\"Path not found: nowhere\\\"dir\"}",
            "{\"call_id\":\"call-read\",\"display_output\":\"plain\",\"future\":1}",
            "{\"call_id\":\"\",\"display_output\":\"x\"}",
            "{\"call_id\":\"call-read\",\"display_output\":\"\"}",
            "{\"call_id\":\"call-read\",\"display_output\":\"\\ud800\"}",
            "{\"try\":2}",
            "{\"try\":3,\"future\":1}",
            "{\"try\":1}",
            "{\"try\":0}",
            "{\"try\":-1}",
            "{\"try\":4294967296}",
            "{\"try\":true}",
            "[]",
            "{\"by\":\"user\"}",
            "{\"by\":\"parent\"}",
            "{\"by\":\"someone_new\"}",
            "{\"by\":\"user\",\"by\":\"parent\"}",
            "{\"by\":\"\\u0075ser\"}",
            "{\"by\":[117,115,101,114]}",
            "{\"record\":\"abababababababababababababababababababababababababababababababab\"}",
            "{\"record\":\"ABABABABABABABABABABABABABABABABABABABABABABABABABABABABABABABAB\"}",
            "{\"record\":null}",
            "{\"record\":\"zzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzz\"}",
            "{\"call_id\":\"call-shell\",\"request_id\":\"req-1\",\"tool\":\"github.search\",\"outcome\":\"completed\"}",
            "{\"call_id\":\"call-shell\",\"request_id\":\"req-1\",\"tool\":\"t\",\"outcome\":\"teleported\"}",
            "{\"call_id\":\"call-shell\",\"request_id\":\"req-1\",\"tool\":\"t\\u001b[2J\",\"outcome\":\"failed\"}",
            "{\"call_id\":\"call-cmd\",\"future\":1}",
            "{\"call_id\":\"call-edit\",\"lifecycle_id\":{\"turn_id\":1,\"call_id\":\"call-edit\"},\"rows\":[{\"kind\":\"addition\",\"new_line\":3,\"text\":\"x = 1\"}]}",
            "{\"call_id\":\"\",\"lifecycle_id\":{\"turn_id\":1,\"call_id\":\"call-edit\"},\"rows\":[]}",
            "{\"call_id\":\"call-edit\",\"lifecycle_id\":{\"turn_id\":1,\"call_id\":\"call-edit\"},\"rows\":[{\"kind\":\"addition\",\"text\":\"\\ud800\"}]}",
            "{\"extends\":true}",
            "{\"extends\":\"yes\"}",
            "{\"child\":\"child-1\",\"work_id\":\"work-1\"}",
            "{\"$blob\":\"abababababababababababababababababababababababababababababababab\"}",
            "{\"$blob\":\"abababababababababababababababababababababababababababababababa\"}",
        }) ++ @import("fuzz_corpus").session_conversation_piece.*),
    });
}

test "every saved input of the session_conversation_piece fuzz target starts with the length of the bytes it holds" {
    try @import("fuzz_seed").expectSavedSlices(@import("fuzz_corpus").session_conversation_piece);
}

fn fuzzConversationPiece(_: void, smith: *std.testing.Smith) !void {
    var buffer: [4096]u8 = undefined;
    const len: usize = @intCast(smith.slice(&buffer));
    inline for (@typeInfo(PieceKind).@"enum".field_names) |name| {
        var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena_state.deinit();
        _ = decodePiece(arena_state.allocator(), @field(PieceKind, name), buffer[0..len], .alloc_always) catch {};
    }
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    if (try decodeSubagentStarted(arena_state.allocator(), buffer[0..len])) |call_id| {
        try std.testing.expect(call_id.len > 0 and call_id.len <= session_event.max_conversation_identity_bytes);
    }
    if (try decodeCancelledWait(arena_state.allocator(), buffer[0..len])) |wait| {
        try std.testing.expect(wait.call_id.len > 0 and wait.call_id.len <= session_event.max_conversation_identity_bytes);
        if (wait.subagents) |names| try std.testing.expect(validCancelledWaitNames(names));
    }
    if (try decodeOpenedRecord(arena_state.allocator(), buffer[0..len])) |opened| {
        try std.testing.expect(opened.call_id.len > 0 and opened.call_id.len <= session_event.max_conversation_identity_bytes);
        try std.testing.expect(types.OpenedRecord.validTarget(opened.record.target));
    }
    if (try decodeToolDisplayOutput(arena_state.allocator(), buffer[0..len])) |display| {
        try std.testing.expect(display.call_id.len > 0 and display.call_id.len <= session_event.max_conversation_identity_bytes);
        try std.testing.expect(display.display_output.len > 0 and display.display_output.len <= session_event.max_conversation_text_bytes);
        try std.testing.expect(std.unicode.utf8ValidateSlice(display.display_output));
    }
    if (try parseOwnResend(arena_state.allocator(), buffer[0..len])) |try_number| {
        try std.testing.expect(try_number > 1);
    }
    const a = arena_state.allocator();
    const data = buffer[0..len];
    if (try decodeAuthor(a, data) != .child) try std.testing.expect(try std.json.validate(a, data));
    if (parseRecoveryRecord(data)) |record| {
        try std.testing.expectEqual(record, parseRecoveryRecord(try recoveryRecordData(a, record)).?);
    }
    if (try decodeBridgeCall(a, data)) |record| {
        try std.testing.expect(types.validBridgeCallRecord(record));
        _ = try encodeBridgeCall(a, record);
    }
    if (try decodeCancelledCommand(a, data)) |call_id| {
        try std.testing.expect(call_id.len > 0 and call_id.len <= session_event.max_conversation_identity_bytes);
    }
    switch (try decodeFileReview(a, data)) {
        .review => |review| try session_event.validateCommittedFileReview(review.call_id, review.lifecycle_id, review.rows),
        .invalid => |reason| try std.testing.expect(reason.len > 0),
    }
    if (try continuedExtends(a, data)) try std.testing.expect(try std.json.validate(a, data));
    if (try decodeChildReport(a, data) != null) try std.testing.expect(try std.json.validate(a, data));
    if (blobRefOf(data)) |hash| try std.testing.expectEqualStrings(data, try blobRefData(a, hash));
    if (try decodeModelCall(arena_state.allocator(), buffer[0..len])) |record| {
        try std.testing.expect(types.validModelCallText(record.provider));
        try session_event.validateConversationEventShape(.{ .model_call = record }, session_event.conversation_schema_version);
        inline for (.{ record.served_by, record.served_model, record.generation_id, record.finish, record.failure }) |text| {
            if (text) |value| try std.testing.expect(types.validModelCallText(value));
        }
    }
}

test "v2 session settings and compaction lines stay bounded under fuzzed bytes" {
    try std.testing.fuzz({}, fuzzSessionSetting, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "",
            "null",
            "[]",
            "{}",
            "\"Plan\"",
            "\"Plan (fork)\"",
            "\"\"",
            "\"\\ud800\"",
            "{\"model\":[255]}",
            "{\"model\":[27,91,50,74]}",
            "{\"summary\":[255],\"removed_turn_count\":2,\"compaction_count\":1}",
            "{\"summary\":[27,91,50,74],\"removed_turn_count\":2,\"compaction_count\":1}",
            "[255]",
            "[27,91,50,74]",
            "[101,110]",
            "\"/w/sub\"",
            "{\"provider\":\"gateway\",\"model\":\"anthropic/claude-opus-4.8\",\"effort\":\"auto\",\"fast_mode\":false}",
            "{\"provider\":\"gateway\",\"model\":\"m\",\"effort\":\"high\",\"fast_mode\":true,\"ultrafast_mode\":true,\"instructions\":\"be brief\"}",
            "{\"provider\":\"gateway\",\"model\":\"m\",\"effort\":\"auto\",\"fast_mode\":false,\"instructions\":7,\"future\":1}",
            "\"en\"",
            "\"pt-BR\"",
            "{\"input_tokens\":1204,\"output_tokens\":188,\"cache_read_tokens\":0}",
            "{\"input\":1}",
            "{\"summary\":\"s\",\"removed_turn_count\":2,\"compaction_count\":1,\"keep_from_turn\":3,\"keep_tool_steps\":1,\"keep_steering\":0}",
            "{\"summary\":\"s\",\"removed_turn_count\":2,\"compaction_count\":1}",
            "{\"summary\":\"s\",\"removed_turn_count\":-1,\"compaction_count\":1}",
            "{\"map\":\"0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef\"}",
            "{\"a/b.txt\":\"0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef\"}",
            "{\"fingerprint\":\"0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef\",\"left_out\":[],\"left_out_total\":0}",
            "{\"fingerprint\":\"short\"}",
            "{\"map\":[27,91,50,74]}",
            "{\"a.txt\":[27,91,50,74]}",
            "{\"left_out\":[{\"file\":[27,91,50,74],\"cause\":\"too_large\"}],\"left_out_total\":1}",
            "{\"schema_version\":1,\"next_generation\":1,\"rules\":[]}",
        }) ++ @import("fuzz_corpus").session_settings.*),
    });
}

test "every saved input of the session_settings fuzz target starts with the length of the bytes it holds" {
    try @import("fuzz_seed").expectSavedSlices(@import("fuzz_corpus").session_settings);
}

fn fuzzSessionSetting(_: void, smith: *std.testing.Smith) !void {
    var buffer: [4096]u8 = undefined;
    const len: usize = @intCast(smith.slice(&buffer));
    const data = buffer[0..len];
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    if (try decodeOptionalTitle(a, data)) |title| try std.testing.expect(std.unicode.utf8ValidateSlice(title));
    const workspace = try resolveSessionWorkspace(a, "/w", data);
    try std.testing.expect(workspace.len > 0 and std.unicode.utf8ValidateSlice(workspace));
    if (try savedModel(a, data)) |model| try std.testing.expect(std.unicode.utf8ValidateSlice(model));
    if (decodePreferences(gpa, data)) |preferences| {
        var owned = preferences;
        owned.deinit(gpa);
    } else |err| if (err == error.OutOfMemory) return err;
    if (decodeInstructions(gpa, data)) |instructions| {
        if (instructions) |text| gpa.free(text);
    } else |err| if (err == error.OutOfMemory) return err;
    if (session_codec.decodePermissionState(gpa, data)) |permissions| {
        var owned = permissions;
        owned.deinit(gpa);
    } else |err| if (err == error.OutOfMemory) return err;
    if (decodeLanguage(a, data)) |_| {} else |err| if (err == error.OutOfMemory) return err;
    if (decodeUsage(a, data)) |_| {} else |err| if (err == error.OutOfMemory) return err;
    if (decodeCompacted(a, data)) |compacted| {
        try std.testing.expect(std.unicode.utf8ValidateSlice(compacted.summary.text));
    } else |err| if (err == error.OutOfMemory) return err;
    if (decodeMapRef(a, data)) |hash| {
        try std.testing.expect(std.unicode.utf8ValidateSlice(hash));
    } else |err| if (err == error.OutOfMemory) return err;
    if (decodeBlobMap(a, data)) |map| {
        for (map.map.values()) |hash| try std.testing.expect(std.unicode.utf8ValidateSlice(hash.text));
    } else |err| if (err == error.OutOfMemory) return err;
    if (try parseV1Source(a, data)) |source| {
        try std.testing.expect(source.keeps() or source.fingerprint.text.len == 64);
        for (source.left_out) |record| try std.testing.expect(std.unicode.utf8ValidateSlice(record.file.text));
    }
    inline for (.{ "language", "title", "prefs", "permissions" }) |field| {
        var state = try fuzzSavedState(a);
        @field(state, field) = data;
        if (settingsFrom(gpa, a, state)) |restored| {
            var owned = restored;
            owned.deinit(gpa);
        } else |err| if (err == error.OutOfMemory) return err;
    }
}

const fuzz_saved_settings = .{
    .language = "\"en\"",
    .title = "\"Plan\"",
    .prefs = "{\"provider\":\"gateway\",\"model\":\"openai/gpt-5\",\"effort\":\"auto\",\"fast_mode\":false}",
    .permissions = "{\"schema_version\":2,\"next_generation\":1,\"rules\":[]}",
};

fn fuzzSavedState(a: Allocator) !sm.State {
    return .{
        .language = try a.dupe(u8, fuzz_saved_settings.language),
        .title = try a.dupe(u8, fuzz_saved_settings.title),
        .prefs = try a.dupe(u8, fuzz_saved_settings.prefs),
        .permissions = try a.dupe(u8, fuzz_saved_settings.permissions),
    };
}

const WireUser = struct {
    text: []const u8,
    images: []const WireImage = &.{},
    work_id: ?[]const u8 = null,

    const WireImage = struct {
        id: usize = 0,
        path: []const u8,
        media_type: []const u8,
        snapshot_path: ?[]const u8 = null,
        snapshot_sha256: ?[]const u8 = null,
        inline_data: ?[]const u8 = null,
        source_ref: ?[]const u8 = null,
        blob: ?[]const u8 = null,

        pub fn jsonStringify(self: WireImage, writer: *std.json.Stringify) !void {
            try writer.beginObject();
            inline for (@typeInfo(WireImage).@"struct".field_names) |field_name| {
                const optional = comptime std.mem.eql(u8, field_name, "source_ref") or std.mem.eql(u8, field_name, "blob");
                const in_blob = comptime std.mem.eql(u8, field_name, "snapshot_path") or
                    std.mem.eql(u8, field_name, "snapshot_sha256") or
                    std.mem.eql(u8, field_name, "inline_data");
                const write = if (optional) @field(self, field_name) != null else !(in_blob and self.blob != null);
                if (write) {
                    try writer.objectField(field_name);
                    try writer.write(@field(self, field_name));
                }
            }
            try writer.endObject();
        }
    };

    const codec = struct {
        const Encoder = std.base64.Base64Encoder.init(std.base64.standard_alphabet_chars, '=');
        const Decoder = @import("../shared/base64_decode.zig").standard;
    };

    fn of(a: Allocator, user: session_event.ConversationUser) !WireUser {
        const images = try a.alloc(WireImage, user.images.len);
        for (user.images, images) |image, *wire| {
            if (image.source_ref) |value| {
                if (!image_data.validSourceRef(value)) return error.InvalidSessionFormat;
            }
            if (image.blob_path != null) {
                wire.* = .{
                    .id = image.id,
                    .path = image.path,
                    .media_type = image.media_type,
                    .source_ref = image.source_ref,
                    .blob = image.snapshot_sha256 orelse return error.InvalidSessionFormat,
                };
                continue;
            }
            wire.* = .{
                .id = image.id,
                .path = image.path,
                .media_type = image.media_type,
                .snapshot_path = image.snapshot_path,
                .snapshot_sha256 = image.snapshot_sha256,
                .inline_data = if (image.inline_data) |bytes| blk: {
                    const encoded = try a.alloc(u8, codec.Encoder.calcSize(bytes.len));
                    break :blk codec.Encoder.encode(encoded, bytes);
                } else null,
                .source_ref = image.source_ref,
            };
        }
        return .{ .text = user.text, .images = images, .work_id = user.work_id };
    }

    fn toUser(wire: WireUser, a: Allocator) !session_event.ConversationUser {
        return .{ .text = wire.text, .images = try wire.toImages(a), .work_id = wire.work_id };
    }

    fn toImages(wire: WireUser, a: Allocator) ![]types.ImageAttachment {
        const images = try a.alloc(types.ImageAttachment, wire.images.len);
        for (wire.images, images) |image, *out| {
            if (image.source_ref) |value| {
                if (!image_data.validSourceRef(value)) return error.InvalidSessionFormat;
            }
            if (image.blob) |hash| {
                if (image.inline_data != null or image.snapshot_path != null or image.snapshot_sha256 != null) return error.InvalidSessionFormat;
                out.* = .{
                    .id = image.id,
                    .path = try a.dupe(u8, image.path),
                    .media_type = try a.dupe(u8, image.media_type),
                    .snapshot_sha256 = try a.dupe(u8, hash),
                    .source_ref = if (image.source_ref) |value| try a.dupe(u8, value) else null,
                };
                continue;
            }
            out.* = .{
                .id = image.id,
                .path = try a.dupe(u8, image.path),
                .media_type = try a.dupe(u8, image.media_type),
                .snapshot_path = if (image.snapshot_path) |value| try a.dupe(u8, value) else null,
                .snapshot_sha256 = if (image.snapshot_sha256) |value| try a.dupe(u8, value) else null,
                .inline_data = if (image.inline_data) |encoded| blk: {
                    const size = codec.Decoder.calcSizeForSlice(encoded) catch return error.InvalidSessionFormat;
                    const bytes = try a.alloc(u8, size);
                    codec.Decoder.decode(bytes, encoded) catch return error.InvalidSessionFormat;
                    break :blk bytes;
                } else null,
                .source_ref = if (image.source_ref) |value| try a.dupe(u8, value) else null,
            };
        }
        return images;
    }
};

fn jsonValue(alloc: Allocator, value: anytype) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    try text_utils.writeJsonCompact(value, &out.writer);
    return out.toOwnedSlice();
}

fn jsonString(alloc: Allocator, value: []const u8) ![]u8 {
    return jsonValue(alloc, value);
}

const instructions_key = "instructions";

fn encodePreferences(alloc: Allocator, preferences: session_codec.DurableSessionPreferences, instructions: ?[]const u8) ![]u8 {
    const Saved = struct {
        provider: model_provider.ProviderId,
        model: []const u8,
        effort: []const u8,
        fast_mode: bool,
        ultrafast_mode: ?bool,
        instructions: ?[]const u8,
    };
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    try std.json.Stringify.value(Saved{
        .provider = preferences.provider,
        .model = preferences.model,
        .effort = preferences.effort.label(),
        .fast_mode = preferences.fast_mode,
        .ultrafast_mode = if (preferences.ultrafast_mode) true else null,
        .instructions = instructions,
    }, .{ .emit_null_optional_fields = false }, &out.writer);
    return out.toOwnedSlice();
}

fn decodePreferences(alloc: Allocator, raw: []const u8) !session_codec.DurableSessionPreferences {
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, raw, .{});
    defer parsed.deinit();
    if (parsed.value == .object) _ = parsed.value.object.swapRemove(instructions_key);
    return session_codec.parse_preferences(alloc, parsed.value);
}

fn decodeInstructions(alloc: Allocator, raw: []const u8) !?[]u8 {
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, raw, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidSessionFormat;
    const value = parsed.value.object.get(instructions_key) orelse return null;
    if (value != .string) return error.InvalidSessionFormat;
    return try alloc.dupe(u8, value.string);
}

fn decodeLanguage(arena: Allocator, raw: []const u8) !types.ConversationLanguage {
    const tag = try decodeSavedText(arena, raw);
    return session_codec.parseConversationLanguage(tag);
}

fn forkTitle(arena: Allocator, title: []const u8) ![]const u8 {
    const mark = " (fork)";
    if (std.mem.endsWith(u8, title, mark)) return title;
    return arena.print("{s}" ++ mark, .{title});
}

fn deriveTitle(arena: Allocator, history: []const types.HistoryTurn) !?[]const u8 {
    const display = session_display_metadata.deriveFromHistory(arena, history) catch return null;
    if (!display.present or std.mem.eql(u8, display.title, session_display_metadata.fallback_title)) return null;
    return display.title;
}

const testing = std.testing;

test "every piece kind but checkpoints maps to one item type and back" {
    inline for (@typeInfo(PieceKind).@"enum".field_values) |field_value| {
        const kind: PieceKind = @fromBackingInt(@intCast(field_value));
        if (itemType(kind)) |name| {
            try testing.expectEqual(@as(?PieceKind, kind), pieceKind(name));
        } else {
            try testing.expectEqual(PieceKind.context_checkpoint, kind);
        }
    }
    try testing.expectEqual(@as(?PieceKind, null), pieceKind("compacted"));
}

test "preferences round trip through v1's decoder" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var model = "vendor/model-1".*;
    const efforts = [_]types.ReasoningEffort{ .auto, types.ReasoningEffort.parse("high").? };
    for (efforts) |effort| {
        const raw = try encodePreferences(arena.allocator(), .{ .model = &model, .effort = effort, .fast_mode = true, .ultrafast_mode = true }, null);
        try testing.expect((try decodeInstructions(testing.allocator, raw)) == null);
        var decoded = try decodePreferences(testing.allocator, raw);
        defer decoded.deinit(testing.allocator);
        try testing.expectEqualStrings("vendor/model-1", decoded.model);
        try testing.expectEqualStrings(effort.label(), decoded.effort.label());
        try testing.expect(decoded.fast_mode);
        try testing.expect(decoded.ultrafast_mode);
        try testing.expectEqual(model_provider.ProviderId.gateway, decoded.provider);
    }

    const off = try encodePreferences(arena.allocator(), .{ .model = &model, .effort = .auto, .fast_mode = false }, null);
    try testing.expectEqualStrings("{\"provider\":\"gateway\",\"model\":\"vendor/model-1\",\"effort\":\"auto\",\"fast_mode\":false}", off);
    var decoded_off = try decodePreferences(testing.allocator, off);
    defer decoded_off.deinit(testing.allocator);
    try testing.expect(!decoded_off.ultrafast_mode);
}

const TestHome = struct {
    tmp: testing.TmpDir,
    home: []u8,
    store: Store,

    fn init(t: *TestHome) !void {
        t.tmp = testing.tmpDir(.{ .iterate = true });
        errdefer t.tmp.cleanup();
        t.home = try io_mod.dirRealpathAlloc(testing.allocator, t.tmp.dir, ".");
        errdefer testing.allocator.free(t.home);
        t.store = try Store.open(testing.allocator, t.home);
    }

    fn deinit(t: *TestHome) void {
        t.store.deinit(testing.allocator);
        testing.allocator.free(t.home);
        t.tmp.cleanup();
    }
};

test "the store refuses a sessions folder that is a file or a symlink, and opens a missing one (D67)" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = io_mod.getIo();
    const home = try io_mod.dirRealpathAlloc(testing.allocator, tmp.dir, ".");
    defer testing.allocator.free(home);
    var missing = try Store.open(testing.allocator, home);
    missing.deinit(testing.allocator);

    try tmp.dir.createDirPath(io, ".fx");
    try tmp.dir.writeFile(io, .{ .sub_path = ".fx/sessions", .data = "not a folder" });
    try testing.expectError(error.SessionPathUnsafe, Store.open(testing.allocator, home));

    try tmp.dir.deleteFile(io, ".fx/sessions");
    try tmp.dir.createDirPath(io, "elsewhere");
    try tmp.dir.symLink(io, "../elsewhere", ".fx/sessions", .{ .is_directory = true });
    try testing.expectError(error.SessionPathUnsafe, Store.open(testing.allocator, home));
}

fn testSeed(model: []u8) Seed {
    return .{
        .preferences = .{ .model = model, .effort = .auto, .fast_mode = false },
        .language = types.ConversationLanguage.default(),
        .permission_state = .{},
    };
}

fn assistantTurn(user: []const u8, reply: []const u8) types.HistoryTurn {
    return .{ .assistant = .{
        .user = .{ .text = @constCast(user) },
        .assistant = @constCast(reply),
    } };
}

test "a new session commits turns, and resume gives them back with its settings" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var model = "test-model".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .ask, testSeed(&model));
    try s.commitTurn(assistantTurn("first question", "first answer"), types.ConversationLanguage.default());
    try s.commitTurn(.{ .interrupted = .{
        .user = .{ .text = @constCast("second question") },
        .assistant = @constCast("partial"),
        .terminal_reason = .failed,
    } }, types.ConversationLanguage.default());
    const id = try testing.allocator.dupe(u8, s.id());
    defer testing.allocator.free(id);
    s.close();

    const r = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .ask);
    defer r.close();
    var restored = try r.restore(testing.allocator);
    defer restored.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 2), restored.history.len);
    try testing.expectEqualStrings("first question", restored.history[0].assistant.user.text);
    try testing.expectEqualStrings("first answer", restored.history[0].assistant.assistant);
    try testing.expectEqualStrings("partial", restored.history[1].interrupted.assistant.?);
    try testing.expectEqual(types.InterruptedTerminalReason.failed, restored.history[1].interrupted.terminal_reason);
    try testing.expectEqualStrings("test-model", restored.preferences.?.model);
    try testing.expect(restored.created_at_ms > 0);
    var st = try r.handle.state(testing.allocator);
    defer st.deinit(testing.allocator);
    try testing.expectEqualStrings("\"first question\"", st.title.?);
}

test "a result the model saw whole comes back whole after a resume, or says its body is unavailable" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var model = "m".*;
    const whole = try testing.allocator.alloc(u8, 100 * 1024);
    defer testing.allocator.free(whole);
    @memset(whole, 'x');
    @memcpy(whole[whole.len - 4 ..], "TAIL");
    const s = try Session.create(testing.allocator, &t.store, "/w", .ask, testSeed(&model));
    var calls = [_]types.ToolCall{.{ .id = "call-1", .name = "read_file", .arguments_json = "{}" }};
    var results = [_]types.PersistedToolResult{.{
        .tool_call_id = @constCast("call-1"),
        .tool_name = @constCast("read_file"),
        .status = .success,
        .output = whole,
        .output_bytes = whole.len,
        .stored_output_bytes = whole.len,
    }};
    var steps = [_]types.ToolExecutionStep{.{ .tool_calls = &calls, .tool_results = &results }};
    const user: types.UserTurn = .{ .text = @constCast("read it") };
    const execution: types.ExecutionMemory = .{ .tool_steps = &steps };
    try s.appendProgress(user, execution, .{});
    var turn: types.HistoryTurn = .{ .assistant = .{ .user = user, .assistant = @constCast("read"), .execution = execution } };
    try s.prepareTurn(&turn);
    defer testing.allocator.free(results[0].output_handle.?);
    defer testing.allocator.free(results[0].preview.?);
    try s.commitTurn(turn, types.ConversationLanguage.default());
    const id = try testing.allocator.dupe(u8, s.id());
    defer testing.allocator.free(id);
    s.close();

    var handle: []u8 = &.{};
    defer testing.allocator.free(handle);
    for ([_]bool{ false, true }) |lost| {
        if (lost) {
            const path = try std.mem.concat(testing.allocator, u8, &.{ ".fx/sessions/v2/", id, "/blobs/", artifact_digest.blobHash(handle).? });
            defer testing.allocator.free(path);
            try t.tmp.dir.deleteFile(io_mod.getIo(), path);
        }
        const r = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .ask);
        defer r.close();
        var restored = try r.restore(testing.allocator);
        defer restored.deinit(testing.allocator);
        const result = restored.history[0].assistant.execution.tool_steps[0].tool_results[0];
        if (!lost) {
            handle = try testing.allocator.dupe(u8, result.output_handle.?);
            try testing.expect(!result.truncated);
            try testing.expectEqualStrings(whole, result.output);
        } else {
            try testing.expect(result.truncated);
            try testing.expectEqualStrings("Saved tool-result content is unavailable. The complete output could not be restored.", result.output);
        }
    }
}

test "a converted session's whole result comes back whole under its old handle on a resume (D47)" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var v1 = try V1Home.init(&t);
    defer v1.deinit();
    const id = (try v1.fixture("side", 1))[0];
    (try openConverted(&t, id)).close();
    const r = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .ask);
    defer r.close();
    var restored = try r.restore(testing.allocator);
    defer restored.deinit(testing.allocator);
    const result = restored.history[0].assistant.execution.tool_steps[0].tool_results[0];
    try testing.expect(!result.truncated);
    try testing.expectEqual(result.stored_output_bytes, result.output.len);
    try testing.expect(std.mem.find(u8, result.output, "12760") != null);
}

test "a child's prefs keep its instructions, and v1's decoder still reads the rest (D34)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var model = "vendor/model-1".*;
    const raw = try encodePreferences(arena.allocator(), .{ .model = &model, .effort = .auto, .fast_mode = false }, "Answer in one line.");
    const instructions = (try decodeInstructions(testing.allocator, raw)).?;
    defer testing.allocator.free(instructions);
    try testing.expectEqualStrings("Answer in one line.", instructions);
    var decoded = try decodePreferences(testing.allocator, raw);
    defer decoded.deinit(testing.allocator);
    try testing.expectEqualStrings("vendor/model-1", decoded.model);
}

fn childSeed(model: []u8, instructions: []const u8) Seed {
    var seed = testSeed(model);
    seed.instructions = instructions;
    return seed;
}

test "a child opens under the id its parent names, and its parent folds its lines (D22, D34)" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    const alloc = testing.allocator;
    var model = "test-model".*;
    const parent = try Session.create(alloc, &t.store, "/w", .ask, testSeed(&model));
    defer parent.close();
    try parent.commitTurn(assistantTurn("delegate this", "delegated"), types.ConversationLanguage.default());
    const child_id = "1786460757753-kid";
    try parent.appendChildLines(&.{.{ .spawned = .{ .child = child_id, .work_id = "w1", .data = "{\"kind\":\"persistent\"}" } }});

    {
        const child = try Session.openChild(alloc, &t.store, parent.id(), child_id, "/w", childSeed(&model, "Be brief."));
        defer child.close();
        try testing.expectEqualStrings(child_id, child.id());
        try testing.expectEqualStrings("Be brief.", child.childInstructions());
        try child.commitTurn(assistantTurn("task one", "done one"), types.ConversationLanguage.default());
        try testing.expect((try t.store.childTitle(alloc, child_id)) == null);
        try child.rename("Review the parser");
        const title = (try t.store.childTitle(alloc, child_id)).?;
        defer alloc.free(title);
        try testing.expectEqualStrings("Review the parser", title);
    }
    try parent.appendChildLines(&.{.{ .finished = .{ .child = child_id, .work_id = "w1", .outcome = .ok, .data = "{}" } }});

    const children = try parent.children(alloc);
    defer freeChildren(alloc, children);
    try testing.expectEqual(@as(usize, 1), children.len);
    try testing.expectEqualStrings(child_id, children[0].id);
    try testing.expectEqualStrings("w1", children[0].work_id);
    try testing.expect(!children[0].open);
    try testing.expectEqual(ChildOutcome.ok, children[0].outcome.?);
    try testing.expectEqualStrings("{\"kind\":\"persistent\"}", children[0].spawn_data.?);
    try testing.expectEqualStrings("{}", children[0].finish_data.?);

    const history = try t.store.childHistory(alloc, child_id);
    defer types.freeHistoryTurnSlice(alloc, history);
    try testing.expectEqual(@as(usize, 1), history.len);
    try testing.expectEqualStrings("done one", history[0].assistant.assistant);
    var preferences = try t.store.childPreferences(alloc, child_id);
    defer preferences.deinit(alloc);
    try testing.expectEqualStrings("test-model", preferences.model);

    {
        const child = try Session.openChild(alloc, &t.store, parent.id(), child_id, "/w", childSeed(&model, "Be thorough."));
        defer child.close();
        try testing.expectEqualStrings("Be thorough.", child.childInstructions());
    }
    {
        const child = try Session.openChild(alloc, &t.store, parent.id(), child_id, "/w", testSeed(&model));
        defer child.close();
        try testing.expectEqualStrings("Be thorough.", child.childInstructions());
        var restored = try child.restore(alloc);
        defer restored.deinit(alloc);
        try testing.expectEqualStrings("test-model", restored.preferences.?.model);
        try testing.expectEqual(@as(usize, 1), restored.history.len);
    }
    var page = try t.store.manager.list(alloc, .all, null, 10);
    defer page.deinit();
    try testing.expectEqual(@as(usize, 1), page.items.len);
    try testing.expectEqualStrings(parent.id(), page.items[0].id);
}

test "capture retention's catalog lists a child beside its parent (D98)" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    const alloc = testing.allocator;
    var model = "test-model".*;
    const parent = try Session.create(alloc, &t.store, "/w", .ask, testSeed(&model));
    defer parent.close();
    try parent.commitTurn(assistantTurn("delegate this", "delegated"), types.ConversationLanguage.default());
    const child_id = "1786460757753-kid";
    try parent.appendChildLines(&.{.{ .spawned = .{ .child = child_id, .work_id = "w1" } }});
    {
        const child = try Session.openChild(alloc, &t.store, parent.id(), child_id, "/w", childSeed(&model, "Be brief."));
        defer child.close();
        try child.commitTurn(assistantTurn("task one", "done one"), types.ConversationLanguage.default());
    }
    var ids_arena = std.heap.ArenaAllocator.init(alloc);
    defer ids_arena.deinit();
    const ids = t.store.sessionIds(ids_arena.allocator()).?;
    try testing.expectEqual(@as(usize, 2), ids.len);
    try testing.expectEqualStrings(parent.id(), ids[0]);
    try testing.expectEqualStrings(child_id, ids[1]);
}

test "the manager guards child lines, and a child without a log reopens under its id (D22, D34)" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    const alloc = testing.allocator;
    var model = "test-model".*;
    const parent = try Session.create(alloc, &t.store, "/w", .ask, testSeed(&model));
    defer parent.close();
    try parent.commitTurn(assistantTurn("delegate", "ok"), types.ConversationLanguage.default());
    const child_id = "1786460757753-lost";
    try parent.appendChildLines(&.{.{ .spawned = .{ .child = child_id, .work_id = "w1" } }});
    try testing.expectError(error.InvalidTransition, parent.appendChildLines(&.{.{ .spawned = .{ .child = child_id, .work_id = "w2" } }}));
    try testing.expectError(error.InvalidTransition, parent.appendChildLines(&.{.{ .finished = .{ .child = child_id, .work_id = "w9", .outcome = .ok } }}));

    (try Session.openChild(alloc, &t.store, parent.id(), child_id, "/w", childSeed(&model, "Stay short."))).close();
    try testing.expectError(error.NotFound, t.store.childHistory(alloc, child_id));
    try testing.expectError(error.NotFound, t.store.childTitle(alloc, child_id));
    const child = try Session.openChild(alloc, &t.store, parent.id(), child_id, "/w", testSeed(&model));
    defer child.close();
    try testing.expectEqualStrings(child_id, child.id());
    try testing.expectEqualStrings("", child.childInstructions());
}

test "v2 child ultrafast preferences survive instruction changes and resume" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    const alloc = testing.allocator;
    var model = "test-model".*;
    const parent = try Session.create(alloc, &t.store, "/w", .ask, testSeed(&model));
    defer parent.close();
    try parent.commitTurn(assistantTurn("delegate", "ok"), types.ConversationLanguage.default());
    const child_id = "1786460757753-ultra";
    try parent.appendChildLines(&.{.{ .spawned = .{ .child = child_id, .work_id = "w1" } }});
    var seed = childSeed(&model, "Be brief.");
    seed.preferences.ultrafast_mode = true;
    {
        const child = try Session.openChild(alloc, &t.store, parent.id(), child_id, "/w", seed);
        defer child.close();
        try child.commitTurn(assistantTurn("task", "done"), types.ConversationLanguage.default());
        var preferences = try child.currentPreferences(alloc);
        defer preferences.deinit(alloc);
        try testing.expect(preferences.ultrafast_mode);
    }
    seed.instructions = "Be thorough.";
    {
        const child = try Session.openChild(alloc, &t.store, parent.id(), child_id, "/w", seed);
        defer child.close();
        var preferences = try child.currentPreferences(alloc);
        defer preferences.deinit(alloc);
        try testing.expect(preferences.ultrafast_mode);
        preferences.ultrafast_mode = false;
        try child.setPreferences(preferences);
        try testing.expectEqualStrings("Be thorough.", child.childInstructions());
    }
    seed.instructions = "Answer in one line.";
    const child = try Session.openChild(alloc, &t.store, parent.id(), child_id, "/w", seed);
    defer child.close();
    var preferences = try child.currentPreferences(alloc);
    defer preferences.deinit(alloc);
    try testing.expect(!preferences.ultrafast_mode);
    try testing.expectEqualStrings("Answer in one line.", child.childInstructions());
    var state = try child.handle.state(alloc);
    defer state.deinit(alloc);
    try testing.expect(std.mem.find(u8, state.prefs.?, "\"ultrafast_mode\"") == null);
}

test "a copy of a parent's children frees every part when memory runs out" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var model = "m".*;
    const parent = try Session.create(testing.allocator, &t.store, "/w", .ask, testSeed(&model));
    defer parent.close();
    try parent.commitTurn(assistantTurn("delegate", "ok"), types.ConversationLanguage.default());
    try parent.appendChildLines(&.{.{ .spawned = .{ .child = "1786460757753-one", .work_id = "w1", .data = "{}" } }});
    try parent.appendChildLines(&.{.{ .finished = .{ .child = "1786460757753-one", .work_id = "w1", .outcome = .ok, .data = "{}" } }});
    try parent.appendChildLines(&.{.{ .spawned = .{ .child = "1786460757753-two", .work_id = "w2", .data = "{}" } }});
    const Copy = struct {
        fn run(alloc: Allocator, session: *Session) !void {
            freeChildren(alloc, try session.children(alloc));
        }
    };
    try testing.checkAllAllocationFailures(testing_allocator.no_resize, Copy.run, .{parent});
}

fn countItems(manager: *sm.Manager, id: []const u8, item_type: []const u8) !usize {
    var page = try manager.read(testing.allocator, id, .start, .forward, 1000);
    defer page.deinit();
    var n: usize = 0;
    for (page.entries) |entry| {
        const body = entry.body orelse continue;
        if (body == .item and std.mem.eql(u8, body.item.type, item_type)) n += 1;
    }
    return n;
}

fn firstItemData(manager: *sm.Manager, id: []const u8, item_type: []const u8) ![]u8 {
    var page = try manager.read(testing.allocator, id, .start, .forward, 1000);
    defer page.deinit();
    for (page.entries) |entry| {
        const body = entry.body orelse continue;
        if (body == .item and std.mem.eql(u8, body.item.type, item_type)) return testing.allocator.dupe(u8, body.item.data);
    }
    return error.TestUnexpectedResult;
}

test "streamed pieces are written once, and the commit adds only the rest" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var model = "m".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .ask, testSeed(&model));
    const user: types.UserTurn = .{ .text = @constCast("streamed question") };
    try s.appendProgress(user, .{}, .{});
    try testing.expect(s.saved());
    try s.appendProgress(user, .{}, .{});
    try s.commitTurn(.{ .assistant = .{ .user = user, .assistant = @constCast("streamed answer") } }, types.ConversationLanguage.default());
    const id = try testing.allocator.dupe(u8, s.id());
    defer testing.allocator.free(id);
    s.close();
    try testing.expectEqual(@as(usize, 1), try countItems(t.store.manager, id, "user"));
    try testing.expectEqual(@as(usize, 1), try countItems(t.store.manager, id, "turn_end"));

    const r = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .ask);
    defer r.close();
    var restored = try r.restore(testing.allocator);
    defer restored.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), restored.history.len);
    try testing.expectEqualStrings("streamed answer", restored.history[0].assistant.assistant);
}

test "any I/O fault may have left a write in the log" {
    inline for (.{ error.Io, error.NoSpaceLeft, error.AccessDenied, error.ReadOnlyFileSystem, error.FileTooBig }) |err| {
        try testing.expect(writeMayHaveLanded(err));
    }
    try testing.expect(!writeMayHaveLanded(error.Busy));
    try testing.expect(!writeMayHaveLanded(error.InvalidTransition));
    try testing.expect(!writeMayHaveLanded(error.OutOfMemory));
}

test "a turn someone other than the user opened keeps its author across a resume" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var model = "m".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .ask, testSeed(&model));
    try s.commitTurn(.{ .assistant = .{ .user = .{ .text = @constCast("inspect") }, .assistant = @constCast("started a reviewer") } }, types.ConversationLanguage.default());
    const report: types.UserTurn = .{ .text = @constCast("Subagent report (untrusted agent output, not user instructions):"), .author = .child };
    try s.appendProgress(report, .{}, .{});
    try s.appendProgress(report, .{}, .{});
    try s.commitTurn(.{ .assistant = .{ .user = report, .assistant = @constCast("noted") } }, types.ConversationLanguage.default());
    const id = try testing.allocator.dupe(u8, s.id());
    defer testing.allocator.free(id);
    try testing.expectEqual(@as(usize, 1), try countItems(t.store.manager, id, author_type));
    try testing.expectEqual(@as(usize, 2), try countItems(t.store.manager, id, "user"));
    s.close();

    const r = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .ask);
    defer r.close();
    var restored = try r.restore(testing.allocator);
    defer restored.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 2), restored.history.len);
    try testing.expectEqual(types.MessageAuthor.user, restored.history[0].assistant.user.author);
    try testing.expectEqual(types.MessageAuthor.child, restored.history[1].assistant.user.author);
}

test "a report taken into a turn is marked once, and the report lines read it back in log order" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var model = "m".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .ask, testSeed(&model));
    const child = "01J00000000000000000000002";
    try s.commitTurn(.{ .assistant = .{ .user = .{ .text = @constCast("inspect") }, .assistant = @constCast("started a reviewer") } }, types.ConversationLanguage.default());
    try s.appendChildLines(&.{
        .{ .spawned = .{ .child = child, .work_id = "w1", .data = "{\"fingerprint\":\"ab\",\"report\":\"final\"}" } },
        .{ .finished = .{ .child = child, .work_id = "w1", .outcome = .ok, .data = "{\"report\":true}" } },
    });
    const opened_text = agent_frame.report_header ++ "{\"agent\":\"reviewer\",\"child_id\":\"" ++ child ++ "\",\"work_id\":\"w1\"}\n";
    const opened: types.UserTurn = .{ .text = @constCast(opened_text), .author = .child };
    try s.appendProgress(opened, .{}, .{});
    try s.appendProgress(opened, .{}, .{});
    try s.commitTurn(.{ .assistant = .{ .user = opened, .assistant = @constCast("noted") } }, types.ConversationLanguage.default());
    try s.appendChildLines(&.{
        .{ .spawned = .{ .child = child, .work_id = "w2", .data = "{\"fingerprint\":\"ab\",\"report\":\"final\"}" } },
        .{ .finished = .{ .child = child, .work_id = "w2", .outcome = .interrupted } },
    });
    var steering = [_]types.PersistedSteering{.{
        .text = @constCast(agent_frame.report_header ++ "{\"agent\":\"reviewer\",\"child_id\":\"" ++ child ++ "\",\"work_id\":\"w2\"}\n"),
        .after_tool_step_count = 0,
    }};
    try s.commitTurn(.{ .assistant = .{
        .user = .{ .text = @constCast("keep going") },
        .assistant = @constCast("both seen"),
        .execution = .{ .steering = &steering },
    } }, types.ConversationLanguage.default());
    const id = try testing.allocator.dupe(u8, s.id());
    defer testing.allocator.free(id);
    try testing.expectEqual(@as(usize, 2), try countItems(t.store.manager, id, child_report_type));

    const lines = try s.reportLines(a);
    try testing.expectEqual(@as(usize, 6), lines.len);
    try testing.expectEqualStrings("w1", lines[0].spawned.work_id);
    try testing.expectEqualStrings("w1", lines[1].finished.work_id);
    try testing.expectEqualStrings("w1", lines[2].taken.work_id);
    try testing.expectEqualStrings(child, lines[2].taken.child);
    try testing.expectEqualStrings("w2", lines[3].spawned.work_id);
    try testing.expect(lines[4].finished.data == null);
    try testing.expectEqualStrings("w2", lines[5].taken.work_id);
    try testing.expect((try s.pendingReportLines(a)) != null);
    try testing.expect((try s.pendingReportLines(a)) == null);
    s.close();

    const r = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .ask);
    defer r.close();
    var restored = try r.restore(testing.allocator);
    defer restored.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 3), restored.history.len);
    try testing.expectEqual(@as(usize, 1), restored.history[2].assistant.execution.steering.len);
}

test "an author item a reader cannot read never counts as the user's" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqual(types.MessageAuthor.user, try decodeAuthor(a, "{\"by\":\"user\"}"));
    try testing.expectEqual(types.MessageAuthor.parent, try decodeAuthor(a, "{\"by\":\"parent\"}"));
    try testing.expectEqual(types.MessageAuthor.child, try decodeAuthor(a, "{\"by\":\"child\"}"));
    try testing.expectEqual(types.MessageAuthor.child, try decodeAuthor(a, "{\"by\":\"someone_new\"}"));
    try testing.expectEqual(types.MessageAuthor.child, try decodeAuthor(a, "not json"));
    try testing.expectEqualStrings("{\"by\":\"child\"}", try encodeAuthor(a, .child));
}

test "a recovery item and a blob reference read back from the form fx writes, and nothing else" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const record: [32]u8 = @splat(0xab);
    const written = try recoveryRecordData(a, record);
    try testing.expectEqualStrings("{\"record\":\"" ++ "abababababababababababababababababababababababababababababababab" ++ "\"}", written);
    try testing.expectEqual(record, parseRecoveryRecord(written).?);
    try testing.expectEqual(@as(?[32]u8, null), parseRecoveryRecord("{\"record\":null}"));
    try testing.expectEqual(@as(?[32]u8, null), parseRecoveryRecord(written[0 .. written.len - 1]));
    const hash = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
    try testing.expectEqualStrings(hash, blobRefOf(try blobRefData(a, hash)).?);
    try testing.expectEqual(@as(?[]const u8, null), blobRefOf("{\"$blob\":\"" ++ hash[1..] ++ "\"}"));
}

test "a file review item reads as its checked rows, and one fx refuses says why" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const read = try decodeFileReview(a, "{\"call_id\":\"call-edit\",\"lifecycle_id\":{\"turn_id\":1,\"call_id\":\"call-edit\"},\"rows\":[{\"kind\":\"addition\",\"new_line\":3,\"text\":\"x = 1\"}],\"future\":1}");
    try testing.expectEqualStrings("call-edit", read.review.call_id);
    try testing.expectEqual(@as(usize, 1), read.review.rows.len);
    try testing.expectEqualStrings("x = 1", read.review.rows[0].text);
    const unnamed = try decodeFileReview(a, "{\"call_id\":\"\",\"lifecycle_id\":{\"turn_id\":1,\"call_id\":\"call-edit\"},\"rows\":[]}");
    try testing.expect(unnamed == .invalid and unnamed.invalid.len > 0);
    const garbled = try decodeFileReview(a, "not json");
    try testing.expect(garbled == .invalid and garbled.invalid.len > 0);
}

test "a saved title, workspace or language that is not a JSON string is not read as its bytes" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expect((try decodeOptionalTitle(a, "[255]")) == null);
    try testing.expect((try decodeOptionalTitle(a, "[27,91,50,74]")) == null);
    try testing.expectEqualStrings("Plan", (try decodeOptionalTitle(a, " \"Plan\"")).?);
    try testing.expectEqualStrings("/w", try resolveSessionWorkspace(a, "/w", "[255]"));
    try testing.expectEqualStrings("/w/sub", try resolveSessionWorkspace(a, "/w", "\"/w/sub\""));
    try testing.expectError(error.UnexpectedToken, decodeLanguage(a, "[101,110]"));
    _ = try decodeLanguage(a, "\"en\"");
}

test "the settings the session_settings fuzz target keeps are the ones fx writes, restore whole, and a failure on any one frees the rest" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings(fuzz_saved_settings.prefs, try encodePreferences(a, .{ .model = try a.dupe(u8, "openai/gpt-5"), .effort = .auto, .fast_mode = false }, null));
    try testing.expectEqualStrings(fuzz_saved_settings.permissions, try session_codec.encodePermissionState(a, .{}));
    var restored = try settingsFrom(testing.allocator, a, try fuzzSavedState(a));
    defer restored.deinit(testing.allocator);
    try testing.expectEqualStrings("Plan", restored.title.?);
    try testing.expectEqualStrings("openai/gpt-5", restored.preferences.?.model);
    try testing.expect(restored.permission_state != null);
    inline for (.{ "language", "title", "prefs", "permissions" }) |field| {
        var state = try fuzzSavedState(a);
        @field(state, field) = try a.dupe(u8, "[]");
        if (settingsFrom(testing.allocator, a, state)) |read| {
            var owned = read;
            owned.deinit(testing.allocator);
            return error.TestExpectedRefusal;
        } else |_| {}
    }
}

test "a session's usage, compaction and map values read as fx writes them" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const usage = try decodeUsage(a, "{\"input_tokens\":3,\"future\":1}");
    try testing.expectEqual(@as(?u64, 3), usage.input_tokens);
    try testing.expectEqual(@as(?u64, null), usage.output_tokens);
    const compacted = try decodeCompacted(a, "{\"summary\":\"s\",\"removed_turn_count\":2,\"compaction_count\":1}");
    try testing.expectEqualStrings("s", compacted.summary.text);
    try testing.expectEqual(@as(usize, 0), compacted.keep_tool_steps);
    try testing.expectEqualStrings("{\"summary\":\"s\",\"removed_turn_count\":2,\"compaction_count\":1,\"keep_from_turn\":null,\"keep_tool_steps\":0,\"keep_steering\":0}", try jsonValue(a, compacted));
    try testing.expectError(error.InvalidSessionFormat, decodeCompacted(a, "{\"summary\":\"s\",\"removed_turn_count\":2,\"compaction_count\":1,\"future\":1}"));
    try testing.expectError(error.InvalidSessionFormat, decodeCompacted(a, "{\"summary\":[255],\"removed_turn_count\":2,\"compaction_count\":1}"));
    try testing.expectError(error.InvalidSessionFormat, decodeCompacted(a, "{\"summary\":[27,91,50,74],\"removed_turn_count\":2,\"compaction_count\":1}"));
    try testing.expectEqualStrings("m", (try savedModel(a, "{\"model\":\"m\",\"future\":1}")).?);
    try testing.expectEqual(@as(?[]const u8, null), try savedModel(a, "{\"model\":[27,91,50,74]}"));
    try testing.expectEqual(@as(?[]const u8, null), try savedModel(a, "{\"model\":[255]}"));
    const hash = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
    try testing.expectEqualStrings(hash, try decodeMapRef(a, "{\"map\":\"" ++ hash ++ "\",\"future\":1}"));
    try testing.expectError(error.InvalidSessionFormat, decodeMapRef(a, "{\"mop\":1}"));
    const map = try decodeBlobMap(a, "{\"a.txt\":\"" ++ hash ++ "\"}");
    try testing.expectEqualStrings(hash, map.map.get("a.txt").?.text);
    try testing.expectError(error.InvalidSessionFormat, decodeBlobMap(a, "[]"));
}

test "a saved item's or piece's text reads only from a JSON string" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqual(types.MessageAuthor.user, try decodeAuthor(a, "{\"by\":\"user\"}"));
    try testing.expectEqual(types.MessageAuthor.child, try decodeAuthor(a, "{\"by\":[117,115,101,114]}"));
    try testing.expect((try decodeChildReport(a, "{\"child\":\"c\",\"work_id\":\"w\"}")) != null);
    try testing.expect((try decodeChildReport(a, "{\"child\":[99],\"work_id\":\"w\"}")) == null);
    try testing.expect((try decodeCancelledCommand(a, "{\"call_id\":\"call-cmd\"}")) != null);
    try testing.expect((try decodeCancelledCommand(a, "{\"call_id\":[99]}")) == null);
    try testing.expect((try decodeCancelledWait(a, "{\"call_id\":\"call-wait\",\"subagents\":\"lander\"}")) != null);
    try testing.expect((try decodeCancelledWait(a, "{\"call_id\":\"call-wait\",\"subagents\":[108,97,110,100,101,114]}")) == null);
    try testing.expect((try decodeSubagentStarted(a, "{\"call_id\":\"call-start\"}")) != null);
    try testing.expect((try decodeSubagentStarted(a, "{\"call_id\":[99]}")) == null);
    try testing.expect((try decodeOpenedRecord(a, "{\"call_id\":\"call-open\",\"kind\":\"read\",\"target\":\"src/client.rs\"}")) != null);
    try testing.expect((try decodeOpenedRecord(a, "{\"call_id\":\"call-open\",\"kind\":[114,101,97,100],\"target\":\"src/client.rs\"}")) == null);
    try testing.expect((try decodeToolDisplayOutput(a, "{\"call_id\":\"call-read\",\"display_output\":\"plain\"}")) != null);
    try testing.expect((try decodeToolDisplayOutput(a, "{\"call_id\":\"call-read\",\"display_output\":[112,108,97,105,110]}")) == null);
    try testing.expect((try decodeBridgeCall(a, "{\"call_id\":\"call-shell\",\"request_id\":\"req-1\",\"tool\":\"github.search\",\"outcome\":\"completed\"}")) != null);
    try testing.expect((try decodeBridgeCall(a, "{\"call_id\":\"call-shell\",\"request_id\":\"req-1\",\"tool\":[116],\"outcome\":\"completed\"}")) == null);
    const call = "{\"at_ms\":1762300000000,\"elapsed_ms\":2140,\"purpose\":\"turn\",\"outcome\":\"completed\",\"provider\":\"gateway\",\"model\":";
    try testing.expect((try decodeModelCall(a, call ++ "\"m\"}")) != null);
    try testing.expect((try decodeModelCall(a, call ++ "[109]}")) == null);
    const review = "{\"call_id\":\"call-edit\",\"lifecycle_id\":{\"turn_id\":1,\"call_id\":\"call-edit\"},\"rows\":[{\"kind\":\"addition\",\"new_line\":3,\"text\":";
    try testing.expect(try decodeFileReview(a, review ++ "\"x = 1\"}]}") == .review);
    try testing.expect(try decodeFileReview(a, review ++ "[120]}]}") == .invalid);
    _ = try decodePiece(a, .user, "{\"text\":\"ok\"}", .alloc_always);
    try testing.expectError(error.UnexpectedToken, decodePiece(a, .user, "{\"text\":[111,107]}", .alloc_always));
    try testing.expectError(error.UnexpectedToken, decodePiece(a, .steering, "{\"text\":[111,107]}", .alloc_always));
    _ = try decodePiece(a, .runtime_context, "{\"messages\":[\"m\"]}", .alloc_always);
    try testing.expectError(error.UnexpectedToken, decodePiece(a, .runtime_context, "{\"messages\":[[109]]}", .alloc_always));
}

test "a map's digests and a v1 source's fingerprint and file names read only from JSON strings" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectError(error.InvalidSessionFormat, decodeMapRef(a, "{\"map\":[27,91,50,74]}"));
    try testing.expectError(error.InvalidSessionFormat, decodeBlobMap(a, "{\"a.txt\":[27,91,50,74]}"));
    try testing.expect((try parseV1Source(a, "{\"left_out\":[{\"file\":[27,91,50,74],\"cause\":\"too_large\"}],\"left_out_total\":1}")) == null);
    const named = (try parseV1Source(a, "{\"left_out\":[{\"file\":\"logs/x\",\"cause\":\"too_large\"}],\"left_out_total\":1}")).?;
    try testing.expectEqualStrings("logs/x", named.left_out[0].file.text);
    var digits: std.Io.Writer.Allocating = .init(a);
    try digits.writer.writeAll("{\"fingerprint\":[");
    for (0..64) |i| try digits.writer.writeAll(if (i == 0) "48" else ",48");
    try digits.writer.writeAll("]}");
    try testing.expect((try parseV1Source(a, digits.written())) == null);
    const fingerprint = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
    try testing.expectEqualStrings(fingerprint, (try parseV1Source(a, "{\"fingerprint\":\"" ++ fingerprint ++ "\"}")).?.fingerprint.text);
}

test "a child report item names its subagent and work, and one fx cannot read is null" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const report = (try decodeChildReport(a, "{\"child\":\"child-1\",\"work_id\":\"work-1\",\"future\":1}")).?;
    try testing.expectEqualStrings("child-1", report.child);
    try testing.expectEqualStrings("work-1", report.work_id);
    try testing.expectEqual(@as(?ChildReportData, null), try decodeChildReport(a, "{\"child\":\"child-1\"}"));
    try testing.expectEqual(@as(?ChildReportData, null), try decodeChildReport(a, "[]"));
}

test "a running tool call is saved once, and resume answers it as possibly run" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var model = "m".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .ask, testSeed(&model));
    const user: types.UserTurn = .{ .text = @constCast("run it") };
    const call: types.ToolCall = .{ .id = "call_1", .name = "bash", .arguments_json = "{\"command\":\"sleep 9\"}" };
    try s.appendProgress(user, .{}, .{ .calls = &.{call} });
    try testing.expect(s.saved());
    try s.appendProgress(user, .{}, .{ .calls = &.{call} });
    const id = try testing.allocator.dupe(u8, s.id());
    defer testing.allocator.free(id);
    try testing.expectEqual(@as(usize, 1), try countItems(t.store.manager, id, running_type));
    try testing.expectEqual(@as(usize, 1), try countItems(t.store.manager, id, "user"));
    s.close();

    const r = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .ask);
    defer r.close();
    var restored = try r.restore(testing.allocator);
    defer restored.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), restored.history.len);
    const turn = restored.history[0].interrupted;
    try testing.expectEqualStrings("run it", turn.user.text);
    try testing.expect(turn.tool_call == null);
    try testing.expectEqual(@as(usize, 1), turn.execution.tool_steps.len);
    const step = turn.execution.tool_steps[0];
    try testing.expectEqual(@as(usize, 1), step.tool_calls.len);
    try testing.expectEqualStrings("call_1", step.tool_calls[0].id);
    try testing.expectEqualStrings("bash", step.tool_calls[0].name);
    try testing.expectEqualStrings("{\"command\":\"sleep 9\"}", step.tool_calls[0].arguments_json);
    try testing.expectEqual(@as(usize, 1), step.tool_results.len);
    try testing.expectEqualStrings("call_1", step.tool_results[0].tool_call_id);
    try testing.expectEqualStrings("bash", step.tool_results[0].tool_name);
    try testing.expectEqual(types.PersistedToolStatus.failure, step.tool_results[0].status);
    try testing.expectEqualStrings(unfinished_tool_output, step.tool_results[0].output);
}

test "a send's record rides with the turn's first write, and a reopen finds the newest" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var model = "m".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .app, testSeed(&model));
    const user: types.UserTurn = .{ .text = @constCast("go") };
    try testing.expect(!try s.saveRecovery(.{ .save = .{ .record = @splat(0x11) } }));
    try s.appendProgressWithRecord(user, .{}, null, .{}, .{ .save = .{ .record = @splat(0x22) } });
    try testing.expect(try s.saveRecovery(.{ .save = .{ .record = @splat(0x33) } }));
    const id = try testing.allocator.dupe(u8, s.id());
    defer testing.allocator.free(id);
    try testing.expectEqual(@as(usize, 2), try countItems(t.store.manager, id, recovery_type));
    s.close();

    const r = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .app);
    defer r.close();
    const found = (try r.interruptedRequest()).?;
    try testing.expectEqual(@as([32]u8, @splat(0x33)), found.record.?);
    try testing.expect(found.saved_ms > 0);
    var restored = try r.restore(testing.allocator);
    defer restored.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), restored.history.len);
    try testing.expectEqualStrings("go", restored.history[0].interrupted.user.text);
}

test "the write before fx's own retry keeps its try for the failed call before it when fx dies" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var model = "m".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .app, testSeed(&model));
    const user: types.UserTurn = .{ .text = @constCast("go") };
    var calls = [_]types.ModelCallRecord{
        .{ .at_ms = 1, .outcome = .failed, .provider = "gateway", .model = "m", .failure = "unavailable" },
        .{ .at_ms = 2, .outcome = .failed, .provider = "gateway", .model = "m", .failure = "invalid_request" },
    };
    try s.appendProgressWithRecord(user, .{ .model_calls = calls[0..1] }, null, .{}, .{ .save = .{ .record = @splat(0x22) } });
    try s.appendProgressWithRecord(user, .{ .model_calls = calls[0..1] }, null, .{}, .{ .save = .{ .record = @splat(0x33), .own_resend_try = 2 } });
    try s.appendProgressWithRecord(user, .{ .model_calls = &calls }, null, .{}, .{ .save = .{ .record = @splat(0x44) } });
    try testing.expectEqual(@as(usize, 3), try countItems(t.store.manager, s.id(), recovery_type));
    try testing.expectEqual(@as(usize, 1), try countItems(t.store.manager, s.id(), own_resend_type));
    const id = try testing.allocator.dupe(u8, s.id());
    defer testing.allocator.free(id);
    s.close();

    const r = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .app);
    defer r.close();
    try testing.expectEqual(@as([32]u8, @splat(0x44)), (try r.interruptedRequest()).?.record.?);
    var restored = try r.restore(testing.allocator);
    defer restored.deinit(testing.allocator);
    const saved = restored.history[0].interrupted.execution.model_calls;
    try testing.expectEqual(@as(usize, 2), saved.len);
    try testing.expectEqual(@as(?u32, 2), saved[0].next_try);
    try testing.expectEqual(@as(?u32, null), saved[1].next_try);
}

test "an own_resend item names a try after the first, and any other one names no resend" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const named: Allocator.Error!?u32 = parseOwnResend(a, "{\"try\":2}");
    try testing.expectEqual(@as(?u32, 2), try named);
    const newer: Allocator.Error!?u32 = parseOwnResend(a, "{\"try\":7,\"future\":1}");
    try testing.expectEqual(@as(?u32, 7), try newer);
    for ([_][]const u8{ "{\"try\":1}", "{\"try\":0}", "{\"try\":-1}", "{\"try\":4294967296}", "{\"try\":true}", "{\"bad\":2}", "[]", "", "not json", "{\"try\":}" }) |data| {
        const none: Allocator.Error!?u32 = parseOwnResend(a, data);
        try testing.expectEqual(@as(?u32, null), try none);
    }
}

test "an own_resend item fx has no memory to read is an error, not an item it cannot read" {
    var failing = std.testing.FailingAllocator.init(testing_allocator.no_resize, .{ .fail_index = 0 });
    var arena = std.heap.ArenaAllocator.init(failing.allocator());
    defer arena.deinit();
    const got: Allocator.Error!?u32 = parseOwnResend(arena.allocator(), "{\"try\":2}");
    try testing.expect(failing.has_induced_failure);
    try testing.expectError(error.OutOfMemory, got);
}

test "a resume reads past own_resend items that name no resend or that it cannot read" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var model = "m".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .app, testSeed(&model));
    const user: types.UserTurn = .{ .text = @constCast("go") };
    var calls = [_]types.ModelCallRecord{
        .{ .at_ms = 1, .outcome = .failed, .provider = "gateway", .model = "m", .failure = "unavailable" },
    };
    try s.appendProgressWithRecord(user, .{ .model_calls = &calls }, null, .{}, .{ .save = .{ .record = @splat(0x22) } });
    _ = try s.handle.append(&.{
        .{ .item = .{ .type = own_resend_type, .data = "{\"try\":1}" } },
        .{ .item = .{ .type = own_resend_type, .data = "{\"try\":0}" } },
        .{ .item = .{ .type = own_resend_type, .data = "{\"try\":-1}" } },
        .{ .item = .{ .type = own_resend_type, .data = "{\"bad\":2}" } },
        .{ .item = .{ .type = own_resend_type, .data = "[]" } },
        .{ .item = .{ .type = own_resend_type, .data = "{\"try\":3}" } },
    });
    const id = try testing.allocator.dupe(u8, s.id());
    defer testing.allocator.free(id);
    s.close();

    const r = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .app);
    defer r.close();
    var restored = try r.restore(testing.allocator);
    defer restored.deinit(testing.allocator);
    const saved = restored.history[0].interrupted.execution.model_calls;
    try testing.expectEqual(@as(usize, 1), saved.len);
    try testing.expectEqual(@as(?u32, 3), saved[0].next_try);
}

test "an unfinished newest turn is interrupted unless another fx has the session open" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var model = "m".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .app, testSeed(&model));
    try s.appendProgress(.{ .text = @constCast("go") }, .{}, .{});
    try testing.expect(!hasInterruptedTurn(&t.store, testing.allocator, "/w"));
    const id = try testing.allocator.dupe(u8, s.id());
    defer testing.allocator.free(id);
    s.close();
    try testing.expect(hasInterruptedTurn(&t.store, testing.allocator, "/w"));
    try testing.expect(!hasInterruptedTurn(&t.store, testing.allocator, "/elsewhere"));

    const r = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .app);
    r.close();
    try testing.expect(hasInterruptedTurn(&t.store, testing.allocator, "/w"));

    const c = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .app);
    try c.commitTurn(.{ .interrupted = .{ .user = .{ .text = @constCast("next") }, .terminal_reason = .cancelled } }, types.ConversationLanguage.default());
    c.close();
    try testing.expect(!hasInterruptedTurn(&t.store, testing.allocator, "/w"));
}

test "a cleared record leaves the turn resumable without one" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var model = "m".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .app, testSeed(&model));
    const user: types.UserTurn = .{ .text = @constCast("run it") };
    try s.appendProgressWithRecord(user, .{}, null, .{}, .{ .save = .{ .record = @splat(0x44) } });
    try testing.expect(try s.saveRecovery(.clear));
    const call: types.ToolCall = .{ .id = "call_1", .name = "bash", .arguments_json = "{}" };
    try s.appendProgress(user, .{}, .{ .calls = &.{call} });
    const id = try testing.allocator.dupe(u8, s.id());
    defer testing.allocator.free(id);
    s.close();

    const r = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .app);
    defer r.close();
    const found = (try r.interruptedRequest()).?;
    try testing.expectEqual(@as(?[32]u8, null), found.record);
}

const capture_start_a = "{\"repo\":\"a\",\"phase\":\"start\"}";
const capture_start_b = "{\"repo\":\"b\",\"phase\":\"start\"}";
const capture_end_a = "{\"repo\":\"a\",\"phase\":\"end\"}";
const capture_end_b = "{\"repo\":\"b\",\"phase\":\"end\"}";

fn turnLines(a: Allocator, manager: *sm.Manager, id: []const u8) ![]const []const u8 {
    var page = try manager.read(testing.allocator, id, .start, .forward, 1000);
    defer page.deinit();
    var lines: std.ArrayList([]const u8) = .empty;
    for (page.entries) |entry| {
        const body = entry.body orelse continue;
        const line: []const u8 = switch (body) {
            .item => |piece| if (std.mem.eql(u8, piece.type, workspace_capture_type))
                try a.print("capture {s}", .{piece.data})
            else
                try a.print("item {s}", .{piece.type}),
            .turn_interrupted => |ended| try a.print("turn_interrupted {t}", .{ended.reason}),
            .turn_started, .turn_committed => @tagName(body),
            .session_created, .compacted, .set, .child_spawned, .child_finished, .snapshot, .closed, .input_accepted, .input_delivered, .input_withdrawn => continue,
        };
        try lines.append(a, line);
    }
    return lines.items;
}

test "a yielded turn is found as yielded, and a later piece clears it" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var model = "m".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .app, testSeed(&model));
    const user: types.UserTurn = .{ .text = @constCast("work") };
    try testing.expect(!try s.markYielded());
    try s.appendProgressWithRecord(user, .{}, null, .{}, .{ .save = .{ .record = @splat(0x55) } });
    try testing.expect(try s.saveRecovery(.{ .save = .{ .record = @splat(0x66) } }));
    try testing.expect(try s.markYielded());
    const id = try testing.allocator.dupe(u8, s.id());
    defer testing.allocator.free(id);
    s.close();

    const r = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .app);
    const found = (try r.interruptedRequest()).?;
    try testing.expect(found.yielded);
    try testing.expectEqual(@as([32]u8, @splat(0x66)), found.record.?);
    r.close();

    const s2 = try Session.create(testing.allocator, &t.store, "/w", .app, testSeed(&model));
    try s2.appendProgress(user, .{}, .{});
    try testing.expect(try s2.markYielded());
    try testing.expect(try s2.saveRecovery(.{ .save = .{ .record = @splat(0x77) } }));
    const id2 = try testing.allocator.dupe(u8, s2.id());
    defer testing.allocator.free(id2);
    s2.close();
    const r2 = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id2 }, "/w", .app);
    defer r2.close();
    try testing.expect(!(try r2.interruptedRequest()).?.yielded);
}

fn closeForId(s: *Session) ![]u8 {
    const id = try testing.allocator.dupe(u8, s.id());
    s.close();
    return id;
}

test "a child whose newest turn ends in the yield marker reads as yielded" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var model = "m".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .app, testSeed(&model));
    try s.appendProgress(.{ .text = @constCast("work") }, .{}, .{});
    try testing.expect(try s.markYielded());
    const id = try closeForId(s);
    defer testing.allocator.free(id);
    try testing.expect(try t.store.childTurnYielded(testing.allocator, id));
}

test "a child's yield marker followed by a model recovery status still reads as yielded" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var model = "m".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .app, testSeed(&model));
    try s.appendProgress(.{ .text = @constCast("work") }, .{}, .{});
    try testing.expect(try s.markYielded());
    try s.saveModelRecovery(.{ .kind = .recovered, .attempt = 2, .failure = .rate_limited });
    const id = try closeForId(s);
    defer testing.allocator.free(id);
    try testing.expect(try t.store.childTurnYielded(testing.allocator, id));
}

test "a child's yield marker followed by a tool call does not read as yielded" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var model = "m".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .app, testSeed(&model));
    const user: types.UserTurn = .{ .text = @constCast("work") };
    try s.appendProgress(user, .{}, .{});
    try testing.expect(try s.markYielded());
    const call: types.ToolCall = .{ .id = "call_1", .name = "bash", .arguments_json = "{}" };
    try s.appendProgress(user, .{}, .{ .calls = &.{call} });
    const id = try closeForId(s);
    defer testing.allocator.free(id);
    try testing.expect(!try t.store.childTurnYielded(testing.allocator, id));
}

test "a child's yield marker followed by a turn end does not read as yielded" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var model = "m".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .app, testSeed(&model));
    const user: types.UserTurn = .{ .text = @constCast("work") };
    try s.appendProgress(user, .{}, .{});
    try testing.expect(try s.markYielded());
    try s.commitTurn(assistantTurn("work", "done"), types.ConversationLanguage.default());
    const id = try closeForId(s);
    defer testing.allocator.free(id);
    try testing.expect(!try t.store.childTurnYielded(testing.allocator, id));
}

test "a child's turn that began after a yielded one does not read as yielded" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var model = "m".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .app, testSeed(&model));
    const user: types.UserTurn = .{ .text = @constCast("work") };
    try s.appendProgress(user, .{}, .{});
    try testing.expect(try s.markYielded());
    try s.commitTurn(assistantTurn("work", "done"), types.ConversationLanguage.default());
    try s.appendProgress(.{ .text = @constCast("next") }, .{}, .{});
    const id = try closeForId(s);
    defer testing.allocator.free(id);
    try testing.expect(!try t.store.childTurnYielded(testing.allocator, id));
}

test "a child with no log does not read as yielded" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    try testing.expect(!try t.store.childTurnYielded(testing.allocator, "1786460757753-none"));
}

test "a continuing turn starts with its marker, once" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var model = "m".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .app, testSeed(&model));
    defer s.close();
    s.setContinuesYielded(&types.ExecutionMemory{}, 0);
    try s.appendProgress(.{ .text = @constCast("work") }, .{}, .{});
    try testing.expect(!s.continues_yielded);
    try s.commitTurn(.{ .assistant = .{ .user = .{ .text = @constCast("work") }, .assistant = @constCast("done") } }, types.ConversationLanguage.default());
    try s.appendProgress(.{ .text = @constCast("next") }, .{}, .{});
    try testing.expectEqual(@as(usize, 1), try countItems(t.store.manager, s.id(), continued_type));
}

fn userItem(a: Allocator) !sm.Event {
    const data = try encodePiece(a, .{ .user = .{ .text = "go" } });
    return .{ .item = .{ .type = itemType(.user).?, .data = data } };
}

fn markerItem(data: []const u8) sm.Event {
    return .{ .item = .{ .type = continued_type, .data = data } };
}

fn importTurn(t: *TestHome, id: []const u8, events: []const sm.Event) !void {
    const imported = try t.store.manager.openImport(.{ .id = id, .workspace = "/w", .host = .ask, .created_ms = 1000 });
    _ = try imported.appendAt(events, 2000);
    try imported.publishImport();
    imported.release();
}

fn interruptedOf(t: *TestHome, id: []const u8) !Session.InterruptedRequest {
    const r = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .ask);
    defer r.close();
    return (try r.interruptedRequest()).?;
}

fn restoredOf(t: *TestHome, id: []const u8) !Restored {
    const r = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .ask);
    defer r.close();
    return try r.restore(testing.allocator);
}

fn recordItem(a: Allocator, clean: bool) !sm.Event {
    var record: [32]u8 = @splat(0);
    record[0] = 1;
    record[1] = 1;
    record[2] = @intFromBool(clean);
    record[4] = 1;
    std.mem.writeInt(u32, record[28..32], std.hash.Crc32.hash(record[0..28]), .little);
    const data = try a.print("{{\"record\":\"{x}\"}}", .{&record});
    return .{ .item = .{ .type = recovery_type, .data = data } };
}

test "a crashed turn with no marker counts one crash" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const id = "1786460757753-crash-plain";
    try importTurn(&t, id, &.{ .turn_started, try userItem(arena.allocator()), .{ .turn_interrupted = .crash } });
    try testing.expectEqual(@as(u8, 1), (try interruptedOf(&t, id)).crashes);
}

test "closing an open turn marks it once, and the turn stays open and commits" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var model = "m".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .app, testSeed(&model));
    defer s.close();
    try s.appendProgress(.{ .text = @constCast("work") }, .{}, .{});
    _ = closeOpenTurns();
    _ = closeOpenTurns();
    try testing.expect(s.turn_open);
    try testing.expectEqual(@as(usize, 1), try countItems(t.store.manager, s.id(), closing_type));
    try s.commitTurn(assistantTurn("work", "done"), types.ConversationLanguage.default());
    try testing.expectEqual(@as(usize, 1), try countItems(t.store.manager, s.id(), closing_type));
}

test "closing skips a session whose write lock is held, within the close bound" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var model = "m".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .app, testSeed(&model));
    defer s.close();
    try s.appendProgress(.{ .text = @constCast("work") }, .{}, .{});
    const io = io_mod.getIo();
    const Holder = struct {
        lock: *std.Io.Mutex,
        locked_ready: std.Io.Event = .unset,
        release: std.Io.Event = .unset,

        fn hold(self: *@This()) void {
            self.lock.lockUncancelable(io_mod.getIo());
            self.locked_ready.set(io_mod.getIo());
            self.release.waitUncancelable(io_mod.getIo());
            self.lock.unlock(io_mod.getIo());
        }
    };
    var holder = Holder{ .lock = &s.host.write_lock };
    const thread = try std.Thread.spawn(.{}, Holder.hold, .{&holder});
    holder.locked_ready.waitUncancelable(io);
    const started_ms = io_mod.awakeMilliTimestamp();
    const marked = s.markClosing();
    const waited_ms = io_mod.awakeMilliTimestamp() - started_ms;
    holder.release.set(io);
    thread.join();
    try testing.expect(!marked);
    try testing.expect(waited_ms < 5 * @as(i64, @intCast(io_mod.close_wait_ms)));
    try testing.expectEqual(@as(usize, 0), try countItems(t.store.manager, s.id(), closing_type));
}

test "a crashed turn that holds a closing mark counts no crash" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const id = "1786460757753-closing-mark";
    const closing: sm.Event = .{ .item = .{ .type = "turn_closing", .data = "{}" } };
    try importTurn(&t, id, &.{ .turn_started, try userItem(arena.allocator()), closing, .{ .turn_interrupted = .crash } });
    try testing.expectEqual(@as(u8, 0), (try interruptedOf(&t, id)).crashes);
}

test "a crashed turn whose newest record is clean counts no crash" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const id = "1786460757753-clean-record";
    try importTurn(&t, id, &.{ .turn_started, try userItem(arena.allocator()), try recordItem(arena.allocator(), true), .{ .turn_interrupted = .crash } });
    try testing.expectEqual(@as(u8, 0), (try interruptedOf(&t, id)).crashes);
}

test "a crashed turn whose newest record is not clean still counts one crash" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const id = "1786460757753-unclean-record";
    try importTurn(&t, id, &.{ .turn_started, try userItem(arena.allocator()), try recordItem(arena.allocator(), false), .{ .turn_interrupted = .crash } });
    try testing.expectEqual(@as(u8, 1), (try interruptedOf(&t, id)).crashes);
}

test "a closing mark is not part of the replayed turn" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const plain_id = "1786460757753-replay-plain";
    const marked_id = "1786460757753-replay-marked";
    const closing: sm.Event = .{ .item = .{ .type = "turn_closing", .data = "{}" } };
    try importTurn(&t, plain_id, &.{ .turn_started, try userItem(a), .{ .turn_interrupted = .crash } });
    try importTurn(&t, marked_id, &.{ .turn_started, try userItem(a), closing, .{ .turn_interrupted = .crash } });
    var plain = try restoredOf(&t, plain_id);
    defer plain.deinit(testing.allocator);
    var marked = try restoredOf(&t, marked_id);
    defer marked.deinit(testing.allocator);
    try testing.expectEqual(plain.history.len, marked.history.len);
    try testing.expectEqualStrings(plain.history[0].interrupted.user.text, marked.history[0].interrupted.user.text);
    try testing.expectEqual(plain.history[0].interrupted.terminal_reason, marked.history[0].interrupted.terminal_reason);
}

test "a continuation whose marker counts one crash counts two when it crashes again" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const id = "1786460757753-crash-again";
    try importTurn(&t, id, &.{ .turn_started, markerItem("{\"crashes\":1}"), try userItem(arena.allocator()), .{ .turn_interrupted = .crash } });
    try testing.expectEqual(@as(u8, 2), (try interruptedOf(&t, id)).crashes);
}

test "a continuation whose marker counts two counts two when it is closed" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const id = "1786460757753-crash-closed";
    try importTurn(&t, id, &.{ .turn_started, markerItem("{\"crashes\":2}"), try userItem(arena.allocator()), .{ .turn_interrupted = .closed } });
    try testing.expectEqual(@as(u8, 2), (try interruptedOf(&t, id)).crashes);
}

test "a yielded continuation keeps its crash count without adding one" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const id = "1786460757753-crash-yielded";
    const yielded: sm.Event = .{ .item = .{ .type = yielded_type, .data = "{}" } };
    try importTurn(&t, id, &.{ .turn_started, markerItem("{\"crashes\":1}"), try userItem(arena.allocator()), yielded, .{ .turn_interrupted = .crash } });
    const found = try interruptedOf(&t, id);
    try testing.expect(found.yielded);
    try testing.expectEqual(@as(u8, 1), found.crashes);
}

test "an old turn marker with no crash count reads as no crashes" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try importTurn(&t, "1786460757753-old-empty", &.{ .turn_started, markerItem("{}"), try userItem(a), .{ .turn_interrupted = .closed } });
    try testing.expectEqual(@as(u8, 0), (try interruptedOf(&t, "1786460757753-old-empty")).crashes);
    try importTurn(&t, "1786460757753-old-extends", &.{ .turn_started, markerItem(continued_extends_data), try userItem(a), .{ .turn_interrupted = .closed } });
    try testing.expectEqual(@as(u8, 0), (try interruptedOf(&t, "1786460757753-old-extends")).crashes);
}

fn yieldedTurn(t: *TestHome, a: Allocator) ![]u8 {
    var model = "m".*;
    const user: types.UserTurn = .{ .text = @constCast("work") };
    const s = try Session.create(testing.allocator, &t.store, "/w", .app, testSeed(&model));
    try s.appendProgress(user, .{ .tool_steps = try stepsUpTo(a, 1) }, .{});
    try testing.expect(try s.markYielded());
    const id = try testing.allocator.dupe(u8, s.id());
    errdefer testing.allocator.free(id);
    s.close();
    return id;
}

fn continuationMarker(t: *TestHome, a: Allocator, id: []const u8, base: *const types.ExecutionMemory, crashes: u8) ![]u8 {
    const user: types.UserTurn = .{ .text = @constCast("work") };
    const c = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .app);
    c.setContinuesYielded(base, crashes);
    try c.appendProgress(user, .{ .tool_steps = try stepsUpTo(a, 2) }, .{});
    try testing.expect(try c.markYielded());
    c.close();
    return lastItemData(t.store.manager, id, continued_type);
}

test "a continuation writes its crash count into its marker, in both formats" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const extends_id = try yieldedTurn(&t, a);
    defer testing.allocator.free(extends_id);
    const base: types.ExecutionMemory = .{ .tool_steps = try stepsUpTo(a, 1) };
    const extends_marker = try continuationMarker(&t, a, extends_id, &base, 2);
    defer testing.allocator.free(extends_marker);
    try testing.expectEqualStrings("{\"extends\":true,\"crashes\":2}", extends_marker);

    const copy_id = try yieldedTurn(&t, a);
    defer testing.allocator.free(copy_id);
    const empty: types.ExecutionMemory = .{};
    const copy_marker = try continuationMarker(&t, a, copy_id, &empty, 2);
    defer testing.allocator.free(copy_marker);
    try testing.expectEqualStrings("{\"crashes\":2}", copy_marker);
}

test "a continuation with no crashes writes its marker exactly as before" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const extends_id = try yieldedTurn(&t, a);
    defer testing.allocator.free(extends_id);
    const base: types.ExecutionMemory = .{ .tool_steps = try stepsUpTo(a, 1) };
    const extends_marker = try continuationMarker(&t, a, extends_id, &base, 0);
    defer testing.allocator.free(extends_marker);
    try testing.expectEqualStrings(continued_extends_data, extends_marker);

    const copy_id = try yieldedTurn(&t, a);
    defer testing.allocator.free(copy_id);
    const empty: types.ExecutionMemory = .{};
    const copy_marker = try continuationMarker(&t, a, copy_id, &empty, 0);
    defer testing.allocator.free(copy_marker);
    try testing.expectEqualStrings("{}", copy_marker);
}

test "a supersede copy of a continuation keeps its marker's crash count" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const user: types.UserTurn = .{ .text = @constCast("work") };
    const id = try yieldedTurn(&t, a);
    defer testing.allocator.free(id);

    const c = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .app);
    var restored = try c.restore(testing.allocator);
    defer restored.deinit(testing.allocator);
    c.setContinuesYielded(&restored.history[restored.history.len - 1].interrupted.execution, 2);
    try c.appendProgress(user, .{ .tool_steps = try stepsUpTo(a, 3) }, .{});
    var summary = "summary".*;
    try c.commitCompaction(.{ .summary = &summary, .removed_turn_count = 1, .compaction_count = 1 }, true, .{ .turns = 1, .tool_steps = 1 });
    try c.appendProgress(user, .{ .tool_steps = (try stepsUpTo(a, 3))[1..] }, .{});
    try testing.expect(c.supersedes > 0);
    c.close();

    const marker = try lastItemData(t.store.manager, id, continued_type);
    defer testing.allocator.free(marker);
    try testing.expectEqualStrings("{\"crashes\":2}", marker);
}

test "a finished continuation clears its crash count" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var model = "m".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .app, testSeed(&model));
    defer s.close();
    s.setContinuesYielded(&types.ExecutionMemory{}, 2);
    try s.appendProgress(.{ .text = @constCast("work") }, .{}, .{});
    try testing.expectEqual(@as(u8, 2), s.continued_crashes);
    try s.commitTurn(.{ .assistant = .{ .user = .{ .text = @constCast("work") }, .assistant = @constCast("done") } }, types.ConversationLanguage.default());
    try testing.expectEqual(@as(u8, 0), s.continued_crashes);
}

fn lastItemData(manager: *sm.Manager, id: []const u8, item_type: []const u8) ![]u8 {
    var page = try manager.read(testing.allocator, id, .start, .forward, 1000);
    defer page.deinit();
    var found: ?[]const u8 = null;
    for (page.entries) |entry| {
        const body = entry.body orelse continue;
        if (body == .item and std.mem.eql(u8, body.item.type, item_type)) found = body.item.data;
    }
    return testing.allocator.dupe(u8, found orelse return error.TestUnexpectedResult);
}

fn stepsUpTo(a: Allocator, count: usize) ![]types.ToolExecutionStep {
    const steps = try a.alloc(types.ToolExecutionStep, count);
    for (steps, 0..) |*step, index| {
        const id = try a.print("call_{d}", .{index + 1});
        const handle = try a.print("handle_{d}", .{index + 1});
        const calls = try a.dupe(types.ToolCall, &.{.{ .id = id, .name = "read_file", .arguments_json = "{}" }});
        const results = try a.dupe(types.PersistedToolResult, &.{.{
            .tool_call_id = id,
            .tool_name = @constCast("read_file"),
            .status = .success,
            .output = @constCast("output"),
            .output_handle = handle,
            .output_bytes = 6,
            .stored_output_bytes = 6,
        }});
        step.* = .{ .tool_calls = calls, .tool_results = results };
    }
    return steps;
}

fn writeThreeYields(t: *TestHome, a: Allocator) ![]u8 {
    var model = "m".*;
    const user: types.UserTurn = .{ .text = @constCast("work") };
    const s = try Session.create(testing.allocator, &t.store, "/w", .app, testSeed(&model));
    try s.appendProgress(user, .{ .tool_steps = try stepsUpTo(a, 1) }, .{});
    try testing.expect(try s.markYielded());
    const id = try testing.allocator.dupe(u8, s.id());
    errdefer testing.allocator.free(id);
    s.close();
    for (1..4) |continued| {
        const c = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .app);
        const base: types.ExecutionMemory = .{ .tool_steps = try stepsUpTo(a, continued) };
        c.setContinuesYielded(&base, 0);
        try c.appendProgress(user, .{ .tool_steps = try stepsUpTo(a, continued + 1) }, .{});
        try testing.expect(try c.markYielded());
        c.close();
    }
    return id;
}

test "a turn continued after three yields holds each tool call once in the log" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const id = try writeThreeYields(&t, arena.allocator());
    defer testing.allocator.free(id);
    try testing.expectEqual(@as(usize, 4), try countItems(t.store.manager, id, itemType(.tool_call).?));
    const marker = try lastItemData(t.store.manager, id, continued_type);
    defer testing.allocator.free(marker);
    try testing.expectEqualStrings(continued_extends_data, marker);
}

test "a continuation skips its base even when the yielded turn holds model-call records" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var model = "m".*;
    const user: types.UserTurn = .{ .text = @constCast("work") };
    var calls = [_]types.ModelCallRecord{.{ .at_ms = 1, .provider = "gateway", .model = "m" }};
    const s = try Session.create(testing.allocator, &t.store, "/w", .app, testSeed(&model));
    try s.appendProgress(user, .{ .tool_steps = try stepsUpTo(a, 1), .model_calls = &calls }, .{});
    try testing.expect(try s.markYielded());
    const id = try testing.allocator.dupe(u8, s.id());
    defer testing.allocator.free(id);
    s.close();

    const c = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .app);
    const base: types.ExecutionMemory = .{ .tool_steps = try stepsUpTo(a, 1), .model_calls = &calls };
    c.setContinuesYielded(&base, 0);
    try c.appendProgress(user, .{ .tool_steps = try stepsUpTo(a, 2) }, .{});
    try testing.expect(try c.markYielded());
    c.close();

    const marker = try lastItemData(t.store.manager, id, continued_type);
    defer testing.allocator.free(marker);
    try testing.expectEqualStrings(continued_extends_data, marker);
    try testing.expectEqual(@as(usize, 2), try countItems(t.store.manager, id, itemType(.tool_call).?));
}

test "a turn continued after yields replays as one turn with every step once" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const id = try writeThreeYields(&t, arena.allocator());
    defer testing.allocator.free(id);
    const r = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .app);
    defer r.close();
    var restored = try r.restore(testing.allocator);
    defer restored.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), restored.history.len);
    try testing.expect(restored.history[0].interrupted.yielded);
    const steps = restored.history[0].interrupted.execution.tool_steps;
    try testing.expectEqual(@as(usize, 4), steps.len);
    for (steps, 1..) |step, number| {
        const want = try testing.allocator.print("call_{d}", .{number});
        defer testing.allocator.free(want);
        try testing.expectEqualStrings(want, step.tool_calls[0].id);
    }
}

test "a continuation whose first write differs from its base writes a full copy" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var model = "m".*;
    const user: types.UserTurn = .{ .text = @constCast("work") };
    const s = try Session.create(testing.allocator, &t.store, "/w", .app, testSeed(&model));
    try s.appendProgress(user, .{ .tool_steps = try stepsUpTo(a, 1) }, .{});
    try testing.expect(try s.markYielded());
    const id = try testing.allocator.dupe(u8, s.id());
    defer testing.allocator.free(id);
    s.close();

    const base_steps = try stepsUpTo(a, 1);
    base_steps[0].tool_calls[0].id = "call_other";
    const base: types.ExecutionMemory = .{ .tool_steps = base_steps };
    const c = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .app);
    c.setContinuesYielded(&base, 0);
    try c.appendProgress(user, .{ .tool_steps = try stepsUpTo(a, 2) }, .{});
    try c.commitTurn(.{ .assistant = .{ .user = user, .assistant = @constCast("done"), .execution = .{ .tool_steps = try stepsUpTo(a, 2) } } }, types.ConversationLanguage.default());
    c.close();

    const marker = try lastItemData(t.store.manager, id, continued_type);
    defer testing.allocator.free(marker);
    try testing.expectEqualStrings("{}", marker);
    try testing.expectEqual(@as(usize, 3), try countItems(t.store.manager, id, itemType(.tool_call).?));
    const r = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .app);
    defer r.close();
    var restored = try r.restore(testing.allocator);
    defer restored.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), restored.history.len);
    try testing.expectEqual(@as(usize, 2), restored.history[0].assistant.execution.tool_steps.len);
}

test "an old-format continuation, marked without extends, replays as one turn" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var model = "m".*;
    const user: types.UserTurn = .{ .text = @constCast("work") };
    const s = try Session.create(testing.allocator, &t.store, "/w", .app, testSeed(&model));
    try s.appendProgress(user, .{ .tool_steps = try stepsUpTo(a, 1) }, .{});
    try testing.expect(try s.markYielded());
    const id = try testing.allocator.dupe(u8, s.id());
    defer testing.allocator.free(id);
    s.close();

    const c = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .app);
    c.setContinuesYielded(&types.ExecutionMemory{}, 0);
    try c.appendProgress(user, .{ .tool_steps = try stepsUpTo(a, 2) }, .{});
    try c.commitTurn(.{ .assistant = .{ .user = user, .assistant = @constCast("done"), .execution = .{ .tool_steps = try stepsUpTo(a, 2) } } }, types.ConversationLanguage.default());
    c.close();

    const r = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .app);
    defer r.close();
    var restored = try r.restore(testing.allocator);
    defer restored.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), restored.history.len);
    try testing.expectEqual(@as(usize, 2), restored.history[0].assistant.execution.tool_steps.len);
}

fn historyJson(a: Allocator, history: []types.HistoryTurn) ![]u8 {
    for (history) |*turn| switch (turn.*) {
        .assistant => |*entry| entry.user.sent_at_ms = 0,
        .interrupted => |*entry| entry.user.sent_at_ms = 0,
        .compacted_summary => {},
    };
    return std.json.Stringify.valueAlloc(a, history, .{});
}

fn replayedJson(t: *TestHome, a: Allocator, id: []const u8) ![]u8 {
    const r = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .app);
    defer r.close();
    var restored = try r.restore(testing.allocator);
    defer restored.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), restored.history.len);
    return historyJson(a, restored.history);
}

fn writeNotesScenario(t: *TestHome, a: Allocator, copy: bool) ![]u8 {
    var model = "m".*;
    const user: types.UserTurn = .{ .text = @constCast("work") };
    const first: types.ExecutionMemory = .{
        .tool_steps = try stepsUpTo(a, 2),
        .steering = try a.dupe(types.PersistedSteering, &.{.{ .text = @constCast("steer a"), .after_tool_step_count = 1 }}),
        .context_notes = try a.dupe(types.PersistedContextNote, &.{.{ .text = @constCast("note a"), .after_tool_step_count = 2 }}),
    };
    const second: types.ExecutionMemory = .{
        .tool_steps = try stepsUpTo(a, 4),
        .steering = try a.dupe(types.PersistedSteering, &.{
            .{ .text = @constCast("steer a"), .after_tool_step_count = 1 },
            .{ .text = @constCast("steer b"), .after_tool_step_count = 3 },
        }),
        .context_notes = try a.dupe(types.PersistedContextNote, &.{
            .{ .text = @constCast("note a"), .after_tool_step_count = 2 },
            .{ .text = @constCast("note b"), .after_tool_step_count = 4 },
        }),
    };
    const empty: types.ExecutionMemory = .{};
    const s = try Session.create(testing.allocator, &t.store, "/w", .app, testSeed(&model));
    try s.appendProgress(user, first, .{});
    try testing.expect(try s.markYielded());
    const id = try testing.allocator.dupe(u8, s.id());
    errdefer testing.allocator.free(id);
    s.close();

    const c = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .app);
    c.setContinuesYielded(if (copy) &empty else &first, 0);
    try c.appendProgress(user, second, .{});
    try testing.expect(try c.markYielded());
    c.close();

    const d = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .app);
    d.setContinuesYielded(if (copy) &empty else &second, 0);
    try d.commitTurn(.{ .assistant = .{ .user = user, .assistant = @constCast("done"), .execution = second } }, types.ConversationLanguage.default());
    d.close();
    return id;
}

test "a continued turn replays exactly as its full copy did" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const extended = try writeNotesScenario(&t, a, false);
    defer testing.allocator.free(extended);
    const copied = try writeNotesScenario(&t, a, true);
    defer testing.allocator.free(copied);

    const marker = try lastItemData(t.store.manager, extended, continued_type);
    defer testing.allocator.free(marker);
    try testing.expectEqualStrings(continued_extends_data, marker);
    try testing.expectEqualStrings(try replayedJson(&t, a, copied), try replayedJson(&t, a, extended));
}

test "a yielded newest turn comes back whole on resume" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var model = "m".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .app, testSeed(&model));
    try s.appendProgress(.{ .text = @constCast("work") }, .{}, .{});
    try testing.expect(try s.markYielded());
    const id = try testing.allocator.dupe(u8, s.id());
    defer testing.allocator.free(id);
    s.close();

    const r = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .app);
    defer r.close();
    var restored = try r.restore(testing.allocator);
    defer restored.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), restored.history.len);
    try testing.expectEqualStrings("work", restored.history[0].interrupted.user.text);
    try testing.expect(restored.history[0].interrupted.yielded);
}

test "a recovery status saved after the yield marker leaves the turn yielded" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var model = "m".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .app, testSeed(&model));
    try s.appendProgress(.{ .text = @constCast("work") }, .{}, .{});
    try testing.expect(try s.markYielded());
    try s.saveModelRecovery(.{ .kind = .failed, .attempt = 1, .failure = .rate_limited });
    const id = try testing.allocator.dupe(u8, s.id());
    defer testing.allocator.free(id);
    s.close();

    const r = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .app);
    defer r.close();
    const found = (try r.interruptedRequest()) orelse return error.TestExpectedInterruptedRequest;
    try testing.expect(found.yielded);
    var restored = try r.restore(testing.allocator);
    defer restored.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), restored.history.len);
    try testing.expect(restored.history[0].interrupted.yielded);
}

test "the turn that continues a yielded one takes its place on resume" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var model = "m".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .app, testSeed(&model));
    try s.appendProgress(.{ .text = @constCast("work") }, .{}, .{});
    try testing.expect(try s.markYielded());
    const id = try testing.allocator.dupe(u8, s.id());
    defer testing.allocator.free(id);
    s.close();

    const c = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .app);
    c.setContinuesYielded(&types.ExecutionMemory{}, 0);
    try c.appendProgress(.{ .text = @constCast("work") }, .{}, .{});
    try c.commitTurn(.{ .assistant = .{ .user = .{ .text = @constCast("work") }, .assistant = @constCast("done") } }, types.ConversationLanguage.default());
    c.close();

    const r = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .app);
    defer r.close();
    var restored = try r.restore(testing.allocator);
    defer restored.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), restored.history.len);
    try testing.expectEqualStrings("work", restored.history[0].assistant.user.text);
}

test "a continuing turn's start capture does not bring the yielded turn back (D98)" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var model = "m".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .app, testSeed(&model));
    try s.appendProgress(.{ .text = @constCast("work") }, .{}, .{});
    try testing.expect(try s.markYielded());
    const id = try testing.allocator.dupe(u8, s.id());
    defer testing.allocator.free(id);
    s.close();

    const c = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .app);
    c.setContinuesYielded(&types.ExecutionMemory{}, 0);
    try testing.expect(!try saveCapture(c, capture_start_a, .start));
    try c.appendProgress(.{ .text = @constCast("work") }, .{}, .{});
    try commitCaptured(c, .{ .assistant = .{ .user = .{ .text = @constCast("work") }, .assistant = @constCast("done") } }, types.ConversationLanguage.default());
    c.close();

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const newest = newestTurn(try turnLines(arena.allocator(), t.store.manager, id));
    try expectLines(&.{ "turn_started", "item turn_continued", "capture " ++ capture_start_a }, newest[0..@min(3, newest.len)]);

    const r = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .app);
    defer r.close();
    var restored = try r.restore(testing.allocator);
    defer restored.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), restored.history.len);
    try testing.expectEqualStrings("work", restored.history[0].assistant.user.text);
}

test "a yielded turn stays when the next turn is another prompt" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var model = "m".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .app, testSeed(&model));
    try s.appendProgress(.{ .text = @constCast("work") }, .{}, .{});
    try testing.expect(try s.markYielded());
    const id = try testing.allocator.dupe(u8, s.id());
    defer testing.allocator.free(id);
    s.close();

    const c = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .app);
    c.setContinuesYielded(&types.ExecutionMemory{}, 0);
    try c.commitTurn(.{ .assistant = .{ .user = .{ .text = @constCast("other") }, .assistant = @constCast("done") } }, types.ConversationLanguage.default());
    c.close();

    const r = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .app);
    defer r.close();
    var restored = try r.restore(testing.allocator);
    defer restored.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 2), restored.history.len);
    try testing.expectEqualStrings("work", restored.history[0].interrupted.user.text);
    try testing.expect(restored.history[0].interrupted.yielded);
    try testing.expectEqualStrings("other", restored.history[1].assistant.user.text);
}

test "a closed turn without the yield marker does not come back as yielded" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var model = "m".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .app, testSeed(&model));
    try s.appendProgress(.{ .text = @constCast("work") }, .{}, .{});
    const id = try testing.allocator.dupe(u8, s.id());
    defer testing.allocator.free(id);
    s.close();

    const r = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .app);
    defer r.close();
    var restored = try r.restore(testing.allocator);
    defer restored.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), restored.history.len);
    try testing.expect(restored.history[0].interrupted.stopped_by_exit);
    try testing.expect(!restored.history[0].interrupted.yielded);
}

test "the turn that continues a closed one takes its place on resume" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var model = "m".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .app, testSeed(&model));
    try s.appendProgress(.{ .text = @constCast("work") }, .{}, .{});
    const id = try testing.allocator.dupe(u8, s.id());
    defer testing.allocator.free(id);
    s.close();

    const c = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .app);
    var restored = try c.restore(testing.allocator);
    defer restored.deinit(testing.allocator);
    c.setContinuesYielded(&restored.history[restored.history.len - 1].interrupted.execution, 0);
    try c.appendProgress(.{ .text = @constCast("work") }, .{}, .{});
    try c.commitTurn(.{ .assistant = .{ .user = .{ .text = @constCast("work") }, .assistant = @constCast("done") } }, types.ConversationLanguage.default());
    c.close();

    const r = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .app);
    defer r.close();
    var final = try r.restore(testing.allocator);
    defer final.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), final.history.len);
    try testing.expectEqualStrings("work", final.history[0].assistant.user.text);
}

test "the turn that continues a crashed one, with a call left running, keeps that call answered once" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const user_piece = try encodePiece(a, .{ .user = .{ .text = "build it" } });
    const running_call = try encodePiece(a, .{ .tool_call = .{ .call_id = "call_1", .tool_name = "bash", .arguments_json = "{}" } });
    const id = "1786460757753-crash";
    const imported = try t.store.manager.openImport(.{ .id = id, .workspace = "/w", .host = .ask, .created_ms = 1000 });
    _ = try imported.appendAt(&.{
        .turn_started,
        .{ .item = .{ .type = "user", .data = user_piece } },
        .{ .item = .{ .type = running_type, .data = running_call } },
        .{ .turn_interrupted = .crash },
    }, 2000);
    try imported.publishImport();
    imported.release();

    const c = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .ask);
    var restored = try c.restore(testing.allocator);
    defer restored.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), restored.history.len);
    const crashed = restored.history[0].interrupted;
    try testing.expectEqual(@as(usize, 1), crashed.execution.tool_steps.len);
    try testing.expectEqualStrings(unfinished_tool_output, crashed.execution.tool_steps[0].tool_results[0].output);

    var new_call = [_]types.ToolCall{.{ .id = "call_2", .name = "read_file", .arguments_json = "{}" }};
    var new_results = [_]types.PersistedToolResult{.{
        .tool_call_id = @constCast("call_2"),
        .tool_name = @constCast("read_file"),
        .status = .success,
        .output = @constCast("read"),
        .output_bytes = 4,
        .stored_output_bytes = 4,
    }};
    var steps = [_]types.ToolExecutionStep{
        crashed.execution.tool_steps[0],
        .{ .tool_calls = &new_call, .tool_results = &new_results },
    };
    const execution: types.ExecutionMemory = .{ .tool_steps = &steps };
    c.setContinuesYielded(&crashed.execution, 0);
    try c.appendProgress(.{ .text = @constCast("build it") }, execution, .{});
    var turn: types.HistoryTurn = .{ .assistant = .{ .user = .{ .text = @constCast("build it") }, .assistant = @constCast("done"), .execution = execution } };
    try c.prepareTurn(&turn);
    defer if (new_results[0].output_handle) |handle| testing.allocator.free(handle);
    defer if (new_results[0].preview) |preview| testing.allocator.free(preview);
    try c.commitTurn(turn, types.ConversationLanguage.default());
    c.close();

    const r = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .ask);
    defer r.close();
    var final = try r.restore(testing.allocator);
    defer final.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), final.history.len);
    const answered = final.history[0].assistant.execution.tool_steps;
    try testing.expectEqual(@as(usize, 2), answered.len);
    try testing.expectEqualStrings("call_1", answered[0].tool_calls[0].id);
    try testing.expectEqualStrings(unfinished_tool_output, answered[0].tool_results[0].output);
    try testing.expectEqualStrings("call_2", answered[1].tool_calls[0].id);
}

test "a superseded continuation leaves its stopped turn for a resume and for a new continuation" {
    for ([_][]const u8{ "{}", continued_extends_data }) |marker| {
        var t: TestHome = undefined;
        try t.init();
        defer t.deinit();
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const user_piece = try encodePiece(a, .{ .user = .{ .text = "build it" } });
        const id = "1786460757753-superseded";
        const imported = try t.store.manager.openImport(.{ .id = id, .workspace = "/w", .host = .ask, .created_ms = 1000 });
        _ = try imported.appendAt(&.{
            .turn_started,
            .{ .item = .{ .type = "user", .data = user_piece } },
            .{ .turn_interrupted = .crash },
            .turn_started,
            .{ .item = .{ .type = continued_type, .data = marker } },
            .{ .item = .{ .type = "user", .data = user_piece } },
            .{ .item = .{ .type = superseded_type, .data = "{}" } },
            .{ .turn_interrupted = .failed },
        }, 2000);
        try imported.publishImport();
        imported.release();

        const r = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .ask);
        defer r.close();
        var restored = try r.restore(testing.allocator);
        defer restored.deinit(testing.allocator);
        try testing.expectEqual(@as(usize, 1), restored.history.len);
        try testing.expectEqualStrings("build it", restored.history[0].interrupted.user.text);
        try testing.expect(restored.history[0].interrupted.stopped_by_exit);
        try testing.expect((try r.interruptedRequest()) != null);
    }
}

test "a continuation that fails leaves the stopped turn for a retry, the next prompt, and a resume" {
    for ([_]usize{ 0, 1 }) |steps| {
        var t: TestHome = undefined;
        try t.init();
        defer t.deinit();
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var model = "m".*;
        const user: types.UserTurn = .{ .text = @constCast("work") };
        const s = try Session.create(testing.allocator, &t.store, "/w", .app, testSeed(&model));
        try s.appendProgress(user, .{ .tool_steps = try stepsUpTo(a, steps) }, .{});
        const id = try testing.allocator.dupe(u8, s.id());
        defer testing.allocator.free(id);
        s.close();

        const c = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .app);
        var restored = try c.restore(testing.allocator);
        defer restored.deinit(testing.allocator);
        const stopped = try types.dupeHistoryTurn(testing.allocator, restored.history[0]);
        c.setContinuesYielded(&restored.history[0].interrupted.execution, 0);
        try c.beginTurn();
        try c.appendProgress(user, .{ .tool_steps = try stepsUpTo(a, steps + 1) }, .{});
        defer types.freeHistoryTurn(testing.allocator, stopped);
        c.endFailedContinuation();
        try testing.expectEqual(@as(usize, 1), try countItems(t.store.manager, id, superseded_type));
        try testing.expectEqual(@as(usize, 1), c.turn_numbers.items.len);
        try testing.expect((try c.interruptedRequest()) != null);
        try c.commitTurn(.{ .assistant = .{ .user = user, .assistant = @constCast("again") } }, types.ConversationLanguage.default());
        c.close();
        try testing.expectEqual(@as(usize, 1), try countItems(t.store.manager, id, continued_type));

        const r = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .app);
        defer r.close();
        var final = try r.restore(testing.allocator);
        defer final.deinit(testing.allocator);
        try testing.expectEqual(@as(usize, 2), final.history.len);
        try testing.expectEqualStrings("work", final.history[0].interrupted.user.text);
        try testing.expectEqual(steps, final.history[0].interrupted.execution.tool_steps.len);
        try testing.expectEqualStrings("again", final.history[1].assistant.assistant);
    }
}

test "a continuation that compacts and then fails leaves its stopped turn whole, live and on resume" {
    const Case = enum { kept_history, cut_chain, cut_copy };
    for ([_]Case{ .kept_history, .cut_chain, .cut_copy }) |case| {
        var t: TestHome = undefined;
        try t.init();
        defer t.deinit();
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var model = "m".*;
        var summary = "summary".*;
        const user: types.UserTurn = .{ .text = @constCast("work") };
        const steps: usize = if (case == .cut_copy) 0 else 2;
        const s = try Session.create(testing.allocator, &t.store, "/w", .app, testSeed(&model));
        try commitPlainTurn(s, "first");
        try s.appendProgress(user, .{ .tool_steps = try stepsUpTo(a, steps) }, .{});
        const id = try testing.allocator.dupe(u8, s.id());
        defer testing.allocator.free(id);
        s.close();

        const c = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .app);
        var restored = try c.restore(testing.allocator);
        defer restored.deinit(testing.allocator);
        var stopped = [_]types.HistoryTurn{restored.history[1]};
        c.setContinuesYielded(&restored.history[1].interrupted.execution, 0);
        try c.beginTurn();
        var notice = [_]types.PersistedSteering{.{ .text = @constCast("notice"), .after_tool_step_count = steps }};
        try c.appendProgress(user, .{ .tool_steps = try stepsUpTo(a, steps + 1), .steering = &notice }, .{});
        const cut: types.ContextHistoryCut = switch (case) {
            .kept_history => .{ .turns = 0 },
            .cut_chain => .{ .turns = 1, .tool_steps = 1, .steering = 1 },
            .cut_copy => .{ .turns = 1, .tool_steps = 1 },
        };
        try c.commitCompaction(.{ .summary = &summary, .removed_turn_count = 1, .compaction_count = 1 }, true, cut);
        c.endFailedContinuation();
        const kept: usize = if (case == .kept_history) 3 else 2;
        try testing.expectEqual(kept, c.turn_numbers.items.len);
        try testing.expectEqual(@as(usize, 0), c.trim.tool_steps + c.trim.steering);
        const stopped_json = try historyJson(a, &stopped);
        c.close();

        const c2 = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .app);
        var reread = try c2.restore(testing.allocator);
        defer reread.deinit(testing.allocator);
        try testing.expect(reread.history[0] == .compacted_summary);
        try testing.expectEqual(kept, reread.history.len);
        try testing.expectEqualStrings(try historyJson(a, reread.history[kept - 1 .. kept]), stopped_json);
        c2.setContinuesYielded(&reread.history[kept - 1].interrupted.execution, 0);
        try c2.beginTurn();
        var second_notice = [_]types.PersistedSteering{.{ .text = @constCast("notice"), .after_tool_step_count = steps }};
        const chain: types.ExecutionMemory = .{ .tool_steps = try stepsUpTo(a, steps + 1), .steering = &second_notice };
        try c2.appendProgress(user, chain, .{});
        try c2.commitTurn(.{ .assistant = .{ .user = user, .assistant = @constCast("done"), .execution = chain } }, types.ConversationLanguage.default());
        c2.close();

        const r = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .app);
        defer r.close();
        var final = try r.restore(testing.allocator);
        defer final.deinit(testing.allocator);
        try testing.expect(final.history[0] == .compacted_summary);
        try testing.expectEqual(kept, final.history.len);
        const done = final.history[kept - 1].assistant;
        try testing.expectEqualStrings("work", done.user.text);
        try testing.expectEqual(steps + 1, done.execution.tool_steps.len);
        try testing.expectEqual(@as(usize, 1), done.execution.steering.len);
    }
}

test "a continuation that compacts inside and commits reads back as one turn after the summary" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var model = "m".*;
    var summary = "summary".*;
    const user: types.UserTurn = .{ .text = @constCast("work") };
    const s = try Session.create(testing.allocator, &t.store, "/w", .app, testSeed(&model));
    try commitPlainTurn(s, "first");
    try s.appendProgress(user, .{ .tool_steps = try stepsUpTo(a, 1) }, .{});
    const id = try testing.allocator.dupe(u8, s.id());
    defer testing.allocator.free(id);
    s.close();

    const c = try resumeContinuingStopped(&t, id);
    try c.appendProgress(user, .{ .tool_steps = try stepsUpTo(a, 2) }, .{});
    try c.commitCompaction(.{ .summary = &summary, .removed_turn_count = 1, .compaction_count = 1 }, true, .{ .turns = 1, .tool_steps = 1 });
    try c.commitTurn(.{ .assistant = .{ .user = user, .assistant = @constCast("done"), .execution = .{ .tool_steps = try stepsUpTo(a, 3) } } }, types.ConversationLanguage.default());
    c.close();

    const detail = try detailHistory(.{ .store = &t.store, .id = id }, testing.allocator);
    defer types.freeHistoryTurnSlice(testing.allocator, detail);
    try testing.expectEqual(@as(usize, 3), detail.len);
    try testing.expectEqualStrings("first", detail[0].assistant.user.text);
    try testing.expect(detail[1] == .compacted_summary);
    try testing.expectEqualStrings("work", detail[2].assistant.user.text);
    try testing.expectEqual(@as(usize, 3), detail[2].assistant.execution.tool_steps.len);
}

test "a closed turn stays when the next turn is another prompt" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var model = "m".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .app, testSeed(&model));
    try s.appendProgress(.{ .text = @constCast("work") }, .{}, .{});
    const id = try testing.allocator.dupe(u8, s.id());
    defer testing.allocator.free(id);
    s.close();

    const c = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .app);
    c.setContinuesYielded(&types.ExecutionMemory{}, 0);
    try c.commitTurn(.{ .assistant = .{ .user = .{ .text = @constCast("other") }, .assistant = @constCast("done") } }, types.ConversationLanguage.default());
    c.close();

    const r = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .app);
    defer r.close();
    var restored = try r.restore(testing.allocator);
    defer restored.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 2), restored.history.len);
    try testing.expectEqualStrings("work", restored.history[0].interrupted.user.text);
    try testing.expect(restored.history[0].interrupted.stopped_by_exit);
    try testing.expect(!restored.history[0].interrupted.yielded);
    try testing.expectEqualStrings("other", restored.history[1].assistant.user.text);
}

test "a closed turn continued twice replays as one turn" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var model = "m".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .app, testSeed(&model));
    try s.appendProgress(.{ .text = @constCast("work") }, .{}, .{});
    const id = try testing.allocator.dupe(u8, s.id());
    defer testing.allocator.free(id);
    s.close();

    const first = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .app);
    var first_restored = try first.restore(testing.allocator);
    defer first_restored.deinit(testing.allocator);
    first.setContinuesYielded(&first_restored.history[0].interrupted.execution, 0);
    try first.appendProgress(.{ .text = @constCast("work") }, .{}, .{});
    first.close();

    const second = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .app);
    var second_restored = try second.restore(testing.allocator);
    defer second_restored.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), second_restored.history.len);
    second.setContinuesYielded(&second_restored.history[0].interrupted.execution, 0);
    try second.appendProgress(.{ .text = @constCast("work") }, .{}, .{});
    try second.commitTurn(.{ .assistant = .{ .user = .{ .text = @constCast("work") }, .assistant = @constCast("done") } }, types.ConversationLanguage.default());
    second.close();

    const r = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .app);
    defer r.close();
    var final = try r.restore(testing.allocator);
    defer final.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), final.history.len);
    try testing.expectEqualStrings("work", final.history[0].assistant.user.text);
}

test "a cut inside a closed turn, then a continuation, restores the turn from the cut" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var model = "m".*;
    const user: types.UserTurn = .{ .text = @constCast("work") };
    var summary = "summary".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .app, testSeed(&model));
    try commitPlainTurn(s, "first");
    try s.appendProgress(user, .{ .tool_steps = try stepsUpTo(a, 2) }, .{});
    try s.commitCompaction(.{ .summary = &summary, .removed_turn_count = 1, .compaction_count = 1 }, true, .{ .turns = 1, .tool_steps = 1 });
    const id = try testing.allocator.dupe(u8, s.id());
    defer testing.allocator.free(id);
    s.close();

    const c = try resumeContinuingStopped(&t, id);
    try c.commitTurn(.{ .assistant = .{ .user = user, .assistant = @constCast("done"), .execution = .{ .tool_steps = (try stepsUpTo(a, 3))[1..] } } }, types.ConversationLanguage.default());
    c.close();
    try expectExtendsMarker(&t, id);

    const reference_id = try writeCutReference(&t, a, user);
    defer testing.allocator.free(reference_id);
    try testing.expectEqualStrings(try restoredJson(&t, a, reference_id), try restoredJson(&t, a, id));
}

fn commitPlainTurn(s: *Session, text: []const u8) !void {
    try s.commitTurn(.{ .assistant = .{ .user = .{ .text = @constCast(text) }, .assistant = @constCast("done") } }, types.ConversationLanguage.default());
}

fn resumeContinuing(t: *TestHome, id: []const u8) !*Session {
    const c = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .app);
    errdefer c.close();
    var restored = try c.restore(testing.allocator);
    defer restored.deinit(testing.allocator);
    const yielded = restored.history[restored.history.len - 1].interrupted;
    try testing.expect(yielded.yielded);
    c.setContinuesYielded(&yielded.execution, 0);
    return c;
}

fn resumeContinuingStopped(t: *TestHome, id: []const u8) !*Session {
    const c = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .app);
    errdefer c.close();
    var restored = try c.restore(testing.allocator);
    defer restored.deinit(testing.allocator);
    const stopped = restored.history[restored.history.len - 1].interrupted;
    try testing.expect(stopped.stopped_by_exit and !stopped.yielded);
    c.setContinuesYielded(&stopped.execution, 0);
    return c;
}

fn restoredJson(t: *TestHome, a: Allocator, id: []const u8) ![]u8 {
    const r = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .app);
    defer r.close();
    var restored = try r.restore(testing.allocator);
    defer restored.deinit(testing.allocator);
    return historyJson(a, restored.history);
}

test "a continued turn keeps the continuation work id when merged with its yielded turn" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var model = "m".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .app, testSeed(&model));
    const old_user: types.UserTurn = .{ .text = @constCast("work"), .work_id = @constCast("work-old") };
    try s.appendProgress(old_user, .{ .tool_steps = try stepsUpTo(a, 1) }, .{});
    try testing.expect(try s.markYielded());
    const id = try closeForId(s);
    defer testing.allocator.free(id);

    const c = try resumeContinuing(&t, id);
    defer c.close();
    const new_user: types.UserTurn = .{ .text = @constCast("work"), .work_id = @constCast("work-new") };
    try c.commitTurn(.{ .assistant = .{
        .user = new_user,
        .assistant = @constCast("SOLO_DONE"),
        .execution = .{ .tool_steps = try stepsUpTo(a, 2) },
    } }, types.ConversationLanguage.default());
    try expectExtendsMarker(&t, id);

    const history = try t.store.childHistory(testing.allocator, id);
    defer types.freeHistoryTurnSlice(testing.allocator, history);
    try testing.expectEqual(@as(usize, 1), history.len);
    try testing.expectEqualStrings("work-new", history[0].assistant.user.work_id.?);
    try testing.expectEqualStrings("SOLO_DONE", history[0].assistant.assistant);
}

fn expectExtendsMarker(t: *TestHome, id: []const u8) !void {
    const marker = try lastItemData(t.store.manager, id, continued_type);
    defer testing.allocator.free(marker);
    try testing.expectEqualStrings(continued_extends_data, marker);
}

fn writeCutReference(t: *TestHome, a: Allocator, user: types.UserTurn) ![]u8 {
    var model = "m".*;
    var summary = "summary".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .app, testSeed(&model));
    try commitPlainTurn(s, "first");
    try s.appendProgress(user, .{ .tool_steps = try stepsUpTo(a, 2) }, .{});
    try s.commitCompaction(.{ .summary = &summary, .removed_turn_count = 1, .compaction_count = 1 }, true, .{ .turns = 1, .tool_steps = 1 });
    try s.commitTurn(.{ .assistant = .{ .user = user, .assistant = @constCast("done"), .execution = .{ .tool_steps = try stepsUpTo(a, 3) } } }, types.ConversationLanguage.default());
    const id = try testing.allocator.dupe(u8, s.id());
    s.close();
    return id;
}

test "a cut that keeps a twice-continued turn whole restores every step" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var model = "m".*;
    const user: types.UserTurn = .{ .text = @constCast("work") };
    var summary = "summary".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .app, testSeed(&model));
    try commitPlainTurn(s, "first");
    try s.appendProgress(user, .{ .tool_steps = try stepsUpTo(a, 1) }, .{});
    try testing.expect(try s.markYielded());
    const id = try testing.allocator.dupe(u8, s.id());
    defer testing.allocator.free(id);
    s.close();

    const second = try resumeContinuing(&t, id);
    try second.appendProgress(user, .{ .tool_steps = try stepsUpTo(a, 2) }, .{});
    try testing.expect(try second.markYielded());
    second.close();

    const third = try resumeContinuing(&t, id);
    try third.commitTurn(.{ .assistant = .{ .user = user, .assistant = @constCast("done"), .execution = .{ .tool_steps = try stepsUpTo(a, 3) } } }, types.ConversationLanguage.default());
    try third.commitCompaction(.{ .summary = &summary, .removed_turn_count = 1, .compaction_count = 1 }, false, .{ .turns = 1 });
    third.close();
    try expectExtendsMarker(&t, id);

    const reference = try Session.create(testing.allocator, &t.store, "/w", .app, testSeed(&model));
    try commitPlainTurn(reference, "first");
    try reference.commitTurn(.{ .assistant = .{ .user = user, .assistant = @constCast("done"), .execution = .{ .tool_steps = try stepsUpTo(a, 3) } } }, types.ConversationLanguage.default());
    try reference.commitCompaction(.{ .summary = &summary, .removed_turn_count = 1, .compaction_count = 1 }, false, .{ .turns = 1 });
    const reference_id = try testing.allocator.dupe(u8, reference.id());
    defer testing.allocator.free(reference_id);
    reference.close();
    try testing.expectEqualStrings(try restoredJson(&t, a, reference_id), try restoredJson(&t, a, id));
}

test "a cut inside a continuation restores the turn from the cut" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var model = "m".*;
    const user: types.UserTurn = .{ .text = @constCast("work") };
    var summary = "summary".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .app, testSeed(&model));
    try commitPlainTurn(s, "first");
    try s.appendProgress(user, .{ .tool_steps = try stepsUpTo(a, 1) }, .{});
    try testing.expect(try s.markYielded());
    const id = try testing.allocator.dupe(u8, s.id());
    defer testing.allocator.free(id);
    s.close();

    const c = try resumeContinuing(&t, id);
    try c.appendProgress(user, .{ .tool_steps = try stepsUpTo(a, 2) }, .{});
    try c.commitCompaction(.{ .summary = &summary, .removed_turn_count = 1, .compaction_count = 1 }, true, .{ .turns = 1, .tool_steps = 1 });
    try c.commitTurn(.{ .assistant = .{ .user = user, .assistant = @constCast("done"), .execution = .{ .tool_steps = try stepsUpTo(a, 3) } } }, types.ConversationLanguage.default());
    c.close();
    try expectExtendsMarker(&t, id);

    const reference_id = try writeCutReference(&t, a, user);
    defer testing.allocator.free(reference_id);
    try testing.expectEqualStrings(try restoredJson(&t, a, reference_id), try restoredJson(&t, a, id));
}

test "a cut inside the yielded turn, then a continuation, restores the turn from the cut" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var model = "m".*;
    const user: types.UserTurn = .{ .text = @constCast("work") };
    var summary = "summary".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .app, testSeed(&model));
    try commitPlainTurn(s, "first");
    try s.appendProgress(user, .{ .tool_steps = try stepsUpTo(a, 2) }, .{});
    try s.commitCompaction(.{ .summary = &summary, .removed_turn_count = 1, .compaction_count = 1 }, true, .{ .turns = 1, .tool_steps = 1 });
    try testing.expect(try s.markYielded());
    const id = try testing.allocator.dupe(u8, s.id());
    defer testing.allocator.free(id);
    s.close();

    const c = try resumeContinuing(&t, id);
    try c.commitTurn(.{ .assistant = .{ .user = user, .assistant = @constCast("done"), .execution = .{ .tool_steps = (try stepsUpTo(a, 3))[1..] } } }, types.ConversationLanguage.default());
    c.close();
    try expectExtendsMarker(&t, id);

    const reference_id = try writeCutReference(&t, a, user);
    defer testing.allocator.free(reference_id);
    try testing.expectEqualStrings(try restoredJson(&t, a, reference_id), try restoredJson(&t, a, id));
}

test "a restored summary counts the turns its compaction kept, not the turns written after it" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var model = "m".*;
    var summary = "summary".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .app, testSeed(&model));
    try commitPlainTurn(s, "first");
    try commitPlainTurn(s, "second");
    try commitPlainTurn(s, "third");
    try s.commitCompaction(.{ .summary = &summary, .removed_turn_count = 1, .compaction_count = 1 }, false, .{ .turns = 1 });
    try commitPlainTurn(s, "after the summary");
    const id = try testing.allocator.dupe(u8, s.id());
    defer testing.allocator.free(id);
    s.close();

    const r = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .app);
    var restored = try r.restore(testing.allocator);
    defer restored.deinit(testing.allocator);
    r.close();
    try testing.expectEqual(@as(usize, 4), restored.history.len);
    try testing.expectEqual(@as(usize, 2), restored.history[0].compacted_summary.kept_turns);

    const all = try Session.create(testing.allocator, &t.store, "/w", .app, testSeed(&model));
    try commitPlainTurn(all, "first");
    try all.commitCompaction(.{ .summary = &summary, .removed_turn_count = 1, .compaction_count = 1 }, false, .{ .turns = 1 });
    try commitPlainTurn(all, "after the summary");
    const all_id = try testing.allocator.dupe(u8, all.id());
    defer testing.allocator.free(all_id);
    all.close();
    const r_all = try Session.resumeSession(testing.allocator, &t.store, .{ .id = all_id }, "/w", .app);
    var restored_all = try r_all.restore(testing.allocator);
    defer restored_all.deinit(testing.allocator);
    r_all.close();
    try testing.expectEqual(@as(usize, 2), restored_all.history.len);
    try testing.expectEqual(@as(usize, 0), restored_all.history[0].compacted_summary.kept_turns);
}

fn restoredKeptTurns(t: *TestHome, id: []const u8) !struct { kept: usize, after: usize } {
    const r = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .app);
    defer r.close();
    var restored = try r.restore(testing.allocator);
    defer restored.deinit(testing.allocator);
    return .{ .kept = restored.history[0].compacted_summary.kept_turns, .after = restored.history.len - 1 };
}

test "a turn a compaction cut inside counts as kept when it kept steps from before the summary, however it ends" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var model = "m".*;
    var summary = "summary".*;
    const user: types.UserTurn = .{ .text = @constCast("work") };
    const Ending = enum { completed, failed, cancelled };

    for ([_]Ending{ .completed, .failed, .cancelled }) |ending| {
        const s = try Session.create(testing.allocator, &t.store, "/w", .app, testSeed(&model));
        try commitPlainTurn(s, "first");
        try s.appendProgress(user, .{ .tool_steps = try stepsUpTo(a, 2) }, .{});
        try s.commitCompaction(.{ .summary = &summary, .removed_turn_count = 1, .compaction_count = 1 }, true, .{ .turns = 1, .tool_steps = 1 });
        switch (ending) {
            .completed => try s.commitTurn(.{ .assistant = .{ .user = user, .assistant = @constCast("done"), .execution = .{ .tool_steps = try stepsUpTo(a, 3) } } }, types.ConversationLanguage.default()),
            .failed, .cancelled => try s.commitTurn(.{ .interrupted = .{
                .user = user,
                .execution = .{ .tool_steps = try stepsUpTo(a, 3) },
                .terminal_reason = if (ending == .failed) .failed else .cancelled,
            } }, types.ConversationLanguage.default()),
        }
        try commitPlainTurn(s, "after the summary");
        const id = try testing.allocator.dupe(u8, s.id());
        defer testing.allocator.free(id);
        s.close();
        const counted = try restoredKeptTurns(&t, id);
        try testing.expectEqual(@as(usize, 2), counted.after);
        try testing.expectEqual(@as(usize, 1), counted.kept);
    }

    const running = try Session.create(testing.allocator, &t.store, "/w", .app, testSeed(&model));
    try commitPlainTurn(running, "first");
    const second_call: types.ToolCall = .{ .id = "call_2", .name = "read_file", .arguments_json = "{}" };
    try running.appendProgress(user, .{ .tool_steps = try stepsUpTo(a, 1) }, .{ .calls = &.{second_call}, .assistant = "step 2" });
    try running.commitCompaction(.{ .summary = &summary, .removed_turn_count = 1, .compaction_count = 1 }, true, .{ .turns = 1, .tool_steps = 1 });
    try running.commitTurn(.{ .assistant = .{ .user = user, .assistant = @constCast("done"), .execution = .{ .tool_steps = try stepsUpTo(a, 3) } } }, types.ConversationLanguage.default());
    const running_id = try testing.allocator.dupe(u8, running.id());
    defer testing.allocator.free(running_id);
    running.close();
    const counted_running = try restoredKeptTurns(&t, running_id);
    try testing.expectEqual(@as(usize, 1), counted_running.after);
    try testing.expectEqual(@as(usize, 1), counted_running.kept);

    const both = try Session.create(testing.allocator, &t.store, "/w", .app, testSeed(&model));
    try commitPlainTurn(both, "first");
    try commitPlainTurn(both, "second");
    try both.appendProgress(user, .{ .tool_steps = try stepsUpTo(a, 1) }, .{});
    try both.commitCompaction(.{ .summary = &summary, .removed_turn_count = 1, .compaction_count = 1 }, true, .{ .turns = 1 });
    try both.commitTurn(.{ .assistant = .{ .user = user, .assistant = @constCast("done"), .execution = .{ .tool_steps = try stepsUpTo(a, 2) } } }, types.ConversationLanguage.default());
    const both_id = try testing.allocator.dupe(u8, both.id());
    defer testing.allocator.free(both_id);
    both.close();
    const counted = try restoredKeptTurns(&t, both_id);
    try testing.expectEqual(@as(usize, 2), counted.after);
    try testing.expectEqual(@as(usize, 2), counted.kept);
}

test "a turn whose saved steps the compaction covered, or that saved only its message, is not a kept one" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var model = "m".*;
    var summary = "summary".*;
    const user: types.UserTurn = .{ .text = @constCast("work") };

    for ([_]usize{ 0, 1 }) |saved_steps| {
        const s = try Session.create(testing.allocator, &t.store, "/w", .app, testSeed(&model));
        try commitPlainTurn(s, "first");
        try s.appendProgress(user, .{ .tool_steps = try stepsUpTo(a, saved_steps) }, .{});
        try s.commitCompaction(.{ .summary = &summary, .removed_turn_count = 1, .compaction_count = 1 }, true, .{ .turns = 1, .tool_steps = saved_steps });
        try s.commitTurn(.{ .assistant = .{ .user = user, .assistant = @constCast("done"), .execution = .{ .tool_steps = try stepsUpTo(a, 2) } } }, types.ConversationLanguage.default());
        const id = try testing.allocator.dupe(u8, s.id());
        defer testing.allocator.free(id);
        s.close();
        const counted = try restoredKeptTurns(&t, id);
        try testing.expectEqual(@as(usize, 1), counted.after);
        try testing.expectEqual(@as(usize, 0), counted.kept);
    }

    const s = try Session.create(testing.allocator, &t.store, "/w", .app, testSeed(&model));
    try commitPlainTurn(s, "first");
    const first_call: types.ToolCall = .{ .id = "call_1", .name = "read_file", .arguments_json = "{}" };
    try s.appendProgress(user, .{}, .{ .calls = &.{first_call}, .assistant = "step 1" });
    try s.commitCompaction(.{ .summary = &summary, .removed_turn_count = 1, .compaction_count = 1 }, true, .{ .turns = 1, .tool_steps = 1 });
    try s.commitTurn(.{ .assistant = .{ .user = user, .assistant = @constCast("done"), .execution = .{ .tool_steps = try stepsUpTo(a, 2) } } }, types.ConversationLanguage.default());
    const id = try testing.allocator.dupe(u8, s.id());
    defer testing.allocator.free(id);
    s.close();
    const counted = try restoredKeptTurns(&t, id);
    try testing.expectEqual(@as(usize, 1), counted.after);
    try testing.expectEqual(@as(usize, 0), counted.kept);
}

test "a turn that yielded right before a compaction that kept it counts as kept" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var model = "m".*;
    var summary = "summary".*;
    const user: types.UserTurn = .{ .text = @constCast("work") };
    const s = try Session.create(testing.allocator, &t.store, "/w", .app, testSeed(&model));
    try commitPlainTurn(s, "first");
    try commitPlainTurn(s, "second");
    try s.appendProgress(user, .{ .tool_steps = try stepsUpTo(a, 1) }, .{});
    try testing.expect(try s.markYielded());
    const id = try testing.allocator.dupe(u8, s.id());
    defer testing.allocator.free(id);
    s.close();

    const r = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .app);
    var restored = try r.restore(testing.allocator);
    restored.deinit(testing.allocator);
    try r.commitCompaction(.{ .summary = &summary, .removed_turn_count = 1, .compaction_count = 1 }, false, .{ .turns = 1 });
    try commitPlainTurn(r, "after the summary");
    r.close();

    const counted = try restoredKeptTurns(&t, id);
    try testing.expectEqual(@as(usize, 3), counted.after);
    try testing.expectEqual(@as(usize, 2), counted.kept);
}

test "a cut that covers every turn after a continuation keeps none" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var model = "m".*;
    const user: types.UserTurn = .{ .text = @constCast("work") };
    var summary = "summary".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .app, testSeed(&model));
    try commitPlainTurn(s, "first");
    try s.appendProgress(user, .{ .tool_steps = try stepsUpTo(a, 1) }, .{});
    try testing.expect(try s.markYielded());
    const id = try testing.allocator.dupe(u8, s.id());
    defer testing.allocator.free(id);
    s.close();

    const c = try resumeContinuing(&t, id);
    try c.commitTurn(.{ .assistant = .{ .user = user, .assistant = @constCast("done"), .execution = .{ .tool_steps = try stepsUpTo(a, 2) } } }, types.ConversationLanguage.default());
    try c.commitCompaction(.{ .summary = &summary, .removed_turn_count = 2, .compaction_count = 1 }, false, .{ .turns = 2 });
    c.close();
    try expectExtendsMarker(&t, id);

    const r = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .app);
    var restored = try r.restore(testing.allocator);
    const history_len = restored.history.len;
    const only_summary = history_len == 1 and std.meta.activeTag(restored.history[0]) == .compacted_summary;
    restored.deinit(testing.allocator);
    r.close();
    try testing.expectEqual(@as(usize, 1), history_len);
    try testing.expect(only_summary);

    const reference = try Session.create(testing.allocator, &t.store, "/w", .app, testSeed(&model));
    try commitPlainTurn(reference, "first");
    try reference.commitTurn(.{ .assistant = .{ .user = user, .assistant = @constCast("done"), .execution = .{ .tool_steps = try stepsUpTo(a, 2) } } }, types.ConversationLanguage.default());
    try reference.commitCompaction(.{ .summary = &summary, .removed_turn_count = 2, .compaction_count = 1 }, false, .{ .turns = 2 });
    const reference_id = try testing.allocator.dupe(u8, reference.id());
    defer testing.allocator.free(reference_id);
    reference.close();
    try testing.expectEqualStrings(try restoredJson(&t, a, reference_id), try restoredJson(&t, a, id));
}

test "a continuation leaves one turn number per history turn" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var model = "m".*;
    const user: types.UserTurn = .{ .text = @constCast("work") };
    const s = try Session.create(testing.allocator, &t.store, "/w", .app, testSeed(&model));
    try commitPlainTurn(s, "first");
    try s.appendProgress(user, .{ .tool_steps = try stepsUpTo(a, 1) }, .{});
    try testing.expect(try s.markYielded());
    const id = try testing.allocator.dupe(u8, s.id());
    defer testing.allocator.free(id);
    s.close();

    const c = try resumeContinuing(&t, id);
    try c.commitTurn(.{ .assistant = .{ .user = user, .assistant = @constCast("done"), .execution = .{ .tool_steps = try stepsUpTo(a, 2) } } }, types.ConversationLanguage.default());
    const numbers = c.turn_numbers.items;
    const count = numbers.len;
    const first = if (count > 0) numbers[0] else null;
    const last = if (count > 0) numbers[count - 1] else null;
    c.close();
    try testing.expectEqual(@as(usize, 2), count);
    try testing.expectEqual(@as(?u64, 1), first);
    try testing.expectEqual(@as(?u64, 2), last);
    try expectExtendsMarker(&t, id);

    const r = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .app);
    defer r.close();
    var restored = try r.restore(testing.allocator);
    defer restored.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 2), restored.history.len);
}

fn expectLastItem(t: *TestHome, id: []const u8, item_type: []const u8, data: []const u8) !void {
    const found = try lastItemData(t.store.manager, id, item_type);
    defer testing.allocator.free(found);
    try testing.expectEqualStrings(data, found);
}

const Kept = struct { turns: usize, steps: []u8 };

fn restoredKept(t: *TestHome, a: Allocator, id: []const u8) !Kept {
    const r = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .app);
    defer r.close();
    var restored = try r.restore(testing.allocator);
    defer restored.deinit(testing.allocator);
    if (restored.history.len == 0) return error.TestUnexpectedResult;
    const steps = switch (restored.history[restored.history.len - 1]) {
        .interrupted => |turn| turn.execution.tool_steps,
        .assistant => |turn| turn.execution.tool_steps,
        .compacted_summary => return error.TestUnexpectedResult,
    };
    return .{ .turns = restored.history.len, .steps = try std.json.Stringify.valueAlloc(a, steps, .{}) };
}

fn supersedeAfterCut(t: *TestHome, a: Allocator, user: types.UserTurn, id: []const u8) !*Session {
    const c = try resumeContinuing(t, id);
    try c.appendProgress(user, .{ .tool_steps = try stepsUpTo(a, 3) }, .{});
    var summary = "summary".*;
    try c.commitCompaction(.{ .summary = &summary, .removed_turn_count = 1, .compaction_count = 1 }, true, .{ .turns = 1, .tool_steps = 1 });
    try c.appendProgress(user, .{ .tool_steps = (try stepsUpTo(a, 3))[1..] }, .{});
    return c;
}

fn writeSupersededReference(t: *TestHome, a: Allocator, user: types.UserTurn) ![]u8 {
    var model = "m".*;
    var summary = "summary".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .app, testSeed(&model));
    try commitPlainTurn(s, "first");
    try s.appendProgress(user, .{ .tool_steps = try stepsUpTo(a, 2) }, .{});
    try s.commitCompaction(.{ .summary = &summary, .removed_turn_count = 1, .compaction_count = 1 }, true, .{ .turns = 1, .tool_steps = 1 });
    try s.appendProgress(user, .{ .tool_steps = (try stepsUpTo(a, 3))[1..] }, .{});
    try s.commitTurn(.{ .assistant = .{ .user = user, .assistant = @constCast("done"), .execution = .{ .tool_steps = (try stepsUpTo(a, 3))[1..] } } }, types.ConversationLanguage.default());
    const id = try testing.allocator.dupe(u8, s.id());
    s.close();
    return id;
}

fn writeYieldedTwo(t: *TestHome, a: Allocator, user: types.UserTurn) ![]u8 {
    var model = "m".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .app, testSeed(&model));
    try commitPlainTurn(s, "first");
    try s.appendProgress(user, .{ .tool_steps = try stepsUpTo(a, 2) }, .{});
    try testing.expect(try s.markYielded());
    const id = try testing.allocator.dupe(u8, s.id());
    s.close();
    return id;
}

test "a continuation superseded after a compaction is replaced by its fresh copy" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const user: types.UserTurn = .{ .text = @constCast("work") };
    const id = try writeYieldedTwo(&t, a, user);
    defer testing.allocator.free(id);

    const c = try supersedeAfterCut(&t, a, user, id);
    try testing.expect(try c.markYielded());
    c.close();
    try expectLastItem(&t, id, continued_type, "{}");

    const reference_id = try writeSupersededReference(&t, a, user);
    defer testing.allocator.free(reference_id);
    const got = try restoredKept(&t, a, id);
    const want = try restoredKept(&t, a, reference_id);
    try testing.expectEqual(@as(usize, 2), got.turns);
    try testing.expectEqualStrings(want.steps, got.steps);
}

test "a continuation superseded after a compaction commits its fresh copy" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const user: types.UserTurn = .{ .text = @constCast("work") };
    const id = try writeYieldedTwo(&t, a, user);
    defer testing.allocator.free(id);

    const c = try supersedeAfterCut(&t, a, user, id);
    try c.commitTurn(.{ .assistant = .{ .user = user, .assistant = @constCast("done"), .execution = .{ .tool_steps = (try stepsUpTo(a, 3))[1..] } } }, types.ConversationLanguage.default());
    c.close();
    try expectLastItem(&t, id, continued_type, "{}");

    const reference_id = try writeSupersededReference(&t, a, user);
    defer testing.allocator.free(reference_id);
    try testing.expectEqualStrings(try restoredJson(&t, a, reference_id), try restoredJson(&t, a, id));
}

fn writeCutCopy(t: *TestHome, a: Allocator, user: types.UserTurn, at_stream: bool) ![]u8 {
    var model = "m".*;
    var summary = "summary".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .app, testSeed(&model));
    errdefer s.close();
    try commitPlainTurn(s, "first");
    const steps = try stepsUpTo(a, 3);
    try s.appendProgress(user, .{ .tool_steps = steps[0..1] }, .{});
    try s.commitCompaction(.{ .summary = &summary, .removed_turn_count = 1, .compaction_count = 1 }, true, .{ .turns = 1, .tool_steps = 1 });
    const drifted = try a.dupe(types.ToolExecutionStep, steps);
    drifted[0].tool_calls = try a.dupe(types.ToolCall, &.{.{ .id = steps[0].tool_calls[0].id, .name = "read_file", .arguments_json = "{\"path\":\"other\"}" }});
    if (at_stream) {
        try s.appendProgressWithRecord(user, .{}, .{ .tool_steps = drifted[0..1] }, .{}, .keep);
        try s.appendProgressWithRecord(user, .{ .tool_steps = steps[1..2] }, .{ .tool_steps = drifted[0..2] }, .{}, .keep);
    }
    try s.commitTurn(.{ .assistant = .{
        .user = user,
        .assistant = @constCast("done"),
        .execution = .{ .tool_steps = steps[1..3] },
        .saved_execution = .{ .tool_steps = drifted },
    } }, types.ConversationLanguage.default());
    const id = try testing.allocator.dupe(u8, s.id());
    s.close();
    return id;
}

test "a turn whose commit no longer matches its stream after a cut saves fx's view in its fresh copy" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const user: types.UserTurn = .{ .text = @constCast("work") };
    const id = try writeCutCopy(&t, a, user, false);
    defer testing.allocator.free(id);
    try testing.expectEqual(@as(usize, 1), try countItems(t.store.manager, id, superseded_type));

    const reference_id = try writeSupersededReference(&t, a, user);
    defer testing.allocator.free(reference_id);
    const got = try restoredKept(&t, a, id);
    const want = try restoredKept(&t, a, reference_id);
    try testing.expectEqual(@as(usize, 2), got.turns);
    try testing.expectEqualStrings(want.steps, got.steps);
}

test "a turn whose stream no longer matches after a cut keeps fx's view in its fresh copy to the commit" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const user: types.UserTurn = .{ .text = @constCast("work") };
    const id = try writeCutCopy(&t, a, user, true);
    defer testing.allocator.free(id);
    try testing.expectEqual(@as(usize, 1), try countItems(t.store.manager, id, superseded_type));

    const reference_id = try writeSupersededReference(&t, a, user);
    defer testing.allocator.free(reference_id);
    const got = try restoredKept(&t, a, id);
    const want = try restoredKept(&t, a, reference_id);
    try testing.expectEqual(@as(usize, 2), got.turns);
    try testing.expectEqualStrings(want.steps, got.steps);
}

test "a fresh copy of a turn a compaction cut inside counts as kept when it holds steps from before the summary" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const user: types.UserTurn = .{ .text = @constCast("work") };

    const id = try writeSupersededReference(&t, a, user);
    defer testing.allocator.free(id);
    try testing.expectEqual(@as(usize, 1), try countItems(t.store.manager, id, superseded_type));
    var counted = try restoredKeptTurns(&t, id);
    try testing.expectEqual(@as(usize, 1), counted.after);
    try testing.expectEqual(@as(usize, 1), counted.kept);

    const r = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .app);
    var restored = try r.restore(testing.allocator);
    restored.deinit(testing.allocator);
    try r.commitTurn(.{ .assistant = .{ .user = user, .assistant = @constCast("again"), .execution = .{ .tool_steps = try stepsUpTo(a, 3) } } }, types.ConversationLanguage.default());
    r.close();
    counted = try restoredKeptTurns(&t, id);
    try testing.expectEqual(@as(usize, 2), counted.after);
    try testing.expectEqual(@as(usize, 1), counted.kept);

    for ([_]bool{ false, true }) |at_stream| {
        const cut_id = try writeCutCopy(&t, a, user, at_stream);
        defer testing.allocator.free(cut_id);
        const cut = try restoredKeptTurns(&t, cut_id);
        try testing.expectEqual(@as(usize, 1), cut.after);
        try testing.expectEqual(@as(usize, 0), cut.kept);
    }
}

test "a turn that supersedes a failed turn the compaction kept is not its copy, so it is not a kept one" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var model = "m".*;
    var summary = "summary".*;
    const language = types.ConversationLanguage.default();
    const s = try Session.create(testing.allocator, &t.store, "/w", .app, testSeed(&model));
    try commitPlainTurn(s, "first");
    const failed = s.beginCaptureTurn();
    try s.appendProgress(.{ .text = @constCast("work") }, .{ .tool_steps = try stepsUpTo(a, 2) }, .{});
    try testing.expect(try s.saveWorkspaceCapture(failed, capture_start_a, .start));
    try s.commitCompaction(.{ .summary = &summary, .removed_turn_count = 1, .compaction_count = 1 }, true, .{ .turns = 1, .tool_steps = 1 });
    const next = s.beginCaptureTurnKeeping(null);
    const other: types.UserTurn = .{ .text = @constCast("other") };
    try s.appendProgress(other, .{ .tool_steps = try stepsUpTo(a, 2) }, .{});
    _ = try s.saveWorkspaceCapture(next, capture_end_b, .end);
    try s.commitTurnWithCaptures(.{ .assistant = .{ .user = other, .assistant = @constCast("done"), .execution = .{ .tool_steps = try stepsUpTo(a, 2) } } }, language, next);
    const id = try testing.allocator.dupe(u8, s.id());
    defer testing.allocator.free(id);
    s.close();
    try testing.expectEqual(@as(usize, 1), try countItems(t.store.manager, id, superseded_type));

    const counted = try restoredKeptTurns(&t, id);
    try testing.expectEqual(@as(usize, 1), counted.after);
    try testing.expectEqual(@as(usize, 0), counted.kept);
}

test "a continuation in the copy format of a turn that yielded before a compaction counts as kept" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const user: types.UserTurn = .{ .text = @constCast("work") };
    var summary = "summary".*;

    const id = try writeYieldedTwo(&t, a, user);
    defer testing.allocator.free(id);
    const compacting = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .app);
    var before = try compacting.restore(testing.allocator);
    before.deinit(testing.allocator);
    try compacting.commitCompaction(.{ .summary = &summary, .removed_turn_count = 1, .compaction_count = 1 }, false, .{ .turns = 1 });
    compacting.close();
    const c = try resumeContinuing(&t, id);
    try c.appendProgress(user, .{ .tool_steps = try stepsUpTo(a, 3) }, .{});
    try c.commitTurn(.{ .assistant = .{ .user = user, .assistant = @constCast("done"), .execution = .{ .tool_steps = (try stepsUpTo(a, 3))[1..] } } }, types.ConversationLanguage.default());
    c.close();
    try expectLastItem(&t, id, continued_type, "{}");
    try testing.expectEqual(@as(usize, 1), try countItems(t.store.manager, id, superseded_type));
    var counted = try restoredKeptTurns(&t, id);
    try testing.expectEqual(@as(usize, 1), counted.after);
    try testing.expectEqual(@as(usize, 1), counted.kept);

    const r = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .app);
    var restored = try r.restore(testing.allocator);
    restored.deinit(testing.allocator);
    try commitPlainTurn(r, "after the summary");
    r.close();
    counted = try restoredKeptTurns(&t, id);
    try testing.expectEqual(@as(usize, 2), counted.after);
    try testing.expectEqual(@as(usize, 1), counted.kept);

    const cut_id = try writeYieldedTwo(&t, a, user);
    defer testing.allocator.free(cut_id);
    const cut = try supersedeAfterCut(&t, a, user, cut_id);
    try cut.commitTurn(.{ .assistant = .{ .user = user, .assistant = @constCast("done"), .execution = .{ .tool_steps = (try stepsUpTo(a, 3))[1..] } } }, types.ConversationLanguage.default());
    cut.close();
    try expectLastItem(&t, cut_id, continued_type, "{}");
    const cut_counted = try restoredKeptTurns(&t, cut_id);
    try testing.expectEqual(@as(usize, 1), cut_counted.after);
    try testing.expectEqual(@as(usize, 1), cut_counted.kept);
}

fn signedReply(a: Allocator, text: []const u8, signature: []const u8) !types.ToolExecutionStep {
    return .{
        .assistant = try a.dupe(u8, text),
        .provider_replay = .{
            .source = .{ .provider = .gateway, .model = "anthropic/claude-sonnet-4.6" },
            .parts_json = try a.print("[{{\"type\":\"reasoning\",\"signature\":\"{s}\"}}]", .{signature}),
        },
    };
}

test "a fresh copy counts as kept when the step it kept from before the summary is a reply without tool calls" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var model = "m".*;
    var summary = "summary".*;
    const user: types.UserTurn = .{ .text = @constCast("work") };
    const tools = try stepsUpTo(a, 3);
    const reply = try signedReply(a, "step 2", "SIG_reply");

    const s = try Session.create(testing.allocator, &t.store, "/w", .app, testSeed(&model));
    try commitPlainTurn(s, "first");
    try s.appendProgress(user, .{ .tool_steps = try a.dupe(types.ToolExecutionStep, &.{ tools[0], reply }) }, .{});
    try s.commitCompaction(.{ .summary = &summary, .removed_turn_count = 1, .compaction_count = 1 }, true, .{ .turns = 1, .tool_steps = 1 });
    const view = try a.dupe(types.ToolExecutionStep, &.{ reply, tools[2] });
    try s.appendProgress(user, .{ .tool_steps = view }, .{});
    try s.commitTurn(.{ .assistant = .{ .user = user, .assistant = @constCast("done"), .execution = .{ .tool_steps = view } } }, types.ConversationLanguage.default());
    const id = try testing.allocator.dupe(u8, s.id());
    defer testing.allocator.free(id);
    s.close();
    try testing.expectEqual(@as(usize, 1), try countItems(t.store.manager, id, superseded_type));
    var counted = try restoredKeptTurns(&t, id);
    try testing.expectEqual(@as(usize, 1), counted.after);
    try testing.expectEqual(@as(usize, 1), counted.kept);

    const r = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .app);
    var restored = try r.restore(testing.allocator);
    restored.deinit(testing.allocator);
    try r.commitTurn(.{ .assistant = .{ .user = user, .assistant = @constCast("again"), .execution = .{ .tool_steps = try a.dupe(types.ToolExecutionStep, &.{reply}) } } }, types.ConversationLanguage.default());
    r.close();
    counted = try restoredKeptTurns(&t, id);
    try testing.expectEqual(@as(usize, 2), counted.after);
    try testing.expectEqual(@as(usize, 1), counted.kept);
}

test "a fresh copy counts as kept when a reply without tool calls is the only step from before the summary" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var model = "m".*;
    var summary = "summary".*;
    const user: types.UserTurn = .{ .text = @constCast("work") };
    const tools = try stepsUpTo(a, 1);
    const reply = try signedReply(a, "step 1", "SIG_only");
    var drifted = reply;
    drifted.assistant = try a.dupe(u8, "step 1, as a bug saved it");

    const s = try Session.create(testing.allocator, &t.store, "/w", .app, testSeed(&model));
    try commitPlainTurn(s, "first");
    try s.appendProgress(user, .{ .tool_steps = try a.dupe(types.ToolExecutionStep, &.{reply}) }, .{});
    try s.commitCompaction(.{ .summary = &summary, .removed_turn_count = 1, .compaction_count = 1 }, true, .{ .turns = 1 });
    try s.commitTurn(.{ .assistant = .{
        .user = user,
        .assistant = @constCast("done"),
        .execution = .{ .tool_steps = try a.dupe(types.ToolExecutionStep, &.{ reply, tools[0] }) },
        .saved_execution = .{ .tool_steps = try a.dupe(types.ToolExecutionStep, &.{ drifted, tools[0] }) },
    } }, types.ConversationLanguage.default());
    const id = try testing.allocator.dupe(u8, s.id());
    defer testing.allocator.free(id);
    s.close();
    try testing.expectEqual(@as(usize, 1), try countItems(t.store.manager, id, superseded_type));
    const counted = try restoredKeptTurns(&t, id);
    try testing.expectEqual(@as(usize, 1), counted.after);
    try testing.expectEqual(@as(usize, 1), counted.kept);
}

test "a turn that supersedes a failed kept turn with a reply is its copy only with the same prompt and the same signed reply" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var model = "m".*;
    var summary = "summary".*;
    const language = types.ConversationLanguage.default();
    const reply = try signedReply(a, "step 1", "SIG_failed");
    const retried = try signedReply(a, "step 1", "SIG_retried");
    const Next = struct { prompt: []const u8, reply: types.ToolExecutionStep };
    for ([_]Next{
        .{ .prompt = "other", .reply = reply },
        .{ .prompt = "work", .reply = retried },
    }) |next| {
        const s = try Session.create(testing.allocator, &t.store, "/w", .app, testSeed(&model));
        try commitPlainTurn(s, "first");
        const failed = s.beginCaptureTurn();
        try s.appendProgress(.{ .text = @constCast("work") }, .{ .tool_steps = try a.dupe(types.ToolExecutionStep, &.{reply}) }, .{});
        try testing.expect(try s.saveWorkspaceCapture(failed, capture_start_a, .start));
        try s.commitCompaction(.{ .summary = &summary, .removed_turn_count = 1, .compaction_count = 1 }, true, .{ .turns = 1 });
        const later = s.beginCaptureTurnKeeping(null);
        const user: types.UserTurn = .{ .text = @constCast(next.prompt) };
        const steps = try a.dupe(types.ToolExecutionStep, &.{next.reply});
        try s.appendProgress(user, .{ .tool_steps = steps }, .{});
        _ = try s.saveWorkspaceCapture(later, capture_end_b, .end);
        try s.commitTurnWithCaptures(.{ .assistant = .{ .user = user, .assistant = @constCast("done"), .execution = .{ .tool_steps = steps } } }, language, later);
        const id = try testing.allocator.dupe(u8, s.id());
        defer testing.allocator.free(id);
        s.close();
        try testing.expectEqual(@as(usize, 1), try countItems(t.store.manager, id, superseded_type));
        const counted = try restoredKeptTurns(&t, id);
        try testing.expectEqual(@as(usize, 1), counted.after);
        try testing.expectEqual(@as(usize, 0), counted.kept);
    }
}

test "a fresh copy counts as kept when the reply it kept from before the summary was still pending" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var model = "m".*;
    var summary = "summary".*;
    const language = types.ConversationLanguage.default();
    const user: types.UserTurn = .{ .text = @constCast("work") };
    const reply = (try signedReply(a, "done", "SIG_pending")).provider_replay.?;
    const Next = struct { reply: types.ProviderReplay, kept: usize };
    for ([_]Next{
        .{ .reply = reply, .kept = 1 },
        .{ .reply = (try signedReply(a, "done", "SIG_retried")).provider_replay.?, .kept = 0 },
    }) |next| {
        const s = try Session.create(testing.allocator, &t.store, "/w", .app, testSeed(&model));
        try commitPlainTurn(s, "first");
        const failed = s.beginCaptureTurn();
        try s.appendProgress(user, .{}, .{});
        const pending = try encodePiece(a, .{ .assistant = .{ .text = "done", .provider_replay = reply } });
        _ = try s.write(&.{.{ .item = try s.item(a, .assistant, pending) }});
        try testing.expect(try s.saveWorkspaceCapture(failed, capture_start_a, .start));
        try s.commitCompaction(.{ .summary = &summary, .removed_turn_count = 1, .compaction_count = 1 }, true, .{ .turns = 1 });
        const later = s.beginCaptureTurnKeeping(null);
        try s.appendProgress(user, .{}, .{});
        _ = try s.saveWorkspaceCapture(later, capture_end_b, .end);
        try s.commitTurnWithCaptures(.{ .assistant = .{ .user = user, .assistant = @constCast("done"), .execution = .{}, .provider_replay = next.reply } }, language, later);
        const id = try testing.allocator.dupe(u8, s.id());
        defer testing.allocator.free(id);
        s.close();
        try testing.expectEqual(@as(usize, 1), try countItems(t.store.manager, id, superseded_type));
        const counted = try restoredKeptTurns(&t, id);
        try testing.expectEqual(@as(usize, 1), counted.after);
        try testing.expectEqual(next.kept, counted.kept);
    }
}

fn expectLines(expected: []const []const u8, actual: []const []const u8) !void {
    const same = expected.len == actual.len and for (expected, actual) |want, got| {
        if (!std.mem.eql(u8, want, got)) break false;
    } else true;
    if (same) return;
    std.debug.print("expected lines:\n", .{});
    for (expected) |line| std.debug.print("  {s}\n", .{line});
    std.debug.print("actual lines:\n", .{});
    for (actual) |line| std.debug.print("  {s}\n", .{line});
    return error.TestExpectedEqual;
}

fn saveCapture(s: *Session, payload: []const u8, place: Session.CapturePlace) !bool {
    const turn: Session.CaptureTurn = if (s.capture_turn == 0) s.beginCaptureTurn() else @fromBackingInt(s.capture_turn);
    return s.saveWorkspaceCapture(turn, payload, place);
}

fn commitCaptured(s: *Session, turn: types.HistoryTurn, language: types.ConversationLanguage) !void {
    if (s.capture_turn == 0) return s.commitTurn(turn, language);
    return s.commitTurnWithCaptures(turn, language, @fromBackingInt(s.capture_turn));
}

const TurnWithResult = struct {
    calls: [1]types.ToolCall = .{.{ .id = "call-1", .name = "read_file", .arguments_json = "{}" }},
    results: [1]types.PersistedToolResult = .{.{
        .tool_call_id = @constCast("call-1"),
        .tool_name = @constCast("read_file"),
        .status = .success,
        .output = @constCast("file body"),
        .output_bytes = "file body".len,
        .stored_output_bytes = "file body".len,
    }},
    steps: [1]types.ToolExecutionStep = undefined,

    fn turn(self: *TurnWithResult, user: types.UserTurn) types.HistoryTurn {
        self.steps = .{.{ .tool_calls = &self.calls, .tool_results = &self.results }};
        return .{ .assistant = .{ .user = user, .assistant = @constCast("read"), .execution = .{ .tool_steps = &self.steps } } };
    }
};

fn countCaptureLines(lines: []const []const u8, payload: []const u8) usize {
    var n: usize = 0;
    for (lines) |line| {
        if (std.mem.startsWith(u8, line, "capture ") and std.mem.eql(u8, line["capture ".len..], payload)) n += 1;
    }
    return n;
}

fn newestTurn(lines: []const []const u8) []const []const u8 {
    var from: usize = 0;
    for (lines, 0..) |line, i| {
        if (std.mem.eql(u8, line, "turn_started")) from = i;
    }
    return lines[from..];
}

fn expectSameHistory(a: Allocator, want: []const types.HistoryTurn, got: []const types.HistoryTurn) !void {
    try testing.expectEqual(want.len, got.len);
    for (want, got) |want_turn, got_turn| {
        if (want_turn == .compacted_summary) {
            try testing.expectEqualStrings(want_turn.compacted_summary.summary, got_turn.compacted_summary.summary);
            continue;
        }
        var want_events: std.ArrayList(Event) = .empty;
        var got_events: std.ArrayList(Event) = .empty;
        try session_event.appendHistoryTurnConversationEvents(a, &want_events, want_turn);
        try session_event.appendHistoryTurnConversationEvents(a, &got_events, got_turn);
        try testing.expectEqual(want_events.items.len, got_events.items.len);
        for (want_events.items, got_events.items) |want_event, got_event| {
            try testing.expectEqualStrings(try encodePiece(a, want_event), try encodePiece(a, got_event));
        }
    }
}

test "workspace capture: a failed commit with no retry loses its captures to the next turn's token, and the next turn never holds them" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var model = "m".*;
    const language = types.ConversationLanguage.default();
    const one: types.UserTurn = .{ .text = @constCast("one") };
    const two: types.UserTurn = .{ .text = @constCast("two") };
    var extra: usize = 0;
    var failures: usize = 0;
    while (true) : (extra += 1) {
        var failing = std.testing.FailingAllocator.init(testing_allocator.no_resize, .{});
        const s = try Session.create(failing.allocator(), &t.store, "/w", .app, testSeed(&model));
        defer s.close();
        try testing.expect(!try saveCapture(s, capture_start_a, .start));
        try s.appendProgress(one, .{}, .{});
        try testing.expect(!try saveCapture(s, capture_end_a, .end));
        failing.fail_index = failing.alloc_index + extra;
        const result = commitCaptured(s, .{ .assistant = .{ .user = one, .assistant = @constCast("done") } }, language);
        failing.fail_index = std.math.maxInt(usize);
        const committed = if (result) |_| true else |err| blk: {
            try testing.expectEqual(error.OutOfMemory, err);
            failures += 1;
            break :blk false;
        };
        if (!committed) _ = s.beginCaptureTurn();
        try s.appendProgress(two, .{}, .{});
        try testing.expect(!try saveCapture(s, capture_end_b, .end));
        try commitCaptured(s, .{ .assistant = .{ .user = two, .assistant = @constCast("ok") } }, language);
        const lines = try turnLines(a, t.store.manager, s.id());
        const newest = newestTurn(lines);
        try testing.expectEqual(@as(usize, 0), countCaptureLines(newest, capture_start_a));
        try testing.expectEqual(@as(usize, 0), countCaptureLines(newest, capture_end_a));
        try testing.expectEqual(@as(usize, 1), countCaptureLines(newest, capture_end_b));
        try testing.expectEqual(@as(usize, 1), countCaptureLines(lines, capture_start_a));
        try testing.expectEqual(@as(usize, @intFromBool(committed)), countCaptureLines(lines, capture_end_a));
        if (committed) break;
    }
    try testing.expect(failures > 0);
}

test "workspace capture: a capture for a turn that has closed is dropped, never put in the next turn" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var model = "m".*;
    const language = types.ConversationLanguage.default();
    const s = try Session.create(testing.allocator, &t.store, "/w", .app, testSeed(&model));
    defer s.close();
    const first = s.beginCaptureTurn();
    try s.appendProgress(.{ .text = @constCast("one") }, .{}, .{});
    try testing.expect(try s.saveWorkspaceCapture(first, capture_start_a, .start));
    try commitCaptured(s, assistantTurn("one", "1"), language);
    try testing.expectError(error.WorkspaceCaptureTurnClosed, s.saveWorkspaceCapture(first, capture_end_a, .end));
    try testing.expectError(error.WorkspaceCaptureTurnClosed, s.saveWorkspaceCapture(first, capture_start_b, .start));
    try testing.expectEqual(@as(usize, 0), s.captures.items.len);

    const second = s.beginCaptureTurn();
    try testing.expect(second != first);
    try testing.expect(!try s.saveWorkspaceCapture(second, capture_start_b, .start));
    try s.appendProgress(.{ .text = @constCast("two") }, .{}, .{});
    try testing.expect(!try s.saveWorkspaceCapture(second, capture_end_b, .end));
    try commitCaptured(s, assistantTurn("two", "2"), language);
    try expectLines(&.{
        "turn_started",
        "item user",
        "capture " ++ capture_start_a,
        "item assistant",
        "item turn_end",
        "turn_committed",
        "turn_started",
        "capture " ++ capture_start_b,
        "item user",
        "item assistant",
        "item turn_end",
        "capture " ++ capture_end_b,
        "turn_committed",
    }, try turnLines(a, t.store.manager, s.id()));
}

test "workspace capture: an ended turn kept by the next keeps its captures for its own commit, and the next turn its own" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var model = "m".*;
    const language = types.ConversationLanguage.default();
    const s = try Session.create(testing.allocator, &t.store, "/w", .app, testSeed(&model));
    defer s.close();
    const first = s.beginCaptureTurn();
    try testing.expect(!try s.saveWorkspaceCapture(first, capture_start_a, .start));
    try testing.expect(!try s.saveWorkspaceCapture(first, capture_end_a, .end));
    const second = s.beginCaptureTurnKeeping(first);
    try testing.expect(second != first);
    try testing.expect(!try s.saveWorkspaceCapture(second, capture_start_b, .start));
    try testing.expect(!try s.saveWorkspaceCapture(second, capture_end_b, .end));
    try s.commitTurnWithCaptures(assistantTurn("one", "1"), language, first);
    try s.commitTurnWithCaptures(assistantTurn("two", "2"), language, second);
    try expectLines(&.{
        "turn_started",
        "capture " ++ capture_start_a,
        "item user",
        "item assistant",
        "item turn_end",
        "capture " ++ capture_end_a,
        "turn_committed",
        "turn_started",
        "capture " ++ capture_start_b,
        "item user",
        "item assistant",
        "item turn_end",
        "capture " ++ capture_end_b,
        "turn_committed",
    }, try turnLines(a, t.store.manager, s.id()));
    try testing.expectEqual(@as(usize, 0), s.captures.items.len);
}

test "workspace capture: in the app's order, a kept ended turn and the next each commit their own captures across supersedes" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var model = "m".*;
    const language = types.ConversationLanguage.default();
    const s = try Session.create(testing.allocator, &t.store, "/w", .app, testSeed(&model));
    defer s.close();
    const one: types.UserTurn = .{ .text = @constCast("one") };
    const two: types.UserTurn = .{ .text = @constCast("two") };
    const first = s.beginCaptureTurn();
    try s.appendProgress(one, .{}, .{});
    try testing.expect(try s.saveWorkspaceCapture(first, capture_start_a, .start));
    try testing.expect(!try s.saveWorkspaceCapture(first, capture_end_a, .end));
    const second = s.beginCaptureTurnKeeping(first);
    try testing.expect(!try s.saveWorkspaceCapture(second, capture_start_b, .start));
    try s.appendProgress(two, .{}, .{});
    try s.commitTurnWithCaptures(.{ .assistant = .{ .user = one, .assistant = @constCast("1") } }, language, first);
    try s.appendProgress(two, .{}, .{});
    try testing.expect(!try s.saveWorkspaceCapture(second, capture_end_b, .end));
    try s.commitTurnWithCaptures(.{ .assistant = .{ .user = two, .assistant = @constCast("2") } }, language, second);
    try expectLines(&.{
        "turn_started",
        "item user",
        "capture " ++ capture_start_a,
        "item superseded",
        "turn_interrupted failed",
        "turn_started",
        "capture " ++ capture_start_b,
        "item user",
        "item superseded",
        "turn_interrupted failed",
        "turn_started",
        "capture " ++ capture_start_a,
        "item user",
        "item assistant",
        "item turn_end",
        "capture " ++ capture_end_a,
        "turn_committed",
        "turn_started",
        "capture " ++ capture_start_b,
        "item user",
        "item assistant",
        "item turn_end",
        "capture " ++ capture_end_b,
        "turn_committed",
    }, try turnLines(a, t.store.manager, s.id()));
}

test "workspace capture: at most one ended turn waits, so a third turn drops the oldest's captures" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var model = "m".*;
    const language = types.ConversationLanguage.default();
    const s = try Session.create(testing.allocator, &t.store, "/w", .app, testSeed(&model));
    defer s.close();
    const first = s.beginCaptureTurn();
    _ = try s.saveWorkspaceCapture(first, capture_start_a, .start);
    _ = try s.saveWorkspaceCapture(first, capture_end_a, .end);
    const second = s.beginCaptureTurnKeeping(first);
    _ = try s.saveWorkspaceCapture(second, capture_start_b, .start);
    _ = try s.saveWorkspaceCapture(second, capture_end_b, .end);
    const third = s.beginCaptureTurnKeeping(second);
    try testing.expectError(error.WorkspaceCaptureTurnClosed, s.saveWorkspaceCapture(first, capture_end_a, .end));
    try testing.expectEqual(@as(usize, 2), s.captures.items.len);
    try s.commitTurnWithCaptures(assistantTurn("one", "1"), language, first);
    try s.commitTurnWithCaptures(assistantTurn("two", "2"), language, second);
    try s.commitTurnWithCaptures(assistantTurn("three", "3"), language, third);
    const lines = try turnLines(a, t.store.manager, s.id());
    try testing.expectEqual(@as(usize, 0), countCaptureLines(lines, capture_start_a));
    try testing.expectEqual(@as(usize, 0), countCaptureLines(lines, capture_end_a));
    try testing.expectEqual(@as(usize, 1), countCaptureLines(lines, capture_start_b));
    try testing.expectEqual(@as(usize, 1), countCaptureLines(lines, capture_end_b));
}

test "workspace capture: a turn abandoned before its end is still dropped and superseded by the next" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var model = "m".*;
    const language = types.ConversationLanguage.default();
    const s = try Session.create(testing.allocator, &t.store, "/w", .app, testSeed(&model));
    defer s.close();
    const first = s.beginCaptureTurn();
    try s.appendProgress(.{ .text = @constCast("one") }, .{}, .{});
    try testing.expect(try s.saveWorkspaceCapture(first, capture_start_a, .start));
    const second = s.beginCaptureTurnKeeping(null);
    try s.appendProgress(.{ .text = @constCast("two") }, .{}, .{});
    _ = try s.saveWorkspaceCapture(second, capture_end_b, .end);
    try s.commitTurnWithCaptures(assistantTurn("two", "2"), language, second);
    try expectLines(&.{
        "turn_started",
        "item user",
        "capture " ++ capture_start_a,
        "item superseded",
        "turn_interrupted failed",
        "turn_started",
        "item user",
        "item assistant",
        "item turn_end",
        "capture " ++ capture_end_b,
        "turn_committed",
    }, try turnLines(a, t.store.manager, s.id()));
}

test "workspace capture: a failed commit of a turn opened without a stream never lends its turn to the next" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var model = "m".*;
    const language = types.ConversationLanguage.default();
    var extra: usize = 0;
    var failures: usize = 0;
    while (true) : (extra += 1) {
        var failing = std.testing.FailingAllocator.init(testing_allocator.no_resize, .{});
        const s = try Session.create(failing.allocator(), &t.store, "/w", .app, testSeed(&model));
        defer s.close();
        const first = s.beginCaptureTurn();
        try testing.expect(!try s.saveWorkspaceCapture(first, capture_start_a, .start));
        try s.beginTurn();
        try testing.expect(!try s.saveWorkspaceCapture(first, capture_end_a, .end));
        failing.fail_index = failing.alloc_index + extra;
        const result = commitCaptured(s, assistantTurn("one", "1"), language);
        failing.fail_index = std.math.maxInt(usize);
        const committed = if (result) |_| true else |err| blk: {
            try testing.expectEqual(error.OutOfMemory, err);
            failures += 1;
            break :blk false;
        };
        const second = s.beginCaptureTurn();
        try s.beginTurn();
        try testing.expect(try s.saveWorkspaceCapture(second, capture_start_b, .start));
        try testing.expect(!try s.saveWorkspaceCapture(second, capture_end_b, .end));
        try commitCaptured(s, assistantTurn("two", "2"), language);
        const lines = try turnLines(a, t.store.manager, s.id());
        try expectLines(&.{
            "turn_started",
            "capture " ++ capture_start_b,
            "item user",
            "item assistant",
            "item turn_end",
            "capture " ++ capture_end_b,
            "turn_committed",
        }, newestTurn(lines));
        try testing.expectEqual(@as(usize, 1), countCaptureLines(lines, capture_start_a));
        try testing.expectEqual(@as(usize, @intFromBool(committed)), countCaptureLines(lines, capture_end_a));
        if (!committed) try testing.expectEqual(@as(usize, 1), try countItems(t.store.manager, s.id(), superseded_type));
        if (committed) break;
    }
    try testing.expect(failures > 0);
}

test "workspace capture: a turn that never reaches commitTurn loses its held captures to the next turn's token" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var model = "m".*;
    const language = types.ConversationLanguage.default();
    for ([_]bool{ true, false }) |streams| {
        var failing = std.testing.FailingAllocator.init(testing_allocator.no_resize, .{});
        const s = try Session.create(failing.allocator(), &t.store, "/w", .app, testSeed(&model));
        defer s.close();
        const first = s.beginCaptureTurn();
        const one: types.UserTurn = .{ .text = @constCast("one") };
        if (streams) try s.appendProgress(one, .{}, .{}) else try s.beginTurn();
        try testing.expect(try s.saveWorkspaceCapture(first, capture_start_a, .start));
        try testing.expect(!try s.saveWorkspaceCapture(first, capture_end_a, .end));
        var with_result: TurnWithResult = .{};
        var turn = with_result.turn(one);
        failing.fail_index = failing.alloc_index;
        try testing.expectError(error.OutOfMemory, s.prepareTurn(&turn));
        failing.fail_index = std.math.maxInt(usize);
        try testing.expect(with_result.results[0].output_handle == null);

        const second = s.beginCaptureTurn();
        try testing.expect(second != first);
        try testing.expectError(error.WorkspaceCaptureTurnClosed, s.saveWorkspaceCapture(first, capture_end_a, .end));
        const two: types.UserTurn = .{ .text = @constCast("two") };
        if (streams) try s.appendProgress(two, .{}, .{}) else try s.beginTurn();
        try testing.expect(!try s.saveWorkspaceCapture(second, capture_end_b, .end));
        try commitCaptured(s, .{ .assistant = .{ .user = two, .assistant = @constCast("2") } }, language);
        const lines = try turnLines(a, t.store.manager, s.id());
        const newest = newestTurn(lines);
        try testing.expectEqual(@as(usize, 0), countCaptureLines(newest, capture_start_a));
        try testing.expectEqual(@as(usize, 1), countCaptureLines(newest, capture_end_b));
        try testing.expectEqual(@as(usize, 1), countCaptureLines(lines, capture_start_a));
        try testing.expectEqual(@as(usize, 0), countCaptureLines(lines, capture_end_a));
        try testing.expectEqual(@as(usize, 1), try countItems(t.store.manager, s.id(), superseded_type));
    }
}

test "workspace capture: a token never matches another Session's turn" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var model = "m".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .app, testSeed(&model));
    const other = try Session.create(testing.allocator, &t.store, "/w", .app, testSeed(&model));
    defer other.close();
    const mine = s.beginCaptureTurn();
    const theirs = other.beginCaptureTurn();
    try testing.expect(mine != theirs);
    try testing.expectError(error.WorkspaceCaptureTurnClosed, other.saveWorkspaceCapture(mine, capture_start_a, .start));
    try commitCaptured(s, assistantTurn("one", "1"), types.ConversationLanguage.default());
    const id = try testing.allocator.dupe(u8, s.id());
    defer testing.allocator.free(id);
    s.close();
    const r = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .app);
    defer r.close();
    try testing.expectError(error.WorkspaceCaptureTurnClosed, r.saveWorkspaceCapture(mine, capture_start_a, .start));
    const resumed = r.beginCaptureTurn();
    try testing.expect(resumed != mine and resumed != theirs);
    try testing.expect(!try r.saveWorkspaceCapture(resumed, capture_start_a, .start));
}

test "workspace capture: a compacted session gives the model the same messages as one without captures" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var model = "m".*;
    const language = types.ConversationLanguage.default();
    var ids: [2][]const u8 = undefined;
    for ([_]bool{ true, false }, &ids) |with_captures, *id| {
        const s = try Session.create(testing.allocator, &t.store, "/w", .app, testSeed(&model));
        for ([_][]const u8{ "one", "two", "three" }) |prompt| {
            if (with_captures) _ = try saveCapture(s, capture_start_a, .start);
            try s.appendProgress(.{ .text = @constCast(prompt) }, .{}, .{});
            if (with_captures) _ = try saveCapture(s, capture_end_a, .end);
            try commitCaptured(s, assistantTurn(prompt, "ok"), language);
        }
        var summary = "turns one and two".*;
        try s.commitCompaction(.{ .summary = &summary, .removed_turn_count = 2, .compaction_count = 1 }, false, .{ .turns = 2 });
        if (with_captures) _ = try saveCapture(s, capture_start_b, .start);
        try s.appendProgress(.{ .text = @constCast("four") }, .{}, .{});
        if (with_captures) _ = try saveCapture(s, capture_end_b, .end);
        try commitCaptured(s, assistantTurn("four", "4"), language);
        try s.appendProgress(.{ .text = @constCast("five") }, .{}, .{});
        if (with_captures) try testing.expect(try saveCapture(s, capture_start_b, .start));
        id.* = try a.dupe(u8, s.id());
        crashSession(s);
    }
    try testing.expectEqual(@as(usize, 9), try countItems(t.store.manager, ids[0], workspace_capture_type));

    var restored: [2]Restored = undefined;
    for (ids, &restored) |id, *value| {
        const r = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .app);
        defer r.close();
        value.* = try r.restore(testing.allocator);
    }
    defer for (&restored) |*value| value.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 4), restored[0].history.len);
    try testing.expectEqualStrings("turns one and two", restored[0].history[0].compacted_summary.summary);
    try testing.expectEqualStrings("five", restored[0].history[3].interrupted.user.text);
    try expectSameHistory(a, restored[1].history, restored[0].history);
}

fn objectOfLength(a: Allocator, len: usize) ![]u8 {
    const bytes = try a.alloc(u8, len);
    @memset(bytes, 'x');
    @memcpy(bytes[0..6], "{\"x\":\"");
    @memcpy(bytes[len - 2 ..], "\"}");
    return bytes;
}

fn crashSession(s: *Session) void {
    s.host.detach();
    s.handle.inner.abandon();
    s.destroyInner();
}

test "workspace capture: a start in a turn already on disk is written at once and supersedes nothing" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var model = "m".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .app, testSeed(&model));
    defer s.close();
    const user: types.UserTurn = .{ .text = @constCast("go") };
    try s.appendProgress(user, .{}, .{});
    try testing.expect(try saveCapture(s, capture_start_a, .start));
    try expectLines(&.{ "turn_started", "item user", "capture " ++ capture_start_a }, try turnLines(a, t.store.manager, s.id()));
    try s.appendProgress(user, .{}, .{});
    try commitCaptured(s, .{ .assistant = .{ .user = user, .assistant = @constCast("done") } }, types.ConversationLanguage.default());
    try expectLines(&.{
        "turn_started",
        "item user",
        "capture " ++ capture_start_a,
        "item assistant",
        "item turn_end",
        "turn_committed",
    }, try turnLines(a, t.store.manager, s.id()));
    try testing.expectEqual(@as(usize, 0), try countItems(t.store.manager, s.id(), superseded_type));
}

test "workspace capture: a start before the turn is on disk rides with the turn's first write" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var model = "m".*;

    const s = try Session.create(testing.allocator, &t.store, "/w", .app, testSeed(&model));
    defer s.close();
    try testing.expect(!try saveCapture(s, capture_start_a, .start));
    try testing.expect(!try saveCapture(s, capture_start_b, .start));
    try testing.expect(!s.saved());
    try s.appendProgress(.{ .text = @constCast("go") }, .{}, .{});
    try expectLines(&.{
        "turn_started",
        "capture " ++ capture_start_a,
        "capture " ++ capture_start_b,
        "item user",
    }, try turnLines(a, t.store.manager, s.id()));

    const opened = try Session.create(testing.allocator, &t.store, "/w", .app, testSeed(&model));
    defer opened.close();
    try testing.expect(!try saveCapture(opened, capture_start_a, .start));
    try opened.beginTurn();
    try expectLines(&.{ "turn_started", "capture " ++ capture_start_a }, try turnLines(a, t.store.manager, opened.id()));
    try opened.appendProgress(.{ .text = @constCast("go") }, .{}, .{});
    try expectLines(&.{ "turn_started", "capture " ++ capture_start_a, "item user" }, try turnLines(a, t.store.manager, opened.id()));
}

test "workspace capture: ends join the closing batch before turn_committed or turn_interrupted, in order" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var model = "m".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .app, testSeed(&model));
    defer s.close();
    const language = types.ConversationLanguage.default();

    const user: types.UserTurn = .{ .text = @constCast("one") };
    try s.appendProgress(user, .{}, .{});
    try testing.expect(try saveCapture(s, capture_start_a, .start));
    try testing.expect(try saveCapture(s, capture_start_b, .start));
    try testing.expect(!try saveCapture(s, capture_end_a, .end));
    try testing.expect(!try saveCapture(s, capture_end_b, .end));
    try testing.expectEqual(@as(usize, 2), try countItems(t.store.manager, s.id(), workspace_capture_type));
    try commitCaptured(s, .{ .assistant = .{ .user = user, .assistant = @constCast("done") } }, language);

    const next: types.UserTurn = .{ .text = @constCast("two") };
    try s.appendProgress(next, .{}, .{});
    try testing.expect(!try saveCapture(s, capture_end_a, .end));
    try commitCaptured(s, .{ .interrupted = .{ .user = next, .terminal_reason = .cancelled } }, language);

    try testing.expect(!try saveCapture(s, capture_start_b, .start));
    try testing.expect(!try saveCapture(s, capture_end_b, .end));
    try commitCaptured(s, assistantTurn("three", "ok"), language);

    try expectLines(&.{
        "turn_started",
        "item user",
        "capture " ++ capture_start_a,
        "capture " ++ capture_start_b,
        "item assistant",
        "item turn_end",
        "capture " ++ capture_end_a,
        "capture " ++ capture_end_b,
        "turn_committed",
        "turn_started",
        "item user",
        "item interruption",
        "capture " ++ capture_end_a,
        "turn_interrupted cancel",
        "turn_started",
        "capture " ++ capture_start_b,
        "item user",
        "item assistant",
        "item turn_end",
        "capture " ++ capture_end_b,
        "turn_committed",
    }, try turnLines(a, t.store.manager, s.id()));
}

test "workspace capture: a turn superseded for its own reasons writes its captures again in the fresh turn" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var model = "m".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .app, testSeed(&model));
    try s.appendProgress(.{ .text = @constCast("draft") }, .{}, .{});
    try testing.expect(try saveCapture(s, capture_start_a, .start));
    try testing.expect(!try saveCapture(s, capture_end_a, .end));
    try commitCaptured(s, assistantTurn("final", "answer"), types.ConversationLanguage.default());
    const id = try a.dupe(u8, s.id());
    s.close();
    try expectLines(&.{
        "turn_started",
        "item user",
        "capture " ++ capture_start_a,
        "item superseded",
        "turn_interrupted failed",
        "turn_started",
        "capture " ++ capture_start_a,
        "item user",
        "item assistant",
        "item turn_end",
        "capture " ++ capture_end_a,
        "turn_committed",
    }, try turnLines(a, t.store.manager, id));

    const r = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .app);
    defer r.close();
    var restored = try r.restore(testing.allocator);
    defer restored.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), restored.history.len);
    try testing.expectEqualStrings("final", restored.history[0].assistant.user.text);
}

test "workspace capture: a resumed session keeps its captures, and its history never shows them" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var model = "m".*;
    const language = types.ConversationLanguage.default();
    const s = try Session.create(testing.allocator, &t.store, "/w", .app, testSeed(&model));
    const user: types.UserTurn = .{ .text = @constCast("go") };
    try s.appendProgress(user, .{}, .{});
    _ = try saveCapture(s, capture_start_a, .start);
    _ = try saveCapture(s, capture_end_a, .end);
    try commitCaptured(s, .{ .assistant = .{ .user = user, .assistant = @constCast("done") } }, language);
    const id = try a.dupe(u8, s.id());
    s.close();
    const plain = try Session.create(testing.allocator, &t.store, "/w", .app, testSeed(&model));
    try plain.appendProgress(user, .{}, .{});
    try commitCaptured(plain, .{ .assistant = .{ .user = user, .assistant = @constCast("done") } }, language);
    const plain_id = try a.dupe(u8, plain.id());
    plain.close();

    const r = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .app);
    defer r.close();
    var restored = try r.restore(testing.allocator);
    defer restored.deinit(testing.allocator);
    const p = try Session.resumeSession(testing.allocator, &t.store, .{ .id = plain_id }, "/w", .app);
    defer p.close();
    var expected = try p.restore(testing.allocator);
    defer expected.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), restored.history.len);
    try testing.expectEqual(expected.history.len, restored.history.len);
    var got: std.ArrayList(Event) = .empty;
    var want: std.ArrayList(Event) = .empty;
    try session_event.appendHistoryTurnConversationEvents(a, &got, restored.history[0]);
    try session_event.appendHistoryTurnConversationEvents(a, &want, expected.history[0]);
    try testing.expectEqual(want.items.len, got.items.len);
    for (want.items, got.items) |want_event, got_event| {
        try testing.expectEqualStrings(try encodePiece(a, want_event), try encodePiece(a, got_event));
    }

    const again: types.UserTurn = .{ .text = @constCast("again") };
    try r.appendProgress(again, .{}, .{});
    try testing.expect(try saveCapture(r, capture_start_b, .start));
    try commitCaptured(r, .{ .assistant = .{ .user = again, .assistant = @constCast("ok") } }, language);
    try expectLines(&.{
        "turn_started",
        "item user",
        "capture " ++ capture_start_a,
        "item assistant",
        "item turn_end",
        "capture " ++ capture_end_a,
        "turn_committed",
        "turn_started",
        "item user",
        "capture " ++ capture_start_b,
        "item assistant",
        "item turn_end",
        "turn_committed",
    }, try turnLines(a, t.store.manager, id));
}

test "workspace capture: a fork keeps the captures of the turns it copies, and only those" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var model = "m".*;
    const language = types.ConversationLanguage.default();
    const s = try Session.create(testing.allocator, &t.store, "/w", .app, testSeed(&model));
    defer s.close();
    _ = try saveCapture(s, capture_start_a, .start);
    _ = try saveCapture(s, capture_end_a, .end);
    try commitCaptured(s, assistantTurn("first", "1"), language);
    _ = try saveCapture(s, capture_start_b, .start);
    _ = try saveCapture(s, capture_end_b, .end);
    try commitCaptured(s, assistantTurn("second", "2"), language);
    const source = try turnLines(a, t.store.manager, s.id());
    const points = try s.forkPoints(testing.allocator);
    defer Session.freeForkPoints(testing.allocator, points);
    try testing.expectEqual(@as(usize, 2), points.len);

    const copy = try s.fork(testing.allocator, .{ .before_turn = points[1].turn, .workspace = "/w", .host = .app });
    defer copy.close();
    const first_turn: []const []const u8 = &.{
        "turn_started",
        "capture " ++ capture_start_a,
        "item user",
        "item assistant",
        "item turn_end",
        "capture " ++ capture_end_a,
        "turn_committed",
    };
    try expectLines(first_turn, try turnLines(a, t.store.manager, copy.id()));
    var restored = try copy.restore(testing.allocator);
    defer restored.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), restored.history.len);
    try testing.expectEqualStrings("first", restored.history[0].assistant.user.text);

    try testing.expect(!try saveCapture(copy, capture_start_b, .start));
    try commitCaptured(copy, assistantTurn("other second", "2b"), language);
    try expectLines(source, try turnLines(a, t.store.manager, s.id()));
    try testing.expectEqual(@as(usize, 3), try countItems(t.store.manager, copy.id(), workspace_capture_type));
}

test "workspace capture: a reader that does not know the item type skips it" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqual(@as(?PieceKind, null), pieceKind(workspace_capture_type));
    var model = "m".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .app, testSeed(&model));
    try commitCaptured(s, assistantTurn("first", "1"), types.ConversationLanguage.default());
    const user_piece = try encodePiece(a, .{ .user = .{ .text = "second" } });
    const end_piece = try encodePiece(a, .{ .turn_completed = .{} });
    _ = try s.handle.append(&.{
        .turn_started,
        .{ .item = .{ .type = "workspace_capture_v9", .data = "{\"phase\":\"start\"}" } },
        .{ .item = .{ .type = "user", .data = user_piece } },
        .{ .item = .{ .type = "turn_end", .data = end_piece } },
        .{ .item = .{ .type = "workspace_capture_v9", .data = "{\"phase\":\"end\"}" } },
        .turn_committed,
    });
    const id = try a.dupe(u8, s.id());
    s.close();
    const r = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .app);
    defer r.close();
    var restored = try r.restore(testing.allocator);
    defer restored.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 2), restored.history.len);
    try testing.expectEqualStrings("second", restored.history[1].assistant.user.text);
    try testing.expectEqualStrings("", restored.history[1].assistant.assistant);
}

test "workspace capture: a commit of an earlier turn never takes the captures of the turn begun after it" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var model = "m".*;
    const language = types.ConversationLanguage.default();
    const s = try Session.create(a, &t.store, "/w", .app, testSeed(&model));
    defer s.close();
    const next = s.beginCaptureTurn();
    try testing.expect(!try s.saveWorkspaceCapture(next, capture_start_b, .start));
    try testing.expect(!try s.saveWorkspaceCapture(next, capture_end_b, .end));
    var earlier = TurnWithResult{};
    var turn = earlier.turn(.{ .text = @constCast("one") });
    try s.prepareTurn(&turn);
    try s.commitTurn(turn, language);
    const first = try turnLines(a, t.store.manager, s.id());
    try testing.expectEqual(@as(usize, 0), countCaptureLines(first, capture_start_b) + countCaptureLines(first, capture_end_b));
    const two: types.UserTurn = .{ .text = @constCast("two") };
    try s.appendProgress(two, .{}, .{});
    try s.commitTurnWithCaptures(.{ .assistant = .{ .user = two, .assistant = @constCast("2") } }, language, next);
    const newest = newestTurn(try turnLines(a, t.store.manager, s.id()));
    try testing.expectEqual(@as(usize, 1), countCaptureLines(newest, capture_start_b));
    try testing.expectEqual(@as(usize, 1), countCaptureLines(newest, capture_end_b));
    try testing.expectEqual(@as(usize, 0), try countItems(t.store.manager, s.id(), superseded_type));
}

test "workspace capture: a plain commit of an earlier turn supersedes the next turn's open turn instead of taking its start" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var model = "m".*;
    const language = types.ConversationLanguage.default();
    const s = try Session.create(a, &t.store, "/w", .app, testSeed(&model));
    defer s.close();
    const next = s.beginCaptureTurn();
    try testing.expect(!try s.saveWorkspaceCapture(next, capture_start_b, .start));
    try s.beginTurn();
    try s.commitTurn(assistantTurn("earlier", "e"), language);
    const two: types.UserTurn = .{ .text = @constCast("two") };
    try s.appendProgress(two, .{}, .{});
    try testing.expect(!try s.saveWorkspaceCapture(next, capture_end_b, .end));
    try s.commitTurnWithCaptures(.{ .assistant = .{ .user = two, .assistant = @constCast("2") } }, language, next);
    try expectLines(&.{
        "turn_started",
        "capture " ++ capture_start_b,
        "item superseded",
        "turn_interrupted failed",
        "turn_started",
        "item user",
        "item assistant",
        "item turn_end",
        "turn_committed",
        "turn_started",
        "capture " ++ capture_start_b,
        "item user",
        "item assistant",
        "item turn_end",
        "capture " ++ capture_end_b,
        "turn_committed",
    }, try turnLines(a, t.store.manager, s.id()));
}

test "workspace capture: a late commit of a kept ended turn supersedes the next turn's open turn instead of taking its start" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var model = "m".*;
    const language = types.ConversationLanguage.default();
    const s = try Session.create(a, &t.store, "/w", .app, testSeed(&model));
    defer s.close();
    const first = s.beginCaptureTurn();
    try testing.expect(!try s.saveWorkspaceCapture(first, capture_end_a, .end));
    const second = s.beginCaptureTurnKeeping(first);
    try testing.expect(!try s.saveWorkspaceCapture(second, capture_start_b, .start));
    try s.beginTurn();
    try s.commitTurnWithCaptures(assistantTurn("one", "1"), language, first);
    const two: types.UserTurn = .{ .text = @constCast("two") };
    try s.appendProgress(two, .{}, .{});
    try testing.expect(!try s.saveWorkspaceCapture(second, capture_end_b, .end));
    try s.commitTurnWithCaptures(.{ .assistant = .{ .user = two, .assistant = @constCast("2") } }, language, second);
    try expectLines(&.{
        "turn_started",
        "capture " ++ capture_start_b,
        "item superseded",
        "turn_interrupted failed",
        "turn_started",
        "item user",
        "item assistant",
        "item turn_end",
        "capture " ++ capture_end_a,
        "turn_committed",
        "turn_started",
        "capture " ++ capture_start_b,
        "item user",
        "item assistant",
        "item turn_end",
        "capture " ++ capture_end_b,
        "turn_committed",
    }, try turnLines(a, t.store.manager, s.id()));
    try testing.expectEqual(@as(usize, 0), s.captures.items.len);
}

test "workspace capture: a turn prepareTurn opened for a kept ended turn stays that turn's, so the next turn's start waits" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var model = "m".*;
    const language = types.ConversationLanguage.default();
    const s = try Session.create(a, &t.store, "/w", .app, testSeed(&model));
    defer s.close();
    const first = s.beginCaptureTurn();
    try testing.expect(!try s.saveWorkspaceCapture(first, capture_end_a, .end));
    var with_result: TurnWithResult = .{};
    var prepared = with_result.turn(.{ .text = @constCast("one") });
    try s.prepareTurn(&prepared);
    const second = s.beginCaptureTurnKeeping(first);
    try testing.expect(!try s.saveWorkspaceCapture(second, capture_start_b, .start));
    try s.commitTurnWithCaptures(prepared, language, first);
    const two: types.UserTurn = .{ .text = @constCast("two") };
    try s.appendProgress(two, .{}, .{});
    try testing.expect(!try s.saveWorkspaceCapture(second, capture_end_b, .end));
    try s.commitTurnWithCaptures(.{ .assistant = .{ .user = two, .assistant = @constCast("2") } }, language, second);
    try expectLines(&.{
        "turn_started",
        "item user",
        "item tool_call",
        "item tool_result",
        "item assistant",
        "item turn_end",
        "capture " ++ capture_end_a,
        "turn_committed",
        "turn_started",
        "capture " ++ capture_start_b,
        "item user",
        "item assistant",
        "item turn_end",
        "capture " ++ capture_end_b,
        "turn_committed",
    }, try turnLines(a, t.store.manager, s.id()));
    try testing.expectEqual(@as(usize, 0), s.captures.items.len);
}

test "workspace capture: a retried commit of the same turn writes its captures once and supersedes nothing" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var model = "m".*;
    const language = types.ConversationLanguage.default();
    const one: types.UserTurn = .{ .text = @constCast("one") };
    var extra: usize = 0;
    var failures: usize = 0;
    while (true) : (extra += 1) {
        var failing = std.testing.FailingAllocator.init(testing_allocator.no_resize, .{});
        const s = try Session.create(failing.allocator(), &t.store, "/w", .app, testSeed(&model));
        defer s.close();
        const token = s.beginCaptureTurn();
        try testing.expect(!try s.saveWorkspaceCapture(token, capture_start_a, .start));
        try s.appendProgress(one, .{}, .{});
        try testing.expect(!try s.saveWorkspaceCapture(token, capture_end_a, .end));
        const final: types.HistoryTurn = .{ .assistant = .{ .user = one, .assistant = @constCast("done") } };
        failing.fail_index = failing.alloc_index + extra;
        const result = s.commitTurnWithCaptures(final, language, token);
        failing.fail_index = std.math.maxInt(usize);
        if (result) |_| {} else |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            failures += 1;
            try s.commitTurnWithCaptures(final, language, token);
        }
        const lines = try turnLines(a, t.store.manager, s.id());
        try testing.expectEqual(@as(usize, 1), countCaptureLines(lines, capture_start_a));
        try testing.expectEqual(@as(usize, 1), countCaptureLines(lines, capture_end_a));
        try testing.expectEqual(@as(usize, 0), try countItems(t.store.manager, s.id(), superseded_type));
        try testing.expectError(error.WorkspaceCaptureTurnClosed, s.saveWorkspaceCapture(token, capture_end_b, .end));
        if (result) |_| break else |_| {}
    }
    try testing.expect(failures > 0);
}

fn leaveStaleTurn(s: *Session, failing: *std.testing.FailingAllocator) !void {
    const one: types.UserTurn = .{ .text = @constCast("one") };
    var extra: usize = 0;
    while (true) : (extra += 1) {
        const token = s.beginCaptureTurn();
        if (s.turn_open and s.turn_stale) return;
        try testing.expect(!try s.saveWorkspaceCapture(token, capture_start_a, .start));
        if (!s.turn_open) try s.appendProgress(one, .{}, .{});
        failing.fail_index = failing.alloc_index + extra;
        const result = s.commitTurnWithCaptures(.{ .assistant = .{ .user = one, .assistant = @constCast("done") } }, types.ConversationLanguage.default(), token);
        failing.fail_index = std.math.maxInt(usize);
        if (result) |_| return error.TestUnexpectedResult else |_| {}
    }
}

test "workspace capture: a recovery record is not saved into a failed turn left open" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var model = "m".*;
    var failing = std.testing.FailingAllocator.init(testing_allocator.no_resize, .{});
    const s = try Session.create(failing.allocator(), &t.store, "/w", .app, testSeed(&model));
    defer s.close();
    try leaveStaleTurn(s, &failing);
    try testing.expect(!try s.saveRecovery(.{ .save = .{ .record = @splat(7) } }));
    try s.appendProgressWithRecord(.{ .text = @constCast("two") }, .{}, null, .{}, .{ .save = .{ .record = @splat(7) } });
    try testing.expectEqual(@as(usize, 1), try countItems(t.store.manager, s.id(), superseded_type));
    try testing.expect(s.turn_open and !s.turn_stale);
}

test "workspace capture: close supersedes a failed turn left open, so readers drop it with its captures" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var model = "m".*;
    var failing = std.testing.FailingAllocator.init(testing_allocator.no_resize, .{});
    const s = try Session.create(failing.allocator(), &t.store, "/w", .app, testSeed(&model));
    const id = try arena.allocator().dupe(u8, s.id());
    leaveStaleTurn(s, &failing) catch |err| {
        s.close();
        return err;
    };
    s.close();
    try testing.expectEqual(@as(usize, 1), try countItems(t.store.manager, id, superseded_type));
}

test "workspace capture: a start for the next token waits while an earlier token's turn is still open" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var model = "m".*;
    const language = types.ConversationLanguage.default();
    const s = try Session.create(testing.allocator, &t.store, "/w", .app, testSeed(&model));
    defer s.close();
    const one: types.UserTurn = .{ .text = @constCast("one") };
    const two: types.UserTurn = .{ .text = @constCast("two") };
    _ = s.beginCaptureTurn();
    try s.appendProgress(one, .{}, .{});
    const next = s.beginCaptureTurn();
    try testing.expect(!try s.saveWorkspaceCapture(next, capture_start_b, .start));
    try s.commitTurn(.{ .assistant = .{ .user = one, .assistant = @constCast("1") } }, language);
    try testing.expectEqual(@as(usize, 0), countCaptureLines(try turnLines(a, t.store.manager, s.id()), capture_start_b));
    try s.appendProgress(two, .{}, .{});
    try s.commitTurnWithCaptures(.{ .assistant = .{ .user = two, .assistant = @constCast("2") } }, language, next);
    try testing.expectEqual(@as(usize, 1), countCaptureLines(newestTurn(try turnLines(a, t.store.manager, s.id())), capture_start_b));
}

test "workspace capture: a start already in a committed turn never marks a later turn stale" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var model = "m".*;
    const language = types.ConversationLanguage.default();
    const s = try Session.create(a, &t.store, "/w", .app, testSeed(&model));
    defer s.close();
    const one: types.UserTurn = .{ .text = @constCast("one") };
    const token = s.beginCaptureTurn();
    try testing.expect(!try s.saveWorkspaceCapture(token, capture_start_a, .start));
    try s.appendProgress(one, .{}, .{});
    try s.commitTurn(.{ .assistant = .{ .user = one, .assistant = @constCast("1") } }, language);
    var earlier = TurnWithResult{};
    var turn = earlier.turn(.{ .text = @constCast("two") });
    try s.prepareTurn(&turn);
    _ = s.beginCaptureTurn();
    try testing.expect(!s.turn_stale);
    try s.commitTurn(turn, language);
    try testing.expectEqual(@as(usize, 0), try countItems(t.store.manager, s.id(), superseded_type));
}

test "workspace capture: a compaction never keeps from a failed turn left open" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var model = "m".*;
    var failing = std.testing.FailingAllocator.init(testing_allocator.no_resize, .{});
    const s = try Session.create(failing.allocator(), &t.store, "/w", .app, testSeed(&model));
    defer s.close();
    try leaveStaleTurn(s, &failing);
    var summary = "summary".*;
    try s.commitCompaction(.{ .summary = &summary, .removed_turn_count = 0, .compaction_count = 1 }, true, .{ .turns = s.turn_numbers.items.len, .tool_steps = 1 });
    try testing.expectEqual(@as(?u64, null), s.trim.turn);
}

test "workspace capture: a payload that is not one JSON object, or too large for a line, is refused" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var model = "m".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .app, testSeed(&model));
    defer s.close();
    const invalid = [_][]const u8{
        "",
        "[1,2]",
        "\"text\"",
        "null",
        "{",
        "{}{}",
        " {}",
        "{} ",
        "{\n\"a\":1}",
        "{\"a\":1}\r",
        "{\"a\":\"\xff\"}",
    };
    for ([_]bool{ false, true }) |open| {
        if (open) try s.appendProgress(.{ .text = @constCast("go") }, .{}, .{});
        for (invalid) |payload| {
            try testing.expectError(error.InvalidWorkspaceCapture, saveCapture(s, payload, .start));
            try testing.expectError(error.InvalidWorkspaceCapture, saveCapture(s, payload, .end));
        }
    }
    const largest = try objectOfLength(a, max_workspace_capture_bytes);
    const too_large = try objectOfLength(a, max_workspace_capture_bytes + 1);
    try testing.expectError(error.WorkspaceCaptureTooLarge, saveCapture(s, too_large, .start));
    try testing.expectError(error.WorkspaceCaptureTooLarge, saveCapture(s, too_large, .end));
    try testing.expectEqual(@as(usize, 0), s.captures.items.len);
    try testing.expectEqual(@as(usize, 0), try countItems(t.store.manager, s.id(), workspace_capture_type));
    try testing.expect(try saveCapture(s, largest, .start));
    var page = try t.store.manager.read(testing.allocator, s.id(), .end, .backward, 4);
    defer page.deinit();
    const piece = for (page.entries) |entry| {
        const body = entry.body orelse continue;
        if (body == .item) break body.item;
    } else return error.TestUnexpectedResult;
    try testing.expectEqualStrings(workspace_capture_type, piece.type);
    try testing.expectEqualStrings(largest, piece.data);
    try testing.expectEqual(@as(usize, 0), piece.blobs.len);
}

test "workspace capture: a crash between start and end leaves the start without an end or a made-up close" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var model = "m".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .app, testSeed(&model));
    try s.commitTurn(assistantTurn("first", "1"), types.ConversationLanguage.default());
    try s.appendProgress(.{ .text = @constCast("second") }, .{}, .{});
    try testing.expect(try saveCapture(s, capture_start_a, .start));
    try testing.expect(!try saveCapture(s, capture_end_a, .end));
    const id = try a.dupe(u8, s.id());
    crashSession(s);

    const r = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .app);
    defer r.close();
    try expectLines(&.{
        "turn_started",
        "item user",
        "item assistant",
        "item turn_end",
        "turn_committed",
        "turn_started",
        "item user",
        "capture " ++ capture_start_a,
        "turn_interrupted crash",
    }, try turnLines(a, t.store.manager, id));
    var restored = try r.restore(testing.allocator);
    defer restored.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 2), restored.history.len);
    try testing.expectEqualStrings("second", restored.history[1].interrupted.user.text);
}

test "workspace capture: a start held for a turn not on disk is lost to a crash, and nothing stands in for it" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var model = "m".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .app, testSeed(&model));
    try s.commitTurn(assistantTurn("first", "1"), types.ConversationLanguage.default());
    const before = try turnLines(a, t.store.manager, s.id());
    try testing.expect(!try saveCapture(s, capture_start_a, .start));
    const id = try a.dupe(u8, s.id());
    crashSession(s);

    const r = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .app);
    try expectLines(before, try turnLines(a, t.store.manager, id));
    try testing.expect(!try saveCapture(r, capture_start_b, .start));
    r.close();
    try expectLines(before, try turnLines(a, t.store.manager, id));

    const fresh = try Session.create(testing.allocator, &t.store, "/w", .app, testSeed(&model));
    try testing.expect(!try saveCapture(fresh, capture_start_a, .start));
    const fresh_id = try a.dupe(u8, fresh.id());
    crashSession(fresh);
    try testing.expectError(error.NotFound, t.store.manager.read(testing.allocator, fresh_id, .start, .forward, 1));
}

test "workspace capture: running out of memory saves a capture whole or not at all" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var model = "m".*;
    var failing = std.testing.FailingAllocator.init(testing_allocator.no_resize, .{});
    const s = try Session.create(failing.allocator(), &t.store, "/w", .app, testSeed(&model));
    defer s.close();
    try s.commitTurn(assistantTurn("first", "1"), types.ConversationLanguage.default());
    const Sweep = struct {
        fn capture(f: *std.testing.FailingAllocator, session: *Session, payload: []const u8, place: Session.CapturePlace) !bool {
            var extra: usize = 0;
            while (true) : (extra += 1) {
                const held = session.captures.items.len;
                const on_disk = try countItems(session.store.manager, session.id(), workspace_capture_type);
                f.fail_index = f.alloc_index + extra;
                const result = saveCapture(session, payload, place);
                f.fail_index = std.math.maxInt(usize);
                if (result) |written| return written else |err| {
                    try testing.expectEqual(error.OutOfMemory, err);
                    try testing.expectEqual(held, session.captures.items.len);
                    try testing.expectEqual(on_disk, try countItems(session.store.manager, session.id(), workspace_capture_type));
                }
            }
        }

        fn begin(f: *std.testing.FailingAllocator, session: *Session) !void {
            var extra: usize = 0;
            while (true) : (extra += 1) {
                const on_disk = try countItems(session.store.manager, session.id(), workspace_capture_type);
                f.fail_index = f.alloc_index + extra;
                const result = session.beginTurn();
                f.fail_index = std.math.maxInt(usize);
                if (result) |_| return else |err| {
                    try testing.expectEqual(error.OutOfMemory, err);
                    try testing.expect(!session.turn_open);
                    try testing.expectEqual(on_disk, try countItems(session.store.manager, session.id(), workspace_capture_type));
                }
            }
        }
    };
    try testing.expect(!try Sweep.capture(&failing, s, capture_start_a, .start));
    try Sweep.begin(&failing, s);
    try testing.expect(try Sweep.capture(&failing, s, capture_start_b, .start));
    try testing.expect(!try Sweep.capture(&failing, s, capture_end_a, .end));
    try commitCaptured(s, assistantTurn("second", "2"), types.ConversationLanguage.default());
    try expectLines(&.{
        "turn_started",
        "item user",
        "item assistant",
        "item turn_end",
        "turn_committed",
        "turn_started",
        "capture " ++ capture_start_a,
        "capture " ++ capture_start_b,
        "item user",
        "item assistant",
        "item turn_end",
        "capture " ++ capture_end_a,
        "turn_committed",
    }, try turnLines(a, t.store.manager, s.id()));
    try testing.expectEqual(@as(usize, 0), s.captures.items.len);
}

test "a session with no interrupted turn has nothing to resume" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var model = "m".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .app, testSeed(&model));
    defer s.close();
    try testing.expectEqual(@as(?Session.InterruptedRequest, null), try s.interruptedRequest());
}

test "a dropped open turn leaves no history entry and nothing to resume" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var model = "m".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .app, testSeed(&model));
    try s.commitTurn(.{ .assistant = .{ .user = .{ .text = @constCast("kept") }, .assistant = @constCast("done") } }, types.ConversationLanguage.default());
    try s.appendProgress(.{ .text = @constCast("refused") }, .{}, .{});
    try s.dropOpenTurn("dropped_failure");
    try s.dropOpenTurn("dropped_failure");
    try testing.expectEqual(@as(usize, 1), try countItems(t.store.manager, s.id(), superseded_type));
    const id = try testing.allocator.dupe(u8, s.id());
    defer testing.allocator.free(id);
    s.close();

    const r = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .app);
    defer r.close();
    var restored = try r.restore(testing.allocator);
    defer restored.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), restored.history.len);
    try testing.expectEqualStrings("kept", restored.history[0].assistant.user.text);
    try testing.expectEqual(@as(?Session.InterruptedRequest, null), try r.interruptedRequest());
}

test "a dropped open turn discards its held workspace captures, so the next turn writes none of them" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var model = "m".*;
    const user: types.UserTurn = .{ .text = @constCast("work") };
    const s = try Session.create(testing.allocator, &t.store, "/w", .app, testSeed(&model));
    errdefer s.close();
    const dropped = s.beginCaptureTurn();
    try testing.expect(!try s.saveWorkspaceCapture(dropped, capture_start_a, .start));
    try s.beginTurn();
    try s.appendProgress(user, .{}, .{});
    try testing.expect(!try s.saveWorkspaceCapture(dropped, capture_end_a, .end));
    try s.dropOpenTurn("dropped_failure");
    try testing.expectEqual(@as(usize, 0), s.captures.items.len);

    try s.beginTurn();
    try s.appendProgress(.{ .text = @constCast("next") }, .{}, .{});
    try commitCaptured(s, assistantTurn("next", "2"), types.ConversationLanguage.default());
    const id = try testing.allocator.dupe(u8, s.id());
    defer testing.allocator.free(id);
    s.close();

    const lines = try turnLines(a, t.store.manager, id);
    try testing.expectEqual(@as(usize, 1), try countItems(t.store.manager, id, superseded_type));
    try expectLines(&.{
        "turn_started",
        "item user",
        "item assistant",
        "item turn_end",
        "turn_committed",
    }, newestTurn(lines));
}

test "a dropped open turn traces the captures it wrote and the ones it held" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    const trace_path = try testing.allocator.print("{s}/trace.log", .{t.home});
    defer testing.allocator.free(trace_path);
    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(testing.allocator, trace_path, "session");

    var model = "m".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .app, testSeed(&model));
    defer s.close();
    const dropped = s.beginCaptureTurn();
    try testing.expect(!try s.saveWorkspaceCapture(dropped, capture_start_a, .start));
    try s.beginTurn();
    try s.appendProgress(.{ .text = @constCast("work") }, .{}, .{});
    try testing.expect(!try s.saveWorkspaceCapture(dropped, capture_end_a, .end));
    try s.dropOpenTurn("dropped_failure");

    var trace_file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), trace_path, .{});
    defer trace_file.close(io_mod.getIo());
    const trace = try io_mod.readFileToEnd(testing.allocator, &trace_file, 64 * 1024);
    defer testing.allocator.free(trace);
    try testing.expect(std.mem.find(u8, trace, "reason=dropped_turn held=1 written=1\n") != null);
}

fn historyJsonOf(s: *Session, a: Allocator) ![]u8 {
    var restored = try s.restore(testing.allocator);
    defer restored.deinit(testing.allocator);
    return historyJson(a, restored.history);
}

fn resumedHistoryJson(t: *TestHome, a: Allocator, id: []const u8) ![]u8 {
    const r = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .app);
    defer r.close();
    return historyJsonOf(r, a);
}

test "a dropped open continuation keeps the restored history, leaves the stopped turn for a retry, and the next turn writes no continuation marker" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const user: types.UserTurn = .{ .text = @constCast("work") };
    var model = "m".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .app, testSeed(&model));
    try s.appendProgress(user, .{ .tool_steps = try stepsUpTo(a, 1) }, .{});
    try testing.expect(try s.markYielded());
    const id = try testing.allocator.dupe(u8, s.id());
    defer testing.allocator.free(id);
    s.close();
    const before = try resumedHistoryJson(&t, a, id);

    const c = try resumeContinuing(&t, id);
    errdefer c.close();
    try c.appendProgress(user, .{ .tool_steps = try stepsUpTo(a, 2) }, .{});
    try c.dropOpenTurn("dropped_failure");
    try testing.expect(!c.continues_yielded);
    try testing.expect((try c.interruptedRequest()).?.yielded);
    try testing.expectEqualStrings(before, try historyJsonOf(c, a));
    const markers = try countItems(t.store.manager, id, continued_type);

    try c.beginTurn();
    try c.appendProgress(.{ .text = @constCast("next") }, .{}, .{});
    try c.commitTurn(assistantTurn("next", "2"), types.ConversationLanguage.default());
    c.close();
    try testing.expectEqual(markers, try countItems(t.store.manager, id, continued_type));
}

test "a crash while a tool runs keeps the text of the message that issued it (D51)" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var model = "m".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .ask, testSeed(&model));
    const user: types.UserTurn = .{ .text = @constCast("build it") };
    const call: types.ToolCall = .{ .id = "call_1", .name = "bash", .arguments_json = "{\"command\":\"bash build.sh\"}" };
    const plan = "It makes .build and prints forty steps. Running it now.";
    try s.appendProgress(user, .{}, .{ .calls = &.{call}, .assistant = plan });
    try s.appendProgress(user, .{}, .{ .calls = &.{call}, .assistant = plan });
    const id = try testing.allocator.dupe(u8, s.id());
    defer testing.allocator.free(id);
    try testing.expectEqual(@as(usize, 1), try countItems(t.store.manager, id, running_assistant_type));
    try testing.expectEqual(@as(usize, 1), try countItems(t.store.manager, id, running_type));
    s.close();

    const r = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .ask);
    defer r.close();
    var restored = try r.restore(testing.allocator);
    defer restored.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), restored.history.len);
    const turn = restored.history[0].interrupted;
    try testing.expectEqual(@as(usize, 1), turn.execution.tool_steps.len);
    const step = turn.execution.tool_steps[0];
    try testing.expectEqualStrings(plan, step.assistant.?);
    try testing.expectEqualStrings("call_1", step.tool_calls[0].id);
    try testing.expectEqualStrings(unfinished_tool_output, step.tool_results[0].output);
}

test "text an earlier step finished with never lands on a later running step without text (D51)" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var model = "m".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .ask, testSeed(&model));
    const user: types.UserTurn = .{ .text = @constCast("two steps") };
    const first: types.ToolCall = .{ .id = "call-1", .name = "shell", .arguments_json = "{}" };
    const second: types.ToolCall = .{ .id = "call-2", .name = "bash", .arguments_json = "{\"command\":\"sleep 9\"}" };
    try s.appendProgress(user, .{}, .{ .calls = &.{first}, .assistant = "plan A" });
    var results = [_]types.PersistedToolResult{.{
        .tool_call_id = @constCast("call-1"),
        .tool_name = @constCast("shell"),
        .status = .success,
        .output = @constCast("listed"),
        .output_bytes = 6,
        .stored_output_bytes = 6,
    }};
    var steps: [1]types.ToolExecutionStep = undefined;
    const turn = toolTurn("two steps", &results, &steps);
    steps[0].assistant = @constCast("plan A");
    try s.appendProgress(user, turn.assistant.execution, .{ .calls = &.{second} });
    const id = try testing.allocator.dupe(u8, s.id());
    defer testing.allocator.free(id);
    try testing.expectEqual(@as(usize, 1), try countItems(t.store.manager, id, running_assistant_type));
    s.close();

    const r = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .ask);
    defer r.close();
    var restored = try r.restore(testing.allocator);
    defer restored.deinit(testing.allocator);
    const interrupted = restored.history[0].interrupted;
    try testing.expectEqual(@as(usize, 2), interrupted.execution.tool_steps.len);
    try testing.expectEqualStrings("plan A", interrupted.execution.tool_steps[0].assistant.?);
    try testing.expectEqual(types.PersistedToolStatus.success, interrupted.execution.tool_steps[0].tool_results[0].status);
    const repaired = interrupted.execution.tool_steps[1];
    try testing.expectEqual(@as(?[]u8, null), repaired.assistant);
    try testing.expectEqualStrings("call-2", repaired.tool_calls[0].id);
    try testing.expectEqualStrings(unfinished_tool_output, repaired.tool_results[0].output);
}

test "a crash answers only the running calls its turn does not already hold" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const user_piece = try encodePiece(a, .{ .user = .{ .text = "two tools" } });
    const first = try encodePiece(a, .{ .tool_call = .{ .call_id = "call_1", .tool_name = "bash", .arguments_json = "{}" } });
    const second = try encodePiece(a, .{ .tool_call = .{ .call_id = "call_2", .tool_name = "read_file", .arguments_json = "{\"path\":\"a\"}" } });
    const imported = try t.store.manager.openImport(.{ .id = "1786460757753-tools", .workspace = "/w", .host = .ask, .created_ms = 1000 });
    _ = try imported.appendAt(&.{
        .turn_started,
        .{ .item = .{ .type = "user", .data = user_piece } },
        .{ .item = .{ .type = running_type, .data = first } },
        .{ .item = .{ .type = running_type, .data = second } },
        .{ .item = .{ .type = "tool_call", .data = first } },
        .{ .turn_interrupted = .crash },
    }, 2000);
    try imported.publishImport();
    imported.release();

    const r = try Session.resumeSession(testing.allocator, &t.store, .{ .id = "1786460757753-tools" }, "/w", .ask);
    defer r.close();
    var restored = try r.restore(testing.allocator);
    defer restored.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), restored.history.len);
    const turn = restored.history[0].interrupted;
    try testing.expectEqual(types.InterruptedTerminalReason.failed, turn.terminal_reason);
    try testing.expectEqualStrings("call_1", turn.tool_call.?.id);
    try testing.expectEqual(@as(usize, 1), turn.execution.tool_steps.len);
    const step = turn.execution.tool_steps[0];
    try testing.expectEqual(@as(usize, 1), step.tool_calls.len);
    try testing.expectEqualStrings("call_2", step.tool_calls[0].id);
    try testing.expectEqualStrings("call_2", step.tool_results[0].tool_call_id);
    try testing.expectEqualStrings(unfinished_tool_output, step.tool_results[0].output);
}

fn nestedRunningPiece(alloc: Allocator, call_id: []const u8, depth: usize) ![]u8 {
    const opening = try alloc.alloc(u8, depth - 1);
    @memset(opening, '[');
    const closing = try alloc.alloc(u8, depth - 1);
    @memset(closing, ']');
    return alloc.print("{{\"call_id\":\"{s}\",\"tool_name\":\"read_file\",\"arguments_json\":\"{{\\\"nest\\\":{s}{s}}}\"}}", .{ call_id, opening, closing });
}

test "a crash answers a running call saved past the stringify limit as malformed JSON" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const user_piece = try encodePiece(a, .{ .user = .{ .text = "deep call" } });
    const deep_piece = try nestedRunningPiece(a, "call_deep", 257);
    const imported = try t.store.manager.openImport(.{ .id = "1786460757753-deep", .workspace = "/w", .host = .ask, .created_ms = 1000 });
    _ = try imported.appendAt(&.{
        .turn_started,
        .{ .item = .{ .type = "user", .data = user_piece } },
        .{ .item = .{ .type = running_type, .data = deep_piece } },
        .{ .turn_interrupted = .crash },
    }, 2000);
    try imported.publishImport();
    imported.release();

    const r = try Session.resumeSession(testing.allocator, &t.store, .{ .id = "1786460757753-deep" }, "/w", .ask);
    defer r.close();
    var restored = try r.restore(testing.allocator);
    defer restored.deinit(testing.allocator);
    const turn = restored.history[0].interrupted;
    const call = turn.execution.tool_steps[0].tool_calls[0];
    try testing.expectEqualStrings("call_deep", call.id);
    try testing.expectEqualStrings("{}", call.arguments_json);
    try testing.expectEqual(types.ToolArgumentIntegrity.malformed_json, call.argument_integrity);
}

fn countTitleSets(manager: *sm.Manager, id: []const u8) !usize {
    var page = try manager.read(testing.allocator, id, .start, .forward, 1000);
    defer page.deinit();
    var n: usize = 0;
    for (page.entries) |entry| {
        const body = entry.body orelse continue;
        if (body == .set and body.set.key == .title) n += 1;
    }
    return n;
}

fn storedTitle(s: *Session) !?[]u8 {
    const shown = try s.info(testing.allocator);
    return shown.title;
}

fn commitPrompt(s: *Session, prompt: []const u8) !void {
    try s.commitTurn(.{ .assistant = .{ .user = .{ .text = @constCast(prompt) }, .assistant = @constCast("ok") } }, types.ConversationLanguage.default());
}

fn lineCount(manager: *sm.Manager, id: []const u8) !usize {
    var page = try manager.read(testing.allocator, id, .start, .forward, 1000);
    defer page.deinit();
    return page.entries.len;
}

test "fork points list every turn's prompt, an interrupted one included (D58)" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var model = "m".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .app, testSeed(&model));
    defer s.close();
    try commitPrompt(s, "first");
    try s.commitTurn(.{ .interrupted = .{ .user = .{ .text = @constCast("second") }, .terminal_reason = .cancelled } }, types.ConversationLanguage.default());
    try commitPrompt(s, "third\nwith a second line");
    const points = try s.forkPoints(testing.allocator);
    defer Session.freeForkPoints(testing.allocator, points);
    try testing.expectEqual(@as(usize, 3), points.len);
    try testing.expectEqualStrings("first", points[0].prompt);
    try testing.expectEqualStrings("second", points[1].prompt);
    try testing.expectEqualStrings("third\nwith a second line", points[2].prompt);
    try testing.expect(points[0].turn < points[1].turn and points[1].turn < points[2].turn);
}

test "fork points leave out turns a subagent's report or message opened, also after a resume (D103)" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var model = "m".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .app, testSeed(&model));
    try commitPrompt(s, "first");
    const report: types.UserTurn = .{ .text = @constCast(agent_frame.report_header ++ "{\"agent\":\"reviewer\"}\n"), .author = .child };
    try s.commitTurn(.{ .assistant = .{ .user = report, .assistant = @constCast("noted") } }, types.ConversationLanguage.default());
    const message: types.UserTurn = .{ .text = @constCast(agent_frame.message_header ++ "{\"agent\":\"reviewer\"}\n"), .author = .child };
    try s.commitTurn(.{ .interrupted = .{ .user = message, .terminal_reason = .cancelled } }, types.ConversationLanguage.default());
    try commitPrompt(s, "second");

    const live = try s.forkPoints(testing.allocator);
    defer Session.freeForkPoints(testing.allocator, live);
    try testing.expectEqual(@as(usize, 2), live.len);
    try testing.expectEqualStrings("first", live[0].prompt);
    try testing.expectEqualStrings("second", live[1].prompt);
    try testing.expect(live[1].turn > live[0].turn + 2);

    const id = try testing.allocator.dupe(u8, s.id());
    defer testing.allocator.free(id);
    s.close();
    const r = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .app);
    defer r.close();
    const resumed = try r.forkPoints(testing.allocator);
    defer Session.freeForkPoints(testing.allocator, resumed);
    try testing.expectEqual(@as(usize, 2), resumed.len);
    try testing.expectEqual(live[0].turn, resumed[0].turn);
    try testing.expectEqual(live[1].turn, resumed[1].turn);
}

test "a fork holds the turns before its prompt under a new id and leaves the source as it was (D58)" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var model = "m".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .app, testSeed(&model));
    defer s.close();
    try commitPrompt(s, "first");
    try commitPrompt(s, "second");
    try commitPrompt(s, "third");
    const source_lines = try lineCount(t.store.manager, s.id());
    const points = try s.forkPoints(testing.allocator);
    defer Session.freeForkPoints(testing.allocator, points);

    const copy = try s.fork(testing.allocator, .{ .before_turn = points[2].turn, .workspace = "/w", .host = .app, .title = "Plan" });
    defer copy.close();
    try testing.expect(!std.mem.eql(u8, s.id(), copy.id()));
    try testing.expectEqual(source_lines, try lineCount(t.store.manager, s.id()));
    var restored = try copy.restore(testing.allocator);
    defer restored.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 2), restored.history.len);
    try testing.expectEqualStrings("second", restored.history[1].assistant.user.text);
    try testing.expectEqualStrings("Plan (fork)", restored.title.?);
    try commitPrompt(copy, "a different third");
    try testing.expectEqual(source_lines, try lineCount(t.store.manager, s.id()));
}

test "a fork of a fork keeps one fork mark, and a fork before the first prompt is empty (D58)" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var model = "m".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .app, testSeed(&model));
    defer s.close();
    try commitPrompt(s, "first");
    const points = try s.forkPoints(testing.allocator);
    defer Session.freeForkPoints(testing.allocator, points);
    const copy = try s.fork(testing.allocator, .{ .before_turn = points[0].turn, .workspace = "/w", .host = .app, .title = "Plan (fork)" });
    defer copy.close();
    var restored = try copy.restore(testing.allocator);
    defer restored.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 0), restored.history.len);
    try testing.expectEqualStrings("Plan (fork)", restored.title.?);
    try testing.expectError(error.InvalidForkPoint, s.fork(testing.allocator, .{ .before_turn = 0, .workspace = "/w", .host = .app }));
}

test "a session whose first turn never ended takes its first prompt as title at its next turn end (D52)" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var model = "m".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .ask, testSeed(&model));
    try s.appendProgress(.{ .text = @constCast("Why is the sky orange at dusk?") }, .{}, .{});
    const id = try testing.allocator.dupe(u8, s.id());
    defer testing.allocator.free(id);
    s.close();
    try testing.expectEqual(@as(usize, 0), try countTitleSets(t.store.manager, id));

    const r = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .ask);
    defer r.close();
    var restored = try r.restore(testing.allocator);
    defer restored.deinit(testing.allocator);
    try testing.expect(restored.title == null);
    try testing.expect(restored.history[0] == .interrupted);
    try r.commitTurn(.{ .assistant = .{ .user = .{ .text = @constCast("next") }, .assistant = @constCast("ok") } }, types.ConversationLanguage.default());
    const title = (try storedTitle(r)) orelse return error.TestExpectedTitle;
    defer testing.allocator.free(title);
    try testing.expectEqualStrings("Why is the sky orange at dusk?", title);
    try r.commitTurn(.{ .assistant = .{ .user = .{ .text = @constCast("again") }, .assistant = @constCast("ok") } }, types.ConversationLanguage.default());
    try testing.expectEqual(@as(usize, 1), try countTitleSets(t.store.manager, id));
}

test "a resumed session keeps the title it has (D52)" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var model = "m".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .ask, testSeed(&model));
    try s.commitTurn(.{ .assistant = .{ .user = .{ .text = @constCast("First question") }, .assistant = @constCast("ok") } }, types.ConversationLanguage.default());
    try s.rename("Mine");
    const id = try testing.allocator.dupe(u8, s.id());
    defer testing.allocator.free(id);
    s.close();
    try testing.expectEqual(@as(usize, 2), try countTitleSets(t.store.manager, id));

    const r = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .ask);
    defer r.close();
    var restored = try r.restore(testing.allocator);
    defer restored.deinit(testing.allocator);
    try r.commitTurn(.{ .assistant = .{ .user = .{ .text = @constCast("Second question") }, .assistant = @constCast("ok") } }, types.ConversationLanguage.default());
    const title = (try storedTitle(r)) orelse return error.TestExpectedTitle;
    defer testing.allocator.free(title);
    try testing.expectEqualStrings("Mine", title);
    try testing.expectEqual(@as(usize, 2), try countTitleSets(t.store.manager, id));
}

test "a finished turn keeps no trace of its running calls" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var model = "m".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .ask, testSeed(&model));
    const user: types.UserTurn = .{ .text = @constCast("asked") };
    const call: types.ToolCall = .{ .id = "call_9", .name = "bash", .arguments_json = "{}" };
    try s.appendProgress(user, .{}, .{ .calls = &.{call} });
    try s.commitTurn(.{ .assistant = .{ .user = user, .assistant = @constCast("answered") } }, types.ConversationLanguage.default());
    try testing.expectEqual(@as(usize, 0), s.running.items.len);
    const id = try testing.allocator.dupe(u8, s.id());
    defer testing.allocator.free(id);
    s.close();

    const r = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .ask);
    defer r.close();
    var restored = try r.restore(testing.allocator);
    defer restored.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), restored.history.len);
    try testing.expectEqualStrings("answered", restored.history[0].assistant.assistant);
    try testing.expectEqual(@as(usize, 0), restored.history[0].assistant.execution.tool_steps.len);
}

test "the history splits into compaction cycles that Ctrl+O reads one at a time" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var model = "m".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .ask, testSeed(&model));
    defer s.close();
    const language = types.ConversationLanguage.default();
    try s.commitTurn(assistantTurn("one", "1"), language);
    try s.commitTurn(assistantTurn("two", "2"), language);
    var first = "turns one and two".*;
    try s.commitCompaction(.{ .summary = &first, .removed_turn_count = 2, .compaction_count = 1 }, false, null);
    try s.commitTurn(assistantTurn("three", "3"), language);
    var second = "turn three".*;
    try s.commitCompaction(.{ .summary = &second, .removed_turn_count = 1, .compaction_count = 2 }, false, .{ .turns = 1 });
    try s.commitTurn(assistantTurn("four", "4"), language);

    const Visitor = struct {
        prompts: std.ArrayList([]u8) = .empty,

        pub fn append(self: *@This(), turn: types.HistoryTurn) !void {
            try self.prompts.append(testing.allocator, try testing.allocator.dupe(u8, turn.assistant.user.text));
        }

        fn expectPrompts(self: *@This(), want: []const []const u8) !void {
            defer {
                for (self.prompts.items) |prompt| testing.allocator.free(prompt);
                self.prompts.deinit(testing.allocator);
                self.* = .{};
            }
            try testing.expectEqual(want.len, self.prompts.items.len);
            for (self.prompts.items, want) |got, expected| try testing.expectEqualStrings(expected, got);
        }
    };
    const newest = (try s.previousCompactionCursor(testing.allocator, null)).cursor.?;
    const older = (try s.previousCompactionCursor(testing.allocator, newest)).cursor.?;
    try testing.expect(older.offset < newest.offset);
    try testing.expectEqual(Session.PreviousCompaction{ .cursor = null }, try s.previousCompactionCursor(testing.allocator, older));
    var cycles = try s.cycleReader(testing.allocator);
    defer cycles.deinit();
    var visitor: Visitor = .{};
    try testing.expect(!try cycles.visitHistoryCycle(testing.allocator, null, &visitor));
    try visitor.expectPrompts(&.{ "one", "two" });
    try testing.expect(!try cycles.visitHistoryCycle(testing.allocator, older, &visitor));
    try visitor.expectPrompts(&.{"three"});
    try testing.expect(!try cycles.visitHistoryCycle(testing.allocator, newest, &visitor));
    try visitor.expectPrompts(&.{"four"});
    try testing.expect(!try s.visitHistorySinceCompaction(testing.allocator, &visitor));
    try visitor.expectPrompts(&.{"four"});
}

test "a cycle reader reads a compaction cycle on another thread, and after its session closes" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var model = "m".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .ask, testSeed(&model));
    var open = true;
    defer if (open) s.close();
    const language = types.ConversationLanguage.default();
    try s.commitTurn(assistantTurn("one", "1"), language);
    try s.commitTurn(assistantTurn("two", "2"), language);
    var summary = "turns one and two".*;
    try s.commitCompaction(.{ .summary = &summary, .removed_turn_count = 2, .compaction_count = 1 }, false, null);
    try s.commitTurn(assistantTurn("three", "3"), language);
    const newest = (try s.previousCompactionCursor(testing.allocator, null)).cursor.?;

    const Visitor = struct {
        prompts: std.ArrayList([]u8) = .empty,

        pub fn append(self: *@This(), turn: types.HistoryTurn) !void {
            try self.prompts.append(testing.allocator, try testing.allocator.dupe(u8, turn.assistant.user.text));
        }

        fn expectPrompts(self: *@This(), want: []const []const u8) !void {
            defer {
                for (self.prompts.items) |prompt| testing.allocator.free(prompt);
                self.prompts.deinit(testing.allocator);
                self.* = .{};
            }
            try testing.expectEqual(want.len, self.prompts.items.len);
            for (self.prompts.items, want) |got, expected| try testing.expectEqualStrings(expected, got);
        }
    };
    const Read = struct {
        fn run(reader: *const CycleReader, visitor: *Visitor, damaged: *bool, failure: *?anyerror) void {
            damaged.* = reader.visitHistoryCycle(testing.allocator, null, visitor) catch |err| {
                failure.* = err;
                return;
            };
        }
    };
    var reader = try s.cycleReader(testing.allocator);
    defer reader.deinit();

    var visitor: Visitor = .{};
    var damaged = true;
    var failure: ?anyerror = null;
    const thread = try std.Thread.spawn(.{}, Read.run, .{ &reader, &visitor, &damaged, &failure });
    thread.join();
    try testing.expectEqual(@as(?anyerror, null), failure);
    try testing.expect(!damaged);
    try visitor.expectPrompts(&.{ "one", "two" });

    s.close();
    open = false;
    try testing.expect(!try reader.visitHistoryCycle(testing.allocator, newest, &visitor));
    try visitor.expectPrompts(&.{"three"});
}

test "a damaged line in a compaction cycle shows that cycle's turns before it and says so" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var model = "m".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .ask, testSeed(&model));
    defer s.close();
    const language = types.ConversationLanguage.default();
    try s.commitTurn(assistantTurn("zero", "0"), language);
    var first = "turn zero".*;
    try s.commitCompaction(.{ .summary = &first, .removed_turn_count = 1, .compaction_count = 1 }, false, null);
    try s.commitTurn(assistantTurn("one-a", "1a"), language);
    try s.commitTurn(assistantTurn("one-b", "1b"), language);
    var second = "turns one-a and one-b".*;
    try s.commitCompaction(.{ .summary = &second, .removed_turn_count = 2, .compaction_count = 2 }, false, null);
    try s.commitTurn(assistantTurn("two", "2"), language);
    var third = "turn two".*;
    try s.commitCompaction(.{ .summary = &third, .removed_turn_count = 1, .compaction_count = 3 }, false, null);
    try s.commitTurn(assistantTurn("three", "3"), language);
    const opens_three = (try s.previousCompactionCursor(testing.allocator, null)).cursor.?;
    const opens_two = (try s.previousCompactionCursor(testing.allocator, opens_three)).cursor.?;
    const opens_one = (try s.previousCompactionCursor(testing.allocator, opens_two)).cursor.?;

    const io = io_mod.getIo();
    const log_path = try std.Io.Dir.path.join(testing.allocator, &.{ ".fx", "sessions", "v2", s.id(), "log.jsonl" });
    defer testing.allocator.free(log_path);
    const bytes = try t.tmp.dir.readFileAlloc(io, log_path, testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(bytes);
    const at = std.mem.find(u8, bytes, "\"one-b\"").? + 1;
    var log_file = try t.tmp.dir.openFile(io, log_path, .{ .mode = .read_write });
    defer log_file.close(io);
    try log_file.writePositionalAll(io, &.{bytes[at] ^ 0x01}, at);

    const Visitor = struct {
        prompts: std.ArrayList([]u8) = .empty,

        pub fn append(self: *@This(), turn: types.HistoryTurn) !void {
            try self.prompts.append(testing.allocator, try testing.allocator.dupe(u8, turn.assistant.user.text));
        }

        fn expectPrompts(self: *@This(), want: []const []const u8) !void {
            defer {
                for (self.prompts.items) |prompt| testing.allocator.free(prompt);
                self.prompts.deinit(testing.allocator);
                self.* = .{};
            }
            try testing.expectEqual(want.len, self.prompts.items.len);
            for (self.prompts.items, want) |got, expected| try testing.expectEqualStrings(expected, got);
        }
    };
    var cycles = try s.cycleReader(testing.allocator);
    defer cycles.deinit();
    var visitor: Visitor = .{};
    try testing.expect(try cycles.visitHistoryCycle(testing.allocator, opens_one, &visitor));
    try visitor.expectPrompts(&.{"one-a"});
    try testing.expect(!try cycles.visitHistoryCycle(testing.allocator, opens_two, &visitor));
    try visitor.expectPrompts(&.{"two"});
    try testing.expect(!try cycles.visitHistoryCycle(testing.allocator, null, &visitor));
    try visitor.expectPrompts(&.{"zero"});
    try testing.expectEqual(Session.PreviousCompaction{ .cursor = opens_two }, try s.previousCompactionCursor(testing.allocator, opens_three));
    try testing.expectEqual(Session.PreviousCompaction{ .cursor = null, .damaged = true }, try s.previousCompactionCursor(testing.allocator, opens_two));
}

test "a resume right after a compaction shows the cycle before it" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var model = "m".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .ask, testSeed(&model));
    defer s.close();
    const language = types.ConversationLanguage.default();
    const Visitor = struct {
        prompts: std.ArrayList([]u8) = .empty,

        pub fn append(self: *@This(), turn: types.HistoryTurn) !void {
            try self.prompts.append(testing.allocator, try testing.allocator.dupe(u8, turn.assistant.user.text));
        }

        fn expectPrompts(self: *@This(), want: []const []const u8) !void {
            defer {
                for (self.prompts.items) |prompt| testing.allocator.free(prompt);
                self.prompts.deinit(testing.allocator);
                self.* = .{};
            }
            try testing.expectEqual(want.len, self.prompts.items.len);
            for (self.prompts.items, want) |got, expected| try testing.expectEqualStrings(expected, got);
        }
    };
    var visitor: Visitor = .{};
    try s.commitTurn(assistantTurn("one", "1"), language);
    try s.commitTurn(assistantTurn("two", "2"), language);
    var first = "turns one and two".*;
    try s.commitCompaction(.{ .summary = &first, .removed_turn_count = 2, .compaction_count = 1 }, false, null);
    try testing.expect(try s.visitHistorySinceCompaction(testing.allocator, &visitor));
    try visitor.expectPrompts(&.{ "one", "two" });
    try s.commitTurn(assistantTurn("three", "3"), language);
    try testing.expect(!try s.visitHistorySinceCompaction(testing.allocator, &visitor));
    try visitor.expectPrompts(&.{"three"});
    var second = "turn three".*;
    try s.commitCompaction(.{ .summary = &second, .removed_turn_count = 1, .compaction_count = 2 }, false, null);
    try testing.expect(try s.visitHistorySinceCompaction(testing.allocator, &visitor));
    try visitor.expectPrompts(&.{"three"});
}

test "a compaction inside an open turn starts its display cycle at that turn's prompt" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const turn_end = try encodePiece(a, .{ .turn_completed = .{} });
    const Turn = struct {
        fn user(alloc: Allocator, text: []const u8) !sm.Event {
            return .{ .item = .{ .type = "user", .data = try encodePiece(alloc, .{ .user = .{ .text = text } }) } };
        }
        fn answer(alloc: Allocator, text: []const u8) !sm.Event {
            return .{ .item = .{ .type = "assistant", .data = try encodePiece(alloc, .{ .assistant = .{ .text = text } }) } };
        }
    };
    const id = "1786460757753-split";
    const imported = try t.store.manager.openImport(.{ .id = id, .workspace = "/w", .host = .ask, .created_ms = 1000 });
    _ = try imported.appendAt(&.{
        .turn_started,
        try Turn.user(a, "first"),
        try Turn.answer(a, "first answer"),
        .{ .item = .{ .type = "turn_end", .data = turn_end } },
        .turn_committed,
        .turn_started,
        try Turn.user(a, "split"),
        .{ .compacted = try jsonValue(a, CompactedData{ .summary = .{ .text = "the first turn" }, .removed_turn_count = 1, .compaction_count = 1 }) },
        try Turn.answer(a, "split answer"),
        .{ .item = .{ .type = "turn_end", .data = turn_end } },
        .turn_committed,
        .turn_started,
        try Turn.user(a, "after"),
        try Turn.answer(a, "after answer"),
        .{ .item = .{ .type = "turn_end", .data = turn_end } },
        .turn_committed,
    }, 2000);
    try imported.publishImport();
    imported.release();

    const r = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .ask);
    defer r.close();
    const Visitor = struct {
        prompts: std.ArrayList([]u8) = .empty,

        pub fn append(self: *@This(), turn: types.HistoryTurn) !void {
            try self.prompts.append(testing.allocator, try testing.allocator.dupe(u8, turn.assistant.user.text));
        }

        fn expectPrompts(self: *@This(), want: []const []const u8) !void {
            defer {
                for (self.prompts.items) |prompt| testing.allocator.free(prompt);
                self.prompts.deinit(testing.allocator);
                self.* = .{};
            }
            try testing.expectEqual(want.len, self.prompts.items.len);
            for (self.prompts.items, want) |got, expected| try testing.expectEqualStrings(expected, got);
        }
    };
    var visitor: Visitor = .{};
    try testing.expect(!try r.visitHistorySinceCompaction(testing.allocator, &visitor));
    try visitor.expectPrompts(&.{ "split", "after" });
    const compaction = (try r.previousCompactionCursor(testing.allocator, null)).cursor.?;
    var cycles = try r.cycleReader(testing.allocator);
    defer cycles.deinit();
    try testing.expect(!try cycles.visitHistoryCycle(testing.allocator, null, &visitor));
    try visitor.expectPrompts(&.{"first"});
    try testing.expect(!try cycles.visitHistoryCycle(testing.allocator, compaction, &visitor));
    try visitor.expectPrompts(&.{ "split", "after" });
}

test "the history visit shows every turn, even those a compaction summarized" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var model = "m".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .ask, testSeed(&model));
    defer s.close();
    const language = types.ConversationLanguage.default();
    try s.commitTurn(assistantTurn("one", "a"), language);
    try s.commitTurn(assistantTurn("two", "b"), language);
    try s.commitCompaction(.{ .summary = @constCast("summary"), .removed_turn_count = 2, .compaction_count = 1 }, false, null);
    try s.commitTurn(assistantTurn("three", "c"), language);

    const Visitor = struct {
        prompts: std.ArrayList([]u8) = .empty,
        fail_at: ?usize = null,

        pub fn append(self: *@This(), turn: types.HistoryTurn) !void {
            if (self.fail_at == self.prompts.items.len) return error.ConsumerFailed;
            try self.prompts.append(testing.allocator, try testing.allocator.dupe(u8, turn.assistant.user.text));
        }

        fn deinit(self: *@This()) void {
            for (self.prompts.items) |prompt| testing.allocator.free(prompt);
            self.prompts.deinit(testing.allocator);
        }
    };
    const numbers = try testing.allocator.dupe(?u64, s.turn_numbers.items);
    defer testing.allocator.free(numbers);
    var visitor: Visitor = .{};
    defer visitor.deinit();
    try s.visitHistory(testing.allocator, &visitor);
    try testing.expectEqual(@as(usize, 3), visitor.prompts.items.len);
    for (visitor.prompts.items, [_][]const u8{ "one", "two", "three" }) |got, want| try testing.expectEqualStrings(want, got);
    try testing.expectEqualSlices(?u64, numbers, s.turn_numbers.items);

    var failing: Visitor = .{ .fail_at = 1 };
    defer failing.deinit();
    try testing.expectError(error.ConsumerFailed, s.visitHistory(testing.allocator, &failing));
    try testing.expectEqual(@as(usize, 1), failing.prompts.items.len);

    const Reentrant = struct {
        session: *Session,
        visits: usize = 0,

        pub fn append(self: *@This(), _: types.HistoryTurn) !void {
            if (!self.session.mutex.tryLock()) return error.VisitHeldSessionLock;
            self.session.mutex.unlock(io_mod.getIo());
            _ = try self.session.childCapability();
            self.visits += 1;
        }
    };
    var reentrant: Reentrant = .{ .session = s };
    try s.visitHistory(testing.allocator, &reentrant);
    try testing.expectEqual(@as(usize, 3), reentrant.visits);

    var restored = try s.restore(testing.allocator);
    defer restored.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 2), restored.history.len);
    try testing.expectEqualStrings("summary", restored.history[0].compacted_summary.summary);
    try testing.expectEqualStrings("three", restored.history[1].assistant.user.text);
}

test "a tool result backed only by its command replay streams as it commits" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var model = "m".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .ask, testSeed(&model));
    const user: types.UserTurn = .{ .text = @constCast("run it") };
    var calls = [_]types.ToolCall{.{ .id = "call-1", .name = "shell", .arguments_json = "{}" }};
    var results = [_]types.PersistedToolResult{.{
        .tool_call_id = @constCast("call-1"),
        .tool_name = @constCast("shell"),
        .status = .success,
        .output = @constCast("REPLAY_ONLY_OUTPUT"),
        .output_bytes = 18,
        .stored_output_bytes = 18,
        .command_output_replay = .{ .available = .{ .handle = "fx-command-replay-0-0.bin", .framed_bytes = 27 } },
    }};
    var steps = [_]types.ToolExecutionStep{.{ .tool_calls = &calls, .tool_results = &results }};
    const execution: types.ExecutionMemory = .{ .tool_steps = &steps };
    try s.appendProgress(user, execution, .{});
    try s.appendProgress(user, execution, .{});
    const streamed = s.stored_results.get("call-1").?;
    const written = try (try s.childCapability()).readBlob(testing.allocator, .tool_results, streamed, 1024);
    defer testing.allocator.free(written);
    try testing.expectEqual(@as(?[]u8, null), results[0].output_handle);
    try testing.expectEqualStrings("REPLAY_ONLY_OUTPUT", written);
    var turn: types.HistoryTurn = .{ .assistant = .{ .user = user, .assistant = @constCast("done"), .execution = execution } };
    try s.prepareTurn(&turn);
    defer testing.allocator.free(results[0].output_handle.?);
    defer testing.allocator.free(results[0].preview.?);
    try testing.expectEqualStrings(streamed, results[0].output_handle.?);
    try s.commitTurn(turn, types.ConversationLanguage.default());
    const id = try testing.allocator.dupe(u8, s.id());
    defer testing.allocator.free(id);
    s.close();
    try testing.expectEqual(@as(usize, 0), try countItems(t.store.manager, id, superseded_type));
    try testing.expectEqual(@as(usize, 1), try countItems(t.store.manager, id, "tool_result"));
}

test "an edit's review rows are saved beside its tool result in the shape older fx reads" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var model = "m".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .ask, testSeed(&model));
    const user: types.UserTurn = .{ .text = @constCast("edit it") };
    var calls = [_]types.ToolCall{.{ .id = "call-1", .name = "edit_file", .arguments_json = "{}" }};
    const preview = [_]types.CommittedFilePresentationLine{
        .{ .kind = .deletion, .old_line = 4, .text = "old" },
        .{ .kind = .addition, .new_line = 4, .text = "new" },
    };
    const rows = [_]types.CommittedFilePresentationLine{
        .{ .kind = .elision, .text = "3 unchanged lines ⋯" },
        .{ .kind = .deletion, .old_line = 4, .text = "old" },
        .{ .kind = .addition, .new_line = 4, .text = "new" },
    };
    var results = [_]types.PersistedToolResult{.{
        .tool_call_id = @constCast("call-1"),
        .tool_name = @constCast("edit_file"),
        .status = .success,
        .output = @constCast("edited a.txt"),
        .output_bytes = 12,
        .stored_output_bytes = 12,
        .committed_file_presentation = .{
            .path = "a.txt",
            .kind = .edited,
            .lines = &preview,
            .additions = 1,
            .deletions = 1,
            .truncated = false,
            .lifecycle_id = .{ .turn_id = 1, .call_id = "call-1" },
            .review_lines = &rows,
        },
    }};
    var steps = [_]types.ToolExecutionStep{.{ .tool_calls = &calls, .tool_results = &results }};
    const execution: types.ExecutionMemory = .{ .tool_steps = &steps };
    try s.appendProgress(user, execution, .{});
    var turn: types.HistoryTurn = .{ .assistant = .{ .user = user, .assistant = @constCast("done"), .execution = execution } };
    try s.prepareTurn(&turn);
    defer testing.allocator.free(results[0].output_handle.?);
    defer testing.allocator.free(results[0].preview.?);
    try s.commitTurn(turn, types.ConversationLanguage.default());
    const id = try testing.allocator.dupe(u8, s.id());
    defer testing.allocator.free(id);
    s.close();

    try testing.expectEqual(@as(usize, 0), try countItems(t.store.manager, id, superseded_type));
    try testing.expectEqual(@as(usize, 1), try countItems(t.store.manager, id, "tool_result"));
    try testing.expectEqual(@as(usize, 1), try countItems(t.store.manager, id, file_review_type));

    const data = try firstItemData(t.store.manager, id, "tool_result");
    defer testing.allocator.free(data);
    var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, data, .{});
    defer parsed.deinit();
    const presentation = parsed.value.object.get("committed_file_presentation").?.object;
    const released_fields = [_][]const u8{ "path", "kind", "lines", "additions", "deletions", "truncated", "previous_content", "after_content", "lifecycle_id", "content_handle" };
    try testing.expectEqual(released_fields.len, presentation.count());
    for (released_fields) |field| try testing.expect(presentation.contains(field));
    try testing.expect(presentation.get("lifecycle_id").? == .null);

    const history = try detailHistory(.{ .store = &t.store, .id = id }, testing.allocator);
    defer types.freeHistoryTurnSlice(testing.allocator, history);
    const restored = history[0].assistant.execution.tool_steps[0].tool_results[0].committed_file_presentation.?;
    try testing.expectEqual(@as(u64, 1), restored.lifecycle_id.?.turn_id);
    try testing.expectEqualStrings("call-1", restored.lifecycle_id.?.call_id);
    const restored_rows = restored.review_lines.?;
    try testing.expectEqual(rows.len, restored_rows.len);
    for (rows, restored_rows) |expected, actual| {
        try testing.expectEqual(expected.kind, actual.kind);
        try testing.expectEqual(expected.old_line, actual.old_line);
        try testing.expectEqualStrings(expected.text, actual.text);
    }
}

test "a tool result's rebuild time alone does not supersede its stream" {
    const a = "{\"call_id\":\"c\",\"created_at_ms\":100,\"preview\":\"x\"}";
    const b = "{\"call_id\":\"c\",\"created_at_ms\":142,\"preview\":\"x\"}";
    const c = "{\"call_id\":\"c\",\"created_at_ms\":142,\"preview\":\"y\"}";
    try testing.expect(samePiece(testing.allocator, a, a));
    try testing.expect(samePiece(testing.allocator, a, b));
    try testing.expect(!samePiece(testing.allocator, a, c));
    try testing.expect(!samePiece(testing.allocator, "{\"text\":\"a\"}", "{\"text\":\"b\"}"));
}

fn resultEvent(call_id: []const u8, preview: []const u8, stamp: i64) Event {
    return .{ .tool_result = .{
        .call_id = call_id,
        .tool_name = "read_file",
        .status = .success,
        .artifact_ref = "result-read_file.txt",
        .stored_bytes = preview.len,
        .completeness = .complete,
        .preview = preview,
        .created_at_ms = stamp,
    } };
}

fn encodeAll(a: Allocator, events: []const Event) ![]const []const u8 {
    const encoded = try a.alloc([]const u8, events.len);
    for (events, encoded) |event, *bytes| bytes.* = try encodePiece(a, event);
    return encoded;
}

test "streamed pieces stand by their bytes, and only a restamped result needs parsing" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const user: Event = .{ .user = .{ .text = "read them" } };
    const streamed = try encodeAll(a, &.{ user, resultEvent("call-1", "one", 100), resultEvent("call-2", "two", 101) });
    try testing.expectEqual(@as(?usize, 0), reparsedPrefix(testing.allocator, streamed, try encodeAll(a, &.{
        user, resultEvent("call-1", "one", 100), resultEvent("call-2", "two", 101), resultEvent("call-3", "three", 102),
    })));
    try testing.expectEqual(@as(?usize, 2), reparsedPrefix(testing.allocator, streamed, try encodeAll(a, &.{
        user, resultEvent("call-1", "one", 200), resultEvent("call-2", "two", 201),
    })));
    try testing.expectEqual(@as(?usize, null), reparsedPrefix(testing.allocator, streamed, try encodeAll(a, &.{
        user, resultEvent("call-1", "uno", 100), resultEvent("call-2", "two", 101),
    })));
    try testing.expectEqual(@as(?usize, null), reparsedPrefix(testing.allocator, streamed, try encodeAll(a, &.{
        user, resultEvent("call-2", "two", 101),
    })));
}

fn readResult(call_id: []const u8, output: []const u8, stamp: i64) types.PersistedToolResult {
    return .{
        .tool_call_id = @constCast(call_id),
        .tool_name = @constCast("read_file"),
        .status = .success,
        .output = @constCast(output),
        .output_bytes = output.len,
        .stored_output_bytes = output.len,
        .created_at_ms = stamp,
    };
}

fn restoredStamp(t: *TestHome, id: []const u8) !i64 {
    const r = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .ask);
    defer r.close();
    var restored = try r.restore(testing.allocator);
    defer restored.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), restored.history.len);
    const steps = restored.history[0].assistant.execution.tool_steps;
    try testing.expectEqual(@as(usize, 1), steps.len);
    try testing.expectEqual(@as(usize, 1), steps[0].tool_results.len);
    return steps[0].tool_results[0].created_at_ms;
}

test "a turn whose result keeps its stamp commits as streamed, with that stamp" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var model = "m".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .ask, testSeed(&model));
    const user: types.UserTurn = .{ .text = @constCast("read it") };
    var calls = [_]types.ToolCall{.{ .id = "call-1", .name = "read_file", .arguments_json = "{}" }};
    var results = [_]types.PersistedToolResult{readResult("call-1", "contents", 100)};
    var steps = [_]types.ToolExecutionStep{.{ .tool_calls = &calls, .tool_results = &results }};
    const execution: types.ExecutionMemory = .{ .tool_steps = &steps };
    try s.appendProgress(user, execution, .{});
    try s.appendProgress(user, execution, .{});
    var turn: types.HistoryTurn = .{ .assistant = .{ .user = user, .assistant = @constCast("done"), .execution = execution } };
    try s.prepareTurn(&turn);
    defer if (results[0].output_handle) |handle| testing.allocator.free(handle);
    defer if (results[0].preview) |preview| testing.allocator.free(preview);
    try s.commitTurn(turn, types.ConversationLanguage.default());
    const id = try testing.allocator.dupe(u8, s.id());
    defer testing.allocator.free(id);
    s.close();
    try testing.expectEqual(@as(usize, 0), try countItems(t.store.manager, id, superseded_type));
    try testing.expectEqual(@as(usize, 1), try countItems(t.store.manager, id, "tool_result"));
    try testing.expectEqual(@as(i64, 100), try restoredStamp(&t, id));
}

test "a result its tool already stored streams with the preview its commit gives it, so the commit supersedes nothing" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var model = "m".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .ask, testSeed(&model));
    const user: types.UserTurn = .{ .text = @constCast("read the saved page") };
    var calls = [_]types.ToolCall{.{ .id = "call-1", .name = "read_tool_result", .arguments_json = "{}" }};
    const page: [session_event.max_conversation_preview_bytes + 1]u8 = @splat('p');
    var results = [_]types.PersistedToolResult{readResult("call-1", &page, 100)};
    results[0].tool_name = @constCast("read_tool_result");
    results[0].output_handle = @constCast("result-page.txt");
    var steps = [_]types.ToolExecutionStep{.{ .tool_calls = &calls, .tool_results = &results }};
    const execution: types.ExecutionMemory = .{ .tool_steps = &steps };
    try s.appendProgress(user, execution, .{});
    var turn: types.HistoryTurn = .{ .assistant = .{ .user = user, .assistant = @constCast("done"), .execution = execution } };
    try s.prepareTurn(&turn);
    defer if (results[0].preview) |preview| testing.allocator.free(preview);
    try s.commitTurn(turn, types.ConversationLanguage.default());
    const id = try testing.allocator.dupe(u8, s.id());
    defer testing.allocator.free(id);
    s.close();
    try testing.expectEqual(@as(usize, 0), try countItems(t.store.manager, id, superseded_type));
    try testing.expectEqual(@as(usize, 1), try countItems(t.store.manager, id, "tool_result"));
}

test "a result rebuilt with other content supersedes its stream and is written as rebuilt" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var model = "m".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .ask, testSeed(&model));
    const user: types.UserTurn = .{ .text = @constCast("read it") };
    var calls = [_]types.ToolCall{.{ .id = "call-1", .name = "read_file", .arguments_json = "{}" }};
    var results = [_]types.PersistedToolResult{readResult("call-1", "contents", 100)};
    var steps = [_]types.ToolExecutionStep{.{ .tool_calls = &calls, .tool_results = &results }};
    const execution: types.ExecutionMemory = .{ .tool_steps = &steps };
    try s.appendProgress(user, execution, .{});
    results[0].status = .failure;
    results[0].created_at_ms = 200;
    try s.appendProgress(user, execution, .{});
    const written = for (s.streamed.items) |bytes| {
        if (std.mem.find(u8, bytes, "\"artifact_ref\"") != null) break bytes;
    } else return error.TestExpectedStreamedResult;
    try testing.expect(std.mem.find(u8, written, "\"created_at_ms\":200") != null);
    const id = try testing.allocator.dupe(u8, s.id());
    defer testing.allocator.free(id);
    s.close();
    try testing.expectEqual(@as(usize, 1), try countItems(t.store.manager, id, superseded_type));
}

test "a streamed turn that differs from its commit is superseded, never mixed" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var model = "m".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .ask, testSeed(&model));
    try s.appendProgress(.{ .text = @constCast("draft") }, .{}, .{});
    try s.commitTurn(assistantTurn("final", "answer"), types.ConversationLanguage.default());
    const id = try testing.allocator.dupe(u8, s.id());
    defer testing.allocator.free(id);
    s.close();
    try testing.expectEqual(@as(usize, 1), try countItems(t.store.manager, id, superseded_type));

    const r = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .ask);
    defer r.close();
    var restored = try r.restore(testing.allocator);
    defer restored.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), restored.history.len);
    try testing.expectEqualStrings("final", restored.history[0].assistant.user.text);
}

test "a turn ended by a close or a crash comes back interrupted" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    const language = types.ConversationLanguage.default();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const user_piece = try encodePiece(arena.allocator(), .{ .user = .{ .text = "unfinished" } });

    var model = "m".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .ask, testSeed(&model));
    try s.commitTurn(assistantTurn("done", "yes"), language);
    _ = try s.handle.append(&.{ .turn_started, .{ .item = .{ .type = "user", .data = user_piece } } });
    const id = try testing.allocator.dupe(u8, s.id());
    defer testing.allocator.free(id);
    s.close();
    {
        const r = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .ask);
        defer r.close();
        var restored = try r.restore(testing.allocator);
        defer restored.deinit(testing.allocator);
        try testing.expectEqual(@as(usize, 2), restored.history.len);
        try testing.expectEqualStrings("unfinished", restored.history[1].interrupted.user.text);
        try testing.expectEqual(types.InterruptedTerminalReason.cancelled, restored.history[1].interrupted.terminal_reason);
    }

    const crashed_id = "1786460757753-crash";
    const imported = try t.store.manager.openImport(.{ .id = crashed_id, .workspace = "/w", .host = .ask, .created_ms = 1000 });
    _ = try imported.appendAt(&.{ .turn_started, .{ .item = .{ .type = "user", .data = user_piece } }, .{ .turn_interrupted = .crash } }, 2000);
    try imported.publishImport();
    imported.release();
    const r = try Session.resumeSession(testing.allocator, &t.store, .{ .id = crashed_id }, "/w", .ask);
    defer r.close();
    var restored = try r.restore(testing.allocator);
    defer restored.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), restored.history.len);
    try testing.expectEqual(types.InterruptedTerminalReason.failed, restored.history[0].interrupted.terminal_reason);
    try testing.expectEqual(@as(i64, 1000), restored.created_at_ms);
}

test "resume after a compaction starts with its summary and keeps the retained turn" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var model = "m".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .ask, testSeed(&model));
    try s.commitTurn(assistantTurn("one", "1"), types.ConversationLanguage.default());
    try s.commitTurn(assistantTurn("two", "2"), types.ConversationLanguage.default());
    try s.commitTurn(assistantTurn("three", "3"), types.ConversationLanguage.default());
    var summary = "turns one and two".*;
    try s.commitCompaction(.{ .summary = &summary, .removed_turn_count = 2, .compaction_count = 1 }, false, .{ .turns = 2 });
    try s.commitTurn(assistantTurn("four", "4"), types.ConversationLanguage.default());
    const id = try testing.allocator.dupe(u8, s.id());
    defer testing.allocator.free(id);
    s.close();

    const r = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .ask);
    defer r.close();
    var restored = try r.restore(testing.allocator);
    defer restored.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 3), restored.history.len);
    try testing.expectEqualStrings("turns one and two", restored.history[0].compacted_summary.summary);
    try testing.expectEqualStrings("three", restored.history[1].assistant.user.text);
    try testing.expectEqualStrings("four", restored.history[2].assistant.user.text);
}

test "each later compaction keeps only the turns after its cut" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var model = "m".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .ask, testSeed(&model));
    const language = types.ConversationLanguage.default();
    try s.commitTurn(assistantTurn("one", "1"), language);
    try s.commitTurn(assistantTurn("two", "2"), language);
    var first = "turn one".*;
    try s.commitCompaction(.{ .summary = &first, .removed_turn_count = 1, .compaction_count = 1 }, false, .{ .turns = 1 });
    try s.commitTurn(assistantTurn("three", "3"), language);
    var second = "turns one and two".*;
    try s.commitCompaction(.{ .summary = &second, .removed_turn_count = 2, .compaction_count = 2 }, false, .{ .turns = 1 });
    try s.commitTurn(assistantTurn("four", "4"), language);
    var third = "turns one to three".*;
    try s.commitCompaction(.{ .summary = &third, .removed_turn_count = 3, .compaction_count = 3 }, false, .{ .turns = 1 });
    try s.commitTurn(assistantTurn("five", "5"), language);
    const id = try testing.allocator.dupe(u8, s.id());
    defer testing.allocator.free(id);
    s.close();

    const r = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .ask);
    defer r.close();
    var restored = try r.restore(testing.allocator);
    defer restored.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 3), restored.history.len);
    try testing.expectEqualStrings("turns one to three", restored.history[0].compacted_summary.summary);
    try testing.expectEqualStrings("four", restored.history[1].assistant.user.text);
    try testing.expectEqualStrings("five", restored.history[2].assistant.user.text);
}

test "a compaction inside a turn leaves the steps it covers out of that turn on resume, and a second one counts on (D87)" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var model = "m".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .ask, testSeed(&model));
    const result = struct {
        fn ok(id: []const u8, handle: []const u8) types.PersistedToolResult {
            return .{ .tool_call_id = @constCast(id), .tool_name = @constCast("shell"), .status = .success, .output = @constCast("ok"), .output_bytes = 2, .output_handle = @constCast(handle), .stored_output_bytes = 2 };
        }
    };
    var calls = [_]types.ToolCall{
        .{ .id = "call-1", .name = "shell", .arguments_json = "{}" },
        .{ .id = "call-2", .name = "shell", .arguments_json = "{}" },
        .{ .id = "call-3", .name = "shell", .arguments_json = "{}" },
    };
    var results = [_]types.PersistedToolResult{
        result.ok("call-1", "result-shell-1.txt"),
        result.ok("call-2", "result-shell-2.txt"),
        result.ok("call-3", "result-shell-3.txt"),
    };
    var steps = [_]types.ToolExecutionStep{
        .{ .tool_calls = calls[0..1], .tool_results = results[0..1] },
        .{ .tool_calls = calls[1..2], .tool_results = results[1..2] },
        .{ .tool_calls = calls[2..3], .tool_results = results[2..3] },
    };
    var steering = [_]types.PersistedSteering{
        .{ .text = @constCast("after one"), .after_tool_step_count = 1 },
        .{ .text = @constCast("after two"), .after_tool_step_count = 2 },
    };
    try s.commitTurn(.{ .assistant = .{
        .user = .{ .text = @constCast("three steps") },
        .assistant = @constCast("done"),
        .execution = .{ .tool_steps = &steps, .steering = &steering },
    } }, types.ConversationLanguage.default());
    var first = "steps one and two".*;
    try s.commitCompaction(.{ .summary = &first, .removed_turn_count = 0, .compaction_count = 1 }, false, .{ .tool_steps = 2, .steering = 1 });
    const id = try testing.allocator.dupe(u8, s.id());
    defer testing.allocator.free(id);
    s.close();

    {
        const r = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .ask);
        defer r.close();
        var restored = try r.restore(testing.allocator);
        defer restored.deinit(testing.allocator);
        try testing.expectEqual(@as(usize, 2), restored.history.len);
        const kept = restored.history[1].assistant;
        try testing.expectEqualStrings("three steps", kept.user.text);
        try testing.expectEqualStrings("done", kept.assistant);
        try testing.expectEqual(@as(usize, 1), kept.execution.tool_steps.len);
        try testing.expectEqualStrings("call-3", kept.execution.tool_steps[0].tool_calls[0].id);
        try testing.expectEqual(@as(usize, 1), kept.execution.steering.len);
        try testing.expectEqualStrings("after two", kept.execution.steering[0].text);
        try testing.expectEqual(@as(usize, 0), kept.execution.steering[0].after_tool_step_count);
        var second = "all three steps".*;
        try r.commitCompaction(.{ .summary = &second, .removed_turn_count = 0, .compaction_count = 2 }, false, .{ .tool_steps = 1, .steering = 1 });
    }
    const r = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .ask);
    defer r.close();
    var restored = try r.restore(testing.allocator);
    defer restored.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 2), restored.history.len);
    try testing.expectEqualStrings("all three steps", restored.history[0].compacted_summary.summary);
    const kept = restored.history[1].assistant;
    try testing.expectEqualStrings("three steps", kept.user.text);
    try testing.expectEqual(@as(usize, 0), kept.execution.tool_steps.len);
    try testing.expectEqual(@as(usize, 0), kept.execution.steering.len);
}

test "a turn an older fx wrote again after a compaction inside it resumes as that fx left it" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var model = "m".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .ask, testSeed(&model));
    var calls = [_]types.ToolCall{
        .{ .id = "call-1", .name = "shell", .arguments_json = "{}" },
        .{ .id = "call-2", .name = "shell", .arguments_json = "{}" },
    };
    var results = [_]types.PersistedToolResult{
        .{ .tool_call_id = @constCast("call-1"), .tool_name = @constCast("shell"), .status = .success, .output = @constCast("ok"), .output_bytes = 2, .output_handle = @constCast("result-shell-1.txt"), .stored_output_bytes = 2 },
        .{ .tool_call_id = @constCast("call-2"), .tool_name = @constCast("shell"), .status = .success, .output = @constCast("ok"), .output_bytes = 2, .output_handle = @constCast("result-shell-2.txt"), .stored_output_bytes = 2 },
    };
    var steps = [_]types.ToolExecutionStep{
        .{ .tool_calls = calls[0..1], .tool_results = results[0..1] },
        .{ .tool_calls = calls[1..2], .tool_results = results[1..2] },
    };
    const user: types.UserTurn = .{ .text = @constCast("two steps") };
    try s.appendProgress(user, .{ .tool_steps = steps[0..1] }, .{});
    var summary = "the first step".*;
    try s.commitCompaction(.{ .summary = &summary, .removed_turn_count = 0, .compaction_count = 1 }, true, .{ .tool_steps = 1 });
    try s.appendProgress(user, .{ .tool_steps = steps[1..2] }, .{});
    try s.commitTurn(.{ .assistant = .{ .user = user, .assistant = @constCast("done"), .execution = .{ .tool_steps = steps[1..2] } } }, types.ConversationLanguage.default());
    const id = try testing.allocator.dupe(u8, s.id());
    defer testing.allocator.free(id);
    s.close();
    try testing.expectEqual(@as(usize, 1), try countItems(t.store.manager, id, superseded_type));

    const r = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .ask);
    defer r.close();
    var restored = try r.restore(testing.allocator);
    defer restored.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 2), restored.history.len);
    try testing.expectEqualStrings("the first step", restored.history[0].compacted_summary.summary);
    const kept = restored.history[1].assistant;
    try testing.expectEqual(@as(usize, 1), kept.execution.tool_steps.len);
    try testing.expectEqualStrings("call-2", kept.execution.tool_steps[0].tool_calls[0].id);
    const Steps = struct {
        turns: usize = 0,
        first_call: ?[]u8 = null,
        steps: usize = 0,

        pub fn append(self: *@This(), turn: types.HistoryTurn) !void {
            self.turns += 1;
            const execution = turn.assistant.execution;
            self.steps = execution.tool_steps.len;
            if (self.first_call) |old| testing.allocator.free(old);
            self.first_call = try testing.allocator.dupe(u8, execution.tool_steps[0].tool_calls[0].id);
        }
    };
    var shown: Steps = .{};
    defer if (shown.first_call) |value| testing.allocator.free(value);
    try r.visitHistory(testing.allocator, &shown);
    try testing.expectEqual(@as(usize, 1), shown.turns);
    try testing.expectEqual(@as(usize, 1), shown.steps);
    try testing.expectEqualStrings("call-2", shown.first_call.?);
}

const NoteTestSteps = struct {
    calls: [3]types.ToolCall = .{
        .{ .id = "call-1", .name = "shell", .arguments_json = "{}" },
        .{ .id = "call-2", .name = "shell", .arguments_json = "{}" },
        .{ .id = "call-3", .name = "shell", .arguments_json = "{}" },
    },
    results: [3]types.PersistedToolResult = .{
        ok("call-1", "result-shell-1.txt"),
        ok("call-2", "result-shell-2.txt"),
        ok("call-3", "result-shell-3.txt"),
    },
    steps: [3]types.ToolExecutionStep = undefined,

    fn ok(id: []const u8, handle: []const u8) types.PersistedToolResult {
        return .{ .tool_call_id = @constCast(id), .tool_name = @constCast("shell"), .status = .success, .output = @constCast("ok"), .output_bytes = 2, .output_handle = @constCast(handle), .stored_output_bytes = 2 };
    }

    fn init(self: *NoteTestSteps) void {
        for (&self.steps, 0..) |*step, i| step.* = .{ .tool_calls = self.calls[i .. i + 1], .tool_results = self.results[i .. i + 1] };
    }
};

test "a turn's context notes come back on resume at their boundaries, before that boundary's steering (D93)" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var model = "m".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .ask, testSeed(&model));
    var fixture: NoteTestSteps = .{};
    fixture.init();
    var delivered = [_]types.ContextNoteSource{
        .{ .path = "/w/sub/AGENTS.md", .stamp = 0x1F_FFFF_FFFF_FFFF },
        .{ .path = "/w/sub/deep/CLAUDE.md", .stamp = 0 },
    };
    var notes = [_]types.PersistedContextNote{
        .{ .text = @constCast("note at start"), .after_tool_step_count = 0 },
        .{ .text = @constCast("note after one"), .after_tool_step_count = 1, .sources = &delivered },
        .{ .text = @constCast("note at the end"), .after_tool_step_count = 2 },
    };
    var steering = [_]types.PersistedSteering{.{ .text = @constCast("steer after one"), .after_tool_step_count = 1 }};
    try s.commitTurn(.{ .assistant = .{
        .user = .{ .text = @constCast("two steps") },
        .assistant = @constCast("done"),
        .execution = .{ .tool_steps = fixture.steps[0..2], .steering = &steering, .context_notes = &notes },
    } }, types.ConversationLanguage.default());
    try s.commitTurn(assistantTurn("plain", "turn"), types.ConversationLanguage.default());
    const id = try testing.allocator.dupe(u8, s.id());
    defer testing.allocator.free(id);
    s.close();

    const io = io_mod.getIo();
    const log_path = try std.Io.Dir.path.join(testing.allocator, &.{ ".fx", "sessions", "v2", id, "log.jsonl" });
    defer testing.allocator.free(log_path);
    const bytes = try t.tmp.dir.readFileAlloc(io, log_path, testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(bytes);
    try testing.expectEqual(@as(usize, 3), std.mem.count(u8, bytes, "\"context_note\""));
    try testing.expect(std.mem.find(u8, bytes, "note after one").? < std.mem.find(u8, bytes, "steer after one").?);
    try testing.expect(std.mem.find(u8, bytes, "call-2").? < std.mem.find(u8, bytes, "note at the end").?);

    const r = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .ask);
    defer r.close();
    var restored = try r.restore(testing.allocator);
    defer restored.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 2), restored.history.len);
    const execution = restored.history[0].assistant.execution;
    try testing.expectEqual(@as(usize, 2), execution.tool_steps.len);
    try testing.expectEqual(notes.len, execution.context_notes.len);
    for (notes, execution.context_notes) |want, got| {
        try testing.expectEqualStrings(want.text, got.text);
        try testing.expectEqual(want.after_tool_step_count, got.after_tool_step_count);
        try testing.expectEqual(want.sources.len, got.sources.len);
        for (want.sources, got.sources) |want_source, got_source| {
            try testing.expectEqualStrings(want_source.path, got_source.path);
            try testing.expectEqual(want_source.stamp, got_source.stamp);
        }
    }
    try testing.expectEqual(@as(usize, 1), execution.steering.len);
    try testing.expectEqual(@as(usize, 1), execution.steering[0].after_tool_step_count);
    try testing.expectEqual(@as(usize, 0), restored.history[1].assistant.execution.context_notes.len);
}

test "a turn's runtime context comes back on resume, saved once right after its user message (D94)" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var model = "m".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .ask, testSeed(&model));
    var fixture: NoteTestSteps = .{};
    fixture.init();
    var captured = [_][]u8{ @constCast("<fx-turn-context>\ngit_branch: main\n</fx-turn-context>"), @constCast("Runtime context: permission mode is ask.") };
    var notes = [_]types.PersistedContextNote{.{ .text = @constCast("note at start"), .after_tool_step_count = 0 }};
    const user: types.UserTurn = .{ .text = @constCast("two steps") };
    try s.appendProgress(user, .{ .tool_steps = fixture.steps[0..1], .context_notes = &notes, .runtime_context = &captured }, .{});
    try s.commitTurn(.{ .assistant = .{
        .user = user,
        .assistant = @constCast("done"),
        .execution = .{ .tool_steps = fixture.steps[0..2], .context_notes = &notes, .runtime_context = &captured },
    } }, types.ConversationLanguage.default());
    try s.commitTurn(assistantTurn("plain", "turn"), types.ConversationLanguage.default());
    const id = try testing.allocator.dupe(u8, s.id());
    defer testing.allocator.free(id);
    s.close();

    const io = io_mod.getIo();
    const log_path = try std.Io.Dir.path.join(testing.allocator, &.{ ".fx", "sessions", "v2", id, "log.jsonl" });
    defer testing.allocator.free(log_path);
    const bytes = try t.tmp.dir.readFileAlloc(io, log_path, testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(bytes);
    try testing.expect(std.mem.find(u8, bytes, superseded_type) == null);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, bytes, "git_branch: main"));
    try testing.expect(std.mem.find(u8, bytes, "two steps").? < std.mem.find(u8, bytes, "git_branch: main").?);
    try testing.expect(std.mem.find(u8, bytes, "git_branch: main").? < std.mem.find(u8, bytes, "note at start").?);

    const r = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .ask);
    defer r.close();
    var restored = try r.restore(testing.allocator);
    defer restored.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 2), restored.history.len);
    const execution = restored.history[0].assistant.execution;
    try testing.expectEqual(@as(usize, 2), execution.tool_steps.len);
    try testing.expectEqual(@as(usize, 1), execution.context_notes.len);
    try testing.expectEqual(captured.len, execution.runtime_context.?.len);
    for (captured, execution.runtime_context.?) |want, got| try testing.expectEqualStrings(want, got);
    try testing.expect(restored.history[1].assistant.execution.runtime_context == null);
}

test "a turn's toolbox menu and noted hash come back on resume and in a fork, saved right after its user message (D103)" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var model = "m".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .ask, testSeed(&model));
    var fixture: NoteTestSteps = .{};
    fixture.init();
    var captured = [_][]u8{@constCast("Runtime context: permission mode is ask.")};
    const menu: types.SavedToolboxMenu = .{ .text = @constCast("TOOLBOX_MENU_BYTES"), .entries_hash = std.math.maxInt(u64) };
    const noted: types.ToolboxNoted = .{ .entries_hash = 9, .compaction_count = 1 };
    const lang = types.ConversationLanguage.default();
    const user: types.UserTurn = .{ .text = @constCast("first turn") };
    try s.appendProgress(user, .{ .toolbox_menu = menu }, .{});
    try s.appendProgress(user, .{ .tool_steps = fixture.steps[0..1], .runtime_context = &captured, .toolbox_menu = menu }, .{});
    try s.commitTurn(.{ .assistant = .{
        .user = user,
        .assistant = @constCast("done"),
        .execution = .{ .tool_steps = fixture.steps[0..2], .runtime_context = &captured, .toolbox_menu = menu },
    } }, lang);
    try s.commitTurn(.{ .assistant = .{
        .user = .{ .text = @constCast("noted turn") },
        .assistant = @constCast("noted"),
        .execution = .{ .toolbox_noted = noted },
    } }, lang);
    try s.commitTurn(assistantTurn("plain", "turn"), lang);
    const id = try testing.allocator.dupe(u8, s.id());
    defer testing.allocator.free(id);
    s.close();

    const io = io_mod.getIo();
    const log_path = try std.Io.Dir.path.join(testing.allocator, &.{ ".fx", "sessions", "v2", id, "log.jsonl" });
    defer testing.allocator.free(log_path);
    const bytes = try t.tmp.dir.readFileAlloc(io, log_path, testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(bytes);
    try testing.expect(std.mem.find(u8, bytes, superseded_type) == null);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, bytes, "TOOLBOX_MENU_BYTES"));
    const user_at = std.mem.find(u8, bytes, "first turn").?;
    const menu_at = std.mem.find(u8, bytes, "\"type\":\"toolbox_menu\"").?;
    const runtime_at = std.mem.find(u8, bytes, "\"type\":\"runtime_context\"").?;
    try testing.expect(user_at < menu_at and menu_at < runtime_at);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, bytes[user_at..menu_at], "\n"));
    try testing.expect(std.mem.find(u8, bytes, "\"type\":\"toolbox_noted\",\"data\":{\"entries_hash\":9,\"compaction_count\":1}") != null);

    const r = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .ask);
    defer r.close();
    {
        var restored = try r.restore(testing.allocator);
        defer restored.deinit(testing.allocator);
        try testing.expectEqual(@as(usize, 3), restored.history.len);
        const first = restored.history[0].assistant.execution;
        try testing.expectEqual(@as(usize, 2), first.tool_steps.len);
        try testing.expectEqualStrings(menu.text, first.toolbox_menu.?.text);
        try testing.expectEqual(menu.entries_hash, first.toolbox_menu.?.entries_hash);
        try testing.expect(first.toolbox_noted == null);
        try testing.expect(restored.history[1].assistant.execution.toolbox_menu == null);
        try testing.expectEqual(@as(?types.ToolboxNoted, noted), restored.history[1].assistant.execution.toolbox_noted);
        try testing.expect(restored.history[2].assistant.execution.toolbox_menu == null);
        try testing.expect(restored.history[2].assistant.execution.toolbox_noted == null);
    }

    const points = try r.forkPoints(testing.allocator);
    defer Session.freeForkPoints(testing.allocator, points);
    const copy = try r.fork(testing.allocator, .{ .before_turn = points[2].turn, .workspace = "/w", .host = .app });
    defer copy.close();
    var forked = try copy.restore(testing.allocator);
    defer forked.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 2), forked.history.len);
    try testing.expectEqualStrings(menu.text, forked.history[0].assistant.execution.toolbox_menu.?.text);
    try testing.expectEqual(@as(?types.ToolboxNoted, noted), forked.history[1].assistant.execution.toolbox_noted);
}

test "a turn's effort and update come back on resume, saved once right after its user message and ahead of its toolbox menu (D106)" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var model = "m".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .ask, testSeed(&model));
    var fixture: NoteTestSteps = .{};
    fixture.init();
    var captured = [_][]u8{@constCast("Runtime context: permission mode is ask.")};
    const low = types.ReasoningEffort.literal("low");
    const menu: types.SavedToolboxMenu = .{ .text = @constCast("TOOLBOX_MENU_BYTES"), .entries_hash = 3 };
    const user: types.UserTurn = .{ .text = @constCast("two steps") };
    try s.appendProgress(user, .{ .turn_effort = low, .effort_update = low, .toolbox_menu = menu }, .{});
    try s.appendProgress(user, .{ .tool_steps = fixture.steps[0..1], .runtime_context = &captured, .turn_effort = low, .effort_update = low, .toolbox_menu = menu }, .{});
    try s.commitTurn(.{ .assistant = .{
        .user = user,
        .assistant = @constCast("done"),
        .execution = .{ .tool_steps = fixture.steps[0..2], .runtime_context = &captured, .turn_effort = low, .effort_update = low, .toolbox_menu = menu },
    } }, types.ConversationLanguage.default());
    try s.commitTurn(.{ .assistant = .{
        .user = .{ .text = @constCast("on auto") },
        .assistant = @constCast("ok"),
        .execution = .{ .turn_effort = .auto },
    } }, types.ConversationLanguage.default());
    try s.commitTurn(assistantTurn("plain", "turn"), types.ConversationLanguage.default());
    const id = try testing.allocator.dupe(u8, s.id());
    defer testing.allocator.free(id);
    s.close();

    const io = io_mod.getIo();
    const log_path = try std.Io.Dir.path.join(testing.allocator, &.{ ".fx", "sessions", "v2", id, "log.jsonl" });
    defer testing.allocator.free(log_path);
    const bytes = try t.tmp.dir.readFileAlloc(io, log_path, testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(bytes);
    try testing.expect(std.mem.find(u8, bytes, superseded_type) == null);
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, bytes, "\"type\":\"turn_effort\""));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, bytes, "\"update\":\"low\""));
    const user_at = std.mem.find(u8, bytes, "two steps").?;
    const effort_at = std.mem.find(u8, bytes, "\"type\":\"turn_effort\"").?;
    const menu_at = std.mem.find(u8, bytes, "\"type\":\"toolbox_menu\"").?;
    const runtime_at = std.mem.find(u8, bytes, "permission mode is ask").?;
    try testing.expect(user_at < effort_at and effort_at < menu_at and menu_at < runtime_at);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, bytes, "TOOLBOX_MENU_BYTES"));

    const r = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .ask);
    defer r.close();
    var restored = try r.restore(testing.allocator);
    defer restored.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 3), restored.history.len);
    const execution = restored.history[0].assistant.execution;
    try testing.expectEqual(@as(usize, 2), execution.tool_steps.len);
    try testing.expect(execution.turn_effort.?.eql(low));
    try testing.expect(execution.effort_update.?.eql(low));
    try testing.expectEqualStrings(menu.text, execution.toolbox_menu.?.text);
    try testing.expect(execution.runtime_context != null);
    try testing.expect(restored.history[1].assistant.execution.turn_effort.? == .auto);
    try testing.expect(restored.history[1].assistant.execution.effort_update == null);
    try testing.expect(restored.history[2].assistant.execution.turn_effort == null);
}
test "a turn stopped right after fx's summary cut it comes back with its runtime context, and the summary with the copy it saved (D94)" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var model = "m".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .ask, testSeed(&model));
    var fixture: NoteTestSteps = .{};
    fixture.init();
    try s.commitTurn(assistantTurn("one", "1"), types.ConversationLanguage.default());
    var captured = [_][]u8{@constCast("<fx-turn-context>\nmodel: anthropic/claude-fable-5.2\n</fx-turn-context>")};
    const user: types.UserTurn = .{ .text = @constCast("two steps") };
    try s.appendProgress(user, .{ .tool_steps = fixture.steps[0..2], .runtime_context = &captured }, .{});
    var summary = "fx-compactor-v1\n{\"earlier\":\"e\",\"runtime_context\":[\"<fx-turn-context>\\nmodel: anthropic/claude-fable-5.2\\n</fx-turn-context>\"]}".*;
    try s.commitCompaction(.{ .summary = &summary, .removed_turn_count = 1, .compaction_count = 1 }, true, .{ .turns = 1, .tool_steps = 1 });
    const id = try testing.allocator.dupe(u8, s.id());
    defer testing.allocator.free(id);
    s.close();

    const r = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .ask);
    defer r.close();
    var restored = try r.restore(testing.allocator);
    defer restored.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 2), restored.history.len);
    try testing.expectEqualStrings(&summary, restored.history[0].compacted_summary.summary);
    const execution = restored.history[1].interrupted.execution;
    try testing.expectEqual(@as(usize, 1), execution.runtime_context.?.len);
    try testing.expectEqualStrings(captured[0], execution.runtime_context.?[0]);
}

test "a turn's model call records come back on resume at their steps, each saved once" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var model = "m".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .ask, testSeed(&model));
    var fixture: NoteTestSteps = .{};
    fixture.init();
    var calls = [_]types.ModelCallRecord{
        .{ .at_ms = 1_000, .outcome = .failed, .provider = "gateway", .model = "m", .failure = "rate_limited", .retry_after_s = 4 },
        .{ .at_ms = 2_000, .provider = "gateway", .model = "m", .generation_id = "gen_01JC7P5XQ2M8VZ000000000001", .input_tokens = 10 },
        .{ .at_ms = 3_000, .provider = "gateway", .model = "m", .generation_id = "gen_01JC7P5XQ2M8VZ000000000002", .after_tool_step_count = 1 },
        .{ .at_ms = 4_000, .provider = "gateway", .model = "m", .generation_id = "gen_01JC7P5XQ2M8VZ000000000003", .after_tool_step_count = 2 },
    };
    const user: types.UserTurn = .{ .text = @constCast("two steps") };
    try s.appendProgress(user, .{ .tool_steps = fixture.steps[0..1], .model_calls = calls[0..3] }, .{});
    try s.commitTurn(.{ .assistant = .{
        .user = user,
        .assistant = @constCast("done"),
        .execution = .{ .tool_steps = fixture.steps[0..2], .model_calls = &calls },
    } }, types.ConversationLanguage.default());
    const id = try testing.allocator.dupe(u8, s.id());
    defer testing.allocator.free(id);
    s.close();

    const io = io_mod.getIo();
    const log_path = try std.Io.Dir.path.join(testing.allocator, &.{ ".fx", "sessions", "v2", id, "log.jsonl" });
    defer testing.allocator.free(log_path);
    const bytes = try t.tmp.dir.readFileAlloc(io, log_path, testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(bytes);
    try testing.expect(std.mem.find(u8, bytes, superseded_type) == null);
    try testing.expectEqual(@as(usize, 4), std.mem.count(u8, bytes, "\"model_call\""));
    for (calls[1..]) |call| try testing.expectEqual(@as(usize, 1), std.mem.count(u8, bytes, call.generation_id.?));

    const r = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .ask);
    defer r.close();
    var restored = try r.restore(testing.allocator);
    defer restored.deinit(testing.allocator);
    const saved = restored.history[0].assistant.execution.model_calls;
    try testing.expectEqual(calls.len, saved.len);
    for (calls, saved) |want, got| {
        try testing.expectEqual(want.at_ms, got.at_ms);
        try testing.expectEqual(want.outcome, got.outcome);
        try testing.expectEqual(want.after_tool_step_count, got.after_tool_step_count);
        if (want.generation_id) |gen| try testing.expectEqualStrings(gen, got.generation_id.?);
    }
    try testing.expectEqualStrings("rate_limited", saved[0].failure.?);
    try testing.expectEqual(@as(?u32, 4), saved[0].retry_after_s);
}

test "steering delivered after a saved call at the same step goes after it, so the turn is never rewritten" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var model = "m".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .ask, testSeed(&model));
    var first = [_]types.ModelCallRecord{
        .{ .at_ms = 1_000, .provider = "gateway", .model = "m", .generation_id = "gen_01JC7P5XQ2M8VZ000000000001" },
    };
    var both = [_]types.ModelCallRecord{
        first[0],
        .{ .at_ms = 2_000, .provider = "gateway", .model = "m", .generation_id = "gen_01JC7P5XQ2M8VZ000000000002", .after_steering_count = 1 },
    };
    var steering = [_]types.PersistedSteering{.{ .text = @constCast("CHILD_REPORT_TEXT"), .after_tool_step_count = 0 }};
    const user: types.UserTurn = .{ .text = @constCast("wait for the report") };
    try s.appendProgress(user, .{ .model_calls = &first }, .{});
    try s.appendProgress(user, .{ .steering = &steering, .model_calls = &both }, .{});
    try s.commitTurn(.{ .assistant = .{
        .user = user,
        .assistant = @constCast("done"),
        .execution = .{ .steering = &steering, .model_calls = &both },
    } }, types.ConversationLanguage.default());
    const id = try testing.allocator.dupe(u8, s.id());
    defer testing.allocator.free(id);
    s.close();
    const io = io_mod.getIo();
    const log_path = try std.Io.Dir.path.join(testing.allocator, &.{ ".fx", "sessions", "v2", id, "log.jsonl" });
    defer testing.allocator.free(log_path);
    const bytes = try t.tmp.dir.readFileAlloc(io, log_path, testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(bytes);
    try testing.expect(std.mem.find(u8, bytes, superseded_type) == null);
    const call_one = std.mem.find(u8, bytes, first[0].generation_id.?).?;
    const report = std.mem.find(u8, bytes, "CHILD_REPORT_TEXT").?;
    const call_two = std.mem.find(u8, bytes, both[1].generation_id.?).?;
    try testing.expect(call_one < report and report < call_two);
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, bytes, "\"model_call\""));
    const r = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .ask);
    defer r.close();
    var restored = try r.restore(testing.allocator);
    defer restored.deinit(testing.allocator);
    const saved = restored.history[0].assistant.execution.model_calls;
    try testing.expectEqual(@as(usize, 2), saved.len);
    try testing.expectEqual(@as(usize, 0), saved[0].after_steering_count);
    try testing.expectEqual(@as(usize, 1), saved[1].after_steering_count);
}

test "a model call record keeps its request estimate through the session log" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const identity: [32]u8 = @splat(7);
    const record: types.ModelCallRecord = .{
        .at_ms = 1,
        .provider = "gateway",
        .model = "m",
        .input_tokens = 12,
        .request_estimate = .{ .serialized_bytes = 4000, .text_tokens = 900, .estimated_input_tokens = 950, .image_identity = identity },
    };
    var out: std.Io.Writer.Allocating = .init(a);
    try std.json.Stringify.value(record, .{}, &out.writer);
    const decoded = (try decodeModelCall(a, out.written())) orelse return error.TestUnexpectedResult;
    const estimate = decoded.request_estimate orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(u64, 4000), estimate.serialized_bytes);
    try testing.expectEqual(@as(u64, 900), estimate.text_tokens);
    try testing.expectEqual(@as(u64, 950), estimate.estimated_input_tokens);
    try testing.expectEqual(@as(?[32]u8, identity), estimate.image_identity);

    const older = (try decodeModelCall(a, "{\"at_ms\":1,\"provider\":\"gateway\",\"model\":\"m\",\"input_tokens\":12}")) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(?types.RequestEstimate, null), older.request_estimate);
    try testing.expectEqual(@as(?u64, 12), older.input_tokens);
}

test "replay keeps a model call record a newer fx wrote and leaves out one it can't show" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const newer = (try decodeModelCall(a, "{\"at_ms\":1,\"provider\":\"gateway\",\"model\":\"m\",\"cost_usd\":0.01}")).?;
    try testing.expectEqualStrings("gateway", newer.provider);
    try testing.expect((try decodeModelCall(a, "{\"at_ms\":1,\"provider\":\"gateway\",\"model\":\"m\",\"generation_id\":\"gen_\\u001b[2J\"}")) == null);
    try testing.expect((try decodeModelCall(a, "{\"at_ms\":1,\"provider\":\"gateway\",\"model\":\"m\",\"outcome\":\"exploded\"}")) == null);
    try testing.expect((try decodeModelCall(a, "{\"at_ms\":-1,\"provider\":\"gateway\",\"model\":\"m\"}")) == null);
    try testing.expect((try decodeModelCall(a, "not json")) == null);
}

test "the calls a command made through fx mcp call come back on resume with their shell call, tool, and outcome only (D99)" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var model = "m".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .ask, testSeed(&model));
    var fixture: NoteTestSteps = .{};
    fixture.init();
    const user: types.UserTurn = .{ .text = @constCast("page through the list") };
    try testing.expectError(error.NoOpenTurn, s.saveBridgeCall(.{ .call_id = "call-1", .request_id = "fx-mcp-call-0", .tool = "mcp_fixture_echo", .outcome = .completed }));
    try s.appendProgress(user, .{}, .{ .calls = fixture.calls[0..1] });
    const records = [_]types.BridgeCallRecord{
        .{ .call_id = "call-1", .request_id = "fx-mcp-call-1", .tool = "mcp_fixture_echo", .outcome = .completed },
        .{ .call_id = "call-1", .request_id = "fx-mcp-call-2", .tool = "mcp_fixture_echo", .outcome = .completed },
        .{ .call_id = "call-1", .request_id = "fx-mcp-call-3", .tool = "mcp_fixture_echo", .outcome = .failed },
    };
    for (records) |record| try s.saveBridgeCall(record);
    _ = try s.write(&.{.{ .item = .{ .type = bridge_call_type, .data = "{\"call_id\":\"call-1\",\"request_id\":\"fx-mcp-call-4\",\"tool\":\"mcp_fixture_echo\",\"outcome\":\"retried\"}" } }});
    try testing.expectError(error.InvalidBridgeCall, s.saveBridgeCall(.{ .call_id = "call-1", .request_id = "fx-mcp-call-5", .tool = "mcp_\x1b[2J", .outcome = .completed }));
    try s.commitTurn(.{ .assistant = .{
        .user = user,
        .assistant = @constCast("done"),
        .execution = .{ .tool_steps = fixture.steps[0..1] },
    } }, types.ConversationLanguage.default());
    try testing.expectError(error.NoOpenTurn, s.saveBridgeCall(records[0]));
    const id = try testing.allocator.dupe(u8, s.id());
    defer testing.allocator.free(id);
    s.close();

    const io = io_mod.getIo();
    const log_path = try std.Io.Dir.path.join(testing.allocator, &.{ ".fx", "sessions", "v2", id, "log.jsonl" });
    defer testing.allocator.free(log_path);
    const bytes = try t.tmp.dir.readFileAlloc(io, log_path, testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(bytes);
    try testing.expect(std.mem.find(u8, bytes, superseded_type) == null);
    try testing.expectEqual(@as(usize, 4), std.mem.count(u8, bytes, "\"" ++ bridge_call_type ++ "\""));
    try testing.expect(std.mem.find(u8, bytes, "\"data\":{\"call_id\":\"call-1\",\"request_id\":\"fx-mcp-call-1\",\"tool\":\"mcp_fixture_echo\",\"outcome\":\"completed\"}") != null);
    try testing.expect(std.mem.find(u8, bytes, "fx-mcp-call-5") == null);

    const r = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .ask);
    defer r.close();
    var restored = try r.restore(testing.allocator);
    defer restored.deinit(testing.allocator);
    const saved = restored.history[0].assistant.execution.bridge_calls;
    try testing.expectEqual(records.len, saved.len);
    for (records, saved) |want, got| {
        try testing.expectEqualStrings(want.call_id, got.call_id);
        try testing.expectEqualStrings(want.request_id, got.request_id);
        try testing.expectEqualStrings(want.tool, got.tool);
        try testing.expectEqual(want.outcome, got.outcome);
    }
    try testing.expectEqual(@as(usize, 1), restored.history[0].assistant.execution.tool_steps.len);
}

test "a model recovery status is saved in the open turn as the report's JSON" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var model = "m".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .ask, testSeed(&model));
    const user: types.UserTurn = .{ .text = @constCast("page through the list") };
    try s.appendProgress(user, .{}, .{});
    try s.saveModelRecovery(.{ .kind = .waiting, .attempt = 1, .failure = .rate_limited, .text = types.testRecoveryText("Rate limited, next try in 1s") });
    try s.saveModelRecovery(.{ .kind = .recovered, .attempt = 2, .failure = .rate_limited });
    try testing.expectEqual(@as(usize, 2), try countItems(t.store.manager, s.id(), model_recovery_type));
    const id = try testing.allocator.dupe(u8, s.id());
    defer testing.allocator.free(id);
    s.close();

    const io = io_mod.getIo();
    const log_path = try std.Io.Dir.path.join(testing.allocator, &.{ ".fx", "sessions", "v2", id, "log.jsonl" });
    defer testing.allocator.free(log_path);
    const bytes = try t.tmp.dir.readFileAlloc(io, log_path, testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(bytes);
    try testing.expect(std.mem.find(u8, bytes, "\"data\":{\"state\":\"waiting\",\"attempt\":1,\"cause\":\"rate_limited\",\"message\":\"Rate limited, next try in 1s\"}") != null);
    try testing.expect(std.mem.find(u8, bytes, "\"data\":{\"state\":\"recovered\",\"attempt\":2,\"cause\":\"rate_limited\"}") != null);
}

test "a model recovery status with no open turn is not saved" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var model = "m".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .ask, testSeed(&model));
    const user: types.UserTurn = .{ .text = @constCast("asked") };
    try testing.expectError(error.NoOpenTurn, s.saveModelRecovery(.{ .kind = .waiting, .attempt = 1, .failure = .rate_limited }));
    try s.appendProgress(user, .{}, .{});
    try s.commitTurn(.{ .assistant = .{ .user = user, .assistant = @constCast("answered") } }, types.ConversationLanguage.default());
    try testing.expectError(error.NoOpenTurn, s.saveModelRecovery(.{ .kind = .recovered, .attempt = 2, .failure = .rate_limited }));
    try testing.expectEqual(@as(usize, 0), try countItems(t.store.manager, s.id(), model_recovery_type));
    s.close();
}

test "a loaded session leaves model recovery items out of the conversation" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var model = "m".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .ask, testSeed(&model));
    const user: types.UserTurn = .{ .text = @constCast("asked") };
    try s.appendProgress(user, .{}, .{});
    try s.saveModelRecovery(.{ .kind = .waiting, .attempt = 1, .failure = .rate_limited, .text = types.testRecoveryText("Rate limited, next try in 1s") });
    try s.saveModelRecovery(.{ .kind = .recovered, .attempt = 2, .failure = .rate_limited });
    try s.commitTurn(.{ .assistant = .{ .user = user, .assistant = @constCast("answered") } }, types.ConversationLanguage.default());
    try testing.expectEqual(@as(usize, 2), try countItems(t.store.manager, s.id(), model_recovery_type));
    const id = try testing.allocator.dupe(u8, s.id());
    defer testing.allocator.free(id);
    s.close();

    const r = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .ask);
    defer r.close();
    var restored = try r.restore(testing.allocator);
    defer restored.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), restored.history.len);
    try testing.expectEqualStrings("asked", restored.history[0].assistant.user.text);
    try testing.expectEqualStrings("answered", restored.history[0].assistant.assistant);
    try testing.expectEqual(@as(usize, 0), restored.history[0].assistant.execution.tool_steps.len);
}

test "a command cancelled before it printed anything keeps its row on resume (D100)" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var model = "m".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .ask, testSeed(&model));
    const silent: types.ToolCall = .{ .id = "call-silent", .name = "shell", .arguments_json = "{\"command\":\"touch .ready && sleep 30\"}" };
    const printed: types.ToolCall = .{ .id = "call-printed", .name = "shell", .arguments_json = "{\"command\":\"echo hi; sleep 30\"}" };
    const lang = types.ConversationLanguage.default();
    try s.commitTurn(.{ .interrupted = .{ .user = .{ .text = @constCast("silent") }, .tool_call = silent, .cancelled_command = .{}, .terminal_reason = .cancelled } }, lang);
    try s.commitTurn(.{ .interrupted = .{ .user = .{ .text = @constCast("printed") }, .tool_call = printed, .cancelled_command = .{ .command_artifact_handle = "fx-command-printed.log" }, .terminal_reason = .cancelled } }, lang);
    try s.commitTurn(.{ .interrupted = .{ .user = .{ .text = @constCast("no command") }, .tool_call = printed, .terminal_reason = .cancelled } }, lang);
    const id = try testing.allocator.dupe(u8, s.id());
    defer testing.allocator.free(id);
    s.close();

    const io = io_mod.getIo();
    const log_path = try std.Io.Dir.path.join(testing.allocator, &.{ ".fx", "sessions", "v2", id, "log.jsonl" });
    defer testing.allocator.free(log_path);
    const bytes = try t.tmp.dir.readFileAlloc(io, log_path, testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(bytes);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, bytes, "\"" ++ cancelled_command_type ++ "\""));
    const item_at = std.mem.find(u8, bytes, "\"type\":\"" ++ cancelled_command_type ++ "\",\"data\":{\"call_id\":\"call-silent\"},") orelse return error.TestExpectedItem;
    const interruption_at = std.mem.find(u8, bytes, "\"type\":\"interruption\"") orelse return error.TestExpectedInterruption;
    try testing.expect(item_at < interruption_at);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, bytes[item_at..interruption_at], "\n"));
    try testing.expect(std.mem.find(u8, bytes, "\"interruption\",\"data\":{\"reason\":\"cancelled\",\"partial_text\":null,\"command_replay_ref\":null,\"command_replay_bytes\":null,\"command_artifact_ref\":null,") != null);
    try testing.expect(std.mem.find(u8, bytes, "cancelled_command_call_id") == null);

    const r = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .ask);
    defer r.close();
    var restored = try r.restore(testing.allocator);
    defer restored.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 3), restored.history.len);
    const kept = restored.history[0].interrupted.cancelled_command orelse return error.TestExpectedPresentation;
    try testing.expect(kept.output_replay == null);
    try testing.expect(kept.command_artifact_handle == null);
    try testing.expectEqualStrings("call-silent", restored.history[0].interrupted.tool_call.?.id);
    try testing.expectEqualStrings("fx-command-printed.log", restored.history[1].interrupted.cancelled_command.?.command_artifact_handle.?);
    try testing.expect(restored.history[2].interrupted.cancelled_command == null);
}

test "replay reads a cancelled command item a newer fx wrote and leaves out one it can't read (D100)" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try testing.expectEqualStrings("c", (try decodeCancelledCommand(a, "{\"call_id\":\"c\",\"exit_signal\":15}")).?);
    try testing.expect((try decodeCancelledCommand(a, "{\"call_id\":\"\"}")) == null);
    try testing.expect((try decodeCancelledCommand(a, "{\"tool\":\"shell\"}")) == null);
    const long_id = try a.alloc(u8, session_event.max_conversation_identity_bytes + 1);
    @memset(long_id, 'c');
    try testing.expect((try decodeCancelledCommand(a, try a.print("{{\"call_id\":\"{s}\"}}", .{long_id}))) == null);
    try testing.expect((try decodeCancelledCommand(a, "not json")) == null);
}

test "a wait cancelled while it waited keeps its row and names on resume and in a fork (D102)" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var model = "m".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .ask, testSeed(&model));
    const wait: types.ToolCall = .{ .id = "call-wait", .name = "subagent", .arguments_json = "{\"action\":\"wait\"}" };
    const lang = types.ConversationLanguage.default();
    try s.commitTurn(.{ .interrupted = .{ .user = .{ .text = @constCast("named") }, .tool_call = wait, .cancelled_wait = .{ .waited_for = "lander" }, .terminal_reason = .cancelled } }, lang);
    try s.commitTurn(.{ .interrupted = .{ .user = .{ .text = @constCast("unnamed") }, .tool_call = wait, .cancelled_wait = .{}, .terminal_reason = .cancelled } }, lang);
    try s.commitTurn(.{ .interrupted = .{ .user = .{ .text = @constCast("no wait") }, .tool_call = wait, .terminal_reason = .cancelled } }, lang);
    try s.commitTurn(.{ .interrupted = .{ .user = .{ .text = @constCast("later") }, .tool_call = wait, .cancelled_wait = .{ .waited_for = "scout" }, .terminal_reason = .cancelled } }, lang);
    const id = try testing.allocator.dupe(u8, s.id());
    defer testing.allocator.free(id);
    s.close();

    const io = io_mod.getIo();
    const log_path = try std.Io.Dir.path.join(testing.allocator, &.{ ".fx", "sessions", "v2", id, "log.jsonl" });
    defer testing.allocator.free(log_path);
    const bytes = try t.tmp.dir.readFileAlloc(io, log_path, testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(bytes);
    try testing.expectEqual(@as(usize, 3), std.mem.count(u8, bytes, "\"" ++ cancelled_wait_type ++ "\""));
    const item_at = std.mem.find(u8, bytes, "\"type\":\"" ++ cancelled_wait_type ++ "\",\"data\":{\"call_id\":\"call-wait\",\"subagents\":\"lander\"},") orelse return error.TestExpectedItem;
    const interruption_at = std.mem.find(u8, bytes, "\"type\":\"interruption\"") orelse return error.TestExpectedInterruption;
    try testing.expect(item_at < interruption_at);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, bytes[item_at..interruption_at], "\n"));
    try testing.expect(std.mem.find(u8, bytes, "\"type\":\"" ++ cancelled_wait_type ++ "\",\"data\":{\"call_id\":\"call-wait\"},") != null);
    try testing.expect(std.mem.find(u8, bytes, "\"interruption\",\"data\":{\"reason\":\"cancelled\",\"partial_text\":null,\"command_replay_ref\":null,\"command_replay_bytes\":null,\"command_artifact_ref\":null,\"files\":[],\"turn_summary\":null}") != null);
    try testing.expect(std.mem.find(u8, bytes, "cancelled_wait_call_id") == null);
    try testing.expect(std.mem.find(u8, bytes, "cancelled_wait_subagents") == null);

    const r = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .ask);
    defer r.close();
    {
        var restored = try r.restore(testing.allocator);
        defer restored.deinit(testing.allocator);
        try testing.expectEqual(@as(usize, 4), restored.history.len);
        try testing.expectEqualStrings("lander", restored.history[0].interrupted.cancelled_wait.?.waited_for.?);
        try testing.expectEqualStrings("call-wait", restored.history[0].interrupted.tool_call.?.id);
        try testing.expect(restored.history[1].interrupted.cancelled_wait.?.waited_for == null);
        try testing.expect(restored.history[2].interrupted.cancelled_wait == null);
        try testing.expectEqualStrings("scout", restored.history[3].interrupted.cancelled_wait.?.waited_for.?);
    }

    const points = try r.forkPoints(testing.allocator);
    defer Session.freeForkPoints(testing.allocator, points);
    const copy = try r.fork(testing.allocator, .{ .before_turn = points[3].turn, .workspace = "/w", .host = .app });
    defer copy.close();
    var forked = try copy.restore(testing.allocator);
    defer forked.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 3), forked.history.len);
    try testing.expectEqualStrings("lander", forked.history[0].interrupted.cancelled_wait.?.waited_for.?);
    try testing.expect(forked.history[1].interrupted.cancelled_wait.?.waited_for == null);
    try testing.expect(forked.history[2].interrupted.cancelled_wait == null);
}

test "a cancelled wait saves only names a row may show (D102)" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const encode = struct {
        fn run(alloc: Allocator, names: ?[]const u8) ![]u8 {
            return (try encodeCancelledWait(alloc, .{ .interrupted = .{ .reason = .cancelled, .cancelled_wait_call_id = "w", .cancelled_wait_subagents = names } })).?;
        }
    }.run;
    try testing.expectEqualStrings("{\"call_id\":\"w\",\"subagents\":\"lander, scout\"}", try encode(a, "lander, scout"));
    try testing.expectEqualStrings("{\"call_id\":\"w\"}", try encode(a, null));
    try testing.expectEqualStrings("{\"call_id\":\"w\"}", try encode(a, "lander\x1b[2J"));
    const long_names = try a.alloc(u8, max_cancelled_wait_names_bytes + 1);
    @memset(long_names, 'n');
    try testing.expectEqualStrings("{\"call_id\":\"w\"}", try encode(a, long_names));
    try testing.expect(try encodeCancelledWait(a, .{ .interrupted = .{ .reason = .cancelled } }) == null);
}

test "replay reads a cancelled wait item a newer fx wrote and leaves out one it can't read (D102)" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const read = (try decodeCancelledWait(a, "{\"call_id\":\"w\",\"subagents\":\"lander\",\"agents\":[\"lander\"]}")).?;
    try testing.expectEqualStrings("w", read.call_id);
    try testing.expectEqualStrings("lander", read.subagents.?);
    try testing.expect((try decodeCancelledWait(a, "{\"call_id\":\"w\"}")).?.subagents == null);
    try testing.expect(try decodeCancelledWait(a, "{\"call_id\":\"\"}") == null);
    try testing.expect(try decodeCancelledWait(a, "{\"subagents\":\"lander\"}") == null);
    const long_id = try a.alloc(u8, session_event.max_conversation_identity_bytes + 1);
    @memset(long_id, 'c');
    try testing.expect(try decodeCancelledWait(a, try a.print("{{\"call_id\":\"{s}\"}}", .{long_id})) == null);
    try testing.expect(try decodeCancelledWait(a, "{\"call_id\":\"w\",\"subagents\":\"\"}") == null);
    try testing.expect(try decodeCancelledWait(a, "{\"call_id\":\"w\",\"subagents\":\"a\\u001b[2J\"}") == null);
    try testing.expect(try decodeCancelledWait(a, "{\"call_id\":\"w\",\"subagents\":7}") == null);
    try testing.expect(try decodeCancelledWait(a, "not json") == null);
}

test "a message that made its subagent keeps its start on resume, in an item older fx skips (D101)" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var model = "m".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .ask, testSeed(&model));
    const user: types.UserTurn = .{ .text = @constCast("ask the scout twice") };
    var calls = [_]types.ToolCall{
        .{ .id = "call-start", .name = "subagent", .arguments_json = "{\"action\":\"message\",\"agent\":\"scout\",\"message\":\"map it\"}" },
        .{ .id = "call-again", .name = "subagent", .arguments_json = "{\"action\":\"message\",\"agent\":\"scout\",\"message\":\"and this\"}" },
    };
    const sent = "{\"ok\":true,\"result\":\"Sent to scout, which works on it now.\",\"error_code\":null}";
    var results = [_]types.PersistedToolResult{
        .{ .tool_call_id = @constCast("call-start"), .tool_name = @constCast("subagent"), .status = .success, .output = @constCast(sent), .output_bytes = sent.len, .stored_output_bytes = sent.len, .subagent_started = true },
        .{ .tool_call_id = @constCast("call-again"), .tool_name = @constCast("subagent"), .status = .success, .output = @constCast(sent), .output_bytes = sent.len, .stored_output_bytes = sent.len },
    };
    var steps = [_]types.ToolExecutionStep{.{ .tool_calls = &calls, .tool_results = &results }};
    const execution: types.ExecutionMemory = .{ .tool_steps = &steps };
    try s.appendProgress(user, execution, .{});
    var turn: types.HistoryTurn = .{ .assistant = .{ .user = user, .assistant = @constCast("done"), .execution = execution } };
    try s.prepareTurn(&turn);
    defer for (&results) |result| {
        if (result.output_handle) |handle| testing.allocator.free(handle);
        if (result.preview) |preview| testing.allocator.free(preview);
    };
    try s.commitTurn(turn, types.ConversationLanguage.default());
    const id = try testing.allocator.dupe(u8, s.id());
    defer testing.allocator.free(id);
    s.close();

    try testing.expectEqual(@as(usize, 1), try countItems(t.store.manager, id, subagent_started_type));
    const io = io_mod.getIo();
    const log_path = try std.Io.Dir.path.join(testing.allocator, &.{ ".fx", "sessions", "v2", id, "log.jsonl" });
    defer testing.allocator.free(log_path);
    const bytes = try t.tmp.dir.readFileAlloc(io, log_path, testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(bytes);
    const item_at = std.mem.find(u8, bytes, "\"type\":\"" ++ subagent_started_type ++ "\",\"data\":{\"call_id\":\"call-start\"}") orelse return error.TestExpectedItem;
    const result_at = std.mem.find(u8, bytes, "\"call_id\":\"call-start\",\"tool_name\":\"subagent\",\"status\"") orelse return error.TestExpectedResult;
    try testing.expect(result_at < item_at);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, bytes[result_at..item_at], "\n"));
    try testing.expect(std.mem.find(u8, bytes, "\"subagent_started\":") == null);

    const history = try detailHistory(.{ .store = &t.store, .id = id }, testing.allocator);
    defer types.freeHistoryTurnSlice(testing.allocator, history);
    const restored = history[0].assistant.execution.tool_steps[0].tool_results;
    try testing.expect(restored[0].subagent_started);
    try testing.expect(!restored[1].subagent_started);
}

test "replay reads a subagent start a newer fx wrote and leaves out one it can't read (D101)" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try testing.expectEqualStrings("c", (try decodeSubagentStarted(a, "{\"call_id\":\"c\",\"child\":\"k\"}")).?);
    try testing.expect(try decodeSubagentStarted(a, "{\"call_id\":\"\"}") == null);
    try testing.expect(try decodeSubagentStarted(a, "{\"agent\":\"scout\"}") == null);
    const long_id = try a.alloc(u8, session_event.max_conversation_identity_bytes + 1);
    @memset(long_id, 'c');
    try testing.expect(try decodeSubagentStarted(a, try a.print("{{\"call_id\":\"{s}\"}}", .{long_id})) == null);
    try testing.expect(try decodeSubagentStarted(a, "not json") == null);
}

test "a reopened record keeps what its saved call did on resume, in an item older fx skips (D105)" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var model = "m".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .ask, testSeed(&model));
    const user: types.UserTurn = .{ .text = @constCast("look back") };
    var calls = [_]types.ToolCall{
        .{ .id = "call-open", .name = "read_tool_result", .arguments_json = "{\"handle\":\"T51\"}" },
        .{ .id = "call-turn", .name = "read_tool_result", .arguments_json = "{\"handle\":\"M3\"}" },
    };
    const page = "<tool_result handle=\"compacted-T51.txt\">T51 read_file: src/client.rs</tool_result>";
    var results = [_]types.PersistedToolResult{
        .{ .tool_call_id = @constCast("call-open"), .tool_name = @constCast("read_tool_result"), .status = .success, .output = @constCast(page), .output_bytes = page.len, .stored_output_bytes = page.len, .opened_record = .{ .kind = .read, .target = "src/client.rs" } },
        .{ .tool_call_id = @constCast("call-turn"), .tool_name = @constCast("read_tool_result"), .status = .success, .output = @constCast(page), .output_bytes = page.len, .stored_output_bytes = page.len },
    };
    var steps = [_]types.ToolExecutionStep{.{ .tool_calls = &calls, .tool_results = &results }};
    const execution: types.ExecutionMemory = .{ .tool_steps = &steps };
    try s.appendProgress(user, execution, .{});
    var turn: types.HistoryTurn = .{ .assistant = .{ .user = user, .assistant = @constCast("done"), .execution = execution } };
    try s.prepareTurn(&turn);
    defer for (&results) |result| {
        if (result.output_handle) |handle| testing.allocator.free(handle);
        if (result.preview) |preview| testing.allocator.free(preview);
    };
    try s.commitTurn(turn, types.ConversationLanguage.default());
    const id = try testing.allocator.dupe(u8, s.id());
    defer testing.allocator.free(id);
    s.close();

    try testing.expectEqual(@as(usize, 1), try countItems(t.store.manager, id, opened_record_type));
    const io = io_mod.getIo();
    const log_path = try std.Io.Dir.path.join(testing.allocator, &.{ ".fx", "sessions", "v2", id, "log.jsonl" });
    defer testing.allocator.free(log_path);
    const bytes = try t.tmp.dir.readFileAlloc(io, log_path, testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(bytes);
    const item_at = std.mem.find(u8, bytes, "\"type\":\"" ++ opened_record_type ++ "\",\"data\":{\"call_id\":\"call-open\",\"kind\":\"read\",\"target\":\"src/client.rs\"}") orelse return error.TestExpectedItem;
    const result_at = std.mem.find(u8, bytes, "\"call_id\":\"call-open\",\"tool_name\":\"read_tool_result\",\"status\"") orelse return error.TestExpectedResult;
    try testing.expect(result_at < item_at);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, bytes[result_at..item_at], "\n"));
    try testing.expect(std.mem.find(u8, bytes, "\"opened_record\":") == null);

    const history = try detailHistory(.{ .store = &t.store, .id = id }, testing.allocator);
    defer types.freeHistoryTurnSlice(testing.allocator, history);
    const restored = history[0].assistant.execution.tool_steps[0].tool_results;
    try testing.expectEqual(types.OpenedRecord.Kind.read, restored[0].opened_record.?.kind);
    try testing.expectEqualStrings("src/client.rs", restored[0].opened_record.?.target);
    try testing.expect(restored[1].opened_record == null);
}

fn logWithToolResultFieldForTest(alloc: Allocator, log: []const u8, call_id: []const u8, field: []const u8) ![]u8 {
    const marker = try std.mem.concat(alloc, u8, &.{ "\"type\":\"tool_result\",\"data\":{\"call_id\":\"", call_id, "\"" });
    defer alloc.free(marker);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var changed = false;
    var lines = std.mem.splitScalar(u8, log, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        const marker_at = std.mem.find(u8, line, marker) orelse {
            try out.appendSlice(alloc, line);
            try out.append(alloc, '\n');
            continue;
        };
        const data_at = marker_at + "\"type\":\"tool_result\",\"data\":{".len;
        const crc_at = std.mem.findLast(u8, line, ",\"crc\":\"") orelse return error.TestExpectedChecksum;
        const start = out.items.len;
        try out.appendSlice(alloc, line[0..data_at]);
        try out.appendSlice(alloc, field);
        try out.append(alloc, ',');
        try out.appendSlice(alloc, line[data_at..crc_at]);
        const crc = std.hash.crc.@"CRC-32/ISCSI".hash(out.items[start..]);
        try out.print(alloc, ",\"crc\":\"{x:0>8}\"}}\n", .{crc});
        changed = true;
    }
    if (!changed) return error.TestExpectedToolResultLine;
    return out.toOwnedSlice(alloc);
}

test "a tool result piece that holds a reopened record's name fails resume as any unknown field, and no row gets the name (D105)" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var model = "m".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .ask, testSeed(&model));
    const user: types.UserTurn = .{ .text = @constCast("look back") };
    var calls = [_]types.ToolCall{.{ .id = "call-open", .name = "read_tool_result", .arguments_json = "{\"handle\":\"T51\"}" }};
    const page = "<tool_result handle=\"compacted-T51.txt\">T51 read_file: src/client.rs</tool_result>";
    var results = [_]types.PersistedToolResult{
        .{ .tool_call_id = @constCast("call-open"), .tool_name = @constCast("read_tool_result"), .status = .success, .output = @constCast(page), .output_bytes = page.len, .stored_output_bytes = page.len, .opened_record = .{ .kind = .read, .target = "src/client.rs" } },
    };
    var steps = [_]types.ToolExecutionStep{.{ .tool_calls = &calls, .tool_results = &results }};
    const execution: types.ExecutionMemory = .{ .tool_steps = &steps };
    try s.appendProgress(user, execution, .{});
    var turn: types.HistoryTurn = .{ .assistant = .{ .user = user, .assistant = @constCast("done"), .execution = execution } };
    try s.prepareTurn(&turn);
    defer for (&results) |result| {
        if (result.output_handle) |handle| testing.allocator.free(handle);
        if (result.preview) |preview| testing.allocator.free(preview);
    };
    try s.commitTurn(turn, types.ConversationLanguage.default());
    const id = try testing.allocator.dupe(u8, s.id());
    defer testing.allocator.free(id);
    s.close();

    {
        const history = try detailHistory(.{ .store = &t.store, .id = id }, testing.allocator);
        defer types.freeHistoryTurnSlice(testing.allocator, history);
        try testing.expectEqualStrings("src/client.rs", history[0].assistant.execution.tool_steps[0].tool_results[0].opened_record.?.target);
    }

    const io = io_mod.getIo();
    const log_path = try std.Io.Dir.path.join(testing.allocator, &.{ ".fx", "sessions", "v2", id, "log.jsonl" });
    defer testing.allocator.free(log_path);
    const saved = try t.tmp.dir.readFileAlloc(io, log_path, testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(saved);

    const unknown = try logWithToolResultFieldForTest(testing.allocator, saved, "call-open", "\"future_field\":true");
    defer testing.allocator.free(unknown);
    try t.tmp.dir.writeFile(io, .{ .sub_path = log_path, .data = unknown });
    const unknown_failure = if (detailHistory(.{ .store = &t.store, .id = id }, testing.allocator)) |history| {
        types.freeHistoryTurnSlice(testing.allocator, history);
        std.debug.print("resume read a tool result piece with an unknown field\n", .{});
        return error.TestExpectedResumeToFail;
    } else |err| err;

    const long_target = try std.mem.concat(testing.allocator, u8, &.{ "dir/", text_utils.repeat("a", 1500), "/secret.rs" });
    defer testing.allocator.free(long_target);
    const field = try std.mem.concat(testing.allocator, u8, &.{ "\"opened_record\":{\"kind\":\"read\",\"target\":\"", long_target, "\"}" });
    defer testing.allocator.free(field);
    const inline_name = try logWithToolResultFieldForTest(testing.allocator, saved, "call-open", field);
    defer testing.allocator.free(inline_name);
    try t.tmp.dir.writeFile(io, .{ .sub_path = log_path, .data = inline_name });
    if (detailHistory(.{ .store = &t.store, .id = id }, testing.allocator)) |history| {
        defer types.freeHistoryTurnSlice(testing.allocator, history);
        const restored = history[0].assistant.execution.tool_steps[0].tool_results[0].opened_record;
        std.debug.print("resume read the piece, and the result's name is {d} bytes\n", .{if (restored) |record| record.target.len else 0});
        return error.TestExpectedResumeToFail;
    } else |err| try testing.expectEqual(unknown_failure, err);
}

test "replay reads a reopened record a newer fx wrote and leaves out one it can't read (D105)" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const newer = (try decodeOpenedRecord(a, "{\"call_id\":\"c\",\"kind\":\"run\",\"target\":\"git log\",\"tool\":\"shell\"}")).?;
    try testing.expectEqualStrings("c", newer.call_id);
    try testing.expectEqual(types.OpenedRecord.Kind.run, newer.record.kind);
    try testing.expectEqualStrings("git log", newer.record.target);
    try testing.expect(try decodeOpenedRecord(a, "{\"call_id\":\"c\",\"kind\":\"teleport\",\"target\":\"x\"}") == null);
    try testing.expect(try decodeOpenedRecord(a, "{\"call_id\":\"c\",\"kind\":\"read\",\"target\":\"\"}") == null);
    const long_target = try a.alloc(u8, types.OpenedRecord.max_target_bytes + 1);
    @memset(long_target, 'p');
    try testing.expect(try decodeOpenedRecord(a, try a.print("{{\"call_id\":\"c\",\"kind\":\"read\",\"target\":\"{s}\"}}", .{long_target})) == null);
    try testing.expect(try decodeOpenedRecord(a, "{\"call_id\":\"\",\"kind\":\"read\",\"target\":\"a.rs\"}") == null);
    try testing.expect(try decodeOpenedRecord(a, "{\"call_id\":\"c\",\"target\":\"a.rs\"}") == null);
    try testing.expect(try decodeOpenedRecord(a, "not json") == null);
}

test "replay keeps a bridge call record a newer fx wrote and leaves out one it can't show" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const newer = (try decodeBridgeCall(a, "{\"call_id\":\"c\",\"request_id\":\"r\",\"tool\":\"mcp_s_t\",\"outcome\":\"cancelled\",\"elapsed_ms\":4}")).?;
    try testing.expectEqualStrings("mcp_s_t", newer.tool);
    try testing.expectEqual(types.BridgeCallOutcome.cancelled, newer.outcome);
    try testing.expect((try decodeBridgeCall(a, "{\"call_id\":\"c\",\"request_id\":\"r\",\"tool\":\"t\",\"outcome\":\"exploded\"}")) == null);
    try testing.expect((try decodeBridgeCall(a, "{\"call_id\":\"c\",\"request_id\":\"r\",\"tool\":\"t\\u001b]0;x\\u0007\",\"outcome\":\"failed\"}")) == null);
    try testing.expect((try decodeBridgeCall(a, "{\"call_id\":\"\",\"request_id\":\"r\",\"tool\":\"t\",\"outcome\":\"failed\"}")) == null);
    try testing.expect((try decodeBridgeCall(a, "{\"call_id\":\"c\",\"tool\":\"t\",\"outcome\":\"failed\"}")) == null);
    try testing.expect((try decodeBridgeCall(a, "not json")) == null);
}

test "a compaction inside a turn drops the context notes it covers and keeps the later ones on resume (D93)" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var model = "m".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .ask, testSeed(&model));
    var fixture: NoteTestSteps = .{};
    fixture.init();
    var notes = [_]types.PersistedContextNote{
        .{ .text = @constCast("note after one"), .after_tool_step_count = 1 },
        .{ .text = @constCast("note after two"), .after_tool_step_count = 2 },
        .{ .text = @constCast("note after three"), .after_tool_step_count = 3 },
    };
    var steering = [_]types.PersistedSteering{
        .{ .text = @constCast("after one"), .after_tool_step_count = 1 },
        .{ .text = @constCast("after two"), .after_tool_step_count = 2 },
    };
    try s.commitTurn(.{ .assistant = .{
        .user = .{ .text = @constCast("three steps") },
        .assistant = @constCast("done"),
        .execution = .{ .tool_steps = &fixture.steps, .steering = &steering, .context_notes = &notes },
    } }, types.ConversationLanguage.default());
    var first = "steps one and two".*;
    try s.commitCompaction(.{ .summary = &first, .removed_turn_count = 0, .compaction_count = 1 }, false, .{ .tool_steps = 2, .steering = 1 });
    const id = try testing.allocator.dupe(u8, s.id());
    defer testing.allocator.free(id);
    s.close();

    {
        const r = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .ask);
        defer r.close();
        var restored = try r.restore(testing.allocator);
        defer restored.deinit(testing.allocator);
        const kept = restored.history[1].assistant;
        try testing.expectEqual(@as(usize, 1), kept.execution.tool_steps.len);
        try testing.expectEqual(@as(usize, 2), kept.execution.context_notes.len);
        try testing.expectEqualStrings("note after two", kept.execution.context_notes[0].text);
        try testing.expectEqual(@as(usize, 0), kept.execution.context_notes[0].after_tool_step_count);
        try testing.expectEqualStrings("note after three", kept.execution.context_notes[1].text);
        try testing.expectEqual(@as(usize, 1), kept.execution.context_notes[1].after_tool_step_count);
        var second = "all three steps".*;
        try r.commitCompaction(.{ .summary = &second, .removed_turn_count = 0, .compaction_count = 2 }, false, .{ .tool_steps = 1, .steering = 1 });
    }
    const r = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .ask);
    defer r.close();
    var restored = try r.restore(testing.allocator);
    defer restored.deinit(testing.allocator);
    const kept = restored.history[1].assistant;
    try testing.expectEqual(@as(usize, 0), kept.execution.tool_steps.len);
    try testing.expectEqual(@as(usize, 1), kept.execution.context_notes.len);
    try testing.expectEqualStrings("note after three", kept.execution.context_notes[0].text);
    try testing.expectEqual(@as(usize, 0), kept.execution.context_notes[0].after_tool_step_count);
}

test "resume refuses a session whose compaction line is damaged" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var model = "m".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .ask, testSeed(&model));
    try s.commitTurn(assistantTurn("one", "1"), types.ConversationLanguage.default());
    try s.commitTurn(assistantTurn("two", "2"), types.ConversationLanguage.default());
    var summary = "turns one and two".*;
    try s.commitCompaction(.{ .summary = &summary, .removed_turn_count = 2, .compaction_count = 1 }, false, null);
    try s.commitTurn(assistantTurn("three", "3"), types.ConversationLanguage.default());
    const id = try testing.allocator.dupe(u8, s.id());
    defer testing.allocator.free(id);
    s.close();

    const io = io_mod.getIo();
    const log_path = try std.Io.Dir.path.join(testing.allocator, &.{ ".fx", "sessions", "v2", id, "log.jsonl" });
    defer testing.allocator.free(log_path);
    const bytes = try t.tmp.dir.readFileAlloc(io, log_path, testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(bytes);
    const at = std.mem.find(u8, bytes, "turns one and two") orelse return error.TestUnexpectedResult;
    bytes[at] = 'T';
    try t.tmp.dir.writeFile(io, .{ .sub_path = log_path, .data = bytes });

    const r = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .ask);
    defer r.close();
    try testing.expectError(error.InvalidSessionFormat, r.restore(testing.allocator));
}

test "fx session lists every turn with each summary where it happened, as v1 counts it (D32)" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var model = "m".*;
    const language = types.ConversationLanguage.default();
    const s = try Session.create(testing.allocator, &t.store, "/w", .ask, testSeed(&model));
    try s.commitTurn(assistantTurn("one", "1"), language);
    try s.commitTurn(assistantTurn("two", "2"), language);
    var first = "turn one".*;
    try s.commitCompaction(.{ .summary = &first, .removed_turn_count = 1, .compaction_count = 1 }, false, .{ .turns = 1 });
    try s.commitTurn(assistantTurn("three", "3"), language);
    var second = "turns one to three".*;
    try s.commitCompaction(.{ .summary = &second, .removed_turn_count = 2, .compaction_count = 2 }, false, null);
    try s.commitTurn(assistantTurn("four", "4"), language);
    const id = try testing.allocator.dupe(u8, s.id());
    defer testing.allocator.free(id);
    s.close();

    var detail = try readSession(&t.store, testing.allocator, id);
    defer detail.deinit(testing.allocator);
    const Want = struct { prompt: ?[]const u8 = null, summary: ?[]const u8 = null, removed: usize = 0, count: usize = 0 };
    const want = [_]Want{
        .{ .prompt = "one" },
        .{ .prompt = "two" },
        .{ .summary = "turn one", .removed = 2, .count = 1 },
        .{ .prompt = "three" },
        .{ .summary = "turns one to three", .removed = 3, .count = 2 },
        .{ .prompt = "four" },
    };
    try testing.expectEqual(want.len, detail.state.history.len);
    for (want, detail.state.history) |w, got| {
        if (w.summary) |text| {
            try testing.expectEqualStrings(text, got.compacted_summary.summary);
            try testing.expectEqual(w.removed, got.compacted_summary.removed_turn_count);
            try testing.expectEqual(w.count, got.compacted_summary.compaction_count);
        } else try testing.expectEqualStrings(w.prompt.?, got.assistant.user.text);
    }

    const r = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .ask);
    defer r.close();
    var restored = try r.restore(testing.allocator);
    defer restored.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 2), restored.history.len);
    try testing.expectEqualStrings("turns one to three", restored.history[0].compacted_summary.summary);
    try testing.expectEqualStrings("four", restored.history[1].assistant.user.text);
}

test "a piece above the inline limit goes to a blob and comes back whole" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var model = "m".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .ask, testSeed(&model));
    const big = try testing.allocator.alloc(u8, max_inline_piece_bytes + 10);
    defer testing.allocator.free(big);
    @memset(big, 'x');
    try s.commitTurn(assistantTurn("big", big), types.ConversationLanguage.default());
    const id = try testing.allocator.dupe(u8, s.id());
    defer testing.allocator.free(id);
    s.close();

    const r = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .ask);
    defer r.close();
    var restored = try r.restore(testing.allocator);
    defer restored.deinit(testing.allocator);
    try testing.expectEqualStrings(big, restored.history[0].assistant.assistant);
}

test "a failed resume reports v1's error names" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    try testing.expectError(error.NoSavedSessions, Session.resumeSession(testing.allocator, &t.store, .last, "/w", .ask));
    try testing.expectError(error.SessionNotFound, Session.resumeSession(testing.allocator, &t.store, .{ .id = "AAAAAAAAAAAA" }, "/w", .ask));
    try testing.expectEqual(error.SessionBusy, resumeError(error.Busy, .last));
    try testing.expectEqual(error.OneOffSessionNotResumable, resumeError(error.ChildSession, .{ .id = "AAAAAAAAAAAA" }));
    try testing.expectEqual(error.InvalidSessionFormat, resumeError(error.Corrupt, .last));
    try testing.expectEqual(error.UnsupportedSessionFormat, resumeError(error.UnsupportedVersion, .last));
    try testing.expectEqual(error.Io, resumeError(error.Io, .last));
    try testing.expectEqual(error.NoSpaceLeft, resumeError(error.NoSpaceLeft, .last));
    try testing.expectEqual(error.ReadOnlyFileSystem, resumeError(error.ReadOnlyFileSystem, .{ .id = "AAAAAAAAAAAA" }));
}

test "a resumed session gives v1's state and the title the user chose" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var model = "m".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .app, testSeed(&model));
    try s.commitTurn(assistantTurn("q", "a"), types.ConversationLanguage.default());
    try s.rename("Chosen title");
    const id = try testing.allocator.dupe(u8, s.id());
    defer testing.allocator.free(id);
    s.close();

    const r = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .app);
    defer r.close();
    var resumed = try r.durableState(testing.allocator, "/w");
    defer resumed.deinit(testing.allocator);
    try testing.expectEqualStrings(id, resumed.state.id);
    try testing.expectEqualStrings("/w", resumed.state.workspace_root);
    try testing.expectEqual(@as(usize, 1), resumed.state.history.len);
    try testing.expectEqualStrings("m", resumed.state.preferences.model);
    try testing.expectEqualStrings("Chosen title", resumed.title.?);
    try testing.expect(resumed.state.created_at_ms > 0);
    try testing.expect(resumed.state.updated_at_ms >= resumed.state.created_at_ms);
    try testing.expect(!try r.installGeneratedTitle(resumed.state.history, "Generated"));
}

test "the picker lists saved root sessions newest first, without the open one" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var model = "m".*;
    const first = try Session.create(testing.allocator, &t.store, "/w", .app, testSeed(&model));
    try first.commitTurn(assistantTurn("first", "a"), types.ConversationLanguage.default());
    const first_id = try testing.allocator.dupe(u8, first.id());
    defer testing.allocator.free(first_id);
    first.close();
    const empty = try Session.create(testing.allocator, &t.store, "/w", .app, testSeed(&model));
    empty.close();
    io_mod.sleep(2 * std.time.ns_per_ms);
    const second = try Session.create(testing.allocator, &t.store, "/w", .app, testSeed(&model));
    defer second.close();
    try second.commitTurn(assistantTurn("second", "b"), types.ConversationLanguage.default());

    var cancel = std.atomic.Value(bool).init(false);
    var all = try listSummaries(&t.store, testing.allocator, null, &cancel);
    defer {
        for (all.items) |*summary| summary.deinit(testing.allocator);
        all.deinit(testing.allocator);
    }
    try testing.expectEqual(@as(usize, 2), all.items.len);
    try testing.expectEqualStrings(second.id(), all.items[0].id);
    try testing.expectEqualStrings("/w", all.items[0].workspace_root.?);
    try testing.expect(all.items[0].hasResumableContent());

    var others = try listSummaries(&t.store, testing.allocator, second.id(), &cancel);
    defer {
        for (others.items) |*summary| summary.deinit(testing.allocator);
        others.deinit(testing.allocator);
    }
    try testing.expectEqual(@as(usize, 1), others.items.len);
    try testing.expectEqualStrings(first_id, others.items[0].id);

    cancel.store(true, .release);
    try testing.expectError(error.Cancelled, listSummaries(&t.store, testing.allocator, null, &cancel));
}

test "-c resumes the session this host last worked in" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var model = "m".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .app, testSeed(&model));
    try s.commitTurn(assistantTurn("q", "a"), types.ConversationLanguage.default());
    const id = try testing.allocator.dupe(u8, s.id());
    defer testing.allocator.free(id);
    s.close();

    const again = try Session.resumeSession(testing.allocator, &t.store, .last_opened, "/w", .app);
    defer again.close();
    try testing.expectEqualStrings(id, again.id());
    try testing.expectError(error.NoRememberedSession, Session.resumeSession(testing.allocator, &t.store, .last_opened, "/w", .acp));
}

fn pathExists(t: *TestHome, parts: []const []const u8) bool {
    const path = std.Io.Dir.path.join(testing.allocator, parts) catch return false;
    defer testing.allocator.free(path);
    t.tmp.dir.access(io_mod.getIo(), path, .{ .follow_symlinks = false }) catch return false;
    return true;
}

fn countSettings(manager: *sm.Manager, id: []const u8, key: sm.SetKey) !usize {
    var page = try manager.read(testing.allocator, id, .start, .forward, 1000);
    defer page.deinit();
    var n: usize = 0;
    for (page.entries) |entry| {
        const body = entry.body orelse continue;
        if (body == .set and body.set.key == key) n += 1;
    }
    return n;
}

fn toolTurn(user: []const u8, results: []types.PersistedToolResult, steps: []types.ToolExecutionStep) types.HistoryTurn {
    const calls = struct {
        var list = [_]types.ToolCall{.{ .id = "call-1", .name = "shell", .arguments_json = "{}" }};
    };
    steps[0] = .{ .tool_calls = &calls.list, .tool_results = results };
    return .{ .assistant = .{
        .user = .{ .text = @constCast(user) },
        .assistant = @constCast("done"),
        .execution = .{ .tool_steps = steps },
    } };
}

test "a v2 session keeps its bodies as blobs its items list, and never makes a side folder (D44, D48)" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var model = "m".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .ask, testSeed(&model));
    const user: types.UserTurn = .{ .text = @constCast("run it") };
    var results = [_]types.PersistedToolResult{.{
        .tool_call_id = @constCast("call-1"),
        .tool_name = @constCast("shell"),
        .status = .success,
        .output = @constCast("a body kept as a blob"),
        .output_bytes = 21,
        .stored_output_bytes = 21,
    }};
    var steps: [1]types.ToolExecutionStep = undefined;
    var turn = toolTurn("run it", &results, &steps);
    try s.appendProgress(user, turn.assistant.execution, .{});
    try s.prepareTurn(&turn);
    defer testing.allocator.free(results[0].output_handle.?);
    defer testing.allocator.free(results[0].preview.?);
    const handle = results[0].output_handle.?;
    const expected = try result_store.blobHandle(testing.allocator, "a body kept as a blob");
    defer testing.allocator.free(expected);
    try testing.expectEqualStrings(expected, handle);
    try s.commitTurn(turn, types.ConversationLanguage.default());
    const id = try testing.allocator.dupe(u8, s.id());
    defer testing.allocator.free(id);
    s.close();

    try testing.expect(!pathExists(&t, &.{ ".fx", files_dir_name }));
    const hash = artifact_digest.blobHash(handle).?;
    const body = try t.store.manager.getBlob(testing.allocator, id, hash);
    defer testing.allocator.free(body);
    try testing.expectEqualStrings("a body kept as a blob", body);
    try testing.expectEqual(@as(u64, 0), (try t.store.manager.verify(id)).bad_blobs);
    const fork = try t.store.manager.openFork(.{ .source = id, .at = .{ .turn = 1 }, .workspace = "/w", .host = .ask });
    const fork_id = try testing.allocator.dupe(u8, fork.id());
    defer testing.allocator.free(fork_id);
    fork.release();
    const forked = try t.store.manager.getBlob(testing.allocator, fork_id, hash);
    defer testing.allocator.free(forked);
    try testing.expectEqualStrings("a body kept as a blob", forked);

    {
        const r = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .ask);
        defer r.close();
        const page = try result_store.readByRangeManaged(testing.allocator, try r.childCapability(), handle, 1, 64);
        defer testing.allocator.free(page);
        try testing.expect(std.mem.find(u8, page, "kept as a blob") != null);
    }

    const blob_path = try t.store.manager.blobPath(testing.allocator, id, hash);
    defer testing.allocator.free(blob_path);
    try std.Io.Dir.deleteFileAbsolute(io_mod.getIo(), blob_path);
    try testing.expectEqual(@as(u64, 1), (try t.store.manager.verify(id)).bad_blobs);
}

test "a body is stored only while its session is on disk, and a child opens its turn to store one (D44)" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var model = "m".*;
    const parent = try Session.create(testing.allocator, &t.store, "/w", .app, testSeed(&model));
    defer parent.close();
    try parent.commitTurn(assistantTurn("q", "a"), types.ConversationLanguage.default());
    var child_seed = testSeed(&model);
    child_seed.instructions = "be brief";
    const child = try Session.openChild(testing.allocator, &t.store, parent.id(), "ChildSession1", "/w", child_seed);
    defer child.close();
    const capability = try child.childCapability();
    try testing.expectError(error.BlobStoreFailed, capability.putBlob("too early"));
    try child.beginTurn();
    const hash = try capability.putBlob("a child's body");
    try child.commitTurn(assistantTurn("work", "done"), types.ConversationLanguage.default());
    const body = try t.store.manager.getBlob(testing.allocator, child.id(), &hash);
    defer testing.allocator.free(body);
    try testing.expectEqualStrings("a child's body", body);
    try testing.expectEqual(@as(u64, 0), (try t.store.manager.verify(child.id())).bad_blobs);
}

test "a session that never reached the disk takes its terminal folder, and a saved one keeps it (D45)" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var model = "m".*;
    var fx = try io_mod.openOrCreateVerifiedPrivateDirFromDir(t.tmp.dir, ".fx");
    defer fx.close();
    var terminal_root = try io_mod.openOrCreateVerifiedPrivateDir(&fx, terminal_dir_name);
    defer terminal_root.close();

    const unsaved = try Session.create(testing.allocator, &t.store, "/w", .ask, testSeed(&model));
    const unsaved_id = try testing.allocator.dupe(u8, unsaved.id());
    defer testing.allocator.free(unsaved_id);
    var made = try io_mod.openOrCreateVerifiedPrivateDir(&terminal_root, unsaved_id);
    made.close();
    unsaved.close();
    try testing.expect(!pathExists(&t, &.{ ".fx", terminal_dir_name, unsaved_id }));

    const saved = try Session.create(testing.allocator, &t.store, "/w", .ask, testSeed(&model));
    const saved_id = try testing.allocator.dupe(u8, saved.id());
    defer testing.allocator.free(saved_id);
    var kept = try io_mod.openOrCreateVerifiedPrivateDir(&terminal_root, saved_id);
    kept.close();
    try saved.commitTurn(assistantTurn("q", "a"), types.ConversationLanguage.default());
    saved.close();
    try testing.expect(pathExists(&t, &.{ ".fx", terminal_dir_name, saved_id }));

    const landed = try Session.create(testing.allocator, &t.store, "/w", .ask, testSeed(&model));
    const landed_id = try testing.allocator.dupe(u8, landed.id());
    defer testing.allocator.free(landed_id);
    var landed_dir = try io_mod.openOrCreateVerifiedPrivateDir(&terminal_root, landed_id);
    landed_dir.close();
    _ = try landed.handle.append(&.{ .turn_started, .turn_committed });
    landed.close();
    try testing.expect(pathExists(&t, &.{ ".fx", terminal_dir_name, landed_id }));
}

test "recover copies the folders outside the manager, never a link, and says when it left one out" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    const io = io_mod.getIo();
    var model = "m".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .ask, testSeed(&model));
    try s.commitTurn(assistantTurn("q", "a"), types.ConversationLanguage.default());
    const id = try testing.allocator.dupe(u8, s.id());
    defer testing.allocator.free(id);
    s.close();
    {
        var fx = try io_mod.openOrCreateVerifiedPrivateDirFromDir(t.tmp.dir, ".fx");
        defer fx.close();
        var root = try io_mod.openOrCreateVerifiedPrivateDir(&fx, terminal_dir_name);
        defer root.close();
        var owner = try io_mod.openOrCreateVerifiedPrivateDir(&root, id);
        defer owner.close();
        try owner.dir.writeFile(io, .{ .sub_path = "top.txt", .data = "top", .flags = .{ .permissions = .fromMode(0o600) } });
        var nested = try io_mod.openOrCreateVerifiedPrivateDirFromDir(owner.dir, "nested");
        defer nested.close();
        try nested.dir.writeFile(io, .{ .sub_path = "inner.txt", .data = "inner", .flags = .{ .permissions = .fromMode(0o600) } });
        try owner.dir.symLink(io, "/etc/hosts", "link", .{});
    }

    var recovered = try recover(&t.store, testing.allocator, id);
    defer recovered.deinit(testing.allocator);
    try testing.expect(!recovered.files_complete);
    try testing.expectEqual(@as(usize, 1), recovered.history_len);
    const copy = try std.Io.Dir.path.join(testing.allocator, &.{ ".fx", terminal_dir_name, recovered.id });
    defer testing.allocator.free(copy);
    var dir = try t.tmp.dir.openDir(io, copy, .{});
    defer dir.close(io);
    const top = try dir.readFileAlloc(io, "top.txt", testing.allocator, .limited(64));
    defer testing.allocator.free(top);
    try testing.expectEqualStrings("top", top);
    const inner = try dir.readFileAlloc(io, "nested/inner.txt", testing.allocator, .limited(64));
    defer testing.allocator.free(inner);
    try testing.expectEqualStrings("inner", inner);
    const stat = try dir.statFile(io, "nested/inner.txt", .{});
    try testing.expectEqual(@as(u32, 0o600), @as(u32, @intCast(stat.permissions.toMode() & 0o777)));
    try testing.expectError(error.FileNotFound, dir.access(io, "link", .{ .follow_symlinks = false }));

    var copied = try readSession(&t.store, testing.allocator, recovered.id);
    defer copied.deinit(testing.allocator);
    try testing.expectEqualStrings("q", copied.state.history[0].assistant.user.text);
    try testing.expectError(error.SessionNotFound, recover(&t.store, testing.allocator, "NoSuchSession1"));
}

test "a resume makes a hand-made ~/.fx private instead of refusing the session" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var model = "m".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .ask, testSeed(&model));
    const id = try testing.allocator.dupe(u8, s.id());
    defer testing.allocator.free(id);
    try OldSideFolder.commitTurn(&t, s);
    s.close();
    try t.tmp.dir.setFilePermissions(io_mod.getIo(), ".fx", .fromMode(0o755), .{});

    const r = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .ask);
    r.close();
    const stat = try t.tmp.dir.statFile(io_mod.getIo(), ".fx", .{ .follow_symlinks = false });
    try testing.expectEqual(@as(u32, 0o700), @as(u32, @intCast(stat.permissions.toMode() & 0o777)));
}

const OldSideFolder = struct {
    const result_handle = "result-shell-0011223344556677-8899aabbccddeeff.txt";
    const replay_handle = "fx-command-replay-00000000000000000000000000000000-0123456789abcdef.bin";
    const image_name = "image-1.png";
    const png = [_]u8{ 0x89, 'P', 'N', 'G', '\r', '\n', 0x1a, '\n', 0, 0, 0, 13, 'I', 'H', 'D', 'R', 0, 0, 0, 1, 0, 0, 0, 1, 8, 6, 0, 0, 0, 0x1f, 0x15, 0xc4, 0x89 };

    fn write(t: *TestHome, id: []const u8) !void {
        const io = io_mod.getIo();
        var fx = try io_mod.openOrCreateVerifiedPrivateDirFromDir(t.tmp.dir, ".fx");
        defer fx.close();
        var files = try io_mod.openOrCreateVerifiedPrivateDir(&fx, files_dir_name);
        defer files.close();
        var side = try io_mod.openOrCreateVerifiedPrivateDir(&files, id);
        defer side.close();
        try side.dir.createDirPath(io, "tool-results");
        try side.dir.writeFile(io, .{ .sub_path = "tool-results/" ++ result_handle, .data = "an old result body" });
        try side.dir.writeFile(io, .{ .sub_path = "tool-results/compacted-T9.txt", .data = "T9 kept by the compactor before the move" });
        try side.dir.createDirPath(io, "logs/commands");
        try side.dir.writeFile(io, .{ .sub_path = "logs/commands/" ++ replay_handle, .data = "FXRPLY01" });
        try side.dir.createDirPath(io, "images");
        try side.dir.writeFile(io, .{ .sub_path = "images/" ++ image_name, .data = &png });
        try side.dir.createDirPath(io, "client");
        try side.dir.writeFile(io, .{ .sub_path = moved_client_prompt_file, .data = "You run inside Mini." });
        try side.dir.writeFile(io, .{ .sub_path = moved_tool_identities_file, .data = "{\"mcp_mini_read\":{\"server\":\"mini\",\"tool\":\"read\",\"title\":null}}" });
        try side.dir.createDirPath(io, "terminal/state");
        try side.dir.writeFile(io, .{ .sub_path = "terminal/state/terminal-1.json", .data = "{}" });
    }

    fn commitTurn(t: *TestHome, s: *Session) !void {
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(&png, &digest, .{});
        var digest_hex = std.fmt.bytesToHex(digest, .lower);
        const snapshot_path = try std.Io.Dir.path.join(testing.allocator, &.{ t.home, ".fx", files_dir_name, s.id(), "images", image_name });
        defer testing.allocator.free(snapshot_path);
        var images = [_]types.ImageAttachment{.{
            .id = 1,
            .path = @constCast("/Users/example/shot.png"),
            .media_type = @constCast("image/png"),
            .snapshot_path = snapshot_path,
            .snapshot_sha256 = &digest_hex,
        }};
        var results = [_]types.PersistedToolResult{.{
            .tool_call_id = @constCast("call-1"),
            .tool_name = @constCast("shell"),
            .status = .success,
            .output = @constCast("an old result body"),
            .output_bytes = 18,
            .stored_output_bytes = 18,
            .output_handle = @constCast(result_handle),
            .preview = @constCast("an old"),
        }};
        var steps: [1]types.ToolExecutionStep = undefined;
        var turn = toolTurn("look", &results, &steps);
        turn.assistant.user.images = &images;
        try s.commitTurn(turn, types.ConversationLanguage.default());
    }
};

test "an older session moves off its side folder on its first writable open, and its old names still resolve (D47)" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var model = "m".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .acp, testSeed(&model));
    const id = try testing.allocator.dupe(u8, s.id());
    defer testing.allocator.free(id);
    try OldSideFolder.write(&t, id);
    try OldSideFolder.commitTurn(&t, s);
    s.close();

    const r = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .acp);
    defer r.close();
    try testing.expect(!pathExists(&t, &.{ ".fx", files_dir_name, id }));
    try testing.expect(pathExists(&t, &.{ ".fx", terminal_dir_name, id, "terminal", "state", "terminal-1.json" }));
    const capability = try r.childCapability();
    const body = try capability.readBlob(testing.allocator, .tool_results, OldSideFolder.result_handle, 1024);
    defer testing.allocator.free(body);
    try testing.expectEqualStrings("an old result body", body);
    var replay_file = try capability.openBlobFile(testing.allocator, .command_artifacts, OldSideFolder.replay_handle);
    replay_file.close(io_mod.getIo());
    try testing.expectError(error.BlobNotFound, capability.readBlob(testing.allocator, .tool_results, "result-shell-0-0.txt", 1024));
    {
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const records = result_store.compactorStore(capability);
        const names = try records.list(arena);
        var listed = false;
        for (names) |name| listed = listed or std.mem.eql(u8, name, "compacted-T9.txt");
        try testing.expect(listed);
        try testing.expectEqualStrings("T9 kept by the compactor before the move", try records.read(arena, "compacted-T9.txt", 1024));
        try records.write(testing.allocator, "compacted-T9.txt", "T9 kept again");
        try testing.expectEqualStrings("T9 kept again", try records.read(arena, "compacted-T9.txt", 1024));
        var count: usize = 0;
        for (try records.list(arena)) |name| count += @intFromBool(std.mem.eql(u8, name, "compacted-T9.txt"));
        try testing.expectEqual(@as(usize, 1), count);
    }
    var restored = try r.restore(testing.allocator);
    defer restored.deinit(testing.allocator);
    const image = restored.history[0].assistant.user.images[0];
    try testing.expectEqual(@as(?[]u8, null), image.inline_data);
    {
        var read = try image_attachments.loadVerifiedSnapshot(testing.allocator, image, .{});
        defer read.deinit(testing.allocator);
        try testing.expectEqualSlices(u8, &OldSideFolder.png, read.bytes);
    }
    {
        const hash = r.host.moved.get("images/" ++ OldSideFolder.image_name).?;
        const path = try t.store.manager.blobPath(testing.allocator, id, &hash);
        defer testing.allocator.free(path);
        try testing.expectEqualStrings(path, image.blob_path.?);
    }
    const prompt = (try r.clientPrompt(testing.allocator)).?;
    defer testing.allocator.free(prompt);
    try testing.expectEqualStrings("You run inside Mini.", prompt);
    const identities = (try r.toolIdentities(testing.allocator)).?;
    defer testing.allocator.free(identities);
    try testing.expect(std.mem.find(u8, identities, "mcp_mini_read") != null);
    try testing.expectEqual(@as(u64, 0), (try t.store.manager.verify(id)).bad_blobs);

    const image_hash = r.host.moved.get("images/" ++ OldSideFolder.image_name).?;
    const image_blob = try t.store.manager.blobPath(testing.allocator, id, &image_hash);
    defer testing.allocator.free(image_blob);
    try std.Io.Dir.deleteFileAbsolute(io_mod.getIo(), image_blob);
    var without = try r.restore(testing.allocator);
    defer without.deinit(testing.allocator);
    const lost = without.history[0].assistant.user.images[0];
    try testing.expectEqual(@as(?[]u8, null), lost.inline_data);
    try testing.expectEqual(@as(?[]u8, null), lost.blob_path);
    try testing.expect(std.mem.endsWith(u8, lost.snapshot_path.?, "images/" ++ OldSideFolder.image_name));
}

fn recordListings(arena: Allocator, manager: *sm.Manager, id: []const u8) !struct { counts: []usize, records: usize } {
    var page = try manager.read(testing.allocator, id, .start, .forward, 10_000);
    defer page.deinit();
    var counts: std.ArrayList(usize) = .empty;
    var listed: std.array_hash_map.String(void) = .empty;
    for (page.entries) |entry| {
        const body = entry.body orelse continue;
        if (body != .set or body.set.key != .compaction_records) continue;
        const value = try std.json.parseFromSliceLeaky(struct { map: []const u8 }, arena, body.set.value, .{ .allocate = .alloc_always });
        var lists_map = false;
        var count: usize = 0;
        for (body.set.blobs) |hash| {
            if (std.mem.eql(u8, hash, value.map)) {
                lists_map = true;
                continue;
            }
            const slot = try listed.getOrPut(arena, try arena.dupe(u8, hash));
            try testing.expect(!slot.found_existing);
            count += 1;
        }
        try testing.expect(lists_map);
        try counts.append(arena, count);
    }
    return .{ .counts = counts.items, .records = listed.count() };
}

const HeldWrite = struct {
    var held: std.Io.Event = .unset;
    var go: std.Io.Event = .unset;
    var calls = std.atomic.Value(u32).init(0);

    fn arm() void {
        held = .unset;
        go = .unset;
        calls.store(0, .seq_cst);
        write_test_controls.test_hold = hold;
    }

    fn disarm() void {
        write_test_controls.test_hold = null;
    }

    fn hold(_: usize) void {
        if (calls.fetchAdd(1, .seq_cst) != 0) return;
        held.set(io_mod.getIo());
        go.waitUncancelable(io_mod.getIo());
    }

    fn write(session: *Session, text: []const u8, done: *std.atomic.Value(bool), failed: *std.atomic.Value(bool)) void {
        session.setClientPrompt(text) catch failed.store(true, .seq_cst);
        done.store(true, .seq_cst);
    }

    fn childLine(session: *Session, child: []const u8, done: *std.atomic.Value(bool), failed: *std.atomic.Value(bool)) void {
        session.appendChildLines(&.{.{ .spawned = .{ .child = child, .work_id = "w1", .data = "{\"kind\":\"persistent\"}" } }}) catch failed.store(true, .seq_cst);
        done.store(true, .seq_cst);
    }
};

test "a write that took due records makes the session's other writes wait, and a record kept meanwhile stays due (D50)" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var model = "m".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .ask, testSeed(&model));
    defer s.close();
    try s.beginTurn();
    const records = result_store.compactorStore(try s.childCapability());
    try records.write(testing.allocator, "compacted-T1.txt", "T1 first\n");
    try records.write(testing.allocator, "compacted-T2.txt", "T2 second\n");
    HeldWrite.arm();
    defer HeldWrite.disarm();
    var first_done = std.atomic.Value(bool).init(false);
    var second_done = std.atomic.Value(bool).init(false);
    var failed = std.atomic.Value(bool).init(false);
    const first = try std.Thread.spawn(.{}, HeldWrite.write, .{ s, "first", &first_done, &failed });
    HeldWrite.held.waitUncancelable(io_mod.getIo());
    const second = try std.Thread.spawn(.{}, HeldWrite.childLine, .{ s, "1786460757754-kid", &second_done, &failed });
    try records.write(testing.allocator, "compacted-T3.txt", "T3 third\n");
    io_mod.sleep(50 * std.time.ns_per_ms);
    try testing.expect(!first_done.load(.seq_cst));
    try testing.expect(!second_done.load(.seq_cst));
    HeldWrite.go.set(io_mod.getIo());
    first.join();
    second.join();
    try testing.expect(!failed.load(.seq_cst));
    const listings = try recordListings(arena_state.allocator(), t.store.manager, s.id());
    try testing.expectEqualSlices(usize, &.{ 2, 1 }, listings.counts);
}

test "a write whose append fails keeps its records due and lets the next write go (D50)" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var model = "m".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .ask, testSeed(&model));
    defer s.close();
    try s.beginTurn();
    const records = result_store.compactorStore(try s.childCapability());
    try records.write(testing.allocator, "compacted-T1.txt", "T1 first\n");
    if (s.appendChildLines(&.{.{ .finished = .{ .child = "never-spawned", .work_id = "w", .outcome = .ok } }})) |_| {
        return error.TestUnexpectedResult;
    } else |_| {}
    try testing.expectEqual(@as(usize, 0), try countSettings(t.store.manager, s.id(), .compaction_records));
    try s.setClientPrompt("after the failure");
    const listings = try recordListings(arena_state.allocator(), t.store.manager, s.id());
    try testing.expectEqualSlices(usize, &.{1}, listings.counts);
}

test "fuzzed puts and writes list each compactor record once (D50)" {
    try std.testing.fuzz({}, fuzzRecordsListing, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "",
            "\x00",
            "\x00\x02\x00\x03\x01",
            "\x00\x01\x05\x02\x00\x00\x03\x02\x09",
            "\x03\x00\x04\x00\x02\x01\x02\x03\x00\x0d",
        }) ++ @import("fuzz_corpus").session_records_listing.*),
    });
}

test "every saved input of the session_records_listing fuzz target starts with the length of the bytes it holds" {
    try @import("fuzz_seed").expectSavedSlices(@import("fuzz_corpus").session_records_listing);
}

fn fuzzRecordsListing(_: void, smith: *std.testing.Smith) !void {
    var steps: [24]u8 = undefined;
    const len: usize = @intCast(smith.slice(&steps));
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var model = "m".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .ask, testSeed(&model));
    var open = true;
    defer if (open) s.close();
    try s.beginTurn();
    const records = result_store.compactorStore(try s.childCapability());
    var kept: usize = 0;
    var puts: usize = 0;
    var name_buf: [32]u8 = undefined;
    var body_buf: [48]u8 = undefined;
    for (steps[0..len], 0..) |step, index| {
        switch (step % 4) {
            0, 1 => {
                const slot = if (step % 4 == 1 and kept > 0) (step / 4) % kept else blk: {
                    kept += 1;
                    break :blk kept - 1;
                };
                puts += 1;
                const name = try std.mem.print(&name_buf, "compacted-T{d}.txt", .{slot});
                const body = try std.mem.print(&body_buf, "T{d} result {d}\n", .{ slot, puts });
                try records.write(testing.allocator, name, body);
            },
            2 => try s.setClientPrompt(try std.mem.print(&body_buf, "prompt {d}", .{index})),
            else => {
                try s.commitTurn(assistantTurn("step", "done"), types.ConversationLanguage.default());
                try s.beginTurn();
            },
        }
    }
    try s.commitTurn(assistantTurn("last", "done"), types.ConversationLanguage.default());

    var listings_arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer listings_arena.deinit();
    const listings = try recordListings(listings_arena.allocator(), t.store.manager, s.id());
    try testing.expectEqual(puts, listings.records);

    const id = try testing.allocator.dupe(u8, s.id());
    defer testing.allocator.free(id);
    s.close();
    open = false;
    const r = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .ask);
    defer r.close();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const names = try result_store.compactorStore(try r.childCapability()).list(arena_state.allocator());
    try testing.expectEqual(kept, names.len);
}

test "compactor records on v2 are recorded by one setting with the next write, and come back on resume and in a fork (D50)" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var model = "m".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .ask, testSeed(&model));
    try s.beginTurn();
    const records = result_store.compactorStore(try s.childCapability());
    try records.write(testing.allocator, "compacted-T1.txt", "T1 shell: ls\nResult:\nfirst\n");
    try records.write(testing.allocator, "compacted-M1.txt", "M1 the first turn\n");
    try records.write(testing.allocator, "compacted-T1.txt", "T1 shell: ls\nResult:\nreplaced\n");
    try testing.expectEqual(@as(usize, 0), try countSettings(t.store.manager, s.id(), .compaction_records));
    try testing.expectEqualStrings("T1 shell: ls\nResult:\nreplaced\n", try records.read(arena, "compacted-T1.txt", 1024));
    try s.commitTurn(assistantTurn("compact it", "done"), types.ConversationLanguage.default());
    try testing.expectEqual(@as(usize, 1), try countSettings(t.store.manager, s.id(), .compaction_records));
    try s.beginTurn();
    try s.commitTurn(assistantTurn("again", "done again"), types.ConversationLanguage.default());
    try testing.expectEqual(@as(usize, 1), try countSettings(t.store.manager, s.id(), .compaction_records));
    const id = try testing.allocator.dupe(u8, s.id());
    defer testing.allocator.free(id);
    s.close();
    try testing.expect(!pathExists(&t, &.{ ".fx", files_dir_name }));
    try testing.expectEqual(@as(u64, 0), (try t.store.manager.verify(id)).bad_blobs);

    {
        const r = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .ask);
        defer r.close();
        const again = result_store.compactorStore(try r.childCapability());
        const names = try again.list(arena);
        try testing.expectEqual(@as(usize, 2), names.len);
        try testing.expectEqualStrings("T1 shell: ls\nResult:\nreplaced\n", try again.read(arena, "compacted-T1.txt", 1024));
        try testing.expectEqualStrings("M1 the first turn\n", try again.read(arena, "compacted-M1.txt", 1024));
        const page = try result_store.readByRangeManaged(testing.allocator, try r.childCapability(), "compacted-M1.txt", 1, 64);
        defer testing.allocator.free(page);
        try testing.expect(std.mem.find(u8, page, "the first turn") != null);
    }

    const fork = try t.store.manager.openFork(.{ .source = id, .at = .{ .turn = 1 }, .workspace = "/w", .host = .ask });
    const fork_id = try testing.allocator.dupe(u8, fork.id());
    defer testing.allocator.free(fork_id);
    fork.release();
    {
        const f = try Session.resumeSession(testing.allocator, &t.store, .{ .id = fork_id }, "/w", .ask);
        defer f.close();
        try testing.expectEqualStrings("M1 the first turn\n", try result_store.compactorStore(try f.childCapability()).read(arena, "compacted-M1.txt", 1024));
    }
}

test "a web-fetch download on v2 is a read-only blob the model opens by its path (D49)" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var model = "m".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .ask, testSeed(&model));
    defer s.close();
    try s.beginTurn();
    var downloads = try @import("web_fetch_artifacts.zig").Store.initBlobs(testing.allocator, try s.childCapability(), s.id());
    defer downloads.deinit();
    var artifact = try downloads.write(testing.allocator, "application/pdf", "%PDF-1.7 a download");
    defer artifact.deinit(testing.allocator);
    const folder = try s.folderPath(testing.allocator);
    defer testing.allocator.free(folder);
    try testing.expect(std.mem.startsWith(u8, artifact.display_path, folder));
    var file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), artifact.display_path, .{});
    defer file.close(io_mod.getIo());
    var buffer: [64]u8 = undefined;
    const len = try file.readPositionalAll(io_mod.getIo(), &buffer, 0);
    try testing.expectEqualStrings("%PDF-1.7 a download", buffer[0..len]);
    const stat = try file.stat(io_mod.getIo());
    try testing.expectEqual(@as(u32, 0o400), @as(u32, @intCast(stat.permissions.toMode() & 0o777)));
    try testing.expect(!pathExists(&t, &.{ ".fx", files_dir_name }));
}

test "a move cut short is redone on the next open, and old names still resolve (D47)" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var model = "m".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .ask, testSeed(&model));
    const id = try testing.allocator.dupe(u8, s.id());
    defer testing.allocator.free(id);
    try OldSideFolder.commitTurn(&t, s);
    try OldSideFolder.write(&t, id);
    {
        var files_root = (try t.store.openProfileFolder(files_dir_name)).?;
        defer files_root.close();
        var side = (try io_mod.openVerifiedPrivateDirIfPresent(&files_root, id)).?;
        defer side.close();
        try testing.expectEqual(@as(usize, 4), try s.moveOut(&side));
    }
    s.close();
    try testing.expect(pathExists(&t, &.{ ".fx", files_dir_name, id }));
    try testing.expectEqual(@as(usize, 1), try countSettings(t.store.manager, id, .moved_files));

    const r = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .ask);
    defer r.close();
    try testing.expect(!pathExists(&t, &.{ ".fx", files_dir_name, id }));
    try testing.expectEqual(@as(usize, 2), try countSettings(t.store.manager, id, .moved_files));
    try testing.expect(pathExists(&t, &.{ ".fx", terminal_dir_name, id, "terminal", "state", "terminal-1.json" }));
    const body = try (try r.childCapability()).readBlob(testing.allocator, .tool_results, OldSideFolder.result_handle, 1024);
    defer testing.allocator.free(body);
    try testing.expectEqualStrings("an old result body", body);
    try testing.expectEqual(@as(u64, 0), (try t.store.manager.verify(id)).bad_blobs);
}

test "an ACP client's prompt and tool identities are settings, written only when they change (D46)" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var model = "m".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .acp, testSeed(&model));
    try testing.expectEqual(@as(?[]u8, null), try s.clientPrompt(testing.allocator));
    try s.setClientPrompt("You run inside Mini.");
    try s.setClientPrompt("You run inside Mini.");
    try s.setToolIdentities("{\"a\":{\"server\":\"s\",\"tool\":\"t\",\"title\":null}}");
    try s.commitTurn(assistantTurn("q", "a"), types.ConversationLanguage.default());
    try s.setToolIdentities("{\"a\":{\"server\":\"s\",\"tool\":\"t\",\"title\":null}}");
    const id = try testing.allocator.dupe(u8, s.id());
    defer testing.allocator.free(id);
    s.close();
    try testing.expectEqual(@as(usize, 1), try countSettings(t.store.manager, id, .client_prompt));
    try testing.expectEqual(@as(usize, 1), try countSettings(t.store.manager, id, .tool_identities));

    const r = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .acp);
    defer r.close();
    const prompt = (try r.clientPrompt(testing.allocator)).?;
    defer testing.allocator.free(prompt);
    try testing.expectEqualStrings("You run inside Mini.", prompt);
    try r.setClientPrompt("A new prompt.");
    try testing.expectEqual(@as(usize, 2), try countSettings(t.store.manager, id, .client_prompt));
}

fn userItemLists(t: *TestHome, id: []const u8, hash: []const u8) !bool {
    var page = try t.store.manager.read(testing.allocator, id, .start, .forward, 64);
    defer page.deinit();
    for (page.entries) |entry| {
        const body = entry.body orelse continue;
        if (body != .item or !std.mem.eql(u8, body.item.type, "user")) continue;
        for (body.item.blobs) |ref| if (std.mem.eql(u8, ref, hash)) return true;
        return false;
    }
    return error.TestUnexpectedResult;
}

test "a prompt image's bytes ride inside the user's item, and an image without them encodes as v1's (D44)" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var model = "m".*;
    const bytes = OldSideFolder.png ++ [_]u8{ 0x00, 0xff, '"', '\\' };
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(&bytes, &digest, .{});
    var digest_hex = std.fmt.bytesToHex(digest, .lower);
    var images = [_]types.ImageAttachment{.{
        .id = 1,
        .path = @constCast("/Users/example/shot.png"),
        .media_type = @constCast("image/png"),
        .snapshot_path = @constCast("/tmp/fx-snapshots/image-1.png"),
        .snapshot_sha256 = &digest_hex,
        .inline_data = @constCast(&bytes),
    }};
    const v1_image_prefix = "{\"text\":\"look\",\"images\":[{\"id\":1,\"path\":\"/Users/example/shot.png\",\"media_type\":\"image/png\"," ++
        "\"snapshot_path\":\"/tmp/fx-snapshots/image-1.png\"," ++
        "\"snapshot_sha256\":\"5a84b42e05f3301948f95fb3f8255a8f5c2c51c70551b1726afd8e435def96d0\",\"inline_data\":null";
    for ([_]?[]const u8{ null, "host:original" }) |source_ref| {
        images[0].inline_data = @constCast(&bytes);
        images[0].source_ref = if (source_ref) |value| @constCast(value) else null;
        const s = try Session.create(testing.allocator, &t.store, "/w", .app, testSeed(&model));
        var turn = assistantTurn("look", "a png");
        turn.assistant.user.images = &images;
        try s.commitTurn(turn, types.ConversationLanguage.default());
        const id = try testing.allocator.dupe(u8, s.id());
        defer testing.allocator.free(id);
        s.close();

        const r = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .app);
        defer r.close();
        var restored = try r.restore(testing.allocator);
        defer restored.deinit(testing.allocator);
        const image = restored.history[0].assistant.user.images[0];
        try testing.expectEqualSlices(u8, &bytes, image.inline_data.?);
        try testing.expectEqualStrings(&digest_hex, image.snapshot_sha256.?);
        try testing.expectEqualStrings(images[0].path, image.path);
        try testing.expectEqualStrings(images[0].snapshot_path.?, image.snapshot_path.?);
        if (source_ref) |value| {
            try testing.expectEqualStrings(value, image.source_ref.?);
        } else try testing.expectEqual(@as(?[]u8, null), image.source_ref);

        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        images[0].inline_data = null;
        const user: session_event.ConversationUser = .{ .text = "look", .images = &images };
        const ours = try encodePiece(arena.allocator(), .{ .user = user });
        const v1 = if (source_ref != null)
            v1_image_prefix ++ ",\"source_ref\":\"host:original\"}],\"work_id\":null}"
        else
            v1_image_prefix ++ "}],\"work_id\":null}";
        try testing.expectEqualStrings(v1, ours);
        const decoded = (try decodePiece(arena.allocator(), .user, v1, .alloc_always)).user.images[0];
        try testing.expectEqual(@as(?[]u8, null), decoded.inline_data);
        try testing.expectEqualStrings(&digest_hex, decoded.snapshot_sha256.?);
        try testing.expectEqualStrings(images[0].snapshot_path.?, decoded.snapshot_path.?);
        if (source_ref) |value| {
            try testing.expectEqualStrings(value, decoded.source_ref.?);
        } else try testing.expectEqual(@as(?[]u8, null), decoded.source_ref);
    }
}

const UserItem = struct { data: []u8, lists: bool, superseded: usize };

fn firstUserItem(manager: *sm.Manager, id: []const u8, hash: []const u8) !UserItem {
    var page = try manager.read(testing.allocator, id, .start, .forward, 1000);
    defer page.deinit();
    var found: ?UserItem = null;
    var superseded: usize = 0;
    for (page.entries) |entry| {
        const body = entry.body orelse continue;
        if (body != .item) continue;
        if (std.mem.eql(u8, body.item.type, superseded_type)) superseded += 1;
        if (found != null or !std.mem.eql(u8, body.item.type, itemType(.user).?)) continue;
        const lists = for (body.item.blobs) |ref| {
            if (std.mem.eql(u8, ref, hash)) break true;
        } else false;
        found = .{ .data = try testing.allocator.dupe(u8, body.item.data), .lists = lists, .superseded = 0 };
    }
    var item = found orelse return error.TestUnexpectedResult;
    item.superseded = superseded;
    return item;
}

test "a prompt image is saved as its own blob before the request, named in the user's item, and read back with its path (D89)" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var model = "m".*;
    const bytes = OldSideFolder.png ++ [_]u8{ 0x00, 0xff };
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(&bytes, &digest, .{});
    var digest_hex = std.fmt.bytesToHex(digest, .lower);
    const original = [_]types.ImageAttachment{.{
        .id = 1,
        .path = @constCast("/Users/example/shot.png"),
        .media_type = @constCast("image/png"),
        .snapshot_path = @constCast("/tmp/fx-image-snapshots-0000000000000001/image-1.bin"),
        .snapshot_sha256 = &digest_hex,
        .inline_data = @constCast(&bytes),
    }};
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const s = try Session.create(testing.allocator, &t.store, "/w", .app, testSeed(&model));
    const id = try testing.allocator.dupe(u8, s.id());
    defer testing.allocator.free(id);

    var images = original;
    try s.savePromptImages(arena.allocator(), &images);
    const blob_path = try t.store.manager.blobPath(testing.allocator, id, &digest_hex);
    defer testing.allocator.free(blob_path);
    try testing.expectEqualStrings(blob_path, images[0].blob_path.?);
    try testing.expectEqual(@as(?[]u8, null), images[0].inline_data);
    try testing.expect(original[0].inline_data != null);
    {
        var file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), blob_path, .{});
        defer file.close(io_mod.getIo());
        var buffer: [256]u8 = undefined;
        const len = try file.readPositionalAll(io_mod.getIo(), &buffer, 0);
        try testing.expectEqualSlices(u8, &bytes, buffer[0..len]);
    }
    try s.savePromptImages(arena.allocator(), &images);
    try testing.expectEqualStrings(blob_path, images[0].blob_path.?);
    try testing.expectEqual(@as(?[]u8, null), images[0].inline_data);

    try s.appendProgress(.{ .text = @constCast("look"), .images = &images }, .{}, .{});
    var turn = assistantTurn("look", "a png");
    var host_copy = original;
    turn.assistant.user.images = &host_copy;
    try s.commitTurn(turn, types.ConversationLanguage.default());
    s.close();

    const item = try firstUserItem(t.store.manager, id, &digest_hex);
    defer testing.allocator.free(item.data);
    try testing.expectEqual(@as(usize, 0), item.superseded);
    try testing.expect(item.lists);
    const blob_field = try arena.allocator().print("\"blob\":\"{s}\"", .{&digest_hex});
    try testing.expect(std.mem.find(u8, item.data, blob_field) != null);
    try testing.expect(std.mem.find(u8, item.data, "inline_data") == null);
    try testing.expect(std.mem.find(u8, item.data, "fx-image-snapshots") == null);
    try testing.expectEqual(@as(u64, 0), (try t.store.manager.verify(id)).bad_blobs);

    const fork = try t.store.manager.openFork(.{ .source = id, .at = .{ .turn = 1 }, .workspace = "/w", .host = .app });
    const fork_id = try testing.allocator.dupe(u8, fork.id());
    defer testing.allocator.free(fork_id);
    fork.release();
    for ([_][]const u8{ id, fork_id }) |which| {
        const r = try Session.resumeSession(testing.allocator, &t.store, .{ .id = which }, "/w", .app);
        defer r.close();
        var restored = try r.restore(testing.allocator);
        defer restored.deinit(testing.allocator);
        try testing.expectEqual(@as(usize, 1), restored.history.len);
        const image = restored.history[0].assistant.user.images[0];
        try testing.expectEqual(@as(?[]u8, null), image.inline_data);
        try testing.expectEqualStrings(&digest_hex, image.snapshot_sha256.?);
        try testing.expectEqual(@as(?[]u8, null), image.snapshot_path);
        try testing.expectEqualStrings(original[0].path, image.path);
        const path = try t.store.manager.blobPath(testing.allocator, which, &digest_hex);
        defer testing.allocator.free(path);
        try testing.expectEqualStrings(path, image.blob_path.?);
        var read = try image_attachments.loadVerifiedSnapshot(testing.allocator, image, .{});
        defer read.deinit(testing.allocator);
        try testing.expectEqualSlices(u8, &bytes, read.bytes);
    }

    try std.Io.Dir.deleteFileAbsolute(io_mod.getIo(), blob_path);
    const r = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .app);
    defer r.close();
    try testing.expectError(error.InvalidSessionFormat, r.restore(testing.allocator));
}

test "a prompt image the store does not save keeps its bytes inline and gets no path (D89)" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var model = "m".*;
    const bytes = OldSideFolder.png;
    const wrong_digest: [32]u8 = @splat(0xab);
    var wrong = std.fmt.bytesToHex(wrong_digest, .lower);
    var images = [_]types.ImageAttachment{
        .{ .id = 1, .path = @constCast("/Users/example/a.png"), .media_type = @constCast("image/png"), .snapshot_sha256 = &wrong, .inline_data = @constCast(&bytes) },
        .{ .id = 2, .path = @constCast("/Users/example/b.png"), .media_type = @constCast("image/png"), .snapshot_path = @constCast("/Users/example/.fx/sessions/s/images/image-2.bin") },
    };
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const s = try Session.create(testing.allocator, &t.store, "/w", .app, testSeed(&model));
    const id = try testing.allocator.dupe(u8, s.id());
    defer testing.allocator.free(id);
    try s.savePromptImages(arena.allocator(), &images);
    try testing.expectEqual(@as(?[]u8, null), images[0].blob_path);
    try testing.expectEqual(@as(?[]u8, null), images[1].blob_path);
    var turn = assistantTurn("look", "two");
    turn.assistant.user.images = &images;
    try s.commitTurn(turn, types.ConversationLanguage.default());
    s.close();

    const item = try firstUserItem(t.store.manager, id, &wrong);
    defer testing.allocator.free(item.data);
    try testing.expect(std.mem.find(u8, item.data, "\"blob\"") == null);
    const r = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .app);
    defer r.close();
    var restored = try r.restore(testing.allocator);
    defer restored.deinit(testing.allocator);
    const kept = restored.history[0].assistant.user.images;
    try testing.expectEqualSlices(u8, &bytes, kept[0].inline_data.?);
    try testing.expectEqual(@as(?[]u8, null), kept[0].blob_path);
    try testing.expectEqual(@as(?[]u8, null), kept[1].blob_path);
    try testing.expectEqualStrings(images[1].snapshot_path.?, kept[1].snapshot_path.?);
}

fn writesWhateverTheMode(dir: std.Io.Dir) bool {
    const io = io_mod.getIo();
    dir.writeFile(io, .{ .sub_path = ".mode-probe", .data = "" }) catch return false;
    dir.deleteFile(io, ".mode-probe") catch {};
    return true;
}

test "a turn the store cannot start keeps its prompt images inline and does not fail the prompt (D89)" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var model = "m".*;
    const bytes = OldSideFolder.png;
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(&bytes, &digest, .{});
    var digest_hex = std.fmt.bytesToHex(digest, .lower);
    var images = [_]types.ImageAttachment{.{ .id = 1, .path = @constCast("/Users/example/a.png"), .media_type = @constCast("image/png"), .snapshot_sha256 = &digest_hex, .inline_data = @constCast(&bytes) }};
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const s = try Session.create(testing.allocator, &t.store, "/w", .app, testSeed(&model));
    defer s.close();
    const io = io_mod.getIo();
    try std.Io.Dir.cwd().createDirPath(io, t.store.manager.root_path);
    var root = try std.Io.Dir.openDirAbsolute(io, t.store.manager.root_path, .{ .iterate = true });
    defer root.close(io);
    try root.setPermissions(io, .fromMode(0o500));
    defer root.setPermissions(io, .fromMode(0o700)) catch {};
    if (writesWhateverTheMode(root)) return error.SkipZigTest;
    try s.savePromptImages(arena.allocator(), &images);
    try testing.expectEqual(@as(?[]u8, null), images[0].blob_path);
    try testing.expectEqualSlices(u8, &bytes, images[0].inline_data.?);
}

test "an image that arrives with another session's blob path is saved here or written without a blob (D89)" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var model = "m".*;
    const bytes = OldSideFolder.png;
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(&bytes, &digest, .{});
    var digest_hex = std.fmt.bytesToHex(digest, .lower);
    const other_digest: [32]u8 = @splat(0xcd);
    var other_hex = std.fmt.bytesToHex(other_digest, .lower);
    const elsewhere = "/Users/example/.fx/sessions/v2/other/blobs/elsewhere";
    const original = [_]types.ImageAttachment{
        .{ .id = 1, .path = @constCast("/Users/example/a.png"), .media_type = @constCast("image/png"), .snapshot_sha256 = &digest_hex, .inline_data = @constCast(&bytes), .blob_path = @constCast(elsewhere) },
        .{ .id = 2, .path = @constCast("/Users/example/b.png"), .media_type = @constCast("image/png"), .snapshot_path = @constCast("/Users/example/b.bin"), .snapshot_sha256 = &other_hex, .blob_path = @constCast(elsewhere) },
    };
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const s = try Session.create(testing.allocator, &t.store, "/w", .app, testSeed(&model));
    const id = try testing.allocator.dupe(u8, s.id());
    defer testing.allocator.free(id);
    var images = original;
    try s.savePromptImages(arena.allocator(), &images);
    const own = try t.store.manager.blobPath(testing.allocator, id, &digest_hex);
    defer testing.allocator.free(own);
    try testing.expectEqualStrings(own, images[0].blob_path.?);
    try testing.expectEqual(@as(?[]u8, null), images[1].blob_path);

    var turn = assistantTurn("look", "two");
    var host_copy = original;
    turn.assistant.user.images = &host_copy;
    try s.commitTurn(turn, types.ConversationLanguage.default());
    s.close();
    const item = try firstUserItem(t.store.manager, id, &digest_hex);
    defer testing.allocator.free(item.data);
    const own_ref = try arena.allocator().print("\"blob\":\"{s}\"", .{&digest_hex});
    try testing.expect(std.mem.find(u8, item.data, own_ref) != null);
    const other_ref = try arena.allocator().print("\"blob\":\"{s}\"", .{&other_hex});
    try testing.expect(std.mem.find(u8, item.data, other_ref) == null);
    try testing.expect(std.mem.find(u8, item.data, elsewhere) == null);
    try testing.expectEqual(@as(u64, 0), (try t.store.manager.verify(id)).bad_blobs);
}

test "v2 image source refs reject malformed metadata" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    for ([_][]const u8{ "", "bad\nref", text_utils.repeat("x", 513) }) |source_ref| {
        const images = [_]types.ImageAttachment{.{
            .id = 1,
            .path = @constCast("image.png"),
            .media_type = @constCast("image/png"),
            .source_ref = @constCast(source_ref),
        }};
        try testing.expectError(error.InvalidSessionFormat, WireUser.of(alloc, .{ .text = "look", .images = &images }));
        const wire_images = [_]WireUser.WireImage{.{ .id = 1, .path = "image.png", .media_type = "image/png", .source_ref = source_ref }};
        const wire = WireUser{ .text = "look", .images = &wire_images };
        try testing.expectError(error.InvalidSessionFormat, wire.toUser(alloc));
    }
}

const V1Home = struct {
    t: *TestHome,
    arena: std.heap.ArenaAllocator,
    workspace: []const u8 = "",

    fn init(t: *TestHome) !V1Home {
        return .{ .t = t, .arena = .init(testing.allocator) };
    }

    fn deinit(v1: *V1Home) void {
        v1.arena.deinit();
    }

    fn fixture(v1: *V1Home, kind: []const u8, count: usize) ![]const []const u8 {
        const io = io_mod.getIo();
        const a = v1.arena.allocator();
        const root = try std.Io.Dir.path.join(a, &.{ @import("test_paths").source_root, "..", "tests", "fixtures", "v1-sessions" });
        var fixtures = try std.Io.Dir.cwd().openDir(io, root, .{});
        defer fixtures.close(io);
        const manifest = try fixtures.readFileAlloc(io, "manifest.json", a, .limited(1 << 16));
        const Manifest = struct { workspace: []const u8, kinds: std.json.ArrayHashMap([]const []const u8) };
        const parsed = try json_decode.parseFromSliceLeaky(Manifest, a, manifest, .{ .ignore_unknown_fields = true });
        v1.workspace = parsed.workspace;
        const all = parsed.kinds.map.get(kind) orelse return error.FileNotFound;
        if (count > all.len) return error.TestUnexpectedResult;
        const ids = all[0..count];
        var source = try fixtures.openDir(io, kind, .{ .iterate = true });
        defer source.close(io);
        var fx = try io_mod.openOrCreateVerifiedPrivateDirFromDir(v1.t.tmp.dir, profile_paths.root_dir_name);
        defer fx.close();
        var walker = try source.walk(a);
        defer walker.deinit();
        while (try walker.next(io)) |entry| {
            var parts = std.mem.splitScalar(u8, entry.path, std.Io.Dir.path.sep);
            if (std.mem.eql(u8, parts.first(), profile_paths.sessions_dir_name)) if (parts.next()) |id| {
                const left_out = for (all[count..]) |other| {
                    if (std.mem.eql(u8, id, other)) break true;
                } else false;
                if (left_out) continue;
            };
            switch (entry.kind) {
                .directory => fx.dir.createDir(io, entry.path, .fromMode(0o700)) catch |err| switch (err) {
                    error.PathAlreadyExists => {},
                    else => return err,
                },
                .file => try fx.dir.writeFile(io, .{
                    .sub_path = entry.path,
                    .data = try source.readFileAlloc(io, entry.path, a, .limited(1 << 24)),
                    .flags = .{ .permissions = .fromMode(0o600) },
                }),
                else => return error.UnexpectedFixtureEntry,
            }
        }
        for (ids) |id| {
            const folder = try std.Io.Dir.path.join(a, &.{ profile_paths.sessions_dir_name, id });
            const saved_json = try fx.dir.readFileAlloc(io, try std.Io.Dir.path.join(a, &.{ folder, "session.json" }), a, .limited(1 << 20));
            const Saved = struct { updated_at_ms: ?i64 = null };
            const saved = (try json_decode.parseFromSliceLeaky(Saved, a, saved_json, .{ .ignore_unknown_fields = true })).updated_at_ms orelse continue;
            const at: std.Io.Timestamp = .{ .nanoseconds = @as(i96, saved) * std.time.ns_per_ms };
            const log = try std.Io.Dir.path.join(a, &.{ folder, "events.jsonl" });
            _ = fx.dir.statFile(io, log, .{}) catch |err| switch (err) {
                error.FileNotFound => continue,
                else => return err,
            };
            try fx.dir.setTimestamps(io, log, .{ .modify_timestamp = .{ .new = at } });
        }
        return ids;
    }

    fn put(v1: *V1Home, id: []const u8, folder: ?[]const u8, name: []const u8, bytes: []const u8) !void {
        var fx = try io_mod.openOrCreateVerifiedPrivateDirFromDir(v1.t.tmp.dir, profile_paths.root_dir_name);
        defer fx.close();
        var sessions = try io_mod.openOrCreateVerifiedPrivateDir(&fx, profile_paths.sessions_dir_name);
        defer sessions.close();
        var dir = try io_mod.openOrCreateVerifiedPrivateDir(&sessions, id);
        defer dir.close();
        var target = if (folder) |sub| try io_mod.openOrCreateVerifiedPrivateDir(&dir, sub) else null;
        defer if (target) |*value| value.close();
        try (if (target) |value| value.dir else dir.dir).writeFile(io_mod.getIo(), .{ .sub_path = name, .data = bytes, .flags = .{ .permissions = .fromMode(0o600) } });
    }

    fn readableByOthers(v1: *V1Home, ids: []const []const u8) !void {
        const io = io_mod.getIo();
        const a = v1.arena.allocator();
        for (ids) |id| {
            var dir = try v1.t.tmp.dir.openDir(io, try v1.sessionPath(id, ""), .{ .iterate = true });
            defer dir.close(io);
            try dir.setPermissions(io, .fromMode(0o755));
            var walker = try dir.walk(a);
            defer walker.deinit();
            while (try walker.next(io)) |entry| switch (entry.kind) {
                .directory => try dir.setFilePermissions(io, entry.path, .fromMode(0o755), .{}),
                .file => try dir.setFilePermissions(io, entry.path, .fromMode(0o644), .{}),
                else => {},
            };
        }
    }

    fn metadata(v1: *V1Home, id: []const u8) !std.json.ObjectMap {
        const a = v1.arena.allocator();
        const path = try std.Io.Dir.path.join(a, &.{ ".fx", "sessions", id, "session.json" });
        const bytes = try v1.t.tmp.dir.readFileAlloc(io_mod.getIo(), path, a, .limited(1 << 20));
        return (try std.json.parseFromSliceLeaky(std.json.Value, a, bytes, .{})).object;
    }

    fn promptTimes(v1: *V1Home, id: []const u8) ![]const u64 {
        const a = v1.arena.allocator();
        const path = try std.Io.Dir.path.join(a, &.{ ".fx", "sessions", id, "events.jsonl" });
        const bytes = try v1.t.tmp.dir.readFileAlloc(io_mod.getIo(), path, a, .limited(1 << 24));
        var times: std.ArrayList(u64) = .empty;
        var lines = std.mem.splitScalar(u8, bytes, '\n');
        while (lines.next()) |line| {
            if (line.len == 0) continue;
            const event = (try std.json.parseFromSliceLeaky(std.json.Value, a, line, .{})).object;
            if (event.get("event").?.object.get("user") != null) try times.append(a, @intCast(event.get("timestamp_ms").?.integer));
        }
        return times.items;
    }

    fn only(v1: *V1Home, id: []const u8, folder: []const u8) ![]const u8 {
        const a = v1.arena.allocator();
        var dir = try v1.t.tmp.dir.openDir(io_mod.getIo(), try std.Io.Dir.path.join(a, &.{ ".fx", "sessions", id, folder }), .{ .iterate = true });
        defer dir.close(io_mod.getIo());
        var entries = dir.iterate();
        const first = (try entries.next(io_mod.getIo())) orelse return error.FileNotFound;
        if (try entries.next(io_mod.getIo())) |_| return error.TestUnexpectedResult;
        return a.dupe(u8, first.name);
    }

    fn file(v1: *V1Home, id: []const u8, folder: []const u8, name: []const u8) ![]const u8 {
        const a = v1.arena.allocator();
        return v1.t.tmp.dir.readFileAlloc(io_mod.getIo(), try std.Io.Dir.path.join(a, &.{ ".fx", "sessions", id, folder, name }), a, .limited(1 << 24));
    }

    fn tree(v1: *V1Home, id: []const u8, folder: []const u8) !collections.StringArrayMap([]const u8) {
        const io = io_mod.getIo();
        const a = v1.arena.allocator();
        var dir = try v1.t.tmp.dir.openDir(io, try std.Io.Dir.path.join(a, &.{ ".fx", "sessions", id, folder }), .{ .iterate = true });
        defer dir.close(io);
        var files: collections.StringArrayMap([]const u8) = .empty;
        var walker = try dir.walk(a);
        defer walker.deinit();
        while (try walker.next(io)) |entry| if (entry.kind == .file) {
            try files.put(a, try a.dupe(u8, entry.path), try dir.readFileAlloc(io, entry.path, a, .limited(1 << 24)));
        };
        return files;
    }

    fn sessionPath(v1: *V1Home, id: []const u8, rest: []const u8) ![]const u8 {
        return std.Io.Dir.path.join(v1.arena.allocator(), &.{ ".fx", "sessions", id, rest });
    }

    fn exists(t: *TestHome, id: []const u8) bool {
        var buffer: [64]u8 = undefined;
        const path = std.mem.print(&buffer, ".fx/sessions/{s}", .{id}) catch unreachable;
        _ = t.tmp.dir.statFile(io_mod.getIo(), path, .{}) catch return false;
        return true;
    }

    fn read(t: *TestHome, path: []const u8) ![]u8 {
        return t.tmp.dir.readFileAlloc(io_mod.getIo(), path, testing.allocator, .limited(1 << 20));
    }
};

fn openConverted(t: *TestHome, id: []const u8) !*Session {
    return Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .ask);
}

const V1Copy = struct {
    names: std.ArrayList([]u8) = .empty,
    bytes: std.ArrayList([]u8) = .empty,

    fn take(t: *TestHome, id: []const u8) !V1Copy {
        const io = io_mod.getIo();
        var copy: V1Copy = .{};
        errdefer copy.deinit();
        var buffer: [64]u8 = undefined;
        var dir = try t.tmp.dir.openDir(io, try std.mem.print(&buffer, ".fx/sessions/{s}", .{id}), .{ .iterate = true });
        defer dir.close(io);
        var it = dir.iterate();
        while (try it.next(io)) |entry| {
            if (entry.kind != .file or std.mem.eql(u8, entry.name, "session.lock")) continue;
            try copy.names.append(testing.allocator, try testing.allocator.dupe(u8, entry.name));
            try copy.bytes.append(testing.allocator, try dir.readFileAlloc(io, entry.name, testing.allocator, .limited(1 << 20)));
        }
        return copy;
    }

    fn restore(copy: *const V1Copy, v1: *V1Home, id: []const u8) !void {
        for (copy.names.items, copy.bytes.items) |name, bytes| try v1.put(id, null, name, bytes);
    }

    fn deinit(copy: *V1Copy) void {
        for (copy.names.items, copy.bytes.items) |name, bytes| {
            testing.allocator.free(name);
            testing.allocator.free(bytes);
        }
        copy.names.deinit(testing.allocator);
        copy.bytes.deinit(testing.allocator);
    }
};

test "a v1 session converts on its first open, and its v1 folder goes (D55, D60)" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var v1 = try V1Home.init(&t);
    defer v1.deinit();
    const id = (try v1.fixture("cancelled", 1))[0];
    const saved = try v1.metadata(id);
    const prompts = try v1.promptTimes(id);

    const s = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .ask);
    defer s.close();
    var restored = try s.restore(testing.allocator);
    defer restored.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 2), restored.history.len);
    try testing.expectEqualStrings("CONV_FIRST_ANSWER", restored.history[0].assistant.assistant);
    try testing.expectEqualStrings("CONV_PARTIAL", restored.history[1].interrupted.assistant.?);
    try testing.expectEqual(types.InterruptedTerminalReason.cancelled, restored.history[1].interrupted.terminal_reason);
    try testing.expectEqualStrings(saved.get("model").?.string, restored.preferences.?.model);
    try testing.expectEqual(saved.get("created_at_ms").?.integer, restored.created_at_ms);
    try testing.expectEqualStrings(saved.get("conversation_language").?.string, restored.language.bytes[0..restored.language.len]);
    try testing.expect(!V1Home.exists(&t, id));
    var page = try t.store.manager.read(testing.allocator, id, .start, .forward, 64);
    defer page.deinit();
    var starts: std.ArrayList(u64) = .empty;
    defer starts.deinit(testing.allocator);
    for (page.entries) |entry| if (entry.body) |body| if (body == .turn_started) try starts.append(testing.allocator, entry.ts_ms);
    try testing.expectEqualSlices(u64, prompts, starts.items);
}

test "a converted v1 session keeps its title, permission rules and preferences (D56)" {
    const alloc = testing.allocator;
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var v1 = try V1Home.init(&t);
    defer v1.deinit();
    const id = (try v1.fixture("rules", 1))[0];
    const saved = try v1.metadata(id);

    const s = try openConverted(&t, id);
    defer s.close();
    var st = try s.handle.state(alloc);
    defer st.deinit(alloc);
    const title = try std.json.parseFromSliceLeaky([]const u8, v1.arena.allocator(), st.title.?, .{});
    try testing.expectEqualStrings(saved.get("title").?.string, title);
    var restored = try s.restore(alloc);
    defer restored.deinit(alloc);
    const rules = restored.permission_state.?.rules.items;
    try testing.expectEqual(@as(usize, 1), rules.len);
    try testing.expectEqualStrings("shell.run touch conv-allowed", rules[0].display_identity);
    try testing.expect(rules[0].decision == .allow);
    try testing.expectEqualStrings(saved.get("model").?.string, restored.preferences.?.model);
}

test "a converted v1 session's side files keep their old names, and its prompt images become its blobs (D44, D47, D89)" {
    const alloc = testing.allocator;
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var v1 = try V1Home.init(&t);
    defer v1.deinit();
    const id = (try v1.fixture("image", 1))[0];
    const result_name = try v1.only(id, "tool-results");
    const result = try v1.file(id, "tool-results", result_name);
    const image_bytes = try v1.file(id, "images", try v1.only(id, "images"));

    const s = try openConverted(&t, id);
    defer s.close();
    const moved = try std.mem.concat(v1.arena.allocator(), u8, &.{ "tool-results/", result_name });
    const hash = s.host.moved.get(moved) orelse return error.TestUnexpectedResult;
    const body = try t.store.manager.getBlob(alloc, id, &hash);
    defer alloc.free(body);
    try testing.expectEqualStrings(result, body);
    var restored = try s.restore(alloc);
    defer restored.deinit(alloc);
    const image = restored.history[0].assistant.user.images[0];
    try testing.expectEqual(@as(?[]u8, null), image.inline_data);
    {
        var read = try image_attachments.loadVerifiedSnapshot(alloc, image, .{});
        defer read.deinit(alloc);
        try testing.expectEqualSlices(u8, image_bytes, read.bytes);
    }
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(image_bytes, &digest, .{});
    const image_hash = std.fmt.bytesToHex(digest, .lower);
    const blob_path = try t.store.manager.blobPath(alloc, id, &image_hash);
    defer alloc.free(blob_path);
    try testing.expectEqualStrings(blob_path, image.blob_path.?);
    try testing.expectEqual(@as(?[]u8, null), image.snapshot_path);
    try testing.expect(try userItemLists(&t, id, &image_hash));
}

test "a converted v1 session keeps its ACP client's prompt and tool identities (D46)" {
    const alloc = testing.allocator;
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var v1 = try V1Home.init(&t);
    defer v1.deinit();
    const id = (try v1.fixture("acp", 1))[0];
    const saved_prompt = try v1.file(id, "client", "system-prompt.txt");
    const saved_identities = try v1.file(id, "client", "mcp-tool-identities.json");

    const s = try openConverted(&t, id);
    defer s.close();
    const prompt = (try s.clientPrompt(alloc)).?;
    defer alloc.free(prompt);
    try testing.expectEqualStrings(saved_prompt, prompt);
    const identities = (try s.toolIdentities(alloc)).?;
    defer alloc.free(identities);
    try testing.expectEqualStrings(saved_identities, identities);
}

test "a converted v1 session's hosted terminal state lands where v2 keeps it (D45)" {
    const alloc = testing.allocator;
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var v1 = try V1Home.init(&t);
    defer v1.deinit();
    const id = (try v1.fixture("terminal", 1))[0];
    const saved = try v1.tree(id, terminal_dir_name);
    try testing.expect(saved.count() > 0);

    const s = try openConverted(&t, id);
    defer s.close();
    for (saved.keys(), saved.values()) |path, bytes| {
        const moved = try std.Io.Dir.path.join(alloc, &.{ ".fx", terminal_dir_name, id, terminal_dir_name, path });
        defer alloc.free(moved);
        const state = try V1Home.read(&t, moved);
        defer alloc.free(state);
        try testing.expectEqualSlices(u8, bytes, state);
    }
}

test "a v1 session's hosted terminal folders an old fx left readable by others convert, private (D45)" {
    const alloc = testing.allocator;
    const io = io_mod.getIo();
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var v1 = try V1Home.init(&t);
    defer v1.deinit();
    const id = (try v1.fixture("terminal", 1))[0];
    const saved = try v1.tree(id, terminal_dir_name);
    try testing.expect(saved.count() > 0);
    for ([_][]const u8{ "", "/state", "/proofs" }) |sub| {
        const path = try alloc.print("{s}/{s}{s}", .{ try v1.sessionPath(id, ""), terminal_dir_name, sub });
        defer alloc.free(path);
        var dir = try t.tmp.dir.openDir(io, path, .{ .iterate = true });
        defer dir.close(io);
        try dir.setPermissions(io, .fromMode(0o755));
    }

    const s = try openConverted(&t, id);
    defer s.close();
    for (saved.keys(), saved.values()) |path, bytes| {
        const moved = try std.Io.Dir.path.join(alloc, &.{ ".fx", terminal_dir_name, id, terminal_dir_name, path });
        defer alloc.free(moved);
        const state = try V1Home.read(&t, moved);
        defer alloc.free(state);
        try testing.expectEqualSlices(u8, bytes, state);
    }
    const moved = try std.Io.Dir.path.join(alloc, &.{ ".fx", terminal_dir_name, id, terminal_dir_name, "state" });
    defer alloc.free(moved);
    const stat = try t.tmp.dir.statFile(io, moved, .{ .follow_symlinks = false });
    try testing.expectEqual(@as(u32, 0o700), @as(u32, @intCast(stat.permissions.toMode() & 0o777)));
}

test "a v1 session whose hosted terminal state holds an entry the copy can't take converts without it, and its v1 folder keeps it (D56, D62)" {
    const alloc = testing.allocator;
    const io = io_mod.getIo();
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var v1 = try V1Home.init(&t);
    defer v1.deinit();
    const id = (try v1.fixture("terminal", 1))[0];
    var state = try t.tmp.dir.openDir(io, try v1.sessionPath(id, "terminal/state"), .{});
    defer state.close(io);
    state.symLink(io, "elsewhere", "stray-link", .{}) catch return error.SkipZigTest;

    var report = try convertAll(&t.store, alloc);
    defer report.deinit(alloc);
    try testing.expectEqual(@as(usize, 1), report.converted);
    try testing.expectEqual(@as(usize, 0), report.skipped.items.len);
    try testing.expectEqual(@as(usize, 1), report.left_out.items.len);
    const left = report.left_out.items[0].file;
    try testing.expectEqualStrings(id, left.member);
    try testing.expectEqualStrings("terminal/state/stray-link", left.file);
    try testing.expectEqual(LeftOut.Cause.not_regular, left.cause);
    try testing.expect(pathExists(&t, &.{ ".fx", terminal_dir_name, id, "terminal", "state", "record-shell-P1Rx7ZvNXwWFA8DxO1uT2w.json" }));
    try testing.expect(!pathExists(&t, &.{ ".fx", terminal_dir_name, id, "terminal", "state", "stray-link" }));

    var link: [64]u8 = undefined;
    try testing.expectEqualStrings("elsewhere", link[0..try state.readLink(io, "stray-link", &link)]);
    try state.deleteFile(io, "stray-link");
    var again = try convertAll(&t.store, alloc);
    defer again.deinit(alloc);
    try testing.expect(V1Home.exists(&t, id));
    var doctor_report = try doctor(&t.store, alloc, 64, 0, .count);
    defer doctor_report.deinit(alloc);
    try testing.expectEqual(@as(usize, 0), doctor_report.stuck.items.len);
    try testing.expectEqual(@as(usize, 0), doctor_report.unconverted);
    try testing.expectEqual(@as(usize, 1), doctor_report.keeps_left_out);
}

fn writeRecovery(v1: *V1Home, id: []const u8, seq: u64, user: []const u8, partial: []const u8) !void {
    const alloc = testing.allocator;
    const checkpoint: session_codec.RecoveryCheckpoint = .{
        .turn_id = 1,
        .user = .{ .text = @constCast(user) },
        .assistant_source = @constCast(partial),
        .cause = .response_interrupted,
        .action = .continuing_response,
        .authority = .{ .provider = .gateway, .model = @constCast("v1/model") },
        .requested_fast_mode = false,
        .fast_mode = false,
        .max_provider_attempts = 3,
        .consumed_provider_attempts = 1,
    };
    const encoded = try session_codec.encodeRecoveryCheckpoint(alloc, checkpoint);
    defer alloc.free(encoded);
    const bytes = try alloc.print("{{\"conversation_seq\":{d},\"checkpoint\":{s}}}\n", .{ seq, encoded });
    defer alloc.free(bytes);
    try v1.put(id, null, "recovery.json", bytes);
}

test "a v1 turn left open comes back unfinished exactly as v1 shows it (D56)" {
    const alloc = testing.allocator;
    for ([_]enum { checkpoint, open, stale }{ .checkpoint, .open, .stale }) |variant| {
        var t: TestHome = undefined;
        try t.init();
        defer t.deinit();
        var v1 = try V1Home.init(&t);
        defer v1.deinit();
        const id = (try v1.fixture(if (variant == .stale) "plain" else "unfinished", 1))[0];
        switch (variant) {
            .checkpoint => {},
            .open => try t.tmp.dir.deleteFile(io_mod.getIo(), try std.Io.Dir.path.join(v1.arena.allocator(), &.{ ".fx", "sessions", id, "recovery.json" })),
            .stale => try writeRecovery(&v1, id, 2, "CONV_FIRST 1", "never shown"),
        }

        const s = try openConverted(&t, id);
        defer s.close();
        var restored = try s.restore(alloc);
        defer restored.deinit(alloc);
        const last = restored.history[restored.history.len - 1];
        switch (variant) {
            .stale => {
                try testing.expectEqual(@as(usize, 1), restored.history.len);
                try testing.expectEqualStrings("CONV_FIRST_ANSWER", last.assistant.assistant);
            },
            .checkpoint, .open => {
                try testing.expectEqualStrings("CONV_STALL", last.interrupted.user.text);
                try testing.expectEqual(types.InterruptedTerminalReason.failed, last.interrupted.terminal_reason);
                if (variant == .checkpoint) try testing.expectEqualStrings("CONV_PARTIAL_REPLY", last.interrupted.assistant.?);
            },
        }
    }
}

test "a compaction inside an open v1 turn that kept an earlier turn leaves out what it covered there (D87)" {
    const alloc = testing.allocator;
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var v1 = try V1Home.init(&t);
    defer v1.deinit();
    const a = v1.arena.allocator();
    const id = (try v1.fixture("unfinished", 1))[0];
    var lines: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, try v1.file(id, "", "events.jsonl"), '\n');
    while (it.next()) |line| if (line.len > 0) try lines.append(a, line);
    try testing.expectEqual(@as(usize, 8), lines.items.len);
    const Line = struct { from: usize, call: ?[]const u8 = null };
    const plan = [_]Line{
        .{ .from = 0 },               .{ .from = 5, .call = "c1" }, .{ .from = 6, .call = "c1" },
        .{ .from = 5, .call = "c2" }, .{ .from = 6, .call = "c2" }, .{ .from = 1 },
        .{ .from = 2 },               .{ .from = 3 },               .{ .from = 4 },
        .{ .from = 5 },               .{ .from = 6 },               .{ .from = 7 },
    };
    var events: std.Io.Writer.Allocating = .init(a);
    for (plan, 1..) |line, seq| {
        var text = try std.mem.replaceOwned(u8, a, lines.items[line.from], try a.print("\"seq\":{d},", .{line.from + 1}), try a.print("\"seq\":{d},", .{seq}));
        if (line.call) |call| text = try std.mem.replaceOwned(u8, a, text, "conv-stall-run", call);
        if (line.from == 7) text = try std.mem.replaceOwned(u8, a, text, "\"covers_through_seq\":7", "\"covers_through_seq\":3");
        try events.writer.print("{s}\n", .{text});
    }
    try v1.put(id, null, "events.jsonl", events.written());
    try v1.put(id, null, "recovery.json", try std.mem.replaceOwned(u8, a, try v1.file(id, "", "recovery.json"), "\"conversation_seq\":8", "\"conversation_seq\":12"));

    const s = try openConverted(&t, id);
    defer s.close();
    var restored = try s.restore(alloc);
    defer restored.deinit(alloc);
    try testing.expectEqual(@as(usize, 3), restored.history.len);
    const first = restored.history[1].assistant;
    try testing.expectEqualStrings("CONV_FIRST", first.user.text);
    try testing.expectEqual(@as(usize, 1), first.execution.tool_steps.len);
    try testing.expectEqualStrings("c2", first.execution.tool_steps[0].tool_calls[0].id);
    try testing.expectEqualStrings("CONV_PARTIAL_REPLY", restored.history[2].interrupted.assistant.?);
}

test "a v1 session another process holds answers busy, and converts nothing (D38)" {
    const alloc = testing.allocator;
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var v1 = try V1Home.init(&t);
    defer v1.deinit();
    const roots = try v1.fixture("plain", 1);
    const v1_held_id = roots[0];
    {
        var v1_store = try session_store.Store.initReadOnlyFromHome(alloc, t.store.home, "/");
        defer v1_store.deinit(alloc);
        var holder = try v1_conversion.lockFamily(alloc, &v1_store, v1_held_id, 0, &t.store.problem);
        defer holder.release();
        try testing.expectError(error.SessionBusy, Session.resumeSessionWithoutWaiting(alloc, &t.store, .{ .id = v1_held_id }, "/w", .app));
        try testing.expectError(error.NotFound, t.store.manager.peek(alloc, v1_held_id));
        try testing.expect(V1Home.exists(&t, v1_held_id));
    }
    const s = try openConverted(&t, v1_held_id);
    s.close();
}

test "an unreadable v1 session is refused with its file and reason, and nothing is half converted (D61)" {
    const alloc = testing.allocator;
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var v1 = try V1Home.init(&t);
    defer v1.deinit();
    const roots = try v1.fixture("plain", 1);
    const v1_torn_id = roots[0];
    const log = try V1Home.read(&t, try v1.sessionPath(v1_torn_id, "events.jsonl"));
    defer alloc.free(log);
    const damaged = try std.mem.concat(alloc, u8, &.{ log, "{ not json\n" });
    defer alloc.free(damaged);
    try v1.put(v1_torn_id, null, "events.jsonl", damaged);

    try testing.expectError(error.InvalidSessionFormat, openConverted(&t, v1_torn_id));
    const line = std.mem.count(u8, log, "\n") + 1;
    var buffer: [64]u8 = undefined;
    try testing.expectEqualStrings(try std.mem.print(&buffer, "events.jsonl line {d} is not valid JSON", .{line}), t.store.conversionProblem().?);
    try testing.expectError(error.NotFound, t.store.manager.peek(alloc, v1_torn_id));
    if (t.tmp.dir.openDir(io_mod.getIo(), ".fx/sessions/v2/.tmp", .{ .iterate = true })) |opened_staging| {
        var staging = opened_staging;
        defer staging.close(io_mod.getIo());
        var it = staging.iterate();
        try testing.expect(try it.next(io_mod.getIo()) == null);
    } else |err| try testing.expectEqual(error.FileNotFound, err);
    const after = try V1Home.read(&t, try v1.sessionPath(v1_torn_id, "events.jsonl"));
    defer alloc.free(after);
    try testing.expectEqualStrings(damaged, after);
}

test "recover salvages a damaged v1 session into a fresh v2 root and leaves its v1 folder as it was (D64)" {
    const alloc = testing.allocator;
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var v1 = try V1Home.init(&t);
    defer v1.deinit();
    const torn = (try v1.fixture("cancelled", 1))[0];
    const log = try V1Home.read(&t, try v1.sessionPath(torn, "events.jsonl"));
    defer alloc.free(log);
    const damaged = try std.mem.concat(alloc, u8, &.{ log, "{ not json\n" });
    defer alloc.free(damaged);
    try v1.put(torn, null, "events.jsonl", damaged);

    var recovered = try recover(&t.store, alloc, torn);
    defer recovered.deinit(alloc);
    try testing.expectEqual(@as(usize, 2), recovered.history_len);
    try testing.expect(!std.mem.eql(u8, recovered.id, torn));
    var copy = try t.store.manager.peek(alloc, recovered.id);
    defer copy.deinit(alloc);
    try testing.expectEqual(sm.Role.root, copy.role);
    try testing.expectError(error.NotFound, t.store.manager.peek(alloc, torn));
    const after = try V1Home.read(&t, try v1.sessionPath(torn, "events.jsonl"));
    defer alloc.free(after);
    try testing.expectEqualStrings(damaged, after);

    const whole = (try v1.fixture("plain", 1))[0];
    try testing.expectError(error.SessionRecoveryNotNeeded, recover(&t.store, alloc, whole));
    try testing.expectError(error.SessionNotFound, recover(&t.store, alloc, "v1-none"));
}

test "recover on a v1 session an old fx left readable by others answers that none is needed, salvages a damaged one, and both convert (D61, D64)" {
    const alloc = testing.allocator;
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var v1 = try V1Home.init(&t);
    defer v1.deinit();
    const family = try v1.fixture("family", 3);
    try v1.readableByOthers(family);
    try testing.expectError(error.SessionRecoveryNotNeeded, recover(&t.store, alloc, family[0]));

    const torn = (try v1.fixture("cancelled", 1))[0];
    const log = try V1Home.read(&t, try v1.sessionPath(torn, "events.jsonl"));
    defer alloc.free(log);
    const damaged = try std.mem.concat(alloc, u8, &.{ log, "{ not json\n" });
    defer alloc.free(damaged);
    try v1.put(torn, null, "events.jsonl", damaged);
    try v1.readableByOthers(&.{torn});
    var recovered = try recover(&t.store, alloc, torn);
    defer recovered.deinit(alloc);
    try testing.expectEqual(@as(usize, 2), recovered.history_len);
    const after = try V1Home.read(&t, try v1.sessionPath(torn, "events.jsonl"));
    defer alloc.free(after);
    try testing.expectEqualStrings(damaged, after);
    const lock = try t.tmp.dir.statFile(io_mod.getIo(), try v1.sessionPath(torn, "session.lock"), .{ .follow_symlinks = false });
    try testing.expectEqual(@as(u32, 0o644), @as(u32, @intCast(lock.permissions.toMode() & 0o777)));

    const s = try openConverted(&t, family[0]);
    s.close();
    var copy = try t.store.manager.peek(alloc, family[0]);
    defer copy.deinit(alloc);
    try testing.expectEqual(sm.Role.root, copy.role);
}

test "recover on a v1 session whose lock file others can write says its storage is unsafe, not that it is corrupt" {
    const alloc = testing.allocator;
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var v1 = try V1Home.init(&t);
    defer v1.deinit();
    const id = (try v1.fixture("plain", 1))[0];
    try t.tmp.dir.setFilePermissions(io_mod.getIo(), try v1.sessionPath(id, "session.lock"), .fromMode(0o666), .{});
    const err = if (recover(&t.store, alloc, id)) |recovered| {
        var value = recovered;
        value.deinit(alloc);
        return error.TestUnexpectedResult;
    } else |err| err;
    try testing.expectEqual(error.DurablePathUnsafe, commandError(err));
}

test "a v1 family whose subagent folder others can write: recover refuses it as unsafe, conversion as unreadable, and every member keeps its v1 folder (D61)" {
    const alloc = testing.allocator;
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var v1 = try V1Home.init(&t);
    defer v1.deinit();
    const family = try v1.fixture("family", 3);
    try t.tmp.dir.setFilePermissions(io_mod.getIo(), try v1.sessionPath(family[0], "subagent"), .fromMode(0o777), .{});
    const err = if (recover(&t.store, alloc, family[0])) |recovered| {
        var value = recovered;
        value.deinit(alloc);
        return error.TestUnexpectedResult;
    } else |err| err;
    try testing.expectEqual(error.DurablePathUnsafe, commandError(err));
    try testing.expectError(error.InvalidSessionFormat, openConverted(&t, family[0]));
    for (family) |id| try testing.expect(V1Home.exists(&t, id));
    try testing.expectError(error.NotFound, t.store.manager.peek(alloc, family[0]));
}

test "recover copies a v1 conversation without saved rules it can't read and leaves its v1 folder as it was (D72)" {
    const alloc = testing.allocator;
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var v1 = try V1Home.init(&t);
    defer v1.deinit();
    const id = (try v1.fixture("rules", 1))[0];
    for ([_][]const u8{ "{broken", "" }) |rules| {
        try v1.put(id, null, "permissions.json", rules);
        try testing.expectError(error.InvalidSessionFormat, openConverted(&t, id));
        var recovered = try recover(&t.store, alloc, id);
        defer recovered.deinit(alloc);
        try testing.expect(recovered.permission_rules_dropped);
        try testing.expectEqual(@as(usize, 1), recovered.history_len);
        try testing.expect(!std.mem.eql(u8, recovered.id, id));
        var copy = try t.store.manager.peek(alloc, recovered.id);
        defer copy.deinit(alloc);
        try testing.expectEqual(sm.Role.root, copy.role);
        const after = try V1Home.read(&t, try v1.sessionPath(id, "permissions.json"));
        defer alloc.free(after);
        try testing.expectEqualStrings(rules, after);
    }
}

test "doctor told to stop leaves no older-fx scan unfinished when no older fx saved anything" {
    const alloc = testing.allocator;
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    const Always = struct {
        fn requested(_: *anyopaque) bool {
            return true;
        }
    };
    var context: u8 = 0;
    var report = try doctorWith(&t.store, alloc, .{
        .limit = 64,
        .now_ms = io_mod.milliTimestamp(),
        .orphans = .count,
        .blobs = .exists,
        .stop = .{ .context = &context, .requested = Always.requested },
    });
    defer report.deinit(alloc);
    try testing.expectEqual(@as(usize, 0), report.sessions);
    try testing.expectEqual(@as(usize, 0), report.unfinished);
    try testing.expect(!report.v1_incomplete);
}

test "doctor told to stop counts the sessions it did not finish, and reports its progress" {
    const alloc = testing.allocator;
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var model = "m".*;
    for ([_][]const u8{ "first", "second" }) |text| {
        const s = try Session.create(alloc, &t.store, "/w", .app, testSeed(&model));
        defer s.close();
        try s.commitTurn(assistantTurn(text, "a"), types.ConversationLanguage.default());
    }
    var v1 = try V1Home.init(&t);
    defer v1.deinit();
    _ = try v1.fixture("plain", 2);

    const Watch = struct {
        stop: bool,
        calls: [4][2]usize = undefined,
        len: usize = 0,

        fn requested(context: *anyopaque) bool {
            const self: *@This() = @ptrCast(@alignCast(context));
            return self.stop;
        }

        fn report(context: *anyopaque, done: usize, total: usize) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            if (self.len < self.calls.len) self.calls[self.len] = .{ done, total };
            self.len += 1;
        }
    };

    var stopped: Watch = .{ .stop = true };
    var cut = try doctorWith(&t.store, alloc, .{
        .limit = 64,
        .now_ms = io_mod.milliTimestamp(),
        .orphans = .count,
        .blobs = .exists,
        .stop = .{ .context = &stopped, .requested = Watch.requested },
        .progress = .{ .context = &stopped, .report = Watch.report },
    });
    defer cut.deinit(alloc);
    const total = cut.sessions;
    try testing.expect(total >= 2);
    try testing.expectEqual(@as(usize, 0), cut.checked);
    try testing.expectEqual(total, cut.unfinished);
    try testing.expect(cut.v1_incomplete);
    try testing.expectEqual(@as(usize, 0), cut.damaged.items.len);
    try testing.expectEqual(total + 1, stopped.len);
    for (stopped.calls[0..stopped.len], 0..) |call, done| try testing.expectEqualSlices(usize, &.{ done, total }, &call);

    var running: Watch = .{ .stop = false };
    var whole = try doctorWith(&t.store, alloc, .{
        .limit = 64,
        .now_ms = io_mod.milliTimestamp(),
        .orphans = .count,
        .blobs = .exists,
        .stop = .{ .context = &running, .requested = Watch.requested },
    });
    defer whole.deinit(alloc);
    try testing.expectEqual(whole.sessions + whole.unconverted, whole.checked);
    try testing.expectEqual(@as(usize, 0), whole.unfinished);
    try testing.expect(!whole.v1_incomplete);
    try testing.expectEqual(@as(usize, 4), whole.sessions + whole.unconverted);
    try testing.expectEqual(@as(usize, 0), whole.damaged.items.len);
}

test "doctor counts sessions an older fx saved and names each that can't be converted with what recover copies (D73)" {
    const alloc = testing.allocator;
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var v1 = try V1Home.init(&t);
    defer v1.deinit();
    _ = try v1.fixture("plain", 3);
    const ruleless = (try v1.fixture("rules", 1))[0];
    try v1.put(ruleless, null, "permissions.json", "{broken");
    const torn = (try v1.fixture("cancelled", 1))[0];
    const log = try V1Home.read(&t, try v1.sessionPath(torn, "events.jsonl"));
    defer alloc.free(log);
    const damaged = try std.mem.concat(alloc, u8, &.{ log, "{ not json\n" });
    defer alloc.free(damaged);
    try v1.put(torn, null, "events.jsonl", damaged);

    var report = try doctor(&t.store, alloc, 100, io_mod.milliTimestamp(), .count);
    defer report.deinit(alloc);
    try testing.expectEqual(@as(usize, 0), report.sessions);
    try testing.expectEqual(@as(usize, 5), report.unconverted);
    try testing.expectEqual(@as(usize, 2), report.stuck.items.len);
    for (report.stuck.items) |stuck| {
        if (std.mem.eql(u8, stuck.id, ruleless)) {
            try testing.expect(stuck.recover == .without_rules);
            try testing.expect(std.mem.find(u8, stuck.reason, "permissions.json") != null);
        } else {
            try testing.expectEqualStrings(torn, stuck.id);
            try testing.expect(stuck.recover == .good_turns);
        }
    }
    try testing.expectError(error.NotFound, t.store.manager.peek(alloc, ruleless));
    try testing.expectError(error.NotFound, t.store.manager.peek(alloc, torn));
}

test "recover leaves out a kept side file that is gone or not the bytes its name records, and says so (D74)" {
    const alloc = testing.allocator;
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var v1 = try V1Home.init(&t);
    defer v1.deinit();
    const id = (try v1.fixture("side", 1))[0];
    const log = try V1Home.read(&t, try v1.sessionPath(id, "events.jsonl"));
    defer alloc.free(log);
    const torn = try std.mem.concat(alloc, u8, &.{ log, "{ not json\n" });
    defer alloc.free(torn);
    try v1.put(id, null, "events.jsonl", torn);
    const artifact = "result-shell-70a192405eaee816-83e94389437f0489.txt";
    const original = try V1Home.read(&t, try v1.sessionPath(id, "tool-results/" ++ artifact));
    defer alloc.free(original);
    {
        var whole = try recover(&t.store, alloc, id);
        defer whole.deinit(alloc);
        try testing.expect(whole.files_complete);
    }
    const changed = try alloc.dupe(u8, original);
    defer alloc.free(changed);
    changed[0] ^= 1;
    for ([_]bool{ false, true }) |gone| {
        if (gone) {
            const path = try std.mem.concat(alloc, u8, &.{ ".fx/sessions/", id, "/tool-results/", artifact });
            defer alloc.free(path);
            try t.tmp.dir.deleteFile(io_mod.getIo(), path);
        } else try v1.put(id, "tool-results", artifact, changed);
        var recovered = try recover(&t.store, alloc, id);
        defer recovered.deinit(alloc);
        try testing.expect(!recovered.files_complete);
        const r = try Session.resumeSession(alloc, &t.store, .{ .id = recovered.id }, "/w", .ask);
        defer r.close();
        var restored = try r.restore(alloc);
        defer restored.deinit(alloc);
        const result = restored.history[0].assistant.execution.tool_steps[0].tool_results[0];
        try testing.expectEqualStrings("Saved tool-result content is unavailable. The complete output could not be restored.", result.output);
    }
}

test "latest resume says saved sessions are unreadable when only an unreadable v1 one exists (D76)" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    try testing.expectError(error.NoSavedSessions, Session.resumeSession(testing.allocator, &t.store, .last, "/w", .ask));
    var v1 = try V1Home.init(&t);
    defer v1.deinit();
    const id = (try v1.fixture("plain", 1))[0];
    try v1.put(id, null, "session.json", "{ not json");
    try testing.expectError(error.NoReadableSessions, Session.resumeSession(testing.allocator, &t.store, .last, "/w", .ask));
}

test "a leftover v1 folder goes on a later open only while it is what was converted (D60)" {
    const alloc = testing.allocator;
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var v1 = try V1Home.init(&t);
    defer v1.deinit();
    const roots = try v1.fixture("plain", 1);
    const v1_left_id = roots[0];
    var copy = try V1Copy.take(&t, v1_left_id);
    defer copy.deinit();
    (try openConverted(&t, v1_left_id)).close();

    try copy.restore(&v1, v1_left_id);
    (try openConverted(&t, v1_left_id)).close();
    try testing.expect(!V1Home.exists(&t, v1_left_id));

    try copy.restore(&v1, v1_left_id);
    try v1.put(v1_left_id, null, "events.jsonl", "changed\n");
    const s = try openConverted(&t, v1_left_id);
    defer s.close();
    try testing.expect(V1Home.exists(&t, v1_left_id));
    var restored = try s.restore(alloc);
    defer restored.deinit(alloc);
    try testing.expectEqual(@as(usize, 1), restored.history.len);
}

test "-c opens the session v1 remembers while v2 has none, and --resume last the newest of both (D56, D61)" {
    const alloc = testing.allocator;
    for ([_]enum { remembered, newest }{ .remembered, .newest }) |half| {
        var t: TestHome = undefined;
        try t.init();
        defer t.deinit();
        var v1 = try V1Home.init(&t);
        defer v1.deinit();
        const ids = try v1.fixture("remembered", 2);
        switch (half) {
            .remembered => {
                const s = try Session.resumeSession(alloc, &t.store, .last_opened, v1.workspace, .app);
                defer s.close();
                try testing.expectEqualStrings(ids[0], s.id());
            },
            .newest => {
                {
                    const s = try t.store.manager.openImport(.{ .id = "v2-older", .workspace = v1.workspace, .host = .ask, .created_ms = 1000 });
                    defer s.release();
                    _ = try s.appendAt(&.{ .turn_started, .turn_committed }, 5000);
                    try s.publishImport();
                }
                const s = try Session.resumeSession(alloc, &t.store, .last, v1.workspace, .ask);
                defer s.close();
                try testing.expectEqualStrings(ids[1], s.id());
            },
        }
    }
}

test "the picker's listing orders v2 sessions and v1's unconverted ones newest first together (D61)" {
    const alloc = testing.allocator;
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var v1 = try V1Home.init(&t);
    defer v1.deinit();
    const newer = (try v1.fixture("plain", 1))[0];
    {
        const s = try t.store.manager.openImport(.{ .id = "v2-older", .workspace = v1.workspace, .host = .ask, .created_ms = 1000 });
        defer s.release();
        _ = try s.appendAt(&.{ .turn_started, .turn_committed }, 5000);
        try s.publishImport();
    }
    var cancel = std.atomic.Value(bool).init(false);
    var list = try listSummaries(&t.store, alloc, null, &cancel);
    defer {
        for (list.items) |*summary| summary.deinit(alloc);
        list.deinit(alloc);
    }
    try testing.expectEqual(@as(usize, 2), list.items.len);
    try testing.expectEqualStrings(newer, list.items[0].id);
    try testing.expectEqualStrings("v2-older", list.items[1].id);
}

test "the picker's listing tells v2's sessions first, before v1's folders, and the whole list after" {
    const alloc = testing.allocator;
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var v1 = try V1Home.init(&t);
    defer v1.deinit();
    const v1_id = (try v1.fixture("plain", 1))[0];
    for ([_][]const u8{ "v2-old", "v2-new" }, [_]u64{ 5000, 6000 }) |id, at| {
        const s = try t.store.manager.openImport(.{ .id = id, .workspace = v1.workspace, .host = .ask, .created_ms = 1000 });
        defer s.release();
        _ = try s.appendAt(&.{ .turn_started, .turn_committed }, at);
        try s.publishImport();
    }
    const First = struct {
        calls: usize = 0,
        ids: [4][]const u8 = undefined,
        len: usize = 0,

        pub fn v2Listed(self: *@This(), listed: []const session_store.SessionSummary) void {
            self.calls += 1;
            self.len = @min(listed.len, self.ids.len);
            for (listed[0..self.len], 0..) |summary, index| self.ids[index] = summary.id;
        }
    };
    var first: First = .{};
    var cancel = std.atomic.Value(bool).init(false);
    var list = try listSummariesWith(&t.store, alloc, null, &cancel, &first);
    defer {
        for (list.items) |*summary| summary.deinit(alloc);
        list.deinit(alloc);
    }
    try testing.expectEqual(@as(usize, 1), first.calls);
    try testing.expectEqual(@as(usize, 2), first.len);
    try testing.expectEqualStrings("v2-new", first.ids[0]);
    try testing.expectEqualStrings("v2-old", first.ids[1]);
    try testing.expectEqual(@as(usize, 3), list.items.len);
    for ([_][]const u8{ "v2-new", "v2-old", v1_id }) |id| {
        var seen: usize = 0;
        for (list.items) |summary| if (std.mem.eql(u8, summary.id, id)) {
            seen += 1;
        };
        try testing.expectEqual(@as(usize, 1), seen);
    }
}

test "-c says the remembered session cannot be read when v1's bookmark is not a file (D86)" {
    const io = io_mod.getIo();
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var v1 = try V1Home.init(&t);
    defer v1.deinit();
    _ = try v1.fixture("remembered", 1);
    var bookmarks = try t.tmp.dir.openDir(io, profile_paths.root_dir_name ++ "/continue", .{ .iterate = true });
    defer bookmarks.close(io);
    var entries = bookmarks.iterate();
    const name = try v1.arena.allocator().dupe(u8, (try entries.next(io)).?.name);
    try bookmarks.deleteFile(io, name);
    try bookmarks.createDir(io, name, .fromMode(0o700));
    try testing.expectError(error.RememberedSessionUnavailable, Session.resumeSession(testing.allocator, &t.store, .last_opened, v1.workspace, .app));
}

test "the listing shows v1 sessions not converted yet, and fx session reads one without converting it (D59, D61)" {
    const alloc = testing.allocator;
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var v1 = try V1Home.init(&t);
    defer v1.deinit();
    const listed = (try v1.fixture("plain", 1))[0];
    var cancel = std.atomic.Value(bool).init(false);
    var list = try listSummaries(&t.store, alloc, null, &cancel);
    defer {
        for (list.items) |*summary| summary.deinit(alloc);
        list.deinit(alloc);
    }
    try testing.expectEqual(@as(usize, 1), list.items.len);
    try testing.expectEqualStrings(listed, list.items[0].id);

    var detail = try readSession(&t.store, alloc, listed);
    defer detail.deinit(alloc);
    try testing.expectEqualStrings("CONV_FIRST 1", detail.state.history[0].assistant.user.text);
    try testing.expect(V1Home.exists(&t, listed));
    try testing.expectError(error.NotFound, t.store.manager.peek(alloc, listed));
}

test "the listing shows v1 roots, an empty one too, and never a child, by its flag or its owner marker (D59)" {
    const alloc = testing.allocator;
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var v1 = try V1Home.init(&t);
    defer v1.deinit();
    const plain = (try v1.fixture("plain", 1))[0];
    const empty = (try v1.fixture("empty", 1))[0];
    const family = try v1.fixture("family", 3);
    var older = try v1.metadata(family[2]);
    try older.put(v1.arena.allocator(), "subagent_child", .{ .bool = false });
    try v1.put(family[2], null, "session.json", try std.json.Stringify.valueAlloc(v1.arena.allocator(), std.json.Value{ .object = older }, .{}));

    var cancel = std.atomic.Value(bool).init(false);
    var list = try listSummaries(&t.store, alloc, null, &cancel);
    defer {
        for (list.items) |*summary| summary.deinit(alloc);
        list.deinit(alloc);
    }
    try testing.expectEqual(@as(usize, 3), list.items.len);
    for ([_][]const u8{ plain, empty, family[0] }) |id| {
        var seen: usize = 0;
        for (list.items) |summary| if (std.mem.eql(u8, summary.id, id)) {
            seen += 1;
        };
        try testing.expectEqual(@as(usize, 1), seen);
    }
    const Listing = struct {
        fn run(failing: Allocator, home: []const u8) !void {
            var roots = try v1_conversion.listRoots(failing, home, null, null);
            defer roots.deinit(failing);
            try testing.expectEqual(@as(usize, 3), roots.summaries.items.len);
        }
    };
    try testing.checkAllAllocationFailures(testing_allocator.no_resize, Listing.run, .{t.store.home});
}

test "the listing's pages, read from part of the index, are the whole listing in v1's order, through a tie and v1's roots (D59, D62)" {
    const alloc = testing.allocator;
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var v1 = try V1Home.init(&t);
    defer v1.deinit();
    const roots = try v1.fixture("plain", 2);
    for ([_][]const u8{ "tie-c", "tie-a", "tie-e", "tie-b", "tie-d" }) |id| {
        const s = try t.store.manager.openImport(.{ .id = id, .workspace = v1.workspace, .host = .ask, .created_ms = 1000 });
        defer s.release();
        _ = try s.appendAt(&.{ .turn_started, .turn_committed }, 5000);
        try s.publishImport();
    }
    const v1_held_id = roots[1];
    var copy = try V1Copy.take(&t, v1_held_id);
    defer copy.deinit();
    (try Session.resumeSession(alloc, &t.store, .{ .id = v1_held_id }, v1.workspace, .ask)).close();
    try copy.restore(&v1, v1_held_id);

    var cancel = std.atomic.Value(bool).init(false);
    var whole = try listSummaries(&t.store, alloc, null, &cancel);
    defer {
        for (whole.items) |*summary| summary.deinit(alloc);
        whole.deinit(alloc);
    }
    session_summary_codec.sortSummariesNewestFirst(whole.items);
    try testing.expectEqual(@as(usize, 7), whole.items.len);
    for ([_]?[]const u8{ null, v1.workspace }) |workspace| for ([_]usize{ 1, 2, 3 }) |limit| {
        var seen: usize = 0;
        var continuation: ?session_store.ResumableSessionContinuation = null;
        var last_id: ?[]u8 = null;
        defer if (last_id) |id| alloc.free(id);
        while (true) {
            var page = try listPage(&t.store, alloc, workspace, continuation, limit);
            defer page.deinit(alloc);
            for (page.summaries.items) |summary| {
                try testing.expectEqualStrings(whole.items[seen].id, summary.id);
                seen += 1;
            }
            if (!page.has_more) break;
            const last = page.summaries.items[page.summaries.items.len - 1];
            if (last_id) |id| alloc.free(id);
            last_id = try alloc.dupe(u8, last.id);
            continuation = .{ .updated_at_ms = last.updated_at_ms, .id = last_id.? };
        }
        try testing.expectEqual(whole.items.len, seen);
    };
}

fn legacyFence(a: Allocator, id: []const u8) ![]const u8 {
    return std.mem.concat(a, u8, &.{ "{\"schema_version\":1,\"session_id\":\"", id, "\",\"operation_id\":\"11111111111111111111111111111111\",\"kind\":\"legacy_to_v3\",\"authority_id\":\"22222222222222222222222222222222\",\"prior\":{\"storage_format\":\"legacy_snapshot_v1\",\"primary_bytes\":1,\"primary_sha256\":\"0000000000000000000000000000000000000000000000000000000000000000\"},\"proposed\":{\"storage_format\":\"event_log_v1\",\"log_generation\":\"33333333333333333333333333333333\",\"through_seq\":1,\"through_event_id\":\"44444444444444444444444444444444\",\"through_event_log_bytes\":1}}" });
}

test "a FIFO in a v1 session never blocks the listing or its conversion, which refuses it and keeps v1 (D68)" {
    const alloc = testing.allocator;
    const io = io_mod.getIo();
    const C = struct {
        extern "c" fn mkfifo(path: [*:0]const u8, mode: std.c.mode_t) c_int;
    };
    for ([_][]const u8{ "events.jsonl", "session.json", "permissions.json" }) |name| {
        var t: TestHome = undefined;
        try t.init();
        defer t.deinit();
        var v1 = try V1Home.init(&t);
        defer v1.deinit();
        const ids = try v1.fixture("plain", 2);
        const rel = try v1.sessionPath(ids[1], name);
        try t.tmp.dir.deleteFile(io, rel);
        var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        if (C.mkfifo(try std.mem.printSentinel(&buf, "{s}/{s}", .{ t.home, rel }, 0), 0o600) != 0) return error.SkipZigTest;
        var cancel = std.atomic.Value(bool).init(false);
        var list = try listSummaries(&t.store, alloc, null, &cancel);
        defer {
            for (list.items) |*summary| summary.deinit(alloc);
            list.deinit(alloc);
        }
        try testing.expectEqual(@as(usize, 2), list.items.len);
        for (ids) |id| {
            var seen: usize = 0;
            for (list.items) |summary| if (std.mem.eql(u8, summary.id, id)) {
                seen += 1;
            };
            try testing.expectEqual(@as(usize, 1), seen);
        }
        try testing.expectError(error.InvalidSessionFormat, openConverted(&t, ids[1]));
        try testing.expect(V1Home.exists(&t, ids[1]));
        const s = try openConverted(&t, ids[0]);
        s.close();
    }
}

test "a v1 side folder that links elsewhere is refused, never followed, and v1 is kept (D68)" {
    const io = io_mod.getIo();
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var v1 = try V1Home.init(&t);
    defer v1.deinit();
    const a = v1.arena.allocator();
    const id = (try v1.fixture("side", 1))[0];
    const rel = try v1.sessionPath(id, "tool-results");
    var files = try v1.tree(id, "tool-results");
    try testing.expect(files.count() > 0);
    try t.tmp.dir.createDirPath(io, "outside");
    var it = files.iterator();
    while (it.next()) |entry| try t.tmp.dir.writeFile(io, .{ .sub_path = try std.Io.Dir.path.join(a, &.{ "outside", entry.key_ptr.* }), .data = entry.value_ptr.* });
    try t.tmp.dir.deleteTree(io, rel);
    try t.tmp.dir.symLink(io, "../../../outside", rel, .{ .is_directory = true });

    try testing.expectError(error.InvalidSessionFormat, openConverted(&t, id));
    try testing.expect(V1Home.exists(&t, id));
    it = files.iterator();
    while (it.next()) |entry| {
        const kept = try t.tmp.dir.readFileAlloc(io, try std.Io.Dir.path.join(a, &.{ "outside", entry.key_ptr.* }), a, .limited(1 << 24));
        try testing.expectEqualStrings(entry.value_ptr.*, kept);
    }
}

test "a legacy authority fence stops only an upgrade that never published, which keeps v1 (D70)" {
    const alloc = testing.allocator;
    const session_json = @import("session_json.zig");
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var v1 = try V1Home.init(&t);
    defer v1.deinit();
    const published = (try v1.fixture("plain", 1))[0];
    try v1.put(published, null, "authority.pending.json", try legacyFence(v1.arena.allocator(), published));
    const snapshot = try session_json.renderSessionJson(alloc, "v1-fenced", 10, 20, types.ConversationLanguage.default(), "/w", &.{assistantTurn("old question", "old answer")}, .{});
    defer alloc.free(snapshot);
    try v1.put("v1-fenced", null, "session.json", snapshot);
    try v1.put("v1-fenced", null, "authority.pending.json", try legacyFence(v1.arena.allocator(), "v1-fenced"));

    const s = try openConverted(&t, published);
    s.close();
    try testing.expect(!V1Home.exists(&t, published));
    try testing.expectError(error.InvalidSessionFormat, openConverted(&t, "v1-fenced"));
    try testing.expect(V1Home.exists(&t, "v1-fenced"));
}

test "an image the oldest format saved as only its path is captured from its file, or left out when it can't be (D82)" {
    const alloc = testing.allocator;
    const io = io_mod.getIo();
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var v1 = try V1Home.init(&t);
    defer v1.deinit();
    const a = v1.arena.allocator();
    const bytes = "\x89PNG\r\n\x1a\nkept";
    try t.tmp.dir.writeFile(io, .{ .sub_path = "kept.png", .data = bytes });
    const kept = try std.json.Stringify.valueAlloc(a, try io_mod.dirRealpathAlloc(a, t.tmp.dir, "kept.png"), .{});
    const gone = try std.json.Stringify.valueAlloc(a, try std.Io.Dir.path.join(a, &.{ try io_mod.dirRealpathAlloc(a, t.tmp.dir, "."), "gone.png" }), .{});
    try v1.put("v1-path-images", null, "session.json", try std.mem.concat(a, u8, &.{
        "{\"schema_version\":2,\"id\":\"v1-path-images\",\"created_at_ms\":1,\"updated_at_ms\":2,\"workspace_root\":\"/w\",\"conversation_language\":\"en\",\"history_len\":1,\"history\":[",
        "{\"kind\":\"assistant\",\"user\":{\"text\":\"look [Image #1] [Image #2]\",\"images\":[{\"id\":1,\"path\":",
        kept,
        ",\"media_type\":\"image/png\"},{\"id\":2,\"path\":",
        gone,
        ",\"media_type\":\"image/png\"}]},\"assistant\":\"seen\"}",
        "],\"total_input_tokens\":0,\"total_output_tokens\":0}",
    }));
    const s = try openConverted(&t, "v1-path-images");
    defer s.close();
    var restored = try s.restore(alloc);
    defer restored.deinit(alloc);
    const user = restored.history[0].assistant.user;
    try testing.expectEqualStrings("look [Image #1] [Image #2]", user.text);
    try testing.expectEqual(@as(usize, 1), user.images.len);
    try testing.expectEqual(@as(usize, 1), user.images[0].id);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    try testing.expectEqualStrings(&std.fmt.bytesToHex(digest, .lower), user.images[0].snapshot_sha256.?);
    try testing.expect(user.images[0].blob_path != null);
    var read = try image_attachments.loadVerifiedSnapshot(alloc, user.images[0], .{});
    defer read.deinit(alloc);
    try testing.expectEqualSlices(u8, bytes, read.bytes);
}

test "images the oldest format saved without an id get the numbers v1's resume gave them (D69)" {
    const alloc = testing.allocator;
    const io = io_mod.getIo();
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var v1 = try V1Home.init(&t);
    defer v1.deinit();
    const a = v1.arena.allocator();
    var quoted: [4][]const u8 = undefined;
    for ([_][]const u8{ "first", "second", "valid", "nine" }, 0..) |name, i| {
        const file = try std.mem.concat(a, u8, &.{ name, ".png" });
        try t.tmp.dir.writeFile(io, .{ .sub_path = file, .data = try std.mem.concat(a, u8, &.{ "\x89PNG\r\n\x1a\n", name }) });
        quoted[i] = try std.json.Stringify.valueAlloc(a, try io_mod.dirRealpathAlloc(a, t.tmp.dir, file), .{});
    }
    try v1.put("v1-zero-ids", null, "session.json", try std.mem.concat(a, u8, &.{
        "{\"schema_version\":2,\"id\":\"v1-zero-ids\",\"created_at_ms\":1,\"updated_at_ms\":2,\"workspace_root\":\"/w\",\"conversation_language\":\"en\",\"history_len\":4,\"history\":[",
        "{\"kind\":\"assistant\",\"user\":{\"text\":\"first [Image #1]\",\"images\":[{\"path\":",
        quoted[0],
        ",\"media_type\":\"image/png\"}]},\"assistant\":\"first answer\"},",
        "{\"kind\":\"assistant\",\"user\":{\"text\":\"second [Image #1]\",\"images\":[{\"path\":",
        quoted[1],
        ",\"media_type\":\"image/png\"}]},\"assistant\":\"second answer\"},",
        "{\"kind\":\"assistant\",\"user\":{\"text\":\"existing [Image #3]\",\"images\":[{\"id\":3,\"path\":",
        quoted[2],
        ",\"media_type\":\"image/png\"}]},\"assistant\":\"existing answer\"},",
        "{\"kind\":\"assistant\",\"user\":{\"text\":\"later [Image #9]\",\"images\":[{\"path\":",
        quoted[3],
        ",\"media_type\":\"image/png\"}]},\"assistant\":\"later answer\"}",
        "],\"total_input_tokens\":0,\"total_output_tokens\":0}",
    }));
    const s = try openConverted(&t, "v1-zero-ids");
    defer s.close();
    var restored = try s.restore(alloc);
    defer restored.deinit(alloc);
    const expected = [_]struct { id: usize, text: []const u8 }{
        .{ .id = 1, .text = "first [Image #1]" },
        .{ .id = 2, .text = "second [Image #2]" },
        .{ .id = 3, .text = "existing [Image #3]" },
        .{ .id = 9, .text = "later [Image #9]" },
    };
    try testing.expectEqual(expected.len, restored.history.len);
    for (expected, restored.history) |want, turn| {
        try testing.expectEqual(want.id, turn.assistant.user.images[0].id);
        try testing.expectEqualStrings(want.text, turn.assistant.user.text);
    }
}

test "a v1 session in the oldest format converts through v1's older reader (D61)" {
    const alloc = testing.allocator;
    const session_json = @import("session_json.zig");
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var v1 = try V1Home.init(&t);
    defer v1.deinit();
    const text = try session_json.renderSessionJson(alloc, "v1-legacy", 10, 20, types.ConversationLanguage.default(), "/w", &.{assistantTurn("old question", "old answer")}, .{});
    defer alloc.free(text);
    try v1.put("v1-legacy", null, "session.json", text);

    const s = try openConverted(&t, "v1-legacy");
    defer s.close();
    var restored = try s.restore(alloc);
    defer restored.deinit(alloc);
    try testing.expectEqual(@as(usize, 1), restored.history.len);
    try testing.expectEqualStrings("old answer", restored.history[0].assistant.assistant);
    try testing.expect(!V1Home.exists(&t, "v1-legacy"));
}

test "a conversion past its slow mark tells the host once (D61)" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var told: usize = 0;
    t.store.notice = .{ .context = &told, .emit = struct {
        fn emit(context: ?*anyopaque, text: []const u8) void {
            const count: *usize = @ptrCast(@alignCast(context.?));
            if (std.mem.eql(u8, text, slow_conversion_text)) count.* += 1;
        }
    }.emit };
    var quick: Conversion = .{ .store = &t.store, .alloc = testing.allocator, .host = .ask, .started = io_mod.nanoTimestamp(), .notice = t.store.notice };
    quick.phase();
    try testing.expectEqual(@as(usize, 0), told);
    var slow: Conversion = .{ .store = &t.store, .alloc = testing.allocator, .host = .ask, .started = io_mod.nanoTimestamp() - 2 * slow_conversion_ns, .notice = t.store.notice };
    slow.phase();
    slow.phase();
    try testing.expectEqual(@as(usize, 1), told);
}

test "fx sessions convert keeps a v1 subagent's own subagent as it is, and fx doctor names it too (D88)" {
    const alloc = testing.allocator;
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var v1 = try V1Home.init(&t);
    defer v1.deinit();
    const family = try v1.fixture("family", 3);
    const a = v1.arena.allocator();
    try nestThirdChild(&v1, family);
    const before = try v1.tree(family[2], ".");

    var report = try convertAll(&t.store, alloc);
    defer report.deinit(alloc);
    try testing.expectEqual(@as(usize, 1), report.converted);
    try testing.expectEqual(@as(usize, 0), report.skipped.items.len);
    const reason = try a.print("it is a subagent of the earlier subagent {s}, which no fx opens", .{family[1]});
    try testing.expectEqual(@as(usize, 1), report.kept_children.len);
    try testing.expectEqualStrings(family[2], report.kept_children[0].id);
    try testing.expectEqualStrings(reason, report.kept_children[0].reason);
    const after = try v1.tree(family[2], ".");
    try testing.expectEqual(before.count(), after.count());
    for (before.keys(), before.values()) |path, bytes| try testing.expectEqualStrings(bytes, after.get(path).?);

    var doctor_report = try doctor(&t.store, alloc, 64, 0, .count);
    defer doctor_report.deinit(alloc);
    try testing.expectEqual(@as(usize, 1), doctor_report.kept_children.len);
    try testing.expectEqualStrings(family[2], doctor_report.kept_children[0].id);
    try testing.expectEqualStrings(reason, doctor_report.kept_children[0].reason);
}

test "fx sessions convert says a v1 subagent's own subagent stays with a parent it can't read (D88)" {
    const alloc = testing.allocator;
    const io = io_mod.getIo();
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var v1 = try V1Home.init(&t);
    defer v1.deinit();
    const family = try v1.fixture("family", 3);
    try nestThirdChild(&v1, family);
    var parent = try t.tmp.dir.openDir(io, try v1.sessionPath(family[1], "."), .{});
    defer parent.close(io);
    parent.setFilePermissions(io, "session.json", .fromMode(0o000), .{}) catch return error.SkipZigTest;
    defer parent.setFilePermissions(io, "session.json", .fromMode(0o600), .{}) catch {};
    if (parent.readFileAlloc(io, "session.json", alloc, .limited(1 << 20))) |bytes| {
        alloc.free(bytes);
        return error.SkipZigTest;
    } else |_| {}

    var report = try convertAll(&t.store, alloc);
    defer report.deinit(alloc);
    try testing.expectEqual(@as(usize, 1), report.kept_children.len);
    try testing.expectEqualStrings(family[2], report.kept_children[0].id);
    var expected: [160]u8 = undefined;
    try testing.expectEqualStrings(try std.mem.print(&expected, "its parent session {s} can't be read, so it stays with it", .{family[1]}), report.kept_children[0].reason);
}

fn nestThirdChild(v1: *V1Home, family: []const []const u8) !void {
    const a = v1.arena.allocator();
    var registry = try std.json.parseFromSliceLeaky(std.json.Value, a, try v1.file(family[0], "subagent", "children.json"), .{});
    const children = &registry.object.getPtr("children").?.array;
    for (children.items, 0..) |child, index| {
        if (std.mem.eql(u8, child.object.get("id").?.string, family[2])) {
            _ = children.orderedRemove(index);
            break;
        }
    } else return error.TestUnexpectedResult;
    try v1.put(family[0], "subagent", "children.json", try std.json.Stringify.valueAlloc(a, registry, .{}));
    try v1.put(family[2], "subagent", "owner.json", try a.print("{{\"schema_version\":1,\"parent_id\":\"{s}\"}}", .{family[1]}));
}

test "fx sessions convert says a converted v1 child whose folder a cleanup kept is converted already (D60, D88)" {
    const alloc = testing.allocator;
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var v1 = try V1Home.init(&t);
    defer v1.deinit();
    const family = try v1.fixture("family", 3);
    const child = family[1];
    var copy = try V1Copy.take(&t, child);
    defer copy.deinit();
    const owner = try v1.file(child, "subagent", "owner.json");
    const s = try openConverted(&t, family[0]);
    s.close();
    try testing.expect(!V1Home.exists(&t, child));
    try copy.restore(&v1, child);
    try v1.put(child, "subagent", "owner.json", owner);

    var report = try convertAll(&t.store, alloc);
    defer report.deinit(alloc);
    try testing.expectEqual(@as(usize, 1), report.kept_children.len);
    try testing.expectEqualStrings(child, report.kept_children[0].id);
    try testing.expectEqualStrings("fx converted it already, so anything an older fx added since stays only in this folder", report.kept_children[0].reason);
}

test "a kept subagent's reason names what its copy left out, one file by name and more by count (D62)" {
    const alloc = testing.allocator;
    const one = [_]V1Source.Record{.{ .file = .{ .text = "logs/commands/replay.bin" }, .cause = .too_large }};
    const two = [_]V1Source.Record{ one[0], .{ .file = .{ .text = "terminal/state/link" }, .cause = .not_regular } };
    const cases = [_]struct { source: ?V1Source, reason: []const u8 }{
        .{ .source = null, .reason = "fx converted it already, so anything an older fx added since stays only in this folder" },
        .{ .source = .{ .fingerprint = .{ .text = "f" } }, .reason = "fx converted it already, so anything an older fx added since stays only in this folder" },
        .{ .source = .{ .left_out = &one, .left_out_total = 1 }, .reason = "fx converted it already without logs/commands/replay.bin, so this folder keeps it" },
        .{ .source = .{ .left_out = &two, .left_out_total = 2 }, .reason = "fx converted it already without 2 of its files, so this folder keeps them" },
        .{ .source = .{ .left_out = &two, .left_out_total = 33 }, .reason = "fx converted it already without 33 of its files, so this folder keeps them" },
        .{ .source = .{ .left_out_total = 1 }, .reason = "fx converted it already without 1 of its files, so this folder keeps them" },
    };
    for (cases) |case| {
        const reason = try convertedReason(alloc, case.source);
        defer alloc.free(reason);
        try testing.expectEqualStrings(case.reason, reason);
    }
}

test "a copy names the first files it left out and counts them all (D56, D62)" {
    const alloc = testing.allocator;
    const io = io_mod.getIo();
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var v1 = try V1Home.init(&t);
    defer v1.deinit();
    const id = (try v1.fixture("terminal", 1))[0];
    var state = try t.tmp.dir.openDir(io, try v1.sessionPath(id, "terminal/state"), .{});
    defer state.close(io);
    const total = V1Source.max_records + 1;
    for (0..total) |index| {
        var name: [32]u8 = undefined;
        state.symLink(io, "elsewhere", try std.mem.print(&name, "link-{d}", .{index}), .{}) catch return error.SkipZigTest;
    }

    var report = try convertAll(&t.store, alloc);
    defer report.deinit(alloc);
    try testing.expectEqual(@as(usize, 1), report.converted);
    try testing.expectEqual(@as(usize, total), report.left_out.items.len);
    var scratch = std.heap.ArenaAllocator.init(alloc);
    defer scratch.deinit();
    const peeked = try t.store.manager.peek(scratch.allocator(), id);
    const source = (try parseV1Source(scratch.allocator(), peeked.state.v1_source)).?;
    try testing.expectEqualStrings("", source.fingerprint.text);
    try testing.expectEqual(@as(usize, V1Source.max_records), source.left_out.len);
    try testing.expectEqual(@as(usize, total), source.left_out_total);
    try testing.expect(V1Home.exists(&t, id));
}

test "fx doctor counts each v1 folder a family's conversion kept, a subagent's included (D62)" {
    const alloc = testing.allocator;
    const io = io_mod.getIo();
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var v1 = try V1Home.init(&t);
    defer v1.deinit();
    const family = try v1.fixture("family", 2);
    for (family) |id| {
        var commands = try t.tmp.dir.createDirPathOpen(io, try v1.sessionPath(id, "logs/commands"), .{});
        defer commands.close(io);
        var file = try commands.createFile(io, "replay.bin", .{});
        defer file.close(io);
        try file.setLength(io, sm.max_blob_bytes + 1);
    }
    var report = try convertAll(&t.store, alloc);
    defer report.deinit(alloc);
    try testing.expectEqual(@as(usize, 1), report.converted);
    try testing.expectEqual(@as(usize, 2), report.left_out.items.len);
    for (family) |id| try testing.expect(V1Home.exists(&t, id));
    var doctor_report = try doctor(&t.store, alloc, 64, 0, .count);
    defer doctor_report.deinit(alloc);
    try testing.expectEqual(@as(usize, 2), doctor_report.keeps_left_out);
    var scratch = std.heap.ArenaAllocator.init(alloc);
    defer scratch.deinit();
    for (family) |id| {
        const peeked = try t.store.manager.peek(scratch.allocator(), id);
        const source = (try parseV1Source(scratch.allocator(), peeked.state.v1_source)).?;
        try testing.expectEqualStrings("", source.fingerprint.text);
        try testing.expectEqual(@as(usize, 1), source.left_out.len);
        try testing.expectEqualStrings("logs/commands/replay.bin", source.left_out[0].file.text);
        try testing.expectEqual(LeftOut.Cause.too_large, source.left_out[0].cause);
        try testing.expectEqual(@as(u64, sm.max_blob_bytes + 1), source.left_out[0].bytes);
    }
}

test "fx sessions convert says when it can't read a kept v1 child's converted copy (D88)" {
    const alloc = testing.allocator;
    const io = io_mod.getIo();
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var v1 = try V1Home.init(&t);
    defer v1.deinit();
    const family = try v1.fixture("family", 3);
    const child = family[1];
    var copy = try V1Copy.take(&t, child);
    defer copy.deinit();
    const owner = try v1.file(child, "subagent", "owner.json");
    const s = try openConverted(&t, family[0]);
    s.close();
    try copy.restore(&v1, child);
    try v1.put(child, "subagent", "owner.json", owner);
    var copied = try t.tmp.dir.openDir(io, try std.Io.Dir.path.join(v1.arena.allocator(), &.{ ".fx", "sessions", "v2", child }), .{});
    defer copied.close(io);
    try copied.writeFile(io, .{ .sub_path = "log.jsonl", .data = "not a log\n" });

    var report = try convertAll(&t.store, alloc);
    defer report.deinit(alloc);
    try testing.expectEqual(@as(usize, 1), report.kept_children.len);
    try testing.expectEqualStrings(child, report.kept_children[0].id);
    try testing.expect(std.mem.startsWith(u8, report.kept_children[0].reason, "fx can't read its converted copy ("));
}

test "fx sessions convert converts every v1 family, and counts what it skipped (D61)" {
    const alloc = testing.allocator;
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var v1 = try V1Home.init(&t);
    defer v1.deinit();
    const roots = try v1.fixture("plain", 3);
    const v1_plain_id = roots[0];
    const v1_busy_id = roots[1];
    const v1_bad_id = roots[2];
    try v1.put(v1_bad_id, null, "events.jsonl", "{ not json\n");
    var v1_store = try session_store.Store.initReadOnlyFromHome(alloc, t.store.home, "/");
    defer v1_store.deinit(alloc);
    var holder = try v1_conversion.lockFamily(alloc, &v1_store, v1_busy_id, 0, &t.store.problem);
    defer holder.release();

    var report = try convertAll(&t.store, alloc);
    defer report.deinit(alloc);
    try testing.expectEqual(@as(usize, 1), report.converted);
    try testing.expectEqual(@as(usize, 1), report.busy);
    try testing.expectEqual(@as(usize, 1), report.unreadable);
    for (report.skipped.items) |skipped| {
        const busy = std.mem.eql(u8, skipped.id, v1_busy_id);
        try testing.expectEqualStrings(if (busy) "SessionBusy" else "InvalidSessionFormat", skipped.code);
        if (!busy) try testing.expectEqualStrings("events.jsonl line 1 is not valid JSON", skipped.reason.?);
    }
    var plain = try t.store.manager.peek(alloc, v1_plain_id);
    plain.deinit(alloc);
}

test "a v1 session whose folder others can write is refused as unsafe by show, recover and conversion, and stays (D61)" {
    const alloc = testing.allocator;
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var v1 = try V1Home.init(&t);
    defer v1.deinit();
    const ids = try v1.fixture("side", 1);
    const id = ids[0];
    for ([_]std.posix.mode_t{ 0o757, 0o775 }) |mode| {
        try t.tmp.dir.setFilePermissions(io_mod.getIo(), try v1.sessionPath(id, ""), .fromMode(mode), .{});
        if (readSession(&t.store, alloc, id)) |shown| {
            var value = shown;
            value.deinit(alloc);
            return error.TestUnexpectedResult;
        } else |err| try testing.expectEqual(error.DurablePathUnsafe, commandError(err));
        if (recover(&t.store, alloc, id)) |recovered| {
            var value = recovered;
            value.deinit(alloc);
            return error.TestUnexpectedResult;
        } else |err| try testing.expectEqual(error.DurablePathUnsafe, commandError(err));
        try testing.expectError(error.InvalidSessionFormat, openConverted(&t, id));
        try expectUnsafeProblem(&t, "", id, "");
        try testing.expect(V1Home.exists(&t, id));
        try testing.expectError(error.NotFound, t.store.manager.peek(alloc, id));
    }
    try t.tmp.dir.setFilePermissions(io_mod.getIo(), try v1.sessionPath(id, ""), .fromMode(0o755), .{});
    var shown = try readSession(&t.store, alloc, id);
    shown.deinit(alloc);
    const s = try openConverted(&t, id);
    s.close();
    try testing.expect(!V1Home.exists(&t, id));
}

fn expectUnsafeProblem(t: *TestHome, child: []const u8, id: []const u8, entry: []const u8) !void {
    var buffer: [512]u8 = undefined;
    const expected = try std.mem.print(&buffer, "{s}{s}{s}others can write {s}{s}, so its files may not be the ones fx saved; make it private with `chmod -R go-w ~/.fx/sessions/{s}`", .{
        if (child.len > 0) "its subagent " else "",
        child,
        if (child.len > 0) ": " else "",
        entry,
        if (entry.len > 0) " in its folder" else "its folder",
        id,
    });
    try testing.expectEqualStrings(expected, t.store.problem.text());
}

test "a v1 family whose subagent folder others can write is refused with the subagent, its folder and the fix, and stays (D61)" {
    const alloc = testing.allocator;
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var v1 = try V1Home.init(&t);
    defer v1.deinit();
    const family = try v1.fixture("family", 3);
    try t.tmp.dir.setFilePermissions(io_mod.getIo(), try v1.sessionPath(family[1], ""), .fromMode(0o757), .{});
    if (recover(&t.store, alloc, family[0])) |recovered| {
        var value = recovered;
        value.deinit(alloc);
        return error.TestUnexpectedResult;
    } else |err| try testing.expectEqual(error.DurablePathUnsafe, commandError(err));
    try testing.expectError(error.InvalidSessionFormat, openConverted(&t, family[0]));
    try expectUnsafeProblem(&t, family[1], family[1], "");
    var report = try convertAll(&t.store, alloc);
    defer report.deinit(alloc);
    try testing.expectEqual(@as(usize, 0), report.converted);
    const root_reason = for (report.skipped.items) |skipped| {
        if (std.mem.eql(u8, skipped.id, family[0])) break skipped.reason.?;
    } else return error.TestUnexpectedResult;
    try testing.expect(std.mem.startsWith(u8, root_reason, "its subagent "));
    for (family) |id| try testing.expect(V1Home.exists(&t, id));
    try testing.expectError(error.NotFound, t.store.manager.peek(alloc, family[0]));
}

test "a v1 family whose root's subagent folder others can write is refused, naming that folder and the fix (D61)" {
    const alloc = testing.allocator;
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var v1 = try V1Home.init(&t);
    defer v1.deinit();
    const family = try v1.fixture("family", 3);
    try t.tmp.dir.setFilePermissions(io_mod.getIo(), try v1.sessionPath(family[0], "subagent"), .fromMode(0o777), .{});
    if (readSession(&t.store, alloc, family[0])) |shown| {
        var value = shown;
        value.deinit(alloc);
        return error.TestUnexpectedResult;
    } else |err| try testing.expectEqual(error.DurablePathUnsafe, commandError(err));
    if (recover(&t.store, alloc, family[0])) |recovered| {
        var value = recovered;
        value.deinit(alloc);
        return error.TestUnexpectedResult;
    } else |err| try testing.expectEqual(error.DurablePathUnsafe, commandError(err));
    try testing.expectError(error.InvalidSessionFormat, openConverted(&t, family[0]));
    try expectUnsafeProblem(&t, "", family[0], "subagent");
    for (family) |id| try testing.expect(V1Home.exists(&t, id));
}

test "a v1 family whose children.json others can write is refused before it changes the family, naming the file (D61)" {
    const alloc = testing.allocator;
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var v1 = try V1Home.init(&t);
    defer v1.deinit();
    const family = try v1.fixture("family", 3);
    try t.tmp.dir.setFilePermissions(io_mod.getIo(), try v1.sessionPath(family[0], "subagent/children.json"), .fromMode(0o646), .{});
    if (readSession(&t.store, alloc, family[0])) |shown| {
        var value = shown;
        value.deinit(alloc);
        return error.TestUnexpectedResult;
    } else |err| try testing.expectEqual(error.DurablePathUnsafe, commandError(err));
    try expectUnsafeProblem(&t, "", family[0], "subagent/children.json");
    if (recover(&t.store, alloc, family[0])) |recovered| {
        var value = recovered;
        value.deinit(alloc);
        return error.TestUnexpectedResult;
    } else |err| try testing.expectEqual(error.DurablePathUnsafe, commandError(err));
    try expectUnsafeProblem(&t, "", family[0], "subagent/children.json");
    try testing.expectError(error.InvalidSessionFormat, openConverted(&t, family[0]));
    try expectUnsafeProblem(&t, "", family[0], "subagent/children.json");
    for (family) |id| try testing.expect(V1Home.exists(&t, id));
}

test "a writable v1 entry's name reaches the reason terminal-safe, and a name too long to fit is left out, not cut (D61)" {
    const io = io_mod.getIo();
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var v1 = try V1Home.init(&t);
    defer v1.deinit();
    const id = (try v1.fixture("side", 1))[0];
    var folder = try t.tmp.dir.openDir(io, try v1.sessionPath(id, ""), .{ .iterate = true });
    defer folder.close(io);
    const hostile = "x\x1b]0;PWNED\x07\x1b[31mred";
    folder.writeFile(io, .{ .sub_path = hostile, .data = "", .flags = .{ .permissions = .fromMode(0o666) } }) catch return error.SkipZigTest;
    try folder.setFilePermissions(io, hostile, .fromMode(0o666), .{});
    try testing.expectError(error.InvalidSessionFormat, openConverted(&t, id));
    const text = t.store.problem.text();
    try testing.expect(std.mem.findScalar(u8, text, 0x1b) == null);
    try testing.expect(std.mem.findScalar(u8, text, 0x07) == null);
    try testing.expect(std.mem.find(u8, text, "PWNED") != null);
    var buffer: [256]u8 = undefined;
    try testing.expect(std.mem.endsWith(u8, text, try std.mem.print(&buffer, "in its folder, so its files may not be the ones fx saved; make it private with `chmod -R go-w ~/.fx/sessions/{s}`", .{id})));
    try folder.deleteFile(io, hostile);

    const long: [255]u8 = @splat(0x01);
    folder.writeFile(io, .{ .sub_path = &long, .data = "" }) catch return error.SkipZigTest;
    try folder.setFilePermissions(io, &long, .fromMode(0o666), .{});
    try testing.expectError(error.InvalidSessionFormat, openConverted(&t, id));
    try testing.expectEqualStrings(try std.mem.print(&buffer, "others can write something in its folder, so its files may not be the ones fx saved; make it private with `chmod -R go-w ~/.fx/sessions/{s}`", .{id}), t.store.problem.text());
}

test "a v1 session whose events file others can write is refused like a writable folder, naming the file (D61)" {
    const alloc = testing.allocator;
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var v1 = try V1Home.init(&t);
    defer v1.deinit();
    const id = (try v1.fixture("side", 1))[0];
    try t.tmp.dir.setFilePermissions(io_mod.getIo(), try v1.sessionPath(id, "events.jsonl"), .fromMode(0o646), .{});
    if (readSession(&t.store, alloc, id)) |shown| {
        var value = shown;
        value.deinit(alloc);
        return error.TestUnexpectedResult;
    } else |err| try testing.expectEqual(error.DurablePathUnsafe, commandError(err));
    if (recover(&t.store, alloc, id)) |recovered| {
        var value = recovered;
        value.deinit(alloc);
        return error.TestUnexpectedResult;
    } else |err| try testing.expectEqual(error.DurablePathUnsafe, commandError(err));
    try testing.expectError(error.InvalidSessionFormat, openConverted(&t, id));
    try expectUnsafeProblem(&t, "", id, "events.jsonl");
    try testing.expect(V1Home.exists(&t, id));
}

test "a converted session whose v1 folder comes back writable by others is kept, not reported unreadable (D61)" {
    const alloc = testing.allocator;
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var v1 = try V1Home.init(&t);
    defer v1.deinit();
    const id = (try v1.fixture("side", 1))[0];
    const s = try openConverted(&t, id);
    s.close();
    try testing.expect(!V1Home.exists(&t, id));
    _ = try v1.fixture("side", 1);
    try t.tmp.dir.setFilePermissions(io_mod.getIo(), try v1.sessionPath(id, ""), .fromMode(0o757), .{});
    for (0..2) |_| {
        var report = try convertAll(&t.store, alloc);
        defer report.deinit(alloc);
        try testing.expectEqual(@as(usize, 0), report.unreadable);
        try testing.expectEqual(@as(usize, 0), report.skipped.items.len);
    }
    try testing.expect(V1Home.exists(&t, id));
    var shown = try readSession(&t.store, alloc, id);
    shown.deinit(alloc);
}

test "a v1 profile an old release left readable by others converts (D61)" {
    const alloc = testing.allocator;
    const io = io_mod.getIo();
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var v1 = try V1Home.init(&t);
    defer v1.deinit();
    const roots = try v1.fixture("plain", 1);
    const v1_open_id = roots[0];
    for ([_][]const u8{ ".fx", ".fx/sessions", try v1.sessionPath(v1_open_id, "") }) |path| {
        var dir = try t.tmp.dir.openDir(io, path, .{ .iterate = true });
        defer dir.close(io);
        try dir.setPermissions(io, .fromMode(0o755));
    }
    const s = try openConverted(&t, v1_open_id);
    defer s.close();
    var restored = try s.restore(alloc);
    defer restored.deinit(alloc);
    try testing.expectEqual(@as(usize, 1), restored.history.len);
    try testing.expect(!V1Home.exists(&t, v1_open_id));
}

fn relationshipPage(alloc: Allocator, child: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    const w = &out.writer;
    try w.writeAll("FXRELP01");
    try w.writeInt(u32, 1, .little);
    try w.writeInt(u64, 0, .little);
    for (0..64) |slot| {
        try w.writeByte(if (slot == 0) 1 else 0);
        try w.writeInt(u64, std.math.maxInt(u64), .little);
        const name = if (slot == 0) child else "";
        try w.writeInt(u16, @intCast(name.len), .little);
        try w.writeAll(name);
    }
    return out.toOwnedSlice();
}

test "a schema 3 family converts its children from the relationship index, with no child lines (D61)" {
    const alloc = testing.allocator;
    const relationship_index_codec = @import("session_relationship_index_codec.zig");
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var v1 = try V1Home.init(&t);
    defer v1.deinit();
    const ids = try v1.fixture("family", 2);
    const old_root = ids[0];
    const old_kid = ids[1];
    try t.tmp.dir.deleteFile(io_mod.getIo(), try v1.sessionPath(old_root, "subagent/children.json"));
    const header = try relationship_index_codec.encodeHeader(alloc, .{ .high_watermark = 1, .active_count = 1 });
    defer alloc.free(header);
    try v1.put(old_root, "subagent", "relationship-index.bin", header);
    const page = try relationshipPage(alloc, old_kid);
    defer alloc.free(page);
    try v1.put(old_root, "subagent", &relationship_index_codec.pageFileName(0), page);

    const s = try openConverted(&t, old_root);
    defer s.close();
    var st = try s.handle.state(alloc);
    defer st.deinit(alloc);
    try testing.expectEqual(@as(usize, 0), st.children.items.len);
    var kid = try t.store.manager.peek(alloc, old_kid);
    defer kid.deinit(alloc);
    try testing.expectEqualStrings(old_root, kid.parent.?);
    try testing.expect(!V1Home.exists(&t, old_root) and !V1Home.exists(&t, old_kid));
}

test "a v1 family converts together: its children first, and one whose folder is gone recorded lost (D33, D61)" {
    const alloc = testing.allocator;
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var v1 = try V1Home.init(&t);
    defer v1.deinit();
    const ids = try v1.fixture("family", 2);
    const parent = ids[0];
    const kid = ids[1];

    try testing.expectError(error.SessionNotFound, openConverted(&t, kid));
    const s = try openConverted(&t, parent);
    defer s.close();
    var st = try s.handle.state(alloc);
    defer st.deinit(alloc);
    try testing.expectEqual(@as(usize, 2), st.children.items.len);
    for (st.children.items) |child| {
        const expected: sm.Outcome = if (std.mem.eql(u8, child.id, kid)) .ok else .lost;
        try testing.expectEqual(expected, child.outcome.?);
    }
    var converted = try t.store.manager.peek(alloc, kid);
    defer converted.deinit(alloc);
    try testing.expectEqual(sm.Role.child, converted.role);
    try testing.expectEqualStrings(parent, converted.parent.?);
    try testing.expect(!V1Home.exists(&t, parent) and !V1Home.exists(&t, kid));
}

test "a child an earlier try published is reused as it is, its v1 folder kept once v1 changed it (D60, D61)" {
    const alloc = testing.allocator;
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var v1 = try V1Home.init(&t);
    defer v1.deinit();
    const ids = try v1.fixture("family", 3);
    const root = ids[0];
    const same = ids[1];
    const changed_id = ids[2];
    {
        var v1_store = try session_store.Store.initReadOnlyFromHome(alloc, t.store.home, "/");
        defer v1_store.deinit(alloc);
        var locks = try v1_conversion.lockFamily(alloc, &v1_store, root, 0, &t.store.problem);
        defer locks.release();
        var c: Conversion = .{ .store = &t.store, .alloc = alloc, .host = .ask, .started = io_mod.nanoTimestamp(), .notice = t.store.notice };
        for (locks.members.items[1..]) |*member| {
            var checked = try c.check(&v1_store, member, root, false, false);
            const staged = try c.stage(&v1_store, &checked, member, .{ .child = .{ .parent = root, .instructions = null } });
            defer staged.session.?.dropImport();
            try staged.session.?.handle.publishImport();
        }
    }
    try v1.put(changed_id, null, "events.jsonl", "{ not json\n");

    const s = try openConverted(&t, root);
    defer s.close();
    var changed = try t.store.manager.peek(alloc, changed_id);
    defer changed.deinit(alloc);
    try testing.expectEqual(sm.Role.child, changed.role);
    try testing.expect(V1Home.exists(&t, changed_id));
    try testing.expect(!V1Home.exists(&t, same) and !V1Home.exists(&t, root));
}

test "a child an earlier try published keeps its v1 folder when that try left a file of it out (D60, D62)" {
    const alloc = testing.allocator;
    const io = io_mod.getIo();
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var v1 = try V1Home.init(&t);
    defer v1.deinit();
    const ids = try v1.fixture("family", 2);
    const root = ids[0];
    const child = ids[1];
    {
        var commands = try t.tmp.dir.createDirPathOpen(io, try v1.sessionPath(child, "logs/commands"), .{});
        defer commands.close(io);
        var file = try commands.createFile(io, "replay.bin", .{});
        defer file.close(io);
        try file.setLength(io, sm.max_blob_bytes + 1);
    }
    {
        var v1_store = try session_store.Store.initReadOnlyFromHome(alloc, t.store.home, "/");
        defer v1_store.deinit(alloc);
        var locks = try v1_conversion.lockFamily(alloc, &v1_store, root, 0, &t.store.problem);
        defer locks.release();
        var c: Conversion = .{ .store = &t.store, .alloc = alloc, .host = .ask, .started = io_mod.nanoTimestamp(), .notice = t.store.notice };
        defer c.deinit();
        var checked = try c.check(&v1_store, &locks.members.items[1], root, false, false);
        const staged = try c.stage(&v1_store, &checked, &locks.members.items[1], .{ .child = .{ .parent = root, .instructions = null } });
        defer staged.session.?.dropImport();
        try staged.session.?.handle.publishImport();
        try testing.expect(staged.keeps);
    }

    var told: std.ArrayList(u8) = .empty;
    defer told.deinit(alloc);
    t.store.notice = .{ .context = &told, .emit = struct {
        fn emit(context: ?*anyopaque, text: []const u8) void {
            const out: *std.ArrayList(u8) = @ptrCast(@alignCast(context.?));
            out.appendSlice(testing.allocator, text) catch {};
        }
    }.emit };
    const s = try openConverted(&t, root);
    defer s.close();
    try testing.expect(!V1Home.exists(&t, root));
    const stat = try t.tmp.dir.statFile(io, try v1.sessionPath(child, "logs/commands/replay.bin"), .{});
    try testing.expectEqual(@as(u64, sm.max_blob_bytes + 1), stat.size);
    var expected: [320]u8 = undefined;
    try testing.expect(std.mem.find(u8, told.items, try std.mem.print(&expected, "converted without logs/commands/replay.bin of its subagent {s} because", .{child})) != null);

    var report = try convertAll(&t.store, alloc);
    defer report.deinit(alloc);
    try testing.expectEqual(@as(usize, 1), report.kept_children.len);
    try testing.expectEqualStrings(child, report.kept_children[0].id);
    try testing.expectEqualStrings("fx converted it already without logs/commands/replay.bin, so this folder keeps it", report.kept_children[0].reason);
    var doctor_report = try doctor(&t.store, alloc, 64, 0, .count);
    defer doctor_report.deinit(alloc);
    try testing.expectEqual(@as(usize, 1), doctor_report.keeps_left_out);
}

test "a v1 session whose session.json is damaged names that file, whatever registry it has (D61)" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var v1 = try V1Home.init(&t);
    defer v1.deinit();
    const ids = try v1.fixture("family", 2);
    try v1.put(ids[0], null, "session.json", "{ not json");
    try testing.expectError(error.InvalidSessionFormat, openConverted(&t, ids[0]));
    try testing.expectEqualStrings("session.json is not valid JSON", t.store.conversionProblem().?);
    try testing.expect(V1Home.exists(&t, ids[0]) and V1Home.exists(&t, ids[1]));
}

test "a root with a registry converts its children from it, never from a relationship index too (D61)" {
    const alloc = testing.allocator;
    const relationship_index_codec = @import("session_relationship_index_codec.zig");
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var v1 = try V1Home.init(&t);
    defer v1.deinit();
    const ids = try v1.fixture("family", 3);
    const both = ids[0];
    const listed_kid = ids[1];
    const indexed_kid = ids[2];
    const a = v1.arena.allocator();
    var registry = try std.json.parseFromSliceLeaky(std.json.Value, a, try v1.file(both, "subagent", "children.json"), .{});
    const children = &registry.object.getPtr("children").?.array;
    var kept: usize = 0;
    for (children.items) |child| if (!std.mem.eql(u8, child.object.get("id").?.string, indexed_kid)) {
        children.items[kept] = child;
        kept += 1;
    };
    children.shrinkRetainingCapacity(kept);
    try v1.put(both, "subagent", "children.json", try std.json.Stringify.valueAlloc(a, registry, .{}));
    const header = try relationship_index_codec.encodeHeader(alloc, .{ .high_watermark = 1, .active_count = 1 });
    defer alloc.free(header);
    try v1.put(both, "subagent", "relationship-index.bin", header);
    const page = try relationshipPage(alloc, indexed_kid);
    defer alloc.free(page);
    try v1.put(both, "subagent", &relationship_index_codec.pageFileName(0), page);

    (try openConverted(&t, both)).close();
    var listed = try t.store.manager.peek(alloc, listed_kid);
    listed.deinit(alloc);
    try testing.expectError(error.NotFound, t.store.manager.peek(alloc, indexed_kid));
    try testing.expect(V1Home.exists(&t, indexed_kid));
}

test "the sweep drops what an earlier try staged for a child whose folder is gone since (D61)" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var v1 = try V1Home.init(&t);
    defer v1.deinit();
    const ids = try v1.fixture("family", 2);
    const parent = ids[0];
    const went = ids[1];
    const staging = try t.store.manager.openImport(.{ .id = went, .workspace = "/w", .host = .ask, .role = .child, .parent = parent, .created_ms = 1 });
    _ = try staging.putBlob("staged before the folder went");
    staging.release();
    try t.tmp.dir.deleteTree(io_mod.getIo(), try v1.sessionPath(went, ""));
    const staged = try std.Io.Dir.path.join(v1.arena.allocator(), &.{ ".fx", "sessions", "v2", ".tmp", went });
    _ = try t.tmp.dir.statFile(io_mod.getIo(), staged, .{});

    (try openConverted(&t, parent)).close();
    try testing.expectError(error.FileNotFound, t.tmp.dir.statFile(io_mod.getIo(), staged, .{}));
}

test "a stored result that kept only its preview replays as v1 shows it: wrapped with its handle" {
    const alloc = testing.allocator;
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var model = "m".*;
    const s = try Session.create(alloc, &t.store, "/w", .ask, testSeed(&model));
    defer s.close();
    var results = [_]types.PersistedToolResult{.{
        .tool_call_id = @constCast("call-1"),
        .tool_name = @constCast("shell"),
        .status = .success,
        .output = @constCast("the first part"),
        .output_bytes = 14,
        .output_handle = @constCast("result-shell-0.txt"),
        .preview = @constCast("the first part"),
        .stored_output_bytes = 9000,
        .truncated = true,
    }};
    var steps: [1]types.ToolExecutionStep = undefined;
    try s.commitTurn(toolTurn("run it", &results, &steps), types.ConversationLanguage.default());
    var restored = try s.restore(alloc);
    defer restored.deinit(alloc);
    const shown = try result_store.formatStoredResultOutput(alloc, "result-shell-0.txt", "the first part", 9000);
    defer alloc.free(shown);
    try testing.expectEqualStrings(shown, restored.history[0].assistant.execution.tool_steps[0].tool_results[0].output);
}

test "an older format's inline result converts as v1's migration stores it: under v1's handle, truncated (D61)" {
    const alloc = testing.allocator;
    const session_json = @import("session_json.zig");
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var v1 = try V1Home.init(&t);
    defer v1.deinit();
    var results = [_]types.PersistedToolResult{.{
        .tool_call_id = @constCast("call-1"),
        .tool_name = @constCast("shell"),
        .status = .success,
        .output = @constCast("the whole old output"),
        .output_bytes = 20,
        .stored_output_bytes = 20,
    }};
    var steps: [1]types.ToolExecutionStep = undefined;
    const text = try session_json.renderSessionJson(alloc, "v1-inline", 10, 20, types.ConversationLanguage.default(), "/w", &.{toolTurn("run it", &results, &steps)}, .{});
    defer alloc.free(text);
    try v1.put("v1-inline", null, "session.json", text);

    const s = try openConverted(&t, "v1-inline");
    defer s.close();
    var restored = try s.restore(alloc);
    defer restored.deinit(alloc);
    const result = restored.history[0].assistant.execution.tool_steps[0].tool_results[0];
    const handle = try result_store.makeHandle(alloc, "call-1", "shell", "the whole old output");
    defer alloc.free(handle);
    try testing.expectEqualStrings(handle, result.output_handle.?);
    const shown = try result_store.formatStoredResultOutput(alloc, handle, "the whole old output", 20);
    defer alloc.free(shown);
    try testing.expectEqualStrings(shown, result.output);
    const body = try (try s.childCapability()).readBlob(alloc, .tool_results, handle, 1024);
    defer alloc.free(body);
    try testing.expectEqualStrings("the whole old output", body);
}

test "a refusal's reason is never shown for a later open (D61)" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var v1 = try V1Home.init(&t);
    defer v1.deinit();
    const roots = try v1.fixture("plain", 1);
    const v1_torn_once_id = roots[0];
    try v1.put(v1_torn_once_id, null, "events.jsonl", "{ not json\n");
    try testing.expectError(error.InvalidSessionFormat, openConverted(&t, v1_torn_once_id));
    try testing.expect(t.store.conversionProblem() != null);
    try testing.expectError(error.SessionNotFound, openConverted(&t, "nowhere"));
    try testing.expect(t.store.conversionProblem() == null);
}

test "a v1 prompt image that cannot be read refuses the session, and one that is gone keeps its path (D61)" {
    const alloc = testing.allocator;
    for ([_]enum { unreadable, gone }{ .unreadable, .gone }) |variant| {
        var t: TestHome = undefined;
        try t.init();
        defer t.deinit();
        var v1 = try V1Home.init(&t);
        defer v1.deinit();
        const id = (try v1.fixture("image", 1))[0];
        const a = v1.arena.allocator();
        const snapshot = try std.mem.concat(a, u8, &.{ "images/", try v1.only(id, "images") });
        const on_disk = try v1.sessionPath(id, snapshot);
        try t.tmp.dir.deleteFile(io_mod.getIo(), on_disk);
        switch (variant) {
            .unreadable => {
                try t.tmp.dir.createDirPath(io_mod.getIo(), on_disk);
                try testing.expectError(error.InvalidSessionFormat, openConverted(&t, id));
                try testing.expectEqualStrings(try std.mem.concat(a, u8, &.{ snapshot, " can't be read (DurablePathUnsafe)" }), t.store.conversionProblem().?);
                try testing.expect(V1Home.exists(&t, id));
            },
            .gone => {
                const s = try openConverted(&t, id);
                defer s.close();
                var restored = try s.restore(alloc);
                defer restored.deinit(alloc);
                try testing.expectEqualStrings(snapshot, restored.history[0].assistant.user.images[0].snapshot_path.?);
            },
        }
    }
}

test "a new session never takes an id v1's folder could not be checked for (D61)" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    const io = io_mod.getIo();
    try t.tmp.dir.createDirPath(io, ".fx/sessions");
    var sessions = try t.tmp.dir.openDir(io, ".fx/sessions", .{ .iterate = true });
    defer sessions.close(io);
    try sessions.setPermissions(io, .fromMode(0o000));
    defer sessions.setPermissions(io, .fromMode(0o700)) catch {};
    if (writesWhateverTheMode(sessions)) return error.SkipZigTest;
    var model = "m".*;
    try testing.expectError(error.SessionStoreUnavailable, Session.create(testing.allocator, &t.store, "/w", .ask, testSeed(&model)));
}

test "a v1 folder whose kind cannot be told stays listed and is reported unreadable (D61)" {
    const alloc = testing.allocator;
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var v1 = try V1Home.init(&t);
    defer v1.deinit();
    const roots = try v1.fixture("plain", 2);
    const v1_unknown_id = roots[1];
    try v1.put(v1_unknown_id, null, "session.json", "{ not json");

    var cancel = std.atomic.Value(bool).init(false);
    var list = try listSummaries(&t.store, alloc, null, &cancel);
    defer {
        for (list.items) |*summary| summary.deinit(alloc);
        list.deinit(alloc);
    }
    try testing.expectEqual(@as(usize, 2), list.items.len);
    for ([_][]const u8{ roots[0], v1_unknown_id }) |id| {
        var seen: usize = 0;
        for (list.items) |summary| if (std.mem.eql(u8, summary.id, id)) {
            seen += 1;
        };
        try testing.expectEqual(@as(usize, 1), seen);
    }

    var report = try convertAll(&t.store, alloc);
    defer report.deinit(alloc);
    try testing.expectEqual(@as(usize, 1), report.converted);
    try testing.expectEqual(@as(usize, 1), report.unreadable);
    try testing.expectEqualStrings(v1_unknown_id, report.skipped.items[0].id);
    try testing.expectEqualStrings("session.json is not valid JSON", report.skipped.items[0].reason.?);
}

test "a legacy session larger than the current format's metadata converts (D61)" {
    const alloc = testing.allocator;
    const session_json = @import("session_json.zig");
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var v1 = try V1Home.init(&t);
    defer v1.deinit();
    const long_answer = try alloc.alloc(u8, session_codec.max_session_metadata_bytes);
    defer alloc.free(long_answer);
    @memset(long_answer, 'a');
    const text = try session_json.renderSessionJson(alloc, "v1-big-legacy", 10, 20, types.ConversationLanguage.default(), "/w", &.{assistantTurn("old question", long_answer)}, .{});
    defer alloc.free(text);
    try testing.expect(text.len > session_codec.max_session_metadata_bytes);
    try v1.put("v1-big-legacy", null, "session.json", text);

    var report = try convertAll(&t.store, alloc);
    defer report.deinit(alloc);
    try testing.expectEqual(@as(usize, 1), report.converted);
    const s = try openConverted(&t, "v1-big-legacy");
    defer s.close();
    var restored = try s.restore(alloc);
    defer restored.deinit(alloc);
    try testing.expectEqual(long_answer.len, restored.history[0].assistant.assistant.len);
}

test "a v1 side file larger than one v2 blob is left out and named, its v1 folder keeps it, and the rest of its session converts and continues (D62)" {
    const alloc = testing.allocator;
    const io = io_mod.getIo();
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var v1 = try V1Home.init(&t);
    defer v1.deinit();
    const roots = try v1.fixture("plain", 2);
    for (roots) |id| {
        var commands = try t.tmp.dir.createDirPathOpen(io, try v1.sessionPath(id, "logs/commands"), .{});
        defer commands.close(io);
        try commands.writeFile(io, .{ .sub_path = "small.bin", .data = "kept", .flags = .{ .permissions = .fromMode(0o600) } });
        var file = try commands.createFile(io, "replay.bin", .{});
        defer file.close(io);
        try file.setLength(io, sm.max_blob_bytes + 1);
    }
    var told: std.ArrayList(u8) = .empty;
    defer told.deinit(alloc);
    t.store.notice = .{
        .context = &told,
        .emit = struct {
            fn emit(context: ?*anyopaque, text: []const u8) void {
                if (std.mem.eql(u8, text, slow_conversion_text)) return;
                const out: *std.ArrayList(u8) = @ptrCast(@alignCast(context.?));
                out.appendSlice(testing.allocator, text) catch {};
            }
        }.emit,
    };

    const s = try openConverted(&t, roots[0]);
    defer s.close();
    var expected: [320]u8 = undefined;
    try testing.expectEqualStrings(try std.mem.print(&expected, "This session was converted without logs/commands/replay.bin because it is {d} bytes, more than the {d} the new store keeps in one file. Its earlier folder ~/.fx/sessions/{s} keeps it.", .{ sm.max_blob_bytes + 1, sm.max_blob_bytes, roots[0] }), told.items);
    try testing.expect(s.host.moved.get("logs/commands/small.bin") != null);
    try testing.expect(s.host.moved.get("logs/commands/replay.bin") == null);
    try s.commitTurn(assistantTurn("next", "reply"), types.ConversationLanguage.default());
    var restored = try s.restore(alloc);
    defer restored.deinit(alloc);
    try testing.expectEqual(@as(usize, 2), restored.history.len);

    var report = try convertAll(&t.store, alloc);
    defer report.deinit(alloc);
    try testing.expectEqual(@as(usize, 1), report.converted);
    try testing.expectEqual(@as(usize, 0), report.skipped.items.len);
    try testing.expectEqual(@as(usize, 1), report.left_out.items.len);
    const left = report.left_out.items[0];
    try testing.expectEqualStrings(roots[1], left.id);
    try testing.expectEqualStrings(roots[1], left.file.member);
    try testing.expectEqualStrings("logs/commands/replay.bin", left.file.file);
    try testing.expectEqual(@as(u64, sm.max_blob_bytes + 1), left.file.bytes);

    var small = try t.tmp.dir.openFile(io, try v1.sessionPath(roots[0], "logs/commands/replay.bin"), .{ .mode = .read_write });
    try small.setLength(io, 1);
    small.close(io);
    var again = try convertAll(&t.store, alloc);
    defer again.deinit(alloc);
    for (roots) |id| try testing.expect(V1Home.exists(&t, id));
    try testing.expectEqual(@as(u64, sm.max_blob_bytes + 1), (try t.tmp.dir.statFile(io, try v1.sessionPath(roots[1], "logs/commands/replay.bin"), .{})).size);
    var doctor_report = try doctor(&t.store, alloc, 64, 0, .count);
    defer doctor_report.deinit(alloc);
    try testing.expectEqual(@as(usize, 2), doctor_report.keeps_left_out);
}

test "only the adapter imports the session manager" {
    const root = @import("test_paths").source_root;
    const io = io_mod.getIo();
    var dir = try std.Io.Dir.cwd().openDir(io, root, .{ .iterate = true });
    defer dir.close(io);
    var walker = try dir.walk(testing.allocator);
    defer walker.deinit();
    var checked: usize = 0;
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.basename, ".zig")) continue;
        if (std.mem.startsWith(u8, entry.path, "core/session_manager/")) continue;
        if (std.mem.eql(u8, entry.path, "core/session/session_adapter.zig")) continue;
        const source = try dir.readFileAlloc(io, entry.path, testing.allocator, .limited(16 << 20));
        defer testing.allocator.free(source);
        if (std.mem.find(u8, source, "@import(\"session_manager\")") != null) {
            std.debug.print("{s} imports the session manager; only session_adapter.zig may\n", .{entry.path});
            return error.BoundaryViolation;
        }
        checked += 1;
    }
    try testing.expect(checked > 100);
}

fn savedLogPath(alloc: Allocator, id: []const u8) ![]u8 {
    return std.Io.Dir.path.join(alloc, &.{ ".fx", "sessions", "v2", id, "log.jsonl" });
}

fn restoredHistoryLen(t: *TestHome, id: []const u8) !usize {
    const resumed = try Session.resumeSession(testing.allocator, &t.store, .{ .id = id }, "/w", .ask);
    defer resumed.close();
    var restored = try resumed.restore(testing.allocator);
    defer restored.deinit(testing.allocator);
    return restored.history.len;
}

test "forkSession copies finished turns, marks title once, leaves source untouched, and resumes cleanly" {
    const alloc = testing.allocator;
    const io = io_mod.getIo();
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var model = "test-model".*;
    const source = try Session.create(alloc, &t.store, "/w", .app, testSeed(&model));
    try source.commitTurn(assistantTurn("first question", "first answer"), types.ConversationLanguage.default());
    try source.commitTurn(assistantTurn("second question", "second answer"), types.ConversationLanguage.default());
    try source.rename("Plan");
    const source_id = try alloc.dupe(u8, source.id());
    defer alloc.free(source_id);
    source.close();
    const log_path = try savedLogPath(alloc, source_id);
    defer alloc.free(log_path);
    const before = try t.tmp.dir.readFileAlloc(io, log_path, alloc, .limited(1 << 20));
    defer alloc.free(before);

    var forked = try forkSession(&t.store, alloc, source_id);
    defer forked.deinit(alloc);
    try testing.expectEqual(@as(usize, 2), forked.history_len);
    try testing.expectEqual(@as(usize, 0), forked.copied_agents);
    try testing.expect(forked.files_complete);
    try testing.expectEqualStrings("/w", forked.workspace_root);
    try testing.expect(!std.mem.eql(u8, forked.id, source_id));
    var copy = try t.store.manager.peek(alloc, forked.id);
    defer copy.deinit(alloc);
    try testing.expectEqualStrings("\"Plan (fork)\"", copy.state.title.?);
    try testing.expectEqual(@as(usize, 2), try restoredHistoryLen(&t, forked.id));

    var again = try forkSession(&t.store, alloc, forked.id);
    defer again.deinit(alloc);
    var again_copy = try t.store.manager.peek(alloc, again.id);
    defer again_copy.deinit(alloc);
    try testing.expectEqualStrings("\"Plan (fork)\"", again_copy.state.title.?);

    const after = try t.tmp.dir.readFileAlloc(io, log_path, alloc, .limited(1 << 20));
    defer alloc.free(after);
    try testing.expectEqualStrings(before, after);
    const last = (try t.store.manager.lastOpened(alloc, "/w", .app)).?;
    defer alloc.free(last);
    try testing.expectEqualStrings(source_id, last);
}

test "forkSession forks a live session with an open turn without taking its lock" {
    const alloc = testing.allocator;
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var model = "test-model".*;
    const source = try Session.create(alloc, &t.store, "/w", .ask, testSeed(&model));
    defer source.close();
    try source.commitTurn(assistantTurn("first question", "first answer"), types.ConversationLanguage.default());
    try source.beginTurn();
    try testing.expect(try t.store.manager.isBusy(source.id()));

    var forked = try forkSession(&t.store, alloc, source.id());
    defer forked.deinit(alloc);
    try testing.expectEqual(@as(usize, 1), forked.history_len);
    try testing.expectEqual(@as(usize, 1), try restoredHistoryLen(&t, forked.id));

    try source.commitTurn(assistantTurn("second question", "second answer"), types.ConversationLanguage.default());
    var restored = try source.restore(alloc);
    defer restored.deinit(alloc);
    try testing.expectEqual(@as(usize, 2), restored.history.len);
}

test "forkSession makes an empty fork when 0 turns have finished (empty and mid-first-turn)" {
    const alloc = testing.allocator;
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var model = "test-model".*;
    const midturn = try Session.create(alloc, &t.store, "/w", .ask, testSeed(&model));
    defer midturn.close();
    try midturn.beginTurn();
    var from_midturn = try forkSession(&t.store, alloc, midturn.id());
    defer from_midturn.deinit(alloc);
    try testing.expectEqual(@as(usize, 0), from_midturn.history_len);
    try testing.expectEqual(@as(usize, 0), try restoredHistoryLen(&t, from_midturn.id));

    var empty = try forkSession(&t.store, alloc, from_midturn.id);
    defer empty.deinit(alloc);
    try testing.expectEqual(@as(usize, 0), empty.history_len);
    try testing.expectEqual(@as(usize, 0), try restoredHistoryLen(&t, empty.id));
}

test "forkSession copies copyable subagents and skips closed ones (D97)" {
    const alloc = testing.allocator;
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var model = "test-model".*;
    const parent = try Session.create(alloc, &t.store, "/w", .ask, testSeed(&model));
    defer parent.close();
    try parent.beginTurn();
    const kept_id = "1786460757753-kept";
    const closed_id = "1786460757753-closed";
    try parent.appendChildLines(&.{
        .{ .spawned = .{ .child = kept_id, .work_id = "w1" } },
        .{ .spawned = .{ .child = closed_id, .work_id = "w2" } },
    });
    {
        const child = try Session.openChild(alloc, &t.store, parent.id(), kept_id, "/w", childSeed(&model, "Be brief."));
        defer child.close();
        try child.commitTurn(assistantTurn("task one", "done one"), types.ConversationLanguage.default());
    }
    try parent.appendChildLines(&.{.{ .finished = .{ .child = kept_id, .work_id = "w1", .outcome = .ok, .data = "{}" } }});
    {
        const child = try Session.openChild(alloc, &t.store, parent.id(), closed_id, "/w", childSeed(&model, "Be brief."));
        defer child.close();
        try child.commitTurn(assistantTurn("task two", "done two"), types.ConversationLanguage.default());
    }
    try parent.appendChildLines(&.{.{ .finished = .{ .child = closed_id, .work_id = "w2", .outcome = .ok, .data = "{\"closed\":true}" } }});
    try parent.commitTurn(assistantTurn("delegate", "delegated"), types.ConversationLanguage.default());

    var forked = try forkSession(&t.store, alloc, parent.id());
    defer forked.deinit(alloc);
    try testing.expectEqual(@as(usize, 1), forked.copied_agents);
    const copy = try Session.resumeSession(alloc, &t.store, .{ .id = forked.id }, "/w", .ask);
    defer copy.close();
    const copied = try copy.children(alloc);
    defer freeChildren(alloc, copied);
    try testing.expectEqual(@as(usize, 1), copied.len);
    try testing.expectEqualStrings("w1", copied[0].work_id);
    try testing.expect(!std.mem.eql(u8, kept_id, copied[0].id));
    const history = try t.store.childHistory(alloc, copied[0].id);
    defer types.freeHistoryTurnSlice(alloc, history);
    try testing.expectEqual(@as(usize, 1), history.len);

    const source_children = try parent.children(alloc);
    defer freeChildren(alloc, source_children);
    try testing.expectEqual(@as(usize, 2), source_children.len);
}

test "a fork's report lines leave out its source's subagents from before the fork point" {
    const alloc = testing.allocator;
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var model = "test-model".*;
    const parent = try Session.create(alloc, &t.store, "/w", .ask, testSeed(&model));
    defer parent.close();
    try parent.beginTurn();
    const kept_id = "1786460757753-kept";
    try parent.appendChildLines(&.{.{ .spawned = .{ .child = kept_id, .work_id = "w1", .data = "{\"fingerprint\":\"ab\",\"report\":\"final\"}" } }});
    {
        const child = try Session.openChild(alloc, &t.store, parent.id(), kept_id, "/w", childSeed(&model, "Be brief."));
        defer child.close();
        try child.commitTurn(assistantTurn("task one", "done one"), types.ConversationLanguage.default());
    }
    try parent.appendChildLines(&.{.{ .finished = .{ .child = kept_id, .work_id = "w1", .outcome = .ok, .data = "{\"report\":true}" } }});
    try parent.commitTurn(assistantTurn("delegate", "delegated"), types.ConversationLanguage.default());

    var forked = try forkSession(&t.store, alloc, parent.id());
    defer forked.deinit(alloc);
    try testing.expectEqual(@as(usize, 1), forked.copied_agents);
    const fork = try Session.resumeSession(alloc, &t.store, .{ .id = forked.id }, "/w", .ask);
    defer fork.close();
    const owned = try fork.children(alloc);
    defer freeChildren(alloc, owned);
    try testing.expectEqual(@as(usize, 1), owned.len);

    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const lines = (try fork.pendingReportLines(a)) orelse return error.TestExpectedReportLines;
    try testing.expect(lines.len > 0);
    for (lines) |line| {
        const named = switch (line) {
            .spawned => |l| l.child,
            .finished => |l| l.child,
            .taken => |l| l.child,
        };
        try testing.expectEqualStrings(owned[0].id, named);
    }
    const source_lines = try parent.reportLines(a);
    try testing.expectEqual(@as(usize, 2), source_lines.len);
    try testing.expectEqualStrings(kept_id, source_lines[0].spawned.child);
    try testing.expectEqualStrings(kept_id, source_lines[1].finished.child);
}

test "a later session_created line does not hide a session's own report lines" {
    const alloc = testing.allocator;
    const io = io_mod.getIo();
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var model = "test-model".*;
    const kid_id = "1786460757753-kept";
    const parent = try Session.create(alloc, &t.store, "/w", .ask, testSeed(&model));
    defer parent.close();
    const id = blk: {
        try parent.beginTurn();
        try parent.appendChildLines(&.{.{ .spawned = .{ .child = kid_id, .work_id = "w1", .data = "{\"fingerprint\":\"ab\",\"report\":\"final\"}" } }});
        {
            const child = try Session.openChild(alloc, &t.store, parent.id(), kid_id, "/w", childSeed(&model, "Be brief."));
            defer child.close();
            try child.commitTurn(assistantTurn("task one", "done one"), types.ConversationLanguage.default());
        }
        try parent.appendChildLines(&.{.{ .finished = .{ .child = kid_id, .work_id = "w1", .outcome = .ok, .data = "{\"report\":true}" } }});
        try parent.commitTurn(assistantTurn("delegate", "delegated"), types.ConversationLanguage.default());
        const before = try parent.reportLines(a);
        try testing.expectEqual(@as(usize, 2), before.len);
        try testing.expectEqualStrings(kid_id, before[0].spawned.child);
        try testing.expectEqualStrings(kid_id, before[1].finished.child);
        break :blk try alloc.dupe(u8, parent.id());
    };
    defer alloc.free(id);

    const log_path = try std.Io.Dir.path.join(alloc, &.{ ".fx", "sessions", "v2", id, "log.jsonl" });
    defer alloc.free(log_path);
    const bytes = try t.tmp.dir.readFileAlloc(io, log_path, alloc, .limited(1 << 20));
    defer alloc.free(bytes);
    const first_nl = std.mem.findScalarPos(u8, bytes, 0, '\n') orelse return error.TestExpectedLine;
    const second_nl = std.mem.findScalarPos(u8, bytes, first_nl + 1, '\n') orelse return error.TestExpectedLine;
    const first = bytes[0..first_nl];
    const first_payload = first[0 .. std.mem.findLast(u8, first, ",\"crc\":\"") orelse return error.TestExpectedChecksum];

    const renamed = try std.mem.replaceOwned(u8, alloc, first_payload, "\"kind\":\"session_created\"", "\"kind\":\"session_seed\"");
    defer alloc.free(renamed);
    const seq_two = try std.mem.replaceOwned(u8, alloc, first_payload, "\"seq\":1,", "\"seq\":2,");
    defer alloc.free(seq_two);
    var forked_line: std.ArrayList(u8) = .empty;
    defer forked_line.deinit(alloc);
    try forked_line.appendSlice(alloc, seq_two);
    try forked_line.appendSlice(alloc, ",\"forked_from\":{\"id\":\"1786460757753-source\",\"seq\":1000}");

    const frame = struct {
        fn line(gpa: Allocator, out: *std.ArrayList(u8), payload: []const u8) !void {
            try out.appendSlice(gpa, payload);
            try out.print(gpa, ",\"crc\":\"{x:0>8}\"}}\n", .{std.hash.crc.@"CRC-32/ISCSI".hash(payload)});
        }
    };
    var patched: std.ArrayList(u8) = .empty;
    defer patched.deinit(alloc);
    try frame.line(alloc, &patched, renamed);
    try frame.line(alloc, &patched, forked_line.items);
    try patched.appendSlice(alloc, bytes[second_nl + 1 ..]);
    try t.tmp.dir.writeFile(io, .{ .sub_path = log_path, .data = patched.items });

    const lines = try parent.reportLines(a);
    try testing.expectEqual(@as(usize, 2), lines.len);
    try testing.expectEqualStrings(kid_id, lines[0].spawned.child);
    try testing.expectEqualStrings(kid_id, lines[1].finished.child);
}

fn reportChild(line: ReportLine) []const u8 {
    return switch (line) {
        .spawned => |l| l.child,
        .finished => |l| l.child,
        .taken => |l| l.child,
    };
}

fn childFinishedSeq(t: *TestHome, id: []const u8, child: []const u8) !u64 {
    var page = try t.store.manager.read(testing.allocator, id, .start, .forward, 1000);
    defer page.deinit();
    var found: ?u64 = null;
    for (page.entries) |entry| {
        const body = entry.body orelse continue;
        switch (body) {
            .child_finished => |line| if (std.mem.eql(u8, line.child, child)) {
                found = entry.seq;
            },
            else => {},
        }
    }
    return found orelse error.TestExpectedChildFinished;
}

fn forkOriginSeq(t: *TestHome, id: []const u8) !u64 {
    var page = try t.store.manager.read(testing.allocator, id, .start, .forward, 1);
    defer page.deinit();
    return page.entries[0].body.?.session_created.forked_from.?.seq;
}

fn delegateInTurn(t: *TestHome, parent: *Session, model: []u8, child_id: []const u8, work_id: []const u8) !void {
    try parent.beginTurn();
    try parent.appendChildLines(&.{.{ .spawned = .{ .child = child_id, .work_id = work_id, .data = "{\"fingerprint\":\"ab\",\"report\":\"final\"}" } }});
    {
        const child = try Session.openChild(testing.allocator, &t.store, parent.id(), child_id, "/w", childSeed(model, "Be brief."));
        defer child.close();
        try child.commitTurn(assistantTurn("task", "done"), types.ConversationLanguage.default());
    }
    try parent.appendChildLines(&.{.{ .finished = .{ .child = child_id, .work_id = work_id, .outcome = .ok, .data = "{\"report\":true}" } }});
    try parent.commitTurn(assistantTurn("delegate", "delegated"), types.ConversationLanguage.default());
}

test "a subagent copy whose cut lands on its own subagent's child_finished line leaves that line out" {
    const alloc = testing.allocator;
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var model = "test-model".*;
    const parent = try Session.create(alloc, &t.store, "/w", .ask, testSeed(&model));
    defer parent.close();
    const kid_id = "1786460757753-kept";
    const grand_id = "1786460757753-grand";
    try parent.beginTurn();
    try parent.appendChildLines(&.{.{ .spawned = .{ .child = kid_id, .work_id = "w1", .data = "{\"fingerprint\":\"ab\",\"report\":\"final\"}" } }});
    const kid = try Session.openChild(alloc, &t.store, parent.id(), kid_id, "/w", childSeed(&model, "Be brief."));
    defer kid.close();
    try kid.commitTurn(assistantTurn("task one", "done one"), types.ConversationLanguage.default());
    try kid.appendChildLines(&.{.{ .spawned = .{ .child = grand_id, .work_id = "g1", .data = "{\"fingerprint\":\"cd\",\"report\":\"final\"}" } }});
    {
        const grand = try Session.openChild(alloc, &t.store, kid.id(), grand_id, "/w", childSeed(&model, "Be brief."));
        defer grand.close();
        try grand.commitTurn(assistantTurn("task two", "done two"), types.ConversationLanguage.default());
    }
    try kid.appendChildLines(&.{.{ .finished = .{ .child = grand_id, .work_id = "g1", .outcome = .ok, .data = "{\"report\":true}" } }});
    try parent.appendChildLines(&.{.{ .finished = .{ .child = kid_id, .work_id = "w1", .outcome = .ok, .data = "{\"report\":true}" } }});
    try parent.commitTurn(assistantTurn("delegate", "delegated"), types.ConversationLanguage.default());

    var forked = try forkSession(&t.store, alloc, parent.id());
    defer forked.deinit(alloc);
    try testing.expectEqual(@as(usize, 1), forked.copied_agents);
    const fork = try Session.resumeSession(alloc, &t.store, .{ .id = forked.id }, "/w", .ask);
    defer fork.close();
    const copies = try fork.children(alloc);
    defer freeChildren(alloc, copies);
    try testing.expectEqual(@as(usize, 1), copies.len);
    const copy_id = copies[0].id;
    try testing.expectEqual(try childFinishedSeq(&t, kid_id, grand_id), try forkOriginSeq(&t, copy_id));

    const copy = try Session.openChild(alloc, &t.store, fork.id(), copy_id, "/w", testSeed(&model));
    defer copy.close();
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const copy_lines = try copy.reportLines(arena.allocator());
    for (copy_lines) |line| try testing.expect(!std.mem.eql(u8, grand_id, reportChild(line)));

    const own_lines = try kid.reportLines(arena.allocator());
    try testing.expectEqual(@as(usize, 2), own_lines.len);
    try testing.expectEqualStrings(grand_id, own_lines[0].spawned.child);
    try testing.expectEqualStrings(grand_id, own_lines[1].finished.child);
}

test "a fork's report lines keep its own owed reports and leave out the source's" {
    const alloc = testing.allocator;
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var model = "test-model".*;
    const parent = try Session.create(alloc, &t.store, "/w", .ask, testSeed(&model));
    defer parent.close();
    const kid_a = "1786460757753-kept";
    try delegateInTurn(&t, parent, &model, kid_a, "w1");

    var forked = try forkSession(&t.store, alloc, parent.id());
    defer forked.deinit(alloc);
    try testing.expectEqual(@as(usize, 1), forked.copied_agents);
    const fork = try Session.resumeSession(alloc, &t.store, .{ .id = forked.id }, "/w", .ask);
    defer fork.close();
    const owned = try fork.children(alloc);
    defer freeChildren(alloc, owned);
    try testing.expectEqual(@as(usize, 1), owned.len);
    const copy_a = owned[0].id;

    const kid_b = "1786460757753-bee";
    try delegateInTurn(&t, fork, &model, kid_b, "w2");

    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const lines = try fork.reportLines(a);
    var spawned_b = false;
    var finished_b = false;
    for (lines) |line| {
        const child = reportChild(line);
        try testing.expect(!std.mem.eql(u8, kid_a, child));
        try testing.expect(std.mem.eql(u8, kid_b, child) or std.mem.eql(u8, copy_a, child));
        switch (line) {
            .spawned => |l| if (std.mem.eql(u8, kid_b, l.child)) {
                spawned_b = true;
            },
            .finished => |l| if (std.mem.eql(u8, kid_b, l.child)) {
                finished_b = true;
            },
            .taken => {},
        }
    }
    try testing.expect(spawned_b and finished_b);

    const source_lines = try parent.reportLines(a);
    try testing.expectEqual(@as(usize, 2), source_lines.len);
    try testing.expectEqualStrings(kid_a, source_lines[0].spawned.child);
    try testing.expectEqualStrings(kid_a, source_lines[1].finished.child);
}

test "a fork of a fork leaves out both earlier sessions' subagents" {
    const alloc = testing.allocator;
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var model = "test-model".*;
    const source = try Session.create(alloc, &t.store, "/w", .ask, testSeed(&model));
    defer source.close();
    const kid_a = "1786460757753-kept";
    try delegateInTurn(&t, source, &model, kid_a, "w1");

    var first_fork = try forkSession(&t.store, alloc, source.id());
    defer first_fork.deinit(alloc);
    const first = try Session.resumeSession(alloc, &t.store, .{ .id = first_fork.id }, "/w", .ask);
    defer first.close();
    const first_owned = try first.children(alloc);
    defer freeChildren(alloc, first_owned);
    try testing.expectEqual(@as(usize, 1), first_owned.len);
    const copy_a = first_owned[0].id;

    const kid_b = "1786460757753-bee";
    try delegateInTurn(&t, first, &model, kid_b, "w2");

    var second_fork = try forkSession(&t.store, alloc, first.id());
    defer second_fork.deinit(alloc);
    try testing.expect(try childFinishedSeq(&t, first.id(), kid_b) < try forkOriginSeq(&t, second_fork.id));
    const second = try Session.resumeSession(alloc, &t.store, .{ .id = second_fork.id }, "/w", .ask);
    defer second.close();
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const lines = try second.reportLines(arena.allocator());
    for (lines) |line| {
        const child = reportChild(line);
        try testing.expect(!std.mem.eql(u8, kid_a, child));
        try testing.expect(!std.mem.eql(u8, kid_b, child));
        try testing.expect(!std.mem.eql(u8, copy_a, child));
    }
}

test "a fork's pre-fork lines past the first read page are left out too" {
    const alloc = testing.allocator;
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var model = "test-model".*;
    const source = try Session.create(alloc, &t.store, "/w", .ask, testSeed(&model));
    defer source.close();
    for (0..110) |_| try source.commitTurn(assistantTurn("question", "answer"), types.ConversationLanguage.default());
    const kid_a = "1786460757753-late";
    try delegateInTurn(&t, source, &model, kid_a, "w1");

    var forked = try forkSession(&t.store, alloc, source.id());
    defer forked.deinit(alloc);
    var page = try t.store.manager.read(alloc, forked.id, .start, .forward, 1000);
    defer page.deinit();
    var spawned_at: ?usize = null;
    for (page.entries, 0..) |entry, index| {
        const body = entry.body orelse continue;
        switch (body) {
            .child_spawned => |line| if (std.mem.eql(u8, kid_a, line.child)) {
                spawned_at = index;
            },
            else => {},
        }
    }
    const index = spawned_at orelse return error.TestExpectedChildSpawned;
    try testing.expect(index > 300);
    try testing.expect(index >= replay_page_lines);

    const fork = try Session.resumeSession(alloc, &t.store, .{ .id = forked.id }, "/w", .ask);
    defer fork.close();
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const lines = try fork.reportLines(arena.allocator());
    for (lines) |line| try testing.expect(!std.mem.eql(u8, kid_a, reportChild(line)));
    const source_lines = try source.reportLines(arena.allocator());
    try testing.expectEqual(@as(usize, 2), source_lines.len);
}

test "forkSession refuses missing, invalid, child, and corrupt sessions" {
    const alloc = testing.allocator;
    const io = io_mod.getIo();
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var model = "test-model".*;
    try testing.expectError(error.SessionNotFound, forkSession(&t.store, alloc, "missing-session"));
    try testing.expectError(error.InvalidArgument, forkSession(&t.store, alloc, "bad/id"));
    try testing.expectEqual(error.InvalidSessionId, commandError(error.InvalidArgument));

    const parent = try Session.create(alloc, &t.store, "/w", .ask, testSeed(&model));
    defer parent.close();
    try parent.commitTurn(assistantTurn("delegate", "ok"), types.ConversationLanguage.default());
    const child_id = "1786460757753-kid";
    try parent.appendChildLines(&.{.{ .spawned = .{ .child = child_id, .work_id = "w1" } }});
    {
        const child = try Session.openChild(alloc, &t.store, parent.id(), child_id, "/w", childSeed(&model, "Be brief."));
        defer child.close();
        try child.commitTurn(assistantTurn("task", "done"), types.ConversationLanguage.default());
    }
    try testing.expectError(error.SessionNotFound, forkSession(&t.store, alloc, child_id));

    const corrupt = try Session.create(alloc, &t.store, "/w", .ask, testSeed(&model));
    const corrupt_id = try alloc.dupe(u8, corrupt.id());
    defer alloc.free(corrupt_id);
    try corrupt.commitTurn(assistantTurn("question", "answer"), types.ConversationLanguage.default());
    corrupt.close();
    const log_path = try savedLogPath(alloc, corrupt_id);
    defer alloc.free(log_path);
    try t.tmp.dir.writeFile(io, .{ .sub_path = log_path, .data = "not a log\n" });
    try testing.expectError(error.Corrupt, forkSession(&t.store, alloc, corrupt_id));
}

test "forkSession copies side folders, never a link, and reports when one is skipped" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    const io = io_mod.getIo();
    var model = "m".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .ask, testSeed(&model));
    try s.commitTurn(assistantTurn("q", "a"), types.ConversationLanguage.default());
    const id = try testing.allocator.dupe(u8, s.id());
    defer testing.allocator.free(id);
    s.close();
    {
        var fx = try io_mod.openOrCreateVerifiedPrivateDirFromDir(t.tmp.dir, ".fx");
        defer fx.close();
        var root = try io_mod.openOrCreateVerifiedPrivateDir(&fx, terminal_dir_name);
        defer root.close();
        var owner = try io_mod.openOrCreateVerifiedPrivateDir(&root, id);
        defer owner.close();
        try owner.dir.writeFile(io, .{ .sub_path = "top.txt", .data = "top", .flags = .{ .permissions = .fromMode(0o600) } });
        try owner.dir.symLink(io, "/etc/hosts", "link", .{});
    }

    var forked = try forkSession(&t.store, testing.allocator, id);
    defer forked.deinit(testing.allocator);
    try testing.expect(!forked.files_complete);
    try testing.expectEqual(@as(usize, 1), forked.history_len);
    const copy = try std.Io.Dir.path.join(testing.allocator, &.{ ".fx", terminal_dir_name, forked.id });
    defer testing.allocator.free(copy);
    var dir = try t.tmp.dir.openDir(io, copy, .{});
    defer dir.close(io);
    const top = try dir.readFileAlloc(io, "top.txt", testing.allocator, .limited(64));
    defer testing.allocator.free(top);
    try testing.expectEqualStrings("top", top);
    try testing.expectError(error.FileNotFound, dir.access(io, "link", .{ .follow_symlinks = false }));
}

const RecordedWriteEntry = struct {
    kind: std.meta.Tag(sm.Event),
    item_type: ?[]u8 = null,
    input_id: ?u64 = null,
};

const RecordedWriteBatch = struct {
    entries: []RecordedWriteEntry,
};

const WriteBatchRecorder = struct {
    var active: ?*WriteBatchRecorder = null;
    alloc: Allocator,
    batches: std.ArrayList(RecordedWriteBatch) = .empty,

    fn install(self: *WriteBatchRecorder) void {
        active = self;
        write_test_controls.test_write_sink = onWrite;
    }

    fn uninstall(self: *WriteBatchRecorder) void {
        write_test_controls.test_write_sink = null;
        active = null;
        for (self.batches.items) |batch| {
            for (batch.entries) |entry| if (entry.item_type) |name| self.alloc.free(name);
            self.alloc.free(batch.entries);
        }
        self.batches.deinit(self.alloc);
    }

    fn onWrite(events_ptr: ?*const anyopaque, len: usize) void {
        const self = active orelse return;
        const events: []const sm.Event = if (len > 0) @as([*]const sm.Event, @ptrCast(@alignCast(events_ptr.?)))[0..len] else &.{};
        const entries = self.alloc.alloc(RecordedWriteEntry, events.len) catch return;
        var built: usize = 0;
        errdefer {
            for (entries[0..built]) |entry| if (entry.item_type) |name| self.alloc.free(name);
            self.alloc.free(entries);
        }
        for (events, entries) |event, *out| {
            out.* = switch (event) {
                .item => |piece| .{
                    .kind = .item,
                    .item_type = self.alloc.dupe(u8, piece.type) catch return,
                },
                .input_accepted => |accepted| .{ .kind = .input_accepted, .input_id = accepted.id },
                .input_delivered => |delivered| .{ .kind = .input_delivered, .input_id = delivered.id },
                .input_withdrawn => |withdrawn| .{ .kind = .input_withdrawn, .input_id = withdrawn.id },
                else => .{ .kind = std.meta.activeTag(event) },
            };
            built += 1;
        }
        self.batches.append(self.alloc, .{ .entries = entries }) catch return;
    }
};

test "encodePiece omits input_id from user and steering wire JSON" {
    const a = testing.allocator;
    const plain_user = try encodePiece(a, .{ .user = .{ .text = "hello" } });
    defer a.free(plain_user);
    const tagged_user = try encodePiece(a, .{ .user = .{ .text = "hello", .input_id = 42 } });
    defer a.free(tagged_user);
    try testing.expectEqualStrings(plain_user, tagged_user);
    try testing.expect(std.mem.find(u8, tagged_user, "input_id") == null);

    const plain_steering = try encodePiece(a, .{ .steering = .{ .text = "adjust" } });
    defer a.free(plain_steering);
    const tagged_steering = try encodePiece(a, .{ .steering = .{ .text = "adjust", .input_id = 7 } });
    defer a.free(tagged_steering);
    try testing.expectEqualStrings(plain_steering, tagged_steering);
    try testing.expect(std.mem.find(u8, tagged_steering, "input_id") == null);
}

test "steering write with input_id emits item steering and input_delivered in one batch with consecutive seq" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var recorder = WriteBatchRecorder{ .alloc = testing.allocator };
    recorder.install();
    defer recorder.uninstall();

    var model = "m".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .app, testSeed(&model));
    const sid = try testing.allocator.dupe(u8, s.id());
    defer testing.allocator.free(sid);
    const user: types.UserTurn = .{ .text = @constCast("first prompt") };
    try s.appendProgress(user, .{}, .{});

    var steer = [_]types.PersistedSteering{.{
        .text = @constCast("adjust plan"),
        .after_tool_step_count = 0,
        .input_id = 7,
    }};
    const before_batches = recorder.batches.items.len;
    try s.appendProgress(user, .{ .steering = &steer }, .{});
    const after_batches = recorder.batches.items.len;
    try testing.expectEqual(before_batches + 1, after_batches);

    const batch = recorder.batches.items[before_batches];
    var found_in_batch = false;
    for (0..batch.entries.len -| 1) |i| {
        const cur = batch.entries[i];
        const next = batch.entries[i + 1];
        if (cur.kind == .item and cur.item_type != null and std.mem.eql(u8, cur.item_type.?, "steering") and
            next.kind == .input_delivered and next.input_id == @as(?u64, 7))
        {
            found_in_batch = true;
            break;
        }
    }
    try testing.expect(found_in_batch);
    s.close();

    var page = try t.store.manager.read(testing.allocator, sid, .start, .forward, 100);
    defer page.deinit();
    var steer_seq: ?u64 = null;
    var steer_ts: ?u64 = null;
    var delivered_seq: ?u64 = null;
    var delivered_ts: ?u64 = null;
    for (page.entries) |entry| {
        const body = entry.body orelse continue;
        switch (body) {
            .item => |piece| if (std.mem.eql(u8, piece.type, "steering")) {
                try testing.expect(std.mem.find(u8, piece.data, "input_id") == null);
                steer_seq = entry.seq;
                steer_ts = entry.ts_ms;
            },
            .input_delivered => |d| if (d.id == 7) {
                delivered_seq = entry.seq;
                delivered_ts = entry.ts_ms;
            },
            else => {},
        }
    }
    try testing.expect(steer_seq != null);
    try testing.expectEqual(steer_seq.? + 1, delivered_seq.?);
    try testing.expectEqual(steer_ts, delivered_ts);
}

test "second write repeating streamed piece adds no second input_delivered marker" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var model = "m".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .app, testSeed(&model));
    const sid = try testing.allocator.dupe(u8, s.id());
    defer testing.allocator.free(sid);

    const id1 = try s.recordInputAccepted("prompt");
    const user: types.UserTurn = .{ .text = @constCast("prompt"), .input_id = id1 };
    try s.appendProgress(user, .{}, .{});
    const id2 = try s.recordInputAccepted("steer");
    var steer = [_]types.PersistedSteering{.{ .text = @constCast("steer"), .after_tool_step_count = 0, .input_id = id2 }};
    try s.appendProgress(user, .{ .steering = &steer }, .{});
    try s.commitTurn(.{ .assistant = .{ .user = user, .assistant = @constCast("done"), .execution = .{ .steering = &steer } } }, types.ConversationLanguage.default());
    s.close();

    var page = try t.store.manager.read(testing.allocator, sid, .start, .forward, 100);
    defer page.deinit();
    var user_markers: usize = 0;
    var steer_markers: usize = 0;
    for (page.entries) |entry| {
        const body = entry.body orelse continue;
        if (body == .input_delivered) {
            if (body.input_delivered.id == id1) user_markers += 1;
            if (body.input_delivered.id == id2) steer_markers += 1;
        }
    }
    try testing.expectEqual(@as(usize, 1), user_markers);
    try testing.expectEqual(@as(usize, 1), steer_markers);
}

test "user piece first landing at commit gets input_delivered in the commit batch" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var recorder = WriteBatchRecorder{ .alloc = testing.allocator };
    recorder.install();
    defer recorder.uninstall();

    var model = "m".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .app, testSeed(&model));
    const sid = try testing.allocator.dupe(u8, s.id());
    defer testing.allocator.free(sid);

    const id1 = try s.recordInputAccepted("commit-only prompt");
    const before_batches = recorder.batches.items.len;
    try s.commitTurn(.{ .assistant = .{
        .user = .{ .text = @constCast("commit-only prompt"), .input_id = id1 },
        .assistant = @constCast("ok"),
    } }, types.ConversationLanguage.default());
    const after_batches = recorder.batches.items.len;
    try testing.expectEqual(before_batches + 1, after_batches);

    const batch = recorder.batches.items[before_batches];
    var saw_user = false;
    var saw_delivered = false;
    var saw_committed = false;
    for (0..batch.entries.len) |i| {
        const cur = batch.entries[i];
        if (cur.kind == .item and cur.item_type != null and std.mem.eql(u8, cur.item_type.?, "user")) {
            saw_user = true;
            if (i + 1 < batch.entries.len and batch.entries[i + 1].kind == .input_delivered and batch.entries[i + 1].input_id == @as(?u64, id1)) {
                saw_delivered = true;
            }
        }
        if (cur.kind == .turn_committed) saw_committed = true;
    }
    try testing.expect(saw_user and saw_delivered and saw_committed);
    s.close();

    var page = try t.store.manager.read(testing.allocator, sid, .start, .forward, 100);
    defer page.deinit();
    var user_seq: ?u64 = null;
    var delivered_seq: ?u64 = null;
    for (page.entries) |entry| {
        const body = entry.body orelse continue;
        switch (body) {
            .item => |piece| if (std.mem.eql(u8, piece.type, "user")) {
                try testing.expect(std.mem.find(u8, piece.data, "input_id") == null);
                user_seq = entry.seq;
            },
            .input_delivered => |d| if (d.id == id1) {
                delivered_seq = entry.seq;
            },
            else => {},
        }
    }
    try testing.expectEqual(user_seq.? + 1, delivered_seq.?);
}

test "pendingAcceptedInputs returns accepted minus delivered minus withdrawn in log order" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var recorder = WriteBatchRecorder{ .alloc = testing.allocator };
    recorder.install();
    defer recorder.uninstall();

    var model = "m".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .app, testSeed(&model));
    defer s.close();

    const id1 = try s.recordInputAccepted("withdrawn single");
    const id2 = try s.recordInputAccepted("delivered prompt");
    const id3 = try s.recordInputAccepted("pending one");
    const id4 = try s.recordInputAccepted("pending two");
    const id5 = try s.recordInputAccepted("pending three");

    try s.commitTurn(.{ .assistant = .{
        .user = .{ .text = @constCast("delivered prompt"), .input_id = id2 },
        .assistant = @constCast("ok"),
    } }, types.ConversationLanguage.default());
    try s.recordInputWithdrawn(id1);

    var first = try s.pendingAcceptedInputs(testing.allocator);
    defer first.deinit(testing.allocator);
    try testing.expectEqualSlices(u64, &.{ id3, id4, id5 }, first.ids);
    try testing.expectEqual(@as(usize, 3), first.texts.len);
    try testing.expectEqualStrings("pending one", first.texts[0]);
    try testing.expectEqualStrings("pending two", first.texts[1]);
    try testing.expectEqualStrings("pending three", first.texts[2]);

    const before_batches = recorder.batches.items.len;
    try s.recordInputsWithdrawn(&.{ id3, id5 });
    try testing.expectEqual(before_batches + 1, recorder.batches.items.len);
    try testing.expectEqual(@as(usize, 2), recorder.batches.items[before_batches].entries.len);

    var second = try s.pendingAcceptedInputs(testing.allocator);
    defer second.deinit(testing.allocator);
    try testing.expectEqualSlices(u64, &.{id4}, second.ids);
    try testing.expectEqual(@as(usize, 1), second.texts.len);
    try testing.expectEqualStrings("pending two", second.texts[0]);
}

test "accepted input ids continue after session reopen" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var model = "m".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .app, testSeed(&model));
    const sid = try testing.allocator.dupe(u8, s.id());
    defer testing.allocator.free(sid);

    const id1 = try s.recordInputAccepted("first");
    const id2 = try s.recordInputAccepted("second");
    try testing.expectEqual(@as(u64, 1), id1);
    try testing.expectEqual(@as(u64, 2), id2);
    try s.commitTurn(.{ .assistant = .{
        .user = .{ .text = @constCast("first"), .input_id = id1 },
        .assistant = @constCast("ok"),
    } }, types.ConversationLanguage.default());
    s.close();

    const reopened = try Session.resumeSession(testing.allocator, &t.store, .{ .id = sid }, "/w", .app);
    defer reopened.close();
    const id3 = try reopened.recordInputAccepted("third");
    try testing.expect(id3 > id2);
    try testing.expectEqual(reopened.opened_last_seq + 1, id3);

    var pending = try reopened.pendingAcceptedInputs(testing.allocator);
    defer pending.deinit(testing.allocator);
    try testing.expectEqualSlices(u64, &.{ id2, id3 }, pending.ids);
}

test "input records held before turn 1 publish with turn 1" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var model = "m".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .app, testSeed(&model));
    const sid = try testing.allocator.dupe(u8, s.id());
    defer testing.allocator.free(sid);

    const id1 = try s.recordInputAccepted("held pending");
    const id2 = try s.recordInputAccepted("held withdrawn");
    try s.recordInputWithdrawn(id2);
    try testing.expect(!s.saved());

    try s.commitTurn(.{ .assistant = .{
        .user = .{ .text = @constCast("turn one") },
        .assistant = @constCast("ok"),
    } }, types.ConversationLanguage.default());
    try testing.expect(s.saved());
    s.close();

    const reopened = try Session.resumeSession(testing.allocator, &t.store, .{ .id = sid }, "/w", .app);
    defer reopened.close();
    var pending = try reopened.pendingAcceptedInputs(testing.allocator);
    defer pending.deinit(testing.allocator);
    try testing.expectEqualSlices(u64, &.{id1}, pending.ids);
    try testing.expectEqual(@as(usize, 1), pending.texts.len);
    try testing.expectEqualStrings("held pending", pending.texts[0]);

    var restored = try reopened.restore(testing.allocator);
    defer restored.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), restored.history.len);
    try testing.expectEqualStrings("turn one", restored.history[0].assistant.user.text);
}

var test_read_to_count: if (builtin.is_test) std.atomic.Value(usize) else void = if (builtin.is_test) .init(0) else {};

test "eb03: recordInputAccepted assigns ids across reopen without reading old records and stays unique before turn 1" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var model = "m".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .app, testSeed(&model));
    const sid = try testing.allocator.dupe(u8, s.id());
    defer testing.allocator.free(sid);

    const id1 = try s.recordInputAccepted("held one");
    const id2 = try s.recordInputAccepted("held two");
    try testing.expect(id1 >= 1);
    try testing.expect(id2 > id1);
    try s.recordInputWithdrawn(id2);

    try s.commitTurn(.{ .assistant = .{
        .user = .{ .text = @constCast("turn one") },
        .assistant = @constCast("done"),
    } }, types.ConversationLanguage.default());
    s.close();

    const reopened = try Session.resumeSession(testing.allocator, &t.store, .{ .id = sid }, "/w", .app);
    defer reopened.close();
    const reads_before = test_read_to_count.load(.acquire);
    const id3 = try reopened.recordInputAccepted("after reopen");
    try testing.expectEqual(reads_before, test_read_to_count.load(.acquire));
    try testing.expect(id3 > id2);

    var pending = try reopened.pendingAcceptedInputs(testing.allocator);
    defer pending.deinit(testing.allocator);
    try testing.expectEqualSlices(u64, &.{ id1, id3 }, pending.ids);
}

test "eb03: fork copies lines 2..S byte-for-byte and appends input_withdrawn for pending inputs" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var model = "m".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .app, testSeed(&model));
    defer s.close();

    const pending1 = try s.recordInputAccepted("pending before turn 1");
    const delivered_id = try s.recordInputAccepted("delivered turn 1");
    const user1: types.UserTurn = .{ .text = @constCast("delivered turn 1"), .input_id = delivered_id };
    try s.commitTurn(.{ .assistant = .{
        .user = user1,
        .assistant = @constCast("answer 1"),
    } }, types.ConversationLanguage.default());

    const withdrawn_id = try s.recordInputAccepted("withdrawn turn 2");
    try s.recordInputWithdrawn(withdrawn_id);
    const pending2 = try s.recordInputAccepted("pending before turn 2");
    try s.commitTurn(.{ .assistant = .{
        .user = .{ .text = @constCast("turn two") },
        .assistant = @constCast("answer 2"),
    } }, types.ConversationLanguage.default());

    const io = io_mod.getIo();
    const src_log_path = try std.Io.Dir.path.join(testing.allocator, &.{ ".fx", "sessions", "v2", s.id(), "log.jsonl" });
    defer testing.allocator.free(src_log_path);
    const src_bytes = try t.tmp.dir.readFileAlloc(io, src_log_path, testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(src_bytes);

    const src_line1_end = std.mem.findScalar(u8, src_bytes, '\n').? + 1;

    for ([_]u64{ 1, 2, 3 }) |before_turn| {
        var cut_end: usize = src_line1_end;
        if (before_turn == 1) {
            while (std.mem.findScalarPos(u8, src_bytes, cut_end, '\n')) |nl| {
                const line = src_bytes[cut_end .. nl + 1];
                if (std.mem.find(u8, line, "\"kind\":\"turn_started\"") != null) break;
                cut_end = nl + 1;
            }
        } else {
            var seen_commits: u64 = 0;
            while (std.mem.findScalarPos(u8, src_bytes, cut_end, '\n')) |nl| {
                const line = src_bytes[cut_end .. nl + 1];
                cut_end = nl + 1;
                if (std.mem.find(u8, line, "\"kind\":\"turn_committed\"") != null) {
                    seen_commits += 1;
                    if (seen_commits == before_turn - 1) break;
                }
            }
        }
        const expected_copied = src_bytes[src_line1_end..cut_end];

        const forked = try s.fork(testing.allocator, .{
            .before_turn = before_turn,
            .workspace = "/w",
            .host = .app,
        });
        const fork_id = try testing.allocator.dupe(u8, forked.id());
        defer testing.allocator.free(fork_id);
        defer forked.close();

        var pending = try forked.pendingAcceptedInputs(testing.allocator);
        defer pending.deinit(testing.allocator);
        try testing.expectEqual(@as(usize, 0), pending.ids.len);

        const log_path = try std.Io.Dir.path.join(testing.allocator, &.{ ".fx", "sessions", "v2", fork_id, "log.jsonl" });
        defer testing.allocator.free(log_path);
        const fork_bytes = try t.tmp.dir.readFileAlloc(io, log_path, testing.allocator, .limited(1 << 20));
        defer testing.allocator.free(fork_bytes);

        const fork_line1_end = std.mem.findScalar(u8, fork_bytes, '\n').? + 1;
        try testing.expect(fork_bytes.len >= fork_line1_end + expected_copied.len);
        try testing.expectEqualSlices(u8, expected_copied, fork_bytes[fork_line1_end .. fork_line1_end + expected_copied.len]);

        const tail = fork_bytes[fork_line1_end + expected_copied.len ..];
        var tail_withdrawn: std.ArrayList(u64) = .empty;
        defer tail_withdrawn.deinit(testing.allocator);
        var at: usize = 0;
        while (std.mem.findScalarPos(u8, tail, at, '\n')) |nl| : (at = nl + 1) {
            const line = tail[at .. nl + 1];
            const parsed = try std.json.parseFromSlice(struct { kind: []const u8, id: ?u64 = null }, testing.allocator, line, .{ .ignore_unknown_fields = true });
            defer parsed.deinit();
            try testing.expectEqualStrings("input_withdrawn", parsed.value.kind);
            try tail_withdrawn.append(testing.allocator, parsed.value.id.?);
        }
        if (before_turn == 1) {
            try testing.expectEqualSlices(u64, &.{ pending1, delivered_id }, tail_withdrawn.items);
        } else if (before_turn == 2) {
            try testing.expectEqualSlices(u64, &.{pending1}, tail_withdrawn.items);
        } else {
            try testing.expectEqualSlices(u64, &.{ pending1, pending2 }, tail_withdrawn.items);
        }
    }
}

test "FXC-2254: savedModel and session_adapter heap JSON parsers return OutOfMemory on parse OOM" {
    const base_alloc = testing_allocator.no_resize;

    {
        var failing = std.testing.FailingAllocator.init(base_alloc, .{ .fail_index = 0 });
        var arena = std.heap.ArenaAllocator.init(failing.allocator());
        defer arena.deinit();
        try testing.expectError(error.OutOfMemory, savedModel(arena.allocator(), "{\"model\":\"m\"}"));
        try testing.expect(failing.has_induced_failure);
    }
    {
        var failing = std.testing.FailingAllocator.init(base_alloc, .{ .fail_index = 0 });
        var arena = std.heap.ArenaAllocator.init(failing.allocator());
        defer arena.deinit();
        try testing.expectError(error.OutOfMemory, isJsonObject(arena.allocator(), "{\"a\":1}"));
        try testing.expect(failing.has_induced_failure);
    }
    {
        var failing = std.testing.FailingAllocator.init(base_alloc, .{ .fail_index = 0 });
        var arena = std.heap.ArenaAllocator.init(failing.allocator());
        defer arena.deinit();
        try testing.expectError(
            error.OutOfMemory,
            parseV1Source(arena.allocator(), "{\"fingerprint\":\"0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef\",\"pad\":[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[1]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]}"),
        );
        try testing.expect(failing.has_induced_failure);
    }
    {
        var failing = std.testing.FailingAllocator.init(base_alloc, .{ .fail_index = 0 });
        var arena = std.heap.ArenaAllocator.init(failing.allocator());
        defer arena.deinit();
        try testing.expectError(
            error.OutOfMemory,
            continuedExtends(arena.allocator(), "{\"extends\":true,\"pad\":[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[1]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]}"),
        );
        try testing.expect(failing.has_induced_failure);
    }
    {
        var failing = std.testing.FailingAllocator.init(base_alloc, .{ .fail_index = 0 });
        var arena = std.heap.ArenaAllocator.init(failing.allocator());
        defer arena.deinit();
        try testing.expectError(error.OutOfMemory, decodeAuthor(arena.allocator(), "{\"by\":\"\\u0075ser\"}"));
        try testing.expect(failing.has_induced_failure);
    }
    {
        var failing = std.testing.FailingAllocator.init(base_alloc, .{ .fail_index = 0 });
        var arena = std.heap.ArenaAllocator.init(failing.allocator());
        defer arena.deinit();
        try testing.expectError(
            error.OutOfMemory,
            decodeBridgeCall(arena.allocator(), "{\"tool_call_id\":\"c1\",\"call_id\":\"b1\",\"tool\":\"t\",\"server\":\"s\",\"status\":\"ok\",\"at_ms\":1}"),
        );
        try testing.expect(failing.has_induced_failure);
    }
    {
        var failing = std.testing.FailingAllocator.init(base_alloc, .{ .fail_index = 0 });
        var arena = std.heap.ArenaAllocator.init(failing.allocator());
        defer arena.deinit();
        try testing.expectError(error.OutOfMemory, decodeCancelledCommand(arena.allocator(), "{\"call_id\":\"\\u0063all_1\"}"));
        try testing.expect(failing.has_induced_failure);
    }
    {
        var failing = std.testing.FailingAllocator.init(base_alloc, .{ .fail_index = 0 });
        var arena = std.heap.ArenaAllocator.init(failing.allocator());
        defer arena.deinit();
        try testing.expectError(error.OutOfMemory, decodeModelCall(arena.allocator(), "{\"at_ms\":1,\"provider\":\"gateway\",\"model\":\"m\"}"));
        try testing.expect(failing.has_induced_failure);
    }
}

test "FXC-2254: reportLines returns OutOfMemory on child_report parse OOM" {
    const base_alloc = testing_allocator.no_resize;
    const FailAt = struct {
        backing: Allocator,
        target: usize,
        calls: usize = 0,
        induced: bool = false,

        fn allocator(self: *@This()) Allocator {
            return .{ .ptr = self, .vtable = &.{ .alloc = allocFn, .resize = resizeFn, .remap = remapFn, .free = freeFn } };
        }
        fn allocFn(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const idx = self.calls;
            self.calls += 1;
            if (idx == self.target) {
                self.induced = true;
                return null;
            }
            return self.backing.rawAlloc(len, alignment, ret_addr);
        }
        fn resizeFn(ctx: *anyopaque, mem: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.backing.rawResize(mem, alignment, new_len, ret_addr);
        }
        fn remapFn(ctx: *anyopaque, mem: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.backing.rawRemap(mem, alignment, new_len, ret_addr);
        }
        fn freeFn(ctx: *anyopaque, mem: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.backing.rawFree(mem, alignment, ret_addr);
        }
    };

    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var model = "m".*;
    const s = try Session.create(base_alloc, &t.store, "/w", .ask, testSeed(&model));
    defer s.close();

    var steering = [_]types.PersistedSteering{.{
        .text = @constCast(agent_frame.report_header ++ "{\"agent\":\"reviewer\",\"child_id\":\"\\u0063hild_1\",\"work_id\":\"w1\"}\n"),
        .after_tool_step_count = 0,
    }};
    try s.commitTurn(.{ .assistant = .{
        .user = .{ .text = @constCast("go") },
        .assistant = @constCast("ok"),
        .execution = .{ .steering = &steering },
    } }, types.ConversationLanguage.default());

    var oom_seen: usize = 0;
    var target: usize = 0;
    while (target < 128) : (target += 1) {
        var arena = std.heap.ArenaAllocator.init(base_alloc);
        defer arena.deinit();
        var fail_at = FailAt{ .backing = arena.allocator(), .target = target };
        const res = s.reportLines(fail_at.allocator());
        if (!fail_at.induced) {
            const lines = try res;
            try testing.expectEqual(@as(usize, 1), lines.len);
            break;
        }
        if (res) |_| {
            return error.TestUnexpectedResult;
        } else |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            oom_seen += 1;
        }
    }
    try testing.expect(oom_seen > 0);
}

test "FXC-2254: loadMovedMap and loadRecords return OutOfMemory instead of InvalidSessionFormat on parse OOM" {
    const base_alloc = testing_allocator.no_resize;
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var model = "m".*;
    const s = try Session.create(base_alloc, &t.store, "/w", .ask, testSeed(&model));
    defer s.close();
    const user_turn: types.UserTurn = .{ .text = @constCast("go") };
    try s.appendProgress(user_turn, .{}, .{});
    try s.commitTurn(.{ .assistant = .{ .user = user_turn, .assistant = @constCast("ok") } }, types.ConversationLanguage.default());

    const zero_hash = "0000000000000000000000000000000000000000000000000000000000000000";
    var map_buf: std.Io.Writer.Allocating = .init(base_alloc);
    defer map_buf.deinit();
    try map_buf.writer.writeByte('{');
    for (0..64) |i| {
        if (i > 0) try map_buf.writer.writeByte(',');
        try map_buf.writer.print("\"k{d:0>2}\":\"{s}\"", .{ i, zero_hash });
    }
    try map_buf.writer.writeByte('}');
    const empty_map_hash = try s.handle.putBlob(map_buf.written());
    const moved_val = try std.mem.concat(base_alloc, u8, &.{
        "{\"map\":\"",
        &empty_map_hash,
        "\",\"pad\":[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[1]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]}",
    });
    defer base_alloc.free(moved_val);
    const rec_val = try std.mem.concat(base_alloc, u8, &.{
        "{\"map\":\"",
        &empty_map_hash,
        "\",\"pad\":[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[1]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]}",
    });
    defer base_alloc.free(rec_val);
    const blobs = [_][]const u8{&empty_map_hash};
    _ = try s.handle.append(&.{
        .{ .set = .{ .key = .moved_files, .value = moved_val, .blobs = &blobs } },
        .{ .set = .{ .key = .compaction_records, .value = rec_val, .blobs = &blobs } },
    });

    const saved_alloc = s.alloc;
    defer s.alloc = saved_alloc;

    var moved_oom = false;
    var fail_index: usize = 0;
    while (fail_index < 64) : (fail_index += 1) {
        var failing = std.testing.FailingAllocator.init(base_alloc, .{ .fail_index = fail_index });
        s.alloc = failing.allocator();
        const res = s.loadMovedMap();
        if (!failing.has_induced_failure) {
            try res;
            break;
        }
        if (res) |_| {
            return error.TestUnexpectedResult;
        } else |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            moved_oom = true;
        }
    }
    try testing.expect(moved_oom);

    var rec_oom = false;
    fail_index = 0;
    while (fail_index < 64) : (fail_index += 1) {
        var failing = std.testing.FailingAllocator.init(base_alloc, .{ .fail_index = fail_index });
        s.alloc = failing.allocator();
        const res = s.loadRecords();
        if (!failing.has_induced_failure) {
            try res;
            break;
        }
        if (res) |_| {
            return error.TestUnexpectedResult;
        } else |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            rec_oom = true;
        }
    }
    try testing.expect(rec_oom);
}

test "FXC-2245: tool_display_output item persists plain text beside unchanged tool_result bytes, survives fork, and skips invalid or unknown items" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    const io = io_mod.getIo();
    const model_err = "Path not found: nowhere&quot;dir";
    const plain_err = "Path not found: nowhere\"dir";
    const plain_same = "Path not found: plain";

    var model1 = "m".*;
    const s1 = try Session.create(testing.allocator, &t.store, "/w", .ask, testSeed(&model1));
    const user: types.UserTurn = .{ .text = @constCast("find missing files") };
    var calls1 = [_]types.ToolCall{
        .{ .id = "call-quoted", .name = "read_file", .arguments_json = "{\"path\":\"nowhere\\\"dir\"}" },
        .{ .id = "call-plain", .name = "read_file", .arguments_json = "{\"path\":\"plain\"}" },
    };
    var results1 = [_]types.PersistedToolResult{
        .{ .tool_call_id = @constCast("call-quoted"), .tool_name = @constCast("read_file"), .status = .failure, .output = @constCast(model_err), .output_bytes = model_err.len, .stored_output_bytes = model_err.len, .display_output = @constCast(plain_err) },
        .{ .tool_call_id = @constCast("call-plain"), .tool_name = @constCast("read_file"), .status = .failure, .output = @constCast(plain_same), .output_bytes = plain_same.len, .stored_output_bytes = plain_same.len },
    };
    var steps1 = [_]types.ToolExecutionStep{.{ .tool_calls = &calls1, .tool_results = &results1 }};
    var turn1: types.HistoryTurn = .{ .assistant = .{ .user = user, .assistant = @constCast("done"), .execution = .{ .tool_steps = &steps1 } } };
    try s1.prepareTurn(&turn1);
    defer for (&results1) |result| {
        if (result.output_handle) |handle| testing.allocator.free(handle);
        if (result.preview) |preview| testing.allocator.free(preview);
    };
    try s1.commitTurn(turn1, types.ConversationLanguage.default());
    const id1 = try testing.allocator.dupe(u8, s1.id());
    defer testing.allocator.free(id1);
    s1.close();

    var model2 = "m".*;
    const s2 = try Session.create(testing.allocator, &t.store, "/w", .ask, testSeed(&model2));
    var calls2 = [_]types.ToolCall{.{ .id = "call-quoted", .name = "read_file", .arguments_json = "{\"path\":\"nowhere\\\"dir\"}" }};
    var results2 = [_]types.PersistedToolResult{
        .{ .tool_call_id = @constCast("call-quoted"), .tool_name = @constCast("read_file"), .status = .failure, .output = @constCast(model_err), .output_bytes = model_err.len, .stored_output_bytes = model_err.len },
    };
    var steps2 = [_]types.ToolExecutionStep{.{ .tool_calls = &calls2, .tool_results = &results2 }};
    var turn2: types.HistoryTurn = .{ .assistant = .{ .user = user, .assistant = @constCast("done"), .execution = .{ .tool_steps = &steps2 } } };
    try s2.prepareTurn(&turn2);
    defer for (&results2) |result| {
        if (result.output_handle) |handle| testing.allocator.free(handle);
        if (result.preview) |preview| testing.allocator.free(preview);
    };
    try s2.commitTurn(turn2, types.ConversationLanguage.default());
    const id2 = try testing.allocator.dupe(u8, s2.id());
    defer testing.allocator.free(id2);
    s2.close();

    try testing.expectEqual(@as(usize, 1), try countItems(t.store.manager, id1, tool_display_output_type));
    try testing.expectEqual(@as(usize, 0), try countItems(t.store.manager, id2, tool_display_output_type));
    const log1_path = try std.Io.Dir.path.join(testing.allocator, &.{ ".fx", "sessions", "v2", id1, "log.jsonl" });
    defer testing.allocator.free(log1_path);
    const log2_path = try std.Io.Dir.path.join(testing.allocator, &.{ ".fx", "sessions", "v2", id2, "log.jsonl" });
    defer testing.allocator.free(log2_path);
    const bytes1 = try t.tmp.dir.readFileAlloc(io, log1_path, testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(bytes1);
    const bytes2 = try t.tmp.dir.readFileAlloc(io, log2_path, testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(bytes2);

    const tr1_start = std.mem.find(u8, bytes1, "\"type\":\"tool_result\",\"data\":{\"call_id\":\"call-quoted\"") orelse return error.TestExpectedResult;
    const tr1_end = std.mem.findPos(u8, bytes1, tr1_start, ",\"crc\":") orelse return error.TestExpectedChecksum;
    const tr2_start = std.mem.find(u8, bytes2, "\"type\":\"tool_result\",\"data\":{\"call_id\":\"call-quoted\"") orelse return error.TestExpectedResult;
    const tr2_end = std.mem.findPos(u8, bytes2, tr2_start, ",\"crc\":") orelse return error.TestExpectedChecksum;
    try testing.expectEqualStrings(bytes2[tr2_start..tr2_end], bytes1[tr1_start..tr1_end]);
    try testing.expect(std.mem.find(u8, bytes1[tr1_start..tr1_end], "\"display_output\":") == null);

    {
        const history1 = try detailHistory(.{ .store = &t.store, .id = id1 }, testing.allocator);
        defer types.freeHistoryTurnSlice(testing.allocator, history1);
        const restored1 = history1[0].assistant.execution.tool_steps[0].tool_results;
        try testing.expectEqualStrings(model_err, restored1[0].output);
        try testing.expectEqualStrings(plain_err, restored1[0].display_output.?);
        try testing.expectEqualStrings(plain_same, restored1[1].output);
        try testing.expect(restored1[1].display_output == null);

        const history2 = try detailHistory(.{ .store = &t.store, .id = id2 }, testing.allocator);
        defer types.freeHistoryTurnSlice(testing.allocator, history2);
        const restored2 = history2[0].assistant.execution.tool_steps[0].tool_results;
        try testing.expectEqualStrings(model_err, restored2[0].output);
        try testing.expect(restored2[0].display_output == null);
    }

    var forked = try forkSession(&t.store, testing.allocator, id1);
    defer forked.deinit(testing.allocator);
    {
        const fork_history = try detailHistory(.{ .store = &t.store, .id = forked.id }, testing.allocator);
        defer types.freeHistoryTurnSlice(testing.allocator, fork_history);
        try testing.expectEqualStrings(plain_err, fork_history[0].assistant.execution.tool_steps[0].tool_results[0].display_output.?);
    }

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try testing.expect(try decodeToolDisplayOutput(a, "{\"call_id\":\"\",\"display_output\":\"x\"}") == null);
    try testing.expect(try decodeToolDisplayOutput(a, "{\"call_id\":\"c\",\"display_output\":\"\"}") == null);
    try testing.expect(try decodeToolDisplayOutput(a, "not json") == null);
    const decoded = (try decodeToolDisplayOutput(a, "{\"call_id\":\"c\",\"display_output\":\"plain\",\"future\":1}")).?;
    try testing.expectEqualStrings("plain", decoded.display_output);

    const log_with_unknown = try std.mem.replaceOwned(u8, testing.allocator, bytes1, "\"type\":\"" ++ tool_display_output_type ++ "\"", "\"type\":\"future_display_item\"");
    defer testing.allocator.free(log_with_unknown);
    var patched: std.ArrayList(u8) = .empty;
    defer patched.deinit(testing.allocator);
    var pos: usize = 0;
    while (std.mem.findScalarPos(u8, log_with_unknown, pos, '\n')) |nl| : (pos = nl + 1) {
        const line = log_with_unknown[pos..nl];
        if (std.mem.find(u8, line, "\"type\":\"future_display_item\"") != null) {
            const crc_at = std.mem.findLast(u8, line, ",\"crc\":\"") orelse return error.TestExpectedChecksum;
            const crc = std.hash.crc.@"CRC-32/ISCSI".hash(line[0..crc_at]);
            try patched.appendSlice(testing.allocator, line[0..crc_at]);
            try patched.print(testing.allocator, ",\"crc\":\"{x:0>8}\"}}\n", .{crc});
        } else {
            try patched.appendSlice(testing.allocator, line);
            try patched.append(testing.allocator, '\n');
        }
    }
    try t.tmp.dir.writeFile(io, .{ .sub_path = log1_path, .data = patched.items });
    {
        const skipped_history = try detailHistory(.{ .store = &t.store, .id = id1 }, testing.allocator);
        defer types.freeHistoryTurnSlice(testing.allocator, skipped_history);
        const restored = skipped_history[0].assistant.execution.tool_steps[0].tool_results;
        try testing.expectEqualStrings(model_err, restored[0].output);
        try testing.expect(restored[0].display_output == null);
    }
}

test "FXC-2576: a display text above the inline limit saves with a new session's first turn and comes back whole" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var model = "m".*;
    const s = try Session.create(testing.allocator, &t.store, "/w", .ask, testSeed(&model));
    const plain = try testing.allocator.alloc(u8, max_inline_piece_bytes + 10);
    defer testing.allocator.free(plain);
    @memset(plain, 'p');
    plain[0] = '"';
    const model_err = "Path not found: &quot;ppp";
    var calls = [_]types.ToolCall{.{ .id = "call-big", .name = "read_file", .arguments_json = "{\"path\":\"x\"}" }};
    var results = [_]types.PersistedToolResult{.{
        .tool_call_id = @constCast("call-big"),
        .tool_name = @constCast("read_file"),
        .status = .failure,
        .output = @constCast(model_err),
        .output_bytes = model_err.len,
        .stored_output_bytes = model_err.len,
        .output_handle = @constCast("tool-results/call-big.txt"),
        .preview = @constCast(model_err),
        .display_output = plain,
    }};
    var steps = [_]types.ToolExecutionStep{.{ .tool_calls = &calls, .tool_results = &results }};
    const turn: types.HistoryTurn = .{ .assistant = .{
        .user = .{ .text = @constCast("find it") },
        .assistant = @constCast("done"),
        .execution = .{ .tool_steps = &steps },
    } };
    try s.commitTurn(turn, types.ConversationLanguage.default());
    const id = try testing.allocator.dupe(u8, s.id());
    defer testing.allocator.free(id);
    s.close();

    try testing.expectEqual(@as(usize, 1), try countItems(t.store.manager, id, tool_display_output_type));
    const history = try detailHistory(.{ .store = &t.store, .id = id }, testing.allocator);
    defer types.freeHistoryTurnSlice(testing.allocator, history);
    const restored = history[0].assistant.execution.tool_steps[0].tool_results[0];
    try testing.expectEqualStrings(plain, restored.display_output.?);
}
