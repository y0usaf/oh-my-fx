const std = @import("std");
const core = @import("transcript_window.zig");
const transcript_blocks = @import("../render_engine/transcript_blocks.zig");
const debug_trace = @import("../../core/shared/debug_trace.zig");

const Allocator = std.mem.Allocator;
const TranscriptEntry = transcript_blocks.TranscriptEntry;

const config_window = 256;
const config_read_step = 64;
const config_slice = 64;

pub const Shell = struct {
    state: core.State,
    finished: std.ArrayList(u32) = .empty,
    base: core.Seq = 0,
    seen_through: u32 = 0,
    pending_drops: std.ArrayList(u32) = .empty,

    pub fn init(is_saved: bool) Shell {
        return .{ .state = core.State.init(.{
            .window = config_window,
            .read_step = config_read_step,
            .slice = config_slice,
            .saved = is_saved,
        }) };
    }

    pub fn deinit(self: *Shell, alloc: Allocator) void {
        self.finished.deinit(alloc);
        self.pending_drops.deinit(alloc);
    }

    pub fn saved(self: *const Shell) bool {
        return self.state.config.saved;
    }

    pub fn reset(self: *Shell, alloc: Allocator) void {
        var ignored: std.ArrayList(u32) = .empty;
        defer ignored.deinit(alloc);
        self.apply(.session_cleared, &ignored);
        var finished = self.finished;
        finished.clearRetainingCapacity();
        var pending_drops = self.pending_drops;
        pending_drops.clearRetainingCapacity();
        self.* = init(self.saved());
        self.finished = finished;
        self.pending_drops = pending_drops;
    }

    pub fn resumed(self: *Shell, alloc: Allocator, entries: []const TranscriptEntry) !void {
        self.reset(alloc);
        var ignored: std.ArrayList(u32) = .empty;
        defer ignored.deinit(alloc);
        if (!self.saved()) {
            try self.sync(alloc, entries, &ignored);
            return;
        }
        try self.finished.ensureTotalCapacity(alloc, entries.len);
        try ignored.ensureTotalCapacity(alloc, entries.len);
        for (entries) |entry| {
            self.finished.appendAssumeCapacity(entry.id());
            self.seen_through = @max(self.seen_through, entry.id());
        }
        self.apply(.{ .resumed = .{
            .cycle = 0,
            .cycle_first = 0,
            .next_seq = @intCast(entries.len),
        } }, &ignored);
        while (self.state.reprinting) self.apply(.reprint_tick, &ignored);
    }

    pub fn sync(
        self: *Shell,
        alloc: Allocator,
        entries: []const TranscriptEntry,
        drops: *std.ArrayList(u32),
    ) !void {
        var new_entries: usize = 0;
        for (entries) |entry| {
            if (entry.id() > self.seen_through) new_entries += 1;
        }
        const can_finish = new_entries + self.state.live.len;
        try self.finished.ensureUnusedCapacity(alloc, can_finish);
        try drops.ensureUnusedCapacity(alloc, self.finished.items.len + can_finish);
        self.finishUnpinned(entries, drops);
        var highest = self.seen_through;
        for (entries) |entry| {
            const id = entry.id();
            if (id <= self.seen_through) continue;
            highest = @max(highest, id);
            self.report(entry, drops);
        }
        self.seen_through = highest;
    }

    pub fn compacted(
        self: *Shell,
        alloc: Allocator,
        entries: []const TranscriptEntry,
        drops: *std.ArrayList(u32),
    ) !void {
        try self.sync(alloc, entries, drops);
        self.apply(.compacted, drops);
    }

    fn finishUnpinned(
        self: *Shell,
        entries: []const TranscriptEntry,
        drops: *std.ArrayList(u32),
    ) void {
        if (self.state.live.len == 0) return;
        var still_live: [core.max_live]bool = @splat(false);
        const live = self.state.live.items();
        for (entries) |entry| {
            if (!isLive(entry)) continue;
            for (live, 0..) |id, index| {
                if (id == entry.id()) still_live[index] = true;
            }
        }
        var done: [core.max_live]core.BlockId = undefined;
        var count: usize = 0;
        for (live, 0..) |id, index| {
            if (still_live[index]) continue;
            done[count] = id;
            count += 1;
        }
        for (done[0..count]) |id| self.apply(.{ .block_finished = id }, drops);
    }

    fn report(self: *Shell, entry: TranscriptEntry, drops: *std.ArrayList(u32)) void {
        const id = entry.id();
        if (entry == .user_turn and !self.state.turn_open) self.apply(.turn_started, drops);
        if (turnEnd(entry)) |end| {
            while (self.state.live.len > 0) {
                self.apply(.{ .block_finished = self.state.live.ids[0] }, drops);
            }
            self.apply(.{ .block_finished = id }, drops);
            if (self.state.turn_open) self.apply(.turn_ended, drops);
            if (end == .summary and self.saved()) {
                self.apply(.{ .saved_through = self.state.next_seq }, drops);
            }
            return;
        }
        if (isLive(entry) and self.state.turn_open) {
            const out = core.step(self.state, .{ .block_opened = id });
            if (out.rejected == null) {
                self.state = out.state;
                trace(.{ .block_opened = id }, null);
                return;
            }
            traceRejected(.{ .block_opened = id }, out.rejected.?);
        }
        self.apply(.{ .block_finished = id }, drops);
    }

    fn apply(self: *Shell, event: core.Event, drops: *std.ArrayList(u32)) void {
        const out = core.step(self.state, event);
        if (out.rejected) |why| {
            traceRejected(event, why);
            return;
        }
        if (event == .block_finished) self.finished.appendAssumeCapacity(@intCast(event.block_finished));
        self.state = out.state;
        trace(event, out.effect);
        if (out.effect) |effect| switch (effect) {
            .drop => |range| if (event != .session_cleared) self.drop(range, drops),
            .paint_final, .repaint_block, .reprint_begin, .reprint_slice, .repaint_live, .ctrlo_show, .read_log => {},
        };
        if (event != .session_cleared) {
            std.debug.assert(self.state.next_seq == self.base + self.finished.items.len);
        }
    }

    fn drop(self: *Shell, range: core.Range, drops: *std.ArrayList(u32)) void {
        std.debug.assert(range.from == self.base and range.to <= self.base + self.finished.items.len);
        const count = range.to - range.from;
        drops.appendSliceAssumeCapacity(self.finished.items[0..count]);
        const rest = self.finished.items[count..];
        @memmove(self.finished.items[0..rest.len], rest);
        self.finished.shrinkRetainingCapacity(rest.len);
        self.base = range.to;
    }
};

