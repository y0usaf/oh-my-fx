const std = @import("std");
const testing = std.testing;
const format = @import("format.zig");

const hole_scan_step_bytes: usize = 8;

pub const VersionStatus = enum { current, newer };

pub const Frame = struct {
    offset: u64,
    kind: u16,
    flags: u16,
    thread: u32,
    reservation_index: u32,
    seq: u64,
    mono_ns: u64,
    wall_ms: u64,
    payload: []const u8,
};

pub const TornFrame = struct {
    offset: u64,
    reservation_index: u32,
    seq: u64,
};

pub const Hole = struct {
    offset: u64,
    len: u64,
};

pub const Result = struct {
    version_status: VersionStatus,
    frames: std.ArrayList(Frame),
    torn: std.ArrayList(TornFrame),
    holes: std.ArrayList(Hole),
    missing: u64,
    overflowed: u64,
    dropped: u64,

    pub fn deinit(self: *Result, gpa: std.mem.Allocator) void {
        self.frames.deinit(gpa);
        self.torn.deinit(gpa);
        self.holes.deinit(gpa);
        self.* = undefined;
    }
};

pub const ReadError = format.SegmentHeaderError || error{ UnsupportedVersion, BadHeaderBytes } || std.mem.Allocator.Error;

pub fn read(gpa: std.mem.Allocator, bytes: []const u8) ReadError!Result {
    const header = try format.decodeSegmentHeader(bytes);
    if (header.format_version > format.format_version) return newerResult();
    if (header.format_version != format.format_version) return error.UnsupportedVersion;
    if (header.header_bytes != format.segment_header_bytes) return error.BadHeaderBytes;
    return readCurrent(gpa, bytes, header);
}

fn newerResult() Result {
    return .{
        .version_status = .newer,
        .frames = .empty,
        .torn = .empty,
        .holes = .empty,
        .missing = 0,
        .overflowed = 0,
        .dropped = 0,
    };
}

fn readCurrent(gpa: std.mem.Allocator, bytes: []const u8, header: format.SegmentHeader) std.mem.Allocator.Error!Result {
    var result: Result = .{
        .version_status = .current,
        .frames = .empty,
        .torn = .empty,
        .holes = .empty,
        .missing = 0,
        .overflowed = header.overflowed,
        .dropped = header.dropped,
    };
    errdefer result.deinit(gpa);

    const end = walkEnd(bytes.len, header);
    var offset: usize = format.segment_header_bytes;
    while (offset < end) {
        offset = try step(gpa, &result, bytes, offset, end);
    }
    result.missing = missingFrames(header, result.frames.items.len + result.torn.items.len);
    return result;
}

fn walkEnd(byte_count: usize, header: format.SegmentHeader) usize {
    const limit = @min(header.cursor.offset, header.capacity, @as(u64, byte_count));
    return @intCast(limit);
}

fn step(gpa: std.mem.Allocator, result: *Result, bytes: []const u8, offset: usize, end: usize) std.mem.Allocator.Error!usize {
    if (validHeaderAt(bytes, offset, end)) |frame_header| {
        try recordFrame(gpa, result, bytes, offset, frame_header);
        return offset + format.frameBytes(frame_header.payload_len);
    }
    const next = nextValidHeader(bytes, offset + hole_scan_step_bytes, end);
    try result.holes.append(gpa, .{ .offset = @intCast(offset), .len = @intCast(next - offset) });
    return next;
}

fn validHeaderAt(bytes: []const u8, offset: usize, end: usize) ?format.FrameHeader {
    const header = format.decodeFrameHeader(bytes[offset..end]) catch return null;
    if (offset + format.frameBytes(header.payload_len) > end) return null;
    return header;
}

fn nextValidHeader(bytes: []const u8, start: usize, end: usize) usize {
    var position = start;
    while (position < end) : (position += hole_scan_step_bytes) {
        if (validHeaderAt(bytes, position, end) != null) return position;
    }
    return end;
}

fn recordFrame(gpa: std.mem.Allocator, result: *Result, bytes: []const u8, offset: usize, header: format.FrameHeader) std.mem.Allocator.Error!void {
    const payload_start = offset + format.frame_header_bytes;
    const payload = bytes[payload_start .. payload_start + header.payload_len];
    const trailer_at = offset + format.frameBytes(header.payload_len) - format.frame_trailer_bytes;
    const trailer = std.mem.readInt(u64, bytes[trailer_at..][0..8], .little);
    if (!format.trailerCommits(trailer, payload)) {
        try result.torn.append(gpa, .{
            .offset = @intCast(offset),
            .reservation_index = header.reservation_index,
            .seq = header.seq,
        });
        return;
    }
    try result.frames.append(gpa, .{
        .offset = @intCast(offset),
        .kind = header.kind,
        .flags = header.flags,
        .thread = header.thread,
        .reservation_index = header.reservation_index,
        .seq = header.seq,
        .mono_ns = header.mono_ns,
        .wall_ms = header.wall_ms,
        .payload = payload,
    });
}

fn missingFrames(header: format.SegmentHeader, counted: usize) u64 {
    const accounted = header.overflowed +| @as(u64, counted);
    return @as(u64, header.cursor.count) -| accounted;
}
