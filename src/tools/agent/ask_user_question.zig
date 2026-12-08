const std = @import("std");
const fmt_rt = @import("../../core/shared/fmt_rt.zig");
const observation = @import("../../core/agent/runtime/observation.zig");
const question_answer = @import("../../core/agent/question_answer.zig");
const question_prompt = @import("../../core/agent/question_prompt.zig");
const display_width = @import("../../core/shared/display_width.zig");
const core_types = @import("../../core/shared/types.zig");
const subagent_model_contract = @import("../../core/subagent/model_contract.zig");
const text_utils = @import("../../core/shared/text_utils.zig");
const tool_args = @import("../../core/tooling/tool_args.zig");
const tool_dispatch = @import("../../core/tooling/tool_dispatch.zig");

const Allocator = std.mem.Allocator;

const whitespace = " \t\r\n";
const legacy_permission_request_sentinel =
    "(ask_user_question: permission_request_id is no longer supported; use the safety review advice to choose a different action)";

pub const cancel_sentinel = "(user cancelled the question)";
pub const sent_to_parent_text = "fx sent your question to your parent, not to the user. Its answer arrives as a message from your parent, which starts your next turn once this one ends. End this turn now with a short status, unless other work in your task does not need the answer.";
const not_sent_lead = "fx could not send your question to your parent: ";
const not_sent_tail = " Decide from your task, or end your turn with the question as your report.";
pub const not_available_sentinel = "(ask_user_question is only available in the interactive shell; ask the user freeform instead)";

const invalid_args_sentinel = "(ask_user_question: invalid arguments; provide {questions})";
const question_count_sentinel = std.fmt.comptimePrint(
    "(ask_user_question: provide 1 to {d} questions)",
    .{question_answer.max_questions},
);

const QuestionBatchParseError = Allocator.Error || error{
    InvalidArguments,
    MissingQuestions,
    QuestionsNotArray,
    QuestionCount,
    QuestionNotObject,
    MissingQuestionText,
    QuestionTextNotString,
    EmptyQuestionText,
    MissingOptions,
    OptionsNotArray,
    OptionCount,
    OptionNotObject,
    MissingOptionLabel,
    OptionLabelNotString,
    EmptyOptionLabel,
    DuplicateOptionLabel,
};

const ParsePosition = struct {
    question: usize = 0,
    option: usize = 0,
};

pub const Input = struct {
    args_json: []u8,

    pub fn deinit(self: *Input, alloc: Allocator) void {
        alloc.free(self.args_json);
        self.* = .{ .args_json = &.{} };
    }
};

pub const Requester = struct {
    observer: ?*observation.Observer = null,
    call_id: ?[]const u8 = null,
    ctx: ?*anyopaque,
    response_alloc: Allocator,
    request: tool_dispatch.AskQuestionBatchFn,
};

pub fn decode(ctx: tool_dispatch.DispatchContext, args_json: []const u8) tool_dispatch.DispatchError!tool_dispatch.DecodeResult {
    const input = try ctx.allocator.create(Input);
    errdefer ctx.allocator.destroy(input);
    input.* = .{ .args_json = try ctx.allocator.dupe(u8, args_json) };
    errdefer input.deinit(ctx.allocator);

    return .{ .input = .{ .ptr = input, .deinit_fn = inputDeinit } };
}

fn inputDeinit(ptr: *anyopaque, alloc: Allocator) void {
    const input: *Input = @ptrCast(@alignCast(ptr));
    input.deinit(alloc);
    alloc.destroy(input);
}

pub fn validate(
    ctx: tool_dispatch.DispatchContext,
    erased: tool_dispatch.ToolInput,
) tool_dispatch.DispatchError!?[]u8 {
    const input = erased.as(Input);
    if (try hasLegacyPermissionRequestId(ctx.scratch_allocator, input.args_json)) {
        return try ctx.allocator.dupe(u8, legacy_permission_request_sentinel);
    }
    return null;
}

