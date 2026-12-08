const std = @import("std");
const trace = @import("../io/trace.zig");
const wire = @import("../protocol/wire.zig");

pub const Id = wire.RequestId;

pub const Kind = enum { normal, initialize, listen };

pub const Status = enum { unused, inflight, done };

pub const Outcome = enum {
    none,
    result,
    peer_error,
    cancelled,
    timed_out,
    lost,
    malformed,
    ended,

    pub fn modelName(outcome: Outcome) []const u8 {
        return switch (outcome) {
            .peer_error => "error",
            else => @tagName(outcome),
        };
    }
};

pub const PeerResponse = enum {
    result,
    peer_error,

    pub fn modelName(response: PeerResponse) []const u8 {
        return switch (response) {
            .result => "result",
            .peer_error => "error",
        };
    }
};

pub const Timeouts = struct {
    idle_ms: u32 = 60_000,
    hard_ms: u32 = 600_000,
    reset_idle_on_progress: bool = true,
    start_ms: u32 = 30_000,
    refresh_ms: u32 = 30_000,
    refused_ms: u32 = 30_000,
};

pub fn reconnectDelay(attempt: u32) u32 {
    return @min(@as(u32, 30_000), @as(u32, 1000) << @intCast(@min(attempt, 5)));
}

pub const TimerKind = enum { idle, hard, refused };

pub const Timer = struct {
    id: Id,
    kind: TimerKind,
    generation: u32,
};

pub const Event = union(enum) {
    send: Kind,
    response_received: struct { id: Id, response: PeerResponse },
    cancel_requested: Id,
    timer_fired: Timer,
    transport_lost: Id,
    progress_received: struct { token: Id, value: f64 },
    server_cancel_received: Id,
    idle_paused: Id,
    idle_resumed: Id,
    refused_line: ?Id,
};

pub const Effect = union(enum) {
    write_request: struct { id: Id, kind: Kind },
    send_cancel: Id,
    deliver: struct { id: Id, outcome: Outcome },
    arm_timer: struct { timer: Timer, after_ms: u32 },
    disarm_timers: Id,
    disarm_refused: u32,
};

pub const Projection = struct {
    outcome: Outcome,
    delivered: u8,
    cancel_sent: bool,
    progress: u32,
};

pub const Transition = struct {
    event: []const u8,
    id: Id,
    from: Status,
    to: Status,
    kind: ?Kind = null,
    response: ?PeerResponse = null,
    state: ?Projection = null,
};

pub const max_effects = 4;

pub const Output = struct {
    effect_buffer: [max_effects]Effect = undefined,
    effect_count: usize = 0,
    transition: ?Transition = null,

    pub fn effects(output: *const Output) []const Effect {
        return output.effect_buffer[0..output.effect_count];
    }

    fn push(output: *Output, effect: Effect) void {
        std.debug.assert(output.effect_count < max_effects);
        output.effect_buffer[output.effect_count] = effect;
        output.effect_count += 1;
    }
};

pub const Slot = struct {
    used: bool = false,
    id: Id = 0,
    kind: Kind = .normal,
    progress_count: u32 = 0,
    last_progress: f64 = 0,
    idle_generation: u32 = 0,
    idle_paused: bool = false,
    refused_epoch: u32 = 0,
};

pub const StepError = error{
    TooManyInFlight,
    InitializeNotCancellable,
    IdsExhausted,
};

