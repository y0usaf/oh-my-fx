const std = @import("std");
const event = @import("event.zig");
const answer = @import("answer.zig");

const Exit = struct {
    code: u8,
    stdout: []const u8,
    stderr: []const u8,
};

pub fn buildInput(alloc: std.mem.Allocator, ev: event.Event) std.mem.Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    var json: std.json.Stringify = .{ .writer = &out.writer, .options = .{} };

    writeInputObject(&json, ev) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
    };
    return out.toOwnedSlice();
}

fn writeInputObject(json: *std.json.Stringify, ev: event.Event) std.Io.Writer.Error!void {
    try json.beginObject();
    try json.objectField("session_id");
    try json.write(ev.scope.session_id);
    try json.objectField("transcript_path");
    try json.write(ev.scope.transcript_path);
    try json.objectField("cwd");
    try json.write(ev.scope.cwd);
    try json.objectField("permission_mode");
    try json.write(ev.scope.permission_mode);
    try json.objectField("hook_event_name");
    try json.write(ev.name.fileName());
    try json.objectField("fx_surface");
    try json.write(@tagName(ev.scope.surface));
    if (ev.scope.turn_id) |turn| {
        try json.objectField("fx_turn_id");
        try json.write(turn);
    }
    if (ev.scope.subagent_id) |subagent| {
        try json.objectField("agent_id");
        var buffer: [20]u8 = undefined;
        const text = std.mem.print(&buffer, "{d}", .{subagent}) catch unreachable;
        try json.write(text);
    }
    for (ev.fields) |field| {
        try json.objectField(field.key);
        switch (field.value) {
            .string => |text| try json.write(text),
            .json => |raw| {
                try json.beginWriteRaw();
                try json.writer.writeAll(raw);
                json.endWriteRaw();
            },
            .boolean => |flag| try json.write(flag),
            .integer => |number| try json.write(number),
            .null_value => try json.write(null),
        }
    }
    try json.endObject();
}

const missing_script_texts = [_][]const u8{ "No such file", "Can't open" };

pub fn firstLine(text: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    return trimmed[0..(std.mem.findScalar(u8, trimmed, '\n') orelse trimmed.len)];
}

fn namesMissingScript(err: []const u8) bool {
    for (missing_script_texts) |text| {
        if (std.mem.find(u8, err, text) != null) return true;
    }
    return false;
}

pub fn readOutput(
    arena: std.mem.Allocator,
    name: event.EventName,
    on_failure: answer.OnFailure,
    updated_input_max_depth: usize,
    exit: Exit,
) std.mem.Allocator.Error!answer.Result {
    const out = std.mem.trim(u8, exit.stdout, " \t\r\n");
    const err = std.mem.trim(u8, exit.stderr, " \t\r\n");
    const first_line = firstLine(err);
    const looks_json = out.len >= 2 and out[0] == '{' and out[out.len - 1] == '}';

    if (exit.code == 2) {
        if ((name == .stop or name == .subagent_stop) and out.len == 0 and namesMissingScript(err)) {
            return exitFailure(2, first_line);
        }
        return .{ .answer = exit2Answer(name, err) };
    }

    if (exit.code == 0) {
        if (looks_json) {
            const value = std.json.parseFromSliceLeaky(std.json.Value, arena, out, .{}) catch |caught| switch (caught) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return invalidOutput("stdout is not valid JSON"),
            };
            return jsonResult(arena, name, updated_input_max_depth, value);
        }
        if (out.len > 0 and takesPlainText(name)) {
            return .{ .answer = .{ .additional_context = out } };
        }
        return .{ .answer = .{} };
    }

    if (on_failure == .block) return exitFailure(exit.code, first_line);
    if (looks_json) {
        if (std.json.parseFromSliceLeaky(std.json.Value, arena, out, .{})) |value| {
            return jsonResult(arena, name, updated_input_max_depth, value);
        } else |caught| switch (caught) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {},
        }
    }
    return exitFailure(exit.code, first_line);
}

