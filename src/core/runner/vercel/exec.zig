const std = @import("std");
const fmt_rt = @import("../../shared/fmt_rt.zig");
const io_mod = @import("../../shared/io.zig");
const api = @import("api.zig");
const credentials = @import("credentials.zig");
const reply = @import("reply.zig");
const sandbox = @import("sandbox.zig");
const attempt = @import("attempt.zig");
const debug_trace = @import("../../shared/debug_trace.zig");
const stream = @import("stream.zig");
const transport = @import("transport.zig");

const Allocator = std.mem.Allocator;

pub const cwd_refused_line = "fx: did not run: the sandbox could not prepare the cwd";

pub const wrapper = "for f in .git/fx-delete-*; do [ -f \"$f\" ] || continue; { xargs -0 rm -f -- < \"$f\" && rm -f \"$f\"; } || echo \"fx: could not apply $f\" >&2; done; mkdir -p \"$2\" && touch \"$1\" && sleep 0.05 && cd \"$2\" || { echo '" ++ cwd_refused_line ++ "' >&2; exit 125; }; exec bash -c \"$3\"";

pub const default_timeout_ms: i64 = 18_000_000;
pub const first_line_ms: i64 = 30_000;
pub const reattach_failures_max: u8 = 3;
pub const reattach_pause_ms: i64 = 1_000;
pub const stop_margin_ms: i64 = 200;
pub const extend_every_ms: i64 = 20 * 60 * 1000;
const poll_ns: u64 = 10 * std.time.ns_per_ms;
const max_extend_detail_bytes: usize = 64;
const max_id_bytes: usize = 256;
const max_wait_bytes: usize = 16 * 1024;

pub const Limits = struct {
    first_line_ms: i64 = first_line_ms,
    extend_every_ms: i64 = extend_every_ms,
    reattach_pause_ms: i64 = reattach_pause_ms,
};

pub const Pair = struct {
    name: []const u8,
    value: []const u8,
};

pub const Request = struct {
    root: []const u8,
    cwd: []const u8,
    stamp: []const u8,
    command: []const u8,
    env: []const Pair,
    timeout_ms: ?i64,
    grace_ms: i64,
};

pub const Sinks = struct {
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
};

pub const Outcome = union(enum) {
    exited: u8,
    not_sent: []const u8,
    stopped_unsent,
    stopped: bool,
    unknown: ?[]const u8,
    gone,
    sandbox_refused: sandbox.Failure,
    refused_by_wrapper,
};

const Chunk = struct {
    stream: []const u8,
    data: []const u8,
};

const Exit = struct {
    id: []const u8,
    code: i64,
};

const Line = union(enum) {
    output: Chunk,
    started: []const u8,
    exited: Exit,
};

pub fn parseLine(arena: Allocator, bytes: []const u8) reply.ParseError!Line {
    const object = try reply.objectOf(try reply.parseRoot(arena, bytes));
    if (object.get("command")) |command_value| {
        const command = try reply.objectOf(command_value);
        var ignored: reply.Problem = .{};
        const id = try api.idField(arena, command.get("id"), "command.id", max_id_bytes, &ignored);
        return switch (command.get("exitCode") orelse .null) {
            .integer => |code| .{ .exited = .{ .id = id, .code = code } },
            .null => .{ .started = id },
            else => error.BadReply,
        };
    }
    const name = switch (object.get("stream") orelse return error.BadReply) {
        .string => |text| text,
        else => return error.BadReply,
    };
    if (!std.mem.eql(u8, name, "stdout") and !std.mem.eql(u8, name, "stderr")) return error.BadReply;
    const data = switch (object.get("data") orelse return error.BadReply) {
        .string => |text| text,
        else => return error.BadReply,
    };
    if (data.len > stream.max_log_line_bytes) return error.BadReply;
    return .{ .output = .{ .stream = name, .data = try arena.dupe(u8, data) } };
}

