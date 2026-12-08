const std = @import("std");
const text_utils = @import("../shared/text_utils.zig");
const builtin = @import("builtin");
const debug_trace = @import("../shared/debug_trace.zig");
const host_target = @import("../hosts/target.zig");
const native_keychain = @import("../hosts/native_keychain.zig");
const io_mod = @import("../shared/io.zig");
const leased_lock = @import("../shared/leased_lock.zig");
const process_tree = @import("../execution/process_tree.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const oauth = @import("oauth.zig");
const oauth_session = @import("oauth_session.zig");
const oauth_transport = @import("oauth_transport.zig");
const secret = @import("secret.zig");
const session_presence = @import("session_presence.zig");
const subscription_session = @import("subscription_session.zig");

const Allocator = std.mem.Allocator;

pub const Source = enum {
    codex,
    grok,
    google,
    fx_login,
    mcp,

    fn files(self: Source) Files {
        return switch (self) {
            .codex => .{ .record = "chatgpt-revocations.json", .lock = "chatgpt-revocations.lock", .label = "Codex kept sign-outs" },
            .grok => .{ .record = "grok-revocations.json", .lock = "grok-revocations.lock", .label = "Grok kept sign-outs" },
            .google => .{ .record = "google-revocations.json", .lock = "google-revocations.lock", .label = "Google kept sign-outs" },
            .fx_login => .{ .record = "auth-revocations.json", .lock = "auth-revocations.lock", .label = "fx login kept sign-outs", .keychain_marker = "auth-revocations.keychain" },
            .mcp => .{ .record = "mcp-revocations.json", .lock = "mcp-revocations.lock", .label = "MCP kept sign-outs", .keychain_marker = "mcp-revocations.keychain" },
        };
    }
};

const Files = struct {
    record: []const u8,
    lock: []const u8,
    label: []const u8,
    keychain_marker: []const u8 = "",
};

pub const retry_later = "fx will try again later";

pub const max_age_ms: i64 = 30 * std.time.ms_per_day;
pub const max_entries: usize = 8;
pub const max_record_bytes: usize = 256 * 1024;
const max_field_bytes: usize = 4 * 1024;
const schema_version: i64 = 1;
const lock_wait_ms: i64 = native_keychain.keychain_call_ms + leased_lock.slack_ms;

pub const Tokens = struct {
    refresh_token: []const u8,
    access_token: []const u8 = "",
    issuer: []const u8 = "",
    client_id: []const u8 = "",
    token_type_hint: []const u8 = "",
    revocation_endpoint: []const u8 = "",
    client_secret: []const u8 = "",
    client_auth: []const u8 = "",
    server_url: []const u8 = "",

    fn valid(self: Tokens) bool {
        if (self.refresh_token.len == 0) return false;
        inline for (field_names) |name| {
            if (@field(self, name).len > max_field_bytes) return false;
        }
        return true;
    }
};

const field_names = .{ "refresh_token", "access_token", "issuer", "client_id", "token_type_hint", "revocation_endpoint", "client_secret", "client_auth", "server_url" };
const optional_field_names = .{ "access_token", "issuer", "client_id", "token_type_hint", "revocation_endpoint", "client_secret", "client_auth", "server_url" };

comptime {
    std.debug.assert(field_names.len == @typeInfo(Tokens).@"struct".field_names.len);
    std.debug.assert(optional_field_names.len + 1 == field_names.len);
}

pub const Lease = struct {
    pid: i64,
    until_ms: i64,

    fn mine(source: Source, now_ms: i64) Lease {
        return .{ .pid = processId(), .until_ms = now_ms +| sendBudgetMs(source) };
    }
};

fn sendBudgetMs(source: Source) i64 {
    const requests: i64 = if (source == .fx_login) 3 else 1;
    return requests * oauth_transport.default_request_timeout_ms + leased_lock.slack_ms;
}

fn processId() i64 {
    if (comptime host_target.is_wasm or builtin.target.os.tag == .windows) return 0;
    return std.c.getpid();
}

fn processAlive(alloc: Allocator, pid: i64) bool {
    if (comptime host_target.is_wasm or builtin.target.os.tag == .windows) return false;
    if (pid <= 0 or pid > std.math.maxInt(std.posix.pid_t)) return false;
    return process_tree.processIsAlive(alloc, @intCast(pid)) catch true;
}

const Entry = struct {
    saved_at_ms: i64,
    refresh_token: []u8 = &.{},
    access_token: []u8 = &.{},
    issuer: []u8 = &.{},
    client_id: []u8 = &.{},
    token_type_hint: []u8 = &.{},
    revocation_endpoint: []u8 = &.{},
    client_secret: []u8 = &.{},
    client_auth: []u8 = &.{},
    server_url: []u8 = &.{},
    lease: ?Lease = null,

    fn clone(self: Entry, alloc: Allocator) !Entry {
        var copy = try init(alloc, self.saved_at_ms, self.asTokens());
        copy.lease = self.lease;
        return copy;
    }

    fn beingSent(self: Entry, alloc: Allocator, now_ms: i64) bool {
        const lease = self.lease orelse return false;
        return lease.until_ms > now_ms and processAlive(alloc, lease.pid);
    }

    fn init(alloc: Allocator, saved_at_ms: i64, tokens: Tokens) !Entry {
        var entry: Entry = .{ .saved_at_ms = saved_at_ms };
        errdefer entry.deinit(alloc);
        inline for (field_names) |name| {
            const value = @field(tokens, name);
            if (value.len != 0) @field(entry, name) = try alloc.dupe(u8, value);
        }
        return entry;
    }

    fn deinit(self: *Entry, alloc: Allocator) void {
        inline for (field_names) |name| secret.zeroAndFree(alloc, @field(self, name));
        self.* = undefined;
    }

    fn asTokens(self: Entry) Tokens {
        var tokens: Tokens = .{ .refresh_token = self.refresh_token };
        inline for (optional_field_names) |name| @field(tokens, name) = @field(self, name);
        return tokens;
    }
};

const List = struct {
    entries: std.ArrayList(Entry) = .empty,
    dropped: u32 = 0,

    fn deinit(self: *List, alloc: Allocator) void {
        for (self.entries.items) |*entry| entry.deinit(alloc);
        self.entries.deinit(alloc);
        self.* = undefined;
    }

    fn find(self: List, refresh_token: []const u8) ?usize {
        for (self.entries.items, 0..) |entry, index| {
            if (std.mem.eql(u8, entry.refresh_token, refresh_token)) return index;
        }
        return null;
    }

    fn removeAt(self: *List, alloc: Allocator, index: usize) void {
        var removed = self.entries.orderedRemove(index);
        removed.deinit(alloc);
    }

    fn expire(self: *List, alloc: Allocator, source: Source, now_ms: i64) bool {
        var changed = false;
        var index: usize = 0;
        while (index < self.entries.items.len) {
            const entry = &self.entries.items[index];
            if (entry.saved_at_ms > now_ms) {
                entry.saved_at_ms = now_ms;
                changed = true;
            }
            const age_ms = now_ms -| entry.saved_at_ms;
            if (age_ms > max_age_ms) {
                debug_trace.logf("auth", "kept sign-out dropped reason=expired source={t} age_ms={d}", .{ source, age_ms });
                self.removeAt(alloc, index);
                changed = true;
                continue;
            }
            index += 1;
        }
        return changed;
    }

    fn add(self: *List, alloc: Allocator, source: Source, tokens: Tokens, now_ms: i64, lease: ?Lease) !void {
        if (self.find(tokens.refresh_token)) |index| {
            if (lease != null) self.entries.items[index].lease = lease;
            return;
        }
        var entry = try Entry.init(alloc, now_ms, tokens);
        errdefer entry.deinit(alloc);
        entry.lease = lease;
        try self.entries.append(alloc, entry);
        while (self.entries.items.len > max_entries) {
            debug_trace.logf("auth", "kept sign-out dropped reason=limit source={t} limit={d}", .{ source, max_entries });
            self.dropOldest(alloc);
        }
    }

    fn dropOldest(self: *List, alloc: Allocator) void {
        self.removeAt(alloc, 0);
        self.dropped +|= 1;
    }

    fn remove(self: *List, alloc: Allocator, refresh_token: []const u8) bool {
        const index = self.find(refresh_token) orelse return false;
        self.removeAt(alloc, index);
        return true;
    }
};

fn parse(alloc: Allocator, bytes: []const u8) !List {
    if (bytes.len > max_record_bytes) return error.InvalidKeptSignOuts;
    var wiping: secret.Wiping = .init(alloc);
    var parsed = std.json.parseFromSlice(std.json.Value, wiping.allocator(), bytes, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidKeptSignOuts,
    };
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidKeptSignOuts;
    const object = parsed.value.object;
    const version = object.get("version") orelse return error.InvalidKeptSignOuts;
    if (version != .integer or version.integer != schema_version) return error.InvalidKeptSignOuts;
    const entries = object.get("entries") orelse return error.InvalidKeptSignOuts;
    if (entries != .array) return error.InvalidKeptSignOuts;

    var list: List = .{};
    errdefer list.deinit(alloc);
    list.dropped = std.math.cast(u32, try integerField(object, "dropped")) orelse return error.InvalidKeptSignOuts;
    for (entries.array.items) |item| {
        if (item != .object) return error.InvalidKeptSignOuts;
        const saved_at = item.object.get("saved_at_ms") orelse return error.InvalidKeptSignOuts;
        if (saved_at != .integer) return error.InvalidKeptSignOuts;
        var tokens: Tokens = .{ .refresh_token = try field(item.object, "refresh_token", .required) };
        inline for (optional_field_names) |name| @field(tokens, name) = try field(item.object, name, .optional);
        if (!tokens.valid()) return error.InvalidKeptSignOuts;
        const pid = try integerField(item.object, "sender_pid");
        const until_ms = try integerField(item.object, "sending_until_ms");
        if (list.find(tokens.refresh_token) != null) continue;
        var entry = try Entry.init(alloc, saved_at.integer, tokens);
        errdefer entry.deinit(alloc);
        if (pid != 0) entry.lease = .{ .pid = pid, .until_ms = until_ms };
        try list.entries.append(alloc, entry);
    }
    while (list.entries.items.len > max_entries) list.dropOldest(alloc);
    return list;
}

fn integerField(object: std.json.ObjectMap, name: []const u8) !i64 {
    const value = object.get(name) orelse return 0;
    if (value != .integer) return error.InvalidKeptSignOuts;
    return value.integer;
}

fn field(object: std.json.ObjectMap, name: []const u8, presence: enum { required, optional }) ![]const u8 {
    const value = object.get(name) orelse return if (presence == .required) error.InvalidKeptSignOuts else "";
    if (value != .string) return error.InvalidKeptSignOuts;
    return value.string;
}

fn stringify(alloc: Allocator, list: List) ![]u8 {
    var wiping: secret.Wiping = .init(alloc);
    var out: std.Io.Writer.Allocating = .init(wiping.allocator());
    errdefer out.deinit();
    try out.writer.print("{{\"version\":{d},\"entries\":[", .{schema_version});
    for (list.entries.items, 0..) |entry, index| {
        if (index != 0) try out.writer.writeByte(',');
        try out.writer.print("{{\"saved_at_ms\":{d},\"refresh_token\":", .{entry.saved_at_ms});
        try text_utils.writeJsonCompact(entry.refresh_token, &out.writer);
        inline for (optional_field_names) |name| {
            const value = @field(entry, name);
            if (value.len != 0) {
                try out.writer.writeAll(",\"" ++ name ++ "\":");
                try text_utils.writeJsonCompact(value, &out.writer);
            }
        }
        if (entry.lease) |lease| {
            try out.writer.print(",\"sender_pid\":{d},\"sending_until_ms\":{d}", .{ lease.pid, lease.until_ms });
        }
        try out.writer.writeByte('}');
    }
    try out.writer.writeByte(']');
    if (list.dropped != 0) try out.writer.print(",\"dropped\":{d}", .{list.dropped});
    try out.writer.writeAll("}\n");
    return out.toOwnedSlice();
}

fn fittedText(alloc: Allocator, source: Source, list: *List) ![]u8 {
    while (true) {
        const text = try stringify(alloc, list.*);
        if (text.len <= max_record_bytes or list.entries.items.len <= 1) return text;
        secret.zeroAndFree(alloc, text);
        debug_trace.logf("auth", "kept sign-out dropped reason=size source={t} limit={d}", .{ source, max_record_bytes });
        list.dropOldest(alloc);
    }
}

const KeychainBackend = struct {
    context: ?*anyopaque = null,
    load_fn: *const fn (?*anyopaque, Allocator) anyerror!?[]u8,
    store_fn: *const fn (?*anyopaque, []const u8) anyerror!void,
    delete_fn: *const fn (?*anyopaque, Allocator) anyerror!void,
};

const native_keychain_backend: KeychainBackend = .{
    .load_fn = nativeKeychainLoad,
    .store_fn = nativeKeychainStore,
    .delete_fn = nativeKeychainDelete,
};

fn nativeKeychainLoad(_: ?*anyopaque, alloc: Allocator) anyerror!?[]u8 {
    return native_keychain.loadOAuthPendingRevocations(alloc) catch |err| switch (err) {
        error.KeychainItemNotFound => null,
        else => err,
    };
}

fn nativeKeychainStore(_: ?*anyopaque, value: []const u8) anyerror!void {
    return native_keychain.storeOAuthPendingRevocations(value);
}

fn nativeKeychainDelete(_: ?*anyopaque, alloc: Allocator) anyerror!void {
    _ = try native_keychain.deleteOAuthPendingRevocations(alloc);
}

const mcp_keychain_backend: KeychainBackend = .{
    .load_fn = mcpKeychainLoad,
    .store_fn = mcpKeychainStore,
    .delete_fn = mcpKeychainDelete,
};

fn mcpKeychainLoad(_: ?*anyopaque, alloc: Allocator) anyerror!?[]u8 {
    return native_keychain.loadMcpPendingRevocations(alloc) catch |err| switch (err) {
        error.KeychainItemNotFound => null,
        else => err,
    };
}

fn mcpKeychainStore(_: ?*anyopaque, value: []const u8) anyerror!void {
    return native_keychain.storeMcpPendingRevocations(value);
}

fn mcpKeychainDelete(_: ?*anyopaque, alloc: Allocator) anyerror!void {
    _ = try native_keychain.deleteMcpPendingRevocations(alloc);
}

const Open = enum { existing, create };

pub const Place = struct {
    source: Source,
    keychain: ?KeychainBackend = null,
    home: ?[]const u8 = null,
    parent: ?std.Io.Dir = null,

    pub fn of(source: Source) Place {
        if (comptime host_target.is_wasm) return .{ .source = source };
        const in_keychain = source == .fx_login and oauth_session.storesInKeychain();
        return .{ .source = source, .keychain = if (in_keychain) native_keychain_backend else null };
    }

    fn openProfile(self: Place, open: Open) !?io_mod.VerifiedDir {
        if (comptime host_target.is_wasm) return null;
        var opened: ?std.Io.Dir = null;
        defer if (opened) |dir| dir.close(io_mod.getIo());
        const parent = self.parent orelse blk: {
            const home = self.home orelse io_mod.homeDir() orelse return null;
            opened = std.Io.Dir.openDirAbsolute(io_mod.getIo(), profile_paths.rootParent(home), .{ .iterate = true }) catch |err| switch (err) {
                error.FileNotFound => return null,
                else => return err,
            };
            break :blk opened.?;
        };
        if (open == .create) return try io_mod.openOrCreateVerifiedPrivateDirFromDir(parent, profile_paths.rootName());
        var verified_parent: io_mod.VerifiedDir = .{ .dir = parent };
        return subscription_session.openExistingPrivateFxDir(&verified_parent) catch |err| switch (err) {
            error.FileNotFound => null,
            else => err,
        };
    }

    fn recordExists(self: Place) !bool {
        var fx_dir = (try self.openProfile(.existing)) orelse return false;
        defer fx_dir.close();
        const files = self.source.files();
        const name = if (self.keychain != null) files.keychain_marker else files.record;
        var current = (try session_presence.openCurrent(fx_dir.dir, name)) orelse return false;
        current.file.close(io_mod.getIo());
        return true;
    }
};

const Mutation = struct {
    place: Place,
    fx_dir: io_mod.VerifiedDir,
    lock: io_mod.TimedAdvisoryLock,
    stamp_ms: i64,
    dropped_unreadable: bool = false,

    fn begin(place: Place, open: Open) !?Mutation {
        var fx_dir = (try place.openProfile(open)) orelse return null;
        errdefer fx_dir.close();
        const files = place.source.files();
        const taken = try leased_lock.acquire(&fx_dir, files.lock, io_mod.awakeMilliTimestamp(), lock_wait_ms, .{}, "auth", files.label);
        return .{ .place = place, .fx_dir = fx_dir, .lock = taken.lock, .stamp_ms = taken.stamp_ms };
    }

    fn deinit(self: *Mutation) void {
        self.lock.release();
        self.fx_dir.close();
        self.* = undefined;
    }

    fn restamp(self: *Mutation) void {
        self.stamp_ms = leased_lock.restamp(self.lock.file, "auth", self.place.source.files().label);
    }

    fn load(self: *Mutation, alloc: Allocator) !List {
        const bytes = (self.readRecord(alloc) catch |err| switch (err) {
            error.InsecureKeptSignOuts, error.StreamTooLong => return self.dropUnreadable(err),
            else => return err,
        }) orelse return .{};
        defer secret.zeroAndFree(alloc, bytes);
        return parse(alloc, bytes) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return self.dropUnreadable(err),
        };
    }

    fn dropUnreadable(self: *Mutation, err: anyerror) List {
        debug_trace.logf("auth", "kept sign-outs dropped reason=unreadable source={t} err={s}", .{ self.place.source, @errorName(err) });
        self.dropped_unreadable = true;
        return .{ .dropped = 1 };
    }

    fn readRecord(self: *Mutation, alloc: Allocator) !?[]u8 {
        if (self.place.keychain) |keychain| {
            self.restamp();
            return keychain.load_fn(keychain.context, alloc);
        }
        var current = (try session_presence.openCurrent(self.fx_dir.dir, self.place.source.files().record)) orelse return null;
        defer current.file.close(io_mod.getIo());
        const stat = current.stat;
        if (stat.kind != .file or stat.nlink != 1 or stat.permissions.toMode() & 0o077 != 0) return error.InsecureKeptSignOuts;
        var wiping: secret.Wiping = .init(alloc);
        return try io_mod.readFileToEnd(wiping.allocator(), &current.file, max_record_bytes + 1);
    }

    fn save(self: *Mutation, alloc: Allocator, list: *List) !void {
        if (list.entries.items.len == 0 and list.dropped == 0) return self.clear(alloc);
        const text = try fittedText(alloc, self.place.source, list);
        defer secret.zeroAndFree(alloc, text);
        if (self.place.keychain) |keychain| {
            self.restamp();
            try keychain.store_fn(keychain.context, text);
            try io_mod.durableReplaceVerified(alloc, &self.fx_dir, self.place.source.files().keychain_marker, "1\n");
            return;
        }
        try io_mod.durableReplaceVerified(alloc, &self.fx_dir, self.place.source.files().record, text);
    }

    fn clear(self: *Mutation, alloc: Allocator) !void {
        if (self.place.keychain) |keychain| {
            self.restamp();
            try keychain.delete_fn(keychain.context, alloc);
            return self.deleteFile(self.place.source.files().keychain_marker);
        }
        try self.deleteFile(self.place.source.files().record);
    }

    fn deleteFile(self: *Mutation, name: []const u8) !void {
        self.fx_dir.dir.deleteFile(io_mod.getIo(), name) catch |err| switch (err) {
            error.FileNotFound => return,
            else => return err,
        };
        const durable: io_mod.DurableOps = .{};
        durable.sync_dir(durable.ctx, self.fx_dir.dir) catch |err| {
            debug_trace.logf("auth", "kept sign-outs removal not durable source={t} err={s}", .{ self.place.source, @errorName(err) });
        };
    }
};

