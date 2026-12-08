const std = @import("std");
const collections = @import("../shared/collections.zig");
const configured_provider = @import("../config/configured_provider.zig");
const io_mod = @import("../shared/io.zig");
const bounded_process = @import("../shared/bounded_process.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const text_utils = @import("../shared/text_utils.zig");

pub const manifest = @import("manifest.zig");
pub const mcp_config = @import("mcp_config.zig");
pub const mod_pins = @import("mod_pins.zig");
pub const pins = @import("pins.zig");
pub const source = @import("source.zig");
pub const store = @import("store.zig");

pub const Manifest = manifest.Manifest;
pub const ModPins = mod_pins.ModPins;
pub const ModRoot = mod_pins.ModRoot;
pub const ModRoots = mod_pins.ModRoots;
pub const RootKind = mod_pins.RootKind;
pub const Pin = pins.Pin;
pub const PinResult = pins.PinResult;
pub const PinOps = pins.Ops;
pub const Step = store.Step;
pub const Outcome = store.Outcome;
pub const Invalid = store.Invalid;
pub const Mod = store.Mod;
pub const Loaded = store.Loaded;
pub const ListedMod = store.ListedMod;
pub const ModProblem = store.ModProblem;
pub const Listing = store.Listing;
pub const Store = store.Store;
pub const Ops = store.Ops;
pub const default_lock_deadline_ms: u64 = store.default_lock_deadline_ms;

const locks_dir_name = ".locks";

pub fn realOps() Ops {
    return .{
        .io = io_mod.getIo(),
        .lock_deadline_ms = default_lock_deadline_ms,
        .acquire_lock = acquireRealModLock,
    };
}

pub fn realPinOps() PinOps {
    return .{
        .io = io_mod.getIo(),
        .lock_deadline_ms = default_lock_deadline_ms,
        .prepare_pins_dir = prepareRealPinsDir,
    };
}

pub fn realModPinsOps() ModPins.Ops {
    return .{
        .store_ops = realOps(),
        .pin_ops = realPinOps(),
    };
}

pub fn loadModPins(alloc: std.mem.Allocator, root_path: []const u8) !ModPins {
    return ModPins.load(alloc, root_path, realModPinsOps());
}

pub fn withPinnedMods(
    alloc: std.mem.Allocator,
    root_path: []const u8,
    ctx: anytype,
    comptime R: type,
    comptime body: fn (@TypeOf(ctx), *const ModPins) anyerror!R,
) !R {
    return mod_pins.withPinnedMods(alloc, root_path, realModPinsOps(), ctx, R, body);
}

pub fn pin(alloc: std.mem.Allocator, root_path: []const u8, name: []const u8) !PinResult {
    return pins.pin(alloc, root_path, name, realPinOps());
}

pub fn reloadPin(alloc: std.mem.Allocator, root_path: []const u8, name: []const u8, old_pin: *?Pin) !PinResult {
    return pins.reload(alloc, root_path, name, old_pin, realPinOps());
}

pub fn collect(root_path: []const u8, name: []const u8) !Outcome {
    return store.collect(realStore(root_path), name);
}

pub fn realStore(root_path: []const u8) Store {
    return .{
        .root_path = root_path,
        .ops = realOps(),
    };
}

pub fn add(alloc: std.mem.Allocator, root_path: []const u8, name: []const u8, source_dir: []const u8) !Outcome {
    return store.add(alloc, realStore(root_path), name, source_dir, null);
}

pub fn update(alloc: std.mem.Allocator, root_path: []const u8, name: []const u8, source_dir: []const u8) !Outcome {
    return store.update(alloc, realStore(root_path), name, source_dir, null);
}

pub fn readRecord(alloc: std.mem.Allocator, root_path: []const u8, name: []const u8) !?[]u8 {
    return store.readRecord(alloc, realStore(root_path), name);
}

pub fn setOn(alloc: std.mem.Allocator, root_path: []const u8, name: []const u8, on: bool) !Outcome {
    return store.setOn(alloc, realStore(root_path), name, on);
}

pub fn remove(alloc: std.mem.Allocator, root_path: []const u8, name: []const u8) !Outcome {
    return store.remove(alloc, realStore(root_path), name);
}

pub fn load(alloc: std.mem.Allocator, root_path: []const u8, name: []const u8) !Loaded {
    return store.load(alloc, realStore(root_path), name);
}

pub fn list(alloc: std.mem.Allocator, root_path: []const u8) !Listing {
    return store.list(alloc, realStore(root_path));
}

pub const Installed = struct {
    name: []const u8,
    version: []const u8,
    source: []const u8,
    commit: ?[]const u8,
};

pub const InstallResult = union(enum) {
    installed: Installed,
    not_a_folder: []const u8,
    source_invalid: source.Problem,
    fetch_failed: source.Failed,
    no_manifest,
    not_regular_manifest,
    bad_manifest: manifest.DecodeError,
    refused: store.Outcome,
};

pub const Updated = struct {
    old_commit: ?[]const u8,
    new_commit: []const u8,
};

pub const RefreshResult = union(enum) {
    not_installed,
    bad_mod,
    no_record,
    bad_record,
    pinned: []const u8,
    up_to_date: []const u8,
    updated: Updated,
    folder_copied,
    source_missing: []const u8,
    fetch_failed: source.Failed,
    refused: store.Outcome,
};

pub const PreparedUpdate = struct {
    name: []const u8,
    is_git: bool,
    old_commit: ?[]const u8 = null,
    new_commit: ?[]const u8 = null,
    files_changed: bool = true,
    old_providers: ?configured_provider.Registry = null,
    old_mcp: std.ArrayList(mcp_config.McpServerConfig) = .empty,
    new_mcp: std.ArrayList(mcp_config.McpServerConfig) = .empty,
    install: PreparedInstall,

    pub fn discard(self: *PreparedUpdate, alloc: std.mem.Allocator) void {
        if (self.old_providers) |*reg| reg.deinit(alloc);
        mcp_config.deinitConfigs(alloc, &self.old_mcp);
        mcp_config.deinitConfigs(alloc, &self.new_mcp);
        self.install.discard(alloc);
        self.* = undefined;
    }
};

pub const PrepareUpdateResult = union(enum) {
    prepared: PreparedUpdate,
    not_installed,
    bad_mod,
    no_record,
    bad_record,
    pinned: []const u8,
    up_to_date: []const u8,
    source_missing: []const u8,
    fetch_failed: source.Failed,
    no_manifest,
    not_regular_manifest,
    bad_manifest: manifest.DecodeError,
    bad_providers: struct {
        path: []const u8,
        err: anyerror,
    },
    bad_mcp: struct {
        server: []const u8,
        reason: []const u8,
    },
    refused: store.Outcome,
};

pub const PreparedInstall = struct {
    manifest: manifest.Manifest,
    providers: ?configured_provider.Registry = null,
    dir: []const u8,
    source: []const u8,
    commit: ?[]const u8,
    record: []const u8,
    temp_to_discard: ?[]const u8 = null,
    arena: *std.heap.ArenaAllocator,

    pub fn discard(self: *PreparedInstall, alloc: std.mem.Allocator) void {
        if (self.temp_to_discard) |temp| source.discard(io_mod.getIo(), temp);
        if (self.providers) |*reg| reg.deinit(alloc);
        self.arena.deinit();
        alloc.destroy(self.arena);
        self.* = undefined;
    }
};

pub const PrepareResult = union(enum) {
    prepared: PreparedInstall,
    not_a_folder: []const u8,
    source_invalid: source.Problem,
    fetch_failed: source.Failed,
    no_manifest,
    not_regular_manifest,
    bad_manifest: manifest.DecodeError,
    bad_providers: struct {
        path: []const u8,
        err: anyerror,
    },
    bad_mcp: struct {
        server: []const u8,
        reason: []const u8,
    },
};

pub fn prepareInstall(
    alloc: std.mem.Allocator,
    root_path: []const u8,
    arg: []const u8,
    cancel: ?*const std.atomic.Value(bool),
) !PrepareResult {
    sweepStaleFetches(io_mod.getIo(), root_path) catch |err| {
        debug_trace.logf("mods", "could not clear old fetches: {s}", .{@errorName(err)});
    };
    return switch (source.parse(arg)) {
        .invalid => |problem| .{ .source_invalid = problem },
        .local => |path| prepareLocal(alloc, root_path, path),
        .git => |git| prepareGit(alloc, root_path, git, cancel),
    };
}

pub fn commitInstall(
    alloc: std.mem.Allocator,
    root_path: []const u8,
    prepared: *const PreparedInstall,
) !InstallResult {
    const outcome = try store.add(alloc, realStore(root_path), prepared.manifest.name, prepared.dir, prepared.record);
    return switch (outcome) {
        .ok => .{ .installed = .{
            .name = prepared.manifest.name,
            .version = prepared.manifest.version,
            .source = prepared.source,
            .commit = prepared.commit,
        } },
        else => .{ .refused = outcome },
    };
}

pub fn install(
    alloc: std.mem.Allocator,
    root_path: []const u8,
    arg: []const u8,
    cancel: ?*const std.atomic.Value(bool),
) !InstallResult {
    return switch (try prepareInstall(alloc, root_path, arg, cancel)) {
        .prepared => |prep| blk: {
            var prepared = prep;
            defer prepared.discard(alloc);
            break :blk commitInstall(alloc, root_path, &prepared);
        },
        .not_a_folder => |path| .{ .not_a_folder = path },
        .source_invalid => |problem| .{ .source_invalid = problem },
        .fetch_failed => |failed| .{ .fetch_failed = failed },
        .no_manifest => .no_manifest,
        .not_regular_manifest => .not_regular_manifest,
        .bad_manifest => |err| .{ .bad_manifest = err },
        .bad_providers => |bad| .{ .refused = .{ .invalid = switch (bad.err) {
            else => .bad_manifest,
        } } },
        .bad_mcp => .{ .refused = .{ .invalid = .bad_manifest } },
    };
}

pub fn prepareUpdate(
    alloc: std.mem.Allocator,
    root_path: []const u8,
    name: []const u8,
    cancel: ?*const std.atomic.Value(bool),
) !PrepareUpdateResult {
    var loaded = try store.load(alloc, realStore(root_path), name);
    defer loaded.deinit(alloc);
    const old_mod = switch (loaded) {
        .none => return .not_installed,
        .bad => return .bad_mod,
        .mod => |m| m,
    };
    const old_on = old_mod.on;
    const old_path_copy = try alloc.dupe(u8, old_mod.path);
    defer alloc.free(old_path_copy);

    const maybe_bytes = store.readRecord(alloc, realStore(root_path), name) catch |err| switch (err) {
        error.RecordTooLarge => return .bad_record,
        else => return err,
    };
    const bytes = maybe_bytes orelse return .no_record;
    const record = source.decodeRecord(alloc, bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.BadRecord => return .bad_record,
    };
    if (record.pinned) return .{ .pinned = record.ref orelse "" };

    var is_git = false;
    var prep_res: PrepareResult = undefined;
    switch (source.parse(record.source)) {
        .git => |git| {
            is_git = true;
            const scratch = try std.Io.Dir.path.join(alloc, &.{ root_path, scratch_dir_name });
            defer alloc.free(scratch);
            const fetched = switch (try source.fetch(alloc, gitOps(), git, scratch, cancel)) {
                .ok => |ok| ok,
                .failed => |failed| return .{ .fetch_failed = failed },
            };
            if (record.commit) |old_commit| {
                if (std.mem.eql(u8, old_commit, fetched.commit)) {
                    source.discard(io_mod.getIo(), fetched.temp);
                    return .{ .up_to_date = fetched.commit };
                }
            }
            prep_res = try prepareFrom(alloc, root_path, fetched.dir, git.url, fetched.commit, fetched.record, fetched.temp);
        },
        .local => |path| {
            const folder = (try resolveFolder(alloc, io_mod.getIo(), path)) orelse return .{ .source_missing = path };
            defer alloc.free(folder);
            const new_record = try source.folderRecord(alloc, folder);
            defer alloc.free(new_record);
            prep_res = try prepareFrom(alloc, root_path, folder, folder, null, new_record, null);
        },
        .invalid => return .bad_record,
    }

    switch (prep_res) {
        .prepared => |p| {
            var p_mut = p;
            if (!std.mem.eql(u8, p.manifest.name, name)) {
                p_mut.discard(alloc);
                return .{ .refused = .{ .invalid = .name_mismatch } };
            }
            const owned = p.arena.allocator();
            const old_commit_copy = if (record.commit) |c| try owned.dupe(u8, c) else null;
            const old_state = readInstalledState(alloc, root_path, name, old_on, old_path_copy);
            var old_mcp = old_state.mcp;
            errdefer mcp_config.deinitConfigs(alloc, &old_mcp);
            var new_mcp = (try parseServers(alloc, p.manifest.mcp, name, p.dir)) orelse {
                mcp_config.deinitConfigs(alloc, &old_mcp);
                p_mut.discard(alloc);
                return .{ .refused = .{ .invalid = .bad_manifest } };
            };
            errdefer mcp_config.deinitConfigs(alloc, &new_mcp);
            const new_digest = store.treeDigest(alloc, io_mod.getIo(), p.dir);
            const files_changed = if (old_state.digest != null and new_digest != null)
                !std.mem.eql(u8, &old_state.digest.?, &new_digest.?)
            else
                true;
            return .{ .prepared = .{
                .name = try owned.dupe(u8, name),
                .is_git = is_git,
                .old_commit = old_commit_copy,
                .new_commit = p.commit,
                .files_changed = files_changed,
                .old_providers = old_state.providers,
                .old_mcp = old_mcp,
                .new_mcp = new_mcp,
                .install = p,
            } };
        },
        .not_a_folder => |path| return .{ .source_missing = path },
        .source_invalid => return .bad_record,
        .fetch_failed => |failed| return .{ .fetch_failed = failed },
        .no_manifest => return .no_manifest,
        .not_regular_manifest => return .not_regular_manifest,
        .bad_manifest => |err| return .{ .bad_manifest = err },
        .bad_providers => |bad| return .{ .bad_providers = .{ .path = bad.path, .err = bad.err } },
        .bad_mcp => |bad| return .{ .bad_mcp = .{ .server = bad.server, .reason = bad.reason } },
    }
}

const InstalledState = struct {
    providers: ?configured_provider.Registry = null,
    digest: ?[std.crypto.hash.sha2.Sha256.digest_length]u8 = null,
    mcp: std.ArrayList(mcp_config.McpServerConfig) = .empty,
};

const ServerList = std.ArrayList(mcp_config.McpServerConfig);

fn parseServers(alloc: std.mem.Allocator, raw: ?std.json.Value, name: []const u8, dir: []const u8) !?ServerList {
    const value = raw orelse return ServerList.empty;
    return switch (try mcp_config.parse(alloc, value, .{ .name = name, .dir = dir })) {
        .ok => |configs| configs,
        .invalid => |bad| {
            var failure = bad;
            failure.deinit(alloc);
            return null;
        },
    };
}

fn readInstalledState(
    alloc: std.mem.Allocator,
    root_path: []const u8,
    name: []const u8,
    old_on: bool,
    old_link_path: []const u8,
) InstalledState {
    var scratch_state = std.heap.ArenaAllocator.init(alloc);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();

    var pinned_opt: ?Pin = null;
    defer if (pinned_opt) |*p| p.release(alloc, io_mod.getIo());

    const read_dir: []const u8 = if (old_on) blk: {
        switch (pin(alloc, root_path, name) catch return .{}) {
            .pinned => |p| {
                pinned_opt = p;
                break :blk p.path;
            },
            .not_installed, .bad_link, .busy => return .{},
        }
    } else old_link_path;

    const digest = store.treeDigest(alloc, io_mod.getIo(), read_dir);
    const decoded = switch (readManifest(scratch, io_mod.getIo(), read_dir) catch return .{ .digest = digest }) {
        .ok => |m| m,
        .missing, .not_regular_file, .bad => return .{ .digest = digest },
    };
    var state: InstalledState = .{
        .digest = digest,
        .mcp = (parseServers(alloc, decoded.mcp, name, read_dir) catch null) orelse ServerList.empty,
    };
    const providers_val = decoded.providers orelse return state;
    const canonical_link = std.Io.Dir.path.join(scratch, &.{ root_path, name }) catch return state;
    var at: configured_provider.FailurePath = .{};
    state.providers = configured_provider.Registry.parse_located_for_mod(
        alloc,
        providers_val,
        &at,
        .{ .name = name, .dir = canonical_link },
    ) catch null;
    return state;
}

pub fn commitUpdate(
    alloc: std.mem.Allocator,
    root_path: []const u8,
    prepared: *const PreparedUpdate,
) !RefreshResult {
    const outcome = try store.update(alloc, realStore(root_path), prepared.name, prepared.install.dir, prepared.install.record);
    return switch (outcome) {
        .ok => if (prepared.is_git)
            .{ .updated = .{ .old_commit = prepared.old_commit, .new_commit = prepared.new_commit orelse "" } }
        else
            .folder_copied,
        else => .{ .refused = outcome },
    };
}

pub fn refresh(
    alloc: std.mem.Allocator,
    root_path: []const u8,
    name: []const u8,
    cancel: ?*const std.atomic.Value(bool),
) !RefreshResult {
    return switch (try prepareUpdate(alloc, root_path, name, cancel)) {
        .prepared => |prep_const| blk: {
            var prep = prep_const;
            defer prep.discard(alloc);
            break :blk commitUpdate(alloc, root_path, &prep);
        },
        .not_installed => .not_installed,
        .bad_mod => .bad_mod,
        .no_record => .no_record,
        .bad_record => .bad_record,
        .pinned => |ref| .{ .pinned = ref },
        .up_to_date => |commit| .{ .up_to_date = commit },
        .source_missing => |path| .{ .source_missing = path },
        .fetch_failed => |failed| .{ .fetch_failed = failed },
        .no_manifest => .{ .refused = .{ .invalid = .no_manifest } },
        .not_regular_manifest => .{ .refused = .{ .invalid = .special_file } },
        .bad_manifest => .{ .refused = .{ .invalid = .bad_manifest } },
        .bad_providers => .{ .refused = .{ .invalid = .bad_manifest } },
        .bad_mcp => .{ .refused = .{ .invalid = .bad_manifest } },
        .refused => |outcome| .{ .refused = outcome },
    };
}

const scratch_dir_name = ".fetch";

const stale_fetch_age_ns: i96 = std.time.ns_per_hour;

fn sweepStaleFetches(io: std.Io, root_path: []const u8) !void {
    var root_dir = std.Io.Dir.cwd().openDir(io, root_path, .{}) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer root_dir.close(io);
    var fetch_dir = root_dir.openDir(io, scratch_dir_name, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer fetch_dir.close(io);

    const now_ns = std.Io.Clock.real.now(io).nanoseconds;
    var entries = fetch_dir.iterate();
    while (try entries.next(io)) |entry| {
        const stat = fetch_dir.statFile(io, entry.name, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        if (now_ns - stat.mtime.nanoseconds <= stale_fetch_age_ns) continue;
        try fetch_dir.deleteTree(io, entry.name);
    }
}

fn prepareLocal(alloc: std.mem.Allocator, root_path: []const u8, path: []const u8) !PrepareResult {
    const folder = (try resolveFolder(alloc, io_mod.getIo(), path)) orelse return .{ .not_a_folder = path };
    const record = try source.folderRecord(alloc, folder);
    return prepareFrom(alloc, root_path, folder, folder, null, record, null);
}

fn prepareGit(
    alloc: std.mem.Allocator,
    root_path: []const u8,
    git: source.Git,
    cancel: ?*const std.atomic.Value(bool),
) !PrepareResult {
    const scratch = try std.Io.Dir.path.join(alloc, &.{ root_path, scratch_dir_name });
    const fetched = switch (try source.fetch(alloc, gitOps(), git, scratch, cancel)) {
        .ok => |ok| ok,
        .failed => |failed| return .{ .fetch_failed = failed },
    };
    return prepareFrom(alloc, root_path, fetched.dir, git.url, fetched.commit, fetched.record, fetched.temp);
}

fn prepareFrom(
    alloc: std.mem.Allocator,
    root_path: []const u8,
    dir: []const u8,
    source_text: []const u8,
    commit: ?[]const u8,
    record: []const u8,
    temp_to_discard: ?[]const u8,
) !PrepareResult {
    const arena = try alloc.create(std.heap.ArenaAllocator);
    arena.* = .init(alloc);
    errdefer {
        if (temp_to_discard) |temp| source.discard(io_mod.getIo(), temp);
        arena.deinit();
        alloc.destroy(arena);
    }
    const owned = arena.allocator();

    const decoded = switch (try readManifest(owned, io_mod.getIo(), dir)) {
        .ok => |m| m,
        .missing => {
            if (temp_to_discard) |temp| source.discard(io_mod.getIo(), temp);
            arena.deinit();
            alloc.destroy(arena);
            return .no_manifest;
        },
        .not_regular_file => {
            if (temp_to_discard) |temp| source.discard(io_mod.getIo(), temp);
            arena.deinit();
            alloc.destroy(arena);
            return .not_regular_manifest;
        },
        .bad => |err| {
            if (temp_to_discard) |temp| source.discard(io_mod.getIo(), temp);
            arena.deinit();
            alloc.destroy(arena);
            return .{ .bad_manifest = err };
        },
    };

    var providers_reg: ?configured_provider.Registry = null;
    errdefer if (providers_reg) |*reg| reg.deinit(alloc);
    const link_path = try std.Io.Dir.path.join(owned, &.{ root_path, decoded.name });
    if (decoded.providers) |providers_val| {
        var at: configured_provider.FailurePath = .{};
        providers_reg = configured_provider.Registry.parse_located_for_mod(
            alloc,
            providers_val,
            &at,
            .{ .name = decoded.name, .dir = link_path },
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                if (temp_to_discard) |temp| source.discard(io_mod.getIo(), temp);
                const bad_path = try alloc.dupe(u8, at.text());
                arena.deinit();
                alloc.destroy(arena);
                return .{ .bad_providers = .{ .path = bad_path, .err = err } };
            },
        };
    }

    if (decoded.mcp) |mcp_val| {
        switch (try mcp_config.parse(alloc, mcp_val, .{ .name = decoded.name, .dir = link_path })) {
            .ok => |configs| {
                var mut = configs;
                mcp_config.deinitConfigs(alloc, &mut);
            },
            .invalid => |bad| {
                if (temp_to_discard) |temp| source.discard(io_mod.getIo(), temp);
                if (providers_reg) |*reg| {
                    reg.deinit(alloc);
                    providers_reg = null;
                }
                arena.deinit();
                alloc.destroy(arena);
                return .{ .bad_mcp = .{ .server = bad.server, .reason = bad.reason } };
            },
        }
    }

    return .{ .prepared = .{
        .manifest = decoded,
        .providers = providers_reg,
        .dir = try owned.dupe(u8, dir),
        .source = try owned.dupe(u8, source_text),
        .commit = if (commit) |c| try owned.dupe(u8, c) else null,
        .record = try owned.dupe(u8, record),
        .temp_to_discard = if (temp_to_discard) |t| try owned.dupe(u8, t) else null,
        .arena = arena,
    } };
}

fn resolveFolder(alloc: std.mem.Allocator, io: std.Io, path: []const u8) !?[]u8 {
    var dir = std.Io.Dir.cwd().openDir(io, path, .{}) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return null,
        else => return err,
    };
    dir.close(io);
    return try io_mod.realpathAlloc(alloc, path);
}

const ReadManifest = union(enum) {
    ok: manifest.Manifest,
    missing,
    not_regular_file,
    bad: manifest.DecodeError,
};

fn readManifest(alloc: std.mem.Allocator, io: std.Io, dir_path: []const u8) !ReadManifest {
    var dir = try std.Io.Dir.cwd().openDir(io, dir_path, .{});
    defer dir.close(io);
    return switch (try store.readManifestFromDir(alloc, dir, io, null)) {
        .ok => |m| .{ .ok = m },
        .problem => |prob| switch (prob) {
            .no_manifest => .missing,
            .not_regular_file, .unreadable_manifest => .not_regular_file,
            .too_large => .{ .bad = error.TooLarge },
            .bad_manifest => |err| .{ .bad = err },
            .open_file_failed => |err| err,
            .dangling, .open_dir_failed, .name_mismatch => unreachable,
        },
    };
}

fn gitOps() source.Ops {
    return .{
        .io = io_mod.getIo(),
        .run = runGit,
        .fill_token = store.defaultFillToken,
    };
}

pub const ModMcpClash = mcp_config.ModMcpClash;
pub const LoadedModServers = mcp_config.LoadedModServers;

pub fn loadModMcpServersFromPins(
    alloc: std.mem.Allocator,
    pinned: *const ModPins,
    profile_configs: []const mcp_config.McpServerConfig,
) !LoadedModServers {
    return mcp_config.loadFromPinned(alloc, io_mod.getIo(), pinned, profile_configs);
}

pub fn findModMcpClashes(
    alloc: std.mem.Allocator,
    mods_dir: []const u8,
    profile_configs: []const mcp_config.McpServerConfig,
) ![]ModMcpClash {
    const Ctx = struct {
        alloc: std.mem.Allocator,
        profile_configs: []const mcp_config.McpServerConfig,
    };
    const Body = struct {
        fn run(ctx: Ctx, pinned: *const ModPins) anyerror![]ModMcpClash {
            var loaded = try mcp_config.loadFromPinned(ctx.alloc, io_mod.getIo(), pinned, ctx.profile_configs);
            const clashes = loaded.clashes;
            loaded.clashes = &.{};
            loaded.deinit(ctx.alloc);
            return clashes;
        }
    };
    return withPinnedMods(alloc, mods_dir, Ctx{
        .alloc = alloc,
        .profile_configs = profile_configs,
    }, []ModMcpClash, Body.run);
}

pub const ModProviderEntry = struct {
    mod_name: []const u8,
    link_path: []const u8,
    definition: configured_provider.Definition,
};

pub const ModProviders = struct {
    entries: []ModProviderEntry = &.{},
    problems: [][]u8 = &.{},
    arena: ?*std.heap.ArenaAllocator = null,

    pub fn deinit(self: *ModProviders, alloc: std.mem.Allocator) void {
        if (self.arena) |arena| {
            arena.deinit();
            alloc.destroy(arena);
        }
        self.* = .{};
    }
};

pub fn loadModProviders(alloc: std.mem.Allocator, root_path: []const u8) !ModProviders {
    const arena = try alloc.create(std.heap.ArenaAllocator);
    arena.* = .init(alloc);
    errdefer {
        arena.deinit();
        alloc.destroy(arena);
    }
    var loaded = try loadModProvidersInto(alloc, root_path, arena);
    if (loaded.entries.len == 0 and loaded.problems.len == 0) {
        arena.deinit();
        alloc.destroy(arena);
        return .{};
    }
    loaded.arena = arena;
    return loaded;
}

pub fn loadModProvidersInto(
    alloc: std.mem.Allocator,
    root_path: []const u8,
    target_arena: *std.heap.ArenaAllocator,
) !ModProviders {
    const io = io_mod.getIo();
    var root_dir = std.Io.Dir.cwd().openDir(io, root_path, .{
        .iterate = true,
        .follow_symlinks = true,
    }) catch |err| switch (err) {
        error.FileNotFound => return .{},
        else => return err,
    };
    defer root_dir.close(io);

    var scratch_state = std.heap.ArenaAllocator.init(alloc);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();

    const scanned = try store.scanEntries(scratch, root_dir, io);
    if (scanned.entries.len == 0 and !scanned.over_limit) return .{};

    const owned = target_arena.allocator();
    var entries: collections.List(ModProviderEntry) = .empty;
    var problems: collections.List([]u8) = .empty;

    for (scanned.entries) |item| {
        if (!manifest.validName(item.base)) {
            if (item.has_on) {
                try problems.append(owned, try owned.print("mod {f}: invalid mod name.", .{text_utils.terminalSafe(item.base)}));
            }
            continue;
        }
        if (item.has_on and item.has_off) {
            try problems.append(owned, try owned.print("mod {s}: has both enabled and disabled links; skipped.", .{item.base}));
            continue;
        }
        if (!item.has_on) continue;

        if (item.on_kind.? != .sym_link) {
            try problems.append(owned, try owned.print("mod {s}: mod entry is not a symbolic link.", .{item.base}));
            continue;
        }

        var mod_scratch_state = std.heap.ArenaAllocator.init(alloc);
        defer mod_scratch_state.deinit();
        const mod_scratch = mod_scratch_state.allocator();

        const loaded = try store.readManifestAt(mod_scratch, root_dir, io, item.base, item.base);
        const decoded = switch (loaded) {
            .ok => |m| m,
            .problem => |prob| {
                const msg = manifestProblemMessage(prob);
                try problems.append(owned, try owned.print("mod {s}: {s}", .{ item.base, msg }));
                continue;
            },
        };

        const providers_val = decoded.providers orelse continue;
        const mod_name = try owned.dupe(u8, item.base);
        const link_path = try std.Io.Dir.path.join(owned, &.{ root_path, item.base });

        var at: configured_provider.FailurePath = .{};
        const defs = configured_provider.Registry.parse_definitions_for_mod(
            owned,
            providers_val,
            &at,
            .{ .name = mod_name, .dir = link_path },
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                const advice = configured_provider.mod_failure_advice(err) orelse "could not parse providers";
                const path_text = at.text();
                if (path_text.len > 0) {
                    try problems.append(owned, try owned.print(
                        "mod {s}: providers.{f}: {s}.",
                        .{ mod_name, text_utils.terminalSafe(path_text), advice },
                    ));
                } else {
                    try problems.append(owned, try owned.print(
                        "mod {s}: providers: {s}.",
                        .{ mod_name, advice },
                    ));
                }
                continue;
            },
        };

        for (defs) |def| {
            try entries.append(owned, .{
                .mod_name = mod_name,
                .link_path = link_path,
                .definition = def,
            });
        }
    }

    if (scanned.over_limit) {
        try problems.append(owned, try owned.print(
            "more than {d} mods are installed; extra mods were skipped.",
            .{manifest.max_mods},
        ));
    }

    return .{
        .entries = try entries.toOwnedSlice(owned),
        .problems = try problems.toOwnedSlice(owned),
        .arena = null,
    };
}