const Written = struct {
    stdout: usize = 0,
    stderr: usize = 0,
};

const Seen = struct {
    written: Written = .{},
    code: ?i64 = null,
    wrapper_refused: bool = false,
};

const Shared = struct {
    stop: *std.atomic.Value(bool),
    stream_cancel: std.atomic.Value(bool) = .init(false),
    sent: std.atomic.Value(bool) = .init(false),
    done: std.atomic.Value(bool) = .init(false),
    id_len: std.atomic.Value(usize) = .init(0),
    id_buf: [max_id_bytes]u8 = undefined,
    exit_seen: std.atomic.Value(bool) = .init(false),
    exec_ended: std.atomic.Value(bool) = .init(false),
    extend_failures: std.atomic.Value(usize) = .init(0),
    extend_detail: [max_extend_detail_bytes]u8 = undefined,
    extend_detail_len: usize = 0,
    mark_dir: ?*io_mod.VerifiedDir = null,
    send_gate: std.atomic.Value(u8) = .init(stream.gate_open),
    base: transport.BaseUrl,
    token: credentials.Token,
    trace: credentials.Trace,
    team_id: []const u8,
    session_id: []const u8,
    stop_budget_ms: i64,
    limits: Limits,

    fn setId(self: *Shared, id: []const u8) void {
        if (id.len > max_id_bytes or self.id_len.load(.acquire) != 0) return;
        @memcpy(self.id_buf[0..id.len], id);
        self.id_len.store(id.len, .release);
    }

    fn knownId(self: *const Shared) ?[]const u8 {
        const len = self.id_len.load(.acquire);
        if (len == 0) return null;
        return self.id_buf[0..len];
    }
};

pub fn stopBudget(grace_ms: i64) i64 {
    return @max(grace_ms - stop_margin_ms, 0);
}

const StopStage = enum { none, wait_id, end_after_15, end_after_9, cancelled };

fn watchLoop(shared: *Shared, io: std.Io) error{Canceled}!void {
    const quarter = @divFloor(shared.stop_budget_ms, 4);
    var sent_at: ?i64 = null;
    var stop_at: ?i64 = null;
    var stage: StopStage = .none;
    var stage_at: i64 = 0;
    var next_extend: i64 = io_mod.milliTimestamp() + shared.limits.extend_every_ms;
    while (!shared.done.load(.acquire)) {
        const now = io_mod.milliTimestamp();
        if (shared.sent.load(.acquire)) {
            if (sent_at == null) sent_at = now;
            if (shared.knownId() == null and now - sent_at.? >= shared.limits.first_line_ms) {
                shared.stream_cancel.store(true, .seq_cst);
            }
        }
        if (stop_at == null and shared.stop.load(.seq_cst)) {
            stop_at = now;
            stage = .wait_id;
            stage_at = now;
        }
        if (stop_at) |started| {
            if (!shared.sent.load(.acquire)) {
                closeSendGate(shared);
            } else switch (stage) {
                .wait_id => if (shared.knownId()) |id| {
                    sendKill(shared, id, 15, quarter);
                    stage = .end_after_15;
                    stage_at = io_mod.milliTimestamp();
                } else if (now - started >= quarter) {
                    shared.stream_cancel.store(true, .seq_cst);
                    stage = .cancelled;
                },
                .end_after_15 => if (streamOver(shared)) {
                    stage = .cancelled;
                } else if (now - stage_at >= quarter) {
                    if (shared.knownId()) |id| sendKill(shared, id, 9, quarter);
                    stage = .end_after_9;
                    stage_at = io_mod.milliTimestamp();
                },
                .end_after_9 => if (streamOver(shared)) {
                    stage = .cancelled;
                } else if (now - stage_at >= quarter) {
                    shared.stream_cancel.store(true, .seq_cst);
                    stage = .cancelled;
                },
                .none, .cancelled => {},
            }
        } else if (shared.knownId() != null and now >= next_extend) {
            extendOnWatch(shared);
            next_extend = io_mod.milliTimestamp() + shared.limits.extend_every_ms;
        }
        try io.sleep(.{ .nanoseconds = @intCast(poll_ns) }, .real);
    }
}

