const std = @import("std");
const recovery = @import("../recovery/recovery.zig");
const stream_provider = @import("../agent/stream_provider.zig");
const types = @import("../shared/types.zig");

pub const default_budget_ms: u64 = 2 * 60 * 1_000;
pub const min_test_budget_ms: u64 = 100;

pub fn budgetFromValue(value: ?[]const u8) u64 {
    const text = value orelse return default_budget_ms;
    const parsed = std.fmt.parseInt(u64, text, 10) catch return default_budget_ms;
    if (parsed < min_test_budget_ms or parsed > default_budget_ms) return default_budget_ms;
    return parsed;
}

pub const Failure = struct {
    kind: Kind,
    error_name: []const u8 = "",
    http_status: u16 = 0,
    retry_after_ms: ?u32 = null,

    pub const Kind = enum {
        offline,
        dropped,
        timed_out,
        server,
        rate_limited,
        sign_in,
        rejected,
        content_filter,
    };

    pub fn temporary(self: Failure) bool {
        return recoveryKind(self.kind) != null;
    }

    pub fn ofHttpStatus(code: u16, retry_after_seconds: ?u64) Failure {
        const kind: Kind = if (code == 401 or code == 403)
            .sign_in
        else if (code == 408 or code == 425)
            .dropped
        else if (code == 429)
            .rate_limited
        else if (types.isRetryableServerStatus(code))
            .server
        else
            .rejected;
        return .{ .kind = kind, .http_status = code, .retry_after_ms = retryAfterMs(kind, retry_after_seconds) };
    }

    pub fn ofProvider(failed: stream_provider.Failure) Failure {
        var failure: Failure = if (failed.http_status) |status|
            .ofHttpStatus(@backingInt(status), failed.retry_after_seconds)
        else switch (failed.kind) {
            .rate_limited => .{ .kind = .rate_limited, .retry_after_ms = retryAfterMs(.rate_limited, failed.retry_after_seconds) },
            .server_error, .bad_gateway, .unavailable, .gateway_timeout => .{ .kind = .server, .retry_after_ms = retryAfterMs(.server, failed.retry_after_seconds) },
            .unauthorized, .forbidden => .{ .kind = .sign_in },
            .invalid_request, .request_too_large, .quota_exhausted, .provider_error => .{ .kind = .rejected },
        };
        if (failed.kind == .quota_exhausted or failed.daily_limit or failed.needs_account_change) {
            failure.kind = .rejected;
            failure.retry_after_ms = null;
        }
        failure.error_name = @tagName(failed.kind);
        return failure;
    }

    pub fn ofFinishReason(reason: ?types.ProviderFinishReason) ?Failure {
        return switch (reason orelse return null) {
            .content_filter => .{ .kind = .content_filter, .error_name = "content_filter" },
            .provider_error => .{ .kind = .server, .error_name = "provider_error" },
            .stop, .length, .tool_calls, .other => null,
        };
    }

    pub fn ofError(err: anyerror, network: ?stream_provider.NetworkFailureCause) Failure {
        const kind: Kind = if (err == error.Timeout)
            .timed_out
        else if (network) |cause| switch (cause) {
            .connectivity_lost => .offline,
            .transport_interrupted, .stream_stalled, .unreadable_reply, .unnamed_os_error => .dropped,
        } else .rejected;
        return .{ .kind = kind, .error_name = @errorName(err) };
    }
};

fn retryAfterMs(kind: Failure.Kind, seconds: ?u64) ?u32 {
    if (kind != .rate_limited and kind != .server) return null;
    const value = seconds orelse return null;
    if (value == 0) return null;
    return @intCast(@min(value *| 1_000, std.math.maxInt(u32)));
}

fn recoveryKind(kind: Failure.Kind) ?recovery.Failure.Kind {
    return switch (kind) {
        .offline => .offline,
        .dropped, .timed_out => .dropped,
        .server => .server,
        .rate_limited => .rate_limited,
        .sign_in, .rejected, .content_filter => null,
    };
}

const review_cause = "Waiting for safety review";

pub const Status = recovery.Status;

pub const Retry = struct {
    budget_ms: u64 = default_budget_ms,
    state: recovery.State = .{},
    started: bool = false,
    pending: ?Planned = null,

    pub const Planned = struct {
        status: Status,
        attempt: u16,
    };

    pub const Next = enum {
        wait,
        stop,
    };

    pub fn failed(self: *Retry, failure: Failure, now_ms: u64) Next {
        const kind = recoveryKind(failure.kind) orelse return .stop;
        if (!self.started) {
            _ = recovery.step(&self.state, .{ .start = .{ .retry_budget_ms = self.budget_ms } }, now_ms);
            self.started = true;
        }
        const plan = recovery.step(&self.state, .{ .failed = .{
            .kind = kind,
            .retry_after_ms = failure.retry_after_ms,
            .cause_text = review_cause,
        } }, now_ms);
        if (plan.finish != null or plan.send != null) return .stop;
        self.note(plan);
        return .wait;
    }

    pub fn due(self: *Retry, now_ms: u64) bool {
        const plan = recovery.step(&self.state, .tick, now_ms);
        self.note(plan);
        return plan.send != null;
    }

    pub fn takeStatus(self: *Retry) ?Planned {
        const planned = self.pending;
        self.pending = null;
        return planned;
    }

    pub fn nextTry(self: *const Retry) ?u16 {
        return recovery.nextAutomaticTry(&self.state);
    }

    fn note(self: *Retry, plan: recovery.Plan) void {
        const status = plan.status orelse return;
        self.pending = .{ .status = status, .attempt = recovery.currentTry(&self.state) };
    }
};

const testing = std.testing;
