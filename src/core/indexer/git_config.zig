const std = @import("std");
const io_mod = @import("../shared/io.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const bounded_read = @import("bounded_read.zig");
const layout_mod = @import("layout.zig");
const wildmatch = @import("wildmatch.zig");

const Allocator = std.mem.Allocator;

const max_config_file_bytes: usize = 1024 * 1024;
const max_include_depth: usize = 10;
const max_config_files: usize = 64;
const max_config_total_bytes: usize = max_config_file_bytes;

pub const Entry = struct {
    section: []const u8,
    subsection: ?[]const u8,
    name: []const u8,
    value: ?[]const u8,
};

pub const ParseError = error{ OutOfMemory, InvalidConfig };

const Reader = struct {
    text: []const u8,
    pos: usize = 0,
    eof: bool = false,

    fn next(self: *Reader) u8 {
        if (self.pos >= self.text.len) {
            self.eof = true;
            return '\n';
        }
        const c = self.text[self.pos];
        self.pos += 1;
        if (c == '\r' and self.pos < self.text.len and self.text[self.pos] == '\n') {
            self.pos += 1;
            return '\n';
        }
        return c;
    }
};

fn isSpace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == '\r';
}

fn isKeyChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '-';
}

pub fn parse(arena: Allocator, text: []const u8) ParseError![]Entry {
    var reader: Reader = .{ .text = text };
    if (std.mem.startsWith(u8, text, "\xef\xbb\xbf")) reader.pos = 3;
    var entries: std.ArrayList(Entry) = .empty;
    var section: ?[]const u8 = null;
    var subsection: ?[]const u8 = null;
    var comment = false;
    while (true) {
        const c = reader.next();
        if (c == '\n') {
            if (reader.eof) break;
            comment = false;
            continue;
        }
        if (comment or isSpace(c)) continue;
        if (c == '#' or c == ';') {
            comment = true;
            continue;
        }
        if (c == '[') {
            const header = try parseHeader(arena, &reader);
            section = header.section;
            subsection = header.subsection;
            continue;
        }
        if (!std.ascii.isAlphabetic(c)) return error.InvalidConfig;
        const current_section = section orelse return error.InvalidConfig;

        var name: std.ArrayList(u8) = .empty;
        try name.append(arena, std.ascii.toLower(c));
        var ch: u8 = undefined;
        while (true) {
            ch = reader.next();
            if (reader.eof or !isKeyChar(ch)) break;
            try name.append(arena, std.ascii.toLower(ch));
        }
        while (ch == ' ' or ch == '\t') ch = reader.next();
        var value: ?[]const u8 = null;
        if (ch != '\n') {
            if (ch != '=') return error.InvalidConfig;
            value = try parseValue(arena, &reader);
        }
        try entries.append(arena, .{
            .section = current_section,
            .subsection = subsection,
            .name = try name.toOwnedSlice(arena),
            .value = value,
        });
    }
    return entries.toOwnedSlice(arena);
}

const Header = struct { section: []const u8, subsection: ?[]const u8 };

fn parseHeader(arena: Allocator, reader: *Reader) ParseError!Header {
    var base: std.ArrayList(u8) = .empty;
    var quoted: ?[]const u8 = null;
    while (true) {
        const c = reader.next();
        if (reader.eof) return error.InvalidConfig;
        if (c == ']') break;
        if (isSpace(c)) {
            var ch = c;
            while (true) {
                if (ch == '\n') return error.InvalidConfig;
                ch = reader.next();
                if (!isSpace(ch)) break;
            }
            if (ch != '"') return error.InvalidConfig;
            var sub: std.ArrayList(u8) = .empty;
            while (true) {
                var q = reader.next();
                if (q == '\n') return error.InvalidConfig;
                if (q == '"') break;
                if (q == '\\') {
                    q = reader.next();
                    if (q == '\n') return error.InvalidConfig;
                }
                try sub.append(arena, q);
            }
            if (reader.next() != ']') return error.InvalidConfig;
            quoted = try sub.toOwnedSlice(arena);
            break;
        }
        if (!isKeyChar(c) and c != '.') return error.InvalidConfig;
        try base.append(arena, std.ascii.toLower(c));
    }
    if (base.items.len == 0) return error.InvalidConfig;
    const dot = std.mem.findScalar(u8, base.items, '.');
    const section = if (dot) |i| base.items[0..i] else base.items;
    if (section.len == 0) return error.InvalidConfig;
    const dotted_rest: ?[]const u8 = if (dot) |i| base.items[i + 1 ..] else null;
    const subsection: ?[]const u8 = if (quoted) |q|
        (if (dotted_rest) |rest| try std.mem.concat(arena, u8, &.{ rest, ".", q }) else q)
    else
        dotted_rest;
    return .{ .section = section, .subsection = subsection };
}

