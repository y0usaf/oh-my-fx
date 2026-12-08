const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const builtin_commands = @import("../../builtins/commands.zig");
const cli_flags = @import("cli_flags.zig");

pub fn writeLaunchFlagHint(writer: *std.Io.Writer, command: []const u8, failure: cli_flags.Failure) std.Io.Writer.Error!void {
    const unknown = switch (failure) {
        .unknown => |unknown| unknown,
        else => return,
    };
    const name = unknown.flag[0 .. std.mem.findScalar(u8, unknown.flag, '=') orelse unknown.flag.len];
    for (0..builtin_commands.launch_wide_options.len()) |index| {
        const flag = builtin_commands.launch_wide_options.flag(index);
        if (!std.mem.eql(u8, cli_flags.flagName(flag), name)) continue;
        try fmt_rt.print(writer, "; it goes before the command: fx {s} {s}", .{ flag, command });
        return;
    }
}