pub fn mcpPlace(home: []const u8, keychain: bool) Place {
    if (comptime host_target.is_wasm) return .{ .source = .mcp, .home = home };
    return .{ .source = .mcp, .home = home, .keychain = if (keychain) mcp_keychain_backend else null };
}

pub fn mcpMayHaveKept(home: []const u8) bool {
    for ([_]bool{ false, true }) |keychain| {
        const exists = mcpPlace(home, keychain).recordExists() catch |err| blk: {
            debug_trace.logf("auth", "kept sign-outs not looked for source=mcp err={s}", .{@errorName(err)});
            break :blk false;
        };
        if (exists) return true;
    }
    return false;
}

pub fn keep(alloc: Allocator, source: Source, tokens: Tokens) ?Lease {
    return keepIn(alloc, .of(source), tokens);
}

pub fn keepUnleased(alloc: Allocator, source: Source, tokens: Tokens) bool {
    const place: Place = .of(source);
    keepAt(alloc, place, tokens, io_mod.milliTimestamp(), null) catch |err| {
        debug_trace.logf("auth", "sign-out not kept source={t} err={s}", .{ place.source, @errorName(err) });
        return false;
    };
    return true;
}

pub fn keepIn(alloc: Allocator, place: Place, tokens: Tokens) ?Lease {
    const now_ms = io_mod.milliTimestamp();
    const lease: Lease = .mine(place.source, now_ms);
    keepAt(alloc, place, tokens, now_ms, lease) catch |err| {
        debug_trace.logf("auth", "sign-out not kept source={t} err={s}", .{ place.source, @errorName(err) });
        return null;
    };
    return lease;
}

