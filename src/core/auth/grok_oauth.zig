const std = @import("std");
const base64_decode = @import("../shared/base64_decode.zig");
const credentials = @import("credentials.zig");
const browser_callback = @import("browser_callback.zig");
const grok_session = @import("grok_session.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const host = @import("../hosts/host.zig");
const host_target = @import("../hosts/target.zig");
const io_mod = @import("../shared/io.zig");
const login_flow = @import("login_flow.zig");
const oauth = @import("oauth.zig");
const oauth_transport = @import("oauth_transport.zig");
const secret = @import("secret.zig");
const subscription_logout = @import("subscription_logout.zig");
const terminal_hangup = @import("../shared/terminal_hangup.zig");

const Allocator = std.mem.Allocator;
const FormBody = oauth.FormBody;
const isLoopbackHttpUrl = oauth.isLoopbackHttpUrl;
const pkceChallengeAlloc = oauth.pkceChallengeAlloc;
const randomUrlSafeSecret = oauth.randomUrlSafeSecret;

const client_id = "b1a00492-073a-47ea-816f-4c329264a828";
const token_url = "https://auth.x.ai/oauth2/token";
const issuer_url = "https://auth.x.ai";
const userinfo_url = "https://auth.x.ai/oauth2/userinfo";
const revoke_url = "https://auth.x.ai/oauth2/revoke";
const e2e_token_url_env = "FX_TEST_GROK_TOKEN_URL";
const e2e_issuer_url_env = "FX_TEST_GROK_ISSUER_URL";
const e2e_userinfo_url_env = "FX_TEST_GROK_USERINFO_URL";
const e2e_revoke_url_env = "FX_TEST_GROK_REVOKE_URL";
const browser_scope = "openid profile email offline_access grok-cli:access api:access";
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
    manual_code_mutex: std.Io.Mutex = .init,
    manual_code: ?[]u8 = null,
    pending_callback: ?browser_callback.Accepted(BrowserCallback) = null,

    fn deinit(self: *BrowserLoginContext, alloc: Allocator) void {
        self.finishCallback(alloc, false);
        self.listener.deinit(io_mod.getIo());
        alloc.free(self.redirect_uri);
        secret.zeroAndFree(alloc, self.code_verifier);
        secret.zeroAndFree(alloc, self.state);
        if (self.manual_code) |code| secret.zeroAndFree(alloc, code);
        self.* = undefined;
    }

    fn finishCallback(self: *BrowserLoginContext, alloc: Allocator, saved: bool) void {
        var callback = self.pending_callback orelse return;
        self.pending_callback = null;
        defer callback.deinit();
        defer callback.callback.deinit(alloc);
        callback.respond(if (saved) .ok else .failed) catch |err| {
            debug_trace.logf("auth", "Grok completion response failed err={s}", .{@errorName(err)});
        };
    }

    fn submitManualCode(self: *BrowserLoginContext, alloc: Allocator, input: []const u8) !void {
        const code = std.mem.trim(u8, input, " \t\r\n");
        if (code.len == 0 or code.len > login_flow.max_manual_code_bytes) {
            return error.InvalidGrokAuthorizationCode;
        }
        for (code) |byte| {
            if (byte < 0x21 or byte > 0x7e) return error.InvalidGrokAuthorizationCode;
        }
        const owned = try alloc.dupe(u8, code);
        errdefer secret.zeroAndFree(alloc, owned);

        self.manual_code_mutex.lockUncancelable(io_mod.getIo());
        defer self.manual_code_mutex.unlock(io_mod.getIo());
        if (self.manual_code) |pending| secret.zeroAndFree(alloc, pending);
        self.manual_code = owned;
    }

    fn takeManualCode(self: *BrowserLoginContext) ?[]u8 {
        self.manual_code_mutex.lockUncancelable(io_mod.getIo());
        defer self.manual_code_mutex.unlock(io_mod.getIo());
        const code = self.manual_code;
        self.manual_code = null;
        return code;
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
    try credentials.requireSignInStorage(.grok_subscription);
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
            .submit_manual_code = submitBrowserManualCode,
        },
    );
}

fn submitBrowserManualCode(raw: ?*anyopaque, alloc: Allocator, code: []const u8) !void {
    const context: *BrowserLoginContext = @ptrCast(@alignCast(raw.?));
    try context.submitManualCode(alloc, code);
}

