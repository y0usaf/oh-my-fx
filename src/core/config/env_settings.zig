const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const agent_steps = @import("agent_steps.zig");
const compactor = @import("../compactor/compactor.zig");
const config_runtime = @import("config_runtime.zig");
const io_mod = @import("../shared/io.zig");
const model_provider = @import("model_provider.zig");
const settings_store = @import("settings_store.zig");
const types = @import("../shared/types.zig");

const Allocator = std.mem.Allocator;

pub const Override = struct {
    variable: []const u8,
    key: []const u8,
    value: std.json.Value,
};

pub const SoundPreset = enum {
    off,
    on,
    max,
};

pub fn soundPreset(raw: []const u8) ?SoundPreset {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return null;
    if (std.ascii.eqlIgnoreCase(trimmed, "max")) return .max;
    const off = std.mem.eql(u8, trimmed, "0") or
        std.ascii.eqlIgnoreCase(trimmed, "false") or
        std.ascii.eqlIgnoreCase(trimmed, "off");
    return if (off) .off else .on;
}

pub fn autoUpgradeOff(raw: []const u8) bool {
    return std.mem.eql(u8, raw, "0") or std.ascii.eqlIgnoreCase(raw, "false");
}

pub fn testSwitchOn(raw: ?[]const u8) bool {
    const value = raw orelse return false;
    const trimmed = std.mem.trim(u8, value, " \t\r\n");
    if (trimmed.len == 0) return false;
    return !std.mem.eql(u8, trimmed, "0") and !std.ascii.eqlIgnoreCase(trimmed, "false");
}

pub fn collect(arena: Allocator, provider: model_provider.ProviderId) ![]Override {
    var list: std.ArrayList(Override) = .empty;
    const getenv = io_mod.getenv;

    var model_provider_id = provider;
    if (config_runtime.providerEnvOverride()) |raw| {
        if (model_provider.parse(std.mem.trim(u8, raw, " \t\r\n"))) |parsed| {
            model_provider_id = parsed;
            try list.append(arena, .{ .variable = "FX_PROVIDER", .key = "provider", .value = .{ .string = try arena.dupe(u8, parsed.label()) } });
        }
    }
    if (config_runtime.modelEnvOverride()) |model| {
        const key = try std.mem.concat(arena, u8, &.{ "models.", model_provider.NameKey.fromProvider(model_provider_id).label() });
        try list.append(arena, .{ .variable = "FX_MODEL", .key = key, .value = .{ .string = model } });
    }
    if (config_runtime.ultrafastModeEnvOverride() catch null) |enabled| {
        try list.append(arena, .{ .variable = "FX_ULTRAFAST", .key = "ultrafast_mode", .value = .{ .bool = enabled } });
    }
    if (getenv("FX_REVIEW_MODEL")) |raw| {
        const trimmed = std.mem.trim(u8, raw, " \t\r\n");
        if (trimmed.len > 0) {
            if (settings_store.validateModel(trimmed)) |_| {
                try list.append(arena, .{ .variable = "FX_REVIEW_MODEL", .key = "review_model", .value = .{ .string = trimmed } });
            } else |_| {}
        }
    }
    if (getenv("FX_PROVIDER_ORDER")) |raw| {
        switch (config_runtime.parseProviderOrderList(arena, raw)) {
            .ok => |maybe_order| if (maybe_order) |order| {
                var array: std.json.Array = .init(arena);
                for (order) |slug| try array.append(.{ .string = slug });
                try list.append(arena, .{ .variable = "FX_PROVIDER_ORDER", .key = "provider_order", .value = .{ .array = array } });
            },
            .invalid => {},
        }
    }
    if (getenv("FX_PROVIDER_STRICT")) |raw| {
        if (config_runtime.parseEnvBool(std.mem.trim(u8, raw, " \t\r\n"))) |strict| {
            try list.append(arena, .{ .variable = "FX_PROVIDER_STRICT", .key = "provider_strict", .value = .{ .bool = strict } });
        }
    }
    if (getenv("FX_PERMISSION_MODE")) |raw| {
        if (types.PermissionMode.parse(raw)) |mode| {
            try list.append(arena, .{ .variable = "FX_PERMISSION_MODE", .key = "permission_mode", .value = .{ .string = mode.label() } });
        }
    }
    if (agent_steps.parseMaxAgentSteps(getenv("FX_MAX_AGENT_STEPS"))) |steps| {
        const value: std.json.Value = if (std.math.cast(i64, steps)) |fits|
            .{ .integer = fits }
        else
            .{ .number_string = try fmt_rt.allocPrint(arena, "{d}", .{steps}) };
        try list.append(arena, .{ .variable = "FX_MAX_AGENT_STEPS", .key = "max_agent_steps", .value = value });
    }
    if (compactor.parsePercent(getenv("FX_AUTO_COMPACT_PERCENT"))) |percent| {
        try list.append(arena, .{ .variable = "FX_AUTO_COMPACT_PERCENT", .key = "auto_compact_percent", .value = .{ .integer = percent } });
    }
    if (getenv("FX_THEME")) |raw| {
        if (raw.len > 0) try list.append(arena, .{ .variable = "FX_THEME", .key = "theme", .value = .{ .string = raw } });
    }
    if (getenv("FX_SOUND")) |raw| {
        if (soundPreset(raw)) |preset| {
            const values = [_]struct { key: []const u8, on: bool }{
                .{ .key = "sound.turn_end", .on = preset != .off },
                .{ .key = "sound.attention_required", .on = preset != .off },
                .{ .key = "sound.max", .on = preset == .max },
            };
            for (values) |entry| try list.append(arena, .{ .variable = "FX_SOUND", .key = entry.key, .value = .{ .bool = entry.on } });
        }
    }
    if (getenv("FX_AUTO_UPGRADE")) |raw| {
        if (autoUpgradeOff(raw)) try list.append(arena, .{ .variable = "FX_AUTO_UPGRADE", .key = "auto_upgrade", .value = .{ .bool = false } });
    }
    return list.toOwnedSlice(arena);
}

var test_empty_environ: ?*std.process.Environ.Map = null;

pub fn emptyTestEnviron() !*const std.process.Environ.Map {
    if (test_empty_environ) |map| return map;
    const map = try std.heap.page_allocator.create(std.process.Environ.Map);
    map.* = .init(std.heap.page_allocator);
    test_empty_environ = map;
    return map;
}
