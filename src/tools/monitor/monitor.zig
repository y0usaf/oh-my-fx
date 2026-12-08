const std = @import("std");
const fmt_rt = @import("../../core/shared/fmt_rt.zig");
const monitor = @import("../../core/monitor/monitor.zig");
const debug_trace = @import("../../core/shared/debug_trace.zig");
const text_utils = @import("../../core/shared/text_utils.zig");
const tool_args = @import("../../core/tooling/tool_args.zig");
const tool_dispatch = @import("../../core/tooling/tool_dispatch.zig");
const result_commit = @import("../../core/tooling/result_commit.zig");
const shell_impl = @import("../shell/shell.zig");

const Allocator = std.mem.Allocator;

pub const Action = enum { start, list, stop };

const max_label_bytes: usize = 48;

const first_look_ms: u32 = 2000;

pub const Input = struct {
    action: Action,
    command: []u8 = &.{},
    label: []u8 = &.{},
    id: []u8 = &.{},

    fn deinit(self: *Input, alloc: Allocator) void {
        alloc.free(self.command);
        alloc.free(self.label);
        alloc.free(self.id);
        self.* = undefined;
    }
};

pub fn decode(ctx: tool_dispatch.DispatchContext, args_json: []const u8) tool_dispatch.DispatchError!tool_dispatch.DecodeResult {
    var decoder: tool_args.ArgsDecoder = .{ .alloc = ctx.allocator, .scratch = ctx.scratch_allocator, .tool = "monitor" };
    var parsed = decoder.parse(args_json) catch |err| return .{ .failure = try decoder.takeFailure(err) };
    defer parsed.deinit();
    const args = parsed.value.object;
    const action_text = decoder.requiredString(args, "action") catch |err| return .{ .failure = try decoder.takeFailure(err) };
    const action = std.meta.stringToEnum(Action, action_text) orelse
        return .{ .failure = try ctx.allocator.dupe(u8, "monitor field \"action\" must be start, list, or stop") };
    const command = (decoder.optionalString(args, "command") catch |err| return .{ .failure = try decoder.takeFailure(err) }) orelse "";
    const label = (decoder.optionalString(args, "label") catch |err| return .{ .failure = try decoder.takeFailure(err) }) orelse "";
    const id = (decoder.optionalString(args, "id") catch |err| return .{ .failure = try decoder.takeFailure(err) }) orelse "";
    switch (action) {
        .start => if (std.mem.trim(u8, command, " \t\r\n").len == 0)
            return .{ .failure = try ctx.allocator.dupe(u8, "monitor start requires a command") }
        else if (command.len > monitor.saved.max_command_bytes)
            return .{ .failure = try fmt_rt.allocPrint(ctx.allocator, "monitor command is longer than {d} bytes: put it in a script and run that", .{monitor.saved.max_command_bytes}) },
        .stop => if (id.len == 0)
            return .{ .failure = try ctx.allocator.dupe(u8, "monitor stop requires the id that start returned") },
        .list => {},
    }
    const input = try ctx.allocator.create(Input);
    errdefer ctx.allocator.destroy(input);
    input.* = .{ .action = action };
    errdefer input.deinit(ctx.allocator);
    input.command = try ctx.allocator.dupe(u8, command);
    input.label = try cleanLabel(ctx.allocator, ctx.scratch_allocator, if (label.len > 0) label else command);
    input.id = try ctx.allocator.dupe(u8, id);
    return .{ .input = .{ .ptr = input, .deinit_fn = inputDeinit } };
}

fn inputDeinit(ptr: *anyopaque, alloc: Allocator) void {
    const input: *Input = @ptrCast(@alignCast(ptr));
    input.deinit(alloc);
    alloc.destroy(input);
}

