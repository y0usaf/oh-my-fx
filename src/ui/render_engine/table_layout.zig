const std = @import("std");
const display_width = @import("../../core/shared/display_width.zig");

pub const whole_word_cells: usize = 16;

pub const min_column_cells: usize = 3;

const long_token_cells: usize = 20;

pub const token_break_marks = "/-_,";

pub const closing_punctuation = ",.;:)]}!?";

pub const Layout = enum {
    boxed,
    borderless,
    cards,
};

pub const Column = struct {
    natural: usize = 0,
    word: usize = 0,
    piece: usize = 0,
    body_words: usize = 0,
    long_words: usize = 0,

    pub fn addCell(column: *Column, cell: []const u8, is_body: bool) void {
        const words = cellWords(cell);
        column.natural = @max(column.natural, display_width.visibleWidthIgnoringAnsi(cell));
        column.word = @max(column.word, words.longest);
        column.piece = @max(column.piece, words.longest_piece);
        if (is_body) {
            column.body_words += words.count;
            column.long_words += words.long;
        }
    }

    pub fn need(column: Column) usize {
        const kept = @max(@min(column.piece, whole_word_cells), min_column_cells);
        return @min(kept, column.natural);
    }

    fn tokenHeavy(column: Column) bool {
        return column.long_words > 0 and column.long_words * 2 >= column.body_words;
    }
};

pub const borderless_gap_cells: usize = 2;

fn boxedFrameCells(count: usize) usize {
    return count * 3 + 1;
}

fn borderlessGapCells(count: usize) usize {
    return borderless_gap_cells * (count -| 1);
}

pub fn choose(columns: []const Column, cols: usize, widths: []usize) Layout {
    std.debug.assert(columns.len > 0 and columns.len == widths.len);
    if (fitWidths(columns, cols, boxedFrameCells(columns.len), widths)) return .boxed;
    if (fitWidths(columns, cols, borderlessGapCells(columns.len), widths)) return .borderless;
    return .cards;
}

const column_open = std.math.maxInt(usize);

const scale_bits = 16;

fn fitWidths(columns: []const Column, cols: usize, frame: usize, widths: []usize) bool {
    if (cols <= frame) return false;
    const available = cols - frame;

    var natural_total: usize = 0;
    var need_total: usize = 0;
    for (columns, widths) |column, *width| {
        width.* = column.natural;
        natural_total += column.natural;
        need_total += column.need();
    }
    if (natural_total <= available) return true;
    if (need_total > available) return false;

    @memset(widths, column_open);
    var open: OpenColumns = .{ .count = columns.len, .need_total = need_total };
    const heavy_settled = settleTokenHeavyColumns(columns, available, widths, &open);
    settleColumnsWithinShare(columns, available, widths, &open);
    const word_cap = @max(whole_word_cells, (available - open.settled_total) / @max(open.count, 1));

    var word_total = open.settled_total;
    for (columns, widths) |column, width| {
        if (width == column_open) word_total += columnSpan(column, false, word_cap).base;
    }
    const break_words = word_total > available;

    var low: u64 = 0;
    var high: u64 = (@as(u64, available) + 1) << scale_bits;
    while (high - low > 1) {
        const middle = low + (high - low) / 2;
        if (open.settled_total + openColumnsWidth(columns, widths, break_words, middle, word_cap) <= available) {
            low = middle;
        } else {
            high = middle;
        }
    }
    var assigned = open.settled_total;
    for (columns, widths) |column, *width| {
        if (width.* != column_open) continue;
        width.* = scaledColumnWidth(column, break_words, low, word_cap);
        assigned += width.*;
    }
    while (assigned < available) {
        const before = assigned;
        for (columns, widths) |column, *width| {
            if (assigned == available) break;
            if (heavy_settled and column.tokenHeavy()) continue;
            if (width.* >= columnSpan(column, break_words, word_cap).target) continue;
            width.* += 1;
            assigned += 1;
        }
        if (assigned == before) break;
    }
    return true;
}

const OpenColumns = struct {
    count: usize,
    need_total: usize,
    settled_total: usize = 0,

    fn canSettle(open: OpenColumns, available: usize, column: Column, width: usize) bool {
        return open.settled_total + width + (open.need_total - column.need()) <= available;
    }

    fn settle(open: *OpenColumns, column: Column, width: usize) void {
        open.settled_total += width;
        open.need_total -= column.need();
        open.count -= 1;
    }
};

