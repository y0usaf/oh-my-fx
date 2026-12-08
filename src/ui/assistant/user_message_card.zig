const std = @import("std");
const build_checkpoint = @import("../render_engine/build_checkpoint.zig");
const display_width = @import("../../core/shared/display_width.zig");
const io_mod = @import("../../core/shared/io.zig");
const types = @import("../../core/shared/types.zig");
const image_attachments = @import("../../core/images/image_attachments.zig");
const visual_layout = @import("../input/visual_layout.zig");
const text_utils = @import("../../core/shared/text_utils.zig");
const vt_emulator = @import("../../core/terminal/engine.zig");

pub const Rgb = struct { r: u8, g: u8, b: u8 };

const shared_theme = @import("../../core/shared/theme.zig");

const reset_style = "\x1b[0m";
const prompt_text_style = "\x1b[1m";
const erase_cells_format = "\x1b[{d}X";
const default_background_style = "\x1b[49m";
const default_colors_style = "\x1b[39;49m";
const user_turn_rail = "┃";
const osc8_prefix = "\x1b]8;;";
const osc8_terminator = "\x1b\\";
const osc8_close = osc8_prefix ++ osc8_terminator;

const dark_fill_fallback = "\x1b[48;5;236m";
const light_fill_fallback = "\x1b[48;5;255m";
const guessed_dark_fill = dark_fill_fallback ++ "\x1b[38;5;255m";
const guessed_light_fill = light_fill_fallback ++ "\x1b[38;5;235m";
const dark_tint_percent: u16 = 8;
const light_tint_percent: u16 = 5;
const fill_style_capacity = @max("\x1b[48;2;255;255;255m".len, guessed_dark_fill.len, guessed_light_fill.len);

const CardStyles = struct {
    marker: []const u8,
    accent: []const u8,
    filled: bool = false,
    fill_sets_foreground: bool = false,
    palette_only: bool = false,
    generation: u32 = 0,
    fill_buf: [fill_style_capacity]u8,
    fill_len: usize,

    fn init(marker: []const u8, accent: []const u8, fill_style: []const u8) CardStyles {
        var styles: CardStyles = .{ .marker = marker, .accent = accent, .fill_buf = undefined, .fill_len = fill_style.len };
        @memcpy(styles.fill_buf[0..fill_style.len], fill_style);
        return styles;
    }

    fn fill(self: *const CardStyles) []const u8 {
        if (!self.filled) return "";
        return self.fill_buf[0..self.fill_len];
    }
};

var styles_mutex: std.Io.Mutex = .init;
var active_styles: CardStyles = .init(
    shared_theme.fx_dark.user_card_marker_style,
    shared_theme.fx_dark.user_card_accent_style,
    dark_fill_fallback,
);

pub fn setStyle(light: bool, terminal_bg: ?Rgb) void {
    applyTheme(shared_theme.builtin(light), terminal_bg, true);
}

pub fn applyTheme(theme: shared_theme.Theme, terminal_bg: ?Rgb, truecolor: bool) void {
    var fill_buf: [fill_style_capacity]u8 = undefined;
    var styles: CardStyles = .init(
        theme.user_card_marker_style,
        theme.user_card_accent_style,
        cardFillStyle(theme.light, terminal_bg, truecolor, &fill_buf),
    );
    styles.fill_sets_foreground = terminal_bg == null;
    styles.palette_only = theme.palette_only;
    styles_mutex.lockUncancelable(io_mod.getIo());
    defer styles_mutex.unlock(io_mod.getIo());
    const filled = active_styles.filled;
    const generation = active_styles.generation;
    active_styles = styles;
    active_styles.filled = filled;
    active_styles.generation = generation +% 1;
}

pub fn setFillEnabled(enabled: bool) void {
    styles_mutex.lockUncancelable(io_mod.getIo());
    defer styles_mutex.unlock(io_mod.getIo());
    if (active_styles.filled == enabled) return;
    active_styles.filled = enabled;
    active_styles.generation +%= 1;
}

pub fn stylesGeneration() u32 {
    styles_mutex.lockUncancelable(io_mod.getIo());
    defer styles_mutex.unlock(io_mod.getIo());
    return active_styles.generation;
}

pub fn fillEnabled() bool {
    styles_mutex.lockUncancelable(io_mod.getIo());
    defer styles_mutex.unlock(io_mod.getIo());
    return active_styles.filled;
}

fn currentStyles() CardStyles {
    styles_mutex.lockUncancelable(io_mod.getIo());
    defer styles_mutex.unlock(io_mod.getIo());
    var styles = active_styles;
    if (!vt_emulator.colors_enabled or styles.palette_only) styles.filled = false;
    return styles;
}

