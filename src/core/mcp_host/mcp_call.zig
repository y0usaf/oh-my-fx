const std = @import("std");

pub const protocol_version: u32 = 1;

pub const max_entries = 64;

pub const follow_wait_ms: u32 = 120_000;

pub const default_capacity: u8 = 16;

pub const max_owners = 1 + 256;

pub const Token = [32]u8;

pub const OwnerId = enum(u32) {
    main = 0,
    _,
};

pub const RequestId = enum(u64) {
    _,
};

pub const Stage = enum {
    authorizing,
    queued,
    calling,
    replying,
    answering,
    abandoned_auth,
    abandoned_call,
};

pub const Decision = enum { allow, deny };
pub const Delivery = enum { delivered, lost };

pub const Outcome = enum { ok, tool_error, failed, busy };

pub const ReplyOutcome = enum { ok, tool_error, failed, denied, busy, ended };

pub const Refusal = enum { closed, unauthorized, unsupported_version, not_followed, busy };

pub const Drop = enum {
    stale,
    result_dropped,
    reply_lost,
};

pub const Owner = struct {
    id: OwnerId,
    token: Token,
    followed: bool = false,
};

pub const Entry = struct {
    id: RequestId,
    owner: OwnerId,
    stage: Stage,
};

pub const State = struct {
    open: bool = false,
    capacity: u8 = default_capacity,
    entry_limit: u8 = max_entries,
    owners: [max_owners]?Owner = @splat(null),
    next: u64 = 0,
    slots: [max_entries]?Entry = @splat(null),

    pub fn init(capacity: u8, entry_limit: u8) State {
        std.debug.assert(capacity >= 1 and capacity <= entry_limit and entry_limit <= max_entries);
        return .{ .capacity = capacity, .entry_limit = entry_limit };
    }
};

pub const Event = union(enum) {
    started: Token,
    stopped,
    owner_added: struct { owner: OwnerId, token: Token },
    owner_followed: OwnerId,
    owner_unfollowed: struct { owner: OwnerId, cancel: bool },
    owner_removed: OwnerId,
    request: struct { token: Token, version: u32 },
    authorized: struct { id: RequestId, decision: Decision },
    call_finished: struct { id: RequestId, outcome: Outcome },
    reply_done: struct { id: RequestId, delivery: Delivery },
    client_gone: RequestId,
    queue_timeout: RequestId,
};

pub const Work = struct {
    id: RequestId,
    owner: OwnerId,
};

pub const Effect = union(enum) {
    refuse: Refusal,
    authorize: Work,
    call: Work,
    withdraw: RequestId,
    cancel: RequestId,
    reply: struct { id: RequestId, outcome: ReplyOutcome },
    log: struct { id: RequestId, drop: Drop },
};

pub const max_effects = max_entries;

pub const Output = struct {
    buffer: [max_effects]Effect = undefined,
    len: usize = 0,

    pub fn effects(self: *const Output) []const Effect {
        return self.buffer[0..self.len];
    }

    fn push(self: *Output, effect: Effect) void {
        self.buffer[self.len] = effect;
        self.len += 1;
    }
};

pub fn step(state: *State, event: Event) Output {
    return switch (event) {
        .started => |token| onStarted(state, token),
        .stopped => onStopped(state),
        .owner_added => |added| onOwnerAdded(state, added.owner, added.token),
        .owner_followed => |owner| onOwnerFollowed(state, owner),
        .owner_unfollowed => |unfollowed| onOwnerUnfollowed(state, unfollowed.owner, unfollowed.cancel),
        .owner_removed => |owner| onOwnerRemoved(state, owner),
        .request => |request| onRequest(state, request.token, request.version),
        .authorized => |answer| onAuthorized(state, answer.id, answer.decision),
        .call_finished => |finished| onCallFinished(state, finished.id, finished.outcome),
        .reply_done => |done| onReplyDone(state, done.id, done.delivery),
        .client_gone => |id| onClientGone(state, id),
        .queue_timeout => |id| onQueueTimeout(state, id),
    };
}

fn logged(id: RequestId, drop: Drop) Output {
    var out: Output = .{};
    out.push(.{ .log = .{ .id = id, .drop = drop } });
    return out;
}

fn onStarted(state: *State, token: Token) Output {
    if (state.open) return .{};
    state.open = true;
    state.owners = @splat(null);
    state.owners[0] = .{ .id = .main, .token = token };
    return .{};
}

fn onStopped(state: *State) Output {
    if (!state.open) return .{};
    var out: Output = .{};
    state.open = false;
    state.owners = @splat(null);
    abandonWhere(state, &out, null);
    return out;
}

fn onOwnerAdded(state: *State, owner: OwnerId, token: Token) Output {
    if (!state.open or ownerSlot(state, owner) != null or ownerOf(state, token) != null) return .{};
    for (&state.owners) |*slot| {
        if (slot.* == null) {
            slot.* = .{ .id = owner, .token = token };
            return .{};
        }
    }
    return .{};
}

