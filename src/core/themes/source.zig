const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const experiments = @import("../config/experiments.zig");
const build_options = @import("build_options");
const debug_trace = @import("../shared/debug_trace.zig");
const io_mod = @import("../shared/io.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const shared_theme = @import("../shared/theme.zig");
const mods_mod = if (build_options.libfx) struct {} else @import("../mods/mods.zig");

pub const LoadError = error{ InvalidName, ThemeNotFound, InvalidTheme, OutOfMemory };

pub fn siblingName(alloc: std.mem.Allocator, name: []const u8, want_light: bool) !?[]const u8 {
    const suffixes = [_][]const u8{ "-dark", "-light", "_dark", "_light" };
    for (suffixes) |suffix| {
        if (name.len <= suffix.len) continue;
        const tail = name[name.len - suffix.len ..];
        if (!std.ascii.eqlIgnoreCase(tail, suffix)) continue;
        const is_light_suffix = std.mem.find(u8, suffix, "light") != null;
        if (is_light_suffix == want_light) return null;
        const base = name[0 .. name.len - suffix.len];
        const replacement: []const u8 = if (std.ascii.isUpper(tail[1]))
            (if (want_light) "Light" else "Dark")
        else
            (if (want_light) "light" else "dark");
        return try fmt_rt.allocPrint(alloc, "{s}{s}{s}", .{ base, suffix[0..1], replacement });
    }
    return null;
}

pub const Problem = enum {
    not_json,
    not_a_theme,
    too_large,
    not_a_file,
    unreadable,
    dangling_link,
    in_two_mods,
    reserved_name,
    bad_name,

    pub fn text(self: Problem) []const u8 {
        return switch (self) {
            .not_json => "is not valid JSON",
            .not_a_theme => "is not a theme fx can read",
            .too_large => "is over 1 MB",
            .not_a_file => "is not a file",
            .unreadable => "can't be read",
            .dangling_link => "links to a file that is gone",
            .in_two_mods => "is in more than one mod",
            .reserved_name => "has a name fx keeps for its own values",
            .bad_name => "has a name /theme can't take",
        };
    }
};

const max_file_name_bytes = max_theme_name_bytes + 1;
const max_mod_name_bytes = 64;

pub const Broken = struct {
    problem: Problem,
    file_buf: [max_file_name_bytes]u8 = undefined,
    file_len: usize = 0,
    mod_buf: [max_mod_name_bytes]u8 = undefined,
    mod_len: usize = 0,

    pub fn init(problem: Problem, file_name: []const u8, mod_name: ?[]const u8) Broken {
        var broken: Broken = .{ .problem = problem };
        broken.file_len = @min(file_name.len, broken.file_buf.len);
        @memcpy(broken.file_buf[0..broken.file_len], file_name[0..broken.file_len]);
        if (mod_name) |text| {
            broken.mod_len = @min(text.len, broken.mod_buf.len);
            @memcpy(broken.mod_buf[0..broken.mod_len], text[0..broken.mod_len]);
        }
        return broken;
    }

    pub fn file(self: *const Broken) []const u8 {
        return self.file_buf[0..self.file_len];
    }

    pub fn mod(self: *const Broken) ?[]const u8 {
        return if (self.mod_len == 0) null else self.mod_buf[0..self.mod_len];
    }
};

pub const Resolved = union(enum) {
    theme: shared_theme.Theme,
    other_mode,
    missing,
    broken: Broken,

    pub fn loaded(self: Resolved) ?shared_theme.Theme {
        return switch (self) {
            .theme => |theme| theme,
            else => null,
        };
    }
};

pub const PinnedSource = if (build_options.libfx) struct {
    pub fn deinit(_: *@This(), _: std.mem.Allocator) void {}

    pub fn resolve(
        _: *@This(),
        _: std.mem.Allocator,
        theme_alloc: std.mem.Allocator,
        name: []const u8,
        terminal_light: bool,
        options: shared_theme.ParseOptions,
    ) LoadError!Resolved {
        return resolveStateless(theme_alloc, name, terminal_light, options);
    }

    pub fn filesStamp(_: *const @This(), _: []const u8) ?u64 {
        return null;
    }
} else struct {
    kind: enum { uninitialized, none, user, mod, clash } = .uninitialized,
    pin: ?mods_mod.Pin = null,
    themes_dir: ?[]u8 = null,
    io: std.Io = undefined,
    bound_name_buf: [max_theme_name_bytes]u8 = undefined,
    bound_name_len: usize = 0,

    pub fn deinit(self: *@This(), alloc: std.mem.Allocator) void {
        if (self.pin) |*p| p.release(alloc, self.io);
        if (self.themes_dir) |dir| alloc.free(dir);
        self.* = .{};
    }

    pub fn resolve(
        self: *@This(),
        source_alloc: std.mem.Allocator,
        theme_alloc: std.mem.Allocator,
        name: []const u8,
        terminal_light: bool,
        options: shared_theme.ParseOptions,
    ) LoadError!Resolved {
        const home = io_mod.homeDir();
        const user_dir = if (home) |h| try profile_paths.rootPath(theme_alloc, h, &.{"themes"}) else null;
        defer if (user_dir) |d| theme_alloc.free(d);
        const mods_dir = if (home != null and experiments.on(.mods)) try profile_paths.modsDir(theme_alloc, home.?) else null;
        defer if (mods_dir) |d| theme_alloc.free(d);
        return self.resolveIn(source_alloc, theme_alloc, user_dir, mods_dir, name, terminal_light, options);
    }

    pub fn resolveIn(
        self: *@This(),
        source_alloc: std.mem.Allocator,
        theme_alloc: std.mem.Allocator,
        user_themes_dir: ?[]const u8,
        mods_dir: ?[]const u8,
        name: []const u8,
        terminal_light: bool,
        options: shared_theme.ParseOptions,
    ) LoadError!Resolved {
        if (!validThemeName(name)) {
            debug_trace.logf("theme", "custom_theme_load_failed name={s} err=InvalidName", .{name});
            return .missing;
        }
        if (self.kind != .uninitialized and !std.mem.eql(u8, self.bound_name_buf[0..self.bound_name_len], name)) {
            self.deinit(source_alloc);
        }
        switch (self.kind) {
            .none => return resolveShipped(theme_alloc, name, terminal_light, options),
            .clash => return .{ .broken = .init(.in_two_mods, name, null) },
            .user, .mod => {
                const dir = self.themes_dir orelse return .missing;
                return resolveFromDir(theme_alloc, dir, name, self.modName(), terminal_light, options);
            },
            .uninitialized => {},
        }
        @memcpy(self.bound_name_buf[0..name.len], name);
        self.bound_name_len = name.len;

        if (user_themes_dir) |dir| {
            if (try hasThemeFileInDir(theme_alloc, dir, name)) {
                self.themes_dir = try source_alloc.dupe(u8, dir);
                self.kind = .user;
                return resolveFromDir(theme_alloc, dir, name, null, terminal_light, options);
            }
        }

        if (mods_dir) |m_dir| {
            switch (try self.bindModSource(source_alloc, m_dir, name)) {
                .bound => {
                    const dir = self.themes_dir orelse return .missing;
                    return resolveFromDir(theme_alloc, dir, name, self.modName(), terminal_light, options);
                },
                .clash => if (shared_theme.namedTheme(name) == null) {
                    self.kind = .clash;
                    return .{ .broken = .init(.in_two_mods, name, null) };
                },
                .none => {},
            }
        }

        self.kind = .none;
        return resolveShipped(theme_alloc, name, terminal_light, options);
    }

    pub fn filesStamp(self: *const @This(), name: []const u8) ?u64 {
        if (self.kind != .user and self.kind != .mod) return null;
        if (!std.mem.eql(u8, self.bound_name_buf[0..self.bound_name_len], name)) return null;
        const dir_path = self.themes_dir orelse return null;
        const io = io_mod.getIo();
        var hasher = std.hash.Wyhash.init(0);
        var dir = std.Io.Dir.openDirAbsolute(io, dir_path, .{}) catch return hasher.final();
        defer dir.close(io);
        var names_buf: [4 * (max_file_name_bytes + ".json".len)]u8 = undefined;
        var names: std.heap.FixedBufferAllocator = .init(&names_buf);
        const alloc = names.allocator();
        const candidates = [_]?[]const u8{
            name,
            siblingName(alloc, name, true) catch null,
            siblingName(alloc, name, false) catch null,
        };
        for (candidates) |candidate| {
            const stem = candidate orelse continue;
            var file_buf: [max_file_name_bytes + ".json".len + 1]u8 = undefined;
            const file_name = fmt_rt.bufPrint(&file_buf, "{s}.json", .{stem}) catch continue;
            hasher.update(file_name);
            const stat = dir.statFile(io, file_name, .{ .follow_symlinks = true }) catch |err| {
                hasher.update(@errorName(err));
                continue;
            };
            hasher.update(std.mem.asBytes(&stat.inode));
            hasher.update(std.mem.asBytes(&stat.size));
            hasher.update(std.mem.asBytes(&stat.mtime.nanoseconds));
            hasher.update(std.mem.asBytes(&stat.ctime.nanoseconds));
        }
        return hasher.final();
    }

    fn modName(self: *const @This()) ?[]const u8 {
        return if (self.pin) |p| p.name else null;
    }

    fn bindModSource(self: *@This(), alloc: std.mem.Allocator, mods_dir: []const u8, name: []const u8) !enum { none, bound, clash } {
        const set = mods_mod.loadModPins(alloc, mods_dir) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                debug_trace.logf("theme", "mod_pins_load_failed name={s} err={s}", .{ name, @errorName(err) });
                return .none;
            },
        };
        var transferred_idx: ?usize = null;
        defer {
            for (set.pins, 0..) |*p, idx| {
                if (transferred_idx == idx) {
                    continue;
                }
                p.release(alloc, set.io);
            }
            if (set.pins.len > 0) alloc.free(set.pins);
            for (set.problems) |problem| alloc.free(problem);
            if (set.problems.len > 0) alloc.free(set.problems);
            if (set.resolved_root) |r| alloc.free(r);
        }

        for (set.problems) |problem| {
            debug_trace.logf("theme", "mod_pin_skipped problem={s}", .{problem});
        }

        var matches: std.ArrayList(usize) = .empty;
        defer matches.deinit(alloc);
        for (set.pins, 0..) |p, idx| {
            const themes_dir = try std.Io.Dir.path.join(alloc, &.{ p.path, "themes" });
            defer alloc.free(themes_dir);
            if (try hasThemeFileInDir(alloc, themes_dir, name)) {
                try matches.append(alloc, idx);
            }
        }

        if (matches.items.len == 0) return .none;
        if (matches.items.len >= 2) {
            var mod_list: std.ArrayList(u8) = .empty;
            defer mod_list.deinit(alloc);
            for (matches.items, 0..) |idx, pos| {
                if (pos > 0) try mod_list.appendSlice(alloc, ",");
                try mod_list.appendSlice(alloc, set.pins[idx].name);
            }
            debug_trace.logf("theme", "custom_theme_mod_clash name={s} mods={s}", .{ name, mod_list.items });
            return .clash;
        }

        const match_idx = matches.items[0];
        const chosen_themes_dir = try std.Io.Dir.path.join(alloc, &.{ set.pins[match_idx].path, "themes" });
        errdefer alloc.free(chosen_themes_dir);

        self.pin = set.pins[match_idx];
        self.io = set.io;
        self.themes_dir = chosen_themes_dir;
        self.kind = .mod;
        transferred_idx = match_idx;
        return .bound;
    }
};

