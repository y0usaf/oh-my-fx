const std = @import("std");
const collections = @import("../shared/collections.zig");
const packed_words = @import("../shared/packed_words.zig");
const sort_utils = @import("../shared/sort_utils.zig");
const repo_path = @import("../shared/repo_path.zig");

const Allocator = std.mem.Allocator;

pub const Limits = struct {
    untracked_file_bytes: u64 = 2 * 1024 * 1024,
    untracked_count: usize = 1000,
};

pub const Candidate = struct {
    path: []const u8,
    tracked: bool,
    present: bool = true,
    skip_worktree: bool = false,
    new_in_index: bool = false,
    holds_private_key: bool = false,
    bytes: u64 = 0,
    kind: enum { file, symlink, gitlink } = .file,
};

pub const Exclusion = struct {
    path: []const u8,
    reason: enum { sensitive, too_large, file_limit, missing, submodule },
};

pub const Selection = struct {
    read: []const []const u8,
    keep_index: []const []const u8,
    remove: []const []const u8,
    excluded: []const Exclusion,

    pub fn canCompareTrees(self: Selection, conversions_differ: bool) bool {
        return !conversions_differ and self.excluded.len == 0;
    }

    pub fn deinit(self: Selection, alloc: Allocator) void {
        alloc.free(self.read);
        alloc.free(self.keep_index);
        alloc.free(self.remove);
        alloc.free(self.excluded);
    }
};

pub const SelectError = Allocator.Error || error{ InvalidPath, DuplicatePath };

pub fn select(alloc: Allocator, candidates: []const Candidate, previous: []const []const u8, limits: Limits) SelectError!Selection {
    for (candidates) |entry| try validatePath(entry.path);
    for (previous) |path| try validatePath(path);
    const sorted = try alloc.dupe(Candidate, candidates);
    defer alloc.free(sorted);
    sort_utils.sort(Candidate, sorted, {}, candidateLessThan);
    for (sorted, 0..) |entry, i| {
        if (i > 0 and std.mem.eql(u8, sorted[i - 1].path, entry.path)) return error.DuplicatePath;
    }

    var read: std.ArrayList([]const u8) = .empty;
    defer read.deinit(alloc);
    var keep: std.ArrayList([]const u8) = .empty;
    defer keep.deinit(alloc);
    var remove: std.ArrayList([]const u8) = .empty;
    defer remove.deinit(alloc);
    var excluded: collections.List(Exclusion) = .empty;
    defer excluded.deinit(alloc);
    var outside_eligible: usize = 0;
    for (sorted) |entry| {
        if (!entry.tracked and untrackedReason(entry, limits) == null and !inGeneratedFolder(entry.path)) outside_eligible += 1;
    }
    const outside_places = @min(outside_eligible, limits.untracked_count);
    const generated_places = limits.untracked_count - outside_places;
    var outside_admitted: usize = 0;
    var generated_admitted: usize = 0;

    for (sorted) |entry| {
        if (entry.tracked) {
            if (entry.new_in_index and isSensitive(entry.path)) {
                try excluded.append(alloc, .{ .path = entry.path, .reason = .sensitive });
                try remove.append(alloc, entry.path);
                continue;
            }
            if (entry.present) {
                try read.append(alloc, entry.path);
                if (entry.kind == .gitlink) try excluded.append(alloc, .{ .path = entry.path, .reason = .submodule });
            } else if (entry.skip_worktree) {
                try keep.append(alloc, entry.path);
            } else {
                try remove.append(alloc, entry.path);
            }
            continue;
        }
        if (untrackedReason(entry, limits)) |reason| {
            try excluded.append(alloc, .{ .path = entry.path, .reason = reason });
            continue;
        }
        const generated = inGeneratedFolder(entry.path);
        const admitted = if (generated) &generated_admitted else &outside_admitted;
        if (admitted.* >= (if (generated) generated_places else outside_places)) {
            try excluded.append(alloc, .{ .path = entry.path, .reason = .file_limit });
            continue;
        }
        try read.append(alloc, entry.path);
        admitted.* += 1;
    }
    for (previous) |path| {
        if (!containsPath(read.items, path) and !containsPath(keep.items, path)) try remove.append(alloc, path);
    }
    sort_utils.sort([]const u8, remove.items, {}, pathLessThan);
    var unique: usize = 0;
    for (remove.items) |path| {
        if (unique == 0 or !std.mem.eql(u8, remove.items[unique - 1], path)) {
            remove.items[unique] = path;
            unique += 1;
        }
    }
    remove.shrinkRetainingCapacity(unique);

    const owned_read = try read.toOwnedSlice(alloc);
    errdefer alloc.free(owned_read);
    const owned_keep = try keep.toOwnedSlice(alloc);
    errdefer alloc.free(owned_keep);
    const owned_remove = try remove.toOwnedSlice(alloc);
    errdefer alloc.free(owned_remove);
    return .{ .read = owned_read, .keep_index = owned_keep, .remove = owned_remove, .excluded = try excluded.toOwnedSlice(alloc) };
}

pub const Reason = enum {
    sensitive,
    too_large,
    file_limit,
    submodule,
    untracked_timeout,
    timeout,
    not_git,
    git_refused,
    index_sparse,
    capture_locked,
    foreign_git_dir,
    cancelled,
    budget,
    private_root,
    inconsistent,
    io_error,
    invalid_request,
};

