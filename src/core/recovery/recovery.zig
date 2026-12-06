const std = @import("std");

pub fn step(state: *State, event: Event, now_ms: u64) Plan {
    return switch (event) {
        .start => |start| onStart(state, start, now_ms),
        .responding => onResponding(state),
        .succeeded => onSucceeded(state),
        .failed => |failure| onFailed(state, failure, now_ms),
        .tick => onTick(state, now_ms),
        .user_continue => onUserContinue(state, now_ms),
        .sign_in_closed => onSignInClosed(state, now_ms),
        .user_cancel => onUserCancel(state),
        .closing => onClosing(state, now_ms),
    };
}

pub const Event = union(enum) {
    start: Start,
    responding,
    succeeded,
    failed: Failure,
    tick,
    user_continue,
    sign_in_closed,
    user_cancel,
    closing,
};

pub const Start = struct {
    resume_from: ?Record = null,
    fast: bool = false,
    crashes: u8 = 0,
    continues: bool = false,
    retry_budget_ms: ?u64 = null,
};

pub const Failure = struct {
    kind: Kind,
    retry_after_ms: ?u32 = null,
    updates_refused: bool = false,
    cause_text: ?[]const u8 = null,

    pub const Kind = enum(u8) {
        offline = 1,
        dropped,
        server,
        rate_limited,
        too_long,
        rejected,
        sign_in,
        quota,
        daily_limit,
        content_filter,
        unreadable,
        refused,
    };
};

pub const Plan = struct {
    save: ?Record = null,
    send: ?Send = null,
    status: ?Status = null,
    finish: ?Finish = null,
};

pub const Send = packed struct {
    compact_first: bool = false,
    no_fast: bool = false,
    no_effort_updates: bool = false,
};

pub const Finish = enum { succeeded, cancelled, failed, crash_loop };

pub const Record = [32]u8;

pub const Status = struct {
    kind: Kind,
    need: ?Need = null,
    text: Text = .{},
    short: Text = .{},

    pub const Kind = enum { clear, waiting, retrying, need_user };

    pub const Need = enum(u8) {
        sign_in = 1,
        quota,
        content_filter,
        rejected,
        too_long,
        daily_limit = 8,
    };
};

pub const Text = struct {
    len: u8 = 0,
    bytes: [capacity]u8 = @splat(0),

    pub const capacity = std.math.maxInt(u8);

    pub fn slice(text: *const Text) []const u8 {
        return text.bytes[0..text.len];
    }
};

pub const State = struct {
    phase: Phase = .idle,
    flags: Flags = .{},
    need: ?Status.Need = null,
    attempt: u16 = 0,
    cause: ?Failure.Kind = null,
    cause_text: Text = .{},
    streak: u8 = 0,
    streak_kind: ?Failure.Kind = null,
    backoff_step: u8 = 0,
    offline_step: u8 = 0,
    seed: u32 = 1,
    carried_ms: u32 = 0,
    started_ms: u64 = 0,
    wait_until_ms: u64 = 0,
    fast: bool = false,
    no_effort_updates: bool = false,
    flowing: bool = false,
    retry_label: RetryLabel = .after_failure,
    shown: u32 = 0,
    asked_ms: u64 = 0,
    polling: bool = false,
    continue_pending: bool = false,
    retry_budget_ms: ?u64 = null,
    first_failure_ms: ?u64 = null,
};

const Phase = enum(u8) { idle = 0, sending = 1, waiting = 2, need_user = 3 };

const Flags = packed struct(u8) {
    clean_exit: bool = false,
    no_fast: bool = false,
    compacted: bool = false,
    unused: u5 = 0,
};

const RetryLabel = enum { after_failure, compacting, resuming, after_sign_in, after_user, after_content_filter, without_effort_updates };

const backoff_ms = [_]u32{ 1_000, 2_000, 4_000, 8_000, 16_000, 30_000 };
const offline_ms = [_]u32{ 1_000, 2_000, 5_000 };
const jitter_floor_percent: u32 = 80;
pub const escalate_after: u8 = 3;
pub const crash_loop_after: u8 = 3;
pub const crash_loop_notice = "This turn crashed fx three times, so fx stopped it. Send a message to go on.";
comptime {
    if (crash_loop_after != 3) @compileError("crash_loop_notice says three crashes");
}

pub fn stopsTurn(crashes: u8) bool {
    return crashes >= crash_loop_after;
}

pub const Stop = enum {
    crash,
    close,
    yield,
};

pub fn crashesAfter(before: u8, stop: Stop) u8 {
    return switch (stop) {
        .crash => before +| 1,
        .close, .yield => before,
    };
}

const content_filter_resends: u8 = 3;
const sign_in_poll_ms: u64 = 180_000;
const max_sign_in_wait_seconds: u64 = 999 * 3600 + 59 * 60;
const record_version: u8 = 1;
const short_columns = 46;
pub const max_cause_text_bytes = 160;
pub const default_retry_budget_ms: u64 = 5 * 60 * 1_000;
pub const min_test_retry_budget_ms: u64 = 100;

pub fn retryBudgetFromValue(value: ?[]const u8) u64 {
    const text = value orelse return default_retry_budget_ms;
    const parsed = std.fmt.parseInt(u64, text, 10) catch return default_retry_budget_ms;
    if (parsed < min_test_retry_budget_ms or parsed > default_retry_budget_ms) return default_retry_budget_ms;
    return parsed;
}

fn onStart(state: *State, start: Start, now_ms: u64) Plan {
    if (stopsTurn(start.crashes)) {
        state.* = .{};
        return .{ .finish = .crash_loop };
    }
    if (start.resume_from) |bytes| {
        if (decode(bytes)) |saved| return resumeFrom(state, saved, start, now_ms);
    }
    state.* = .{
        .phase = .sending,
        .attempt = 1,
        .seed = seedFrom(now_ms),
        .started_ms = now_ms,
        .fast = start.fast,
        .retry_budget_ms = start.retry_budget_ms,
    };
    return .{ .save = encode(state, now_ms), .send = .{} };
}

fn resumeFrom(state: *State, saved: State, start: Start, now_ms: u64) Plan {
    state.* = saved;
    state.fast = start.fast;
    state.started_ms = now_ms;
    state.retry_budget_ms = start.retry_budget_ms;
    state.first_failure_ms = null;
    state.flags.clean_exit = false;
    if (saved.phase == .need_user) {
        if (saved.need) |need| return askUser(state, need, now_ms);
    }
    if (start.continues) return sendPlanned(state, now_ms);
    state.retry_label = .resuming;
    return sendNow(state, now_ms, .{});
}

fn onResponding(state: *State) Plan {
    if (state.phase != .sending or state.flowing) return .{};
    state.flowing = true;
    state.polling = false;
    state.continue_pending = false;
    if (state.shown == 0) return .{};
    return .{ .status = show(state, .{ .kind = .clear }) };
}

fn onSucceeded(state: *State) Plan {
    if (state.phase != .sending) return .{};
    const plan: Plan = .{
        .status = if (state.shown != 0) Status{ .kind = .clear } else null,
        .finish = .succeeded,
    };
    state.* = .{};
    return plan;
}

fn onFailed(state: *State, failure: Failure, now_ms: u64) Plan {
    if (state.phase != .sending) return .{};
    state.flowing = false;
    const polled = state.polling;
    const signed_in = state.continue_pending;
    state.polling = false;
    state.continue_pending = false;
    return switch (failure.kind) {
        .offline, .dropped, .unreadable, .server, .rate_limited, .refused => if (polled and !signed_in)
            waitForSignInAgain(state, now_ms)
        else
            waitAfter(state, failure, now_ms),
        .too_long => if (state.flags.compacted) askUser(state, .too_long, now_ms) else compactAndSend(state, now_ms),
        .rejected => if (failure.updates_refused and !state.no_effort_updates)
            resendWithoutEffortUpdates(state, now_ms)
        else
            askUser(state, .rejected, now_ms),
        .sign_in => if (signed_in)
            resendAfterSignIn(state, now_ms)
        else if (polled)
            waitForSignInAgain(state, now_ms)
        else
            askSignIn(state, now_ms),
        .quota => askUser(state, .quota, now_ms),
        .daily_limit => askDailyLimit(state, failure.retry_after_ms, now_ms),
        .content_filter => resendAfterContentFilter(state, now_ms),
    };
}

fn onTick(state: *State, now_ms: u64) Plan {
    return switch (state.phase) {
        .waiting => if (now_ms >= state.wait_until_ms)
            sendNow(state, now_ms, .{})
        else
            refresh(state, waitingStatus(state, now_ms)),
        .sending => if (state.polling)
            refresh(state, signInStatus(state, now_ms))
        else
            .{},
        .need_user => if (state.need != .sign_in)
            .{}
        else if (now_ms >= state.wait_until_ms)
            poll(state, now_ms)
        else
            refresh(state, signInStatus(state, now_ms)),
        .idle => .{},
    };
}

pub fn usesAnswer(state: *const State, event: Event) bool {
    return switch (event) {
        .user_continue => (state.phase == .need_user and state.need != .daily_limit) or (state.phase == .sending and state.polling),
        .sign_in_closed => state.phase == .need_user and state.need == .sign_in,
        else => true,
    };
}

pub fn nextAutomaticTry(state: *const State) ?u16 {
    return switch (state.phase) {
        .sending => if (state.attempt > 1 and !state.polling and resendsOnItsOwn(state.retry_label)) state.attempt else null,
        .waiting => state.attempt +| 1,
        .idle, .need_user => null,
    };
}

fn resendsOnItsOwn(label: RetryLabel) bool {
    return switch (label) {
        .after_failure, .after_content_filter, .without_effort_updates => true,
        .compacting, .resuming, .after_sign_in, .after_user => false,
    };
}

pub fn currentTry(state: *const State) u16 {
    return state.attempt;
}

fn onSignInClosed(state: *State, now_ms: u64) Plan {
    if (state.phase != .need_user or state.need != .sign_in) return .{};
    return poll(state, now_ms);
}

fn onUserContinue(state: *State, now_ms: u64) Plan {
    if (state.phase == .sending and state.polling) {
        state.continue_pending = true;
        return .{};
    }
    if (state.phase != .need_user or state.need == .daily_limit) return .{};
    if (state.streak_kind == .content_filter) state.streak = 0;
    const label: RetryLabel = if (state.need) |need| switch (need) {
        .sign_in => .after_sign_in,
        .quota, .content_filter, .rejected, .too_long => .after_user,
        .daily_limit => unreachable,
    } else .after_user;
    state.need = null;
    state.retry_label = label;
    return sendNow(state, now_ms, .{});
}

fn onUserCancel(state: *State) Plan {
    if (state.phase == .idle) return .{};
    const plan: Plan = .{
        .status = if (state.shown != 0) Status{ .kind = .clear } else null,
        .finish = .cancelled,
    };
    state.* = .{};
    return plan;
}

fn onClosing(state: *State, now_ms: u64) Plan {
    if (state.phase == .idle) return .{};
    state.flags.clean_exit = true;
    return .{ .save = encode(state, now_ms) };
}

fn sendNow(state: *State, now_ms: u64, extra: Send) Plan {
    state.phase = .sending;
    state.flowing = false;
    state.attempt +|= 1;
    const send: Send = .{
        .compact_first = extra.compact_first,
        .no_fast = state.flags.no_fast,
        .no_effort_updates = state.no_effort_updates,
    };
    return .{
        .save = encode(state, now_ms),
        .send = send,
        .status = show(state, retryingStatus(state)),
    };
}

fn sendPlanned(state: *State, now_ms: u64) Plan {
    state.phase = .sending;
    state.flowing = false;
    return .{ .save = encode(state, now_ms), .send = .{ .no_fast = state.flags.no_fast, .no_effort_updates = state.no_effort_updates } };
}

