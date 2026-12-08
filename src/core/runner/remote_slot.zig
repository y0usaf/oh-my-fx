const std = @import("std");
const io_mod = @import("../shared/io.zig");
const setup = @import("setup.zig");

pub const wait_poll_ms: i64 = 50;

pub const Destination = struct {
    team_id: []const u8,
    team_slug: []const u8,
    project_id: []const u8,
    project_name: []const u8,
    user_id: []const u8,
};

pub const TokenHash = [std.crypto.hash.sha2.Sha256.digest_length]u8;

const CheckedLogin = struct {
    token_hash: TokenHash,
    user_id: []u8,
    default_team_id: ?[]u8 = null,
};

pub const Begin = enum { owner, wait };

pub const WaitResult = enum { finished, canceled };

pub const RecordError = std.mem.Allocator.Error || error{NoActiveTurn};

const Entry = struct {
    turn_id: u64,
    mark: setup.Mark,
};

const MarkEntry = struct {
    key: []u8,
    entry: Entry,
};

pub const Slot = struct {
    alloc: std.mem.Allocator,
    mutex: std.Io.Mutex = .init,
    flight_ended: std.Io.Condition = .init,
    flight_running: bool = false,
    destination_arena: ?std.heap.ArenaAllocator = null,
    destination: ?Destination = null,
    checked_login: ?CheckedLogin = null,
    marks: std.ArrayList(MarkEntry) = .empty,

    pub fn create(alloc: std.mem.Allocator) std.mem.Allocator.Error!*Slot {
        const slot = try alloc.create(Slot);
        slot.* = .{ .alloc = alloc };
        return slot;
    }

    pub fn destroy(self: *Slot) void {
        const alloc = self.alloc;
        if (self.checked_login) |checked| {
            alloc.free(checked.user_id);
            if (checked.default_team_id) |team| alloc.free(team);
        }
        for (self.marks.items) |item| alloc.free(item.key);
        self.marks.deinit(alloc);
        if (self.destination_arena) |*arena| arena.deinit();
        alloc.destroy(self);
    }

    pub fn setDestination(self: *Slot, destination: Destination) std.mem.Allocator.Error!void {
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        errdefer arena.deinit();
        const copy = try copyInto(arena.allocator(), destination);

        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (self.destination_arena) |*old| old.deinit();
        self.destination_arena = arena;
        self.destination = copy;
    }

    pub fn currentDestination(self: *Slot, arena: std.mem.Allocator) std.mem.Allocator.Error!?Destination {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        const current = self.destination orelse return null;
        return try copyInto(arena, current);
    }

    pub fn storeChecked(self: *Slot, token_hash: TokenHash, user_id: []const u8) std.mem.Allocator.Error!void {
        return self.storeCheckedUser(token_hash, user_id, null);
    }

    pub fn storeCheckedUser(
        self: *Slot,
        token_hash: TokenHash,
        user_id: []const u8,
        default_team_id: ?[]const u8,
    ) std.mem.Allocator.Error!void {
        const copy = try self.alloc.dupe(u8, user_id);
        errdefer self.alloc.free(copy);
        const team_copy = if (default_team_id) |team| try self.alloc.dupe(u8, team) else null;
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (self.checked_login) |old| {
            self.alloc.free(old.user_id);
            if (old.default_team_id) |team| self.alloc.free(team);
        }
        self.checked_login = .{ .token_hash = token_hash, .user_id = copy, .default_team_id = team_copy };
    }

    pub fn checkedDefaultTeam(self: *Slot, token_hash: TokenHash, arena: std.mem.Allocator) std.mem.Allocator.Error!?[]const u8 {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        const checked = self.checked_login orelse return null;
        if (!std.mem.eql(u8, &checked.token_hash, &token_hash)) return null;
        const team = checked.default_team_id orelse return null;
        return try arena.dupe(u8, team);
    }

    pub fn checkedUser(self: *Slot, token_hash: TokenHash, arena: std.mem.Allocator) std.mem.Allocator.Error!?[]const u8 {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        const checked = self.checked_login orelse return null;
        if (!std.mem.eql(u8, &checked.token_hash, &token_hash)) return null;
        return try arena.dupe(u8, checked.user_id);
    }

    pub fn checkedHashFor(self: *Slot, user_id: []const u8) ?TokenHash {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        const checked = self.checked_login orelse return null;
        if (!std.mem.eql(u8, checked.user_id, user_id)) return null;
        return checked.token_hash;
    }

    pub fn begin(self: *Slot) Begin {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (self.flight_running) return .wait;
        self.flight_running = true;
        return .owner;
    }

    pub fn end(self: *Slot) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        self.flight_running = false;
        self.flight_ended.broadcast(io_mod.getIo());
    }

    pub fn wait(self: *Slot, cancel: *const std.atomic.Value(bool)) WaitResult {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const poll: std.Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(wait_poll_ms), .clock = .awake } };
        while (self.flight_running) {
            if (cancel.load(.acquire)) return .canceled;
            self.flight_ended.waitTimeout(io, &self.mutex, poll) catch |err| switch (err) {
                error.Timeout => {},
                error.Canceled => return .canceled,
            };
        }
        return .finished;
    }

    pub fn markFor(self: *Slot, session_key: ?[]const u8, turn_id: u64) setup.Mark {
        const session = session_key orelse return .none;
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        const idx = self.findMarkIndexLocked(session) orelse return .none;
        const entry = self.marks.items[idx].entry;
        if (turn_id == 0 or entry.turn_id == turn_id) return entry.mark;
        self.removeMarkAtLocked(idx);
        return .none;
    }

    pub fn recordMark(self: *Slot, session_key: ?[]const u8, turn_id: u64, mark: setup.Mark) RecordError!void {
        const session = session_key orelse return;
        if (turn_id == 0) return error.NoActiveTurn;
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (mark == .none) return self.removeMarkLocked(session);
        if (self.findMarkIndexLocked(session)) |idx| {
            self.marks.items[idx].entry = .{ .turn_id = turn_id, .mark = mark };
            return;
        }
        const key = try self.alloc.dupe(u8, session);
        errdefer self.alloc.free(key);
        try self.marks.append(self.alloc, .{ .key = key, .entry = .{ .turn_id = turn_id, .mark = mark } });
    }

    pub fn forgetSession(self: *Slot, session_key: ?[]const u8) void {
        const session = session_key orelse return;
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        self.removeMarkLocked(session);
    }

    fn findMarkIndexLocked(self: *const Slot, session: []const u8) ?usize {
        for (self.marks.items, 0..) |item, idx| {
            if (std.mem.eql(u8, item.key, session)) return idx;
        }
        return null;
    }

    fn removeMarkLocked(self: *Slot, session: []const u8) void {
        const idx = self.findMarkIndexLocked(session) orelse return;
        self.removeMarkAtLocked(idx);
    }

    fn removeMarkAtLocked(self: *Slot, idx: usize) void {
        const removed = self.marks.swapRemove(idx);
        self.alloc.free(removed.key);
    }
};

