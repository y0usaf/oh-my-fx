const std = @import("std");
const js_host_auth = @import("../auth/js_host_auth.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const diagnostics = @import("../workspace/diagnostics.zig");
const io_mod = @import("../shared/io.zig");
const durable_model = @import("../shared/durable_model.zig");
const types = @import("../shared/types.zig");
const tool_dispatch = @import("tool_dispatch.zig");
const model_request_budget = @import("model_request_budget.zig");
const web_search_contract = @import("web_search_contract.zig");
const web_search_policy = @import("web_search_policy.zig");
const web_search_provider = @import("web_search_provider.zig");

const Allocator = std.mem.Allocator;

pub const ClockFn = *const fn (*anyopaque) i64;

var default_clock_context: u8 = 0;

pub const Clock = struct {
    ctx: *anyopaque = @ptrCast(&default_clock_context),
    now_fn: ClockFn = defaultNow,

    fn now(self: Clock) i64 {
        return self.now_fn(self.ctx);
    }
};

pub const Config = struct {
    provider: ?web_search_provider.Provider = null,
    clock: Clock = .{},
    policy: ?web_search_policy.WebSearchPolicy = null,
    api_key: []const u8 = "",
    credential_source: ?types.CredentialSource = null,
    gateway_team: ?[]const u8 = null,
    worker_model: []const u8 = "",
    gateway_retry_count: usize = 3,
    gateway_chat_url: []const u8 = "https://ai-gateway.vercel.sh/v4/ai/language-model",
};

pub const Inputs = web_search_provider.Inputs;

pub const Caps = struct {
    pub const api_key = js_host_auth.max_session_bytes;
    pub const gateway_team: usize = 128;
    pub const worker_model: usize = durable_model.max_bytes;
    pub const gateway_chat_url: usize = 512;
};
const max_api_key_bytes = Caps.api_key;
const max_gateway_team_bytes = Caps.gateway_team;
const max_worker_model_bytes = Caps.worker_model;
const max_gateway_chat_url_bytes = Caps.gateway_chat_url;

pub const Rejected = enum {
    api_key,
    gateway_team,
    worker_model,
    gateway_chat_url,

    fn name(self: Rejected) []const u8 {
        return @tagName(self);
    }
};

fn OwnedText(comptime capacity: usize) type {
    return struct {
        bytes: [capacity]u8 = @splat(0),
        len: usize = 0,

        fn slice(self: *const @This()) []const u8 {
            return self.bytes[0..self.len];
        }

        fn set(self: *@This(), value: []const u8, which: Rejected) ?Rejected {
            if (value.len > capacity) {
                self.clear();
                debug_trace.logf("web_search", "configured {s} too long bytes={d} cleared", .{ which.name(), value.len });
                return which;
            }
            std.crypto.secureZero(u8, &self.bytes);
            @memcpy(self.bytes[0..value.len], value);
            self.len = value.len;
            return null;
        }

        fn clear(self: *@This()) void {
            std.crypto.secureZero(u8, &self.bytes);
            self.len = 0;
        }
    };
}

pub const OwnedInputs = struct {
    api_key: []u8,
    credential_source: ?types.CredentialSource = null,
    gateway_team: ?[]u8 = null,
    worker_model: []u8,
    gateway_retry_count: usize,
    gateway_chat_url: []u8,

    pub fn deinit(self: *OwnedInputs, alloc: Allocator) void {
        alloc.free(self.api_key);
        if (self.gateway_team) |team| alloc.free(team);
        alloc.free(self.worker_model);
        alloc.free(self.gateway_chat_url);
        self.* = undefined;
    }

    fn borrowed(self: *const OwnedInputs) Inputs {
        return .{
            .api_key = self.api_key,
            .credential_source = self.credential_source,
            .gateway_team = self.gateway_team,
            .worker_model = self.worker_model,
            .gateway_retry_count = self.gateway_retry_count,
            .gateway_chat_url = self.gateway_chat_url,
        };
    }
};

pub const ExecutionOutput = web_search_contract.ExecutionOutput;

pub const Runtime = struct {
    provider: ?web_search_provider.Provider,
    clock: Clock,
    policy: web_search_policy.WebSearchPolicy,
    credential_source: ?types.CredentialSource = null,
    gateway_retry_count: usize,
    config_mutex: std.Io.Mutex = .init,
    fallback_cancel_flag: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    api_key_text: OwnedText(max_api_key_bytes) = .{},
    gateway_team_text: OwnedText(max_gateway_team_bytes) = .{},
    worker_model_text: OwnedText(max_worker_model_bytes) = .{},
    gateway_chat_url_text: OwnedText(max_gateway_chat_url_bytes) = .{},
    rejected: ?Rejected = null,

    pub fn init(config: Config) Runtime {
        var runtime = Runtime{
            .provider = config.provider,
            .clock = config.clock,
            .policy = config.policy orelse if (config.provider) |provider| provider.policy else .{},
            .credential_source = config.credential_source,
            .gateway_retry_count = config.gateway_retry_count,
        };
        var rejected: ?Rejected = null;
        if (runtime.api_key_text.set(config.api_key, .api_key)) |which| rejected = which;
        if (config.gateway_team) |team| {
            if (runtime.gateway_team_text.set(team, .gateway_team)) |which| rejected = which;
        }
        if (runtime.worker_model_text.set(config.worker_model, .worker_model)) |which| rejected = which;
        if (runtime.gateway_chat_url_text.set(config.gateway_chat_url, .gateway_chat_url)) |which| rejected = which;
        runtime.rejected = rejected;
        return runtime;
    }

    pub fn deinit(self: *Runtime) void {
        self.api_key_text.clear();
        self.gateway_team_text.clear();
        self.worker_model_text.clear();
        self.gateway_chat_url_text.clear();
    }

    pub fn configure(self: *Runtime, inputs: Inputs) void {
        self.config_mutex.lockUncancelable(io_mod.getIo());
        defer self.config_mutex.unlock(io_mod.getIo());
        var rejected: ?Rejected = null;
        if (self.api_key_text.set(inputs.api_key, .api_key)) |which| rejected = which;
        self.credential_source = inputs.credential_source;
        if (inputs.gateway_team) |team| {
            if (self.gateway_team_text.set(team, .gateway_team)) |which| rejected = which;
        } else self.gateway_team_text.clear();
        if (self.worker_model_text.set(inputs.worker_model, .worker_model)) |which| rejected = which;
        self.gateway_retry_count = inputs.gateway_retry_count;
        if (self.gateway_chat_url_text.set(inputs.gateway_chat_url, .gateway_chat_url)) |which| rejected = which;
        self.rejected = rejected;
    }

    pub fn dispatchBackend(self: *Runtime) tool_dispatch.WebSearchBackend {
        return .{ .ctx = @ptrCast(self), .execute_fn = executeForDispatch };
    }

    pub fn execute(
        self: *Runtime,
        alloc: Allocator,
        request: web_search_contract.Request,
        cancel_flag: *std.atomic.Value(bool),
    ) !ExecutionOutput {
        return self.executeWithProgress(alloc, request, cancel_flag, null, null);
    }

    pub fn executeWithProgress(
        self: *Runtime,
        alloc: Allocator,
        input: web_search_contract.Request,
        cancel_flag: *std.atomic.Value(bool),
        on_progress: ?web_search_contract.ProgressFn,
        progress_ctx: ?*anyopaque,
    ) !ExecutionOutput {
        const started_at_ms = self.clock.now();
        var inputs = try self.inputsSnapshot(alloc);
        defer inputs.deinit(alloc);
        if (cancel_flag.load(.seq_cst)) return error.Cancelled;

        var policy = self.policy;
        if (self.provider) |provider| {
            if (try provider.preferredBackends()) |preferred_backends| {
                policy.preferred_backends = preferred_backends;
            }
        }
        const selected_backend = web_search_policy.selectBackend(policy, .{
            .has_allowed_domains = hasValues(input.allowed_domains),
            .has_blocked_domains = hasValues(input.blocked_domains),
        }) orelse return error.UnsupportedWebSearchFeatures;
        if (!model_request_budget.searchWorkerInputFitsLimit(
            if (self.provider) |provider| provider.input_overhead_bytes else 0,
            input.query,
            input.allowed_domains,
            input.blocked_domains,
            self.policy.max_input_bytes,
        )) return error.WebSearchRequestTooLarge;
        if (cancel_flag.load(.seq_cst)) return error.Cancelled;

        const request = web_search_contract.ProviderRequest{
            .backend = selected_backend.id,
            .query = input.query,
            .allowed_domains = input.allowed_domains,
            .blocked_domains = input.blocked_domains,
            .max_uses = self.policy.max_uses,
            .max_results = self.policy.max_results,
            .max_output_tokens = self.policy.max_output_tokens,
            .max_output_chars = self.policy.max_output_chars,
            .timeout_ms = self.policy.timeout_ms,
            .cancel_flag = cancel_flag,
        };

        const transport_started_at_ms = self.clock.now();
        var response = self.executeProvider(alloc, inputs.borrowed(), request, on_progress, progress_ctx) catch |err| {
            if (shouldRecordFailedNetworkCall(err)) {
                recordNetworkCall(inputs.worker_model, transport_started_at_ms, self.clock.now(), 0, null, null, @errorName(err));
            }
            return err;
        };
        defer response.deinit(alloc);

        const transport_finished_at_ms = self.clock.now();
        const usage = response.usage;
        const web_search_requests = if (usage) |value| value.web_search_requests else 0;
        recordNetworkCall(inputs.worker_model, transport_started_at_ms, transport_finished_at_ms, @backingInt(std.http.Status.ok), usage, response.stop_reason, "");
        const results = response.takeContent();
        const duration_ms = elapsedMs(started_at_ms, self.clock.now());
        debug_trace.logf("web_search", "complete backend={s} model={s} duration_ms={d} requests={d} stop_reason={s}", .{
            selected_backend.id.value,
            inputs.worker_model,
            duration_ms,
            web_search_requests,
            response.stop_reason orelse "(none)",
        });
        return .{
            .output = .{
                .query = input.query,
                .results = results,
                .incomplete = hasTerminalIncomplete(results),
                .duration_ms = duration_ms,
                .web_search_requests = web_search_requests,
            },
            .inner_usage = usage,
        };
    }

    pub fn inputsSnapshot(self: *Runtime, alloc: Allocator) !OwnedInputs {
        self.config_mutex.lockUncancelable(io_mod.getIo());
        defer self.config_mutex.unlock(io_mod.getIo());
        if (self.rejected) |which| return switch (which) {
            .api_key => error.WebSearchSignInTooLong,
            .gateway_team => error.WebSearchTeamTooLong,
            .worker_model => error.WebSearchModelTooLong,
            .gateway_chat_url => error.WebSearchChatUrlTooLong,
        };
        const api_key = try alloc.dupe(u8, self.api_key_text.slice());
        errdefer alloc.free(api_key);
        const gateway_team = if (self.gateway_team_text.len == 0) null else try alloc.dupe(u8, self.gateway_team_text.slice());
        errdefer if (gateway_team) |team| alloc.free(team);
        const worker_model = try alloc.dupe(u8, self.worker_model_text.slice());
        errdefer alloc.free(worker_model);
        const gateway_chat_url = try alloc.dupe(u8, self.gateway_chat_url_text.slice());
        return .{
            .api_key = api_key,
            .credential_source = self.credential_source,
            .gateway_team = gateway_team,
            .worker_model = worker_model,
            .gateway_retry_count = self.gateway_retry_count,
            .gateway_chat_url = gateway_chat_url,
        };
    }

    fn executeProvider(
        self: *Runtime,
        alloc: Allocator,
        inputs: Inputs,
        request: web_search_contract.ProviderRequest,
        on_progress: ?web_search_contract.ProgressFn,
        progress_ctx: ?*anyopaque,
    ) !web_search_contract.ProviderResponse {
        const provider = self.provider orelse return error.MissingWebSearchProvider;
        return provider.execute(alloc, inputs, request, on_progress, progress_ctx);
    }
};

const ProgressForwarder = struct {
    dispatch: tool_dispatch.DispatchContext,

    fn onProgress(raw_ctx: *anyopaque, progress: web_search_contract.Progress) void {
        const self: *@This() = @ptrCast(@alignCast(raw_ctx));
        const callback = self.dispatch.on_web_search_progress orelse return;
        const callback_ctx = self.dispatch.web_search_progress_ctx orelse return;
        const update: types.WebSearchProgress = switch (progress) {
            .query_update => |query| .{ .query_started = query },
            .results_received => |entry| .{ .results_received = .{
                .query = entry.query,
                .result_count = entry.result_count,
            } },
        };
        callback(callback_ctx, self.dispatch.tool_call_id, update);
    }
};

fn executeForDispatch(
    raw_ctx: *anyopaque,
    ctx: tool_dispatch.DispatchContext,
    request: web_search_contract.Request,
) anyerror!web_search_contract.ExecutionOutput {
    const self: *Runtime = @ptrCast(@alignCast(raw_ctx));
    var progress_forwarder = ProgressForwarder{ .dispatch = ctx };
    return self.executeWithProgress(
        ctx.allocator,
        request,
        ctx.cancel_flag orelse &self.fallback_cancel_flag,
        if (ctx.on_web_search_progress != null) ProgressForwarder.onProgress else null,
        if (ctx.on_web_search_progress != null) @ptrCast(&progress_forwarder) else null,
    );
}

fn defaultNow(_: *anyopaque) i64 {
    return io_mod.milliTimestamp();
}

fn elapsedMs(started_at_ms: i64, finished_at_ms: i64) u64 {
    if (finished_at_ms <= started_at_ms) return 0;
    return @intCast(finished_at_ms - started_at_ms);
}

fn recordNetworkCall(
    model: []const u8,
    started_at_ms: i64,
    finished_at_ms: i64,
    status: u16,
    usage: ?types.ToolUsage,
    stop_reason: ?[]const u8,
    error_name: []const u8,
) void {
    var call: diagnostics.NetworkCall = .{
        .kind = .web_search,
        .started_at_ms = started_at_ms,
        .duration_ms = clampU64ToU32(elapsedMs(started_at_ms, finished_at_ms)),
        .status = status,
        .input_tokens = if (usage) |value| clampU64ToU32(value.input_tokens) else 0,
        .output_tokens = if (usage) |value| clampU64ToU32(value.output_tokens) else 0,
        .is_web_search = true,
        .web_search_requests = if (usage) |value| value.web_search_requests else 0,
    };
    call.setModel(model);
    if (stop_reason) |reason| call.setTerminalStopReason(reason);
    if (error_name.len > 0) call.setError(error_name);
    diagnostics.recordNetworkCall(call);
}

fn clampU64ToU32(value: u64) u32 {
    return @intCast(@min(value, std.math.maxInt(u32)));
}

fn shouldRecordFailedNetworkCall(err: anyerror) bool {
    return switch (err) {
        error.Cancelled,
        error.ConflictingDomainFilters,
        error.MissingGatewaySearchConfiguration,
        error.MissingWebSearchProvider,
        error.OutOfMemory,
        => false,
        else => true,
    };
}

fn hasValues(maybe_strings: ?[]const []const u8) bool {
    return if (maybe_strings) |strings| strings.len > 0 else false;
}

fn hasTerminalIncomplete(items: []const web_search_contract.ResultItem) bool {
    for (items) |item| {
        if (item == .terminal_incomplete) return true;
    }
    return false;
}

const SearchConfigStress = struct {
    runtime: *Runtime,
    inputs: Inputs,

    fn run(self: SearchConfigStress) void {
        for (0..2000) |_| self.runtime.configure(self.inputs);
    }
};