fn waitAfter(state: *State, failure: Failure, now_ms: u64) Plan {
    if (state.first_failure_ms == null) state.first_failure_ms = now_ms;
    state.phase = .waiting;
    noteCause(state, failure.kind, failure.cause_text);
    state.retry_label = .after_failure;
    const delay_ms = switch (failure.kind) {
        .offline => offlineDelay(state),
        .dropped, .unreadable, .server, .rate_limited, .refused => transientDelay(state, failure),
        .too_long, .rejected, .sign_in, .quota, .daily_limit, .content_filter => unreachable,
    };
    const requested_delay_ms: u64 = if (failure.kind != .offline) blk: {
        if (failure.retry_after_ms) |hint| if (hint > 0) break :blk hint;
        break :blk delay_ms;
    } else delay_ms;
    if (state.retry_budget_ms) |budget_ms| {
        const elapsed_ms = now_ms -| state.first_failure_ms.?;
        if (elapsed_ms +| requested_delay_ms > budget_ms) {
            const plan: Plan = .{
                .status = if (state.shown != 0) Status{ .kind = .clear } else null,
                .finish = .failed,
            };
            state.* = .{};
            return plan;
        }
    }
    state.wait_until_ms = now_ms +| delay_ms;
    return .{
        .save = encode(state, now_ms),
        .status = show(state, waitingStatus(state, now_ms)),
    };
}

fn offlineDelay(state: *State) u32 {
    const delay = offline_ms[@min(state.offline_step, offline_ms.len - 1)];
    state.offline_step +|= 1;
    return delay;
}

fn transientDelay(state: *State, failure: Failure) u32 {
    state.offline_step = 0;
    noteStreak(state, failure.kind);
    escalate(state, failure.kind);
    if (failure.retry_after_ms) |hint| {
        if (hint > 0) return @min(hint, backoff_ms[backoff_ms.len - 1]);
    }
    const base = backoff_ms[@min(state.backoff_step, backoff_ms.len - 1)];
    state.backoff_step +|= 1;
    return jittered(state, base);
}

fn compactAndSend(state: *State, now_ms: u64) Plan {
    state.flags.compacted = true;
    noteCause(state, .too_long, null);
    state.retry_label = .compacting;
    return sendNow(state, now_ms, .{ .compact_first = true });
}

fn askDailyLimit(state: *State, reset_after_ms: ?u32, now_ms: u64) Plan {
    state.phase = .need_user;
    state.need = .daily_limit;
    state.flowing = false;
    return .{
        .save = encode(state, now_ms),
        .status = show(state, dailyLimitStatus(reset_after_ms)),
    };
}

fn askUser(state: *State, need: Status.Need, now_ms: u64) Plan {
    if (need == .sign_in) return askSignIn(state, now_ms);
    state.phase = .need_user;
    state.need = need;
    state.flowing = false;
    return .{
        .save = encode(state, now_ms),
        .status = show(state, needStatus(need)),
    };
}

fn askSignIn(state: *State, now_ms: u64) Plan {
    state.asked_ms = now_ms;
    return waitForSignInAgain(state, now_ms);
}

fn waitForSignInAgain(state: *State, now_ms: u64) Plan {
    state.wait_until_ms = now_ms +| sign_in_poll_ms;
    state.phase = .need_user;
    state.need = .sign_in;
    state.flowing = false;
    return .{
        .save = encode(state, now_ms),
        .status = show(state, signInStatus(state, now_ms)),
    };
}

fn poll(state: *State, now_ms: u64) Plan {
    state.phase = .sending;
    state.need = null;
    state.polling = true;
    state.continue_pending = false;
    state.flowing = false;
    state.attempt +|= 1;
    return .{
        .save = encode(state, now_ms),
        .send = .{ .no_fast = state.flags.no_fast, .no_effort_updates = state.no_effort_updates },
        .status = show(state, signInStatus(state, now_ms)),
    };
}

fn resendAfterContentFilter(state: *State, now_ms: u64) Plan {
    noteStreak(state, .content_filter);
    if (state.streak > content_filter_resends) return askUser(state, .content_filter, now_ms);
    noteCause(state, .content_filter, null);
    state.retry_label = .after_content_filter;
    return sendNow(state, now_ms, .{});
}

fn resendWithoutEffortUpdates(state: *State, now_ms: u64) Plan {
    state.no_effort_updates = true;
    noteCause(state, .rejected, null);
    state.retry_label = .without_effort_updates;
    return sendNow(state, now_ms, .{});
}

fn resendAfterSignIn(state: *State, now_ms: u64) Plan {
    state.need = null;
    state.retry_label = .after_sign_in;
    return sendNow(state, now_ms, .{});
}

fn noteCause(state: *State, kind: Failure.Kind, cause_text: ?[]const u8) void {
    state.cause = kind;
    state.cause_text = .{};
    const text = cause_text orelse return;
    if (text.len > max_cause_text_bytes) return;
    @memcpy(state.cause_text.bytes[0..text.len], text);
    state.cause_text.len = @intCast(text.len);
}

fn noteStreak(state: *State, kind: Failure.Kind) void {
    if (state.streak_kind) |previous| {
        if (previous == kind) {
            state.streak +|= 1;
            return;
        }
    }
    state.streak_kind = kind;
    state.streak = 1;
}

fn escalate(state: *State, kind: Failure.Kind) void {
    if (state.streak < escalate_after) return;
    switch (kind) {
        .server => if (state.fast) {
            state.flags.no_fast = true;
        },
        .offline, .dropped, .unreadable, .rate_limited, .too_long, .rejected, .sign_in, .quota, .daily_limit, .content_filter, .refused => {},
    }
}

fn seedFrom(now_ms: u64) u32 {
    const mixed: u32 = @truncate(now_ms ^ (now_ms >> 32));
    return (mixed *% 0x9e3779b9) | 1;
}

fn jittered(state: *State, base_ms: u32) u32 {
    var x = state.seed;
    x ^= x << 13;
    x ^= x >> 17;
    x ^= x << 5;
    state.seed = x;
    const percent = jitter_floor_percent + x % (101 - jitter_floor_percent);
    return @intCast(@as(u64, base_ms) * percent / 100);
}

fn elapsedMs(state: *const State, now_ms: u64) u64 {
    return @as(u64, state.carried_ms) +| (now_ms -| state.started_ms);
}

const content_filter_name = "Blocked by the content filter";

fn causeName(state: *const State) ?[]const u8 {
    if (state.cause_text.len > 0) return state.cause_text.slice();
    const cause = state.cause orelse return null;
    return switch (cause) {
        .offline => "Offline",
        .dropped => "Connection lost",
        .unreadable => "Unreadable reply",
        .server => "Gateway error",
        .refused => "Gateway refused the login",
        .rate_limited => "Rate limited",
        .too_long => "Conversation too long",
        .content_filter => content_filter_name,
        .rejected, .sign_in, .quota, .daily_limit => null,
    };
}

pub fn automaticRetryCause(state: *const State) ?[]const u8 {
    _ = nextAutomaticTry(state) orelse return null;
    return causeName(state);
}

fn reasonText(state: *const State) []const u8 {
    return causeName(state) orelse "Retrying";
}

fn waitingStatus(state: *const State, now_ms: u64) Status {
    const remaining_ms = state.wait_until_ms -| now_ms;
    const next = Clock.of(@max(1, (remaining_ms +| 999) / 1000));
    return .{
        .kind = .waiting,
        .text = textOf("{s} · retrying in {s} (try {d})", .{ reasonText(state), next.slice(), state.attempt +| 1 }),
    };
}

fn retryingStatus(state: *const State) Status {
    const text = switch (state.retry_label) {
        .compacting => constText("Conversation too long · compacting, then retrying"),
        .resuming => textOf("Resuming the interrupted request (try {d})", .{state.attempt}),
        .after_sign_in => textOf("Signed in · retrying (try {d})", .{state.attempt}),
        .after_user => textOf("Retrying (try {d})", .{state.attempt}),
        .without_effort_updates => constText("Retrying without the effort change"),
        .after_content_filter => textOf(content_filter_name ++ " · retrying ({d}/{d})", .{
            state.streak,
            content_filter_resends,
        }),
        .after_failure => if (state.cause == .server and state.flags.no_fast)
            textOf("Gateway error · retrying without Fast (try {d})", .{state.attempt})
        else
            textOf("{s} · retrying (try {d})", .{ reasonText(state), state.attempt }),
    };
    return .{ .kind = .retrying, .text = text };
}

fn signInStatus(state: *const State, now_ms: u64) Status {
    const waited = Clock.of(@min((now_ms -| state.asked_ms) / 1000, max_sign_in_wait_seconds));
    const text = if (state.polling)
        textOf("Sign-in expired · waiting {s} · trying again", .{waited.slice()})
    else
        textOf("Sign-in expired · waiting {s} · next try in {s}", .{
            waited.slice(),
            Clock.of(@max(1, (state.wait_until_ms -| now_ms +| 999) / 1000)).slice(),
        });
    return .{
        .kind = .need_user,
        .need = .sign_in,
        .text = text,
        .short = textOf("Sign-in expired · waiting {s}", .{waited.slice()}),
    };
}

fn dailyLimitStatus(reset_after_ms: ?u32) Status {
    const ms = reset_after_ms orelse return needStatus(.daily_limit);
    if (ms == 0) return needStatus(.daily_limit);
    const secs: u64 = @max(1, (@as(u64, ms) +| 999) / 1000);
    const text = if (secs < 60)
        constText("Daily limit reached · resets in under a minute")
    else blk: {
        const hours = secs / 3_600;
        const minutes = (secs % 3_600) / 60;
        break :blk if (hours > 0 and minutes > 0)
            textOf("Daily limit reached · resets in {d} h {d} min", .{ hours, minutes })
        else if (hours > 0)
            textOf("Daily limit reached · resets in {d} h", .{hours})
        else
            textOf("Daily limit reached · resets in {d} min", .{minutes});
    };
    const short: Text = if (text.len > 46) constText("Daily limit reached") else .{};
    return .{ .kind = .need_user, .need = .daily_limit, .text = text, .short = short };
}

fn needStatus(need: Status.Need) Status {
    return switch (need) {
        .sign_in => needOf(need, "Sign-in expired", ""),
        .quota => needOf(need, "Out of credits", ""),
        .daily_limit => needOf(need, "Daily limit reached", ""),
        .content_filter => needOf(
            need,
            content_filter_name ++ " · press Esc and rephrase",
            "Blocked by content filter · Esc, then rephrase",
        ),
        .rejected => needOf(need, "The provider rejected this request · press Esc", ""),
        .too_long => needOf(
            need,
            "Still too long after compacting · press Esc and shorten your message",
            "Still too long · Esc, then shorten it",
        ),
    };
}

fn needOf(need: Status.Need, comptime text: []const u8, comptime short: []const u8) Status {
    return .{ .kind = .need_user, .need = need, .text = constText(text), .short = constText(short) };
}

fn constText(comptime value: []const u8) Text {
    comptime std.debug.assert(value.len <= Text.capacity);
    var text: Text = .{};
    @memcpy(text.bytes[0..value.len], value);
    text.len = value.len;
    return text;
}

fn textOf(comptime format: []const u8, args: anytype) Text {
    var text: Text = .{};
    const written = std.mem.print(&text.bytes, format, args) catch return constText("Recovering");
    text.len = @intCast(written.len);
    return text;
}

const Clock = struct {
    bytes: [24]u8 = @splat(0),
    len: u8 = 0,

    fn of(seconds: u64) Clock {
        var clock: Clock = .{};
        const written = (if (seconds < 60)
            std.mem.print(&clock.bytes, "{d}s", .{seconds})
        else if (seconds < 3600)
            std.mem.print(&clock.bytes, "{d}m {d:0>2}s", .{ seconds / 60, seconds % 60 })
        else
            std.mem.print(&clock.bytes, "{d}h {d:0>2}m", .{ seconds / 3600, seconds % 3600 / 60 })) catch unreachable;
        clock.len = @intCast(written.len);
        return clock;
    }

    fn slice(clock: *const Clock) []const u8 {
        return clock.bytes[0..clock.len];
    }
};