fn cleanLabel(alloc: Allocator, scratch: Allocator, raw: []const u8) Allocator.Error![]u8 {
    var encoded = try text_utils.encodeTerminalSafeInline(scratch, raw, max_label_bytes);
    defer encoded.deinit(scratch);
    return alloc.dupe(u8, encoded.bytes);
}

pub fn call(ctx: tool_dispatch.DispatchContext, erased: tool_dispatch.ToolInput) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    const input = erased.as(Input);
    const registry = ctx.monitors orelse return .{
        .failure = try ctx.allocator.dupe(u8, "monitor is not available here: only the terminal UI's main agent runs monitors."),
    };
    return switch (input.action) {
        .start => callStart(ctx, registry, input),
        .list => .{ .success = try registry.listText(ctx.allocator) },
        .stop => callStop(ctx, registry, input),
    };
}

fn callStart(ctx: tool_dispatch.DispatchContext, registry: *monitor.Registry, input: *const Input) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    if (registry.count() >= monitor.max_monitors) return .{
        .failure = try fmt_rt.allocPrint(ctx.allocator, "monitor limit reached: {d} monitors run. Stop one first.", .{monitor.max_monitors}),
    };
    const shell_args = try shellArguments(ctx.allocator, .{ .action = "run", .command = input.command, .yield_time_ms = 0 });
    defer ctx.allocator.free(shell_args);
    var start_ctx = ctx;
    start_ctx.max_command_output_bytes = monitor.max_unread_output_bytes;
    var shell_commit: ?result_commit.Token = null;
    start_ctx.result_commit_sink = &shell_commit;
    const started = runShell(start_ctx, shell_args) catch |err| {
        if (shell_commit) |token| token.cancel();
        return err;
    };
    switch (started) {
        .failure, .rich => {
            if (shell_commit) |token| tool_dispatch.reportResultCommit(ctx, token);
            return started;
        },
        .success => |body| {
            defer ctx.allocator.free(body);
            const id = sessionId(ctx.allocator, ctx.scratch_allocator, body) catch |err| {
                if (shell_commit) |token| tool_dispatch.reportResultCommit(ctx, token);
                return switch (err) {
                    error.OutOfMemory => error.OutOfMemory,
                    error.NoSessionId => .{ .failure = try endedAtOnce(ctx.allocator, ctx.scratch_allocator, body) },
                };
            };
            defer ctx.allocator.free(id);
            if (shell_commit) |token| token.cancel();
            if (try firstLook(ctx, id)) |ended| return .{ .failure = ended };
            registry.add(id, input.label, input.command) catch |err| {
                stopQuietly(ctx, id);
                return switch (err) {
                    error.OutOfMemory => error.OutOfMemory,
                    error.TooManyMonitors => .{ .failure = try fmt_rt.allocPrint(ctx.allocator, "monitor limit reached: {d} monitors run.", .{monitor.max_monitors}) },
                };
            };
            debug_trace.logf("monitor", "event=start id={s} command_bytes={d}", .{ id, input.command.len });
            return .{ .success = try fmt_rt.allocPrint(
                ctx.allocator,
                "Monitor {s} ({s}) started. Its output arrives as messages from it, at most one every {d} seconds. While you are busy or blocked on a prompt, the newest {d} wait and older ones are dropped, so read the file each message names with read_file for everything it printed: the newest 4 to 8 MiB. Stop it with action=stop and id={s}.",
                .{ id, input.label, @divTrunc(monitor.event.min_gap_ms, 1000), monitor.event.max_held, id },
            ) };
        },
    }
}

