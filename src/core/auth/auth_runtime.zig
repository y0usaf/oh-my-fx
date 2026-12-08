const std = @import("std");
const experiments = @import("../config/experiments.zig");
const builtin = @import("builtin");
const api_key_validator = @import("api_key_validator.zig");
const auth_transition = @import("auth_transition.zig");
const credentials = @import("credentials.zig");
const chatgpt_oauth = @import("chatgpt_oauth.zig");
const gemini_api_key = @import("gemini_api_key.zig");
const google_oauth = @import("google_oauth.zig");
const grok_oauth = @import("grok_oauth.zig");
const host = @import("../hosts/host.zig");
const host_target = @import("../hosts/target.zig");
const login_flow = @import("login_flow.zig");
const sign_in_trace = @import("sign_in_trace.zig");
const team_readiness = @import("../team_readiness/team_readiness.zig");
const pending_revocation = @import("pending_revocation.zig");
const mcp_kept_sign_outs = @import("../mcp_host/kept_sign_outs.zig");
const oauth_session = @import("oauth_session.zig");
const model_provider = @import("../config/model_provider.zig");
const gateway_provider = @import("../gateway/gateway_provider.zig");
const model_catalog = @import("../gateway/model_catalog.zig");
const output_contracts = @import("../output/output_contracts.zig");
const provider_catalog = @import("provider_catalog.zig");
const provider_picker_catalog = @import("provider_picker_catalog.zig");
const oauth_transport = @import("oauth_transport.zig");
const secret = @import("secret.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const config_runtime = @import("../config/config_runtime.zig");
const fuzzy_match = @import("../shared/fuzzy_match.zig");
const io_mod = @import("../shared/io.zig");
const text_utils = @import("../shared/text_utils.zig");
const types = @import("../shared/types.zig");

const Allocator = std.mem.Allocator;

pub const SourceSet = std.EnumSet(credentials.Source);

pub const CredentialRefreshMode = enum {
    if_needed,
    force,
    reload,
    stored,
};

const credential_source_order = [_]credentials.Source{
    .vercel_oidc_token,
    .ai_gateway_api_key,
    .fx_login,
    .stored_key,
    .chatgpt_subscription,
    .grok_subscription,
    .google_subscription,
    .gemini_api_key,
};

fn isGatewayCredentialSource(source: credentials.Source) bool {
    return model_provider.authorizesCredential(.gateway, source);
}

const SourceProbeFn = *const fn (?*anyopaque, Allocator, credentials.Source) anyerror!bool;
const CredentialLoaderFn = *const fn (?*anyopaque, Allocator, credentials.Source) anyerror!?credentials.Credential;
const StoredKeyStoreFn = *const fn (?*anyopaque, Allocator, []const u8) anyerror!void;

pub const max_api_key_entry_bytes: usize = 8 * 1024;
const max_api_key_mask_glyphs = provider_picker_catalog.max_key_mask_glyphs;
const max_manual_code_mask_glyphs: usize = 32;
const max_team_query_bytes: usize = 256;

fn sourceLabelOrMissing(source: ?credentials.Source) []const u8 {
    return credentials.sourceLabel(source orelse return "missing");
}

pub const NoticeScreen = u64;
pub const main_notice_screen: NoticeScreen = 0;

pub const NoticeScreens = struct {
    pub const capacity = 16;

    items: [capacity]NoticeScreen = undefined,
    len: u8 = 0,

    pub fn only(screen: NoticeScreen) NoticeScreens {
        var screens: NoticeScreens = .{};
        screens.add(screen);
        return screens;
    }

    pub fn contains(self: *const NoticeScreens, screen: NoticeScreen) bool {
        return std.mem.findScalar(NoticeScreen, self.items[0..self.len], screen) != null;
    }

    pub fn add(self: *NoticeScreens, screen: NoticeScreen) void {
        if (self.contains(screen) or self.len == capacity) return;
        self.items[self.len] = screen;
        self.len += 1;
    }
};

pub const CredentialFailureReason = enum {
    temporary_unavailable,
    invalid_credential,
    invalid_storage,
    persistence_uncertain,
    authority_changed,
};

pub fn isGoogleSessionDamagedError(err: anyerror) bool {
    return err == error.GoogleSessionDamaged or
        err == error.InvalidGoogleSession or
        err == error.GoogleSessionTooLarge or
        err == error.GoogleSessionTooManyAccounts;
}

pub const CredentialFailure = struct {
    source: credentials.Source,
    reason: CredentialFailureReason,
    damaged_google_session: bool = false,

    pub fn retryable(self: CredentialFailure) bool {
        return self.reason == .temporary_unavailable;
    }

    pub fn requiresSignIn(self: CredentialFailure) bool {
        return self.reason == .invalid_credential or self.reason == .persistence_uncertain;
    }
};

pub fn classifyCredentialFailure(
    source: credentials.Source,
    err: anyerror,
) CredentialFailure {
    return .{
        .source = source,
        .damaged_google_session = source == .google_subscription and isGoogleSessionDamagedError(err),
        .reason = switch (err) {
            error.InvalidGrant,
            error.AccessDenied,
            error.ExpiredToken,
            error.InvalidClient,
            error.NoRefreshToken,
            error.CredentialRefreshRejected,
            error.CredentialRefreshUnavailable,
            error.GoogleSignInRequired,
            => .invalid_credential,
            error.InvalidAuthSession,
            error.InvalidOAuthKeychainSession,
            error.InvalidOAuthStorageState,
            error.KeychainItemNotFound,
            error.CredentialStorageUnavailable,
            error.DurablePathUnsafe,
            error.InsecureAuthFile,
            error.StoredKeyUnreadable,
            error.StoredKeyInsecure,
            error.InvalidChatGptAuthSession,
            error.InvalidGrokAuthSession,
            error.InvalidGoogleSession,
            error.GoogleSessionTooLarge,
            error.GoogleSessionTooManyAccounts,
            error.GoogleSessionDamaged,
            error.GoogleOAuthUnavailable,
            error.GoogleClientNotConfigured,
            error.KeychainReadFailed,
            error.PrivateStatePermissionsUnsupported,
            error.HomeNotSet,
            error.UserNotSet,
            => .invalid_storage,
            error.KeychainWriteFailed,
            error.OAuthSessionKeychainWriteMismatch,
            error.OAuthSessionCleanupUncertain,
            error.CredentialRefreshPersistenceUncertain,
            error.CredentialPersistenceFailed,
            error.DurableReplacePreRenameFailed,
            error.DurableReplacePostRenameFailed,
            => .persistence_uncertain,
            error.CredentialAuthorityChanged,
            error.SessionChanged,
            error.ChatGptAccountChanged,
            error.GrokAccountChanged,
            error.GoogleAccountChanged,
            => .authority_changed,
            else => .temporary_unavailable,
        },
    };
}

pub const FailureReason = enum {
    credential_refresh_failed,
    http_unauthorized,
};

pub const FailureSnapshot = struct {
    source: credentials.Source,
    reason: FailureReason,
    http_status: ?std.http.Status = null,

    pub fn fromHttp(status: std.http.Status, source: ?credentials.Source) ?FailureSnapshot {
        if (status != .unauthorized) return null;
        return .{
            .source = source orelse return null,
            .reason = .http_unauthorized,
            .http_status = status,
        };
    }

    pub fn renderText(self: FailureSnapshot, alloc: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();

        try out.writer.print("{s} {s}", .{
            credentials.sourceLabel(self.source),
            switch (self.reason) {
                .credential_refresh_failed => "credential refresh failed",
                .http_unauthorized => "authentication failed",
            },
        });
        if (self.http_status) |status| {
            try out.writer.print(" · HTTP {d}", .{@backingInt(status)});
        }
        return try out.toOwnedSlice();
    }

    pub fn renderJson(self: FailureSnapshot, alloc: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();

        try self.writeJson(&out.writer);
        return try out.toOwnedSlice();
    }

    pub fn writeJson(self: FailureSnapshot, writer: *std.Io.Writer) !void {
        try writer.writeAll("{\"source\":");
        try text_utils.writeJsonCompact(credentials.sourceLabel(self.source), writer);
        try writer.writeAll(",\"reason\":");
        try text_utils.writeJsonCompact(@tagName(self.reason), writer);
        if (self.http_status) |status| {
            try writer.print(",\"http_status\":{d}", .{@backingInt(status)});
        }
        try writer.writeByte('}');
    }
};

const request_path_verified_window_ms: u32 = 30_000;
const source_none: u8 = std.math.maxInt(u8);
var request_path_verified_ms = std.atomic.Value(u32).init(0);
var request_path_verified_source = std.atomic.Value(u8).init(source_none);

fn stampNowMs() u32 {
    return @truncate(@as(u64, @bitCast(io_mod.milliTimestamp())));
}

fn noteRequestPathCredentialVerified(source: credentials.Source) void {
    request_path_verified_source.store(@backingInt(source), .seq_cst);
    request_path_verified_ms.store(stampNowMs(), .seq_cst);
}

pub fn requestPathCredentialVerifiedRecently(source: credentials.Source) bool {
    const verified_ms = request_path_verified_ms.load(.seq_cst);
    if (verified_ms == 0) return false;
    if (request_path_verified_source.load(.seq_cst) != @backingInt(source)) return false;
    return stampNowMs() -% verified_ms < request_path_verified_window_ms;
}

pub fn refreshCredentialForAccount(
    transport: oauth_transport.Provider,
    alloc: Allocator,
    source: credentials.Source,
    mode: CredentialRefreshMode,
    expected_account_id: ?[]const u8,
    rejected_token: ?[]const u8,
) !?credentials.Credential {
    if (!credentials.sourceRefreshable(source)) return null;

    if (mode != .stored and source == .google_subscription) {
        if (expected_account_id) |expected| {
            if (try credentials.loadStoredSource(alloc, source)) |stored_val| {
                var stored = stored_val;
                defer stored.deinit(alloc);
                const actual = stored.accountId() orelse {
                    debug_trace.logf("auth", "credential refresh rejected stage=account_missing source={t}", .{source});
                    return error.GoogleAccountChanged;
                };
                if (!std.mem.eql(u8, expected, actual)) {
                    debug_trace.logf("auth", "credential refresh rejected stage=account_changed source={t}", .{source});
                    return error.GoogleAccountChanged;
                }
            }
        }
    }

    var credential = (loadCredentialForRefresh(alloc, transport, source, mode, rejected_token) catch |err| {
        if (err == error.Cancelled) return error.Cancelled;
        debug_trace.logf(
            "auth",
            "credential refresh provider failed source={t} mode={t} err={s}",
            .{ source, mode, @errorName(err) },
        );
        return err;
    }) orelse return null;
    errdefer credential.deinit(alloc);
    if (mode == .stored) if (rejected_token) |rejected| if (std.mem.eql(u8, credential.token, rejected)) {
        credential.deinit(alloc);
        return null;
    };
    if (expected_account_id) |expected| {
        const actual = credential.accountId() orelse {
            debug_trace.logf("auth", "credential refresh rejected stage=account_missing source={t}", .{source});
            return if (source == .google_subscription) error.GoogleAccountChanged else error.ChatGptAccountChanged;
        };
        if (!std.mem.eql(u8, expected, actual)) {
            debug_trace.logf("auth", "credential refresh rejected stage=account_changed source={t}", .{source});
            return if (source == .google_subscription) error.GoogleAccountChanged else error.ChatGptAccountChanged;
        }
    }
    if (mode != .stored) noteRequestPathCredentialVerified(source);
    return credential;
}

pub const SharedSignIn = struct {
    source: credentials.Source,
    account_id: ?[]const u8 = null,
    team: ?[]const u8 = null,

    pub fn forSource(source: ?credentials.Source, account_id: ?[]const u8, team: ?[]const u8) ?SharedSignIn {
        const active = source orelse return null;
        if (!credentials.sourceRefreshable(active)) return null;
        return .{ .source = active, .account_id = account_id, .team = team };
    }

    fn accepts(self: SharedSignIn, stored: credentials.Credential) bool {
        return stored.source == self.source and
            optionalBytesEqual(stored.accountId(), self.account_id) and
            optionalBytesEqual(stored.gatewayTeam(), self.team);
    }
};

fn optionalBytesEqual(left: ?[]const u8, right: ?[]const u8) bool {
    const left_bytes = left orelse return right == null;
    const right_bytes = right orelse return false;
    return std.mem.eql(u8, left_bytes, right_bytes);
}

pub fn readStoredCredential(alloc: Allocator, sign_in: SharedSignIn) Allocator.Error!?credentials.Credential {
    var stored = (credentials.loadStoredSource(alloc, sign_in.source) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        debug_trace.logf("auth", "stored credential read failed source={t} err={s}", .{ sign_in.source, @errorName(err) });
        return null;
    }) orelse return null;
    if (!sign_in.accepts(stored)) {
        debug_trace.logf("auth", "stored credential skipped source={t} reason=other_authority", .{sign_in.source});
        stored.deinit(alloc);
        return null;
    }
    return stored;
}

pub fn storedReplacement(alloc: Allocator, sign_in: SharedSignIn, rejected: []const u8) Allocator.Error!?credentials.Credential {
    var stored = (try readStoredCredential(alloc, sign_in)) orelse return null;
    if (std.mem.eql(u8, stored.token, rejected)) {
        stored.deinit(alloc);
        return null;
    }
    debug_trace.logf("auth", "stored credential replaces a rejected one source={t}", .{sign_in.source});
    return stored;
}

fn loadCredentialForRefresh(
    alloc: Allocator,
    transport: oauth_transport.Provider,
    source: credentials.Source,
    mode: CredentialRefreshMode,
    rejected_token: ?[]const u8,
) !?credentials.Credential {
    return switch (source) {
        .fx_login => switch (mode) {
            .if_needed, .reload => credentials.loadFxLoginCredential(alloc, transport),
            .force => credentials.refreshFxLoginCredential(alloc, transport, rejected_token),
            .stored => credentials.loadStoredSource(alloc, source),
        },
        .chatgpt_subscription => switch (mode) {
            .if_needed, .reload => credentials.loadSource(alloc, transport, host.unavailable_secret_store, source),
            .force => credentials.refreshChatGptCredential(alloc, transport, rejected_token),
            .stored => credentials.loadStoredSource(alloc, source),
        },
        .grok_subscription => switch (mode) {
            .if_needed, .reload => credentials.loadSource(alloc, transport, host.unavailable_secret_store, source),
            .force => credentials.refreshGrokCredential(alloc, transport, rejected_token),
            .stored => credentials.loadStoredSource(alloc, source),
        },
        .google_subscription => switch (mode) {
            .if_needed, .reload => credentials.loadSource(alloc, transport, host.unavailable_secret_store, source),
            .force => credentials.refreshGoogleCredential(alloc, transport, rejected_token),
            .stored => credentials.loadStoredSource(alloc, source),
        },
        else => null,
    };
}

pub const CredentialPreparationError = Allocator.Error || error{
    CredentialStorageUnavailable,
    CredentialTemporarilyUnavailable,
    CredentialRefreshPersistenceUncertain,
    CredentialAuthorityChanged,
    GoogleSignInRequired,
    GoogleSessionDamaged,
    Cancelled,
    ConfiguredProviderChanged,
    ConfiguredProviderRemoved,
};

pub fn prepareCredential(
    alloc: Allocator,
    transport: oauth_transport.Provider,
    secret_store: host.SecretStore,
    provider: model_provider.ProviderId,
    preferred: ?credentials.Source,
) CredentialPreparationError!?credentials.Credential {
    var resolution = credentials.resolveForProvider(
        alloc,
        transport,
        secret_store,
        .refresh_if_needed,
        provider,
        preferred,
    ) catch |err| failure: {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        if (err == error.Cancelled) return error.Cancelled;
        if (err == error.ConfiguredProviderChanged or err == error.ConfiguredProviderRemoved) {
            debug_trace.logf("auth", "credential preparation stopped provider={t} err={s}: the session's connection changed or was removed in settings", .{ provider, @errorName(err) });
            return if (err == error.ConfiguredProviderChanged) error.ConfiguredProviderChanged else error.ConfiguredProviderRemoved;
        }
        debug_trace.logf(
            "auth",
            "credential preparation failed provider={t} source={s} err={s}",
            .{
                provider,
                if (requestedSource(provider, preferred)) |source| @tagName(source) else "automatic",
                @errorName(err),
            },
        );
        break :failure credentials.Resolution{ .failure = .{
            .source = requestedSource(provider, preferred) orelse .fx_login,
            .err = err,
        } };
    };
    return prepareResolvedCredential(
        alloc,
        provider,
        io_mod.milliTimestamp(),
        &resolution,
    );
}

pub fn prepareReadCredential(
    alloc: Allocator,
    provider: model_provider.ProviderId,
    resolution: *credentials.Resolution,
) CredentialPreparationError!?credentials.Credential {
    return prepareResolvedCredential(alloc, provider, io_mod.milliTimestamp(), resolution);
}

fn prepareResolvedCredential(
    alloc: Allocator,
    provider: model_provider.ProviderId,
    now_ms: i64,
    resolution: *credentials.Resolution,
) CredentialPreparationError!?credentials.Credential {
    var credential = resolution.credential orelse {
        if (resolution.failure) |failure| {
            if (failure.err == error.Cancelled) return error.Cancelled;
            if (failure.err == error.GoogleSignInRequired) return error.GoogleSignInRequired;
            if (failure.source == .google_subscription and isGoogleSessionDamagedError(failure.err)) {
                return error.GoogleSessionDamaged;
            }
            if (preparationError(classifyCredentialFailure(failure.source, failure.err))) |err| return err;
            return null;
        }
        if (resolution.fx_login_status == .unavailable or resolution.stored_key_status == .unavailable) {
            return error.CredentialStorageUnavailable;
        }
        return null;
    };
    resolution.credential = null;

    const blocked = (credential.token.len == 0 and !(provider == .configured and credential.source == .configured)) or
        !model_provider.authorizesCredential(provider, credential.source) or
        credential.needsRefreshAt(now_ms) or
        (credential.source == .fx_login and
            (credential.gatewayTeam() == null or
                !types.validGatewayTeam(credential.gatewayTeam().?))) or
        ((provider == .codex or provider == .grok or credential.source == .google_subscription) and
            (credential.accountId() == null or
                !types.validCredentialAccountId(credential.accountId().?)));

    if (blocked) {
        credential.deinit(alloc);
        return null;
    }
    if (credentials.sourceRefreshable(credential.source)) {
        noteRequestPathCredentialVerified(credential.source);
    }
    return credential;
}

pub fn requestedSource(
    provider: model_provider.ProviderId,
    preferred: ?credentials.Source,
) ?credentials.Source {
    if (provider == .google) {
        if (model_provider.authorizesCredential(.google, preferred) and preferred != .host_managed) {
            return preferred;
        }
        return provider_catalog.find(provider).login_source;
    }
    if (provider != .gateway) return provider_catalog.find(provider).login_source;
    return if (model_provider.authorizesCredential(provider, preferred)) preferred else null;
}

pub fn preparationError(failure: CredentialFailure) ?CredentialPreparationError {
    return switch (failure.reason) {
        .invalid_credential => null,
        .invalid_storage => error.CredentialStorageUnavailable,
        .temporary_unavailable => error.CredentialTemporarilyUnavailable,
        .persistence_uncertain => error.CredentialRefreshPersistenceUncertain,
        .authority_changed => error.CredentialAuthorityChanged,
    };
}