fn streamOver(shared: *const Shared) bool {
    return shared.exit_seen.load(.seq_cst) or shared.exec_ended.load(.seq_cst);
}

fn closeSendGate(shared: *Shared) void {
    if (shared.send_gate.cmpxchgStrong(stream.gate_open, stream.gate_closed, .seq_cst, .seq_cst) == null) {
        shared.stream_cancel.store(true, .seq_cst);
    }
}

fn pauseUnlessStopped(stop: *const std.atomic.Value(bool), ms: i64) void {
    const deadline = io_mod.milliTimestamp() + ms;
    while (!stop.load(.seq_cst) and io_mod.milliTimestamp() < deadline) io_mod.sleep(poll_ns);
}

fn sendKill(shared: *Shared, id: []const u8, signal: u8, total_ms: i64) void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    var never = std.atomic.Value(bool).init(false);
    const status = sandbox.killCommand(
        arena.allocator(),
        &never,
        shared.base,
        shared.token,
        shared.trace,
        shared.team_id,
        shared.session_id,
        id,
        signal,
        .{ .total_ms = total_ms },
    ) catch |err| {
        debug_trace.logf("remote run", "event=kill_failed signal={d} reason={s}", .{ signal, @errorName(err) });
        return;
    };
    if (status < 200 or status > 299) {
        debug_trace.logf("remote run", "event=kill_refused signal={d} status={d}", .{ signal, status });
    }
}

fn extendOnWatch(shared: *Shared) void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    var never = std.atomic.Value(bool).init(false);
    const status = sandbox.extendTime(arena.allocator(), &never, shared.base, shared.token, shared.trace, shared.team_id, shared.session_id) catch |err| {
        noteExtendFailure(shared, @errorName(err));
        return;
    };
    if (status == 404 or status == 410) {
        if (shared.mark_dir) |dir| sandbox.markExpiredIn(dir, arena.allocator());
    }
    if (status < 200 or status > 299) {
        var detail: [max_extend_detail_bytes]u8 = undefined;
        const text = fmt_rt.bufPrint(&detail, "HTTP {d}", .{status}) catch return noteExtendFailure(shared, "HTTP status");
        noteExtendFailure(shared, text);
    }
}

fn noteExtendFailure(shared: *Shared, detail: []const u8) void {
    if (shared.extend_failures.load(.seq_cst) == 0) {
        const n = @min(detail.len, shared.extend_detail.len);
        @memcpy(shared.extend_detail[0..n], detail[0..n]);
        shared.extend_detail_len = n;
    }
    _ = shared.extend_failures.fetchAdd(1, .seq_cst);
}

pub fn writeExtendNote(stderr: *std.Io.Writer, detail: []const u8) void {
    fmt_rt.print(stderr, "fx: could not extend the sandbox time limit: {s}; the run continued\n", .{detail}) catch return;
    stderr.flush() catch {};
}

pub fn runRecovering(ctx: *sandbox.Context, session: *sandbox.Session, request: Request, sinks: Sinks, limits: Limits) Outcome {
    var outcome = run(ctx, session.state.session_id, request, sinks, limits);
    while (true) {
        const refused = switch (outcome) {
            .sandbox_refused => |failure| failure,
            else => return outcome,
        };
        switch (attempt.plan(.exec, ctx.mode, attempt.statusOutcome(refused.status), ctx.used)) {
            .resume_session => {
                ctx.used.recovered = true;
                sandbox.recover(ctx, session) catch |err| return refusedBy(ctx, err);
                outcome = run(ctx, session.state.session_id, request, sinks, limits);
            },
            else => return outcome,
        }
    }
}

