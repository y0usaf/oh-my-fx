const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const io_mod = @import("../shared/io.zig");
const text_utils = @import("../shared/text_utils.zig");
const repo_root = @import("repo_root.zig");

const max_git_metadata_bytes = repo_root.max_metadata_bytes;
const max_encoded_workspace_bytes: usize = std.Io.Dir.max_path_bytes * 4;
const max_encoded_branch_bytes: usize = 512;

pub const Snapshot = struct {
    workspace_label: []const u8 = "",
    git_branch: ?[]const u8 = null,
};

const HeadSignature = struct {
    inode: u64,
    mtime_ns: i128,
    size: u64,

    fn eql(a: HeadSignature, b: HeadSignature) bool {
        return a.inode == b.inode and
            a.mtime_ns == b.mtime_ns and
            a.size == b.size;
    }
};

const ParsedHead = union(enum) {
    branch: []const u8,
    detached: []const u8,
};

pub const Runtime = struct {
    enabled: bool = false,
    workspace_root: []u8 = &.{},
    workspace_label: []u8 = &.{},
    head_path: []u8 = &.{},
    branch_label: []u8 = &.{},
    head_signature: ?HeadSignature = null,

    pub fn deinit(self: *Runtime, alloc: std.mem.Allocator) void {
        freeOwned(alloc, &self.workspace_root);
        freeOwned(alloc, &self.workspace_label);
        freeOwned(alloc, &self.head_path);
        freeOwned(alloc, &self.branch_label);
        self.* = .{};
    }

    pub fn snapshot(self: *const Runtime) Snapshot {
        return .{
            .workspace_label = self.workspace_label,
            .git_branch = if (self.branch_label.len > 0) self.branch_label else null,
        };
    }

    pub fn refresh(
        self: *Runtime,
        alloc: std.mem.Allocator,
        workspace_root: []const u8,
    ) !Snapshot {
        if (!self.enabled) return .{};
        if (!std.mem.eql(u8, self.workspace_root, workspace_root)) {
            try self.rebuildWorkspace(alloc, workspace_root);
        }
        try self.refreshBranch(alloc);
        return self.snapshot();
    }

    fn rebuildWorkspace(
        self: *Runtime,
        alloc: std.mem.Allocator,
        workspace_root: []const u8,
    ) !void {
        if (workspace_root.len == 0) {
            self.deinit(alloc);
            return;
        }

        const next_root = try alloc.dupe(u8, workspace_root);
        errdefer alloc.free(next_root);

        const encoded_path = try encodeWorkspacePath(alloc, workspace_root);
        errdefer alloc.free(encoded_path);

        const next_head_path = try resolveHeadPath(alloc, workspace_root);
        errdefer if (next_head_path) |path| alloc.free(path);

        freeOwned(alloc, &self.workspace_root);
        freeOwned(alloc, &self.workspace_label);
        freeOwned(alloc, &self.head_path);
        freeOwned(alloc, &self.branch_label);

        self.workspace_root = next_root;
        self.workspace_label = encoded_path;
        self.head_path = next_head_path orelse &.{};
        self.head_signature = null;
    }

    fn refreshBranch(self: *Runtime, alloc: std.mem.Allocator) !void {
        if (self.head_path.len == 0) return;

        const stat = std.Io.Dir.cwd().statFile(
            io_mod.getIo(),
            self.head_path,
            .{ .follow_symlinks = false },
        ) catch {
            freeOwned(alloc, &self.branch_label);
            self.head_signature = null;
            return;
        };
        if (stat.kind != .file) {
            freeOwned(alloc, &self.branch_label);
            self.head_signature = null;
            return;
        }

        const signature = HeadSignature{
            .inode = @intCast(stat.inode),
            .mtime_ns = stat.mtime.nanoseconds,
            .size = stat.size,
        };
        if (self.head_signature) |previous| {
            if (previous.eql(signature)) return;
        }

        const head = readSmallFile(alloc, self.head_path, max_git_metadata_bytes) catch {
            freeOwned(alloc, &self.branch_label);
            self.head_signature = signature;
            return;
        };
        defer alloc.free(head);

        const parsed = parseHead(head);
        if (parsed) |value| {
            var detached_buf: [32]u8 = undefined;
            const raw = switch (value) {
                .branch => |branch| branch,
                .detached => |sha| fmt_rt.bufPrint(
                    &detached_buf,
                    "detached:{s}",
                    .{sha},
                ) catch sha,
            };
            var encoded = try text_utils.encodeTerminalSafe(
                alloc,
                raw,
                max_encoded_branch_bytes,
            );
            freeOwned(alloc, &self.branch_label);
            self.branch_label = encoded.bytes;
            encoded.bytes = &.{};
        } else {
            freeOwned(alloc, &self.branch_label);
        }
        self.head_signature = signature;
    }
};

fn freeOwned(alloc: std.mem.Allocator, bytes: *[]u8) void {
    if (bytes.*.len > 0) alloc.free(bytes.*);
    bytes.* = &.{};
}

fn encodeWorkspacePath(
    alloc: std.mem.Allocator,
    workspace_root: []const u8,
) ![]u8 {
    const encoded = text_utils.encodeTerminalSafePathTail(
        alloc,
        workspace_root,
        max_encoded_workspace_bytes,
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.PathBasenameTooLong => {
            const fallback = try text_utils.encodeTerminalSafe(
                alloc,
                workspace_root,
                max_encoded_workspace_bytes,
            );
            return fallback.bytes;
        },
    };
    return encoded.bytes;
}

fn resolveHeadPath(
    alloc: std.mem.Allocator,
    workspace_root: []const u8,
) !?[]u8 {
    const found = try repo_root.find(alloc, workspace_root) orelse return null;
    defer alloc.free(found.git_dir);
    return try std.Io.Dir.path.join(alloc, &.{ found.git_dir, "HEAD" });
}

fn readSmallFile(
    alloc: std.mem.Allocator,
    path: []const u8,
    max_bytes: usize,
) ![]u8 {
    var file = try io_mod.openExistingReadOnlyRegularFile(std.Io.Dir.cwd(), path, .follow);
    defer file.close(io_mod.getIo());
    return io_mod.readFileToEnd(alloc, &file, max_bytes);
}

fn parseHead(head: []const u8) ?ParsedHead {
    const trimmed = std.mem.trim(u8, head, " \t\r\n");
    if (trimmed.len == 0) return null;

    const ref_prefix = "ref:";
    if (std.mem.startsWith(u8, trimmed, ref_prefix)) {
        const ref = std.mem.trim(u8, trimmed[ref_prefix.len..], " \t\r\n");
        if (ref.len == 0) return null;
        const heads_prefix = "refs/heads/";
        const branch = if (std.mem.startsWith(u8, ref, heads_prefix))
            ref[heads_prefix.len..]
        else
            ref;
        if (branch.len == 0) return null;
        return .{ .branch = branch };
    }

    if (trimmed.len < 7) return null;
    for (trimmed) |byte| {
        if (!std.ascii.isHex(byte)) return null;
    }
    return .{ .detached = trimmed[0..@min(trimmed.len, 12)] };
}