pub fn preparationFailureNotice(err: anyerror) ?[]const u8 {
    return switch (err) {
        error.CredentialStorageUnavailable => "Saved credential storage is unavailable. Check the saved credential, then retry.",
        error.CredentialTemporarilyUnavailable => "Credential refresh is temporarily unavailable. Retry shortly.",
        error.CredentialRefreshPersistenceUncertain => "Credential could not be saved. Check authentication storage before signing in again.",
        error.CredentialAuthorityChanged => "The credential account or team changed. Review authentication before retrying.",
        error.GoogleSignInRequired => credentials.google_sign_in_required_message,
        error.GoogleSessionDamaged,
        error.InvalidGoogleSession,
        error.GoogleSessionTooLarge,
        error.GoogleSessionTooManyAccounts,
        => credentials.google_session_damaged_message,
        error.ConfiguredProviderChanged, error.ConfiguredProviderRemoved => config_runtime.sessionConnectionNotice(err),
        else => null,
    };
}

pub fn preparationFailureText(alloc: Allocator, provider: model_provider.ProviderId, err: anyerror) ![]u8 {
    if (err == error.GoogleSignInRequired) return alloc.dupe(u8, credentials.google_sign_in_required_message);
    if (isGoogleSessionDamagedError(err)) return alloc.dupe(u8, credentials.google_session_damaged_message);
    const label = provider_catalog.label(provider);
    if (err == error.ConfiguredProviderChanged or err == error.ConfiguredProviderRemoved) return alloc.print("{s}: {s}", .{ label, preparationFailureNotice(err).? });
    const failure = classifyCredentialFailure(provider_catalog.find(provider).login_source, err);
    const normalized = preparationError(failure) orelse return alloc.print("{s} requires a new sign-in.", .{label});
    return alloc.print("{s}: {s}", .{ label, preparationFailureNotice(normalized).? });
}

pub const ApiKeyTarget = enum {
    gateway,
    google,
};

pub const AcquisitionAction = enum {
    connections,
    login,
    chatgpt_login,
    grok_login,
    google_login,
    gemini_api_key,
    setup,
    change_team,
    switch_credential,
    switch_provider,
    automatic,
};

pub const PickerStage = enum {
    root,
    connections,
    provider,
    sign_in,
    api_key,
    change_team,
    switch_credential,
};

pub const ApiKeySaveStart = enum {
    started,
    empty,
    busy,
};

pub const ApiKeySaveResult = union(enum) {
    empty,
    saved: bool,
    gateway_refused,
    gateway_unavailable,
    store_failed,
    reload_failed,
    gemini_saved: bool,
    gemini_store_failed,
    gemini_reload_failed,
};

pub const ApiKeySaveOutcome = union(enum) {
    gateway_refused,
    gateway_unavailable,
    store_failed,
    reload_failed,
    loaded: credentials.Credential,
    gemini_store_failed,
    gemini_reload_failed,
    gemini_loaded: credentials.Credential,

    pub fn deinit(self: *ApiKeySaveOutcome, alloc: Allocator) void {
        switch (self.*) {
            .loaded, .gemini_loaded => |*credential| credential.deinit(alloc),
            else => {},
        }
        self.* = .reload_failed;
    }
};

const ApiKeySaveDeps = struct {
    ctx: ?*anyopaque = null,
    target: ApiKeyTarget = .gateway,
    validator: api_key_validator.Provider = api_key_validator.unavailable_provider,
    store: StoredKeyStoreFn = storeUnavailableSecret,
    store_gemini: StoredKeyStoreFn = storeGeminiSecret,
    loader: CredentialLoaderFn = loadCredentialSource,
};

fn performApiKeySave(alloc: Allocator, key: []const u8, deps: ApiKeySaveDeps) ApiKeySaveOutcome {
    switch (deps.target) {
        .gateway => {
            switch (deps.validator.validate(alloc, key)) {
                .accepted => {},
                .refused => return .gateway_refused,
                .unavailable => return .gateway_unavailable,
            }
            deps.store(deps.ctx, alloc, key) catch |err| {
                debug_trace.logf("auth", "api key save failed step=store err={s}", .{@errorName(err)});
                return .store_failed;
            };
            const loaded = deps.loader(deps.ctx, alloc, .stored_key) catch |err| {
                debug_trace.logf("auth", "api key save failed step=reload err={s}", .{@errorName(err)});
                return .reload_failed;
            };
            const credential = loaded orelse return .reload_failed;
            if (credential.source != .stored_key) {
                var wrong = credential;
                wrong.deinit(alloc);
                return .reload_failed;
            }
            return .{ .loaded = credential };
        },
        .google => {
            deps.store_gemini(deps.ctx, alloc, key) catch |err| {
                debug_trace.logf("auth", "gemini api key save failed step=store err={s}", .{@errorName(err)});
                return .gemini_store_failed;
            };
            const loaded = deps.loader(deps.ctx, alloc, .gemini_api_key) catch |err| {
                debug_trace.logf("auth", "gemini api key save failed step=reload err={s}", .{@errorName(err)});
                return .gemini_reload_failed;
            };
            const credential = loaded orelse return .gemini_reload_failed;
            if (credential.source != .gemini_api_key) {
                var wrong = credential;
                wrong.deinit(alloc);
                return .gemini_reload_failed;
            }
            return .{ .gemini_loaded = credential };
        },
    }
}

const ApiKeySaveRuntime = struct {
    const Self = @This();

    mutex: std.Io.Mutex = .init,
    thread: ?std.Thread = null,
    running: bool = false,
    key: std.ArrayList(u8) = .empty,
    outcome: ?ApiKeySaveOutcome = null,
    deps: ApiKeySaveDeps = .{},

    fn start(self: *Self, alloc: Allocator, key: std.ArrayList(u8), deps: ApiKeySaveDeps) bool {
        self.mutex.lockUncancelable(io_mod.getIo());
        if (self.running or self.thread != null) {
            self.mutex.unlock(io_mod.getIo());
            var rejected = key;
            secret.zeroAndFree(alloc, rejected.allocatedSlice());
            return false;
        }
        self.running = true;
        self.key = key;
        self.deps = deps;
        self.mutex.unlock(io_mod.getIo());

        self.thread = std.Thread.spawn(.{}, workerMain, .{ self, alloc }) catch {
            self.mutex.lockUncancelable(io_mod.getIo());
            self.running = false;
            var abandoned = self.key;
            self.key = .empty;
            self.mutex.unlock(io_mod.getIo());
            secret.zeroAndFree(alloc, abandoned.allocatedSlice());
            debug_trace.logf("auth", "api key save worker failed to spawn", .{});
            return false;
        };
        return true;
    }

    fn workerMain(self: *Self, alloc: Allocator) void {
        const result = performApiKeySave(alloc, self.key.items, self.deps);

        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        var spent = self.key;
        self.key = .empty;
        secret.zeroAndFree(alloc, spent.allocatedSlice());
        self.outcome = result;
        self.running = false;
    }

    fn take(self: *Self, alloc: Allocator) ?ApiKeySaveOutcome {
        self.mutex.lockUncancelable(io_mod.getIo());
        if (self.running) {
            self.mutex.unlock(io_mod.getIo());
            return null;
        }
        const thread = self.thread;
        self.thread = null;
        const outcome = self.outcome;
        self.outcome = null;
        self.mutex.unlock(io_mod.getIo());

        if (thread) |handle| handle.join();
        _ = alloc;
        return outcome;
    }

    fn isSaving(self: *const Self) bool {
        const mutable = @constCast(self);
        mutable.mutex.lockUncancelable(io_mod.getIo());
        defer mutable.mutex.unlock(io_mod.getIo());
        return self.running;
    }

    fn deinit(self: *Self, alloc: Allocator) void {
        const thread = self.thread;
        self.thread = null;
        if (thread) |handle| handle.join();
        if (self.outcome) |*outcome| outcome.deinit(alloc);
        self.outcome = null;
        var spent = self.key;
        self.key = .empty;
        secret.zeroAndFree(alloc, spent.allocatedSlice());
        self.running = false;
    }
};

pub const InventoryRefreshDestination = enum {
    auth_picker,
    provider_picker_login,
    provider_picker_command,
};

pub const InventoryRefreshAction = struct {
    provider: model_provider.ProviderId,
    destination: InventoryRefreshDestination = .auth_picker,
};

pub const InventoryRefreshStart = enum {
    started,
    busy,
    failed,
};

pub const InventoryRefreshResult = union(enum) {
    ready: InventoryRefreshAction,
    failed: InventoryRefreshAction,
};

const InventoryRefreshDeps = struct {
    ctx: ?*anyopaque,
    probe: SourceProbeFn,
};

const SourceInventory = struct {
    available: SourceSet = .empty,
    unavailable: SourceSet = .empty,
    google_email_buf: [256]u8 = undefined,
    google_email_len: usize = 0,

    fn detect(alloc: Allocator, ctx: ?*anyopaque, probe: SourceProbeFn) !SourceInventory {
        var inventory: SourceInventory = .{};
        for (credential_source_order) |source| {
            const present = probe(ctx, alloc, source) catch |err| switch (err) {
                error.CredentialStorageUnavailable => {
                    debug_trace.logf("auth", "inventory source unavailable source={t}", .{source});
                    inventory.unavailable.insert(source);
                    continue;
                },
                else => return err,
            };
            if (present) inventory.available.insert(source);
        }
        if (probe == probeCredentialSource and inventory.available.contains(.google_subscription)) {
            if (google_oauth.activeEmailInto(alloc, &inventory.google_email_buf)) |email| {
                inventory.google_email_len = email.len;
            }
        }
        return inventory;
    }

    fn googleEmail(self: *const SourceInventory) []const u8 {
        return self.google_email_buf[0..self.google_email_len];
    }
};

pub const PromptCredentialRefreshStart = enum {
    not_needed,
    started,
    pending,
    failed,
};

pub const PromptCredentialRefreshPoll = union(enum) {
    idle,
    pending,
    ready: credentials.Credential,
    failed: struct {
        source: credentials.Source,
        err: anyerror,
    },

    pub fn deinit(self: *PromptCredentialRefreshPoll) void {
        switch (self.*) {
            .ready => |*credential| credential.deinit(std.heap.c_allocator),
            .idle, .pending, .failed => {},
        }
        self.* = .idle;
    }
};

const PromptCredentialRefreshTask = struct {
    transport: oauth_transport.Provider,
    source: credentials.Source,
    expected_account_id: ?[]u8,
    thread: ?std.Thread = null,
    done: std.atomic.Value(bool) = .init(false),
    credential: ?credentials.Credential = null,
    failure: ?anyerror = null,

    fn start(
        transport: oauth_transport.Provider,
        source: credentials.Source,
        expected_account_id: ?[]const u8,
    ) !*PromptCredentialRefreshTask {
        const alloc = std.heap.c_allocator;
        const task = try alloc.create(PromptCredentialRefreshTask);
        errdefer alloc.destroy(task);
        const owned_account_id = if (expected_account_id) |account_id|
            try alloc.dupe(u8, account_id)
        else
            null;
        errdefer if (owned_account_id) |account_id| alloc.free(account_id);
        task.* = .{
            .transport = transport,
            .source = source,
            .expected_account_id = owned_account_id,
        };
        task.thread = try std.Thread.spawn(.{}, workerMain, .{task});
        return task;
    }

    fn workerMain(self: *PromptCredentialRefreshTask) void {
        self.credential = refreshCredentialForAccount(
            self.transport,
            std.heap.c_allocator,
            self.source,
            .if_needed,
            self.expected_account_id,
            null,
        ) catch |err| blk: {
            self.failure = err;
            break :blk null;
        };
        if (self.credential == null and self.failure == null) self.failure = error.CredentialRefreshUnavailable;
        self.done.store(true, .release);
    }

    fn poll(self: *const PromptCredentialRefreshTask) bool {
        return self.done.load(.acquire);
    }

    fn takeResult(self: *PromptCredentialRefreshTask) PromptCredentialRefreshPoll {
        if (self.thread) |thread| thread.join();
        self.thread = null;
        const result: PromptCredentialRefreshPoll = if (self.credential) |credential|
            .{ .ready = credential }
        else
            .{ .failed = .{
                .source = self.source,
                .err = self.failure orelse error.CredentialRefreshUnavailable,
            } };
        self.credential = null;
        self.destroy();
        return result;
    }

    fn deinit(self: *PromptCredentialRefreshTask) void {
        if (self.thread) |thread| thread.join();
        self.thread = null;
        if (self.credential) |*credential| credential.deinit(std.heap.c_allocator);
        self.credential = null;
        self.destroy();
    }

    fn leaveForExit(self: *PromptCredentialRefreshTask) void {
        if (self.poll()) return self.deinit();
        debug_trace.logf("auth", "prompt credential refresh left running reason=process_exit source={t}", .{self.source});
        if (self.thread) |thread| thread.detach();
        self.thread = null;
    }

    fn destroy(self: *PromptCredentialRefreshTask) void {
        const alloc = std.heap.c_allocator;
        if (self.expected_account_id) |account_id| alloc.free(account_id);
        self.expected_account_id = null;
        alloc.destroy(self);
    }
};

pub const RemoteRevocation = union(enum) {
    fx_login: oauth_session.Session,
    grok: []u8,
    codex: []u8,
    google: []u8,

    pub fn source(self: RemoteRevocation) credentials.Source {
        return switch (self) {
            .fx_login => .fx_login,
            .grok => .grok_subscription,
            .codex => .chatgpt_subscription,
            .google => .google_subscription,
        };
    }

    fn keptSource(self: RemoteRevocation) pending_revocation.Source {
        return switch (self) {
            .fx_login => .fx_login,
            .grok => .grok,
            .codex => .codex,
            .google => .google,
        };
    }

    fn ofDiscardedSignIn(sign_in_source: credentials.Source, discarded: login_flow.DiscardedSignIn) std.mem.Allocator.Error!?RemoteRevocation {
        const alloc = std.heap.c_allocator;
        const refresh = discarded.refresh_token orelse return null;
        const refresh_copy = try alloc.dupe(u8, refresh);
        errdefer secret.zeroAndFree(alloc, refresh_copy);
        return switch (sign_in_source) {
            .fx_login => fx_login: {
                const access = try alloc.dupe(u8, discarded.access_token);
                errdefer secret.zeroAndFree(alloc, access);
                const issuer = try alloc.dupe(u8, discarded.issuer);
                errdefer alloc.free(issuer);
                const client_id = try alloc.dupe(u8, discarded.client_id);
                errdefer alloc.free(client_id);
                const scope = try alloc.dupe(u8, "");
                errdefer alloc.free(scope);
                break :fx_login .{ .fx_login = .{
                    .issuer = issuer,
                    .client_id = client_id,
                    .access_token = access,
                    .refresh_token = refresh_copy,
                    .expires_at_ms = 0,
                    .scope = scope,
                    .token_type = try alloc.dupe(u8, ""),
                } };
            },
            .chatgpt_subscription => .{ .codex = refresh_copy },
            .grok_subscription => .{ .grok = refresh_copy },
            .google_subscription => .{ .google = refresh_copy },
            else => null_source: {
                secret.zeroAndFree(alloc, refresh_copy);
                break :null_source null;
            },
        };
    }

    fn keptTokens(self: RemoteRevocation) pending_revocation.Tokens {
        return switch (self) {
            .fx_login => |session| .{
                .refresh_token = session.refresh_token,
                .access_token = session.access_token,
                .issuer = session.issuer,
                .client_id = session.client_id,
            },
            .grok, .codex, .google => |token| .{ .refresh_token = token },
        };
    }

    fn refreshToken(self: RemoteRevocation) []const u8 {
        return switch (self) {
            .fx_login => |session| session.refresh_token,
            .grok, .codex, .google => |token| token,
        };
    }

    pub fn deinit(self: *RemoteRevocation) void {
        const alloc = std.heap.c_allocator;
        switch (self.*) {
            .fx_login => |*session| session.deinit(alloc),
            .grok, .codex, .google => |token| secret.zeroAndFree(alloc, token),
        }
        self.* = undefined;
    }

    pub fn abandon(self: *RemoteRevocation, kept: ?pending_revocation.Lease) void {
        if (kept) |lease| pending_revocation.release(std.heap.c_allocator, self.keptSource(), self.refreshToken(), lease);
        self.deinit();
    }
};

pub const RemoteRevocationOutcome = struct {
    source: credentials.Source,
    failed: bool,
    retry_kept: bool,
    quiet: bool = false,
};

const remote_revocation_shutdown_grace_ms: i64 = 2_000;

const RemoteRevocationTask = struct {
    transport: oauth_transport.Provider,
    target: RemoteRevocation,
    future: std.Io.Future(void) = undefined,
    done: std.Io.Event = .unset,
    cancel: std.atomic.Value(bool) = .init(false),
    failed: bool = false,
    kept: ?pending_revocation.Lease,
    forgotten: bool = false,
    quiet: bool = false,

    fn start(transport: oauth_transport.Provider, target: RemoteRevocation, kept: ?pending_revocation.Lease, quiet: bool) !*RemoteRevocationTask {
        const alloc = std.heap.c_allocator;
        const task = try alloc.create(RemoteRevocationTask);
        errdefer alloc.destroy(task);
        task.* = .{ .transport = transport, .target = target, .kept = kept, .quiet = quiet };
        task.future = try io_mod.getIo().concurrent(workerMain, .{task});
        return task;
    }

    fn workerMain(self: *RemoteRevocationTask) void {
        const alloc = std.heap.c_allocator;
        var transport: oauth_transport.Cancellable = .{ .inner = self.transport, .cancel_flag = &self.cancel };
        const revoked: anyerror!void = switch (self.target) {
            .fx_login => |session| login_flow.revokeLoggedOutSession(alloc, transport.provider(), session),
            .grok => |token| grok_oauth.revokeToken(alloc, transport.provider(), token),
            .codex => |token| chatgpt_oauth.revokeToken(alloc, transport.provider(), token),
            .google => |token| google_oauth.revokeToken(alloc, transport.provider(), token),
        };
        revoked catch |err| {
            debug_trace.logf("auth", "remote revocation failed source={t} err={s} kept={}", .{ self.target.source(), @errorName(err), self.kept != null });
            self.failed = true;
            if (self.kept) |lease| self.keepFailed(alloc, err, lease);
        };
        if (!self.failed and self.kept != null) pending_revocation.forget(alloc, self.target.keptSource(), self.target.refreshToken());
        self.done.set(io_mod.getIo());
    }

    fn keepFailed(self: *RemoteRevocationTask, alloc: Allocator, err: anyerror, lease: pending_revocation.Lease) void {
        if (!pending_revocation.retryable(err)) {
            pending_revocation.forget(alloc, self.target.keptSource(), self.target.refreshToken());
            self.forgotten = true;
            return;
        }
        if (self.cancel.load(.acquire)) return;
        pending_revocation.release(alloc, self.target.keptSource(), self.target.refreshToken(), lease);
    }

    fn finish(self: *RemoteRevocationTask) RemoteRevocationOutcome {
        self.future.await(io_mod.getIo());
        const outcome: RemoteRevocationOutcome = .{
            .source = self.target.source(),
            .failed = self.failed,
            .retry_kept = self.failed and self.kept != null and !self.forgotten,
            .quiet = self.quiet,
        };
        self.target.deinit();
        std.heap.c_allocator.destroy(self);
        return outcome;
    }
};