fn exit2Answer(name: event.EventName, err: []const u8) answer.Answer {
    switch (name) {
        .pre_tool_use, .permission_request, .user_prompt_submit, .instructions_loaded, .pre_compact, .config_change, .pre_model_switch => {
            return .{ .decision = .deny, .reason = if (err.len > 0) err else "blocked by a hook" };
        },
        .stop, .subagent_stop => {
            return .{ .continue_reason = if (err.len > 0) err else "A Stop hook asked fx to keep going." };
        },
        .post_tool_use, .post_tool_use_failure => {
            return .{ .additional_context = if (err.len > 0) err else null };
        },
        .post_tool_batch => {
            return .{ .stop_reason = if (err.len > 0) err else "A hook stopped the turn." };
        },
        else => return .{ .system_message = if (err.len > 0) err else null },
    }
}

fn takesPlainText(name: event.EventName) bool {
    return switch (name) {
        .user_prompt_submit, .session_start, .post_model_switch, .pre_compact => true,
        else => false,
    };
}

fn invalidOutput(detail: []const u8) answer.Result {
    return .{ .failure = .{ .kind = .invalid_output, .detail = detail } };
}

fn exitFailure(code: u8, detail: []const u8) answer.Result {
    return .{ .failure = .{ .kind = .exit_code, .exit_code = code, .detail = detail } };
}

