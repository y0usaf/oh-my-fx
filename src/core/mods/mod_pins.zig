const std = @import("std");
const collections = @import("../shared/collections.zig");
const builtin = @import("builtin");
const debug_trace = @import("../shared/debug_trace.zig");
const manifest = @import("manifest.zig");
const pins = @import("pins.zig");
const store = @import("store.zig");

const off_suffix = ".off";

pub const RootKind = enum {
    skills,
    agents,
    themes,

    fn subDir(self: RootKind) []const u8 {
        return switch (self) {
            .skills => "skills",
            .agents => "agents",
            .themes => "themes",
        };
    }
};

pub const ModRoot = struct {
    mod_name: []const u8,
    path: []const u8,
};

pub const ModRoots = struct {
    items: []ModRoot = &.{},

    pub fn deinit(self: *ModRoots, alloc: std.mem.Allocator) void {
        for (self.items) |item| {
            alloc.free(item.mod_name);
            alloc.free(item.path);
        }
        alloc.free(self.items);
        self.* = .{};
    }
};

pub const ModPins = struct {
    io: std.Io = undefined,
    resolved_root: ?[:0]u8 = null,
    pins: []pins.Pin = &.{},
    problems: [][]u8 = &.{},
    stamp: u64 = 0,

    pub const Ops = struct {
        store_ops: store.Ops,
        pin_ops: pins.Ops,
    };

    pub fn deinit(self: *ModPins, alloc: std.mem.Allocator) void {
        for (self.pins) |*p| p.release(alloc, self.io);
        if (self.pins.len > 0) alloc.free(self.pins);
        for (self.problems) |msg| alloc.free(msg);
        if (self.problems.len > 0) alloc.free(self.problems);
        if (self.resolved_root) |r| alloc.free(r);
        self.* = .{};
    }

    pub fn load(alloc: std.mem.Allocator, root_path: []const u8, ops: Ops) !ModPins {
        const io = ops.pin_ops.io;
        const resolved_root = std.Io.Dir.cwd().realPathFileAlloc(io, root_path, alloc) catch |err| switch (err) {
            error.FileNotFound => return .{
                .io = io,
                .stamp = computeStamp(io, root_path),
            },
            else => return err,
        };
        errdefer alloc.free(resolved_root);

        const initial_stamp = computeStamp(io, resolved_root);

        var listing = try store.list(alloc, .{
            .root_path = resolved_root,
            .ops = ops.store_ops,
        });
        defer listing.deinit(alloc);

        var pinned: collections.List(pins.Pin) = .empty;
        errdefer {
            for (pinned.items) |*p| p.release(alloc, io);
            pinned.deinit(alloc);
        }
        var problems: collections.List([]u8) = .empty;
        errdefer {
            for (problems.items) |msg| alloc.free(msg);
            problems.deinit(alloc);
        }

        if (listing.over_limit) {
            try problems.append(alloc, try alloc.print(
                "more than {d} mods are installed; extra mods were skipped.",
                .{manifest.max_mods},
            ));
        }

        for (listing.mods) |entry| {
            if (entry.problem) |problem| {
                if (!entry.on and problem != .ambiguous) continue;
                try problems.append(alloc, try formatListingProblem(alloc, entry.name, problem));
                continue;
            }
            if (!entry.on) continue;

            switch (try pins.pin(alloc, resolved_root, entry.name, ops.pin_ops)) {
                .pinned => |p| {
                    var mutable = p;
                    pinned.append(alloc, mutable) catch |err| {
                        mutable.release(alloc, io);
                        return err;
                    };
                },
                .not_installed => {
                    try problems.append(alloc, try alloc.print(
                        "mod {s}: was removed or disabled while loading.",
                        .{entry.name},
                    ));
                },
                .bad_link => {
                    try problems.append(alloc, try alloc.print(
                        "mod {s}: mod link is invalid.",
                        .{entry.name},
                    ));
                },
                .busy => {
                    try problems.append(alloc, try alloc.print(
                        "mod {s}: mod is busy and could not be pinned.",
                        .{entry.name},
                    ));
                },
            }
        }

        const owned_pins = try pinned.toOwnedSlice(alloc);
        errdefer {
            for (owned_pins) |*p| p.release(alloc, io);
            alloc.free(owned_pins);
        }
        const owned_problems = try problems.toOwnedSlice(alloc);

        return .{
            .io = io,
            .resolved_root = resolved_root,
            .pins = owned_pins,
            .problems = owned_problems,
            .stamp = initial_stamp,
        };
    }

    pub fn changed(self: *const ModPins, root_path: []const u8) bool {
        return computeStamp(self.io, root_path) != self.stamp;
    }

    pub fn clone(self: *const ModPins, alloc: std.mem.Allocator, ops: Ops) !ModPins {
        const root = self.resolved_root orelse return .{ .io = self.io, .stamp = self.stamp };
        const root_copy = try alloc.dupeSentinel(u8, root, 0);
        errdefer alloc.free(root_copy);

        var cloned: collections.List(pins.Pin) = .empty;
        errdefer {
            for (cloned.items) |*p| p.release(alloc, self.io);
            cloned.deinit(alloc);
        }
        try cloned.ensureTotalCapacity(alloc, self.pins.len);
        for (self.pins) |p| {
            switch (try pins.pinVersion(alloc, root_copy, p.name, p.token, ops.pin_ops)) {
                .pinned => |np| {
                    var pinned_copy = np;
                    errdefer pinned_copy.release(alloc, self.io);
                    try cloned.append(alloc, pinned_copy);
                },
                .not_installed, .bad_link, .busy => {},
            }
        }
        return .{
            .io = self.io,
            .resolved_root = root_copy,
            .pins = try cloned.toOwnedSlice(alloc),
            .stamp = self.stamp,
        };
    }

    pub fn reload(self: *ModPins, alloc: std.mem.Allocator, root_path: []const u8, ops: Ops) !void {
        var next = try ModPins.load(alloc, root_path, ops);
        errdefer next.deinit(alloc);
        try self.replaceWith(alloc, root_path, ops, next);
    }

    pub fn replaceWith(self: *ModPins, alloc: std.mem.Allocator, root_path: []const u8, ops: Ops, next: ModPins) !void {
        var collect_names: collections.List([]u8) = .empty;
        defer freeNames(alloc, &collect_names);
        try self.appendNamesNotPinnedBy(alloc, &collect_names, &next);

        var old = self.*;
        self.* = next;
        old.deinit(alloc);
        collectEach(self.resolved_root orelse root_path, ops, collect_names.items);
    }

    pub fn releaseAndCollect(self: *ModPins, alloc: std.mem.Allocator, root_path: []const u8, ops: Ops, current: ?*const ModPins) void {
        const names = self.releaseForCleanup(alloc, current);
        defer freeCleanupNames(alloc, names);
        collectEach(root_path, ops, names);
    }

    pub fn releaseForCleanup(self: *ModPins, alloc: std.mem.Allocator, current: ?*const ModPins) [][]u8 {
        var names: collections.List([]u8) = .empty;
        self.appendNamesNotPinnedBy(alloc, &names, current) catch {};
        self.deinit(alloc);
        return names.toOwnedSlice(alloc) catch {
            freeNames(alloc, &names);
            return &.{};
        };
    }

    fn appendNamesNotPinnedBy(self: *const ModPins, alloc: std.mem.Allocator, names: *collections.List([]u8), other: ?*const ModPins) !void {
        for (self.pins) |p| {
            if (other) |o| if (findPinToken(o.pins, p.name, &p.token)) continue;
            const copy = try alloc.dupe(u8, p.name);
            errdefer alloc.free(copy);
            try names.append(alloc, copy);
        }
    }

    pub fn roots(self: *const ModPins, alloc: std.mem.Allocator, kind: RootKind) !ModRoots {
        const sub = kind.subDir();
        var list: collections.List(ModRoot) = .empty;
        errdefer {
            for (list.items) |item| {
                alloc.free(item.mod_name);
                alloc.free(item.path);
            }
            list.deinit(alloc);
        }

        for (self.pins) |p| {
            var mod_dir = std.Io.Dir.openDirAbsolute(self.io, p.path, .{
                .iterate = false,
                .follow_symlinks = false,
            }) catch continue;
            defer mod_dir.close(self.io);

            const stat = mod_dir.statFile(self.io, sub, .{ .follow_symlinks = false }) catch continue;
            if (stat.kind != .directory) continue;

            var sub_dir = mod_dir.openDir(self.io, sub, .{
                .iterate = false,
                .follow_symlinks = false,
            }) catch continue;
            sub_dir.close(self.io);

            const mod_name = try alloc.dupe(u8, p.name);
            errdefer alloc.free(mod_name);
            const full_path = try std.Io.Dir.path.join(alloc, &.{ p.path, sub });
            errdefer alloc.free(full_path);
            try list.append(alloc, .{
                .mod_name = mod_name,
                .path = full_path,
            });
        }

        return .{ .items = try list.toOwnedSlice(alloc) };
    }
};

