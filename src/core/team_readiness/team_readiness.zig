const std = @import("std");

pub const max_tries_per_team: u8 = 2;

pub const retry_wait_ms: u32 = 1_000;

pub const max_checked_teams: usize = 16;

pub const max_checks_in_flight: usize = 4;

pub const max_check_wait_ms: u32 = 4_000;

pub const LimitedBy = struct {
    scope: bool = false,
    mfa: bool = false,
    invalidated: bool = false,
};

pub const Listed = struct {
    limited: bool = false,
    limited_by: LimitedBy = .{},
    saml_enforced: bool = false,
};

pub const Answer = union(enum) {
    models: usize,
    http_status: u16,
    no_answer,
};

pub const Refusal = enum {
    no_access,
    login_not_accepted_here,
    no_models,
    refused,
};

pub const State = union(enum) {
    unchecked,
    usable,
    refused: struct { reason: Refusal, http_status: u16 },
    needs_team_sign_in: struct { saml: bool },
    busy: struct { http_status: u16 },

    fn offerable(self: State) bool {
        return switch (self) {
            .unchecked, .usable, .busy => true,
            .refused, .needs_team_sign_in => false,
        };
    }
};

pub fn fromList(listed: Listed) State {
    if (!listed.limited) return .unchecked;
    return .{ .needs_team_sign_in = .{ .saml = listed.saml_enforced } };
}

pub const Next = union(enum) {
    settled: State,
    retry_after_ms: u32,
};

pub fn afterAnswer(tries_before: u8, answer: Answer) Next {
    const passing_status: u16 = switch (answer) {
        .models => |count| return .{ .settled = if (count > 0)
            .usable
        else
            .{ .refused = .{ .reason = .no_models, .http_status = 200 } } },
        .no_answer => 0,
        .http_status => |status| switch (status) {
            401 => return refusedWith(.login_not_accepted_here, status),
            403 => return refusedWith(.no_access, status),
            429, 500...599 => status,
            else => return refusedWith(.refused, status),
        },
    };
    if (tries_before + 1 < max_tries_per_team) return .{ .retry_after_ms = retry_wait_ms };
    return .{ .settled = .{ .busy = .{ .http_status = passing_status } } };
}

fn refusedWith(reason: Refusal, status: u16) Next {
    return .{ .settled = .{ .refused = .{ .reason = reason, .http_status = status } } };
}

pub fn loginRefusedEverywhere(rows: anytype) bool {
    var asked: usize = 0;
    for (rows) |row| switch (row.state) {
        .needs_team_sign_in => {},
        .refused => |refused| {
            if (refused.reason != .login_not_accepted_here) return false;
            asked += 1;
        },
        .unchecked, .usable, .busy => return false,
    };
    return asked > 0;
}

pub fn defaultIndex(rows: anytype, saved: ?usize) usize {
    if (saved) |index| {
        if (index < rows.len and rows[index].state.offerable()) return index;
    }
    for (rows, 0..) |row, index| {
        if (row.state.offerable()) return index;
    }
    if (saved) |index| {
        if (index < rows.len and rows[index].state == .needs_team_sign_in) return index;
    }
    for (rows, 0..) |row, index| {
        if (row.state == .needs_team_sign_in) return index;
    }
    return if (saved) |index| (if (index < rows.len) index else 0) else 0;
}

pub fn rowMark(state: State) []const u8 {
    return switch (state) {
        .usable, .unchecked => "",
        .busy => "AI Gateway busy",
        .needs_team_sign_in => |needs| if (needs.saml) "needs SSO sign-in" else "needs sign-in",
        .refused => |refused| switch (refused.reason) {
            .no_access => "no access",
            .login_not_accepted_here => "no access (HTTP 401)",
            .no_models => "no models",
            .refused => "refused by AI Gateway",
        },
    };
}

pub const PickPlan = enum {
    switch_now,
    switch_with_warning,
    check_first,
    show_refusal,
    sign_in_to_team,
};

pub fn pickPlan(state: State) PickPlan {
    return switch (state) {
        .usable => .switch_now,
        .busy => .switch_with_warning,
        .unchecked => .check_first,
        .refused => .show_refusal,
        .needs_team_sign_in => .sign_in_to_team,
    };
}

pub const SignInPlan = enum {
    select,
    select_with_warning,
    keep_old_still_limited,
    keep_old_refused,
    keep_old_team_missing,
};

pub fn afterTeamSignIn(target_with_new_login: ?State) SignInPlan {
    const state = target_with_new_login orelse return .keep_old_team_missing;
    return switch (state) {
        .usable => .select,
        .busy, .unchecked => .select_with_warning,
        .needs_team_sign_in => .keep_old_still_limited,
        .refused => .keep_old_refused,
    };
}

pub fn savesNewLogin(plan: SignInPlan) bool {
    return switch (plan) {
        .select, .select_with_warning => true,
        .keep_old_still_limited, .keep_old_refused, .keep_old_team_missing => false,
    };
}

