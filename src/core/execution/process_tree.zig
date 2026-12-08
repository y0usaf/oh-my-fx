const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const builtin = @import("builtin");
const darwin_pidinfo = @import("darwin_pidinfo.zig");
const darwin_process_spawn = @import("../shared/darwin_process_spawn.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const io_mod = @import("../shared/io.zig");
const process_identity = @import("process_identity.zig");

const Allocator = std.mem.Allocator;

const DarwinPipeIdentity = struct {
    handle: u64,
    peer_handle: u64,

    fn eql(self: DarwinPipeIdentity, other: DarwinPipeIdentity) bool {
        return self.handle == other.handle and self.peer_handle == other.peer_handle;
    }
};

pub const DarwinProcessWitness = struct {
    supervisor_fd: ?std.posix.fd_t,
    child_fd: ?std.posix.fd_t,
    descendant_fd: std.posix.fd_t,
    identity: DarwinPipeIdentity,

    pub fn init() !DarwinProcessWitness {
        if (comptime builtin.target.os.tag != .macos) return error.ProcessTreeUnsupported;
        var pipe: [2]std.posix.fd_t = undefined;
        switch (std.posix.errno(std.posix.system.pipe(&pipe))) {
            .SUCCESS => {},
            else => |err| return std.posix.unexpectedErrno(err),
        }
        errdefer closeFd(pipe[0]);
        errdefer closeFd(pipe[1]);
        try setCloseOnExec(pipe[0]);
        try setCloseOnExec(pipe[1]);
        return .{
            .supervisor_fd = pipe[0],
            .child_fd = pipe[1],
            .descendant_fd = darwin_process_spawn.inherited_fd_target(pipe[1]),
            .identity = try captureDarwinPipeIdentity(std.c.getpid(), pipe[1]),
        };
    }

    pub fn childFd(self: DarwinProcessWitness) std.posix.fd_t {
        return self.child_fd orelse unreachable;
    }

    pub fn closeChildCopy(self: *DarwinProcessWitness) void {
        const fd = self.child_fd orelse return;
        closeFd(fd);
        self.child_fd = null;
    }

    pub fn deinit(self: *DarwinProcessWitness) void {
        if (self.child_fd) |fd| closeFd(fd);
        if (self.supervisor_fd) |fd| closeFd(fd);
        self.* = undefined;
    }
};

const Identity = union(enum) {
    linux_start_ticks: u64,
    macos_unique_id: u64,

    fn eql(self: Identity, other: Identity) bool {
        return switch (self) {
            .linux_start_ticks => |ticks| switch (other) {
                .linux_start_ticks => |other_ticks| ticks == other_ticks,
                else => false,
            },
            .macos_unique_id => |unique_id| switch (other) {
                .macos_unique_id => |other_unique_id| unique_id == other_unique_id,
                else => false,
            },
        };
    }
};

const TrackedProcess = struct {
    pid: std.posix.pid_t,
    identity: Identity,
    stopped: bool = false,
    exited: bool = false,
};

const ProcessSnapshot = struct {
    identity: Identity,
    parent_pid: std.posix.pid_t,
    parent_unique_id: ?u64 = null,
    started_at_us: ?u64 = null,
    zombie: bool = false,
    cpu_time: u64 = 0,
};

pub const ActivitySample = struct {
    cpu_time: u64 = 0,
    write_bytes: u64 = 0,
};

pub const ActivityGrowth = struct {
    cpu: bool = false,
    writes: bool = false,
};

const min_cpu_growth_ns: u64 = 10 * std.time.ns_per_ms;

pub fn compareActivity(previous: ActivitySample, current: ActivitySample) ActivityGrowth {
    return .{
        .cpu = current.cpu_time -| previous.cpu_time >= min_cpu_growth_ns,
        .writes = current.write_bytes > previous.write_bytes,
    };
}

pub const DeliverySummary = struct {
    delivered: usize = 0,
    incomplete: bool = false,
};

pub const CompletionDelivery = struct {
    delivery: DeliverySummary = .{},
    kept_detached: usize = 0,
};

const ProcessGroupState = union(enum) {
    found: std.posix.pid_t,
    vanished,
    unavailable,
};

const SessionState = union(enum) {
    found: std.posix.pid_t,
    vanished,
    unavailable,
};

const CompletionStanding = enum {
    attached,
    detached,
    gone,
};

fn completionStanding(
    command_session: std.posix.pid_t,
    session: SessionState,
) CompletionStanding {
    return switch (session) {
        .found => |value| if (value == command_session) .attached else .detached,
        .vanished => .gone,
        .unavailable => .attached,
    };
}

const SystemSignalEffects = struct {
    fn capture(alloc: Allocator, pid: std.posix.pid_t) !ProcessSnapshot {
        return captureSnapshot(alloc, pid);
    }

    fn captureLineage(
        alloc: Allocator,
        pid: std.posix.pid_t,
        root_started_at_us: ?u64,
    ) !?ProcessSnapshot {
        if (comptime builtin.target.os.tag == .macos) {
            return captureMacOSLineageSnapshotWith(SystemLibproc, pid, root_started_at_us);
        }
        return try capture(alloc, pid);
    }

    fn processGroup(pid: std.posix.pid_t) ProcessGroupState {
        return inspectProcessGroup(pid);
    }

    fn session(pid: std.posix.pid_t) SessionState {
        return inspectSession(pid);
    }

    fn send(pid: std.posix.pid_t, signal: std.posix.SIG) std.posix.KillError!void {
        return std.posix.kill(pid, signal);
    }

    fn ownPid() std.posix.pid_t {
        return std.c.getpid();
    }

    fn list(alloc: Allocator, out: *std.ArrayList(std.posix.pid_t)) !void {
        return listProcessIds(alloc, out);
    }

    fn lineageScanSupported() bool {
        return builtin.target.os.tag == .macos;
    }

    fn listChildren(parent_pid: std.posix.pid_t, buffer: []std.posix.pid_t) c_int {
        return Darwin.proc_listchildpids(
            parent_pid,
            buffer.ptr,
            @intCast(buffer.len * @sizeOf(std.posix.pid_t)),
        );
    }

    fn listTaskIds(
        alloc: Allocator,
        parent_pid: std.posix.pid_t,
        out: *std.ArrayList(std.posix.pid_t),
    ) !void {
        const task_path = try fmt_rt.allocPrint(alloc, "/proc/{d}/task", .{parent_pid});
        defer alloc.free(task_path);
        var task_dir = (try openLinuxProcDir(task_path)) orelse return;
        defer task_dir.close(io_mod.getIo());
        var tasks = task_dir.iterateAssumeFirstIteration();
        while (try tasks.next(io_mod.getIo())) |entry| {
            const tid = std.fmt.parseInt(std.posix.pid_t, entry.name, 10) catch continue;
            if (tid <= 0) continue;
            try out.append(alloc, tid);
        }
    }

    fn listTaskChildren(
        alloc: Allocator,
        parent_pid: std.posix.pid_t,
        tid: std.posix.pid_t,
        out: *std.ArrayList(std.posix.pid_t),
    ) !void {
        const path = try fmt_rt.allocPrint(alloc, "/proc/{d}/task/{d}/children", .{ parent_pid, tid });
        defer alloc.free(path);
        var file = (try openLinuxProcFile(path)) orelse return;
        defer file.close(io_mod.getIo());
        var buffer: [64 * 1024]u8 = undefined;
        const read_len = readLinuxChildrenFile(file, &buffer) catch |err| switch (err) {
            error.ProcessNotFound => return,
            else => return err,
        };
        var children = std.mem.tokenizeAny(u8, buffer[0..read_len], " \t\r\n");
        while (children.next()) |pid_text| {
            const pid = std.fmt.parseInt(std.posix.pid_t, pid_text, 10) catch continue;
            try out.append(alloc, pid);
        }
    }
};

pub const Tracker = struct {
    alloc: Allocator,
    root: ?TrackedProcess = null,
    processes: std.ArrayList(TrackedProcess) = .empty,
    macos_child_buffer: []std.posix.pid_t = &.{},
    darwin_process_witness: ?DarwinPipeIdentity = null,
    darwin_process_witness_fd: ?std.posix.fd_t = null,
    macos_root_started_at_us: ?u64 = null,
    last_macos_lineage_scan_ms: ?i64 = null,
    macos_exited_unscanned: bool = false,
    scan_incomplete: bool = false,

    pub fn init(alloc: Allocator) !Tracker {
        var tracker = Tracker{ .alloc = alloc };
        errdefer tracker.deinit();
        if (comptime builtin.target.os.tag == .macos) {
            const reported = Darwin.proc_listchildpids(0, null, 0);
            const capacity: usize = if (reported > 0)
                @max(@as(usize, @intCast(reported)) + 256, 1024)
            else
                1024;
            tracker.macos_child_buffer = try alloc.alloc(
                std.posix.pid_t,
                capacity,
            );
        }
        return tracker;
    }

    pub fn deinit(self: *Tracker) void {
        self.processes.deinit(self.alloc);
        if (self.macos_child_buffer.len > 0) {
            self.alloc.free(self.macos_child_buffer);
        }
        self.* = undefined;
    }

    pub fn bindProcessWitness(
        self: *Tracker,
        witness: *const DarwinProcessWitness,
    ) void {
        if (comptime builtin.target.os.tag != .macos) return;
        self.darwin_process_witness = witness.identity;
        self.darwin_process_witness_fd = witness.descendant_fd;
    }

    pub fn refresh(self: *Tracker, root_pid: std.posix.pid_t) !void {
        return self.refreshWith(root_pid, SystemSignalEffects);
    }

    fn refreshWith(
        self: *Tracker,
        root_pid: std.posix.pid_t,
        comptime Effects: type,
    ) !void {
        const root_snapshot = try self.scanSnapshotWith(root_pid, Effects);
        var traverse_root = false;
        if (root_snapshot) |snapshot| {
            if (self.root) |root| {
                traverse_root = root.pid == root_pid and
                    root.identity.eql(snapshot.identity);
            } else {
                self.root = .{
                    .pid = root_pid,
                    .identity = snapshot.identity,
                };
                self.macos_root_started_at_us = snapshot.started_at_us;
                traverse_root = true;
            }
        }
        if (traverse_root) try self.appendDirectChildrenWith(self.root.?, Effects);
        if (root_snapshot == null) _ = try self.refreshLineageProcessesWith(Effects);

        var parent_index: usize = 0;
        while (parent_index < self.processes.items.len) : (parent_index += 1) {
            const parent = self.processes.items[parent_index];
            if (parent.exited) continue;
            const actual = (self.scanSnapshotWith(parent.pid, Effects) catch continue) orelse continue;
            if (!shouldTraverseParent(parent.identity, actual.identity)) continue;
            try self.appendDirectChildrenWith(parent, Effects);
        }
    }

    pub fn refreshAdditionalRoot(
        self: *Tracker,
        root_pid: std.posix.pid_t,
    ) !void {
        const snapshot = captureSnapshot(self.alloc, root_pid) catch |err| switch (err) {
            error.ProcessNotFound => return,
            else => return err,
        };
        try self.appendDirectChildren(.{
            .pid = root_pid,
            .identity = snapshot.identity,
        });
    }

    pub fn refreshLineageProcesses(self: *Tracker) !void {
        _ = try self.refreshLineageProcessesWith(SystemSignalEffects);
    }

    fn refreshLineageProcessesWith(self: *Tracker, comptime Effects: type) !bool {
        if (!Effects.lineageScanSupported()) return false;
        var pids: std.ArrayList(std.posix.pid_t) = .empty;
        defer pids.deinit(self.alloc);
        Effects.list(self.alloc, &pids) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return false,
        };
        const own = Effects.ownPid();
        const exited_before = self.exitedCount();
        var changed = true;
        while (changed) {
            changed = false;
            for (pids.items) |pid| {
                if (pid <= 0 or pid == own) continue;
                if (try self.trackLineageProcessWith(pid, Effects)) changed = true;
            }
        }
        self.last_macos_lineage_scan_ms = io_mod.awakeMilliTimestamp();
        if (self.exitedCount() == exited_before) self.macos_exited_unscanned = false;
        return true;
    }

    fn exitedCount(self: *const Tracker) usize {
        var count: usize = 0;
        for (self.processes.items) |process| {
            if (process.exited) count += 1;
        }
        return count;
    }

    pub fn signalAll(self: *Tracker, signal: std.posix.SIG) usize {
        return self.signalProcessesChecked(signal, null).delivered;
    }

    pub fn signalAllChecked(self: *Tracker, signal: std.posix.SIG) DeliverySummary {
        return self.signalProcessesChecked(signal, null);
    }

    pub fn stopAll(self: *Tracker) void {
        self.stopProcessesWith(null, SystemSignalEffects);
    }

    pub fn signalOutsideProcessGroup(
        self: *Tracker,
        signal: std.posix.SIG,
        preserved_group: std.posix.pid_t,
    ) usize {
        return self.signalProcessesChecked(signal, preserved_group).delivered;
    }

    pub fn signalOutsideProcessGroupChecked(
        self: *Tracker,
        signal: std.posix.SIG,
        preserved_group: std.posix.pid_t,
    ) DeliverySummary {
        return self.signalProcessesChecked(signal, preserved_group);
    }

    fn signalProcessesChecked(
        self: *Tracker,
        signal: std.posix.SIG,
        preserved_group: ?std.posix.pid_t,
    ) DeliverySummary {
        return self.signalProcessesWith(
            signal,
            preserved_group,
            SystemSignalEffects,
        );
    }

    fn signalProcessesWith(
        self: *Tracker,
        signal: std.posix.SIG,
        preserved_group: ?std.posix.pid_t,
        comptime Effects: type,
    ) DeliverySummary {
        if (signal != std.posix.SIG.KILL) {
            return self.signalProcessesOnceWith(signal, preserved_group, Effects);
        }
        self.stopProcessesWith(preserved_group, Effects);
        const summary = self.signalProcessesOnceWith(signal, preserved_group, Effects);
        self.resumeStoppedWith(Effects);
        return summary;
    }

    fn stopProcessesWith(
        self: *Tracker,
        preserved_group: ?std.posix.pid_t,
        comptime Effects: type,
    ) void {
        var summary: DeliverySummary = .{};
        if (self.root) |*root| {
            self.signalTrackedProcessWith(root, std.posix.SIG.STOP, preserved_group, &summary, Effects);
        }
        for (self.processes.items) |*process| {
            self.signalTrackedProcessWith(process, std.posix.SIG.STOP, preserved_group, &summary, Effects);
        }
    }

    fn signalProcessesOnceWith(
        self: *Tracker,
        signal: std.posix.SIG,
        preserved_group: ?std.posix.pid_t,
        comptime Effects: type,
    ) DeliverySummary {
        var summary: DeliverySummary = .{};
        var index = self.processes.items.len;
        while (index > 0) {
            index -= 1;
            self.signalTrackedProcessWith(
                &self.processes.items[index],
                signal,
                preserved_group,
                &summary,
                Effects,
            );
        }
        if (self.root) |*root| {
            self.signalTrackedProcessWith(
                root,
                signal,
                preserved_group,
                &summary,
                Effects,
            );
        }
        return summary;
    }

    fn resumeStoppedWith(self: *Tracker, comptime Effects: type) void {
        var summary: DeliverySummary = .{};
        if (self.root) |*root| self.resumeIfStoppedWith(root, &summary, Effects);
        for (self.processes.items) |*process| {
            self.resumeIfStoppedWith(process, &summary, Effects);
        }
    }

    fn resumeIfStoppedWith(
        self: *Tracker,
        process: *TrackedProcess,
        summary: *DeliverySummary,
        comptime Effects: type,
    ) void {
        if (!process.stopped) return;
        process.stopped = false;
        self.signalTrackedProcessWith(process, std.posix.SIG.CONT, null, summary, Effects);
    }

    fn signalTrackedProcessWith(
        self: *Tracker,
        process: *TrackedProcess,
        signal: std.posix.SIG,
        preserved_group: ?std.posix.pid_t,
        summary: *DeliverySummary,
        comptime Effects: type,
    ) void {
        if (process.exited) return;
        const actual = Effects.capture(self.alloc, process.pid) catch |err| {
            if (err != error.ProcessNotFound) summary.incomplete = true;
            return;
        };
        if (!process.identity.eql(actual.identity)) return;
        if (actual.zombie) return;
        const process_group = switch (Effects.processGroup(process.pid)) {
            .found => |value| value,
            .vanished => return,
            .unavailable => {
                summary.incomplete = true;
                return;
            },
        };
        if (!shouldSignalProcess(process_group, preserved_group)) return;
        Effects.send(process.pid, signal) catch |err| switch (err) {
            error.ProcessNotFound => return,
            else => {
                summary.incomplete = true;
                return;
            },
        };
        summary.delivered += 1;
        if (signal == std.posix.SIG.STOP) process.stopped = true;
        if (signal == std.posix.SIG.KILL) process.stopped = false;
    }

    pub fn anyAlive(self: *Tracker) bool {
        if (self.root) |root| {
            const actual: ?ProcessSnapshot = captureSnapshot(self.alloc, root.pid) catch null;
            if (actual) |snapshot| {
                if (root.identity.eql(snapshot.identity) and snapshotIsAlive(snapshot)) return true;
            }
        }
        for (self.processes.items) |process| {
            if (process.exited) continue;
            const actual = captureSnapshot(self.alloc, process.pid) catch continue;
            if (process.identity.eql(actual.identity) and snapshotIsAlive(actual)) return true;
        }
        return false;
    }

    pub fn signalAttached(
        self: *Tracker,
        signal: std.posix.SIG,
        command_session: std.posix.pid_t,
    ) CompletionDelivery {
        return self.signalAttachedWith(signal, command_session, SystemSignalEffects);
    }

    pub fn anyAttachedAlive(
        self: *Tracker,
        command_session: std.posix.pid_t,
    ) bool {
        return self.anyAttachedAliveWith(command_session, SystemSignalEffects);
    }

    fn signalAttachedWith(
        self: *Tracker,
        signal: std.posix.SIG,
        command_session: std.posix.pid_t,
        comptime Effects: type,
    ) CompletionDelivery {
        if (signal != std.posix.SIG.KILL) {
            return self.signalAttachedOnceWith(signal, command_session, Effects);
        }
        self.stopAttachedWith(command_session, Effects);
        const result = self.signalAttachedOnceWith(signal, command_session, Effects);
        self.resumeStoppedWith(Effects);
        return result;
    }

    fn stopAttachedWith(
        self: *Tracker,
        command_session: std.posix.pid_t,
        comptime Effects: type,
    ) void {
        var result: CompletionDelivery = .{};
        if (self.root) |*root| {
            self.signalIfAttachedWith(root, std.posix.SIG.STOP, command_session, &result, Effects);
        }
        for (self.processes.items) |*process| {
            self.signalIfAttachedWith(process, std.posix.SIG.STOP, command_session, &result, Effects);
        }
    }

    fn signalAttachedOnceWith(
        self: *Tracker,
        signal: std.posix.SIG,
        command_session: std.posix.pid_t,
        comptime Effects: type,
    ) CompletionDelivery {
        var result: CompletionDelivery = .{};
        var index = self.processes.items.len;
        while (index > 0) {
            index -= 1;
            self.signalIfAttachedWith(
                &self.processes.items[index],
                signal,
                command_session,
                &result,
                Effects,
            );
        }
        if (self.root) |*root| {
            self.signalIfAttachedWith(root, signal, command_session, &result, Effects);
        }
        return result;
    }

    fn signalIfAttachedWith(
        self: *Tracker,
        process: *TrackedProcess,
        signal: std.posix.SIG,
        command_session: std.posix.pid_t,
        result: *CompletionDelivery,
        comptime Effects: type,
    ) void {
        switch (self.completionStandingWith(process.*, command_session, Effects)) {
            .attached => self.signalTrackedProcessWith(
                process,
                signal,
                null,
                &result.delivery,
                Effects,
            ),
            .detached => result.kept_detached += 1,
            .gone => {},
        }
    }

    fn anyAttachedAliveWith(
        self: *Tracker,
        command_session: std.posix.pid_t,
        comptime Effects: type,
    ) bool {
        if (self.root) |root| {
            if (self.completionStandingWith(root, command_session, Effects) == .attached) return true;
        }
        for (self.processes.items) |process| {
            if (self.completionStandingWith(process, command_session, Effects) == .attached) return true;
        }
        return false;
    }

    fn completionStandingWith(
        self: *Tracker,
        process: TrackedProcess,
        command_session: std.posix.pid_t,
        comptime Effects: type,
    ) CompletionStanding {
        if (process.exited) return .gone;
        const actual = Effects.capture(self.alloc, process.pid) catch |err| switch (err) {
            error.ProcessNotFound => return .gone,
            else => return .attached,
        };
        if (!process.identity.eql(actual.identity) or !snapshotIsAlive(actual)) {
            return .gone;
        }
        return completionStanding(command_session, Effects.session(process.pid));
    }

    fn appendDirectChildren(self: *Tracker, parent: TrackedProcess) !void {
        return self.appendDirectChildrenWith(parent, SystemSignalEffects);
    }

    fn appendDirectChildrenWith(
        self: *Tracker,
        parent: TrackedProcess,
        comptime Effects: type,
    ) !void {
        switch (builtin.target.os.tag) {
            .linux => try self.appendLinuxChildrenWith(parent, Effects),
            .macos => try self.appendMacOSChildrenWith(parent, Effects),
            else => return error.ProcessTreeUnsupported,
        }
    }

    fn appendLinuxChildrenWith(
        self: *Tracker,
        parent: TrackedProcess,
        comptime Effects: type,
    ) !void {
        if (comptime builtin.target.os.tag != .linux) return error.ProcessTreeUnsupported;
        if (!try self.parentIdentityMatchesWith(parent, Effects)) return;
        var tids: std.ArrayList(std.posix.pid_t) = .empty;
        defer tids.deinit(self.alloc);
        try Effects.listTaskIds(self.alloc, parent.pid, &tids);
        for (tids.items) |tid| try self.appendLinuxTaskChildrenWith(parent, tid, Effects);
    }

    fn appendLinuxTaskChildrenWith(
        self: *Tracker,
        parent: TrackedProcess,
        tid: std.posix.pid_t,
        comptime Effects: type,
    ) !void {
        var children: std.ArrayList(std.posix.pid_t) = .empty;
        defer children.deinit(self.alloc);
        try Effects.listTaskChildren(self.alloc, parent.pid, tid, &children);
        if (!try self.parentIdentityMatchesWith(parent, Effects)) return;
        for (children.items) |pid| try self.trackChildWith(pid, parent.pid, Effects);
    }

    fn appendMacOSChildrenWith(
        self: *Tracker,
        parent: TrackedProcess,
        comptime Effects: type,
    ) !void {
        if (comptime builtin.target.os.tag != .macos) return error.ProcessTreeUnsupported;
        if (!try self.parentIdentityMatchesWith(parent, Effects)) return;
        const count = Effects.listChildren(parent.pid, self.macos_child_buffer);
        if (count <= 0) return;
        const child_count = @min(
            @as(usize, @intCast(count)),
            self.macos_child_buffer.len,
        );
        if (!try self.parentIdentityMatchesWith(parent, Effects)) return;
        for (self.macos_child_buffer[0..child_count]) |pid| {
            if (pid > 0) try self.trackChildWith(pid, parent.pid, Effects);
        }
    }

    fn scanSnapshotWith(
        self: *Tracker,
        pid: std.posix.pid_t,
        comptime Effects: type,
    ) !?ProcessSnapshot {
        return Effects.capture(self.alloc, pid) catch |err| {
            if (err == error.ProcessNotFound) return null;
            if (err == error.ProcessIdentityUnavailable) {
                self.noteUnreadable(pid);
                return null;
            }
            return err;
        };
    }

    fn noteUnreadable(self: *Tracker, pid: std.posix.pid_t) void {
        if (!self.scan_incomplete) {
            debug_trace.logf(
                "process_tree",
                "scan skipped a process it cannot read pid={d}",
                .{pid},
            );
        }
        self.scan_incomplete = true;
    }

    fn parentIdentityMatchesWith(
        self: *Tracker,
        parent: TrackedProcess,
        comptime Effects: type,
    ) !bool {
        const snapshot = (try self.scanSnapshotWith(parent.pid, Effects)) orelse return false;
        return parent.identity.eql(snapshot.identity);
    }

    fn trackChildWith(
        self: *Tracker,
        pid: std.posix.pid_t,
        expected_parent_pid: std.posix.pid_t,
        comptime Effects: type,
    ) !void {
        const snapshot = (try self.scanSnapshotWith(pid, Effects)) orelse return;
        if (!snapshotBelongsToParent(snapshot, expected_parent_pid)) return;
        if (self.root) |root| {
            if (root.pid == pid and root.identity.eql(snapshot.identity)) return;
        }
        for (self.processes.items) |*process| {
            if (process.pid != pid) continue;
            if (process.identity.eql(snapshot.identity)) {
                process.exited = false;
                return;
            }
            if (process.exited) continue;
            if (std.meta.activeTag(process.identity) == .macos_unique_id) {
                process.exited = true;
                self.macos_exited_unscanned = true;
                continue;
            }
            process.identity = snapshot.identity;
            return;
        }
        try self.processes.append(self.alloc, .{
            .pid = pid,
            .identity = snapshot.identity,
        });
    }

    fn trackSessionWith(
        self: *Tracker,
        session: std.posix.pid_t,
        summary: *DeliverySummary,
        comptime Effects: type,
    ) !usize {
        var pids: std.ArrayList(std.posix.pid_t) = .empty;
        defer pids.deinit(self.alloc);
        try Effects.list(self.alloc, &pids);
        const own = Effects.ownPid();
        var added: usize = 0;
        next: for (pids.items) |pid| {
            if (pid <= 1 or pid == own or pid == session) continue;
            if (!inSessionWith(pid, session, summary, Effects)) continue;
            const snapshot = Effects.capture(self.alloc, pid) catch |err| {
                if (err == error.OutOfMemory) return err;
                if (err != error.ProcessNotFound) summary.incomplete = true;
                continue;
            };
            if (!inSessionWith(pid, session, summary, Effects)) continue;
            for (self.processes.items) |*process| {
                if (process.pid != pid) continue;
                if (process.identity.eql(snapshot.identity)) continue :next;
                process.identity = snapshot.identity;
                added += 1;
                continue :next;
            }
            try self.processes.append(self.alloc, .{
                .pid = pid,
                .identity = snapshot.identity,
            });
            added += 1;
        }
        return added;
    }

    fn trackLineageProcessWith(
        self: *Tracker,
        pid: std.posix.pid_t,
        comptime Effects: type,
    ) !bool {
        const snapshot: ProcessSnapshot = if (comptime Effects == SystemSignalEffects)
            (Effects.captureLineage(self.alloc, pid, self.macos_root_started_at_us) catch return false) orelse return false
        else blk: {
            const full = Effects.capture(self.alloc, pid) catch return false;
            if (!couldBelongByStart(
                self.macos_root_started_at_us,
                full.started_at_us,
            )) return false;
            break :blk full;
        };
        const identity = snapshot.identity;
        const parent_unique_id = snapshot.parent_unique_id orelse return false;
        if (!self.containsMacOSUniqueId(parent_unique_id) and
            !try self.processHasBoundWitness(pid))
        {
            return false;
        }
        if (self.root) |root| {
            if (root.pid == pid and root.identity.eql(identity)) return false;
        }
        for (self.processes.items) |*process| {
            if (process.pid != pid) continue;
            if (process.identity.eql(identity)) return false;
            if (process.exited) continue;
            if (std.meta.activeTag(process.identity) == .macos_unique_id) {
                process.exited = true;
                self.macos_exited_unscanned = true;
                continue;
            }
            process.identity = identity;
            return true;
        }
        try self.processes.append(self.alloc, .{
            .pid = pid,
            .identity = identity,
        });
        return true;
    }

    pub fn activeProcessCount(self: *const Tracker) usize {
        var count: usize = 0;
        for (self.processes.items) |process| {
            if (!process.exited) count += 1;
        }
        return count;
    }

    pub const macos_lineage_prune_interval_ms: i64 = 250;

    pub fn pruneExited(self: *Tracker) void {
        if (comptime builtin.target.os.tag == .macos) {
            self.pruneMacOSExitedAt(io_mod.awakeMilliTimestamp(), SystemLineageScan);
            return;
        }
        _ = self.compactTrackedProcesses(false);
    }

    pub const SystemLineageScan = struct {
        pub fn run(tracker: *Tracker) !bool {
            return tracker.refreshLineageProcessesWith(SystemSignalEffects);
        }
    };

    fn macosLineageScanDue(self: *const Tracker, now_ms: i64) bool {
        const last_ms = self.last_macos_lineage_scan_ms orelse return true;
        return now_ms -% last_ms >= macos_lineage_prune_interval_ms;
    }

    pub fn pruneMacOSExitedAt(self: *Tracker, now_ms: i64, comptime LineageScan: type) void {
        var any_exited = false;
        for (self.processes.items) |*process| {
            if (process.exited) {
                any_exited = true;
                continue;
            }
            if (checkTrackedProcessAlive(self.alloc, process.*) == .gone) {
                process.exited = true;
                self.macos_exited_unscanned = true;
                any_exited = true;
            }
        }
        if (!any_exited) return;

        if (!self.macos_exited_unscanned) {
            var write_index: usize = 0;
            for (self.processes.items) |process| {
                if (process.exited) continue;
                self.processes.items[write_index] = process;
                write_index += 1;
            }
            self.processes.items.len = write_index;
            return;
        }

        if (!self.macosLineageScanDue(now_ms)) return;
        const exited_before = self.alloc.alloc(bool, self.processes.items.len) catch return;
        defer self.alloc.free(exited_before);
        for (self.processes.items, exited_before) |process, *was_exited| was_exited.* = process.exited;
        const scanned = LineageScan.run(self) catch return;
        if (!scanned) return;
        self.last_macos_lineage_scan_ms = now_ms;

        var marked = false;
        var write_index: usize = 0;
        for (self.processes.items, 0..) |process, index| {
            const was_exited = index < exited_before.len and exited_before[index];
            if (process.exited and !was_exited) marked = true;
            if (was_exited) continue;
            self.processes.items[write_index] = process;
            write_index += 1;
        }
        self.processes.items.len = write_index;
        self.macos_exited_unscanned = marked;
    }

    fn compactTrackedProcesses(
        self: *Tracker,
        comptime sample_activity: bool,
    ) ActivitySample {
        var total: ActivitySample = .{};
        var write_index: usize = 0;
        for (self.processes.items) |process| {
            const result = if (sample_activity)
                sampleTrackedProcessActivity(self.alloc, process)
            else
                checkTrackedProcessAlive(self.alloc, process);
            switch (result) {
                .alive => |sample| {
                    if (sample_activity) {
                        total.cpu_time +|= sample.cpu_time;
                        total.write_bytes +|= sample.write_bytes;
                    }
                    self.processes.items[write_index] = process;
                    write_index += 1;
                },
                .keep_on_error => {
                    self.processes.items[write_index] = process;
                    write_index += 1;
                },
                .gone => {},
            }
        }
        self.processes.items.len = write_index;
        return total;
    }

    pub fn sampleActivity(
        self: *Tracker,
        root_pid: std.posix.pid_t,
        include_root: bool,
    ) ActivitySample {
        if (comptime builtin.target.os.tag != .linux and builtin.target.os.tag != .macos) return .{};
        self.refresh(root_pid) catch {};
        if (comptime builtin.target.os.tag == .macos) {
            self.refreshLineageProcesses() catch {};
        }
        var total: ActivitySample = .{};
        if (include_root) {
            if (self.root) |root| {
                if (root.pid == root_pid) {
                    const sample = sampleProcessActivity(self.alloc, root.pid, root.identity);
                    total.cpu_time +|= sample.cpu_time;
                    total.write_bytes +|= sample.write_bytes;
                }
            }
        }
        const children = self.compactTrackedProcesses(true);
        total.cpu_time +|= children.cpu_time;
        total.write_bytes +|= children.write_bytes;
        return total;
    }

    fn processHasBoundWitness(self: *Tracker, pid: std.posix.pid_t) !bool {
        if (comptime builtin.target.os.tag != .macos) return false;
        const expected = self.darwin_process_witness orelse return false;
        const fd = self.darwin_process_witness_fd orelse return false;
        const actual = captureDarwinPipeIdentity(pid, fd) catch return false;
        return expected.eql(actual);
    }

    fn containsMacOSUniqueId(self: *Tracker, unique_id: u64) bool {
        if (self.root) |root| {
            if (identityHasMacOSUniqueId(root.identity, unique_id)) return true;
        }
        for (self.processes.items) |process| {
            if (identityHasMacOSUniqueId(process.identity, unique_id)) return true;
        }
        return false;
    }
};

