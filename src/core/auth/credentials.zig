const std = @import("std");
const experiments = @import("../config/experiments.zig");
const text_utils = @import("../shared/text_utils.zig");
const builtin = @import("builtin");
const chatgpt_oauth = @import("chatgpt_oauth.zig");
const chatgpt_session = @import("chatgpt_session.zig");
const gemini_api_key = @import("gemini_api_key.zig");
const google_oauth = @import("google_oauth.zig");
const google_session = @import("google_session.zig");
const grok_oauth = @import("grok_oauth.zig");
const grok_session = @import("grok_session.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const host = @import("../hosts/host.zig");
const io_mod = @import("../shared/io.zig");
const model_provider = @import("../config/model_provider.zig");
const provider_catalog = @import("provider_catalog.zig");
const oauth = @import("oauth.zig");
const oauth_session = @import("oauth_session.zig");
const oauth_transport = @import("oauth_transport.zig");
const secret = @import("secret.zig");
const sign_in_trace = @import("sign_in_trace.zig");
const types = @import("../shared/types.zig");

pub const Source = types.CredentialSource;

pub const AuthMode = enum {
    local,
    host_managed,
};

pub const AuthModeError = error{InvalidAuthMode};

pub fn parseAuthMode(value: ?[]const u8) AuthModeError!AuthMode {
    const raw = value orelse return .local;
    if (std.mem.eql(u8, raw, "local")) return .local;
    if (std.mem.eql(u8, raw, "host-managed")) return .host_managed;
    return error.InvalidAuthMode;
}

pub const CatalogPublicOnly = union(enum) {
    no_credential,
    fx_login_team_required,
    fx_login_refresh_required,
    credential_refresh_required: Source,
    credential_refresh_failed: Source,
    authenticated_credential_rejected: Source,
    chatgpt_subscription,
    grok_subscription,

    fn credentialSource(self: CatalogPublicOnly) ?Source {
        return switch (self) {
            .no_credential => null,
            .fx_login_team_required, .fx_login_refresh_required => .fx_login,
            .credential_refresh_required => |source| source,
            .credential_refresh_failed => |source| source,
            .authenticated_credential_rejected => |source| source,
            .chatgpt_subscription => .chatgpt_subscription,
            .grok_subscription => .grok_subscription,
        };
    }
};

pub const CatalogPublicOnlyReason = std.meta.Tag(CatalogPublicOnly);

pub const CatalogAuthenticatedSource = enum {
    vercel_oidc_token,
    ai_gateway_api_key,
    fx_login,
    stored_key,
    chatgpt_subscription,
    grok_subscription,
    gemini_api_key,
    google_subscription,

    fn credentialSource(self: CatalogAuthenticatedSource) Source {
        return switch (self) {
            .vercel_oidc_token => .vercel_oidc_token,
            .ai_gateway_api_key => .ai_gateway_api_key,
            .fx_login => .fx_login,
            .stored_key => .stored_key,
            .chatgpt_subscription => .chatgpt_subscription,
            .grok_subscription => .grok_subscription,
            .gemini_api_key => .gemini_api_key,
            .google_subscription => .google_subscription,
        };
    }
};

const CatalogAuthority = enum {
    automatic,
    explicit,
};

pub const CatalogAccess = union(enum) {
    public_only: CatalogPublicOnly,
    authenticated: struct {
        source: CatalogAuthenticatedSource,
        credential: []const u8,
        team_context: ?[]const u8,
        account_id: ?[]const u8 = null,
        authority: CatalogAuthority = .automatic,
    },
    host_managed,

    pub fn credentialSource(self: CatalogAccess) ?Source {
        return switch (self) {
            .public_only => |access| access.credentialSource(),
            .authenticated => |access| access.source.credentialSource(),
            .host_managed => .host_managed,
        };
    }

    pub fn publicOnlyReason(self: CatalogAccess) ?CatalogPublicOnlyReason {
        const access = self.publicOnly() orelse return null;
        return std.meta.activeTag(access);
    }

    pub fn publicOnly(self: CatalogAccess) ?CatalogPublicOnly {
        return switch (self) {
            .public_only => |access| access,
            .authenticated, .host_managed => null,
        };
    }

    pub fn publicFallbackAfterRejection(self: CatalogAccess) ?CatalogAccess {
        return switch (self) {
            .public_only => null,
            .authenticated => |access| if (access.authority == .explicit or
                access.source == .chatgpt_subscription or
                access.source == .grok_subscription or
                access.source == .gemini_api_key or
                access.source == .google_subscription)
                null
            else
                .{
                    .public_only = .{
                        .authenticated_credential_rejected = access.source.credentialSource(),
                    },
                },
            .host_managed => null,
        };
    }

    pub fn withCredential(self: CatalogAccess, credential: []const u8) CatalogAccess {
        return switch (self) {
            .authenticated => |access| blk: {
                var renewed = access;
                renewed.credential = credential;
                break :blk .{ .authenticated = renewed };
            },
            .public_only, .host_managed => self,
        };
    }

    pub fn withExplicitAuthority(self: CatalogAccess) CatalogAccess {
        return switch (self) {
            .public_only => |access| .{ .public_only = access },
            .authenticated => |access| .{ .authenticated = .{
                .source = access.source,
                .credential = access.credential,
                .team_context = access.team_context,
                .account_id = access.account_id,
                .authority = .explicit,
            } },
            .host_managed => .host_managed,
        };
    }

    pub fn authorizationCredential(self: CatalogAccess) ?[]const u8 {
        return switch (self) {
            .public_only => null,
            .authenticated => |access| access.credential,
            .host_managed => null,
        };
    }

    pub fn teamContext(self: CatalogAccess) ?[]const u8 {
        const team = switch (self) {
            .public_only => return null,
            .authenticated => |access| access.team_context orelse return null,
            .host_managed => return null,
        };
        return if (team.len > 0) team else null;
    }

    pub fn accountId(self: CatalogAccess) ?[]const u8 {
        const account_id = switch (self) {
            .public_only => return null,
            .authenticated => |access| access.account_id orelse return null,
            .host_managed => return null,
        };
        return if (account_id.len > 0) account_id else null;
    }
};

pub fn catalogAccessAt(credential: ?Credential, now_ms: i64) CatalogAccess {
    const selected = credential orelse return .{ .public_only = .no_credential };
    if (selected.source == .fx_login and selected.needsRefreshAt(now_ms)) {
        return .{ .public_only = .fx_login_refresh_required };
    }
    if (sourceRefreshable(selected.source) and selected.needsRefreshAt(now_ms)) {
        return .{ .public_only = .{ .credential_refresh_required = selected.source } };
    }
    return catalogAccessForCredentialAndAccount(
        selected.source,
        selected.token,
        selected.gatewayTeam(),
        selected.accountId(),
    );
}

pub fn catalogAccessAfterRefreshFailure(source: Source) CatalogAccess {
    return .{
        .public_only = .{
            .credential_refresh_failed = source,
        },
    };
}

pub fn catalogAccessForCredential(
    source: ?Source,
    credential: []const u8,
    team_context: ?[]const u8,
) CatalogAccess {
    return catalogAccessForCredentialAndAccount(source, credential, team_context, null);
}

pub fn catalogAccessForCredentialAndAccount(
    source: ?Source,
    credential: []const u8,
    team_context: ?[]const u8,
    account_id: ?[]const u8,
) CatalogAccess {
    const selected_source = source orelse return .{ .public_only = .no_credential };
    if (selected_source == .host_managed) return .host_managed;
    const authenticated_source: CatalogAuthenticatedSource = switch (selected_source) {
        .vercel_oidc_token => .vercel_oidc_token,
        .ai_gateway_api_key => .ai_gateway_api_key,
        .stored_key => .stored_key,
        .chatgpt_subscription => .chatgpt_subscription,
        .grok_subscription => .grok_subscription,
        .gemini_api_key => .gemini_api_key,
        .google_subscription => .google_subscription,
        .host_managed => unreachable,
        .configured => return .{ .public_only = .no_credential },
        .fx_login => blk: {
            const team = team_context orelse
                return .{ .public_only = .fx_login_team_required };
            if (!types.validGatewayTeam(team))
                return .{ .public_only = .fx_login_team_required };
            break :blk .fx_login;
        },
    };
    return .{
        .authenticated = .{
            .source = authenticated_source,
            .credential = credential,
            .team_context = if (authenticated_source == .chatgpt_subscription or
                authenticated_source == .grok_subscription or
                authenticated_source == .gemini_api_key or
                authenticated_source == .google_subscription)
                null
            else
                team_context,
            .account_id = if (authenticated_source == .grok_subscription or
                authenticated_source == .google_subscription) account_id else null,
        },
    };
}

pub const stored_key_backend_label = if (builtin.target.os.tag == .macos) "macOS Keychain" else "profile file";

pub const LoadMode = enum { stored, refresh_if_needed };

const FxLoginRefreshMode = union(enum) {
    if_needed,
    force,
    replace_rejected: []const u8,
};

pub const missing_credential_message = "fx needs access to Vercel AI Gateway. Run fx login to sign in, fx login vercel --api-key to use an API key, or set AI_GATEWAY_API_KEY.";
pub const missing_interactive_credential_message = "fx needs access to Vercel AI Gateway. Run /login to sign in, /provider to use an API key, or set AI_GATEWAY_API_KEY.";
pub const missing_chatgpt_credential_message = "fx needs a Codex subscription login for this model. Run fx login codex.";
pub const missing_chatgpt_interactive_credential_message = "Codex needs a subscription login. Run /login, open Connections, then choose Codex subscription.";
pub const missing_grok_credential_message = "fx needs a Grok subscription login for this model. Run fx login grok.";
pub const missing_grok_interactive_credential_message = "Grok needs a subscription login. Run /login, open Connections, then choose Grok subscription.";
pub const missing_google_credential_message = "fx needs a Google login or Gemini API key for this model. Run fx login google, fx login google --api-key, or set GEMINI_API_KEY.";
pub const google_sign_in_required_message = "Sign in with Google again: run fx login google.";
pub const google_session_damaged_message = "Your saved Google sign-in is damaged. Run fx login google to sign in again.";
pub const unreadable_store_message = "fx could not read the stored API key from " ++ stored_key_backend_label ++ ". A key may be saved but unreadable. Set FX_TRACE_LOG for the failing step, or set AI_GATEWAY_API_KEY.";
pub const host_managed_auth_message = "Authentication is managed by the host.";

pub const Credential = struct {
    token: []u8,
    source: Source,
    account_id: ?[]u8 = null,
    team_id: ?[]u8 = null,
    team_slug: ?[]u8 = null,
    refresh_after_ms: ?i64 = null,

    pub fn clone(self: Credential, alloc: std.mem.Allocator) !Credential {
        const token = try alloc.dupe(u8, self.token);
        errdefer secret.zeroAndFree(alloc, token);
        const account_id = if (self.account_id) |value| try alloc.dupe(u8, value) else null;
        errdefer if (account_id) |value| alloc.free(value);
        const team_id = if (self.team_id) |value| try alloc.dupe(u8, value) else null;
        errdefer if (team_id) |value| alloc.free(value);
        const team_slug = if (self.team_slug) |value| try alloc.dupe(u8, value) else null;
        errdefer if (team_slug) |value| alloc.free(value);
        return .{
            .token = token,
            .source = self.source,
            .account_id = account_id,
            .team_id = team_id,
            .team_slug = team_slug,
            .refresh_after_ms = self.refresh_after_ms,
        };
    }

    pub fn deinit(self: *Credential, alloc: std.mem.Allocator) void {
        secret.zeroAndFree(alloc, self.token);
        if (self.account_id) |account_id| alloc.free(account_id);
        if (self.team_id) |team| alloc.free(team);
        if (self.team_slug) |team| alloc.free(team);
        self.* = undefined;
    }

    pub fn gatewayTeam(self: Credential) ?[]const u8 {
        if (self.team_id) |team| return team;
        return self.team_slug;
    }

    pub fn accountId(self: Credential) ?[]const u8 {
        return self.account_id;
    }

    pub fn needsRefreshAt(self: Credential, now_ms: i64) bool {
        const refresh_after_ms = self.refresh_after_ms orelse return false;
        return refresh_after_ms <= now_ms;
    }
};

pub const StoredKeyReadStatus = enum {
    not_attempted,
    not_found,
    unavailable,
};

pub const FxLoginReadStatus = enum {
    not_attempted,
    absent,
    unavailable,
};

pub const LoadFailure = struct {
    source: Source,
    err: anyerror,
};

pub const Resolution = struct {
    credential: ?Credential = null,
    stored_key_status: StoredKeyReadStatus = .not_attempted,
    fx_login_status: FxLoginReadStatus = .not_attempted,
    failure: ?LoadFailure = null,
};

pub fn resolve(
    alloc: std.mem.Allocator,
    transport: oauth_transport.Provider,
    secret_store: host.SecretStore,
    mode: LoadMode,
) !Resolution {
    return resolvePreferring(alloc, transport, secret_store, mode, null);
}

pub fn resolveForProvider(
    alloc: std.mem.Allocator,
    transport: oauth_transport.Provider,
    secret_store: host.SecretStore,
    mode: LoadMode,
    provider: model_provider.ProviderId,
    preferred: ?Source,
) !Resolution {
    if (provider == .configured) {
        var registry = try @import("../config/config_runtime.zig").loadConfiguredProviders(alloc);
        defer registry.deinit(alloc);
        const bound = try provider.bind(registry);
        const definition = registry.get(bound.label()).?;
        return switch (definition.auth) {
            .none => .{ .credential = .{ .token = try alloc.dupe(u8, ""), .source = .configured } },
            .bearer => |env| .{ .credential = try loadEnvCredential(alloc, env, .configured) },
            .command => .{ .credential = .{ .token = try alloc.dupe(u8, ""), .source = .configured } },
        };
    }
    if (provider == .google) {
        if (preferred) |explicit| {
            if (model_provider.authorizesCredential(.google, explicit) and explicit != .host_managed) {
                const chosen = loadPreferredSource(alloc, transport, secret_store, mode, explicit) catch |err| {
                    if (err == error.OutOfMemory or err == error.Cancelled) return err;
                    debug_trace.logf("auth", "provider source load failed source={t} err={t}", .{ explicit, err });
                    return .{ .failure = .{ .source = explicit, .err = err } };
                };
                return .{ .credential = chosen };
            }
        }
        const plan = loadPreferredSource(alloc, transport, secret_store, mode, .google_subscription) catch |err| {
            if (err == error.OutOfMemory or err == error.Cancelled) return err;
            debug_trace.logf("auth", "provider source load failed source=google_subscription err={t}", .{err});
            return .{ .failure = .{ .source = .google_subscription, .err = err } };
        };
        if (plan) |credential| return .{ .credential = credential };

        const api_key = loadPreferredSource(alloc, transport, secret_store, mode, .gemini_api_key) catch |err| {
            if (err == error.OutOfMemory or err == error.Cancelled) return err;
            debug_trace.logf("auth", "provider source load failed source=gemini_api_key err={t}", .{err});
            return .{ .failure = .{ .source = .gemini_api_key, .err = err } };
        };
        return .{ .credential = api_key };
    }
    if (provider != .gateway) {
        const source = provider_catalog.find(provider).login_source;
        const credential = loadPreferredSource(alloc, transport, secret_store, mode, source) catch |err| {
            if (err == error.OutOfMemory or err == error.Cancelled) return err;
            debug_trace.logf("auth", "provider source load failed source={t} err={t}", .{ source, err });
            return .{ .failure = .{ .source = source, .err = err } };
        };
        return .{ .credential = credential };
    }
    return resolvePreferring(
        alloc,
        transport,
        secret_store,
        mode,
        if (preferred == .chatgpt_subscription or preferred == .grok_subscription or preferred == .gemini_api_key or preferred == .google_subscription) null else preferred,
    );
}

pub fn resolvePreferring(
    alloc: std.mem.Allocator,
    transport: oauth_transport.Provider,
    secret_store: host.SecretStore,
    mode: LoadMode,
    preferred: ?Source,
) !Resolution {
    if (preferred) |source| {
        if (source == .stored_key and secret_store.isDisabled()) {
            debug_trace.logf("auth", "explicit source unavailable source={t} reason=disabled", .{source});
            return .{};
        }

        const chosen = loadPreferredSource(alloc, transport, secret_store, mode, source) catch |err| {
            if (err == error.OutOfMemory or err == error.Cancelled) return err;
            debug_trace.logf("auth", "explicit source load failed source={t} err={t}", .{ source, err });
            return unavailableExplicitResolution(source, err);
        };
        if (chosen) |credential| return .{ .credential = credential };
        debug_trace.logf("auth", "explicit source unavailable source={t}", .{source});
        return missingExplicitResolution(source);
    }

    if (try loadSource(alloc, transport, secret_store, .vercel_oidc_token)) |credential| return .{ .credential = credential };
    if (try loadSource(alloc, transport, secret_store, .ai_gateway_api_key)) |credential| return .{ .credential = credential };

    var fx_login_status: FxLoginReadStatus = .absent;
    var failure: ?LoadFailure = null;
    const fx_login = loadFxLoginForPrecedence(alloc, transport, mode) catch |err| blk: {
        if (err == error.OutOfMemory or err == error.Cancelled) return err;
        fx_login_status = .unavailable;
        failure = .{ .source = .fx_login, .err = err };
        debug_trace.logf("auth", "fx login load failed mode={t} err={t}; using precedence", .{ mode, err });
        break :blk null;
    };
    if (fx_login) |credential| return .{ .credential = credential };

    if (secret_store.isDisabled()) return .{ .fx_login_status = fx_login_status, .failure = failure };

    var status: StoredKeyReadStatus = .not_found;
    const stored = loadSource(alloc, transport, secret_store, .stored_key) catch |err| blk: {
        if (err == error.OutOfMemory) return err;
        status = .unavailable;
        failure = .{ .source = .stored_key, .err = err };
        debug_trace.logf("auth", "stored key load failed err={t} status={t}", .{ err, status });
        break :blk null;
    };
    if (stored) |credential| return .{ .credential = credential, .fx_login_status = fx_login_status };
    return .{ .stored_key_status = status, .fx_login_status = fx_login_status, .failure = failure };
}

fn missingExplicitResolution(source: Source) Resolution {
    return switch (source) {
        .fx_login => .{ .fx_login_status = .absent },
        .stored_key => .{ .stored_key_status = .not_found },
        .vercel_oidc_token,
        .ai_gateway_api_key,
        .chatgpt_subscription,
        .grok_subscription,
        .gemini_api_key,
        .google_subscription,
        .host_managed,
        .configured,
        => .{},
    };
}

fn unavailableExplicitResolution(source: Source, err: anyerror) Resolution {
    var resolution: Resolution = switch (source) {
        .fx_login => .{ .fx_login_status = .unavailable },
        .stored_key => .{ .stored_key_status = .unavailable },
        .vercel_oidc_token,
        .ai_gateway_api_key,
        .chatgpt_subscription,
        .grok_subscription,
        .gemini_api_key,
        .google_subscription,
        .host_managed,
        .configured,
        => .{},
    };
    resolution.failure = .{ .source = source, .err = err };
    return resolution;
}

fn loadFxLoginForPrecedence(
    alloc: std.mem.Allocator,
    transport: oauth_transport.Provider,
    mode: LoadMode,
) !?Credential {
    return switch (mode) {
        .stored => loadStoredFxLoginCredential(alloc),
        .refresh_if_needed => loadFxLoginCredential(alloc, transport),
    };
}

fn loadPreferredSource(
    alloc: std.mem.Allocator,
    transport: oauth_transport.Provider,
    secret_store: host.SecretStore,
    mode: LoadMode,
    source: Source,
) !?Credential {
    return switch (source) {
        .fx_login => switch (mode) {
            .stored => loadStoredFxLoginCredential(alloc),
            .refresh_if_needed => loadFxLoginCredential(alloc, transport),
        },
        .chatgpt_subscription => switch (mode) {
            .stored => loadStoredChatGptCredential(alloc),
            .refresh_if_needed => loadChatGptCredential(alloc, transport, .if_needed),
        },
        .grok_subscription => switch (mode) {
            .stored => loadStoredGrokCredential(alloc),
            .refresh_if_needed => loadGrokCredential(alloc, transport, .if_needed),
        },
        .google_subscription => switch (mode) {
            .stored => loadStoredGoogleCredential(alloc),
            .refresh_if_needed => loadGoogleCredential(alloc, transport, .if_needed),
        },
        .vercel_oidc_token,
        .ai_gateway_api_key,
        .stored_key,
        .gemini_api_key,
        .host_managed,
        .configured,
        => loadSource(alloc, transport, secret_store, source),
    };
}

pub fn loadSource(
    alloc: std.mem.Allocator,
    transport: oauth_transport.Provider,
    secret_store: host.SecretStore,
    source: Source,
) !?Credential {
    return switch (source) {
        .vercel_oidc_token => loadEnvCredential(alloc, "VERCEL_OIDC_TOKEN", source),
        .ai_gateway_api_key => loadEnvCredential(alloc, "AI_GATEWAY_API_KEY", source),
        .fx_login => loadFxLoginCredential(alloc, transport),
        .stored_key => loadStoredKeyCredential(alloc, secret_store),
        .chatgpt_subscription => loadChatGptCredential(alloc, transport, .if_needed),
        .grok_subscription => loadGrokCredential(alloc, transport, .if_needed),
        .gemini_api_key => loadGeminiApiKeyCredential(alloc),
        .google_subscription => loadGoogleCredential(alloc, transport, .if_needed),
        .host_managed, .configured => null,
    };
}

pub fn sourceExists(
    alloc: std.mem.Allocator,
    secret_store: host.SecretStore,
    source: Source,
) !bool {
    try requireSourceStorage(source);
    return switch (source) {
        .vercel_oidc_token => nonEmptyEnvValue("VERCEL_OIDC_TOKEN") != null,
        .ai_gateway_api_key => nonEmptyEnvValue("AI_GATEWAY_API_KEY") != null,
        .fx_login => blk: {
            const loaded = oauth_session.load(alloc) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => {
                    debug_trace.logf("auth", "source probe failed source=fx_login err={t}", .{err});
                    break :blk false;
                },
            };
            var session = loaded orelse break :blk false;
            defer session.deinit(alloc);
            break :blk true;
        },
        .chatgpt_subscription => chatgpt_oauth.sourceExists(alloc) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => blk: {
                debug_trace.logf("auth", "source probe failed source=chatgpt err={t}", .{err});
                break :blk false;
            },
        },
        .grok_subscription => grok_oauth.sourceExists(alloc) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => blk: {
                debug_trace.logf("auth", "source probe failed source=grok err={t}", .{err});
                break :blk false;
            },
        },
        .stored_key => blk: {
            if (secret_store.isDisabled()) break :blk false;
            break :blk switch (secret_store.presence()) {
                .present => true,
                .missing => false,
                .unavailable => {
                    debug_trace.logf(
                        "auth",
                        "source probe failed source=stored_key err=StoredKeyUnreadable",
                        .{},
                    );
                    return error.StoredKeyUnreadable;
                },
            };
        },
        .gemini_api_key => blk: {
            if (!experiments.on(.google)) break :blk false;
            if (nonEmptyEnvValue("GEMINI_API_KEY") != null) break :blk true;
            break :blk switch (gemini_api_key.presence()) {
                .present => true,
                .missing => false,
                .unavailable => {
                    debug_trace.logf(
                        "auth",
                        "source probe failed source=gemini_api_key err=StoredKeyUnreadable",
                        .{},
                    );
                    return error.StoredKeyUnreadable;
                },
            };
        },
        .google_subscription => if (!experiments.on(.google)) false else google_oauth.sourceExists(alloc) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => blk: {
                debug_trace.logf("auth", "source probe failed source=google err={t}", .{err});
                break :blk false;
            },
        },
        .host_managed, .configured => false,
    };
}

