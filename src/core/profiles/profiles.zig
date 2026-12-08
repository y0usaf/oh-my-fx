const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const experiments = @import("../config/experiments.zig");
const build_options = @import("build_options");
const debug_trace = @import("../shared/debug_trace.zig");
const toolbox = @import("../tooling/toolbox.zig");
const types = @import("../shared/types.zig");
const durable_model = @import("../shared/durable_model.zig");
const io_mod = @import("../shared/io.zig");
const pathing = @import("../workspace/pathing.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const sort_utils = @import("../shared/sort_utils.zig");
const mods_mod = if (build_options.libfx) struct {} else @import("../mods/mods.zig");

const Allocator = std.mem.Allocator;

pub const max_name_bytes = 64;
pub const max_settings_bytes = 64 * 1024;
pub const max_prompt_bytes = 256 * 1024;
pub const max_list_entry_bytes = 256;

pub const settings_file_name = "profile.json";
pub const prompt_file_name = "prompt.md";
pub const main_name = "main";
pub const agent_name = "agent";

const wildcard = "*";

pub const Source = enum { home, mod, project, builtin };
pub const Role = enum { main, subagent };
pub const PromptMode = enum { append, replace };

pub const IgnoredReason = enum {
    unknown_key,
    project_cannot_set_permissions,
    mod_cannot_set_permissions,
};

pub const Ignored = struct {
    key: []const u8,
    reason: IgnoredReason,
};

pub const Profile = struct {
    name: []const u8,
    description: []const u8,
    source: Source,
    mod_name: ?[]const u8 = null,
    model: ?[]const u8 = null,
    effort: ?types.ReasoningEffort = null,
    permission_mode: ?types.PermissionMode = null,
    tools: ?[]const []const u8 = null,
    mcp_servers: ?[]const []const u8 = null,
    prompt: []const u8 = "",
    prompt_mode: PromptMode = .append,
    ignored: []const Ignored = &.{},
};

pub const Entry = struct {
    name: []const u8,
    description: []const u8,
    source: Source,
    mod_name: ?[]const u8 = null,
    model: ?[]const u8 = null,
    effort: ?types.ReasoningEffort = null,
    tools: ?[]const []const u8 = null,
};

pub const ParseError = error{ OutOfMemory, InvalidProfile };
pub const LoadError = error{ OutOfMemory, InvalidProfile, ProfileNotFound, ReadFailed };

pub const ModRoot = struct {
    mod_name: []const u8,
    dir: []const u8,
    within: ?[]const u8 = null,
};

pub const ModClash = struct {
    name: []u8,
    mods: [][]u8,

    pub fn deinit(self: *ModClash, alloc: Allocator) void {
        alloc.free(self.name);
        for (self.mods) |m| alloc.free(m);
        alloc.free(self.mods);
        self.* = .{ .name = &.{}, .mods = &.{} };
    }
};

pub const Roots = struct {
    home: ?[]const u8 = null,
    mods_dir: ?[]const u8 = null,
    mod_roots: ?[]const ModRoot = null,
    project: ?[]const u8 = null,
    repository: ?[]const u8 = null,

    pub fn init(arena: Allocator, home: ?[]const u8, workspace_root: ?[]const u8) !Roots {
        return .{
            .home = if (home) |path| try profile_paths.agentsDir(arena, path) else null,
            .mods_dir = if (comptime build_options.libfx)
                null
            else if (!experiments.on(.mods))
                null
            else if (home) |path|
                try profile_paths.modsDir(arena, path)
            else
                null,
            .project = if (workspace_root) |root|
                try std.Io.Dir.path.join(arena, &.{ root, profile_paths.root_dir_name, profile_paths.agents_dir_name })
            else
                null,
            .repository = workspace_root,
        };
    }

    fn fileRoot(self: Roots, source: Source, dir: []const u8) ?[]const u8 {
        return switch (source) {
            .project => self.repository orelse dir,
            .mod => dir,
            .home, .builtin => null,
        };
    }
};

pub const Held = struct {
    arena: ?std.heap.ArenaAllocator = null,
    profile: Profile = builtin(main_name).?,
    system_prompt: ?[]const u8 = null,

    pub fn replace(
        self: *Held,
        alloc: Allocator,
        roots_home: ?[]const u8,
        workspace_root: ?[]const u8,
        name: []const u8,
        base_prompt: []const u8,
        failure: *?[]u8,
    ) LoadError!void {
        var next = std.heap.ArenaAllocator.init(alloc);
        errdefer next.deinit();
        const arena = next.allocator();
        const roots = try Roots.init(arena, roots_home, workspace_root);
        var message: ?[]const u8 = null;
        const profile = load_profile: {
            break :load_profile load(arena, roots, name, &message) catch |err| {
                if (message) |text| failure.* = alloc.dupe(u8, text) catch null;
                return err;
            };
        };
        const prompt = try systemPrompt(arena, &profile, base_prompt);
        self.deinit();
        self.* = .{
            .arena = next,
            .profile = profile,
            .system_prompt = if (prompt.ptr == base_prompt.ptr) null else prompt,
        };
    }

    pub fn deinit(self: *Held) void {
        if (self.arena) |*arena| arena.deinit();
        self.* = .{};
    }
};

pub fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > max_name_bytes) return false;
    for (name) |byte| switch (byte) {
        'a'...'z', '0'...'9', '-', '_' => {},
        else => return false,
    };
    return true;
}

