const std = @import("std");
const types = @import("../shared/types.zig");
const text_utils = @import("../shared/text_utils.zig");
const Allocator = std.mem.Allocator;

pub const max_encoded_image_bytes: usize = 5 * 1024 * 1024;
pub const max_result_frame_bytes: usize = 8 * 1024 * 1024;
pub const max_tool_images: usize = 8;
pub const max_source_ref_bytes: usize = 512;
pub const Error = Allocator.Error || error{ InvalidImage, ImageLimitExceeded, UnsupportedImageType };

pub fn validSourceRef(source_ref: []const u8) bool {
    if (source_ref.len == 0 or source_ref.len > max_source_ref_bytes or !std.unicode.utf8ValidateSlice(source_ref)) return false;
    for (source_ref) |byte| if (byte < 0x20 or byte == 0x7f) return false;
    return true;
}

pub const ImageList = struct {
    alloc: Allocator,
    items: std.ArrayList(types.ToolImage) = .empty,
    encoded_bytes: usize = 0,

    pub fn deinit(self: *ImageList) void {
        for (self.items.items) |item| {
            self.alloc.free(item.data);
            self.alloc.free(item.mime_type);
            if (item.source_ref) |source_ref| self.alloc.free(source_ref);
        }
        self.items.deinit(self.alloc);
    }

    pub fn append(self: *ImageList, data: []const u8, mime_type: []const u8) Error!void {
        return self.appendWithSourceRef(data, mime_type, null);
    }

    fn appendWithSourceRef(self: *ImageList, data: []const u8, mime_type: []const u8, source_ref: ?[]const u8) Error!void {
        if (self.items.items.len >= max_tool_images or data.len > max_result_frame_bytes -| self.encoded_bytes) return error.ImageLimitExceeded;
        if (source_ref) |value| if (!validSourceRef(value)) return error.InvalidImage;
        if (data.len == 0) {
            if (source_ref == null) return error.ImageLimitExceeded;
            if (!supportedMediaType(mime_type)) return error.UnsupportedImageType;
        } else try validateImage(self.alloc, data, mime_type);
        const owned_data = try self.alloc.dupe(u8, data);
        errdefer self.alloc.free(owned_data);
        const owned_type = try self.alloc.dupe(u8, mime_type);
        errdefer self.alloc.free(owned_type);
        const owned_ref = if (source_ref) |value| try self.alloc.dupe(u8, value) else null;
        errdefer if (owned_ref) |value| self.alloc.free(value);
        try self.items.append(self.alloc, .{ .data = owned_data, .mime_type = owned_type, .source_ref = owned_ref });
        self.encoded_bytes += data.len;
    }

    pub fn take(self: *ImageList) Allocator.Error![]types.ToolImage {
        const images = try self.items.toOwnedSlice(self.alloc);
        self.encoded_bytes = 0;
        return images;
    }
};

pub fn parseToolImages(alloc: Allocator, content: []const std.json.Value) Error![]types.ToolImage {
    var images = ImageList{ .alloc = alloc };
    defer images.deinit();
    for (content) |item| {
        if (item != .object) continue;
        const kind = item.object.get("type") orelse continue;
        if (kind != .string) continue;
        const embedded = std.mem.eql(u8, kind.string, "resource");
        if (!embedded and !std.mem.eql(u8, kind.string, "image")) continue;
        const block = if (embedded) item.object.get("resource") orelse continue else item;
        if (block != .object) continue;
        const source_ref: ?[]const u8 = if (!embedded and block.object.get("sourceRef") != null) ref: {
            const value = block.object.get("sourceRef").?;
            if (value != .string or !validSourceRef(value.string)) return error.InvalidImage;
            break :ref value.string;
        } else null;
        const data = block.object.get(if (embedded) "blob" else "data") orelse {
            if (embedded) continue;
            if (source_ref == null) return error.InvalidImage;
            const mime_type = block.object.get("mimeType") orelse return error.InvalidImage;
            if (mime_type != .string or !supportedMediaType(mime_type.string)) return error.InvalidImage;
            try images.appendWithSourceRef("", mime_type.string, source_ref);
            continue;
        };
        const mime_type = block.object.get("mimeType") orelse {
            if (embedded) continue;
            return error.InvalidImage;
        };
        if (data != .string or mime_type != .string) return error.InvalidImage;
        if (!supportedMediaType(mime_type.string)) continue;
        try images.appendWithSourceRef(data.string, mime_type.string, source_ref);
    }
    return images.take();
}