pub fn sourcePresence(
    secret_store: host.SecretStore,
    source: Source,
) host.SecretStorePresence {
    return switch (source) {
        .vercel_oidc_token => if (nonEmptyEnvValue("VERCEL_OIDC_TOKEN") != null)
            .present
        else
            .missing,
        .ai_gateway_api_key => if (nonEmptyEnvValue("AI_GATEWAY_API_KEY") != null)
            .present
        else
            .missing,
        .fx_login => oauth_session.presence(),
        .stored_key => if (secret_store.isDisabled())
            .missing
        else
            secret_store.presence(),
        .chatgpt_subscription => chatgpt_session.presence(),
        .grok_subscription => grok_session.presence(),
        .gemini_api_key => if (!experiments.on(.google))
            .missing
        else if (nonEmptyEnvValue("GEMINI_API_KEY") != null)
            .present
        else
            gemini_api_key.presence(),
        .google_subscription => if (!experiments.on(.google)) .missing else google_session.presence(),
        .host_managed, .configured => .missing,
    };
}

pub fn requireSourceStorage(source: Source) error{CredentialStorageUnavailable}!void {
    if (!sourceRefreshable(source)) return;
    if (sourcePresence(host.unavailable_secret_store, source) == .unavailable) {
        debug_trace.logf("auth", "credential storage unavailable source={t}", .{source});
        return error.CredentialStorageUnavailable;
    }
}

