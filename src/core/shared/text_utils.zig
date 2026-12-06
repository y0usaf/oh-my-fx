const std = @import("std");
const debug_trace = @import("debug_trace.zig");
const display_width = @import("display_width.zig");
const ascii_case = @import("ascii_case.zig");
const testing_allocator = @import("testing_allocator.zig");

pub const containsIgnoreCase = ascii_case.containsIgnoreCase;
pub const hasMajorVersionAtLeast = ascii_case.hasMajorVersionAtLeast;
pub const hasWordIgnoreCase = ascii_case.hasWordIgnoreCase;

pub noinline fn writeJsonString(writer: *std.Io.Writer, value: []const u8) std.Io.Writer.Error!void {
    return std.json.Stringify.encodeJsonString(value, .{}, writer);
}

pub noinline fn writeJsonOptionalString(writer: *std.Io.Writer, value: ?[]const u8) std.Io.Writer.Error!void {
    if (value) |s| return writeJsonString(writer, s);
    return writer.writeAll("null");
}

fn isStringLiteralPtr(comptime T: type) bool {
    const info = @typeInfo(T);
    if (info != .pointer or info.pointer.size != .one) return false;
    const child = @typeInfo(info.pointer.child);
    return child == .array and child.array.child == u8;
}

pub fn writeJsonCompact(value: anytype, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    const T = @TypeOf(value);
    if (comptime T == []const u8 or T == []u8 or T == [:0]const u8 or T == [:0]u8 or isStringLiteralPtr(T)) {
        return writeJsonString(writer, value);
    }
    if (comptime T == ?[]const u8 or T == ?[]u8 or T == ?[:0]const u8 or T == ?[:0]u8) {
        return writeJsonOptionalString(writer, value);
    }
    return std.json.Stringify.value(value, .{}, writer);
}

pub inline fn repeat(comptime text: []const u8, comptime count: usize) *const [text.len * count:0]u8 {
    return comptime blk: {
        const units: [count][text.len]u8 = @splat(text[0..text.len].*);
        var bytes: [text.len * count:0]u8 = @splat(0);
        @memcpy(bytes[0 .. text.len * count], @as(*const [text.len * count]u8, @ptrCast(&units)));
        const final = bytes;
        break :blk &final;
    };
}

pub fn isModelSafeText(text: []const u8) bool {
    if (std.mem.findScalar(u8, text, 0) != null) return false;
    return std.unicode.utf8ValidateSlice(text);
}

pub fn utf8BackwardBoundary(text: []const u8, index: usize) usize {
    var len = @min(index, text.len);
    while (len > 0 and len < text.len and (text[len] & 0b1100_0000) == 0b1000_0000) {
        len -= 1;
    }
    return len;
}

pub fn utf8ForwardBoundary(text: []const u8, index: usize) usize {
    var len = @min(index, text.len);
    while (len < text.len and (text[len] & 0b1100_0000) == 0b1000_0000) {
        len += 1;
    }
    return len;
}

pub const HeadRounding = enum { down, up };

pub fn writeHeadTailBounded(
    writer: *std.Io.Writer,
    text: []const u8,
    max_content_bytes: usize,
    marker: []const u8,
    head_rounding: HeadRounding,
) !void {
    if (text.len <= max_content_bytes) return writer.writeAll(text);
    if (max_content_bytes <= marker.len) {
        return writer.writeAll(marker[0..max_content_bytes]);
    }
    const retained_bytes = max_content_bytes - marker.len;
    const head_bytes = switch (head_rounding) {
        .down => retained_bytes / 2,
        .up => (retained_bytes + 1) / 2,
    };
    const tail_bytes = retained_bytes - head_bytes;
    const head_end = utf8BackwardBoundary(text, head_bytes);
    const tail_start = utf8ForwardBoundary(text, text.len - tail_bytes);
    try writer.writeAll(text[0..head_end]);
    try writer.writeAll(marker);
    try writer.writeAll(text[tail_start..]);
}

pub fn utf8PrefixByBytes(text: []const u8, max_bytes: usize) []const u8 {
    return text[0..utf8BackwardBoundary(text, max_bytes)];
}

pub fn normalizeLineEndingsInPlace(bytes: []u8) []u8 {
    var read: usize = 0;
    var write: usize = 0;
    while (read < bytes.len) {
        if (bytes[read] == '\r') {
            bytes[write] = '\n';
            write += 1;
            read += 1;
            if (read < bytes.len and bytes[read] == '\n') read += 1;
            continue;
        }
        bytes[write] = bytes[read];
        write += 1;
        read += 1;
    }
    return bytes[0..write];
}

pub const EncodedText = struct {
    bytes: []u8,
    truncated: bool,

    pub fn deinit(self: *EncodedText, alloc: std.mem.Allocator) void {
        alloc.free(self.bytes);
    }
};

pub const IncrementalTerminalSafeEncoder = struct {
    pending: [4]u8 = undefined,
    pending_len: usize = 0,

    pub fn append(
        self: *IncrementalTerminalSafeEncoder,
        writer: *std.Io.Writer,
        raw: []const u8,
    ) !void {
        var index: usize = 0;
        while (self.pending_len > 0) {
            if (try self.writePendingToken(writer)) continue;
            if (index == raw.len) return;
            self.pending[self.pending_len] = raw[index];
            self.pending_len += 1;
            index += 1;
        }

        while (index < raw.len) {
            const sequence_len = std.unicode.utf8ByteSequenceLength(raw[index]) catch 1;
            if (raw.len - index < sequence_len) {
                const remaining = raw[index..];
                @memcpy(self.pending[0..remaining.len], remaining);
                self.pending_len = remaining.len;
                return;
            }
            try writeTerminalSafeToken(writer, raw, index);
            var token_buf: [12]u8 = undefined;
            index += terminalSafeToken(raw, index, &token_buf).source_len;
        }
    }

    pub fn finish(self: *IncrementalTerminalSafeEncoder, writer: *std.Io.Writer) !void {
        while (self.pending_len > 0) {
            try self.emitPendingToken(writer);
        }
    }

    fn writePendingToken(self: *IncrementalTerminalSafeEncoder, writer: *std.Io.Writer) !bool {
        const sequence_len = std.unicode.utf8ByteSequenceLength(self.pending[0]) catch 1;
        if (self.pending_len < sequence_len) return false;

        try self.emitPendingToken(writer);
        return true;
    }

    fn emitPendingToken(self: *IncrementalTerminalSafeEncoder, writer: *std.Io.Writer) !void {
        var token_buf: [12]u8 = undefined;
        const token = terminalSafeToken(self.pending[0..self.pending_len], 0, &token_buf);
        try writer.writeAll(token.bytes);
        const remaining = self.pending_len - token.source_len;
        if (remaining > 0) {
            @memmove(
                self.pending[0..remaining],
                self.pending[token.source_len..self.pending_len],
            );
        }
        self.pending_len = remaining;
    }
};

pub const IncrementalUtf8Validator = struct {
    pending: [4]u8 = undefined,
    pending_len: usize = 0,

    pub fn append(self: *IncrementalUtf8Validator, bytes: []const u8) error{InvalidUtf8}!void {
        var index: usize = 0;
        if (self.pending_len > 0) {
            const sequence_len = std.unicode.utf8ByteSequenceLength(self.pending[0]) catch return error.InvalidUtf8;
            const copied = @min(sequence_len - self.pending_len, bytes.len);
            @memcpy(self.pending[self.pending_len .. self.pending_len + copied], bytes[0..copied]);
            self.pending_len += copied;
            index += copied;
            if (self.pending_len < sequence_len) return;
            _ = display_width.decodeUtf8Sequence(self.pending[0..sequence_len]) catch return error.InvalidUtf8;
            self.pending_len = 0;
        }

        while (index < bytes.len) {
            const sequence_len = std.unicode.utf8ByteSequenceLength(bytes[index]) catch return error.InvalidUtf8;
            if (bytes.len - index < sequence_len) {
                const remaining = bytes[index..];
                @memcpy(self.pending[0..remaining.len], remaining);
                self.pending_len = remaining.len;
                return;
            }
            _ = display_width.decodeUtf8Sequence(bytes[index .. index + sequence_len]) catch return error.InvalidUtf8;
            index += sequence_len;
        }
    }

    pub fn finish(self: *IncrementalUtf8Validator) error{InvalidUtf8}!void {
        if (self.pending_len != 0) return error.InvalidUtf8;
    }
};

pub const EncodedPathTail = struct {
    bytes: []u8,
    basename_start: usize,
    source_truncated: bool,

    pub fn deinit(self: *EncodedPathTail, alloc: std.mem.Allocator) void {
        alloc.free(self.bytes);
    }
};

pub fn encodeTerminalSafePathTail(
    alloc: std.mem.Allocator,
    raw: []const u8,
    max_encoded_bytes: usize,
) error{ OutOfMemory, PathBasenameTooLong }!EncodedPathTail {
    const basename = std.Io.Dir.path.basename(raw);
    if (basename.len == 0) return error.PathBasenameTooLong;
    const basename_source_start = raw.len - basename.len;

    var encoded: std.ArrayList(u8) = .empty;
    defer encoded.deinit(alloc);
    var boundaries: std.ArrayList(usize) = .empty;
    defer boundaries.deinit(alloc);
    try boundaries.append(alloc, 0);

    var encoded_basename_start: ?usize = null;
    var source_index: usize = 0;
    while (source_index < raw.len) {
        if (source_index == basename_source_start) {
            encoded_basename_start = encoded.items.len;
        }
        var token_buf: [12]u8 = undefined;
        const token = terminalSafeToken(raw, source_index, &token_buf);
        try encoded.appendSlice(alloc, token.bytes);
        source_index += token.source_len;
        try boundaries.append(alloc, encoded.items.len);
    }
    const basename_start = encoded_basename_start orelse
        return error.PathBasenameTooLong;
    const basename_bytes = encoded.items.len - basename_start;
    if (basename_bytes > max_encoded_bytes) return error.PathBasenameTooLong;

    if (encoded.items.len <= max_encoded_bytes) {
        return .{
            .bytes = try encoded.toOwnedSlice(alloc),
            .basename_start = basename_start,
            .source_truncated = false,
        };
    }

    const marker = "…";
    if (marker.len + basename_bytes > max_encoded_bytes) {
        return error.PathBasenameTooLong;
    }
    const suffix_budget = max_encoded_bytes - marker.len;
    var suffix_start: ?usize = null;
    for (boundaries.items) |boundary| {
        if (encoded.items.len - boundary <= suffix_budget) {
            suffix_start = boundary;
            break;
        }
    }
    const start = suffix_start orelse return error.PathBasenameTooLong;
    if (start > basename_start) return error.PathBasenameTooLong;

    const output = try alloc.alloc(
        u8,
        marker.len + encoded.items.len - start,
    );
    @memcpy(output[0..marker.len], marker);
    @memcpy(output[marker.len..], encoded.items[start..]);
    return .{
        .bytes = output,
        .basename_start = marker.len + basename_start - start,
        .source_truncated = true,
    };
}

pub fn suffixTerminalSafeByWidth(
    encoded: []const u8,
    max_width: usize,
) []const u8 {
    var width = display_width.visibleWidth(encoded);
    if (width <= max_width) return encoded;

    var start: usize = 0;
    while (start < encoded.len and width > max_width) {
        const token_len = terminalSafeEncodedTokenLen(encoded[start..]);
        const token = encoded[start .. start + token_len];
        width -|= display_width.visibleWidth(token);
        start += token_len;
    }
    return encoded[start..];
}

pub fn prefixTerminalSafeByWidth(
    encoded: []const u8,
    max_width: usize,
) []const u8 {
    var width: usize = 0;
    var end: usize = 0;
    while (end < encoded.len) {
        const token_len = terminalSafeEncodedTokenLen(encoded[end..]);
        const token_end = @min(encoded.len, end + token_len);
        const token = encoded[end..token_end];
        const token_width = display_width.visibleWidth(token);
        if (width + token_width > max_width) break;
        width += token_width;
        end = token_end;
    }
    return encoded[0..end];
}

fn terminalSafeEncodedTokenLen(encoded: []const u8) usize {
    if (encoded.len >= 4 and
        encoded[0] == '\\' and
        encoded[1] == 'x' and
        std.ascii.isHex(encoded[2]) and
        std.ascii.isHex(encoded[3]))
    {
        return 4;
    }
    if (encoded.len >= 5 and
        encoded[0] == '\\' and
        encoded[1] == 'u' and
        encoded[2] == '{')
    {
        var index: usize = 3;
        var saw_hex = false;
        while (index < encoded.len and index < 12) : (index += 1) {
            if (encoded[index] == '}') {
                if (saw_hex) return index + 1;
                break;
            }
            if (!std.ascii.isHex(encoded[index])) break;
            saw_hex = true;
        }
    }
    return @min(
        encoded.len,
        std.unicode.utf8ByteSequenceLength(encoded[0]) catch 1,
    );
}

pub fn encodeTerminalSafe(
    alloc: std.mem.Allocator,
    raw: []const u8,
    max_encoded_bytes: usize,
) error{OutOfMemory}!EncodedText {
    const marker = "...";
    const marker_len = @min(marker.len, max_encoded_bytes);
    const content_limit = max_encoded_bytes - marker_len;
    var bytes: std.ArrayList(u8) = .empty;
    errdefer bytes.deinit(alloc);

    var marker_boundary: usize = 0;
    var truncated = false;
    var index: usize = 0;
    while (index < raw.len) {
        var token_buf: [12]u8 = undefined;
        const token = terminalSafeToken(raw, index, &token_buf);
        const next_len = std.math.add(usize, bytes.items.len, token.bytes.len) catch {
            truncated = true;
            break;
        };
        if (next_len > max_encoded_bytes) {
            truncated = true;
            break;
        }
        try bytes.appendSlice(alloc, token.bytes);
        index += token.source_len;
        if (next_len <= content_limit) marker_boundary = next_len;
    }
    if (truncated) {
        bytes.items.len = marker_boundary;
        try bytes.appendSlice(alloc, marker[0..marker_len]);
    }
    return .{
        .bytes = try bytes.toOwnedSlice(alloc),
        .truncated = truncated,
    };
}

pub fn encodeTerminalSafeInline(
    alloc: std.mem.Allocator,
    raw: []const u8,
    max_encoded_bytes: usize,
) error{OutOfMemory}!EncodedText {
    var flattened: std.ArrayList(u8) = .empty;
    defer flattened.deinit(alloc);
    var pending_space = false;
    for (raw) |byte| {
        if (std.ascii.isWhitespace(byte)) {
            pending_space = flattened.items.len > 0;
            continue;
        }
        if (pending_space) {
            try flattened.append(alloc, ' ');
            pending_space = false;
        }
        try flattened.append(alloc, byte);
    }
    return encodeTerminalSafe(alloc, flattened.items, max_encoded_bytes);
}

pub fn terminalSafe(raw: []const u8) TerminalSafe {
    return .{ .raw = raw };
}

const TerminalSafe = struct {
    raw: []const u8,

    pub fn format(self: TerminalSafe, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        var index: usize = 0;
        while (index < self.raw.len) {
            var token_buf: [12]u8 = undefined;
            const token = terminalSafeToken(self.raw, index, &token_buf);
            try writer.writeAll(token.bytes);
            index += token.source_len;
        }
    }
};

pub fn writeTerminalSafePrefix(out: []u8, raw: []const u8) []const u8 {
    var written: usize = 0;
    var index: usize = 0;
    while (index < raw.len) {
        var token_buf: [12]u8 = undefined;
        const token = terminalSafeToken(raw, index, &token_buf);
        if (token.bytes.len > out.len - written) break;
        @memcpy(out[written..][0..token.bytes.len], token.bytes);
        written += token.bytes.len;
        index += token.source_len;
    }
    return out[0..written];
}

test "a terminal-safe prefix keeps whole escapes and characters and stops at the first that does not fit" {
    var roomy: [32]u8 = undefined;
    try std.testing.expectEqualStrings("ab\\x1b\\x1bc", writeTerminalSafePrefix(&roomy, "ab\x1b\x1bc"));
    var short: [9]u8 = undefined;
    try std.testing.expectEqualStrings("ab\\x1b", writeTerminalSafePrefix(&short, "ab\x1b\x1bc"));
    var exact: [3]u8 = undefined;
    try std.testing.expectEqualStrings("a\xc3\xa9", writeTerminalSafePrefix(&exact, "a\xc3\xa9"));
    var tight: [2]u8 = undefined;
    try std.testing.expectEqualStrings("a", writeTerminalSafePrefix(&tight, "a\xc3\xa9"));
    var none: [0]u8 = undefined;
    try std.testing.expectEqualStrings("", writeTerminalSafePrefix(&none, "a"));
}

test "terminalSafe writes what encodeTerminalSafe returns" {
    const alloc = std.testing.allocator;
    for ([_][]const u8{ "plain --model", "dark\x1b]0;owned\x07\x1b[2J", "tab\there\r\n", "caf\xc3\xa9 \xff\xfe", "\x7f\xc2\x9b" }) |raw| {
        var encoded = try encodeTerminalSafe(alloc, raw, std.math.maxInt(usize));
        defer encoded.deinit(alloc);
        const formatted = try alloc.print("{f}", .{terminalSafe(raw)});
        defer alloc.free(formatted);
        try std.testing.expectEqualStrings(encoded.bytes, formatted);
        try std.testing.expect(isTerminalSafe(formatted));
    }
}

pub fn appendTerminalSafeLine(
    alloc: std.mem.Allocator,
    out: *std.ArrayList(u8),
    raw: []const u8,
) error{OutOfMemory}!void {
    const line = if (raw.len > 0 and raw[raw.len - 1] == '\r') raw[0 .. raw.len - 1] else raw;
    var index: usize = 0;
    while (index < line.len) {
        if (line[index] == '\t') {
            try out.append(alloc, '\t');
            index += 1;
            continue;
        }
        var token_buf: [12]u8 = undefined;
        const token = terminalSafeToken(line, index, &token_buf);
        try out.appendSlice(alloc, token.bytes);
        index += token.source_len;
    }
}

pub fn dupeValidUtf8(alloc: std.mem.Allocator, raw: []const u8) error{OutOfMemory}![]u8 {
    if (std.unicode.utf8ValidateSlice(raw)) return alloc.dupe(u8, raw);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var index: usize = 0;
    while (index < raw.len) {
        const sequence_len = validUtf8SequenceLength(raw, index) orelse {
            var buf: [12]u8 = undefined;
            try out.appendSlice(alloc, writeByteEscape(&buf, raw[index]));
            index += 1;
            continue;
        };
        try out.appendSlice(alloc, raw[index .. index + sequence_len]);
        index += sequence_len;
    }
    return out.toOwnedSlice(alloc);
}

fn validUtf8SequenceLength(raw: []const u8, index: usize) ?usize {
    if (raw[index] < 0x80) return 1;
    const sequence_len = std.unicode.utf8ByteSequenceLength(raw[index]) catch return null;
    if (index + sequence_len > raw.len) return null;
    _ = display_width.decodeUtf8Sequence(raw[index .. index + sequence_len]) catch return null;
    return sequence_len;
}

pub const max_incomplete_utf8_tail = 3;

pub fn incompleteUtf8Tail(bytes: []const u8) usize {
    var back: usize = 1;
    while (back <= @min(max_incomplete_utf8_tail, bytes.len)) : (back += 1) {
        const byte = bytes[bytes.len - back];
        if (byte & 0b1100_0000 == 0b1000_0000) continue;
        const needed = std.unicode.utf8ByteSequenceLength(byte) catch return 0;
        return if (needed > back) back else 0;
    }
    return 0;
}

pub fn isTerminalSafe(raw: []const u8) bool {
    var index: usize = 0;
    while (index < raw.len) {
        var token_buf: [12]u8 = undefined;
        const token = terminalSafeToken(raw, index, &token_buf);
        if (token.source_len != token.bytes.len) return false;
        if (!std.mem.eql(u8, raw[index .. index + token.source_len], token.bytes)) return false;
        index += token.source_len;
    }
    return true;
}

pub fn isTerminalSafeText(raw: []const u8) bool {
    var index: usize = 0;
    while (index < raw.len) {
        if (raw[index] == '\n' or raw[index] == '\t') {
            index += 1;
            continue;
        }
        var token_buf: [12]u8 = undefined;
        const token = escapedToken(raw, index, &token_buf, .controls);
        if (token.source_len != token.bytes.len) return false;
        if (!std.mem.eql(u8, raw[index .. index + token.source_len], token.bytes)) return false;
        index += token.source_len;
    }
    return true;
}

pub fn appendTerminalSafeText(
    alloc: std.mem.Allocator,
    out: *std.ArrayList(u8),
    raw: []const u8,
) error{OutOfMemory}!void {
    out.print(alloc, "{f}", .{terminalSafeText(raw)}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
    };
}

pub fn dupeTerminalSafeText(alloc: std.mem.Allocator, raw: []const u8) error{OutOfMemory}![]u8 {
    return alloc.print("{f}", .{terminalSafeText(raw)});
}

pub fn terminalSafeText(raw: []const u8) TerminalSafeText {
    return .{ .raw = raw, .one_line = false };
}

pub fn terminalSafeTextLine(raw: []const u8) TerminalSafeText {
    return .{ .raw = raw, .one_line = true };
}

const TerminalSafeText = struct {
    raw: []const u8,
    one_line: bool,

    pub fn format(self: TerminalSafeText, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        const raw = self.raw;
        var index: usize = 0;
        while (index < raw.len) {
            const byte = raw[index];
            if (!self.one_line and (byte == '\n' or byte == '\t')) {
                try writer.writeByte(byte);
                index += 1;
                continue;
            }
            if (!self.one_line and byte == '\r' and index + 1 < raw.len and raw[index + 1] == '\n') {
                index += 1;
                continue;
            }
            var token_buf: [12]u8 = undefined;
            const token = escapedToken(raw, index, &token_buf, .controls);
            try writer.writeAll(token.bytes);
            index += token.source_len;
        }
    }
};

test "a terminal-safe copy shows controls as escapes and keeps emoji joiners" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { raw: []const u8, text: []const u8, line: []const u8 }{
        .{ .raw = "", .text = "", .line = "" },
        .{ .raw = "a\x1b[31mb\x07", .text = "a\\x1b[31mb\\x07", .line = "a\\x1b[31mb\\x07" },
        .{ .raw = "c1 \xc2\x9b2J", .text = "c1 \\u{009b}2J", .line = "c1 \\u{009b}2J" },
        .{ .raw = "one\r\ntwo\tthree", .text = "one\ntwo\tthree", .line = "one\\x0d\\x0atwo\\x09three" },
        .{ .raw = "bad \xff end", .text = "bad \\xff end", .line = "bad \\xff end" },
        .{ .raw = "team \u{1f469}\u{200d}\u{1f4bb}", .text = "team \u{1f469}\u{200d}\u{1f4bb}", .line = "team \u{1f469}\u{200d}\u{1f4bb}" },
    };
    for (cases) |case| {
        const text = try dupeTerminalSafeText(alloc, case.raw);
        defer alloc.free(text);
        try std.testing.expectEqualStrings(case.text, text);
        const line = try alloc.print("{f}", .{terminalSafeTextLine(case.raw)});
        defer alloc.free(line);
        try std.testing.expectEqualStrings(case.line, line);
    }
}

test "terminal-safe text keeps its lines and tabs and shows every other control as an escape" {
    const alloc = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    try appendTerminalSafeText(alloc, &out, "one\ttab\r\ntwo \x1b]2;pwned\x07 \xc2\x9b2J caf\xc3\xa9 \xff");
    try std.testing.expectEqualStrings("one\ttab\ntwo \\x1b]2;pwned\\x07 \\u{009b}2J caf\xc3\xa9 \\xff", out.items);
    try std.testing.expect(isTerminalSafeText(out.items));

    try std.testing.expect(isTerminalSafeText("one\ttwo\nthree caf\xc3\xa9"));

    const joined = "team \u{1f469}\u{200d}\u{1f4bb} \u{200c}\u{200f}";
    try std.testing.expect(isTerminalSafeText(joined));
    out.clearRetainingCapacity();
    try appendTerminalSafeText(alloc, &out, joined);
    try std.testing.expectEqualStrings(joined, out.items);
    for ([_][]const u8{ "a\x1bb", "a\xc2\x9bb", "a\r\nb", "a\x7fb", "a\xffb" }) |raw| {
        try std.testing.expect(!isTerminalSafeText(raw));
    }
}

