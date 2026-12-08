const std = @import("std");
const debug_trace = @import("../shared/debug_trace.zig");
const text_utils = @import("../shared/text_utils.zig");
const tool_result_cut_marker = @import("../shared/tool_result_cut_marker.zig");
const types = @import("../shared/types.zig");
const Allocator = std.mem.Allocator;

pub const default_max_tool_result_bytes: usize = 64 * 1024;
pub const min_configured_tool_result_bytes: usize = 1024;

pub fn resolveMaxToolResultBytes(setting: ?usize, default_value: usize) usize {
    return setting orelse default_value;
}

pub const PreparedModelOutput = struct {
    model_output: []u8,
    truncated: bool,
};

pub fn prepareSanitizedOutput(
    alloc: Allocator,
    raw: []const u8,
) error{OutOfMemory}![]u8 {
    var scratch_impl = std.heap.ArenaAllocator.init(alloc);
    defer scratch_impl.deinit();
    const sanitized = try text_utils.sanitizeModelText(scratch_impl.allocator(), raw);
    return alloc.dupe(u8, sanitized);
}

pub fn prepareModelOutput(
    alloc: Allocator,
    tool_name: []const u8,
    raw: []const u8,
    max_bytes: usize,
) error{OutOfMemory}![]const u8 {
    return (try prepareModelOutputWithTruncation(
        alloc,
        tool_name,
        raw,
        max_bytes,
    )).model_output;
}

pub fn prepareModelOutputWithTruncation(
    alloc: Allocator,
    tool_name: []const u8,
    raw: []const u8,
    max_bytes: usize,
) error{OutOfMemory}!PreparedModelOutput {
    var scratch_impl = std.heap.ArenaAllocator.init(alloc);
    defer scratch_impl.deinit();
    const scratch = scratch_impl.allocator();

    const sanitized = try text_utils.sanitizeModelText(scratch, raw);
    if (sanitized.len <= max_bytes) return .{
        .model_output = try alloc.dupe(u8, sanitized),
        .truncated = false,
    };
    const capped = try truncateText(scratch, .{
        .text = sanitized,
        .max_bytes = max_bytes,
        .marker = try scratch.print(
            tool_result_cut_marker.cut_marker_format,
            .{ tool_name, sanitized.len, max_bytes },
        ),
        .trace_scope = "tool",
        .trace_label = tool_name,
    });
    return .{
        .model_output = try alloc.dupe(u8, capped),
        .truncated = true,
    };
}

pub fn modelProjectionPreservesText(
    request_scratch: Allocator,
    raw: []const u8,
) error{OutOfMemory}!bool {
    const sanitized = try text_utils.sanitizeModelText(request_scratch, raw);
    return std.mem.eql(u8, raw, sanitized);
}

pub const PreparedInlineResult = struct {
    model_output: []u8,
    memory: types.ToolResultMemory,
};

pub fn prepareInlineResult(
    alloc: Allocator,
    tool_name: []const u8,
    raw_output: []const u8,
    max_bytes: usize,
) error{OutOfMemory}!PreparedInlineResult {
    const prepared = try prepareModelOutputWithTruncation(
        alloc,
        tool_name,
        raw_output,
        max_bytes,
    );
    return .{
        .model_output = prepared.model_output,
        .memory = .{
            .output_handle = null,
            .preview = null,
            .output_bytes = raw_output.len,
            .stored_output_bytes = prepared.model_output.len,
            .truncated = prepared.truncated,
        },
    };
}

pub const TruncateOptions = struct {
    text: []const u8,
    max_bytes: usize,
    marker: []const u8,
    trace_scope: []const u8 = "tool",
    trace_label: []const u8 = "result",
};

pub const TruncatedParts = struct {
    kept: []const u8,
    cut: bool,
};

pub fn truncatedParts(text: []const u8, max_bytes: usize, marker: []const u8) TruncatedParts {
    if (text.len <= max_bytes) return .{ .kept = text, .cut = false };
    const prefix_cap = if (max_bytes > marker.len) max_bytes - marker.len else 0;
    return .{ .kept = text[0..text_utils.utf8BackwardBoundary(text, prefix_cap)], .cut = true };
}

pub fn truncateText(arena: std.mem.Allocator, opts: TruncateOptions) ![]const u8 {
    const parts = truncatedParts(opts.text, opts.max_bytes, opts.marker);
    if (!parts.cut) return parts.kept;

    debug_trace.logfDynamic(
        opts.trace_scope,
        "model-facing tool result truncated label={s} original_bytes={d} cap_bytes={d}",
        .{ opts.trace_label, opts.text.len, opts.max_bytes },
    );

    if (parts.kept.len == 0) return try arena.dupe(u8, opts.marker);
    return try std.mem.concat(arena, u8, &.{ parts.kept, opts.marker });
}