pub fn release(alloc: Allocator, source: Source, refresh_token: []const u8, lease: Lease) void {
    releaseIn(alloc, .of(source), refresh_token, lease);
}

pub fn releaseIn(alloc: Allocator, place: Place, refresh_token: []const u8, lease: Lease) void {
    releaseLease(alloc, place, lease, .{ .refresh_token = refresh_token });
}

fn keepAt(alloc: Allocator, place: Place, tokens: Tokens, now_ms: i64, lease: ?Lease) !void {
    if (!tokens.valid()) return error.InvalidKeptSignOut;
    var mutation = (try Mutation.begin(place, .create)) orelse return error.KeptSignOutsUnavailable;
    defer mutation.deinit();
    var list = try mutation.load(alloc);
    defer list.deinit(alloc);
    _ = list.expire(alloc, place.source, now_ms);
    try list.add(alloc, place.source, tokens, now_ms, lease);
    try mutation.save(alloc, &list);
}

pub fn forget(alloc: Allocator, source: Source, refresh_token: []const u8) void {
    forgetIn(alloc, .of(source), refresh_token);
}

pub fn forgetIn(alloc: Allocator, place: Place, refresh_token: []const u8) void {
    forgetAt(alloc, place, refresh_token) catch |err| {
        debug_trace.logf("auth", "kept sign-out not forgotten source={t} err={s}", .{ place.source, @errorName(err) });
    };
}