fn parseValue(arena: Allocator, reader: *Reader) ParseError![]const u8 {
    var value: std.ArrayList(u8) = .empty;
    var quote = false;
    var comment = false;
    var trim_len: usize = 0;
    while (true) {
        var c = reader.next();
        if (c == '\n') {
            if (quote) return error.InvalidConfig;
            if (trim_len != 0) value.shrinkRetainingCapacity(trim_len);
            return value.toOwnedSlice(arena);
        }
        if (comment) continue;
        if (isSpace(c) and !quote) {
            if (trim_len == 0) trim_len = value.items.len;
            if (value.items.len != 0) try value.append(arena, c);
            continue;
        }
        if (!quote and (c == ';' or c == '#')) {
            comment = true;
            continue;
        }
        trim_len = 0;
        if (c == '\\') {
            c = reader.next();
            switch (c) {
                '\n' => continue,
                't' => c = '\t',
                'b' => c = 0x08,
                'n' => c = '\n',
                '\\', '"' => {},
                else => return error.InvalidConfig,
            }
            try value.append(arena, c);
            continue;
        }
        if (c == '"') {
            quote = !quote;
            continue;
        }
        try value.append(arena, c);
    }
}

pub fn parseBool(value: ?[]const u8) ?bool {
    const v = value orelse return true;
    if (v.len == 0) return false;
    for ([_][]const u8{ "true", "yes", "on" }) |word| {
        if (std.ascii.eqlIgnoreCase(v, word)) return true;
    }
    for ([_][]const u8{ "false", "no", "off" }) |word| {
        if (std.ascii.eqlIgnoreCase(v, word)) return false;
    }
    const number = std.fmt.parseInt(i64, v, 10) catch return null;
    return number != 0;
}

pub const Scope = enum { system, global, local, worktree };

pub const Mode = enum { values, every_include };

pub const LoadedEntry = struct {
    entry: Entry,
    scope: Scope,
};

pub const Unavailable = struct {
    path: []const u8,
    reason: []const u8,
};

pub const ReadPath = struct {
    path: []const u8,
    follow_symlinks: bool,
};

pub const Loaded = struct {
    entries: []const LoadedEntry,
    unavailable: []const Unavailable,
    paths: []const ReadPath = &.{},

    pub fn last(self: Loaded, section: []const u8, subsection: ?[]const u8, name: []const u8) ?*const Entry {
        const loaded = self.lastLoaded(section, subsection, name) orelse return null;
        return &loaded.entry;
    }

    pub fn lastLoaded(self: Loaded, section: []const u8, subsection: ?[]const u8, name: []const u8) ?*const LoadedEntry {
        var i = self.entries.len;
        while (i > 0) {
            i -= 1;
            const loaded = &self.entries[i];
            if (keyMatches(&loaded.entry, section, subsection, name)) return loaded;
        }
        return null;
    }
};

fn keyMatches(entry: *const Entry, section: []const u8, subsection: ?[]const u8, name: []const u8) bool {
    if (!std.mem.eql(u8, entry.section, section) or !std.mem.eql(u8, entry.name, name)) return false;
    if (subsection) |want| {
        const have = entry.subsection orelse return false;
        return std.mem.eql(u8, have, want);
    }
    return entry.subsection == null;
}

pub const environment_names = [_][]const u8{ "HOME", "XDG_CONFIG_HOME", "GIT_CONFIG_GLOBAL", "GIT_CONFIG_SYSTEM", "GIT_CONFIG_NOSYSTEM" };

