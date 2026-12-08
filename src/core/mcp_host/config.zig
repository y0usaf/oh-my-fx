const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const collections = @import("../shared/collections.zig");
const command_lex = @import("../shell_command/command_lex.zig");
const credentials = @import("credentials.zig");
const mcp = @import("../../mcp/mcp.zig");
const mcp_contract = @import("../mcp/mcp_contract.zig");
const slack = @import("slack.zig");
const text_utils = @import("../shared/text_utils.zig");

const Allocator = std.mem.Allocator;
const McpServerConfig = mcp_contract.McpServerConfig;

pub const Held = enum {
    disabled,
    waiting_for_approval,
    rejected,
    unsupported,
    missing_env,
    invalid_env,
};

pub const Server = struct {
    name: []const u8,
    source: mcp_contract.ConfigSource,
    scope: mcp_contract.ConfigScope,
    mod_name: ?[]const u8 = null,
    transport: mcp_contract.McpTransport,
    url: ?[]const u8,
    command: ?[]const u8,
    callback_port: ?u16,
    slack_app: bool = false,
    held: ?Held = null,
    always_loaded: bool = false,
    missing: ?[]const u8 = null,
    workspace: ?[]const u8 = null,
    shared: bool = false,

    pub fn credentialKey(s: Server) credentials.Key {
        return .{ .name = s.name, .url = s.url.?, .workspace = s.workspace, .mod_name = s.mod_name };
    }
};

pub fn keepEngineConfigs(arena: Allocator, configs: []const mcp.engine.Config) Allocator.Error![]mcp.engine.Config {
    const out = try arena.alloc(mcp.engine.Config, configs.len);
    for (configs, out) |c, *copy| {
        copy.* = .{ .name = try arena.dupe(u8, c.name), .transport = undefined, .auth = c.auth, .timeouts = c.timeouts };
        inline for (.{ "client_id", "client_secret", "client_metadata_url", "resource", "scopes" }) |field| {
            if (@field(c.auth, field)) |value| @field(copy.auth, field) = try arena.dupe(u8, value);
        }
        copy.auth.client_name = try arena.dupe(u8, c.auth.client_name);
        copy.transport = switch (c.transport) {
            .stdio => |p| .{ .stdio = .{
                .argv = blk: {
                    const argv = try arena.alloc([]const u8, p.argv.len);
                    for (p.argv, argv) |arg, *a| a.* = try arena.dupe(u8, arg);
                    break :blk argv;
                },
                .environ_map = if (p.environ_map) |m| blk: {
                    const map = try arena.create(std.process.Environ.Map);
                    map.* = .init(arena);
                    var it = m.iterator();
                    while (it.next()) |entry| try map.put(entry.key_ptr.*, entry.value_ptr.*);
                    break :blk map;
                } else null,
                .cwd = if (p.cwd) |dir| try arena.dupe(u8, dir) else null,
            } },
            .http => |h| blk: {
                const headers = try arena.alloc(std.http.Header, h.headers.len);
                for (h.headers, headers) |from, *to| to.* = .{ .name = try arena.dupe(u8, from.name), .value = try arena.dupe(u8, from.value) };
                break :blk .{ .http = .{ .url = try arena.dupe(u8, h.url), .headers = headers } };
            },
        };
    }
    return out;
}

pub const Resolved = struct {
    servers: []Server,
    shared: []bool,
    engine: []mcp.engine.Config,
    engine_server: []usize,
};

fn commandLine(arena: Allocator, command: []const u8, args: []const []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (0..args.len + 1) |k| {
        const word = if (k == 0) command else args[k - 1];
        if (k > 0) try out.append(arena, ' ');
        const plain = word.len > 0 and std.mem.findAny(u8, word, command_lex.whitespace ++ "'\"$`\\") == null;
        if (plain) {
            try out.appendSlice(arena, word);
            continue;
        }
        try out.append(arena, '\'');
        for (word) |b| if (b == '\'') try out.appendSlice(arena, "'\\''") else try out.append(arena, b);
        try out.append(arena, '\'');
    }
    return out.items;
}