pub fn builtin(name: []const u8) ?Profile {
    if (std.mem.eql(u8, name, main_name)) return .{
        .name = main_name,
        .description = "fx itself, with every tool",
        .source = .builtin,
    };
    if (std.mem.eql(u8, name, agent_name)) return .{
        .name = agent_name,
        .description = "A copy of the agent that starts it",
        .source = .builtin,
    };
    return null;
}

pub fn parse(
    arena: Allocator,
    name: []const u8,
    source: Source,
    settings_json: []const u8,
    prompt: []const u8,
    failure: *?[]const u8,
) ParseError!Profile {
    if (!validName(name)) return fail(arena, failure, "profile name '{s}' must use lowercase letters, digits, '-', or '_'", .{name});
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena, settings_json, .{}) catch
        return fail(arena, failure, "profile '{s}': {s} is not valid JSON", .{ name, settings_file_name });
    if (root != .object) return fail(arena, failure, "profile '{s}': {s} must be a JSON object", .{ name, settings_file_name });

    var profile: Profile = .{ .name = name, .description = "", .source = source, .prompt = prompt };
    var ignored: std.ArrayList(Ignored) = .empty;
    var it = root.object.iterator();
    while (it.next()) |entry| {
        const key = entry.key_ptr.*;
        const value = entry.value_ptr.*;
        if (std.mem.eql(u8, key, "description")) {
            profile.description = try stringField(arena, failure, name, key, value);
        } else if (std.mem.eql(u8, key, "model")) {
            const raw = try stringField(arena, failure, name, key, value);
            durable_model.validate(raw) catch
                return fail(arena, failure, "profile '{s}': model must be 1 to {d} bytes of valid text with no control character and no space at either end", .{ name, durable_model.max_bytes });
            profile.model = raw;
        } else if (std.mem.eql(u8, key, "effort")) {
            const raw = try stringField(arena, failure, name, key, value);
            profile.effort = types.ReasoningEffort.parse(raw) orelse
                return fail(arena, failure, "profile '{s}': unknown effort '{s}'", .{ name, raw });
        } else if (std.mem.eql(u8, key, "permission_mode")) {
            if (source == .project) {
                try ignored.append(arena, .{ .key = key, .reason = .project_cannot_set_permissions });
                continue;
            }
            if (source == .mod) {
                try ignored.append(arena, .{ .key = key, .reason = .mod_cannot_set_permissions });
                continue;
            }
            const raw = try stringField(arena, failure, name, key, value);
            profile.permission_mode = types.PermissionMode.parse(raw) orelse
                return fail(arena, failure, "profile '{s}': unknown permission_mode '{s}'", .{ name, raw });
        } else if (std.mem.eql(u8, key, "tools")) {
            profile.tools = try nameList(arena, failure, name, key, value);
        } else if (std.mem.eql(u8, key, "mcp_servers")) {
            profile.mcp_servers = try nameList(arena, failure, name, key, value);
        } else if (std.mem.eql(u8, key, "prompt")) {
            const raw = try stringField(arena, failure, name, key, value);
            profile.prompt_mode = std.meta.stringToEnum(PromptMode, raw) orelse
                return fail(arena, failure, "profile '{s}': prompt must be 'append' or 'replace'", .{name});
        } else {
            try ignored.append(arena, .{ .key = key, .reason = .unknown_key });
        }
    }
    if (profile.description.len == 0) return fail(arena, failure, "profile '{s}' needs a description", .{name});
    profile.ignored = ignored.items;
    return profile;
}

pub fn allowsTool(profile: *const Profile, tool: []const u8, behind: []const []const u8) bool {
    const tools = profile.tools orelse return true;
    if (listAllows(tools, tool, false)) return true;
    if (toolbox.isCall(tool)) {
        if (listDenies(tools, toolbox.tool_name)) return false;
        for (toolbox.replaced) |name| if (listAllows(tools, name, false)) return true;
        for (behind) |name| if (listAllows(tools, name, false)) return true;
    }
    if (toolbox.isReplaced(tool)) return !listDenies(tools, tool) and listAllows(tools, toolbox.tool_name, false);
    return false;
}

fn listDenies(entries: []const []const u8, name: []const u8) bool {
    for (entries) |entry| {
        if (entry.len > 1 and entry[0] == '!' and std.mem.eql(u8, entry[1..], name)) return true;
    }
    return false;
}

pub fn allowsMcpServer(profile: *const Profile, server: []const u8) bool {
    const servers = profile.mcp_servers orelse return true;
    return listAllows(servers, server, false);
}

pub fn setsTools(profile: *const Profile) bool {
    return profile.tools != null;
}

pub fn setsMcpServers(profile: *const Profile) bool {
    return profile.mcp_servers != null;
}

pub fn permissionMode(profile: *const Profile, parent: types.PermissionMode) types.PermissionMode {
    return profile.permission_mode orelse parent;
}

pub fn systemPrompt(arena: Allocator, profile: *const Profile, base: []const u8) ![]const u8 {
    const own = std.mem.trim(u8, profile.prompt, " \t\r\n");
    if (own.len == 0) return base;
    return switch (profile.prompt_mode) {
        .replace => own,
        .append => try fmt_rt.allocPrint(arena, "{s}\n\n{s}", .{ base, own }),
    };
}

