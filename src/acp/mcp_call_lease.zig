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

fn lentTurn(lease: *TurnLease) u64 {
    const io = io_mod.getIo();
    lease.mutex.lockUncancelable(io);
    defer lease.mutex.unlock(io);
    return lease.turn;
}

test "a turn's prompter asks only while the turn runs, and a revoke takes its question back and waits for it" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var lease: TurnLease = .{};
    var fake: FakeTurn = .{ .lease = &lease, .turn = 7 };
    const asker = try lease.prompter(arena_state.allocator());
    const call: types.ToolCall = .{ .id = "fx-mcp-call-1", .name = "mcp_s_t", .arguments_json = "{}" };
    try std.testing.expectError(error.PermissionPromptUnavailable, asker.request(std.testing.allocator, .{ .label = "x" }, call, null, null));

    lease.lend(fake.prompter(), 7);
    const Asker = struct {
        fn run(p: permission_prompter.Prompter, c: types.ToolCall, outcome: *?anyerror) void {
            var response = p.request(std.testing.allocator, .{ .label = "x" }, c, null, null) catch |err| {
                outcome.* = err;
                return;
            };
            response.deinit();
        }
    };
    var outcome: ?anyerror = null;
    const thread = try std.Thread.spawn(.{}, Asker.run, .{ asker, call, &outcome });
    fake.showed.waitUncancelable(io_mod.getIo());
    lease.revoke(FakeTurn.withdraw, @ptrCast(&fake));
    thread.join();
    try std.testing.expectEqual(@as(?anyerror, error.PermissionPromptUnavailable), outcome);
    try std.testing.expectEqual(@as(u32, 0), lease.users);
}

test "a question of a turn that ended is never shown, even when it started to ask in that turn" {
    var lease: TurnLease = .{};
    var fake: FakeTurn = .{ .lease = &lease, .turn = 3 };
    lease.lend(fake.prompter(), 3);
    const use = lease.enter().?;
    var revoke_done: std.atomic.Value(bool) = .init(false);
    const Revoker = struct {
        fn run(l: *TurnLease, f: *FakeTurn, done: *std.atomic.Value(bool)) void {
            l.revoke(FakeTurn.withdraw, @ptrCast(f));
            done.store(true, .release);
        }
    };
    const thread = try std.Thread.spawn(.{}, Revoker.run, .{ &lease, &fake, &revoke_done });
    fake.taken_back.waitUncancelable(io_mod.getIo());
    try std.testing.expectEqual(@as(u64, 0), lentTurn(&lease));
    try std.testing.expect(!revoke_done.load(.acquire));
    try std.testing.expectError(error.PermissionPromptUnavailable, use.prompter.request(std.testing.allocator, .{ .label = "x" }, .{ .id = "fx-mcp-call-2", .name = "mcp_s_t", .arguments_json = "{}" }, null, null));
    try std.testing.expectEqual(@as(u32, 0), fake.shown.load(.acquire));
    _ = lease.leave(use);
    thread.join();
    try std.testing.expect(revoke_done.load(.acquire));
}

test "a session's agent keeps its id until the session ends, and the next one gets a new id" {
    var lease: TurnLease = .{};
    try std.testing.expect(!lease.isAgent(0));
    const first = lease.agentId();
    try std.testing.expect(first != 0);
    try std.testing.expectEqual(first, lease.agentId());
    try std.testing.expect(lease.isAgent(first));
    try std.testing.expectEqual(first, lease.endAgent());
    try std.testing.expect(!lease.isAgent(first));
    try std.testing.expectEqual(@as(u32, 0), lease.endAgent());
    const second = lease.agentId();
    try std.testing.expect(second != first and lease.isAgent(second));
}