fn settleTokenHeavyColumns(columns: []const Column, available: usize, widths: []usize, open: *OpenColumns) bool {
    const token_cap = available / columns.len;
    var heavy_count: usize = 0;
    var heavy_kept_total: usize = 0;
    var other_natural_total: usize = 0;
    var other_need_total: usize = 0;
    for (columns) |column| {
        if (column.tokenHeavy()) {
            heavy_count += 1;
            heavy_kept_total += keptTokenWidth(column, token_cap);
        } else {
            other_natural_total += column.natural;
            other_need_total += column.need();
        }
    }
    if (heavy_count == 0 or heavy_count == columns.len) return false;
    const settle_heavy = heavy_kept_total + other_natural_total > available;
    if (settle_heavy and heavy_kept_total + other_need_total > available) return false;
    for (columns, widths) |column, *width| {
        if (column.tokenHeavy() != settle_heavy) continue;
        width.* = if (settle_heavy) keptTokenWidth(column, token_cap) else column.natural;
        open.settle(column, width.*);
    }
    return settle_heavy;
}

fn keptTokenWidth(column: Column, token_cap: usize) usize {
    const kept = @max(whole_word_cells, @min(column.word, token_cap));
    return @min(column.natural, kept);
}

fn settleColumnsWithinShare(columns: []const Column, available: usize, widths: []usize, open: *OpenColumns) void {
    var settled_any = true;
    while (settled_any and open.count > 0) {
        settled_any = false;
        const share = (available - open.settled_total) / open.count;
        for (columns, widths) |column, *width| {
            if (width.* != column_open or column.natural > share) continue;
            if (!open.canSettle(available, column, column.natural)) continue;
            width.* = column.natural;
            open.settle(column, column.natural);
            settled_any = true;
        }
    }
}

fn openColumnsWidth(columns: []const Column, widths: []const usize, break_words: bool, scale: u64, word_cap: usize) usize {
    var total: usize = 0;
    for (columns, widths) |column, width| {
        if (width == column_open) total += scaledColumnWidth(column, break_words, scale, word_cap);
    }
    return total;
}

fn scaledColumnWidth(column: Column, break_words: bool, scale: u64, word_cap: usize) usize {
    const span = columnSpan(column, break_words, word_cap);
    const scaled = (@as(u128, column.natural) * scale) >> scale_bits;
    if (scaled >= span.target) return span.target;
    return @max(span.base, @as(usize, @intCast(scaled)));
}

const ColumnSpan = struct { base: usize, target: usize };

fn columnSpan(column: Column, break_words: bool, word_cap: usize) ColumnSpan {
    const word = @max(column.need(), @min(column.word, column.natural));
    return if (break_words)
        .{ .base = column.need(), .target = word }
    else
        .{ .base = @max(column.need(), @min(word, word_cap)), .target = column.natural };
}

const CellWords = struct {
    longest: usize = 0,
    longest_piece: usize = 0,
    count: usize = 0,
    long: usize = 0,

    fn addWord(words: *CellWords, width: usize, last_piece: usize) void {
        words.longest_piece = @max(words.longest_piece, last_piece);
        if (width == 0) return;
        words.longest = @max(words.longest, width);
        words.count += 1;
        words.long += @intFromBool(width >= long_token_cells);
    }
};

fn cellWords(text: []const u8) CellWords {
    var words: CellWords = .{};
    var word: usize = 0;
    var piece: usize = 0;
    var units: usize = 0;
    var piece_at_mark: ?usize = null;
    var index: usize = 0;
    while (index < text.len) {
        if (text[index] == 0x1b) {
            index = @max(display_width.ansiSequenceEnd(text, index), index + 1);
            continue;
        }
        if (text[index] == ' ' or text[index] == '\t') {
            words.addWord(word, piece);
            word = 0;
            piece = 0;
            units = 0;
            piece_at_mark = null;
            index += 1;
            continue;
        }
        const unit = display_width.displayUnitAt(text, index);
        const ascii = unit.byte_len == 1;
        if (piece_at_mark) |ended| {
            if (!(ascii and std.mem.findScalar(u8, closing_punctuation, text[index]) != null)) {
                words.longest_piece = @max(words.longest_piece, ended);
                piece -= ended;
                piece_at_mark = null;
            }
        }
        word += unit.cell_width;
        piece += unit.cell_width;
        if (unit.cell_width > 0) units += 1;
        if (ascii and units > 1 and std.mem.findScalar(u8, token_break_marks, text[index]) != null) piece_at_mark = piece;
        index += @max(unit.byte_len, 1);
    }
    words.addWord(word, piece);
    return words;
}

fn longestPiece(text: []const u8) usize {
    return cellWords(text).longest_piece;
}

fn testColumn(natural: usize, word: usize) Column {
    return .{ .natural = natural, .word = word, .piece = word };
}