pub fn promptMarkerStyle() []const u8 {
    return currentStyles().marker;
}

fn cardFillStyle(
    light: bool,
    terminal_bg: ?Rgb,
    truecolor: bool,
    buf: *[fill_style_capacity]u8,
) []const u8 {
    const bg = terminal_bg orelse return if (light) guessed_light_fill else guessed_dark_fill;
    const fallback = if (light) light_fill_fallback else dark_fill_fallback;
    if (!truecolor) return fallback;
    const target: u8 = if (light) 0 else 255;
    const percent = if (light) light_tint_percent else dark_tint_percent;
    var writer: std.Io.Writer = .fixed(buf);
    writer.print("\x1b[48;2;{d};{d};{d}m", .{
        tintChannel(bg.r, target, percent),
        tintChannel(bg.g, target, percent),
        tintChannel(bg.b, target, percent),
    }) catch return fallback;
    return writer.buffered();
}

fn tintChannel(value: u8, target: u8, percent: u16) u8 {
    const kept: u16 = 100 - percent;
    return @intCast((@as(u16, value) * kept + @as(u16, target) * percent) / 100);
}

fn cardTextWidth(cols: u16, filled: bool) usize {
    const last_text_column = if (filled) cols -| fill_edge_columns else cols;
    return if (last_text_column >= text_start_column) last_text_column - text_start_column + 1 else 0;
}

const fill_edge_columns: u16 = 1;

fn emitRow(writer: *std.Io.Writer, content: []const u8, cols: u16, styles: *const CardStyles) !void {
    if (!styles.filled) {
        try writer.writeAll(content);
    } else {
        const fill_end = cols - fill_edge_columns;
        const width = display_width.visibleWidthIgnoringAnsi(content);
        if (width <= fill_end) {
            try writer.writeAll(content);
            if (width < fill_end) try writer.print(erase_cells_format, .{fill_end - width});
        } else {
            const on_fill = display_width.prefixByWidthIgnoringAnsi(content, fill_end);
            try writer.writeAll(on_fill);
            try writer.writeAll(if (styles.fill_sets_foreground) default_colors_style else default_background_style);
            try writer.writeAll(content[on_fill.len..]);
        }
    }
    try writer.writeAll(reset_style);
    try writer.writeByte('\n');
}

fn isBreakSpace(byte: u8) bool {
    return byte == ' ' or byte == '\t';
}

fn lastSpaceIn(slice: []const u8) ?usize {
    var i: usize = slice.len;
    while (i > 0) {
        i -= 1;
        if (isBreakSpace(slice[i])) return i;
    }
    return null;
}

fn hasVisibleText(slice: []const u8) bool {
    var i: usize = 0;
    while (i < slice.len) {
        if (slice[i] == 0x1b) {
            i = display_width.ansiSequenceEnd(slice, i);
            continue;
        }
        if (!isBreakSpace(slice[i])) return true;
        i += 1;
    }
    return false;
}

const WrapCut = struct { keep_bytes: usize, skip_bytes: usize };

fn wrapCut(text: []const u8, row_budget: usize) WrapCut {
    if (row_budget == 0) return .{ .keep_bytes = 0, .skip_bytes = 0 };
    const prefix = display_width.prefixByWidthIgnoringAnsi(text, row_budget);
    if (prefix.len == text.len) return .{ .keep_bytes = prefix.len, .skip_bytes = prefix.len };

    const space = if (isBreakSpace(text[prefix.len])) prefix.len else lastSpaceIn(prefix);
    if (space) |sp| {
        const kept = std.mem.trimEnd(u8, text[0..sp], " \t");
        if (hasVisibleText(text[0..sp])) return .{ .keep_bytes = kept.len, .skip_bytes = sp + 1 };
    }

    if (prefix.len == 0) {
        var end: usize = 0;
        while (end < text.len and text[end] == 0x1b) {
            end = display_width.ansiSequenceEnd(text, end);
        }
        const unit = display_width.displayUnitAt(text, end);
        if (unit.byte_len == 0) return .{ .keep_bytes = 0, .skip_bytes = text.len };
        return .{ .keep_bytes = end + unit.byte_len, .skip_bytes = end + unit.byte_len };
    }
    if (!hasVisibleText(prefix)) return .{ .keep_bytes = 0, .skip_bytes = prefix.len };
    return .{ .keep_bytes = prefix.len, .skip_bytes = prefix.len };
}