fn refusedBy(ctx: *const sandbox.Context, err: anyerror) Outcome {
    if (err == error.Refused) return .{ .sandbox_refused = ctx.failure };
    return .{ .not_sent = @errorName(err) };
}

pub fn run(ctx: *sandbox.Context, session_id: []const u8, request: Request, sinks: Sinks, limits: Limits) Outcome {
    if (ctx.cancel.load(.seq_cst)) return .stopped_unsent;
    const body = encodeBody(ctx.alloc, request) catch return .{ .not_sent = "out of memory" };
    const path = sandbox.commandPath(ctx, session_id) catch |err| return .{ .not_sent = api.pathErrorText(err) };
    var shared: Shared = .{
        .stop = ctx.cancel,
        .base = ctx.base,
        .token = ctx.token,
        .trace = ctx.trace,
        .team_id = ctx.team_id,
        .session_id = session_id,
        .stop_budget_ms = stopBudget(request.grace_ms),
        .limits = limits,
        .mark_dir = if (ctx.mode == .remote) ctx.state_dir else null,
    };
    const io = io_mod.getIo();
    var watch = io.concurrent(watchLoop, .{ &shared, io }) catch return .{ .not_sent = "a task could not start" };
    var seen: Seen = .{};
    const outcome = execOnce(ctx, path, body, &shared, sinks, &seen);
    shared.done.store(true, .release);
    watch.await(io) catch {};
    if (shared.extend_failures.load(.seq_cst) > 0) {
        writeExtendNote(sinks.stderr, shared.extend_detail[0..shared.extend_detail_len]);
    }
    return classifyRefusal(settle(ctx, &shared, outcome, seen), seen);
}

fn classifyRefusal(outcome: Outcome, seen: Seen) Outcome {
    switch (outcome) {
        .exited => |code| return if (code == 125 and seen.wrapper_refused) .refused_by_wrapper else outcome,
        else => return outcome,
    }
}

fn settle(ctx: *sandbox.Context, shared: *Shared, outcome: Outcome, seen: Seen) Outcome {
    if (!ctx.cancel.load(.seq_cst)) return outcome;
    if (!shared.sent.load(.acquire)) {
        if (shared.send_gate.load(.seq_cst) == stream.gate_began) return outcome;
        return .stopped_unsent;
    }
    if (shared.knownId() == null) return .{ .unknown = null };
    return .{ .stopped = seen.code != null };
}

fn execOnce(ctx: *sandbox.Context, path: []const u8, body: []const u8, shared: *Shared, sinks: Sinks, seen: *Seen) Outcome {
    var source: std.Io.Reader = .fixed(body);
    const line_stream = stream.open(ctx.alloc, &shared.stream_cancel, ctx.base, ctx.token, ctx.trace, .{
        .step = "exec",
        .method = .POST,
        .path = path,
        .body = .{ .sized = .{ .len = body.len, .source = &source } },
        .limits = stream.exec_limits,
        .sent = &shared.sent,
        .send_gate = &shared.send_gate,
    }) catch |err| {
        if (!shared.sent.load(.acquire)) return .{ .not_sent = @errorName(err) };
        return .{ .unknown = idText(ctx.alloc, shared) };
    };
    defer line_stream.close();
    if (line_stream.status == 404 or line_stream.status == 410) {
        sandbox.markGone(ctx);
        return .{ .sandbox_refused = .{ .step = "exec", .status = line_stream.status, .detail = sandbox.session_ended_detail } };
    }
    if (attempt.loginRejected(line_stream.status)) {
        return .{ .sandbox_refused = .{ .step = "exec", .status = line_stream.status, .detail = sandbox.login_rejected_detail } };
    }
    if (line_stream.status != 200) return .{ .unknown = idText(ctx.alloc, shared) };
    _ = readLines(ctx.alloc, line_stream, shared, sinks, seen, .{});
    shared.exec_ended.store(true, .seq_cst);
    if (seen.code) |code| return exitOutcome(ctx.alloc, shared, code);
    if (shared.knownId() == null) return .{ .unknown = null };
    if (ctx.cancel.load(.seq_cst)) return .{ .unknown = idText(ctx.alloc, shared) };
    return reattach(ctx, shared, sinks, seen);
}

