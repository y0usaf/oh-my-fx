const std = @import("std");
const cold_blob = @import("cold_blob.zig");
const debug_trace = @import("debug_trace.zig");
const text_utils = @import("text_utils.zig");

pub const Rgb = struct { r: u8, g: u8, b: u8 };

pub const SyntaxPalette = struct {
    enabled: bool = true,
    keyword_style: []const u8,
    string_style: []const u8,
    number_style: []const u8,
    comment_style: []const u8,
    function_style: []const u8,
    variable_style: []const u8,
    operator_style: []const u8,
    constant_style: []const u8,
    type_style: []const u8 = "",
    punctuation_style: []const u8 = "",
    code_function_style: []const u8 = "",
};

pub const Theme = struct {
    name: []const u8,
    light: bool,

    divider_style: []const u8,
    hint_style: []const u8,
    statusline_style: []const u8,
    tag_style: []const u8,
    subtitle_style: []const u8,
    system_notice_label_style: []const u8,
    system_notice_text_style: []const u8,
    dim_style: []const u8,
    warning_style: []const u8,
    green_style: []const u8,
    red_style: []const u8,
    diff_added_style: []const u8,
    diff_removed_style: []const u8,
    diff_added_word_style: []const u8 = "",
    diff_removed_word_style: []const u8 = "",
    diff_added_marker_truecolor: []const u8,
    diff_removed_marker_truecolor: []const u8,
    diff_added_marker_fallback: []const u8,
    diff_removed_marker_fallback: []const u8,
    approval_button_inactive_style: []const u8,
    selected_completion_style: []const u8,
    permission_auto_style: []const u8,
    accent_style: []const u8,
    user_card_marker_style: []const u8,
    user_card_accent_style: []const u8,
    inline_code_open: []const u8,
    task_completed_open: []const u8,
    heading_open: []const u8 = "",
    quote_open: []const u8 = "",
    list_marker_open: []const u8 = "",
    rule_open: []const u8 = "",
    tool_stdout_style: []const u8,
    tool_stderr_style: []const u8,
    link_style: []const u8,
    agent_1_style: []const u8 = "",
    agent_2_style: []const u8 = "",
    agent_3_style: []const u8 = "",
    agent_4_style: []const u8 = "",
    agent_5_style: []const u8 = "",
    agent_6_style: []const u8 = "",
    foreground: ?Rgb = null,
    palette_only: bool = false,
    syntax: SyntaxPalette,
};

pub const fx_dark: Theme = .{
    .name = "fx-dark",
    .light = false,

    .divider_style = "\x1b[38;5;240m",
    .hint_style = "\x1b[38;5;255m",
    .statusline_style = "\x1b[38;5;245m",
    .tag_style = "\x1b[1;38;5;255m",
    .subtitle_style = "\x1b[1;38;5;255m",
    .system_notice_label_style = "\x1b[1;38;5;252m",
    .system_notice_text_style = "\x1b[38;5;250m",
    .dim_style = "\x1b[38;5;245m",
    .warning_style = "\x1b[38;5;252m",
    .green_style = "\x1b[38;5;252m",
    .red_style = "\x1b[38;5;252m",
    .diff_added_style = "\x1b[38;5;252m",
    .diff_removed_style = "\x1b[38;5;252m",
    .diff_added_marker_truecolor = "\x1b[38;2;48;164;108m",
    .diff_removed_marker_truecolor = "\x1b[38;2;229;72;77m",
    .diff_added_marker_fallback = "\x1b[38;5;71m",
    .diff_removed_marker_fallback = "\x1b[38;5;167m",
    .approval_button_inactive_style = "\x1b[48;5;239m\x1b[38;5;255m",
    .selected_completion_style = "\x1b[1;38;5;255m",
    .permission_auto_style = "\x1b[38;5;252m",
    .accent_style = "\x1b[38;5;252m",
    .user_card_marker_style = "\x1b[38;5;255m",
    .user_card_accent_style = "\x1b[38;5;252m",
    .inline_code_open = "\x1b[38;5;255m",
    .task_completed_open = "\x1b[38;5;252m",
    .tool_stdout_style = "\x1b[38;5;245m",
    .tool_stderr_style = "\x1b[38;5;252m",
    .link_style = "\x1b[38;5;75m",
    .syntax = .{
        .keyword_style = "\x1b[38;5;252m",
        .string_style = "\x1b[38;5;250m",
        .number_style = "\x1b[38;5;250m",
        .comment_style = "\x1b[38;5;245m",
        .function_style = "\x1b[38;5;252m",
        .variable_style = "\x1b[38;5;252m",
        .operator_style = "\x1b[38;5;252m",
        .constant_style = "\x1b[38;5;250m",
    },
};

pub const fx_light: Theme = .{
    .name = "fx-light",
    .light = true,

    .divider_style = "\x1b[38;5;250m",
    .hint_style = "\x1b[38;5;235m",
    .statusline_style = "\x1b[38;5;241m",
    .tag_style = "\x1b[1;38;5;235m",
    .subtitle_style = "\x1b[1;38;5;235m",
    .system_notice_label_style = "\x1b[1;38;5;238m",
    .system_notice_text_style = "\x1b[38;5;241m",
    .dim_style = "\x1b[38;5;247m",
    .warning_style = "\x1b[38;5;238m",
    .green_style = "\x1b[38;5;238m",
    .red_style = "\x1b[38;5;238m",
    .diff_added_style = "\x1b[38;5;238m",
    .diff_removed_style = "\x1b[38;5;238m",
    .diff_added_marker_truecolor = "\x1b[38;2;48;164;108m",
    .diff_removed_marker_truecolor = "\x1b[38;2;229;72;77m",
    .diff_added_marker_fallback = "\x1b[38;5;71m",
    .diff_removed_marker_fallback = "\x1b[38;5;167m",
    .approval_button_inactive_style = "\x1b[48;5;251m\x1b[38;5;237m",
    .selected_completion_style = "\x1b[1;38;5;235m",
    .permission_auto_style = "\x1b[38;5;238m",
    .accent_style = "\x1b[38;5;238m",
    .user_card_marker_style = "\x1b[38;5;235m",
    .user_card_accent_style = "\x1b[38;5;238m",
    .inline_code_open = "\x1b[38;5;235m",
    .link_style = "\x1b[38;5;25m",
    .task_completed_open = "\x1b[38;5;238m",
    .tool_stdout_style = "\x1b[38;5;245m",
    .tool_stderr_style = "\x1b[38;5;252m",
    .syntax = .{
        .keyword_style = "\x1b[38;5;238m",
        .string_style = "\x1b[38;5;241m",
        .number_style = "\x1b[38;5;241m",
        .comment_style = "\x1b[38;5;243m",
        .function_style = "\x1b[38;5;238m",
        .variable_style = "\x1b[38;5;238m",
        .operator_style = "\x1b[38;5;238m",
        .constant_style = "\x1b[38;5;241m",
    },
};

pub fn builtin(light: bool) Theme {
    return if (light) fx_light else fx_dark;
}

pub fn off(light: bool) Theme {
    var theme = off_palette;
    theme.light = light;
    return theme;
}

fn offParams(comptime slot: []const u8) []const u8 {
    const table = .{
        .{ "39", .{ "hint_style", "system_notice_text_style", "user_card_marker_style", "operator_style", "punctuation_style", "variable_style" } },
        .{ "1;39", .{ "tag_style", "subtitle_style", "system_notice_label_style", "selected_completion_style", "heading_open" } },
        .{ "90", .{ "divider_style", "statusline_style", "dim_style", "quote_open", "list_marker_open", "rule_open", "tool_stdout_style", "comment_style" } },
        .{ "33", .{ "warning_style", "number_style", "constant_style", "agent_3_style" } },
        .{ "32", .{ "green_style", "diff_added_style", "diff_added_marker_truecolor", "diff_added_marker_fallback", "string_style", "task_completed_open", "agent_2_style" } },
        .{ "31", .{ "red_style", "diff_removed_style", "diff_removed_marker_truecolor", "diff_removed_marker_fallback", "tool_stderr_style", "agent_1_style" } },
        .{ "1;32", .{"diff_added_word_style"} },
        .{ "1;31", .{"diff_removed_word_style"} },
        .{ "36", .{ "permission_auto_style", "accent_style", "user_card_accent_style", "inline_code_open", "type_style", "agent_6_style" } },
        .{ "34", .{ "link_style", "function_style", "code_function_style", "agent_4_style" } },
        .{ "35", .{ "keyword_style", "agent_5_style" } },
        .{ "7", .{"approval_button_inactive_style"} },
    };
    inline for (table) |row| {
        inline for (row[1]) |name| {
            if (comptime std.mem.eql(u8, name, slot)) return row[0];
        }
    }
    @compileError("no off color for theme slot " ++ slot);
}

const off_palette: Theme = blk: {
    @setEvalBranchQuota(200_000);
    var theme: Theme = fx_dark;
    theme.name = "off";
    theme.foreground = null;
    theme.palette_only = true;
    var seen: [style_slot_count][]const u8 = undefined;
    var index: usize = 0;
    const slot_names = offSlotNames();
    for (slot_names) |slot| {
        const params = offParams(slot);
        var repeats: usize = 0;
        for (seen[0..index]) |earlier| {
            if (std.mem.eql(u8, earlier, params)) repeats += 1;
        }
        seen[index] = params;
        const last_start = if (std.mem.findScalarLast(u8, params, ';')) |at| at + 1 else 0;
        const escape = "\x1b[" ++ params[0..last_start] ++ zeroRun(repeats) ++ params[last_start..] ++ "m";
        setSlotByName(&theme, slot, escape);
        index += 1;
    }
    break :blk theme;
};

fn zeroRun(comptime count: usize) []const u8 {
    var text: []const u8 = "";
    for (0..count) |_| text = text ++ "0";
    return text;
}

fn offSlotNames() [style_slot_count][]const u8 {
    var names: [style_slot_count][]const u8 = undefined;
    var index: usize = 0;
    const theme_info = @typeInfo(Theme).@"struct";
    for (theme_info.field_names, theme_info.field_types) |field_name, field_type| {
        if (field_type == []const u8 and !std.mem.eql(u8, field_name, "name")) {
            names[index] = field_name;
            index += 1;
        }
    }
    const syntax_info = @typeInfo(SyntaxPalette).@"struct";
    for (syntax_info.field_names, syntax_info.field_types) |field_name, field_type| {
        if (field_type == []const u8) {
            names[index] = field_name;
            index += 1;
        }
    }
    return names;
}

fn setSlotByName(theme: *Theme, comptime slot: []const u8, escape: []const u8) void {
    if (@hasField(Theme, slot)) {
        @field(theme, slot) = escape;
    } else {
        @field(theme.syntax, slot) = escape;
    }
}

pub const style_slot_count: usize = blk: {
    var count: usize = 0;
    const theme_info = @typeInfo(Theme).@"struct";
    for (theme_info.field_names, theme_info.field_types) |field_name, field_type| {
        if (field_type == []const u8 and !std.mem.eql(u8, field_name, "name")) count += 1;
    }
    for (@typeInfo(SyntaxPalette).@"struct".field_types) |field_type| {
        if (field_type == []const u8) count += 1;
    }
    break :blk count;
};

pub fn styleSlot(theme: Theme, index: usize) []const u8 {
    var copy = theme;
    return styleSlotPtr(&copy, index).*;
}

