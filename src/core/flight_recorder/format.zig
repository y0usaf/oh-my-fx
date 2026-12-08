const std = @import("std");
const testing = std.testing;

const crc32c = std.hash.crc.@"CRC-32/ISCSI";

pub const segment_bytes: usize = 4 * 1024 * 1024;
pub const format_version: u16 = 1;
pub const segment_header_bytes: usize = 64;
pub const segment_magic = "FXFR";

pub const segment_format_version_at: usize = 4;
pub const segment_header_size_at: usize = 6;
pub const segment_instance_at: usize = 8;
pub const segment_index_at: usize = 16;
pub const segment_created_wall_at: usize = 24;
pub const segment_capacity_at: usize = 32;
pub const segment_cursor_at: usize = 40;
pub const segment_overflowed_at: usize = 48;
pub const segment_dropped_at: usize = 56;

pub const frame_header_bytes: usize = 48;
pub const frame_trailer_bytes: usize = 8;
pub const frame_magic: u32 = 0x314D_5246;
pub const commit_magic: u32 = 0x544D_4F43;
pub const max_payload_bytes: usize = 64 * 1024;
pub const flag_continues: u16 = 1 << 0;

pub const frame_magic_at: usize = 0;
pub const frame_crc_at: usize = 4;
pub const frame_payload_len_at: usize = 8;
pub const frame_kind_at: usize = 12;
pub const frame_flags_at: usize = 14;
pub const frame_thread_at: usize = 16;
pub const frame_reservation_at: usize = 20;
pub const frame_seq_at: usize = 24;
pub const frame_mono_at: usize = 32;
pub const frame_wall_at: usize = 40;

const frame_crc_covers_from: usize = 8;

pub const cursor_offset_bits: u6 = 40;
pub const cursor_offset_mask: u64 = (1 << cursor_offset_bits) - 1;
pub const cursor_count_one: u64 = 1 << cursor_offset_bits;
pub const max_cursor_count: u32 = (1 << 24) - 1;

pub const Cursor = struct {
    offset: u64,
    count: u32,
};

pub fn packCursor(cursor: Cursor) u64 {
    std.debug.assert(cursor.offset <= cursor_offset_mask);
    std.debug.assert(cursor.count <= max_cursor_count);
    return cursor.offset | (@as(u64, cursor.count) << cursor_offset_bits);
}

pub fn unpackCursor(word: u64) Cursor {
    return .{
        .offset = word & cursor_offset_mask,
        .count = @intCast(word >> cursor_offset_bits),
    };
}

pub fn align8(len: usize) usize {
    return (len + 7) & ~@as(usize, 7);
}

pub fn frameBytes(payload_len: usize) usize {
    return frame_header_bytes + align8(payload_len) + frame_trailer_bytes;
}

pub const SegmentHeader = struct {
    format_version: u16,
    header_bytes: u16,
    instance: u64,
    index: u64,
    created_wall_ms: u64,
    capacity: u64,
    cursor: Cursor,
    overflowed: u64,
    dropped: u64,
};

pub const SegmentHeaderError = error{ TooShort, BadMagic };

pub fn encodeSegmentHeader(header: SegmentHeader) [segment_header_bytes]u8 {
    var bytes: [segment_header_bytes]u8 = @splat(0);
    @memcpy(bytes[0..segment_magic.len], segment_magic);
    writeU16(&bytes, segment_format_version_at, header.format_version);
    writeU16(&bytes, segment_header_size_at, header.header_bytes);
    writeU64(&bytes, segment_instance_at, header.instance);
    writeU64(&bytes, segment_index_at, header.index);
    writeU64(&bytes, segment_created_wall_at, header.created_wall_ms);
    writeU64(&bytes, segment_capacity_at, header.capacity);
    writeU64(&bytes, segment_cursor_at, packCursor(header.cursor));
    writeU64(&bytes, segment_overflowed_at, header.overflowed);
    writeU64(&bytes, segment_dropped_at, header.dropped);
    return bytes;
}

pub fn decodeSegmentHeader(bytes: []const u8) SegmentHeaderError!SegmentHeader {
    if (bytes.len < segment_header_bytes) return error.TooShort;
    if (!std.mem.eql(u8, bytes[0..segment_magic.len], segment_magic)) return error.BadMagic;
    return .{
        .format_version = readU16(bytes, segment_format_version_at),
        .header_bytes = readU16(bytes, segment_header_size_at),
        .instance = readU64(bytes, segment_instance_at),
        .index = readU64(bytes, segment_index_at),
        .created_wall_ms = readU64(bytes, segment_created_wall_at),
        .capacity = readU64(bytes, segment_capacity_at),
        .cursor = unpackCursor(readU64(bytes, segment_cursor_at)),
        .overflowed = readU64(bytes, segment_overflowed_at),
        .dropped = readU64(bytes, segment_dropped_at),
    };
}

pub const FrameHeader = struct {
    payload_len: u32,
    kind: u16,
    flags: u16,
    thread: u32,
    reservation_index: u32,
    seq: u64,
    mono_ns: u64,
    wall_ms: u64,
};

