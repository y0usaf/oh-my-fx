const std = @import("std");
const window = @import("window.zig");
const summarize = @import("summarize.zig");
const ledger = @import("ledger.zig");
const model = @import("model.zig");
const progress = @import("progress.zig");
const checkpoint = @import("checkpoint.zig");
const records = @import("records.zig");
const settings = @import("settings.zig");
const trace = @import("trace.zig");
const model_provider = @import("../config/model_provider.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const types = @import("../shared/types.zig");
const text_utils = @import("../shared/text_utils.zig");

const Allocator = std.mem.Allocator;

pub const Size = window.Size;

pub const ModelCaller = model.ModelCaller;
pub const Call = model.Call;
pub const TextSink = progress.TextSink;
pub const CallError = model.CallError;
pub const Reply = model.Reply;
pub const FailureReason = model.FailureReason;
pub const ProviderCall = model.ProviderCall;
pub const ProviderReply = model.ProviderReply;

pub const traceEvent = trace.info;
pub const traceFailure = trace.failure;
pub const traceEventIf = trace.infoIf;
pub const traceLog = trace.log;
pub const TraceEvent = trace.Event;
pub const trace_ring_capacity = trace.ring_capacity;
pub const snapshotTrace = trace.snapshot;
pub const trace_failure_capacity = trace.failure_ring_capacity;
pub const snapshotTraceFailures = trace.snapshotFailures;
pub const traceFailureCount = trace.failureCount;
pub const resetTrace = trace.reset;

pub const default_percent = settings.default_percent;
pub const isValidPercent = settings.isValidPercent;
pub const resolvePercent = settings.resolvePercent;
pub const parsePercent = settings.parsePercent;

pub const modelText = checkpoint.modelText;
pub const replacesPriorContext = checkpoint.replacesPriorContext;
pub const ProviderBlock = checkpoint.ProviderBlock;
pub const providerBlock = checkpoint.providerBlock;
pub const savedRuntimeContext = checkpoint.savedRuntimeContext;
pub const ToolboxMenu = checkpoint.ToolboxMenu;
pub const toolboxMenu = checkpoint.toolboxMenu;

pub const Store = records.Store;
pub const max_search_phrases = records.max_search_phrases;
pub const RecordFileBuffer = [records.max_file_name_bytes]u8;

pub fn recordFile(buffer: *RecordFileBuffer, text: []const u8) ?[]const u8 {
    return records.fileName(buffer, records.parseId(text) orelse return null);
}

pub const RecordedToolCall = summarize.RecordedToolCall;
pub const recordedToolCall = summarize.recordedToolCall;

pub fn search(alloc: Allocator, store: Store, phrases: []const []const u8) ![]u8 {
    return records.search(alloc, store, phrases, records.search_result_limit);
}

pub const Step = enum {
    chosen,
    summarizing,
};

pub const Progress = struct {
    context: *anyopaque,
    report_fn: *const fn (context: *anyopaque, step: Step) anyerror!void,
    written_fn: ?*const fn (context: *anyopaque, percent: u8) void = null,
    asked_fn: ?*const fn (context: *anyopaque) void = null,

    fn report(self: ?Progress, step: Step) !void {
        if (self) |reported| try reported.report_fn(reported.context, step);
    }
};

const AppendMessages = *const fn (
    alloc: Allocator,
    messages: *std.ArrayList(types.ChatMessage),
    history: []const types.HistoryTurn,
) AppendMessagesError!void;

const AppendMessagesError = Allocator.Error || error{InvalidReplayHandle};

pub const Request = struct {
    history: []const types.HistoryTurn,
    append_messages: AppendMessages,
    active: ?types.AssistantHistoryTurn = null,
    size: Size,
    caller: ModelCaller,
    records: ?Store,
    cancel_flag: *std.atomic.Value(bool),
    trace_ctx: debug_trace.TraceContext,
    progress: ?Progress = null,
    instructions: ?[]const u8 = null,
    runtime_context: []const []const u8 = &.{},
    summary_runtime_context: []const []const u8 = &.{},
    toolbox_menu: ?ToolboxMenu = null,
    toolbox_name: ?[]const u8,
    reasoning_anchor: ?[]const u8 = null,
    fold_every_turn: bool = false,
};

pub const Result = struct {
    arena: *std.heap.ArenaAllocator,
    checkpoint: types.CompactedSummaryHistoryTurn,
    model_text: []const u8,
    retained_history: []types.HistoryTurn,
    cut: types.ContextHistoryCut,
    tool_count: usize,

    pub fn deinit(self: *Result) void {
        const child = self.arena.child_allocator;
        self.arena.deinit();
        child.destroy(self.arena);
        self.* = undefined;
    }
};

pub fn compact(alloc: Allocator, work: Allocator, request: Request) !?Result {
    const caller = request.caller;
    const trace_ctx = request.trace_ctx;
    const arena = try alloc.create(std.heap.ArenaAllocator);
    errdefer alloc.destroy(arena);
    arena.* = .init(alloc);
    errdefer arena.deinit();
    const out = arena.allocator();

    const route: model_provider.ProviderSelection = .{ .provider = caller.provider, .model = caller.model };
    const chosen = (if (request.fold_every_turn)
        try window.chooseEverything(out, request.history, request.active, request.size, route)
    else
        try window.choose(out, request.history, request.active, request.size, route, trace_ctx)) orelse {
        arena.deinit();
        alloc.destroy(arena);
        return null;
    };
    try Progress.report(request.progress, .chosen);
    if (request.cancel_flag.load(.seq_cst)) return error.Cancelled;
    if (!model_provider.authorizesCredential(caller.provider, caller.credential_source)) {
        trace.failure(
            trace_ctx,
            .credential_unauthorized,
            "provider={s} credential_source={s}",
            .{ @tagName(caller.provider), if (caller.credential_source) |source| @tagName(source) else "none" },
        );
        return error.ContextCompactionUnavailable;
    }
    try Progress.report(request.progress, .summarizing);
    trace.log(false, "room after compaction after_tokens={d} fixed_tokens={any} kept_tokens={d} kept_used={d} compacted_tokens={d}", .{ request.size.afterTokens(), request.size.fixed_tokens, chosen.kept_tokens, chosen.kept_used, request.size.compactedTokens(chosen.kept_used) });

    var chosen_window = chosen;
    var earlier = try earlierFrom(out, request.records, chosen.earlier);
    var turns = try turnsFrom(out, chosen.older, request.append_messages);
    if (turns.len == 0) return error.NothingToCompact;
    if (caller.bindsReasoning() and !request.fold_every_turn) {
        if (caller.compactsWithProvider()) {
            const provider_window = try window.atTurnStart(out, request.history, request.active, chosen);
            const provider_turns = try turnsFrom(out, provider_window.older, request.append_messages);
            if (try compactWithProvider(work, request, arena, provider_window, earlier, provider_turns)) |result| return result;
            if (request.cancel_flag.load(.seq_cst)) return error.Cancelled;
        } else {
            trace.failure(trace_ctx, .provider_block_failed, "model={s} reason=no_request; fx writes its own summary and keeps no turns", .{caller.model});
        }
    }
    const bound_kept = if (caller.bindsReasoning() or request.fold_every_turn) null else boundReasoningModel(caller, chosen.kept);
    if (bound_kept) |bound_model| trace.log(false, "kept turns hold reasoning that model={f} binds; fx's summary keeps no turns", .{text_utils.terminalSafe(bound_model)});
    if (!request.fold_every_turn and (caller.bindsReasoning() or bound_kept != null)) {
        chosen_window = try window.chooseEverything(out, request.history, request.active, request.size, .{ .provider = caller.provider, .model = caller.model }) orelse return error.NothingToCompact;
        earlier = try earlierFrom(out, request.records, chosen_window.earlier);
        turns = try turnsFrom(out, chosen_window.older, request.append_messages);
        if (turns.len == 0) return error.NothingToCompact;
    }
    const chosen_fx = chosen_window;
    var counter: progress.Counter = .{};
    if (request.progress) |reported| if (reported.written_fn) |written| {
        counter.sink = .{ .context = reported.context, .written_fn = written, .asked_fn = reported.asked_fn };
    };
    const counts = counter.sink != null;
    var summarizer: model.Summarizer = .{
        .caller = caller,
        .cancel_flag = request.cancel_flag,
        .trace_ctx = trace_ctx,
        .on_text = if (counts) counter.textSink() else null,
    };
    trace.info(trace_ctx, .provider_start, "model={s} turns={d} earlier={} store={}", .{ caller.model, turns.len, chosen_fx.earlier != null, request.records != null });
    var summary = summarize.compact(work, .{
        .model = caller.model,
        .earlier = earlier,
        .turns = turns,
        .last_turn_open = chosen_fx.splitsLastTurn(),
        .kept = try turnsFrom(out, chosen_fx.kept, request.append_messages),
        .max_prompt_tokens = request.size.summaryRequestTokens(),
        .conversation_room = if (caller.sends_after_conversation) request.size.roomAfterConversation() else null,
        .max_text_tokens = request.size.compactedTokens(chosen_fx.kept_used),
        .counter = if (counts) &counter else null,
        .toolbox_name = request.toolbox_name,
        .instructions = request.instructions,
    }, summarizer.model(), request.records) catch |err| {
        if (err == error.Cancelled) trace.log(false, "compaction cancelled; dropping its summary work requests_sent={d}", .{summarizer.summaries});
        return err;
    };
    defer summary.deinit();
    trace.info(trace_ctx, .provider_completed, "model={s} summaries={d} shown_turns={d} turns={d} tools={d} entries={d} used={d} text_bytes={d} fallback={s}", .{ caller.model, summarizer.summaries, summary.compacted.turns.len, summary.compacted.turn_count, summary.compacted.tool_count, summary.compacted.entries.len, summary.compacted.used.len, summary.text.len, summarizer.fallback_used orelse "none" });
    var payload = summary.compacted;
    payload.toolbox_menu = request.toolbox_menu;
    payload.runtime_context = request.summary_runtime_context;
    return try finished(arena, request.history, chosen_fx, payload, summary.text);
}

fn finished(
    arena: *std.heap.ArenaAllocator,
    history: []const types.HistoryTurn,
    chosen: window.Window,
    payload: checkpoint.Payload,
    model_text: []const u8,
) !Result {
    const out = arena.allocator();
    return .{
        .arena = arena,
        .checkpoint = .{
            .summary = try checkpoint.encode(out, payload),
            .removed_turn_count = chosen.cut.turns,
            .compaction_count = latestCompactionCount(history) + 1,
            .kept_turns = chosen.retained_history.len,
        },
        .model_text = try out.dupe(u8, model_text),
        .retained_history = chosen.retained_history,
        .cut = chosen.cut,
        .tool_count = payload.tool_count,
    };
}

pub fn keptReasoningToRefold(arena: Allocator, history: []const types.HistoryTurn, binds: anytype) !?[]const u8 {
    var index = history.len;
    while (index > 0) {
        index -= 1;
        const entry = switch (history[index]) {
            .compacted_summary => |entry| entry,
            .assistant, .interrupted => continue,
        };
        if (!checkpoint.replacesPriorContext(entry.summary)) continue;
        if ((try checkpoint.providerBlock(arena, entry.summary)) != null) return null;
        const kept = history[index + 1 ..][0..@min(entry.kept_turns, history.len - index - 1)];
        return boundReasoningModel(binds, kept);
    }
    return null;
}

fn boundReasoningModel(binds: anytype, turns: []const types.HistoryTurn) ?[]const u8 {
    for (turns) |turn| {
        const execution = switch (turn) {
            .assistant => |entry| blk: {
                if (entry.provider_replay) |replay| {
                    if (binds.modelBindsReasoning(replay.source.model)) return replay.source.model;
                }
                break :blk entry.execution;
            },
            .interrupted => |entry| entry.execution,
            .compacted_summary => continue,
        };
        for (execution.tool_steps) |step| {
            const replay = step.provider_replay orelse continue;
            if (binds.modelBindsReasoning(replay.source.model)) return replay.source.model;
        }
    }
    return null;
}

fn compactWithProvider(
    work: Allocator,
    request: Request,
    arena: *std.heap.ArenaAllocator,
    chosen: window.Window,
    earlier: ?summarize.Compacted,
    turns: []const summarize.Turn,
) !?Result {
    const out = arena.allocator();
    const caller = request.caller;
    const trace_ctx = request.trace_ctx;
    var summarizer: model.Summarizer = .{ .caller = caller, .cancel_flag = request.cancel_flag, .trace_ctx = trace_ctx };
    var exact = try summarize.compact(work, .{
        .model = caller.model,
        .earlier = earlier,
        .turns = turns,
        .last_turn_open = chosen.splitsLastTurn(),
        .kept = try turnsFrom(out, chosen.kept, request.append_messages),
        .max_text_tokens = request.size.compactedTokens(chosen.kept_used),
        .notes = false,
        .toolbox_name = request.toolbox_name,
    }, summarizer.model(), request.records);
    defer exact.deinit();
    const older: ?[]const types.ChatMessage = if (chosen.splitsLastTurn()) null else older: {
        var sent_turns: std.ArrayList(types.HistoryTurn) = .empty;
        if (newestCheckpoint(request.history)) |turn| try sent_turns.append(out, turn);
        try sent_turns.appendSlice(out, chosen.older);
        var messages: std.ArrayList(types.ChatMessage) = .empty;
        try request.append_messages(out, &messages, sent_turns.items);
        break :older messages.items;
    };
    trace.info(trace_ctx, .provider_start, "model={s} path=provider_block whole={} older_messages={any}", .{ caller.model, older == null, if (older) |messages| messages.len else null });
    if (request.progress) |reported| if (reported.asked_fn) |asked| asked(reported.context);
    const reply = try caller.vtable.compact_with_provider.?(caller.context, out, .{ .older = older, .cancel_flag = request.cancel_flag, .trace_ctx = trace_ctx });
    const block = switch (reply) {
        .block => |block| block,
        .failed => |failure| {
            trace.failure(trace_ctx, .provider_block_failed, "model={s} reason={s} {s}; fx writes its own summary and keeps no turns", .{ caller.model, @tagName(failure.reason), failure.detail });
            return null;
        },
    };
    var payload = exact.compacted;
    payload.provider = .{
        .provider = block.provider,
        .model = caller.model,
        .text = block.text,
        .parts_json = block.parts_json,
        .kept_turns = chosen.retained_history.len,
        .runtime_context = request.runtime_context,
        .reasoning_anchor = request.reasoning_anchor,
    };
    payload.toolbox_menu = request.toolbox_menu;
    trace.info(trace_ctx, .provider_completed, "model={s} path=provider_block text_bytes={d} parts_bytes={d} turns={d} tools={d}", .{ caller.model, block.text.len, block.parts_json.len, exact.compacted.turn_count, exact.compacted.tool_count });
    return try finished(arena, request.history, chosen, payload, exact.text);
}

fn newestCheckpoint(history: []const types.HistoryTurn) ?types.HistoryTurn {
    var index = history.len;
    while (index > 0) {
        index -= 1;
        if (history[index] == .compacted_summary) return history[index];
    }
    return null;
}

fn latestCompactionCount(history: []const types.HistoryTurn) usize {
    var count: usize = 0;
    for (history) |turn| {
        if (turn == .compacted_summary) count = @max(count, turn.compacted_summary.compaction_count);
    }
    return count;
}

fn earlierFrom(arena: Allocator, store: ?Store, earlier: ?[]const u8) !?summarize.Compacted {
    const saved = earlier orelse return null;
    if (try checkpoint.parse(arena, saved)) |payload| return payload;
    if (try legacyEarlier(arena, store, saved)) |legacy| return legacy;
    const highest: records.Highest = if (store) |kept| try records.highestSaved(arena, kept) else .{};
    if (highest.turns > 0 or highest.tools > 0 or highest.ledgers > 0) trace.log(false, "earlier checkpoint unreadable; new records are numbered after the saved ones turns={d} tools={d} ledgers={d}", .{ highest.turns, highest.tools, highest.ledgers });
    return .{ .earlier = saved, .turn_count = highest.turns, .tool_count = highest.tools, .ledger_count = highest.ledgers };
}

fn turnsFrom(arena: Allocator, history: []const types.HistoryTurn, append_messages: AppendMessages) ![]const summarize.Turn {
    var turns: std.ArrayList(summarize.Turn) = .empty;
    var messages: std.ArrayList(types.ChatMessage) = .empty;
    for (history, 0..) |turn, index| {
        if (turn == .compacted_summary) continue;
        messages.clearRetainingCapacity();
        try append_messages(arena, &messages, history[index .. index + 1]);
        var projected = messages.items;
        var user: []const u8 = "";
        if (projected.len > 0 and projected[0].role == .user and projected[0].context_origin == .user_turn and !projected[0].restored_steering) {
            user = projected[0].content orelse "";
            projected = projected[1..];
        }
        var items: std.ArrayList(summarize.Item) = .empty;
        for (projected) |message| try appendItems(arena, &items, message);
        try turns.append(arena, .{ .user = user, .items = items.items });
    }
    return turns.items;
}

fn legacyEarlier(arena: Allocator, store: ?Store, summary: []const u8) !?summarize.Compacted {
    const ref = checkpoint.legacyStateRef(summary) orelse return null;
    const bytes = try records.readExact(arena, store orelse return null, ref.handle, ref.bytes) orelse return null;
    return checkpoint.parseLegacyState(arena, ref, bytes);
}

fn appendItems(arena: Allocator, items: *std.ArrayList(summarize.Item), message: types.ChatMessage) !void {
    const content = message.content orelse "";
    switch (message.role) {
        .system => {},
        .user => if (message.context_origin == .user_turn) {
            try items.append(arena, .{ .user = content });
        } else if (content.len > 0) {
            try items.append(arena, .{ .note = if (message.permission_feedback)
                try arena.print("Permission feedback: {s}", .{content})
            else
                content });
        },
        .assistant => {
            if (content.len > 0) try items.append(arena, .{ .assistant = content });
            for (message.tool_calls) |call| {
                try items.append(arena, .{ .tool_call = .{ .id = call.id, .name = call.name, .arguments = call.arguments_json } });
            }
        },
        .tool => try items.append(arena, .{ .tool_result = .{
            .call_id = message.tool_call_id orelse "",
            .name = message.tool_name orelse "",
            .output = content,
            .saved_output = savedOutputHandle(message.tool_result_memory, content),
            .failed = message.tool_result_status == .failure,
            .answers = if (message.user_answer) try questionAnswers(arena, content) else &.{},
        } }),
    }
}

fn questionAnswers(arena: Allocator, output: []const u8) Allocator.Error![]const []const u8 {
    return try types.questionAnswers(arena, output) orelse &.{};
}

const AnthropicBinds = struct {
    fn bindsReasoning(_: *anyopaque, reply_model: []const u8) bool {
        return std.mem.startsWith(u8, reply_model, "anthropic/");
    }
    const vtable: ModelCaller.VTable = .{ .capabilities = undefined, .send = undefined, .binds_reasoning = bindsReasoning };
    const no_policy: ModelCaller.VTable = .{ .capabilities = undefined, .send = undefined };
};

test "a kept turn's reasoning counts as bound only when its model's provider binds it" {
    var unused: u8 = 0;
    const caller: ModelCaller = .{
        .context = &unused,
        .vtable = &AnthropicBinds.vtable,
        .model = "google/gemini-3-flash",
        .provider = .gateway,
        .credential_source = null,
    };
    const claude: types.ProviderReplay = .{ .source = .{ .provider = .gateway, .model = "anthropic/claude-fable-5.2" }, .parts_json = "[]" };
    const gemini: types.ProviderReplay = .{ .source = .{ .provider = .gateway, .model = "google/gemini-3-flash" }, .parts_json = "[]" };
    var claude_steps = [_]types.ToolExecutionStep{.{ .provider_replay = claude }};
    var gemini_steps = [_]types.ToolExecutionStep{.{ .provider_replay = gemini }};
    const plain: types.HistoryTurn = .{ .assistant = .{ .user = .{ .text = @constCast("q") }, .assistant = @constCast("a") } };
    const unbound: types.HistoryTurn = .{ .assistant = .{ .user = .{ .text = @constCast("q") }, .assistant = @constCast("a"), .provider_replay = gemini, .execution = .{ .tool_steps = &gemini_steps } } };
    const bound_answer: types.HistoryTurn = .{ .assistant = .{ .user = .{ .text = @constCast("q") }, .assistant = @constCast("a"), .provider_replay = claude } };
    const bound_step: types.HistoryTurn = .{ .interrupted = .{ .user = .{ .text = @constCast("q") }, .execution = .{ .tool_steps = &claude_steps } } };

    try std.testing.expect(boundReasoningModel(caller, &.{ plain, unbound }) == null);
    try std.testing.expectEqualStrings("anthropic/claude-fable-5.2", boundReasoningModel(caller, &.{ plain, bound_answer }).?);
    try std.testing.expectEqualStrings("anthropic/claude-fable-5.2", boundReasoningModel(caller, &.{ unbound, bound_step }).?);
    var no_policy = caller;
    no_policy.vtable = &AnthropicBinds.no_policy;
    try std.testing.expect(boundReasoningModel(no_policy, &.{bound_answer}) == null);
}

test "a finished turn counts as bound when only one of its tool steps holds bound reasoning" {
    var unused: u8 = 0;
    const caller: ModelCaller = .{
        .context = &unused,
        .vtable = &AnthropicBinds.vtable,
        .model = "google/gemini-3-flash",
        .provider = .gateway,
        .credential_source = null,
    };
    const claude: types.ProviderReplay = .{ .source = .{ .provider = .gateway, .model = "anthropic/claude-fable-5.2" }, .parts_json = "[]" };
    const gemini: types.ProviderReplay = .{ .source = .{ .provider = .gateway, .model = "google/gemini-3-flash" }, .parts_json = "[]" };
    var steps = [_]types.ToolExecutionStep{ .{ .provider_replay = gemini }, .{ .provider_replay = claude } };
    const bound_step: types.HistoryTurn = .{ .assistant = .{ .user = .{ .text = @constCast("q") }, .assistant = @constCast("a"), .provider_replay = gemini, .execution = .{ .tool_steps = &steps } } };

    try std.testing.expectEqualStrings("anthropic/claude-fable-5.2", boundReasoningModel(caller, &.{bound_step}) orelse "none");
}

test "turns fx's own summary kept with reasoning a provider binds are found, and turns written after it are not" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const AnthropicOnly = struct {
        pub fn modelBindsReasoning(_: @This(), reply_model: []const u8) bool {
            return std.mem.startsWith(u8, reply_model, "anthropic/");
        }
    };
    const binds: AnthropicOnly = .{};
    const claude: types.ProviderReplay = .{ .source = .{ .provider = .gateway, .model = "anthropic/claude-sonnet-4.6" }, .parts_json = "[]" };
    const gemini: types.ProviderReplay = .{ .source = .{ .provider = .gateway, .model = "google/gemini-3-flash" }, .parts_json = "[]" };
    const signed: types.HistoryTurn = .{ .assistant = .{ .user = .{ .text = @constCast("q") }, .assistant = @constCast("a"), .provider_replay = claude } };
    const unbound: types.HistoryTurn = .{ .assistant = .{ .user = .{ .text = @constCast("q") }, .assistant = @constCast("a"), .provider_replay = gemini } };
    const fx_summary = "fx-compactor-v1\n{\"earlier\":\"e\"}";
    const block = "fx-compactor-v1\n{\"entries\":[],\"used\":[],\"earlier\":\"\",\"turns\":[],\"provider\":{\"provider\":\"gateway\",\"model\":\"anthropic/claude-sonnet-4.6\",\"text\":\"sum\",\"parts_json\":\"[]\",\"kept_turns\":2}}";
    const summary = struct {
        fn turn(text: []const u8, kept: usize) types.HistoryTurn {
            return .{ .compacted_summary = .{ .summary = @constCast(text), .removed_turn_count = 1, .compaction_count = 1, .kept_turns = kept } };
        }
    }.turn;

    try std.testing.expectEqualStrings("anthropic/claude-sonnet-4.6", (try keptReasoningToRefold(arena, &.{ summary(fx_summary, 2), unbound, signed, signed }, binds)).?);
    try std.testing.expect(try keptReasoningToRefold(arena, &.{ summary(fx_summary, 1), unbound, signed }, binds) == null);
    try std.testing.expect(try keptReasoningToRefold(arena, &.{ summary(fx_summary, 0), signed }, binds) == null);
    try std.testing.expect(try keptReasoningToRefold(arena, &.{ summary(fx_summary, 2), unbound, unbound }, binds) == null);
    try std.testing.expect(try keptReasoningToRefold(arena, &.{ summary(block, 2), signed, signed }, binds) == null);
    try std.testing.expect(try keptReasoningToRefold(arena, &.{ signed, signed }, binds) == null);
    try std.testing.expectEqualStrings("anthropic/claude-sonnet-4.6", (try keptReasoningToRefold(arena, &.{ summary(fx_summary, 9), signed }, binds)).?);
}