pub fn buildUserPromptCard(
    alloc: std.mem.Allocator,
    text: []const u8,
    images: []const types.ImageAttachment,
    cols: u16,
) ![]u8 {
    return buildUserPromptCardWithSkillTokens(alloc, text, images, cols, &.{});
}

pub fn buildUserPromptCardWithSkillTokens(
    alloc: std.mem.Allocator,
    text: []const u8,
    images: []const types.ImageAttachment,
    cols: u16,
    skill_tokens: []const visual_layout.SkillTokenSpan,
) ![]u8 {
    return buildUserPromptCardWithSkillTokensAndLinks(
        alloc,
        text,
        images,
        cols,
        skill_tokens,
        false,
    );
}

pub fn buildUserPromptCardWithSkillTokensForTerminalPresentation(
    alloc: std.mem.Allocator,
    text: []const u8,
    images: []const types.ImageAttachment,
    cols: u16,
    skill_tokens: []const visual_layout.SkillTokenSpan,
) ![]u8 {
    return buildUserPromptCardWithSkillTokensForTerminalPresentationInterruptible(
        alloc,
        text,
        images,
        cols,
        skill_tokens,
        null,
    ) catch |err| switch (err) {
        error.InputPending => unreachable,
        else => |other| return other,
    };
}

pub fn buildUserPromptCardWithSkillTokensForTerminalPresentationInterruptible(
    alloc: std.mem.Allocator,
    text: []const u8,
    images: []const types.ImageAttachment,
    cols: u16,
    skill_tokens: []const visual_layout.SkillTokenSpan,
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
) ![]u8 {
    return buildUserPromptCardWithSkillTokensAndLinksInterruptible(
        alloc,
        text,
        images,
        cols,
        skill_tokens,
        true,
        checkpoint,
        null,
    );
}

pub fn buildUserPromptCardTailForTerminalPresentationInterruptible(
    alloc: std.mem.Allocator,
    text: []const u8,
    images: []const types.ImageAttachment,
    cols: u16,
    skill_tokens: []const visual_layout.SkillTokenSpan,
    max_rows: usize,
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
) ![]u8 {
    return buildUserPromptCardWithSkillTokensAndLinksInterruptible(
        alloc,
        text,
        images,
        cols,
        skill_tokens,
        true,
        checkpoint,
        max_rows,
    );
}

fn buildUserPromptCardWithSkillTokensAndLinks(
    alloc: std.mem.Allocator,
    text: []const u8,
    images: []const types.ImageAttachment,
    cols: u16,
    skill_tokens: []const visual_layout.SkillTokenSpan,
    linked_images: bool,
) ![]u8 {
    return buildUserPromptCardWithSkillTokensAndLinksInterruptible(
        alloc,
        text,
        images,
        cols,
        skill_tokens,
        linked_images,
        null,
        null,
    ) catch |err| switch (err) {
        error.InputPending => unreachable,
        else => |other| return other,
    };
}

fn buildUserPromptCardWithSkillTokensAndLinksInterruptible(
    alloc: std.mem.Allocator,
    text: []const u8,
    images: []const types.ImageAttachment,
    cols: u16,
    skill_tokens: []const visual_layout.SkillTokenSpan,
    linked_images: bool,
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
    max_rows: ?usize,
) ![]u8 {
    var styles = currentStyles();
    if (cardTextWidth(cols, true) == 0) styles.filled = false;
    const window = cardTextWidth(cols, styles.filled);

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();

    if (window == 0) {
        try build_checkpoint.consume(checkpoint, text.len +| images.len);
        return out.toOwnedSlice();
    }
    if (text.len == 0 and images.len == 0) {
        return out.toOwnedSlice();
    }

    const safe = try terminalSafePrompt(alloc, text, skill_tokens);
    defer safe.deinit(alloc);
    const token_text = if (safe.tokens.len > 0)
        try renderSkillTokensForCard(alloc, safe.text, safe.tokens, &styles)
    else
        safe.text;
    defer if (safe.tokens.len > 0) alloc.free(token_text);

    var expanded_buf: std.Io.Writer.Allocating = .init(alloc);
    defer expanded_buf.deinit();
    if (images.len > 0) {
        _ = if (linked_images)
            try image_attachments.expandPlaceholdersWithLinkedBadges(
                alloc,
                &expanded_buf.writer,
                token_text,
                images,
                null,
            )
        else
            try image_attachments.expandPlaceholdersWithBadges(
                alloc,
                &expanded_buf.writer,
                token_text,
                images,
                null,
            );
    } else {
        try expanded_buf.writer.writeAll(token_text);
    }
    const display_text = expanded_buf.written();

    var rows: std.ArrayList([]const u8) = .empty;
    defer {
        for (rows.items) |r| alloc.free(r);
        rows.deinit(alloc);
    }

    var row_buf: std.Io.Writer.Allocating = .init(alloc);
    defer row_buf.deinit();

    try collectLogicalLinesWithFirstPrefix(
        alloc,
        &rows,
        &row_buf,
        display_text,
        cols,
        window,
        &styles,
        checkpoint,
        max_rows,
    );

    for (rows.items) |content| {
        try emitRow(&out.writer, content, cols, &styles);
    }

    return out.toOwnedSlice();
}

