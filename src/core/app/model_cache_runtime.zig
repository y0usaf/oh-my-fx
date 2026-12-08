const std = @import("std");
const auth_runtime = @import("../auth/auth_runtime.zig");
const stored_login_testing = @import("../auth/stored_login_testing.zig");
const credentials = @import("../auth/credentials.zig");
const secret = @import("../auth/secret.zig");
const model_catalog = @import("../gateway/model_catalog.zig");
const model_catalog_metadata = @import("../gateway/model_catalog_metadata.zig");
const model_capabilities = @import("../config/model_capabilities.zig");
const model_provider = @import("../config/model_provider.zig");
const token_pass_mod = @import("../gateway/token_pass.zig");
const token_pass_team = @import("../gateway/token_pass_team.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const diagnostics = @import("../workspace/diagnostics.zig");
const io_mod = @import("../shared/io.zig");
const list_window = @import("../shared/list_window.zig");
const fuzzy_match = @import("../shared/fuzzy_match.zig");
const text_utils = @import("../shared/text_utils.zig");

const Allocator = std.mem.Allocator;
const e2e_gateway_models_url_env = "FX_TEST_GATEWAY_MODELS_URL";

pub const LoadTrigger = enum {
    activity,
    picker_open,
};

const picker_revalidate_floor_ms: i64 = 5_000;

const failure_backoff_base_ms: i64 = 5_000;
const failure_backoff_cap_ms: i64 = 5 * std.time.ms_per_min;

const catalog_fetch_wait_ms: i64 = 2_000;

pub const launch_effort_catalog_wait_ms: i64 = 10_000;

fn failureBackoffMs(failure_streak: u32) i64 {
    var delay = failure_backoff_base_ms;
    var step: u32 = 1;
    while (step < failure_streak and delay < failure_backoff_cap_ms) : (step += 1) delay *= 2;
    return @min(delay, failure_backoff_cap_ms);
}

const ModelCacheState = enum {
    idle,
    loading,
    ready,
    failed,
};

const CatalogOutcome = struct {
    loaded: ?model_catalog.Provenance = null,
    last_failure: ?model_catalog.FailedOutcome = null,
};

const AppliedFetch = union(enum) {
    ready: struct {
        entries: usize,
        reused_previous: bool,
        provenance: model_catalog.Provenance,
    },
    failed: struct {
        outcome: model_catalog.FailedOutcome,
        kept_previous: bool,
    },

    fn record(self: AppliedFetch) void {
        switch (self) {
            .ready => |ready| diagnostics.recordModelCatalogEvent(false, .load, "outcome=ready entries={d} reused_previous={s} anonymous_fallback={s} fallback_failure={s}", .{
                ready.entries,
                boolLabel(ready.reused_previous),
                boolLabel(ready.provenance.anonymous_fallback_used),
                boolLabel(ready.provenance.fallback_failure != null),
            }),
            .failed => |failed| diagnostics.recordModelCatalogEvent(true, .load, "outcome=failed category={s} status={d} retryable={s} anonymous_fallback={s} kept_previous_catalog={s}", .{
                @tagName(failed.outcome.failure.category),
                if (failed.outcome.failure.http_status) |status| @backingInt(status) else 0,
                boolLabel(failed.outcome.failure.retryable),
                boolLabel(failed.outcome.anonymous_fallback_used),
                boolLabel(failed.kept_previous),
            }),
        }
    }
};

const OwnedCatalogAccess = struct {
    access: credentials.CatalogAccess,

    fn init(alloc: Allocator, access: credentials.CatalogAccess) !OwnedCatalogAccess {
        return switch (access) {
            .public_only, .host_managed => .{ .access = access },
            .authenticated => |authenticated| blk: {
                const credential = try alloc.dupe(u8, authenticated.credential);
                errdefer secret.zeroAndFree(alloc, credential);

                const team_context = if (access.teamContext()) |team|
                    try alloc.dupe(u8, team)
                else
                    null;
                errdefer if (team_context) |team| alloc.free(team);

                const account_id = if (access.accountId()) |account|
                    try alloc.dupe(u8, account)
                else
                    null;
                errdefer if (account_id) |account| alloc.free(account);

                break :blk .{
                    .access = .{
                        .authenticated = .{
                            .source = authenticated.source,
                            .credential = credential,
                            .team_context = team_context,
                            .account_id = account_id,
                        },
                    },
                };
            },
        };
    }

    fn deinit(self: *OwnedCatalogAccess, alloc: Allocator) void {
        switch (self.access) {
            .public_only, .host_managed => {},
            .authenticated => |access| {
                secret.zeroAndFree(alloc, @constCast(access.credential));
                if (access.team_context) |team| alloc.free(@constCast(team));
                if (access.account_id) |account| alloc.free(@constCast(account));
            },
        }
        self.* = undefined;
    }
};

const OwnedSignIn = struct {
    sign_in: auth_runtime.SharedSignIn,

    fn init(alloc: Allocator, sign_in: auth_runtime.SharedSignIn) !OwnedSignIn {
        var owned = sign_in;
        owned.account_id = if (sign_in.account_id) |account| try alloc.dupe(u8, account) else null;
        errdefer if (owned.account_id) |account| alloc.free(account);
        owned.team = if (sign_in.team) |team| try alloc.dupe(u8, team) else null;
        return .{ .sign_in = owned };
    }

    fn deinit(self: *OwnedSignIn, alloc: Allocator) void {
        if (self.sign_in.account_id) |account| alloc.free(account);
        if (self.sign_in.team) |team| alloc.free(team);
        self.* = undefined;
    }
};

const CatalogSignIn = struct {
    alloc: Allocator,
    sign_in: auth_runtime.SharedSignIn,
    stored: ?credentials.Credential = null,
    replacement: ?credentials.Credential = null,

    fn storedToken(self: *CatalogSignIn, current: []const u8) ?[]const u8 {
        var credential = (auth_runtime.readStoredCredential(self.alloc, self.sign_in) catch |err| {
            debug_trace.logf("catalog", "model catalog keeps its credential reason=stored_read_failed err={s}", .{@errorName(err)});
            return null;
        }) orelse return null;
        if (std.mem.eql(u8, credential.token, current)) {
            credential.deinit(self.alloc);
            return null;
        }
        if (self.stored) |*old| old.deinit(self.alloc);
        self.stored = credential;
        return credential.token;
    }

    fn hook(self: *CatalogSignIn) model_catalog.RenewAfterRejection {
        return .{ .context = self, .renew_fn = replace };
    }

    fn replace(context: *anyopaque, rejected: []const u8) ?[]const u8 {
        const self: *CatalogSignIn = @ptrCast(@alignCast(context));
        const credential = (auth_runtime.storedReplacement(self.alloc, self.sign_in, rejected) catch |err| {
            debug_trace.logf("catalog", "model catalog falls back reason=stored_read_failed err={s}", .{@errorName(err)});
            return null;
        }) orelse return null;
        if (self.replacement) |*old| old.deinit(self.alloc);
        self.replacement = credential;
        return credential.token;
    }

    fn deinit(self: *CatalogSignIn) void {
        if (self.stored) |*credential| credential.deinit(self.alloc);
        if (self.replacement) |*credential| credential.deinit(self.alloc);
        self.* = undefined;
    }
};

pub const ModelMenuLoadState = enum {
    loading,
    ready,
    failed,
};

pub const ModelMenuCatalogState = struct {
    access_level: ?model_catalog.AccessLevel = null,
    source: ?credentials.Source = null,
    public_only_reason: ?credentials.CatalogPublicOnlyReason = null,
    private_models_hidden: bool = false,
    from_profile_settings: bool = false,
    failure: ?Failure = null,

    pub const Failure = struct {
        category: model_catalog.FailureCategory,
        retryable: bool,
    };
};

pub const ModelProviderFilter = enum {
    all,
    anthropic,
    openai,
    xai,
    zai,
    others,
};

pub const model_provider_filter_count = @typeInfo(ModelProviderFilter).@"enum".field_names.len;

pub const ModelMenuItem = struct {
    id: []u8,
    name: ?[]u8 = null,
    provider: []const u8,
    capabilities: model_capabilities.Capabilities,
    token_pass: bool = false,

    pub fn displayName(self: ModelMenuItem, shows_display_names: bool) []const u8 {
        return if (shows_display_names) self.name orelse self.id else self.id;
    }

    fn deinit(self: ModelMenuItem, alloc: Allocator) void {
        alloc.free(self.id);
        if (self.name) |name| alloc.free(name);
    }
};

pub const ModelMenu = struct {
    active: bool = false,
    load_state: ModelMenuLoadState = .loading,
    catalog_state: ModelMenuCatalogState = .{},
    items: std.ArrayList(ModelMenuItem) = .empty,
    shows_display_names: bool = false,
    provider_index: usize = 0,
    selected_index: usize = 0,
    window_start: usize = 0,
    query_buf: [256]u8 = undefined,
    query_len: usize = 0,

    pub fn deinit(self: *ModelMenu, alloc: Allocator) void {
        self.clearSnapshot(alloc);
        self.* = .{};
    }

    pub fn query(self: *const ModelMenu) []const u8 {
        return self.query_buf[0..self.query_len];
    }

    pub fn setQuery(self: *ModelMenu, query_text: []const u8) void {
        const len = @min(query_text.len, self.query_buf.len);
        if (len > 0) @memmove(self.query_buf[0..len], query_text[0..len]);
        self.query_len = len;
        self.selected_index = 0;
        self.window_start = 0;
    }

    pub fn providerFilter(self: *const ModelMenu) ModelProviderFilter {
        return @fromBackingInt(@intCast(@min(self.provider_index, model_provider_filter_count - 1)));
    }

    pub fn filteredItemCount(self: *const ModelMenu) usize {
        return modelMenuFilteredItemCount(self.items.items, self.providerFilter(), self.query(), self.shows_display_names);
    }

    pub fn itemAt(self: *const ModelMenu, display_index: usize) ?*const ModelMenuItem {
        return modelMenuItemAt(self.items.items, self.providerFilter(), self.query(), self.shows_display_names, display_index);
    }

    pub fn moveVisibleItems(self: *ModelMenu, delta: i32, visible_items: u16) bool {
        const item_count = self.filteredItemCount();
        if (!self.active or self.load_state != .ready or item_count == 0) return false;
        list_window.advanceSelectionWithin(&self.selected_index, &self.window_start, item_count, delta, @max(visible_items, 1));
        return true;
    }

    pub fn moveProvider(self: *ModelMenu, delta: i32) bool {
        if (!self.active or self.load_state != .ready or delta == 0) return false;
        const filter_count = model_provider_filter_count;
        if (filter_count <= 1) return false;

        const current = @min(self.provider_index, filter_count - 1);
        const direction: i32 = if (delta < 0) -1 else 1;
        var next: i32 = @intCast(current);
        for (0..filter_count) |_| {
            next += direction;
            if (next < 0) next = @as(i32, @intCast(filter_count)) - 1;
            if (next >= @as(i32, @intCast(filter_count))) next = 0;
            const filter: ModelProviderFilter = @fromBackingInt(@intCast(next));
            if (!modelProviderFilterAvailable(self.items.items, filter)) continue;
            if (next == current) return false;
            self.provider_index = @intCast(next);
            self.selected_index = 0;
            self.window_start = 0;
            return true;
        }
        return false;
    }

    pub fn selectedModelAlloc(self: *const ModelMenu, alloc: Allocator) !?[]u8 {
        if (!self.active or self.load_state != .ready) return null;
        const item = self.itemAt(self.selected_index) orelse return null;
        return try alloc.dupe(u8, item.id);
    }

    fn clearSnapshot(self: *ModelMenu, alloc: Allocator) void {
        for (self.items.items) |item| item.deinit(alloc);
        self.items.deinit(alloc);
        self.items = .empty;
        self.shows_display_names = false;
        self.provider_index = 0;
        self.selected_index = 0;
        self.window_start = 0;
    }
};

pub fn modelMenuFilteredItemCount(
    items: []const ModelMenuItem,
    provider_filter: ModelProviderFilter,
    query: []const u8,
    shows_display_names: bool,
) usize {
    return modelMenuRanking(items, provider_filter, query, shows_display_names).count();
}

pub fn modelMenuItemAt(
    items: []const ModelMenuItem,
    provider_filter: ModelProviderFilter,
    query: []const u8,
    shows_display_names: bool,
    display_index: usize,
) ?*const ModelMenuItem {
    const position = modelMenuRanking(items, provider_filter, query, shows_display_names).at(display_index) orelse return null;
    return &items[position];
}

fn modelMenuDisplayIndex(
    items: []const ModelMenuItem,
    provider_filter: ModelProviderFilter,
    query: []const u8,
    shows_display_names: bool,
    id: []const u8,
) ?usize {
    const position = for (items, 0..) |item, position| {
        if (std.mem.eql(u8, item.id, id)) break position;
    } else return null;
    return modelMenuRanking(items, provider_filter, query, shows_display_names).rankOf(position);
}

pub fn modelIdMatch(query: []const u8, id: []const u8) ?fuzzy_match.Match {
    const slash = std.mem.findScalarLast(u8, id, '/') orelse return fuzzy_match.match(query, &.{.{ .text = id }});
    return fuzzy_match.match(query, &.{ .{ .text = id }, .{ .text = id[slash + 1 ..] } });
}

const ModelMenuMatches = struct {
    items: []const ModelMenuItem,
    provider_filter: ModelProviderFilter,
    query: []const u8,
    shows_display_names: bool = false,

    pub fn matchAt(self: ModelMenuMatches, position: usize) ?fuzzy_match.Match {
        const item = self.items[position];
        if (!providerMatchesFilter(item.provider, self.provider_filter)) return null;
        if (self.shows_display_names) if (item.name) |name| {
            if (std.mem.findScalarLast(u8, item.id, '/')) |slash| {
                return fuzzy_match.match(self.query, &.{
                    .{ .text = name },
                    .{ .text = item.id },
                    .{ .text = item.id[slash + 1 ..] },
                });
            }
            return fuzzy_match.match(self.query, &.{
                .{ .text = name },
                .{ .text = item.id },
            });
        };
        return modelIdMatch(self.query, item.id);
    }
};

fn modelMenuRanking(
    items: []const ModelMenuItem,
    provider_filter: ModelProviderFilter,
    query: []const u8,
    shows_display_names: bool,
) fuzzy_match.Ranking(ModelMenuMatches) {
    return .{
        .context = .{
            .items = items,
            .provider_filter = provider_filter,
            .query = query,
            .shows_display_names = shows_display_names,
        },
        .len = items.len,
    };
}

const CatalogIdMatches = struct {
    entries: []const model_catalog.ModelCatalogEntry,
    query: []const u8,

    pub fn matchAt(self: CatalogIdMatches, position: usize) ?fuzzy_match.Match {
        return modelIdMatch(self.query, self.entries[position].id);
    }
};

fn providerFilter(provider: []const u8) ModelProviderFilter {
    return if (std.ascii.eqlIgnoreCase(provider, "anthropic"))
        .anthropic
    else if (std.ascii.eqlIgnoreCase(provider, "openai"))
        .openai
    else if (std.ascii.eqlIgnoreCase(provider, "xai"))
        .xai
    else if (std.ascii.eqlIgnoreCase(provider, "zai"))
        .zai
    else
        .others;
}

pub fn modelProviderFilterAvailable(items: []const ModelMenuItem, filter: ModelProviderFilter) bool {
    if (filter == .all) return true;
    var seen: [model_provider_filter_count]bool = @splat(false);
    for (items) |item| seen[@backingInt(providerFilter(item.provider))] = true;

    var specific_count: usize = 0;
    for (seen[1..]) |available| specific_count += @intFromBool(available);
    return specific_count > 1 and seen[@backingInt(filter)];
}

fn providerMatchesFilter(provider: []const u8, filter: ModelProviderFilter) bool {
    return filter == .all or providerFilter(provider) == filter;
}

pub fn modelProviderFilterKeeps(item: ModelMenuItem, filter: ModelProviderFilter) bool {
    return providerMatchesFilter(item.provider, filter);
}

pub const Runtime = struct {
    const Self = @This();

    alloc: Allocator,
    models_path: []const u8,
    catalog: std.ArrayList(model_catalog.ModelCatalogEntry) = .empty,
    mutex: std.Io.Mutex = .init,
    thread: ?std.Thread = null,
    state: ModelCacheState = .idle,
    fetch_in_flight: bool = false,
    failure_streak: u32 = 0,
    retry_not_before_ms: i64 = 0,
    staged: ?model_catalog.FetchResult = null,
    completion_pending: bool = false,
    last_attempt_ms: i64 = 0,
    cancel_requested: std.atomic.Value(bool) = .init(false),
    requested_access: ?model_catalog.AccessMetadata = null,
    outcome: CatalogOutcome = .{},
    from_profile_settings: bool = false,
    shows_display_names: bool = false,
    catalog_provider: model_provider.ProviderId = .gateway,
    menu: ModelMenu = .{},
    token_pass: token_pass_mod.Tracker = .{},
    token_pass_epoch: u32 = 0,
    first_frame_painted: bool = false,
    deferred_trigger: ?LoadTrigger = null,
    held_model_query: ?[]u8 = null,
    held_model_query_stale: bool = false,

    pub fn init(alloc: Allocator, models_path: []const u8) Self {
        return .{
            .alloc = alloc,
            .models_path = models_path,
        };
    }

    pub fn deinit(self: *Self) void {
        self.dropHeldModelQuery("shutdown");
        self.cancelAndJoin();
        self.discardStagedLocked();
        self.menu.deinit(self.alloc);
        model_catalog.freeModelCatalog(self.alloc, &self.catalog);
    }

    pub fn noteFirstFramePainted(self: *Self) ?LoadTrigger {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        self.first_frame_painted = true;
        const trigger = self.deferred_trigger;
        self.deferred_trigger = null;
        return trigger;
    }

    fn startWarmup(
        self: *Self,
        provider: model_catalog.Provider,
        access: credentials.CatalogAccess,
        trigger: LoadTrigger,
    ) void {
        self.startWarmupWithSharedSignIn(provider, access, trigger, null);
    }

    pub fn startWarmupWithSharedSignIn(
        self: *Self,
        provider: model_catalog.Provider,
        access: credentials.CatalogAccess,
        trigger: LoadTrigger,
        shared_sign_in: ?auth_runtime.SharedSignIn,
    ) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        const wait_for_first_frame = provider.fetch_starts_helper and !self.first_frame_painted;
        if (wait_for_first_frame) {
            self.deferred_trigger = trigger;
        }
        self.mutex.unlock(io_mod.getIo());
        if (wait_for_first_frame) {
            debug_trace.logf("catalog", "model_cache_warmup_deferred reason=helper_waits_for_first_frame", .{});
            return;
        }

        self.from_profile_settings = provider.provider_id == .configured;
        self.shows_display_names = provider.shows_display_names;
        self.catalog_provider = provider.provider_id;
        if (!self.beginLoad(access, provider.refresh_interval_ms, trigger)) return;

        const failed_to_copy: model_catalog.FetchResult = .{ .failed = .{
            .access = .init(access),
            .anonymous_fallback_used = false,
            .failure = .{ .category = .resource_exhausted },
        } };
        var owned_access = OwnedCatalogAccess.init(self.alloc, access) catch {
            self.completeFetch(failed_to_copy);
            return;
        };
        const owned_sign_in: ?OwnedSignIn = if (shared_sign_in) |value| OwnedSignIn.init(self.alloc, value) catch {
            owned_access.deinit(self.alloc);
            self.completeFetch(failed_to_copy);
            return;
        } else null;

        const thread = std.Thread.spawn(.{}, preloadThreadMain, .{ self, provider, owned_access, owned_sign_in }) catch {
            var failed_access = owned_access;
            const failure = model_catalog.FailedOutcome{
                .access = .init(failed_access.access),
                .anonymous_fallback_used = false,
                .failure = .{ .category = .runtime, .retryable = true },
            };
            failed_access.deinit(self.alloc);
            if (owned_sign_in) |value| {
                var failed_sign_in = value;
                failed_sign_in.deinit(self.alloc);
            }
            self.completeFetch(.{ .failed = failure });
            return;
        };
        self.mutex.lockUncancelable(io_mod.getIo());
        self.thread = thread;
        self.mutex.unlock(io_mod.getIo());
    }

    pub fn loadCooperative(
        self: *Self,
        provider: model_catalog.Provider,
        access: credentials.CatalogAccess,
    ) void {
        self.from_profile_settings = provider.provider_id == .configured;
        self.shows_display_names = provider.shows_display_names;
        self.catalog_provider = provider.provider_id;
        if (!self.beginLoad(access, provider.refresh_interval_ms, .activity)) return;

        self.completeFetch(model_catalog.fetchWithPublicFallback(provider, self.alloc, .{
            .access = access,
            .endpoint = self.models_path,
            .cancel_flag = &self.cancel_requested,
            .view = .picker,
        }));
    }

    fn beginLoad(
        self: *Self,
        access: credentials.CatalogAccess,
        refresh_interval_ms: ?i64,
        trigger: LoadTrigger,
    ) bool {
        self.finishThreadIfDone();

        const requested_access = model_catalog.AccessMetadata.init(access);
        self.mutex.lockUncancelable(io_mod.getIo());
        const access_changed = self.state != .idle and
            (self.requested_access == null or
                !std.meta.eql(self.requested_access.?, requested_access));
        var reused_public_catalog = false;
        if (access_changed and
            self.state == .ready and
            !self.fetch_in_flight and
            self.staged == null and
            requested_access.level == .public_only)
        {
            if (self.outcome.loaded) |*loaded| {
                if (loaded.access.level == .public_only) {
                    self.requested_access = requested_access;
                    loaded.* = .{ .access = requested_access };
                    self.outcome.last_failure = null;
                    if (self.menu.active) {
                        self.menu.catalog_state = modelMenuCatalogState(self.outcome, self.from_profile_settings);
                    }
                    reused_public_catalog = true;
                }
            }
        }
        self.mutex.unlock(io_mod.getIo());
        if (reused_public_catalog) return false;
        if (access_changed) self.reset();

        const now = model_catalog.clockMs();
        self.mutex.lockUncancelable(io_mod.getIo());
        const elapsed = if (now < self.last_attempt_ms) std.math.maxInt(i64) else now - self.last_attempt_ms;
        const expired = if (refresh_interval_ms) |interval| elapsed >= interval else false;
        const picker_due = trigger == .picker_open and elapsed >= picker_revalidate_floor_ms;
        const retry_due = if (self.outcome.last_failure) |failed| failed.failure.retryable else false;
        const backoff_over = now < self.last_attempt_ms or now >= self.retry_not_before_ms;
        const should_load = !self.fetch_in_flight and self.staged == null and self.thread == null and backoff_over and switch (self.state) {
            .idle, .failed => true,
            .ready => expired or picker_due or retry_due,
            .loading => false,
        };
        if (!should_load) {
            self.mutex.unlock(io_mod.getIo());
            return false;
        }
        const first_load = self.state == .idle;
        if (first_load) self.state = .loading;
        self.fetch_in_flight = true;
        self.last_attempt_ms = now;
        self.requested_access = requested_access;
        const failure_streak = self.failure_streak;
        self.mutex.unlock(io_mod.getIo());
        self.cancel_requested.store(false, .seq_cst);
        debug_trace.logf("catalog", "model catalog load begin trigger={s} first_load={s} expired={s} failure_streak={d}", .{
            @tagName(trigger),
            boolLabel(first_load),
            boolLabel(expired),
            failure_streak,
        });
        return true;
    }

    pub fn reset(self: *Self) void {
        self.markHeldModelQueryStale();
        self.cancelAndJoin();

        self.mutex.lockUncancelable(io_mod.getIo());
        self.discardStagedLocked();
        self.menu.deinit(self.alloc);
        const preserve_public = if (self.outcome.loaded) |loaded|
            loaded.access.level == .public_only
        else
            false;
        if (!preserve_public) {
            model_catalog.freeModelCatalog(self.alloc, &self.catalog);
            self.catalog = .empty;
            self.outcome = .{};
        }
        self.state = .idle;
        self.completion_pending = false;
        self.last_attempt_ms = 0;
        self.failure_streak = 0;
        self.retry_not_before_ms = 0;
        self.requested_access = null;
        self.mutex.unlock(io_mod.getIo());
        self.cancel_requested.store(false, .seq_cst);
        if (self.token_pass.status != .unknown) {
            debug_trace.logf("catalog", "token pass status reset reason=credential_changed", .{});
        }
        self.token_pass = .{};
        token_pass_team.clear();
        self.token_pass_epoch +%= 1;
    }

    pub fn adoptSavedTokenPass(self: *Self, saved: ?token_pass_mod.Answer) void {
        self.token_pass = token_pass_mod.Tracker.fromSaved(saved);
        if (saved != null) debug_trace.logf("catalog", "token pass status={t} source=saved", .{self.token_pass.status});
        token_pass_team.publishAnswer(saved, false);
    }

    pub fn observeTokenPassAnswer(self: *Self, answer: token_pass_mod.Answer, source: []const u8) void {
        token_pass_team.publishAnswer(answer, !std.mem.eql(u8, source, token_pass_team.catalog_source));
        const changed = switch (answer) {
            .has_pass => self.token_pass.observeCredit(),
            .no_pass => self.token_pass.observeNoPass(),
        };
        if (!changed) return;
        debug_trace.logf("catalog", "token pass status={t} source={s}", .{ self.token_pass.status, source });
    }

    pub fn tokenPassStatus(self: *const Self) token_pass_mod.Status {
        return self.token_pass.status;
    }

    pub fn resetForProviderChange(self: *Self) void {
        debug_trace.logf("catalog", "model catalog reset reason=provider_changed", .{});
        self.reset();
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        model_catalog.freeModelCatalog(self.alloc, &self.catalog);
        self.catalog = .empty;
        self.outcome = .{};
        self.from_profile_settings = false;
        self.shows_display_names = false;
        self.catalog_provider = .gateway;
    }

    pub fn adoptOwnedCatalog(
        self: *Self,
        access: credentials.CatalogAccess,
        owned_catalog: *std.ArrayList(model_catalog.ModelCatalogEntry),
        shows_display_names: bool,
        provider_id: model_provider.ProviderId,
    ) void {
        self.markHeldModelQueryStale();
        self.cancelAndJoin();

        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        self.discardStagedLocked();
        self.menu.deinit(self.alloc);
        model_catalog.freeModelCatalog(self.alloc, &self.catalog);
        self.catalog = owned_catalog.*;
        owned_catalog.* = .empty;
        token_pass_team.publishCatalog(self.catalog.items);
        self.outcome = .{ .loaded = .{
            .access = model_catalog.AccessMetadata.init(access),
        } };
        self.from_profile_settings = false;
        self.shows_display_names = shows_display_names;
        self.catalog_provider = provider_id;
        self.state = .ready;
        self.completion_pending = true;
        self.last_attempt_ms = model_catalog.clockMs();
        self.failure_streak = 0;
        self.retry_not_before_ms = 0;
        self.requested_access = model_catalog.AccessMetadata.init(access);
        self.cancel_requested.store(false, .seq_cst);
        const entries = self.catalog.items.len;
        diagnostics.recordModelCatalogEvent(false, .load, "outcome=adopted entries={d}", .{entries});
    }

    pub fn isLoading(self: *Self) bool {
        self.finishThreadIfDone();
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        return switch (self.state) {
            .loading => true,
            .failed => self.fetch_in_flight,
            .idle, .ready => false,
        };
    }

    pub fn openMenu(self: *Self) !void {
        self.finishThreadIfDone();
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());

        var next: ModelMenu = .{ .active = true };
        errdefer next.deinit(self.alloc);
        try self.refreshMenuLocked(&next);
        self.menu.deinit(self.alloc);
        self.menu = next;
    }

    pub fn closeMenu(self: *Self) void {
        self.menu.deinit(self.alloc);
    }

    pub fn setMenuQuery(self: *Self, query: []const u8) void {
        self.menu.setQuery(query);
    }

    pub fn pollLoadTransition(self: *Self) !bool {
        self.finishThreadIfDone();
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (self.staged) |staged| {
            self.staged = null;
            self.applyFetchLocked(staged).record();
        }
        if (!self.completion_pending) return false;

        if (self.menu.active) try self.refreshMenuLocked(&self.menu);
        self.completion_pending = false;
        return true;
    }

    pub fn isReady(self: *Self) bool {
        self.finishThreadIfDone();
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        return self.state == .ready;
    }

    pub fn isFailed(self: *Self) bool {
        self.finishThreadIfDone();
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        return self.state == .failed;
    }

    pub fn downFailure(self: *Self) ?model_catalog.FailureCategory {
        self.finishThreadIfDone();
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (self.state != .failed) return null;
        const failed = self.outcome.last_failure orelse return .runtime;
        return failed.failure.category;
    }

    pub fn holdModelQuery(self: *Self, query: []const u8) !void {
        const copy = try self.alloc.dupe(u8, query);
        self.dropHeldModelQuery("replaced");
        self.held_model_query = copy;
        self.held_model_query_stale = false;
    }

    pub fn dropHeldModelQuery(self: *Self, reason: []const u8) void {
        const query = self.held_model_query orelse return;
        debug_trace.logf("catalog", "held model query dropped reason={s} bytes={d}", .{ reason, query.len });
        self.alloc.free(query);
        self.held_model_query = null;
        self.held_model_query_stale = false;
    }

    pub fn markHeldModelQueryStale(self: *Self) void {
        if (self.held_model_query != null) self.held_model_query_stale = true;
    }

    pub fn heldModelQueryIsStale(self: *const Self) bool {
        return self.held_model_query != null and self.held_model_query_stale;
    }

    pub fn holdsModelQuery(self: *const Self) bool {
        return self.held_model_query != null;
    }

    pub fn takeHeldModelQuery(self: *Self) ?[]u8 {
        const query = self.held_model_query orelse return null;
        self.held_model_query = null;
        self.held_model_query_stale = false;
        return query;
    }

    pub fn snapshotCachedModelIds(self: *Self, alloc: Allocator) !?std.ArrayList([]u8) {
        self.finishThreadIfDone();
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (self.state != .ready or self.catalog.items.len == 0) return null;

        return try model_catalog.projectModelIds(alloc, self.catalog.items);
    }

    pub fn metadataForModel(self: *Self, model: []const u8) ?model_capabilities.GatewayMetadata {
        self.finishThreadIfDone();
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (self.state != .ready) return null;

        const entry = findCatalogModel(self.catalog.items, model) orelse return null;
        return model_catalog_metadata.fromCatalogEntry(entry.*);
    }

    pub const TraceSnapshot = struct {
        state: []const u8,
        entries: usize,
        last_attempt_age_ms: ?i64,
        failure_category: ?[]const u8,
        failure_http_status: ?std.http.Status,
        failure_retryable: bool,
        anonymous_fallback: bool,
    };

    pub fn snapshotForTrace(self: *Self) TraceSnapshot {
        self.finishThreadIfDone();
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        const failure = self.outcome.last_failure;
        return .{
            .state = @tagName(self.state),
            .entries = self.catalog.items.len,
            .last_attempt_age_ms = if (self.last_attempt_ms > 0) model_catalog.clockMs() - self.last_attempt_ms else null,
            .failure_category = if (failure) |failed| @tagName(failed.failure.category) else null,
            .failure_http_status = if (failure) |failed| failed.failure.http_status else null,
            .failure_retryable = if (failure) |failed| failed.failure.retryable else false,
            .anonymous_fallback = if (failure) |failed| failed.anonymous_fallback_used else false,
        };
    }

    pub fn waitForLaunchEffort(self: *Self, cancel_flag: *std.atomic.Value(bool)) model_capabilities.ResolveError!bool {
        const started_ms = model_catalog.clockMs();
        var began = false;
        while (true) {
            self.finishThreadIfDone();
            self.mutex.lockUncancelable(io_mod.getIo());
            const state = self.state;
            const fetching = self.fetch_in_flight;
            self.mutex.unlock(io_mod.getIo());
            const waited_ms = model_catalog.clockMs() - started_ms;
            const settled: ?[]const u8 = switch (state) {
                .ready => "ready",
                .failed => if (fetching) null else "failed",
                .idle, .loading => null,
            };
            const too_slow: ?[]const u8 = if (waited_ms >= launch_effort_catalog_wait_ms) "too_slow" else null;
            const outcome = settled orelse too_slow;
            if (outcome) |name| {
                debug_trace.logf("catalog", "launch effort catalog wait outcome={s} waited_ms={d}", .{ name, waited_ms });
                return state == .ready;
            }
            if (!began) {
                began = true;
                debug_trace.logf("catalog", "launch effort catalog wait begin state={t}", .{state});
            }
            if (cancel_flag.load(.seq_cst)) return error.Cancelled;
            io_mod.sleep(std.time.ns_per_ms);
        }
    }

    pub fn resolveForRequest(
        self: *Self,
        model: []const u8,
        cancel_flag: *std.atomic.Value(bool),
    ) model_capabilities.ResolveError!model_capabilities.Capabilities {
        var wait_until_ms: ?i64 = null;
        while (true) {
            self.finishThreadIfDone();
            self.mutex.lockUncancelable(io_mod.getIo());
            const state = self.state;
            if (state == .ready) {
                const metadata = if (findCatalogModel(self.catalog.items, model)) |entry|
                    model_catalog_metadata.fromCatalogEntry(entry.*)
                else
                    null;
                self.mutex.unlock(io_mod.getIo());
                debug_trace.logf(
                    "gateway",
                    "interactive model catalog lookup outcome={s} model={s}",
                    .{ if (metadata != null) "ready_hit" else "missing_entry", model },
                );
                if (metadata == null) {
                    diagnostics.recordModelCatalogEvent(false, .lookup, "outcome=missing_entry model={s}", .{model});
                }
                return model_capabilities.resolveCapabilities(model, metadata);
            }
            const fetch_pending = state == .loading or (state == .failed and self.fetch_in_flight);
            self.mutex.unlock(io_mod.getIo());
            if (fetch_pending) {
                if (cancel_flag.load(.seq_cst)) {
                    debug_trace.logf(
                        "gateway",
                        "interactive model catalog lookup outcome=cancelled model={s}",
                        .{model},
                    );
                    diagnostics.recordModelCatalogEvent(false, .lookup, "outcome=cancelled model={s}", .{model});
                    return error.Cancelled;
                }
                const now = model_catalog.clockMs();
                const until = wait_until_ms orelse now + catalog_fetch_wait_ms;
                wait_until_ms = until;
                if (now < until) {
                    io_mod.sleep(std.time.ns_per_ms);
                    continue;
                }
            }
            const outcome: []const u8 = switch (state) {
                .loading => "first_load_too_slow",
                .failed => "cache_failed",
                .idle => "cache_unavailable",
                .ready => unreachable,
            };
            debug_trace.logf("gateway", "interactive model catalog lookup outcome={s} model={s}", .{ outcome, model });
            diagnostics.recordModelCatalogEvent(true, .lookup, "outcome={s} model={s}", .{ outcome, model });
            return model_capabilities.capabilitiesForModel(model);
        }
    }

    pub fn catalogModelCompletion(self: *Self, model: []const u8) ?[]const u8 {
        self.finishThreadIfDone();
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (self.state != .ready) return null;

        const entry = findCatalogModel(self.catalog.items, model) orelse return null;
        return entry.id;
    }

    pub fn modelCompletions(self: *Self, query: []const u8, out: [][]const u8) usize {
        self.finishThreadIfDone();
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (self.state != .ready) return 0;

        const ranking: fuzzy_match.Ranking(CatalogIdMatches) = .{
            .context = .{ .entries = self.catalog.items, .query = query },
            .len = self.catalog.items.len,
        };
        var matches = ranking.iterator();
        var count: usize = 0;
        while (count < out.len) : (count += 1) {
            const position = matches.next() orelse break;
            out[count] = self.catalog.items[position].id;
        }
        return count;
    }

    fn preloadThreadMain(
        self: *Self,
        provider: model_catalog.Provider,
        owned_access: OwnedCatalogAccess,
        owned_sign_in: ?OwnedSignIn,
    ) void {
        var access = owned_access;
        defer access.deinit(self.alloc);
        var sign_in = owned_sign_in;
        defer if (sign_in) |*value| value.deinit(self.alloc);

        var fetch_access = access.access;
        var stored: ?CatalogSignIn = null;
        defer if (stored) |*active| active.deinit();
        if (sign_in) |value| {
            if (fetch_access.authorizationCredential()) |current| {
                if (fetch_access.credentialSource() == value.sign_in.source) {
                    stored = .{ .alloc = self.alloc, .sign_in = value.sign_in };
                    if (stored) |*active| {
                        if (active.storedToken(current)) |token| {
                            debug_trace.logf("catalog", "model catalog uses the stored credential reason=newer", .{});
                            fetch_access = fetch_access.withCredential(token);
                        }
                    }
                }
            }
        }

        self.completeFetch(model_catalog.fetchWithPublicFallback(provider, self.alloc, .{
            .access = fetch_access,
            .endpoint = self.models_path,
            .cancel_flag = &self.cancel_requested,
            .view = .picker,
            .renew_after_rejection = if (stored) |*active| active.hook() else null,
        }));
    }

    fn completeFetch(self: *Self, result: model_catalog.FetchResult) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        self.fetch_in_flight = false;
        self.completion_pending = true;
        debug_trace.logf("catalog", "model catalog load end outcome={t} elapsed_ms={d}", .{ std.meta.activeTag(result), model_catalog.clockMs() - self.last_attempt_ms });
        switch (result) {
            .loaded => {
                self.failure_streak = 0;
                self.retry_not_before_ms = 0;
            },
            .failed => |failed| if (failed.failure.category != .cancellation) {
                self.failure_streak +|= 1;
                const delay_ms = failureBackoffMs(self.failure_streak);
                self.retry_not_before_ms = model_catalog.clockMs() + delay_ms;
                debug_trace.logf("catalog", "model catalog fetch failed category={s} failure_streak={d} retry_in_ms={d}", .{
                    @tagName(failed.failure.category),
                    self.failure_streak,
                    delay_ms,
                });
            },
        }
        if (self.state == .ready) {
            std.debug.assert(self.staged == null);
            self.staged = result;
            return;
        }
        self.applyFetchLocked(result).record();
    }

    fn applyFetchLocked(self: *Self, result: model_catalog.FetchResult) AppliedFetch {
        switch (result) {
            .failed => |failure| {
                self.outcome.last_failure = failure;
                self.state = if (self.outcome.loaded != null and self.catalog.items.len > 0) .ready else .failed;
                return .{ .failed = .{ .outcome = failure, .kept_previous = self.state == .ready } };
            },
            .loaded => |loaded| {
                var catalog = loaded.catalog;
                const reuse_previous = catalog.items.len == 0 and self.outcome.loaded != null and self.catalog.items.len > 0;
                if (reuse_previous) {
                    model_catalog.freeModelCatalog(self.alloc, &catalog);
                    self.outcome.last_failure = if (loaded.provenance.fallback_failure) |failure| .{
                        .access = loaded.provenance.access,
                        .anonymous_fallback_used = loaded.provenance.anonymous_fallback_used,
                        .failure = failure,
                    } else null;
                } else {
                    model_catalog.freeModelCatalog(self.alloc, &self.catalog);
                    self.catalog = catalog;
                    self.outcome = .{ .loaded = loaded.provenance };
                    token_pass_team.publishCatalog(self.catalog.items);
                }
                self.state = .ready;
                return .{ .ready = .{
                    .entries = self.catalog.items.len,
                    .reused_previous = reuse_previous,
                    .provenance = loaded.provenance,
                } };
            },
        }
    }

    fn discardStagedLocked(self: *Self) void {
        const staged = self.staged orelse return;
        self.staged = null;
        switch (staged) {
            .loaded => |loaded| {
                var catalog = loaded.catalog;
                debug_trace.logf("catalog", "model catalog dropped staged revalidation reason=superseded entries={d}", .{catalog.items.len});
                model_catalog.freeModelCatalog(self.alloc, &catalog);
            },
            .failed => {},
        }
    }

    fn cancelAndJoin(self: *Self) void {
        self.cancel_requested.store(true, .seq_cst);
        self.mutex.lockUncancelable(io_mod.getIo());
        const thread = self.thread;
        self.thread = null;
        self.mutex.unlock(io_mod.getIo());
        if (thread) |handle| handle.join();
    }

    fn finishThreadIfDone(self: *Self) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        const should_join = !self.fetch_in_flight and self.thread != null;
        const thread = if (should_join) self.thread.? else null;
        if (should_join) self.thread = null;
        self.mutex.unlock(io_mod.getIo());
        if (thread) |handle| {
            handle.join();
            self.mutex.lockUncancelable(io_mod.getIo());
            self.completion_pending = true;
            self.mutex.unlock(io_mod.getIo());
        }
    }

    fn refreshMenuLocked(self: *Self, menu: *ModelMenu) !void {
        if (!menu.active) return;
        switch (self.state) {
            .idle, .loading => {
                menu.clearSnapshot(self.alloc);
                menu.load_state = .loading;
            },
            .failed => {
                menu.clearSnapshot(self.alloc);
                menu.load_state = if (self.fetch_in_flight) .loading else .failed;
            },
            .ready => try hydrateMenuSnapshot(self.alloc, menu, self.catalog.items, self.token_pass.hasPass(), self.shows_display_names, self.catalog_provider),
        }
        menu.catalog_state = modelMenuCatalogState(self.outcome, self.from_profile_settings);
    }
};

