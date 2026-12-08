const std = @import("std");
const builtin = @import("builtin");
const cache_warming = @import("cache_warming.zig");
const gateway_step = @import("gateway_step.zig");
const auth_runtime = @import("../../auth/auth_runtime.zig");
const agent_stream_provider = @import("../stream_provider.zig");
const types = @import("../../shared/types.zig");
const io_mod = @import("../../shared/io.zig");
const debug_trace = @import("../../shared/debug_trace.zig");

const Allocator = std.mem.Allocator;

pub const ArmInput = struct {
    provider: agent_stream_provider.Provider,
    model: []const u8,
    session_id: ?[]const u8,
    agent_trace: agent_stream_provider.AgentTrace,
    body: []const u8,
    api_key: []const u8,
    credential_source: ?types.CredentialSource,
    account_id: ?[]const u8,
    gateway_team: ?[]const u8,
    started_ms: i64,
};

const Snapshot = struct {
    provider: agent_stream_provider.Provider,
    model: []u8,
    session_id: ?[]u8,
    trace_kind: agent_stream_provider.AgentTrace.Kind,
    parent_session_id: ?[]u8,
    ping_body: []u8,
    api_key: []u8,
    credential_source: ?types.CredentialSource,
    account_id: ?[]u8,
    gateway_team: ?[]u8,

    fn create(alloc: Allocator, input: ArmInput) !*Snapshot {
        const ping_body = try pingBody(alloc, input.body) orelse return error.NoReplyLimit;
        errdefer alloc.free(ping_body);
        const model = try alloc.dupe(u8, input.model);
        errdefer alloc.free(model);
        const session_id = if (input.session_id) |value| try alloc.dupe(u8, value) else null;
        errdefer if (session_id) |value| alloc.free(value);
        const parent_session_id = if (input.agent_trace.parent_session_id) |value| try alloc.dupe(u8, value) else null;
        errdefer if (parent_session_id) |value| alloc.free(value);
        const api_key = try alloc.dupe(u8, input.api_key);
        errdefer {
            std.crypto.secureZero(u8, api_key);
            alloc.free(api_key);
        }
        const account_id = if (input.account_id) |value| try alloc.dupe(u8, value) else null;
        errdefer if (account_id) |value| alloc.free(value);
        const gateway_team = if (input.gateway_team) |value| try alloc.dupe(u8, value) else null;
        errdefer if (gateway_team) |value| alloc.free(value);
        const snapshot = try alloc.create(Snapshot);
        snapshot.* = .{
            .provider = input.provider,
            .model = model,
            .session_id = session_id,
            .trace_kind = input.agent_trace.kind,
            .parent_session_id = parent_session_id,
            .ping_body = ping_body,
            .api_key = api_key,
            .credential_source = input.credential_source,
            .account_id = account_id,
            .gateway_team = gateway_team,
        };
        return snapshot;
    }

    fn destroy(self: *Snapshot, alloc: Allocator) void {
        alloc.free(self.model);
        if (self.session_id) |value| alloc.free(value);
        if (self.parent_session_id) |value| alloc.free(value);
        alloc.free(self.ping_body);
        std.crypto.secureZero(u8, self.api_key);
        alloc.free(self.api_key);
        if (self.account_id) |value| alloc.free(value);
        if (self.gateway_team) |value| alloc.free(value);
        alloc.destroy(self);
    }
};

const threads = !builtin.single_threaded;

const max_ping_ms: i64 = 60_000;