pub fn lostWithNewLogin(with_old_login: State, with_new_login: ?State) bool {
    if (with_old_login != .usable) return false;
    const now = with_new_login orelse return true;
    return now == .refused or now == .needs_team_sign_in;
}

test "the team list alone decides which teams need a sign-in and get no request" {
    try std.testing.expectEqual(State.unchecked, fromList(.{}));
    try std.testing.expectEqualDeep(
        State{ .needs_team_sign_in = .{ .saml = true } },
        fromList(.{ .limited = true, .limited_by = .{ .scope = true }, .saml_enforced = true }),
    );
    try std.testing.expectEqualDeep(
        State{ .needs_team_sign_in = .{ .saml = false } },
        fromList(.{ .limited = true, .limited_by = .{ .mfa = true } }),
    );
    try std.testing.expectEqual(State.unchecked, fromList(.{ .saml_enforced = true }));
}

test "only a lasting answer refuses a team, and a passing failure is asked again within the cap" {
    const cases = [_]struct { tries_before: u8, answer: Answer, want: Next }{
        .{ .tries_before = 0, .answer = .{ .models = 270 }, .want = .{ .settled = .usable } },
        .{ .tries_before = 0, .answer = .{ .models = 0 }, .want = .{ .settled = .{ .refused = .{ .reason = .no_models, .http_status = 200 } } } },
        .{ .tries_before = 0, .answer = .{ .http_status = 401 }, .want = .{ .settled = .{ .refused = .{ .reason = .login_not_accepted_here, .http_status = 401 } } } },
        .{ .tries_before = 0, .answer = .{ .http_status = 403 }, .want = .{ .settled = .{ .refused = .{ .reason = .no_access, .http_status = 403 } } } },
        .{ .tries_before = 0, .answer = .{ .http_status = 402 }, .want = .{ .settled = .{ .refused = .{ .reason = .refused, .http_status = 402 } } } },
        .{ .tries_before = 0, .answer = .{ .http_status = 429 }, .want = .{ .retry_after_ms = retry_wait_ms } },
        .{ .tries_before = 0, .answer = .{ .http_status = 503 }, .want = .{ .retry_after_ms = retry_wait_ms } },
        .{ .tries_before = 0, .answer = .no_answer, .want = .{ .retry_after_ms = retry_wait_ms } },
        .{ .tries_before = 1, .answer = .{ .http_status = 429 }, .want = .{ .settled = .{ .busy = .{ .http_status = 429 } } } },
        .{ .tries_before = 1, .answer = .{ .http_status = 503 }, .want = .{ .settled = .{ .busy = .{ .http_status = 503 } } } },
        .{ .tries_before = 1, .answer = .no_answer, .want = .{ .settled = .{ .busy = .{ .http_status = 0 } } } },
        .{ .tries_before = 1, .answer = .{ .models = 3 }, .want = .{ .settled = .usable } },
    };
    for (cases) |case| try std.testing.expectEqualDeep(case.want, afterAnswer(case.tries_before, case.answer));
}

test "no answer sequence asks a team more than max_tries_per_team times" {
    const answers = [_]Answer{ .{ .http_status = 429 }, .{ .http_status = 500 }, .{ .http_status = 599 }, .no_answer };
    for (answers) |first| for (answers) |second| for (answers) |third| {
        var tries: u8 = 0;
        const sequence = [_]Answer{ first, second, third };
        for (sequence) |answer| {
            const next = afterAnswer(tries, answer);
            tries += 1;
            if (next == .settled) break;
        }
        try std.testing.expect(tries <= max_tries_per_team);
    };
}

const TestRow = struct { state: State };

fn testRows(comptime states: []const State) [states.len]TestRow {
    var rows: [states.len]TestRow = undefined;
    for (states, 0..) |state, index| rows[index] = .{ .state = state };
    return rows;
}

test "a 401 on one team is that team's refusal; a 401 on every asked team is the login's" {
    const refused_401: State = .{ .refused = .{ .reason = .login_not_accepted_here, .http_status = 401 } };
    const sso: State = .{ .needs_team_sign_in = .{ .saml = true } };
    try std.testing.expect(loginRefusedEverywhere(&testRows(&.{ refused_401, refused_401, sso })));
    try std.testing.expect(!loginRefusedEverywhere(&testRows(&.{ refused_401, .usable })));
    try std.testing.expect(!loginRefusedEverywhere(&testRows(&.{ refused_401, .{ .busy = .{ .http_status = 503 } } })));
    try std.testing.expect(!loginRefusedEverywhere(&testRows(&.{ refused_401, .{ .refused = .{ .reason = .no_access, .http_status = 403 } } })));
    try std.testing.expect(!loginRefusedEverywhere(&testRows(&.{ refused_401, .unchecked })));
    try std.testing.expect(!loginRefusedEverywhere(&testRows(&.{ sso, sso })));
    try std.testing.expect(!loginRefusedEverywhere(&testRows(&.{})));
}

