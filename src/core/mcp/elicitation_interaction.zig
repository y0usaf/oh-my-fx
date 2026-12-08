const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const elicitation = @import("elicitation.zig");
const mrtr = @import("mrtr.zig");
const mem_utils = @import("../shared/mem_utils.zig");
const text_utils = @import("../shared/text_utils.zig");
const types = @import("../shared/types.zig");
const tool_mcp_runtime = @import("../tooling/tool_mcp_runtime.zig");
const json_decode = @import("../shared/json_decode.zig");
const json_depth = @import("../shared/json_depth.zig");
const server_json_depth = @import("server_json_depth.zig");
const debug_trace = @import("../shared/debug_trace.zig");

const Allocator = std.mem.Allocator;

pub const Error = elicitation.Error || mrtr.Error || error{
    BrowserOpenFailed,
    InvalidAnswer,
    McpInputTimedOut,
    PresentationLimitExceeded,
    QuestionFailed,
    RetryLimitExceeded,
    TerminalHungUp,
    UnsupportedInputRequest,
};

pub const Questioner = struct {
    context: *anyopaque,
    ask_fn: *const fn (
        *anyopaque,
        Allocator,
        []const types.QuestionBatchEntry,
        i64,
        ?*const std.atomic.Value(bool),
    ) anyerror!?[][]u8,

    pub fn ask(
        self: Questioner,
        alloc: Allocator,
        entries: []const types.QuestionBatchEntry,
        deadline_ms: i64,
        cancel_flag: ?*const std.atomic.Value(bool),
    ) Error!?[][]u8 {
        return self.ask_fn(self.context, alloc, entries, deadline_ms, cancel_flag) catch |err|
            return switch (err) {
                error.McpInputTimedOut => error.McpInputTimedOut,
                error.TerminalHungUp => error.TerminalHungUp,
                else => error.QuestionFailed,
            };
    }
};

pub const Browser = struct {
    context: ?*anyopaque = null,
    open_fn: *const fn (?*anyopaque, Allocator, []const u8) anyerror!bool,

    pub fn open(self: Browser, alloc: Allocator, url: []const u8) Error!bool {
        return self.open_fn(self.context, alloc, url) catch return error.BrowserOpenFailed;
    }
};

pub const Options = struct {
    questioner: Questioner,
    browser: Browser,
    capabilities: elicitation.Capabilities,
    max_form_attempts: usize = 8,
    compact_forms: bool = false,
};

const Speaker = struct {
    kind: tool_mcp_runtime.OriginKind,
    server_name: []const u8,

    fn of(origin: tool_mcp_runtime.InputOrigin) Speaker {
        return .{ .kind = origin.kind, .server_name = origin.server_name };
    }

    fn subject(self: Speaker, alloc: Allocator, name: []const u8) Allocator.Error![]u8 {
        return switch (self.kind) {
            .mcp_server => fmt_rt.allocPrint(alloc, "MCP server {s}", .{name}),
            .host => alloc.dupe(u8, "fx"),
        };
    }

    fn request(self: Speaker, alloc: Allocator, name: []const u8) Allocator.Error![]u8 {
        return switch (self.kind) {
            .mcp_server => fmt_rt.allocPrint(alloc, "MCP server {s} requests", .{name}),
            .host => alloc.dupe(u8, "fx asks"),
        };
    }
};

pub fn declinedText(alloc: Allocator, server: []const u8, err: anyerror) Allocator.Error!?[]u8 {
    const reason: []const u8 = switch (err) {
        error.Cancelled, error.TerminalHungUp => return null,
        error.LimitExceeded, error.MetadataLimitExceeded, error.PresentationLimitExceeded => "the form is larger than fx can show",
        error.RetryLimitExceeded => "the answers did not fit the form after several tries",
        error.SecretField => "the form asks for a secret, which fx never takes in a form",
        error.InvalidInputRequired, error.InvalidRequest, error.InvalidSchema, error.UnsupportedSchema => "fx can't show the form: it is invalid, has a field type fx doesn't support, or asks for a secret",
        error.InvalidInputResponses, error.InvalidResponse, error.InvalidAnswer => "the answers did not fit the form",
        error.InvalidUrl, error.InsecureUrl => "the link in it is not a safe web address",
        error.UnsupportedMode, error.UnsupportedAction, error.UnsupportedInputRequest, error.McpInputRequired => "it asks for input that fx can't take here",
        error.McpInputTimedOut, error.Timeout, error.McpOperationTimedOut => "no answer came in time",
        error.BrowserOpenFailed => "fx couldn't open the browser",
        error.QuestionFailed => "fx couldn't show the question",
        error.OutOfMemory => "fx ran out of memory",
        else => "something went wrong",
    };
    const name = (try text_utils.encodeTerminalSafeInline(alloc, server, 160)).bytes;
    return try fmt_rt.allocPrint(alloc, "MCP server '{s}' asked for input, and fx declined it: {s}.", .{ name, reason });
}

pub fn respond(
    alloc: Allocator,
    origin: tool_mcp_runtime.InputOrigin,
    required: tool_mcp_runtime.InputRequired,
    options: Options,
) Error![]u8 {
    const requests = try mrtr.readRequests(
        alloc,
        required.requests,
        required.input_requests_json,
        origin.wire,
        .{},
    );
    defer {
        for (requests) |*request| request.deinit(alloc);
        alloc.free(requests);
    }
    if (requests.len == 0) return error.UnsupportedInputRequest;
    if (required.legacy_url_phase == .await_completion) {
        return answerLegacyUrlCompletion(
            alloc,
            Speaker.of(origin),
            requests,
            required.legacy_url_completion_signal orelse return error.InvalidAnswer,
            origin.deadline_ms,
            options.questioner,
        );
    }

    const responses = try alloc.alloc([]u8, requests.len);
    var response_count: usize = 0;
    errdefer {
        for (responses[0..response_count]) |response| alloc.free(response);
        alloc.free(responses);
    }

    var cancelled = false;
    for (requests) |request| {
        const response_json = if (cancelled)
            try alloc.dupe(u8, "{\"action\":\"cancel\"}")
        else switch (request.payload) {
            .elicitation_create => |elicitation_request| response: {
                if (!options.capabilities.supports(elicitation_request.mode)) return error.UnsupportedMode;
                const result = switch (elicitation_request.mode) {
                    .form => try answerForm(
                        alloc,
                        Speaker.of(origin),
                        elicitation_request,
                        origin.deadline_ms,
                        origin.lifecycle_cancel_flag,
                        options,
                    ),
                    .url => try answerUrl(
                        alloc,
                        Speaker.of(origin),
                        elicitation_request,
                        origin.deadline_ms,
                        origin.lifecycle_cancel_flag,
                        options,
                    ),
                    .unknown => return error.UnsupportedMode,
                };
                if (std.mem.eql(u8, result, "{\"action\":\"cancel\"}")) cancelled = true;
                break :response result;
            },
            else => return error.UnsupportedInputRequest,
        };
        responses[response_count] = response_json;
        response_count += 1;
    }

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try out.writer.writeByte('{');
    for (requests, responses, 0..) |request, response, index| {
        if (index > 0) try out.writer.writeByte(',');
        try out.writer.writeAll(request.key);
        try out.writer.writeByte(':');
        try out.writer.writeAll(response);
    }
    try out.writer.writeByte('}');
    const result = try out.toOwnedSlice();
    for (responses) |response| alloc.free(response);
    alloc.free(responses);
    return result;
}

