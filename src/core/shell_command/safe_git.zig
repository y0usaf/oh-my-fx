const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const builtin = @import("builtin");
const io_mod = @import("../shared/io.zig");
const process_group = @import("../shared/process_group.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const indexer = @import("../indexer/indexer.zig");
const packed_words = @import("../shared/packed_words.zig");
const repo_path = @import("../shared/repo_path.zig");

const Allocator = std.mem.Allocator;

const minimum_major: u32 = 2;
const minimum_minor: u32 = 25;
const store_minimum_minor: u32 = 29;

const max_probe_output: usize = 4096;

pub const Refusal = enum {
    git_missing,
    git_version_unknown,
    git_too_old,
    repo_config_unavailable,
    unsupported_filter_name,
    repository_mismatch,
    hook_config_unavailable,
    unsupported_hook_name,
    timed_out,
    cancelled,
};

pub const Ready = struct {
    executable: []const u8,
    filter_names: []const []const u8,
    hook_names: []const []const u8 = &.{},
    git_dir: ?[]const u8 = null,
};

pub const Prepared = union(enum) {
    ready: Ready,
    refused: Refusal,
};

pub const Subcommand = enum { status, diff, log, branch, rev_parse };

pub fn prepare(arena: Allocator, cwd: []const u8) Allocator.Error!Prepared {
    return prepareWith(arena, cwd, unbounded_checks) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.TimeoutExpired => unreachable,
    };
}

pub fn prepareWithin(arena: Allocator, cwd: []const u8, limits: Limits) Allocator.Error!Prepared {
    return prepareWith(arena, cwd, boundedChecks(&limits)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.TimeoutExpired => return refuse(stoppedBy(limits), cwd),
    };
}

pub const CheckError = Allocator.Error || error{TimeoutExpired};

pub const CheckRunner = struct {
    context: ?*const anyopaque = null,
    run: *const fn (
        context: ?*const anyopaque,
        arena: Allocator,
        argv: []const []const u8,
        cwd: []const u8,
        output_limit: usize,
    ) CheckError!?[]const u8,
};

const unbounded_checks: CheckRunner = .{ .run = runCheckUnbounded };

fn runCheckUnbounded(_: ?*const anyopaque, arena: Allocator, argv: []const []const u8, cwd: []const u8, output_limit: usize) CheckError!?[]const u8 {
    return runCaptured(arena, argv, cwd, output_limit);
}

fn boundedChecks(limits: *const Limits) CheckRunner {
    return .{ .context = limits, .run = runCheckBounded };
}

fn runCheckBounded(context: ?*const anyopaque, arena: Allocator, argv: []const []const u8, cwd: []const u8, output_limit: usize) CheckError!?[]const u8 {
    const limits: *const Limits = @ptrCast(@alignCast(context.?));
    var env = try environment(arena);
    var probe = limits.*;
    probe.max_stdout = output_limit;
    return switch (try runBounded(arena, argv, cwd, &env, null, null, probe)) {
        .ok => |stdout| stdout,
        .failed => |failure| switch (failure) {
            .timeout, .cancelled => error.TimeoutExpired,
            else => null,
        },
    };
}

pub fn prepareWith(arena: Allocator, cwd: []const u8, checks: CheckRunner) CheckError!Prepared {
    const filters = indexer.repoFilters(arena, cwd) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.RepoConfigUnavailable => return refuse(.repo_config_unavailable, cwd),
    };
    for (filters.names) |name| {
        if (name.len == 0 or std.mem.findScalar(u8, name, '=') != null) return refuse(.unsupported_filter_name, cwd);
    }
    const executable = trustedExecutable() orelse return refuse(.git_missing, cwd);
    switch (try versionCheck(arena, executable, checks)) {
        .supported => {},
        .too_old => return refuse(.git_too_old, cwd),
        .unknown => return refuse(.git_version_unknown, cwd),
    }
    var ready: Ready = .{ .executable = executable, .filter_names = filters.names, .git_dir = filters.git_dir };
    if (!try sameRepository(arena, ready, cwd, filters.git_dir, checks)) return refuse(.repository_mismatch, cwd);
    const listing = try checks.run(checks.context, arena, &.{ executable, "--no-pager", "config", "-z", "--name-only", "--list" }, cwd, max_config_output) orelse return refuse(.hook_config_unavailable, cwd);
    ready.hook_names = switch (try parseHookNames(arena, listing)) {
        .names => |names| names,
        .unsupported => return refuse(.unsupported_hook_name, cwd),
    };
    return .{ .ready = ready };
}

fn refuse(reason: Refusal, cwd: []const u8) Prepared {
    debug_trace.logf("core", "safe git refused reason={s} cwd={s}", .{ @tagName(reason), cwd });
    return .{ .refused = reason };
}

fn stoppedBy(limits: Limits) Refusal {
    if (limits.cancel) |flag| if (flag.load(.acquire)) return .cancelled;
    return .timed_out;
}

pub fn appendCommand(
    arena: Allocator,
    argv: *std.ArrayList([]const u8),
    ready: Ready,
    subcommand: Subcommand,
) Allocator.Error!void {
    try appendPrelude(arena, argv, ready);
    try argv.appendSlice(arena, switch (subcommand) {
        .status => &.{ "status", "--ignore-submodules=all" },
        .diff => &.{ "diff", "--no-ext-diff", "--no-textconv", "--ignore-submodules=all" },
        .log => &.{ "log", "--no-ext-diff", "--no-textconv", "--ignore-submodules=all" },
        .branch => &.{"branch"},
        .rev_parse => &.{"rev-parse"},
    });
}

const prelude_args_src = [_][]const u8{
    "--no-pager",
    "--no-optional-locks",
    "-c",
    "core.fsmonitor=false",
    "-c",
    "core.hooksPath=/dev/null",
    "-c",
    "log.showSignature=false",
};
const prelude_args = packed_words.pack(prelude_args_src);

const filter_programs_src = [_][]const u8{ "clean", "smudge", "process" };
const filter_programs = packed_words.pack(filter_programs_src);

const inherited_env_keys_src = [_][]const u8{
    "HOME",
    "XDG_CONFIG_HOME",
    "GIT_CONFIG_GLOBAL",
    "GIT_CONFIG_SYSTEM",
    "GIT_CONFIG_NOSYSTEM",
};
const inherited_env_keys = packed_words.pack(inherited_env_keys_src);

const trusted_executables_src = switch (builtin.target.os.tag) {
    .windows => [_][]const u8{
        "C:\\Program Files\\Git\\cmd\\git.exe",
        "C:\\Program Files\\Git\\bin\\git.exe",
    },
    else => [_][]const u8{
        "/usr/bin/git",
        "/bin/git",
        "/usr/local/bin/git",
        "/opt/homebrew/bin/git",
        "/opt/local/bin/git",
        "/run/current-system/sw/bin/git",
    },
};
const trusted_executables = packed_words.pack(trusted_executables_src);

fn appendPackedArgs(arena: Allocator, argv: *std.ArrayList([]const u8), args: []const u8) Allocator.Error!void {
    var iter: packed_words.Iter = .{ .bytes = args };
    while (iter.next()) |arg| try argv.append(arena, arg);
}

fn appendPrelude(arena: Allocator, argv: *std.ArrayList([]const u8), ready: Ready) Allocator.Error!void {
    try argv.append(arena, ready.executable);
    try appendPackedArgs(arena, argv, &prelude_args);
    for (ready.filter_names) |name| {
        var prog_iter: packed_words.Iter = .{ .bytes = &filter_programs };
        while (prog_iter.next()) |program| {
            try argv.append(arena, "-c");
            try argv.append(arena, try fmt_rt.allocPrint(arena, "filter.{s}.{s}=", .{ name, program }));
        }
    }
    try appendHooksOff(arena, argv, ready.hook_names);
}

