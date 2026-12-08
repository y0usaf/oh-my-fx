const std = @import("std");
const text_utils = @import("../shared/text_utils.zig");
const builtin = @import("builtin");
const debug_trace = @import("../shared/debug_trace.zig");
const host_contract = @import("../hosts/host.zig");
const host_target = @import("../hosts/target.zig");
const native_keychain = @import("../hosts/native_keychain.zig");
const io_mod = @import("../shared/io.zig");
const leased_lock = @import("../shared/leased_lock.zig");
const oauth_transport = @import("oauth_transport.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const js_host_auth = @import("js_host_auth.zig");
const secret = @import("secret.zig");
const session_presence = @import("session_presence.zig");
const sign_in_trace = @import("sign_in_trace.zig");
const types = @import("../shared/types.zig");
const url_authority = @import("../shared/url_authority.zig");

const Allocator = std.mem.Allocator;

pub const issuer = "https://vercel.com";
pub const client_id_env = "FX_OAUTH_CLIENT_ID";
pub const default_client_id = "cl_zzh5hiOZbwJ9bfqEcYqPIJv3TaPaEYL0";
const e2e_issuer_url_env = "FX_TEST_OAUTH_ISSUER_URL";
pub const auth_file_name = profile_paths.auth_file_name;
pub const kept_team_file_name = "vercel-team.json";
const max_kept_team_file_bytes = 1024;

pub fn hasKeepableTeam(team_id: ?[]const u8, team_slug: ?[]const u8) bool {
    return keepableTeamValue(team_id) != null or keepableTeamValue(team_slug) != null;
}

fn keepableTeamValue(value: ?[]const u8) ?[]const u8 {
    const team = value orelse return null;
    return if (types.validGatewayTeam(team)) team else null;
}
const schema_version: i64 = 1;
const max_auth_file_bytes: usize = 64 * 1024;
const expiry_skew_ms: i64 = 60 * 1000;
const mutation_lock_file_name = "auth.lock";
const mutation_step_ms: i64 = @max(native_keychain.keychain_call_ms, oauth_transport.default_request_timeout_ms);
const mutation_lock_wait_ms: i64 = mutation_step_ms + leased_lock.slack_ms;
const e2e_lock_contention_file_name = "auth-lock-contention";

const StorageBackend = enum {
    profile_file,
    macos_keychain,
};

const FileState = enum { absent, valid, unusable };
const KeychainState = enum { absent, valid, invalid, unavailable };
const Resolution = enum {
    missing,
    file_migrate,
    file_defer_migration,
    keychain,
    storage_error,
};

const Authority = enum { unresolved, missing, profile_file, keychain };

const KeychainError = Allocator.Error || native_keychain.Error;

const KeychainBackend = struct {
    context: ?*anyopaque = null,
    load_fn: *const fn (?*anyopaque, Allocator) KeychainError!?[]u8,
    store_fn: *const fn (?*anyopaque, []const u8) KeychainError!void,
    delete_fn: *const fn (?*anyopaque, Allocator) KeychainError!bool,
    presence_fn: *const fn (?*anyopaque) native_keychain.Error!host_contract.SecretStorePresence,

    fn load(self: KeychainBackend, alloc: Allocator) KeychainError!?[]u8 {
        return self.load_fn(self.context, alloc);
    }

    fn store(self: KeychainBackend, value: []const u8) KeychainError!void {
        return self.store_fn(self.context, value);
    }

    fn delete(self: KeychainBackend, alloc: Allocator) KeychainError!bool {
        return self.delete_fn(self.context, alloc);
    }

    fn presence(self: KeychainBackend) native_keychain.Error!host_contract.SecretStorePresence {
        return self.presence_fn(self.context);
    }
};

const native_keychain_backend: KeychainBackend = .{
    .load_fn = nativeKeychainLoad,
    .store_fn = nativeKeychainStore,
    .delete_fn = nativeKeychainDelete,
    .presence_fn = nativeKeychainPresence,
};

fn nativeKeychainPresence(_: ?*anyopaque) native_keychain.Error!host_contract.SecretStorePresence {
    return native_keychain.oauthSessionPresence();
}

fn nativeKeychainLoad(_: ?*anyopaque, alloc: Allocator) KeychainError!?[]u8 {
    return native_keychain.loadOAuthSession(alloc);
}

fn nativeKeychainStore(_: ?*anyopaque, value: []const u8) KeychainError!void {
    return native_keychain.storeOAuthSession(value);
}

fn nativeKeychainDelete(_: ?*anyopaque, alloc: Allocator) KeychainError!bool {
    return native_keychain.deleteOAuthSession(alloc);
}

fn selectStorageBackend(os_tag: std.Target.Os.Tag, keychain_disabled: bool) StorageBackend {
    if (os_tag == .macos and !keychain_disabled) return .macos_keychain;
    return .profile_file;
}

pub fn storesInKeychain() bool {
    return storageBackend() == .macos_keychain;
}

var test_keychain: ?KeychainBackend = null;

fn storageBackend() StorageBackend {
    if (comptime builtin.is_test) return if (test_keychain != null) .macos_keychain else .profile_file;
    return selectStorageBackend(builtin.target.os.tag, native_keychain.isDisabled());
}

fn keychainBackend() KeychainBackend {
    if (comptime builtin.is_test) {
        if (test_keychain) |fake| return fake;
    }
    return native_keychain_backend;
}

fn keychainPresence() native_keychain.Error!host_contract.SecretStorePresence {
    if (comptime builtin.is_test) {
        if (test_keychain) |fake| return fake.presence();
    }
    return native_keychain.oauthSessionPresence();
}

pub fn presence() host_contract.SecretStorePresence {
    const file_presence = session_presence.profileFile(
        auth_file_name,
        max_auth_file_bytes,
    );
    if (storageBackend() == .profile_file or file_presence == .present) {
        return file_presence;
    }
    const keychain_presence = keychainPresence() catch
        return .unavailable;
    if (keychain_presence == .present) return .present;
    if (file_presence == .missing and keychain_presence == .missing) {
        return .missing;
    }
    return .unavailable;
}

pub fn requireSignInStorage() error{CredentialStorageUnavailable}!void {
    if (comptime host_target.is_wasm) return;
    const file_exists = try session_presence.requireWritableProfileFile(auth_file_name, mutation_lock_file_name);
    try requireSignInDestination(storageBackend(), file_exists, keychainBackend());
}

fn requireSignInDestination(backend: StorageBackend, file_exists: bool, keychain: KeychainBackend) error{CredentialStorageUnavailable}!void {
    if (backend == .profile_file or file_exists) return;
    const available = keychain.presence() catch return error.CredentialStorageUnavailable;
    if (available == .unavailable) return error.CredentialStorageUnavailable;
}

fn selectResolution(file: FileState, keychain: KeychainState) Resolution {
    return switch (file) {
        .valid => if (keychain == .unavailable) .file_defer_migration else .file_migrate,
        .absent => switch (keychain) {
            .absent => .missing,
            .valid => .keychain,
            .invalid, .unavailable => .storage_error,
        },
        .unusable => switch (keychain) {
            .valid => .keychain,
            .absent, .invalid, .unavailable => .storage_error,
        },
    };
}

pub fn refresh_deadline_ms(expires_at_ms: i64) i64 {
    return expires_at_ms -| expiry_skew_ms;
}

const MutationLockProbe = struct {
    fx_dir: std.Io.Dir,
    signaled: bool = false,

    fn tryLock(raw_ctx: ?*anyopaque, file: std.Io.File) anyerror!bool {
        const locked = try file.tryLock(io_mod.getIo(), .exclusive);
        const self: *MutationLockProbe = @ptrCast(@alignCast(raw_ctx.?));
        if (!locked and !self.signaled) {
            signalE2ELockContention(self.fx_dir);
            self.signaled = true;
        }
        return locked;
    }
};

fn signalE2ELockContention(fx_dir: std.Io.Dir) void {
    const enabled = io_mod.getenv("FX_TEST_AUTH_LOCK_CONTENTION") orelse return;
    if (!std.mem.eql(u8, enabled, "1")) return;
    var file = fx_dir.createFile(io_mod.getIo(), e2e_lock_contention_file_name, .{
        .truncate = true,
        .permissions = std.Io.File.Permissions.fromMode(0o600),
    }) catch return;
    defer file.close(io_mod.getIo());
    file.writeStreamingAll(io_mod.getIo(), "contended\n") catch {};
}

const DeleteOutcome = enum {
    deleted,
    missing,
    deleted_not_durable,
};

pub const DeleteResult = struct {
    session_deleted: bool = false,
    local_cleanup_failed: bool = false,
};

pub const Session = struct {
    issuer: []u8,
    client_id: []u8,
    access_token: []u8,
    refresh_token: []u8,
    expires_at_ms: i64,
    scope: []u8,
    token_type: []u8,
    team_slug: ?[]u8 = null,
    team_id: ?[]u8 = null,

    pub fn deinit(self: *Session, alloc: Allocator) void {
        alloc.free(self.issuer);
        alloc.free(self.client_id);
        secret.zeroAndFree(alloc, self.access_token);
        secret.zeroAndFree(alloc, self.refresh_token);
        alloc.free(self.scope);
        alloc.free(self.token_type);
        if (self.team_slug) |value| alloc.free(value);
        if (self.team_id) |value| alloc.free(value);
        self.* = undefined;
    }

    pub fn expired(self: Session, now_ms: i64) bool {
        return refresh_deadline_ms(self.expires_at_ms) <= now_ms;
    }
};

const FileObservation = union(enum) {
    absent,
    valid: Session,
    unusable,

    fn state(self: FileObservation) FileState {
        return switch (self) {
            .absent => .absent,
            .valid => .valid,
            .unusable => .unusable,
        };
    }

    fn takeSession(self: *FileObservation) ?Session {
        return switch (self.*) {
            .valid => |session| blk: {
                self.* = .absent;
                break :blk session;
            },
            else => null,
        };
    }

    fn deinit(self: *FileObservation, alloc: Allocator) void {
        switch (self.*) {
            .valid => |*session| session.deinit(alloc),
            else => {},
        }
        self.* = .absent;
    }
};

const KeychainObservation = union(enum) {
    absent,
    valid: Session,
    invalid,
    unavailable: KeychainError,

    fn state(self: KeychainObservation) KeychainState {
        return switch (self) {
            .absent => .absent,
            .valid => .valid,
            .invalid => .invalid,
            .unavailable => .unavailable,
        };
    }

    fn takeSession(self: *KeychainObservation) ?Session {
        return switch (self.*) {
            .valid => |session| blk: {
                self.* = .absent;
                break :blk session;
            },
            else => null,
        };
    }

    fn storageError(self: KeychainObservation) (KeychainError || error{
        InvalidOAuthKeychainSession,
        InvalidOAuthStorageState,
    }) {
        return switch (self) {
            .invalid => error.InvalidOAuthKeychainSession,
            .unavailable => |err| err,
            else => error.InvalidOAuthStorageState,
        };
    }

    fn deinit(self: *KeychainObservation, alloc: Allocator) void {
        switch (self.*) {
            .valid => |*session| session.deinit(alloc),
            else => {},
        }
        self.* = .absent;
    }
};

fn observeAuthFile(alloc: Allocator, fx_dir: *std.Io.Dir) !FileObservation {
    var current = (session_presence.openCurrent(fx_dir.*, auth_file_name) catch |err| {
        debug_trace.logf("auth", "session load failed source=file step=open err={t}", .{err});
        return .unusable;
    }) orelse return .absent;
    defer current.file.close(io_mod.getIo());
    var file = current.file;

    const stat = current.stat;
    if (stat.kind != .file or stat.nlink != 1 or stat.permissions.toMode() & 0o077 != 0) {
        debug_trace.logf("auth", "session load failed source=file step=permissions err=InsecureAuthFile", .{});
        return .unusable;
    }

    var wiping: secret.Wiping = .init(alloc);
    const bytes = io_mod.readFileToEnd(wiping.allocator(), &file, max_auth_file_bytes) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => {
            debug_trace.logf("auth", "session load failed source=file step=read err={t}", .{err});
            return .unusable;
        },
    };
    defer secret.zeroAndFree(alloc, bytes);
    const session = parse(alloc, bytes) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => {
            debug_trace.logf("auth", "session load failed source=file step=parse err={t}", .{err});
            return .unusable;
        },
    };
    return .{ .valid = session };
}

