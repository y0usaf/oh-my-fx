const std = @import("std");

pub const Decision = enum {
    proceed,
    allow,
    ask,
    deny,

    pub fn strictness(self: Decision) u8 {
        return switch (self) {
            .proceed => 0,
            .allow => 1,
            .ask => 2,
            .deny => 3,
        };
    }
};

pub const Answer = struct {
    decision: Decision = .proceed,
    reason: ?[]const u8 = null,
    updated_input: ?[]const u8 = null,
    additional_context: ?[]const u8 = null,
    continue_reason: ?[]const u8 = null,
    stop_reason: ?[]const u8 = null,
    system_message: ?[]const u8 = null,
    updated_output: ?[]const u8 = null,
    retry: bool = false,
};

pub const OnFailure = enum { proceed, block };

pub const FailureKind = enum { spawn_failed, timed_out, cancelled, exit_code, signaled, invalid_output, output_too_large };

pub const Failure = struct { kind: FailureKind, exit_code: ?u8 = null, signal: ?u32 = null, detail: []const u8 = "" };

pub const Result = union(enum) { answer: Answer, failure: Failure, changed };

pub const HandlerResult = struct {
    hook_id: []const u8,
    on_failure: OnFailure = .proceed,
    result: Result,
    duration_ms: u64 = 0,
};

pub const NoticeKind = enum { message, failure, cut, dropped, changed };

pub const Notice = struct { kind: NoticeKind, hook_id: []u8, text: []u8 };

pub const Outcome = struct {
    decision: Decision = .proceed,
    reason: ?[]u8 = null,
    decided_by: ?[]u8 = null,
    updated_input: ?[]u8 = null,
    additional_context: ?[]u8 = null,
    continue_reason: ?[]u8 = null,
    stop_reason: ?[]u8 = null,
    updated_output: ?[]u8 = null,
    retry: bool = false,
    notices: []Notice = &.{},
    ran: usize = 0,
    changed: usize = 0,
    cancelled: bool = false,

    pub fn deinit(self: *Outcome, alloc: std.mem.Allocator) void {
        if (self.reason) |text| alloc.free(text);
        if (self.decided_by) |text| alloc.free(text);
        if (self.updated_input) |text| alloc.free(text);
        if (self.additional_context) |text| alloc.free(text);
        if (self.continue_reason) |text| alloc.free(text);
        if (self.stop_reason) |text| alloc.free(text);
        if (self.updated_output) |text| alloc.free(text);
        for (self.notices) |notice| {
            alloc.free(notice.hook_id);
            alloc.free(notice.text);
        }
        if (self.notices.len > 0) alloc.free(self.notices);
        self.* = undefined;
    }

    pub fn decisionName(self: *const Outcome) []const u8 {
        if (self.decision == .proceed and self.continue_reason != null) return "continue";
        return @tagName(self.decision);
    }
};
