const std = @import("std");
const unicode_data = @import("unicode_display_data.zig");

const PackedRange = packed struct(u32) {
    first: u18,
    span: u14,
};

fn packedRangeCount(comptime source: []const unicode_data.Range) comptime_int {
    const max_span: u21 = std.math.maxInt(u14);
    var count: usize = 0;
    for (source) |range| {
        count += @as(usize, @intCast((range.last - range.first) / (max_span + 1))) + 1;
    }
    return count;
}

fn packRanges(comptime source: []const unicode_data.Range) [packedRangeCount(source)]PackedRange {
    const max_span: u21 = std.math.maxInt(u14);
    var encoded: [packedRangeCount(source)]PackedRange = undefined;
    var index: usize = 0;
    for (source) |range| {
        var first = range.first;
        while (first <= range.last) {
            const span: u14 = @intCast(@min(range.last - first, max_span));
            encoded[index] = .{ .first = @intCast(first), .span = span };
            index += 1;
            first += @as(u21, span) + 1;
        }
    }
    return encoded;
}

const wide_ranges = packRanges(&unicode_data.wide_ranges);
const emoji_presentation_ranges = packRanges(&unicode_data.emoji_presentation_ranges);
const emoji_modifier_ranges = packRanges(&unicode_data.emoji_modifier_ranges);
const variation_bases = packRanges(&unicode_data.variation_bases);

const RgiNode = packed struct(u32) {
    edge_start: u13,
    edge_len: u8,
    terminal: bool,
    padding: u10 = 0,
};

const RgiEdge = extern struct {
    cp_id: u8,
    child: u8,
};

const rgi_build = blk: {
    @setEvalBranchQuota(4_000_000);
    const orig_nodes = unicode_data.rgi_trie_nodes;
    const orig_edges = unicode_data.rgi_trie_edges;

    var codepoints: [256]u21 = undefined;
    var codepoint_count: usize = 0;
    var orig_edge_cp_ids: [orig_edges.len]u8 = undefined;
    for (orig_edges, 0..) |edge, edge_index| {
        if (edge.child <= edge_index) {
            @compileError("RGI trie is no longer topologically ordered");
        }
        var found: ?u8 = null;
        for (codepoints[0..codepoint_count], 0..) |cp, idx| {
            if (cp == edge.codepoint) {
                found = @intCast(idx);
                break;
            }
        }
        if (found == null) {
            if (codepoint_count >= 256) @compileError("RGI trie edge alphabet no longer fits in u8");
            found = @intCast(codepoint_count);
            codepoints[codepoint_count] = edge.codepoint;
            codepoint_count += 1;
        }
        orig_edge_cp_ids[edge_index] = found.?;
    }

    const hash_cap = 1024;
    var hash_slots: [hash_cap]?u16 = @splat(null);
    var node_map: [orig_nodes.len]u8 = undefined;
    var min_nodes: [512]RgiNode = undefined;
    var min_edges: [orig_edges.len]RgiEdge = undefined;
    var min_node_count: usize = 0;
    var min_edge_count: usize = 0;

    var orig_idx: usize = orig_nodes.len;
    while (orig_idx > 0) {
        orig_idx -= 1;
        const onode = orig_nodes[orig_idx];
        var h: u32 = if (onode.terminal) 0x9e3779b1 else 0x85ebca6b;
        h = (h ^ onode.edge_len) *% 16777619;
        var k: usize = 0;
        while (k < onode.edge_len) : (k += 1) {
            const eidx = onode.edge_start + k;
            const cp_id = orig_edge_cp_ids[eidx];
            const child_id = node_map[orig_edges[eidx].child];
            h = (h ^ (@as(u32, cp_id) << 8 | child_id)) *% 16777619;
        }

        var slot = h & (hash_cap - 1);
        var matched: ?u8 = null;
        while (hash_slots[slot]) |cand_idx| {
            const cand = min_nodes[cand_idx];
            if (cand.terminal == onode.terminal and cand.edge_len == onode.edge_len) {
                var same = true;
                var j: usize = 0;
                while (j < onode.edge_len) : (j += 1) {
                    const eidx = onode.edge_start + j;
                    const ce = min_edges[cand.edge_start + j];
                    if (ce.cp_id != orig_edge_cp_ids[eidx] or ce.child != node_map[orig_edges[eidx].child]) {
                        same = false;
                        break;
                    }
                }
                if (same) {
                    matched = @intCast(cand_idx);
                    break;
                }
            }
            slot = (slot + 1) & (hash_cap - 1);
        }

        if (matched) |existing| {
            node_map[orig_idx] = existing;
        } else {
            if (min_node_count >= 256) @compileError("Minimized RGI DAFSA no longer fits in u8 node IDs");
            const new_id: u8 = @intCast(min_node_count);
            const edge_start = min_edge_count;
            var j: usize = 0;
            while (j < onode.edge_len) : (j += 1) {
                const eidx = onode.edge_start + j;
                min_edges[min_edge_count] = .{
                    .cp_id = orig_edge_cp_ids[eidx],
                    .child = node_map[orig_edges[eidx].child],
                };
                min_edge_count += 1;
            }
            min_nodes[min_node_count] = .{
                .edge_start = @intCast(edge_start),
                .edge_len = @intCast(onode.edge_len),
                .terminal = onode.terminal,
            };
            hash_slots[slot] = @intCast(min_node_count);
            min_node_count += 1;
            node_map[orig_idx] = new_id;
        }
    }

    const final_nodes = min_nodes[0..min_node_count].*;
    const final_edges = min_edges[0..min_edge_count].*;
    const final_codepoints = codepoints[0..codepoint_count].*;
    break :blk .{
        .root = node_map[0],
        .nodes = final_nodes,
        .edges = final_edges,
        .codepoints = final_codepoints,
    };
};