fn observeKeychain(alloc: Allocator, keychain: KeychainBackend) !KeychainObservation {
    const maybe_bytes = keychain.load(alloc) catch |err| switch (err) {
        error.OutOfMemory => return err,
        error.KeychainItemNotFound => return .absent,
        else => return .{ .unavailable = err },
    };
    const bytes = maybe_bytes orelse return .absent;
    defer secret.zeroAndFree(alloc, bytes);
    if (bytes.len > max_auth_file_bytes) return .invalid;
    const session = parse(alloc, bytes) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return .invalid,
    };
    return .{ .valid = session };
}

fn publishAndVerifyKeychain(alloc: Allocator, keychain: KeychainBackend, session: Session) !void {
    const bytes = try stringify(alloc, session);
    defer secret.zeroAndFree(alloc, bytes);
    try keychain.store(bytes);
    const persisted = keychain.load(alloc) catch |err| switch (err) {
        error.KeychainItemNotFound => return error.OAuthSessionKeychainWriteMismatch,
        else => return err,
    } orelse return error.OAuthSessionKeychainWriteMismatch;
    defer secret.zeroAndFree(alloc, persisted);
    if (!std.mem.eql(u8, bytes, persisted)) return error.OAuthSessionKeychainWriteMismatch;
}

fn authFileExists(fx_dir: *std.Io.Dir) !bool {
    _ = fx_dir.statFile(io_mod.getIo(), auth_file_name, .{}) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    return true;
}

