const std = @import("std");
const builtin = @import("builtin");
const debug_trace = @import("../shared/debug_trace.zig");
const glob_pattern = @import("glob_pattern.zig");
const io_mod = @import("../shared/io.zig");
const pathing = @import("pathing.zig");
const text_utils = @import("../shared/text_utils.zig");
const tool_files = @import("tool_files.zig");

const Allocator = std.mem.Allocator;

pub const output_cap: usize = 200;

pub const collection_cap: usize = 2000;

const chunk_bytes: usize = 64 * 1024;

pub const Match = struct {
    absolute_path: []const u8,
    line_number: usize,
    line: []const u8,
};

pub const TruncatedReason = enum {
    collection_cap,
};

pub const Result = struct {
    matches: []const Match,
    truncated_reason: ?TruncatedReason = null,
    candidate_count: usize = 0,
    candidate_cap: usize = tool_files.default_candidate_cap,
    candidate_incomplete: bool = false,
    candidate_cap_reached: bool = false,
    skipped_overlong: usize = 0,
    skipped_by_name: tool_files.SkippedByName = .{},
};

pub const CountResult = struct {
    matching_lines: usize = 0,
    matching_files: usize = 0,
    candidate_count: usize = 0,
    candidate_cap: usize = tool_files.default_candidate_cap,
    candidate_incomplete: bool = false,
    candidate_cap_reached: bool = false,
    skipped_overlong: usize = 0,
    skipped_by_name: tool_files.SkippedByName = .{},
};

pub fn collectDirectoryMatches(
    scratch: Allocator,
    arena: Allocator,
    workspace_root: []const u8,
    absolute_root: []const u8,
    pattern: []const u8,
    case_insensitive: bool,
    include: ?glob_pattern.Pattern,
) !Result {
    return collectDirectoryMatchesWithIgnored(scratch, arena, workspace_root, absolute_root, pattern, case_insensitive, tool_files.default_skipped_names, include);
}

pub fn collectDirectoryMatchesWithIgnored(
    scratch: Allocator,
    arena: Allocator,
    workspace_root: []const u8,
    absolute_root: []const u8,
    pattern: []const u8,
    case_insensitive: bool,
    ignored_names: []const []const u8,
    include: ?glob_pattern.Pattern,
) !Result {
    return collectDirectoryMatchesWithOptions(scratch, arena, workspace_root, absolute_root, pattern, case_insensitive, ignored_names, include, .{});
}

pub fn countDirectoryMatchesWithIgnored(
    scratch: Allocator,
    arena: Allocator,
    workspace_root: []const u8,
    absolute_root: []const u8,
    pattern: []const u8,
    case_insensitive: bool,
    ignored_names: []const []const u8,
    include: ?glob_pattern.Pattern,
) !CountResult {
    return countDirectoryMatchesWithOptions(scratch, arena, workspace_root, absolute_root, pattern, case_insensitive, ignored_names, include, .{});
}

fn collectDirectoryMatchesWithOptions(
    scratch: Allocator,
    arena: Allocator,
    workspace_root: []const u8,
    absolute_root: []const u8,
    pattern: []const u8,
    case_insensitive: bool,
    ignored_names: []const []const u8,
    include: ?glob_pattern.Pattern,
    list_options: tool_files.Options,
) !Result {
    const listing = try listCandidates(scratch, arena, workspace_root, absolute_root, ignored_names, list_options);
    var matches: std.ArrayList(Match) = .empty;
    errdefer matches.deinit(arena);
    const truncated_reason = try scanCandidateList(scratch, arena, workspace_root, absolute_root, listing.files, pattern, case_insensitive, include, &matches);
    return finishMatches(arena, &matches, truncated_reason, .fromListing(listing));
}

fn countDirectoryMatchesWithOptions(
    scratch: Allocator,
    arena: Allocator,
    workspace_root: []const u8,
    absolute_root: []const u8,
    pattern: []const u8,
    case_insensitive: bool,
    ignored_names: []const []const u8,
    include: ?glob_pattern.Pattern,
    list_options: tool_files.Options,
) !CountResult {
    const listing = try listCandidates(scratch, arena, workspace_root, absolute_root, ignored_names, list_options);
    var count_result: CountResult = .{ .candidate_cap = listing.candidate_cap };
    try countCandidateList(scratch, workspace_root, absolute_root, listing.files, pattern, case_insensitive, include, &count_result);
    return finishCount(count_result, .fromListing(listing));
}

