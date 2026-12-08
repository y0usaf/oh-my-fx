const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const text_utils = @import("../shared/text_utils.zig");
const command_environment = @import("../execution/command_environment.zig");
const sort_utils = @import("../shared/sort_utils.zig");
const pathing = @import("../workspace/pathing.zig");

pub const Target = struct {
    placement: command_environment.Placement,
    profile: ?[]const u8 = null,
};

pub const Diagnostic = struct {
    message: []const u8 = "",
};

pub const ParseError = error{ InvalidSandboxConfig, OutOfMemory };

const Rule = struct {
    pattern: []const u8,
    target: Target,
};

const Workspace = struct {
    folder: []const u8,
    target: Target,
};

const Profile = struct {
    name: []const u8,
    args: []const []const u8,
};

const Remote = struct {
    team_id: []const u8,
    team_slug: []const u8,
    project_id: []const u8,
    project_name: []const u8,
    user_id: []const u8,
    confirmed_at: []const u8,
};

const FolderPaths = struct {
    folder: []const u8,
    paths: []const []const u8,
};

pub const Config = struct {
    provider: ?[]const []const u8 = null,
    provider_args: []const []const u8 = &.{},
    grace_ms: u32 = default_grace_ms,
    rules: []const Rule = &.{},
    workspaces: []const Workspace = &.{},
    env: []const []const u8 = &.{},
    profiles: []const Profile = &.{},
    remote: ?Remote = null,
    include: []const FolderPaths = &.{},
    bring_back: []const FolderPaths = &.{},
    vcpus: ?u8 = null,
};

const default_grace_ms: u32 = 5000;
const min_grace_ms: i64 = 1000;
const max_grace_ms: i64 = 60000;
const max_env_name_len = 64;
const max_path_entries = 50;
const max_path_bytes = 1024;
const known_keys = [_][]const u8{ "provider", "provider_args", "grace_ms", "rules", "workspaces", "env", "profiles", "remote", "include", "bring_back", "vcpus" };
const remote_keys = [_][]const u8{ "backend", "team_id", "team_slug", "project_id", "project_name", "user_id", "confirmed_at" };
const vercel_token_names = [_][]const u8{ "VERCEL_TOKEN", "VERCEL_AUTH_TOKEN", "VERCEL_OIDC_TOKEN" };

pub fn parse(
    arena: std.mem.Allocator,
    text: []const u8,
    home: []const u8,
    diagnostic: *Diagnostic,
) ParseError!Config {
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return fail(diagnostic, "config: not valid JSON"),
    };
    const object = switch (root) {
        .object => |fields| fields,
        else => return fail(diagnostic, "config: must be a JSON object"),
    };
    var keys = object.iterator();
    while (keys.next()) |entry| {
        const key = entry.key_ptr.*;
        if (!contains(&known_keys, key)) return failLabel(arena, diagnostic, key, ": unknown key");
    }

    const profiles: []const Profile = if (object.get("profiles")) |value|
        try parseProfiles(arena, diagnostic, value)
    else
        &.{};
    const provider: ?[]const []const u8 = if (object.get("provider")) |value|
        try parseProvider(arena, diagnostic, home, value)
    else
        null;
    const provider_args: []const []const u8 = if (object.get("provider_args")) |value|
        try stringArray(arena, diagnostic, value, "provider_args")
    else
        &.{};
    const grace_ms: u32 = if (object.get("grace_ms")) |value|
        try parseGraceMs(diagnostic, value)
    else
        default_grace_ms;
    const rules: []const Rule = if (object.get("rules")) |value|
        try parseRules(arena, diagnostic, profiles, value)
    else
        &.{};
    const workspaces: []const Workspace = if (object.get("workspaces")) |value|
        try parseWorkspaces(arena, diagnostic, home, profiles, value)
    else
        &.{};
    const env: []const []const u8 = if (object.get("env")) |value|
        try parseEnv(arena, diagnostic, value)
    else
        &.{};
    const remote: ?Remote = if (object.get("remote")) |value|
        try parseRemote(arena, diagnostic, value)
    else
        null;
    const include: []const FolderPaths = if (object.get("include")) |value|
        try parseFolderPaths(arena, diagnostic, home, "include", value)
    else
        &.{};
    const bring_back: []const FolderPaths = if (object.get("bring_back")) |value|
        try parseFolderPaths(arena, diagnostic, home, "bring_back", value)
    else
        &.{};
    const vcpus: ?u8 = if (object.get("vcpus")) |value|
        try parseVcpus(diagnostic, value)
    else
        null;

    return .{
        .provider = provider,
        .provider_args = provider_args,
        .grace_ms = grace_ms,
        .rules = rules,
        .workspaces = workspaces,
        .env = env,
        .profiles = profiles,
        .remote = remote,
        .include = include,
        .bring_back = bring_back,
        .vcpus = vcpus,
    };
}