pub const Context = struct {
    home: ?[]const u8 = null,
    xdg_config_home: ?[]const u8 = null,
    global_override: ?[]const u8 = null,
    system_path: []const u8 = "/etc/gitconfig",
    no_system: bool = false,
    layout: ?layout_mod.Layout = null,
    git_dir_real: ?[]const u8 = null,
    branch: ?[]const u8 = null,

    pub fn fromEnvironment(arena: Allocator, layout: ?layout_mod.Layout) Allocator.Error!Context {
        var context: Context = .{
            .home = io_mod.homeDir(),
            .xdg_config_home = if (io_mod.getenv("XDG_CONFIG_HOME")) |xdg| if (xdg.len > 0) xdg else null else null,
            .global_override = io_mod.getenv("GIT_CONFIG_GLOBAL"),
            .no_system = if (io_mod.getenv("GIT_CONFIG_NOSYSTEM")) |v| parseBool(v) orelse false else false,
            .layout = layout,
        };
        if (io_mod.getenv("GIT_CONFIG_SYSTEM")) |path| context.system_path = path;
        if (layout) |found| {
            context.git_dir_real = io_mod.realpathAlloc(arena, found.git_dir) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => null,
            };
            context.branch = try layout_mod.currentBranch(arena, found);
        }
        return context;
    }
};

const Loader = struct {
    arena: Allocator,
    context: *const Context,
    mode: Mode,
    entries: std.ArrayList(LoadedEntry) = .empty,
    unavailable: std.ArrayList(Unavailable) = .empty,
    paths: std.ArrayList(ReadPath) = .empty,
    files_seen: usize = 0,
    bytes_parsed: usize = 0,
    stopped: bool = false,

    fn readFile(self: *Loader, path: []const u8, scope: Scope, depth: usize) Allocator.Error!void {
        if (self.stopped) return;
        if (self.files_seen == max_config_files) return self.stop(path, "include_limit");
        self.files_seen += 1;
        if (depth > max_include_depth) return self.markUnavailable(path, "include_depth");
        if (std.mem.eql(u8, path, "/dev/null")) return;
        const follow = scope == .system or scope == .global;
        try self.paths.append(self.arena, .{ .path = path, .follow_symlinks = follow });
        const outcome = if (follow)
            try bounded_read.readUserAbsolute(self.arena, path, max_config_file_bytes)
        else
            try bounded_read.readAbsolute(self.arena, path, max_config_file_bytes);
        const content = switch (outcome) {
            .content => |bytes| bytes,
            .missing => return,
            .unavailable => |reason| return self.markUnavailable(path, reason),
        };
        if (content.len > max_config_total_bytes - self.bytes_parsed) return self.stop(path, "config_bytes_limit");
        self.bytes_parsed += content.len;
        const parsed = parse(self.arena, content) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidConfig => return self.markUnavailable(path, "invalid_config"),
        };
        for (parsed) |entry| {
            try self.entries.append(self.arena, .{ .entry = entry, .scope = scope });
            if (!std.mem.eql(u8, entry.name, "path")) continue;
            const include_value = entry.value orelse continue;
            const included = if (std.mem.eql(u8, entry.section, "include") and entry.subsection == null)
                true
            else if (std.mem.eql(u8, entry.section, "includeif") and entry.subsection != null)
                self.mode == .every_include or try self.conditionMatches(entry.subsection.?, path)
            else
                false;
            if (!included) continue;
            const target = try self.includePath(include_value, path) orelse continue;
            try self.readFile(target, scope, depth + 1);
        }
    }

    fn markUnavailable(self: *Loader, path: []const u8, reason: []const u8) Allocator.Error!void {
        try self.unavailable.append(self.arena, .{ .path = path, .reason = reason });
    }

    fn stop(self: *Loader, path: []const u8, reason: []const u8) Allocator.Error!void {
        self.stopped = true;
        debug_trace.logf("indexer", "config load stopped reason={s} files={d} bytes={d} path={s}", .{ reason, self.files_seen, self.bytes_parsed, path });
        return self.markUnavailable(path, reason);
    }

    fn includePath(self: *Loader, raw: []const u8, config_path: []const u8) Allocator.Error!?[]const u8 {
        const expanded = try self.expandHome(raw) orelse return null;
        if (std.Io.Dir.path.isAbsolute(expanded)) return expanded;
        const dir = std.Io.Dir.path.dirname(config_path) orelse return null;
        return try std.Io.Dir.path.join(self.arena, &.{ dir, expanded });
    }

    fn expandHome(self: *Loader, raw: []const u8) Allocator.Error!?[]const u8 {
        if (raw.len == 0) return null;
        if (raw[0] != '~') return raw;
        if (!std.mem.startsWith(u8, raw, "~/")) return null;
        const home = self.context.home orelse return null;
        return try std.Io.Dir.path.join(self.arena, &.{ home, raw[2..] });
    }

    fn conditionMatches(self: *Loader, condition: []const u8, config_path: []const u8) Allocator.Error!bool {
        if (std.mem.startsWith(u8, condition, "gitdir:")) return self.gitdirMatches(condition["gitdir:".len..], false, config_path);
        if (std.mem.startsWith(u8, condition, "gitdir/i:")) return self.gitdirMatches(condition["gitdir/i:".len..], true, config_path);
        if (std.mem.startsWith(u8, condition, "onbranch:")) return self.branchMatches(condition["onbranch:".len..]);
        if (std.mem.startsWith(u8, condition, "hasconfig:")) {
            debug_trace.logf("indexer", "config includeIf hasconfig treated as unmatched path={s}", .{config_path});
        }
        return false;
    }

    fn gitdirMatches(self: *Loader, raw: []const u8, fold_case: bool, config_path: []const u8) Allocator.Error!bool {
        const layout = self.context.layout orelse return false;
        var pattern = try self.expandHome(raw) orelse return false;
        var literal_len: usize = 0;
        if (std.mem.startsWith(u8, pattern, "./")) {
            const real_config = io_mod.realpathAlloc(self.arena, config_path) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return false,
            };
            const dir = std.Io.Dir.path.dirname(real_config) orelse return false;
            pattern = try std.mem.concat(self.arena, u8, &.{ dir, pattern[1..] });
            literal_len = dir.len + 1;
        } else if (!std.Io.Dir.path.isAbsolute(pattern)) {
            pattern = try std.mem.concat(self.arena, u8, &.{ "**/", pattern });
        }
        if (std.mem.endsWith(u8, pattern, "/")) pattern = try std.mem.concat(self.arena, u8, &.{ pattern, "**" });

        const candidates = [_]?[]const u8{ self.context.git_dir_real, layout.git_dir };
        for (candidates) |maybe_text| {
            const text = maybe_text orelse continue;
            if (literal_len > 0) {
                if (text.len < literal_len) continue;
                const same = if (fold_case)
                    std.ascii.eqlIgnoreCase(pattern[0..literal_len], text[0..literal_len])
                else
                    std.mem.eql(u8, pattern[0..literal_len], text[0..literal_len]);
                if (!same) continue;
            }
            if (wildmatch.match(pattern[literal_len..], text[literal_len..], .{ .pathname = true, .casefold = fold_case })) return true;
        }
        return false;
    }

    fn branchMatches(self: *Loader, raw: []const u8) Allocator.Error!bool {
        const branch = self.context.branch orelse return false;
        const pattern = if (std.mem.endsWith(u8, raw, "/")) try std.mem.concat(self.arena, u8, &.{ raw, "**" }) else raw;
        return wildmatch.match(pattern, branch, .{ .pathname = true });
    }

    fn result(self: *Loader) Allocator.Error!Loaded {
        return .{
            .entries = try self.entries.toOwnedSlice(self.arena),
            .unavailable = try self.unavailable.toOwnedSlice(self.arena),
            .paths = try self.paths.toOwnedSlice(self.arena),
        };
    }
};

