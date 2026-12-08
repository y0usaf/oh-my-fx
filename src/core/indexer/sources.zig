const std = @import("std");
const bounded_read = @import("bounded_read.zig");
const git_config = @import("git_config.zig");
const ignore = @import("ignore.zig");
const layout_mod = @import("layout.zig");

const Allocator = std.mem.Allocator;

pub const Unavailable = struct {
    path: []const u8,
    reason: []const u8,
};

pub const RepositoryWide = struct {
    lists: []const *const ignore.PatternList,
    unavailable: []const Unavailable,
};

pub fn infoExcludePath(arena: Allocator, common_dir: []const u8) Allocator.Error![]const u8 {
    return std.Io.Dir.path.join(arena, &.{ common_dir, "info", "exclude" });
}

pub fn loadRepositoryWide(arena: Allocator, layout: layout_mod.Layout, settings: git_config.IgnoreSettings) Allocator.Error!RepositoryWide {
    var lists: std.ArrayList(*const ignore.PatternList) = .empty;
    var unavailable: std.ArrayList(Unavailable) = .empty;
    const info_exclude = try infoExcludePath(arena, layout.common_dir);
    const files = [_]struct { path: ?[]const u8, follow_symlinks: bool }{
        .{ .path = settings.excludes_file, .follow_symlinks = settings.excludes_file_follows_symlinks },
        .{ .path = info_exclude, .follow_symlinks = false },
    };
    for (files) |file| {
        const path = file.path orelse continue;
        const outcome = if (file.follow_symlinks)
            try bounded_read.readUserAbsolute(arena, path, ignore.max_pattern_file_bytes)
        else
            try bounded_read.readAbsolute(arena, path, ignore.max_pattern_file_bytes);
        switch (outcome) {
            .content => |content| {
                const list = try arena.create(ignore.PatternList);
                list.* = try ignore.PatternList.parse(arena, "", content);
                try lists.append(arena, list);
            },
            .missing => {},
            .unavailable => |reason| try unavailable.append(arena, .{ .path = path, .reason = reason }),
        }
    }
    return .{
        .lists = try lists.toOwnedSlice(arena),
        .unavailable = try unavailable.toOwnedSlice(arena),
    };
}

pub const DirectoryList = union(enum) {
    absent,
    list: *const ignore.PatternList,
    unavailable: []const u8,
};

pub fn loadDirectory(arena: Allocator, dir: std.Io.Dir, rule_dir: []const u8) Allocator.Error!DirectoryList {
    return switch (try bounded_read.readAt(arena, dir, ".gitignore", ignore.max_pattern_file_bytes)) {
        .content => |content| blk: {
            const base = if (rule_dir.len == 0) "" else try std.mem.concat(arena, u8, &.{ rule_dir, "/" });
            const list = try arena.create(ignore.PatternList);
            list.* = try ignore.PatternList.parse(arena, base, content);
            break :blk .{ .list = list };
        },
        .missing => .absent,
        .unavailable => |reason| .{ .unavailable = reason },
    };
}