fn untrackedReason(entry: Candidate, limits: Limits) ?@FieldType(Exclusion, "reason") {
    if (!entry.present) return .missing;
    if (isSensitive(entry.path) or entry.holds_private_key) return .sensitive;
    if (entry.kind == .gitlink) return .submodule;
    if (entry.bytes > limits.untracked_file_bytes) return .too_large;
    return null;
}

const generated_folder_names_src = [_][]const u8{
    "node_modules", "bower_components", ".yarn",         ".pnpm-store", "vendor",
    ".venv",        "venv",             "env",           "__pycache__", ".tox",
    ".nox",         ".mypy_cache",      ".pytest_cache", ".ruff_cache", ".gradle",
    ".next",        ".nuxt",            ".svelte-kit",   ".angular",    ".expo",
    ".turbo",       ".parcel-cache",    ".cache",        ".dart_tool",  "Pods",
    ".terraform",   ".stack-work",      "dist-newstyle", "elm-stuff",   "_build",
    "deps",         ".zig-cache",       "zig-out",       "target",      "dist",
    "build",        "out",              "obj",           "coverage",
};
const generated_folder_names = packed_words.pack(generated_folder_names_src);

const sensitive_exact_names_src = [_][]const u8{
    ".env",         ".envrc",           ".netrc",       ".npmrc",           ".pgpass",
    ".pypirc",      "auth.json",        "credentials",  ".git-credentials", "hosts.yml",
    ".htpasswd",    "credentials.json", "secrets.yaml", "secrets.yml",      "secrets.json",
    "secrets.toml", "secrets.env",
};
const sensitive_exact_names = packed_words.pack(sensitive_exact_names_src);

const sensitive_prefixes_src = [_][]const u8{ ".env.", "id_rsa", "id_ed25519", "id_ecdsa", "id_dsa" };
const sensitive_prefixes = packed_words.pack(sensitive_prefixes_src);

const sensitive_suffixes_src = [_][]const u8{ ".pem", ".key", ".p12", ".keystore", ".jks", ".tfvars", ".tfvars.json" };
const sensitive_suffixes = packed_words.pack(sensitive_suffixes_src);

fn inGeneratedFolder(path: []const u8) bool {
    const slash = std.mem.findScalarLast(u8, path, '/') orelse return false;
    var folders = std.mem.splitScalar(u8, path[0..slash], '/');
    while (folders.next()) |folder| {
        if (packed_words.containsIgnoreCase(&generated_folder_names, folder)) return true;
    }
    return false;
}

fn validatePath(path: []const u8) error{InvalidPath}!void {
    if (!repo_path.isValid(path)) return error.InvalidPath;
}

pub fn isSensitive(path: []const u8) bool {
    const slash = std.mem.findScalarLast(u8, path, '/');
    const base = if (slash) |i| path[i + 1 ..] else path;
    var folders = std.mem.splitScalar(u8, if (slash) |i| path[0..i] else "", '/');
    var previous: ?[]const u8 = null;
    while (folders.next()) |folder| {
        if (std.ascii.eqlIgnoreCase(folder, ".ssh") or std.ascii.eqlIgnoreCase(folder, ".gnupg") or std.ascii.eqlIgnoreCase(folder, ".aws")) return true;
        if (previous) |parent| {
            if (std.ascii.eqlIgnoreCase(parent, ".config") and std.ascii.eqlIgnoreCase(folder, "gcloud")) return true;
        }
        previous = folder;
    }
    if (packed_words.containsIgnoreCase(&sensitive_exact_names, base)) return true;
    if (packed_words.startsWithAnyIgnoreCase(&sensitive_prefixes, base)) return true;
    if (packed_words.endsWithAnyIgnoreCase(&sensitive_suffixes, base)) return true;
    if (std.ascii.startsWithIgnoreCase(base, ".") and std.ascii.endsWithIgnoreCase(base, "_history")) return true;
    if (std.ascii.startsWithIgnoreCase(base, "service-account") and std.ascii.endsWithIgnoreCase(base, ".json")) return true;
    if (std.ascii.eqlIgnoreCase(base, "config.json")) {
        const parent_path = path[0 .. slash orelse return false];
        const parent = if (std.mem.findScalarLast(u8, parent_path, '/')) |i| parent_path[i + 1 ..] else parent_path;
        return std.ascii.eqlIgnoreCase(parent, ".docker");
    }
    if (std.ascii.eqlIgnoreCase(base, "config")) {
        const parent_path = path[0 .. slash orelse return false];
        const parent = if (std.mem.findScalarLast(u8, parent_path, '/')) |i| parent_path[i + 1 ..] else parent_path;
        return std.ascii.eqlIgnoreCase(parent, ".kube");
    }
    return false;
}

fn candidateLessThan(_: void, a: Candidate, b: Candidate) bool {
    return std.mem.order(u8, a.path, b.path) == .lt;
}

fn pathLessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

fn containsPath(paths: []const []const u8, path: []const u8) bool {
    var low: usize = 0;
    var high = paths.len;
    while (low < high) {
        const mid = low + (high - low) / 2;
        switch (std.mem.order(u8, paths[mid], path)) {
            .lt => low = mid + 1,
            .gt => high = mid,
            .eq => return true,
        }
    }
    return false;
}