const FieldValue = struct {
    name: []const u8,
    answered: bool = false,
    json: ?[]u8,
    choice_label: ?[]u8 = null,

    fn deinit(self: *FieldValue, alloc: Allocator) void {
        if (self.json) |value| alloc.free(value);
        if (self.choice_label) |label| alloc.free(label);
        self.* = undefined;
    }
};

fn traceDroppedFormAnswers(values: []const FieldValue, reason: []const u8) void {
    if (!debug_trace.isScopeEnabled("mcp")) return;
    var answered: usize = 0;
    for (values) |value| {
        if (value.answered) answered += 1;
    }
    if (answered == 0) return;
    debug_trace.logf("mcp", "mcp elicitation dropped form answers count={d} reason={s}", .{ answered, reason });
}

const FieldAnswer = union(enum) {
    cancelled,
    declined,
    value: ?[]u8,
    choice: ChosenChoice,
};

const ChosenChoice = struct {
    json: []u8,
    index: usize,
};

const FillAction = enum {
    enter,
    use_default,
    skip,
    cancelled,
};

const FillKind = enum {
    scalar,
    single_select,
    multi_select,

    fn action_label(self: FillKind) []const u8 {
        return switch (self) {
            .scalar => "Enter value",
            .single_select => "Select value",
            .multi_select => "Choose values",
        };
    }
};

const SingleAnswer = union(enum) {
    cancelled,
    invalid,
    answer: []u8,
};

const compact_max_choices: usize = 3;

fn formIsCompact(speaker: Speaker, compact_forms: bool, form: elicitation.FormSchema) bool {
    if (form.fields.len != 1) return false;
    const field = form.fields[0];
    if (field.kind != .single_select or field.choices.len > compact_max_choices) return false;
    return compact_forms or speaker.kind == .host;
}

fn answerForm(
    alloc: Allocator,
    speaker: Speaker,
    request: elicitation.Request,
    deadline_ms: i64,
    cancel_flag: ?*const std.atomic.Value(bool),
    options: Options,
) Error![]u8 {
    const display_name = try terminalSafeAlloc(alloc, speaker.server_name);
    defer alloc.free(display_name);
    const display_speaker: Speaker = .{ .kind = speaker.kind, .server_name = display_name };
    const display_message = try terminalSafeAlloc(alloc, request.message);
    defer alloc.free(display_message);
    var form = try elicitation.parseFormSchema(
        alloc,
        request.wire,
        request.requested_schema_json orelse return error.InvalidAnswer,
        .{},
    );
    defer form.deinit(alloc);
    const compact = formIsCompact(speaker, options.compact_forms, form);

    const values = try alloc.alloc(FieldValue, form.fields.len);
    for (form.fields, values) |field, *value| {
        value.* = .{ .name = field.name, .json = null };
    }
    var sent = false;
    var drop_reason: []const u8 = "cancelled";
    defer {
        if (!sent) traceDroppedFormAnswers(values, drop_reason);
        for (values) |*value| value.deinit(alloc);
        alloc.free(values);
    }
    return askForm(alloc, display_speaker, display_message, request, form, values, compact, deadline_ms, cancel_flag, options, &sent, &drop_reason) catch |err| {
        drop_reason = @errorName(err);
        return err;
    };
}

fn askForm(
    alloc: Allocator,
    display_speaker: Speaker,
    display_message: []const u8,
    request: elicitation.Request,
    form: elicitation.FormSchema,
    values: []FieldValue,
    compact: bool,
    deadline_ms: i64,
    cancel_flag: ?*const std.atomic.Value(bool),
    options: Options,
    sent: *bool,
    drop_reason: *[]const u8,
) Error![]u8 {
    var attempt: usize = 0;
    while (attempt < options.max_form_attempts) : (attempt += 1) {
        var cancelled = false;
        var invalid = false;
        for (form.fields, values) |field, *current| {
            const answer = answerField(
                alloc,
                display_speaker,
                display_message,
                field,
                current.*,
                deadline_ms,
                cancel_flag,
                options.questioner,
                compact,
            ) catch |err| switch (err) {
                error.InvalidAnswer => {
                    invalid = true;
                    break;
                },
                else => return err,
            };
            var chosen_index: ?usize = null;
            const value = switch (answer) {
                .declined => {
                    drop_reason.* = "declined";
                    return alloc.dupe(u8, "{\"action\":\"decline\"}");
                },
                .cancelled => {
                    cancelled = true;
                    break;
                },
                .value => |value| value,
                .choice => |chosen| blk: {
                    chosen_index = chosen.index;
                    break :blk chosen.json;
                },
            };
            if (current.json) |previous| alloc.free(previous);
            current.json = value;
            if (current.choice_label) |previous| alloc.free(previous);
            current.choice_label = null;
            current.choice_label = if (chosen_index) |index|
                try choiceLabelAlloc(alloc, field.choices, &.{}, index)
            else if (value) |json|
                try choiceLabelFor(alloc, field, json)
            else
                null;
            current.answered = true;
        }
        if (cancelled) return alloc.dupe(u8, "{\"action\":\"cancel\"}");
        if (invalid or !allFieldsAnswered(values)) {
            if (!try retryInvalidForm(
                alloc,
                display_speaker,
                deadline_ms,
                cancel_flag,
                options.questioner,
            )) return alloc.dupe(u8, "{\"action\":\"cancel\"}");
            continue;
        }

        const response = try buildAcceptedFormResponse(alloc, values);
        var response_owned = true;
        defer if (response_owned) alloc.free(response);
        const action = elicitation.validateResponse(alloc, request, response, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                if (!try retryInvalidForm(
                    alloc,
                    display_speaker,
                    deadline_ms,
                    cancel_flag,
                    options.questioner,
                )) return alloc.dupe(u8, "{\"action\":\"cancel\"}");
                continue;
            },
        };
        std.debug.assert(action == .accept);
        if (compact) {
            response_owned = false;
            sent.* = true;
            return response;
        }

        const review_question = try buildReviewQuestion(
            alloc,
            display_speaker,
            display_message,
            form,
            values,
        );
        defer alloc.free(review_question);
        const review_options = [_]types.QuestionOption{
            .{ .label = "Submit" },
            .{ .label = "Edit" },
            .{ .label = "Decline" },
            .{ .label = "Cancel" },
        };
        const review_answer = switch (try ask_single(
            alloc,
            review_question,
            &review_options,
            .none,
            deadline_ms,
            cancel_flag,
            options.questioner,
        )) {
            .cancelled => return alloc.dupe(u8, "{\"action\":\"cancel\"}"),
            .invalid => continue,
            .answer => |decision_text| decision_text,
        };
        defer alloc.free(review_answer);
        if (std.mem.eql(u8, review_answer, "Submit")) {
            response_owned = false;
            sent.* = true;
            return response;
        }
        if (std.mem.eql(u8, review_answer, "Decline")) {
            drop_reason.* = "declined";
            return alloc.dupe(u8, "{\"action\":\"decline\"}");
        }
        if (std.mem.eql(u8, review_answer, "Cancel")) {
            return alloc.dupe(u8, "{\"action\":\"cancel\"}");
        }
        if (!std.mem.eql(u8, review_answer, "Edit")) continue;
    }
    return error.RetryLimitExceeded;
}

