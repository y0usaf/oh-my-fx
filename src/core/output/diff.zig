const std = @import("std");
const debug_trace = @import("../shared/debug_trace.zig");
const shared_theme = @import("../shared/theme.zig");
const text_utils = @import("../shared/text_utils.zig");
const types = @import("../shared/types.zig");

const Allocator = std.mem.Allocator;

pub const max_preview_lines: usize = 6;
pub const max_encoded_path_bytes: usize = 4 * 1024;
pub const max_encoded_label_bytes: usize = 4 * 1024;
pub const max_encoded_line_bytes: usize = 4 * 1024;
pub const max_encoded_preview_bytes: usize = 24 * 1024;
pub const max_request_projection_bytes: usize = 32 * 1024;

pub const LineOp = enum(u8) { equal, add, remove };

pub const EditKind = enum(u8) { edited, added };

pub const diff_block_start_prefix: []const u8 = "\x1b]9050;";
pub const diff_block_end_prefix: []const u8 = "\x1b]9051;";
const osc_bell: u8 = 0x07;
const trailing_newline_added_marker = "(trailing newline added)";
const trailing_newline_removed_marker = "(trailing newline removed)";

pub const DiffEntry = struct {
    id: u32,
    full: ?FullDiff = null,
    deferred: ?DeferredFullDiff = null,

    pub fn deinit(self: *DiffEntry, alloc: Allocator) void {
        if (self.full) |full| full.deinit(alloc);
        if (self.deferred) |deferred| deferred.deinit(alloc);
    }
};

pub const DeferredFullDiff = struct {
    call_id: []u8,
    content_handle: []u8,
    lifecycle_id: types.ToolLifecycleId,

    pub fn clone(
        alloc: Allocator,
        call_id: []const u8,
        content_handle: []const u8,
        lifecycle_id: types.ToolLifecycleId,
    ) !DeferredFullDiff {
        const owned_call = try alloc.dupe(u8, call_id);
        errdefer alloc.free(owned_call);
        const owned_handle = try alloc.dupe(u8, content_handle);
        errdefer alloc.free(owned_handle);
        const lifecycle_call = try alloc.dupe(u8, lifecycle_id.call_id);
        return .{
            .call_id = owned_call,
            .content_handle = owned_handle,
            .lifecycle_id = .{ .turn_id = lifecycle_id.turn_id, .call_id = lifecycle_call },
        };
    }

    pub fn deinit(self: DeferredFullDiff, alloc: Allocator) void {
        alloc.free(self.call_id);
        alloc.free(self.content_handle);
        alloc.free(@constCast(self.lifecycle_id.call_id));
    }

    pub fn matches(self: DeferredFullDiff, lifecycle_id: types.ToolLifecycleId) bool {
        return self.lifecycle_id.turn_id == lifecycle_id.turn_id and
            std.mem.eql(u8, self.lifecycle_id.call_id, lifecycle_id.call_id);
    }
};

pub const FullDiff = struct {
    content: []u8,
    lifecycle_id: types.ToolLifecycleId,

    pub fn deinit(self: FullDiff, alloc: Allocator) void {
        alloc.free(self.content);
        alloc.free(@constCast(self.lifecycle_id.call_id));
    }
};

pub const DiffEntryPayload = struct {
    preview: []u8,
    additions: u32 = 0,
    deletions: u32 = 0,
    full: ?FullDiff = null,
    deferred: ?DeferredFullDiff = null,
};

pub fn freeDiffEntryPayload(alloc: Allocator, payload: DiffEntryPayload) void {
    alloc.free(payload.preview);
    if (payload.full) |full| full.deinit(alloc);
    if (payload.deferred) |deferred| deferred.deinit(alloc);
}

pub fn wrapWithMarkers(alloc: Allocator, id: u32, content: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);

    var id_buf: [16]u8 = undefined;
    const id_str = try std.mem.print(&id_buf, "{d}", .{id});

    try out.appendSlice(alloc, diff_block_start_prefix);
    try out.appendSlice(alloc, id_str);
    try out.append(alloc, osc_bell);
    try out.appendSlice(alloc, content);
    try out.appendSlice(alloc, diff_block_end_prefix);
    try out.appendSlice(alloc, id_str);
    try out.append(alloc, osc_bell);
    return out.toOwnedSlice(alloc);
}

pub fn markedDiffBlockId(bytes: []const u8) ?u32 {
    if (!std.mem.startsWith(u8, bytes, diff_block_start_prefix)) return null;
    const id_start = diff_block_start_prefix.len;
    const bell_pos = std.mem.findScalarPos(u8, bytes, id_start, osc_bell) orelse
        return null;
    const id_digits = bytes[id_start..bell_pos];
    const id = std.fmt.parseInt(u32, id_digits, 10) catch return null;

    var end_marker: [32]u8 = undefined;
    const end = std.mem.print(
        &end_marker,
        "{s}{s}{c}",
        .{ diff_block_end_prefix, id_digits, osc_bell },
    ) catch return null;
    if (!std.mem.endsWith(u8, bytes, end)) return null;
    return id;
}

pub const DiffLine = struct {
    op: LineOp,
    old_num: ?u32 = null,
    new_num: ?u32 = null,
    text: []const u8,
};

pub const PreviewOptions = struct {
    max_lines: usize = max_preview_lines,
    max_indexed_lines: usize = canonical_max_indexed_lines,
    max_matrix_cells: usize = canonical_max_matrix_cells,
    max_encoded_line_bytes: usize = max_encoded_line_bytes,
    max_encoded_preview_bytes: usize = max_encoded_preview_bytes,
};

pub const PreviewOp = enum {
    context,
    addition,
    deletion,
    elision,
    notice,
};

pub const PreviewLine = struct {
    op: PreviewOp,
    old_line: ?u32 = null,
    new_line: ?u32 = null,
    text: []const u8,
};

pub const PreviewValidationError = error{
    TooManyLines,
    PathTooLong,
    InvalidPathMetadata,
    LineTooLong,
    PreviewTooLarge,
    InvalidLineNumbers,
};

pub const FileChangePreview = struct {
    path: []const u8,
    path_basename_start: usize = 0,
    path_source_truncated: bool = false,
    lines: []const PreviewLine,
    additions: usize,
    deletions: usize,
    truncated: bool,

    pub fn validate(self: FileChangePreview) PreviewValidationError!void {
        if (self.path.len > max_encoded_path_bytes) return error.PathTooLong;
        if (self.path.len == 0 or self.path_basename_start >= self.path.len) {
            return error.InvalidPathMetadata;
        }
        if (self.lines.len > max_preview_lines) return error.TooManyLines;

        var encoded_bytes: usize = 0;
        var addition_rows: usize = 0;
        var deletion_rows: usize = 0;
        var elision_rows: usize = 0;
        var notice_rows: usize = 0;
        for (self.lines) |line| {
            if (line.text.len > max_encoded_line_bytes) return error.LineTooLong;
            encoded_bytes = std.math.add(usize, encoded_bytes, line.text.len) catch
                return error.PreviewTooLarge;
            if (encoded_bytes > max_encoded_preview_bytes) return error.PreviewTooLarge;

            const valid_numbers = switch (line.op) {
                .context => line.old_line != null and line.old_line.? > 0 and
                    line.new_line != null and line.new_line.? > 0,
                .addition => line.old_line == null and line.new_line != null and line.new_line.? > 0,
                .deletion => line.old_line != null and line.old_line.? > 0 and line.new_line == null,
                .elision, .notice => line.old_line == null and line.new_line == null,
            };
            if (!valid_numbers) return error.InvalidLineNumbers;

            switch (line.op) {
                .context => {},
                .addition => addition_rows += 1,
                .deletion => deletion_rows += 1,
                .elision => elision_rows += 1,
                .notice => notice_rows += 1,
            }
        }

        if (elision_rows > 1) return error.InvalidLineNumbers;
        if (self.additions == 0 and self.deletions == 0) {
            if (self.lines.len != 1 or notice_rows != 1) return error.InvalidLineNumbers;
            return;
        }
        if (notice_rows != 0 or addition_rows + deletion_rows == 0) {
            return error.InvalidLineNumbers;
        }
        if (addition_rows > self.additions or deletion_rows > self.deletions) {
            return error.InvalidLineNumbers;
        }
    }

    pub fn eql(a: FileChangePreview, b: FileChangePreview) bool {
        if (!std.mem.eql(u8, a.path, b.path)) return false;
        if (a.path_basename_start != b.path_basename_start) return false;
        if (a.path_source_truncated != b.path_source_truncated) return false;
        if (a.lines.len != b.lines.len) return false;
        for (a.lines, b.lines) |a_line, b_line| {
            if (!previewLineEql(a_line, b_line)) return false;
        }
        return a.additions == b.additions and
            a.deletions == b.deletions and
            a.truncated == b.truncated;
    }
};

