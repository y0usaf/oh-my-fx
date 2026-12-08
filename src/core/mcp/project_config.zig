const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const mcp_contract = @import("mcp_contract.zig");
const http_config = @import("http_config.zig");
const text_utils = @import("../shared/text_utils.zig");
const mem_utils = @import("../shared/mem_utils.zig");

const Allocator = std.mem.Allocator;
const McpAuthConfig = mcp_contract.McpAuthConfig;
const McpEnvVar = mcp_contract.McpEnvVar;
const McpHttpHeader = mcp_contract.McpHttpHeader;
const McpHttpHeaderEnv = mcp_contract.McpHttpHeaderEnv;
const McpServerConfig = mcp_contract.McpServerConfig;
const McpTransport = mcp_contract.McpTransport;

pub const enabled_servers_key = "enabledMcpjsonServers";
pub const disabled_servers_key = "disabledMcpjsonServers";
pub const enable_all_key = "enableAllProjectMcpServers";

pub const ProjectMcpChoices = struct {
    enable_all: bool = false,
    approved: [][]u8 = &.{},
    rejected: [][]u8 = &.{},

    pub fn deinit(self: *ProjectMcpChoices, alloc: Allocator) void {
        freeOwnedStrings(alloc, self.approved);
        freeOwnedStrings(alloc, self.rejected);
        self.* = undefined;
    }
};

pub const ProjectMcpAction = union(enum) {
    approve: []const u8,
    reject: []const u8,
    approve_all,
    revoke_all,
    reset,
};

pub const ProjectMcpTransition = struct {
    choices: ProjectMcpChoices,
    authority_reduced: bool,
};

pub const ParsePolicy = struct {
    source: mcp_contract.ConfigSource,
    scope: mcp_contract.ConfigScope,
    force_optional: bool = false,
    allow_stored_credentials: bool = false,
    allow_authorization_header: bool = false,
    workspace_admission: ?mcp_contract.WorkspaceAdmission = null,
};

const ParsedTimeouts = struct {
    startup_ms: u32,
    operation_ms: u32,
};

pub const WorkspaceDiagnosticCause = enum {
    invalid_json,
    root_must_be_object,
    servers_must_be_object,
    invalid_entry,
    missing_environment_variable,
    environment_expansion_limit_exceeded,
    approved_rejected_overlap,
    ignored_alias,
    ignored_key,
    misspelled_key,
    mod_clash,
};

pub const IgnoredKey = enum { required, restart_limit };

pub const WorkspaceEnvironmentField = enum {
    command,
    argument,
    environment,
    http_header,
};

pub const EntryProblem = enum {
    not_object,
    url_without_type,
    command,
    type,
    url,
    url_insecure,
    url_credentials,
    url_fragment,
    url_space_or_control,
    url_no_host,
    url_scheme,
    headers,
    authorization,
    oauth,
    env,
    bearer_token_env,
    enabled,
    shared,
    required,
    startup_timeout_ms,
    operation_timeout_ms,
    restart_limit,
    variable,
    name,
    other,
};

fn noteInvalidEntry(alloc: Allocator, notes: *std.ArrayList(WorkspaceDiagnostic), profile: bool, name: []const u8, err: anyerror, value: std.json.Value) Allocator.Error!void {
    const owned = try alloc.dupe(u8, name);
    errdefer alloc.free(owned);
    try notes.append(alloc, .{ .profile = profile, .server_name = owned, .cause = .invalid_entry, .problem = entryProblemOf(err, value) });
}

pub fn entryProblemOf(err: anyerror, value: std.json.Value) EntryProblem {
    if (err == error.McpConfigInvalidUrl) if (urlProblem(value)) |problem| return problem;
    return entryProblem(err);
}

fn urlProblem(value: std.json.Value) ?EntryProblem {
    if (value != .object) return null;
    const url = value.object.get("url") orelse return null;
    if (url != .string) return null;
    http_config.validateEndpoint(url.string) catch |err| return switch (err) {
        error.InsecureEndpoint => .url_insecure,
        error.EndpointHasCredentials => .url_credentials,
        error.EndpointHasFragment => .url_fragment,
        error.EndpointHasSpaceOrControl => .url_space_or_control,
        error.EndpointNoHost => .url_no_host,
        error.EndpointScheme => .url_scheme,
        error.InvalidEndpoint => null,
    };
    return null;
}

fn entryProblem(err: anyerror) EntryProblem {
    return switch (err) {
        error.McpConfigServerMustBeObject => .not_object,
        error.McpConfigUrlWithoutType => .url_without_type,
        error.McpConfigInvalidCommand => .command,
        error.McpConfigInvalidType => .type,
        error.McpConfigMissingUrl, error.McpConfigInvalidUrl => .url,
        error.McpConfigInvalidHeaders => .headers,
        error.McpConfigAuthorizationHeader => .authorization,
        error.McpConfigInvalidOAuth => .oauth,
        error.McpConfigInvalidEnvironment => .env,
        error.McpConfigInvalidBearerEnvironment => .bearer_token_env,
        error.McpConfigInvalidEnabled => .enabled,
        error.McpConfigInvalidShared => .shared,
        error.McpConfigInvalidRequired => .required,
        error.McpConfigInvalidStartupTimeout => .startup_timeout_ms,
        error.McpConfigInvalidOperationTimeout => .operation_timeout_ms,
        error.McpConfigInvalidRestartLimit => .restart_limit,
        else => .other,
    };
}

pub const WorkspaceDiagnostic = struct {
    profile: bool = false,
    mod_name: ?[]u8 = null,
    mod_list: ?[]u8 = null,
    server_name: ?[]u8 = null,
    environment_variable: ?[]u8 = null,
    environment_field: ?WorkspaceEnvironmentField = null,
    problem: ?EntryProblem = null,
    ignored_key: ?IgnoredKey = null,
    misspelled: ?MisspelledKey = null,
    cause: WorkspaceDiagnosticCause,

    pub fn deinit(self: *WorkspaceDiagnostic, alloc: Allocator) void {
        if (self.mod_name) |mod_name| alloc.free(mod_name);
        if (self.mod_list) |mod_list| alloc.free(mod_list);
        if (self.server_name) |name| alloc.free(name);
        if (self.environment_variable) |name| alloc.free(name);
        self.* = undefined;
    }
};

pub fn renderWorkspaceDiagnostic(
    alloc: Allocator,
    diagnostic: WorkspaceDiagnostic,
) ![]u8 {
    var encoded_server = try text_utils.encodeTerminalSafe(
        alloc,
        diagnostic.server_name orelse "unknown",
        160,
    );
    defer encoded_server.deinit(alloc);
    const file = try diagnosticFileAlloc(alloc, diagnostic);
    defer alloc.free(file);
    if (diagnostic.cause == .missing_environment_variable) {
        var encoded_variable = try text_utils.encodeTerminalSafe(
            alloc,
            diagnostic.environment_variable orelse "unknown",
            max_rendered_environment_name_bytes,
        );
        defer encoded_variable.deinit(alloc);
        const field = if (diagnostic.environment_field) |value|
            @tagName(value)
        else
            "value";
        return fmt_rt.allocPrint(
            alloc,
            "{s} server '{s}' field {s} requires environment variable '{s}'; set it or use ${{{s}:-default}}.",
            .{
                file,
                encoded_server.bytes,
                field,
                encoded_variable.bytes,
                encoded_variable.bytes,
            },
        );
    }
    if (diagnostic.cause == .ignored_key) return fmt_rt.allocPrint(
        alloc,
        "{s} server '{s}' sets \"{s}\", which fx ignores; remove it.",
        .{ file, encoded_server.bytes, @tagName(diagnostic.ignored_key orelse .required) },
    );
    if (diagnostic.cause == .misspelled_key) {
        const misspelled = diagnostic.misspelled orelse return alloc.dupe(u8, "the profile has a key that looks like a misspelling of its servers key.");
        const words = try misspelledWords(alloc, misspelled);
        defer alloc.free(words);
        return fmt_rt.allocPrint(alloc, "{s}: {s}.", .{ file, words });
    }
    if (diagnostic.cause == .mod_clash) return fmt_rt.allocPrint(
        alloc,
        "MCP server '{s}' is defined by multiple mods ({s}), so neither loads.",
        .{ encoded_server.bytes, diagnostic.mod_list orelse "multiple mods" },
    );
    const why: []const u8 = if (diagnostic.cause == .invalid_entry) entryProblemWords(diagnostic.problem orelse .other) else if (diagnostic.cause == .ignored_alias)
        "the file has both \"mcp\" and \"mcpServers\", and fx reads only \"mcp\"; merge them into one"
    else
        @tagName(diagnostic.cause);
    return fmt_rt.allocPrint(
        alloc,
        "{s} server '{s}' was skipped: {s}.",
        .{ file, encoded_server.bytes, why },
    );
}