fn answerField(
    alloc: Allocator,
    speaker: Speaker,
    request_message: []const u8,
    field: elicitation.Field,
    current: FieldValue,
    deadline_ms: i64,
    cancel_flag: ?*const std.atomic.Value(bool),
    questioner: Questioner,
    compact: bool,
) Error!FieldAnswer {
    if (compact and !current.answered) {
        return answerCompactField(alloc, speaker, request_message, field, deadline_ms, cancel_flag, questioner);
    }
    if (current.answered) {
        const keep = try askToKeepCurrentValue(
            alloc,
            speaker,
            field,
            current.choice_label,
            current.json,
            deadline_ms,
            cancel_flag,
            questioner,
        );
        switch (keep) {
            .cancelled => return .cancelled,
            .edit => {},
            .keep => return .{ .value = if (current.json) |json|
                try alloc.dupe(u8, json)
            else
                null },
        }
    }
    if (field.kind == .multi_select) {
        return answerMultiSelect(
            alloc,
            speaker,
            request_message,
            field,
            deadline_ms,
            cancel_flag,
            questioner,
        );
    }

    const display_name = try terminalSafeAlloc(alloc, field.displayName());
    defer alloc.free(display_name);
    const display_description = if (field.description) |description|
        try terminalSafeAlloc(alloc, description)
    else
        null;
    defer if (display_description) |description| alloc.free(description);
    const opening = try speaker.request(alloc, speaker.server_name);
    defer alloc.free(opening);
    const question = if (display_description) |description|
        try alloc.print(
            "{s} {s}{s} — {s}\nReason: {s}",
            .{
                opening,
                display_name,
                if (field.required) " (required)" else " (optional)",
                description,
                request_message,
            },
        )
    else
        try alloc.print(
            "{s} {s}{s}\nReason: {s}",
            .{
                opening,
                display_name,
                if (field.required) " (required)" else " (optional)",
                request_message,
            },
        );
    defer alloc.free(question);
    if (field.default_json != null or !field.required) {
        const fill_kind: FillKind = if (field.kind == .single_select) .single_select else .scalar;
        switch (try choose_fill_action(
            alloc,
            speaker,
            request_message,
            display_name,
            field,
            fill_kind,
            deadline_ms,
            cancel_flag,
            questioner,
        )) {
            .enter => {},
            .use_default => return .{ .value = try alloc.dupe(u8, field.default_json.?) },
            .skip => return .{ .value = null },
            .cancelled => return .cancelled,
        }
    }

    var option_list: std.ArrayList(types.QuestionOption) = .empty;
    defer {
        if (field.kind == .single_select) {
            for (option_list.items) |option| {
                alloc.free(@constCast(option.label));
                if (option.description) |description| alloc.free(@constCast(description));
            }
        }
        option_list.deinit(alloc);
    }
    switch (field.kind) {
        .boolean => {},
        .single_select => for (field.choices, 0..) |choice, choice_index| {
            const label = try choiceLabelAlloc(alloc, field.choices, &.{}, choice_index);
            var owns_label = true;
            errdefer if (owns_label) alloc.free(label);
            const description = if (choice.description) |raw| blk: {
                const safe = try terminalSafeAlloc(alloc, raw);
                break :blk safe;
            } else null;
            var owns_description = description != null;
            errdefer if (owns_description) alloc.free(@constCast(description.?));
            try option_list.append(alloc, .{ .label = label, .description = description });
            owns_label = false;
            owns_description = false;
        },
        .string, .number, .integer => {},
        .multi_select => unreachable,
    }
    if (field.kind == .single_select) {
        return singleSelectAnswer(alloc, field, question, option_list.items, deadline_ms, cancel_flag, questioner);
    }
    const boolean_options = [_]types.QuestionOption{
        .{ .label = "True" },
        .{ .label = "False" },
    };
    const question_options: []const types.QuestionOption = switch (field.kind) {
        .boolean => &boolean_options,
        .single_select => unreachable,
        .string, .number, .integer => &.{},
        .multi_select => unreachable,
    };
    const answer = try ask_one(
        alloc,
        question,
        question_options,
        deadline_ms,
        cancel_flag,
        questioner,
    ) orelse return .cancelled;
    defer alloc.free(answer);

    const result: []u8 = switch (field.kind) {
        .string => try stringifyString(alloc, answer),
        .number, .integer => try validateNumberAnswer(alloc, answer),
        .boolean => if (std.mem.eql(u8, answer, "True"))
            try alloc.dupe(u8, "true")
        else if (std.mem.eql(u8, answer, "False"))
            try alloc.dupe(u8, "false")
        else
            return error.InvalidAnswer,
        .single_select => unreachable,
        .multi_select => unreachable,
    };
    errdefer alloc.free(result);
    elicitation.validateFieldJson(alloc, field, result, .{}) catch |err| switch (err) {
        error.InvalidResponse => return error.InvalidAnswer,
        else => return err,
    };
    return .{ .value = result };
}