pub fn isLinkTarget(url: []const u8) bool {
    if (url.len == 0) return false;
    for (url) |c| if (c <= ' ' or c >= 0x7f) return false;
    return true;
}

test "a link target is printable ASCII with no space" {
    try std.testing.expect(isLinkTarget("https://mcp.example.com/authorize?state=a%20b&x=1#y"));
    for ([_][]const u8{ "", "https://h/a b", "https://h/a\x1b\\\x1b]8;;evil", "https://h/a\x07", "https://h/\xc3\xa9", "https://h/\x7f" }) |odd| {
        try std.testing.expect(!isLinkTarget(odd));
    }
}

pub fn terminalSafeVisibleWidth(raw: []const u8) usize {
    var width: usize = 0;
    var index: usize = 0;
    while (index < raw.len) {
        var token_buf: [12]u8 = undefined;
        const token = terminalSafeToken(raw, index, &token_buf);
        width += display_width.visibleWidth(token.bytes);
        index += token.source_len;
    }
    return width;
}

pub fn clippedLabel(buf: []u8, text: []const u8, max_len: usize) []const u8 {
    if (buf.len == 0 or max_len == 0) return "";
    if (display_width.visibleWidth(text) <= max_len) return text;

    const keep_limit = if (max_len > 3) max_len - 3 else 0;
    const prefix = display_width.prefixByWidth(text, keep_limit);
    const keep = @min(prefix.len, buf.len);
    if (keep == 0) return display_width.prefixByWidth(text, max_len);

    @memcpy(buf[0..keep], prefix[0..keep]);
    if (keep + 3 <= buf.len) {
        @memcpy(buf[keep .. keep + 3], "...");
        return buf[0 .. keep + 3];
    }
    return buf[0..keep];
}

pub fn sanitizeModelText(arena: std.mem.Allocator, text: []const u8) ![]const u8 {
    if (isModelSafeText(text)) return text;
    return arena.print("binary or non-utf8 tool output omitted ({d} bytes)", .{text.len});
}

pub fn maskLiteral(text: []u8, secret: []const u8) void {
    if (secret.len == 0) return;
    var rest = text;
    while (std.mem.find(u8, rest, secret)) |at| {
        @memset(rest[at..][0..secret.len], '*');
        rest = rest[at + secret.len ..];
    }
}

test "maskLiteral masks every occurrence in place" {
    var text = "key abc, abcabc, and abc".*;
    maskLiteral(&text, "abc");
    try std.testing.expectEqualStrings("key ***, ******, and ***", &text);
    var unchanged = "abc".*;
    maskLiteral(&unchanged, "");
    try std.testing.expectEqualStrings("abc", &unchanged);
    var shorter = "ab".*;
    maskLiteral(&shorter, "abc");
    try std.testing.expectEqualStrings("ab", &shorter);
}

pub fn maskSecrets(arena: std.mem.Allocator, text: []const u8) std.mem.Allocator.Error![]const u8 {
    return maskSecretsWith(arena, text, null);
}

fn maskSecretsWith(arena: std.mem.Allocator, text: []const u8, values: ?*SecretValues) std.mem.Allocator.Error![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    defer out.deinit();
    const modified = writeMaskedSecrets(&out.writer, arena, text, values) catch |err| switch (err) {
        error.OutOfMemory, error.WriteFailed => return error.OutOfMemory,
    };
    if (!modified) return text;
    return out.toOwnedSlice();
}

fn writeMaskedSecrets(
    writer: *std.Io.Writer,
    arena: std.mem.Allocator,
    text: []const u8,
    values: ?*SecretValues,
) (std.mem.Allocator.Error || std.Io.Writer.Error)!bool {
    var spans: SecretSpans = .{ .text = text };
    var written: usize = 0;
    var modified = false;
    while (spans.next()) |span| {
        modified = true;
        if (values) |collected| try collected.put(arena, text[span.prefix_end..][0..span.value_len]);
        try writer.writeAll(text[written..span.prefix_end]);
        try writer.writeAll(redaction_marker);
        debug_trace.logf("core", "secret redacted kind={s} bytes={d}", .{ span.kind, span.value_len });
        written = span.prefix_end + span.value_len;
    }
    if (!modified) return false;
    try writer.writeAll(text[written..]);
    return true;
}

const redaction_marker = "[redacted]";

pub fn maskSecretsInto(out: []u8, text: []const u8) []const u8 {
    return maskSecretsIntoScan(out, text).masked;
}

const IntoScan = struct { masked: []const u8, searched_to: usize };

fn maskSecretsIntoScan(out: []u8, text: []const u8) IntoScan {
    var spans: SecretSpans = .{ .text = text };
    var used: usize = 0;
    var written: usize = 0;
    while (out.len > used) {
        const limit = written + (out.len - used);
        const span = spans.nextBefore(limit) orelse {
            _ = copyPrefixInto(out, &used, text[written..]);
            break;
        };
        if (!copyPrefixInto(out, &used, text[written..span.prefix_end])) break;
        if (out.len - used < redaction_marker.len) break;
        @memcpy(out[used..][0..redaction_marker.len], redaction_marker);
        used += redaction_marker.len;
        written = span.prefix_end + span.value_len;
    }
    return .{ .masked = out[0..used], .searched_to = spans.at };
}

fn copyPrefixInto(out: []u8, used: *usize, bytes: []const u8) bool {
    const n = @min(bytes.len, out.len - used.*);
    @memcpy(out[used.*..][0..n], bytes[0..n]);
    used.* += n;
    return n == bytes.len;
}

fn expectNoSecretBody(written: []const u8, body: []const u8) !void {
    var start: usize = 0;
    while (start + 6 <= body.len) : (start += 1) {
        if (std.mem.find(u8, written, body[start..][0..6]) != null) return error.SecretLeaked;
    }
}

const FakeSecret = struct { token: []const u8, body: []const u8 };
const fake_secrets = [_]FakeSecret{
    .{ .token = "sk-ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789", .body = "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789" },
    .{ .token = "ghp_ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789", .body = "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789" },
    .{ .token = "AKIA0123456789ABCDEF", .body = "0123456789ABCDEF" },
    .{ .token = "Bearer ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789", .body = "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789" },
};

test "maskSecretsInto matches maskSecrets for every secret kind when the buffer is large enough" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const inputs = [_][]const u8{
        "run AI_GATEWAY_API_KEY=abcdefghijklmnop now",
        "key sk-abcdefghijklmnopqrstuvwxyz123456 end",
        "token ghp_" ++ repeat("A", 36) ++ " end",
        "token gho_" ++ repeat("a", 36) ++ " end",
        "pat github_pat_abcdefghijklmnopqrstuvwxyz1234 end",
        "bot xoxb-1234567890abcdefghij end",
        "aws AKIA0123456789ABCDEF done",
        "curl -H \"Authorization: Bearer " ++ repeat("t", 40) ++ "\" end",
        "clone https://fxuser:fakepass123@example.com/repo.git now",
        "API_KEY=abcdefghijklmnop and TOKEN=zyxwvutsrqponmlk",
        "plain words with no secret at all",
    };
    var buf: [1024]u8 = undefined;
    var masked_count: usize = 0;
    for (inputs) |input| {
        const want = try maskSecrets(arena_state.allocator(), input);
        const got = maskSecretsInto(&buf, input);
        try std.testing.expectEqualStrings(want, got);
        if (!std.mem.eql(u8, want, input)) masked_count += 1;
    }
    try std.testing.expectEqual(inputs.len - 1, masked_count);
}

test "maskSecretsInto writes no secret byte for a secret at any offset near the buffer end" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var input: [640]u8 = undefined;
    var buf: [512]u8 = undefined;
    for (fake_secrets) |secret| {
        for (470..531) |offset| {
            @memset(&input, 'a');
            input[offset - 1] = ' ';
            @memcpy(input[offset..][0..secret.token.len], secret.token);
            input[offset + secret.token.len] = ' ';
            const got = maskSecretsInto(&buf, &input);
            const want = try maskSecrets(arena_state.allocator(), &input);
            try std.testing.expect(std.mem.find(u8, want, redaction_marker) != null);
            try std.testing.expect(std.mem.startsWith(u8, want, got));
            try expectNoSecretBody(got, secret.body);
        }
    }
}

test "maskSecretsInto stops its secret search at the buffer end, even on a huge text" {
    var text: [64 * 1024 + 4096]u8 = undefined;
    for (&text, 0..) |*byte, index| byte.* = if (index % 6 == 5) ' ' else 'w';
    const secret = "sk-ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789";
    @memcpy(text[60_000..][0..secret.len], secret);
    var buf: [512]u8 = undefined;
    const scan = maskSecretsIntoScan(&buf, &text);
    try std.testing.expectEqualSlices(u8, text[0..512], scan.masked);
    try std.testing.expectEqual(buf.len, scan.searched_to);
}

test "maskSecretsInto writes the marker whole or not at all at the buffer end" {
    const token = "sk-ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789";
    const input = "xxxxx " ++ token;
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("xxxxx [redacted]", maskSecretsInto(buf[0..16], input));
    try std.testing.expectEqualStrings("xxxxx ", maskSecretsInto(buf[0..15], input));
    try std.testing.expectEqualStrings("xxxxx ", maskSecretsInto(buf[0..6], input));
    try std.testing.expectEqualStrings("xxxxx", maskSecretsInto(buf[0..5], input));
    try std.testing.expectEqualStrings("xxxx", maskSecretsInto(buf[0..4], input));
    try std.testing.expectEqualStrings("", maskSecretsInto(buf[0..0], input));
    try std.testing.expectEqualStrings("[redacted]", maskSecretsInto(buf[0..10], token));
    try std.testing.expectEqualStrings("", maskSecretsInto(buf[0..9], token));
}

test "maskSecretsInto output is a prefix of maskSecrets with no secret body at every buffer size" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var input: [128]u8 = undefined;
    var buf: [128]u8 = undefined;
    for (fake_secrets) |secret| {
        for (0..42) |lead| {
            @memset(&input, 'a');
            input[lead] = ' ';
            const token_end = lead + 1 + secret.token.len;
            @memcpy(input[lead + 1 ..][0..secret.token.len], secret.token);
            const tail = " tail words";
            @memcpy(input[token_end..][0..tail.len], tail);
            const text = input[0 .. token_end + tail.len];
            const want = try maskSecrets(arena_state.allocator(), text);
            for (0..text.len + 1) |size| {
                const got = maskSecretsInto(buf[0..size], text);
                try std.testing.expect(got.len <= size);
                try std.testing.expect(std.mem.startsWith(u8, want, got));
                try expectNoSecretBody(got, secret.body);
                if (std.mem.find(u8, got, "[") != null) {
                    try std.testing.expect(std.mem.find(u8, got, redaction_marker) != null);
                }
            }
        }
    }
}

fn inSecretRun(c: u8) bool {
    return secret_run_bytes[c];
}

const secret_run_bytes: [256]bool = blk: {
    var table: [256]bool = undefined;
    for (&table, 0..) |*entry, byte| {
        const c: u8 = @intCast(byte);
        entry.* = c < 0x80 and !std.ascii.isWhitespace(c) and switch (c) {
            '"', '\'', '`', '\\', ',', ';', '(', ')', '[', ']', '{', '}', '<', '>', '|' => false,
            else => true,
        };
    }
    break :blk table;
};

const SecretSpans = struct {
    text: []const u8,
    at: usize = 0,

    fn next(self: *SecretSpans) ?SecretSpan {
        return self.nextBefore(self.text.len);
    }

    fn nextBefore(self: *SecretSpans, limit: usize) ?SecretSpan {
        const end = @min(limit, self.text.len);
        while (self.at < end) {
            if (findSecretSpan(self.text, self.at)) |span| {
                self.at = span.prefix_end + span.value_len;
                return span;
            }
            self.at += 1;
        }
        return null;
    }
};

const bearer_prefix = "Bearer ";

pub const SecretValues = struct {
    pub const max_values = 1024;

    values: std.ArrayList([]const u8) = .empty,
    seen: std.array_hash_map.String(void) = .empty,
    overflow: bool = false,

    fn put(self: *SecretValues, arena: std.mem.Allocator, value: []const u8) !void {
        try self.keep(arena, value);
        if (value.len > bearer_prefix.len and std.mem.startsWith(u8, value, bearer_prefix)) {
            try self.keep(arena, value[bearer_prefix.len..]);
        }
    }

    fn keep(self: *SecretValues, arena: std.mem.Allocator, value: []const u8) !void {
        if (std.mem.eql(u8, value, "[redacted]") or std.mem.eql(u8, value, "Bearer")) return;
        if (self.overflow or self.seen.contains(value)) return;
        if (self.values.items.len == max_values) {
            self.overflow = true;
            return;
        }
        try self.seen.put(arena, value, {});
        try self.values.append(arena, value);
    }

    pub fn collect(self: *SecretValues, arena: std.mem.Allocator, text: []const u8) !void {
        var spans: SecretSpans = .{ .text = text };
        while (spans.next()) |span| try self.put(arena, text[span.prefix_end..][0..span.value_len]);
    }
};

const min_secret_piece_bytes = 4;

pub const min_secret_cell_piece_bytes = 3;

pub const max_piece_compare_bytes = 4 * 1024 * 1024;

pub fn maskSecretPieces(arena: std.mem.Allocator, row: []const u8, values: []const []const u8, budget: *usize) ![]const u8 {
    if (values.len == 0) return row;
    var marks: ?[]bool = null;
    var segments: RowSegments = .{ .row = row };
    while (segments.next()) |segment| {
        try markSegmentPieces(arena, row, segment.start, segment.end, values, &marks, budget);
    }

    const masked = marks orelse return row;
    var out: std.ArrayList(u8) = .empty;
    var index: usize = 0;
    while (index < row.len) {
        const is_masked = masked[index];
        var end = index + 1;
        while (end < row.len and masked[end] == is_masked) end += 1;
        if (is_masked) {
            try out.appendSlice(arena, "[redacted]");
        } else {
            try out.appendSlice(arena, row[index..end]);
        }
        index = end;
    }
    return out.items;
}

fn isSegmentBreak(byte: u8) bool {
    return byte >= 0x80 or byte == '|';
}

pub const column_gap_spaces = 2;

const ByteRange = struct {
    start: usize,
    end: usize,
};

const RowSegments = struct {
    row: []const u8,
    at: usize = 0,

    fn next(self: *RowSegments) ?ByteRange {
        if (self.at > self.row.len) return null;
        const start = self.at;
        var index = start;
        while (index < self.row.len) {
            if (isSegmentBreak(self.row[index])) {
                self.at = index + 1;
                return .{ .start = start, .end = index };
            }
            if (self.row[index] != ' ') {
                index += 1;
                continue;
            }
            var spaces_end = index + 1;
            while (spaces_end < self.row.len and self.row[spaces_end] == ' ') spaces_end += 1;
            if (spaces_end - index >= column_gap_spaces) {
                self.at = spaces_end;
                return .{ .start = start, .end = index };
            }
            index = spaces_end;
        }
        self.at = self.row.len + 1;
        return .{ .start = start, .end = self.row.len };
    }
};

const SegmentRunEdges = struct {
    first: ByteRange,
    last: ByteRange,
};

fn secretRunEdges(row: []const u8, start: usize, end: usize) ?SegmentRunEdges {
    var edges: ?SegmentRunEdges = null;
    var index = start;
    while (index < end) {
        if (!inSecretRun(row[index])) {
            index += 1;
            continue;
        }
        const run_start = index;
        while (index < end and inSecretRun(row[index])) index += 1;
        const run: ByteRange = .{ .start = run_start, .end = index };
        if (edges) |*found| {
            found.last = run;
        } else {
            edges = .{ .first = run, .last = run };
        }
    }
    return edges;
}

fn publicPrefixLen(value: []const u8) usize {
    var longest: usize = 0;
    for (token_prefixes ++ [_][]const u8{bearer_prefix}) |prefix| {
        if (prefix.len > longest and std.mem.startsWith(u8, value, prefix)) longest = prefix.len;
    }
    return longest;
}

fn commonPrefixLen(a: []const u8, b: []const u8) usize {
    const limit = @min(a.len, b.len);
    var index: usize = 0;
    while (index < limit and a[index] == b[index]) index += 1;
    return index;
}

fn chargeComparison(budget: *usize, a: []const u8, b: []const u8) !void {
    const cost = commonPrefixLen(a, b) + 1;
    if (cost > budget.*) {
        budget.* = 0;
        return error.SecretPieceBudgetSpent;
    }
    budget.* -= cost;
}

fn containsPastPrefix(value: []const u8, piece: []const u8, public_len: usize, budget: *usize) !bool {
    var at: usize = (public_len + 1) -| piece.len;
    while (at + piece.len <= value.len) : (at += 1) {
        try chargeComparison(budget, piece, value[at..]);
        if (std.mem.startsWith(u8, value[at..], piece)) return true;
    }
    return false;
}

fn lastRunPieceStart(run: []const u8, value: []const u8, budget: *usize) !?usize {
    const shortest = @max(min_secret_piece_bytes, publicPrefixLen(value) + 1);
    var offset: usize = run.len -| value.len;
    while (run.len - offset >= shortest) : (offset += 1) {
        const piece = run[offset..];
        try chargeComparison(budget, piece, value);
        if (std.mem.startsWith(u8, value, piece)) return offset;
    }
    return null;
}

fn firstRunPieceLen(run: []const u8, value: []const u8, budget: *usize) !?usize {
    var len = @min(run.len, value.len);
    while (len >= min_secret_piece_bytes) : (len -= 1) {
        const piece = run[0..len];
        const tail = value[value.len - len ..];
        try chargeComparison(budget, piece, tail);
        if (std.mem.eql(u8, piece, tail)) return len;
    }
    return null;
}

fn markSegmentPieces(
    arena: std.mem.Allocator,
    row: []const u8,
    start: usize,
    end: usize,
    values: []const []const u8,
    marks: *?[]bool,
    budget: *usize,
) !void {
    const edges = secretRunEdges(row, start, end) orelse return;
    const first = edges.first;
    const last = edges.last;
    const only_run = first.start == last.start;
    const first_len = first.end - first.start;
    for (values) |value| {
        const only_run_in_value = only_run and
            first_len >= min_secret_cell_piece_bytes and
            (try containsPastPrefix(value, row[first.start..first.end], publicPrefixLen(value), budget));
        if (only_run_in_value) {
            try markRange(arena, row.len, marks, first.start, first.end);
            continue;
        }
        if (try lastRunPieceStart(row[last.start..last.end], value, budget)) |offset| {
            try markRange(arena, row.len, marks, last.start + offset, last.end);
        }
        if (try firstRunPieceLen(row[first.start..first.end], value, budget)) |len| {
            try markRange(arena, row.len, marks, first.start, first.start + len);
        }
    }
}

fn markRange(arena: std.mem.Allocator, row_len: usize, marks: *?[]bool, from: usize, to: usize) !void {
    if (marks.* == null) {
        const fresh = try arena.alloc(bool, row_len);
        @memset(fresh, false);
        marks.* = fresh;
    }
    @memset(marks.*.?[from..to], true);
}

pub fn secretSafePrefixLen(value: []const u8, limit: usize) usize {
    if (value.len <= limit) return value.len;
    var end = withoutSplitSecretRun(value, utf8PrefixByBytes(value, limit).len);
    var word_start = end;
    while (word_start > 0 and !std.ascii.isWhitespace(value[word_start - 1])) word_start -= 1;
    if (std.mem.findLast(u8, value[word_start..end], "://")) |relative| {
        const scheme_end = word_start + relative;
        if (std.mem.findAny(u8, value[scheme_end + 3 .. end], "/?#@") == null) {
            var scheme_start = scheme_end;
            while (scheme_start > word_start and std.ascii.isAlphabetic(value[scheme_start - 1])) scheme_start -= 1;
            end = withoutSplitSecretRun(value, scheme_start);
        }
    }
    return end;
}

const max_split_secret_run = 512;
const secret_prefix_window = 64;
const token_prefixes = inline_key_prefixes ++ github_token_prefixes ++ aws_key_prefixes;

fn withoutSplitSecretRun(value: []const u8, end: usize) usize {
    if (end == 0 or end >= value.len or !inSecretRun(value[end]) or !inSecretRun(value[end - 1])) return end;
    var start = end;
    while (start > 0 and inSecretRun(value[start - 1])) : (start -= 1) {
        if (end - start == max_split_secret_run) break;
    }
    if (start == 0 or !inSecretRun(value[start - 1])) return start;
    const window_start = end - secret_prefix_window;
    var cut = end;
    for (token_prefixes) |prefix| {
        if (std.mem.findLast(u8, value[window_start..end], prefix)) |relative| cut = @min(cut, window_start + relative);
    }
    return cut;
}

const max_secret_lookback = 16 * 1024;

pub fn secretSafeSuffixStart(value: []const u8, start: usize) usize {
    var at = start;
    while (true) {
        const next = suffixStartStep(value, at);
        if (next <= at) return at;
        at = next;
    }
}

fn suffixStartStep(value: []const u8, start: usize) usize {
    if (start == 0 or start >= value.len) return start;
    const window = start -| max_secret_lookback;
    var at = if (std.mem.findScalarLast(u8, value[window..start], '\n')) |line_break| window + line_break + 1 else window;
    while (at < start) {
        if (at > 0 and isAssignmentKeyChar(value[at - 1]) and !std.mem.startsWith(u8, value[at..], "https://")) {
            at += 1;
            continue;
        }
        const span = findSecretSpan(value, at) orelse {
            at += 1;
            continue;
        };
        const span_end = span.prefix_end + span.value_len;
        if (span_end > start) return @min(span_end, value.len);
        at = @max(span_end, at + 1);
    }
    var begin = start;
    if (!std.ascii.isWhitespace(value[start - 1])) {
        if (inSecretRun(value[start - 1]) and inSecretRun(value[start])) {
            while (begin < value.len and inSecretRun(value[begin])) begin += 1;
        }
        var i = begin;
        while (i < value.len and !std.ascii.isWhitespace(value[i]) and value[i] != '/' and value[i] != '?' and value[i] != '#') : (i += 1) {
            if (value[i] == '@') {
                begin = i + 1;
                break;
            }
        }
    }
    var token = begin;
    while (token < value.len and std.ascii.isWhitespace(value[token])) token += 1;
    const bearer = "Bearer ";
    if (token >= bearer.len and begin > token - bearer.len and std.mem.eql(u8, value[token - bearer.len .. token], bearer)) {
        begin = token;
        while (begin < value.len and inSecretRun(value[begin])) begin += 1;
    }
    return begin;
}

pub fn joinLinesInsideSecrets(arena: std.mem.Allocator, text: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var joined = false;
    var line_start: usize = 0;
    var first_join: ?usize = null;
    var copied: usize = 0;
    for (text, 0..) |byte, at| {
        if (byte != '\n') continue;
        const line_end = if (at > 0 and text[at - 1] == '\r') at - 1 else at;
        const next = indentEnd(text, at + 1);
        if (joined) {
            try out.appendSlice(arena, text[copied..line_end]);
            copied = line_end;
        }
        const line = if (joined) out.items[line_start..] else text[line_start..line_end];
        const chain_bytes = if (first_join) |start| out.items.len - start else 0;
        if (next < text.len and inSecretRun(text[next]) and chain_bytes <= max_cut_short_secret_len and
            secretEndsLine(line) and !startsOwnSecret(text, next))
        {
            if (!joined) {
                try out.appendSlice(arena, text[0..line_end]);
                joined = true;
            }
            if (first_join == null) first_join = out.items.len;
            copied = next;
            continue;
        }
        line_start = if (joined) out.items.len + (at + 1 - line_end) else at + 1;
        first_join = null;
    }
    if (!joined) return text;
    try out.appendSlice(arena, text[copied..]);
    return out.items;
}

const secret_line_end_window_bytes = 2 * max_cut_short_secret_len;

const secret_prefix_room_bytes = 64;