pub fn entryProblemWords(problem: EntryProblem) []const u8 {
    return switch (problem) {
        .not_object => "it isn't a JSON object",
        .url_without_type => "it has a \"url\" but no \"type\"; add \"type\": \"http\"",
        .command => "it needs a \"command\", with any \"args\" as strings",
        .variable => "a ${...} in it isn't valid",
        .name => "its name has a character fx won't print",
        .authorization => "fx won't send its Authorization header; put the token in \"bearer_token_env\", or sign in with login",
        .url_insecure => "fx uses plain http only for localhost, 127.0.0.1 and [::1]; use https",
        .url_credentials => "its \"url\" has a user name or password in it; remove it",
        .url_fragment => "its \"url\" has a #fragment; remove it",
        .url_space_or_control => "its \"url\" has a space or control character in it; remove it, or write a space as %20",
        .url_no_host => "its \"url\" has no host name",
        .url_scheme => "its \"url\" must start with https:// (or http:// for localhost)",
        .other => "fx can't read it",
        inline else => |field| "its \"" ++ @tagName(field) ++ "\" isn't valid",
    };
}

pub fn noteIgnoredKeys(
    alloc: Allocator,
    notes: *std.ArrayList(WorkspaceDiagnostic),
    configs: []const McpServerConfig,
) Allocator.Error!void {
    for (configs) |c| {
        const keys = [_]?IgnoredKey{
            if (c.required) .required else null,
            if (c.restart_limit != mcp_contract.default_restart_limit) .restart_limit else null,
        };
        for (keys) |maybe| if (maybe) |key| {
            const owned = try alloc.dupe(u8, c.name);
            errdefer alloc.free(owned);
            const owned_mod = if (c.mod_name) |m| try alloc.dupe(u8, m) else null;
            errdefer if (owned_mod) |m| alloc.free(m);
            try notes.append(alloc, .{ .profile = c.source != .workspace, .mod_name = owned_mod, .server_name = owned, .cause = .ignored_key, .ignored_key = key });
        };
    }
}

fn diagnosticFileAlloc(alloc: Allocator, diagnostic: WorkspaceDiagnostic) Allocator.Error![]u8 {
    if (diagnostic.mod_name) |mod_name| {
        var encoded_mod = try text_utils.encodeTerminalSafe(alloc, mod_name, 160);
        defer encoded_mod.deinit(alloc);
        return fmt_rt.allocPrint(alloc, "{s}/mods/{s}/mod.json", .{ profile_paths.displayRoot(), encoded_mod.bytes });
    }
    return alloc.dupe(u8, if (diagnostic.profile) profile_paths.displayText("~/.fx/mcp.json") else ".mcp.json");
}

pub const WorkspaceParseResult = struct {
    configs: std.ArrayList(McpServerConfig) = .empty,
    diagnostics: std.ArrayList(WorkspaceDiagnostic) = .empty,

    pub fn deinit(self: *WorkspaceParseResult, alloc: Allocator) void {
        for (self.configs.items) |*config| config.deinit(alloc);
        self.configs.deinit(alloc);
        for (self.diagnostics.items) |*diagnostic| diagnostic.deinit(alloc);
        self.diagnostics.deinit(alloc);
        self.* = undefined;
    }
};

pub const ProfileDiagnostic = mcp_contract.ProfileConfigWarning;

pub const ProfileParseResult = struct {
    configs: std.ArrayList(McpServerConfig) = .empty,
    diagnostic: ?ProfileDiagnostic = null,

    pub fn deinit(self: *ProfileParseResult, alloc: Allocator) void {
        deinitConfigs(alloc, &self.configs);
        self.* = undefined;
    }
};

const max_profile_root_scan_entries: usize = 64;
const max_profile_child_scan_entries: usize = 64;
const max_profile_key_bytes: usize = mcp_contract.max_profile_config_warning_key_bytes;

const max_misspelled_key_words_bytes: usize = 160;

pub const MisspelledKey = struct {
    key_bytes: [max_profile_key_bytes]u8 = undefined,
    key_len: u8 = 0,
    real_is_mcp: bool = false,
    cut: bool = false,

    fn init(key_text: []const u8, real_is_mcp: bool) MisspelledKey {
        var result: MisspelledKey = .{ .real_is_mcp = real_is_mcp };
        var len = @min(key_text.len, max_profile_key_bytes);
        if (len < key_text.len) {
            result.cut = true;
            while (len > 0 and (key_text[len] & 0xC0) == 0x80) len -= 1;
        }
        @memcpy(result.key_bytes[0..len], key_text[0..len]);
        result.key_len = @intCast(len);
        return result;
    }

    pub fn key(self: *const MisspelledKey) []const u8 {
        return self.key_bytes[0..self.key_len];
    }

    pub fn real(self: MisspelledKey) []const u8 {
        return if (self.real_is_mcp) "mcp" else "mcpServers";
    }
};

pub fn misspelledWords(alloc: Allocator, misspelled: MisspelledKey) Allocator.Error![]u8 {
    var encoded = try text_utils.encodeTerminalSafe(alloc, misspelled.key(), max_misspelled_key_words_bytes);
    defer encoded.deinit(alloc);
    const real = misspelled.real();
    if (misspelled.cut or encoded.truncated) return fmt_rt.allocPrint(
        alloc,
        "the key that starts with \"{s}\" looks like a misspelling of \"{s}\", so fx doesn't read it. Move its servers into \"{s}\", then delete that key",
        .{ encoded.bytes, real, real },
    );
    return fmt_rt.allocPrint(
        alloc,
        "the key \"{s}\" looks like a misspelling of \"{s}\", so fx doesn't read it. Move its servers into \"{s}\", then delete \"{s}\"",
        .{ encoded.bytes, real, real, encoded.bytes },
    );
}

const SuspiciousKeyScan = union(enum) {
    clear,
    found: struct {
        key: []const u8,
        additional_matches: usize,
    },
    indeterminate,
};

pub fn parseProfileJson(alloc: Allocator, json_text: []const u8) !std.ArrayList(McpServerConfig) {
    return parseProfileServers(alloc, json_text, null);
}

pub fn parseProfileServers(alloc: Allocator, json_text: []const u8, skipped: ?*std.ArrayList(WorkspaceDiagnostic)) !std.ArrayList(McpServerConfig) {
    var result = try parseProfileDocument(alloc, json_text, skipped);
    defer result.deinit(alloc);
    const configs = result.configs;
    result.configs = .empty;
    return configs;
}

inline fn failProfileParse(err: anytype) @TypeOf(err)!ProfileParseResult {
    return @errorCast(failProfileParseDynamic(err));
}

noinline fn failProfileParseDynamic(err: anyerror) anyerror!ProfileParseResult {
    return err;
}