pub fn requireSignInStorage(source: Source) error{CredentialStorageUnavailable}!void {
    switch (source) {
        .fx_login => try oauth_session.requireSignInStorage(),
        .chatgpt_subscription => try chatgpt_session.requireSignInStorage(),
        .grok_subscription => try grok_session.requireSignInStorage(),
        .google_subscription => try google_session.requireSignInStorage(),
        .vercel_oidc_token,
        .ai_gateway_api_key,
        .stored_key,
        .gemini_api_key,
        .host_managed,
        .configured,
        => {},
    }
}

fn loadEnvCredential(
    alloc: std.mem.Allocator,
    name: []const u8,
    source: Source,
) !?Credential {
    const value = nonEmptyEnvValue(name) orelse return null;
    return .{
        .token = try alloc.dupe(u8, value),
        .source = source,
    };
}

fn loadStoredKeyCredential(
    alloc: std.mem.Allocator,
    secret_store: host.SecretStore,
) !?Credential {
    if (secret_store.isDisabled()) return null;
    const value = (try secret_store.load(alloc)) orelse return null;
    return .{ .token = value, .source = .stored_key };
}

fn loadGeminiApiKeyCredential(alloc: std.mem.Allocator) !?Credential {
    if (!experiments.on(.google)) return null;
    if (try loadEnvCredential(alloc, "GEMINI_API_KEY", .gemini_api_key)) |env_credential| {
        return env_credential;
    }
    const value = (try gemini_api_key.load(alloc)) orelse return null;
    return .{ .token = value, .source = .gemini_api_key };
}