fn statusKey(status: *const Status) u32 {
    if (status.kind == .clear) return 0;
    const key = std.hash.Crc32.hash(status.text.slice());
    return if (key == 0) 1 else key;
}

fn show(state: *State, status: Status) Status {
    state.shown = statusKey(&status);
    return status;
}

fn refresh(state: *State, status: Status) Plan {
    const key = statusKey(&status);
    if (key == state.shown) return .{};
    state.shown = key;
    return .{ .status = status };
}

fn encode(state: *const State, now_ms: u64) Record {
    var record: Record = @splat(0);
    record[0] = record_version;
    record[1] = @backingInt(state.phase);
    record[2] = @bitCast(state.flags);
    record[3] = if (state.need) |need| @backingInt(need) else 0;
    std.mem.writeInt(u16, record[4..6], state.attempt, .little);
    record[6] = state.streak;
    record[7] = 0;
    record[8] = state.backoff_step;
    record[9] = if (state.cause) |cause| @backingInt(cause) else 0;
    record[10] = if (state.streak_kind) |kind| @backingInt(kind) else 0;
    record[11] = state.offline_step;
    const elapsed = std.math.cast(u32, elapsedMs(state, now_ms)) orelse std.math.maxInt(u32);
    std.mem.writeInt(u32, record[12..16], elapsed, .little);
    std.mem.writeInt(u32, record[20..24], state.seed, .little);
    std.mem.writeInt(u32, record[28..32], std.hash.Crc32.hash(record[0..28]), .little);
    return record;
}

pub fn closedCleanly(record: Record) bool {
    const state = decode(record) orelse return false;
    return state.flags.clean_exit;
}

const retired_need_bytes = [_]u8{ 6, 7 };

fn decode(record: Record) ?State {
    if (std.mem.readInt(u32, record[28..32], .little) != std.hash.Crc32.hash(record[0..28])) return null;
    if (record[0] != record_version) return null;
    for (record[16..20]) |byte| {
        if (byte != 0) return null;
    }
    for (record[24..28]) |byte| {
        if (byte != 0) return null;
    }
    var phase = std.enums.fromInt(Phase, record[1]) orelse return null;
    if (phase == .idle) return null;
    const flags: Flags = @bitCast(record[2]);
    if (flags.unused != 0) return null;
    const retired = std.mem.findScalar(u8, &retired_need_bytes, record[3]) != null;
    if (retired and phase != .need_user) return null;
    var need: ?Status.Need = null;
    if (retired) {
        phase = .waiting;
    } else {
        need = optionalFromByte(Status.Need, record[3]) catch return null;
    }
    if ((phase == .need_user) != (need != null)) return null;
    const cause = optionalFromByte(Failure.Kind, record[9]) catch return null;
    const streak_kind = optionalFromByte(Failure.Kind, record[10]) catch return null;
    const seed = std.mem.readInt(u32, record[20..24], .little);
    return .{
        .phase = phase,
        .flags = flags,
        .need = need,
        .attempt = std.mem.readInt(u16, record[4..6], .little),
        .cause = cause,
        .streak = record[6],
        .streak_kind = streak_kind,
        .backoff_step = record[8],
        .offline_step = record[11],
        .seed = if (seed == 0) 1 else seed,
        .carried_ms = std.mem.readInt(u32, record[12..16], .little),
    };
}

fn optionalFromByte(comptime E: type, byte: u8) error{Invalid}!?E {
    if (byte == 0) return null;
    return std.enums.fromInt(E, byte) orelse error.Invalid;
}

const testing = std.testing;

fn startNew(state: *State, now_ms: u64, fast: bool) Plan {
    return step(state, .{ .start = .{ .fast = fast } }, now_ms);
}

fn fail(state: *State, kind: Failure.Kind, now_ms: u64) Plan {
    return step(state, .{ .failed = .{ .kind = kind } }, now_ms);
}

fn tickUntilSend(state: *State, from_ms: u64) struct { plan: Plan, at_ms: u64 } {
    var now_ms = from_ms;
    var ticks: usize = 0;
    while (ticks < 400) : (ticks += 1) {
        now_ms += 1_000;
        const plan = step(state, .tick, now_ms);
        if (plan.send != null) return .{ .plan = plan, .at_ms = now_ms };
    }
    return .{ .plan = .{}, .at_ms = now_ms };
}

fn columns(text: []const u8) usize {
    var count: usize = 0;
    for (text) |byte| {
        if (byte & 0xc0 != 0x80) count += 1;
    }
    return count;
}

fn startsWith(text: []const u8, prefix: []const u8) bool {
    return std.mem.startsWith(u8, text, prefix);
}

test "recovery: a record a close saved clean reads as closed, and no other record does" {
    var clean = State{ .phase = .sending, .flags = .{ .clean_exit = true }, .attempt = 1 };
    const saved = encode(&clean, 0);
    try testing.expect(closedCleanly(saved));

    var unclean = clean;
    unclean.flags.clean_exit = false;
    try testing.expect(!closedCleanly(encode(&unclean, 0)));

    var torn = saved;
    torn[1] ^= 1;
    try testing.expect(!closedCleanly(torn));
    try testing.expect(!closedCleanly(@splat(0)));
}

test "a failure's own words name it in the wait and the resend, and a failure without them keeps its kind's name" {
    const words = "local did not send a first response within 120 s; raise timeouts.first_response_ms";
    var state: State = .{};
    _ = startNew(&state, 10_000, false);

    const named = step(&state, .{ .failed = .{ .kind = .dropped, .cause_text = words } }, 19_000);
    try testing.expectEqual(Status.Kind.waiting, named.status.?.kind);
    try testing.expectEqualStrings(words ++ " · retrying in 1s (try 2)", named.status.?.text.slice());
    const named_retry = tickUntilSend(&state, 19_000);
    try testing.expectEqualStrings(words ++ " · retrying (try 2)", named_retry.plan.status.?.text.slice());
    const restored = decode(encode(&state, named_retry.at_ms)) orelse return error.TestExpectedRecord;
    try testing.expectEqual(@as(?Failure.Kind, .dropped), restored.cause);
    try testing.expectEqual(@as(u8, 0), restored.cause_text.len);

    const dropped = fail(&state, .dropped, named_retry.at_ms + 500);
    try testing.expect(startsWith(dropped.status.?.text.slice(), "Connection lost · retrying in "));
    const dropped_retry = tickUntilSend(&state, named_retry.at_ms + 500);
    try testing.expectEqualStrings("Connection lost · retrying (try 3)", dropped_retry.plan.status.?.text.slice());

    const server = fail(&state, .server, dropped_retry.at_ms + 500);
    try testing.expect(startsWith(server.status.?.text.slice(), "Gateway error · retrying in "));
}

test "words longer than the status line takes leave the kind's name" {
    const words: [max_cause_text_bytes + 1]u8 = @splat('w');
    var state: State = .{};
    _ = startNew(&state, 10_000, false);
    const failed = step(&state, .{ .failed = .{ .kind = .dropped, .cause_text = &words } }, 19_000);
    try testing.expectEqualStrings("Connection lost · retrying in 1s (try 2)", failed.status.?.text.slice());
}

test "an unreadable reply waits and resends as a dropped connection does, under its own name" {
    var state: State = .{};
    _ = startNew(&state, 10_000, false);
    const failed = fail(&state, .unreadable, 19_000);
    try testing.expect(failed.send == null);
    try testing.expectEqualStrings("Unreadable reply · retrying in 1s (try 2)", failed.status.?.text.slice());
    const retry = tickUntilSend(&state, 19_000);
    try testing.expectEqualStrings("Unreadable reply · retrying (try 2)", retry.plan.status.?.text.slice());
    const restored = decode(encode(&state, retry.at_ms)) orelse return error.TestExpectedRecord;
    try testing.expectEqual(@as(?Failure.Kind, .unreadable), restored.cause);
}

test "a dropped connection waits, retries, and clears at the first byte" {
    var state: State = .{};
    const started = startNew(&state, 10_000, false);
    try testing.expect(started.save != null);
    try testing.expectEqual(Send{}, started.send.?);
    try testing.expect(started.status == null);

    const failed = fail(&state, .dropped, 19_000);
    try testing.expect(failed.save != null);
    try testing.expect(failed.send == null);
    try testing.expectEqual(Status.Kind.waiting, failed.status.?.kind);
    try testing.expectEqualStrings("Connection lost · retrying in 1s (try 2)", failed.status.?.text.slice());

    const retry = tickUntilSend(&state, 19_000);
    try testing.expect(retry.plan.save != null);
    try testing.expectEqual(Send{}, retry.plan.send.?);
    try testing.expectEqualStrings("Connection lost · retrying (try 2)", retry.plan.status.?.text.slice());

    const flowing = step(&state, .responding, retry.at_ms + 300);
    try testing.expectEqual(Status.Kind.clear, flowing.status.?.kind);
    try testing.expectEqual(Plan{}, step(&state, .tick, retry.at_ms + 1_000));

    const done = step(&state, .succeeded, retry.at_ms + 2_000);
    try testing.expectEqual(Finish.succeeded, done.finish.?);
    try testing.expect(done.status == null);
    try testing.expectEqual(Phase.idle, state.phase);
}

test "the countdown updates once a second while waiting" {
    var state: State = .{};
    _ = startNew(&state, 0, false);
    const failed = step(&state, .{ .failed = .{ .kind = .rate_limited, .retry_after_ms = 5_000 } }, 1_000);
    try testing.expectEqualStrings("Rate limited · retrying in 5s (try 2)", failed.status.?.text.slice());
    try testing.expectEqual(Plan{}, step(&state, .tick, 1_000));
    const later = step(&state, .tick, 2_000);
    try testing.expectEqualStrings("Rate limited · retrying in 4s (try 2)", later.status.?.text.slice());
}

test "a resend keeps its retry status while the model is silent, until the first byte" {
    var state: State = .{};
    _ = startNew(&state, 0, false);
    _ = fail(&state, .dropped, 1_000);
    const retry = tickUntilSend(&state, 1_000);
    try testing.expectEqualStrings("Connection lost · retrying (try 2)", retry.plan.status.?.text.slice());
    var now_ms = retry.at_ms;
    while (now_ms < retry.at_ms + 70_000) : (now_ms += 1_000) {
        try testing.expectEqual(Plan{}, step(&state, .tick, now_ms));
    }
    const flowing = step(&state, .responding, retry.at_ms + 70_500);
    try testing.expectEqual(Status.Kind.clear, flowing.status.?.kind);
    const done = step(&state, .succeeded, retry.at_ms + 71_000);
    try testing.expectEqual(Plan{ .finish = .succeeded }, done);
}

test "the next automatic try is the resend on the wire or the one after the wait" {
    var state: State = .{};
    try testing.expectEqual(@as(?u16, null), nextAutomaticTry(&state));
    _ = startNew(&state, 0, false);
    try testing.expectEqual(@as(?u16, null), nextAutomaticTry(&state));
    _ = fail(&state, .dropped, 1_000);
    try testing.expectEqual(@as(?u16, 2), nextAutomaticTry(&state));
    _ = tickUntilSend(&state, 1_000);
    try testing.expectEqual(@as(?u16, 2), nextAutomaticTry(&state));
    _ = fail(&state, .quota, 9_000);
    try testing.expectEqual(@as(?u16, null), nextAutomaticTry(&state));
}