pub fn parseProfileDocument(alloc: Allocator, json_text: []const u8, skipped: ?*std.ArrayList(WorkspaceDiagnostic)) !ProfileParseResult {
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, json_text, .{}) catch |err| switch (err) {
        error.OutOfMemory => return failProfileParse(error.OutOfMemory),
        else => return failProfileParse(error.McpConfigInvalidJson),
    };
    defer parsed.deinit();
    if (parsed.value != .object) return failProfileParse(error.McpConfigRootMustBeObject);

    const object = parsed.value.object;
    const canonical = object.get("mcp");
    const alias = object.get("mcpServers");
    const real_is_mcp = canonical != null;
    if (canonical orelse alias) |servers| {
        var result = ProfileParseResult{ .configs = try parseProfileServerMap(alloc, servers, .{
            .source = .profile,
            .scope = .profile,
            .allow_stored_credentials = true,
        }, skipped) };
        errdefer result.deinit(alloc);
        switch (scanSuspiciousProfileKeys(object)) {
            .clear => if (canonical != null and alias != null and profileAliasIsNonEmpty(alias.?)) {
                result.diagnostic = ProfileDiagnostic.init(
                    .ignored_mcp_servers_alias,
                    "mcpServers",
                    0,
                );
                if (skipped) |notes| try noteIgnoredAlias(alloc, notes, canonical.?, alias.?);
            },
            .found => |found| {
                result.diagnostic = ProfileDiagnostic.init(
                    .suspicious_server_key,
                    found.key,
                    found.additional_matches,
                );
                if (skipped) |notes| try noteMisspelledKey(alloc, notes, found.key, real_is_mcp);
            },
            .indeterminate => {
                result.diagnostic = ProfileDiagnostic.init(
                    .suspicious_key_scan_indeterminate,
                    null,
                    0,
                );
            },
        }
        return result;
    }

    return switch (scanSuspiciousProfileKeys(object)) {
        .clear => .{},
        .found => |found| blk: {
            if (skipped) |notes| try noteMisspelledKey(alloc, notes, found.key, real_is_mcp);
            break :blk .{
                .diagnostic = ProfileDiagnostic.init(
                    .suspicious_server_key,
                    found.key,
                    found.additional_matches,
                ),
            };
        },
        .indeterminate => .{
            .diagnostic = ProfileDiagnostic.init(
                .suspicious_key_scan_indeterminate,
                null,
                0,
            ),
        },
    };
}

pub fn parseProfileServerMap(
    alloc: Allocator,
    servers: std.json.Value,
    policy: ParsePolicy,
    skipped: ?*std.ArrayList(WorkspaceDiagnostic),
) !std.ArrayList(McpServerConfig) {
    if (servers != .object) return error.McpConfigServersMustBeObject;

    var configs: std.ArrayList(McpServerConfig) = .empty;
    errdefer deinitConfigs(alloc, &configs);
    var it = servers.object.iterator();
    while (it.next()) |entry| {
        const config = parseServerEntry(alloc, entry.key_ptr.*, entry.value_ptr.*, policy) catch |err| {
            const notes = skipped orelse return err;
            if (err == error.OutOfMemory) return error.OutOfMemory;
            try noteInvalidEntry(alloc, notes, policy.source != .workspace, entry.key_ptr.*, err, entry.value_ptr.*);
            continue;
        };
        configs.append(alloc, config) catch |err| {
            var mutable = config;
            mutable.deinit(alloc);
            return err;
        };
    }
    return configs;
}

fn noteMisspelledKey(
    alloc: Allocator,
    notes: *std.ArrayList(WorkspaceDiagnostic),
    key_text: []const u8,
    real_is_mcp: bool,
) Allocator.Error!void {
    try notes.append(alloc, .{ .profile = true, .cause = .misspelled_key, .misspelled = MisspelledKey.init(key_text, real_is_mcp) });
}

fn noteIgnoredAlias(
    alloc: Allocator,
    notes: *std.ArrayList(WorkspaceDiagnostic),
    canonical: std.json.Value,
    alias: std.json.Value,
) !void {
    if (alias != .object) return;
    for (alias.object.keys()) |name| {
        if (canonical == .object and canonical.object.contains(name)) continue;
        const owned = try alloc.dupe(u8, name);
        errdefer alloc.free(owned);
        try notes.append(alloc, .{ .profile = true, .server_name = owned, .cause = .ignored_alias });
    }
}

fn profileAliasIsNonEmpty(value: std.json.Value) bool {
    return switch (value) {
        .object => value.object.count() > 0,
        .array => value.array.items.len > 0,
        .string => value.string.len > 0,
        .null => false,
        else => true,
    };
}

fn scanSuspiciousProfileKeys(object: std.json.ObjectMap) SuspiciousKeyScan {
    if (object.count() > max_profile_root_scan_entries) return .indeterminate;

    var first: ?[]const u8 = null;
    var additional_matches: usize = 0;
    var it = object.iterator();
    while (it.next()) |entry| {
        const key = entry.key_ptr.*;
        const value = entry.value_ptr.*;
        if (std.mem.eql(u8, key, "mcp") or std.mem.eql(u8, key, "mcpServers")) continue;
        if (key.len > max_profile_key_bytes) {
            if (serverMapShape(value) != .clear) return .indeterminate;
            continue;
        }
        if (!isSuspiciousNormalizedKey(key)) continue;
        switch (serverMapShape(value)) {
            .clear => {},
            .match => {
                if (first == null) {
                    first = key;
                } else {
                    additional_matches += 1;
                }
            },
            .indeterminate => return .indeterminate,
        }
    }
    if (first) |key| return .{ .found = .{
        .key = key,
        .additional_matches = additional_matches,
    } };
    return .clear;
}

const ServerMapShape = enum { clear, match, indeterminate };

fn serverMapShape(value: std.json.Value) ServerMapShape {
    if (value != .object) return .clear;
    var inspected: usize = 0;
    var it = value.object.iterator();
    while (it.next()) |entry| {
        if (inspected == max_profile_child_scan_entries) return .indeterminate;
        inspected += 1;
        if (serverEntryShape(entry.value_ptr.*)) return .match;
    }
    return .clear;
}

fn serverEntryShape(value: std.json.Value) bool {
    if (value != .object) return false;
    if (value.object.get("command")) |command| {
        if (command == .string or command == .array) return true;
    }
    if (value.object.get("url")) |url| if (url == .string) return true;
    if (value.object.get("type")) |kind| {
        if (kind != .string) return false;
        return std.mem.eql(u8, kind.string, "local") or
            std.mem.eql(u8, kind.string, "stdio") or
            std.mem.eql(u8, kind.string, "http") or
            std.mem.eql(u8, kind.string, "streamable-http") or
            std.mem.eql(u8, kind.string, "sse");
    }
    return false;
}

fn isSuspiciousNormalizedKey(raw: []const u8) bool {
    var normalized: [32]u8 = undefined;
    var len: usize = 0;
    for (raw) |byte| {
        if (!std.ascii.isAlphanumeric(byte)) continue;
        if (len == normalized.len) return false;
        normalized[len] = std.ascii.toLower(byte);
        len += 1;
    }
    return isServersKeyName(normalized[0..len]);
}

fn isServersKeyName(key: []const u8) bool {
    return std.mem.eql(u8, key, "mcpserver") or
        std.mem.eql(u8, key, "mcpservers") or
        std.mem.eql(u8, key, "modelcontextprotocol") or
        std.mem.eql(u8, key, "modelcontextprotocolserver") or
        std.mem.eql(u8, key, "modelcontextprotocolservers") or
        std.mem.eql(u8, key, "servers");
}

fn holdsServers(value: std.json.Value) bool {
    if (value != .object) return false;
    var it = value.object.iterator();
    while (it.next()) |entry| if (serverEntryShape(entry.value_ptr.*)) return true;
    return false;
}

fn holdsServerNamed(value: std.json.Value, name: []const u8) bool {
    if (value != .object) return false;
    const entry = value.object.get(name) orelse return false;
    return serverEntryShape(entry);
}

pub fn misspelledKey(alloc: Allocator, text: []const u8) Allocator.Error!?MisspelledKey {
    return misspelledKeyHolding(alloc, text, null);
}

