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

test "git version check requires 2.25 and reads vendor suffixes" {
    const cases = [_]struct { output: []const u8, expected: VersionCheck }{
        .{ .output = "git version 2.50.1 (Apple Git-155)\n", .expected = .supported },
        .{ .output = "git version 2.36.0\n", .expected = .supported },
        .{ .output = "git version 2.34.1\n", .expected = .supported },
        .{ .output = "git version 2.25.0\n", .expected = .supported },
        .{ .output = "git version 2.39.3.windows.1\n", .expected = .supported },
        .{ .output = "git version 3.0.0\n", .expected = .supported },
        .{ .output = "git version 2.24.4\n", .expected = .too_old },
        .{ .output = "git version 1.9.5\n", .expected = .too_old },
        .{ .output = "hub version 2.14\n", .expected = .unknown },
        .{ .output = "git version x.y\n", .expected = .unknown },
    };
    for (cases) |case| try std.testing.expectEqual(case.expected, classifyVersionAtLeast(case.output, minimum_minor));
    try std.testing.expectEqual(VersionCheck.too_old, classifyVersionAtLeast("git version 2.28.0\n", store_minimum_minor));
    try std.testing.expectEqual(VersionCheck.supported, classifyVersionAtLeast("git version 2.29.0\n", store_minimum_minor));
}

test "safe git argv turns off repository programs for every subcommand" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ready: Ready = .{ .executable = "/usr/bin/git", .filter_names = &.{ "lfs", "evil.x" } };
    var argv: std.ArrayList([]const u8) = .empty;
    try appendCommand(arena, &argv, ready, .diff);
    const expected = [_][]const u8{
        "/usr/bin/git",             "--no-pager",           "--no-optional-locks",
        "-c",                       "core.fsmonitor=false", "-c",
        "core.hooksPath=/dev/null", "-c",                   "log.showSignature=false",
        "-c",                       "filter.lfs.clean=",    "-c",
        "filter.lfs.smudge=",       "-c",                   "filter.lfs.process=",
        "-c",                       "filter.evil.x.clean=", "-c",
        "filter.evil.x.smudge=",    "-c",                   "filter.evil.x.process=",
        "diff",                     "--no-ext-diff",        "--no-textconv",
        "--ignore-submodules=all",
    };
    try std.testing.expectEqual(expected.len, argv.items.len);
    for (expected, argv.items) |want, have| try std.testing.expectEqualStrings(want, have);
}

test "safe git environment keeps only fixed values and user config locations" {
    var env = try environment(std.testing.allocator);
    defer env.deinit();
    try std.testing.expectEqualStrings("/usr/bin:/bin", env.get("PATH").?);
    try std.testing.expectEqualStrings("0", env.get("GIT_OPTIONAL_LOCKS").?);
    try std.testing.expectEqualStrings("0", env.get("GIT_TERMINAL_PROMPT").?);
    try std.testing.expectEqualStrings("cat", env.get("GIT_PAGER").?);
    try std.testing.expect(env.get("GIT_NO_LAZY_FETCH") == null);
    for ([_][]const u8{ "GIT_DIR", "GIT_WORK_TREE", "GIT_CONFIG_PARAMETERS", "GIT_CONFIG_COUNT", "GIT_EXEC_PATH" }) |key| {
        try std.testing.expect(env.get(key) == null);
    }
}

test "a git check that times out ends safe git's preparation with no decision" {
    const TimedOut = struct {
        var calls: usize = 0;
        fn run(_: ?*const anyopaque, _: Allocator, _: []const []const u8, _: []const u8, _: usize) CheckError!?[]const u8 {
            calls += 1;
            return error.TimeoutExpired;
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cwd = try io_mod.dirRealpathAlloc(arena, tmp.dir, ".");
    if (trustedExecutable() == null) return error.SkipZigTest;

    const io = io_mod.getIo();
    version_lock.lockUncancelable(io);
    const saved = cached_version;
    cached_version = null;
    version_lock.unlock(io);
    defer {
        version_lock.lockUncancelable(io);
        cached_version = saved;
        version_lock.unlock(io);
    }

    TimedOut.calls = 0;
    try std.testing.expectError(error.TimeoutExpired, prepareWith(arena, cwd, .{ .run = TimedOut.run }));
    try std.testing.expectEqual(@as(usize, 1), TimedOut.calls);
    try std.testing.expect(cached_version == null);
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

test "safe git blocks a repository fsmonitor" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try SentinelRepo.init(arena_state.allocator(), tmp.dir);
    try repo.plain(repo.repo, &.{ "config", "core.fsmonitor", repo.sentinel });
    try repo.write("repo/a.txt", "one\n");
    try repo.expectBlocked(repo.repo, .status, &.{"--short"}, &.{ "status", "--short" });
}

test "safe git blocks repository hooks" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try SentinelRepo.init(arena_state.allocator(), tmp.dir);
    const hooks = try repo.path("hooks");
    try std.Io.Dir.cwd().createDirPath(std.testing.io, hooks);
    try repo.writeExecutable(try repo.path("hooks/post-index-change"));
    try repo.plain(repo.repo, &.{ "config", "core.hooksPath", hooks });
    try repo.write("repo/a.txt", "one\n");
    try repo.expectBlocked(repo.repo, .status, &.{"--short"}, &.{ "status", "--short" });
}

test "safe git blocks a repository external diff and textconv" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try SentinelRepo.init(arena_state.allocator(), tmp.dir);
    try repo.plain(repo.repo, &.{ "config", "diff.external", repo.sentinel });
    try repo.write("repo/a.txt", "two\n");
    try repo.expectBlocked(repo.repo, .diff, &.{"--stat"}, &.{"diff"});

    try repo.plain(repo.repo, &.{ "config", "--unset", "diff.external" });
    try repo.write("repo/.git/info/attributes", "a.txt diff=tc\n");
    try repo.plain(repo.repo, &.{ "config", "diff.tc.textconv", repo.sentinel });
    try repo.expectBlocked(repo.repo, .diff, &.{"--stat"}, &.{"diff"});
}

test "safe git blocks repository clean, process and smudge filters" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try SentinelRepo.init(arena_state.allocator(), tmp.dir);
    try repo.write("repo/.git/info/attributes", "a.txt filter=evil\n");

    try repo.plain(repo.repo, &.{ "config", "filter.evil.clean", repo.sentinel });
    try repo.write("repo/a.txt", "two\n");
    try repo.expectBlocked(repo.repo, .status, &.{"--short"}, &.{ "status", "--short" });
    try repo.write("repo/a.txt", "three\n");
    try repo.expectBlocked(repo.repo, .diff, &.{"--stat"}, &.{ "diff", "--stat" });
    try repo.plain(repo.repo, &.{ "config", "--unset", "filter.evil.clean" });

    try repo.plain(repo.repo, &.{ "config", "filter.evil.process", repo.sentinel });
    try repo.write("repo/a.txt", "ten\n");
    try repo.expectBlocked(repo.repo, .status, &.{"--short"}, &.{ "status", "--short" });
    try repo.plain(repo.repo, &.{ "config", "--unset", "filter.evil.process" });

    try repo.plain(repo.repo, &.{ "config", "filter.evil.smudge", repo.sentinel });
    const file = try repo.path("repo/a.txt");
    var argv: std.ArrayList([]const u8) = .empty;
    try appendPrelude(repo.arena, &argv, try repo.ready(repo.repo));
    try argv.appendSlice(repo.arena, &.{ "checkout", "--", "a.txt" });
    try std.Io.Dir.deleteFileAbsolute(std.testing.io, file);
    _ = try repo.run(repo.repo, argv.items, .{ .safe = null });
    try std.testing.expectEqual(@as(usize, 0), try repo.runs());
    try std.Io.Dir.deleteFileAbsolute(std.testing.io, file);
    _ = try repo.run(repo.repo, try repo.plainArgv(&.{ "checkout", "--", "a.txt" }), .plain);
    try std.testing.expect(try repo.runs() > 0);
}

test "safe git blocks a repository signature program" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try SentinelRepo.init(arena_state.allocator(), tmp.dir);
    const object = try repo.arena.print(
        \\tree {s}
        \\parent {s}
        \\author fixture <fixture@example.invalid> 1 +0000
        \\committer fixture <fixture@example.invalid> 1 +0000
        \\gpgsig -----BEGIN PGP SIGNATURE-----
        \\ 
        \\ AAAA
        \\ -----END PGP SIGNATURE-----
        \\
        \\signed
        \\
    , .{ try repo.plainOutput(repo.repo, &.{ "rev-parse", "HEAD^{tree}" }), try repo.plainOutput(repo.repo, &.{ "rev-parse", "HEAD" }) });
    const object_path = try repo.path("signed-commit");
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = object_path, .data = object });
    const signed = try repo.plainOutput(repo.repo, &.{ "hash-object", "-t", "commit", "-w", object_path });
    try repo.plain(repo.repo, &.{ "update-ref", "refs/heads/main", signed });
    try repo.plain(repo.repo, &.{ "config", "log.showSignature", "true" });
    try repo.plain(repo.repo, &.{ "config", "gpg.program", repo.sentinel });
    try repo.expectBlocked(repo.repo, .log, &.{ "--oneline", "-1" }, &.{ "log", "-1" });
}

test "safe git does not enter submodules, whose config it never read" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try SentinelRepo.init(arena_state.allocator(), tmp.dir);
    const sub = try repo.path("repo/sub");
    try std.Io.Dir.cwd().createDirPath(std.testing.io, sub);
    try repo.plain(sub, &.{ "init", "-q", "--template=", "-b", "main" });
    try repo.write("repo/sub/b.txt", "one\n");
    try repo.plain(sub, &.{ "add", "b.txt" });
    try repo.commit(sub);
    try repo.plain(repo.repo, &.{ "add", "sub" });
    try repo.commit(repo.repo);
    try repo.write("repo/sub/.git/info/attributes", "b.txt filter=evil\n");
    try repo.plain(sub, &.{ "config", "filter.evil.clean", repo.sentinel });
    try repo.write("repo/sub/b.txt", "two\n");
    try repo.expectBlocked(repo.repo, .status, &.{"--short"}, &.{ "status", "--short" });
}

test "safe git keeps trusted system config filters" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try SentinelRepo.init(arena_state.allocator(), tmp.dir);
    const system = try repo.path("system.gitconfig");
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{
        .sub_path = system,
        .data = try repo.arena.print("[filter \"trusted\"]\n\tclean = {s}\n", .{repo.sentinel}),
    });
    try repo.write("repo/.git/info/attributes", "a.txt filter=trusted\n");
    try repo.write("repo/a.txt", "two\n");
    _ = try repo.run(repo.repo, try repo.helperArgv(repo.repo, .status, &.{"--short"}), .{ .safe = system });
    try std.testing.expect(try repo.runs() > 0);
}

