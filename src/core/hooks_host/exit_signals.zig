const std = @import("std");
const live_groups = @import("live_groups.zig");
const process_group = @import("../shared/process_group.zig");

pub const surface_signals = [_]std.posix.SIG{ .TERM, .HUP, .INT };

var previous: [surface_signals.len]?std.posix.Sigaction = @splat(null);

fn slotOf(sig: std.posix.SIG) usize {
    return std.mem.findScalar(std.posix.SIG, &surface_signals, sig) orelse @panic("exit signal is not in surface_signals");
}

pub fn exitBySignal(sig: std.posix.SIG) callconv(.c) void {
    process_group.killLive();
    live_groups.killAll();
    const default_action: std.posix.Sigaction = .{
        .handler = .{ .handler = std.posix.SIG.DFL },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(sig, &default_action, null);
    _ = std.c.raise(sig);
}

pub fn installExitSignals(signals: []const std.posix.SIG) void {
    const action: std.posix.Sigaction = .{
        .handler = .{ .handler = exitBySignal },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    for (signals) |sig| {
        const slot = slotOf(sig);
        var current: std.posix.Sigaction = undefined;
        std.posix.sigaction(sig, null, &current);
        if (current.handler.handler == std.posix.SIG.IGN) {
            previous[slot] = null;
            continue;
        }
        var old: std.posix.Sigaction = undefined;
        std.posix.sigaction(sig, &action, &old);
        previous[slot] = old;
    }
}

pub fn restoreExitSignals(signals: []const std.posix.SIG) void {
    for (signals) |sig| {
        const slot = slotOf(sig);
        const old = previous[slot] orelse continue;
        std.posix.sigaction(sig, &old, null);
        previous[slot] = null;
    }
}

test "installExitSignals leaves a signal that starts ignored, and restoreExitSignals keeps it ignored" {
    const ignore_action: std.posix.Sigaction = .{
        .handler = .{ .handler = std.posix.SIG.IGN },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    for (surface_signals) |sig| {
        var saved: std.posix.Sigaction = undefined;
        std.posix.sigaction(sig, &ignore_action, &saved);
        defer std.posix.sigaction(sig, &saved, null);
        installExitSignals(&.{sig});
        var during: std.posix.Sigaction = undefined;
        std.posix.sigaction(sig, null, &during);
        restoreExitSignals(&.{sig});
        var after: std.posix.Sigaction = undefined;
        std.posix.sigaction(sig, null, &after);
        try std.testing.expect(during.handler.handler == std.posix.SIG.IGN);
        try std.testing.expect(after.handler.handler == std.posix.SIG.IGN);
    }
}

test "installExitSignals replaces a default signal, and restoreExitSignals gives the default back" {
    const default_action: std.posix.Sigaction = .{
        .handler = .{ .handler = std.posix.SIG.DFL },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    var saved: std.posix.Sigaction = undefined;
    std.posix.sigaction(std.posix.SIG.HUP, &default_action, &saved);
    defer std.posix.sigaction(std.posix.SIG.HUP, &saved, null);
    installExitSignals(&.{std.posix.SIG.HUP});
    var during: std.posix.Sigaction = undefined;
    std.posix.sigaction(std.posix.SIG.HUP, null, &during);
    restoreExitSignals(&.{std.posix.SIG.HUP});
    var after: std.posix.Sigaction = undefined;
    std.posix.sigaction(std.posix.SIG.HUP, null, &after);
    try std.testing.expect(during.handler.handler != std.posix.SIG.DFL);
    try std.testing.expect(after.handler.handler == std.posix.SIG.DFL);
}
