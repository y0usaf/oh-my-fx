const std = @import("std");
const experiments = @import("../config/experiments.zig");
const collections = @import("../shared/collections.zig");
const child_state = @import("child_state.zig");
const domain = @import("domain.zig");
const mcp_access = @import("../mcp/access_policy.zig");
const permissions = @import("../permissions/permissions.zig");
const session_permission_state = @import("../permissions/session_permission_state.zig");
const types = @import("../shared/types.zig");
const profiles = @import("../profiles/profiles.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const started_with_mod = @import("../profiles/started_with.zig");
const tool_placement = @import("../config/tool_placement.zig");
const tool_admission = @import("../tooling/tool_admission.zig");
const toolbox = @import("../tooling/toolbox.zig");
const io_mod = @import("../shared/io.zig");
const debug_trace = @import("../shared/debug_trace.zig");

const Allocator = std.mem.Allocator;

pub const PermissionAdmissionError = error{PermissionEscalation};

fn permissionRank(mode: types.PermissionMode) u2 {
    return switch (mode) {
        .ask => 0,
        .auto => 1,
        .yolo => 2,
    };
}

pub fn admitChildPermission(
    parent: types.PermissionMode,
    requested: ?types.PermissionMode,
) PermissionAdmissionError!types.PermissionMode {
    const child = requested orelse parent;
    if (permissionRank(child) > permissionRank(parent)) {
        return error.PermissionEscalation;
    }
    return child;
}

pub const Error = error{
    OutOfMemory,
    ChildNotAttached,
    InvalidControlRecord,
    StoreUnavailable,
    HostAuthorityUnavailable,
};

pub const HostAuthority = struct {
    generation: u64,
    tools: [][]u8,
    integrations: [][]u8,
    rules: types.PermissionRuleSet,
    grants: []types.PermissionGrant,
    permission_state: session_permission_state.State = .{},
    mcp_view: ?mcp_access.View = null,

    pub fn capture(
        alloc: Allocator,
        tools: []const []const u8,
        integrations: []const []const u8,
        rules: types.PermissionRuleSet,
        grants: []const types.PermissionGrant,
    ) !HostAuthority {
        return captureWithPermissionStateAndMcpView(
            alloc,
            tools,
            integrations,
            rules,
            grants,
            .{},
            null,
        );
    }

    pub fn captureWithPermissionStateAndMcpView(
        alloc: Allocator,
        tools: []const []const u8,
        integrations: []const []const u8,
        rules: types.PermissionRuleSet,
        grants: []const types.PermissionGrant,
        permission_state: session_permission_state.State,
        mcp_view: ?*const mcp_access.View,
    ) !HostAuthority {
        const owned_tools = try cloneStrings(alloc, tools);
        errdefer freeStrings(alloc, owned_tools);
        const owned_integrations = try cloneStrings(alloc, integrations);
        errdefer freeStrings(alloc, owned_integrations);
        var owned_rules = try types.dupePermissionRuleSet(alloc, rules);
        errdefer owned_rules.deinit(alloc);
        const owned_permission_state = try session_permission_state.projectForChild(
            alloc,
            permission_state,
            &.{},
        );
        errdefer {
            var value = owned_permission_state;
            value.deinit(alloc);
        }
        var owned_mcp_view = if (mcp_view) |view| try view.clone(alloc) else null;
        errdefer if (owned_mcp_view) |*view| view.deinit(alloc);
        return .{
            .generation = hostGeneration(
                tools,
                integrations,
                rules,
                grants,
                owned_permission_state,
                mcp_view,
            ),
            .tools = owned_tools,
            .integrations = owned_integrations,
            .rules = owned_rules,
            .grants = try types.dupePermissionGrantSlice(alloc, grants),
            .permission_state = owned_permission_state,
            .mcp_view = owned_mcp_view,
        };
    }

    pub fn deinit(self: *HostAuthority, alloc: Allocator) void {
        freeStrings(alloc, self.tools);
        freeStrings(alloc, self.integrations);
        self.rules.deinit(alloc);
        types.freePermissionGrantSlice(alloc, self.grants);
        self.permission_state.deinit(alloc);
        if (self.mcp_view) |*mcp_view| mcp_view.deinit(alloc);
        self.* = undefined;
    }
};

pub const HostResolver = struct {
    context: ?*anyopaque = null,
    resolve_fn: *const fn (
        ?*anyopaque,
        Allocator,
        []const u8,
    ) HostResolveError!HostAuthority,
    child_permission_mode_fn: ?*const fn (?*anyopaque, []const u8) ?types.PermissionMode = null,
    parent_permission_mode_fn: ?*const fn (?*anyopaque, Allocator, []const u8) ?types.PermissionMode = null,
    base_fn: ?*const fn (?*anyopaque, Allocator, []const u8) HostResolveError!HostAuthority = null,

    fn resolveBase(self: HostResolver, alloc: Allocator, root_id: []const u8) Error!?HostAuthority {
        const base_fn = self.base_fn orelse return null;
        return try base_fn(self.context, alloc, root_id);
    }

    fn childPermissionMode(self: HostResolver, child_id: []const u8) ?types.PermissionMode {
        const mode_fn = self.child_permission_mode_fn orelse return null;
        return mode_fn(self.context, child_id);
    }

    fn parentPermissionMode(self: HostResolver, alloc: Allocator, parent_id: []const u8) ?types.PermissionMode {
        const mode_fn = self.parent_permission_mode_fn orelse return null;
        return mode_fn(self.context, alloc, parent_id);
    }

    fn resolve(
        self: HostResolver,
        alloc: Allocator,
        root_id: []const u8,
    ) Error!HostAuthority {
        return self.resolve_fn(self.context, alloc, root_id);
    }
};

pub const HostResolveError = error{
    OutOfMemory,
    HostAuthorityUnavailable,
};

pub const LiveAuthority = struct {
    generation: u64,
    root_id: []const u8,
    tools: []const []const u8,
    integrations: []const []const u8,
    rules: types.PermissionRuleSet,
    grants: []const types.PermissionGrant,
    permission_mode: types.PermissionMode,
};

pub const Snapshot = struct {
    child_id: []u8,
    root_id: []u8,
    generation: u64,
    tools: [][]u8,
    integrations: [][]u8,
    rules: types.PermissionRuleSet,
    grants: []types.PermissionGrant,
    permission_state: session_permission_state.State = .{},
    permission_mode: types.PermissionMode,
    mcp_view: ?mcp_access.View = null,

    pub fn deinit(self: *Snapshot, alloc: Allocator) void {
        alloc.free(self.child_id);
        alloc.free(self.root_id);
        freeStrings(alloc, self.tools);
        freeStrings(alloc, self.integrations);
        self.rules.deinit(alloc);
        types.freePermissionGrantSlice(alloc, self.grants);
        self.permission_state.deinit(alloc);
        if (self.mcp_view) |*mcp_view| mcp_view.deinit(alloc);
        self.* = undefined;
    }

    pub fn view(self: *const Snapshot) LiveAuthority {
        return .{
            .generation = self.generation,
            .root_id = self.root_id,
            .tools = self.tools,
            .integrations = self.integrations,
            .rules = self.rules,
            .grants = self.grants,
            .permission_mode = self.permission_mode,
        };
    }
};

pub const ProfileCache = struct {
    pub const LoadRoots = struct { home: ?[]const u8, workspace_root: ?[]const u8 };

    alloc: Allocator,
    roots: LoadRoots,
    mutex: std.Io.Mutex = .init,
    entries: collections.StringArrayMap(*profiles.Held) = .empty,
    failures: collections.StringArrayMap([]u8) = .empty,

    pub fn get(self: *ProfileCache, child_id: []const u8, name: []const u8, saved: ?started_with_mod.StartedWith) Error!*const profiles.Profile {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (self.entries.get(child_id)) |held| return &held.profile;
        const held = try self.alloc.create(profiles.Held);
        errdefer self.alloc.destroy(held);
        held.* = .{};
        if (saved) |facts| {
            try self.restore(held, child_id, self.roots.home, self.roots.workspace_root, name, facts);
        } else {
            var failure: ?[]u8 = null;
            defer if (failure) |message| self.alloc.free(message);
            held.replace(self.alloc, self.roots.home, self.roots.workspace_root, name, "", &failure) catch |err| {
                const reason = failure orelse @errorName(err);
                debug_trace.eventf("profile", "profile_failed", .{}, "child={s} name={s} reason={s}", .{ child_id, name, reason });
                if (err == error.OutOfMemory) return error.OutOfMemory;
                self.noteFailure(child_id, reason);
                return error.HostAuthorityUnavailable;
            };
            debug_trace.eventf("profile", "profile_reloaded", .{}, "child={s} name={s} source={s} reason=no_saved_copy", .{ child_id, name, @tagName(held.profile.source) });
            self.clearFailure(child_id);
        }
        errdefer held.deinit();
        const key = try self.alloc.dupe(u8, child_id);
        errdefer self.alloc.free(key);
        try self.entries.put(self.alloc, key, held);
        return &held.profile;
    }

    fn restore(
        self: *ProfileCache,
        held: *profiles.Held,
        child_id: []const u8,
        home: ?[]const u8,
        workspace_root: ?[]const u8,
        name: []const u8,
        saved: started_with_mod.StartedWith,
    ) Allocator.Error!void {
        var next = std.heap.ArenaAllocator.init(self.alloc);
        errdefer next.deinit();
        const arena = next.allocator();
        const facts = try started_with_mod.dupe(arena, saved);
        var profile = started_with_mod.toProfile(facts, try arena.dupe(u8, name));
        var prompt: []const u8 = "none";
        switch (saved.source) {
            .builtin => {},
            .mod => {
                if (saved.mod_name) |mod_name| {
                    const mods_dir = if (home != null and experiments.on(.mods)) try profile_paths.modsDir(arena, home.?) else null;
                    var failure: ?[]const u8 = null;
                    if (profiles.loadFromMod(arena, mods_dir, mod_name, name, &failure)) |loaded| {
                        profile.prompt = loaded.prompt;
                        profile.prompt_mode = loaded.prompt_mode;
                        prompt = "read";
                    } else |err| switch (err) {
                        error.OutOfMemory => return error.OutOfMemory,
                        else => prompt = "not_loaded",
                    }
                } else {
                    prompt = "not_in_source";
                }
            },
            .home, .project => {
                var roots = try profiles.Roots.init(
                    arena,
                    if (saved.source == .home) home else null,
                    if (saved.source == .project) workspace_root else null,
                );
                roots.mods_dir = null;
                var failure: ?[]const u8 = null;
                if (profiles.load(arena, roots, name, &failure)) |loaded| {
                    if (loaded.source == saved.source) {
                        profile.prompt = loaded.prompt;
                        profile.prompt_mode = loaded.prompt_mode;
                        prompt = "read";
                    } else prompt = "not_in_source";
                } else |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => prompt = "not_loaded",
                }
            },
        }
        held.* = .{ .arena = next, .profile = profile };
        self.clearFailure(child_id);
        debug_trace.eventf("profile", "profile_restored", .{}, "child={s} name={s} source={s} prompt={s}", .{ child_id, name, @tagName(saved.source), prompt });
    }

    fn noteFailure(self: *ProfileCache, child_id: []const u8, message: []const u8) void {
        const text = self.alloc.dupe(u8, message) catch return self.failureNoteDropped(child_id);
        if (self.failures.getPtr(child_id)) |known| {
            self.alloc.free(known.*);
            known.* = text;
            return;
        }
        const key = self.alloc.dupe(u8, child_id) catch {
            self.alloc.free(text);
            return self.failureNoteDropped(child_id);
        };
        self.failures.put(self.alloc, key, text) catch {
            self.alloc.free(key);
            self.alloc.free(text);
            self.failureNoteDropped(child_id);
        };
    }

    fn failureNoteDropped(_: *ProfileCache, child_id: []const u8) void {
        debug_trace.logf("profile", "profile failure note dropped child={s} reason=out_of_memory", .{child_id});
    }

    fn clearFailure(self: *ProfileCache, child_id: []const u8) void {
        const removed = self.failures.fetchSwapRemove(child_id) orelse return;
        self.alloc.free(removed.key);
        self.alloc.free(removed.value);
    }

    pub fn failureOf(self: *ProfileCache, alloc: Allocator, child_id: []const u8) Allocator.Error!?[]u8 {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        const message = self.failures.get(child_id) orelse return null;
        return try alloc.dupe(u8, message);
    }

    pub fn find(self: *ProfileCache, child_id: []const u8) ?*const profiles.Profile {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        const held = self.entries.get(child_id) orelse return null;
        return &held.profile;
    }

    pub fn deinit(self: *ProfileCache) void {
        var it = self.entries.iterator();
        while (it.next()) |entry| {
            self.alloc.free(entry.key_ptr.*);
            entry.value_ptr.*.deinit();
            self.alloc.destroy(entry.value_ptr.*);
        }
        self.entries.deinit(self.alloc);
        var failed = self.failures.iterator();
        while (failed.next()) |entry| {
            self.alloc.free(entry.key_ptr.*);
            self.alloc.free(entry.value_ptr.*);
        }
        self.failures.deinit(self.alloc);
        self.* = undefined;
    }
};