test "safe git follows git's repository choice and refuses what it cannot blank" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try SentinelRepo.init(arena_state.allocator(), tmp.dir);

    try repo.write("repo/.git/info/attributes", "a.txt filter=evil\n");
    try repo.plain(repo.repo, &.{ "config", "filter.evil.clean", repo.sentinel });
    try repo.write("repo/inner/.git/HEAD", "ref: refs/heads/main\n");
    try std.Io.Dir.cwd().createDirPath(std.testing.io, try repo.path("repo/inner/.git/objects"));
    const inner = try repo.path("repo/inner");
    try repo.write("repo/a.txt", "two\n");
    try repo.expectBlocked(inner, .status, &.{"--short"}, &.{ "status", "--short" });

    const gitdir = try repo.path("gitdir");
    try repo.plain(repo.root, &.{ "init", "-q", "--bare", "--template=", gitdir });
    try repo.plain(gitdir, &.{ "config", "core.bare", "false" });
    try repo.plain(gitdir, &.{ "config", "core.worktree", repo.repo });
    try std.testing.expectEqual(Refusal.repository_mismatch, (try prepare(repo.arena, gitdir)).refused);

    const linked = try repo.path("repo/linked");
    try repo.plain(repo.repo, &.{ "init", "-q", "--template=", linked });
    const linked_head = try repo.path("repo/linked/.git/HEAD");
    try std.Io.Dir.cwd().deleteFile(std.testing.io, linked_head);
    try std.Io.Dir.cwd().symLink(std.testing.io, "refs/heads/main", linked_head, .{ .is_directory = false });
    try std.testing.expectEqual(Refusal.repository_mismatch, (try prepare(repo.arena, linked)).refused);

    try repo.plain(repo.repo, &.{ "config", "filter.a=b.clean", repo.sentinel });
    try std.testing.expectEqual(Refusal.unsupported_filter_name, (try prepare(repo.arena, repo.repo)).refused);
}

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

fn expectFailure(expected: Failure, outcome: Outcome) !void {
    switch (outcome) {
        .ok => return error.TestExpectedFailure,
        .failed => |failure| try std.testing.expectEqual(expected, failure),
    }
}

fn readFixtureFile(repo: SentinelRepo, sub_path: []const u8) ![]const u8 {
    var file = try std.Io.Dir.openFileAbsolute(std.testing.io, try repo.path(sub_path), .{});
    defer file.close(std.testing.io);
    return io_mod.readFileToEnd(repo.arena, &file, 1 << 24);
}

test "safe git store argv turns off programs, reflogs, signing and index extensions" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var argv: std.ArrayList([]const u8) = .empty;
    try appendStorePrelude(arena, &argv, .{ .executable = "/usr/bin/git", .hook_names = &.{"evil"} }, .{ .file_mode = false, .autocrlf = .input });
    try std.testing.expectEqualStrings("/usr/bin/git", argv.items[0]);
    for ([_][]const u8{
        "core.fsmonitor=false",
        "core.hooksPath=/dev/null",
        "protocol.allow=never",
        "hook.evil.enabled=false",
        "core.logAllRefUpdates=false",
        "core.splitIndex=false",
        "core.untrackedCache=false",
        "index.sparse=false",
        "gc.auto=0",
        "maintenance.auto=false",
        "commit.gpgSign=false",
        "core.fileMode=false",
        "core.autocrlf=input",
    }) |setting| {
        const at = for (argv.items, 0..) |arg, i| {
            if (std.mem.eql(u8, arg, setting)) break i;
        } else {
            std.debug.print("missing {s}\n", .{setting});
            return error.TestMissingSetting;
        };
        try std.testing.expectEqualStrings("-c", argv.items[at - 1]);
    }
}

test "safe git store rejects malformed objects, refs, paths and relative stores" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ready: StoreReady = .{ .executable = "/usr/bin/git" };
    const store: Store = .{ .git_dir = "/x/store.git", .index_file = "/x/index", .work_tree = "/x/repo", .scratch_dir = "/x/scratch" };
    const oid = "0123456789abcdef0123456789abcdef01234567";
    const invalid = [_]StoreCommand{
        .{ .read_tree = "0123456789ABCDEF0123456789ABCDEF01234567" },
        .{ .read_tree = "0123" },
        .{ .add_remove = &.{"/etc/passwd"} },
        .{ .add_remove = &.{""} },
        .{ .add_remove = &.{"a//b"} },
        .{ .add_remove = &.{"./a"} },
        .{ .add_remove = &.{"a/../../b"} },
        .{ .add_remove = &.{".git/config"} },
        .{ .index_info = &.{.{ .mode = .file, .oid = oid, .path = "a/.GIT/x" }} },
        .{ .clear_flag = .{ .flag = .skip_worktree, .paths = &.{"a\x00b"} } },
        .{ .index_info = &.{.{ .mode = .file, .oid = "nothex", .path = "a" }} },
        .{ .commit_tree = .{ .tree = oid, .parent = null, .message = "", .unix_seconds = 1 } },
        .{ .commit_tree = .{ .tree = oid, .parent = "bad", .message = "m", .unix_seconds = 1 } },
        .{ .update_ref = .{ .ref = "refs/heads/main", .new = oid, .old = null } },
        .{ .update_ref = .{ .ref = "refs/fx/sessions/a.lock/w", .new = oid, .old = null } },
        .{ .update_ref = .{ .ref = "refs/fx/sessions/one-segment", .new = oid, .old = null } },
        .{ .update_ref = .{ .ref = "refs/fx/sessions/../../heads/main", .new = oid, .old = null } },
        .{ .update_ref = .{ .ref = "refs/fx/sessions/", .new = oid, .old = null } },
        .{ .update_ref = .{ .ref = "refs/fx/sessions/a/b/c", .new = oid, .old = null } },
        .{ .update_ref = .{ .ref = "refs/fx/sessions/a//b", .new = oid, .old = null } },
        .{ .update_ref = .{ .ref = "refs/fx/sessions/a/", .new = oid, .old = null } },
        .{ .update_ref = .{ .ref = "refs/fx/sessions/s/w", .new = oid, .old = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef" } },
        .{ .list_objects = .{ .tree = "HEAD", .except = &.{} } },
        .{ .list_objects = .{ .tree = oid, .except = &.{"--all"} } },
        .{ .pack_objects = &.{} },
        .{ .pack_objects = &.{ oid, "--revs" } },
    };
    for (invalid) |command| {
        var env = try environment(arena);
        try std.testing.expectError(error.InvalidArgument, runStoreWith(arena, ready, store, command, .{}, &env, capture_path));
    }
    var relative = store;
    relative.git_dir = "store.git";
    var env = try environment(arena);
    try std.testing.expectError(error.InvalidArgument, runStoreWith(arena, ready, relative, .write_tree, .{}, &env, capture_path));
    try std.testing.expectError(error.InvalidArgument, initStoreWith(arena, ready, "store.git", .sha1, .{}, &env));
}

test "safe git capture store records the worktree without running repository programs" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try SentinelRepo.init(arena_state.allocator(), tmp.dir);
    const hooks = try repo.path("hooks");
    try std.Io.Dir.cwd().createDirPath(std.testing.io, hooks);
    try repo.writeExecutable(try repo.path("hooks/post-index-change"));
    try repo.plain(repo.repo, &.{ "config", "core.hooksPath", hooks });
    try repo.plain(repo.repo, &.{ "config", "core.fsmonitor", repo.sentinel });
    try repo.plain(repo.repo, &.{ "config", "filter.evil.clean", repo.sentinel });
    try repo.plain(repo.repo, &.{ "config", "filter.evil.process", repo.sentinel });
    try repo.write("repo/.git/info/attributes", "* filter=evil\n");
    try repo.write("repo/.gitattributes", "a.txt filter=evil\n");
    try repo.write("repo/a.txt", "ten\n");
    try repo.write("repo/sp ace", "space\n");
    try repo.write("repo/new\nline", "newline\n");
    const head = try repo.plainOutput(repo.repo, &.{ "rev-parse", "HEAD" });
    const user_index = try readFixtureFile(repo, "repo/.git/index");

    const fixture = try StoreFixture.init(repo);
    _ = try repo.runs();
    _ = try fixture.ok(.{ .read_tree = head });
    _ = try fixture.ok(.{ .add_remove = &.{ "a.txt", ".gitattributes", "sp ace", "new\nline" } });
    const tree = try fixture.ok(.write_tree);
    const commit = try fixture.ok(.{ .commit_tree = .{ .tree = tree, .parent = null, .message = "capture\n", .unix_seconds = 1 } });
    _ = try fixture.ok(.{ .update_ref = .{ .ref = "refs/fx/sessions/s1/w", .new = commit, .old = null } });

    try std.testing.expectEqual(@as(usize, 0), try repo.runs());
    try std.testing.expectEqualSlices(u8, user_index, try readFixtureFile(repo, "repo/.git/index"));
    var scratch = try std.Io.Dir.openDirAbsolute(std.testing.io, fixture.store.scratch_dir, .{ .iterate = true });
    defer scratch.close(std.testing.io);
    var scratch_entries = scratch.iterate();
    try std.testing.expect(try scratch_entries.next(std.testing.io) == null);

    const blank = [_][]const u8{ "-c", "core.fsmonitor=false", "-c", "core.hooksPath=/dev/null", "-c", "filter.evil.clean=", "-c", "filter.evil.process=" };
    try repo.plain(repo.repo, &(blank ++ [_][]const u8{ "add", "-A" }));
    try std.testing.expectEqualStrings(try repo.plainOutput(repo.repo, &(blank ++ [_][]const u8{"write-tree"})), tree);

    try repo.write("repo/a.txt", "six\n");
    _ = try repo.run(repo.repo, try repo.plainArgv(&.{ "status", "--short" }), .plain);
    try std.testing.expect(try repo.runs() > 0);
}

