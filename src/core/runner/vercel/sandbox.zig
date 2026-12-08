const std = @import("std");
const fmt_rt = @import("../../shared/fmt_rt.zig");
const collections = @import("../../shared/collections.zig");
const text_utils = @import("../../shared/text_utils.zig");
const io_mod = @import("../../shared/io.zig");
const debug_trace = @import("../../shared/debug_trace.zig");
const testing = std.testing;
const credentials = @import("credentials.zig");
const transport = @import("transport.zig");
const stream = @import("stream.zig");
const journal = @import("journal.zig");
const reply = @import("reply.zig");
const api = @import("api.zig");
const attempt = @import("attempt.zig");

const Allocator = std.mem.Allocator;

pub const session_timeout_ms: i64 = 2_700_000;
pub const memory_mib_per_vcpu: u32 = 2048;
pub const max_vcpus: u32 = 1024;
pub const max_state_bytes: usize = 16 * 1024;
pub const max_manifest_bytes: usize = 64 * 1024 * 1024;
pub const max_output_bytes: usize = 4 * 1024;
pub const max_detail_bytes: usize = 256;
pub const max_user_bytes: usize = 64;
pub const generation_random_bytes: usize = 16;
pub const max_generation_bytes: usize = 128;

const state_file = "sandbox.json";
const manifest_file = "manifest.json";
const pending_dir = "pending";
const marker_suffix = "/.git/fx-generation";
const no_detail = "no detail";

pub const Error = std.mem.Allocator.Error || error{Refused};

pub fn Outcome(comptime T: type) type {
    return union(enum) {
        ok: T,
        failed: Failure,
    };
}

pub const Failure = struct {
    step: []const u8,
    status: u16,
    detail: []const u8,
};

pub const State = struct {
    name: []const u8,
    session_id: []const u8,
    expires_at_ms: i64,
    vcpus: u32,
    vcpus_requested: ?u32,
};

pub const Generation = enum { kept, reset };

pub const Size = struct {
    wanted: u32,
    now: u32,
};

pub const Rejected = struct {
    wanted: u32,
    detail: []const u8,
};

pub const SizeNote = union(enum) {
    none,
    applies_next_session: Size,
    failed: Rejected,
};

pub const Session = struct {
    state: State,
    generation: Generation,
    size_note: SizeNote,
};

pub const Context = struct {
    alloc: Allocator,
    cancel: *std.atomic.Value(bool),
    base: transport.BaseUrl,
    token: credentials.Token,
    trace: credentials.Trace,
    team_id: []const u8,
    project_id: []const u8,
    name: []const u8,
    repo_root: []const u8,
    state_dir: *io_mod.VerifiedDir,
    vcpus: ?u32 = null,
    patch_failed: bool = false,
    manifest_reset: bool = false,
    pending_cleared: usize = 0,
    failure: Failure = .{ .step = "", .status = 0, .detail = "" },
    generation_override: ?[]const u8 = null,
    journal_set_aside: bool = false,
    mode: attempt.Mode = .remote,
    used: attempt.Used = .{},
    first_use_open: bool = false,
};

pub const Command = struct {
    step: []const u8,
    command: []const u8,
    args: []const []const u8,
    cwd: ?[]const u8 = null,
    sudo: bool = false,
};

pub const Output = struct {
    exit_code: i64,
    stdout: []const u8,
};

pub fn ensure(ctx: *Context) Outcome(Session) {
    return settle(Session, ctx, establish(ctx));
}

pub fn runCommand(ctx: *Context, session: *Session, command: Command, kind: attempt.Step) Outcome(Output) {
    return settle(Output, ctx, runCommandInner(ctx, session, command, kind));
}

pub fn settle(comptime T: type, ctx: *Context, result: Error!T) Outcome(T) {
    const value = result catch |err| return .{ .failed = switch (err) {
        error.Refused => ctx.failure,
        error.OutOfMemory => .{ .step = "sandbox", .status = 0, .detail = "out of memory" },
    } };
    return .{ .ok = value };
}

pub fn establish(ctx: *Context) Error!Session {
    var session: Session = if (try loadState(ctx)) |state| blk: {
        var loaded: Session = .{ .state = state, .generation = .kept, .size_note = .none };
        if (ctx.mode == .remote and state.expires_at_ms <= io_mod.milliTimestamp()) try recover(ctx, &loaded);
        break :blk loaded;
    } else blk: {
        const obtained = try createFirst(ctx);
        var fresh: Session = .{ .state = obtained.state, .generation = .kept, .size_note = .none };
        ctx.first_use_open = obtained.created;
        defer ctx.first_use_open = false;
        fresh.generation = try complete(ctx, &fresh, obtained.created);
        break :blk fresh;
    };
    try applySize(ctx, &session);
    return session;
}

fn runCommandInner(ctx: *Context, session: *Session, command: Command, kind: attempt.Step) Error!Output {
    return execCommand(ctx, session.state.session_id, command) catch |err| {
        if (err != error.Refused) return err;
        switch (attempt.plan(kind, ctx.mode, attempt.statusOutcome(ctx.failure.status), ctx.used)) {
            .resume_session => {
                ctx.used.recovered = true;
                try recover(ctx, session);
                return execCommand(ctx, session.state.session_id, command);
            },
            else => return err,
        }
    };
}

pub fn recover(ctx: *Context, session: *Session) Error!void {
    const obtained = try resumeOrCreate(ctx);
    session.state = obtained.state;
    if (ctx.first_use_open and !obtained.created) return saveState(ctx, session.state);
    session.generation = try complete(ctx, session, obtained.created);
}

const Obtained = struct {
    state: State,
    created: bool,
};

fn createFirst(ctx: *Context) Error!Obtained {
    const created = createSandbox(ctx) catch |err| {
        if (err != error.Refused) return err;
        return switch (ctx.failure.status) {
            409 => resumeOrCreate(ctx),
            400 => if (namesSize(ctx.failure)) err else resumeTakenName(ctx),
            else => err,
        };
    };
    return .{ .state = created, .created = true };
}

fn namesSize(failure: Failure) bool {
    return std.mem.startsWith(u8, failure.detail, "vcpus: ");
}

fn resumeTakenName(ctx: *Context) Error!Obtained {
    const create_failure = ctx.failure;
    const resumed = resumeSandbox(ctx) catch |err| {
        if (err != error.Refused or ctx.failure.status != 404) return err;
        ctx.failure = create_failure;
        return error.Refused;
    };
    return .{ .state = resumed, .created = false };
}

fn resumeOrCreate(ctx: *Context) Error!Obtained {
    const resumed = resumeSandbox(ctx) catch |err| {
        if (err != error.Refused or ctx.failure.status != 404) return err;
        return .{ .state = try createSandbox(ctx), .created = true };
    };
    return .{ .state = resumed, .created = false };
}

fn complete(ctx: *Context, session: *Session, created: bool) Error!Generation {
    try saveState(ctx, session.state);
    if (created) try firstUse(ctx, session);
    return checkGeneration(ctx, session);
}

fn firstUse(ctx: *Context, session: *Session) Error!void {
    try ensureRoot(ctx, session);
    _ = try startGeneration(ctx, session);
}