fn secretEndsLine(line: []const u8) bool {
    const window_start = line.len -| secret_line_end_window_bytes;
    const tail = line[window_start..];
    var spans: SecretSpans = .{ .text = tail };
    var last_end: ?usize = null;
    while (spans.next()) |span| last_end = span.prefix_end + span.value_len;
    if (last_end == tail.len) return true;
    if (window_start == 0) return false;
    var run_start = line.len;
    const lowest = line.len -| max_secret_lookback;
    var key_break_in_run = false;
    while (run_start > lowest and inSecretRun(line[run_start - 1])) {
        run_start -= 1;
        if (!isAssignmentKeyChar(line[run_start])) key_break_in_run = true;
    }
    if (run_start >= window_start + secret_prefix_room_bytes) return false;
    const walk_end = @min(line.len, if (key_break_in_run) window_start + secret_prefix_room_bytes else run_start + 1);
    var at = run_start -| secret_prefix_room_bytes;
    while (at < walk_end) : (at += 1) {
        if (at > run_start and isAssignmentKeyChar(line[at - 1])) continue;
        const span = findSecretSpan(line, at) orelse continue;
        if (span.prefix_end + span.value_len == line.len) return true;
    }
    return false;
}

test "joinLinesInsideSecrets rebuilds a secret that a line break splits" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const head = "sk-ant-api03-" ++ repeat("A", 40);
    try std.testing.expectEqualStrings(
        "Here is my key " ++ head ++ "BBBB thanks",
        try joinLinesInsideSecrets(arena, "Here is my key " ++ head ++ "\nBBBB thanks"),
    );
    try std.testing.expectEqualStrings(
        "Here is my key\n" ++ head ++ "BBBB thanks",
        try joinLinesInsideSecrets(arena, "Here is my key\n" ++ head ++ "\r\nBBBB thanks"),
    );
    try std.testing.expectEqualStrings(
        "  1) Paste it?\n     " ++ head ++ "BBBB done",
        try joinLinesInsideSecrets(arena, "  1) Paste it?\n     " ++ head ++ "\n     BBBB done"),
    );
    try std.testing.expectEqualStrings(
        head ++ "BBBBCCCC done",
        try joinLinesInsideSecrets(arena, head ++ "\nBBBB\nCCCC done"),
    );
    try std.testing.expectEqualStrings(
        "Use this header\nBearer HEADPART1234567890TAIL done",
        try joinLinesInsideSecrets(arena, "Use this header\nBearer HEADPART1234567890\nTAIL done"),
    );
    const kept = "one line\nnext line\nthe key is\nhere";
    try std.testing.expectEqual(kept.ptr, (try joinLinesInsideSecrets(arena, kept)).ptr);
}

test "joinLinesInsideSecrets stops joining past the longest secret it needs whole" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var text: std.ArrayList(u8) = .empty;
    try text.appendSlice(arena, "sk-ant-api03-" ++ repeat("A", 40));
    for (0..2000) |_| try text.appendSlice(arena, "\n" ++ repeat("A", 15));
    const joined = try joinLinesInsideSecrets(arena, text.items);
    const first_break = std.mem.findScalar(u8, joined, '\n').?;
    try std.testing.expect(first_break > max_cut_short_secret_len);
    try std.testing.expect(first_break < 2 * max_cut_short_secret_len);
}

pub fn maskSecretTailsAfterBreaks(arena: std.mem.Allocator, text: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var copied: usize = 0;
    var line_start: usize = 0;
    var value_end_break: ?usize = null;
    var line_ends: RealLineEnds = .{ .text = text, .json = try std.json.validate(arena, text) };
    var i: usize = 0;
    while (i < text.len) {
        const break_len = lineBreakLen(text, i);
        if (break_len == 0) {
            i += 1;
            continue;
        }
        const next = indentEnd(text, i + break_len);
        if (next >= text.len or !inSecretRun(text[next])) {
            i += break_len;
            line_start = i;
            continue;
        }
        const ends_secret = value_end_break == i or secretEndsLine(text[line_start..i]);
        if (try maskSecretsFrom(arena, &out, &copied, &line_ends, next)) {
            value_end_break = if (lineBreakLen(text, copied) > 0) copied else null;
            i = copied;
            line_start = next;
            continue;
        }
        if (!ends_secret) {
            i += break_len;
            line_start = i;
            continue;
        }
        var run_start = next;
        var masked_bytes: usize = 0;
        while (true) {
            const run_end = secretRunEnd(text, run_start);
            const extent = maskedExtent(&line_ends, run_start, run_end, null);
            try out.appendSlice(arena, text[copied..run_start]);
            try writeMask(arena, &out, text, run_start, extent.end, false);
            masked_bytes += extent.end - run_start;
            copied = extent.end;
            if (extent.end > run_end) {
                try maskWordAfterQuote(arena, &out, &copied, &line_ends, extent.closing_quote);
                value_end_break = if (lineBreakLen(text, copied) > 0) copied else null;
                break;
            }
            const chain_break = lineBreakLen(text, run_end);
            if (chain_break == 0 or masked_bytes > max_cut_short_secret_len) break;
            const chain_next = indentEnd(text, run_end + chain_break);
            if (chain_next >= text.len or !inSecretRun(text[chain_next]) or
                secretValueAt(text, chain_next, line_ends.of(chain_next), line_ends.json) != null) break;
            run_start = chain_next;
        }
        i = copied;
        line_start = copied;
    }
    if (copied == 0) return text;
    try out.appendSlice(arena, text[copied..]);
    return out.items;
}

fn maskSecretsFrom(
    arena: std.mem.Allocator,
    out: *std.ArrayList(u8),
    copied: *usize,
    line_ends: *RealLineEnds,
    at: usize,
) !bool {
    const text = line_ends.text;
    const value = lineStartSecretValue(line_ends, at) orelse return false;
    try out.appendSlice(arena, text[copied.*..value.start]);
    try writeMask(arena, out, text, value.start, value.end, value.start > 0 and text[value.start - 1] == '\'');
    copied.* = value.end;
    try maskWordAfterQuote(arena, out, copied, line_ends, value.closing_quote);
    return true;
}

fn maskWordAfterQuote(
    arena: std.mem.Allocator,
    out: *std.ArrayList(u8),
    copied: *usize,
    line_ends: *RealLineEnds,
    closing: ?u8,
) !void {
    const text = line_ends.text;
    const json = line_ends.json;
    var quote = Quote.at(text, copied.*, closing orelse return, json) orelse return;
    var at = copied.* + quote.len();
    while (at < text.len) {
        const in_quotes = quote.isAt(text, at);
        if (!in_quotes and !inSecretRun(text[at])) return;
        const part_start = if (in_quotes) at + quote.len() else at;
        const part_end = if (in_quotes) quote.partEnd(text, part_start, json) else secretRunEnd(text, at);
        const extent = maskedExtent(line_ends, part_start, part_end, if (in_quotes) quote.byte else null);
        if (extent.end > part_start) {
            try out.appendSlice(arena, text[copied.*..part_start]);
            try writeMask(arena, out, text, part_start, extent.end, in_quotes and quote.byte == '\'');
            copied.* = extent.end;
        }
        if (extent.end > part_end) {
            quote = Quote.at(text, copied.*, extent.closing_quote orelse return, json) orelse return;
            at = copied.* + quote.len();
        } else if (in_quotes) {
            if (!quote.isAt(text, part_end)) return;
            at = part_end + quote.len();
        } else at = part_end;
    }
}

const Quote = struct {
    byte: u8,
    escaped: bool,

    fn at(text: []const u8, index: usize, byte: u8, json: bool) ?Quote {
        if (byte == '"' and isEscapedQuote(text, index)) return .{ .byte = byte, .escaped = true };
        if (json and byte == '"') return null;
        if (index < text.len and text[index] == byte) return .{ .byte = byte, .escaped = false };
        return null;
    }

    fn len(self: Quote) usize {
        return if (self.escaped) 2 else 1;
    }

    fn isAt(self: Quote, text: []const u8, index: usize) bool {
        if (self.escaped) return isEscapedQuote(text, index);
        return index < text.len and text[index] == self.byte;
    }

    fn partEnd(self: Quote, text: []const u8, index: usize, json: bool) usize {
        if (self.escaped) return beforeQuoteEscape(text, index, quotedPartEnd(text, index, self.byte));
        if (!json or self.byte != '\'') return quotedPartEnd(text, index, self.byte);
        var end = index;
        while (end < text.len and text[end] != '\'' and text[end] != '\n' and text[end] != '\r' and
            !(text[end] == '"' and !escapesQuote(text, index, end))) end += 1;
        return end;
    }
};

fn escapesQuote(text: []const u8, start: usize, end: usize) bool {
    var at = end;
    while (at > start and text[at - 1] == '\\') at -= 1;
    return (end - at) % 2 == 1;
}

fn beforeBareQuote(text: []const u8, start: usize, end: usize) usize {
    var at = start;
    while (std.mem.findScalarPos(u8, text[0..end], at, '"')) |quote| : (at = quote + 1) {
        if (!escapesQuote(text, start, quote)) return quote;
    }
    return end;
}

fn isEscapedQuote(text: []const u8, at: usize) bool {
    return at + 1 < text.len and text[at] == '\\' and text[at + 1] == '"';
}

fn writeMask(arena: std.mem.Allocator, out: *std.ArrayList(u8), text: []const u8, from: usize, to: usize, opened: bool) !void {
    try out.appendSlice(arena, redaction_marker);
    if (to < text.len and text[to] == '\'') return;
    if (opened or std.mem.findScalar(u8, text[from..to], '\'') != null) try out.append(arena, '\'');
}

fn quotedPartEnd(text: []const u8, at: usize, quote: u8) usize {
    var end = at;
    while (end < text.len and text[end] != quote and text[end] != '\n' and text[end] != '\r') end += 1;
    return end;
}

fn secretRunEnd(text: []const u8, at: usize) usize {
    var end = at;
    while (end < text.len and inSecretRun(text[end])) end += 1;
    return end;
}

const MaskedExtent = struct {
    end: usize,
    closing_quote: ?u8,
};

fn maskedExtent(line_ends: *RealLineEnds, from: usize, to: usize, closing: ?u8) MaskedExtent {
    const text = line_ends.text;
    var extent: MaskedExtent = .{ .end = to, .closing_quote = closing };
    var cover: ?SecretValue = null;
    var at = from;
    while (at < extent.end) : (at += 1) {
        if (cover) |value| {
            if (at >= value.start and at < value.end and !mayLeaveValue(text, at)) continue;
        }
        const value = secretValueAt(text, at, line_ends.of(at), line_ends.json) orelse continue;
        if (value.end > extent.end) extent = .{ .end = value.end, .closing_quote = value.quote };
        if (value.assignment and (cover == null or value.end > cover.?.end)) cover = value;
    }
    return extent;
}

fn mayLeaveValue(text: []const u8, at: usize) bool {
    if (std.mem.startsWith(u8, text[at..], "https://") or std.mem.startsWith(u8, text[at..], "Bearer ")) return true;
    if (at > 0 and isAssignmentKeyChar(text[at - 1]) and !afterEscape(text, at)) return false;
    var eq = at;
    while (eq < text.len and isAssignmentKeyChar(text[eq])) eq += 1;
    if (eq == at or eq + 1 >= text.len or text[eq] != '=') return false;
    return text[eq + 1] == '\'' or text[eq + 1] == '"' or (at > 0 and text[at - 1] == '"');
}

fn afterEscape(text: []const u8, at: usize) bool {
    return at >= 2 and text[at - 2] == '\\' and
        (text[at - 1] == 'n' or text[at - 1] == 'r' or text[at - 1] == 't');
}

const SecretValue = struct {
    start: usize,
    end: usize,
    quote: ?u8,
    assignment: bool,
};

fn secretValueAt(text: []const u8, at: usize, line_end: usize, json: bool) ?SecretValue {
    if (at >= line_end) return null;
    const view_start = if (afterEscape(text, at)) at else 0;
    const in_line = findSecretSpan(text[view_start..line_end], at - view_start);
    var span = in_line;
    const read_on = if (in_line) |found|
        view_start + found.prefix_end + found.value_len == line_end and found.quote != null
    else
        (line_end > at and (text[line_end - 1] == '\'' or text[line_end - 1] == '"')) or
            std.mem.startsWith(u8, text[at..], "https://") or
            (at > view_start and text[at - 1] == '"' and text[line_end - 1] == '=');
    if (read_on) {
        if (findSecretSpan(text[view_start..], at - view_start)) |whole| {
            if (whole.quote != null or std.mem.eql(u8, whole.kind, "url_credentials")) span = whole;
        }
    }
    const found = span orelse return null;
    const start = view_start + found.prefix_end;
    var end = start + found.value_len;
    if (found.quote == '"' and text[start - 1] != '"') end = beforeQuoteEscape(text, start, end);
    if (json) {
        if (found.quote == '"' and text[start - 1] == '"' and !escapesQuote(text, view_start, start - 1)) return null;
        end = beforeBareQuote(text, start, end);
    }
    return .{
        .start = start,
        .end = end,
        .quote = found.quote,
        .assignment = std.mem.eql(u8, found.kind, "assignment"),
    };
}

const RealLineEnds = struct {
    text: []const u8,
    json: bool = false,
    from: usize = 1,
    end: usize = 0,

    fn of(self: *RealLineEnds, at: usize) usize {
        if (at < self.from or at > self.end) {
            self.from = at;
            self.end = realLineEnd(self.text, at);
        }
        return self.end;
    }
};

fn realLineEnd(text: []const u8, at: usize) usize {
    var end = at;
    while (end < text.len) {
        if (text[end] == '\n' or (text[end] == '\r' and end + 1 < text.len and text[end + 1] == '\n')) return end;
        if (text[end] == '\\' and end + 1 < text.len) {
            if (text[end + 1] == 'n' or (text[end + 1] == 'r' and std.mem.startsWith(u8, text[end + 2 ..], "\\n"))) return end;
            end += 2;
        } else end += 1;
    }
    return text.len;
}

fn lineBreakLen(text: []const u8, at: usize) usize {
    const rest = text[at..];
    if (std.mem.startsWith(u8, rest, "\n")) return 1;
    if (std.mem.startsWith(u8, rest, "\r\n")) return 2;
    if (std.mem.startsWith(u8, rest, "\\n")) return 2;
    if (std.mem.startsWith(u8, rest, "\\r\\n")) return 4;
    return 0;
}

fn indentEnd(text: []const u8, at: usize) usize {
    const rule = "\xe2\x94\x82";
    var end = at;
    while (end < text.len) {
        if (text[end] == ' ' or text[end] == '\t') {
            end += 1;
        } else if (std.mem.startsWith(u8, text[end..], "\\t")) {
            end += 2;
        } else if (std.mem.startsWith(u8, text[end..], rule)) {
            end += rule.len;
        } else break;
    }
    return end;
}

fn startsOwnSecret(text: []const u8, at: usize) bool {
    return lineSecretSpan(text, at, text.len, max_cut_short_secret_len) != null;
}

fn lineSecretSpan(text: []const u8, at: usize, end: usize, starts: usize) ?SecretSpan {
    const line = text[at..end];
    const last_start = @min(line.len, starts);
    var start: usize = 0;
    while (start < last_start and inSecretRun(line[start])) : (start += 1) {
        if (start > 0 and isAssignmentKeyChar(line[start - 1])) continue;
        if (findSecretSpan(line, start)) |span| return span;
    }
    return null;
}

const MaskedValue = struct {
    start: usize,
    end: usize,
    closing_quote: ?u8,
};

fn lineStartSecretValue(line_ends: *RealLineEnds, at: usize) ?MaskedValue {
    const value = secretValueAt(line_ends.text, at, line_ends.of(at), line_ends.json) orelse return null;
    const extent = maskedExtent(line_ends, value.start, value.end, value.quote);
    return .{ .start = value.start, .end = extent.end, .closing_quote = extent.closing_quote };
}

fn lineEnd(text: []const u8, at: usize) usize {
    var end = at;
    while (end < text.len and lineBreakLen(text, end) == 0) end += 1;
    return end;
}

test "maskSecretTailsAfterBreaks masks the part of a secret after a line break" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const head = "sk-ant-api03-" ++ repeat("A", 40);
    try std.testing.expectEqualStrings(
        "{\"answer\":\"" ++ head ++ "\\n[redacted] ok\"}",
        try maskSecretTailsAfterBreaks(arena, "{\"answer\":\"" ++ head ++ "\\nTAIL6677 ok\"}"),
    );
    try std.testing.expectEqualStrings(
        head ++ "\r\n   [redacted] ok",
        try maskSecretTailsAfterBreaks(arena, head ++ "\r\n   TAIL6677 ok"),
    );
    try std.testing.expectEqualStrings(
        "Bearer HEADPART1234567890\\r\\n[redacted]\\n[redacted] end",
        try maskSecretTailsAfterBreaks(arena, "Bearer HEADPART1234567890\\r\\nTAIL1\\nTAIL2 end"),
    );
    try std.testing.expectEqualStrings(
        "{\"answer\":\"" ++ head ++ "\\n\\t[redacted] ok\"}",
        try maskSecretTailsAfterBreaks(arena, "{\"answer\":\"" ++ head ++ "\\n\\tTAILESCTAB1 ok\"}"),
    );
    const kept = "one line\nnext line\\nmore\\\\nTAIL";
    try std.testing.expectEqual(kept.ptr, (try maskSecretTailsAfterBreaks(arena, kept)).ptr);
}

test "a secret whose key starts inside the first run of the next line stays masked" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const head = "sk-ant-api03-" ++ repeat("A", 40);
    try std.testing.expectEqualStrings(
        "{\"command\":\"echo ok # " ++ head ++ "\\n[redacted]'\"}",
        try maskSecretTailsAfterBreaks(arena, "{\"command\":\"echo ok # " ++ head ++ "\\nCFG.API_KEY='LEAKB1CFGKEY11111'\"}"),
    );
    try std.testing.expectEqualStrings(
        "{\"command\":\"echo ok # " ++ head ++ "\\n[redacted]\"}",
        try maskSecretTailsAfterBreaks(arena, "{\"command\":\"echo ok # " ++ head ++ "\\nAuthorization:Bearer LEAKB2AUTHBEARER22222\"}"),
    );
    const chain = try maskSecretsCutShort(arena, try maskSecretTailsAfterBreaks(arena, head ++ "\nTAIL1\nCFG.API_KEY='CHAIN3LEAK999'"));
    try std.testing.expect(std.mem.find(u8, chain, "CHAIN3LEAK999") == null);
    try std.testing.expect(std.mem.find(u8, chain, "TAIL1") == null);
    const cfg_line = head ++ "\nCFG.API_KEY='LEAKB3TCFGKEY33333'";
    try std.testing.expectEqual(cfg_line.ptr, (try joinLinesInsideSecrets(arena, cfg_line)).ptr);
    const bearer_line = "API_KEY=FIRSTSECRET12345\nAuthorization:Bearer LEAKB4TAUTHBEARER44444";
    try std.testing.expectEqual(bearer_line.ptr, (try joinLinesInsideSecrets(arena, bearer_line)).ptr);
}

test "a quoted value or a URL's credentials stay whole across an escaped break" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const head = "sk-ant-api03-" ++ repeat("A", 40);
    const masked = "{\"command\":\"echo ok\\nDATABASE_URL='[redacted]'\"}";
    for ([_][]const u8{
        "{\"command\":\"echo ok\\nDATABASE_URL='postgres://u:p@h\\npart2 LEAKDBMULTI111'\"}",
        "{\"command\":\"echo ok\\nDATABASE_URL='postgres://u:p@h\\\\npart2 LEAKDBESC222'\"}",
        "{\"command\":\"echo ok\\nDATABASE_URL='postgres://u:p@h\\npart2;LEAKDBSEMI333'\"}",
        "{\"command\":\"echo ok\\nDATABASE_URL='postgres://u:p@h\\r\\npart2 LEAKDBCRLF'\"}",
    }) |input| {
        try std.testing.expectEqualStrings(masked, try maskSecretsCutShort(arena, try maskSecretTailsAfterBreaks(arena, input)));
    }
    try std.testing.expectEqualStrings(
        "{\"command\":\"echo ok\\nAPI_KEY='[redacted]'\"}",
        try maskSecretTailsAfterBreaks(arena, "{\"command\":\"echo ok\\nAPI_KEY='FIRSTOPEN1\\nTOKEN='LEAKSECONDQ22'\"}"),
    );
    try std.testing.expectEqualStrings(
        "{\"command\":\"echo ok\\nAPI_KEY='[redacted]'[redacted] KP\"}",
        try maskSecretTailsAfterBreaks(arena, "{\"command\":\"echo ok\\nAPI_KEY='FAKEJ1Q'FAKEJ2Q KP\"}"),
    );
    for ([_][]const u8{
        "{\"command\":\"echo ok\\nAPI_KEY='FAKEA1Q\\\\nTOKEN='FAKEA2Q' KP\"}",
        "{\"command\":\"echo ok\\nAPI_KEY='FAKEF1Q\\\\\\\\\\\\nTOKEN='FAKEF2Q' KP\"}",
        "{\"command\":\"API_KEY='FAKES1Q\\\\nTOKEN='FAKES2Q' KP\"}",
        "{\"command\":\"export API_KEY='FAKET1Q\\\\nTOKEN='FAKET2Q' KP\"}",
        "{\"command\":\"echo ok; API_KEY='FAKEK1Q\\\\nTOKEN='FAKEK2Q' KP\"}",
        "{\"command\":\"echo ok && API_KEY='FAKEU1Q\\\\nTOKEN='FAKEU2Q' ./run\"}",
    }) |input| {
        const out = try maskSecretsCutShort(arena, try maskSecretTailsAfterBreaks(arena, input));
        for ([_][]const u8{ "1Q", "2Q" }) |marker| try std.testing.expect(std.mem.find(u8, out, marker) == null);
        try std.testing.expect(std.mem.find(u8, out, "KP") != null or std.mem.find(u8, out, "./run") != null);
    }
    try std.testing.expectEqualStrings(
        "{\"command\":\"echo ok # [redacted]\\nhttps://[redacted]@example.com\"}",
        try maskSecretsCutShort(arena, try maskSecretTailsAfterBreaks(arena, "{\"command\":\"echo ok # " ++ head ++ "\\nhttps://user:pass\\\\nLEAKURL555@example.com\"}")),
    );
    const url_line = head ++ "\nhttps://user:pass\\nLEAKURL444T@example.com";
    try std.testing.expectEqual(url_line.ptr, (try joinLinesInsideSecrets(arena, url_line)).ptr);
}

test "maskSecretTailsAfterBreaks reads a payload of short assignment lines in linear time" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const max_elapsed_ms = 2000;
    for ([_][]const u8{ "\\nAPI_KEY=a", "\\nCFG.API_KEY=a", "\\nDATABASE_URL='a", " API_KEY='a\\\\nTOKEN='b'" }) |line| {
        var text: std.ArrayList(u8) = .empty;
        try text.appendSlice(arena, "sk-ant-api03-" ++ repeat("A", 40));
        while (text.items.len < 512 * 1024) try text.appendSlice(arena, line);
        const started = std.Io.Timestamp.now(std.testing.io, .awake);
        const masked = try maskSecretsCutShort(arena, try maskSecretTailsAfterBreaks(arena, text.items));
        try std.testing.expect(started.untilNow(std.testing.io, .awake).toMilliseconds() < max_elapsed_ms);
        try std.testing.expect(std.mem.find(u8, masked, "a\\n") == null and std.mem.find(u8, masked, "'b'") == null);
    }
}

test "an unquoted value after an escaped break stops at the next escaped break" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectEqualStrings(
        "{\"command\":\"echo ok\\nDATABASE_URL=[redacted]\\n[redacted]\"}",
        try maskSecretTailsAfterBreaks(arena, "{\"command\":\"echo ok\\nDATABASE_URL=postgres://u:LEAKB5DBPASS555@h\\nBearer LEAKB5DBBEARER555555\"}"),
    );
    try std.testing.expectEqualStrings(
        "{\"command\":\"echo ok\\nAPI_KEY=[redacted]\\nAPI_KEY='[redacted]'\"}",
        try maskSecretTailsAfterBreaks(arena, "{\"command\":\"echo ok\\nAPI_KEY=FIRST1234\\nAPI_KEY='LEAKB6SECONDKEY66666'\"}"),
    );
    try std.testing.expectEqualStrings(
        "{\"command\":\"echo ok\\nAPI_KEY=[redacted]\\n  [redacted] done\"}",
        try maskSecretTailsAfterBreaks(arena, "{\"command\":\"echo ok\\nAPI_KEY=SECRET123\\n  echo done\"}"),
    );
}

