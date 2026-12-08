const std = @import("std");
const io_mod = @import("../core/shared/io.zig");
const debug_trace = @import("../core/shared/debug_trace.zig");
const types = @import("../core/shared/types.zig");
const diff_mod = @import("../core/output/diff.zig");
const permission_prompter = @import("../core/permissions/permission_prompter.zig");
const permission_request = @import("../core/permissions/permission_request.zig");
const capability_mod = @import("../core/tooling/mcp_call_capability.zig");

const Allocator = std.mem.Allocator;

pub const TurnLease = struct {
    mutex: std.Io.Mutex = .init,
    changed: std.Io.Condition = .init,
    id: u32 = 0,
    lent: ?permission_prompter.Prompter = null,
    turn: u64 = 0,
    users: u32 = 0,
    starting: std.Io.Mutex = .init,

    pub fn agentId(self: *TurnLease) u32 {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.id == 0) self.id = capability_mod.nextAgentId();
        return self.id;
    }

    pub fn isAgent(self: *TurnLease, id: u32) bool {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return id != 0 and self.id == id;
    }

    pub fn endAgent(self: *TurnLease) u32 {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const ended = self.id;
        self.id = 0;
        return ended;
    }

    pub fn lend(self: *TurnLease, turn_prompter: permission_prompter.Prompter, turn: u64) void {
        std.debug.assert(turn != 0);
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.lent = turn_prompter;
        self.turn = turn;
    }

    pub fn revoke(self: *TurnLease, withdraw: *const fn (context: *anyopaque) void, withdraw_context: *anyopaque) void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        self.lent = null;
        self.turn = 0;
        const asking = self.users;
        self.mutex.unlock(io);
        self.starting.lockUncancelable(io);
        if (asking > 0) debug_trace.logf("mcp-call", "acp turn ended with {d} fx mcp call request(s) asking; their questions are taken back for the next turn", .{asking});
        withdraw(withdraw_context);
        self.starting.unlock(io);
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        while (self.users > 0) self.changed.waitUncancelable(io, &self.mutex);
    }

    pub fn startQuestion(self: *TurnLease, turn: u64) bool {
        const io = io_mod.getIo();
        self.starting.lockUncancelable(io);
        self.mutex.lockUncancelable(io);
        const runs = self.turn == turn;
        self.mutex.unlock(io);
        if (!runs) self.starting.unlock(io);
        return runs;
    }

    pub fn questionShown(self: *TurnLease) void {
        self.starting.unlock(io_mod.getIo());
    }

    pub fn turnRuns(self: *TurnLease, turn: u64) bool {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return turn != 0 and self.turn == turn;
    }

    pub fn prompter(self: *TurnLease, arena: Allocator) Allocator.Error!permission_prompter.Prompter {
        const slot = try arena.create(Slot);
        slot.* = .{ .lease = self };
        return .{
            .context = @ptrCast(slot),
            .request_fn = requestLeased,
            .retain_grant_fn = retainLeased,
            .person_answers = true,
        };
    }

    fn enter(self: *TurnLease) ?Use {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const lent = self.lent orelse return null;
        self.users += 1;
        return .{ .prompter = lent, .turn = self.turn };
    }

    fn leave(self: *TurnLease, use: Use) bool {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.users -= 1;
        self.changed.broadcast(io);
        return self.turn == use.turn;
    }
};

const Use = struct { prompter: permission_prompter.Prompter, turn: u64 };

const Slot = struct { lease: *TurnLease };

fn requestLeased(
    raw: *anyopaque,
    alloc: Allocator,
    request: permission_request.PermissionRequest,
    call: types.ToolCall,
    review: ?*const diff_mod.FileReview,
    grants: ?[]const types.PermissionGrant,
) anyerror!permission_request.OwnedPermissionResponse {
    const slot: *Slot = @ptrCast(@alignCast(raw));
    const use = slot.lease.enter() orelse return error.PermissionPromptUnavailable;
    var response = use.prompter.request(alloc, request, call, review, grants) catch |err| {
        _ = slot.lease.leave(use);
        return err;
    };
    if (slot.lease.leave(use)) return response;
    if (response.decision.isDenied()) {
        response.deinit();
        return error.PermissionPromptUnavailable;
    }
    return response;
}

fn retainLeased(raw: *anyopaque, tool_name: []const u8, target_path: []const u8, shell_epoch: u64) anyerror!void {
    const slot: *Slot = @ptrCast(@alignCast(raw));
    const use = slot.lease.enter() orelse {
        debug_trace.logf("mcp-call", "fx mcp call approval for the session not kept: its turn ended dropped=session_grant", .{});
        return;
    };
    defer _ = slot.lease.leave(use);
    _ = try use.prompter.retainGrant(tool_name, target_path, shell_epoch);
}

const FakeTurn = struct {
    lease: *TurnLease,
    turn: u64,
    shown: std.atomic.Value(u32) = .init(0),
    showed: std.Io.Event = .unset,
    taken_back: std.Io.Event = .unset,

    fn prompter(self: *FakeTurn) permission_prompter.Prompter {
        return .{ .context = @ptrCast(self), .request_fn = request, .person_answers = true };
    }

    fn request(ctx: *anyopaque, alloc: Allocator, _: permission_request.PermissionRequest, _: types.ToolCall, _: ?*const diff_mod.FileReview, _: ?[]const types.PermissionGrant) anyerror!permission_request.OwnedPermissionResponse {
        const self: *FakeTurn = @ptrCast(@alignCast(ctx));
        if (!self.lease.startQuestion(self.turn)) return error.PermissionPromptUnavailable;
        _ = self.shown.fetchAdd(1, .acq_rel);
        self.lease.questionShown();
        self.showed.set(io_mod.getIo());
        self.taken_back.waitUncancelable(io_mod.getIo());
        return permission_request.OwnedPermissionResponse.init(alloc, .deny, null);
    }

    fn withdraw(ctx: *anyopaque) void {
        const self: *FakeTurn = @ptrCast(@alignCast(ctx));
        self.taken_back.set(io_mod.getIo());
    }
};