fn previewLineEql(a: PreviewLine, b: PreviewLine) bool {
    return a.op == b.op and
        a.old_line == b.old_line and
        a.new_line == b.new_line and
        std.mem.eql(u8, a.text, b.text);
}

pub const ProjectedLine = struct {
    op: PreviewOp,
    old_line: ?u32 = null,
    new_line: ?u32 = null,
    text: []u8,
};

pub const BoundedDiffProjection = struct {
    lines: []ProjectedLine,
    additions: usize,
    deletions: usize,
    truncated: bool,

    pub fn deinit(self: BoundedDiffProjection, alloc: Allocator) void {
        for (self.lines) |line| alloc.free(line.text);
        alloc.free(self.lines);
    }
};

pub const FileReview = struct {
    mode: union(enum) {
        computed: []DiffLine,
        fallback: FallbackReview,
    },
    additions: usize,
    deletions: usize,

    pub fn init(
        alloc: Allocator,
        old_text: []const u8,
        new_text: []const u8,
    ) FileReviewError!FileReview {
        const old_marker = trailingNewlineMarker(old_text, new_text, true);
        const new_marker = trailingNewlineMarker(old_text, new_text, false);
        const old_line_count = try checkedReviewAdd(
            countTextLines(old_text),
            @intFromBool(old_marker != null),
        );
        const new_line_count = try checkedReviewAdd(
            countTextLines(new_text),
            @intFromBool(new_marker != null),
        );
        const indexed_lines = try checkedReviewAdd(old_line_count, new_line_count);
        const matrix_cells = try checkedReviewMul(
            try checkedReviewAdd(old_line_count, 1),
            try checkedReviewAdd(new_line_count, 1),
        );

        if (indexed_lines <= canonical_max_indexed_lines and
            matrix_cells <= canonical_max_matrix_cells)
        {
            const lines = try compute(alloc, old_text, new_text);
            var additions: usize = 0;
            var deletions: usize = 0;
            for (lines) |line| {
                switch (line.op) {
                    .equal => {},
                    .add => additions += 1,
                    .remove => deletions += 1,
                }
            }
            return .{
                .mode = .{ .computed = lines },
                .additions = additions,
                .deletions = deletions,
            };
        }

        const fallback = try FallbackReview.init(
            alloc,
            old_text,
            new_text,
            old_marker,
            new_marker,
        );
        return .{
            .mode = .{ .fallback = fallback },
            .additions = fallback.additions,
            .deletions = fallback.deletions,
        };
    }

    pub fn deinit(self: *FileReview, alloc: Allocator) void {
        switch (self.mode) {
            .computed => |lines| alloc.free(lines),
            .fallback => |fallback| {
                alloc.free(fallback.old_line_starts);
                alloc.free(fallback.new_line_starts);
            },
        }
        self.* = undefined;
    }

    pub fn rowCount(self: FileReview) usize {
        const changed = self.additions + self.deletions;
        if (changed == 0) return 1;
        return switch (self.mode) {
            .computed => |source| countComputedReviewRows(source),
            .fallback => |source| countFallbackReviewRows(source),
        };
    }

    pub fn viewport(
        self: FileReview,
        alloc: Allocator,
        start_row: usize,
        max_rows: usize,
    ) Allocator.Error!ReviewViewport {
        const total_rows = self.rowCount();
        const start = @min(start_row, total_rows);
        const count = @min(max_rows, total_rows - start);
        const lines = try alloc.alloc(ReviewLine, count);
        errdefer alloc.free(lines);

        if (self.additions == 0 and self.deletions == 0) {
            if (count == 1) {
                lines[0] = .{ .op = .notice, .text = "No content changes" };
            }
            return .{ .lines = lines, .total_rows = total_rows };
        }

        switch (self.mode) {
            .computed => |source| fillComputedReviewViewport(lines, source, start),
            .fallback => |fallback| fillFallbackReviewViewport(lines, fallback, start),
        }
        return .{ .lines = lines, .total_rows = total_rows };
    }
};

pub const OwnedReview = struct {
    review: FileReview,
    owned: union(enum) {
        computed: []u8,
        fallback: struct { old: []u8, new: []u8 },
    },

    pub fn init(alloc: Allocator, source: *const FileReview) Allocator.Error!OwnedReview {
        switch (source.mode) {
            .computed => |lines| {
                var text_bytes: usize = 0;
                for (lines) |line| text_bytes += line.text.len;
                const text = try alloc.alloc(u8, text_bytes);
                errdefer alloc.free(text);
                const copy = try alloc.alloc(DiffLine, lines.len);
                errdefer alloc.free(copy);
                var at: usize = 0;
                for (lines, 0..) |line, index| {
                    const owned = text[at..][0..line.text.len];
                    @memcpy(owned, line.text);
                    at += line.text.len;
                    copy[index] = line;
                    copy[index].text = owned;
                }
                return .{
                    .review = .{
                        .mode = .{ .computed = copy },
                        .additions = source.additions,
                        .deletions = source.deletions,
                    },
                    .owned = .{ .computed = text },
                };
            },
            .fallback => |fallback| {
                const old_text = try alloc.dupe(u8, fallback.old_text);
                errdefer alloc.free(old_text);
                const new_text = try alloc.dupe(u8, fallback.new_text);
                errdefer alloc.free(new_text);
                const old_starts = try alloc.alloc(usize, fallback.old_line_starts.len);
                errdefer alloc.free(old_starts);
                @memcpy(old_starts, fallback.old_line_starts);
                const new_starts = try alloc.alloc(usize, fallback.new_line_starts.len);
                errdefer alloc.free(new_starts);
                @memcpy(new_starts, fallback.new_line_starts);
                var copied = fallback;
                copied.old_text = old_text;
                copied.new_text = new_text;
                copied.old_line_starts = old_starts;
                copied.new_line_starts = new_starts;
                return .{
                    .review = .{
                        .mode = .{ .fallback = copied },
                        .additions = source.additions,
                        .deletions = source.deletions,
                    },
                    .owned = .{ .fallback = .{ .old = old_text, .new = new_text } },
                };
            },
        }
    }

    pub fn deinit(self: *OwnedReview, alloc: Allocator) void {
        self.review.deinit(alloc);
        switch (self.owned) {
            .computed => |text| alloc.free(text),
            .fallback => |text| {
                alloc.free(text.old);
                alloc.free(text.new);
            },
        }
        self.* = undefined;
    }

    pub fn view(self: *const OwnedReview) *const FileReview {
        return &self.review;
    }
};

pub const FileReviewError = error{
    OutOfMemory,
    ArithmeticOverflow,
};

pub const ReviewLine = struct {
    op: PreviewOp,
    old_line: ?u32 = null,
    new_line: ?u32 = null,
    text: []const u8,
    elision_count: usize = 0,
};

pub const ReviewViewport = struct {
    lines: []ReviewLine,
    total_rows: usize,

    pub fn deinit(self: ReviewViewport, alloc: Allocator) void {
        alloc.free(self.lines);
    }
};

const FallbackReview = struct {
    old_text: []const u8,
    new_text: []const u8,
    old_line_starts: []usize,
    new_line_starts: []usize,
    prefix_count: usize,
    suffix_count: usize,
    old_middle_count: usize,
    new_middle_count: usize,
    old_marker: ?[]const u8,
    new_marker: ?[]const u8,
    additions: usize,
    deletions: usize,

    fn init(
        alloc: Allocator,
        old_text: []const u8,
        new_text: []const u8,
        old_marker: ?[]const u8,
        new_marker: ?[]const u8,
    ) FileReviewError!FallbackReview {
        const old_line_starts = try indexLineStarts(alloc, old_text);
        errdefer alloc.free(old_line_starts);
        const new_line_starts = try indexLineStarts(alloc, new_text);
        errdefer alloc.free(new_line_starts);
        const old_normal_count = old_line_starts.len;
        const new_normal_count = new_line_starts.len;
        const comparable_count = @min(old_normal_count, new_normal_count);

        var prefix_count: usize = 0;
        while (prefix_count < comparable_count) {
            const old_line = indexedTextLine(old_text, old_line_starts, prefix_count);
            const new_line = indexedTextLine(new_text, new_line_starts, prefix_count);
            if (!std.mem.eql(u8, old_line.text, new_line.text)) break;
            prefix_count += 1;
        }

        var suffix_count: usize = 0;
        while (prefix_count + suffix_count < comparable_count) {
            const old_line = indexedTextLine(
                old_text,
                old_line_starts,
                old_normal_count - suffix_count - 1,
            );
            const new_line = indexedTextLine(
                new_text,
                new_line_starts,
                new_normal_count - suffix_count - 1,
            );
            if (!std.mem.eql(u8, old_line.text, new_line.text)) break;
            suffix_count += 1;
        }

        const old_middle_count = old_normal_count - prefix_count - suffix_count;
        const new_middle_count = new_normal_count - prefix_count - suffix_count;
        return .{
            .old_text = old_text,
            .new_text = new_text,
            .old_line_starts = old_line_starts,
            .new_line_starts = new_line_starts,
            .prefix_count = prefix_count,
            .suffix_count = suffix_count,
            .old_middle_count = old_middle_count,
            .new_middle_count = new_middle_count,
            .old_marker = old_marker,
            .new_marker = new_marker,
            .additions = try checkedReviewAdd(new_middle_count, @intFromBool(new_marker != null)),
            .deletions = try checkedReviewAdd(old_middle_count, @intFromBool(old_marker != null)),
        };
    }
};