pub fn restoreDropped(alloc: Allocator, source: Source, count: u32) void {
    restoreDroppedIn(alloc, .of(source), count);
}

pub fn restoreDroppedIn(alloc: Allocator, place: Place, count: u32) void {
    if (count == 0) return;
    restoreDroppedAt(alloc, place, count) catch |err| {
        debug_trace.logf("auth", "dropped kept sign-outs not put back source={t} count={d} err={s}", .{ place.source, count, @errorName(err) });
    };
}

fn restoreDroppedAt(alloc: Allocator, place: Place, count: u32) !void {
    var mutation = (try Mutation.begin(place, .create)) orelse return error.KeptSignOutsUnavailable;
    defer mutation.deinit();
    var list = try mutation.load(alloc);
    defer list.deinit(alloc);
    list.dropped +|= count;
    try mutation.save(alloc, &list);
}

fn forgetAt(alloc: Allocator, place: Place, refresh_token: []const u8) !void {
    var mutation = (try Mutation.begin(place, .existing)) orelse return;
    defer mutation.deinit();
    var list = try mutation.load(alloc);
    defer list.deinit(alloc);
    if (!list.remove(alloc, refresh_token) and !mutation.dropped_unreadable) return;
    try mutation.save(alloc, &list);
}

pub fn retryable(err: anyerror) bool {
    return switch (err) {
        error.RevocationEndpointMissing,
        error.InvalidE2EOAuthEndpoint,
        error.InvalidE2EOAuthIssuer,
        error.KeptSignOutUnusable,
        => false,
        else => true,
    };
}