noinline fn styleSlotPtr(theme: *Theme, index: usize) *[]const u8 {
    comptime var field_index: usize = 0;
    const theme_info = @typeInfo(Theme).@"struct";
    inline for (theme_info.field_names, theme_info.field_types) |field_name, field_type| {
        if (comptime field_type == []const u8 and !std.mem.eql(u8, field_name, "name")) {
            if (index == field_index) return &@field(theme.*, field_name);
            field_index += 1;
        }
    }
    const syntax_palette_info = @typeInfo(SyntaxPalette).@"struct";
    inline for (syntax_palette_info.field_names, syntax_palette_info.field_types) |field_name, field_type| {
        if (comptime field_type == []const u8) {
            if (index == field_index) return &@field(theme.syntax, field_name);
            field_index += 1;
        }
    }
    unreachable;
}

pub const max_restorable_open_bytes: usize = 24;

const max_added_zeros: usize = 2;

fn giveSlotsDistinctEscapes(alloc: std.mem.Allocator, theme: *Theme) ParseError!void {
    const base = builtin(theme.light);
    var originals: [style_slot_count][]const u8 = undefined;
    var inherited: [style_slot_count]bool = undefined;
    for (&originals, &inherited, 0..) |*original, *from_base, index| {
        original.* = styleSlotPtr(theme, index).*;
        from_base.* = std.mem.eql(u8, original.*, styleSlot(base, index));
    }
    for (originals, inherited, 0..) |original, from_base, index| {
        if (original.len == 0 or from_base) continue;
        var shares_inherited = false;
        var earlier_set: usize = 0;
        for (originals, inherited, 0..) |other, other_from_base, other_index| {
            if (other_index == index or !std.mem.eql(u8, other, original)) continue;
            if (other_from_base) {
                shares_inherited = true;
            } else if (other_index < index) {
                earlier_set += 1;
            }
        }
        const repeats = @intFromBool(shares_inherited) + earlier_set;
        if (repeats == 0) continue;
        if (try zeroPaddedEscape(alloc, original, repeats)) |padded| {
            styleSlotPtr(theme, index).* = padded;
        } else {
            var starts: [3]usize = undefined;
            if (lastColorValueStarts(original, &starts) != null) {
                debug_trace.logf("theme", "theme_slot_escape_shared slot={d} repeat={d} reason=padding_limit", .{ index, repeats });
            }
        }
    }
}

fn zeroPaddedEscape(alloc: std.mem.Allocator, escape: []const u8, repeat: usize) ParseError!?[]u8 {
    var starts: [3]usize = undefined;
    const values = lastColorValueStarts(escape, &starts) orelse return null;
    var zeros: [3]usize = .{ 0, 0, 0 };
    distinctZeroCounts(repeat, zeros[0..values]);
    var added: usize = 0;
    for (zeros[0..values]) |count| added += count;
    if (added > max_added_zeros) return null;
    if (escape.len <= max_restorable_open_bytes and escape.len + added > max_restorable_open_bytes) return null;

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var copied: usize = 0;
    for (starts[0..values], zeros[0..values]) |start, count| {
        try out.appendSlice(alloc, escape[copied..start]);
        try out.appendNTimes(alloc, '0', count);
        copied = start;
    }
    try out.appendSlice(alloc, escape[copied..]);
    return try out.toOwnedSlice(alloc);
}

fn distinctZeroCounts(repeat: usize, zeros: []usize) void {
    std.debug.assert(zeros.len == 1 or zeros.len == 3);
    if (zeros.len == 1) {
        zeros[0] = repeat;
        return;
    }
    var seen: usize = 0;
    var total: usize = 1;
    while (true) : (total += 1) {
        var first: usize = 0;
        while (first <= total) : (first += 1) {
            var second: usize = 0;
            while (second <= total - first) : (second += 1) {
                seen += 1;
                if (seen == repeat) {
                    zeros[0] = first;
                    zeros[1] = second;
                    zeros[2] = total - first - second;
                    return;
                }
            }
        }
    }
}

fn lastColorValueStarts(escape: []const u8, starts: *[3]usize) ?usize {
    if (escape.len < 4 or !std.mem.startsWith(u8, escape, "\x1b[") or escape[escape.len - 1] != 'm') return null;
    const body_start: usize = 2;
    const body = escape[body_start .. escape.len - 1];
    var owed: usize = 0;
    var expect_mode = false;
    var color_values: usize = 0;
    var ends_with_color = false;
    var part_start: usize = 0;
    var index: usize = 0;
    while (index <= body.len) : (index += 1) {
        if (index < body.len and body[index] != ';') {
            if (!std.ascii.isDigit(body[index])) return null;
            continue;
        }
        const part = body[part_start..index];
        if (part.len == 0) return null;
        if (expect_mode) {
            expect_mode = false;
            owed = if (std.mem.eql(u8, part, "2")) 3 else if (std.mem.eql(u8, part, "5")) 1 else return null;
            color_values = 0;
            ends_with_color = false;
        } else if (owed > 0) {
            starts[color_values] = body_start + part_start;
            color_values += 1;
            owed -= 1;
            ends_with_color = owed == 0;
        } else {
            expect_mode = std.mem.eql(u8, part, "38") or std.mem.eql(u8, part, "48");
            ends_with_color = false;
        }
        part_start = index + 1;
    }
    if (!ends_with_color) return null;
    return color_values;
}

pub const agent_style_count = 6;

pub fn agentStyle(theme: Theme, name: []const u8) []const u8 {
    const styles = [agent_style_count][]const u8{
        theme.agent_1_style, theme.agent_2_style, theme.agent_3_style,
        theme.agent_4_style, theme.agent_5_style, theme.agent_6_style,
    };
    var set: [agent_style_count][]const u8 = undefined;
    var count: usize = 0;
    for (styles) |style| {
        if (style.len == 0) continue;
        set[count] = style;
        count += 1;
    }
    if (count == 0 or name.len == 0) return "";
    return set[std.hash.Fnv1a_32.hash(name) % count];
}

test "agentStyle keeps a name on one set color and leaves agents plain without any" {
    try std.testing.expectEqualStrings("", agentStyle(fx_dark, "scout"));
    var theme = fx_dark;
    theme.agent_2_style = "\x1b[38;5;1m";
    theme.agent_5_style = "\x1b[38;5;2m";
    const first = agentStyle(theme, "scout");
    try std.testing.expect(std.mem.eql(u8, first, theme.agent_2_style) or std.mem.eql(u8, first, theme.agent_5_style));
    try std.testing.expectEqualStrings(first, agentStyle(theme, "scout"));
    try std.testing.expectEqualStrings("", agentStyle(theme, ""));
}

var active_theme: Theme = fx_dark;

pub fn current() Theme {
    return active_theme;
}

pub fn activate(theme: Theme) void {
    active_theme = theme;
}

pub const Pin = enum { none, light, dark, off };

var source_name_buf: [64]u8 = undefined;
var source_name_len: usize = 0;
var source_name_set: bool = false;
var source_pin: Pin = .none;
var source_shown: bool = false;

pub fn setSource(name: ?[]const u8, pin: Pin) void {
    source_name_set = false;
    source_name_len = 0;
    source_shown = false;
    if (name) |value| {
        if (value.len <= source_name_buf.len) {
            @memmove(source_name_buf[0..value.len], value);
            source_name_len = value.len;
            source_name_set = true;
        } else {
            debug_trace.logf("theme", "theme_source_name_too_long len={d}", .{value.len});
        }
    }
    source_pin = pin;
}

pub fn sourceName() ?[]const u8 {
    if (!source_name_set) return null;
    return source_name_buf[0..source_name_len];
}

pub fn sourcePin() Pin {
    return source_pin;
}

pub fn noteSourceShown(shown: bool) void {
    source_shown = shown;
}

pub fn sourceShown() bool {
    return source_name_set and source_shown;
}

pub const Source = struct {
    name_buf: @TypeOf(source_name_buf) = undefined,
    name_len: usize = 0,
    name_set: bool = false,
    pin: Pin = .none,
    shown: bool = false,
};

pub fn currentSource() Source {
    var saved: Source = .{ .name_len = source_name_len, .name_set = source_name_set, .pin = source_pin, .shown = source_shown };
    @memcpy(saved.name_buf[0..source_name_len], source_name_buf[0..source_name_len]);
    return saved;
}

pub fn restoreSource(saved: Source) void {
    setSource(if (saved.name_set) saved.name_buf[0..saved.name_len] else null, saved.pin);
    source_shown = saved.shown;
}

pub fn variantPinned() bool {
    return source_pin != .none;
}

pub const HexColor = struct { rgb: Rgb, alpha: u8 };

pub fn parseHexColor(bytes: []const u8) ?HexColor {
    if (bytes.len < 2 or bytes[0] != '#') return null;
    const hex = bytes[1..];
    const n = std.fmt.charToDigit;
    switch (hex.len) {
        3 => {
            const r = n(hex[0], 16) catch return null;
            const g = n(hex[1], 16) catch return null;
            const b = n(hex[2], 16) catch return null;
            return .{ .rgb = .{ .r = r * 17, .g = g * 17, .b = b * 17 }, .alpha = 0xff };
        },
        6, 8 => {
            var channels: [4]u8 = .{ 0, 0, 0, 0xff };
            const count = hex.len / 2;
            for (0..count) |i| {
                const hi = n(hex[i * 2], 16) catch return null;
                const lo = n(hex[i * 2 + 1], 16) catch return null;
                channels[i] = hi * 16 + lo;
            }
            return .{ .rgb = .{ .r = channels[0], .g = channels[1], .b = channels[2] }, .alpha = channels[3] };
        },
        else => return null,
    }
}

pub fn blendOver(fg: Rgb, alpha: u8, bg: Rgb) Rgb {
    if (alpha == 0xff) return fg;
    const a: u32 = alpha;
    const inv: u32 = 0xff - a;
    return .{
        .r = @intCast((@as(u32, fg.r) * a + @as(u32, bg.r) * inv + 127) / 255),
        .g = @intCast((@as(u32, fg.g) * a + @as(u32, bg.g) * inv + 127) / 255),
        .b = @intCast((@as(u32, fg.b) * a + @as(u32, bg.b) * inv + 127) / 255),
    };
}

const cube_levels = [6]u8{ 0, 95, 135, 175, 215, 255 };

fn cubeLevelIndex(v: u8) u8 {
    var best: u8 = 0;
    var best_dist: u32 = std.math.maxInt(u32);
    for (cube_levels, 0..) |level, i| {
        const d = if (level > v) level - v else v - level;
        if (d < best_dist) {
            best_dist = d;
            best = @intCast(i);
        }
    }
    return best;
}

fn colorDistance(r1: u8, g1: u8, b1: u8, r2: u8, g2: u8, b2: u8) u32 {
    const dr = @as(i32, r1) - r2;
    const dg = @as(i32, g1) - g2;
    const db = @as(i32, b1) - b2;
    return @intCast(dr * dr + dg * dg + db * db);
}