fn hasThemeFileInDir(alloc: std.mem.Allocator, dir_path: []const u8, name: []const u8) !bool {
    var dir = std.Io.Dir.openDirAbsolute(io_mod.getIo(), dir_path, .{}) catch |err| {
        if (err != error.FileNotFound and err != error.NotDir) {
            debug_trace.logf("theme", "theme_dir_open_failed err={s}", .{@errorName(err)});
        }
        return false;
    };
    defer dir.close(io_mod.getIo());
    const file_name = try fmt_rt.allocPrint(alloc, "{s}.json", .{name});
    defer alloc.free(file_name);
    _ = dir.statFile(io_mod.getIo(), file_name, .{ .follow_symlinks = false }) catch |err| return switch (err) {
        error.FileNotFound, error.NotDir => false,
        else => true,
    };
    return true;
}

fn resolveFromDir(
    alloc: std.mem.Allocator,
    dir_path: []const u8,
    name: []const u8,
    mod_name: ?[]const u8,
    terminal_light: bool,
    options: shared_theme.ParseOptions,
) LoadError!Resolved {
    const links: io_mod.FinalSymlinkPolicy = if (mod_name == null) .follow else .no_follow;
    switch (try readThemeFile(alloc, dir_path, name, options, links)) {
        .absent => return .missing,
        .broken => |problem| {
            debug_trace.logf("theme", "custom_theme_load_failed name={s} problem={s}", .{ name, @tagName(problem) });
            return .{ .broken = .init(problem, name, mod_name) };
        },
        .theme => |theme| if (theme.light == terminal_light) return .{ .theme = theme },
    }
    if (siblingName(alloc, name, terminal_light) catch null) |sibling| {
        defer alloc.free(sibling);
        switch (try readThemeFile(alloc, dir_path, sibling, options, links)) {
            .absent => {},
            .broken => |problem| {
                debug_trace.logf("theme", "theme_sibling_load_failed name={s} problem={s}", .{ sibling, @tagName(problem) });
                return .{ .broken = .init(problem, sibling, mod_name) };
            },
            .theme => |swapped| {
                if (swapped.light == terminal_light) {
                    debug_trace.logf("theme", "theme_variant_swapped from={s} to={s}", .{ name, sibling });
                    return .{ .theme = swapped };
                }
                debug_trace.logf("theme", "theme_sibling_variant_mismatch name={s}", .{sibling});
            },
        }
    }
    debug_trace.logf("theme", "theme_variant_fallback name={s} terminal_light={s}", .{ name, if (terminal_light) "true" else "false" });
    return .other_mode;
}