pub const max_bytes: usize = 256 * 1024;

pub const Fingerprint = [std.crypto.hash.sha2.Sha256.digest_length]u8;

pub const FingerprintError = error{ OutOfMemory, InvalidSandboxConfig };

pub const absent_fingerprint: Fingerprint = blk: {
    @setEvalBranchQuota(100_000);
    var digest: Fingerprint = undefined;
    std.crypto.hash.sha2.Sha256.hash("{}", &digest, .{});
    break :blk digest;
};

pub fn fingerprintWithoutRemote(arena: std.mem.Allocator, bytes: ?[]const u8) FingerprintError!Fingerprint {
    const text = bytes orelse return absent_fingerprint;
    var root = std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidSandboxConfig,
    };
    if (root != .object) return error.InvalidSandboxConfig;
    _ = root.object.swapRemove("remote");

    var canonical: std.Io.Writer.Allocating = .init(arena);
    writeCanonical(&canonical.writer, root, arena) catch return error.OutOfMemory;
    var digest: Fingerprint = undefined;
    std.crypto.hash.sha2.Sha256.hash(canonical.written(), &digest, .{});
    return digest;
}

const CanonicalError = std.Io.Writer.Error || std.mem.Allocator.Error;

fn writeCanonical(out: *std.Io.Writer, value: std.json.Value, arena: std.mem.Allocator) CanonicalError!void {
    switch (value) {
        .object => |object| {
            const keys = try arena.dupe([]const u8, object.keys());
            sort_utils.sort([]const u8, keys, {}, sort_utils.lessThanBytes);
            try out.writeByte('{');
            for (keys, 0..) |key, index| {
                if (index > 0) try out.writeByte(',');
                try text_utils.writeJsonCompact(key, out);
                try out.writeByte(':');
                try writeCanonical(out, object.get(key).?, arena);
            }
            try out.writeByte('}');
        },
        .array => |array| {
            try out.writeByte('[');
            for (array.items, 0..) |item, index| {
                if (index > 0) try out.writeByte(',');
                try writeCanonical(out, item, arena);
            }
            try out.writeByte(']');
        },
        else => try text_utils.writeJsonCompact(value, out),
    }
}

pub fn includeFor(cfg: *const Config, workspace_root: []const u8) []const []const u8 {
    return pathsCovering(cfg.include, workspace_root);
}

pub fn bringBackFor(cfg: *const Config, workspace_root: []const u8) []const []const u8 {
    return pathsCovering(cfg.bring_back, workspace_root);
}

fn pathsCovering(lists: []const FolderPaths, workspace_root: []const u8) []const []const u8 {
    const none: []const []const u8 = &.{};
    const index = longestCovering(lists, workspace_root) orelse return none;
    return lists[index].paths;
}

pub fn longestCovering(folders: anytype, workspace_root: []const u8) ?usize {
    var best: ?usize = null;
    for (folders, 0..) |entry, index| {
        if (!pathing.pathInside(entry.folder, workspace_root)) continue;
        if (best) |current| {
            if (folders[current].folder.len >= entry.folder.len) continue;
        }
        best = index;
    }
    return best;
}

fn parseProfiles(arena: std.mem.Allocator, diagnostic: *Diagnostic, value: std.json.Value) ParseError![]const Profile {
    const fields = switch (value) {
        .object => |map| map,
        else => return fail(diagnostic, "profiles: must be an object"),
    };
    const profiles = try arena.alloc(Profile, fields.count());
    var keys = fields.iterator();
    var index: usize = 0;
    while (keys.next()) |entry| : (index += 1) {
        const name = entry.key_ptr.*;
        const label = try concat3(arena, "profiles[\"", name, "\"]");
        if (!command_environment.isProfileName(name)) {
            return failLabel(arena, diagnostic, label, comptime std.fmt.comptimePrint(": name must be 1 to {d} characters of a-z, 0-9, _, or -", .{command_environment.max_profile_name_len}));
        }
        const args = try stringArray(arena, diagnostic, entry.value_ptr.*, label);
        profiles[index] = .{ .name = name, .args = args };
    }
    return profiles;
}

