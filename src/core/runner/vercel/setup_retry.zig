const std = @import("std");

pub const max_sends: u8 = 2;
pub const retry_wait_ms: i64 = 500;
pub const budget_ms: i64 = 20_000;
pub const min_retry_deadline_ms: i64 = 1_000;

pub const Result = union(enum) {
    status: u16,
    no_answer,
    stopped,
};

pub const Send = struct {
    method: std.http.Method,
    result: Result,
    sends: u8,
    elapsed_ms: i64,
    request_deadline_ms: i64,
};

pub const Plan = union(enum) {
    done,
    send_again: struct { wait_ms: i64, deadline_ms: i64 },
};

pub fn plan(send: Send) Plan {
    if (!send.method.safe()) return .done;
    if (send.request_deadline_ms <= 0) return .done;
    if (send.sends >= max_sends) return .done;
    if (!mayPass(send.result)) return .done;
    const left_ms = budget_ms - send.elapsed_ms - retry_wait_ms;
    const deadline_ms = @min(send.request_deadline_ms, left_ms);
    if (deadline_ms < @min(min_retry_deadline_ms, send.request_deadline_ms)) return .done;
    return .{ .send_again = .{ .wait_ms = retry_wait_ms, .deadline_ms = deadline_ms } };
}

fn mayPass(result: Result) bool {
    return switch (result) {
        .no_answer => true,
        .stopped => false,
        .status => |code| code == 408 or code == 429 or (code >= 500 and code <= 599),
    };
}

const testing = std.testing;
