const std = @import("std");
const Allocator = std.mem.Allocator;

const debug_trace = @import("../../core/shared/debug_trace.zig");
const display_width = @import("../../core/shared/display_width.zig");
const shared_theme = @import("../../core/shared/theme.zig");
const theme_retint = @import("../../core/shared/theme_retint.zig");
const types = @import("../../core/shared/types.zig");
const HistoryTurn = types.HistoryTurn;
const FinishedPrompt = types.FinishedPrompt;

pub const EmitFn = *const fn (*anyopaque, []const u8) anyerror!void;
pub const FinishResult = union(enum) {
    committed,
    presentation_failed: anyerror,
};

pub const DeferredPresentation = struct {
    summary: ?types.TurnSummary = null,
    save_failure: ?anyerror = null,
    terminal_outcome: ?types.TurnPresentationOutcome = null,
    is_assistant: bool = false,
    turn_started_ms: ?i64 = null,
    token_progress: ?types.TurnTokenProgress = null,

    pub fn fromFinishedPrompt(finished: FinishedPrompt) DeferredPresentation {
        return .{
            .summary = finished.summary,
            .terminal_outcome = finished.terminal_outcome,
            .is_assistant = finished.turn == .assistant,
            .token_progress = if (finished.summary) |s| s.token_progress else null,
        };
    }
};

pub const FinishFn = *const fn (*anyopaque, DeferredPresentation) anyerror!FinishResult;

const FlushResult = enum {
    drained,
    blocked,
};

pub const TickCallbacks = struct {
    emit_ctx: *anyopaque,
    emit_fn: EmitFn,
    finish_ctx: *anyopaque,
    finish_fn: FinishFn,
    model_call_fn: ?*const fn (*anyopaque, types.ModelCallRecord) anyerror!void = null,
    tail_due_fn: ?*const fn (*anyopaque, u64) anyerror!void = null,
};

const TailSlot = struct {
    id: u64,
    released_target: u64,
    arrived_ns: ?i128 = null,
};

const max_tail_slots: usize = 4096;
pub const reveal_frame_ns: i128 = 16 * std.time.ns_per_ms;
const reveal_max_tick_elapsed_ns: i128 = 1 * std.time.ns_per_s;
const reveal_drain_window_ns: i128 = 100 * std.time.ns_per_ms;
const reveal_rate_window_ns: i128 = 100 * std.time.ns_per_ms;
const reveal_finish_window_ns: i128 = 100 * std.time.ns_per_ms;
const max_rate_samples: usize = 64;

const RateSample = struct {
    at_ns: i128,
    arrived: usize,
};

fn windowRate(entries: []const RateSample, now_ns: i128) f64 {
    const cutoff_ns = now_ns - reveal_rate_window_ns;
    var total_arrived: usize = 0;
    for (entries) |entry| {
        if (entry.at_ns > cutoff_ns and entry.at_ns <= now_ns) {
            total_arrived +|= entry.arrived;
        }
    }
    if (total_arrived == 0) return 0.0;
    const window_s: f64 = @as(f64, @floatFromInt(reveal_rate_window_ns)) / @as(f64, @floatFromInt(std.time.ns_per_s));
    return @as(f64, @floatFromInt(total_arrived)) / window_s;
}

const RevealPlan = struct {
    steps: usize,
    rate_steps: usize,
    window_steps: usize,
    finish_steps: usize,
};

fn revealPlan(
    backlog: usize,
    rate_steps_per_s: f64,
    tick_elapsed_ns: i128,
    finish_remaining_ns: ?i128,
    age_steps: usize,
) RevealPlan {
    if (backlog == 0) return .{ .steps = 0, .rate_steps = 0, .window_steps = 0, .finish_steps = 0 };
    const clamped_elapsed_ns: i128 = std.math.clamp(tick_elapsed_ns, reveal_frame_ns, reveal_max_tick_elapsed_ns);
    const backlog_u128: u128 = @intCast(backlog);
    const elapsed_u128: u128 = @intCast(clamped_elapsed_ns);
    const window_u128: u128 = @intCast(reveal_drain_window_ns);
    const window_steps: usize = @intCast(@min(backlog_u128, @divCeil(backlog_u128 *| elapsed_u128, window_u128)));

    const rate_steps: usize = if (!std.math.isFinite(rate_steps_per_s) or rate_steps_per_s <= 0.0)
        0
    else blk: {
        const elapsed_s: f64 = @as(f64, @floatFromInt(clamped_elapsed_ns)) / @as(f64, @floatFromInt(std.time.ns_per_s));
        const scaled = @ceil(rate_steps_per_s * elapsed_s);
        if (scaled >= @as(f64, @floatFromInt(backlog))) break :blk backlog;
        if (scaled <= 0.0) break :blk 0;
        break :blk @intFromFloat(scaled);
    };

    const finish_steps: usize = if (finish_remaining_ns) |rem_ns| blk: {
        if (rem_ns <= 0) break :blk backlog;
        const frames_left_i128 = @max(@as(i128, 1), @divFloor(rem_ns, reveal_frame_ns));
        const frames_left_u128: u128 = @intCast(frames_left_i128);
        break :blk @intCast(@min(backlog_u128, @divCeil(backlog_u128, frames_left_u128)));
    } else 0;

    return .{
        .steps = std.math.clamp(@max(@max(rate_steps, window_steps), @max(finish_steps, age_steps)), @as(usize, 1), backlog),
        .rate_steps = rate_steps,
        .window_steps = window_steps,
        .finish_steps = finish_steps,
    };
}