pub const Warmer = struct {
    mutex: std.Io.Mutex = .init,
    changed: std.Io.Condition = .init,
    task: ?std.Io.Future(void) = null,
    closing: bool = false,
    timing: cache_warming.Timing,
    state: cache_warming.State = .{},
    plan: cache_warming.Plan = .idle,
    armed: ?*Snapshot = null,
    sending: ?*Snapshot = null,
    usage: ?types.Usage = null,
    cancel: std.atomic.Value(bool) = .init(false),

    pub fn create() !*Warmer {
        const warmer = try std.heap.c_allocator.create(Warmer);
        warmer.* = .{ .timing = timingFromEnvironment() };
        return warmer;
    }

    pub fn destroy(self: *Warmer) void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        self.closing = true;
        self.cancel.store(true, .release);
        self.changed.signal(io);
        self.mutex.unlock(io);
        if (self.task) |*task| task.await(io);
        const alloc = std.heap.c_allocator;
        if (self.armed) |snapshot| snapshot.destroy(alloc);
        if (self.usage) |usage| {
            debug_trace.logf("cache_warming", "event=usage_dropped reason=closed read={d} write={d} output={d}", .{
                usage.cache_read_tokens orelse 0, usage.cache_write_tokens orelse 0, usage.output_tokens orelse 0,
            });
        }
        alloc.destroy(self);
    }

    pub fn arm(self: *Warmer, input: ArmInput) void {
        if (comptime !threads) return;
        const alloc = std.heap.c_allocator;
        const snapshot = Snapshot.create(alloc, input) catch |err| {
            debug_trace.logf("cache_warming", "event=not_armed model={s} err={s}", .{ input.model, @errorName(err) });
            self.disarm("not_armed");
            return;
        };
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.closing) {
            snapshot.destroy(alloc);
            return;
        }
        self.replaceArmed(snapshot);
        const now_ms = io_mod.milliTimestamp();
        self.apply(.{ .armed = .{ .now_ms = now_ms, .started_ms = input.started_ms } });
        debug_trace.logf("cache_warming", "event=armed model={s} generation={d} body_bytes={d} started_ms={d} age_ms={d}", .{
            input.model, self.state.generation, input.body.len, input.started_ms, now_ms - input.started_ms,
        });
        if (self.task == null and self.state.armed) {
            self.task = std.Io.concurrent(io, taskMain, .{self}) catch |err| spawn: {
                debug_trace.logf("cache_warming", "event=task_unavailable err={s}", .{@errorName(err)});
                self.apply(.{ .disarmed = .{ .now_ms = now_ms } });
                break :spawn null;
            };
        }
        self.changed.signal(io);
    }

    pub fn disarm(self: *Warmer, why: []const u8) void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const was_armed = self.state.armed;
        self.apply(.{ .disarmed = .{ .now_ms = io_mod.milliTimestamp() } });
        if (was_armed) debug_trace.logf("cache_warming", "event=disarmed why={s} pings={d}", .{ why, self.state.pings });
        self.changed.signal(io);
    }

    pub fn takeUsage(self: *Warmer) ?types.Usage {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        defer self.usage = null;
        return self.usage;
    }

    fn apply(self: *Warmer, event: cache_warming.Event) void {
        self.plan = cache_warming.step(&self.state, self.timing, event);
        switch (self.plan) {
            .stopped => |reason| {
                if (reason != .disarmed) debug_trace.logf("cache_warming", "event=stopped reason={s} pings={d}", .{ @tagName(reason), self.state.pings });
            },
            else => {},
        }
        if (!self.state.armed) self.replaceArmed(null);
    }

    fn replaceArmed(self: *Warmer, snapshot: ?*Snapshot) void {
        const old = self.armed;
        self.armed = snapshot;
        if (old) |replaced| if (replaced != self.sending) replaced.destroy(std.heap.c_allocator);
    }

    fn taskMain(self: *Warmer) void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        while (!self.closing) {
            switch (self.plan) {
                .wait_until => |at_ms| {
                    const now_ms = io_mod.milliTimestamp();
                    if (now_ms < at_ms) {
                        self.changed.waitTimeout(io, &self.mutex, .{ .duration = .{
                            .raw = .fromMilliseconds(at_ms - now_ms),
                            .clock = .awake,
                        } }) catch |err| switch (err) {
                            error.Timeout => {},
                            error.Canceled => return,
                        };
                        continue;
                    }
                    self.apply(.{ .woke = .{ .now_ms = now_ms } });
                },
                .ping => |generation| self.ping(generation),
                .idle, .wait_for_answer, .stopped => self.changed.waitUncancelable(io, &self.mutex),
            }
        }
    }

    fn ping(self: *Warmer, generation: u64) void {
        const io = io_mod.getIo();
        const snapshot = self.armed orelse {
            self.apply(.{ .answered = .{ .now_ms = io_mod.milliTimestamp(), .generation = generation, .outcome = .failed } });
            return;
        };
        self.sending = snapshot;
        const started_ms = self.state.in_flight_started_ms;
        debug_trace.logf("cache_warming", "event=ping model={s} generation={d} ping={d}", .{ snapshot.model, generation, self.state.pings });
        self.mutex.unlock(io);
        const answer = self.sendPingWithStoredCredential(snapshot, generation);
        self.mutex.lockUncancelable(io);
        self.sending = null;
        if (snapshot != self.armed) snapshot.destroy(std.heap.c_allocator);
        if (answer.usage) |usage| {
            if (self.usage) |*pending| pending.add(usage) else self.usage = usage;
        }
        const now_ms = io_mod.milliTimestamp();
        debug_trace.logf("cache_warming", "event=ping_answered outcome={s} read={d} write={d} output={d} ms={d} err={s}", .{
            @tagName(answer.outcome),
            if (answer.usage) |usage| usage.cache_read_tokens orelse 0 else 0,
            if (answer.usage) |usage| usage.cache_write_tokens orelse 0 else 0,
            if (answer.usage) |usage| usage.output_tokens orelse 0 else 0,
            now_ms - started_ms,
            answer.err,
        });
        if (self.closing) return;
        self.apply(.{ .answered = .{ .now_ms = now_ms, .generation = generation, .outcome = answer.outcome } });
    }

    fn sendPingWithStoredCredential(self: *Warmer, snapshot: *Snapshot, generation: u64) Answer {
        const first = sendPing(snapshot, &self.cancel);
        if (!first.unauthorized or !self.mayResend(generation, .check)) return first;
        if (!adoptStoredCredential(snapshot)) return first;
        if (!self.mayResend(generation, .commit)) return first;
        return sendPing(snapshot, &self.cancel);
    }

    fn mayResend(self: *Warmer, generation: u64, mode: enum { check, commit }) bool {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.closing or self.cancel.load(.acquire)) return false;
        const now_ms = io_mod.milliTimestamp();
        const skip = switch (mode) {
            .check => cache_warming.resendSkip(&self.state, self.timing, generation, now_ms),
            .commit => cache_warming.resend(&self.state, self.timing, generation, now_ms),
        };
        if (skip) |reason| {
            debug_trace.logf("cache_warming", "event=resend_skipped reason={s} generation={d}", .{ @tagName(reason), generation });
            return false;
        }
        if (mode == .commit) debug_trace.logf("cache_warming", "event=resend generation={d}", .{generation});
        return true;
    }
};