fn onOwnerRemoved(state: *State, owner: OwnerId) Output {
    if (owner == .main) return .{};
    const index = ownerSlot(state, owner) orelse return .{};
    var out: Output = .{};
    state.owners[index] = null;
    abandonWhere(state, &out, owner);
    return out;
}

fn onOwnerFollowed(state: *State, owner: OwnerId) Output {
    if (owner == .main) return .{};
    const index = ownerSlot(state, owner) orelse return .{};
    state.owners[index].?.followed = true;
    return .{};
}

fn onOwnerUnfollowed(state: *State, owner: OwnerId, cancel: bool) Output {
    if (owner == .main) return .{};
    const index = ownerSlot(state, owner) orelse return .{};
    var out: Output = .{};
    state.owners[index].?.followed = false;
    if (cancel) abandonWhere(state, &out, owner);
    return out;
}

fn isFollowed(state: *const State, owner: OwnerId) bool {
    if (owner == .main) return true;
    const index = ownerSlot(state, owner) orelse return false;
    return state.owners[index].?.followed;
}

pub fn followWaitOver(waited_ms: i64, limit_ms: u32) bool {
    return waited_ms >= @as(i64, limit_ms);
}

fn refusal(state: *const State, owner: ?OwnerId, version: u32) ?Refusal {
    if (!state.open) return .closed;
    if (owner == null) return .unauthorized;
    if (version != protocol_version) return .unsupported_version;
    if (!isFollowed(state, owner.?)) return .not_followed;
    if (entryCount(state) >= state.entry_limit) return .busy;
    return null;
}

fn onRequest(state: *State, token: Token, version: u32) Output {
    const owner = ownerOf(state, token);
    var out: Output = .{};
    if (refusal(state, owner, version)) |reason| {
        out.push(.{ .refuse = reason });
        return out;
    }
    const id: RequestId = @fromBackingInt(state.next);
    state.next += 1;
    state.slots[freeSlot(state)] = .{ .id = id, .owner = owner.?, .stage = .authorizing };
    out.push(.{ .authorize = .{ .id = id, .owner = owner.? } });
    return out;
}

fn onAuthorized(state: *State, id: RequestId, decision: Decision) Output {
    const index = slotOf(state, id) orelse return logged(id, .stale);
    var out: Output = .{};
    switch (state.slots[index].?.stage) {
        .authorizing => switch (decision) {
            .allow => {
                state.slots[index].?.stage = .queued;
                promote(state, &out);
            },
            .deny => {
                state.slots[index].?.stage = .answering;
                out.push(.{ .reply = .{ .id = id, .outcome = .denied } });
            },
        },
        .abandoned_auth => state.slots[index] = null,
        .queued, .calling, .replying, .answering, .abandoned_call => return logged(id, .stale),
    }
    return out;
}

fn onCallFinished(state: *State, id: RequestId, outcome: Outcome) Output {
    const index = slotOf(state, id) orelse return logged(id, .stale);
    var out: Output = .{};
    switch (state.slots[index].?.stage) {
        .calling => {
            const reply: ReplyOutcome = switch (outcome) {
                .ok => .ok,
                .tool_error => .tool_error,
                .failed => .failed,
                .busy => .busy,
            };
            state.slots[index].?.stage = .replying;
            out.push(.{ .reply = .{ .id = id, .outcome = reply } });
        },
        .abandoned_call => {
            state.slots[index] = null;
            if (outcome == .ok or outcome == .tool_error) out.push(.{ .log = .{ .id = id, .drop = .result_dropped } });
            promote(state, &out);
        },
        .authorizing, .queued, .replying, .answering, .abandoned_auth => return logged(id, .stale),
    }
    return out;
}

fn onReplyDone(state: *State, id: RequestId, delivery: Delivery) Output {
    const index = slotOf(state, id) orelse return logged(id, .stale);
    switch (state.slots[index].?.stage) {
        .replying, .answering => {},
        else => return logged(id, .stale),
    }
    var out: Output = .{};
    state.slots[index] = null;
    if (delivery == .lost) out.push(.{ .log = .{ .id = id, .drop = .reply_lost } });
    promote(state, &out);
    return out;
}

fn onClientGone(state: *State, id: RequestId) Output {
    const index = slotOf(state, id) orelse return .{};
    var out: Output = .{};
    switch (state.slots[index].?.stage) {
        .queued => state.slots[index] = null,
        else => letGo(state, &out, index),
    }
    return out;
}

fn onQueueTimeout(state: *State, id: RequestId) Output {
    const index = slotOf(state, id) orelse return logged(id, .stale);
    if (state.slots[index].?.stage != .queued) return logged(id, .stale);
    var out: Output = .{};
    state.slots[index].?.stage = .answering;
    out.push(.{ .reply = .{ .id = id, .outcome = .busy } });
    return out;
}