fn ensureRoot(ctx: *Context, session: *Session) Error!void {
    const who = try runCommandInner(ctx, session, .{ .step = "user", .command = "id", .args = &.{"-un"} }, .user);
    if (who.exit_code != 0) return refuse(ctx, "user", 0, "id -un failed");
    const user = std.mem.trim(u8, who.stdout, " \r\n\t");
    if (!validUser(user)) return refuse(ctx, "user", 0, "the user name is not valid");
    const setup = try runCommandInner(ctx, session, .{
        .step = "setup",
        .command = "bash",
        .args = &.{ "-c", "mkdir -p \"$1\" && chown \"$2\" \"$1\"", "fx", ctx.repo_root, user },
        .sudo = true,
    }, .setup);
    if (setup.exit_code != 0) return refuse(ctx, "setup", 0, "the sandbox folder could not be set up");
}

pub fn prepareIsolatedRoot(ctx: *Context, session: *Session) Error!void {
    try ensureRoot(ctx, session);
    const init = try runCommandInner(ctx, session, .{
        .step = "setup",
        .command = "bash",
        .args = &.{ "-c", "cd \"$1\" && git init -q", "fx", ctx.repo_root },
    }, .setup);
    if (init.exit_code != 0) return refuse(ctx, "setup", 0, "the repository could not be set up");
}

fn startGeneration(ctx: *Context, session: *Session) Error![]const u8 {
    try resetManifest(ctx);
    const generation = try freshGeneration(ctx);
    const write = try runCommandInner(ctx, session, .{
        .step = "generation",
        .command = "bash",
        .args = &.{ "-c", "cd \"$1\" && git init -q && printf %s \"$2\" > .git/fx-generation", "fx", ctx.repo_root, generation },
    }, .generation);
    if (write.exit_code != 0) return refuse(ctx, "generation", 0, "the marker could not be written");
    const fresh = emptyManifestFor(generation);
    try commitManifest(ctx, &fresh);
    return generation;
}

fn checkGeneration(ctx: *Context, session: *Session) Error!Generation {
    const marker = try fmt_rt.allocPrint(ctx.alloc, "{s}{s}", .{ ctx.repo_root, marker_suffix });
    const read = try runCommandInner(ctx, session, .{ .step = "generation", .command = "cat", .args = &.{marker} }, .marker);
    const seen: ?[]const u8 = if (read.exit_code == 0) validGeneration(std.mem.trim(u8, read.stdout, " \r\n\t")) else null;
    const expected = (try readManifest(ctx)).generation;
    if (seen != null and expected != null and std.mem.eql(u8, seen.?, expected.?)) return .kept;
    _ = try startGeneration(ctx, session);
    return .reset;
}

pub fn writeArchive(ctx: *Context, session: *Session, length: u64, source: *std.Io.Reader) Error!transport.Response {
    const path = sessionPath(ctx.alloc, ctx.team_id, session.state.session_id, "fs/write", "") catch |err| return refuseError(ctx, "push", err);
    const headers = [_]std.http.Header{.{ .name = "x-cwd", .value = ctx.repo_root }};
    return stream.callBuffered(ctx.alloc, ctx.cancel, ctx.base, ctx.token, ctx.trace, .{
        .step = "push",
        .method = .POST,
        .path = path,
        .headers = &headers,
        .body = .{ .sized = .{ .len = length, .source = source } },
        .content_type = "application/gzip",
        .limits = stream.fsWriteLimits(length),
    }) catch |err| return refuseError(ctx, "push", err);
}

pub fn cannotOpen(alloc: Allocator, response: transport.Response) bool {
    if (response.status != 400) return false;
    const root = reply.parseRoot(alloc, response.body) catch return false;
    const object = reply.objectOf(root) catch return false;
    const error_object = reply.objectOf(object.get("error") orelse return false) catch return false;
    const stderr = switch (error_object.get("stderr") orelse return false) {
        .string => |text| text,
        else => return false,
    };
    return std.mem.find(u8, stderr, "Cannot open") != null;
}

pub fn repairRoot(ctx: *Context, session: *Session) Error!void {
    try firstUse(ctx, session);
    session.generation = .reset;
}

fn validGeneration(text: []const u8) ?[]const u8 {
    if (text.len == 0 or text.len > max_generation_bytes) return null;
    return text;
}

fn validUser(user: []const u8) bool {
    if (user.len == 0 or user.len > max_user_bytes) return false;
    for (user) |byte| switch (byte) {
        'a'...'z', 'A'...'Z', '0'...'9', '_', '-', '.' => {},
        else => return false,
    };
    return true;
}

const SizeAction = enum { keep, clear_request, patch };

fn sizeAction(wanted: u32, state: State, patch_failed: bool) SizeAction {
    if (wanted == state.vcpus) return if (state.vcpus_requested == null) .keep else .clear_request;
    if (state.vcpus_requested == wanted) return .keep;
    if (patch_failed) return .keep;
    return .patch;
}

fn applySize(ctx: *Context, session: *Session) Error!void {
    const wanted = ctx.vcpus orelse return;
    switch (sizeAction(wanted, session.state, ctx.patch_failed)) {
        .keep => {},
        .clear_request => {
            session.state.vcpus_requested = null;
            try saveState(ctx, session.state);
        },
        .patch => {
            const answer = patchWithRecovery(ctx, session, wanted) catch |err| {
                if (err != error.Refused) return err;
                if (attempt.loginRejected(ctx.failure.status)) return err;
                ctx.patch_failed = true;
                session.size_note = .{ .failed = .{ .wanted = wanted, .detail = ctx.failure.detail } };
                return;
            };
            if (answer.expires_at_ms) |expires| session.state.expires_at_ms = expires;
            session.state.vcpus = answer.vcpus;
            session.state.vcpus_requested = if (answer.vcpus == wanted) null else wanted;
            if (answer.vcpus != wanted) {
                session.size_note = .{ .applies_next_session = .{ .wanted = wanted, .now = answer.vcpus } };
            }
            try saveState(ctx, session.state);
        },
    }
}

fn patchWithRecovery(ctx: *Context, session: *Session, wanted: u32) Error!Answer {
    return patchSize(ctx, wanted) catch |err| {
        if (err != error.Refused) return err;
        switch (attempt.plan(.patch, ctx.mode, attempt.statusOutcome(ctx.failure.status), ctx.used)) {
            .resume_session => {
                ctx.used.recovered = true;
                try recover(ctx, session);
                return patchSize(ctx, wanted);
            },
            else => return err,
        }
    };
}

pub const session_ended_detail = "the session ended before the command started; run it again";
pub const login_rejected_detail = "the login was rejected";

pub fn extendBeforeExec(ctx: *Context, session: *Session) (stream.StreamError || Error)!u16 {
    var status = try extendOnce(ctx, session);
    while (true) {
        if (attempt.loginRejected(status)) return refuse(ctx, "extend", status, login_rejected_detail);
        switch (attempt.plan(.extend, ctx.mode, attempt.statusOutcome(status), ctx.used)) {
            .resume_session => {
                ctx.used.recovered = true;
                try recover(ctx, session);
                status = try extendOnce(ctx, session);
            },
            .refuse => |reason| {
                if (reason == .session_ended) return refuse(ctx, "extend", status, session_ended_detail);
                return status;
            },
            else => return status,
        }
    }
}