pub const Mutation = if (host_target.is_wasm) HostMutation else NativeMutation;

const NativeMutation = struct {
    fx_dir: io_mod.VerifiedDir,
    lock: io_mod.TimedAdvisoryLock,
    stamp_ms: i64,
    backend: StorageBackend,
    keychain: KeychainBackend,
    authority: Authority = .unresolved,

    pub fn requireWritable(self: *Mutation) error{CredentialStorageUnavailable}!void {
        if (self.backend == .profile_file or self.authority == .profile_file) {
            _ = try session_presence.requireWritableInDir(self.fx_dir.dir, auth_file_name);
        }
    }

    pub fn restamp(self: *NativeMutation) void {
        self.stamp_ms = leased_lock.restamp(self.lock.file, "auth", "fx login");
    }

    fn stamped(self: *NativeMutation) KeychainBackend {
        return .{
            .context = self,
            .load_fn = stampedLoad,
            .store_fn = stampedStore,
            .delete_fn = stampedDelete,
            .presence_fn = stampedPresence,
        };
    }

    fn stampedLoad(context: ?*anyopaque, alloc: Allocator) KeychainError!?[]u8 {
        const self: *NativeMutation = @ptrCast(@alignCast(context.?));
        self.restamp();
        return self.keychain.load(alloc);
    }

    fn stampedStore(context: ?*anyopaque, value: []const u8) KeychainError!void {
        const self: *NativeMutation = @ptrCast(@alignCast(context.?));
        self.restamp();
        return self.keychain.store(value);
    }

    fn stampedDelete(context: ?*anyopaque, alloc: Allocator) KeychainError!bool {
        const self: *NativeMutation = @ptrCast(@alignCast(context.?));
        self.restamp();
        return self.keychain.delete(alloc);
    }

    fn stampedPresence(context: ?*anyopaque) native_keychain.Error!host_contract.SecretStorePresence {
        const self: *NativeMutation = @ptrCast(@alignCast(context.?));
        self.restamp();
        return self.keychain.presence();
    }

    pub fn deinit(self: *Mutation) void {
        debug_trace.logf("auth", "fx login lock released stamp={d} at={d}", .{ self.stamp_ms, io_mod.awakeMilliTimestamp() });
        self.lock.release();
        self.fx_dir.close();
        self.* = undefined;
    }

    pub fn load(self: *Mutation, alloc: Allocator) !?Session {
        if (self.backend == .profile_file) {
            self.authority = .profile_file;
            return loadFromDir(alloc, &self.fx_dir.dir);
        }
        return self.loadKeychainResolved(alloc);
    }

    pub fn save(self: *Mutation, alloc: Allocator, session: Session) !void {
        if (self.backend == .macos_keychain) {
            return self.saveKeychainResolved(alloc, session);
        }
        self.authority = .profile_file;
        return self.saveFile(alloc, session);
    }

    fn saveFile(self: *Mutation, alloc: Allocator, session: Session) !void {
        const text = try stringify(alloc, session);
        defer secret.zeroAndFree(alloc, text);
        try io_mod.durableReplaceVerified(alloc, &self.fx_dir, auth_file_name, text);
    }

    pub fn keepTeam(self: *Mutation, alloc: Allocator, team_id: ?[]const u8, team_slug: ?[]const u8) !void {
        const text = (try stringifyKeptTeam(alloc, team_id, team_slug)) orelse return error.NoKeepableTeam;
        defer alloc.free(text);
        try io_mod.durableReplaceVerified(alloc, &self.fx_dir, kept_team_file_name, text);
    }

    pub fn forgetTeam(self: *Mutation) !bool {
        self.fx_dir.dir.deleteFile(io_mod.getIo(), kept_team_file_name) catch |err| switch (err) {
            error.FileNotFound => return false,
            else => return err,
        };
        return true;
    }

    pub fn delete(self: *Mutation, alloc: Allocator) !DeleteResult {
        var result: DeleteResult = .{};
        if (self.backend == .macos_keychain) {
            const deleted = self.stamped().delete(alloc) catch blk: {
                result.local_cleanup_failed = true;
                break :blk false;
            };
            result.session_deleted = result.session_deleted or deleted;
        }

        const file_outcome = deleteAuthFile(&self.fx_dir.dir, .{}) catch {
            result.local_cleanup_failed = true;
            return result;
        };
        switch (file_outcome) {
            .missing => {},
            .deleted => result.session_deleted = true,
            .deleted_not_durable => {
                result.session_deleted = true;
                result.local_cleanup_failed = true;
            },
        }
        self.authority = .missing;
        return result;
    }

    fn loadKeychainResolved(self: *Mutation, alloc: Allocator) !?Session {
        var file = try observeAuthFile(alloc, &self.fx_dir.dir);
        defer file.deinit(alloc);
        var keychain = try observeKeychain(alloc, self.stamped());
        defer keychain.deinit(alloc);

        switch (selectResolution(file.state(), keychain.state())) {
            .missing => {
                self.authority = .missing;
                return null;
            },
            .keychain => {
                self.authority = .keychain;
                return keychain.takeSession().?;
            },
            .file_defer_migration => {
                self.authority = .profile_file;
                return file.takeSession().?;
            },
            .file_migrate => {
                var session = file.takeSession().?;
                errdefer session.deinit(alloc);
                const migrated = try self.publishAndCleanup(alloc, session);
                self.authority = if (migrated) .keychain else .profile_file;
                return session;
            },
            .storage_error => return keychain.storageError(),
        }
    }

    fn saveKeychainResolved(self: *Mutation, alloc: Allocator, session: Session) !void {
        if (self.authority == .unresolved) {
            self.authority = if (try authFileExists(&self.fx_dir.dir)) .profile_file else .keychain;
        }

        switch (self.authority) {
            .profile_file => {
                try self.saveFile(alloc, session);
                const migrated = try self.publishAndCleanup(alloc, session);
                if (migrated) self.authority = .keychain;
            },
            .keychain, .missing => {
                try publishAndVerifyKeychain(alloc, self.stamped(), session);
                self.authority = .keychain;
            },
            .unresolved => unreachable,
        }
    }

    fn publishAndCleanup(self: *Mutation, alloc: Allocator, session: Session) !bool {
        publishAndVerifyKeychain(alloc, self.stamped(), session) catch |err| {
            debug_trace.logf("auth", "session migration deferred step=publish err={s}", .{@errorName(err)});
            return false;
        };

        const outcome = deleteAuthFile(&self.fx_dir.dir, .{}) catch |err| {
            const stat = self.fx_dir.dir.statFile(io_mod.getIo(), auth_file_name, .{}) catch |stat_err| switch (stat_err) {
                error.FileNotFound => return error.OAuthSessionCleanupUncertain,
                else => return stat_err,
            };
            if (stat.kind != .file) return error.OAuthSessionCleanupUncertain;
            debug_trace.logf("auth", "session migration deferred step=delete err={s}", .{@errorName(err)});
            return false;
        };
        return switch (outcome) {
            .deleted => true,
            .missing => blk: {
                try io_mod.syncVerifiedDir(self.fx_dir.dir);
                break :blk true;
            },
            .deleted_not_durable => error.OAuthSessionCleanupUncertain,
        };
    }
};

