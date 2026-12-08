const std = @import("std");
const fmt_rt = @import("../../core/shared/fmt_rt.zig");
const build_options = @import("build_options");
const glob_pattern = @import("../../core/workspace/glob_pattern.zig");
const grep_search = @import("../../core/workspace/grep_search.zig");
const tool_files = @import("../../core/workspace/tool_files.zig");
const io_mod = @import("../../core/shared/io.zig");
const mem_utils = @import("../../core/shared/mem_utils.zig");
const model_context_encoding = @import("../../core/shared/model_context_encoding.zig");
const pathing = @import("../../core/workspace/pathing.zig");
const text_utils = @import("../../core/shared/text_utils.zig");
const tool_dispatch = @import("../../core/tooling/tool_dispatch.zig");
const tool_args = @import("../../core/tooling/tool_args.zig");
const tool_result_errors = @import("../../core/tooling/tool_result_errors.zig");

const Allocator = std.mem.Allocator;

const output_cap = grep_search.output_cap;
const context_lines_cap: usize = 5;
const context_file_byte_cap: usize = 200 * 1024;

const OutputMode = enum {
    matches,
    files_with_matches,
    count,
};

pub const Input = struct {
    pattern: []u8,
    path: []u8,
    include: ?[]u8,
    case_insensitive: bool,
    mode: OutputMode = .matches,
    head_limit: usize,
    offset: usize,
    context_lines: usize = 0,

    pub fn deinit(self: *Input, alloc: Allocator) void {
        alloc.free(self.pattern);
        alloc.free(self.path);
        if (self.include) |include| alloc.free(include);
        self.* = .{
            .pattern = &.{},
            .path = &.{},
            .include = null,
            .case_insensitive = false,
            .mode = .matches,
            .head_limit = output_cap,
            .offset = 0,
            .context_lines = 0,
        };
    }
};

pub fn decode(ctx: tool_dispatch.DispatchContext, args_json: []const u8) tool_dispatch.DispatchError!tool_dispatch.DecodeResult {
    var args: tool_args.ArgsDecoder = .{ .alloc = ctx.allocator, .scratch = ctx.scratch_allocator, .tool = "grep_files" };
    var parsed = args.parse(args_json) catch |err| return .{ .failure = try args.takeFailure(err) };
    defer parsed.deinit();
    const object = parsed.value.object;
    const pattern = args.requiredString(object, "pattern") catch |err| return .{ .failure = try args.takeFailure(err) };
    const path_string = args.optionalString(object, "path") catch |err| return .{ .failure = try args.takeFailure(err) };
    const include_string = args.optionalString(object, "include") catch |err| return .{ .failure = try args.takeFailure(err) };
    const case_insensitive = if (object.get("case_insensitive")) |value| switch (value) {
        .null => false,
        .bool => |enabled| enabled,
        else => return .{ .failure = try ctx.allocator.dupe(u8, "grep_files field \"case_insensitive\" must be a boolean") },
    } else false;
    const raw_mode = args.optionalString(object, "mode") catch |err| return .{ .failure = try args.takeFailure(err) };
    const mode: OutputMode = if (raw_mode) |raw| std.meta.stringToEnum(OutputMode, raw) orelse {
        return .{ .failure = try ctx.allocator.dupe(u8, "grep_files field \"mode\" must be one of matches, files_with_matches, count") };
    } else .matches;

    const head_limit = switch (try parseOptionalInteger(ctx.allocator, object, "head_limit", 1, "positive")) {
        .missing => if (ctx.output_view == .data) std.math.maxInt(usize) else output_cap,
        .value => |value| if (ctx.output_view == .data) value else @min(value, output_cap),
        .failure => |body| return .{ .failure = body },
    };
    const offset = switch (try parseOptionalInteger(ctx.allocator, object, "offset", 0, "non-negative")) {
        .missing => 0,
        .value => |value| value,
        .failure => |body| return .{ .failure = body },
    };
    const context_lines = switch (try parseOptionalInteger(ctx.allocator, object, "context_lines", 0, "non-negative")) {
        .missing => 0,
        .value => |value| @min(value, context_lines_cap),
        .failure => |body| return .{ .failure = body },
    };

    const owned_pattern = try ctx.allocator.dupe(u8, pattern);
    errdefer ctx.allocator.free(owned_pattern);
    const effective_path = if (path_string) |path|
        if (path.len == 0) "." else path
    else
        ".";
    const owned_path = try ctx.allocator.dupe(u8, effective_path);
    errdefer ctx.allocator.free(owned_path);
    const owned_include = if (include_string) |value| try ctx.allocator.dupe(u8, value) else null;
    errdefer if (owned_include) |include| ctx.allocator.free(include);

    const input = try ctx.allocator.create(Input);
    errdefer ctx.allocator.destroy(input);
    input.* = .{
        .pattern = owned_pattern,
        .path = owned_path,
        .include = owned_include,
        .case_insensitive = case_insensitive,
        .mode = mode,
        .head_limit = head_limit,
        .offset = offset,
        .context_lines = context_lines,
    };

    return .{ .input = .{ .ptr = input, .deinit_fn = inputDeinit } };
}

