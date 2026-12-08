const std = @import("std");
const event = @import("event.zig");
const answer = @import("answer.zig");
const limits = @import("limits.zig");

const notice_detail_chars: usize = 1_000;

const PendingNotice = struct { kind: answer.NoticeKind, hook_id: []const u8, text: []const u8 };

const Builder = struct {
    alloc: std.mem.Allocator,
    scratch: std.ArrayList([]u8) = .empty,
    pending: std.ArrayList(PendingNotice) = .empty,

    fn deinit(self: *Builder) void {
        for (self.scratch.items) |text| self.alloc.free(text);
        self.scratch.deinit(self.alloc);
        self.pending.deinit(self.alloc);
    }

    fn keep(self: *Builder, text: []u8) std.mem.Allocator.Error![]const u8 {
        self.scratch.append(self.alloc, text) catch |err| {
            self.alloc.free(text);
            return err;
        };
        return text;
    }

    fn addNotice(self: *Builder, kind: answer.NoticeKind, hook_id: []const u8, text: []const u8) std.mem.Allocator.Error!void {
        try self.pending.append(self.alloc, .{ .kind = kind, .hook_id = hook_id, .text = text });
    }

    noinline fn addOwned(self: *Builder, kind: answer.NoticeKind, hook_id: []const u8, text: []u8) std.mem.Allocator.Error!void {
        const kept = try self.keep(text);
        try self.addNotice(kind, hook_id, kept);
    }

    noinline fn addDropped(self: *Builder, hook_id: []const u8, what: []const u8, file_name: []const u8) std.mem.Allocator.Error!void {
        try self.addOwned(.dropped, hook_id, try self.alloc.print("{s} returned {s}, which {s} does not accept", .{ hook_id, what, file_name }));
    }

    noinline fn cutNotice(self: *Builder, hook_id: []const u8, what: []const u8) std.mem.Allocator.Error!void {
        try self.addOwned(.cut, hook_id, try self.alloc.print("{s}: the {s} was cut to {d} characters", .{ hook_id, what, limits.text_chars }));
    }

    noinline fn failureWhat(self: *Builder, failure: answer.Failure) std.mem.Allocator.Error![]const u8 {
        const detail = limits.cutChars(failure.detail, notice_detail_chars).text;
        return switch (failure.kind) {
            .spawn_failed => self.keep(try self.alloc.print("could not start: {s}", .{detail})),
            .timed_out => "timed out",
            .cancelled => "was cancelled",
            .exit_code => self.codeOrSignalWhat("exited with code", @intCast(failure.exit_code.?), detail),
            .signaled => self.codeOrSignalWhat("was stopped by signal", @intCast(failure.signal.?), detail),
            .invalid_output => self.keep(try self.alloc.print("returned output fx could not read: {s}", .{detail})),
            .output_too_large => "wrote more output than fx reads",
        };
    }

    noinline fn codeOrSignalWhat(self: *Builder, prefix: []const u8, num: i64, detail: []const u8) std.mem.Allocator.Error![]const u8 {
        if (detail.len > 0) return self.keep(try self.alloc.print("{s} {d}: {s}", .{ prefix, num, detail }));
        return self.keep(try self.alloc.print("{s} {d}", .{ prefix, num }));
    }
};

fn accepts(caps: event.Capabilities, decision: answer.Decision) bool {
    return switch (decision) {
        .proceed => true,
        .allow => caps.allow,
        .ask => caps.ask,
        .deny => caps.deny,
    };
}

fn decisionWord(decision: answer.Decision) []const u8 {
    return switch (decision) {
        .proceed => "proceed",
        .allow => "allow",
        .ask => "ask",
        .deny => "deny",
    };
}

fn buildNotices(alloc: std.mem.Allocator, pending: []const PendingNotice) std.mem.Allocator.Error![]answer.Notice {
    const notices = try alloc.alloc(answer.Notice, pending.len);
    var filled: usize = 0;
    errdefer {
        for (notices[0..filled]) |notice| {
            alloc.free(notice.hook_id);
            alloc.free(notice.text);
        }
        alloc.free(notices);
    }
    for (pending, 0..) |item, index| {
        const hook_id = try alloc.dupe(u8, item.hook_id);
        errdefer alloc.free(hook_id);
        notices[index] = .{
            .kind = item.kind,
            .hook_id = hook_id,
            .text = try alloc.dupe(u8, item.text),
        };
        filled += 1;
    }
    return notices;
}