pub fn rgbToAnsi256(r: u8, g: u8, b: u8) u8 {
    const ri = cubeLevelIndex(r);
    const gi = cubeLevelIndex(g);
    const bi = cubeLevelIndex(b);
    const cube_dist = colorDistance(r, g, b, cube_levels[ri], cube_levels[gi], cube_levels[bi]);

    const avg: u32 = (@as(u32, r) + g + b) / 3;
    const gray_idx: u32 = if (avg < 8) 0 else @min((avg - 8) / 10, 23);
    const gray_level: u8 = @intCast(8 + gray_idx * 10);
    const gray_dist = colorDistance(r, g, b, gray_level, gray_level, gray_level);

    if (gray_dist < cube_dist) return @intCast(232 + gray_idx);
    return 16 + 36 * ri + 6 * gi + bi;
}

const SlotSpec = struct {
    fg: ?Rgb = null,
    bg: ?Rgb = null,
    bold: bool = false,
    italic: bool = false,
};

fn writeColorParam(writer: *std.Io.Writer, prefix: []const u8, rgb: Rgb, truecolor: bool) !void {
    if (truecolor) {
        try writer.print("{s};2;{d};{d};{d}", .{ prefix, rgb.r, rgb.g, rgb.b });
    } else {
        try writer.print("{s};5;{d}", .{ prefix, rgbToAnsi256(rgb.r, rgb.g, rgb.b) });
    }
}

pub fn sgrHasParam(open: []const u8, param: []const u8) bool {
    var rest = open;
    while (std.mem.find(u8, rest, "\x1b[")) |start| {
        const after = rest[start + 2 ..];
        const end = std.mem.findScalar(u8, after, 'm') orelse return false;
        var it = std.mem.splitScalar(u8, after[0..end], ';');
        var skip: usize = 0;
        while (it.next()) |part| {
            if (skip > 0) {
                skip -= 1;
                continue;
            }
            if (std.mem.eql(u8, part, "38") or std.mem.eql(u8, part, "48") or std.mem.eql(u8, part, "58")) {
                if (std.mem.eql(u8, part, param)) return true;
                const mode = it.next() orelse break;
                if (std.mem.eql(u8, mode, "2")) {
                    skip = 3;
                } else if (std.mem.eql(u8, mode, "5")) {
                    skip = 1;
                }
                continue;
            }
            if (std.mem.eql(u8, part, param)) return true;
        }
        rest = after[end + 1 ..];
    }
    return false;
}

pub fn closingFor(open: []const u8) []const u8 {
    const has_bg = sgrHasParam(open, "48");
    const has_bold = sgrHasParam(open, "1");
    const has_italic = sgrHasParam(open, "3");
    if (has_bg) {
        if (has_bold and has_italic) return "\x1b[39m\x1b[49m\x1b[22m\x1b[23m";
        if (has_bold) return "\x1b[39m\x1b[49m\x1b[22m";
        if (has_italic) return "\x1b[39m\x1b[49m\x1b[23m";
        return "\x1b[39m\x1b[49m";
    }
    if (has_bold and has_italic) return "\x1b[39m\x1b[22m\x1b[23m";
    if (has_bold) return "\x1b[39m\x1b[22m";
    if (has_italic) return "\x1b[39m\x1b[23m";
    return "\x1b[39m";
}

fn slotEscapeChecked(alloc: std.mem.Allocator, spec: SlotSpec, truecolor: bool) ParseError![]u8 {
    return slotEscape(alloc, spec, truecolor) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.WriteFailed => error.OutOfMemory,
    };
}

fn slotEscape(alloc: std.mem.Allocator, spec: SlotSpec, truecolor: bool) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    const writer = &out.writer;
    try writer.writeAll("\x1b[");
    var separator: []const u8 = "";
    if (spec.bold) {
        try writer.writeAll("1");
        separator = ";";
    }
    if (spec.italic) {
        try writer.print("{s}3", .{separator});
        separator = ";";
    }
    if (spec.fg) |fg| {
        try writer.writeAll(separator);
        try writeColorParam(writer, "38", fg, truecolor);
        separator = ";";
    }
    if (spec.bg) |bg| {
        try writer.writeAll(separator);
        try writeColorParam(writer, "48", bg, truecolor);
    }
    try writer.writeByte('m');
    return out.toOwnedSlice();
}

test "slot escapes join their parameters with single semicolons" {
    const alloc = std.testing.allocator;
    const red: Rgb = .{ .r = 255, .g = 0, .b = 0 };
    const blue: Rgb = .{ .r = 0, .g = 0, .b = 255 };
    const cases = [_]struct { spec: SlotSpec, want: []const u8 }{
        .{ .spec = .{ .bold = true, .bg = blue }, .want = "\x1b[1;48;2;0;0;255m" },
        .{ .spec = .{ .bold = true, .italic = true, .bg = blue }, .want = "\x1b[1;3;48;2;0;0;255m" },
        .{ .spec = .{ .bold = true }, .want = "\x1b[1m" },
        .{ .spec = .{ .bold = true, .fg = red }, .want = "\x1b[1;38;2;255;0;0m" },
        .{ .spec = .{ .fg = red, .bg = blue }, .want = "\x1b[38;2;255;0;0;48;2;0;0;255m" },
        .{ .spec = .{ .italic = true, .fg = red, .bg = blue }, .want = "\x1b[3;38;2;255;0;0;48;2;0;0;255m" },
    };
    for (cases) |case| {
        const escape = try slotEscape(alloc, case.spec, true);
        defer alloc.free(escape);
        try std.testing.expectEqualStrings(case.want, escape);
    }
}

pub const max_theme_bytes: usize = 1024 * 1024;

pub const ParseError = error{ InvalidTheme, OutOfMemory };
pub const ParseOptions = struct { truecolor: bool = true };

pub fn parse(alloc: std.mem.Allocator, bytes: []const u8, options: ParseOptions) ParseError!Theme {
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, bytes, .{}) catch return error.InvalidTheme;
    defer parsed.deinit();
    const root = switch (parsed.value) {
        .object => |object| object,
        else => return error.InvalidTheme,
    };
    var theme = if (looksLikeVsCode(root)) try parseVsCode(alloc, root, options) else try parseNative(alloc, root, options);
    try giveSlotsDistinctEscapes(alloc, &theme);
    return theme;
}

fn looksLikeVsCode(root: std.json.ObjectMap) bool {
    if (root.get("tokenColors")) |token_colors| {
        if (token_colors == .array) return true;
    }
    if (root.get("colors")) |colors| {
        if (colors == .object) {
            var it = colors.object.iterator();
            while (it.next()) |entry| {
                if (std.mem.findScalar(u8, entry.key_ptr.*, '.') != null) return true;
            }
        }
    }
    return false;
}

fn jsonString(value: std.json.Value) ?[]const u8 {
    return switch (value) {
        .string => |s| s,
        else => null,
    };
}

fn assignSlotEscape(theme: *Theme, json_key: []const u8, escape: []const u8) void {
    const info = @typeInfo(Theme).@"struct";
    inline for (info.field_names, info.field_types) |field_name, field_type| {
        if (field_type == []const u8 and !std.mem.eql(u8, field_name, "name")) {
            const stripped = comptime blk: {
                if (std.mem.endsWith(u8, field_name, "_style")) break :blk field_name[0 .. field_name.len - "_style".len];
                if (std.mem.endsWith(u8, field_name, "_open")) break :blk field_name[0 .. field_name.len - "_open".len];
                break :blk field_name;
            };
            if (std.mem.eql(u8, json_key, stripped)) {
                @field(theme, field_name) = escape;
                return;
            }
        }
    }
}

fn parseSlotSpec(value: std.json.Value) ParseError!SlotSpec {
    return switch (value) {
        .string => |s| blk: {
            const parsed = parseHexColor(s) orelse return error.InvalidTheme;
            if (parsed.alpha != 0xff) return error.InvalidTheme;
            break :blk SlotSpec{ .fg = parsed.rgb };
        },
        .object => |object| blk: {
            var spec: SlotSpec = .{};
            if (object.get("fg")) |fg| {
                const parsed = parseHexColor(jsonString(fg) orelse return error.InvalidTheme) orelse return error.InvalidTheme;
                if (parsed.alpha != 0xff) return error.InvalidTheme;
                spec.fg = parsed.rgb;
            }
            if (object.get("bg")) |bg| {
                const parsed = parseHexColor(jsonString(bg) orelse return error.InvalidTheme) orelse return error.InvalidTheme;
                if (parsed.alpha != 0xff) return error.InvalidTheme;
                spec.bg = parsed.rgb;
            }
            if (object.get("bold")) |bold| {
                if (bold != .bool) return error.InvalidTheme;
                spec.bold = bold.bool;
            }
            if (object.get("italic")) |italic| {
                if (italic != .bool) return error.InvalidTheme;
                spec.italic = italic.bool;
            }
            if (spec.fg == null and spec.bg == null) return error.InvalidTheme;
            break :blk spec;
        },
        else => error.InvalidTheme,
    };
}

fn applySlot(theme: *Theme, alloc: std.mem.Allocator, json_key: []const u8, spec: SlotSpec, options: ParseOptions) ParseError!void {
    if (std.mem.eql(u8, json_key, "foreground")) {
        const fg = spec.fg orelse return error.InvalidTheme;
        if (spec.bg != null or spec.bold or spec.italic) return error.InvalidTheme;
        theme.foreground = fg;
        return;
    }
    if (std.mem.eql(u8, json_key, "diff_added_marker") or std.mem.eql(u8, json_key, "diff_removed_marker")) {
        const fg = spec.fg orelse return error.InvalidTheme;
        if (spec.bg != null or spec.bold or spec.italic) return error.InvalidTheme;
        const truecolor = try slotEscapeChecked(alloc, .{ .fg = fg }, true);
        const fallback = try slotEscapeChecked(alloc, .{ .fg = fg }, false);
        if (json_key[5] == 'a') {
            theme.diff_added_marker_truecolor = truecolor;
            theme.diff_added_marker_fallback = fallback;
        } else {
            theme.diff_removed_marker_truecolor = truecolor;
            theme.diff_removed_marker_fallback = fallback;
        }
        return;
    }
    assignSlotEscape(theme, json_key, try slotEscapeChecked(alloc, spec, options.truecolor));
}

fn parseNative(alloc: std.mem.Allocator, root: std.json.ObjectMap, options: ParseOptions) ParseError!Theme {
    var light = false;
    if (root.get("type")) |type_value| {
        const type_string = jsonString(type_value) orelse return error.InvalidTheme;
        if (std.ascii.eqlIgnoreCase(type_string, "light")) {
            light = true;
        } else if (!std.ascii.eqlIgnoreCase(type_string, "dark")) {
            return error.InvalidTheme;
        }
    }
    var theme = builtin(light);
    if (root.get("name")) |name_value| {
        const name = jsonString(name_value) orelse return error.InvalidTheme;
        if (name.len == 0) return error.InvalidTheme;
        theme.name = try alloc.dupe(u8, name);
    }
    if (root.get("colors")) |colors_value| {
        if (colors_value != .object) return error.InvalidTheme;
        var it = colors_value.object.iterator();
        while (it.next()) |entry| {
            const spec = try parseSlotSpec(entry.value_ptr.*);
            try applySlot(&theme, alloc, entry.key_ptr.*, spec, options);
        }
        if (colors_value.object.get("accent") == null and colors_value.object.get("permission_auto") != null) {
            theme.accent_style = theme.permission_auto_style;
        }
    }
    if (root.get("syntax")) |syntax_value| {
        switch (syntax_value) {
            .object => |syntax_object| try applySyntax(&theme, alloc, syntax_object, options),
            .bool => |enabled| theme.syntax.enabled = enabled,
            else => return error.InvalidTheme,
        }
    }
    return theme;
}

