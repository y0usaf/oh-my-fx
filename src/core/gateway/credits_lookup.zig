const std = @import("std");
const debug_trace = @import("../shared/debug_trace.zig");
const io_mod = @import("../shared/io.zig");
const secret = @import("../auth/secret.zig");
const credentials = @import("../auth/credentials.zig");
const auth_runtime = @import("../auth/auth_runtime.zig");
const oauth_transport = @import("../auth/oauth_transport.zig");
const gateway_provider = @import("gateway_provider.zig");
const output_contracts = @import("../output/output_contracts.zig");

pub const Start = enum { started, busy };

const renewal_failed_message = "Could not renew the sign-in to check credits. Try again.";
const renewal_sign_in_message = "Your sign-in has expired. Run /login, then check credits again.";

pub const Renewal = struct {
    transport: oauth_transport.Provider,
    source: credentials.Source,
    account_id: ?[]const u8,
};

pub const Result = struct {
    snapshot: output_contracts.CreditsSnapshot,
    renewed: ?credentials.Credential = null,
    epoch: u32 = 0,

    pub fn deinit(self: *Result) void {
        self.snapshot.deinit(std.heap.c_allocator);
        if (self.renewed) |*credential| credential.deinit(std.heap.c_allocator);
        self.* = undefined;
    }
};

pub const Lookup = struct {
    task: ?*Task = null,
    epoch: u32 = 0,

    pub fn start(
        self: *Lookup,
        provider: gateway_provider.CreditsProvider,
        input: gateway_provider.CreditsLookupInput,
        renewal: ?Renewal,
        epoch: u32,
    ) !Start {
        if (self.task != null) return .busy;
        self.task = try Task.start(provider, input, renewal);
        self.epoch = epoch;
        return .started;
    }

    pub fn take(self: *Lookup) ?Result {
        const task = self.task orelse return null;
        if (!task.done.isSet()) return null;
        self.task = null;
        var result = task.finish();
        result.epoch = self.epoch;
        return result;
    }

    pub fn wakeCount(self: *const Lookup) u32 {
        const task = self.task orelse return 0;
        return task.wake_count.load(.acquire);
    }

    pub fn awaitFinish(self: *Lookup, seen: u32, wait_ms: i64) std.Io.Cancelable!void {
        const task = self.task orelse return;
        _ = task.sleepers.fetchAdd(1, .monotonic);
        defer _ = task.sleepers.fetchSub(1, .monotonic);
        try io_mod.getIo().futexWaitTimeout(u32, &task.wake_count.raw, seen, .{ .duration = .{
            .raw = .fromMilliseconds(wait_ms),
            .clock = .awake,
        } });
    }

    pub fn wake(self: *Lookup) void {
        const task = self.task orelse return;
        task.wakeWaiters();
    }

    pub fn leaveForExit(self: *Lookup) void {
        const task = self.task orelse return;
        if (task.done.isSet()) return self.deinit();
        self.task = null;
        task.cancel.store(true, .seq_cst);
        debug_trace.logf("credits", "lookup left running reason=process_exit", .{});
    }

    pub fn deinit(self: *Lookup) void {
        const task = self.task orelse return;
        self.task = null;
        if (!task.done.isSet()) {
            debug_trace.logf("credits", "lookup dropped reason=shutdown", .{});
        }
        task.cancel.store(true, .seq_cst);
        var result = task.finish();
        result.deinit();
    }
};

