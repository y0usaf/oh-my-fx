const std = @import("std");

pub const protocol_version: u32 = 1;

pub const max_entries = 64;

pub const turn_wait_ms: u32 = 120_000;

pub const default_capacity: u8 = 16;

pub const max_owners = 1 + 256;

pub const Token = [32]u8;

pub const OwnerId = enum(u32) {
    main = 0,
    _,
};

pub const AgentId = enum(u32) {
    _,
};

pub const RequestId = enum(u64) {
    _,
};

pub const Stage = enum {
    authorizing,
    awaiting_turn,
    queued,
    calling,
    replying,
    answering,
    abandoned_auth,
    abandoned_call,
};

pub const Decision = enum { allow, deny, needs_turn };
pub const Delivery = enum { delivered, lost };

pub const Outcome = enum { ok, tool_error, failed, busy };

pub const ReplyOutcome = enum { ok, tool_error, failed, denied, busy, ended, no_turn };

pub const Refusal = enum { closed, unauthorized, unsupported_version, busy };

pub const Drop = enum {
    stale,
    result_dropped,
    reply_lost,
};

pub const Owner = struct {
    id: OwnerId,
    token: Token,
    agent: AgentId,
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
    turning: [max_owners]?AgentId = @splat(null),

    pub fn init(capacity: u8, entry_limit: u8) State {
        std.debug.assert(capacity >= 1 and capacity <= entry_limit and entry_limit <= max_entries);
        return .{ .capacity = capacity, .entry_limit = entry_limit };
    }
};

pub const Event = union(enum) {
    started: struct { token: Token, agent: AgentId },
    stopped,
    owner_added: struct { owner: OwnerId, token: Token, agent: AgentId },
    owner_removed: OwnerId,
    turn_started: AgentId,
    turn_ended: AgentId,
    request: struct { token: Token, version: u32 },
    authorized: struct { id: RequestId, decision: Decision },
    call_finished: struct { id: RequestId, outcome: Outcome },
    reply_done: struct { id: RequestId, delivery: Delivery },
    client_gone: RequestId,
    queue_timeout: RequestId,
    turn_wait_timeout: RequestId,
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
        .started => |started| onStarted(state, started.token, started.agent),
        .stopped => onStopped(state),
        .owner_added => |added| onOwnerAdded(state, added.owner, added.token, added.agent),
        .owner_removed => |owner| onOwnerRemoved(state, owner),
        .turn_started => |agent| onTurnStarted(state, agent),
        .turn_ended => |agent| onTurnEnded(state, agent),
        .request => |request| onRequest(state, request.token, request.version),
        .authorized => |answer| onAuthorized(state, answer.id, answer.decision),
        .call_finished => |finished| onCallFinished(state, finished.id, finished.outcome),
        .reply_done => |done| onReplyDone(state, done.id, done.delivery),
        .client_gone => |id| onClientGone(state, id),
        .queue_timeout => |id| onQueueTimeout(state, id),
        .turn_wait_timeout => |id| onTurnWaitTimeout(state, id),
    };
}

fn logged(id: RequestId, drop: Drop) Output {
    var out: Output = .{};
    out.push(.{ .log = .{ .id = id, .drop = drop } });
    return out;
}

