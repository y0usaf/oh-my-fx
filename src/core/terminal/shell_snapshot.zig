const std = @import("std");
const collections = @import("../shared/collections.zig");
const builtin = @import("builtin");
const debug_trace = @import("../shared/debug_trace.zig");
const io_mod = @import("../shared/io.zig");
const packed_words = @import("../shared/packed_words.zig");
const poll_once = @import("../shared/poll_once.zig");
const text_utils = @import("../shared/text_utils.zig");
const shell_resolver = @import("shell_resolver.zig");
const command_runner = @import("../execution/command_runner.zig");

const Allocator = std.mem.Allocator;
const Environ = std.process.Environ;

const capture_timeout_ms: i64 = 10_000;
const max_capture_bytes: usize = 8 * 1024 * 1024;

const wait_poll_ns: u64 = 2 * std.time.ns_per_ms;
const read_poll_ms: i64 = 100;
pub const max_notice_bytes = 256;
pub const fallback_notice_prefix = "shell snapshot unavailable ";
const nonce_bytes = 16;

const max_user_dirs = 3;
const max_stamps = @max(
    zsh_system_files_src.len + max_user_dirs * zsh_user_files_src.len,
    bash_system_files_src.len + max_user_dirs * bash_user_files_src.len,
);

const shell_owned_variables = packed_words.pack(.{ "PWD", "OLDPWD", "SHLVL", "_" });

pub fn isSupported() bool {
    return comptime builtin.target.os.tag != .windows and builtin.target.os.tag != .wasi;
}

const Stamp = struct {
    present: bool = false,
    inode: std.Io.File.INode = 0,
    size: u64 = 0,
    mtime_ns: i96 = 0,
    ctime_ns: i96 = 0,

    fn eql(a: Stamp, b: Stamp) bool {
        return a.present == b.present and a.inode == b.inode and a.size == b.size and
            a.mtime_ns == b.mtime_ns and a.ctime_ns == b.ctime_ns;
    }
};

pub const Fingerprint = struct {
    stamps: [max_stamps]Stamp = @splat(.{}),
    len: usize = 0,

    pub fn eql(a: *const Fingerprint, b: *const Fingerprint) bool {
        if (a.len != b.len) return false;
        for (a.stamps[0..a.len], b.stamps[0..b.len]) |left, right| {
            if (!left.eql(right)) return false;
        }
        return true;
    }

    fn add(self: *Fingerprint, path: []const u8) void {
        std.debug.assert(self.len < max_stamps);
        self.stamps[self.len] = stampFile(path);
        self.len += 1;
    }
};

fn stampFile(path: []const u8) Stamp {
    const stat = std.Io.Dir.cwd().statFile(io_mod.getIo(), path, .{}) catch return .{};
    return .{
        .present = true,
        .inode = stat.inode,
        .size = stat.size,
        .mtime_ns = stat.mtime.nanoseconds,
        .ctime_ns = stat.ctime.nanoseconds,
    };
}

const zsh_user_files_src = [_][]const u8{ ".zshenv", ".zprofile", ".zshrc", ".zlogin" };
const zsh_system_files_src = [_][]const u8{
    "/etc/zshenv",     "/etc/zprofile",     "/etc/zshrc",     "/etc/zlogin",
    "/etc/zsh/zshenv", "/etc/zsh/zprofile", "/etc/zsh/zshrc", "/etc/zsh/zlogin",
};
const bash_user_files_src = [_][]const u8{ ".bash_profile", ".bash_login", ".profile", ".bashrc" };
const bash_system_files_src = [_][]const u8{ "/etc/profile", "/etc/bash.bashrc", "/etc/bashrc" };

const zsh_user_files = packed_words.pack(zsh_user_files_src);
const zsh_system_files = packed_words.pack(zsh_system_files_src);
const bash_user_files = packed_words.pack(bash_user_files_src);
const bash_system_files = packed_words.pack(bash_system_files_src);