pub fn resolve(
    arena: Allocator,
    configs: []const McpServerConfig,
    inherited: *const std.process.Environ.Map,
    workspace_root: []const u8,
    user_home: ?[]const u8,
) Allocator.Error!Resolved {
    const servers = try arena.alloc(Server, configs.len);
    const shared = try arena.alloc(bool, configs.len);
    var engine: collections.List(mcp.engine.Config) = .empty;
    var engine_server: collections.List(usize) = .empty;
    for (configs, servers, shared, 0..) |*c, *s, *is_shared, i| {
        s.* = .{
            .name = try arena.dupe(u8, c.name),
            .source = c.source,
            .scope = c.scope,
            .mod_name = if (c.mod_name) |m| try arena.dupe(u8, m) else null,
            .transport = c.transport,
            .url = if (c.url) |u| try arena.dupe(u8, u) else null,
            .command = if (c.command) |command| try commandLine(arena, command, c.args) else null,
            .callback_port = if (c.auth) |a| a.callback_port else null,
            .always_loaded = c.always_loaded,
            .workspace = if (c.source == .workspace) try arena.dupe(u8, workspace_root) else null,
        };
        s.held = heldFor(c);
        is_shared.* = isShared(c, s.held);
        s.shared = is_shared.*;
        if (s.held != null) continue;
        const start_dir: ?[]const u8 = if (!s.shared)
            c.cwd
        else
            c.cwd orelse switch (c.scope) {
                .workspace, .acp_session => workspace_root,
                .profile => user_home,
            };
        const transport = (try transportFor(arena, c, inherited, s, start_dir)) orelse continue;
        var auth: @FieldType(mcp.engine.Config, "auth") = .{};
        if (c.auth) |a| {
            auth.client_id = a.client_id;
            auth.client_metadata_url = a.client_metadata_url;
            auth.resource = a.resource;
            if (a.scopes.len > 0) auth.scopes = try std.mem.join(arena, " ", a.scopes);
            if (a.client_secret_env) |variable| {
                auth.client_secret = inherited.get(variable) orelse {
                    s.held = .missing_env;
                    s.missing = try arena.dupe(u8, variable);
                    continue;
                };
            }
        }
        if (auth.client_id == null and slack.isSlack(s.url)) auth.client_id = slack.client_id;
        const fx_slack_app = if (auth.client_id) |id| std.mem.eql(u8, id, slack.client_id) else false;
        s.slack_app = fx_slack_app and slack.appServer(s.url);
        if (s.slack_app) {
            if (s.callback_port == null) s.callback_port = slack.callback_port;
            if (auth.scopes == null) auth.scopes = slack.scopes;
            if (auth.resource == null) if (s.url) |url| {
                auth.resource = try fmt_rt.allocPrint(arena, "{s}/", .{origin(url)});
            };
        }
        if (s.url != null) auth.refresh_via_host = true;
        var timeouts: @FieldType(mcp.engine.Options, "timeouts") = .{};
        timeouts.start_ms = c.startup_timeout_ms;
        timeouts.idle_ms = c.operation_timeout_ms;
        timeouts.hard_ms = @max(timeouts.hard_ms, c.operation_timeout_ms);
        try engine.append(arena, .{ .name = s.name, .transport = transport, .auth = auth, .timeouts = timeouts });
        try engine_server.append(arena, i);
    }
    return .{ .servers = servers, .shared = shared, .engine = engine.items, .engine_server = engine_server.items };
}

pub fn keepServers(arena: Allocator, servers: []const Server, prior: []const Server) Allocator.Error![]Server {
    const out = try arena.alloc(Server, servers.len);
    for (servers, out) |s, *o| {
        const old: ?Server = for (prior) |p| {
            if (std.mem.eql(u8, p.name, s.name)) break p;
        } else null;
        o.* = s;
        o.name = if (old) |p| p.name else try arena.dupe(u8, s.name);
        inline for (.{ "url", "command", "missing", "workspace", "mod_name" }) |field| {
            @field(o, field) = try reuse(arena, @field(s, field), if (old) |p| @field(p, field) else null);
        }
    }
    return out;
}