pub fn load(arena: Allocator, roots: Roots, name: []const u8, failure: *?[]const u8) LoadError!Profile {
    if (!validName(name)) return fail(arena, failure, "profile name '{s}' must use lowercase letters, digits, '-', or '_'", .{name});
    if (std.mem.eql(u8, name, main_name)) return builtin(main_name).?;
    const owned = try arena.dupe(u8, name);
    if (roots.home) |dir| if (try readProfile(arena, dir, owned, .home, roots.fileRoot(.home, dir), failure)) |profile| return profile;
    if (try loadFromConfiguredMods(arena, roots, owned, failure)) |profile| return profile;
    if (roots.project) |dir| if (try readProfile(arena, dir, owned, .project, roots.fileRoot(.project, dir), failure)) |profile| return profile;
    if (builtin(name)) |profile| return profile;
    const names = try listNames(arena, roots);
    failure.* = try fmt_rt.allocPrint(arena, "no profile named '{s}'. Profiles: {s}", .{ name, names });
    return error.ProfileNotFound;
}

pub fn loadFromMod(
    arena: Allocator,
    mods_dir: ?[]const u8,
    mod_name: []const u8,
    name: []const u8,
    failure: *?[]const u8,
) LoadError!Profile {
    if (comptime build_options.libfx) return error.ProfileNotFound;
    if (!validName(name)) return fail(arena, failure, "profile name '{s}' must use lowercase letters, digits, '-', or '_'", .{name});
    if (std.mem.eql(u8, name, main_name)) return builtin(main_name).?;
    const root_path = mods_dir orelse return error.ProfileNotFound;
    const Ctx = struct {
        arena: Allocator,
        mod_name: []const u8,
        name: []const u8,
        failure: *?[]const u8,
    };
    const Body = struct {
        fn run(ctx: Ctx, pinned: *const mods_mod.ModPins) anyerror!?Profile {
            traceModPinProblems("loadFromMod", pinned.problems);
            for (pinned.pins) |p| {
                if (!std.mem.eql(u8, p.name, ctx.mod_name)) continue;
                const agents_dir = try std.Io.Dir.path.join(ctx.arena, &.{ p.path, profile_paths.agents_dir_name });
                const owned = try ctx.arena.dupe(u8, ctx.name);
                var loaded = (try readProfile(ctx.arena, agents_dir, owned, .mod, p.path, ctx.failure)) orelse return null;
                loaded.mod_name = try ctx.arena.dupe(u8, p.name);
                return loaded;
            }
            return null;
        }
    };
    const result = mods_mod.withPinnedMods(arena, root_path, Ctx{
        .arena = arena,
        .mod_name = mod_name,
        .name = name,
        .failure = failure,
    }, ?Profile, Body.run) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidProfile => return error.InvalidProfile,
        error.ReadFailed => return error.ReadFailed,
        else => {
            debug_trace.logf("profile", "mod_pins_load_failed op=loadFromMod mod={s} err={s}", .{ mod_name, @errorName(err) });
            return error.ProfileNotFound;
        },
    };
    return result orelse error.ProfileNotFound;
}

fn loadFromConfiguredMods(arena: Allocator, roots: Roots, owned_name: []const u8, failure: *?[]const u8) LoadError!?Profile {
    if (comptime build_options.libfx) return null;
    if (roots.mod_roots) |mod_roots| {
        return loadFromModRoots(arena, mod_roots, owned_name, failure);
    }
    const root_path = roots.mods_dir orelse return null;
    const Ctx = struct {
        arena: Allocator,
        name: []const u8,
        failure: *?[]const u8,
    };
    const Body = struct {
        fn run(ctx: Ctx, pinned: *const mods_mod.ModPins) anyerror!?Profile {
            traceModPinProblems("load", pinned.problems);
            var mod_roots = try pinned.roots(ctx.arena, .agents);
            defer mod_roots.deinit(ctx.arena);
            const adapted = try modRootsFromPinned(ctx.arena, mod_roots.items);
            return try loadFromModRoots(ctx.arena, adapted, ctx.name, ctx.failure);
        }
    };
    return mods_mod.withPinnedMods(arena, root_path, Ctx{
        .arena = arena,
        .name = owned_name,
        .failure = failure,
    }, ?Profile, Body.run) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidProfile => return error.InvalidProfile,
        error.ReadFailed => return error.ReadFailed,
        else => {
            debug_trace.logf("profile", "mod_pins_load_failed op=load err={s}", .{@errorName(err)});
            return null;
        },
    };
}

fn modRootsFromPinned(arena: Allocator, items: []const mods_mod.ModRoot) Allocator.Error![]ModRoot {
    const out = try arena.alloc(ModRoot, items.len);
    for (items, out) |item, *slot| {
        slot.* = .{
            .mod_name = item.mod_name,
            .dir = item.path,
            .within = std.Io.Dir.path.dirname(item.path) orelse item.path,
        };
    }
    return out;
}