pub const Revoker = struct {
    context: *const anyopaque,
    run: *const fn (context: *const anyopaque, alloc: Allocator, tokens: Tokens) anyerror!void,
};

pub const RetryOutcome = struct {
    revoked: usize = 0,
    failed: bool = false,
    dropped: u32 = 0,
};

pub const DroppedNotice = struct {
    count: u32,
    provider: []const u8 = "",

    pub fn format(self: DroppedNotice, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try writer.print("{d} earlier ", .{self.count});
        if (self.provider.len != 0) try writer.print("{s} ", .{self.provider});
        try writer.writeAll(if (self.count == 1)
            "sign-out was dropped before fx could revoke it; it may stay active until it expires."
        else
            "sign-outs were dropped before fx could revoke them; they may stay active until they expire.");
    }
};

pub fn retry(alloc: Allocator, source: Source, revoker: Revoker, before: ?oauth.BeforeRevocation) RetryOutcome {
    return retryIn(alloc, .of(source), revoker, before);
}

pub fn retryIn(alloc: Allocator, place: Place, revoker: Revoker, before: ?oauth.BeforeRevocation) RetryOutcome {
    return retryAt(alloc, place, io_mod.milliTimestamp(), revoker, before) catch |err| {
        debug_trace.logf("auth", "kept sign-outs not retried source={t} err={s}", .{ place.source, @errorName(err) });
        return .{ .failed = true };
    };
}

