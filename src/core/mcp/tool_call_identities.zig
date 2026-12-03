const std = @import("std");
const collections = @import("../shared/collections.zig");
const text_utils = @import("../shared/text_utils.zig");
const io_mod = @import("../shared/io.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const catalog_state = @import("catalog_state.zig");
const session_child_store = @import("../session/session_child_store.zig");
const session_adapter = @import("../session/session_adapter.zig");

const Allocator = std.mem.Allocator;
const Identity = catalog_state.ToolIdentity;

pub const file_name = "mcp-tool-identities.json";
const max_bytes: usize = 256 * 1024;
const max_entries: usize = 1024;

pub const Target = union(enum) {
    none,
    capability: *session_child_store.SessionChildCapability,
    v2: *session_adapter.Session,
};

pub const Record = struct {
    mutex: std.Io.Mutex = .init,
    entries: collections.StringArrayMap(Identity) = .empty,

    pub fn deinit(self: *Record, alloc: Allocator) void {
        for (self.entries.keys(), self.entries.values()) |name, identity| {
            alloc.free(name);
            identity.deinit(alloc);
        }
        self.entries.deinit(alloc);
        self.* = .{};
    }

    pub fn lookup(self: *Record, arena: Allocator, name: []const u8) !?Identity {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        const identity = self.entries.get(name) orelse return null;
        return try dupeIdentity(arena, identity);
    }

    pub fn remember(
        self: *Record,
        alloc: Allocator,
        target: Target,
        name: []const u8,
        identity: Identity,
    ) !void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (self.entries.get(name)) |current| {
            if (identityEql(current, identity)) return;
        } else if (self.entries.count() >= max_entries) return;
        const bytes = try self.serialize(alloc, name, identity);
        defer alloc.free(bytes);
        if (bytes.len > max_bytes) return error.ToolIdentityRecordFull;
        switch (target) {
            .none => {},
            .capability => |capability| {
                var entry = try capability.atomicReplace(alloc, .client_context, file_name, bytes);
                entry.deinit(alloc);
            },
            .v2 => |session| try session.setToolIdentities(bytes),
        }
        try self.put(alloc, name, identity);
    }

    fn put(self: *Record, alloc: Allocator, name: []const u8, identity: Identity) !void {
        const owned = try dupeIdentity(alloc, identity);
        errdefer owned.deinit(alloc);
        if (self.entries.getPtr(name)) |existing| {
            existing.deinit(alloc);
            existing.* = owned;
            return;
        }
        const key = try alloc.dupe(u8, name);
        errdefer alloc.free(key);
        try self.entries.put(alloc, key, owned);
    }

    fn serialize(self: *const Record, alloc: Allocator, name: []const u8, identity: Identity) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        errdefer out.deinit();
        const w = &out.writer;
        w.writeByte('{') catch return error.OutOfMemory;
        var replaced = false;
        for (self.entries.keys(), self.entries.values(), 0..) |key, value, index| {
            if (index > 0) w.writeByte(',') catch return error.OutOfMemory;
            const current = std.mem.eql(u8, key, name);
            replaced = replaced or current;
            try writeEntry(w, key, if (current) identity else value);
        }
        if (!replaced) {
            if (self.entries.count() > 0) w.writeByte(',') catch return error.OutOfMemory;
            try writeEntry(w, name, identity);
        }
        w.writeByte('}') catch return error.OutOfMemory;
        return out.toOwnedSlice() catch error.OutOfMemory;
    }

    fn writeEntry(w: *std.Io.Writer, name: []const u8, identity: Identity) error{OutOfMemory}!void {
        text_utils.writeJsonCompact(name, w) catch return error.OutOfMemory;
        w.writeByte(':') catch return error.OutOfMemory;
        std.json.Stringify.value(.{
            .server = identity.server,
            .tool = identity.tool,
            .title = identity.title,
        }, .{}, w) catch return error.OutOfMemory;
    }
};

pub fn load(alloc: Allocator, capability: *session_child_store.SessionChildCapability) !Record {
    var file = capability.openFileReadOnly(alloc, .client_context, file_name) catch |err| switch (err) {
        error.FileNotFound => return .{},
        else => return err,
    };
    defer file.deinit();
    const bytes = try file.readToEnd(alloc, max_bytes + 1);
    defer alloc.free(bytes);
    return parse(alloc, bytes);
}

pub fn restore(alloc: Allocator, session: *session_adapter.Session) Allocator.Error!Record {
    const record = blk: {
        const stored = session.toolIdentities(alloc) catch |err| break :blk err;
        const bytes = stored orelse return .{};
        defer alloc.free(bytes);
        break :blk parse(alloc, bytes);
    };
    return record catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            debug_trace.logf(
                "session",
                "dropped unreadable tool identity record session={s} err={s}",
                .{ session.id(), @errorName(err) },
            );
            return .{};
        },
    };
}