fn checkedReviewAdd(a: usize, b: usize) FileReviewError!usize {
    return std.math.add(usize, a, b) catch error.ArithmeticOverflow;
}

fn checkedReviewMul(a: usize, b: usize) FileReviewError!usize {
    return std.math.mul(usize, a, b) catch error.ArithmeticOverflow;
}

const review_context_lines: usize = 5;

const ReviewRowCounter = struct {
    count: usize = 0,

    fn append(self: *@This(), _: ReviewLine) void {
        self.count += 1;
    }

    fn isFull(_: @This()) bool {
        return false;
    }
};

const ReviewViewportWriter = struct {
    destination: []ReviewLine,
    start_row: usize,
    ordinal: usize = 0,
    written: usize = 0,

    fn append(self: *@This(), line: ReviewLine) void {
        appendReviewViewportLine(
            self.destination,
            &self.ordinal,
            &self.written,
            self.start_row,
            line,
        );
    }

    fn isFull(self: @This()) bool {
        return self.written == self.destination.len;
    }
};

fn countComputedReviewRows(source: []const DiffLine) usize {
    var counter = ReviewRowCounter{};
    visitComputedReviewRows(source, &counter);
    return counter.count;
}

fn countFallbackReviewRows(source: FallbackReview) usize {
    return equalRunRowCount(source.prefix_count) +
        source.deletions +
        source.additions +
        equalRunRowCount(source.suffix_count);
}

fn equalRunRowCount(count: usize) usize {
    return @min(count, review_context_lines) + @intFromBool(count > review_context_lines);
}

fn visitComputedReviewRows(source: []const DiffLine, visitor: anytype) void {
    var source_index: usize = 0;
    while (source_index < source.len) {
        const line = source[source_index];
        switch (line.op) {
            .equal => {
                const run_start = source_index;
                while (source_index < source.len and source[source_index].op == .equal) {
                    source_index += 1;
                }
                appendComputedEqualRun(source, run_start, source_index, visitor);
            },
            .add => {
                visitor.append(.{
                    .op = .addition,
                    .new_line = line.new_num,
                    .text = line.text,
                });
                source_index += 1;
            },
            .remove => {
                visitor.append(.{
                    .op = .deletion,
                    .old_line = line.old_num,
                    .text = line.text,
                });
                source_index += 1;
            },
        }
        if (visitor.isFull()) return;
    }
}

fn appendComputedEqualRun(
    source: []const DiffLine,
    run_start: usize,
    run_end: usize,
    visitor: anytype,
) void {
    if (run_start == 0) {
        const context_start = @max(run_start, run_end -| review_context_lines);
        appendEqualRunElision(visitor, context_start - run_start);
        appendComputedContextRange(source, context_start, run_end, visitor);
        return;
    }

    if (run_end == source.len) {
        const context_end = @min(run_end, run_start + review_context_lines);
        appendComputedContextRange(source, run_start, context_end, visitor);
        appendEqualRunElision(visitor, run_end - context_end);
        return;
    }

    const first_context_end = @min(run_end, run_start + review_context_lines);
    const last_context_start = @max(first_context_end, run_end -| review_context_lines);
    appendComputedContextRange(source, run_start, first_context_end, visitor);
    appendEqualRunElision(visitor, last_context_start - first_context_end);
    appendComputedContextRange(source, last_context_start, run_end, visitor);
}

fn appendComputedContextRange(
    source: []const DiffLine,
    start: usize,
    end: usize,
    visitor: anytype,
) void {
    for (source[start..end]) |line| {
        std.debug.assert(line.op == .equal);
        visitor.append(.{
            .op = .context,
            .old_line = line.old_num,
            .new_line = line.new_num,
            .text = line.text,
        });
    }
}

fn appendEqualRunElision(visitor: anytype, count: usize) void {
    if (count == 0) return;
    visitor.append(.{
        .op = .elision,
        .text = "",
        .elision_count = count,
    });
}

fn fillComputedReviewViewport(
    destination: []ReviewLine,
    source: []const DiffLine,
    start_row: usize,
) void {
    if (destination.len == 0) return;

    var writer = ReviewViewportWriter{
        .destination = destination,
        .start_row = start_row,
    };
    visitComputedReviewRows(source, &writer);
    std.debug.assert(writer.written == destination.len);
}

fn fillFallbackReviewViewport(
    destination: []ReviewLine,
    source: FallbackReview,
    start_row: usize,
) void {
    for (destination, 0..) |*line, offset| {
        line.* = fallbackReviewLineAt(source, start_row + offset);
    }
}

fn fallbackReviewLineAt(source: FallbackReview, ordinal: usize) ReviewLine {
    var section_start: usize = 0;
    const prefix_context_count = @min(source.prefix_count, review_context_lines);
    const prefix_elision_count = source.prefix_count - prefix_context_count;
    if (prefix_elision_count > 0) {
        if (ordinal == section_start) {
            return .{
                .op = .elision,
                .text = "",
                .elision_count = prefix_elision_count,
            };
        }
        section_start += 1;
    }

    if (ordinal < section_start + prefix_context_count) {
        const line_index = prefix_elision_count + ordinal - section_start;
        const line = indexedTextLine(source.old_text, source.old_line_starts, line_index);
        return .{
            .op = .context,
            .old_line = projectedLineNumber(line.number),
            .new_line = projectedLineNumber(line.number),
            .text = line.text,
        };
    }
    section_start += prefix_context_count;

    if (ordinal < section_start + source.old_middle_count) {
        const line_index = source.prefix_count + ordinal - section_start;
        const line = indexedTextLine(source.old_text, source.old_line_starts, line_index);
        return .{
            .op = .deletion,
            .old_line = projectedLineNumber(line.number),
            .text = line.text,
        };
    }
    section_start += source.old_middle_count;

    if (ordinal < section_start + source.new_middle_count) {
        const line_index = source.prefix_count + ordinal - section_start;
        const line = indexedTextLine(source.new_text, source.new_line_starts, line_index);
        return .{
            .op = .addition,
            .new_line = projectedLineNumber(line.number),
            .text = line.text,
        };
    }
    section_start += source.new_middle_count;

    if (source.old_marker) |marker| {
        if (ordinal == section_start) {
            return .{
                .op = .deletion,
                .old_line = projectedLineNumber(source.old_line_starts.len + 1),
                .text = marker,
            };
        }
        section_start += 1;
    }
    if (source.new_marker) |marker| {
        if (ordinal == section_start) {
            return .{
                .op = .addition,
                .new_line = projectedLineNumber(source.new_line_starts.len + 1),
                .text = marker,
            };
        }
        section_start += 1;
    }

    const suffix_context_count = @min(source.suffix_count, review_context_lines);
    if (ordinal < section_start + suffix_context_count) {
        const suffix_offset = ordinal - section_start;
        const old_line_index = source.prefix_count + source.old_middle_count + suffix_offset;
        const new_line_index = source.prefix_count + source.new_middle_count + suffix_offset;
        const old_line = indexedTextLine(source.old_text, source.old_line_starts, old_line_index);
        const new_line = indexedTextLine(source.new_text, source.new_line_starts, new_line_index);
        return .{
            .op = .context,
            .old_line = projectedLineNumber(old_line.number),
            .new_line = projectedLineNumber(new_line.number),
            .text = old_line.text,
        };
    }
    section_start += suffix_context_count;

    const suffix_elision_count = source.suffix_count - suffix_context_count;
    if (suffix_elision_count > 0 and ordinal == section_start) {
        return .{
            .op = .elision,
            .text = "",
            .elision_count = suffix_elision_count,
        };
    }
    unreachable;
}

fn appendReviewViewportLine(
    destination: []ReviewLine,
    ordinal: *usize,
    written: *usize,
    start_row: usize,
    line: ReviewLine,
) void {
    if (ordinal.* >= start_row and written.* < destination.len) {
        destination[written.*] = line;
        written.* += 1;
    }
    ordinal.* += 1;
}

const BoundedPreviewError = error{
    OutOfMemory,
    InvalidPreviewOptions,
    PreviewBudgetExceeded,
    ArithmeticOverflow,
};