pub fn merge(
    alloc: std.mem.Allocator,
    name: event.EventName,
    results: []const answer.HandlerResult,
) std.mem.Allocator.Error!answer.Outcome {
    const caps = name.capabilities();
    const file_name = name.fileName();

    var builder: Builder = .{ .alloc = alloc };
    defer builder.deinit();

    const effective = try alloc.alloc(answer.Answer, results.len);
    defer alloc.free(effective);

    for (results, 0..) |result, index| {
        effective[index] = .{};
        switch (result.result) {
            .failure => |failure| {
                const notes_failure = failure.kind != .cancelled;
                const blocks = result.on_failure == .block and caps.deny;
                if (!notes_failure and !blocks) continue;
                const what = try builder.failureWhat(failure);
                if (notes_failure) {
                    try builder.addOwned(.failure, result.hook_id, try alloc.print("{s} failed: {s}", .{ result.hook_id, what }));
                }
                if (blocks) {
                    const reason = try builder.keep(try alloc.print("{s} failed and is set to block on failure: {s}", .{ result.hook_id, what }));
                    effective[index] = .{ .decision = .deny, .reason = reason };
                }
            },
            .answer => |given| {
                var eff = given;
                if (given.decision != .proceed and !accepts(caps, given.decision)) {
                    try builder.addDropped(result.hook_id, decisionWord(given.decision), file_name);
                    eff.decision = .proceed;
                    eff.reason = null;
                }
                if (given.updated_input != null and !caps.rewrite) {
                    try builder.addDropped(result.hook_id, "updated input", file_name);
                    eff.updated_input = null;
                }
                if (given.additional_context != null and !caps.context) {
                    try builder.addDropped(result.hook_id, "added context", file_name);
                    eff.additional_context = null;
                }
                if (given.continue_reason != null and !caps.continue_turn) {
                    try builder.addDropped(result.hook_id, "a continue request", file_name);
                    eff.continue_reason = null;
                }
                if (given.stop_reason != null and !caps.stop_turn) {
                    try builder.addDropped(result.hook_id, "a stop request", file_name);
                    eff.stop_reason = null;
                }
                if (given.updated_output != null and !caps.replace_output) {
                    try builder.addDropped(result.hook_id, "replacement output", file_name);
                    eff.updated_output = null;
                }
                if (given.retry and !caps.retry) {
                    try builder.addDropped(result.hook_id, "a retry request", file_name);
                    eff.retry = false;
                }
                if (given.system_message) |message| {
                    const cut = limits.cutChars(message, limits.text_chars);
                    try builder.addNotice(.message, result.hook_id, cut.text);
                    if (cut.was_cut) try builder.cutNotice(result.hook_id, "message");
                }
                effective[index] = eff;
            },
            .changed => {
                try builder.addOwned(.changed, result.hook_id, try alloc.print("{s}: its hook file changed since you trusted this folder. Run /trust or fx hook trust to review it.", .{
                    result.hook_id,
                }));
                if (caps.deny) {
                    const reason = try builder.keep(try alloc.print("hook {s} changed since you trusted this folder. Run /trust or fx hook trust to review it.", .{
                        result.hook_id,
                    }));
                    effective[index] = .{ .decision = .deny, .reason = reason };
                }
            },
        }
    }

    var outcome = answer.Outcome{};
    errdefer outcome.deinit(alloc);

    var strongest: answer.Decision = .proceed;
    for (effective) |eff| {
        if (eff.decision.strictness() > strongest.strictness()) strongest = eff.decision;
    }
    if (strongest != .proceed) {
        var winner: usize = 0;
        while (effective[winner].decision != strongest) winner += 1;
        outcome.decision = strongest;
        outcome.decided_by = try alloc.dupe(u8, results[winner].hook_id);
        if (effective[winner].reason) |reason| {
            const cut = limits.cutChars(reason, limits.text_chars);
            outcome.reason = try alloc.dupe(u8, cut.text);
            if (cut.was_cut) try builder.cutNotice(results[winner].hook_id, "reason");
        }
    }

    if (outcome.decision != .deny) {
        for (effective) |eff| {
            if (eff.updated_input) |text| {
                outcome.updated_input = try alloc.dupe(u8, text);
                break;
            }
        }
    }

    var context: std.ArrayList(u8) = .empty;
    defer context.deinit(alloc);
    var has_context = false;
    for (effective, 0..) |eff, index| {
        if (eff.additional_context) |text| {
            const cut = limits.cutChars(text, limits.text_chars);
            if (cut.was_cut) try builder.cutNotice(results[index].hook_id, "added context");
            if (has_context) try context.appendSlice(alloc, "\n\n");
            try context.appendSlice(alloc, cut.text);
            has_context = true;
        }
    }
    if (has_context) outcome.additional_context = try alloc.dupe(u8, context.items);

    for (effective, 0..) |eff, index| {
        if (eff.continue_reason) |text| {
            const cut = limits.cutChars(text, limits.text_chars);
            outcome.continue_reason = try alloc.dupe(u8, cut.text);
            if (cut.was_cut) try builder.cutNotice(results[index].hook_id, "continue text");
            break;
        }
    }

    for (effective, 0..) |eff, index| {
        if (eff.stop_reason) |text| {
            const cut = limits.cutChars(text, limits.text_chars);
            outcome.stop_reason = try alloc.dupe(u8, cut.text);
            if (cut.was_cut) try builder.cutNotice(results[index].hook_id, "stop reason");
            break;
        }
    }

    for (effective) |eff| {
        if (eff.updated_output) |text| {
            outcome.updated_output = try alloc.dupe(u8, text);
            break;
        }
    }

    for (effective) |eff| {
        if (eff.retry) {
            outcome.retry = true;
            break;
        }
    }

    var ran: usize = 0;
    var changed: usize = 0;
    for (results) |result| {
        switch (result.result) {
            .changed => changed += 1,
            .answer => ran += 1,
            .failure => |failure| {
                ran += 1;
                if (failure.kind == .cancelled) outcome.cancelled = true;
            },
        }
    }
    outcome.ran = ran;
    outcome.changed = changed;
    if (builder.pending.items.len > 0) outcome.notices = try buildNotices(alloc, builder.pending.items);

    return outcome;
}

const CountingAllocator = struct {
    backing: std.mem.Allocator,
    allocations: usize = 0,

    fn allocator(self: *CountingAllocator) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = countAlloc, .resize = std.mem.Allocator.noResize, .remap = std.mem.Allocator.noRemap, .free = countFree } };
    }

    fn countAlloc(ptr: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ptr));
        self.allocations += 1;
        return self.backing.rawAlloc(len, alignment, ret_addr);
    }

    fn countFree(ptr: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *CountingAllocator = @ptrCast(@alignCast(ptr));
        self.backing.rawFree(memory, alignment, ret_addr);
    }
};