fn applySyntax(theme: *Theme, alloc: std.mem.Allocator, syntax: std.json.ObjectMap, options: ParseOptions) ParseError!void {
    defer followSyntaxSlots(theme, syntax.get("constant") != null);
    var it = syntax.iterator();
    while (it.next()) |entry| {
        const spec = try parseSlotSpec(entry.value_ptr.*);
        const resolved = try slotEscapeChecked(alloc, spec, options.truecolor);
        if (std.mem.eql(u8, entry.key_ptr.*, "keyword")) {
            theme.syntax.keyword_style = resolved;
        } else if (std.mem.eql(u8, entry.key_ptr.*, "string")) {
            theme.syntax.string_style = resolved;
        } else if (std.mem.eql(u8, entry.key_ptr.*, "number")) {
            theme.syntax.number_style = resolved;
        } else if (std.mem.eql(u8, entry.key_ptr.*, "comment")) {
            theme.syntax.comment_style = resolved;
        } else if (std.mem.eql(u8, entry.key_ptr.*, "function")) {
            theme.syntax.function_style = resolved;
        } else if (std.mem.eql(u8, entry.key_ptr.*, "variable")) {
            theme.syntax.variable_style = resolved;
        } else if (std.mem.eql(u8, entry.key_ptr.*, "operator")) {
            theme.syntax.operator_style = resolved;
        } else if (std.mem.eql(u8, entry.key_ptr.*, "constant")) {
            theme.syntax.constant_style = resolved;
        } else if (std.mem.eql(u8, entry.key_ptr.*, "type")) {
            theme.syntax.type_style = resolved;
        } else if (std.mem.eql(u8, entry.key_ptr.*, "punctuation")) {
            theme.syntax.punctuation_style = resolved;
        }
    }
}

fn followSyntaxSlots(theme: *Theme, constant_set: bool) void {
    const base = builtin(theme.light).syntax;
    if (!constant_set and !std.mem.eql(u8, theme.syntax.number_style, base.number_style)) {
        theme.syntax.constant_style = theme.syntax.number_style;
    }
    if (!std.mem.eql(u8, theme.syntax.function_style, base.function_style)) {
        theme.syntax.code_function_style = theme.syntax.function_style;
    }
}

const VsCodeSlot = struct {
    key: []const u8,
    sources: []const []const u8,
    bg_sources: []const []const u8 = &.{},
    bold: bool = false,
};

const vscode_slot_map = [_]VsCodeSlot{
    .{ .key = "divider", .sources = &.{ "editorLineNumber.foreground", "panel.border" } },
    .{ .key = "hint", .sources = &.{ "editor.foreground", "foreground" } },
    .{ .key = "statusline", .sources = &.{ "statusBar.foreground", "editor.foreground", "foreground" } },
    .{ .key = "tag", .sources = &.{ "editor.foreground", "foreground" }, .bold = true },
    .{ .key = "subtitle", .sources = &.{ "editor.foreground", "foreground" }, .bold = true },
    .{ .key = "system_notice_label", .sources = &.{ "editor.foreground", "foreground" }, .bold = true },
    .{ .key = "system_notice_text", .sources = &.{ "editor.foreground", "foreground" } },
    .{ .key = "dim", .sources = &.{ "editorLineNumber.foreground", "editor.foreground", "foreground" } },
    .{ .key = "link", .sources = &.{"textLink.foreground"} },
    .{ .key = "warning", .sources = &.{ "editorWarning.foreground", "terminal.ansiYellow" } },
    .{ .key = "green", .sources = &.{"terminal.ansiGreen"} },
    .{ .key = "red", .sources = &.{"terminal.ansiRed"} },
    .{ .key = "diff_added", .sources = &.{ "editorGutter.addedBackground", "terminal.ansiGreen" } },
    .{ .key = "diff_removed", .sources = &.{ "editorGutter.deletedBackground", "terminal.ansiRed" } },
    .{ .key = "diff_added_marker", .sources = &.{ "editorGutter.addedBackground", "terminal.ansiGreen" } },
    .{ .key = "diff_removed_marker", .sources = &.{ "editorGutter.deletedBackground", "terminal.ansiRed" } },
    .{ .key = "approval_button_inactive", .sources = &.{ "editor.foreground", "foreground" }, .bg_sources = &.{"editor.lineHighlightBackground"} },
    .{ .key = "selected_completion", .sources = &.{ "editor.foreground", "foreground" }, .bold = true },
    .{ .key = "permission_auto", .sources = &.{ "editor.foreground", "foreground" } },
    .{ .key = "user_card_marker", .sources = &.{ "editor.foreground", "foreground" } },
    .{ .key = "user_card_accent", .sources = &.{ "editor.foreground", "foreground" } },
    .{ .key = "inline_code", .sources = &.{ "terminal.ansiCyan", "editor.foreground", "foreground" } },
    .{ .key = "task_completed", .sources = &.{ "terminal.ansiGreen", "editor.foreground", "foreground" } },
    .{ .key = "tool_stdout", .sources = &.{ "terminal.foreground", "editor.foreground", "foreground" } },
    .{ .key = "tool_stderr", .sources = &.{ "editorWarning.foreground", "terminal.foreground", "editor.foreground" } },
    .{ .key = "accent", .sources = &.{ "focusBorder", "button.background" } },
    .{ .key = "diff_added_word", .sources = &.{}, .bg_sources = &.{ "diffEditor.insertedTextBackground", "diffEditor.insertedLineBackground" } },
    .{ .key = "diff_removed_word", .sources = &.{}, .bg_sources = &.{ "diffEditor.removedTextBackground", "diffEditor.removedLineBackground" } },
    .{ .key = "agent_1", .sources = &.{"terminal.ansiBlue"} },
    .{ .key = "agent_2", .sources = &.{"terminal.ansiMagenta"} },
    .{ .key = "agent_3", .sources = &.{"terminal.ansiCyan"} },
    .{ .key = "agent_4", .sources = &.{"terminal.ansiYellow"} },
    .{ .key = "agent_5", .sources = &.{"terminal.ansiGreen"} },
    .{ .key = "agent_6", .sources = &.{"terminal.ansiRed"} },
};

const vscode_markdown_scopes = [_]struct { slot: []const u8, scope: []const u8 }{
    .{ .slot = "heading", .scope = "markup.heading" },
    .{ .slot = "quote", .scope = "markup.quote" },
    .{ .slot = "list_marker", .scope = "punctuation.definition.list" },
};

const vscode_syntax_scopes = [_]struct { slot: []const u8, scope: []const u8 }{
    .{ .slot = "keyword", .scope = "keyword" },
    .{ .slot = "string", .scope = "string" },
    .{ .slot = "number", .scope = "constant.numeric" },
    .{ .slot = "comment", .scope = "comment" },
    .{ .slot = "function", .scope = "entity.name.function" },
    .{ .slot = "variable", .scope = "variable" },
    .{ .slot = "operator", .scope = "keyword.operator" },
    .{ .slot = "constant", .scope = "constant.language" },
    .{ .slot = "type", .scope = "entity.name.type" },
    .{ .slot = "punctuation", .scope = "punctuation" },
};

fn vscodeColor(colors: ?std.json.ObjectMap, sources: []const []const u8, bg: Rgb) ?Rgb {
    const map = colors orelse return null;
    for (sources) |key| {
        if (map.get(key)) |value| {
            if (jsonString(value)) |s| {
                if (parseHexColor(s)) |parsed| return blendOver(parsed.rgb, parsed.alpha, bg);
            }
        }
    }
    return null;
}

const ScopeMatch = struct { rgb: Rgb, bold: bool, italic: bool };

fn tokenColorMatch(token_colors: []const std.json.Value, want: []const u8, bg: Rgb) ?ScopeMatch {
    var best_score: u8 = 0;
    var best: ?ScopeMatch = null;
    for (token_colors) |entry| {
        if (entry != .object) continue;
        const settings = switch (entry.object.get("settings") orelse continue) {
            .object => |object| object,
            else => continue,
        };
        const foreground = blk: {
            const value = settings.get("foreground") orelse break :blk null;
            const s = jsonString(value) orelse break :blk null;
            const parsed = parseHexColor(s) orelse break :blk null;
            break :blk blendOver(parsed.rgb, parsed.alpha, bg);
        } orelse continue;

        var score: u8 = 0;
        switch (entry.object.get("scope") orelse continue) {
            .string => |s| score = scopeAlternativesScore(s, want),
            .array => |items| {
                for (items.items) |item| {
                    const s = jsonString(item) orelse continue;
                    score = @max(score, scopeAlternativesScore(s, want));
                }
            },
            else => continue,
        }
        if (score == 0 or score < best_score) continue;

        var bold = false;
        var italic = false;
        if (settings.get("fontStyle")) |font_style| {
            if (jsonString(font_style)) |s| {
                bold = std.mem.find(u8, s, "bold") != null;
                italic = std.mem.find(u8, s, "italic") != null;
            }
        }
        best_score = score;
        best = .{ .rgb = foreground, .bold = bold, .italic = italic };
    }
    return best;
}

fn scopeAlternativesScore(scopes: []const u8, want: []const u8) u8 {
    var best: u8 = 0;
    var it = std.mem.splitScalar(u8, scopes, ',');
    while (it.next()) |part| {
        const alt = std.mem.trim(u8, part, " \t");
        if (std.mem.findScalar(u8, alt, ' ') != null) continue;
        if (std.mem.eql(u8, alt, want)) {
            best = @max(best, 2);
        } else if (std.mem.startsWith(u8, alt, want) and alt.len > want.len and alt[want.len] == '.') {
            best = @max(best, 1);
        }
    }
    return best;
}

fn parseVsCode(alloc: std.mem.Allocator, root: std.json.ObjectMap, options: ParseOptions) ParseError!Theme {
    const colors: ?std.json.ObjectMap = switch (root.get("colors") orelse .null) {
        .object => |object| object,
        else => null,
    };

    const declared_bg = vscodeColor(colors, &.{"editor.background"}, .{ .r = 0, .g = 0, .b = 0 });
    var light = false;
    if (root.get("type")) |type_value| {
        const type_string = jsonString(type_value) orelse return error.InvalidTheme;
        if (std.ascii.eqlIgnoreCase(type_string, "light") or std.ascii.eqlIgnoreCase(type_string, "hc-light")) {
            light = true;
        } else if (std.ascii.eqlIgnoreCase(type_string, "dark") or std.ascii.eqlIgnoreCase(type_string, "hc")) {
            light = false;
        } else {
            return error.InvalidTheme;
        }
    } else if (declared_bg) |bg| {
        const luminance = (@as(u32, bg.r) * 299 + @as(u32, bg.g) * 587 + @as(u32, bg.b) * 114) / 1000;
        light = luminance >= 128;
    }

    const blend_bg = declared_bg orelse if (light) Rgb{ .r = 0xff, .g = 0xff, .b = 0xff } else Rgb{ .r = 0, .g = 0, .b = 0 };

    var theme = builtin(light);
    if (root.get("name")) |name_value| {
        if (jsonString(name_value)) |name| {
            if (name.len > 0) theme.name = try alloc.dupe(u8, name);
        }
    }

    for (vscode_slot_map) |mapping| {
        const fg = vscodeColor(colors, mapping.sources, blend_bg);
        const bg = vscodeColor(colors, mapping.bg_sources, blend_bg);
        if (fg == null and bg == null) continue;
        const spec: SlotSpec = .{ .fg = fg, .bg = bg, .bold = mapping.bold };
        try applySlot(&theme, alloc, mapping.key, spec, options);
    }

    if (root.get("tokenColors")) |token_colors| {
        if (token_colors == .array) {
            inline for (vscode_syntax_scopes) |target| {
                if (tokenColorMatch(token_colors.array.items, target.scope, blend_bg)) |match| {
                    const resolved = try slotEscapeChecked(alloc, .{ .fg = match.rgb, .bold = match.bold, .italic = match.italic }, options.truecolor);
                    @field(theme.syntax, target.slot ++ "_style") = resolved;
                }
            }
            inline for (vscode_markdown_scopes) |target| {
                if (tokenColorMatch(token_colors.array.items, target.scope, blend_bg)) |match| {
                    try applySlot(&theme, alloc, target.slot, .{ .fg = match.rgb, .bold = match.bold, .italic = match.italic }, options);
                }
            }
            followSyntaxSlots(&theme, !std.mem.eql(u8, theme.syntax.constant_style, builtin(light).syntax.constant_style));
        }
    }
    const base = builtin(light);
    if (std.mem.eql(u8, theme.accent_style, base.accent_style) and
        !std.mem.eql(u8, theme.permission_auto_style, base.permission_auto_style))
    {
        theme.accent_style = theme.permission_auto_style;
    }
    return theme;
}