pub const Stats = struct {
    additions: u32 = 0,
    deletions: u32 = 0,
};

pub const FormatStyles = struct {
    added_fg: []const u8 = "\x1b[38;5;252m",
    removed_fg: []const u8 = "\x1b[38;5;252m",
    context_fg: []const u8 = "\x1b[38;5;245m",
    added_marker_fg: []const u8 = "",
    removed_marker_fg: []const u8 = "",
    added_word: []const u8 = "",
    removed_word: []const u8 = "",
    reset: []const u8 = "\x1b[0m",
};

pub const ChangedSpan = struct {
    start: usize,
    end: usize,
};

const max_word_pair_run: usize = 16;

pub const word_pair_context_rows: usize = 2 * max_word_pair_run + 3;

const ChangeKind = enum { deletion, addition };

fn changeKind(op: anytype) ?ChangeKind {
    return switch (@TypeOf(op)) {
        PreviewOp => switch (op) {
            .deletion => .deletion,
            .addition => .addition,
            .context, .elision, .notice => null,
        },
        LineOp => switch (op) {
            .remove => .deletion,
            .add => .addition,
            .equal => null,
        },
        else => @compileError("unsupported diff line op"),
    };
}

pub fn changedSpan(lines: anytype, index: usize) ?ChangedSpan {
    const counterpart = pairedLineIndex(lines, index) orelse return null;
    return spanAgainst(lines[index].text, lines[counterpart].text);
}

fn pairedLineIndex(lines: anytype, index: usize) ?usize {
    const kind = changeKind(lines[index].op) orelse return null;
    const before = countRunBackward(lines, index, kind);
    const run_len = before + countRunForward(lines, index, kind);
    if (run_len > max_word_pair_run) return null;
    const run_start = index - before;
    const run_end = run_start + run_len;
    return switch (kind) {
        .deletion => if (countRunForward(lines, run_end, .addition) == run_len)
            run_end + before
        else
            null,
        .addition => if (countRunBackward(lines, run_start, .deletion) == run_len)
            run_start - run_len + before
        else
            null,
    };
}

fn countRunForward(lines: anytype, start: usize, kind: ChangeKind) usize {
    var count: usize = 0;
    while (count <= max_word_pair_run and start + count < lines.len and
        changeKind(lines[start + count].op) == kind) count += 1;
    return count;
}

fn countRunBackward(lines: anytype, end: usize, kind: ChangeKind) usize {
    var count: usize = 0;
    while (count <= max_word_pair_run and count < end and
        changeKind(lines[end - 1 - count].op) == kind) count += 1;
    return count;
}

fn spanAgainst(text: []const u8, other: []const u8) ?ChangedSpan {
    const limit = @min(text.len, other.len);
    var prefix: usize = 0;
    while (prefix < limit and text[prefix] == other[prefix]) prefix += 1;
    var suffix: usize = 0;
    while (suffix < limit - prefix and
        text[text.len - 1 - suffix] == other[other.len - 1 - suffix]) suffix += 1;

    const start = spanStartBoundary(text, prefix);
    const end = spanEndBoundary(text, text.len - suffix);
    if (start == 0 and end == text.len) return null;
    if (start >= end) return null;
    return .{ .start = start, .end = end };
}

fn spanStartBoundary(text: []const u8, index: usize) usize {
    var boundary = index;
    while (boundary > 0 and boundary < text.len and isUtf8Continuation(text[boundary])) boundary -= 1;
    if (escapeAround(text, boundary)) |escape_start| boundary = escape_start;
    return boundary;
}

fn spanEndBoundary(text: []const u8, index: usize) usize {
    var boundary = index;
    while (boundary < text.len and isUtf8Continuation(text[boundary])) boundary += 1;
    if (escapeAround(text, boundary)) |escape_start| {
        boundary = escape_start + escapeLen(text[escape_start..]);
    }
    return boundary;
}

fn isUtf8Continuation(byte: u8) bool {
    return byte & 0xc0 == 0x80;
}

const max_escape_len: usize = 12;

fn escapeAround(text: []const u8, index: usize) ?usize {
    var start = index -| (max_escape_len - 1);
    while (start < index) : (start += 1) {
        const len = escapeLen(text[start..]);
        if (len > 0 and start + len > index) return start;
    }
    return null;
}

fn escapeLen(text: []const u8) usize {
    if (text.len < 4 or text[0] != '\\') return 0;
    if (text[1] == 'x') {
        return if (std.ascii.isHex(text[2]) and std.ascii.isHex(text[3])) 4 else 0;
    }
    if (text[1] != 'u' or text[2] != '{') return 0;
    var index: usize = 3;
    while (index < text.len and index < max_escape_len) : (index += 1) {
        if (text[index] == '}') return if (index > 3) index + 1 else 0;
        if (!std.ascii.isHex(text[index])) return 0;
    }
    return 0;
}

pub fn compute(alloc: Allocator, old_text: []const u8, new_text: []const u8) ![]DiffLine {
    var old_lines: std.ArrayList([]const u8) = .empty;
    defer old_lines.deinit(alloc);
    var new_lines: std.ArrayList([]const u8) = .empty;
    defer new_lines.deinit(alloc);

    try appendLines(alloc, &old_lines, old_text);
    try appendLines(alloc, &new_lines, new_text);
    try appendTrailingNewlineMarker(alloc, &old_lines, &new_lines, old_text, new_text);

    const old_len = old_lines.items.len;
    const new_len = new_lines.items.len;
    const stride = new_len + 1;

    const table = try alloc.alloc(u32, (old_len + 1) * stride);
    defer alloc.free(table);
    @memset(table, 0);

    var old_index: usize = 1;
    while (old_index <= old_len) : (old_index += 1) {
        var new_index: usize = 1;
        while (new_index <= new_len) : (new_index += 1) {
            if (std.mem.eql(u8, old_lines.items[old_index - 1], new_lines.items[new_index - 1])) {
                table[old_index * stride + new_index] = table[(old_index - 1) * stride + new_index - 1] + 1;
            } else {
                const left = table[old_index * stride + new_index - 1];
                const up = table[(old_index - 1) * stride + new_index];
                table[old_index * stride + new_index] = @max(left, up);
            }
        }
    }

    var result: std.ArrayList(DiffLine) = .empty;
    errdefer result.deinit(alloc);

    var old_cursor = old_len;
    var new_cursor = new_len;
    while (old_cursor > 0 or new_cursor > 0) {
        if (old_cursor > 0 and new_cursor > 0 and std.mem.eql(u8, old_lines.items[old_cursor - 1], new_lines.items[new_cursor - 1])) {
            try result.append(alloc, .{
                .op = .equal,
                .old_num = @intCast(old_cursor),
                .new_num = @intCast(new_cursor),
                .text = old_lines.items[old_cursor - 1],
            });
            old_cursor -= 1;
            new_cursor -= 1;
        } else if (new_cursor > 0 and (old_cursor == 0 or table[old_cursor * stride + new_cursor - 1] >= table[(old_cursor - 1) * stride + new_cursor])) {
            try result.append(alloc, .{
                .op = .add,
                .new_num = @intCast(new_cursor),
                .text = new_lines.items[new_cursor - 1],
            });
            new_cursor -= 1;
        } else {
            try result.append(alloc, .{
                .op = .remove,
                .old_num = @intCast(old_cursor),
                .text = old_lines.items[old_cursor - 1],
            });
            old_cursor -= 1;
        }
    }

    std.mem.reverse(DiffLine, result.items);
    return result.toOwnedSlice(alloc);
}

pub fn buildBoundedPreview(
    alloc: Allocator,
    old_text: []const u8,
    new_text: []const u8,
    options: PreviewOptions,
) BoundedPreviewError!BoundedDiffProjection {
    try validatePreviewOptions(options);

    const old_marker = trailingNewlineMarker(old_text, new_text, true);
    const new_marker = trailingNewlineMarker(old_text, new_text, false);
    const old_line_count = try checkedAdd(countTextLines(old_text), @intFromBool(old_marker != null));
    const new_line_count = try checkedAdd(countTextLines(new_text), @intFromBool(new_marker != null));
    if (try previewUsesCompute(old_line_count, new_line_count, options)) {
        return buildComputedPreview(alloc, old_text, new_text, options);
    }
    return buildFallbackPreview(
        alloc,
        old_text,
        new_text,
        old_marker,
        new_marker,
        options,
    );
}

pub const FileChangeFullView = struct {
    after_content: []const u8,
    lifecycle_id: types.ToolLifecycleId,
};