fn loadFromModRoots(arena: Allocator, mod_roots: []const ModRoot, owned_name: []const u8, failure: *?[]const u8) LoadError!?Profile {
    var matches: std.ArrayList(ModRoot) = .empty;
    for (mod_roots) |root| {
        if (try hasProfileSettings(arena, root.dir, owned_name)) {
            try matches.append(arena, root);
        }
    }
    if (matches.items.len == 0) return null;
    if (matches.items.len >= 2) {
        var mod_names: std.ArrayList(u8) = .empty;
        for (matches.items, 0..) |m, index| {
            if (index > 0) try mod_names.appendSlice(arena, ", ");
            try mod_names.appendSlice(arena, m.mod_name);
        }
        return fail(arena, failure, "profile '{s}' is defined by multiple mods ({s}); remove or disable one", .{ owned_name, mod_names.items });
    }
    const matched = matches.items[0];
    var loaded = (try readProfile(arena, matched.dir, owned_name, .mod, matched.within orelse matched.dir, failure)) orelse return null;
    loaded.mod_name = try arena.dupe(u8, matched.mod_name);
    return loaded;
}

fn hasProfileSettings(arena: Allocator, dir_path: []const u8, name: []const u8) Allocator.Error!bool {
    const settings_path = try std.Io.Dir.path.join(arena, &.{ dir_path, name, settings_file_name });
    _ = std.Io.Dir.cwd().statFile(io_mod.getIo(), settings_path, .{}) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return false,
        else => return true,
    };
    return true;
}

fn traceModPinProblems(op: []const u8, problems: []const []u8) void {
    if (!debug_trace.isScopeEnabled("profile")) return;
    for (problems) |problem| {
        debug_trace.logf("profile", "mod_pin_skipped op={s} problem={s}", .{ op, problem });
    }
}

const ListBounds = struct {
    scratch: *std.heap.ArenaAllocator,
    visited: usize = 0,
    budget: usize = max_completion_settings_bytes,
    limited: bool = false,

    fn consumeEntry(self: *ListBounds) bool {
        self.visited += 1;
        if (self.visited > max_completion_dir_entries) {
            self.limited = true;
            return false;
        }
        return true;
    }
};

