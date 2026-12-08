const std = @import("std");
const builtin = @import("builtin");
const display_width = @import("../shared/display_width.zig");
const contracts = @import("contracts.zig");

const Allocator = std.mem.Allocator;

pub const checkpoint_schema_revision: u16 = checkpoint_escape_intermediate_revision;
const checkpoint_legacy_revision: u16 = 1;
const checkpoint_last_column_revision: u16 = 3;
const checkpoint_escape_intermediate_revision: u16 = 4;
const checkpoint_magic = "FXTE";

pub fn supportsCheckpointRevision(revision: u16) bool {
    return revision >= checkpoint_legacy_revision and revision <= checkpoint_schema_revision;
}
pub const max_reply_effects: usize = 16;
pub const max_reply_effect_bytes: usize = 256;
pub const max_reply_effect_total_bytes: usize = 4096;
const max_csi_params: usize = 16;
const max_csi_intermediates: usize = 2;
const max_string_bytes: usize = 4096;
const max_sync_bytes: usize = 1024 * 1024;
const max_pool_entries: usize = 65_535;
const hyperlink_compact_interval: usize = 256;
const max_hyperlink_pool_bytes: usize = 4 * 1024 * 1024;
const max_combining_pool_bytes: usize = 4 * 1024 * 1024;

pub const FeedMode = enum {
    native_live,
    tmux_live,
    journal_replay,
};

pub const ProtocolReply = struct {
    bytes: []u8,
};

pub const FeedResult = struct {
    stats: FeedStats = .{},
    replies: std.ArrayList(ProtocolReply) = .empty,
    reply_bytes: usize = 0,

    pub fn deinit(self: *FeedResult, alloc: Allocator) void {
        for (self.replies.items) |reply| alloc.free(reply.bytes);
        self.replies.deinit(alloc);
        self.* = undefined;
    }
};

pub const Color = union(enum) {
    default,
    indexed: u8,
    rgb: struct { r: u8, g: u8, b: u8 },

    pub fn eql(a: Color, b: Color) bool {
        return switch (a) {
            .default => b == .default,
            .indexed => |ai| switch (b) {
                .indexed => |bi| ai == bi,
                else => false,
            },
            .rgb => |ar| switch (b) {
                .rgb => |br| ar.r == br.r and ar.g == br.g and ar.b == br.b,
                else => false,
            },
        };
    }
};

pub const StyleFlags = packed struct(u8) {
    bold: bool = false,
    dim: bool = false,
    italic: bool = false,
    underline: bool = false,
    reverse: bool = false,
    strike: bool = false,
    _pad: u2 = 0,

    pub fn eql(a: StyleFlags, b: StyleFlags) bool {
        return @as(u8, @bitCast(a)) == @as(u8, @bitCast(b));
    }
};

pub const Style = struct {
    fg: Color = .default,
    bg: Color = .default,
    flags: StyleFlags = .{},
    hyperlink_id: u32 = 0,

    pub fn eql(a: Style, b: Style) bool {
        return a.fg.eql(b.fg) and a.bg.eql(b.bg) and a.flags.eql(b.flags) and a.hyperlink_id == b.hyperlink_id;
    }
};

pub const HyperlinkResource = struct {
    uri: []u8,
    params: []const u8,

    pub fn init(alloc: Allocator, uri: []const u8, params: []const u8) !HyperlinkResource {
        const owned_uri = try alloc.dupe(u8, uri);
        errdefer alloc.free(owned_uri);
        const owned_params: []const u8 = if (params.len > 0) try alloc.dupe(u8, params) else &.{};
        return .{ .uri = owned_uri, .params = owned_params };
    }

    pub fn clone(self: HyperlinkResource, alloc: Allocator) !HyperlinkResource {
        return init(alloc, self.uri, self.params);
    }

    pub fn deinit(self: HyperlinkResource, alloc: Allocator) void {
        alloc.free(self.uri);
        if (self.params.len > 0) alloc.free(self.params);
    }

    pub fn eql(self: HyperlinkResource, uri: []const u8, params: []const u8) bool {
        return std.mem.eql(u8, self.uri, uri) and std.mem.eql(u8, self.params, params);
    }
};

pub const Cell = struct {
    codepoint: u21 = ' ',
    width: u8 = 1,
    combining_suffix_id: u32 = 0,
    style: Style = .{},
};

pub var test_fed_bytes: if (builtin.is_test) usize else void = if (builtin.is_test) 0 else {};

pub const FeedStats = struct {
    max_row_touched: u16 = 0,
    scrolled: bool = false,
    scroll_rows: u16 = 0,

    fn touchRow(self: *FeedStats, row: u16) void {
        self.max_row_touched = @max(self.max_row_touched, row);
    }
};

const State = enum {
    normal,
    escape,
    csi,
    osc,
    dcs,
    escape_intermediate,
};

const SavedCursor = struct {
    row: u16,
    col: u16,
    pending_wrap: bool,
    style: Style,
    origin_mode: bool,
};

const SavedScreen = struct {
    rows: u16,
    cols: u16,
    cells: []Cell,
    row_origin: u16,
    cursor_row: u16,
    cursor_col: u16,
    autowrap: bool,
    pending_wrap: bool,
    cursor_visible: bool,
    cursor_shape: contracts.CursorShape,
    cursor_blinking: bool,
    current_style: Style,
    active_hyperlink_params: []const u8,
    last_printable_idx: ?usize,
    scroll_top: u16,
    scroll_bottom: u16,
    origin_mode: bool,
    insert_mode: bool,
    saved_cursor: ?SavedCursor,

    fn capture(grid: Grid) SavedScreen {
        return .{
            .rows = grid.rows,
            .cols = grid.cols,
            .cells = grid.cells,
            .row_origin = grid.row_origin,
            .cursor_row = grid.cursor_row,
            .cursor_col = grid.cursor_col,
            .autowrap = grid.autowrap,
            .pending_wrap = grid.pending_wrap,
            .cursor_visible = grid.cursor_visible,
            .cursor_shape = grid.cursor_shape,
            .cursor_blinking = grid.cursor_blinking,
            .current_style = grid.current_style,
            .active_hyperlink_params = grid.active_hyperlink_params,
            .last_printable_idx = grid.last_printable_idx,
            .scroll_top = grid.scroll_top,
            .scroll_bottom = grid.scroll_bottom,
            .origin_mode = grid.origin_mode,
            .insert_mode = grid.insert_mode,
            .saved_cursor = grid.saved_cursor,
        };
    }

    fn restoreTo(saved: SavedScreen, grid: *Grid) void {
        grid.rows = saved.rows;
        grid.cols = saved.cols;
        grid.cells = saved.cells;
        grid.row_origin = saved.row_origin;
        grid.cursor_row = saved.cursor_row;
        grid.cursor_col = saved.cursor_col;
        grid.autowrap = saved.autowrap;
        grid.pending_wrap = saved.pending_wrap;
        grid.cursor_shape = saved.cursor_shape;
        grid.cursor_blinking = saved.cursor_blinking;
        grid.current_style = saved.current_style;
        grid.active_hyperlink_params = saved.active_hyperlink_params;
        grid.last_printable_idx = saved.last_printable_idx;
        grid.last_column_write = null;
        grid.scroll_top = saved.scroll_top;
        grid.scroll_bottom = saved.scroll_bottom;
        grid.origin_mode = saved.origin_mode;
        grid.insert_mode = saved.insert_mode;
        grid.saved_cursor = saved.saved_cursor;
    }

    fn dupe(saved: SavedScreen, alloc: Allocator) !SavedScreen {
        var copy = saved;
        copy.cells = try alloc.dupe(Cell, saved.cells);
        errdefer alloc.free(copy.cells);
        copy.active_hyperlink_params = if (saved.active_hyperlink_params.len > 0)
            try alloc.dupe(u8, saved.active_hyperlink_params)
        else
            &.{};
        return copy;
    }
};

inline fn failGrid(err: anytype) @TypeOf(err)!Grid {
    return @errorCast(failGridDynamic(err));
}

noinline fn failGridDynamic(err: anyerror) anyerror!Grid {
    return err;
}

const PrintError = Allocator.Error || error{CombiningPoolCapacityExceeded};

const LastColumnWrite = struct {
    idx: usize,
    replaced: [2]Cell,
};