pub const Resolver = struct {
    children: *child_state.V2Children,
    root_id: []const u8 = "",
    host: HostResolver,

    profiles: ?*ProfileCache = null,

    children_nest: bool = true,

    toolbox_behind: ?*const tool_placement.Behind = null,

    pub fn resolve(
        self: *Resolver,
        alloc: Allocator,
        child_id: []const u8,
    ) Error!Snapshot {
        return self.resolveWith(alloc, child_id, .work);
    }

    pub fn resolveForUser(
        self: *Resolver,
        alloc: Allocator,
        child_id: []const u8,
        permission_mode: types.PermissionMode,
    ) Error!Snapshot {
        return self.resolveWith(alloc, child_id, .{ .user = permission_mode });
    }

    const Basis = union(enum) { work, user: types.PermissionMode };

    pub fn currentMode(self: *Resolver, alloc: Allocator, child_id: []const u8) Error!types.PermissionMode {
        domain.validateId(child_id) catch return error.ChildNotAttached;
        domain.validateId(self.root_id) catch return error.ChildNotAttached;
        const parent_mode = self.host.parentPermissionMode(alloc, self.root_id);
        const store = child_state.Store{ .children = self.children, .parent_id = self.root_id };
        var registry = store.load(alloc) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.StoreUnavailable,
        };
        defer registry.deinit(alloc);
        const child = registry.findById(child_id) orelse return error.ChildNotAttached;
        const sent: types.PermissionMode = if (child.active) |work| work.permission_mode else .ask;
        return self.modeFor(child_id, try self.profileOf(child_id, child.*), parent_mode orelse sent);
    }

    fn profileOf(self: *Resolver, child_id: []const u8, child: child_state.Child) Error!?*const profiles.Profile {
        const name = child.profile orelse return null;
        const cache = self.profiles orelse return error.HostAuthorityUnavailable;
        return try cache.get(child_id, name, child.started_with);
    }

    pub fn profileFailure(self: *Resolver, alloc: Allocator, child_id: []const u8) Allocator.Error!?[]u8 {
        const cache = self.profiles orelse return null;
        return cache.failureOf(alloc, child_id);
    }

    fn modeFor(
        self: *Resolver,
        child_id: []const u8,
        profile: ?*const profiles.Profile,
        inherited: types.PermissionMode,
    ) types.PermissionMode {
        if (self.host.childPermissionMode(child_id)) |own| return own;
        return if (profile) |value| profiles.permissionMode(value, inherited) else inherited;
    }

    fn resolveWith(
        self: *Resolver,
        alloc: Allocator,
        child_id: []const u8,
        basis: Basis,
    ) Error!Snapshot {
        domain.validateId(child_id) catch return error.ChildNotAttached;
        domain.validateId(self.root_id) catch return error.ChildNotAttached;
        const store = child_state.Store{ .children = self.children, .parent_id = self.root_id };
        const work_generation = blk: {
            var lock = store.acquireLock();
            defer lock.release();
            var registry = store.load(alloc) catch |err| return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                else => error.StoreUnavailable,
            };
            defer registry.deinit(alloc);
            const child = registry.findById(child_id) orelse return error.ChildNotAttached;
            if (basis == .work and child.active == null) return error.ChildNotAttached;
            break :blk child.work_generation;
        };

        var host = try self.host.resolve(alloc, self.root_id);
        defer host.deinit(alloc);
        const parent_mode = self.host.parentPermissionMode(alloc, self.root_id);

        const current = blk: {
            var lock = store.acquireLock();
            defer lock.release();
            var registry = store.load(alloc) catch |err| return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                else => error.StoreUnavailable,
            };
            defer registry.deinit(alloc);
            const child = registry.findById(child_id) orelse return error.ChildNotAttached;
            const sent = switch (basis) {
                .work => (child.active orelse return error.ChildNotAttached).permission_mode,
                .user => |value| value,
            };
            if (basis == .work and child.work_generation != work_generation) return error.ChildNotAttached;
            const profile = try self.profileOf(child_id, child.*);
            break :blk .{
                .generation = registry.generation,
                .permission_mode = self.modeFor(child_id, profile, parent_mode orelse sent),
                .profile = profile,
            };
        };

        const sets_tools = if (current.profile) |profile| profiles.setsTools(profile) else false;
        const sets_mcp = if (current.profile) |profile| profiles.setsMcpServers(profile) else false;
        var base: ?HostAuthority = if (sets_tools or sets_mcp) try self.host.resolveBase(alloc, self.root_id) else null;
        defer if (base) |*value| value.deinit(alloc);
        const tool_source = if (sets_tools) if (base) |*value| value.tools else host.tools else host.tools;
        const integration_source = if (sets_mcp) if (base) |*value| value.integrations else host.integrations else host.integrations;
        const view_source: ?*const mcp_access.View = view: {
            if (sets_mcp) if (base) |*value| break :view if (value.mcp_view) |*view| view else null;
            break :view if (host.mcp_view) |*view| view else null;
        };
        const host_generation = if (base) |value| host.generation ^ std.math.rotl(u64, value.generation, 1) else host.generation;

        const owned_child_id = try alloc.dupe(u8, child_id);
        errdefer alloc.free(owned_child_id);
        const owned_root_id = try alloc.dupe(u8, self.root_id);
        errdefer alloc.free(owned_root_id);
        const behind = if (self.toolbox_behind) |value| value.slice() else &toolbox.default_behind;
        const tools = try cloneKeptTools(alloc, tool_source, current.profile, self.children_nest, behind);
        errdefer freeStrings(alloc, tools);
        const scoped = try cloneIntegrations(alloc, integration_source, current.profile, view_source);
        defer freeStrings(alloc, scoped);
        const integrations = try cloneWithoutDeniedMcp(alloc, scoped, current.permission_mode, host.rules);
        errdefer freeStrings(alloc, integrations);
        var rules = try types.dupePermissionRuleSet(alloc, host.rules);
        errdefer rules.deinit(alloc);
        const permission_state = session_permission_state.dupe(
            alloc,
            host.permission_state,
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidControlRecord,
        };
        errdefer {
            var value = permission_state;
            value.deinit(alloc);
        }
        var mcp_view = if (view_source) |view| try view.clone(alloc) else null;
        errdefer if (mcp_view) |*view| view.deinit(alloc);
        if (mcp_view) |*view| {
            try rebindMcpViewOwnership(alloc, view, child_id, self.root_id);
            if (current.profile) |profile| try narrowMcpView(alloc, view, profile);
        }
        return .{
            .child_id = owned_child_id,
            .root_id = owned_root_id,
            .generation = authorityGeneration(
                child_id,
                self.root_id,
                current.generation,
                host_generation,
            ),
            .tools = tools,
            .integrations = integrations,
            .rules = rules,
            .grants = try types.dupePermissionGrantSlice(alloc, host.grants),
            .permission_state = permission_state,
            .permission_mode = current.permission_mode,
            .mcp_view = mcp_view,
        };
    }
};

