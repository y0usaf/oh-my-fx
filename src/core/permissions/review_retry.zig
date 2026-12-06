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

fn waitEnds(retry: *Retry, from_ms: u64) u64 {
    var now = from_ms;
    while (!retry.due(now)) now += 100;
    return now;
}

test "offline sends wait 1, 2, then 5 seconds, and the review stops past two minutes" {
    var retry: Retry = .{};
    const offline: Failure = .{ .kind = .offline, .error_name = "ConnectionRefused" };
    var now: u64 = 1_000_000;
    const expected = [_]u64{ 1_000, 2_000, 5_000, 5_000 };
    for (expected) |wait_ms| {
        try testing.expectEqual(Retry.Next.wait, retry.failed(offline, now));
        const ended = waitEnds(&retry, now);
        try testing.expectEqual(now + wait_ms, ended);
        now = ended;
    }
    var sends: usize = expected.len;
    while (retry.failed(offline, now) == .wait) {
        now = waitEnds(&retry, now);
        sends += 1;
    }
    try testing.expectEqual(@as(usize, 25), sends);
    try testing.expect(now - 1_000_000 <= default_budget_ms);
    try testing.expect(now - 1_000_000 + 5_000 > default_budget_ms);
}

test "server failures back off from 1 to 30 seconds and keep at least 80 percent of each wait" {
    var retry: Retry = .{};
    const failure = Failure.ofHttpStatus(503, null);
    try testing.expectEqual(Failure.Kind.server, failure.kind);
    const steps = [_]u64{ 1_000, 2_000, 4_000, 8_000, 16_000, 30_000, 30_000 };
    var now: u64 = 5_000;
    for (steps) |base| {
        try testing.expectEqual(Retry.Next.wait, retry.failed(failure, now));
        const waited = waitEnds(&retry, now) - now;
        try testing.expect(waited <= base + 100);
        try testing.expect(waited >= base * 80 / 100);
        now += waited;
    }
    while (retry.failed(failure, now) == .wait) {
        const ended = waitEnds(&retry, now);
        try testing.expect(ended - now <= 30_000);
        now = ended;
    }
    try testing.expect(now - 5_000 <= default_budget_ms);
    try testing.expect(now - 5_000 + 30_000 > default_budget_ms * 80 / 100);
}

test "a rate limit waits for its Retry-After" {
    var retry: Retry = .{};
    const failure = Failure.ofHttpStatus(429, 7);
    try testing.expectEqual(Failure.Kind.rate_limited, failure.kind);
    try testing.expectEqual(@as(?u32, 7_000), failure.retry_after_ms);
    try testing.expectEqual(Retry.Next.wait, retry.failed(failure, 0));
    try testing.expect(!retry.due(6_900));
    try testing.expect(retry.due(7_000));
    var long: Retry = .{};
    try testing.expectEqual(Retry.Next.stop, long.failed(Failure.ofHttpStatus(429, 600), 0));
}

test "sign-in, refused, and content-filter failures never send again" {
    const failures = [_]Failure{
        Failure.ofHttpStatus(401, null),
        Failure.ofHttpStatus(403, null),
        Failure.ofHttpStatus(400, null),
        Failure.ofHttpStatus(404, null),
        Failure.ofHttpStatus(501, null),
        .{ .kind = .content_filter, .error_name = "content_filter" },
        Failure.ofError(error.TlsCertificateNotVerified, null),
    };
    for (failures) |failure| {
        var retry: Retry = .{};
        try testing.expect(!failure.temporary());
        try testing.expectEqual(Retry.Next.stop, retry.failed(failure, 0));
    }
}

test "transport errors map to the failure kinds the main chat uses" {
    try testing.expectEqual(Failure.Kind.timed_out, Failure.ofError(error.Timeout, .transport_interrupted).kind);
    try testing.expectEqual(Failure.Kind.offline, Failure.ofError(error.ConnectionSetupTimedOut, .connectivity_lost).kind);
    try testing.expectEqual(Failure.Kind.dropped, Failure.ofError(error.ConnectionResetByPeer, .transport_interrupted).kind);
    try testing.expectEqual(Failure.Kind.dropped, Failure.ofError(error.StreamStalled, .stream_stalled).kind);
    try testing.expectEqualStrings("ConnectionSetupTimedOut", Failure.ofError(error.ConnectionSetupTimedOut, .connectivity_lost).error_name);
    try testing.expectEqual(Failure.Kind.dropped, Failure.ofHttpStatus(408, null).kind);
    try testing.expectEqual(@as(u16, 503), Failure.ofHttpStatus(503, 3).http_status);
    try testing.expectEqual(@as(?u32, 3_000), Failure.ofHttpStatus(503, 3).retry_after_ms);
    try testing.expectEqual(@as(?u32, null), Failure.ofHttpStatus(401, 3).retry_after_ms);
    for ([_]Failure.Kind{ .offline, .dropped, .timed_out, .server, .rate_limited }) |kind| {
        try testing.expect((Failure{ .kind = kind }).temporary());
    }
}

