const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const config_runtime = @import("config_runtime.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const io_mod = @import("../shared/io.zig");
const profile_paths = @import("../shared/profile_paths.zig");

pub const Experiment = enum {
    mods,
    google,
};

const experiment_count = @typeInfo(Experiment).@"enum".field_names.len;

const Answer = enum(u8) { unread, off, on };

var answers: [experiment_count]std.atomic.Value(Answer) = @splat(.init(.unread));
var test_answers: [experiment_count]bool = @splat(true);

pub fn on(experiment: Experiment) bool {
    if (builtin.is_test) return test_answers[@backingInt(experiment)];
    if (comptime build_options.libfx) return experiment == .google;
    const slot = &answers[@backingInt(experiment)];
    switch (slot.load(.acquire)) {
        .on => return true,
        .off => return false,
        .unread => {},
    }
    const enabled = readProfile(experiment);
    slot.store(if (enabled) .on else .off, .release);
    return enabled;
}

pub fn forceForTest(experiment: Experiment, enabled: bool) void {
    if (!builtin.is_test) @compileError("forceForTest is for unit tests");
    test_answers[@backingInt(experiment)] = enabled;
}

fn readProfile(experiment: Experiment) bool {
    var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const root = (profile_paths.activeRoot(alloc, io_mod.getenv("HOME")) catch return false) orelse return false;
    const path = std.Io.Dir.path.join(alloc, &.{ root, "settings.json" }) catch return false;
    return enabledInFile(alloc, path, experiment);
}

fn enabledInFile(alloc: std.mem.Allocator, path: []const u8, experiment: Experiment) bool {
    var parsed = (config_runtime.readSettingsFileJson(alloc, path) catch |err| {
        debug_trace.logf("config", "experiment {t} stays off: the profile settings did not load: {t}", .{ experiment, err });
        return false;
    }) orelse return false;
    defer parsed.deinit();
    return enabledInValue(parsed.value, experiment);
}

fn enabledInValue(root: std.json.Value, experiment: Experiment) bool {
    if (root != .object) return false;
    const group = root.object.get("experimental") orelse return false;
    if (group != .object) return false;
    const value = group.object.get(@tagName(experiment)) orelse return false;
    return value == .bool and value.bool;
}
