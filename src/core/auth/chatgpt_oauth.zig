const std = @import("std");
const text_utils = @import("../shared/text_utils.zig");
const jwt_claims = @import("jwt_claims.zig");
const credentials = @import("credentials.zig");
const browser_callback = @import("browser_callback.zig");
const chatgpt_session = @import("chatgpt_session.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const host = @import("../hosts/host.zig");
const host_target = @import("../hosts/target.zig");
const io_mod = @import("../shared/io.zig");
const login_flow = @import("login_flow.zig");
const oauth = @import("oauth.zig");
const oauth_transport = @import("oauth_transport.zig");
const secret = @import("secret.zig");
const subscription_logout = @import("subscription_logout.zig");
const types = @import("../shared/types.zig");
const terminal_hangup = @import("../shared/terminal_hangup.zig");

const Allocator = std.mem.Allocator;
const FormBody = oauth.FormBody;
const isLoopbackHttpUrl = oauth.isLoopbackHttpUrl;
const pkceChallengeAlloc = oauth.pkceChallengeAlloc;
const randomUrlSafeSecret = oauth.randomUrlSafeSecret;

pub const client_id = "app_EMoamEEZ73f0CkXaXp7hrann";
pub const token_url = "https://auth.openai.com/oauth/token";
pub const issuer_url = "https://auth.openai.com";
const revoke_url = "https://auth.openai.com/oauth/revoke";
const e2e_token_url_env = "FX_TEST_CHATGPT_TOKEN_URL";
const e2e_issuer_url_env = "FX_TEST_CHATGPT_ISSUER_URL";
const e2e_revoke_url_env = "FX_TEST_CHATGPT_REVOKE_URL";
const jwt_auth_claim = "https://api.openai.com/auth";
const browser_scope = "openid profile email offline_access api.connectors.read api.connectors.invoke";
const browser_callback_ports = [_]u16{ 1455, 1457 };
const browser_login_timeout_seconds: i64 = 5 * 60;

pub const RefreshMode = union(enum) {
    if_needed,
    force,
    stored,
    replace_rejected: []const u8,
};

pub const Access = struct {
    access_token: []u8,
    account_id: []u8,
    refresh_after_ms: i64,

    pub fn deinit(self: *Access, alloc: Allocator) void {
        secret.zeroAndFree(alloc, self.access_token);
        alloc.free(self.account_id);
        self.* = undefined;
    }
};

const TokenSet = oauth.BrowserTokenSet;

const BrowserLoginContext = struct {
    listener: std.Io.net.Server,
    redirect_uri: []u8,
    code_verifier: []u8,
    state: []u8,
    pending_callback: ?browser_callback.Accepted(BrowserCallback) = null,

    fn deinit(self: *BrowserLoginContext, alloc: Allocator) void {
        self.finishCallback(alloc, false);
        self.listener.deinit(io_mod.getIo());
        alloc.free(self.redirect_uri);
        secret.zeroAndFree(alloc, self.code_verifier);
        secret.zeroAndFree(alloc, self.state);
        self.* = undefined;
    }

    fn finishCallback(self: *BrowserLoginContext, alloc: Allocator, saved: bool) void {
        var callback = self.pending_callback orelse return;
        self.pending_callback = null;
        defer callback.deinit();
        defer callback.callback.deinit(alloc);
        callback.respond(if (saved) .ok else .failed) catch |err| {
            debug_trace.logf("auth", "Codex completion response failed err={s}", .{@errorName(err)});
        };
    }
};

const PreparedBrowserLogin = struct {
    prepared: login_flow.PreparedLogin,
    context: *BrowserLoginContext,
};

pub fn startSignIn(
    runtime: *login_flow.SignInRuntime,
    alloc: Allocator,
    transport: oauth_transport.Provider,
) !bool {
    try credentials.requireSignInStorage(.chatgpt_subscription);
    const browser = try prepareBrowserSignIn(alloc);
    return runtime.startPrepared(
        alloc,
        browser.prepared,
        .{
            .ctx = browser.context,
            .deinit_ctx = deinitBrowserLoginContext,
            .oauth_transport = transport,
            .poll = .{
                .ctx = browser.context,
                .poll_device_token = pollBrowserToken,
            },
            .complete = completeSignIn,
            .save = saveSignIn,
            .finish = finishSignIn,
        },
    );
}

fn prepareBrowserSignIn(alloc: Allocator) !PreparedBrowserLogin {
    const configured_issuer = try configuredEndpoint(alloc, e2e_issuer_url_env, issuer_url);
    defer alloc.free(configured_issuer);
    const configured_token_endpoint = try configuredEndpoint(alloc, e2e_token_url_env, token_url);
    var token_endpoint_owned = true;
    errdefer if (token_endpoint_owned) alloc.free(configured_token_endpoint);

    var listener = try bindBrowserCallback(io_mod.getenv(e2e_issuer_url_env) != null);
    var listener_owned = true;
    errdefer if (listener_owned) listener.deinit(io_mod.getIo());
    const callback_port = listener.socket.address.getPort();
    const redirect_uri = try alloc.print(
        "http://localhost:{d}/auth/callback",
        .{callback_port},
    );
    errdefer alloc.free(redirect_uri);
    const code_verifier = try randomUrlSafeSecret(alloc);
    errdefer secret.zeroAndFree(alloc, code_verifier);
    const state = try randomUrlSafeSecret(alloc);
    errdefer secret.zeroAndFree(alloc, state);
    const code_challenge = try pkceChallengeAlloc(alloc, code_verifier);
    defer alloc.free(code_challenge);
    const authorization_url = try buildBrowserAuthorizationUrl(
        alloc,
        configured_issuer,
        redirect_uri,
        code_challenge,
        state,
    );
    var authorization_url_owned = true;
    errdefer if (authorization_url_owned) alloc.free(authorization_url);

    var prepared = try login_flow.prepareBrowserLogin(alloc, .{
        .issuer = configured_issuer,
        .authorization_endpoint_suffix = "/oauth/authorize",
        .token_endpoint = configured_token_endpoint,
        .verification_uri = authorization_url,
        .client_id = client_id,
        .expires_in = browser_login_timeout_seconds,
    });
    token_endpoint_owned = false;
    authorization_url_owned = false;
    errdefer prepared.deinit(alloc);

    const context = try alloc.create(BrowserLoginContext);
    errdefer alloc.destroy(context);
    context.* = .{
        .listener = listener,
        .redirect_uri = redirect_uri,
        .code_verifier = code_verifier,
        .state = state,
    };
    listener_owned = false;

    return .{
        .prepared = prepared,
        .context = context,
    };
}

fn deinitBrowserLoginContext(raw: ?*anyopaque, alloc: Allocator) void {
    const context: *BrowserLoginContext = @ptrCast(@alignCast(raw.?));
    context.deinit(alloc);
    alloc.destroy(context);
}

fn bindBrowserCallback(e2e: bool) !std.Io.net.Server {
    if (e2e) {
        var address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
        return address.listen(io_mod.getIo(), .{ .reuse_address = true });
    }
    for (browser_callback_ports) |port| {
        var address = try std.Io.net.IpAddress.parse("127.0.0.1", port);
        return address.listen(io_mod.getIo(), .{ .reuse_address = true }) catch |err| switch (err) {
            error.AddressInUse => continue,
            else => return err,
        };
    }
    return error.ChatGptOAuthCallbackPortUnavailable;
}

fn pollBrowserToken(
    raw: ?*anyopaque,
    alloc: Allocator,
    transport: oauth_transport.Provider,
    metadata: oauth.Metadata,
    _: []const u8,
    _: []const u8,
    cancel_flag: *std.atomic.Value(bool),
    deadline: std.Io.Clock.Timestamp,
) !oauth.PollResult {
    if (comptime host_target.is_wasm) return error.ChatGptOAuthUnavailable;
    if (cancel_flag.load(.seq_cst)) return error.Cancelled;
    const context: *BrowserLoginContext = @ptrCast(@alignCast(raw.?));
    var accepted = (try awaitBrowserCallback(
        alloc,
        &context.listener,
        context.state,
        cancel_flag,
    )) orelse return .pending;
    var callback_owned = true;
    defer if (callback_owned) {
        accepted.callback.deinit(alloc);
        accepted.deinit();
    };

    var token = exchangeAuthorizationCodeForRedirectWithBounds(
        alloc,
        transport,
        metadata.token_endpoint,
        accepted.callback.code,
        context.code_verifier,
        context.redirect_uri,
        cancel_flag,
        deadline,
    ) catch |err| {
        accepted.respond(.failed) catch {};
        return err;
    };
    errdefer token.deinit(alloc);

    const result = try oauth.takeBrowserPollResult(alloc, &token);
    context.pending_callback = accepted;
    callback_owned = false;
    return result;
}

const BrowserCallbackParserContext = struct {
    expected_state: []const u8,
};

fn awaitBrowserCallback(
    alloc: Allocator,
    listener: *std.Io.net.Server,
    expected_state: []const u8,
    cancel_flag: *std.atomic.Value(bool),
) !?browser_callback.Accepted(BrowserCallback) {
    var parser_context = BrowserCallbackParserContext{ .expected_state = expected_state };
    return browser_callback.await(
        BrowserCallback,
        classifyBrowserCallback,
        alloc,
        listener,
        &parser_context,
        cancel_flag,
        null,
    ) catch |err| switch (err) {
        error.OAuthCallbackListenerFailed => error.ChatGptOAuthCallbackListenerFailed,
        else => err,
    };
}

fn classifyBrowserCallback(
    raw: ?*anyopaque,
    alloc: Allocator,
    target: []const u8,
) browser_callback.ParseResult(BrowserCallback) {
    const context: *BrowserCallbackParserContext = @ptrCast(@alignCast(raw.?));
    const callback = parseBrowserCallbackTarget(alloc, target, context.expected_state) catch |err| switch (err) {
        error.InvalidChatGptOAuthCallback, error.ChatGptOAuthStateMismatch => {
            if (err == error.ChatGptOAuthStateMismatch) {
                debug_trace.logf("auth", "ChatGPT callback ignored: state belongs to another attempt", .{});
            }
            return .unrelated;
        },
        else => return .{ .failed = err },
    };
    return .{ .accepted = callback };
}

fn completeSignIn(
    _: ?*anyopaque,
    alloc: Allocator,
    _: oauth_transport.Provider,
    _: []const u8,
    _: []const u8,
    token: *oauth.TokenSet,
) !login_flow.SignInCompletion {
    const refresh_token = token.refresh_token orelse return error.ChatGptRefreshTokenMissing;
    const account_id = try extractAccountId(alloc, token.access_token);
    errdefer alloc.free(account_id);
    if (!types.validCredentialAccountId(account_id)) return error.InvalidChatGptAccessToken;
    const duration_ms = std.math.mul(i64, token.expires_in, std.time.ms_per_s) catch
        return error.InvalidChatGptOAuthResponse;
    const expires_at_ms = std.math.add(i64, io_mod.milliTimestamp(), duration_ms) catch
        return error.InvalidChatGptOAuthResponse;
    const completion: login_flow.SignInCompletion = .{ .chatgpt = .{
        .access_token = token.access_token,
        .refresh_token = refresh_token,
        .expires_at_ms = expires_at_ms,
        .account_id = account_id,
    } };
    token.access_token = &.{};
    token.refresh_token = null;
    return completion;
}

fn saveSignIn(_: ?*anyopaque, alloc: Allocator, completion: login_flow.SignInCompletion) !void {
    const session = switch (completion) {
        .chatgpt => |session| session,
        .vercel, .grok, .google => return error.InvalidSignInCompletion,
    };
    try chatgpt_session.saveNewSession(alloc, session);
}

fn finishSignIn(raw: ?*anyopaque, alloc: Allocator, saved: bool) void {
    const context: *BrowserLoginContext = @ptrCast(@alignCast(raw.?));
    context.finishCallback(alloc, saved);
}

pub fn runLogin(
    alloc: Allocator,
    transport: oauth_transport.Provider,
    url_opener: host.UrlOpener,
) !void {
    try login_flow.failIfTerminalHungUp(std.posix.STDIN_FILENO, std.posix.STDOUT_FILENO);
    var runtime: login_flow.SignInRuntime = .{};
    defer {
        _ = runtime.cancel(alloc);
        runtime.keepDiscarded(alloc, .codex);
        runtime.deinit(alloc);
    }
    if (!try startSignIn(&runtime, alloc, transport)) return error.ChatGptLoginBusy;

    const authorization_url = (try runtime.browserUrlAlloc(alloc)) orelse
        return error.ChatGptAuthorizationUrlMissing;
    defer alloc.free(authorization_url);
    try writeStdout("Open this URL to sign in with Codex:\n");
    try writeStdout(authorization_url);
    try writeStdout("\n\nWaiting for browser authorization...\n");
    if (terminal_hangup.terminalHungUp(std.posix.STDIN_FILENO)) return error.TerminalHungUp;
    if (io_mod.getenv("FX_NO_OPEN_BROWSER") == null) {
        _ = url_opener.open(alloc, authorization_url) catch false;
    }

    while (true) {
        switch (runtime.pollTransition(alloc)) {
            .none => {
                try login_flow.failIfTerminalHungUp(std.posix.STDIN_FILENO, std.posix.STDOUT_FILENO);
                try io_mod.getIo().sleep(.fromMilliseconds(50), .awake);
            },
            .succeeded => |completion| {
                var owned = completion;
                defer owned.deinit(alloc);
                return;
            },
            .failed => |err| return err,
            .cancelled => return error.Cancelled,
        }
    }
}

const sign_out = subscription_logout.Provider(chatgpt_session, .codex, revokeToken, "Codex");
pub const logout = sign_out.logout;
pub const logoutLocally = sign_out.logoutLocally;
pub const retryKeptSignOuts = sign_out.retryKeptSignOuts;

pub fn revokeToken(alloc: Allocator, transport: oauth_transport.Provider, token: []const u8) !void {
    const endpoint_url = try configuredEndpoint(alloc, e2e_revoke_url_env, revoke_url);
    defer alloc.free(endpoint_url);
    try oauth.revokeToken(alloc, transport, endpoint_url, client_id, token, .refresh_token);
}

pub fn sourceExists(alloc: Allocator) !bool {
    var session = (try chatgpt_session.load(alloc)) orelse return false;
    defer session.deinit(alloc);
    return true;
}

pub fn loadAccess(
    alloc: Allocator,
    transport: oauth_transport.Provider,
    mode: RefreshMode,
) !?Access {
    if (mode == .stored) {
        var session = (try chatgpt_session.load(alloc)) orelse return null;
        defer session.deinit(alloc);
        return takeAccess(&session);
    }

    var mutation = (try chatgpt_session.beginExistingMutation()) orelse return null;
    defer mutation.deinit();
    var session = (try mutation.load(alloc)) orelse return null;
    defer session.deinit(alloc);

    const expired = session.expired(io_mod.milliTimestamp());
    const rotate = switch (mode) {
        .if_needed, .stored => expired,
        .force => true,
        .replace_rejected => |rejected| oauth.rejectedLoginRotates(session.access_token, rejected, expired),
    };
    if (rotate) {
        try refreshSession(alloc, transport, &mutation, &session);
    } else if (mode == .replace_rejected) {
        debug_trace.logf("auth", "Codex refresh skipped reason=saved_login_replaced", .{});
    }
    return takeAccess(&session);
}

fn takeAccess(session: *chatgpt_session.Session) Access {
    const access_token = session.access_token;
    session.access_token = &.{};
    const account_id = session.account_id;
    session.account_id = &.{};
    return .{
        .access_token = access_token,
        .account_id = account_id,
        .refresh_after_ms = chatgpt_session.refreshDeadlineMs(session.expires_at_ms),
    };
}

fn refreshSession(
    alloc: Allocator,
    transport: oauth_transport.Provider,
    mutation: *chatgpt_session.Mutation,
    session: *chatgpt_session.Session,
) !void {
    try mutation.requireWritable();
    var wiping: secret.Wiping = .init(alloc);
    var body: std.Io.Writer.Allocating = .init(wiping.allocator());
    defer body.deinit();
    try body.writer.writeAll("{\"client_id\":");
    try text_utils.writeJsonCompact(client_id, &body.writer);
    try body.writer.writeAll(",\"grant_type\":\"refresh_token\",\"refresh_token\":");
    try text_utils.writeJsonCompact(session.refresh_token, &body.writer);
    try body.writer.writeByte('}');
    mutation.restamp();
    var token = requestRefreshToken(alloc, transport, body.written()) catch |err| switch (err) {
        error.CredentialRefreshRejected,
        error.InvalidChatGptOAuthResponse,
        => {
            debug_trace.logf("auth", "retiring terminal Codex session reason={s}", .{@errorName(err)});
            try retireRefreshSession(mutation);
            return error.CredentialRefreshRejected;
        },
        else => return err,
    };
    defer token.deinit(alloc);

    var replacement = refreshReplacement(alloc, &token, session.*) catch |err| {
        if (err == error.OutOfMemory) return err;
        debug_trace.logf("auth", "retiring unusable Codex refresh reason={s}", .{@errorName(err)});
        try retireRefreshSession(mutation);
        if (err == error.ChatGptAccountChanged) return err;
        return error.CredentialRefreshRejected;
    };
    errdefer replacement.deinit(alloc);
    mutation.save(alloc, replacement) catch |err| {
        debug_trace.logf("auth", "retiring Codex session after refresh save failed err={s}", .{@errorName(err)});
        retireRefreshSession(mutation) catch |cleanup_err| {
            debug_trace.logf("auth", "Codex session retirement failed err={s}", .{@errorName(cleanup_err)});
        };
        return error.CredentialRefreshPersistenceUncertain;
    };

    session.deinit(alloc);
    session.* = replacement;
    replacement.access_token = &.{};
    replacement.refresh_token = &.{};
    replacement.account_id = &.{};
}

fn refreshReplacement(
    alloc: Allocator,
    token: *RefreshTokenResponse,
    current: chatgpt_session.Session,
) !chatgpt_session.Session {
    const account_id = try extractAccountId(alloc, token.access_token);
    errdefer alloc.free(account_id);
    if (!std.mem.eql(u8, account_id, current.account_id)) {
        return error.ChatGptAccountChanged;
    }
    const refresh_token = if (token.refresh_token) |rotated| blk: {
        token.refresh_token = null;
        break :blk rotated;
    } else try alloc.dupe(u8, current.refresh_token);
    errdefer secret.zeroAndFree(alloc, refresh_token);
    const expires_at_ms = if (token.expires_in) |expires_in| blk: {
        const duration_ms = std.math.mul(i64, expires_in, std.time.ms_per_s) catch
            return error.InvalidChatGptOAuthResponse;
        break :blk std.math.add(i64, io_mod.milliTimestamp(), duration_ms) catch
            return error.InvalidChatGptOAuthResponse;
    } else try accessTokenExpiresAtMs(alloc, token.access_token);
    const replacement = chatgpt_session.Session{
        .access_token = token.access_token,
        .refresh_token = refresh_token,
        .expires_at_ms = expires_at_ms,
        .account_id = account_id,
    };
    token.access_token = &.{};
    return replacement;
}

fn retireRefreshSession(mutation: *chatgpt_session.Mutation) !void {
    const outcome = mutation.delete() catch return error.CredentialRefreshPersistenceUncertain;
    if (outcome == .deleted_not_durable) return error.CredentialRefreshPersistenceUncertain;
}

const RefreshTokenResponse = struct {
    access_token: []u8,
    refresh_token: ?[]u8,
    expires_in: ?i64,

    fn deinit(self: *RefreshTokenResponse, alloc: Allocator) void {
        secret.zeroAndFree(alloc, self.access_token);
        if (self.refresh_token) |token| secret.zeroAndFree(alloc, token);
        self.* = undefined;
    }
};

fn requestRefreshToken(
    alloc: Allocator,
    transport: oauth_transport.Provider,
    payload: []const u8,
) !RefreshTokenResponse {
    const endpoint_url = try configuredEndpoint(alloc, e2e_token_url_env, token_url);
    defer alloc.free(endpoint_url);
    var response = try transport.execute(alloc, .{
        .method = .post_json,
        .url = endpoint_url,
        .payload = payload,
        .outlives_cancel = true,
    });
    defer response.deinit(alloc);
    if (response.disposition != .accepted) {
        debug_trace.logf("auth", "Codex refresh request rejected", .{});
        if (chatGptRefreshRequiresSignIn(response.body)) {
            return error.CredentialRefreshRejected;
        }
        return error.ChatGptOAuthRequestFailed;
    }
    const bytes = response.takeBody();
    defer secret.zeroAndFree(alloc, bytes);
    var wiping: secret.Wiping = .init(alloc);
    var parsed = try std.json.parseFromSlice(std.json.Value, wiping.allocator(), bytes, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidChatGptOAuthResponse;
    const object = parsed.value.object;
    const access_token = try dupeRequiredString(alloc, object, "access_token");
    errdefer secret.zeroAndFree(alloc, access_token);
    const refresh_token = if (object.get("refresh_token")) |value| blk: {
        if (value != .string or value.string.len == 0) return error.InvalidChatGptOAuthResponse;
        break :blk try alloc.dupe(u8, value.string);
    } else null;
    errdefer if (refresh_token) |token| secret.zeroAndFree(alloc, token);
    const expires_in = if (object.get("expires_in")) |value| blk: {
        if (value != .integer or value.integer <= 0) return error.InvalidChatGptOAuthResponse;
        break :blk value.integer;
    } else null;
    return .{
        .access_token = access_token,
        .refresh_token = refresh_token,
        .expires_in = expires_in,
    };
}

fn chatGptRefreshRequiresSignIn(body: []const u8) bool {
    const terminal_codes = [_][]const u8{
        "\"refresh_token_expired\"",
        "\"refresh_token_reused\"",
        "\"refresh_token_invalidated\"",
        "\"invalid_grant\"",
    };
    for (terminal_codes) |code| {
        if (std.mem.find(u8, body, code) != null) return true;
    }
    return false;
}

fn accessTokenExpiresAtMs(alloc: Allocator, token: []const u8) !i64 {
    var wiping: secret.Wiping = .init(alloc);
    var parsed = try accessTokenClaims(&wiping, token);
    defer parsed.deinit();
    const exp = parsed.value.object.get("exp") orelse return error.InvalidChatGptOAuthResponse;
    if (exp != .integer or exp.integer <= 0) return error.InvalidChatGptOAuthResponse;
    return std.math.mul(i64, exp.integer, std.time.ms_per_s) catch
        return error.InvalidChatGptOAuthResponse;
}

fn exchangeAuthorizationCodeForRedirectWithBounds(
    alloc: Allocator,
    transport: oauth_transport.Provider,
    endpoint_url: []const u8,
    authorization_code: []const u8,
    code_verifier: []const u8,
    redirect_uri: []const u8,
    cancel_flag: ?*std.atomic.Value(bool),
    deadline: ?std.Io.Clock.Timestamp,
) !TokenSet {
    var form: FormBody = .{};
    var wiping: secret.Wiping = .init(alloc);
    var body: std.Io.Writer.Allocating = .init(wiping.allocator());
    defer body.deinit();
    try form.append(&body.writer, "grant_type", "authorization_code");
    try form.append(&body.writer, "client_id", client_id);
    try form.append(&body.writer, "code", authorization_code);
    try form.append(&body.writer, "code_verifier", code_verifier);
    try form.append(&body.writer, "redirect_uri", redirect_uri);
    return requestTokenAtWithBounds(alloc, transport, endpoint_url, body.written(), cancel_flag, deadline);
}

fn requestTokenAtWithBounds(
    alloc: Allocator,
    transport: oauth_transport.Provider,
    endpoint_url: []const u8,
    payload: []const u8,
    cancel_flag: ?*std.atomic.Value(bool),
    deadline: ?std.Io.Clock.Timestamp,
) !TokenSet {
    const bytes = try requestAcceptedWithBounds(
        alloc,
        transport,
        .post_form,
        endpoint_url,
        payload,
        cancel_flag,
        deadline,
    );
    defer secret.zeroAndFree(alloc, bytes);
    return oauth.parseBrowserTokenSet(alloc, bytes) catch |err| switch (err) {
        error.InvalidOAuthResponse => return error.InvalidChatGptOAuthResponse,
        else => return err,
    };
}

fn configuredEndpoint(alloc: Allocator, env_name: []const u8, default_url: []const u8) ![]u8 {
    return oauth.configuredEndpoint(alloc, env_name, default_url) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidE2EChatGptEndpoint,
    };
}

fn requestAcceptedWithBounds(
    alloc: Allocator,
    transport: oauth_transport.Provider,
    method: oauth_transport.Method,
    url: []const u8,
    payload: []const u8,
    cancel_flag: ?*std.atomic.Value(bool),
    deadline: ?std.Io.Clock.Timestamp,
) ![]u8 {
    if (cancel_flag) |flag| if (flag.load(.seq_cst)) return error.Cancelled;
    var response = try transport.execute(alloc, .{
        .method = method,
        .url = url,
        .payload = payload,
        .cancel_flag = cancel_flag,
        .deadline = deadline,
    });
    defer response.deinit(alloc);
    if (response.disposition != .accepted) {
        debug_trace.logf("auth", "ChatGPT OAuth request rejected url={s}", .{url});
        return error.ChatGptOAuthRequestFailed;
    }
    return response.takeBody();
}

pub fn extractAccountId(alloc: Allocator, token: []const u8) ![]u8 {
    var wiping: secret.Wiping = .init(alloc);
    var parsed = try accessTokenClaims(&wiping, token);
    defer parsed.deinit();
    const claim = parsed.value.object.get(jwt_auth_claim) orelse return error.InvalidChatGptAccessToken;
    if (claim != .object) return error.InvalidChatGptAccessToken;
    return dupeRequiredString(alloc, claim.object, "chatgpt_account_id") catch
        return error.InvalidChatGptAccessToken;
}

fn accessTokenClaims(wiping: *secret.Wiping, token: []const u8) !std.json.Parsed(std.json.Value) {
    return jwt_claims.parse(wiping, token) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.InvalidJwt => error.InvalidChatGptAccessToken,
    };
}