pub const ToolAuthorityDecision = enum { allow, ask, deny, unavailable };

pub fn decideToolAuthority(
    alloc: Allocator,
    live: LiveAuthority,
    workspace_root: []const u8,
    tool_name: []const u8,
    target: []const u8,
    target_kind: permissions.PermissionTargetKind,
) !ToolAuthorityDecision {
    if (!contains(live.tools, tool_name) and
        !contains(live.integrations, tool_name))
    {
        return .unavailable;
    }
    if (live.permission_mode == .yolo) return .allow;
    const permission_name = tool_admission.permissionNameForTool(tool_name, target_kind);
    return switch (try permissions.ruleDecisionFor(
        alloc,
        live.rules,
        workspace_root,
        permission_name,
        target,
        target_kind,
    )) {
        .allow => .allow,
        .deny => .deny,
        .ask, .none => if (permissions.sessionGrantAllowed(
            live.grants,
            permission_name,
            target,
        )) .allow else .ask,
    };
}

fn rebindMcpViewOwnership(
    alloc: Allocator,
    view: *mcp_access.View,
    child_id: []const u8,
    parent_id: []const u8,
) !void {
    const owner = try alloc.dupe(u8, child_id);
    errdefer alloc.free(owner);
    const parent = try alloc.dupe(u8, parent_id);
    alloc.free(view.owner_id);
    alloc.free(view.parent_id);
    view.owner_id = owner;
    view.parent_id = parent;
}