fn idText(alloc: Allocator, shared: *const Shared) ?[]const u8 {
    const id = shared.knownId() orelse return null;
    return alloc.dupe(u8, id) catch null;
}

fn exitOutcome(alloc: Allocator, shared: *const Shared, code: i64) Outcome {
    if (code < 0 or code > 255) return .{ .unknown = idText(alloc, shared) };
    return .{ .exited = @intCast(code) };
}

fn readLines(alloc: Allocator, line_stream: *stream.Stream, shared: *Shared, sinks: Sinks, seen: *Seen, skip: Written) bool {
    var remaining = skip;
    while (true) {
        const bytes = line_stream.nextLine() catch return false;
        const line = bytes orelse return true;
        switch (parseLine(alloc, line) catch return false) {
            .output => |chunk| emit(sinks, seen, &remaining, chunk),
            .started => |id| shared.setId(id),
            .exited => |exit| {
                shared.setId(exit.id);
                seen.code = exit.code;
                shared.exit_seen.store(true, .seq_cst);
            },
        }
    }
}

fn emit(sinks: Sinks, seen: *Seen, remaining: *Written, chunk: Chunk) void {
    const is_stdout = std.mem.eql(u8, chunk.stream, "stdout");
    if (!is_stdout and std.mem.find(u8, chunk.data, cwd_refused_line) != null) seen.wrapper_refused = true;
    const skip_left: *usize = if (is_stdout) &remaining.stdout else &remaining.stderr;
    const skipped = @min(skip_left.*, chunk.data.len);
    skip_left.* -= skipped;
    const data = chunk.data[skipped..];
    if (data.len == 0) return;
    const writer = if (is_stdout) sinks.stdout else sinks.stderr;
    writer.writeAll(data) catch |err| debug_trace.logf("remote run", "event=output_dropped bytes={d} reason={s}", .{ data.len, @errorName(err) });
    writer.flush() catch |err| debug_trace.logf("remote run", "event=output_flush_failed reason={s}", .{@errorName(err)});
    if (is_stdout) seen.written.stdout += data.len else seen.written.stderr += data.len;
}

const Attempt = enum { done, gone, failed, pending };

fn reattach(ctx: *sandbox.Context, shared: *Shared, sinks: Sinks, seen: *Seen) Outcome {
    const id = shared.knownId() orelse return .{ .unknown = null };
    var failures: u8 = 0;
    while (!ctx.cancel.load(.seq_cst)) {
        switch (reattachOnce(ctx, shared, sinks, seen, id)) {
            .done => return exitOutcome(ctx.alloc, shared, seen.code.?),
            .gone => return .gone,
            .pending => failures = 0,
            .failed => {
                failures += 1;
                if (failures >= reattach_failures_max) return .{ .unknown = idText(ctx.alloc, shared) };
                pauseUnlessStopped(ctx.cancel, shared.limits.reattach_pause_ms);
            },
        }
    }
    return .{ .unknown = idText(ctx.alloc, shared) };
}

fn reattachOnce(ctx: *sandbox.Context, shared: *Shared, sinks: Sinks, seen: *Seen, id: []const u8) Attempt {
    const logs_path = sandbox.commandIdPath(ctx.alloc, ctx.team_id, shared.session_id, id, "logs", "") catch return .failed;
    const logs = stream.open(ctx.alloc, &shared.stream_cancel, ctx.base, ctx.token, ctx.trace, .{
        .step = "reattach",
        .method = .GET,
        .path = logs_path,
        .limits = stream.reattach_limits,
    }) catch return .failed;
    defer logs.close();
    if (logs.status == 404 or logs.status == 410) return .gone;
    if (logs.status != 200) return .failed;
    const logs_ended = readLines(ctx.alloc, logs, shared, sinks, seen, seen.written);
    if (!logs_ended) return .failed;
    if (seen.code != null) return .done;
    return waitForExit(ctx, shared, seen, id);
}