const ListScanner = struct {
    alloc: Allocator,
    scan_arena: Allocator,
    io: std.Io,
    entries: *std.ArrayList(Entry),
    clashed_mod_names: *std.ArrayList([]const u8),
    bounds: ?*ListBounds,

    noinline fn scanDir(
        self: *ListScanner,
        dir_path: []const u8,
        source: Source,
        within: ?[]const u8,
    ) Allocator.Error!void {
        var dir = std.Io.Dir.openDirAbsolute(self.io, dir_path, .{ .iterate = true }) catch return;
        defer dir.close(self.io);
        var it = dir.iterate();
        while (it.next(self.io) catch {
            if (self.bounds) |b| b.limited = true;
            return;
        }) |item| {
            if (self.bounds) |b| if (!b.consumeEntry()) return;
            if (item.kind != .directory or !validName(item.name)) continue;
            if (std.mem.eql(u8, item.name, main_name)) continue;
            if (hasEntry(self.entries.items, item.name) or hasName(self.clashed_mod_names.items, item.name)) continue;

            const loaded = try self.readEntry(dir_path, item.name, source, null, within);
            switch (loaded) {
                .stop => return,
                .skip => {},
                .entry => |entry| {
                    errdefer if (self.bounds != null) freeEntry(self.alloc, entry);
                    try self.entries.append(self.alloc, entry);
                },
            }
        }
    }

    noinline fn scanMods(self: *ListScanner, roots: Roots) Allocator.Error!void {
        if (comptime build_options.libfx) return;
        if (roots.mod_roots) |mod_roots| {
            try self.scanModRoots(mod_roots);
            return;
        }
        const root_path = roots.mods_dir orelse return;
        const op = if (self.bounds != null) "listForCompletion" else "list";
        const Ctx = struct {
            scanner: *ListScanner,
            op: []const u8,
        };
        const Body = struct {
            fn run(ctx: Ctx, pinned: *const mods_mod.ModPins) anyerror!void {
                traceModPinProblems(ctx.op, pinned.problems);
                var mod_roots = try pinned.roots(ctx.scanner.scan_arena, .agents);
                defer mod_roots.deinit(ctx.scanner.scan_arena);
                const adapted = try modRootsFromPinned(ctx.scanner.scan_arena, mod_roots.items);
                try ctx.scanner.scanModRoots(adapted);
            }
        };
        mods_mod.withPinnedMods(self.scan_arena, root_path, Ctx{
            .scanner = self,
            .op = op,
        }, void, Body.run) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => debug_trace.logf("profile", "mod_pins_load_failed op={s} err={s}", .{ op, @errorName(err) }),
        };
    }

    noinline fn scanModRoots(self: *ListScanner, mod_roots: []const ModRoot) Allocator.Error!void {
        const SeenMod = struct {
            name: []const u8,
            entry_index: ?usize,
            clashed: bool = false,
        };
        var seen: std.ArrayList(SeenMod) = .empty;
        var mod_entries: std.ArrayList(Entry) = .empty;
        errdefer if (self.bounds != null) {
            freeEntries(self.alloc, mod_entries.items);
            mod_entries.deinit(self.alloc);
        };

        scan: for (mod_roots) |mod_root| {
            var dir = std.Io.Dir.openDirAbsolute(self.io, mod_root.dir, .{ .iterate = true }) catch continue;
            defer dir.close(self.io);
            var it = dir.iterate();
            while (it.next(self.io) catch {
                if (self.bounds) |b| {
                    b.limited = true;
                    break :scan;
                }
                continue :scan;
            }) |item| {
                if (self.bounds) |b| if (!b.consumeEntry()) break :scan;
                if (item.kind != .directory or !validName(item.name)) continue;
                if (std.mem.eql(u8, item.name, main_name)) continue;
                if (hasEntry(self.entries.items, item.name)) continue;
                if (!(try hasProfileSettings(self.scan_arena, mod_root.dir, item.name))) continue;

                var existing_idx: ?usize = null;
                for (seen.items, 0..) |s, idx| {
                    if (std.mem.eql(u8, s.name, item.name)) {
                        existing_idx = idx;
                        break;
                    }
                }
                if (existing_idx) |idx| {
                    if (!seen.items[idx].clashed) {
                        seen.items[idx].clashed = true;
                        try self.clashed_mod_names.append(self.scan_arena, seen.items[idx].name);
                    }
                    continue;
                }

                const owned_name = try self.scan_arena.dupe(u8, item.name);
                const within = mod_root.within orelse mod_root.dir;
                const loaded = try self.readEntry(mod_root.dir, owned_name, .mod, mod_root.mod_name, within);
                switch (loaded) {
                    .stop => break :scan,
                    .skip => try seen.append(self.scan_arena, .{ .name = owned_name, .entry_index = null }),
                    .entry => |entry| {
                        errdefer if (self.bounds != null) freeEntry(self.alloc, entry);
                        try mod_entries.ensureUnusedCapacity(self.alloc, 1);
                        try seen.ensureUnusedCapacity(self.scan_arena, 1);
                        const entry_idx = mod_entries.items.len;
                        mod_entries.appendAssumeCapacity(entry);
                        seen.appendAssumeCapacity(.{ .name = owned_name, .entry_index = entry_idx });
                    },
                }
            }
        }

        try self.entries.ensureUnusedCapacity(self.alloc, mod_entries.items.len);
        for (mod_entries.items, 0..) |entry, idx| {
            const keep = for (seen.items) |s| {
                if (s.entry_index == idx) break !s.clashed;
            } else false;
            if (keep) {
                self.entries.appendAssumeCapacity(entry);
            } else if (self.bounds != null) {
                freeEntry(self.alloc, entry);
            }
        }
        if (self.bounds != null) mod_entries.deinit(self.alloc);
    }

    const ReadResult = union(enum) {
        stop,
        skip,
        entry: Entry,
    };

    noinline fn readEntry(
        self: *ListScanner,
        dir_path: []const u8,
        name: []const u8,
        source: Source,
        mod_name: ?[]const u8,
        within: ?[]const u8,
    ) Allocator.Error!ReadResult {
        if (self.bounds) |b| {
            _ = b.scratch.reset(.retain_capacity);
            const read = try readCompletionProfile(b.scratch.allocator(), dir_path, name, source, within, b.budget);
            b.budget -= read.bytes;
            return switch (read.outcome) {
                .missing, .invalid => .skip,
                .too_large => blk: {
                    b.limited = true;
                    break :blk .skip;
                },
                .over_budget => blk: {
                    b.limited = true;
                    break :blk .stop;
                },
                .loaded => |profile| blk: {
                    var copy = profile;
                    copy.mod_name = mod_name;
                    break :blk .{ .entry = try cloneEntry(self.alloc, copy) };
                },
            };
        }
        const owned_name = try self.scan_arena.dupe(u8, name);
        var failure: ?[]const u8 = null;
        const profile = (readProfile(self.scan_arena, dir_path, owned_name, source, within, &failure) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return .skip,
        }) orelse return .skip;
        return .{ .entry = .{
            .name = profile.name,
            .description = profile.description,
            .source = profile.source,
            .mod_name = if (mod_name) |m| try self.scan_arena.dupe(u8, m) else null,
            .model = profile.model,
            .effort = profile.effort,
            .tools = profile.tools,
        } };
    }
};

pub fn list(arena: Allocator, roots: Roots) ![]Entry {
    var entries: std.ArrayList(Entry) = .empty;
    var clashed_mod_names: std.ArrayList([]const u8) = .empty;
    var scanner: ListScanner = .{
        .alloc = arena,
        .scan_arena = arena,
        .io = io_mod.getIo(),
        .entries = &entries,
        .clashed_mod_names = &clashed_mod_names,
        .bounds = null,
    };
    if (roots.home) |dir_path| try scanner.scanDir(dir_path, .home, roots.fileRoot(.home, dir_path));
    try scanner.scanMods(roots);
    if (roots.project) |dir_path| try scanner.scanDir(dir_path, .project, roots.fileRoot(.project, dir_path));
    for ([_][]const u8{ main_name, agent_name }) |name| {
        if (hasEntry(entries.items, name) or hasName(clashed_mod_names.items, name)) continue;
        const profile = builtin(name).?;
        try entries.append(arena, .{ .name = profile.name, .description = profile.description, .source = .builtin, .model = profile.model, .effort = profile.effort, .tools = profile.tools });
    }
    sort_utils.sort(Entry, entries.items, {}, entryLessThan);
    return entries.items;
}

