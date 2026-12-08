const std = @import("std");
const fmt_rt = @import("../core/shared/fmt_rt.zig");
const collections = @import("../core/shared/collections.zig");
const types = @import("../core/shared/types.zig");
const json_comparison = @import("../core/shared/json_comparison.zig");
const tool_args = @import("../core/tooling/tool_args.zig");
const json_depth = @import("../core/shared/json_depth.zig");

const max_id_bytes = 64;

pub const Projection = struct {
    const Entry = struct { wire: []const u8, protected: bool };

    ids: collections.StringArrayMap(Entry) = .empty,
    owned: std.ArrayList([]u8) = .empty,

    pub fn init(alloc: std.mem.Allocator, messages: []const types.ChatMessage) !Projection {
        var needed = false;
        var opaque_history = false;
        for (messages) |message| {
            if (message.role == .tool) {
                const id = message.tool_call_id orelse return error.InvalidToolCallId;
                if (id.len == 0) return error.InvalidToolCallId;
                needed = needed or !portable(id);
            }
            if (message.role != .assistant) continue;
            opaque_history = opaque_history or message.provider_replay != null;
            for (message.tool_calls) |call| {
                if (call.id.len == 0) return error.InvalidToolCallId;
                if (portable(call.id)) continue;
                needed = true;
            }
        }
        if (!needed) return .{};

        var self: Projection = .{};
        errdefer self.deinit(alloc);
        for (messages) |message| {
            if (message.role == .assistant) {
                for (message.tool_calls) |call| {
                    const entry = try self.ids.getOrPut(alloc, call.id);
                    const protected = call.provenance == .provider_executed or message.provider_replay != null;
                    if (!entry.found_existing) entry.value_ptr.* = .{ .wire = call.id, .protected = false };
                    entry.value_ptr.protected = entry.value_ptr.protected or protected;
                }
            }
            if (message.role == .tool) {
                const id = message.tool_call_id.?;
                const entry = try self.ids.getOrPut(alloc, id);
                if (!entry.found_existing) entry.value_ptr.* = .{ .wire = id, .protected = false };
            }
        }
        for (messages) |message| {
            if (message.role != .assistant) continue;
            for (message.tool_calls) |call| {
                if (portable(self.resolve(call.id))) continue;
                if (call.provenance == .provider_executed or message.provider_replay != null) continue;
                if (self.ids.get(call.id).?.protected) return error.ProtectedToolCallId;
                var digest: [32]u8 = undefined;
                std.crypto.hash.sha2.Sha256.hash(call.id, &digest, .{});
                const hex = std.fmt.bytesToHex(digest[0..20].*, .lower);
                const attempts = try std.math.add(usize, self.ids.count(), 1);
                for (0..attempts) |attempt| {
                    var buffer: [max_id_bytes]u8 = undefined;
                    const candidate = try fmt_rt.bufPrint(&buffer, "fx_{s}_{d}", .{ &hex, attempt });
                    if (self.ids.contains(candidate)) {
                        if (opaque_history) return error.ProtectedToolCallId;
                        continue;
                    }
                    const alias = try alloc.dupe(u8, candidate);
                    errdefer alloc.free(alias);
                    try self.ids.ensureUnusedCapacity(alloc, 1);
                    try self.owned.ensureUnusedCapacity(alloc, 1);
                    self.ids.putAssumeCapacity(alias, .{ .wire = alias, .protected = false });
                    self.ids.getPtr(call.id).?.wire = alias;
                    self.owned.appendAssumeCapacity(alias);
                    break;
                } else return error.ToolCallIdMappingExhausted;
            }
        }
        for (messages) |message| {
            if (message.role == .tool) {
                const entry = self.ids.get(message.tool_call_id.?).?;
                if (!entry.protected and !portable(entry.wire)) return error.InvalidToolCallId;
            }
        }
        return self;
    }

    pub fn deinit(self: *Projection, alloc: std.mem.Allocator) void {
        self.ids.deinit(alloc);
        for (self.owned.items) |id| alloc.free(id);
        self.owned.deinit(alloc);
    }

    pub fn resolve(self: *const Projection, source: []const u8) []const u8 {
        return if (self.ids.get(source)) |entry| entry.wire else source;
    }
};

fn portable(id: []const u8) bool {
    if (id.len == 0 or id.len > max_id_bytes) return false;
    for (id) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '_' and byte != '-') return false;
    }
    return true;
}

pub const Conversation = struct {
    messages: []const types.ChatMessage = &.{},
    current_turn_messages: []const types.ChatMessage = &.{},
};