const session_end_passes: usize = 16;

pub fn endSession(alloc: Allocator, session: std.posix.pid_t) !DeliverySummary {
    return endSessionWith(alloc, session, SystemSignalEffects);
}

fn endSessionWith(
    alloc: Allocator,
    session: std.posix.pid_t,
    comptime Effects: type,
) !DeliverySummary {
    var summary: DeliverySummary = .{};
    if (session <= 1) return summary;
    const own = Effects.ownPid();
    if (session != own) switch (Effects.session(own)) {
        .found => |own_session| if (own_session == session) return summary,
        .vanished, .unavailable => {
            summary.incomplete = true;
            return summary;
        },
    };
    var tracker = try Tracker.init(alloc);
    defer tracker.deinit();
    for (0..session_end_passes) |_| {
        if (try tracker.trackSessionWith(session, &summary, Effects) == 0) return summary;
        const pass_summary = tracker.signalProcessesWith(std.posix.SIG.KILL, null, Effects);
        summary.delivered += pass_summary.delivered;
        summary.incomplete = summary.incomplete or pass_summary.incomplete;
    }
    summary.incomplete = true;
    return summary;
}

pub fn sessionIsEmpty(alloc: Allocator, session: std.posix.pid_t) !bool {
    return sessionIsEmptyWith(alloc, session, SystemSignalEffects);
}