pub fn formatFileChangePayload(
    alloc: Allocator,
    full_alloc: Allocator,
    preview: FileChangePreview,
    previous_content: ?[]const u8,
    full_view: ?FileChangeFullView,
    styles: FormatStyles,
) !DiffEntryPayload {
    const additions = std.math.cast(u32, preview.additions) orelse
        return error.DiffStatOverflow;
    const deletions = std.math.cast(u32, preview.deletions) orelse
        return error.DiffStatOverflow;
    const formatted_preview = try formatFileChangePreview(alloc, preview, styles);
    errdefer alloc.free(formatted_preview);
    const full = formatFileChangeFullDiff(
        full_alloc,
        previous_content,
        full_view,
        styles,
    ) catch |err| blk: {
        debug_trace.logf(
            "tool",
            "committed file full diff formatting unavailable err={s}",
            .{@errorName(err)},
        );
        break :blk null;
    };
    return .{
        .preview = formatted_preview,
        .additions = additions,
        .deletions = deletions,
        .full = full,
    };
}

pub fn formatPersistedFileChangePayload(
    alloc: Allocator,
    presentation: types.CommittedFilePresentation,
    styles: FormatStyles,
) !DiffEntryPayload {
    const lines = try previewLinesForPresentation(alloc, presentation.lines);
    defer alloc.free(lines);
    const full_view = if (presentation.after_content) |after_content| if (presentation.lifecycle_id) |lifecycle_id|
        FileChangeFullView{
            .after_content = after_content,
            .lifecycle_id = lifecycle_id,
        }
    else
        null else null;
    var payload = try formatFileChangePayload(
        alloc,
        alloc,
        .{
            .path = presentation.path,
            .lines = lines,
            .additions = presentation.additions,
            .deletions = presentation.deletions,
            .truncated = presentation.truncated,
        },
        presentation.previous_content,
        full_view,
        styles,
    );
    if (payload.full == null) payload.full = capturedFullDiff(alloc, presentation, styles);
    return payload;
}

fn capturedFullDiff(
    alloc: Allocator,
    presentation: types.CommittedFilePresentation,
    styles: FormatStyles,
) ?FullDiff {
    const rows = presentation.review_lines orelse return null;
    const lifecycle_id = presentation.lifecycle_id orelse return null;
    return formatCapturedFullDiff(alloc, rows, lifecycle_id, styles) catch |err| {
        debug_trace.logf(
            "tool",
            "persisted file full diff formatting unavailable err={s}",
            .{@errorName(err)},
        );
        return null;
    };
}

pub fn formatFileChangeFullDiff(
    alloc: Allocator,
    previous_content: ?[]const u8,
    full_view: ?FileChangeFullView,
    styles: FormatStyles,
) !?FullDiff {
    const snapshot = full_view orelse return null;
    var review = try FileReview.init(
        alloc,
        previous_content orelse "",
        snapshot.after_content,
    );
    defer review.deinit(alloc);
    var viewport = try review.viewport(alloc, 0, review.rowCount());
    defer viewport.deinit(alloc);

    const content = try formatFileChangeReviewLines(alloc, viewport.lines, styles);
    errdefer alloc.free(content);
    const call_id = try alloc.dupe(u8, snapshot.lifecycle_id.call_id);
    errdefer alloc.free(call_id);
    return .{
        .content = content,
        .lifecycle_id = .{
            .turn_id = snapshot.lifecycle_id.turn_id,
            .call_id = call_id,
        },
    };
}

fn formatFileChangeReviewLines(
    alloc: Allocator,
    lines: []const ReviewLine,
    styles: FormatStyles,
) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);

    var max_line_number: u32 = 1;
    for (lines) |line| {
        const line_number = line.new_line orelse line.old_line orelse continue;
        max_line_number = @max(max_line_number, line_number);
    }
    const gutter_width = decimalDigits(max_line_number);

    for (lines, 0..) |line, index| {
        var elision_text: ElisionText = undefined;
        const text = if (line.op == .elision)
            reviewElisionText(&elision_text, line.elision_count)
        else
            line.text;
        try appendDiffRenderLine(alloc, &out, .{
            .op = line.op,
            .line_number = line.new_line orelse line.old_line,
            .gutter_width = gutter_width,
            .text = text,
            .word_span = formatWordSpan(lines, index, styles),
        }, styles);
    }

    return out.toOwnedSlice(alloc);
}

const ElisionText = [64]u8;

fn reviewElisionText(buffer: *ElisionText, count: usize) []const u8 {
    return std.mem.print(buffer, "{d} unchanged lines ⋯", .{count}) catch unreachable;
}

const CapturedReview = struct {
    rows: []types.CommittedFilePresentationLine,
    omitted_rows: usize,
};

pub fn captureReviewLines(
    alloc: Allocator,
    previous_content: ?[]const u8,
    after_content: []const u8,
    max_text_bytes: usize,
) FileReviewError!CapturedReview {
    var review = try FileReview.init(alloc, previous_content orelse "", after_content);
    defer review.deinit(alloc);

    var capture = ReviewCapture{ .alloc = alloc, .max_text_bytes = max_text_bytes };
    errdefer capture.deinit();
    if (review.additions == 0 and review.deletions == 0) {
        capture.append(.{ .op = .notice, .text = "No content changes" });
    } else switch (review.mode) {
        .computed => |source| visitComputedReviewRows(source, &capture),
        .fallback => |fallback| {
            const row_count = review.rowCount();
            var ordinal: usize = 0;
            while (ordinal < row_count and !capture.isFull()) : (ordinal += 1) {
                capture.append(fallbackReviewLineAt(fallback, ordinal));
            }
        },
    }
    if (capture.failed) return error.OutOfMemory;

    const omitted_rows = review.rowCount() - capture.rows.items.len;
    if (omitted_rows > 0) {
        const notice = try alloc.print("{d} more rows not saved ⋯", .{omitted_rows});
        errdefer alloc.free(notice);
        try capture.rows.append(alloc, .{ .kind = .notice, .text = notice });
    }
    return .{
        .rows = try capture.rows.toOwnedSlice(alloc),
        .omitted_rows = omitted_rows,
    };
}

const ReviewCapture = struct {
    alloc: Allocator,
    max_text_bytes: usize,
    rows: std.ArrayList(types.CommittedFilePresentationLine) = .empty,
    text_bytes: usize = 0,
    budget_reached: bool = false,
    failed: bool = false,

    fn deinit(self: *ReviewCapture) void {
        for (self.rows.items) |row| self.alloc.free(@constCast(row.text));
        self.rows.deinit(self.alloc);
    }

    fn append(self: *ReviewCapture, line: ReviewLine) void {
        if (self.isFull()) return;
        var elision_text: ElisionText = undefined;
        const text = if (line.op == .elision)
            reviewElisionText(&elision_text, line.elision_count)
        else
            line.text;
        const owned_text = text_utils.dupeValidUtf8(self.alloc, text) catch {
            self.failed = true;
            return;
        };
        const charge = owned_text.len +| 1;
        if (self.text_bytes +| charge > self.max_text_bytes) {
            self.alloc.free(owned_text);
            self.budget_reached = true;
            return;
        }
        self.rows.append(self.alloc, .{
            .kind = presentationLineKind(line.op),
            .old_line = line.old_line,
            .new_line = line.new_line,
            .text = owned_text,
        }) catch {
            self.alloc.free(owned_text);
            self.failed = true;
            return;
        };
        self.text_bytes += charge;
    }

    fn isFull(self: ReviewCapture) bool {
        return self.budget_reached or self.failed;
    }
};

pub fn presentationLineKind(op: PreviewOp) types.CommittedFilePresentationLineKind {
    return switch (op) {
        .context => .context,
        .addition => .addition,
        .deletion => .deletion,
        .elision => .elision,
        .notice => .notice,
    };
}

fn previewOpForPresentationLine(kind: types.CommittedFilePresentationLineKind) PreviewOp {
    return switch (kind) {
        .context => .context,
        .addition => .addition,
        .deletion => .deletion,
        .elision => .elision,
        .notice => .notice,
    };
}

fn previewLinesForPresentation(
    alloc: Allocator,
    lines: []const types.CommittedFilePresentationLine,
) ![]PreviewLine {
    const preview_lines = try alloc.alloc(PreviewLine, lines.len);
    for (lines, preview_lines) |line, *preview_line| {
        preview_line.* = .{
            .op = previewOpForPresentationLine(line.kind),
            .old_line = line.old_line,
            .new_line = line.new_line,
            .text = line.text,
        };
    }
    return preview_lines;
}

fn formatCapturedFullDiff(
    alloc: Allocator,
    rows: []const types.CommittedFilePresentationLine,
    lifecycle_id: types.ToolLifecycleId,
    styles: FormatStyles,
) !FullDiff {
    const lines = try previewLinesForPresentation(alloc, rows);
    defer alloc.free(lines);
    const content = try formatPreviewLines(alloc, lines, styles);
    errdefer alloc.free(content);
    const call_id = try alloc.dupe(u8, lifecycle_id.call_id);
    return .{
        .content = content,
        .lifecycle_id = .{ .turn_id = lifecycle_id.turn_id, .call_id = call_id },
    };
}

