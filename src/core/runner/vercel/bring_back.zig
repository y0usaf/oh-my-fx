const std = @import("std");
const cold_blob = @import("../../shared/cold_blob.zig");
const fmt_rt = @import("../../shared/fmt_rt.zig");
const api = @import("api.zig");
const config_write = @import("../config_write.zig");
const display_width = @import("../../shared/display_width.zig");
const exec = @import("exec.zig");
const io_mod = @import("../../shared/io.zig");
const collections = @import("../../shared/collections.zig");
const journal = @import("journal.zig");
const sandbox = @import("sandbox.zig");
const debug_trace = @import("../../shared/debug_trace.zig");
const stream = @import("stream.zig");
const sync = @import("sync.zig");

const Allocator = std.mem.Allocator;
const flate = std.compress.flate;
const Sha256 = std.crypto.hash.sha2.Sha256;
const BaselineMap = collections.StringArrayMap(sandbox.BringBackFile);

const StampBaseline = struct {
    stamp: []const u8,
    files: BaselineMap,
};

const Baselines = struct {
    items: std.ArrayList(StampBaseline) = .empty,

    const empty: Baselines = .{};

    fn put(self: *Baselines, arena: Allocator, stamp: []const u8, files: BaselineMap) Allocator.Error!void {
        for (self.items.items) |*entry| {
            if (std.mem.eql(u8, entry.stamp, stamp)) {
                entry.files = files;
                return;
            }
        }
        try self.items.append(arena, .{ .stamp = stamp, .files = files });
    }

    fn getPtr(self: *Baselines, stamp: []const u8) ?*BaselineMap {
        for (self.items.items) |*entry| {
            if (std.mem.eql(u8, entry.stamp, stamp)) return &entry.files;
        }
        return null;
    }
};

pub const max_files_per_run: usize = sandbox.max_back_files;
pub const max_bytes_per_run: u64 = sandbox.max_back_bytes;
pub const max_file_bytes: u64 = sandbox.max_back_file_bytes;
const tar_name_bytes: usize = 4096;
const io_buffer_bytes: usize = 64 * 1024;
const decode_bytes: usize = 768;
const temp_prefix = ".fx-bring-back.";
const temp_suffix = ".tmp";
const word_root = "root ";
const word_missing = "missing ";
const word_covered = "covered ";
const word_skipped = "skipped ";
const word_dropped = "dropped ";
const word_linked = "linked ";
const word_deferred = "deferred ";
const word_gone = "gone ";

var script_state: std.atomic.Value(u8) = .init(0);
var script_mutex: std.Io.Mutex = .init;
var script_buf: [8192]u8 = undefined;
var script_len: usize = 0;

pub fn script() []const u8 {
    if (script_state.load(.acquire) == 2) return script_buf[0..script_len];
    return initScriptOnce();
}

noinline fn initScriptOnce() []const u8 {
    script_mutex.lockUncancelable(io_mod.getIo());
    defer script_mutex.unlock(io_mod.getIo());
    if (script_state.load(.acquire) == 2) return script_buf[0..script_len];

    const template = cold_blob.bring_back.get();
    var out = std.Io.Writer.fixed(&script_buf);
    var rest = template;
    while (std.mem.find(u8, rest, "@@MAX_")) |at| {
        out.writeAll(rest[0..at]) catch @panic("bring_back script overflow");
        rest = rest[at..];
        if (std.mem.startsWith(u8, rest, "@@MAX_FILES@@")) {
            fmt_rt.print(&out, "{d}", .{sandbox.max_back_files}) catch @panic("bring_back script overflow");
            rest = rest["@@MAX_FILES@@".len..];
        } else if (std.mem.startsWith(u8, rest, "@@MAX_BYTES@@")) {
            fmt_rt.print(&out, "{d}", .{sandbox.max_back_bytes}) catch @panic("bring_back script overflow");
            rest = rest["@@MAX_BYTES@@".len..];
        } else if (std.mem.startsWith(u8, rest, "@@MAX_FILE_BYTES@@")) {
            fmt_rt.print(&out, "{d}", .{sandbox.max_back_file_bytes}) catch @panic("bring_back script overflow");
            rest = rest["@@MAX_FILE_BYTES@@".len..];
        } else {
            out.writeAll("@@MAX_") catch @panic("bring_back script overflow");
            rest = rest["@@MAX_".len..];
        }
    }
    out.writeAll(rest) catch @panic("bring_back script overflow");
    script_len = out.buffered().len;
    script_state.store(2, .release);
    return script_buf[0..script_len];
}

