const std = @import("std");
const io_mod = @import("../shared/io.zig");
const bounded_read = @import("bounded_read.zig");

const Allocator = std.mem.Allocator;

const max_metadata_bytes: usize = 4096;

pub const Layout = struct {
    worktree_root: []const u8,
    git_dir: []const u8,
    common_dir: []const u8,
    prefix: []const u8,
};

pub const DiscoverError = error{ OutOfMemory, InvalidGitFile };

pub fn discover(arena: Allocator, start: []const u8) DiscoverError!?Layout {
    std.debug.assert(std.Io.Dir.path.isAbsolute(start));
    const normalized = try std.Io.Dir.path.resolveAlloc(arena, &.{start});
    var candidate: []const u8 = normalized;
    while (true) {
        if (try layoutAt(arena, candidate)) |found| {
            const prefix = if (found.worktree_root.len == normalized.len)
                ""
            else if (std.mem.eql(u8, found.worktree_root, "/"))
                normalized[1..]
            else
                normalized[found.worktree_root.len + 1 ..];
            return .{
                .worktree_root = found.worktree_root,
                .git_dir = found.git_dir,
                .common_dir = found.common_dir,
                .prefix = prefix,
            };
        }
        const parent = std.Io.Dir.path.dirname(candidate) orelse return null;
        if (std.mem.eql(u8, parent, candidate)) return null;
        candidate = parent;
    }
}

pub fn hasOwnRepository(arena: Allocator, dir: []const u8) Allocator.Error!bool {
    const found = layoutAt(arena, dir) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidGitFile => return false,
    };
    return found != null;
}

fn layoutAt(arena: Allocator, dir: []const u8) DiscoverError!?Layout {
    const dot_git = try std.Io.Dir.path.join(arena, &.{ dir, ".git" });
    const stat = std.Io.Dir.cwd().statFile(io_mod.getIo(), dot_git, .{ .follow_symlinks = true }) catch return null;
    switch (stat.kind) {
        .directory => {
            const dirs = try gitDirs(arena, dot_git) orelse return null;
            return .{ .worktree_root = dir, .git_dir = dirs.git_dir, .common_dir = dirs.common_dir, .prefix = "" };
        },
        .file => {
            const target = try readGitFile(arena, dir, dot_git) orelse return error.InvalidGitFile;
            const dirs = try gitDirs(arena, target) orelse return error.InvalidGitFile;
            return .{ .worktree_root = dir, .git_dir = dirs.git_dir, .common_dir = dirs.common_dir, .prefix = "" };
        },
        else => return null,
    }
}

fn readGitFile(arena: Allocator, dir: []const u8, dot_git: []const u8) Allocator.Error!?[]const u8 {
    const content = switch (try bounded_read.readAbsolute(arena, dot_git, max_metadata_bytes)) {
        .content => |bytes| bytes,
        .missing, .unavailable => return null,
    };
    const prefix = "gitdir: ";
    if (!std.mem.startsWith(u8, content, prefix)) return null;
    const raw = std.mem.trimEnd(u8, content[prefix.len..], " \t\r\n");
    if (raw.len == 0) return null;
    return try std.Io.Dir.path.resolveAlloc(arena, &.{ dir, raw });
}

const GitDirs = struct { git_dir: []const u8, common_dir: []const u8 };

fn gitDirs(arena: Allocator, git_dir: []const u8) Allocator.Error!?GitDirs {
    var dir = std.Io.Dir.openDirAbsolute(io_mod.getIo(), git_dir, .{}) catch return null;
    defer dir.close(io_mod.getIo());
    const head = switch (try bounded_read.readAt(arena, dir, "HEAD", max_metadata_bytes)) {
        .content => |bytes| bytes,
        .missing, .unavailable => return null,
    };
    if (!validHead(head[0..@min(head.len, max_head_bytes)])) return null;
    const common_dir = switch (try bounded_read.readAt(arena, dir, "commondir", max_metadata_bytes)) {
        .content => |bytes| blk: {
            const raw = std.mem.trimEnd(u8, bytes, " \t\r\n");
            if (raw.len == 0) return null;
            break :blk try std.Io.Dir.path.resolveAlloc(arena, &.{ git_dir, raw });
        },
        .missing => git_dir,
        .unavailable => return null,
    };
    for ([_][]const u8{ "objects", "refs" }) |name| {
        const path = try std.Io.Dir.path.join(arena, &.{ common_dir, name });
        const stat = std.Io.Dir.cwd().statFile(io_mod.getIo(), path, .{ .follow_symlinks = true }) catch return null;
        if (stat.kind != .directory) return null;
    }
    return .{ .git_dir = git_dir, .common_dir = common_dir };
}

const max_head_bytes: usize = 255;

fn validHead(content: []const u8) bool {
    if (content.len < 4) return false;
    if (std.mem.startsWith(u8, content, "ref:")) {
        const target = std.mem.trimStart(u8, content["ref:".len..], " \t\r\n\x0b\x0c");
        if (std.mem.startsWith(u8, target, "refs/")) return true;
    }
    return hexPrefix(content, 40) or hexPrefix(content, 64);
}

fn hexPrefix(content: []const u8, len: usize) bool {
    if (content.len < len) return false;
    for (content[0..len]) |byte| if (!std.ascii.isHex(byte)) return false;
    return true;
}

pub fn currentBranch(arena: Allocator, layout: Layout) Allocator.Error!?[]const u8 {
    const head_path = try std.Io.Dir.path.join(arena, &.{ layout.git_dir, "HEAD" });
    const content = switch (try bounded_read.readAbsolute(arena, head_path, max_metadata_bytes)) {
        .content => |bytes| bytes,
        .missing, .unavailable => return null,
    };
    const prefix = "ref: refs/heads/";
    const trimmed = std.mem.trim(u8, content, " \t\r\n");
    if (!std.mem.startsWith(u8, trimmed, prefix) or trimmed.len == prefix.len) return null;
    return trimmed[prefix.len..];
}