pub fn supportedMediaType(mime_type: []const u8) bool {
    for ([_][]const u8{ "image/png", "image/jpeg", "image/gif", "image/webp" }) |supported| {
        if (std.mem.eql(u8, mime_type, supported)) return true;
    }
    return false;
}

pub fn validateImage(alloc: Allocator, encoded: []const u8, mime_type: []const u8) Error!void {
    if (encoded.len == 0 or encoded.len > max_encoded_image_bytes) return error.ImageLimitExceeded;
    const decoder = @import("../shared/base64_decode.zig").standard;
    const size = decoder.calcSizeForSlice(encoded) catch return error.InvalidImage;
    const bytes = try alloc.alloc(u8, size);
    defer alloc.free(bytes);
    decoder.decode(bytes, encoded) catch return error.InvalidImage;
    const detected = detectMediaTypeFromBytes(bytes) orelse return error.UnsupportedImageType;
    if (!std.mem.eql(u8, detected, mime_type)) return error.InvalidImage;
}

pub fn detectMediaTypeFromBytes(bytes: []const u8) ?[]const u8 {
    return switch (detectFormat(bytes) orelse return null) {
        .png => "image/png",
        .jpeg => "image/jpeg",
        .gif => "image/gif",
        .webp => "image/webp",
    };
}

const ImageFormat = enum { png, jpeg, gif, webp };

fn detectFormat(bytes: []const u8) ?ImageFormat {
    if (bytes.len >= 8 and std.mem.eql(u8, bytes[0..8], "\x89PNG\r\n\x1a\n")) return .png;
    if (bytes.len >= 3 and bytes[0] == 0xff and bytes[1] == 0xd8 and bytes[2] == 0xff) return .jpeg;
    if (bytes.len >= 6 and (std.mem.eql(u8, bytes[0..6], "GIF87a") or std.mem.eql(u8, bytes[0..6], "GIF89a"))) return .gif;
    if (bytes.len >= 12 and std.mem.eql(u8, bytes[0..4], "RIFF") and std.mem.eql(u8, bytes[8..12], "WEBP")) return .webp;
    return null;
}

pub const max_image_dimension: u32 = 2000;
pub const max_single_image_dimension: u32 = 8000;
pub const strict_image_count: usize = 20;

pub fn writeHostImageRecoveryNotice(writer: *std.Io.Writer, source_ref: []const u8, max_dimension: u32) std.Io.Writer.Error!void {
    try writer.writeAll("Host source reference: ");
    try text_utils.writeJsonCompact(source_ref, writer);
    try writer.print(". Use an available host-provided tool that accepts this reference to make a new copy at most {d} pixels per side and 5 MiB encoded, then return the copy as image data. If no suitable host tool or source is available, ask the user for a smaller image.]\n", .{max_dimension});
}

pub fn requestMaxDimension(image_count: usize) u32 {
    return if (image_count > strict_image_count) max_image_dimension else max_single_image_dimension;
}

pub fn countRequestImages(messages: []const types.ChatMessage) usize {
    var count: usize = 0;
    for (messages) |message| {
        count +|= message.images.len;
        if (message.tool_result_memory) |memory| count +|= memory.tool_images.len;
    }
    return count;
}

pub fn encodedImageBytes(raw_bytes: usize) ?usize {
    const groups = @divTrunc(std.math.add(usize, raw_bytes, 2) catch return null, 3);
    return std.math.mul(usize, groups, 4) catch null;
}

pub fn fitsEncodedImageLimit(raw_bytes: usize) bool {
    const encoded = encodedImageBytes(raw_bytes) orelse return false;
    return encoded <= max_encoded_image_bytes;
}