pub const Table = struct {
    slots: []Slot,
    timeouts: Timeouts,
    next_id: Id = 1,
    refused_epoch: u32 = 0,

    pub fn init(slots: []Slot, timeouts: Timeouts) Table {
        @memset(slots, .{});
        return .{ .slots = slots, .timeouts = timeouts };
    }

    pub fn status(table: *const Table, id: Id) Status {
        if (id == 0 or id >= table.next_id) return .unused;
        return if (table.indexOf(id) != null) .inflight else .done;
    }

    pub fn progressCount(table: *const Table, id: Id) u32 {
        const index = table.indexOf(id) orelse return 0;
        return table.slots[index].progress_count;
    }

    pub fn inFlightCount(table: *const Table) usize {
        var count: usize = 0;
        for (table.slots) |slot| count += @intFromBool(slot.used);
        return count;
    }

    pub fn normalInFlightCount(table: *const Table) usize {
        var count: usize = 0;
        for (table.slots) |slot| count += @intFromBool(slot.used and slot.kind == .normal);
        return count;
    }

    pub fn step(table: *Table, event: Event, out: *Output) StepError!void {
        out.* = .{};
        switch (event) {
            .send => |kind| try table.send(kind, out),
            .response_received => |r| table.respond(r.id, r.response, out),
            .cancel_requested => |id| try table.cancel(id, out),
            .timer_fired => |timer| table.timerFired(timer, out),
            .transport_lost => |id| table.lose(id, out),
            .progress_received => |p| table.progressReceived(p.token, p.value, out),
            .server_cancel_received => |id| table.serverCancel(id, out),
            .idle_paused => |id| table.pauseIdle(id, true, out),
            .idle_resumed => |id| table.pauseIdle(id, false, out),
            .refused_line => |scope| table.refusedLine(scope, out),
        }
    }

    fn indexOf(table: *const Table, id: Id) ?usize {
        for (table.slots, 0..) |slot, index| {
            if (slot.used and slot.id == id) return index;
        }
        return null;
    }

    fn send(table: *Table, kind: Kind, out: *Output) StepError!void {
        const index = for (table.slots, 0..) |slot, i| {
            if (!slot.used) break i;
        } else return error.TooManyInFlight;
        const id = table.next_id;
        if (id > wire.max_request_id) return error.IdsExhausted;
        table.next_id = id + 1;
        table.slots[index] = .{ .used = true, .id = id, .kind = kind, .idle_generation = 1 };
        out.push(.{ .write_request = .{ .id = id, .kind = kind } });
        if (kind != .listen) {
            out.push(.{ .arm_timer = .{ .timer = .{ .id = id, .kind = .idle, .generation = 1 }, .after_ms = table.timeouts.idle_ms } });
            out.push(.{ .arm_timer = .{ .timer = .{ .id = id, .kind = .hard, .generation = 0 }, .after_ms = table.timeouts.hard_ms } });
        }
        out.transition = .{
            .event = "send",
            .id = id,
            .from = .unused,
            .to = .inflight,
            .kind = kind,
            .state = projection(table.slots[index]),
        };
    }

    fn finish(table: *Table, index: usize, event: []const u8, outcome: Outcome, signal_cancel: bool, out: *Output) void {
        const slot = table.slots[index];
        table.slots[index] = .{};
        if (signal_cancel) out.push(.{ .send_cancel = slot.id });
        out.push(.{ .disarm_timers = slot.id });
        table.releaseRefusal(slot.refused_epoch, out);
        out.push(.{ .deliver = .{ .id = slot.id, .outcome = outcome } });
        out.transition = .{
            .event = event,
            .id = slot.id,
            .from = .inflight,
            .to = .done,
            .kind = slot.kind,
            .state = .{ .outcome = outcome, .delivered = 1, .cancel_sent = signal_cancel, .progress = slot.progress_count },
        };
    }

    fn holdsRefusal(table: *const Table, epoch: u32) bool {
        for (table.slots) |slot| if (slot.used and slot.refused_epoch == epoch) return true;
        return false;
    }

    fn releaseRefusal(table: *const Table, epoch: u32, out: *Output) void {
        if (epoch != 0 and !table.holdsRefusal(epoch)) out.push(.{ .disarm_refused = epoch });
    }

    fn ignore(table: *const Table, event: []const u8, id: Id, out: *Output) void {
        const current = table.status(id);
        out.transition = .{
            .event = event,
            .id = id,
            .from = current,
            .to = current,
            .state = if (table.indexOf(id)) |index| projection(table.slots[index]) else null,
        };
    }

    fn respond(table: *Table, id: Id, response: PeerResponse, out: *Output) void {
        if (table.indexOf(id)) |index| {
            table.finish(index, "response_received", switch (response) {
                .result => .result,
                .peer_error => .peer_error,
            }, false, out);
        } else {
            table.ignore("response_received", id, out);
        }
        out.transition.?.response = response;
    }

    fn cancel(table: *Table, id: Id, out: *Output) StepError!void {
        const index = table.indexOf(id) orelse return table.ignore("cancel_requested", id, out);
        if (table.slots[index].kind == .initialize) return error.InitializeNotCancellable;
        table.finish(index, "cancel_requested", .cancelled, true, out);
    }

    fn serverCancel(table: *Table, id: Id, out: *Output) void {
        const index = table.indexOf(id) orelse return table.ignore("server_cancel_received", id, out);
        if (table.slots[index].kind != .listen) return table.ignore("server_cancel_received", id, out);
        table.finish(index, "server_cancel_received", .ended, false, out);
    }

    fn timerFired(table: *Table, timer: Timer, out: *Output) void {
        if (timer.kind == .refused) return table.graceFired(timer.generation, out);
        const index = table.indexOf(timer.id) orelse return table.ignore("timer_fired", timer.id, out);
        const slot = table.slots[index];
        if (slot.kind == .listen or (timer.kind == .idle and timer.generation != slot.idle_generation)) {
            return table.ignore("timer_fired", timer.id, out);
        }
        table.finish(index, "timer_fired", .timed_out, slot.kind != .initialize, out);
    }

    fn refusedLine(table: *Table, scope: ?Id, out: *Output) void {
        const shown = if (scope) |id| table.status(id) else Status.unused;
        out.transition = .{ .event = "refused_line", .id = scope orelse 0, .from = shown, .to = shown };
        const epoch = table.refused_epoch +| 1;
        var fresh = false;
        for (table.slots) |*slot| {
            if (!slot.used or slot.kind != .normal or slot.refused_epoch != 0) continue;
            if (scope) |id| if (slot.id != id) continue;
            slot.refused_epoch = epoch;
            fresh = true;
        }
        if (!fresh) return;
        table.refused_epoch = epoch;
        out.push(.{ .arm_timer = .{
            .timer = .{ .id = 0, .kind = .refused, .generation = epoch },
            .after_ms = table.timeouts.refused_ms,
        } });
    }

    fn graceFired(table: *Table, epoch: u32, out: *Output) void {
        const index = for (table.slots, 0..) |slot, i| {
            if (slot.used and slot.refused_epoch == epoch) break i;
        } else return;
        table.finish(index, "grace_expired", .malformed, true, out);
        for (table.slots) |slot| {
            if (!slot.used or slot.refused_epoch != epoch) continue;
            out.push(.{ .arm_timer = .{ .timer = .{ .id = 0, .kind = .refused, .generation = epoch }, .after_ms = 0 } });
            break;
        }
    }

    fn pauseIdle(table: *Table, id: Id, pause: bool, out: *Output) void {
        const index = table.indexOf(id) orelse return;
        const slot = &table.slots[index];
        if (slot.kind == .listen or slot.idle_paused == pause) return;
        slot.idle_paused = pause;
        slot.idle_generation +%= 1;
        if (!pause) out.push(.{ .arm_timer = .{
            .timer = .{ .id = slot.id, .kind = .idle, .generation = slot.idle_generation },
            .after_ms = table.timeouts.idle_ms,
        } });
    }

    fn lose(table: *Table, id: Id, out: *Output) void {
        const index = table.indexOf(id) orelse return table.ignore("transport_lost", id, out);
        table.finish(index, "transport_lost", .lost, false, out);
    }

    fn progressReceived(table: *Table, token: Id, value: f64, out: *Output) void {
        const index = table.indexOf(token) orelse return table.ignore("progress_received", token, out);
        const slot = &table.slots[index];
        if (slot.progress_count > 0 and !(value > slot.last_progress)) {
            return table.ignore("progress_received", token, out);
        }
        slot.progress_count +|= 1;
        slot.last_progress = value;
        const held = slot.refused_epoch;
        slot.refused_epoch = 0;
        table.releaseRefusal(held, out);
        if (table.timeouts.reset_idle_on_progress and slot.kind != .listen and !slot.idle_paused) {
            slot.idle_generation +%= 1;
            out.push(.{ .arm_timer = .{
                .timer = .{ .id = slot.id, .kind = .idle, .generation = slot.idle_generation },
                .after_ms = table.timeouts.idle_ms,
            } });
        }
        out.transition = .{
            .event = "progress_received",
            .id = slot.id,
            .from = .inflight,
            .to = .inflight,
            .state = projection(slot.*),
        };
    }
};