pub fn misspelledKeyHolding(alloc: Allocator, text: []const u8, name: ?[]const u8) Allocator.Error!?MisspelledKey {
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, text, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    const object = parsed.value.object;
    var it = object.iterator();
    while (it.next()) |entry| {
        const key = entry.key_ptr.*;
        if (std.mem.eql(u8, key, "mcp") or std.mem.eql(u8, key, "mcpServers")) continue;
        if (!isSuspiciousNormalizedKey(key) or !holdsServers(entry.value_ptr.*)) continue;
        if (name) |wanted| if (!holdsServerNamed(entry.value_ptr.*, wanted)) continue;
        return MisspelledKey.init(key, object.contains("mcp"));
    }
    return null;
}

pub fn entryProblemIn(alloc: Allocator, profile: bool, text: []const u8, name: []const u8) Allocator.Error!?EntryProblem {
    var environment = std.process.Environ.Map.init(alloc);
    defer environment.deinit();
    if (profile) {
        var diagnostics: std.ArrayList(WorkspaceDiagnostic) = .empty;
        defer {
            for (diagnostics.items) |*diagnostic| diagnostic.deinit(alloc);
            diagnostics.deinit(alloc);
        }
        var configs = parseProfileServers(alloc, text, &diagnostics) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return .other,
        };
        defer deinitConfigs(alloc, &configs);
        try expandProfileConfigs(alloc, &configs, &diagnostics, &environment);
        return problemOf(configs.items, diagnostics.items, name);
    }
    var approved = [_][]u8{@constCast(name)};
    var result = try parseWorkspaceJsonWithEnvironment(alloc, text, .workspace, .{ .approved = &approved }, &environment);
    defer result.deinit(alloc);
    return problemOf(result.configs.items, result.diagnostics.items, name);
}

fn problemOf(configs: []const McpServerConfig, diagnostics: []const WorkspaceDiagnostic, name: []const u8) ?EntryProblem {
    for (configs) |config| if (std.mem.eql(u8, config.name, name)) return null;
    for (diagnostics) |diagnostic| {
        const named = if (diagnostic.server_name) |n| std.mem.eql(u8, n, name) else false;
        if (!named) continue;
        switch (diagnostic.cause) {
            .invalid_entry => return diagnostic.problem orelse .other,
            .missing_environment_variable, .environment_expansion_limit_exceeded => return null,
            else => {},
        }
    }
    return .other;
}

pub fn parseWorkspaceJson(
    alloc: Allocator,
    json_text: []const u8,
    scope: mcp_contract.ConfigScope,
    choices: ProjectMcpChoices,
) Allocator.Error!WorkspaceParseResult {
    return parseWorkspaceJsonInternal(alloc, json_text, scope, choices);
}

pub fn parseWorkspaceJsonWithEnvironment(
    alloc: Allocator,
    json_text: []const u8,
    scope: mcp_contract.ConfigScope,
    choices: ProjectMcpChoices,
    environment: *const std.process.Environ.Map,
) Allocator.Error!WorkspaceParseResult {
    var result = try parseWorkspaceJsonInternal(alloc, json_text, scope, choices);
    errdefer result.deinit(alloc);
    try expandApprovedWorkspaceConfigs(alloc, &result, environment);
    return result;
}

fn parseWorkspaceJsonInternal(
    alloc: Allocator,
    json_text: []const u8,
    scope: mcp_contract.ConfigScope,
    choices: ProjectMcpChoices,
) Allocator.Error!WorkspaceParseResult {
    var result: WorkspaceParseResult = .{};
    errdefer result.deinit(alloc);

    var parsed = std.json.parseFromSlice(std.json.Value, alloc, json_text, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            try result.diagnostics.append(alloc, .{ .cause = .invalid_json });
            return result;
        },
    };
    defer parsed.deinit();
    if (parsed.value != .object) {
        try result.diagnostics.append(alloc, .{ .cause = .root_must_be_object });
        return result;
    }
    const servers = parsed.value.object.get("mcpServers") orelse return result;
    if (servers != .object) {
        try result.diagnostics.append(alloc, .{ .cause = .servers_must_be_object });
        return result;
    }

    var it = servers.object.iterator();
    while (it.next()) |entry| {
        const admission = resolveAdmission(entry.key_ptr.*, choices);
        const config = parseServerEntry(alloc, entry.key_ptr.*, entry.value_ptr.*, .{
            .source = .workspace,
            .scope = scope,
            .force_optional = true,
            .allow_stored_credentials = false,
            .allow_authorization_header = true,
            .workspace_admission = admission,
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                try noteInvalidEntry(alloc, &result.diagnostics, false, entry.key_ptr.*, err, entry.value_ptr.*);
                continue;
            },
        };
        result.configs.append(alloc, config) catch |err| {
            var mutable = config;
            mutable.deinit(alloc);
            return err;
        };
    }
    return result;
}

pub fn expandApprovedWorkspaceConfigs(
    alloc: Allocator,
    result: *WorkspaceParseResult,
    environment: *const std.process.Environ.Map,
) Allocator.Error!void {
    return expandConfigs(alloc, &result.configs, &result.diagnostics, environment, false);
}

pub fn expandProfileConfigs(
    alloc: Allocator,
    configs: *std.ArrayList(McpServerConfig),
    diagnostics: *std.ArrayList(WorkspaceDiagnostic),
    environment: *const std.process.Environ.Map,
) Allocator.Error!void {
    return expandConfigs(alloc, configs, diagnostics, environment, true);
}

fn expandConfigs(
    alloc: Allocator,
    configs: *std.ArrayList(McpServerConfig),
    diagnostics: *std.ArrayList(WorkspaceDiagnostic),
    environment: *const std.process.Environ.Map,
    profile: bool,
) Allocator.Error!void {
    var expansion_budget = WorkspaceExpansionBudget.init();
    var index: usize = 0;
    while (index < configs.items.len) {
        const config = &configs.items[index];
        const expands = if (profile) (config.source == .profile or config.source == .mod) else config.workspace_admission == .approved;
        if (!expands) {
            index += 1;
            continue;
        }
        const failure = try expandWorkspaceConfig(
            alloc,
            config,
            environment,
            &expansion_budget,
        ) orelse {
            index += 1;
            continue;
        };
        const server_name = try alloc.dupe(u8, config.name);
        errdefer mem_utils.free(alloc, server_name);
        const mod_name = if (config.mod_name) |m| try alloc.dupe(u8, m) else null;
        errdefer if (mod_name) |m| alloc.free(m);
        switch (failure) {
            .missing => |missing| {
                errdefer mem_utils.free(alloc, missing.variable_name);
                try diagnostics.append(alloc, .{
                    .profile = profile,
                    .mod_name = mod_name,
                    .server_name = server_name,
                    .environment_variable = missing.variable_name,
                    .environment_field = missing.field,
                    .cause = .missing_environment_variable,
                });
            },
            .invalid => try diagnostics.append(alloc, .{
                .profile = profile,
                .mod_name = mod_name,
                .server_name = server_name,
                .cause = .invalid_entry,
                .problem = .variable,
            }),
            .limit_exceeded => try diagnostics.append(alloc, .{
                .profile = profile,
                .mod_name = mod_name,
                .server_name = server_name,
                .cause = .environment_expansion_limit_exceeded,
            }),
        }
        var removed = configs.orderedRemove(index);
        removed.deinit(alloc);
    }
}

const max_rendered_environment_name_bytes: usize = 128;
const max_expanded_workspace_value_bytes: usize = 1024 * 1024;
const max_expanded_workspace_total_bytes: usize = 1024 * 1024;

const WorkspaceExpansionBudget = struct {
    remaining: usize,

    fn init() WorkspaceExpansionBudget {
        return .{ .remaining = max_expanded_workspace_total_bytes };
    }

    fn consume(self: *WorkspaceExpansionBudget, byte_count: usize) bool {
        if (byte_count > self.remaining) {
            self.remaining = 0;
            return false;
        }
        self.remaining -= byte_count;
        return true;
    }
};