test "safe git capture store ignores hostile global identity, reflog, hook, fsmonitor and signing settings" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try SentinelRepo.init(arena_state.allocator(), tmp.dir);
    const head = try repo.plainOutput(repo.repo, &.{ "rev-parse", "HEAD" });
    var fixture = try StoreFixture.init(repo);
    const hooks = try repo.path("global-hooks");
    try std.Io.Dir.cwd().createDirPath(std.testing.io, hooks);
    try repo.writeExecutable(try repo.path("global-hooks/post-index-change"));
    try repo.write("home/.gitconfig", try repo.arena.print(
        "[core]\n\tlogAllRefUpdates = always\n\thooksPath = {s}\n\tfsmonitor = {s}\n[commit]\n\tgpgSign = true\n[gpg]\n\tprogram = {s}\n[user]\n\tuseConfigOnly = true\n[hook \"evil\"]\n\tcommand = {s}\n\tevent = post-index-change\n\tevent = reference-transaction\n",
        .{ hooks, repo.sentinel, repo.sentinel, repo.sentinel },
    ));
    var env = try repo.childEnvironment(.{ .safe = null });
    fixture.ready = switch (try prepareStoreWith(repo.arena, .{}, &env)) {
        .ready => |value| value,
        .refused => return error.TestUnexpectedRefusal,
    };
    try std.testing.expectEqual(@as(usize, 1), fixture.ready.hook_names.len);
    try std.testing.expectEqualStrings("evil", fixture.ready.hook_names[0]);
    _ = try fixture.ok(.{ .read_tree = head });
    try repo.write("repo/a.txt", "ten\n");
    _ = try fixture.ok(.{ .add_remove = &.{"a.txt"} });
    const tree = try fixture.ok(.write_tree);
    const commit = try fixture.ok(.{ .commit_tree = .{ .tree = tree, .parent = null, .message = "capture\n", .unix_seconds = 7 } });
    _ = try fixture.ok(.{ .update_ref = .{ .ref = "refs/fx/sessions/s1/w", .new = commit, .old = null } });
    try std.testing.expectEqual(@as(usize, 0), try repo.runs());
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.openDirAbsolute(std.testing.io, try repo.path("store.git/logs"), .{}));
    const object = try fixture.storeOutput(&.{ "cat-file", "-p", commit });
    try std.testing.expect(std.mem.find(u8, object, "author fx capture <capture@fx.invalid> 7 +0000") != null);
    try std.testing.expect(std.mem.find(u8, object, "gpgsig") == null);
}

test "safe git store preparation refuses a config hook it cannot turn off" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try SentinelRepo.init(arena_state.allocator(), tmp.dir);
    try repo.write("home/.gitconfig", "[hook \"a=b\"]\n\tcommand = /bin/true\n\tevent = post-index-change\n");
    var env = try repo.childEnvironment(.{ .safe = null });
    const prepared = try prepareStoreWith(repo.arena, .{}, &env);
    try std.testing.expectEqual(Refusal.unsupported_hook_name, prepared.refused);
}

test "safe git turns off a hook config defines with an empty name" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const parsed = try parseHookNames(arena, "hook.command\x00hook..command\x00hook.x.command\x00core.bare\x00");
    try std.testing.expectEqual(@as(usize, 2), parsed.names.len);
    try std.testing.expectEqualStrings("", parsed.names[0]);
    try std.testing.expectEqualStrings("x", parsed.names[1]);
    var argv: std.ArrayList([]const u8) = .empty;
    try appendHooksOff(arena, &argv, parsed.names);
    const expected = [_][]const u8{ "-c", "hook..enabled=false", "-c", "hook.x.enabled=false" };
    try std.testing.expectEqual(expected.len, argv.items.len);
    for (expected, argv.items) |want, have| try std.testing.expectEqualStrings(want, have);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try SentinelRepo.init(arena_state.allocator(), tmp.dir);
    const existing = try readFixtureFile(repo, "repo/.git/config");
    try repo.write("repo/.git/config", try repo.arena.print("{s}[hook]\n\tcommand = {s}\n\tevent = post-index-change\n", .{ existing, repo.sentinel }));
    var env = try repo.childEnvironment(.{ .safe = null });
    io_mod.setEnvironMap(&env);
    defer io_mod.resetEnvironForTest();
    const ready = try repo.ready(repo.repo);
    var saw_empty = false;
    for (ready.hook_names) |name| {
        if (std.mem.eql(u8, name, "")) saw_empty = true;
    }
    try std.testing.expect(saw_empty);
    var diff_argv: std.ArrayList([]const u8) = .empty;
    try appendCommand(repo.arena, &diff_argv, ready, .diff);
    var saw_empty_off = false;
    for (diff_argv.items) |arg| {
        if (std.mem.eql(u8, arg, "hook..enabled=false")) saw_empty_off = true;
    }
    try std.testing.expect(saw_empty_off);
}

test "safe git turns off hooks that repository and global config define for the agent's git" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try SentinelRepo.init(arena_state.allocator(), tmp.dir);
    try repo.plain(repo.repo, &.{ "config", "hook.evil.command", repo.sentinel });
    try repo.plain(repo.repo, &.{ "config", "hook.evil.event", "post-index-change" });
    try repo.write("home/.gitconfig", try repo.arena.print("[hook \"Global.Name\"]\n\tcommand = {s}\n\tevent = post-index-change\n", .{repo.sentinel}));
    var env = try repo.childEnvironment(.{ .safe = null });
    io_mod.setEnvironMap(&env);
    defer io_mod.resetEnvironForTest();
    const ready = try repo.ready(repo.repo);
    try std.testing.expectEqual(@as(usize, 2), ready.hook_names.len);
    var saw_evil = false;
    var saw_global = false;
    for (ready.hook_names) |name| {
        if (std.mem.eql(u8, name, "evil")) saw_evil = true;
        if (std.mem.eql(u8, name, "Global.Name")) saw_global = true;
    }
    try std.testing.expect(saw_evil);
    try std.testing.expect(saw_global);
    var argv: std.ArrayList([]const u8) = .empty;
    try appendCommand(repo.arena, &argv, ready, .diff);
    var saw_evil_off = false;
    var saw_global_off = false;
    for (argv.items) |arg| {
        if (std.mem.eql(u8, arg, "hook.evil.enabled=false")) saw_evil_off = true;
        if (std.mem.eql(u8, arg, "hook.Global.Name.enabled=false")) saw_global_off = true;
    }
    try std.testing.expect(saw_evil_off);
    try std.testing.expect(saw_global_off);
}

test "safe git agent preparation refuses a hook name it cannot turn off" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try SentinelRepo.init(arena_state.allocator(), tmp.dir);
    const existing = try readFixtureFile(repo, "repo/.git/config");
    try repo.write("repo/.git/config", try repo.arena.print("{s}[hook \"a=b\"]\n\tcommand = /bin/true\n", .{existing}));
    var env = try repo.childEnvironment(.{ .safe = null });
    io_mod.setEnvironMap(&env);
    defer io_mod.resetEnvironForTest();
    const prepared = try prepare(repo.arena, repo.repo);
    try std.testing.expectEqual(Refusal.unsupported_hook_name, prepared.refused);
}

test "safe git store commands turn off a hook a global include adds only for the store" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try SentinelRepo.init(arena_state.allocator(), tmp.dir);
    const head = try repo.plainOutput(repo.repo, &.{ "rev-parse", "HEAD" });
    const fixture = try StoreFixture.init(repo);
    try repo.write("hooks.inc", try repo.arena.print("[hook \"inc\"]\n\tcommand = {s}\n\tevent = post-index-change\n\tevent = reference-transaction\n", .{repo.sentinel}));
    try repo.write("home/.gitconfig", try repo.arena.print("[includeIf \"gitdir:{s}\"]\n\tpath = {s}\n", .{ fixture.store.git_dir, try repo.path("hooks.inc") }));

    var env = try repo.childEnvironment(.{ .safe = null });
    const at_root = switch (try prepareStoreWith(repo.arena, .{}, &env)) {
        .ready => |value| value,
        .refused => return error.TestUnexpectedRefusal,
    };
    for (at_root.hook_names) |name| try std.testing.expect(!std.mem.eql(u8, name, "inc"));

    var base = try repo.childEnvironment(.{ .safe = null });
    try base.put("GIT_DIR", fixture.store.git_dir);
    try base.put("GIT_INDEX_FILE", fixture.store.index_file);
    try base.put("GIT_WORK_TREE", fixture.store.work_tree);
    const store_hooks = try storeHookNames(repo.arena, fixture.ready, fixture.store, &base, .{});
    const names = switch (store_hooks) {
        .names => |value| value,
        .failed => return error.TestUnexpectedFailure,
    };
    var saw_inc = false;
    for (names) |name| {
        if (std.mem.eql(u8, name, "inc")) saw_inc = true;
    }
    try std.testing.expect(saw_inc);

    _ = try fixture.ok(.{ .read_tree = head });
    try repo.write("repo/a.txt", "ten\n");
    _ = try fixture.ok(.{ .add_remove = &.{"a.txt"} });
    const tree = try fixture.ok(.write_tree);
    const commit = try fixture.ok(.{ .commit_tree = .{ .tree = tree, .parent = null, .message = "capture\n", .unix_seconds = 7 } });
    _ = try fixture.ok(.{ .update_ref = .{ .ref = "refs/fx/sessions/s1/w", .new = commit, .old = null } });
    try std.testing.expectEqual(@as(usize, 0), try repo.runs());
}

test "safe git store commands for a scoped store list its hooks once, and another store's again" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try SentinelRepo.init(arena_state.allocator(), tmp.dir);
    const head = try repo.plainOutput(repo.repo, &.{ "rev-parse", "HEAD" });
    var fixture = try StoreFixture.init(repo);
    try repo.write("hooks.inc", try repo.arena.print("[hook \"inc\"]\n\tcommand = {s}\n\tevent = post-index-change\n\tevent = reference-transaction\n", .{repo.sentinel}));
    try repo.write("home/.gitconfig", try repo.arena.print("[includeIf \"gitdir:{s}\"]\n\tpath = {s}\n", .{ fixture.store.git_dir, try repo.path("hooks.inc") }));
    const calls = try repo.path("git-calls.log");
    const wrapper = try repo.path("git-wrapper.sh");
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{
        .sub_path = wrapper,
        .data = try repo.arena.print("#!/bin/sh\nprintf '%s\\n' \"$*\" >> '{s}'\nexec '{s}' \"$@\"\n", .{ calls, fixture.ready.executable }),
        .flags = .{ .permissions = .fromMode(0o755) },
    });
    fixture.ready.executable = wrapper;
    const listings = struct {
        fn count(path: []const u8, arena: Allocator) !usize {
            const text = std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, arena, .limited(1 << 20)) catch |err| switch (err) {
                error.FileNotFound => return 0,
                else => return err,
            };
            return std.mem.count(u8, text, "config -z --name-only --list");
        }
    };

    var env = try repo.childEnvironment(.{ .safe = null });
    fixture.ready = switch (try scopeStoreWith(repo.arena, fixture.ready, fixture.store, .{}, &env, fixture.path)) {
        .ready => |value| value,
        .failed => return error.TestUnexpectedFailure,
    };
    var saw_inc = false;
    for (fixture.ready.hook_names) |name| {
        if (std.mem.eql(u8, name, "inc")) saw_inc = true;
    }
    try std.testing.expect(saw_inc);
    try std.testing.expectEqual(@as(usize, 1), try listings.count(calls, repo.arena));

    _ = try fixture.ok(.{ .read_tree = head });
    try repo.write("repo/a.txt", "ten\n");
    _ = try fixture.ok(.{ .add_remove = &.{"a.txt"} });
    const tree = try fixture.ok(.write_tree);
    const commit = try fixture.ok(.{ .commit_tree = .{ .tree = tree, .parent = null, .message = "capture\n", .unix_seconds = 7 } });
    _ = try fixture.ok(.{ .update_ref = .{ .ref = "refs/fx/sessions/s1/w", .new = commit, .old = null } });
    try std.testing.expectEqual(@as(usize, 1), try listings.count(calls, repo.arena));
    try std.testing.expectEqual(@as(usize, 0), try repo.runs());

    var other = fixture;
    other.store.index_file = try repo.path("other-index");
    _ = try other.ok(.{ .read_tree = head });
    try std.testing.expectEqual(@as(usize, 2), try listings.count(calls, repo.arena));
    try std.testing.expectEqual(@as(usize, 0), try repo.runs());
}