const CompactAction = union(enum) {
    value: ?[]const u8,
    decline,
    cancel,
};

fn answerCompactField(
    alloc: Allocator,
    speaker: Speaker,
    message: []const u8,
    field: elicitation.Field,
    deadline_ms: i64,
    cancel_flag: ?*const std.atomic.Value(bool),
    questioner: Questioner,
) Error!FieldAnswer {
    var arena: std.heap.ArenaAllocator = .init(alloc);
    defer mem_utils.deinit_arena(arena);
    const temp = arena.allocator();
    const display_name = try terminalSafeAlloc(temp, field.displayName());
    const description = try terminalSafeAlloc(temp, field.description orelse "");
    const opening = try speaker.request(temp, speaker.server_name);
    const question = try temp.print(
        "{s} {s}{s}\n{s}\nReason: {s}\nChoose an option to submit.",
        .{ opening, display_name, if (field.required) " (required)" else " (optional)", description, message },
    );
    var choices: std.ArrayList(types.QuestionOption) = .empty;
    var actions: std.ArrayList(CompactAction) = .empty;
    std.debug.assert(field.kind == .single_select);
    var controls: std.ArrayList([]const u8) = .empty;
    try controls.appendSlice(temp, &.{ "Decline", "Cancel" });
    if (field.default_json != null) try controls.append(temp, "Use default");
    if (!field.required) try controls.append(temp, "Skip");
    for (field.choices, 0..) |choice, index| {
        try choices.append(temp, .{
            .label = try choiceLabelAlloc(temp, field.choices, controls.items, index),
            .description = if (choice.description) |desc| try terminalSafeAlloc(temp, desc) else null,
        });
        try actions.append(temp, .{ .value = try stringifyString(temp, choice.value) });
    }
    if (field.default_json) |default| {
        try choices.append(temp, .{ .label = "Use default", .description = try terminalSafeAlloc(temp, default) });
        try actions.append(temp, .{ .value = default });
    }
    if (!field.required) {
        try choices.append(temp, .{ .label = "Skip", .description = "Submit without this optional field" });
        try actions.append(temp, .{ .value = null });
    }
    try choices.appendSlice(temp, &.{ .{ .label = "Decline" }, .{ .label = "Cancel" } });
    try actions.appendSlice(temp, &.{ .decline, .cancel });
    const answer = switch (try ask_single(
        temp,
        question,
        choices.items,
        .choice,
        deadline_ms,
        cancel_flag,
        questioner,
    )) {
        .cancelled => return .cancelled,
        .invalid => return error.InvalidAnswer,
        .answer => |answer| answer,
    };
    const parsed = json_decode.parseFromSlice(struct {
        option: usize,
    }, temp, answer, .{}) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidAnswer;
    const index = parsed.value.option;
    if (index >= actions.items.len) return error.InvalidAnswer;
    const json = switch (actions.items[index]) {
        .decline => return .declined,
        .cancel => return .cancelled,
        .value => |value| value,
    };
    if (json) |value| {
        elicitation.validateFieldJson(temp, field, value, .{}) catch |err| switch (err) {
            error.InvalidResponse => return error.InvalidAnswer,
            else => return err,
        };
        return .{ .value = try alloc.dupe(u8, value) };
    }
    return .{ .value = null };
}

const KeepCurrentDecision = enum { keep, edit, cancelled };

fn askToKeepCurrentValue(
    alloc: Allocator,
    speaker: Speaker,
    field: elicitation.Field,
    current_label: ?[]const u8,
    current_json: ?[]const u8,
    deadline_ms: i64,
    cancel_flag: ?*const std.atomic.Value(bool),
    questioner: Questioner,
) Error!KeepCurrentDecision {
    const display_name = try terminalSafeAlloc(alloc, field.displayName());
    defer alloc.free(display_name);
    const display_value = if (current_label) |label|
        try alloc.dupe(u8, label)
    else if (current_json) |json|
        try terminalSafeAlloc(alloc, json)
    else
        try alloc.dupe(u8, "(skipped)");
    defer alloc.free(display_value);
    const who = try speaker.subject(alloc, speaker.server_name);
    defer alloc.free(who);
    const question = try alloc.print(
        "{s}: current value for {s} is {s}. Keep it or edit it?",
        .{ who, display_name, display_value },
    );
    defer alloc.free(question);
    const options = [_]types.QuestionOption{
        .{ .label = "Keep current" },
        .{ .label = "Edit value" },
        .{ .label = "Cancel" },
    };
    const answer = try ask_one(
        alloc,
        question,
        &options,
        deadline_ms,
        cancel_flag,
        questioner,
    ) orelse return .cancelled;
    defer alloc.free(answer);
    if (std.mem.eql(u8, answer, "Keep current")) return .keep;
    if (std.mem.eql(u8, answer, "Edit value")) return .edit;
    if (std.mem.eql(u8, answer, "Cancel")) return .cancelled;
    return error.InvalidAnswer;
}

fn allFieldsAnswered(values: []const FieldValue) bool {
    for (values) |value| if (!value.answered) return false;
    return true;
}

