const std = @import("std");
const summarize = @import("summarize.zig");
const progress = @import("progress.zig");
const trace = @import("trace.zig");
const model_capabilities = @import("../config/model_capabilities.zig");
const model_provider = @import("../config/model_provider.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const types = @import("../shared/types.zig");

const Allocator = std.mem.Allocator;

const max_summary_bytes = 8 * 1024 * 1024;

pub const ModelCaller = struct {
    context: *anyopaque,
    vtable: *const VTable,
    model: []const u8,
    provider: model_provider.ProviderId,
    credential_source: ?types.CredentialSource,
    sends_after_conversation: bool = false,
    fallback_model: ?[]const u8 = null,
    provider_compaction: ?model_capabilities.ProviderCompaction = null,

    pub const VTable = struct {
        capabilities: *const fn (context: *anyopaque, model: []const u8) model_capabilities.Capabilities,
        send: *const fn (context: *anyopaque, alloc: Allocator, call: Call) CallError!Reply,
        compact_with_provider: ?*const fn (context: *anyopaque, alloc: Allocator, call: ProviderCall) CallError!ProviderReply = null,
        binds_reasoning: ?*const fn (context: *anyopaque, model: []const u8) bool = null,
    };

    pub fn bindsReasoning(self: ModelCaller) bool {
        return self.provider_compaction != null;
    }

    pub fn modelBindsReasoning(self: ModelCaller, reply_model: []const u8) bool {
        const binds = self.vtable.binds_reasoning orelse return false;
        return binds(self.context, reply_model);
    }

    pub fn compactsWithProvider(self: ModelCaller) bool {
        return self.provider_compaction != null and self.sends_after_conversation and self.vtable.compact_with_provider != null;
    }
};

pub const ProviderCall = struct {
    older: ?[]const types.ChatMessage,
    cancel_flag: *std.atomic.Value(bool),
    trace_ctx: debug_trace.TraceContext,
};

pub const ProviderReply = union(enum) {
    block: struct {
        provider: []const u8,
        text: []u8,
        parts_json: []u8,
    },
    failed: struct { reason: FailureReason, detail: []u8 },
};

pub const Call = struct {
    model: []const u8,
    reasoning: ?types.ReasoningEffort,
    system: []const u8,
    user: []const u8,
    after_conversation: bool = false,
    max_bytes: usize,
    cancel_flag: *std.atomic.Value(bool),
    trace_ctx: debug_trace.TraceContext,
    on_text: ?progress.TextSink = null,
};

pub const CallError = error{ Cancelled, OutOfMemory };

pub const FailureReason = enum { transport, provider, overflow, tool_call, incomplete, truncated };

pub const Reply = union(enum) {
    text: []u8,
    failed: struct { reason: FailureReason, detail: []u8 },
};

fn fallbackModel(primary: []const u8) []const u8 {
    return if (std.mem.startsWith(u8, primary, "anthropic/")) "openai/gpt-6-sol" else "anthropic/claude-sonnet-5";
}

fn lowestReasoningEffort(capabilities: model_capabilities.Capabilities) ?types.ReasoningEffort {
    const options = capabilities.reasoning_efforts.slice();
    for (options) |option| {
        if (option.eql(types.ReasoningEffort.literal("none"))) return option;
    }
    return if (options.len > 0) options[0] else null;
}

pub const Summarizer = struct {
    caller: ModelCaller,
    cancel_flag: *std.atomic.Value(bool),
    trace_ctx: debug_trace.TraceContext,
    summaries: usize = 0,
    fallback_used: ?[]const u8 = null,
    on_text: ?progress.TextSink = null,

    pub fn model(self: *Summarizer) summarize.Model {
        return .{ .context = self, .summarize_fn = summarizeWith };
    }

    fn summarizeWith(context: *anyopaque, alloc: Allocator, prompt: summarize.Prompt) summarize.ModelError![]u8 {
        const self: *Summarizer = @ptrCast(@alignCast(context));
        self.summaries += 1;
        if (prompt.after_conversation) return self.ask(alloc, prompt, prompt.model);
        var primary_error: ?summarize.ModelError = null;
        if (self.ask(alloc, prompt, prompt.model)) |text| {
            if (std.mem.trim(u8, text, " \t\r\n").len > 0) return text;
            alloc.free(text);
        } else |err| {
            if (err == error.Cancelled or err == error.OutOfMemory) return err;
            primary_error = err;
        }
        if (self.caller.provider != .gateway) {
            if (primary_error) |err| return err;
            return alloc.dupe(u8, "");
        }
        const fallback = self.caller.fallback_model orelse fallbackModel(prompt.model);
        trace.info(self.trace_ctx, .log, "fallback model={s} after={s}", .{
            fallback,
            if (primary_error) |err| @errorName(err) else "empty_summary",
        });
        self.fallback_used = fallback;
        return self.ask(alloc, prompt, fallback) catch |err| switch (err) {
            error.Cancelled, error.OutOfMemory => err,
            else => if (primary_error != null and primary_error.? == error.SummaryTooLong) error.SummaryTooLong else err,
        };
    }

    fn ask(self: *Summarizer, alloc: Allocator, prompt: summarize.Prompt, model_name: []const u8) summarize.ModelError![]u8 {
        const caller = self.caller;
        if (self.on_text) |sink| {
            sink.write("\n");
            sink.asked();
        }
        const reply = try caller.vtable.send(caller.context, alloc, .{
            .model = model_name,
            .reasoning = if (prompt.after_conversation) null else lowestReasoningEffort(caller.vtable.capabilities(caller.context, model_name)),
            .system = prompt.system,
            .user = prompt.user,
            .after_conversation = prompt.after_conversation,
            .max_bytes = max_summary_bytes,
            .cancel_flag = self.cancel_flag,
            .trace_ctx = self.trace_ctx,
            .on_text = self.on_text,
        });
        const failure = switch (reply) {
            .text => |text| return text,
            .failed => |failure| failure,
        };
        defer alloc.free(failure.detail);
        switch (failure.reason) {
            .transport, .provider => trace.failure(self.trace_ctx, .summary_transport_failed, "model={s} {s}", .{ model_name, failure.detail }),
            .overflow => {
                trace.failure(self.trace_ctx, .summary_too_long, "model={s} {s}", .{ model_name, failure.detail });
                return error.SummaryTooLong;
            },
            .tool_call => trace.failure(self.trace_ctx, .summary_tool_call_rejected, "model={s}", .{model_name}),
            .incomplete => {
                trace.failure(self.trace_ctx, .summary_incomplete, "model={s} {s}", .{ model_name, failure.detail });
                return error.SummaryIncomplete;
            },
            .truncated => trace.failure(self.trace_ctx, .summary_truncated, "model={s} {s}", .{ model_name, failure.detail }),
        }
        return error.ModelFailed;
    }
};

test "lowest reasoning effort turns reasoning off when the model allows it" {
    const none = types.ReasoningEffort.literal("none");
    const low = types.ReasoningEffort.literal("low");
    const Options = model_capabilities.ReasoningEffortOptions;
    const with_off = [_]types.ReasoningEffort{ none, types.ReasoningEffort.literal("minimal"), low, types.ReasoningEffort.literal("xhigh") };
    const without_off = [_]types.ReasoningEffort{ low, types.ReasoningEffort.literal("medium"), types.ReasoningEffort.literal("xhigh"), types.ReasoningEffort.literal("max") };
    try std.testing.expect(lowestReasoningEffort(.{ .reasoning_efforts = Options.fromSlice(&with_off) }).?.eql(none));
    try std.testing.expect(lowestReasoningEffort(.{ .reasoning_efforts = Options.fromSlice(&without_off) }).?.eql(low));
    try std.testing.expect(lowestReasoningEffort(.{}) == null);
}

test "the fallback is another model family" {
    try std.testing.expectEqualStrings("openai/gpt-6-sol", fallbackModel("anthropic/claude-opus-5.5"));
    try std.testing.expectEqualStrings("anthropic/claude-sonnet-5", fallbackModel("openai/gpt-6-sol"));
}

const ScriptedCaller = struct {
    replies: []const ?[]const u8,
    overflow: []const bool = &.{},
    calls: std.ArrayList(Call) = .empty,

    fn caller(self: *ScriptedCaller, provider: model_provider.ProviderId) ModelCaller {
        return .{
            .context = self,
            .vtable = &.{ .capabilities = capabilities, .send = send },
            .model = "anthropic/claude-opus-5.5",
            .provider = provider,
            .credential_source = null,
        };
    }

    fn capabilities(_: *anyopaque, model_name: []const u8) model_capabilities.Capabilities {
        const levels = [_]types.ReasoningEffort{ types.ReasoningEffort.literal("low"), types.ReasoningEffort.literal("xhigh") };
        const off = [_]types.ReasoningEffort{ types.ReasoningEffort.literal("none"), types.ReasoningEffort.literal("high") };
        return .{ .reasoning_efforts = .fromSlice(if (std.mem.startsWith(u8, model_name, "openai/")) &off else &levels) };
    }

    fn send(context: *anyopaque, alloc: Allocator, call: Call) CallError!Reply {
        const self: *ScriptedCaller = @ptrCast(@alignCast(context));
        try self.calls.append(std.testing.allocator, call);
        const index = self.calls.items.len - 1;
        const too_long = index < self.overflow.len and self.overflow[index];
        const text = self.replies[index] orelse
            return .{ .failed = .{ .reason = if (too_long) .overflow else .provider, .detail = try alloc.dupe(u8, "kind=bad_request detail=refused") } };
        return .{ .text = try alloc.dupe(u8, text) };
    }
};

test "a failed or empty summary falls back to another family at its lowest reasoning" {
    var cancel = std.atomic.Value(bool).init(false);
    const prompt: summarize.Prompt = .{ .model = "anthropic/claude-opus-5.5", .system = "s", .user = "u" };
    for ([_]?[]const u8{ null, " \n" }) |first| {
        var scripted: ScriptedCaller = .{ .replies = &.{ first, "summary" } };
        defer scripted.calls.deinit(std.testing.allocator);
        var summarizer: Summarizer = .{ .caller = scripted.caller(.gateway), .cancel_flag = &cancel, .trace_ctx = .{} };
        const summary_model = summarizer.model();
        const text = try summary_model.summarize_fn(summary_model.context, std.testing.allocator, prompt);
        defer std.testing.allocator.free(text);
        try std.testing.expectEqualStrings("summary", text);
        try std.testing.expectEqualStrings("openai/gpt-6-sol", summarizer.fallback_used.?);
        try std.testing.expectEqual(@as(usize, 2), scripted.calls.items.len);
        try std.testing.expect(scripted.calls.items[0].reasoning.?.eql(types.ReasoningEffort.literal("low")));
        try std.testing.expectEqualStrings("openai/gpt-6-sol", scripted.calls.items[1].model);
        try std.testing.expect(scripted.calls.items[1].reasoning.?.eql(types.ReasoningEffort.literal("none")));
    }
    var direct: ScriptedCaller = .{ .replies = &.{null} };
    defer direct.calls.deinit(std.testing.allocator);
    var summarizer: Summarizer = .{ .caller = direct.caller(.codex), .cancel_flag = &cancel, .trace_ctx = .{} };
    const summary_model = summarizer.model();
    try std.testing.expectError(error.ModelFailed, summary_model.summarize_fn(summary_model.context, std.testing.allocator, prompt));
    try std.testing.expectEqual(@as(usize, 1), direct.calls.items.len);
}

test "every summary request is announced before it is sent, the fallback's too" {
    var cancel = std.atomic.Value(bool).init(false);
    const prompt: summarize.Prompt = .{ .model = "anthropic/claude-opus-5.5", .system = "s", .user = "u" };
    const Told = struct {
        asked: usize = 0,

        fn written(_: *anyopaque, _: u8) void {}

        fn requestSent(context: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.asked += 1;
        }
    };
    var told: Told = .{};
    var counter: progress.Counter = .{ .sink = .{ .context = &told, .written_fn = Told.written, .asked_fn = Told.requestSent } };
    var scripted: ScriptedCaller = .{ .replies = &.{ null, "summary" } };
    defer scripted.calls.deinit(std.testing.allocator);
    var summarizer: Summarizer = .{ .caller = scripted.caller(.gateway), .cancel_flag = &cancel, .trace_ctx = .{}, .on_text = counter.textSink() };
    const summary_model = summarizer.model();
    const text = try summary_model.summarize_fn(summary_model.context, std.testing.allocator, prompt);
    defer std.testing.allocator.free(text);
    try std.testing.expectEqual(@as(usize, 2), scripted.calls.items.len);
    try std.testing.expectEqual(@as(usize, 2), told.asked);
}

test "a refusal as too long outlasts the fallback's own failure" {
    var cancel = std.atomic.Value(bool).init(false);
    const prompt: summarize.Prompt = .{ .model = "anthropic/claude-opus-5.5", .system = "s", .user = "u" };
    const cases = [_]struct { overflow: []const bool, replies: []const ?[]const u8, expected: ?summarize.ModelError }{
        .{ .overflow = &.{ true, false }, .replies = &.{ null, null }, .expected = error.SummaryTooLong },
        .{ .overflow = &.{ true, true }, .replies = &.{ null, null }, .expected = error.SummaryTooLong },
        .{ .overflow = &.{ false, true }, .replies = &.{ null, null }, .expected = error.SummaryTooLong },
        .{ .overflow = &.{ false, false }, .replies = &.{ null, null }, .expected = error.ModelFailed },
        .{ .overflow = &.{true}, .replies = &.{ null, "summary" }, .expected = null },
    };
    for (cases) |case| {
        var scripted: ScriptedCaller = .{ .replies = case.replies, .overflow = case.overflow };
        defer scripted.calls.deinit(std.testing.allocator);
        var summarizer: Summarizer = .{ .caller = scripted.caller(.gateway), .cancel_flag = &cancel, .trace_ctx = .{} };
        const summary_model = summarizer.model();
        if (case.expected) |expected| {
            try std.testing.expectError(expected, summary_model.summarize_fn(summary_model.context, std.testing.allocator, prompt));
        } else {
            const text = try summary_model.summarize_fn(summary_model.context, std.testing.allocator, prompt);
            defer std.testing.allocator.free(text);
            try std.testing.expectEqualStrings("summary", text);
        }
        try std.testing.expectEqual(@as(usize, 2), scripted.calls.items.len);
    }
}

test "a fallback the caller names replaces the compactor's choice" {
    var cancel = std.atomic.Value(bool).init(false);
    const prompt: summarize.Prompt = .{ .model = "anthropic/claude-opus-5.5", .system = "s", .user = "u" };
    var scripted: ScriptedCaller = .{ .replies = &.{ null, "summary" } };
    defer scripted.calls.deinit(std.testing.allocator);
    var caller = scripted.caller(.gateway);
    caller.fallback_model = "zai/glm-5.3";
    var summarizer: Summarizer = .{ .caller = caller, .cancel_flag = &cancel, .trace_ctx = .{} };
    const summary_model = summarizer.model();
    const text = try summary_model.summarize_fn(summary_model.context, std.testing.allocator, prompt);
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings("summary", text);
    try std.testing.expectEqualStrings("zai/glm-5.3", summarizer.fallback_used.?);
    try std.testing.expectEqualStrings("zai/glm-5.3", scripted.calls.items[1].model);
}

test "a request after the conversation goes to its own model only, with the agent's settings" {
    var cancel = std.atomic.Value(bool).init(false);
    const prompt: summarize.Prompt = .{ .model = "anthropic/claude-opus-5.5", .system = "", .user = "u", .after_conversation = true };
    var scripted: ScriptedCaller = .{ .replies = &.{ null, "summary" } };
    defer scripted.calls.deinit(std.testing.allocator);
    var summarizer: Summarizer = .{ .caller = scripted.caller(.gateway), .cancel_flag = &cancel, .trace_ctx = .{} };
    const summary_model = summarizer.model();
    try std.testing.expectError(error.ModelFailed, summary_model.summarize_fn(summary_model.context, std.testing.allocator, prompt));
    try std.testing.expectEqual(@as(usize, 1), scripted.calls.items.len);
    try std.testing.expect(scripted.calls.items[0].after_conversation);
    try std.testing.expect(scripted.calls.items[0].reasoning == null);
    try std.testing.expect(summarizer.fallback_used == null);
}