fn listCandidates(
    scratch: Allocator,
    arena: Allocator,
    workspace_root: []const u8,
    absolute_root: []const u8,
    ignored_names: []const []const u8,
    list_options: tool_files.Options,
) !tool_files.Listing {
    var options = list_options;
    options.skipped_names = ignored_names;
    options.include_hidden_in_repository = true;
    return tool_files.list(scratch, arena, workspace_root, absolute_root, options);
}

pub fn collectRegularFileRoot(
    arena: Allocator,
    workspace_root: []const u8,
    absolute_path: []const u8,
    pattern: []const u8,
    case_insensitive: bool,
    include: ?glob_pattern.Pattern,
) !Result {
    var matches: std.ArrayList(Match) = .empty;
    errdefer matches.deinit(arena);

    if (!try fileRootIncluded(arena, workspace_root, absolute_path, include)) {
        return finishMatches(arena, &matches, null, .{
            .cap = tool_files.default_candidate_cap,
        });
    }

    const file = try io_mod.openExistingReadOnlyRegularFile(std.Io.Dir.cwd(), absolute_path, .follow);
    defer file.close(io_mod.getIo());
    var buffers: ScanBuffers = undefined;
    buffers.init();
    defer buffers.deinit(arena);
    const truncated_reason = try scanFileAt(arena, absolute_path, file, pattern, case_insensitive, &buffers, &matches);

    return finishMatches(arena, &matches, truncated_reason, .{
        .count = 1,
        .cap = tool_files.default_candidate_cap,
    });
}

pub fn countRegularFileRoot(
    arena: Allocator,
    workspace_root: []const u8,
    absolute_path: []const u8,
    pattern: []const u8,
    case_insensitive: bool,
    include: ?glob_pattern.Pattern,
) !CountResult {
    if (!try fileRootIncluded(arena, workspace_root, absolute_path, include)) {
        return finishCount(.{}, .{ .cap = tool_files.default_candidate_cap });
    }

    const file = try io_mod.openExistingReadOnlyRegularFile(std.Io.Dir.cwd(), absolute_path, .follow);
    defer file.close(io_mod.getIo());
    var buffers: ScanBuffers = undefined;
    buffers.init();
    defer buffers.deinit(arena);
    const file_count = try countFileAt(arena, absolute_path, file, pattern, case_insensitive, &buffers);
    return finishCount(.{
        .matching_lines = file_count.matching_lines,
        .matching_files = if (file_count.matching_lines > 0) 1 else 0,
    }, .{
        .count = 1,
        .cap = tool_files.default_candidate_cap,
    });
}

fn fileRootIncluded(arena: Allocator, workspace_root: []const u8, absolute_path: []const u8, include: ?glob_pattern.Pattern) Allocator.Error!bool {
    const include_pattern = include orelse return true;
    if (!include_pattern.has_path_separator) return include_pattern.matchesBasename(std.Io.Dir.path.basename(absolute_path));
    return include_pattern.matchesPath(try pathing.workspaceRelativePath(arena, workspace_root, absolute_path));
}

const CandidateStats = struct {
    count: usize = 0,
    cap: usize = tool_files.default_candidate_cap,
    incomplete: bool = false,
    cap_reached: bool = false,
    skipped_overlong: usize = 0,
    skipped_by_name: tool_files.SkippedByName = .{},

    fn fromListing(listing: tool_files.Listing) CandidateStats {
        return .{
            .count = listing.files.len,
            .cap = listing.candidate_cap,
            .incomplete = listing.incomplete,
            .cap_reached = listing.cap_reached,
            .skipped_overlong = listing.skipped_overlong,
            .skipped_by_name = listing.skipped_by_name,
        };
    }
};