fn maskPayloadForTest(arena: std.mem.Allocator, text: []const u8) ![]const u8 {
    return maskSecretsCutShort(arena, try maskSecretTailsAfterBreaks(arena, text));
}

fn expectMaskedForTest(masked: []const u8, leaks: []const []const u8, kept: []const u8) !void {
    for (leaks) |leak| try std.testing.expectEqual(@as(?usize, null), std.mem.find(u8, masked, leak));
    try std.testing.expect(std.mem.find(u8, masked, kept) != null);
}

test "a secret after an escaped backslash in a masked value is masked with it" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][2][]const u8{
        .{ "{\"command\":\"echo ok\\nAPI_KEY='a\\\\TOKEN=' LEAK_BSLASH_123456'\"}", "LEAK_BSLASH_123456" },
        .{ "{\"command\":\"echo ok\\nAPI_KEY='a\\\\\\\\TOKEN=' LEAK_BSLASH_TWO'\"}", "LEAK_BSLASH_TWO" },
        .{ "{\"command\":\"echo ok\\nAPI_KEY='a\\\\https://user:pass',LEAK_BSLASH_URL@example.com\"}", "LEAK_BSLASH_URL" },
        .{ "{\"output_delta\":\"echo ok\\nAPI_KEY='a\\\\TOKEN=' LEAK_RES_BS'\\n\"}", "LEAK_RES_BS" },
        .{ "echo ok\nAPI_KEY='a\\TOKEN=' LEAK_RAW_BS'", "LEAK_RAW_BS" },
    }) |case| try expectMaskedForTest(try maskPayloadForTest(arena, case[0]), &.{case[1]}, "echo ok");
}

test "an assignment after a double quote is masked to its closing quote across a break" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][2][]const u8{
        .{ "{\"command\":\"echo ok\\nAPI_KEY='x\\\"TOKEN=a\\n' LEAK_OUTER_DQ1\\\"\"}", "LEAK_OUTER_DQ1" },
        .{ "{\"command\":\"echo ok\\nAPI_KEY='x\\\"TOKEN=\\n' LEAK_OUTER_DQ2\\\"\"}", "LEAK_OUTER_DQ2" },
        .{ "{\"command\":\"echo ok\\nTOKEN='API_KEY=x,\\\"SECRET=a\\n' LEAK_COVER_DQ\\\"\"}", "LEAK_COVER_DQ" },
        .{ "{\"command\":\"echo ok\\nAPI_KEY='UNCLOSED\\nsandbox -e \\\"TOKEN=part1\\n' LEAK_SANDBOX_DQ\\\"\"}", "LEAK_SANDBOX_DQ" },
        .{ "{\"output_delta\":\"echo ok\\nAPI_KEY='x\\\"TOKEN=a\\n' LEAK_RES_ODQ\\\"\\n\"}", "LEAK_RES_ODQ" },
        .{ "{\"command\":\"echo ok\\nAPI_KEY='x\\\"TOKEN=a\\r\\n' LEAK_CRLF_ODQ\\\"\"}", "LEAK_CRLF_ODQ" },
        .{ "{\"command\":\"echo ok\\n\\\"TOKEN=a\\nLEAK_CONTROL_DQ\\\"\"}", "LEAK_CONTROL_DQ" },
    }) |case| {
        const masked = try maskPayloadForTest(arena, case[0]);
        try expectMaskedForTest(masked, &.{case[1]}, "echo ok");
        if (std.mem.find(u8, case[1], "CONTROL") == null) try std.testing.expect(try std.json.validate(arena, masked));
    }
    const masked = try maskPayloadForTest(arena, "{\"command\":\"echo ok\\nAPI_KEY='x\\\"TOKEN=a\\n' LEAK_A\\\"\\necho BENIGN_NEXT_LINE\",\"cwd\":\"/tmp/BENIGN_CWD\"}");
    try expectMaskedForTest(masked, &.{"LEAK_A"}, "\\\"\\necho BENIGN_NEXT_LINE\",\"cwd\":\"/tmp/BENIGN_CWD\"}");
    try std.testing.expect(try std.json.validate(arena, masked));
    try std.testing.expectEqualStrings(
        "{\"command\":\"echo ok\\nAPI_KEY='[redacted]'\"}",
        try maskPayloadForTest(arena, "{\"command\":\"echo ok\\nAPI_KEY='x\\\"TOKEN=a\\n' b\\\\\"}"),
    );
}

test "a mask leaves the quote that the second pass reads a value up to" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][]const u8{
        "{\"a\":\"echo ok\\nAPI_KEY='x\",\"b\":\"API_KEY='LEAK_SECOND_FIELD'\",\"c\":\"BENIGN\"}",
        "{\"old_string\":\"echo ok\\nAPI_KEY='x\",\"new_string\":\"TOKEN='LEAK_NEW_STR'\"}",
        "{\"a\":\"echo ok\\nAPI_KEY='x\",\"b\":\"https://user:p'LEAK_URL_IN_B@host\"}",
        "[\"echo ok\\nAPI_KEY='x\",\"API_KEY='LEAK_IN_ARR'\"]",
        "{\"command\":\"echo ok\\nAPI_KEY='\",\"x\":\"API_KEY='LEAK_EMPTY_SQ'\"}",
        "{\"command\":\"echo ok\\nAPI_KEY='x\\\"TOKEN=a'b\\n' LEAK_1\\\"\\necho hi && TOKEN='LEAK_NEXT_LINE'\"}",
        "{\"command\":\"echo ok\\nAPI_KEY='x\\\"TOKEN=a'b\\n' LEAK_1\\\"\",\"other\":\"API_KEY='LEAK_2'\"}",
        "{\"command\":\"echo ok\\nAPI_KEY='x\\\"TOKEN=don't\\n' LEAK_1\\\"\\necho hi && API_KEY='LEAK_AFTER_APOSTROPHE'\"}",
    }) |input| {
        const masked = try maskPayloadForTest(arena, input);
        try expectMaskedForTest(masked, &.{"LEAK"}, "echo ok");
        try std.testing.expect(try std.json.validate(arena, masked));
    }
}

test "a mask in a JSON payload keeps the fields after it" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][2][]const u8{
        .{ "{\"command\":\"TOKEN='\\\\n \\thttps://user:SECRET=\\\"TOKEN=@\\n'API_KEY=\",\"x\":\"BENIGN_X\"}", "\",\"x\":\"BENIGN_X\"}" },
        .{ "{\"command\":\"echo ok\\nTOKEN='\\\\\\\"https://\\\\\\\"TOKEN=\\\\n'API_KEY=\\\\\\\"TOKEN=a\\t,TOKEN='\",\"cwd\":\"/tmp/BENIGN_CWD\"}", "\",\"cwd\":\"/tmp/BENIGN_CWD\"}" },
        .{ "{\"command\":\"echo ok\\n\\\"\\nDATABASE_URL='\\n\\\\\\\\\\\"user:https://PASSWORD=TOKEN=\\\"TOKEN=\\nLEAK'\\\\na\\\"TOKEN=PASSWORD=\",\"cwd\":\"/tmp/BENIGN_CWD\"}", "\",\"cwd\":\"/tmp/BENIGN_CWD\"}" },
    }) |case| {
        const masked = try maskPayloadForTest(arena, case[0]);
        try expectMaskedForTest(masked, &.{"LEAK"}, case[1]);
        try std.testing.expect(try std.json.validate(arena, masked));
    }
}

test "a secret that starts deep in a masked value is masked with it" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const long = repeat("A", 80);
    for ([_][2][]const u8{
        .{ "{\"command\":\"echo ok\\nTOKEN='API_KEY=https://user:" ++ long ++ "',LEAK_INNER_URL_789@example.com\"}", "LEAK_INNER_URL_789" },
        .{ "{\"command\":\"echo ok\\nTOKEN='API_KEY=x," ++ long ++ "_TOKEN=' LEAK_LONG_KEY'\"}", "LEAK_LONG_KEY" },
        .{ "echo ok\nTOKEN=\"API_KEY=https://user:" ++ long ++ "\",LEAK_DQ_URL@example.com", "LEAK_DQ_URL" },
        .{ "echo ok\nTOKEN='API_KEY=x," ++ long ++ "_API_KEY=\"x' LEAK_DQ_INNER\"", "LEAK_DQ_INNER" },
        .{ "{\"command\":\"echo ok\\nAPI_KEY=x:yAPI_KEY=Bearer LEAK_BEARER_IN_VALUE1\"}", "LEAK_BEARER_IN_VALUE1" },
    }) |case| try expectMaskedForTest(try maskPayloadForTest(arena, case[0]), &.{case[1]}, "echo ok");
}

test "a URL's credentials never take in the next line's secret" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try expectMaskedForTest(try maskPayloadForTest(arena, "{\"command\":\"echo ok\\nhttps://example.com:8080\\nPASSWORD=p@sswordLEAKED999\"}"), &.{"LEAKED999"}, "https://");
    try expectMaskedForTest(try maskPayloadForTest(arena, "{\"command\":\"echo ok\\nhttps://example.com:8080\\nAPI_KEY='user@LEAKED_API999'\"}"), &.{"LEAKED_API999"}, "https://");
    try expectMaskedForTest(try maskPayloadForTest(arena, "{\"command\":\"echo ok\\nhttps://user:LEAKE2\\nPASSWORD=p@host.example\"}"), &.{ "LEAKE2", "host.example" }, "https://");
    try expectMaskedForTest(try maskPayloadForTest(arena, "{\"command\":\"echo ok\\nhttps://example.com\\nPASSWORD=p:1@LEAK_COLON_AT\"}"), &.{"LEAK_COLON_AT"}, "echo ok");
}

test "the bytes after a closing quote never take in a secret that starts there" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][2][]const u8{
        .{ "{\"command\":\"echo ok\\nAPI_KEY='a'TOKEN='LEAK_AFTER_QUOTE1'\"}", "LEAK_AFTER_QUOTE1" },
        .{ "{\"command\":\"echo ok\\nAPI_KEY='a'Bearer LEAK_BEARER_TOKEN_123456\"}", "LEAK_BEARER_TOKEN_123456" },
        .{ "{\"command\":\"echo ok\\nAPI_KEY='a'https://user:pass,LEAK_URL_PASS@example.com\"}", "LEAK_URL_PASS" },
        .{ "{\"command\":\"echo ok\\nAPI_KEY='a'CFG.TOKEN='LEAK_CFG_TOKEN'\"}", "LEAK_CFG_TOKEN" },
        .{ "echo ok\nAPI_KEY=\"a\"TOKEN=\"LEAK_DQ_TOKEN\"", "LEAK_DQ_TOKEN" },
        .{ "{\"command\":\"echo ok\\nAPI_KEY='a'b'LEAK_SECOND_QUOTE'\"}", "LEAK_SECOND_QUOTE" },
        .{ "{\"command\":\"echo ok\\nAPI_KEY='a'LEAKPART2'LEAKPART3'LEAKPART4 && echo done\"}", "LEAKPART" },
        .{ "echo ok\nAPI_KEY=\"a\"LEAKPART5\"LEAKPART6\" && echo done", "LEAKPART" },
        .{ "{\"command\":\"echo ok\\nTOKEN='A API_KEY=B'LEAKA1\"}", "LEAKA1" },
        .{ "{\"command\":\"echo ok\\nTOKEN='API_KEY= TOKEN=API_KEY='LEAKA3LEAKA3b\"}", "LEAKA3" },
        .{ "{\"command\":\"echo ok\\nDATABASE_URL='bTOKEN=LEAKB1TOKEN='\"}", "LEAKB1" },
    }) |case| try expectMaskedForTest(try maskPayloadForTest(arena, case[0]), &.{case[1]}, "echo ok");
}

test "a quote left open never takes in a later line's secret" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][]const u8{
        "{\"command\":\"echo ok\\nDATABASE_URL='UNCLOSED1\\nexport TOKEN='part1 LEAKED_SECRET2'\"}",
        "{\"command\":\"echo ok\\nDATABASE_URL='UNCLOSED1\\nexport TOKEN=' LEAKED_SECRET2'\"}",
        "{\"command\":\"echo ok\\nAPI_KEY='UNCLOSED1\\nexport DATABASE_URL='postgres://u:p@h;LEAKED_SECRET2'\"}",
        "{\"command\":\"echo ok\\nAPI_KEY='UNCLOSED1\\nexport TOKEN='part1 LEAKED_SECRET2'\"}",
        "{\"command\":\"echo ok\\nAPI_KEY='UNCLOSED1\\necho ok && TOKEN='part1 LEAKED_SECRET2'\"}",
        "{\"command\":\"echo ok\\nAPI_KEY='UNCLOSED1\\r\\nTOKEN='LEAKED_SECRET2'\"}",
        "{\"command\":\"echo ok\\nAPI_KEY='UNCLOSED1\\n\\t  TOKEN='LEAKED_SECRET2'\"}",
        "{\"command\":\"echo ok\\nAPI_KEY='UNCLOSED1\\nhttps://user:p'\\\\nLEAKED_SECRET2@example.com\"}",
    }) |input| try expectMaskedForTest(try maskPayloadForTest(arena, input), &.{ "UNCLOSED1", "LEAKED_SECRET2" }, "echo ok");
}

test "a quoted value that opens with an escaped break is masked whole" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][2][]const u8{
        .{ "{\"command\":\"echo ok\\nDATABASE_URL='\\npostgres://u:LEAK_DBPASS@h/db'\"}", "LEAK_DBPASS" },
        .{ "{\"command\":\"echo ok\\nDATABASE_URL='\\nLEAKED_DB_LINE2'\"}", "LEAKED_DB_LINE2" },
        .{ "{\"command\":\"echo ok\\nAPI_KEY='\\nLEAKED_SECRET_LINE2'\"}", "LEAKED_SECRET_LINE2" },
        .{ "{\"command\":\"echo ok\\nPRIVATE_KEY='\\nMIIEvQIBADANBgkqhkiG9w0BAQEFAASCBKcwggSj'\"}", "MIIEvQIBADANBgkq" },
    }) |case| try expectMaskedForTest(try maskPayloadForTest(arena, case[0]), &.{case[1]}, "echo ok");
}

test "a split tail never takes in a URL that starts a later line or a run" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const head = "sk-ant-api03-" ++ repeat("A", 40);
    for ([_][2][]const u8{
        .{ "{\"command\":\"echo ok # " ++ head ++ "\\nTAIL1\\nhttps://user:pass\\\\nLEAK_CHAIN_URL@example.com\"}", "LEAK_CHAIN_URL" },
        .{ "{\"command\":\"echo ok # " ++ head ++ "\\nTAIL1\\nhttps://user:pass\\nLEAK_CHAIN_URL2@example.com\"}", "LEAK_CHAIN_URL2" },
        .{ "{\"command\":\"echo ok # " ++ head ++ "\\nurl:https://user:pass\\\\nLEAK_INNER_URL@example.com\"}", "LEAK_INNER_URL" },
        .{ "{\"command\":\"echo ok # " ++ head ++ "\\nfoohttps://user:pass,LEAK_FOO_URL@example.com\"}", "LEAK_FOO_URL" },
    }) |case| try expectMaskedForTest(try maskPayloadForTest(arena, case[0]), &.{ case[1], "TAIL1", "AAAAAA" }, "echo ok");
}

test "split secret joins keep a secret that starts the next line and reach past a rule and a long token" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const head = "sk-ant-api03-" ++ repeat("A", 40);
    for ([_][]const u8{
        "key " ++ head ++ "\n  Bearer SECONDTOKEN1234567890 ok",
        "key " ++ head ++ "\n  API_KEY='SECONDPASSWORD12345' ok",
        "{\"command\":\"true '" ++ head ++ "\\n  Bearer SECONDTOKEN1234567890'\"}",
        "{\"command\":\"echo ok # " ++ head ++ "\\nBearer SECONDTOKEN1234567890\\nAPI_KEY='SECONDPASSWORD12345'\"}",
    }) |text| {
        try std.testing.expectEqual(text.ptr, (try joinLinesInsideSecrets(arena, text)).ptr);
        const masked = try maskSecretsCutShort(arena, try maskSecretTailsAfterBreaks(arena, text));
        try std.testing.expect(std.mem.find(u8, masked, "SECOND") == null);
        try std.testing.expect(std.mem.find(u8, masked, "key ") != null or std.mem.find(u8, masked, "command") != null);
    }
    const chain = head ++ "\nBearer HEADPART1234567890\nTAIL1 end";
    try std.testing.expectEqualStrings(head ++ "\nBearer HEADPART1234567890TAIL1 end", try joinLinesInsideSecrets(arena, chain));
    try std.testing.expectEqualStrings(head ++ "\n[redacted]\n[redacted] end", try maskSecretTailsAfterBreaks(arena, chain));
    try std.testing.expectEqualStrings(
        "\xe2\x94\x82 key " ++ head ++ "TAIL2",
        try joinLinesInsideSecrets(arena, "\xe2\x94\x82 key " ++ head ++ "\n\xe2\x94\x82 TAIL2"),
    );
    const long = "Bearer " ++ repeat("J", 1100);
    try std.testing.expectEqualStrings(long ++ "TAIL3 ok", try joinLinesInsideSecrets(arena, long ++ "\nTAIL3 ok"));
    try std.testing.expectEqualStrings(long ++ "\n[redacted] ok", try maskSecretTailsAfterBreaks(arena, long ++ "\nTAIL3 ok"));
    for ([_][]const u8{
        "https://example.com/cb?access_token=" ++ repeat("V", 1500),
        "https://example.com/cb?a=1&access_token=" ++ repeat("V", 1500),
        "export CFG.API_KEY=" ++ repeat("V", 1500),
    }) |head_line| {
        const text = try std.mem.concat(arena, u8, &.{ head_line, "\nTAIL4 ok" });
        const joined = try std.mem.concat(arena, u8, &.{ head_line, "TAIL4 ok" });
        const masked = try std.mem.concat(arena, u8, &.{ head_line, "\n[redacted] ok" });
        try std.testing.expectEqualStrings(joined, try joinLinesInsideSecrets(arena, text));
        try std.testing.expectEqualStrings(masked, try maskSecretTailsAfterBreaks(arena, text));
    }
}

const max_cut_short_secret_len = 512;

pub fn maskSecretsCutShort(arena: std.mem.Allocator, text: []const u8) std.mem.Allocator.Error![]const u8 {
    return maskCutShortMarkers(arena, try maskSecrets(arena, text));
}

pub fn maskSecretsCutShortCollect(arena: std.mem.Allocator, text: []const u8, values: *SecretValues) std.mem.Allocator.Error![]const u8 {
    return maskCutShortMarkers(arena, try maskSecretsWith(arena, text, values));
}

fn maskCutShortMarkers(arena: std.mem.Allocator, masked: []const u8) std.mem.Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var copied: usize = 0;
    var changed = false;
    var last_marker_end: usize = 0;
    var i: usize = 0;
    while (i < masked.len) {
        const marker_len: usize = if (std.mem.startsWith(u8, masked[i..], "...") or std.mem.startsWith(u8, masked[i..], "\u{2026}")) 3 else 0;
        if (marker_len == 0) {
            i += 1;
            continue;
        }
        if (cutShortSecretStart(masked, @max(@max(copied, last_marker_end), i -| max_cut_short_secret_len), i)) |start| {
            try out.appendSlice(arena, masked[copied..start]);
            try out.appendSlice(arena, "[redacted]");
            copied = i;
            changed = true;
        }
        i += marker_len;
        while (i < masked.len and masked[i] == '.') i += 1;
        last_marker_end = i;
    }
    if (!changed) return masked;
    try out.appendSlice(arena, masked[copied..]);
    return out.items;
}

fn cutShortSecretStart(text: []const u8, floor: usize, end: usize) ?usize {
    var word_start = end;
    while (word_start > floor and !std.ascii.isWhitespace(text[word_start - 1])) word_start -= 1;
    if (std.mem.findLast(u8, text[word_start..end], "://")) |relative| {
        const credential_start = word_start + relative + 3;
        const authority = text[credential_start..end];
        if (std.mem.findAny(u8, authority, "/?#@") == null and std.mem.findScalar(u8, authority, ':') != null) return credential_start;
    }
    var run_start = end;
    while (run_start > floor and inSecretRun(text[run_start - 1])) run_start -= 1;
    if (run_start == end) return null;
    const bearer = "Bearer ";
    if (run_start >= floor + bearer.len and std.mem.eql(u8, text[run_start - bearer.len .. run_start], bearer)) return run_start;
    var earliest: ?usize = null;
    for (token_prefixes) |prefix| {
        var search = run_start;
        while (std.mem.find(u8, text[search..end], prefix)) |relative| {
            const at = search + relative;
            if (at == run_start or !isTokenChar(text[at - 1])) {
                if (earliest == null or at < earliest.?) earliest = at;
                break;
            }
            search = at + 1;
        }
    }
    return earliest;
}

const redacted_marker = "[redacted]";

pub const UrlAuthority = struct {
    start: usize,
    host_start: usize,
    end: usize,
};

pub fn isUriScheme(text: []const u8) bool {
    if (text.len == 0 or !std.ascii.isAlphabetic(text[0])) return false;
    for (text[1..]) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '+' and byte != '-' and byte != '.') return false;
    }
    return true;
}

pub fn urlAuthority(url: []const u8) ?UrlAuthority {
    const scheme_end = std.mem.find(u8, url, "://") orelse return null;
    if (!isUriScheme(url[0..scheme_end])) return null;
    const start = scheme_end + "://".len;
    const end = firstDelimiter(url, start, "/?#");
    return .{ .start = start, .host_start = urlUserInfoEnd(url, start, end), .end = end };
}

fn urlUserInfoEnd(url: []const u8, start: usize, end: usize) usize {
    return if (std.mem.findScalarLast(u8, url[start..end], '@')) |at| start + at + 1 else start;
}

pub fn redactUrlWithNoHost(alloc: std.mem.Allocator, raw_url: []const u8) error{OutOfMemory}![]u8 {
    const start = if (urlAuthority(raw_url)) |authority| authority.start else 0;
    const user_info_end = urlUserInfoEnd(raw_url, start, raw_url.len);
    if (user_info_end == start) return redactUrlForDisplay(alloc, raw_url);
    const hidden = try std.mem.concat(alloc, u8, &.{ raw_url[0..start], redacted_marker ++ "@", raw_url[user_info_end..] });
    defer alloc.free(hidden);
    return redactUrlForDisplay(alloc, hidden);
}

pub fn redactUrlForDisplay(alloc: std.mem.Allocator, raw_url: []const u8) error{OutOfMemory}![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();

    var query_search_start: usize = 0;
    if (urlAuthority(raw_url)) |parts| {
        if (parts.host_start > parts.start) {
            out.writer.writeAll(raw_url[0..parts.start]) catch return error.OutOfMemory;
            out.writer.writeAll(redacted_marker ++ "@") catch return error.OutOfMemory;
            out.writer.writeAll(raw_url[parts.host_start..parts.end]) catch return error.OutOfMemory;
        } else if (nonNumericPortColon(raw_url[parts.start..parts.end])) |colon| {
            out.writer.writeAll(raw_url[0 .. parts.start + colon + 1]) catch return error.OutOfMemory;
            out.writer.writeAll(redacted_marker) catch return error.OutOfMemory;
        } else {
            out.writer.writeAll(raw_url[0..parts.end]) catch return error.OutOfMemory;
        }
        query_search_start = parts.end;
    } else {
        const before_query = std.mem.findAny(u8, raw_url, "?#") orelse raw_url.len;
        if (std.mem.findScalarLast(u8, raw_url[0..before_query], '@')) |at| {
            out.writer.writeAll(redacted_marker ++ "@") catch return error.OutOfMemory;
            query_search_start = at + 1;
        } else {
            const head_end = std.mem.findAny(u8, raw_url, "?#/") orelse raw_url.len;
            if (nonNumericPortColon(raw_url[0..head_end])) |colon| {
                out.writer.writeAll(raw_url[0 .. colon + 1]) catch return error.OutOfMemory;
                out.writer.writeAll(redacted_marker) catch return error.OutOfMemory;
                query_search_start = head_end;
            }
        }
    }

    try writeRedactedQuery(&out, raw_url[query_search_start..]);
    return out.toOwnedSlice() catch return error.OutOfMemory;
}