test "fx's own summary counts the raw turns it keeps, as a resumed session counts them" {
    const Refusing = struct {
        fn capabilities(_: *anyopaque, _: []const u8) @import("../config/model_capabilities.zig").Capabilities {
            return .{};
        }

        fn send(_: *anyopaque, alloc: Allocator, _: Call) CallError!Reply {
            return .{ .failed = .{ .reason = .provider, .detail = try alloc.dupe(u8, "kind=bad_request") } };
        }

        fn appendNothing(_: Allocator, _: *std.ArrayList(types.ChatMessage), _: []const types.HistoryTurn) AppendMessagesError!void {}
    };
    var unused: u8 = 0;
    var cancel = std.atomic.Value(bool).init(false);
    var history: [6]types.HistoryTurn = undefined;
    for (&history) |*turn| turn.* = .{ .assistant = .{ .user = .{ .text = @constCast("question") }, .assistant = @constCast("answer") } };
    var result = (try compact(std.testing.allocator, std.testing.allocator, .{
        .history = &history,
        .append_messages = Refusing.appendNothing,
        .toolbox_name = null,
        .size = .{ .compact_at_tokens = 100_000, .usable_tokens = 120_000 },
        .caller = .{
            .context = &unused,
            .vtable = &.{ .capabilities = Refusing.capabilities, .send = Refusing.send },
            .model = "google/gemini-3-flash",
            .provider = .gateway,
            .credential_source = .ai_gateway_api_key,
        },
        .records = null,
        .cancel_flag = &cancel,
        .trace_ctx = .{},
    })).?;
    defer result.deinit();
    try std.testing.expect(result.retained_history.len > 0);
    try std.testing.expectEqual(result.retained_history.len, result.checkpoint.kept_turns);

    var everything = (try compact(std.testing.allocator, std.testing.allocator, .{
        .history = &history,
        .append_messages = Refusing.appendNothing,
        .toolbox_name = null,
        .size = .{ .compact_at_tokens = 100_000, .usable_tokens = 120_000 },
        .caller = .{
            .context = &unused,
            .vtable = &.{ .capabilities = Refusing.capabilities, .send = Refusing.send },
            .model = "google/gemini-3-flash",
            .provider = .gateway,
            .credential_source = .ai_gateway_api_key,
        },
        .records = null,
        .cancel_flag = &cancel,
        .trace_ctx = .{},
        .fold_every_turn = true,
    })).?;
    defer everything.deinit();
    try std.testing.expectEqual(@as(usize, 0), everything.retained_history.len);
    try std.testing.expectEqual(@as(usize, 0), everything.checkpoint.kept_turns);
}

