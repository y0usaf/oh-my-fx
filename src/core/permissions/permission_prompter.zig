const std = @import("std");
const observation = @import("../agent/runtime/observation.zig");
const diff_mod = @import("../output/diff.zig");
const permission_request = @import("permission_request.zig");
const types = @import("../shared/types.zig");

const Allocator = std.mem.Allocator;

pub const Prompter = struct {
    observer: ?*observation.Observer = null,
    cancel_flag: ?*const std.atomic.Value(bool) = null,
    person_answers: bool = false,
    parent_checks: bool = false,
    context: *anyopaque,
    request_fn: *const fn (
        *anyopaque,
        Allocator,
        permission_request.PermissionRequest,
        types.ToolCall,
        ?*const diff_mod.FileReview,
        ?[]const types.PermissionGrant,
    ) anyerror!permission_request.OwnedPermissionResponse,
    retain_grant_fn: ?*const fn (*anyopaque, []const u8, []const u8, u64) anyerror!void = null,

    pub fn request(
        self: Prompter,
        alloc: Allocator,
        request_value: permission_request.PermissionRequest,
        call: types.ToolCall,
        review: ?*const diff_mod.FileReview,
        grant_offer: ?[]const types.PermissionGrant,
    ) anyerror!permission_request.OwnedPermissionResponse {
        const wait = if (self.observer) |observer| observer.beginWait(.{ .kind = .approval, .call_id = call.id, .external_id = if (request_value.id == 0) null else request_value.id, .prompt = request_value.label }) else null;
        const response = self.request_fn(
            self.context,
            alloc,
            request_value,
            call,
            review,
            grant_offer,
        ) catch |err| {
            if (wait) |value| value.end(if (err == error.Cancelled) .cancelled else .failed, &.{}, @errorName(err));
            return err;
        };
        if (wait) |value| value.end(if (self.cancel_flag != null and self.cancel_flag.?.load(.seq_cst)) .cancelled else if (response.decision.isDenied()) .denied else .accepted, if (response.feedback) |feedback| &.{feedback} else &.{}, null);
        return response;
    }

    pub fn retainGrant(self: Prompter, tool_name: []const u8, target_path: []const u8, shell_epoch: u64) anyerror!bool {
        const retain = self.retain_grant_fn orelse return false;
        try retain(self.context, tool_name, target_path, shell_epoch);
        return true;
    }
};