fn extendOnce(ctx: *Context, session: *Session) (stream.StreamError || Error)!u16 {
    const status = extendTime(ctx.alloc, ctx.cancel, ctx.base, ctx.token, ctx.trace, ctx.team_id, session.state.session_id) catch |err| switch (err) {
        error.UnsafePathSegment => return refuse(ctx, "extend", 0, api.unsafe_segment_detail),
        else => |other| return other,
    };
    if (status == 404 or status == 410) markGone(ctx);
    return status;
}

pub fn sessionPath(alloc: Allocator, team_id: []const u8, session_id: []const u8, rest: []const u8, query: []const u8) api.PathError![]u8 {
    const session = try api.pathSegment(alloc, session_id);
    defer alloc.free(session);
    const team = try api.escapeComponent(alloc, team_id);
    defer alloc.free(team);
    return fmt_rt.allocPrint(alloc, "/v2/sandboxes/sessions/{s}/{s}?{s}teamId={s}", .{ session, rest, query, team });
}

pub fn commandPath(ctx: *Context, session_id: []const u8) api.PathError![]u8 {
    return sessionPath(ctx.alloc, ctx.team_id, session_id, "cmd", "");
}

pub fn commandIdPath(alloc: Allocator, team_id: []const u8, session_id: []const u8, command_id: []const u8, tail: []const u8, query: []const u8) api.PathError![]u8 {
    const command = try api.pathSegment(alloc, command_id);
    defer alloc.free(command);
    const separator: []const u8 = if (tail.len == 0) "" else "/";
    const rest = try fmt_rt.allocPrint(alloc, "cmd/{s}{s}{s}", .{ command, separator, tail });
    defer alloc.free(rest);
    return sessionPath(alloc, team_id, session_id, rest, query);
}

pub const manifest_temp_prefix = ".manifest.json.tmp.";

pub const extend_below_ms: i64 = 30 * 60 * 1000;
pub const extend_duration_ms: i64 = 30 * 60 * 1000;

const ExtendBody = struct {
    duration: i64,
};

pub fn extendTime(alloc: Allocator, cancel: *std.atomic.Value(bool), base: transport.BaseUrl, token: credentials.Token, trace: credentials.Trace, team_id: []const u8, session_id: []const u8) (stream.StreamError || api.PathError)!u16 {
    const path = try sessionPath(alloc, team_id, session_id, "extend-timeout", "");
    defer alloc.free(path);
    const body = try encodeJson(alloc, ExtendBody{ .duration = extend_duration_ms });
    defer alloc.free(body);
    var source: std.Io.Reader = .fixed(body);
    const response = try stream.callBuffered(alloc, cancel, base, token, trace, .{
        .step = "extend",
        .method = .POST,
        .path = path,
        .body = .{ .sized = .{ .len = body.len, .source = &source } },
        .limits = stream.buffered_limits,
    });
    defer response.deinit(alloc);
    return response.status;
}

const KillBody = struct {
    signal: u8,
};

pub fn killCommand(alloc: Allocator, cancel: *std.atomic.Value(bool), base: transport.BaseUrl, token: credentials.Token, trace: credentials.Trace, team_id: []const u8, session_id: []const u8, id: []const u8, signal: u8, limits: stream.Limits) (stream.StreamError || api.PathError)!u16 {
    const path = try commandIdPath(alloc, team_id, session_id, id, "kill", "");
    defer alloc.free(path);
    const body = try encodeJson(alloc, KillBody{ .signal = signal });
    defer alloc.free(body);
    var source: std.Io.Reader = .fixed(body);
    const response = try stream.callBuffered(alloc, cancel, base, token, trace, .{
        .step = "kill",
        .method = .POST,
        .path = path,
        .body = .{ .sized = .{ .len = body.len, .source = &source } },
        .limits = limits,
    });
    defer response.deinit(alloc);
    return response.status;
}

fn execCommand(ctx: *Context, session_id: []const u8, command: Command) Error!Output {
    const path = commandPath(ctx, session_id) catch |err| return refuseError(ctx, command.step, err);
    const body = try encodeJsonOmitNulls(ctx.alloc, CommandBody{
        .command = command.command,
        .args = command.args,
        .cwd = command.cwd,
        .sudo = if (command.sudo) true else null,
    });
    var source: std.Io.Reader = .fixed(body);
    const line_stream = stream.open(ctx.alloc, ctx.cancel, ctx.base, ctx.token, ctx.trace, .{
        .step = command.step,
        .method = .POST,
        .path = path,
        .body = .{ .sized = .{ .len = body.len, .source = &source } },
        .limits = stream.exec_limits,
    }) catch |err| return refuseError(ctx, command.step, err);
    defer line_stream.close();
    if (line_stream.status != 200) return refuse(ctx, command.step, line_stream.status, "the command was refused");
    return readOutput(ctx, command.step, line_stream);
}

fn readOutput(ctx: *Context, step: []const u8, line_stream: *stream.Stream) Error!Output {
    var stdout: std.ArrayList(u8) = .empty;
    var exit_code: ?i64 = null;
    while (line_stream.nextLine() catch |err| return refuseError(ctx, step, err)) |bytes| {
        switch (try commandLine(ctx, step, bytes)) {
            .output => |chunk| if (std.mem.eql(u8, chunk.stream, "stdout")) {
                if (stdout.items.len + chunk.data.len > max_output_bytes) {
                    return refuse(ctx, step, 0, "the command output is too large");
                }
                try stdout.appendSlice(ctx.alloc, chunk.data);
            },
            .exit => |code| exit_code = code,
            .running => {},
        }
    }
    const code = exit_code orelse return refuse(ctx, step, 0, "the command did not finish");
    return .{ .exit_code = code, .stdout = try stdout.toOwnedSlice(ctx.alloc) };
}

const Chunk = struct {
    stream: []const u8,
    data: []const u8,
};

const Line = union(enum) {
    output: Chunk,
    exit: i64,
    running,
};

fn commandLine(ctx: *Context, step: []const u8, bytes: []const u8) Error!Line {
    return parseLine(ctx.alloc, bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.BadReply => return refuse(ctx, step, 0, "the command output is malformed"),
    };
}

fn parseLine(arena: Allocator, bytes: []const u8) reply.ParseError!Line {
    const object = try reply.objectOf(try reply.parseRoot(arena, bytes));
    if (object.get("command")) |command_value| {
        const command = try reply.objectOf(command_value);
        return switch (command.get("exitCode") orelse return error.BadReply) {
            .integer => |code| .{ .exit = code },
            .null => .running,
            else => error.BadReply,
        };
    }
    const name = switch (object.get("stream") orelse return error.BadReply) {
        .string => |text| text,
        else => return error.BadReply,
    };
    const data = switch (object.get("data") orelse return error.BadReply) {
        .string => |text| text,
        else => return error.BadReply,
    };
    return .{ .output = .{ .stream = name, .data = data } };
}

