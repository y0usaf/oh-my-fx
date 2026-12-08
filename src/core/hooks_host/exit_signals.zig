const std = @import("std");
const process_group = @import("../shared/process_group.zig");

pub const surface_signals = [_]std.posix.SIG{ .TERM, .HUP, .INT };

var previous: [surface_signals.len]?std.posix.Sigaction = @splat(null);

fn slotOf(sig: std.posix.SIG) usize {
    return std.mem.findScalar(std.posix.SIG, &surface_signals, sig) orelse @panic("exit signal is not in surface_signals");
}

pub fn exitBySignal(sig: std.posix.SIG) callconv(.c) void {
    process_group.killLive();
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