const KeptSignOutRetryTask = struct {
    transport: oauth_transport.Provider,
    future: std.Io.Future(void) = undefined,
    cancel: std.atomic.Value(bool) = .init(false),
    dropped: std.atomic.Value(u32) = .init(0),
    outcomes: [sources.len]pending_revocation.RetryOutcome = @splat(.{}),

    const sources = [_]pending_revocation.Source{ .codex, .grok, .google, .fx_login, .mcp };

    fn start(transport: oauth_transport.Provider) !*KeptSignOutRetryTask {
        const alloc = std.heap.c_allocator;
        const task = try alloc.create(KeptSignOutRetryTask);
        errdefer alloc.destroy(task);
        task.* = .{ .transport = transport };
        task.future = try io_mod.getIo().concurrent(workerMain, .{task});
        return task;
    }

    fn workerMain(self: *KeptSignOutRetryTask) void {
        const alloc = std.heap.c_allocator;
        var transport: oauth_transport.Cancellable = .{ .inner = self.transport, .cancel_flag = &self.cancel };
        for (sources, &self.outcomes) |source, *outcome| {
            if (self.cancel.load(.seq_cst)) break;
            outcome.* = retrySource(alloc, source, transport.provider());
        }
        var revoked: usize = 0;
        var failed = false;
        var dropped: u32 = 0;
        for (self.outcomes) |outcome| {
            revoked += outcome.revoked;
            failed = failed or outcome.failed;
            dropped +|= outcome.dropped;
        }
        self.dropped.store(dropped, .release);
        if (revoked == 0 and !failed and dropped == 0) return;
        debug_trace.logf("auth", "kept sign-outs retried at start codex={d} grok={d} google={d} fx_login={d} mcp={d} failed={} dropped={d}", .{
            self.outcomes[0].revoked,
            self.outcomes[1].revoked,
            self.outcomes[2].revoked,
            self.outcomes[3].revoked,
            self.outcomes[4].revoked,
            failed,
            dropped,
        });
    }

    fn retrySource(alloc: Allocator, source: pending_revocation.Source, transport: oauth_transport.Provider) pending_revocation.RetryOutcome {
        return switch (source) {
            .codex => chatgpt_oauth.retryKeptSignOuts(alloc, transport, null),
            .grok => grok_oauth.retryKeptSignOuts(alloc, transport, null),
            .google => google_oauth.retryKeptSignOuts(alloc, transport, null),
            .fx_login => login_flow.retryKeptSignOuts(alloc, transport, null),
            .mcp => if (io_mod.homeDir()) |home| mcp_kept_sign_outs.retry(alloc, home, transport, null) else .{},
        };
    }

    fn takeDropped(self: *KeptSignOutRetryTask) u32 {
        return self.dropped.swap(0, .acq_rel);
    }

    fn stop(self: *KeptSignOutRetryTask) void {
        self.cancel.store(true, .seq_cst);
        self.future.await(io_mod.getIo());
        if (self.takeDropped() != 0) {
            const alloc = std.heap.c_allocator;
            for (sources, self.outcomes) |source, outcome| {
                if (outcome.dropped == 0) continue;
                switch (source) {
                    .mcp => if (io_mod.homeDir()) |home| mcp_kept_sign_outs.restoreDropped(alloc, home, outcome.dropped),
                    else => pending_revocation.restoreDropped(alloc, source, outcome.dropped),
                }
            }
        }
        std.heap.c_allocator.destroy(self);
    }
};

pub const StartupCredentialRequest = struct {
    provider: model_provider.ProviderId,
    preferred: ?credentials.Source,
};

pub const StartupCredentialOutcome = union(enum) {
    resolved: credentials.Resolution,
    failed: anyerror,

    pub fn deinit(self: *StartupCredentialOutcome) void {
        switch (self.*) {
            .resolved => |*resolution| if (resolution.credential) |*credential| {
                credential.deinit(std.heap.c_allocator);
                resolution.credential = null;
            },
            .failed => {},
        }
    }
};

const StartupCredentialTask = struct {
    secret_store: host.SecretStore,
    request: StartupCredentialRequest,
    thread: ?std.Thread = null,
    done: std.atomic.Value(bool) = .init(false),
    outcome: StartupCredentialOutcome = .{ .resolved = .{} },

    fn start(secret_store: host.SecretStore, request: StartupCredentialRequest) !*StartupCredentialTask {
        const alloc = std.heap.c_allocator;
        const task = try alloc.create(StartupCredentialTask);
        errdefer alloc.destroy(task);
        task.* = .{ .secret_store = secret_store, .request = request };
        task.thread = try std.Thread.spawn(.{}, workerMain, .{task});
        return task;
    }

    fn workerMain(self: *StartupCredentialTask) void {
        defer self.done.store(true, .release);
        const resolution = credentials.resolveForProvider(
            std.heap.c_allocator,
            oauth_transport.unavailable_provider,
            self.secret_store,
            .stored,
            self.request.provider,
            self.request.preferred,
        ) catch |err| {
            self.outcome = .{ .failed = err };
            return;
        };
        self.outcome = .{ .resolved = resolution };
    }

    fn takeOutcome(self: *StartupCredentialTask) StartupCredentialOutcome {
        if (self.thread) |thread| thread.join();
        self.thread = null;
        const outcome = self.outcome;
        self.outcome = .{ .resolved = .{} };
        std.heap.c_allocator.destroy(self);
        return outcome;
    }

    fn deinit(self: *StartupCredentialTask) void {
        var outcome = self.takeOutcome();
        outcome.deinit();
    }
};

pub const ProviderPreparationIntent = union(enum) {
    provider: struct {
        target: model_provider.ProviderId,
        allow_login: bool,
        origin: auth_transition.ProviderSwitchIntent,
        fallback: ?model_provider.ProviderId = null,
    },
    team: struct {
        index: usize,
        activate_gateway: bool,
    },
};

pub const default_team_credits_wait_ms: i64 = 1_500;
const team_credits_poll_ms: u64 = 10;

pub const ProviderPreparationInput = struct {
    intent: ProviderPreparationIntent,
    catalog_provider: model_catalog.Provider,
    credits_provider: ?gateway_provider.CreditsProvider = null,
    team_credits_wait_ms: i64 = default_team_credits_wait_ms,
    models_path: []const u8,
    preferred_source: ?credentials.Source = null,
    primary_model: ?[]const u8 = null,
    preferred_model: ?[]const u8 = null,
    candidate: ?credentials.Credential = null,

    pub fn target(self: ProviderPreparationInput) model_provider.ProviderId {
        return switch (self.intent) {
            .provider => |request| request.target,
            .team => .gateway,
        };
    }
};

pub const ProviderPreparation = struct {
    alloc: Allocator,
    input: ProviderPreparationInput,
    transport: oauth_transport.Provider,
    secret_store: host.SecretStore,
    host_managed: bool,
    thread: ?std.Thread = null,
    cancel_requested: std.atomic.Value(bool) = .init(false),
    credits_cancel: std.atomic.Value(bool) = .init(false),
    done: std.atomic.Value(bool) = .init(false),
    credential: ?credentials.Credential = null,
    catalog: ?model_catalog.ProviderResult = null,
    credits: ?output_contracts.CreditsSnapshot = null,
    failure: ?anyerror = null,

    fn start(alloc: Allocator, runtime: *const Runtime, input: ProviderPreparationInput) !*ProviderPreparation {
        const self = try alloc.create(ProviderPreparation);
        self.* = .{
            .alloc = alloc,
            .input = input,
            .transport = runtime.oauth_transport,
            .secret_store = runtime.secret_store,
            .host_managed = runtime.isHostManaged(),
        };
        self.input.primary_model = null;
        self.input.preferred_model = null;
        self.input.candidate = null;
        self.input.models_path = "";
        errdefer self.deinit();
        self.input.models_path = try alloc.dupe(u8, input.models_path);
        if (input.primary_model) |value| self.input.primary_model = try alloc.dupe(u8, value);
        if (input.preferred_model) |value| self.input.preferred_model = try alloc.dupe(u8, value);
        if (input.candidate) |candidate| self.input.candidate = try candidate.clone(alloc);
        self.thread = try std.Thread.spawn(.{}, run, .{self});
        return self;
    }

    const TeamCreditsTask = struct {
        alloc: Allocator,
        provider: gateway_provider.CreditsProvider,
        credential: ?[]const u8,
        credential_source: credentials.Source,
        tenant: ?[]const u8,
        cancel_flag: *std.atomic.Value(bool),
        done: std.atomic.Value(bool) = .init(false),
        snapshot: output_contracts.CreditsSnapshot = .{},

        fn run(task: *TeamCreditsTask) void {
            task.snapshot = task.provider.fetch(task.alloc, .{
                .credential = task.credential,
                .credential_source = task.credential_source,
                .tenant = task.tenant,
                .cancel_flag = task.cancel_flag,
            });
            task.done.store(true, .release);
        }
    };

    fn run(self: *ProviderPreparation) void {
        defer self.done.store(true, .release);
        if (self.cancel_requested.load(.seq_cst)) return;
        if (self.input.candidate) |candidate| {
            self.credential = candidate;
            self.input.candidate = null;
        } else if (!self.host_managed) {
            var transport: oauth_transport.Cancellable = .{ .inner = self.transport, .cancel_flag = &self.cancel_requested };
            self.credential = prepareCredential(
                self.alloc,
                transport.provider(),
                self.secret_store,
                self.input.target(),
                self.input.preferred_source,
            ) catch |err| {
                self.failure = err;
                return;
            };
            if (self.credential == null) return;
        }
        if (self.cancel_requested.load(.seq_cst)) return;
        const access: credentials.CatalogAccess = if (self.host_managed)
            .host_managed
        else
            credentials.catalogAccessForCredentialAndAccount(
                self.credential.?.source,
                self.credential.?.token,
                self.credential.?.gatewayTeam(),
                self.credential.?.accountId(),
            );

        var credits_task: TeamCreditsTask = undefined;
        var credits_future: ?std.Io.Future(void) = null;
        if (comptime !builtin.single_threaded) {
            if (self.input.intent == .team and !self.host_managed) {
                if (self.input.credits_provider) |credits_provider| {
                    if (self.credential) |credential| {
                        credits_task = .{
                            .alloc = self.alloc,
                            .provider = credits_provider,
                            .credential = credential.token,
                            .credential_source = credential.source,
                            .tenant = credential.gatewayTeam(),
                            .cancel_flag = &self.credits_cancel,
                        };
                        credits_future = io_mod.getIo().concurrent(TeamCreditsTask.run, .{&credits_task}) catch null;
                    }
                }
            }
        }
        defer if (credits_future) |*future| {
            self.credits_cancel.store(true, .seq_cst);
            future.await(io_mod.getIo());
            credits_task.snapshot.deinit(self.alloc);
        };

        self.catalog = self.input.catalog_provider.fetch(self.alloc, .{
            .access = access,
            .endpoint = self.input.models_path,
            .cancel_flag = &self.cancel_requested,
            .view = .picker,
        }) catch |err| {
            self.failure = err;
            return;
        };

        if (credits_future) |*future| {
            const catalog_ok = self.catalog != null and self.catalog.? == .catalog;
            if (catalog_ok and !self.cancel_requested.load(.seq_cst)) {
                const deadline = io_mod.awakeMilliTimestamp() + self.input.team_credits_wait_ms;
                while (!credits_task.done.load(.acquire)) {
                    if (self.cancel_requested.load(.seq_cst) or io_mod.awakeMilliTimestamp() >= deadline) {
                        self.credits_cancel.store(true, .seq_cst);
                        break;
                    }
                    io_mod.sleep(team_credits_poll_ms * std.time.ns_per_ms);
                }
            } else {
                self.credits_cancel.store(true, .seq_cst);
            }
            const finished_in_time = credits_task.done.load(.acquire) and catalog_ok and !self.cancel_requested.load(.seq_cst);
            future.await(io_mod.getIo());
            credits_future = null;
            if (finished_in_time) {
                self.credits = credits_task.snapshot;
            } else {
                credits_task.snapshot.deinit(self.alloc);
            }
        }
    }

    pub fn requestCancel(self: *ProviderPreparation) void {
        self.credits_cancel.store(true, .seq_cst);
        if (!self.cancel_requested.swap(true, .seq_cst)) {
            debug_trace.logf("auth", "provider preparation cancelled target={t}", .{self.input.target()});
        }
    }

    pub fn deinit(self: *ProviderPreparation) void {
        if (self.thread) |thread| {
            self.requestCancel();
            thread.join();
        }
        if (self.credential) |*credential| credential.deinit(self.alloc);
        if (self.input.candidate) |*credential| credential.deinit(self.alloc);
        if (self.catalog) |*result| switch (result.*) {
            .catalog => |*catalog| model_catalog.freeModelCatalog(self.alloc, catalog),
            .failure => {},
        };
        if (self.credits) |*snapshot| snapshot.deinit(self.alloc);
        if (self.input.primary_model) |value| self.alloc.free(value);
        if (self.input.preferred_model) |value| self.alloc.free(value);
        self.alloc.free(self.input.models_path);
        const alloc = self.alloc;
        alloc.destroy(self);
    }
};

const PreparationTestCatalog = struct {
    entered: std.atomic.Value(bool) = .init(false),
    release: std.atomic.Value(bool) = .init(false),
    cancelled: std.atomic.Value(bool) = .init(false),
    ignores_cancel: bool = false,

    fn provider(self: *PreparationTestCatalog) model_catalog.Provider {
        return .{ .context = self, .fetch_fn = fetch };
    }

    fn fetch(raw: ?*anyopaque, alloc: Allocator, input: model_catalog.FetchInput) Allocator.Error!model_catalog.ProviderResult {
        const self: *PreparationTestCatalog = @ptrCast(@alignCast(raw.?));
        self.entered.store(true, .release);
        while (!self.release.load(.acquire)) {
            if (!self.ignores_cancel and input.cancel_flag.?.load(.seq_cst)) {
                self.cancelled.store(true, .release);
                return .{ .failure = .{ .category = .cancellation } };
            }
            io_mod.sleep(std.time.ns_per_ms);
        }
        var catalog: std.ArrayList(model_catalog.ModelCatalogEntry) = .empty;
        errdefer model_catalog.freeModelCatalog(alloc, &catalog);
        const id = try alloc.dupe(u8, "test/prepared");
        errdefer alloc.free(id);
        const model_type = try alloc.dupe(u8, "language");
        errdefer alloc.free(model_type);
        try catalog.append(alloc, .{ .id = id, .model_type = model_type });
        return .{ .catalog = catalog };
    }
};

const InventoryRefreshTask = struct {
    alloc: Allocator,
    thread: ?std.Thread = null,
    done: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    action: InventoryRefreshAction,
    deps: InventoryRefreshDeps,
    inventory: ?SourceInventory = null,
    failure: ?anyerror = null,

    fn start(
        alloc: Allocator,
        action: InventoryRefreshAction,
        deps: InventoryRefreshDeps,
    ) !*InventoryRefreshTask {
        const task = try alloc.create(InventoryRefreshTask);
        task.* = .{
            .alloc = alloc,
            .action = action,
            .deps = deps,
        };
        task.thread = std.Thread.spawn(.{}, workerMain, .{task}) catch |err| {
            alloc.destroy(task);
            return err;
        };
        return task;
    }

    fn workerMain(self: *InventoryRefreshTask) void {
        self.inventory = SourceInventory.detect(self.alloc, self.deps.ctx, self.deps.probe) catch |err| {
            self.failure = err;
            self.done.store(true, .release);
            return;
        };
        self.done.store(true, .release);
    }

    fn deinit(self: *InventoryRefreshTask) void {
        if (self.thread) |thread| thread.join();
        const alloc = self.alloc;
        alloc.destroy(self);
    }
};

const TeamListPurpose = enum { change_team, provider_picker };

pub const GatewayTeamCheck = struct {
    catalog_provider: model_catalog.Provider,
    models_path: []const u8,

    pub fn checker(self: *const GatewayTeamCheck) login_flow.TeamChecker {
        return .{ .context = @constCast(self), .check_fn = check };
    }

    fn check(
        raw: ?*anyopaque,
        alloc: Allocator,
        credential: credentials.Credential,
        cancel_flag: *std.atomic.Value(bool),
    ) Allocator.Error!team_readiness.Answer {
        const self: *const GatewayTeamCheck = @ptrCast(@alignCast(raw.?));
        const access = credentials.catalogAccessForCredentialAndAccount(credential.source, credential.token, credential.gatewayTeam(), null);
        var result = try self.catalog_provider.fetch(alloc, .{
            .access = access,
            .endpoint = self.models_path,
            .cancel_flag = cancel_flag,
            .view = .picker,
        });
        switch (result) {
            .catalog => |*catalog| {
                const count = catalog.items.len;
                model_catalog.freeModelCatalog(alloc, catalog);
                return .{ .models = count };
            },
            .failure => |failure| return answerOfCatalogFailure(failure),
        }
    }
};

pub const TeamSignInRequest = struct {
    target: login_flow.Team,
    old_teams: std.ArrayList(login_flow.Team) = .empty,

    pub fn init(alloc: Allocator, target: login_flow.Team, old_teams: []const login_flow.Team) Allocator.Error!TeamSignInRequest {
        var request: TeamSignInRequest = .{ .target = try target.clone(alloc) };
        errdefer request.deinit(alloc);
        try request.old_teams.ensureTotalCapacityPrecise(alloc, old_teams.len);
        for (old_teams) |team| request.old_teams.appendAssumeCapacity(try team.clone(alloc));
        return request;
    }

    pub fn deinit(self: *TeamSignInRequest, alloc: Allocator) void {
        self.target.deinit(alloc);
        for (self.old_teams.items) |*team| team.deinit(alloc);
        self.old_teams.deinit(alloc);
        self.* = undefined;
    }
};

fn boxTeamCheck(alloc: Allocator, check: GatewayTeamCheck) Allocator.Error!*GatewayTeamCheck {
    const box = try alloc.create(GatewayTeamCheck);
    errdefer alloc.destroy(box);
    box.* = .{ .catalog_provider = check.catalog_provider, .models_path = try alloc.dupe(u8, check.models_path) };
    return box;
}

fn freeBoxedTeamCheck(raw: ?*anyopaque, alloc: Allocator) void {
    const box: *GatewayTeamCheck = @ptrCast(@alignCast(raw orelse return));
    alloc.free(box.models_path);
    alloc.destroy(box);
}

pub fn answerOfCatalogFailure(failure: model_catalog.Failure) team_readiness.Answer {
    switch (failure.category) {
        .transport, .cancellation, .malformed_response, .runtime => return .no_answer,
        .authentication, .rate_limited, .gateway_unavailable, .resource_exhausted, .http_status => {},
    }
    if (failure.http_status) |status| {
        const code: u16 = @backingInt(status);
        if (code >= 200 and code < 300) return .no_answer;
        return .{ .http_status = code };
    }
    return switch (failure.category) {
        .authentication => .{ .http_status = 401 },
        .rate_limited => .{ .http_status = 429 },
        .gateway_unavailable => .{ .http_status = 503 },
        .resource_exhausted, .http_status, .transport, .cancellation, .malformed_response, .runtime => .no_answer,
    };
}