const HostMutation = struct {
    store: js_host_auth.SessionStore = js_host_auth.oauth_session_store,
    revision: [js_host_auth.max_revision_bytes]u8 = undefined,
    revision_len: usize = 0,
    exists: bool = false,

    pub fn requireWritable(_: *HostMutation) error{CredentialStorageUnavailable}!void {}

    pub fn restamp(_: *HostMutation) void {}

    fn init(store: js_host_auth.SessionStore) HostMutation {
        return .{ .store = store };
    }

    pub fn deinit(self: *HostMutation) void {
        @memset(&self.revision, 0);
        self.* = undefined;
    }

    pub fn load(self: *HostMutation, alloc: Allocator) !?Session {
        var stored = (self.store.load(alloc) catch |err| return session_presence.storageError(auth_file_name, err)) orelse {
            self.exists = false;
            self.revision_len = 0;
            return null;
        };
        defer stored.deinit(alloc);
        try self.captureStoredRevision(stored.revision);
        return @as(?Session, try parseStoredSession(alloc, stored.bytes));
    }

    pub fn save(self: *HostMutation, alloc: Allocator, session: Session) !void {
        const text = try stringify(alloc, session);
        defer secret.zeroAndFree(alloc, text);
        const expected = if (self.exists) self.revision[0..self.revision_len] else null;
        const revision = try self.store.commit(alloc, text, expected);
        defer alloc.free(revision);
        try self.captureStoredRevision(revision);
    }

    pub fn keepTeam(_: *HostMutation, _: Allocator, _: ?[]const u8, _: ?[]const u8) !void {}

    pub fn forgetTeam(_: *HostMutation) !bool {
        return false;
    }

    pub fn delete(self: *HostMutation, _: Allocator) !DeleteResult {
        const expected = if (self.exists) self.revision[0..self.revision_len] else null;
        return switch (try self.store.remove(expected)) {
            .deleted => .{ .session_deleted = true },
            .missing => .{},
        };
    }

    fn captureRevision(self: *HostMutation, alloc: Allocator) !void {
        var stored = (try self.store.load(alloc)) orelse {
            self.exists = false;
            self.revision_len = 0;
            return;
        };
        defer stored.deinit(alloc);
        try self.captureStoredRevision(stored.revision);
    }

    fn captureStoredRevision(self: *HostMutation, revision: []const u8) !void {
        if (revision.len > self.revision.len) return error.OAuthSessionRevisionTooLarge;
        @memcpy(self.revision[0..revision.len], revision);
        self.revision_len = revision.len;
        self.exists = true;
    }
};

pub fn configuredClientId() ?[]const u8 {
    if (io_mod.getenv(client_id_env)) |value| {
        if (std.mem.trim(u8, value, " \t\r\n").len > 0) return value;
    }
    return if (default_client_id.len == 0) null else default_client_id;
}

pub fn configuredIssuerUrl() ![]const u8 {
    return selectIssuerUrl(io_mod.getenv(e2e_issuer_url_env));
}

pub fn isLoopbackE2EIssuer(url: []const u8) bool {
    return !std.mem.eql(u8, url, issuer) and isLoopbackHttpUrl(url, true);
}

pub fn validateE2EEndpoint(issuer_url: []const u8, endpoint: []const u8) !void {
    if (isLoopbackE2EIssuer(issuer_url) and !isLoopbackHttpUrl(endpoint, false)) {
        return error.InvalidE2EOAuthEndpoint;
    }
}

fn selectIssuerUrl(override: ?[]const u8) ![]const u8 {
    const raw = override orelse return issuer;
    const candidate = std.mem.trimEnd(u8, raw, "/");
    if (!isLoopbackHttpUrl(candidate, true)) return error.InvalidE2EOAuthIssuer;
    return candidate;
}