fn appendCapturePrelude(arena: Allocator, argv: *std.ArrayList([]const u8), ready: Ready) Allocator.Error!void {
    try appendPrelude(arena, argv, ready);
    try argv.appendSlice(arena, &.{ "-c", "protocol.allow=never" });
}

fn blockLazyFetch(base: *std.process.Environ.Map) Allocator.Error!void {
    try base.put("GIT_NO_LAZY_FETCH", "1");
}

pub fn environment(alloc: Allocator) Allocator.Error!std.process.Environ.Map {
    var map = std.process.Environ.Map.init(alloc);
    errdefer map.deinit();
    try map.put("PATH", "/usr/bin:/bin");
    try map.put("LC_ALL", "C");
    try map.put("LANG", "C");
    try map.put("GIT_OPTIONAL_LOCKS", "0");
    try map.put("GIT_TERMINAL_PROMPT", "0");
    try map.put("GIT_PAGER", "cat");
    try map.put("PAGER", "cat");
    var key_iter: packed_words.Iter = .{ .bytes = &inherited_env_keys };
    while (key_iter.next()) |key| {
        if (io_mod.getenv(key)) |value| try map.put(key, value);
    }
    return map;
}

fn trustedExecutable() ?[]const u8 {
    var iter: packed_words.Iter = .{ .bytes = &trusted_executables };
    while (iter.next()) |candidate| {
        const stat = std.Io.Dir.cwd().statFile(io_mod.getIo(), candidate, .{ .follow_symlinks = true }) catch continue;
        if (stat.kind == .file) return candidate;
    }
    return null;
}

const VersionCheck = enum { supported, too_old, unknown };

var version_lock: std.Io.Mutex = .init;
var cached_version: ?struct { executable: []const u8, output: [64]u8, len: usize } = null;

fn versionCheck(arena: Allocator, executable: []const u8, checks: CheckRunner) CheckError!VersionCheck {
    return versionCheckAtLeast(arena, executable, minimum_minor, checks);
}

fn versionCheckAtLeast(arena: Allocator, executable: []const u8, min_minor: u32, checks: CheckRunner) CheckError!VersionCheck {
    const io = io_mod.getIo();
    version_lock.lockUncancelable(io);
    defer version_lock.unlock(io);
    if (cached_version) |*cached| {
        if (std.mem.eql(u8, cached.executable, executable)) return classifyVersionAtLeast(cached.output[0..cached.len], min_minor);
    }
    const output = try checks.run(checks.context, arena, &.{ executable, "--version" }, "/", max_probe_output) orelse return .unknown;
    var entry: @TypeOf(cached_version.?) = .{ .executable = executable, .output = undefined, .len = @min(output.len, 64) };
    @memcpy(entry.output[0..entry.len], output[0..entry.len]);
    cached_version = entry;
    return classifyVersionAtLeast(output, min_minor);
}

fn classifyVersionAtLeast(output: []const u8, min_minor: u32) VersionCheck {
    const prefix = "git version ";
    if (!std.mem.startsWith(u8, output, prefix)) return .unknown;
    var parts = std.mem.splitScalar(u8, output[prefix.len..], '.');
    const major = leadingNumber(parts.next() orelse "") orelse return .unknown;
    const minor = leadingNumber(parts.next() orelse "") orelse return .unknown;
    if (major != minimum_major) return if (major > minimum_major) .supported else .too_old;
    return if (minor >= min_minor) .supported else .too_old;
}

fn leadingNumber(text: []const u8) ?u32 {
    var end: usize = 0;
    while (end < text.len and std.ascii.isDigit(text[end])) end += 1;
    if (end == 0) return null;
    return std.fmt.parseUnsigned(u32, text[0..end], 10) catch null;
}

fn sameRepository(arena: Allocator, ready: Ready, cwd: []const u8, expected: ?[]const u8, checks: CheckRunner) CheckError!bool {
    var argv: std.ArrayList([]const u8) = .empty;
    try appendCommand(arena, &argv, ready, .rev_parse);
    try argv.append(arena, "--absolute-git-dir");
    const output = try checks.run(checks.context, arena, argv.items, cwd, max_probe_output);
    const expected_dir = expected orelse return output == null;
    const reported = std.mem.trimEnd(u8, output orelse return false, "\r\n");
    const expected_real = io_mod.realpathAlloc(arena, expected_dir) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    const reported_real = io_mod.realpathAlloc(arena, reported) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    return std.mem.eql(u8, expected_real, reported_real);
}

