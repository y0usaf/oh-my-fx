const std = @import("std");
const types = @import("../../shared/types.zig");
const debug_trace = @import("../../shared/debug_trace.zig");
const io_mod = @import("../../shared/io.zig");
const secret = @import("../../auth/secret.zig");
const credentials = @import("../../auth/credentials.zig");
const runtime_deps = @import("deps.zig");

const Allocator = std.mem.Allocator;
const AgentRuntimeDeps = runtime_deps.AgentRuntimeDeps;
const CredentialRefreshMode = runtime_deps.CredentialRefreshMode;
const RefreshedGatewayCredential = runtime_deps.RefreshedGatewayCredential;
const TraceContext = debug_trace.TraceContext;

pub const SignIn = struct {
    source: ?types.CredentialSource,
    account_id: ?[]const u8 = null,
};

pub const Renewal = struct {
    stored: ?RefreshedGatewayCredential = null,
    forced: ?RefreshedGatewayCredential = null,
    resend: bool = false,
    google_sign_in_required: bool = false,

    pub fn newest(self: Renewal) ?RefreshedGatewayCredential {
        return self.forced orelse self.stored;
    }
};

pub fn free(alloc: Allocator, credential: RefreshedGatewayCredential) void {
    secret.zeroAndFree(alloc, credential.token);
    if (credential.gateway_team) |team| alloc.free(team);
    if (credential.gateway_team_label) |label| alloc.free(label);
}

pub fn load(
    deps: *const AgentRuntimeDeps,
    alloc: Allocator,
    sign_in: SignIn,
    mode: CredentialRefreshMode,
    rejected_token: ?[]const u8,
    trace_ctx: TraceContext,
) Allocator.Error!?RefreshedGatewayCredential {
    var unused = false;
    return loadCheckingSignIn(deps, alloc, sign_in, mode, rejected_token, trace_ctx, &unused);
}

fn loadCheckingSignIn(
    deps: *const AgentRuntimeDeps,
    alloc: Allocator,
    sign_in: SignIn,
    mode: CredentialRefreshMode,
    rejected_token: ?[]const u8,
    trace_ctx: TraceContext,
    google_sign_in_required: *bool,
) Allocator.Error!?RefreshedGatewayCredential {
    const source = sign_in.source orelse return null;
    if (!credentials.sourceRefreshable(source)) return null;
    const refresh = deps.refresh_gateway_credential orelse return null;
    return refresh(deps.ctx, alloc, source, mode, sign_in.account_id, rejected_token) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        if (err == error.GoogleSignInRequired) google_sign_in_required.* = true;
        if (err == error.Cancelled) {
            debug_trace.eventf(
                "gateway",
                "credential_refresh_cancelled",
                trace_ctx,
                "source={s} mode={s}",
                .{ @tagName(source), @tagName(mode) },
            );
            return null;
        }
        debug_trace.eventf(
            "gateway",
            "credential_refresh_failed",
            trace_ctx,
            "source={s} mode={s} err={s}",
            .{ @tagName(source), @tagName(mode), @errorName(err) },
        );
        return null;
    };
}

pub fn renewRejected(
    deps: *const AgentRuntimeDeps,
    alloc: Allocator,
    sign_in: SignIn,
    rejected: []const u8,
    trace_ctx: TraceContext,
) Allocator.Error!Renewal {
    var google_sign_in_required = false;
    const stored = (try loadCheckingSignIn(deps, alloc, sign_in, .reload, null, trace_ctx, &google_sign_in_required)) orelse {
        debug_trace.eventf("gateway", "credential_renewal_skipped", trace_ctx, "reason=no_usable_stored_credential", .{});
        return .{ .google_sign_in_required = google_sign_in_required };
    };
    errdefer free(alloc, stored);
    if (!std.mem.eql(u8, stored.token, rejected)) return .{ .stored = stored, .resend = true };
    const forced = (try loadCheckingSignIn(deps, alloc, sign_in, .force, rejected, trace_ctx, &google_sign_in_required)) orelse
        return .{ .stored = stored, .google_sign_in_required = google_sign_in_required };
    return .{ .stored = stored, .forced = forced, .resend = true };
}

const RefreshCancelled = struct {
    fn refresh(_: *anyopaque, _: Allocator, _: types.CredentialSource, _: CredentialRefreshMode, _: ?[]const u8, _: ?[]const u8) anyerror!?RefreshedGatewayCredential {
        return error.Cancelled;
    }
};

test "a cancelled sign-in refresh traces credential_refresh_cancelled, not credential_refresh_failed" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "");
    defer alloc.free(dir);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ dir, "trace.log" });
    defer alloc.free(trace_path);
    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTest(alloc, trace_path);

    var marker: u8 = 0;
    var deps: AgentRuntimeDeps = undefined;
    deps.ctx = &marker;
    deps.refresh_gateway_credential = RefreshCancelled.refresh;
    try std.testing.expect((try load(&deps, alloc, .{ .source = .fx_login }, .stored, null, .{})) == null);

    const io = io_mod.getIo();
    var file = try std.Io.Dir.openFileAbsolute(io, trace_path, .{});
    defer file.close(io);
    const trace = try io_mod.readFileToEnd(alloc, &file, 8192);
    defer alloc.free(trace);
    try std.testing.expectEqual(true, std.mem.find(u8, trace, "credential_refresh_cancelled") != null);
    try std.testing.expectEqual(true, std.mem.find(u8, trace, "source=fx_login mode=stored") != null);
    try std.testing.expectEqual(false, std.mem.find(u8, trace, "credential_refresh_failed") != null);
    try std.testing.expectEqual(false, std.mem.find(u8, trace, "err=Cancelled") != null);
}
