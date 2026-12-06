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

test "a program's agent marker replaces the one it would inherit" {
    var environment = std.process.Environ.Map.init(std.testing.allocator);
    defer environment.deinit();
    try environment.put("AI_AGENT", "other-agent");
    try environment.put("PATH", "/usr/bin");

    try apply(&environment, .{});

    try std.testing.expectEqualStrings("fx", environment.get("AI_AGENT").?);
    try std.testing.expectEqualStrings("/usr/bin", environment.get("PATH").?);
    try std.testing.expectEqual(@as(usize, 2), environment.count());
}

test "a program gets its agent's session, and no inherited one when the agent has none" {
    var environment = std.process.Environ.Map.init(std.testing.allocator);
    defer environment.deinit();
    try environment.put("FX_SESSION_ID", "outer-session");

    try apply(&environment, .{ .session_id = "inner-session" });
    try std.testing.expectEqualStrings("inner-session", environment.get("FX_SESSION_ID").?);

    try apply(&environment, .{});
    try std.testing.expect(environment.get("FX_SESSION_ID") == null);

    try environment.put("FX_SESSION_ID", "outer-session");
    try apply(&environment, .{ .session_id = "" });
    try std.testing.expect(environment.get("FX_SESSION_ID") == null);
}

test "a subagent's program gets the chat and the subagent's names, and the top agent's gets no names" {
    var environment = std.process.Environ.Map.init(std.testing.allocator);
    defer environment.deinit();
    try environment.put("FX_AGENT", "outer-agent");

    try apply(&environment, .{ .session_id = "chat-1", .agent = "reviewer/helper" });
    try std.testing.expectEqualStrings("chat-1", environment.get("FX_SESSION_ID").?);
    try std.testing.expectEqualStrings("reviewer/helper", environment.get("FX_AGENT").?);

    try apply(&environment, .{ .session_id = "chat-1" });
    try std.testing.expectEqualStrings("chat-1", environment.get("FX_SESSION_ID").?);
    try std.testing.expect(environment.get("FX_AGENT") == null);
}

test "a program gets the outer chat, and no inherited one when fx has none" {
    var environment = std.process.Environ.Map.init(std.testing.allocator);
    defer environment.deinit();
    try environment.put("FX_PARENT_SESSION_ID", "stale-parent");

    try apply(&environment, .{ .session_id = "inner-chat", .parent_session_id = "outer-chat" });
    try std.testing.expectEqualStrings("inner-chat", environment.get("FX_SESSION_ID").?);
    try std.testing.expectEqualStrings("outer-chat", environment.get("FX_PARENT_SESSION_ID").?);

    try apply(&environment, .{ .parent_session_id = "outer-chat" });
    try std.testing.expect(environment.get("FX_SESSION_ID") == null);
    try std.testing.expectEqualStrings("outer-chat", environment.get("FX_PARENT_SESSION_ID").?);

    try apply(&environment, .{ .session_id = "inner-chat" });
    try std.testing.expect(environment.get("FX_PARENT_SESSION_ID") == null);

    try environment.put("FX_PARENT_SESSION_ID", "stale-parent");
    try apply(&environment, .{ .parent_session_id = "" });
    try std.testing.expect(environment.get("FX_PARENT_SESSION_ID") == null);
}

test "a program gets the fx that runs it, and no inherited one when fx cannot name itself" {
    var environment = std.process.Environ.Map.init(std.testing.allocator);
    defer environment.deinit();
    try environment.put("FX_BIN", "/outer/fx");

    try apply(&environment, .{ .executable = "/opt/fx/bin/fx" });
    try std.testing.expectEqualStrings("/opt/fx/bin/fx", environment.get("FX_BIN").?);

    try apply(&environment, .{});
    try std.testing.expect(environment.get("FX_BIN") == null);

    try environment.put("FX_BIN", "/outer/fx");
    try apply(&environment, .{ .executable = "" });
    try std.testing.expect(environment.get("FX_BIN") == null);
}

test "an identity's copy owns its names and equals the original" {
    const original: Identity = .{
        .session_id = "chat-1",
        .agent = "reviewer",
        .parent_session_id = "outer-chat",
        .executable = "/opt/fx/bin/fx",
    };
    const copy = try original.dupe(std.testing.allocator);
    defer copy.free(std.testing.allocator);
    try std.testing.expect(copy.eql(original));
    try std.testing.expect(copy.agent.?.ptr != original.agent.?.ptr);
    try std.testing.expect(copy.parent_session_id.?.ptr != original.parent_session_id.?.ptr);
    try std.testing.expect(copy.executable.?.ptr != original.executable.?.ptr);
    try std.testing.expect(!copy.eql(.{ .session_id = "chat-1", .agent = "reviewer", .parent_session_id = "outer-chat" }));
    try std.testing.expect(!copy.eql(.{
        .session_id = "chat-1",
        .agent = "reviewer",
        .parent_session_id = "outer-chat",
        .executable = "/other/fx",
    }));
    const bin = "/opt/fx/bin/fx";
    try std.testing.expect(!copy.eql(.{ .session_id = "chat-1", .parent_session_id = "outer-chat", .executable = bin }));
    try std.testing.expect(!copy.eql(.{ .session_id = "chat-1", .agent = "reviewer", .executable = bin }));
    try std.testing.expect(!copy.eql(.{ .session_id = "chat-1", .agent = "reviewer", .parent_session_id = "other-chat", .executable = bin }));
    try std.testing.expect(!copy.eql(.{ .session_id = "chat-2", .agent = "reviewer", .parent_session_id = "outer-chat", .executable = bin }));
}

test "a program's session target is its chat, with the subagent's names below it" {
    const alloc = std.testing.allocator;
    const main = (try sessionTarget(alloc, .{ .session_id = "chat-1" })).?;
    defer alloc.free(main);
    try std.testing.expectEqualStrings("chat-1", main);

    const helper = (try sessionTarget(alloc, .{ .session_id = "chat-1", .agent = "reviewer/helper" })).?;
    defer alloc.free(helper);
    try std.testing.expectEqualStrings("chat-1/reviewer/helper", helper);

    const empty_agent = (try sessionTarget(alloc, .{ .session_id = "chat-1", .agent = "" })).?;
    defer alloc.free(empty_agent);
    try std.testing.expectEqualStrings("chat-1", empty_agent);

    try std.testing.expect(try sessionTarget(alloc, .{ .agent = "reviewer" }) == null);
    try std.testing.expect(try sessionTarget(alloc, .{ .session_id = "" }) == null);

    try std.testing.expectError(error.InvalidSessionId, sessionTarget(alloc, .{ .session_id = "chat-1/reviewer" }));
    try std.testing.expectError(error.InvalidSessionId, sessionTarget(alloc, .{ .session_id = "chat-1/", .agent = "reviewer" }));
}
