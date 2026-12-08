const std = @import("std");

pub const Seq = u32;
pub const BlockId = u64;
pub const Token = u32;

pub const max_live = 256;

pub const Config = struct {
    window: u32,
    read_step: u32,
    slice: u32,
    saved: bool,
};

pub const Dir = enum { older, newer };

pub const Range = struct { from: Seq, to: Seq };

pub const CtrlO = struct {
    open: bool = false,
    lo: Seq = 0,
    hi: Seq = 0,
    at_start: bool = false,
    pending: Token = 0,
    pending_dir: Dir = .older,
};

pub const LiveSet = struct {
    ids: [max_live]BlockId = undefined,
    len: u16 = 0,

    pub fn contains(self: *const LiveSet, id: BlockId) bool {
        return self.indexOf(id) != null;
    }

    pub fn items(self: *const LiveSet) []const BlockId {
        return self.ids[0..self.len];
    }

    fn indexOf(self: *const LiveSet, id: BlockId) ?usize {
        for (self.ids[0..self.len], 0..) |live_id, index| {
            if (live_id == id) return index;
        }
        return null;
    }

    fn with(self: LiveSet, id: BlockId) LiveSet {
        var next = self;
        next.ids[next.len] = id;
        next.len += 1;
        return next;
    }

    fn without(self: LiveSet, id: BlockId) LiveSet {
        var next = self;
        const index = self.indexOf(id) orelse return next;
        next.ids[index] = next.ids[next.len - 1];
        next.len -= 1;
        return next;
    }
};

pub const State = struct {
    config: Config,
    cycle: u32 = 0,
    cycle_first: Seq = 0,
    held_first: Seq = 0,
    next_seq: Seq = 0,
    saved_through: Seq = 0,
    live: LiveSet = .{},
    turn_open: bool = false,
    painted_through: Seq = 0,
    reprinting: bool = false,
    ctrlo: CtrlO = .{},
    next_token: Token = 1,

    pub fn init(config: Config) State {
        return .{ .config = config };
    }

    pub fn heldFirst(self: *const State) Seq {
        return self.held_first;
    }

    pub fn held(self: *const State) Range {
        return .{ .from = self.heldFirst(), .to = self.next_seq };
    }
};

pub const Event = union(enum) {
    turn_started,
    turn_ended,
    block_opened: BlockId,
    block_changed: BlockId,
    block_finished: BlockId,
    saved_through: Seq,
    compacted,
    resized,
    reprint_tick,
    session_cleared,
    ctrlo_opened,
    ctrlo_scrolled: Dir,
    ctrlo_closed,
    log_read_done: struct { token: Token, count: u32 },
    log_read_failed: Token,
    resumed: struct { cycle: u32, cycle_first: Seq, next_seq: Seq },
};

pub const Effect = union(enum) {
    paint_final: Seq,
    repaint_block: BlockId,
    reprint_begin,
    reprint_slice: Range,
    repaint_live,
    drop: Range,
    ctrlo_show: Range,
    read_log: struct { token: Token, dir: Dir, from: Seq, count: u32 },
};

pub const Rejection = enum {
    turn_already_open,
    no_turn_open,
    turn_has_live_blocks,
    block_already_live,
    live_set_full,
    block_not_live,
    save_not_ahead,
    unsaved_session,
    not_reprinting,
    session_active,
    ctrlo_already_open,
    ctrlo_closed,
    read_pending,
    at_edge,
    stale_reply,
};

pub const Output = struct {
    state: State,
    effect: ?Effect = null,
    rejected: ?Rejection = null,
};

fn reject(state: State, why: Rejection) Output {
    return .{ .state = state, .rejected = why };
}

fn show(state: State, lo: Seq, hi: Seq) Output {
    var out = state;
    out.ctrlo.lo = lo;
    out.ctrlo.hi = hi;
    out.ctrlo.at_start = lo == 0;
    return .{ .state = out, .effect = .{ .ctrlo_show = .{ .from = lo, .to = hi } } };
}