test "a resend after the user's sign-in or a compaction is no try the module made on its own" {
    var signed_in: State = .{};
    _ = startNew(&signed_in, 0, false);
    _ = fail(&signed_in, .sign_in, 1_000);
    _ = step(&signed_in, .tick, 181_000);
    _ = step(&signed_in, .user_continue, 181_500);
    try testing.expect(fail(&signed_in, .sign_in, 182_000).send != null);
    try testing.expectEqual(@as(?u16, null), nextAutomaticTry(&signed_in));
    var long: State = .{};
    _ = startNew(&long, 0, false);
    try testing.expect(fail(&long, .too_long, 1_000).send.?.compact_first);
    try testing.expectEqual(@as(?u16, null), nextAutomaticTry(&long));
    var blocked: State = .{};
    _ = startNew(&blocked, 0, false);
    _ = fail(&blocked, .content_filter, 1_000);
    try testing.expectEqual(@as(?u16, 2), nextAutomaticTry(&blocked));
    _ = step(&blocked, .{ .failed = .{ .kind = .rejected, .updates_refused = true } }, 2_000);
    try testing.expectEqual(@as(?u16, 3), nextAutomaticTry(&blocked));
}

test "a cause is named by fx's words, else its kind's, and a kind the status line asks about is unnamed" {
    var state: State = .{};
    try testing.expectEqual(@as(?[]const u8, null), causeName(&state));
    const names = [_]struct { kind: Failure.Kind, name: ?[]const u8 }{
        .{ .kind = .offline, .name = "Offline" },
        .{ .kind = .dropped, .name = "Connection lost" },
        .{ .kind = .unreadable, .name = "Unreadable reply" },
        .{ .kind = .server, .name = "Gateway error" },
        .{ .kind = .refused, .name = "Gateway refused the login" },
        .{ .kind = .rate_limited, .name = "Rate limited" },
        .{ .kind = .too_long, .name = "Conversation too long" },
        .{ .kind = .content_filter, .name = "Blocked by the content filter" },
        .{ .kind = .rejected, .name = null },
        .{ .kind = .sign_in, .name = null },
        .{ .kind = .quota, .name = null },
        .{ .kind = .daily_limit, .name = null },
    };
    for (names) |entry| {
        state.cause = entry.kind;
        if (entry.name) |name| {
            try testing.expectEqualStrings(name, causeName(&state).?);
        } else {
            try testing.expectEqual(@as(?[]const u8, null), causeName(&state));
        }
    }
    noteCause(&state, .dropped, "local sent no first response");
    try testing.expectEqualStrings("local sent no first response", causeName(&state).?);
}

test "the cause of the module's own resend is the status row's, and a send it does not make names none" {
    var state: State = .{};
    _ = startNew(&state, 0, false);
    try testing.expectEqual(@as(?[]const u8, null), automaticRetryCause(&state));
    _ = step(&state, .{ .failed = .{ .kind = .server, .retry_after_ms = 4_000 } }, 1_000);
    try testing.expectEqualStrings("Gateway error", automaticRetryCause(&state).?);
    const retry = tickUntilSend(&state, 1_000);
    try testing.expectEqualStrings("Gateway error · retrying (try 2)", retry.plan.status.?.text.slice());
    try testing.expectEqualStrings("Gateway error", automaticRetryCause(&state).?);
    _ = fail(&state, .dropped, retry.at_ms + 500);
    try testing.expectEqualStrings("Connection lost", automaticRetryCause(&state).?);
    const words = "local did not send a first response within 120 s";
    _ = tickUntilSend(&state, retry.at_ms + 500);
    _ = step(&state, .{ .failed = .{ .kind = .dropped, .cause_text = words } }, retry.at_ms + 10_000);
    try testing.expectEqualStrings(words, automaticRetryCause(&state).?);
    const named_retry = tickUntilSend(&state, retry.at_ms + 10_000);
    _ = fail(&state, .quota, named_retry.at_ms + 500);
    try testing.expectEqual(@as(?[]const u8, null), automaticRetryCause(&state));

    var blocked: State = .{};
    _ = startNew(&blocked, 0, false);
    const resent = fail(&blocked, .content_filter, 1_000);
    try testing.expectEqualStrings("Blocked by the content filter · retrying (1/3)", resent.status.?.text.slice());
    try testing.expectEqualStrings("Blocked by the content filter", automaticRetryCause(&blocked).?);
    _ = step(&blocked, .{ .failed = .{ .kind = .rejected, .updates_refused = true } }, 2_000);
    try testing.expectEqual(@as(?u16, 3), nextAutomaticTry(&blocked));
    try testing.expectEqual(@as(?[]const u8, null), automaticRetryCause(&blocked));
}

test "a resumed request's try goes on from the try that was cut off" {
    var state: State = .{};
    const first = step(&state, .{ .start = .{} }, 1_000);
    try testing.expectEqual(@as(u16, 1), currentTry(&state));
    var resumed: State = .{};
    const plan = step(&resumed, .{ .start = .{ .resume_from = first.save.? } }, 60_000);
    try testing.expect(plan.send != null);
    try testing.expectEqual(@as(u16, 2), currentTry(&resumed));
    try testing.expectEqualStrings("Resuming the interrupted request (try 2)", plan.status.?.text.slice());
}

test "a quick refusal goes from the retry status straight to its countdown" {
    var state: State = .{};
    _ = startNew(&state, 0, false);
    _ = step(&state, .{ .failed = .{ .kind = .rate_limited, .retry_after_ms = 2_000 } }, 1_000);
    const retry = tickUntilSend(&state, 1_000);
    try testing.expectEqual(Plan{}, step(&state, .tick, retry.at_ms + 1_000));
    const refused = step(&state, .{ .failed = .{ .kind = .rate_limited, .retry_after_ms = 2_000 } }, retry.at_ms + 1_500);
    try testing.expectEqual(Status.Kind.waiting, refused.status.?.kind);
    try testing.expectEqualStrings("Rate limited · retrying in 2s (try 3)", refused.status.?.text.slice());
}

test "a resend that fails after a long silence shows its countdown again" {
    var state: State = .{};
    _ = startNew(&state, 0, false);
    _ = fail(&state, .dropped, 1_000);
    const retry = tickUntilSend(&state, 1_000);
    _ = step(&state, .tick, retry.at_ms + 2_000);
    const failed = fail(&state, .dropped, retry.at_ms + 45_000);
    try testing.expectEqual(Status.Kind.waiting, failed.status.?.kind);
    try testing.expect(startsWith(failed.status.?.text.slice(), "Connection lost · retrying in "));
    try testing.expect(std.mem.endsWith(u8, failed.status.?.text.slice(), " (try 3)"));
}

test "a healthy request shows nothing" {
    var state: State = .{};
    _ = startNew(&state, 0, false);
    try testing.expectEqual(Plan{}, step(&state, .tick, 1_000));
    try testing.expectEqual(Plan{}, step(&state, .responding, 1_200));
    const done = step(&state, .succeeded, 2_000);
    try testing.expectEqual(Plan{ .finish = .succeeded }, done);
}

test "backoff grows to the 30 second cap and never past it" {
    var state: State = .{};
    _ = startNew(&state, 0, false);
    var now_ms: u64 = 0;
    for (0..12) |round| {
        _ = fail(&state, if (round % 2 == 0) .server else .rate_limited, now_ms);
        const wait_ms = state.wait_until_ms - now_ms;
        const base = backoff_ms[@min(round, backoff_ms.len - 1)];
        try testing.expect(wait_ms <= base);
        try testing.expect(wait_ms >= @as(u64, base) * jitter_floor_percent / 100);
        try testing.expect(wait_ms <= 30_000);
        if (round >= backoff_ms.len) try testing.expect(wait_ms >= 24_000);
        const retry = tickUntilSend(&state, now_ms);
        try testing.expect(retry.plan.send != null);
        try testing.expect(retry.at_ms >= state.wait_until_ms or state.phase == .sending);
        now_ms = retry.at_ms;
    }
}

test "rate limits wait as long as the server asks, capped at the ceiling" {
    var state: State = .{};
    _ = startNew(&state, 0, false);
    _ = step(&state, .{ .failed = .{ .kind = .rate_limited, .retry_after_ms = 20_000 } }, 5_000);
    try testing.expectEqual(@as(u64, 25_000), state.wait_until_ms);
    try testing.expect(step(&state, .tick, 24_999).send == null);
    try testing.expect(step(&state, .tick, 25_000).send != null);

    _ = step(&state, .{ .failed = .{ .kind = .rate_limited, .retry_after_ms = 600_000 } }, 30_000);
    try testing.expectEqual(@as(u64, 60_000), state.wait_until_ms);
    try testing.expect(step(&state, .tick, 60_000).send != null);

    _ = step(&state, .{ .failed = .{ .kind = .rate_limited, .retry_after_ms = 0 } }, 70_000);
    try testing.expect(state.wait_until_ms > 70_000);
    try testing.expect(state.wait_until_ms <= 70_000 + backoff_ms[0]);
}

test "offline retries every few seconds and never escalates" {
    var state: State = .{};
    _ = startNew(&state, 0, false);
    var now_ms: u64 = 0;
    const expected = [_]u64{ 1_000, 2_000, 5_000, 5_000, 5_000 };
    for (expected) |wait_ms| {
        const plan = fail(&state, .offline, now_ms);
        try testing.expectEqual(now_ms + wait_ms, state.wait_until_ms);
        try testing.expect(startsWith(plan.status.?.text.slice(), "Offline · retrying in "));
        now_ms = tickUntilSend(&state, now_ms).at_ms;
    }
    try testing.expectEqual(Flags{}, state.flags);
    try testing.expectEqual(@as(u8, 0), state.streak);
}

test "repeated drops keep retrying the same way" {
    var state: State = .{};
    _ = startNew(&state, 0, true);
    var now_ms: u64 = 0;
    var last: Plan = .{};
    for (0..5) |_| {
        _ = fail(&state, .dropped, now_ms);
        const retry = tickUntilSend(&state, now_ms);
        last = retry.plan;
        now_ms = retry.at_ms;
    }
    try testing.expectEqual(Send{}, last.send.?);
    try testing.expect(startsWith(last.status.?.text.slice(), "Connection lost · retrying (try 6)"));
}

test "a server's Retry-After sets the wait, capped at the ceiling" {
    var state: State = .{};
    _ = startNew(&state, 0, false);
    _ = step(&state, .{ .failed = .{ .kind = .server, .retry_after_ms = 3_000 } }, 1_000);
    try testing.expectEqual(@as(u64, 4_000), state.wait_until_ms);
    _ = tickUntilSend(&state, 1_000);
    _ = step(&state, .{ .failed = .{ .kind = .server, .retry_after_ms = 600_000 } }, 10_000);
    try testing.expectEqual(@as(u64, 40_000), state.wait_until_ms);
}

test "three gateway errors drop Fast only when Fast is on" {
    for ([_]bool{ true, false }) |fast| {
        var state: State = .{};
        _ = startNew(&state, 0, fast);
        var now_ms: u64 = 0;
        var last: Plan = .{};
        for (0..3) |_| {
            _ = fail(&state, .server, now_ms);
            const retry = tickUntilSend(&state, now_ms);
            last = retry.plan;
            now_ms = retry.at_ms;
        }
        try testing.expectEqual(fast, last.send.?.no_fast);
        const text = last.status.?.text.slice();
        if (fast) {
            try testing.expect(startsWith(text, "Gateway error · retrying without Fast (try 4)"));
        } else {
            try testing.expect(startsWith(text, "Gateway error · retrying (try 4)"));
        }
    }
}

test "too long compacts once at once, then waits for the user" {
    var state: State = .{};
    _ = startNew(&state, 0, false);
    const compact = fail(&state, .too_long, 1_000);
    try testing.expect(compact.save != null);
    try testing.expectEqual(Send{ .compact_first = true }, compact.send.?);
    try testing.expectEqualStrings("Conversation too long · compacting, then retrying", compact.status.?.text.slice());

    const ask = fail(&state, .too_long, 2_000);
    try testing.expect(ask.send == null);
    try testing.expectEqual(Status.Need.too_long, ask.status.?.need.?);
    try testing.expectEqualStrings("Still too long · Esc, then shorten it", ask.status.?.short.slice());
}