pub const NamedTheme = struct {
    name: []const u8,
    description: []const u8,
    index: u8,

    pub fn bytes(self: NamedTheme, light: bool) []const u8 {
        const slot: usize = @as(usize, self.index) * 2 + @intFromBool(light);
        return cold_blob.themes.slice(slot);
    }
};

fn shipped(comptime name: []const u8, comptime description: []const u8) NamedTheme {
    return .{
        .name = name,
        .description = description,
        .index = cold_blob.themeIndex(name),
    };
}

fn withoutJsonSpace(comptime json: []const u8) []const u8 {
    @setEvalBranchQuota(64 * json.len + 1000);
    comptime var out: [json.len]u8 = undefined;
    comptime var len: usize = 0;
    comptime var in_string = false;
    comptime var escaped = false;
    inline for (json) |byte| {
        if (in_string) {
            out[len] = byte;
            len += 1;
            if (escaped) {
                escaped = false;
            } else if (byte == '\\') {
                escaped = true;
            } else if (byte == '"') {
                in_string = false;
            }
        } else if (!std.ascii.isWhitespace(byte)) {
            out[len] = byte;
            len += 1;
            if (byte == '"') in_string = true;
        }
    }
    const compact = out[0..len].*;
    return &compact;
}

test "shipped themes drop JSON spacing and inflate byte for byte" {
    try std.testing.expectEqualStrings("{\"a\":\"x y\\\" z\",\"b\":[1,2]}", comptime withoutJsonSpace("{\n  \"a\": \"x y\\\" z\",\n  \"b\": [ 1, 2 ]\n}\n"));
    inline for (.{ "geist", "breadbin", "dotmatrix", "beige" }) |name| {
        const theme = namedTheme(name).?;
        try std.testing.expectEqualStrings(
            comptime withoutJsonSpace(@embedFile("themes/" ++ name ++ "-dark.json")),
            theme.bytes(false),
        );
        try std.testing.expectEqualStrings(
            comptime withoutJsonSpace(@embedFile("themes/" ++ name ++ "-light.json")),
            theme.bytes(true),
        );
    }
    for (named_themes) |theme| {
        for ([_]bool{ false, true }) |light| {
            try std.testing.expect(std.mem.findScalar(u8, theme.bytes(light), '\n') == null);
            var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, theme.bytes(light), .{});
            parsed.deinit();
        }
    }
}

pub const named_themes = [_]NamedTheme{
    shipped("geist", "grays and teal, only colors from the Geist palette"),
    shipped("breadbin", "light blue and lavender, like an 8-bit home computer"),
    shipped("dotmatrix", "olive greens, like a handheld game screen"),
    shipped("beige", "cream, brown, and olive, like a beige PC"),
};

pub fn namedTheme(name: []const u8) ?NamedTheme {
    for (named_themes) |theme| {
        if (std.mem.eql(u8, theme.name, name)) return theme;
    }
    return null;
}

pub const AppliedThemes = struct {
    arena: ?std.heap.ArenaAllocator = null,
    kept: std.ArrayList(Theme) = .empty,

    pub fn deinit(self: *AppliedThemes) void {
        if (self.arena) |*arena| arena.deinit();
        self.* = .{};
    }

    pub fn keep(self: *AppliedThemes, gpa: std.mem.Allocator, theme: Theme) !Theme {
        for (self.kept.items) |kept| {
            if (deepEql(Theme, kept, theme)) return kept;
        }
        if (self.arena == null) self.arena = std.heap.ArenaAllocator.init(gpa);
        const alloc = self.arena.?.allocator();
        const copy = try deepCopy(Theme, alloc, theme);
        try self.kept.append(alloc, copy);
        return copy;
    }

    pub fn holds(self: *const AppliedThemes, theme: Theme) bool {
        for (self.kept.items) |kept| {
            if (sharesText(Theme, kept, theme)) return true;
        }
        return false;
    }
};

fn sharesText(comptime T: type, a: T, b: T) bool {
    if (T == []const u8) return a.len > 0 and b.len > 0 and a.ptr == b.ptr;
    switch (@typeInfo(T)) {
        .@"struct" => |info| {
            inline for (info.field_names) |name| {
                if (sharesText(@FieldType(T, name), @field(a, name), @field(b, name))) return true;
            }
            return false;
        },
        else => {
            comptime assertPlainData(T);
            return false;
        },
    }
}

fn deepCopy(comptime T: type, alloc: std.mem.Allocator, value: T) !T {
    if (T == []const u8) return alloc.dupe(u8, value);
    switch (@typeInfo(T)) {
        .@"struct" => |info| {
            var copy: T = value;
            inline for (info.field_names) |name| {
                @field(copy, name) = try deepCopy(@FieldType(T, name), alloc, @field(value, name));
            }
            return copy;
        },
        .optional, .bool, .int, .@"enum" => {
            comptime assertPlainData(T);
            return value;
        },
        else => @compileError("deepCopy cannot copy " ++ @typeName(T)),
    }
}

fn deepEql(comptime T: type, a: T, b: T) bool {
    if (T == []const u8) return std.mem.eql(u8, a, b);
    switch (@typeInfo(T)) {
        .@"struct" => |info| {
            inline for (info.field_names) |name| {
                if (!deepEql(@FieldType(T, name), @field(a, name), @field(b, name))) return false;
            }
            return true;
        },
        else => {
            comptime assertPlainData(T);
            return std.meta.eql(a, b);
        },
    }
}

fn assertPlainData(comptime T: type) void {
    switch (@typeInfo(T)) {
        .bool, .int, .@"enum" => {},
        .optional => |info| assertPlainData(info.child),
        .@"struct" => |info| inline for (info.field_names) |name| assertPlainData(@FieldType(T, name)),
        else => @compileError(@typeName(T) ++ " is not plain data"),
    }
}

test "applied themes know a theme drawn from a kept copy, and not fx's own" {
    var applied: AppliedThemes = .{};
    defer applied.deinit();
    try std.testing.expect(!applied.holds(builtin(false)));
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    const parsed = try parse(scratch.allocator(), namedTheme("geist").?.bytes(false), .{});
    const kept = try applied.keep(std.testing.allocator, parsed);
    try std.testing.expect(applied.holds(kept));
    try std.testing.expect(!applied.holds(parsed));
    try std.testing.expect(!applied.holds(builtin(false)));
    try std.testing.expect(!applied.holds(off(false)));
}

test "applied themes keep one copy of each theme and outlive the memory it came from" {
    var applied: AppliedThemes = .{};
    defer applied.deinit();
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    const first = try parse(scratch.allocator(), namedTheme("geist").?.bytes(false), .{});
    const kept = try applied.keep(std.testing.allocator, first);
    _ = scratch.reset(.free_all);
    for (0..20) |_| {
        const again = try parse(scratch.allocator(), namedTheme("geist").?.bytes(false), .{});
        try std.testing.expectEqual(kept.dim_style.ptr, (try applied.keep(std.testing.allocator, again)).dim_style.ptr);
        _ = scratch.reset(.free_all);
    }
    scratch.deinit();
    try std.testing.expectEqual(@as(usize, 1), applied.kept.items.len);
    try std.testing.expect(deepEql(Theme, kept, kept));
    try std.testing.expect(std.mem.startsWith(u8, kept.dim_style, "\x1b["));
    _ = try applied.keep(std.testing.allocator, fx_dark);
    try std.testing.expectEqual(@as(usize, 2), applied.kept.items.len);
}

test "off draws every slot in the terminal's own colors, each with its own escape" {
    const theme = off(true);
    try std.testing.expect(theme.light);
    try std.testing.expect(!off(false).light);
    try std.testing.expect(theme.palette_only);
    try std.testing.expect(theme.foreground == null);
    try std.testing.expectEqualStrings("off", theme.name);
    for (0..style_slot_count) |index| {
        const escape = styleSlot(theme, index);
        try std.testing.expect(escape.len <= max_restorable_open_bytes);
        try std.testing.expect(std.mem.startsWith(u8, escape, "\x1b[") and std.mem.endsWith(u8, escape, "m"));
        var params = std.mem.splitScalar(u8, escape[2 .. escape.len - 1], ';');
        while (params.next()) |param| {
            const value = try std.fmt.parseUnsigned(u8, param, 10);
            const palette = (value >= 30 and value <= 37) or (value >= 90 and value <= 97);
            try std.testing.expect(palette or value == 39 or value == 1 or value == 7);
        }
        for (0..index) |earlier| {
            try std.testing.expect(!std.mem.eql(u8, escape, styleSlot(theme, earlier)));
        }
    }
    try std.testing.expectEqualStrings("\x1b[90m", theme.divider_style);
    try std.testing.expectEqualStrings("\x1b[090m", theme.statusline_style);
    try std.testing.expectEqualStrings("\x1b[1;39m", theme.tag_style);
    try std.testing.expectEqualStrings("\x1b[39m\x1b[22m", closingFor(theme.tag_style));
}

test "builtin selects the variant matching the light flag" {
    try std.testing.expectEqualStrings("fx-dark", builtin(false).name);
    try std.testing.expectEqualStrings("fx-light", builtin(true).name);
    try std.testing.expect(!builtin(false).light);
    try std.testing.expect(builtin(true).light);
}

const optional_slots = [_][]const u8{
    "diff_added_word_style", "diff_removed_word_style", "heading_open",        "quote_open",
    "list_marker_open",      "rule_open",               "agent_1_style",       "agent_2_style",
    "agent_3_style",         "agent_4_style",           "agent_5_style",       "agent_6_style",
    "type_style",            "punctuation_style",       "code_function_style",
};

fn isOptionalSlot(comptime name: []const u8) bool {
    @setEvalBranchQuota(20_000);
    inline for (optional_slots) |optional| {
        if (comptime std.mem.eql(u8, optional, name)) return true;
    }
    return false;
}