fn finishMatches(arena: Allocator, matches: *std.ArrayList(Match), truncated_reason: ?TruncatedReason, stats: CandidateStats) !Result {
    return .{
        .matches = try matches.toOwnedSlice(arena),
        .truncated_reason = truncated_reason,
        .candidate_count = stats.count,
        .candidate_cap = stats.cap,
        .candidate_incomplete = stats.incomplete,
        .candidate_cap_reached = stats.cap_reached,
        .skipped_overlong = stats.skipped_overlong,
        .skipped_by_name = stats.skipped_by_name,
    };
}

fn finishCount(result: CountResult, stats: CandidateStats) CountResult {
    var out = result;
    out.candidate_count = stats.count;
    out.candidate_cap = stats.cap;
    out.candidate_incomplete = stats.incomplete;
    out.candidate_cap_reached = stats.cap_reached;
    out.skipped_overlong += stats.skipped_overlong;
    out.skipped_by_name = stats.skipped_by_name;
    return out;
}

fn candidateKind(absolute_path: []const u8) !std.Io.File.Kind {
    const stat = try std.Io.Dir.cwd().statFile(io_mod.getIo(), absolute_path, .{ .follow_symlinks = false });
    return stat.kind;
}

const OpenedCandidate = struct {
    display_path: []const u8,
    file: std.Io.File,
};

fn openCandidateFile(
    arena: Allocator,
    workspace_root: []const u8,
    provider_root: []const u8,
    candidate: []const u8,
    absolute_match_buf: []u8,
) Allocator.Error!?OpenedCandidate {
    const absolute_match = joinAbsolutePathScratch(absolute_match_buf, provider_root, candidate) catch |err| {
        debug_trace.logf("core", "grep_files scan skipped root={s} path={s} err={s}", .{ provider_root, candidate, @errorName(err) });
        return null;
    };
    const file = (try openCandidateAt(arena, workspace_root, absolute_match)) orelse return null;
    return .{ .display_path = absolute_match, .file = file };
}

fn openCandidateAt(arena: Allocator, workspace_root: []const u8, absolute_match: []const u8) Allocator.Error!?std.Io.File {
    if (comptime builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) {
        const entry_kind = candidateKind(absolute_match) catch |err| {
            logScanSkipped(absolute_match, err);
            return null;
        };
        if (entry_kind != .file and entry_kind != .sym_link) return null;
        return openResolvedCandidate(arena, workspace_root, absolute_match, entry_kind);
    }
    return openNoFollowCandidate(arena, workspace_root, absolute_match);
}

fn openNoFollowCandidate(arena: Allocator, workspace_root: []const u8, absolute_match: []const u8) Allocator.Error!?std.Io.File {
    var flags: std.posix.O = .{
        .ACCMODE = .RDONLY,
        .NONBLOCK = true,
        .NOFOLLOW = true,
    };
    if (@hasField(std.posix.O, "CLOEXEC")) flags.CLOEXEC = true;
    if (@hasField(std.posix.O, "LARGEFILE")) flags.LARGEFILE = true;
    if (@hasField(std.posix.O, "NOCTTY")) flags.NOCTTY = true;

    const fd = io_mod.openat(std.Io.Dir.cwd().handle, absolute_match, flags, 0) catch |err| {
        if (err == error.SymLinkLoop) return openResolvedCandidate(arena, workspace_root, absolute_match, .sym_link);
        logScanSkipped(absolute_match, err);
        return null;
    };
    const file: std.Io.File = .{ .handle = fd, .flags = .{ .nonblocking = true } };
    const stat = file.stat(io_mod.getIo()) catch |err| {
        file.close(io_mod.getIo());
        logScanSkipped(absolute_match, err);
        return null;
    };
    if (stat.kind != .file) {
        file.close(io_mod.getIo());
        return null;
    }
    return file;
}

fn openResolvedCandidate(arena: Allocator, workspace_root: []const u8, absolute_match: []const u8, entry_kind: std.Io.File.Kind) Allocator.Error!?std.Io.File {
    const read_path = resolveDirectoryEntryTarget(arena, workspace_root, absolute_match, entry_kind) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        logScanSkipped(absolute_match, err);
        return null;
    } orelse return null;
    const file = io_mod.openExistingReadOnlyRegularFile(std.Io.Dir.cwd(), read_path, .follow) catch |err| {
        logScanSkipped(absolute_match, err);
        return null;
    };
    return file;
}

