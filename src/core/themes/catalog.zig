const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const experiments = @import("../config/experiments.zig");
const builtin = @import("builtin");
const build_options = @import("build_options");
const debug_trace = @import("../shared/debug_trace.zig");
const io_mod = @import("../shared/io.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const shared_theme = @import("../shared/theme.zig");
const sort_utils = @import("../shared/sort_utils.zig");
const text_utils = @import("../shared/text_utils.zig");
const mod_registry = @import("../mods/registry.zig");
const source = @import("source.zig");
const mods_mod = if (build_options.libfx) struct {} else @import("../mods/mods.zig");

const Allocator = std.mem.Allocator;

pub const Kind = enum { reserved, shipped, file, mod };

pub const Entry = struct {
    name: []const u8,
    kind: Kind,
    mod: ?[]const u8 = null,
    description: []const u8 = "",
    light: ?bool = null,
    problem: ?source.Problem = null,
};

pub const Clash = struct {
    name: []const u8,
    mods: []const []const u8,
};

const Stamp = struct {
    path: []const u8,
    inode: std.Io.File.INode,
    size: u64,
    mtime: i96,
    ctime: i96,
    inspection: source.Inspection,

    fn matches(self: Stamp, stat: std.Io.File.Stat) bool {
        return self.inode == stat.inode and self.size == stat.size and
            self.mtime == stat.mtime.nanoseconds and self.ctime == stat.ctime.nanoseconds;
    }
};

pub const Snapshot = struct {
    arena: std.heap.ArenaAllocator,
    entries: []const Entry = &.{},
    clashes: []const Clash = &.{},
    stamps: []const Stamp = &.{},

    pub fn deinit(self: *Snapshot) void {
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn find(self: *const Snapshot, name: []const u8) ?*const Entry {
        return findEntry(self.entries, name);
    }

    fn sameList(self: *const Snapshot, other: *const Snapshot) bool {
        if (self.entries.len != other.entries.len or self.clashes.len != other.clashes.len) return false;
        for (self.entries, other.entries) |a, b| {
            if (!std.mem.eql(u8, a.name, b.name) or a.kind != b.kind or a.light != b.light or a.problem != b.problem) return false;
            if (!std.mem.eql(u8, a.mod orelse "", b.mod orelse "")) return false;
        }
        for (self.clashes, other.clashes) |a, b| {
            if (!std.mem.eql(u8, a.name, b.name) or a.mods.len != b.mods.len) return false;
        }
        return true;
    }
};

pub const Dirs = struct {
    user: ?[]const u8 = null,
    mods: ?[]const u8 = null,

    pub fn ofProfile(alloc: Allocator) !Dirs {
        const home = io_mod.homeDir() orelse return .{};
        return .{
            .user = try profile_paths.rootPath(alloc, home, &.{"themes"}),
            .mods = if (experiments.on(.mods)) try profile_paths.modsDir(alloc, home) else null,
        };
    }
};

pub const max_files_per_folder = 500;

pub fn scan(gpa: Allocator, dirs: Dirs, previous: ?*const Snapshot, cancel: ?*const std.atomic.Value(bool)) !Snapshot {
    var snapshot: Snapshot = .{ .arena = .init(gpa) };
    errdefer snapshot.deinit();
    const arena = snapshot.arena.allocator();
    var entries: std.ArrayList(Entry) = .empty;
    var stamps: std.ArrayList(Stamp) = .empty;

    try entries.append(arena, .{ .name = "off", .kind = .reserved, .description = "the terminal's own colors" });
    try entries.append(arena, .{ .name = "fx", .kind = .reserved, .description = "fx's own colors, the default" });

    var scanner: FolderScanner = .{ .arena = arena, .gpa = gpa, .previous = previous, .stamps = &stamps, .cancel = cancel };
    var files: std.ArrayList(Entry) = .empty;
    if (dirs.user) |dir| try scanner.scanFolder(&files, dir, null);
    for (shared_theme.named_themes) |named| {
        if (findEntry(files.items, named.name) != null) continue;
        try entries.append(arena, .{ .name = named.name, .kind = .shipped, .description = named.description });
    }
    try entries.appendSlice(arena, files.items);

    var clashes: std.ArrayList(Clash) = .empty;
    if (comptime !build_options.libfx) {
        if (dirs.mods) |mods_dir| try scanner.scanMods(&entries, &clashes, mods_dir);
    }

    snapshot.entries = try entries.toOwnedSlice(arena);
    snapshot.clashes = try clashes.toOwnedSlice(arena);
    snapshot.stamps = try stamps.toOwnedSlice(arena);
    return snapshot;
}

const FolderScanner = struct {
    arena: Allocator,
    gpa: Allocator,
    previous: ?*const Snapshot,
    stamps: *std.ArrayList(Stamp),
    cancel: ?*const std.atomic.Value(bool),

    fn cancelled(self: *const FolderScanner) bool {
        const flag = self.cancel orelse return false;
        return flag.load(.acquire);
    }

    fn scanFolder(self: *FolderScanner, out: *std.ArrayList(Entry), dir_path: []const u8, mod_name: ?[]const u8) !void {
        const io = io_mod.getIo();
        var dir = std.Io.Dir.openDirAbsolute(io, dir_path, .{ .iterate = true }) catch |err| {
            if (err != error.FileNotFound and err != error.NotDir) {
                debug_trace.logf("theme", "theme_catalog_folder_unreadable err={s}", .{@errorName(err)});
            }
            return;
        };
        defer dir.close(io);
        const start = out.items.len;
        var it = dir.iterate();
        var listed: usize = 0;
        while (it.next(io) catch |err| blk: {
            debug_trace.logf("theme", "theme_catalog_listing_stopped err={s}", .{@errorName(err)});
            break :blk null;
        }) |item| {
            if (self.cancelled()) return;
            if (!std.mem.endsWith(u8, item.name, ".json") or item.name.len == ".json".len) continue;
            if (listed == max_files_per_folder) {
                debug_trace.logf("theme", "theme_catalog_folder_capped max={d}", .{max_files_per_folder});
                break;
            }
            listed += 1;
            const stem = item.name[0 .. item.name.len - ".json".len];
            try out.append(self.arena, try self.entryFor(dir, dir_path, stem, mod_name));
        }
        sort_utils.sort(Entry, out.items[start..], {}, entryLessThan);
    }

    fn entryFor(self: *FolderScanner, dir: std.Io.Dir, dir_path: []const u8, stem: []const u8, mod_name: ?[]const u8) !Entry {
        const kind: Kind = if (mod_name == null) .file else .mod;
        const mod = if (mod_name) |name| try self.arena.dupe(u8, name) else null;
        if (!source.validThemeName(stem)) {
            const shown = try self.arena.print("{f}", .{text_utils.terminalSafe(stem)});
            return .{ .name = shown, .kind = kind, .mod = mod, .problem = .bad_name };
        }
        const name = try self.arena.dupe(u8, stem);
        for (@import("themes.zig").reserved_values) |word| {
            if (std.ascii.eqlIgnoreCase(stem, word)) return .{ .name = name, .kind = kind, .mod = mod, .problem = .reserved_name };
        }
        const inspection = try self.inspect(dir, dir_path, stem, if (mod_name == null) .follow else .no_follow);
        return switch (inspection) {
            .light => |light| .{ .name = name, .kind = kind, .mod = mod, .light = light },
            .broken => |problem| .{ .name = name, .kind = kind, .mod = mod, .problem = problem },
            .absent => .{ .name = name, .kind = kind, .mod = mod, .problem = .unreadable },
        };
    }

    fn inspect(self: *FolderScanner, dir: std.Io.Dir, dir_path: []const u8, stem: []const u8, links: io_mod.FinalSymlinkPolicy) !source.Inspection {
        const io = io_mod.getIo();
        const file_name = try fmt_rt.allocPrint(self.arena, "{s}.json", .{stem});
        const path = try std.Io.Dir.path.join(self.arena, &.{ dir_path, file_name });
        const stat = dir.statFile(io, file_name, .{ .follow_symlinks = true }) catch
            return source.inspectFile(self.gpa, dir_path, stem, links);
        if (self.previous) |previous| {
            for (previous.stamps) |stamp| {
                if (std.mem.eql(u8, stamp.path, path) and stamp.matches(stat)) {
                    try self.stamps.append(self.arena, .{ .path = path, .inode = stat.inode, .size = stat.size, .mtime = stat.mtime.nanoseconds, .ctime = stat.ctime.nanoseconds, .inspection = stamp.inspection });
                    return stamp.inspection;
                }
            }
        }
        const inspection = try source.inspectFile(self.gpa, dir_path, stem, links);
        try self.stamps.append(self.arena, .{ .path = path, .inode = stat.inode, .size = stat.size, .mtime = stat.mtime.nanoseconds, .ctime = stat.ctime.nanoseconds, .inspection = inspection });
        return inspection;
    }

    fn scanMods(self: *FolderScanner, entries: *std.ArrayList(Entry), clashes: *std.ArrayList(Clash), mods_dir: []const u8) !void {
        const Ctx = struct { scanner: *FolderScanner, entries: *std.ArrayList(Entry), clashes: *std.ArrayList(Clash) };
        const Body = struct {
            fn run(ctx: Ctx, pinned: *const mods_mod.ModPins) anyerror!void {
                const scanner = ctx.scanner;
                for (pinned.problems) |problem| {
                    debug_trace.logf("theme", "mod_pin_skipped op=theme_catalog problem={s}", .{problem});
                }
                var roots = try pinned.roots(scanner.gpa, .themes);
                defer roots.deinit(scanner.gpa);
                var found: std.ArrayList(Entry) = .empty;
                for (roots.items) |root| {
                    if (scanner.cancelled()) return;
                    try scanner.scanFolder(&found, root.path, root.mod_name);
                }
                const before = ctx.entries.items.len;
                for (found.items) |entry| {
                    if (hasFileEntry(ctx.entries.items[0..before], entry.name)) continue;
                    var owners: std.ArrayList([]const u8) = .empty;
                    for (found.items) |other| {
                        if (std.mem.eql(u8, other.name, entry.name)) try owners.append(scanner.arena, other.mod.?);
                    }
                    if (entry.problem == .reserved_name or entry.problem == .bad_name) {
                        if (std.mem.eql(u8, owners.items[0], entry.mod.?)) try ctx.entries.append(scanner.arena, entry);
                        continue;
                    }
                    const shipped_index = for (ctx.entries.items, 0..) |earlier, index| {
                        if (earlier.kind == .shipped and std.mem.eql(u8, earlier.name, entry.name)) break index;
                    } else null;
                    if (owners.items.len == 1) {
                        if (shipped_index) |index| ctx.entries.items[index] = entry else try ctx.entries.append(scanner.arena, entry);
                        continue;
                    }
                    if (!std.mem.eql(u8, owners.items[0], entry.mod.?)) continue;
                    try ctx.clashes.append(scanner.arena, .{ .name = entry.name, .mods = try owners.toOwnedSlice(scanner.arena) });
                    if (shipped_index == null) {
                        try ctx.entries.append(scanner.arena, .{ .name = entry.name, .kind = .mod, .problem = .in_two_mods });
                    }
                }
            }
        };
        mods_mod.withPinnedMods(self.gpa, mods_dir, Ctx{ .scanner = self, .entries = entries, .clashes = clashes }, void, Body.run) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => debug_trace.logf("theme", "mod_pins_load_failed op=theme_catalog err={s}", .{@errorName(err)}),
        };
    }
};

fn findEntry(entries: []const Entry, name: []const u8) ?*const Entry {
    for (entries) |*entry| {
        if (std.mem.eql(u8, entry.name, name)) return entry;
    }
    return null;
}

fn hasFileEntry(entries: []const Entry, name: []const u8) bool {
    for (entries) |entry| {
        if (entry.kind == .file and std.mem.eql(u8, entry.name, name)) return true;
    }
    return false;
}

fn entryLessThan(_: void, a: Entry, b: Entry) bool {
    return std.ascii.lessThanIgnoreCase(a.name, b.name);
}

pub fn describe(alloc: Allocator, entry: *const Entry) ![]const u8 {
    const owner: []const u8 = switch (entry.kind) {
        .reserved, .shipped => return entry.description,
        .file => "your file",
        .mod => if (entry.mod) |mod| try alloc.print("mod {f}", .{text_utils.terminalSafe(mod)}) else "a mod",
    };
    if (entry.problem) |problem| {
        if (problem == .in_two_mods) return "more than one mod has it";
        return fmt_rt.allocPrint(alloc, "{s}{s} {s}", .{ owner, if (entry.kind == .mod) "'s file" else "", problem.text() });
    }
    const mode = if (entry.light) |light| (if (light) ", light" else ", dark") else "";
    return fmt_rt.allocPrint(alloc, "{s}{s}", .{ owner, mode });
}

pub const Live = struct {
    snapshot: ?Snapshot = null,
    task: ?*ScanTask = null,
    rescan: bool = false,
    rows_arena: ?std.heap.ArenaAllocator = null,
    rows: []const mod_registry.ArgumentCompletion = &.{},
    rows_current_buf: [64]u8 = undefined,
    rows_current_len: usize = 0,
    rows_stale: bool = true,
    on_theme: bool = false,
    scanned: bool = false,

    pub fn deinit(self: *Live, gpa: Allocator) void {
        if (self.task) |task| task.finish(gpa);
        if (self.snapshot) |*snapshot| snapshot.deinit();
        if (self.rows_arena) |*arena| arena.deinit();
        self.* = .{};
    }

    pub fn current(self: *Live, gpa: Allocator) !*const Snapshot {
        if (self.snapshot == null) self.snapshot = try scan(gpa, .{}, null, null);
        return &self.snapshot.?;
    }

    pub fn requestScan(self: *Live, gpa: Allocator) void {
        if (self.task != null) {
            self.rescan = true;
            return;
        }
        const previous = self.current(gpa) catch |err| {
            debug_trace.logf("theme", "theme_catalog_scan_start_failed err={s}", .{@errorName(err)});
            return;
        };
        self.task = ScanTask.start(gpa, previous) catch |err| blk: {
            debug_trace.logf("theme", "theme_catalog_scan_start_failed err={s}", .{@errorName(err)});
            break :blk null;
        };
    }

    pub fn poll(self: *Live, gpa: Allocator) bool {
        const task = self.task orelse return false;
        if (!task.done.load(.acquire)) return false;
        self.task = null;
        var changed = false;
        if (task.take(gpa)) |next| {
            var fresh = next;
            if (self.snapshot) |*old| {
                changed = !old.sameList(&fresh);
                old.deinit();
            } else {
                changed = true;
            }
            self.snapshot = fresh;
            if (changed) self.rows_stale = true;
        }
        if (self.rescan) {
            self.rescan = false;
            self.requestScan(gpa);
        }
        return changed;
    }

    pub fn collect(self: *Live, gpa: Allocator, input: []const u8, marked: []const u8) bool {
        const command = std.mem.trimStart(u8, input, " \t");
        const on = std.mem.startsWith(u8, command, "/theme") and
            (command.len == "/theme".len or command["/theme".len] == ' ');
        if (!self.scanned or (on and !self.on_theme)) self.requestScan(gpa);
        self.scanned = true;
        self.on_theme = on;
        var changed = self.poll(gpa);
        if (self.markCurrent(gpa, marked)) changed = true;
        return changed;
    }

    pub fn completions(self: *const Live) []const mod_registry.ArgumentCompletion {
        return self.rows;
    }

    fn markCurrent(self: *Live, gpa: Allocator, marked: []const u8) bool {
        const same_mark = std.mem.eql(u8, self.rows_current_buf[0..self.rows_current_len], marked);
        if (!self.rows_stale and same_mark) return false;
        const list = self.current(gpa) catch |err| {
            debug_trace.logf("theme", "theme_rows_failed err={s}", .{@errorName(err)});
            return false;
        };
        var next: std.heap.ArenaAllocator = .init(gpa);
        const rows = buildRows(next.allocator(), list.entries, marked) catch |err| {
            next.deinit();
            debug_trace.logf("theme", "theme_rows_failed err={s}", .{@errorName(err)});
            return false;
        };
        if (self.rows_arena) |*old| old.deinit();
        self.rows_arena = next;
        self.rows = rows;
        self.rows_current_len = @min(marked.len, self.rows_current_buf.len);
        @memcpy(self.rows_current_buf[0..self.rows_current_len], marked[0..self.rows_current_len]);
        self.rows_stale = false;
        return true;
    }
};

fn buildRows(alloc: Allocator, entries: []const Entry, current: []const u8) ![]const mod_registry.ArgumentCompletion {
    const rows = try alloc.alloc(mod_registry.ArgumentCompletion, entries.len);
    var next: usize = 0;
    for ([_]bool{ false, true }) |broken| {
        for (entries) |*entry| {
            if ((entry.problem != null) != broken) continue;
            const description = try describe(alloc, entry);
            rows[next] = .{
                .full = try fmt_rt.allocPrint(alloc, "/theme {s}", .{entry.name}),
                .description = if (entry.problem == null and std.mem.eql(u8, entry.name, current))
                    try fmt_rt.allocPrint(alloc, "{s} · current", .{description})
                else
                    description,
            };
            next += 1;
        }
    }
    return rows;
}

const ScanTask = struct {
    future: ?std.Io.Future(void) = null,
    done: std.atomic.Value(bool) = .init(false),
    cancel: std.atomic.Value(bool) = .init(false),
    previous: *const Snapshot,
    dirs_arena: std.heap.ArenaAllocator,
    dirs: Dirs = .{},
    result: ?Snapshot = null,

    fn start(gpa: Allocator, previous: *const Snapshot) !*ScanTask {
        const task = try gpa.create(ScanTask);
        errdefer gpa.destroy(task);
        task.* = .{ .previous = previous, .dirs_arena = .init(gpa) };
        errdefer task.dirs_arena.deinit();
        task.dirs = try Dirs.ofProfile(task.dirs_arena.allocator());
        if (comptime builtin.single_threaded) {
            task.run(gpa);
            return task;
        }
        task.future = std.Io.concurrent(io_mod.getIo(), run, .{ task, gpa }) catch |err| blk: {
            debug_trace.logf("theme", "theme_catalog_scan_inline err={s}", .{@errorName(err)});
            task.run(gpa);
            break :blk null;
        };
        return task;
    }

    fn run(self: *ScanTask, gpa: Allocator) void {
        self.result = scan(gpa, self.dirs, self.previous, &self.cancel) catch |err| blk: {
            debug_trace.logf("theme", "theme_catalog_scan_failed err={s}", .{@errorName(err)});
            break :blk null;
        };
        self.done.store(true, .release);
    }

    fn take(self: *ScanTask, gpa: Allocator) ?Snapshot {
        if (self.future) |*future| future.await(io_mod.getIo());
        const result = self.result;
        self.dirs_arena.deinit();
        gpa.destroy(self);
        return result;
    }

    fn finish(self: *ScanTask, gpa: Allocator) void {
        self.cancel.store(true, .release);
        var result = self.take(gpa);
        if (result) |*snapshot| snapshot.deinit();
    }
};