fn fingerprintFor(kind: shell_resolver.ShellKind, user_dirs: []const ?[]const u8) Fingerprint {
    std.debug.assert(user_dirs.len <= max_user_dirs);
    var result: Fingerprint = .{};
    const system_files: []const u8 = switch (kind) {
        .zsh => &zsh_system_files,
        .bash => &bash_system_files,
    };
    const user_files: []const u8 = switch (kind) {
        .zsh => &zsh_user_files,
        .bash => &bash_user_files,
    };
    var sys_iter: packed_words.Iter = .{ .bytes = system_files };
    while (sys_iter.next()) |path| result.add(path);
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    for (user_dirs, 0..) |maybe_dir, index| {
        const dir = maybe_dir orelse continue;
        if (dir.len == 0) continue;
        var repeated = false;
        for (user_dirs[0..index]) |earlier| {
            const value = earlier orelse continue;
            if (std.mem.eql(u8, value, dir)) repeated = true;
        }
        if (repeated) continue;
        var user_iter: packed_words.Iter = .{ .bytes = user_files };
        while (user_iter.next()) |name| {
            const path = std.mem.print(&path_buffer, "{s}/{s}", .{ dir, name }) catch continue;
            result.add(path);
        }
    }
    return result;
}

fn withMovedZdotdir(before: Fingerprint, extended: Fingerprint) Fingerprint {
    if (extended.len <= before.len) return before;
    var result = extended;
    @memcpy(result.stamps[0..before.len], before.stamps[0..before.len]);
    return result;
}

pub const Generation = struct {
    arena: std.heap.ArenaAllocator,
    id: u64 = 0,
    epoch: u64 = 0,
    shell_path: []const u8 = "",
    environ: Environ.Map,
    replay: []const u8 = "",
    names: collections.StringArrayMap(void) = .empty,
    zdotdir: ?[]const u8 = null,
    fingerprint: Fingerprint = .{},
    leases: usize = 0,
    retired: bool = false,
    next_retired: ?*Generation = null,

    pub fn create() Allocator.Error!*Generation {
        const generation = try std.heap.page_allocator.create(Generation);
        generation.* = .{
            .arena = .init(std.heap.page_allocator),
            .environ = undefined,
        };
        generation.environ = .init(generation.arena.allocator());
        return generation;
    }

    pub fn destroy(self: *Generation) void {
        self.arena.deinit();
        std.heap.page_allocator.destroy(self);
    }

    pub fn defines(self: *const Generation, name: []const u8) bool {
        return self.names.contains(name);
    }
};

const traced_command_names_src = [_][]const u8{
    "awk",    "bash", "cat",    "cd",     "cp",      "curl", "diff", "echo",
    "env",    "find", "git",    "grep",   "head",    "kill", "less", "ln",
    "ls",     "make", "mkdir",  "mv",     "node",    "npm",  "npx",  "open",
    "printf", "ps",   "pwd",    "python", "python3", "rg",   "rm",   "sed",
    "sh",     "sort", "source", "sudo",   "tail",    "tar",  "test", "time",
    "touch",  "uniq", "wc",     "which",  "xargs",   "zsh",
};
const traced_command_names = packed_words.pack(traced_command_names_src);

pub const max_alias_target_len: usize = 64;

pub const RedefinedCommand = struct {
    name: []const u8,
    kind: enum { alias, function },
    target_buf: [max_alias_target_len]u8 = @splat(0),
    target_len: u8 = 0,

    pub fn aliasTarget(self: *const RedefinedCommand) ?[]const u8 {
        if (self.kind != .alias or self.target_len == 0) return null;
        return self.target_buf[0..self.target_len];
    }
};

pub const TraceView = struct {
    state: []const u8,
    dirty: bool,
    failure: ?[]const u8 = null,
    names_total: usize = 0,
    redefined_buf: [traced_command_names_src.len]RedefinedCommand = undefined,
    redefined_len: usize = 0,

    pub fn redefined(self: *const TraceView) []const RedefinedCommand {
        return self.redefined_buf[0..self.redefined_len];
    }

    fn collectRedefined(self: *TraceView, generation: *const Generation) void {
        var targets: [traced_command_names_src.len]?[]const u8 = @splat(null);
        var lines = std.mem.splitScalar(u8, generation.replay, '\n');
        while (lines.next()) |line| {
            const alias = parseAliasLine(line) orelse continue;
            var name_iter: packed_words.Iter = .{ .bytes = &traced_command_names };
            var index: usize = 0;
            while (name_iter.next()) |name| : (index += 1) {
                if (targets[index] == null and std.mem.eql(u8, name, alias.name)) targets[index] = alias.target;
            }
        }
        var name_iter: packed_words.Iter = .{ .bytes = &traced_command_names };
        var index: usize = 0;
        while (name_iter.next()) |name| : (index += 1) {
            if (!generation.defines(name)) continue;
            var entry: RedefinedCommand = .{ .name = name, .kind = .function };
            if (targets[index]) |target| {
                entry.kind = .alias;
                const len = @min(target.len, max_alias_target_len);
                @memcpy(entry.target_buf[0..len], target[0..len]);
                entry.target_len = @intCast(len);
            }
            self.redefined_buf[self.redefined_len] = entry;
            self.redefined_len += 1;
        }
    }
};