fn logScanSkipped(absolute_path: []const u8, err: anyerror) void {
    debug_trace.logf("core", "grep_files scan skipped path={s} err={s}", .{ absolute_path, @errorName(err) });
}

const batch_files: usize = 16;
const parallel_min_files: usize = 64;
const max_scan_workers: usize = 8;

const ScanMode = enum { matches, count };

const FileOutcome = struct {
    matches: []const Match = &.{},
    matching_lines: usize = 0,
};

const ParallelScan = struct {
    workspace_root: []const u8,
    provider_root: []const u8,
    files: []const []const u8,
    pattern: []const u8,
    case_insensitive: bool,
    mode: ScanMode,
    outcomes: []FileOutcome,
    worker_arenas: [max_scan_workers]std.heap.ArenaAllocator,
    next_batch: std.atomic.Value(usize) = .init(0),
    stop: std.atomic.Value(bool) = .init(false),
    mutex: std.Io.Mutex = .init,
    done_matches: usize = 0,
    out_of_memory_from: ?usize = null,

    fn deinit(self: *ParallelScan) void {
        for (&self.worker_arenas) |*worker_arena| worker_arena.deinit();
    }

    fn run(self: *ParallelScan, worker: usize) void {
        const work = self.worker_arenas[worker].allocator();
        var buffers: ScanBuffers = undefined;
        buffers.init();
        defer buffers.deinit(work);
        while (!self.stop.load(.acquire)) {
            const batch = self.next_batch.fetchAdd(1, .monotonic);
            const first = batch * batch_files;
            if (first >= self.files.len) return;
            const last = @min(first + batch_files, self.files.len);
            for (first..last) |index| {
                _ = self.scanOne(work, &buffers, index) catch {
                    self.mutex.lockUncancelable(io_mod.getIo());
                    self.out_of_memory_from = @min(self.out_of_memory_from orelse first, first);
                    self.mutex.unlock(io_mod.getIo());
                    self.stop.store(true, .release);
                    return;
                };
            }
            self.finishBatch(first, last);
        }
    }

    fn scanOne(self: *ParallelScan, work: Allocator, buffers: *ScanBuffers, index: usize) Allocator.Error!void {
        var absolute_match_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const candidate = try openCandidateFile(work, self.workspace_root, self.provider_root, self.files[index], absolute_match_buf[0..]) orelse return;
        defer candidate.file.close(io_mod.getIo());
        switch (self.mode) {
            .matches => {
                var local: std.ArrayList(Match) = .empty;
                _ = scanFileAt(work, candidate.display_path, candidate.file, self.pattern, self.case_insensitive, buffers, &local) catch |err| {
                    if (err == error.OutOfMemory) return error.OutOfMemory;
                    logScanSkipped(candidate.display_path, err);
                    return;
                };
                self.outcomes[index] = .{ .matches = local.items };
            },
            .count => {
                const file_count = countFileAt(work, candidate.display_path, candidate.file, self.pattern, self.case_insensitive, buffers) catch |err| {
                    if (err == error.OutOfMemory) return error.OutOfMemory;
                    logScanSkipped(candidate.display_path, err);
                    return;
                };
                self.outcomes[index] = .{ .matching_lines = file_count.matching_lines };
            },
        }
    }

    fn finishBatch(self: *ParallelScan, first: usize, last: usize) void {
        var batch_matches: usize = 0;
        for (self.outcomes[first..last]) |outcome| batch_matches += outcome.matches.len;
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        self.done_matches += batch_matches;
        if (self.mode == .matches and self.done_matches >= collection_cap) self.stop.store(true, .release);
    }
};

fn workerCount(files: usize) usize {
    if (builtin.single_threaded or files < parallel_min_files) return 1;
    const cpus = std.Thread.getCpuCount() catch 1;
    return @max(1, @min(@min(max_scan_workers, cpus), std.math.divCeil(usize, files, batch_files) catch 1));
}

fn runParallelScan(scan: *ParallelScan) void {
    const helpers = workerCount(scan.files.len) - 1;
    var threads: [max_scan_workers]std.Thread = undefined;
    var started: usize = 0;
    if (!builtin.single_threaded) {
        while (started < helpers) : (started += 1) {
            threads[started] = std.Thread.spawn(.{}, ParallelScan.run, .{ scan, started + 1 }) catch break;
        }
    }
    scan.run(0);
    for (threads[0..started]) |thread| thread.join();
}