fn parseProvider(
    arena: std.mem.Allocator,
    diagnostic: *Diagnostic,
    home: []const u8,
    value: std.json.Value,
) ParseError![]const []const u8 {
    const argv = try stringArray(arena, diagnostic, value, "provider");
    if (argv.len == 0) return fail(diagnostic, "provider: must name a program");
    for (argv, 0..) |arg, index| {
        if (arg.len == 0) return failIndex(arena, diagnostic, "provider", index, ": must not be empty");
    }
    argv[0] = try parseProgram(arena, diagnostic, home, argv[0]);
    return argv;
}

fn parseProgram(
    arena: std.mem.Allocator,
    diagnostic: *Diagnostic,
    home: []const u8,
    text: []const u8,
) ParseError![]const u8 {
    const program = try expandHome(arena, diagnostic, home, text, "provider[0]");
    if (std.mem.endsWith(u8, program, "/")) return fail(diagnostic, "provider[0]: must name a program");
    if (std.mem.findScalar(u8, program, '/') != null and !std.mem.startsWith(u8, program, "/")) {
        return fail(diagnostic, "provider[0]: must be an absolute path or a bare program name");
    }
    return program;
}

fn parseGraceMs(diagnostic: *Diagnostic, value: std.json.Value) ParseError!u32 {
    const number: i64 = switch (value) {
        .integer => |int| int,
        else => return fail(diagnostic, "grace_ms: must be an integer"),
    };
    if (number < min_grace_ms or number > max_grace_ms) {
        return fail(diagnostic, "grace_ms: must be from 1000 to 60000");
    }
    return @intCast(number);
}

fn parseRules(
    arena: std.mem.Allocator,
    diagnostic: *Diagnostic,
    profiles: []const Profile,
    value: std.json.Value,
) ParseError![]const Rule {
    const items = switch (value) {
        .array => |array| array.items,
        else => return fail(diagnostic, "rules: must be an array"),
    };
    const rules = try arena.alloc(Rule, items.len);
    for (items, 0..) |item, index| {
        const label = try indexLabel(arena, "rules", index);
        rules[index] = try parseRule(arena, diagnostic, profiles, item, label);
    }
    return rules;
}

fn parseRule(
    arena: std.mem.Allocator,
    diagnostic: *Diagnostic,
    profiles: []const Profile,
    value: std.json.Value,
    label: []const u8,
) ParseError!Rule {
    const fields = switch (value) {
        .object => |map| map,
        else => return failLabel(arena, diagnostic, label, ": must be an object"),
    };
    var keys = fields.iterator();
    while (keys.next()) |entry| {
        const key = entry.key_ptr.*;
        if (!std.mem.eql(u8, key, "command") and !std.mem.eql(u8, key, "runner")) {
            return failDotKey(arena, diagnostic, label, key, ": unknown key");
        }
    }
    const command = try requiredString(arena, diagnostic, fields, label, "command");
    const pattern = std.mem.trim(u8, command, &std.ascii.whitespace);
    if (pattern.len == 0) return failLabel(arena, diagnostic, label, ".command: must not be empty");
    const runner_text = try requiredString(arena, diagnostic, fields, label, "runner");
    const runner_label = try concat3(arena, label, ".runner", "");
    return .{
        .pattern = pattern,
        .target = try parseTarget(arena, diagnostic, profiles, runner_text, runner_label),
    };
}

fn parseWorkspaces(
    arena: std.mem.Allocator,
    diagnostic: *Diagnostic,
    home: []const u8,
    profiles: []const Profile,
    value: std.json.Value,
) ParseError![]const Workspace {
    const fields = switch (value) {
        .object => |map| map,
        else => return fail(diagnostic, "workspaces: must be an object"),
    };
    const workspaces = try arena.alloc(Workspace, fields.count());
    var folders: std.array_hash_map.String(void) = .empty;
    var keys = fields.iterator();
    var index: usize = 0;
    while (keys.next()) |entry| : (index += 1) {
        const raw = entry.key_ptr.*;
        const label = try concat3(arena, "workspaces[\"", raw, "\"]");
        const folder = try normalizeFolder(arena, diagnostic, home, raw, label);
        const slot = try folders.getOrPut(arena, folder);
        if (slot.found_existing) return failLabel(arena, diagnostic, label, ": duplicate folder");
        const text = switch (entry.value_ptr.*) {
            .string => |string| string,
            else => return failLabel(arena, diagnostic, label, ": must be a runner string"),
        };
        workspaces[index] = .{
            .folder = folder,
            .target = try parseTarget(arena, diagnostic, profiles, text, label),
        };
    }
    return workspaces;
}