test "out of credits waits for the user and continues after Enter" {
    var state: State = .{};
    _ = startNew(&state, 0, false);
    const ask = fail(&state, .quota, 3_000);
    try testing.expectEqual(Status.Need.quota, ask.status.?.need.?);
    try testing.expectEqualStrings("Out of credits", ask.status.?.text.slice());
    try testing.expectEqual(Plan{}, step(&state, .tick, 60_000));

    const resumed = step(&state, .user_continue, 64_000);
    try testing.expect(resumed.save != null);
    try testing.expectEqual(Send{}, resumed.send.?);
    try testing.expectEqualStrings("Retrying (try 2)", resumed.status.?.text.slice());
}

test "daily limit formats reset time and refuses retry" {
    var state: State = .{};
    _ = startNew(&state, 0, false);
    const ask = step(&state, .{ .failed = .{ .kind = .daily_limit, .retry_after_ms = 19_104 * 1000 } }, 1_000);
    try testing.expect(ask.send == null);
    try testing.expectEqual(Status.Kind.need_user, ask.status.?.kind);
    try testing.expectEqual(Status.Need.daily_limit, ask.status.?.need.?);
    try testing.expectEqualStrings("Daily limit reached · resets in 5 h 18 min", ask.status.?.text.slice());
    try testing.expect(!usesAnswer(&state, .user_continue));
    try testing.expectEqual(Plan{}, step(&state, .user_continue, 2_000));
    try testing.expectEqual(Plan{}, step(&state, .tick, 60_000));
    const cancelled = step(&state, .user_cancel, 3_000);
    try testing.expectEqual(Finish.cancelled, cancelled.finish.?);

    var no_reset: State = .{};
    _ = startNew(&no_reset, 0, false);
    const ask_plain = fail(&no_reset, .daily_limit, 1_000);
    try testing.expectEqualStrings("Daily limit reached", ask_plain.status.?.text.slice());
}

test "sign-in waits, then names the retry" {
    var state: State = .{};
    _ = startNew(&state, 0, false);
    const ask = fail(&state, .sign_in, 1_000);
    try testing.expectEqual(Status.Kind.need_user, ask.status.?.kind);
    try testing.expectEqual(Status.Need.sign_in, ask.status.?.need.?);
    try testing.expectEqualStrings("Sign-in expired · waiting 0s · next try in 3m 00s", ask.status.?.text.slice());
    try testing.expectEqualStrings("Sign-in expired · waiting 0s", ask.status.?.short.slice());
    const resumed = step(&state, .user_continue, 64_000);
    try testing.expectEqualStrings("Signed in · retrying (try 2)", resumed.status.?.text.slice());
}

test "a wait for a sign-in resends on its own after three minutes and keeps the sign-in status" {
    var state: State = .{};
    _ = startNew(&state, 0, false);
    _ = fail(&state, .sign_in, 1_000);
    const early = step(&state, .tick, 2_000);
    try testing.expect(early.send == null);
    try testing.expectEqualStrings("Sign-in expired · waiting 1s · next try in 2m 59s", early.status.?.text.slice());
    const last_second = step(&state, .tick, 180_999);
    try testing.expect(last_second.send == null);
    try testing.expectEqualStrings("Sign-in expired · waiting 2m 59s · next try in 1s", last_second.status.?.text.slice());

    const polled = step(&state, .tick, 181_000);
    try testing.expectEqual(Send{}, polled.send.?);
    try testing.expectEqual(Status.Kind.need_user, polled.status.?.kind);
    try testing.expectEqual(Status.Need.sign_in, polled.status.?.need.?);
    try testing.expectEqualStrings("Sign-in expired · waiting 3m 00s · trying again", polled.status.?.text.slice());
    try testing.expectEqual(@as(u16, 2), state.attempt);
    const saved = decode(polled.save.?).?;
    try testing.expectEqual(Phase.sending, saved.phase);
    try testing.expect(saved.need == null);

    const later = step(&state, .tick, 190_000);
    if (later.status) |status| try testing.expectEqual(Status.Kind.need_user, status.kind);
    const again = fail(&state, .sign_in, 191_000);
    try testing.expect(again.send == null);
    try testing.expectEqualStrings("Sign-in expired · waiting 3m 10s · next try in 3m 00s", again.status.?.text.slice());
    try testing.expectEqual(@as(u64, 371_000), state.wait_until_ms);
}

test "a sign-in resend that gets an answer clears the sign-in status" {
    var state: State = .{};
    _ = startNew(&state, 0, false);
    _ = fail(&state, .sign_in, 1_000);
    _ = step(&state, .tick, 181_000);
    const flowing = step(&state, .responding, 182_000);
    try testing.expectEqual(Status.Kind.clear, flowing.status.?.kind);
    const dropped = fail(&state, .dropped, 183_000);
    try testing.expectEqual(Status.Kind.waiting, dropped.status.?.kind);
    _ = tickUntilSend(&state, 183_000);
    _ = step(&state, .responding, 190_000);
    const done = step(&state, .succeeded, 191_000);
    try testing.expectEqual(Finish.succeeded, done.finish.?);
}

test "a sign-in that finishes during a resend sends again at once when the resend fails" {
    var state: State = .{};
    _ = startNew(&state, 0, false);
    _ = fail(&state, .sign_in, 1_000);
    _ = step(&state, .tick, 181_000);
    const early = step(&state, .user_continue, 181_500);
    try testing.expect(early.send == null and early.status == null);
    const resent = fail(&state, .sign_in, 182_000);
    try testing.expectEqual(Send{}, resent.send.?);
    try testing.expectEqualStrings("Signed in · retrying (try 3)", resent.status.?.text.slice());
    var other: State = .{};
    _ = startNew(&other, 0, false);
    _ = fail(&other, .sign_in, 1_000);
    _ = step(&other, .tick, 181_000);
    try testing.expect(fail(&other, .sign_in, 182_000).send == null);
}

test "a sign-in resend that fails on the way keeps the sign-in wait, so fx opens no second sign-in" {
    for ([_]Failure.Kind{ .offline, .dropped, .unreadable, .server, .rate_limited, .refused }) |kind| {
        var state: State = .{};
        _ = startNew(&state, 0, false);
        _ = fail(&state, .sign_in, 1_000);
        _ = step(&state, .tick, 181_000);
        const kept = fail(&state, kind, 191_000);
        try testing.expect(kept.send == null);
        try testing.expectEqual(Status.Kind.need_user, kept.status.?.kind);
        try testing.expectEqual(Status.Need.sign_in, kept.status.?.need.?);
        try testing.expectEqualStrings("Sign-in expired · waiting 3m 10s · next try in 3m 00s", kept.status.?.text.slice());
        try testing.expectEqual(@as(u64, 371_000), state.wait_until_ms);
        var signed_in: State = .{};
        _ = startNew(&signed_in, 0, false);
        _ = fail(&signed_in, .sign_in, 1_000);
        _ = step(&signed_in, .tick, 181_000);
        _ = step(&signed_in, .user_continue, 181_500);
        const waited = fail(&signed_in, kind, 182_000);
        try testing.expect(waited.send == null);
        try testing.expectEqual(Status.Kind.waiting, waited.status.?.kind);
        const retry = tickUntilSend(&signed_in, 182_000);
        try testing.expect(retry.plan.send != null);
        try testing.expectEqual(@as(u16, 3), signed_in.attempt);
    }
    var ordinary: State = .{};
    _ = startNew(&ordinary, 0, false);
    try testing.expectEqual(Status.Kind.waiting, fail(&ordinary, .dropped, 1_000).status.?.kind);
}

test "an answer the module has no use for is one fx traces as dropped" {
    var state: State = .{};
    _ = startNew(&state, 0, false);
    try testing.expect(!usesAnswer(&state, .user_continue));
    try testing.expect(!usesAnswer(&state, .sign_in_closed));
    _ = fail(&state, .sign_in, 1_000);
    try testing.expect(usesAnswer(&state, .user_continue));
    try testing.expect(usesAnswer(&state, .sign_in_closed));
    _ = step(&state, .tick, 181_000);
    try testing.expect(usesAnswer(&state, .user_continue));
    try testing.expect(!usesAnswer(&state, .sign_in_closed));
    var quota: State = .{};
    _ = startNew(&quota, 0, false);
    _ = fail(&quota, .quota, 1_000);
    try testing.expect(usesAnswer(&quota, .user_continue));
    try testing.expect(!usesAnswer(&quota, .sign_in_closed));
}

test "the sign-in fx opened closing resends once and keeps the sign-in status" {
    var state: State = .{};
    _ = startNew(&state, 0, false);
    _ = fail(&state, .sign_in, 1_000);
    const closed = step(&state, .sign_in_closed, 601_000);
    try testing.expectEqual(Send{}, closed.send.?);
    try testing.expectEqual(Status.Need.sign_in, closed.status.?.need.?);
    try testing.expect(step(&state, .sign_in_closed, 601_500).send == null);
    for ([_]Failure.Kind{ .quota, .daily_limit, .rejected, .content_filter }) |kind| {
        var asked: State = .{};
        _ = startNew(&asked, 0, false);
        const fails: usize = if (kind == .content_filter) content_filter_resends + 1 else 1;
        for (0..fails) |_| _ = fail(&asked, kind, 1_000);
        try testing.expectEqual(Plan{}, step(&asked, .sign_in_closed, 2_000));
        try testing.expectEqual(Plan{}, step(&asked, .tick, 10_000_000));
    }
    var waiting: State = .{};
    _ = startNew(&waiting, 0, false);
    _ = fail(&waiting, .server, 1_000);
    try testing.expectEqual(Plan{}, step(&waiting, .sign_in_closed, 1_500));
}

test "a refused login waits and resends like a gateway error, and keeps Fast" {
    var state: State = .{};
    _ = startNew(&state, 0, true);
    var now_ms: u64 = 0;
    for (0..4) |i| {
        now_ms += 1_000;
        const plan = fail(&state, .refused, now_ms);
        try testing.expect(plan.send == null);
        try testing.expectEqual(Status.Kind.waiting, plan.status.?.kind);
        try testing.expect(startsWith(plan.status.?.text.slice(), "Gateway refused the login · retrying in "));
        if (i == 0) try testing.expect(state.wait_until_ms - now_ms >= 800 and state.wait_until_ms - now_ms <= 1_000);
        const retry = tickUntilSend(&state, now_ms);
        try testing.expect(!retry.plan.send.?.no_fast);
        try testing.expect(startsWith(retry.plan.status.?.text.slice(), "Gateway refused the login · retrying (try "));
        now_ms = retry.at_ms;
    }
    try testing.expect(!state.flags.no_fast);
    const saved = decode(encode(&state, now_ms)).?;
    try testing.expectEqual(Failure.Kind.refused, saved.cause.?);
}

test "a resumed wait for a sign-in counts its time from the relaunch" {
    var state: State = .{};
    _ = startNew(&state, 0, false);
    _ = fail(&state, .sign_in, 1_000);
    const record = step(&state, .closing, 500_000).save.?;
    var next: State = .{};
    const resumed = step(&next, .{ .start = .{ .resume_from = record } }, 9_000_000);
    try testing.expectEqualStrings("Sign-in expired · waiting 0s · next try in 3m 00s", resumed.status.?.text.slice());
    try testing.expect(resumed.send == null);
    try testing.expectEqual(Send{}, step(&next, .tick, 9_180_000).send.?);
}