fn isLive(entry: TranscriptEntry) bool {
    return switch (entry) {
        .raw_bytes => |raw| raw.lifecycle_pinned,
        .semantic_notice => |value| value.pending_replacement,
        else => false,
    };
}

const TurnEnd = enum { summary, cancellation };

fn turnEnd(entry: TranscriptEntry) ?TurnEnd {
    return switch (entry) {
        .raw_bytes => |raw| switch (raw.class) {
            .turn_summary => .summary,
            .turn_cancellation => .cancellation,
            else => null,
        },
        else => null,
    };
}

fn trace(event: core.Event, effect: ?core.Effect) void {
    var event_buf: [96]u8 = undefined;
    var effect_buf: [96]u8 = undefined;
    debug_trace.logf("transcript_window", "step event={s} effect={s}", .{
        describeEvent(&event_buf, event),
        if (effect) |value| describeEffect(&effect_buf, value) else "none",
    });
}

fn traceRejected(event: core.Event, why: core.Rejection) void {
    var event_buf: [96]u8 = undefined;
    debug_trace.logf("transcript_window", "rejected event={s} why={s}", .{ describeEvent(&event_buf, event), @tagName(why) });
}

fn describeEvent(buf: []u8, event: core.Event) []const u8 {
    return switch (event) {
        .block_opened, .block_changed, .block_finished => |id| std.mem.print(buf, "{s}:{d}", .{ @tagName(event), id }) catch @tagName(event),
        .saved_through => |seq| std.mem.print(buf, "saved_through:{d}", .{seq}) catch "saved_through",
        .resumed => |from| std.mem.print(buf, "resumed:{d}:{d}:{d}", .{ from.cycle, from.cycle_first, from.next_seq }) catch "resumed",
        else => @tagName(event),
    };
}

fn describeEffect(buf: []u8, effect: core.Effect) []const u8 {
    return switch (effect) {
        .drop, .reprint_slice, .ctrlo_show => |range| std.mem.print(buf, "{s}:{d}:{d}", .{ @tagName(effect), range.from, range.to }) catch @tagName(effect),
        .paint_final => |seq| std.mem.print(buf, "paint_final:{d}", .{seq}) catch "paint_final",
        else => @tagName(effect),
    };
}

const testing = std.testing;