const TeamListTask = struct {
    alloc: Allocator,
    transport: oauth_transport.Provider,
    purpose: TeamListPurpose,
    check: ?GatewayTeamCheck,
    future: std.Io.Future(void) = undefined,
    done: std.atomic.Value(bool) = .init(false),
    cancel: std.atomic.Value(bool) = .init(false),
    selection: anyerror!login_flow.TeamSelection = error.TeamListPending,

    fn start(
        alloc: Allocator,
        transport: oauth_transport.Provider,
        purpose: TeamListPurpose,
        check: ?GatewayTeamCheck,
    ) !*TeamListTask {
        const task = try alloc.create(TeamListTask);
        errdefer alloc.destroy(task);
        var owned_check = check;
        if (owned_check) |*value| value.models_path = try alloc.dupe(u8, value.models_path);
        errdefer if (owned_check) |value| alloc.free(value.models_path);
        task.* = .{ .alloc = alloc, .transport = transport, .purpose = purpose, .check = owned_check };
        task.future = try io_mod.getIo().concurrent(workerMain, .{task});
        return task;
    }

    fn workerMain(self: *TeamListTask) void {
        defer self.done.store(true, .release);
        var transport: oauth_transport.Cancellable = .{ .inner = self.transport, .cancel_flag = &self.cancel };
        self.selection = login_flow.loadTeamSelection(self.alloc, transport.provider());
        const check = if (self.check) |*value| value else return;
        const selection = if (self.selection) |*value| value else |_| return;
        login_flow.checkTeams(self.alloc, selection, check.checker(), &self.cancel) catch |err| {
            debug_trace.logf("auth", "team checks stopped err={s}", .{@errorName(err)});
        };
    }

    fn deinit(self: *TeamListTask) void {
        self.cancel.store(true, .seq_cst);
        self.future.await(io_mod.getIo());
        if (self.selection) |*selection| selection.deinit(self.alloc) else |_| {}
        if (self.check) |value| self.alloc.free(value.models_path);
        self.alloc.destroy(self);
    }
};

const ApiKeyExitReason = enum {
    cancel,
    saved,
    screen_replacement,
    runtime_deinit,
};

const ManualCodeClearReason = enum {
    cancel,
    submitted,
    screen_replacement,
    runtime_deinit,
};

pub const Choice = union(enum) {
    provider: model_provider.ProviderId,
    source: credentials.Source,
    action: AcquisitionAction,
    team: usize,

    pub fn eql(self: Choice, other: Choice) bool {
        return switch (self) {
            .provider => |provider| switch (other) {
                .provider => |other_provider| provider.eql(other_provider),
                .source, .action, .team => false,
            },
            .source => |source| switch (other) {
                .source => |other_source| source == other_source,
                .provider, .action, .team => false,
            },
            .action => |action| switch (other) {
                .provider, .source, .team => false,
                .action => |other_action| action == other_action,
            },
            .team => |team| switch (other) {
                .provider, .source, .action => false,
                .team => |other_team| team == other_team,
            },
        };
    }
};

pub const team_list_loading_label = "loading teams...";

pub const google_plan_linked_details = [_][]const u8{
    "Sign out on this device: /logout google",
    "Disconnect Google Account: /logout google --disconnect",
    "Manage access: https://myaccount.google.com/connections",
};

pub const PickerView = struct {
    active: bool,
    available_sources: SourceSet,
    unavailable_sources: SourceSet = .empty,
    selected_choice: ?Choice,
    active_source: ?credentials.Source,
    active_provider: model_provider.ProviderId = .gateway,
    include_skip: bool,
    stage: PickerStage = .root,
    fx_login_session_available: bool = false,
    team_list_loading: bool = false,
    teams: []const login_flow.Team = &.{},
    current_team: ?[]const u8 = null,
    team_query: []const u8 = &.{},
    sign_in: login_flow.SignInSnapshot = .{},
    sign_in_source: credentials.Source = .fx_login,
    sign_in_code_visible: bool = false,
    sign_in_code_mask_count: usize = 0,
    api_key_mask_count: usize = 0,
    api_key_inline: bool = false,
    api_key_target: ApiKeyTarget = .gateway,
    api_key_backend_label: []const u8 = credentials.stored_key_backend_label,
    google_plan_label: []const u8 = "",
    google_plan_current_label: []const u8 = "",

    pub fn activeSourceLabel(self: PickerView) []const u8 {
        return sourceLabelOrMissing(self.active_source);
    }

    pub fn googlePlanLabel(self: PickerView) []const u8 {
        if (!self.available_sources.contains(.google_subscription)) {
            return "Sign in with Google (AI Ultra)";
        }
        return if (self.google_plan_label.len > 0) self.google_plan_label else "Google AI Ultra plan";
    }

    pub fn googlePlanCurrentLabel(self: PickerView) []const u8 {
        if (!self.available_sources.contains(.google_subscription)) {
            return "Sign in with Google (AI Ultra)";
        }
        return if (self.google_plan_current_label.len > 0) self.google_plan_current_label else "Google AI Ultra plan · current";
    }

    pub fn selectedDetailLines(self: PickerView) []const []const u8 {
        if (self.stage == .connections and
            self.available_sources.contains(.google_subscription) and
            self.selected_choice != null and
            self.selected_choice.?.eql(.{ .action = .google_login }))
        {
            return &google_plan_linked_details;
        }
        return &.{};
    }

    pub fn methodDetailLines(
        self: PickerView,
        provider: model_provider.ProviderId,
        method_slug: []const u8,
    ) []const []const u8 {
        if (provider == .google and
            std.ascii.eqlIgnoreCase(method_slug, "plan") and
            self.available_sources.contains(.google_subscription))
        {
            return &google_plan_linked_details;
        }
        return &.{};
    }

    pub fn choiceCount(self: PickerView) usize {
        return switch (self.stage) {
            .root => if (self.include_skip)
                connectionChoiceCount()
            else if (comptime host_target.is_wasm)
                3
            else
                4,
            .connections => connectionChoiceCount(),
            .provider => provider_picker_catalog.offeredProviders().len,
            .sign_in, .api_key => 0,
            .change_team => teamFilter(self.teams, self.team_query).count(),
            .switch_credential => gatewaySourceCount(self.available_sources) + 1,
        };
    }

    pub fn choiceAt(self: PickerView, index: usize) ?Choice {
        return switch (self.stage) {
            .root => if (self.include_skip) connectionChoiceAt(index) else if (comptime host_target.is_wasm)
                switch (index) {
                    0 => .{ .action = .connections },
                    1 => .{ .action = .change_team },
                    2 => .{ .action = .switch_credential },
                    else => null,
                }
            else switch (index) {
                0 => .{ .action = .connections },
                1 => .{ .action = .switch_provider },
                2 => .{ .action = .change_team },
                3 => .{ .action = .switch_credential },
                else => null,
            },
            .connections => connectionChoiceAt(index),
            .provider => if (index < provider_picker_catalog.offeredProviders().len)
                .{ .provider = provider_picker_catalog.offeredProviders()[index] }
            else
                null,
            .sign_in, .api_key => null,
            .change_team => if (teamFilter(self.teams, self.team_query).at(index)) |team_index| .{ .team = team_index } else null,
            .switch_credential => if (index < gatewaySourceCount(self.available_sources))
                .{ .source = gatewaySourceAtIndex(self.available_sources, index).? }
            else if (index == gatewaySourceCount(self.available_sources))
                .{ .action = .automatic }
            else
                null,
        };
    }

    pub fn choiceIsSelected(self: PickerView, choice: Choice) bool {
        const selected = self.selected_choice orelse return false;
        return selected.eql(choice);
    }

    pub fn selectedIndex(self: PickerView) usize {
        const selected = self.selected_choice orelse return 0;
        var index: usize = 0;
        while (self.choiceAt(index)) |choice| : (index += 1) {
            if (choice.eql(selected)) return index;
        }
        return 0;
    }

    pub fn choiceLabel(self: PickerView, choice: Choice) []const u8 {
        return switch (choice) {
            .provider => |provider| provider_catalog.label(provider),
            .source => |source| credentials.sourceLabel(source),
            .action => |action| switch (action) {
                .connections => "Connections",
                .login => "Sign in with Vercel",
                .chatgpt_login => "Sign in with Codex",
                .grok_login => "Sign in with Grok",
                .google_login => self.googlePlanLabel(),
                .gemini_api_key => "Gemini API key",
                .setup => if (self.include_skip) "Add an API key" else "API key",
                .change_team => "Change team",
                .switch_credential => "Switch credential",
                .switch_provider => "Switch provider",
                .automatic => "Automatic",
            },
            .team => |index| if (index < self.teams.len) self.teams[index].name else "",
        };
    }

    pub fn choiceDescription(self: PickerView, choice: Choice) []const u8 {
        return switch (choice) {
            .provider => |provider| if (provider.eql(self.active_provider)) "current" else "available",
            .source => |source| if (self.active_source == source) "current" else "available",
            .action => |action| switch (action) {
                .connections => "",
                .login => if (self.fx_login_session_available) "connected" else "",
                .chatgpt_login => if (self.available_sources.contains(.chatgpt_subscription)) "connected" else "",
                .grok_login => if (self.available_sources.contains(.grok_subscription)) "connected" else "",
                .google_login => if (self.available_sources.contains(.google_subscription)) "connected" else "",
                .gemini_api_key => if (self.available_sources.contains(.gemini_api_key)) "connected" else "",
                .setup, .switch_credential, .switch_provider => "",
                .automatic => "use the first available source",
                .change_team => if (self.team_list_loading)
                    team_list_loading_label
                else if (self.fx_login_session_available)
                    "choose a team"
                else
                    "sign in first",
            },
            .team => |index| teamDetail: {
                if (index < self.teams.len) {
                    const mark = team_readiness.rowMark(self.teams[index].state);
                    if (mark.len > 0) break :teamDetail mark;
                }
                break :teamDetail if (self.teamIsCurrent(index)) "current" else "";
            },
        };
    }

    pub fn choiceEnabled(self: PickerView, choice: Choice) bool {
        return switch (choice) {
            .action => |action| (action != .change_team or self.fx_login_session_available) and
                (action != .chatgpt_login or !host_target.is_wasm) and
                (action != .grok_login or !host_target.is_wasm) and
                (action != .google_login or !host_target.is_wasm) and
                (action != .gemini_api_key or !host_target.is_wasm),
            .provider, .source, .team => true,
        };
    }

    fn teamIsCurrent(self: PickerView, index: usize) bool {
        if (index >= self.teams.len) return false;
        const current = self.current_team orelse return false;
        const team = self.teams[index];
        return std.mem.eql(u8, current, team.id) or std.mem.eql(u8, current, team.slug);
    }
};

fn connectionActions(id: model_provider.ProviderId) []const AcquisitionAction {
    if (comptime host_target.is_wasm) return if (id == .gateway) &.{.login} else &.{};
    return switch (id) {
        .gateway => &.{.login},
        .google => &.{ .google_login, .gemini_api_key },
        .codex => &.{.chatgpt_login},
        .grok => &.{.grok_login},
        .configured => &.{},
    };
}

const connection_actions: []const AcquisitionAction = blk: {
    var actions: []const AcquisitionAction = &.{};
    for (provider_picker_catalog.visible_providers) |id| actions = actions ++ connectionActions(id);
    break :blk actions ++ [_]AcquisitionAction{.setup};
};

const connection_actions_without_google: []const AcquisitionAction = blk: {
    var actions: []const AcquisitionAction = &.{};
    for (provider_picker_catalog.visible_providers_without_google) |id| actions = actions ++ connectionActions(id);
    break :blk actions ++ [_]AcquisitionAction{.setup};
};

fn offeredConnectionActions() []const AcquisitionAction {
    return if (experiments.on(.google)) connection_actions else connection_actions_without_google;
}

fn connectionChoiceCount() usize {
    return offeredConnectionActions().len;
}

fn connectionChoiceAt(index: usize) ?Choice {
    const actions = offeredConnectionActions();
    return if (index < actions.len) .{ .action = actions[index] } else null;
}

const TeamMatches = struct {
    teams: []const login_flow.Team,
    query: []const u8,

    pub fn matchAt(self: TeamMatches, position: usize) ?fuzzy_match.Match {
        const team = self.teams[position];
        return fuzzy_match.match(self.query, &.{ .{ .text = team.name }, .{ .text = team.slug } });
    }
};

fn teamFilter(teams: []const login_flow.Team, query: []const u8) fuzzy_match.Filter(TeamMatches) {
    return .init(.{ .teams = teams, .query = query }, teams.len);
}

pub const GatewayTeamStatus = enum {
    set,
    unset,
    unknown,

    pub fn label(self: GatewayTeamStatus) []const u8 {
        return switch (self) {
            .set => "set",
            .unset => "unset",
            .unknown => "unknown",
        };
    }
};

pub const MissingHelpSurface = enum {
    cli,
    interactive,
};

pub const StatusSnapshot = struct {
    active_source: ?credentials.Source = null,
    required_source: ?credentials.Source = null,
    team: ?[]const u8 = null,
    owned_team: ?[]u8 = null,
    stored_key_status: credentials.StoredKeyReadStatus = .not_attempted,
    fx_login_status: credentials.FxLoginReadStatus = .not_attempted,
    failure: ?CredentialFailure = null,
    gateway_connected: bool = false,
    chatgpt_connected: bool = false,
    grok_connected: bool = false,
    google_connected: bool = false,
    expired: bool = false,

    pub fn deinit(self: *StatusSnapshot, alloc: Allocator) void {
        if (self.owned_team) |team| alloc.free(team);
        self.* = .{};
    }

    pub fn activeSourceLabel(self: StatusSnapshot) []const u8 {
        return sourceLabelOrMissing(self.active_source);
    }

    pub fn refreshable(self: StatusSnapshot) bool {
        const source = self.active_source orelse return false;
        return credentials.sourceRefreshable(source);
    }

    pub fn missingHelp(self: StatusSnapshot, surface: MissingHelpSurface) ?[]const u8 {
        if (self.active_source != null) return null;
        if (self.stored_key_status == .unavailable) {
            if (self.required_source == .stored_key) return switch (surface) {
                .cli => "The selected stored API key could not be read from " ++ credentials.stored_key_backend_label ++ ". Start fx and open /provider to choose an available credential; no other credential was selected.",
                .interactive => "The selected stored API key could not be read from " ++ credentials.stored_key_backend_label ++ ". Run /provider to choose an available credential; no other credential was selected.",
            };
            return credentials.unreadable_store_message;
        }
        if (self.failure) |failure| {
            if (failure.source == .google_subscription and failure.reason == .invalid_credential) {
                return credentials.google_sign_in_required_message;
            }
            if (failure.source == .google_subscription and failure.damaged_google_session) {
                return credentials.google_session_damaged_message;
            }
            if (preparationError(failure)) |err| return preparationFailureNotice(err);
        }
        const automatic_help: []const u8 = switch (surface) {
            .cli => credentials.missing_credential_message,
            .interactive => credentials.missing_interactive_credential_message,
        };
        const required_source = self.required_source orelse return automatic_help;
        return switch (required_source) {
            .vercel_oidc_token => "VERCEL_OIDC_TOKEN is selected but unavailable. Set VERCEL_OIDC_TOKEN before starting fx; no other credential was selected.",
            .ai_gateway_api_key => "AI_GATEWAY_API_KEY is selected but unavailable. Set AI_GATEWAY_API_KEY before starting fx; no other credential was selected.",
            .stored_key => switch (surface) {
                .cli => "A stored API key is selected but unavailable. Start fx and open /provider to choose an available credential; no other credential was selected.",
                .interactive => "A stored API key is selected but unavailable. Run /provider to choose an available credential; no other credential was selected.",
            },
            .fx_login => switch (surface) {
                .cli => if (self.fx_login_status == .unavailable)
                    "The saved fx login could not be loaded. Run fx login to repair this source; no other credential was selected."
                else
                    "fx login is selected but unavailable. Run fx login to reconnect; no other credential was selected.",
                .interactive => if (self.fx_login_status == .unavailable)
                    "The saved fx login could not be loaded. Run /login to repair this source; no other credential was selected."
                else
                    "fx login is selected but unavailable. Run /login to reconnect; no other credential was selected.",
            },
            .chatgpt_subscription => switch (surface) {
                .cli => credentials.missing_chatgpt_credential_message,
                .interactive => credentials.missing_chatgpt_interactive_credential_message,
            },
            .grok_subscription => switch (surface) {
                .cli => credentials.missing_grok_credential_message,
                .interactive => credentials.missing_grok_interactive_credential_message,
            },
            .gemini_api_key => "Gemini API key is unavailable. Set GEMINI_API_KEY; no other credential was selected.",
            .google_subscription => "Google AI Ultra plan is not signed in; no other credential was selected.",
            .host_managed => automatic_help,
            .configured => "The configured provider credential is unavailable. Check the connection's auth in ~/.fx/settings.json; no other provider was selected.",
        };
    }

    pub fn formatDoctorDetail(self: StatusSnapshot, alloc: Allocator) ![]u8 {
        if (self.missingHelp(.cli)) |help| return alloc.dupe(u8, help);

        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();

        try out.writer.print("{s} is configured", .{self.activeSourceLabel()});
        if (self.expired) try out.writer.writeAll("; session expired");
        try out.writer.print("; refreshable={s}", .{if (self.refreshable()) "true" else "false"});
        if (self.team) |team| try out.writer.print("; team={s}", .{team});
        return try out.toOwnedSlice();
    }
};

pub fn loadStatusSnapshot(
    alloc: Allocator,
    secret_store: host.SecretStore,
    preferred: ?credentials.Source,
) !StatusSnapshot {
    return loadStatusSnapshotForProvider(alloc, secret_store, null, preferred);
}

pub fn loadStatusSnapshotForProvider(
    alloc: Allocator,
    secret_store: host.SecretStore,
    provider: ?model_provider.ProviderId,
    preferred: ?credentials.Source,
) !StatusSnapshot {
    const chatgpt_connected = credentials.sourceExists(
        alloc,
        secret_store,
        .chatgpt_subscription,
    ) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => false,
    };
    const grok_connected = credentials.sourceExists(
        alloc,
        secret_store,
        .grok_subscription,
    ) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => false,
    };
    const google_plan_connected = credentials.sourceExists(
        alloc,
        secret_store,
        .google_subscription,
    ) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => false,
    };
    const google_key_connected = credentials.sourceExists(
        alloc,
        secret_store,
        .gemini_api_key,
    ) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => false,
    };
    const google_connected = google_plan_connected or google_key_connected;
    const resolution = (if (provider) |selected_provider|
        credentials.resolveForProvider(
            alloc,
            oauth_transport.unavailable_provider,
            secret_store,
            .stored,
            selected_provider,
            preferred,
        )
    else
        credentials.resolvePreferring(
            alloc,
            oauth_transport.unavailable_provider,
            secret_store,
            .stored,
            preferred,
        )) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => blk: {
            debug_trace.logf("auth", "status snapshot failed step=resolve err={t}", .{err});
            break :blk credentials.Resolution{ .stored_key_status = .unavailable };
        },
    };
    const resolved_source = if (resolution.credential) |credential| credential.source else null;
    var gateway_connected = resolved_source != null and
        resolved_source != .chatgpt_subscription and
        resolved_source != .grok_subscription and
        resolved_source != .gemini_api_key and
        resolved_source != .google_subscription and
        resolved_source != .configured;
    const gateway_probe_required = (provider != null and (provider.? == .codex or provider.? == .grok or provider.? == .google)) or
        resolved_source == .chatgpt_subscription or resolved_source == .grok_subscription or resolved_source == .gemini_api_key or resolved_source == .google_subscription;
    if (gateway_probe_required) {
        for ([_]credentials.Source{ .vercel_oidc_token, .ai_gateway_api_key, .fx_login, .stored_key }) |source| {
            if (credentials.sourceExists(alloc, secret_store, source) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => false,
            }) {
                gateway_connected = true;
                break;
            }
        }
    }
    if (resolution.credential) |loaded| {
        var credential = loaded;
        defer credential.deinit(alloc);
        const expired = credential.needsRefreshAt(io_mod.milliTimestamp());
        const owned_team = takeDisplayTeam(alloc, &credential);
        return .{
            .active_source = credential.source,
            .team = owned_team,
            .owned_team = owned_team,
            .stored_key_status = resolution.stored_key_status,
            .fx_login_status = resolution.fx_login_status,
            .gateway_connected = gateway_connected,
            .chatgpt_connected = chatgpt_connected,
            .grok_connected = grok_connected,
            .google_connected = google_connected,
            .expired = expired,
        };
    }
    return .{
        .required_source = if (provider) |selected_provider| requestedSource(selected_provider, preferred) else preferred,
        .stored_key_status = resolution.stored_key_status,
        .fx_login_status = resolution.fx_login_status,
        .failure = if (resolution.failure) |failure| classifyCredentialFailure(failure.source, failure.err) else null,
        .gateway_connected = gateway_connected,
        .chatgpt_connected = chatgpt_connected,
        .grok_connected = grok_connected,
        .google_connected = google_connected,
    };
}

