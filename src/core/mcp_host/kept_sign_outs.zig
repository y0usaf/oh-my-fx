const std = @import("std");
const mcp = @import("../../mcp/mcp.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const auth_oauth = @import("../auth/oauth.zig");
const oauth_transport = @import("../auth/oauth_transport.zig");
const credentials = @import("credentials.zig");
const pending_revocation = @import("../auth/pending_revocation.zig");
const secret = @import("../auth/secret.zig");

const Allocator = std.mem.Allocator;
const oauth = mcp.auth.oauth;
const discovery = mcp.auth.discovery;
const wire = mcp.wire;

pub const Tokens = pending_revocation.Tokens;
pub const RetryOutcome = pending_revocation.RetryOutcome;
pub const Lease = pending_revocation.Lease;

const authorization_scratch_bytes: usize = 160 * 1024;

pub fn tokensOf(arena: Allocator, saved: []const u8, server_url: []const u8) Allocator.Error!?Tokens {
    const names = [_][]const u8{ "access", "refresh", "revocation_endpoint", "client_id", "client_secret", "method" };
    var raw: [names.len]?[]const u8 = undefined;
    wire.objectFields(saved, &names, &raw) catch return null;
    var text: [names.len]?[]const u8 = undefined;
    for (raw, &text) |r, *t| t.* = if (r) |v| try wire.decodeString(arena, v) else null;
    const endpoint = text[2] orelse return null;
    if (!discovery.fetchable(endpoint, server_url)) return null;
    const client_id = text[3] orelse return null;
    const method = text[5] orelse return null;
    _ = std.meta.stringToEnum(oauth.Method, method) orelse return null;
    const refresh = nonEmpty(text[1]);
    const token = refresh orelse nonEmpty(text[0]) orelse return null;
    return .{
        .refresh_token = token,
        .token_type_hint = if (refresh != null) "refresh_token" else "access_token",
        .revocation_endpoint = endpoint,
        .client_id = client_id,
        .client_secret = text[4] orelse "",
        .client_auth = method,
        .server_url = server_url,
    };
}

fn nonEmpty(value: ?[]const u8) ?[]const u8 {
    const v = value orelse return null;
    return if (v.len == 0) null else v;
}

fn placeOf(store: credentials.Store) pending_revocation.Place {
    return pending_revocation.mcpPlace(store.home, store.backend == .keychain);
}

pub fn keep(alloc: Allocator, store: credentials.Store, tokens: Tokens) ?Lease {
    return pending_revocation.keepIn(alloc, placeOf(store), tokens);
}

pub fn forget(alloc: Allocator, store: credentials.Store, token: []const u8) void {
    pending_revocation.forgetIn(alloc, placeOf(store), token);
}

pub const SentEnd = enum {
    confirmed,
    refused,
    unanswered,
};

pub const FailedLease = enum {
    release,
    hold,
};

pub fn endSent(alloc: Allocator, store: credentials.Store, token: []const u8, lease: Lease, end: SentEnd, failed_lease: FailedLease) void {
    switch (end) {
        .confirmed => forget(alloc, store, token),
        .refused => switch (failed_lease) {
            .release => pending_revocation.releaseIn(alloc, placeOf(store), token, lease),
            .hold => {},
        },
        .unanswered => {},
    }
}

pub fn retry(alloc: Allocator, home: []const u8, transport: oauth_transport.Provider, before: ?auth_oauth.BeforeRevocation) RetryOutcome {
    if (!pending_revocation.mcpMayHaveKept(home)) return .{};
    const store = credentials.Store.detect(alloc, home);
    return pending_revocation.retryIn(alloc, placeOf(store), .{ .context = &transport, .run = revokeKept }, before);
}

pub fn restoreDropped(alloc: Allocator, home: []const u8, count: u32) void {
    const store = credentials.Store.detect(alloc, home);
    pending_revocation.restoreDroppedIn(alloc, placeOf(store), count);
}

fn revokeKept(context: *const anyopaque, alloc: Allocator, tokens: Tokens) anyerror!void {
    const transport: *const oauth_transport.Provider = @ptrCast(@alignCast(context));
    return revoke(alloc, transport.*, tokens);
}

fn revoke(alloc: Allocator, transport: oauth_transport.Provider, tokens: Tokens) !void {
    const method = std.meta.stringToEnum(oauth.Method, tokens.client_auth) orelse return error.KeptSignOutUnusable;
    const hint_known = std.mem.eql(u8, tokens.token_type_hint, "refresh_token") or std.mem.eql(u8, tokens.token_type_hint, "access_token");
    if (!hint_known or tokens.client_id.len == 0) return error.KeptSignOutUnusable;
    if (!discovery.fetchable(tokens.revocation_endpoint, tokens.server_url)) return error.KeptSignOutUnusable;
    const client: oauth.Client = .{
        .id = tokens.client_id,
        .secret = if (tokens.client_secret.len != 0) tokens.client_secret else null,
        .method = method,
    };
    var body: std.Io.Writer.Allocating = .init(alloc);
    defer {
        std.crypto.secureZero(u8, body.writer.buffer);
        body.deinit();
    }
    oauth.writeTokenRequest(&body.writer, .{ .revoke = .{ .token = tokens.refresh_token, .hint = tokens.token_type_hint } }, "", client) catch return error.OutOfMemory;
    const scratch = try alloc.alloc(u8, authorization_scratch_bytes);
    defer secret.zeroAndFree(alloc, scratch);
    var fixed: std.heap.FixedBufferAllocator = .init(scratch);
    const authorization = try oauth.basicAuthorization(fixed.allocator(), client);
    var response = try transport.execute(alloc, .{
        .method = .post_form,
        .url = tokens.revocation_endpoint,
        .payload = body.written(),
        .authorization = authorization,
    });
    defer response.deinit(alloc);
    if (!confirmed(response)) {
        debug_trace.logf("mcp", "MCP kept sign-out refused by its server status={d}", .{response.status});
        return error.RevocationRefused;
    }
}

fn confirmed(response: oauth_transport.Response) bool {
    if (response.status == 0) return response.disposition == .accepted;
    return response.status >= 200 and response.status < 300;
}

const testing = std.testing;

const FakeTransport = struct {
    accept: bool = true,
    status: u16 = 0,
    url: ?[]u8 = null,
    payload: ?[]u8 = null,
    authorization: ?[]u8 = null,

    fn provider(self: *FakeTransport) oauth_transport.Provider {
        return .{ .context = self, .execute_fn = execute };
    }

    fn deinit(self: *FakeTransport) void {
        inline for (.{ "url", "payload", "authorization" }) |name| if (@field(self, name)) |v| testing.allocator.free(v);
    }

    fn execute(raw: ?*anyopaque, alloc: Allocator, request: oauth_transport.Request) anyerror!oauth_transport.Response {
        const self: *FakeTransport = @ptrCast(@alignCast(raw.?));
        try testing.expectEqual(oauth_transport.Method.post_form, request.method);
        self.url = try testing.allocator.dupe(u8, request.url);
        self.payload = try testing.allocator.dupe(u8, request.payload.?);
        if (request.authorization) |v| self.authorization = try testing.allocator.dupe(u8, v);
        return .{ .disposition = if (self.accept) .accepted else .rejected, .body = try alloc.dupe(u8, ""), .status = self.status };
    }
};