fn nonNumericPortColon(host_port: []const u8) ?usize {
    const from = ipv6HostEnd(host_port);
    const colon = from + (std.mem.findScalar(u8, host_port[from..], ':') orelse return null);
    return if (isNonNumericPort(host_port[colon + 1 ..])) colon else null;
}

fn ipv6HostEnd(text: []const u8) usize {
    if (!std.mem.startsWith(u8, text, "[")) return 0;
    return if (std.mem.findScalar(u8, text, ']')) |close| close + 1 else 0;
}

fn isNonNumericPort(port: []const u8) bool {
    if (port.len == 0) return false;
    for (port) |byte| {
        if (!std.ascii.isDigit(byte)) return true;
    }
    return false;
}

fn writeRedactedQuery(out: *std.Io.Writer.Allocating, text: []const u8) error{OutOfMemory}!void {
    const query_marker = std.mem.findScalar(u8, text, '?') orelse {
        out.writer.writeAll(text) catch return error.OutOfMemory;
        return;
    };
    out.writer.writeAll(text[0 .. query_marker + 1]) catch return error.OutOfMemory;

    const query_end = std.mem.findScalarPos(u8, text, query_marker + 1, '#') orelse text.len;
    var segment_start = query_marker + 1;
    while (segment_start < query_end) {
        const segment_end = std.mem.findScalarPos(u8, text[0..query_end], segment_start, '&') orelse query_end;
        const equals = std.mem.findScalarPos(u8, text[0..segment_end], segment_start, '=') orelse segment_end;
        out.writer.writeAll(text[segment_start..equals]) catch return error.OutOfMemory;
        if (equals < segment_end) {
            out.writer.writeByte('=') catch return error.OutOfMemory;
            if (sensitiveUrlQueryKey(text[segment_start..equals])) {
                out.writer.writeAll(redacted_marker) catch return error.OutOfMemory;
            } else {
                out.writer.writeAll(text[equals + 1 .. segment_end]) catch return error.OutOfMemory;
            }
        }
        if (segment_end < query_end) out.writer.writeByte('&') catch return error.OutOfMemory;
        segment_start = segment_end + 1;
    }
    out.writer.writeAll(text[query_end..]) catch return error.OutOfMemory;
}

pub fn sanitizeAssistantText(text: []const u8) []const u8 {
    var trimmed = std.mem.trim(u8, text, " \r\n\t");
    if (trimmed.len == 0) return trimmed;

    const first_break = std.mem.findScalar(u8, trimmed, '\n') orelse return trimmed;
    const first_line = std.mem.trim(u8, trimmed[0..first_break], " \r\n\t");

    const is_intro = containsIgnoreCase(first_line, "i'm fx") or
        containsIgnoreCase(first_line, "i am fx") or
        containsIgnoreCase(first_line, "local coding assistant");
    if (!is_intro) return trimmed;

    trimmed = std.mem.trimStart(u8, trimmed[first_break + 1 ..], " \r\n\t");
    return trimmed;
}

const SecretSpan = struct {
    prefix_end: usize,
    value_len: usize,
    kind: []const u8,
    quote: ?u8 = null,
};

const TerminalSafeToken = struct {
    source_len: usize,
    bytes: []const u8,
};

const EscapedCodepoints = enum { non_printing, controls };

fn terminalSafeToken(raw: []const u8, index: usize, buf: *[12]u8) TerminalSafeToken {
    return escapedToken(raw, index, buf, .non_printing);
}

fn escapedToken(
    raw: []const u8,
    index: usize,
    buf: *[12]u8,
    comptime codepoints: EscapedCodepoints,
) TerminalSafeToken {
    const byte = raw[index];
    if (byte < 0x20 or byte == 0x7f) {
        return .{ .source_len = 1, .bytes = writeByteEscape(buf, byte) };
    }
    if (byte < 0x80) {
        return .{ .source_len = 1, .bytes = raw[index .. index + 1] };
    }

    const sequence_len = std.unicode.utf8ByteSequenceLength(byte) catch {
        return .{ .source_len = 1, .bytes = writeByteEscape(buf, byte) };
    };
    if (index + sequence_len > raw.len) {
        return .{ .source_len = 1, .bytes = writeByteEscape(buf, byte) };
    }

    const sequence = raw[index .. index + sequence_len];
    const codepoint = display_width.decodeUtf8Sequence(sequence) catch {
        return .{ .source_len = 1, .bytes = writeByteEscape(buf, byte) };
    };
    const escape = switch (codepoints) {
        .non_printing => isNonPrintingCodepoint(codepoint),
        .controls => codepoint >= 0x80 and codepoint <= 0x9f,
    };
    if (escape) {
        return .{ .source_len = sequence_len, .bytes = writeCodepointEscape(buf, codepoint) };
    }
    return .{ .source_len = sequence_len, .bytes = sequence };
}

fn writeTerminalSafeToken(writer: *std.Io.Writer, raw: []const u8, index: usize) !void {
    var token_buf: [12]u8 = undefined;
    const token = terminalSafeToken(raw, index, &token_buf);
    try writer.writeAll(token.bytes);
}

fn writeByteEscape(buf: *[12]u8, byte: u8) []const u8 {
    buf[0] = '\\';
    buf[1] = 'x';
    const end = 2 + std.fmt.printInt(
        buf[2..],
        byte,
        16,
        .lower,
        .{ .width = 2, .fill = '0' },
    );
    return buf[0..end];
}

fn writeCodepointEscape(buf: *[12]u8, codepoint: u21) []const u8 {
    buf[0] = '\\';
    buf[1] = 'u';
    buf[2] = '{';
    const digit_end = 3 + std.fmt.printInt(
        buf[3 .. buf.len - 1],
        codepoint,
        16,
        .lower,
        .{ .width = 4, .fill = '0' },
    );
    buf[digit_end] = '}';
    return buf[0 .. digit_end + 1];
}

fn isNonPrintingCodepoint(codepoint: u21) bool {
    return (codepoint >= 0x80 and codepoint <= 0x9f) or
        (codepoint >= 0x200b and codepoint <= 0x200f) or
        (codepoint >= 0x2028 and codepoint <= 0x202e) or
        (codepoint >= 0x2060 and codepoint <= 0x206f) or
        codepoint == 0xfeff;
}

const secret_prefixes = [_][]const u8{
    "OPENAI_API_KEY=",
    "ANTHROPIC_API_KEY=",
    "AI_GATEWAY_API_KEY=",
    "VERCEL_OIDC_TOKEN=",
    "GITHUB_TOKEN=",
    "AWS_SECRET_ACCESS_KEY=",
    "DATABASE_URL=",
    "SECRET_KEY=",
    "API_KEY=",
    "TOKEN=",
    "PASSWORD=",
    "PRIVATE_KEY=",
};

fn findSecretSpan(text: []const u8, start: usize) ?SecretSpan {
    if (matchesBasicAuthUrl(text, start)) |span| return span;
    if (matchesAwsAccessKey(text, start)) |span| return span;
    if (matchesSensitiveAssignment(text, start)) |span| return span;
    for (secret_prefixes) |prefix| {
        if ((start == 0 or !isAssignmentKeyChar(text[start - 1])) and
            start + prefix.len < text.len and
            eqlIgnoreCase(text[start .. start + prefix.len], prefix))
        {
            const value_start = start + prefix.len;
            if (secretAssignmentValueSpan(text, start, value_start)) |value| {
                return .{ .prefix_end = value.prefix_end, .value_len = value.value_len, .kind = "assignment", .quote = value.quote };
            }
        }
    }
    if (start + 3 < text.len) {
        if (matchesInlineKey(text, start)) |span| return span;
    }
    return null;
}

const inline_key_prefixes = [_][]const u8{ "sk-", "sk_live_", "pk_live_", "github_pat_", "xoxb-", "xoxp-" };
const github_token_prefixes = [_][]const u8{ "ghp_", "gho_", "ghu_", "ghs_", "ghr_" };
const aws_key_prefixes = [_][]const u8{ "AKIA", "ASIA", "AIDA", "AGPA", "AROA", "ANPA" };

fn matchesInlineKey(text: []const u8, start: usize) ?SecretSpan {
    if (start > 0 and isTokenChar(text[start - 1])) return null;
    const prefixes = inline_key_prefixes ++ [_][]const u8{"Bearer "};
    for (prefixes) |prefix| {
        if (start + prefix.len < text.len and std.mem.startsWith(u8, text[start..], prefix)) {
            var end = start + prefix.len;
            while (end < text.len and isTokenChar(text[end])) : (end += 1) {}
            const total = end - start;
            if (total >= 16) return .{ .prefix_end = start, .value_len = total, .kind = "token" };
        }
    }
    if (matchesGithubToken(text, start)) |span| return span;
    return null;
}

fn matchesGithubToken(text: []const u8, start: usize) ?SecretSpan {
    if (start + 40 > text.len) return null;
    var found = false;
    for (github_token_prefixes) |prefix| {
        if (std.mem.startsWith(u8, text[start..], prefix)) {
            found = true;
            break;
        }
    }
    if (!found) return null;
    var end = start + 4;
    while (end < text.len and isTokenChar(text[end])) : (end += 1) {}
    if (end - (start + 4) < 36) return null;
    return .{ .prefix_end = start, .value_len = end - start, .kind = "github_token" };
}

fn matchesAwsAccessKey(text: []const u8, start: usize) ?SecretSpan {
    for (aws_key_prefixes) |prefix| {
        if (start + 20 > text.len or !std.mem.startsWith(u8, text[start..], prefix)) continue;
        const candidate = text[start .. start + 20];
        for (candidate) |c| {
            if (!(std.ascii.isUpper(c) or std.ascii.isDigit(c))) return null;
        }
        if (start > 0 and isTokenChar(text[start - 1])) return null;
        if (start + 20 < text.len and isTokenChar(text[start + 20])) return null;
        return .{ .prefix_end = start, .value_len = 20, .kind = "aws_access_key" };
    }
    return null;
}

fn matchesBasicAuthUrl(text: []const u8, start: usize) ?SecretSpan {
    const prefix = "https://";
    if (!std.mem.startsWith(u8, text[start..], prefix)) return null;
    const credential_start = start + prefix.len;
    var i = credential_start;
    var colon: ?usize = null;
    while (i < text.len and text[i] != '\n' and text[i] != '\r' and !std.ascii.isWhitespace(text[i])) : (i += 1) {
        if (text[i] == '/' or text[i] == '?' or text[i] == '#') return null;
        if (text[i] == ':' and colon == null) colon = i;
        if (text[i] == '@') {
            if (colon != null and i > credential_start) {
                return .{ .prefix_end = credential_start, .value_len = i - credential_start, .kind = "url_credentials" };
            }
            return null;
        }
    }
    return null;
}

fn matchesSensitiveAssignment(text: []const u8, start: usize) ?SecretSpan {
    if (start > 0 and isAssignmentKeyChar(text[start - 1])) return null;
    if (!isAssignmentKeyChar(text[start])) return null;

    var eq = start;
    while (eq < text.len and isAssignmentKeyChar(text[eq])) : (eq += 1) {}
    if (eq == start or eq >= text.len or text[eq] != '=') return null;
    const key = text[start..eq];
    if (!sensitiveAssignmentKey(key)) return null;

    const value_start = eq + 1;
    if (secretAssignmentValueSpan(text, start, value_start)) |value| {
        return .{ .prefix_end = value.prefix_end, .value_len = value.value_len, .kind = "assignment", .quote = value.quote };
    }
    return null;
}

const AssignmentValueSpan = struct {
    prefix_end: usize,
    value_len: usize,
    quote: ?u8 = null,
};

fn secretAssignmentValueSpan(
    text: []const u8,
    assignment_start: usize,
    value_start: usize,
) ?AssignmentValueSpan {
    const value = assignmentValueSpan(text, assignment_start, value_start) orelse return null;
    if (isPureSymbolicAssignment(text, assignment_start, value_start, value)) return null;
    return value;
}

fn isPureSymbolicAssignment(
    text: []const u8,
    assignment_start: usize,
    value_start: usize,
    value: AssignmentValueSpan,
) bool {
    if (text[value_start] == '\'') return false;
    if (!isPureShellVariableReference(
        text[value.prefix_end .. value.prefix_end + value.value_len],
    )) return false;
    const value_end = value.prefix_end + value.value_len;
    const outer_double_quoted = assignment_start > 0 and
        text[assignment_start - 1] == '"';
    if (text[value_start] != '"' and !outer_double_quoted) {
        return value_end == text.len or isShellWordBoundary(text, value_end);
    }

    const closing_quote = value_end;
    if (closing_quote >= text.len or text[closing_quote] != '"') return false;
    const next = closing_quote + 1;
    return next == text.len or isShellWordBoundary(text, next);
}

fn isShellWordBoundary(text: []const u8, index: usize) bool {
    return switch (text[index]) {
        ' ', '\t', '\n', ';', '&', '|', ')' => true,
        '<', '>' => index + 1 == text.len or text[index + 1] != '(',
        else => false,
    };
}

fn isPureShellVariableReference(value: []const u8) bool {
    if (value.len < 2 or value[0] != '$') return false;
    if (value[1] == '{') {
        if (value.len < 4 or value[value.len - 1] != '}') return false;
        return isShellVariableName(value[2 .. value.len - 1]);
    }
    return isShellVariableName(value[1..]);
}

fn isShellVariableName(value: []const u8) bool {
    if (value.len == 0 or !(std.ascii.isAlphabetic(value[0]) or value[0] == '_')) {
        return false;
    }
    for (value[1..]) |byte| {
        if (!(std.ascii.isAlphanumeric(byte) or byte == '_')) return false;
    }
    return true;
}

fn assignmentValueSpan(
    text: []const u8,
    assignment_start: usize,
    value_start: usize,
) ?AssignmentValueSpan {
    if (value_start >= text.len) return null;

    if (text[value_start] == '"' or text[value_start] == '\'') {
        const quote = text[value_start];
        const content_start = value_start + 1;
        var end = content_start;
        while (end < text.len and text[end] != '\n' and text[end] != '\r' and text[end] != quote) : (end += 1) {}
        const value_len = end - content_start;
        if (value_len >= 1) return .{ .prefix_end = content_start, .value_len = value_len, .quote = quote };
        return null;
    }

    if (assignment_start > 0 and text[assignment_start - 1] == '"') {
        var end = value_start;
        while (end < text.len and text[end] != '\n' and text[end] != '\r' and
            text[end] != '"') : (end += 1)
        {}
        const value_len = end - value_start;
        if (value_len >= 1) return .{ .prefix_end = value_start, .value_len = value_len, .quote = '"' };
        return null;
    }

    var end = value_start;
    while (end < text.len and text[end] != '\n' and text[end] != '\r' and !std.ascii.isWhitespace(text[end]) and text[end] != '"' and text[end] != '\'') : (end += 1) {}
    if (end == value_start) return null;
    return .{ .prefix_end = value_start, .value_len = end - value_start };
}

fn beforeQuoteEscape(text: []const u8, start: usize, end: usize) usize {
    if (end >= text.len or text[end] != '"') return end;
    var at = end;
    while (at > start and text[at - 1] == '\\') at -= 1;
    return if ((end - at) % 2 == 1) end - 1 else end;
}

fn sensitiveAssignmentKey(key: []const u8) bool {
    const exact = [_][]const u8{
        "password",
        "passwd",
        "api_key",
        "apikey",
        "secret",
        "token",
        "private_key",
        "access_key",
    };
    for (exact) |needle| {
        if (eqlIgnoreCase(key, needle)) return true;
    }
    return containsIgnoreCase(key, "password") or
        containsIgnoreCase(key, "api_key") or
        containsIgnoreCase(key, "apikey") or
        containsIgnoreCase(key, "secret") or
        containsIgnoreCase(key, "token") or
        containsIgnoreCase(key, "private_key") or
        containsIgnoreCase(key, "access_key");
}

fn sensitiveUrlQueryKey(key: []const u8) bool {
    if (percentDecodedEqlIgnoreCase(key, "sig")) return true;
    const needles = [_][]const u8{
        "password",
        "passwd",
        "token",
        "api_key",
        "apikey",
        "secret",
        "authorization",
        "cookie",
        "signature",
        "credential",
        "access_key",
        "private_key",
    };
    for (needles) |needle| {
        if (percentDecodedContainsIgnoreCase(key, needle)) return true;
    }
    return false;
}

fn percentDecodedEqlIgnoreCase(text: []const u8, expected: []const u8) bool {
    var text_index: usize = 0;
    for (expected) |expected_byte| {
        const byte = nextPercentDecodedByte(text, &text_index) orelse return false;
        if (std.ascii.toLower(byte) != std.ascii.toLower(expected_byte)) return false;
    }
    return text_index == text.len;
}

fn percentDecodedContainsIgnoreCase(text: []const u8, needle: []const u8) bool {
    var start: usize = 0;
    while (start < text.len) : (start += 1) {
        var text_index = start;
        var needle_index: usize = 0;
        while (needle_index < needle.len) : (needle_index += 1) {
            const char = nextPercentDecodedByte(text, &text_index) orelse break;
            if (std.ascii.toLower(char) != std.ascii.toLower(needle[needle_index])) break;
        } else return true;
    }
    return false;
}

fn nextPercentDecodedByte(text: []const u8, index: *usize) ?u8 {
    if (index.* >= text.len) return null;
    if (text[index.*] == '%' and index.* + 2 < text.len) {
        const high = std.fmt.charToDigit(text[index.* + 1], 16) catch null;
        const low = std.fmt.charToDigit(text[index.* + 2], 16) catch null;
        if (high != null and low != null) {
            index.* += 3;
            return @intCast(high.? * 16 + low.?);
        }
    }
    defer index.* += 1;
    return text[index.*];
}

fn firstDelimiter(text: []const u8, start: usize, delimiters: []const u8) usize {
    var index = start;
    while (index < text.len) : (index += 1) {
        if (std.mem.findScalar(u8, delimiters, text[index]) != null) return index;
    }
    return text.len;
}

fn isAssignmentKeyChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

fn isTokenChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.';
}

fn eqlIgnoreCase(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |ca, cb| {
        if (std.ascii.toLower(ca) != std.ascii.toLower(cb)) return false;
    }
    return true;
}

test "containsIgnoreCase handles empty needles and oversized needles" {
    try std.testing.expect(containsIgnoreCase("Haystack", ""));
    try std.testing.expect(!containsIgnoreCase("short", "longer needle"));
    try std.testing.expect(containsIgnoreCase("Local Coding Assistant", "coding"));
}

test "isModelSafeText rejects nul bytes and invalid utf-8" {
    try std.testing.expect(isModelSafeText("hello"));
    try std.testing.expect(!isModelSafeText("hello\x00world"));
    try std.testing.expect(!isModelSafeText("\xff"));
}

test "incompleteUtf8Tail counts the bytes of a sequence the buffer cut short" {
    const cases = [_]struct { bytes: []const u8, tail: usize }{
        .{ .bytes = "", .tail = 0 },
        .{ .bytes = "plain", .tail = 0 },
        .{ .bytes = "a\xd0", .tail = 1 },
        .{ .bytes = "a\xd0\xaf", .tail = 0 },
        .{ .bytes = "a\xe2", .tail = 1 },
        .{ .bytes = "a\xe2\x82", .tail = 2 },
        .{ .bytes = "a\xe2\x82\xac", .tail = 0 },
        .{ .bytes = "a\xf0", .tail = 1 },
        .{ .bytes = "a\xf0\x9f", .tail = 2 },
        .{ .bytes = "a\xf0\x9f\x98", .tail = 3 },
        .{ .bytes = "a\xf0\x9f\x98\x80", .tail = 0 },
        .{ .bytes = "a\xff", .tail = 0 },
        .{ .bytes = "a\xf8\x80", .tail = 0 },
        .{ .bytes = "\x9f", .tail = 0 },
        .{ .bytes = "\x9f\x9f\x9f", .tail = 0 },
        .{ .bytes = "a\xf0\x9f\x9f\x9f", .tail = 0 },
        .{ .bytes = "\xf0\x9f\x98\x80\xd0", .tail = 1 },
    };
    for (cases) |case| try std.testing.expectEqual(case.tail, incompleteUtf8Tail(case.bytes));
}

test "incompleteUtf8Tail agrees with every cut of every character width" {
    const characters = [_][]const u8{ "\xd0\xaf", "\xe2\x82\xac", "\xf0\x9f\x98\x80" };
    for (characters) |character| {
        for (1..character.len + 1) |cut| {
            var buffer: [1 + 4]u8 = undefined;
            buffer[0] = 'a';
            @memcpy(buffer[1..][0..cut], character[0..cut]);
            const expected = if (cut == character.len) 0 else cut;
            try std.testing.expectEqual(expected, incompleteUtf8Tail(buffer[0 .. 1 + cut]));
        }
    }
}

test "sanitizeModelText returns replacement text for unsafe input" {
    const alloc = std.testing.allocator;

    const safe = try sanitizeModelText(alloc, "plain text");
    try std.testing.expectEqualStrings("plain text", safe);

    const unsafe = try sanitizeModelText(alloc, "bad\xff");
    defer alloc.free(unsafe);
    try std.testing.expectEqualStrings("binary or non-utf8 tool output omitted (4 bytes)", unsafe);
}

test "maskSecrets masks env-style secrets" {
    const alloc = std.testing.allocator;
    const input = "AI_GATEWAY_API_KEY=abcdefghijklmnop end";

    const masked = try maskSecrets(alloc, input);
    defer if (masked.ptr != input.ptr) alloc.free(masked);

    try std.testing.expectEqualStrings("AI_GATEWAY_API_KEY=[redacted] end", masked);
}

test "maskSecrets masks quoted sensitive assignments" {
    const alloc = std.testing.allocator;
    const input =
        "API_KEY=\"double-secret\"\n" ++
        "PASSWORD='single-secret'\n" ++
        "ACCESS_TOKEN=\"access-secret\"";

    const masked = try maskSecrets(alloc, input);
    defer if (masked.ptr != input.ptr) alloc.free(masked);

    try std.testing.expectEqualStrings(
        "API_KEY=\"[redacted]\"\n" ++
            "PASSWORD='[redacted]'\n" ++
            "ACCESS_TOKEN=\"[redacted]\"",
        masked,
    );
    try std.testing.expect(std.mem.find(u8, masked, "double-secret") == null);
    try std.testing.expect(std.mem.find(u8, masked, "single-secret") == null);
    try std.testing.expect(std.mem.find(u8, masked, "access-secret") == null);
}

test "maskSecrets preserves pure symbolic sensitive assignments" {
    const alloc = std.testing.allocator;
    const input =
        "AI_GATEWAY_API_KEY=\"$key\"\n" ++
        "sandbox -e \"AI_GATEWAY_API_KEY=$key\" \"$@\"\n" ++
        "GITHUB_TOKEN=$token\n" ++
        "DATABASE_URL=\"${database_url}\"\n" ++
        "TOKEN=\"$token\"; run-next\n" ++
        "PASSWORD=\"$password\"\tcheck-next\n" ++
        "ACCESS_TOKEN=\"$token\">token.out\n" ++
        "SECRET_KEY=\"$key\")";

    const masked = try maskSecrets(alloc, input);
    defer if (masked.ptr != input.ptr) alloc.free(masked);

    try std.testing.expectEqualStrings(input, masked);
}