test "hours of sign-in resends keep the status, the attempt count, and the record bounded" {
    var state: State = .{};
    _ = startNew(&state, 0, false);
    _ = fail(&state, .sign_in, 0);
    var now_ms: u64 = 0;
    for (0..70_000) |_| {
        now_ms += sign_in_poll_ms;
        const polled = step(&state, .tick, now_ms);
        try testing.expect(polled.send != null);
        try testing.expectEqual(Status.Need.sign_in, polled.status.?.need.?);
        const again = fail(&state, .sign_in, now_ms);
        try testing.expect(again.send == null);
        try testing.expect(columns(again.status.?.short.slice()) <= short_columns);
        try testing.expect(!std.mem.eql(u8, "Recovering", again.status.?.text.slice()));
        try testing.expect(decode(again.save.?) != null);
    }
    try testing.expectEqual(std.math.maxInt(u16), state.attempt);
    try testing.expectEqualStrings("Sign-in expired · waiting 999h 59m", signInStatus(&state, now_ms).short.slice());
}

test "Esc ends the request from every active phase" {
    const setups = [_]Failure.Kind{ .dropped, .quota, .offline };
    for (setups) |kind| {
        var state: State = .{};
        _ = startNew(&state, 0, false);
        _ = fail(&state, kind, 1_000);
        const cancelled = step(&state, .user_cancel, 2_000);
        try testing.expectEqual(Finish.cancelled, cancelled.finish.?);
        try testing.expectEqual(Status.Kind.clear, cancelled.status.?.kind);
        try testing.expectEqual(Phase.idle, state.phase);
    }
    var sending: State = .{};
    _ = startNew(&sending, 0, false);
    try testing.expectEqual(Plan{ .finish = .cancelled }, step(&sending, .user_cancel, 1_000));
}

test "events that don't apply are ignored" {
    var idle: State = .{};
    for ([_]Event{ .responding, .succeeded, .tick, .user_continue, .user_cancel, .closing }) |event| {
        try testing.expectEqual(Plan{}, step(&idle, event, 1_000));
    }
    try testing.expectEqual(Plan{}, fail(&idle, .dropped, 1_000));

    var waiting: State = .{};
    _ = startNew(&waiting, 0, false);
    _ = fail(&waiting, .dropped, 1_000);
    try testing.expectEqual(Plan{}, step(&waiting, .responding, 1_100));
    try testing.expectEqual(Plan{}, step(&waiting, .succeeded, 1_200));
    try testing.expectEqual(Plan{}, fail(&waiting, .server, 1_300));
    try testing.expectEqual(Plan{}, step(&waiting, .user_continue, 1_400));
}

test "a closed window resumes without a question" {
    var state: State = .{};
    _ = startNew(&state, 0, false);
    _ = fail(&state, .dropped, 1_000);
    _ = tickUntilSend(&state, 1_000);
    for (0..3) |_| {
        const closing = step(&state, .closing, 5_000);
        const record = closing.save.?;
        state = .{};
        const resumed = step(&state, .{ .start = .{ .resume_from = record } }, 100);
        try testing.expect(resumed.send != null);
        try testing.expect(startsWith(resumed.status.?.text.slice(), "Resuming the interrupted request (try "));
    }
}

test "a request that continues a turn stopped for a restart shows nothing and keeps its attempt" {
    var state: State = .{};
    _ = startNew(&state, 0, false);
    const record = step(&state, .closing, 100).save.?;
    state = .{};
    const continued = step(&state, .{ .start = .{ .resume_from = record, .continues = true } }, 5_000);
    try testing.expect(continued.save != null);
    try testing.expect(continued.send != null);
    try testing.expect(continued.status == null);
    try testing.expectEqual(@as(u8, 1), state.attempt);

    state = .{};
    _ = startNew(&state, 0, false);
    _ = fail(&state, .dropped, 1_000);
    _ = tickUntilSend(&state, 1_000);
    const attempt = state.attempt;
    const resend = step(&state, .closing, 5_000).save.?;
    state = .{};
    const again = step(&state, .{ .start = .{ .resume_from = resend, .continues = true } }, 9_000);
    try testing.expect(again.send != null);
    try testing.expect(again.status == null);
    try testing.expectEqual(attempt, state.attempt);
}

test "a crash counts one more death, a close or a yield none, and the count saturates" {
    try std.testing.expectEqual(@as(u8, 1), crashesAfter(0, .crash));
    try std.testing.expectEqual(@as(u8, 3), crashesAfter(2, .crash));
    try std.testing.expect(stopsTurn(crashesAfter(2, .crash)));
    try std.testing.expectEqual(@as(u8, 2), crashesAfter(2, .close));
    try std.testing.expectEqual(@as(u8, 2), crashesAfter(2, .yield));
    try std.testing.expectEqual(@as(u8, 255), crashesAfter(255, .crash));
}

test "three crashes end a request as a crash loop, with a record, without one, and when continued" {
    var record_state: State = .{};
    const record = startNew(&record_state, 0, false).save.?;
    const starts = [_]Start{
        .{ .resume_from = record, .crashes = 3 },
        .{ .resume_from = record, .crashes = 3, .continues = true },
        .{ .crashes = 3 },
    };
    for (starts) |start| {
        var state: State = .{};
        const plan = step(&state, .{ .start = start }, 50);
        try testing.expectEqual(Finish.crash_loop, plan.finish.?);
        try testing.expect(plan.send == null);
        try testing.expect(plan.save == null);
        try testing.expect(plan.status == null);
    }
}

test "two crashes resend at once with no question" {
    var state: State = .{};
    const record = startNew(&state, 0, false).save.?;
    state = .{};
    const plan = step(&state, .{ .start = .{ .resume_from = record, .crashes = 2 } }, 50);
    try testing.expectEqual(Send{}, plan.send.?);
    try testing.expectEqual(Status.Kind.retrying, plan.status.?.kind);
    try testing.expect(startsWith(plan.status.?.text.slice(), "Resuming the interrupted request (try "));
}

fn recordWithNeedByte(need_byte: u8) Record {
    var state: State = .{};
    _ = startNew(&state, 0, false);
    const record = fail(&state, .quota, 1_000).save.?;
    return resealed(record, 3, need_byte);
}

fn resealed(record: Record, index: usize, byte: u8) Record {
    var out = record;
    out[index] = byte;
    std.mem.writeInt(u32, out[28..32], std.hash.Crc32.hash(out[0..28]), .little);
    return out;
}

test "a record waiting on the old crash question resends at once" {
    var state: State = .{};
    const plan = step(&state, .{ .start = .{ .resume_from = recordWithNeedByte(6) } }, 50);
    try testing.expectEqual(Send{}, plan.send.?);
    try testing.expect(startsWith(plan.status.?.text.slice(), "Resuming the interrupted request (try "));
}

test "a record waiting on the old day-old question resends at once" {
    var state: State = .{};
    const plan = step(&state, .{ .start = .{ .resume_from = recordWithNeedByte(7) } }, 50);
    try testing.expectEqual(Send{}, plan.send.?);
    try testing.expect(startsWith(plan.status.?.text.slice(), "Resuming the interrupted request (try "));
}

test "a record an older fx saved with byte 7 set resumes and sends" {
    var state: State = .{};
    const record = resealed(startNew(&state, 0, false).save.?, 7, 2);
    state = .{};
    const plan = step(&state, .{ .start = .{ .resume_from = record } }, 50);
    try testing.expectEqual(Send{}, plan.send.?);
}

test "a saved sign-in question is asked again on resume" {
    var state: State = .{};
    _ = startNew(&state, 0, false);
    const record = fail(&state, .sign_in, 1_000).save.?;
    state = .{};
    const asked = step(&state, .{ .start = .{ .resume_from = record } }, 2_000);
    try testing.expect(asked.send == null);
    try testing.expectEqual(Status.Need.sign_in, asked.status.?.need.?);
}

test "a continued request resends at once with two crashes counted" {
    var state: State = .{};
    const record = startNew(&state, 0, false).save.?;
    state = .{};
    const continued = step(&state, .{ .start = .{ .resume_from = record, .crashes = 2, .continues = true } }, 50);
    try testing.expect(continued.send != null);
    try testing.expect(continued.status == null);
}

test "a relaunch during a wait resends at once" {
    var state: State = .{};
    _ = startNew(&state, 0, false);
    const record = step(&state, .{ .failed = .{ .kind = .rate_limited, .retry_after_ms = 30_000 } }, 1_000).save.?;
    state = .{};
    const resumed = step(&state, .{ .start = .{ .resume_from = record } }, 10);
    try testing.expect(resumed.save != null);
    try testing.expectEqual(Send{}, resumed.send.?);
}

test "two abrupt deaths with a send in flight both resend, since the host counts them" {
    var state: State = .{};
    var record = startNew(&state, 0, false).save.?;

    state = .{};
    const first = step(&state, .{ .start = .{ .resume_from = record, .crashes = 1 } }, 50);
    try testing.expect(first.send != null);
    record = first.save.?;

    state = .{};
    const second = step(&state, .{ .start = .{ .resume_from = record, .crashes = 2 } }, 50);
    try testing.expect(second.send != null);
}

test "a death while waiting counts toward the guard" {
    var state: State = .{};
    _ = startNew(&state, 0, false);
    const record = fail(&state, .dropped, 1_000).save.?;

    state = .{};
    const resumed = step(&state, .{ .start = .{ .resume_from = record, .crashes = 2 } }, 10);
    try testing.expect(resumed.send != null);

    state = .{};
    const stopped = step(&state, .{ .start = .{ .resume_from = record, .crashes = 3 } }, 10);
    try testing.expectEqual(Finish.crash_loop, stopped.finish.?);
}

test "a request waiting for the user resumes waiting" {
    var state: State = .{};
    _ = startNew(&state, 0, false);
    const record = blockTimes(&state, content_filter_resends + 1, 1_000).save.?;
    state = .{};
    const resumed = step(&state, .{ .start = .{ .resume_from = record } }, 10);
    try testing.expect(resumed.send == null);
    try testing.expectEqual(Status.Need.content_filter, resumed.status.?.need.?);
}

test "request time survives a relaunch" {
    var state: State = .{};
    _ = startNew(&state, 0, false);
    const record = fail(&state, .server, 70_000).save.?;
    state = .{};
    _ = step(&state, .{ .start = .{ .resume_from = record } }, 5);
    _ = fail(&state, .server, 5_005);
    try testing.expectEqual(@as(u64, 75_000), elapsedMs(&state, 5_005));
}

test "records round-trip and damaged records start fresh" {
    var state: State = .{};
    _ = startNew(&state, 123_456, true);
    _ = fail(&state, .server, 130_000);
    const record = encode(&state, 130_000);
    const restored = decode(record).?;
    try testing.expectEqual(state.phase, restored.phase);
    try testing.expectEqual(state.attempt, restored.attempt);
    try testing.expectEqual(state.cause, restored.cause);
    try testing.expectEqual(state.seed, restored.seed);
    try testing.expectEqual(@as(u32, 6_544), restored.carried_ms);

    for (0..record.len) |index| {
        var damaged = record;
        damaged[index] ^= 0x01;
        try testing.expect(decode(damaged) == null);
    }

    var fresh: State = .{};
    var damaged = record;
    damaged[5] ^= 0xff;
    const plan = step(&fresh, .{ .start = .{ .resume_from = damaged } }, 0);
    try testing.expectEqual(@as(u16, 1), fresh.attempt);
    try testing.expectEqual(Send{}, plan.send.?);
    try testing.expect(plan.status == null);
}

test "a record from an unknown version starts fresh" {
    var state: State = .{};
    var record = startNew(&state, 0, false).save.?;
    record[0] = record_version + 1;
    std.mem.writeInt(u32, record[28..32], std.hash.Crc32.hash(record[0..28]), .little);
    try testing.expect(decode(record) == null);
}