fn manifestProblemMessage(problem: store.ManifestProblem) []const u8 {
    return switch (problem) {
        .dangling => "mod link is broken.",
        .open_dir_failed => "could not open mod directory.",
        .no_manifest => "mod.json is missing.",
        .open_file_failed, .unreadable_manifest => "could not read mod.json.",
        .not_regular_file => "mod.json is not a regular file.",
        .too_large => manifest.message(error.TooLarge),
        .bad_manifest => |err| manifest.message(err),
        .name_mismatch => "mod.json names a different mod.",
    };
}

const max_git_stdout_bytes: usize = 64 * 1024;
const max_git_stderr_bytes: usize = 8 * 1024;

fn runGit(_: ?*anyopaque, alloc: std.mem.Allocator, request: source.Request) anyerror!source.Run {
    var env = try io_mod.cloneEnvironMap(alloc);
    defer env.deinit();
    try env.put("GIT_TERMINAL_PROMPT", "0");
    const outcome = bounded_process.run(alloc, io_mod.getIo(), .{
        .argv = request.argv,
        .environ_map = &env,
        .stdout_limit = max_git_stdout_bytes,
        .stderr_limit = max_git_stderr_bytes,
        .timeout_ms = request.timeout_ms,
        .cancel = request.cancel,
    });
    return switch (outcome) {
        .finished => |result| processRun(alloc, result),
        .cancelled => .cancelled,
        .unavailable => .spawn_failed,
    };
}

