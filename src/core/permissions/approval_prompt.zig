const std = @import("std");
const diff_mod = @import("../output/diff.zig");
const approval_decision = @import("approval_decision.zig");
const permission_request = @import("permission_request.zig");
const session_permission_state = @import("session_permission_state.zig");

const Allocator = std.mem.Allocator;

pub const Projection = struct {
    request: permission_request.PermissionRequest,
    choice_index: u8,
    amendment_choice: ?u8,
    allow_draft: []const u8,
    allow_draft_cursor: usize,
    deny_draft: []const u8,
    deny_draft_cursor: usize,
    review: ?*const diff_mod.FileReview,

    pub fn can_amend_selected_choice(self: Projection) bool {
        return self.request.amendment_allowed and
            (self.choice_index == 0 or self.choice_index == 2);
    }

    pub fn amendmentChoice(self: Projection) ?u8 {
        return self.amendment_choice;
    }

    pub fn draftForChoice(self: Projection, choice: u8) []const u8 {
        return switch (choice) {
            0 => self.allow_draft,
            2 => self.deny_draft,
            else => "",
        };
    }

    pub fn draftCursorForChoice(self: Projection, choice: u8) usize {
        return switch (choice) {
            0 => self.allow_draft_cursor,
            2 => self.deny_draft_cursor,
            else => 0,
        };
    }

    pub fn currentReview(self: Projection) ?*const diff_mod.FileReview {
        return self.review;
    }
};

pub const ApprovalPrompt = struct {
    request: ?permission_request.OwnedPermissionRequest = null,
    decision: approval_decision.State = .{},
    review: ?diff_mod.OwnedReview = null,
    review_source: ?*const diff_mod.FileReview = null,
    review_request_id: u64 = 0,
    rule_management: ?session_permission_state.OwnedConfirmedRuleEvent = null,
    any_time: bool = false,

    pub fn deinit(self: *ApprovalPrompt, alloc: Allocator) void {
        self.clearWithReason(alloc, "deinit");
    }

    pub fn isActive(self: ApprovalPrompt) bool {
        return self.request != null;
    }

    pub fn projection(self: *const ApprovalPrompt) ?Projection {
        const request = self.request orelse return null;
        return .{
            .request = request.view(),
            .choice_index = self.decision.choice_index,
            .amendment_choice = self.decision.amendmentChoice(),
            .allow_draft = self.decision.draftForChoice(0),
            .allow_draft_cursor = self.decision.draftCursorForChoice(0),
            .deny_draft = self.decision.draftForChoice(2),
            .deny_draft_cursor = self.decision.draftCursorForChoice(2),
            .review = self.currentReview(),
        };
    }

    pub fn clear(self: *ApprovalPrompt, alloc: Allocator) void {
        self.clearWithReason(alloc, "cleared");
    }

    pub fn clearWithReason(self: *ApprovalPrompt, alloc: Allocator, reason: []const u8) void {
        if (self.request) |*request| request.deinit(alloc);
        if (self.rule_management) |*event| event.deinit(alloc);
        self.rule_management = null;
        self.request = null;
        self.any_time = false;
        self.decision.reset(alloc, reason);
        self.clearReview(alloc);
    }

    pub fn syncRequest(
        self: *ApprovalPrompt,
        alloc: Allocator,
        request: ?permission_request.PermissionRequest,
    ) permission_request.RequestCloneError!bool {
        if (request) |value| {
            if (self.request) |*current| {
                if (permission_request.PermissionRequest.eql(current.view(), value)) return false;
            }

            const owned = try permission_request.OwnedPermissionRequest.dupe(alloc, value);
            self.clearWithReason(
                alloc,
                if (self.request != null) "request_replaced" else "request_started",
            );
            self.request = owned;
            self.decision.setConfirmationOnly(value.confirmation_only);
            return true;
        }

        if (self.request == null) return false;
        self.clearWithReason(alloc, "request_cleared");
        return true;
    }

    pub fn syncRuleManagement(
        self: *ApprovalPrompt,
        alloc: Allocator,
        request: permission_request.PermissionRequest,
        event: session_permission_state.ConfirmedRuleEvent,
    ) !void {
        if (!request.confirmation_only or request.file != null) {
            return error.InvalidRuleManagementRequest;
        }
        const owned_request = try permission_request.OwnedPermissionRequest.dupe(
            alloc,
            request,
        );
        var request_owned = true;
        errdefer if (request_owned) {
            var value = owned_request;
            value.deinit(alloc);
        };
        const owned_event = try session_permission_state.OwnedConfirmedRuleEvent.dupe(
            alloc,
            event,
        );
        self.clearWithReason(alloc, "rule_management_started");
        self.request = owned_request;
        request_owned = false;
        self.rule_management = owned_event;
        self.decision.setConfirmationOnly(true);
    }

    pub fn reviewCopyMatches(
        self: *const ApprovalPrompt,
        request_id: u64,
        source: ?*const diff_mod.FileReview,
    ) bool {
        return self.review_request_id == request_id and self.review_source == source;
    }

    pub fn adoptReview(
        self: *ApprovalPrompt,
        alloc: Allocator,
        request_id: ?u64,
        source: ?*const diff_mod.FileReview,
        review: ?diff_mod.OwnedReview,
    ) bool {
        var incoming = review;
        const keeps = if (request_id) |id|
            if (self.request) |request| request.file != null and request.id == id else false
        else
            false;
        if (!keeps) {
            if (incoming) |*owned| owned.deinit(alloc);
            const changed = self.review != null or self.review_request_id != 0;
            self.clearReview(alloc);
            return changed;
        }
        self.clearReview(alloc);
        self.review = incoming;
        self.review_source = source;
        self.review_request_id = if (incoming == null) 0 else request_id.?;
        return true;
    }

    pub fn currentReview(self: *const ApprovalPrompt) ?*const diff_mod.FileReview {
        const request = self.request orelse return null;
        if (request.file == null or self.review_request_id != request.id) return null;
        if (self.review) |*owned| return owned.view();
        return null;
    }

    pub fn isAmending(self: ApprovalPrompt) bool {
        return self.decision.isAmending();
    }

    pub fn can_amend_selected_choice(self: ApprovalPrompt) bool {
        const request = self.request orelse return false;
        return self.decision.canAmend(request.amendment_allowed);
    }

    pub fn amendmentChoice(self: ApprovalPrompt) ?u8 {
        return self.decision.amendmentChoice();
    }

    pub fn draftForChoice(self: ApprovalPrompt, choice: u8) []const u8 {
        return self.decision.draftForChoice(choice);
    }

    pub fn draftCursorForChoice(self: ApprovalPrompt, choice: u8) usize {
        return self.decision.draftCursorForChoice(choice);
    }

    pub fn clearAfterAcceptedSubmission(self: *ApprovalPrompt, alloc: Allocator) void {
        if (self.request) |*request| request.deinit(alloc);
        if (self.rule_management) |*event| event.deinit(alloc);
        self.rule_management = null;
        self.request = null;
        self.decision.resetAfterSubmission(alloc);
        self.clearReview(alloc);
    }

    fn clearReview(self: *ApprovalPrompt, alloc: Allocator) void {
        if (self.review) |*owned| owned.deinit(alloc);
        self.review = null;
        self.review_source = null;
        self.review_request_id = 0;
    }
};