fn createSandbox(ctx: *Context) Error!State {
    const path = try fmt_rt.allocPrint(ctx.alloc, "/v3/sandboxes?teamId={s}", .{try escaped(ctx, ctx.team_id)});
    const body = try encodeJsonOmitNulls(ctx.alloc, CreateBody{
        .name = ctx.name,
        .projectId = ctx.project_id,
        .timeout = session_timeout_ms,
        .resources = if (ctx.vcpus) |vcpus| .{ .vcpus = vcpus } else null,
    });
    const answer = try answerOf(ctx, "create", try callJson(ctx, "create", .POST, path, body));
    return stateOf(ctx, "create", answer);
}

fn resumeSandbox(ctx: *Context) Error!State {
    const path = try fmt_rt.allocPrint(ctx.alloc, "/v2/sandboxes/{s}?projectId={s}&resume=true&teamId={s}", .{
        try segment(ctx, "resume", ctx.name),
        try escaped(ctx, ctx.project_id),
        try escaped(ctx, ctx.team_id),
    });
    const answer = try answerOf(ctx, "resume", try callJson(ctx, "resume", .GET, path, null));
    return stateOf(ctx, "resume", answer);
}

fn patchSize(ctx: *Context, wanted: u32) Error!Answer {
    if (wanted < 1 or wanted > max_vcpus) return refuse(ctx, "size", 0, "the size is out of range");
    const path = try fmt_rt.allocPrint(ctx.alloc, "/v2/sandboxes/{s}?projectId={s}&teamId={s}", .{
        try segment(ctx, "size", ctx.name),
        try escaped(ctx, ctx.project_id),
        try escaped(ctx, ctx.team_id),
    });
    const body = try sizeBody(ctx.alloc, wanted);
    return answerOf(ctx, "size", try callJson(ctx, "size", .PATCH, path, body));
}

fn sizeBody(alloc: Allocator, wanted: u32) Allocator.Error![]u8 {
    return encodeJson(alloc, SizeBody{ .resources = .{
        .vcpus = wanted,
        .memory = wanted * memory_mib_per_vcpu,
    } });
}

fn stateOf(ctx: *Context, step: []const u8, answer: Answer) Error!State {
    const session_id = answer.session_id orelse return refuse(ctx, step, answer.status, "the answer has no session");
    const expires = answer.expires_at_ms orelse return refuse(ctx, step, answer.status, "the answer has no expiry");
    return .{
        .name = ctx.name,
        .session_id = session_id,
        .expires_at_ms = expires,
        .vcpus = answer.vcpus,
        .vcpus_requested = null,
    };
}

const Answer = struct {
    status: u16 = 0,
    vcpus: u32,
    session_id: ?[]const u8,
    expires_at_ms: ?i64,
};

fn answerOf(ctx: *Context, step: []const u8, response: transport.Response) Error!Answer {
    if (response.status < 200 or response.status > 299) return refuseStatus(ctx, step, response);
    var problem: reply.Problem = .{};
    var answer = parseSandbox(ctx.alloc, response.body, &problem) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.BadReply => {
            const reason = try problem.describe(ctx.alloc);
            return refuse(ctx, step, response.status, try fmt_rt.allocPrint(ctx.alloc, "{s}: the answer is malformed: {s}", .{ step, reason }));
        },
    };
    answer.status = response.status;
    return answer;
}

pub fn refuseStatus(ctx: *Context, step: []const u8, response: transport.Response) Error {
    const message = try errorMessage(ctx.alloc, response.body);
    const names_vcpus = response.status == 400 and
        (std.mem.find(u8, response.body, "vcpus") != null or std.mem.find(u8, response.body, "resources") != null);
    const detail = if (names_vcpus) try fmt_rt.allocPrint(ctx.alloc, "vcpus: {s}", .{message}) else message;
    return refuse(ctx, step, response.status, detail);
}

fn errorMessage(alloc: Allocator, body: []const u8) Allocator.Error![]const u8 {
    const root = reply.parseRoot(alloc, body) catch |err| return detailFallback(err);
    const object = reply.objectOf(root) catch |err| return detailFallback(err);
    const error_value = object.get("error") orelse return no_detail;
    const error_object = reply.objectOf(error_value) catch |err| return detailFallback(err);
    return reply.requiredText(alloc, error_object.get("message"), max_detail_bytes) catch |err| detailFallback(err);
}

fn detailFallback(err: reply.ParseError) Allocator.Error![]const u8 {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.BadReply => no_detail,
    };
}

fn parseSandbox(arena: Allocator, bytes: []const u8, problem: *reply.Problem) reply.ParseError!Answer {
    const root = try reply.rootOf(arena, bytes, problem);
    const sandbox = try reply.objectField(root.get("sandbox"), "sandbox", problem);
    var answer: Answer = .{
        .vcpus = try vcpuCount(sandbox.get("vcpus"), "sandbox.vcpus", problem),
        .session_id = null,
        .expires_at_ms = null,
    };
    if (sandbox.get("expiresAt")) |value| answer.expires_at_ms = try reply.integerField(value, "sandbox.expiresAt", problem);
    if (root.get("session")) |session_value| {
        const session = try reply.objectField(session_value, "session", problem);
        answer.session_id = try api.idField(arena, session.get("id"), "session.id", api.max_id_bytes, problem);
        if (answer.expires_at_ms == null) {
            const started = try reply.integerField(session.get("startedAt"), "session.startedAt", problem);
            const timeout = try reply.integerField(session.get("timeout"), "session.timeout", problem);
            answer.expires_at_ms = std.math.add(i64, started, timeout) catch return problem.fail("session.timeout", .out_of_range);
        }
    }
    return answer;
}

fn integerOf(value: std.json.Value) reply.ParseError!i64 {
    return switch (value) {
        .integer => |integer| integer,
        else => error.BadReply,
    };
}

fn vcpuCount(value: ?std.json.Value, field: []const u8, problem: *reply.Problem) reply.ParseError!u32 {
    const number = try reply.integerField(value, field, problem);
    if (number < 1 or number > max_vcpus) return problem.fail(field, .out_of_range);
    return @intCast(number);
}

fn parseState(arena: Allocator, bytes: []const u8) reply.ParseError!State {
    var problem: reply.Problem = .{};
    const object = try reply.objectOf(try reply.parseRoot(arena, bytes));
    const expires = try integerOf(object.get("expires_at_ms") orelse return error.BadReply);
    if (expires < 0) return error.BadReply;
    const requested: ?u32 = if (object.get("vcpus_requested")) |value| switch (value) {
        .null => null,
        else => try vcpuCount(value, "vcpus_requested", &problem),
    } else null;
    return .{
        .name = try reply.requiredText(arena, object.get("name"), api.max_name_bytes),
        .session_id = try api.idField(arena, object.get("session_id"), "session_id", api.max_id_bytes, &problem),
        .expires_at_ms = expires,
        .vcpus = try vcpuCount(object.get("vcpus"), "vcpus", &problem),
        .vcpus_requested = requested,
    };
}