pub const View = struct {
    active_source: ?credentials.Source,
    available_inactive_sources: SourceSet,
    selected_team: ?[]const u8,
    refreshable: bool,
    stored_key_status: credentials.StoredKeyReadStatus,
    fx_login_status: credentials.FxLoginReadStatus,
    onboarding_skipped: bool,

    pub fn activeSourceLabel(self: View) []const u8 {
        return sourceLabelOrMissing(self.active_source);
    }

    pub fn gatewayTeamStatus(self: View) GatewayTeamStatus {
        if (self.active_source == null) return .unknown;
        return if (self.selected_team == null) .unset else .set;
    }
};

pub const GatewayCredential = struct {
    api_key: ?[]const u8,
    gateway_team: ?[]const u8,
    source: credentials.Source,
    account: ?[]const u8 = null,
    team_slug: ?[]const u8 = null,
};

pub const ProviderCredentialSelection = union(enum) {
    unchanged,
    selected,
    missing,
    failed: credentials.LoadFailure,
};

pub const PickerOpening = struct {
    context: *anyopaque,
    run: *const fn (context: *anyopaque) void,
};

pub const Runtime = struct {
    const Self = @This();

    api_key_validator: api_key_validator.Provider = api_key_validator.unavailable_provider,
    oauth_transport: oauth_transport.Provider = oauth_transport.unavailable_provider,
    secret_store: host.SecretStore = host.unavailable_secret_store,
    auth_mode: credentials.AuthMode = .local,
    selected_credential: ?credentials.Credential = null,
    credential_failure: ?struct {
        failure: CredentialFailure,
        notice_screens: NoticeScreens,
    } = null,
    source_inventory: SourceSet = .empty,
    unavailable_sources: SourceSet = .empty,
    stored_key_status: credentials.StoredKeyReadStatus = .not_attempted,
    fx_login_status: credentials.FxLoginReadStatus = .not_attempted,
    onboarding_skipped: bool = false,
    picker_active: bool = false,
    picker_opening: ?PickerOpening = null,
    picker_selection: ?Choice = null,
    picker_include_skip: bool = false,
    picker_stage: PickerStage = .root,
    provider_picker_active: model_provider.ProviderId = .gateway,
    fx_login_session_available: bool = false,
    team_selection: ?login_flow.TeamSelection = null,
    team_query: std.ArrayList(u8) = .empty,
    sign_in_flow: login_flow.SignInRuntime = .{},
    sign_in_source: credentials.Source = .fx_login,
    sign_in_returns_to_root: bool = false,
    sign_in_code_visible: bool = false,
    sign_in_code_input: std.ArrayList(u8) = .empty,
    api_key_input: std.ArrayList(u8) = .empty,
    api_key_inline: bool = false,
    api_key_returns_to_root: bool = false,
    api_key_target: ApiKeyTarget = .gateway,
    api_key_save: ApiKeySaveRuntime = .{},
    inventory_refresh_task: ?*InventoryRefreshTask = null,
    prompt_credential_refresh_task: ?*PromptCredentialRefreshTask = null,
    abandoned_prompt_refreshes: std.ArrayList(*PromptCredentialRefreshTask) = .empty,
    cancelled_provider_preparations: std.ArrayList(*ProviderPreparation) = .empty,
    remote_revocation_tasks: std.ArrayList(*RemoteRevocationTask) = .empty,
    kept_sign_out_retry_task: ?*KeptSignOutRetryTask = null,
    team_list_task: ?*TeamListTask = null,
    team_sign_in: ?TeamSignInRequest = null,
    provider_preparation: ?*ProviderPreparation = null,
    startup_credential_task: ?*StartupCredentialTask = null,
    startup_inventory_deferred: bool = false,
    google_plan_label_buf: [288]u8 = undefined,
    google_plan_label_len: usize = 0,
    google_plan_current_label_buf: [304]u8 = undefined,
    google_plan_current_label_len: usize = 0,

    pub fn init(
        validator: api_key_validator.Provider,
        transport: oauth_transport.Provider,
        secret_store: host.SecretStore,
    ) Self {
        return initWithMode(validator, transport, secret_store, .local);
    }

    pub fn initWithMode(
        validator: api_key_validator.Provider,
        transport: oauth_transport.Provider,
        secret_store: host.SecretStore,
        auth_mode: credentials.AuthMode,
    ) Self {
        return .{
            .api_key_validator = validator,
            .oauth_transport = transport,
            .secret_store = secret_store,
            .auth_mode = auth_mode,
        };
    }

    pub fn initInto(
        storage: *Self,
        validator: api_key_validator.Provider,
        transport: oauth_transport.Provider,
        secret_store: host.SecretStore,
    ) void {
        initIntoWithMode(storage, validator, transport, secret_store, .local);
    }

    pub fn initIntoWithMode(
        storage: *Self,
        validator: api_key_validator.Provider,
        transport: oauth_transport.Provider,
        secret_store: host.SecretStore,
        auth_mode: credentials.AuthMode,
    ) void {
        comptime {
            if (@typeInfo(Self).@"struct".field_names.len != 45) {
                @compileError("update Runtime.initInto for the changed field set");
            }
        }
        storage.* = undefined;
        storage.api_key_validator = validator;
        storage.oauth_transport = transport;
        storage.secret_store = secret_store;
        storage.auth_mode = auth_mode;
        storage.selected_credential = null;
        storage.credential_failure = null;
        storage.source_inventory = .empty;
        storage.unavailable_sources = .empty;
        storage.stored_key_status = .not_attempted;
        storage.fx_login_status = .not_attempted;
        storage.onboarding_skipped = false;
        storage.picker_active = false;
        storage.picker_opening = null;
        storage.picker_selection = null;
        storage.picker_include_skip = false;
        storage.picker_stage = .root;
        storage.provider_picker_active = .gateway;
        storage.fx_login_session_available = false;
        storage.team_selection = null;
        storage.team_query = .empty;
        storage.sign_in_flow = .{};
        storage.sign_in_source = .fx_login;
        storage.sign_in_returns_to_root = false;
        storage.sign_in_code_visible = false;
        storage.sign_in_code_input = .empty;
        storage.api_key_input = .empty;
        storage.api_key_inline = false;
        storage.api_key_returns_to_root = false;
        storage.api_key_target = .gateway;
        storage.api_key_save = .{};
        storage.inventory_refresh_task = null;
        storage.prompt_credential_refresh_task = null;
        storage.abandoned_prompt_refreshes = .empty;
        storage.cancelled_provider_preparations = .empty;
        storage.remote_revocation_tasks = .empty;
        storage.kept_sign_out_retry_task = null;
        storage.team_list_task = null;
        storage.team_sign_in = null;
        storage.provider_preparation = null;
        storage.startup_credential_task = null;
        storage.startup_inventory_deferred = false;
        storage.google_plan_label_buf = undefined;
        storage.google_plan_label_len = 0;
        storage.google_plan_current_label_buf = undefined;
        storage.google_plan_current_label_len = 0;
    }

    pub fn deinit(self: *Self, alloc: Allocator) void {
        if (self.startup_credential_task) |task| task.deinit();
        self.startup_credential_task = null;
        self.stopProviderPreparation();
        if (self.inventory_refresh_task) |task| task.deinit();
        self.inventory_refresh_task = null;
        if (self.prompt_credential_refresh_task) |task| task.deinit();
        self.prompt_credential_refresh_task = null;
        if (self.kept_sign_out_retry_task) |task| task.stop();
        self.kept_sign_out_retry_task = null;
        for (self.abandoned_prompt_refreshes.items) |task| task.deinit();
        self.abandoned_prompt_refreshes.deinit(std.heap.c_allocator);
        self.abandoned_prompt_refreshes = .empty;
        if (self.team_list_task) |task| {
            if (!task.done.load(.acquire)) debug_trace.logf("auth", "team list dropped reason=shutdown", .{});
            task.deinit();
        }
        self.team_list_task = null;
        const io = io_mod.getIo();
        const grace_deadline = std.Io.Clock.Timestamp.fromNow(io, .{
            .raw = .fromMilliseconds(remote_revocation_shutdown_grace_ms),
            .clock = .awake,
        });
        for (self.remote_revocation_tasks.items) |task| {
            while (!task.done.isSet() and std.Io.Clock.Timestamp.now(io, .awake).compare(.lt, grace_deadline)) {
                task.done.waitTimeout(io, .{ .deadline = grace_deadline }) catch |err| switch (err) {
                    error.Timeout => {},
                    error.Canceled => break,
                };
            }
            if (!task.done.isSet()) {
                debug_trace.logf("auth", "remote revocation dropped reason=shutdown source={t} kept={}", .{ task.target.source(), task.kept != null });
                task.cancel.store(true, .seq_cst);
            }
            _ = task.finish();
        }
        self.remote_revocation_tasks.deinit(std.heap.c_allocator);
        self.api_key_save.deinit(alloc);
        _ = self.sign_in_flow.cancel(alloc);
        self.revokeDiscardedSignIn(alloc, .keep_only);
        self.sign_in_flow.deinit(alloc);
        if (self.team_sign_in) |*request| request.deinit(alloc);
        self.team_sign_in = null;
        self.clearSignInCodeInput(alloc, .runtime_deinit);
        self.exitApiKeyStage(alloc, .runtime_deinit);
        self.clearTeamSelection(alloc);
        self.team_query.deinit(alloc);
        if (self.selected_credential) |*credential| credential.deinit(alloc);
        self.* = .{};
    }

    pub fn gatewayCredential(self: *const Self) ?GatewayCredential {
        return self.gatewayCredentialAt(io_mod.milliTimestamp(), .current);
    }

    pub fn queuedPromptCredential(self: *const Self) ?GatewayCredential {
        return self.gatewayCredentialAt(io_mod.milliTimestamp(), .worker_refreshes);
    }

    const CredentialFreshness = enum {
        current,
        worker_refreshes,
    };

    fn gatewayCredentialAt(self: *const Self, now_ms: i64, freshness: CredentialFreshness) ?GatewayCredential {
        if (self.auth_mode == .host_managed) return .{
            .api_key = null,
            .gateway_team = null,
            .source = .host_managed,
        };
        const credential = self.selected_credential orelse return null;
        if (credential.needsRefreshAt(now_ms)) {
            if (freshness == .current or !credentials.sourceRefreshable(credential.source)) return null;
        }
        if (credential.source == .fx_login) {
            const team = credential.gatewayTeam() orelse return null;
            if (!types.validGatewayTeam(team)) return null;
        }
        return .{
            .api_key = credential.token,
            .gateway_team = credential.gatewayTeam(),
            .source = credential.source,
            .account = credential.account_id,
            .team_slug = credential.team_slug,
        };
    }

    pub fn apiKey(self: *const Self) ?[]const u8 {
        const credential = self.gatewayCredential() orelse return null;
        return credential.api_key;
    }

    pub fn isHostManaged(self: *const Self) bool {
        return self.auth_mode == .host_managed;
    }

    pub fn authMode(self: *const Self) credentials.AuthMode {
        return self.auth_mode;
    }

    pub fn oauthTransport(self: *const Self) oauth_transport.Provider {
        return self.oauth_transport;
    }

    pub fn backgroundSignIn(self: *const Self) ?SharedSignIn {
        return SharedSignIn.forSource(self.credentialSource(), self.accountId(), self.gatewayTeam());
    }

    pub fn secretStore(self: *const Self) host.SecretStore {
        return self.secret_store;
    }

    pub fn modelCatalogAccess(self: *const Self) credentials.CatalogAccess {
        if (self.auth_mode == .host_managed) return .host_managed;
        if (self.credentialFailure()) |failure| {
            return credentials.catalogAccessAfterRefreshFailure(failure.source);
        }
        return credentials.catalogAccessAt(self.selected_credential, io_mod.milliTimestamp());
    }

    pub fn recordCredentialFailure(
        self: *Self,
        failure: CredentialFailure,
        options: struct { notify: bool = true, screen: NoticeScreen = main_notice_screen },
    ) bool {
        std.debug.assert(self.credentialSource() == failure.source);
        const same_failure = if (self.credential_failure) |current|
            current.failure.source == failure.source and current.failure.reason == failure.reason
        else
            false;
        if (!same_failure) self.credential_failure = .{ .failure = failure, .notice_screens = .{} };
        const screens = &self.credential_failure.?.notice_screens;
        if (!options.notify or screens.contains(options.screen)) return false;
        screens.add(options.screen);
        return true;
    }

    pub fn credentialFailure(self: *const Self) ?CredentialFailure {
        const episode = self.credential_failure orelse return null;
        return if (self.credentialSource() == episode.failure.source) episode.failure else null;
    }

    pub fn credentialSource(self: *const Self) ?credentials.Source {
        if (self.auth_mode == .host_managed) return .host_managed;
        const credential = self.selected_credential orelse return null;
        return credential.source;
    }

    pub fn accountId(self: *const Self) ?[]const u8 {
        if (self.auth_mode == .host_managed) return null;
        const credential = self.selected_credential orelse return null;
        return credential.accountId();
    }

    pub fn gatewayTeam(self: *const Self) ?[]const u8 {
        const credential = self.gatewayCredential() orelse return null;
        return credential.gateway_team;
    }

    pub fn credentialNeedsRefresh(self: *const Self) bool {
        return self.credentialNeedsRefreshAt(io_mod.milliTimestamp());
    }

    fn credentialNeedsRefreshAt(self: *const Self, now_ms: i64) bool {
        const credential = self.selected_credential orelse return false;
        return credential.needsRefreshAt(now_ms);
    }

    pub fn statusSnapshot(self: *const Self, provider: model_provider.ProviderId, preferred: ?credentials.Source) StatusSnapshot {
        return self.statusSnapshotAt(io_mod.milliTimestamp(), provider, preferred);
    }

    fn statusSnapshotAt(self: *const Self, now_ms: i64, provider: model_provider.ProviderId, preferred: ?credentials.Source) StatusSnapshot {
        if (self.auth_mode == .host_managed) return .{
            .active_source = .host_managed,
            .gateway_connected = true,
            .chatgpt_connected = true,
            .grok_connected = true,
            .google_connected = true,
        };
        const gateway_connected = self.source_inventory.contains(.vercel_oidc_token) or
            self.source_inventory.contains(.ai_gateway_api_key) or
            self.source_inventory.contains(.fx_login) or
            self.source_inventory.contains(.stored_key);
        const chatgpt_connected = self.source_inventory.contains(.chatgpt_subscription);
        const grok_connected = self.source_inventory.contains(.grok_subscription);
        const google_connected = self.source_inventory.contains(.google_subscription) or
            self.source_inventory.contains(.gemini_api_key);
        const credential = self.selected_credential orelse return .{
            .required_source = requestedSource(provider, preferred),
            .failure = if (self.credential_failure) |episode|
                if (model_provider.authorizesCredential(provider, episode.failure.source)) episode.failure else null
            else
                null,
            .stored_key_status = if (provider == .gateway) self.stored_key_status else .not_attempted,
            .fx_login_status = if (provider == .gateway) self.fx_login_status else .not_attempted,
            .gateway_connected = gateway_connected,
            .chatgpt_connected = chatgpt_connected,
            .grok_connected = grok_connected,
            .google_connected = google_connected,
        };
        return .{
            .active_source = credential.source,
            .team = displayTeam(credential),
            .gateway_connected = gateway_connected,
            .chatgpt_connected = chatgpt_connected,
            .grok_connected = grok_connected,
            .google_connected = google_connected,
            .expired = credential.needsRefreshAt(now_ms),
        };
    }

    pub fn view(self: *const Self) View {
        const active_source = self.credentialSource();
        var available_inactive_sources = self.source_inventory;
        if (active_source) |source| available_inactive_sources.remove(source);

        return .{
            .active_source = active_source,
            .available_inactive_sources = available_inactive_sources,
            .selected_team = if (self.selected_credential) |credential| credential.gatewayTeam() else null,
            .refreshable = if (active_source) |source| credentials.sourceRefreshable(source) else false,
            .stored_key_status = self.stored_key_status,
            .fx_login_status = self.fx_login_status,
            .onboarding_skipped = self.onboarding_skipped,
        };
    }

    pub fn recordStartupStatus(
        self: *Self,
        stored_key_status: credentials.StoredKeyReadStatus,
        fx_login_status: credentials.FxLoginReadStatus,
        load_failure: ?credentials.LoadFailure,
        onboarding_skipped: bool,
    ) void {
        self.stored_key_status = stored_key_status;
        self.fx_login_status = fx_login_status;
        self.onboarding_skipped = onboarding_skipped;
        if (self.auth_mode == .local and self.selected_credential == null) {
            self.credential_failure = if (load_failure) |failure| .{
                .failure = classifyCredentialFailure(failure.source, failure.err),
                .notice_screens = .only(main_notice_screen),
            } else null;
        }
    }

    pub fn beginProviderPreparation(self: *Self, alloc: Allocator, input: ProviderPreparationInput) !void {
        if (self.provider_preparation != null) return error.ProviderPreparationInProgress;
        self.freeFinishedProviderPreparations();
        self.cancelPromptCredentialRefresh();
        self.provider_preparation = try ProviderPreparation.start(alloc, self, input);
    }

    pub fn providerPreparationPending(self: *const Self) bool {
        return self.provider_preparation != null;
    }

    pub fn cancelProviderPreparation(self: *Self) bool {
        const task = self.provider_preparation orelse return false;
        task.requestCancel();
        return true;
    }

    pub fn takeCancelledProviderPreparation(self: *Self) bool {
        const task = self.provider_preparation orelse return false;
        if (!task.cancel_requested.load(.seq_cst)) return false;
        self.provider_preparation = null;
        if (task.done.load(.acquire)) {
            task.deinit();
            return true;
        }
        self.cancelled_provider_preparations.append(std.heap.c_allocator, task) catch {
            debug_trace.logf("auth", "cancelled provider preparation awaited reason=no_memory_to_keep_it", .{});
            task.deinit();
            return true;
        };
        debug_trace.logf("auth", "cancelled provider preparation left running target={t}", .{task.input.target()});
        return true;
    }

    pub fn signInRefreshFinishing(self: *Self) bool {
        self.freeFinishedProviderPreparations();
        self.freeFinishedPromptRefreshes();
        return self.cancelled_provider_preparations.items.len > 0 or self.abandoned_prompt_refreshes.items.len > 0;
    }

    fn freeFinishedProviderPreparations(self: *Self) void {
        var i: usize = 0;
        while (i < self.cancelled_provider_preparations.items.len) {
            const task = self.cancelled_provider_preparations.items[i];
            if (!task.done.load(.acquire)) {
                i += 1;
                continue;
            }
            _ = self.cancelled_provider_preparations.swapRemove(i);
            task.deinit();
        }
    }

    pub fn takeProviderPreparation(self: *Self) ?*ProviderPreparation {
        const task = self.provider_preparation orelse return null;
        if (!task.done.load(.acquire)) return null;
        if (task.thread) |thread| thread.join();
        task.thread = null;
        self.provider_preparation = null;
        return task;
    }

    pub fn stopProviderPreparation(self: *Self) void {
        for (self.cancelled_provider_preparations.items) |task| task.deinit();
        self.cancelled_provider_preparations.clearAndFree(std.heap.c_allocator);
        const task = self.provider_preparation orelse return;
        self.provider_preparation = null;
        task.deinit();
    }

    pub fn leaveProviderPreparationForExit(self: *Self) void {
        for (self.cancelled_provider_preparations.items) |task| leavePreparationForExit(task);
        self.cancelled_provider_preparations.clearAndFree(std.heap.c_allocator);
        const task = self.provider_preparation orelse return;
        self.provider_preparation = null;
        leavePreparationForExit(task);
    }

    fn leavePreparationForExit(task: *ProviderPreparation) void {
        if (task.done.load(.acquire)) return task.deinit();
        task.requestCancel();
        debug_trace.logf("auth", "provider preparation left running reason=process_exit target={t}", .{task.input.target()});
        if (task.thread) |thread| thread.detach();
        task.thread = null;
    }

    pub fn skipOnboarding(self: *Self) void {
        self.onboarding_skipped = true;
    }

    pub fn refreshSourceInventory(self: *Self, alloc: Allocator) !void {
        if (self.auth_mode == .host_managed) {
            self.source_inventory = .empty;
            self.unavailable_sources = .empty;
            return;
        }
        try self.refreshSourceInventoryWithProbe(alloc, self, probeCredentialSource);
    }

    pub fn beginSourceInventoryRefresh(
        self: *Self,
        alloc: Allocator,
        action: InventoryRefreshAction,
    ) InventoryRefreshStart {
        return self.beginSourceInventoryRefreshWithDeps(alloc, action, .{
            .ctx = self,
            .probe = probeCredentialSource,
        });
    }

    fn beginSourceInventoryRefreshWithDeps(
        self: *Self,
        alloc: Allocator,
        action: InventoryRefreshAction,
        deps: InventoryRefreshDeps,
    ) InventoryRefreshStart {
        if (self.inventory_refresh_task != null) return .busy;
        self.inventory_refresh_task = InventoryRefreshTask.start(
            alloc,
            action,
            deps,
        ) catch return .failed;
        return .started;
    }

    pub fn takeSourceInventoryRefresh(
        self: *Self,
    ) ?InventoryRefreshResult {
        const task = self.inventory_refresh_task orelse return null;
        if (!task.done.load(.acquire)) return null;
        if (task.thread) |thread| {
            thread.join();
            task.thread = null;
        }
        self.inventory_refresh_task = null;
        defer task.deinit();
        if (task.failure != null or task.inventory == null) {
            return .{ .failed = task.action };
        }
        self.applySourceInventory(task.inventory.?);
        return .{ .ready = task.action };
    }

    pub fn beginTeamList(self: *Self, alloc: Allocator, purpose: TeamListPurpose, check: ?GatewayTeamCheck) !void {
        if (self.team_list_task != null) return;
        self.team_list_task = try TeamListTask.start(alloc, self.oauth_transport, purpose, check);
    }

    pub fn teamListLoading(self: *const Self) bool {
        return self.team_list_task != null;
    }

    pub fn takeTeamList(self: *Self, purpose: TeamListPurpose) ?anyerror!login_flow.TeamSelection {
        const task = self.team_list_task orelse return null;
        if (task.purpose != purpose or !task.done.load(.acquire)) return null;
        self.team_list_task = null;
        const selection = task.selection;
        task.selection = error.TeamListTaken;
        task.deinit();
        return selection;
    }

    pub fn sourceInventoryRefreshActive(self: *const Self) bool {
        return self.inventory_refresh_task != null;
    }

    pub fn refreshChatGptSourceInventory(self: *Self, alloc: Allocator) !void {
        if (self.auth_mode == .host_managed) return;
        if (try credentials.sourceExists(alloc, self.secret_store, .chatgpt_subscription)) {
            self.source_inventory.insert(.chatgpt_subscription);
        } else if (self.credentialSource() != .chatgpt_subscription) {
            self.source_inventory.remove(.chatgpt_subscription);
        }
    }

    pub fn refreshGrokSourceInventory(self: *Self, alloc: Allocator) !void {
        if (self.auth_mode == .host_managed) return;
        if (try credentials.sourceExists(alloc, self.secret_store, .grok_subscription)) {
            self.source_inventory.insert(.grok_subscription);
        } else if (self.credentialSource() != .grok_subscription) {
            self.source_inventory.remove(.grok_subscription);
        }
    }

    fn refreshSourceInventoryWithProbe(
        self: *Self,
        alloc: Allocator,
        ctx: ?*anyopaque,
        probe: SourceProbeFn,
    ) !void {
        self.applySourceInventory(try SourceInventory.detect(alloc, ctx, probe));
    }

    fn setGooglePlanEmail(self: *Self, email: []const u8) void {
        if (email.len == 0) {
            self.google_plan_label_len = 0;
            self.google_plan_current_label_len = 0;
            return;
        }
        const prefix = "Google AI Ultra plan · ";
        const suffix = " · current";
        const max_email = @min(email.len, self.google_plan_label_buf.len - prefix.len);
        const safe_email = text_utils.prefixTerminalSafeByWidth(email[0..max_email], max_email);
        const label = std.mem.print(&self.google_plan_label_buf, "{s}{s}", .{ prefix, safe_email }) catch {
            self.google_plan_label_len = 0;
            self.google_plan_current_label_len = 0;
            return;
        };
        self.google_plan_label_len = label.len;
        const current_label = std.mem.print(&self.google_plan_current_label_buf, "{s}{s}", .{ label, suffix }) catch {
            self.google_plan_current_label_len = 0;
            return;
        };
        self.google_plan_current_label_len = current_label.len;
    }

    fn applySourceInventory(self: *Self, inventory: SourceInventory) void {
        self.source_inventory = inventory.available;
        self.unavailable_sources = inventory.unavailable;
        self.fx_login_session_available = inventory.available.contains(.fx_login);
        self.setGooglePlanEmail(inventory.googleEmail());
        if (!inventory.available.contains(.stored_key) and !inventory.unavailable.contains(.stored_key)) {
            self.stored_key_status = .not_found;
        }
        if (!inventory.available.contains(.fx_login) and !inventory.unavailable.contains(.fx_login)) {
            self.fx_login_status = .absent;
        }
        if (self.credentialSource()) |source| {
            if (source != .host_managed and !inventory.unavailable.contains(source)) self.source_inventory.insert(source);
        } else if (self.credential_failure) |episode| {
            const failure = episode.failure;
            if (!inventory.available.contains(failure.source) and !inventory.unavailable.contains(failure.source)) {
                debug_trace.logf("auth", "credential load failure cleared source={t} reason=source_absent", .{failure.source});
                self.credential_failure = null;
            }
        }
    }

    fn activatePicker(self: *Self) void {
        if (!self.picker_active) {
            if (self.picker_opening) |opening| opening.run(opening.context);
        }
        self.picker_active = true;
    }

    pub fn openPicker(self: *Self, alloc: Allocator) void {
        self.openPickerForProvider(alloc, .gateway);
    }

    pub fn openPickerForProvider(
        self: *Self,
        alloc: Allocator,
        active_provider: model_provider.ProviderId,
    ) void {
        self.provider_picker_active = active_provider;
        self.openPickerWithSkip(alloc, false);
    }

    pub fn openOnboardingPicker(self: *Self, alloc: Allocator) void {
        self.openPickerWithSkip(alloc, true);
    }

    fn openPickerWithSkip(self: *Self, alloc: Allocator, include_skip: bool) void {
        self.exitSignInStage(alloc);
        self.exitApiKeyStage(alloc, .screen_replacement);
        self.clearTeamSelection(alloc);
        self.activatePicker();
        self.picker_include_skip = include_skip;
        self.picker_stage = .root;
        self.picker_selection = self.pickerView().choiceAt(0);
    }

    pub fn pickerView(self: *const Self) PickerView {
        return .{
            .active = self.picker_active,
            .available_sources = self.source_inventory,
            .unavailable_sources = self.unavailable_sources,
            .selected_choice = self.picker_selection,
            .active_source = self.credentialSource(),
            .active_provider = self.provider_picker_active,
            .include_skip = self.picker_include_skip,
            .stage = self.picker_stage,
            .fx_login_session_available = self.fx_login_session_available,
            .team_list_loading = self.team_list_task != null,
            .teams = if (self.team_selection) |*selection| selection.teams.items else &.{},
            .current_team = if (self.team_selection) |*selection|
                selection.currentTeam()
            else if (self.selected_credential) |credential|
                credential.gatewayTeam()
            else
                null,
            .team_query = self.team_query.items,
            .sign_in = self.sign_in_flow.snapshot(),
            .sign_in_source = self.sign_in_source,
            .sign_in_code_visible = self.sign_in_code_visible,
            .sign_in_code_mask_count = @min(self.sign_in_code_input.items.len, max_manual_code_mask_glyphs),
            .api_key_mask_count = self.apiKeyMaskCount(),
            .api_key_inline = self.api_key_inline,
            .api_key_target = self.api_key_target,
            .api_key_backend_label = if (self.api_key_target == .google)
                gemini_api_key.backendLabel()
            else
                credentials.stored_key_backend_label,
            .google_plan_label = self.google_plan_label_buf[0..self.google_plan_label_len],
            .google_plan_current_label = self.google_plan_current_label_buf[0..self.google_plan_current_label_len],
        };
    }

    pub fn movePicker(self: *Self, delta: i32) bool {
        if (!self.picker_active or delta == 0) return false;
        const picker = self.pickerView();
        const choice_count = picker.choiceCount();
        if (choice_count < 2) return false;
        var next_index = picker.selectedIndex();
        for (0..choice_count) |_| {
            next_index = if (delta < 0)
                if (next_index == 0) choice_count - 1 else next_index - 1
            else if (next_index + 1 == choice_count)
                0
            else
                next_index + 1;
            const choice = picker.choiceAt(next_index) orelse continue;
            if (!picker.choiceEnabled(choice)) continue;
            self.picker_selection = choice;
            return true;
        }
        return false;
    }

    pub fn releaseLoadedTeamSelection(self: *Self, alloc: Allocator) void {
        if (self.picker_active) return;
        self.clearTeamSelection(alloc);
    }

    pub fn adoptTeamSelection(self: *Self, alloc: Allocator, selection: *login_flow.TeamSelection) void {
        self.clearTeamSelection(alloc);
        self.team_selection = selection.take();
    }

    pub fn openTeamPicker(self: *Self, alloc: Allocator, selection: *login_flow.TeamSelection) void {
        self.exitSignInStage(alloc);
        self.exitApiKeyStage(alloc, .screen_replacement);
        self.clearTeamSelection(alloc);
        self.team_selection = selection.take();
        self.picker_include_skip = false;
        self.picker_stage = .change_team;
        self.picker_selection = self.defaultTeamChoice() orelse self.pickerView().choiceAt(0);
    }

    fn openConnectionPicker(self: *Self, alloc: Allocator) void {
        self.exitSignInStage(alloc);
        self.exitApiKeyStage(alloc, .screen_replacement);
        self.clearTeamSelection(alloc);
        self.activatePicker();
        self.picker_stage = .connections;
        self.picker_selection = self.pickerView().choiceAt(0);
    }

    pub fn openProviderPicker(
        self: *Self,
        alloc: Allocator,
        active_provider: model_provider.ProviderId,
    ) void {
        self.exitSignInStage(alloc);
        self.exitApiKeyStage(alloc, .screen_replacement);
        self.clearTeamSelection(alloc);
        self.activatePicker();
        self.picker_include_skip = false;
        self.picker_stage = .provider;
        self.provider_picker_active = active_provider;
        self.picker_selection = .{ .provider = active_provider };
    }

    pub fn teamPickerActive(self: *const Self) bool {
        return self.picker_active and self.picker_stage == .change_team;
    }

    pub fn appendTeamQueryByte(self: *Self, alloc: Allocator, byte: u8) !bool {
        if (!self.teamPickerActive()) return false;
        if (byte < 0x20 or byte == 0x7f) return false;
        if (self.team_query.items.len < max_team_query_bytes) {
            try self.team_query.append(alloc, byte);
            self.resetTeamPickerSelection();
        }
        return true;
    }

    pub fn deleteTeamQueryByte(self: *Self) bool {
        if (!self.teamPickerActive()) return false;
        if (self.team_query.items.len > 0) {
            const end = text_utils.utf8BackwardBoundary(
                self.team_query.items,
                self.team_query.items.len - 1,
            );
            self.team_query.shrinkRetainingCapacity(end);
            self.resetTeamPickerSelection();
        }
        return true;
    }

    pub fn openSwitchCredentialPicker(self: *Self, alloc: Allocator) void {
        self.exitSignInStage(alloc);
        self.exitApiKeyStage(alloc, .screen_replacement);
        self.picker_stage = .switch_credential;
        const active_source = self.credentialSource();
        self.picker_selection = if (active_source) |source|
            if (isGatewayCredentialSource(source) and self.source_inventory.contains(source))
                .{ .source = source }
            else
                self.pickerView().choiceAt(0)
        else
            self.pickerView().choiceAt(0);
    }

    pub fn openApiKeyPicker(self: *Self, alloc: Allocator) void {
        self.openApiKeyPickerWithOptions(alloc, false, false, .gateway);
    }

    pub fn openApiKeyPickerFromRoot(self: *Self, alloc: Allocator) void {
        self.openApiKeyPickerWithOptions(alloc, true, false, .gateway);
    }

    pub fn openGoogleApiKeyPicker(self: *Self, alloc: Allocator) void {
        self.openApiKeyPickerWithOptions(alloc, false, false, .google);
    }

    pub fn openGoogleApiKeyPickerFromRoot(self: *Self, alloc: Allocator) void {
        self.openApiKeyPickerWithOptions(alloc, true, false, .google);
    }

    pub fn openApiKeyPickerInline(self: *Self, alloc: Allocator) void {
        self.openApiKeyPickerWithOptions(alloc, false, true, .gateway);
    }

    pub fn openGoogleApiKeyPickerInline(self: *Self, alloc: Allocator) void {
        self.openApiKeyPickerWithOptions(alloc, false, true, .google);
    }

    fn openApiKeyPickerWithOptions(
        self: *Self,
        alloc: Allocator,
        returns_to_root: bool,
        is_inline: bool,
        target: ApiKeyTarget,
    ) void {
        self.exitSignInStage(alloc);
        self.exitApiKeyStage(alloc, .screen_replacement);
        self.clearTeamSelection(alloc);
        self.activatePicker();
        self.picker_stage = .api_key;
        self.picker_selection = null;
        self.api_key_returns_to_root = returns_to_root;
        self.api_key_inline = is_inline;
        self.api_key_target = target;
    }

    pub fn apiKeyInlineActive(self: *const Self) bool {
        return self.apiKeyEntryActive() and self.api_key_inline;
    }

    pub fn apiKeyMaskCount(self: *const Self) usize {
        return @min(self.api_key_input.items.len, max_api_key_mask_glyphs);
    }

    pub fn cancelInlineApiKeyEntry(self: *Self, alloc: Allocator) void {
        if (!self.apiKeyInlineActive()) return;
        self.exitApiKeyStage(alloc, .screen_replacement);
        self.picker_active = false;
        self.picker_stage = .root;
    }

    pub fn openSignInPicker(self: *Self, alloc: Allocator) !bool {
        return self.openSignInPickerWithParent(alloc, false, .fx_login);
    }

    pub fn openSignInPickerFromRoot(self: *Self, alloc: Allocator) !bool {
        return self.openSignInPickerWithParent(alloc, true, .fx_login);
    }

    pub fn openChatGptSignInPickerFromRoot(self: *Self, alloc: Allocator) !bool {
        if (comptime host_target.is_wasm) return error.ChatGptOAuthUnavailable;
        return self.openSignInPickerWithParent(alloc, true, .chatgpt_subscription);
    }

    pub fn openChatGptSignInPickerForProviderSwitch(self: *Self, alloc: Allocator) !bool {
        if (comptime host_target.is_wasm) return error.ChatGptOAuthUnavailable;
        return self.openSignInPickerWithParent(alloc, false, .chatgpt_subscription);
    }

    pub fn openGrokSignInPickerFromRoot(self: *Self, alloc: Allocator) !bool {
        if (comptime host_target.is_wasm) return error.GrokOAuthUnavailable;
        return self.openSignInPickerWithParent(alloc, true, .grok_subscription);
    }

    pub fn openGrokSignInPickerForProviderSwitch(self: *Self, alloc: Allocator) !bool {
        if (comptime host_target.is_wasm) return error.GrokOAuthUnavailable;
        return self.openSignInPickerWithParent(alloc, false, .grok_subscription);
    }

    pub fn openGoogleSignInPickerFromRoot(self: *Self, alloc: Allocator) !bool {
        if (comptime host_target.is_wasm) return error.GoogleOAuthUnavailable;
        return self.openSignInPickerWithParent(alloc, true, .google_subscription);
    }

    pub fn openGoogleSignInPickerForProviderSwitch(self: *Self, alloc: Allocator) !bool {
        if (comptime host_target.is_wasm) return error.GoogleOAuthUnavailable;
        return self.openSignInPickerWithParent(alloc, false, .google_subscription);
    }

    fn openSignInPickerWithParent(
        self: *Self,
        alloc: Allocator,
        returns_to_root: bool,
        source: credentials.Source,
    ) !bool {
        self.exitSignInStage(alloc);
        const started = switch (source) {
            .fx_login => try self.sign_in_flow.start(alloc, self.oauth_transport),
            .chatgpt_subscription => try chatgpt_oauth.startSignIn(&self.sign_in_flow, alloc, self.oauth_transport),
            .grok_subscription => try grok_oauth.startSignIn(&self.sign_in_flow, alloc, self.oauth_transport),
            .google_subscription => try google_oauth.startSignIn(&self.sign_in_flow, alloc, self.oauth_transport),
            else => return error.InvalidSignInSource,
        };
        if (!started) return false;
        self.exitApiKeyStage(alloc, .screen_replacement);
        self.clearTeamSelection(alloc);
        self.activatePicker();
        self.picker_stage = .sign_in;
        self.picker_selection = null;
        self.sign_in_source = source;
        self.sign_in_returns_to_root = returns_to_root;
        self.sign_in_code_visible = false;
        return true;
    }

    pub fn openTeamSignIn(
        self: *Self,
        alloc: Allocator,
        request: *TeamSignInRequest,
        check: ?GatewayTeamCheck,
    ) !bool {
        var owned = request.*;
        request.* = undefined;
        var request_kept = false;
        defer if (!request_kept) owned.deinit(alloc);

        self.exitSignInStage(alloc);
        const box = if (check) |value| try boxTeamCheck(alloc, value) else null;
        const started = try self.sign_in_flow.startTeamSignIn(alloc, self.oauth_transport, .{
            .team_id = owned.target.id,
            .checker = if (box) |value| value.checker() else null,
            .checker_deinit = if (box != null) freeBoxedTeamCheck else null,
        });
        if (!started) return false;
        self.exitApiKeyStage(alloc, .screen_replacement);
        self.clearTeamSelection(alloc);
        self.activatePicker();
        self.picker_stage = .sign_in;
        self.picker_selection = null;
        self.sign_in_source = .fx_login;
        self.sign_in_returns_to_root = false;
        self.sign_in_code_visible = false;
        self.team_sign_in = owned;
        request_kept = true;
        sign_in_trace.record(.team_sso, false, "outcome=opened", .{});
        return true;
    }

    pub fn takeTeamSignIn(self: *Self) ?TeamSignInRequest {
        const request = self.team_sign_in orelse return null;
        self.team_sign_in = null;
        return request;
    }

    fn dropTeamSignIn(self: *Self, alloc: Allocator, cancelled: bool) void {
        var request = self.team_sign_in orelse return;
        self.team_sign_in = null;
        if (cancelled) sign_in_trace.record(.team_sso, false, "outcome=cancelled", .{});
        request.deinit(alloc);
    }

    pub fn signInEntryActive(self: *const Self) bool {
        return self.picker_active and self.picker_stage == .sign_in;
    }

    pub fn signInCodeEntryActive(self: *const Self) bool {
        return self.signInEntryActive() and
            self.sign_in_flow.snapshot().accepts_manual_code and
            self.sign_in_code_visible;
    }

    pub fn toggleSignInCodeEntry(self: *Self) bool {
        if (!self.signInEntryActive() or !self.sign_in_flow.snapshot().accepts_manual_code) {
            return false;
        }
        self.sign_in_code_visible = !self.sign_in_code_visible;
        return true;
    }

    pub fn signInReturnsToRoot(self: *const Self) bool {
        return self.sign_in_returns_to_root;
    }

    pub fn signInBrowserUrlAlloc(self: *Self, alloc: Allocator) !?[]u8 {
        if (!self.signInEntryActive()) return null;
        return self.sign_in_flow.browserUrlAlloc(alloc);
    }

    pub fn takeSignInBrowserPending(self: *Self) bool {
        return self.sign_in_flow.takeBrowserPending() and self.signInEntryActive();
    }

    pub fn pollSignInTransition(self: *Self, alloc: Allocator) login_flow.SignInTransition {
        return self.sign_in_flow.pollTransition(alloc);
    }

    pub fn pulseSignIn(self: *Self, alloc: Allocator) void {
        self.sign_in_flow.pulse(alloc);
    }

    pub fn appendSignInCodeByte(self: *Self, alloc: Allocator, byte: u8) !bool {
        if (!self.signInCodeEntryActive()) return false;
        if (byte <= 0x20 or byte > 0x7e) return true;
        if (self.sign_in_code_input.items.len >= login_flow.max_manual_code_bytes) return true;
        try self.sign_in_code_input.ensureTotalCapacityPrecise(alloc, login_flow.max_manual_code_bytes);
        self.sign_in_code_input.appendAssumeCapacity(byte);
        return true;
    }

    pub fn deleteSignInCodeByte(self: *Self) bool {
        if (!self.signInCodeEntryActive()) return false;
        if (self.sign_in_code_input.items.len > 0) {
            self.sign_in_code_input.items.len -= 1;
            self.sign_in_code_input.allocatedSlice()[self.sign_in_code_input.items.len] = 0;
        }
        return true;
    }

    pub fn replaceSignInCodeInput(self: *Self, alloc: Allocator, input: []const u8) !bool {
        if (!self.signInCodeEntryActive()) return false;
        const code = std.mem.trim(u8, input, " \t\r\n");
        if (code.len == 0 or code.len > login_flow.max_manual_code_bytes) return false;
        for (code) |byte| {
            if (byte < 0x21 or byte > 0x7e) return false;
        }
        if (self.sign_in_code_input.capacity > 0) {
            self.sign_in_code_input.clearRetainingCapacity();
            std.crypto.secureZero(u8, self.sign_in_code_input.allocatedSlice());
        }
        try self.sign_in_code_input.ensureTotalCapacityPrecise(alloc, login_flow.max_manual_code_bytes);
        self.sign_in_code_input.appendSliceAssumeCapacity(code);
        return true;
    }

    pub fn submitSignInCode(self: *Self, alloc: Allocator) !bool {
        if (!self.signInCodeEntryActive() or self.sign_in_code_input.items.len == 0) return false;
        if (!try self.sign_in_flow.submitManualCode(alloc, self.sign_in_code_input.items)) return false;
        self.clearSignInCodeInput(alloc, .submitted);
        return true;
    }

    pub fn apiKeyEntryActive(self: *const Self) bool {
        return self.picker_active and self.picker_stage == .api_key;
    }

    pub fn appendApiKeyByte(self: *Self, alloc: Allocator, byte: u8) !bool {
        if (!self.apiKeyEntryActive()) return false;
        if (self.api_key_input.items.len >= max_api_key_entry_bytes) return true;
        if (!apiKeyTakesByte(byte)) return true;
        try self.api_key_input.ensureTotalCapacityPrecise(alloc, max_api_key_entry_bytes);
        self.api_key_input.appendAssumeCapacity(byte);
        return true;
    }

    pub const KeyPaste = enum { taken, too_long, no_key_field };

    pub fn appendApiKeySlice(self: *Self, alloc: Allocator, bytes: []const u8) !KeyPaste {
        if (!self.apiKeyEntryActive()) return .no_key_field;
        var kept: usize = 0;
        for (bytes) |byte| {
            if (apiKeyTakesByte(byte)) kept += 1;
        }
        if (kept > max_api_key_entry_bytes -| self.api_key_input.items.len) return .too_long;
        for (bytes) |byte| _ = try self.appendApiKeyByte(alloc, byte);
        return .taken;
    }

    fn apiKeyTakesByte(byte: u8) bool {
        return byte >= 0x20 and byte != 0x7f;
    }

    pub fn deleteApiKeyByte(self: *Self) bool {
        if (!self.apiKeyEntryActive()) return false;
        if (self.api_key_input.items.len > 0) _ = self.api_key_input.pop();
        return true;
    }

    pub fn beginApiKeySave(self: *Self, alloc: Allocator) ApiKeySaveStart {
        return self.beginApiKeySaveWithDeps(alloc, .{
            .ctx = self,
            .target = self.api_key_target,
            .validator = self.api_key_validator,
            .store = storeRuntimeSecret,
            .store_gemini = storeGeminiSecret,
            .loader = loadRuntimeCredentialSource,
        });
    }

    fn beginApiKeySaveWithDeps(self: *Self, alloc: Allocator, deps: ApiKeySaveDeps) ApiKeySaveStart {
        if (!self.apiKeyEntryActive() or self.api_key_input.items.len == 0) return .empty;

        const key = self.api_key_input;
        self.api_key_input = .empty;

        const returns_to_root = self.api_key_returns_to_root;
        const target = deps.target;
        const action: AcquisitionAction = if (target == .google) .gemini_api_key else .setup;
        self.exitApiKeyStage(alloc, .saved);
        if (returns_to_root) self.activatePicker() else self.picker_active = false;
        if (!returns_to_root or self.picker_include_skip) {
            self.picker_stage = .root;
            self.picker_selection = if (returns_to_root) .{ .action = action } else null;
        } else {
            self.picker_stage = .connections;
            self.picker_selection = .{ .action = action };
        }

        return if (self.api_key_save.start(alloc, key, deps)) .started else .busy;
    }

    pub fn apiKeySaveInFlight(self: *const Self) bool {
        return self.api_key_save.isSaving();
    }

    pub fn takeApiKeySaveResult(self: *Self, alloc: Allocator) ?ApiKeySaveResult {
        var outcome = self.api_key_save.take(alloc) orelse return null;
        return switch (outcome) {
            .gateway_refused => .gateway_refused,
            .gateway_unavailable => .gateway_unavailable,
            .store_failed => .store_failed,
            .reload_failed => .reload_failed,
            .gemini_store_failed => .gemini_store_failed,
            .gemini_reload_failed => .gemini_reload_failed,
            .loaded => |*credential| blk: {
                var owned = credential.*;
                outcome = .reload_failed;
                defer owned.deinit(alloc);
                break :blk .{ .saved = self.adoptCredential(alloc, &owned) };
            },
            .gemini_loaded => |*credential| blk: {
                var owned = credential.*;
                outcome = .gemini_reload_failed;
                defer owned.deinit(alloc);
                break :blk .{ .gemini_saved = self.adoptCredential(alloc, &owned) };
            },
        };
    }

    pub fn popPickerStage(self: *Self, alloc: Allocator) bool {
        if (!self.picker_active) return false;
        const stage = self.picker_stage;
        if (stage == .root) {
            self.closePicker(alloc);
            return true;
        }
        if (stage == .provider) {
            self.picker_stage = .root;
            self.picker_selection = .{ .action = .switch_provider };
            return true;
        }
        if (stage == .connections) {
            self.picker_stage = .root;
            self.picker_selection = .{ .action = .connections };
            return true;
        }

        if (stage == .sign_in) {
            const returns_to_root = self.sign_in_returns_to_root;
            self.dropTeamSignIn(alloc, self.cancelSignIn(alloc));
            self.clearSignInCodeInput(alloc, .cancel);
            self.sign_in_returns_to_root = false;
            if (!returns_to_root) {
                self.picker_active = false;
                self.picker_stage = .root;
                self.picker_selection = null;
                return true;
            }
            if (!self.picker_include_skip) {
                self.clearTeamSelection(alloc);
                self.picker_stage = .connections;
                self.picker_selection = .{ .action = switch (self.sign_in_source) {
                    .chatgpt_subscription => .chatgpt_login,
                    .grok_subscription => .grok_login,
                    .google_subscription => .google_login,
                    else => .login,
                } };
                return true;
            }
        }

        if (stage == .api_key) {
            const returns_to_root = self.api_key_returns_to_root;
            const target = self.api_key_target;
            const action: AcquisitionAction = if (target == .google) .gemini_api_key else .setup;
            self.exitApiKeyStage(alloc, .cancel);
            if (!returns_to_root) {
                self.picker_active = false;
                self.picker_stage = .root;
                self.picker_selection = null;
                return true;
            }
            if (!self.picker_include_skip) {
                self.clearTeamSelection(alloc);
                self.picker_stage = .connections;
                self.picker_selection = .{ .action = action };
                return true;
            }
            self.clearTeamSelection(alloc);
            self.picker_stage = .root;
            self.picker_selection = .{ .action = action };
            return true;
        }

        self.clearTeamSelection(alloc);
        self.picker_stage = .root;
        self.picker_selection = .{ .action = switch (stage) {
            .root => unreachable,
            .connections => unreachable,
            .provider => unreachable,
            .sign_in => if (self.sign_in_source == .chatgpt_subscription)
                .chatgpt_login
            else if (self.sign_in_source == .grok_subscription)
                .grok_login
            else if (self.sign_in_source == .google_subscription)
                .google_login
            else
                .login,
            .api_key => unreachable,
            .change_team => .change_team,
            .switch_credential => .switch_credential,
        } };
        return true;
    }

    pub fn closePicker(self: *Self, alloc: Allocator) void {
        self.exitSignInStage(alloc);
        self.exitApiKeyStage(alloc, .screen_replacement);
        self.clearTeamSelection(alloc);
        self.picker_active = false;
        self.picker_stage = .root;
    }

    pub fn takePickerChoice(self: *Self, alloc: Allocator) ?Choice {
        if (!self.picker_active) return null;
        if (self.picker_stage == .sign_in or self.picker_stage == .api_key) return null;
        const choice = self.picker_selection;
        const selected = choice orelse return null;
        if (!self.pickerView().choiceEnabled(selected)) return null;

        switch (self.picker_stage) {
            .sign_in, .api_key => unreachable,
            .connections => switch (selected) {
                .action => |action| switch (action) {
                    .login, .chatgpt_login, .grok_login, .google_login => self.closePicker(alloc),
                    .gemini_api_key, .setup => {},
                    .connections,
                    .change_team,
                    .switch_credential,
                    .switch_provider,
                    .automatic,
                    => unreachable,
                },
                .provider, .source, .team => unreachable,
            },
            .provider => switch (selected) {
                .provider => self.closePicker(alloc),
                .source, .action, .team => unreachable,
            },
            .root => switch (selected) {
                .provider => unreachable,
                .source => self.closePicker(alloc),
                .action => |action| switch (action) {
                    .connections => {
                        self.openConnectionPicker(alloc);
                        return null;
                    },
                    .change_team => {},
                    .switch_provider => {},
                    .switch_credential => {
                        self.openSwitchCredentialPicker(alloc);
                        return null;
                    },
                    .gemini_api_key, .setup => {},
                    .automatic => unreachable,
                    .login, .chatgpt_login, .grok_login, .google_login => self.closePicker(alloc),
                },
                .team => unreachable,
            },
            .change_team => switch (selected) {
                .team => {},
                .provider, .source, .action => unreachable,
            },
            .switch_credential => switch (selected) {
                .source => self.closePicker(alloc),
                .action => |action| std.debug.assert(action == .automatic),
                .provider, .team => unreachable,
            },
        }
        return choice;
    }

    fn cancelSignIn(self: *Self, alloc: Allocator) bool {
        const cancelled = self.sign_in_flow.cancel(alloc);
        self.revokeDiscardedSignIn(alloc, .now);
        return cancelled;
    }

    fn revokeDiscardedSignIn(self: *Self, alloc: Allocator, when: enum { now, keep_only }) void {
        var discarded = self.sign_in_flow.takeDiscarded() orelse return;
        defer discarded.deinit(alloc);
        if (comptime host_target.is_wasm) return;
        const source = self.sign_in_source;
        const target = (RemoteRevocation.ofDiscardedSignIn(source, discarded) catch null) orelse {
            debug_trace.logf("auth", "dropped sign-in tokens not revoked source={t} reason=unrevocable", .{source});
            return;
        };
        switch (when) {
            .now => {
                const kept = pending_revocation.keep(alloc, target.keptSource(), target.keptTokens());
                debug_trace.logf("auth", "dropped sign-in tokens to revoke source={t} kept={} when={t}", .{ source, kept != null, when });
                _ = self.startRemoteRevocation(target, kept, true);
            },
            .keep_only => {
                const kept = pending_revocation.keepUnleased(alloc, target.keptSource(), target.keptTokens());
                debug_trace.logf("auth", "dropped sign-in tokens to revoke source={t} kept={} when={t}", .{ source, kept, when });
                var owned = target;
                owned.deinit();
            },
        }
    }

    fn exitSignInStage(self: *Self, alloc: Allocator) void {
        if (self.picker_stage != .sign_in) return;
        self.dropTeamSignIn(alloc, self.cancelSignIn(alloc));
        self.clearSignInCodeInput(alloc, .screen_replacement);
        self.sign_in_returns_to_root = false;
    }

    fn clearSignInCodeInput(self: *Self, alloc: Allocator, reason: ManualCodeClearReason) void {
        const byte_count = self.sign_in_code_input.items.len;
        self.sign_in_code_visible = false;
        if (self.sign_in_code_input.capacity > 0) {
            secret.zeroAndFree(alloc, self.sign_in_code_input.allocatedSlice());
            self.sign_in_code_input = .empty;
        }
        if (byte_count > 0) {
            debug_trace.logf(
                "auth",
                "authorization code entry cleared reason={s} bytes={d}",
                .{ @tagName(reason), byte_count },
            );
        }
    }

    pub fn loadedTeamSelection(self: *Self) ?*login_flow.TeamSelection {
        return if (self.team_selection) |*selection| selection else null;
    }

    pub fn adoptCredential(self: *Self, alloc: Allocator, credential: *credentials.Credential) bool {
        return self.adoptPreparedCredential(alloc, credential) != .none;
    }

    pub fn adoptPreparedCredential(
        self: *Self,
        alloc: Allocator,
        credential: *credentials.Credential,
    ) auth_transition.CredentialChange {
        const change = self.preparedCredentialChange(credential.*);
        if (change == .authority) _ = self.cancelProviderPreparation();
        self.cancelPromptCredentialRefresh();
        const source = credential.source;
        if (self.selected_credential) |*selected| selected.deinit(alloc);

        self.selected_credential = credential.*;
        self.credential_failure = null;
        credential.token = &.{};
        credential.account_id = null;
        credential.team_id = null;
        credential.team_slug = null;
        self.source_inventory.insert(source);
        self.unavailable_sources.remove(source);
        if (source == .fx_login) self.fx_login_session_available = true;
        if (source == .stored_key) self.stored_key_status = .not_attempted;
        return change;
    }

    pub fn preparedCredentialChange(
        self: *const Self,
        credential: credentials.Credential,
    ) auth_transition.CredentialChange {
        return if (self.selected_credential) |selected|
            auth_transition.decideCredentialChange(
                credentialAuthorityFacts(selected),
                credentialAuthorityFacts(credential),
                !std.mem.eql(u8, selected.token, credential.token) or
                    selected.refresh_after_ms != credential.refresh_after_ms,
            )
        else
            .authority;
    }

    fn selectSourceWithLoader(
        self: *Self,
        alloc: Allocator,
        source: credentials.Source,
        ctx: ?*anyopaque,
        loader: CredentialLoaderFn,
    ) !?bool {
        var credential = (try loader(ctx, alloc, source)) orelse return null;
        defer credential.deinit(alloc);
        if (credential.source != source) return error.CredentialSourceMismatch;
        return self.adoptCredential(alloc, &credential);
    }

    pub fn selectSource(self: *Self, alloc: Allocator, source: credentials.Source) !?bool {
        return self.selectSourceWithLoader(alloc, source, self, loadRuntimeCredentialSource);
    }

    pub fn selectForProvider(
        self: *Self,
        alloc: Allocator,
        provider: model_provider.ProviderId,
        preferred: ?credentials.Source,
    ) Allocator.Error!ProviderCredentialSelection {
        if (self.auth_mode == .host_managed or
            (provider != .configured and model_provider.authorizesCredential(provider, self.credentialSource()))) return .unchanged;

        var resolution = credentials.resolveForProvider(
            alloc,
            self.oauth_transport,
            self.secret_store,
            .stored,
            provider,
            preferred,
        ) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            return .{ .failed = .{
                .source = requestedSource(provider, preferred) orelse .fx_login,
                .err = err,
            } };
        };
        defer if (resolution.credential) |*credential| credential.deinit(alloc);
        if (resolution.credential) |*credential| {
            return if (self.adoptCredential(alloc, credential)) .selected else .unchanged;
        }
        if (resolution.failure) |failure| return .{ .failed = failure };
        return .missing;
    }

    pub fn beginPromptCredentialRefresh(self: *Self) PromptCredentialRefreshStart {
        if (comptime host_target.is_wasm) return .not_needed;
        if (self.auth_mode == .host_managed) return .not_needed;
        self.freeFinishedPromptRefreshes();
        if (self.prompt_credential_refresh_task != null) return .pending;
        const credential = self.selected_credential orelse return .not_needed;
        if (!credentials.sourceRefreshable(credential.source)) return .not_needed;
        self.prompt_credential_refresh_task = PromptCredentialRefreshTask.start(
            self.oauth_transport,
            credential.source,
            credential.accountId(),
        ) catch |err| {
            debug_trace.logf("auth", "prompt credential refresh task unavailable err={s}", .{@errorName(err)});
            return .failed;
        };
        return .started;
    }

    pub fn pollPromptCredentialRefresh(self: *Self) PromptCredentialRefreshPoll {
        const task = self.prompt_credential_refresh_task orelse return .idle;
        if (!task.poll()) return .pending;
        self.prompt_credential_refresh_task = null;
        return task.takeResult();
    }

    pub fn cancelPromptCredentialRefresh(self: *Self) void {
        const task = self.prompt_credential_refresh_task orelse return;
        self.prompt_credential_refresh_task = null;
        self.freeFinishedPromptRefreshes();
        if (task.poll()) return task.deinit();
        self.abandoned_prompt_refreshes.append(std.heap.c_allocator, task) catch {
            debug_trace.logf("auth", "prompt credential refresh awaited reason=no_memory_to_keep_it", .{});
            return task.deinit();
        };
        debug_trace.logf("auth", "prompt credential refresh left running reason=prompt_cancelled", .{});
    }

    fn freeFinishedPromptRefreshes(self: *Self) void {
        var i: usize = 0;
        while (i < self.abandoned_prompt_refreshes.items.len) {
            const task = self.abandoned_prompt_refreshes.items[i];
            if (!task.poll()) {
                i += 1;
                continue;
            }
            _ = self.abandoned_prompt_refreshes.swapRemove(i);
            task.deinit();
        }
    }

    pub fn leavePromptRefreshesForExit(self: *Self) void {
        if (self.prompt_credential_refresh_task) |task| task.leaveForExit();
        self.prompt_credential_refresh_task = null;
        for (self.abandoned_prompt_refreshes.items) |task| task.leaveForExit();
        self.abandoned_prompt_refreshes.deinit(std.heap.c_allocator);
        self.abandoned_prompt_refreshes = .empty;
    }

    pub fn beginRemoteRevocation(self: *Self, target: RemoteRevocation, kept: ?pending_revocation.Lease) bool {
        return self.startRemoteRevocation(target, kept, false);
    }

    fn startRemoteRevocation(self: *Self, target: RemoteRevocation, kept: ?pending_revocation.Lease, quiet: bool) bool {
        var owned = target;
        if (comptime builtin.single_threaded) {
            owned.abandon(kept);
            return false;
        }
        self.remote_revocation_tasks.ensureUnusedCapacity(std.heap.c_allocator, 1) catch {
            owned.abandon(kept);
            return false;
        };
        const task = RemoteRevocationTask.start(self.oauth_transport, owned, kept, quiet) catch |err| {
            debug_trace.logf("auth", "remote revocation task unavailable source={t} err={s}", .{ owned.source(), @errorName(err) });
            owned.abandon(kept);
            return false;
        };
        self.remote_revocation_tasks.appendAssumeCapacity(task);
        return true;
    }

    pub fn beginKeptSignOutRetry(self: *Self) void {
        if (comptime builtin.single_threaded) return;
        if (self.kept_sign_out_retry_task != null or self.authMode() == .host_managed) return;
        self.kept_sign_out_retry_task = KeptSignOutRetryTask.start(self.oauth_transport) catch |err| blk: {
            debug_trace.logf("auth", "kept sign-out retry unavailable err={s}", .{@errorName(err)});
            break :blk null;
        };
    }

    pub fn takeKeptSignOutsDropped(self: *Self) u32 {
        const task = self.kept_sign_out_retry_task orelse return 0;
        return task.takeDropped();
    }

    pub fn takeRemoteRevocation(self: *Self) ?RemoteRevocationOutcome {
        for (self.remote_revocation_tasks.items, 0..) |task, index| {
            if (!task.done.isSet()) continue;
            _ = self.remote_revocation_tasks.swapRemove(index);
            return task.finish();
        }
        return null;
    }

    pub fn beginStartupCredentialLoad(self: *Self, request: StartupCredentialRequest) bool {
        if (comptime builtin.single_threaded) return false;
        std.debug.assert(self.startup_credential_task == null);
        self.startup_credential_task = StartupCredentialTask.start(self.secret_store, request) catch |err| {
            debug_trace.logf("auth", "startup credential worker unavailable err={s}", .{@errorName(err)});
            return false;
        };
        return true;
    }

    pub fn deferStartupSourceInventory(self: *Self) void {
        self.startup_inventory_deferred = true;
    }

    pub fn takeDeferredStartupSourceInventory(self: *Self) bool {
        const deferred = self.startup_inventory_deferred;
        self.startup_inventory_deferred = false;
        return deferred;
    }

    pub fn startupCredentialPending(self: *const Self) bool {
        return self.startup_credential_task != null;
    }

    pub fn takeStartupCredentialLoad(self: *Self) ?StartupCredentialOutcome {
        const task = self.startup_credential_task orelse return null;
        if (!task.done.load(.acquire)) return null;
        self.startup_credential_task = null;
        return task.takeOutcome();
    }

    pub fn refreshSelectedCredentialIfNeeded(
        self: *Self,
        alloc: Allocator,
    ) !auth_transition.CredentialChange {
        const source = self.credentialSource() orelse return .none;
        if (!credentials.sourceRefreshable(source)) return .none;

        const loaded = (try credentials.loadSource(alloc, self.oauth_transport, self.secret_store, source)) orelse {
            if (self.credentialNeedsRefresh()) return error.CredentialRefreshUnavailable;
            return .none;
        };
        var credential = loaded;
        defer credential.deinit(alloc);
        return self.adoptPreparedCredential(alloc, &credential);
    }

    pub fn reselectByPrecedence(self: *Self, alloc: Allocator) !bool {
        return self.reselectByPrecedenceWithDeps(alloc, self, probeCredentialSource, loadRuntimeCredentialSource);
    }

    fn reselectByPrecedenceWithDeps(
        self: *Self,
        alloc: Allocator,
        ctx: ?*anyopaque,
        probe: SourceProbeFn,
        loader: CredentialLoaderFn,
    ) !bool {
        const previous = self.credentialSource();
        if (self.selected_credential) |*credential| credential.deinit(alloc);
        self.selected_credential = null;
        self.credential_failure = null;

        try self.refreshSourceInventoryWithProbe(alloc, ctx, probe);
        for (credential_source_order) |source| {
            if (!isGatewayCredentialSource(source)) continue;
            if (!self.source_inventory.contains(source)) continue;
            if (try self.selectSourceWithLoader(alloc, source, ctx, loader) != null) {
                return self.credentialSource() != previous;
            }
            self.source_inventory.remove(source);
        }
        self.onboarding_skipped = false;
        return previous != null;
    }

    pub fn reconcileAfterChatGptLogout(self: *Self, alloc: Allocator) !bool {
        const was_available = self.source_inventory.contains(.chatgpt_subscription);
        const was_active = self.credentialSource() == .chatgpt_subscription;
        if (was_active) {
            if (self.selected_credential) |*credential| credential.deinit(alloc);
            self.selected_credential = null;
            self.credential_failure = null;
        }
        try self.refreshSourceInventory(alloc);
        return was_active or was_available;
    }

    pub fn reconcileAfterGrokLogout(self: *Self, alloc: Allocator) !bool {
        const was_available = self.source_inventory.contains(.grok_subscription);
        const was_active = self.credentialSource() == .grok_subscription;
        if (was_active) {
            if (self.selected_credential) |*credential| credential.deinit(alloc);
            self.selected_credential = null;
            self.credential_failure = null;
        }
        try self.refreshSourceInventory(alloc);
        return was_active or was_available;
    }

    pub fn reconcileAfterGoogleLogout(self: *Self, alloc: Allocator) !bool {
        const was_available = self.source_inventory.contains(.gemini_api_key) or
            self.source_inventory.contains(.google_subscription);
        const was_active = self.credentialSource() == .gemini_api_key or
            self.credentialSource() == .google_subscription;
        if (was_active) {
            if (self.selected_credential) |*credential| credential.deinit(alloc);
            self.selected_credential = null;
            self.credential_failure = null;
        }
        try self.refreshSourceInventory(alloc);
        return was_active or was_available;
    }

    pub fn reconcileAfterFxLoginLogout(self: *Self, alloc: Allocator) !bool {
        return self.reconcileAfterFxLoginLogoutWithDeps(
            alloc,
            self,
            probeCredentialSource,
            loadRuntimeCredentialSource,
        );
    }

    fn reconcileAfterFxLoginLogoutWithDeps(
        self: *Self,
        alloc: Allocator,
        ctx: ?*anyopaque,
        probe: SourceProbeFn,
        loader: CredentialLoaderFn,
    ) !bool {
        const login_was_active = self.credentialSource() == .fx_login;
        if (login_was_active) {
            if (self.selected_credential) |*credential| credential.deinit(alloc);
            self.selected_credential = null;
            self.credential_failure = null;
        }

        try self.refreshSourceInventoryWithProbe(alloc, ctx, probe);
        if (!login_was_active) return false;

        for (credential_source_order) |source| {
            if (!isGatewayCredentialSource(source)) continue;
            if (!self.source_inventory.contains(source)) continue;
            if (try self.selectSourceWithLoader(alloc, source, ctx, loader) != null) return true;
            self.source_inventory.remove(source);
        }

        self.onboarding_skipped = false;
        return true;
    }

    fn currentTeamChoice(self: *const Self) ?Choice {
        const picker = self.pickerView();
        for (picker.teams, 0..) |_, index| {
            if (picker.teamIsCurrent(index)) return .{ .team = index };
        }
        return null;
    }

    fn defaultTeamChoice(self: *const Self) ?Choice {
        const teams = self.pickerView().teams;
        if (teams.len == 0) return null;
        const saved: ?usize = if (self.currentTeamChoice()) |choice| choice.team else null;
        return .{ .team = team_readiness.defaultIndex(teams, saved) };
    }

    fn clearTeamSelection(self: *Self, alloc: Allocator) void {
        if (self.provider_preparation) |task| {
            if (task.input.intent == .team) task.requestCancel();
        }
        if (self.team_selection) |*selection| selection.deinit(alloc);
        self.team_selection = null;
        self.team_query.clearRetainingCapacity();
    }

    fn resetTeamPickerSelection(self: *Self) void {
        self.picker_selection = if (self.team_query.items.len == 0)
            self.defaultTeamChoice() orelse self.pickerView().choiceAt(0)
        else
            self.pickerView().choiceAt(0);
    }

    fn exitApiKeyStage(self: *Self, alloc: Allocator, reason: ApiKeyExitReason) void {
        self.api_key_inline = false;
        const byte_count = self.api_key_input.items.len;
        if (self.api_key_input.capacity > 0) {
            const allocated = self.api_key_input.allocatedSlice();
            secret.zeroAndFree(alloc, allocated);
            self.api_key_input = .empty;
        }
        self.api_key_returns_to_root = false;
        self.api_key_target = .gateway;
        if (byte_count > 0) {
            debug_trace.logf(
                "auth",
                "api key entry cleared reason={s} bytes={d}",
                .{ @tagName(reason), byte_count },
            );
        }
    }
};