fn hasLegacyPermissionRequestId(
    alloc: Allocator,
    args_json: []const u8,
) Allocator.Error!bool {
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, args_json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    defer parsed.deinit();
    return parsed.value == .object and
        parsed.value.object.get("permission_request_id") != null;
}

pub fn call(ctx: tool_dispatch.DispatchContext, erased: tool_dispatch.ToolInput) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    const input = erased.as(Input);
    if (ctx.questions_go_to_parent) return askParent(ctx, input.args_json);
    const request = ctx.ask_question_batch orelse {
        return .{ .success = try ctx.allocator.dupe(u8, not_available_sentinel) };
    };
    const output = executeWithRequester(ctx.allocator, ctx.scratch_allocator, input.args_json, .{
        .observer = ctx.observer,
        .call_id = ctx.tool_call_id,
        .ctx = ctx.ask_question_ctx,
        .response_alloc = ctx.allocator,
        .request = request,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .failure = try fmt_rt.allocPrint(ctx.allocator, "ask_user_question failed: {s}", .{@errorName(err)}) },
    };
    return .{ .success = output };
}

fn askParent(ctx: tool_dispatch.DispatchContext, args_json: []const u8) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    var arena_state = std.heap.ArenaAllocator.init(ctx.scratch_allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var position: ParsePosition = .{};
    const entries = parseQuestionBatch(arena, args_json, &position) catch |err|
        return .{ .success = try invalidArgsBody(ctx.allocator, err, position) };
    const provider = ctx.subagent_provider orelse
        return .{ .success = try notSentBody(ctx.allocator, "this run has no way to reach it.") };
    const text = try parentQuestionText(arena, entries);
    var request = subagent_model_contract.validateRequest(arena, .{ .message = .{
        .agent = subagent_model_contract.parent_agent,
        .message = text,
    } }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .success = try notSentBody(ctx.allocator, "the question is too long to send; ask a shorter one.") },
    };
    const result = try provider.execute(arena, &request, ctx.tool_call_id);
    return switch (result.status) {
        .success => .{ .success = try ctx.allocator.dupe(u8, sent_to_parent_text) },
        .failure => .{ .success = try notSentBody(ctx.allocator, result.body) },
    };
}

fn notSentBody(alloc: Allocator, why: []const u8) Allocator.Error![]u8 {
    return std.mem.concat(alloc, u8, &.{ not_sent_lead, why, not_sent_tail });
}

fn parentQuestionText(arena: Allocator, entries: []const core_types.QuestionBatchEntry) Allocator.Error![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    const writer = &out.writer;
    writeParentQuestion(writer, entries) catch return error.OutOfMemory;
    return out.written();
}

fn writeParentQuestion(writer: *std.Io.Writer, entries: []const core_types.QuestionBatchEntry) std.Io.Writer.Error!void {
    try writer.writeAll(if (entries.len == 1) "I have a question for you. fx sends it to you instead of the user.\n" else "I have questions for you. fx sends them to you instead of the user.\n");
    for (entries, 1..) |entry, number| {
        try fmt_rt.print(writer, "\n{d}. {s}\n", .{ number, entry.question });
        for (entry.options) |option| {
            try fmt_rt.print(writer, "   - {s}", .{option.label});
            if (option.description) |description| try fmt_rt.print(writer, ": {s}", .{description});
            try writer.writeAll("\n");
        }
    }
    try writer.writeAll("\nAnswer with the subagent tool: action \"message\" to me, with the answer. If only the user can answer, ask the user with ask_user_question and tell them who asks and why, then send me their answer.");
}