fn sessionIsEmptyWith(
    alloc: Allocator,
    session: std.posix.pid_t,
    comptime Effects: type,
) !bool {
    if (session <= 1) return false;
    for (0..2) |_| {
        if (try sessionHasLiveMemberWith(alloc, session, Effects)) return false;
    }
    return true;
}

fn sessionHasLiveMemberWith(
    alloc: Allocator,
    session: std.posix.pid_t,
    comptime Effects: type,
) !bool {
    var pids: std.ArrayList(std.posix.pid_t) = .empty;
    defer pids.deinit(alloc);
    try Effects.list(alloc, &pids);
    const own = Effects.ownPid();
    for (pids.items) |pid| {
        if (pid <= 1 or pid == own or pid == session) continue;
        switch (Effects.session(pid)) {
            .found => |value| if (value != session) continue,
            .vanished => continue,
            .unavailable => return true,
        }
        const snapshot = Effects.capture(alloc, pid) catch |err| {
            if (err == error.OutOfMemory) return err;
            if (err == error.ProcessNotFound) continue;
            return true;
        };
        if (!snapshot.zombie) return true;
    }
    return false;
}

fn inSessionWith(
    pid: std.posix.pid_t,
    session: std.posix.pid_t,
    summary: *DeliverySummary,
    comptime Effects: type,
) bool {
    switch (Effects.session(pid)) {
        .found => |value| return value == session,
        .vanished => return false,
        .unavailable => {
            summary.incomplete = true;
            return false;
        },
    }
}