fn promote(state: *State, out: *Output) void {
    while (inFlight(state) < state.capacity) {
        const index = firstQueued(state) orelse return;
        const entry = &state.slots[index].?;
        entry.stage = .calling;
        out.push(.{ .call = .{ .id = entry.id, .owner = entry.owner } });
    }
}

fn inFlight(state: *const State) usize {
    var count: usize = 0;
    for (&state.slots) |*slot| {
        const entry = slot.* orelse continue;
        switch (entry.stage) {
            .calling, .replying, .abandoned_call => count += 1,
            else => {},
        }
    }
    return count;
}

fn firstQueued(state: *const State) ?usize {
    var first: ?usize = null;
    for (&state.slots, 0..) |*slot, index| {
        const entry = slot.* orelse continue;
        if (entry.stage != .queued) continue;
        if (first) |current| if (@backingInt(state.slots[current].?.id) < @backingInt(entry.id)) continue;
        first = index;
    }
    return first;
}

fn abandonWhere(state: *State, out: *Output, owner: ?OwnerId) void {
    for (&state.slots, 0..) |*slot, index| {
        const entry = slot.* orelse continue;
        if (owner) |only| if (entry.owner != only) continue;
        letGo(state, out, index);
    }
}

fn letGo(state: *State, out: *Output, index: usize) void {
    const entry = &state.slots[index].?;
    switch (entry.stage) {
        .authorizing => {
            entry.stage = .abandoned_auth;
            out.push(.{ .withdraw = entry.id });
        },
        .calling => {
            entry.stage = .abandoned_call;
            out.push(.{ .cancel = entry.id });
        },
        .queued => {
            entry.stage = .answering;
            out.push(.{ .reply = .{ .id = entry.id, .outcome = .ended } });
        },
        .replying, .answering, .abandoned_auth, .abandoned_call => {},
    }
}

pub fn ownerOf(state: *const State, token: Token) ?OwnerId {
    var found: ?OwnerId = null;
    for (&state.owners) |*slot| {
        const owner = slot.* orelse continue;
        if (std.crypto.timing_safe.eql(Token, owner.token, token)) found = owner.id;
    }
    return found;
}

fn ownerSlot(state: *const State, owner: OwnerId) ?usize {
    for (&state.owners, 0..) |*slot, index| {
        if (slot.*) |registered| if (registered.id == owner) return index;
    }
    return null;
}

fn slotOf(state: *const State, id: RequestId) ?usize {
    for (&state.slots, 0..) |*slot, index| {
        if (slot.*) |entry| if (entry.id == id) return index;
    }
    return null;
}

pub fn stageOf(state: *const State, id: RequestId) ?Stage {
    const index = slotOf(state, id) orelse return null;
    return state.slots[index].?.stage;
}

fn entryCount(state: *const State) usize {
    var count: usize = 0;
    for (&state.slots) |*slot| {
        if (slot.* != null) count += 1;
    }
    return count;
}

fn freeSlot(state: *const State) usize {
    for (&state.slots, 0..) |*slot, index| {
        if (slot.* == null) return index;
    }
    unreachable;
}

pub const Abstract = struct {
    open: bool,
    next: u64,
    owners_buffer: [max_owners]Owner = undefined,
    owners_len: usize = 0,
    entries_buffer: [max_entries]Entry = undefined,
    entries_len: usize = 0,

    pub fn owners(self: *const Abstract) []const Owner {
        return self.owners_buffer[0..self.owners_len];
    }

    pub fn entries(self: *const Abstract) []const Entry {
        return self.entries_buffer[0..self.entries_len];
    }
};

pub fn abstract(state: *const State) Abstract {
    var result: Abstract = .{ .open = state.open, .next = state.next };
    for (state.owners) |slot| {
        const owner = slot orelse continue;
        result.owners_buffer[result.owners_len] = owner;
        result.owners_len += 1;
    }
    for (state.slots) |slot| {
        const entry = slot orelse continue;
        result.entries_buffer[result.entries_len] = entry;
        result.entries_len += 1;
    }
    std.mem.sort(Owner, result.owners_buffer[0..result.owners_len], {}, ownerBefore);
    std.mem.sort(Entry, result.entries_buffer[0..result.entries_len], {}, entryBefore);
    return result;
}

fn ownerBefore(_: void, a: Owner, b: Owner) bool {
    return @backingInt(a.id) < @backingInt(b.id);
}

fn entryBefore(_: void, a: Entry, b: Entry) bool {
    return @backingInt(a.id) < @backingInt(b.id);
}

const testing = std.testing;
const main_token: Token = @splat(0x11);
const child_token: Token = @splat(0x22);
const forged_token: Token = @splat(0xff);
const child: OwnerId = @fromBackingInt(1);

