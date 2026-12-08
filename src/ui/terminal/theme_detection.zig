const std = @import("std");
const builtin = @import("builtin");
const io_mod = @import("../../core/shared/io.zig");
const themes = @import("../../core/themes/themes.zig");
const shell_runtime = @import("../shell_runtime.zig");
const terminal_sequences = @import("terminal.zig");
const theme_protocol = @import("theme_protocol.zig");

pub const Detection = struct {
    light: bool,
    rgb: ?theme_protocol.Rgb,
};

pub const TerminalBackground = theme_protocol.Background;

pub fn explicitThemeOverride() ?bool {
    const value = themes.parseValue(io_mod.getenv("FX_THEME") orelse return null) orelse return null;
    return switch (value) {
        .light => true,
        .dark => false,
        else => null,
    };
}

pub fn detectTheme(_: std.mem.Allocator, terminal_state: *const shell_runtime.TerminalState) Detection {
    if (explicitThemeOverride()) |light| return .{ .light = light, .rgb = null };
    if (comptime builtin.target.os.tag == .wasi) return .{ .light = false, .rgb = null };

    if (queryTerminalBackground(terminal_state)) |info| {
        return .{ .light = info.light, .rgb = info.rgb };
    }

    const colorfgbg = io_mod.getenv("COLORFGBG");
    if (colorfgbg) |value| {
        if (theme_protocol.parseColorFgBgLight(value)) return .{ .light = true, .rgb = null };
    }

    return .{ .light = false, .rgb = null };
}

fn queryTerminalBackground(terminal_state: *const shell_runtime.TerminalState) ?TerminalBackground {
    var stdout_file = std.Io.File.stdout();
    stdout_file.writeStreamingAll(io_mod.getIo(), terminal_sequences.theme_background_query_with_fence) catch return null;
    return readBackgroundReplyUntilDeadline(terminal_state, io_mod.milliTimestamp() + 200);
}

fn readBackgroundReplyUntilDeadline(terminal_state: *const shell_runtime.TerminalState, deadline_ms: i64) ?TerminalBackground {
    var buf: [192]u8 = undefined;
    var len: usize = 0;

    while (len < buf.len) {
        const now_ms = io_mod.milliTimestamp();
        const remaining_ms: i32 = if (now_ms >= deadline_ms) 0 else @intCast(deadline_ms - now_ms);
        const poll = terminal_state.pollInput(remaining_ms) catch return null;
        if (poll.closed()) break;
        if (!poll.readable) {
            if (remaining_ms == 0) break;
            continue;
        }

        const n = terminal_state.read(buf[len .. len + 1]) catch return null;
        if (n == 0) break;
        len += n;
        switch (fencedBackgroundReply(buf[0..len])) {
            .pending => {},
            .done => |background| return background,
        }
    }

    return theme_protocol.parseOsc11Response(buf[0..len]);
}

const FencedReply = union(enum) {
    pending,
    done: ?TerminalBackground,
};

fn fencedBackgroundReply(bytes: []const u8) FencedReply {
    if (bytes.len == 0 or bytes[bytes.len - 1] != 'c') return .pending;
    const fence_start = theme_protocol.trailingPrimaryDeviceAttributes(bytes) orelse return .pending;
    return .{ .done = theme_protocol.parseOsc11Response(bytes[0..fence_start]) };
}