pub const Dimensions = struct {
    width: u32,
    height: u32,

    pub fn exceeds(self: Dimensions, limit: u32) bool {
        return self.width > limit or self.height > limit;
    }
};

pub fn imageDimensions(bytes: []const u8) ?Dimensions {
    return dimensionsFrom(.{ .raw = bytes });
}

pub fn encodedImageDimensions(encoded: []const u8) ?Dimensions {
    return dimensionsFrom(.{ .base64 = encoded });
}

pub const PositionalReader = struct {
    context: *const anyopaque,
    read_at: *const fn (context: *const anyopaque, offset: u64, buffer: []u8) []const u8,
};

pub fn positionalImageDimensions(reader: PositionalReader) ?Dimensions {
    return dimensionsFrom(.{ .positional = reader });
}

const ImageBytes = union(enum) {
    raw: []const u8,
    base64: []const u8,
    positional: PositionalReader,

    fn read(self: ImageBytes, offset: usize, buffer: []u8) []const u8 {
        switch (self) {
            .raw => |bytes| {
                if (offset >= bytes.len) return buffer[0..0];
                const count = @min(buffer.len, bytes.len - offset);
                @memcpy(buffer[0..count], bytes[offset..][0..count]);
                return buffer[0..count];
            },
            .base64 => |encoded| return readBase64(encoded, offset, buffer),
            .positional => |reader| return reader.read_at(reader.context, offset, buffer),
        }
    }
};

fn readBase64(encoded: []const u8, offset: usize, buffer: []u8) []const u8 {
    var written: usize = 0;
    var group = offset / 3;
    var skip = offset % 3;
    while (written < buffer.len) : (group += 1) {
        const start = std.math.mul(usize, group, 4) catch break;
        if (start >= encoded.len or encoded.len - start < 4) break;
        const quad = encoded[start..][0..4];
        var decoded: [3]u8 = undefined;
        const decoder = @import("../shared/base64_decode.zig").standard;
        const decoded_len = decoder.calcSizeForSlice(quad) catch break;
        decoder.decode(decoded[0..decoded_len], quad) catch break;
        if (skip < decoded_len) {
            const count = @min(decoded_len - skip, buffer.len - written);
            @memcpy(buffer[written..][0..count], decoded[skip..][0..count]);
            written += count;
        }
        skip = 0;
        if (decoded_len < 3) break;
    }
    return buffer[0..written];
}

const header_probe_bytes = 30;
const max_jpeg_segments = 4096;

fn dimensionsFrom(source: ImageBytes) ?Dimensions {
    var header_buffer: [header_probe_bytes]u8 = undefined;
    const header = source.read(0, &header_buffer);
    return switch (detectFormat(header) orelse return null) {
        .png => pngDimensions(header),
        .jpeg => jpegDimensions(source),
        .gif => gifDimensions(header),
        .webp => webpDimensions(header),
    };
}

fn nonZero(width: u32, height: u32) ?Dimensions {
    if (width == 0 or height == 0) return null;
    return .{ .width = width, .height = height };
}

fn pngDimensions(header: []const u8) ?Dimensions {
    if (header.len < 24 or !std.mem.eql(u8, header[12..16], "IHDR")) return null;
    return nonZero(
        std.mem.readInt(u32, header[16..20], .big),
        std.mem.readInt(u32, header[20..24], .big),
    );
}

fn gifDimensions(header: []const u8) ?Dimensions {
    if (header.len < 10) return null;
    return nonZero(
        std.mem.readInt(u16, header[6..8], .little),
        std.mem.readInt(u16, header[8..10], .little),
    );
}