pub const SgrState = struct {
    const Foreground = enum { none, inline_code, link, other };

    bold: bool = false,
    dim: bool = false,
    italic: bool = false,
    underline: bool = false,
    strike: bool = false,
    fg: Foreground = .none,
    fg_buf: [shared_theme.max_restorable_open_bytes]u8 = undefined,
    fg_len: u8 = 0,

    pub fn isActive(self: SgrState) bool {
        return self.bold or self.dim or self.italic or self.underline or self.strike or self.fg != .none;
    }

    pub fn apply(self: *SgrState, seq: []const u8) void {
        if (seq.len < 3) return;
        if (seq[0] != 0x1b or seq[1] != '[') return;
        if (seq[seq.len - 1] != 'm') return;
        const body = seq[2 .. seq.len - 1];

        if (body.len == 0 or std.mem.eql(u8, body, "0")) {
            self.* = .{};
            return;
        }

        if (std.mem.eql(u8, body, "1")) self.bold = true else if (std.mem.eql(u8, body, "2")) self.dim = true else if (std.mem.eql(u8, body, "3")) self.italic = true else if (std.mem.eql(u8, body, "4")) self.underline = true else if (std.mem.eql(u8, body, "9")) self.strike = true else if (std.mem.eql(u8, body, "22")) {
            self.bold = false;
            self.dim = false;
        } else if (std.mem.eql(u8, body, "23")) self.italic = false else if (std.mem.eql(u8, body, "24")) self.underline = false else if (std.mem.eql(u8, body, "29")) self.strike = false else if (std.mem.eql(u8, body, "39")) {
            self.fg = .none;
        } else {
            if (std.mem.findScalar(u8, body, ';') != null) {
                var params = std.mem.splitScalar(u8, body, ';');
                while (params.next()) |param| {
                    if (std.mem.eql(u8, param, "38") or std.mem.eql(u8, param, "48")) {
                        if (params.next()) |space| {
                            const skip: usize = if (std.mem.eql(u8, space, "2")) 3 else 1;
                            for (0..skip) |_| _ = params.next();
                        }
                        continue;
                    }
                    if (std.mem.eql(u8, param, "1")) self.bold = true else if (std.mem.eql(u8, param, "2")) self.dim = true else if (std.mem.eql(u8, param, "3")) self.italic = true else if (std.mem.eql(u8, param, "4")) self.underline = true else if (std.mem.eql(u8, param, "9")) self.strike = true;
                }
            }
            if (hasForegroundColor(body)) {
                if (std.mem.eql(u8, seq, shared_theme.current().inline_code_open)) {
                    self.fg = .inline_code;
                } else if (std.mem.eql(u8, seq, shared_theme.current().link_style)) {
                    self.fg = .link;
                } else if (seq.len <= self.fg_buf.len) {
                    @memcpy(self.fg_buf[0..seq.len], seq);
                    self.fg_len = @intCast(seq.len);
                    self.fg = .other;
                }
            }
        }
    }

    fn hasForegroundColor(body: []const u8) bool {
        var it = std.mem.splitScalar(u8, body, ';');
        while (it.next()) |param| {
            if (std.mem.eql(u8, param, "38")) return true;
            const value = std.fmt.parseInt(u8, param, 10) catch continue;
            if ((value >= 30 and value <= 37) or (value >= 90 and value <= 97)) return true;
        }
        return false;
    }

    pub fn writeOpens(self: SgrState, buf: []u8) usize {
        var n: usize = 0;
        const append = struct {
            fn f(dst: []u8, pos: *usize, src: []const u8) void {
                if (pos.* + src.len <= dst.len) {
                    @memcpy(dst[pos.* .. pos.* + src.len], src);
                    pos.* += src.len;
                }
            }
        }.f;
        if (self.bold) append(buf, &n, "\x1b[1m");
        if (self.dim) append(buf, &n, "\x1b[2m");
        if (self.italic) append(buf, &n, "\x1b[3m");
        if (self.underline) append(buf, &n, "\x1b[4m");
        if (self.strike) append(buf, &n, "\x1b[9m");
        switch (self.fg) {
            .none => {},
            .inline_code => append(buf, &n, shared_theme.current().inline_code_open),
            .link => append(buf, &n, shared_theme.current().link_style),
            .other => append(buf, &n, self.fg_buf[0..self.fg_len]),
        }
        return n;
    }
};

