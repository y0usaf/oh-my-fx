const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const agent_frame = @import("../shared/agent_frame.zig");
const child_state = @import("child_state.zig");
const domain = @import("domain.zig");
const model_contract = @import("model_contract.zig");
const profiles = @import("../profiles/profiles.zig");
const types = @import("../shared/types.zig");

const Allocator = std.mem.Allocator;

const max_named_open: usize = 8;

pub const Refusal = union(enum) {
    invalid_json,
    invalid_agent: AgentFault,
    invalid_message,
    invalid_instructions,
    invalid_report,
    invalid_model,
    invalid_effort,
    invalid_profile,
    invalid_parent_message,
    host_unavailable,
    caller_unavailable: CallerFault,
    wait_unavailable,
    child_busy,
    override_after_create,
    child_closing,
    child_unavailable: Unavailable,
    child_not_persistent,
    child_cancelled,
    child_restarting,
    state_unavailable,
    operation_conflict,
    queue_full: QueueFault,
    no_parent: ParentFault,
    host_failure: HostFault,

    pub fn code(self: Refusal) []const u8 {
        return @tagName(self);
    }

    fn sentence(self: Refusal, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (self) {
            .invalid_json => try writer.writeAll("The arguments are not valid JSON. Send one JSON object with \"action\" and the fields that action takes."),
            .invalid_agent => |fault| try writer.writeAll(switch (fault) {
                .name => agent_name_rule,
                .parent_target => "stop, close, approve, and deny take the name of a subagent you started. \"parent\" is the agent that started you and works only with message.",
                .empty_list => "close with agents needs at least one subagent name.",
                .too_many => too_many_agents_rule,
            }),
            .invalid_message => try writer.writeAll(message_rule),
            .invalid_instructions => try writer.writeAll(instructions_rule),
            .invalid_report => try writer.writeAll("report must be \"final\", \"every_turn\", or \"never\". Leave the field out to keep the rule it has, which is final until you change it."),
            .invalid_model => try writer.writeAll(model_rule),
            .invalid_effort => try writer.writeAll(effort_rule),
            .invalid_profile => try writer.writeAll(profile_rule),
            .invalid_parent_message => try writer.writeAll("A message to \"parent\" takes only message. Send it without instructions, report, model, effort or profile."),
            .host_unavailable => try writer.writeAll("Subagents are not available in this session. Do the work yourself."),
            .caller_unavailable => |fault| try writer.writeAll(switch (fault) {
                .not_owner => "Only the agent that started the subagents can message, stop, close or list them. You can still send a message to \"parent\".",
                .unidentified => "fx could not tell which agent made this call, so it was refused. Continue without it.",
            }),
            .wait_unavailable => try writer.writeAll("wait is not available here. A subagent's report arrives on its own when its work ends, so keep working or end your turn."),
            .child_busy => try writer.writeAll("The subagent is busy, and instructions can only be set while it is idle. Send the message again without instructions, or wait for its report and then send it with them."),
            .override_after_create => try writer.writeAll("model, effort and profile are fixed when a subagent is created, so this one keeps its own: send the message again without them. To change them, close it and start a new one, which loses its conversation."),
            .child_closing => try writer.writeAll("The subagent is being closed and takes no message. Once it is gone, a message to its name starts a new one, or use another name."),
            .child_unavailable => |unavailable| switch (unavailable) {
                .not_open => |named| try writeNotOpen(writer, named.agent, named.open),
                .finished => try writer.writeAll("That subagent has finished and takes no more messages. Message a new name to start another."),
            },
            .child_not_persistent => try writer.writeAll("That subagent comes from an older session and takes no messages. Message a new name to start another."),
            .child_cancelled => try writer.writeAll("The subagent's turn was cancelled before it took the message, so it was not sent. Call status, then send it again."),
            .child_restarting => try writer.writeAll("fx asked its agents to stop for an upgrade restart, so the message was not sent. Send it again later."),
            .state_unavailable => try writer.writeAll("fx could not reach the subagent's turn, so the message was not sent. Call status, then send it again."),
            .operation_conflict => try writer.writeAll("This call reuses the id of an earlier call that carried different content, so nothing was sent. Send the message again."),
            .queue_full => |fault| try writer.writeAll(switch (fault) {
                .subagent => subagent_queue_full,
                .parent => parent_queue_full,
            }),
            .no_parent => |fault| try writer.writeAll(switch (fault) {
                .none => "You have no parent agent, because you are the main agent. Say it in your reply to the user.",
                .unreachable_now => "Your parent cannot take a message now. Put it in your final reply instead.",
                .restarting => "fx asked your parent to stop for an upgrade restart, so it cannot take a message now. Put it in your final reply instead.",
            }),
            .host_failure => |fault| try writer.writeAll(switch (fault) {
                .subagent_limit => subagent_limit,
                .internal => "fx hit an internal error before it could finish this call. Call status to see where your subagents stand, then try again; if it fails again, do the work yourself.",
            }),
        }
    }

    pub fn body(self: Refusal, alloc: Allocator) Allocator.Error![]u8 {
        var text: std.Io.Writer.Allocating = .init(alloc);
        defer text.deinit();
        self.sentence(&text.writer) catch return error.OutOfMemory;
        return try model_contract.encodeResultAlloc(alloc, .{
            .ok = false,
            .result = text.written(),
            .error_code = self.code(),
        });
    }
};