fn answerMultiSelect(
    alloc: Allocator,
    speaker: Speaker,
    request_message: []const u8,
    field: elicitation.Field,
    deadline_ms: i64,
    cancel_flag: ?*const std.atomic.Value(bool),
    questioner: Questioner,
) Error!FieldAnswer {
    const display_name = try terminalSafeAlloc(alloc, field.displayName());
    defer alloc.free(display_name);
    if (field.default_json != null or !field.required) {
        switch (try choose_fill_action(
            alloc,
            speaker,
            request_message,
            display_name,
            field,
            .multi_select,
            deadline_ms,
            cancel_flag,
            questioner,
        )) {
            .enter => {},
            .use_default => return .{ .value = try alloc.dupe(u8, field.default_json.?) },
            .skip => return .{ .value = null },
            .cancelled => return .cancelled,
        }
    }

    const who = try speaker.subject(alloc, speaker.server_name);
    defer alloc.free(who);
    var selected: std.ArrayList([]const u8) = .empty;
    defer selected.deinit(alloc);
    for (field.choices) |choice| {
        const display_title = try terminalSafeAlloc(alloc, choice.title);
        defer alloc.free(display_title);
        const question = try alloc.print(
            "{s}: include {s} in {s}?\nReason: {s}",
            .{ who, display_title, display_name, request_message },
        );
        defer alloc.free(question);
        const choice_options = [_]types.QuestionOption{
            .{ .label = "Include" },
            .{ .label = "Exclude" },
        };
        const answer = try ask_one(
            alloc,
            question,
            &choice_options,
            deadline_ms,
            cancel_flag,
            questioner,
        ) orelse return .cancelled;
        defer alloc.free(answer);
        if (!std.mem.eql(u8, answer, "Include") and !std.mem.eql(u8, answer, "Exclude")) {
            return error.InvalidAnswer;
        }
        if (std.mem.eql(u8, answer, "Include")) try selected.append(alloc, choice.value);
    }
    if (field.min_items) |minimum| if (selected.items.len < minimum) return error.InvalidAnswer;
    if (field.max_items) |maximum| if (selected.items.len > maximum) return error.InvalidAnswer;

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try out.writer.writeByte('[');
    for (selected.items, 0..) |value, index| {
        if (index > 0) try out.writer.writeByte(',');
        try text_utils.writeJsonCompact(value, &out.writer);
    }
    try out.writer.writeByte(']');
    return .{ .value = try out.toOwnedSlice() };
}

fn choose_fill_action(
    alloc: Allocator,
    speaker: Speaker,
    request_message: []const u8,
    display_name: []const u8,
    field: elicitation.Field,
    kind: FillKind,
    deadline_ms: i64,
    cancel_flag: ?*const std.atomic.Value(bool),
    questioner: Questioner,
) Error!FillAction {
    const who = try speaker.subject(alloc, speaker.server_name);
    defer alloc.free(who);
    const question = try alloc.print(
        "{s}: choose how to fill {s}{s}.\nReason: {s}",
        .{
            who,
            display_name,
            if (field.required) " (required)" else " (optional)",
            request_message,
        },
    );
    defer alloc.free(question);

    var options: [3]types.QuestionOption = undefined;
    var option_count: usize = 0;
    if (kind == .multi_select and field.default_json != null) {
        options[option_count] = .{ .label = "Use default" };
        option_count += 1;
    }
    options[option_count] = .{ .label = kind.action_label() };
    option_count += 1;
    if (kind != .multi_select and field.default_json != null) {
        options[option_count] = .{ .label = "Use default" };
        option_count += 1;
    }
    if (!field.required) {
        options[option_count] = .{ .label = "Skip" };
        option_count += 1;
    }

    const answer = try ask_one(
        alloc,
        question,
        options[0..option_count],
        deadline_ms,
        cancel_flag,
        questioner,
    ) orelse return .cancelled;
    defer alloc.free(answer);
    if (std.mem.eql(u8, answer, kind.action_label())) return .enter;
    if (std.mem.eql(u8, answer, "Use default") and field.default_json != null) {
        return .use_default;
    }
    if (std.mem.eql(u8, answer, "Skip") and !field.required) return .skip;
    return error.InvalidAnswer;
}

fn retryInvalidForm(
    alloc: Allocator,
    speaker: Speaker,
    deadline_ms: i64,
    cancel_flag: ?*const std.atomic.Value(bool),
    questioner: Questioner,
) Error!bool {
    const who = try speaker.subject(alloc, speaker.server_name);
    defer alloc.free(who);
    const question = switch (speaker.kind) {
        .host => try alloc.dupe(u8, "Your answer did not fit the question. Edit the form or cancel?"),
        .mcp_server => try alloc.print(
            "A response for {s} did not satisfy the requested form constraints. Edit the form or cancel?",
            .{who},
        ),
    };
    defer alloc.free(question);
    const options = [_]types.QuestionOption{
        .{ .label = "Edit" },
        .{ .label = "Cancel" },
    };
    const answer = switch (try ask_single(
        alloc,
        question,
        &options,
        .none,
        deadline_ms,
        cancel_flag,
        questioner,
    )) {
        .cancelled, .invalid => return false,
        .answer => |answer| answer,
    };
    defer alloc.free(answer);
    if (std.mem.eql(u8, answer, "Edit")) return true;
    if (std.mem.eql(u8, answer, "Cancel")) return false;
    return false;
}

fn buildAcceptedFormResponse(alloc: Allocator, values: []const FieldValue) Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try out.writer.writeAll("{\"action\":\"accept\",\"content\":{");
    var wrote = false;
    for (values) |value| {
        const json = value.json orelse continue;
        if (wrote) try out.writer.writeByte(',');
        try text_utils.writeJsonCompact(value.name, &out.writer);
        try out.writer.writeByte(':');
        try out.writer.writeAll(json);
        wrote = true;
    }
    try out.writer.writeAll("}}");
    return out.toOwnedSlice();
}

fn buildReviewQuestion(
    alloc: Allocator,
    speaker: Speaker,
    message: []const u8,
    form: elicitation.FormSchema,
    values: []const FieldValue,
) Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    const who = try speaker.subject(alloc, speaker.server_name);
    defer alloc.free(who);
    try out.writer.print(
        "Review the completed form requested by {s}.\nReason: {s}\nCurrent values:\n",
        .{ who, message },
    );
    for (values, 0..) |value, index| {
        const label = if (index < form.fields.len) form.fields[index].displayName() else value.name;
        const display_label = try terminalSafeAlloc(alloc, label);
        defer alloc.free(display_label);
        try out.writer.print("- {s}: ", .{display_label});
        if (value.choice_label) |chosen| {
            try out.writer.writeAll(chosen);
        } else if (value.json) |json| {
            const display_json = try terminalSafeAlloc(alloc, json);
            defer alloc.free(display_json);
            try out.writer.writeAll(display_json);
        } else {
            try out.writer.writeAll("(skipped)");
        }
        try out.writer.writeByte('\n');
    }
    try out.writer.writeAll("Choose Submit, Edit, Decline, or Cancel.");
    return out.toOwnedSlice();
}

fn stringifyString(alloc: Allocator, value: []const u8) Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try text_utils.writeJsonCompact(value, &out.writer);
    return out.toOwnedSlice();
}

