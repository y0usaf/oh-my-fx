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