fn inputDeinit(ptr: *anyopaque, alloc: Allocator) void {
    const input: *Input = @ptrCast(@alignCast(ptr));
    input.deinit(alloc);
    alloc.destroy(input);
}

const OptionalIntegerParse = union(enum) {
    missing,
    value: usize,
    failure: []u8,
};

fn parseOptionalInteger(
    alloc: Allocator,
    object: std.json.ObjectMap,
    key: []const u8,
    min_value: i64,
    description: []const u8,
) tool_dispatch.DispatchError!OptionalIntegerParse {
    const value = object.get(key) orelse return .missing;
    if (value != .integer or value.integer < min_value) {
        return .{ .failure = try fmt_rt.allocPrint(alloc, "grep_files field \"{s}\" must be a {s} integer", .{ key, description }) };
    }
    return .{ .value = @intCast(value.integer) };
}

pub fn validate(_: tool_dispatch.DispatchContext, _: tool_dispatch.ToolInput) tool_dispatch.DispatchError!?[]u8 {
    return null;
}

pub fn call(ctx: tool_dispatch.DispatchContext, erased: tool_dispatch.ToolInput) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    const result = try callWithOps(ctx, erased, .{});
    holdForTest();
    return result;
}

fn holdForTest() void {
    if (comptime build_options.libfx) return;
    const release_path = io_mod.getenvAbsolutePath("FX_TEST_GREP_RELEASE") orelse return;
    while (true) : (io_mod.sleep(std.time.ns_per_ms)) {
        std.Io.Dir.accessAbsolute(io_mod.getIo(), release_path, .{}) catch continue;
        return;
    }
}

const StatRootFn = *const fn ([]const u8) anyerror!std.Io.File.Stat;
const CollectDirectoryFn = *const fn (
    Allocator,
    Allocator,
    []const u8,
    []const u8,
    []const u8,
    bool,
    []const []const u8,
    ?glob_pattern.Pattern,
) anyerror!grep_search.Result;
const CollectFileFn = *const fn (
    Allocator,
    []const u8,
    []const u8,
    []const u8,
    bool,
    ?glob_pattern.Pattern,
) anyerror!grep_search.Result;
const CountDirectoryFn = *const fn (
    Allocator,
    Allocator,
    []const u8,
    []const u8,
    []const u8,
    bool,
    []const []const u8,
    ?glob_pattern.Pattern,
) anyerror!grep_search.CountResult;
const CountFileFn = *const fn (
    Allocator,
    []const u8,
    []const u8,
    []const u8,
    bool,
    ?glob_pattern.Pattern,
) anyerror!grep_search.CountResult;

const CallOps = struct {
    stat_root: StatRootFn = statRoot,
    collect_directory: CollectDirectoryFn = grep_search.collectDirectoryMatchesWithIgnored,
    collect_file: CollectFileFn = grep_search.collectRegularFileRoot,
    count_directory: CountDirectoryFn = grep_search.countDirectoryMatchesWithIgnored,
    count_file: CountFileFn = grep_search.countRegularFileRoot,
};

const SearchOutcome = union(enum) {
    matches: grep_search.Result,
    count: grep_search.CountResult,
    failure: []u8,
};