fn boolLabel(value: bool) []const u8 {
    return if (value) "true" else "false";
}

fn modelMenuCatalogState(outcome: CatalogOutcome, from_profile_settings: bool) ModelMenuCatalogState {
    const access = if (outcome.last_failure) |failed|
        if (outcome.loaded == null or failed.anonymous_fallback_used)
            failed.access
        else
            outcome.loaded.?.access
    else if (outcome.loaded) |loaded|
        loaded.access
    else
        return .{};
    const failure = if (outcome.last_failure) |failed|
        failed.failure
    else if (outcome.loaded) |loaded|
        loaded.fallback_failure
    else
        null;
    return .{
        .access_level = access.level,
        .source = access.source,
        .public_only_reason = access.public_only_reason,
        .private_models_hidden = access.private_models_may_be_hidden,
        .from_profile_settings = from_profile_settings,
        .failure = if (failure) |failed| .{
            .category = failed.category,
            .retryable = failed.retryable,
        } else null,
    };
}

fn appendMenuItem(alloc: Allocator, items: *std.ArrayList(ModelMenuItem), entry: model_catalog.ModelCatalogEntry, provider: model_provider.ProviderId) !void {
    const id = try alloc.dupe(u8, entry.id);
    errdefer alloc.free(id);
    const name = if (entry.name) |raw_name| blk: {
        var encoded = try text_utils.encodeTerminalSafeInline(alloc, raw_name, 512);
        defer encoded.deinit(alloc);
        if (encoded.bytes.len == 0) break :blk null;
        break :blk try alloc.dupe(u8, encoded.bytes);
    } else null;
    errdefer if (name) |value| alloc.free(value);
    const item: ModelMenuItem = .{
        .id = id,
        .name = name,
        .provider = modelProvider(id),
        .capabilities = model_capabilities.withUltrafastRule(
            model_capabilities.resolveCapabilities(id, model_catalog_metadata.fromCatalogEntry(entry)),
            provider,
            id,
        ),
        .token_pass = entry.token_pass,
    };
    try items.append(alloc, item);
}