pub fn withPinnedMods(
    alloc: std.mem.Allocator,
    root_path: []const u8,
    ops: ModPins.Ops,
    ctx: anytype,
    comptime R: type,
    comptime body: fn (@TypeOf(ctx), *const ModPins) anyerror!R,
) !R {
    var pinned = try ModPins.load(alloc, root_path, ops);
    defer pinned.deinit(alloc);
    return try body(ctx, &pinned);
}

pub fn computeStamp(io: std.Io, root_path: []const u8) u64 {
    var dir = std.Io.Dir.cwd().openDir(io, root_path, .{
        .iterate = true,
        .follow_symlinks = true,
    }) catch |err| switch (err) {
        error.FileNotFound => return emptyOrMissingStamp(0),
        else => return errorStamp(@errorName(err)),
    };
    defer dir.close(io);

    var count: u64 = 0;
    var sum: u64 = 0;
    var xor: u64 = 0;

    var link_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var it = dir.iterate();
    while (it.next(io) catch return errorStamp("IterateFailed")) |entry| {
        if (entry.name.len == 0 or entry.name[0] == '.') continue;

        var h = std.hash.Wyhash.init(0);
        h.update(entry.name);
        if (std.mem.endsWith(u8, entry.name, off_suffix)) {
            h.update(&.{1});
        } else {
            h.update(&.{2});
            if (dir.readLink(io, entry.name, &link_buf)) |target_len| {
                h.update(&.{0});
                const clamped = @min(target_len, link_buf.len);
                h.update(link_buf[0..clamped]);
            } else |err| {
                h.update(&.{1});
                h.update(@errorName(err));
            }
        }

        const entry_hash = h.final();
        sum +%= entry_hash;
        xor ^= entry_hash;
        count += 1;
    }

    if (count == 0) return emptyOrMissingStamp(0);

    var total = std.hash.Wyhash.init(0x9e3779b97f4a7c15);
    total.update(std.mem.asBytes(&count));
    total.update(std.mem.asBytes(&sum));
    total.update(std.mem.asBytes(&xor));
    return total.final();
}