fn normalizeFolder(
    arena: std.mem.Allocator,
    diagnostic: *Diagnostic,
    home: []const u8,
    raw: []const u8,
    label: []const u8,
) ParseError![]const u8 {
    const expanded = try expandHome(arena, diagnostic, home, raw, label);
    if (!std.mem.startsWith(u8, expanded, "/")) {
        return failLabel(arena, diagnostic, label, ": folder must be absolute or start with ~/");
    }
    var folder: std.ArrayList(u8) = .empty;
    var parts = std.mem.splitScalar(u8, expanded, '/');
    while (parts.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..")) {
            return failLabel(arena, diagnostic, label, ": folder must not contain .. segments");
        }
        try folder.append(arena, '/');
        try folder.appendSlice(arena, part);
    }
    if (folder.items.len == 0) return "/";
    return folder.items;
}

fn parseTarget(
    arena: std.mem.Allocator,
    diagnostic: *Diagnostic,
    profiles: []const Profile,
    text: []const u8,
    label: []const u8,
) ParseError!Target {
    if (std.mem.eql(u8, text, "local")) return .{ .placement = .local };
    if (std.mem.eql(u8, text, "remote")) return .{ .placement = .remote };
    if (std.mem.eql(u8, text, "isolated")) return .{ .placement = .isolated };
    const isolated_prefix = "isolated:";
    if (!std.mem.startsWith(u8, text, isolated_prefix)) {
        return failParts(arena, diagnostic, &.{ label, ": unknown runner \"", text, "\"" });
    }
    const name = text[isolated_prefix.len..];
    if (!command_environment.isProfileName(name)) {
        return failParts(arena, diagnostic, &.{ label, ": profile name \"", name, comptime std.fmt.comptimePrint("\" must be 1 to {d} characters of a-z, 0-9, _, or -", .{command_environment.max_profile_name_len}) });
    }
    if (std.mem.eql(u8, name, command_environment.default_profile_name)) return .{ .placement = .isolated };
    if (!hasProfile(profiles, name)) {
        return failParts(arena, diagnostic, &.{ label, ": profile \"", name, "\" is not in profiles" });
    }
    return .{ .placement = .isolated, .profile = name };
}

fn hasProfile(profiles: []const Profile, name: []const u8) bool {
    for (profiles) |profile| {
        if (std.mem.eql(u8, profile.name, name)) return true;
    }
    return false;
}

fn parseEnv(arena: std.mem.Allocator, diagnostic: *Diagnostic, value: std.json.Value) ParseError![]const []const u8 {
    const names = try stringArray(arena, diagnostic, value, "env");
    var seen: std.array_hash_map.String(void) = .empty;
    for (names, 0..) |name, index| {
        if (name.len > max_env_name_len) {
            return failIndex(arena, diagnostic, "env", index, ": longer than 64 characters");
        }
        if (!isEnvName(name)) {
            return failIndexQuoted(arena, diagnostic, "env", index, ": \"", name, "\" is not an environment variable name");
        }
        if (contains(&vercel_token_names, name)) {
            return failIndexQuoted(arena, diagnostic, "env", index, ": \"", name, "\" is a Vercel token name, and env refuses it");
        }
        const slot = try seen.getOrPut(arena, name);
        if (slot.found_existing) return failIndexQuoted(arena, diagnostic, "env", index, ": duplicate \"", name, "\"");
    }
    return names;
}