fn callJson(ctx: *Context, step: []const u8, method: std.http.Method, path: []const u8, body: ?[]const u8) Error!transport.Response {
    var source: std.Io.Reader = .fixed(body orelse "");
    const sent: stream.Body = if (body) |bytes| .{ .sized = .{ .len = bytes.len, .source = &source } } else .none;
    return stream.callBuffered(ctx.alloc, ctx.cancel, ctx.base, ctx.token, ctx.trace, .{
        .step = step,
        .method = method,
        .path = path,
        .body = sent,
    }) catch |err| return refuseError(ctx, step, err);
}

fn escaped(ctx: *Context, text: []const u8) Allocator.Error![]u8 {
    return api.escapeComponent(ctx.alloc, text);
}

fn segment(ctx: *Context, step: []const u8, text: []const u8) Error![]u8 {
    return api.pathSegment(ctx.alloc, text) catch |err| refuseError(ctx, step, err);
}

pub fn refuseError(ctx: *Context, step: []const u8, err: anyerror) Error {
    if (err == error.OutOfMemory) return error.OutOfMemory;
    if (err == error.Refused) return error.Refused;
    if (err == error.Canceled) return refuse(ctx, step, 0, "Cancelled");
    if (err == error.UnsafePathSegment) return refuse(ctx, step, 0, api.unsafe_segment_detail);
    return refuse(ctx, step, 0, @errorName(err));
}

pub fn refuse(ctx: *Context, step: []const u8, status: u16, detail: []const u8) error{Refused} {
    ctx.failure = .{ .step = step, .status = status, .detail = detail };
    if (status == 404 or status == 410) markGone(ctx);
    return error.Refused;
}

pub fn markExpiredIn(state_dir: *io_mod.VerifiedDir, alloc: Allocator) void {
    const bytes = (readVerified(alloc, state_dir, state_file, max_state_bytes) catch return) orelse return;
    var state = parseState(alloc, bytes) catch return;
    state.expires_at_ms = 0;
    const encoded = encodeJson(alloc, state) catch return;
    io_mod.durableReplaceVerified(alloc, state_dir, state_file, encoded) catch return;
}

pub fn markGone(ctx: *Context) void {
    if (ctx.mode != .remote) return;
    markExpiredIn(ctx.state_dir, ctx.alloc);
}

const CreateBody = struct {
    name: []const u8,
    projectId: []const u8,
    persistent: bool = true,
    timeout: i64,
    resources: ?CreateResources = null,
    networkPolicy: ?NetworkBody = null,
};

pub const NetworkBody = struct {
    mode: []const u8,
    allowedDomains: ?[]const []const u8 = null,
};

pub fn createIsolated(ctx: *Context, network: NetworkBody) Error!State {
    const path = try fmt_rt.allocPrint(ctx.alloc, "/v3/sandboxes?teamId={s}", .{try escaped(ctx, ctx.team_id)});
    const body = try encodeJsonOmitNulls(ctx.alloc, CreateBody{
        .name = ctx.name,
        .projectId = ctx.project_id,
        .persistent = false,
        .timeout = session_timeout_ms,
        .resources = if (ctx.vcpus) |vcpus| .{ .vcpus = vcpus } else null,
        .networkPolicy = network,
    });
    const answer = try answerOf(ctx, "create", try callJson(ctx, "create", .POST, path, body));
    return stateOf(ctx, "create", answer);
}

pub fn deleteSandboxNamed(ctx: *Context, name: []const u8) Error!void {
    const path = try fmt_rt.allocPrint(ctx.alloc, "/v2/sandboxes/{s}?projectId={s}&teamId={s}", .{
        try segment(ctx, "delete", name),
        try escaped(ctx, ctx.project_id),
        try escaped(ctx, ctx.team_id),
    });
    const response = try callJson(ctx, "delete", .DELETE, path, null);
    if (response.status < 200 or response.status > 299) return refuseStatus(ctx, "delete", response);
}

pub fn listIsolatedPage(ctx: *Context, prefix: []const u8, cursor: ?[]const u8) Error!transport.Response {
    const team = try escaped(ctx, ctx.team_id);
    const project = try escaped(ctx, ctx.project_id);
    const name_prefix = try escaped(ctx, prefix);
    const path = if (cursor) |next|
        try fmt_rt.allocPrint(ctx.alloc, "/v2/sandboxes?project={s}&sortBy=name&namePrefix={s}&cursor={s}&teamId={s}", .{ project, name_prefix, try escaped(ctx, next), team })
    else
        try fmt_rt.allocPrint(ctx.alloc, "/v2/sandboxes?project={s}&sortBy=name&namePrefix={s}&teamId={s}", .{ project, name_prefix, team });
    return callJson(ctx, "list", .GET, path, null);
}

const CreateResources = struct {
    vcpus: u32,
};

const SizeResources = struct {
    vcpus: u32,
    memory: u32,
};

const SizeBody = struct {
    resources: SizeResources,
};

pub const CommandBody = struct {
    command: []const u8,
    args: []const []const u8,
    cwd: ?[]const u8 = null,
    env: struct {} = .{},
    wait: bool = true,
    logs: bool = true,
    sudo: ?bool = null,
};

fn encodeJson(alloc: Allocator, value: anytype) Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    text_utils.writeJsonCompact(value, &out.writer) catch return error.OutOfMemory;
    return out.written();
}

pub fn encodeJsonOmitNulls(alloc: Allocator, value: anytype) Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    std.json.Stringify.value(value, .{ .emit_null_optional_fields = false }, &out.writer) catch return error.OutOfMemory;
    return out.written();
}

fn loadState(ctx: *Context) Error!?State {
    const bytes = (readVerified(ctx.alloc, ctx.state_dir, state_file, max_state_bytes) catch |err| return refuseError(ctx, "state", err)) orelse return null;
    return parseState(ctx.alloc, bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.BadReply => null,
    };
}

fn saveState(ctx: *Context, state: State) Error!void {
    const bytes = try encodeJson(ctx.alloc, state);
    io_mod.durableReplaceVerified(ctx.alloc, ctx.state_dir, state_file, bytes) catch |err| return refuseError(ctx, "state", err);
}

pub const FileRecord = struct {
    size: u64,
    mtime_ns: i64,
    sha256: []const u8,
};

pub const FileMap = collections.StringArrayMap(FileRecord);

pub const BringBackFile = struct {
    rel: []const u8,
    size: u64,
    mtime_ns: i64,
};

pub const Manifest = struct {
    generation: ?[]const u8,
    files: FileMap,
    excludes: ?[]const u8,
    pending_back: []const []const u8,
    brought: FileMap,
    skipped: []const []const u8,
    bring_back_roots: ?[]const u8,
    pending_sha: ?[]const u8 = null,
    spent_stamps: []const []const u8 = &.{},
};

pub const max_manifest_files: usize = 100_000;
pub const max_back_files: usize = 2_000;
pub const max_back_bytes: u64 = 64 * 1024 * 1024;
pub const max_back_file_bytes: u64 = 64 * 1024 * 1024;
pub const max_pending_names: usize = 10_000;
pub const max_spent_stamps: usize = 10_000;
pub const max_brought_entries: usize = 20_000;
pub const max_repo_path_bytes: usize = 1024;
pub const max_baseline_files: usize = 10_000;
const max_skipped_text_bytes: usize = 128;
const sha256_hex_bytes: usize = 64;