fn probeCredentialSource(raw_context: ?*anyopaque, _: Allocator, source: credentials.Source) !bool {
    const self: *Runtime = @ptrCast(@alignCast(raw_context.?));
    if (self.auth_mode == .host_managed) return false;
    return switch (credentials.sourcePresence(self.secret_store, source)) {
        .present => true,
        .missing => false,
        .unavailable => error.CredentialStorageUnavailable,
    };
}

fn loadCredentialSource(_: ?*anyopaque, alloc: Allocator, source: credentials.Source) !?credentials.Credential {
    return credentials.loadSource(
        alloc,
        oauth_transport.unavailable_provider,
        host.unavailable_secret_store,
        source,
    );
}

fn loadRuntimeCredentialSource(raw: ?*anyopaque, alloc: Allocator, source: credentials.Source) !?credentials.Credential {
    const self: *Runtime = @ptrCast(@alignCast(raw.?));
    return credentials.loadSource(alloc, self.oauth_transport, self.secret_store, source) catch |err| switch (err) {
        error.OutOfMemory => err,
        else => {
            debug_trace.logf("auth", "credential load failed source={t} err={s}", .{ source, @errorName(err) });
            return null;
        },
    };
}

fn storeRuntimeSecret(raw: ?*anyopaque, alloc: Allocator, value: []const u8) !void {
    const self: *Runtime = @ptrCast(@alignCast(raw.?));
    return self.secret_store.store(alloc, value);
}