fn callWithOps(ctx: tool_dispatch.DispatchContext, erased: tool_dispatch.ToolInput, ops: CallOps) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    const input = erased.as(Input);

    var arena_state = std.heap.ArenaAllocator.init(ctx.scratch_allocator);
    defer mem_utils.deinit_arena(arena_state);
    const arena = arena_state.allocator();

    const absolute_root = pathing.resolveWorkspaceOrExternalPath(arena, ctx.workspace_root, input.path) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        if (tool_result_errors.isFilesystemAccessDenied(err)) {
            return .{ .failure = try tool_result_errors.filesystemAccessDeniedJson(ctx.allocator, "grep_files", input.path, err) };
        }
        return tool_dispatch.failureWithScalar(ctx, "Unable to resolve grep search root: {f} ({s})", .{ model_context_encoding.scalar(input.path), @errorName(err) });
    };

    var include_pattern: ?glob_pattern.Pattern = null;
    if (input.include) |include| {
        include_pattern = glob_pattern.Pattern.compile(arena, include) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.PatternTooLong => return .{ .failure = try fmt_rt.allocPrint(ctx.allocator, "grep_files field \"include\" must be at most {d} bytes", .{glob_pattern.max_pattern_bytes}) },
        };
    }

    const root_stat = ops.stat_root(absolute_root) catch |err| {
        if (tool_result_errors.isFilesystemAccessDenied(err)) {
            return .{ .failure = try tool_result_errors.filesystemAccessDeniedJson(ctx.allocator, "grep_files", absolute_root, err) };
        }
        return tool_dispatch.failureWithScalar(ctx, "Unable to stat grep search root: {f} ({s})", .{ model_context_encoding.scalar(absolute_root), @errorName(err) });
    };

    return switch (try searchGrepRoot(ctx, arena, input, absolute_root, root_stat, include_pattern, ops)) {
        .failure => |body| .{ .failure = body },
        .count => |count_result| if (ctx.output_view == .data)
            .{ .success = try fmt_rt.allocPrint(ctx.allocator, "{d}\n", .{count_result.matching_lines}) }
        else
            .{ .success = try formatCount(ctx.allocator, input.pattern, count_result) },
        .matches => |search_result| if (ctx.output_view == .data) try formatData(ctx.allocator, arena, input, search_result) else switch (input.mode) {
            .matches => .{ .success = try formatMatches(ctx.allocator, arena, ctx.workspace_root, input.pattern, search_result, input.head_limit, input.offset, input.context_lines, ctx.max_list_entries, ctx.max_read_file_line_len) },
            .files_with_matches => .{ .success = try formatFilesWithMatches(ctx.allocator, arena, ctx.workspace_root, input.pattern, search_result, input.head_limit, input.offset, ctx.max_list_entries) },
            .count => unreachable,
        },
    };
}

fn searchGrepRoot(
    ctx: tool_dispatch.DispatchContext,
    arena: Allocator,
    input: *const Input,
    absolute_root: []const u8,
    root_stat: std.Io.File.Stat,
    include_pattern: ?glob_pattern.Pattern,
    ops: CallOps,
) tool_dispatch.DispatchError!SearchOutcome {
    return switch (root_stat.kind) {
        .directory => switch (input.mode) {
            .count => .{ .count = ops.count_directory(ctx.scratch_allocator, arena, ctx.workspace_root, absolute_root, input.pattern, input.case_insensitive, ctx.ignored_list_entries, include_pattern) catch |err| {
                return searchFailure(ctx, absolute_root, "walk grep search root", err);
            } },
            .matches, .files_with_matches => .{ .matches = ops.collect_directory(ctx.scratch_allocator, arena, ctx.workspace_root, absolute_root, input.pattern, input.case_insensitive, ctx.ignored_list_entries, include_pattern) catch |err| {
                return searchFailure(ctx, absolute_root, "walk grep search root", err);
            } },
        },
        .file => switch (input.mode) {
            .count => .{ .count = ops.count_file(arena, ctx.workspace_root, absolute_root, input.pattern, input.case_insensitive, include_pattern) catch |err| {
                return searchFailure(ctx, absolute_root, "scan grep file root", err);
            } },
            .matches, .files_with_matches => .{ .matches = ops.collect_file(arena, ctx.workspace_root, absolute_root, input.pattern, input.case_insensitive, include_pattern) catch |err| {
                return searchFailure(ctx, absolute_root, "scan grep file root", err);
            } },
        },
        else => .{ .failure = (try tool_dispatch.failureWithScalar(ctx, "Not a regular file or directory: {f}", .{model_context_encoding.scalar(absolute_root)})).failure },
    };
}