test "the default row is never a team fx knows it cannot use while another row may serve" {
    const refused: State = .{ .refused = .{ .reason = .no_access, .http_status = 403 } };
    const sso: State = .{ .needs_team_sign_in = .{ .saml = true } };
    const busy: State = .{ .busy = .{ .http_status = 503 } };
    const cases = [_]struct { rows: []const TestRow, saved: ?usize, want: usize }{
        .{ .rows = &testRows(&.{ sso, .usable }), .saved = 0, .want = 1 },
        .{ .rows = &testRows(&.{ .usable, refused }), .saved = 1, .want = 0 },
        .{ .rows = &testRows(&.{ refused, busy }), .saved = 0, .want = 1 },
        .{ .rows = &testRows(&.{ .usable, busy }), .saved = 1, .want = 1 },
        .{ .rows = &testRows(&.{ .usable, .usable }), .saved = null, .want = 0 },
        .{ .rows = &testRows(&.{ refused, sso }), .saved = 0, .want = 1 },
        .{ .rows = &testRows(&.{ sso, refused, sso }), .saved = 2, .want = 2 },
        .{ .rows = &testRows(&.{ refused, refused }), .saved = 1, .want = 1 },
        .{ .rows = &testRows(&.{ refused, refused }), .saved = 9, .want = 0 },
    };
    for (cases) |case| try std.testing.expectEqual(case.want, defaultIndex(case.rows, case.saved));
}

test "a team row shows a mark only when fx cannot use the team as it is" {
    try std.testing.expectEqualStrings("", rowMark(.usable));
    try std.testing.expectEqualStrings("", rowMark(.unchecked));
    try std.testing.expectEqualStrings("AI Gateway busy", rowMark(.{ .busy = .{ .http_status = 503 } }));
    try std.testing.expectEqualStrings("needs SSO sign-in", rowMark(.{ .needs_team_sign_in = .{ .saml = true } }));
    try std.testing.expectEqualStrings("needs sign-in", rowMark(.{ .needs_team_sign_in = .{ .saml = false } }));
    try std.testing.expectEqualStrings("no access", rowMark(.{ .refused = .{ .reason = .no_access, .http_status = 403 } }));
    try std.testing.expectEqualStrings("no access (HTTP 401)", rowMark(.{ .refused = .{ .reason = .login_not_accepted_here, .http_status = 401 } }));
    try std.testing.expectEqualStrings("no models", rowMark(.{ .refused = .{ .reason = .no_models, .http_status = 200 } }));
    try std.testing.expectEqualStrings("refused by AI Gateway", rowMark(.{ .refused = .{ .reason = .refused, .http_status = 402 } }));
}

test "every state has exactly one pick plan" {
    try std.testing.expectEqual(PickPlan.switch_now, pickPlan(.usable));
    try std.testing.expectEqual(PickPlan.switch_with_warning, pickPlan(.{ .busy = .{ .http_status = 0 } }));
    try std.testing.expectEqual(PickPlan.check_first, pickPlan(.unchecked));
    try std.testing.expectEqual(PickPlan.show_refusal, pickPlan(.{ .refused = .{ .reason = .no_models, .http_status = 200 } }));
    try std.testing.expectEqual(PickPlan.sign_in_to_team, pickPlan(.{ .needs_team_sign_in = .{ .saml = true } }));
}

test "a team sign-in replaces the login only when the new login can use the team" {
    try std.testing.expectEqual(SignInPlan.select, afterTeamSignIn(.usable));
    try std.testing.expectEqual(SignInPlan.select_with_warning, afterTeamSignIn(.{ .busy = .{ .http_status = 503 } }));
    try std.testing.expectEqual(SignInPlan.select_with_warning, afterTeamSignIn(.unchecked));
    try std.testing.expectEqual(SignInPlan.keep_old_still_limited, afterTeamSignIn(.{ .needs_team_sign_in = .{ .saml = true } }));
    try std.testing.expectEqual(SignInPlan.keep_old_refused, afterTeamSignIn(.{ .refused = .{ .reason = .no_access, .http_status = 403 } }));
    try std.testing.expectEqual(SignInPlan.keep_old_team_missing, afterTeamSignIn(null));
}

test "only a plan that selects the team saves the new login" {
    try std.testing.expect(savesNewLogin(.select));
    try std.testing.expect(savesNewLogin(.select_with_warning));
    try std.testing.expect(!savesNewLogin(.keep_old_still_limited));
    try std.testing.expect(!savesNewLogin(.keep_old_refused));
    try std.testing.expect(!savesNewLogin(.keep_old_team_missing));
}

test "a team the old login could use and the new one cannot is reported as lost" {
    try std.testing.expect(lostWithNewLogin(.usable, .{ .needs_team_sign_in = .{ .saml = true } }));
    try std.testing.expect(lostWithNewLogin(.usable, null));
    try std.testing.expect(lostWithNewLogin(.usable, .{ .refused = .{ .reason = .login_not_accepted_here, .http_status = 401 } }));
    try std.testing.expect(!lostWithNewLogin(.usable, .usable));
    try std.testing.expect(!lostWithNewLogin(.usable, .{ .busy = .{ .http_status = 429 } }));
    try std.testing.expect(!lostWithNewLogin(.{ .needs_team_sign_in = .{ .saml = true } }, null));
}