const AliasLine = struct {
    name: []const u8,
    target: []const u8,
};

fn parseAliasLine(line: []const u8) ?AliasLine {
    if (!std.mem.startsWith(u8, line, "alias ")) return null;
    var rest = line["alias ".len..];
    while (std.mem.startsWith(u8, rest, "-")) {
        const space = std.mem.findScalar(u8, rest, ' ') orelse return null;
        const flag = rest[0..space];
        rest = rest[space + 1 ..];
        if (std.mem.eql(u8, flag, "--")) break;
    }
    const equals = std.mem.findScalar(u8, rest, '=') orelse return null;
    const name = rest[0..equals];
    if (name.len == 0) return null;
    var value = rest[equals + 1 ..];
    if (value.len > 0 and (value[0] == '\'' or value[0] == '"')) value = value[1..];
    var end: usize = 0;
    while (end < value.len and isAliasTargetByte(value[end])) end += 1;
    const word = value[0..end];
    const kept = word[0..text_utils.secretSafePrefixLen(word, max_alias_target_len)];
    return .{ .name = name, .target = kept };
}

fn isAliasTargetByte(byte: u8) bool {
    return switch (byte) {
        '\'', '"', ';', '&', '|', '`', '$', '(', ')', '<', '>', '\\' => false,
        else => byte > ' ' and byte < 0x7f,
    };
}

const CaptureFailure = enum {
    unsupported_shell,
    spawn_failed,
    timed_out,
    too_large,
    incomplete,
    out_of_memory,
    replay_failed,

    fn description(self: CaptureFailure) []const u8 {
        return switch (self) {
            .unsupported_shell => "the login shell is not bash or zsh",
            .spawn_failed => "the login shell could not start",
            .timed_out => std.fmt.comptimePrint(
                "the login shell did not finish within {d} s",
                .{capture_timeout_ms / std.time.ms_per_s},
            ),
            .too_large => std.fmt.comptimePrint(
                "the captured state exceeded {d} MiB",
                .{max_capture_bytes / (1024 * 1024)},
            ),
            .incomplete => "the login shell exited before reporting its state",
            .out_of_memory => "fx ran out of memory",
            .replay_failed => "the captured state could not be restored",
        };
    }
};

pub const CaptureRequest = struct {
    shell_path: []const u8,
    cwd: []const u8,
    environ: ?*const Environ.Map = null,
};

pub const CaptureOutcome = union(enum) {
    ready: *Generation,
    failed: CaptureFailure,
};

const CaptureFn = *const fn (request: CaptureRequest) CaptureOutcome;

const DirtyReason = enum { startup_files_changed, user_reload, agent_reload };

const WaitControl = struct {
    cancel_flag: ?*std.atomic.Value(bool) = null,
    deadline_ms: ?i64 = null,
};

const AcquireError = error{ Cancelled, TimeoutExpired };

pub const Lease = struct {
    owner: *Owner,
    generation: *Generation,

    pub fn release(self: Lease) void {
        self.owner.releaseGeneration(self.generation);
    }
};

const Acquired = union(enum) {
    snapshot: Lease,
    full_startup,
};

const State = enum { empty, capturing, ready, failed };

const Decision = union(enum) {
    lease: *Generation,
    full_startup,
    wait,
};

const Notice = struct {
    text: [max_notice_bytes]u8 = undefined,
    len: usize = 0,
    ui_pending: bool = false,
    result_pending: bool = false,
};

