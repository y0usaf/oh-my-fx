const std = @import("std");
const hooks = @import("../../hooks/hooks.zig");
const process = @import("process.zig");
const live_groups = @import("live_groups.zig");
const io_mod = @import("../shared/io.zig");
const debug_trace = @import("../shared/debug_trace.zig");

pub const NativeHost = struct {
    base_env: ?*const std.process.Environ.Map = null,
    owner: live_groups.Owner = 0,

    pub fn host(self: *NativeHost) hooks.Host {
        return .{
            .ctx = self,
            .run_process = runProcess,
            .now_ms = nowMs,
            .trace = trace,
        };
    }

    fn runProcess(
        ctx: *anyopaque,
        alloc: std.mem.Allocator,
        request: hooks.host.ProcessRequest,
    ) std.mem.Allocator.Error!hooks.host.ProcessResult {
        const self: *NativeHost = @ptrCast(@alignCast(ctx));
        return process.run(alloc, io_mod.getIo(), self.base_env, self.owner, request);
    }

    fn nowMs(ctx: *anyopaque) u64 {
        _ = ctx;
        return @intCast(@max(io_mod.milliTimestamp(), 0));
    }

    fn trace(ctx: *anyopaque, line: []const u8) void {
        _ = ctx;
        debug_trace.logf("hooks", "{s}", .{line});
    }
};