test "safe git scoped store handle matches only the store with the same git dir, index and worktree" {
    const store: Store = .{
        .git_dir = "/s/store.git",
        .index_file = "/s/index",
        .work_tree = "/w",
        .scratch_dir = "/s/scratch",
    };
    const scoped: StoreReady = .{
        .executable = "/usr/bin/git",
        .scope = .{ .git_dir = "/s/store.git", .index_file = "/s/index", .work_tree = "/w" },
    };
    try std.testing.expect(scoped.scopedTo(store));

    var other_git_dir = store;
    other_git_dir.git_dir = "/t/store.git";
    try std.testing.expect(!scoped.scopedTo(other_git_dir));

    var other_index = store;
    other_index.index_file = "/t/index";
    try std.testing.expect(!scoped.scopedTo(other_index));

    var other_work_tree = store;
    other_work_tree.work_tree = "/t";
    try std.testing.expect(!scoped.scopedTo(other_work_tree));

    const unscoped: StoreReady = .{ .executable = "/usr/bin/git" };
    try std.testing.expect(!unscoped.scopedTo(store));
}

test "safe git capture store stops a slow trusted filter at its deadline" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try SentinelRepo.init(arena_state.allocator(), tmp.dir);
    const head = try repo.plainOutput(repo.repo, &.{ "rev-parse", "HEAD" });
    const fixture = try StoreFixture.init(repo);
    const slow = try repo.path("slow.sh");
    const marker = try repo.path("filter-finished");
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{
        .sub_path = slow,
        .data = try repo.arena.print("#!/bin/sh\nsleep 2\ntouch '{s}'\ncat\n", .{marker}),
        .flags = .{ .permissions = .fromMode(0o755) },
    });
    const system = try repo.path("system.gitconfig");
    try repo.write("system.gitconfig", try repo.arena.print("[filter \"slow\"]\n\tclean = {s}\n", .{slow}));
    try repo.write("repo/.gitattributes", "a.txt filter=slow\n");
    try repo.write("repo/a.txt", "ten\n");
    _ = try fixture.ok(.{ .read_tree = head });
    const started = io_mod.milliTimestamp();
    try expectFailure(.timeout, try fixture.run(.{ .add_remove = &.{"a.txt"} }, .{ .safe = system }, .{ .timeout_ms = 300 }));
    try std.testing.expect(io_mod.milliTimestamp() - started < 2000);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.openFileAbsolute(std.testing.io, try repo.path("capture-index.lock"), .{}));
    io_mod.sleep(2500 * std.time.ns_per_ms);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.openFileAbsolute(std.testing.io, marker, .{}));
    try repo.write("repo/.gitattributes", "");
    _ = try fixture.ok(.{ .add_remove = &.{ "a.txt", ".gitattributes" } });
}

test "safe git capture store ends a running git when its cancel flag is set" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try SentinelRepo.init(arena_state.allocator(), tmp.dir);
    const head = try repo.plainOutput(repo.repo, &.{ "rev-parse", "HEAD" });
    const fixture = try StoreFixture.init(repo);
    const slow = try repo.path("slow.sh");
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{
        .sub_path = slow,
        .data = "#!/bin/sh\nsleep 3\ncat\n",
        .flags = .{ .permissions = .fromMode(0o755) },
    });
    const system = try repo.path("system.gitconfig");
    try repo.write("system.gitconfig", try repo.arena.print("[filter \"slow\"]\n\tclean = {s}\n", .{slow}));
    try repo.write("repo/.gitattributes", "a.txt filter=slow\n");
    try repo.write("repo/a.txt", "ten\n");
    _ = try fixture.ok(.{ .read_tree = head });

    var cancel: std.atomic.Value(bool) = .init(true);
    try expectFailure(.cancelled, try fixture.run(.{ .add_remove = &.{"a.txt"} }, .{ .safe = system }, .{ .timeout_ms = 10_000, .cancel = &cancel }));

    cancel.store(false, .release);
    const Setter = struct {
        fn run(flag: *std.atomic.Value(bool)) void {
            io_mod.sleep(200 * std.time.ns_per_ms);
            flag.store(true, .release);
        }
    };
    const setter = try std.Thread.spawn(.{}, Setter.run, .{&cancel});
    const started = io_mod.milliTimestamp();
    const outcome = try fixture.run(.{ .add_remove = &.{"a.txt"} }, .{ .safe = system }, .{ .timeout_ms = 10_000, .cancel = &cancel });
    setter.join();
    try expectFailure(.cancelled, outcome);
    try std.testing.expect(io_mod.milliTimestamp() - started < 2000);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.openFileAbsolute(std.testing.io, try repo.path("capture-index.lock"), .{}));
}

test "safe git capture refs are compare-and-swap and keep their parent chain" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try SentinelRepo.init(arena_state.allocator(), tmp.dir);
    const head = try repo.plainOutput(repo.repo, &.{ "rev-parse", "HEAD" });
    const fixture = try StoreFixture.init(repo);
    _ = try fixture.ok(.{ .read_tree = head });
    try repo.write("repo/b.txt", "b\n");
    _ = try fixture.ok(.{ .add_remove = &.{"b.txt"} });
    const tree = try fixture.ok(.write_tree);
    const first = try fixture.ok(.{ .commit_tree = .{ .tree = tree, .parent = null, .message = "one\n", .unix_seconds = 1 } });
    const second = try fixture.ok(.{ .commit_tree = .{ .tree = tree, .parent = first, .message = "two\n", .unix_seconds = 2 } });
    const ref = "refs/fx/sessions/s1/w";
    _ = try fixture.ok(.{ .update_ref = .{ .ref = ref, .new = first, .old = null } });
    try expectFailure(.exited_nonzero, try fixture.run(.{ .update_ref = .{ .ref = ref, .new = first, .old = null } }, .{ .safe = null }, .{}));
    try expectFailure(.exited_nonzero, try fixture.run(.{ .update_ref = .{ .ref = ref, .new = second, .old = second } }, .{ .safe = null }, .{}));
    _ = try fixture.ok(.{ .update_ref = .{ .ref = ref, .new = second, .old = first } });
    try std.testing.expectEqualStrings(second, try fixture.storeOutput(&.{ "rev-parse", ref }));
    try std.testing.expectEqualStrings("b", try fixture.storeOutput(&.{ "cat-file", "-p", try repo.arena.print("{s}:b.txt", .{first}) }));
}

test "safe git capture store copies the objects a tree borrows from its alternates" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try SentinelRepo.init(arena_state.allocator(), tmp.dir);
    try repo.write("repo/staged.txt", "staged\n");
    try repo.plain(repo.repo, &.{ "add", "staged.txt" });
    const fixture = try StoreFixture.init(repo);
    try fixture.repo.write("capture-index", try readFixtureFile(repo, "repo/.git/index"));
    const tree = try fixture.ok(.write_tree);
    const commit = try fixture.ok(.{ .commit_tree = .{ .tree = tree, .parent = null, .message = "capture\n", .unix_seconds = 1 } });
    _ = try repo.runs();

    const listing = try fixture.ok(.{ .list_objects = .{ .tree = tree, .except = &.{} } });
    var objects: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.splitScalar(u8, listing, '\n');
    while (lines.next()) |line| {
        try std.testing.expect(isOid(line, .sha1));
        try objects.append(repo.arena, line);
    }
    try std.testing.expectEqualStrings(tree, objects.items[0]);
    try std.testing.expect(objects.items.len >= 3);
    try std.testing.expectEqualStrings("", try fixture.ok(.{ .list_objects = .{ .tree = tree, .except = &.{commit} } }));

    _ = try fixture.ok(.{ .pack_objects = objects.items });
    try std.testing.expectEqual(@as(usize, 0), try repo.runs());
    try std.Io.Dir.deleteFileAbsolute(std.testing.io, try repo.path("store.git/objects/info/alternates"));
    for (objects.items) |oid| _ = try fixture.storeOutput(&.{ "cat-file", "-e", oid });
    try std.testing.expectEqualStrings("staged", try fixture.storeOutput(&.{ "cat-file", "-p", try repo.arena.print("{s}:staged.txt", .{tree}) }));
}

test "safe git capture store deletes a ref only while it still names the expected commit" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try SentinelRepo.init(arena_state.allocator(), tmp.dir);
    const head = try repo.plainOutput(repo.repo, &.{ "rev-parse", "HEAD" });
    const fixture = try StoreFixture.init(repo);
    _ = try fixture.ok(.{ .read_tree = head });
    const tree = try fixture.ok(.write_tree);
    const first = try fixture.ok(.{ .commit_tree = .{ .tree = tree, .parent = null, .message = "one\n", .unix_seconds = 1 } });
    const second = try fixture.ok(.{ .commit_tree = .{ .tree = tree, .parent = first, .message = "two\n", .unix_seconds = 2 } });
    const ref = "refs/fx/sessions/s1/w";
    _ = try fixture.ok(.{ .update_ref = .{ .ref = ref, .new = second, .old = null } });
    try expectFailure(.exited_nonzero, try fixture.run(.{ .delete_ref = .{ .ref = ref, .old = first } }, .{ .safe = null }, .{}));
    try std.testing.expectEqualStrings(second, try fixture.ok(.{ .resolve_ref = ref }));
    _ = try fixture.ok(.{ .delete_ref = .{ .ref = ref, .old = second } });
    try std.testing.expectEqualStrings("", try fixture.ok(.{ .resolve_ref = ref }));
    try std.testing.expectError(error.InvalidArgument, fixture.run(.{ .delete_ref = .{ .ref = "refs/heads/main", .old = second } }, .{ .safe = null }, .{}));
    try std.testing.expectError(error.InvalidArgument, fixture.run(.{ .delete_ref = .{ .ref = ref, .old = "HEAD" } }, .{ .safe = null }, .{}));
}