fn runCaptured(arena: Allocator, argv: []const []const u8, cwd: []const u8, output_limit: usize) Allocator.Error!?[]const u8 {
    var env = try environment(arena);
    const result = process_group.runChild(arena, io_mod.getIo(), .{
        .argv = argv,
        .cwd = .{ .path = cwd },
        .environ_map = &env,
        .stdout_limit = .limited(output_limit),
        .stderr_limit = .limited(output_limit),
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    return switch (result.term) {
        .exited => |code| if (code == 0) result.stdout else null,
        else => null,
    };
}

pub const Limits = struct {
    timeout_ms: i64 = 2000,
    deadline: ?std.Io.Clock.Timestamp = null,
    max_stdout: usize = 64 * 1024 * 1024,
    cancel: ?*const std.atomic.Value(bool) = null,
};

const cancel_poll_ms: i64 = 20;

fn cancelRequested(cancel: ?*const std.atomic.Value(bool)) bool {
    const flag = cancel orelse return false;
    return flag.load(.acquire);
}

fn keepCancel(io: std.Io, err: anyerror) void {
    if (err == error.Canceled) io.recancel();
}

const max_capture_stderr: usize = 1024 * 1024;

pub const Failure = enum {
    spawn_failed,
    input_failed,
    read_failed,
    timeout,
    cancelled,
    output_too_large,
    exited_nonzero,
    terminated,
    path_rejected,
    hooks_refused,
};

pub const Outcome = union(enum) {
    ok: []const u8,
    failed: Failure,
};

pub const StoreReady = struct {
    executable: []const u8,
    hook_names: []const []const u8 = &.{},
    scope: ?StoreScope = null,

    fn scopedTo(self: StoreReady, store: Store) bool {
        const scope = self.scope orelse return false;
        return std.mem.eql(u8, scope.git_dir, store.git_dir) and
            std.mem.eql(u8, scope.index_file, store.index_file) and
            std.mem.eql(u8, scope.work_tree, store.work_tree);
    }
};

const StoreScope = struct {
    git_dir: []const u8,
    index_file: []const u8,
    work_tree: []const u8,
};

const max_config_output: usize = 1 << 20;

const HookNames = union(enum) { names: []const []const u8, unsupported };

fn parseHookNames(arena: Allocator, listing: []const u8) Allocator.Error!HookNames {
    var names: std.ArrayList([]const u8) = .empty;
    var keys = std.mem.splitScalar(u8, listing, 0);
    while (keys.next()) |key| {
        if (!std.mem.startsWith(u8, key, "hook.") or !std.mem.endsWith(u8, key, ".command")) continue;
        const name = if (key.len < "hook.".len + ".command".len) "" else key["hook.".len .. key.len - ".command".len];
        if (std.mem.findScalar(u8, name, '=') != null) return .unsupported;
        for (names.items) |seen| {
            if (std.mem.eql(u8, seen, name)) break;
        } else try names.append(arena, name);
    }
    return .{ .names = names.items };
}

fn appendHooksOff(arena: Allocator, argv: *std.ArrayList([]const u8), names: []const []const u8) Allocator.Error!void {
    for (names) |name| {
        try argv.append(arena, "-c");
        try argv.append(arena, try fmt_rt.allocPrint(arena, "hook.{s}.enabled=false", .{name}));
    }
}

const StoreHooks = union(enum) { names: []const []const u8, failed: Failure };

fn storeHookNames(arena: Allocator, ready: StoreReady, store: Store, base: *std.process.Environ.Map, limits: Limits) Allocator.Error!StoreHooks {
    const argv = [_][]const u8{ ready.executable, "--no-pager", "-c", "core.fsmonitor=false", "config", "-z", "--name-only", "--list" };
    const listing = switch (try runBounded(arena, &argv, store.work_tree, base, null, null, limits)) {
        .ok => |stdout| stdout,
        .failed => |failure| return .{ .failed = switch (failure) {
            .timeout, .cancelled => failure,
            else => .hooks_refused,
        } },
    };
    const found = switch (try parseHookNames(arena, listing)) {
        .names => |names| names,
        .unsupported => return .{ .failed = .hooks_refused },
    };
    var names: std.ArrayList([]const u8) = .empty;
    try names.appendSlice(arena, ready.hook_names);
    for (found) |name| {
        for (names.items) |seen| {
            if (std.mem.eql(u8, seen, name)) break;
        } else try names.append(arena, name);
    }
    return .{ .names = names.items };
}

pub const PreparedStore = union(enum) {
    ready: StoreReady,
    refused: Refusal,
};

pub const ObjectFormat = enum { sha1, sha256 };

pub const Conversions = struct {
    file_mode: ?bool = null,
    symlinks: ?bool = null,
    autocrlf: ?enum { true, false, input } = null,
    eol: ?enum { lf, crlf, native } = null,
};

pub const Store = struct {
    git_dir: []const u8,
    index_file: []const u8,
    work_tree: []const u8,
    scratch_dir: []const u8,
    conversions: Conversions = .{},
};

pub const EntryMode = enum {
    file,
    executable,
    symlink,
    gitlink,

    fn text(mode: EntryMode) []const u8 {
        return switch (mode) {
            .file => "100644",
            .executable => "100755",
            .symlink => "120000",
            .gitlink => "160000",
        };
    }

    fn parse(octal: []const u8) ?EntryMode {
        for ([_]EntryMode{ .file, .executable, .symlink, .gitlink }) |mode| {
            if (std.mem.eql(u8, octal, mode.text())) return mode;
        }
        return null;
    }
};

pub const IndexEntry = struct {
    mode: EntryMode,
    oid: []const u8,
    path: []const u8,
};

pub const StagedEntry = struct {
    path: []const u8,
    mode: EntryMode,
    oid: []const u8,
    assume_unchanged: bool,
    skip_worktree: bool,
};

pub fn parseStageListing(arena: Allocator, listing: []const u8) error{ OutOfMemory, Malformed }![]const StagedEntry {
    var entries: std.ArrayList(StagedEntry) = .empty;
    var records = std.mem.splitScalar(u8, listing, 0);
    while (records.next()) |record| {
        if (record.len == 0) continue;
        const tab = std.mem.findScalar(u8, record, '\t') orelse return error.Malformed;
        var fields = std.mem.splitScalar(u8, record[0..tab], ' ');
        const tag = fields.next() orelse return error.Malformed;
        const mode_text = fields.next() orelse return error.Malformed;
        const oid = fields.next() orelse return error.Malformed;
        _ = fields.next() orelse return error.Malformed;
        if (tag.len != 1 or fields.next() != null) return error.Malformed;
        const path = record[tab + 1 ..];
        if (path.len == 0) return error.Malformed;
        if (entries.items.len > 0 and std.mem.eql(u8, entries.items[entries.items.len - 1].path, path)) continue;
        try entries.append(arena, .{
            .path = path,
            .mode = EntryMode.parse(mode_text) orelse return error.Malformed,
            .oid = oid,
            .assume_unchanged = std.ascii.isLower(tag[0]),
            .skip_worktree = std.ascii.toUpper(tag[0]) == 'S',
        });
    }
    return entries.items;
}

pub const StoreCommand = union(enum) {
    read_tree: ?[]const u8,
    add_remove: []const []const u8,
    force_remove: []const []const u8,
    clear_flag: struct { flag: enum { assume_unchanged, skip_worktree }, paths: []const []const u8 },
    index_info: []const IndexEntry,
    write_tree,
    commit_tree: struct { tree: []const u8, parent: ?[]const u8, message: []const u8, unix_seconds: i64 },
    update_ref: struct { ref: []const u8, new: []const u8, old: ?[]const u8 },
    list_index,
    resolve_ref: []const u8,
    list_objects: struct { tree: []const u8, except: []const []const u8 },
    pack_objects: []const []const u8,
    list_refs,
    delete_ref: struct { ref: []const u8, old: []const u8 },
    gc,
    gc_locked: struct { locked_unix: i64 },
    repack,
};

pub const Listing = enum {
    tracked,
    untracked,
};

pub const StoreError = Allocator.Error || error{InvalidArgument};

const capture_ref_prefix = "refs/fx/sessions/";
const capture_identity_name = "fx capture";
const capture_identity_email = "capture@fx.invalid";
const has_process_groups = switch (builtin.target.os.tag) {
    .windows, .wasi, .freestanding => false,
    else => true,
};
const capture_path = "/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin:/opt/local/bin:/run/current-system/sw/bin";

var input_counter: std.atomic.Value(u32) = .init(0);

pub fn prepareStore(arena: Allocator, limits: Limits) Allocator.Error!PreparedStore {
    var base = try environment(arena);
    return prepareStoreWith(arena, limits, &base);
}

fn prepareStoreWith(arena: Allocator, limits: Limits, base: *std.process.Environ.Map) Allocator.Error!PreparedStore {
    try blockLazyFetch(base);
    const executable = trustedExecutable() orelse return .{ .refused = refuse(.git_missing, "store").refused };
    const version = versionCheckAtLeast(arena, executable, store_minimum_minor, boundedChecks(&limits)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.TimeoutExpired => return .{ .refused = refuse(stoppedBy(limits), "store").refused },
    };
    switch (version) {
        .supported => {},
        .too_old => return .{ .refused = refuse(.git_too_old, "store").refused },
        .unknown => return .{ .refused = refuse(.git_version_unknown, "store").refused },
    }
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(arena, &.{ executable, "--no-pager", "-c", "core.fsmonitor=false", "config", "-z", "--name-only", "--list" });
    const hook_names: []const []const u8 = switch (try runBounded(arena, argv.items, "/", base, null, null, limits)) {
        .ok => |stdout| switch (try parseHookNames(arena, stdout)) {
            .names => |names| names,
            .unsupported => return .{ .refused = refuse(.unsupported_hook_name, "store").refused },
        },
        .failed => |failure| switch (failure) {
            .timeout => return .{ .refused = refuse(.timed_out, "store").refused },
            .cancelled => return .{ .refused = refuse(.cancelled, "store").refused },
            else => return .{ .refused = refuse(.hook_config_unavailable, "store").refused },
        },
    };
    return .{ .ready = .{ .executable = executable, .hook_names = hook_names } };
}

pub fn initStore(arena: Allocator, ready: StoreReady, git_dir: []const u8, format: ObjectFormat, limits: Limits) StoreError!Outcome {
    var base = try environment(arena);
    return initStoreWith(arena, ready, git_dir, format, limits, &base);
}

fn initStoreWith(
    arena: Allocator,
    ready: StoreReady,
    git_dir: []const u8,
    format: ObjectFormat,
    limits: Limits,
    base: *std.process.Environ.Map,
) StoreError!Outcome {
    try blockLazyFetch(base);
    if (!std.Io.Dir.path.isAbsolute(git_dir)) return error.InvalidArgument;
    var argv: std.ArrayList([]const u8) = .empty;
    try appendStorePrelude(arena, &argv, ready, .{});
    try argv.appendSlice(arena, &.{ "init", "-q", "--bare", "--template=", switch (format) {
        .sha1 => "--object-format=sha1",
        .sha256 => "--object-format=sha256",
    }, git_dir });
    return runBounded(arena, argv.items, "/", base, null, null, limits);
}

pub fn runStore(arena: Allocator, ready: StoreReady, store: Store, command: StoreCommand, limits: Limits) StoreError!Outcome {
    var base = try environment(arena);
    return runStoreWith(arena, ready, store, command, limits, &base, capture_path);
}

pub const ScopedStore = union(enum) { ready: StoreReady, failed: Failure };

pub fn scopeStore(arena: Allocator, ready: StoreReady, store: Store, limits: Limits) StoreError!ScopedStore {
    var base = try environment(arena);
    return scopeStoreWith(arena, ready, store, limits, &base, capture_path);
}

fn scopeStoreWith(arena: Allocator, ready: StoreReady, store: Store, limits: Limits, base: *std.process.Environ.Map, route_path: []const u8) StoreError!ScopedStore {
    try putStoreEnvironment(base, store, route_path);
    var scoped = ready;
    scoped.hook_names = switch (try storeHookNames(arena, ready, store, base, limits)) {
        .names => |names| names,
        .failed => |failure| return .{ .failed = failure },
    };
    scoped.scope = .{ .git_dir = store.git_dir, .index_file = store.index_file, .work_tree = store.work_tree };
    return .{ .ready = scoped };
}

fn putStoreEnvironment(base: *std.process.Environ.Map, store: Store, route_path: []const u8) StoreError!void {
    try blockLazyFetch(base);
    for ([_][]const u8{ store.git_dir, store.index_file, store.work_tree, store.scratch_dir }) |dir| {
        if (!std.Io.Dir.path.isAbsolute(dir)) return error.InvalidArgument;
    }
    if (comptime builtin.target.os.tag != .windows) try base.put("PATH", route_path);
    try base.put("GIT_DIR", store.git_dir);
    try base.put("GIT_INDEX_FILE", store.index_file);
    try base.put("GIT_WORK_TREE", store.work_tree);
    try base.put("GIT_AUTHOR_NAME", capture_identity_name);
    try base.put("GIT_AUTHOR_EMAIL", capture_identity_email);
    try base.put("GIT_COMMITTER_NAME", capture_identity_name);
    try base.put("GIT_COMMITTER_EMAIL", capture_identity_email);
}

fn runStoreWith(
    arena: Allocator,
    ready: StoreReady,
    store: Store,
    command: StoreCommand,
    limits: Limits,
    base: *std.process.Environ.Map,
    route_path: []const u8,
) StoreError!Outcome {
    try putStoreEnvironment(base, store, route_path);
    var argv: std.ArrayList([]const u8) = .empty;
    var input: std.ArrayList(u8) = .empty;
    var has_input = false;
    var reads_paths = false;
    switch (command) {
        .read_tree => |tree| {
            try argv.append(arena, "read-tree");
            if (tree) |oid| {
                try validateOid(oid);
                try argv.append(arena, oid);
            } else try argv.append(arena, "--empty");
        },
        .add_remove, .force_remove, .clear_flag => {
            const paths = switch (command) {
                .add_remove, .force_remove => |value| value,
                .clear_flag => |value| value.paths,
                else => unreachable,
            };
            try argv.appendSlice(arena, switch (command) {
                .add_remove => &.{ "update-index", "--add", "--remove", "-z", "--stdin" },
                .force_remove => &.{ "update-index", "--force-remove", "-z", "--stdin" },
                .clear_flag => |value| switch (value.flag) {
                    .assume_unchanged => &.{ "update-index", "--no-assume-unchanged", "-z", "--stdin" },
                    .skip_worktree => &.{ "update-index", "--no-skip-worktree", "-z", "--stdin" },
                },
                else => unreachable,
            });
            for (paths) |path| {
                if (!repo_path.isValid(path)) return error.InvalidArgument;
                try input.appendSlice(arena, path);
                try input.append(arena, 0);
            }
            has_input = true;
            reads_paths = true;
        },
        .index_info => |entries| {
            try argv.appendSlice(arena, &.{ "update-index", "-z", "--index-info" });
            for (entries) |entry| {
                try validateOid(entry.oid);
                if (!repo_path.isValid(entry.path)) return error.InvalidArgument;
                try input.print(arena, "{s} {s}\t{s}\x00", .{ entry.mode.text(), entry.oid, entry.path });
            }
            has_input = true;
            reads_paths = true;
        },
        .write_tree => try argv.append(arena, "write-tree"),
        .commit_tree => |commit| {
            try validateOid(commit.tree);
            if (commit.message.len == 0 or std.mem.findScalar(u8, commit.message, 0) != null) return error.InvalidArgument;
            try argv.appendSlice(arena, &.{ "commit-tree", commit.tree });
            if (commit.parent) |parent| {
                try validateOid(parent);
                try argv.appendSlice(arena, &.{ "-p", parent });
            }
            const date = try fmt_rt.allocPrint(arena, "@{d} +0000", .{commit.unix_seconds});
            try base.put("GIT_AUTHOR_DATE", date);
            try base.put("GIT_COMMITTER_DATE", date);
            try input.appendSlice(arena, commit.message);
            has_input = true;
        },
        .update_ref => |update| {
            try validateRef(update.ref);
            try validateOid(update.new);
            const old = update.old orelse zeroOid(update.new.len);
            try validateOid(old);
            if (old.len != update.new.len) return error.InvalidArgument;
            try argv.appendSlice(arena, &.{ "update-ref", "--no-deref", update.ref, update.new, old });
        },
        .list_index => try argv.appendSlice(arena, &.{ "ls-files", "-z", "--stage", "-v" }),
        .resolve_ref => |ref| {
            try validateRef(ref);
            try argv.appendSlice(arena, &.{ "for-each-ref", "--format=%(objectname)", ref });
        },
        .list_objects => |list| {
            try validateOid(list.tree);
            try argv.appendSlice(arena, &.{ "rev-list", "--objects", "--no-object-names", "--stdin" });
            try input.print(arena, "{s}\n", .{list.tree});
            for (list.except) |commit| {
                try validateOid(commit);
                try input.print(arena, "^{s}^{{tree}}\n", .{commit});
            }
            has_input = true;
        },
        .pack_objects => |objects| {
            if (objects.len == 0) return error.InvalidArgument;
            try argv.appendSlice(arena, &.{ "pack-objects", "-q", "--window=0", try std.Io.Dir.path.join(arena, &.{ store.git_dir, "objects", "pack", "pack" }) });
            for (objects) |oid| {
                try validateOid(oid);
                try input.print(arena, "{s}\n", .{oid});
            }
            has_input = true;
        },
        .list_refs => try argv.appendSlice(arena, &.{ "for-each-ref", "--format=%(refname) %(objectname) %(committerdate:unix)", capture_ref_prefix }),
        .delete_ref => |delete| {
            try validateRef(delete.ref);
            try validateOid(delete.old);
            try argv.appendSlice(arena, &.{ "update-ref", "--no-deref", "-d", delete.ref, delete.old });
        },
        .gc, .gc_locked => try argv.appendSlice(arena, &.{ "repack", "-a", "-d", "-q", "-n", "--no-write-bitmap-index" }),
        .repack => try argv.appendSlice(arena, &.{ "repack", "-a", "-d", "-k", "-q", "-n", "--no-write-bitmap-index" }),
    }
    var store_ready = ready;
    if (!ready.scopedTo(store)) store_ready.hook_names = switch (try storeHookNames(arena, ready, store, base, limits)) {
        .names => |names| names,
        .failed => |failure| return .{ .failed = failure },
    };
    var full_argv: std.ArrayList([]const u8) = .empty;
    try appendStorePrelude(arena, &full_argv, store_ready, store.conversions);
    try full_argv.appendSlice(arena, argv.items);
    const outcome = try runBoundedWithStderr(arena, full_argv.items, store.work_tree, base, if (has_input) input.items else null, store.scratch_dir, limits);
    if (reads_paths and outcome.result == .ok and std.mem.find(u8, outcome.stderr, "Ignoring path") != null) {
        debug_trace.logf("core", "capture git rejected a path command={s} stderr={s}", .{
            @tagName(command),
            outcome.stderr[0..@min(outcome.stderr.len, 512)],
        });
        return .{ .failed = .path_rejected };
    }
    const prune_expire: ?[]const u8 = switch (command) {
        .gc => "--expire=now",
        .gc_locked => |gc| try fmt_rt.allocPrint(arena, "--expire=@{d}", .{gc.locked_unix - 1}),
        else => null,
    };
    if (prune_expire != null and outcome.result == .ok) {
        argv.clearRetainingCapacity();
        try appendStorePrelude(arena, &argv, ready, store.conversions);
        try argv.appendSlice(arena, &.{ "prune", prune_expire.? });
        return (try runBoundedWithStderr(arena, argv.items, store.work_tree, base, null, store.scratch_dir, limits)).result;
    }
    return outcome.result;
}

pub fn listRepository(arena: Allocator, ready: Ready, cwd: []const u8, listing: Listing, skip_folder: ?[]const u8, limits: Limits) Allocator.Error!Outcome {
    var base = try environment(arena);
    return listRepositoryWith(arena, ready, cwd, listing, skip_folder, limits, &base);
}

fn listRepositoryWith(
    arena: Allocator,
    ready: Ready,
    cwd: []const u8,
    listing: Listing,
    skip_folder: ?[]const u8,
    limits: Limits,
    base: *std.process.Environ.Map,
) Allocator.Error!Outcome {
    try blockLazyFetch(base);
    var argv: std.ArrayList([]const u8) = .empty;
    try appendCapturePrelude(arena, &argv, ready);
    try argv.appendSlice(arena, switch (listing) {
        .tracked => &.{ "ls-files", "-z", "--full-name", "--stage", "-v", "--", ":/" },
        .untracked => &.{ "ls-files", "-z", "--full-name", "--others", "--exclude-standard", "--", ":/" },
    });
    if (skip_folder) |folder| try argv.append(arena, try fmt_rt.allocPrint(arena, ":(top,literal,exclude){s}", .{folder}));
    return runBounded(arena, argv.items, cwd, base, null, null, limits);
}

pub const RepositoryFacts = struct {
    work_tree: []const u8,
    git_dir: []const u8,
    common_dir: []const u8,
    head: ?[]const u8,
    object_format: ObjectFormat,
    sparse_index: bool,
    split_index: bool,
    conversions: Conversions,
    ignore_case: bool = false,
    precompose_unicode: bool = false,
};

pub const FactsFailure = enum {
    spawn_failed,
    timeout,
    cancelled,
    paths_unreadable,
    unexpected_output,
    head_unreadable,
    config_unreadable,
};

pub const FactsResult = union(enum) {
    ok: RepositoryFacts,
    failed: FactsFailure,
};

pub fn repositoryFacts(arena: Allocator, ready: Ready, cwd: []const u8, limits: Limits) Allocator.Error!FactsResult {
    var base = try environment(arena);
    return repositoryFactsWith(arena, ready, cwd, limits, &base);
}

const max_tree_query_bytes: usize = 64 * 1024;

pub fn pathsInTree(arena: Allocator, ready: Ready, cwd: []const u8, head: []const u8, paths: []const []const u8, limits: Limits) Allocator.Error!?[]const []const u8 {
    if (paths.len == 0) return &.{};
    var base = try environment(arena);
    try blockLazyFetch(&base);
    var found: std.ArrayList([]const u8) = .empty;
    var start: usize = 0;
    while (start < paths.len) {
        var argv: std.ArrayList([]const u8) = .empty;
        try appendCapturePrelude(arena, &argv, ready);
        try argv.appendSlice(arena, &.{ "--literal-pathspecs", "ls-tree", "-r", "-z", "--name-only", "--full-tree", head, "--" });
        var bytes: usize = 0;
        while (start < paths.len) {
            const path = paths[start];
            const next = bytes + path.len + 1;
            if (bytes > 0 and next > max_tree_query_bytes) break;
            try argv.append(arena, path);
            bytes = next;
            start += 1;
        }
        const listing = switch (try runBounded(arena, argv.items, cwd, &base, null, null, limits)) {
            .ok => |stdout| stdout,
            .failed => return null,
        };
        var names = std.mem.splitScalar(u8, listing, 0);
        while (names.next()) |name| if (name.len > 0) try found.append(arena, name);
    }
    return found.items;
}

fn factsFailure(failure: Failure, otherwise: FactsFailure) FactsResult {
    return .{ .failed = switch (failure) {
        .spawn_failed => .spawn_failed,
        .timeout => .timeout,
        .cancelled => .cancelled,
        .input_failed, .read_failed, .output_too_large, .exited_nonzero, .terminated, .path_rejected, .hooks_refused => otherwise,
    } };
}

fn repositoryFactsWith(arena: Allocator, ready: Ready, cwd: []const u8, limits: Limits, base: *std.process.Environ.Map) Allocator.Error!FactsResult {
    try blockLazyFetch(base);
    const unexpected: FactsResult = .{ .failed = .unexpected_output };
    var paths_argv: std.ArrayList([]const u8) = .empty;
    try appendCapturePrelude(arena, &paths_argv, ready);
    try paths_argv.append(arena, "rev-parse");
    try paths_argv.appendSlice(arena, &.{ "--show-object-format", "--show-toplevel", "--absolute-git-dir", "--git-common-dir" });
    const paths_output = switch (try runBounded(arena, paths_argv.items, cwd, base, null, null, limits)) {
        .ok => |stdout| stdout,
        .failed => |failure| return factsFailure(failure, .paths_unreadable),
    };
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, paths_output, "\n"), '\n');
    const format_output = lines.next() orelse return unexpected;
    const work_tree = lines.next() orelse return unexpected;
    const git_dir = lines.next() orelse return unexpected;
    const common_raw = lines.next() orelse return unexpected;
    if (lines.next() != null or !std.Io.Dir.path.isAbsolute(work_tree) or !std.Io.Dir.path.isAbsolute(git_dir)) return unexpected;
    const common_dir = if (std.Io.Dir.path.isAbsolute(common_raw)) common_raw else try std.Io.Dir.path.resolve(arena, &.{ cwd, common_raw });
    const object_format: ObjectFormat = if (std.mem.eql(u8, format_output, "sha1"))
        .sha1
    else if (std.mem.eql(u8, format_output, "sha256"))
        .sha256
    else
        return unexpected;

    var head_argv: std.ArrayList([]const u8) = .empty;
    try appendCapturePrelude(arena, &head_argv, ready);
    try head_argv.append(arena, "rev-parse");
    try head_argv.appendSlice(arena, &.{ "--verify", "-q", "HEAD^{commit}" });
    const head: ?[]const u8 = switch (try runBounded(arena, head_argv.items, cwd, base, null, null, limits)) {
        .ok => |stdout| std.mem.trimEnd(u8, stdout, "\n"),
        .failed => |failure| if (failure != .exited_nonzero)
            return factsFailure(failure, .head_unreadable)
        else switch (try headIsUnborn(arena, ready, cwd, limits, base)) {
            .unborn => null,
            .born_or_broken => return .{ .failed = .head_unreadable },
            .failed => |check_failure| return factsFailure(check_failure, .head_unreadable),
        },
    };
    if (head) |oid| validateOid(oid) catch return unexpected;

    var config_argv: std.ArrayList([]const u8) = .empty;
    try appendCapturePrelude(arena, &config_argv, ready);
    try config_argv.appendSlice(arena, &.{ "config", "-z", "--list" });
    const config = switch (try runBounded(arena, config_argv.items, cwd, base, null, null, limits)) {
        .ok => |stdout| stdout,
        .failed => |failure| return factsFailure(failure, .config_unreadable),
    };
    var facts: RepositoryFacts = .{
        .work_tree = work_tree,
        .git_dir = git_dir,
        .common_dir = common_dir,
        .head = head,
        .object_format = object_format,
        .sparse_index = false,
        .split_index = false,
        .conversions = .{},
    };
    var entries = std.mem.splitScalar(u8, config, 0);
    while (entries.next()) |entry| {
        const newline = std.mem.findScalar(u8, entry, '\n');
        const key = if (newline) |at| entry[0..at] else entry;
        const value: ?[]const u8 = if (newline) |at| entry[at + 1 ..] else null;
        if (std.mem.eql(u8, key, "index.sparse")) {
            facts.sparse_index = indexer.parseConfigBool(value) orelse facts.sparse_index;
        } else if (std.mem.eql(u8, key, "core.splitindex")) {
            facts.split_index = indexer.parseConfigBool(value) orelse facts.split_index;
        } else if (std.mem.eql(u8, key, "core.ignorecase")) {
            facts.ignore_case = indexer.parseConfigBool(value) orelse facts.ignore_case;
        } else if (std.mem.eql(u8, key, "core.precomposeunicode")) {
            facts.precompose_unicode = indexer.parseConfigBool(value) orelse facts.precompose_unicode;
        } else if (std.mem.eql(u8, key, "core.filemode")) {
            facts.conversions.file_mode = indexer.parseConfigBool(value) orelse facts.conversions.file_mode;
        } else if (std.mem.eql(u8, key, "core.symlinks")) {
            facts.conversions.symlinks = indexer.parseConfigBool(value) orelse facts.conversions.symlinks;
        } else if (std.mem.eql(u8, key, "core.autocrlf")) {
            if (value != null and std.ascii.eqlIgnoreCase(value.?, "input")) {
                facts.conversions.autocrlf = .input;
            } else if (indexer.parseConfigBool(value)) |enabled| {
                facts.conversions.autocrlf = if (enabled) .true else .false;
            }
        } else if (std.mem.eql(u8, key, "core.eol")) {
            const eol = value orelse continue;
            if (std.ascii.eqlIgnoreCase(eol, "lf")) facts.conversions.eol = .lf else if (std.ascii.eqlIgnoreCase(eol, "crlf")) facts.conversions.eol = .crlf else if (std.ascii.eqlIgnoreCase(eol, "native")) facts.conversions.eol = .native;
        }
    }
    return .{ .ok = facts };
}