const Task = struct {
    provider: gateway_provider.CreditsProvider,
    credential: ?[]u8,
    credential_source: ?credentials.Source,
    tenant: ?[]u8,
    renewal: ?Renewal,
    renewal_account_id: ?[]u8,
    cancel: std.atomic.Value(bool) = .init(false),
    done: std.Io.Event = .unset,
    wake_count: std.atomic.Value(u32) = .init(0),
    sleepers: std.atomic.Value(u32) = .init(0),
    result: Result = .{ .snapshot = .{} },
    future: std.Io.Future(void) = undefined,

    fn start(
        provider: gateway_provider.CreditsProvider,
        input: gateway_provider.CreditsLookupInput,
        renewal: ?Renewal,
    ) !*Task {
        const alloc = std.heap.c_allocator;
        const task = try alloc.create(Task);
        errdefer alloc.destroy(task);
        const credential = if (input.credential) |value| try alloc.dupe(u8, value) else null;
        errdefer if (credential) |value| secret.zeroAndFree(alloc, value);
        const tenant = if (input.tenant) |value| try alloc.dupe(u8, value) else null;
        errdefer if (tenant) |value| alloc.free(value);
        const account_id = if (renewal) |value| if (value.account_id) |id| try alloc.dupe(u8, id) else null else null;
        errdefer if (account_id) |id| alloc.free(id);
        task.* = .{
            .provider = provider,
            .credential = credential,
            .credential_source = input.credential_source,
            .tenant = tenant,
            .renewal = renewal,
            .renewal_account_id = account_id,
        };
        task.future = try io_mod.getIo().concurrent(run, .{task});
        return task;
    }

    fn run(self: *Task) void {
        const alloc = std.heap.c_allocator;
        var credential: ?[]const u8 = self.credential;
        var tenant: ?[]const u8 = self.tenant;
        if (self.renewal) |renewal| {
            var transport: oauth_transport.Cancellable = .{ .inner = renewal.transport, .cancel_flag = &self.cancel, .cancel_until_sent = true };
            const renewed = auth_runtime.refreshCredentialForAccount(
                transport.provider(),
                alloc,
                renewal.source,
                .if_needed,
                self.renewal_account_id,
                null,
            ) catch |err| {
                if (err == error.Cancelled) {
                    self.finished();
                    return;
                }
                debug_trace.logf("credits", "lookup could not renew source={t} err={s}", .{ renewal.source, @errorName(err) });
                const message = if (auth_runtime.classifyCredentialFailure(renewal.source, err).requiresSignIn())
                    renewal_sign_in_message
                else
                    renewal_failed_message;
                self.result.snapshot = .{ .err_message = alloc.dupe(u8, message) catch null };
                self.finished();
                return;
            };
            if (renewed) |value| {
                self.result.renewed = value;
                credential = value.token;
                tenant = value.gatewayTeam();
            }
        }
        self.result.snapshot = self.provider.fetch(alloc, .{
            .credential = credential,
            .credential_source = self.credential_source,
            .tenant = tenant,
            .cancel_flag = &self.cancel,
        });
        self.finished();
    }

    fn finished(self: *Task) void {
        self.done.set(io_mod.getIo());
        debug_trace.logf("credits", "lookup finished", .{});
        self.wakeWaiters();
    }

    fn wakeWaiters(self: *Task) void {
        _ = self.wake_count.fetchAdd(1, .release);
        io_mod.getIo().futexWake(u32, &self.wake_count.raw, std.math.maxInt(u32));
    }

    fn finish(self: *Task) Result {
        self.future.await(io_mod.getIo());
        const result = self.result;
        const alloc = std.heap.c_allocator;
        if (self.credential) |value| secret.zeroAndFree(alloc, value);
        if (self.tenant) |value| alloc.free(value);
        if (self.renewal_account_id) |id| alloc.free(id);
        alloc.destroy(self);
        return result;
    }
};

const HeldCredits = @import("credits_lookup_testing.zig").HeldCredits;

const StallBeforeRenewalSend = struct {
    entered: std.atomic.Value(bool) = .init(false),
    saw_gate: std.atomic.Value(bool) = .init(false),

    const max_polls: usize = 1_000_000;

    fn provider(self: *StallBeforeRenewalSend) oauth_transport.Provider {
        return .{ .context = self, .execute_fn = execute };
    }

    fn execute(raw: ?*anyopaque, alloc: std.mem.Allocator, request: oauth_transport.Request) !oauth_transport.Response {
        const self: *StallBeforeRenewalSend = @ptrCast(@alignCast(raw.?));
        if (request.method == .get) return .{
            .disposition = .accepted,
            .body = try alloc.dupe(u8, "{\"issuer\":\"https://vercel.com\",\"device_authorization_endpoint\":\"https://vercel.com/oauth/device\",\"token_endpoint\":\"https://vercel.com/oauth/token\"}"),
        };
        self.entered.store(true, .seq_cst);
        const gate = request.send_gate orelse return error.TestUnexpectedResult;
        self.saw_gate.store(true, .seq_cst);
        var polls: usize = 0;
        while (polls < max_polls) : (polls += 1) {
            if (gate.cancelBeforeSend()) return error.Cancelled;
            std.Thread.yield() catch {};
        }
        return error.TestUnexpectedResult;
    }
};