pub const Grid = struct {
    alloc: Allocator,
    rows: u16,
    cols: u16,
    cells: []Cell,
    row_origin: u16 = 0,
    cursor_row: u16 = 1,
    cursor_col: u16 = 1,
    autowrap: bool = true,
    pending_wrap: bool = false,
    cursor_visible: bool = true,
    cursor_shape: contracts.CursorShape = .block,
    cursor_blinking: bool = true,
    default_foreground: ?u24 = null,
    scroll_top: u16,
    scroll_bottom: u16,
    origin_mode: bool = false,
    insert_mode: bool = false,
    bracketed_paste: bool = false,
    mouse_modes: u16 = 0,
    focus_tracking: bool = false,
    application_cursor_keys: bool = false,
    application_keypad: bool = false,
    keyboard_protocol: bool = false,
    tab_stops: []bool,
    sync_active: bool = false,
    sync_buffer: std.ArrayList(u8) = .empty,
    defer_sync_updates: bool = true,
    current_style: Style = .{},

    state: State = .normal,
    csi_params: [max_csi_params]u16 = @splat(0),
    csi_param_count: u8 = 0,
    csi_has_digit: bool = false,
    csi_private: u8 = 0,
    csi_intermediates: [max_csi_intermediates]u8 = @splat(0),
    csi_intermediate_count: u8 = 0,
    osc_saw_esc: bool = false,
    osc_buffer: std.ArrayList(u8) = .empty,
    dcs_saw_esc: bool = false,
    dcs_buffer: std.ArrayList(u8) = .empty,
    utf8_buffer: [4]u8 = @splat(0),
    utf8_len: u8 = 0,
    utf8_expected: u8 = 0,
    hyperlink_pool: std.ArrayList(HyperlinkResource) = .empty,
    hyperlink_pool_bytes: usize = 0,
    next_hyperlink_compaction_at: usize = hyperlink_compact_interval,
    combining_suffix_pool: std.ArrayList([]u8) = .empty,
    combining_pool_bytes: usize = 0,
    active_hyperlink_params: []const u8 = &.{},
    saved_normal_screen: ?SavedScreen = null,
    saved_cursor: ?SavedCursor = null,
    last_printable_idx: ?usize = null,
    last_column_write: ?LastColumnWrite = null,
    feed_stats: ?*FeedStats = null,
    feed_mode: FeedMode = .journal_replay,
    feed_result: ?*FeedResult = null,

    pub fn init(alloc: Allocator, cols: u16, rows: u16) !Grid {
        if (cols == 0 or rows == 0) return failGrid(error.InvalidGridSize);
        const cell_count = std.math.mul(
            usize,
            @intCast(cols),
            @intCast(rows),
        ) catch return failGrid(error.InvalidGridSize);
        if (cell_count > contracts.max_render_cells) {
            return failGrid(error.InvalidGridSize);
        }
        const cells = try alloc.alloc(Cell, cell_count);
        errdefer alloc.free(cells);
        @memset(cells, .{});
        const tab_stops = try alloc.alloc(bool, cols);
        initializeTabStops(tab_stops);
        return .{
            .alloc = alloc,
            .rows = rows,
            .cols = cols,
            .cells = cells,
            .scroll_top = 1,
            .scroll_bottom = rows,
            .tab_stops = tab_stops,
        };
    }

    pub fn deinit(self: *Grid) void {
        if (self.saved_normal_screen) |saved| {
            self.alloc.free(saved.cells);
            if (saved.active_hyperlink_params.len > 0) {
                self.alloc.free(saved.active_hyperlink_params);
            }
        }
        self.alloc.free(self.cells);
        self.sync_buffer.deinit(self.alloc);
        self.osc_buffer.deinit(self.alloc);
        self.dcs_buffer.deinit(self.alloc);
        self.alloc.free(self.tab_stops);
        for (self.hyperlink_pool.items) |link| link.deinit(self.alloc);
        self.hyperlink_pool.deinit(self.alloc);
        for (self.combining_suffix_pool.items) |suffix| self.alloc.free(suffix);
        self.combining_suffix_pool.deinit(self.alloc);
        if (self.active_hyperlink_params.len > 0) {
            self.alloc.free(self.active_hyperlink_params);
        }
    }

    pub fn resize(self: *Grid, cols: u16, rows: u16) !void {
        if (cols == 0 or rows == 0) return error.InvalidGridSize;
        if (cols == self.cols and rows == self.rows) return;

        const cell_count = std.math.mul(
            usize,
            @intCast(cols),
            @intCast(rows),
        ) catch return error.InvalidGridSize;
        if (cell_count > contracts.max_render_cells) {
            return error.InvalidGridSize;
        }

        const new_cells = try self.resizedCells(
            self.cells,
            self.cols,
            self.rows,
            self.row_origin,
            cols,
            rows,
        );
        errdefer self.alloc.free(new_cells);
        const normal_cells = if (self.saved_normal_screen) |saved|
            try self.resizedCells(
                saved.cells,
                saved.cols,
                saved.rows,
                saved.row_origin,
                cols,
                rows,
            )
        else
            null;
        errdefer if (normal_cells) |cells| self.alloc.free(cells);
        const new_tab_stops = try self.resizedTabStops(cols);
        errdefer self.alloc.free(new_tab_stops);

        self.alloc.free(self.cells);
        self.alloc.free(self.tab_stops);
        self.cells = new_cells;
        self.tab_stops = new_tab_stops;
        self.cols = cols;
        self.rows = rows;
        self.row_origin = 0;
        if (self.cursor_row > rows) self.cursor_row = rows;
        if (self.cursor_col > cols) self.cursor_col = cols;
        self.last_printable_idx = null;
        self.scroll_top = 1;
        self.scroll_bottom = rows;
        self.origin_mode = false;

        if (self.saved_normal_screen) |*saved| {
            self.alloc.free(saved.cells);
            saved.cells = normal_cells.?;
            saved.rows = rows;
            saved.cols = cols;
            saved.row_origin = 0;
            if (saved.cursor_row > rows) saved.cursor_row = rows;
            if (saved.cursor_col > cols) saved.cursor_col = cols;
            saved.last_printable_idx = null;
            saved.scroll_top = 1;
            saved.scroll_bottom = rows;
            saved.origin_mode = false;
        }
    }

    fn resizedTabStops(self: Grid, cols: u16) ![]bool {
        const stops = try self.alloc.alloc(bool, cols);
        initializeTabStops(stops);
        @memcpy(stops[0..@min(stops.len, self.tab_stops.len)], self.tab_stops[0..@min(stops.len, self.tab_stops.len)]);
        return stops;
    }

    fn resizedCells(
        self: *Grid,
        source: []const Cell,
        source_cols: u16,
        source_rows: u16,
        source_row_origin: u16,
        cols: u16,
        rows: u16,
    ) ![]Cell {
        const cells = try self.alloc.alloc(Cell, @as(usize, cols) * @as(usize, rows));
        errdefer self.alloc.free(cells);
        @memset(cells, .{});

        const copy_rows = @min(source_rows, rows);
        const copy_cols = @min(source_cols, cols);
        var row: u16 = 0;
        while (row < copy_rows) : (row += 1) {
            const source_physical_row = physicalRowIndex(
                source_row_origin,
                row,
                source_rows,
            );
            const src_base: usize = source_physical_row * @as(usize, source_cols);
            const dst_base: usize = @as(usize, row) * @as(usize, cols);
            @memcpy(cells[dst_base .. dst_base + copy_cols], source[src_base .. src_base + copy_cols]);
        }
        repairWideCells(cells, cols, rows);
        return cells;
    }

    fn rowBase(self: Grid, row: u16) usize {
        std.debug.assert(row >= 1 and row <= self.rows);
        const physical_row = physicalRowIndex(
            self.row_origin,
            row - 1,
            self.rows,
        );
        return physical_row * @as(usize, self.cols);
    }

    fn cellIndex(self: Grid, row: u16, col: u16) usize {
        std.debug.assert(col >= 1 and col <= self.cols);
        return self.rowBase(row) + @as(usize, col) - 1;
    }

    fn physicalIndexForLogicalOffset(self: Grid, offset: usize) usize {
        std.debug.assert(offset < self.cells.len);
        const cols: usize = self.cols;
        const logical_row: u16 = @intCast(offset / cols);
        const col = offset % cols;
        const physical_row = physicalRowIndex(
            self.row_origin,
            logical_row,
            self.rows,
        );
        return physical_row * cols + col;
    }

    pub fn feed(self: *Grid, bytes: []const u8) !void {
        var result = try self.feedMode(bytes, .journal_replay);
        result.deinit(self.alloc);
    }

    pub fn feedMode(self: *Grid, bytes: []const u8, mode: FeedMode) !FeedResult {
        var result = FeedResult{};
        errdefer result.deinit(self.alloc);
        const previous_stats = self.feed_stats;
        const previous_mode = self.feed_mode;
        const previous_result = self.feed_result;
        self.feed_stats = &result.stats;
        self.feed_mode = mode;
        self.feed_result = &result;
        defer {
            self.feed_stats = previous_stats;
            self.feed_mode = previous_mode;
            self.feed_result = previous_result;
        }
        try self.feedBytes(bytes);
        return result;
    }

    fn feedBytes(self: *Grid, bytes: []const u8) !void {
        if (builtin.is_test) test_fed_bytes += bytes.len;
        var remaining: []const u8 = bytes;
        while (remaining.len > 0) {
            if (!self.defer_sync_updates or !self.sync_active) {
                const consumed = try self.feedDirect(
                    remaining,
                    self.defer_sync_updates,
                );
                remaining = remaining[consumed..];
                if (consumed == 0) return error.InvalidParserState;
                if (!self.defer_sync_updates or !self.sync_active) continue;
                if (remaining.len == 0) break;
            }

            const reset = "\x1b[?2026l";
            if (self.sync_buffer.items.len >= max_sync_bytes) {
                return error.SynchronizedUpdateTooLarge;
            }
            try self.sync_buffer.append(self.alloc, remaining[0]);
            remaining = remaining[1..];
            if (!std.mem.endsWith(u8, self.sync_buffer.items, reset)) {
                continue;
            }

            self.sync_buffer.shrinkRetainingCapacity(
                self.sync_buffer.items.len - reset.len,
            );
            {
                const buffered = try self.alloc.dupe(u8, self.sync_buffer.items);
                defer self.alloc.free(buffered);
                self.sync_buffer.clearRetainingCapacity();
                self.sync_active = false;
                const consumed = try self.feedDirect(buffered, false);
                if (consumed != buffered.len) return error.InvalidParserState;
            }
        }
    }

    pub fn feedWithStats(self: *Grid, bytes: []const u8, stats: *FeedStats) !void {
        const previous_stats = self.feed_stats;
        const previous_mode = self.feed_mode;
        const previous_result = self.feed_result;
        self.feed_stats = stats;
        self.feed_mode = .journal_replay;
        self.feed_result = null;
        defer {
            self.feed_stats = previous_stats;
            self.feed_mode = previous_mode;
            self.feed_result = previous_result;
        }
        try self.feedBytes(bytes);
    }

    fn feedDirect(
        self: *Grid,
        bytes: []const u8,
        stop_on_sync_start: bool,
    ) !usize {
        var i: usize = 0;
        while (i < bytes.len) {
            const b = bytes[i];
            if (b == 0x18 or b == 0x1a) {
                if (self.utf8_len != 0) try self.writePendingUtf8();
                self.cancelControlSequence();
                i += 1;
                continue;
            }
            switch (self.state) {
                .normal => {
                    if (self.utf8_len != 0) {
                        const consumed = try self.completePendingUtf8(bytes[i..]);
                        i += consumed;
                        continue;
                    }
                    if (b == 0x1b) {
                        self.last_printable_idx = null;
                        self.state = .escape;
                        i += 1;
                        continue;
                    }
                    const expected = std.unicode.utf8ByteSequenceLength(b) catch 1;
                    if (expected > 1 and i + expected > bytes.len and allUtf8Continuations(bytes[i + 1 ..])) {
                        const tail = bytes[i..];
                        @memcpy(self.utf8_buffer[0..tail.len], tail);
                        self.utf8_len = @intCast(tail.len);
                        self.utf8_expected = expected;
                        return bytes.len;
                    }
                    i += try self.writeByte(bytes, i);
                },
                .escape => {
                    try self.dispatchEscape(b);
                    i += 1;
                },
                .escape_intermediate => {
                    if (display_width.isEscapeIntermediate(b)) {
                        i += 1;
                        continue;
                    }
                    self.state = .normal;
                    if (display_width.isEscapeFinal(b)) i += 1;
                },
                .csi => {
                    if ((b == '?' or b == '>' or b == '<' or b == '=') and
                        self.csi_param_count == 0 and
                        !self.csi_has_digit and
                        self.csi_intermediate_count == 0)
                    {
                        if (self.csi_private == 0) self.csi_private = b;
                        i += 1;
                        continue;
                    }
                    if (b >= '0' and b <= '9') {
                        const slot = &self.csi_params[self.csi_param_count];
                        slot.* = slot.* *| 10 +| @as(u16, b - '0');
                        self.csi_has_digit = true;
                        i += 1;
                        continue;
                    }
                    if (b == ';' or b == ':') {
                        if (self.csi_param_count + 1 >= self.csi_params.len) {
                            return error.TooManyCsiParameters;
                        }
                        self.csi_param_count += 1;
                        self.csi_has_digit = false;
                        i += 1;
                        continue;
                    }
                    if (b >= 0x20 and b <= 0x2f) {
                        if (self.csi_intermediate_count >= self.csi_intermediates.len) {
                            return error.TooManyCsiIntermediates;
                        }
                        self.csi_intermediates[self.csi_intermediate_count] = b;
                        self.csi_intermediate_count += 1;
                        i += 1;
                        continue;
                    }
                    if (b < 0x40 or b > 0x7e) {
                        self.cancelControlSequence();
                        i += 1;
                        continue;
                    }
                    if (self.csi_has_digit or self.csi_param_count > 0) {
                        self.csi_param_count += 1;
                    }
                    try self.dispatchCsi(b);
                    self.state = .normal;
                    i += 1;
                    if (stop_on_sync_start and self.sync_active) return i;
                },
                .osc => {
                    if (b == 0x07) {
                        try self.dispatchOscAndFinish();
                    } else if (b == 0x1b) {
                        self.osc_saw_esc = true;
                    } else if (self.osc_saw_esc and b == '\\') {
                        try self.dispatchOscAndFinish();
                    } else {
                        if (self.osc_saw_esc) {
                            try appendBounded(&self.osc_buffer, self.alloc, 0x1b, max_string_bytes);
                            self.osc_saw_esc = false;
                        }
                        try appendBounded(&self.osc_buffer, self.alloc, b, max_string_bytes);
                    }
                    i += 1;
                },
                .dcs => {
                    if (b == 0x1b) {
                        self.dcs_saw_esc = true;
                    } else if (self.dcs_saw_esc and b == '\\') {
                        try self.dispatchDcsAndFinish();
                    } else {
                        if (self.dcs_saw_esc) {
                            try appendBounded(&self.dcs_buffer, self.alloc, 0x1b, max_string_bytes);
                            self.dcs_saw_esc = false;
                        }
                        try appendBounded(&self.dcs_buffer, self.alloc, b, max_string_bytes);
                    }
                    i += 1;
                },
            }
        }
        return i;
    }

    fn dispatchEscape(self: *Grid, byte: u8) !void {
        switch (byte) {
            '[' => {
                self.resetCsi();
                self.state = .csi;
            },
            ']' => {
                self.osc_saw_esc = false;
                self.osc_buffer.clearRetainingCapacity();
                self.state = .osc;
            },
            'P' => {
                self.dcs_saw_esc = false;
                self.dcs_buffer.clearRetainingCapacity();
                self.state = .dcs;
            },
            '7' => {
                self.saveCursor();
                self.state = .normal;
            },
            '8' => {
                self.restoreCursor();
                self.state = .normal;
            },
            'D' => {
                self.pending_wrap = false;
                self.advanceRowOrScroll();
                self.state = .normal;
            },
            'E' => {
                self.pending_wrap = false;
                self.cursor_col = 1;
                self.advanceRowOrScroll();
                self.state = .normal;
            },
            'M' => {
                self.pending_wrap = false;
                self.reverseIndex();
                self.state = .normal;
            },
            'H' => {
                self.tab_stops[self.cursor_col - 1] = true;
                self.state = .normal;
            },
            '=' => {
                self.application_keypad = true;
                self.state = .normal;
            },
            '>' => {
                self.application_keypad = false;
                self.state = .normal;
            },
            'c' => {
                self.resetTerminal();
                self.state = .normal;
            },
            '\\' => self.state = .normal,
            else => self.state = if (display_width.isEscapeIntermediate(byte))
                .escape_intermediate
            else
                .normal,
        }
    }

    fn resetCsi(self: *Grid) void {
        self.csi_params = @as([max_csi_params]u16, @splat(0));
        self.csi_param_count = 0;
        self.csi_has_digit = false;
        self.csi_private = 0;
        self.csi_intermediates = @as([max_csi_intermediates]u8, @splat(0));
        self.csi_intermediate_count = 0;
    }

    fn completePendingUtf8(self: *Grid, bytes: []const u8) !usize {
        if (bytes.len == 0) return 0;
        const needed = self.utf8_expected - self.utf8_len;
        var count: usize = 0;
        while (count < @min(bytes.len, needed) and bytes[count] & 0xc0 == 0x80) count += 1;
        @memcpy(
            self.utf8_buffer[self.utf8_len .. self.utf8_len + count],
            bytes[0..count],
        );
        self.utf8_len += @intCast(count);
        if (self.utf8_len == self.utf8_expected or count < bytes.len) try self.writePendingUtf8();
        return count;
    }

    fn writePendingUtf8(self: *Grid) !void {
        var pending: @TypeOf(self.utf8_buffer) = undefined;
        const len = self.utf8_len;
        @memcpy(pending[0..len], self.utf8_buffer[0..len]);
        self.utf8_len = 0;
        self.utf8_expected = 0;
        var index: usize = 0;
        while (index < len) index += try self.writeByte(pending[0..len], index);
    }

    fn dispatchDcsAndFinish(self: *Grid) !void {
        defer self.cancelControlSequence();
        const payload = self.dcs_buffer.items;
        if (!std.mem.startsWith(u8, payload, "$q")) return;
        const query = payload[2..];
        if (std.mem.eql(u8, query, "m")) {
            try self.appendReply("\x1bP1$r0m\x1b\\");
        } else if (std.mem.eql(u8, query, "r")) {
            var buffer: [64]u8 = undefined;
            const reply = try std.mem.print(
                &buffer,
                "\x1bP1$r{d};{d}r\x1b\\",
                .{ self.scroll_top, self.scroll_bottom },
            );
            try self.appendReply(reply);
        } else {
            try self.appendReply("\x1bP0$r\x1b\\");
        }
    }

    fn appendReply(self: *Grid, bytes: []const u8) !void {
        if (self.feed_mode != .native_live) return;
        const result = self.feed_result orelse return error.InvalidFeedMode;
        if (bytes.len == 0 or bytes.len > max_reply_effect_bytes or
            result.replies.items.len >= max_reply_effects or
            result.reply_bytes > max_reply_effect_total_bytes - bytes.len)
        {
            return error.ReplyEffectCapacityExceeded;
        }
        const owned = try self.alloc.dupe(u8, bytes);
        errdefer self.alloc.free(owned);
        try result.replies.append(self.alloc, .{ .bytes = owned });
        result.reply_bytes += bytes.len;
    }

    fn cancelControlSequence(self: *Grid) void {
        self.state = .normal;
        self.resetCsi();
        self.osc_saw_esc = false;
        self.osc_buffer.clearRetainingCapacity();
        self.dcs_saw_esc = false;
        self.dcs_buffer.clearRetainingCapacity();
    }

    fn dispatchOscAndFinish(self: *Grid) !void {
        defer self.cancelControlSequence();
        try self.dispatchOsc();
    }

    fn dispatchOsc(self: *Grid) !void {
        const payload = self.osc_buffer.items;
        if (std.mem.eql(u8, payload, "110")) {
            self.default_foreground = null;
            return;
        }
        if (std.mem.startsWith(u8, payload, "10;")) {
            const spec = payload["10;".len..];
            if (spec.len == 7 and spec[0] == '#') {
                self.default_foreground = std.fmt.parseInt(u24, spec[1..], 16) catch self.default_foreground;
            }
            return;
        }
        if (payload.len < 2 or payload[0] != '8' or payload[1] != ';') return;
        var i: usize = 2;
        while (i < payload.len and payload[i] != ';') : (i += 1) {}
        if (i >= payload.len) return;
        const params = payload[2..i];
        const uri = payload[i + 1 ..];
        if (uri.len == 0) {
            self.clearActiveHyperlink();
            return;
        }

        for (self.hyperlink_pool.items, 0..) |existing, idx| {
            if (existing.eql(uri, params)) {
                const active_params: []const u8 = if (params.len > 0)
                    try self.alloc.dupe(u8, params)
                else
                    &.{};
                self.replaceActiveHyperlinkParams(active_params);
                self.current_style.hyperlink_id = @intCast(idx + 1);
                return;
            }
        }
        const entry_bytes = uri.len + params.len;
        if (uri.len > max_string_bytes) return error.HyperlinkPoolCapacityExceeded;
        if (self.hyperlink_pool.items.len >= self.next_hyperlink_compaction_at) {
            try self.compactHyperlinkPool();
            self.next_hyperlink_compaction_at = @min(max_pool_entries, self.hyperlink_pool.items.len + hyperlink_compact_interval);
        }
        if (self.hyperlink_pool.items.len >= max_pool_entries or
            entry_bytes > max_hyperlink_pool_bytes -| self.hyperlink_pool_bytes)
        {
            try self.compactHyperlinkPool();
            self.next_hyperlink_compaction_at = @min(max_pool_entries, self.hyperlink_pool.items.len + hyperlink_compact_interval);
            if (self.hyperlink_pool.items.len >= max_pool_entries or
                entry_bytes > max_hyperlink_pool_bytes -| self.hyperlink_pool_bytes)
            {
                return error.HyperlinkPoolCapacityExceeded;
            }
        }
        const link = try HyperlinkResource.init(self.alloc, uri, params);
        errdefer link.deinit(self.alloc);
        const active_params: []const u8 = if (params.len > 0)
            try self.alloc.dupe(u8, params)
        else
            &.{};
        errdefer if (active_params.len > 0) self.alloc.free(active_params);
        try self.hyperlink_pool.ensureUnusedCapacity(self.alloc, 1);
        self.hyperlink_pool.appendAssumeCapacity(link);
        self.hyperlink_pool_bytes += entry_bytes;
        self.replaceActiveHyperlinkParams(active_params);
        self.current_style.hyperlink_id = @intCast(self.hyperlink_pool.items.len);
    }

    fn compactHyperlinkPool(self: *Grid) !void {
        const remap = try self.alloc.alloc(u32, self.hyperlink_pool.items.len + 1);
        defer self.alloc.free(remap);
        @memset(remap, 0);

        self.last_column_write = self.currentLastColumnWrite();
        for (self.cells) |cell| try markHyperlinkId(remap, cell.style.hyperlink_id);
        if (self.last_column_write) |write| {
            for (write.replaced) |cell| try markHyperlinkId(remap, cell.style.hyperlink_id);
        }
        try markHyperlinkId(remap, self.current_style.hyperlink_id);
        if (self.saved_cursor) |cursor| try markHyperlinkId(remap, cursor.style.hyperlink_id);
        if (self.saved_normal_screen) |saved| {
            for (saved.cells) |cell| try markHyperlinkId(remap, cell.style.hyperlink_id);
            try markHyperlinkId(remap, saved.current_style.hyperlink_id);
            if (saved.saved_cursor) |cursor| try markHyperlinkId(remap, cursor.style.hyperlink_id);
        }

        var live_count: usize = 0;
        for (remap[1..]) |referenced| live_count += @intFromBool(referenced != 0);
        if (live_count == self.hyperlink_pool.items.len) return;

        var retained: usize = 0;
        var retained_bytes: usize = 0;
        for (self.hyperlink_pool.items, 0..) |link, index| {
            if (remap[index + 1] == 0) {
                link.deinit(self.alloc);
                continue;
            }
            retained += 1;
            remap[index + 1] = @intCast(retained);
            self.hyperlink_pool.items[retained - 1] = link;
            retained_bytes += link.uri.len + link.params.len;
        }
        self.hyperlink_pool.items.len = retained;
        self.hyperlink_pool_bytes = retained_bytes;

        for (self.cells) |*cell| applyHyperlinkRemap(&cell.style, remap);
        if (self.last_column_write) |*write| {
            for (&write.replaced) |*cell| applyHyperlinkRemap(&cell.style, remap);
        }
        applyHyperlinkRemap(&self.current_style, remap);
        if (self.saved_cursor) |*cursor| applyHyperlinkRemap(&cursor.style, remap);
        if (self.saved_normal_screen) |*saved| {
            for (saved.cells) |*cell| applyHyperlinkRemap(&cell.style, remap);
            applyHyperlinkRemap(&saved.current_style, remap);
            if (saved.saved_cursor) |*cursor| applyHyperlinkRemap(&cursor.style, remap);
        }
    }

    fn clearActiveHyperlink(self: *Grid) void {
        self.replaceActiveHyperlinkParams(&.{});
        self.current_style.hyperlink_id = 0;
    }

    fn replaceActiveHyperlinkParams(self: *Grid, params: []const u8) void {
        if (self.active_hyperlink_params.len > 0) {
            self.alloc.free(self.active_hyperlink_params);
        }
        self.active_hyperlink_params = params;
    }

    pub fn hyperlinkUrl(self: Grid, id: u32) ?[]const u8 {
        if (id == 0) return null;
        if (id - 1 >= self.hyperlink_pool.items.len) return null;
        return self.hyperlink_pool.items[id - 1].uri;
    }

    pub fn hyperlinkParams(self: Grid, id: u32) ?[]const u8 {
        if (id == 0) return null;
        if (id - 1 >= self.hyperlink_pool.items.len) return null;
        return self.hyperlink_pool.items[id - 1].params;
    }

    pub fn combiningSuffix(self: Grid, id: u32) ?[]const u8 {
        if (id == 0) return null;
        if (id - 1 >= self.combining_suffix_pool.items.len) return null;
        return self.combining_suffix_pool.items[id - 1];
    }

    fn appendCombiningSuffix(self: *Grid, cell_idx: usize, bytes: []const u8) !void {
        const existing = self.combiningSuffix(self.cells[cell_idx].combining_suffix_id) orelse &.{};
        const combined_len = std.math.add(usize, existing.len, bytes.len) catch
            return error.CombiningPoolCapacityExceeded;
        for (self.combining_suffix_pool.items, 0..) |candidate, idx| {
            if (candidate.len == combined_len and
                std.mem.startsWith(u8, candidate, existing) and
                std.mem.eql(u8, candidate[existing.len..], bytes))
            {
                self.cells[cell_idx].combining_suffix_id = @intCast(idx + 1);
                return;
            }
        }
        if (combined_len > contracts.max_cell_text_bytes or
            self.combining_suffix_pool.items.len >= max_pool_entries or
            self.combining_pool_bytes > max_combining_pool_bytes - combined_len)
        {
            return error.CombiningPoolCapacityExceeded;
        }

        const combined = try self.alloc.alloc(u8, combined_len);
        errdefer self.alloc.free(combined);
        @memcpy(combined[0..existing.len], existing);
        @memcpy(combined[existing.len..], bytes);
        try self.combining_suffix_pool.append(self.alloc, combined);
        self.combining_pool_bytes += combined.len;
        self.cells[cell_idx].combining_suffix_id = @intCast(self.combining_suffix_pool.items.len);
    }

    pub fn atControlSequenceBoundary(self: Grid) bool {
        return self.appliesNextByteAtOnce() and !self.sync_active;
    }

    pub fn appliesNextByteAtOnce(self: Grid) bool {
        return self.state == .normal and self.utf8_len == 0 and !(self.sync_active and self.defer_sync_updates);
    }

    pub fn restorePresentationBoundary(
        self: *Grid,
        resume_bytes: []const u8,
        cursor_col: u16,
        pending_wrap: bool,
    ) !void {
        std.debug.assert(self.atControlSequenceBoundary());
        try self.feed(resume_bytes);
        if (!self.atControlSequenceBoundary()) return error.InvalidTranscriptTransition;
        self.cursor_col = @min(@max(cursor_col, 1), self.cols);
        self.pending_wrap = pending_wrap;
    }

    pub fn writePresentationResume(self: Grid, out: *std.Io.Writer) !void {
        var presentation = self.current_style;
        const hyperlink_id = presentation.hyperlink_id;
        presentation.hyperlink_id = 0;
        if (!presentation.eql(.{})) try emitSgrTransition(out, presentation);
        if (hyperlink_id != 0) {
            if (self.hyperlinkUrl(hyperlink_id)) |url| {
                try emitHyperlinkOpen(
                    out,
                    self.active_hyperlink_params,
                    url,
                );
            }
        }
    }

    pub fn writePresentationSteady(self: Grid, out: *std.Io.Writer) !void {
        var presentation = self.current_style;
        const hyperlink_id = presentation.hyperlink_id;
        presentation.hyperlink_id = 0;
        if (hyperlink_id != 0) {
            try emitHyperlinkTransition(out, self, hyperlink_id, 0);
        }
        if (!presentation.eql(.{})) try out.writeAll("\x1b[0m");
        if (self.pending_wrap) try out.writeByte('\r');
    }

    pub fn sameVisibleState(self: Grid, other: Grid) bool {
        if (self.rows != other.rows or self.cols != other.cols) return false;
        if (self.cursor_row != other.cursor_row or self.cursor_col != other.cursor_col or
            self.pending_wrap != other.pending_wrap or self.autowrap != other.autowrap or
            !self.current_style.eql(other.current_style)) return false;
        var row: u16 = 1;
        while (row <= self.rows) : (row += 1) {
            var col: u16 = 1;
            while (col <= self.cols) : (col += 1) {
                if (!cellsEqual(self, self.cellAt(row, col).?, other, other.cellAt(row, col).?)) return false;
            }
        }
        return true;
    }

    pub fn copyPresentationStateFrom(self: *Grid, source: Grid) !void {
        const params = if (source.active_hyperlink_params.len > 0)
            try self.alloc.dupe(u8, source.active_hyperlink_params)
        else
            &.{};
        self.replaceActiveHyperlinkParams(params);
        self.current_style = source.current_style;
        self.default_foreground = source.default_foreground;
    }

    pub fn copySavedNormalScreenFrom(self: *Grid, source: Grid) !void {
        std.debug.assert(self.saved_normal_screen == null);
        const saved = source.saved_normal_screen orelse return;
        self.saved_normal_screen = try saved.dupe(self.alloc);
    }

    fn writeByte(self: *Grid, bytes: []const u8, start: usize) !usize {
        const b = bytes[start];

        switch (b) {
            '\n' => {
                self.last_printable_idx = null;
                self.pending_wrap = false;
                self.cursor_col = 1;
                self.advanceRowOrScroll();
                return 1;
            },
            '\r' => {
                self.last_printable_idx = null;
                self.pending_wrap = false;
                self.cursor_col = 1;
                return 1;
            },
            0x08 => {
                self.last_printable_idx = null;
                self.pending_wrap = false;
                if (self.cursor_col > 1) self.cursor_col -= 1;
                return 1;
            },
            '\t' => {
                self.last_printable_idx = null;
                self.pending_wrap = false;
                self.moveTabsForward(1);
                return 1;
            },
            0x07 => {
                self.last_printable_idx = null;
                return 1;
            },
            else => {
                if (b < 0x20) {
                    self.last_printable_idx = null;
                    return 1;
                }
            },
        }

        if (try self.joinLastPrintable(bytes, start)) |joined| return joined;
        const unit = display_width.displayUnitAt(bytes, start);
        const decoded = decodeUtf8(bytes, start);
        const codepoint = decoded.codepoint;
        const consumed = unit.byte_len;
        const width: u8 = @intCast(unit.cell_width);

        if (width == 0) {
            if (self.last_printable_idx) |idx| {
                try self.appendCombiningSuffix(idx, bytes[start .. start + consumed]);
            }
            return consumed;
        }
        self.last_printable_idx = null;

        if (self.pending_wrap and self.autowrap) {
            self.cursor_col = 1;
            self.advanceRowOrScroll();
        }
        self.pending_wrap = false;

        if (self.cursor_col + width - 1 > self.cols) {
            if (width > self.cols) return consumed;
            if (self.autowrap) {
                self.cursor_col = 1;
                self.advanceRowOrScroll();
            } else {
                self.cursor_col = self.cols - width + 1;
            }
        }

        if (self.cursor_row >= 1 and self.cursor_row <= self.rows and self.cursor_col >= 1 and self.cursor_col <= self.cols) {
            const last_column_write: ?LastColumnWrite = if (width == 1 and self.cursor_col == self.cols) .{
                .idx = self.cellIndex(self.cursor_row, self.cursor_col),
                .replaced = self.lastColumnCells(self.cursor_row),
            } else null;
            if (self.insert_mode) self.insertCells(width);
            self.markTouchedRow(self.cursor_row);
            const idx = self.cellIndex(self.cursor_row, self.cursor_col);
            self.clearWideGlyphAt(self.cursor_row, self.cursor_col);
            if (width == 2) self.clearWideGlyphAt(self.cursor_row, self.cursor_col + 1);
            self.cells[idx] = .{
                .codepoint = codepoint,
                .width = width,
                .style = self.current_style,
            };
            if (decoded.len < consumed) {
                try self.appendCombiningSuffix(idx, bytes[start + decoded.len .. start + consumed]);
            }
            self.last_printable_idx = idx;
            self.last_column_write = last_column_write;
            if (width == 2 and self.cursor_col < self.cols) {
                self.cells[idx + 1] = .{
                    .codepoint = 0,
                    .width = 0,
                    .style = self.current_style,
                };
            }
        }

        if (self.cursor_col + width <= self.cols) {
            self.cursor_col += width;
        } else {
            self.cursor_col = self.cols;
            if (self.autowrap) self.pending_wrap = true;
        }

        return consumed;
    }

    fn lastColumnCells(self: Grid, row: u16) [2]Cell {
        const last = self.cells[self.cellIndex(row, self.cols)];
        if (self.cols == 1) return .{ .{}, last };
        return .{ self.cells[self.cellIndex(row, self.cols - 1)], last };
    }

    fn currentLastColumnWrite(self: Grid) ?LastColumnWrite {
        const write = self.last_column_write orelse return null;
        const idx = self.last_printable_idx orelse return null;
        return if (idx == write.idx) write else null;
    }

    fn joinLastPrintable(self: *Grid, bytes: []const u8, start: usize) PrintError!?usize {
        if (bytes[start] < 0x80) return null;
        const idx = self.last_printable_idx orelse return null;
        const cell = self.cells[idx];
        const lookahead_bytes = 16;
        var joined: [4 + contracts.max_cell_text_bytes + lookahead_bytes]u8 = undefined;
        var known: usize = std.unicode.utf8Encode(cell.codepoint, &joined) catch return null;
        if (self.combiningSuffix(cell.combining_suffix_id)) |suffix| {
            @memcpy(joined[known..][0..suffix.len], suffix);
            known += suffix.len;
        }
        const lookahead = bytes[start..@min(bytes.len, start + lookahead_bytes)];
        @memcpy(joined[known..][0..lookahead.len], lookahead);
        const unit = display_width.displayUnitAt(joined[0 .. known + lookahead.len], 0);
        if (unit.byte_len <= known) return null;
        const added = bytes[start .. start + unit.byte_len - known];
        if (unit.cell_width <= cell.width) {
            try self.appendCombiningSuffix(idx, added);
        } else {
            try self.widenLastPrintable(idx, joined[0..unit.byte_len], added);
        }
        return added.len;
    }

    fn widenLastPrintable(self: *Grid, idx: usize, unit: []const u8, added: []const u8) PrintError!void {
        if (self.currentLastColumnWrite()) |write| {
            if (self.cellIndex(self.cursor_row, self.cols) != idx) return self.appendCombiningSuffix(idx, added);
            if (self.cols > 1) self.cells[self.cellIndex(self.cursor_row, self.cols - 1)] = write.replaced[0];
            self.cells[idx] = write.replaced[1];
            self.last_printable_idx = null;
            self.last_column_write = null;
            self.pending_wrap = false;
            _ = try self.writeByte(unit, 0);
            return;
        }
        if (self.cursor_col < 2 or self.cellIndex(self.cursor_row, self.cursor_col - 1) != idx) {
            return self.appendCombiningSuffix(idx, added);
        }
        const col = self.cursor_col - 1;
        if (self.insert_mode) self.insertCells(1);
        self.markTouchedRow(self.cursor_row);
        self.clearWideGlyphAt(self.cursor_row, col + 1);
        self.cells[idx].width = 2;
        try self.appendCombiningSuffix(idx, added);
        self.last_printable_idx = idx;
        self.cells[idx + 1] = .{ .codepoint = 0, .width = 0, .style = self.cells[idx].style };
        if (col + 2 <= self.cols) {
            self.cursor_col = col + 2;
        } else {
            self.cursor_col = self.cols;
            if (self.autowrap) self.pending_wrap = true;
        }
    }

    fn advanceRowOrScroll(self: *Grid) void {
        if (self.cursor_row == self.scroll_bottom) {
            self.scrollUp(self.scroll_top, self.scroll_bottom, 1);
            return;
        }
        if (self.cursor_row < self.rows) {
            self.cursor_row += 1;
        }
    }

    pub fn skipRowAdvances(self: *Grid, count: u16, stats: *FeedStats) void {
        const last_row = if (self.cursor_row <= self.scroll_bottom) self.scroll_bottom else self.rows;
        const moved = @min(count, last_row - self.cursor_row);
        self.cursor_row += moved;
        if (self.cursor_row != self.scroll_bottom or moved == count) return;
        stats.scrolled = true;
        stats.scroll_rows +|= count - moved;
        stats.touchRow(self.scroll_bottom);
    }

    fn reverseIndex(self: *Grid) void {
        if (self.cursor_row == self.scroll_top) {
            self.scrollDown(self.scroll_top, self.scroll_bottom, 1);
        } else if (self.cursor_row > 1) {
            self.cursor_row -= 1;
        }
    }

    fn scrollUp(self: *Grid, top: u16, bottom: u16, requested: u16) void {
        if (top == 0 or bottom < top or bottom > self.rows) return;
        const count = @min(requested, bottom - top + 1);
        if (count == 0) return;
        if (self.feed_stats) |stats| {
            stats.scrolled = true;
            stats.scroll_rows +|= count;
            stats.touchRow(bottom);
        }
        if (top == 1 and bottom == self.rows and count == 1) {
            self.row_origin += 1;
            if (self.row_origin == self.rows) self.row_origin = 0;
            const last_base = self.rowBase(self.rows);
            @memset(self.cells[last_base .. last_base + self.cols], self.blankCell());
            return;
        }
        var row = top;
        while (row + count <= bottom) : (row += 1) {
            const destination = self.rowBase(row);
            const source = self.rowBase(row + count);
            @memcpy(
                self.cells[destination .. destination + self.cols],
                self.cells[source .. source + self.cols],
            );
        }
        while (row <= bottom) : (row += 1) {
            const base = self.rowBase(row);
            @memset(self.cells[base .. base + self.cols], self.blankCell());
        }
    }

    fn scrollDown(self: *Grid, top: u16, bottom: u16, requested: u16) void {
        if (top == 0 or bottom < top or bottom > self.rows) return;
        const count = @min(requested, bottom - top + 1);
        if (count == 0) return;
        self.markTouchedRows(top, bottom);
        var row = bottom;
        while (row >= top + count) : (row -= 1) {
            const destination = self.rowBase(row);
            const source = self.rowBase(row - count);
            @memcpy(
                self.cells[destination .. destination + self.cols],
                self.cells[source .. source + self.cols],
            );
        }
        var clear_row = top;
        while (clear_row < top + count) : (clear_row += 1) {
            const base = self.rowBase(clear_row);
            @memset(self.cells[base .. base + self.cols], self.blankCell());
        }
    }

    fn param(self: Grid, index: usize, default: u16) u16 {
        if (index >= self.csi_param_count) return default;
        const v = self.csi_params[index];
        if (v == 0 and !self.csi_has_digit and index + 1 == self.csi_param_count) return default;
        return if (v == 0) default else v;
    }

    fn paramRaw(self: Grid, index: usize, default: u16) u16 {
        if (index >= self.csi_param_count) return default;
        return self.csi_params[index];
    }

    fn dispatchCsi(self: *Grid, final: u8) !void {
        switch (final) {
            'H', 'f' => self.positionCursor(
                self.param(0, 1),
                self.param(1, 1),
            ),
            'A' => {
                self.cursor_row = clampSub(
                    self.cursor_row,
                    self.param(0, 1),
                    self.cursorTop(),
                );
                self.pending_wrap = false;
            },
            'B' => {
                self.cursor_row = clamp(
                    self.cursor_row +| self.param(0, 1),
                    self.cursorTop(),
                    self.cursorBottom(),
                );
                self.pending_wrap = false;
            },
            'C' => {
                self.cursor_col = clamp(self.cursor_col +| self.param(0, 1), 1, self.cols);
                self.pending_wrap = false;
            },
            'D' => {
                self.cursor_col = clampSub(self.cursor_col, self.param(0, 1), 1);
                self.pending_wrap = false;
            },
            'E' => {
                self.cursor_row = clamp(
                    self.cursor_row +| self.param(0, 1),
                    self.cursorTop(),
                    self.cursorBottom(),
                );
                self.cursor_col = 1;
                self.pending_wrap = false;
            },
            'F' => {
                self.cursor_row = clampSub(
                    self.cursor_row,
                    self.param(0, 1),
                    self.cursorTop(),
                );
                self.cursor_col = 1;
                self.pending_wrap = false;
            },
            'G', '`' => {
                self.cursor_col = clamp(self.param(0, 1), 1, self.cols);
                self.pending_wrap = false;
            },
            'd' => {
                self.cursor_row = clamp(self.param(0, 1), 1, self.rows);
                self.pending_wrap = false;
            },
            'a' => {
                self.cursor_col = clamp(self.cursor_col +| self.param(0, 1), 1, self.cols);
                self.pending_wrap = false;
            },
            'e' => {
                self.cursor_row = clamp(
                    self.cursor_row +| self.param(0, 1),
                    self.cursorTop(),
                    self.cursorBottom(),
                );
                self.pending_wrap = false;
            },
            'J' => try self.eraseDisplay(self.paramRaw(0, 0)),
            'K' => try self.eraseLine(self.paramRaw(0, 0)),
            '@' => self.insertCells(self.param(0, 1)),
            'P' => self.deleteCells(self.param(0, 1)),
            'X' => self.eraseCells(self.param(0, 1)),
            'L' => self.insertLines(self.param(0, 1)),
            'M' => self.deleteLines(self.param(0, 1)),
            'S' => self.scrollUp(self.scroll_top, self.scroll_bottom, self.param(0, 1)),
            'T' => self.scrollDown(self.scroll_top, self.scroll_bottom, self.param(0, 1)),
            'I' => self.moveTabsForward(self.param(0, 1)),
            'Z' => self.moveTabsBackward(self.param(0, 1)),
            'g' => self.clearTabStops(self.paramRaw(0, 0)),
            'm' => if (self.csi_private == 0) try self.applySgr(),
            'h', 'l' => try self.decSetReset(final == 'h'),
            'n' => try self.deviceStatusReport(),
            'c' => try self.deviceAttributes(),
            'r' => self.setScrollRegion(),
            's' => self.saveCursor(),
            'u' => {
                if (self.csi_private == 0) {
                    self.restoreCursor();
                } else {
                    self.keyboard_protocol = self.csi_private != '<' and
                        self.paramRaw(0, 0) != 0;
                }
            },
            't' => try self.windowQuery(),
            'q' => if (self.csi_intermediate_count == 1 and
                self.csi_intermediates[0] == ' ')
            {
                self.setCursorStyle(self.paramRaw(0, 0));
            },
            else => {},
        }
    }

    fn cursorTop(self: Grid) u16 {
        return if (self.origin_mode) self.scroll_top else 1;
    }

    fn cursorBottom(self: Grid) u16 {
        return if (self.origin_mode) self.scroll_bottom else self.rows;
    }

    fn positionCursor(self: *Grid, row: u16, col: u16) void {
        const top = self.cursorTop();
        const bottom = self.cursorBottom();
        const absolute_row = if (self.origin_mode) top +| (row -| 1) else row;
        self.cursor_row = clamp(absolute_row, top, bottom);
        self.cursor_col = clamp(col, 1, self.cols);
        self.pending_wrap = false;
    }

    fn saveCursor(self: *Grid) void {
        self.saved_cursor = .{
            .row = self.cursor_row,
            .col = self.cursor_col,
            .pending_wrap = self.pending_wrap,
            .style = self.current_style,
            .origin_mode = self.origin_mode,
        };
    }

    fn restoreCursor(self: *Grid) void {
        const saved = self.saved_cursor orelse return;
        self.cursor_row = clamp(saved.row, 1, self.rows);
        self.cursor_col = clamp(saved.col, 1, self.cols);
        self.pending_wrap = saved.pending_wrap;
        self.current_style = saved.style;
        self.origin_mode = saved.origin_mode;
    }

    fn setScrollRegion(self: *Grid) void {
        if (self.csi_private != 0) return;
        const top = clamp(self.param(0, 1), 1, self.rows);
        const bottom = clamp(self.param(1, self.rows), 1, self.rows);
        if (top >= bottom) return;
        self.scroll_top = top;
        self.scroll_bottom = bottom;
        self.positionCursor(1, 1);
    }

    fn insertCells(self: *Grid, requested: u16) void {
        const count = @min(requested, self.cols - self.cursor_col + 1);
        if (count == 0) return;
        self.markTouchedRow(self.cursor_row);
        const base = self.rowBase(self.cursor_row);
        const start = base + self.cursor_col - 1;
        const end = base + self.cols;
        @memmove(
            self.cells[start + count .. end],
            self.cells[start .. end - count],
        );
        @memset(self.cells[start .. start + count], self.blankCell());
        repairWideCells(self.cells[base .. base + self.cols], self.cols, 1);
        self.pending_wrap = false;
        self.last_printable_idx = null;
    }

    fn deleteCells(self: *Grid, requested: u16) void {
        const count = @min(requested, self.cols - self.cursor_col + 1);
        if (count == 0) return;
        self.markTouchedRow(self.cursor_row);
        const base = self.rowBase(self.cursor_row);
        const start = base + self.cursor_col - 1;
        const end = base + self.cols;
        @memmove(
            self.cells[start .. end - count],
            self.cells[start + count .. end],
        );
        @memset(self.cells[end - count .. end], self.blankCell());
        repairWideCells(self.cells[base .. base + self.cols], self.cols, 1);
        self.pending_wrap = false;
        self.last_printable_idx = null;
    }

    fn eraseCells(self: *Grid, requested: u16) void {
        const count = @min(requested, self.cols - self.cursor_col + 1);
        if (count == 0) return;
        const start = (@as(usize, self.cursor_row) - 1) * self.cols +
            self.cursor_col - 1;
        self.eraseRange(start, start + count);
        self.markTouchedRow(self.cursor_row);
        self.pending_wrap = false;
        self.last_printable_idx = null;
    }

    fn insertLines(self: *Grid, requested: u16) void {
        if (self.cursor_row < self.scroll_top or self.cursor_row > self.scroll_bottom) return;
        self.scrollDown(self.cursor_row, self.scroll_bottom, requested);
        self.pending_wrap = false;
        self.last_printable_idx = null;
    }

    fn deleteLines(self: *Grid, requested: u16) void {
        if (self.cursor_row < self.scroll_top or self.cursor_row > self.scroll_bottom) return;
        self.scrollUp(self.cursor_row, self.scroll_bottom, requested);
        self.pending_wrap = false;
        self.last_printable_idx = null;
    }

    fn moveTabsForward(self: *Grid, requested: u16) void {
        var remaining = requested;
        while (remaining != 0) : (remaining -= 1) {
            var column = self.cursor_col +| 1;
            while (column < self.cols and !self.tab_stops[column - 1]) : (column += 1) {}
            self.cursor_col = @min(column, self.cols);
        }
        self.pending_wrap = false;
    }

    fn moveTabsBackward(self: *Grid, requested: u16) void {
        var remaining = requested;
        while (remaining != 0) : (remaining -= 1) {
            if (self.cursor_col <= 1) break;
            var column = self.cursor_col - 1;
            while (column > 1 and !self.tab_stops[column - 1]) : (column -= 1) {}
            self.cursor_col = column;
        }
        self.pending_wrap = false;
    }

    fn clearTabStops(self: *Grid, mode: u16) void {
        switch (mode) {
            0 => self.tab_stops[self.cursor_col - 1] = false,
            3 => @memset(self.tab_stops, false),
            else => {},
        }
    }

    fn deviceStatusReport(self: *Grid) !void {
        const report = self.paramRaw(0, 0);
        if (report == 5 and self.csi_private == 0) {
            try self.appendReply("\x1b[0n");
            return;
        }
        if (report != 6) return;
        const row = if (self.origin_mode)
            (self.cursor_row -| self.scroll_top) + 1
        else
            self.cursor_row;
        var buffer: [64]u8 = undefined;
        const reply = if (self.csi_private == '?')
            try std.mem.print(&buffer, "\x1b[?{d};{d}R", .{ row, self.cursor_col })
        else
            try std.mem.print(&buffer, "\x1b[{d};{d}R", .{ row, self.cursor_col });
        try self.appendReply(reply);
    }

    fn deviceAttributes(self: *Grid) !void {
        if (self.csi_private == '>') {
            try self.appendReply("\x1b[>0;0;0c");
        } else if (self.csi_private == 0) {
            try self.appendReply("\x1b[?1;2c");
        }
    }

    fn windowQuery(self: *Grid) !void {
        var buffer: [64]u8 = undefined;
        const reply = switch (self.paramRaw(0, 0)) {
            14 => "\x1b[4;0;0t",
            16 => "\x1b[6;0;0t",
            18 => try std.mem.print(
                &buffer,
                "\x1b[8;{d};{d}t",
                .{ self.rows, self.cols },
            ),
            19 => try std.mem.print(
                &buffer,
                "\x1b[9;{d};{d}t",
                .{ self.rows, self.cols },
            ),
            else => return,
        };
        try self.appendReply(reply);
    }

    fn setCursorStyle(self: *Grid, value: u16) void {
        switch (value) {
            0, 1 => {
                self.cursor_shape = .block;
                self.cursor_blinking = true;
            },
            2 => {
                self.cursor_shape = .block;
                self.cursor_blinking = false;
            },
            3 => {
                self.cursor_shape = .underline;
                self.cursor_blinking = true;
            },
            4 => {
                self.cursor_shape = .underline;
                self.cursor_blinking = false;
            },
            5 => {
                self.cursor_shape = .bar;
                self.cursor_blinking = true;
            },
            6 => {
                self.cursor_shape = .bar;
                self.cursor_blinking = false;
            },
            else => {},
        }
    }

    fn blankCell(self: Grid) Cell {
        return .{
            .codepoint = ' ',
            .width = 1,
            .style = .{ .bg = self.current_style.bg },
        };
    }

    fn clearWideGlyphAt(self: *Grid, row: u16, col: u16) void {
        if (row == 0 or row > self.rows or col == 0 or col > self.cols) return;
        const idx = self.cellIndex(row, col);
        const blank = self.blankCell();
        switch (self.cells[idx].width) {
            0 => {
                if (col > 1 and self.cells[idx - 1].width == 2) {
                    self.cells[idx - 1] = blank;
                }
                self.cells[idx] = blank;
            },
            2 => {
                self.cells[idx] = blank;
                if (col < self.cols and self.cells[idx + 1].width == 0) {
                    self.cells[idx + 1] = blank;
                }
            },
            else => {},
        }
    }

    fn eraseRange(self: *Grid, start: usize, end: usize) void {
        std.debug.assert(start <= end and end <= self.cells.len);
        var expanded_start = start;
        var expanded_end = end;
        const cols: usize = self.cols;
        if (expanded_start < expanded_end and
            expanded_start % cols != 0 and
            self.cells[self.physicalIndexForLogicalOffset(expanded_start)].width == 0)
        {
            expanded_start -= 1;
        }
        if (expanded_end > expanded_start and
            expanded_end < self.cells.len and
            expanded_end % cols != 0 and
            self.cells[self.physicalIndexForLogicalOffset(expanded_end - 1)].width == 2)
        {
            expanded_end += 1;
        }
        const blank = self.blankCell();
        var logical = expanded_start;
        while (logical < expanded_end) {
            const col = logical % cols;
            const chunk_len = @min(cols - col, expanded_end - logical);
            const physical = self.physicalIndexForLogicalOffset(logical);
            @memset(self.cells[physical .. physical + chunk_len], blank);
            logical += chunk_len;
        }
    }

    fn eraseDisplay(self: *Grid, mode: u16) !void {
        const total: usize = @as(usize, self.rows) * @as(usize, self.cols);
        switch (mode) {
            0 => {
                self.markTouchedRows(self.cursor_row, self.rows);
                const start = (@as(usize, self.cursor_row) - 1) * @as(usize, self.cols) + (@as(usize, self.cursor_col) - 1);
                self.eraseRange(start, total);
            },
            1 => {
                self.markTouchedRows(1, self.cursor_row);
                const end = (@as(usize, self.cursor_row) - 1) * @as(usize, self.cols) + @as(usize, self.cursor_col);
                self.eraseRange(0, end);
            },
            2 => {
                self.markTouchedRows(1, self.rows);
                self.eraseRange(0, total);
            },
            3 => {},
            else => {},
        }
    }

    fn eraseLine(self: *Grid, mode: u16) !void {
        const row_base = (@as(usize, self.cursor_row) - 1) * @as(usize, self.cols);
        switch (mode) {
            0 => {
                self.markTouchedRow(self.cursor_row);
                const start = row_base + (@as(usize, self.cursor_col) - 1);
                self.eraseRange(start, row_base + @as(usize, self.cols));
            },
            1 => {
                self.markTouchedRow(self.cursor_row);
                const end = row_base + @as(usize, self.cursor_col);
                self.eraseRange(row_base, end);
            },
            2 => {
                self.markTouchedRow(self.cursor_row);
                self.eraseRange(row_base, row_base + @as(usize, self.cols));
            },
            else => {},
        }
    }

    fn markTouchedRow(self: *Grid, row: u16) void {
        if (self.feed_stats) |stats| stats.touchRow(row);
    }

    fn markTouchedRows(self: *Grid, top: u16, bottom: u16) void {
        if (top == 0 or bottom == 0 or bottom < top) return;
        if (self.feed_stats) |stats| stats.touchRow(bottom);
    }

    fn applySgr(self: *Grid) !void {
        if (self.csi_param_count == 0) {
            self.resetSgrPresentation();
            return;
        }
        var i: usize = 0;
        while (i < self.csi_param_count) {
            const p = self.csi_params[i];
            switch (p) {
                0 => self.resetSgrPresentation(),
                1 => self.current_style.flags.bold = true,
                2 => self.current_style.flags.dim = true,
                3 => self.current_style.flags.italic = true,
                4 => self.current_style.flags.underline = true,
                7 => self.current_style.flags.reverse = true,
                9 => self.current_style.flags.strike = true,
                22 => {
                    self.current_style.flags.bold = false;
                    self.current_style.flags.dim = false;
                },
                23 => self.current_style.flags.italic = false,
                24 => self.current_style.flags.underline = false,
                27 => self.current_style.flags.reverse = false,
                29 => self.current_style.flags.strike = false,
                30...37 => self.current_style.fg = .{ .indexed = @intCast(p - 30) },
                38 => if (self.extendedColorAt(i)) |ext| {
                    self.current_style.fg = ext.color;
                    i += ext.consumed;
                    continue;
                },
                39 => self.current_style.fg = .default,
                40...47 => self.current_style.bg = .{ .indexed = @intCast(p - 40) },
                48 => if (self.extendedColorAt(i)) |ext| {
                    self.current_style.bg = ext.color;
                    i += ext.consumed;
                    continue;
                },
                49 => self.current_style.bg = .default,
                90...97 => self.current_style.fg = .{ .indexed = @intCast(p - 90 + 8) },
                100...107 => self.current_style.bg = .{ .indexed = @intCast(p - 100 + 8) },
                else => {},
            }
            i += 1;
        }
        if (!colors_enabled) {
            self.current_style.fg = .default;
            self.current_style.bg = .default;
        }
    }

    fn resetSgrPresentation(self: *Grid) void {
        const hyperlink_id = self.current_style.hyperlink_id;
        self.current_style = .{ .hyperlink_id = hyperlink_id };
    }

    const ExtendedColor = struct { color: Color, consumed: usize };

    fn extendedColorAt(self: Grid, i: usize) ?ExtendedColor {
        if (i + 1 >= self.csi_param_count) return null;
        switch (self.csi_params[i + 1]) {
            5 => {
                if (i + 2 >= self.csi_param_count) return null;
                const n = self.csi_params[i + 2];
                return .{ .color = .{ .indexed = @intCast(@min(n, 255)) }, .consumed = 3 };
            },
            2 => {
                if (i + 4 >= self.csi_param_count) return null;
                return .{ .color = .{ .rgb = .{
                    .r = @intCast(@min(self.csi_params[i + 2], 255)),
                    .g = @intCast(@min(self.csi_params[i + 3], 255)),
                    .b = @intCast(@min(self.csi_params[i + 4], 255)),
                } }, .consumed = 5 };
            },
            else => return null,
        }
    }

    fn decSetReset(self: *Grid, set: bool) !void {
        if (self.csi_private == 0) {
            var standard_index: usize = 0;
            while (standard_index < self.csi_param_count) : (standard_index += 1) {
                if (self.csi_params[standard_index] == 4) self.insert_mode = set;
            }
            return;
        }
        if (self.csi_private != '?') return;
        var i: usize = 0;
        while (i < self.csi_param_count) : (i += 1) {
            const p = self.csi_params[i];
            switch (p) {
                1 => self.application_cursor_keys = set,
                6 => {
                    self.origin_mode = set;
                    self.positionCursor(1, 1);
                },
                7 => self.autowrap = set,
                25 => self.cursor_visible = set,
                47, 1047, 1049 => if (set)
                    try self.enterAlternateScreen()
                else
                    self.leaveAlternateScreen(),
                1000 => self.setMouseMode(0, set),
                1002 => self.setMouseMode(1, set),
                1003 => self.setMouseMode(2, set),
                1005 => self.setMouseMode(3, set),
                1006 => self.setMouseMode(4, set),
                1015 => self.setMouseMode(5, set),
                1004 => self.focus_tracking = set,
                2004 => self.bracketed_paste = set,
                2026 => self.sync_active = set,
                else => {},
            }
        }
    }

    fn setMouseMode(self: *Grid, bit: u4, set: bool) void {
        const mask = @as(u16, 1) << bit;
        if (set) {
            self.mouse_modes |= mask;
        } else {
            self.mouse_modes &= ~mask;
        }
    }

    fn resetTerminal(self: *Grid) void {
        if (self.saved_normal_screen != null) self.leaveAlternateScreen();
        @memset(self.cells, .{});
        self.default_foreground = null;
        self.row_origin = 0;
        self.cursor_row = 1;
        self.cursor_col = 1;
        self.autowrap = true;
        self.pending_wrap = false;
        self.cursor_visible = true;
        self.cursor_shape = .block;
        self.cursor_blinking = true;
        self.scroll_top = 1;
        self.scroll_bottom = self.rows;
        self.origin_mode = false;
        self.insert_mode = false;
        self.bracketed_paste = false;
        self.mouse_modes = 0;
        self.focus_tracking = false;
        self.application_cursor_keys = false;
        self.application_keypad = false;
        self.keyboard_protocol = false;
        self.sync_active = false;
        self.sync_buffer.clearRetainingCapacity();
        self.current_style = .{};
        self.replaceActiveHyperlinkParams(&.{});
        for (self.hyperlink_pool.items) |link| link.deinit(self.alloc);
        self.hyperlink_pool.clearRetainingCapacity();
        self.hyperlink_pool_bytes = 0;
        self.next_hyperlink_compaction_at = hyperlink_compact_interval;
        for (self.combining_suffix_pool.items) |suffix| self.alloc.free(suffix);
        self.combining_suffix_pool.clearRetainingCapacity();
        self.combining_pool_bytes = 0;
        self.saved_cursor = null;
        self.last_printable_idx = null;
        self.utf8_len = 0;
        self.utf8_expected = 0;
        initializeTabStops(self.tab_stops);
        self.cancelControlSequence();
    }

    fn enterAlternateScreen(self: *Grid) !void {
        if (self.saved_normal_screen != null) return;

        const alternate_cells = try self.alloc.alloc(
            Cell,
            @as(usize, self.cols) * @as(usize, self.rows),
        );
        @memset(alternate_cells, .{});

        self.saved_normal_screen = SavedScreen.capture(self.*);
        self.cells = alternate_cells;
        self.row_origin = 0;
        self.cursor_row = 1;
        self.cursor_col = 1;
        self.autowrap = true;
        self.pending_wrap = false;
        self.cursor_shape = .block;
        self.cursor_blinking = true;
        self.scroll_top = 1;
        self.scroll_bottom = self.rows;
        self.origin_mode = false;
        self.insert_mode = false;
        self.current_style = .{};
        self.active_hyperlink_params = &.{};
        self.last_printable_idx = null;
        self.saved_cursor = null;
    }

    fn leaveAlternateScreen(self: *Grid) void {
        const saved = self.saved_normal_screen orelse return;
        self.alloc.free(self.cells);
        if (self.active_hyperlink_params.len > 0) {
            self.alloc.free(self.active_hyperlink_params);
        }
        saved.restoreTo(self);
        self.saved_normal_screen = null;
    }

    pub fn cellAt(self: Grid, row: u16, col: u16) ?Cell {
        if (row < 1 or row > self.rows) return null;
        if (col < 1 or col > self.cols) return null;
        return self.cells[self.cellIndex(row, col)];
    }

    pub fn renderSnapshot(
        self: Grid,
        alloc: Allocator,
    ) !contracts.OwnedRenderSnapshot {
        var text_bytes: usize = 0;
        var row: u16 = 1;
        while (row <= self.rows) : (row += 1) {
            const base = self.rowBase(row);
            var col: u16 = 0;
            while (col < self.cols) : (col += 1) {
                const cell = self.cells[base + col];
                if (cell.width == 0 or isBlankCell(cell)) continue;
                var buffer: [4]u8 = undefined;
                const encoded_len = std.unicode.utf8Encode(cell.codepoint, &buffer) catch
                    return error.InvalidRenderCell;
                const suffix_len = if (self.combiningSuffix(cell.combining_suffix_id)) |suffix|
                    suffix.len
                else if (cell.combining_suffix_id == 0)
                    0
                else
                    return error.InvalidRenderCell;
                const cell_bytes = std.math.add(usize, encoded_len, suffix_len) catch
                    return error.RenderSnapshotTooLarge;
                if (cell_bytes > contracts.max_cell_text_bytes) {
                    return error.RenderSnapshotTooLarge;
                }
                text_bytes = std.math.add(usize, text_bytes, cell_bytes) catch
                    return error.RenderSnapshotTooLarge;
            }
        }
        const structural_bytes = std.math.mul(
            usize,
            self.cells.len,
            @sizeOf(contracts.RenderCell),
        ) catch return error.RenderSnapshotTooLarge;
        if (structural_bytes > contracts.max_render_snapshot_bytes or
            text_bytes > contracts.max_render_snapshot_bytes - structural_bytes)
        {
            return error.RenderSnapshotTooLarge;
        }

        const cells = try alloc.alloc(contracts.RenderCell, self.cells.len);
        errdefer alloc.free(cells);
        const text_storage = try alloc.alloc(u8, text_bytes);
        errdefer alloc.free(text_storage);

        var text_offset: usize = 0;
        var output_index: usize = 0;
        row = 1;
        while (row <= self.rows) : (row += 1) {
            const base = self.rowBase(row);
            var col: u16 = 0;
            while (col < self.cols) : (col += 1) {
                const cell = self.cells[base + col];
                const kind: contracts.CellKind = switch (cell.width) {
                    0 => .continuation,
                    2 => .wide,
                    else => if (isBlankCell(cell)) .blank else .single,
                };
                var text: []const u8 = "";
                if (kind == .single or kind == .wide) {
                    var buffer: [4]u8 = undefined;
                    const encoded_len = std.unicode.utf8Encode(cell.codepoint, &buffer) catch
                        return error.InvalidRenderCell;
                    const start = text_offset;
                    @memcpy(text_storage[text_offset .. text_offset + encoded_len], buffer[0..encoded_len]);
                    text_offset += encoded_len;
                    if (self.combiningSuffix(cell.combining_suffix_id)) |suffix| {
                        @memcpy(text_storage[text_offset .. text_offset + suffix.len], suffix);
                        text_offset += suffix.len;
                    }
                    text = text_storage[start..text_offset];
                }
                cells[output_index] = .{
                    .kind = kind,
                    .text = text,
                    .style = renderStyle(cell.style),
                };
                output_index += 1;
            }
        }

        var owned = contracts.OwnedRenderSnapshot{
            .dimensions = .{ .rows = self.rows, .columns = self.cols },
            .cursor = .{
                .row = self.cursor_row - 1,
                .column = self.cursor_col - 1,
                .visible = self.cursor_visible,
                .shape = self.cursor_shape,
                .blinking = self.cursor_blinking,
            },
            .modes = .{
                .alternate_screen = self.saved_normal_screen != null,
                .origin = self.origin_mode,
                .autowrap = self.autowrap,
                .insert = self.insert_mode,
                .bracketed_paste = self.bracketed_paste,
                .mouse_tracking = self.mouse_modes != 0,
                .focus_tracking = self.focus_tracking,
                .application_cursor_keys = self.application_cursor_keys,
                .application_keypad = self.application_keypad,
                .keyboard_protocol = self.keyboard_protocol,
                .synchronized_updates = self.sync_active,
            },
            .cells = cells,
            .text_storage = text_storage,
        };
        errdefer owned.deinit(alloc);
        try owned.view().validate();
        return owned;
    }

    pub fn checkpointRevision(self: Grid) u16 {
        if (self.state == .escape_intermediate) return checkpoint_escape_intermediate_revision;
        return checkpoint_last_column_revision;
    }

    pub fn checkpointPayload(self: Grid, alloc: Allocator) ![]u8 {
        try self.validateCheckpointState();
        var encoder = CheckpointEncoder.init(alloc);
        errdefer encoder.deinit();
        try encoder.bytes(checkpoint_magic);
        try encoder.int(u16, self.checkpointRevision());
        try encodeGridState(&encoder, self);
        return encoder.finish();
    }

    pub fn restoreCheckpoint(alloc: Allocator, payload: []const u8) !Grid {
        if (payload.len > contracts.max_checkpoint_payload_bytes) {
            return failGrid(error.CheckpointTooLarge);
        }
        var decoder = CheckpointDecoder.init(payload);
        const magic = try decoder.fixed(checkpoint_magic.len);
        if (!std.mem.eql(u8, magic, checkpoint_magic)) {
            return failGrid(error.InvalidEngineCheckpoint);
        }
        const revision = try decoder.int(u16);
        if (!supportsCheckpointRevision(revision)) {
            return failGrid(error.UnsupportedEngineRevision);
        }
        var grid = try decodeGridState(alloc, &decoder, revision);
        errdefer grid.deinit();
        if (!decoder.finished()) return failGrid(error.InvalidEngineCheckpoint);
        try grid.validateCheckpointState();
        return grid;
    }

    fn validateLastColumnWrite(self: Grid, write: LastColumnWrite) !void {
        const cols: usize = self.cols;
        if (write.idx % cols != cols - 1 or self.cells[write.idx].width != 1) {
            return error.InvalidEngineCheckpoint;
        }
        const row_start = write.idx - (cols - 1);
        const row = try self.alloc.dupe(Cell, self.cells[row_start .. row_start + cols]);
        defer self.alloc.free(row);
        if (cols > 1) row[cols - 2] = write.replaced[0];
        row[cols - 1] = write.replaced[1];
        const hyperlinks = self.hyperlink_pool.items.len;
        const suffixes = self.combining_suffix_pool.items.len;
        try validateCells(row, self.cols, 1, hyperlinks, suffixes);
        if (cols == 1) try validateCells(write.replaced[0..1], 1, 1, hyperlinks, suffixes);
    }

    fn validateCheckpointState(self: Grid) !void {
        if (self.rows == 0 or self.cols == 0 or
            self.cells.len != @as(usize, self.rows) * @as(usize, self.cols) or
            self.row_origin >= self.rows or
            self.cursor_row == 0 or self.cursor_row > self.rows or
            self.cursor_col == 0 or self.cursor_col > self.cols or
            self.scroll_top == 0 or self.scroll_top > self.scroll_bottom or
            self.scroll_bottom > self.rows or
            self.tab_stops.len != self.cols or
            self.csi_param_count > max_csi_params or
            self.csi_intermediate_count > max_csi_intermediates or
            self.osc_buffer.items.len > max_string_bytes or
            self.dcs_buffer.items.len > max_string_bytes or
            self.sync_buffer.items.len > max_sync_bytes or
            self.utf8_len > self.utf8_expected or
            self.utf8_expected > self.utf8_buffer.len or
            self.hyperlink_pool.items.len > max_pool_entries or
            self.combining_suffix_pool.items.len > max_pool_entries or
            self.active_hyperlink_params.len > max_string_bytes)
        {
            return error.InvalidEngineCheckpoint;
        }
        if ((self.state == .csi and self.csi_param_count >= max_csi_params) or
            (self.state != .osc and self.osc_saw_esc) or
            (self.state != .dcs and self.dcs_saw_esc) or
            self.mouse_modes & ~@as(u16, 0x3f) != 0)
        {
            return error.InvalidEngineCheckpoint;
        }
        try validateUtf8Continuation(self);
        try validateHyperlinkPool(self.hyperlink_pool.items, max_hyperlink_pool_bytes);
        try validatePool(self.combining_suffix_pool.items, max_combining_pool_bytes);
        try validateCells(
            self.cells,
            self.cols,
            self.rows,
            self.hyperlink_pool.items.len,
            self.combining_suffix_pool.items.len,
        );
        try validateStyle(
            self.current_style,
            self.hyperlink_pool.items.len,
        );
        if (self.last_printable_idx) |index| {
            if (index >= self.cells.len or self.cells[index].width == 0) {
                return error.InvalidEngineCheckpoint;
            }
        }
        if (self.currentLastColumnWrite()) |write| try self.validateLastColumnWrite(write);
        if (self.saved_cursor) |saved| try validateSavedCursor(saved, self);
        if (self.saved_normal_screen) |saved| {
            if (saved.rows != self.rows or saved.cols != self.cols or
                saved.cells.len != self.cells.len or
                saved.row_origin >= saved.rows or
                saved.cursor_row == 0 or saved.cursor_row > saved.rows or
                saved.cursor_col == 0 or saved.cursor_col > saved.cols or
                saved.scroll_top == 0 or
                saved.scroll_top > saved.scroll_bottom or
                saved.scroll_bottom > saved.rows or
                saved.active_hyperlink_params.len > max_string_bytes)
            {
                return error.InvalidEngineCheckpoint;
            }
            try validateCells(
                saved.cells,
                saved.cols,
                saved.rows,
                self.hyperlink_pool.items.len,
                self.combining_suffix_pool.items.len,
            );
            try validateStyle(saved.current_style, self.hyperlink_pool.items.len);
            if (saved.last_printable_idx) |index| {
                if (index >= saved.cells.len or saved.cells[index].width == 0) {
                    return error.InvalidEngineCheckpoint;
                }
            }
            if (saved.saved_cursor) |cursor| {
                try validateSavedCursorForDimensions(
                    cursor,
                    saved.rows,
                    saved.cols,
                    self.hyperlink_pool.items.len,
                );
            }
        }
    }

    pub fn rowText(self: Grid, row: u16, out: *std.ArrayList(u8)) !void {
        if (row == 0 or row > self.rows) return;
        const base = self.rowBase(row);
        var col: u16 = 0;
        var buf: [4]u8 = undefined;
        while (col < self.cols) : (col += 1) {
            const cell = self.cells[base + col];
            if (cell.width == 0) continue;
            const cp = if (cell.codepoint == 0) ' ' else cell.codepoint;
            const n = std.unicode.utf8Encode(cp, &buf) catch 1;
            try out.appendSlice(self.alloc, buf[0..n]);
            if (self.combiningSuffix(cell.combining_suffix_id)) |suffix| {
                try out.appendSlice(self.alloc, suffix);
            }
        }
    }

    pub fn rowTextTrimmed(self: Grid, row: u16, out: *std.ArrayList(u8)) !void {
        var tmp: std.ArrayList(u8) = .empty;
        defer tmp.deinit(self.alloc);
        try self.rowText(row, &tmp);
        const trimmed = std.mem.trimEnd(u8, tmp.items, " ");
        try out.appendSlice(self.alloc, trimmed);
    }

    pub fn rowStyledTextTrimmed(self: Grid, row: u16, out: *std.Io.Writer) !void {
        if (row == 0 or row > self.rows) return;
        var last_col: u16 = 0;
        var col: u16 = 1;
        while (col <= self.cols) : (col += 1) {
            const cell = self.cellAt(row, col).?;
            if (cell.width == 0) continue;
            var style = cell.style;
            style.hyperlink_id = 0;
            const suffix = self.combiningSuffix(cell.combining_suffix_id) orelse &.{};
            if (cell.codepoint != ' ' or suffix.len > 0 or !style.eql(.{})) last_col = col;
        }

        var active_style: Style = .{};
        col = 1;
        while (col <= last_col) : (col += 1) {
            const cell = self.cellAt(row, col).?;
            if (cell.width == 0) continue;
            var style = cell.style;
            style.hyperlink_id = 0;
            if (!active_style.eql(style)) {
                try emitSgrTransition(out, style);
                active_style = style;
            }
            try emitCodepoint(out, cell.codepoint);
            if (self.combiningSuffix(cell.combining_suffix_id)) |suffix| {
                try out.writeAll(suffix);
            }
        }
        if (!active_style.eql(.{})) try out.writeAll("\x1b[0m");
    }

    pub fn writePendingWrapRestore(self: Grid, row: u16, out: *std.Io.Writer) !void {
        var col = self.cols;
        var cell = self.cellAt(row, col) orelse return error.InvalidTranscriptTransition;
        if (cell.width == 0 and col > 1) {
            col -= 1;
            cell = self.cellAt(row, col).?;
        }
        if (cell.width == 0 or cell.width - 1 != self.cols - col) {
            return error.InvalidTranscriptTransition;
        }
        try out.print("\x1b[{d};{d}H", .{ row, col });
        try emitSgrTransition(out, cell.style);
        try emitHyperlinkTransition(out, self, 0, cell.style.hyperlink_id);
        try emitCodepoint(out, cell.codepoint);
        if (self.combiningSuffix(cell.combining_suffix_id)) |suffix| try out.writeAll(suffix);
        if (cell.style.hyperlink_id != 0) try emitHyperlinkTransition(out, self, cell.style.hyperlink_id, 0);
        if (!cell.style.eql(.{})) try out.writeAll("\x1b[0m");
    }

    pub fn clone(self: Grid, alloc: Allocator) !Grid {
        const cells = try alloc.alloc(Cell, self.cells.len);
        errdefer alloc.free(cells);
        @memcpy(cells, self.cells);

        var pool: std.ArrayList(HyperlinkResource) = .empty;
        errdefer {
            for (pool.items) |link| link.deinit(alloc);
            pool.deinit(alloc);
        }
        try pool.ensureTotalCapacity(alloc, self.hyperlink_pool.items.len);
        for (self.hyperlink_pool.items) |link| {
            const dup = try link.clone(alloc);
            pool.appendAssumeCapacity(dup);
        }

        var suffix_pool: std.ArrayList([]u8) = .empty;
        errdefer {
            for (suffix_pool.items) |suffix| alloc.free(suffix);
            suffix_pool.deinit(alloc);
        }
        try suffix_pool.ensureTotalCapacity(alloc, self.combining_suffix_pool.items.len);
        for (self.combining_suffix_pool.items) |suffix| {
            const dup = try alloc.dupe(u8, suffix);
            suffix_pool.appendAssumeCapacity(dup);
        }

        const tab_stops = try alloc.dupe(bool, self.tab_stops);
        errdefer alloc.free(tab_stops);

        return .{
            .alloc = alloc,
            .rows = self.rows,
            .cols = self.cols,
            .cells = cells,
            .row_origin = self.row_origin,
            .scroll_top = 1,
            .scroll_bottom = self.rows,
            .tab_stops = tab_stops,
            .hyperlink_pool = pool,
            .hyperlink_pool_bytes = self.hyperlink_pool_bytes,
            .next_hyperlink_compaction_at = self.next_hyperlink_compaction_at,
            .combining_suffix_pool = suffix_pool,
            .combining_pool_bytes = self.combining_pool_bytes,
        };
    }

    pub fn duplicate(self: Grid, alloc: Allocator) !Grid {
        var copy = self;
        copy.alloc = alloc;
        copy.feed_stats = null;
        copy.feed_result = null;
        copy.cells = &.{};
        copy.tab_stops = &.{};
        copy.sync_buffer = .empty;
        copy.osc_buffer = .empty;
        copy.dcs_buffer = .empty;
        copy.hyperlink_pool = .empty;
        copy.combining_suffix_pool = .empty;
        copy.active_hyperlink_params = &.{};
        copy.saved_normal_screen = null;
        errdefer copy.deinit();

        copy.cells = try alloc.dupe(Cell, self.cells);
        copy.tab_stops = try alloc.dupe(bool, self.tab_stops);
        try copy.sync_buffer.appendSlice(alloc, self.sync_buffer.items);
        try copy.osc_buffer.appendSlice(alloc, self.osc_buffer.items);
        try copy.dcs_buffer.appendSlice(alloc, self.dcs_buffer.items);
        try copy.hyperlink_pool.ensureTotalCapacity(alloc, self.hyperlink_pool.items.len);
        for (self.hyperlink_pool.items) |link| copy.hyperlink_pool.appendAssumeCapacity(try link.clone(alloc));
        try copy.combining_suffix_pool.ensureTotalCapacity(alloc, self.combining_suffix_pool.items.len);
        for (self.combining_suffix_pool.items) |suffix| copy.combining_suffix_pool.appendAssumeCapacity(try alloc.dupe(u8, suffix));
        if (self.active_hyperlink_params.len > 0) copy.active_hyperlink_params = try alloc.dupe(u8, self.active_hyperlink_params);
        if (self.saved_normal_screen) |saved| copy.saved_normal_screen = try saved.dupe(alloc);
        return copy;
    }

    pub fn diffTo(prev: Grid, next: Grid, out: *std.Io.Writer) !void {
        return diffBand(prev, next, 1, next.rows, out);
    }

    pub fn diffBand(
        prev: Grid,
        next: Grid,
        top_row: u16,
        bottom_row: u16,
        out: *std.Io.Writer,
    ) !void {
        std.debug.assert(prev.rows == next.rows);
        std.debug.assert(prev.cols == next.cols);
        if (bottom_row < top_row) return;
        const top = @max(top_row, 1);
        const bot = @min(bottom_row, next.rows);

        var cur_style = prev.current_style;
        var cur_hyperlink = prev.current_style.hyperlink_id;
        var r: u16 = top;
        while (r <= bot) : (r += 1) {
            const prev_base = prev.rowBase(r);
            const next_base = next.rowBase(r);
            var first: u16 = 0;
            var last: u16 = 0;
            var c: u16 = 0;
            while (c < next.cols) : (c += 1) {
                const p = prev.cells[prev_base + c];
                const n = next.cells[next_base + c];
                if (!cellsEqual(prev, p, next, n)) {
                    if (first == 0) first = c + 1;
                    last = c + 1;
                }
            }
            if (first == 0) continue;

            if (cur_hyperlink != 0) {
                try out.writeAll("\x1b]8;;\x1b\\");
                cur_hyperlink = 0;
            }
            try out.print("\x1b[{d};{d}H", .{ r, first });
            if (hasShiftedWideCellOverlap(prev, next, r, first, last)) {
                try out.print("\x1b[{d}X", .{last - first + 1});
            }

            var col: u16 = first;
            var after_regional_indicator = false;
            while (col <= last) {
                const cell = next.cells[next_base + col - 1];
                if (cell.width == 0) {
                    col += 1;
                    continue;
                }
                if (!cell.style.eql(cur_style)) {
                    try emitSgrTransition(out, cell.style);
                    cur_style = cell.style;
                }
                if (cell.style.hyperlink_id != cur_hyperlink) {
                    try emitHyperlinkTransition(out, next, cur_hyperlink, cell.style.hyperlink_id);
                    cur_hyperlink = cell.style.hyperlink_id;
                }
                if (cell.codepoint == '│') try out.print("\x1b[{d}G", .{col});
                if (after_regional_indicator and display_width.isRegionalIndicator(cell.codepoint)) {
                    try out.print("\x1b[{d}G", .{col});
                }
                const suffix = next.combiningSuffix(cell.combining_suffix_id);
                const guard_margin_suffix = !prev.autowrap and
                    cell.width == 2 and
                    col + 1 == next.cols and
                    suffix != null;
                if (guard_margin_suffix) try out.writeAll("\x1b[?7h");
                const disputed_width = suffix != null and hasVariationSelector(suffix.?);
                if (disputed_width and cell.width == 2) try out.writeAll("\x1b[2X");
                try emitCodepoint(out, cell.codepoint);
                after_regional_indicator = display_width.isRegionalIndicator(cell.codepoint);
                if (suffix) |bytes| {
                    try out.writeAll(bytes);
                }
                if (guard_margin_suffix) try out.writeAll("\x1b[?7l");
                col += cell.width;
                if (col <= last and disputed_width) {
                    try out.print("\x1b[{d}G", .{col});
                }
            }
        }

        if (!cur_style.eql(.{})) {
            try out.writeAll("\x1b[0m");
        }
        if (cur_hyperlink != 0) {
            try out.writeAll("\x1b]8;;\x1b\\");
        }
    }

    pub fn snapshot(self: Grid, out: *std.ArrayList(u8)) !void {
        var r: u16 = 1;
        while (r <= self.rows) : (r += 1) {
            try out.append(self.alloc, '|');
            try self.rowText(r, out);
            try out.append(self.alloc, '|');
            try out.append(self.alloc, '\n');
        }
    }
};