test "a provider's block counts the raw turns it keeps, as fx's own summary does" {
    const Provider = struct {
        fn capabilities(_: *anyopaque, _: []const u8) @import("../config/model_capabilities.zig").Capabilities {
            return .{};
        }

        fn send(_: *anyopaque, alloc: Allocator, _: Call) CallError!Reply {
            return .{ .failed = .{ .reason = .provider, .detail = try alloc.dupe(u8, "kind=bad_request") } };
        }

        fn writeBlock(_: *anyopaque, alloc: Allocator, _: ProviderCall) CallError!ProviderReply {
            return .{ .block = .{ .provider = try alloc.dupe(u8, "gateway"), .text = try alloc.dupe(u8, "provider summary"), .parts_json = try alloc.dupe(u8, "[]") } };
        }

        fn appendNothing(_: Allocator, _: *std.ArrayList(types.ChatMessage), _: []const types.HistoryTurn) AppendMessagesError!void {}
    };
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var unused: u8 = 0;
    var cancel = std.atomic.Value(bool).init(false);
    var history: [6]types.HistoryTurn = undefined;
    for (&history) |*turn| turn.* = .{ .assistant = .{ .user = .{ .text = @constCast("question") }, .assistant = @constCast("answer") } };
    var result = (try compact(std.testing.allocator, std.testing.allocator, .{
        .history = &history,
        .append_messages = Provider.appendNothing,
        .toolbox_name = null,
        .size = .{ .compact_at_tokens = 100_000, .usable_tokens = 120_000 },
        .caller = .{
            .context = &unused,
            .vtable = &.{ .capabilities = Provider.capabilities, .send = Provider.send, .compact_with_provider = Provider.writeBlock },
            .model = "openai/gpt-6.1-sol",
            .provider = .gateway,
            .credential_source = .ai_gateway_api_key,
            .sends_after_conversation = true,
            .provider_compaction = .openai,
        },
        .records = null,
        .cancel_flag = &cancel,
        .trace_ctx = .{},
    })).?;
    defer result.deinit();
    try std.testing.expect((try checkpoint.providerBlock(arena_state.allocator(), result.checkpoint.summary)) != null);
    try std.testing.expect(result.retained_history.len > 0);
    try std.testing.expectEqual(result.retained_history.len, result.checkpoint.kept_turns);
}