pub const Counts = struct {
    written: usize = 0,
    kept: usize = 0,
    skipped_kind: usize = 0,
    skipped_path: usize = 0,
    skipped_git: usize = 0,
    skipped_case: usize = 0,
    skipped_folder: usize = 0,
    skipped_big: usize = 0,
    over_cap: usize = 0,
    over_untracked: usize = 0,
    dropped: usize = 0,
};

pub const Report = struct {
    counts: Counts,
    pending: []const []const u8,
};

pub const Result = union(enum) {
    done: Report,
    failed: []const u8,
};

pub const Input = struct {
    run_id: []const u8,
    roots: []const []const u8,
    own_baseline: []const sandbox.BringBackFile,
    lock_wait_ms: u64 = config_write.lock_wait_ms,
    lock_ops: io_mod.LockOps = .{},
};

pub fn run(arena: Allocator, ctx: *sandbox.Context, session_id: []const u8, input: Input) Result {
    const io = io_mod.getIo();
    var lock = io_mod.acquireTimedAdvisoryLockCancellableWithOps(ctx.state_dir, sync.lock_name, input.lock_wait_ms, ctx.cancel, input.lock_ops) catch |err| return .{ .failed = switch (err) {
        error.LockBusy => sync.busy_detail,
        error.Cancelled => "the run was cancelled",
        else => @errorName(err),
    } };
    defer lock.release();

    sandbox.foldJournal(ctx) catch return .{ .failed = "the manifest journal could not be folded" };
    var manifest = sandbox.readManifest(ctx) catch return .{ .failed = "the manifest could not be read" };
    if (manifest.generation == null) return .{ .failed = "the sandbox has no generation" };
    var root = io_mod.openDirAbsoluteNoFollow(ctx.repo_root, .{ .iterate = true }) catch return .{ .failed = "the repository folder could not be opened" };
    defer root.close(io);

    const found = sandbox.readPending(arena, ctx) catch return .{ .failed = "the pending runs could not be read" };
    const ordered = arena.dupe(sandbox.Pending, found) catch return .{ .failed = "out of memory" };
    sortOldestFirst(ordered);
    const own_stamp = sandbox.stampName(arena, input.run_id) catch return .{ .failed = "out of memory" };

    var baselines: Baselines = .empty;
    var args: std.ArrayList([]const u8) = .empty;
    buildArgs(arena, &baselines, &args, own_stamp, input, ordered, manifest.spent_stamps) catch return .{ .failed = "out of memory" };
    const request = encodeRequest(arena, ctx.repo_root, args.items) catch return .{ .failed = "out of memory" };

    var counts: Counts = .{};
    var overflow: std.ArrayList([]const u8) = .empty;
    var notes: Notes = .{ .alloc = arena };
    var apply: Apply = .{
        .arena = arena,
        .root = root,
        .manifest = &manifest,
        .counts = &counts,
        .overflow = &overflow,
        .ctx = ctx,
        .roots = input.roots,
        .baselines = &baselines,
        .notes = &notes,
        .max_files = max_files_per_run,
        .max_bytes = max_bytes_per_run,
    };
    if (fetch(arena, ctx, session_id, request, &apply, &notes)) |detail| return .{ .failed = detail };

    counts.dropped = notes.dropped;
    counts.skipped_kind += notes.linked;
    countSkipped(arena, &manifest, &notes, &counts) catch return .{ .failed = "out of memory" };
    const deferred = deferredBack(arena, &notes, &counts) catch return .{ .failed = "out of memory" };
    const pending = pendingBack(arena, overflow.items, deferred) catch return .{ .failed = "out of memory" };
    counts.over_cap = pending.names.len;
    counts.over_untracked = pending.untracked;
    const spent = spentStamps(arena, own_stamp, notes.covered.items) catch return .{ .failed = "out of memory" };
    if (commitRun(ctx, &apply, &manifest, pending.names, ordered, &notes, spent)) |detail| return .{ .failed = detail };
    return .{ .done = .{ .counts = counts, .pending = pending.names } };
}

fn commitRun(
    ctx: *sandbox.Context,
    apply: *Apply,
    manifest: *sandbox.Manifest,
    pending_names: []const []const u8,
    ordered: []const sandbox.Pending,
    notes: *const Notes,
    spent: []const []const u8,
) ?[]const u8 {
    manifest.pending_back = pending_names;
    manifest.spent_stamps = spent;
    for (notes.gone.items) |path| {
        if (manifest.files.swapRemove(path)) {
            debug_trace.logf("remote run", "event=file_dropped what=manifest reason=absent_in_sandbox", .{});
        }
    }
    apply.finish() catch |err| return switch (err) {
        error.JournalNotRemoved => "the journal could not be removed",
        else => "the manifest could not be written",
    };
    for (ordered) |entry| {
        if (!listed(notes.covered.items, entry.stamp) and !listed(notes.missing.items, entry.stamp)) continue;
        sandbox.removePending(ctx, entry.run_id) catch return "the pending runs could not be removed";
        if (listed(notes.missing.items, entry.stamp)) {
            debug_trace.logf("remote run", "event=pending_dropped run_id={s} reason=stamp_missing_in_sandbox", .{entry.run_id});
        }
    }
    return null;
}