const RgiData = @TypeOf(rgi_build);
const rgi_data: RgiData = rgi_build;

pub const DecodedRune = struct {
    len: usize,
    codepoint: u21,
};

pub const DisplayUnit = struct {
    byte_len: usize,
    cell_width: usize,
};

pub noinline fn visibleWidth(text: []const u8) usize {
    var width: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        const unit = displayUnitAt(text, i);
        width +|= unit.cell_width;
        i += unit.byte_len;
    }
    return width;
}

pub noinline fn visibleWidthIgnoringAnsi(text: []const u8) usize {
    var width: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] == 0x1b) {
            i = ansiSequenceEnd(text, i);
            continue;
        }
        const unit = displayUnitAt(text, i);
        width +|= unit.cell_width;
        i += unit.byte_len;
    }
    return width;
}

pub noinline fn widestFitting(variants: []const []const u8, max_width: usize) []const u8 {
    std.debug.assert(variants.len > 0);
    for (variants) |variant| {
        if (visibleWidth(variant) <= max_width) return variant;
    }
    return variants[variants.len - 1];
}

pub noinline fn prefixByWidth(text: []const u8, max_width: usize) []const u8 {
    if (max_width == 0) return "";

    var width: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        const unit = displayUnitAt(text, i);
        if (unit.cell_width > max_width - width) break;
        width += unit.cell_width;
        i += unit.byte_len;
    }
    return text[0..i];
}

pub noinline fn prefixByWidthIgnoringAnsi(text: []const u8, max_width: usize) []const u8 {
    if (max_width == 0) return "";

    var width: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] == 0x1b) {
            i = ansiSequenceEnd(text, i);
            continue;
        }
        const unit = displayUnitAt(text, i);
        if (unit.cell_width > max_width - width) break;
        width += unit.cell_width;
        i += unit.byte_len;
    }
    return text[0..i];
}

pub noinline fn suffixByWidth(text: []const u8, max_width: usize) []const u8 {
    if (max_width == 0) return text[text.len..];

    var remaining = visibleWidth(text);
    if (remaining <= max_width) return text;

    var i: usize = 0;
    while (i < text.len and remaining > max_width) {
        const unit = displayUnitAt(text, i);
        remaining -= unit.cell_width;
        i += unit.byte_len;
    }
    return text[i..];
}

pub noinline fn suffixByWidthIgnoringAnsi(text: []const u8, max_width: usize) []const u8 {
    if (max_width == 0) return text[text.len..];

    const total = visibleWidthIgnoringAnsi(text);
    if (total <= max_width) return text;

    var remaining = total;
    var i: usize = 0;
    while (i < text.len and remaining > max_width) {
        if (text[i] == 0x1b) {
            i = ansiSequenceEnd(text, i);
            continue;
        }
        const unit = displayUnitAt(text, i);
        remaining -= unit.cell_width;
        i += unit.byte_len;
    }
    return text[i..];
}

