const std = @import("std");

pub const Identity = struct {
    session_id: ?[]const u8 = null,
    agent: ?[]const u8 = null,
    parent_session_id: ?[]const u8 = null,
    executable: ?[]const u8 = null,

    pub fn eql(self: Identity, other: Identity) bool {
        return optionalEql(self.session_id, other.session_id) and
            optionalEql(self.agent, other.agent) and
            optionalEql(self.parent_session_id, other.parent_session_id) and
            optionalEql(self.executable, other.executable);
    }

    pub fn dupe(self: Identity, alloc: std.mem.Allocator) std.mem.Allocator.Error!Identity {
        const session_id = try dupeOptional(alloc, self.session_id);
        errdefer if (session_id) |id| alloc.free(id);
        const agent = try dupeOptional(alloc, self.agent);
        errdefer if (agent) |names| alloc.free(names);
        const parent_session_id = try dupeOptional(alloc, self.parent_session_id);
        errdefer if (parent_session_id) |id| alloc.free(id);
        return .{
            .session_id = session_id,
            .agent = agent,
            .parent_session_id = parent_session_id,
            .executable = try dupeOptional(alloc, self.executable),
        };
    }

    pub fn free(self: Identity, alloc: std.mem.Allocator) void {
        if (self.session_id) |id| alloc.free(id);
        if (self.agent) |names| alloc.free(names);
        if (self.parent_session_id) |id| alloc.free(id);
        if (self.executable) |path| alloc.free(path);
    }
};

pub const Variable = struct {
    name: []const u8,
    value: ?[]const u8,
};

pub const session_id_name = "FX_SESSION_ID";
pub const agent_name = "FX_AGENT";
pub const parent_session_id_name = "FX_PARENT_SESSION_ID";
pub const executable_name = "FX_BIN";

pub fn variables(identity: Identity) [5]Variable {
    return .{
        .{ .name = "AI_AGENT", .value = "fx" },
        .{ .name = session_id_name, .value = nonEmpty(identity.session_id) },
        .{ .name = agent_name, .value = nonEmpty(identity.agent) },
        .{ .name = parent_session_id_name, .value = nonEmpty(identity.parent_session_id) },
        .{ .name = executable_name, .value = nonEmpty(identity.executable) },
    };
}

pub fn sessionTarget(alloc: std.mem.Allocator, identity: Identity) error{ OutOfMemory, InvalidSessionId }!?[]u8 {
    const session_id = nonEmpty(identity.session_id) orelse return null;
    if (std.mem.findScalar(u8, session_id, '/') != null) return error.InvalidSessionId;
    const agent = nonEmpty(identity.agent) orelse return try alloc.dupe(u8, session_id);
    return try std.mem.concat(alloc, u8, &.{ session_id, "/", agent });
}

pub fn apply(environment: *std.process.Environ.Map, identity: Identity) std.mem.Allocator.Error!void {
    for (variables(identity)) |variable| {
        if (variable.value) |value| {
            try environment.put(variable.name, value);
        } else {
            _ = environment.swapRemove(variable.name);
        }
    }
}

fn nonEmpty(value: ?[]const u8) ?[]const u8 {
    const text = value orelse return null;
    return if (text.len == 0) null else text;
}

fn dupeOptional(alloc: std.mem.Allocator, value: ?[]const u8) std.mem.Allocator.Error!?[]const u8 {
    return if (value) |text| try alloc.dupe(u8, text) else null;
}

fn optionalEql(a: ?[]const u8, b: ?[]const u8) bool {
    if (a == null or b == null) return a == null and b == null;
    return std.mem.eql(u8, a.?, b.?);
}