fn rid(n: u64) RequestId {
    return @fromBackingInt(n);
}

fn run(state: State, events: []const Event) State {
    var current = state;
    for (events) |event| _ = step(&current, event);
    return current;
}

const TestStep = struct {
    state: State,
    out: Output,
};

fn stepCopy(state: State, event: Event) TestStep {
    var next = state;
    const out = step(&next, event);
    return .{ .state = next, .out = out };
}

fn single(out: Output) Effect {
    std.debug.assert(out.len == 1);
    return out.buffer[0];
}

test "a request is admitted only with a token in force and the supported version" {
    const closed = State.init(2, 2);
    try testing.expectEqual(Effect{ .refuse = .closed }, single(stepCopy(closed, .{ .request = .{ .token = main_token, .version = 1 } }).out));

    const open = run(closed, &.{.{ .started = main_token }});
    try testing.expectEqual(Effect{ .refuse = .unauthorized }, single(stepCopy(open, .{ .request = .{ .token = forged_token, .version = 1 } }).out));
    try testing.expectEqual(Effect{ .refuse = .unauthorized }, single(stepCopy(open, .{ .request = .{ .token = forged_token, .version = 2 } }).out));
    try testing.expectEqual(Effect{ .refuse = .unsupported_version }, single(stepCopy(open, .{ .request = .{ .token = main_token, .version = 2 } }).out));

    const admitted = stepCopy(open, .{ .request = .{ .token = main_token, .version = 1 } });
    try testing.expectEqual(Effect{ .authorize = .{ .id = rid(0), .owner = .main } }, single(admitted.out));
    try testing.expectEqual(@as(u64, 1), admitted.state.next);

    const restarted = run(admitted.state, &.{ .stopped, .{ .started = child_token } });
    try testing.expectEqual(Effect{ .refuse = .unauthorized }, single(stepCopy(restarted, .{ .request = .{ .token = main_token, .version = 1 } }).out));
}

test "a full owner table leaves a new owner out, and its requests are refused" {
    var state = run(State.init(2, 2), &.{.{ .started = main_token }});
    var n: u32 = 1;
    while (n < max_owners) : (n += 1) {
        var token: Token = @splat(0);
        std.mem.writeInt(u32, token[0..4], n, .little);
        token[31] = 0xee;
        _ = step(&state, .{ .owner_added = .{ .owner = @fromBackingInt(n), .token = token } });
    }
    const late_token: Token = @splat(0xab);
    const full = stepCopy(state, .{ .owner_added = .{ .owner = @fromBackingInt(max_owners), .token = late_token } });
    try testing.expectEqual(@as(usize, 0), full.out.effects().len);
    try testing.expectEqualDeep(state, full.state);
    try testing.expectEqual(Effect{ .refuse = .unauthorized }, single(stepCopy(full.state, .{ .request = .{ .token = late_token, .version = 1 } }).out));
}

test "a call starts only after the permission check allows it, once per request" {
    const waiting = run(State.init(2, 2), &.{ .{ .started = main_token }, .{ .request = .{ .token = main_token, .version = 1 } } });
    const allowed = stepCopy(waiting, .{ .authorized = .{ .id = rid(0), .decision = .allow } });
    try testing.expectEqual(Effect{ .call = .{ .id = rid(0), .owner = .main } }, single(allowed.out));
    const again = stepCopy(allowed.state, .{ .authorized = .{ .id = rid(0), .decision = .allow } });
    try testing.expectEqual(Effect{ .log = .{ .id = rid(0), .drop = .stale } }, single(again.out));
    try testing.expectEqualDeep(allowed.state, again.state);

    const denied = stepCopy(waiting, .{ .authorized = .{ .id = rid(0), .decision = .deny } });
    try testing.expectEqual(Effect{ .reply = .{ .id = rid(0), .outcome = .denied } }, single(denied.out));
}

test "a subagent's requests act for it, and its end lets them go" {
    const two = run(State.init(2, 2), &.{
        .{ .started = main_token },
        .{ .owner_added = .{ .owner = child, .token = child_token } },
        .{ .owner_followed = child },
        .{ .request = .{ .token = child_token, .version = 1 } },
        .{ .request = .{ .token = child_token, .version = 1 } },
    });
    const calling = stepCopy(two, .{ .authorized = .{ .id = rid(0), .decision = .allow } });
    try testing.expectEqual(Effect{ .call = .{ .id = rid(0), .owner = child } }, single(calling.out));
    const ended = stepCopy(calling.state, .{ .owner_removed = child });
    try testing.expectEqual(@as(usize, 2), ended.out.len);
    try testing.expectEqual(Effect{ .cancel = rid(0) }, ended.out.buffer[0]);
    try testing.expectEqual(Effect{ .withdraw = rid(1) }, ended.out.buffer[1]);
    try testing.expectEqual(Effect{ .refuse = .unauthorized }, single(stepCopy(ended.state, .{ .request = .{ .token = child_token, .version = 1 } }).out));
}