test "a completion that a filter or the provider ended is a failure, and only the provider's is sent again" {
    const filtered = Failure.ofFinishReason(.content_filter).?;
    try testing.expectEqual(Failure.Kind.content_filter, filtered.kind);
    try testing.expect(!filtered.temporary());
    const provider = Failure.ofFinishReason(.provider_error).?;
    try testing.expectEqual(Failure.Kind.server, provider.kind);
    try testing.expectEqualStrings("provider_error", provider.error_name);
    try testing.expect(provider.temporary());
    for ([_]?types.ProviderFinishReason{ null, .stop, .length, .tool_calls, .other }) |reason| {
        try testing.expectEqual(@as(?Failure, null), Failure.ofFinishReason(reason));
    }
}

test "a provider's failed answer is sent again only when waiting can help" {
    const Case = struct { failed: stream_provider.Failure, kind: Failure.Kind };
    const cases = [_]Case{
        .{ .failed = .{ .kind = .rate_limited, .http_status = .too_many_requests, .retry_after_seconds = 4 }, .kind = .rate_limited },
        .{ .failed = .{ .kind = .unavailable, .http_status = .service_unavailable }, .kind = .server },
        .{ .failed = .{ .kind = .unauthorized, .http_status = .unauthorized }, .kind = .sign_in },
        .{ .failed = .{ .kind = .invalid_request, .http_status = .bad_request }, .kind = .rejected },
        .{ .failed = .{ .kind = .quota_exhausted, .http_status = .too_many_requests }, .kind = .rejected },
        .{ .failed = .{ .kind = .bad_gateway }, .kind = .server },
    };
    for (cases) |case| try testing.expectEqual(case.kind, Failure.ofProvider(case.failed).kind);
    try testing.expectEqual(@as(?u32, 4_000), Failure.ofProvider(cases[0].failed).retry_after_ms);
    try testing.expectEqual(@as(?u32, null), Failure.ofProvider(cases[4].failed).retry_after_ms);
    try testing.expectEqualStrings("unavailable", Failure.ofProvider(cases[1].failed).error_name);
}

test "the retry budget reads only test values up to two minutes" {
    try testing.expectEqual(default_budget_ms, budgetFromValue(null));
    try testing.expectEqual(@as(u64, 1_500), budgetFromValue("1500"));
    try testing.expectEqual(default_budget_ms, budgetFromValue("99"));
    try testing.expectEqual(default_budget_ms, budgetFromValue("120001"));
    try testing.expectEqual(default_budget_ms, budgetFromValue("soon"));
}

test "a review's wait counts down to its next try, then names the try it sends, in the main chat's wording" {
    var retry: Retry = .{};
    try testing.expectEqual(@as(?Retry.Planned, null), retry.takeStatus());
    try testing.expectEqual(Retry.Next.wait, retry.failed(Failure.ofHttpStatus(503, 3), 0));
    const waiting = retry.takeStatus().?;
    try testing.expectEqual(Status.Kind.waiting, waiting.status.kind);
    try testing.expectEqualStrings("Waiting for safety review · retrying in 3s (try 2)", waiting.status.text.slice());
    try testing.expectEqual(@as(u16, 1), waiting.attempt);
    try testing.expectEqual(@as(?u16, 2), retry.nextTry());
    try testing.expect(!retry.due(500));
    try testing.expectEqual(@as(?Retry.Planned, null), retry.takeStatus());
    const expected = [_][]const u8{
        "Waiting for safety review · retrying in 2s (try 2)",
        "Waiting for safety review · retrying in 1s (try 2)",
    };
    for (expected, 1..) |text, second| {
        try testing.expect(!retry.due(second * 1_000));
        const counted = retry.takeStatus().?;
        try testing.expectEqual(Status.Kind.waiting, counted.status.kind);
        try testing.expectEqualStrings(text, counted.status.text.slice());
        try testing.expectEqual(@as(u16, 1), counted.attempt);
    }
    try testing.expect(retry.due(3_000));
    const resending = retry.takeStatus().?;
    try testing.expectEqual(Status.Kind.retrying, resending.status.kind);
    try testing.expectEqualStrings("Waiting for safety review · retrying (try 2)", resending.status.text.slice());
    try testing.expectEqual(@as(u16, 2), resending.attempt);
    try testing.expectEqual(@as(?Retry.Planned, null), retry.takeStatus());
    try testing.expectEqual(Retry.Next.wait, retry.failed(.{ .kind = .offline, .error_name = "ConnectionRefused" }, 3_500));
    const again = retry.takeStatus().?;
    try testing.expectEqualStrings("Waiting for safety review · retrying in 1s (try 3)", again.status.text.slice());
    try testing.expectEqual(@as(u16, 2), again.attempt);
    try testing.expectEqual(@as(?u16, 3), retry.nextTry());
}

test "a review that stops plans no status line" {
    var retry: Retry = .{};
    try testing.expectEqual(Retry.Next.stop, retry.failed(Failure.ofHttpStatus(401, null), 0));
    try testing.expectEqual(@as(?Retry.Planned, null), retry.takeStatus());
    var long: Retry = .{};
    try testing.expectEqual(Retry.Next.stop, long.failed(Failure.ofHttpStatus(429, 600), 0));
    try testing.expectEqual(@as(?Retry.Planned, null), long.takeStatus());
}