fn identityHasMacOSUniqueId(identity: Identity, unique_id: u64) bool {
    return switch (identity) {
        .macos_unique_id => |actual| actual == unique_id,
        else => false,
    };
}

fn setCloseOnExec(fd: std.posix.fd_t) !void {
    while (true) switch (std.posix.errno(std.posix.system.fcntl(
        fd,
        std.posix.F.SETFD,
        @as(usize, std.posix.FD_CLOEXEC),
    ))) {
        .SUCCESS => return,
        .INTR => continue,
        else => return error.FileControlFailed,
    };
}

fn closeFd(fd: std.posix.fd_t) void {
    switch (std.posix.errno(std.posix.system.close(fd))) {
        .SUCCESS, .INTR => {},
        else => {},
    }
}

fn captureDarwinPipeIdentity(
    pid: std.posix.pid_t,
    fd: std.posix.fd_t,
) !DarwinPipeIdentity {
    if (comptime builtin.target.os.tag != .macos) return error.ProcessTreeUnsupported;
    return captureDarwinPipeIdentityWith(darwin_pidinfo.Libc, pid, fd);
}

fn captureDarwinPipeIdentityWith(
    comptime Raw: type,
    pid: std.posix.pid_t,
    fd: std.posix.fd_t,
) !DarwinPipeIdentity {
    var info: Darwin.PipeFdInfo = undefined;
    const read = darwin_pidinfo.readFd(Raw, pid, fd, Darwin.proc_pid_fd_pipe_info, std.mem.asBytes(&info));
    if (read.len <= 0) {
        return switch (read.errno) {
            .SRCH => error.ProcessNotFound,
            else => error.ProcessIdentityUnavailable,
        };
    }
    if (read.len != @as(c_int, @sizeOf(Darwin.PipeFdInfo))) {
        return error.ProcessIdentityUnavailable;
    }
    return .{
        .handle = info.pipeinfo.pipe_handle,
        .peer_handle = info.pipeinfo.pipe_peerhandle,
    };
}