pub fn resolveNamed(alloc: std.mem.Allocator, name: []const u8, terminal_light: bool, options: shared_theme.ParseOptions) LoadError!Resolved {
    var source: PinnedSource = .{};
    defer source.deinit(alloc);
    return source.resolve(alloc, alloc, name, terminal_light, options);
}

fn resolveStateless(alloc: std.mem.Allocator, name: []const u8, terminal_light: bool, options: shared_theme.ParseOptions) LoadError!Resolved {
    if (!validThemeName(name)) return .missing;
    if (io_mod.homeDir()) |home| {
        const dir_path = try profile_paths.rootPath(alloc, home, &.{"themes"});
        defer alloc.free(dir_path);
        if (try hasThemeFileInDir(alloc, dir_path, name)) return resolveFromDir(alloc, dir_path, name, null, terminal_light, options);
    }
    return resolveShipped(alloc, name, terminal_light, options);
}

fn resolveShipped(alloc: std.mem.Allocator, name: []const u8, terminal_light: bool, options: shared_theme.ParseOptions) LoadError!Resolved {
    const named = shared_theme.namedTheme(name) orelse {
        debug_trace.logf("theme", "custom_theme_load_failed name={s} err=ThemeNotFound", .{name});
        return .missing;
    };
    return .{ .theme = try parseNamed(alloc, named.bytes(terminal_light), name, options) };
}