fn hostGeneration(
    tools: []const []const u8,
    integrations: []const []const u8,
    rules: types.PermissionRuleSet,
    grants: []const types.PermissionGrant,
    permission_state: session_permission_state.State,
    mcp_view: ?*const mcp_access.View,
) u64 {
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    hash.update("fx.subagent.host-authority.v4\x00");
    for (tools) |tool| hashString(&hash, tool);
    for (integrations) |integration| hashString(&hash, integration);
    for (rules.rules) |rule| {
        hashString(&hash, rule.permission);
        hashString(&hash, rule.pattern);
        hashString(&hash, @tagName(rule.action));
    }
    for (grants) |grant| {
        hashString(&hash, grant.tool_name);
        hashString(&hash, grant.target_path);
        hashU64(&hash, grant.shell_epoch);
    }
    hashU64(&hash, permission_state.version);
    hashU64(&hash, permission_state.next_generation);
    if (mcp_view) |view| {
        hashU64(&hash, view.runtime_generation);
        hashString(&hash, view.owner_id);
        hashString(&hash, view.parent_id);
    }
    var digest: [32]u8 = undefined;
    hash.final(&digest);
    return std.mem.readInt(u64, digest[0..8], .little);
}

fn authorityGeneration(
    child_id: []const u8,
    root_id: []const u8,
    child_generation: u64,
    host_generation: u64,
) u64 {
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    hash.update("fx.subagent.live-authority.v2\x00");
    hashString(&hash, child_id);
    hashString(&hash, root_id);
    hashU64(&hash, child_generation);
    hashU64(&hash, host_generation);
    var digest: [32]u8 = undefined;
    hash.final(&digest);
    const value = std.mem.readInt(u64, digest[0..8], .little);
    return if (value == 0) 1 else value;
}