fn searchFailure(
    ctx: tool_dispatch.DispatchContext,
    absolute_root: []const u8,
    action: []const u8,
    err: anyerror,
) tool_dispatch.DispatchError!SearchOutcome {
    if (err == error.OutOfMemory) return error.OutOfMemory;
    if (tool_result_errors.isFilesystemAccessDenied(err)) {
        return .{ .failure = try tool_result_errors.filesystemAccessDeniedJson(ctx.allocator, "grep_files", absolute_root, err) };
    }
    return .{ .failure = (try tool_dispatch.failureWithScalar(ctx, "Unable to {s}: {f} ({s})", .{ action, model_context_encoding.scalar(absolute_root), @errorName(err) })).failure };
}

fn statRoot(absolute_root: []const u8) anyerror!std.Io.File.Stat {
    return io_mod.statFile(std.Io.Dir.cwd(), absolute_root, .{});
}

fn formatMatches(
    alloc: Allocator,
    arena: Allocator,
    workspace_root: []const u8,
    pattern: []const u8,
    result: grep_search.Result,
    head_limit: usize,
    offset: usize,
    context_lines: usize,
    max_list_entries: usize,
    max_read_file_line_len: usize,
) tool_dispatch.DispatchError![]u8 {
    const matches = result.matches;
    const effective_limit = @min(head_limit, max_list_entries);
    const start = @min(offset, matches.len);
    const end = @min(start + effective_limit, matches.len);
    const emitted = end - start;

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();

    if (matches.len == 0) {
        out.writer.print("[grep] no matches for {f}\n", .{text_utils.terminalSafe(pattern)}) catch return error.OutOfMemory;
    } else if (emitted == 0) {
        out.writer.print("[grep] no matches for {f} at offset {d} ({d} total matches)\n", .{ text_utils.terminalSafe(pattern), offset, matches.len }) catch return error.OutOfMemory;
    } else {
        if (start == 0 and end == matches.len) {
            out.writer.print("[grep] {d} matches for {f}\n", .{ emitted, text_utils.terminalSafe(pattern) }) catch return error.OutOfMemory;
        } else {
            out.writer.print("[grep] {d} matches for {f} (showing {d}-{d} of {d})\n", .{ emitted, text_utils.terminalSafe(pattern), start + 1, end, matches.len }) catch return error.OutOfMemory;
        }
        for (matches[start..end]) |match| {
            const display_path = displayPath(arena, workspace_root, match.absolute_path) catch |err| fallback: {
                if (err == error.OutOfMemory) return error.OutOfMemory;
                break :fallback match.absolute_path;
            };
            writeMatchWithContext(arena, &out.writer, match, display_path, context_lines, max_read_file_line_len) catch return error.OutOfMemory;
        }
    }

    if (end < matches.len) {
        fmt_rt.print(&out.writer, "... more matches available; use offset {d} to continue\n", .{end}) catch return error.OutOfMemory;
    }
    try writeGrepResultNotes(&out.writer, result);

    return try out.toOwnedSlice();
}

fn writeMatchWithContext(
    arena: Allocator,
    writer: *std.Io.Writer,
    match: grep_search.Match,
    display_path: []const u8,
    context_lines: usize,
    max_read_file_line_len: usize,
) !void {
    const content = if (context_lines > 0) try readContextContent(arena, match.absolute_path) else null;
    if (content) |text| {
        const first_line = if (match.line_number > context_lines) match.line_number - context_lines else 1;
        try writeContextRange(arena, writer, display_path, text, first_line, match.line_number, max_read_file_line_len);
    }
    try writeMatchLine(arena, writer, display_path, match, max_read_file_line_len);
    if (content) |text| {
        try writeContextRange(arena, writer, display_path, text, match.line_number + 1, match.line_number + context_lines + 1, max_read_file_line_len);
    }
}

fn readContextContent(arena: Allocator, absolute_path: []const u8) !?[]const u8 {
    var file = io_mod.openExistingReadOnlyRegularFile(std.Io.Dir.cwd(), absolute_path, .follow) catch return null;
    defer file.close(io_mod.getIo());
    const content = io_mod.readFileToEnd(arena, &file, context_file_byte_cap + 1) catch return null;
    if (content.len > context_file_byte_cap) return null;
    if (!text_utils.isModelSafeText(content)) return null;
    return content;
}