const Answer = struct {
    outcome: cache_warming.Outcome,
    usage: ?types.Usage = null,
    err: []const u8 = "",
    unauthorized: bool = false,
};

fn ignoreEvent(_: *anyopaque, _: agent_stream_provider.Event) void {}

fn sendPing(snapshot: *const Snapshot, cancel: *std.atomic.Value(bool)) Answer {
    const alloc = std.heap.c_allocator;
    const deadline = std.Io.Clock.Timestamp.fromNow(io_mod.getIo(), .{
        .clock = .awake,
        .raw = .fromMilliseconds(max_ping_ms),
    });
    var delivery = agent_stream_provider.DeliveryCertainty.init();
    var attempt_evidence: agent_stream_provider.AttemptEvidence = .{};
    var callback_context: u8 = 0;
    var result = gateway_step.streamModelCompletion(snapshot.provider, alloc, .{
        .purpose = .auxiliary,
        .credential = .{ .direct = .{
            .secret_bytes = snapshot.api_key,
            .source = snapshot.credential_source,
            .account_id = snapshot.account_id,
            .tenant_context = snapshot.gateway_team,
        } },
        .session_id = snapshot.session_id,
        .agent_trace = .{ .kind = snapshot.trace_kind, .parent_session_id = snapshot.parent_session_id },
        .model = snapshot.model,
        .retry_count = 1,
        .messages = &.{},
        .tool_choice = .none,
        .provider_options = .{},
        .max_output_tokens = 1,
        .prepared_request_body = snapshot.ping_body,
        .trace_ctx = .{},
        .content_capture_limit = 64,
        .deadline = deadline,
        .delivery = &delivery,
        .attempt_evidence = &attempt_evidence,
        .events = .{ .context = &callback_context, .emit_fn = ignoreEvent },
        .cancel_flag = cancel,
    }) catch |err| return .{ .outcome = .failed, .err = @errorName(err) };
    defer result.deinit(alloc);
    return switch (result) {
        .failed => |failure| .{ .outcome = .failed, .err = @tagName(failure.kind), .unauthorized = failure.kind == .unauthorized },
        .completed => |completed| .{ .outcome = outcomeOf(completed.completion.usage), .usage = completed.completion.usage },
    };
}