fn retryAt(alloc: Allocator, place: Place, now_ms: i64, revoker: Revoker, before: ?oauth.BeforeRevocation) !RetryOutcome {
    if (!try place.recordExists()) return .{};
    const lease: Lease = .mine(place.source, now_ms);
    var kept = blk: {
        var mutation = (try Mutation.begin(place, .existing)) orelse return .{};
        defer mutation.deinit();
        var list = try mutation.load(alloc);
        defer list.deinit(alloc);
        var changed = list.expire(alloc, place.source, now_ms);
        var claimed: List = .{};
        errdefer claimed.deinit(alloc);
        for (list.entries.items) |*entry| {
            if (entry.beingSent(alloc, now_ms)) continue;
            entry.lease = lease;
            try claimed.entries.append(alloc, try entry.clone(alloc));
            changed = true;
        }
        claimed.dropped = list.dropped;
        list.dropped = 0;
        if (changed or claimed.dropped != 0) try mutation.save(alloc, &list);
        break :blk claimed;
    };
    defer kept.deinit(alloc);

    var outcome: RetryOutcome = .{ .dropped = kept.dropped };
    if (kept.entries.items.len == 0) return outcome;
    if (before) |notice| notice.run(notice.context);
    var failed_servers: std.ArrayList([]const u8) = .empty;
    defer failed_servers.deinit(alloc);
    for (kept.entries.items) |entry| {
        const skipped = for (failed_servers.items) |url| {
            if (std.mem.eql(u8, url, entry.server_url)) break true;
        } else false;
        if (skipped) continue;
        revoker.run(revoker.context, alloc, entry.asTokens()) catch |err| switch (retryable(err)) {
            false => {
                debug_trace.logf("auth", "kept sign-out dropped reason=unusable source={t} err={s}", .{ place.source, @errorName(err) });
                forgetAt(alloc, place, entry.refresh_token) catch |forget_err| {
                    debug_trace.logf("auth", "kept sign-out not forgotten source={t} err={s}", .{ place.source, @errorName(forget_err) });
                };
                continue;
            },
            true => {
                debug_trace.logf("auth", "kept sign-out retry failed source={t} err={s}; it and its server's later ones stay kept", .{ place.source, @errorName(err) });
                outcome.failed = true;
                releaseLease(alloc, place, lease, .{ .server_url = entry.server_url });
                failed_servers.append(alloc, entry.server_url) catch |append_err| {
                    debug_trace.logf("auth", "kept sign-outs retry stopped source={t} err={s}; the rest stay kept", .{ place.source, @errorName(append_err) });
                    return outcome;
                };
                continue;
            },
        };
        outcome.revoked += 1;
        forgetAt(alloc, place, entry.refresh_token) catch |err| {
            debug_trace.logf("auth", "kept sign-out not forgotten source={t} err={s}", .{ place.source, @errorName(err) });
        };
    }
    return outcome;
}