test "stopping lets work go, but each request keeps its slot until its work ends" {
    const busy = run(State.init(2, 2), &.{
        .{ .started = main_token },
        .{ .request = .{ .token = main_token, .version = 1 } },
        .{ .request = .{ .token = main_token, .version = 1 } },
        .{ .authorized = .{ .id = rid(0), .decision = .allow } },
    });
    try testing.expectEqual(Effect{ .refuse = .busy }, single(stepCopy(busy, .{ .request = .{ .token = main_token, .version = 1 } }).out));
    const stopped = stepCopy(busy, .stopped);
    try testing.expectEqual(@as(usize, 2), stopped.out.len);
    const reopened = run(stopped.state, &.{.{ .started = child_token }});
    try testing.expectEqual(Effect{ .refuse = .busy }, single(stepCopy(reopened, .{ .request = .{ .token = child_token, .version = 1 } }).out));
    const freed = stepCopy(reopened, .{ .authorized = .{ .id = rid(1), .decision = .allow } });
    try testing.expectEqual(@as(usize, 0), freed.out.len);
    try testing.expectEqual(Effect{ .authorize = .{ .id = rid(2), .owner = .main } }, single(stepCopy(freed.state, .{ .request = .{ .token = child_token, .version = 1 } }).out));
}

test "a result whose client is gone is dropped and logged, and so is a reply that was lost" {
    const calling = run(State.init(2, 2), &.{
        .{ .started = main_token },
        .{ .request = .{ .token = main_token, .version = 1 } },
        .{ .authorized = .{ .id = rid(0), .decision = .allow } },
    });
    const gone = stepCopy(calling, .{ .client_gone = rid(0) });
    try testing.expectEqual(Effect{ .cancel = rid(0) }, single(gone.out));
    try testing.expectEqual(Effect{ .log = .{ .id = rid(0), .drop = .result_dropped } }, single(stepCopy(gone.state, .{ .call_finished = .{ .id = rid(0), .outcome = .ok } }).out));
    try testing.expectEqual(@as(usize, 0), stepCopy(gone.state, .{ .call_finished = .{ .id = rid(0), .outcome = .failed } }).out.len);

    const replying = stepCopy(calling, .{ .call_finished = .{ .id = rid(0), .outcome = .tool_error } });
    try testing.expectEqual(Effect{ .reply = .{ .id = rid(0), .outcome = .tool_error } }, single(replying.out));
    try testing.expectEqual(Effect{ .log = .{ .id = rid(0), .drop = .reply_lost } }, single(stepCopy(replying.state, .{ .reply_done = .{ .id = rid(0), .delivery = .lost } }).out));
}

test "abstract lists registrations by owner and entries by id" {
    const state = run(State.init(3, 3), &.{
        .{ .started = main_token },
        .{ .request = .{ .token = main_token, .version = 1 } },
        .{ .request = .{ .token = main_token, .version = 1 } },
        .{ .authorized = .{ .id = rid(0), .decision = .deny } },
        .{ .reply_done = .{ .id = rid(0), .delivery = .delivered } },
        .{ .request = .{ .token = main_token, .version = 1 } },
    });
    try testing.expectEqual(rid(2), state.slots[0].?.id);
    const view = abstract(&state);
    try testing.expectEqual(@as(usize, 2), view.entries().len);
    try testing.expectEqual(rid(1), view.entries()[0].id);
    try testing.expectEqual(rid(2), view.entries()[1].id);
    try testing.expectEqual(@as(usize, 1), view.owners().len);
}

fn randomEvent(random: std.Random) Event {
    const pick = random.uintLessThan(u8, 12);
    const any_id = rid(random.uintLessThan(u64, 6));
    const tokens = [_]Token{ main_token, child_token, forged_token };
    return switch (pick) {
        0 => .{ .started = tokens[random.uintLessThan(usize, 2)] },
        1 => if (random.boolean()) .stopped else .{ .owner_removed = child },
        2 => .{ .owner_added = .{ .owner = child, .token = tokens[random.uintLessThan(usize, 2)] } },
        3, 4 => .{ .request = .{ .token = tokens[random.uintLessThan(usize, 3)], .version = if (random.uintLessThan(u8, 5) == 0) 2 else 1 } },
        5 => .{ .authorized = .{ .id = any_id, .decision = if (random.boolean()) .allow else .deny } },
        6 => .{ .call_finished = .{ .id = any_id, .outcome = random.enumValue(Outcome) } },
        7 => .{ .reply_done = .{ .id = any_id, .delivery = if (random.boolean()) .delivered else .lost } },
        8 => .{ .owner_followed = child },
        9 => .{ .owner_unfollowed = .{ .owner = child, .cancel = random.boolean() } },
        10 => .{ .queue_timeout = any_id },
        else => .{ .client_gone = any_id },
    };
}