const PendingCapture = struct {
    owner: *Owner,
    shell_path: []u8,
    cwd: []u8,
    epoch: u64,
    fingerprint: Fingerprint,
};

pub const Owner = struct {
    mutex: std.Io.Mutex = .init,
    state: State = .empty,
    active: ?*Generation = null,
    retired: ?*Generation = null,
    dirty: bool = false,
    epoch: u64 = 0,
    next_id: u64 = 0,
    capture_thread: ?std.Thread = null,
    capture_fn: ?CaptureFn = null,
    capture_environ: ?*const Environ.Map = null,
    failed_shell: [std.Io.Dir.max_path_bytes]u8 = undefined,
    failed_shell_len: usize = 0,
    failed_fingerprint: Fingerprint = .{},
    last_failure: ?CaptureFailure = null,
    notice: Notice = .{},

    pub fn acquire(
        self: *Owner,
        shell_path: []const u8,
        cwd: []const u8,
        control: WaitControl,
    ) AcquireError!Acquired {
        const io = io_mod.getIo();
        while (true) {
            self.mutex.lockUncancelable(io);
            const decision = self.decideLocked(shell_path, cwd);
            self.mutex.unlock(io);
            switch (decision) {
                .lease => |generation| return .{ .snapshot = .{
                    .owner = self,
                    .generation = generation,
                } },
                .full_startup => return .full_startup,
                .wait => {},
            }
            if (control.cancel_flag) |flag| {
                if (flag.load(.acquire)) return error.Cancelled;
            }
            if (control.deadline_ms) |deadline| {
                if (io_mod.milliTimestamp() >= deadline) return error.TimeoutExpired;
            }
            io_mod.sleep(wait_poll_ns);
        }
    }

    pub fn markDirty(self: *Owner, reason: DirtyReason) void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.markDirtyLocked(reason);
    }

    pub fn markReplayFailed(self: *Owner, generation: *Generation) void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.state != .ready or self.active != generation) return;
        self.recordFailureLocked(generation.shell_path, &generation.fingerprint, .replay_failed);
    }

    pub fn approvalEpoch(self: *Owner) u64 {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return self.epoch;
    }

    pub fn checkStartupFiles(self: *Owner) void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        switch (self.state) {
            .ready => self.noteChangesLocked(self.active.?.shell_path),
            .failed => self.noteChangesLocked(self.failed_shell[0..self.failed_shell_len]),
            .empty, .capturing => {},
        }
    }

    pub fn startupNamesUnknown(self: *Owner) bool {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return self.state == .failed;
    }

    pub fn traceView(self: *Owner) TraceView {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        var view: TraceView = .{
            .state = @tagName(self.state),
            .dirty = self.dirty,
            .failure = if (self.state == .failed)
                if (self.last_failure) |reason| reason.description() else null
            else
                null,
        };
        if (self.active) |generation| {
            view.names_total = generation.names.count();
            view.collectRedefined(generation);
        }
        return view;
    }

    pub fn definesAnyWord(self: *Owner, command: []const u8) bool {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const generation = self.active orelse return false;
        var words = std.mem.tokenizeAny(u8, command, " \t\r\n;|&()<>'\"`$\\{}!");
        while (words.next()) |word| {
            if (generation.defines(word)) return true;
        }
        return false;
    }

    pub fn takeUiNotice(self: *Owner, buffer: []u8) ?[]const u8 {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (!self.notice.ui_pending) return null;
        self.notice.ui_pending = false;
        const len = @min(buffer.len, self.notice.len);
        @memcpy(buffer[0..len], self.notice.text[0..len]);
        return buffer[0..len];
    }

    pub fn takeResultNotice(self: *Owner, alloc: Allocator) Allocator.Error!?[]u8 {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (!self.notice.result_pending) return null;
        const text = try alloc.dupe(u8, self.notice.text[0..self.notice.len]);
        self.notice.result_pending = false;
        return text;
    }

    pub fn deinit(self: *Owner) void {
        if (self.capture_thread) |thread| thread.join();
        self.capture_thread = null;
        if (self.active) |generation| {
            std.debug.assert(generation.leases == 0);
            generation.destroy();
        }
        self.active = null;
        while (self.retired) |generation| {
            self.retired = generation.next_retired;
            generation.destroy();
        }
    }

    fn decideLocked(self: *Owner, shell_path: []const u8, cwd: []const u8) Decision {
        self.noteChangesLocked(shell_path);
        switch (self.state) {
            .capturing => return .wait,
            .ready => if (!self.dirty) {
                const generation = self.active.?;
                generation.leases += 1;
                return .{ .lease = generation };
            },
            .failed => if (!self.dirty) return .full_startup,
            .empty => {},
        }
        self.startCaptureLocked(shell_path, cwd) catch |err| {
            debug_trace.logf("core", "shell snapshot capture could not start err={s}", .{@errorName(err)});
            const fingerprint = currentFingerprint(shell_path, null);
            self.recordFailureLocked(shell_path, &fingerprint, .spawn_failed);
            return .full_startup;
        };
        return .wait;
    }

    fn noteChangesLocked(self: *Owner, shell_path: []const u8) void {
        if (self.dirty) return;
        switch (self.state) {
            .ready => {
                const generation = self.active.?;
                const fingerprint = currentFingerprint(generation.shell_path, generation.zdotdir);
                if (!std.mem.eql(u8, generation.shell_path, shell_path) or
                    !fingerprint.eql(&generation.fingerprint))
                {
                    self.markDirtyLocked(.startup_files_changed);
                }
            },
            .failed => {
                const failed_shell = self.failed_shell[0..self.failed_shell_len];
                const fingerprint = currentFingerprint(failed_shell, null);
                if (!std.mem.eql(u8, failed_shell, shell_path) or
                    !fingerprint.eql(&self.failed_fingerprint))
                {
                    self.markDirtyLocked(.startup_files_changed);
                }
            },
            .empty, .capturing => {},
        }
    }

    fn markDirtyLocked(self: *Owner, reason: DirtyReason) void {
        if (self.dirty) return;
        self.dirty = true;
        self.epoch += 1;
        debug_trace.logf("core", "shell snapshot dirty reason={s} epoch={d}", .{ @tagName(reason), self.epoch });
    }

    fn startCaptureLocked(self: *Owner, shell_path: []const u8, cwd: []const u8) !void {
        if (self.capture_thread) |thread| {
            thread.join();
            self.capture_thread = null;
        }
        const pending = try std.heap.page_allocator.create(PendingCapture);
        errdefer std.heap.page_allocator.destroy(pending);
        const owned_shell = try std.heap.page_allocator.dupe(u8, shell_path);
        errdefer std.heap.page_allocator.free(owned_shell);
        const owned_cwd = try std.heap.page_allocator.dupe(u8, cwd);
        errdefer std.heap.page_allocator.free(owned_cwd);
        pending.* = .{
            .owner = self,
            .shell_path = owned_shell,
            .cwd = owned_cwd,
            .epoch = self.epoch,
            .fingerprint = currentFingerprint(shell_path, null),
        };
        self.capture_thread = try std.Thread.spawn(.{}, runPendingCapture, .{pending});
        self.state = .capturing;
        self.dirty = false;
        debug_trace.logf("core", "shell snapshot capture started shell={s} epoch={d}", .{ shell_path, self.epoch });
    }

    fn finishCaptureLocked(self: *Owner, pending: *const PendingCapture, outcome: CaptureOutcome) void {
        switch (outcome) {
            .ready => |generation| {
                self.next_id += 1;
                generation.id = self.next_id;
                generation.epoch = pending.epoch;
                generation.fingerprint = pending.fingerprint;
                if (generation.zdotdir) |zdotdir| {
                    generation.fingerprint = withMovedZdotdir(
                        pending.fingerprint,
                        currentFingerprint(pending.shell_path, zdotdir),
                    );
                }
                self.retireLocked(self.active);
                self.active = generation;
                self.state = .ready;
                self.last_failure = null;
                self.notice.ui_pending = false;
                self.notice.result_pending = false;
                debug_trace.logf(
                    "core",
                    "shell snapshot ready generation={d} epoch={d} env_entries={d} names={d} replay_bytes={d}",
                    .{ generation.id, generation.epoch, generation.environ.count(), generation.names.count(), generation.replay.len },
                );
            },
            .failed => |reason| self.recordFailureLocked(pending.shell_path, &pending.fingerprint, reason),
        }
    }

    fn recordFailureLocked(
        self: *Owner,
        shell_path: []const u8,
        fingerprint: *const Fingerprint,
        reason: CaptureFailure,
    ) void {
        self.retireLocked(self.active);
        self.active = null;
        self.state = .failed;
        self.last_failure = reason;
        const len = @min(shell_path.len, self.failed_shell.len);
        @memcpy(self.failed_shell[0..len], shell_path[0..len]);
        self.failed_shell_len = len;
        self.failed_fingerprint = fingerprint.*;
        const text = std.mem.print(
            &self.notice.text,
            fallback_notice_prefix ++ "({s}); startup files run for every command",
            .{reason.description()},
        ) catch self.notice.text[0..0];
        self.notice.len = text.len;
        self.notice.ui_pending = true;
        self.notice.result_pending = true;
        debug_trace.logf("core", "shell snapshot capture failed reason={s} shell={s}", .{ @tagName(reason), shell_path });
    }

    fn retireLocked(self: *Owner, maybe_generation: ?*Generation) void {
        const generation = maybe_generation orelse return;
        if (generation.leases == 0) {
            generation.destroy();
            return;
        }
        generation.retired = true;
        generation.next_retired = self.retired;
        self.retired = generation;
    }

    fn releaseGeneration(self: *Owner, generation: *Generation) void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        std.debug.assert(generation.leases > 0);
        generation.leases -= 1;
        if (!generation.retired or generation.leases != 0) return;
        var link = &self.retired;
        while (link.*) |candidate| : (link = &candidate.next_retired) {
            if (candidate == generation) {
                link.* = candidate.next_retired;
                break;
            }
        }
        generation.destroy();
    }
};