fn firstLook(ctx: tool_dispatch.DispatchContext, id: []const u8) tool_dispatch.DispatchError!?[]u8 {
    const runtime = ctx.managed_executions orelse return null;
    var prepared = runtime.wait(ctx.allocator, id, first_look_ms, ctx.cancel_flag) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Cancelled => {
            stopQuietly(ctx, id);
            return try ctx.allocator.dupe(u8, "monitor not started: the turn was cancelled while it started, so its command was stopped.");
        },
        else => {
            debug_trace.logf("monitor", "event=first_look_skipped id={s} reason={s}", .{ id, @errorName(err) });
            return null;
        },
    };
    defer prepared.deinit(ctx.allocator);
    const snapshot = prepared.snapshot;
    if (snapshot.state == .running) {
        runtime.cancelDelivery(id, prepared.reservation_id) catch |err|
            debug_trace.logf("monitor", "event=first_look_cancel_failed id={s} err={s}", .{ id, @errorName(err) });
        return null;
    }
    runtime.commitDelivery(id, prepared.reservation_id) catch |err|
        debug_trace.logf("monitor", "event=first_look_commit_failed id={s} err={s}", .{ id, @errorName(err) });
    debug_trace.logf("monitor", "event=not_started id={s} reason=ended_at_once output_bytes={d}", .{ id, snapshot.output_delta.len });
    return try endedText(ctx.allocator, snapshot.output_delta, monitor.endedOf(snapshot.state));
}

fn endedAtOnce(alloc: Allocator, scratch: Allocator, body: []const u8) Allocator.Error![]u8 {
    var parsed = std.json.parseFromSlice(std.json.Value, scratch, body, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return endedText(alloc, "", .unknown),
    };
    defer parsed.deinit();
    if (parsed.value != .object) return endedText(alloc, "", .unknown);
    const object = parsed.value.object;
    const output = if (object.get("output_delta")) |value| (if (value == .string) value.string else "") else "";
    const ended: monitor.event.Ended = if (object.get("exit_code")) |value|
        (if (value == .integer) .{ .exit_code = value.integer } else .unknown)
    else
        .unknown;
    return endedText(alloc, output, ended);
}

fn endedText(alloc: Allocator, output: []const u8, ended: monitor.event.Ended) Allocator.Error![]u8 {
    const how = switch (ended) {
        .exit_code => |code| try fmt_rt.allocPrint(alloc, "it exited with code {d}", .{code}),
        .signal => |number| try fmt_rt.allocPrint(alloc, "it was killed by signal {d}", .{number}),
        .unknown => try alloc.dupe(u8, "it is no longer running"),
    };
    defer alloc.free(how);
    const composed = try monitor.event.compose(alloc, output);
    defer composed.deinit(alloc);
    if (composed.text.len == 0) return fmt_rt.allocPrint(
        alloc,
        "monitor not started: the command ended within {d} seconds and printed nothing; {s}. Fix the command, or run it with the shell tool to see why.",
        .{ @divTrunc(first_look_ms, 1000), how },
    );
    return fmt_rt.allocPrint(
        alloc,
        "monitor not started: the command ended within {d} seconds; {s}. Its output:\n{s}",
        .{ @divTrunc(first_look_ms, 1000), how, composed.text },
    );
}

fn callStop(ctx: tool_dispatch.DispatchContext, registry: *monitor.Registry, input: *const Input) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    const shell_args = try shellArguments(ctx.allocator, .{ .action = "stop", .session_id = input.id });
    defer ctx.allocator.free(shell_args);
    const kept = registry.removeKeeping(input.id) orelse return .{
        .failure = try fmt_rt.allocPrint(ctx.allocator, "No monitor has id {s}. Use action=list to see them.", .{input.id}),
    };
    const stopped = runShell(ctx, shell_args) catch |err| {
        registry.restore(input.id, kept);
        return err;
    };
    switch (stopped) {
        .success => |body| {
            ctx.allocator.free(body);
            registry.freeCopy(kept);
            debug_trace.logf("monitor", "event=stop id={s} reason=agent_stop", .{input.id});
            return .{ .success = try fmt_rt.allocPrint(ctx.allocator, "Monitor {s} stopped.", .{input.id}) };
        },
        .failure, .rich => {
            if (stillRunning(ctx, input.id)) {
                registry.restore(input.id, kept);
                return stopped;
            }
            stopped.deinit(ctx.allocator);
            registry.freeCopy(kept);
            debug_trace.logf("monitor", "event=stop id={s} reason=agent_stop", .{input.id});
            return .{ .success = try fmt_rt.allocPrint(ctx.allocator, "Monitor {s} stopped.", .{input.id}) };
        },
    }
}