fn storeGeminiSecret(_: ?*anyopaque, alloc: Allocator, value: []const u8) !void {
    return gemini_api_key.save(alloc, value);
}

fn storeUnavailableSecret(_: ?*anyopaque, _: Allocator, _: []const u8) !void {
    return error.StoredKeyWriteFailed;
}

fn displayTeam(credential: credentials.Credential) ?[]const u8 {
    return types.displayGatewayTeam(credential.team_slug, credential.team_id);
}

fn takeDisplayTeam(alloc: Allocator, credential: *credentials.Credential) ?[]u8 {
    const shown = displayTeam(credential.*) orelse return null;
    if (credential.team_slug) |slug| if (slug.ptr == shown.ptr) {
        credential.team_slug = null;
        if (credential.team_id) |id| alloc.free(id);
        credential.team_id = null;
        return slug;
    };
    const id = credential.team_id.?;
    credential.team_id = null;
    return id;
}

fn gatewaySourceCount(sources: SourceSet) usize {
    var count: usize = 0;
    for (credential_source_order) |source| {
        if (!isGatewayCredentialSource(source) or !sources.contains(source)) continue;
        count += 1;
    }
    return count;
}

fn gatewaySourceAtIndex(sources: SourceSet, wanted_index: usize) ?credentials.Source {
    var index: usize = 0;
    for (credential_source_order) |source| {
        if (!isGatewayCredentialSource(source) or !sources.contains(source)) continue;
        if (index == wanted_index) return source;
        index += 1;
    }
    return null;
}

