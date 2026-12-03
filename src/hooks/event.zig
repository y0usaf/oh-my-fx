const std = @import("std");

pub const EventName = enum {
    session_start,
    session_end,
    user_prompt_submit,
    instructions_loaded,
    pre_model_request,
    post_model_request,
    pre_tool_use,
    permission_request,
    permission_denied,
    post_tool_use,
    post_tool_use_failure,
    post_tool_batch,
    stop,
    stop_failure,
    interrupt,
    subagent_start,
    subagent_stop,
    pre_compact,
    post_compact,
    notification,
    config_change,
    pre_model_switch,
    post_model_switch,
    turn_end,

    pub fn fileName(self: EventName) []const u8 {
        return switch (self) {
            .session_start => "SessionStart",
            .session_end => "SessionEnd",
            .user_prompt_submit => "UserPromptSubmit",
            .instructions_loaded => "InstructionsLoaded",
            .pre_model_request => "PreModelRequest",
            .post_model_request => "PostModelRequest",
            .pre_tool_use => "PreToolUse",
            .permission_request => "PermissionRequest",
            .permission_denied => "PermissionDenied",
            .post_tool_use => "PostToolUse",
            .post_tool_use_failure => "PostToolUseFailure",
            .post_tool_batch => "PostToolBatch",
            .stop => "Stop",
            .stop_failure => "StopFailure",
            .interrupt => "Interrupt",
            .subagent_start => "SubagentStart",
            .subagent_stop => "SubagentStop",
            .pre_compact => "PreCompact",
            .post_compact => "PostCompact",
            .notification => "Notification",
            .config_change => "ConfigChange",
            .pre_model_switch => "PreModelSwitch",
            .post_model_switch => "PostModelSwitch",
            .turn_end => "TurnEnd",
        };
    }

    pub fn fromFileName(name: []const u8) ?EventName {
        for (user_events) |tag| {
            if (std.mem.eql(u8, name, tag.fileName())) return tag;
        }
        return null;
    }

    pub fn capabilities(self: EventName) Capabilities {
        return switch (self) {
            .session_start => .{ .context = true, .match = .source },
            .session_end => .{ .match = .reason },
            .user_prompt_submit => .{ .deny = true, .rewrite = true, .context = true, .stop_turn = true },
            .instructions_loaded => .{ .deny = true, .match = .load_reason },
            .pre_model_request => .{},
            .post_model_request => .{},
            .pre_tool_use => .{
                .allow = true,
                .ask = true,
                .deny = true,
                .rewrite = true,
                .context = true,
                .stop_turn = true,
                .match = .tool_name,
            },
            .permission_request => .{ .allow = true, .deny = true, .match = .tool_name },
            .permission_denied => .{ .retry = true, .match = .tool_name },
            .post_tool_use => .{ .context = true, .stop_turn = true, .replace_output = true, .match = .tool_name },
            .post_tool_use_failure => .{ .context = true, .stop_turn = true, .match = .tool_name },
            .post_tool_batch => .{ .context = true, .stop_turn = true },
            .stop => .{ .continue_turn = true },
            .stop_failure => .{},
            .interrupt => .{},
            .subagent_start => .{ .context = true },
            .subagent_stop => .{ .continue_turn = true },
            .pre_compact => .{ .deny = true, .context = true, .match = .trigger },
            .post_compact => .{ .match = .trigger },
            .notification => .{ .match = .notification_type },
            .config_change => .{ .deny = true, .match = .source },
            .pre_model_switch => .{ .deny = true },
            .post_model_switch => .{ .context = true },
            .turn_end => .{},
        };
    }
};

pub const user_events: [23]EventName = .{
    .session_start,
    .session_end,
    .user_prompt_submit,
    .instructions_loaded,
    .pre_model_request,
    .post_model_request,
    .pre_tool_use,
    .permission_request,
    .permission_denied,
    .post_tool_use,
    .post_tool_use_failure,
    .post_tool_batch,
    .stop,
    .stop_failure,
    .interrupt,
    .subagent_start,
    .subagent_stop,
    .pre_compact,
    .post_compact,
    .notification,
    .config_change,
    .pre_model_switch,
    .post_model_switch,
};

const MatchKind = enum { none, tool_name, source, reason, load_reason, trigger, notification_type };

pub const Capabilities = struct {
    allow: bool = false,
    ask: bool = false,
    deny: bool = false,
    rewrite: bool = false,
    context: bool = false,
    continue_turn: bool = false,
    stop_turn: bool = false,
    replace_output: bool = false,
    retry: bool = false,
    match: MatchKind = .none,
};

pub const Surface = enum { interactive, ask, acp, libfx, subagent };

pub const Scope = struct {
    surface: Surface,
    session_id: ?[]const u8 = null,
    turn_id: ?u64 = null,
    subagent_id: ?u64 = null,
    cwd: []const u8,
    project_dir: []const u8,
    permission_mode: []const u8,
    transcript_path: ?[]const u8 = null,
};

pub const Value = union(enum) {
    string: []const u8,
    json: []const u8,
    boolean: bool,
    integer: i64,
    null_value,
};

pub const Field = struct { key: []const u8, value: Value };

pub const Event = struct {
    name: EventName,
    scope: Scope,
    match_value: ?[]const u8 = null,
    fields: []const Field = &.{},
    updated_input_max_depth: usize = 256,
};

test "every user event round-trips through its file name" {
    try std.testing.expectEqual(@as(usize, 23), user_events.len);
    for (user_events) |tag| {
        const parsed = EventName.fromFileName(tag.fileName());
        try std.testing.expect(parsed != null);
        try std.testing.expectEqual(tag, parsed.?);
    }
}

test "internal and unknown file names do not parse" {
    try std.testing.expect(EventName.fromFileName("TurnEnd") == null);
    try std.testing.expect(EventName.fromFileName("pretooluse") == null);
    try std.testing.expect(EventName.fromFileName("") == null);
}

test "capabilities of key events" {
    const pre = EventName.pre_tool_use.capabilities();
    try std.testing.expect(pre.allow and pre.ask and pre.deny and pre.rewrite and pre.context and pre.stop_turn);
    try std.testing.expect(!pre.continue_turn);
    try std.testing.expectEqual(MatchKind.tool_name, pre.match);

    const permission = EventName.permission_request.capabilities();
    try std.testing.expect(permission.allow and permission.deny);
    try std.testing.expect(!permission.ask);

    const stop = EventName.stop.capabilities();
    try std.testing.expect(stop.continue_turn);
    try std.testing.expect(!stop.deny and !stop.context and !stop.stop_turn);

    const end = EventName.session_end.capabilities();
    try std.testing.expect(!end.allow and !end.ask and !end.deny and !end.rewrite and !end.context);
    try std.testing.expect(!end.continue_turn and !end.stop_turn and !end.replace_output and !end.retry);
    try std.testing.expectEqual(MatchKind.reason, end.match);

    const turn_end_caps = EventName.turn_end.capabilities();
    try std.testing.expect(!turn_end_caps.allow and !turn_end_caps.ask and !turn_end_caps.deny);
    try std.testing.expect(!turn_end_caps.rewrite and !turn_end_caps.context);
    try std.testing.expect(!turn_end_caps.continue_turn and !turn_end_caps.stop_turn);
    try std.testing.expect(!turn_end_caps.replace_output and !turn_end_caps.retry);
}