fn loadChatGptCredential(
    alloc: std.mem.Allocator,
    transport: oauth_transport.Provider,
    mode: chatgpt_oauth.RefreshMode,
) !?Credential {
    try requireSourceStorage(.chatgpt_subscription);
    var access = (try chatgpt_oauth.loadAccess(alloc, transport, mode)) orelse return null;
    defer access.deinit(alloc);
    const token = access.access_token;
    access.access_token = &.{};
    const account_id = access.account_id;
    access.account_id = &.{};
    return .{
        .token = token,
        .source = .chatgpt_subscription,
        .account_id = account_id,
        .refresh_after_ms = access.refresh_after_ms,
    };
}

fn loadStoredChatGptCredential(alloc: std.mem.Allocator) !?Credential {
    return loadChatGptCredential(alloc, oauth_transport.unavailable_provider, .stored);
}

fn loadGrokCredential(
    alloc: std.mem.Allocator,
    transport: oauth_transport.Provider,
    mode: grok_oauth.RefreshMode,
) !?Credential {
    try requireSourceStorage(.grok_subscription);
    var access = (try grok_oauth.loadAccess(alloc, transport, mode)) orelse return null;
    defer access.deinit(alloc);
    const token = access.access_token;
    access.access_token = &.{};
    const account_id = access.account_id;
    access.account_id = &.{};
    return .{
        .token = token,
        .source = .grok_subscription,
        .account_id = account_id,
        .refresh_after_ms = access.refresh_after_ms,
    };
}