fn selectCandidates(work: Allocator, candidates: []const []const u8, include: ?glob_pattern.Pattern) ![]const []const u8 {
    const include_pattern = include orelse return candidates;
    var selected: std.ArrayList([]const u8) = .empty;
    for (candidates) |candidate| {
        if (include_pattern.matchesPath(candidate)) try selected.append(work, candidate);
    }
    return selected.toOwnedSlice(work);
}

fn initParallelScan(
    work: Allocator,
    scratch: Allocator,
    workspace_root: []const u8,
    provider_root: []const u8,
    files: []const []const u8,
    pattern: []const u8,
    case_insensitive: bool,
    mode: ScanMode,
) !ParallelScan {
    const outcomes = try work.alloc(FileOutcome, files.len);
    @memset(outcomes, .{});
    return .{
        .worker_arenas = @splat(std.heap.ArenaAllocator.init(scratch)),
        .workspace_root = workspace_root,
        .provider_root = provider_root,
        .files = files,
        .pattern = pattern,
        .case_insensitive = case_insensitive,
        .mode = mode,
        .outcomes = outcomes,
    };
}

fn scanCandidateList(
    scratch: Allocator,
    arena: Allocator,
    workspace_root: []const u8,
    provider_root: []const u8,
    candidates: []const []const u8,
    pattern: []const u8,
    case_insensitive: bool,
    include: ?glob_pattern.Pattern,
    matches: *std.ArrayList(Match),
) !?TruncatedReason {
    var work_state = std.heap.ArenaAllocator.init(scratch);
    defer work_state.deinit();
    const work = work_state.allocator();
    const files = try selectCandidates(work, candidates, include);
    var scan = try initParallelScan(work, scratch, workspace_root, provider_root, files, pattern, case_insensitive, .matches);
    defer scan.deinit();
    runParallelScan(&scan);
    return mergeMatches(arena, &scan, matches);
}

fn mergeMatches(arena: Allocator, scan: *const ParallelScan, matches: *std.ArrayList(Match)) Allocator.Error!?TruncatedReason {
    for (scan.outcomes, 0..) |outcome, index| {
        if (scan.out_of_memory_from) |from| if (index >= from) return error.OutOfMemory;
        var retained_path: ?[]const u8 = null;
        for (outcome.matches) |match| {
            if (matches.items.len >= collection_cap) return .collection_cap;
            try appendMatch(arena, matches, &retained_path, match.absolute_path, match.line_number, match.line);
            if (matches.items.len >= collection_cap) return .collection_cap;
        }
    }
    return null;
}

fn countCandidateList(
    scratch: Allocator,
    workspace_root: []const u8,
    provider_root: []const u8,
    candidates: []const []const u8,
    pattern: []const u8,
    case_insensitive: bool,
    include: ?glob_pattern.Pattern,
    count_result: *CountResult,
) !void {
    var work_state = std.heap.ArenaAllocator.init(scratch);
    defer work_state.deinit();
    const work = work_state.allocator();
    const files = try selectCandidates(work, candidates, include);
    var scan = try initParallelScan(work, scratch, workspace_root, provider_root, files, pattern, case_insensitive, .count);
    defer scan.deinit();
    runParallelScan(&scan);
    if (scan.out_of_memory_from != null) return error.OutOfMemory;
    for (scan.outcomes) |outcome| {
        if (outcome.matching_lines == 0) continue;
        count_result.matching_files += 1;
        count_result.matching_lines += outcome.matching_lines;
    }
}

const FileCount = struct {
    matching_lines: usize = 0,
};

fn joinAbsolutePathScratch(buffer: []u8, absolute_root: []const u8, entry_path: []const u8) ![]const u8 {
    var fba = std.heap.FixedBufferAllocator.init(buffer);
    return std.Io.Dir.path.join(fba.allocator(), &.{ absolute_root, entry_path }) catch |err| switch (err) {
        error.OutOfMemory => error.NameTooLong,
    };
}