test "a question's result gives the user's answers, not the questions" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const answers = try questionAnswers(arena, "[{\"question\":\"Which block first?\",\"answer\":\"Block 6 before Block 5\"},{\"question\":\"Push it?\",\"answer\":\"Legitimate, push\"}]");
    try std.testing.expectEqual(@as(usize, 2), answers.len);
    try std.testing.expectEqualStrings("Block 6 before Block 5", answers[0]);
    try std.testing.expectEqualStrings("Legitimate, push", answers[1]);
    try std.testing.expectEqual(@as(usize, 0), (try questionAnswers(arena, "The user dismissed the question.")).len);
    try std.testing.expectEqual(@as(usize, 0), (try questionAnswers(arena, "[{\"question\":\"Push it?\"}]")).len);

    const result = "[{\"question\":\"Push it?\",\"answer\":\"Legitimate, push\"}]";
    var items: std.ArrayList(summarize.Item) = .empty;
    try appendItems(arena, &items, .{ .role = .tool, .tool_call_id = "q", .tool_name = "ask_user_question", .content = result, .user_answer = true });
    try appendItems(arena, &items, .{ .role = .tool, .tool_call_id = "s", .tool_name = "shell", .content = result });
    try appendItems(arena, &items, .{ .role = .tool, .tool_call_id = "t", .tool_name = "toolbox", .content = result, .user_answer = true });
    try std.testing.expectEqual(@as(usize, 1), items.items[0].tool_result.answers.len);
    try std.testing.expectEqualStrings("Legitimate, push", items.items[0].tool_result.answers[0]);
    try std.testing.expectEqual(@as(usize, 0), items.items[1].tool_result.answers.len);
    try std.testing.expectEqual(@as(usize, 1), items.items[2].tool_result.answers.len);
}