fn loadStoredGrokCredential(alloc: std.mem.Allocator) !?Credential {
    return loadGrokCredential(alloc, oauth_transport.unavailable_provider, .stored);
}

fn loadGoogleCredential(
    alloc: std.mem.Allocator,
    transport: oauth_transport.Provider,
    mode: google_oauth.RefreshMode,
) !?Credential {
    if (!experiments.on(.google)) return null;
    try requireSourceStorage(.google_subscription);
    var access = (try google_oauth.loadAccess(alloc, transport, mode)) orelse return null;
    defer access.deinit(alloc);
    const token = access.access_token;
    access.access_token = &.{};
    const account_id = access.account_id;
    access.account_id = &.{};
    return .{
        .token = token,
        .source = .google_subscription,
        .account_id = account_id,
        .refresh_after_ms = access.refresh_after_ms,
    };
}

fn loadStoredGoogleCredential(alloc: std.mem.Allocator) !?Credential {
    return loadGoogleCredential(alloc, oauth_transport.unavailable_provider, .stored);
}

fn nonEmptyEnvValue(name: []const u8) ?[]const u8 {
    return nonEmptyValue(io_mod.getenv(name));
}

fn nonEmptyValue(value: ?[]const u8) ?[]const u8 {
    const raw = value orelse return null;
    if (std.mem.trim(u8, raw, " \t\r\n").len == 0) return null;
    return raw;
}

pub fn loadFxLoginCredential(
    alloc: std.mem.Allocator,
    transport: oauth_transport.Provider,
) !?Credential {
    try requireSourceStorage(.fx_login);
    var session = (try oauth_session.load(alloc)) orelse return null;
    defer session.deinit(alloc);

    if (session.expired(io_mod.milliTimestamp())) {
        return refreshFxLoginCredentialLocked(alloc, transport, .if_needed);
    }

    return takeCredentialFromSession(&session, null);
}

fn loadStoredFxLoginCredential(alloc: std.mem.Allocator) !?Credential {
    try requireSourceStorage(.fx_login);
    var session = (try oauth_session.load(alloc)) orelse return null;
    defer session.deinit(alloc);
    return takeCredentialFromSession(&session, null);
}

pub fn loadStoredSource(alloc: std.mem.Allocator, source: Source) !?Credential {
    return switch (source) {
        .fx_login => loadStoredFxLoginCredential(alloc),
        .chatgpt_subscription => loadStoredChatGptCredential(alloc),
        .grok_subscription => loadStoredGrokCredential(alloc),
        .google_subscription => loadStoredGoogleCredential(alloc),
        .vercel_oidc_token, .ai_gateway_api_key, .stored_key, .gemini_api_key, .host_managed, .configured => null,
    };
}

pub fn refreshFxLoginCredential(
    alloc: std.mem.Allocator,
    transport: oauth_transport.Provider,
    rejected_token: ?[]const u8,
) !?Credential {
    const mode: FxLoginRefreshMode = if (rejected_token) |token| .{ .replace_rejected = token } else .force;
    return refreshFxLoginCredentialLocked(alloc, transport, mode);
}

pub fn refreshChatGptCredential(
    alloc: std.mem.Allocator,
    transport: oauth_transport.Provider,
    rejected_token: ?[]const u8,
) !?Credential {
    const mode: chatgpt_oauth.RefreshMode = if (rejected_token) |token| .{ .replace_rejected = token } else .force;
    return loadChatGptCredential(alloc, transport, mode);
}

pub fn refreshGrokCredential(
    alloc: std.mem.Allocator,
    transport: oauth_transport.Provider,
    rejected_token: ?[]const u8,
) !?Credential {
    const mode: grok_oauth.RefreshMode = if (rejected_token) |token| .{ .replace_rejected = token } else .force;
    return loadGrokCredential(alloc, transport, mode);
}

pub fn refreshGoogleCredential(
    alloc: std.mem.Allocator,
    transport: oauth_transport.Provider,
    rejected_token: ?[]const u8,
) !?Credential {
    const mode: google_oauth.RefreshMode = if (rejected_token) |token| .{ .replace_rejected = token } else .force;
    return loadGoogleCredential(alloc, transport, mode);
}

fn refreshFxLoginCredentialLocked(
    alloc: std.mem.Allocator,
    transport: oauth_transport.Provider,
    mode: FxLoginRefreshMode,
) !?Credential {
    const started = io_mod.awakeMilliTimestamp();
    var step: FxLoginRefreshStep = .storage;
    return refreshFxLoginCredentialSteps(alloc, transport, mode, started, &step) catch |err| {
        const cancelled = err == error.Cancelled;
        sign_in_trace.record(.refresh, !cancelled, "mode={t} outcome={s} step={t} err={s} ms={d}", .{
            mode,
            if (cancelled) "cancelled" else "failed",
            step,
            @errorName(err),
            io_mod.awakeMilliTimestamp() - started,
        });
        return err;
    };
}