fn webpDimensions(header: []const u8) ?Dimensions {
    if (header.len < 16) return null;
    const chunk = header[12..16];
    if (std.mem.eql(u8, chunk, "VP8 ")) {
        if (header.len < 30 or !std.mem.eql(u8, header[23..26], "\x9d\x01\x2a")) return null;
        return nonZero(
            std.mem.readInt(u16, header[26..28], .little) & 0x3fff,
            std.mem.readInt(u16, header[28..30], .little) & 0x3fff,
        );
    }
    if (std.mem.eql(u8, chunk, "VP8L")) {
        if (header.len < 25 or header[20] != 0x2f) return null;
        const bits = std.mem.readInt(u32, header[21..25], .little);
        return nonZero((bits & 0x3fff) + 1, ((bits >> 14) & 0x3fff) + 1);
    }
    if (std.mem.eql(u8, chunk, "VP8X")) {
        if (header.len < 30) return null;
        return nonZero(
            @as(u32, std.mem.readInt(u24, header[24..27], .little)) + 1,
            @as(u32, std.mem.readInt(u24, header[27..30], .little)) + 1,
        );
    }
    return null;
}

fn isJpegStartOfFrame(marker: u8) bool {
    return switch (marker) {
        0xc0...0xc3, 0xc5...0xc7, 0xc9...0xcb, 0xcd...0xcf => true,
        else => false,
    };
}

fn jpegDimensions(source: ImageBytes) ?Dimensions {
    var offset: usize = 2;
    for (0..max_jpeg_segments) |_| {
        var segment_buffer: [9]u8 = undefined;
        const segment = source.read(offset, &segment_buffer);
        if (segment.len < 2 or segment[0] != 0xff) return null;
        const marker = segment[1];
        switch (marker) {
            0xff => offset += 1,
            0x01, 0xd0...0xd8 => offset += 2,
            0xd9, 0xda => return null,
            else => {
                if (segment.len < 4) return null;
                const length = std.mem.readInt(u16, segment[2..4], .big);
                if (length < 2) return null;
                if (isJpegStartOfFrame(marker)) {
                    if (segment.len < 9) return null;
                    return nonZero(
                        std.mem.readInt(u16, segment[7..9], .big),
                        std.mem.readInt(u16, segment[5..7], .big),
                    );
                }
                offset = std.math.add(usize, offset, 2 + @as(usize, length)) catch return null;
            },
        }
    }
    return null;
}

pub fn testPngHeader(width: u32, height: u32) [24]u8 {
    var bytes: [24]u8 = undefined;
    @memcpy(bytes[0..16], "\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR");
    std.mem.writeInt(u32, bytes[16..20], width, .big);
    std.mem.writeInt(u32, bytes[20..24], height, .big);
    return bytes;
}

const test_jpeg_template = "\xff\xd8" ++
    "\xff\xe0\x00\x10JFIF\x00\x01\x01\x00\x00\x01\x00\x01\x00\x00" ++
    "\xff\xc4\x00\x04\x00\x00" ++
    "\xff" ++
    "\xff\xc2\x00\x11\x08\x00\x00\x00\x00\x03\x01\x22\x00\x02\x11\x01\x03\x11\x01" ++
    "\xff\xd9";
const test_jpeg_frame_offset = 27;

pub fn testJpeg(width: u16, height: u16) [test_jpeg_template.len]u8 {
    var bytes = test_jpeg_template.*;
    std.mem.writeInt(u16, bytes[test_jpeg_frame_offset + 5 ..][0..2], height, .big);
    std.mem.writeInt(u16, bytes[test_jpeg_frame_offset + 7 ..][0..2], width, .big);
    return bytes;
}

pub fn testJpegBehindMetadata(alloc: Allocator, width: u16, height: u16) ![]u8 {
    const segment_count = 6;
    const segment_len: usize = 2 + 65535;
    const frame = testJpeg(width, height);
    const bytes = try alloc.alloc(u8, 2 + segment_count * segment_len + frame.len - 2);
    @memcpy(bytes[0..2], "\xff\xd8");
    for (0..segment_count) |index| {
        const segment = bytes[2 + index * segment_len ..][0..segment_len];
        @memset(segment, 0);
        @memcpy(segment[0..4], "\xff\xe1\xff\xff");
    }
    @memcpy(bytes[2 + segment_count * segment_len ..], frame[2..]);
    return bytes;
}