const Released = union(enum) {
    server_url: []const u8,
    refresh_token: []const u8,

    fn has(self: Released, entry: Entry) bool {
        return switch (self) {
            .server_url => |url| std.mem.eql(u8, entry.server_url, url),
            .refresh_token => |token| std.mem.eql(u8, entry.refresh_token, token),
        };
    }
};

fn releaseLease(alloc: Allocator, place: Place, lease: Lease, released: Released) void {
    releaseLeaseAt(alloc, place, lease, released) catch |err| {
        debug_trace.logf("auth", "kept sign-out lease not given back source={t} err={s}; it ends at its time", .{ place.source, @errorName(err) });
    };
}

fn releaseLeaseAt(alloc: Allocator, place: Place, lease: Lease, released: Released) !void {
    var mutation = (try Mutation.begin(place, .existing)) orelse return;
    defer mutation.deinit();
    var list = try mutation.load(alloc);
    defer list.deinit(alloc);
    var changed = false;
    for (list.entries.items) |*entry| {
        const held = entry.lease orelse continue;
        if (!std.meta.eql(held, lease)) continue;
        if (!released.has(entry.*)) continue;
        entry.lease = null;
        changed = true;
    }
    if (!changed and !mutation.dropped_unreadable) return;
    try mutation.save(alloc, &list);
}