const CheckpointEncoder = struct {
    alloc: Allocator,
    output: std.ArrayList(u8) = .empty,

    fn init(alloc: Allocator) CheckpointEncoder {
        return .{ .alloc = alloc };
    }

    fn deinit(self: *CheckpointEncoder) void {
        self.output.deinit(self.alloc);
    }

    fn reserve(self: *CheckpointEncoder, additional: usize) !void {
        if (additional > contracts.max_checkpoint_payload_bytes -|
            self.output.items.len)
        {
            return error.CheckpointTooLarge;
        }
        try self.output.ensureUnusedCapacity(self.alloc, additional);
    }

    fn bytes(self: *CheckpointEncoder, value: []const u8) !void {
        try self.reserve(value.len);
        self.output.appendSliceAssumeCapacity(value);
    }

    fn sizedBytes(self: *CheckpointEncoder, value: []const u8) !void {
        const length = std.math.cast(u32, value.len) orelse
            return error.CheckpointTooLarge;
        try self.int(u32, length);
        try self.bytes(value);
    }

    fn int(self: *CheckpointEncoder, comptime T: type, value: T) !void {
        var buffer: [@sizeOf(T)]u8 = undefined;
        std.mem.writeInt(T, &buffer, value, .little);
        try self.bytes(&buffer);
    }

    fn boolean(self: *CheckpointEncoder, value: bool) !void {
        try self.int(u8, @intFromBool(value));
    }

    fn finish(self: *CheckpointEncoder) ![]u8 {
        return self.output.toOwnedSlice(self.alloc);
    }
};