const WorkspaceTemplateExpansion = union(enum) {
    expanded: []u8,
    missing: []u8,
    invalid,
    limit_exceeded,

    pub fn deinit(self: *WorkspaceTemplateExpansion, alloc: Allocator) void {
        switch (self.*) {
            .expanded, .missing => |value| alloc.free(value),
            .invalid, .limit_exceeded => {},
        }
        self.* = undefined;
    }
};

pub fn hasValidEnvTemplates(config: *const McpServerConfig) bool {
    if (config.command) |command| if (!validateTemplateSyntax(command)) return false;
    for (config.args) |argument| if (!validateTemplateSyntax(argument)) return false;
    for (config.env) |entry| if (!validateTemplateSyntax(entry.value)) return false;
    for (config.headers) |header| if (!validateTemplateSyntax(header.value)) return false;
    return true;
}

pub fn validateTemplateSyntax(input: []const u8) bool {
    var cursor: usize = 0;
    while (cursor < input.len) {
        const relative_start = std.mem.find(u8, input[cursor..], "${") orelse return true;
        const start = cursor + relative_start;
        if (start > cursor and input[start - 1] == '$') {
            cursor = start + 2;
            continue;
        }
        const expression_start = start + 2;
        const relative_end = std.mem.findScalar(u8, input[expression_start..], '}') orelse return false;
        const end = expression_start + relative_end;
        const expression = input[expression_start..end];
        const default_marker = std.mem.find(u8, expression, ":-");
        const variable_name = if (default_marker) |index| expression[0..index] else expression;
        if (!isValidEnvName(variable_name)) return false;
        cursor = end + 1;
    }
    return true;
}

fn expandWorkspaceTemplate(
    alloc: Allocator,
    input: []const u8,
    environment: *const std.process.Environ.Map,
    budget: *WorkspaceExpansionBudget,
) Allocator.Error!WorkspaceTemplateExpansion {
    var output: std.ArrayList(u8) = .empty;
    defer output.deinit(alloc);

    var cursor: usize = 0;
    while (cursor < input.len) {
        const relative_start = std.mem.find(u8, input[cursor..], "${") orelse {
            if (!try appendExpandedBytes(alloc, &output, input[cursor..], budget)) return .limit_exceeded;
            return .{ .expanded = try output.toOwnedSlice(alloc) };
        };
        const start = cursor + relative_start;
        if (start > cursor and input[start - 1] == '$') {
            if (!try appendExpandedBytes(alloc, &output, input[cursor .. start - 1], budget)) return .limit_exceeded;
            if (!try appendExpandedBytes(alloc, &output, "${", budget)) return .limit_exceeded;
            cursor = start + 2;
            continue;
        }
        if (!try appendExpandedBytes(alloc, &output, input[cursor..start], budget)) return .limit_exceeded;
        const expression_start = start + 2;
        const relative_end = std.mem.findScalar(u8, input[expression_start..], '}') orelse
            return .invalid;
        const end = expression_start + relative_end;
        const expression = input[expression_start..end];
        const default_marker = std.mem.find(u8, expression, ":-");
        const variable_name = if (default_marker) |index| expression[0..index] else expression;
        const default_value = if (default_marker) |index| expression[index + 2 ..] else null;
        if (!isValidEnvName(variable_name)) {
            return .invalid;
        }
        const replacement = environment.get(variable_name) orelse default_value orelse {
            return .{ .missing = try alloc.dupe(u8, variable_name) };
        };
        if (!try appendExpandedBytes(alloc, &output, replacement, budget)) return .limit_exceeded;
        cursor = end + 1;
    }
    return .{ .expanded = try output.toOwnedSlice(alloc) };
}

fn appendExpandedBytes(
    alloc: Allocator,
    output: *std.ArrayList(u8),
    bytes: []const u8,
    budget: *WorkspaceExpansionBudget,
) Allocator.Error!bool {
    if (output.items.len > max_expanded_workspace_value_bytes or
        bytes.len > max_expanded_workspace_value_bytes - output.items.len)
    {
        return false;
    }
    if (!budget.consume(bytes.len)) return false;
    try output.appendSlice(alloc, bytes);
    return true;
}

const WorkspaceExpansionFailure = union(enum) {
    missing: struct {
        field: WorkspaceEnvironmentField,
        variable_name: []u8,
    },
    invalid,
    limit_exceeded,
};

fn expandWorkspaceConfig(
    alloc: Allocator,
    config: *McpServerConfig,
    environment: *const std.process.Environ.Map,
    budget: *WorkspaceExpansionBudget,
) Allocator.Error!?WorkspaceExpansionFailure {
    if (config.command) |*command| {
        if (try expandOwnedConstWorkspaceValue(alloc, command, environment, .command, budget)) |failure| {
            return failure;
        }
    }
    for (@constCast(config.args)) |*argument| {
        if (try expandOwnedConstWorkspaceValue(alloc, argument, environment, .argument, budget)) |failure| {
            return failure;
        }
    }
    for (config.env) |*entry| {
        if (try expandOwnedMutableWorkspaceValue(alloc, &entry.value, environment, .environment, budget)) |failure| {
            return failure;
        }
    }
    for (config.headers) |*header| {
        if (try expandOwnedMutableWorkspaceValue(alloc, &header.value, environment, .http_header, budget)) |failure| {
            return failure;
        }
    }
    http_config.validateStaticHeaders(config.headers) catch return .invalid;
    return null;
}

fn expandOwnedConstWorkspaceValue(
    alloc: Allocator,
    value: *[]const u8,
    environment: *const std.process.Environ.Map,
    field: WorkspaceEnvironmentField,
    budget: *WorkspaceExpansionBudget,
) Allocator.Error!?WorkspaceExpansionFailure {
    var expansion = try expandWorkspaceTemplate(alloc, value.*, environment, budget);
    switch (expansion) {
        .expanded => |expanded| {
            alloc.free(value.*);
            value.* = expanded;
            expansion = undefined;
            return null;
        },
        .missing => |variable_name| {
            expansion = undefined;
            return .{ .missing = .{
                .field = field,
                .variable_name = variable_name,
            } };
        },
        .invalid => return .invalid,
        .limit_exceeded => return .limit_exceeded,
    }
}

fn expandOwnedMutableWorkspaceValue(
    alloc: Allocator,
    value: *[]u8,
    environment: *const std.process.Environ.Map,
    field: WorkspaceEnvironmentField,
    budget: *WorkspaceExpansionBudget,
) Allocator.Error!?WorkspaceExpansionFailure {
    var borrowed: []const u8 = value.*;
    const failure = try expandOwnedConstWorkspaceValue(
        alloc,
        &borrowed,
        environment,
        field,
        budget,
    );
    value.* = @constCast(borrowed);
    return failure;
}

pub fn parseChoices(
    alloc: Allocator,
    workspace_value: ?std.json.Value,
    diagnostics: *std.ArrayList(WorkspaceDiagnostic),
) !ProjectMcpChoices {
    const value = workspace_value orelse return .{};
    if (value != .object) return error.InvalidProjectMcpChoices;
    const object = value.object;
    const approved: [][]u8 = if (object.get(enabled_servers_key)) |field|
        try parseUniqueStringArray(alloc, field)
    else
        @constCast(&.{});
    var approved_owned = true;
    errdefer if (approved_owned) freeOwnedStrings(alloc, approved);
    const rejected: [][]u8 = if (object.get(disabled_servers_key)) |field|
        try parseUniqueStringArray(alloc, field)
    else
        @constCast(&.{});
    var rejected_owned = true;
    errdefer if (rejected_owned) freeOwnedStrings(alloc, rejected);
    const enable_all = if (object.get(enable_all_key)) |field| blk: {
        if (field != .bool) return error.InvalidProjectMcpChoices;
        break :blk field.bool;
    } else false;

    var normalized_approved: std.ArrayList([]u8) = .empty;
    errdefer freeOwnedList(alloc, &normalized_approved);
    try normalized_approved.ensureTotalCapacity(alloc, approved.len);
    for (approved) |name| {
        if (containsName(rejected, name)) {
            const server_name = try alloc.dupe(u8, name);
            errdefer mem_utils.free(alloc, server_name);
            try diagnostics.append(alloc, .{
                .server_name = server_name,
                .cause = .approved_rejected_overlap,
            });
            continue;
        }
        normalized_approved.appendAssumeCapacity(try alloc.dupe(u8, name));
    }
    freeOwnedStrings(alloc, approved);
    approved_owned = false;
    const normalized = try normalized_approved.toOwnedSlice(alloc);
    errdefer freeOwnedStrings(alloc, normalized);
    rejected_owned = false;
    return .{
        .enable_all = enable_all,
        .approved = normalized,
        .rejected = rejected,
    };
}