test "every theme slot is populated" {
    @setEvalBranchQuota(20_000);
    const info = @typeInfo(Theme).@"struct";
    inline for (info.field_names, info.field_types) |field_name, field_type| {
        if (comptime isOptionalSlot(field_name)) {
            try std.testing.expectEqualStrings("", @field(fx_dark, field_name));
            try std.testing.expectEqualStrings("", @field(fx_light, field_name));
        } else if (field_type == []const u8) {
            try std.testing.expect(@field(fx_dark, field_name).len > 0);
            try std.testing.expect(@field(fx_light, field_name).len > 0);
        } else if (field_type == SyntaxPalette) {
            const syntax_info = @typeInfo(SyntaxPalette).@"struct";
            inline for (syntax_info.field_names, syntax_info.field_types) |syntax_name, syntax_type| {
                if (syntax_type != []const u8) continue;
                if (comptime isOptionalSlot(syntax_name)) continue;
                try std.testing.expect(@field(fx_dark.syntax, syntax_name).len > 0);
                try std.testing.expect(@field(fx_light.syntax, syntax_name).len > 0);
            }
        }
    }
}

test "builtin themes pin the historical fx palette bytes" {
    try std.testing.expectEqualStrings("\x1b[38;5;240m", fx_dark.divider_style);
    try std.testing.expectEqualStrings("\x1b[38;5;255m", fx_dark.hint_style);
    try std.testing.expectEqualStrings("\x1b[38;5;245m", fx_dark.statusline_style);
    try std.testing.expectEqualStrings("\x1b[38;5;255m", fx_dark.user_card_marker_style);
    try std.testing.expectEqualStrings("\x1b[38;5;252m", fx_dark.user_card_accent_style);
    try std.testing.expectEqualStrings("\x1b[38;5;255m", fx_dark.inline_code_open);
    try std.testing.expectEqualStrings("\x1b[38;5;252m", fx_dark.task_completed_open);
    try std.testing.expectEqualStrings("\x1b[38;5;245m", fx_dark.tool_stdout_style);
    try std.testing.expectEqualStrings("\x1b[38;5;252m", fx_dark.tool_stderr_style);
    try std.testing.expectEqualStrings("\x1b[38;5;252m", fx_dark.syntax.keyword_style);
    try std.testing.expectEqualStrings("\x1b[38;5;245m", fx_dark.syntax.comment_style);

    try std.testing.expectEqualStrings("\x1b[38;5;250m", fx_light.divider_style);
    try std.testing.expectEqualStrings("\x1b[38;5;235m", fx_light.hint_style);
    try std.testing.expectEqualStrings("\x1b[38;5;241m", fx_light.statusline_style);
    try std.testing.expectEqualStrings("\x1b[38;5;235m", fx_light.user_card_marker_style);
    try std.testing.expectEqualStrings("\x1b[38;5;238m", fx_light.user_card_accent_style);
    try std.testing.expectEqualStrings("\x1b[38;5;235m", fx_light.inline_code_open);
    try std.testing.expectEqualStrings("\x1b[38;5;238m", fx_light.task_completed_open);
    try std.testing.expectEqualStrings("\x1b[38;5;245m", fx_light.tool_stdout_style);
    try std.testing.expectEqualStrings("\x1b[38;5;252m", fx_light.tool_stderr_style);
    try std.testing.expectEqualStrings("\x1b[38;5;238m", fx_light.syntax.keyword_style);
    try std.testing.expectEqualStrings("\x1b[38;5;243m", fx_light.syntax.comment_style);

    try std.testing.expectEqualStrings("\x1b[38;2;48;164;108m", fx_dark.diff_added_marker_truecolor);
    try std.testing.expectEqualStrings("\x1b[38;2;229;72;77m", fx_dark.diff_removed_marker_truecolor);
    try std.testing.expectEqualStrings("\x1b[38;5;71m", fx_dark.diff_added_marker_fallback);
    try std.testing.expectEqualStrings("\x1b[38;5;167m", fx_dark.diff_removed_marker_fallback);
    try std.testing.expectEqualStrings(fx_dark.diff_added_marker_truecolor, fx_light.diff_added_marker_truecolor);
    try std.testing.expectEqualStrings(fx_dark.diff_removed_marker_truecolor, fx_light.diff_removed_marker_truecolor);
    try std.testing.expectEqualStrings(fx_dark.diff_added_marker_fallback, fx_light.diff_added_marker_fallback);
    try std.testing.expectEqualStrings(fx_dark.diff_removed_marker_fallback, fx_light.diff_removed_marker_fallback);
}

test "activate switches the current theme seen by core producers" {
    const previous = current();
    defer activate(previous);
    activate(fx_light);
    try std.testing.expectEqualStrings("fx-light", current().name);
    activate(fx_dark);
    try std.testing.expectEqualStrings("fx-dark", current().name);
}

test "parseHexColor accepts the hex forms VS Code themes use" {
    const short = parseHexColor("#fff").?;
    try std.testing.expectEqual(@as(u8, 0xff), short.rgb.r);
    try std.testing.expectEqual(@as(u8, 0xff), short.alpha);

    const full = parseHexColor("#82D2CE").?;
    try std.testing.expectEqual(@as(u8, 0x82), full.rgb.r);
    try std.testing.expectEqual(@as(u8, 0xd2), full.rgb.g);
    try std.testing.expectEqual(@as(u8, 0xce), full.rgb.b);

    const alpha = parseHexColor("#F0F0F026").?;
    try std.testing.expectEqual(@as(u8, 0x26), alpha.alpha);

    try std.testing.expect(parseHexColor("fff") == null);
    try std.testing.expect(parseHexColor("#ff") == null);
    try std.testing.expect(parseHexColor("#fffff") == null);
    try std.testing.expect(parseHexColor("#gggggg") == null);
    try std.testing.expect(parseHexColor("") == null);
}

test "blendOver composites translucent colors onto a background" {
    const bg = Rgb{ .r = 0x18, .g = 0x18, .b = 0x18 };
    const solid = blendOver(.{ .r = 0xf0, .g = 0xf0, .b = 0xf0 }, 0xff, bg);
    try std.testing.expectEqual(@as(u8, 0xf0), solid.r);

    const faint = blendOver(.{ .r = 0xf0, .g = 0xf0, .b = 0xf0 }, 0x26, bg);
    try std.testing.expect(faint.r > bg.r and faint.r < 0x40);
    try std.testing.expectEqual(faint.r, faint.g);
    try std.testing.expectEqual(faint.g, faint.b);
}

test "rgbToAnsi256 lands on the expected palette indexes" {
    try std.testing.expectEqual(@as(u8, 16), rgbToAnsi256(0, 0, 0));
    try std.testing.expectEqual(@as(u8, 231), rgbToAnsi256(255, 255, 255));
    try std.testing.expectEqual(@as(u8, 196), rgbToAnsi256(255, 0, 0));
    try std.testing.expectEqual(@as(u8, 46), rgbToAnsi256(0, 255, 0));
    try std.testing.expectEqual(@as(u8, 21), rgbToAnsi256(0, 0, 255));
    try std.testing.expectEqual(@as(u8, 244), rgbToAnsi256(0x80, 0x80, 0x80));
}

test "parse resolves a native theme overlay on the matching builtin" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const doc =
        \\{
        \\  "name": "test-native",
        \\  "colors": {
        \\    "divider": "#ff0000",
        \\    "approval_button_inactive": { "fg": "#191c22", "bg": "#81a1c1", "bold": true },
        \\    "diff_added_marker": "#30a46c"
        \\  },
        \\  "syntax": { "keyword": "#82d2ce", "comment": { "fg": "#6a9955", "italic": true } }
        \\}
    ;
    const theme = try parse(alloc, doc, .{ .truecolor = true });
    try std.testing.expectEqualStrings("test-native", theme.name);
    try std.testing.expect(!theme.light);
    try std.testing.expectEqualStrings("\x1b[38;2;255;0;0m", theme.divider_style);
    try std.testing.expectEqualStrings("\x1b[1;38;2;25;28;34;48;2;129;161;193m", theme.approval_button_inactive_style);
    try std.testing.expectEqualStrings("\x1b[38;2;48;164;108m", theme.diff_added_marker_truecolor);
    try std.testing.expectEqualStrings(fx_dark.diff_removed_marker_truecolor, theme.diff_removed_marker_truecolor);
    try std.testing.expectEqualStrings("\x1b[38;2;130;210;206m", theme.syntax.keyword_style);
    try std.testing.expectEqualStrings("\x1b[3;38;2;106;153;85m", theme.syntax.comment_style);
    try std.testing.expectEqualStrings(fx_dark.hint_style, theme.hint_style);
    try std.testing.expectEqualStrings(fx_dark.syntax.string_style, theme.syntax.string_style);
}

test "parse reads foreground as one color for the terminal's default text" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const theme = try parse(alloc, "{ \"colors\": { \"foreground\": \"#C8D3F5\" } }", .{ .truecolor = true });
    try std.testing.expectEqual(Rgb{ .r = 0xC8, .g = 0xD3, .b = 0xF5 }, theme.foreground.?);
    try std.testing.expect(fx_dark.foreground == null);
    try std.testing.expect((try parse(alloc, "{ \"colors\": { \"link\": \"#58A6FF\" } }", .{})).foreground == null);
    for (named_themes) |named| {
        try std.testing.expect((try parse(alloc, named.bytes(false), .{})).foreground == null);
        try std.testing.expect((try parse(alloc, named.bytes(true), .{})).foreground == null);
    }

    try std.testing.expectError(error.InvalidTheme, parse(alloc, "{ \"colors\": { \"foreground\": { \"fg\": \"#C8D3F5\", \"bold\": true } } }", .{}));
    try std.testing.expectError(error.InvalidTheme, parse(alloc, "{ \"colors\": { \"foreground\": { \"bg\": \"#000000\" } } }", .{}));
}

test "parse honors a native syntax boolean switch" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const disabled = try parse(alloc, "{ \"name\": \"no-syntax\", \"syntax\": false }", .{ .truecolor = true });
    try std.testing.expect(!disabled.syntax.enabled);
    try std.testing.expectEqualStrings(fx_dark.syntax.keyword_style, disabled.syntax.keyword_style);

    const enabled = try parse(alloc, "{ \"name\": \"yes-syntax\", \"syntax\": true }", .{ .truecolor = true });
    try std.testing.expect(enabled.syntax.enabled);

    const object = try parse(alloc, "{ \"name\": \"obj-syntax\", \"syntax\": { \"keyword\": \"#ff0000\" } }", .{ .truecolor = true });
    try std.testing.expect(object.syntax.enabled);

    try std.testing.expectError(error.InvalidTheme, parse(alloc, "{ \"syntax\": 3 }", .{ .truecolor = true }));
}

test "parse quantizes native themes for 256-color terminals" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const theme = try parse(alloc, "{ \"colors\": { \"divider\": \"#ff0000\", \"diff_added_marker\": \"#30a46c\" } }", .{ .truecolor = false });
    try std.testing.expectEqualStrings("\x1b[38;5;196m", theme.divider_style);
    try std.testing.expectEqualStrings("\x1b[38;2;48;164;108m", theme.diff_added_marker_truecolor);
    const fallback_n = rgbToAnsi256(0x30, 0xa4, 0x6c);
    try std.testing.expectEqualStrings(try alloc.print("\x1b[38;5;{d}m", .{fallback_n}), theme.diff_added_marker_fallback);
}