const CheckpointDecoder = struct {
    input: []const u8,
    offset: usize = 0,

    fn init(input: []const u8) CheckpointDecoder {
        return .{ .input = input };
    }

    fn fixed(self: *CheckpointDecoder, length: usize) ![]const u8 {
        if (length > self.input.len -| self.offset) {
            return error.InvalidEngineCheckpoint;
        }
        const start = self.offset;
        self.offset += length;
        return self.input[start..self.offset];
    }

    fn sizedBytes(self: *CheckpointDecoder, maximum: usize) ![]const u8 {
        const length = try self.int(u32);
        if (length > maximum) return error.InvalidEngineCheckpoint;
        return self.fixed(length);
    }

    fn ownedBytes(
        self: *CheckpointDecoder,
        alloc: Allocator,
        maximum: usize,
    ) ![]u8 {
        const value = try self.sizedBytes(maximum);
        if (value.len == 0) return &.{};
        return alloc.dupe(u8, value);
    }

    fn int(self: *CheckpointDecoder, comptime T: type) !T {
        const value = try self.fixed(@sizeOf(T));
        return std.mem.readInt(T, value[0..@sizeOf(T)], .little);
    }

    fn boolean(self: *CheckpointDecoder) !bool {
        return switch (try self.int(u8)) {
            0 => false,
            1 => true,
            else => error.InvalidEngineCheckpoint,
        };
    }

    fn finished(self: CheckpointDecoder) bool {
        return self.offset == self.input.len;
    }
};

