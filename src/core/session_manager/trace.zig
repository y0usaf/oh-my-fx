const std = @import("std");
const build_options = @import("build_options");
const schema = @import("schema.zig");
const Io = std.Io;

pub const default_dir = build_options.trace_dir;

pub const Planted = enum {
    none,
    keep_torn_tail,
    rename_before_fsync,
    accept_item_outside_turn,
    skip_flock,
    snapshot_drops_field,
    fork_skips_blob_link,
    repair_marks_child_twice,
    rebuild_resurrects,
};

pub const Trace = struct {
    gpa: std.mem.Allocator,
    io: Io,
    file: Io.File,
    offset: u64 = 0,
    failure: ?anyerror = null,

    pub fn create(gpa: std.mem.Allocator, io: Io, spec: []const u8, case: []const u8) !Trace {
        const cwd = Io.Dir.cwd();
        try cwd.createDirPath(io, build_options.trace_dir);
        var dir = try cwd.openDir(io, build_options.trace_dir, .{});
        defer dir.close(io);
        var name_buffer: [256]u8 = undefined;
        const name = try std.mem.print(&name_buffer, "{s}--{s}.ndjson", .{ spec, case });
        const file = try dir.createFile(io, name, .{ .truncate = true });
        return .{ .gpa = gpa, .io = io, .file = file };
    }

    pub fn append(gpa: std.mem.Allocator, io: Io, path: []const u8) !Trace {
        const file = try Io.Dir.cwd().openFile(io, path, .{ .mode = .read_write });
        errdefer file.close(io);
        return .{ .gpa = gpa, .io = io, .file = file, .offset = try file.length(io) };
    }

    pub fn createAt(gpa: std.mem.Allocator, io: Io, path: []const u8) !Trace {
        const file = try Io.Dir.cwd().createFile(io, path, .{ .truncate = true });
        return .{ .gpa = gpa, .io = io, .file = file };
    }

    pub fn write(t: *Trace, value: anytype) void {
        if (t.failure != null) return;
        t.writeFallible(value) catch |err| {
            t.failure = err;
        };
    }

    fn writeFallible(t: *Trace, value: anytype) !void {
        const json = try std.json.Stringify.valueAlloc(t.gpa, value, .{});
        defer t.gpa.free(json);
        try t.file.writePositionalAll(t.io, json, t.offset);
        t.offset += json.len;
        try t.file.writePositionalAll(t.io, "\n", t.offset);
        t.offset += 1;
    }

    pub fn finish(t: *Trace) !void {
        t.file.close(t.io);
        if (t.failure) |err| return err;
    }
};

pub const SessionLogTracer = struct {
    trace: Trace,
    dir: Io.Dir,
    name: []const u8,
    acked: u64 = 0,

    pub const Status = enum { open, writing, down };

    pub fn step(t: *SessionLogTracer, event: []const u8, durable: u64, status: Status) void {
        const disk = readDisk(t.trace.gpa, t.trace.io, t.dir, t.name) catch |err| {
            t.trace.failure = t.trace.failure orelse err;
            return;
        };
        defer t.trace.gpa.free(disk.seqs);
        if (std.mem.eql(u8, event, "Fsync")) t.acked = durable;
        t.trace.write(.{
            .event = event,
            .log_len = disk.log_len,
            .tail_done = disk.tail_done,
            .seqs = disk.seqs,
            .durable = durable,
            .acked = t.acked,
            .status = @tagName(status),
        });
    }

    pub fn finish(t: *SessionLogTracer) !void {
        return t.trace.finish();
    }
};

const Disk = struct {
    log_len: u64,
    tail_done: bool,
    seqs: []i64,
};

fn readDisk(gpa: std.mem.Allocator, io: Io, dir: Io.Dir, name: []const u8) !Disk {
    const data = try dir.readFileAlloc(io, name, gpa, .limited(64 << 20));
    defer gpa.free(data);
    var seqs: std.ArrayList(i64) = .empty;
    errdefer seqs.deinit(gpa);
    var lines = std.mem.splitScalar(u8, data, '\n');
    var complete: u64 = 0;
    while (lines.next()) |line| {
        if (lines.index == null) break;
        complete += 1;
        const seq: i64 = if (schema.parseHeader(line)) |h|
            std.math.cast(i64, h.seq) orelse -1
        else |_|
            -1;
        try seqs.append(gpa, seq);
    }
    const torn = data.len > 0 and data[data.len - 1] != '\n';
    return .{
        .log_len = complete + @intFromBool(torn),
        .tail_done = !torn,
        .seqs = try seqs.toOwnedSlice(gpa),
    };
}

