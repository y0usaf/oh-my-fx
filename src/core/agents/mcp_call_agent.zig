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
