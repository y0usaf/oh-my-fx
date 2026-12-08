const std = @import("std");
const debug_trace = @import("../shared/debug_trace.zig");
const oauth = @import("oauth.zig");
const oauth_transport = @import("oauth_transport.zig");
const pending_revocation = @import("pending_revocation.zig");
const secret = @import("secret.zig");
const subscription_session = @import("subscription_session.zig");

const Allocator = std.mem.Allocator;

pub const LogoutResult = struct {
    deletion: subscription_session.DeleteOutcome,
    revocation_failed: bool,
    retry_kept: bool = false,
};

pub const LocalLogout = struct {
    result: LogoutResult,
    refresh_token: ?[]u8 = null,
    kept: ?pending_revocation.Lease = null,
};

pub fn Provider(
    comptime store: type,
    comptime source: pending_revocation.Source,
    comptime revoke: anytype,
    comptime trace_label: []const u8,
) type {
    return struct {
        pub fn logout(
            alloc: Allocator,
            transport: oauth_transport.Provider,
            before_revocation: ?oauth.BeforeRevocation,
        ) !LogoutResult {
            return logoutIn(alloc, pending_revocation.Place.of(source), transport, before_revocation);
        }

        pub fn logoutLocally(alloc: Allocator) !LocalLogout {
            return logoutLocallyIn(alloc, pending_revocation.Place.of(source));
        }

        pub fn retryKeptSignOuts(
            alloc: Allocator,
            transport: oauth_transport.Provider,
            before_revocation: ?oauth.BeforeRevocation,
        ) pending_revocation.RetryOutcome {
            return pending_revocation.retry(alloc, source, .{ .context = &transport, .run = revokeKept }, before_revocation);
        }

        fn revokeKept(context: *const anyopaque, alloc: Allocator, tokens: pending_revocation.Tokens) anyerror!void {
            const transport: *const oauth_transport.Provider = @ptrCast(@alignCast(context));
            return revoke(alloc, transport.*, tokens.refresh_token);
        }

        fn logoutIn(
            alloc: Allocator,
            place: pending_revocation.Place,
            transport: oauth_transport.Provider,
            before_revocation: ?oauth.BeforeRevocation,
        ) !LogoutResult {
            const local = try logoutLocallyIn(alloc, place);
            defer if (local.refresh_token) |token| secret.zeroAndFree(alloc, token);
            var result = local.result;
            if (local.refresh_token) |token| {
                if (before_revocation) |notice| notice.run(notice.context);
                revoke(alloc, transport, token) catch |err| {
                    debug_trace.logf("auth", "{s} logout revocation failed err={s}", .{ trace_label, @errorName(err) });
                    result.revocation_failed = true;
                    result.retry_kept = local.kept != null and pending_revocation.retryable(err);
                    if (local.kept != null and !result.retry_kept) pending_revocation.forgetIn(alloc, place, token);
                    return result;
                };
                if (local.kept != null) pending_revocation.forgetIn(alloc, place, token);
            }
            return result;
        }

        fn logoutLocallyIn(alloc: Allocator, place: pending_revocation.Place) !LocalLogout {
            var mutation = (try store.beginExistingMutation()) orelse return .{ .result = .{
                .deletion = .missing,
                .revocation_failed = false,
            } };
            defer mutation.deinit();
            var revocation_failed = false;
            var refresh_token: ?[]u8 = null;
            errdefer if (refresh_token) |token| secret.zeroAndFree(alloc, token);
            var kept: ?pending_revocation.Lease = null;
            const loaded_session = mutation.load(alloc) catch |err| blk: {
                debug_trace.logf("auth", "{s} logout could not load the saved credential err={s}", .{ trace_label, @errorName(err) });
                revocation_failed = true;
                break :blk null;
            };
            if (loaded_session) |loaded| {
                var session = loaded;
                defer session.deinit(alloc);
                refresh_token = try alloc.dupe(u8, session.refresh_token);
                kept = pending_revocation.keepIn(alloc, place, .{ .refresh_token = session.refresh_token });
            }
            const deletion = mutation.delete() catch |err| {
                if (kept != null) pending_revocation.forgetIn(alloc, place, refresh_token.?);
                return err;
            };
            return .{
                .result = .{
                    .deletion = deletion,
                    .revocation_failed = revocation_failed,
                },
                .refresh_token = refresh_token,
                .kept = kept,
            };
        }
    };
}

const testing = std.testing;

const max_token_bytes = 64;

const Recorder = struct {
    answer: anyerror!void = {},
    revoke_calls: usize = 0,
    notice_runs: usize = 0,
    token_buf: [max_token_bytes]u8 = undefined,
    token_len: usize = 0,

    fn tokenSeen(self: *const Recorder) []const u8 {
        return self.token_buf[0..self.token_len];
    }
};