pub const SessionRecord = struct {
    mutex: std.Io.Mutex = .init,
    session_id: ?[]u8 = null,
    record: Record = .{},

    pub fn deinit(self: *SessionRecord, alloc: Allocator) void {
        if (self.session_id) |id| alloc.free(id);
        self.record.deinit(alloc);
        self.* = .{};
    }

    pub fn lookup(self: *SessionRecord, alloc: Allocator, arena: Allocator, session: *session_adapter.Session, name: []const u8) Allocator.Error!?Identity {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        try self.follow(alloc, session);
        return self.record.lookup(arena, name);
    }

    pub fn remember(self: *SessionRecord, alloc: Allocator, session: *session_adapter.Session, name: []const u8, identity: Identity) !void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        try self.follow(alloc, session);
        try self.record.remember(alloc, .{ .v2 = session }, name, identity);
    }

    fn follow(self: *SessionRecord, alloc: Allocator, session: *session_adapter.Session) Allocator.Error!void {
        if (self.session_id) |id| if (std.mem.eql(u8, id, session.id())) return;
        const id = try alloc.dupe(u8, session.id());
        errdefer alloc.free(id);
        const record = try restore(alloc, session);
        if (self.session_id) |old| alloc.free(old);
        self.record.deinit(alloc);
        self.session_id = id;
        self.record = record;
    }
};

test "a session record names the calls of the session fx has open, after a resume too" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const fx_dir = try std.Io.Dir.path.joinZ(alloc, &.{ home, ".fx" });
    defer alloc.free(fx_dir);
    if (std.c.chmod(fx_dir.ptr, 0o700) != 0) return error.TestChmodFailed;
    var environ = std.process.Environ.Map.init(alloc);
    defer environ.deinit();
    try environ.put("HOME", home);
    io_mod.setEnvironMap(&environ);
    defer io_mod.resetEnvironForTest();
    var store = try session_adapter.Store.openFromEnv(alloc);
    defer store.deinit(alloc);
    var model = "m".*;
    const seed: session_adapter.Seed = .{
        .preferences = .{ .model = &model, .effort = .auto, .fast_mode = false },
        .language = .literal("en"),
        .permission_state = .{},
    };

    var record: SessionRecord = .{};
    defer record.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const first = try session_adapter.Session.create(alloc, &store, "/w", .app, seed);
    try record.remember(alloc, first, "mcp_my_srv_echo", .{ .server = @constCast("my_srv"), .tool = @constCast("echo") });
    try first.commitTurn(.{ .assistant = .{ .user = .{ .text = @constCast("q") }, .assistant = @constCast("a") } }, .default());
    const first_id = try alloc.dupe(u8, first.id());
    defer alloc.free(first_id);

    const second = try session_adapter.Session.create(alloc, &store, "/w", .app, seed);
    try std.testing.expect(try record.lookup(alloc, arena, second, "mcp_my_srv_echo") == null);
    second.close();
    first.close();

    const resumed = try session_adapter.Session.resumeSession(alloc, &store, .{ .id = first_id }, "/w", .app);
    defer resumed.close();
    const identity = (try record.lookup(alloc, arena, resumed, "mcp_my_srv_echo")).?;
    try std.testing.expectEqualStrings("my_srv", identity.server);
    try std.testing.expectEqualStrings("echo", identity.tool);
    try std.testing.expect(try record.lookup(alloc, arena, resumed, "mcp_other_echo") == null);
}

pub fn parse(alloc: Allocator, bytes: []const u8) !Record {
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, bytes, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidToolIdentityRecord;
    var record: Record = .{};
    errdefer record.deinit(alloc);
    var it = parsed.value.object.iterator();
    while (it.next()) |field| {
        if (record.entries.count() >= max_entries) break;
        if (field.value_ptr.* != .object) return error.InvalidToolIdentityRecord;
        const object = field.value_ptr.object;
        const server = stringField(object, "server") orelse return error.InvalidToolIdentityRecord;
        const tool = stringField(object, "tool") orelse return error.InvalidToolIdentityRecord;
        const title: ?[]u8 = switch (object.get("title") orelse .null) {
            .null => null,
            .string => |text| if (catalog_state.usableDisplayTitle(text)) |usable| @constCast(usable) else null,
            else => return error.InvalidToolIdentityRecord,
        };
        try record.put(alloc, field.key_ptr.*, .{ .server = server, .tool = tool, .title = title });
    }
    return record;
}

fn stringField(object: std.json.ObjectMap, key: []const u8) ?[]u8 {
    const value = object.get(key) orelse return null;
    if (value != .string or value.string.len == 0) return null;
    return @constCast(value.string);
}

fn identityEql(a: Identity, b: Identity) bool {
    if (!std.mem.eql(u8, a.server, b.server) or !std.mem.eql(u8, a.tool, b.tool)) return false;
    const a_title = a.title orelse return b.title == null;
    const b_title = b.title orelse return false;
    return std.mem.eql(u8, a_title, b_title);
}