fn contains(values: []const []const u8, value: []const u8) bool {
    for (values) |candidate| {
        if (std.mem.eql(u8, candidate, value)) return true;
    }
    return false;
}

fn cloneStrings(alloc: Allocator, values: []const []const u8) ![][]u8 {
    const out = try alloc.alloc([]u8, values.len);
    var copied: usize = 0;
    errdefer {
        for (out[0..copied]) |value| alloc.free(value);
        alloc.free(out);
    }
    for (values) |value| {
        out[copied] = try alloc.dupe(u8, value);
        copied += 1;
    }
    return out;
}

fn cloneKeptTools(
    alloc: Allocator,
    values: []const []const u8,
    profile: ?*const profiles.Profile,
    nests: bool,
    behind: []const []const u8,
) ![][]u8 {
    var kept: std.ArrayList([]const u8) = .empty;
    defer kept.deinit(alloc);
    for (values) |name| {
        if (!nests and std.mem.eql(u8, name, "subagent")) continue;
        if (profile) |value| if (!profiles.allowsTool(value, name, behind)) continue;
        try kept.append(alloc, name);
    }
    return cloneStrings(alloc, kept.items);
}

pub fn narrowHostToMcpServers(alloc: Allocator, host: *HostAuthority, profile: *const profiles.Profile) !void {
    if (!profiles.setsMcpServers(profile)) return;
    const integrations = try cloneIntegrations(alloc, host.integrations, profile, if (host.mcp_view) |*view| view else null);
    freeStrings(alloc, host.integrations);
    host.integrations = integrations;
    if (host.mcp_view) |*view| try narrowMcpView(alloc, view, profile);
}

