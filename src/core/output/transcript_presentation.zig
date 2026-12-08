const std = @import("std");
const builtin = @import("builtin");

pub const Event = enum {
    toggle,
    left,
    right,
};

pub const Depth = enum {
    inline_mode,
    full,

    pub fn transition(self: Depth, event: Event) Depth {
        return switch (event) {
            .toggle => if (self == .inline_mode) .full else .inline_mode,
            .left, .right => if (self.active()) .full else .inline_mode,
        };
    }

    pub fn active(self: Depth) bool {
        return self != .inline_mode;
    }
};

pub const ScrollDirection = enum {
    up,
    down,
};

pub const CommandLineBookmark = struct {
    owner_entry_id: u32,
    record_ordinal: u32,
};

pub const ItemRow = struct {
    entry_id: u32,
    row: u32,
    command_line: ?CommandLineBookmark = null,
};

pub const Snapshot = struct {
    depth: Depth,
    scroll_rows: u32,
    follow_tail: bool,
    anchor_entry_id: ?u32,
    anchor_pending: bool,
    bookmark_entry_id: ?u32,
    bookmark_command_line: ?CommandLineBookmark,
    bookmark_intra_row: u32,
    bookmark_pending: bool,
    projection_cols: ?u16,
};

pub const OffsetSelection = struct {
    state: State,
    offset: u32,
};

pub const State = struct {
    depth: Depth = .inline_mode,
    scroll_rows: u32 = 0,
    follow_tail: bool = true,
    anchor_entry_id: ?u32 = null,
    anchor_pending: bool = false,
    bookmark_entry_id: ?u32 = null,
    bookmark_command_line: ?CommandLineBookmark = null,
    bookmark_intra_row: u32 = 0,
    bookmark_pending: bool = false,
    projection_cols: ?u16 = null,

    pub fn with_depth(self: State, requested: Depth) State {
        if (self.depth == requested) return self;

        var next = self;
        next = switch (requested) {
            .inline_mode => next.closed(),
            .full => next.open_full(),
        };
        return next;
    }

    pub fn closed(self: State) State {
        var next = self.reset_viewport().clear_anchor();
        next.depth = .inline_mode;
        return next;
    }

    pub fn clear_anchor(self: State) State {
        var next = self;
        next.anchor_entry_id = null;
        next.anchor_pending = false;
        next.bookmark_entry_id = null;
        next.bookmark_command_line = null;
        next.bookmark_intra_row = 0;
        next.bookmark_pending = false;
        next.projection_cols = null;
        return next;
    }

    pub fn capture_anchor(self: State, entry_id: ?u32) State {
        var next = self;
        next.anchor_entry_id = entry_id;
        next.anchor_pending = entry_id != null;
        return next;
    }

    pub fn retarget_anchor(self: State, entry_id: u32) State {
        var next = self;
        next.anchor_entry_id = entry_id;
        return next;
    }

    pub fn select_page_boundary(self: State, entry_id: u32) State {
        var next = self;
        next.scroll_rows = 0;
        next.follow_tail = false;
        next.anchor_pending = false;
        next.bookmark_entry_id = entry_id;
        next.bookmark_command_line = null;
        next.bookmark_intra_row = 0;
        next.bookmark_pending = true;
        return next;
    }

    pub fn prepare_projection(self: State, cols: u16) State {
        var next = self;
        if (next.projection_cols) |previous_cols| {
            if (previous_cols != cols) next = next.queue_bookmark();
        }
        next.projection_cols = cols;
        return next;
    }

    pub fn defer_full_open(self: State) State {
        var next = self;
        next.bookmark_pending = !next.follow_tail;
        next.bookmark_entry_id = null;
        next.bookmark_command_line = null;
        next.bookmark_intra_row = 0;
        next.depth = .inline_mode;
        return next;
    }

    pub fn scroll(self: State, direction: ScrollDirection, rows: u32) State {
        var next = self;
        next.follow_tail = false;
        next.bookmark_pending = false;
        switch (direction) {
            .up => next.scroll_rows -|= rows,
            .down => next.scroll_rows +|= rows,
        }
        return next;
    }

    pub fn pin_reading_position(self: State, item_rows: []const ItemRow) State {
        if (self.follow_tail or self.bookmark_pending or self.anchor_pending) return self;
        const idx = last_item_index_at_or_before(item_rows, self.scroll_rows) orelse return self;
        const item = item_rows[idx];
        if (item.entry_id == 0) return self;
        var next = self;
        next.bookmark_entry_id = item.entry_id;
        next.bookmark_command_line = item.command_line;
        next.bookmark_intra_row = self.scroll_rows - item.row;
        next.bookmark_pending = true;
        return next;
    }

    pub fn select_visual_offset(
        self: State,
        total_rows: u32,
        visible_rows: u16,
        item_rows: []const ItemRow,
    ) OffsetSelection {
        var next = self;
        const max_offset = total_rows -| visible_rows;
        const offset = if (next.bookmark_pending) blk: {
            next.bookmark_pending = false;
            next.follow_tail = false;
            const item_row = resolve_command_line_row(
                item_rows,
                next.bookmark_command_line,
            ) orelse resolve_bookmark_row(
                item_rows,
                next.bookmark_entry_id,
            ) orelse break :blk @min(next.scroll_rows, max_offset);
            const item_end = next_bookmark_item_row(item_rows, item_row) orelse
                total_rows;
            const max_intra_row = item_end -| item_row -| 1;
            break :blk @min(
                item_row +| @min(next.bookmark_intra_row, max_intra_row),
                max_offset,
            );
        } else if (pending_anchor_row(next, item_rows)) |anchor_row| blk: {
            next.anchor_pending = false;
            next.follow_tail = false;
            break :blk @min(anchor_row, max_offset);
        } else if (next.follow_tail)
            max_offset
        else
            @min(next.scroll_rows, max_offset);

        next.scroll_rows = offset;
        next.follow_tail = offset == max_offset;
        next = next.refresh_bookmark(item_rows, offset);
        return .{ .state = next, .offset = offset };
    }

    pub fn snapshot(self: State) Snapshot {
        return .{
            .depth = self.depth,
            .scroll_rows = self.scroll_rows,
            .follow_tail = self.follow_tail,
            .anchor_entry_id = self.anchor_entry_id,
            .anchor_pending = self.anchor_pending,
            .bookmark_entry_id = self.bookmark_entry_id,
            .bookmark_command_line = self.bookmark_command_line,
            .bookmark_intra_row = self.bookmark_intra_row,
            .bookmark_pending = self.bookmark_pending,
            .projection_cols = self.projection_cols,
        };
    }

    pub fn from_snapshot(saved: Snapshot) State {
        return .{
            .depth = saved.depth,
            .scroll_rows = saved.scroll_rows,
            .follow_tail = saved.follow_tail,
            .anchor_entry_id = saved.anchor_entry_id,
            .anchor_pending = saved.anchor_pending,
            .bookmark_entry_id = saved.bookmark_entry_id,
            .bookmark_command_line = saved.bookmark_command_line,
            .bookmark_intra_row = saved.bookmark_intra_row,
            .bookmark_pending = saved.bookmark_pending,
            .projection_cols = saved.projection_cols,
        };
    }

    fn open_full(self: State) State {
        var next = if (self.bookmark_pending) self else self.reset_viewport();
        next.depth = .full;
        next.anchor_pending = false;
        return next;
    }

    fn reset_viewport(self: State) State {
        var next = self;
        next.scroll_rows = 0;
        next.follow_tail = true;
        return next;
    }

    fn queue_bookmark(self: State) State {
        var next = self;
        next.bookmark_pending = !next.follow_tail and (next.bookmark_entry_id != null or next.bookmark_command_line != null);
        return next;
    }

    fn refresh_bookmark(
        self: State,
        item_rows: []const ItemRow,
        offset: u32,
    ) State {
        var selected: ?ItemRow = null;
        if (last_item_index_at_or_before(item_rows, offset)) |start_idx| {
            var idx = start_idx + 1;
            while (idx > 0) {
                idx -= 1;
                if (item_rows[idx].entry_id != 0) {
                    selected = item_rows[idx];
                    break;
                }
            }
        }
        const item = selected orelse if (item_rows.len > 0)
            item_rows[0]
        else
            return self;
        var next = self;
        next.bookmark_entry_id = item.entry_id;
        next.bookmark_command_line = item.command_line;
        next.bookmark_intra_row = offset -| item.row;
        return next;
    }
};