pub fn executeWithRequester(result_alloc: Allocator, scratch_alloc: Allocator, args_json: []const u8, requester: Requester) ![]u8 {
    var parse_arena_state = std.heap.ArenaAllocator.init(scratch_alloc);
    defer parse_arena_state.deinit();
    const parse_arena = parse_arena_state.allocator();

    var position: ParsePosition = .{};
    const entries = parseQuestionBatch(parse_arena, args_json, &position) catch |err| return invalidArgsBody(result_alloc, err, position);
    const wait = if (requester.observer) |observer| observer.beginWait(.{ .kind = .question, .call_id = requester.call_id, .questions = entries }) else null;
    const answers_opt = requester.request(requester.ctx, requester.response_alloc, entries) catch |err| {
        if (wait) |value| value.end(.failed, &.{}, @errorName(err));
        return err;
    };
    if (wait) |value| value.end(if (answers_opt == null) .cancelled else .accepted, answers_opt orelse &.{}, null);
    if (answers_opt) |answers| {
        defer freeAnswers(requester.response_alloc, answers);
        return question_answer.encodeJson(result_alloc, entries, answers);
    }
    return result_alloc.dupe(u8, cancel_sentinel);
}

fn parseQuestionBatch(
    arena: Allocator,
    args_json: []const u8,
    position: *ParsePosition,
) QuestionBatchParseError![]const core_types.QuestionBatchEntry {
    var parsed = std.json.parseFromSlice(std.json.Value, arena, args_json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidArguments,
    };
    defer parsed.deinit();

    if (parsed.value != .object) return error.InvalidArguments;
    const args = parsed.value.object;

    var questions_value = args.get("questions") orelse return error.MissingQuestions;
    tool_args.normalizeCompositeArrayValue(arena, &questions_value) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.QuestionsNotArray,
    };
    if (questions_value != .array) return error.QuestionsNotArray;

    const questions_arr = questions_value.array;
    if (questions_arr.items.len < 1 or questions_arr.items.len > question_answer.max_questions) return error.QuestionCount;

    var entries_buf: std.ArrayList(core_types.QuestionBatchEntry) = .empty;
    try entries_buf.ensureTotalCapacity(arena, questions_arr.items.len);

    for (questions_arr.items, 1..) |q_item, question_number| {
        position.* = .{ .question = question_number };
        if (q_item != .object) return error.QuestionNotObject;

        const question_value = q_item.object.get("question") orelse return error.MissingQuestionText;
        if (question_value != .string) return error.QuestionTextNotString;
        const question_trimmed = std.mem.trim(u8, question_value.string, whitespace);
        if (question_trimmed.len == 0) return error.EmptyQuestionText;
        const question_safe = try dupeQuestionMarkdown(arena, question_trimmed);

        var options_value = q_item.object.get("options") orelse return error.MissingOptions;
        tool_args.normalizeCompositeArrayValue(arena, &options_value) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.OptionsNotArray,
        };
        if (options_value != .array) return error.OptionsNotArray;

        const options_arr = options_value.array;
        if (options_arr.items.len < 2 or options_arr.items.len > 6) return error.OptionCount;

        var options_buf: std.ArrayList(core_types.QuestionOption) = .empty;
        try options_buf.ensureTotalCapacity(arena, options_arr.items.len);
        var saw_freeform_label = false;

        for (options_arr.items, 1..) |item, option_number| {
            position.option = option_number;
            if (item != .object) return error.OptionNotObject;
            const label_value = item.object.get("label") orelse return error.MissingOptionLabel;
            if (label_value != .string) return error.OptionLabelNotString;
            const label_trimmed = std.mem.trim(u8, label_value.string, whitespace);
            if (label_trimmed.len == 0) return error.EmptyOptionLabel;
            const label_safe = try dupeLabelText(arena, label_trimmed);

            if (std.ascii.eqlIgnoreCase(label_safe, question_prompt.freeform_option_label)) {
                if (saw_freeform_label) return error.DuplicateOptionLabel;
                saw_freeform_label = true;
                continue;
            }
            for (options_buf.items) |existing| {
                if (std.ascii.eqlIgnoreCase(existing.label, label_safe)) return error.DuplicateOptionLabel;
            }

            var desc_slice: ?[]const u8 = null;
            if (item.object.get("description")) |desc_value| {
                if (desc_value == .string) {
                    const trimmed_desc = std.mem.trim(u8, desc_value.string, whitespace);
                    if (trimmed_desc.len > 0) desc_slice = try dupeDescriptionMarkdown(arena, trimmed_desc);
                }
            }

            options_buf.appendAssumeCapacity(.{
                .label = label_safe,
                .description = desc_slice,
            });
        }

        position.option = 0;
        entries_buf.appendAssumeCapacity(.{
            .question = question_safe,
            .markdown = true,
            .options = try options_buf.toOwnedSlice(arena),
        });
    }

    return entries_buf.toOwnedSlice(arena);
}