pub fn loadAll(arena: Allocator, context: *const Context) Allocator.Error!Loaded {
    var loader: Loader = .{ .arena = arena, .context = context, .mode = .values };
    if (!context.no_system) try loader.readFile(context.system_path, .system, 0);
    if (context.global_override) |path| {
        if (path.len > 0) try loader.readFile(path, .global, 0);
    } else {
        if (context.xdg_config_home) |xdg| {
            try loader.readFile(try std.Io.Dir.path.join(arena, &.{ xdg, "git", "config" }), .global, 0);
        } else if (context.home) |home| {
            try loader.readFile(try std.Io.Dir.path.join(arena, &.{ home, ".config", "git", "config" }), .global, 0);
        }
        if (context.home) |home| try loader.readFile(try std.Io.Dir.path.join(arena, &.{ home, ".gitconfig" }), .global, 0);
    }
    if (context.layout) |layout| {
        const local_start = loader.entries.items.len;
        try loader.readFile(try std.Io.Dir.path.join(arena, &.{ layout.common_dir, "config" }), .local, 0);
        var worktree_config = false;
        for (loader.entries.items[local_start..]) |loaded| {
            const entry = loaded.entry;
            if (std.mem.eql(u8, entry.section, "extensions") and entry.subsection == null and std.mem.eql(u8, entry.name, "worktreeconfig")) {
                worktree_config = parseBool(entry.value) orelse false;
            }
        }
        if (worktree_config) try loader.readFile(try std.Io.Dir.path.join(arena, &.{ layout.git_dir, "config.worktree" }), .worktree, 0);
    }
    return loader.result();
}