fn listNames(arena: Allocator, roots: Roots) ![]const u8 {
    const entries = try list(arena, roots);
    var out: std.ArrayList(u8) = .empty;
    for (entries, 0..) |entry, index| {
        if (index > 0) try out.appendSlice(arena, ", ");
        try out.appendSlice(arena, entry.name);
    }
    return out.items;
}

fn hasEntry(entries: []const Entry, name: []const u8) bool {
    for (entries) |entry| if (std.mem.eql(u8, entry.name, name)) return true;
    return false;
}

fn hasName(names: []const []const u8, target: []const u8) bool {
    for (names) |name| if (std.mem.eql(u8, name, target)) return true;
    return false;
}

fn entryLessThan(_: void, a: Entry, b: Entry) bool {
    return std.mem.lessThan(u8, a.name, b.name);
}

const max_completion_dir_entries = 128;
const max_completion_settings_bytes = 1024 * 1024;

pub const CompletionList = struct {
    entries: []Entry,
    limited: bool,

    pub fn deinit(self: CompletionList, alloc: Allocator) void {
        freeEntries(alloc, self.entries);
        alloc.free(self.entries);
    }
};

pub fn listForCompletion(alloc: Allocator, roots: Roots) Allocator.Error!CompletionList {
    var entries: std.ArrayList(Entry) = .empty;
    errdefer {
        freeEntries(alloc, entries.items);
        entries.deinit(alloc);
    }
    var scan_arena_state = std.heap.ArenaAllocator.init(alloc);
    defer scan_arena_state.deinit();
    const scan_arena = scan_arena_state.allocator();
    var scratch_state = std.heap.ArenaAllocator.init(alloc);
    defer scratch_state.deinit();
    var bounds: ListBounds = .{ .scratch = &scratch_state };
    var clashed_mod_names: std.ArrayList([]const u8) = .empty;
    var scanner: ListScanner = .{
        .alloc = alloc,
        .scan_arena = scan_arena,
        .io = io_mod.getIo(),
        .entries = &entries,
        .clashed_mod_names = &clashed_mod_names,
        .bounds = &bounds,
    };

    if (roots.home) |dir_path| try scanner.scanDir(dir_path, .home, roots.fileRoot(.home, dir_path));
    if (!bounds.limited) try scanner.scanMods(roots);
    if (!bounds.limited) {
        if (roots.project) |dir_path| try scanner.scanDir(dir_path, .project, roots.fileRoot(.project, dir_path));
    }
    for ([_][]const u8{ main_name, agent_name }) |name| {
        if (hasEntry(entries.items, name) or hasName(clashed_mod_names.items, name)) continue;
        try entries.ensureUnusedCapacity(alloc, 1);
        entries.appendAssumeCapacity(try cloneEntry(alloc, builtin(name).?));
    }
    sort_utils.sort(Entry, entries.items, {}, entryLessThan);
    return .{ .entries = try entries.toOwnedSlice(alloc), .limited = bounds.limited };
}

const CompletionRead = struct {
    bytes: usize = 0,
    outcome: union(enum) {
        missing,
        invalid,
        too_large,
        over_budget,
        loaded: Profile,
    },
};

fn readCompletionProfile(
    scratch: Allocator,
    dir: []const u8,
    name: []const u8,
    source: Source,
    within: ?[]const u8,
    budget: usize,
) Allocator.Error!CompletionRead {
    const limit = @min(max_settings_bytes, budget);
    if (limit == 0) return .{ .outcome = .over_budget };
    const settings_path = try std.Io.Dir.path.join(scratch, &.{ dir, name, settings_file_name });
    const settings = readFile(scratch, settings_path, limit, within) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.FileNotFound => .{ .outcome = .missing },
        error.StreamTooLong => .{
            .bytes = limit,
            .outcome = if (limit < max_settings_bytes) .over_budget else .too_large,
        },
        else => .{ .outcome = .invalid },
    };
    var failure: ?[]const u8 = null;
    const profile = parse(scratch, name, source, settings, "", &failure) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.InvalidProfile => .{ .bytes = settings.len, .outcome = .invalid },
    };
    return .{ .bytes = settings.len, .outcome = .{ .loaded = profile } };
}

fn cloneEntry(alloc: Allocator, profile: Profile) Allocator.Error!Entry {
    const name = try alloc.dupe(u8, profile.name);
    errdefer alloc.free(name);
    const description = try alloc.dupe(u8, profile.description);
    errdefer alloc.free(description);
    const mod_name = if (profile.mod_name) |text| try alloc.dupe(u8, text) else null;
    errdefer if (mod_name) |text| alloc.free(text);
    const model = if (profile.model) |text| try alloc.dupe(u8, text) else null;
    errdefer if (model) |text| alloc.free(text);
    const tools = if (profile.tools) |names| try cloneNames(alloc, names) else null;
    return .{
        .name = name,
        .description = description,
        .source = profile.source,
        .mod_name = mod_name,
        .model = model,
        .effort = profile.effort,
        .tools = tools,
    };
}