const fx_id_prefix = "fx_call_";

pub const ReplyIds = struct {
    arena: std.heap.ArenaAllocator,
    taken: collections.StringArrayMap(void) = .empty,
    earlier_calls: std.ArrayList(types.ToolCall) = .empty,
    sent_again: collections.StringArrayMap(void) = .empty,
    next_number: usize = 1,

    pub fn init(gpa: std.mem.Allocator, conversation: Conversation) error{ OutOfMemory, InvalidToolCallId }!ReplyIds {
        var self: ReplyIds = .{ .arena = .init(gpa) };
        errdefer self.deinit();
        const alloc = self.arena.allocator();
        for (conversation.messages) |message| try self.takeIdsOf(message);
        for (conversation.current_turn_messages) |message| try self.takeIdsOf(message);
        const projection = Projection.init(alloc, conversation.messages) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidToolCallId,
        };
        for (projection.owned.items) |alias| try self.taken.put(alloc, alias, {});
        return self;
    }

    pub fn deinit(self: *ReplyIds) void {
        self.arena.deinit();
    }

    pub fn assign(self: *ReplyIds, source: ?[]const u8) std.mem.Allocator.Error![]const u8 {
        if (source) |id| {
            if (usable(id) and !self.taken.contains(id)) return self.take(id);
        }
        return self.newId();
    }

    pub fn sameCallAgain(self: *ReplyIds, source: ?[]const u8, name: []const u8, arguments_json: []const u8) std.mem.Allocator.Error!bool {
        const id = source orelse return false;
        if (!usable(id) or self.sent_again.contains(id)) return false;
        const alloc = self.arena.allocator();
        for (self.earlier_calls.items) |call| {
            if (!std.mem.eql(u8, call.id, id) or !std.mem.eql(u8, call.name, name)) continue;
            if (!try sameArguments(alloc, call.arguments_json, arguments_json)) continue;
            try self.sent_again.put(alloc, try alloc.dupe(u8, id), {});
            return true;
        }
        return false;
    }

    pub fn keep(self: *ReplyIds, id: []const u8) std.mem.Allocator.Error!void {
        if (!usable(id) or self.taken.contains(id)) return;
        _ = try self.take(id);
    }

    fn takeIdsOf(self: *ReplyIds, message: types.ChatMessage) std.mem.Allocator.Error!void {
        const alloc = self.arena.allocator();
        switch (message.role) {
            .assistant => for (message.tool_calls) |call| {
                try self.taken.put(alloc, call.id, {});
                try self.earlier_calls.append(alloc, call);
            },
            .tool => if (message.tool_call_id) |id| try self.taken.put(alloc, id, {}),
            else => {},
        }
    }

    fn take(self: *ReplyIds, id: []const u8) std.mem.Allocator.Error![]const u8 {
        const alloc = self.arena.allocator();
        const owned = try alloc.dupe(u8, id);
        try self.taken.put(alloc, owned, {});
        return owned;
    }

    fn newId(self: *ReplyIds) std.mem.Allocator.Error![]const u8 {
        var buffer: [max_id_bytes]u8 = undefined;
        while (true) {
            const candidate = std.mem.print(&buffer, fx_id_prefix ++ "{d}", .{self.next_number}) catch unreachable;
            self.next_number += 1;
            if (!self.taken.contains(candidate)) return self.take(candidate);
        }
    }
};

fn sameArguments(arena: std.mem.Allocator, stored: []const u8, sent: []const u8) std.mem.Allocator.Error!bool {
    if (try json_comparison.serializedEqual(arena, stored, sent)) return true;
    const stored_request = try requestArguments(arena, stored);
    const sent_request = try requestArguments(arena, sent);
    if (stored_request == null and sent_request == null) return false;
    return json_comparison.serializedEqual(arena, stored_request orelse stored, sent_request orelse sent);
}

fn requestArguments(arena: std.mem.Allocator, arguments_json: []const u8) std.mem.Allocator.Error!?[]const u8 {
    if (json_depth.exceeds(arguments_json)) return null;
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, arguments_json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (parsed != .object or parsed.object.count() != 1 or parsed.object.get("request") == null) return null;
    const request = (try tool_args.unwrapRequest(arena, parsed.object)) orelse return null;
    return try std.json.Stringify.valueAlloc(arena, std.json.Value{ .object = request }, .{});
}

fn usable(id: []const u8) bool {
    return types.ConversationIdentity.invalidReason(id) == null and
        !types.ConversationIdentity.isBlank(id);
}