fn isLoopbackHttpUrl(url: []const u8, require_origin: bool) bool {
    if (url_authority.hasSpaceOrControl(url)) return false;
    if (url_authority.bracketedAuthorityIsBad(url) or url_authority.authorityPortIsBad(url)) return false;
    const uri = std.Uri.parse(url) catch return false;
    if (!std.ascii.eqlIgnoreCase(uri.scheme, "http") or
        uri.user != null or
        uri.password != null or
        uri.port == null or
        (require_origin and (!uri.path.isEmpty() or uri.query != null or uri.fragment != null)))
    {
        return false;
    }

    const host_component = uri.host orelse return false;
    var host_buf: [std.Io.net.HostName.max_len]u8 = undefined;
    const host = host_component.toRaw(&host_buf) catch return false;
    return std.mem.eql(u8, host, "127.0.0.1") or
        std.ascii.eqlIgnoreCase(host, "localhost") or
        std.mem.eql(u8, host, "[::1]");
}

pub fn load(alloc: Allocator) !?Session {
    if (comptime host_target.is_wasm) return loadFromHost(alloc, js_host_auth.oauth_session_store);
    const home = io_mod.homeDir() orelse {
        debug_trace.logf("auth", "session load skipped step=home err=HomeNotSet", .{});
        return null;
    };
    if (storageBackend() == .macos_keychain) {
        if (try openExistingNativeFxDir()) |fx_dir| return loadKeychainProfile(alloc, fx_dir, keychainBackend());
        return loadKeychainWithoutProfile(alloc);
    }
    var home_dir = std.Io.Dir.openDirAbsolute(io_mod.getIo(), profile_paths.rootParent(home), .{ .iterate = true }) catch |err| {
        debug_trace.logf("auth", "session load failed step=open_home err={t}", .{err});
        if (err == error.FileNotFound) return null;
        return session_presence.storageError(auth_file_name, err);
    };
    defer home_dir.close(io_mod.getIo());

    var fx_dir = home_dir.openDir(io_mod.getIo(), profile_paths.rootName(), .{
        .iterate = true,
        .follow_symlinks = false,
    }) catch |err| {
        debug_trace.logf("auth", "session load failed step=open_profile err={t}", .{err});
        if (err == error.FileNotFound) return null;
        return session_presence.storageError(auth_file_name, err);
    };
    defer fx_dir.close(io_mod.getIo());

    return loadFromDir(alloc, &fx_dir);
}

fn loadFromHost(alloc: Allocator, store: js_host_auth.SessionStore) !?Session {
    var stored = (store.load(alloc) catch |err| return session_presence.storageError(auth_file_name, err)) orelse return null;
    defer stored.deinit(alloc);
    return try parseStoredSession(alloc, stored.bytes);
}

fn loadFromDir(alloc: Allocator, fx_dir: *std.Io.Dir) !?Session {
    var current = (session_presence.openCurrent(fx_dir.*, auth_file_name) catch |err| {
        debug_trace.logf("auth", "session load failed step=open_file err={t}", .{err});
        return session_presence.storageError(auth_file_name, err);
    }) orelse return null;
    defer current.file.close(io_mod.getIo());

    const stat = current.stat;
    if (stat.kind != .file or stat.nlink != 1 or stat.permissions.toMode() & 0o077 != 0) {
        debug_trace.logf("auth", "session load failed step=permissions err=InsecureAuthFile", .{});
        return error.InsecureAuthFile;
    }

    var wiping: secret.Wiping = .init(alloc);
    const bytes = io_mod.readFileToEnd(wiping.allocator(), &current.file, max_auth_file_bytes) catch |err| return session_presence.storageError(auth_file_name, err);
    defer secret.zeroAndFree(alloc, bytes);
    return try parseStoredSession(alloc, bytes);
}

fn parseStoredSession(alloc: Allocator, bytes: []const u8) !Session {
    return parse(alloc, bytes) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => {
            debug_trace.logf("auth", "session load failed step=parse err={t}", .{err});
            return error.InvalidAuthSession;
        },
    };
}

pub fn saveNewSession(alloc: Allocator, session: Session) !void {
    if (comptime host_target.is_wasm) {
        var mutation = HostMutation.init(js_host_auth.oauth_session_store);
        defer mutation.deinit();
        try mutation.captureRevision(alloc);
        return mutation.save(alloc, session);
    }
    var mutation = try beginMutation();
    defer mutation.deinit();
    try mutation.save(alloc, session);
}

pub fn beginExistingMutation() !?Mutation {
    if (comptime host_target.is_wasm) {
        return @as(?Mutation, HostMutation.init(js_host_auth.oauth_session_store));
    }
    if (storageBackend() == .macos_keychain) {
        return @as(?Mutation, beginMutation() catch |err| return session_presence.storageError(auth_file_name, err));
    }
    return beginExistingNativeMutation() catch |err| return session_presence.storageError(auth_file_name, err);
}

fn beginExistingNativeMutation() !?Mutation {
    const fx_dir = (try openExistingNativeFxDir()) orelse return null;
    return @as(?Mutation, try lockMutation(fx_dir));
}

fn openExistingNativeFxDir() !?io_mod.VerifiedDir {
    const home = io_mod.homeDir() orelse return error.HomeNotSet;
    var home_dir = io_mod.VerifiedDir{
        .dir = std.Io.Dir.openDirAbsolute(io_mod.getIo(), profile_paths.rootParent(home), .{ .iterate = true }) catch |err| return session_presence.storageError(auth_file_name, err),
    };
    defer home_dir.close();

    return openExistingPrivateFxDir(&home_dir) catch |err| switch (err) {
        error.FileNotFound => null,
        else => session_presence.storageError(auth_file_name, err),
    };
}