const testing = std.testing;
const keychain_marker = Source.fx_login.files().keychain_marker;

fn keptTokens(alloc: Allocator, place: Place) ![][]u8 {
    var mutation = (try Mutation.begin(place, .existing)) orelse return &.{};
    defer mutation.deinit();
    var list = try mutation.load(alloc);
    defer list.deinit(alloc);
    const out = try alloc.alloc([]u8, list.entries.items.len);
    for (list.entries.items, 0..) |entry, index| out[index] = try alloc.dupe(u8, entry.refresh_token);
    return out;
}

fn freeTokens(alloc: Allocator, tokens: [][]u8) void {
    for (tokens) |token| alloc.free(token);
    alloc.free(tokens);
}

pub fn expectKept(place: Place, expected: []const []const u8) !void {
    const alloc = testing.allocator;
    const kept = try keptTokens(alloc, place);
    defer freeTokens(alloc, kept);
    try testing.expectEqual(expected.len, kept.len);
    for (expected, kept) |want, got| try testing.expectEqualStrings(want, got);
}

const FakeRevoker = struct {
    refuse: []const []const u8 = &.{},
    unusable: []const []const u8 = &.{},
    sent: std.ArrayList([]u8) = .empty,
    during: ?*const fn (*FakeRevoker) anyerror!void = null,
    place: ?Place = null,

    fn revoker(self: *FakeRevoker) Revoker {
        return .{ .context = self, .run = run };
    }

    fn deinit(self: *FakeRevoker) void {
        for (self.sent.items) |token| testing.allocator.free(token);
        self.sent.deinit(testing.allocator);
    }

    fn run(context: *const anyopaque, alloc: Allocator, tokens: Tokens) anyerror!void {
        _ = alloc;
        const self: *FakeRevoker = @ptrCast(@alignCast(@constCast(context)));
        try self.sent.append(testing.allocator, try testing.allocator.dupe(u8, tokens.refresh_token));
        if (self.during) |during| {
            self.during = null;
            try during(self);
        }
        for (self.unusable) |token| if (std.mem.eql(u8, token, tokens.refresh_token)) return error.KeptSignOutUnusable;
        for (self.refuse) |token| if (std.mem.eql(u8, token, tokens.refresh_token)) return error.RevocationRefused;
    }
};

const MemoryKeychain = struct {
    value: ?[]u8 = null,
    loads: usize = 0,
    fail_store: bool = false,

    fn backend(self: *MemoryKeychain) KeychainBackend {
        return .{ .context = self, .load_fn = load, .store_fn = store, .delete_fn = delete };
    }

    fn deinit(self: *MemoryKeychain) void {
        if (self.value) |value| testing.allocator.free(value);
    }

    fn load(context: ?*anyopaque, alloc: Allocator) anyerror!?[]u8 {
        const self: *MemoryKeychain = @ptrCast(@alignCast(context.?));
        self.loads += 1;
        const value = self.value orelse return null;
        return try alloc.dupe(u8, value);
    }

    fn store(context: ?*anyopaque, value: []const u8) anyerror!void {
        const self: *MemoryKeychain = @ptrCast(@alignCast(context.?));
        if (self.fail_store) return error.KeychainWriteFailed;
        if (self.value) |old| testing.allocator.free(old);
        self.value = try testing.allocator.dupe(u8, value);
    }

    fn delete(context: ?*anyopaque, alloc: Allocator) anyerror!void {
        _ = alloc;
        const self: *MemoryKeychain = @ptrCast(@alignCast(context.?));
        if (self.value) |old| testing.allocator.free(old);
        self.value = null;
    }
};