pub noinline fn displayUnitAt(text: []const u8, index: usize) DisplayUnit {
    if (index >= text.len) return .{ .byte_len = 0, .cell_width = 0 };

    const first_byte = text[index];
    const may_start_keycap = (first_byte == '#' or first_byte == '*' or
        (first_byte >= '0' and first_byte <= '9')) and
        hasRgiKeycapSuffix(text, index + 1);
    if (first_byte < 0x80 and !may_start_keycap) {
        const cell_width: usize = if (first_byte == 0 or first_byte < 32 or first_byte == 0x7f) 0 else 1;
        return .{ .byte_len = 1, .cell_width = cell_width };
    }

    const rgi_len = matchRgiSequence(text, index);
    if (rgi_len != 0) return .{ .byte_len = rgi_len, .cell_width = 2 };

    const first = decodeNextRune(text, index);
    const next_index = index + first.len;
    if (next_index < text.len and isInRanges(first.codepoint, &variation_bases)) {
        const selector = decodeNextRune(text, next_index);
        if (selector.codepoint == 0xfe0e) {
            const cell_width: usize = if (isInRanges(first.codepoint, &wide_ranges)) 2 else 1;
            return .{ .byte_len = first.len + selector.len, .cell_width = cell_width };
        }
        if (selector.codepoint == 0xfe0f) {
            return .{ .byte_len = first.len + selector.len, .cell_width = 2 };
        }
    }

    return .{ .byte_len = first.len, .cell_width = runeWidth(first.codepoint) };
}

fn hasRgiKeycapSuffix(text: []const u8, suffix_start: usize) bool {
    const variation_selector_16 = "\xef\xb8\x8f";
    const combining_keycap = "\xe2\x83\xa3";
    var index = suffix_start;
    if (std.mem.startsWith(u8, text[index..], variation_selector_16)) {
        index += variation_selector_16.len;
    }
    return std.mem.startsWith(u8, text[index..], combining_keycap);
}

noinline fn runeWidth(codepoint: u21) usize {
    if (codepoint == 0) return 0;
    if (codepoint < 32 or (codepoint >= 0x7f and codepoint < 0xa0)) return 0;
    if (isZeroWidthContinuation(codepoint)) return 0;
    if (isInRanges(codepoint, &wide_ranges) or
        isInRanges(codepoint, &emoji_presentation_ranges)) return 2;
    return 1;
}

pub fn shouldWrapAt(col: u16, w: u16, cols: u16) bool {
    return @as(u32, col) + @as(u32, w) - 1 > @as(u32, cols);
}

pub fn nextTabStopColumn(col: u16, cols: u16) u16 {
    std.debug.assert(col > 0);
    std.debug.assert(cols > 0);
    if (col >= cols) return cols;

    const zero_based: u32 = @as(u32, col) - 1;
    const next_stop = ((zero_based / 8) + 1) * 8 + 1;
    return @intCast(@min(next_stop, @as(u32, cols)));
}

pub fn decodeUtf8Sequence(sequence: []const u8) error{InvalidUtf8}!u21 {
    if (sequence.len == 0) return error.InvalidUtf8;
    const len = std.unicode.utf8ByteSequenceLength(sequence[0]) catch return error.InvalidUtf8;
    if (len != sequence.len) return error.InvalidUtf8;
    return switch (len) {
        1 => sequence[0],
        2 => std.unicode.utf8Decode2(sequence[0..2].*) catch error.InvalidUtf8,
        3 => std.unicode.utf8Decode3(sequence[0..3].*) catch error.InvalidUtf8,
        4 => std.unicode.utf8Decode4(sequence[0..4].*) catch error.InvalidUtf8,
        else => unreachable,
    };
}

pub noinline fn decodeNextRune(text: []const u8, index: usize) DecodedRune {
    if (index >= text.len) return .{ .len = 0, .codepoint = 0 };
    const first = text[index];
    if (first < 0x80) return .{ .len = 1, .codepoint = first };

    const len = std.unicode.utf8ByteSequenceLength(first) catch return .{ .len = 1, .codepoint = 0xfffd };
    if (index + len > text.len) return .{ .len = 1, .codepoint = 0xfffd };

    const codepoint = decodeUtf8Sequence(text[index .. index + len]) catch return .{ .len = 1, .codepoint = 0xfffd };
    return .{ .len = len, .codepoint = codepoint };
}

