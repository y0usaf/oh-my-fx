const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const entity_spans = @import("../shared/entity_spans.zig");
const Allocator = std.mem.Allocator;

pub const large_paste_char_threshold: usize = 1000;

pub const PastedBlock = struct {
    id: usize,
    text: []u8,
    line_count: usize,
    span: entity_spans.Span = .{ .raw_start = 0, .raw_end = 0 },
};

pub fn deinitBlocks(alloc: Allocator, blocks: *std.ArrayList(PastedBlock)) void {
    for (blocks.items) |block| alloc.free(block.text);
    blocks.deinit(alloc);
}

pub fn clearBlocks(alloc: Allocator, blocks: *std.ArrayList(PastedBlock)) void {
    for (blocks.items) |block| alloc.free(block.text);
    blocks.clearRetainingCapacity();
}

pub fn countLines(bytes: []const u8) usize {
    if (bytes.len == 0) return 0;
    var lines: usize = 1;
    for (bytes) |b| {
        if (b == '\n') lines += 1;
    }
    if (bytes[bytes.len - 1] == '\n' and lines > 1) lines -= 1;
    return lines;
}

pub fn countCodepoints(bytes: []const u8) usize {
    var count: usize = 0;
    var i: usize = 0;
    while (i < bytes.len) {
        const width = std.unicode.utf8ByteSequenceLength(bytes[i]) catch 1;
        i += @min(width, bytes.len - i);
        count += 1;
    }
    return count;
}

pub fn shouldUsePlaceholder(bytes: []const u8) bool {
    return countCodepoints(bytes) > large_paste_char_threshold;
}

pub fn formatPlaceholder(buf: []u8, id: usize, line_count: usize) ![]const u8 {
    const noun = if (line_count == 1) "line" else "lines";
    return fmt_rt.bufPrint(buf, "[Pasted text #{d}, {d} {s}]", .{ id, line_count, noun });
}

pub const ExpandResult = struct {
    text: []const u8,
    owned: bool,
};

pub fn expand(alloc: Allocator, text: []const u8, blocks: []const PastedBlock) !ExpandResult {
    if (blocks.len == 0) {
        return .{ .text = text, .owned = false };
    }

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);

    var i: usize = 0;
    var expanded_any = false;
    while (i < text.len) {
        if (registeredBlockStartingAt(text, blocks, i)) |block| {
            try out.appendSlice(alloc, block.text);
            i = block.span.raw_end;
            expanded_any = true;
            continue;
        }
        try out.append(alloc, text[i]);
        i += 1;
    }

    if (!expanded_any) {
        out.deinit(alloc);
        return .{ .text = text, .owned = false };
    }
    return .{ .text = try out.toOwnedSlice(alloc), .owned = true };
}

pub fn expandRange(
    alloc: Allocator,
    text: []const u8,
    blocks: []const PastedBlock,
    range_start: usize,
    range_end: usize,
) !ExpandResult {
    if (range_start > range_end or range_end > text.len) return error.InvalidPasteRange;
    if (blocks.len == 0) {
        return .{ .text = text[range_start..range_end], .owned = false };
    }

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var expanded_any = false;
    var i = range_start;
    while (i < range_end) {
        if (registeredBlockStartingAt(text, blocks, i)) |block| {
            if (block.span.raw_end <= range_end) {
                try out.appendSlice(alloc, block.text);
                i = block.span.raw_end;
                expanded_any = true;
                continue;
            }
        }
        try out.append(alloc, text[i]);
        i += 1;
    }

    if (!expanded_any) {
        out.deinit(alloc);
        return .{ .text = text[range_start..range_end], .owned = false };
    }
    return .{ .text = try out.toOwnedSlice(alloc), .owned = true };
}

pub fn expandedRangeLen(
    text: []const u8,
    blocks: []const PastedBlock,
    range_start: usize,
    range_end: usize,
) ?usize {
    if (range_start > range_end or range_end > text.len) return null;
    if (blocks.len == 0) return range_end - range_start;

    var expanded_len: usize = 0;
    var i = range_start;
    while (i < range_end) {
        if (registeredBlockStartingAt(text, blocks, i)) |block| {
            if (block.span.raw_end <= range_end) {
                expanded_len = std.math.add(
                    usize,
                    expanded_len,
                    block.text.len,
                ) catch return null;
                i = block.span.raw_end;
                continue;
            }
        }
        expanded_len = std.math.add(usize, expanded_len, 1) catch return null;
        i += 1;
    }
    return expanded_len;
}

pub fn expandedLen(text: []const u8, blocks: []const PastedBlock) ?usize {
    var expanded_len = text.len;
    for (blocks) |block| {
        if (!isRegisteredBlock(text, block)) continue;
        const placeholder_len = block.span.raw_end - block.span.raw_start;
        if (block.text.len >= placeholder_len) {
            expanded_len = std.math.add(
                usize,
                expanded_len,
                block.text.len - placeholder_len,
            ) catch return null;
        } else {
            expanded_len = std.math.sub(
                usize,
                expanded_len,
                placeholder_len - block.text.len,
            ) catch return null;
        }
    }
    return expanded_len;
}

fn registeredBlockStartingAt(text: []const u8, blocks: []const PastedBlock, raw_start: usize) ?PastedBlock {
    for (blocks) |block| {
        if (block.span.raw_start < raw_start) continue;
        if (block.span.raw_start > raw_start) return null;
        if (!isRegisteredBlock(text, block)) return null;
        return block;
    }
    return null;
}

fn isRegisteredBlock(text: []const u8, block: PastedBlock) bool {
    if (!block.span.isValid(text.len)) return false;
    var placeholder_buf: [64]u8 = undefined;
    const canonical = formatPlaceholder(
        &placeholder_buf,
        block.id,
        block.line_count,
    ) catch return false;
    return std.mem.eql(
        u8,
        text[block.span.raw_start..block.span.raw_end],
        canonical,
    );
}

pub fn registeredPlaceholderSpanStartingAt(
    text: []const u8,
    raw_start: usize,
    blocks: []const PastedBlock,
) ?PlaceholderSpan {
    const block = registeredBlockStartingAt(text, blocks, raw_start) orelse return null;
    return .{
        .start = block.span.raw_start,
        .end = block.span.raw_end,
        .id = block.id,
    };
}

pub const PlaceholderSpan = struct { start: usize, end: usize, id: usize };

pub fn projectOffsetThroughExpansion(
    raw_input: []const u8,
    pasted_blocks: []const PastedBlock,
    raw_offset: usize,
) ?usize {
    if (raw_offset > raw_input.len) return null;
    var input_offset: usize = 0;
    var output_offset: usize = 0;
    while (input_offset < raw_offset) {
        if (registeredBlockStartingAt(raw_input, pasted_blocks, input_offset)) |block| {
            if (raw_offset < block.span.raw_end) return null;
            output_offset = std.math.add(
                usize,
                output_offset,
                block.text.len,
            ) catch return null;
            input_offset = block.span.raw_end;
            continue;
        }
        input_offset += 1;
        output_offset = std.math.add(usize, output_offset, 1) catch return null;
    }
    return output_offset;
}