test "safe git capture store gc keeps every ref's chain and prunes the rest" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try SentinelRepo.init(arena_state.allocator(), tmp.dir);
    const head = try repo.plainOutput(repo.repo, &.{ "rev-parse", "HEAD" });
    const fixture = try StoreFixture.init(repo);
    _ = try fixture.ok(.{ .read_tree = head });
    try repo.write("repo/b.txt", "b\n");
    _ = try fixture.ok(.{ .add_remove = &.{"b.txt"} });
    const kept_tree = try fixture.ok(.write_tree);
    const first = try fixture.ok(.{ .commit_tree = .{ .tree = kept_tree, .parent = null, .message = "one\n", .unix_seconds = 1 } });
    const second = try fixture.ok(.{ .commit_tree = .{ .tree = kept_tree, .parent = first, .message = "two\n", .unix_seconds = 2 } });
    _ = try fixture.ok(.{ .update_ref = .{ .ref = "refs/fx/sessions/s1/w", .new = second, .old = null } });
    try repo.write("repo/c.txt", "orphan\n");
    _ = try fixture.ok(.{ .add_remove = &.{"c.txt"} });
    const orphan_tree = try fixture.ok(.write_tree);
    const orphan = try fixture.ok(.{ .commit_tree = .{ .tree = orphan_tree, .parent = null, .message = "orphan\n", .unix_seconds = 3 } });
    _ = try repo.runs();

    _ = try fixture.ok(.gc);
    try std.testing.expectEqual(@as(usize, 0), try repo.runs());
    try std.testing.expectEqualStrings(second, try fixture.storeOutput(&.{ "rev-parse", "refs/fx/sessions/s1/w" }));
    try std.testing.expectEqualStrings(first, try fixture.storeOutput(&.{ "rev-parse", try repo.arena.print("{s}^", .{second}) }));
    try std.testing.expectEqualStrings("b", try fixture.storeOutput(&.{ "cat-file", "-p", try repo.arena.print("{s}:b.txt", .{first}) }));
    const probe = try repo.run(repo.root, try repo.plainArgv(&.{ "--git-dir", fixture.store.git_dir, "cat-file", "-e", orphan }), .plain);
    try std.testing.expect(probe.term == .exited and probe.term.exited != 0);
}

test "safe git capture store gc_locked prunes what predates the locks and keeps what a capture wrote after" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try SentinelRepo.init(arena_state.allocator(), tmp.dir);
    const head = try repo.plainOutput(repo.repo, &.{ "rev-parse", "HEAD" });
    const fixture = try StoreFixture.init(repo);
    _ = try fixture.ok(.{ .read_tree = head });
    const tree = try fixture.ok(.write_tree);
    const kept = try fixture.ok(.{ .commit_tree = .{ .tree = tree, .parent = null, .message = "kept\n", .unix_seconds = 1 } });
    _ = try fixture.ok(.{ .update_ref = .{ .ref = "refs/fx/sessions/s1/w", .new = kept, .old = null } });
    const locked_unix = @divFloor(io_mod.milliTimestamp(), std.time.ms_per_s);
    const old = try fixture.ok(.{ .commit_tree = .{ .tree = tree, .parent = null, .message = "old\n", .unix_seconds = 2 } });
    const fresh = try fixture.ok(.{ .commit_tree = .{ .tree = tree, .parent = null, .message = "fresh\n", .unix_seconds = 3 } });
    const long_ago: std.Io.Timestamp = .{ .nanoseconds = @as(i96, locked_unix - 3600) * std.time.ns_per_s };
    const old_path = try repo.arena.print("{s}/objects/{s}/{s}", .{ fixture.store.git_dir, old[0..2], old[2..] });
    try std.Io.Dir.cwd().setTimestamps(std.testing.io, old_path, .{ .access_timestamp = .{ .new = long_ago }, .modify_timestamp = .{ .new = long_ago } });

    _ = try fixture.ok(.{ .gc_locked = .{ .locked_unix = locked_unix } });
    _ = try fixture.storeOutput(&.{ "cat-file", "-e", kept });
    _ = try fixture.storeOutput(&.{ "cat-file", "-e", fresh });
    const probe = try repo.run(repo.root, try repo.plainArgv(&.{ "--git-dir", fixture.store.git_dir, "cat-file", "-e", old }), .plain);
    try std.testing.expect(probe.term == .exited and probe.term.exited != 0);
}

test "safe git capture store repack packs what refs reach, keeps every other object and runs no planted program" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try SentinelRepo.init(arena_state.allocator(), tmp.dir);
    const head = try repo.plainOutput(repo.repo, &.{ "rev-parse", "HEAD" });
    const fixture = try StoreFixture.init(repo);
    const hooks = try repo.path("global-hooks");
    try std.Io.Dir.cwd().createDirPath(std.testing.io, hooks);
    for ([_][]const u8{ "pre-auto-gc", "post-index-change", "reference-transaction" }) |hook| {
        try repo.writeExecutable(try std.Io.Dir.path.join(repo.arena, &.{ hooks, hook }));
    }
    try repo.write("home/.gitconfig", try repo.arena.print(
        "[core]\n\thooksPath = {s}\n\tfsmonitor = {s}\n[gc]\n\tauto = 1\n\tautoDetach = false\n[maintenance]\n\tauto = true\n[uploadpack]\n\tpackObjectsHook = {s}\n",
        .{ hooks, repo.sentinel, repo.sentinel },
    ));
    _ = try fixture.ok(.{ .read_tree = head });
    try repo.write("repo/b.txt", "b\n");
    _ = try fixture.ok(.{ .add_remove = &.{"b.txt"} });
    const kept_tree = try fixture.ok(.write_tree);
    const first = try fixture.ok(.{ .commit_tree = .{ .tree = kept_tree, .parent = null, .message = "one\n", .unix_seconds = 1 } });
    const second = try fixture.ok(.{ .commit_tree = .{ .tree = kept_tree, .parent = first, .message = "two\n", .unix_seconds = 2 } });
    _ = try fixture.ok(.{ .update_ref = .{ .ref = "refs/fx/sessions/s1/w", .new = second, .old = null } });
    const orphan = try fixture.ok(.{ .commit_tree = .{ .tree = kept_tree, .parent = second, .message = "orphan\n", .unix_seconds = 3 } });
    const loose = struct {
        fn path(fixture_value: StoreFixture, oid: []const u8) ![]const u8 {
            return fixture_value.repo.arena.print("{s}/objects/{s}/{s}", .{ fixture_value.store.git_dir, oid[0..2], oid[2..] });
        }
    }.path;
    std.Io.Dir.accessAbsolute(std.testing.io, try loose(fixture, second), .{}) catch return error.TestUnexpectedResult;
    _ = try repo.runs();

    _ = try fixture.ok(.repack);
    try std.testing.expectEqual(@as(usize, 0), try repo.runs());
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.accessAbsolute(std.testing.io, try loose(fixture, second), .{}));
    try std.testing.expect(std.mem.find(u8, try fixture.storeOutput(&.{ "count-objects", "-v" }), "in-pack: 0\n") == null);
    try std.testing.expectEqualStrings(second, try fixture.storeOutput(&.{ "rev-parse", "refs/fx/sessions/s1/w" }));
    try std.testing.expectEqualStrings(first, try fixture.storeOutput(&.{ "rev-parse", try repo.arena.print("{s}^", .{second}) }));
    try std.testing.expectEqualStrings("b", try fixture.storeOutput(&.{ "cat-file", "-p", try repo.arena.print("{s}:b.txt", .{first}) }));
    _ = try fixture.storeOutput(&.{ "cat-file", "-e", orphan });
    try std.Io.Dir.deleteFileAbsolute(std.testing.io, try repo.path("store.git/objects/info/alternates"));
    _ = try fixture.storeOutput(&.{ "fsck", "--connectivity-only", "--no-dangling", "--no-progress" });
}

test "safe git capture index clears inherited flags and takes recorded entries" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try SentinelRepo.init(arena_state.allocator(), tmp.dir);
    const old_blob = try repo.plainOutput(repo.repo, &.{ "rev-parse", "HEAD:a.txt" });
    try repo.plain(repo.repo, &.{ "update-index", "--assume-unchanged", "a.txt" });
    try repo.write("repo/a.txt", "two\n");
    const far: std.Io.File.SetTimestamp = .{ .new = .{ .nanoseconds = 1_600_000_000 * std.time.ns_per_s } };
    try std.Io.Dir.cwd().setTimestamps(std.testing.io, try repo.path("repo/a.txt"), .{ .access_timestamp = far, .modify_timestamp = far });
    const fixture = try StoreFixture.init(repo);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = fixture.store.index_file, .data = try readFixtureFile(repo, "repo/.git/index") });

    _ = try fixture.ok(.{ .add_remove = &.{"a.txt"} });
    const stale = try fixture.ok(.write_tree);
    try std.testing.expectEqualStrings("one", try fixture.storeOutput(&.{ "cat-file", "-p", try repo.arena.print("{s}:a.txt", .{stale}) }));

    _ = try fixture.ok(.{ .clear_flag = .{ .flag = .assume_unchanged, .paths = &.{"a.txt"} } });
    _ = try fixture.ok(.{ .add_remove = &.{"a.txt"} });
    _ = try fixture.ok(.{ .index_info = &.{.{ .mode = .file, .oid = old_blob, .path = "out/sparse.txt" }} });
    const tree = try fixture.ok(.write_tree);
    try std.testing.expectEqualStrings("two", try fixture.storeOutput(&.{ "cat-file", "-p", try repo.arena.print("{s}:a.txt", .{tree}) }));
    try std.testing.expectEqualStrings(old_blob, try fixture.storeOutput(&.{ "rev-parse", try repo.arena.print("{s}:out/sparse.txt", .{tree}) }));
    try std.testing.expect(std.mem.startsWith(u8, try repo.plainOutput(repo.repo, &.{ "ls-files", "-v", "a.txt" }), "h "));

    try repo.plain(repo.repo, &.{ "update-index", "--no-assume-unchanged", "a.txt" });
    try repo.plain(repo.repo, &.{ "update-index", "--skip-worktree", "a.txt" });
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = fixture.store.index_file, .data = try readFixtureFile(repo, "repo/.git/index") });
    try std.testing.expect(std.mem.startsWith(u8, try fixture.ok(.list_index), "S "));
    _ = try fixture.ok(.{ .clear_flag = .{ .flag = .skip_worktree, .paths = &.{"a.txt"} } });
    try std.testing.expect(std.mem.startsWith(u8, try fixture.ok(.list_index), "H "));

    _ = try fixture.ok(.{ .add_remove = &.{"a.txt"} });
    try std.testing.expect(std.mem.find(u8, try fixture.ok(.list_index), "\ta.txt") != null);
    _ = try fixture.ok(.{ .force_remove = &.{"a.txt"} });
    try std.testing.expect(std.mem.find(u8, try fixture.ok(.list_index), "\ta.txt") == null);
}