fn hydrateMenuSnapshot(
    alloc: Allocator,
    menu: *ModelMenu,
    catalog: []const model_catalog.ModelCatalogEntry,
    token_pass_first: bool,
    shows_display_names: bool,
    provider: model_provider.ProviderId,
) !void {
    var items: std.ArrayList(ModelMenuItem) = .empty;
    errdefer {
        for (items.items) |item| item.deinit(alloc);
        items.deinit(alloc);
    }
    try items.ensureTotalCapacity(alloc, catalog.len);

    if (token_pass_first) {
        for (catalog) |entry| {
            if (entry.token_pass and !model_catalog.foldsIntoFastMode(entry, catalog)) try appendMenuItem(alloc, &items, entry, provider);
        }
    }
    for (catalog) |entry| {
        if (token_pass_first and entry.token_pass) continue;
        if (model_catalog.foldsIntoFastMode(entry, catalog)) continue;
        try appendMenuItem(alloc, &items, entry, provider);
    }

    const previous_ready = menu.load_state == .ready;
    const filter = if (previous_ready and modelProviderFilterAvailable(items.items, menu.providerFilter()))
        menu.providerFilter()
    else
        .all;
    const selected_index = if (!previous_ready) 0 else selected: {
        const previous = menu.itemAt(menu.selected_index) orelse break :selected 0;
        if (modelMenuDisplayIndex(items.items, filter, menu.query(), shows_display_names, previous.id)) |index| break :selected index;
        const match_count = modelMenuFilteredItemCount(items.items, filter, menu.query(), shows_display_names);
        break :selected @min(menu.selected_index, match_count -| 1);
    };
    const window_start = if (previous_ready)
        (menu.window_start + selected_index) -| menu.selected_index
    else
        0;

    menu.clearSnapshot(alloc);
    menu.items = items;
    menu.shows_display_names = shows_display_names;
    menu.load_state = .ready;
    menu.provider_index = @backingInt(filter);
    menu.selected_index = selected_index;
    menu.window_start = window_start;
}