fn resolveDirectoryEntryTarget(arena: Allocator, workspace_root: []const u8, absolute_path: []const u8, entry_kind: std.Io.File.Kind) !?[]const u8 {
    const resolved = try io_mod.realpathAlloc(arena, absolute_path);
    if (entry_kind == .sym_link and !pathing.pathInside(workspace_root, resolved)) {
        debug_trace.logf("core", "grep_files skipped external symlink target path={s} target={s}", .{ absolute_path, resolved });
        return null;
    }
    return resolved;
}

fn countFileAt(
    scratch: Allocator,
    display_path: []const u8,
    file: std.Io.File,
    pattern: []const u8,
    case_insensitive: bool,
    buffers: *ScanBuffers,
) !FileCount {
    var counter: struct {
        matching_lines: usize = 0,

        pub fn line(self: *@This(), number: usize, text: []const u8) Allocator.Error!bool {
            _ = number;
            _ = text;
            self.matching_lines += 1;
            return false;
        }
    } = .{};
    return switch (try scanLines(scratch, display_path, file, pattern, case_insensitive, buffers, &counter)) {
        .done, .stopped => .{ .matching_lines = counter.matching_lines },
        .not_text => .{},
    };
}

fn scanFileAt(
    arena: Allocator,
    display_path: []const u8,
    file: std.Io.File,
    pattern: []const u8,
    case_insensitive: bool,
    buffers: *ScanBuffers,
    matches: *std.ArrayList(Match),
) !?TruncatedReason {
    var collector: struct {
        arena: Allocator,
        matches: *std.ArrayList(Match),
        display_path: []const u8,
        retained_path: ?[]const u8 = null,

        pub fn line(self: *@This(), number: usize, text: []const u8) Allocator.Error!bool {
            try appendMatch(self.arena, self.matches, &self.retained_path, self.display_path, number, text);
            return self.matches.items.len >= collection_cap;
        }
    } = .{ .arena = arena, .matches = matches, .display_path = display_path };
    const first = matches.items.len;
    return switch (try scanLines(arena, display_path, file, pattern, case_insensitive, buffers, &collector)) {
        .done => null,
        .stopped => .collection_cap,
        .not_text => {
            matches.shrinkRetainingCapacity(first);
            return null;
        },
    };
}

const ScanEnd = enum { done, stopped, not_text };

const FillResult = enum { whole_file, more };

fn fillChunk(file_reader: *std.Io.File.Reader) !FillResult {
    const reader = &file_reader.interface;
    while (reader.bufferedLen() < reader.buffer.len) {
        reader.fillMore() catch |err| switch (err) {
            error.EndOfStream => return .whole_file,
            error.ReadFailed => return file_reader.err.?,
        };
    }
    return .more;
}

fn scanLines(
    scratch: Allocator,
    display_path: []const u8,
    file: std.Io.File,
    pattern: []const u8,
    case_insensitive: bool,
    buffers: *ScanBuffers,
    sink: anytype,
) !ScanEnd {
    buffers.long.reset();
    var file_reader = file.reader(io_mod.getIo(), &buffers.read);
    const reader = &file_reader.interface;
    const filled = try fillChunk(&file_reader);
    if (filled == .whole_file and !lineMatchesPattern(reader.buffered(), pattern, case_insensitive)) return .done;
    const long = &buffers.long;

    var number: usize = 1;
    while (true) {
        const line: []const u8, const last = if (reader.peekDelimiterInclusive('\n')) |with_newline|
            .{ with_newline[0 .. with_newline.len - 1], false }
        else |err| switch (err) {
            error.EndOfStream => .{ reader.buffered(), true },
            error.StreamTooLong => {
                const buffered = reader.buffered();
                const piece = buffered[0 .. buffered.len - text_utils.incompleteUtf8Tail(buffered)];
                if (!isLineText(display_path, piece)) return .not_text;
                try long.add(scratch, piece, pattern, case_insensitive);
                reader.toss(piece.len);
                continue;
            },
            error.ReadFailed => return file_reader.err.?,
        };
        if (!isLineText(display_path, line)) return .not_text;
        const matched, const text = if (long.len == 0)
            .{ lineMatchesPattern(line, pattern, case_insensitive), line }
        else blk: {
            try long.add(scratch, line, pattern, case_insensitive);
            break :blk .{ long.matched, long.kept() };
        };
        if (matched and try sink.line(number, text)) return .stopped;
        if (last) return .done;
        long.reset();
        reader.toss(line.len + 1);
        number += 1;
    }
}