pub fn formatFileChangePreview(
    alloc: Allocator,
    preview: FileChangePreview,
    styles: FormatStyles,
) ![]u8 {
    return formatPreviewLines(alloc, preview.lines, styles);
}

fn formatPreviewLines(
    alloc: Allocator,
    lines: []const PreviewLine,
    styles: FormatStyles,
) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);

    var max_line_number: u32 = 1;
    for (lines) |line| {
        const line_number = line.new_line orelse line.old_line orelse continue;
        max_line_number = @max(max_line_number, line_number);
    }
    const gutter_width = decimalDigits(max_line_number);

    for (lines, 0..) |line, index| {
        try appendDiffRenderLine(alloc, &out, .{
            .op = line.op,
            .line_number = line.new_line orelse line.old_line,
            .gutter_width = gutter_width,
            .text = line.text,
            .word_span = formatWordSpan(lines, index, styles),
        }, styles);
    }

    return out.toOwnedSlice(alloc);
}

const DiffRenderLine = struct {
    op: PreviewOp,
    line_number: ?u32,
    gutter_width: usize,
    text: []const u8,
    word_span: ?ChangedSpan = null,
};

fn formatWordSpan(lines: anytype, index: usize, styles: FormatStyles) ?ChangedSpan {
    if (styles.added_word.len == 0 and styles.removed_word.len == 0) return null;
    return changedSpan(lines, index);
}

fn appendDiffRenderLine(
    alloc: Allocator,
    out: *std.ArrayList(u8),
    line: DiffRenderLine,
    styles: FormatStyles,
) !void {
    const line_style = previewLineStyle(line.op, styles);
    const marker_style = previewMarkerStyle(line.op, styles);
    const word_style = previewWordStyle(line.op, styles);
    const accent = marker_style.len != 0;

    try out.appendSlice(alloc, line_style);
    try out.appendSlice(alloc, "  │ ");
    if (accent) try out.appendSlice(alloc, marker_style);
    try appendDiffLineNumber(alloc, out, line.line_number, line.gutter_width);
    try out.append(alloc, ' ');
    try out.append(alloc, previewLineSign(line.op));
    if (accent) try out.appendSlice(alloc, line_style);
    try out.append(alloc, ' ');
    if (line.word_span != null and word_style.len != 0) {
        const span = line.word_span.?;
        const text = line.text;
        const start = @min(span.start, text.len);
        const end = @min(@max(span.end, start), text.len);
        try appendTerminalSafeSegment(alloc, out, text[0..start], false);
        try out.appendSlice(alloc, word_style);
        try appendTerminalSafeSegment(alloc, out, text[start..end], end == text.len);
        try out.appendSlice(alloc, shared_theme.closingFor(word_style));
        try out.appendSlice(alloc, line_style);
        try appendTerminalSafeSegment(alloc, out, text[end..], true);
    } else {
        try text_utils.appendTerminalSafeLine(alloc, out, line.text);
    }
    try out.appendSlice(alloc, styles.reset);
    try out.append(alloc, '\n');
}

fn appendTerminalSafeSegment(
    alloc: Allocator,
    out: *std.ArrayList(u8),
    segment: []const u8,
    line_end: bool,
) !void {
    if (line_end or segment.len == 0 or segment[segment.len - 1] != '\r') {
        return text_utils.appendTerminalSafeLine(alloc, out, segment);
    }
    try text_utils.appendTerminalSafeLine(alloc, out, segment[0 .. segment.len - 1]);
    try out.print(alloc, "{f}", .{text_utils.terminalSafe("\r")});
}

fn appendDiffElisionLine(
    alloc: Allocator,
    out: *std.ArrayList(u8),
    gutter_width: usize,
    styles: FormatStyles,
) !void {
    try appendDiffRenderLine(alloc, out, .{
        .op = .elision,
        .line_number = null,
        .gutter_width = gutter_width,
        .text = "⋯",
    }, styles);
}

fn previewLineStyle(op: PreviewOp, styles: FormatStyles) []const u8 {
    return switch (op) {
        .addition => styles.added_fg,
        .deletion => styles.removed_fg,
        .context, .elision, .notice => styles.context_fg,
    };
}

fn previewWordStyle(op: PreviewOp, styles: FormatStyles) []const u8 {
    return switch (op) {
        .addition => styles.added_word,
        .deletion => styles.removed_word,
        .context, .elision, .notice => "",
    };
}

fn previewMarkerStyle(op: PreviewOp, styles: FormatStyles) []const u8 {
    return switch (op) {
        .addition => styles.added_marker_fg,
        .deletion => styles.removed_marker_fg,
        .context, .elision, .notice => "",
    };
}

fn previewLineSign(op: PreviewOp) u8 {
    return switch (op) {
        .addition => '+',
        .deletion => '-',
        .context, .elision, .notice => ' ',
    };
}

fn appendDiffLineNumber(
    alloc: Allocator,
    out: *std.ArrayList(u8),
    line_number: ?u32,
    width: usize,
) !void {
    var number_buffer: [10]u8 = undefined;
    const number = if (line_number) |value|
        try std.mem.print(&number_buffer, "{d}", .{value})
    else
        "";
    try out.appendNTimes(alloc, ' ', width - number.len);
    try out.appendSlice(alloc, number);
}

fn decimalDigits(value: u32) usize {
    var remaining = value;
    var digits: usize = 1;
    while (remaining >= 10) : (digits += 1) remaining /= 10;
    return digits;
}

fn diffPreviewOp(op: LineOp) PreviewOp {
    return switch (op) {
        .equal => .context,
        .add => .addition,
        .remove => .deletion,
    };
}

pub fn countStats(diff: []const DiffLine) Stats {
    var stats: Stats = .{};
    for (diff) |line| {
        switch (line.op) {
            .equal => {},
            .add => stats.additions += 1,
            .remove => stats.deletions += 1,
        }
    }
    return stats;
}

pub const context_lines: usize = 2;
const max_display_lines: usize = 6;

pub fn formatUnified(
    alloc: Allocator,
    diff: []const DiffLine,
    styles: FormatStyles,
    path: ?[]const u8,
    kind: EditKind,
) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);

    _ = kind;
    _ = path;

    const include = try alloc.alloc(bool, diff.len);
    defer alloc.free(include);
    @memset(include, false);

    for (diff, 0..) |line, index| {
        if (line.op == .equal) continue;
        const start = if (index >= context_lines) index - context_lines else 0;
        const end = @min(index + context_lines + 1, diff.len);
        for (start..end) |include_index| {
            include[include_index] = true;
        }
    }

    var max_num: u32 = 1;
    for (diff, 0..) |line, index| {
        if (!include[index]) continue;
        const line_num = line.new_num orelse line.old_num orelse 0;
        if (line_num > max_num) max_num = line_num;
    }
    const gutter = decimalDigits(max_num);

    var prev_included = false;
    var emitted_any = false;
    var emitted_lines: usize = 0;
    for (diff, 0..) |line, index| {
        if (!include[index]) {
            prev_included = false;
            continue;
        }
        if (emitted_lines >= max_display_lines) {
            try appendDiffElisionLine(alloc, &out, gutter, styles);
            break;
        }
        if (!prev_included and emitted_any) {
            try appendDiffElisionLine(alloc, &out, gutter, styles);
        }

        try appendDiffRenderLine(alloc, &out, .{
            .op = diffPreviewOp(line.op),
            .line_number = line.new_num orelse line.old_num,
            .gutter_width = gutter,
            .text = line.text,
            .word_span = formatWordSpan(diff, index, styles),
        }, styles);

        prev_included = true;
        emitted_any = true;
        emitted_lines += 1;
    }

    return out.toOwnedSlice(alloc);
}

const canonical_max_indexed_lines: usize = 16_384;
const canonical_max_matrix_cells: usize = 1_000_000;

const SelectedLine = struct {
    op: PreviewOp,
    old_line: ?u32 = null,
    new_line: ?u32 = null,
    text: []const u8,
};

const SelectionPlan = struct {
    output_count: usize,
    head_count: usize,
    tail_count: usize,
    truncated: bool,
};

const TextLine = struct {
    number: usize,
    text: []const u8,
};

const ForwardLineIterator = struct {
    text: []const u8,
    cursor: usize = 0,
    next_number: usize = 1,

    fn next(self: *ForwardLineIterator) ?TextLine {
        if (self.cursor >= self.text.len) return null;

        const start = self.cursor;
        const newline = std.mem.findScalarPos(u8, self.text, start, '\n');
        const end = newline orelse self.text.len;
        self.cursor = if (newline) |index| index + 1 else self.text.len;

        const result = TextLine{
            .number = self.next_number,
            .text = self.text[start..end],
        };
        self.next_number +|= 1;
        return result;
    }
};