fn copyInto(alloc: std.mem.Allocator, destination: Destination) std.mem.Allocator.Error!Destination {
    return .{
        .team_id = try alloc.dupe(u8, destination.team_id),
        .team_slug = try alloc.dupe(u8, destination.team_slug),
        .project_id = try alloc.dupe(u8, destination.project_id),
        .project_name = try alloc.dupe(u8, destination.project_name),
        .user_id = try alloc.dupe(u8, destination.user_id),
    };
}

const testing = std.testing;

const Flight = struct {
    slot: *Slot,
    dest: Destination,
    owner_began: std.Io.Event = .unset,
    waiter_began: std.Io.Event = .unset,
    release_owner: std.Io.Event = .unset,
    owner_begin: Begin = .wait,
    waiter_begin: Begin = .owner,
    waiter_result: WaitResult = .canceled,
    waiter_saw_destination: bool = false,
    failure: ?anyerror = null,
    cancel: std.atomic.Value(bool) = .init(false),

    fn owner(self: *Flight) void {
        const io = io_mod.getIo();
        self.owner_begin = self.slot.begin();
        self.owner_began.set(io);
        self.release_owner.waitUncancelable(io);
        if (self.owner_begin == .owner) self.slot.setDestination(self.dest) catch |err| {
            self.failure = err;
        };
        self.slot.end();
    }

    fn waiter(self: *Flight) void {
        const io = io_mod.getIo();
        self.waiter_begin = self.slot.begin();
        self.waiter_began.set(io);
        self.waiter_result = self.slot.wait(&self.cancel);
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const seen = self.slot.currentDestination(arena.allocator()) catch |err| {
            self.failure = err;
            return;
        };
        self.waiter_saw_destination = if (seen) |copy| std.mem.eql(u8, copy.team_id, self.dest.team_id) else false;
    }
};

const OwnerWork = struct {
    slot: *Slot,
    working: std.Io.Event = .unset,
    release: std.Io.Event = .unset,

    fn run(self: *OwnerWork) void {
        const io = io_mod.getIo();
        _ = self.slot.begin();
        self.working.set(io);
        self.release.waitUncancelable(io);
        self.slot.end();
    }
};

const Reader = struct {
    slot: *Slot,
    done: std.Io.Event = .unset,
    mark: setup.Mark = .none,
    begin: Begin = .owner,

    fn run(self: *Reader) void {
        self.begin = self.slot.begin();
        self.mark = self.slot.markFor("session-a", 5);
        self.done.set(io_mod.getIo());
    }
};