test "seeded random event sequences keep the bounds, the queue's order, and one call per request" {
    var prng = std.Random.DefaultPrng.init(20261029);
    const random = prng.random();
    for (0..400) |_| {
        var state = State.init(2, 4);
        var called: [64]bool = @splat(false);
        for (0..80) |_| {
            const before = state;
            const event = randomEvent(random);
            const out = step(&state, event);
            try testing.expect(entryCount(&state) <= state.entry_limit);
            try testing.expect(inFlight(&state) <= state.capacity);
            try testing.expect(out.len <= state.entry_limit);
            if (firstQueued(&state) != null) try testing.expectEqual(@as(usize, state.capacity), inFlight(&state));
            for (out.effects()) |effect| switch (effect) {
                .call => |work| {
                    const was = before.slots[slotOf(&before, work.id).?].?.stage;
                    switch (was) {
                        .queued => {},
                        .authorizing => try testing.expect(event == .authorized and event.authorized.decision == .allow and event.authorized.id == work.id),
                        else => return error.TestUnexpectedResult,
                    }
                    if (firstQueued(&state)) |index| try testing.expect(@backingInt(state.slots[index].?.id) > @backingInt(work.id));
                    const n: usize = @intCast(@backingInt(work.id));
                    try testing.expect(!called[n]);
                    called[n] = true;
                },
                .authorize => |work| try testing.expectEqual(before.next, @backingInt(work.id)),
                else => {},
            };
            for (state.slots) |slot| {
                const entry = slot orelse continue;
                try testing.expect(@backingInt(entry.id) < state.next);
                switch (entry.stage) {
                    .authorizing, .calling, .queued => try testing.expect(ownerSlot(&state, entry.owner) != null),
                    else => {},
                }
            }
        }
    }
}

test "an allowed request past the calls in flight waits its turn, first in first out, and runs when one ends" {
    const three = run(State.init(1, 4), &.{
        .{ .started = main_token },
        .{ .request = .{ .token = main_token, .version = 1 } },
        .{ .request = .{ .token = main_token, .version = 1 } },
        .{ .request = .{ .token = main_token, .version = 1 } },
        .{ .authorized = .{ .id = rid(0), .decision = .allow } },
    });
    try testing.expectEqual(@as(usize, 0), stepCopy(three, .{ .authorized = .{ .id = rid(2), .decision = .allow } }).out.len);
    const queued = run(three, &.{ .{ .authorized = .{ .id = rid(2), .decision = .allow } }, .{ .authorized = .{ .id = rid(1), .decision = .allow } } });
    try testing.expectEqual(Stage.queued, queued.slots[slotOf(&queued, rid(1)).?].?.stage);
    try testing.expectEqual(Stage.queued, queued.slots[slotOf(&queued, rid(2)).?].?.stage);
    const replying = stepCopy(queued, .{ .call_finished = .{ .id = rid(0), .outcome = .ok } });
    try testing.expectEqual(Effect{ .reply = .{ .id = rid(0), .outcome = .ok } }, single(replying.out));
    const next = stepCopy(replying.state, .{ .reply_done = .{ .id = rid(0), .delivery = .delivered } });
    try testing.expectEqual(Effect{ .call = .{ .id = rid(1), .owner = .main } }, single(next.out));
    try testing.expectEqual(Stage.queued, next.state.slots[slotOf(&next.state, rid(2)).?].?.stage);
}

test "a prompt and a short answer hold no room, so requests waiting for their checks never make a call wait" {
    const prompts = run(State.init(1, 4), &.{
        .{ .started = main_token },
        .{ .request = .{ .token = main_token, .version = 1 } },
        .{ .request = .{ .token = main_token, .version = 1 } },
        .{ .request = .{ .token = main_token, .version = 1 } },
        .{ .authorized = .{ .id = rid(0), .decision = .deny } },
    });
    try testing.expectEqual(Effect{ .call = .{ .id = rid(2), .owner = .main } }, single(stepCopy(prompts, .{ .authorized = .{ .id = rid(2), .decision = .allow } }).out));
    const full = run(prompts, &.{.{ .request = .{ .token = main_token, .version = 1 } }});
    try testing.expectEqual(Effect{ .refuse = .busy }, single(stepCopy(full, .{ .request = .{ .token = main_token, .version = 1 } }).out));
}