pub noinline fn ansiSequenceEnd(text: []const u8, index: usize) usize {
    if (index >= text.len or text[index] != 0x1b) return index;
    if (index + 1 >= text.len) return text.len;

    const kind = text[index + 1];
    if (isEscapeIntermediate(kind)) {
        var i = index + 2;
        while (i < text.len and isEscapeIntermediate(text[i])) : (i += 1) {}
        if (i < text.len and isEscapeFinal(text[i])) return i + 1;
        return i;
    }
    if (kind == '[') {
        var i = index + 2;
        while (i < text.len) : (i += 1) {
            const b = text[i];
            if (b >= '@' and b <= '~') return i + 1;
        }
        return text.len;
    }

    if (kind == ']') {
        var i = index + 2;
        while (i < text.len) : (i += 1) {
            if (text[i] == 0x07) return i + 1;
            if (text[i] == 0x1b and i + 1 < text.len and text[i + 1] == '\\') return i + 2;
        }
        return text.len;
    }

    return if (kind < 0x80) @min(index + 2, text.len) else index + 1;
}

pub fn isEscapeIntermediate(byte: u8) bool {
    return byte >= 0x20 and byte <= 0x2f;
}

pub fn isEscapeFinal(byte: u8) bool {
    return byte >= 0x30 and byte <= 0x7e;
}

pub noinline fn previousRuneStart(text: []const u8, end: usize) usize {
    if (end == 0) return 0;
    var i = end - 1;
    while (i > 0 and (text[i] & 0b1100_0000) == 0b1000_0000) : (i -= 1) {}
    return i;
}

pub noinline fn statusPrefixEnd(label: []const u8) usize {
    if (label.len == 0) return 0;
    const first = displayUnitAt(label, 0);
    if (first.byte_len == 0 or first.byte_len >= label.len) return 0;
    return if (label[first.byte_len] == ' ') first.byte_len + 1 else 0;
}

pub noinline fn wrapCutIgnoringAnsi(text: []const u8, max_width: usize) []const u8 {
    const prefix = prefixByWidthIgnoringAnsi(text, max_width);
    if (prefix.len == text.len) return prefix;
    if (text[prefix.len] == ' ') return withoutBreakSpacesAtEnd(prefix);

    var last_space: ?usize = null;
    var index: usize = 0;
    while (index < prefix.len) {
        if (prefix[index] == 0x1b) {
            index = ansiSequenceEnd(prefix, index);
            continue;
        }
        const unit = displayUnitAt(prefix, index);
        if (prefix[index] == ' ' or prefix[index] == '\t') last_space = index;
        index += unit.byte_len;
    }
    if (last_space) |space_index| {
        if (space_index > 0) return withoutBreakSpacesAtEnd(text[0..space_index]);
    }
    return prefix;
}

fn withoutBreakSpacesAtEnd(line: []const u8) []const u8 {
    const kept = std.mem.trimEnd(u8, line, " \t");
    return if (visibleWidthIgnoringAnsi(kept) > 0) kept else line;
}

pub noinline fn trimBreakWhitespace(text: []const u8) []const u8 {
    var index: usize = 0;
    while (index < text.len and (text[index] == ' ' or text[index] == '\t')) : (index += 1) {}
    return text[index..];
}

fn isCombining(codepoint: u21) bool {
    return (codepoint >= 0x0300 and codepoint <= 0x036f) or
        (codepoint >= 0x1ab0 and codepoint <= 0x1aff) or
        (codepoint >= 0x1dc0 and codepoint <= 0x1dff) or
        (codepoint >= 0x20d0 and codepoint <= 0x20ff) or
        (codepoint >= 0xfe20 and codepoint <= 0xfe2f) or
        (codepoint >= 0xfe00 and codepoint <= 0xfe0f);
}

fn isZeroWidthContinuation(codepoint: u21) bool {
    return isCombining(codepoint) or
        isInRanges(codepoint, &emoji_modifier_ranges) or
        codepoint == 0x200c or
        codepoint == 0x200d or
        (codepoint >= 0x200b and codepoint <= 0x200f) or
        (codepoint >= 0x202a and codepoint <= 0x202e) or
        (codepoint >= 0x2060 and codepoint <= 0x206f) or
        codepoint == 0xfeff or
        (codepoint >= 0xe0001 and codepoint <= 0xe007f) or
        (codepoint >= 0xe0100 and codepoint <= 0xe01ef);
}