fn couldBelongByStart(root_started_at_us: ?u64, candidate_started_at_us: ?u64) bool {
    const root = root_started_at_us orelse return true;
    const candidate = candidate_started_at_us orelse return false;
    return candidate >= root;
}

fn darwinStartTimeUs(seconds: u64, microseconds: u64) u64 {
    const scaled = @mulWithOverflow(seconds, @as(u64, std.time.us_per_s));
    if (scaled[1] != 0) return std.math.maxInt(u64);
    const total = @addWithOverflow(scaled[0], microseconds);
    return if (total[1] == 0) total[0] else std.math.maxInt(u64);
}

fn shouldTraverseParent(expected: Identity, actual: Identity) bool {
    return expected.eql(actual);
}

fn snapshotBelongsToParent(
    snapshot: ProcessSnapshot,
    expected_parent_pid: std.posix.pid_t,
) bool {
    return snapshot.parent_pid == expected_parent_pid;
}

fn shouldSignalProcess(
    process_group: ?std.posix.pid_t,
    preserved_group: ?std.posix.pid_t,
) bool {
    const preserved = preserved_group orelse return true;
    const actual = process_group orelse return false;
    return actual != preserved;
}

fn inspectProcessGroup(pid: std.posix.pid_t) ProcessGroupState {
    if (comptime builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) {
        return .unavailable;
    }
    const process_group = getpgid(pid);
    if (process_group >= 0) return .{ .found = process_group };
    return switch (std.c.errno(process_group)) {
        .SRCH => .vanished,
        else => .unavailable,
    };
}

extern "c" fn getpgid(pid: std.posix.pid_t) std.posix.pid_t;

fn inspectSession(pid: std.posix.pid_t) SessionState {
    if (comptime builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) {
        return .unavailable;
    }
    const session = getsid(pid);
    if (session >= 0) return .{ .found = session };
    return switch (std.c.errno(session)) {
        .SRCH => .vanished,
        else => .unavailable,
    };
}

extern "c" fn getsid(pid: std.posix.pid_t) std.posix.pid_t;

fn readLinuxChildrenFile(file: std.Io.File, buffer: []u8) !usize {
    if (comptime builtin.target.os.tag != .linux) return error.ProcessTreeUnsupported;
    while (true) {
        const result = std.posix.system.read(file.handle, buffer.ptr, buffer.len);
        switch (std.posix.errno(result)) {
            .SUCCESS => return @intCast(result),
            .INTR => continue,
            .SRCH, .NOENT => return error.ProcessNotFound,
            else => return error.ProcessTreeInspectionFailed,
        }
    }
}

fn openLinuxProcDir(path: []const u8) !?std.Io.Dir {
    if (comptime builtin.target.os.tag != .linux) return error.ProcessTreeUnsupported;
    const fd = std.posix.openat(std.posix.AT.FDCWD, path, .{
        .ACCMODE = .RDONLY,
        .NOFOLLOW = true,
        .DIRECTORY = true,
        .CLOEXEC = true,
    }, 0) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    return .{ .handle = fd };
}

fn openLinuxProcFile(path: []const u8) !?std.Io.File {
    if (comptime builtin.target.os.tag != .linux) return error.ProcessTreeUnsupported;
    const fd = std.posix.openat(std.posix.AT.FDCWD, path, .{
        .ACCMODE = .RDONLY,
        .NOFOLLOW = true,
        .CLOEXEC = true,
    }, 0) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    return .{
        .handle = fd,
        .flags = .{ .nonblocking = false },
    };
}

fn listProcessIds(alloc: Allocator, out: *std.ArrayList(std.posix.pid_t)) !void {
    switch (builtin.target.os.tag) {
        .linux => try listLinuxProcessIds(alloc, out),
        .macos => try listMacOSProcessIds(alloc, out),
        else => return error.ProcessTreeUnsupported,
    }
}

fn listLinuxProcessIds(alloc: Allocator, out: *std.ArrayList(std.posix.pid_t)) !void {
    if (comptime builtin.target.os.tag != .linux) return error.ProcessTreeUnsupported;
    var proc_dir = (try openLinuxProcDir("/proc")) orelse
        return error.ProcessTreeInspectionFailed;
    defer proc_dir.close(io_mod.getIo());
    var entries = proc_dir.iterateAssumeFirstIteration();
    while (try entries.next(io_mod.getIo())) |entry| {
        const pid = std.fmt.parseInt(std.posix.pid_t, entry.name, 10) catch continue;
        if (pid > 0) try out.append(alloc, pid);
    }
}

fn listMacOSProcessIds(alloc: Allocator, out: *std.ArrayList(std.posix.pid_t)) !void {
    if (comptime builtin.target.os.tag != .macos) return error.ProcessTreeUnsupported;
    return listMacOSProcessIdsWith(LibcAllPids, alloc, out);
}

const LibcAllPids = struct {
    fn count(buffer: ?*anyopaque, buffer_size: c_int) c_int {
        return Darwin.proc_listallpids(buffer, buffer_size);
    }
};

fn listMacOSProcessIdsWith(
    comptime Libproc: type,
    alloc: Allocator,
    out: *std.ArrayList(std.posix.pid_t),
) !void {
    const reported = Libproc.count(null, 0);
    if (reported <= 0) return error.ProcessTreeInspectionFailed;
    const buffer = try alloc.alloc(std.posix.pid_t, @as(usize, @intCast(reported)) + 256);
    defer alloc.free(buffer);
    const count = Libproc.count(
        buffer.ptr,
        @intCast(buffer.len * @sizeOf(std.posix.pid_t)),
    );
    if (count <= 0) return error.ProcessTreeInspectionFailed;
    const pids = buffer[0..@min(@as(usize, @intCast(count)), buffer.len)];
    try out.ensureUnusedCapacity(alloc, pids.len);
    for (pids) |pid| {
        if (pid > 0) out.appendAssumeCapacity(pid);
    }
}

fn darwinGroupMemberIsLive(read: darwin_pidinfo.Read, pbi_status: u32) bool {
    if (read.len <= 0) return read.errno != .SRCH;
    if (read.len != @as(c_int, @sizeOf(Darwin.ProcBsdInfo))) return true;
    return pbi_status != Darwin.process_status_zombie;
}