fn dupeRequiredString(alloc: Allocator, object: std.json.ObjectMap, key: []const u8) ![]u8 {
    const value = object.get(key) orelse return error.InvalidChatGptOAuthResponse;
    if (value != .string or value.string.len == 0) return error.InvalidChatGptOAuthResponse;
    return alloc.dupe(u8, value.string);
}

const BrowserCallback = struct {
    code: []u8,

    fn deinit(self: *BrowserCallback, alloc: Allocator) void {
        secret.zeroAndFree(alloc, self.code);
        self.* = undefined;
    }
};

fn buildBrowserAuthorizationUrl(
    alloc: Allocator,
    issuer: []const u8,
    redirect_uri: []const u8,
    code_challenge: []const u8,
    state: []const u8,
) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    try out.writer.print("{s}/oauth/authorize?", .{std.mem.trimEnd(u8, issuer, "/")});
    var form: FormBody = .{};
    try form.append(&out.writer, "response_type", "code");
    try form.append(&out.writer, "client_id", client_id);
    try form.append(&out.writer, "redirect_uri", redirect_uri);
    try form.append(&out.writer, "scope", browser_scope);
    try form.append(&out.writer, "code_challenge", code_challenge);
    try form.append(&out.writer, "code_challenge_method", "S256");
    try form.append(&out.writer, "id_token_add_organizations", "true");
    try form.append(&out.writer, "codex_cli_simplified_flow", "true");
    try form.append(&out.writer, "state", state);
    try form.append(&out.writer, "originator", "fx");
    return out.toOwnedSlice();
}