fn refreshFxLoginCredentialSteps(
    alloc: std.mem.Allocator,
    transport: oauth_transport.Provider,
    mode: FxLoginRefreshMode,
    started: i64,
    step: *FxLoginRefreshStep,
) !?Credential {
    try requireSourceStorage(.fx_login);
    step.* = .lock;
    var mutation = (try oauth_session.beginExistingMutation()) orelse {
        sign_in_trace.record(.refresh, true, "mode={t} outcome=no_saved_login step=lock", .{mode});
        return null;
    };
    defer mutation.deinit();

    step.* = .load;
    var session = (try mutation.load(alloc)) orelse {
        sign_in_trace.record(.refresh, true, "mode={t} outcome=no_saved_login step=load", .{mode});
        return null;
    };
    defer session.deinit(alloc);

    var refreshed_at_ms: ?i64 = null;
    const saved_expired = session.expired(io_mod.milliTimestamp());
    if (fxLoginNeedsRotation(mode, session.access_token, saved_expired)) {
        step.* = .issuer;
        try refreshFxSession(alloc, transport, &mutation, &session);
        refreshed_at_ms = io_mod.milliTimestamp();
    } else if (mode == .replace_rejected) {
        debug_trace.logf("auth", "fx login refresh skipped reason=saved_login_replaced", .{});
    }
    sign_in_trace.record(.refresh, false, "mode={t} outcome={s} saved_expired={} ms={d}", .{
        mode,
        if (refreshed_at_ms != null) "rotated" else "saved_login_used",
        saved_expired,
        io_mod.awakeMilliTimestamp() - started,
    });
    return takeCredentialFromSession(&session, refreshed_at_ms);
}

const FxLoginRefreshStep = enum { storage, lock, load, issuer };

fn fxLoginNeedsRotation(mode: FxLoginRefreshMode, saved_access_token: []const u8, saved_expired: bool) bool {
    return switch (mode) {
        .if_needed => saved_expired,
        .force => true,
        .replace_rejected => |rejected| oauth.rejectedLoginRotates(saved_access_token, rejected, saved_expired),
    };
}

pub fn refreshFxSession(
    alloc: std.mem.Allocator,
    transport: oauth_transport.Provider,
    mutation: *oauth_session.Mutation,
    session: *oauth_session.Session,
) !void {
    try mutation.requireWritable();
    const started = io_mod.awakeMilliTimestamp();
    var progress: IssuerProgress = .{};
    refreshFxSessionSteps(alloc, transport, mutation, session, &progress) catch |err| {
        const cancelled = err == error.Cancelled;
        sign_in_trace.record(.issuer, !cancelled, "outcome={s} step={t} err={s} ms={d} login_deleted={}", .{
            if (cancelled) "cancelled" else "failed",
            progress.step,
            @errorName(err),
            io_mod.awakeMilliTimestamp() - started,
            progress.login_deleted,
        });
        return err;
    };
    sign_in_trace.record(.issuer, false, "outcome=rotated ms={d}", .{io_mod.awakeMilliTimestamp() - started});
}

fn refreshFxSessionSteps(
    alloc: std.mem.Allocator,
    transport: oauth_transport.Provider,
    mutation: *oauth_session.Mutation,
    session: *oauth_session.Session,
    progress: *IssuerProgress,
) !void {
    const issuer_url = session.issuer;
    mutation.restamp();
    var metadata = try oauth.discover(alloc, transport, issuer_url);
    defer metadata.deinit(alloc);
    try oauth_session.validateE2EEndpoint(issuer_url, metadata.token_endpoint);

    progress.step = .token;
    mutation.restamp();
    var refreshed = oauth.refreshToken(
        alloc,
        transport,
        metadata,
        session.client_id,
        session.refresh_token,
    ) catch |err| {
        if (err == error.InvalidOAuthResponse) {
            debug_trace.logf("auth", "retiring fx login session reason={s}", .{@errorName(err)});
            try retire_fx_session(alloc, mutation, session);
            progress.login_deleted = true;
            return error.NoRefreshToken;
        }
        if (refresh_rejection_requires_sign_in(err)) {
            debug_trace.logf("auth", "retiring terminal fx login session reason={s}", .{@errorName(err)});
            try retire_fx_session(alloc, mutation, session);
            progress.login_deleted = true;
        }
        return err;
    };
    defer refreshed.deinit(alloc);
    progress.step = .save;

    const rotated_refresh_token = refreshed.refresh_token orelse {
        debug_trace.logf("auth", "retiring fx login session reason=NoRefreshToken", .{});
        try retire_fx_session(alloc, mutation, session);
        progress.login_deleted = true;
        return error.NoRefreshToken;
    };
    const expires_at_ms = oauth.expiryTimestampMs(
        io_mod.milliTimestamp(),
        refreshed.expires_in,
    ) catch |err| {
        debug_trace.logf("auth", "retiring fx login session reason={s}", .{@errorName(err)});
        try retire_fx_session(alloc, mutation, session);
        progress.login_deleted = true;
        return error.NoRefreshToken;
    };

    const replacement = oauth_session.Session{
        .issuer = session.issuer,
        .client_id = session.client_id,
        .access_token = refreshed.access_token,
        .refresh_token = rotated_refresh_token,
        .expires_at_ms = expires_at_ms,
        .scope = refreshed.scope,
        .token_type = refreshed.token_type,
        .team_slug = session.team_slug,
        .team_id = session.team_id,
    };
    mutation.save(alloc, replacement) catch |err| {
        debug_trace.logf("auth", "retiring fx login session after refresh save failed err={s}", .{@errorName(err)});
        if (retire_fx_session(alloc, mutation, session)) |_| {
            progress.login_deleted = true;
        } else |cleanup_err| {
            debug_trace.logf("auth", "fx login session retirement failed err={s}", .{@errorName(cleanup_err)});
        }
        return error.OAuthSessionCleanupUncertain;
    };

    secret.zeroAndFree(alloc, session.access_token);
    session.access_token = refreshed.access_token;
    refreshed.access_token = &.{};

    secret.zeroAndFree(alloc, session.refresh_token);
    session.refresh_token = rotated_refresh_token;
    refreshed.refresh_token = null;

    alloc.free(session.scope);
    session.scope = refreshed.scope;
    refreshed.scope = &.{};

    alloc.free(session.token_type);
    session.token_type = refreshed.token_type;
    refreshed.token_type = &.{};

    session.expires_at_ms = expires_at_ms;
}

const IssuerProgress = struct {
    step: enum { discover, token, save } = .discover,
    login_deleted: bool = false,
};

fn refresh_rejection_requires_sign_in(err: anyerror) bool {
    return switch (err) {
        error.InvalidGrant,
        error.AccessDenied,
        error.ExpiredToken,
        error.InvalidClient,
        => true,
        else => false,
    };
}