test "the disk abstraction counts a torn tail and parses seqs" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = std.testing.io;
    try tmp.dir.writeFile(io, .{
        .sub_path = "log",
        .data = "{\"v\":1,\"seq\":1,\"ts\":0,\"kind\":\"item\"}\ngarbage\n{\"v\":1,\"se",
    });
    const disk = try readDisk(std.testing.allocator, io, tmp.dir, "log");
    defer std.testing.allocator.free(disk.seqs);
    try std.testing.expectEqual(@as(u64, 3), disk.log_len);
    try std.testing.expect(!disk.tail_done);
    try std.testing.expectEqualSlices(i64, &.{ 1, -1 }, disk.seqs);
}

const session_mod = @import("session.zig");
const log_mod = @import("log.zig");

pub const TurnTraces = struct {
    gpa: std.mem.Allocator,
    io: Io,
    root: Io.Dir,
    dir: []const u8,
    case: []const u8,
    mutex: Io.Mutex = .init,
    sessions: std.ArrayList(Per) = .empty,
    failure: ?anyerror = null,

    const Per = struct {
        id: []u8,
        path: []u8,
        trace: Trace,
        status: []const u8,
        fresh: bool,
    };

    pub fn observer(t: *TurnTraces) session_mod.Observer {
        return .{ .context = t, .notify = notify };
    }

    pub fn deinit(t: *TurnTraces) void {
        for (t.sessions.items) |*per| {
            t.gpa.free(per.id);
            t.gpa.free(per.path);
        }
        t.sessions.deinit(t.gpa);
    }

    pub fn finish(t: *TurnTraces) !void {
        var first: ?anyerror = t.failure;
        for (t.sessions.items) |*per| per.trace.finish() catch |err| {
            first = first orelse err;
        };
        if (first) |err| return err;
    }

    pub fn pathFor(gpa: std.mem.Allocator, dir: []const u8, case: []const u8, id: []const u8) ![]u8 {
        return gpa.print("{s}/TurnLifecycle--{s}-{s}.ndjson", .{ dir, case, id });
    }

    pub fn adoptAfterKill(t: *TurnTraces, id: []const u8) !void {
        const path = try pathFor(t.gpa, t.dir, t.case, id);
        errdefer t.gpa.free(path);
        const bytes = Io.Dir.cwd().readFileAlloc(t.io, path, t.gpa, .limited(16 << 20)) catch |err| switch (err) {
            error.FileNotFound => {
                t.gpa.free(path);
                return;
            },
            else => return err,
        };
        defer t.gpa.free(bytes);
        var status: []const u8 = "new";
        var fresh = false;
        const trimmed = std.mem.trimEnd(u8, bytes, "\n");
        if (trimmed.len > 0) {
            const last = trimmed[if (std.mem.findScalarLast(u8, trimmed, '\n')) |nl| nl + 1 else 0..];
            const Last = struct { status: []const u8, fresh: bool };
            const parsed = try std.json.parseFromSlice(Last, t.gpa, last, .{ .ignore_unknown_fields = true });
            defer parsed.deinit();
            status = statusName(parsed.value.status);
            fresh = parsed.value.fresh;
        }
        const owned_id = try t.gpa.dupe(u8, id);
        errdefer t.gpa.free(owned_id);
        try t.sessions.ensureUnusedCapacity(t.gpa, 1);
        const trace = try Trace.append(t.gpa, t.io, path);
        errdefer trace.file.close(t.io);
        t.sessions.appendAssumeCapacity(.{
            .id = owned_id,
            .path = path,
            .trace = trace,
            .status = status,
            .fresh = fresh,
        });
        if (std.mem.eql(u8, status, "open")) t.crash(id);
    }

    pub fn traced(t: *TurnTraces) []const Per {
        return t.sessions.items;
    }

    pub fn crash(t: *TurnTraces, id: []const u8) void {
        const per = t.find(id) orelse return;
        if (!std.mem.eql(u8, per.status, "open")) return;
        per.status = "down";
        t.emit(per, "Crash", null, null);
    }

    fn statusName(s: []const u8) []const u8 {
        for ([_][]const u8{ "new", "open", "closed", "down" }) |known| {
            if (std.mem.eql(u8, s, known)) return known;
        }
        return "down";
    }

    fn find(t: *TurnTraces, id: []const u8) ?*Per {
        for (t.sessions.items) |*per| {
            if (std.mem.eql(u8, per.id, id)) return per;
        }
        return null;
    }

    fn start(t: *TurnTraces, id: []const u8) ?*Per {
        if (t.find(id)) |per| return per;
        return t.startFallible(id) catch |err| {
            t.failure = t.failure orelse err;
            return null;
        };
    }

    fn startFallible(t: *TurnTraces, id: []const u8) !*Per {
        try Io.Dir.cwd().createDirPath(t.io, t.dir);
        const path = try pathFor(t.gpa, t.dir, t.case, id);
        errdefer t.gpa.free(path);
        const owned_id = try t.gpa.dupe(u8, id);
        errdefer t.gpa.free(owned_id);
        try t.sessions.ensureUnusedCapacity(t.gpa, 1);
        const trace = try Trace.createAt(t.gpa, t.io, path);
        t.sessions.appendAssumeCapacity(.{ .id = owned_id, .path = path, .trace = trace, .status = "new", .fresh = false });
        return &t.sessions.items[t.sessions.items.len - 1];
    }

    fn notify(context: *anyopaque, session: *session_mod.Session, what: session_mod.Observed) void {
        const t: *TurnTraces = @ptrCast(@alignCast(context));
        t.mutex.lockUncancelable(t.io);
        defer t.mutex.unlock(t.io);
        const is_header = what == .wrote_line and what.wrote_line.cause == .header;
        const per = (if (is_header) t.start(session.id()) else t.find(session.id())) orelse return;
        switch (what) {
            .wrote_line => |w| switch (w.cause) {
                .header => {
                    per.status = "open";
                    t.emit(per, "Create", null, w.seq);
                },
                .host, .workspace_repair => if (specKind(w.kind)) |k| {
                    if (std.mem.eql(u8, k, "start")) per.fresh = false;
                    t.emit(per, "Write", k, w.seq);
                },
                .snapshot, .close, .interrupt_repair, .child_repair => {},
            },
            .reopened => {
                per.status = "open";
                per.fresh = true;
                t.emit(per, "Reopen", null, null);
            },
            .closed => {
                per.status = "closed";
                per.fresh = false;
                t.emit(per, "Close", null, null);
            },
            else => {},
        }
    }

    fn specKind(kind: schema.Kind) ?[]const u8 {
        return switch (kind) {
            .session_created => "created",
            .turn_started => "start",
            .item => "item",
            .compacted => "compacted",
            .turn_committed => "commit",
            .turn_interrupted => "interrupt",
            .turn_cancelling => "mark",
            .set => "set",
            .closed => "closed",
            .snapshot, .child_spawned, .child_finished, .input_accepted, .input_delivered, .input_withdrawn => null,
        };
    }

    fn emit(t: *TurnTraces, per: *Per, event: []const u8, kind: ?[]const u8, upto_seq: ?u64) void {
        var arena_state = std.heap.ArenaAllocator.init(t.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var kinds: std.ArrayList([]const u8) = .empty;
        if (readSessionLog(t.gpa, t.io, t.root, per.id)) |bytes| {
            defer t.gpa.free(bytes);
            var at: usize = 0;
            while (std.mem.findScalarPos(u8, bytes, at, '\n')) |nl| : (at = nl + 1) {
                const header = log_mod.checkLine(bytes[at .. nl + 1]) catch continue;
                if (upto_seq) |limit| if (header.seq > limit) break;
                const k = header.kind orelse continue;
                if (specKind(k)) |name| kinds.append(arena, name) catch return;
            }
        }
        if (kind) |k| {
            per.trace.write(.{ .event = event, .kind = k, .log = kinds.items, .status = per.status, .fresh = per.fresh });
        } else {
            per.trace.write(.{ .event = event, .log = kinds.items, .status = per.status, .fresh = per.fresh });
        }
    }
};

fn readSessionLog(gpa: std.mem.Allocator, io: Io, root: Io.Dir, id: []const u8) ?[]u8 {
    var buf: [300]u8 = undefined;
    const direct = std.mem.print(&buf, "{s}/log.jsonl", .{id}) catch return null;
    if (root.readFileAlloc(io, direct, gpa, .limited(64 << 20))) |bytes| return bytes else |_| {}
    const staged = std.mem.print(&buf, ".tmp/{s}/log.jsonl", .{id}) catch return null;
    return root.readFileAlloc(io, staged, gpa, .limited(64 << 20)) catch null;
}

test "specKind leaves input records out of TurnLifecycle trace kinds" {
    try std.testing.expectEqual(@as(?[]const u8, null), TurnTraces.specKind(.input_accepted));
    try std.testing.expectEqual(@as(?[]const u8, null), TurnTraces.specKind(.input_delivered));
    try std.testing.expectEqual(@as(?[]const u8, null), TurnTraces.specKind(.input_withdrawn));
    try std.testing.expectEqualStrings("item", TurnTraces.specKind(.item).?);
}

test "TurnTraces.adoptAfterKill frees owned memory and closes its trace on allocation failure" {
    const testing_allocator = @import("testing_allocator.zig");
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    const dir_path = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(dir_path);

    const Case = struct {
        fn run(alloc: std.mem.Allocator, run_io: Io, root: Io.Dir, dir: []const u8) !void {
            try root.writeFile(run_io, .{
                .sub_path = "TurnLifecycle--adopt-s1.ndjson",
                .data = "{\"event\":\"Create\",\"log\":[\"created\"],\"status\":\"open\",\"fresh\":false}\n",
            });
            var tracer: TurnTraces = .{
                .gpa = alloc,
                .io = run_io,
                .root = root,
                .dir = dir,
                .case = "adopt",
            };
            defer tracer.deinit();
            try tracer.adoptAfterKill("s1");
            try tracer.finish();
        }
    };
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, Case.run, .{ io, tmp.dir, dir_path });
}