fn runPendingCapture(pending: *PendingCapture) void {
    const owner = pending.owner;
    const capture_fn = owner.capture_fn orelse captureWithShell;
    const outcome = capture_fn(.{
        .shell_path = pending.shell_path,
        .cwd = pending.cwd,
        .environ = owner.capture_environ,
    });
    const io = io_mod.getIo();
    owner.mutex.lockUncancelable(io);
    owner.finishCaptureLocked(pending, outcome);
    owner.mutex.unlock(io);
    std.heap.page_allocator.free(pending.shell_path);
    std.heap.page_allocator.free(pending.cwd);
    std.heap.page_allocator.destroy(pending);
}

fn currentFingerprint(shell_path: []const u8, snapshot_zdotdir: ?[]const u8) Fingerprint {
    const kind = shell_resolver.shellKind(shell_path) orelse return .{};
    const dirs = [_]?[]const u8{ io_mod.getenv("ZDOTDIR"), io_mod.homeDir(), snapshot_zdotdir };
    return fingerprintFor(kind, if (kind == .zsh) &dirs else dirs[1..2]);
}

var process_owner: Owner = .{};

pub fn processOwner() *Owner {
    return &process_owner;
}

pub fn resetProcessOwnerForTest(capture_fn: CaptureFn) void {
    if (comptime !builtin.is_test) @compileError("resetProcessOwnerForTest is test-only");
    process_owner.deinit();
    process_owner = .{ .capture_fn = capture_fn };
}