test "maskSecrets masks compound or literal sensitive assignments" {
    const alloc = std.testing.allocator;
    const input =
        "AI_GATEWAY_API_KEY=\"literal-value\"\n" ++
        "sandbox -e \"AI_GATEWAY_API_KEY=literal-value\"\n" ++
        "sandbox -e \"AI_GATEWAY_API_KEY=$key literal-suffix\"\n" ++
        "sandbox -e \"GITHUB_TOKEN=$token;literal-suffix\"\n" ++
        "sandbox -e \"ACCESS_TOKEN=$token>token.out\"\n" ++
        "sandbox -e \"SECRET_KEY=$key$tail\"\n" ++
        "sandbox -e \"GITHUB_TOKEN=$token-suffix\"\n" ++
        "sandbox -e \"API_KEY=$(load-key)\"\n" ++
        "GITHUB_TOKEN=\"$token-suffix\"\n" ++
        "DATABASE_URL=\"${database_url:-fallback}\"\n" ++
        "API_KEY=\"$(load-key)\"\n" ++
        "VERCEL_OIDC_TOKEN=\"$token\"literal-suffix\n" ++
        "OPENAI_API_KEY=$key\"literal-suffix\"\n" ++
        "PASSWORD=\"$password\"\x0bliteral-suffix\n" ++
        "ACCESS_TOKEN=\"$token\"\x0cliteral-suffix\n" ++
        "SECRET=\"$secret\"\rliteral-suffix\n" ++
        "AI_GATEWAY_API_KEY=\"$key\"(literal-suffix)\n" ++
        "GITHUB_TOKEN=\"$token\"<(literal-suffix)\n" ++
        "ACCESS_TOKEN=\"$token\">(literal-suffix)\n" ++
        "SECRET_KEY=\"$key";

    const masked = try maskSecrets(alloc, input);
    defer if (masked.ptr != input.ptr) alloc.free(masked);

    try std.testing.expectEqualStrings(
        "AI_GATEWAY_API_KEY=\"[redacted]\"\n" ++
            "sandbox -e \"AI_GATEWAY_API_KEY=[redacted]\"\n" ++
            "sandbox -e \"AI_GATEWAY_API_KEY=[redacted]\"\n" ++
            "sandbox -e \"GITHUB_TOKEN=[redacted]\"\n" ++
            "sandbox -e \"ACCESS_TOKEN=[redacted]\"\n" ++
            "sandbox -e \"SECRET_KEY=[redacted]\"\n" ++
            "sandbox -e \"GITHUB_TOKEN=[redacted]\"\n" ++
            "sandbox -e \"API_KEY=[redacted]\"\n" ++
            "GITHUB_TOKEN=\"[redacted]\"\n" ++
            "DATABASE_URL=\"[redacted]\"\n" ++
            "API_KEY=\"[redacted]\"\n" ++
            "VERCEL_OIDC_TOKEN=\"[redacted]\"literal-suffix\n" ++
            "OPENAI_API_KEY=[redacted]\"literal-suffix\"\n" ++
            "PASSWORD=\"[redacted]\"\x0bliteral-suffix\n" ++
            "ACCESS_TOKEN=\"[redacted]\"\x0cliteral-suffix\n" ++
            "SECRET=\"[redacted]\"\rliteral-suffix\n" ++
            "AI_GATEWAY_API_KEY=\"[redacted]\"(literal-suffix)\n" ++
            "GITHUB_TOKEN=\"[redacted]\"<(literal-suffix)\n" ++
            "ACCESS_TOKEN=\"[redacted]\">(literal-suffix)\n" ++
            "SECRET_KEY=\"[redacted]",
        masked,
    );
}

test "maskSecrets preserves non-sensitive quoted assignments" {
    const alloc = std.testing.allocator;
    const input = "PROJECT_NAME=\"secret-service\"\nGREETING='hello world'";

    const masked = try maskSecrets(alloc, input);
    defer if (masked.ptr != input.ptr) alloc.free(masked);

    try std.testing.expectEqualStrings(input, masked);
}

test "maskSecrets masks inline tokens" {
    const alloc = std.testing.allocator;
    const input = "token sk-abcdefghijklmnop now";

    const masked = try maskSecrets(alloc, input);
    defer if (masked.ptr != input.ptr) alloc.free(masked);

    try std.testing.expectEqualStrings("token [redacted] now", masked);
}

test "maskSecrets preserves inline-key substrings inside ordinary tokens" {
    const alloc = std.testing.allocator;
    const input = "printf output > ask-turn-default-auto.txt";

    const masked = try maskSecrets(alloc, input);
    defer if (masked.ptr != input.ptr) alloc.free(masked);

    try std.testing.expectEqualStrings(input, masked);
}

test "maskSecrets masks expanded model-facing secret patterns" {
    const alloc = std.testing.allocator;
    const input =
        "aws=AKIA0123456789ABCDEF\n" ++
        "github=ghs_abcdefghijklmnopqrstuvwxyz0123456789AB\n" ++
        "url=https://user:token@example.com/path\n" ++
        "password=hunter2\n" ++
        "CUSTOM_API_KEY=abc123";

    const masked = try maskSecrets(alloc, input);
    defer if (masked.ptr != input.ptr) alloc.free(masked);

    try std.testing.expectEqualStrings(
        "aws=[redacted]\n" ++
            "github=[redacted]\n" ++
            "url=https://[redacted]@example.com/path\n" ++
            "password=[redacted]\n" ++
            "CUSTOM_API_KEY=[redacted]",
        masked,
    );
    try std.testing.expect(std.mem.find(u8, masked, "AKIA0123456789ABCDEF") == null);
}

test "secretSafePrefixLen keeps text that fits or a cut between words" {
    const text = "alpha beta gamma";
    try std.testing.expectEqual(text.len, secretSafePrefixLen(text, text.len));
    try std.testing.expectEqual(text.len, secretSafePrefixLen(text, text.len + 8));

    try std.testing.expectEqual(@as(usize, 11), secretSafePrefixLen(text, 11));

    try std.testing.expectEqual(@as(usize, 6), secretSafePrefixLen("alpha beta", 7));
}

test "secretSafePrefixLen never keeps part of a key or token the cut splits" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const cases = [_]struct {
        value: []const u8,
        secret_start: usize,
        probe: []const u8,
    }{
        .{
            .value = "export KEY_ID " ++ "ghp_" ++ repeat("A", 36),
            .secret_start = "export KEY_ID ".len,
            .probe = "AAAAAA",
        },
        .{
            .value = "export KEY_ID " ++ "sk-proj-" ++ repeat("b", 40),
            .secret_start = "export KEY_ID ".len,
            .probe = "bbbbbb",
        },
        .{
            .value = "export KEY_ID " ++ "AKIA" ++ repeat("Q", 16),
            .secret_start = "export KEY_ID ".len,
            .probe = "QQQQQQ",
        },
        .{
            .value = "export KEY_ID " ++ "xoxb-" ++ repeat("1", 30),
            .secret_start = "export KEY_ID ".len,
            .probe = "111111",
        },
        .{
            .value = "run curl -H \"Authorization: " ++ "Bearer " ++ repeat("t", 40),
            .secret_start = "run curl -H \"Authorization: ".len,
            .probe = "tttttt",
        },
    };

    for (cases) |case| {
        for (case.secret_start..case.value.len) |cut| {
            const kept = case.value[0..secretSafePrefixLen(case.value, cut)];
            try std.testing.expect(std.mem.startsWith(u8, case.value, kept));
            const masked = try maskSecrets(arena, kept);
            try std.testing.expect(std.mem.find(u8, masked, case.probe) == null);
        }
        _ = arena_state.reset(.retain_capacity);
    }
}

test "secretSafePrefixLen leaves out a URL whose credential the cut splits" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const value = "clone https://admin:P\u{e4}ss1234@example.com/repo now";
    const credential_start = "clone https://".len;
    const at = std.mem.findScalar(u8, value, '@').?;

    for (credential_start..at) |cut| {
        if ((value[cut] & 0xc0) == 0x80) continue;
        try std.testing.expectEqualStrings("clone ", value[0..secretSafePrefixLen(value, cut)]);
    }

    const kept = value[0..secretSafePrefixLen(value, at + 4)];
    const masked = try maskSecrets(arena, kept);
    try std.testing.expect(std.mem.find(u8, masked, "admin:P") == null);
}

test "secretSafePrefixLen keeps CJK text before a cut and minified JSON up to a delimiter" {
    try std.testing.expectEqual(
        @as(usize, 6),
        secretSafePrefixLen("\u{4e2d}\u{6587}\u{4e2d}\u{6587}", 7),
    );

    const value = "{\"a\":\"xyz\",\"b\":\"" ++ "ghp_" ++ repeat("A", 36) ++ "\"}";
    const token_start = "{\"a\":\"xyz\",\"b\":\"".len;
    const kept = value[0..secretSafePrefixLen(value, token_start + 10)];
    try std.testing.expect(std.mem.endsWith(u8, kept, "\"b\":\""));
}

test "secretSafePrefixLen keeps a long run but not a token that starts near its cut" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try std.testing.expectEqual(@as(usize, 1200), secretSafePrefixLen(repeat("a", 2200), 1200));

    const near = repeat("x", 600) ++ "ghp_" ++ repeat("A", 36) ++ " end";
    var cut: usize = 601;
    while (cut <= 639) : (cut += 1) {
        const kept = secretSafePrefixLen(near, cut);
        if (cut >= 600 + "ghp_".len) {
            try std.testing.expectEqual(@as(usize, 600), kept);
        } else {
            try std.testing.expectEqual(cut, kept);
        }
    }

    const long = repeat("x", 600) ++ " ghp_" ++ repeat("A", 36) ++ repeat("y", 600);
    const long_cut = 600 + " ghp_".len + 36 + 520;
    try std.testing.expectEqual(long_cut, secretSafePrefixLen(long, long_cut));
    const masked = try maskSecrets(arena, long[0..long_cut]);
    try std.testing.expect(std.mem.find(u8, masked, "[redacted]") != null);
    try std.testing.expect(std.mem.find(u8, masked, "AAAAAA") == null);
}

test "secretSafeSuffixStart skips the rest of a split token or a URL credential" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const token_value = "start " ++ "ghp_" ++ repeat("A", 36) ++ " end";
    const token_start = "start ".len;
    const token_end_space = std.mem.findScalarLast(u8, token_value, ' ').?;
    const token_end_start = token_end_space + 1;

    try std.testing.expectEqual(@as(usize, 0), secretSafeSuffixStart(token_value, 0));
    try std.testing.expectEqual(token_start, secretSafeSuffixStart(token_value, token_start));
    try std.testing.expectEqual(token_end_start, secretSafeSuffixStart(token_value, token_end_start));
    for (token_start + "ghp_".len..token_start + "ghp_".len + 36) |start| {
        try std.testing.expectEqual(token_end_space, secretSafeSuffixStart(token_value, start));
    }

    const url_value = "go https://admin:P\u{e4}ss1234@example.com/x end";
    const credential_start = "go https://".len;
    const at = std.mem.findScalar(u8, url_value, '@').?;
    for (credential_start..at) |start| {
        if ((url_value[start] & 0xc0) == 0x80) continue;
        const result = secretSafeSuffixStart(url_value, start);
        try std.testing.expect(result >= at + 1);
        const masked = try maskSecrets(arena, url_value[result..]);
        try std.testing.expect(std.mem.find(u8, masked, "admin") == null);
        try std.testing.expect(std.mem.find(u8, masked, "ss1234") == null);
    }

    const bearer_value = "curl -H \"Authorization: Bearer " ++ repeat("t", 40) ++ "\" end";
    const bearer_start = std.mem.find(u8, bearer_value, "Bearer ").?;
    for (bearer_start + "B".len..bearer_start + "Bearer t".len) |start| {
        const masked = try maskSecrets(arena, bearer_value[secretSafeSuffixStart(bearer_value, start)..]);
        try std.testing.expect(std.mem.find(u8, masked, "tttttt") == null);
    }

    const assignment = "set AWS_SECRET_ACCESS_KEY=wJalr/XUtnF+EMIK7=MDENG end";
    const value_start = std.mem.findScalar(u8, assignment, '=').? + 1;
    const end_space = std.mem.findScalarLast(u8, assignment, ' ').?;
    for (value_start..end_space) |start| {
        try std.testing.expectEqual(end_space, secretSafeSuffixStart(assignment, start));
    }

    const quoted = "run PASSWORD=\"hunter2 topsecretvalue\" next";
    const key_start = std.mem.find(u8, quoted, "PASSWORD").?;
    const closing_quote = std.mem.findScalarLast(u8, quoted, '"').?;
    var start = key_start;
    while (start <= closing_quote) : (start += 1) {
        const masked = try maskSecrets(arena, quoted[secretSafeSuffixStart(quoted, start)..]);
        try std.testing.expect(std.mem.find(u8, masked, "hunter2") == null);
        try std.testing.expect(std.mem.find(u8, masked, "topsecret") == null);
        try std.testing.expect(std.mem.find(u8, masked, "secretvalue") == null);
    }

    const long_quoted = "run export GCP_SECRET='" ++ repeat("MIIEvQ key part ", 150) ++ "' && gcloud auth; exit 1";
    var long_start: usize = 1100;
    while (long_start < long_quoted.len) : (long_start += 97) {
        const masked = try maskSecrets(arena, long_quoted[secretSafeSuffixStart(long_quoted, long_start)..]);
        try std.testing.expect(std.mem.find(u8, masked, "MIIEvQ") == null);
    }

    var capped: std.Io.Writer.Allocating = .init(arena);
    try capped.writer.writeAll("export APP_SECRET=\"");
    for (0..20) |index| try capped.writer.print("x{d}_token=v ", .{index});
    try capped.writer.writeAll(repeat("hidden part of the value ", 70));
    try capped.writer.writeAll("\" && run");
    const capped_value = capped.written();
    long_start = 1100;
    while (long_start < capped_value.len) : (long_start += 61) {
        const masked = try maskSecrets(arena, capped_value[secretSafeSuffixStart(capped_value, long_start)..]);
        try std.testing.expect(std.mem.find(u8, masked, "hidden") == null);
    }

    var database: std.Io.Writer.Allocating = .init(arena);
    try database.writer.writeAll("export DATABASE_URL=\"postgres://u:p@h/db?options=dbsecret ");
    try database.writer.writeAll(repeat("part of the value ", 70));
    try database.writer.writeAll("\" && run");
    const database_value = database.written();
    long_start = 1100;
    while (long_start < database_value.len) : (long_start += 61) {
        const masked = try maskSecrets(arena, database_value[secretSafeSuffixStart(database_value, long_start)..]);
        try std.testing.expect(std.mem.find(u8, masked, "dbsecret") == null);
    }
}

test "secretSafeSuffixStart skips many adjacent secrets without a deep stack" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const plain = "K=\"a b\" ";
    const plain_value = try arena.alloc(u8, plain.len * 20000 + "end".len);
    var index: usize = 0;
    while (index < 20000) : (index += 1) @memcpy(plain_value[index * plain.len ..][0..plain.len], plain);
    @memcpy(plain_value[plain.len * 20000 ..], "end");
    try std.testing.expectEqual(@as(usize, "K=\"".len), secretSafeSuffixStart(plain_value, "K=\"".len));

    const repeat_text = "PASSWORD=\"a b\" ";
    const value = try arena.alloc(u8, repeat_text.len * 20000 + "end".len);
    index = 0;
    while (index < 20000) : (index += 1) @memcpy(value[index * repeat_text.len ..][0..repeat_text.len], repeat_text);
    @memcpy(value[repeat_text.len * 20000 ..], "end");

    const tail_start = secretSafeSuffixStart(value, "PASSWORD=\"".len);
    try std.testing.expectEqual("PASSWORD=\"a b\"".len - 1, tail_start);
    const masked = try maskSecrets(arena, value[tail_start..]);
    try std.testing.expect(std.mem.find(u8, masked, "a b") == null);
}

test "secretSafeSuffixStart stays cheap on a line of many equals signs" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const equals = try arena.alloc(u8, 16000 + " end".len);
    @memset(equals[0..16000], '=');
    @memcpy(equals[16000..], " end");
    var back: usize = 1;
    while (back <= 4) : (back += 1) {
        try std.testing.expect(secretSafeSuffixStart(equals, 16000 - back) <= 16000);
    }

    const assignment = "TOKEN=a ";
    const repeated = try arena.alloc(u8, assignment.len * 3000 + "end".len);
    var index: usize = 0;
    while (index < 3000) : (index += 1) @memcpy(repeated[index * assignment.len ..][0..assignment.len], assignment);
    @memcpy(repeated[assignment.len * 3000 ..], "end");
    back = 1;
    while (back <= 4) : (back += 1) {
        _ = secretSafeSuffixStart(repeated, repeated.len - back);
    }
}

test "secretSafePrefixLen and secretSafeSuffixStart leave no part of a planted secret" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const planted = [_]struct {
        secret: []const u8,
        probes: []const []const u8,
    }{
        .{ .secret = "ghp_" ++ repeat("A", 36), .probes = &[_][]const u8{"AAAAAA"} },
        .{ .secret = "sk-proj-" ++ repeat("b", 40), .probes = &[_][]const u8{"bbbbbb"} },
        .{ .secret = "AKIA" ++ repeat("Q", 16), .probes = &[_][]const u8{"QQQQQQ"} },
        .{ .secret = "xoxb-" ++ repeat("1", 30), .probes = &[_][]const u8{"111111"} },
        .{ .secret = "Bearer " ++ repeat("t", 40), .probes = &[_][]const u8{"tttttt"} },
        .{
            .secret = "https://admin:P\u{e4}ss1234@example.com/repo",
            .probes = &[_][]const u8{ "admin:", "ss1234" },
        },
        .{
            .secret = "PASSWORD=\"hunter2 topsecretvalue\"",
            .probes = &[_][]const u8{ "hunter2", "topsecret" },
        },
        .{
            .secret = "GCP_SECRET='" ++ repeat("MIIEvQ key part ", 150) ++ "'",
            .probes = &[_][]const u8{"MIIEvQ"},
        },
        .{
            .secret = "APP_SECRET=\"x0_token=v x1_token=v x2_token=v x3_token=v x4_token=v x5_token=v x6_token=v x7_token=v x8_token=v x9_token=v x10_token=v x11_token=v x12_token=v x13_token=v x14_token=v x15_token=v x16_token=v x17_token=v x18_token=v x19_token=v " ++ repeat("hidden part of the value ", 70) ++ "\"",
            .probes = &[_][]const u8{"hidden"},
        },
        .{
            .secret = "DATABASE_URL=\"postgres://u:p@h/db?options=dbsecret " ++ repeat("part of the value ", 70) ++ "\"",
            .probes = &[_][]const u8{"dbsecret"},
        },
    };

    const filler = [_][]const u8{ "alpha", "run", "42", "{", "\"", ":", ",", " ", "\u{4e2d}", "x" };

    var prng = std.Random.DefaultPrng.init(0x5eed);
    const random = prng.random();

    var value_buf: [4 * 1024]u8 = undefined;
    var round: usize = 0;
    while (round < 2000) : (round += 1) {
        var len: usize = 0;
        for (0..random.intRangeAtMost(usize, 1, 6)) |_| {
            const word = filler[random.uintLessThan(usize, filler.len)];
            @memcpy(value_buf[len..][0..word.len], word);
            len += word.len;
        }
        const choice = planted[random.uintLessThan(usize, planted.len)];
        @memcpy(value_buf[len..][0..choice.secret.len], choice.secret);
        len += choice.secret.len;
        for (0..random.intRangeAtMost(usize, 1, 6)) |_| {
            const word = filler[random.uintLessThan(usize, filler.len)];
            @memcpy(value_buf[len..][0..word.len], word);
            len += word.len;
        }
        const value = value_buf[0..len];

        const masked_value = try maskSecrets(arena, value);
        var maskable = true;
        for (choice.probes) |probe| {
            if (std.mem.find(u8, masked_value, probe) != null) maskable = false;
        }
        if (!maskable) {
            _ = arena_state.reset(.retain_capacity);
            continue;
        }

        const cut = random.intRangeAtMost(usize, 1, value.len - 1);
        const kept = value[0..secretSafePrefixLen(value, cut)];

        var tail = random.intRangeAtMost(usize, 0, value.len);
        while (tail > 0 and tail < value.len and (value[tail] & 0xc0) == 0x80) tail -= 1;
        const rest = value[secretSafeSuffixStart(value, tail)..];

        const masked_kept = try maskSecrets(arena, kept);
        const masked_rest = try maskSecrets(arena, rest);
        for (choice.probes) |probe| {
            try std.testing.expect(std.mem.find(u8, masked_kept, probe) == null);
            try std.testing.expect(std.mem.find(u8, masked_rest, probe) == null);
        }
        _ = arena_state.reset(.retain_capacity);
    }
}

const cut_short_cases = [_]struct { text: []const u8, masked: []const u8 }{
    .{
        .text = "sent to keeper · deploy with ghp_AAAAAAAAAAAA...",
        .masked = "sent to keeper · deploy with [redacted]...",
    },
    .{
        .text = "curl -H \"Authorization: Bearer abc...",
        .masked = "curl -H \"Authorization: Bearer [redacted]...",
    },
    .{
        .text = "curl -H \"Authorization: Bearer abcdefgh...",
        .masked = "curl -H \"Authorization: [redacted]",
    },
    .{
        .text = "clone https://admin:P\u{e4}ss...",
        .masked = "clone https://[redacted]...",
    },
    .{ .text = "aws AKIA1234\u{2026} done", .masked = "aws [redacted]\u{2026} done" },
    .{
        .text = "key sk-proj-abc... and xoxb-12... end",
        .masked = "key [redacted]... and [redacted]... end",
    },
    .{ .text = "x ghp_AAAA........ y", .masked = "x [redacted]........ y" },
    .{ .text = "and so on...", .masked = "and so on..." },
    .{ .text = "see https://example.com/docs...", .masked = "see https://example.com/docs..." },
    .{ .text = "it costs 3.50...", .masked = "it costs 3.50..." },
    .{ .text = "ghp_ is a prefix", .masked = "ghp_ is a prefix" },
    .{ .text = "wait...", .masked = "wait..." },
    .{ .text = "", .masked = "" },
};

test "maskSecretsCutShort masks a secret a cut marker ends and leaves other text alone" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    for (cut_short_cases) |case| {
        try std.testing.expectEqualStrings(case.masked, try maskSecretsCutShort(arena, case.text));
    }

    const whole = try maskSecretsCutShort(arena, "t ghp_" ++ repeat("A", 36) ++ "...");
    try std.testing.expect(std.mem.find(u8, whole, "AAAAAA") == null);

    const dots = "a " ++ repeat(".", 20000);
    try std.testing.expectEqualStrings(dots, try maskSecretsCutShort(arena, dots));

    const long_a = try arena.alloc(u8, "a...".len * 50000);
    for (long_a, 0..) |*byte, index| byte.* = "a..."[index % "a...".len];
    const masked_a = try maskSecretsCutShort(arena, long_a);
    try std.testing.expect(std.mem.find(u8, masked_a, "[redacted]") == null);

    const long_partial = try arena.alloc(u8, "xsk-...".len * 30000);
    for (long_partial, 0..) |*byte, index| byte.* = "xsk-..."[index % "xsk-...".len];
    _ = try maskSecretsCutShort(arena, long_partial);
}

test "maskSecretsCutShortCollect matches maskSecretsCutShort and collects each whole value in order" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    for (cut_short_cases) |case| {
        var values: SecretValues = .{};
        try std.testing.expectEqualStrings(
            try maskSecretsCutShort(arena, case.text),
            try maskSecretsCutShortCollect(arena, case.text, &values),
        );
    }

    const token = "ghp_" ++ repeat("A", 36);
    const assignment = "hunter2hunter2";
    const bearer = "Bearer " ++ repeat("B", 20);
    const text = "push " ++ token ++ " then API_KEY=" ++ assignment ++ " and Authorization: " ++ bearer ++ " done";
    var values: SecretValues = .{};
    const masked = try maskSecretsCutShortCollect(arena, text, &values);
    try std.testing.expectEqualStrings(
        "push [redacted] then API_KEY=[redacted] and Authorization: [redacted] done",
        masked,
    );
    try std.testing.expectEqual(@as(usize, 4), values.values.items.len);
    try std.testing.expectEqualStrings(token, values.values.items[0]);
    try std.testing.expectEqualStrings(assignment, values.values.items[1]);
    try std.testing.expectEqualStrings(bearer, values.values.items[2]);
    try std.testing.expectEqualStrings(repeat("B", 20), values.values.items[3]);
}

