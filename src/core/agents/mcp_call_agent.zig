const std = @import("std");
const io_mod = @import("../shared/io.zig");
const capability_mod = @import("../tooling/mcp_call_capability.zig");

const Allocator = std.mem.Allocator;

var wake_loop: ?*const fn () void = null;

pub fn setWake(wake: *const fn () void) void {
    wake_loop = wake;
}

pub const Build = struct {
    arena: Allocator,
    result: ?*const anyopaque = null,
    failure: ?anyerror = null,
    done: bool = false,
    next: ?*Build = null,
};

pub const McpCallAgent = struct {
    mutex: std.Io.Mutex = .init,
    changed: std.Io.Condition = .init,
    id: u32 = 0,
    pending: ?*Build = null,
    ended: bool = false,

    pub fn agentId(self: *McpCallAgent) u32 {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.id == 0) self.id = capability_mod.nextAgentId();
        return self.id;
    }

    pub fn request(self: *McpCallAgent, build: *Build) error{AgentEnded}!void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.ended) return error.AgentEnded;
        build.next = null;
        if (self.pending) |first| {
            var last = first;
            while (last.next) |next| last = next;
            last.next = build;
        } else self.pending = build;
        if (wake_loop) |wake| wake();
        while (!build.done and !self.ended) self.changed.waitUncancelable(io, &self.mutex);
        if (!build.done) {
            self.removeLocked(build);
            return error.AgentEnded;
        }
    }

    pub fn hasPending(self: *McpCallAgent) bool {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return self.pending != null;
    }

    pub fn take(self: *McpCallAgent) ?*Build {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const first = self.pending orelse return null;
        self.pending = null;
        return first;
    }

    pub fn finish(self: *McpCallAgent, build: *Build) void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        build.done = true;
        self.changed.broadcast(io);
    }

    pub fn end(self: *McpCallAgent) void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.ended = true;
        self.changed.broadcast(io);
    }

    fn removeLocked(self: *McpCallAgent, build: *Build) void {
        var link = &self.pending;
        while (link.*) |item| {
            if (item == build) {
                link.* = item.next;
                return;
            }
            link = &item.next;
        }
    }
};

const TestWake = struct {
    var queued: std.Io.Event = .unset;

    fn signal() void {
        queued.set(io_mod.getIo());
    }
};

test "a build waits for the app's thread, and the agent's end fails it and every later one" {
    const io = io_mod.getIo();
    var agent: McpCallAgent = .{};
    try std.testing.expect(agent.agentId() != 0);
    try std.testing.expectEqual(agent.agentId(), agent.agentId());
    const previous_wake = wake_loop;
    setWake(TestWake.signal);
    defer wake_loop = previous_wake;

    const Requester = struct {
        fn run(target: *McpCallAgent, build: *Build, outcome: *?error{AgentEnded}) void {
            target.request(build) catch |err| {
                outcome.* = err;
                return;
            };
        }
    };
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var built: u32 = 7;
    var first: Build = .{ .arena = arena_state.allocator() };
    var first_outcome: ?error{AgentEnded} = null;
    TestWake.queued.reset();
    try std.testing.expect(!agent.hasPending());
    const thread = try std.Thread.spawn(.{}, Requester.run, .{ &agent, &first, &first_outcome });
    TestWake.queued.waitUncancelable(io);
    try std.testing.expect(agent.hasPending());
    const taken = agent.take();
    try std.testing.expect(!agent.hasPending());
    try std.testing.expectEqual(@as(?*Build, &first), taken);
    first.result = &built;
    agent.finish(&first);
    thread.join();
    try std.testing.expectEqual(@as(?error{AgentEnded}, null), first_outcome);
    try std.testing.expectEqual(@as(u32, 7), @as(*const u32, @ptrCast(@alignCast(first.result.?))).*);

    var second: Build = .{ .arena = arena_state.allocator() };
    var second_outcome: ?error{AgentEnded} = null;
    TestWake.queued.reset();
    const waiting = try std.Thread.spawn(.{}, Requester.run, .{ &agent, &second, &second_outcome });
    TestWake.queued.waitUncancelable(io);
    agent.end();
    waiting.join();
    try std.testing.expectEqual(@as(?error{AgentEnded}, error.AgentEnded), second_outcome);
    try std.testing.expectEqual(@as(?*Build, null), agent.take());
    var late: Build = .{ .arena = arena_state.allocator() };
    try std.testing.expectError(error.AgentEnded, agent.request(&late));
}
