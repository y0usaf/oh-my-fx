const std = @import("std");
const builtin = @import("builtin");
const model_provider = @import("../config/model_provider.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const host_target = @import("../hosts/target.zig");
const runtime_profile = @import("../hosts/runtime_profile.zig");
const image_attachments = @import("../images/image_attachments.zig");
const io_mod = @import("../shared/io.zig");
const list_window = @import("../shared/list_window.zig");
const session_catalog = @import("session_catalog.zig");
const session_codec = @import("session_codec.zig");
const js_host_session_store = @import("js_host_session_store.zig");
const session_title_generation = @import("session_title_generation.zig");
const session_open_test_controls = @import("session_open_test_controls.zig");
const session_adapter = @import("session_adapter.zig");
const tool_call_identities = @import("../mcp/tool_call_identities.zig");
const turn_capture = @import("../workspace/turn_capture.zig");
const session_store = @import("session_store.zig");
const session_catalog_cache = @import("session_catalog_cache.zig");
const session_summary_codec = @import("session_summary_codec.zig");
const subagent_tool_host = @import("../subagent/tool_host.zig");
const subagent_child_state = @import("../subagent/child_state.zig");
const text_utils = @import("../shared/text_utils.zig");
const types = @import("../shared/types.zig");

const Allocator = std.mem.Allocator;

pub const BackgroundSessionPolicy = enum {
    carry_forward,
    stop_forget,
};

pub const WrittenSaveFailure = struct {
    entry_id: u32,
    failure: anyerror,
};

pub const LiveSessionWait = union(enum) {
    worker: u64,
    geometry: u64,
};

const PickerContinuation = struct {
    updated_at_ms: i64,
    id: []u8,

    pub fn deinit(self: *PickerContinuation, alloc: Allocator) void {
        alloc.free(self.id);
        self.* = undefined;
    }

    pub fn view(self: PickerContinuation) session_store.ResumableSessionContinuation {
        return .{ .updated_at_ms = self.updated_at_ms, .id = self.id };
    }
};

pub const SessionPickerScope = session_catalog.Scope;

pub const ResumeHandoffIntent = enum {
    none,
    requested,
    upgrade_requested,
};

pub const SessionPicker = struct {
    active: bool = false,
    load_state: session_catalog.LoadState = .loading,
    generation: u64 = 0,
    has_more: bool = false,
    loading_more: bool = false,
    summaries: std.ArrayList(session_store.SessionSummary) = .empty,
    continuation: ?PickerContinuation = null,
    selected: usize = 0,
    window_start: usize = 0,
    scope: SessionPickerScope = .current_workspace,
    query_buf: [256]u8 = undefined,
    query_len: usize = 0,
    selection_failure: ?session_catalog.ResumeFailure = null,

    pub fn deinit(self: *SessionPicker, alloc: Allocator) void {
        for (self.summaries.items) |*summary| summary.deinit(alloc);
        self.summaries.deinit(alloc);
        if (self.continuation) |*continuation| continuation.deinit(alloc);
        self.* = .{};
    }

    pub fn appendSummary(
        self: *SessionPicker,
        alloc: Allocator,
        source: *const session_store.SessionSummary,
    ) !void {
        if (!source.hasResumableContent()) return;

        var summary = try session_summary_codec.cloneSessionSummary(alloc, source.*);
        errdefer summary.deinit(alloc);
        try self.summaries.append(alloc, summary);
    }

    pub fn selectedId(self: *const SessionPicker) ?[]const u8 {
        if (!self.active or self.load_state != .ready) return null;
        if (self.selected >= self.filteredItemCount()) return null;
        const summary = session_catalog.summaryAt(self.summaries.items, self.query(), self.selected) orelse return null;
        return summary.id;
    }

    pub fn isLoading(self: *const SessionPicker) bool {
        return self.active and self.load_state == .loading;
    }

    pub fn query(self: *const SessionPicker) []const u8 {
        return self.query_buf[0..self.query_len];
    }

    pub fn setQuery(self: *SessionPicker, query_text: []const u8) void {
        const len = @min(query_text.len, self.query_buf.len);
        if (len > 0) @memmove(self.query_buf[0..len], query_text[0..len]);
        self.query_len = len;
        self.selected = 0;
        self.window_start = 0;
        self.selection_failure = null;
    }

    pub fn filteredItemCount(self: *const SessionPicker) usize {
        return session_catalog.filteredCount(self.summaries.items, self.query());
    }

    pub fn navigationItemCount(self: *const SessionPicker) usize {
        return self.filteredItemCount() + @intFromBool(self.has_more);
    }

    pub fn isLoadMoreSelected(self: *const SessionPicker) bool {
        return self.active and self.load_state == .ready and self.has_more and
            self.selected == self.filteredItemCount();
    }

    pub fn moveVisibleItems(self: *SessionPicker, delta: i32, visible_items: u16) bool {
        if (!self.active or self.load_state != .ready) return false;
        self.selection_failure = null;
        const count = self.navigationItemCount();
        if (count == 0) return true;
        self.syncWindowStart(visible_items);
        const current: i32 = @intCast(self.selected % count);
        var next = current + delta;
        if (next < 0) next = 0;
        if (next >= @as(i32, @intCast(count))) next = @as(i32, @intCast(count)) - 1;
        self.selected = @intCast(next);
        self.syncWindowStart(visible_items);
        return true;
    }

    pub fn syncWindowStart(self: *SessionPicker, visible_items: u16) void {
        const session_count = self.filteredItemCount();
        const action_items: u16 = @intFromBool(self.has_more and visible_items > 0);
        const visible_sessions = visible_items -| action_items;
        if (session_count == 0 or visible_sessions == 0) {
            self.window_start = 0;
            return;
        }
        if (self.selected >= session_count) {
            self.window_start = session_count -| visible_sessions;
            return;
        }
        self.window_start = list_window.updateEdgeStart(
            self.window_start,
            session_count,
            self.selected,
            visible_sessions,
        );
    }

    fn appendPage(
        self: *SessionPicker,
        alloc: Allocator,
        summaries: []const session_store.SessionSummary,
    ) !void {
        const summary_len = self.summaries.items.len;
        errdefer {
            while (self.summaries.items.len > summary_len) {
                if (self.summaries.pop()) |summary_value| {
                    var summary = summary_value;
                    summary.deinit(alloc);
                }
            }
        }
        for (summaries) |*summary| try self.appendSummary(alloc, summary);
    }
};

pub const ForkMenu = struct {
    points: []const session_adapter.Session.ForkPoint = &.{},
    selected: usize = 0,
    window_start: usize = std.math.maxInt(usize),
    question: ?[]session_adapter.Child = null,

    pub fn active(self: *const ForkMenu) bool {
        return self.points.len > 0;
    }

    pub fn asking(self: *const ForkMenu) bool {
        return self.question != null;
    }

    pub fn move(self: *ForkMenu, delta: i32) void {
        if (self.points.len == 0 or self.asking()) return;
        const next = @as(i64, @intCast(self.selected)) + delta;
        self.selected = @intCast(std.math.clamp(next, 0, @as(i64, @intCast(self.points.len - 1))));
    }

    pub fn close(self: *ForkMenu, alloc: Allocator) void {
        session_adapter.Session.freeForkPoints(alloc, self.points);
        if (self.question) |children| session_adapter.freeChildren(alloc, children);
        self.* = .{};
    }
};

pub const SessionPickerCatalogCache = struct {
    ready: bool = false,
    complete: bool = true,
    loaded_at_ns: i128 = 0,
    active_id: ?[]u8 = null,
    catalog: session_catalog_cache.ActionableSessionCatalog = .{},

    pub fn deinit(self: *SessionPickerCatalogCache) void {
        const alloc = std.heap.c_allocator;
        if (self.active_id) |id| alloc.free(id);
        self.catalog.deinit(alloc);
        self.* = .{};
    }

    pub fn matches(
        self: *const SessionPickerCatalogCache,
        active_id: ?[]const u8,
    ) bool {
        return self.ready and optionalStringEql(self.active_id, active_id);
    }

    pub fn isFresh(self: *const SessionPickerCatalogCache) bool {
        const now_ns = io_mod.nanoTimestamp();
        return self.ready and self.complete and now_ns >= self.loaded_at_ns and
            now_ns - self.loaded_at_ns <= 5 * std.time.ns_per_s;
    }

    pub fn install(
        self: *SessionPickerCatalogCache,
        source: *session_catalog_cache.ActionableSessionCatalog,
        active_id: ?[]const u8,
    ) !void {
        return self.installAt(source, active_id, io_mod.nanoTimestamp());
    }

    pub fn installFirstPart(
        self: *SessionPickerCatalogCache,
        source: *session_catalog_cache.ActionableSessionCatalog,
        active_id: ?[]const u8,
    ) !void {
        try self.installAt(source, active_id, io_mod.nanoTimestamp());
        self.complete = false;
    }

    fn installAt(
        self: *SessionPickerCatalogCache,
        source: *session_catalog_cache.ActionableSessionCatalog,
        active_id: ?[]const u8,
        loaded_at_ns: i128,
    ) !void {
        const alloc = std.heap.c_allocator;
        const owned_active_id = if (active_id) |id| try alloc.dupe(u8, id) else null;
        errdefer if (owned_active_id) |id| alloc.free(id);
        self.deinit();
        self.* = .{
            .ready = true,
            .loaded_at_ns = loaded_at_ns,
            .active_id = owned_active_id,
            .catalog = source.*,
        };
        source.* = .{};
    }
};

pub fn optionalStringEql(a: ?[]const u8, b: ?[]const u8) bool {
    if (a == null or b == null) return a == null and b == null;
    return std.mem.eql(u8, a.?, b.?);
}

fn replaceSessionPickerPage(
    picker: *SessionPicker,
    alloc: Allocator,
    source: *const session_store.ResumableSessionPage,
) !void {
    var replacement: std.ArrayList(session_store.SessionSummary) = .empty;
    errdefer {
        for (replacement.items) |*summary| summary.deinit(alloc);
        replacement.deinit(alloc);
    }
    for (source.summaries.items) |*summary| {
        if (!summary.hasResumableContent()) continue;
        var copied = try session_summary_codec.cloneSessionSummary(alloc, summary.*);
        replacement.append(alloc, copied) catch |err| {
            copied.deinit(alloc);
            return err;
        };
    }
    for (picker.summaries.items) |*summary| summary.deinit(alloc);
    picker.summaries.deinit(alloc);
    picker.summaries = replacement;
}

pub fn applySessionPickerCatalogPage(
    picker: *SessionPicker,
    alloc: Allocator,
    cache: *const SessionPickerCatalogCache,
    workspace_root: []const u8,
    continuation: ?session_store.ResumableSessionContinuation,
    limit: usize,
    append: bool,
) !void {
    const workspace = if (picker.scope == .current_workspace) workspace_root else null;
    const query = picker.query();
    var selected_index: ?usize = null;
    var page_limit = limit;
    if (!append) {
        page_limit = @max(page_limit, picker.summaries.items.len);
        if (picker.selectedId()) |selected_id| {
            var index: usize = 0;
            const listed = session_catalog.pickerFilter(cache.catalog.summaries.items, workspace, query, .resumable);
            for (cache.catalog.summaries.items, 0..) |summary, position| {
                if (!listed.keeps(position)) continue;
                if (std.mem.eql(u8, summary.id, selected_id)) {
                    selected_index = index;
                    page_limit = @max(page_limit, index + 1);
                    break;
                }
                index += 1;
            }
        }
    }
    var page = try session_catalog.resumablePage(
        alloc,
        cache.catalog.summaries.items,
        workspace,
        query,
        continuation,
        page_limit,
    );
    defer page.deinit(alloc);
    var next: ?PickerContinuation = if (page.has_more and page.summaries.items.len > 0) blk: {
        const last = page.summaries.items[page.summaries.items.len - 1];
        break :blk .{
            .updated_at_ms = last.updated_at_ms,
            .id = try alloc.dupe(u8, last.id),
        };
    } else null;
    defer if (next) |*value| value.deinit(alloc);
    const previous_filtered_count = picker.filteredItemCount();
    const selected_load_more = append and
        picker.selected == previous_filtered_count;
    if (append) {
        try picker.appendPage(alloc, page.summaries.items);
    } else {
        try replaceSessionPickerPage(picker, alloc, &page);
    }
    if (picker.continuation) |*prior| prior.deinit(alloc);
    picker.continuation = next;
    next = null;
    picker.has_more = page.has_more;
    picker.loading_more = false;
    picker.load_state = .ready;
    if (!append) {
        if (selected_index) |index| picker.selected = index;
        picker.selected = @min(picker.selected, picker.filteredItemCount() -| 1);
        picker.window_start = @min(picker.window_start, picker.selected);
    } else if (selected_load_more) {
        picker.selected = selectionAfterLoadedPage(
            previous_filtered_count,
            picker.filteredItemCount(),
            picker.has_more,
        );
    }
}

pub fn selectionAfterLoadedPage(
    previous_filtered_count: usize,
    filtered_count: usize,
    has_more: bool,
) usize {
    if (filtered_count > previous_filtered_count) return previous_filtered_count;
    if (has_more) return filtered_count;
    return filtered_count -| 1;
}

pub const SessionPickerLoad = struct {
    pub const PageRequest = struct {
        generation: u64,
        active_id: ?[]u8 = null,

        pub fn init(
            generation: u64,
            active_id: ?[]const u8,
        ) !PageRequest {
            const alloc = std.heap.c_allocator;
            var request: PageRequest = .{ .generation = generation };
            errdefer request.deinit();
            if (active_id) |id| request.active_id = try alloc.dupe(u8, id);
            return request;
        }

        pub fn deinit(self: *PageRequest) void {
            if (self.active_id) |id| std.heap.c_allocator.free(id);
            self.* = undefined;
        }
    };

    pub const Source = struct { store: *session_adapter.Store, workspace_root: []const u8 };

    pub const Task = struct {
        thread: ?std.Thread = null,
        done: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        cancel_requested: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        abandoned: bool = false,
        request: PageRequest,
        catalog: ?session_catalog_cache.ActionableSessionCatalog = null,
        first_part: ?session_catalog_cache.ActionableSessionCatalog = null,
        first_part_ready: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        first_part_taken: bool = false,
        store: *session_adapter.Store,
        failure: ?anyerror = null,

        fn requestStop(self: *Task) void {
            if (!self.done.load(.acquire) and
                !self.cancel_requested.swap(true, .acq_rel))
            {
                debug_trace.logf(
                    "core",
                    "session picker load cancellation requested generation={d}",
                    .{self.request.generation},
                );
            }
        }

        pub fn deinit(self: *Task) void {
            self.requestStop();
            if (self.thread) |thread| thread.join();
            if (self.catalog) |*catalog| catalog.deinit(std.heap.c_allocator);
            if (self.first_part) |*part| part.deinit(std.heap.c_allocator);
            self.request.deinit();
            std.heap.c_allocator.destroy(self);
        }
    };

    task: ?*Task = null,
    pending: ?PageRequest = null,
    next_generation: u64 = 1,

    pub fn deinit(self: *SessionPickerLoad) void {
        self.requestStop();
        if (self.task) |task| task.deinit();
        self.* = .{};
    }

    pub fn requestStop(self: *SessionPickerLoad) void {
        if (self.task) |task| task.requestStop();
        if (self.pending) |*pending| {
            debug_trace.logf(
                "core",
                "session picker request dropped reason=shutdown generation={d}",
                .{pending.generation},
            );
            pending.deinit();
            self.pending = null;
        }
    }

    pub fn allocateGeneration(self: *SessionPickerLoad) u64 {
        const generation = self.next_generation;
        self.next_generation +%= 1;
        if (self.next_generation == 0) self.next_generation = 1;
        return generation;
    }

    pub fn schedule(
        self: *SessionPickerLoad,
        source: Source,
        request: PageRequest,
    ) !void {
        if (self.task != null) {
            self.replacePending(request);
            return;
        }
        try self.start(source, request);
    }

    fn replacePending(self: *SessionPickerLoad, request: PageRequest) void {
        if (self.pending) |*pending| {
            debug_trace.logf(
                "core",
                "session picker request dropped reason=superseded generation={d}",
                .{pending.generation},
            );
            pending.deinit();
        }
        self.pending = request;
    }

    pub fn cancelGeneration(self: *SessionPickerLoad, generation: u64) void {
        if (self.task) |task| {
            if (task.request.generation == generation) {
                task.abandoned = true;
                task.requestStop();
                debug_trace.logf(
                    "core",
                    "session picker request abandoned reason=cancelled generation={d}",
                    .{generation},
                );
            }
        }
        if (self.pending) |pending| {
            if (pending.generation == generation) {
                debug_trace.logf(
                    "core",
                    "session picker request dropped reason=cancelled generation={d}",
                    .{generation},
                );
                var owned = self.pending.?;
                self.pending = null;
                owned.deinit();
            }
        }
    }

    pub fn pendingGeneration(self: *const SessionPickerLoad) ?u64 {
        return if (self.pending) |request| request.generation else null;
    }

    pub fn matchingInitialGeneration(
        self: *const SessionPickerLoad,
        active_id: ?[]const u8,
    ) ?u64 {
        if (self.task) |task| {
            if (!task.abandoned and
                optionalStringEql(task.request.active_id, active_id))
            {
                return task.request.generation;
            }
        }
        if (self.pending) |request| {
            if (optionalStringEql(request.active_id, active_id)) {
                return request.generation;
            }
        }
        return null;
    }

    pub fn startPending(self: *SessionPickerLoad, source: Source) !?u64 {
        const request = self.pending orelse return null;
        self.pending = null;
        const generation = request.generation;
        try self.start(source, request);
        return generation;
    }

    pub fn start(
        self: *SessionPickerLoad,
        source: Source,
        request: PageRequest,
    ) !void {
        std.debug.assert(self.task == null);

        const alloc = std.heap.c_allocator;
        var owned_request = request;
        const task = alloc.create(Task) catch |err| {
            owned_request.deinit();
            return err;
        };
        task.* = .{ .request = owned_request, .store = source.store };
        task.thread = std.Thread.spawn(.{}, threadMain, .{task}) catch |err| {
            task.request.deinit();
            alloc.destroy(task);
            return err;
        };
        self.task = task;
    }

    pub fn takeFirstPart(self: *SessionPickerLoad) ?*Task {
        const task = self.task orelse return null;
        if (task.first_part_taken or !task.first_part_ready.load(.acquire)) return null;
        task.first_part_taken = true;
        return task;
    }

    pub fn takeCompleted(self: *SessionPickerLoad) ?*Task {
        const task = self.task orelse return null;
        if (!task.done.load(.acquire)) return null;
        self.task = null;
        return task;
    }

    fn threadMain(task: *Task) void {
        defer task.done.store(true, .release);
        const started = io_mod.nanoTimestamp();
        const FirstPart = struct {
            task: *Task,

            pub fn v2Listed(first: @This(), listed: []const session_store.SessionSummary) void {
                const alloc = std.heap.c_allocator;
                var part: session_catalog_cache.ActionableSessionCatalog = .{};
                part.summaries.ensureTotalCapacity(alloc, listed.len) catch |err| {
                    debug_trace.logf("core", "session picker first part dropped err={s}", .{@errorName(err)});
                    return;
                };
                for (listed) |summary| {
                    part.summaries.appendAssumeCapacity(session_summary_codec.cloneSessionSummary(alloc, summary) catch |err| {
                        debug_trace.logf("core", "session picker first part dropped err={s}", .{@errorName(err)});
                        part.deinit(alloc);
                        return;
                    });
                }
                first.task.first_part = part;
                first.task.first_part_ready.store(true, .release);
                debug_trace.logf("core", "session picker first part listed sessions={d}", .{listed.len});
            }
        };
        const summaries = session_adapter.listSummariesWith(
            task.store,
            std.heap.c_allocator,
            task.request.active_id,
            &task.cancel_requested,
            FirstPart{ .task = task },
        ) catch |err| {
            debug_trace.logf("core", "session picker catalog stopped err={s}", .{@errorName(err)});
            task.failure = err;
            return;
        };
        task.catalog = .{ .summaries = summaries };
        debug_trace.logf("core", "session picker catalog loaded sessions={d} elapsed_us={d}", .{ summaries.items.len, @divTrunc(io_mod.nanoTimestamp() - started, std.time.ns_per_us) });
    }
};

pub const SessionPickerOpen = struct {
    pub const Stage = enum { read, replay, finalize };

    pub const Request = struct {
        session_id: []u8,
        workspace_root: []u8,

        pub fn init(session_id: []const u8, workspace_root: []const u8) !Request {
            const id = try Task.alloc.dupe(u8, session_id);
            errdefer Task.alloc.free(id);
            return .{ .session_id = id, .workspace_root = try Task.alloc.dupe(u8, workspace_root) };
        }

        pub fn deinit(self: *Request) void {
            Task.alloc.free(self.session_id);
            Task.alloc.free(self.workspace_root);
            self.* = undefined;
        }
    };

    pub const Replay = struct {
        state: *anyopaque,
        finalize_fn: *const fn (*anyopaque) anyerror!void,
        deinit_fn: *const fn (*anyopaque) void,
    };

    pub const Task = struct {
        future: ?std.Io.Future(void) = null,
        done: std.atomic.Value(bool) = .init(false),
        cancel_requested: std.atomic.Value(bool) = .init(false),
        abandoned: bool = false,
        stage: Stage = .read,
        request: Request,
        store: *session_adapter.Store,
        session: ?*session_adapter.Session = null,
        resumed: ?session_adapter.Resumed = null,
        cycle: std.ArrayList(types.HistoryTurn) = .empty,
        holds_previous_cycle: bool = false,
        ran_only_here: bool = false,
        replay: ?Replay = null,
        notices: std.ArrayList([]u8) = .empty,
        failure: ?anyerror = null,
        started_ns: i128,
        read_ns: i128 = 0,
        finalize_ns: i128 = 0,

        const alloc = std.heap.c_allocator;

        fn cancelled(self: *const Task) bool {
            return self.cancel_requested.load(.acquire);
        }

        fn run(self: *Task) void {
            defer self.done.store(true, .release);
            switch (self.stage) {
                .read => {
                    const started = io_mod.nanoTimestamp();
                    defer self.read_ns = io_mod.nanoTimestamp() - started;
                    self.read() catch |err| {
                        self.failure = err;
                    };
                },
                .finalize => {
                    session_open_test_controls.holdFinalize();
                    const started = io_mod.nanoTimestamp();
                    defer self.finalize_ns = io_mod.nanoTimestamp() - started;
                    const replay = self.replay orelse {
                        self.failure = error.SessionPersistenceUnavailable;
                        return;
                    };
                    replay.finalize_fn(replay.state) catch |err| {
                        self.failure = err;
                    };
                },
                .replay => unreachable,
            }
        }

        fn read(self: *Task) !void {
            if (self.cancelled()) return error.Cancelled;
            const id = self.request.session_id;
            const workspace = self.request.workspace_root;
            const notice: session_adapter.Store.Notice = .{ .context = self, .emit = keepNotice };
            self.session = try session_adapter.Session.resumeSessionOffThread(alloc, self.store, .{ .id = id }, workspace, .app, notice);
            const session = self.session.?;
            self.resumed = try session.durableState(alloc, workspace);
            self.ran_only_here = try session.ranOnlyIn(workspace);
            session_open_test_controls.holdOpen(&self.cancel_requested);
            if (self.cancelled()) return error.Cancelled;
            const Visitor = struct {
                task: *Task,

                pub fn append(visitor: *@This(), turn: types.HistoryTurn) !void {
                    if (visitor.task.cancelled()) return error.Cancelled;
                    try visitor.task.cycle.ensureUnusedCapacity(alloc, 1);
                    visitor.task.cycle.appendAssumeCapacity(try types.dupeHistoryTurn(alloc, turn));
                }
            };
            var visitor = Visitor{ .task = self };
            self.holds_previous_cycle = try session.visitHistorySinceCompaction(alloc, &visitor);
        }

        fn keepNotice(context: ?*anyopaque, text: []const u8) void {
            const self: *Task = @ptrCast(@alignCast(context.?));
            if (std.mem.eql(u8, text, session_adapter.slow_conversion_text)) return;
            const owned = text_utils.dupeTerminalSafeText(alloc, text) catch {
                debug_trace.logf("session", "event=picker_open_notice_dropped reason=out_of_memory bytes={d}", .{text.len});
                return;
            };
            self.notices.append(alloc, owned) catch {
                alloc.free(owned);
                debug_trace.logf("session", "event=picker_open_notice_dropped reason=out_of_memory bytes={d}", .{text.len});
            };
        }

        pub fn showNotices(self: *Task, notice: session_adapter.Store.Notice) void {
            for (self.notices.items) |text| notice.emit(notice.context, text);
            self.clearNotices();
        }

        pub fn clearNotices(self: *Task) void {
            for (self.notices.items) |text| alloc.free(text);
            self.notices.clearAndFree(alloc);
        }

        pub fn takeSession(self: *Task) *session_adapter.Session {
            const session = self.session.?;
            self.session = null;
            return session;
        }

        pub fn destroy(self: *Task) void {
            std.debug.assert(self.future == null);
            if (self.notices.items.len > 0) {
                debug_trace.logf("session", "event=picker_open_notices_dropped reason=not_installed count={d} session={s}", .{ self.notices.items.len, self.request.session_id });
            }
            for (self.notices.items) |text| alloc.free(text);
            self.notices.deinit(alloc);
            if (self.replay) |replay| replay.deinit_fn(replay.state);
            for (self.cycle.items) |turn| types.freeHistoryTurn(alloc, turn);
            self.cycle.deinit(alloc);
            if (self.resumed) |*resumed| resumed.deinit(alloc);
            if (self.session) |session| session.close();
            self.request.deinit();
            alloc.destroy(self);
        }

        fn await(self: *Task) void {
            if (self.future) |*future| future.await(io_mod.getIo());
            self.future = null;
        }

        fn launch(self: *Task) !void {
            self.done.store(false, .release);
            if (comptime builtin.single_threaded or host_target.is_wasm) {
                self.run();
                return;
            }
            self.future = io_mod.getIo().concurrent(run, .{self}) catch |err| {
                self.failure = err;
                self.done.store(true, .release);
                return err;
            };
        }
    };

    const EnterPlan = enum { start, queue, ignore };

    pub const DonePlan = enum { drop, fail, replay, install };

    task: ?*Task = null,
    pending: ?Request = null,

    fn planEnter(task_running: bool, task_abandoned: bool, pending: bool) EnterPlan {
        if (pending) return .ignore;
        if (!task_running) return .start;
        return if (task_abandoned) .queue else .ignore;
    }

    pub fn planDone(abandoned: bool, stage: Stage, failure: ?anyerror) DonePlan {
        if (abandoned) return .drop;
        if (failure != null) return .fail;
        return switch (stage) {
            .read => .replay,
            .finalize => .install,
            .replay => unreachable,
        };
    }

    pub fn openingId(self: *const SessionPickerOpen) ?[]const u8 {
        if (self.pending) |request| return request.session_id;
        const task = self.task orelse return null;
        return if (task.abandoned) null else task.request.session_id;
    }

    pub fn busy(self: *const SessionPickerOpen) bool {
        return self.task != null or self.pending != null;
    }

    pub fn holdsTheme(self: *const SessionPickerOpen) bool {
        const task = self.task orelse return false;
        if (task.abandoned) return task.stage == .finalize and !task.done.load(.acquire);
        return task.stage != .read;
    }

    pub fn enter(self: *SessionPickerOpen, store: *session_adapter.Store, request: Request) !bool {
        var owned = request;
        const plan = planEnter(self.task != null, if (self.task) |task| task.abandoned else false, self.pending != null);
        switch (plan) {
            .ignore => {
                debug_trace.logf("session", "event=picker_open_ignored reason=open_in_flight session={s}", .{owned.session_id});
                owned.deinit();
                return false;
            },
            .queue => {
                self.pending = owned;
                return true;
            },
            .start => {
                try self.startRead(store, owned);
                return true;
            },
        }
    }

    fn startRead(self: *SessionPickerOpen, store: *session_adapter.Store, request: Request) !void {
        std.debug.assert(self.task == null);
        var owned = request;
        const task = Task.alloc.create(Task) catch |err| {
            owned.deinit();
            return err;
        };
        task.* = .{ .request = owned, .store = store, .started_ns = io_mod.nanoTimestamp() };
        self.task = task;
        try task.launch();
    }

    pub fn beginReplay(self: *SessionPickerOpen) *Task {
        const task = self.task.?;
        std.debug.assert(task.stage == .read and task.done.load(.acquire));
        task.stage = .replay;
        return task;
    }

    pub fn startFinalize(self: *SessionPickerOpen) !void {
        const task = self.task.?;
        std.debug.assert(task.stage == .replay and task.replay != null);
        task.stage = .finalize;
        try task.launch();
    }

    pub fn completed(self: *SessionPickerOpen) ?*Task {
        const task = self.task orelse return null;
        if (task.stage == .replay) return null;
        if (!task.done.load(.acquire)) return null;
        task.await();
        return task;
    }

    pub fn detach(self: *SessionPickerOpen) *Task {
        const task = self.task.?;
        std.debug.assert(task.future == null and self.pending == null);
        self.task = null;
        return task;
    }

    pub fn replayDue(self: *const SessionPickerOpen) bool {
        const task = self.task orelse return false;
        return task.stage == .replay;
    }

    pub fn replaying(self: *SessionPickerOpen) ?*Task {
        const task = self.task orelse return null;
        return if (task.stage == .replay) task else null;
    }

    pub fn finish(self: *SessionPickerOpen) !void {
        const task = self.task orelse return;
        const store = task.store;
        self.task = null;
        task.destroy();
        const request = self.pending orelse return;
        self.pending = null;
        try self.startRead(store, request);
    }

    pub fn cancel(self: *SessionPickerOpen, reason: []const u8) void {
        if (self.pending) |*request| {
            debug_trace.logf("session", "event=picker_open_cancelled reason={s} stage=queued session={s}", .{ reason, request.session_id });
            request.deinit();
            self.pending = null;
            return;
        }
        const task = self.task orelse return;
        if (task.abandoned) return;
        task.abandoned = true;
        task.cancel_requested.store(true, .release);
        debug_trace.logf("session", "event=picker_open_cancelled reason={s} stage={s} session={s}", .{ reason, @tagName(task.stage), task.request.session_id });
        if (task.stage == .replay or task.done.load(.acquire)) {
            task.await();
            self.task = null;
            task.destroy();
        }
    }

    pub fn deinit(self: *SessionPickerOpen) void {
        self.cancel("shutdown");
        if (self.task) |task| {
            task.await();
            task.destroy();
        }
        self.* = .{};
    }
};

pub const TitleGenerationLoad = struct {
    task: ?*session_title_generation.Task = null,
    last: LastResult = .{},
    started_session_buf: [LastResult.max_session_bytes]u8 = undefined,
    started_session_len: u8 = 0,

    const LastResult = struct {
        status: Status = .none,
        reason: ?session_title_generation.FailureReason = null,
        detail: []const u8 = "",
        elapsed_ms: i64 = -1,
        model_buf: [max_model_bytes]u8 = undefined,
        model_len: u8 = 0,
        session_buf: [max_session_bytes]u8 = undefined,
        session_len: u8 = 0,

        const max_model_bytes = 128;
        const max_session_bytes = 64;

        pub fn model(self: *const LastResult) []const u8 {
            return self.model_buf[0..self.model_len];
        }

        pub fn sessionId(self: *const LastResult) []const u8 {
            return self.session_buf[0..self.session_len];
        }

        fn copyIds(self: *LastResult, session_id: []const u8, title_model: []const u8) void {
            const model_len: u8 = @intCast(@min(title_model.len, max_model_bytes));
            @memcpy(self.model_buf[0..model_len], title_model[0..model_len]);
            self.model_len = model_len;
            const session_len: u8 = @intCast(@min(session_id.len, max_session_bytes));
            @memcpy(self.session_buf[0..session_len], session_id[0..session_len]);
            self.session_len = session_len;
        }
    };

    pub const Status = enum { none, installed, dropped, failed };

    pub fn deinit(self: *TitleGenerationLoad) void {
        if (self.task) |task| {
            debug_trace.logf("session", "event=title_generation_dropped reason=deinit", .{});
            task.destroy();
        }
        self.* = .{};
    }

    pub fn requestStop(self: *TitleGenerationLoad) void {
        if (self.task) |task| task.cancel();
    }

    pub fn start(self: *TitleGenerationLoad, task: *session_title_generation.Task) void {
        if (self.task) |old| {
            debug_trace.logf("session", "event=title_generation_dropped reason=superseded session={s}", .{old.session_id});
            old.destroy();
        }
        self.task = task;
        self.recordStarted(task.session_id);
    }

    pub fn startedFor(self: *const TitleGenerationLoad, session_id: []const u8) bool {
        return self.started_session_len > 0 and
            std.mem.eql(u8, self.started_session_buf[0..self.started_session_len], session_id);
    }

    fn recordStarted(self: *TitleGenerationLoad, session_id: []const u8) void {
        if (session_id.len == 0 or session_id.len > self.started_session_buf.len) {
            debug_trace.logf("session", "event=title_generation_start_unrecorded reason=session_id_len len={d}", .{session_id.len});
            self.started_session_len = 0;
            return;
        }
        @memcpy(self.started_session_buf[0..session_id.len], session_id);
        self.started_session_len = @intCast(session_id.len);
    }

    pub fn recordSpawnFailure(self: *TitleGenerationLoad, session_id: []const u8, model: []const u8, err: anyerror) void {
        self.recordStarted(session_id);
        var last = LastResult{
            .status = .failed,
            .reason = .spawn_failed,
            .detail = @errorName(err),
            .elapsed_ms = 0,
        };
        last.copyIds(session_id, model);
        self.last = last;
    }

    pub fn recordFinished(self: *TitleGenerationLoad, task: *session_title_generation.Task) void {
        var last = LastResult{
            .status = switch (task.status) {
                .generated => .installed,
                .pending, .unavailable => .failed,
            },
            .elapsed_ms = if (task.started_at_ms > 0 and task.finished_at_ms >= task.started_at_ms)
                task.finished_at_ms - task.started_at_ms
            else
                -1,
        };
        if (task.status == .unavailable) {
            last.reason = task.failure_reason;
            last.detail = task.failure_detail;
        }
        last.copyIds(task.session_id, task.model);
        self.last = last;
    }

    pub fn recordDropped(self: *TitleGenerationLoad, reason: session_title_generation.FailureReason, detail: []const u8) void {
        if (self.last.status != .installed) return;
        self.last.status = .dropped;
        self.last.reason = reason;
        self.last.detail = detail;
    }

    pub fn takeCompleted(self: *TitleGenerationLoad) ?*session_title_generation.Task {
        const task = self.task orelse return null;
        if (!task.isDone()) return null;
        self.task = null;
        return task;
    }
};

pub fn resumePageLimitForRows(rows: u16) usize {
    return @max(@as(usize, rows -| 7), session_store.default_resume_page_limit);
}

pub const JsHostSessionStore = struct {
    ctx: ?*anyopaque = null,
    load_fn: *const fn (?*anyopaque, Allocator, []const u8) anyerror!?js_host_session_store.Loaded = if (host_target.is_wasm) loadDefault else loadUnavailable,
    commit_fn: *const fn (?*anyopaque, Allocator, session_codec.DurableSessionState, ?[]const u8) anyerror![]u8 = if (host_target.is_wasm) commitDefault else commitUnavailable,
    list_fn: *const fn (?*anyopaque, Allocator) anyerror![]js_host_session_store.Metadata = if (host_target.is_wasm) listDefault else listUnavailable,

    pub fn load(self: JsHostSessionStore, alloc: Allocator, id: []const u8) !?js_host_session_store.Loaded {
        return self.load_fn(self.ctx, alloc, id);
    }

    pub fn commit(
        self: JsHostSessionStore,
        alloc: Allocator,
        state: session_codec.DurableSessionState,
        expected_revision: ?[]const u8,
    ) ![]u8 {
        return self.commit_fn(self.ctx, alloc, state, expected_revision);
    }

    pub fn list(self: JsHostSessionStore, alloc: Allocator) ![]js_host_session_store.Metadata {
        return self.list_fn(self.ctx, alloc);
    }

    fn loadDefault(_: ?*anyopaque, alloc: Allocator, id: []const u8) !?js_host_session_store.Loaded {
        return js_host_session_store.load(alloc, id);
    }

    fn commitDefault(
        _: ?*anyopaque,
        alloc: Allocator,
        state: session_codec.DurableSessionState,
        expected_revision: ?[]const u8,
    ) ![]u8 {
        return js_host_session_store.commit(alloc, state, expected_revision);
    }

    fn listDefault(_: ?*anyopaque, alloc: Allocator) ![]js_host_session_store.Metadata {
        return js_host_session_store.list(alloc);
    }

    fn loadUnavailable(_: ?*anyopaque, _: Allocator, _: []const u8) !?js_host_session_store.Loaded {
        return error.SessionStoreUnavailable;
    }

    fn commitUnavailable(
        _: ?*anyopaque,
        _: Allocator,
        _: session_codec.DurableSessionState,
        _: ?[]const u8,
    ) ![]u8 {
        return error.SessionStoreUnavailable;
    }

    fn listUnavailable(_: ?*anyopaque, _: Allocator) ![]js_host_session_store.Metadata {
        return error.SessionStoreUnavailable;
    }
};

pub const SavedTurnKey = struct {
    tool_steps: usize,
    steering: usize,
    context_notes: usize,

    pub fn of(execution: types.ExecutionMemory) SavedTurnKey {
        return .{
            .tool_steps = execution.tool_steps.len,
            .steering = execution.steering.len,
            .context_notes = execution.context_notes.len,
        };
    }

    pub fn eql(self: SavedTurnKey, other: SavedTurnKey) bool {
        return self.tool_steps == other.tool_steps and
            self.steering == other.steering and
            self.context_notes == other.context_notes;
    }
};

const JsHostSessionOwner = struct {
    state: session_codec.DurableSessionState,
    revision: ?[]u8,
    saved_turn: ?SavedTurnKey = null,

    pub fn deinit(self: *JsHostSessionOwner, alloc: Allocator) void {
        self.state.deinit(alloc);
        if (self.revision) |revision| alloc.free(revision);
        self.* = undefined;
    }

    pub fn replaceCommitted(
        self: *JsHostSessionOwner,
        alloc: Allocator,
        next_state: session_codec.DurableSessionState,
        revision: []u8,
    ) void {
        var next = next_state;
        std.debug.assert(std.mem.eql(u8, self.state.id, next.id));
        std.mem.swap([]u8, &self.state.id, &next.id);
        if (self.revision) |old_revision| alloc.free(old_revision);
        self.state.deinit(alloc);
        self.state = next;
        self.revision = revision;
    }
};

pub const PendingCancelledCommand = struct {
    lifecycle_id: types.ToolLifecycleId,
    command_artifact_handle: ?[]u8 = null,

    pub fn matches(self: PendingCancelledCommand, id: types.ToolLifecycleId) bool {
        return self.lifecycle_id.turn_id == id.turn_id and
            std.mem.eql(u8, self.lifecycle_id.call_id, id.call_id);
    }

    pub fn discard(self: *PendingCancelledCommand, alloc: Allocator) void {
        alloc.free(@constCast(self.lifecycle_id.call_id));
        if (self.command_artifact_handle) |handle| alloc.free(handle);
        self.* = undefined;
    }
};

pub const TranscriptArchiveBoundaries = struct {
    key: ?struct { newest: session_adapter.LogCursor, holds_previous: bool } = null,
    held_start: ?session_adapter.LogCursor = null,
    starts: std.ArrayList(?session_adapter.LogCursor) = .empty,
    damaged_from: ?u32 = null,

    pub fn startOf(self: *TranscriptArchiveBoundaries, back: u32, found: session_adapter.Session.PreviousCompaction) ?session_adapter.LogCursor {
        if (found.damaged and self.damaged_from == null) self.damaged_from = back;
        return found.cursor;
    }

    pub fn damages(self: *const TranscriptArchiveBoundaries, back: u32) bool {
        const from = self.damaged_from orelse return false;
        return back >= from;
    }

    pub fn deinit(self: *TranscriptArchiveBoundaries, alloc: Allocator) void {
        self.starts.deinit(alloc);
        self.* = .{};
    }
};

pub const TranscriptArchiveRead = struct {
    task: ?*Task = null,

    pub const Request = struct {
        back: u32,
        start: ?session_adapter.LogCursor,
        generation: u64,
    };

    pub const Task = struct {
        future: ?std.Io.Future(void) = null,
        done: std.atomic.Value(bool) = .init(false),
        cancel_requested: std.atomic.Value(bool) = .init(false),
        reader: session_adapter.CycleReader,
        request: Request,
        started_ns: i128,
        read_ns: i128 = 0,
        turns: std.ArrayList(types.HistoryTurn) = .empty,
        damaged: bool = false,
        failure: ?anyerror = null,
        replay: ?Replay = null,

        pub const Replay = struct {
            state: *anyopaque,
            deinit_fn: *const fn (*anyopaque) void,
        };

        const alloc = std.heap.c_allocator;

        fn run(self: *Task) void {
            defer self.done.store(true, .release);
            const Visitor = struct {
                task: *Task,

                pub fn append(visitor: *@This(), turn: types.HistoryTurn) !void {
                    if (visitor.task.cancel_requested.load(.acquire)) return error.TranscriptArchiveReadCancelled;
                    try visitor.task.turns.ensureUnusedCapacity(alloc, 1);
                    visitor.task.turns.appendAssumeCapacity(try types.dupeHistoryTurn(alloc, turn));
                }
            };
            var visitor = Visitor{ .task = self };
            self.damaged = self.reader.visitHistoryCycle(alloc, self.request.start, &visitor) catch |err| blk: {
                self.failure = err;
                break :blk false;
            };
            self.read_ns = io_mod.nanoTimestamp() - self.started_ns;
        }

        pub fn deinit(self: *Task) void {
            if (self.replay) |replay| replay.deinit_fn(replay.state);
            for (self.turns.items) |turn| types.freeHistoryTurn(alloc, turn);
            self.turns.deinit(alloc);
            self.reader.deinit();
            alloc.destroy(self);
        }
    };

    pub fn pendingFor(self: *const TranscriptArchiveRead, back: u32, generation: u64) bool {
        const task = self.task orelse return false;
        return task.request.back == back and task.request.generation == generation;
    }

    pub fn busy(self: *const TranscriptArchiveRead) bool {
        return self.task != null;
    }

    pub fn start(self: *TranscriptArchiveRead, reader: session_adapter.CycleReader, request: Request) !void {
        self.cancel();
        var owned_reader = reader;
        const task = Task.alloc.create(Task) catch |err| {
            owned_reader.deinit();
            return err;
        };
        task.* = .{ .reader = owned_reader, .request = request, .started_ns = io_mod.nanoTimestamp() };
        if (comptime builtin.single_threaded or host_target.is_wasm) {
            task.run();
        } else {
            task.future = io_mod.getIo().concurrent(Task.run, .{task}) catch |err| {
                task.deinit();
                return err;
            };
        }
        self.task = task;
    }

    pub fn completed(self: *TranscriptArchiveRead) ?*Task {
        const task = self.task orelse return null;
        if (!task.done.load(.acquire)) return null;
        if (task.future) |*future| future.await(io_mod.getIo());
        task.future = null;
        return task;
    }

    pub fn dropIfStale(self: *TranscriptArchiveRead, generation: u64) bool {
        const task = self.completed() orelse return false;
        if (task.request.generation == generation) return false;
        debug_trace.logf("full_transcript_cache", "archive_read_dropped back={d} reason=stale turns={d}", .{ task.request.back, task.turns.items.len });
        self.finish();
        return true;
    }

    pub fn finish(self: *TranscriptArchiveRead) void {
        const task = self.task orelse return;
        std.debug.assert(task.future == null);
        self.task = null;
        task.deinit();
    }

    pub fn cancel(self: *TranscriptArchiveRead) void {
        const task = self.task orelse return;
        self.task = null;
        task.cancel_requested.store(true, .release);
        if (task.future) |*future| future.await(io_mod.getIo());
        debug_trace.logf("full_transcript_cache", "archive_read_dropped back={d} reason=cancelled turns={d}", .{ task.request.back, task.turns.items.len });
        task.deinit();
    }
};

pub const PendingInputRestore = struct {
    pub const Queued = struct {
        session_id: []u8,
        reader: session_adapter.PendingInputsReader,

        pub fn deinit(self: *Queued) void {
            alloc.free(self.session_id);
            self.reader.deinit();
            self.* = undefined;
        }
    };

    pub const Task = struct {
        future: ?std.Io.Future(void) = null,
        done: std.atomic.Value(bool) = .init(false),
        cancel_requested: std.atomic.Value(bool) = .init(false),
        session_id: []u8,
        reader: session_adapter.PendingInputsReader,
        pending: ?session_adapter.Session.PendingAcceptedInputs = null,
        image_verified: [][]bool = &.{},
        failure: ?anyerror = null,
        next: ?*Task = null,

        fn run(self: *Task) void {
            defer self.done.store(true, .release);
            var pending = self.reader.read(alloc, &self.cancel_requested) catch |err| {
                self.failure = err;
                return;
            };
            errdefer pending.deinit(alloc);
            const verified = verifyAcceptedImages(pending.images, &self.cancel_requested) catch |err| {
                self.failure = err;
                return;
            };
            self.image_verified = verified;
            self.pending = pending;
        }

        pub fn deinit(self: *Task) void {
            freeVerifiedImages(self.image_verified);
            if (self.pending) |*pending| pending.deinit(alloc);
            self.reader.deinit();
            alloc.free(self.session_id);
            alloc.destroy(self);
        }
    };

    pub const State = union(enum) {
        idle,
        queued: Queued,
        running: *Task,
    };

    state: State = .idle,
    retired_head: ?*Task = null,

    const alloc = std.heap.c_allocator;

    pub fn isActive(self: *const PendingInputRestore) bool {
        if (comptime !runtime_profile.host.durable_sessions) return false;
        return self.state != .idle;
    }

    pub fn needsFastPoll(self: *const PendingInputRestore) bool {
        if (comptime !runtime_profile.host.durable_sessions) return false;
        return switch (self.state) {
            .idle => false,
            .queued => true,
            .running => |task| !task.done.load(.acquire),
        };
    }

    pub fn readySessionId(self: *const PendingInputRestore) ?[]const u8 {
        if (comptime !runtime_profile.host.durable_sessions) return null;
        const task = switch (self.state) {
            .running => |t| t,
            .idle, .queued => return null,
        };
        if (!task.done.load(.acquire)) return null;
        return task.session_id;
    }

    pub fn queue(
        self: *PendingInputRestore,
        session_id: []const u8,
        reader: session_adapter.PendingInputsReader,
    ) !void {
        if (comptime !runtime_profile.host.durable_sessions) return;
        var owned_reader = reader;
        self.abandonActive("session_changed");
        const id_copy = alloc.dupe(u8, session_id) catch |err| {
            owned_reader.deinit();
            return err;
        };
        self.state = .{ .queued = .{ .session_id = id_copy, .reader = owned_reader } };
    }

    pub fn startQueued(self: *PendingInputRestore) !void {
        if (comptime !runtime_profile.host.durable_sessions) return;
        var queued = switch (self.state) {
            .queued => |q| q,
            .idle, .running => return,
        };
        self.state = .idle;
        const task = alloc.create(Task) catch |err| {
            queued.deinit();
            return err;
        };
        task.* = .{ .session_id = queued.session_id, .reader = queued.reader };
        if (comptime builtin.single_threaded or host_target.is_wasm) {
            task.run();
        } else {
            task.future = io_mod.getIo().concurrent(Task.run, .{task}) catch |err| {
                task.deinit();
                return err;
            };
        }
        self.state = .{ .running = task };
    }

    pub fn onSessionClosed(self: *PendingInputRestore) void {
        if (comptime !runtime_profile.host.durable_sessions) return;
        switch (self.state) {
            .idle => {},
            .queued => self.abandonActive("session_changed"),
            .running => |task| task.cancel_requested.store(true, .release),
        }
    }

    pub fn abandonActive(self: *PendingInputRestore, reason: []const u8) void {
        if (comptime !runtime_profile.host.durable_sessions) return;
        switch (self.state) {
            .idle => return,
            .queued => |*queued| {
                debug_trace.logf("session", "event=pending_input_restore_dropped reason={s} session={s}", .{ reason, queued.session_id });
                queued.deinit();
                self.state = .idle;
            },
            .running => |task| {
                task.cancel_requested.store(true, .release);
                task.next = self.retired_head;
                self.retired_head = task;
                self.state = .idle;
                debug_trace.logf("session", "event=pending_input_restore_dropped reason={s} session={s}", .{ reason, task.session_id });
            },
        }
    }

    pub fn reapRetired(self: *PendingInputRestore) void {
        if (comptime !runtime_profile.host.durable_sessions) return;
        var prev: ?*Task = null;
        var curr = self.retired_head;
        while (curr) |task| {
            const next = task.next;
            if (task.done.load(.acquire)) {
                if (prev) |p| p.next = next else self.retired_head = next;
                if (task.future) |*future| future.await(io_mod.getIo());
                task.deinit();
            } else {
                prev = task;
            }
            curr = next;
        }
    }

    pub fn takeCompleted(self: *PendingInputRestore) ?*Task {
        if (comptime !runtime_profile.host.durable_sessions) return null;
        self.reapRetired();
        const task = switch (self.state) {
            .running => |t| t,
            .idle, .queued => return null,
        };
        if (!task.done.load(.acquire)) return null;
        if (task.future) |*future| future.await(io_mod.getIo());
        task.future = null;
        self.state = .idle;
        return task;
    }

    pub fn deinit(self: *PendingInputRestore) void {
        if (comptime !runtime_profile.host.durable_sessions) return;
        switch (self.state) {
            .idle => {},
            .queued => |*queued| {
                debug_trace.logf("session", "event=pending_input_restore_dropped reason=deinit session={s}", .{queued.session_id});
                queued.deinit();
            },
            .running => |task| {
                if (!task.done.load(.acquire)) {
                    debug_trace.logf("session", "event=pending_input_restore_dropped reason=deinit session={s}", .{task.session_id});
                }
                task.cancel_requested.store(true, .release);
                if (task.future) |*future| future.await(io_mod.getIo());
                task.deinit();
            },
        }
        self.state = .idle;
        while (self.retired_head) |task| {
            self.retired_head = task.next;
            task.cancel_requested.store(true, .release);
            if (task.future) |*future| future.await(io_mod.getIo());
            task.deinit();
        }
    }

    fn verifyAcceptedImages(
        images: []const []const session_adapter.Session.PendingAcceptedImage,
        cancel_requested: *const std.atomic.Value(bool),
    ) ![][]bool {
        if (images.len == 0) return &.{};
        const out = try alloc.alloc([]bool, images.len);
        var built: usize = 0;
        errdefer {
            for (out[0..built]) |row| {
                if (row.len > 0) alloc.free(row);
            }
            alloc.free(out);
        }
        for (images) |prompt_images| {
            if (prompt_images.len == 0) {
                out[built] = &.{};
                built += 1;
                continue;
            }
            const row = try alloc.alloc(bool, prompt_images.len);
            out[built] = row;
            built += 1;
            for (prompt_images, row) |img, *ok| {
                if (cancel_requested.load(.acquire)) return error.PendingInputRestoreCancelled;
                const valid = image_attachments.verifySnapshotFile(
                    img.snapshot_path,
                    img.snapshot_sha256,
                    img.media_type,
                );
                if (!valid) {
                    debug_trace.logf("session", "event=accepted_image_restore_skipped id={d} reason=missing_or_mismatch", .{img.id});
                }
                ok.* = valid;
            }
        }
        return out;
    }

    fn freeVerifiedImages(verified: [][]bool) void {
        if (verified.len == 0) return;
        for (verified) |row| {
            if (row.len > 0) alloc.free(row);
        }
        alloc.free(verified);
    }
};

pub const Persistence = struct {
    write_mutex: std.Io.Mutex = .init,
    subagent_host: ?*subagent_tool_host.Runtime = null,
    v2_children: ?*subagent_child_state.V2Children = null,
    workspace_preferences: ?session_codec.DurableSessionPreferences = null,
    session_preferences: ?session_codec.DurableSessionPreferences = null,
    next_session_preferences: ?session_codec.DurableSessionPreferences = null,
    conversation: u64 = 0,
    fast_mode_model_bound: bool = false,
    workspace_capture: bool = false,
    turn_capture: turn_capture.TurnCapture = .{},
    fork_copies: std.ArrayList(*turn_capture.ForkCopy) = .empty,
    js_host_store: JsHostSessionStore = .{},
    js_host_session: ?JsHostSessionOwner = null,
    process_provider_override: ?model_provider.ProviderId = null,
    process_model_override: ?[]u8 = null,
    process_effort_override: ?types.ReasoningEffort = null,
    process_fast_override: ?bool = null,
    process_ultrafast_override: ?bool = null,
    session_picker: SessionPicker = .{},
    session_picker_load: SessionPickerLoad = .{},
    session_picker_open: SessionPickerOpen = .{},
    session_picker_cache: SessionPickerCatalogCache = .{},
    fork_menu: ForkMenu = .{},
    switch_stopped_tasks: usize = 0,
    switch_kept_queued_prompts: usize = 0,
    switch_deferred_save_failure: ?anyerror = null,
    written_save_failure: ?WrittenSaveFailure = null,
    title_generation: TitleGenerationLoad = .{},
    degraded_warning_emitted: bool = false,
    pending_cancelled_command: ?PendingCancelledCommand = null,
    transcript_archive_boundaries: TranscriptArchiveBoundaries = .{},
    resumed_archive_boundary: ?session_adapter.LogCursor = null,
    transcript_archive_read: TranscriptArchiveRead = .{},
    pending_input_restore: PendingInputRestore = .{},
    image_snapshot_temp_dir: ?[]u8 = null,
    resume_handoff_intent: ResumeHandoffIntent = .none,
    pending_live_session_policy: ?BackgroundSessionPolicy = null,
    pending_live_session_wait: ?LiveSessionWait = null,
    pending_request_resume: ?types.RecoveryResume = null,
    pending_resume_yielded: bool = false,
    interrupted_turn_hint_pending: bool = false,
    shutdown_failure: ?anyerror = null,
    open_failure: ?anyerror = null,
    v2_store: ?*session_adapter.Store = null,
    v2: ?*session_adapter.Session = null,
    tool_identities: tool_call_identities.SessionRecord = .{},

    pub fn initInto(storage: *Persistence) void {
        comptime {
            if (@typeInfo(Persistence).@"struct".field_names.len != 46) {
                @compileError("update Persistence.initInto for the changed field set");
            }
        }
        storage.* = undefined;
        storage.write_mutex = .init;
        storage.subagent_host = null;
        storage.v2_children = null;
        storage.workspace_preferences = null;
        storage.session_preferences = null;
        storage.next_session_preferences = null;
        storage.conversation = 0;
        storage.fast_mode_model_bound = false;
        storage.workspace_capture = false;
        storage.turn_capture = .{};
        storage.fork_copies = .empty;
        storage.js_host_store = .{};
        storage.js_host_session = null;
        storage.process_provider_override = null;
        storage.process_model_override = null;
        storage.process_effort_override = null;
        storage.process_fast_override = null;
        storage.process_ultrafast_override = null;
        storage.session_picker = .{};
        storage.session_picker_load = .{};
        storage.session_picker_open = .{};
        storage.session_picker_cache = .{};
        storage.fork_menu = .{};
        storage.switch_stopped_tasks = 0;
        storage.switch_kept_queued_prompts = 0;
        storage.switch_deferred_save_failure = null;
        storage.written_save_failure = null;
        storage.title_generation = .{};
        storage.degraded_warning_emitted = false;
        storage.pending_cancelled_command = null;
        storage.transcript_archive_boundaries = .{};
        storage.resumed_archive_boundary = null;
        storage.transcript_archive_read = .{};
        storage.pending_input_restore = .{};
        storage.image_snapshot_temp_dir = null;
        storage.resume_handoff_intent = .none;
        storage.pending_live_session_policy = null;
        storage.pending_live_session_wait = null;
        storage.pending_request_resume = null;
        storage.pending_resume_yielded = false;
        storage.interrupted_turn_hint_pending = false;
        storage.shutdown_failure = null;
        storage.open_failure = null;
        storage.v2_store = null;
        storage.v2 = null;
        storage.tool_identities = .{};
    }

    pub fn deinit(self: *Persistence, alloc: Allocator) void {
        self.deinitWithCatalog(alloc, .free);
    }

    pub fn startForkCaptureCopy(self: *Persistence, alloc: Allocator, home: []const u8, source_id: []const u8, fork: *session_adapter.Session, copies: []const session_adapter.Session.ChildCopy) void {
        var kept: usize = 0;
        for (self.fork_copies.items) |copy| {
            if (copy.done()) {
                copy.finish();
            } else {
                self.fork_copies.items[kept] = copy;
                kept += 1;
            }
        }
        self.fork_copies.shrinkRetainingCapacity(kept);
        const task = turn_capture.ForkCopy.start(home, source_id, fork, copies) orelse return;
        self.fork_copies.append(alloc, task) catch |err| {
            debug_trace.logf("workspace", "event=workspace_capture_fork_refs_awaited err={s}", .{@errorName(err)});
            task.finish();
        };
    }

    pub fn deinitForProcessExit(self: *Persistence, alloc: Allocator) void {
        self.deinitWithCatalog(alloc, .abandon);
    }

    fn deinitWithCatalog(self: *Persistence, alloc: Allocator, catalog: enum { free, abandon }) void {
        if (self.pending_request_resume != null) {
            debug_trace.logf("recovery", "event=resume_dropped reason=deinit", .{});
        }
        if (self.pending_live_session_policy) |policy| {
            debug_trace.logf(
                "session",
                "event=live_session_transition_discard reason=deinit policy={s}",
                .{@tagName(policy)},
            );
        }
        if (self.pending_cancelled_command) |*pending| pending.discard(alloc);
        if (self.image_snapshot_temp_dir) |path| {
            image_attachments.cleanupSnapshotDir(path);
            alloc.free(path);
        }
        if (self.subagent_host) |host| host.deinit();
        if (self.v2_children) |children| {
            children.deinit();
            alloc.destroy(children);
        }
        self.turn_capture.deinit();
        self.tool_identities.deinit(std.heap.c_allocator);
        if (self.v2) |v2| v2.close();
        for (self.fork_copies.items) |copy| copy.finish();
        self.fork_copies.deinit(alloc);
        if (self.workspace_preferences) |*preferences| preferences.deinit(alloc);
        if (self.session_preferences) |*preferences| preferences.deinit(alloc);
        if (self.next_session_preferences) |*preferences| preferences.deinit(alloc);
        if (self.js_host_session) |*owner| owner.deinit(alloc);
        if (self.process_model_override) |model| alloc.free(model);
        self.session_picker.deinit(alloc);
        self.session_picker_load.deinit();
        self.session_picker_open.deinit();
        if (catalog == .free) self.session_picker_cache.deinit();
        self.fork_menu.close(alloc);
        self.title_generation.deinit();
        self.transcript_archive_read.cancel();
        self.pending_input_restore.deinit();
        self.transcript_archive_boundaries.deinit(alloc);
        if (self.v2_store) |store| {
            store.deinit(alloc);
            alloc.destroy(store);
        }
        self.* = undefined;
    }

    pub fn pickerListingRest(self: *const Persistence) bool {
        const cache = &self.session_picker_cache;
        return self.session_picker.active and cache.ready and !cache.complete and self.session_picker_load.task != null;
    }

    pub fn adoptStore(self: *Persistence, alloc: Allocator, store: session_adapter.Store) !*session_adapter.Store {
        var value = store;
        const owned = alloc.create(session_adapter.Store) catch |err| {
            value.deinit(alloc);
            return err;
        };
        owned.* = value;
        self.v2_store = owned;
        return owned;
    }
};

const ArchiveReadTestHome = struct {
    tmp: std.testing.TmpDir,
    home: []u8,
    store: session_adapter.Store,
    session: *session_adapter.Session,
    model: [1]u8 = "m".*,

    fn init(self: *ArchiveReadTestHome, turns: usize) !void {
        const alloc = std.testing.allocator;
        self.* = .{ .tmp = std.testing.tmpDir(.{ .iterate = true }), .home = undefined, .store = undefined, .session = undefined };
        errdefer self.tmp.cleanup();
        self.home = try io_mod.dirRealpathAlloc(alloc, self.tmp.dir, ".");
        errdefer alloc.free(self.home);
        self.store = try session_adapter.Store.open(alloc, self.home);
        errdefer self.store.deinit(alloc);
        self.session = try session_adapter.Session.create(alloc, &self.store, "/w", .ask, .{
            .preferences = .{ .model = &self.model, .effort = .auto, .fast_mode = false },
            .language = types.ConversationLanguage.default(),
            .permission_state = .{},
        });
        errdefer self.session.close();
        for (0..turns) |_| {
            try self.session.commitTurn(.{ .assistant = .{
                .user = .{ .text = @constCast("question") },
                .assistant = @constCast("answer"),
            } }, types.ConversationLanguage.default());
        }
    }

    fn deinit(self: *ArchiveReadTestHome) void {
        self.session.close();
        self.store.deinit(std.testing.allocator);
        std.testing.allocator.free(self.home);
        self.tmp.cleanup();
    }

    fn start(self: *ArchiveReadTestHome, read: *TranscriptArchiveRead, generation: u64) !void {
        try read.start(try self.session.cycleReader(std.heap.c_allocator), .{ .back = 1, .start = null, .generation = generation });
    }
};

const OpenTestHome = struct {
    tmp: std.testing.TmpDir,
    home: []u8,
    store: session_adapter.Store,
    id: []u8,
    model: [1]u8 = "m".*,

    fn init(self: *OpenTestHome, turns: usize) !void {
        const alloc = std.testing.allocator;
        self.* = .{ .tmp = std.testing.tmpDir(.{ .iterate = true }), .home = undefined, .store = undefined, .id = undefined };
        errdefer self.tmp.cleanup();
        self.home = try io_mod.dirRealpathAlloc(alloc, self.tmp.dir, ".");
        errdefer alloc.free(self.home);
        self.store = try session_adapter.Store.open(alloc, self.home);
        errdefer self.store.deinit(alloc);
        const session = try session_adapter.Session.create(alloc, &self.store, "/w", .app, .{
            .preferences = .{ .model = &self.model, .effort = .auto, .fast_mode = false },
            .language = types.ConversationLanguage.default(),
            .permission_state = .{},
        });
        defer session.close();
        for (0..turns) |_| {
            try session.commitTurn(.{ .assistant = .{
                .user = .{ .text = @constCast("question") },
                .assistant = @constCast("answer"),
            } }, types.ConversationLanguage.default());
        }
        self.id = try alloc.dupe(u8, session.id());
    }

    fn deinit(self: *OpenTestHome) void {
        const alloc = std.testing.allocator;
        alloc.free(self.id);
        self.store.deinit(alloc);
        alloc.free(self.home);
        self.tmp.cleanup();
    }

    fn request(self: *OpenTestHome) !SessionPickerOpen.Request {
        return SessionPickerOpen.Request.init(self.id, "/w");
    }

    fn lockFree(self: *OpenTestHome) !bool {
        const session = session_adapter.Session.resumeSessionWithoutWaiting(std.heap.c_allocator, &self.store, .{ .id = self.id }, "/w", .app) catch |err| switch (err) {
            error.SessionBusy => return false,
            else => return err,
        };
        session.close();
        return true;
    }
};

const CountingReplay = struct {
    finalized: usize = 0,
    freed: usize = 0,

    fn finalize(state: *anyopaque) anyerror!void {
        const self: *CountingReplay = @ptrCast(@alignCast(state));
        self.finalized += 1;
    }

    fn free(state: *anyopaque) void {
        const self: *CountingReplay = @ptrCast(@alignCast(state));
        self.freed += 1;
    }

    fn replay(self: *CountingReplay) SessionPickerOpen.Replay {
        return .{ .state = self, .finalize_fn = finalize, .deinit_fn = free };
    }
};