test "a request that waits for room runs nothing when its client leaves, its wait runs out, or its command ends" {
    const waiting = run(State.init(1, 4), &.{
        .{ .started = main_token },
        .{ .owner_added = .{ .owner = child, .token = child_token } },
        .{ .owner_followed = child },
        .{ .request = .{ .token = main_token, .version = 1 } },
        .{ .request = .{ .token = child_token, .version = 1 } },
        .{ .authorized = .{ .id = rid(0), .decision = .allow } },
        .{ .authorized = .{ .id = rid(1), .decision = .allow } },
    });
    try testing.expectEqual(Stage.queued, waiting.slots[slotOf(&waiting, rid(1)).?].?.stage);
    const gone = stepCopy(waiting, .{ .client_gone = rid(1) });
    try testing.expectEqual(@as(usize, 0), gone.out.len);
    try testing.expectEqual(@as(?usize, null), slotOf(&gone.state, rid(1)));

    const timed_out = stepCopy(waiting, .{ .queue_timeout = rid(1) });
    try testing.expectEqual(Effect{ .reply = .{ .id = rid(1), .outcome = .busy } }, single(timed_out.out));
    try testing.expectEqual(Effect{ .log = .{ .id = rid(1), .drop = .stale } }, single(stepCopy(timed_out.state, .{ .queue_timeout = rid(1) }).out));
    try testing.expectEqual(Effect{ .log = .{ .id = rid(0), .drop = .stale } }, single(stepCopy(waiting, .{ .queue_timeout = rid(0) }).out));

    const ended = stepCopy(waiting, .{ .owner_removed = child });
    try testing.expectEqual(Effect{ .reply = .{ .id = rid(1), .outcome = .ended } }, single(ended.out));
    try testing.expectEqual(Stage.answering, ended.state.slots[slotOf(&ended.state, rid(1)).?].?.stage);
}

test "a call that found no room on its server replies busy, ran nothing, and frees its room" {
    const two = run(State.init(1, 4), &.{
        .{ .started = main_token },
        .{ .request = .{ .token = main_token, .version = 1 } },
        .{ .request = .{ .token = main_token, .version = 1 } },
        .{ .authorized = .{ .id = rid(0), .decision = .allow } },
        .{ .authorized = .{ .id = rid(1), .decision = .allow } },
    });
    const busy = stepCopy(two, .{ .call_finished = .{ .id = rid(0), .outcome = .busy } });
    try testing.expectEqual(Effect{ .reply = .{ .id = rid(0), .outcome = .busy } }, single(busy.out));
    try testing.expectEqual(Effect{ .call = .{ .id = rid(1), .owner = .main } }, single(stepCopy(busy.state, .{ .reply_done = .{ .id = rid(0), .delivery = .delivered } }).out));
    const left = run(two, &.{.{ .client_gone = rid(0) }});
    try testing.expectEqual(Effect{ .call = .{ .id = rid(1), .owner = .main } }, single(stepCopy(left, .{ .call_finished = .{ .id = rid(0), .outcome = .busy } }).out));
}

test "an unfollowed owner's request is refused not_followed and is admitted after owner_followed" {
    const added = run(State.init(2, 2), &.{
        .{ .started = main_token },
        .{ .owner_added = .{ .owner = child, .token = child_token } },
    });
    const refused = stepCopy(added, .{ .request = .{ .token = child_token, .version = 1 } });
    try testing.expectEqual(Effect{ .refuse = .not_followed }, single(refused.out));
    try testing.expectEqual(@as(u64, 0), refused.state.next);
    try testing.expectEqual(@as(usize, 0), entryCount(&refused.state));

    try testing.expectEqual(@as(usize, 0), stepCopy(refused.state, .{ .owner_followed = .main }).out.len);
    try testing.expectEqual(@as(usize, 0), stepCopy(refused.state, .{ .owner_followed = @fromBackingInt(99) }).out.len);
    try testing.expectEqual(@as(usize, 0), stepCopy(refused.state, .{ .owner_unfollowed = .{ .owner = .main, .cancel = true } }).out.len);
    try testing.expectEqual(@as(usize, 0), stepCopy(refused.state, .{ .owner_unfollowed = .{ .owner = @fromBackingInt(99), .cancel = true } }).out.len);

    const followed = stepCopy(refused.state, .{ .owner_followed = child });
    try testing.expectEqual(@as(usize, 0), followed.out.len);
    const admitted = stepCopy(followed.state, .{ .request = .{ .token = child_token, .version = 1 } });
    try testing.expectEqual(Effect{ .authorize = .{ .id = rid(0), .owner = child } }, single(admitted.out));
}

test "the refusal order checks version before not_followed and not_followed before busy" {
    const full = run(State.init(2, 2), &.{
        .{ .started = main_token },
        .{ .owner_added = .{ .owner = child, .token = child_token } },
        .{ .request = .{ .token = main_token, .version = 1 } },
        .{ .request = .{ .token = main_token, .version = 1 } },
    });
    try testing.expectEqual(Effect{ .refuse = .unsupported_version }, single(stepCopy(full, .{ .request = .{ .token = child_token, .version = 2 } }).out));
    try testing.expectEqual(Effect{ .refuse = .not_followed }, single(stepCopy(full, .{ .request = .{ .token = child_token, .version = 1 } }).out));
    const followed = stepCopy(full, .{ .owner_followed = child });
    try testing.expectEqual(Effect{ .refuse = .busy }, single(stepCopy(followed.state, .{ .request = .{ .token = child_token, .version = 1 } }).out));
}