fn encodeGridState(encoder: *CheckpointEncoder, grid: Grid) !void {
    try encoder.int(u16, grid.rows);
    try encoder.int(u16, grid.cols);
    try encodeCells(encoder, grid.cells);
    try encoder.int(u16, grid.row_origin);
    try encoder.int(u16, grid.cursor_row);
    try encoder.int(u16, grid.cursor_col);
    try encoder.boolean(grid.autowrap);
    try encoder.boolean(grid.pending_wrap);
    try encoder.boolean(grid.cursor_visible);
    try encoder.int(u8, @backingInt(grid.cursor_shape));
    try encoder.boolean(grid.cursor_blinking);
    try encoder.int(u16, grid.scroll_top);
    try encoder.int(u16, grid.scroll_bottom);
    try encoder.boolean(grid.origin_mode);
    try encoder.boolean(grid.insert_mode);
    try encoder.boolean(grid.bracketed_paste);
    try encoder.int(u16, grid.mouse_modes);
    try encoder.boolean(grid.focus_tracking);
    try encoder.boolean(grid.application_cursor_keys);
    try encoder.boolean(grid.application_keypad);
    try encoder.boolean(grid.keyboard_protocol);
    for (grid.tab_stops) |stop| try encoder.boolean(stop);
    try encoder.boolean(grid.sync_active);
    try encoder.boolean(grid.defer_sync_updates);
    try encoder.sizedBytes(grid.sync_buffer.items);
    try encodeStyle(encoder, grid.current_style);
    try encoder.int(u8, @backingInt(grid.state));
    for (grid.csi_params) |param| try encoder.int(u16, param);
    try encoder.int(u8, grid.csi_param_count);
    try encoder.boolean(grid.csi_has_digit);
    try encoder.int(u8, grid.csi_private);
    try encoder.bytes(&grid.csi_intermediates);
    try encoder.int(u8, grid.csi_intermediate_count);
    try encoder.boolean(grid.osc_saw_esc);
    try encoder.sizedBytes(grid.osc_buffer.items);
    try encoder.boolean(grid.dcs_saw_esc);
    try encoder.sizedBytes(grid.dcs_buffer.items);
    var pending_utf8: @TypeOf(grid.utf8_buffer) = @splat(0);
    @memcpy(pending_utf8[0..grid.utf8_len], grid.utf8_buffer[0..grid.utf8_len]);
    try encoder.bytes(&pending_utf8);
    try encoder.int(u8, grid.utf8_len);
    try encoder.int(u8, grid.utf8_expected);
    try encodeHyperlinkPool(encoder, grid.hyperlink_pool.items);
    try encodePool(encoder, grid.combining_suffix_pool.items);
    try encoder.sizedBytes(grid.active_hyperlink_params);
    try encoder.boolean(grid.saved_normal_screen != null);
    if (grid.saved_normal_screen) |saved| try encodeSavedScreen(encoder, saved);
    try encodeOptionalSavedCursor(encoder, grid.saved_cursor);
    try encodeOptionalIndex(encoder, grid.last_printable_idx);
    const last_column_write = grid.currentLastColumnWrite();
    try encoder.boolean(last_column_write != null);
    if (last_column_write) |write| try encodeCells(encoder, &write.replaced);
}