const ReverseLineIterator = struct {
    text: []const u8,
    end: usize,
    next_number: usize,

    fn init(text: []const u8, line_count: usize) ReverseLineIterator {
        return .{
            .text = text,
            .end = text.len,
            .next_number = line_count,
        };
    }

    fn next(self: *ReverseLineIterator) ?TextLine {
        if (self.end == 0) return null;

        const logical_end = if (self.text[self.end - 1] == '\n') self.end - 1 else self.end;
        var start = logical_end;
        while (start > 0 and self.text[start - 1] != '\n') start -= 1;
        const result = TextLine{
            .number = self.next_number,
            .text = self.text[start..logical_end],
        };
        self.end = start;
        self.next_number -= 1;
        return result;
    }
};

fn validatePreviewOptions(options: PreviewOptions) BoundedPreviewError!void {
    if (options.max_lines == 0 or options.max_lines > max_preview_lines or
        options.max_indexed_lines == 0 or options.max_indexed_lines > canonical_max_indexed_lines or
        options.max_matrix_cells == 0 or options.max_matrix_cells > canonical_max_matrix_cells or
        options.max_encoded_line_bytes == 0 or options.max_encoded_line_bytes > max_encoded_line_bytes or
        options.max_encoded_preview_bytes == 0 or options.max_encoded_preview_bytes > max_encoded_preview_bytes)
    {
        return error.InvalidPreviewOptions;
    }
}

fn previewUsesCompute(
    old_line_count: usize,
    new_line_count: usize,
    options: PreviewOptions,
) BoundedPreviewError!bool {
    try validatePreviewOptions(options);

    const indexed_lines = try checkedAdd(old_line_count, new_line_count);
    if (indexed_lines > options.max_indexed_lines) return false;
    return try checkedMul(
        try checkedAdd(old_line_count, 1),
        try checkedAdd(new_line_count, 1),
    ) <= options.max_matrix_cells;
}

fn buildComputedPreview(
    alloc: Allocator,
    old_text: []const u8,
    new_text: []const u8,
    options: PreviewOptions,
) BoundedPreviewError!BoundedDiffProjection {
    const full_diff = compute(alloc, old_text, new_text) catch
        return error.OutOfMemory;
    defer alloc.free(full_diff);

    var additions: usize = 0;
    var deletions: usize = 0;
    for (full_diff) |line| {
        switch (line.op) {
            .equal => {},
            .add => additions = try checkedAdd(additions, 1),
            .remove => deletions = try checkedAdd(deletions, 1),
        }
    }

    const total_changed = try checkedAdd(additions, deletions);
    var selected: [max_preview_lines]SelectedLine = undefined;
    const selection = selectComputedLines(
        full_diff,
        total_changed,
        options.max_lines,
        &selected,
    );

    return materializeProjection(
        alloc,
        selected[0..selection.output_count],
        additions,
        deletions,
        selection.truncated,
        options,
    );
}

const ComputedSelection = struct {
    output_count: usize,
    truncated: bool,
};

fn selectComputedLines(
    full_diff: []const DiffLine,
    total_changed: usize,
    max_lines: usize,
    selected: *[max_preview_lines]SelectedLine,
) ComputedSelection {
    if (total_changed == 0) {
        selected[0] = .{ .op = .notice, .text = "No changes" };
        return .{ .output_count = 1, .truncated = false };
    }
    if (total_changed > max_lines) {
        const plan = selectionPlan(total_changed, max_lines);
        initializeSelection(selected, plan);
        var ordinal: usize = 0;
        for (full_diff) |line| {
            const projected = selectedLineFromDiff(line) orelse continue;
            retainSelected(
                selected,
                ordinal,
                total_changed,
                plan,
                projected,
            );
            ordinal += 1;
        }
        return .{
            .output_count = plan.output_count,
            .truncated = true,
        };
    }

    var first_changed: ?usize = null;
    var last_changed: usize = 0;
    var hunk_count: usize = 0;
    var in_hunk = false;
    for (full_diff, 0..) |line, index| {
        if (line.op == .equal) {
            in_hunk = false;
            continue;
        }
        if (!in_hunk) {
            hunk_count += 1;
            in_hunk = true;
        }
        if (first_changed == null) first_changed = index;
        last_changed = index;
    }

    const first = first_changed.?;
    const before = if (first > 0 and full_diff[first - 1].op == .equal)
        first - 1
    else
        null;
    const after = if (last_changed + 1 < full_diff.len and
        full_diff[last_changed + 1].op == .equal)
        last_changed + 1
    else
        null;
    const context_slots = max_lines - total_changed;
    const include_both = hunk_count == 1 and
        before != null and
        after != null and
        context_slots >= 2;
    const include_before = include_both or
        (hunk_count == 1 and
            before != null and
            after == null and
            context_slots >= 1);
    const include_after = include_both or
        (hunk_count == 1 and
            before == null and
            after != null and
            context_slots >= 1);

    var output_count: usize = 0;
    if (include_before) {
        selected[output_count] = selectedContextLine(
            full_diff[before.?],
        );
        output_count += 1;
    }
    for (full_diff) |line| {
        const projected = selectedLineFromDiff(line) orelse continue;
        selected[output_count] = projected;
        output_count += 1;
    }
    if (include_after) {
        selected[output_count] = selectedContextLine(
            full_diff[after.?],
        );
        output_count += 1;
    }
    return .{ .output_count = output_count, .truncated = false };
}

fn selectedLineFromDiff(line: DiffLine) ?SelectedLine {
    return switch (line.op) {
        .equal => null,
        .add => .{
            .op = .addition,
            .new_line = line.new_num,
            .text = line.text,
        },
        .remove => .{
            .op = .deletion,
            .old_line = line.old_num,
            .text = line.text,
        },
    };
}

fn selectedContextLine(line: DiffLine) SelectedLine {
    std.debug.assert(line.op == .equal);
    return .{
        .op = .context,
        .old_line = line.old_num,
        .new_line = line.new_num,
        .text = line.text,
    };
}

fn buildFallbackPreview(
    alloc: Allocator,
    old_text: []const u8,
    new_text: []const u8,
    old_marker: ?[]const u8,
    new_marker: ?[]const u8,
    options: PreviewOptions,
) BoundedPreviewError!BoundedDiffProjection {
    const old_normal_count = countTextLines(old_text);
    const new_normal_count = countTextLines(new_text);
    const comparable_count = @min(old_normal_count, new_normal_count);

    var prefix_count: usize = 0;
    var old_forward = ForwardLineIterator{ .text = old_text };
    var new_forward = ForwardLineIterator{ .text = new_text };
    while (prefix_count < comparable_count) {
        const old_line = old_forward.next().?;
        const new_line = new_forward.next().?;
        if (!std.mem.eql(u8, old_line.text, new_line.text)) break;
        prefix_count += 1;
    }

    var suffix_count: usize = 0;
    var old_reverse = ReverseLineIterator.init(old_text, old_normal_count);
    var new_reverse = ReverseLineIterator.init(new_text, new_normal_count);
    while (prefix_count + suffix_count < comparable_count) {
        const old_line = old_reverse.next().?;
        const new_line = new_reverse.next().?;
        if (!std.mem.eql(u8, old_line.text, new_line.text)) break;
        suffix_count += 1;
    }

    const old_middle_count = old_normal_count - prefix_count - suffix_count;
    const new_middle_count = new_normal_count - prefix_count - suffix_count;
    const deletions = try checkedAdd(old_middle_count, @intFromBool(old_marker != null));
    const additions = try checkedAdd(new_middle_count, @intFromBool(new_marker != null));
    const total_changed = try checkedAdd(additions, deletions);
    const plan = selectionPlan(total_changed, options.max_lines);
    var selected: [max_preview_lines]SelectedLine = undefined;
    initializeSelection(&selected, plan);

    var ordinal: usize = 0;
    old_forward = .{ .text = old_text };
    for (0..prefix_count) |_| _ = old_forward.next();
    for (0..old_middle_count) |_| {
        const line = old_forward.next().?;
        retainSelected(&selected, ordinal, total_changed, plan, .{
            .op = .deletion,
            .old_line = projectedLineNumber(line.number),
            .text = line.text,
        });
        ordinal += 1;
    }

    new_forward = .{ .text = new_text };
    for (0..prefix_count) |_| _ = new_forward.next();
    for (0..new_middle_count) |_| {
        const line = new_forward.next().?;
        retainSelected(&selected, ordinal, total_changed, plan, .{
            .op = .addition,
            .new_line = projectedLineNumber(line.number),
            .text = line.text,
        });
        ordinal += 1;
    }

    if (old_marker) |marker| {
        retainSelected(&selected, ordinal, total_changed, plan, .{
            .op = .deletion,
            .old_line = projectedLineNumber(try checkedAdd(old_normal_count, 1)),
            .text = marker,
        });
        ordinal += 1;
    }
    if (new_marker) |marker| {
        retainSelected(&selected, ordinal, total_changed, plan, .{
            .op = .addition,
            .new_line = projectedLineNumber(try checkedAdd(new_normal_count, 1)),
            .text = marker,
        });
    }

    return materializeProjection(
        alloc,
        selected[0..plan.output_count],
        additions,
        deletions,
        plan.truncated,
        options,
    );
}