pub const FrameHeaderError = error{ TooShort, BadMagic, BadHeaderCrc, PayloadTooLong };

pub fn encodeFrameHeader(header: FrameHeader) [frame_header_bytes]u8 {
    var bytes: [frame_header_bytes]u8 = @splat(0);
    writeU32(&bytes, frame_magic_at, frame_magic);
    writeU32(&bytes, frame_payload_len_at, header.payload_len);
    writeU16(&bytes, frame_kind_at, header.kind);
    writeU16(&bytes, frame_flags_at, header.flags);
    writeU32(&bytes, frame_thread_at, header.thread);
    writeU32(&bytes, frame_reservation_at, header.reservation_index);
    writeU64(&bytes, frame_seq_at, header.seq);
    writeU64(&bytes, frame_mono_at, header.mono_ns);
    writeU64(&bytes, frame_wall_at, header.wall_ms);
    writeU32(&bytes, frame_crc_at, headerCrc(&bytes));
    return bytes;
}

pub fn decodeFrameHeader(bytes: []const u8) FrameHeaderError!FrameHeader {
    if (bytes.len < frame_header_bytes) return error.TooShort;
    if (readU32(bytes, frame_magic_at) != frame_magic) return error.BadMagic;
    if (readU32(bytes, frame_crc_at) != headerCrc(bytes)) return error.BadHeaderCrc;
    const payload_len = readU32(bytes, frame_payload_len_at);
    if (payload_len > max_payload_bytes) return error.PayloadTooLong;
    return .{
        .payload_len = payload_len,
        .kind = readU16(bytes, frame_kind_at),
        .flags = readU16(bytes, frame_flags_at),
        .thread = readU32(bytes, frame_thread_at),
        .reservation_index = readU32(bytes, frame_reservation_at),
        .seq = readU64(bytes, frame_seq_at),
        .mono_ns = readU64(bytes, frame_mono_at),
        .wall_ms = readU64(bytes, frame_wall_at),
    };
}

fn headerCrc(bytes: []const u8) u32 {
    return crc32c.hash(bytes[frame_crc_covers_from..frame_header_bytes]);
}

fn payloadCrc(payload: []const u8) u32 {
    return crc32c.hash(payload);
}

pub fn encodeTrailer(payload: []const u8) u64 {
    return @as(u64, commit_magic) | (@as(u64, payloadCrc(payload)) << 32);
}

pub fn trailerCommits(word: u64, payload: []const u8) bool {
    return @as(u32, @truncate(word)) == commit_magic and
        @as(u32, @truncate(word >> 32)) == payloadCrc(payload);
}

pub const EncodeError = error{ NoSpace, LengthMismatch, PayloadTooLong };

pub fn encodeFrame(out: []u8, header: FrameHeader, payload: []const u8) EncodeError!usize {
    if (payload.len > max_payload_bytes) return error.PayloadTooLong;
    if (header.payload_len != payload.len) return error.LengthMismatch;
    const total = frameBytes(payload.len);
    if (out.len < total) return error.NoSpace;
    const encoded_header = encodeFrameHeader(header);
    @memcpy(out[0..frame_header_bytes], &encoded_header);
    const payload_end = frame_header_bytes + payload.len;
    @memcpy(out[frame_header_bytes..payload_end], payload);
    const padded_end = frame_header_bytes + align8(payload.len);
    @memset(out[payload_end..padded_end], 0);
    writeU64(out, padded_end, encodeTrailer(payload));
    return total;
}

pub const Piece = struct {
    start: usize,
    end: usize,
    flags: u16,
};

pub const Splitter = struct {
    payload_len: usize,
    start: usize = 0,
    finished: bool = false,

    pub fn next(self: *Splitter) ?Piece {
        if (self.finished) return null;
        const end = @min(self.payload_len, self.start + max_payload_bytes);
        const piece: Piece = .{
            .start = self.start,
            .end = end,
            .flags = if (end < self.payload_len) flag_continues else 0,
        };
        self.start = end;
        self.finished = end == self.payload_len;
        return piece;
    }
};

pub fn splitPayload(payload_len: usize) Splitter {
    return .{ .payload_len = payload_len };
}

fn readU16(bytes: []const u8, at: usize) u16 {
    return std.mem.readInt(u16, bytes[at..][0..2], .little);
}

fn readU32(bytes: []const u8, at: usize) u32 {
    return std.mem.readInt(u32, bytes[at..][0..4], .little);
}

fn readU64(bytes: []const u8, at: usize) u64 {
    return std.mem.readInt(u64, bytes[at..][0..8], .little);
}

fn writeU16(bytes: []u8, at: usize, value: u16) void {
    std.mem.writeInt(u16, bytes[at..][0..2], value, .little);
}

fn writeU32(bytes: []u8, at: usize, value: u32) void {
    std.mem.writeInt(u32, bytes[at..][0..4], value, .little);
}

fn writeU64(bytes: []u8, at: usize, value: u64) void {
    std.mem.writeInt(u64, bytes[at..][0..8], value, .little);
}