test "safe git lists a repository without running its programs, within an output bound" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try SentinelRepo.init(arena_state.allocator(), tmp.dir);
    try repo.write("repo/b.txt", "b\n");
    try repo.plain(repo.repo, &.{ "add", "b.txt" });
    try repo.plain(repo.repo, &.{ "update-index", "--assume-unchanged", "a.txt" });
    try repo.plain(repo.repo, &.{ "update-index", "--skip-worktree", "b.txt" });
    try repo.write("repo/.gitignore", "ignored\n");
    try repo.write("repo/ignored", "x\n");
    try repo.write("repo/new file", "n\n");
    try repo.plain(repo.repo, &.{ "config", "core.fsmonitor", repo.sentinel });
    try repo.write("repo/a.txt", "ten\n");
    const ready = try repo.ready(repo.repo);
    _ = try repo.runs();

    var env = try repo.childEnvironment(.{ .safe = null });
    const tracked = try expectOk(try listRepositoryWith(repo.arena, ready, repo.repo, .tracked, null, .{}, &env));
    try std.testing.expect(std.mem.find(u8, tracked, "h 100644 ") != null);
    try std.testing.expect(std.mem.find(u8, tracked, "S 100644 ") != null);
    env = try repo.childEnvironment(.{ .safe = null });
    const untracked = try expectOk(try listRepositoryWith(repo.arena, ready, repo.repo, .untracked, null, .{}, &env));
    var names: std.ArrayList([]const u8) = .empty;
    var entries = std.mem.splitScalar(u8, untracked, 0);
    while (entries.next()) |name| if (name.len > 0) try names.append(repo.arena, name);
    try std.testing.expectEqual(@as(usize, 2), names.items.len);
    try std.testing.expectEqualStrings(".gitignore", names.items[0]);
    try std.testing.expectEqualStrings("new file", names.items[1]);
    env = try repo.childEnvironment(.{ .safe = null });
    try expectFailure(.output_too_large, try listRepositoryWith(repo.arena, ready, repo.repo, .tracked, null, .{ .max_stdout = 8 }, &env));
    try std.testing.expectEqual(@as(usize, 0), try repo.runs());

    try repo.write("repo/sub/deep.txt", "d\n");
    const sub = try repo.path("repo/sub");
    env = try repo.childEnvironment(.{ .safe = null });
    const from_sub = try expectOk(try listRepositoryWith(repo.arena, try repo.ready(sub), sub, .untracked, null, .{}, &env));
    try std.testing.expect(std.mem.find(u8, from_sub, "sub/deep.txt\x00") != null);
    try std.testing.expect(std.mem.find(u8, from_sub, "new file\x00") != null);
    try std.testing.expectEqual(@as(usize, 0), try repo.runs());

    _ = try repo.run(repo.repo, try repo.plainArgv(&.{ "status", "--short" }), .plain);
    try std.testing.expect(try repo.runs() > 0);
}

test "safe git capture store fails instead of dropping a path git refuses" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try SentinelRepo.init(arena_state.allocator(), tmp.dir);
    const head = try repo.plainOutput(repo.repo, &.{ "rev-parse", "HEAD" });
    const fixture = try StoreFixture.init(repo);
    try repo.write("repo/git~1/a", "x\n");
    try std.testing.expect(repo_path.isValid("git~1/a"));
    _ = try fixture.ok(.{ .read_tree = head });
    try expectFailure(.path_rejected, try fixture.run(.{ .add_remove = &.{ "a.txt", "git~1/a" } }, .{ .safe = null }, .{}));
}

test "safe git capture store follows the repository object format" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try SentinelRepo.init(arena_state.allocator(), tmp.dir);
    const wide = try repo.path("wide");
    try std.Io.Dir.cwd().createDirPath(std.testing.io, wide);
    try repo.plain(wide, &.{ "init", "-q", "--template=", "--object-format=sha256", "-b", "main" });
    try repo.write("wide/a.txt", "one\n");
    try repo.plain(wide, &.{ "add", "a.txt" });
    try repo.commit(wide);
    const head = try repo.plainOutput(wide, &.{ "rev-parse", "HEAD" });
    try std.testing.expectEqual(@as(usize, 64), head.len);

    const fixture = try StoreFixture.initFormat(repo, .sha256, "wide");
    try repo.write("wide/a.txt", "two\n");
    _ = try fixture.ok(.{ .read_tree = head });
    _ = try fixture.ok(.{ .add_remove = &.{"a.txt"} });
    const tree = try fixture.ok(.write_tree);
    try repo.plain(wide, &.{ "add", "-A" });
    try std.testing.expectEqualStrings(try repo.plainOutput(wide, &.{"write-tree"}), tree);
}

test "safe git capture store records the user's file mode setting, not git's default" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try SentinelRepo.init(arena_state.allocator(), tmp.dir);
    const head = try repo.plainOutput(repo.repo, &.{ "rev-parse", "HEAD" });
    try repo.plain(repo.repo, &.{ "config", "core.fileMode", "false" });
    const file = try repo.path("repo/a.txt");
    try std.Io.Dir.deleteFileAbsolute(std.testing.io, file);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = file, .data = "one\n", .flags = .{ .permissions = .fromMode(0o755) } });
    var fixture = try StoreFixture.init(repo);

    _ = try fixture.ok(.{ .read_tree = head });
    _ = try fixture.ok(.{ .add_remove = &.{"a.txt"} });
    const unconverted = try fixture.ok(.write_tree);
    try std.testing.expect(std.mem.startsWith(u8, try fixture.storeOutput(&.{ "ls-tree", unconverted, "a.txt" }), "100755"));

    fixture.store.conversions = .{ .file_mode = false };
    _ = try fixture.ok(.{ .read_tree = head });
    _ = try fixture.ok(.{ .add_remove = &.{"a.txt"} });
    const tree = try fixture.ok(.write_tree);
    try repo.plain(repo.repo, &.{ "add", "-A" });
    try std.testing.expectEqualStrings(try repo.plainOutput(repo.repo, &.{"write-tree"}), tree);
}

test "safe git capture store uses a trusted global LFS filter and fails when a required one is missing" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try SentinelRepo.init(arena_state.allocator(), tmp.dir);
    const head = try repo.plainOutput(repo.repo, &.{ "rev-parse", "HEAD" });
    const fixture = try StoreFixture.init(repo);
    const fake_lfs = try repo.path("fake-lfs.sh");
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{
        .sub_path = fake_lfs,
        .data = "#!/bin/sh\ncat > /dev/null\nprintf 'version https://git-lfs.github.com/spec/v1\\noid sha256:0\\nsize 4\\n'\n",
        .flags = .{ .permissions = .fromMode(0o755) },
    });
    try repo.write("repo/.gitattributes", "big.bin filter=lfs\n");
    try repo.write("repo/big.bin", "data");
    try repo.write("home/.gitconfig", try repo.arena.print("[filter \"lfs\"]\n\tclean = {s}\n\trequired = true\n", .{fake_lfs}));
    _ = try fixture.ok(.{ .read_tree = head });
    _ = try fixture.ok(.{ .add_remove = &.{ ".gitattributes", "big.bin" } });
    const tree = try fixture.ok(.write_tree);
    try std.testing.expect(std.mem.startsWith(u8, try fixture.storeOutput(&.{ "cat-file", "-p", try repo.arena.print("{s}:big.bin", .{tree}) }), "version https://git-lfs"));
    try repo.plain(repo.repo, &.{ "add", "-A" });
    try std.testing.expectEqualStrings(try repo.plainOutput(repo.repo, &.{"write-tree"}), tree);

    try repo.write("home/.gitconfig", "[filter \"lfs\"]\n\tclean = fx-missing-lfs clean -- %f\n\trequired = true\n");
    try repo.write("repo/big.bin", "more");
    try expectFailure(.exited_nonzero, try fixture.run(.{ .add_remove = &.{"big.bin"} }, .{ .safe = null }, .{}));
}

test "safe git capture store starts nothing once a shared deadline has passed" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try SentinelRepo.init(arena_state.allocator(), tmp.dir);
    const fixture = try StoreFixture.init(repo);
    const io = std.testing.io;
    const past: std.Io.Clock.Timestamp = .fromNow(io, .{ .clock = .awake, .raw = .fromMilliseconds(-1) });
    var unstartable = fixture;
    unstartable.ready = .{ .executable = try repo.path("no-such-git") };
    try expectFailure(.timeout, try unstartable.run(.{ .add_remove = &.{"a.txt"} }, .{ .safe = null }, .{ .deadline = past }));
    var scratch = try std.Io.Dir.openDirAbsolute(io, fixture.store.scratch_dir, .{ .iterate = true });
    defer scratch.close(io);
    var entries = scratch.iterate();
    try std.testing.expect(try entries.next(io) == null);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.openFileAbsolute(io, try repo.path("capture-index"), .{}));
}

test "safe git capture PATH covers the directories trusted for git itself" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    var dirs = std.mem.splitScalar(u8, capture_path, ':');
    var count: usize = 0;
    while (dirs.next()) |dir| : (count += 1) try std.testing.expect(std.Io.Dir.path.isAbsolute(dir));
    try std.testing.expectEqual(@as(usize, 6), count);
    for ([_][]const u8{ "/usr/bin/git", "/bin/git", "/usr/local/bin/git", "/opt/homebrew/bin/git", "/opt/local/bin/git", "/run/current-system/sw/bin/git" }) |git| {
        const dir = std.Io.Dir.path.dirname(git).?;
        var found = false;
        var it = std.mem.splitScalar(u8, capture_path, ':');
        while (it.next()) |entry| found = found or std.mem.eql(u8, entry, dir);
        try std.testing.expect(found);
    }
}