test "every status fits, and every short form fits 46 columns" {
    for (std.enums.values(Status.Need)) |need| {
        const status = needStatus(need);
        try testing.expect(status.text.len > 0);
        if (status.short.len == 0) {
            try testing.expect(columns(status.text.slice()) <= short_columns);
        } else {
            try testing.expect(columns(status.short.slice()) <= short_columns);
        }
    }
    var state: State = .{
        .phase = .waiting,
        .attempt = std.math.maxInt(u16),
        .cause = .server,
        .flags = .{ .no_fast = true },
        .carried_ms = std.math.maxInt(u32),
        .wait_until_ms = std.math.maxInt(u64),
    };
    try testing.expect(!std.mem.eql(u8, "Recovering", waitingStatus(&state, 0).text.slice()));
    try testing.expect(!std.mem.eql(u8, "Recovering", retryingStatus(&state).text.slice()));
    state.retry_label = .after_sign_in;
    try testing.expect(!std.mem.eql(u8, "Recovering", retryingStatus(&state).text.slice()));
    state.cause = .refused;
    try testing.expect(!std.mem.eql(u8, "Recovering", waitingStatus(&state, 0).text.slice()));
    state.retry_label = .after_failure;
    try testing.expect(!std.mem.eql(u8, "Recovering", retryingStatus(&state).text.slice()));
    const longest_words: [max_cause_text_bytes]u8 = @splat('w');
    noteCause(&state, .dropped, &longest_words);
    try testing.expect(startsWith(waitingStatus(&state, 0).text.slice(), &longest_words));
    try testing.expect(startsWith(retryingStatus(&state).text.slice(), &longest_words));
    for ([_]bool{ false, true }) |polling| {
        const longest: State = .{ .phase = .need_user, .need = .sign_in, .polling = polling, .wait_until_ms = std.math.maxInt(u64) };
        const status = signInStatus(&longest, std.math.maxInt(u64));
        try testing.expect(!std.mem.eql(u8, "Recovering", status.text.slice()));
        try testing.expect(columns(status.short.slice()) <= short_columns);
    }
}

test "durations read 12s, 1m 12s, and 1h 02m" {
    try testing.expectEqualStrings("0s", Clock.of(0).slice());
    try testing.expectEqualStrings("12s", Clock.of(12).slice());
    try testing.expectEqualStrings("1m 12s", Clock.of(72).slice());
    try testing.expectEqualStrings("3m 05s", Clock.of(185).slice());
    try testing.expectEqualStrings("1h 02m", Clock.of(3_720).slice());
}

test "the same events at the same times produce the same plans" {
    const events = [_]struct { event: Event, at_ms: u64 }{
        .{ .event = .{ .start = .{ .fast = true } }, .at_ms = 77_123 },
        .{ .event = .{ .failed = .{ .kind = .server } }, .at_ms = 78_000 },
        .{ .event = .tick, .at_ms = 79_000 },
        .{ .event = .tick, .at_ms = 80_000 },
        .{ .event = .{ .failed = .{ .kind = .server } }, .at_ms = 80_500 },
        .{ .event = .tick, .at_ms = 84_000 },
        .{ .event = .responding, .at_ms = 84_200 },
        .{ .event = .succeeded, .at_ms = 85_000 },
    };
    var first: State = .{};
    var second: State = .{};
    for (events) |entry| {
        const a = step(&first, entry.event, entry.at_ms);
        const b = step(&second, entry.event, entry.at_ms);
        try testing.expectEqualDeep(a, b);
    }
}

fn blockTimes(state: *State, blocks: usize, now_ms: u64) Plan {
    var plan: Plan = .{};
    for (0..blocks) |index| plan = fail(state, .content_filter, now_ms + 500 * index);
    return plan;
}

fn refuseUpdates(state: *State, now_ms: u64) Plan {
    return step(state, .{ .failed = .{ .kind = .rejected, .updates_refused = true } }, now_ms);
}

test "a refused effort update sends the request again at once without it" {
    var state: State = .{};
    _ = startNew(&state, 10_000, false);
    const plan = refuseUpdates(&state, 11_000);
    try testing.expect(plan.save != null);
    try testing.expectEqual(Send{ .no_effort_updates = true }, plan.send.?);
    try testing.expectEqualStrings("Retrying without the effort change", plan.status.?.text.slice());
    try testing.expectEqual(@as(u16, 2), state.attempt);
    _ = step(&state, .responding, 11_500);
    try testing.expectEqual(Finish.succeeded, step(&state, .succeeded, 12_000).finish.?);
}

test "every later send of the request goes without its effort updates" {
    var state: State = .{};
    _ = startNew(&state, 10_000, false);
    _ = refuseUpdates(&state, 11_000);
    try testing.expect(fail(&state, .server, 12_000).send == null);
    const retry = tickUntilSend(&state, 12_000);
    try testing.expect(retry.plan.send.?.no_effort_updates);
    try testing.expect(fail(&state, .rejected, retry.at_ms + 100).send == null);
    try testing.expect(step(&state, .user_continue, retry.at_ms + 200).send.?.no_effort_updates);
}

test "a second refusal of effort updates needs the user, as any rejected request does" {
    var state: State = .{};
    _ = startNew(&state, 10_000, false);
    _ = refuseUpdates(&state, 11_000);
    const again = refuseUpdates(&state, 12_000);
    try testing.expect(again.send == null);
    try testing.expectEqual(Status.Kind.need_user, again.status.?.kind);
    try testing.expectEqual(@as(?Status.Need, .rejected), again.status.?.need);
}

test "a rejected request whose effort updates no one refused asks the user, and a relaunch sends them again" {
    var state: State = .{};
    _ = startNew(&state, 10_000, false);
    const rejected = fail(&state, .rejected, 11_000);
    try testing.expect(rejected.send == null);
    try testing.expectEqual(@as(?Status.Need, .rejected), rejected.status.?.need);

    var dropped: State = .{};
    _ = startNew(&dropped, 10_000, false);
    const record = refuseUpdates(&dropped, 11_000).save.?;
    var resumed: State = .{};
    const relaunch = step(&resumed, .{ .start = .{ .resume_from = record } }, 20_000);
    try testing.expect(!relaunch.send.?.no_effort_updates);
    try testing.expect(refuseUpdates(&resumed, 21_000).send.?.no_effort_updates);
}

test "a blocked reply is resent at once three times, then the request needs the user" {
    var state: State = .{};
    _ = startNew(&state, 0, false);
    var now_ms: u64 = 1_000;
    for (1..content_filter_resends + 1) |count| {
        const resend = fail(&state, .content_filter, now_ms);
        try testing.expect(resend.save != null);
        try testing.expectEqual(Send{}, resend.send.?);
        try testing.expectEqual(Phase.sending, state.phase);
        try testing.expectEqual(Status.Kind.retrying, resend.status.?.kind);
        var expected: [64]u8 = undefined;
        try testing.expectEqualStrings(
            try std.mem.print(&expected, "Blocked by the content filter · retrying ({d}/3)", .{count}),
            resend.status.?.text.slice(),
        );
        try testing.expect(columns(resend.status.?.text.slice()) <= short_columns);
        try testing.expectEqual(@as(u16, @intCast(count + 1)), state.attempt);
        now_ms += 500;
    }
    const asked = fail(&state, .content_filter, now_ms);
    try testing.expect(asked.send == null);
    try testing.expectEqual(Status.Kind.need_user, asked.status.?.kind);
    try testing.expectEqual(Status.Need.content_filter, asked.status.?.need.?);
    try testing.expectEqualStrings("Blocked by the content filter · press Esc and rephrase", asked.status.?.text.slice());
    try testing.expectEqual(Phase.need_user, state.phase);
    try testing.expectEqual(@as(u16, 4), state.attempt);
    try testing.expectEqual(Plan{}, step(&state, .tick, now_ms + 10_000_000));
}

test "after the user continues, the blocks after it get the resends again" {
    var state: State = .{};
    _ = startNew(&state, 0, false);
    _ = blockTimes(&state, content_filter_resends + 1, 1_000);
    try testing.expectEqual(Phase.need_user, state.phase);
    const resent = step(&state, .user_continue, 10_000);
    try testing.expectEqualStrings("Retrying (try 5)", resent.status.?.text.slice());
    var now_ms: u64 = 11_000;
    for (1..content_filter_resends + 1) |count| {
        const resend = fail(&state, .content_filter, now_ms);
        try testing.expect(resend.send != null);
        try testing.expectEqual(@as(u8, @intCast(count)), state.streak);
        now_ms += 500;
    }
    const asked = fail(&state, .content_filter, now_ms);
    try testing.expect(asked.send == null);
    try testing.expectEqual(Status.Need.content_filter, asked.status.?.need.?);
    _ = step(&state, .user_continue, now_ms + 1_000);
    try testing.expectEqual(Finish.succeeded, step(&state, .succeeded, now_ms + 2_000).finish.?);
}

test "a request that gets an answer after two blocks finishes" {
    var state: State = .{};
    _ = startNew(&state, 0, false);
    const second = blockTimes(&state, 2, 1_000);
    try testing.expectEqualStrings("Blocked by the content filter · retrying (2/3)", second.status.?.text.slice());
    try testing.expectEqual(Status.Kind.clear, step(&state, .responding, 2_500).status.?.kind);
    const done = step(&state, .succeeded, 3_000);
    try testing.expectEqual(Finish.succeeded, done.finish.?);
    try testing.expectEqual(Phase.idle, state.phase);
    _ = startNew(&state, 4_000, false);
    try testing.expect(fail(&state, .content_filter, 5_000).send != null);
    try testing.expectEqual(@as(u8, 1), state.streak);
}

test "another failure between blocks starts the content-filter count over, and offline does not" {
    var state: State = .{};
    _ = startNew(&state, 0, false);
    _ = blockTimes(&state, 2, 1_000);
    const dropped = fail(&state, .dropped, 3_000);
    try testing.expect(dropped.send == null);
    try testing.expectEqual(Status.Kind.waiting, dropped.status.?.kind);
    var now_ms = tickUntilSend(&state, 3_000).at_ms;
    for (1..content_filter_resends + 1) |count| {
        const resend = fail(&state, .content_filter, now_ms);
        try testing.expect(resend.send != null);
        try testing.expectEqual(@as(u8, @intCast(count)), state.streak);
        now_ms += 100;
    }
    _ = fail(&state, .offline, now_ms);
    now_ms = tickUntilSend(&state, now_ms).at_ms;
    try testing.expectEqual(@as(u8, content_filter_resends), state.streak);
    try testing.expect(fail(&state, .content_filter, now_ms).send == null);
    try testing.expectEqual(Status.Need.content_filter, state.need.?);
}

test "a resumed request keeps its run of blocks" {
    var state: State = .{};
    _ = startNew(&state, 0, false);
    const record = fail(&state, .content_filter, 1_000).save.?;
    try testing.expectEqual(@as(usize, 32), record.len);
    try testing.expect(decode(record) != null);
    var resumed: State = .{};
    try testing.expect(step(&resumed, .{ .start = .{ .resume_from = record } }, 10).send != null);
    const resend = fail(&resumed, .content_filter, 20);
    try testing.expectEqualStrings("Blocked by the content filter · retrying (2/3)", resend.status.?.text.slice());
}