pub fn cloneNames(alloc: Allocator, names: []const []const u8) Allocator.Error![]const []const u8 {
    const out = try alloc.alloc([]const u8, names.len);
    var done: usize = 0;
    errdefer {
        for (out[0..done]) |text| alloc.free(text);
        alloc.free(out);
    }
    for (names, out) |text, *slot| {
        slot.* = try alloc.dupe(u8, text);
        done += 1;
    }
    return out;
}

fn freeEntry(alloc: Allocator, entry: Entry) void {
    alloc.free(entry.name);
    alloc.free(entry.description);
    if (entry.mod_name) |text| alloc.free(text);
    if (entry.model) |text| alloc.free(text);
    if (entry.tools) |names| {
        for (names) |text| alloc.free(text);
        alloc.free(names);
    }
}

fn freeEntries(alloc: Allocator, entries: []const Entry) void {
    for (entries) |entry| freeEntry(alloc, entry);
}

pub fn findModClashes(alloc: Allocator, home: ?[]const u8) ![]ModClash {
    if (comptime build_options.libfx) return &.{};
    if (!experiments.on(.mods)) return &.{};
    const root_path = if (home) |h| try profile_paths.modsDir(alloc, h) else return &.{};
    defer alloc.free(root_path);
    const home_agents = if (home) |h| try profile_paths.agentsDir(alloc, h) else null;
    defer if (home_agents) |dir| alloc.free(dir);
    return findModClashesIn(alloc, home_agents, root_path);
}

pub fn findModClashesIn(alloc: Allocator, home_agents: ?[]const u8, mods_dir: []const u8) ![]ModClash {
    if (comptime build_options.libfx) return &.{};

    const Ctx = struct {
        alloc: Allocator,
        home_agents: ?[]const u8,
    };
    const Body = struct {
        fn run(ctx: Ctx, pinned: *const mods_mod.ModPins) anyerror![]ModClash {
            traceModPinProblems("findModClashes", pinned.problems);
            var scratch_state = std.heap.ArenaAllocator.init(ctx.alloc);
            defer scratch_state.deinit();
            const scratch = scratch_state.allocator();

            var mod_roots = try pinned.roots(scratch, .agents);
            defer mod_roots.deinit(scratch);

            const Seen = struct {
                name: []const u8,
                mods: std.ArrayList([]const u8),
            };
            var seen: std.ArrayList(Seen) = .empty;
            for (mod_roots.items) |mod_root| {
                var dir = std.Io.Dir.openDirAbsolute(io_mod.getIo(), mod_root.path, .{ .iterate = true }) catch continue;
                defer dir.close(io_mod.getIo());
                var it = dir.iterate();
                while (it.next(io_mod.getIo()) catch null) |item| {
                    if (item.kind != .directory or !validName(item.name)) continue;
                    if (std.mem.eql(u8, item.name, main_name)) continue;
                    if (!(try hasProfileSettings(scratch, mod_root.path, item.name))) continue;
                    if (ctx.home_agents) |h_dir| {
                        if (try hasProfileSettings(scratch, h_dir, item.name)) continue;
                    }
                    var slot: ?*Seen = null;
                    for (seen.items) |*s| {
                        if (std.mem.eql(u8, s.name, item.name)) {
                            slot = s;
                            break;
                        }
                    }
                    if (slot) |s| {
                        try s.mods.append(scratch, mod_root.mod_name);
                    } else {
                        var list_mods: std.ArrayList([]const u8) = .empty;
                        try list_mods.append(scratch, mod_root.mod_name);
                        try seen.append(scratch, .{
                            .name = try scratch.dupe(u8, item.name),
                            .mods = list_mods,
                        });
                    }
                }
            }

            var out: std.ArrayList(ModClash) = .empty;
            errdefer {
                for (out.items) |*c| c.deinit(ctx.alloc);
                out.deinit(ctx.alloc);
            }
            for (seen.items) |s| {
                if (s.mods.items.len < 2) continue;
                const name_copy = try ctx.alloc.dupe(u8, s.name);
                errdefer ctx.alloc.free(name_copy);
                const mods_copy = try ctx.alloc.alloc([]u8, s.mods.items.len);
                var filled: usize = 0;
                errdefer {
                    for (mods_copy[0..filled]) |m| ctx.alloc.free(m);
                    ctx.alloc.free(mods_copy);
                }
                for (s.mods.items, mods_copy) |m, *dst| {
                    dst.* = try ctx.alloc.dupe(u8, m);
                    filled += 1;
                }
                try out.append(ctx.alloc, .{ .name = name_copy, .mods = mods_copy });
            }
            sort_utils.sort(ModClash, out.items, {}, struct {
                fn lessThan(_: void, a: ModClash, b: ModClash) bool {
                    return std.mem.lessThan(u8, a.name, b.name);
                }
            }.lessThan);
            return try out.toOwnedSlice(ctx.alloc);
        }
    };
    return mods_mod.withPinnedMods(alloc, mods_dir, Ctx{
        .alloc = alloc,
        .home_agents = home_agents,
    }, []ModClash, Body.run) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            debug_trace.logf("profile", "mod_pins_load_failed op=findModClashes err={s}", .{@errorName(err)});
            return &.{};
        },
    };
}