fn narrowMcpView(alloc: Allocator, view: *mcp_access.View, profile: *const profiles.Profile) !void {
    var server_count: usize = 0;
    for (view.servers) |server| {
        if (profiles.allowsMcpServer(profile, server.name)) server_count += 1;
    }
    var tool_count: usize = 0;
    for (view.tools) |tool| {
        if (profiles.allowsMcpServer(profile, tool.server_name)) tool_count += 1;
    }
    const servers = try alloc.alloc(mcp_access.ServerIdentity, server_count);
    errdefer alloc.free(servers);
    const tools = try alloc.alloc(mcp_access.ToolIdentity, tool_count);

    var kept: usize = 0;
    for (view.servers) |*server| {
        if (profiles.allowsMcpServer(profile, server.name)) {
            servers[kept] = server.*;
            kept += 1;
        } else server.deinit(alloc);
    }
    kept = 0;
    for (view.tools) |*tool| {
        if (profiles.allowsMcpServer(profile, tool.server_name)) {
            tools[kept] = tool.*;
            kept += 1;
        } else tool.deinit(alloc);
    }
    alloc.free(view.servers);
    alloc.free(view.tools);
    view.servers = servers;
    view.tools = tools;
}

fn cloneIntegrations(
    alloc: Allocator,
    values: []const []const u8,
    profile: ?*const profiles.Profile,
    view: ?*const mcp_access.View,
) ![][]u8 {
    const value = profile orelse return cloneStrings(alloc, values);
    if (!profiles.setsMcpServers(value)) return cloneStrings(alloc, values);
    var kept: std.ArrayList([]const u8) = .empty;
    defer kept.deinit(alloc);
    for (values) |name| {
        const server = if (view) |known| if (known.tool(name)) |tool| tool.server_name else name else name;
        if (profiles.allowsMcpServer(value, server)) try kept.append(alloc, name);
    }
    return cloneStrings(alloc, kept.items);
}