pub const AssistantPacer = struct {
    pending: std.ArrayList(u8) = .empty,
    deferred_presentation: ?DeferredPresentation = null,
    deferred_started_ns: ?i128 = null,
    held_calls: std.ArrayList(types.ModelCallRecord) = .empty,
    sgr: SgrState = .{},
    enqueued_bytes: u64 = 0,
    released_bytes: u64 = 0,
    tail_slots: std.ArrayList(TailSlot) = .empty,
    last_reveal_ns: ?i128 = null,
    last_tick_ns: ?i128 = null,
    rate_samples: std.ArrayList(RateSample) = .empty,
    arrived_tail_steps: usize = 0,
    prev_word_backlog: usize = 0,

    pub fn deinit(self: *AssistantPacer, alloc: Allocator) void {
        self.pending.deinit(alloc);
        if (self.tail_slots.items.len > 0) {
            const last = self.tail_slots.items[self.tail_slots.items.len - 1];
            debug_trace.logf(
                "pacer",
                "tail slot dropped kind=tail_slot size={d} reason=deinit tail_id={d}",
                .{ self.tail_slots.items.len, last.id },
            );
        }
        self.tail_slots.deinit(alloc);
        self.rate_samples.deinit(alloc);
        self.dropHeldModelCalls(alloc, "deinit");
        self.held_calls.deinit(alloc);
        if (self.deferred_presentation != null) {
            debug_trace.logf(
                "pacer",
                "deferred presentation dropped kind=deferred_presentation size=1 reason=deinit",
                .{},
            );
            self.deferred_presentation = null;
        }
        self.deferred_started_ns = null;
    }

    pub fn hasTail(self: *const AssistantPacer) bool {
        return self.tail_slots.items.len > 0;
    }

    pub fn hasPendingText(self: *const AssistantPacer) bool {
        return self.pending.items.len > 0;
    }

    pub fn hasPending(self: *const AssistantPacer) bool {
        return self.pending.items.len > 0 or self.tail_slots.items.len > 0 or self.deferred_presentation != null or self.held_calls.items.len > 0;
    }

    pub fn holdModelCall(self: *AssistantPacer, alloc: Allocator, record: types.ModelCallRecord) !bool {
        if (self.pending.items.len == 0 and self.tail_slots.items.len == 0) return false;
        const owned = try types.dupeModelCallRecord(alloc, record);
        self.held_calls.append(alloc, owned) catch |err| {
            types.freeModelCallRecordStrings(alloc, owned);
            return err;
        };
        return true;
    }

    pub fn hasCompletedAssistantPresentationTail(self: *const AssistantPacer) bool {
        const deferred = self.deferred_presentation orelse return false;
        return deferred.terminal_outcome != null and
            deferred.terminal_outcome.? == .completed and
            deferred.summary != null and
            deferred.is_assistant;
    }

    pub fn completedAssistantPresentationTokenProgress(self: *const AssistantPacer) ?types.TurnTokenProgress {
        if (!self.hasCompletedAssistantPresentationTail()) return null;
        const deferred = self.deferred_presentation.?;
        return deferred.token_progress orelse deferred.summary.?.token_progress;
    }

    pub fn completedAssistantPresentationStartedMs(self: *const AssistantPacer) ?i64 {
        if (!self.hasCompletedAssistantPresentationTail()) return null;
        return self.deferred_presentation.?.turn_started_ms;
    }

    pub fn attachDeferredStreamMetrics(
        self: *AssistantPacer,
        turn_started_ms: i64,
        token_progress: types.TurnTokenProgress,
    ) void {
        const deferred = &(self.deferred_presentation orelse return);
        if (deferred.turn_started_ms == null and turn_started_ms > 0) {
            deferred.turn_started_ms = turn_started_ms;
        }
        if (deferred.token_progress == null) {
            deferred.token_progress = token_progress;
        }
    }

    pub fn enqueue(self: *AssistantPacer, alloc: Allocator, text: []const u8) !void {
        if (text.len == 0) return;
        try self.pending.appendSlice(alloc, text);
        self.enqueued_bytes += text.len;
    }

    fn setTail(self: *AssistantPacer, alloc: Allocator, tail_id: u64) !void {
        try self.appendTailSlot(alloc, tail_id, self.last_tick_ns);
    }

    pub fn setTailAt(self: *AssistantPacer, alloc: Allocator, tail_id: u64, arrived_ns: i128) !void {
        try self.appendTailSlot(alloc, tail_id, arrived_ns);
    }

    fn appendTailSlot(self: *AssistantPacer, alloc: Allocator, tail_id: u64, arrived_ns: ?i128) !void {
        if (self.tail_slots.items.len >= max_tail_slots) {
            const oldest = self.tail_slots.orderedRemove(0);
            debug_trace.logf(
                "pacer",
                "tail slot dropped kind=tail_slot size=1 reason=queue_full tail_id={d} cap={d}",
                .{ oldest.id, max_tail_slots },
            );
        }
        try self.tail_slots.append(alloc, .{
            .id = tail_id,
            .released_target = self.enqueued_bytes,
            .arrived_ns = arrived_ns,
        });
        self.arrived_tail_steps += 1;
        debug_trace.logf("pacer", "slot_queued backlog={d}", .{self.tail_slots.items.len});
    }

    fn stampUnstampedTailSlots(self: *AssistantPacer, now_ns: i128) void {
        for (self.tail_slots.items) |*slot| {
            if (slot.arrived_ns == null) slot.arrived_ns = now_ns;
        }
    }

    fn expiredTailSlotCount(self: *const AssistantPacer, now_ns: i128) usize {
        var count: usize = 0;
        for (self.tail_slots.items) |slot| {
            const arrived_ns = slot.arrived_ns orelse break;
            if (now_ns - arrived_ns >= reveal_drain_window_ns) {
                count += 1;
            } else {
                break;
            }
        }
        return count;
    }

    pub fn dropTail(self: *AssistantPacer) void {
        if (self.tail_slots.items.len == 0) return;
        const last = self.tail_slots.items[self.tail_slots.items.len - 1];
        debug_trace.logf(
            "pacer",
            "tail slot dropped kind=tail_slot size={d} reason=drop_tail tail_id={d}",
            .{ self.tail_slots.items.len, last.id },
        );
        self.tail_slots.clearRetainingCapacity();
    }

    fn tailAt(self: *const AssistantPacer, index: usize) TailSlot {
        return self.tail_slots.items[index];
    }

    fn popOldestTails(self: *AssistantPacer, count: usize) void {
        const pop_count = @min(count, self.tail_slots.items.len);
        const remaining = self.tail_slots.items.len - pop_count;
        if (remaining > 0) {
            @memmove(self.tail_slots.items[0..remaining], self.tail_slots.items[pop_count..]);
        }
        self.tail_slots.items.len = remaining;
    }

    pub fn pause(_: *AssistantPacer, _: i128) void {}

    pub fn retintForTheme(self: *AssistantPacer, alloc: Allocator, from: shared_theme.Theme, to: shared_theme.Theme) !void {
        var token_buf: [theme_retint.max_tokens]theme_retint.Token = undefined;
        const tokens = theme_retint.tokens(from, to, &token_buf);
        if (tokens.len == 0) return;
        if (try theme_retint.rewrite(alloc, self.pending.items, tokens)) |replacement| {
            const old_len = self.pending.items.len;
            self.pending.deinit(alloc);
            self.pending = .fromOwnedSlice(replacement);
            if (replacement.len != old_len) self.retargetTailToPending();
        }

        if (self.sgr.fg == .other) {
            if (theme_retint.mapped(self.sgr.fg_buf[0..self.sgr.fg_len], tokens)) |next| {
                if (next.len <= self.sgr.fg_buf.len) {
                    @memcpy(self.sgr.fg_buf[0..next.len], next);
                    self.sgr.fg_len = @intCast(next.len);
                } else {
                    debug_trace.logf("pacer", "theme_retint_dropped_restore_color bytes={d} reason=too_long", .{next.len});
                    self.sgr.fg = .none;
                }
            }
        }
    }

    pub fn deferFinish(self: *AssistantPacer, presentation: DeferredPresentation) bool {
        if (self.pending.items.len == 0 and self.tail_slots.items.len == 0) return false;
        if (self.deferred_presentation != null) {
            debug_trace.logf(
                "pacer",
                "deferred presentation dropped kind=deferred_presentation size=1 reason=superseded",
                .{},
            );
        }
        self.deferred_presentation = presentation;
        self.deferred_started_ns = null;
        debug_trace.logf("pacer", "finish_deferred backlog={d}", .{self.tail_slots.items.len});
        return true;
    }

    pub fn takeDeferredSaveFailure(self: *AssistantPacer) ?anyerror {
        const deferred = &(self.deferred_presentation orelse return null);
        const failure = deferred.save_failure orelse return null;
        deferred.save_failure = null;
        return failure;
    }

    fn resetRevealRate(self: *AssistantPacer) void {
        self.last_reveal_ns = null;
        self.last_tick_ns = null;
        self.rate_samples.clearRetainingCapacity();
        self.arrived_tail_steps = 0;
        self.prev_word_backlog = 0;
    }

    fn pruneRateSamples(self: *AssistantPacer, now_ns: i128) void {
        const cutoff_ns = now_ns - reveal_rate_window_ns;
        var expired: usize = 0;
        for (self.rate_samples.items) |sample| {
            if (sample.at_ns > cutoff_ns) break;
            expired += 1;
        }
        if (expired == 0) return;
        const remaining = self.rate_samples.items.len - expired;
        if (remaining > 0) {
            @memmove(self.rate_samples.items[0..remaining], self.rate_samples.items[expired..]);
        }
        self.rate_samples.items.len = remaining;
    }

    fn recordRateSample(self: *AssistantPacer, alloc: Allocator, now_ns: i128, arrived: usize) !void {
        self.pruneRateSamples(now_ns);
        if (arrived == 0) return;
        if (self.rate_samples.items.len >= max_rate_samples) {
            _ = self.rate_samples.orderedRemove(0);
        }
        try self.rate_samples.append(alloc, .{ .at_ns = now_ns, .arrived = arrived });
    }

    fn currentWindowRate(self: *const AssistantPacer, now_ns: i128) f64 {
        return windowRate(self.rate_samples.items, now_ns);
    }

    pub fn discardPendingText(self: *AssistantPacer) void {
        self.clearPending();
        self.dropTailWithText("discard_pending_text");
        self.resetRevealRate();
        self.sgr = .{};
    }

    pub fn clear(self: *AssistantPacer, alloc: Allocator) void {
        self.clearPending();
        self.dropTailWithText("clear");
        self.dropHeldModelCalls(alloc, "clear");
        if (self.deferred_presentation != null) {
            debug_trace.logf(
                "pacer",
                "deferred presentation dropped kind=deferred_presentation size=1 reason=clear",
                .{},
            );
            self.deferred_presentation = null;
        }
        self.deferred_started_ns = null;
        self.resetRevealRate();
        self.sgr = .{};
    }

    pub fn discardDeferredPresentationForVisualEpoch(
        self: *AssistantPacer,
        alloc: Allocator,
    ) void {
        if (self.deferred_presentation == null) return;
        debug_trace.logf(
            "pacer",
            "deferred presentation dropped kind=deferred_presentation size=1 reason=visual_epoch",
            .{},
        );
        self.deferred_presentation = null;
        self.clearPending();
        self.dropTailWithText("visual_epoch");
        self.dropHeldModelCalls(alloc, "visual_epoch");
        self.deferred_started_ns = null;
        self.resetRevealRate();
        self.sgr = .{};
    }

    pub fn tick(self: *AssistantPacer, alloc: Allocator, now_ns: i128, cb: TickCallbacks) !void {
        const raw_tick_elapsed_ns: i128 = if (self.last_tick_ns) |prev| now_ns - prev else reveal_frame_ns;
        const tick_elapsed_ns: i128 = std.math.clamp(raw_tick_elapsed_ns, reveal_frame_ns, reveal_max_tick_elapsed_ns);
        defer self.last_tick_ns = now_ns;

        self.stampUnstampedTailSlots(now_ns);
        const tail_count = self.tail_slots.items.len;
        const emittable_len_at_entry = if (tail_count == 0 and self.pending.items.len > 0)
            self.emittablePrefixLen()
        else
            0;
        const word_backlog_at_entry = if (tail_count == 0 and emittable_len_at_entry > 0)
            countPendingWords(self.pending.items[0..emittable_len_at_entry])
        else
            0;

        const arrived: usize = if (tail_count > 0 or self.arrived_tail_steps > 0) blk: {
            const count = self.arrived_tail_steps;
            self.arrived_tail_steps = 0;
            break :blk count;
        } else if (self.pending.items.len > 0)
            word_backlog_at_entry -| self.prev_word_backlog
        else
            0;

        const rate_for_reveal = self.currentWindowRate(now_ns);
        try self.recordRateSample(alloc, now_ns, arrived);

        if (self.pending.items.len == 0 and tail_count == 0) {
            self.prev_word_backlog = 0;
            self.writeHeldModelCalls(alloc, cb);
            self.fireDeferredFinish(now_ns, cb);
            return;
        }

        if (self.deferred_presentation != null and self.deferred_started_ns == null) {
            self.deferred_started_ns = now_ns;
        }

        if (tail_count == 0 and emittable_len_at_entry == 0) {
            self.prev_word_backlog = 0;
            if (self.deferred_presentation != null and self.pending.items.len > 0) {
                try self.neutralizeIncompleteTail(cb);
                self.writeHeldModelCalls(alloc, cb);
                self.fireDeferredFinish(now_ns, cb);
            }
            return;
        }

        const reveal_elapsed_ns: i128 = if (self.last_reveal_ns) |prev| now_ns - prev else reveal_frame_ns;
        if (reveal_elapsed_ns < reveal_frame_ns) {
            if (tail_count == 0) self.prev_word_backlog = word_backlog_at_entry;
            return;
        }

        const finish_remaining_ns: ?i128 = if (self.deferred_presentation != null)
            (self.deferred_started_ns.? + reveal_finish_window_ns) - now_ns
        else
            null;
        if (tail_count > 0) {
            const age_steps = self.expiredTailSlotCount(now_ns);
            const plan = revealPlan(tail_count, rate_for_reveal, tick_elapsed_ns, finish_remaining_ns, age_steps);
            const k = @min(tail_count, plan.steps);
            if (k == 0) return;

            const target_slot = self.tailAt(k - 1);
            const wanted: usize = if (target_slot.released_target > self.released_bytes)
                @min(self.pending.items.len, @as(usize, @intCast(target_slot.released_target - self.released_bytes)))
            else
                0;
            var emit_len = emittablePrefixLenInSlice(self.pending.items[0..wanted]);
            if (emit_len == 0 and wanted > 0) {
                emit_len = firstCompleteUnitLen(self.pending.items);
            }
            if (emit_len > 0) {
                try self.emitLen(cb, emit_len);
            }
            if (self.deferred_presentation != null and self.pending.items.len > 0 and self.emittablePrefixLen() == 0) {
                try self.neutralizeIncompleteTail(cb);
            }

            var due_count: usize = 0;
            while (due_count < k and self.tailAt(due_count).released_target <= self.released_bytes) : (due_count += 1) {}
            if (emit_len > 0 or due_count > 0) {
                self.last_reveal_ns = now_ns;
                self.prev_word_backlog = 0;
            }
            if (due_count > 0) {
                const due_slot = self.tailAt(due_count - 1);
                self.popOldestTails(due_count);
                try reportDueTailSlot(due_slot, cb);
            }
            if (emit_len > 0 or due_count > 0) {
                debug_trace.logf(
                    "pacer",
                    "reveal k={d} backlog={d} rate_steps={d} window_steps={d} finish_steps={d} finishing={d}",
                    .{ k, tail_count, plan.rate_steps, plan.window_steps, plan.finish_steps, @intFromBool(self.deferred_presentation != null) },
                );
            }
        } else {
            const plan = revealPlan(word_backlog_at_entry, rate_for_reveal, tick_elapsed_ns, finish_remaining_ns, 0);
            const k = @min(word_backlog_at_entry, plan.steps);
            if (k == 0) {
                self.prev_word_backlog = word_backlog_at_entry;
                return;
            }

            const emit_len = prefixBytesForWords(self.pending.items[0..emittable_len_at_entry], k);
            if (emit_len > 0) {
                self.last_reveal_ns = now_ns;
                self.prev_word_backlog = word_backlog_at_entry - k;
                try self.emitLen(cb, emit_len);
                debug_trace.logf(
                    "pacer",
                    "reveal k={d} backlog={d} rate_steps={d} window_steps={d} finish_steps={d} finishing={d}",
                    .{ k, word_backlog_at_entry, plan.rate_steps, plan.window_steps, plan.finish_steps, @intFromBool(self.deferred_presentation != null) },
                );
            } else {
                self.prev_word_backlog = word_backlog_at_entry;
            }
            if (self.deferred_presentation != null and self.pending.items.len > 0 and self.emittablePrefixLen() == 0) {
                try self.neutralizeIncompleteTail(cb);
            }
        }

        if (self.pending.items.len == 0 and self.tail_slots.items.len == 0) {
            self.writeHeldModelCalls(alloc, cb);
            self.fireDeferredFinish(now_ns, cb);
        }
    }

    pub fn flushPresentationAtBoundary(
        self: *AssistantPacer,
        alloc: Allocator,
        now_ns: i128,
        cb: TickCallbacks,
    ) !void {
        if (self.pending.items.len > 0) {
            switch (try self.emitPendingBlock(cb)) {
                .drained => {},
                .blocked => try self.neutralizeIncompleteTail(cb),
            }
        }
        if (self.tail_slots.items.len > 0) {
            const count = self.tail_slots.items.len;
            const last_slot = self.tail_slots.items[count - 1];
            self.tail_slots.clearRetainingCapacity();
            if (last_slot.released_target <= self.released_bytes) {
                try reportDueTailSlot(last_slot, cb);
            } else {
                debug_trace.logf(
                    "pacer",
                    "tail slot dropped kind=tail_slot size={d} reason=boundary_unreached tail_id={d}",
                    .{ count, last_slot.id },
                );
            }
        }
        self.writeHeldModelCalls(alloc, cb);
        self.fireDeferredFinish(now_ns, cb);
        self.resetRevealRate();
    }

    fn reportDueTailSlot(tail: TailSlot, cb: TickCallbacks) !void {
        const report = cb.tail_due_fn orelse {
            debug_trace.logf("pacer", "tail slot dropped kind=tail_slot size=1 reason=no_reporter tail_id={d}", .{tail.id});
            return;
        };
        try report(cb.emit_ctx, tail.id);
    }

    fn retargetTailToPending(self: *AssistantPacer) void {
        self.enqueued_bytes = self.released_bytes + self.pending.items.len;
        for (self.tail_slots.items) |*slot| {
            slot.released_target = self.enqueued_bytes;
        }
    }

    fn writeHeldModelCalls(self: *AssistantPacer, alloc: Allocator, cb: TickCallbacks) void {
        if (self.held_calls.items.len == 0) return;
        std.debug.assert(self.pending.items.len == 0 and self.tail_slots.items.len == 0);
        var calls = self.held_calls;
        self.held_calls = .empty;
        defer calls.deinit(alloc);
        for (calls.items) |record| {
            defer types.freeModelCallRecordStrings(alloc, record);
            const write = cb.model_call_fn orelse {
                debug_trace.logf("ui_activity", "model call line dropped reason=no_writer dropped=live_call_record", .{});
                continue;
            };
            write(cb.emit_ctx, record) catch |err| {
                debug_trace.logf("ui_activity", "model call line dropped err={s} dropped=live_call_record", .{@errorName(err)});
            };
        }
    }

    fn dropHeldModelCalls(self: *AssistantPacer, alloc: Allocator, reason: []const u8) void {
        if (self.held_calls.items.len == 0) return;
        debug_trace.logf("ui_activity", "model call lines dropped reason={s} count={d} dropped=live_call_record", .{ reason, self.held_calls.items.len });
        for (self.held_calls.items) |record| types.freeModelCallRecordStrings(alloc, record);
        self.held_calls.clearRetainingCapacity();
    }

    fn emitPendingBlock(self: *AssistantPacer, cb: TickCallbacks) !FlushResult {
        try self.emitCompletePrefix(cb);
        if (self.pending.items.len == 0) {
            return .drained;
        }
        return .blocked;
    }

    fn neutralizeIncompleteTail(self: *AssistantPacer, cb: TickCallbacks) !void {
        const tail = self.pending.items;
        std.debug.assert(tail.len > 0);
        if (tail[0] == 0x1b) {
            const kind: []const u8 = if (tail.len == 1)
                "escape"
            else if (tail[1] == '[')
                "csi"
            else if (tail[1] == ']')
                "osc"
            else
                "escape";
            try cb.emit_fn(cb.emit_ctx, "\xef\xbf\xbd\x1b[0m");
            debug_trace.logf(
                "ui_activity",
                "neutralized incomplete assistant control tail kind={s} bytes={d}",
                .{ kind, tail.len },
            );
        } else {
            try cb.emit_fn(cb.emit_ctx, "\xef\xbf\xbd\x1b[0m");
            debug_trace.logf(
                "ui_activity",
                "neutralized incomplete assistant utf8 tail bytes={d}",
                .{tail.len},
            );
        }

        self.clearPending();
        self.sgr = .{};
    }

    fn fireDeferredFinish(self: *AssistantPacer, now_ns: i128, cb: TickCallbacks) void {
        if (self.deferred_presentation) |presentation| {
            const started_ns = self.deferred_started_ns;
            self.deferred_presentation = null;
            self.deferred_started_ns = null;
            self.resetRevealRate();

            var callback_presentation = presentation;
            if (callback_presentation.summary) |*summary| {
                const started = started_ns orelse now_ns;
                if (now_ns > started) {
                    summary.turn_duration_ms += @intCast(@divFloor(now_ns - started, std.time.ns_per_ms));
                }
            }
            debug_trace.logf("pacer", "finish_fired pending={d} slots={d}", .{ self.pending.items.len, self.tail_slots.items.len });
            const result = cb.finish_fn(cb.finish_ctx, callback_presentation) catch |err| {
                debug_trace.logf(
                    "pacer",
                    "deferred finish presentation failed kind=turn_summary size=1 reason={s}",
                    .{@errorName(err)},
                );
                return;
            };
            switch (result) {
                .committed => {},
                .presentation_failed => |err| debug_trace.logf(
                    "pacer",
                    "deferred finish presentation failed kind=turn_summary size=1 reason={s}",
                    .{@errorName(err)},
                ),
            }
        }
    }

    fn emitCompletePrefix(self: *AssistantPacer, cb: TickCallbacks) !void {
        const i = self.emittablePrefixLen();
        if (i == 0) return;
        try self.emitLen(cb, i);
    }

    fn emitLen(self: *AssistantPacer, cb: TickCallbacks, len: usize) !void {
        if (len == 0) return;

        if (self.sgr.isActive()) {
            var prefix_buf: [96]u8 = undefined;
            const reset = "\x1b[0m";
            @memcpy(prefix_buf[0..reset.len], reset);
            const opens_len = self.sgr.writeOpens(prefix_buf[reset.len..]);
            try cb.emit_fn(cb.emit_ctx, prefix_buf[0 .. reset.len + opens_len]);
        }

        try cb.emit_fn(cb.emit_ctx, self.pending.items[0..len]);
        self.updateSgrFromEmitted(self.pending.items[0..len]);
        self.consume(len);
    }

    fn emittablePrefixLen(self: *const AssistantPacer) usize {
        return emittablePrefixLenInSlice(self.pending.items);
    }

    fn emittablePrefixLenInSlice(bytes: []const u8) usize {
        var i: usize = 0;
        while (i < bytes.len) {
            const first = bytes[i];
            if (first == 0x1b) {
                const end = display_width.ansiSequenceEnd(bytes, i);
                if (end > i) {
                    if (!ansiSequenceComplete(bytes, i, end)) break;
                    i = end;
                    continue;
                }
            }
            const len = std.unicode.utf8ByteSequenceLength(first) catch 1;
            if (i + len > bytes.len) break;
            i += len;
        }
        return i;
    }

    fn firstCompleteUnitLen(bytes: []const u8) usize {
        if (bytes.len == 0) return 0;
        if (bytes[0] == 0x1b) {
            const end = display_width.ansiSequenceEnd(bytes, 0);
            if (end > 0 and ansiSequenceComplete(bytes, 0, end)) return end;
            return 0;
        }
        const len = std.unicode.utf8ByteSequenceLength(bytes[0]) catch 1;
        return if (len <= bytes.len) len else 0;
    }

    fn countPendingWords(emittable: []const u8) usize {
        var count: usize = 0;
        var pos: usize = 0;
        while (pos < emittable.len) {
            pos = display_width.nextWordPieceEnd(emittable, pos, true);
            count += 1;
        }
        return count;
    }

    fn prefixBytesForWords(emittable: []const u8, word_count: usize) usize {
        var pos: usize = 0;
        var steps: usize = 0;
        while (steps < word_count and pos < emittable.len) : (steps += 1) {
            pos = display_width.nextWordPieceEnd(emittable, pos, true);
        }
        return pos;
    }

    fn updateSgrFromEmitted(self: *AssistantPacer, bytes: []const u8) void {
        var idx: usize = 0;
        while (idx < bytes.len) {
            if (bytes[idx] == 0x1b) {
                const end = display_width.ansiSequenceEnd(bytes, idx);
                if (end > idx) self.sgr.apply(bytes[idx..end]);
                idx = if (end > idx) end else idx + 1;
                continue;
            }
            idx += 1;
        }
    }

    fn ansiSequenceComplete(bytes: []const u8, start: usize, end: usize) bool {
        if (end <= start + 1) return false;
        if (start + 1 >= bytes.len) return false;
        const kind = bytes[start + 1];
        if (kind == '[') {
            if (end <= start + 2) return false;
            const last = bytes[end - 1];
            return last >= '@' and last <= '~';
        }
        if (kind == ']') {
            if (end <= start + 2) return false;
            const last = bytes[end - 1];
            if (last == 0x07) return true;
            if (end >= start + 4 and bytes[end - 2] == 0x1b and last == '\\') return true;
            return false;
        }
        if (display_width.isEscapeIntermediate(kind)) {
            return end < bytes.len or display_width.isEscapeFinal(bytes[end - 1]);
        }
        return end == start + 2;
    }

    fn clearPending(self: *AssistantPacer) void {
        self.released_bytes += self.pending.items.len;
        self.pending.clearRetainingCapacity();
    }

    fn dropTailWithText(self: *AssistantPacer, reason: []const u8) void {
        if (self.tail_slots.items.len == 0) return;
        const last = self.tail_slots.items[self.tail_slots.items.len - 1];
        debug_trace.logf(
            "pacer",
            "tail slot dropped kind=tail_slot size={d} reason={s} tail_id={d}",
            .{ self.tail_slots.items.len, reason, last.id },
        );
        self.tail_slots.clearRetainingCapacity();
    }

    fn consume(self: *AssistantPacer, byte_count: usize) void {
        self.released_bytes += byte_count;
        const remaining = self.pending.items.len - byte_count;
        if (remaining > 0) {
            @memmove(self.pending.items[0..remaining], self.pending.items[byte_count..]);
        }
        self.pending.items.len = remaining;
    }
};