fn jsonResult(
    arena: std.mem.Allocator,
    name: event.EventName,
    updated_input_max_depth: usize,
    value: std.json.Value,
) std.mem.Allocator.Error!answer.Result {
    if (value != .object) return invalidOutput("stdout must be one JSON object");
    const object = value.object;
    var a = answer.Answer{};

    if (object.get("systemMessage")) |field| {
        if (field != .string) return invalidOutput("systemMessage must be a string");
        a.system_message = field.string;
    }

    if (object.get("continue")) |field| {
        if (field != .bool) return invalidOutput("continue must be a boolean");
        if (!field.bool and name != .stop and name != .subagent_stop) {
            if (object.get("stopReason")) |reason_field| {
                if (reason_field != .string) return invalidOutput("stopReason must be a string");
                a.stop_reason = reason_field.string;
            } else {
                a.stop_reason = "A hook stopped the turn.";
            }
        }
    }

    if (object.get("decision")) |field| {
        if (field != .string) return invalidOutput("decision must be a string");
        var reason: ?[]const u8 = null;
        if (object.get("reason")) |reason_field| {
            if (reason_field != .string) return invalidOutput("reason must be a string");
            reason = reason_field.string;
        }
        if (std.mem.eql(u8, field.string, "block")) {
            switch (name) {
                .user_prompt_submit, .instructions_loaded, .config_change, .pre_compact, .pre_model_switch, .pre_tool_use => {
                    a.decision = .deny;
                    a.reason = reason;
                },
                .post_tool_use, .post_tool_use_failure => {
                    if (reason) |text| a.additional_context = text;
                },
                .post_tool_batch => a.stop_reason = reason orelse "A hook stopped the turn.",
                .stop, .subagent_stop => a.continue_reason = reason orelse "A Stop hook asked fx to keep going.",
                .permission_request => {},
                else => {
                    a.decision = .deny;
                    a.reason = reason;
                },
            }
        } else if (std.mem.eql(u8, field.string, "approve")) {
            if (name != .permission_request) {
                a.decision = .allow;
                a.reason = reason;
            }
        }
    }

    if (object.get("hookSpecificOutput")) |specific| {
        if (specific != .object) return invalidOutput("hookSpecificOutput must be an object");
        const inner = specific.object;

        if (inner.get("hookEventName")) |event_field| {
            if (event_field != .string) return invalidOutput("hookEventName must be a string");
            if (!std.mem.eql(u8, event_field.string, name.fileName())) {
                const detail = try arena.print("hookEventName is \"{s}\", not \"{s}\"", .{
                    event_field.string,
                    name.fileName(),
                });
                return invalidOutput(detail);
            }
        }

        if (name == .pre_tool_use or name == .pre_model_switch) {
            if (inner.get("permissionDecision")) |field| {
                if (field != .string) return invalidOutput("permissionDecision must be a string");
                if (std.mem.eql(u8, field.string, "allow")) {
                    a.decision = .allow;
                } else if (std.mem.eql(u8, field.string, "deny")) {
                    a.decision = .deny;
                } else if (std.mem.eql(u8, field.string, "ask")) {
                    a.decision = .ask;
                } else if (std.mem.eql(u8, field.string, "defer")) {
                    a.decision = .proceed;
                } else {
                    return invalidOutput("permissionDecision must be allow, deny, ask, or defer");
                }
            }
            if (inner.get("permissionDecisionReason")) |field| {
                if (field != .string) return invalidOutput("permissionDecisionReason must be a string");
                a.reason = field.string;
            }
        }

        if (name == .pre_tool_use) {
            if (inner.get("updatedInput")) |field| {
                if (field != .object) return invalidOutput("updatedInput must be an object");
                if (nestsBeyond(field, @min(updated_input_max_depth, stringify_max_depth))) return invalidOutput("updatedInput nests too deeply");
                a.updated_input = try writeJson(arena, field);
            }
            if (inner.get("additionalContext")) |field| {
                if (field != .string) return invalidOutput("additionalContext must be a string");
                a.additional_context = field.string;
            }
        }

        if (name == .permission_request) {
            if (inner.get("decision")) |field| {
                if (field != .object) return invalidOutput("decision must be an object");
                const behavior = field.object.get("behavior") orelse
                    return invalidOutput("decision.behavior must be allow or deny");
                if (behavior != .string) return invalidOutput("decision.behavior must be allow or deny");
                if (std.mem.eql(u8, behavior.string, "allow")) {
                    a.decision = .allow;
                } else if (std.mem.eql(u8, behavior.string, "deny")) {
                    a.decision = .deny;
                } else {
                    return invalidOutput("decision.behavior must be allow or deny");
                }
                if (field.object.get("message")) |message| {
                    if (message != .string) return invalidOutput("decision.message must be a string");
                    a.reason = message.string;
                }
            }
        }

        if (name == .permission_denied) {
            if (inner.get("retry")) |field| {
                if (field != .bool) return invalidOutput("retry must be a boolean");
                a.retry = field.bool;
            }
        }

        if (name == .post_tool_use) {
            if (inner.get("additionalContext")) |field| {
                if (field != .string) return invalidOutput("additionalContext must be a string");
                a.additional_context = field.string;
            }
            if (inner.get("updatedToolOutput") orelse inner.get("updatedMCPToolOutput")) |output| {
                if (output == .string) {
                    a.updated_output = output.string;
                } else {
                    if (nestsBeyond(output, stringify_max_depth)) return invalidOutput("updatedToolOutput nests too deeply");
                    a.updated_output = try writeJson(arena, output);
                }
            }
        }

        if (name == .user_prompt_submit) {
            if (inner.get("additionalContext")) |field| {
                if (field != .string) return invalidOutput("additionalContext must be a string");
                a.additional_context = field.string;
            }
            if (inner.get("updatedPrompt")) |field| {
                if (field != .string) return invalidOutput("updatedPrompt must be a string");
                a.updated_input = field.string;
            }
        }

        if ((name == .stop or name == .subagent_stop) and a.continue_reason == null) {
            if (inner.get("additionalContext")) |field| {
                if (field != .string) return invalidOutput("additionalContext must be a string");
                a.continue_reason = field.string;
            }
        }

        switch (name) {
            .post_tool_use_failure, .post_tool_batch, .subagent_start, .post_model_switch, .session_start, .pre_compact => {
                if (inner.get("additionalContext")) |field| {
                    if (field != .string) return invalidOutput("additionalContext must be a string");
                    a.additional_context = field.string;
                }
            },
            else => {},
        }
    }

    return .{ .answer = a };
}

const stringify_max_depth: usize = 256;

fn nestsBeyond(value: std.json.Value, levels: usize) bool {
    switch (value) {
        .array => |array| {
            if (levels == 0) return true;
            for (array.items) |item| {
                if (nestsBeyond(item, levels - 1)) return true;
            }
            return false;
        },
        .object => |object| {
            if (levels == 0) return true;
            for (object.values()) |item| {
                if (nestsBeyond(item, levels - 1)) return true;
            }
            return false;
        },
        else => return false,
    }
}

fn writeJson(arena: std.mem.Allocator, value: std.json.Value) std.mem.Allocator.Error![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    defer out.deinit();
    var json: std.json.Stringify = .{ .writer = &out.writer, .options = .{} };
    json.write(value) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
    };
    return out.toOwnedSlice();
}