fn randomColumns(random: std.Random, buffer: []Column) []Column {
    const count = random.intRangeAtMost(usize, 1, buffer.len);
    for (buffer[0..count]) |*item| {
        const natural = random.intRangeAtMost(usize, 1, 90);
        const word = random.intRangeAtMost(usize, 1, natural);
        item.* = .{
            .natural = natural,
            .word = word,
            .piece = random.intRangeAtMost(usize, 1, word),
            .body_words = random.intRangeAtMost(usize, 1, 12),
            .long_words = random.intRangeAtMost(usize, 0, 6),
        };
    }
    return buffer[0..count];
}

fn layoutOrder(layout: Layout) u2 {
    return @backingInt(layout);
}

test "a grid keeps every column between its need and its natural width, and fills the width" {
    var prng = std.Random.DefaultPrng.init(0x7ab1e);
    var buffer: [12]Column = undefined;
    var widths: [12]usize = undefined;
    for (0..20000) |_| {
        const columns = randomColumns(prng.random(), &buffer);
        const cols = prng.random().intRangeAtMost(usize, 1, 260);
        const layout = choose(columns, cols, widths[0..columns.len]);
        if (layout == .cards) continue;
        const frame = if (layout == .boxed) boxedFrameCells(columns.len) else borderlessGapCells(columns.len);
        var total: usize = 0;
        var natural_total: usize = 0;
        for (columns, widths[0..columns.len]) |item, width| {
            try std.testing.expect(width >= item.need() and width <= item.natural);
            total += width;
            natural_total += item.natural;
        }
        try std.testing.expectEqual(@min(natural_total, cols - frame), total);
    }
}

test "a wider screen never gives a table a narrower layout" {
    var prng = std.Random.DefaultPrng.init(0xc015);
    var buffer: [12]Column = undefined;
    var widths: [12]usize = undefined;
    for (0..2000) |_| {
        const columns = randomColumns(prng.random(), &buffer);
        var previous = choose(columns, 1, widths[0..columns.len]);
        for (2..260) |cols| {
            const layout = choose(columns, cols, widths[0..columns.len]);
            try std.testing.expect(layoutOrder(layout) <= layoutOrder(previous));
            previous = layout;
        }
    }
}

test "a growing table never moves back to a wider layout" {
    var prng = std.Random.DefaultPrng.init(0x5747);
    var buffer: [12]Column = undefined;
    var widths: [12]usize = undefined;
    for (0..2000) |_| {
        const columns = randomColumns(prng.random(), &buffer);
        const cols = prng.random().intRangeAtMost(usize, 10, 200);
        var previous = choose(columns, cols, widths[0..columns.len]);
        for (0..20) |_| {
            const item = &columns[prng.random().uintLessThan(usize, columns.len)];
            item.natural += prng.random().intRangeAtMost(usize, 0, 12);
            item.word = @min(item.natural, item.word + prng.random().intRangeAtMost(usize, 0, 8));
            item.piece = @min(item.word, item.piece + prng.random().intRangeAtMost(usize, 0, 6));
            const layout = choose(columns, cols, widths[0..columns.len]);
            try std.testing.expect(layoutOrder(layout) >= layoutOrder(previous));
            previous = layout;
        }
    }
}

test "choose keeps short columns whole and gives longer text more room" {
    var widths: [3]usize = undefined;
    const wide = [_]Column{ testColumn(1, 1), testColumn(20, 8), testColumn(30, 9) };
    try std.testing.expectEqual(Layout.boxed, choose(&wide, 70, &widths));
    try std.testing.expectEqualSlices(usize, &.{ 1, 20, 30 }, &widths);

    const long = [_]Column{ testColumn(1, 1), testColumn(90, 24), testColumn(170, 14) };
    try std.testing.expectEqual(Layout.boxed, choose(&long, 100, &widths));
    try std.testing.expectEqualSlices(usize, &.{ 1, 31, 58 }, &widths);

    try std.testing.expectEqual(Layout.boxed, choose(&long, 60, &widths));
    try std.testing.expectEqualSlices(usize, &.{ 1, 24, 25 }, &widths);

    try std.testing.expectEqual(Layout.borderless, choose(&long, 40, &widths));
    try std.testing.expectEqual(Layout.cards, choose(&long, 34, &widths));
}

test "a column that fits an even share settles only while the others keep their needs" {
    var widths: [3]usize = undefined;
    const columns = [_]Column{ testColumn(13, 4), testColumn(50, 16), testColumn(50, 16) };
    try std.testing.expectEqual(Layout.boxed, choose(&columns, 49, &widths));
    try std.testing.expectEqualSlices(usize, &.{ 5, 17, 17 }, &widths);
}