test "owner_unfollowed without cancel keeps running work and the token" {
    const calling = run(State.init(2, 2), &.{
        .{ .started = main_token },
        .{ .owner_added = .{ .owner = child, .token = child_token } },
        .{ .owner_followed = child },
        .{ .request = .{ .token = child_token, .version = 1 } },
        .{ .request = .{ .token = child_token, .version = 1 } },
        .{ .authorized = .{ .id = rid(0), .decision = .allow } },
    });
    const unfollowed = stepCopy(calling, .{ .owner_unfollowed = .{ .owner = child, .cancel = false } });
    try testing.expectEqual(@as(usize, 0), unfollowed.out.len);
    try testing.expectEqual(Stage.calling, unfollowed.state.slots[0].?.stage);
    try testing.expectEqual(Stage.authorizing, unfollowed.state.slots[1].?.stage);
    try testing.expectEqual(Effect{ .refuse = .not_followed }, single(stepCopy(unfollowed.state, .{ .request = .{ .token = child_token, .version = 1 } }).out));
    try testing.expectEqual(Effect{ .reply = .{ .id = rid(0), .outcome = .ok } }, single(stepCopy(unfollowed.state, .{ .call_finished = .{ .id = rid(0), .outcome = .ok } }).out));
    try testing.expectEqual(Effect{ .call = .{ .id = rid(1), .owner = child } }, single(stepCopy(unfollowed.state, .{ .authorized = .{ .id = rid(1), .decision = .allow } }).out));
}

test "owner_unfollowed with cancel lets work go and keeps the token" {
    const active = run(State.init(2, 2), &.{
        .{ .started = main_token },
        .{ .owner_added = .{ .owner = child, .token = child_token } },
        .{ .owner_followed = child },
        .{ .request = .{ .token = child_token, .version = 1 } },
        .{ .request = .{ .token = child_token, .version = 1 } },
        .{ .authorized = .{ .id = rid(0), .decision = .allow } },
    });
    const cancelled = stepCopy(active, .{ .owner_unfollowed = .{ .owner = child, .cancel = true } });
    try testing.expectEqual(@as(usize, 2), cancelled.out.len);
    try testing.expectEqual(Effect{ .cancel = rid(0) }, cancelled.out.buffer[0]);
    try testing.expectEqual(Effect{ .withdraw = rid(1) }, cancelled.out.buffer[1]);
    try testing.expectEqual(Stage.abandoned_call, cancelled.state.slots[0].?.stage);
    try testing.expectEqual(Stage.abandoned_auth, cancelled.state.slots[1].?.stage);
    try testing.expectEqual(Effect{ .refuse = .not_followed }, single(stepCopy(cancelled.state, .{ .request = .{ .token = child_token, .version = 1 } }).out));
    const drained = run(cancelled.state, &.{
        .{ .call_finished = .{ .id = rid(0), .outcome = .failed } },
        .{ .authorized = .{ .id = rid(1), .decision = .deny } },
        .{ .owner_followed = child },
    });
    try testing.expectEqual(Effect{ .authorize = .{ .id = rid(2), .owner = child } }, single(stepCopy(drained, .{ .request = .{ .token = child_token, .version = 1 } }).out));
}

test "owner_removed still ends a followed owner" {
    const calling = run(State.init(2, 2), &.{
        .{ .started = main_token },
        .{ .owner_added = .{ .owner = child, .token = child_token } },
        .{ .owner_followed = child },
        .{ .request = .{ .token = child_token, .version = 1 } },
        .{ .authorized = .{ .id = rid(0), .decision = .allow } },
    });
    const ended = stepCopy(calling, .{ .owner_removed = child });
    try testing.expectEqual(Effect{ .cancel = rid(0) }, single(ended.out));
    try testing.expect(ownerSlot(&ended.state, child) == null);
    try testing.expectEqual(Effect{ .refuse = .unauthorized }, single(stepCopy(ended.state, .{ .request = .{ .token = child_token, .version = 1 } }).out));
}

test "followWaitOver reports true at and past the limit and false below it" {
    try testing.expect(!followWaitOver(-1, follow_wait_ms));
    try testing.expect(!followWaitOver(0, follow_wait_ms));
    try testing.expect(!followWaitOver(follow_wait_ms - 1, follow_wait_ms));
    try testing.expect(followWaitOver(follow_wait_ms, follow_wait_ms));
    try testing.expect(followWaitOver(follow_wait_ms + 1, follow_wait_ms));
    try testing.expect(followWaitOver(0, 0));
}