fn prepareBrowserSignIn(alloc: Allocator) !PreparedBrowserLogin {
    const configured_issuer = try configuredEndpoint(alloc, e2e_issuer_url_env, issuer_url);
    defer alloc.free(configured_issuer);
    const configured_token_endpoint = try configuredEndpoint(alloc, e2e_token_url_env, token_url);
    var token_endpoint_owned = true;
    errdefer if (token_endpoint_owned) alloc.free(configured_token_endpoint);

    var listener = try bindBrowserCallback();
    var listener_owned = true;
    errdefer if (listener_owned) listener.deinit(io_mod.getIo());
    const callback_port = listener.socket.address.getPort();
    const redirect_uri = try alloc.print(
        "http://127.0.0.1:{d}/callback",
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
        .authorization_endpoint_suffix = "/oauth2/authorize",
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

fn bindBrowserCallback() !std.Io.net.Server {
    var address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    return address.listen(io_mod.getIo(), .{ .reuse_address = true });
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
    if (comptime host_target.is_wasm) return error.GrokOAuthUnavailable;
    if (cancel_flag.load(.seq_cst)) return error.Cancelled;
    const context: *BrowserLoginContext = @ptrCast(@alignCast(raw.?));
    const manual_code = context.takeManualCode();
    defer if (manual_code) |code| secret.zeroAndFree(alloc, code);
    var accepted: ?browser_callback.Accepted(BrowserCallback) = null;
    defer if (accepted) |*callback| {
        callback.callback.deinit(alloc);
        callback.deinit();
    };
    const code = manual_code orelse code: {
        accepted = (try awaitBrowserCallback(
            alloc,
            &context.listener,
            context.state,
            cancel_flag,
        )) orelse return .pending;
        break :code accepted.?.callback.code;
    };

    var token = exchangeAuthorizationCodeForRedirectWithBounds(
        alloc,
        transport,
        metadata.token_endpoint,
        code,
        context.code_verifier,
        context.redirect_uri,
        cancel_flag,
        deadline,
    ) catch |err| {
        if (accepted) |*callback| callback.respond(.failed) catch {};
        return err;
    };
    errdefer token.deinit(alloc);

    const result = try oauth.takeBrowserPollResult(alloc, &token);
    context.pending_callback = accepted;
    accepted = null;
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
        "https://accounts.x.ai",
    ) catch |err| switch (err) {
        error.OAuthCallbackListenerFailed => error.GrokOAuthCallbackListenerFailed,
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
        error.InvalidGrokOAuthCallback => return .unrelated,
        else => return .{ .failed = err },
    };
    return .{ .accepted = callback };
}

fn completeSignIn(
    _: ?*anyopaque,
    alloc: Allocator,
    transport: oauth_transport.Provider,
    _: []const u8,
    _: []const u8,
    token: *oauth.TokenSet,
) !login_flow.SignInCompletion {
    const refresh_token = token.refresh_token orelse return error.GrokRefreshTokenMissing;
    const account_id = try fetchAccountId(alloc, transport, token.access_token, false);
    errdefer alloc.free(account_id);
    const duration_ms = std.math.mul(i64, token.expires_in, std.time.ms_per_s) catch
        return error.InvalidGrokOAuthResponse;
    const expires_at_ms = std.math.add(i64, io_mod.milliTimestamp(), duration_ms) catch
        return error.InvalidGrokOAuthResponse;
    const completion: login_flow.SignInCompletion = .{ .grok = .{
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
        .grok => |session| session,
        .vercel, .chatgpt, .google => return error.InvalidSignInCompletion,
    };
    try grok_session.saveNewSession(alloc, session);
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
        runtime.keepDiscarded(alloc, .grok);
        runtime.deinit(alloc);
    }
    if (!try startSignIn(&runtime, alloc, transport)) return error.GrokLoginBusy;

    const authorization_url = (try runtime.browserUrlAlloc(alloc)) orelse
        return error.GrokAuthorizationUrlMissing;
    defer alloc.free(authorization_url);
    try writeStdout("Open this URL to sign in with Grok:\n");
    try writeStdout(authorization_url);
    try writeStdout("\n\nWaiting for browser authorization...\n");
    try writeStdout("Paste the code shown by xAI and press enter if the browser doesn't return.\n");
    if (terminal_hangup.terminalHungUp(std.posix.STDIN_FILENO)) return error.TerminalHungUp;
    if (io_mod.getenv("FX_NO_OPEN_BROWSER") == null) {
        _ = url_opener.open(alloc, authorization_url) catch false;
    }

    var stdin_code: StdinManualCodeReader = .{};
    defer stdin_code.deinit();
    while (true) {
        if (try stdin_code.poll()) |code| {
            _ = try runtime.submitManualCode(alloc, code);
            stdin_code.clear();
        }
        switch (runtime.pollTransition(alloc)) {
            .none => {
                try login_flow.failIfTerminalHungUp(if (stdin_code.closed) std.posix.STDIN_FILENO else null, std.posix.STDOUT_FILENO);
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

const StdinManualCodeReader = struct {
    buffer: [login_flow.max_manual_code_bytes]u8 = undefined,
    len: usize = 0,
    closed: bool = false,

    fn poll(self: *StdinManualCodeReader) !?[]const u8 {
        return self.pollFd(std.posix.STDIN_FILENO);
    }

    fn pollFd(self: *StdinManualCodeReader, fd: std.posix.fd_t) !?[]const u8 {
        if (self.closed) return null;
        var fds = [_]std.posix.pollfd{.{
            .fd = fd,
            .events = std.posix.POLL.IN,
            .revents = 0,
        }};
        const ready = std.posix.poll(&fds, 0) catch |err| {
            if (terminal_hangup.terminalGone(fd, err)) return error.TerminalHungUp;
            return err;
        };
        if (ready == 0) return null;
        if ((fds[0].revents & (std.posix.POLL.ERR | std.posix.POLL.NVAL)) != 0 and
            terminal_hangup.terminalInputGone(fd))
        {
            return error.TerminalHungUp;
        }
        if ((fds[0].revents & (std.posix.POLL.IN | std.posix.POLL.HUP | std.posix.POLL.NVAL)) == 0) return null;

        var chunk: [512]u8 = undefined;
        defer std.crypto.secureZero(u8, &chunk);
        const read_len = std.posix.read(fd, &chunk) catch |err| {
            if (terminal_hangup.terminalGone(fd, err)) return error.TerminalHungUp;
            return err;
        };
        if (read_len == 0) {
            if (terminal_hangup.terminalInputGone(fd)) return error.TerminalHungUp;
            self.closed = true;
            return if (self.len == 0) null else self.buffer[0..self.len];
        }
        const line_end = std.mem.findScalar(u8, chunk[0..read_len], '\n') orelse read_len;
        if (line_end > self.buffer.len - self.len) return error.GrokAuthorizationCodeTooLong;
        @memcpy(self.buffer[self.len..][0..line_end], chunk[0..line_end]);
        self.len += line_end;
        if (line_end < read_len) {
            self.closed = true;
            return self.buffer[0..self.len];
        }
        return null;
    }

    fn clear(self: *StdinManualCodeReader) void {
        std.crypto.secureZero(u8, self.buffer[0..self.len]);
        self.len = 0;
    }

    fn deinit(self: *StdinManualCodeReader) void {
        std.crypto.secureZero(u8, &self.buffer);
        self.* = undefined;
    }
};

const sign_out = subscription_logout.Provider(grok_session, .grok, revokeToken, "Grok");
pub const logout = sign_out.logout;
pub const logoutLocally = sign_out.logoutLocally;
pub const retryKeptSignOuts = sign_out.retryKeptSignOuts;

pub fn sourceExists(alloc: Allocator) !bool {
    var session = (try grok_session.load(alloc)) orelse return false;
    defer session.deinit(alloc);
    return true;
}

pub fn loadAccess(
    alloc: Allocator,
    transport: oauth_transport.Provider,
    mode: RefreshMode,
) !?Access {
    if (mode == .stored) {
        var session = (try grok_session.load(alloc)) orelse return null;
        defer session.deinit(alloc);
        return takeAccess(&session);
    }

    var mutation = (try grok_session.beginExistingMutation()) orelse return null;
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
        debug_trace.logf("auth", "Grok refresh skipped reason=saved_login_replaced", .{});
    }
    return takeAccess(&session);
}

fn takeAccess(session: *grok_session.Session) Access {
    const access_token = session.access_token;
    session.access_token = &.{};
    const account_id = session.account_id;
    session.account_id = &.{};
    return .{
        .access_token = access_token,
        .account_id = account_id,
        .refresh_after_ms = grok_session.refreshDeadlineMs(session.expires_at_ms),
    };
}

fn refreshSession(
    alloc: Allocator,
    transport: oauth_transport.Provider,
    mutation: *grok_session.Mutation,
    session: *grok_session.Session,
) !void {
    try mutation.requireWritable();
    var wiping: secret.Wiping = .init(alloc);
    var body: std.Io.Writer.Allocating = .init(wiping.allocator());
    defer body.deinit();
    var form: FormBody = .{};
    try form.append(&body.writer, "grant_type", "refresh_token");
    try form.append(&body.writer, "client_id", client_id);
    try form.append(&body.writer, "refresh_token", session.refresh_token);
    appendTeamPrincipal(alloc, &form, &body.writer, session.access_token) catch |err| switch (err) {
        error.InvalidGrokAccessToken => {
            debug_trace.logf("auth", "retiring Grok session whose saved token names no usable Team", .{});
            try retireRefreshSession(mutation);
            return error.CredentialRefreshRejected;
        },
        else => return err,
    };
    mutation.restamp();
    var token = requestRefreshToken(alloc, transport, body.written()) catch |err| switch (err) {
        error.CredentialRefreshRejected,
        error.InvalidGrokOAuthResponse,
        => {
            debug_trace.logf("auth", "retiring terminal Grok session reason={s}", .{@errorName(err)});
            try retireRefreshSession(mutation);
            return error.CredentialRefreshRejected;
        },
        else => return err,
    };
    defer token.deinit(alloc);

    mutation.restamp();
    var replacement = refreshReplacement(alloc, transport, &token, session.*) catch |err| {
        if (err == error.OutOfMemory) return err;
        debug_trace.logf("auth", "retiring unusable Grok refresh reason={s}", .{@errorName(err)});
        try retireRefreshSession(mutation);
        if (err == error.GrokAccountChanged) return err;
        return error.CredentialRefreshRejected;
    };
    errdefer replacement.deinit(alloc);
    mutation.save(alloc, replacement) catch |err| {
        debug_trace.logf("auth", "retiring Grok session after refresh save failed err={s}", .{@errorName(err)});
        retireRefreshSession(mutation) catch |cleanup_err| {
            debug_trace.logf("auth", "Grok session retirement failed err={s}", .{@errorName(cleanup_err)});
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
    transport: oauth_transport.Provider,
    token: *RefreshTokenResponse,
    current: grok_session.Session,
) !grok_session.Session {
    const account_id = try fetchAccountId(alloc, transport, token.access_token, true);
    errdefer alloc.free(account_id);
    if (!std.mem.eql(u8, account_id, current.account_id)) {
        return error.GrokAccountChanged;
    }
    const refresh_token = if (token.refresh_token) |rotated| blk: {
        token.refresh_token = null;
        break :blk rotated;
    } else try alloc.dupe(u8, current.refresh_token);
    errdefer secret.zeroAndFree(alloc, refresh_token);
    const expires_in = token.expires_in orelse return error.InvalidGrokOAuthResponse;
    const duration_ms = std.math.mul(i64, expires_in, std.time.ms_per_s) catch
        return error.InvalidGrokOAuthResponse;
    const expires_at_ms = std.math.add(i64, io_mod.milliTimestamp(), duration_ms) catch
        return error.InvalidGrokOAuthResponse;
    const replacement = grok_session.Session{
        .access_token = token.access_token,
        .refresh_token = refresh_token,
        .expires_at_ms = expires_at_ms,
        .account_id = account_id,
    };
    token.access_token = &.{};
    return replacement;
}

fn retireRefreshSession(mutation: *grok_session.Mutation) !void {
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
        .method = .post_form,
        .url = endpoint_url,
        .payload = payload,
        .outlives_cancel = true,
    });
    defer response.deinit(alloc);
    if (response.disposition != .accepted) {
        debug_trace.logf("auth", "Grok refresh request rejected", .{});
        if (std.mem.find(u8, response.body, "\"invalid_grant\"") != null) {
            return error.CredentialRefreshRejected;
        }
        return error.GrokOAuthRequestFailed;
    }
    const bytes = response.takeBody();
    defer secret.zeroAndFree(alloc, bytes);
    var wiping: secret.Wiping = .init(alloc);
    var parsed = try std.json.parseFromSlice(std.json.Value, wiping.allocator(), bytes, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidGrokOAuthResponse;
    const object = parsed.value.object;
    const access_token = try dupeRequiredString(alloc, object, "access_token");
    errdefer secret.zeroAndFree(alloc, access_token);
    const refresh_token = if (object.get("refresh_token")) |value| blk: {
        if (value != .string or value.string.len == 0) return error.InvalidGrokOAuthResponse;
        break :blk try alloc.dupe(u8, value.string);
    } else null;
    errdefer if (refresh_token) |token| secret.zeroAndFree(alloc, token);
    const expires_in = if (object.get("expires_in")) |value| blk: {
        if (value != .integer or value.integer <= 0) return error.InvalidGrokOAuthResponse;
        break :blk value.integer;
    } else null;
    return .{
        .access_token = access_token,
        .refresh_token = refresh_token,
        .expires_in = expires_in,
    };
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
        error.InvalidOAuthResponse => return error.InvalidGrokOAuthResponse,
        else => return err,
    };
}

fn configuredEndpoint(alloc: Allocator, env_name: []const u8, default_url: []const u8) ![]u8 {
    return oauth.configuredEndpoint(alloc, env_name, default_url) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidE2EGrokEndpoint,
    };
}

fn fetchAccountId(
    alloc: Allocator,
    transport: oauth_transport.Provider,
    access_token: []const u8,
    outlives_cancel: bool,
) ![]u8 {
    if (try teamPrincipalId(alloc, access_token)) |team_id| return team_id;

    const endpoint_url = try configuredEndpoint(alloc, e2e_userinfo_url_env, userinfo_url);
    defer alloc.free(endpoint_url);
    const authorization = try alloc.print("Bearer {s}", .{access_token});
    defer secret.zeroAndFree(alloc, authorization);
    var response = try transport.execute(alloc, .{
        .method = .get,
        .url = endpoint_url,
        .authorization = authorization,
        .outlives_cancel = outlives_cancel,
    });
    defer response.deinit(alloc);
    if (response.disposition != .accepted) return error.GrokUserInfoRequestFailed;
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, response.body, .{}) catch
        return error.InvalidGrokUserInfoResponse;
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidGrokUserInfoResponse;
    const account_id = dupeRequiredString(alloc, parsed.value.object, "sub") catch
        return error.InvalidGrokUserInfoResponse;
    errdefer alloc.free(account_id);
    if (!grok_session.validAccountId(account_id)) return error.InvalidGrokUserInfoResponse;
    return account_id;
}

const team_principal_type = "Team";

fn teamPrincipalId(alloc: Allocator, access_token: []const u8) !?[]u8 {
    var parts = std.mem.splitScalar(u8, access_token, '.');
    _ = parts.next();
    const encoded = parts.next() orelse return null;
    _ = parts.next() orelse return null;
    if (parts.next() != null) return null;

    const payload = try alloc.alloc(u8, base64_decode.calcSizeForSliceUrlSafeNoPad(encoded) catch return null);
    defer secret.zeroAndFree(alloc, payload);
    base64_decode.decodeUrlSafeNoPad(payload, encoded) catch return null;
    var wiping: secret.Wiping = .init(alloc);
    var parsed = std.json.parseFromSlice(std.json.Value, wiping.allocator(), payload, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    const claims = parsed.value.object;

    const principal_type = claims.get("principal_type") orelse claims.get("principalType") orelse return null;
    if (principal_type != .string or !std.mem.eql(u8, principal_type.string, team_principal_type)) return null;
    const principal_id = claims.get("principal_id") orelse claims.get("principalId") orelse
        return error.InvalidGrokAccessToken;
    if (principal_id != .string or !grok_session.validAccountId(principal_id.string)) {
        return error.InvalidGrokAccessToken;
    }
    return try alloc.dupe(u8, principal_id.string);
}

fn appendTeamPrincipal(
    alloc: Allocator,
    form: *FormBody,
    writer: *std.Io.Writer,
    access_token: []const u8,
) !void {
    const team_id = (try teamPrincipalId(alloc, access_token)) orelse return;
    defer alloc.free(team_id);
    try form.append(writer, "principal_type", team_principal_type);
    try form.append(writer, "principal_id", team_id);
}

pub fn revokeToken(
    alloc: Allocator,
    transport: oauth_transport.Provider,
    token: []const u8,
) !void {
    const endpoint_url = try configuredEndpoint(alloc, e2e_revoke_url_env, revoke_url);
    defer alloc.free(endpoint_url);
    try oauth.revokeToken(alloc, transport, endpoint_url, client_id, token, null);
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
        debug_trace.logf("auth", "Grok OAuth request rejected url={s}", .{url});
        return error.GrokOAuthRequestFailed;
    }
    return response.takeBody();
}

fn dupeRequiredString(alloc: Allocator, object: std.json.ObjectMap, key: []const u8) ![]u8 {
    const value = object.get(key) orelse return error.InvalidGrokOAuthResponse;
    if (value != .string or value.string.len == 0) return error.InvalidGrokOAuthResponse;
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
    try out.writer.print("{s}/oauth2/authorize?", .{std.mem.trimEnd(u8, issuer, "/")});
    var form: FormBody = .{};
    try form.append(&out.writer, "response_type", "code");
    try form.append(&out.writer, "client_id", client_id);
    try form.append(&out.writer, "redirect_uri", redirect_uri);
    try form.append(&out.writer, "scope", browser_scope);
    try form.append(&out.writer, "code_challenge", code_challenge);
    try form.append(&out.writer, "code_challenge_method", "S256");
    try form.append(&out.writer, "state", state);
    try form.append(&out.writer, "referrer", "fx");
    return out.toOwnedSlice();
}

fn parseBrowserCallbackTarget(
    alloc: Allocator,
    target: []const u8,
    expected_state: []const u8,
) !BrowserCallback {
    const prefix = "/callback?";
    if (!std.mem.startsWith(u8, target, prefix) or std.mem.findScalar(u8, target, '#') != null) {
        return error.InvalidGrokOAuthCallback;
    }
    const query = target[prefix.len..];
    if (queryValueAlloc(alloc, query, "error")) |denial| {
        alloc.free(denial);
        const denial_state = queryValueAlloc(alloc, query, "state") catch
            return error.InvalidGrokOAuthCallback;
        defer secret.zeroAndFree(alloc, denial_state);
        if (!std.mem.eql(u8, denial_state, expected_state)) return error.GrokOAuthStateMismatch;
        return error.GrokAuthorizationFailed;
    } else |_| {}
    const code = try queryValueAlloc(alloc, query, "code");
    errdefer secret.zeroAndFree(alloc, code);
    const state = try queryValueAlloc(alloc, query, "state");
    defer secret.zeroAndFree(alloc, state);
    if (!std.mem.eql(u8, state, expected_state)) return error.GrokOAuthStateMismatch;
    return .{ .code = code };
}

fn queryValueAlloc(alloc: Allocator, query: []const u8, key: []const u8) ![]u8 {
    return oauth.queryValueNonEmptyAlloc(alloc, query, key) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidGrokOAuthCallback,
    };
}

fn writeStdout(text: []const u8) !void {
    std.Io.File.stdout().writeStreamingAll(io_mod.getIo(), text) catch |err| {
        if (err == error.BrokenPipe) return error.OutputReaderGone;
        if (terminal_hangup.terminalGone(std.posix.STDOUT_FILENO, err)) return error.TerminalHungUp;
        return err;
    };
}

const TestUserInfo = struct {
    refuse_all: bool,
    requests: usize = 0,

    fn execute(raw: ?*anyopaque, alloc: Allocator, _: oauth_transport.Request) !oauth_transport.Response {
        const self: *TestUserInfo = @ptrCast(@alignCast(raw.?));
        self.requests += 1;
        if (self.refuse_all) {
            return .{ .disposition = .rejected, .body = try alloc.dupe(u8, "{\"error\":\"insufficient_scope\"}") };
        }
        return .{ .disposition = .accepted, .body = try alloc.dupe(u8, "{\"sub\":\"user_from_userinfo\"}") };
    }

    fn transport(self: *TestUserInfo) oauth_transport.Provider {
        return .{ .context = self, .execute_fn = execute };
    }
};