fn issueRead(state: State, dir: Dir, from: Seq) Output {
    var out = state;
    const token = out.next_token;
    out.ctrlo.pending = token;
    out.ctrlo.pending_dir = dir;
    out.next_token = if (token == std.math.maxInt(Token)) 1 else token + 1;
    return .{ .state = out, .effect = .{ .read_log = .{
        .token = token,
        .dir = dir,
        .from = from,
        .count = out.config.read_step,
    } } };
}

pub fn step(state: State, event: Event) Output {
    return switch (event) {
        .turn_started => {
            if (state.turn_open) return reject(state, .turn_already_open);
            var next = state;
            next.turn_open = true;
            return .{ .state = next };
        },
        .turn_ended => {
            if (!state.turn_open) return reject(state, .no_turn_open);
            if (state.live.len != 0) return reject(state, .turn_has_live_blocks);
            var next = state;
            next.turn_open = false;
            return .{ .state = next };
        },
        .block_opened => |id| {
            if (!state.turn_open) return reject(state, .no_turn_open);
            if (state.live.contains(id)) return reject(state, .block_already_live);
            if (state.live.len == max_live) return reject(state, .live_set_full);
            var next = state;
            next.live = state.live.with(id);
            return .{ .state = next };
        },
        .block_changed => |id| {
            if (!state.live.contains(id)) return reject(state, .block_not_live);
            return .{ .state = state, .effect = .{ .repaint_block = id } };
        },
        .block_finished => |id| {
            var next = state;
            next.live = state.live.without(id);
            const seq = state.next_seq;
            next.next_seq = seq + 1;
            if (state.reprinting) return .{ .state = next };
            next.painted_through = seq + 1;
            return .{ .state = next, .effect = .{ .paint_final = seq } };
        },
        .saved_through => |through| {
            if (!state.config.saved) return reject(state, .unsaved_session);
            const clamped = @min(through, state.next_seq);
            if (clamped <= state.saved_through) return reject(state, .save_not_ahead);
            var next = state;
            next.saved_through = clamped;
            return .{ .state = next };
        },
        .compacted => {
            var next = state;
            next.cycle = state.cycle + 1;
            next.cycle_first = state.next_seq;
            return .{ .state = next };
        },
        .session_cleared => {
            const from = state.held_first;
            const to = state.next_seq;
            return .{
                .state = State.init(state.config),
                .effect = if (from < to) .{ .drop = .{ .from = from, .to = to } } else null,
            };
        },
        .resized => {
            var next = state;
            next.reprinting = true;
            next.painted_through = state.heldFirst();
            return .{ .state = next, .effect = .reprint_begin };
        },
        .reprint_tick => {
            if (!state.reprinting) return reject(state, .not_reprinting);
            var next = state;
            if (state.painted_through >= state.next_seq) {
                next.reprinting = false;
                return .{ .state = next, .effect = .repaint_live };
            }
            const to = @min(state.painted_through + state.config.slice, state.next_seq);
            next.painted_through = to;
            return .{ .state = next, .effect = .{ .reprint_slice = .{ .from = state.painted_through, .to = to } } };
        },
        .ctrlo_opened => {
            if (state.ctrlo.open) return reject(state, .ctrlo_already_open);
            var next = state;
            next.ctrlo.open = true;
            next.ctrlo.pending = 0;
            const lo = @max(state.heldFirst(), state.next_seq -| state.config.window);
            return show(next, lo, state.next_seq);
        },
        .ctrlo_scrolled => |dir| scrolled(state, dir),
        .ctrlo_closed => {
            if (!state.ctrlo.open) return reject(state, .ctrlo_closed);
            var next = state;
            next.ctrlo.open = false;
            next.ctrlo.pending = 0;
            return .{ .state = next };
        },
        .log_read_done => |reply| readDone(state, reply.token, reply.count),
        .log_read_failed => |token| {
            if (!state.ctrlo.open or state.ctrlo.pending == 0 or state.ctrlo.pending != token) return reject(state, .stale_reply);
            var next = state;
            next.ctrlo.pending = 0;
            return .{ .state = next };
        },
        .resumed => |from| {
            if (!state.config.saved) return reject(state, .unsaved_session);
            if (state.next_seq > state.held_first) return reject(state, .session_active);
            var next = State.init(state.config);
            next.cycle = from.cycle;
            next.cycle_first = from.cycle_first;
            next.held_first = from.cycle_first;
            next.next_seq = from.next_seq;
            next.saved_through = from.next_seq;
            next.reprinting = true;
            next.painted_through = from.cycle_first;
            return .{ .state = next, .effect = .reprint_begin };
        },
    };
}