fn emptyOrMissingStamp(tag: u8) u64 {
    var h = std.hash.Wyhash.init(0x517cc1b727220a95);
    h.update(&.{tag});
    return h.final();
}

fn errorStamp(name: []const u8) u64 {
    var h = std.hash.Wyhash.init(0x94d049bb133111eb);
    h.update(name);
    return h.final();
}

fn freeNames(alloc: std.mem.Allocator, names: *collections.List([]u8)) void {
    for (names.items) |name| alloc.free(name);
    names.deinit(alloc);
}

pub fn collectNames(alloc: std.mem.Allocator, root_path: []const u8, ops: ModPins.Ops, names: []const []u8) void {
    collectEach(root_path, ops, names);
    var sweep_ops = ops.store_ops;
    sweep_ops.lock_deadline_ms = 0;
    store.collectUninstalled(alloc, .{ .root_path = root_path, .ops = sweep_ops }) catch {};
}

pub fn freeCleanupNames(alloc: std.mem.Allocator, names: [][]u8) void {
    for (names) |name| alloc.free(name);
    if (names.len > 0) alloc.free(names);
}

pub fn collectDetached(alloc: std.mem.Allocator, root: []u8, names: [][]u8, ops: ModPins.Ops) void {
    const job = alloc.create(CleanupJob) catch {
        dropCleanup(alloc, root, names, "out of memory");
        return;
    };
    job.* = .{ .alloc = alloc, .root = root, .names = names, .ops = ops };
    if (comptime builtin.single_threaded) {
        alloc.destroy(job);
        dropCleanup(alloc, root, names, "threads are unavailable");
        return;
    }
    const thread = std.Thread.spawn(.{}, CleanupJob.run, .{job}) catch {
        job.release();
        debug_trace.logf("mods", "mod cleanup not started: thread unavailable; the next change of the mod collects", .{});
        return;
    };
    thread.detach();
}

const CleanupJob = struct {
    alloc: std.mem.Allocator,
    root: []u8,
    names: [][]u8,
    ops: ModPins.Ops,

    fn release(job: *CleanupJob) void {
        freeCleanupNames(job.alloc, job.names);
        job.alloc.free(job.root);
        job.alloc.destroy(job);
    }

    fn run(job: *CleanupJob) void {
        collectNames(job.alloc, job.root, job.ops, job.names);
        job.release();
    }
};

fn dropCleanup(alloc: std.mem.Allocator, root: []u8, names: [][]u8, reason: []const u8) void {
    freeCleanupNames(alloc, names);
    alloc.free(root);
    debug_trace.logf("mods", "mod cleanup not started: {s}; the next change of the mod collects", .{reason});
}

fn collectEach(root_path: []const u8, ops: ModPins.Ops, names: []const []u8) void {
    for (names) |mod_name| {
        _ = store.collect(.{ .root_path = root_path, .ops = ops.store_ops }, mod_name) catch {};
    }
}

fn findPinToken(items: []const pins.Pin, name: []const u8, token: *const [pins.token_hex_bytes]u8) bool {
    for (items) |item| {
        if (std.mem.eql(u8, item.name, name) and std.mem.eql(u8, &item.token, token)) {
            return true;
        }
    }
    return false;
}

fn formatListingProblem(alloc: std.mem.Allocator, name: []const u8, problem: store.ModProblem) ![]u8 {
    const reason: []const u8 = switch (problem) {
        .ambiguous => "has both enabled and disabled links",
        .bad_name => "invalid mod name",
        .not_symlink => "mod entry is not a symbolic link",
        .dangling => "mod link is broken",
        .no_manifest => "mod.json is missing",
        .bad_manifest => "mod.json could not be read",
        .name_mismatch => "mod.json names a different mod",
        .unreadable => "could not read mod",
    };
    return alloc.print("mod {s}: {s}.", .{ name, reason });
}