fn dupeLabelText(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    if (text_utils.isTerminalSafe(text)) return arena.dupe(u8, text);
    const encoded = try text_utils.encodeTerminalSafeInline(arena, text, std.math.maxInt(usize));
    return encoded.bytes;
}

fn dupeQuestionMarkdown(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var rest = text;
    while (true) {
        const end = std.mem.findAny(u8, rest, "\r\n") orelse rest.len;
        try appendMarkdownLine(arena, &out, rest[0..end]);
        if (end == rest.len) return out.items;
        try out.append(arena, '\n');
        const crlf = rest[end] == '\r' and end + 1 < rest.len and rest[end + 1] == '\n';
        rest = rest[end + @as(usize, if (crlf) 2 else 1) ..];
    }
}

fn dupeDescriptionMarkdown(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var lines = std.mem.tokenizeAny(u8, text, "\r\n");
    while (lines.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, " \t");
        if (line.len == 0) continue;
        if (out.items.len > 0) try out.append(arena, '\n');
        try appendMarkdownLine(arena, &out, line);
    }
    return out.items;
}

const markdown_tab_stop = 4;

fn appendMarkdownLine(
    arena: Allocator,
    out: *std.ArrayList(u8),
    line: []const u8,
) Allocator.Error!void {
    var column: usize = 0;
    var pieces = std.mem.splitScalar(u8, line, '\t');
    var first = true;
    while (pieces.next()) |piece| {
        if (!first) {
            const spaces = markdown_tab_stop - column % markdown_tab_stop;
            try out.appendNTimes(arena, ' ', spaces);
            column += spaces;
        }
        first = false;
        const piece_start = out.items.len;
        try text_utils.appendTerminalSafeLine(arena, out, piece);
        column += display_width.visibleWidth(out.items[piece_start..]);
    }
}

fn invalidArgsBody(
    alloc: Allocator,
    err: QuestionBatchParseError,
    position: ParsePosition,
) Allocator.Error![]u8 {
    const reason = switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidArguments => return alloc.dupe(u8, invalid_args_sentinel),
        error.MissingQuestions => return alloc.dupe(u8, "(ask_user_question: missing required array \"questions\")"),
        error.QuestionsNotArray => return alloc.dupe(u8, "(ask_user_question: \"questions\" must be an array)"),
        error.QuestionCount => return alloc.dupe(u8, question_count_sentinel),
        error.QuestionNotObject => "must be an object with a \"question\" and \"options\"",
        error.MissingQuestionText => "requires a \"question\" string",
        error.QuestionTextNotString => "\"question\" must be a string",
        error.EmptyQuestionText => "question text must not be empty",
        error.MissingOptions => "requires an \"options\" array",
        error.OptionsNotArray => "\"options\" must be an array",
        error.OptionCount => "provide 2 to 6 options",
        error.OptionNotObject => "must be an object with a \"label\"",
        error.MissingOptionLabel => "requires a \"label\" string",
        error.OptionLabelNotString => "\"label\" must be a string",
        error.EmptyOptionLabel => "label must not be empty",
        error.DuplicateOptionLabel => "label repeats an earlier option; labels must be unique within a question",
    };
    if (position.option > 0) {
        return alloc.print("(ask_user_question: question {d}, option {d}: {s})", .{ position.question, position.option, reason });
    }
    return alloc.print("(ask_user_question: question {d}: {s})", .{ position.question, reason });
}

fn freeAnswers(alloc: Allocator, answers: [][]u8) void {
    for (answers) |answer| alloc.free(answer);
    alloc.free(answers);
}

pub fn readsOnly(_: tool_dispatch.ToolInput) bool {
    return true;
}

pub fn isIrreversible(_: tool_dispatch.ToolInput) bool {
    return false;
}