test "a message fx sent the model on its own is a note for the summary, never the user's words" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var items: std.ArrayList(summarize.Item) = .empty;
    try appendItems(arena, &items, .{ .role = .user, .content = "None of the requested images were read by Vision.", .recovery_prompt = true });
    try appendItems(arena, &items, .{ .role = .user, .content = "Continue the turn. fx hook context:\nverify", .recovery_prompt = true });
    try appendItems(arena, &items, .{ .role = .user, .content = "use the staging key", .restored_steering = true, .context_origin = .user_turn });
    try std.testing.expectEqual(@as(usize, 3), items.items.len);
    try std.testing.expectEqualStrings("None of the requested images were read by Vision.", items.items[0].note);
    try std.testing.expectEqualStrings("Continue the turn. fx hook context:\nverify", items.items[1].note);
    try std.testing.expectEqualStrings("use the staging key", items.items[2].user);
}

fn savedOutputHandle(memory: ?types.ToolResultMemory, content: []const u8) []const u8 {
    const saved = memory orelse return "";
    const handle = saved.output_handle orelse return "";
    if (!saved.truncated or std.mem.find(u8, content, handle) != null) return "";
    return handle;
}

test "a clipped result keeps the handle of its saved whole output" {
    const handle = "result-read_tool_result-2.txt";
    const clipped_page: types.ToolResultMemory = .{ .output_handle = handle, .truncated = true };
    try std.testing.expectEqualStrings(handle, savedOutputHandle(clipped_page, "first page\n... [tool result truncated]"));
    try std.testing.expectEqualStrings("", savedOutputHandle(.{ .output_handle = handle }, "whole text"));
    try std.testing.expectEqualStrings("", savedOutputHandle(clipped_page, "preview; full result: " ++ handle));
    try std.testing.expectEqualStrings("", savedOutputHandle(null, "no memory"));
}