fn headIsUnborn(arena: Allocator, ready: Ready, cwd: []const u8, limits: Limits, base: *std.process.Environ.Map) Allocator.Error!HeadCheck {
    var symbolic_argv: std.ArrayList([]const u8) = .empty;
    try appendCapturePrelude(arena, &symbolic_argv, ready);
    try symbolic_argv.appendSlice(arena, &.{ "symbolic-ref", "-q", "HEAD" });
    const ref = switch (try runBounded(arena, symbolic_argv.items, cwd, base, null, null, limits)) {
        .ok => |stdout| std.mem.trimEnd(u8, stdout, "\n"),
        .failed => |failure| return if (failure == .exited_nonzero) .born_or_broken else .{ .failed = failure },
    };
    if (!std.mem.startsWith(u8, ref, "refs/heads/") or ref.len == "refs/heads/".len) return .born_or_broken;
    if (std.mem.findAny(u8, ref, "\n\r\x00") != null) return .born_or_broken;
    var verify_argv: std.ArrayList([]const u8) = .empty;
    try appendCapturePrelude(arena, &verify_argv, ready);
    try verify_argv.append(arena, "rev-parse");
    try verify_argv.appendSlice(arena, &.{ "--verify", "-q", ref });
    return switch (try runBounded(arena, verify_argv.items, cwd, base, null, null, limits)) {
        .ok => .born_or_broken,
        .failed => |failure| if (failure == .exited_nonzero) .unborn else .{ .failed = failure },
    };
}