fn choiceLabelFor(alloc: Allocator, field: elicitation.Field, json: []const u8) Error!?[]u8 {
    if (field.kind != .single_select) return null;
    const parsed = json_decode.parseFromSlice([]const u8, alloc, json, .{}) catch |err|
        return if (err == error.OutOfMemory) error.OutOfMemory else null;
    defer parsed.deinit();
    for (field.choices, 0..) |choice, index| {
        if (std.mem.eql(u8, parsed.value, choice.value)) {
            return try choiceLabelAlloc(alloc, field.choices, &.{}, index);
        }
    }
    return null;
}

fn validateNumberAnswer(
    alloc: Allocator,
    answer: []const u8,
) Error![]u8 {
    const trimmed = std.mem.trim(u8, answer, " \t\r\n");
    if (trimmed.len == 0) return error.InvalidAnswer;
    if (json_depth.exceedsDepth(trimmed, server_json_depth.max_server_json_depth)) return error.InvalidAnswer;
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, trimmed, .{
        .parse_numbers = false,
    }) catch return error.InvalidAnswer;
    defer parsed.deinit();
    const valid = switch (parsed.value) {
        .integer, .float, .number_string => true,
        else => false,
    };
    if (!valid) return error.InvalidAnswer;
    return alloc.dupe(u8, trimmed);
}

const ambiguous_choice_attempts = 3;
const ambiguous_choice_notice = "That matches more than one choice. Type its number.";

fn singleSelectAnswer(
    alloc: Allocator,
    field: elicitation.Field,
    question: []const u8,
    options: []const types.QuestionOption,
    deadline_ms: i64,
    cancel_flag: ?*const std.atomic.Value(bool),
    questioner: Questioner,
) Error!FieldAnswer {
    const index = (try askChoiceIndex(alloc, question, options, deadline_ms, cancel_flag, questioner)) orelse
        return .cancelled;
    const value = try stringifyString(alloc, field.choices[index].value);
    errdefer alloc.free(value);
    elicitation.validateFieldJson(alloc, field, value, .{}) catch |err| switch (err) {
        error.InvalidResponse => return error.InvalidAnswer,
        else => return err,
    };
    return .{ .choice = .{ .json = value, .index = index } };
}

fn askChoiceIndex(
    alloc: Allocator,
    question: []const u8,
    options: []const types.QuestionOption,
    deadline_ms: i64,
    cancel_flag: ?*const std.atomic.Value(bool),
    questioner: Questioner,
) Error!?usize {
    var notice = false;
    for (0..ambiguous_choice_attempts) |attempt| {
        const asked = if (notice)
            try alloc.print("{s}\n{s}", .{ question, ambiguous_choice_notice })
        else
            try alloc.dupe(u8, question);
        defer alloc.free(asked);
        const answer = switch (try ask_single(alloc, asked, options, .choice, deadline_ms, cancel_flag, questioner)) {
            .cancelled => return null,
            .invalid => return error.InvalidAnswer,
            .answer => |answer| answer,
        };
        defer alloc.free(answer);
        switch (try choiceAnswerIndex(alloc, options, answer)) {
            .none => return error.InvalidAnswer,
            .one => |index| return index,
            .many => {
                debug_trace.logf(
                    "mcp",
                    "mcp elicitation dropped an ambiguous typed choice answer: it matched more than one choice attempt={d} of {d}",
                    .{ attempt + 1, ambiguous_choice_attempts },
                );
                notice = true;
            },
        }
    }
    debug_trace.logf(
        "mcp",
        "mcp elicitation dropped the typed choice answer: every answer matched more than one choice",
        .{},
    );
    return error.InvalidAnswer;
}

const ChoiceAnswer = union(enum) {
    none,
    one: usize,
    many,
};

const ChoiceWire = struct {
    option: ?usize = null,
    value: ?[]const u8 = null,
};

fn choiceAnswerIndex(
    alloc: Allocator,
    options: []const types.QuestionOption,
    answer: []const u8,
) Error!ChoiceAnswer {
    const parsed = json_decode.parseFromSlice(ChoiceWire, alloc, answer, .{}) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return error.InvalidAnswer;
    };
    defer parsed.deinit();
    if (parsed.value.option) |index| {
        if (parsed.value.value != null) return error.InvalidAnswer;
        return if (index < options.len) .{ .one = index } else .none;
    }
    const text = parsed.value.value orelse return error.InvalidAnswer;
    return labelMatch(options, text);
}

fn labelMatch(options: []const types.QuestionOption, answer: []const u8) ChoiceAnswer {
    var found: ?usize = null;
    for (options, 0..) |option, index| {
        if (!std.mem.eql(u8, answer, option.label)) continue;
        if (found != null) return .many;
        found = index;
    }
    const index = found orelse return .none;
    return .{ .one = index };
}

fn choiceLabelAlloc(
    alloc: Allocator,
    choices: []const elicitation.Choice,
    reserved: []const []const u8,
    choice_index: usize,
) Error![]u8 {
    const title = try terminalSafeAlloc(alloc, choices[choice_index].title);
    defer alloc.free(title);
    if (!try titleRepeats(alloc, choices, reserved, choice_index, title)) return alloc.dupe(u8, title);
    const value = try terminalSafeAlloc(alloc, choices[choice_index].value);
    defer alloc.free(value);
    return alloc.print("{s} ({s})", .{ title, value });
}

fn titleRepeats(
    alloc: Allocator,
    choices: []const elicitation.Choice,
    reserved: []const []const u8,
    choice_index: usize,
    title: []const u8,
) Error!bool {
    for (reserved) |control| {
        if (std.mem.eql(u8, control, title)) return true;
    }
    for (choices, 0..) |other, other_index| {
        if (other_index == choice_index) continue;
        const other_title = try terminalSafeAlloc(alloc, other.title);
        defer alloc.free(other_title);
        if (std.mem.eql(u8, other_title, title)) return true;
    }
    return false;
}