fn loadKeychainProfile(alloc: Allocator, fx_dir: io_mod.VerifiedDir, keychain: KeychainBackend) !?Session {
    var read_dir = fx_dir;
    defer read_dir.close();
    const lock_dir: io_mod.VerifiedDir = .{
        .dir = read_dir.dir.openDir(io_mod.getIo(), ".", .{ .iterate = true }) catch |err| return session_presence.storageError(auth_file_name, err),
    };
    var mutation = lockMutationWithBackend(lock_dir, 0, .{}, .macos_keychain, keychain) catch |err| {
        if (err != error.LockBusy) return err;
        debug_trace.logf("auth", "session load read without the fx login lock reason=lock_busy", .{});
        return loadKeychainUnlocked(alloc, &read_dir.dir, keychain);
    };
    defer mutation.deinit();
    return mutation.load(alloc);
}

fn loadKeychainUnlocked(alloc: Allocator, fx_dir: *std.Io.Dir, keychain: KeychainBackend) !?Session {
    var file = try observeAuthFile(alloc, fx_dir);
    defer file.deinit(alloc);
    var observed = try observeKeychain(alloc, keychain);
    defer observed.deinit(alloc);
    return switch (selectResolution(file.state(), observed.state())) {
        .missing => null,
        .keychain => observed.takeSession().?,
        .file_migrate, .file_defer_migration => file.takeSession().?,
        .storage_error => observed.storageError(),
    };
}

fn loadKeychainWithoutProfile(alloc: Allocator) !?Session {
    var keychain = try observeKeychain(alloc, keychainBackend());
    defer keychain.deinit(alloc);

    if (try openExistingNativeFxDir()) |fx_dir| return loadKeychainProfile(alloc, fx_dir, keychainBackend());

    return switch (selectResolution(.absent, keychain.state())) {
        .missing => null,
        .keychain => keychain.takeSession().?,
        .storage_error => keychain.storageError(),
        .file_migrate, .file_defer_migration => unreachable,
    };
}

fn beginMutation() !Mutation {
    const home = io_mod.homeDir() orelse return error.HomeNotSet;
    var home_dir = io_mod.VerifiedDir{
        .dir = try std.Io.Dir.openDirAbsolute(io_mod.getIo(), profile_paths.rootParent(home), .{ .iterate = true }),
    };
    defer home_dir.close();

    const fx_dir = try io_mod.openOrCreateVerifiedPrivateDir(&home_dir, profile_paths.rootName());
    return lockMutation(fx_dir);
}

fn lockMutation(open_fx_dir: io_mod.VerifiedDir) !Mutation {
    var probe = MutationLockProbe{ .fx_dir = open_fx_dir.dir };
    return lockMutationWithOps(open_fx_dir, mutation_lock_wait_ms, .{
        .ctx = &probe,
        .try_lock = MutationLockProbe.tryLock,
    });
}

fn lockMutationWithOps(
    open_fx_dir: io_mod.VerifiedDir,
    wait_ms: i64,
    ops: io_mod.LockOps,
) !Mutation {
    return lockMutationWithBackend(
        open_fx_dir,
        wait_ms,
        ops,
        storageBackend(),
        keychainBackend(),
    );
}

fn lockMutationWithBackend(
    open_fx_dir: io_mod.VerifiedDir,
    wait_ms: i64,
    ops: io_mod.LockOps,
    backend: StorageBackend,
    keychain: KeychainBackend,
) !Mutation {
    var fx_dir = open_fx_dir;
    errdefer fx_dir.close();

    const started = io_mod.awakeMilliTimestamp();
    const taken = leased_lock.acquire(
        &fx_dir,
        mutation_lock_file_name,
        started,
        wait_ms,
        ops,
        "auth",
        "fx login",
    ) catch |err| {
        if (wait_ms > 0) sign_in_trace.record(.lock_wait, true, "outcome={s} waited_ms={d} limit_ms={d}", .{
            if (err == error.LockBusy) "given_up" else @errorName(err),
            io_mod.awakeMilliTimestamp() - started,
            wait_ms,
        });
        return session_presence.storageError(auth_file_name, err);
    };
    if (wait_ms > 0) sign_in_trace.record(.lock_wait, false, "outcome=taken waited_ms={d}", .{taken.stamp_ms - started});
    var lock = taken.lock;
    errdefer lock.release();

    return .{
        .fx_dir = fx_dir,
        .lock = lock,
        .stamp_ms = taken.stamp_ms,
        .backend = backend,
        .keychain = keychain,
    };
}

fn openExistingPrivateFxDir(home_dir: *io_mod.VerifiedDir) !io_mod.VerifiedDir {
    var dir = try home_dir.dir.openDir(io_mod.getIo(), profile_paths.rootName(), .{
        .iterate = true,
        .follow_symlinks = false,
    });
    errdefer dir.close(io_mod.getIo());

    const initial_stat = try dir.stat(io_mod.getIo());
    if (initial_stat.kind != .directory) return error.DurablePathUnsafe;
    if (initial_stat.permissions.toMode() & 0o200 == 0) {
        return error.PrivateStatePermissionsUnsupported;
    }
    dir.setPermissions(io_mod.getIo(), std.Io.File.Permissions.fromMode(0o700)) catch {
        return error.PrivateStatePermissionsUnsupported;
    };
    const stat = try dir.stat(io_mod.getIo());
    if (stat.kind != .directory) return error.DurablePathUnsafe;
    if (stat.permissions.toMode() & 0o777 != 0o700) {
        return error.PrivateStatePermissionsUnsupported;
    }
    return .{ .dir = dir };
}

fn deleteAuthFile(fx_dir: *std.Io.Dir, ops: io_mod.DurableOps) !DeleteOutcome {
    fx_dir.deleteFile(io_mod.getIo(), auth_file_name) catch |err| switch (err) {
        error.FileNotFound => return .missing,
        else => return err,
    };
    ops.sync_dir(ops.ctx, fx_dir.*) catch return .deleted_not_durable;
    return .deleted;
}

