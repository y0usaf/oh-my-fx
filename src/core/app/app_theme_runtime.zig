const std = @import("std");
const debug_trace = @import("../shared/debug_trace.zig");
const io_mod = @import("../shared/io.zig");
const text_utils = @import("../shared/text_utils.zig");
const shared_theme = @import("../shared/theme.zig");
const themes = @import("../themes/themes.zig");
const ui_render = @import("../../ui/render.zig");
const profile_shortcuts = @import("../config/profile_shortcuts.zig");
const settings_store = @import("../config/settings_store.zig");

pub const check_interval_ms: i64 = 2_000;

pub const State = struct {
    next_check_ms: i64 = 0,
    settings_stamp: ?profile_shortcuts.Stamp = null,
    settings_seen: bool = false,
    files_stamp: ?u64 = null,
    files_for_buf: [64]u8 = undefined,
    files_for_len: usize = 0,

    fn filesFor(self: *const State) []const u8 {
        return self.files_for_buf[0..self.files_for_len];
    }

    fn noteFiles(self: *State, name: []const u8, stamp: ?u64) void {
        self.files_stamp = stamp;
        self.files_for_len = @min(name.len, self.files_for_buf.len);
        @memcpy(self.files_for_buf[0..self.files_for_len], name[0..self.files_for_len]);
    }

    pub fn noteShownFiles(self: *State, source: *const themes.Source) void {
        const name = shared_theme.sourceName();
        self.noteFiles(name orelse "", if (name) |text| source.filesStamp(text) else null);
    }
};

pub fn Runtime(comptime App: type) type {
    return struct {
        pub fn collect(app: *App, now_ms: i64) void {
            const state = &app.theme_sync;
            if (now_ms < state.next_check_ms) return;
            state.next_check_ms = now_ms + check_interval_ms;
            followSettings(app) catch |err| {
                debug_trace.logf("theme", "theme_settings_check_failed err={s}", .{@errorName(err)});
            };
            followActiveFiles(app) catch |err| {
                debug_trace.logf("theme", "theme_file_check_failed err={s}", .{@errorName(err)});
            };
        }

        fn followSettings(app: *App) !void {
            if (io_mod.getenv("FX_THEME")) |value| if (value.len > 0) return;
            const home = io_mod.homeDir() orelse return;
            const state = &app.theme_sync;
            const stamp = try profile_shortcuts.stampOf(app.alloc, home);
            if (state.settings_seen and std.meta.eql(stamp, state.settings_stamp)) return;
            const first = !state.settings_seen;
            state.settings_stamp = stamp;
            state.settings_seen = true;

            const saved = try readSettingsTheme(app.alloc, home);
            defer if (saved) |text| app.alloc.free(text);
            const value = (if (saved) |text| themes.parseValue(text) else null) orelse themes.Value.fx;
            const wanted = value.text();
            if (std.mem.eql(u8, wanted, themes.activeValue())) return;
            debug_trace.logf("theme", "theme_setting_changed first_check={s}", .{if (first) "true" else "false"});

            if (value == .named) {
                const found = try themes.check(app.alloc, value.named, ui_render.themeModeLight());
                const resolved: ?themes.Resolved = switch (found) {
                    .loads => null,
                    .missing => .missing,
                    .broken => |broken| .{ .broken = broken },
                };
                if (resolved) |*result| {
                    const body = try themes.fallbackNotice(app.alloc, .settings, value.named, result, try themes.shownValue(app.alloc, ui_render.themeModeLight()));
                    defer if (body) |text| app.alloc.free(text);
                    if (body) |text| try app.writeDomainNotice(.{ .topic = "theme", .tone = .warning, .body = text }, true);
                    return;
                }
            }
            _ = try app.applyThemeSetting(wanted);
            const body = try app.alloc.print("{f} · from settings.json", .{text_utils.terminalSafe(wanted)});
            defer app.alloc.free(body);
            try app.writeDomainNotice(.{ .topic = "theme", .tone = .neutral, .body = body }, true);
        }

        fn followActiveFiles(app: *App) !void {
            if (comptime !@hasField(App, "theme_source")) return;
            const state = &app.theme_sync;
            const name = shared_theme.sourceName() orelse {
                state.noteFiles("", null);
                return;
            };
            const stamp = app.theme_source.filesStamp(name);
            if (!std.mem.eql(u8, state.filesFor(), name)) {
                state.noteFiles(name, stamp);
                return;
            }
            if (stamp == state.files_stamp) return;
            state.noteFiles(name, stamp);
            switch (try themes.check(app.alloc, name, ui_render.themeModeLight())) {
                .loads => _ = try app.applyThemeSetting(name),
                .missing => try writeKeptNotice(app, name, null),
                .broken => |broken| try writeKeptNotice(app, name, &broken),
            }
        }

        fn writeKeptNotice(app: *App, name: []const u8, broken: ?*const themes.Broken) !void {
            var body: std.Io.Writer.Allocating = .init(app.alloc);
            defer body.deinit();
            if (broken) |found| {
                try themes.writeBroken(&body.writer, found);
            } else {
                try body.writer.print("{f}'s file is gone", .{text_utils.terminalSafe(name)});
            }
            try body.writer.print(", so fx keeps {f}'s colors · fix the file, or pick another with /theme", .{text_utils.terminalSafe(name)});
            try app.writeDomainNotice(.{ .topic = "theme", .tone = .warning, .body = body.written() }, true);
        }
    };
}

fn readSettingsTheme(alloc: std.mem.Allocator, home: []const u8) !?[]u8 {
    var store = settings_store.Store.initFromHome(alloc, home, .read_only) catch |err| {
        debug_trace.logf("theme", "theme_settings_unreadable err={s}", .{@errorName(err)});
        return null;
    };
    defer store.deinit(alloc);
    var primary = try store.loadPrimary(alloc);
    defer primary.deinit(alloc);
    const bytes = switch (primary) {
        .valid => |text| text,
        .absent, .invalid, .oversized => return null,
    };
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, bytes, .{}) catch return null;
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    const value = parsed.value.object.get("theme") orelse return null;
    if (value != .string) return null;
    return try alloc.dupe(u8, value.string);
}