fn projection(slot: Slot) Projection {
    return .{ .outcome = .none, .delivered = 0, .cancel_sent = false, .progress = slot.progress_count };
}

pub fn writeTrace(writer: *trace.Writer, instance: []const u8, out: *const Output) std.Io.Writer.Error!void {
    const t = out.transition orelse return;
    var fields: [7]trace.Field = undefined;
    var count: usize = 0;
    fields[count] = .{ .name = "id", .value = .{ .int = @intCast(t.id) } };
    count += 1;
    if (t.kind) |kind| {
        fields[count] = .{ .name = "kind", .value = .{ .string = @tagName(kind) } };
        count += 1;
    }
    if (t.response) |response| {
        fields[count] = .{ .name = "response", .value = .{ .string = response.modelName() } };
        count += 1;
    }
    if (t.state) |state| {
        fields[count] = .{ .name = "outcome", .value = .{ .string = state.outcome.modelName() } };
        fields[count + 1] = .{ .name = "delivered", .value = .{ .int = state.delivered } };
        fields[count + 2] = .{ .name = "cancel_sent", .value = .{ .boolean = state.cancel_sent } };
        fields[count + 3] = .{ .name = "progress", .value = .{ .int = state.progress } };
        count += 4;
    }
    var effect_names: [max_effects][]const u8 = undefined;
    for (out.effects(), 0..) |effect, index| effect_names[index] = @tagName(effect);
    try writer.write(.{
        .machine = "request",
        .instance = instance,
        .event = t.event,
        .from = @tagName(t.from),
        .to = @tagName(t.to),
        .effects = effect_names[0..out.effect_count],
        .data = fields[0..count],
    });
}