fn modelProvider(model: []const u8) []const u8 {
    const slash = std.mem.findScalar(u8, model, '/') orelse return "";
    if (slash == 0) return "";
    return model[0..slash];
}

fn findCatalogModel(catalog: []const model_catalog.ModelCatalogEntry, model: []const u8) ?*const model_catalog.ModelCatalogEntry {
    for (catalog) |*entry| {
        if (std.mem.eql(u8, entry.id, model)) return entry;
    }
    return null;
}

const TestEnv = struct {
    alloc: Allocator,
    map: std.process.Environ.Map,

    fn install(alloc: Allocator, models_url: []const u8) !*TestEnv {
        const self = try alloc.create(TestEnv);
        errdefer alloc.destroy(self);
        self.* = .{
            .alloc = alloc,
            .map = std.process.Environ.Map.init(alloc),
        };
        errdefer self.map.deinit();
        try self.map.put(e2e_gateway_models_url_env, models_url);
        io_mod.setEnvironMap(&self.map);
        return self;
    }

    fn deinit(self: *TestEnv) void {
        io_mod.resetEnvironForTest();
        self.map.deinit();
        const alloc = self.alloc;
        alloc.destroy(self);
    }
};

fn testCatalog(alloc: Allocator, model_id: []const u8) !std.ArrayList(model_catalog.ModelCatalogEntry) {
    var entries: std.ArrayList(model_catalog.ModelCatalogEntry) = .empty;
    errdefer model_catalog.freeModelCatalog(alloc, &entries);
    const id = try alloc.dupe(u8, model_id);
    errdefer alloc.free(id);
    const model_type = try alloc.dupe(u8, "language");
    errdefer alloc.free(model_type);
    try entries.append(alloc, .{ .id = id, .model_type = model_type });
    return entries;
}