fn retire_fx_session(
    alloc: std.mem.Allocator,
    mutation: *oauth_session.Mutation,
    session: *const oauth_session.Session,
) !void {
    keepRetiredTeam(alloc, mutation, session);
    const result = mutation.delete(alloc) catch return error.OAuthSessionCleanupUncertain;
    if (result.local_cleanup_failed) return error.OAuthSessionCleanupUncertain;
}

fn keepRetiredTeam(
    alloc: std.mem.Allocator,
    mutation: *oauth_session.Mutation,
    session: *const oauth_session.Session,
) void {
    if (oauth_session.hasKeepableTeam(session.team_id, session.team_slug)) {
        mutation.keepTeam(alloc, session.team_id, session.team_slug) catch |err| {
            debug_trace.logf("auth", "retired fx login team not kept err={s}", .{@errorName(err)});
            return;
        };
        debug_trace.logf("auth", "retired fx login team kept", .{});
        return;
    }
    const forgotten = mutation.forgetTeam() catch |err| {
        debug_trace.logf("auth", "kept team not forgotten reason=retired_login_has_no_team err={s}", .{@errorName(err)});
        return;
    };
    if (forgotten) debug_trace.logf("auth", "kept team forgotten reason=retired_login_has_no_team", .{});
}

fn takeCredentialFromSession(session: *oauth_session.Session, refreshed_at_ms: ?i64) Credential {
    const token = session.access_token;
    session.access_token = &.{};
    const team_id = session.team_id;
    session.team_id = null;
    const team_slug = session.team_slug;
    session.team_slug = null;
    return .{
        .token = token,
        .source = .fx_login,
        .team_id = team_id,
        .team_slug = team_slug,
        .refresh_after_ms = credentialRefreshAfterMs(session.expires_at_ms, refreshed_at_ms),
    };
}

fn credentialRefreshAfterMs(expires_at_ms: i64, refreshed_at_ms: ?i64) i64 {
    const refresh_after_ms = oauth_session.refresh_deadline_ms(expires_at_ms);
    const refreshed_at = refreshed_at_ms orelse return refresh_after_ms;
    if (refresh_after_ms > refreshed_at) return refresh_after_ms;
    return expires_at_ms;
}

pub fn sourceLabel(source: Source) []const u8 {
    return switch (source) {
        .vercel_oidc_token => "VERCEL_OIDC_TOKEN",
        .ai_gateway_api_key => "AI_GATEWAY_API_KEY",
        .fx_login => "fx login",
        .stored_key => "stored API key (" ++ stored_key_backend_label ++ ")",
        .chatgpt_subscription => "Codex subscription",
        .grok_subscription => "Grok subscription",
        .gemini_api_key => "Gemini API key",
        .google_subscription => "Google AI Ultra plan",
        .host_managed => "host managed",
        .configured => "configured provider",
    };
}

pub fn sourceRefreshable(source: Source) bool {
    return switch (source) {
        .fx_login, .chatgpt_subscription, .grok_subscription, .google_subscription => true,
        .vercel_oidc_token,
        .ai_gateway_api_key,
        .stored_key,
        .gemini_api_key,
        .host_managed,
        .configured,
        => false,
    };
}

const CredentialTestEnv = struct {
    alloc: std.mem.Allocator,
    map: std.process.Environ.Map,

    fn install(alloc: std.mem.Allocator, entries: []const [2][]const u8) !*CredentialTestEnv {
        const self = try alloc.create(CredentialTestEnv);
        errdefer alloc.destroy(self);
        self.* = .{
            .alloc = alloc,
            .map = std.process.Environ.Map.init(alloc),
        };
        errdefer self.map.deinit();

        try self.map.put("FX_DISABLE_KEYCHAIN", "1");
        for (entries) |entry| try self.map.put(entry[0], entry[1]);
        io_mod.setEnvironMap(&self.map);
        return self;
    }

    fn deinit(self: *CredentialTestEnv) void {
        io_mod.resetEnvironForTest();
        self.map.deinit();
        const alloc = self.alloc;
        alloc.destroy(self);
    }
};

const FxLoginRefreshProbe = struct {
    token_disposition: oauth_transport.Disposition,
    token_body: []const u8,
    auth_path_to_make_read_only: ?[]const u8 = null,
    auth_path_to_make_folder: ?[]const u8 = null,
    calls: usize = 0,

    fn provider(self: *FxLoginRefreshProbe) oauth_transport.Provider {
        return .{ .context = self, .execute_fn = execute };
    }

    fn execute(
        raw: ?*anyopaque,
        alloc: std.mem.Allocator,
        request: oauth_transport.Request,
    ) !oauth_transport.Response {
        const self: *FxLoginRefreshProbe = @ptrCast(@alignCast(raw.?));
        const response_body = switch (self.calls) {
            0 => blk: {
                if (request.method != .get) return error.UnexpectedOAuthRequest;
                break :blk "{\"issuer\":\"https://vercel.com\",\"device_authorization_endpoint\":\"https://vercel.com/oauth/device\",\"token_endpoint\":\"https://vercel.com/oauth/token\"}";
            },
            1 => blk: {
                if (request.method != .post_form) return error.UnexpectedOAuthRequest;
                if (self.auth_path_to_make_read_only) |auth_path| {
                    var file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), auth_path, .{ .mode = .read_write });
                    defer file.close(io_mod.getIo());
                    try file.setPermissions(
                        io_mod.getIo(),
                        std.Io.File.Permissions.fromMode(0o400),
                    );
                }
                if (self.auth_path_to_make_folder) |auth_path| {
                    try std.Io.Dir.deleteFileAbsolute(io_mod.getIo(), auth_path);
                    try std.Io.Dir.createDirAbsolute(io_mod.getIo(), auth_path, .default_dir);
                    var inside = try std.Io.Dir.openDirAbsolute(io_mod.getIo(), auth_path, .{});
                    defer inside.close(io_mod.getIo());
                    try inside.writeFile(io_mod.getIo(), .{ .sub_path = "keep", .data = "x" });
                }
                break :blk self.token_body;
            },
            else => return error.UnexpectedOAuthRequest,
        };
        const disposition: oauth_transport.Disposition = if (self.calls == 0)
            .accepted
        else
            self.token_disposition;
        self.calls += 1;
        return .{
            .disposition = disposition,
            .body = try alloc.dupe(u8, response_body),
        };
    }
};