fn spentStamps(arena: Allocator, own_stamp: []const u8, covered: []const []const u8) Allocator.Error![]const []const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    try addSpent(arena, &names, own_stamp);
    for (covered) |name| try addSpent(arena, &names, name);
    return names.items;
}

fn addSpent(arena: Allocator, names: *std.ArrayList([]const u8), name: []const u8) Allocator.Error!void {
    if (names.items.len == sandbox.max_spent_stamps or !sandbox.validStampName(name) or listed(names.items, name)) return;
    try names.append(arena, name);
}

fn buildArgs(
    arena: Allocator,
    baselines: *Baselines,
    args: *std.ArrayList([]const u8),
    own_stamp: []const u8,
    input: Input,
    ordered: []const sandbox.Pending,
    spent: []const []const u8,
) !void {
    try baselines.put(arena, own_stamp, try baselineMapOf(arena, input.own_baseline));
    for (ordered) |entry| {
        if (entry.baseline) |files| try baselines.put(arena, entry.stamp, try baselineMapOf(arena, files));
    }
    try args.append(arena, own_stamp);
    try args.append(arena, try fmt_rt.allocPrint(arena, "{d}", .{ordered.len}));
    try args.append(arena, try fmt_rt.allocPrint(arena, "{d}", .{spent.len}));
    for (spent) |name| try args.append(arena, name);
    for (ordered) |entry| {
        const mark: []const u8 = if (entry.baseline != null) "b" else "n";
        try args.append(arena, try fmt_rt.allocPrint(arena, "{s}{s}", .{ mark, entry.stamp }));
    }
}

fn baselineMapOf(arena: Allocator, files: []const sandbox.BringBackFile) Allocator.Error!BaselineMap {
    var map: BaselineMap = .empty;
    for (files) |file| try map.put(arena, file.rel, file);
    return map;
}

fn sortOldestFirst(items: []sandbox.Pending) void {
    var index: usize = 1;
    while (index < items.len) : (index += 1) {
        var at = index;
        while (at > 0 and items[at - 1].started_ms > items[at].started_ms) : (at -= 1) {
            std.mem.swap(sandbox.Pending, &items[at - 1], &items[at]);
        }
    }
}

const OneChunk = struct {
    bytes: []const u8,
    given: bool = false,

    fn next(context: *anyopaque) anyerror!?[]const u8 {
        const self: *OneChunk = @ptrCast(@alignCast(context));
        if (self.given) return null;
        self.given = true;
        return self.bytes;
    }
};

fn listed(names: []const []const u8, stamp: []const u8) bool {
    for (names) |name| {
        if (std.mem.eql(u8, name, stamp)) return true;
    }
    return false;
}

fn underRoot(roots: []const []const u8, rel: []const u8) bool {
    for (roots) |root| {
        if (std.mem.eql(u8, rel, root)) return true;
        if (rel.len > root.len and std.mem.startsWith(u8, rel, root) and rel[root.len] == '/') return true;
    }
    return false;
}

pub fn notePending(context: *sandbox.Context, run_id: []const u8, started_ms: i64, baseline: []const sandbox.BringBackFile, outcome: exec.Outcome, brought_failed: bool) sandbox.Error!void {
    const write: sandbox.PendingWrite = switch (outcome) {
        .stopped, .stopped_unsent, .unknown, .gone => .{ .run_id = run_id, .started_ms = started_ms, .baseline = null },
        .exited => if (brought_failed) .{ .run_id = run_id, .started_ms = started_ms, .baseline = baseline } else return,
        .not_sent, .refused_by_wrapper, .sandbox_refused => return,
    };
    try sandbox.writePending(context, write);
}