fn writeContextRange(
    arena: Allocator,
    writer: *std.Io.Writer,
    display_path: []const u8,
    content: []const u8,
    start_line: usize,
    end_line_exclusive: usize,
    max_read_file_line_len: usize,
) !void {
    var line_number: usize = 1;
    var cursor: usize = 0;
    while (nextRealLine(content, &cursor)) |line| : (line_number += 1) {
        if (line_number < start_line) continue;
        if (line_number >= end_line_exclusive) break;
        try writer.print("   {f}:{d}- ", .{ text_utils.terminalSafe(display_path), line_number });
        try writeClippedLine(arena, writer, line, max_read_file_line_len);
    }
}

fn nextRealLine(content: []const u8, cursor: *usize) ?[]const u8 {
    if (cursor.* >= content.len) return null;

    const start = cursor.*;
    if (std.mem.findScalar(u8, content[start..], '\n')) |newline_offset| {
        const end = start + newline_offset;
        cursor.* = end + 1;
        return content[start..end];
    }

    cursor.* = content.len;
    return content[start..];
}

fn writeMatchLine(
    arena: Allocator,
    writer: *std.Io.Writer,
    display_path: []const u8,
    match: grep_search.Match,
    max_read_file_line_len: usize,
) !void {
    try writer.print(" - {f}:{d}: ", .{ text_utils.terminalSafe(display_path), match.line_number });
    try writeClippedLine(arena, writer, match.line, max_read_file_line_len);
}

fn writeClippedLine(arena: Allocator, writer: *std.Io.Writer, line: []const u8, max_read_file_line_len: usize) !void {
    const clipped_len = text_utils.utf8BackwardBoundary(line, max_read_file_line_len);
    var safe_line: std.ArrayList(u8) = .empty;
    try text_utils.appendTerminalSafeLine(arena, &safe_line, line[0..clipped_len]);
    try writer.writeAll(safe_line.items);
    if (line.len > max_read_file_line_len) {
        try writer.writeAll("...");
    }
    try writer.writeByte('\n');
}

fn formatFilesWithMatches(
    alloc: Allocator,
    arena: Allocator,
    workspace_root: []const u8,
    pattern: []const u8,
    result: grep_search.Result,
    head_limit: usize,
    offset: usize,
    max_list_entries: usize,
) tool_dispatch.DispatchError![]u8 {
    var seen: std.array_hash_map.String(void) = .empty;
    defer seen.deinit(arena);
    var files: std.ArrayList([]const u8) = .empty;
    defer files.deinit(arena);

    for (result.matches) |match| {
        if (seen.contains(match.absolute_path)) continue;
        try seen.put(arena, match.absolute_path, {});
        const display_path = displayPath(arena, workspace_root, match.absolute_path) catch |err| fallback: {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            break :fallback match.absolute_path;
        };
        try files.append(arena, display_path);
    }

    const effective_limit = @min(head_limit, max_list_entries);
    const start = @min(offset, files.items.len);
    const end = @min(start + effective_limit, files.items.len);
    const emitted = end - start;

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();

    if (files.items.len == 0) {
        out.writer.print("[grep] no files with matches for {f}\n", .{text_utils.terminalSafe(pattern)}) catch return error.OutOfMemory;
    } else if (emitted == 0) {
        out.writer.print("[grep] no files with matches for {f} at offset {d} ({d} total files)\n", .{ text_utils.terminalSafe(pattern), offset, files.items.len }) catch return error.OutOfMemory;
    } else {
        if (start == 0 and end == files.items.len) {
            out.writer.print("[grep] {d} files with matches for {f}\n", .{ emitted, text_utils.terminalSafe(pattern) }) catch return error.OutOfMemory;
        } else {
            out.writer.print("[grep] {d} files with matches for {f} (showing {d}-{d} of {d})\n", .{ emitted, text_utils.terminalSafe(pattern), start + 1, end, files.items.len }) catch return error.OutOfMemory;
        }
        for (files.items[start..end]) |path| {
            out.writer.print(" - {f}\n", .{text_utils.terminalSafe(path)}) catch return error.OutOfMemory;
        }
    }
    if (end < files.items.len) {
        fmt_rt.print(&out.writer, "... more files available; use offset {d} to continue\n", .{end}) catch return error.OutOfMemory;
    }
    try writeGrepResultNotes(&out.writer, result);

    return try out.toOwnedSlice();
}