pub fn readManifest(ctx: *Context) Error!Manifest {
    const bytes = (readVerified(ctx.alloc, ctx.state_dir, manifest_file, max_manifest_bytes) catch |err| return refuseError(ctx, "manifest", err)) orelse return emptyManifest();
    return parseManifest(ctx.alloc, bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.BadReply => {
            debug_trace.logf("remote run", "event=manifest_reset what=manifest reason=damaged effect=read_as_empty", .{});
            ctx.manifest_reset = true;
            return emptyManifest();
        },
    };
}

pub fn sizeRefusal(alloc: Allocator, manifest: *const Manifest) Allocator.Error!?[]const u8 {
    return refusalWithin(alloc, manifest, max_manifest_files, max_manifest_bytes);
}

fn refusalWithin(alloc: Allocator, manifest: *const Manifest, max_files: usize, max_bytes: usize) Allocator.Error!?[]const u8 {
    const files = manifest.files.count();
    if (files > max_files) {
        return try fmt_rt.allocPrint(alloc, "{d} files, more than the {d} a sync record can hold", .{ files, max_files });
    }
    const bytes = try encodeManifest(alloc, manifest);
    if (bytes.len > max_bytes) {
        return try fmt_rt.allocPrint(alloc, "{d} files make a sync record of {d} bytes, more than the {d} it can hold", .{ files, bytes.len, max_bytes });
    }
    return null;
}

fn emptyManifestFor(generation: []const u8) Manifest {
    var manifest = emptyManifest();
    manifest.generation = generation;
    return manifest;
}

pub fn emptyManifest() Manifest {
    return .{
        .generation = null,
        .files = .empty,
        .excludes = null,
        .pending_back = &.{},
        .brought = .empty,
        .skipped = &.{},
        .bring_back_roots = null,
    };
}

fn parseManifest(arena: Allocator, bytes: []const u8) reply.ParseError!Manifest {
    if (bytes.len > max_manifest_bytes) return error.BadReply;
    var scanner = std.json.Scanner.initCompleteInput(arena, bytes);
    defer scanner.deinit();
    switch (try nextToken(arena, &scanner)) {
        .object_begin => {},
        else => return error.BadReply,
    }
    var manifest = emptyManifest();
    while (try memberName(arena, &scanner)) |name| {
        try applyMember(arena, &manifest, &scanner, name);
    }
    switch (try nextToken(arena, &scanner)) {
        .end_of_document => {},
        else => return error.BadReply,
    }
    return manifest;
}

const ManifestMember = enum { files, brought, generation, excludes, bring_back_roots, pending_sha, pending_back, skipped, spent_stamps };
const RecordMember = enum { size, mtime_ns, sha256 };

fn applyMember(arena: Allocator, manifest: *Manifest, scanner: *std.json.Scanner, name: []const u8) reply.ParseError!void {
    const member = std.meta.stringToEnum(ManifestMember, name) orelse return skipValue(scanner);
    switch (member) {
        .files => try parseRecords(arena, scanner, &manifest.files),
        .brought => try parseRecords(arena, scanner, &manifest.brought),
        .generation => manifest.generation = try textValue(arena, scanner, max_generation_bytes),
        .excludes => manifest.excludes = try textValue(arena, scanner, sha256_hex_bytes),
        .bring_back_roots => manifest.bring_back_roots = try textValue(arena, scanner, sha256_hex_bytes),
        .pending_sha => manifest.pending_sha = try textValue(arena, scanner, sha256_hex_bytes),
        .pending_back => manifest.pending_back = try textArray(arena, scanner, max_pending_names, max_repo_path_bytes),
        .skipped => manifest.skipped = try textArray(arena, scanner, max_manifest_files, max_skipped_text_bytes),
        .spent_stamps => manifest.spent_stamps = try spentStamps(arena, scanner),
    }
}

const max_stamp_name_bytes: usize = stamp_prefix.len + run_id_hex_bytes;

fn spentStamps(arena: Allocator, scanner: *std.json.Scanner) reply.ParseError![]const []const u8 {
    const names = try textArray(arena, scanner, max_spent_stamps, max_stamp_name_bytes);
    for (names) |name| {
        if (!validStampName(name)) return error.BadReply;
    }
    return names;
}

fn parseRecords(arena: Allocator, scanner: *std.json.Scanner, files: *FileMap) reply.ParseError!void {
    switch (try nextToken(arena, scanner)) {
        .object_begin => {},
        else => return error.BadReply,
    }
    files.clearRetainingCapacity();
    var count: usize = 0;
    while (try memberName(arena, scanner)) |path| {
        count += 1;
        if (count > max_manifest_files) return error.BadReply;
        try files.put(arena, path, try recordOf(arena, scanner));
    }
}

fn recordOf(arena: Allocator, scanner: *std.json.Scanner) reply.ParseError!FileRecord {
    switch (try nextToken(arena, scanner)) {
        .object_begin => {},
        else => return error.BadReply,
    }
    var size: ?u64 = null;
    var mtime_ns: ?i64 = null;
    var sha256: ?[]const u8 = null;
    while (try memberName(arena, scanner)) |name| {
        const member = std.meta.stringToEnum(RecordMember, name) orelse {
            try skipValue(scanner);
            continue;
        };
        switch (member) {
            .size => size = try unsignedToken(try nextToken(arena, scanner)),
            .mtime_ns => mtime_ns = try integerToken(try nextToken(arena, scanner)),
            .sha256 => sha256 = try textValue(arena, scanner, sha256_hex_bytes),
        }
    }
    const digest = sha256 orelse return error.BadReply;
    if (digest.len != sha256_hex_bytes) return error.BadReply;
    return .{
        .size = size orelse return error.BadReply,
        .mtime_ns = mtime_ns orelse return error.BadReply,
        .sha256 = digest,
    };
}

fn textValue(arena: Allocator, scanner: *std.json.Scanner, max: usize) reply.ParseError![]const u8 {
    return textOf(arena, try nextToken(arena, scanner), max);
}

fn textOf(arena: Allocator, token: std.json.Token, max: usize) reply.ParseError![]const u8 {
    const text = switch (token) {
        .string => |value| value,
        .allocated_string => |value| value,
        else => return error.BadReply,
    };
    if (text.len == 0 or text.len > max) return error.BadReply;
    return arena.dupe(u8, text);
}

fn textArray(arena: Allocator, scanner: *std.json.Scanner, max_items: usize, max_bytes: usize) reply.ParseError![]const []const u8 {
    switch (try nextToken(arena, scanner)) {
        .array_begin => {},
        else => return error.BadReply,
    }
    var texts: std.ArrayList([]const u8) = .empty;
    while (true) {
        const token = try nextToken(arena, scanner);
        switch (token) {
            .array_end => return texts.toOwnedSlice(arena),
            else => {},
        }
        if (texts.items.len == max_items) return error.BadReply;
        try texts.append(arena, try textOf(arena, token, max_bytes));
    }
}