fn waitForExit(ctx: *sandbox.Context, shared: *Shared, seen: *Seen, id: []const u8) Attempt {
    const path = sandbox.commandIdPath(ctx.alloc, ctx.team_id, shared.session_id, id, "", "wait=true&") catch return .failed;
    const wait = stream.open(ctx.alloc, &shared.stream_cancel, ctx.base, ctx.token, ctx.trace, .{
        .step = "wait",
        .method = .GET,
        .path = path,
        .limits = stream.reattach_limits,
    }) catch return .failed;
    defer wait.close();
    if (wait.status == 404 or wait.status == 410) return .failed;
    if (wait.status != 200) return .failed;
    var answer: std.Io.Writer.Allocating = .init(ctx.alloc);
    var chunk: [4096]u8 = undefined;
    while (true) {
        const count = wait.read(&chunk) catch return .failed;
        if (count == 0) break;
        if (answer.written().len + count > max_wait_bytes) return .failed;
        answer.writer.writeAll(chunk[0..count]) catch return .failed;
    }
    const code = exitCodeOf(ctx.alloc, answer.written()) catch return .failed;
    if (code) |value| {
        seen.code = value;
        shared.exit_seen.store(true, .seq_cst);
        return .done;
    }
    return .pending;
}

fn exitCodeOf(arena: Allocator, bytes: []const u8) reply.ParseError!?i64 {
    const object = try reply.objectOf(try reply.parseRoot(arena, bytes));
    const command = try reply.objectOf(object.get("command") orelse return error.BadReply);
    return switch (command.get("exitCode") orelse .null) {
        .integer => |code| code,
        .null => null,
        else => error.BadReply,
    };
}

const Body = struct {
    command: []const u8 = "bash",
    args: []const []const u8,
    cwd: []const u8,
    env: std.json.Value,
    wait: bool = true,
    logs: bool = true,
    timeout: i64,
};

fn encodeBody(alloc: Allocator, request: Request) Allocator.Error![]u8 {
    var env: std.json.ObjectMap = .empty;
    for (request.env) |pair| {
        env.put(alloc, pair.name, .{ .string = pair.value }) catch return error.OutOfMemory;
    }
    const args = [_][]const u8{ "-c", wrapper, "fx", request.stamp, request.cwd, request.command };
    const timeout: i64 = if (request.timeout_ms) |ms| ms + request.grace_ms else default_timeout_ms;
    var out: std.Io.Writer.Allocating = .init(alloc);
    std.json.Stringify.value(Body{
        .args = &args,
        .cwd = request.root,
        .env = .{ .object = env },
        .timeout = timeout,
    }, .{}, &out.writer) catch return error.OutOfMemory;
    return out.written();
}

const testing = std.testing;

fn testRequest(env: []const Pair) Request {
    return .{
        .root = "/w/repo",
        .cwd = "/w/repo/app",
        .stamp = "/w/repo/.git/fx-stamp-run1",
        .command = "echo hi",
        .env = env,
        .timeout_ms = null,
        .grace_ms = 30_000,
    };
}

const RunJob = struct {
    ctx: *sandbox.Context,
    sinks: Sinks,
    limits: Limits,
    grace_ms: i64 = 30_000,
    outcome: ?Outcome = null,

    fn go(job: *RunJob) void {
        var request = testRequest(&.{});
        request.grace_ms = job.grace_ms;
        job.outcome = run(job.ctx, "sess_1", request, job.sinks, job.limits);
    }
};