const HeadCheck = union(enum) {
    unborn,
    born_or_broken,
    failed: Failure,
};

const store_prelude_args_src = [_][]const u8{
    "--no-pager",
    "--no-optional-locks",
    "--no-replace-objects",
    "-c",
    "core.fsmonitor=false",
    "-c",
    "core.hooksPath=/dev/null",
    "-c",
    "protocol.allow=never",
    "-c",
    "core.logAllRefUpdates=false",
    "-c",
    "core.splitIndex=false",
    "-c",
    "core.untrackedCache=false",
    "-c",
    "index.sparse=false",
    "-c",
    "gc.auto=0",
    "-c",
    "maintenance.auto=false",
    "-c",
    "commit.gpgSign=false",
    "-c",
    "log.showSignature=false",
};
const store_prelude_args = packed_words.pack(store_prelude_args_src);

fn appendStorePrelude(arena: Allocator, argv: *std.ArrayList([]const u8), ready: StoreReady, conversions: Conversions) Allocator.Error!void {
    try argv.append(arena, ready.executable);
    try appendPackedArgs(arena, argv, &store_prelude_args);
    try appendHooksOff(arena, argv, ready.hook_names);
    if (conversions.file_mode) |value| try argv.appendSlice(arena, &.{ "-c", if (value) "core.fileMode=true" else "core.fileMode=false" });
    if (conversions.symlinks) |value| try argv.appendSlice(arena, &.{ "-c", if (value) "core.symlinks=true" else "core.symlinks=false" });
    if (conversions.autocrlf) |value| try argv.appendSlice(arena, &.{ "-c", switch (value) {
        .true => "core.autocrlf=true",
        .false => "core.autocrlf=false",
        .input => "core.autocrlf=input",
    } });
    if (conversions.eol) |value| try argv.appendSlice(arena, &.{ "-c", switch (value) {
        .lf => "core.eol=lf",
        .crlf => "core.eol=crlf",
        .native => "core.eol=native",
    } });
}