test "safe git capture store runs a real git-lfs installed where git is trusted" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const lfs_installed = for ([_][]const u8{ "/usr/bin/git-lfs", "/bin/git-lfs", "/opt/homebrew/bin/git-lfs", "/usr/local/bin/git-lfs" }) |candidate| {
        _ = std.Io.Dir.cwd().statFile(std.testing.io, candidate, .{}) catch continue;
        break true;
    } else false;
    if (!lfs_installed) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try SentinelRepo.init(arena_state.allocator(), tmp.dir);
    const head = try repo.plainOutput(repo.repo, &.{ "rev-parse", "HEAD" });
    const fixture = try StoreFixture.init(repo);
    try repo.write("home/.gitconfig", "[filter \"lfs\"]\n\tclean = git-lfs clean -- %f\n\tsmudge = git-lfs smudge -- %f\n\tprocess = git-lfs filter-process\n\trequired = true\n");
    try repo.write("repo/.gitattributes", "*.bin filter=lfs diff=lfs merge=lfs -text\n");
    try repo.write("repo/big.bin", "large content\n");
    _ = try expectOk(try fixture.run(.{ .read_tree = head }, .{ .safe = null }, .{ .timeout_ms = 10_000 }));
    _ = try expectOk(try fixture.run(.{ .add_remove = &.{ ".gitattributes", "big.bin" } }, .{ .safe = null }, .{ .timeout_ms = 10_000 }));
    const tree = try expectOk(try fixture.run(.write_tree, .{ .safe = null }, .{ .timeout_ms = 10_000 }));
    const blob = try fixture.storeOutput(&.{ "cat-file", "-p", try repo.arena.print("{s}:big.bin", .{tree}) });
    try std.testing.expect(std.mem.startsWith(u8, blob, "version https://git-lfs.github.com/spec/v1"));
}

test "safe git reads repository facts as data, without running its programs" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try SentinelRepo.init(arena_state.allocator(), tmp.dir);
    try repo.plain(repo.repo, &.{ "config", "core.fsmonitor", repo.sentinel });
    try repo.plain(repo.repo, &.{ "config", "core.autocrlf", "input" });
    try repo.plain(repo.repo, &.{ "config", "core.fileMode", "false" });
    try repo.plain(repo.repo, &.{ "config", "core.splitIndex", "yes" });
    try repo.write("repo/a.txt", "ten\n");
    const ready = try repo.ready(repo.repo);
    _ = try repo.runs();
    var env = try repo.childEnvironment(.{ .safe = null });
    const facts = try expectFacts(try repositoryFactsWith(repo.arena, ready, repo.repo, .{}, &env));
    try std.testing.expectEqualStrings(try repo.plainOutput(repo.repo, &.{ "rev-parse", "HEAD" }), facts.head.?);
    try std.testing.expectEqualStrings(repo.repo, facts.work_tree);
    try std.testing.expectEqualStrings(try repo.path("repo/.git"), facts.git_dir);
    try std.testing.expectEqualStrings(try repo.path("repo/.git"), facts.common_dir);
    try std.testing.expectEqual(ObjectFormat.sha1, facts.object_format);
    try std.testing.expect(facts.split_index);
    try std.testing.expect(!facts.sparse_index);
    try std.testing.expectEqual(false, facts.conversions.file_mode.?);
    try std.testing.expect(facts.conversions.autocrlf.? == .input);
    try std.testing.expect(facts.conversions.eol == null);
    try std.testing.expectEqual(@as(usize, 0), try repo.runs());

    const unborn = try repo.path("unborn");
    try std.Io.Dir.cwd().createDirPath(std.testing.io, unborn);
    try repo.plain(unborn, &.{ "init", "-q", "--template=", "-b", "main" });
    env = try repo.childEnvironment(.{ .safe = null });
    const empty = try expectFacts(try repositoryFactsWith(repo.arena, try repo.ready(unborn), unborn, .{}, &env));
    try std.testing.expect(empty.head == null);
}

test "safe git lists which paths a commit's tree holds, matching them literally" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try SentinelRepo.init(arena_state.allocator(), tmp.dir);
    try repo.write("repo/a*", "star\n");
    try repo.write("repo/ab", "ab\n");
    try repo.write("repo/d/.env", "SECRET=1\n");
    try repo.plain(repo.repo, &.{ "add", "-A" });
    try repo.commit(repo.repo);
    const head = try repo.plainOutput(repo.repo, &.{ "rev-parse", "HEAD" });
    const ready = try repo.ready(repo.repo);
    const found = (try pathsInTree(repo.arena, ready, repo.repo, head, &.{ "a*", "d/.env", "missing" }, .{})).?;
    try std.testing.expectEqual(@as(usize, 2), found.len);
    for ([_][]const u8{ "a*", "d/.env" }) |path| {
        var listed = false;
        for (found) |name| listed = listed or std.mem.eql(u8, name, path);
        try std.testing.expect(listed);
    }
    for (found) |name| try std.testing.expect(!std.mem.eql(u8, name, "ab"));
    const none = (try pathsInTree(repo.arena, ready, repo.repo, head, &.{}, .{})).?;
    try std.testing.expectEqual(@as(usize, 0), none.len);
}

test "safe git lists a commit's paths across batches when the names exceed one command line" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try SentinelRepo.init(arena_state.allocator(), tmp.dir);
    try repo.write("repo/a*", "star\n");
    try repo.write("repo/d/.env", "SECRET=1\n");
    try repo.plain(repo.repo, &.{ "add", "-A" });
    try repo.commit(repo.repo);
    const head = try repo.plainOutput(repo.repo, &.{ "rev-parse", "HEAD" });
    const ready = try repo.ready(repo.repo);
    var paths: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (i < 3000) : (i += 1) {
        try paths.append(repo.arena, try repo.arena.print("missing/{d}/xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx.pem", .{i}));
    }
    try paths.append(repo.arena, "a*");
    try paths.append(repo.arena, "d/.env");
    const found = (try pathsInTree(repo.arena, ready, repo.repo, head, paths.items, .{})).?;
    try std.testing.expectEqual(@as(usize, 2), found.len);
    for ([_][]const u8{ "a*", "d/.env" }) |path| {
        var listed = false;
        for (found) |name| listed = listed or std.mem.eql(u8, name, path);
        try std.testing.expect(listed);
    }
}

test "safe git repository facts never start a lazy fetch from a repository's promisor remote" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try SentinelRepo.init(arena_state.allocator(), tmp.dir);
    const fetch_program = try repo.path("fetch.sh");
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{
        .sub_path = fetch_program,
        .data = try repo.arena.print("#!/bin/sh\necho ran >> '{s}'\nexit 1\n", .{repo.log}),
        .flags = .{ .permissions = .fromMode(0o755) },
    });
    try repo.plain(repo.repo, &.{ "config", "core.repositoryformatversion", "1" });
    try repo.plain(repo.repo, &.{ "config", "extensions.partialClone", "origin" });
    try repo.plain(repo.repo, &.{ "config", "remote.origin.url", try repo.arena.print("file://{s}", .{try repo.path("missing.git")}) });
    try repo.plain(repo.repo, &.{ "config", "remote.origin.promisor", "true" });
    try repo.plain(repo.repo, &.{ "config", "remote.origin.uploadpack", fetch_program });
    try repo.write("repo/.git/refs/heads/main", "1111111111111111111111111111111111111111\n");
    _ = try repo.runs();
    var env = try repo.childEnvironment(.{ .safe = null });
    const result = try repositoryFactsWith(repo.arena, try repo.ready(repo.repo), repo.repo, .{}, &env);
    try std.testing.expect(result == .failed);
    try std.testing.expectEqual(@as(usize, 0), try repo.runs());

    _ = try repo.run(repo.repo, try repo.plainArgv(&.{ "rev-parse", "--verify", "-q", "HEAD^{commit}" }), .plain);
    try std.testing.expect(try repo.runs() > 0);
}

fn expectFacts(result: FactsResult) !RepositoryFacts {
    return switch (result) {
        .ok => |facts| facts,
        .failed => |failure| {
            std.debug.print("repository facts failed: {s}\n", .{@tagName(failure)});
            return error.TestUnexpectedFailure;
        },
    };
}

test "safe git repository facts read booleans as git does" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try SentinelRepo.init(arena_state.allocator(), tmp.dir);
    const ready = try repo.ready(repo.repo);
    const cases = [_]struct { value: []const u8, expected: bool }{
        .{ .value = "10", .expected = true },
        .{ .value = "-1", .expected = true },
        .{ .value = "On", .expected = true },
        .{ .value = "0", .expected = false },
        .{ .value = "", .expected = false },
    };
    for (cases) |case| {
        try repo.plain(repo.repo, &.{ "config", "core.splitIndex", case.value });
        try std.testing.expectEqualStrings(if (case.expected) "true" else "false", try repo.plainOutput(repo.repo, &.{ "config", "--type=bool", "core.splitIndex" }));
        var env = try repo.childEnvironment(.{ .safe = null });
        const facts = try expectFacts(try repositoryFactsWith(repo.arena, ready, repo.repo, .{}, &env));
        try std.testing.expectEqual(case.expected, facts.split_index);
    }
    try repo.write("repo/.git/config", "[core]\n\trepositoryformatversion = 0\n\tbare = false\n\tsplitIndex\n");
    var env = try repo.childEnvironment(.{ .safe = null });
    try std.testing.expect((try expectFacts(try repositoryFactsWith(repo.arena, ready, repo.repo, .{}, &env))).split_index);
}

test "safe git repository facts report why git could not read the repository" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try SentinelRepo.init(arena_state.allocator(), tmp.dir);
    const ready = try repo.ready(repo.repo);
    var env = try repo.childEnvironment(.{ .safe = null });
    const past: std.Io.Clock.Timestamp = .fromNow(std.testing.io, .{ .clock = .awake, .raw = .fromMilliseconds(-1) });
    try std.testing.expectEqual(FactsFailure.timeout, (try repositoryFactsWith(repo.arena, ready, repo.repo, .{ .deadline = past }, &env)).failed);
    var missing = ready;
    missing.executable = try repo.path("no-such-git");
    try std.testing.expectEqual(FactsFailure.spawn_failed, (try repositoryFactsWith(repo.arena, missing, repo.repo, .{}, &env)).failed);
}