fn integerToken(token: std.json.Token) reply.ParseError!i64 {
    const text = switch (token) {
        .number => |value| value,
        .allocated_number => |value| value,
        else => return error.BadReply,
    };
    return std.fmt.parseInt(i64, text, 10) catch error.BadReply;
}

fn unsignedToken(token: std.json.Token) reply.ParseError!u64 {
    const number = try integerToken(token);
    if (number < 0) return error.BadReply;
    return @intCast(number);
}

fn nextToken(arena: Allocator, scanner: *std.json.Scanner) reply.ParseError!std.json.Token {
    return scanner.nextAlloc(arena, .alloc_if_needed) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.BadReply,
    };
}

fn memberName(arena: Allocator, scanner: *std.json.Scanner) reply.ParseError!?[]const u8 {
    switch (try nextToken(arena, scanner)) {
        .object_end => return null,
        .string => |text| return text,
        .allocated_string => |text| return text,
        else => return error.BadReply,
    }
}

fn skipValue(scanner: *std.json.Scanner) reply.ParseError!void {
    scanner.skipValue() catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.BadReply,
    };
}

fn unsignedOf(value: ?std.json.Value) reply.ParseError!u64 {
    const number = try integerOf(value orelse return error.BadReply);
    if (number < 0) return error.BadReply;
    return @intCast(number);
}

pub fn commitManifest(ctx: *Context, manifest: *const Manifest) Error!void {
    if (manifest.generation == null) return refuse(ctx, "manifest", 0, "the manifest has no generation");
    const bytes = try encodeManifest(ctx.alloc, manifest);
    io_mod.durableReplaceVerified(ctx.alloc, ctx.state_dir, manifest_file, bytes) catch |err| return refuseError(ctx, "manifest", err);
}

pub fn encodeManifest(alloc: Allocator, manifest: *const Manifest) Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    writeManifestJson(&out.writer, manifest) catch return error.OutOfMemory;
    return out.written();
}

fn writeManifestJson(w: *std.Io.Writer, manifest: *const Manifest) !void {
    try w.writeAll("{");
    if (manifest.generation) |generation| {
        try w.writeAll("\"generation\":");
        try text_utils.writeJsonCompact(generation, w);
        try w.writeAll(",");
    }
    try w.writeAll("\"pending_back\":");
    try text_utils.writeJsonCompact(manifest.pending_back, w);
    try w.writeAll(",\"spent_stamps\":");
    try text_utils.writeJsonCompact(manifest.spent_stamps, w);
    try w.writeAll(",\"files\":");
    try writeRecords(w, &manifest.files);
    try w.writeAll(",\"brought\":");
    try writeRecords(w, &manifest.brought);
    try w.writeAll(",\"skipped\":");
    try text_utils.writeJsonCompact(manifest.skipped, w);
    if (manifest.excludes) |hex| {
        try w.writeAll(",\"excludes\":");
        try text_utils.writeJsonCompact(hex, w);
    }
    if (manifest.bring_back_roots) |hex| {
        try w.writeAll(",\"bring_back_roots\":");
        try text_utils.writeJsonCompact(hex, w);
    }
    if (manifest.pending_sha) |hex| {
        try w.writeAll(",\"pending_sha\":");
        try text_utils.writeJsonCompact(hex, w);
    }
    try w.writeAll("}");
}

fn writeRecords(w: *std.Io.Writer, files: *const FileMap) !void {
    try w.writeAll("{");
    var first = true;
    var entries = files.iterator();
    while (entries.next()) |entry| {
        if (!first) try w.writeAll(",");
        first = false;
        try text_utils.writeJsonCompact(entry.key_ptr.*, w);
        try w.print(":{{\"size\":{d},\"mtime_ns\":{d},\"sha256\":", .{ entry.value_ptr.size, entry.value_ptr.mtime_ns });
        try text_utils.writeJsonCompact(entry.value_ptr.sha256, w);
        try w.writeAll("}");
    }
    try w.writeAll("}");
}

pub const stamp_prefix = "fx-stamp-";
const run_id_hex_bytes: usize = 16;
const max_pending_bytes: usize = 4 * 1024 * 1024;

pub fn validRunIdHex(run_id: []const u8) bool {
    if (run_id.len != run_id_hex_bytes) return false;
    for (run_id) |byte| switch (byte) {
        '0'...'9', 'a'...'f' => {},
        else => return false,
    };
    return true;
}

pub fn stampName(alloc: Allocator, run_id: []const u8) Allocator.Error![]const u8 {
    return fmt_rt.allocPrint(alloc, "{s}{s}", .{ stamp_prefix, run_id });
}

pub fn validStampName(name: []const u8) bool {
    if (!std.mem.startsWith(u8, name, stamp_prefix)) return false;
    return validRunIdHex(name[stamp_prefix.len..]);
}

pub const PendingWrite = struct {
    run_id: []const u8,
    started_ms: i64,
    baseline: ?[]const BringBackFile,
};

pub const Pending = struct {
    run_id: []const u8,
    stamp: []const u8,
    started_ms: i64,
    baseline: ?[]const BringBackFile,
};

const PendingJson = struct {
    stamp: []const u8,
    started_ms: i64,
    baseline: ?[]const BringBackFile,
};

pub fn writePending(ctx: *Context, write: PendingWrite) Error!void {
    if (!validRunIdHex(write.run_id)) return refuse(ctx, "pending", 0, "the run id is not valid");
    const stamp = try stampName(ctx.alloc, write.run_id);
    var out: std.Io.Writer.Allocating = .init(ctx.alloc);
    std.json.Stringify.value(PendingJson{ .stamp = stamp, .started_ms = write.started_ms, .baseline = write.baseline }, .{}, &out.writer) catch return error.OutOfMemory;
    var dir = io_mod.openOrCreateVerifiedPrivateDir(ctx.state_dir, pending_dir) catch |err| return refuseError(ctx, "pending", err);
    defer dir.close();
    io_mod.durableReplaceVerified(ctx.alloc, &dir, write.run_id, out.written()) catch |err| return refuseError(ctx, "pending", err);
}

pub fn readPending(arena: Allocator, ctx: *Context) Error![]const Pending {
    var dir = (io_mod.openVerifiedPrivateDirIfPresent(ctx.state_dir, pending_dir) catch |err| return refuseError(ctx, "pending", err)) orelse return &.{};
    defer dir.close();
    const io = io_mod.getIo();
    var list: std.ArrayList(Pending) = .empty;
    var entries = dir.dir.iterate();
    while (entries.next(io) catch null) |entry| {
        if (entry.kind != .file or !validRunIdHex(entry.name)) continue;
        const bytes = (readVerified(arena, &dir, entry.name, max_pending_bytes) catch |err| return refuseError(ctx, "pending", err)) orelse continue;
        var parsed = parsePending(arena, bytes) catch continue;
        if (!std.mem.eql(u8, parsed.stamp, try stampName(arena, entry.name))) continue;
        parsed.run_id = try arena.dupe(u8, entry.name);
        try list.append(arena, parsed);
    }
    return list.items;
}

