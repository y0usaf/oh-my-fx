const std = @import("std");
const debug_trace = @import("debug_trace.zig");
const display_width = @import("display_width.zig");
const ascii_case = @import("ascii_case.zig");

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

pub fn isLinkTarget(url: []const u8) bool {
    if (url.len == 0) return false;
    for (url) |c| if (c <= ' ' or c >= 0x7f) return false;
    return true;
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