const testing = std.testing;

fn deliveredOutcome(out: *const Output) ?Outcome {
    for (out.effects()) |effect| switch (effect) {
        .deliver => |d| return d.outcome,
        else => {},
    };
    return null;
}

const Observed = struct {
    const max_ids = 8;
    delivered: [max_ids]u8 = @splat(0),
    cancelled_signal: [max_ids]bool = @splat(false),
    initialize: [max_ids]bool = @splat(false),
    listen: [max_ids]bool = @splat(false),
    highest_sent: Id = 0,

    fn at(id: Id) usize {
        return @intCast(id);
    }

    fn check(observed: *Observed, table: *const Table, event: Event, before: Status, out: *const Output) !void {
        const grace = event == .timer_fired and event.timer_fired.kind == .refused;
        for (out.effects()) |effect| switch (effect) {
            .write_request => |w| {
                try testing.expect(w.id > observed.highest_sent);
                observed.highest_sent = w.id;
                observed.initialize[at(w.id)] = w.kind == .initialize;
                observed.listen[at(w.id)] = w.kind == .listen;
            },
            .deliver => |d| {
                observed.delivered[at(d.id)] += 1;
                try testing.expect(observed.delivered[at(d.id)] <= 1);
                const allowed: Outcome = switch (event) {
                    .response_received => |r| switch (r.response) {
                        .result => .result,
                        .peer_error => .peer_error,
                    },
                    .cancel_requested => .cancelled,
                    .timer_fired => |t| if (t.kind == .refused) .malformed else .timed_out,
                    .transport_lost => .lost,
                    .server_cancel_received => |id| if (observed.listen[at(id)]) .ended else .none,
                    .send, .progress_received, .idle_paused, .idle_resumed, .refused_line => .none,
                };
                try testing.expectEqual(allowed, d.outcome);
                if (observed.listen[at(d.id)]) try testing.expect(d.outcome != .timed_out);
            },
            .send_cancel => |id| {
                try testing.expect(before == .inflight or grace);
                try testing.expect(!observed.initialize[at(id)]);
                const outcome = deliveredOutcome(out).?;
                try testing.expect(outcome == .cancelled or outcome == .timed_out or outcome == .malformed);
                observed.cancelled_signal[at(id)] = true;
            },
            .arm_timer => |a| try testing.expect(!observed.listen[at(a.timer.id)]),
            .disarm_timers => {},
            .disarm_refused => |epoch| try testing.expect(!table.holdsRefusal(epoch)),
        };
        if (event == .refused_line) if (event.refused_line) |scope| for (out.effects()) |effect| switch (effect) {
            .arm_timer => |a| if (a.timer.kind == .refused) for (table.slots) |slot| {
                if (slot.used and slot.refused_epoch == a.timer.generation) try testing.expectEqual(scope, slot.id);
            },
            else => {},
        };
        if (before == .inflight) {
            const expected: ?Outcome = switch (event) {
                .response_received => |r| switch (r.response) {
                    .result => .result,
                    .peer_error => .peer_error,
                },
                .transport_lost => .lost,
                .cancel_requested => |id| if (observed.initialize[at(id)]) null else .cancelled,
                .timer_fired => |timer| if (timer.kind == .hard and !observed.listen[at(timer.id)]) .timed_out else null,
                .server_cancel_received => |id| if (observed.listen[at(id)]) .ended else null,
                else => null,
            };
            if (expected) |outcome| try testing.expectEqual(outcome, deliveredOutcome(out).?);
        }
        if (out.transition) |t| {
            if (!grace) try testing.expectEqual(before, t.from);
            try testing.expectEqual(table.status(t.id), t.to);
            if (t.id < max_ids) try testing.expectEqual(t.to == .done, observed.delivered[at(t.id)] == 1);
        }
    }
};

