const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const model_catalog = @import("model_catalog.zig");
const model_provider = @import("../config/model_provider.zig");
const provider_catalog = @import("../auth/provider_catalog.zig");
const types = @import("../shared/types.zig");

pub const Surface = enum { tui, cli, acp };

pub const Context = struct {
    surface: Surface,
    source: ?types.CredentialSource = null,
};

pub fn reason(
    alloc: std.mem.Allocator,
    target: model_provider.ProviderId,
    failure: model_catalog.Failure,
    context: Context,
) std.mem.Allocator.Error![]u8 {
    const name = provider_catalog.label(target);
    var status_buf: [16]u8 = undefined;
    const status: []const u8 = if (failure.http_status) |code|
        fmt_rt.bufPrint(&status_buf, " (HTTP {d})", .{@backingInt(code)}) catch ""
    else
        "";
    return switch (failure.category) {
        .cancellation => alloc.dupe(u8, "Provider switching was cancelled."),
        .transport => fmt_rt.allocPrint(alloc, "fx couldn't connect to {s} to load the target provider catalog. Check your network connection or firewall.", .{model_catalog.serviceName(target)}),
        .authentication => if (isForbidden(failure))
            fmt_rt.allocPrint(alloc, "{s} refused access to its model list{s}. Check that this account or team can use {s}, then switch again.", .{ name, status, name })
        else
            fmt_rt.allocPrint(alloc, "{s} did not accept {s} for its model list{s}. {s}", .{ name, credentialNoun(context.source), status, rejectedNextStep(context) }),
        .rate_limited => fmt_rt.allocPrint(alloc, "{s} is busy{s}, so fx could not load its model list. Try again in a moment.", .{ name, status }),
        .gateway_unavailable => fmt_rt.allocPrint(alloc, "{s} did not answer{s}, so fx could not load its model list. Try again in a moment.", .{ name, status }),
        .malformed_response => fmt_rt.allocPrint(alloc, "{s} sent a model list fx could not read{s}. Try again in a moment.", .{ name, status }),
        .http_status => fmt_rt.allocPrint(alloc, "{s} refused the model list request{s}.", .{ name, status }),
        .resource_exhausted => fmt_rt.allocPrint(alloc, "fx ran out of memory while it loaded the {s} model list.", .{name}),
        .runtime => fmt_rt.allocPrint(alloc, "fx could not load the {s} model list because of an internal error.", .{name}),
    };
}

fn isForbidden(failure: model_catalog.Failure) bool {
    const code = failure.http_status orelse return false;
    return @backingInt(code) == 403;
}

const CredentialKind = enum { sign_in, api_key, oidc_token, other };

fn credentialKind(source: ?types.CredentialSource) CredentialKind {
    const value = source orelse return .sign_in;
    return switch (value) {
        .fx_login, .chatgpt_subscription, .grok_subscription, .google_subscription => .sign_in,
        .ai_gateway_api_key, .stored_key, .gemini_api_key => .api_key,
        .vercel_oidc_token => .oidc_token,
        .host_managed, .configured => .other,
    };
}

fn credentialNoun(source: ?types.CredentialSource) []const u8 {
    return switch (credentialKind(source)) {
        .sign_in => "the sign-in",
        .api_key => "the API key",
        .oidc_token => "the Vercel OIDC token",
        .other => "the credentials",
    };
}

fn rejectedNextStep(context: Context) []const u8 {
    return switch (credentialKind(context.source)) {
        .sign_in => switch (context.surface) {
            .tui => "Sign in again with /login, then switch again.",
            .cli => "Sign in again with fx login, then switch again.",
            .acp => "Sign in again, then switch again.",
        },
        .api_key => "Check the API key, then switch again.",
        .oidc_token => "Get a new Vercel OIDC token, then switch again.",
        .other => "Check the credentials, then switch again.",
    };
}