const SafePrompt = struct {
    text: []const u8,
    tokens: []const visual_layout.SkillTokenSpan,
    owned: bool = false,

    fn deinit(self: SafePrompt, alloc: std.mem.Allocator) void {
        if (!self.owned) return;
        alloc.free(self.text);
        alloc.free(self.tokens);
    }
};

fn terminalSafePrompt(
    alloc: std.mem.Allocator,
    text: []const u8,
    tokens: []const visual_layout.SkillTokenSpan,
) !SafePrompt {
    if (text_utils.isTerminalSafeText(text)) return .{ .text = text, .tokens = tokens };
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    const moved = try alloc.alloc(visual_layout.SkillTokenSpan, tokens.len);
    errdefer alloc.free(moved);
    var pos: usize = 0;
    for (tokens, moved) |token, *slot| {
        slot.* = token;
        if (token.raw_start < pos or token.raw_end > text.len or token.raw_start >= token.raw_end) {
            slot.raw_start = 0;
            slot.raw_end = 0;
            continue;
        }
        try text_utils.appendTerminalSafeText(alloc, &out, text[pos..token.raw_start]);
        slot.raw_start = out.items.len;
        try text_utils.appendTerminalSafeText(alloc, &out, text[token.raw_start..token.raw_end]);
        slot.raw_end = out.items.len;
        pos = token.raw_end;
    }
    try text_utils.appendTerminalSafeText(alloc, &out, text[pos..]);
    return .{ .text = try out.toOwnedSlice(alloc), .tokens = moved, .owned = true };
}

fn renderSkillTokensForCard(
    alloc: std.mem.Allocator,
    text: []const u8,
    skill_tokens: []const visual_layout.SkillTokenSpan,
    styles: *const CardStyles,
) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();

    var pos: usize = 0;
    for (skill_tokens) |token| {
        if (token.raw_start < pos or token.raw_end > text.len or token.raw_start >= token.raw_end) continue;
        if (token.name.len == 0) continue;

        try out.writer.writeAll(text[pos..token.raw_start]);
        try out.writer.writeAll(styles.accent);
        try out.writer.writeAll(token.name);
        try out.writer.writeAll(reset_style);
        try out.writer.writeAll(styles.fill());
        try out.writer.writeAll(prompt_text_style);
        pos = token.raw_end;
    }
    try out.writer.writeAll(text[pos..]);
    return try out.toOwnedSlice();
}

fn appendRow(
    alloc: std.mem.Allocator,
    rows: *std.ArrayList([]const u8),
    content: []const u8,
) !void {
    const dup = try alloc.dupe(u8, content);
    errdefer alloc.free(dup);
    try rows.append(alloc, dup);
}

fn appendVisibleRow(
    alloc: std.mem.Allocator,
    rows: *std.ArrayList([]const u8),
    content: []const u8,
    max_rows: ?usize,
) !void {
    if (max_rows) |limit| {
        if (limit == 0) return;
        if (rows.items.len == limit) {
            alloc.free(rows.orderedRemove(0));
        }
    }
    try appendRow(alloc, rows, content);
}

fn writeRowPrefix(writer: *std.Io.Writer, styles: *const CardStyles) !void {
    try writer.writeAll(styles.marker);
    try writer.writeAll(user_turn_rail);
    try writer.writeAll(reset_style);
    try writer.writeAll(styles.fill());
    try writer.writeByte(' ');
    try writer.writeAll(prompt_text_style);
}

const text_start_column: u16 = 3;