fn encodeCells(encoder: *CheckpointEncoder, cells: []const Cell) !void {
    const count = std.math.cast(u32, cells.len) orelse
        return error.CheckpointTooLarge;
    try encoder.int(u32, count);
    for (cells) |cell| {
        try encoder.int(u32, cell.codepoint);
        try encoder.int(u8, cell.width);
        try encoder.int(u32, cell.combining_suffix_id);
        try encodeStyle(encoder, cell.style);
    }
}

fn encodeStyle(encoder: *CheckpointEncoder, style: Style) !void {
    try encodeColor(encoder, style.fg);
    try encodeColor(encoder, style.bg);
    try encoder.int(u8, @bitCast(style.flags));
    try encoder.int(u32, style.hyperlink_id);
}

fn encodeColor(encoder: *CheckpointEncoder, color: Color) !void {
    switch (color) {
        .default => try encoder.int(u8, 0),
        .indexed => |index| {
            try encoder.int(u8, 1);
            try encoder.int(u8, index);
        },
        .rgb => |rgb| {
            try encoder.int(u8, 2);
            try encoder.int(u8, rgb.r);
            try encoder.int(u8, rgb.g);
            try encoder.int(u8, rgb.b);
        },
    }
}

fn encodeHyperlinkPool(encoder: *CheckpointEncoder, pool: []const HyperlinkResource) !void {
    const count = std.math.cast(u32, pool.len) orelse
        return error.CheckpointTooLarge;
    try encoder.int(u32, count);
    for (pool) |link| {
        try encoder.sizedBytes(link.uri);
        try encoder.sizedBytes(link.params);
    }
}

