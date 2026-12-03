const settings_catalog = @import("settings_catalog.zig");
const types = @import("../shared/types.zig");

pub const SettingFeedback = enum { none, announce, silent, saved, named };

pub const PickedModel = struct {
    model: []const u8,
    fast_mode: bool,
    ultrafast_mode: bool,
};

pub const SettingChange = struct {
    setting: settings_catalog.SettingId,
    source: []const u8,
    old_value: []const u8,
    new_value: []const u8,
    value: []const u8,
    effort: ?types.ReasoningEffort = null,
    feedback: SettingFeedback = .none,
    picked: ?PickedModel = null,
};

pub fn onOffText(enabled: bool) []const u8 {
    return if (enabled) "on" else "off";
}

pub fn previousOnOff(enabled: bool) []const u8 {
    return if (enabled) "off" else "on";
}

pub fn onOffSettingChange(setting: settings_catalog.SettingId, enabled: bool) SettingChange {
    const text = onOffText(enabled);
    return .{
        .setting = setting,
        .source = "settings",
        .old_value = previousOnOff(enabled),
        .new_value = text,
        .value = text,
    };
}