pub fn isOid(text: []const u8, format: ObjectFormat) bool {
    const len: usize = switch (format) {
        .sha1 => 40,
        .sha256 => 64,
    };
    if (text.len != len) return false;
    for (text) |ch| switch (ch) {
        '0'...'9', 'a'...'f' => {},
        else => return false,
    };
    return true;
}

fn validateOid(oid: []const u8) error{InvalidArgument}!void {
    if (!isOid(oid, .sha1) and !isOid(oid, .sha256)) return error.InvalidArgument;
}

fn validateRef(ref: []const u8) error{InvalidArgument}!void {
    if (!std.mem.startsWith(u8, ref, capture_ref_prefix)) return error.InvalidArgument;
    var segments = std.mem.splitScalar(u8, ref[capture_ref_prefix.len..], '/');
    var count: usize = 0;
    while (segments.next()) |name| : (count += 1) {
        if (count == 2 or name.len == 0 or name.len > 128) return error.InvalidArgument;
        for (name) |c| switch (c) {
            'a'...'z', 'A'...'Z', '0'...'9', '-', '_' => {},
            else => return error.InvalidArgument,
        };
    }
    if (count != 2) return error.InvalidArgument;
}

fn zeroOid(len: usize) []const u8 {
    const zeros = "0000000000000000000000000000000000000000000000000000000000000000";
    return zeros[0..len];
}