fn parsePending(arena: Allocator, bytes: []const u8) reply.ParseError!Pending {
    const object = try reply.objectOf(try reply.parseRoot(arena, bytes));
    const stamp = try reply.requiredText(arena, object.get("stamp"), stamp_prefix.len + run_id_hex_bytes);
    if (!validStampName(stamp)) return error.BadReply;
    const started_ms = try integerOf(object.get("started_ms") orelse return error.BadReply);
    var baseline: ?[]const BringBackFile = null;
    if (object.get("baseline")) |value| switch (value) {
        .null => {},
        .array => |items| baseline = try baselineOf(arena, items.items),
        else => return error.BadReply,
    };
    return .{ .run_id = "", .stamp = stamp, .started_ms = started_ms, .baseline = baseline };
}

fn baselineOf(arena: Allocator, items: []const std.json.Value) reply.ParseError![]const BringBackFile {
    if (items.len > max_baseline_files) return error.BadReply;
    const files = try arena.alloc(BringBackFile, items.len);
    for (items, files) |item, *file| {
        const object = try reply.objectOf(item);
        file.* = .{
            .rel = try reply.requiredText(arena, object.get("rel"), max_repo_path_bytes),
            .size = try unsignedOf(object.get("size")),
            .mtime_ns = try integerOf(object.get("mtime_ns") orelse return error.BadReply),
        };
    }
    return files;
}

pub fn removePending(ctx: *Context, run_id: []const u8) Error!void {
    var dir = (io_mod.openVerifiedPrivateDirIfPresent(ctx.state_dir, pending_dir) catch |err| return refuseError(ctx, "pending", err)) orelse return;
    defer dir.close();
    dir.dir.deleteFile(io_mod.getIo(), run_id) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return refuseError(ctx, "pending", err),
    };
}

fn resetManifest(ctx: *Context) Error!void {
    const io = io_mod.getIo();
    ctx.state_dir.dir.deleteFile(io, manifest_file) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return refuseError(ctx, "manifest", err),
    };
    ctx.pending_cleared += try pendingCount(ctx);
    ctx.state_dir.dir.deleteTree(io, pending_dir) catch |err| return refuseError(ctx, "pending", err);
}

fn pendingCount(ctx: *Context) Error!usize {
    const io = io_mod.getIo();
    var dir = ctx.state_dir.dir.openDir(io, pending_dir, .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return 0,
        else => return refuseError(ctx, "pending", err),
    };
    defer dir.close(io);
    var count: usize = 0;
    var entries = dir.iterate();
    while (entries.next(io) catch |err| return refuseError(ctx, "pending", err)) |_| count += 1;
    return count;
}

pub fn freshGeneration(ctx: *Context) Allocator.Error![]const u8 {
    if (ctx.generation_override) |text| return text;
    var random_bytes: [generation_random_bytes]u8 = undefined;
    io_mod.getIo().random(&random_bytes);
    const hex = std.fmt.bytesToHex(random_bytes, .lower);
    return ctx.alloc.dupe(u8, &hex);
}

pub fn trimBrought(brought: *FileMap) void {
    if (brought.count() > max_brought_entries) {
        debug_trace.logf("remote run", "event=brought_dropped what=brought count={d} reason=over_cap cap={d}", .{ brought.count() - max_brought_entries, max_brought_entries });
    }
    while (brought.count() > max_brought_entries) brought.orderedRemoveAt(0);
}

pub fn applyBackRecord(alloc: Allocator, manifest: *Manifest, record: journal.Record) Allocator.Error!void {
    const file_record: FileRecord = .{
        .size = record.size,
        .mtime_ns = record.mtime_ns,
        .sha256 = try alloc.dupe(u8, record.sha256),
    };
    switch (record.kind) {
        .files => try manifest.files.put(alloc, record.rel, file_record),
        .brought => {
            _ = manifest.brought.fetchOrderedRemove(record.rel);
            try manifest.brought.put(alloc, record.rel, file_record);
            trimBrought(&manifest.brought);
        },
    }
}

pub fn foldJournal(ctx: *Context) Error!void {
    const bytes = (readVerified(ctx.alloc, ctx.state_dir, journal.file_name, journal.max_bytes) catch |err| return refuseError(ctx, "journal", err)) orelse return;
    const parsed = journal.parse(ctx.alloc, bytes) catch |err| switch (err) {
        error.BadJournal => {
            debug_trace.logf("remote run", "event=journal_set_aside what=journal reason=damaged", .{});
            return setJournalAside(ctx);
        },
        error.OutOfMemory => return error.OutOfMemory,
    };
    var manifest = try readManifest(ctx);
    if (manifest.generation == null) {
        debug_trace.logf("remote run", "event=journal_set_aside what=journal reason=no_manifest_generation", .{});
        return setJournalAside(ctx);
    }
    for (parsed.records) |record| try applyBackRecord(ctx.alloc, &manifest, record);
    try commitManifest(ctx, &manifest);
    journal.remove(ctx.state_dir) catch |err| return refuseError(ctx, "journal", err);
}

fn setJournalAside(ctx: *Context) Error!void {
    ctx.state_dir.dir.rename(journal.file_name, ctx.state_dir.dir, journal.damaged_file_name, io_mod.getIo()) catch |err| return refuseError(ctx, "journal", err);
    ctx.journal_set_aside = true;
}

fn readVerified(alloc: Allocator, dir: *io_mod.VerifiedDir, name: []const u8, max: usize) !?[]u8 {
    var file = io_mod.openExistingReadOnlyRegularFile(dir.dir, name, .no_follow) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer file.close(io_mod.getIo());
    return try io_mod.readFileToEnd(alloc, &file, max);
}

const repo_root = "/vercel/sandbox/repo";

const CountingAllocator = struct {
    child: Allocator,
    held: usize = 0,
    peak: usize = 0,

    const vtable: Allocator.VTable = .{ .alloc = alloc, .resize = resize, .remap = remap, .free = free };

    fn allocator(self: *CountingAllocator) Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    fn grew(self: *CountingAllocator, bytes: usize) void {
        self.held += bytes;
        if (self.held > self.peak) self.peak = self.held;
    }

    fn resized(self: *CountingAllocator, old_len: usize, new_len: usize) void {
        if (new_len >= old_len) {
            self.grew(new_len - old_len);
        } else {
            self.held -= old_len - new_len;
        }
    }

    fn alloc(ptr: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ptr));
        const memory = self.child.rawAlloc(len, alignment, ret_addr) orelse return null;
        self.grew(len);
        return memory;
    }

    fn resize(ptr: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *CountingAllocator = @ptrCast(@alignCast(ptr));
        if (!self.child.rawResize(memory, alignment, new_len, ret_addr)) return false;
        self.resized(memory.len, new_len);
        return true;
    }

    fn remap(ptr: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ptr));
        const moved = self.child.rawRemap(memory, alignment, new_len, ret_addr) orelse return null;
        self.resized(memory.len, new_len);
        return moved;
    }

    fn free(ptr: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *CountingAllocator = @ptrCast(@alignCast(ptr));
        self.child.rawFree(memory, alignment, ret_addr);
        self.held -= memory.len;
    }
};