pub fn joinsPrevious(text: []const u8, index: usize) bool {
    if (index == 0 or index >= text.len) return false;
    const next = decodeNextRune(text, index).codepoint;
    if (isZeroWidthContinuation(next)) return true;
    if (next == 0x3099 or next == 0x309a) return true;
    if ((next >= 0x1160 and next <= 0x11ff) or (next >= 0xd7b0 and next <= 0xd7ff)) return true;
    var start = index - 1;
    while (start > 0 and index - start < 4 and text[start] & 0xc0 == 0x80) start -= 1;
    const previous = decodeNextRune(text, start).codepoint;
    if (previous == 0x200d) return true;
    return isRegionalIndicator(previous) and isRegionalIndicator(next);
}

pub fn isRegionalIndicator(codepoint: u21) bool {
    return codepoint >= 0x1f1e6 and codepoint <= 0x1f1ff;
}

fn isInRanges(codepoint: u21, ranges: []const PackedRange) bool {
    var low: usize = 0;
    var high = ranges.len;
    while (low < high) {
        const middle = low + (high - low) / 2;
        const range = ranges[middle];
        if (codepoint < range.first) {
            high = middle;
        } else if (codepoint > @as(u21, range.first) + range.span) {
            low = middle + 1;
        } else {
            return true;
        }
    }
    return false;
}

fn matchRgiSequence(text: []const u8, index: usize) usize {
    var node_index: u8 = rgi_data.root;
    var cursor = index;
    var longest: usize = 0;
    var depth: usize = 0;

    while (cursor < text.len and depth < unicode_data.max_rgi_sequence_codepoints) : (depth += 1) {
        const rune = decodeNextRune(text, cursor);
        node_index = findTrieChild(node_index, rune.codepoint) orelse break;
        cursor += rune.len;
        const node = rgi_data.nodes[node_index];
        if (node.terminal) longest = cursor - index;
    }

    return longest;
}

fn findTrieChild(node_index: u8, codepoint: u21) ?u8 {
    const node = rgi_data.nodes[node_index];
    const edge_start: usize = node.edge_start;
    var low = edge_start;
    var high = edge_start + node.edge_len;
    while (low < high) {
        const middle = low + (high - low) / 2;
        const edge = rgi_data.edges[middle];
        const edge_codepoint = rgi_data.codepoints[edge.cp_id];
        if (codepoint < edge_codepoint) {
            high = middle;
        } else if (codepoint > edge_codepoint) {
            low = middle + 1;
        } else {
            return edge.child;
        }
    }
    return null;
}

fn isWordPieceWhitespace(byte: u8) bool {
    return byte == ' ' or byte == '\t' or byte == '\n' or byte == '\r';
}

pub fn nextWordPieceEnd(bytes: []const u8, start: usize, skip_ansi_escapes: bool) usize {
    if (start >= bytes.len) return bytes.len;
    var i = start;
    var saw_visible = false;

    while (i < bytes.len) {
        const byte = bytes[i];
        if (skip_ansi_escapes and byte == 0x1b) {
            const end = ansiSequenceEnd(bytes, i);
            i = if (end > i) end else i + 1;
            continue;
        }
        if (isWordPieceWhitespace(byte)) break;
        if (byte < 0x80) {
            const unit = displayUnitAt(bytes, i);
            if (unit.cell_width == 2) {
                if (!saw_visible) i += unit.byte_len;
                break;
            }
            saw_visible = true;
            i += unit.byte_len;
            continue;
        }
        const seq_len = std.unicode.utf8ByteSequenceLength(byte) catch {
            saw_visible = true;
            i += 1;
            continue;
        };
        if (i + seq_len > bytes.len) return bytes.len;
        const unit = displayUnitAt(bytes, i);
        if (unit.cell_width == 2) {
            if (!saw_visible) i += unit.byte_len;
            break;
        }
        saw_visible = true;
        i += @max(unit.byte_len, 1);
    }

    while (i < bytes.len and isWordPieceWhitespace(bytes[i])) : (i += 1) {}
    return i;
}
