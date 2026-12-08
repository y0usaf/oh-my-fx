const std = @import("std");
const debug_trace = @import("../shared/debug_trace.zig");
const git_config = @import("git_config.zig");
const layout = @import("layout.zig");
const scan_mod = @import("scan.zig");
const sources_mod = @import("sources.zig");
const snapshot_mod = @import("snapshot.zig");
const tree_mod = @import("tree.zig");
const bounded_read = @import("bounded_read.zig");
const ignore = @import("ignore.zig");

const Allocator = std.mem.Allocator;

pub const Kind = scan_mod.Kind;
pub const Entry = scan_mod.Entry;
pub const ScanResult = scan_mod.Result;
pub const ScanError = scan_mod.Error;
pub const default_skipped_names = scan_mod.default_skipped_names;
pub const config_environment_names = git_config.environment_names;
pub const parseConfigBool = git_config.parseBool;

pub const scan = scan_mod.scan;

pub const Tree = tree_mod.Tree;
pub const FolderStamp = tree_mod.FolderStamp;
pub const isCurrent = tree_mod.isCurrent;

pub const Snapshot = snapshot_mod.Snapshot;
pub const loadSnapshot = snapshot_mod.load;
pub const saveSnapshot = snapshot_mod.save;

pub const RepoFilters = struct {
    git_dir: ?[]const u8,
    names: []const []const u8,

    pub fn deinit(self: RepoFilters, alloc: Allocator) void {
        if (self.git_dir) |git_dir| alloc.free(git_dir);
        for (self.names) |name| alloc.free(name);
        alloc.free(self.names);
    }
};

pub const IgnoreFiles = struct {
    excludes_file: ?[]const u8 = null,
    info_exclude: ?[]const u8 = null,
    unavailable: bool = false,
};

pub fn ignoreFiles(arena: Allocator, workspace_root: []const u8) Allocator.Error!IgnoreFiles {
    const found = (layout.discover(arena, workspace_root) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidGitFile => return .{ .unavailable = true },
    }) orelse return .{};
    const context = try git_config.Context.fromEnvironment(arena, found);
    const loaded = try git_config.loadAll(arena, &context);
    const settings = try git_config.ignoreSettings(arena, loaded, &context);
    var result: IgnoreFiles = .{ .unavailable = loaded.unavailable.len > 0 or settings.invalid.len > 0 };
    if (settings.excludes_file) |path| {
        const outcome = if (settings.excludes_file_follows_symlinks)
            try bounded_read.readUserAbsolute(arena, path, ignore.max_pattern_file_bytes)
        else
            try bounded_read.readAbsolute(arena, path, ignore.max_pattern_file_bytes);
        switch (outcome) {
            .content => |content| result.excludes_file = content,
            .missing => {},
            .unavailable => result.unavailable = true,
        }
    }
    const info_exclude = try sources_mod.infoExcludePath(arena, found.common_dir);
    switch (try bounded_read.readAbsolute(arena, info_exclude, ignore.max_pattern_file_bytes)) {
        .content => |content| result.info_exclude = content,
        .missing => {},
        .unavailable => result.unavailable = true,
    }
    return result;
}

pub const RepoFiltersError = error{ OutOfMemory, RepoConfigUnavailable };

pub fn repoFilters(alloc: Allocator, workspace_root: []const u8) RepoFiltersError!RepoFilters {
    if (!std.Io.Dir.path.isAbsolute(workspace_root)) return error.RepoConfigUnavailable;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const found = layout.discover(arena, workspace_root) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidGitFile => {
            debug_trace.logf("indexer", "filter names unavailable reason=invalid_git_file root={s}", .{workspace_root});
            return error.RepoConfigUnavailable;
        },
    };
    const context = try git_config.Context.fromEnvironment(arena, found);
    const loaded = try git_config.loadRepositoryEveryInclude(arena, &context);
    if (loaded.unavailable.len > 0) {
        if (debug_trace.isScopeEnabled("indexer")) {
            for (loaded.unavailable) |source| {
                debug_trace.logf("indexer", "filter names unavailable reason={s} path={s}", .{ source.reason, source.path });
            }
        }
        return error.RepoConfigUnavailable;
    }

    const names = try git_config.filterDriverNames(arena, loaded);
    const git_dir: ?[]const u8 = if (found) |repository| try alloc.dupe(u8, repository.git_dir) else null;
    errdefer if (git_dir) |path| alloc.free(path);
    const owned = try alloc.alloc([]const u8, names.len);
    var copied: usize = 0;
    errdefer {
        for (owned[0..copied]) |name| alloc.free(name);
        alloc.free(owned);
    }
    for (names) |name| {
        owned[copied] = try alloc.dupe(u8, name);
        copied += 1;
    }
    return .{ .git_dir = git_dir, .names = owned };
}
