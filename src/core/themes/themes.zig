const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const shared_theme = @import("../shared/theme.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const text_utils = @import("../shared/text_utils.zig");
const source = @import("source.zig");
const catalog = @import("catalog.zig");

pub const LoadError = source.LoadError;
pub const Problem = source.Problem;
pub const Broken = source.Broken;
pub const Resolved = source.Resolved;
pub const Source = source.PinnedSource;
pub const resolveNamed = source.resolveNamed;
pub const Check = source.Check;
pub const check = source.check;
pub const validThemeName = source.validThemeName;
pub const Catalog = catalog.Snapshot;
pub const Entry = catalog.Entry;
pub const EntryKind = catalog.Kind;
pub const Clash = catalog.Clash;
pub const Dirs = catalog.Dirs;
pub const Live = catalog.Live;
pub const describe = catalog.describe;

pub fn scanIn(gpa: std.mem.Allocator, dirs: Dirs) !Catalog {
    return catalog.scan(gpa, dirs, null, null);
}

pub fn builtinCatalog(gpa: std.mem.Allocator) !Catalog {
    return catalog.scan(gpa, .{}, null, null);
}

pub fn scanProfile(gpa: std.mem.Allocator) !Catalog {
    var dirs_arena = std.heap.ArenaAllocator.init(gpa);
    defer dirs_arena.deinit();
    return catalog.scan(gpa, try Dirs.ofProfile(dirs_arena.allocator()), null, null);
}

const max_listed_choices = 24;

pub fn writeChoices(writer: *std.Io.Writer, list: *const Catalog) std.Io.Writer.Error!void {
    var names: [max_listed_choices + 1][]const u8 = undefined;
    var count: usize = 0;
    var more: usize = 0;
    for ([_][]const u8{ "off", "fx", "light", "dark" }) |word| {
        names[count] = word;
        count += 1;
    }
    for (list.entries) |entry| {
        if (entry.kind == .reserved or entry.problem != null) continue;
        if (count == max_listed_choices) {
            more += 1;
            continue;
        }
        names[count] = entry.name;
        count += 1;
    }
    for (names[0..count], 0..) |name, index| {
        if (index > 0) try writer.writeAll(if (index + 1 == count and more == 0) ", or " else ", ");
        try writer.writeAll(name);
    }
    if (more > 0) try fmt_rt.print(writer, ", or one of {d} more that /theme lists", .{more});
}

pub const Value = union(enum) {
    off,
    fx,
    light,
    dark,
    named: []const u8,

    pub fn text(self: Value) []const u8 {
        return switch (self) {
            .named => |name| name,
            inline else => |_, tag| @tagName(tag),
        };
    }
};

pub const reserved_values = [_][]const u8{ "off", "fx", "light", "dark" };

pub fn parseValue(text: []const u8) ?Value {
    if (text.len == 0) return null;
    inline for (.{ "off", "fx", "light", "dark" }) |word| {
        if (std.ascii.eqlIgnoreCase(text, word)) return @field(Value, word);
    }
    return .{ .named = text };
}

pub fn activeValue() []const u8 {
    if (shared_theme.sourceName()) |name| return name;
    return switch (shared_theme.sourcePin()) {
        .off => "off",
        .light => "light",
        .dark => "dark",
        .none => "fx",
    };
}

pub fn markedValue() []const u8 {
    if (shared_theme.sourceName() != null and !shared_theme.sourceShown()) return "";
    return activeValue();
}

pub fn shownValue(gpa: std.mem.Allocator, terminal_light: bool) error{OutOfMemory}!?[]const u8 {
    const name = shared_theme.sourceName() orelse return activeValue();
    return switch (try check(gpa, name, terminal_light)) {
        .loads => name,
        .missing, .broken => null,
    };
}

pub const Origin = enum { settings, env };

pub fn writeFallbackNotice(writer: *std.Io.Writer, origin: Origin, name: []const u8, resolved: *const Resolved, kept: ?[]const u8) std.Io.Writer.Error!bool {
    const origin_text = switch (origin) {
        .settings => "settings.json",
        .env => "FX_THEME",
    };
    switch (resolved.*) {
        .theme, .other_mode => return false,
        .missing => {
            try writer.print("{s} names {f}, which this fx doesn't have, so ", .{ origin_text, text_utils.terminalSafe(name) });
            try writeOutcome(writer, kept);
            try writer.writeAll(" · ");
            try writer.writeAll(switch (origin) {
                .settings => "pick one with /theme, or run fx config set theme fx",
                .env => "unset FX_THEME, or set it to a theme /theme lists",
            });
        },
        .broken => |*broken| {
            try writer.print("{s} names {f}, but ", .{ origin_text, text_utils.terminalSafe(name) });
            try writeBroken(writer, broken);
            try writer.writeAll(", so ");
            try writeOutcome(writer, kept);
            try writer.writeAll(" · ");
            const fix_file = broken.problem != .in_two_mods;
            try writer.writeAll(switch (origin) {
                .settings => if (fix_file) "fix the file, or pick another with /theme" else "pick another with /theme",
                .env => if (fix_file) "fix the file, or unset FX_THEME" else "unset FX_THEME, or set it to a theme /theme lists",
            });
        },
    }
    return true;
}

pub fn writeOutcome(writer: *std.Io.Writer, kept: ?[]const u8) std.Io.Writer.Error!void {
    if (kept) |theme| return writer.print("fx keeps {f}", .{text_utils.terminalSafe(theme)});
    try writer.writeAll("fx uses its own colors");
}

pub fn writeBroken(writer: *std.Io.Writer, broken: *const Broken) std.Io.Writer.Error!void {
    if (broken.problem == .in_two_mods) return writer.writeAll("more than one mod has it");
    if (broken.mod()) |mod| {
        try writer.print("mod {f}'s {f}.json", .{ text_utils.terminalSafe(mod), text_utils.terminalSafe(broken.file()) });
    } else {
        try writer.print("{s}/themes/{f}.json", .{ profile_paths.displayRoot(), text_utils.terminalSafe(broken.file()) });
    }
    try fmt_rt.print(writer, " {s}", .{broken.problem.text()});
}

pub fn brokenOf(entry: *const Entry) ?Broken {
    const problem = entry.problem orelse return null;
    return Broken.init(problem, entry.name, entry.mod);
}

pub fn fallbackNotice(alloc: std.mem.Allocator, origin: Origin, name: []const u8, resolved: *const Resolved, kept: ?[]const u8) error{OutOfMemory}!?[]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    const wrote = writeFallbackNotice(&out.writer, origin, name, resolved, kept) catch return error.OutOfMemory;
    if (!wrote) return null;
    return try out.toOwnedSlice();
}