pub fn loadRepositoryEveryInclude(arena: Allocator, context: *const Context) Allocator.Error!Loaded {
    var loader: Loader = .{ .arena = arena, .context = context, .mode = .every_include };
    if (context.layout) |layout| {
        try loader.readFile(try std.Io.Dir.path.join(arena, &.{ layout.common_dir, "config" }), .local, 0);
        try loader.readFile(try std.Io.Dir.path.join(arena, &.{ layout.git_dir, "config.worktree" }), .worktree, 0);
    }
    return loader.result();
}

pub fn filterDriverNames(arena: Allocator, loaded: Loaded) Allocator.Error![]const []const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    for (loaded.entries) |loaded_entry| {
        const entry = loaded_entry.entry;
        if (!std.mem.eql(u8, entry.section, "filter")) continue;
        const name = entry.subsection orelse continue;
        const program = std.mem.eql(u8, entry.name, "clean") or std.mem.eql(u8, entry.name, "smudge") or std.mem.eql(u8, entry.name, "process");
        if (!program) continue;
        for (names.items) |known| {
            if (std.mem.eql(u8, known, name)) break;
        } else try names.append(arena, name);
    }
    return names.toOwnedSlice(arena);
}

pub const ObjectFormat = enum { sha1, sha256 };

pub const IgnoreSettings = struct {
    excludes_file: ?[]const u8,
    excludes_file_follows_symlinks: bool,
    ignore_case: bool,
    object_format: ObjectFormat,
    invalid: []const []const u8,
};

pub fn ignoreSettings(arena: Allocator, loaded: Loaded, context: *const Context) Allocator.Error!IgnoreSettings {
    var invalid: std.ArrayList([]const u8) = .empty;
    const ignore_case = if (loaded.last("core", null, "ignorecase")) |entry|
        parseBool(entry.value) orelse blk: {
            try invalid.append(arena, "core.ignorecase");
            break :blk false;
        }
    else
        false;

    var object_format: ObjectFormat = .sha1;
    var i = loaded.entries.len;
    while (i > 0) {
        i -= 1;
        const loaded_entry = loaded.entries[i];
        if (loaded_entry.scope != .local) continue;
        if (!keyMatches(&loaded_entry.entry, "extensions", null, "objectformat")) continue;
        const value = loaded_entry.entry.value orelse "";
        if (std.ascii.eqlIgnoreCase(value, "sha256")) {
            object_format = .sha256;
        } else if (!std.ascii.eqlIgnoreCase(value, "sha1")) {
            try invalid.append(arena, "extensions.objectformat");
        }
        break;
    }

    var excludes_file_follows_symlinks = true;
    const excludes_file: ?[]const u8 = if (loaded.lastLoaded("core", null, "excludesfile")) |entry| blk: {
        excludes_file_follows_symlinks = entry.scope == .system or entry.scope == .global;
        const raw = entry.entry.value orelse break :blk null;
        if (raw.len == 0) break :blk null;
        if (std.mem.startsWith(u8, raw, "~/")) {
            const home = context.home orelse break :blk null;
            break :blk try std.Io.Dir.path.join(arena, &.{ home, raw[2..] });
        }
        if (std.Io.Dir.path.isAbsolute(raw)) break :blk raw;
        const layout = context.layout orelse break :blk null;
        break :blk try std.Io.Dir.path.join(arena, &.{ layout.worktree_root, raw });
    } else if (context.xdg_config_home) |xdg|
        try std.Io.Dir.path.join(arena, &.{ xdg, "git", "ignore" })
    else if (context.home) |home|
        try std.Io.Dir.path.join(arena, &.{ home, ".config", "git", "ignore" })
    else
        null;

    return .{
        .excludes_file = excludes_file,
        .excludes_file_follows_symlinks = excludes_file_follows_symlinks,
        .ignore_case = ignore_case,
        .object_format = object_format,
        .invalid = try invalid.toOwnedSlice(arena),
    };
}