fn parseRemote(arena: std.mem.Allocator, diagnostic: *Diagnostic, value: std.json.Value) ParseError!Remote {
    const fields = switch (value) {
        .object => |map| map,
        else => return fail(diagnostic, "remote: must be an object"),
    };
    var keys = fields.iterator();
    while (keys.next()) |entry| {
        const key = entry.key_ptr.*;
        if (!contains(&remote_keys, key)) return failDotKey(arena, diagnostic, "remote", key, ": unknown key");
    }
    const backend = try requiredString(arena, diagnostic, fields, "remote", "backend");
    if (!std.mem.eql(u8, backend, "vercel")) return fail(diagnostic, "remote.backend: must be \"vercel\"");
    return .{
        .team_id = try requiredString(arena, diagnostic, fields, "remote", "team_id"),
        .team_slug = try requiredString(arena, diagnostic, fields, "remote", "team_slug"),
        .project_id = try requiredString(arena, diagnostic, fields, "remote", "project_id"),
        .project_name = try requiredString(arena, diagnostic, fields, "remote", "project_name"),
        .user_id = try requiredString(arena, diagnostic, fields, "remote", "user_id"),
        .confirmed_at = try requiredString(arena, diagnostic, fields, "remote", "confirmed_at"),
    };
}

fn parseFolderPaths(
    arena: std.mem.Allocator,
    diagnostic: *Diagnostic,
    home: []const u8,
    field: []const u8,
    value: std.json.Value,
) ParseError![]const FolderPaths {
    const fields = switch (value) {
        .object => |map| map,
        else => return failLabel(arena, diagnostic, field, ": must be an object"),
    };
    const lists = try arena.alloc(FolderPaths, fields.count());
    var folders: std.array_hash_map.String(void) = .empty;
    var keys = fields.iterator();
    var index: usize = 0;
    while (keys.next()) |entry| : (index += 1) {
        const raw = entry.key_ptr.*;
        const label = try concatParts(arena, &.{ field, "[\"", raw, "\"]" });
        const folder = try normalizeFolder(arena, diagnostic, home, raw, label);
        const slot = try folders.getOrPut(arena, folder);
        if (slot.found_existing) return failLabel(arena, diagnostic, label, ": duplicate folder");
        const paths = try parsePaths(arena, diagnostic, entry.value_ptr.*, label);
        lists[index] = .{ .folder = folder, .paths = paths };
    }
    return lists;
}

fn parsePaths(
    arena: std.mem.Allocator,
    diagnostic: *Diagnostic,
    value: std.json.Value,
    label: []const u8,
) ParseError![]const []const u8 {
    const paths = try stringArray(arena, diagnostic, value, label);
    if (paths.len > max_path_entries) {
        return failLabel(arena, diagnostic, label, comptime std.fmt.comptimePrint(": must have at most {d} entries", .{max_path_entries}));
    }
    for (paths, 0..) |path, index| {
        const item_label = try indexLabel(arena, label, index);
        try validatePath(arena, diagnostic, path, item_label);
    }
    return paths;
}

pub fn validatePath(arena: std.mem.Allocator, diagnostic: *Diagnostic, text: []const u8, label: []const u8) ParseError!void {
    if (text.len == 0) return failLabel(arena, diagnostic, label, ": must not be empty");
    if (text.len > max_path_bytes) {
        return failLabel(arena, diagnostic, label, comptime std.fmt.comptimePrint(": longer than {d} bytes", .{max_path_bytes}));
    }
    if (std.mem.startsWith(u8, text, "/")) return failLabel(arena, diagnostic, label, ": must be a relative path");
    if (std.mem.endsWith(u8, text, "/")) return failLabel(arena, diagnostic, label, ": must not end with /");
    var parts = std.mem.splitScalar(u8, text, '/');
    while (parts.next()) |part| {
        if (part.len == 0) return failLabel(arena, diagnostic, label, ": must not contain empty segments");
        if (std.mem.eql(u8, part, ".")) return failLabel(arena, diagnostic, label, ": must not contain . segments");
        if (std.mem.eql(u8, part, "..")) return failLabel(arena, diagnostic, label, ": must not contain .. segments");
        if (std.ascii.eqlIgnoreCase(part, ".git")) {
            return failLabel(arena, diagnostic, label, ": must not contain a .git component");
        }
    }
}

fn parseVcpus(diagnostic: *Diagnostic, value: std.json.Value) ParseError!u8 {
    const number: i64 = switch (value) {
        .integer => |int| int,
        else => return fail(diagnostic, "vcpus: must be 1, 2, 4, 6, or 8"),
    };
    switch (number) {
        1, 2, 4, 6, 8 => return @intCast(number),
        else => return fail(diagnostic, "vcpus: must be 1, 2, 4, 6, or 8"),
    }
}