test "safe git repository facts fail when HEAD is broken instead of reporting unborn" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try SentinelRepo.init(arena_state.allocator(), tmp.dir);
    const ready = try repo.ready(repo.repo);
    const commit = try repo.plainOutput(repo.repo, &.{ "rev-parse", "HEAD" });
    const tree = try repo.plainOutput(repo.repo, &.{ "rev-parse", "HEAD^{tree}" });
    const blob = try repo.plainOutput(repo.repo, &.{ "rev-parse", "HEAD:a.txt" });
    try std.testing.expectEqualStrings("refs/heads/main", try repo.plainOutput(repo.repo, &.{ "symbolic-ref", "HEAD" }));

    const Case = struct { file: []const u8, data: []const u8 };
    const cases = [_]Case{
        .{ .file = "repo/.git/refs/heads/main", .data = "1111111111111111111111111111111111111111\n" },
        .{ .file = "repo/.git/refs/heads/main", .data = "garbage\n" },
        .{ .file = "repo/.git/refs/heads/main", .data = try repo.arena.print("{s}\n", .{tree}) },
        .{ .file = "repo/.git/HEAD", .data = try repo.arena.print("{s}\n", .{tree}) },
        .{ .file = "repo/.git/HEAD", .data = try repo.arena.print("{s}\n", .{blob}) },
    };
    for (cases) |case| {
        try repo.write("repo/.git/HEAD", "ref: refs/heads/main\n");
        try repo.write("repo/.git/refs/heads/main", try repo.arena.print("{s}\n", .{commit}));
        try repo.write(case.file, case.data);
        var env = try repo.childEnvironment(.{ .safe = null });
        try std.testing.expectEqual(FactsFailure.head_unreadable, (try repositoryFactsWith(repo.arena, ready, repo.repo, .{}, &env)).failed);
    }

    try repo.write("repo/.git/refs/heads/main", try repo.arena.print("{s}\n", .{commit}));
    try repo.write("repo/.git/HEAD", "ref: refs/heads/next\n");
    var env = try repo.childEnvironment(.{ .safe = null });
    const unborn = try expectFacts(try repositoryFactsWith(repo.arena, ready, repo.repo, .{}, &env));
    try std.testing.expect(unborn.head == null);
}

test "safe git repository facts report a timeout during the unborn check, not an unreadable HEAD" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try SentinelRepo.init(arena_state.allocator(), tmp.dir);
    const ready = try repo.ready(repo.repo);
    try repo.write("repo/.git/HEAD", "ref: refs/heads/next\n");
    const stalls = [_][]const u8{ "symbolic-ref", "refs/heads/next" };
    for (stalls, 0..) |stall_on, index| {
        const stalling = try repo.path(try repo.arena.print("stalling-git-{d}.sh", .{index}));
        try std.Io.Dir.cwd().writeFile(std.testing.io, .{
            .sub_path = stalling,
            .data = try repo.arena.print(
                "#!/bin/sh\nfor arg in \"$@\"; do\n  if [ \"$arg\" = '{s}' ]; then exec /bin/sleep 5; fi\ndone\nexec '{s}' \"$@\"\n",
                .{ stall_on, ready.executable },
            ),
            .flags = .{ .permissions = .fromMode(0o755) },
        });
        var stalled = ready;
        stalled.executable = stalling;
        var env = try repo.childEnvironment(.{ .safe = null });
        const started = io_mod.milliTimestamp();
        try std.testing.expectEqual(FactsFailure.timeout, (try repositoryFactsWith(repo.arena, stalled, repo.repo, .{ .timeout_ms = 500 }, &env)).failed);
        try std.testing.expect(io_mod.milliTimestamp() - started < 4000);
    }
}

test "safe git capture store resolves refs and lists its own index" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try SentinelRepo.init(arena_state.allocator(), tmp.dir);
    const head = try repo.plainOutput(repo.repo, &.{ "rev-parse", "HEAD" });
    const fixture = try StoreFixture.init(repo);
    try std.testing.expectEqualStrings("", try fixture.ok(.{ .resolve_ref = "refs/fx/sessions/s1/w" }));
    _ = try fixture.ok(.{ .read_tree = head });
    const listed = try fixture.ok(.list_index);
    try std.testing.expect(std.mem.startsWith(u8, listed, "H 100644 "));
    try std.testing.expect(std.mem.endsWith(u8, listed, "\ta.txt\x00") or std.mem.endsWith(u8, listed, "\ta.txt"));
    const tree = try fixture.ok(.write_tree);
    const commit = try fixture.ok(.{ .commit_tree = .{ .tree = tree, .parent = null, .message = "capture\n", .unix_seconds = 1 } });
    _ = try fixture.ok(.{ .update_ref = .{ .ref = "refs/fx/sessions/s1/w", .new = commit, .old = null } });
    try std.testing.expectEqualStrings(commit, try fixture.ok(.{ .resolve_ref = "refs/fx/sessions/s1/w" }));
}

test "safe git capture store finds a filter named by bare command on the route's PATH" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try SentinelRepo.init(arena_state.allocator(), tmp.dir);
    const head = try repo.plainOutput(repo.repo, &.{ "rev-parse", "HEAD" });
    const bin = try repo.path("trusted-bin");
    try std.Io.Dir.cwd().createDirPath(std.testing.io, bin);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{
        .sub_path = try std.Io.Dir.path.join(repo.arena, &.{ bin, "git-lfs" }),
        .data = "#!/bin/sh\ncat > /dev/null\nprintf 'version https://git-lfs.github.com/spec/v1\\noid sha256:1\\nsize 4\\n'\n",
        .flags = .{ .permissions = .fromMode(0o755) },
    });
    var fixture = try StoreFixture.init(repo);
    fixture.path = try repo.arena.print("{s}:{s}", .{ bin, capture_path });
    try repo.write("home/.gitconfig", "[filter \"lfs\"]\n\tclean = git-lfs clean -- %f\n\trequired = true\n");
    try repo.write("repo/.gitattributes", "*.bin filter=lfs\n");
    try repo.write("repo/big.bin", "data");
    _ = try fixture.ok(.{ .read_tree = head });
    _ = try fixture.ok(.{ .add_remove = &.{ ".gitattributes", "big.bin" } });
    const tree = try fixture.ok(.write_tree);
    const blob = try fixture.storeOutput(&.{ "cat-file", "-p", try repo.arena.print("{s}:big.bin", .{tree}) });
    try std.testing.expect(std.mem.startsWith(u8, blob, "version https://git-lfs.github.com/spec/v1\noid sha256:1"));
}

test "safe git preparation within a passed deadline refuses instead of running on" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try SentinelRepo.init(arena_state.allocator(), tmp.dir);
    const io = std.testing.io;
    try std.testing.expect(try prepare(repo.arena, repo.repo) == .ready);
    const past: std.Io.Clock.Timestamp = .fromNow(io, .{ .clock = .awake, .raw = .fromMilliseconds(-1) });
    try std.testing.expectEqual(Refusal.timed_out, (try prepareWithin(repo.arena, repo.repo, .{ .deadline = past })).refused);
    {
        version_lock.lockUncancelable(io);
        defer version_lock.unlock(io);
        cached_version = null;
    }
    try std.testing.expectEqual(Refusal.timed_out, (try prepareWithin(repo.arena, repo.repo, .{ .deadline = past })).refused);
    try std.testing.expect(cached_version == null);
}

test "safe git index listings refuse records that are not git's" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const oid = "0123456789abcdef0123456789abcdef01234567";
    for ([_][]const u8{
        "H 100644 " ++ oid ++ " 0 extra\ta\x00",
        "H 100644 " ++ oid ++ "\ta\x00",
        "HH 100644 " ++ oid ++ " 0\ta\x00",
        "H 100600 " ++ oid ++ " 0\ta\x00",
        "H 100644 " ++ oid ++ " 0\t\x00",
        "H 100644 " ++ oid ++ " 0 a\x00",
    }) |listing| try std.testing.expectError(error.Malformed, parseStageListing(arena, listing));
    const entries = try parseStageListing(arena, "s 100755 " ++ oid ++ " 0\tbin/run\x00M 160000 " ++ oid ++ " 1\tsub\x00M 160000 " ++ oid ++ " 2\tsub\x00");
    try std.testing.expectEqual(@as(usize, 2), entries.len);
    try std.testing.expect(entries[0].mode == .executable and entries[0].skip_worktree and entries[0].assume_unchanged);
    try std.testing.expect(entries[1].mode == .gitlink and !entries[1].skip_worktree);
}

test "safe git parses fuzzed index listings and version lines without inventing entries" {
    try std.testing.fuzz({}, fuzzGitOutput, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "H 100644 0123456789abcdef0123456789abcdef01234567 0\ta.txt\x00",
            "h 100755 0123456789abcdef0123456789abcdef01234567 0\tbin/run\x00S 120000 0123456789abcdef0123456789abcdef01234567 0\tlink\x00",
            "M 160000 0123456789abcdef0123456789abcdef01234567 1\tsub\x00M 160000 0123456789abcdef0123456789abcdef01234567 2\tsub\x00",
            "H 100644 x 0\ttab\tin name\x00",
            "git version 2.39.5 (Apple Git-154)\n",
            "H 100644\x00",
            "\x00\x00\t",
        }) ++ @import("fuzz_corpus").safe_git_output.*),
    });
}

test "every saved input of the safe_git_output fuzz target starts with the length of the bytes it holds" {
    try @import("fuzz_seed").expectSavedSlices(@import("fuzz_corpus").safe_git_output);
}

fn fuzzGitOutput(_: void, smith: *std.testing.Smith) anyerror!void {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var buffer: [4096]u8 = undefined;
    const bytes = buffer[0..@intCast(smith.slice(&buffer))];
    _ = classifyVersionAtLeast(bytes, minimum_minor);
    const entries = parseStageListing(arena, bytes) catch return;
    var again: std.ArrayList(u8) = .empty;
    for (entries) |entry| {
        try std.testing.expect(entry.path.len > 0 and std.mem.findScalar(u8, entry.path, 0) == null);
        const tag: u8 = if (entry.skip_worktree) 'S' else 'H';
        try again.print(arena, "{c} {s} {s} 0\t{s}\x00", .{ if (entry.assume_unchanged) std.ascii.toLower(tag) else tag, entry.mode.text(), entry.oid, entry.path });
    }
    const reparsed = try parseStageListing(arena, again.items);
    try std.testing.expectEqual(entries.len, reparsed.len);
    for (entries, reparsed) |a, b| {
        try std.testing.expectEqualStrings(a.path, b.path);
        try std.testing.expectEqualStrings(a.oid, b.oid);
        try std.testing.expectEqual(a.mode, b.mode);
        try std.testing.expectEqual(a.assume_unchanged, b.assume_unchanged);
        try std.testing.expectEqual(a.skip_worktree, b.skip_worktree);
    }
}

test "safe_git packed argument and path tables match source lists" {
    const cases = .{
        .{ prelude_args_src, &prelude_args },
        .{ filter_programs_src, &filter_programs },
        .{ inherited_env_keys_src, &inherited_env_keys },
        .{ trusted_executables_src, &trusted_executables },
        .{ store_prelude_args_src, &store_prelude_args },
    };
    inline for (cases) |case| {
        try std.testing.expectEqual(u8, @typeInfo(@TypeOf(case[1].*)).array.child);
        var iter: packed_words.Iter = .{ .bytes = case[1] };
        for (case[0]) |expected| try std.testing.expectEqualStrings(expected, iter.next().?);
        try std.testing.expect(iter.next() == null);
    }
}