pub fn applyAction(
    alloc: Allocator,
    current: ProjectMcpChoices,
    action: ProjectMcpAction,
) !ProjectMcpTransition {
    var approved: std.ArrayList([]u8) = .empty;
    errdefer freeOwnedList(alloc, &approved);
    var rejected: std.ArrayList([]u8) = .empty;
    errdefer freeOwnedList(alloc, &rejected);

    switch (action) {
        .approve => |name| {
            try appendNamesExcept(alloc, &approved, current.approved, null);
            if (!containsName(approved.items, name)) try appendOwnedName(alloc, &approved, name);
            try appendNamesExcept(alloc, &rejected, current.rejected, name);
        },
        .reject => |name| {
            try appendNamesExcept(alloc, &approved, current.approved, name);
            try appendNamesExcept(alloc, &rejected, current.rejected, null);
            if (!containsName(rejected.items, name)) try appendOwnedName(alloc, &rejected, name);
        },
        .approve_all, .revoke_all => {
            try appendNamesExcept(alloc, &approved, current.approved, null);
            try appendNamesExcept(alloc, &rejected, current.rejected, null);
        },
        .reset => {},
    }

    const authority_reduced = switch (action) {
        .approve, .approve_all => false,
        .reject => |name| current.enable_all or containsName(current.approved, name),
        .revoke_all => current.enable_all,
        .reset => current.enable_all or current.approved.len > 0,
    };
    const approved_slice = try approved.toOwnedSlice(alloc);
    errdefer freeOwnedStrings(alloc, approved_slice);
    const rejected_slice = try rejected.toOwnedSlice(alloc);
    return .{
        .choices = .{
            .enable_all = switch (action) {
                .approve_all => true,
                .revoke_all, .reset => false,
                else => current.enable_all,
            },
            .approved = approved_slice,
            .rejected = rejected_slice,
        },
        .authority_reduced = authority_reduced,
    };
}

fn resolveAdmission(
    name: []const u8,
    choices: ProjectMcpChoices,
) mcp_contract.WorkspaceAdmission {
    if (containsName(choices.rejected, name)) return .rejected;
    if (choices.enable_all or containsName(choices.approved, name)) return .approved;
    return .pending;
}

pub fn mergeNative(
    alloc: Allocator,
    primary: *std.ArrayList(McpServerConfig),
    workspace: *std.ArrayList(McpServerConfig),
) !std.ArrayList(McpServerConfig) {
    var empty_mods: std.ArrayList(McpServerConfig) = .empty;
    return mergeNativeWithMods(alloc, primary, &empty_mods, workspace);
}

pub fn mergeNativeWithMods(
    alloc: Allocator,
    primary: *std.ArrayList(McpServerConfig),
    mod_configs: *std.ArrayList(McpServerConfig),
    workspace: *std.ArrayList(McpServerConfig),
) !std.ArrayList(McpServerConfig) {
    var merged: std.ArrayList(McpServerConfig) = .empty;
    errdefer deinitConfigs(alloc, &merged);
    try merged.ensureTotalCapacity(alloc, primary.items.len + mod_configs.items.len + workspace.items.len);
    while (primary.items.len > 0) merged.appendAssumeCapacity(primary.orderedRemove(0));
    while (mod_configs.items.len > 0) {
        var candidate = mod_configs.orderedRemove(0);
        if (configNamePresent(merged.items, candidate.name)) {
            candidate.deinit(alloc);
            continue;
        }
        merged.appendAssumeCapacity(candidate);
    }
    while (workspace.items.len > 0) {
        var candidate = workspace.orderedRemove(0);
        if (configNamePresent(merged.items, candidate.name)) {
            candidate.deinit(alloc);
            continue;
        }
        merged.appendAssumeCapacity(candidate);
    }
    return merged;
}

pub fn appendWorkspaceAfterAcpPrimary(
    alloc: Allocator,
    output: *std.ArrayList(McpServerConfig),
    workspace: *std.ArrayList(McpServerConfig),
) !void {
    const primary_len = output.items.len;
    try output.ensureUnusedCapacity(alloc, workspace.items.len);
    while (workspace.items.len > 0) {
        var candidate = workspace.orderedRemove(0);
        if (configNamePresent(output.items[0..primary_len], candidate.name)) {
            candidate.deinit(alloc);
            continue;
        }
        output.appendAssumeCapacity(candidate);
    }
}

inline fn failServerConfig(err: anytype) @TypeOf(err)!McpServerConfig {
    return @errorCast(failServerConfigDynamic(err));
}

noinline fn failServerConfigDynamic(err: anyerror) anyerror!McpServerConfig {
    return err;
}

fn parseServerEntry(
    alloc: Allocator,
    name: []const u8,
    value: std.json.Value,
    policy: ParsePolicy,
) !McpServerConfig {
    if (value != .object) return failServerConfig(error.McpConfigServerMustBeObject);
    if (!mcp_contract.sourceAllowsScope(policy.source, policy.scope) or
        !mcp_contract.sourceAllowsWorkspaceAdmission(policy.source, policy.workspace_admission))
    {
        return failServerConfig(error.McpConfigPolicyInvalid);
    }
    const object = value.object;
    const type_value = object.get("type");
    const type_string = if (type_value) |kind_value|
        (if (kind_value == .string) kind_value.string else return failServerConfig(error.McpConfigInvalidType))
    else
        "local";
    const transport: McpTransport = if (std.mem.eql(u8, type_string, "sse"))
        .sse
    else if (std.mem.eql(u8, type_string, "http") or std.mem.eql(u8, type_string, "streamable-http"))
        .http
    else
        .stdio;
    if (transport == .stdio and
        !std.mem.eql(u8, type_string, "local") and
        !std.mem.eql(u8, type_string, "stdio")) return failServerConfig(error.McpConfigInvalidType);

    const enabled = if (object.get("enabled")) |field|
        if (field == .bool) field.bool else return failServerConfig(error.McpConfigInvalidEnabled)
    else
        true;
    const shared = if (object.get("shared")) |field|
        if (field == .bool) field.bool else return failServerConfig(error.McpConfigInvalidShared)
    else
        true;
    const configured_required = if (object.get("required")) |field|
        if (field == .bool) field.bool else return failServerConfig(error.McpConfigInvalidRequired)
    else
        false;
    const required = if (policy.force_optional) false else configured_required;

    if (transport != .stdio) {
        const url_value = object.get("url") orelse return failServerConfig(error.McpConfigMissingUrl);
        if (url_value != .string) return failServerConfig(error.McpConfigInvalidUrl);
        http_config.validateEndpoint(url_value.string) catch return failServerConfig(error.McpConfigInvalidUrl);
        const timeouts = try parseTimeouts(object);
        const env = try parseSelectedEnvironment(alloc, object);
        errdefer freeEnvVars(alloc, env);
        const headers = try parseRemoteHeaders(
            alloc,
            object,
            policy.allow_authorization_header,
        );
        errdefer freeHttpHeaders(alloc, headers);
        const header_env = try parseRemoteHeaderEnv(alloc, object);
        errdefer freeHttpHeaderEnv(alloc, header_env);
        const bearer_token_env = try parseOptionalOwnedString(alloc, object, "bearer_token_env");
        errdefer if (bearer_token_env) |field| mem_utils.free(alloc, field);
        if (bearer_token_env) |field| if (!isValidEnvName(field)) return failServerConfig(error.McpConfigInvalidBearerEnvironment);
        var auth = parseProfileAuth(alloc, object) catch |err| switch (err) {
            error.OutOfMemory => return failServerConfig(error.OutOfMemory),
            else => return failServerConfig(error.McpConfigInvalidOAuth),
        };
        errdefer if (auth) |*field| field.deinit(alloc);
        const owned_name = try alloc.dupe(u8, name);
        errdefer mem_utils.free(alloc, owned_name);
        const owned_url = try alloc.dupe(u8, url_value.string);
        return .{
            .name = owned_name,
            .source = policy.source,
            .scope = policy.scope,
            .required = required,
            .transport = transport,
            .url = owned_url,
            .env = env,
            .headers = headers,
            .header_env = header_env,
            .bearer_token_env = bearer_token_env,
            .auth = auth,
            .allow_stored_credentials = policy.allow_stored_credentials,
            .enabled = enabled,
            .shared = shared,
            .workspace_admission = policy.workspace_admission,
            .startup_timeout_ms = timeouts.startup_ms,
            .operation_timeout_ms = timeouts.operation_ms,
        };
    }

    const timeouts = try parseTimeouts(object);
    const restart_limit = parseUnsignedPolicy(
        object,
        "restart_limit",
        mcp_contract.default_restart_limit,
        0,
        std.math.maxInt(u8),
    ) catch return failServerConfig(error.McpConfigInvalidRestartLimit);
    if (type_value == null and object.get("url") != null) return failServerConfig(error.McpConfigUrlWithoutType);
    const command = parseCommandSpec(alloc, object) catch |err| switch (err) {
        error.OutOfMemory => return failServerConfig(error.OutOfMemory),
        else => return failServerConfig(error.McpConfigInvalidCommand),
    };
    errdefer freeParsedCommandSpec(alloc, command);
    const env = try parseSelectedEnvironment(alloc, object);
    errdefer freeEnvVars(alloc, env);
    return .{
        .name = try alloc.dupe(u8, name),
        .source = policy.source,
        .scope = policy.scope,
        .required = required,
        .transport = .stdio,
        .command = command.command,
        .args = command.args,
        .env = env,
        .enabled = enabled,
        .shared = shared,
        .workspace_admission = policy.workspace_admission,
        .startup_timeout_ms = timeouts.startup_ms,
        .operation_timeout_ms = timeouts.operation_ms,
        .restart_limit = @intCast(restart_limit),
    };
}