pub const real_capture_fn: CaptureFn = captureWithShell;

pub const ParseError = error{ MissingSection, InvalidEntry } || Allocator.Error;

pub fn parsePayload(generation: *Generation, payload: []const u8, nonce: []const u8) ParseError!void {
    const alloc = generation.arena.allocator();
    const env_marker = try markerText(alloc, nonce, "ENV", "", "\x00");
    const names_marker = try markerText(alloc, nonce, "NAMES", "", "");
    const replay_marker = try markerText(alloc, nonce, "REPLAY", "", "");
    const end_marker = try markerText(alloc, nonce, "END", "\x00", "\x00");

    const env_start = (std.mem.find(u8, payload, env_marker) orelse return error.MissingSection) + env_marker.len;
    var cursor = env_start;
    var section: enum { env, names } = .env;
    const replay_start = while (cursor < payload.len) {
        const terminator = std.mem.findScalarPos(u8, payload, cursor, 0) orelse return error.MissingSection;
        const entry = payload[cursor..terminator];
        cursor = terminator + 1;
        switch (section) {
            .env => {
                if (std.mem.eql(u8, entry, names_marker)) {
                    section = .names;
                    continue;
                }
                const separator = std.mem.findScalar(u8, entry, '=') orelse return error.InvalidEntry;
                if (separator == 0) return error.InvalidEntry;
                const key = entry[0..separator];
                const value = entry[separator + 1 ..];
                if (isShellOwned(key)) continue;
                if (std.mem.eql(u8, key, "ZDOTDIR") and value.len != 0) {
                    generation.zdotdir = try alloc.dupe(u8, value);
                }
                try generation.environ.put(key, value);
            },
            .names => {
                if (std.mem.eql(u8, entry, replay_marker)) break cursor;
                if (entry.len == 0) continue;
                try generation.names.put(alloc, try alloc.dupe(u8, entry), {});
            },
        }
    } else return error.MissingSection;

    const replay_end = std.mem.findPos(u8, payload, replay_start, end_marker) orelse return error.MissingSection;
    generation.replay = try alloc.dupe(u8, payload[replay_start..replay_end]);
}