fn answerUrl(
    alloc: Allocator,
    speaker: Speaker,
    request: elicitation.Request,
    deadline_ms: i64,
    cancel_flag: ?*const std.atomic.Value(bool),
    options: Options,
) Error![]u8 {
    const url = request.url orelse return error.InvalidAnswer;
    const host = request.url_host orelse return error.InvalidAnswer;
    const display_name = try terminalSafeAlloc(alloc, speaker.server_name);
    defer alloc.free(display_name);
    const opening = try speaker.request(alloc, display_name);
    defer alloc.free(opening);
    const display_host = try terminalSafeAlloc(alloc, host);
    defer alloc.free(display_host);
    const display_url = try terminalSafeAlloc(alloc, url);
    defer alloc.free(display_url);
    const warning = switch (elicitation.classifyHost(host)) {
        .ordinary => "",
        .punycode => "\nWarning: This host uses Punycode and may disguise its destination.",
        .non_ascii => "\nWarning: This host contains non-ASCII characters and may be visually ambiguous.",
    };
    const question = try alloc.print(
        "{s} an external browser action. Target host: {s}\nComplete URL: {s}{s}\nOpen it? fx will not fetch this URL or see browser contents.",
        .{ opening, display_host, display_url, warning },
    );
    defer alloc.free(question);
    const consent_options = [_]types.QuestionOption{
        .{ .label = "Open URL" },
        .{ .label = "Decline" },
    };
    const answer = try ask_one(
        alloc,
        question,
        &consent_options,
        deadline_ms,
        cancel_flag,
        options.questioner,
    ) orelse {
        return alloc.dupe(u8, "{\"action\":\"cancel\"}");
    };
    defer alloc.free(answer);
    if (std.mem.eql(u8, answer, "Decline")) {
        return alloc.dupe(u8, "{\"action\":\"decline\"}");
    }
    if (!std.mem.eql(u8, answer, "Open URL")) return error.InvalidAnswer;

    if (try options.browser.open(alloc, url)) {
        return alloc.dupe(u8, "{\"action\":\"accept\"}");
    }

    const failure_question = try alloc.print(
        "fx could not open the browser for {s}. The URL was not fetched. Continue manually, retry the browser, or cancel?",
        .{display_host},
    );
    defer alloc.free(failure_question);
    const failure_options = [_]types.QuestionOption{
        .{ .label = "Continue manually" },
        .{ .label = "Retry browser" },
        .{ .label = "Cancel" },
    };
    var retries: usize = 0;
    while (retries < 3) : (retries += 1) {
        const decision = switch (try ask_single(
            alloc,
            failure_question,
            &failure_options,
            .none,
            deadline_ms,
            cancel_flag,
            options.questioner,
        )) {
            .cancelled => return alloc.dupe(u8, "{\"action\":\"cancel\"}"),
            .invalid => continue,
            .answer => |decision_text| decision_text,
        };
        defer alloc.free(decision);
        if (std.mem.eql(u8, decision, "Continue manually")) {
            return alloc.dupe(u8, "{\"action\":\"accept\"}");
        }
        if (std.mem.eql(u8, decision, "Cancel")) {
            return alloc.dupe(u8, "{\"action\":\"cancel\"}");
        }
        if (std.mem.eql(u8, decision, "Retry browser") and try options.browser.open(alloc, url)) {
            return alloc.dupe(u8, "{\"action\":\"accept\"}");
        }
    }
    return alloc.dupe(u8, "{\"action\":\"cancel\"}");
}

fn answerLegacyUrlCompletion(
    alloc: Allocator,
    speaker: Speaker,
    requests: []const mrtr.InputRequest,
    signal: *const tool_mcp_runtime.LegacyUrlCompletionSignal,
    deadline_ms: i64,
    questioner: Questioner,
) Error![]u8 {
    for (requests) |request| {
        if (request.payload != .elicitation_create or
            request.payload.elicitation_create.mode != .url)
        {
            return error.UnsupportedInputRequest;
        }
    }
    if (signal.status.load(.acquire) == .completed) {
        return renderUniformResponses(alloc, requests, .accept);
    }
    if (signal.status.load(.acquire) == .cancelled) {
        return renderUniformResponses(alloc, requests, .cancel);
    }

    const display_name = try terminalSafeAlloc(alloc, speaker.server_name);
    defer alloc.free(display_name);
    const who = try speaker.subject(alloc, display_name);
    defer alloc.free(who);
    const question = try alloc.print(
        "Complete the browser flow requested by {s}. fx will continue automatically if the server confirms every URL request. Otherwise choose I completed it / Retry, or Cancel.",
        .{who},
    );
    defer alloc.free(question);
    const completion_options = [_]types.QuestionOption{
        .{ .label = "I completed it / Retry" },
        .{ .label = "Cancel" },
    };
    const answer_result = try ask_single(
        alloc,
        question,
        &completion_options,
        .none,
        deadline_ms,
        &signal.wake,
        questioner,
    );
    if (signal.status.load(.acquire) == .completed) {
        return renderUniformResponses(alloc, requests, .accept);
    }
    const answer = switch (answer_result) {
        .cancelled => return renderUniformResponses(alloc, requests, .cancel),
        .invalid => return error.InvalidAnswer,
        .answer => |answer| answer,
    };
    defer alloc.free(answer);
    if (std.mem.eql(u8, answer, "I completed it / Retry")) {
        return renderUniformResponses(alloc, requests, .accept);
    }
    if (std.mem.eql(u8, answer, "Cancel")) {
        return renderUniformResponses(alloc, requests, .cancel);
    }
    return error.InvalidAnswer;
}

fn renderUniformResponses(
    alloc: Allocator,
    requests: []const mrtr.InputRequest,
    action: elicitation.Action,
) Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try out.writer.writeByte('{');
    for (requests, 0..) |request, index| {
        if (index > 0) try out.writer.writeByte(',');
        try out.writer.writeAll(request.key);
        try out.writer.writeAll(switch (action) {
            .accept => ":{\"action\":\"accept\"}",
            .cancel => ":{\"action\":\"cancel\"}",
            .decline, .unknown => unreachable,
        });
    }
    try out.writer.writeByte('}');
    return out.toOwnedSlice();
}

fn terminalSafeAlloc(alloc: Allocator, raw: []const u8) Error![]u8 {
    const max_encoded_bytes = std.math.mul(usize, raw.len, 12) catch
        return error.PresentationLimitExceeded;
    var encoded = try text_utils.encodeTerminalSafe(alloc, raw, max_encoded_bytes);
    errdefer encoded.deinit(alloc);
    if (encoded.truncated) return error.PresentationLimitExceeded;
    return encoded.bytes;
}

fn ask_one(
    alloc: Allocator,
    question: []const u8,
    options: []const types.QuestionOption,
    deadline_ms: i64,
    cancel_flag: ?*const std.atomic.Value(bool),
    questioner: Questioner,
) Error!?[]u8 {
    return switch (try ask_single(
        alloc,
        question,
        options,
        .none,
        deadline_ms,
        cancel_flag,
        questioner,
    )) {
        .cancelled => null,
        .invalid => error.InvalidAnswer,
        .answer => |answer| answer,
    };
}