fn parseTimeouts(object: std.json.ObjectMap) error{
    McpConfigInvalidStartupTimeout,
    McpConfigInvalidOperationTimeout,
}!ParsedTimeouts {
    const startup_ms = parseUnsignedPolicy(
        object,
        "startup_timeout_ms",
        mcp_contract.default_startup_timeout_ms,
        1,
        std.math.maxInt(u32),
    ) catch return error.McpConfigInvalidStartupTimeout;
    const operation_ms = parseUnsignedPolicy(
        object,
        "operation_timeout_ms",
        mcp_contract.default_operation_timeout_ms,
        1,
        std.math.maxInt(u32),
    ) catch return error.McpConfigInvalidOperationTimeout;
    return .{
        .startup_ms = @intCast(startup_ms),
        .operation_ms = @intCast(operation_ms),
    };
}

fn parseRemoteHeaders(
    alloc: Allocator,
    object: std.json.ObjectMap,
    allow_authorization: bool,
) ![]McpHttpHeader {
    const value = object.get("headers") orelse return @constCast(&.{});
    if (value != .object) return error.McpConfigInvalidHeaders;
    var headers: std.ArrayList(McpHttpHeader) = .empty;
    errdefer freeHttpHeaderList(alloc, &headers);
    try headers.ensureTotalCapacity(alloc, value.object.count());
    var it = value.object.iterator();
    while (it.next()) |entry| {
        if (entry.value_ptr.* != .string) return error.McpConfigInvalidHeaders;
        if (!allow_authorization and std.ascii.eqlIgnoreCase(entry.key_ptr.*, "authorization")) return error.McpConfigAuthorizationHeader;
        const owned_name = try alloc.dupe(u8, entry.key_ptr.*);
        errdefer mem_utils.free(alloc, owned_name);
        const owned_value = try alloc.dupe(u8, entry.value_ptr.*.string);
        headers.appendAssumeCapacity(.{ .name = owned_name, .value = owned_value });
    }
    http_config.validateStaticHeaders(headers.items) catch return error.McpConfigInvalidHeaders;
    return headers.toOwnedSlice(alloc);
}

fn parseRemoteHeaderEnv(alloc: Allocator, object: std.json.ObjectMap) ![]McpHttpHeaderEnv {
    const value = object.get("header_env") orelse return @constCast(&.{});
    if (value != .object) return error.McpConfigInvalidHeaders;
    var refs: std.ArrayList(McpHttpHeaderEnv) = .empty;
    errdefer freeHttpHeaderEnvList(alloc, &refs);
    var it = value.object.iterator();
    while (it.next()) |entry| {
        if (std.ascii.eqlIgnoreCase(entry.key_ptr.*, "authorization")) return error.McpConfigAuthorizationHeader;
        if (entry.value_ptr.* != .string or
            !isValidEnvName(entry.value_ptr.*.string)) return error.McpConfigInvalidHeaders;
        for (refs.items) |previous| {
            if (std.ascii.eqlIgnoreCase(entry.key_ptr.*, previous.name)) return error.McpConfigInvalidHeaders;
        }
        const owned_name = try alloc.dupe(u8, entry.key_ptr.*);
        errdefer mem_utils.free(alloc, owned_name);
        const owned_env = try alloc.dupe(u8, entry.value_ptr.*.string);
        errdefer mem_utils.free(alloc, owned_env);
        try refs.append(alloc, .{
            .name = owned_name,
            .env = owned_env,
        });
    }
    const validation = try alloc.alloc(McpHttpHeader, refs.items.len);
    defer alloc.free(validation);
    for (refs.items, 0..) |ref, index| validation[index] = .{ .name = ref.name, .value = @constCast("value") };
    http_config.validateStaticHeaders(validation) catch return error.McpConfigInvalidHeaders;
    return refs.toOwnedSlice(alloc);
}

fn parseProfileAuth(alloc: Allocator, object: std.json.ObjectMap) !?McpAuthConfig {
    const value = object.get("oauth") orelse return null;
    if (value != .object) return error.McpConfigInvalidOAuth;
    const auth_object = value.object;
    var auth: McpAuthConfig = .{};
    errdefer auth.deinit(alloc);
    auth.resource = try parseOptionalOwnedString(alloc, auth_object, "resource");
    auth.issuer = try parseOptionalOwnedString(alloc, auth_object, "issuer");
    auth.client_id = try parseOptionalOwnedString(alloc, auth_object, "client_id");
    auth.client_secret_env = try parseOptionalOwnedString(alloc, auth_object, "client_secret_env");
    auth.client_metadata_url = try parseOptionalOwnedString(alloc, auth_object, "client_metadata_url");
    if (auth_object.get("scopes")) |field| {
        auth.scopes = try parseStringArray(alloc, field);
        auth.scopes_configured = true;
    }
    auth.callback_port = try parseOptionalPort(auth_object, "callback_port");
    if (auth.client_secret_env) |field| {
        if (!isValidEnvName(field) or auth.client_id == null) return error.McpConfigInvalidOAuth;
    }
    if (auth.resource) |field| http_config.validateOAuthResource(field) catch return error.McpConfigInvalidOAuth;
    if (auth.client_metadata_url) |field| http_config.validateClientMetadataUrl(field) catch return error.McpConfigInvalidOAuth;
    return auth;
}

fn parseOptionalPort(object: std.json.ObjectMap, key: []const u8) !?u16 {
    const value = object.get(key) orelse return null;
    if (value != .integer) return error.McpConfigInvalidOAuth;
    if (value.integer < 1 or value.integer > 65535) return error.McpConfigInvalidOAuth;
    return @intCast(value.integer);
}