test "SecretValues keeps a repeated value once" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var values: SecretValues = .{};
    try values.put(arena, "ghp_" ++ repeat("A", 36));
    try values.put(arena, "ghp_" ++ repeat("A", 36));
    try std.testing.expectEqual(@as(usize, 1), values.values.items.len);
    try std.testing.expectEqual(@as(usize, 1), values.seen.count());
    try std.testing.expect(!values.overflow);
}

test "SecretValues sets overflow past max_values and keeps no more" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var values: SecretValues = .{};
    for (0..SecretValues.max_values + 1) |index| {
        try values.put(arena, try arena.print("token-{d}", .{index}));
    }
    try std.testing.expect(values.overflow);
    try std.testing.expectEqual(@as(usize, SecretValues.max_values), values.values.items.len);
    try std.testing.expectEqual(@as(usize, SecretValues.max_values), values.seen.count());

    try values.put(arena, "token-0");
    try values.put(arena, "token-late");
    try std.testing.expectEqual(@as(usize, SecretValues.max_values), values.values.items.len);
}

test "SecretValues collect puts each secret value of a text in order and none for plain text" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const token = "ghp_" ++ repeat("A", 36);
    const assignment = "hunter2hunter2";
    const bearer = "Bearer " ++ repeat("B", 20);
    const text = "push " ++ token ++ " then API_KEY=" ++ assignment ++ " and Authorization: " ++ bearer ++ " done";
    var values: SecretValues = .{};
    try values.collect(arena, text);
    try std.testing.expectEqual(@as(usize, 4), values.values.items.len);
    try std.testing.expectEqualStrings(token, values.values.items[0]);
    try std.testing.expectEqualStrings(assignment, values.values.items[1]);
    try std.testing.expectEqualStrings(bearer, values.values.items[2]);
    try std.testing.expectEqualStrings(repeat("B", 20), values.values.items[3]);

    var none: SecretValues = .{};
    try none.collect(arena, "ordinary words, and a token mention without a value");
    try std.testing.expectEqual(@as(usize, 0), none.values.items.len);
}

fn maskPieces(arena: std.mem.Allocator, row: []const u8, values: []const []const u8) ![]const u8 {
    var budget: usize = max_piece_compare_bytes;
    return maskSecretPieces(arena, row, values, &budget);
}

fn expectSecretPieces(expected: []const u8, row: []const u8, values: []const []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    try std.testing.expectEqualStrings(expected, try maskPieces(arena_state.allocator(), row, values));
}

test "maskSecretPieces returns the row itself when no value is known" {
    const token = "ghp_" ++ repeat("A", 40);
    const row: []const u8 = "  ghp_AAAAAAAAAAAA";
    const unchanged = try maskPieces(std.testing.allocator, row, &[_][]const u8{});
    try std.testing.expect(unchanged.ptr == row.ptr);

    const empty: []const u8 = "";
    const empty_out = try maskPieces(std.testing.allocator, empty, &[_][]const u8{token});
    try std.testing.expect(empty_out.ptr == empty.ptr);
}

test "maskSecretPieces masks a row end that starts a value and keeps the text before it" {
    const values = [_][]const u8{"ghp_" ++ repeat("A", 40)};
    try expectSecretPieces("token: [redacted]", "token: " ++ "ghp_" ++ repeat("A", 8), &values);
    try expectSecretPieces("token: x[redacted]", "token: xghp_" ++ repeat("A", 8), &values);
}

test "maskSecretPieces masks a value's tail after a gutter and keeps the words after it" {
    const values = [_][]const u8{"ghp_" ++ repeat("A", 40)};
    try expectSecretPieces("  [redacted] here.", "  " ++ repeat("A", 10) ++ " here.", &values);
}

test "maskSecretPieces masks a row that is a whole middle piece of a value" {
    const values = [_][]const u8{"ghp_" ++ repeat("A", 40)};
    try expectSecretPieces("[redacted]", repeat("A", 20), &values);
}

test "maskSecretPieces masks pieces across table rows with box-drawing and ASCII borders" {
    const values = [_][]const u8{"ghp_" ++ repeat("A", 40)};
    try expectSecretPieces("│ [redacted]   │", "│ ghp_" ++ repeat("A", 8) ++ "   │", &values);
    try expectSecretPieces("│ [redacted]  │", "│ " ++ repeat("A", 20) ++ "  │", &values);
    try expectSecretPieces("| [redacted]   |", "| ghp_" ++ repeat("A", 8) ++ "   |", &values);
    try expectSecretPieces("| [redacted]  |", "| " ++ repeat("A", 20) ++ "  |", &values);
}

test "maskSecretPieces masks pieces in the columns of a borderless table" {
    const middle = [_][]const u8{"ghp_AbCdEfGhIjKlMnOpQrStUvWxYz0123456789"};
    try expectSecretPieces("  staging-   ghp_              us-east-", "  staging-   ghp_              us-east-", &middle);
    try expectSecretPieces("  api-v1-    [redacted]  1-prod-", "  api-v1-    AbCdEfGhIjKlMnOp  1-prod-", &middle);
    try expectSecretPieces("  alpha-     [redacted]  az1-blue", "  alpha-     QrStUvWxYz012345  az1-blue", &middle);
    try expectSecretPieces("  beta       [redacted]", "  beta       6789", &middle);

    const two = [_][]const u8{"ghp_TwoColSecret2222222XyZ9876543210abcdEF"};
    try expectSecretPieces("  ghp_                 us-east-1-", "  ghp_                 us-east-1-", &two);
    try expectSecretPieces("  [redacted]  prod-alpha-", "  TwoColSecret2222222  prod-alpha-", &two);
    try expectSecretPieces("  [redacted]  beta", "  XyZ9876543210abcdEF  beta", &two);
    try expectSecretPieces("  us-east-1-   ghp_", "  us-east-1-   ghp_", &two);
    try expectSecretPieces("  prod-alpha-  [redacted]", "  prod-alpha-  TwoColSecret2222222", &two);
    try expectSecretPieces("  beta         [redacted]", "  beta         XyZ9876543210abcdEF", &two);
}

test "maskSecretPieces leaves the words of a borderless table alone while a value is present" {
    const values = [_][]const u8{"ghp_AbCdEfGhIjKlMnOpQrStUvWxYz0123456789"};
    const row: []const u8 = "  Rank  Sev  Failure mode     Exact gap  Prior art";
    const out = try maskPieces(std.testing.allocator, row, &values);
    try std.testing.expect(out.ptr == row.ptr);
}

test "maskSecretPieces leaves ordinary words alone while a value is present" {
    const values = [_][]const u8{"ghp_" ++ repeat("A", 40)};
    const row: []const u8 = "the quick brown fox jumps over the lazy dog";
    const out = try maskPieces(std.testing.allocator, row, &values);
    try std.testing.expect(out.ptr == row.ptr);
}

test "maskSecretPieces leaves one- and two-byte pieces alone and masks three-byte and four-byte ones" {
    const values = [_][]const u8{"ghp_" ++ repeat("A", 40)};
    try expectSecretPieces("token g", "token g", &values);
    try expectSecretPieces("  AA", "  AA", &values);
    try expectSecretPieces("   [redacted]", "   AAA", &values);
    try expectSecretPieces("  [redacted]", "  AAAA", &values);
}

test "maskSecretPieces masks a piece glued to a period" {
    const values = [_][]const u8{"ghp_" ++ repeat("A", 40)};
    try expectSecretPieces("  [redacted].", "  " ++ repeat("A", 10) ++ ".", &values);
}

test "maskSecretPieces keeps the Bearer prefix and masks the token after it" {
    const values = [_][]const u8{ "Bearer " ++ repeat("A", 20), repeat("A", 20) };
    try expectSecretPieces("Authorization: Bearer", "Authorization: Bearer", &values);
    try expectSecretPieces("[redacted]", repeat("A", 20), &values);
}

test "maskSecretPieces keeps non-ASCII bytes and stays valid UTF-8" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const values = [_][]const u8{"ghp_" ++ repeat("A", 40)};
    const out = try maskPieces(arena_state.allocator(), "日本語 ghp_AAAAAAAA字", &values);
    try std.testing.expectEqualStrings("日本語 [redacted]字", out);
    try std.testing.expect(std.unicode.utf8ValidateSlice(out));
}

test "maskSecretPieces leaves a whole value in the middle of a segment to maskSecrets" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const token = "ghp_" ++ repeat("A", 40);
    const values = [_][]const u8{token};
    const row: []const u8 = "x " ++ token ++ " y";
    const pieces = try maskPieces(arena, row, &values);
    try std.testing.expect(pieces.ptr == row.ptr);
    try std.testing.expectEqualStrings("x [redacted] y", try maskSecretsCutShort(arena, row));
}

const realistic_sk_key = "sk-" ++ "Q7xk2Pz9LmR4vT1nB8cD" ++ "wE3fG6hJ0kS5";
const realistic_github_pat = "github_pat_" ++ "11ABCDEFG0hIjKlMnOpQrS_tUvWxYz0123456789abcdef";
const realistic_ghp = "ghp_" ++ "x9Q2mN7pL4kR8sT1vW3yZ6aB5cD0eF2gH4jK";
const realistic_cell_token = "gho_42ok9Qw2Er7Ty3Ui5Op8As";

test "maskSecretPieces leaves ordinary words, short cells, and short rows alone beside realistic tokens" {
    const values = [_][]const u8{ realistic_sk_key, realistic_github_pat, realistic_ghp, realistic_cell_token };
    try expectSecretPieces("  run the task", "  run the task", &values);
    try expectSecretPieces("  see git", "  see git", &values);
    try expectSecretPieces("  open github", "  open github", &values);
    try expectSecretPieces("  through", "  through", &values);
    try expectSecretPieces("│ github │", "│ github │", &values);
    try expectSecretPieces("│ 42 │", "│ 42 │", &values);
    try expectSecretPieces("  ok", "  ok", &values);
}

test "maskSecretPieces masks a realistic token's four-byte end piece and keeps its three-byte one" {
    const values = [_][]const u8{realistic_ghp};
    try expectSecretPieces("  [redacted] here.", "  H4jK here.", &values);
    try expectSecretPieces("  4jK here.", "  4jK here.", &values);
}

test "maskSecretPieces masks a start piece only past the value's public prefix" {
    const values = [_][]const u8{realistic_ghp};
    try expectSecretPieces("  ghp_", "  ghp_", &values);
    try expectSecretPieces("  [redacted]", "  ghp_x9Q2", &values);
}

test "maskSecretPieces masks an eight-byte middle piece of a token's random part in a narrow cell" {
    const values = [_][]const u8{realistic_github_pat};
    try expectSecretPieces(
        "  │      │ [redacted] │",
        "  │      │ " ++ realistic_github_pat["github_pat_".len + 20 ..][0..8] ++ " │",
        &values,
    );
}

test "maskSecretPieces masks a four-byte middle piece of a token's random part in a narrow cell" {
    const values = [_][]const u8{realistic_github_pat};
    try expectSecretPieces(
        "  │      │ [redacted] │",
        "  │      │ " ++ realistic_github_pat["github_pat_".len + 20 ..][0..4] ++ " │",
        &values,
    );
}

test "maskSecretPieces keeps a lone run that lies wholly inside the public prefix" {
    const values = [_][]const u8{realistic_github_pat};
    try expectSecretPieces("│ github │", "│ github │", &values);
    try expectSecretPieces("│ github_p │", "│ github_p │", &values);
}

test "maskSecretPieces masks a lone run that starts inside the public prefix and runs past it" {
    const values = [_][]const u8{realistic_github_pat};
    try expectSecretPieces("│ [redacted] │", "│ pat_11AB │", &values);
}

test "maskSecretPieces masks every three-byte slice of a token past its prefix in a narrow table cell" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const token = "ghp_" ++ "x9Q2mN7pL4kR8sT1vW3yZ6aB5cD0eF2gH4jKLm";
    comptime std.debug.assert(token.len == 42);
    const values = [_][]const u8{token};
    for (0..token.len - 2) |start| {
        const row = try arena.print("  │ {s} │ some │", .{token[start..][0..3]});
        const expected: []const u8 = if (start < 2) row else "  │ [redacted] │ some │";
        try expectSecretPieces(expected, row, &values);
    }
}

test "SecretValues keeps no bare Bearer word as a value" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var values: SecretValues = .{};
    try values.collect(arena, "TOKEN=Bearer xoxb-77Hh");
    for (values.values.items) |value| try std.testing.expect(!std.mem.eql(u8, value, "Bearer"));
    const before = values.values.items.len;
    try values.put(arena, "Bearer");
    try std.testing.expectEqual(before, values.values.items.len);
}

test "maskSecretPieces masks a bearer token that a wrap splits, once collected" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var values: SecretValues = .{};
    try values.collect(arena, "Authorization: Bearer Q7xk2Pz9LmR4vT1nB8cDwE3f");
    try std.testing.expectEqualStrings(
        "  Authorization: Bearer [redacted]",
        try maskPieces(arena, "  Authorization: Bearer Q7xk2Pz9", values.values.items),
    );
}

test "SecretValues never keeps the redaction marker as a secret value" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var values: SecretValues = .{};
    try values.collect(arena, "API_KEY=[redacted]");
    try values.put(arena, "[redacted]");
    try std.testing.expectEqual(@as(usize, 0), values.values.items.len);
}

test "SecretValues keeps the part of a Bearer value after its prefix as a value of its own" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const token = repeat("B", 20);
    var values: SecretValues = .{};
    try values.put(arena, "Bearer " ++ token);
    try std.testing.expectEqual(@as(usize, 2), values.values.items.len);
    try std.testing.expectEqualStrings("Bearer " ++ token, values.values.items[0]);
    try std.testing.expectEqualStrings(token, values.values.items[1]);
}

test "SecretValues counts the Bearer token toward max_values" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var values: SecretValues = .{};
    for (0..SecretValues.max_values - 1) |index| {
        try values.put(arena, try arena.print("token-{d}", .{index}));
    }
    try values.put(arena, "Bearer " ++ repeat("B", 20));
    try std.testing.expect(values.overflow);
    try std.testing.expectEqual(@as(usize, SecretValues.max_values), values.values.items.len);
}

test "maskSecretPieces stops with an error once its compare budget is spent" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const values = [_][]const u8{"ghp_" ++ repeat("A", 40)};
    var budget: usize = 8;
    try std.testing.expectError(
        error.SecretPieceBudgetSpent,
        maskSecretPieces(arena_state.allocator(), "  " ++ repeat("A", 20) ++ "  Q9", &values, &budget),
    );
}

test "maskSecretPieces charges the compare budget for the bytes it compares" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const values = [_][]const u8{realistic_ghp};
    var budget: usize = max_piece_compare_bytes;
    _ = try maskSecretPieces(arena_state.allocator(), "word", &values, &budget);
    try std.testing.expectEqual(max_piece_compare_bytes - 37, budget);
}

const PieceFuzzInput = struct {
    bytes: []const u8,
    at: usize = 0,

    fn next(self: *PieceFuzzInput) u8 {
        if (self.at == self.bytes.len) return 0;
        self.at += 1;
        return self.bytes[self.at - 1];
    }

    fn pick(self: *PieceFuzzInput, len: usize) usize {
        return @as(usize, self.next()) % len;
    }

    fn fill(self: *PieceFuzzInput, out: []u8) void {
        for (out) |*byte| byte.* = self.next();
    }
};

const piece_input_capacity = 1024;
const piece_arena_bytes = 64 * 1024;
const piece_gutters = [_][]const u8{ "", "  ", "  │ ", "│ ", "| " };
const piece_words = [_][]const u8{ "", "see " };
const piece_tails = [_][]const u8{ " here.", " │", "" };
const piece_columns = [_]struct { left: []const u8, right: []const u8 }{
    .{ .left = "", .right = "" },
    .{ .left = "x.y.z  ", .right = "  x.y.z" },
    .{ .left = "x.y.z     ", .right = "     x.y.z" },
};
const piece_alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_-";

fn fuzzMaskSecretPieces(_: void, smith: *std.testing.Smith) !void {
    var input_buf: [piece_input_capacity]u8 = undefined;
    var input: PieceFuzzInput = .{ .bytes = input_buf[0..smith.slice(&input_buf)] };
    var storage: [piece_arena_bytes]u8 = undefined;
    var fba: std.heap.FixedBufferAllocator = .init(&storage);
    const arena = fba.allocator();

    var value_bufs: [4][64]u8 = undefined;
    var values: [4][]const u8 = undefined;
    const value_count = input.pick(5);
    for (0..value_count) |index| {
        const len = input.pick(65);
        input.fill(value_bufs[index][0..len]);
        values[index] = value_bufs[index][0..len];
    }
    var row_buf: [256]u8 = undefined;
    const row_len = input.pick(257);
    input.fill(row_buf[0..row_len]);
    const row = row_buf[0..row_len];
    const row_out = try maskPieces(arena, row, values[0..value_count]);
    if (std.unicode.utf8ValidateSlice(row)) try std.testing.expect(std.unicode.utf8ValidateSlice(row_out));
    try expectSameHighBytes(row, row_out);

    const gutter = piece_gutters[input.pick(piece_gutters.len)];
    const word = piece_words[input.pick(piece_words.len)];
    const value_len = 2 * min_secret_piece_bytes + input.pick(81 - 2 * min_secret_piece_bytes);
    var value_buf: [80]u8 = undefined;
    for (value_buf[0..value_len]) |*byte| byte.* = piece_alphabet[input.pick(piece_alphabet.len)];
    const value = value_buf[0..value_len];
    const split = min_secret_piece_bytes + input.pick(value_len - 2 * min_secret_piece_bytes + 1);
    const three = input.pick(2) == 1 and split + 2 * min_secret_piece_bytes <= value_len;
    const split_end = if (three)
        split + min_secret_piece_bytes + input.pick(value_len - split - 2 * min_secret_piece_bytes + 1)
    else
        split;
    const tail = piece_tails[input.pick(piece_tails.len)];
    const gutter_after = piece_gutters[input.pick(piece_gutters.len)];
    const gutter_middle = piece_gutters[input.pick(piece_gutters.len)];
    const one: []const []const u8 = &.{value};

    const start_row = try std.mem.concat(arena, u8, &.{ gutter, word, value[0..split] });
    const start_out = try maskPieces(arena, start_row, one);
    if (split > publicPrefixLen(value)) try std.testing.expect(std.mem.endsWith(u8, start_out, "[redacted]"));

    const end_row = try std.mem.concat(arena, u8, &.{ gutter_after, value[split_end..], tail });
    const end_out = try maskPieces(arena, end_row, one);
    try std.testing.expectEqualStrings(
        try std.mem.concat(arena, u8, &.{ gutter_after, "[redacted]", tail }),
        end_out,
    );

    if (three and split_end > publicPrefixLen(value)) {
        const middle_row = try std.mem.concat(arena, u8, &.{ gutter_middle, value[split..split_end] });
        const middle_out = try maskPieces(arena, middle_row, one);
        try std.testing.expectEqualStrings(
            try std.mem.concat(arena, u8, &.{ gutter_middle, "[redacted]" }),
            middle_out,
        );
    }

    const columns = piece_columns[input.pick(piece_columns.len)];
    if (columns.right.len == 0) return;
    const start_beside = try std.mem.concat(arena, u8, &.{ gutter, word, value[0..split], columns.right });
    const start_beside_out = try maskPieces(arena, start_beside, one);
    if (split > publicPrefixLen(value)) {
        try std.testing.expect(std.mem.endsWith(u8, start_beside_out, try std.mem.concat(arena, u8, &.{ "[redacted]", columns.right })));
    }
    const end_beside = try std.mem.concat(arena, u8, &.{ gutter_after, columns.left, value[split_end..], tail });
    try std.testing.expectEqualStrings(
        try std.mem.concat(arena, u8, &.{ gutter_after, columns.left, "[redacted]", tail }),
        try maskPieces(arena, end_beside, one),
    );
    if (three and split_end > publicPrefixLen(value)) {
        const middle_beside = try std.mem.concat(arena, u8, &.{ gutter_middle, columns.left, value[split..split_end], columns.right });
        try std.testing.expectEqualStrings(
            try std.mem.concat(arena, u8, &.{ gutter_middle, columns.left, "[redacted]", columns.right }),
            try maskPieces(arena, middle_beside, one),
        );
    }
}

fn expectSameHighBytes(row: []const u8, out: []const u8) !void {
    var row_at: usize = 0;
    var out_at: usize = 0;
    while (true) {
        const want = nextHighByte(row, &row_at);
        try std.testing.expectEqual(want, nextHighByte(out, &out_at));
        if (want == null) return;
    }
}

fn nextHighByte(bytes: []const u8, at: *usize) ?u8 {
    while (at.* < bytes.len) : (at.* += 1) {
        if (bytes[at.*] >= 0x80) {
            at.* += 1;
            return bytes[at.* - 1];
        }
    }
    return null;
}

fn pieceSeed(comptime gutter: u8, comptime word: u8, comptime tail: u8) []const u8 {
    return "\x01\x04ghp_" ++ "\x0ax ghp_AAAA" ++
        &[_]u8{ gutter, word, 26 } ++
        repeat("\x2a", 34) ++
        &[_]u8{ 5, 1, 3, tail, (gutter + 1) % 5, (gutter + 2) % 5 };
}

test "maskSecretPieces masks every piece of a wrapped value and keeps other bytes on fuzzed rows" {
    try std.testing.fuzz({}, fuzzMaskSecretPieces, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            pieceSeed(0, 0, 0),
            pieceSeed(1, 1, 1),
            pieceSeed(2, 0, 2),
            pieceSeed(3, 1, 0),
            pieceSeed(4, 0, 1),
            pieceSeed(0, 0, 0) ++ "\x01",
            pieceSeed(3, 1, 2) ++ "\x02",
        }) ++ @import("fuzz_corpus").secret_pieces.*),
    });
}

test "every saved input of the secret_pieces fuzz target starts with the length of the bytes it holds" {
    try @import("fuzz_seed").expectSavedSlices(@import("fuzz_corpus").secret_pieces);
}

test "redactUrlForDisplay masks credential-like query values" {
    const alloc = std.testing.allocator;
    const redacted = try redactUrlForDisplay(
        alloc,
        "https://user:pass@example.com/docs?safe=ok&token=abc123&X-Amz-%43redential=credential-value&X-Amz-Signature=signature-value",
    );
    defer alloc.free(redacted);

    try std.testing.expectEqualStrings(
        "https://[redacted]@example.com/docs?safe=ok&token=[redacted]&X-Amz-%43redential=[redacted]&X-Amz-Signature=[redacted]",
        redacted,
    );
}

test "redactUrlForDisplay hides a password that holds an unescaped @" {
    const alloc = std.testing.allocator;
    const redacted = try redactUrlForDisplay(alloc, "https://user:p@ss@example.com/docs?token=abc");
    defer alloc.free(redacted);
    try std.testing.expectEqualStrings("https://[redacted]@example.com/docs?token=[redacted]", redacted);

    const path = try redactUrlForDisplay(alloc, "https://example.com/@user/post");
    defer alloc.free(path);
    try std.testing.expectEqualStrings("https://example.com/@user/post", path);
}

test "redactUrlForDisplay hides a user name before a later :// in a query" {
    const alloc = std.testing.allocator;
    const url = "user:SECRET@example.com/v1?cb=https://other.com";
    const display = try redactUrlForDisplay(alloc, url);
    defer alloc.free(display);
    try std.testing.expectEqualStrings("[redacted]@example.com/v1?cb=https://other.com", display);

    const no_host = try redactUrlWithNoHost(alloc, url);
    defer alloc.free(no_host);
    try std.testing.expectEqualStrings("[redacted]@example.com/v1?cb=https://other.com", no_host);
}

test "redactUrlForDisplay redacts the query of a URL whose scheme has one slash" {
    const alloc = std.testing.allocator;
    const url = "https:/example.com/v1?token=SECRET&next=https://other.com";
    const display = try redactUrlForDisplay(alloc, url);
    defer alloc.free(display);
    try std.testing.expectEqualStrings("https:/example.com/v1?token=[redacted]&next=https://other.com", display);

    const no_host = try redactUrlWithNoHost(alloc, url);
    defer alloc.free(no_host);
    try std.testing.expectEqualStrings("https:/example.com/v1?token=[redacted]&next=https://other.com", no_host);
}