fn cloneWithoutDeniedMcp(
    alloc: Allocator,
    values: []const []const u8,
    mode: types.PermissionMode,
    rules: types.PermissionRuleSet,
) ![][]u8 {
    const used = permissions.mcpRules(mode, rules);
    var kept: std.ArrayList([]const u8) = .empty;
    defer kept.deinit(alloc);
    for (values) |name| {
        if (permissions.rulesDenyAllTargetsForPermission(used, name)) continue;
        try kept.append(alloc, name);
    }
    return cloneStrings(alloc, kept.items);
}

fn freeStrings(alloc: Allocator, values: [][]u8) void {
    for (values) |value| alloc.free(value);
    alloc.free(values);
}

fn hashString(hash: *std.crypto.hash.sha2.Sha256, value: []const u8) void {
    hashU64(hash, value.len);
    hash.update(value);
}

fn hashU64(hash: *std.crypto.hash.sha2.Sha256, value: u64) void {
    var bytes: [8]u8 = undefined;
    std.mem.writeInt(u64, &bytes, value, .little);
    hash.update(&bytes);
}

const LiveHost = struct {
    parent_mode: ?types.PermissionMode = .ask,
    own_mode: ?types.PermissionMode = null,
    tools: []const []const u8 = &.{ "read_file", "write_file", "subagent" },
    integrations: []const []const u8 = &.{ "github_issue", "slack_post" },

    fn resolver(self: *LiveHost, children: *child_state.V2Children, root_id: []const u8, cache: *ProfileCache) Resolver {
        return .{
            .children = children,
            .root_id = root_id,
            .host = .{
                .context = self,
                .resolve_fn = resolve,
                .parent_permission_mode_fn = parentMode,
                .child_permission_mode_fn = ownMode,
                .base_fn = resolve,
            },
            .profiles = cache,
        };
    }

    fn resolve(raw: ?*anyopaque, alloc: Allocator, root_id: []const u8) HostResolveError!HostAuthority {
        const self: *const LiveHost = @ptrCast(@alignCast(raw.?));
        var servers = [_]mcp_access.ServerIdentity{
            .{ .name = @constCast("github") },
            .{ .name = @constCast("slack") },
        };
        var tools = [_]mcp_access.ToolIdentity{
            .{ .name = @constCast("github_issue"), .server_name = @constCast("github") },
            .{ .name = @constCast("slack_post"), .server_name = @constCast("slack") },
        };
        const view = mcp_access.View{
            .runtime_generation = 1,
            .owner_id = @constCast(root_id),
            .parent_id = @constCast(root_id),
            .servers = &servers,
            .tools = &tools,
        };
        return HostAuthority.captureWithPermissionStateAndMcpView(alloc, self.tools, self.integrations, .{}, &.{}, .{}, &view) catch
            return error.OutOfMemory;
    }

    fn parentMode(raw: ?*anyopaque, _: Allocator, _: []const u8) ?types.PermissionMode {
        const self: *const LiveHost = @ptrCast(@alignCast(raw.?));
        return self.parent_mode;
    }

    fn ownMode(raw: ?*anyopaque, _: []const u8) ?types.PermissionMode {
        const self: *const LiveHost = @ptrCast(@alignCast(raw.?));
        return self.own_mode;
    }
};