pub fn runIsolated(arena: Allocator, ctx: *sandbox.Context, session_id: []const u8, input: Input, destination: std.Io.Dir) Result {
    var manifest = sandbox.emptyManifest();
    var baselines: Baselines = .empty;
    var args: std.ArrayList([]const u8) = .empty;
    const own_stamp = sandbox.stampName(arena, input.run_id) catch return .{ .failed = "out of memory" };
    buildArgs(arena, &baselines, &args, own_stamp, input, &.{}, &.{}) catch return .{ .failed = "out of memory" };
    const request = encodeRequest(arena, ctx.repo_root, args.items) catch return .{ .failed = "out of memory" };

    var counts: Counts = .{};
    var overflow: std.ArrayList([]const u8) = .empty;
    var notes: Notes = .{ .alloc = arena };
    var apply: Apply = .{
        .arena = arena,
        .root = destination,
        .manifest = &manifest,
        .counts = &counts,
        .overflow = &overflow,
        .ctx = null,
        .roots = input.roots,
        .baselines = &baselines,
        .notes = &notes,
        .max_files = max_files_per_run,
        .max_bytes = max_bytes_per_run,
    };
    if (fetch(arena, ctx, session_id, request, &apply, &notes)) |detail| return .{ .failed = detail };
    counts.dropped = notes.dropped;
    counts.skipped_kind += notes.linked;
    countSkipped(arena, &manifest, &notes, &counts) catch return .{ .failed = "out of memory" };
    const deferred = deferredBack(arena, &notes, &counts) catch return .{ .failed = "out of memory" };
    counts.over_cap += deferred.len;
    return .{ .done = .{ .counts = counts, .pending = &.{} } };
}

fn fetch(arena: Allocator, ctx: *sandbox.Context, session_id: []const u8, request: []const u8, apply: *Apply, notes: *Notes) ?[]const u8 {
    const path = sandbox.commandPath(ctx, session_id) catch |err| return api.pathErrorText(err);
    var body: std.Io.Reader = .fixed(request);
    const opened = stream.open(arena, ctx.cancel, ctx.base, ctx.token, ctx.trace, .{
        .step = "bring_back",
        .method = .POST,
        .path = path,
        .body = .{ .sized = .{ .len = request.len, .source = &body } },
        .limits = stream.bring_back_limits,
    }) catch |err| return @errorName(err);
    defer opened.close();
    if (opened.status != 200) return "the sandbox did not accept the bring-back";

    var source: LineSource = .{ .opened = opened, .scratch = std.heap.ArenaAllocator.init(arena), .notes = notes };
    defer source.scratch.deinit();
    var feed: Feed = undefined;
    const text = source.source();
    feed.init(text);
    applyArchive(&feed.reader, apply) catch |err| return @errorName(err);
    while (text.next() catch return "the stream from the sandbox broke") |_| {}
    const code = source.exit_code orelse return "the sandbox did not report an exit code";
    if (code != 0) return "the bring-back script failed";
    return null;
}

fn applyArchive(reader: *std.Io.Reader, apply: *Apply) !void {
    var window: [flate.max_window_len]u8 = undefined;
    var decompress = flate.Decompress.init(reader, .gzip, &window);
    var name_buffer: [tar_name_bytes]u8 = undefined;
    var link_buffer: [tar_name_bytes]u8 = undefined;
    var iterator = std.tar.Iterator.init(&decompress.reader, .{ .file_name_buffer = &name_buffer, .link_name_buffer = &link_buffer });
    while (try iterator.next()) |file| try apply.entry(file, &iterator);
}

fn encodeRequest(arena: Allocator, cwd: []const u8, args: []const []const u8) ![]u8 {
    var all: std.ArrayList([]const u8) = .empty;
    try all.appendSlice(arena, &.{ "-c", script(), "fx" });
    try all.appendSlice(arena, args);
    return sandbox.encodeJsonOmitNulls(arena, sandbox.CommandBody{
        .command = "bash",
        .args = all.items,
        .cwd = cwd,
    });
}

const PathResult = union(enum) {
    ok: []const u8,
    refused: Refusal,
};

const Refusal = enum { path, git };

fn checkPath(name: []const u8) PathResult {
    var clean = name;
    if (std.mem.startsWith(u8, clean, "./")) clean = clean[2..];
    if (clean.len == 0 or clean.len > sandbox.max_repo_path_bytes or clean[0] == '/') return .{ .refused = .path };
    var parts = std.mem.splitScalar(u8, clean, '/');
    while (parts.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return .{ .refused = .path };
        if (isGitName(part)) return .{ .refused = .git };
    }
    return .{ .ok = clean };
}

fn isHfsIgnored(code_point: u21) bool {
    return switch (code_point) {
        0x200C...0x200F, 0x202A...0x202E, 0x206A...0x206F, 0xFEFF => true,
        else => false,
    };
}

fn isGitName(part: []const u8) bool {
    const word = ".git";
    var matched: usize = 0;
    var index: usize = 0;
    while (index < part.len) {
        const length = std.unicode.utf8ByteSequenceLength(part[index]) catch return false;
        if (index + length > part.len) return false;
        const code_point = display_width.decodeUtf8Sequence(part[index .. index + length]) catch return false;
        index += length;
        if (isHfsIgnored(code_point)) continue;
        const letter: u8 = if (code_point == 0x131) 'i' else if (code_point < 0x80) std.ascii.toLower(@intCast(code_point)) else return false;
        if (matched == word.len or letter != word[matched]) return false;
        matched += 1;
    }
    return matched == word.len;
}