const SavedLoginFixture = struct {
    alloc: std.mem.Allocator,
    tmp: std.testing.TmpDir,
    env: *CredentialTestEnv,
    home: []u8,
    auth_path: []u8,

    fn install(alloc: std.mem.Allocator, file_name: []const u8, login: anytype) !SavedLoginFixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "");
        errdefer alloc.free(home);
        try tmp.dir.createDirPath(io_mod.getIo(), ".fx");
        const auth_path = try std.Io.Dir.path.join(alloc, &.{ home, ".fx", file_name });
        errdefer alloc.free(auth_path);

        var body: std.Io.Writer.Allocating = .init(alloc);
        defer body.deinit();
        try text_utils.writeJsonCompact(login, &body.writer);
        var file = try std.Io.Dir.createFileAbsolute(io_mod.getIo(), auth_path, .{
            .truncate = true,
            .permissions = std.Io.File.Permissions.fromMode(0o600),
        });
        defer file.close(io_mod.getIo());
        try file.writeStreamingAll(io_mod.getIo(), body.written());

        const env = try CredentialTestEnv.install(alloc, &.{.{ "HOME", home }});
        return .{ .alloc = alloc, .tmp = tmp, .env = env, .home = home, .auth_path = auth_path };
    }

    fn readSaved(self: *const SavedLoginFixture) ![]u8 {
        var file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), self.auth_path, .{});
        defer file.close(io_mod.getIo());
        return io_mod.readFileToEnd(self.alloc, &file, 64 * 1024);
    }

    fn deinit(self: *SavedLoginFixture) void {
        self.env.deinit();
        self.alloc.free(self.auth_path);
        self.alloc.free(self.home);
        self.tmp.cleanup();
    }
};

const hour_ms: i64 = 60 * 60 * 1000;

fn fuzzLoginToken(smith: *std.testing.Smith, buf: []u8) []const u8 {
    const len: usize = smith.valueRangeAtMost(u8, 1, @intCast(buf.len));
    for (buf[0..len]) |*byte| byte.* = if (smith.value(bool)) 'a' else 'b';
    return buf[0..len];
}

const FuzzRejectedLogin = struct {
    saved_buf: [8]u8 = undefined,
    rejected_buf: [9]u8 = undefined,
    saved: []const u8 = "",
    rejected: []const u8 = "",
    expires_at_ms: i64 = 0,
    expired: bool = false,

    fn draw(self: *FuzzRejectedLogin, smith: *std.testing.Smith) void {
        self.saved = fuzzLoginToken(smith, &self.saved_buf);
        self.rejected = switch (smith.valueRangeAtMost(u8, 0, 3)) {
            0 => self.saved,
            1 => self.saved[0..smith.valueRangeAtMost(u8, 0, @intCast(self.saved.len - 1))],
            2 => blk: {
                @memcpy(self.rejected_buf[0..self.saved.len], self.saved);
                self.rejected_buf[self.saved.len] = if (smith.value(bool)) 'a' else 'b';
                break :blk self.rejected_buf[0 .. self.saved.len + 1];
            },
            else => fuzzLoginToken(smith, &self.rejected_buf),
        };
        self.expired = smith.value(bool);
        const offset_ms: i64 = if (self.expired)
            smith.valueRangeAtMost(i64, -hour_ms, 59 * 1000)
        else
            smith.valueRangeAtMost(i64, 61 * 1000, hour_ms);
        self.expires_at_ms = io_mod.milliTimestamp() + offset_ms;
    }

    fn rotates(self: *const FuzzRejectedLogin) bool {
        return self.expired or std.mem.eql(u8, self.saved, self.rejected);
    }
};

const Subscription = enum { codex, grok };

const rotated_codex_access = "header.eyJodHRwczovL2FwaS5vcGVuYWkuY29tL2F1dGgiOnsiY2hhdGdwdF9hY2NvdW50X2lkIjoiYWNjdF9maXh0dXJlIn19.rotated";
const rotated_grok_access = "grok-rotated";

const SubscriptionRefreshProbe = struct {
    which: Subscription,
    token_calls: usize = 0,

    fn provider(self: *SubscriptionRefreshProbe) oauth_transport.Provider {
        return .{ .context = self, .execute_fn = execute };
    }

    fn rotatedAccess(which: Subscription) []const u8 {
        return switch (which) {
            .codex => rotated_codex_access,
            .grok => rotated_grok_access,
        };
    }

    fn execute(raw: ?*anyopaque, alloc: std.mem.Allocator, request: oauth_transport.Request) !oauth_transport.Response {
        const self: *SubscriptionRefreshProbe = @ptrCast(@alignCast(raw.?));
        const body = switch (request.method) {
            .get => try alloc.dupe(u8, "{\"sub\":\"acct_fixture\"}"),
            .post_form, .post_json => blk: {
                self.token_calls += 1;
                break :blk try alloc.print(
                    "{{\"access_token\":\"{s}\",\"refresh_token\":\"rotated-refresh\",\"expires_in\":3600}}",
                    .{rotatedAccess(self.which)},
                );
            },
        };
        return .{ .disposition = .accepted, .body = body };
    }
};

const CancelDuringFxLoginRefresh = struct {
    cancel: *std.atomic.Value(bool),

    fn provider(self: *CancelDuringFxLoginRefresh) oauth_transport.Provider {
        return .{ .context = self, .execute_fn = execute };
    }

    fn execute(raw: ?*anyopaque, alloc: std.mem.Allocator, request: oauth_transport.Request) !oauth_transport.Response {
        const self: *CancelDuringFxLoginRefresh = @ptrCast(@alignCast(raw.?));
        if (request.method == .get) return .{
            .disposition = .accepted,
            .body = try alloc.dupe(u8, "{\"issuer\":\"https://vercel.com\",\"device_authorization_endpoint\":\"https://vercel.com/oauth/device\",\"token_endpoint\":\"https://vercel.com/oauth/token\"}"),
        };
        self.cancel.store(true, .seq_cst);
        if (request.cancel_flag) |flag| if (flag.load(.seq_cst)) return error.Cancelled;
        return .{
            .disposition = .accepted,
            .body = try alloc.dupe(u8, "{\"access_token\":\"renewed-access\",\"refresh_token\":\"renewed-refresh\",\"expires_in\":3600,\"scope\":\"openid offline_access\",\"token_type\":\"Bearer\"}"),
        };
    }
};

const CancelBeforeFxLoginSend = struct {
    cancel: *std.atomic.Value(bool),

    fn provider(self: *CancelBeforeFxLoginSend) oauth_transport.Provider {
        return .{ .context = self, .execute_fn = execute };
    }

    fn execute(raw: ?*anyopaque, alloc: std.mem.Allocator, request: oauth_transport.Request) !oauth_transport.Response {
        const self: *CancelBeforeFxLoginSend = @ptrCast(@alignCast(raw.?));
        if (request.method == .get) return .{
            .disposition = .accepted,
            .body = try alloc.dupe(u8, "{\"issuer\":\"https://vercel.com\",\"device_authorization_endpoint\":\"https://vercel.com/oauth/device\",\"token_endpoint\":\"https://vercel.com/oauth/token\"}"),
        };
        self.cancel.store(true, .seq_cst);
        const gate = request.send_gate orelse return error.TestUnexpectedResult;
        if (gate.cancelBeforeSend()) return error.Cancelled;
        return error.TestUnexpectedResult;
    }
};