fn markerText(
    alloc: Allocator,
    nonce: []const u8,
    section: []const u8,
    prefix: []const u8,
    suffix: []const u8,
) Allocator.Error![]const u8 {
    return std.mem.concat(alloc, u8, &.{ prefix, shell_resolver.snapshot_marker_prefix, nonce, ":", section, suffix });
}

fn isShellOwned(key: []const u8) bool {
    return packed_words.contains(&shell_owned_variables, key);
}

fn captureWithShell(request: CaptureRequest) CaptureOutcome {
    const started_ms = io_mod.milliTimestamp();
    debug_trace.logf("core", "shell snapshot capture thread running shell={s}", .{request.shell_path});
    const outcome = captureWithShellChecked(request) catch |err| switch (err) {
        error.OutOfMemory => CaptureOutcome{ .failed = .out_of_memory },
        else => CaptureOutcome{ .failed = .spawn_failed },
    };
    debug_trace.logf("core", "shell snapshot capture finished outcome={s} duration_ms={d}", .{
        @tagName(std.meta.activeTag(outcome)),
        io_mod.milliTimestamp() - started_ms,
    });
    return outcome;
}

fn captureWithShellChecked(request: CaptureRequest) !CaptureOutcome {
    if (comptime !command_runner.supports_foreground_session) return .{ .failed = .spawn_failed };
    const kind = shell_resolver.shellKind(request.shell_path) orelse
        return .{ .failed = .unsupported_shell };
    var scratch_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();

    var nonce_raw: [nonce_bytes]u8 = undefined;
    io_mod.getIo().random(&nonce_raw);
    const nonce = std.fmt.bytesToHex(nonce_raw, .lower);
    const script = try shell_resolver.snapshotCaptureScript(scratch, kind, &nonce);
    const invocation = try shell_resolver.capturedInvocation(scratch, .{ .user = request.shell_path }, script);
    const end_marker = try markerText(scratch, &nonce, "END", "\x00", "\x00");

    var session = command_runner.spawnDetachedSession(
        scratch,
        invocation.argv(),
        request.cwd,
        request.environ,
    ) catch |err| {
        debug_trace.logf("core", "shell snapshot capture spawn failed err={s}", .{@errorName(err)});
        return .{ .failed = .spawn_failed };
    };
    const child = &session.child;
    const supervisor_pid: std.posix.pid_t = child.id orelse return .{ .failed = .spawn_failed };
    defer if (command_runner.finishDetachedSession(&session)) |term| {
        traceSupervisorExit(supervisor_pid, term);
    } else |err| {
        debug_trace.logf("core", "shell snapshot capture wait failed err={s}", .{@errorName(err)});
    };

    var payload: std.ArrayList(u8) = .empty;
    const read_status = try readPayload(scratch, &payload, child.stdout.?.handle, child.stderr.?.handle, end_marker);
    debug_trace.logf("core", "shell snapshot capture read status={s} payload_bytes={d}", .{
        @tagName(read_status),
        payload.items.len,
    });
    switch (read_status) {
        .complete => {},
        .timed_out => return .{ .failed = .timed_out },
        .too_large => return .{ .failed = .too_large },
        .incomplete => return .{ .failed = .incomplete },
    }

    const generation = try Generation.create();
    errdefer generation.destroy();
    generation.shell_path = try generation.arena.allocator().dupe(u8, request.shell_path);
    parsePayload(generation, payload.items, &nonce) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.MissingSection, error.InvalidEntry => {
            debug_trace.logf("core", "shell snapshot capture payload rejected err={s}", .{@errorName(err)});
            generation.destroy();
            return .{ .failed = .incomplete };
        },
    };
    debug_trace.logf("core", "shell snapshot capture payload parsed env_entries={d} names={d} replay_bytes={d}", .{
        generation.environ.count(),
        generation.names.count(),
        generation.replay.len,
    });
    return .{ .ready = generation };
}