pub const Note = union(enum) {
    root: []const u8,
    missing: []const u8,
    covered: []const u8,
    skipped: []const u8,
    dropped: usize,
    linked: usize,
    deferred: []const u8,
    gone: []const u8,
    other,
};

pub fn parseNote(line: []const u8) Note {
    if (wordOf(line, word_root)) |name| return if (sandbox.validStampName(name)) .{ .root = name } else .other;
    if (wordOf(line, word_missing)) |name| return if (sandbox.validStampName(name)) .{ .missing = name } else .other;
    if (wordOf(line, word_covered)) |name| return if (sandbox.validStampName(name)) .{ .covered = name } else .other;
    if (wordOf(line, word_dropped)) |text| {
        const count = std.fmt.parseInt(usize, text, 10) catch return .other;
        return .{ .dropped = count };
    }
    if (wordOf(line, word_linked)) |text| {
        const count = std.fmt.parseInt(usize, text, 10) catch return .other;
        return .{ .linked = count };
    }
    if (wordOf(line, word_deferred)) |text| return if (text.len > 0) .{ .deferred = text } else .other;
    if (wordOf(line, word_gone)) |text| return if (text.len > 0) .{ .gone = text } else .other;
    if (wordOf(line, word_skipped)) |text| return if (isSkippedText(text)) .{ .skipped = text } else .other;
    return .other;
}

fn wordOf(line: []const u8, word: []const u8) ?[]const u8 {
    return if (std.mem.startsWith(u8, line, word)) line[word.len..] else null;
}

fn isSkippedText(text: []const u8) bool {
    var fields = std.mem.splitScalar(u8, text, ' ');
    const size = fields.next() orelse return false;
    const mtime = fields.next() orelse return false;
    if (fields.next() != null or mtime.len == 0) return false;
    _ = std.fmt.parseInt(u64, size, 10) catch return false;
    return true;
}

const Notes = struct {
    alloc: Allocator,
    root: ?[]const u8 = null,
    dropped: usize = 0,
    linked: usize = 0,
    skipped: std.ArrayList([]const u8) = .empty,
    missing: std.ArrayList([]const u8) = .empty,
    covered: std.ArrayList([]const u8) = .empty,
    deferred: std.ArrayList([]const u8) = .empty,
    gone: std.ArrayList([]const u8) = .empty,

    fn note(self: *Notes, line: []const u8) !void {
        switch (parseNote(line)) {
            .root => |name| self.root = try self.alloc.dupe(u8, name),
            .missing => |name| try self.missing.append(self.alloc, try self.alloc.dupe(u8, name)),
            .gone => |escaped| {
                const path = unescapeName(self.alloc, escaped) catch |err| switch (err) {
                    error.BadEscape => return,
                    else => return err,
                };
                try self.gone.append(self.alloc, path);
            },
            .covered => |name| try self.covered.append(self.alloc, try self.alloc.dupe(u8, name)),
            .skipped => |text| try self.skipped.append(self.alloc, try self.alloc.dupe(u8, text)),
            .dropped => |count| self.dropped = count,
            .linked => |count| self.linked = count,
            .deferred => |text| try self.deferred.append(self.alloc, try self.alloc.dupe(u8, text)),
            .other => {},
        }
    }
};

const BadEscape = error{BadEscape};

fn unescapeName(arena: Allocator, escaped: []const u8) (Allocator.Error || BadEscape)![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var index: usize = 0;
    while (index < escaped.len) : (index += 1) {
        if (escaped[index] == '\r' or escaped[index] == '\n') return error.BadEscape;
        if (escaped[index] != '\\') {
            try out.append(arena, escaped[index]);
            continue;
        }
        index += 1;
        if (index >= escaped.len) return error.BadEscape;
        switch (escaped[index]) {
            '\\' => try out.append(arena, '\\'),
            'n' => try out.append(arena, '\n'),
            'r' => try out.append(arena, '\r'),
            else => return error.BadEscape,
        }
    }
    return out.items;
}

fn deferredBack(arena: Allocator, notes: *const Notes, counts: *Counts) Allocator.Error![]const []const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    for (notes.deferred.items) |escaped| {
        const path = unescapeName(arena, escaped) catch |err| switch (err) {
            error.BadEscape => {
                counts.skipped_path += 1;
                continue;
            },
            error.OutOfMemory => return error.OutOfMemory,
        };
        switch (checkPath(path)) {
            .ok => |clean| try names.append(arena, try arena.dupe(u8, clean)),
            .refused => |reason| switch (reason) {
                .path => counts.skipped_path += 1,
                .git => counts.skipped_git += 1,
            },
        }
    }
    return names.items;
}