fn stringArray(
    arena: std.mem.Allocator,
    diagnostic: *Diagnostic,
    value: std.json.Value,
    label: []const u8,
) ParseError![][]const u8 {
    const items = switch (value) {
        .array => |array| array.items,
        else => return failLabel(arena, diagnostic, label, ": must be an array of strings"),
    };
    const out = try arena.alloc([]const u8, items.len);
    for (items, 0..) |item, index| {
        out[index] = switch (item) {
            .string => |text| text,
            else => return failIndex(arena, diagnostic, label, index, ": must be a string"),
        };
    }
    return out;
}

fn requiredString(
    arena: std.mem.Allocator,
    diagnostic: *Diagnostic,
    fields: std.json.ObjectMap,
    label: []const u8,
    key: []const u8,
) ParseError![]const u8 {
    const value = fields.get(key) orelse return failDotKey(arena, diagnostic, label, key, ": required");
    return switch (value) {
        .string => |text| text,
        else => return failDotKey(arena, diagnostic, label, key, ": must be a string"),
    };
}

fn expandHome(
    arena: std.mem.Allocator,
    diagnostic: *Diagnostic,
    home: []const u8,
    text: []const u8,
    label: []const u8,
) ParseError![]const u8 {
    if (!std.mem.startsWith(u8, text, "~/")) return text;
    if (home.len == 0) return failLabel(arena, diagnostic, label, ": ~/ needs a home folder");
    return concat3(arena, std.mem.trimEnd(u8, home, "/"), "/", text[2..]);
}

fn isEnvName(name: []const u8) bool {
    if (name.len == 0) return false;
    for (name, 0..) |byte, index| {
        const valid = switch (byte) {
            'A'...'Z', 'a'...'z', '_' => true,
            '0'...'9' => index > 0,
            else => false,
        };
        if (!valid) return false;
    }
    return true;
}

fn contains(list: []const []const u8, text: []const u8) bool {
    for (list) |item| {
        if (std.mem.eql(u8, item, text)) return true;
    }
    return false;
}

fn fail(diagnostic: *Diagnostic, message: []const u8) ParseError {
    diagnostic.message = message;
    return error.InvalidSandboxConfig;
}

noinline fn concatParts(arena: std.mem.Allocator, parts: []const []const u8) std.mem.Allocator.Error![]u8 {
    return std.mem.concat(arena, u8, parts);
}

noinline fn concat3(arena: std.mem.Allocator, a: []const u8, b: []const u8, c: []const u8) std.mem.Allocator.Error![]u8 {
    return concatParts(arena, &.{ a, b, c });
}

noinline fn indexLabel(arena: std.mem.Allocator, prefix: []const u8, index: usize) std.mem.Allocator.Error![]u8 {
    return fmt_rt.allocPrint(arena, "{s}[{d}]", .{ prefix, index });
}

noinline fn failParts(arena: std.mem.Allocator, diagnostic: *Diagnostic, parts: []const []const u8) ParseError {
    diagnostic.message = concatParts(arena, parts) catch return error.OutOfMemory;
    return error.InvalidSandboxConfig;
}

noinline fn failLabel(arena: std.mem.Allocator, diagnostic: *Diagnostic, label: []const u8, suffix: []const u8) ParseError {
    return failParts(arena, diagnostic, &.{ label, suffix });
}

noinline fn failDotKey(arena: std.mem.Allocator, diagnostic: *Diagnostic, label: []const u8, key: []const u8, suffix: []const u8) ParseError {
    return failParts(arena, diagnostic, &.{ label, ".", key, suffix });
}

noinline fn failIndex(arena: std.mem.Allocator, diagnostic: *Diagnostic, prefix: []const u8, index: usize, suffix: []const u8) ParseError {
    const label = indexLabel(arena, prefix, index) catch return error.OutOfMemory;
    return failLabel(arena, diagnostic, label, suffix);
}

noinline fn failIndexQuoted(
    arena: std.mem.Allocator,
    diagnostic: *Diagnostic,
    prefix: []const u8,
    index: usize,
    mid: []const u8,
    word: []const u8,
    suffix: []const u8,
) ParseError {
    const label = indexLabel(arena, prefix, index) catch return error.OutOfMemory;
    return failParts(arena, diagnostic, &.{ label, mid, word, suffix });
}