fn runBounded(
    arena: Allocator,
    argv: []const []const u8,
    cwd: []const u8,
    env: *const std.process.Environ.Map,
    input: ?[]const u8,
    scratch_dir: ?[]const u8,
    limits: Limits,
) Allocator.Error!Outcome {
    return (try runBoundedWithStderr(arena, argv, cwd, env, input, scratch_dir, limits)).result;
}

const BoundedRun = struct {
    result: Outcome,
    stderr: []const u8 = "",
};

fn runBoundedWithStderr(
    arena: Allocator,
    argv: []const []const u8,
    cwd: []const u8,
    env: *const std.process.Environ.Map,
    input: ?[]const u8,
    scratch_dir: ?[]const u8,
    limits: Limits,
) Allocator.Error!BoundedRun {
    const io = io_mod.getIo();
    if (limits.deadline) |at| {
        if (at.compare(.lte, .now(io, at.clock))) return .{ .result = .{ .failed = .timeout } };
    }
    if (cancelRequested(limits.cancel)) return .{ .result = .{ .failed = .cancelled } };
    var input_file: ?std.Io.File = null;
    var input_path: ?[]const u8 = null;
    defer {
        if (input_file) |file| file.close(io);
        if (input_path) |path| std.Io.Dir.deleteFileAbsolute(io, path) catch |err| keepCancel(io, err);
    }
    if (input) |bytes| {
        const dir = scratch_dir orelse return .{ .result = .{ .failed = .input_failed } };
        const name = try arena.print("safe-git-input-{d}-{d}", .{ io_mod.nanoTimestamp(), input_counter.fetchAdd(1, .monotonic) });
        const path = try std.Io.Dir.path.join(arena, &.{ dir, name });
        writeInput(io, path, bytes) catch |err| return inputFailed(io, err);
        input_path = path;
        input_file = std.Io.Dir.openFileAbsolute(io, path, .{}) catch |err| return inputFailed(io, err);
        if (comptime has_process_groups) {
            std.Io.Dir.deleteFileAbsolute(io, path) catch |err| keepCancel(io, err);
            input_path = null;
        }
    }

    var options: std.process.SpawnOptions = .{
        .argv = argv,
        .cwd = .{ .path = cwd },
        .environ_map = env,
        .stdin = if (input_file) |file| .{ .file = file } else .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
    };
    if (comptime has_process_groups) options.pgid = 0;
    const spawned = process_group.spawn(io, options, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .result = .{ .failed = .spawn_failed } },
    };
    var child = spawned.child;
    var finished = false;
    defer {
        if (!finished) terminateGroup(&child);
        process_group.release(spawned.slot);
        child.kill(io);
    }

    var buffer: std.Io.File.MultiReader.Buffer(2) = undefined;
    var reader: std.Io.File.MultiReader = undefined;
    reader.init(arena, io, buffer.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer reader.deinit();
    const deadline: std.Io.Clock.Timestamp = limits.deadline orelse
        .fromNow(io, .{ .clock = .awake, .raw = .fromMilliseconds(limits.timeout_ms) });
    while (true) {
        if (cancelRequested(limits.cancel)) return .{ .result = .{ .failed = .cancelled } };
        const wait_until: std.Io.Clock.Timestamp = if (limits.cancel == null) deadline else blk: {
            const poll = std.Io.Clock.Timestamp.fromNow(io, .{ .clock = deadline.clock, .raw = .fromMilliseconds(cancel_poll_ms) });
            break :blk if (poll.compare(.lt, deadline)) poll else deadline;
        };
        reader.fill(64, .{ .deadline = wait_until }) catch |err| switch (err) {
            error.EndOfStream => break,
            error.Timeout => {
                if (deadline.compare(.lte, .now(io, deadline.clock))) return .{ .result = .{ .failed = .timeout } };
                continue;
            },
            error.Canceled => {
                io.recancel();
                return .{ .result = .{ .failed = .cancelled } };
            },
            else => return .{ .result = .{ .failed = .read_failed } },
        };
        if (reader.reader(0).buffered().len > limits.max_stdout) return .{ .result = .{ .failed = .output_too_large } };
        if (reader.reader(1).buffered().len > max_capture_stderr) return .{ .result = .{ .failed = .output_too_large } };
    }
    reader.checkAnyError() catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Canceled => {
            io.recancel();
            return .{ .result = .{ .failed = .cancelled } };
        },
        else => return .{ .result = .{ .failed = .read_failed } },
    };
    const term = child.wait(io) catch |err| switch (err) {
        error.Canceled => {
            io.recancel();
            return .{ .result = .{ .failed = .cancelled } };
        },
        else => return .{ .result = .{ .failed = .read_failed } },
    };
    process_group.release(spawned.slot);
    finished = true;
    const stdout = try reader.toOwnedSlice(0);
    const stderr = try reader.toOwnedSlice(1);
    switch (term) {
        .exited => |code| if (code == 0) return .{ .result = .{ .ok = stdout }, .stderr = stderr },
        else => {},
    }
    debug_trace.logf("core", "capture git failed command={s} term={t} stderr={s}", .{
        if (argv.len > 0) argv[argv.len - 1] else "",
        term,
        stderr[0..@min(stderr.len, 512)],
    });
    return .{ .result = .{ .failed = if (term == .exited) .exited_nonzero else .terminated }, .stderr = stderr };
}

fn inputFailed(io: std.Io, err: anyerror) BoundedRun {
    if (err != error.Canceled) return .{ .result = .{ .failed = .input_failed } };
    io.recancel();
    return .{ .result = .{ .failed = .cancelled } };
}

fn writeInput(io: std.Io, path: []const u8, bytes: []const u8) !void {
    var file = try std.Io.Dir.createFileAbsolute(io, path, .{ .exclusive = true, .permissions = .fromMode(0o600) });
    defer file.close(io);
    errdefer std.Io.Dir.deleteFileAbsolute(io, path) catch |err| keepCancel(io, err);
    try file.writeStreamingAll(io, bytes);
}

fn terminateGroup(child: *std.process.Child) void {
    if (comptime has_process_groups) {
        const pid = child.id orelse return;
        for ([_]std.posix.SIG{ .TERM, .CONT }) |signal| {
            std.posix.kill(-pid, signal) catch |err| switch (err) {
                error.ProcessNotFound => return,
                else => debug_trace.logf("core", "capture git group signal failed sig={t} err={s}", .{ signal, @errorName(err) }),
            };
        }
    }
}