fn adoptStoredCredential(snapshot: *Snapshot) bool {
    const alloc = std.heap.c_allocator;
    const sign_in = auth_runtime.SharedSignIn.forSource(snapshot.credential_source, snapshot.account_id, snapshot.gateway_team) orelse {
        debug_trace.logf("cache_warming", "event=credential_not_renewed reason=not_shared", .{});
        return false;
    };
    var stored = (auth_runtime.storedReplacement(alloc, sign_in, snapshot.api_key) catch |err| {
        debug_trace.logf("cache_warming", "event=credential_not_renewed reason={s}", .{@errorName(err)});
        return false;
    }) orelse {
        debug_trace.logf("cache_warming", "event=credential_not_renewed reason=no_stored_replacement", .{});
        return false;
    };
    defer stored.deinit(alloc);
    const api_key = alloc.dupe(u8, stored.token) catch {
        debug_trace.logf("cache_warming", "event=credential_not_renewed reason=OutOfMemory", .{});
        return false;
    };
    std.crypto.secureZero(u8, snapshot.api_key);
    alloc.free(snapshot.api_key);
    snapshot.api_key = api_key;
    debug_trace.logf("cache_warming", "event=credential_renewed from=store", .{});
    return true;
}

fn outcomeOf(usage: types.Usage) cache_warming.Outcome {
    const read = usage.cache_read_tokens orelse 0;
    const write = usage.cache_write_tokens orelse 0;
    return if (read > 0 and write <= read) .read else .missed;
}

pub fn pingBody(alloc: Allocator, body: []const u8) !?[]u8 {
    var scanner = std.json.Scanner.initCompleteInput(alloc, body);
    defer scanner.deinit();
    const limit = findReplyLimit(alloc, &scanner) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    } orelse return null;
    switch (limit) {
        .value => |value| {
            const start = @intFromPtr(value.ptr) - @intFromPtr(body.ptr);
            return try std.mem.concat(alloc, u8, &.{ body[0..start], "1", body[start + value.len ..] });
        },
        .absent => |absent| {
            const field = if (absent.members) ",\"maxOutputTokens\":1" else "\"maxOutputTokens\":1";
            return try std.mem.concat(alloc, u8, &.{ body[0..absent.close], field, body[absent.close..] });
        },
    }
}

const ReplyLimit = union(enum) {
    value: []const u8,
    absent: struct { close: usize, members: bool },
};

fn findReplyLimit(alloc: Allocator, scanner: *std.json.Scanner) !?ReplyLimit {
    if (try scanner.next() != .object_begin) return null;
    var found: ?[]const u8 = null;
    var members = false;
    const close = while (true) {
        const key_token = try scanner.nextAlloc(alloc, .alloc_if_needed);
        const key = switch (key_token) {
            .object_end => break scanner.cursor - 1,
            .string => |key| key,
            .allocated_string => |key| key,
            else => return null,
        };
        defer if (key_token == .allocated_string) alloc.free(key_token.allocated_string);
        members = true;
        if (!std.mem.eql(u8, key, "maxOutputTokens")) {
            try scanner.skipValue();
            continue;
        }
        switch (try scanner.next()) {
            .number => |number| {
                if (found != null) return null;
                found = number;
            },
            else => return null,
        }
    };
    if (try scanner.next() != .end_of_document) return null;
    if (found) |value| return .{ .value = value };
    if (scanner.input[close] != '}') return null;
    return .{ .absent = .{ .close = close, .members = members } };
}