fn scrolled(state: State, dir: Dir) Output {
    const co = state.ctrlo;
    if (!co.open) return reject(state, .ctrlo_closed);
    if (co.pending != 0) return reject(state, .read_pending);
    const window = state.config.window;
    const held_first = state.heldFirst();
    switch (dir) {
        .older => {
            if (co.lo == 0) return reject(state, .at_edge);
            if (co.lo > held_first) return show(state, co.lo - 1, @min(co.hi, co.lo - 1 + window));
            if (state.config.saved) return issueRead(state, .older, co.lo);
            var next = state;
            next.ctrlo.at_start = true;
            return .{ .state = next };
        },
        .newer => {
            if (co.hi >= state.next_seq) return reject(state, .at_edge);
            if (co.hi >= held_first) return show(state, @max(co.lo, (co.hi + 1) -| window), co.hi + 1);
            if (!state.config.saved) return show(state, held_first, @min(held_first + 1, state.next_seq));
            return issueRead(state, .newer, co.hi);
        },
    }
}

fn readDone(state: State, token: Token, count: u32) Output {
    const co = state.ctrlo;
    if (!co.open or co.pending == 0 or co.pending != token) return reject(state, .stale_reply);
    const available = switch (co.pending_dir) {
        .older => co.lo,
        .newer => state.next_seq - co.hi,
    };
    const n = @min(@min(count, state.config.read_step), available);
    var next = state;
    next.ctrlo.pending = 0;
    switch (co.pending_dir) {
        .older => {
            const lo = co.lo - n;
            var out = show(next, lo, @min(co.hi, lo + state.config.window));
            out.state.ctrlo.at_start = lo == 0 or n == 0;
            return out;
        },
        .newer => {
            const hi = co.hi + n;
            return show(next, @max(co.lo, hi -| state.config.window), hi);
        },
    }
}

pub const Abstract = struct {
    cycle: u32,
    cycleFirst: Seq,
    heldFirst: Seq,
    nextSeq: Seq,
    savedThrough: Seq,
    liveCount: u16,
    turnOpen: bool,
    paintedThrough: Seq,
    reprinting: bool,
    coOpen: bool,
    coLo: Seq,
    coHi: Seq,
    coAtStart: bool,
    pending: Token,
    pendingDir: Dir,
    nextToken: Token,
};

pub fn abstract(state: *const State) Abstract {
    return .{
        .cycle = state.cycle,
        .cycleFirst = state.cycle_first,
        .heldFirst = state.held_first,
        .nextSeq = state.next_seq,
        .savedThrough = state.saved_through,
        .liveCount = state.live.len,
        .turnOpen = state.turn_open,
        .paintedThrough = state.painted_through,
        .reprinting = state.reprinting,
        .coOpen = state.ctrlo.open,
        .coLo = state.ctrlo.lo,
        .coHi = state.ctrlo.hi,
        .coAtStart = state.ctrlo.at_start,
        .pending = state.ctrlo.pending,
        .pendingDir = state.ctrlo.pending_dir,
        .nextToken = state.next_token,
    };
}

const testing = std.testing;