const RefreshCatalog = struct {
    first_failure: ?model_catalog.Failure = null,
    fallback_model: ?[]const u8 = null,
    calls: usize = 0,

    fn fetch(raw: ?*anyopaque, alloc: Allocator, _: model_catalog.FetchInput) Allocator.Error!model_catalog.ProviderResult {
        const self: *RefreshCatalog = @ptrCast(@alignCast(raw.?));
        self.calls += 1;
        if (self.calls == 1) {
            if (self.first_failure) |failure| return .{ .failure = failure };
        }
        if (self.fallback_model) |model| return .{ .catalog = try testCatalog(alloc, model) };
        return .{ .catalog = .empty };
    }

    fn provider(self: *RefreshCatalog) model_catalog.Provider {
        return .{ .context = self, .fetch_fn = fetch };
    }
};

const AuthChangeCatalog = struct {
    model_id: []const u8 = "",
    calls: usize = 0,
    credential_present: bool = false,
    team: [32]u8 = undefined,
    team_len: usize = 0,

    fn fetch(raw: ?*anyopaque, alloc: Allocator, input: model_catalog.FetchInput) Allocator.Error!model_catalog.ProviderResult {
        const self: *AuthChangeCatalog = @ptrCast(@alignCast(raw.?));
        self.calls += 1;
        self.credential_present = input.access.authorizationCredential() != null;
        const team = input.access.teamContext() orelse "";
        std.debug.assert(team.len <= self.team.len);
        @memcpy(self.team[0..team.len], team);
        self.team_len = team.len;
        return .{ .catalog = try testCatalog(alloc, self.model_id) };
    }

    fn provider(self: *AuthChangeCatalog) model_catalog.Provider {
        return .{ .context = self, .fetch_fn = fetch };
    }
};

