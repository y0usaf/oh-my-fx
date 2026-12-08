const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const file_index = @import("file_index.zig");
const indexer = @import("../indexer/indexer.zig");
const pathing = @import("pathing.zig");
const sort_utils = @import("../shared/sort_utils.zig");

const Allocator = std.mem.Allocator;

pub const default_candidate_cap: usize = 100_000;
const max_relative_path_bytes: usize = 2048;
pub const default_skipped_names: []const []const u8 = &indexer.default_skipped_names;

pub const Options = struct {
    candidate_cap: usize = default_candidate_cap,
    skipped_names: []const []const u8 = default_skipped_names,
    include_hidden: bool = false,
    include_hidden_in_repository: bool = false,
};

pub const Listing = struct {
    files: []const []const u8,
    candidate_cap: usize,
    incomplete: bool,
    cap_reached: bool,
    skipped_overlong: usize,
    skipped_by_name: SkippedByName,
};

pub const SkippedByName = struct {
    count: usize = 0,
    names: []const []const u8 = &.{},
};

pub const Error = Allocator.Error || error{FileNotFound};

pub fn list(alloc: Allocator, arena: Allocator, workspace_root: []const u8, absolute_root: []const u8, options: Options) Error!Listing {
    if (relativeInside(workspace_root, absolute_root)) |subtree| {
        if (try listFromSnapshot(alloc, arena, workspace_root, subtree, options)) |listing| return listing;
    }
    var result = indexer.scan(alloc, absolute_root, .{
        .candidate_cap = options.candidate_cap,
        .max_path_bytes = max_relative_path_bytes,
        .skipped_names = options.skipped_names,
    }, null) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.RootUnavailable => return error.FileNotFound,
        error.Canceled => unreachable,
    };
    defer result.deinit();
    debug_trace.logf("core", "tool files scanned entries={d} incomplete={} cap_reached={}", .{ result.tree.entries.len, result.tree.incomplete, result.tree.cap_reached });
    return collect(arena, &result.tree, "", options);
}

fn relativeInside(workspace_root: []const u8, absolute_root: []const u8) ?[]const u8 {
    if (workspace_root.len == 0 or !pathing.pathInside(workspace_root, absolute_root)) return null;
    return std.mem.trimStart(u8, absolute_root[workspace_root.len..], "/");
}

fn subtreeFromSnapshot(tree: *const indexer.Tree, subtree: []const u8) bool {
    if (subtree.len == 0) return true;
    for (tree.folders) |folder| {
        if (std.mem.eql(u8, folder.rel, subtree)) return !folder.boundary and !folder.excluded;
    }
    return false;
}

fn capAllowsReuse(tree: *const indexer.Tree, subtree: []const u8, candidate_cap: usize) bool {
    var files: usize = 0;
    for (tree.entries) |entry| files += @intFromBool(entry.kind == .file);
    if (files > candidate_cap) return false;
    return !tree.cap_reached or (subtree.len == 0 and files == candidate_cap);
}

fn listFromSnapshot(alloc: Allocator, arena: Allocator, workspace_root: []const u8, subtree: []const u8, options: Options) Allocator.Error!?Listing {
    const roots = [_][]const u8{workspace_root};
    const path = (try file_index.snapshotPath(arena, &roots)) orelse return null;
    var snapshot = (try indexer.loadSnapshot(alloc, path, &roots)) orelse return null;
    defer snapshot.deinit();
    const tree = &snapshot.trees[0];
    if (!capAllowsReuse(tree, subtree, options.candidate_cap)) return null;
    if (!subtreeFromSnapshot(tree, subtree)) return null;
    if (!indexer.isCurrent(tree, workspace_root, options.skipped_names, if (subtree.len == 0) null else subtree)) return null;
    debug_trace.logf("core", "tool files reused snapshot entries={d} subtree_bytes={d}", .{ tree.entries.len, subtree.len });
    return try collect(arena, tree, subtree, options);
}

fn subtreePath(entry: indexer.Entry, subtree: []const u8) ?[]const u8 {
    if (entry.kind != .file) return null;
    return belowSubtree(entry.path, subtree);
}

fn belowSubtree(path: []const u8, subtree: []const u8) ?[]const u8 {
    if (subtree.len == 0) return path;
    if (path.len <= subtree.len + 1 or !std.mem.startsWith(u8, path, subtree) or path[subtree.len] != '/') return null;
    return path[subtree.len + 1 ..];
}