test "an unreadable checkpoint numbers new turns, tool calls and ledgers after the saved ones" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var memory = records.MemoryStore{ .alloc = std.testing.allocator };
    defer memory.deinit();
    const store = memory.store();
    try records.save(arena, store, .{ .kind = .turn, .number = 3 }, "turn three");
    try records.save(arena, store, .{ .kind = .tool, .number = 7 }, "tool seven");
    try records.save(arena, store, .{ .kind = .tool, .number = 2 }, "tool two");
    try records.save(arena, store, .{ .kind = .ledger, .number = 2 }, "ledger two");
    try store.write(arena, "result-shell-1.txt", "not a record");

    const broken = "fx-compactor-v1\n{\"turns\": [";
    const earlier = (try earlierFrom(arena, store, broken)).?;
    try std.testing.expectEqualStrings(broken, earlier.earlier);
    try std.testing.expectEqual(@as(usize, 3), earlier.turn_count);
    try std.testing.expectEqual(@as(usize, 7), earlier.tool_count);
    try std.testing.expectEqual(@as(usize, 2), earlier.ledger_count);
    try std.testing.expectEqual(@as(usize, 0), (try earlierFrom(arena, null, broken)).?.turn_count);

    const impossible = std.fmt.comptimePrint("fx-compactor-v1\n{{\"tool_count\":{d}}}", .{std.math.maxInt(usize)});
    try store.write(arena, std.fmt.comptimePrint("compacted-T{d}.txt", .{std.math.maxInt(usize)}), "damaged");
    const recovered = (try earlierFrom(arena, store, impossible)).?;
    try std.testing.expectEqualStrings(impossible, recovered.earlier);
    try std.testing.expectEqual(@as(usize, 7), recovered.tool_count);
}