pub const PendingBack = struct {
    names: []const []const u8,
    untracked: usize,
};

fn pendingBack(arena: Allocator, overflow: []const []const u8, deferred: []const []const u8) Allocator.Error!PendingBack {
    var seen: std.array_hash_map.String(void) = .empty;
    var names: std.ArrayList([]const u8) = .empty;
    var untracked: usize = 0;
    for ([_][]const []const u8{ overflow, deferred }) |list| {
        for (list) |name| {
            if (seen.contains(name)) continue;
            try seen.put(arena, name, {});
            if (names.items.len == sandbox.max_pending_names) {
                untracked += 1;
                continue;
            }
            try names.append(arena, name);
        }
    }
    return .{ .names = names.items, .untracked = untracked };
}

fn countSkipped(arena: Allocator, manifest: *sandbox.Manifest, notes: *const Notes, counts: *Counts) Allocator.Error!void {
    var list: std.ArrayList([]const u8) = .empty;
    try list.appendSlice(arena, manifest.skipped);
    for (notes.skipped.items) |text| {
        if (listed(list.items, text)) continue;
        try list.append(arena, text);
        counts.skipped_big += 1;
    }
    manifest.skipped = list.items;
}

const Feed = struct {
    reader: std.Io.Reader,
    source: Source,
    io_buffer: [io_buffer_bytes]u8,
    decoded: [decode_bytes]u8,
    pending: []const u8,
    chunk: []const u8,
    carry: [4]u8,
    carry_len: usize,

    const vtable: std.Io.Reader.VTable = .{ .stream = streamFeed };

    fn init(self: *Feed, source: Source) void {
        self.source = source;
        self.pending = &.{};
        self.chunk = &.{};
        self.carry_len = 0;
        self.reader = .{ .vtable = &vtable, .buffer = &self.io_buffer, .seek = 0, .end = 0 };
    }

    fn streamFeed(reader: *std.Io.Reader, writer: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
        const self: *Feed = @fieldParentPtr("reader", reader);
        while (self.pending.len == 0) {
            const more = self.decodeStep() catch return error.ReadFailed;
            if (!more) return error.EndOfStream;
        }
        const take = limit.minInt(self.pending.len);
        writer.writeAll(self.pending[0..take]) catch return error.WriteFailed;
        self.pending = self.pending[take..];
        return take;
    }

    fn decodeStep(self: *Feed) !bool {
        if (self.chunk.len == 0) {
            const next = try self.source.next();
            if (next == null) {
                if (self.carry_len != 0) return error.BadBase64;
                return false;
            }
            self.chunk = next.?;
        }
        const decoder = @import("../../shared/base64_decode.zig").standard;
        var count: usize = 0;
        while (self.chunk.len > 0 and count + 3 <= decode_bytes) {
            const byte = self.chunk[0];
            self.chunk = self.chunk[1..];
            if (byte == '\n' or byte == '\r') continue;
            self.carry[self.carry_len] = byte;
            self.carry_len += 1;
            if (self.carry_len < 4) continue;
            const size = try decoder.calcSizeForSlice(&self.carry);
            try decoder.decode(self.decoded[count..][0..size], &self.carry);
            count += size;
            self.carry_len = 0;
        }
        self.pending = self.decoded[0..count];
        return true;
    }
};

const Source = struct {
    context: *anyopaque,
    next_fn: *const fn (context: *anyopaque) anyerror!?[]const u8,

    fn next(self: Source) anyerror!?[]const u8 {
        return self.next_fn(self.context);
    }
};

const LineSource = struct {
    opened: *stream.Stream,
    scratch: std.heap.ArenaAllocator,
    notes: *Notes,
    exit_code: ?i64 = null,

    fn source(self: *LineSource) Source {
        return .{ .context = self, .next_fn = next };
    }

    fn next(context: *anyopaque) anyerror!?[]const u8 {
        const self: *LineSource = @ptrCast(@alignCast(context));
        while (true) {
            _ = self.scratch.reset(.retain_capacity);
            const text = (try self.opened.nextLine()) orelse return null;
            switch (try exec.parseLine(self.scratch.allocator(), text)) {
                .output => |chunk| {
                    if (std.mem.eql(u8, chunk.stream, "stdout")) return chunk.data;
                    var lines = std.mem.splitScalar(u8, chunk.data, '\n');
                    while (lines.next()) |line| try self.notes.note(line);
                },
                .started => {},
                .exited => |exit| {
                    self.exit_code = exit.code;
                    return null;
                },
            }
        }
    }
};