const SentinelRepo = struct {
    arena: Allocator,
    git: []const u8,
    root: []const u8,
    repo: []const u8,
    home: []const u8,
    log: []const u8,
    sentinel: []const u8,

    const Mode = union(enum) {
        plain,
        safe: ?[]const u8,
    };

    fn init(arena: Allocator, dir: std.Io.Dir) !SentinelRepo {
        const git = trustedExecutable() orelse return error.SkipZigTest;
        if (try versionCheck(arena, git, unbounded_checks) != .supported) return error.SkipZigTest;
        const root = try io_mod.dirRealpathAlloc(arena, dir, ".");
        const self: SentinelRepo = .{
            .arena = arena,
            .git = git,
            .root = root,
            .repo = try std.Io.Dir.path.join(arena, &.{ root, "repo" }),
            .home = try std.Io.Dir.path.join(arena, &.{ root, "home" }),
            .log = try std.Io.Dir.path.join(arena, &.{ root, "sentinel.log" }),
            .sentinel = try std.Io.Dir.path.join(arena, &.{ root, "sentinel.sh" }),
        };
        try dir.createDirPath(std.testing.io, "home");
        try dir.createDirPath(std.testing.io, "repo");
        try self.writeExecutable(self.sentinel);
        try self.plain(self.repo, &.{ "init", "-q", "--template=", "-b", "main" });
        try self.write("repo/a.txt", "one\n");
        try self.plain(self.repo, &.{ "add", "a.txt" });
        try self.commit(self.repo);
        return self;
    }

    fn path(self: SentinelRepo, sub_path: []const u8) ![]const u8 {
        return std.Io.Dir.path.join(self.arena, &.{ self.root, sub_path });
    }

    fn writeExecutable(self: SentinelRepo, absolute: []const u8) !void {
        const script = try self.arena.print("#!/bin/sh\necho ran >> '{s}'\ncat\n", .{self.log});
        try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = absolute, .data = script, .flags = .{ .permissions = .fromMode(0o755) } });
    }

    fn write(self: SentinelRepo, sub_path: []const u8, data: []const u8) !void {
        const absolute = try self.path(sub_path);
        if (std.Io.Dir.path.dirname(absolute)) |parent| try std.Io.Dir.cwd().createDirPath(std.testing.io, parent);
        try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = absolute, .data = data });
    }

    fn commit(self: SentinelRepo, cwd: []const u8) !void {
        try self.plain(cwd, &.{ "-c", "user.name=fixture", "-c", "user.email=fixture@example.invalid", "commit", "-q", "-m", "fixture" });
    }

    fn childEnvironment(self: SentinelRepo, mode: Mode) !std.process.Environ.Map {
        var env = switch (mode) {
            .plain => blk: {
                var plain_env = std.process.Environ.Map.init(self.arena);
                try plain_env.put("PATH", "/usr/bin:/bin");
                try plain_env.put("LC_ALL", "C");
                break :blk plain_env;
            },
            .safe => try environment(self.arena),
        };
        try env.put("HOME", self.home);
        try env.put("XDG_CONFIG_HOME", try std.Io.Dir.path.join(self.arena, &.{ self.home, ".config" }));
        try env.put("GIT_CONFIG_GLOBAL", try std.Io.Dir.path.join(self.arena, &.{ self.home, ".gitconfig" }));
        const system: ?[]const u8 = switch (mode) {
            .plain => null,
            .safe => |value| value,
        };
        if (system) |config_path| {
            try env.put("GIT_CONFIG_SYSTEM", config_path);
            try env.put("GIT_CONFIG_NOSYSTEM", "0");
        } else try env.put("GIT_CONFIG_NOSYSTEM", "1");
        return env;
    }

    fn run(self: SentinelRepo, cwd: []const u8, argv: []const []const u8, mode: Mode) !std.process.RunResult {
        var env = try self.childEnvironment(mode);
        return std.process.run(self.arena, std.testing.io, .{
            .argv = argv,
            .cwd = .{ .path = cwd },
            .environ_map = &env,
            .stdout_limit = .limited(1 << 20),
            .stderr_limit = .limited(1 << 20),
        });
    }

    fn plainArgv(self: SentinelRepo, args: []const []const u8) ![]const []const u8 {
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.append(self.arena, self.git);
        try argv.appendSlice(self.arena, args);
        return argv.items;
    }

    fn plainOutput(self: SentinelRepo, cwd: []const u8, args: []const []const u8) ![]const u8 {
        const result = try self.run(cwd, try self.plainArgv(args), .plain);
        switch (result.term) {
            .exited => |code| if (code == 0) return std.mem.trimEnd(u8, result.stdout, "\n"),
            else => {},
        }
        std.debug.print("fixture git {s} failed: {s}\n", .{ args[0], result.stderr });
        return error.FixtureGitFailed;
    }

    fn plain(self: SentinelRepo, cwd: []const u8, args: []const []const u8) !void {
        _ = try self.plainOutput(cwd, args);
    }

    fn runs(self: SentinelRepo) !usize {
        var file = std.Io.Dir.openFileAbsolute(std.testing.io, self.log, .{}) catch |err| switch (err) {
            error.FileNotFound => return 0,
            else => return err,
        };
        const data = try io_mod.readFileToEnd(self.arena, &file, 1 << 16);
        file.close(std.testing.io);
        try std.Io.Dir.deleteFileAbsolute(std.testing.io, self.log);
        return std.mem.count(u8, data, "ran\n");
    }

    fn ready(self: SentinelRepo, cwd: []const u8) !Ready {
        return switch (try prepare(self.arena, cwd)) {
            .ready => |value| value,
            .refused => |reason| {
                std.debug.print("safe git refused: {s}\n", .{@tagName(reason)});
                return error.TestUnexpectedRefusal;
            },
        };
    }

    fn helperArgv(self: SentinelRepo, cwd: []const u8, subcommand: Subcommand, args: []const []const u8) ![]const []const u8 {
        var argv: std.ArrayList([]const u8) = .empty;
        try appendCommand(self.arena, &argv, try self.ready(cwd), subcommand);
        try argv.appendSlice(self.arena, args);
        return argv.items;
    }

    fn expectBlocked(self: SentinelRepo, cwd: []const u8, subcommand: Subcommand, args: []const []const u8, control: []const []const u8) !void {
        _ = try self.run(cwd, try self.helperArgv(cwd, subcommand, args), .{ .safe = null });
        try std.testing.expectEqual(@as(usize, 0), try self.runs());
        _ = try self.run(cwd, try self.plainArgv(control), .plain);
        try std.testing.expect(try self.runs() > 0);
    }
};

const StoreFixture = struct {
    path: []const u8 = capture_path,
    repo: SentinelRepo,
    ready: StoreReady,
    store: Store,

    fn init(repo: SentinelRepo) !StoreFixture {
        return initFormat(repo, .sha1, "repo");
    }

    fn initFormat(repo: SentinelRepo, format: ObjectFormat, work_tree: []const u8) !StoreFixture {
        var env = try repo.childEnvironment(.{ .safe = null });
        const ready = switch (try prepareStoreWith(repo.arena, .{}, &env)) {
            .ready => |value| value,
            .refused => return error.SkipZigTest,
        };
        const store: Store = .{
            .git_dir = try repo.path("store.git"),
            .index_file = try repo.path("capture-index"),
            .work_tree = try repo.path(work_tree),
            .scratch_dir = try repo.path("scratch"),
        };
        try std.Io.Dir.cwd().createDirPath(std.testing.io, store.scratch_dir);
        _ = try expectOk(try initStoreWith(repo.arena, ready, store.git_dir, format, .{}, &env));
        try repo.write("store.git/objects/info/alternates", try repo.arena.print("{s}\n", .{try repo.path(try repo.arena.print("{s}/.git/objects", .{work_tree}))}));
        return .{ .repo = repo, .ready = ready, .store = store };
    }

    fn run(self: StoreFixture, command: StoreCommand, mode: SentinelRepo.Mode, limits: Limits) !Outcome {
        var env = try self.repo.childEnvironment(mode);
        return runStoreWith(self.repo.arena, self.ready, self.store, command, limits, &env, self.path);
    }

    fn ok(self: StoreFixture, command: StoreCommand) ![]const u8 {
        return expectOk(try self.run(command, .{ .safe = null }, .{}));
    }

    fn storeOutput(self: StoreFixture, args: []const []const u8) ![]const u8 {
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(self.repo.arena, &.{ "--git-dir", self.store.git_dir });
        try argv.appendSlice(self.repo.arena, args);
        return self.repo.plainOutput(self.repo.root, argv.items);
    }
};

fn expectOk(outcome: Outcome) ![]const u8 {
    return switch (outcome) {
        .ok => |stdout| std.mem.trimEnd(u8, stdout, "\n"),
        .failed => |failure| {
            std.debug.print("capture git failed: {s}\n", .{@tagName(failure)});
            return error.TestUnexpectedFailure;
        },
    };
}
