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