const Apply = struct {
    arena: Allocator,
    root: std.Io.Dir,
    manifest: *sandbox.Manifest,
    counts: *Counts,
    overflow: *std.ArrayList([]const u8),
    ctx: ?*sandbox.Context,
    roots: []const []const u8,
    baselines: *Baselines,
    notes: *const Notes,
    seen: std.array_hash_map.String(void) = .empty,
    max_files: usize,
    max_bytes: u64,
    manifest_writes: usize = 0,
    written_files: usize = 0,
    written_bytes: u64 = 0,

    const Target = enum { same, kept, case, overflow, write };

    fn entry(self: *Apply, file: std.tar.Iterator.File, iterator: *std.tar.Iterator) !void {
        const key = if (std.mem.startsWith(u8, file.name, "./")) file.name[2..] else file.name;
        if (self.seen.contains(key)) return;
        try self.seen.put(self.arena, try self.arena.dupe(u8, key), {});
        if (file.kind != .file) {
            self.counts.skipped_kind += 1;
            return;
        }
        const rel = switch (checkPath(file.name)) {
            .ok => |clean| try self.arena.dupe(u8, clean),
            .refused => |reason| {
                switch (reason) {
                    .path => self.counts.skipped_path += 1,
                    .git => self.counts.skipped_git += 1,
                }
                return;
            },
        };
        if (file.size > max_file_bytes) {
            self.counts.skipped_big += 1;
            return;
        }
        try self.write(rel, file, iterator);
    }

    fn write(self: *Apply, rel: []const u8, file: std.tar.Iterator.File, iterator: *std.tar.Iterator) !void {
        const io = io_mod.getIo();
        const slash = std.mem.findScalarLast(u8, rel, '/');
        const parent_path = if (slash) |index| rel[0..index] else "";
        const base = if (slash) |index| rel[index + 1 ..] else rel;

        var opened: std.ArrayList(std.Io.Dir) = .empty;
        defer {
            for (opened.items) |dir| dir.close(io);
        }
        const parent = (try self.openParent(parent_path, &opened)) orelse return;
        const temp_name = try self.tempName();
        const mode: std.posix.mode_t = if (file.mode & 0o111 != 0) 0o755 else 0o644;
        var renamed = false;
        defer if (!renamed) parent.deleteFile(io, temp_name) catch |err| debug_trace.logf("remote run", "event=temp_cleanup_failed reason={s}", .{@errorName(err)});
        try writeTemp(parent, temp_name, mode, file, iterator);

        const new_sha = try hashNamed(parent, temp_name);
        switch (try self.decide(parent, base, rel, &new_sha, file.size)) {
            .same => {},
            .kept => self.counts.kept += 1,
            .case => self.counts.skipped_case += 1,
            .overflow => {
                self.counts.over_cap += 1;
                try self.overflow.append(self.arena, rel);
            },
            .write => {
                try parent.rename(temp_name, parent, base, io);
                renamed = true;
                try self.recordWritten(rel, parent, base, file.size, &new_sha);
                self.written_files += 1;
                self.written_bytes += file.size;
                self.counts.written += 1;
            },
        }
    }

    fn openParent(self: *Apply, parent_path: []const u8, opened: *std.ArrayList(std.Io.Dir)) !?std.Io.Dir {
        const io = io_mod.getIo();
        var dir = self.root;
        var parts = std.mem.splitScalar(u8, parent_path, '/');
        while (parts.next()) |part| {
            if (part.len == 0) continue;
            if (dir.statFile(io, part, .{ .follow_symlinks = false })) |stat| {
                if (stat.kind != .directory) {
                    self.counts.skipped_folder += 1;
                    return null;
                }
                if (!try hasExactName(dir, part)) {
                    self.counts.skipped_case += 1;
                    return null;
                }
            } else |err| switch (err) {
                error.FileNotFound => try dir.createDir(io, part, .default_dir),
                else => return err,
            }
            const next = try dir.openDir(io, part, .{ .iterate = true, .follow_symlinks = false });
            try opened.append(self.arena, next);
            dir = next;
        }
        return dir;
    }

    fn decide(self: *Apply, parent: std.Io.Dir, base: []const u8, rel: []const u8, new_sha: []const u8, size: u64) !Target {
        const io = io_mod.getIo();
        const tracked = self.manifest.files.get(rel);
        if (tracked) |found| {
            if (std.mem.eql(u8, found.sha256, new_sha)) return .same;
        }
        const was = if (self.underRootOf(rel)) self.baselineOf(rel) else null;
        const mac = parent.statFile(io, base, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => return self.missingTarget(tracked != null, was, size),
            else => return err,
        };
        if (!try hasExactName(parent, base)) return .case;
        if (mac.kind != .file) return .kept;
        const mac_sha = hashNamed(parent, base) catch |err| switch (err) {
            error.DurablePathUnsafe => return .kept,
            else => return err,
        };
        if (std.mem.eql(u8, &mac_sha, new_sha)) return .same;
        if (tracked) |found| {
            if (!std.mem.eql(u8, &mac_sha, found.sha256)) return .kept;
            return self.fits(size);
        }
        if (was) |start| {
            if (start.size == mac.size and start.mtime_ns == sync.mtimeNs(mac)) return self.fits(size);
        }
        if (self.manifest.brought.get(rel)) |record| {
            if (std.mem.eql(u8, &mac_sha, record.sha256)) return self.fits(size);
        }
        return .kept;
    }

    fn missingTarget(self: *const Apply, tracked: bool, was: ?sandbox.BringBackFile, size: u64) Target {
        if (tracked or was != null) return .kept;
        return self.fits(size);
    }

    fn fits(self: *const Apply, size: u64) Target {
        if (self.written_files >= self.max_files or self.written_bytes + size > self.max_bytes) return .overflow;
        return .write;
    }

    fn underRootOf(self: *const Apply, rel: []const u8) bool {
        return underRoot(self.roots, rel);
    }

    fn baselineOf(self: *const Apply, rel: []const u8) ?sandbox.BringBackFile {
        const name = self.notes.root orelse return null;
        const map = self.baselines.getPtr(name) orelse return null;
        return map.get(rel);
    }

    fn recordWritten(self: *Apply, rel: []const u8, parent: std.Io.Dir, base: []const u8, size: u64, sha: []const u8) !void {
        const stat = try parent.statFile(io_mod.getIo(), base, .{ .follow_symlinks = false });
        const record: journal.Record = .{
            .kind = if (self.manifest.files.contains(rel)) .files else .brought,
            .rel = rel,
            .size = size,
            .mtime_ns = sync.mtimeNs(stat),
            .sha256 = sha,
        };
        try sandbox.applyBackRecord(self.arena, self.manifest, record);
        if (self.ctx) |ctx| try journal.append(self.arena, ctx.state_dir, record);
    }

    fn finish(self: *Apply) !void {
        self.manifest_writes += 1;
        const ctx = self.ctx orelse return;
        try sandbox.commitManifest(ctx, self.manifest);
        journal.remove(ctx.state_dir) catch return error.JournalNotRemoved;
    }

    fn tempName(self: *Apply) ![]const u8 {
        var bytes: [8]u8 = undefined;
        io_mod.getIo().random(&bytes);
        const hex = std.fmt.bytesToHex(bytes, .lower);
        return self.arena.print("{s}{s}{s}", .{ temp_prefix, hex[0..], temp_suffix });
    }
};