pub fn darwinProcessGroupLiveMemberCount(pgid: std.posix.pid_t) ?usize {
    if (comptime builtin.target.os.tag != .macos) return null;
    return darwinProcessGroupLiveMemberCountWith(SystemLibproc, pgid);
}

fn darwinProcessGroupLiveMemberCountWith(comptime Libproc: type, pgid: std.posix.pid_t) ?usize {
    if (pgid <= 0) return null;
    var pids: [64]c_int = undefined;
    const bytes = Libproc.listGroupPids(pgid, &pids);
    if (bytes < 0) return null;
    const count: usize = @intCast(@divTrunc(bytes, @sizeOf(c_int)));
    if (count == 0) return 0;
    const filled = @min(count, pids.len);
    var live: usize = 0;
    for (pids[0..filled]) |raw_pid| {
        if (raw_pid <= 0) continue;
        var info: Darwin.ProcBsdInfo = std.mem.zeroes(Darwin.ProcBsdInfo);
        const read = Libproc.pidInfoArg(raw_pid, Darwin.proc_pid_bsd_info, 1, std.mem.asBytes(&info));
        if (darwinGroupMemberIsLive(read, info.pbi_status)) live += 1;
    }
    if (live == 0 and count >= pids.len) return 1;
    return live;
}

pub fn exitedUncollectedSince(pid: std.posix.pid_t, token: process_identity.ProcessInstanceToken) bool {
    if (comptime builtin.target.os.tag != .macos) return false;
    const start = token.macos_start orelse return false;
    var info: Darwin.ProcBsdInfo = undefined;
    const read_len = darwin_pidinfo.Libc.proc_pidinfo(pid, Darwin.proc_pid_bsd_info, 1, &info, @sizeOf(Darwin.ProcBsdInfo));
    if (read_len != @sizeOf(Darwin.ProcBsdInfo)) return false;
    return info.pbi_status == Darwin.process_status_zombie and
        info.pbi_start_tvsec == start.seconds and
        info.pbi_start_tvusec == start.microseconds;
}

pub const ChildEnd = union(enum) {
    exited: u8,
    signaled: u32,
};

extern "c" fn waitid(id_type: c_uint, id: c_uint, info: *std.c.siginfo_t, options: c_int) c_int;

const wait_for_pid: c_uint = 1;
const wait_no_hang: c_int = 0x1;
const wait_exited: c_int = 0x4;
const wait_leave_waitable: c_int = if (builtin.target.os.tag == .linux) 0x1000000 else 0x20;
const child_exited_code: i32 = 1;

pub fn waitUntilExitedUncollected(pid: std.posix.pid_t) !ChildEnd {
    if (comptime builtin.target.os.tag != .linux and builtin.target.os.tag != .macos) {
        return error.ProcessTreeUnsupported;
    }
    var info: std.c.siginfo_t = undefined;
    @memset(std.mem.asBytes(&info), 0);
    while (true) {
        const result = waitid(wait_for_pid, @intCast(pid), &info, wait_exited | wait_leave_waitable);
        switch (std.c.errno(result)) {
            .SUCCESS => break,
            .INTR => continue,
            else => return error.WaitForChildFailed,
        }
    }
    const status: u32 = @bitCast(switch (builtin.target.os.tag) {
        .linux => info.fields.common.second.sigchld.status,
        else => info.status,
    });
    if (info.code == child_exited_code) return .{ .exited = @truncate(status) };
    return .{ .signaled = status };
}

pub fn exitedChildIsUncollected(pid: std.posix.pid_t) bool {
    if (comptime builtin.target.os.tag != .linux and builtin.target.os.tag != .macos) return false;
    var info: std.c.siginfo_t = undefined;
    @memset(std.mem.asBytes(&info), 0);
    const result = waitid(
        wait_for_pid,
        @intCast(pid),
        &info,
        wait_exited | wait_leave_waitable | wait_no_hang,
    );
    if (result != 0) return false;
    const reported = switch (builtin.target.os.tag) {
        .linux => info.fields.common.first.piduid.pid,
        else => info.pid,
    };
    return reported == pid;
}

const CountingAllocator = struct {
    child: Allocator,
    allocs: usize = 0,

    fn allocator(self: *CountingAllocator) Allocator {
        return .{
            .ptr = self,
            .vtable = &.{
                .alloc = alloc,
                .resize = Allocator.noResize,
                .remap = Allocator.noRemap,
                .free = free,
            },
        };
    }

    fn alloc(ptr: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ptr));
        self.allocs += 1;
        return self.child.rawAlloc(len, alignment, ret_addr);
    }

    fn free(ptr: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *CountingAllocator = @ptrCast(@alignCast(ptr));
        self.child.rawFree(memory, alignment, ret_addr);
    }
};

fn captureSnapshot(alloc: Allocator, pid: std.posix.pid_t) !ProcessSnapshot {
    return switch (builtin.target.os.tag) {
        .linux => try captureLinuxSnapshot(alloc, pid),
        .macos => try captureMacOSSnapshot(pid),
        else => error.ProcessTreeUnsupported,
    };
}

const ParsedLinuxStat = struct {
    parent_pid: std.posix.pid_t,
    start_ticks: u64,
    zombie: bool,
    utime_ticks: u64,
    stime_ticks: u64,
    cutime_ticks: u64 = 0,
    cstime_ticks: u64 = 0,
};

fn linuxStatCpuTimeNs(parsed: ParsedLinuxStat, ticks_per_sec: u64) u64 {
    return linuxClockTicksToNs(
        parsed.utime_ticks +| parsed.stime_ticks +| parsed.cutime_ticks +| parsed.cstime_ticks,
        ticks_per_sec,
    );
}

fn parseLinuxStat(stat: []const u8) error{ProcessIdentityUnavailable}!ParsedLinuxStat {
    const close_paren = std.mem.findScalarLast(u8, stat, ')') orelse
        return error.ProcessIdentityUnavailable;
    var fields = std.mem.tokenizeScalar(u8, stat[close_paren + 1 ..], ' ');
    var field_number: usize = 3;
    var parent_pid: ?std.posix.pid_t = null;
    var zombie = false;
    var utime_ticks: u64 = 0;
    var stime_ticks: u64 = 0;
    var cutime_ticks: u64 = 0;
    var cstime_ticks: u64 = 0;
    while (fields.next()) |field| : (field_number += 1) {
        if (field_number == 3) zombie = field.len == 1 and field[0] == 'Z';
        if (field_number == 4) {
            parent_pid = std.fmt.parseInt(std.posix.pid_t, field, 10) catch
                return error.ProcessIdentityUnavailable;
        }
        if (field_number == 14) {
            utime_ticks = std.fmt.parseUnsigned(u64, field, 10) catch 0;
        }
        if (field_number == 15) {
            stime_ticks = std.fmt.parseUnsigned(u64, field, 10) catch 0;
        }
        if (field_number == 16) {
            cutime_ticks = std.fmt.parseUnsigned(u64, field, 10) catch 0;
        }
        if (field_number == 17) {
            cstime_ticks = std.fmt.parseUnsigned(u64, field, 10) catch 0;
        }
        if (field_number == 22) {
            const start_ticks = std.fmt.parseUnsigned(u64, field, 10) catch
                return error.ProcessIdentityUnavailable;
            return .{
                .parent_pid = parent_pid orelse
                    return error.ProcessIdentityUnavailable,
                .start_ticks = start_ticks,
                .zombie = zombie,
                .utime_ticks = utime_ticks,
                .stime_ticks = stime_ticks,
                .cutime_ticks = cutime_ticks,
                .cstime_ticks = cstime_ticks,
            };
        }
    }
    return error.ProcessIdentityUnavailable;
}

fn captureLinuxSnapshot(alloc: Allocator, pid: std.posix.pid_t) !ProcessSnapshot {
    if (comptime builtin.target.os.tag != .linux) return error.ProcessTreeUnsupported;
    const path = try alloc.print("/proc/{d}/stat", .{pid});
    defer alloc.free(path);
    var file = (try openLinuxProcFile(path)) orelse return error.ProcessNotFound;
    defer file.close(io_mod.getIo());
    var buffer: [4096]u8 = undefined;
    const read_len = try readLinuxProcFile(file, &buffer);
    const parsed = try parseLinuxStat(buffer[0..read_len]);
    return .{
        .identity = .{ .linux_start_ticks = parsed.start_ticks },
        .parent_pid = parsed.parent_pid,
        .zombie = parsed.zombie,
        .cpu_time = linuxStatCpuTimeNs(parsed, linuxTicksPerSecond()),
    };
}

fn macOSActivityRawTicks(task_info: ?Darwin.ProcTaskInfo, rusage: ?Darwin.RusageInfoV2) u64 {
    const own_ticks: u64 = if (task_info) |info|
        info.pti_total_user +| info.pti_total_system
    else if (rusage) |ru|
        ru.ri_user_time +| ru.ri_system_time
    else
        0;
    const child_ticks: u64 = if (rusage) |ru|
        ru.ri_child_user_time +| ru.ri_child_system_time
    else
        0;
    return own_ticks +| child_ticks;
}