fn materializeProjection(
    alloc: Allocator,
    selected: []const SelectedLine,
    additions: usize,
    deletions: usize,
    initially_truncated: bool,
    options: PreviewOptions,
) BoundedPreviewError!BoundedDiffProjection {
    if (selected.len > options.max_lines) return error.PreviewBudgetExceeded;

    const lines = try alloc.alloc(ProjectedLine, selected.len);
    errdefer alloc.free(lines);

    var initialized: usize = 0;
    errdefer for (lines[0..initialized]) |line| alloc.free(line.text);

    var encoded_bytes: usize = 0;
    var truncated = initially_truncated;
    var retained_additions: usize = 0;
    var retained_deletions: usize = 0;
    for (selected) |source| {
        retained_additions += @intFromBool(source.op == .addition);
        retained_deletions += @intFromBool(source.op == .deletion);
    }
    const omitted_additions = additions - retained_additions;
    const omitted_deletions = deletions - retained_deletions;
    for (selected, 0..) |source, index| {
        const remaining = options.max_encoded_preview_bytes - encoded_bytes;
        const row_limit = @min(options.max_encoded_line_bytes, remaining);
        var elision_buffer: [64]u8 = undefined;
        const source_text = if (source.op == .elision)
            formatElisionText(
                &elision_buffer,
                omitted_additions,
                omitted_deletions,
            )
        else
            source.text;
        const encoded = try text_utils.encodeTerminalSafe(
            alloc,
            source_text,
            row_limit,
        );
        lines[index] = .{
            .op = source.op,
            .old_line = source.old_line,
            .new_line = source.new_line,
            .text = encoded.bytes,
        };
        initialized += 1;
        encoded_bytes += encoded.bytes.len;
        truncated = truncated or encoded.truncated;
    }

    return .{
        .lines = lines,
        .additions = additions,
        .deletions = deletions,
        .truncated = truncated,
    };
}

fn selectionPlan(total_changed: usize, max_lines: usize) SelectionPlan {
    if (total_changed == 0) {
        return .{
            .output_count = 1,
            .head_count = 0,
            .tail_count = 0,
            .truncated = false,
        };
    }
    if (total_changed <= max_lines) {
        return .{
            .output_count = total_changed,
            .head_count = total_changed,
            .tail_count = 0,
            .truncated = false,
        };
    }

    const retained_lines = max_lines - 1;
    const head_count = (retained_lines + 1) / 2;
    return .{
        .output_count = max_lines,
        .head_count = head_count,
        .tail_count = retained_lines - head_count,
        .truncated = true,
    };
}

fn initializeSelection(
    selected: *[max_preview_lines]SelectedLine,
    plan: SelectionPlan,
) void {
    if (plan.output_count == 1 and plan.head_count == 0 and !plan.truncated) {
        selected[0] = .{ .op = .notice, .text = "No changes" };
    } else if (plan.truncated) {
        selected[plan.head_count] = .{ .op = .elision, .text = "" };
    }
}

fn formatElisionText(
    buffer: *[64]u8,
    omitted_additions: usize,
    omitted_deletions: usize,
) []const u8 {
    std.debug.assert(omitted_additions > 0 or omitted_deletions > 0);
    var end: usize = 0;

    if (omitted_additions > 0 and omitted_deletions > 0) {
        const prefix = "⋯ +";
        @memcpy(buffer[end..][0..prefix.len], prefix);
        end += prefix.len;
        end += std.fmt.printInt(buffer[end..], omitted_additions, 10, .lower, .{});

        const separator = " -";
        @memcpy(buffer[end..][0..separator.len], separator);
        end += separator.len;
        end += std.fmt.printInt(buffer[end..], omitted_deletions, 10, .lower, .{});
    } else {
        const prefix = if (omitted_additions > 0) "⋯ +" else "⋯ -";
        const omitted = if (omitted_additions > 0) omitted_additions else omitted_deletions;
        @memcpy(buffer[end..][0..prefix.len], prefix);
        end += prefix.len;
        end += std.fmt.printInt(buffer[end..], omitted, 10, .lower, .{});
    }

    const suffix = " omitted";
    @memcpy(buffer[end..][0..suffix.len], suffix);
    end += suffix.len;
    return buffer[0..end];
}

fn selectionSlot(
    ordinal: usize,
    total_changed: usize,
    plan: SelectionPlan,
) ?usize {
    if (!plan.truncated) return ordinal;
    if (ordinal < plan.head_count) return ordinal;

    const tail_start = total_changed - plan.tail_count;
    if (ordinal >= tail_start) {
        return plan.head_count + 1 + ordinal - tail_start;
    }
    return null;
}

fn retainSelected(
    selected: *[max_preview_lines]SelectedLine,
    ordinal: usize,
    total_changed: usize,
    plan: SelectionPlan,
    line: SelectedLine,
) void {
    if (selectionSlot(ordinal, total_changed, plan)) |slot| {
        selected[slot] = line;
    }
}

fn countTextLines(text: []const u8) usize {
    if (text.len == 0) return 0;
    var count: usize = 0;
    for (text) |byte| {
        if (byte == '\n') count += 1;
    }
    if (text[text.len - 1] != '\n') count += 1;
    return count;
}

fn indexLineStarts(alloc: Allocator, text: []const u8) Allocator.Error![]usize {
    const starts = try alloc.alloc(usize, countTextLines(text));
    var cursor: usize = 0;
    for (starts) |*start| {
        start.* = cursor;
        cursor = if (std.mem.findScalarPos(u8, text, cursor, '\n')) |newline|
            newline + 1
        else
            text.len;
    }
    return starts;
}

fn indexedTextLine(text: []const u8, starts: []const usize, index: usize) TextLine {
    const start = starts[index];
    const end = if (index + 1 < starts.len)
        starts[index + 1] - 1
    else if (text.len > 0 and text[text.len - 1] == '\n')
        text.len - 1
    else
        text.len;
    return .{
        .number = index + 1,
        .text = text[start..end],
    };
}

fn trailingNewlineMarker(
    old_text: []const u8,
    new_text: []const u8,
    old_side: bool,
) ?[]const u8 {
    if (old_text.len == 0 or new_text.len == 0) return null;
    const old_has_trailing_newline = std.mem.endsWith(u8, old_text, "\n");
    const new_has_trailing_newline = std.mem.endsWith(u8, new_text, "\n");
    if (old_has_trailing_newline == new_has_trailing_newline) return null;
    if (old_side and old_has_trailing_newline) return trailing_newline_removed_marker;
    if (!old_side and new_has_trailing_newline) return trailing_newline_added_marker;
    return null;
}

fn checkedAdd(a: usize, b: usize) BoundedPreviewError!usize {
    return std.math.add(usize, a, b) catch error.ArithmeticOverflow;
}

fn checkedMul(a: usize, b: usize) BoundedPreviewError!usize {
    return std.math.mul(usize, a, b) catch error.ArithmeticOverflow;
}

fn projectedLineNumber(number: usize) ?u32 {
    if (number > std.math.maxInt(u32)) return null;
    return @intCast(number);
}

fn appendLines(alloc: Allocator, lines: *std.ArrayList([]const u8), text: []const u8) !void {
    var start: usize = 0;
    for (text, 0..) |byte, index| {
        if (byte == '\n') {
            try lines.append(alloc, text[start..index]);
            start = index + 1;
        }
    }
    if (start < text.len) {
        try lines.append(alloc, text[start..]);
    }
}

fn appendTrailingNewlineMarker(
    alloc: Allocator,
    old_lines: *std.ArrayList([]const u8),
    new_lines: *std.ArrayList([]const u8),
    old_text: []const u8,
    new_text: []const u8,
) !void {
    if (old_text.len == 0 or new_text.len == 0) return;
    const old_has_trailing_newline = std.mem.endsWith(u8, old_text, "\n");
    const new_has_trailing_newline = std.mem.endsWith(u8, new_text, "\n");
    if (old_has_trailing_newline == new_has_trailing_newline) return;

    if (old_has_trailing_newline) {
        try old_lines.append(alloc, trailing_newline_removed_marker);
    } else {
        try new_lines.append(alloc, trailing_newline_added_marker);
    }
}