fn writeTemp(parent: std.Io.Dir, name: []const u8, mode: std.posix.mode_t, file: std.tar.Iterator.File, iterator: *std.tar.Iterator) !void {
    const io = io_mod.getIo();
    var temp = try parent.createFile(io, name, .{
        .exclusive = true,
        .permissions = std.Io.File.Permissions.fromMode(mode),
    });
    defer temp.close(io);
    var buffer: [io_buffer_bytes]u8 = undefined;
    var writer = temp.writer(io, &buffer);
    try iterator.streamRemaining(file, &writer.interface);
    try writer.interface.flush();
}

fn hasExactName(dir: std.Io.Dir, name: []const u8) !bool {
    const io = io_mod.getIo();
    var entries = dir.iterate();
    while (try entries.next(io)) |entry| {
        if (std.mem.eql(u8, entry.name, name)) return true;
    }
    return false;
}

fn hashNamed(parent: std.Io.Dir, name: []const u8) ![64]u8 {
    const io = io_mod.getIo();
    var file = try io_mod.openExistingReadOnlyRegularFile(parent, name, .no_follow);
    defer file.close(io);
    var buffer: [io_buffer_bytes]u8 = undefined;
    var reader = file.reader(io, &buffer);
    var hasher = Sha256.init(.{});
    var chunk: [io_buffer_bytes]u8 = undefined;
    while (true) {
        const count = try reader.interface.readSliceShort(&chunk);
        hasher.update(chunk[0..count]);
        if (count < chunk.len) break;
    }
    var digest: [Sha256.digest_length]u8 = undefined;
    hasher.final(&digest);
    return std.fmt.bytesToHex(digest, .lower);
}

const testing = std.testing;