fn formatData(alloc: Allocator, arena: Allocator, input: *const Input, result: grep_search.Result) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    if (result.truncated_reason != null) {
        return .{ .failure = try fmt_rt.allocPrint(alloc, "More than {d} lines match {s}; narrow the pattern, the path, or include.", .{ grep_search.collection_cap, input.pattern }) };
    }
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    var emitted: usize = 0;
    var skipped: usize = 0;
    var seen: std.array_hash_map.String(void) = .empty;
    defer seen.deinit(arena);
    for (result.matches) |match| {
        if (input.mode == .files_with_matches) {
            if (seen.contains(match.absolute_path)) continue;
            try seen.put(arena, match.absolute_path, {});
        }
        if (skipped < input.offset) {
            skipped += 1;
            continue;
        }
        if (emitted == input.head_limit) break;
        emitted += 1;
        if (input.mode == .files_with_matches) {
            out.writer.print("{s}\n", .{match.absolute_path}) catch return error.OutOfMemory;
            continue;
        }
        const content = if (input.context_lines > 0) try readContextContent(arena, match.absolute_path) else null;
        if (content) |text| try writeDataContext(&out.writer, match.absolute_path, text, match.line_number -| input.context_lines, match.line_number);
        out.writer.print("{s}:{d}:{s}\n", .{ match.absolute_path, match.line_number, match.line }) catch return error.OutOfMemory;
        if (content) |text| try writeDataContext(&out.writer, match.absolute_path, text, match.line_number + 1, match.line_number + input.context_lines + 1);
    }
    return .{ .success = try out.toOwnedSlice() };
}

fn writeDataContext(writer: *std.Io.Writer, path: []const u8, content: []const u8, start_line: usize, end_line_exclusive: usize) error{OutOfMemory}!void {
    var line_number: usize = 1;
    var cursor: usize = 0;
    while (nextRealLine(content, &cursor)) |line| : (line_number += 1) {
        if (line_number < @max(start_line, 1)) continue;
        if (line_number >= end_line_exclusive) break;
        writer.print("{s}-{d}-{s}\n", .{ path, line_number, line }) catch return error.OutOfMemory;
    }
}

fn writeGrepResultNotes(
    writer: *std.Io.Writer,
    result: grep_search.Result,
) error{OutOfMemory}!void {
    if (result.truncated_reason) |reason| {
        switch (reason) {
            .collection_cap => fmt_rt.print(writer, "... match collection cap reached at {d} matches before all candidate files were scanned\n", .{grep_search.collection_cap}) catch return error.OutOfMemory,
        }
    }
    try candidateCompleteness(result).writeNotes(writer);
}

fn candidateCompleteness(result: anytype) tool_files.Completeness {
    return .{
        .incomplete = result.candidate_incomplete,
        .cap_reached = result.candidate_cap_reached,
        .candidate_cap = result.candidate_cap,
        .skipped_overlong = result.skipped_overlong,
        .skipped_by_name = result.skipped_by_name,
    };
}

fn formatCount(
    alloc: Allocator,
    pattern: []const u8,
    result: grep_search.CountResult,
) tool_dispatch.DispatchError![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();

    out.writer.print("[grep] count {d} matching lines in {d} files for {f}\n", .{ result.matching_lines, result.matching_files, text_utils.terminalSafe(pattern) }) catch return error.OutOfMemory;
    try candidateCompleteness(result).writeNotes(&out.writer);
    return try out.toOwnedSlice();
}

fn displayPath(arena: Allocator, workspace_root: []const u8, absolute_path: []const u8) ![]const u8 {
    if (workspace_root.len == 0) return absolute_path;
    return pathing.workspaceRelativePath(arena, workspace_root, absolute_path);
}

pub fn readsOnly(_: tool_dispatch.ToolInput) bool {
    return true;
}

pub fn isIrreversible(_: tool_dispatch.ToolInput) bool {
    return false;
}