fn traceSupervisorExit(pid: std.posix.pid_t, term: std.process.Child.Term) void {
    switch (term) {
        .exited => |code| debug_trace.logf("core", "shell snapshot capture supervisor pid={d} exited code={d}", .{ pid, code }),
        .signal => |signal| debug_trace.logf("core", "shell snapshot capture supervisor pid={d} signaled signal={d}", .{ pid, @backingInt(signal) }),
        .stopped => |signal| debug_trace.logf("core", "shell snapshot capture supervisor pid={d} stopped signal={d}", .{ pid, @backingInt(signal) }),
        .unknown => |status| debug_trace.logf("core", "shell snapshot capture supervisor pid={d} unknown status={d}", .{ pid, status }),
    }
}

const ReadStatus = enum { complete, timed_out, too_large, incomplete };

fn readPayload(
    alloc: Allocator,
    payload: *std.ArrayList(u8),
    fd: std.posix.fd_t,
    stderr_fd: std.posix.fd_t,
    end_marker: []const u8,
) !ReadStatus {
    const started_ms = io_mod.milliTimestamp();
    const deadline = started_ms + capture_timeout_ms;
    var chunk: [64 * 1024]u8 = undefined;
    var fds = [_]std.posix.pollfd{
        .{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 },
        .{ .fd = stderr_fd, .events = std.posix.POLL.IN, .revents = 0 },
    };
    var stderr_bytes: usize = 0;
    while (true) {
        const now = io_mod.milliTimestamp();
        if (now >= deadline) return .timed_out;
        const wait_ms: i32 = @intCast(@min(deadline - now, read_poll_ms));
        const outcome = poll_once.pollOnce(&fds, wait_ms) catch |err| {
            debug_trace.logf("core", "shell snapshot capture poll failed err={s}", .{@errorName(err)});
            return .incomplete;
        };
        if (outcome != .ready) continue;
        if (fds[1].revents != 0) {
            const drained = std.posix.read(stderr_fd, &chunk) catch 0;
            if (stderr_bytes == 0 and drained > 0) {
                debug_trace.logf("core", "shell snapshot capture first stderr bytes={d} elapsed_ms={d}", .{
                    drained,
                    io_mod.milliTimestamp() - started_ms,
                });
            }
            stderr_bytes += drained;
            if (drained == 0) fds[1].fd = -1;
        }
        if (fds[0].revents == 0) continue;
        const read_len = std.posix.read(fd, &chunk) catch |err| {
            debug_trace.logf("core", "shell snapshot capture stdout read failed err={s} payload_bytes={d}", .{
                @errorName(err),
                payload.items.len,
            });
            return .incomplete;
        };
        if (read_len == 0) {
            debug_trace.logf("core", "shell snapshot capture stdout closed before the end marker payload_bytes={d} stderr_bytes={d} elapsed_ms={d}", .{
                payload.items.len,
                stderr_bytes,
                io_mod.milliTimestamp() - started_ms,
            });
            return .incomplete;
        }
        if (payload.items.len == 0) {
            debug_trace.logf("core", "shell snapshot capture first stdout bytes={d} elapsed_ms={d}", .{
                read_len,
                io_mod.milliTimestamp() - started_ms,
            });
        }
        if (payload.items.len + read_len > max_capture_bytes) return .too_large;
        const search_from = payload.items.len -| end_marker.len;
        try payload.appendSlice(alloc, chunk[0..read_len]);
        if (std.mem.findPos(u8, payload.items, search_from, end_marker) != null) return .complete;
    }
}

const testing = std.testing;