const AgentFault = enum {
    name,
    parent_target,
    empty_list,
    too_many,
};

const CallerFault = enum {
    not_owner,
    unidentified,
};

const Unavailable = union(enum) {
    not_open: struct { agent: []const u8, open: []const []const u8 },
    finished,
};

const QueueFault = enum {
    subagent,
    parent,
};

const ParentFault = enum {
    none,
    unreachable_now,
    restarting,
};

const HostFault = enum {
    subagent_limit,
    internal,
};

const agent_name_rule = std.fmt.comptimePrint(
    "agent must be a name of 1 to {d} characters: lowercase letters, digits, \"_\" or \"-\", starting with a letter or digit.",
    .{domain.max_agent_name_bytes},
);
const too_many_agents_rule = std.fmt.comptimePrint(
    "close takes at most {d} subagent names at once. Split the list and try again.",
    .{child_state.max_children},
);
const message_rule = std.fmt.comptimePrint(
    "message must be 1 to {d} bytes of valid text with no NUL character. Send it again within that limit.",
    .{domain.max_message_bytes},
);
const instructions_rule = std.fmt.comptimePrint(
    "instructions must be 1 to {d} bytes of valid text with no NUL character. Leave the field out if you have none.",
    .{domain.max_instructions_bytes},
);
const model_rule = std.fmt.comptimePrint(
    "model must be 1 to {d} bytes of valid text with no control character and no space at either end. Leave the field out to use the default.",
    .{domain.max_model_bytes},
);
const effort_rule = std.fmt.comptimePrint(
    "effort must be one word of up to {d} letters, digits, \"-\", \"_\" or \".\", such as low, medium or high. Leave the field out to use the default.",
    .{types.ReasoningEffort.max_name_bytes},
);
const profile_rule = std.fmt.comptimePrint(
    "profile must be 1 to {d} characters: lowercase letters, digits, \"-\" or \"_\". Leave the field out to start in the main profile.",
    .{profiles.max_name_bytes},
);
const subagent_limit = std.fmt.comptimePrint(
    "This session already has {d} open subagents, the most it holds. Close one you are done with, or send a message to one that exists.",
    .{child_state.max_children},
);
const subagent_queue_full = std.fmt.comptimePrint(
    "The subagent already has {d} of your messages waiting. Call wait for its report, then send this one again.",
    .{agent_frame.queue_cap},
);
const parent_queue_full = std.fmt.comptimePrint(
    "Your parent already has {d} messages from its subagents waiting, the most it holds. Put the rest in your final reply.",
    .{agent_frame.queue_cap},
);

fn writeNotOpen(writer: *std.Io.Writer, agent: []const u8, open: []const []const u8) std.Io.Writer.Error!void {
    try fmt_rt.print(writer, "No open subagent is named \"{s}\". ", .{agent});
    try writeOpenRoster(writer, open);
}

pub fn writeOpenRoster(writer: *std.Io.Writer, open: []const []const u8) std.Io.Writer.Error!void {
    if (open.len == 0) return writer.writeAll("You have no open subagents.");
    try writer.writeAll("Open subagents: ");
    const named = @min(open.len, max_named_open);
    for (open[0..named], 0..) |name, index| {
        if (index > 0) try writer.writeAll(", ");
        try writer.writeAll(name);
    }
    if (open.len > named) try fmt_rt.print(writer, ", and {d} more; status lists every one", .{open.len - named});
    try writer.writeByte('.');
}

pub fn fromValidation(err: model_contract.ValidationError) Allocator.Error!Refusal {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.InvalidAgent => .{ .invalid_agent = .name },
        error.EmptyAgentList => .{ .invalid_agent = .empty_list },
        error.TooManyAgents => .{ .invalid_agent = .too_many },
        error.InvalidParentTarget => .{ .invalid_agent = .parent_target },
        error.InvalidReport => .invalid_report,
        error.InvalidParentMessage => .invalid_parent_message,
        error.InvalidInstructions => .invalid_instructions,
        error.InvalidMessage => .invalid_message,
        error.InvalidModel => .invalid_model,
        error.InvalidEffort => .invalid_effort,
        error.InvalidProfile => .invalid_profile,
    };
}

pub fn fromReject(code: model_contract.RejectCode) Refusal {
    return switch (code) {
        .child_busy => .child_busy,
        .child_unavailable => .{ .child_unavailable = .finished },
        .child_not_persistent => .child_not_persistent,
    };
}