const FakeRequester = struct {
    called: bool = false,
    saw_trimmed: bool = false,

    fn request(raw_ctx: ?*anyopaque, alloc: Allocator, entries: []const core_types.QuestionBatchEntry) anyerror!?[][]u8 {
        const self: *FakeRequester = @ptrCast(@alignCast(raw_ctx.?));
        self.called = true;
        if (entries.len == 1 and
            std.mem.eql(u8, entries[0].question, "Choose?") and
            entries[0].options.len == 2 and
            std.mem.eql(u8, entries[0].options[0].label, "Yes") and
            entries[0].options[0].description != null and
            std.mem.eql(u8, entries[0].options[0].description.?, "Go ahead") and
            entries[0].options[1].description == null)
        {
            self.saw_trimmed = true;
        }

        const answers = try alloc.alloc([]u8, entries.len);
        errdefer alloc.free(answers);
        var filled: usize = 0;
        errdefer {
            var i: usize = 0;
            while (i < filled) : (i += 1) alloc.free(answers[i]);
        }
        while (filled < entries.len) : (filled += 1) {
            answers[filled] = try alloc.dupe(u8, entries[filled].options[0].label);
        }
        return answers;
    }
};

const TerminalSafeRequester = struct {
    called: bool = false,
    saw_terminal_safe: bool = false,

    fn request(raw_ctx: ?*anyopaque, alloc: Allocator, entries: []const core_types.QuestionBatchEntry) anyerror!?[][]u8 {
        const self: *TerminalSafeRequester = @ptrCast(@alignCast(raw_ctx.?));
        self.called = true;
        if (entries.len == 1 and
            std.mem.eql(u8, entries[0].question, "Q\n\\x1b[31m?") and
            entries[0].markdown and
            entries[0].options.len == 2 and
            std.mem.eql(u8, entries[0].options[0].label, "Alpha Fake") and
            entries[0].options[0].description != null and
            std.mem.eql(u8, entries[0].options[0].description.?, "Desc    Gap") and
            std.mem.eql(u8, entries[0].options[1].label, "\\x1b[31mRed\\x1b[0m"))
        {
            self.saw_terminal_safe = true;
        }

        const answers = try alloc.alloc([]u8, entries.len);
        errdefer alloc.free(answers);
        var filled: usize = 0;
        errdefer {
            var i: usize = 0;
            while (i < filled) : (i += 1) alloc.free(answers[i]);
        }
        while (filled < entries.len) : (filled += 1) {
            answers[filled] = try alloc.dupe(u8, entries[filled].options[0].label);
        }
        return answers;
    }
};

const OtherLabelRequester = struct {
    option_counts: [2]usize = .{ 0, 0 },

    fn request(raw_ctx: ?*anyopaque, alloc: Allocator, entries: []const core_types.QuestionBatchEntry) anyerror!?[][]u8 {
        const self: *OtherLabelRequester = @ptrCast(@alignCast(raw_ctx.?));
        for (entries, 0..) |entry, index| {
            self.option_counts[index] = entry.options.len;
            for (entry.options) |option| {
                if (std.ascii.eqlIgnoreCase(option.label, "Other")) return error.TestUnexpectedResult;
            }
        }
        const answers = try alloc.alloc([]u8, entries.len);
        errdefer alloc.free(answers);
        var filled: usize = 0;
        errdefer for (answers[0..filled]) |answer| alloc.free(answer);
        while (filled < entries.len) : (filled += 1) {
            answers[filled] = try alloc.dupe(u8, entries[filled].options[0].label);
        }
        return answers;
    }
};