fn eventId(event: Event) ?Id {
    return switch (event) {
        .send => null,
        .refused_line => |scope| scope,
        .response_received => |r| r.id,
        .cancel_requested, .transport_lost, .server_cancel_received, .idle_paused, .idle_resumed => |id| id,
        .timer_fired => |t| t.id,
        .progress_received => |p| p.token,
    };
}

const alphabet = [_]Event{
    .{ .idle_paused = 1 },
    .{ .idle_resumed = 1 },
    .{ .send = .normal },
    .{ .send = .initialize },
    .{ .send = .listen },
    .{ .response_received = .{ .id = 1, .response = .result } },
    .{ .response_received = .{ .id = 2, .response = .peer_error } },
    .{ .cancel_requested = 1 },
    .{ .cancel_requested = 2 },
    .{ .timer_fired = .{ .id = 1, .kind = .hard, .generation = 0 } },
    .{ .timer_fired = .{ .id = 2, .kind = .idle, .generation = 1 } },
    .{ .timer_fired = .{ .id = 2, .kind = .idle, .generation = 2 } },
    .{ .transport_lost = 1 },
    .{ .progress_received = .{ .token = 1, .value = 1 } },
    .{ .progress_received = .{ .token = 2, .value = 2 } },
    .{ .server_cancel_received = 1 },
    .{ .server_cancel_received = 2 },
    .{ .refused_line = null },
    .{ .refused_line = 1 },
    .{ .refused_line = 2 },
    .{ .timer_fired = .{ .id = 0, .kind = .refused, .generation = 1 } },
};

fn explore(slots: [2]Slot, next_id: Id, refused_epoch: u32, observed: Observed, depth: usize, steps: *usize) !void {
    if (depth == 0) return;
    for (alphabet) |event| {
        var child_slots = slots;
        var table: Table = .{ .slots = &child_slots, .timeouts = .{}, .next_id = next_id, .refused_epoch = refused_epoch };
        var child = observed;
        const before = if (eventId(event)) |id| table.status(id) else Status.unused;
        var out: Output = .{};
        table.step(event, &out) catch |err| switch (err) {
            error.TooManyInFlight, error.InitializeNotCancellable => {
                for (slots, child_slots) |a, b| try testing.expect(std.meta.eql(a, b));
                continue;
            },
            error.IdsExhausted => return err,
        };
        steps.* += 1;
        try child.check(&table, event, before, &out);
        try explore(child_slots, table.next_id, table.refused_epoch, child, depth - 1, steps);
    }
}

const RefusedTimers = struct {
    items: [128]Timer = undefined,
    count: usize = 0,

    fn apply(timers: *RefusedTimers, out: *const Output) !void {
        for (out.effects()) |effect| switch (effect) {
            .arm_timer => |arm| if (arm.timer.kind == .refused) {
                try testing.expect(timers.count < timers.items.len);
                timers.items[timers.count] = arm.timer;
                timers.count += 1;
            },
            .disarm_refused => |epoch| {
                var i: usize = 0;
                while (i < timers.count) {
                    if (timers.items[i].generation == epoch) {
                        timers.count -= 1;
                        timers.items[i] = timers.items[timers.count];
                    } else i += 1;
                }
            },
            else => {},
        };
    }

    fn fired(timers: *RefusedTimers, timer: Timer) void {
        for (timers.items[0..timers.count], 0..) |held, i| if (held.generation == timer.generation) {
            timers.count -= 1;
            timers.items[i] = timers.items[timers.count];
            return;
        };
    }

    fn expectHeld(timers: *const RefusedTimers, table: *const Table) !void {
        for (timers.items[0..timers.count]) |timer| try testing.expect(table.holdsRefusal(timer.generation));
        try testing.expect(timers.count <= table.inFlightCount());
    }
};