pub const Check = union(enum) {
    loads,
    missing,
    broken: Broken,
};

pub fn check(gpa: std.mem.Allocator, name: []const u8, terminal_light: bool) error{OutOfMemory}!Check {
    if (!validThemeName(name)) return .missing;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var source: PinnedSource = .{};
    defer source.deinit(arena.allocator());
    const resolved = source.resolve(arena.allocator(), arena.allocator(), name, terminal_light, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .missing,
    };
    return switch (resolved) {
        .theme, .other_mode => .loads,
        .missing => .missing,
        .broken => |broken| .{ .broken = broken },
    };
}

const max_theme_name_bytes = 64;

pub fn validThemeName(name: []const u8) bool {
    if (name.len == 0 or name.len > max_theme_name_bytes) return false;
    for (name) |byte| {
        const ok = std.ascii.isAlphanumeric(byte) or byte == '-' or byte == '_' or byte == '.';
        if (!ok) return false;
    }
    return !std.mem.eql(u8, name, ".") and !std.mem.eql(u8, name, "..");
}

pub const Inspection = union(enum) {
    light: bool,
    broken: Problem,
    absent,
};

pub fn inspectFile(gpa: std.mem.Allocator, dir_path: []const u8, name: []const u8, links: io_mod.FinalSymlinkPolicy) error{OutOfMemory}!Inspection {
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const read = readThemeFile(scratch.allocator(), dir_path, name, .{}, links) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .broken = .not_a_theme },
    };
    return switch (read) {
        .theme => |theme| .{ .light = theme.light },
        .broken => |problem| .{ .broken = problem },
        .absent => .absent,
    };
}