fn fuzzNotesCount(_: void, smith: *std.testing.Smith) !void {
    var buffer: [1024]u8 = undefined;
    const len: usize = @intCast(smith.slice(&buffer));
    const text = buffer[0..len];
    var flags: [2][64]bool = undefined;
    const count: usize = smith.valueRangeAtMost(u8, 0, 64);
    const first: usize = smith.valueRangeAtMost(u16, 1, 300);
    const folds = smith.valueRangeAtMost(u8, 0, 1) == 1;
    var whole: progress.Counter = .{};
    whole.begin(count, folds);
    whole.startPart(flags[0][0..count], first, true);
    whole.feed(text);
    var split: progress.Counter = .{};
    split.begin(count, folds);
    split.startPart(flags[1][0..count], first, true);
    var last: u8 = 0;
    var at: usize = 0;
    while (at < text.len) {
        const size: usize = if (smith.eos()) text.len else smith.valueRangeAtMost(u8, 1, 32);
        const end = @min(text.len, at + size);
        split.feed(text[at..end]);
        const now = split.percent();
        try std.testing.expect(now >= last);
        try std.testing.expect(now <= 100);
        last = now;
        at = end;
    }
    try std.testing.expectEqual(whole.percent(), split.percent());
    try std.testing.expect(whole.covered_count <= count);
}