test "parse resolves a VS Code theme through the adapter" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const doc =
        \\{
        \\  "name": "Test Dark",
        \\  "colors": {
        \\    "editor.background": "#181818",
        \\    "editor.foreground": "#F0F0F0",
        \\    "statusBar.foreground": "#F0F0F099",
        \\    "editorLineNumber.foreground": "#F0F0F05C",
        \\    "editorWarning.foreground": "#F1B467",
        \\    "terminal.ansiGreen": "#3FA266",
        \\    "terminal.ansiRed": "#FC6B83",
        \\    "button.background": "#81A1C1",
        \\    "button.foreground": "#191c22"
        \\  },
        \\  "tokenColors": [
        \\    { "scope": "keyword.operator", "settings": { "foreground": "#111111" } },
        \\    { "scope": "keyword", "settings": { "foreground": "#82D2CE" } },
        \\    { "scope": ["string", "markup"], "settings": { "foreground": "#A8CC7C" } },
        \\    { "scope": "comment markup.link", "settings": { "foreground": "#000000" } },
        \\    { "scope": "comment", "settings": { "foreground": "#6A9955", "fontStyle": "italic" } }
        \\  ]
        \\}
    ;
    const theme = try parse(alloc, doc, .{ .truecolor = true });
    try std.testing.expectEqualStrings("Test Dark", theme.name);
    try std.testing.expect(!theme.light);
    try std.testing.expectEqualStrings("\x1b[38;2;240;240;240m", theme.hint_style);
    const status_expected = blendOver(.{ .r = 0xf0, .g = 0xf0, .b = 0xf0 }, 0x99, .{ .r = 0x18, .g = 0x18, .b = 0x18 });
    try std.testing.expectEqualStrings(try alloc.print("\x1b[38;2;{d};{d};{d}m", .{ status_expected.r, status_expected.g, status_expected.b }), theme.statusline_style);
    try std.testing.expectEqualStrings("\x1b[38;2;241;180;103m", theme.warning_style);
    try std.testing.expectEqualStrings("\x1b[38;2;63;162;102m", theme.green_style);
    try std.testing.expectEqualStrings("\x1b[38;2;252;107;131m", theme.red_style);
    try std.testing.expectEqualStrings("\x1b[38;2;130;210;206m", theme.syntax.keyword_style);
    try std.testing.expectEqualStrings("\x1b[38;2;168;204;124m", theme.syntax.string_style);
    try std.testing.expectEqualStrings("\x1b[3;38;2;106;153;85m", theme.syntax.comment_style);
    try std.testing.expectEqualStrings(fx_dark.syntax.number_style, theme.syntax.number_style);
}

test "parse honors an explicit VS Code type field over background luminance" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const theme = try parse(alloc, "{ \"type\": \"light\", \"colors\": { \"editor.background\": \"#181818\" } }", .{ .truecolor = true });
    try std.testing.expect(theme.light);
    try std.testing.expectEqualStrings(fx_light.dim_style[0..4], theme.dim_style[0..4]);
}

test "parse rejects malformed themes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    try std.testing.expectError(error.InvalidTheme, parse(alloc, "not json", .{}));
    try std.testing.expectError(error.InvalidTheme, parse(alloc, "[]", .{}));
    try std.testing.expectError(error.InvalidTheme, parse(alloc, "{ \"type\": \"solarized\" }", .{}));
    try std.testing.expectError(error.InvalidTheme, parse(alloc, "{ \"colors\": { \"divider\": \"red\" } }", .{}));
    try std.testing.expectError(error.InvalidTheme, parse(alloc, "{ \"colors\": { \"divider\": { \"bold\": true } } }", .{}));
}

test "every named theme fx ships has a dark and a light variant that parse" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    for (named_themes) |named| {
        for ([_]bool{ false, true }) |light| {
            const theme = try parse(alloc, named.bytes(light), .{});
            try std.testing.expectEqual(light, theme.light);
            try std.testing.expect(!std.mem.eql(u8, theme.link_style, builtin(light).link_style));
            try std.testing.expect(!std.mem.eql(u8, theme.syntax.keyword_style, builtin(light).syntax.keyword_style));
        }
    }
}

test "sgrHasParam parses the parameter list exactly" {
    try std.testing.expect(sgrHasParam("\x1b[38;5;245m", "38"));
    try std.testing.expect(sgrHasParam("\x1b[1;38;2;1;2;3m", "38"));
    try std.testing.expect(sgrHasParam("\x1b[1;38;2;1;2;3m", "1"));
    try std.testing.expect(sgrHasParam("\x1b[3;48;5;240m", "48"));
    try std.testing.expect(sgrHasParam("\x1b[3;48;5;240m", "3"));
    try std.testing.expect(!sgrHasParam("\x1b[3;38;2;1;2;3m", "1"));
    try std.testing.expect(!sgrHasParam("\x1b[38;2;1;2;3m", "3"));
    try std.testing.expect(!sgrHasParam("\x1b[38;5;245m", "3"));
    try std.testing.expect(!sgrHasParam("\x1b[38;5;245m", "8"));
    try std.testing.expect(!sgrHasParam("\x1b[38;5;245m", "48"));
    try std.testing.expect(!sgrHasParam("\x1b[39m", "38"));
    try std.testing.expect(sgrHasParam("\x1b[4;58;5;1m", "58"));
    try std.testing.expect(!sgrHasParam("\x1b[58;5;1m", "1"));
    try std.testing.expect(!sgrHasParam("\x1b[58;2;3;22;0m", "22"));
    try std.testing.expect(sgrHasParam("\x1b[m", ""));
    try std.testing.expect(sgrHasParam("\x1b[;1m", ""));
    try std.testing.expect(!sgrHasParam("\x1b[0m", ""));
    try std.testing.expect(!sgrHasParam("\x1b]8;;\x1b\\", ""));
    try std.testing.expect(!sgrHasParam("\x1b[2K", "2"));
    try std.testing.expect(!sgrHasParam("plain", "38"));
    try std.testing.expect(!sgrHasParam("\x1b[38;5;245", "38"));
}

test "native themes set the markdown, diff word, agent, accent, and new syntax slots" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const theme = try parse(alloc,
        \\{ "colors": {
        \\    "accent": "#ff8800", "heading": { "fg": "#00ff00", "bold": true }, "quote": "#111111",
        \\    "list_marker": "#222222", "rule": "#333333",
        \\    "diff_added_word": { "bg": "#003300" }, "diff_removed_word": { "bg": "#330000" },
        \\    "agent_1": "#0000ff", "agent_6": "#ff00ff" },
        \\  "syntax": { "type": "#444444", "constant": "#555555", "punctuation": "#666666", "function": "#777777" } }
    , .{ .truecolor = true });
    try std.testing.expectEqualStrings("\x1b[38;2;255;136;0m", theme.accent_style);
    try std.testing.expectEqualStrings("\x1b[1;38;2;0;255;0m", theme.heading_open);
    try std.testing.expectEqualStrings("\x1b[38;2;17;17;17m", theme.quote_open);
    try std.testing.expectEqualStrings("\x1b[38;2;34;34;34m", theme.list_marker_open);
    try std.testing.expectEqualStrings("\x1b[38;2;51;51;51m", theme.rule_open);
    try std.testing.expectEqualStrings("\x1b[48;2;0;51;0m", theme.diff_added_word_style);
    try std.testing.expectEqualStrings("\x1b[48;2;51;0;0m", theme.diff_removed_word_style);
    try std.testing.expectEqualStrings("\x1b[38;2;0;0;255m", theme.agent_1_style);
    try std.testing.expectEqualStrings("", theme.agent_2_style);
    try std.testing.expectEqualStrings("\x1b[38;2;68;68;68m", theme.syntax.type_style);
    try std.testing.expectEqualStrings("\x1b[38;2;85;85;85m", theme.syntax.constant_style);
    try std.testing.expectEqualStrings("\x1b[38;2;102;102;102m", theme.syntax.punctuation_style);
    try std.testing.expect(theme.syntax.code_function_style.len > 0);
}

test "older themes keep accent on permission_auto and literals on number" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const theme = try parse(alloc,
        \\{ "colors": { "permission_auto": "#ff0000" }, "syntax": { "number": "#00ff00" } }
    , .{ .truecolor = true });
    try std.testing.expectEqualStrings(try withoutPadding(alloc, theme.permission_auto_style), try withoutPadding(alloc, theme.accent_style));
    try std.testing.expectEqualStrings(try withoutPadding(alloc, theme.syntax.number_style), try withoutPadding(alloc, theme.syntax.constant_style));
    try std.testing.expectEqualStrings("", theme.syntax.code_function_style);
}

fn withoutPadding(alloc: std.mem.Allocator, escape: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var at_value_start = true;
    for (escape, 0..) |byte, index| {
        const more_digits = index + 1 < escape.len and std.ascii.isDigit(escape[index + 1]);
        if (byte == '0' and at_value_start and more_digits) continue;
        at_value_start = byte == ';' or byte == '[';
        try out.append(alloc, byte);
    }
    return out.toOwnedSlice(alloc);
}

test "builtins leave the new slots at their historical look" {
    for ([_]Theme{ fx_dark, fx_light }) |theme| {
        try std.testing.expectEqualStrings(theme.permission_auto_style, theme.accent_style);
        try std.testing.expectEqualStrings(theme.syntax.number_style, theme.syntax.constant_style);
        try std.testing.expectEqualStrings("", theme.heading_open);
        try std.testing.expectEqualStrings("", theme.diff_added_word_style);
        try std.testing.expectEqualStrings("", theme.syntax.code_function_style);
        try std.testing.expectEqualStrings("", agentStyle(theme, "scout"));
    }
}

test "closingFor resets exactly what the open set" {
    try std.testing.expectEqualStrings("\x1b[39m", closingFor(fx_dark.hint_style));
    try std.testing.expectEqualStrings("\x1b[39m", closingFor(fx_dark.inline_code_open));
    try std.testing.expectEqualStrings("\x1b[39m\x1b[22m", closingFor(fx_dark.tag_style));
    try std.testing.expectEqualStrings("\x1b[39m\x1b[23m", closingFor("\x1b[3;38;2;1;2;3m"));
    try std.testing.expectEqualStrings("\x1b[39m\x1b[22m\x1b[23m", closingFor("\x1b[1;3;38;2;1;2;3m"));
    try std.testing.expectEqualStrings("\x1b[39m\x1b[49m\x1b[22m", closingFor("\x1b[48;5;255m\x1b[38;5;235m\x1b[1m"));
    try std.testing.expectEqualStrings("\x1b[39m\x1b[49m", closingFor(fx_dark.approval_button_inactive_style));
}

test "a saved source comes back whole" {
    defer setSource(null, .none);
    setSource("geist", .none);
    noteSourceShown(true);
    const saved = currentSource();
    setSource(null, .dark);
    restoreSource(saved);
    try std.testing.expectEqualStrings("geist", sourceName().?);
    try std.testing.expectEqual(Pin.none, sourcePin());
    try std.testing.expect(sourceShown());

    setSource(null, .off);
    const pinned = currentSource();
    setSource("geist", .none);
    restoreSource(pinned);
    try std.testing.expect(sourceName() == null);
    try std.testing.expectEqual(Pin.off, sourcePin());
}