fn encodePool(encoder: *CheckpointEncoder, pool: []const []u8) !void {
    const count = std.math.cast(u32, pool.len) orelse
        return error.CheckpointTooLarge;
    try encoder.int(u32, count);
    for (pool) |value| try encoder.sizedBytes(value);
}

fn encodeSavedScreen(
    encoder: *CheckpointEncoder,
    saved: SavedScreen,
) !void {
    try encoder.int(u16, saved.rows);
    try encoder.int(u16, saved.cols);
    try encodeCells(encoder, saved.cells);
    try encoder.int(u16, saved.row_origin);
    try encoder.int(u16, saved.cursor_row);
    try encoder.int(u16, saved.cursor_col);
    try encoder.boolean(saved.autowrap);
    try encoder.boolean(saved.pending_wrap);
    try encoder.boolean(saved.cursor_visible);
    try encoder.int(u8, @backingInt(saved.cursor_shape));
    try encoder.boolean(saved.cursor_blinking);
    try encodeStyle(encoder, saved.current_style);
    try encoder.sizedBytes(saved.active_hyperlink_params);
    try encodeOptionalIndex(encoder, saved.last_printable_idx);
    try encoder.int(u16, saved.scroll_top);
    try encoder.int(u16, saved.scroll_bottom);
    try encoder.boolean(saved.origin_mode);
    try encoder.boolean(saved.insert_mode);
    try encodeOptionalSavedCursor(encoder, saved.saved_cursor);
}

fn encodeOptionalSavedCursor(
    encoder: *CheckpointEncoder,
    cursor: ?SavedCursor,
) !void {
    try encoder.boolean(cursor != null);
    if (cursor) |saved| {
        try encoder.int(u16, saved.row);
        try encoder.int(u16, saved.col);
        try encoder.boolean(saved.pending_wrap);
        try encodeStyle(encoder, saved.style);
        try encoder.boolean(saved.origin_mode);
    }
}

fn encodeOptionalIndex(
    encoder: *CheckpointEncoder,
    index: ?usize,
) !void {
    try encoder.boolean(index != null);
    if (index) |value| {
        const encoded = std.math.cast(u64, value) orelse
            return error.CheckpointTooLarge;
        try encoder.int(u64, encoded);
    }
}

fn decodeGridState(
    alloc: Allocator,
    decoder: *CheckpointDecoder,
    revision: u16,
) !Grid {
    const rows = try decoder.int(u16);
    const cols = try decoder.int(u16);
    var grid = try Grid.init(alloc, cols, rows);
    errdefer grid.deinit();
    try decodeCells(decoder, grid.cells);
    grid.row_origin = try decoder.int(u16);
    grid.cursor_row = try decoder.int(u16);
    grid.cursor_col = try decoder.int(u16);
    grid.autowrap = try decoder.boolean();
    grid.pending_wrap = try decoder.boolean();
    grid.cursor_visible = try decoder.boolean();
    grid.cursor_shape = try decodeCursorShape(decoder);
    grid.cursor_blinking = try decoder.boolean();
    grid.scroll_top = try decoder.int(u16);
    grid.scroll_bottom = try decoder.int(u16);
    grid.origin_mode = try decoder.boolean();
    grid.insert_mode = try decoder.boolean();
    grid.bracketed_paste = try decoder.boolean();
    grid.mouse_modes = try decoder.int(u16);
    grid.focus_tracking = try decoder.boolean();
    grid.application_cursor_keys = try decoder.boolean();
    grid.application_keypad = try decoder.boolean();
    grid.keyboard_protocol = try decoder.boolean();
    for (grid.tab_stops) |*stop| stop.* = try decoder.boolean();
    grid.sync_active = try decoder.boolean();
    grid.defer_sync_updates = try decoder.boolean();
    grid.sync_buffer = .fromOwnedSlice(try decoder.ownedBytes(
        alloc,
        max_sync_bytes,
    ));
    grid.current_style = try decodeStyle(decoder);
    grid.state = switch (try decoder.int(u8)) {
        0 => .normal,
        1 => .escape,
        2 => .csi,
        3 => .osc,
        4 => .dcs,
        5 => if (revision >= checkpoint_escape_intermediate_revision)
            .escape_intermediate
        else
            return error.InvalidEngineCheckpoint,
        else => return error.InvalidEngineCheckpoint,
    };
    for (&grid.csi_params) |*param| param.* = try decoder.int(u16);
    grid.csi_param_count = try decoder.int(u8);
    grid.csi_has_digit = try decoder.boolean();
    grid.csi_private = try decoder.int(u8);
    @memcpy(
        &grid.csi_intermediates,
        try decoder.fixed(grid.csi_intermediates.len),
    );
    grid.csi_intermediate_count = try decoder.int(u8);
    grid.osc_saw_esc = try decoder.boolean();
    grid.osc_buffer = .fromOwnedSlice(try decoder.ownedBytes(
        alloc,
        max_string_bytes,
    ));
    grid.dcs_saw_esc = try decoder.boolean();
    grid.dcs_buffer = .fromOwnedSlice(try decoder.ownedBytes(
        alloc,
        max_string_bytes,
    ));
    @memcpy(&grid.utf8_buffer, try decoder.fixed(grid.utf8_buffer.len));
    grid.utf8_len = try decoder.int(u8);
    grid.utf8_expected = try decoder.int(u8);
    try decodeHyperlinkPool(
        decoder,
        alloc,
        &grid.hyperlink_pool,
        &grid.hyperlink_pool_bytes,
        revision,
        max_hyperlink_pool_bytes,
    );
    try decodePool(
        decoder,
        alloc,
        &grid.combining_suffix_pool,
        &grid.combining_pool_bytes,
        max_combining_pool_bytes,
    );
    grid.active_hyperlink_params = try decoder.ownedBytes(
        alloc,
        max_string_bytes,
    );
    if (try decoder.boolean()) {
        grid.saved_normal_screen = try decodeSavedScreen(
            decoder,
            alloc,
            grid.cells.len,
        );
    }
    grid.saved_cursor = try decodeOptionalSavedCursor(decoder);
    grid.last_printable_idx = try decodeOptionalIndex(decoder);
    if (revision >= checkpoint_last_column_revision and try decoder.boolean()) {
        var replaced: [2]Cell = undefined;
        try decodeCells(decoder, &replaced);
        grid.last_column_write = .{
            .idx = grid.last_printable_idx orelse return error.InvalidEngineCheckpoint,
            .replaced = replaced,
        };
    }
    return grid;
}

fn decodeCells(decoder: *CheckpointDecoder, cells: []Cell) !void {
    const count = try decoder.int(u32);
    if (count != cells.len) return error.InvalidEngineCheckpoint;
    for (cells) |*cell| {
        const codepoint = try decoder.int(u32);
        if (codepoint > std.math.maxInt(u21)) {
            return error.InvalidEngineCheckpoint;
        }
        cell.* = .{
            .codepoint = @intCast(codepoint),
            .width = try decoder.int(u8),
            .combining_suffix_id = try decoder.int(u32),
            .style = try decodeStyle(decoder),
        };
    }
}

fn decodeStyle(decoder: *CheckpointDecoder) !Style {
    const fg = try decodeColor(decoder);
    const bg = try decodeColor(decoder);
    const flags = try decoder.int(u8);
    if (flags & 0xc0 != 0) return error.InvalidEngineCheckpoint;
    return .{
        .fg = fg,
        .bg = bg,
        .flags = @bitCast(flags),
        .hyperlink_id = try decoder.int(u32),
    };
}

fn decodeColor(decoder: *CheckpointDecoder) !Color {
    return switch (try decoder.int(u8)) {
        0 => .default,
        1 => .{ .indexed = try decoder.int(u8) },
        2 => .{ .rgb = .{
            .r = try decoder.int(u8),
            .g = try decoder.int(u8),
            .b = try decoder.int(u8),
        } },
        else => error.InvalidEngineCheckpoint,
    };
}

fn decodeCursorShape(decoder: *CheckpointDecoder) !contracts.CursorShape {
    return switch (try decoder.int(u8)) {
        0 => .block,
        1 => .underline,
        2 => .bar,
        else => error.InvalidEngineCheckpoint,
    };
}

fn decodeHyperlinkPool(
    decoder: *CheckpointDecoder,
    alloc: Allocator,
    pool: *std.ArrayList(HyperlinkResource),
    byte_count: *usize,
    revision: u16,
    maximum_bytes: usize,
) !void {
    const count = try decoder.int(u32);
    if (count > max_pool_entries) return error.InvalidEngineCheckpoint;
    try pool.ensureTotalCapacity(alloc, count);
    var total: usize = 0;
    for (0..count) |_| {
        const uri = try decoder.ownedBytes(alloc, max_string_bytes);
        errdefer if (uri.len > 0) alloc.free(uri);
        const params: []const u8 = if (revision == checkpoint_legacy_revision)
            &.{}
        else
            try decoder.ownedBytes(alloc, max_string_bytes);
        errdefer if (params.len > 0) alloc.free(params);
        const entry_bytes = uri.len + params.len;
        if (uri.len == 0 or entry_bytes > maximum_bytes -| total) {
            return error.InvalidEngineCheckpoint;
        }
        pool.appendAssumeCapacity(.{ .uri = uri, .params = params });
        total += entry_bytes;
    }
    byte_count.* = total;
}

fn decodePool(
    decoder: *CheckpointDecoder,
    alloc: Allocator,
    pool: *std.ArrayList([]u8),
    byte_count: *usize,
    maximum_bytes: usize,
) !void {
    const count = try decoder.int(u32);
    if (count > max_pool_entries) return error.InvalidEngineCheckpoint;
    try pool.ensureTotalCapacity(alloc, count);
    var total: usize = 0;
    for (0..count) |_| {
        const value = try decoder.ownedBytes(alloc, max_string_bytes);
        errdefer if (value.len > 0) alloc.free(value);
        if (value.len == 0 or value.len > maximum_bytes -| total) {
            return error.InvalidEngineCheckpoint;
        }
        pool.appendAssumeCapacity(value);
        total += value.len;
    }
    byte_count.* = total;
}

fn decodeSavedScreen(
    decoder: *CheckpointDecoder,
    alloc: Allocator,
    expected_cell_count: usize,
) !SavedScreen {
    const rows = try decoder.int(u16);
    const cols = try decoder.int(u16);
    const count = std.math.mul(
        usize,
        @intCast(rows),
        @intCast(cols),
    ) catch return error.InvalidEngineCheckpoint;
    if (count != expected_cell_count) return error.InvalidEngineCheckpoint;
    const cells = try alloc.alloc(Cell, count);
    errdefer alloc.free(cells);
    try decodeCells(decoder, cells);
    const row_origin = try decoder.int(u16);
    const cursor_row = try decoder.int(u16);
    const cursor_col = try decoder.int(u16);
    const autowrap = try decoder.boolean();
    const pending_wrap = try decoder.boolean();
    const cursor_visible = try decoder.boolean();
    const cursor_shape = try decodeCursorShape(decoder);
    const cursor_blinking = try decoder.boolean();
    const current_style = try decodeStyle(decoder);
    const active_params = try decoder.sizedBytes(max_string_bytes);
    const last_printable_idx = try decodeOptionalIndex(decoder);
    const scroll_top = try decoder.int(u16);
    const scroll_bottom = try decoder.int(u16);
    const origin_mode = try decoder.boolean();
    const insert_mode = try decoder.boolean();
    const saved_cursor = try decodeOptionalSavedCursor(decoder);
    const owned_params = if (active_params.len == 0)
        &.{}
    else
        try alloc.dupe(u8, active_params);
    return .{
        .rows = rows,
        .cols = cols,
        .cells = cells,
        .row_origin = row_origin,
        .cursor_row = cursor_row,
        .cursor_col = cursor_col,
        .autowrap = autowrap,
        .pending_wrap = pending_wrap,
        .cursor_visible = cursor_visible,
        .cursor_shape = cursor_shape,
        .cursor_blinking = cursor_blinking,
        .current_style = current_style,
        .active_hyperlink_params = owned_params,
        .last_printable_idx = last_printable_idx,
        .scroll_top = scroll_top,
        .scroll_bottom = scroll_bottom,
        .origin_mode = origin_mode,
        .insert_mode = insert_mode,
        .saved_cursor = saved_cursor,
    };
}

fn decodeOptionalSavedCursor(
    decoder: *CheckpointDecoder,
) !?SavedCursor {
    if (!try decoder.boolean()) return null;
    return .{
        .row = try decoder.int(u16),
        .col = try decoder.int(u16),
        .pending_wrap = try decoder.boolean(),
        .style = try decodeStyle(decoder),
        .origin_mode = try decoder.boolean(),
    };
}