fn processRun(alloc: std.mem.Allocator, result: std.process.RunError!std.process.RunResult) !source.Run {
    const process = result catch |err| return switch (err) {
        error.StreamTooLong => .too_large,
        error.Timeout => .timed_out,
        error.OutOfMemory => error.OutOfMemory,
        else => .spawn_failed,
    };
    return switch (process.term) {
        .exited => |code| .{ .exited = .{
            .code = code,
            .stdout = process.stdout,
            .stderr = process.stderr,
        } },
        else => blk: {
            alloc.free(process.stdout);
            alloc.free(process.stderr);
            break :blk .signaled;
        },
    };
}

fn acquireRealModLock(
    _: ?*anyopaque,
    io: std.Io,
    root_path: []const u8,
    name: []const u8,
    deadline_ms: u64,
) anyerror!store.LockAttempt {
    try std.Io.Dir.cwd().createDirPath(io, root_path);
    var root_dir = try std.Io.Dir.cwd().openDir(io, root_path, .{
        .iterate = true,
        .follow_symlinks = true,
    });
    defer root_dir.close(io);

    var lock_dir = try io_mod.openOrCreateVerifiedPrivateDirFromDir(root_dir, locks_dir_name);
    defer lock_dir.close();

    const lock = io_mod.acquireTimedAdvisoryLockWithOps(&lock_dir, name, deadline_ms, .{}) catch |err| switch (err) {
        error.LockBusy => return .busy,
        else => return err,
    };
    return .{ .acquired = .{
        .file = lock.file,
        .release_fn = releaseRealModLock,
    } };
}

fn releaseRealModLock(self: *store.Lock, _: std.Io) void {
    var lock: io_mod.TimedAdvisoryLock = .{ .file = self.file };
    lock.release();
}

fn prepareRealPinsDir(_: ?*anyopaque, _: std.Io, root_dir: std.Io.Dir) anyerror!std.Io.Dir {
    var lock_dir = try io_mod.openOrCreateVerifiedPrivateDirFromDir(root_dir, locks_dir_name);
    defer lock_dir.close();
    const pins_dir = try io_mod.openOrCreateVerifiedPrivateDir(&lock_dir, pins.pins_dir_name);
    return pins_dir.dir;
}
