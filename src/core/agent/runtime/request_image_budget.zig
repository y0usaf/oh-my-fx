const std = @import("std");
const fmt_rt = @import("../../shared/fmt_rt.zig");
const types = @import("../../shared/types.zig");
const image_attachments = @import("../../images/image_attachments.zig");
const utf8PrefixLength = @import("../../config/context_limits.zig").utf8PrefixLength;

const Allocator = std.mem.Allocator;
const ChatMessage = types.ChatMessage;

pub const default_max_request_bytes: usize = 30 * 1024 * 1024;
pub const default_max_request_images: usize = 100;
const notice_reserve_bytes: usize = 320;

pub const Limits = struct {
    max_request_bytes: usize = default_max_request_bytes,
    max_images: usize = default_max_request_images,
};

pub fn maxRequestBytes(learned: ?usize, transport: ?usize) usize {
    const limit = learned orelse default_max_request_bytes;
    return if (transport) |cap| @min(limit, cap) else limit;
}

pub fn oldestImagesToWithhold(image_bytes: []const usize, request_bytes: usize, limits: Limits) usize {
    var withheld: usize = 0;
    var bytes = request_bytes;
    while (withheld < image_bytes.len) : (withheld += 1) {
        if (image_bytes.len - withheld <= limits.max_images and bytes <= limits.max_request_bytes) break;
        bytes = (bytes -| image_bytes[withheld]) +| notice_reserve_bytes;
    }
    return withheld;
}

pub const Projection = struct {
    messages: []const ChatMessage,
    withheld: usize = 0,
};

pub fn withholdOldestImages(
    arena: Allocator,
    messages: []const ChatMessage,
    request_bytes: usize,
    limits: Limits,
    tool_text_limit: usize,
) Allocator.Error!Projection {
    const sizes = try imageSizes(arena, messages);
    return withhold(arena, messages, oldestImagesToWithhold(sizes, request_bytes, limits), tool_text_limit);
}

pub fn blockCut(sizes: []const usize, minimal: usize, limits: Limits) usize {
    if (minimal == 0 or minimal >= sizes.len) return minimal;
    const block_images = @max(1, limits.max_images / 4);
    const block_bytes = @max(1, limits.max_request_bytes / 4);
    var count: usize = 0;
    var bytes: usize = 0;
    for (sizes, 0..) |size, index| {
        count += 1;
        bytes +|= size;
        if (count < block_images and bytes < block_bytes) continue;
        const end = index + 1;
        if (end >= sizes.len) return minimal;
        if (end >= minimal) return end;
        count = 0;
        bytes = 0;
    }
    return minimal;
}

pub fn largestRequestBytes(learned: ?usize) usize {
    return @max(default_max_request_bytes, learned orelse 0);
}

pub fn withholdImagesPastLimit(
    arena: Allocator,
    messages: []const ChatMessage,
    max_request_bytes: usize,
    tool_text_limit: usize,
) Allocator.Error!Projection {
    const sizes = try imageSizes(arena, messages);
    var images_bytes: usize = 0;
    for (sizes) |size| images_bytes +|= size;
    const withheld = oldestImagesToWithhold(sizes, images_bytes, .{ .max_request_bytes = max_request_bytes });
    return withhold(arena, messages, withheld, tool_text_limit);
}

pub fn imageSizes(arena: Allocator, messages: []const ChatMessage) Allocator.Error![]const usize {
    var sizes: std.ArrayList(usize) = .empty;
    for (messages) |message| {
        for (message.images) |image| {
            try sizes.append(arena, image_attachments.attachmentEncodedBytes(image) orelse 0);
        }
        if (message.tool_result_memory) |memory| {
            for (memory.tool_images) |image| try sizes.append(arena, image.data.len);
        }
    }
    return sizes.items;
}

pub fn withhold(arena: Allocator, messages: []const ChatMessage, withheld: usize, tool_text_limit: usize) Allocator.Error!Projection {
    if (withheld == 0) return .{ .messages = messages };

    const projected = try arena.dupe(ChatMessage, messages);
    var remaining = withheld;
    for (projected) |*message| {
        if (remaining == 0) break;
        if (message.images.len > 0) {
            const count = @min(remaining, message.images.len);
            var notice: std.Io.Writer.Allocating = .init(arena);
            for (message.images[0..count]) |image| writeAttachmentNotice(&notice.writer, image) catch return error.OutOfMemory;
            message.images = message.images[count..];
            message.content = try std.mem.concat(arena, u8, &.{ notice.written(), message.content orelse "" });
            remaining -= count;
        }
        if (remaining == 0) break;
        if (message.tool_result_memory) |*memory| {
            if (memory.tool_images.len == 0) continue;
            const count = @min(remaining, memory.tool_images.len);
            const notice = try toolImagesNotice(arena, count, memory.tool_image_handle);
            memory.tool_images = memory.tool_images[count..];
            message.content = try prependNotice(arena, notice, message.content orelse "", tool_text_limit);
            remaining -= count;
        }
    }
    return .{ .messages = projected, .withheld = withheld };
}

fn writeAttachmentNotice(writer: *std.Io.Writer, image: types.ImageAttachment) std.Io.Writer.Error!void {
    try fmt_rt.print(writer, "[Image #{d} not sent to keep the request under the provider's size limit.", .{image.id});
    if (image_attachments.savedImagePath(image)) |path| try fmt_rt.print(writer, " The original is saved at {s}; read_file it to see it again.", .{path});
    try writer.writeAll("]\n");
}

fn toolImagesNotice(arena: Allocator, count: usize, handle: ?[]const u8) Allocator.Error![]u8 {
    const subject = if (count == 1) "1 image" else try fmt_rt.allocPrint(arena, "{d} images", .{count});
    if (handle) |value| {
        const object = if (count == 1) "it" else "them";
        return fmt_rt.allocPrint(arena, "[{s} from this result not sent to keep the request under the provider's size limit. Use read_tool_result with handle {s} to load {s} again.]\n", .{ subject, value, object });
    }
    return fmt_rt.allocPrint(arena, "[{s} from this result not sent to keep the request under the provider's size limit.]\n", .{subject});
}

fn prependNotice(arena: Allocator, notice: []const u8, content: []const u8, limit: usize) Allocator.Error![]u8 {
    const notice_keep = utf8PrefixLength(notice, limit);
    const keep = utf8PrefixLength(content, limit -| notice.len);
    return std.mem.concat(arena, u8, &.{ notice[0..notice_keep], content[0..keep] });
}