fn credentialAuthorityFacts(credential: credentials.Credential) auth_transition.CredentialAuthorityFacts {
    return .{
        .provider = switch (credential.source) {
            .chatgpt_subscription => .codex,
            .grok_subscription => .grok,
            .gemini_api_key, .google_subscription => .google,
            else => .gateway,
        },
        .source = credential.source,
        .account_id = credential.accountId(),
        .team = credential.gatewayTeam(),
    };
}

const RevocationTestTransport = struct {
    accept: bool,
    calls: std.atomic.Value(usize) = .init(0),

    fn provider(self: *RevocationTestTransport) oauth_transport.Provider {
        return .{ .context = self, .execute_fn = execute };
    }

    fn execute(raw: ?*anyopaque, alloc: Allocator, _: oauth_transport.Request) !oauth_transport.Response {
        const self: *RevocationTestTransport = @ptrCast(@alignCast(raw.?));
        _ = self.calls.fetchAdd(1, .seq_cst);
        if (!self.accept) return error.OAuthRequestFailed;
        return .{ .disposition = .accepted, .body = try alloc.dupe(u8, "{}") };
    }
};

const LateEndpointlessIssuer = struct {
    shutdown_started_ms: std.atomic.Value(i64) = .init(not_shut_down_ms),

    const not_shut_down_ms: i64 = std.math.maxInt(i64);
    const answer_after_grace_ms: i64 = 500;

    fn provider(self: *LateEndpointlessIssuer) oauth_transport.Provider {
        return .{ .context = self, .execute_fn = execute };
    }

    fn execute(raw: ?*anyopaque, alloc: Allocator, _: oauth_transport.Request) !oauth_transport.Response {
        const self: *LateEndpointlessIssuer = @ptrCast(@alignCast(raw.?));
        while (io_mod.milliTimestamp() < self.shutdown_started_ms.load(.seq_cst) +| (remote_revocation_shutdown_grace_ms + answer_after_grace_ms)) {
            std.Thread.yield() catch {};
        }
        return .{ .disposition = .accepted, .body = try alloc.dupe(u8,
            \\{"issuer":"https://vercel.test","device_authorization_endpoint":"https://vercel.test/device","token_endpoint":"https://vercel.test/token"}
        ) };
    }
};

const HeldRefreshTransport = struct {
    token_request_seen: std.atomic.Value(bool) = .init(false),
    token_request_cancellable: std.atomic.Value(bool) = .init(false),
    release: std.atomic.Value(bool) = .init(false),

    fn provider(self: *HeldRefreshTransport) oauth_transport.Provider {
        return .{ .context = self, .execute_fn = execute };
    }

    fn execute(raw: ?*anyopaque, alloc: Allocator, request: oauth_transport.Request) !oauth_transport.Response {
        const self: *HeldRefreshTransport = @ptrCast(@alignCast(raw.?));
        if (request.method == .get) return .{
            .disposition = .accepted,
            .body = try alloc.dupe(u8, "{\"issuer\":\"https://vercel.com\",\"device_authorization_endpoint\":\"https://vercel.com/oauth/device\",\"token_endpoint\":\"https://vercel.com/oauth/token\"}"),
        };
        self.token_request_cancellable.store(request.cancel_flag != null, .seq_cst);
        self.token_request_seen.store(true, .seq_cst);
        while (!self.release.load(.seq_cst)) {
            if (request.cancel_flag) |flag| if (flag.load(.seq_cst)) return error.Cancelled;
            std.Thread.yield() catch {};
        }
        return .{
            .disposition = .accepted,
            .body = try alloc.dupe(u8, "{\"access_token\":\"renewed-token\",\"refresh_token\":\"renewed-refresh\",\"expires_in\":3600,\"scope\":\"openid offline_access\",\"token_type\":\"Bearer\"}"),
        };
    }
};

const PreparationTestCredits = struct {
    entered: std.atomic.Value(bool) = .init(false),
    release: std.atomic.Value(bool) = .init(false),
    cancelled: std.atomic.Value(bool) = .init(false),
    remaining: ?[]const u8 = null,
    no_token_pass: bool = false,

    fn provider(self: *PreparationTestCredits) gateway_provider.CreditsProvider {
        return .{ .context = self, .fetch_fn = fetch };
    }

    fn fetch(raw: ?*anyopaque, alloc: Allocator, input: gateway_provider.CreditsLookupInput) output_contracts.CreditsSnapshot {
        const self: *PreparationTestCredits = @ptrCast(@alignCast(raw.?));
        self.entered.store(true, .release);
        while (!self.release.load(.acquire)) {
            if (input.cancel_flag) |flag| {
                if (flag.load(.seq_cst)) {
                    self.cancelled.store(true, .release);
                    return .{ .err_message = alloc.dupe(u8, "cancelled") catch null };
                }
            }
            std.Thread.yield() catch {};
        }
        if (self.no_token_pass) return .{ .no_token_pass = true };
        return .{
            .token_pass = .{
                .remaining = if (self.remaining) |value| alloc.dupe(u8, value) catch null else null,
            },
        };
    }
};