test "a named source shows only once the theme applied for it is recorded as its own" {
    defer setSource(null, .none);
    setSource("pair-dark", .none);
    try std.testing.expect(!sourceShown());
    noteSourceShown(true);
    try std.testing.expect(sourceShown());
    noteSourceShown(false);
    try std.testing.expect(!sourceShown());
    noteSourceShown(true);
    setSource("pair-dark", .none);
    try std.testing.expect(!sourceShown());
    setSource(null, .none);
    noteSourceShown(true);
    try std.testing.expect(!sourceShown());
}

test "theme source copies the configured name and pin for live re-resolution" {
    defer setSource(null, .none);
    try std.testing.expect(sourceName() == null);
    try std.testing.expect(!variantPinned());

    const donated = try std.testing.allocator.dupe(u8, "cursor-dark");
    setSource(donated, .none);
    std.testing.allocator.free(donated);
    try std.testing.expectEqualStrings("cursor-dark", sourceName().?);
    try std.testing.expect(!variantPinned());

    setSource(null, .off);
    try std.testing.expect(sourceName() == null);
    try std.testing.expect(variantPinned());
    try std.testing.expectEqual(Pin.off, sourcePin());

    setSource("cursor-dark", .none);
    setSource(sourceName().?, .none);
    try std.testing.expectEqualStrings("cursor-dark", sourceName().?);

    const too_long = text_utils.repeat("x", 65);
    setSource(too_long, .none);
    try std.testing.expect(sourceName() == null);
}

test "parse maps the link color and split syntax scopes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const vscode_doc =
        \\{
        \\  "type": "dark",
        \\  "colors": { "textLink.foreground": "#58A6FF" },
        \\  "tokenColors": [
        \\    { "scope": "keyword", "settings": { "foreground": "#82D2CE" } },
        \\    { "scope": "entity.name.function", "settings": { "foreground": "#D2A8FF" } },
        \\    { "scope": "variable.other", "settings": { "foreground": "#FFA657" } },
        \\    { "scope": "keyword.operator", "settings": { "foreground": "#FF7B72" } }
        \\  ]
        \\}
    ;
    const vscode = try parse(alloc, vscode_doc, .{ .truecolor = true });
    try std.testing.expectEqualStrings("\x1b[38;2;88;166;255m", vscode.link_style);
    try std.testing.expectEqualStrings("\x1b[38;2;210;168;255m", vscode.syntax.function_style);
    try std.testing.expectEqualStrings("\x1b[38;2;255;166;87m", vscode.syntax.variable_style);
    try std.testing.expectEqualStrings("\x1b[38;2;255;123;114m", vscode.syntax.operator_style);
    try std.testing.expectEqualStrings("\x1b[38;2;130;210;206m", vscode.syntax.keyword_style);

    const native = try parse(alloc, "{ \"colors\": { \"link\": \"#58A6FF\" }, \"syntax\": { \"function\": \"#D2A8FF\", \"variable\": \"#FFA657\", \"operator\": \"#FF7B72\" } }", .{ .truecolor = true });
    try std.testing.expectEqualStrings("\x1b[38;2;88;166;255m", native.link_style);
    try std.testing.expectEqualStrings("\x1b[38;2;210;168;255m", native.syntax.function_style);
    try std.testing.expectEqualStrings("\x1b[38;2;255;166;87m", native.syntax.variable_style);
    try std.testing.expectEqualStrings("\x1b[38;2;255;123;114m", native.syntax.operator_style);

    const no_link = try parse(alloc, "{ \"type\": \"dark\", \"colors\": {} }", .{ .truecolor = true });
    try std.testing.expectEqualStrings(fx_dark.link_style, no_link.link_style);
}

test "repeated escapes get zero padded forms of the same color" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { escape: []const u8, repeat: usize, want: ?[]const u8 }{
        .{ .escape = "\x1b[38;2;20;20;20m", .repeat = 1, .want = "\x1b[38;2;20;20;020m" },
        .{ .escape = "\x1b[38;2;20;20;20m", .repeat = 2, .want = "\x1b[38;2;20;020;20m" },
        .{ .escape = "\x1b[38;2;20;20;20m", .repeat = 3, .want = "\x1b[38;2;020;20;20m" },
        .{ .escape = "\x1b[38;2;20;20;20m", .repeat = 4, .want = "\x1b[38;2;20;20;0020m" },
        .{ .escape = "\x1b[1;38;5;23m", .repeat = 2, .want = "\x1b[1;38;5;0023m" },
        .{ .escape = "\x1b[38;5;1;48;5;4m", .repeat = 1, .want = "\x1b[38;5;1;48;5;04m" },
        .{ .escape = "\x1b[38;2;1;2;3;48;2;4;5;6m", .repeat = 1, .want = null },
        .{ .escape = "\x1b[38;5;235;1m", .repeat = 1, .want = null },
        .{ .escape = "\x1b[48;5;255m\x1b[38;5;235m\x1b[1m", .repeat = 1, .want = null },
        .{ .escape = "\x1b[1;38;5;23m", .repeat = 3, .want = null },
        .{ .escape = "\x1b[38;2;20;20;20m", .repeat = 10, .want = null },
        .{ .escape = "\x1b[1;3;38;2;255;255;255m", .repeat = 1, .want = "\x1b[1;3;38;2;255;255;0255m" },
        .{ .escape = "\x1b[1;3;38;2;255;255;255m", .repeat = 4, .want = null },
    };
    for (cases) |case| {
        const got = try zeroPaddedEscape(alloc, case.escape, case.repeat);
        defer if (got) |value| alloc.free(value);
        if (case.want) |want| {
            try std.testing.expectEqualStrings(want, got.?);
            try std.testing.expectEqualStrings(closingFor(case.escape), closingFor(got.?));
            try std.testing.expectEqual(sgrHasParam(case.escape, "1"), sgrHasParam(got.?, "1"));
        } else {
            try std.testing.expect(got == null);
        }
    }
}

test "a truecolor escape has nine distinct padded forms within two extra bytes" {
    const alloc = std.testing.allocator;
    var seen: [10][]u8 = undefined;
    var count: usize = 0;
    defer for (seen[0..count]) |value| alloc.free(value);
    for (1..10) |repeat| {
        const padded = (try zeroPaddedEscape(alloc, "\x1b[38;2;240;240;240m", repeat)).?;
        seen[count] = padded;
        count += 1;
        try std.testing.expect(padded.len <= "\x1b[38;2;240;240;240m".len + 2);
        for (seen[0 .. count - 1]) |earlier| try std.testing.expect(!std.mem.eql(u8, earlier, padded));
    }
    try std.testing.expect(try zeroPaddedEscape(alloc, "\x1b[38;2;240;240;240m", 10) == null);
}

test "every foreground slot of a loaded theme stays restorable" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const docs = [_][]const u8{
        "{ \"type\": \"dark\", \"colors\": { \"editor.foreground\": \"#D0D0D0\" } }",
        "{ \"name\": \"probe-mono\", \"colors\": { \"hint\": \"#D0D0D0\", \"statusline\": \"#D0D0D0\", \"system_notice_text\": \"#D0D0D0\", " ++
            "\"dim\": \"#D0D0D0\", \"warning\": \"#D0D0D0\", \"green\": \"#D0D0D0\", \"red\": \"#D0D0D0\", \"permission_auto\": \"#D0D0D0\", " ++
            "\"user_card_marker\": \"#D0D0D0\", \"user_card_accent\": \"#D0D0D0\", \"inline_code\": \"#D0D0D0\", \"task_completed\": \"#D0D0D0\", " ++
            "\"tool_stdout\": \"#D0D0D0\", \"tool_stderr\": \"#D0D0D0\", \"link\": \"#D0D0D0\" } }",
    };
    for (docs) |doc| {
        for ([_]bool{ false, true }) |truecolor| {
            const theme = try parse(alloc, doc, .{ .truecolor = truecolor });
            for (0..style_slot_count) |index| {
                const slot = styleSlot(theme, index);
                if (sgrHasParam(slot, "48")) continue;
                try std.testing.expect(slot.len <= max_restorable_open_bytes);
            }
        }
    }
}

test "a loaded theme gives every slot it sets its own escape" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const theme = try parse(alloc,
        \\{ "type": "light", "name": "probe-light",
        \\  "colors": { "hint": "#141414", "system_notice_text": "#141414", "red": "#BE1744", "diff_removed": "#BE1744" },
        \\  "syntax": { "variable": "#141414", "operator": "#141414" } }
    , .{ .truecolor = true });
    try std.testing.expectEqualStrings("\x1b[38;2;20;20;20m", theme.hint_style);
    try std.testing.expectEqualStrings("\x1b[38;2;190;23;68m", theme.red_style);
    try std.testing.expectEqualStrings("\x1b[38;2;190;23;068m", theme.diff_removed_style);
    for (0..style_slot_count) |index| {
        const slot = styleSlot(theme, index);
        if (std.mem.eql(u8, slot, styleSlot(fx_light, index))) continue;
        for (0..index) |earlier| try std.testing.expect(!std.mem.eql(u8, styleSlot(theme, earlier), slot));
    }
    try std.testing.expectEqualStrings(fx_light.warning_style, theme.warning_style);
    try std.testing.expectEqualStrings(fx_light.green_style, theme.green_style);
}

test "a set slot that quantizes onto inherited slots takes one padded form" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const theme = try parse(alloc, "{ \"name\": \"probe-256\", \"colors\": { \"hint\": \"#D0D0D0\", \"dim\": \"#D0D0D0\" } }", .{ .truecolor = false });
    try std.testing.expectEqualStrings("\x1b[38;5;0252m", theme.hint_style);
    try std.testing.expectEqualStrings("\x1b[38;5;00252m", theme.dim_style);
    try std.testing.expectEqualStrings(fx_dark.warning_style, theme.warning_style);
    try std.testing.expectEqualStrings("\x1b[38;5;252m", theme.warning_style);
}

test "builtin themes pin the new slot bytes" {
    try std.testing.expectEqualStrings("\x1b[38;5;75m", fx_dark.link_style);
    try std.testing.expectEqualStrings("\x1b[38;5;25m", fx_light.link_style);
    for ([_][]const u8{ fx_dark.syntax.function_style, fx_dark.syntax.variable_style, fx_dark.syntax.operator_style }) |style| {
        try std.testing.expectEqualStrings(fx_dark.syntax.keyword_style, style);
    }
    for ([_][]const u8{ fx_light.syntax.function_style, fx_light.syntax.variable_style, fx_light.syntax.operator_style }) |style| {
        try std.testing.expectEqualStrings(fx_light.syntax.keyword_style, style);
    }
}

test "VS Code themes follow the same accent, constant, and call rules as native ones" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const theme = try parse(alloc,
        \\{ "type": "dark", "colors": { "editor.foreground": "#abcdef" },
        \\  "tokenColors": [
        \\    { "scope": "constant.numeric", "settings": { "foreground": "#112233" } },
        \\    { "scope": "entity.name.function", "settings": { "foreground": "#445566" } } ] }
    , .{ .truecolor = true });
    try std.testing.expectEqualStrings(try withoutPadding(alloc, theme.permission_auto_style), try withoutPadding(alloc, theme.accent_style));
    try std.testing.expectEqualStrings(try withoutPadding(alloc, theme.syntax.number_style), try withoutPadding(alloc, theme.syntax.constant_style));
    try std.testing.expectEqualStrings(try withoutPadding(alloc, theme.syntax.function_style), try withoutPadding(alloc, theme.syntax.code_function_style));
}