const StaleCatalog = struct {
    started: std.atomic.Value(bool) = .init(false),
    observed_cancel: std.atomic.Value(bool) = .init(false),

    fn fetch(raw: ?*anyopaque, alloc: Allocator, input: model_catalog.FetchInput) Allocator.Error!model_catalog.ProviderResult {
        const self: *StaleCatalog = @ptrCast(@alignCast(raw.?));
        const cancel_flag = input.cancel_flag orelse return .{ .failure = .{ .category = .runtime } };
        self.started.store(true, .seq_cst);
        while (!cancel_flag.load(.seq_cst)) io_mod.sleep(std.time.ns_per_ms);
        self.observed_cancel.store(true, .seq_cst);
        return .{ .catalog = try testCatalog(alloc, "public/stale") };
    }

    fn provider(self: *StaleCatalog) model_catalog.Provider {
        return .{ .context = self, .fetch_fn = fetch };
    }
};

const GatedCatalog = struct {
    model_id: []const u8 = "first",
    fail: bool = false,
    refresh_interval_ms: ?i64 = 60_000,
    calls: std.atomic.Value(usize) = .init(0),
    open: std.atomic.Value(bool) = .init(true),

    fn fetch(raw: ?*anyopaque, alloc: Allocator, input: model_catalog.FetchInput) Allocator.Error!model_catalog.ProviderResult {
        const self: *GatedCatalog = @ptrCast(@alignCast(raw.?));
        _ = self.calls.fetchAdd(1, .seq_cst);
        while (!self.open.load(.seq_cst)) {
            if (input.cancel_flag) |flag| {
                if (flag.load(.seq_cst)) return .{ .failure = .{ .category = .cancellation } };
            }
            io_mod.sleep(std.time.ns_per_ms);
        }
        if (self.fail) return .{ .failure = .{
            .category = .gateway_unavailable,
            .http_status = .service_unavailable,
            .retryable = true,
        } };
        return .{ .catalog = try testCatalog(alloc, self.model_id) };
    }

    fn provider(self: *GatedCatalog) model_catalog.Provider {
        return .{ .context = self, .fetch_fn = fetch, .refresh_interval_ms = self.refresh_interval_ms };
    }
};

