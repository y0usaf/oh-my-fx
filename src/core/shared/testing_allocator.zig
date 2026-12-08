const std = @import("std");

pub fn refuse() std.heap.SafeAllocator {
    const saved = std.testing.allocator_instance;
    std.testing.allocator_instance = .init(std.testing.failing_allocator, .{});
    return saved;
}

pub fn restore(saved: std.heap.SafeAllocator) void {
    std.testing.allocator_instance = saved;
}

pub const no_resize: std.mem.Allocator = .{
    .ptr = undefined,
    .vtable = &.{
        .alloc = alloc,
        .resize = std.mem.Allocator.noResize,
        .remap = std.mem.Allocator.noRemap,
        .free = free,
    },
};

fn alloc(_: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
    return std.testing.allocator.rawAlloc(len, alignment, ret_addr);
}

fn free(_: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
    std.testing.allocator.rawFree(memory, alignment, ret_addr);
}

pub const OneShotFailure = struct {
    child: std.mem.Allocator,
    fail_index: usize,
    index: usize = 0,
    induced: bool = false,

    pub fn allocator(self: *OneShotFailure) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = oneShotAlloc,
            .resize = std.mem.Allocator.noResize,
            .remap = std.mem.Allocator.noRemap,
            .free = oneShotFree,
        } };
    }

    fn oneShotAlloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *OneShotFailure = @ptrCast(@alignCast(ctx));
        const index = self.index;
        self.index += 1;
        if (index == self.fail_index) {
            self.induced = true;
            return null;
        }
        return self.child.rawAlloc(len, alignment, ret_addr);
    }

    fn oneShotFree(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *OneShotFailure = @ptrCast(@alignCast(ctx));
        self.child.rawFree(memory, alignment, ret_addr);
    }
};

pub const LiveBytes = struct {
    child: std.mem.Allocator,
    live: usize = 0,
    peak: usize = 0,

    pub fn allocator(self: *LiveBytes) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    const vtable: std.mem.Allocator.VTable = .{ .alloc = liveAlloc, .resize = liveResize, .remap = liveRemap, .free = liveFree };

    fn change(self: *LiveBytes, from: usize, to: usize) void {
        self.live = self.live - from + to;
        self.peak = @max(self.peak, self.live);
    }

    fn liveAlloc(context: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *LiveBytes = @ptrCast(@alignCast(context));
        const memory = self.child.rawAlloc(len, alignment, ret_addr) orelse return null;
        self.change(0, len);
        return memory;
    }

    fn liveResize(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *LiveBytes = @ptrCast(@alignCast(context));
        if (!self.child.rawResize(memory, alignment, new_len, ret_addr)) return false;
        self.change(memory.len, new_len);
        return true;
    }

    fn liveRemap(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *LiveBytes = @ptrCast(@alignCast(context));
        const moved = self.child.rawRemap(memory, alignment, new_len, ret_addr) orelse return null;
        self.change(memory.len, new_len);
        return moved;
    }

    fn liveFree(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *LiveBytes = @ptrCast(@alignCast(context));
        self.child.rawFree(memory, alignment, ret_addr);
        self.change(memory.len, 0);
    }
};

pub const ReleaseScan = struct {
    needle: []const u8,
    released: usize = 0,
    holding: usize = 0,

    pub fn allocator(self: *ReleaseScan) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = alloc,
            .resize = std.mem.Allocator.noResize,
            .remap = scanRemap,
            .free = scanFree,
        } };
    }

    pub fn expectWiped(self: *const ReleaseScan) !void {
        try std.testing.expect(self.released > 0);
        try std.testing.expectEqual(@as(usize, 0), self.holding);
    }

    fn look(self: *ReleaseScan, memory: []const u8) void {
        self.released += 1;
        if (std.mem.find(u8, memory, self.needle) != null) self.holding += 1;
    }

    fn scanRemap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *ReleaseScan = @ptrCast(@alignCast(ctx));
        const moved = std.testing.allocator.rawAlloc(new_len, alignment, ret_addr) orelse return null;
        const kept = @min(memory.len, new_len);
        @memcpy(moved[0..kept], memory[0..kept]);
        self.look(memory);
        std.testing.allocator.rawFree(memory, alignment, ret_addr);
        return moved;
    }

    fn scanFree(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *ReleaseScan = @ptrCast(@alignCast(ctx));
        self.look(memory);
        std.testing.allocator.rawFree(memory, alignment, ret_addr);
    }
};

pub const TurnArena = struct {
    arena: std.heap.ArenaAllocator,
    requested_bytes: usize = 0,

    pub fn init() TurnArena {
        return .{ .arena = .init(std.testing.allocator) };
    }

    pub fn deinit(self: *TurnArena) void {
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn allocator(self: *TurnArena) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = turnAlloc,
            .resize = turnResize,
            .remap = turnRemap,
            .free = turnFree,
        } };
    }

    fn turnAlloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *TurnArena = @ptrCast(@alignCast(ctx));
        self.requested_bytes += len;
        return self.arena.allocator().rawAlloc(len, alignment, ret_addr);
    }

    fn turnResize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *TurnArena = @ptrCast(@alignCast(ctx));
        if (!self.arena.allocator().rawResize(memory, alignment, new_len, ret_addr)) return false;
        self.requested_bytes += new_len -| memory.len;
        return true;
    }

    fn turnRemap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *TurnArena = @ptrCast(@alignCast(ctx));
        const moved = self.arena.allocator().rawRemap(memory, alignment, new_len, ret_addr) orelse return null;
        self.requested_bytes += new_len -| memory.len;
        return moved;
    }

    fn turnFree(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *TurnArena = @ptrCast(@alignCast(ctx));
        self.arena.allocator().rawFree(memory, alignment, ret_addr);
    }
};

pub const Counting = struct {
    requested_bytes: usize = 0,

    pub fn allocator(self: *Counting) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = countAlloc,
            .resize = countResize,
            .remap = countRemap,
            .free = free,
        } };
    }

    fn countAlloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        self.requested_bytes += len;
        return std.testing.allocator.rawAlloc(len, alignment, ret_addr);
    }

    fn countResize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        if (!std.testing.allocator.rawResize(memory, alignment, new_len, ret_addr)) return false;
        self.requested_bytes += new_len -| memory.len;
        return true;
    }

    fn countRemap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        const moved = std.testing.allocator.rawRemap(memory, alignment, new_len, ret_addr) orelse return null;
        self.requested_bytes += new_len -| memory.len;
        return moved;
    }
};