const TabExpandedRow = struct {
    text: std.ArrayList(u8) = .empty,
    line_ends: std.ArrayList(usize) = .empty,
    line_bytes: usize = 0,

    fn deinit(self: *TabExpandedRow, alloc: std.mem.Allocator) void {
        self.text.deinit(alloc);
        self.line_ends.deinit(alloc);
    }

    fn expand(self: *TabExpandedRow, alloc: std.mem.Allocator, line: []const u8, window: usize, cols: u16) ![]const u8 {
        self.text.clearRetainingCapacity();
        self.line_ends.clearRetainingCapacity();
        var width: usize = 0;
        var index: usize = 0;
        while (index < line.len and width <= window) {
            if (line[index] == 0x1b) {
                const end = display_width.ansiSequenceEnd(line, index);
                try self.append(alloc, line[index..end], end);
                index = end;
                continue;
            }
            if (line[index] == '\t') {
                if (width >= window) {
                    try self.append(alloc, " ", index + 1);
                    self.line_bytes = index + 1;
                    return self.text.items;
                }
                const column: u16 = @intCast(text_start_column + width);
                const advance = @max(1, display_width.nextTabStopColumn(column, cols) - column);
                for (0..advance) |_| try self.append(alloc, " ", index + 1);
                width += advance;
                index += 1;
                continue;
            }
            const unit = display_width.displayUnitAt(line, index);
            try self.append(alloc, line[index .. index + unit.byte_len], index + unit.byte_len);
            width += unit.cell_width;
            index += unit.byte_len;
        }
        self.line_bytes = index;
        return self.text.items;
    }

    fn append(self: *TabExpandedRow, alloc: std.mem.Allocator, bytes: []const u8, line_end: usize) !void {
        try self.text.appendSlice(alloc, bytes);
        try self.line_ends.appendNTimes(alloc, line_end, bytes.len);
    }

    fn lineBytesFor(self: *const TabExpandedRow, text_bytes: usize) usize {
        if (text_bytes == self.text.items.len) return self.line_bytes;
        if (text_bytes == 0) return 0;
        return self.line_ends.items[text_bytes - 1];
    }
};

fn hyperlinkStateAfter(fragment: []const u8, initial: ?[]const u8) ?[]const u8 {
    var active = initial;
    var offset: usize = 0;
    while (std.mem.findPos(u8, fragment, offset, osc8_prefix)) |start| {
        const target_start = start + osc8_prefix.len;
        const target_end = std.mem.findPos(
            u8,
            fragment,
            target_start,
            osc8_terminator,
        ) orelse break;
        const sequence_end = target_end + osc8_terminator.len;
        active = if (target_end == target_start)
            null
        else
            fragment[start..sequence_end];
        offset = sequence_end;
    }
    return active;
}

fn collectLogicalLinesWithFirstPrefix(
    alloc: std.mem.Allocator,
    rows: *std.ArrayList([]const u8),
    row_buf: *std.Io.Writer.Allocating,
    text: []const u8,
    cols: u16,
    window: usize,
    styles: *const CardStyles,
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
    max_rows: ?usize,
) !void {
    var tabs: TabExpandedRow = .{};
    defer tabs.deinit(alloc);
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        try build_checkpoint.tick(checkpoint);
        var active_hyperlink: ?[]const u8 = null;
        var remaining = line;
        var line_rows: usize = 0;
        const line_has_tab = styles.filled and std.mem.findScalar(u8, line, '\t') != null;
        while (true) {
            if (remaining.len < line.len) remaining = display_width.trimBreakWhitespace(remaining);
            if (remaining.len == 0) break;
            const row_text = if (line_has_tab) try tabs.expand(alloc, remaining, window, cols) else remaining;
            const c = wrapCut(row_text, window);
            const used = if (line_has_tab) tabs.lineBytesFor(c.skip_bytes) else c.skip_bytes;
            try build_checkpoint.consume(checkpoint, @max(c.keep_bytes, used));
            if (c.keep_bytes == 0) {
                remaining = remaining[used..];
                continue;
            }
            const fragment = row_text[0..c.keep_bytes];
            row_buf.clearRetainingCapacity();
            try writeRowPrefix(&row_buf.writer, styles);
            if (active_hyperlink) |opener| try row_buf.writer.writeAll(opener);
            try row_buf.writer.writeAll(fragment);
            active_hyperlink = hyperlinkStateAfter(fragment, active_hyperlink);
            if (active_hyperlink != null) try row_buf.writer.writeAll(osc8_close);
            try appendVisibleRow(alloc, rows, row_buf.written(), max_rows);
            line_rows += 1;
            remaining = remaining[used..];
        }
        if (line_rows == 0) {
            row_buf.clearRetainingCapacity();
            try writeRowPrefix(&row_buf.writer, styles);
            try appendVisibleRow(alloc, rows, row_buf.written(), max_rows);
        }
    }
}