fn decodeOptionalIndex(decoder: *CheckpointDecoder) !?usize {
    if (!try decoder.boolean()) return null;
    return std.math.cast(usize, try decoder.int(u64)) orelse
        error.InvalidEngineCheckpoint;
}

fn validateHyperlinkPool(pool: []const HyperlinkResource, maximum_bytes: usize) !void {
    var total: usize = 0;
    for (pool) |link| {
        const entry_bytes = link.uri.len + link.params.len;
        if (link.uri.len == 0 or link.uri.len > max_string_bytes or
            link.params.len > max_string_bytes or
            entry_bytes > maximum_bytes -| total)
        {
            return error.InvalidEngineCheckpoint;
        }
        total += entry_bytes;
    }
}

fn validatePool(pool: []const []u8, maximum_bytes: usize) !void {
    var total: usize = 0;
    for (pool) |value| {
        if (value.len == 0 or value.len > max_string_bytes or
            value.len > maximum_bytes -| total)
        {
            return error.InvalidEngineCheckpoint;
        }
        total += value.len;
    }
}

fn validateUtf8Continuation(grid: Grid) !void {
    if (grid.utf8_len == 0) {
        if (grid.utf8_expected != 0) return error.InvalidEngineCheckpoint;
        return;
    }
    if (grid.state != .normal or grid.utf8_expected < 2) {
        return error.InvalidEngineCheckpoint;
    }
    const expected = std.unicode.utf8ByteSequenceLength(grid.utf8_buffer[0]) catch
        return error.InvalidEngineCheckpoint;
    if (expected != grid.utf8_expected) return error.InvalidEngineCheckpoint;
    var index: usize = 1;
    while (index < grid.utf8_len) : (index += 1) {
        if (grid.utf8_buffer[index] & 0xc0 != 0x80) {
            return error.InvalidEngineCheckpoint;
        }
    }
}

fn validateCells(
    cells: []const Cell,
    cols: u16,
    rows: u16,
    hyperlink_count: usize,
    combining_count: usize,
) !void {
    if (cells.len != @as(usize, cols) * @as(usize, rows)) {
        return error.InvalidEngineCheckpoint;
    }
    var row: u16 = 0;
    while (row < rows) : (row += 1) {
        const base = @as(usize, row) * @as(usize, cols);
        var col: u16 = 0;
        while (col < cols) : (col += 1) {
            const cell = cells[base + col];
            try validateStyle(cell.style, hyperlink_count);
            if (cell.combining_suffix_id > combining_count) {
                return error.InvalidEngineCheckpoint;
            }
            if (cell.codepoint != 0) {
                _ = std.unicode.utf8CodepointSequenceLength(cell.codepoint) catch
                    return error.InvalidEngineCheckpoint;
            }
            switch (cell.width) {
                0 => {
                    if (col == 0 or cell.codepoint != 0 or
                        cell.combining_suffix_id != 0)
                    {
                        return error.InvalidEngineCheckpoint;
                    }
                    const lead = cells[base + col - 1];
                    if (lead.width != 2 or !lead.style.eql(cell.style)) {
                        return error.InvalidEngineCheckpoint;
                    }
                },
                1 => if (cell.codepoint == 0) {
                    return error.InvalidEngineCheckpoint;
                },
                2 => {
                    if (cell.codepoint == 0 or col + 1 >= cols) {
                        return error.InvalidEngineCheckpoint;
                    }
                    const continuation = cells[base + col + 1];
                    if (continuation.width != 0 or
                        continuation.codepoint != 0 or
                        continuation.combining_suffix_id != 0 or
                        !continuation.style.eql(cell.style))
                    {
                        return error.InvalidEngineCheckpoint;
                    }
                },
                else => return error.InvalidEngineCheckpoint,
            }
        }
    }
}

fn validateStyle(style: Style, hyperlink_count: usize) !void {
    if (style.hyperlink_id > hyperlink_count) {
        return error.InvalidEngineCheckpoint;
    }
}

fn validateSavedCursor(cursor: SavedCursor, grid: Grid) !void {
    return validateSavedCursorForDimensions(
        cursor,
        grid.rows,
        grid.cols,
        grid.hyperlink_pool.items.len,
    );
}

fn validateSavedCursorForDimensions(
    cursor: SavedCursor,
    rows: u16,
    cols: u16,
    hyperlink_count: usize,
) !void {
    if (cursor.row == 0 or cursor.row > rows or
        cursor.col == 0 or cursor.col > cols)
    {
        return error.InvalidEngineCheckpoint;
    }
    try validateStyle(cursor.style, hyperlink_count);
}

fn initializeTabStops(stops: []bool) void {
    @memset(stops, false);
    var index: usize = 8;
    while (index < stops.len) : (index += 8) stops[index] = true;
}

fn appendBounded(
    list: *std.ArrayList(u8),
    alloc: Allocator,
    byte: u8,
    limit: usize,
) !void {
    if (list.items.len >= limit) return error.ControlStringTooLarge;
    try list.append(alloc, byte);
}

fn isBlankCell(cell: Cell) bool {
    return cell.width == 1 and
        cell.codepoint == ' ' and
        cell.combining_suffix_id == 0;
}

fn renderStyle(style: Style) contracts.CellStyle {
    return .{
        .foreground = renderColor(style.fg),
        .background = renderColor(style.bg),
        .bold = style.flags.bold,
        .faint = style.flags.dim,
        .italic = style.flags.italic,
        .underline = style.flags.underline,
        .inverse = style.flags.reverse,
        .strikethrough = style.flags.strike,
    };
}

fn renderColor(color: Color) contracts.CellColor {
    return switch (color) {
        .default => .default,
        .indexed => |index| .{ .indexed = index },
        .rgb => |rgb| .{ .rgb = .{
            .red = rgb.r,
            .green = rgb.g,
            .blue = rgb.b,
        } },
    };
}

fn physicalRowIndex(origin: u16, logical_row: u16, rows: u16) usize {
    std.debug.assert(rows > 0);
    std.debug.assert(origin < rows);
    std.debug.assert(logical_row < rows);
    const index = @as(usize, origin) + @as(usize, logical_row);
    return if (index < rows) index else index - rows;
}

fn cellsEqual(a_grid: Grid, a: Cell, b_grid: Grid, b: Cell) bool {
    if (a.codepoint != b.codepoint or a.width != b.width or !a.style.eql(b.style)) {
        return false;
    }
    if (a.combining_suffix_id == 0 or b.combining_suffix_id == 0) {
        if (a.combining_suffix_id != b.combining_suffix_id) return false;
    } else {
        const a_suffix = a_grid.combiningSuffix(a.combining_suffix_id) orelse return false;
        const b_suffix = b_grid.combiningSuffix(b.combining_suffix_id) orelse return false;
        if (!std.mem.eql(u8, a_suffix, b_suffix)) return false;
    }
    if (a.style.hyperlink_id == 0) return true;
    const a_url = a_grid.hyperlinkUrl(a.style.hyperlink_id) orelse return false;
    const b_url = b_grid.hyperlinkUrl(b.style.hyperlink_id) orelse return false;
    const a_params = a_grid.hyperlinkParams(a.style.hyperlink_id) orelse return false;
    const b_params = b_grid.hyperlinkParams(b.style.hyperlink_id) orelse return false;
    return std.mem.eql(u8, a_url, b_url) and std.mem.eql(u8, a_params, b_params);
}

fn hasVariationSelector(suffix: []const u8) bool {
    return std.mem.find(u8, suffix, "\u{FE0E}") != null or std.mem.find(u8, suffix, "\u{FE0F}") != null;
}

fn hasShiftedWideCellOverlap(
    prev: Grid,
    next: Grid,
    row: u16,
    first: u16,
    last: u16,
) bool {
    const prev_base = prev.rowBase(row);
    const next_base = next.rowBase(row);
    var col = first;
    while (col <= last) : (col += 1) {
        const prev_lead = wideCellLead(prev.cells, prev_base, col);
        const next_lead = wideCellLead(next.cells, next_base, col);
        if (prev_lead != null and next_lead != null and prev_lead.? != next_lead.?) {
            return true;
        }
    }
    return false;
}

fn wideCellLead(cells: []const Cell, row_base: usize, col: u16) ?u16 {
    const idx = row_base + @as(usize, col - 1);
    return switch (cells[idx].width) {
        2 => col,
        0 => if (col > 1 and cells[idx - 1].width == 2) col - 1 else null,
        else => null,
    };
}

fn markHyperlinkId(remap: []u32, id: u32) !void {
    if (id == 0) return;
    if (id >= remap.len) return error.InvalidEngineCheckpoint;
    remap[id] = 1;
}

fn applyHyperlinkRemap(style: *Style, remap: []const u32) void {
    if (style.hyperlink_id != 0) style.hyperlink_id = remap[style.hyperlink_id];
}

fn emitHyperlinkTransition(out: *std.Io.Writer, grid: Grid, prev_id: u32, next_id: u32) !void {
    if (next_id == 0) {
        try out.writeAll("\x1b]8;;\x1b\\");
        return;
    }
    const url = grid.hyperlinkUrl(next_id) orelse {
        if (prev_id != 0) try out.writeAll("\x1b]8;;\x1b\\");
        return;
    };
    const params = grid.hyperlinkParams(next_id) orelse {
        if (prev_id != 0) try out.writeAll("\x1b]8;;\x1b\\");
        return;
    };
    try emitHyperlinkOpen(out, params, url);
}

fn emitHyperlinkOpen(
    out: *std.Io.Writer,
    params: []const u8,
    url: []const u8,
) !void {
    try out.writeAll("\x1b]8;");
    try out.writeAll(params);
    try out.writeByte(';');
    try out.writeAll(url);
    try out.writeAll("\x1b\\");
}

fn emitSgrTransition(out: *std.Io.Writer, next: Style) !void {
    try out.writeAll("\x1b[0m");
    if (next.flags.bold) try out.writeAll("\x1b[1m");
    if (next.flags.dim) try out.writeAll("\x1b[2m");
    if (next.flags.italic) try out.writeAll("\x1b[3m");
    if (next.flags.underline) try out.writeAll("\x1b[4m");
    if (next.flags.reverse) try out.writeAll("\x1b[7m");
    if (next.flags.strike) try out.writeAll("\x1b[9m");
    try emitColor(out, next.fg, .fg);
    try emitColor(out, next.bg, .bg);
}

pub var colors_enabled: bool = true;

pub fn writeWithoutColors(out: *std.Io.Writer, bytes: []const u8) !void {
    var index: usize = 0;
    while (std.mem.findScalarPos(u8, bytes, index, 0x1b)) |escape| {
        try out.writeAll(bytes[index..escape]);
        const params_end = sgrParamsEnd(bytes, escape) orelse {
            try out.writeByte(0x1b);
            index = escape + 1;
            continue;
        };
        try writeSgrWithoutColors(out, bytes[escape + 2 .. params_end]);
        index = params_end + 1;
    }
    try out.writeAll(bytes[index..]);
}

fn sgrParamsEnd(bytes: []const u8, start: usize) ?usize {
    if (start + 1 >= bytes.len or bytes[start + 1] != '[') return null;
    var index = start + 2;
    while (index < bytes.len) : (index += 1) {
        switch (bytes[index]) {
            '0'...'9', ';', ':' => {},
            'm' => return index,
            else => return null,
        }
    }
    return null;
}

fn writeSgrWithoutColors(out: *std.Io.Writer, params: []const u8) !void {
    if (params.len == 0) return out.writeAll("\x1b[m");
    var kept: usize = 0;
    var color_operands: usize = 0;
    var groups = std.mem.splitScalar(u8, params, ';');
    while (groups.next()) |group| {
        if (color_operands > 0) {
            color_operands -= 1;
            continue;
        }
        const head = group[0 .. std.mem.findScalar(u8, group, ':') orelse group.len];
        const value = std.fmt.parseUnsigned(u16, head, 10) catch 0;
        switch (value) {
            30...37, 39, 40...47, 49, 59, 90...97, 100...107 => continue,
            38, 48, 58 => {
                if (head.len == group.len) {
                    const mode = groups.peek() orelse "";
                    color_operands = if (std.mem.eql(u8, mode, "5")) 2 else if (std.mem.eql(u8, mode, "2")) 4 else 0;
                }
                continue;
            },
            else => {},
        }
        try out.writeAll(if (kept == 0) "\x1b[" else ";");
        try out.writeAll(group);
        kept += 1;
    }
    if (kept > 0) try out.writeByte('m');
}

const ColorChannel = enum { fg, bg };

fn emitColor(out: *std.Io.Writer, color: Color, channel: ColorChannel) !void {
    switch (color) {
        .default => {},
        .indexed => |i| {
            if (i < 8) {
                const base: u16 = if (channel == .fg) 30 else 40;
                try out.print("\x1b[{d}m", .{base + @as(u16, i)});
            } else if (i < 16) {
                const base: u16 = if (channel == .fg) 90 else 100;
                try out.print("\x1b[{d}m", .{base + @as(u16, i) - 8});
            } else {
                const prefix: u16 = if (channel == .fg) 38 else 48;
                try out.print("\x1b[{d};5;{d}m", .{ prefix, i });
            }
        },
        .rgb => |rgb| {
            const prefix: u16 = if (channel == .fg) 38 else 48;
            try out.print("\x1b[{d};2;{d};{d};{d}m", .{ prefix, rgb.r, rgb.g, rgb.b });
        },
    }
}

fn emitCodepoint(out: *std.Io.Writer, cp: u21) !void {
    var buf: [4]u8 = undefined;
    const cp_resolved: u21 = if (cp == 0) ' ' else cp;
    const n = std.unicode.utf8Encode(cp_resolved, &buf) catch blk: {
        buf[0] = ' ';
        break :blk 1;
    };
    try out.writeAll(buf[0..n]);
}

fn clamp(v: u16, lo: u16, hi: u16) u16 {
    if (hi < lo) return lo;
    if (v < lo) return lo;
    if (v > hi) return hi;
    return v;
}

fn clampSub(v: u16, sub: u16, lo: u16) u16 {
    if (sub >= v) return lo;
    const r = v - sub;
    return if (r < lo) lo else r;
}

const DecodedRune = struct { codepoint: u21, len: usize };

fn allUtf8Continuations(bytes: []const u8) bool {
    for (bytes) |byte| {
        if (byte & 0xc0 != 0x80) return false;
    }
    return true;
}

fn decodeUtf8(bytes: []const u8, start: usize) DecodedRune {
    const b = bytes[start];
    const seq_len = std.unicode.utf8ByteSequenceLength(b) catch 1;
    if (seq_len <= 1 or start + seq_len > bytes.len) {
        return .{
            .codepoint = if (b < 0x80) b else 0xfffd,
            .len = 1,
        };
    }
    const slice = bytes[start .. start + seq_len];
    const cp = display_width.decodeUtf8Sequence(slice) catch
        return .{ .codepoint = 0xfffd, .len = 1 };
    return .{ .codepoint = cp, .len = seq_len };
}

fn repairWideCells(cells: []Cell, cols: u16, rows: u16) void {
    var row: u16 = 0;
    while (row < rows) : (row += 1) {
        const row_base = @as(usize, row) * @as(usize, cols);
        var col: u16 = 0;
        while (col < cols) : (col += 1) {
            const idx = row_base + @as(usize, col);
            switch (cells[idx].width) {
                0 => {
                    if (col == 0 or
                        cells[idx].codepoint != 0 or
                        cells[idx].combining_suffix_id != 0 or
                        cells[idx - 1].width != 2 or
                        !cells[idx].style.eql(cells[idx - 1].style))
                    {
                        cells[idx] = .{};
                    }
                },
                1 => {},
                2 => {
                    if (col + 1 >= cols or
                        cells[idx + 1].width != 0 or
                        cells[idx + 1].codepoint != 0 or
                        cells[idx + 1].combining_suffix_id != 0 or
                        !cells[idx + 1].style.eql(cells[idx].style))
                    {
                        cells[idx] = .{};
                    }
                },
                else => cells[idx] = .{},
            }
        }
    }
}

const testing = std.testing;