fn readProfile(
    arena: Allocator,
    dir: []const u8,
    name: []const u8,
    source: Source,
    within: ?[]const u8,
    failure: *?[]const u8,
) LoadError!?Profile {
    const settings_path = try std.Io.Dir.path.join(arena, &.{ dir, name, settings_file_name });
    const settings = readFile(arena, settings_path, max_settings_bytes, within) catch |err| switch (err) {
        error.FileNotFound => return null,
        error.OutOfMemory => return error.OutOfMemory,
        else => return fail(arena, failure, "profile '{s}': cannot read {s}: {s}", .{ name, settings_path, try readFailure(arena, err, max_settings_bytes, source) }),
    };
    const prompt_path = try std.Io.Dir.path.join(arena, &.{ dir, name, prompt_file_name });
    const prompt = readFile(arena, prompt_path, max_prompt_bytes, within) catch |err| switch (err) {
        error.FileNotFound => "",
        error.OutOfMemory => return error.OutOfMemory,
        else => return fail(arena, failure, "profile '{s}': cannot read {s}: {s}", .{ name, prompt_path, try readFailure(arena, err, max_prompt_bytes, source) }),
    };
    return parse(arena, name, source, settings, prompt, failure) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.InvalidProfile => error.InvalidProfile,
    };
}

fn readFailure(arena: Allocator, err: anyerror, max_bytes: usize, source: Source) Allocator.Error![]const u8 {
    return switch (err) {
        error.StreamTooLong => if (max_bytes == max_prompt_bytes)
            "it is larger than the 256 KiB a profile file may hold"
        else
            "it is larger than the 64 KiB a profile file may hold",
        error.AccessDenied, error.PermissionDenied => "fx isn't allowed to read it",
        error.IsDir => "it is a folder, not a file",
        error.NotRegularFile => "it isn't a regular file",
        error.OutsideRepository => if (source == .mod)
            "it links outside the mod, and a mod's profile may read only its own files"
        else
            "it links outside the repository, and a repository's profile may read only its own files",
        else => try fmt_rt.allocPrint(arena, "the file couldn't be read ({s})", .{@errorName(err)}),
    };
}

fn readFile(arena: Allocator, path: []const u8, max_bytes: usize, within: ?[]const u8) ![]u8 {
    const io = io_mod.getIo();
    const target = try io_mod.realpathAlloc(arena, path);
    if (within) |root_path| {
        const root = try io_mod.realpathAlloc(arena, root_path);
        if (!pathing.pathInside(root, target)) return error.OutsideRepository;
    }
    const stat = try statProfileFile(target);
    switch (stat.kind) {
        .file => {},
        .directory => return error.IsDir,
        else => return error.NotRegularFile,
    }
    var file = try std.Io.Dir.openFileAbsolute(io, target, .{ .allow_directory = false, .follow_symlinks = false });
    defer file.close(io);
    if ((try file.stat(io)).kind != .file) return error.NotRegularFile;
    return io_mod.readFileToEnd(arena, &file, max_bytes);
}

fn statProfileFile(target: []const u8) std.Io.Dir.StatFileError!std.Io.File.Stat {
    return io_mod.statFile(std.Io.Dir.cwd(), target, .{ .follow_symlinks = false });
}

pub fn writeTestFile(dir: std.Io.Dir, sub_path: []const u8, bytes: []const u8) !void {
    if (std.Io.Dir.path.dirname(sub_path)) |parent| try dir.createDirPath(io_mod.getIo(), parent);
    var file = try dir.createFile(io_mod.getIo(), sub_path, .{});
    defer file.close(io_mod.getIo());
    try file.writeStreamingAll(io_mod.getIo(), bytes);
}

fn listAllows(entries: []const []const u8, name: []const u8, wildcard_skips: bool) bool {
    var allowed = false;
    for (entries) |entry| {
        if (entry.len > 1 and entry[0] == '!') {
            if (std.mem.eql(u8, entry[1..], name)) return false;
        } else if (std.mem.eql(u8, entry, wildcard)) {
            if (!wildcard_skips) allowed = true;
        } else if (std.mem.eql(u8, entry, name)) {
            allowed = true;
        }
    }
    return allowed;
}

fn stringField(arena: Allocator, failure: *?[]const u8, name: []const u8, key: []const u8, value: std.json.Value) ParseError![]const u8 {
    if (value != .string or value.string.len == 0)
        return fail(arena, failure, "profile '{s}': {s} must be a non-empty string", .{ name, key });
    return value.string;
}

pub fn listEntry(value: std.json.Value) ?[]const u8 {
    if (value != .string or value.string.len == 0 or value.string.len > max_list_entry_bytes) return null;
    return value.string;
}

fn nameList(arena: Allocator, failure: *?[]const u8, name: []const u8, key: []const u8, value: std.json.Value) ParseError![]const []const u8 {
    if (value != .array) return fail(arena, failure, "profile '{s}': {s} must be a list of names", .{ name, key });
    const out = try arena.alloc([]const u8, value.array.items.len);
    for (value.array.items, out) |item, *slot| {
        slot.* = listEntry(item) orelse
            return fail(arena, failure, "profile '{s}': {s} must be a list of names", .{ name, key });
    }
    return out;
}

fn fail(arena: Allocator, failure: *?[]const u8, comptime fmt: []const u8, args: anytype) error{ OutOfMemory, InvalidProfile } {
    failure.* = try arena.print(fmt, args);
    return error.InvalidProfile;
}

const testing = std.testing;