fn last_item_index_at_or_before(item_rows: []const ItemRow, row: u32) ?usize {
    if (item_rows.len == 0 or item_rows[0].row > row) return null;
    var lo: usize = 0;
    var hi: usize = item_rows.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (item_rows[mid].row <= row) {
            lo = mid + 1;
        } else {
            hi = mid;
        }
    }
    return lo - 1;
}

fn resolve_command_line_row(
    item_rows: []const ItemRow,
    command_line: ?CommandLineBookmark,
) ?u32 {
    const target = command_line orelse return null;
    var preceding: ?ItemRow = null;
    for (item_rows) |item| {
        const candidate = item.command_line orelse continue;
        if (candidate.owner_entry_id != target.owner_entry_id) continue;
        if (candidate.record_ordinal == target.record_ordinal) return item.row;
        if (candidate.record_ordinal < target.record_ordinal) {
            if (preceding == null or candidate.record_ordinal > preceding.?.command_line.?.record_ordinal) {
                preceding = item;
            }
        }
    }
    return if (preceding) |item| item.row else null;
}

fn pending_anchor_row(state: State, item_rows: []const ItemRow) ?u32 {
    if (!state.anchor_pending) return null;
    return resolve_bookmark_row(item_rows, state.anchor_entry_id);
}

var resolve_bookmark_row_calls_in_test: if (builtin.is_test) std.atomic.Value(usize) else void =
    if (builtin.is_test) .init(0) else {};

fn resolve_bookmark_row(item_rows: []const ItemRow, entry_id: ?u32) ?u32 {
    if (builtin.is_test) _ = resolve_bookmark_row_calls_in_test.fetchAdd(1, .monotonic);
    const target = entry_id orelse return null;
    var preceding: ?ItemRow = null;
    var following: ?ItemRow = null;
    for (item_rows) |item| {
        if (item.entry_id == target) return item.row;
        if (item.entry_id < target) {
            if (preceding == null or item.entry_id > preceding.?.entry_id) {
                preceding = item;
            }
        } else if (following == null or item.entry_id < following.?.entry_id) {
            following = item;
        }
    }
    return if (preceding) |item|
        item.row
    else if (following) |item|
        item.row
    else
        null;
}

fn next_bookmark_item_row(item_rows: []const ItemRow, current_row: u32) ?u32 {
    var lo: usize = 0;
    var hi: usize = item_rows.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (item_rows[mid].row <= current_row) {
            lo = mid + 1;
        } else {
            hi = mid;
        }
    }
    return if (lo < item_rows.len) item_rows[lo].row else null;
}