fn skippedByName(arena: Allocator, tree: *const indexer.Tree, subtree: []const u8, skipped_names: []const []const u8, keep_hidden: bool) Allocator.Error!SkippedByName {
    var count: usize = 0;
    var names: std.ArrayList([]const u8) = .empty;
    for (tree.skipped) |entry| {
        const path = belowSubtree(entry, subtree) orelse continue;
        const name = std.Io.Dir.path.basename(path);
        if (!isSkippedName(skipped_names, name)) continue;
        if (!keep_hidden and (pathContainsHiddenDirectoryComponent(path) or isHiddenName(name))) continue;
        count += 1;
        if (!isSkippedName(names.items, name)) try names.append(arena, try arena.dupe(u8, name));
    }
    sort_utils.sort([]const u8, names.items, {}, nameLessThan);
    return .{ .count = count, .names = names.items };
}

fn isSkippedName(names: []const []const u8, name: []const u8) bool {
    for (names) |candidate| if (std.mem.eql(u8, candidate, name)) return true;
    return false;
}

fn isHiddenName(name: []const u8) bool {
    return name.len > 1 and name[0] == '.';
}

fn nameLessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

fn collect(arena: Allocator, tree: *const indexer.Tree, subtree: []const u8, options: Options) Allocator.Error!Listing {
    const keep_hidden = options.include_hidden or (options.include_hidden_in_repository and tree.repository);
    var upper: usize = 0;
    for (tree.entries) |entry| upper += @intFromBool(subtreePath(entry, subtree) != null);
    const files = try arena.alloc([]const u8, upper);
    var count: usize = 0;
    for (tree.entries) |entry| {
        const path = subtreePath(entry, subtree) orelse continue;
        if (!keep_hidden and pathContainsHiddenDirectoryComponent(path)) continue;
        files[count] = try arena.dupe(u8, path);
        count += 1;
    }
    return .{
        .files = files[0..count],
        .candidate_cap = options.candidate_cap,
        .incomplete = tree.incomplete or tree.cap_reached,
        .cap_reached = tree.cap_reached,
        .skipped_overlong = tree.skipped_overlong,
        .skipped_by_name = try skippedByName(arena, tree, subtree, options.skipped_names, keep_hidden),
    };
}

pub const Completeness = struct {
    incomplete: bool = false,
    cap_reached: bool = false,
    candidate_cap: usize = default_candidate_cap,
    skipped_overlong: usize = 0,
    skipped_by_name: SkippedByName = .{},

    pub fn of(listing: Listing) Completeness {
        return .{
            .incomplete = listing.incomplete,
            .cap_reached = listing.cap_reached,
            .candidate_cap = listing.candidate_cap,
            .skipped_overlong = listing.skipped_overlong,
            .skipped_by_name = listing.skipped_by_name,
        };
    }

    pub fn writeNotes(self: Completeness, writer: *std.Io.Writer) error{OutOfMemory}!void {
        if (self.cap_reached) {
            fmt_rt.print(writer, "... candidate list may be incomplete; candidate cap {d} reached before all files were discovered\n", .{self.candidate_cap}) catch return error.OutOfMemory;
        } else if (self.incomplete) {
            writer.writeAll("... candidate list may be incomplete; some folders or git files could not be read\n") catch return error.OutOfMemory;
        }
        if (self.skipped_overlong > 0) {
            fmt_rt.print(writer, "... skipped {d} overlong candidate path{s}\n", .{ self.skipped_overlong, if (self.skipped_overlong == 1) "" else "s" }) catch return error.OutOfMemory;
        }
        const skipped = self.skipped_by_name;
        if (skipped.count > 0) {
            fmt_rt.print(writer, "... skipped {d} entr{s} named ", .{ skipped.count, if (skipped.count == 1) "y" else "ies" }) catch return error.OutOfMemory;
            for (skipped.names, 0..) |name, index| {
                fmt_rt.print(writer, "{s}{s}", .{ if (index == 0) "" else ", ", name }) catch return error.OutOfMemory;
            }
            writer.writeAll(" outside a git repository; pass path to search one\n") catch return error.OutOfMemory;
        }
    }
};

pub fn pathContainsHiddenDirectoryComponent(path: []const u8) bool {
    var rest = path;
    while (std.mem.findScalar(u8, rest, '/')) |slash| {
        const component = rest[0..slash];
        if (component.len > 1 and component[0] == '.') return true;
        rest = rest[slash + 1 ..];
    }
    return false;
}
