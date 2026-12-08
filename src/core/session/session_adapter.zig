const std = @import("std");
const collections = @import("../shared/collections.zig");
const builtin = @import("builtin");
const sm = @import("session_manager");
pub const LogCursor = sm.Cursor;
pub const validSessionId = sm.validId;
const debug_trace = @import("../shared/debug_trace.zig");
const write_test_controls = @import("write_test_controls.zig");
const cancel_marker = @import("cancel_marker.zig");
const io_mod = @import("../shared/io.zig");
const close_latch = @import("../shared/close_latch.zig");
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

const Continuation = struct {
    marker_pending: bool,
    base: std.ArrayList(PieceIdentity) = .empty,
    crashes: u8,
    from: ?u64,
    trim: Trim,

    fn extends(self: *const Continuation) bool {
        return self.base.items.len > 0;
    }

    fn clearBase(self: *Continuation, alloc: Allocator) void {
        freePieceIdentities(alloc, self.base.items);
        self.base.clearRetainingCapacity();
    }

    fn deinit(self: *Continuation, alloc: Allocator) void {
        freePieceIdentities(alloc, self.base.items);
        self.base.deinit(alloc);
    }
};

pub const files_dir_name = profile_paths.session_files_dir_name;
pub const terminal_dir_name = profile_paths.terminal_dir_name;
fn openFxFolderParent(parent: []const u8) !io_mod.VerifiedDir {
    return .{ .dir = try std.Io.Dir.openDirAbsolute(io_mod.getIo(), parent, .{ .iterate = true, .follow_symlinks = true }) };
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
            debug_trace.logf("session", "event=sessions_v2_home_unresolved err={t} using=given", .{err});
            break :blk try alloc.dupe(u8, home);
        };
        errdefer alloc.free(owned_home);
        try checkSessionsPath(owned_home);
        const root = try profile_paths.rootPath(alloc, home, &.{ profile_paths.sessions_dir_name, session_layout.sessions_v2_dir });
        defer alloc.free(root);
        const manager = try sm.Manager.init(alloc, io_mod.getIo(), .{
            .root = root,
            .message_types = &message_item_types,
            .diagnostics = .{ .context = null, .emit = traceDiagnostic },
        });
        const pid = processId();
        traceWiring("StoreOpen", "-", "", pid);
        return .{ .manager = manager, .home = owned_home, .pid = pid };
    }

    fn checkSessionsPath(home: []const u8) !void {
        var parent = openFxFolderParent(profile_paths.rootParent(home)) catch |err| switch (err) {
            error.FileNotFound => {
                const stat = std.Io.Dir.cwd().statFile(io_mod.getIo(), profile_paths.rootParent(home), .{ .follow_symlinks = false }) catch |stat_err| switch (stat_err) {
                    error.FileNotFound => return,
                    else => return stat_err,
                };
                if (stat.kind == .sym_link) return error.NotDir;
                return;
            },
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
        var home = try openFxFolderParent(profile_paths.rootParent(store.home));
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
        var home = try openFxFolderParent(profile_paths.rootParent(store.home));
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

    pub fn holderPid(store: *Store, id: []const u8) ?i64 {
        const status = store.manager.lockStatus(id) catch |err| {
            debug_trace.logf("session", "event=holder_pid_unread session={s} err={s}", .{ id, @errorName(err) });
            return null;
        };
        return switch (status) {
            .free => null,
            .busy => |pid| pid,
        };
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
            debug_trace.logf("session", "event=sessions_v2_doctor_skipped session={s}", .{id});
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
            debug_trace.logf("session", "event=doctor_v1_stopped session={s}", .{root.id});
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

    fn putRecord(ctx: *anyopaque, name: []const u8, bytes: []const u8) session_child_store.RecordError!void {
        const host = from(ctx);
        const io = io_mod.getIo();
        host.life.lockUncancelable(io);
        defer host.life.unlock(io);
        const handle = host.session orelse return error.BlobStoreClosed;
        const hash = handle.putBlob(bytes) catch |err| {
            if (handle.failedCause() != null) return error.SessionPersistenceUncertain;
            return host.storeFailed(err);
        };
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
    if (state.open_turn != null) return !state.open_turn_cancelling;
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
    closing_marks.store(true, .seq_cst);
    const deadline = io_mod.awakeMilliTimestamp() + @as(i64, @intCast(io_mod.close_wait_ms));
    if (!cancel_marker.waitMarked(markCancelledTurns, deadline)) {
        debug_trace.logf("session", "event=sessions_v2_cancel_marks_missing reason=deadline", .{});
    }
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

var closing_marks: std.atomic.Value(bool) = .init(false);

pub fn wakeCancelMarker() void {
    cancel_marker.wake();
}

fn markCancelledTurns() usize {
    const io = io_mod.getIo();
    if (!io_mod.lockWithin(&open_registry_mutex, io_mod.close_wait_ms)) return 1;
    defer open_registry_mutex.unlock(io);
    var missing: usize = 0;
    var node = open_registry.first;
    while (node) |current| : (node = current.next) {
        const session: *Session = @fieldParentPtr("open_node", current);
        if (session.markCancelled() == .busy) missing += 1;
    }
    return missing;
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
    cancel_intent: std.atomic.Value(?*const std.atomic.Value(bool)) = .init(null),
    watches_cancel: bool = false,
    turn_cancel_marked: bool = false,
    closing: bool = false,
    commit_completes: bool = false,
    open_node: std.DoublyLinkedList.Node = .{},
    open_registered: bool = false,
    last_turn: u64 = 0,
    continuation: ?Continuation = null,
    given_up_start: ?HistoryStart = null,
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

    fn write(self: *Session, events: []const sm.Event) WriteError!u64 {
        self.host.write_lock.lockUncancelable(io_mod.getIo());
        defer self.host.write_lock.unlock(io_mod.getIo());
        return self.writeLocked(events);
    }

    pub const WriteError = sm.AppendError || error{
        TurnEndHeld,
    };

    fn writeLocked(self: *Session, events: []const sm.Event) WriteError!u64 {
        return self.writeHeld(try self.admit(events), events);
    }

    const Admitted = struct {};

    fn admit(self: *Session, ends: []const sm.Event) error{TurnEndHeld}!Admitted {
        if (endsTurnUnfinished(ends) and !self.commit_completes and (self.closing or close_latch.marksBegan()) and !close_latch.runsClose()) {
            debug_trace.logf("app", "event=close_hold step=turn_end session={s}", .{self.id()});
            return error.TurnEndHeld;
        }
        return .{};
    }

    fn writeHeld(self: *Session, admitted: Admitted, events: []const sm.Event) sm.AppendError!u64 {
        _ = admitted;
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
        if (self.turn_open) {
            if (self.markCancelledForClose()) {
                debug_trace.logf("session", "event=sessions_v2_turn_cancelled_at_close session={s}", .{self.id()});
            } else if (self.markClosing()) {
                debug_trace.logf("session", "event=sessions_v2_turn_closing_marked session={s} by=close", .{self.id()});
            }
        }
        if (builtin.is_test) if (test_registry_leave) |hook| hook();
        unregisterOpenTurn(self);
        if (builtin.is_test) if (test_handle_closing) |hook| hook();
        if (self.turn_open and close_latch.marksBegan() and !close_latch.runsClose()) close_latch.holdWhileClosing("session_close");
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
        if (self.watches_cancel) {
            self.watches_cancel = false;
            cancel_marker.release();
        }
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
        self.clearContinuation();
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
        if (self.markedContinuation()) |continuation| try batch.append(self.alloc, try continuedItem(arena.allocator(), continuation.extends(), continuation.crashes));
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
        if (builtin.is_test) if (test_before_turn_end_lock) |hook| hook();
        const result = commit: {
            self.mutex.lockUncancelable(io_mod.getIo());
            defer self.mutex.unlock(io_mod.getIo());
            break :commit self.commitTurnLocked(turn, language, 0);
        };
        return holdIfRefused(result);
    }

    pub fn commitTurnWithCaptures(self: *Session, turn: types.HistoryTurn, language: types.ConversationLanguage, capture: CaptureTurn) !void {
        const result = commit: {
            self.mutex.lockUncancelable(io_mod.getIo());
            defer self.mutex.unlock(io_mod.getIo());
            break :commit self.commitTurnWithCapturesLocked(turn, language, capture);
        };
        return holdIfRefused(result);
    }

    fn commitTurnWithCapturesLocked(self: *Session, turn: types.HistoryTurn, language: types.ConversationLanguage, capture: CaptureTurn) !void {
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
        self.commit_completes = end == .turn_completed;
        defer self.commit_completes = false;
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
        const number = if (self.open_extends) self.continuedFrom() orelse self.last_turn else self.last_turn;
        self.clearContinuation();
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
        if (running.calls.len > 0 and write_test_controls.toolCallsWriteFails()) return error.NoSpaceLeft;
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
    } || WriteError;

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

    pub fn watchCancel(self: *Session, flag: *const std.atomic.Value(bool)) void {
        self.cancel_intent.store(flag, .release);
        if (!self.watches_cancel) {
            self.watches_cancel = true;
            cancel_marker.hold();
        }
        if (!cancel_marker.start(markCancelledTurns)) {
            debug_trace.logf("session", "event=sessions_v2_cancel_marker_unavailable session={s} marks=at_close", .{self.id()});
        }
    }

    const MarkResult = enum { none, written, busy };

    fn markCancelled(self: *Session) MarkResult {
        const flag = self.cancel_intent.load(.acquire) orelse return .none;
        if (!flag.load(.seq_cst)) return .none;
        if (write_test_controls.cancelMarkDeferred() and !closing_marks.load(.seq_cst)) return .none;
        const io = io_mod.getIo();
        if (!self.mutex.tryLock()) return .busy;
        defer self.mutex.unlock(io);
        if (!self.cancelNeedsMarkLocked()) return .none;
        if (!self.host.write_lock.tryLock()) return .busy;
        defer self.host.write_lock.unlock(io);
        self.writeCancelMarkHeld();
        return .written;
    }

    fn cancelNeedsMarkLocked(self: *const Session) bool {
        if (!self.turn_open or self.turn_stale or self.turn_cancel_marked or self.turn_closing_marked) return false;
        const flag = self.cancel_intent.load(.acquire) orelse return false;
        return flag.load(.seq_cst);
    }

    fn cancelAskedLocked(self: *const Session) bool {
        return self.turn_cancel_marked or self.cancelNeedsMarkLocked();
    }

    fn markCancelledForClose(self: *Session) bool {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (!self.cancelAskedLocked()) return false;
        if (self.turn_cancel_marked) return true;
        self.host.write_lock.lockUncancelable(io);
        defer self.host.write_lock.unlock(io);
        self.writeCancelMarkHeld();
        return true;
    }

    fn writeCancelMarkHeld(self: *Session) void {
        self.turn_cancel_marked = true;
        _ = self.writeLocked(&.{.turn_cancelling}) catch |err| {
            debug_trace.logf("session", "event=sessions_v2_cancel_mark_failed session={s} err={s}", .{ self.id(), @errorName(err) });
            return;
        };
        debug_trace.logf("session", "event=sessions_v2_cancel_marked session={s} turn={d}", .{ self.id(), self.last_turn });
        write_test_controls.noteCancelMarkSynced();
    }

    fn markClosing(self: *Session) bool {
        const io = io_mod.getIo();
        if (!io_mod.lockWithin(&self.mutex, io_mod.close_wait_ms)) {
            debug_trace.logf("session", "event=sessions_v2_closing_skipped session={s} reason=session_busy", .{self.id()});
            return false;
        }
        defer self.mutex.unlock(io);
        if (!io_mod.lockWithin(&self.host.write_lock, io_mod.close_wait_ms)) {
            debug_trace.logf("session", "event=sessions_v2_closing_skipped session={s} reason=write_busy", .{self.id()});
            return false;
        }
        defer self.host.write_lock.unlock(io);
        self.closing = true;
        if (!self.turn_open or self.turn_stale or self.turn_closing_marked) return false;
        if (self.cancelAskedLocked()) {
            if (!self.turn_cancel_marked) self.writeCancelMarkHeld();
            return false;
        }
        _ = self.writeLocked(&.{.{ .item = .{ .type = closing_type, .data = "{}" } }}) catch |err| {
            debug_trace.logf("session", "event=sessions_v2_closing_failed session={s} err={s}", .{ self.id(), @errorName(err) });
            return false;
        };
        self.turn_closing_marked = true;
        return true;
    }

    pub fn setContinuesYielded(self: *Session, base: ?*const types.ExecutionMemory, crashes: u8) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        const execution = base orelse {
            self.giveUpContinuation();
            return;
        };
        self.clearContinuation();
        var from: ?u64 = null;
        const newest = if (self.turn_numbers.items.len > 0) self.turn_numbers.items[self.turn_numbers.items.len - 1] else null;
        if (newest) |number| {
            _ = self.turn_numbers.pop();
            from = number;
        } else {
            debug_trace.logf("session", "event=sessions_v2_continued_number_missing session={s}", .{self.id()});
        }
        self.continuation = .{ .marker_pending = true, .crashes = crashes, .from = from, .trim = self.trim };
        const identities = self.baseIdentities(withoutDisplayRecords(execution.*)) catch |err| {
            debug_trace.logf("session", "event=sessions_v2_continued_base_unavailable session={s} err={s} dropped=base", .{ self.id(), @errorName(err) });
            return;
        };
        self.continuation.?.base = identities;
    }

    pub fn endFailedContinuation(self: *Session) void {
        if (builtin.is_test) if (test_before_turn_end_lock) |hook| hook();
        const result = end: {
            self.mutex.lockUncancelable(io_mod.getIo());
            defer self.mutex.unlock(io_mod.getIo());
            break :end self.endFailedContinuationLocked();
        };
        _ = holdIfRefused(result) catch |err| {
            debug_trace.logf("session", "event=sessions_v2_failed_continuation_left_open session={s} err={s}", .{ self.id(), @errorName(err) });
        };
    }

    fn endFailedContinuationLocked(self: *Session) !void {
        var dropped: anyerror!void = {};
        const start = self.givenUpStart();
        if (self.turn_open and self.open_continued) {
            self.dropOpenTurnLocked("failed_continuation") catch |err| {
                if (err != error.TurnEndHeld) self.turn_stale = true;
                dropped = err;
            };
        }
        self.trim = if (start.keep_tool_steps != 0 or start.keep_steering != 0)
            .{ .turn = start.keep_from_turn, .tool_steps = start.keep_tool_steps, .steering = start.keep_steering }
        else
            .{};
        debug_trace.logf("session", "event=sessions_v2_given_up_start session={s} keep_from={?d} tool_steps={d} steering={d}", .{ self.id(), start.keep_from_turn, start.keep_tool_steps, start.keep_steering });
        self.giveUpContinuation();
        return dropped;
    }

    fn giveUpContinuation(self: *Session) void {
        const from = self.continuedFrom();
        self.clearContinuation();
        if (from) |number| self.turn_numbers.append(self.alloc, number) catch |err|
            debug_trace.logf("session", "event=sessions_v2_continued_number_lost session={s} err={s}", .{ self.id(), @errorName(err) });
    }

    fn clearContinuation(self: *Session) void {
        if (self.continuation) |*continuation| continuation.deinit(self.alloc);
        self.continuation = null;
    }

    fn continuedFrom(self: *const Session) ?u64 {
        const continuation = self.continuation orelse return null;
        return continuation.from;
    }

    fn markedContinuation(self: *Session) ?*Continuation {
        const continuation = if (self.continuation) |*value| value else return null;
        return if (continuation.marker_pending) continuation else null;
    }

    fn givenUpStart(self: *const Session) HistoryStart {
        const from = self.continuedFrom();
        const first: ?u64 = for (self.turn_numbers.items) |number| {
            if (number) |kept| break kept;
        } else from;
        const kept = first orelse return .{};
        const chain_first = from != null and kept == from.?;
        const trim = if (chain_first) self.continuation.?.trim else self.trim;
        if (trim.turn != kept) return .{ .keep_from_turn = kept };
        return .{ .keep_from_turn = kept, .keep_tool_steps = trim.tool_steps, .keep_steering = trim.steering };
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
        const resend = record.save.own_resend orelse return;
        try items.append(a, .{ .item = try self.itemAs(a, own_resend_type, try ownResendData(a, resend)) });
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
        var stale: StaleRecord = .{};
        var from: sm.From = .end;
        scan: while (true) {
            var page = try self.source().readTo(self.alloc, from, .backward, replay_page_lines);
            defer page.deinit();
            for (page.entries) |entry| {
                const body = entry.body orelse continue;
                if (stale.ended != null) {
                    if (try stale.read(self, page.arena.allocator(), body)) break :scan;
                    continue;
                }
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
                            .cancel, .failed => {
                                stale.ended = ended;
                                if (try stale.read(self, page.arena.allocator(), body)) break :scan;
                                continue;
                            },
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
        if (stale.ended) |ended| {
            if (stale.record) |record| debug_trace.logf("session", "event=sessions_v2_stale_record_ignored session={s} turn={d} end={t} clean={}", .{ self.id(), ended.turn, ended.reason, recovery_rules.closedCleanly(record) });
            return null;
        }
        if (!has_prompt) return null;
        found.yielded = yield_scan.yielded();
        const clean_close = if (found.record) |record| recovery_rules.closedCleanly(record) else false;
        const closed = stopped.?.reason == .closed or marked_closed or clean_close;
        const stop: recovery_rules.Stop = if (found.yielded) .yield else if (closed) .close else .crash;
        found.crashes = recovery_rules.crashesAfter(found.crashes, stop);
        return found;
    }

    const StaleRecord = struct {
        ended: ?sm.Body.Interrupted = null,
        record: ?[32]u8 = null,
        seen: bool = false,

        fn read(stale: *StaleRecord, session: *Session, a: Allocator, body: sm.Body) !bool {
            switch (body) {
                .turn_started => |started| return started.turn == stale.ended.?.turn,
                .item => |piece| if (!stale.seen and std.mem.eql(u8, piece.type, recovery_type)) {
                    stale.seen = true;
                    stale.record = parseRecoveryRecord(try session.source().pieceData(a, piece));
                },
                else => {},
            }
            return false;
        }
    };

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
        const io = io_mod.getIo();
        self.host.write_lock.lockUncancelable(io);
        defer self.host.write_lock.unlock(io);
        const admitted = try self.admit(tail);
        const reviews = try a.alloc(?[]u8, events.len);
        for (events, reviews) |event, *review| review.* = try encodeFileReview(a, event);
        const displays = try a.alloc(?[]u8, events.len);
        for (events, displays) |event, *display| display.* = try encodeToolDisplayOutput(a, event);
        var batch: std.ArrayList(sm.Event) = .empty;
        if (!self.turn_open) {
            try batch.append(a, .turn_started);
            if (self.markedContinuation()) |continuation| try batch.append(a, try continuedItem(a, continuation.extends(), continuation.crashes));
            try self.appendHeldStarts(a, &batch, opener);
            const needs_blob = for (encoded, reviews, displays) |bytes, review, display| {
                if (bytes.len > max_inline_piece_bytes) break true;
                if (review) |data| if (data.len > max_inline_piece_bytes) break true;
                if (display) |data| if (data.len > max_inline_piece_bytes) break true;
            } else false;
            if (needs_blob) {
                _ = try self.writeHeld(admitted, batch.items);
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
        _ = try self.writeHeld(admitted, batch.items);
        if (!self.turn_open) self.startedTurn(opener);
    }

    fn startedTurn(self: *Session, opener: u64) void {
        self.last_turn += 1;
        self.turn_open = true;
        self.turn_closing_marked = false;
        self.turn_cancel_marked = false;
        registerOpenTurn(self);
        if (self.cancelNeedsMarkLocked()) cancel_marker.wake();
        self.turn_token = opener;
        const marked = self.markedContinuation();
        self.open_extends = if (marked) |continuation| continuation.extends() else false;
        self.open_continued = marked != null;
        self.open_cut_copy = false;
        if (marked) |continuation| continuation.marker_pending = false;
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
        if (self.continuation) |*continuation| continuation.clearBase(self.alloc);
    }

    fn continuedSkip(self: *Session, events: []const Event) !usize {
        const continuation = self.continuation orelse return 0;
        const base = continuation.base.items;
        if (base.len == 0) return 0;
        if (events.len >= 1 + base.len and samePieces(events[1 .. 1 + base.len], base)) {
            debug_trace.logf("session", "event=sessions_v2_continued_extends session={s} base={d} written={d}", .{ self.id(), base.len, events.len - base.len });
            return base.len;
        }
        debug_trace.logf("session", "event=sessions_v2_continued_mismatch session={s} base={d} events={d} dropped=base_copy", .{ self.id(), base.len, events.len });
        if (self.turn_open) try self.supersedeOpenTurn("continued_mismatch");
        self.markContinuationAgain();
        return 0;
    }

    fn markContinuationAgain(self: *Session) void {
        const continuation = if (self.continuation) |*value| value else return;
        continuation.clearBase(self.alloc);
        continuation.marker_pending = true;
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
        unregisterOpenTurn(self);
        if (builtin.is_test) if (test_handle_closing) |hook| hook();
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
        if (builtin.is_test) if (test_before_turn_end_lock) |hook| hook();
        const result = drop: {
            self.mutex.lockUncancelable(io_mod.getIo());
            defer self.mutex.unlock(io_mod.getIo());
            break :drop self.dropOpenTurnLocked(reason);
        };
        return holdIfRefused(result);
    }

    fn dropOpenTurnLocked(self: *Session, reason: []const u8) !void {
        if (!self.turn_open) return;
        const token = self.turn_token;
        const dropped = self.droppedCaptureCounts(token);
        if (self.open_continued) self.given_up_start = self.givenUpStart();
        try self.supersedeOpenTurn(reason);
        if (token != 0) {
            self.logDroppedCaptures("dropped_turn", dropped);
            self.clearCapturesOf(token);
            if (self.capture_turn == token) self.capture_turn = 0;
            if (self.ended_turn == token) self.ended_turn = 0;
        }
        if (self.continuation) |*continuation| continuation.marker_pending = false;
    }

    fn supersedeOpenTurn(self: *Session, reason: []const u8) !void {
        debug_trace.logf("session", "event=sessions_v2_turn_superseded session={s} reason={s}", .{ self.id(), reason });
        const was_continued = self.open_continued;
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const data = if (self.given_up_start) |start| try jsonValue(arena.allocator(), start) else "{}";
        _ = try self.write(&.{
            .{ .item = .{ .type = superseded_type, .data = data } },
            .{ .turn_interrupted = .failed },
        });
        self.given_up_start = null;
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
        if (was_continued) self.markContinuationAgain();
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
        if (keep_from == null and active_prefix and self.turn_open and !self.turn_stale) {
            keep_from = if (self.open_extends) self.continuedFrom() orelse self.last_turn else self.last_turn;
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
        _ = self.write(&.{.{ .compacted = try jsonValue(arena.allocator(), data) }}) catch |err| {
            if (writeMayHaveLanded(err)) {
                debug_trace.logf("session", "event=sessions_v2_compaction_uncertain session={s} err={s}", .{ self.id(), @errorName(err) });
                return error.SessionPersistenceUncertain;
            }
            return err;
        };
        self.trim = if (trim.tool_steps != 0 or trim.steering != 0) trim else .{};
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

    fn givenUpStart(src: Source, sa: Allocator, line: sm.Cursor, turn: u64) !?HistoryStart {
        var current = turn;
        var closed_without_start = false;
        var next_turn: ?u64 = null;
        var from: sm.From = .{ .at = line };
        while (true) {
            var page = try src.read(sa, from, replay_page_lines);
            defer page.deinit();
            for (page.entries) |entry| {
                const body = entry.body orelse continue;
                switch (body) {
                    .item => |piece| {
                        if (next_turn) |opened| if (piece.turn == opened) {
                            if (!std.mem.eql(u8, piece.type, continued_type)) return null;
                            current = opened;
                            next_turn = null;
                            closed_without_start = false;
                            continue;
                        };
                        if (piece.turn != current or !std.mem.eql(u8, piece.type, superseded_type)) continue;
                        const data = try src.pieceData(sa, piece);
                        const start = json_decode.parseFromSliceLeaky(HistoryStart, sa, data, .{ .ignore_unknown_fields = true }) catch |err| {
                            debug_trace.logf("session", "event=sessions_v2_given_up_start_unreadable session={s} turn={d} err={s}", .{ src.id, current, @errorName(err) });
                            return null;
                        };
                        if (start.keep_from_turn != null) return start;
                        closed_without_start = true;
                    },
                    .turn_started => |opened| if (closed_without_start) {
                        if (next_turn != null) return null;
                        next_turn = opened.turn;
                    },
                    .turn_interrupted => |ended| if (ended.turn == current and !closed_without_start) return null,
                    .turn_committed => |ended| if (ended.turn == current) return null,
                    else => {},
                }
            }
            from = .{ .at = page.next orelse return null };
        }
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
        if (sm.Stop.now(stop)) {
            debug_trace.logf("convert", "action=KeptChildrenCancelled session={s}", .{stray.id});
            complete.* = false;
            break;
        }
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
        if (line_turn) |turn| if (try src.givenUpStart(sa, cursor, turn)) |start| {
            debug_trace.logf("session", "event=sessions_v2_given_up_start_read session={s} turn={d} keep_from={?d} tool_steps={d} steering={d}", .{ src.id, turn, start.keep_from_turn, start.keep_tool_steps, start.keep_steering });
            keep_from_turn = start.keep_from_turn;
            covered = .{ .tool_steps = start.keep_tool_steps, .steering = start.keep_steering };
            from = .{ .at = try src.findTurnStart(sa, cursor, start.keep_from_turn.?) };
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

fn releaseHeld(sink: ReplaySink, held: *?HeldTurn, waiting: *WaitingSummaries) !void {
    try sinkHeld(sink, held);
    try waiting.flush(sink);
}

const WaitingSummaries = struct {
    arena: std.heap.ArenaAllocator,
    items: std.ArrayList([]const u8) = .empty,

    fn init(alloc: Allocator) WaitingSummaries {
        return .{ .arena = std.heap.ArenaAllocator.init(alloc) };
    }

    fn deinit(self: *WaitingSummaries) void {
        self.arena.deinit();
    }

    fn waits(self: *const WaitingSummaries) bool {
        return self.items.items.len > 0;
    }

    fn add(self: *WaitingSummaries, data: []const u8) !void {
        const a = self.arena.allocator();
        try self.items.append(a, try a.dupe(u8, data));
    }

    fn flush(self: *WaitingSummaries, sink: ReplaySink) !void {
        for (self.items.items) |data| try sink.summary(data);
        self.items.clearRetainingCapacity();
    }
};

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

const StayingEnd = union(enum) {
    final,
    held: u64,
};

fn endStayingTurn(
    alloc: Allocator,
    sink: ReplaySink,
    held: *?HeldTurn,
    waiting: *WaitingSummaries,
    continues_held: *bool,
    turn: types.HistoryTurn,
    number: ?u64,
    kept: bool,
    end: StayingEnd,
) !void {
    if (!continues_held.*) sinkHeld(sink, held) catch |err| {
        types.freeHistoryTurn(alloc, turn);
        return err;
    };
    const joined = try joinHeld(alloc, held, continues_held, turn, number);
    waiting.flush(sink) catch |err| {
        types.freeHistoryTurn(alloc, joined.turn);
        return err;
    };
    switch (end) {
        .final => {
            countKept(sink, kept or joined.held_kept);
            try sink.turn(joined.turn, joined.number);
        },
        .held => |fallback| held.* = .{ .turn = joined.turn, .number = joined.number orelse fallback, .kept = kept or joined.held_kept },
    }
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
    var waiting = WaitingSummaries.init(alloc);
    defer waiting.deinit();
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
                    if (std.mem.eql(u8, piece.type, superseded_type)) {
                        superseded = true;
                        continue;
                    }
                    if (std.mem.eql(u8, piece.type, recovery_type)) continue;
                    if (std.mem.eql(u8, piece.type, closing_type)) continue;
                    if (std.mem.eql(u8, piece.type, own_resend_type)) {
                        if (try parseOwnResend(pa, try src.pieceData(pa, piece))) |resend| {
                            try builder.noteOwnResend(resend.try_number, resend.cause);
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
                            }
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
                            forgetKeptCopy(&kept_copy, &copy_prompt, &copy_arena);
                            try endStayingTurn(alloc, sink, &held, &waiting, &continues_held, finished, lastStarted(entry), !passed_skip or open_kept, .final);
                        },
                        .interrupted => |value| {
                            interrupted_item = true;
                            dropReplaced(alloc, &replaced);
                            const finished = try presentStoredResults(src, alloc, try builder.finishInterrupted(value));
                            forgetKeptCopy(&kept_copy, &copy_prompt, &copy_arena);
                            try endStayingTurn(alloc, sink, &held, &waiting, &continues_held, finished, lastStarted(entry), !passed_skip or open_kept, .final);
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
                    forgetKeptCopy(&kept_copy, &copy_prompt, &copy_arena);
                    const stopped = ended.reason == .closed or ended.reason == .crash;
                    if (stopped) shown.interrupted.yielded = yield_item;
                    try endStayingTurn(alloc, sink, &held, &waiting, &continues_held, shown, ended.turn, !passed_skip or open_kept, if (stopped) .{ .held = ended.turn } else .final);
                },
                .compacted => |line| {
                    if (waiting.waits() or held != null or replaced != null) {
                        try waiting.add(line.data);
                    } else try sink.summary(line.data);
                },
                .session_created, .turn_committed, .set, .child_spawned, .child_finished, .snapshot, .closed, .input_accepted, .input_delivered, .input_withdrawn, .turn_cancelling => {},
            }
        }
        if (page.damaged) {
            debug_trace.logf("session", "event=sessions_v2_replay_damaged session={s} dropped=lines_after_damage", .{src.id});
            if (sink.damaged) |flag| flag.* = true;
        }
        from = .{ .at = page.next orelse break };
    }
    abandonContinuation(alloc, src.id, "end_of_log", &builder, &continues_held);
    try releaseHeld(sink, &held, &waiting);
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
    if (err == error.SessionPersistenceUncertain) return true;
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

fn holdIfRefused(result: anytype) @TypeOf(result) {
    if (result) |_| {} else |err| {
        if (err == error.TurnEndHeld) close_latch.holdWhileClosing("turn_end");
    }
    return result;
}

fn endsTurnUnfinished(events: []const sm.Event) bool {
    for (events) |event| if (event == .turn_interrupted) return true;
    return false;
}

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

const OwnResendItem = struct {
    try_number: u32,
    cause: ?[]const u8 = null,
};

fn ownResendData(a: Allocator, resend: types.OwnResend) ![]u8 {
    const Wire = struct { @"try": u16, cause: ?[]const u8 = null };
    var out: std.Io.Writer.Allocating = .init(a);
    try std.json.Stringify.value(Wire{ .@"try" = resend.try_number, .cause = resend.recordCause() }, .{ .emit_null_optional_fields = false }, &out.writer);
    return out.toOwnedSlice();
}

fn parseOwnResend(arena: Allocator, data: []const u8) Allocator.Error!?OwnResendItem {
    const Wire = struct { @"try": u32, cause: ?std.json.Value = null };
    const parsed = json_decode.parseFromSliceLeaky(Wire, arena, data, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (parsed.@"try" <= 1) return null;
    var item: OwnResendItem = .{ .try_number = parsed.@"try" };
    if (parsed.cause) |cause| switch (cause) {
        .string => |text| if (types.validModelCallText(text)) {
            item.cause = text;
        },
        else => {},
    };
    return item;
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

const HistoryStart = struct {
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

pub const message_item_types = [_][]const u8{ "user", "assistant", "steering" };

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
    const parsed = json_decode.text_only.parseFromSliceLeaky(types.ModelCallRecord, arena, data, .{
        .allocate = .alloc_always,
        .ignore_unknown_fields = true,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    const record = types.withShowableRetryCauses(parsed);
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

fn importTurn(t: *TestHome, id: []const u8, events: []const sm.Event) !void {
    const imported = try t.store.manager.openImport(.{ .id = id, .workspace = "/w", .host = .ask, .created_ms = 1000 });
    _ = try imported.appendAt(events, 2000);
    try imported.publishImport();
    imported.release();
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

var test_read_to_count: if (builtin.is_test) std.atomic.Value(usize) else void = if (builtin.is_test) .init(0) else {};

var test_handle_closing: if (builtin.is_test) ?*const fn () void else void = if (builtin.is_test) null else {};
var test_registry_leave: if (builtin.is_test) ?*const fn () void else void = if (builtin.is_test) null else {};

var test_before_turn_end_lock: if (builtin.is_test) ?*const fn () void else void = if (builtin.is_test) null else {};

const EndOnThread = struct {
    session: *Session,
    end: End,
    result: anyerror!void = {},
    returned: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,

    const End = enum { cancel, failure, drop, failed_continuation };

    fn run(self: *EndOnThread) void {
        const user: types.UserTurn = .{ .text = @constCast("work") };
        const language = types.ConversationLanguage.default();
        self.result = switch (self.end) {
            .cancel => self.session.commitTurn(.{ .interrupted = .{ .user = user, .terminal_reason = .cancelled } }, language),
            .failure => self.session.commitTurn(.{ .interrupted = .{ .user = user, .terminal_reason = .failed } }, language),
            .drop => self.session.dropOpenTurn("dropped_failure"),
            .failed_continuation => continuation: {
                self.session.endFailedContinuation();
                break :continuation {};
            },
        };
        self.returned.store(true, .seq_cst);
    }

    fn start(self: *EndOnThread) !bool {
        const held_before = close_latch.heldForTest();
        self.thread = try std.Thread.spawn(.{}, run, .{self});
        while (close_latch.heldForTest() == held_before and !self.returned.load(.seq_cst)) {
            std.Thread.yield() catch {};
        }
        return !self.returned.load(.seq_cst);
    }

    fn finish(self: *EndOnThread) void {
        close_latch.resetForTest();
        if (self.thread) |thread| thread.join();
        self.thread = null;
    }
};