fn parseOptionalOwnedString(alloc: Allocator, object: std.json.ObjectMap, key: []const u8) !?[]u8 {
    const value = object.get(key) orelse return null;
    if (value == .null) return null;
    if (value != .string or std.mem.trim(u8, value.string, " \t\r\n").len == 0) return error.McpConfigInvalidOAuth;
    return @as(?[]u8, try alloc.dupe(u8, value.string));
}

fn isValidEnvName(value: []const u8) bool {
    if (value.len == 0 or !(std.ascii.isAlphabetic(value[0]) or value[0] == '_')) return false;
    for (value[1..]) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != '_') return false;
    return true;
}

fn parseUnsignedPolicy(
    object: std.json.ObjectMap,
    key: []const u8,
    default_value: anytype,
    min_value: u64,
    max_value: u64,
) !u64 {
    const value = object.get(key) orelse return @intCast(default_value);
    if (value != .integer or value.integer < 0) return error.McpConfigInvalidPolicy;
    const parsed = std.math.cast(u64, value.integer) orelse return error.McpConfigInvalidPolicy;
    if (parsed < min_value or parsed > max_value) return error.McpConfigInvalidPolicy;
    return parsed;
}

fn parseSelectedEnvironment(alloc: Allocator, object: std.json.ObjectMap) ![]McpEnvVar {
    const value = if (object.get("environment")) |environment|
        environment
    else
        object.get("env") orelse return @constCast(&.{});
    return parseEnvironment(alloc, value);
}

const ParsedCommandSpec = struct { command: []u8, args: [][]u8 };

fn parseCommandSpec(alloc: Allocator, object: std.json.ObjectMap) !ParsedCommandSpec {
    const command_value = object.get("command") orelse return error.McpMissingCommand;
    switch (command_value) {
        .string => {
            const args: [][]u8 = if (object.get("args")) |field|
                try parseStringArray(alloc, field)
            else
                @constCast(&.{});
            errdefer freeOwnedStrings(alloc, args);
            return .{
                .command = try alloc.dupe(u8, command_value.string),
                .args = args,
            };
        },
        .array => {
            if (command_value.array.items.len == 0 or command_value.array.items[0] != .string) {
                return error.McpMissingCommand;
            }
            const command = try alloc.dupe(u8, command_value.array.items[0].string);
            errdefer mem_utils.free(alloc, command);
            const args = try alloc.alloc([]u8, command_value.array.items.len - 1);
            errdefer mem_utils.free(alloc, args);
            var initialized: usize = 0;
            errdefer for (args[0..initialized]) |arg| mem_utils.free(alloc, arg);
            for (command_value.array.items[1..], 0..) |field, index| {
                if (field != .string) return error.McpMissingCommand;
                args[index] = try alloc.dupe(u8, field.string);
                initialized += 1;
            }
            return .{ .command = command, .args = args };
        },
        else => return error.McpMissingCommand,
    }
}

fn freeParsedCommandSpec(alloc: Allocator, spec: ParsedCommandSpec) void {
    alloc.free(spec.command);
    freeOwnedStrings(alloc, spec.args);
}

fn parseEnvironment(alloc: Allocator, value: std.json.Value) ![]McpEnvVar {
    if (value != .object) return error.McpConfigInvalidEnvironment;
    var vars: std.ArrayList(McpEnvVar) = .empty;
    errdefer {
        for (vars.items) |entry| {
            alloc.free(entry.key);
            alloc.free(entry.value);
        }
        vars.deinit(alloc);
    }
    var it = value.object.iterator();
    while (it.next()) |entry| {
        if (entry.value_ptr.* != .string) return error.McpConfigInvalidEnvironment;
        const key = try alloc.dupe(u8, entry.key_ptr.*);
        errdefer mem_utils.free(alloc, key);
        const entry_value = try alloc.dupe(u8, entry.value_ptr.*.string);
        errdefer mem_utils.free(alloc, entry_value);
        try vars.append(alloc, .{
            .key = key,
            .value = entry_value,
        });
    }
    return vars.toOwnedSlice(alloc);
}

fn parseStringArray(alloc: Allocator, value: std.json.Value) ![][]u8 {
    if (value != .array) return error.McpConfigInvalidStringArray;
    const items = try alloc.alloc([]u8, value.array.items.len);
    errdefer mem_utils.free(alloc, items);
    var initialized: usize = 0;
    errdefer for (items[0..initialized]) |item| mem_utils.free(alloc, item);
    for (value.array.items, 0..) |field, index| {
        if (field != .string) return error.McpConfigInvalidStringArray;
        items[index] = try alloc.dupe(u8, field.string);
        initialized += 1;
    }
    return items;
}

fn parseUniqueStringArray(alloc: Allocator, value: std.json.Value) ![][]u8 {
    const parsed = try parseStringArray(alloc, value);
    var parsed_owned = true;
    errdefer if (parsed_owned) freeOwnedStrings(alloc, parsed);
    var unique: std.ArrayList([]u8) = .empty;
    errdefer freeOwnedList(alloc, &unique);
    for (parsed) |name| {
        if (name.len == 0) return error.InvalidProjectMcpChoices;
        if (!containsName(unique.items, name)) try appendOwnedName(alloc, &unique, name);
    }
    freeOwnedStrings(alloc, parsed);
    parsed_owned = false;
    return unique.toOwnedSlice(alloc);
}

fn appendNamesExcept(
    alloc: Allocator,
    output: *std.ArrayList([]u8),
    input: []const []const u8,
    excluded: ?[]const u8,
) !void {
    for (input) |name| {
        if (excluded) |value| if (std.mem.eql(u8, name, value)) continue;
        if (!containsName(output.items, name)) try appendOwnedName(alloc, output, name);
    }
}

fn appendOwnedName(
    alloc: Allocator,
    output: *std.ArrayList([]u8),
    name: []const u8,
) !void {
    const owned = try alloc.dupe(u8, name);
    errdefer mem_utils.free(alloc, owned);
    try output.append(alloc, owned);
}

fn containsName(values: []const []const u8, name: []const u8) bool {
    for (values) |value| if (std.mem.eql(u8, value, name)) return true;
    return false;
}

pub fn configNamePresent(configs: []const McpServerConfig, name: []const u8) bool {
    for (configs) |config| if (std.mem.eql(u8, config.name, name)) return true;
    return false;
}

pub fn deinitConfigs(alloc: Allocator, configs: *std.ArrayList(McpServerConfig)) void {
    for (configs.items) |*config| config.deinit(alloc);
    configs.deinit(alloc);
}

fn freeOwnedStrings(alloc: Allocator, values: []const []const u8) void {
    if (values.len == 0) return;
    for (values) |value| alloc.free(value);
    alloc.free(values);
}

fn freeOwnedList(alloc: Allocator, values: *std.ArrayList([]u8)) void {
    for (values.items) |value| alloc.free(value);
    values.deinit(alloc);
}

fn freeEnvVars(alloc: Allocator, vars: []const McpEnvVar) void {
    mcp_contract.freeEnvVars(alloc, vars);
}

fn freeHttpHeaders(alloc: Allocator, headers: []const McpHttpHeader) void {
    if (headers.len == 0) return;
    for (headers) |header| {
        alloc.free(header.name);
        alloc.free(header.value);
    }
    alloc.free(headers);
}

fn freeHttpHeaderEnv(alloc: Allocator, headers: []const McpHttpHeaderEnv) void {
    mcp_contract.freeHttpHeaderEnv(alloc, headers);
}

fn freeHttpHeaderList(alloc: Allocator, headers: *std.ArrayList(McpHttpHeader)) void {
    for (headers.items) |header| {
        alloc.free(header.name);
        alloc.free(header.value);
    }
    headers.deinit(alloc);
}

fn freeHttpHeaderEnvList(alloc: Allocator, headers: *std.ArrayList(McpHttpHeaderEnv)) void {
    for (headers.items) |header| {
        alloc.free(header.name);
        alloc.free(header.env);
    }
    headers.deinit(alloc);
}