const SharedLoginCatalog = struct {
    home: *stored_login_testing.StoredLoginHome,
    accepted: []const u8,
    rotate_to: ?[]const u8 = null,
    sent: [3][32]u8 = undefined,
    sent_len: [3]usize = .{ 0, 0, 0 },
    calls: usize = 0,

    fn fetch(raw: ?*anyopaque, alloc: Allocator, input: model_catalog.FetchInput) Allocator.Error!model_catalog.ProviderResult {
        const self: *SharedLoginCatalog = @ptrCast(@alignCast(raw.?));
        const token = input.access.authorizationCredential() orelse "";
        std.debug.assert(self.calls < self.sent.len and token.len <= self.sent[0].len);
        @memcpy(self.sent[self.calls][0..token.len], token);
        self.sent_len[self.calls] = token.len;
        self.calls += 1;
        if (token.len == 0) return .{ .catalog = try testCatalog(alloc, "public/model") };
        if (self.calls == 1) if (self.rotate_to) |rotated| self.home.store(rotated, "team-a", stored_login_testing.far_future_ms) catch unreachable;
        if (std.mem.eql(u8, token, self.accepted)) return .{ .catalog = try testCatalog(alloc, "private/model") };
        return .{ .failure = model_catalog.failureForHttpStatus(.unauthorized) };
    }

    fn provider(self: *SharedLoginCatalog) model_catalog.Provider {
        return .{ .context = self, .fetch_fn = fetch };
    }

    fn sentToken(self: *const SharedLoginCatalog, index: usize) []const u8 {
        return self.sent[index][0..self.sent_len[index]];
    }
};