const FileRead = union(enum) {
    theme: shared_theme.Theme,
    absent,
    broken: Problem,
};

fn readThemeFile(alloc: std.mem.Allocator, dir_path: []const u8, name: []const u8, options: shared_theme.ParseOptions, links: io_mod.FinalSymlinkPolicy) LoadError!FileRead {
    if (!validThemeName(name)) return .absent;
    var dir = std.Io.Dir.openDirAbsolute(io_mod.getIo(), dir_path, .{}) catch return .absent;
    defer dir.close(io_mod.getIo());

    const file_name = try alloc.print("{s}.json", .{name});
    defer alloc.free(file_name);
    var file = io_mod.openExistingReadOnlyRegularFile(dir, file_name, links) catch |err| return switch (err) {
        error.FileNotFound, error.NotDir => if (dir.statFile(io_mod.getIo(), file_name, .{ .follow_symlinks = false })) |_|
            .{ .broken = .dangling_link }
        else |_|
            .absent,
        error.DurablePathUnsafe, error.IsDir, error.SymLinkLoop => .{ .broken = .not_a_file },
        else => .{ .broken = .unreadable },
    };
    defer file.close(io_mod.getIo());
    const stat = file.stat(io_mod.getIo()) catch return .{ .broken = .unreadable };
    if (stat.size > shared_theme.max_theme_bytes) return .{ .broken = .too_large };
    const bytes = io_mod.readFileToEnd(alloc, &file, shared_theme.max_theme_bytes) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.StreamTooLong => .{ .broken = .too_large },
        else => .{ .broken = .unreadable },
    };
    defer alloc.free(bytes);
    if (!try std.json.validate(alloc, bytes)) return .{ .broken = .not_json };
    const theme = parseNamed(alloc, bytes, name, options) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => .{ .broken = .not_a_theme },
    };
    return .{ .theme = theme };
}

fn parseNamed(alloc: std.mem.Allocator, bytes: []const u8, name: []const u8, options: shared_theme.ParseOptions) LoadError!shared_theme.Theme {
    var theme = try shared_theme.parse(alloc, bytes, options);
    if (std.mem.eql(u8, theme.name, shared_theme.builtin(theme.light).name)) theme.name = try alloc.dupe(u8, name);
    return theme;
}