fn dupeIdentity(alloc: Allocator, identity: Identity) !Identity {
    const server = try alloc.dupe(u8, identity.server);
    errdefer alloc.free(server);
    const tool = try alloc.dupe(u8, identity.tool);
    errdefer alloc.free(tool);
    return .{
        .server = server,
        .tool = tool,
        .title = if (identity.title) |title| try alloc.dupe(u8, title) else null,
    };
}

test "tool identity record round-trips and skips unchanged names" {
    const alloc = std.testing.allocator;
    var record: Record = .{};
    defer record.deinit(alloc);
    try record.remember(alloc, .none, "mcp_mini_browser_navigate", .{
        .server = @constCast("mini"),
        .tool = @constCast("browser_navigate"),
        .title = @constCast("Navigate"),
    });
    try record.remember(alloc, .none, "mcp_mini_browser_read", .{
        .server = @constCast("mini"),
        .tool = @constCast("browser_read"),
    });
    try record.remember(alloc, .none, "mcp_mini_browser_read", .{
        .server = @constCast("mini"),
        .tool = @constCast("browser_read"),
    });
    try std.testing.expectEqual(@as(usize, 2), record.entries.count());

    const bytes = try record.serialize(alloc, "mcp_mini_browser_read", record.entries.get("mcp_mini_browser_read").?);
    defer alloc.free(bytes);
    var restored = try parse(alloc, bytes);
    defer restored.deinit(alloc);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const navigate = (try restored.lookup(arena_state.allocator(), "mcp_mini_browser_navigate")).?;
    try std.testing.expectEqualStrings("mini", navigate.server);
    try std.testing.expectEqualStrings("browser_navigate", navigate.tool);
    try std.testing.expectEqualStrings("Navigate", navigate.title.?);
    const read = (try restored.lookup(arena_state.allocator(), "mcp_mini_browser_read")).?;
    try std.testing.expectEqual(@as(?[]u8, null), read.title);
    try std.testing.expectEqual(@as(?Identity, null), try restored.lookup(arena_state.allocator(), "read_file"));
}

test "tool identity record rejects malformed entries and control-character titles" {
    const alloc = std.testing.allocator;
    try std.testing.expectError(error.InvalidToolIdentityRecord, parse(alloc, "[]"));
    try std.testing.expectError(error.InvalidToolIdentityRecord, parse(alloc, "{\"mcp_a_b\":{\"server\":\"a\"}}"));

    var record = try parse(alloc, "{\"mcp_a_b\":{\"server\":\"a\",\"tool\":\"b\",\"title\":\"bad\\u001btitle\"}}");
    defer record.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const identity = (try record.lookup(arena_state.allocator(), "mcp_a_b")).?;
    try std.testing.expectEqual(@as(?[]u8, null), identity.title);
}

test "a tool identity record keeps at most 1,024 names, and the names it has" {
    const alloc = std.testing.allocator;
    var record: Record = .{};
    defer record.deinit(alloc);
    var name_buf: [32]u8 = undefined;
    for (0..max_entries) |index| {
        const name = try std.mem.print(&name_buf, "mcp_s_tool_{d}", .{index});
        try record.remember(alloc, .none, name, .{ .server = @constCast("s"), .tool = @constCast("tool") });
    }
    try std.testing.expectEqual(max_entries, record.entries.count());
    try record.remember(alloc, .none, "mcp_s_one_more", .{ .server = @constCast("s"), .tool = @constCast("one_more") });
    try std.testing.expectEqual(max_entries, record.entries.count());
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    try std.testing.expect(try record.lookup(arena_state.allocator(), "mcp_s_one_more") == null);
    try record.remember(alloc, .none, "mcp_s_tool_0", .{ .server = @constCast("s"), .tool = @constCast("renamed") });
    try std.testing.expectEqualStrings("renamed", (try record.lookup(arena_state.allocator(), "mcp_s_tool_0")).?.tool);
}

test "tool identity record refuses names that would outgrow the stored record" {
    const alloc = std.testing.allocator;
    var record: Record = .{};
    defer record.deinit(alloc);
    const server_name = try alloc.alloc(u8, 4096);
    defer alloc.free(server_name);
    @memset(server_name, 's');

    var name_buf: [32]u8 = undefined;
    var accepted: usize = 0;
    const full = for (0..max_entries) |index| {
        const name = try std.mem.print(&name_buf, "mcp_s_tool_{d}", .{index});
        record.remember(alloc, .none, name, .{ .server = server_name, .tool = @constCast("tool") }) catch |err| {
            try std.testing.expectEqual(error.ToolIdentityRecordFull, err);
            break name;
        };
        accepted += 1;
    } else return error.TestExpectedFullRecord;

    try std.testing.expectEqual(accepted, record.entries.count());
    try std.testing.expect(!record.entries.contains(full));
    const bytes = try record.serialize(alloc, "mcp_s_tool_0", record.entries.get("mcp_s_tool_0").?);
    defer alloc.free(bytes);
    try std.testing.expect(bytes.len <= max_bytes);
}