const TrackedActivityResult = union(enum) {
    alive: ActivitySample,
    keep_on_error,
    gone,
};

fn checkTrackedProcessAlive(
    alloc: Allocator,
    process: TrackedProcess,
) TrackedActivityResult {
    return checkTrackedProcessAliveWith(alloc, process, SystemSignalEffects);
}

fn checkTrackedProcessAliveWith(
    alloc: Allocator,
    process: TrackedProcess,
    comptime Effects: type,
) TrackedActivityResult {
    const snapshot = Effects.capture(alloc, process.pid) catch |err| switch (err) {
        error.ProcessNotFound => return .gone,
        else => return .keep_on_error,
    };
    if (!process.identity.eql(snapshot.identity) or !snapshotIsAlive(snapshot)) return .gone;
    return .{ .alive = .{} };
}

fn sampleTrackedProcessActivity(
    alloc: Allocator,
    process: TrackedProcess,
) TrackedActivityResult {
    return switch (builtin.target.os.tag) {
        .linux => sampleLinuxTrackedActivity(alloc, process.pid, process.identity),
        .macos => sampleMacOSTrackedActivity(process.pid, process.identity),
        else => .keep_on_error,
    };
}

fn sampleLinuxTrackedActivity(
    alloc: Allocator,
    pid: std.posix.pid_t,
    expected_identity: Identity,
) TrackedActivityResult {
    if (comptime builtin.target.os.tag != .linux) return .keep_on_error;
    const snapshot = captureLinuxSnapshot(alloc, pid) catch |err| switch (err) {
        error.ProcessNotFound => return .gone,
        else => return .keep_on_error,
    };
    if (!snapshot.identity.eql(expected_identity)) return .gone;
    return .{ .alive = .{
        .cpu_time = snapshot.cpu_time,
        .write_bytes = readLinuxProcIoWriteBytes(alloc, pid),
    } };
}

fn sampleProcessActivity(
    alloc: Allocator,
    pid: std.posix.pid_t,
    expected_identity: Identity,
) ActivitySample {
    return switch (builtin.target.os.tag) {
        .linux => switch (sampleLinuxTrackedActivity(alloc, pid, expected_identity)) {
            .alive => |sample| sample,
            else => .{},
        },
        .macos => switch (sampleMacOSTrackedActivity(pid, expected_identity)) {
            .alive => |sample| sample,
            else => .{},
        },
        else => .{},
    };
}

fn readLinuxProcIoWriteBytes(alloc: Allocator, pid: std.posix.pid_t) u64 {
    if (comptime builtin.target.os.tag != .linux) return 0;
    const path = alloc.print("/proc/{d}/io", .{pid}) catch return 0;
    defer alloc.free(path);
    var file = (openLinuxProcFile(path) catch return 0) orelse return 0;
    defer file.close(io_mod.getIo());
    var buffer: [1024]u8 = undefined;
    const read_len = readLinuxProcFile(file, &buffer) catch return 0;
    return parseLinuxProcIoWriteBytes(buffer[0..read_len]);
}

fn parseLinuxProcIoWriteBytes(text: []const u8) u64 {
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const prefix = "write_bytes:";
        if (!std.mem.startsWith(u8, line, prefix)) continue;
        const trimmed = std.mem.trim(u8, line[prefix.len..], " \t\r");
        return std.fmt.parseUnsigned(u64, trimmed, 10) catch 0;
    }
    return 0;
}

fn linuxTicksPerSecond() u64 {
    if (comptime builtin.target.os.tag != .linux) return 100;
    const sc_clk_tck: c_int = 2;
    const hz = linuxSysconf(sc_clk_tck);
    if (hz <= 0 or hz > std.time.ns_per_s) return 100;
    return @intCast(hz);
}

extern "c" fn sysconf(name: c_int) c_long;

fn linuxSysconf(name: c_int) c_long {
    if (comptime builtin.target.os.tag != .linux) return 100;
    return sysconf(name);
}

fn linuxClockTicksToNs(ticks: u64, ticks_per_sec: u64) u64 {
    if (ticks == 0 or ticks_per_sec == 0) return 0;
    const ns: u128 = (@as(u128, ticks) * std.time.ns_per_s) / ticks_per_sec;
    return @intCast(@min(ns, std.math.maxInt(u64)));
}

fn machTicksToNs(ticks: u64, numer: u32, denom: u32) u64 {
    if (ticks == 0 or denom == 0) return 0;
    const ns: u128 = (@as(u128, ticks) * numer) / denom;
    return @intCast(@min(ns, std.math.maxInt(u64)));
}

fn sampleMacOSTrackedActivity(
    pid: std.posix.pid_t,
    expected_identity: Identity,
) TrackedActivityResult {
    if (comptime builtin.target.os.tag != .macos) return .keep_on_error;
    const snapshot = captureMacOSSnapshot(pid) catch |err| switch (err) {
        error.ProcessNotFound => return .gone,
        else => return .keep_on_error,
    };
    if (!snapshot.identity.eql(expected_identity) or !snapshotIsAlive(snapshot)) return .gone;
    var task_info: Darwin.ProcTaskInfo = undefined;
    const task_len = darwin_pidinfo.Libc.proc_pidinfo(
        pid,
        Darwin.proc_pid_task_info,
        0,
        &task_info,
        @sizeOf(Darwin.ProcTaskInfo),
    );
    var rusage: Darwin.RusageInfoV2 = undefined;
    const has_rusage = Darwin.proc_pid_rusage(pid, Darwin.rusage_info_v2, &rusage) == 0;
    const raw_ticks = macOSActivityRawTicks(
        if (task_len == @sizeOf(Darwin.ProcTaskInfo)) task_info else null,
        if (has_rusage) rusage else null,
    );
    var timebase: std.c.mach_timebase_info_data = .{ .numer = 1, .denom = 1 };
    if (std.c.mach_timebase_info(&timebase) != 0 or timebase.denom == 0) {
        timebase = .{ .numer = 1, .denom = 1 };
    }
    const cpu_time = machTicksToNs(raw_ticks, timebase.numer, timebase.denom);
    const write_bytes: u64 = if (has_rusage) rusage.ri_diskio_byteswritten else 0;
    return .{ .alive = .{
        .cpu_time = cpu_time,
        .write_bytes = write_bytes,
    } };
}

fn readLinuxProcFile(file: std.Io.File, buffer: []u8) !usize {
    if (comptime builtin.target.os.tag != .linux) return error.ProcessTreeUnsupported;
    while (true) {
        const result = std.posix.system.read(file.handle, buffer.ptr, buffer.len);
        switch (std.posix.errno(result)) {
            .SUCCESS => {
                const read_len: usize = @intCast(result);
                if (read_len == 0) return error.ProcessNotFound;
                return read_len;
            },
            .INTR => continue,
            .SRCH => return error.ProcessNotFound,
            else => return error.ProcessIdentityUnavailable,
        }
    }
}

const SystemLibproc = struct {
    fn listGroupPids(pgid: std.posix.pid_t, buffer: []c_int) c_int {
        return Darwin.proc_listpids(
            Darwin.proc_pgrp_only,
            @intCast(pgid),
            buffer.ptr,
            @intCast(buffer.len * @sizeOf(c_int)),
        );
    }

    fn pidInfo(pid: std.posix.pid_t, flavor: c_int, buffer: []u8) darwin_pidinfo.Read {
        return darwin_pidinfo.read(darwin_pidinfo.Libc, pid, flavor, 0, buffer);
    }

    fn pidInfoArg(pid: std.posix.pid_t, flavor: c_int, arg: u64, buffer: []u8) darwin_pidinfo.Read {
        return darwin_pidinfo.read(darwin_pidinfo.Libc, pid, flavor, arg, buffer);
    }
};

fn readPidInfo(
    comptime Libproc: type,
    pid: std.posix.pid_t,
    flavor: c_int,
    buffer: []u8,
) error{ ProcessNotFound, ProcessIdentityUnavailable }!void {
    const read = Libproc.pidInfo(pid, flavor, buffer);
    if (read.len <= 0) return switch (read.errno) {
        .SRCH => error.ProcessNotFound,
        else => error.ProcessIdentityUnavailable,
    };
    if (read.len != @as(c_int, @intCast(buffer.len))) return error.ProcessIdentityUnavailable;
}

fn captureMacOSSnapshot(pid: std.posix.pid_t) !ProcessSnapshot {
    if (comptime builtin.target.os.tag != .macos) return error.ProcessTreeUnsupported;
    return captureMacOSSnapshotWith(SystemLibproc, pid);
}