test "the notes count keeps its laws on fuzzed replies" {
    const tails: []const []const @import("fuzz_seed").Read = &.{
        &.{},
        &.{ .{ .int = 12 }, .{ .int = 1 }, .{ .int = 1 } },
        &.{ .{ .int = 64 }, .{ .int = 300 }, .{ .int = 0 }, .{ .eos = false }, .{ .int = 7 }, .{ .eos = false }, .{ .int = 32 } },
    };
    const seeds = @import("fuzz_seed").slicesThen(.{""}, tails[0..2]) ++ @import("fuzz_seed").slicesThen(.{
        "Turn 1\nIn between: none\nT1: ran it\n- **T2**: read it\n\nRules:\nnone\n\n## Facts\nF1 (T1): x\n",
        "T1\u{2013}T999:\nRules:\nFacts:\nDecisions:\nStatus:\nOpen:\nEarlier:\n",
    }, tails);
    try @import("fuzz_seed").expectSeedsReadWhole({}, fuzzNotesCount, &seeds);
    try std.testing.fuzz({}, fuzzNotesCount, .{ .corpus = &(seeds ++ @import("fuzz_corpus").compaction_progress.*) });
}

test "every saved input of the compaction_progress fuzz target starts with the length of the bytes it holds" {
    try @import("fuzz_seed").expectSavedSlices(@import("fuzz_corpus").compaction_progress);
}

test "a checkpoint's provider block survives a round trip on fuzzed bytes" {
    try std.testing.fuzz({}, fuzzProviderBlock, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "fx-compactor-v1\n{\"entries\":[],\"used\":[],\"earlier\":\"\",\"turns\":[],\"provider\":{\"provider\":\"gateway\",\"model\":\"anthropic/claude-fable-5.2\",\"text\":\"sum\",\"parts_json\":\"[]\",\"kept_turns\":3,\"runtime_context\":[\"ctx\"]}}",
            "fx-compactor-v1\n{\"earlier\":\"e\",\"provider\":{\"provider\":\"gateway\",\"model\":\"openai/gpt-6.1-sol\",\"parts_json\":\"[{}]\"}}",
            "fx-compactor-v1\n{\"provider\":null}",
            "fx-compactor-v1\n{\"earlier\":\"e\",\"runtime_context\":[\"ctx\",\"rt\"]}",
            "fx-compactor-v1\n{",
            "plain summary",
        }) ++ @import("fuzz_corpus").checkpoint_provider_block.*),
    });
}

test "every saved input of the checkpoint_provider_block fuzz target starts with the length of the bytes it holds" {
    try @import("fuzz_seed").expectSavedSlices(@import("fuzz_corpus").checkpoint_provider_block);
}

fn fuzzProviderBlock(_: void, smith: *std.testing.Smith) anyerror!void {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var buffer: [4096]u8 = undefined;
    const bytes = buffer[0..@intCast(smith.slice(&buffer))];
    const payload = try checkpoint.parse(arena, bytes) orelse return;
    const encoded = try checkpoint.encode(arena, payload);
    const copy = if (payload.provider) |block| block.runtime_context else payload.runtime_context;
    const kept_copy = try checkpoint.savedRuntimeContext(arena, encoded);
    try std.testing.expectEqual(copy.len, kept_copy.len);
    for (copy, kept_copy) |a, b| try std.testing.expectEqualStrings(a, b);
    const block = payload.provider orelse return;
    const kept = (try checkpoint.providerBlock(arena, encoded)) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings(block.provider, kept.provider);
    try std.testing.expectEqualStrings(block.model, kept.model);
    try std.testing.expectEqualStrings(block.text, kept.text);
    try std.testing.expectEqualStrings(block.parts_json, kept.parts_json);
    try std.testing.expectEqual(block.kept_turns, kept.kept_turns);
    try std.testing.expectEqual(block.runtime_context.len, kept.runtime_context.len);
    for (block.runtime_context, kept.runtime_context) |a, b| try std.testing.expectEqualStrings(a, b);
    try std.testing.expect((try checkpoint.modelText(arena, encoded)) != null);
}

test {
    _ = window;
    _ = summarize;
    _ = @import("lint.zig");
    _ = ledger;
    _ = model;
    _ = checkpoint;
    _ = records;
    _ = settings;
    _ = trace;
    _ = progress;
}