fn parseBrowserCallbackTarget(
    alloc: Allocator,
    target: []const u8,
    expected_state: []const u8,
) !BrowserCallback {
    const prefix = "/auth/callback?";
    if (!std.mem.startsWith(u8, target, prefix) or std.mem.findScalar(u8, target, '#') != null) {
        return error.InvalidChatGptOAuthCallback;
    }
    const query = target[prefix.len..];
    if (queryValueAlloc(alloc, query, "error")) |denial| {
        alloc.free(denial);
        const denial_state = queryValueAlloc(alloc, query, "state") catch
            return error.InvalidChatGptOAuthCallback;
        defer secret.zeroAndFree(alloc, denial_state);
        if (!std.mem.eql(u8, denial_state, expected_state)) return error.InvalidChatGptOAuthCallback;
        return error.ChatGptAuthorizationFailed;
    } else |_| {}
    const code = try queryValueAlloc(alloc, query, "code");
    errdefer secret.zeroAndFree(alloc, code);
    const state = try queryValueAlloc(alloc, query, "state");
    defer secret.zeroAndFree(alloc, state);
    if (!std.mem.eql(u8, state, expected_state)) return error.ChatGptOAuthStateMismatch;
    return .{ .code = code };
}

fn queryValueAlloc(alloc: Allocator, query: []const u8, key: []const u8) ![]u8 {
    return oauth.queryValueNonEmptyAlloc(alloc, query, key) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidChatGptOAuthCallback,
    };
}

fn writeStdout(text: []const u8) !void {
    std.Io.File.stdout().writeStreamingAll(io_mod.getIo(), text) catch |err| {
        if (err == error.BrokenPipe) return error.OutputReaderGone;
        if (terminal_hangup.terminalGone(std.posix.STDOUT_FILENO, err)) return error.TerminalHungUp;
        return err;
    };
}