fn onStarted(state: *State, token: Token, agent: AgentId) Output {
    if (state.open) return .{};
    state.open = true;
    state.owners = @splat(null);
    state.owners[0] = .{ .id = .main, .token = token, .agent = agent };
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

fn onOwnerAdded(state: *State, owner: OwnerId, token: Token, agent: AgentId) Output {
    if (!state.open or ownerSlot(state, owner) != null or ownerOf(state, token) != null) return .{};
    for (&state.owners) |*slot| {
        if (slot.* == null) {
            slot.* = .{ .id = owner, .token = token, .agent = agent };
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

fn onTurnStarted(state: *State, agent: AgentId) Output {
    var out: Output = .{};
    if (!agentTurning(state, agent)) {
        for (&state.turning) |*slot| {
            if (slot.* == null) {
                slot.* = agent;
                break;
            }
        }
    }
    for (&state.slots) |*slot| {
        const entry = &(slot.* orelse continue);
        if (entry.stage != .awaiting_turn or agentOf(state, entry.owner) != agent) continue;
        entry.stage = .authorizing;
        out.push(.{ .authorize = .{ .id = entry.id, .owner = entry.owner } });
    }
    return out;
}

fn onTurnEnded(state: *State, agent: AgentId) Output {
    for (&state.turning) |*slot| {
        if (slot.*) |turning| if (turning == agent) {
            slot.* = null;
        };
    }
    return .{};
}

fn agentTurning(state: *const State, agent: AgentId) bool {
    for (state.turning) |slot| {
        if (slot) |turning| if (turning == agent) return true;
    }
    return false;
}

fn agentOf(state: *const State, owner: OwnerId) ?AgentId {
    const index = ownerSlot(state, owner) orelse return null;
    return state.owners[index].?.agent;
}

pub fn turnWaitOver(waited_ms: i64, limit_ms: u32) bool {
    return waited_ms >= @as(i64, limit_ms);
}

fn refusal(state: *const State, owner: ?OwnerId, version: u32) ?Refusal {
    if (!state.open) return .closed;
    if (owner == null) return .unauthorized;
    if (version != protocol_version) return .unsupported_version;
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
    const entry = &state.slots[index].?;
    switch (entry.stage) {
        .authorizing => switch (decision) {
            .allow => {
                entry.stage = .queued;
                promote(state, &out);
            },
            .deny => {
                entry.stage = .answering;
                out.push(.{ .reply = .{ .id = id, .outcome = .denied } });
            },
            .needs_turn => {
                const agent = agentOf(state, entry.owner);
                if (agent != null and agentTurning(state, agent.?)) {
                    out.push(.{ .authorize = .{ .id = id, .owner = entry.owner } });
                } else {
                    entry.stage = .awaiting_turn;
                }
            },
        },
        .abandoned_auth => state.slots[index] = null,
        .awaiting_turn, .queued, .calling, .replying, .answering, .abandoned_call => return logged(id, .stale),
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
        .authorizing, .awaiting_turn, .queued, .replying, .answering, .abandoned_auth => return logged(id, .stale),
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
        .queued, .awaiting_turn => state.slots[index] = null,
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

fn onTurnWaitTimeout(state: *State, id: RequestId) Output {
    const index = slotOf(state, id) orelse return logged(id, .stale);
    if (state.slots[index].?.stage != .awaiting_turn) return logged(id, .stale);
    var out: Output = .{};
    state.slots[index].?.stage = .answering;
    out.push(.{ .reply = .{ .id = id, .outcome = .no_turn } });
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
        .queued, .awaiting_turn => {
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
    turning_buffer: [max_owners]AgentId = undefined,
    turning_len: usize = 0,
    entries_buffer: [max_entries]Entry = undefined,
    entries_len: usize = 0,

    pub fn owners(self: *const Abstract) []const Owner {
        return self.owners_buffer[0..self.owners_len];
    }

    pub fn turning(self: *const Abstract) []const AgentId {
        return self.turning_buffer[0..self.turning_len];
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
    for (state.turning) |slot| {
        const agent = slot orelse continue;
        result.turning_buffer[result.turning_len] = agent;
        result.turning_len += 1;
    }
    for (state.slots) |slot| {
        const entry = slot orelse continue;
        result.entries_buffer[result.entries_len] = entry;
        result.entries_len += 1;
    }
    std.mem.sort(Owner, result.owners_buffer[0..result.owners_len], {}, ownerBefore);
    std.mem.sort(AgentId, result.turning_buffer[0..result.turning_len], {}, agentBefore);
    std.mem.sort(Entry, result.entries_buffer[0..result.entries_len], {}, entryBefore);
    return result;
}

fn ownerBefore(_: void, a: Owner, b: Owner) bool {
    return @backingInt(a.id) < @backingInt(b.id);
}

fn agentBefore(_: void, a: AgentId, b: AgentId) bool {
    return @backingInt(a) < @backingInt(b);
}

fn entryBefore(_: void, a: Entry, b: Entry) bool {
    return @backingInt(a.id) < @backingInt(b.id);
}

const testing = std.testing;