pub fn parse(alloc: Allocator, bytes: []const u8) !Session {
    var wiping: secret.Wiping = .init(alloc);
    var parsed = try std.json.parseFromSlice(std.json.Value, wiping.allocator(), bytes, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidAuthSession;
    const object = parsed.value.object;
    const version = object.get("version") orelse return error.InvalidAuthSession;
    if (version != .integer or version.integer != schema_version) return error.InvalidAuthSession;
    const saved_issuer = try requiredString(object, "issuer");
    if (!std.mem.eql(u8, saved_issuer, issuer) and !isLoopbackE2EIssuer(saved_issuer)) {
        return error.InvalidAuthSession;
    }

    const expires_at_ms = try requiredInteger(object, "expires_at_ms");
    const owned_issuer = try alloc.dupe(u8, saved_issuer);
    errdefer alloc.free(owned_issuer);
    const client_id = try dupeRequiredString(alloc, object, "client_id");
    errdefer alloc.free(client_id);
    const access_token = try dupeRequiredString(alloc, object, "access_token");
    errdefer secret.zeroAndFree(alloc, access_token);
    const refresh_token = try dupeRequiredString(alloc, object, "refresh_token");
    errdefer secret.zeroAndFree(alloc, refresh_token);
    const scope = try dupeRequiredString(alloc, object, "scope");
    errdefer alloc.free(scope);
    const token_type = try dupeRequiredString(alloc, object, "token_type");
    errdefer alloc.free(token_type);
    const team_slug = try dupeOptionalString(alloc, object, "team_slug");
    errdefer if (team_slug) |value| alloc.free(value);
    const team_id = try dupeOptionalString(alloc, object, "team_id");
    errdefer if (team_id) |value| alloc.free(value);

    return .{
        .issuer = owned_issuer,
        .client_id = client_id,
        .access_token = access_token,
        .refresh_token = refresh_token,
        .expires_at_ms = expires_at_ms,
        .scope = scope,
        .token_type = token_type,
        .team_slug = team_slug,
        .team_id = team_id,
    };
}

pub const KeptTeam = struct {
    id: ?[]u8 = null,
    slug: ?[]u8 = null,

    pub fn deinit(self: *KeptTeam, alloc: Allocator) void {
        if (self.id) |value| alloc.free(value);
        if (self.slug) |value| alloc.free(value);
        self.* = .{};
    }
};

pub fn loadKeptTeam(alloc: Allocator) ?KeptTeam {
    if (comptime host_target.is_wasm) return null;
    return readKeptTeam(alloc) catch |err| {
        debug_trace.logf("auth", "kept team ignored reason={s}", .{@errorName(err)});
        return null;
    };
}

fn readKeptTeam(alloc: Allocator) !?KeptTeam {
    const home = io_mod.homeDir() orelse return null;
    var home_dir = std.Io.Dir.openDirAbsolute(io_mod.getIo(), profile_paths.rootParent(home), .{}) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer home_dir.close(io_mod.getIo());
    var fx_dir = home_dir.openDir(io_mod.getIo(), profile_paths.rootName(), .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer fx_dir.close(io_mod.getIo());

    var current = (try session_presence.openCurrent(fx_dir, kept_team_file_name)) orelse return null;
    defer current.file.close(io_mod.getIo());
    const stat = current.stat;
    if (stat.kind != .file or stat.nlink != 1 or stat.permissions.toMode() & 0o077 != 0) return error.InsecureKeptTeamFile;
    const bytes = try io_mod.readFileToEnd(alloc, &current.file, max_kept_team_file_bytes);
    defer alloc.free(bytes);
    return try parseKeptTeam(alloc, bytes);
}

fn parseKeptTeam(alloc: Allocator, bytes: []const u8) !KeptTeam {
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, bytes, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidKeptTeam,
    };
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidKeptTeam;
    const id = try keptTeamValue(parsed.value.object, "team_id");
    const slug = try keptTeamValue(parsed.value.object, "team_slug");
    if (id == null and slug == null) return error.InvalidKeptTeam;
    const id_copy = if (id) |value| try alloc.dupe(u8, value) else null;
    errdefer if (id_copy) |value| alloc.free(value);
    const slug_copy = if (slug) |value| try alloc.dupe(u8, value) else null;
    return .{ .id = id_copy, .slug = slug_copy };
}

fn keptTeamValue(object: std.json.ObjectMap, key: []const u8) error{InvalidKeptTeam}!?[]const u8 {
    const value = object.get(key) orelse return null;
    if (value == .null) return null;
    if (value != .string or !types.validGatewayTeam(value.string)) return error.InvalidKeptTeam;
    return value.string;
}

fn stringifyKeptTeam(alloc: Allocator, team_id: ?[]const u8, team_slug: ?[]const u8) !?[]u8 {
    const id = keepableTeamValue(team_id);
    const slug = keepableTeamValue(team_slug);
    if (id == null and slug == null) return null;
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    const writer = &out.writer;
    try writer.writeAll("{");
    if (id) |value| {
        try text_utils.writeJsonCompact("team_id", writer);
        try writer.writeAll(":");
        try text_utils.writeJsonCompact(value, writer);
    }
    if (slug) |value| {
        if (id != null) try writer.writeAll(",");
        try text_utils.writeJsonCompact("team_slug", writer);
        try writer.writeAll(":");
        try text_utils.writeJsonCompact(value, writer);
    }
    try writer.writeAll("}\n");
    return try out.toOwnedSlice();
}

pub fn stringify(alloc: Allocator, session: Session) ![]u8 {
    var wiping: secret.Wiping = .init(alloc);
    var out: std.Io.Writer.Allocating = .init(wiping.allocator());
    errdefer out.deinit();
    const writer = &out.writer;
    try writer.writeAll("{\"version\":1");
    try writeField(writer, "issuer", session.issuer);
    try writeField(writer, "client_id", session.client_id);
    try writeField(writer, "access_token", session.access_token);
    try writeField(writer, "refresh_token", session.refresh_token);
    try writer.print(",\"expires_at_ms\":{d}", .{session.expires_at_ms});
    try writeField(writer, "scope", session.scope);
    try writeField(writer, "token_type", session.token_type);
    if (session.team_slug) |value| try writeField(writer, "team_slug", value);
    if (session.team_id) |value| try writeField(writer, "team_id", value);
    try writer.writeAll("}\n");
    return out.toOwnedSlice();
}

fn writeField(writer: *std.Io.Writer, name: []const u8, value: []const u8) !void {
    try writer.writeAll(",");
    try text_utils.writeJsonCompact(name, writer);
    try writer.writeAll(":");
    try text_utils.writeJsonCompact(value, writer);
}

fn dupeRequiredString(alloc: Allocator, object: std.json.ObjectMap, key: []const u8) ![]u8 {
    return alloc.dupe(u8, try requiredString(object, key));
}

fn requiredString(object: std.json.ObjectMap, key: []const u8) ![]const u8 {
    const value = object.get(key) orelse return error.InvalidAuthSession;
    if (value != .string or value.string.len == 0) return error.InvalidAuthSession;
    return value.string;
}

fn dupeOptionalString(alloc: Allocator, object: std.json.ObjectMap, key: []const u8) !?[]u8 {
    const value = object.get(key) orelse return null;
    if (value == .null) return null;
    if (value != .string or value.string.len == 0) return error.InvalidAuthSession;
    return try alloc.dupe(u8, value.string);
}

fn requiredInteger(object: std.json.ObjectMap, key: []const u8) !i64 {
    const value = object.get(key) orelse return error.InvalidAuthSession;
    if (value != .integer) return error.InvalidAuthSession;
    return value.integer;
}

const test_session_json = "{\"version\":1,\"issuer\":\"https://vercel.com\",\"client_id\":\"client\",\"access_token\":\"access\",\"refresh_token\":\"refresh\",\"expires_at_ms\":1,\"scope\":\"openid offline_access\",\"token_type\":\"Bearer\",\"team_slug\":\"team-slug\",\"team_id\":\"team-id\"}";

const HostStoreTestState = struct {
    record: ?[]const u8 = test_session_json,
    revision: []const u8 = "7",
    next_revision: []const u8 = "8",
    force_conflict: bool = false,
    commit_count: usize = 0,
    remove_count: usize = 0,
    expected_revision_matched: bool = false,
    committed_format_matched: bool = false,

    fn provider(self: *@This()) js_host_auth.SessionStore {
        return .{
            .context = self,
            .load_fn = HostStoreTestState.load,
            .commit_fn = HostStoreTestState.commit,
            .remove_fn = HostStoreTestState.remove,
        };
    }

    fn load(raw: ?*anyopaque, alloc: Allocator) !?js_host_auth.StoredSession {
        const self = state(raw);
        const record = self.record orelse return null;
        const bytes = try alloc.dupe(u8, record);
        errdefer secret.zeroAndFree(alloc, bytes);
        return .{
            .bytes = bytes,
            .revision = try alloc.dupe(u8, self.revision),
        };
    }

    fn commit(
        raw: ?*anyopaque,
        alloc: Allocator,
        bytes: []const u8,
        expected_revision: ?[]const u8,
    ) ![]u8 {
        const self = state(raw);
        self.commit_count += 1;
        self.expected_revision_matched = expected_revision != null and
            std.mem.eql(u8, expected_revision.?, self.revision);
        self.committed_format_matched = std.mem.eql(u8, bytes, test_session_json ++ "\n");
        if (self.force_conflict) return error.OAuthSessionRevisionConflict;
        self.revision = self.next_revision;
        return alloc.dupe(u8, self.revision);
    }

    fn remove(raw: ?*anyopaque, expected_revision: ?[]const u8) !js_host_auth.RemoveOutcome {
        const self = state(raw);
        self.remove_count += 1;
        self.expected_revision_matched = expected_revision != null and
            std.mem.eql(u8, expected_revision.?, self.revision);
        if (self.force_conflict) return error.OAuthSessionRevisionConflict;
        if (self.record == null) return .missing;
        self.record = null;
        return .deleted;
    }

    fn state(raw: ?*anyopaque) *@This() {
        return @ptrCast(@alignCast(raw.?));
    }
};

pub const FakeOAuthKeychain = struct {
    alloc: Allocator,
    value: ?[]u8 = null,
    load_calls: usize = 0,
    store_calls: usize = 0,
    delete_calls: usize = 0,
    fail_store: bool = false,
    fail_delete: bool = false,
    unavailable: bool = false,

    pub fn deinit(self: *FakeOAuthKeychain) void {
        if (self.value) |value| secret.zeroAndFree(self.alloc, value);
        self.* = undefined;
    }

    pub fn install(self: *FakeOAuthKeychain) void {
        comptime std.debug.assert(builtin.is_test);
        test_keychain = self.backend();
    }

    pub fn uninstall() void {
        test_keychain = null;
    }

    fn backend(self: *FakeOAuthKeychain) KeychainBackend {
        return .{
            .context = self,
            .load_fn = loadCallback,
            .store_fn = storeCallback,
            .delete_fn = deleteCallback,
            .presence_fn = presenceCallback,
        };
    }

    fn presenceCallback(raw: ?*anyopaque) native_keychain.Error!host_contract.SecretStorePresence {
        const self: *FakeOAuthKeychain = @ptrCast(@alignCast(raw.?));
        if (self.unavailable) return .unavailable;
        return if (self.value != null) .present else .missing;
    }

    fn loadCallback(raw: ?*anyopaque, alloc: Allocator) KeychainError!?[]u8 {
        const self: *FakeOAuthKeychain = @ptrCast(@alignCast(raw.?));
        self.load_calls += 1;
        const value = self.value orelse return null;
        return try alloc.dupe(u8, value);
    }

    fn storeCallback(raw: ?*anyopaque, value: []const u8) KeychainError!void {
        const self: *FakeOAuthKeychain = @ptrCast(@alignCast(raw.?));
        self.store_calls += 1;
        if (self.fail_store) return error.KeychainWriteFailed;
        const replacement = try self.alloc.dupe(u8, value);
        if (self.value) |previous| secret.zeroAndFree(self.alloc, previous);
        self.value = replacement;
    }

    fn deleteCallback(raw: ?*anyopaque, _: Allocator) KeychainError!bool {
        const self: *FakeOAuthKeychain = @ptrCast(@alignCast(raw.?));
        self.delete_calls += 1;
        if (self.fail_delete) return error.KeychainDeleteFailed;
        const previous = self.value orelse return false;
        secret.zeroAndFree(self.alloc, previous);
        self.value = null;
        return true;
    }
};

const DeleteSyncProbe = struct {
    sync_count: usize = 0,
    fail: bool = false,

    fn syncDir(raw_ctx: ?*anyopaque, _: std.Io.Dir) anyerror!void {
        const self: *DeleteSyncProbe = @ptrCast(@alignCast(raw_ctx.?));
        self.sync_count += 1;
        if (self.fail) return error.InjectedSyncFailure;
    }
};