fn reuse(arena: Allocator, value: ?[]const u8, old: ?[]const u8) Allocator.Error!?[]const u8 {
    const v = value orelse return null;
    if (old) |o| if (std.mem.eql(u8, o, v)) return o;
    return try arena.dupe(u8, v);
}

fn origin(url: []const u8) []const u8 {
    const scheme_end = std.mem.find(u8, url, "://") orelse return url;
    if (!text_utils.isUriScheme(url[0..scheme_end])) return url;
    const authority = scheme_end + "://".len;
    return url[0 .. std.mem.findScalarPos(u8, url, authority, '/') orelse url.len];
}

fn heldFor(c: *const McpServerConfig) ?Held {
    if (!c.enabled) return .disabled;
    if (c.source == .workspace) if (c.workspace_admission) |admission| switch (admission) {
        .pending => return .waiting_for_approval,
        .rejected => return .rejected,
        .approved => {},
    };
    if (c.transport == .sse or c.acp_server_id != null) return .unsupported;
    return null;
}

fn isShared(c: *const McpServerConfig, held: ?Held) bool {
    return c.transport == .stdio and c.enabled and held == null and c.acp_server_id == null and c.shared and c.source != .mod;
}

const inherited_names = [_][]const u8{ "HOME", "LOGNAME", "PATH", "SHELL", "TERM", "USER" };

fn transportFor(
    arena: Allocator,
    c: *const McpServerConfig,
    inherited: *const std.process.Environ.Map,
    s: *Server,
    start_dir: ?[]const u8,
) Allocator.Error!?mcp.engine.Transport {
    switch (c.transport) {
        .stdio => {
            const argv = try arena.alloc([]const u8, 1 + c.args.len);
            argv[0] = c.command orelse return null;
            @memcpy(argv[1..], c.args);
            const cwd = if (start_dir) |dir| try arena.dupe(u8, dir) else null;
            const map = try arena.create(std.process.Environ.Map);
            map.* = .init(arena);
            for (inherited_names) |name| if (inherited.get(name)) |value| {
                if (!std.mem.startsWith(u8, value, "()")) try map.put(name, value);
            };
            for (c.env) |e| try map.put(e.key, e.value);
            return .{ .stdio = .{ .argv = argv, .environ_map = map, .cwd = cwd } };
        },
        .http => {
            var headers: collections.List(std.http.Header) = .empty;
            for (c.headers) |h| try headers.append(arena, .{ .name = h.name, .value = h.value });
            for (c.header_env) |h| {
                const value = inherited.get(h.env) orelse return hold(arena, s, .missing_env, h.env);
                try headers.append(arena, .{ .name = h.name, .value = value });
                if (!mcp.http_headers.sendable(headers.items[headers.items.len - 1 ..])) return hold(arena, s, .invalid_env, h.env);
            }
            if (c.bearer_token_env) |variable| {
                const token = inherited.get(variable) orelse return hold(arena, s, .missing_env, variable);
                try headers.append(arena, .{ .name = "Authorization", .value = try fmt_rt.allocPrint(arena, "Bearer {s}", .{token}) });
                if (!mcp.http_headers.sendable(headers.items[headers.items.len - 1 ..])) return hold(arena, s, .invalid_env, variable);
            }
            return .{ .http = .{ .url = s.url orelse return null, .headers = headers.items } };
        },
        .sse => return null,
    }
}

fn hold(arena: Allocator, s: *Server, why: Held, variable: []const u8) Allocator.Error!?mcp.engine.Transport {
    s.held = why;
    s.missing = try arena.dupe(u8, variable);
    return null;
}

const testing = std.testing;