fn timingFromEnvironment() cache_warming.Timing {
    const value = io_mod.getenv("FX_TEST_CACHE_WARMING_TTL_MS") orelse return .claude;
    const ttl_ms = std.fmt.parseInt(i64, value, 10) catch return .claude;
    if (ttl_ms < 500 or ttl_ms > cache_warming.Timing.claude.ttl_ms) return .claude;
    return .{ .ttl_ms = ttl_ms, .cap_ms = ttl_ms * @divTrunc(cache_warming.Timing.claude.cap_ms, cache_warming.Timing.claude.ttl_ms) };
}

const testing = std.testing;

const FakeProvider = struct {
    mutex: std.Io.Mutex = .init,
    bodies: std.ArrayList([]u8) = .empty,
    models: std.ArrayList([]u8) = .empty,
    session_ids: std.ArrayList(?[]u8) = .empty,
    trace_kind: ?agent_stream_provider.AgentTrace.Kind = null,
    parent_session_id: ?[]u8 = null,
    max_output_tokens: ?u32 = null,
    retry_count: usize = 0,
    deadline_left_ms: ?i64 = null,
    deadline_clock: ?std.Io.Clock = null,
    usage: types.Usage = .{ .cache_read_tokens = 9_530, .cache_write_tokens = 0, .output_tokens = 1 },
    fail: bool = false,
    block: bool = false,

    fn provider(self: *FakeProvider) agent_stream_provider.Provider {
        return .{ .context = self, .stream_fn = stream };
    }

    fn stream(context: ?*anyopaque, _: Allocator, request: agent_stream_provider.ModelRequest) anyerror!agent_stream_provider.Result {
        const self: *FakeProvider = @ptrCast(@alignCast(context.?));
        const io = io_mod.getIo();
        {
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            try self.bodies.append(testing.allocator, try testing.allocator.dupe(u8, request.prepared_request_body.?));
            try self.models.append(testing.allocator, try testing.allocator.dupe(u8, request.model));
            try self.session_ids.append(testing.allocator, if (request.session_id) |id| try testing.allocator.dupe(u8, id) else null);
            const trace = request.agent_trace.?;
            self.trace_kind = trace.kind;
            if (self.parent_session_id) |old| testing.allocator.free(old);
            self.parent_session_id = if (trace.parent_session_id) |id| try testing.allocator.dupe(u8, id) else null;
            self.max_output_tokens = request.max_output_tokens;
            self.retry_count = request.retry_count;
            if (request.deadline) |deadline| {
                self.deadline_left_ms = @intCast(@divTrunc(deadline.durationFromNow(io).raw.nanoseconds, std.time.ns_per_ms));
                self.deadline_clock = deadline.clock;
            }
        }
        try request.admission.admit();
        request.delivery.markPossiblySent();
        if (self.block) {
            while (!request.cancel_flag.load(.acquire)) io_mod.sleep(std.time.ns_per_ms);
            return error.Cancelled;
        }
        if (self.fail) return agent_stream_provider.failResult(error.TestPingFailed);
        return .{ .completed = .{ .completion = .{ .usage = self.usage } } };
    }

    fn pings(self: *FakeProvider) usize {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return self.bodies.items.len;
    }

    fn deinit(self: *FakeProvider) void {
        for (self.bodies.items) |body| testing.allocator.free(body);
        self.bodies.deinit(testing.allocator);
        for (self.models.items) |model| testing.allocator.free(model);
        self.models.deinit(testing.allocator);
        for (self.session_ids.items) |id| if (id) |value| testing.allocator.free(value);
        self.session_ids.deinit(testing.allocator);
        if (self.parent_session_id) |id| testing.allocator.free(id);
    }
};