test "a column keeps at least three cells unless its text is narrower" {
    try std.testing.expectEqual(@as(usize, 3), testColumn(40, 1).need());
    try std.testing.expectEqual(@as(usize, 2), testColumn(2, 2).need());
    try std.testing.expectEqual(@as(usize, 16), testColumn(40, 40).need());
    try std.testing.expect(min_column_cells >= @import("../../core/shared/text_utils.zig").min_secret_cell_piece_bytes);
}

test "a borderless gap is at least the gap that /trace splits a row's cells at" {
    try std.testing.expect(borderless_gap_cells >= @import("../../core/shared/text_utils.zig").column_gap_spaces);
}

test "longestPiece splits at spaces and after path marks, and keeps closing marks with the word" {
    try std.testing.expectEqual(@as(usize, 8), longestPiece("Failure Mode (Source-Verified on 48785e1)"));
    try std.testing.expectEqual(@as(usize, 9), longestPiece("crates/pg-gateway/src/http/pg.rs:290"));
    try std.testing.expectEqual(@as(usize, 7), longestPiece("src/agent/tools/,"));
    try std.testing.expectEqual(@as(usize, 4), longestPiece("-v -x /usr"));
    try std.testing.expectEqual(@as(usize, 10), longestPiece("\x1b[1mこんにちは\x1b[22m"));
    try std.testing.expectEqual(@as(usize, 0), longestPiece("   "));
}

test "cellWords counts long tokens by display width" {
    const nineteen = cellWords("aaaaaaaaaaaaaaaaaaa");
    try std.testing.expectEqual(@as(usize, 19), nineteen.longest);
    try std.testing.expectEqual(@as(usize, 0), nineteen.long);

    const twenty = cellWords("aaaaaaaaaaaaaaaaaaaa");
    try std.testing.expectEqual(@as(usize, 20), twenty.longest);
    try std.testing.expectEqual(@as(usize, 1), twenty.count);
    try std.testing.expectEqual(@as(usize, 1), twenty.long);

    const wide = cellWords("表表表表表表表表表表");
    try std.testing.expectEqual(@as(usize, 20), wide.longest);
    try std.testing.expectEqual(@as(usize, 1), wide.long);

    const zero_width = cellWords("a \u{200B} b");
    try std.testing.expectEqual(@as(usize, 2), zero_width.count);
    try std.testing.expectEqual(@as(usize, 1), zero_width.longest);

    try std.testing.expectEqual(@as(usize, 2), cellWords("  a  b  ").count);

    const styled = cellWords("\x1b[1m" ++ "aaaaaaaaaaaaaaaaaaaa" ++ "\x1b[0m");
    try std.testing.expectEqual(@as(usize, 20), styled.longest);
    try std.testing.expectEqual(@as(usize, 1), styled.long);
}

test "a token-heavy column keeps its longest token up to an even share" {
    var widths: [2]usize = undefined;
    const path = Column{ .natural = 42, .word = 42, .piece = 11, .body_words = 2, .long_words = 2 };
    const why = Column{ .natural = 89, .word = 10, .piece = 10, .body_words = 30, .long_words = 0 };
    try std.testing.expectEqual(Layout.boxed, choose(&.{ path, why }, 60, &widths));
    try std.testing.expectEqualSlices(usize, &.{ 26, 27 }, &widths);
    try std.testing.expectEqual(Layout.boxed, choose(&.{ path, why }, 100, &widths));
    try std.testing.expectEqualSlices(usize, &.{ 42, 51 }, &widths);
    try std.testing.expectEqual(Layout.boxed, choose(&.{ path, why }, 120, &widths));
    try std.testing.expectEqualSlices(usize, &.{ 42, 71 }, &widths);
    const tokens = Column{ .natural = 60, .word = 30, .piece = 10, .body_words = 2, .long_words = 2 };
    const prose = Column{ .natural = 50, .word = 10, .piece = 10 };
    try std.testing.expectEqual(Layout.boxed, choose(&.{ tokens, prose }, 107, &widths));
    try std.testing.expectEqualSlices(usize, &.{ 50, 50 }, &widths);
}

test "leftover cells go to the open prose column, not to a settled token-heavy column" {
    const columns = [_]Column{
        .{ .natural = 102, .word = 44, .piece = 3, .body_words = 2, .long_words = 2 },
        .{ .natural = 60, .word = 57, .piece = 3 },
        .{ .natural = 24, .word = 22, .piece = 3 },
    };
    var widths: [3]usize = undefined;
    try std.testing.expectEqual(Layout.boxed, choose(&columns, 39, &widths));
    try std.testing.expectEqualSlices(usize, &.{ 16, 10, 3 }, &widths);
}