const SimHost = struct {
    state: State = .{},
    now_ms: u64,
    fast: bool,
    saved: ?Record = null,
    outstanding: bool = false,
    flowing: bool = false,
    status: Status.Kind = .clear,
    need: ?Status.Need = null,
    finished: bool = false,
    crashes: u8 = 0,
    transient_failure_ms: ?u64 = null,
    sign_in_wait_ms: ?u64 = null,

    fn deliver(host: *SimHost, event: Event) !void {
        const was_outstanding = host.outstanding;
        const was_flowing = host.flowing;
        const was_sign_in_wait = !was_outstanding and host.status == .need_user and host.need == .sign_in;
        const was_sign_in_resend = was_outstanding and !was_flowing and host.status == .need_user and host.need == .sign_in;
        const plan = step(&host.state, event, host.now_ms);
        const consumes_send = switch (event) {
            .succeeded, .failed => true,
            else => false,
        };
        const open = was_outstanding and !consumes_send;

        if (plan.save) |record| try testing.expect(decode(record) != null);
        if (plan.send != null) {
            try testing.expect(plan.save != null);
            try testing.expect(!open);
        }
        if (plan.finish) |finish| switch (finish) {
            .succeeded => try testing.expect(event == .succeeded and was_outstanding),
            .cancelled => try testing.expect(event == .user_cancel),
            .crash_loop => try testing.expect(event == .start),
            .failed => try testing.expect(event == .failed and was_outstanding),
        };
        if (!was_outstanding) switch (event) {
            .responding, .succeeded, .failed => try testing.expectEqual(Plan{}, plan),
            else => {},
        };
        if (event == .failed and was_outstanding) {
            switch (event.failed.kind) {
                .offline, .dropped, .unreadable, .server, .rate_limited, .refused => {
                    try testing.expect(plan.send == null);
                    if (was_sign_in_resend and plan.status.?.kind == .need_user) {
                        try testing.expectEqual(Status.Need.sign_in, plan.status.?.need.?);
                    } else {
                        try testing.expectEqual(Status.Kind.waiting, plan.status.?.kind);
                        host.transient_failure_ms = host.now_ms;
                    }
                },
                .content_filter => {
                    try testing.expectEqual(@as(?Failure.Kind, .content_filter), host.state.streak_kind);
                    if (host.state.streak <= content_filter_resends) {
                        try testing.expect(plan.send != null);
                        try testing.expectEqual(Status.Kind.retrying, plan.status.?.kind);
                    } else {
                        try testing.expect(plan.send == null);
                        try testing.expectEqual(Status.Need.content_filter, plan.status.?.need.?);
                    }
                },
                .too_long, .rejected, .sign_in, .quota, .daily_limit => {},
            }
        }
        if (plan.send != null and event == .tick) {
            if (was_sign_in_wait) {
                const asked_at = host.sign_in_wait_ms orelse return error.TestUnexpectedResult;
                try testing.expect(host.now_ms - asked_at >= sign_in_poll_ms);
                try testing.expectEqual(Status.Need.sign_in, plan.status.?.need.?);
            } else {
                const failed_at = host.transient_failure_ms orelse return error.TestUnexpectedResult;
                try testing.expect(host.now_ms - failed_at >= 800);
            }
        }
        if (event == .sign_in_closed) {
            try testing.expectEqual(was_sign_in_wait, plan.send != null);
            if (plan.send != null) try testing.expectEqual(Status.Need.sign_in, plan.status.?.need.?);
        }
        if (plan.status) |status| {
            switch (status.kind) {
                .clear => {},
                .waiting, .retrying, .need_user => try testing.expect(status.text.len > 0),
            }
            try testing.expectEqual(status.kind == .need_user, status.need != null);
            try testing.expect(columns(status.short.slice()) <= short_columns);
            try testing.expect(std.mem.find(u8, status.text.slice(), "Failed") == null);
            try testing.expect(std.mem.findScalar(u8, status.text.slice(), '_') == null);
        }

        if (consumes_send) host.outstanding = false;
        if (event == .responding and was_outstanding) host.flowing = true;
        if (plan.save) |record| host.saved = record;
        if (plan.send != null) {
            host.outstanding = true;
            host.flowing = false;
            host.transient_failure_ms = null;
        }
        if (plan.status) |status| {
            host.status = status.kind;
            host.need = status.need;
            if (plan.send == null and status.need == .sign_in and !was_sign_in_wait) host.sign_in_wait_ms = host.now_ms;
        }
        if (plan.finish != null) {
            host.finished = true;
            host.saved = null;
            host.outstanding = false;
        }
        if (event == .responding and was_outstanding and !was_flowing) {
            try testing.expectEqual(Status.Kind.clear, host.status);
        }
        if (event == .tick and was_outstanding and !was_flowing) {
            if (plan.status) |status| try testing.expect(status.kind != .clear);
        }
    }

    fn userContinue(host: *SimHost) !void {
        if (host.status == .need_user and host.need == .daily_limit) {
            try host.deliver(.user_cancel);
            return;
        }
        try host.deliver(.user_continue);
    }

    fn relaunch(host: *SimHost, graceful: bool) !void {
        if (graceful) {
            try host.deliver(.closing);
        } else {
            host.crashes +|= 1;
        }
        host.state = .{};
        host.outstanding = false;
        host.flowing = false;
        host.status = .clear;
        host.need = null;
        host.transient_failure_ms = null;
        host.sign_in_wait_ms = null;
        host.now_ms += 5_000;
        const record = host.saved orelse return;
        const resumes_send = if (decode(record)) |saved| saved.phase == .sending else false;
        try host.deliver(.{ .start = .{ .resume_from = record, .fast = host.fast, .crashes = host.crashes } });
        try testing.expectEqual(stopsTurn(host.crashes), host.finished);
        if (resumes_send and !host.finished) try testing.expect(host.status != .need_user);
    }
};

fn randomFailure(random: std.Random) Failure {
    const kinds = [_]Failure.Kind{
        .dropped,      .dropped,  .server,   .server,  .offline, .offline,     .unreadable,
        .rate_limited, .too_long, .rejected, .sign_in, .quota,   .daily_limit, .content_filter,
        .refused,      .sign_in,
    };
    const kind = kinds[random.uintLessThan(usize, kinds.len)];
    const hint: ?u32 = if (kind == .rate_limited and random.boolean())
        random.intRangeAtMost(u32, 0, 20_000)
    else
        null;
    return .{ .kind = kind, .retry_after_ms = hint };
}

fn simulate(seed: u64) !void {
    var prng = std.Random.DefaultPrng.init(seed);
    const random = prng.random();
    var host: SimHost = .{
        .now_ms = random.intRangeAtMost(u64, 0, 1 << 40),
        .fast = random.boolean(),
    };
    try host.deliver(.{ .start = .{ .fast = host.fast } });

    var events: usize = 0;
    while (events < 48 and !host.finished) : (events += 1) {
        const roll = random.uintLessThan(u8, 100);
        switch (roll) {
            0...14 => try host.deliver(.responding),
            15...34 => try host.deliver(.{ .failed = randomFailure(random) }),
            35...38 => try host.deliver(.succeeded),
            39...68 => {
                host.now_ms += 1_000;
                try host.deliver(.tick);
            },
            69...72 => try host.userContinue(),
            73 => try host.deliver(.sign_in_closed),
            74...75 => try host.deliver(.user_cancel),
            76...83 => try host.relaunch(false),
            84...90 => try host.relaunch(true),
            else => {
                host.now_ms += random.intRangeAtMost(u64, 1_000, 30 * 60 * 1_000);
                try host.deliver(.tick);
            },
        }
    }

    var steps: usize = 0;
    var ticks_waiting: usize = 0;
    while (!host.finished) : (steps += 1) {
        try testing.expect(steps < 400);
        if (host.outstanding) {
            if (!host.flowing) try host.deliver(.responding);
            try host.deliver(.succeeded);
        } else if (host.status == .need_user) {
            try host.userContinue();
        } else {
            host.now_ms += 1_000;
            ticks_waiting += 1;
            try host.deliver(.tick);
            if (host.outstanding) ticks_waiting = 0;
            try testing.expect(ticks_waiting <= 31);
        }
    }
}

test "simulation: the rules hold across random hosts and faults" {
    var seed: u64 = 0;
    while (seed < 10_000) : (seed += 1) {
        simulate(seed) catch |err| {
            std.debug.print("recovery simulation failed with seed {d}\n", .{seed});
            return err;
        };
    }
}

test "with a retry budget, transient failures end once the budget passes and keep the cause" {
    const causes = [_]Failure.Kind{ .offline, .dropped, .server, .rate_limited, .unreadable };
    for (causes) |kind| {
        var state: State = .{};
        const started = step(&state, .{ .start = .{ .retry_budget_ms = 1_500 } }, 10_000);
        try testing.expect(started.send != null);

        const first = step(&state, .{ .failed = .{ .kind = kind } }, 10_000);
        try testing.expect(first.finish == null);
        try testing.expectEqual(Phase.waiting, state.phase);
        try testing.expectEqual(@as(?Failure.Kind, kind), state.cause);

        const resend = tickUntilSend(&state, 10_000);
        try testing.expect(resend.plan.send != null);

        const second = step(&state, .{ .failed = .{ .kind = kind } }, resend.at_ms);
        try testing.expectEqual(@as(?Finish, .failed), second.finish);
        try testing.expectEqual(Status.Kind.clear, second.status.?.kind);
        try testing.expectEqual(Phase.idle, state.phase);
    }

    var rate_state: State = .{};
    _ = step(&rate_state, .{ .start = .{ .retry_budget_ms = 300_000 } }, 20_000);
    const over_budget = step(&rate_state, .{ .failed = .{ .kind = .rate_limited, .retry_after_ms = 300_001 } }, 20_000);
    try testing.expectEqual(@as(?Finish, .failed), over_budget.finish);
    try testing.expect(over_budget.status == null);
    try testing.expectEqual(Phase.idle, rate_state.phase);

    var next_state: State = .{};
    _ = step(&next_state, .{ .start = .{ .retry_budget_ms = 1_500 } }, 30_000);
    _ = step(&next_state, .{ .failed = .{ .kind = .server } }, 30_000);
    const ok = tickUntilSend(&next_state, 30_000);
    try testing.expectEqual(@as(?Finish, .succeeded), step(&next_state, .succeeded, ok.at_ms).finish);
    _ = step(&next_state, .{ .start = .{ .retry_budget_ms = 1_500 } }, 100_000);
    const fresh_wait = step(&next_state, .{ .failed = .{ .kind = .server } }, 100_000);
    try testing.expect(fresh_wait.finish == null);
    try testing.expectEqual(Phase.waiting, next_state.phase);
}

test "retryBudgetFromValue takes whole milliseconds in range" {
    try testing.expectEqual(default_retry_budget_ms, retryBudgetFromValue(null));
    try testing.expectEqual(default_retry_budget_ms, retryBudgetFromValue(""));
    try testing.expectEqual(default_retry_budget_ms, retryBudgetFromValue("fast"));
    try testing.expectEqual(default_retry_budget_ms, retryBudgetFromValue("-5"));
    try testing.expectEqual(default_retry_budget_ms, retryBudgetFromValue("99"));
    try testing.expectEqual(@as(u64, 100), retryBudgetFromValue("100"));
    try testing.expectEqual(@as(u64, 1_500), retryBudgetFromValue("1500"));
    try testing.expectEqual(default_retry_budget_ms, retryBudgetFromValue("300000"));
    try testing.expectEqual(default_retry_budget_ms, retryBudgetFromValue("300001"));
    try testing.expectEqual(default_retry_budget_ms, retryBudgetFromValue("18446744073709551616"));
}

test "without a retry budget, transient failures never end on time" {
    var state: State = .{};
    var now_ms: u64 = 10_000;
    _ = step(&state, .{ .start = .{} }, now_ms);
    const kinds = [_]Failure.Kind{ .offline, .dropped, .server, .rate_limited, .unreadable };
    for (0..50) |i| {
        const kind = kinds[i % kinds.len];
        const hint: ?u32 = if (kind == .rate_limited) 600_000 else null;
        const plan = step(&state, .{ .failed = .{ .kind = kind, .retry_after_ms = hint } }, now_ms);
        try testing.expect(plan.finish == null);
        try testing.expectEqual(Phase.waiting, state.phase);
        const resend = tickUntilSend(&state, now_ms);
        try testing.expect(resend.plan.send != null);
        now_ms = resend.at_ms;
    }
}