const TestCapture = struct {
    emitted: std.ArrayList(u8) = .empty,
    emit_chunks: std.ArrayList([]u8) = .empty,
    finish_count: usize = 0,
    finish_summary: ?types.TurnSummary = null,
    finish_save_failure: ?anyerror = null,
    call_emitted_lens: [4]usize = undefined,
    call_count: usize = 0,
    calls_at_finish: usize = 0,
    tail_ids: [16]u64 = undefined,
    tail_count: usize = 0,

    fn emit(ctx: *anyopaque, text: []const u8) anyerror!void {
        const self: *TestCapture = @ptrCast(@alignCast(ctx));
        try self.emitted.appendSlice(std.testing.allocator, text);
        const owned = try std.testing.allocator.dupe(u8, text);
        errdefer std.testing.allocator.free(owned);
        try self.emit_chunks.append(std.testing.allocator, owned);
    }

    fn finish(ctx: *anyopaque, presentation: DeferredPresentation) anyerror!FinishResult {
        const self: *TestCapture = @ptrCast(@alignCast(ctx));
        self.finish_count += 1;
        self.finish_summary = presentation.summary;
        self.finish_save_failure = presentation.save_failure;
        self.calls_at_finish = self.call_count;
        return .committed;
    }

    fn modelCall(ctx: *anyopaque, record: types.ModelCallRecord) anyerror!void {
        const self: *TestCapture = @ptrCast(@alignCast(ctx));
        try std.testing.expectEqualStrings("gen_held", record.generation_id.?);
        self.call_emitted_lens[self.call_count] = self.emitted.items.len;
        self.call_count += 1;
    }

    fn tailDue(ctx: *anyopaque, tail_id: u64) anyerror!void {
        const self: *TestCapture = @ptrCast(@alignCast(ctx));
        self.tail_ids[self.tail_count] = tail_id;
        self.tail_count += 1;
    }

    fn callbacks(self: *TestCapture) TickCallbacks {
        return .{
            .emit_ctx = self,
            .emit_fn = TestCapture.emit,
            .finish_ctx = self,
            .finish_fn = TestCapture.finish,
            .model_call_fn = TestCapture.modelCall,
            .tail_due_fn = TestCapture.tailDue,
        };
    }

    fn deinit(self: *TestCapture) void {
        self.emitted.deinit(std.testing.allocator);
        for (self.emit_chunks.items) |chunk| std.testing.allocator.free(chunk);
        self.emit_chunks.deinit(std.testing.allocator);
    }
};

const StepJumpCapture = struct {
    reveals: usize = 0,
    last_tail_id: u64 = 0,
    max_jump: u64 = 0,

    fn emit(_: *anyopaque, _: []const u8) anyerror!void {}

    fn finish(_: *anyopaque, _: DeferredPresentation) anyerror!FinishResult {
        return .committed;
    }

    fn tailDue(ctx: *anyopaque, tail_id: u64) anyerror!void {
        const self: *StepJumpCapture = @ptrCast(@alignCast(ctx));
        const jump = tail_id - self.last_tail_id;
        if (jump > self.max_jump) self.max_jump = jump;
        self.last_tail_id = tail_id;
        self.reveals += 1;
    }

    fn callbacks(self: *StepJumpCapture) TickCallbacks {
        return .{
            .emit_ctx = self,
            .emit_fn = StepJumpCapture.emit,
            .finish_ctx = self,
            .finish_fn = StepJumpCapture.finish,
            .tail_due_fn = StepJumpCapture.tailDue,
        };
    }
};