fn ask_single(
    alloc: Allocator,
    question: []const u8,
    options: []const types.QuestionOption,
    submission: @FieldType(types.QuestionBatchEntry, "submission"),
    deadline_ms: i64,
    cancel_flag: ?*const std.atomic.Value(bool),
    questioner: Questioner,
) Error!SingleAnswer {
    const entries = [_]types.QuestionBatchEntry{.{
        .question = question,
        .options = options,
        .submission = submission,
    }};
    const answers = try questioner.ask(alloc, &entries, deadline_ms, cancel_flag) orelse
        return .cancelled;
    if (answers.len != 1) {
        for (answers) |answer| alloc.free(answer);
        alloc.free(answers);
        return .invalid;
    }
    const answer = answers[0];
    alloc.free(answers);
    return .{ .answer = answer };
}

const FirstQuestion = struct {
    text: [512]u8 = undefined,
    len: usize = 0,

    fn questioner(self: *FirstQuestion) Questioner {
        return .{ .context = self, .ask_fn = ask };
    }

    fn ask(
        raw: *anyopaque,
        _: Allocator,
        entries: []const types.QuestionBatchEntry,
        _: i64,
        _: ?*const std.atomic.Value(bool),
    ) anyerror!?[][]u8 {
        const self: *FirstQuestion = @ptrCast(@alignCast(raw));
        if (self.len == 0) {
            self.len = entries[0].question.len;
            @memcpy(self.text[0..self.len], entries[0].question);
        }
        return null;
    }

    fn slice(self: *const FirstQuestion) []const u8 {
        return self.text[0..self.len];
    }
};

const Fixture = struct {
    answers: []const []const u8,
    answer_index: usize = 0,
    open_calls: usize = 0,
    open_results: []const bool = &.{true},
    expected_review_values: []const []const u8 = &.{},
    review_contained_values: bool = false,
    require_terminal_safe: bool = false,
    expected_display_fragments: []const []const u8 = &.{},
    saw_all_expected_display_fragments: bool = false,
    display_fragment_mask: u64 = 0,
    ask_error: bool = false,
    ask_error_after: ?usize = null,
    ask_error_value: anyerror = error.InjectedQuestionFailure,
    open_error: bool = false,
    expected_question: ?[]const u8 = null,
    saw_expected_question: bool = false,

    fn origin() @import("../tooling/tool_mcp_runtime.zig").InputOrigin {
        return originWithServer("fixture");
    }

    fn legacyOrigin() tool_mcp_runtime.InputOrigin {
        var input_origin = originWithServer("fixture");
        input_origin.wire = .legacy_mcp_2025_11;
        return input_origin;
    }

    fn originWithServer(server_name: []const u8) tool_mcp_runtime.InputOrigin {
        return .{
            .wire = .modern_mcp,
            .server_name = server_name,
            .operation = .{ .tools_call = "fixture" },
            .connection_generation = 1,
            .client_generation = 1,
            .catalog_generation = 1,
            .request_generation = 1,
            .auth_generation = 1,
            .deadline_ms = std.math.maxInt(i64),
        };
    }

    fn questioner(self: *Fixture) Questioner {
        return .{ .context = self, .ask_fn = ask };
    }

    fn browser(self: *Fixture) Browser {
        return .{ .context = self, .open_fn = open };
    }

    fn ask(
        raw: *anyopaque,
        alloc: Allocator,
        entries: []const types.QuestionBatchEntry,
        _: i64,
        _: ?*const std.atomic.Value(bool),
    ) anyerror!?[][]u8 {
        const self: *Fixture = @ptrCast(@alignCast(raw));
        if (self.ask_error or self.ask_error_after == self.answer_index) {
            return self.ask_error_value;
        }
        if (entries.len != 1 or self.answer_index >= self.answers.len) return null;
        if (self.expected_question) |expected| {
            if (std.mem.eql(u8, entries[0].question, expected)) self.saw_expected_question = true;
        }
        if (self.require_terminal_safe) {
            if (std.mem.findScalar(u8, entries[0].question, 0x1b) != null or
                std.mem.findScalar(u8, entries[0].question, 0xff) != null or
                std.mem.find(u8, entries[0].question, "\xc2\x85") != null or
                std.mem.find(u8, entries[0].question, "Line\nInjected") != null)
            {
                return error.RawTerminalControl;
            }
            for (entries[0].options) |option| {
                if (std.mem.findScalar(u8, option.label, 0x1b) != null or
                    std.mem.findScalar(u8, option.label, 0xff) != null or
                    (option.description != null and
                        std.mem.findScalar(u8, option.description.?, 0x1b) != null))
                {
                    return error.RawTerminalControl;
                }
            }
            for (self.expected_display_fragments, 0..) |expected, expected_index| {
                var found = std.mem.find(u8, entries[0].question, expected) != null;
                if (!found) for (entries[0].options) |option| {
                    if (std.mem.find(u8, option.label, expected) != null or
                        (option.description != null and
                            std.mem.find(u8, option.description.?, expected) != null))
                    {
                        found = true;
                        break;
                    }
                };
                if (found and expected_index < 64) {
                    self.display_fragment_mask |= @as(u64, 1) << @intCast(expected_index);
                }
            }
            const expected_mask = if (self.expected_display_fragments.len == 64)
                std.math.maxInt(u64)
            else
                (@as(u64, 1) << @intCast(self.expected_display_fragments.len)) - 1;
            self.saw_all_expected_display_fragments =
                self.display_fragment_mask == expected_mask;
        }
        const answer = self.answers[self.answer_index];
        self.answer_index += 1;
        if (std.mem.find(u8, entries[0].question, "Current values:") != null) {
            self.review_contained_values = true;
            for (self.expected_review_values) |expected| {
                if (std.mem.find(u8, entries[0].question, expected) == null) {
                    self.review_contained_values = false;
                    break;
                }
            }
        }
        const result = try alloc.alloc([]u8, 1);
        errdefer alloc.free(result);
        result[0] = try alloc.dupe(u8, answer);
        return result;
    }

    fn open(raw: ?*anyopaque, _: Allocator, _: []const u8) anyerror!bool {
        const self: *Fixture = @ptrCast(@alignCast(raw.?));
        if (self.open_error) return error.InjectedBrowserFailure;
        const index = self.open_calls;
        self.open_calls += 1;
        if (index >= self.open_results.len) return false;
        return self.open_results[index];
    }
};