test "redactUrlForDisplay hides credentials before a :// that is not a scheme" {
    const alloc = std.testing.allocator;
    const url = "user:SECRET://ss@example.com/v1";
    const display = try redactUrlForDisplay(alloc, url);
    defer alloc.free(display);
    try std.testing.expectEqualStrings("[redacted]@example.com/v1", display);

    const no_host = try redactUrlWithNoHost(alloc, url);
    defer alloc.free(no_host);
    try std.testing.expectEqualStrings("[redacted]@example.com/v1", no_host);
}

test "redactUrlWithNoHost hides a user name and password that hold a '/', '?', or '#'" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { url: []const u8, shown: []const u8 }{
        .{ .url = "https://user:pass?x@host/", .shown = "https://[redacted]@host/" },
        .{ .url = "https://user:pa/ss@127.0.0.1/x", .shown = "https://[redacted]@127.0.0.1/x" },
        .{ .url = "https://user:pa#ss@host/", .shown = "https://[redacted]@host/" },
        .{ .url = "https://user:p@ss@127.0.0.1/x?token=abc", .shown = "https://[redacted]@127.0.0.1/x?token=[redacted]" },
        .{ .url = "https://user:secret@/docs", .shown = "https://[redacted]@/docs" },
        .{ .url = "user:secret@agentclientprotocol.com/docs", .shown = "[redacted]@agentclientprotocol.com/docs" },
        .{ .url = "file://srv/share/x", .shown = "file://srv/share/x" },
    };
    for (cases) |case| {
        const shown = try redactUrlWithNoHost(alloc, case.url);
        defer alloc.free(shown);
        try std.testing.expectEqualStrings(case.shown, shown);
    }
}

test "redactUrlWithNoHost cuts a user name and password before a query key hides their '@'" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { url: []const u8, shown: []const u8 }{
        .{ .url = "https://user:pass?token=x@host/", .shown = "https://[redacted]@host/" },
        .{ .url = "user:pass?sig=x@host/", .shown = "[redacted]@host/" },
    };
    for (cases) |case| {
        const shown = try redactUrlWithNoHost(alloc, case.url);
        defer alloc.free(shown);
        try std.testing.expectEqualStrings(case.shown, shown);
        try std.testing.expect(std.mem.find(u8, shown, "pass") == null);
    }
}

test "redactUrlForDisplay shows a port that is not a number as [redacted] and never moves the host" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { url: []const u8, shown: []const u8 }{
        .{ .url = "https://user:pass?token=x@host/", .shown = "https://user:[redacted]?token=[redacted]" },
        .{ .url = "user:SECRETPW?x=@host", .shown = "user:[redacted]?x=@host" },
        .{ .url = "https://example.com/@user/post", .shown = "https://example.com/@user/post" },
        .{ .url = "https://user:pw@example.com/docs?token=abc&page=2", .shown = "https://[redacted]@example.com/docs?token=[redacted]&page=2" },
        .{ .url = "https://example.com:8080/a@b", .shown = "https://example.com:8080/a@b" },
        .{ .url = "https://evil.com:443?x=a@good.com", .shown = "https://evil.com:443?x=a@good.com" },
        .{ .url = "https://user:pw@host/?email=a@b.com", .shown = "https://[redacted]@host/?email=a@b.com" },
        .{ .url = "https://[::1]:8080/x", .shown = "https://[::1]:8080/x" },
        .{ .url = "https://host:/x", .shown = "https://host:/x" },
        .{ .url = "mailto:me@example.com", .shown = "[redacted]@example.com" },
        .{ .url = "localhost:8080/x", .shown = "localhost:8080/x" },
        .{ .url = "https://user:pa:ss/x", .shown = "https://user:[redacted]/x" },
        .{ .url = "user:pa:ss/x", .shown = "user:[redacted]/x" },
        .{ .url = "https://user:pa]ss?x=1", .shown = "https://user:[redacted]?x=1" },
        .{ .url = "https://user:pa:ss]x", .shown = "https://user:[redacted]" },
        .{ .url = "user:pa]ss?x=1", .shown = "user:[redacted]?x=1" },
        .{ .url = "https://[::1]:abc/x", .shown = "https://[::1]:[redacted]/x" },
    };
    for (cases) |case| {
        const shown = try redactUrlForDisplay(alloc, case.url);
        defer alloc.free(shown);
        try std.testing.expectEqualStrings(case.shown, shown);
    }
}

test "redactUrlForDisplay writes each query segment once" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { url: []const u8, shown: []const u8 }{
        .{ .url = "https://host/p?a&b=1", .shown = "https://host/p?a&b=1" },
        .{ .url = "https://host/p?flag&token=SECRET", .shown = "https://host/p?flag&token=[redacted]" },
        .{ .url = "https://host/p?a=1#x&y", .shown = "https://host/p?a=1#x&y" },
        .{ .url = "https://host/p?token=SECRET#frag&x=1", .shown = "https://host/p?token=[redacted]#frag&x=1" },
        .{ .url = "https://host/p?a&b&c", .shown = "https://host/p?a&b&c" },
    };
    for (cases) |case| {
        const shown = try redactUrlForDisplay(alloc, case.url);
        defer alloc.free(shown);
        try std.testing.expectEqualStrings(case.shown, shown);
    }
}

test "redactUrlForDisplay preserves benign keys containing sig" {
    const alloc = std.testing.allocator;
    const redacted = try redactUrlForDisplay(alloc, "https://example.com/docs?design=blue&sig=secret");
    defer alloc.free(redacted);

    try std.testing.expectEqualStrings("https://example.com/docs?design=blue&sig=[redacted]", redacted);
}

test "sanitizeAssistantText strips first-line assistant intro" {
    const cleaned = sanitizeAssistantText(" \tI'm Fx, your local coding assistant.\n\n  Here is the answer.\n");
    try std.testing.expectEqualStrings("Here is the answer.", cleaned);

    const unchanged = sanitizeAssistantText("I'm Fx, your local coding assistant.");
    try std.testing.expectEqualStrings("I'm Fx, your local coding assistant.", unchanged);
}

test "clippedLabel clips by display width with an ellipsis" {
    var buf: [16]u8 = undefined;

    const label = clippedLabel(&buf, "ab\xf0\x9f\x98\x80cd", 5);
    try std.testing.expectEqualStrings("ab...", label);

    const fits = clippedLabel(&buf, "short", 5);
    try std.testing.expectEqualStrings("short", fits);
}

test "encodeTerminalSafe visibly escapes controls line breaks and invalid UTF-8" {
    const raw = "A\x1b[31m\n\r\x07\x7fB\xff";
    var encoded = try encodeTerminalSafe(std.testing.allocator, raw, 128);
    defer encoded.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings(
        "A\\x1b[31m\\x0a\\x0d\\x07\\x7fB\\xff",
        encoded.bytes,
    );
    try std.testing.expect(std.mem.findScalar(u8, encoded.bytes, 0x1b) == null);
    try std.testing.expect(std.mem.findScalar(u8, encoded.bytes, '\n') == null);
    try std.testing.expect(std.unicode.utf8ValidateSlice(encoded.bytes));
    try std.testing.expect(!encoded.truncated);
}

test "encodeTerminalSafeInline flattens whitespace runs and trims the ends" {
    const raw = "  {\n  \"success\": false,\r\n\t\"info\": \"nope\"}\n";
    var encoded = try encodeTerminalSafeInline(std.testing.allocator, raw, 256);
    defer encoded.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings(
        "{ \"success\": false, \"info\": \"nope\"}",
        encoded.bytes,
    );
    try std.testing.expect(!encoded.truncated);
}

test "encodeTerminalSafeInline still escapes dangerous controls and invalid UTF-8" {
    const raw = "a\x1b[31m\nb\x07\xff";
    var encoded = try encodeTerminalSafeInline(std.testing.allocator, raw, 256);
    defer encoded.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings("a\\x1b[31m b\\x07\\xff", encoded.bytes);
    try std.testing.expect(std.mem.findScalar(u8, encoded.bytes, 0x1b) == null);
    try std.testing.expect(std.mem.findScalar(u8, encoded.bytes, '\n') == null);
    try std.testing.expect(std.unicode.utf8ValidateSlice(encoded.bytes));
}

test "encodeTerminalSafeInline collapses whitespace-only input to empty" {
    var encoded = try encodeTerminalSafeInline(std.testing.allocator, " \n\t\r\n ", 256);
    defer encoded.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings("", encoded.bytes);
    try std.testing.expect(!encoded.truncated);
}

test "encodeTerminalSafeInline applies the byte budget after flattening" {
    var encoded = try encodeTerminalSafeInline(std.testing.allocator, "one  two\nthree", 8);
    defer encoded.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings("one t...", encoded.bytes);
    try std.testing.expect(encoded.truncated);
}

test "isTerminalSafe matches byte-preserving terminal encoding" {
    const cases = [_][]const u8{
        "src/main.zig",
        "Ärger-file.txt",
        "emoji-😀.txt",
        "escape-\x1b[2J.txt",
        "line\nbreak",
        "c1-\u{0080}",
        "invalid-\xff",
    };

    for (cases) |raw| {
        var encoded = try encodeTerminalSafe(std.testing.allocator, raw, std.math.maxInt(usize));
        defer encoded.deinit(std.testing.allocator);
        try std.testing.expectEqual(
            std.mem.eql(u8, raw, encoded.bytes),
            isTerminalSafe(raw),
        );
    }
}

test "incremental terminal-safe encoding matches the whole-slice policy at every split" {
    const raw = "head\xf0\x9f\x98\x80\x1b[31m\n\xc2\x80\xfftail";
    var expected = try encodeTerminalSafe(std.testing.allocator, raw, std.math.maxInt(usize));
    defer expected.deinit(std.testing.allocator);

    for (0..raw.len + 1) |split| {
        var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer out.deinit();
        var encoder = IncrementalTerminalSafeEncoder{};
        try encoder.append(&out.writer, raw[0..split]);
        try encoder.append(&out.writer, raw[split..]);
        try encoder.finish(&out.writer);
        try std.testing.expectEqualStrings(expected.bytes, out.written());
        try std.testing.expect(std.mem.findScalar(u8, out.written(), 0x1b) == null);
    }
}

test "incremental UTF-8 validation handles split sequences and rejects invalid input" {
    var valid: IncrementalUtf8Validator = .{};
    try valid.append(&.{ 'a', 0xe2 });
    try valid.append(&.{0x82});
    try valid.append(&.{ 0xac, '\n' });
    try valid.finish();

    var invalid: IncrementalUtf8Validator = .{};
    try std.testing.expectError(error.InvalidUtf8, invalid.append(&.{0x80}));

    var incomplete: IncrementalUtf8Validator = .{};
    try incomplete.append(&.{ 0xe2, 0x82 });
    try std.testing.expectError(error.InvalidUtf8, incomplete.finish());
}

test "encodeTerminalSafe makes every byte value terminal-safe UTF-8" {
    var raw: [256]u8 = undefined;
    for (&raw, 0..) |*byte, value| byte.* = @intCast(value);

    var encoded = try encodeTerminalSafe(std.testing.allocator, &raw, 2048);
    defer encoded.deinit(std.testing.allocator);

    try std.testing.expect(std.unicode.utf8ValidateSlice(encoded.bytes));
    for (encoded.bytes) |byte| {
        try std.testing.expect(byte >= 0x20 and byte != 0x7f);
    }
    try std.testing.expect(std.mem.findScalar(u8, encoded.bytes, 0x1b) == null);
    try std.testing.expect(!encoded.truncated);
}

test "encodeTerminalSafe escapes UTF-8 C1 controls" {
    var encoded = try encodeTerminalSafe(std.testing.allocator, "\u{0080}", 64);
    defer encoded.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings("\\u{0080}", encoded.bytes);
    try std.testing.expectEqual(@as(usize, 8), display_width.visibleWidth(encoded.bytes));
}

test "encodeTerminalSafe reserves a marker when source encoding is truncated" {
    var encoded = try encodeTerminalSafe(std.testing.allocator, "abcdef", 5);
    defer encoded.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings("ab...", encoded.bytes);
    try std.testing.expectEqual(@as(usize, 5), display_width.visibleWidth(encoded.bytes));
    try std.testing.expect(encoded.truncated);
}

test "encodeTerminalSafePathTail preserves a complete basename from a long source" {
    const prefix = try std.testing.allocator.alloc(u8, 5 * 1024);
    defer std.testing.allocator.free(prefix);
    @memset(prefix, 'a');
    const raw = try std.testing.allocator.print(
        "/{s}/note.txt",
        .{prefix},
    );
    defer std.testing.allocator.free(raw);

    var encoded = try encodeTerminalSafePathTail(
        std.testing.allocator,
        raw,
        64,
    );
    defer encoded.deinit(std.testing.allocator);

    try std.testing.expect(encoded.source_truncated);
    try std.testing.expect(std.mem.startsWith(u8, encoded.bytes, "…"));
    try std.testing.expectEqualStrings(
        "note.txt",
        encoded.bytes[encoded.basename_start..],
    );
    try std.testing.expect(encoded.bytes.len <= 64);
}

test "encodeTerminalSafePathTail fills the exact retained capacity on token boundaries" {
    var encoded = try encodeTerminalSafePathTail(
        std.testing.allocator,
        "/abcdef/note.txt",
        "…".len + "def/note.txt".len,
    );
    defer encoded.deinit(std.testing.allocator);

    try std.testing.expectEqual(
        "…".len + "def/note.txt".len,
        encoded.bytes.len,
    );
    try std.testing.expectEqualStrings("…def/note.txt", encoded.bytes);
    try std.testing.expectEqualStrings(
        "note.txt",
        encoded.bytes[encoded.basename_start..],
    );
}

test "encodeTerminalSafePathTail rejects an unrepresentable basename" {
    try std.testing.expectError(
        error.PathBasenameTooLong,
        encodeTerminalSafePathTail(
            std.testing.allocator,
            "/dir/very-long-name.txt",
            8,
        ),
    );
}

test "encodeTerminalSafePathTail accepts exact retained maximum and rejects one over" {
    const exact = try std.testing.allocator.alloc(
        u8,
        4 * 1024,
    );
    defer std.testing.allocator.free(exact);
    @memset(exact, 'x');
    var encoded = try encodeTerminalSafePathTail(
        std.testing.allocator,
        exact,
        4 * 1024,
    );
    defer encoded.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 4 * 1024), encoded.bytes.len);
    try std.testing.expectEqual(@as(usize, 0), encoded.basename_start);
    try std.testing.expect(!encoded.source_truncated);

    const over = try std.testing.allocator.alloc(
        u8,
        4 * 1024 + 1,
    );
    defer std.testing.allocator.free(over);
    @memset(over, 'y');
    try std.testing.expectError(
        error.PathBasenameTooLong,
        encodeTerminalSafePathTail(
            std.testing.allocator,
            over,
            4 * 1024,
        ),
    );
}

test "encodeTerminalSafePathTail keeps hostile UTF-8 and escape tokens whole" {
    var encoded = try encodeTerminalSafePathTail(
        std.testing.allocator,
        "/prefix/\x1b\xf0\x28\x8c\x28.txt",
        24,
    );
    defer encoded.deinit(std.testing.allocator);

    try std.testing.expect(std.unicode.utf8ValidateSlice(encoded.bytes));
    try std.testing.expect(std.mem.findScalar(u8, encoded.bytes, 0x1b) == null);
    try std.testing.expect(
        std.mem.find(u8, encoded.bytes, "\\x1b") != null,
    );
    try std.testing.expect(
        std.mem.find(u8, encoded.bytes, "\\xf0") != null,
    );
    try std.testing.expectEqualStrings(
        "\\x1b\\xf0(\\x8c(.txt",
        encoded.bytes[encoded.basename_start..],
    );
}

test "suffixTerminalSafeByWidth preserves escape and UTF-8 token boundaries" {
    try std.testing.expectEqualStrings(
        "/name.txt",
        suffixTerminalSafeByWidth(
            "prefix/\\x1b/name.txt",
            "/name.txt".len,
        ),
    );
    try std.testing.expectEqualStrings(
        "\\u{0080}/name",
        suffixTerminalSafeByWidth(
            "prefix/\\u{0080}/name",
            "\\u{0080}/name".len,
        ),
    );
    try std.testing.expectEqualStrings(
        "😀/x",
        suffixTerminalSafeByWidth(
            "prefix/😀/x",
            4,
        ),
    );
}

test "prefixTerminalSafeByWidth preserves escape and UTF-8 token boundaries" {
    try std.testing.expectEqualStrings(
        "prefix/\\x1b",
        prefixTerminalSafeByWidth("prefix/\\x1b/name.txt", 11),
    );
    try std.testing.expectEqualStrings(
        "\\u{0080}",
        prefixTerminalSafeByWidth("\\u{0080}/name", 8),
    );
    try std.testing.expectEqualStrings(
        "😀/x",
        prefixTerminalSafeByWidth("😀/xyz", 4),
    );
}

test "utf8PrefixByBytes keeps complete codepoints" {
    const text = "ab\xc3\xa9z";
    try std.testing.expectEqualStrings("", utf8PrefixByBytes(text, 0));
    try std.testing.expectEqualStrings("ab", utf8PrefixByBytes(text, 3));
    try std.testing.expectEqualStrings("ab\xc3\xa9", utf8PrefixByBytes(text, 4));
    try std.testing.expectEqualStrings(text, utf8PrefixByBytes(text, text.len));
}

test "normalizeLineEndingsInPlace compacts crlf and normalizes lone cr" {
    const cases = [_]struct {
        input: []const u8,
        expected: []const u8,
    }{
        .{ .input = "", .expected = "" },
        .{ .input = "alpha\nbeta", .expected = "alpha\nbeta" },
        .{ .input = "alpha\r\nbeta", .expected = "alpha\nbeta" },
        .{ .input = "alpha\rbeta", .expected = "alpha\nbeta" },
        .{ .input = "\r\n\r\n", .expected = "\n\n" },
        .{ .input = "\r\r\n\n", .expected = "\n\n\n" },
        .{ .input = "é\r\n🙂\r尾", .expected = "é\n🙂\n尾" },
    };

    for (cases) |case| {
        var storage: [64]u8 = undefined;
        @memcpy(storage[0..case.input.len], case.input);
        const normalized = normalizeLineEndingsInPlace(storage[0..case.input.len]);
        try std.testing.expectEqualStrings(case.expected, normalized);
    }
}

test "utf8BackwardBoundary snaps to the codepoint start" {
    const text = "ab\xc3\xa9z";
    try std.testing.expectEqual(@as(usize, 0), utf8BackwardBoundary(text, 0));
    try std.testing.expectEqual(@as(usize, 2), utf8BackwardBoundary(text, 2));
    try std.testing.expectEqual(@as(usize, 2), utf8BackwardBoundary(text, 3));
    try std.testing.expectEqual(@as(usize, 4), utf8BackwardBoundary(text, 4));
    try std.testing.expectEqual(@as(usize, text.len), utf8BackwardBoundary(text, text.len + 3));
}

test "utf8ForwardBoundary snaps past the codepoint tail" {
    const text = "ab\xc3\xa9z";
    try std.testing.expectEqual(@as(usize, 0), utf8ForwardBoundary(text, 0));
    try std.testing.expectEqual(@as(usize, 2), utf8ForwardBoundary(text, 2));
    try std.testing.expectEqual(@as(usize, 4), utf8ForwardBoundary(text, 3));
    try std.testing.expectEqual(@as(usize, 4), utf8ForwardBoundary(text, 4));
    try std.testing.expectEqual(@as(usize, text.len), utf8ForwardBoundary(text, text.len + 3));
}

test "appendTerminalSafeLine keeps tabs and shows a file's control sequences as text" {
    const alloc = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    try appendTerminalSafeLine(alloc, &out, "a\tb\x1b[2J\x1b[Hc\u{9b}31md\xffe\r");
    try std.testing.expectEqualStrings("a\tb\\x1b[2J\\x1b[Hc\\u{009b}31md\\xffe", out.items);

    out.clearRetainingCapacity();
    try appendTerminalSafeLine(alloc, &out, "good\rbad\r");
    try std.testing.expectEqualStrings("good\\x0dbad", out.items);
}

test "dupeValidUtf8 escapes only bytes outside valid sequences" {
    const alloc = std.testing.allocator;
    const kept = try dupeValidUtf8(alloc, "tab\tesc\x1b ok ⋯");
    defer alloc.free(kept);
    try std.testing.expectEqualStrings("tab\tesc\x1b ok ⋯", kept);

    const fixed = try dupeValidUtf8(alloc, "a\xff\xfe\x00\xc3(b\xed\xa0\x80");
    defer alloc.free(fixed);
    try std.testing.expectEqualStrings("a\\xff\\xfe\x00\\xc3(b\\xed\\xa0\\x80", fixed);
    try std.testing.expect(std.unicode.utf8ValidateSlice(fixed));
}

test "FXC-2296: maskSecrets and maskSecretsWith return OutOfMemory and never WriteFailed" {
    const Sweep = struct {
        fn run(alloc: std.mem.Allocator) !void {
            var values: SecretValues = .{};
            defer {
                values.values.deinit(alloc);
                values.seen.deinit(alloc);
            }
            const masked = maskSecretsWith(alloc, "https://user:secret@example.com/path?token=abc&next=1", &values) catch |err| {
                try std.testing.expectEqual(error.OutOfMemory, err);
                return err;
            };
            defer alloc.free(masked);
            try std.testing.expect(std.mem.find(u8, masked, "secret") == null);
            try std.testing.expect(std.mem.find(u8, masked, "[redacted]") != null);
        }
    };
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, Sweep.run, .{});

    const plain = try maskSecrets(std.testing.allocator, "plain safe text");
    try std.testing.expectEqualStrings("plain safe text", plain);
}

test "writeJsonCompact matches std.json.Stringify.value across string and value shapes" {
    const alloc = std.testing.allocator;
    const expectSame = struct {
        fn check(a: std.mem.Allocator, value: anytype) !void {
            var actual: std.Io.Writer.Allocating = .init(a);
            defer actual.deinit();
            var expected: std.Io.Writer.Allocating = .init(a);
            defer expected.deinit();
            try writeJsonCompact(value, &actual.writer);
            try std.json.Stringify.value(value, .{}, &expected.writer);
            try std.testing.expectEqualStrings(expected.written(), actual.written());
        }
    }.check;

    try expectSame(alloc, "");
    try expectSame(alloc, "hello \"world\" \\ \x00\x08\x0c\n\r\t\x1f Ω界");

    const const_slice: []const u8 = "alpha\n\"beta\"\\\x1b[31m";
    try expectSame(alloc, const_slice);

    var mutable_buf = "mutable\t\"slice\"".*;
    const mut_slice: []u8 = mutable_buf[0..];
    try expectSame(alloc, mut_slice);

    const sentinel_const: [:0]const u8 = "sentinel\r\nconst";
    try expectSame(alloc, sentinel_const);

    var sentinel_mut_buf: [14:0]u8 = "sentinel\x00mut!!".*;
    const sentinel_mut: [:0]u8 = sentinel_mut_buf[0..14 :0];
    try expectSame(alloc, sentinel_mut);

    try expectSame(alloc, @as(?[]const u8, const_slice));
    try expectSame(alloc, @as(?[]const u8, null));
    try expectSame(alloc, @as(?[]u8, mut_slice));
    try expectSame(alloc, @as(?[]u8, null));
    try expectSame(alloc, @as(?[:0]const u8, sentinel_const));
    try expectSame(alloc, @as(?[:0]const u8, null));
    try expectSame(alloc, @as(?[:0]u8, sentinel_mut));
    try expectSame(alloc, @as(?[:0]u8, null));

    const parsed = try std.json.parseFromSlice(
        std.json.Value,
        alloc,
        "{\"empty\":\"\",\"nested\":[null,true,false,42,\"a\\nb\\u0000Ω\"]}",
        .{},
    );
    defer parsed.deinit();
    try expectSame(alloc, parsed.value);
}