fn captureMacOSSnapshotWith(comptime Libproc: type, pid: std.posix.pid_t) !ProcessSnapshot {
    var unique: Darwin.ProcUniqueIdentifierInfo = undefined;
    try readPidInfo(Libproc, pid, Darwin.proc_pid_unique_identifier_info, std.mem.asBytes(&unique));
    var info: Darwin.ProcBsdInfo = undefined;
    try readPidInfo(Libproc, pid, Darwin.proc_pid_bsd_info, std.mem.asBytes(&info));
    return .{
        .identity = .{ .macos_unique_id = unique.p_uniqueid },
        .parent_pid = @intCast(info.pbi_ppid),
        .parent_unique_id = unique.p_puniqueid,
        .started_at_us = darwinStartTimeUs(
            info.pbi_start_tvsec,
            info.pbi_start_tvusec,
        ),
        .zombie = info.pbi_status == Darwin.process_status_zombie,
    };
}

fn captureMacOSLineageSnapshotWith(
    comptime Libproc: type,
    pid: std.posix.pid_t,
    root_started_at_us: ?u64,
) !?ProcessSnapshot {
    var info: Darwin.ProcBsdInfo = undefined;
    try readPidInfo(Libproc, pid, Darwin.proc_pid_bsd_info, std.mem.asBytes(&info));
    const started_at_us = darwinStartTimeUs(
        info.pbi_start_tvsec,
        info.pbi_start_tvusec,
    );
    if (!couldBelongByStart(root_started_at_us, started_at_us)) return null;
    var unique: Darwin.ProcUniqueIdentifierInfo = undefined;
    try readPidInfo(Libproc, pid, Darwin.proc_pid_unique_identifier_info, std.mem.asBytes(&unique));
    return .{
        .identity = .{ .macos_unique_id = unique.p_uniqueid },
        .parent_pid = @intCast(info.pbi_ppid),
        .parent_unique_id = unique.p_puniqueid,
        .started_at_us = started_at_us,
        .zombie = info.pbi_status == Darwin.process_status_zombie,
    };
}

pub fn processIsAlive(alloc: Allocator, pid: std.posix.pid_t) !bool {
    const snapshot = captureSnapshot(alloc, pid) catch |err| switch (err) {
        error.ProcessNotFound => return false,
        else => return err,
    };
    return snapshotIsAlive(snapshot);
}

fn snapshotIsAlive(snapshot: ProcessSnapshot) bool {
    return !snapshot.zombie;
}

pub fn processIsStopped(alloc: Allocator, pid: std.posix.pid_t) !bool {
    return switch (builtin.target.os.tag) {
        .linux => linuxProcessIsStopped(alloc, pid),
        .macos => macOSProcessIsStopped(pid),
        else => error.ProcessTreeUnsupported,
    };
}

fn linuxProcessIsStopped(alloc: Allocator, pid: std.posix.pid_t) !bool {
    if (comptime builtin.target.os.tag != .linux) return error.ProcessTreeUnsupported;
    const task_path = try alloc.print("/proc/{d}/task", .{pid});
    defer alloc.free(task_path);
    var task_dir = (try openLinuxProcDir(task_path)) orelse return true;
    defer task_dir.close(io_mod.getIo());
    var tasks = task_dir.iterateAssumeFirstIteration();
    while (try tasks.next(io_mod.getIo())) |entry| {
        const tid = std.fmt.parseInt(std.posix.pid_t, entry.name, 10) catch continue;
        const path = try alloc.print("/proc/{d}/task/{d}/stat", .{ pid, tid });
        defer alloc.free(path);
        var file = (try openLinuxProcFile(path)) orelse continue;
        defer file.close(io_mod.getIo());
        var buffer: [4096]u8 = undefined;
        const read_len = readLinuxProcFile(file, &buffer) catch |err| switch (err) {
            error.ProcessNotFound => continue,
            else => return err,
        };
        const stat = buffer[0..read_len];
        const close_paren = std.mem.findScalarLast(u8, stat, ')') orelse return error.ProcessIdentityUnavailable;
        if (close_paren + 2 >= stat.len) return error.ProcessIdentityUnavailable;
        if (std.mem.findScalar(u8, "TtZX", stat[close_paren + 2]) == null) return false;
    }
    return true;
}

fn macOSProcessIsStopped(pid: std.posix.pid_t) !bool {
    if (comptime builtin.target.os.tag != .macos) return error.ProcessTreeUnsupported;
    return macOSProcessIsStoppedWith(SystemLibproc, pid);
}

fn macOSProcessIsStoppedWith(comptime Libproc: type, pid: std.posix.pid_t) !bool {
    var info: Darwin.ProcBsdInfo = undefined;
    readPidInfo(Libproc, pid, Darwin.proc_pid_bsd_info, std.mem.asBytes(&info)) catch |err| {
        if (err == error.ProcessNotFound) return true;
        return err;
    };
    return info.pbi_status == Darwin.process_status_stopped or info.pbi_status == Darwin.process_status_zombie;
}

const Darwin = struct {
    const proc_pid_unique_identifier_info: c_int = 17;
    const proc_pid_bsd_info: c_int = darwin_pidinfo.bsd_info_flavor;
    const proc_pid_fd_pipe_info: c_int = 6;
    const proc_pid_task_info: c_int = 4;
    const proc_pgrp_only: u32 = 2;
    const rusage_info_v2: c_int = 2;
    const process_status_stopped: u32 = 4;
    const process_status_zombie: u32 = 5;

    const ProcTaskInfo = extern struct {
        pti_virtual_size: u64,
        pti_resident_size: u64,
        pti_total_user: u64,
        pti_total_system: u64,
        pti_threads_user: u64,
        pti_threads_system: u64,
        pti_policy: i32,
        pti_faults: i32,
        pti_pageins: i32,
        pti_cow_faults: i32,
        pti_messages_sent: i32,
        pti_messages_received: i32,
        pti_syscalls_mach: i32,
        pti_syscalls_unix: i32,
        pti_csw: i32,
        pti_threadnum: i32,
        pti_numrunning: i32,
        pti_priority: i32,
    };

    const RusageInfoV2 = extern struct {
        ri_uuid: [16]u8,
        ri_user_time: u64,
        ri_system_time: u64,
        ri_pkg_idle_wkups: u64,
        ri_interrupt_wkups: u64,
        ri_pageins: u64,
        ri_wired_size: u64,
        ri_resident_size: u64,
        ri_phys_footprint: u64,
        ri_proc_start_abstime: u64,
        ri_proc_exit_abstime: u64,
        ri_child_user_time: u64,
        ri_child_system_time: u64,
        ri_child_pkg_idle_wkups: u64,
        ri_child_interrupt_wkups: u64,
        ri_child_pageins: u64,
        ri_child_elapsed_abstime: u64,
        ri_diskio_bytesread: u64,
        ri_diskio_byteswritten: u64,
    };

    const ProcFileInfo = extern struct {
        fi_openflags: u32,
        fi_status: u32,
        fi_offset: i64,
        fi_type: i32,
        fi_guardflags: u32,
    };

    const VinfoStat = extern struct {
        vst_dev: u32,
        vst_mode: u16,
        vst_nlink: u16,
        vst_ino: u64,
        vst_uid: u32,
        vst_gid: u32,
        vst_atime: i64,
        vst_atimensec: i64,
        vst_mtime: i64,
        vst_mtimensec: i64,
        vst_ctime: i64,
        vst_ctimensec: i64,
        vst_birthtime: i64,
        vst_birthtimensec: i64,
        vst_size: i64,
        vst_blocks: i64,
        vst_blksize: i32,
        vst_flags: u32,
        vst_gen: u32,
        vst_rdev: u32,
        vst_qspare: [2]i64,
    };

    const PipeInfo = extern struct {
        pipe_stat: VinfoStat,
        pipe_handle: u64,
        pipe_peerhandle: u64,
        pipe_status: i32,
        rfu_1: i32,
    };

    const PipeFdInfo = extern struct {
        pfi: ProcFileInfo,
        pipeinfo: PipeInfo,
    };

    const ProcUniqueIdentifierInfo = extern struct {
        p_uuid: [16]u8,
        p_uniqueid: u64,
        p_puniqueid: u64,
        p_idversion: i32,
        p_orig_ppidversion: i32,
        p_reserve2: u64,
        p_reserve3: u64,
    };

    const ProcBsdInfo = darwin_pidinfo.BsdInfo;

    extern "c" fn proc_listchildpids(
        ppid: c_int,
        buffer: ?*anyopaque,
        buffersize: c_int,
    ) c_int;

    extern "c" fn proc_listallpids(
        buffer: ?*anyopaque,
        buffersize: c_int,
    ) c_int;

    extern "c" fn proc_listpids(
        @"type": u32,
        typeinfo: u32,
        buffer: ?*anyopaque,
        buffersize: c_int,
    ) c_int;

    extern "c" fn proc_pid_rusage(
        pid: c_int,
        flavor: c_int,
        buffer: *anyopaque,
    ) c_int;
};