const LongLine = struct {
    len: usize = 0,
    matched: bool = false,
    head: []u8 = &.{},
    head_len: usize = 0,
    window: []u8 = &.{},
    carry_len: usize = 0,

    fn deinit(self: *LongLine, scratch: Allocator) void {
        scratch.free(self.head);
        scratch.free(self.window);
    }

    fn reset(self: *LongLine) void {
        self.len = 0;
        self.matched = false;
        self.head_len = 0;
        self.carry_len = 0;
    }

    fn kept(self: *const LongLine) []const u8 {
        return self.head[0..self.head_len];
    }

    fn add(self: *LongLine, scratch: Allocator, piece: []const u8, pattern: []const u8, case_insensitive: bool) Allocator.Error!void {
        if (self.head.len == 0) self.head = try scratch.alloc(u8, chunk_bytes + 1);
        const take = @min(piece.len, self.head.len - self.head_len);
        @memcpy(self.head[self.head_len..][0..take], piece[0..take]);
        self.head_len += take;
        self.len += piece.len;
        if (self.matched) return;
        if (lineMatchesPattern(piece, pattern, case_insensitive)) {
            self.matched = true;
            return;
        }
        if (pattern.len <= 1) return;
        const carry_cap = pattern.len - 1;
        if (self.window.len == 0) self.window = try scratch.alloc(u8, 2 * carry_cap);
        const prefix = piece[0..@min(piece.len, carry_cap)];
        @memcpy(self.window[self.carry_len..][0..prefix.len], prefix);
        if (lineMatchesPattern(self.window[0 .. self.carry_len + prefix.len], pattern, case_insensitive)) {
            self.matched = true;
            return;
        }
        if (piece.len >= carry_cap) {
            @memcpy(self.window[0..carry_cap], piece[piece.len - carry_cap ..]);
            self.carry_len = carry_cap;
        } else {
            const total = self.carry_len + piece.len;
            const keep = @min(total, carry_cap);
            @memmove(self.window[0..keep], self.window[total - keep .. total]);
            self.carry_len = keep;
        }
    }
};

const ScanBuffers = struct {
    read: [chunk_bytes]u8,
    long: LongLine,

    fn init(self: *ScanBuffers) void {
        self.long = .{};
    }

    fn deinit(self: *ScanBuffers, scratch: Allocator) void {
        self.long.deinit(scratch);
    }
};

fn isLineText(display_path: []const u8, line: []const u8) bool {
    if (text_utils.isModelSafeText(line)) return true;
    debug_trace.logf("core", "grep_files skipped non-text file path={s} reason={s}", .{ display_path, modelUnsafeReason(line) });
    return false;
}

fn appendMatch(
    arena: Allocator,
    matches: *std.ArrayList(Match),
    retained_path: *?[]const u8,
    absolute_path: []const u8,
    line_number: usize,
    line: []const u8,
) !void {
    try matches.ensureUnusedCapacity(arena, 1);
    const path = retained_path.* orelse path: {
        const owned_path = try arena.dupe(u8, absolute_path);
        retained_path.* = owned_path;
        break :path owned_path;
    };
    const owned_line = try arena.dupe(u8, line);
    matches.appendAssumeCapacity(.{
        .absolute_path = path,
        .line_number = line_number,
        .line = owned_line,
    });
}

fn modelUnsafeReason(content: []const u8) []const u8 {
    if (std.mem.findScalar(u8, content, 0) != null) return "contains_nul";
    if (!std.unicode.utf8ValidateSlice(content)) return "invalid_utf8";
    return "not_model_safe";
}

fn lineMatchesPattern(line: []const u8, pattern: []const u8, case_insensitive: bool) bool {
    return if (case_insensitive)
        text_utils.containsIgnoreCase(line, pattern)
    else
        std.mem.find(u8, line, pattern) != null;
}

extern "c" fn mkfifo(path: [*:0]const u8, mode: std.c.mode_t) c_int;