const MultilineRequester = struct {
    question: []const u8 = "",
    descriptions: [3][]const u8 = .{ "", "", "" },
    labels: [3][]const u8 = .{ "", "", "" },
    markdown: bool = false,
    arena: Allocator,

    fn request(raw_ctx: ?*anyopaque, alloc: Allocator, entries: []const core_types.QuestionBatchEntry) anyerror!?[][]u8 {
        const self: *MultilineRequester = @ptrCast(@alignCast(raw_ctx.?));
        self.question = try self.arena.dupe(u8, entries[0].question);
        self.markdown = entries[0].markdown;
        for (entries[0].options, 0..) |option, index| {
            self.labels[index] = try self.arena.dupe(u8, option.label);
            self.descriptions[index] = try self.arena.dupe(u8, option.description orelse "");
        }
        const answers = try alloc.alloc([]u8, 1);
        errdefer alloc.free(answers);
        answers[0] = try alloc.dupe(u8, entries[0].options[0].label);
        return answers;
    }
};

const batch_option_count = 6;

const FullBatchRequester = struct {
    calls: usize = 0,
    entry_count: usize = 0,
    entries_in_order: bool = true,

    fn request(raw_ctx: ?*anyopaque, alloc: Allocator, entries: []const core_types.QuestionBatchEntry) anyerror!?[][]u8 {
        const self: *FullBatchRequester = @ptrCast(@alignCast(raw_ctx.?));
        self.calls += 1;
        self.entry_count = entries.len;
        for (entries, 0..) |entry, index| {
            var expected_buf: [32]u8 = undefined;
            const expected = try std.mem.print(&expected_buf, "Question {d}?", .{index + 1});
            if (!std.mem.eql(u8, entry.question, expected) or entry.options.len != batch_option_count) {
                self.entries_in_order = false;
            }
        }

        const answers = try alloc.alloc([]u8, entries.len);
        errdefer alloc.free(answers);
        var filled: usize = 0;
        errdefer for (answers[0..filled]) |answer| alloc.free(answer);
        while (filled < entries.len) : (filled += 1) {
            answers[filled] = try alloc.dupe(u8, entries[filled].options[filled % batch_option_count].label);
        }
        return answers;
    }
};

const ParentRouteFixture = struct {
    sent: ?[]u8 = null,
    agent: ?[]u8 = null,
    refuse: bool = false,
    no_provider: bool = false,
    asked_user: bool = false,

    fn execute(raw: ?*anyopaque, alloc: Allocator, request: *subagent_model_contract.Request, _: []const u8) @import("../../core/subagent/tool_provider.zig").ExecuteError!@import("../../core/subagent/tool_provider.zig").Result {
        const self: *ParentRouteFixture = @ptrCast(@alignCast(raw.?));
        self.agent = try std.testing.allocator.dupe(u8, request.message.agent);
        self.sent = try std.testing.allocator.dupe(u8, request.message.message);
        if (self.refuse) return .{ .status = .failure, .body = try alloc.dupe(u8, "{\"ok\":false,\"error\":\"queue_full\"}") };
        return .{ .status = .success, .body = try alloc.dupe(u8, "{\"ok\":true}") };
    }

    fn askUser(raw: ?*anyopaque, _: Allocator, _: []const core_types.QuestionBatchEntry) anyerror!?[][]u8 {
        const self: *ParentRouteFixture = @ptrCast(@alignCast(raw.?));
        self.asked_user = true;
        return error.TestUnexpectedQuestionBatch;
    }

    fn deinit(self: *ParentRouteFixture) void {
        if (self.sent) |text| std.testing.allocator.free(text);
        if (self.agent) |name| std.testing.allocator.free(name);
    }

    fn run(self: *ParentRouteFixture, args_json: []const u8) !tool_dispatch.ToolResult {
        const alloc = std.testing.allocator;
        const decoded = try decode(.{ .allocator = alloc }, args_json);
        const input = switch (decoded) {
            .failure => |body| {
                alloc.free(body);
                return error.TestExpectedEqual;
            },
            .input => |owned| owned,
        };
        defer input.deinit(alloc);
        return call(.{
            .allocator = alloc,
            .scratch_allocator = alloc,
            .tool_call_id = "child-ask",
            .ask_question_ctx = self,
            .ask_question_batch = askUser,
            .questions_go_to_parent = true,
            .subagent_provider = if (self.no_provider) null else .{ .context = self, .execute_fn = execute },
        }, input);
    }
};
