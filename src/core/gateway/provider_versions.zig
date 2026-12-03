const update_target = @import("../upgrade/update_target.zig");

pub const refresh_interval_ms: i64 = 60_000;

pub const codex_client_version = "0.172.0";
pub const grok_client_version = "1.0.92";

comptime {
    for ([_][]const u8{ codex_client_version, grok_client_version }) |pinned| {
        if (!update_target.isValidVersion(pinned)) @compileError("a pinned provider client version must be MAJOR.MINOR.PATCH");
    }
}