fn stillRunning(ctx: tool_dispatch.DispatchContext, id: []const u8) bool {
    const runtime = ctx.managed_executions orelse return true;
    const state = runtime.stateFor(id) orelse return false;
    return state == .running;
}

fn stopQuietly(ctx: tool_dispatch.DispatchContext, id: []const u8) void {
    const shell_args = shellArguments(ctx.allocator, .{ .action = "stop", .session_id = id, .force = true }) catch return;
    defer ctx.allocator.free(shell_args);
    var stop_ctx = ctx;
    var stop_commit: ?result_commit.Token = null;
    stop_ctx.result_commit_sink = &stop_commit;
    defer if (stop_commit) |token| token.commit() catch |err|
        debug_trace.logf("monitor", "event=stop_commit_failed id={s} err={s}", .{ id, @errorName(err) });
    const result = runShell(stop_ctx, shell_args) catch return;
    result.deinit(ctx.allocator);
}

fn runShell(ctx: tool_dispatch.DispatchContext, shell_args: []const u8) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    switch (try shell_impl.decode(ctx, shell_args)) {
        .failure => |text| return .{ .failure = text },
        .input => |shell_input| {
            defer shell_input.deinit(ctx.allocator);
            return shell_impl.call(ctx, shell_input);
        },
    }
}

fn shellArguments(alloc: Allocator, value: anytype) Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    std.json.Stringify.value(value, .{ .emit_null_optional_fields = false }, &out.writer) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

fn sessionId(alloc: Allocator, scratch: Allocator, body: []const u8) error{ OutOfMemory, NoSessionId }![]u8 {
    var parsed = std.json.parseFromSlice(std.json.Value, scratch, body, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.NoSessionId,
    };
    defer parsed.deinit();
    if (parsed.value != .object) return error.NoSessionId;
    const id = parsed.value.object.get("session_id") orelse return error.NoSessionId;
    if (id != .string or id.string.len == 0) return error.NoSessionId;
    return alloc.dupe(u8, id.string);
}

pub fn validate(_: tool_dispatch.DispatchContext, _: tool_dispatch.ToolInput) tool_dispatch.DispatchError!?[]u8 {
    return null;
}

pub fn isCapturedCommand(erased: tool_dispatch.ToolInput) bool {
    return erased.as(Input).action == .start;
}

pub fn isProcessLocal(_: tool_dispatch.ToolInput) bool {
    return true;
}

pub fn readsOnly(erased: tool_dispatch.ToolInput) bool {
    return erased.as(Input).action == .list;
}

pub fn isIrreversible(_: tool_dispatch.ToolInput) bool {
    return false;
}

pub fn presentation(args: std.json.ObjectMap) ?tool_dispatch.CallPresentation {
    const action = std.meta.stringToEnum(Action, tool_args.optionalStringArg(args, "action") orelse return null) orelse return null;
    return switch (action) {
        .start => .{
            .activity_kind = .command,
            .action_label = "Starting monitor",
            .completed_action_label = "Started monitor",
            .label_arg_kind = .command,
            .label_arg_default = "command",
        },
        .list => .{
            .activity_kind = .command,
            .action_label = "Listing",
            .completed_action_label = "Listed",
            .label_arg_kind = .action,
            .label_arg_default = "monitors",
        },
        .stop => .{
            .activity_kind = .command,
            .action_label = "Stopping monitor",
            .completed_action_label = "Stopped monitor",
            .label_arg_kind = .session_id,
            .label_arg_default = "monitor",
        },
    };
}
