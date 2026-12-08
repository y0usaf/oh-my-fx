const std = @import("std");
const acp_types = @import("types.zig");
const builtin_tools = @import("../builtins/tools.zig");
const mcp_contract = @import("../core/mcp/mcp_contract.zig");
const mcp_host = @import("../core/mcp_host/host.zig");
const io_mod = @import("../core/shared/io.zig");
const build_options = @import("build_options");
const http_config = @import("../core/mcp/http_config.zig");
const elicitation = @import("../core/mcp/elicitation.zig");
const tool_mcp_runtime = @import("../core/tooling/tool_mcp_runtime.zig");
const profile_paths = @import("../core/shared/profile_paths.zig");
const debug_trace = @import("../core/shared/debug_trace.zig");
const mods_mod = if (build_options.libfx) struct {} else @import("../core/mods/mods.zig");

const Allocator = std.mem.Allocator;

pub const ParseError = Allocator.Error || error{
    MissingParams,
    InvalidParams,
    InvalidMcpServers,
    InvalidMcpServer,
    MissingServerName,
    InvalidServerName,
    MissingCommand,
    InvalidCommand,
    CommandNotAbsolute,
    MissingArgs,
    InvalidArgs,
    MissingEnv,
    InvalidEnv,
    MissingUrl,
    InvalidUrl,
    MissingHeaders,
    InvalidHeaders,
    InvalidTransport,
    MissingServerId,
    InvalidServerId,
};

const max_server_id_bytes: usize = 256;

pub const OwnedServerConfigs = struct {
    items: std.ArrayList(mcp_contract.McpServerConfig) = .empty,
    notes: []const []const u8 = &.{},
    mod_pins: if (build_options.libfx) struct {} else ?mods_mod.ModPins = if (build_options.libfx) .{} else null,
    mods_root: if (build_options.libfx) struct {} else ?[]u8 = if (build_options.libfx) .{} else null,

    pub fn deinit(self: *OwnedServerConfigs, alloc: Allocator) void {
        for (self.items.items) |*config| config.deinit(alloc);
        self.items.deinit(alloc);
        for (self.notes) |note| alloc.free(note);
        alloc.free(self.notes);
        if (comptime !build_options.libfx) {
            if (self.mod_pins) |*pins| pins.deinit(alloc);
            if (self.mods_root) |root| alloc.free(root);
        }
        self.* = undefined;
    }

    pub fn setNotes(self: *OwnedServerConfigs, alloc: Allocator, notes: []const []const u8) void {
        for (self.notes) |note| alloc.free(note);
        alloc.free(self.notes);
        self.notes = notes;
    }
};

fn copyNotes(alloc: Allocator, notes: []const []const u8) Allocator.Error![]const []const u8 {
    const copy = try alloc.alloc([]const u8, notes.len);
    var made: usize = 0;
    errdefer {
        for (copy[0..made]) |note| alloc.free(note);
        alloc.free(copy);
    }
    for (notes, copy) |note, *out| {
        out.* = try alloc.dupe(u8, note);
        made += 1;
    }
    return copy;
}

pub const Preparation = union(enum) {
    none,
    host: *mcp_host.Host,
    failed: []u8,

    pub fn deinit(self: *Preparation, alloc: Allocator) void {
        switch (self.*) {
            .none => {},
            .host => |h| h.destroy(),
            .failed => |message| alloc.free(message),
        }
        self.* = undefined;
    }

    pub fn takeHost(self: *Preparation) ?*mcp_host.Host {
        return switch (self.*) {
            .host => |h| blk: {
                self.* = .none;
                break :blk h;
            },
            .none => null,
            .failed => unreachable,
        };
    }
};

pub fn parse(alloc: Allocator, params_raw: ?[]const u8) ParseError!OwnedServerConfigs {
    const params = params_raw orelse return error.MissingParams;
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, params, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidParams,
    };
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidParams;

    const servers_value = parsed.value.object.get("mcpServers") orelse return .{};
    if (servers_value != .array) return error.InvalidMcpServers;

    var configs: OwnedServerConfigs = .{};
    errdefer configs.deinit(alloc);
    try configs.items.ensureTotalCapacity(alloc, servers_value.array.items.len);
    for (servers_value.array.items) |server_value| {
        var config: mcp_contract.McpServerConfig = undefined;
        try parseServerInto(&config, alloc, server_value);
        configs.items.appendAssumeCapacity(config);
    }
    return configs;
}

pub fn parseResume(alloc: Allocator, params_raw: ?[]const u8) ParseError!OwnedServerConfigs {
    return parse(alloc, params_raw);
}

pub fn duplicateNameMessage(alloc: Allocator, configs: *const OwnedServerConfigs) Allocator.Error!?[]u8 {
    const items = configs.items.items;
    for (items, 0..) |config, i| {
        for (items[0..i]) |earlier| {
            if (std.mem.eql(u8, earlier.name, config.name))
                return try alloc.print("MCP server names must be unique: {s} appears more than once", .{config.name});
        }
    }
    return null;
}

pub fn prepare(
    alloc: Allocator,
    configs: *const OwnedServerConfigs,
    workspace_root: []const u8,
    questions: elicitation.Capabilities,
    url_completions: ?tool_mcp_runtime.LegacyUrlCompletionSink,
) Allocator.Error!Preparation {
    if (configs.items.items.len == 0 and configs.notes.len == 0) return .none;
    const home = io_mod.homeDir() orelse return .{ .failed = try alloc.dupe(u8, "MCP servers: " ++ io_mod.no_home_dir_reason ++ ".") };
    var inherited = io_mod.cloneEnvironMap(alloc) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .failed = try alloc.print("MCP servers could not read the environment: {s}", .{@errorName(err)}) },
    };
    defer inherited.deinit();
    const fx_home: ?[]u8 = profile_paths.rootDir(alloc, home) catch |err| blk: {
        debug_trace.logf("mcp", "MCP servers run in this session reason=no fx home err={s}", .{@errorName(err)});
        if (err == error.OutOfMemory) return error.OutOfMemory;
        break :blk null;
    };
    defer if (fx_home) |path| alloc.free(path);
    var cloned_pins: if (build_options.libfx) struct {} else ?mods_mod.ModPins = if (build_options.libfx) .{} else null;
    defer if (comptime !build_options.libfx) if (cloned_pins) |*p| p.deinit(alloc);
    if (comptime !build_options.libfx) {
        if (configs.mod_pins) |*p| cloned_pins = p.clone(alloc, mods_mod.realModPinsOps()) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => blk: {
                debug_trace.logf("mcp", "mod MCP pins not cloned err={s}", .{@errorName(err)});
                break :blk null;
            },
        };
    }
    const h = mcp_host.Host.create(alloc, io_mod.getIo(), configs.items.items, &inherited, .{
        .client_version = build_options.app_version,
        .credentials = .{ .detect = home },
        .workspace_root = workspace_root,
        .questions = questions,
        .url_completions = url_completions,
        .idle_ms = mcp_host.idleMs(),
        .share = if (fx_home) |path| .{ .fx_home = path } else null,
        .mod_pins = if (build_options.libfx) .{} else if (cloned_pins != null) &cloned_pins.? else null,
        .mods_root = if (build_options.libfx) .{} else configs.mods_root,
    }, builtin_tools.registry) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .failed = try alloc.print("MCP servers could not start: {s}", .{@errorName(err)}) },
    };
    h.notes = copyNotes(alloc, configs.notes) catch |err| {
        h.destroy();
        return err;
    };
    for (h.notes) |note| debug_trace.logf("mcp", "MCP config note: {s}", .{note});
    return .{ .host = h };
}

pub fn reloadHost(alloc: Allocator, host: *mcp_host.Host, configs: *const OwnedServerConfigs) !void {
    var inherited = try io_mod.cloneEnvironMap(alloc);
    defer inherited.deinit();
    var cloned_pins: if (build_options.libfx) struct {} else ?mods_mod.ModPins = if (build_options.libfx) .{} else null;
    defer if (comptime !build_options.libfx) if (cloned_pins) |*p| p.deinit(host.gpa);
    if (comptime !build_options.libfx) {
        if (configs.mod_pins) |*p| cloned_pins = p.clone(host.gpa, mods_mod.realModPinsOps()) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => blk: {
                debug_trace.logf("mcp", "mod MCP pins not cloned err={s}", .{@errorName(err)});
                break :blk null;
            },
        };
    }
    try host.reloadWithPins(
        configs.items.items,
        &inherited,
        try copyNotes(alloc, configs.notes),
        if (build_options.libfx) .{} else if (cloned_pins != null) &cloned_pins.? else null,
        if (build_options.libfx) .{} else configs.mods_root,
    );
}

pub fn parseErrorMessage(err: ParseError) []const u8 {
    return switch (err) {
        error.OutOfMemory => "Out of memory",
        error.MissingParams => "Missing params",
        error.InvalidParams => "Invalid params",
        error.InvalidMcpServers => "mcpServers must be an array",
        error.InvalidMcpServer => "Each mcpServers entry must be an object",
        error.MissingServerName => "Each MCP server requires name",
        error.InvalidServerName => "MCP server name must be a non-empty string",
        error.MissingCommand => "Each stdio MCP server requires command",
        error.InvalidCommand => "MCP server command must be a non-empty string",
        error.CommandNotAbsolute => "MCP server command must be an absolute executable path",
        error.MissingArgs => "Each stdio MCP server requires args",
        error.InvalidArgs => "MCP server args must be an array of strings",
        error.MissingEnv => "Each stdio MCP server requires env",
        error.InvalidEnv => "MCP server env must be an array of name/value string entries",
        error.MissingUrl => "Each HTTP MCP server requires url",
        error.InvalidUrl => "MCP server url must be a valid HTTPS or explicit loopback HTTP endpoint",
        error.MissingHeaders => "Each HTTP MCP server requires headers",
        error.InvalidHeaders => "MCP server headers must be valid unique name/value string entries",
        error.InvalidTransport => "Unsupported MCP server transport",
        error.MissingServerId => "Each ACP MCP server requires serverId",
        error.InvalidServerId => "MCP server serverId must be a non-empty string of at most 256 bytes",
    };
}

noinline fn parseServerInto(
    out: *mcp_contract.McpServerConfig,
    alloc: Allocator,
    server_value: std.json.Value,
) ParseError!void {
    if (server_value != .object) return error.InvalidMcpServer;
    const object = server_value.object;

    const name_value = object.get("name") orelse return error.MissingServerName;
    if (name_value != .string or name_value.string.len == 0) {
        return error.InvalidServerName;
    }

    if (object.get("type")) |transport_value| {
        if (transport_value != .string) return error.InvalidTransport;
        if (std.mem.eql(u8, transport_value.string, "acp")) {
            return parseAcpServerInto(out, alloc, object, name_value.string);
        }
        const transport: mcp_contract.McpTransport =
            if (std.mem.eql(u8, transport_value.string, "http"))
                .http
            else if (std.mem.eql(u8, transport_value.string, "sse"))
                .sse
            else
                return error.InvalidTransport;
        return parseRemoteServerInto(
            out,
            alloc,
            object,
            name_value.string,
            transport,
        );
    }

    const command_value = object.get("command") orelse return error.MissingCommand;
    if (command_value != .string or command_value.string.len == 0) {
        return error.InvalidCommand;
    }
    if (!std.Io.Dir.path.isAbsolute(command_value.string)) {
        return error.CommandNotAbsolute;
    }
    const args_value = object.get("args") orelse return error.MissingArgs;
    const env_value = object.get("env") orelse return error.MissingEnv;

    const owned_name = try alloc.dupe(u8, name_value.string);
    errdefer alloc.free(owned_name);
    const owned_command = try alloc.dupe(u8, command_value.string);
    errdefer alloc.free(owned_command);
    const owned_args = try parseArgs(alloc, args_value);
    errdefer mcp_contract.freeOwnedStrings(alloc, owned_args);
    const owned_env = try parseEnv(alloc, env_value);
    errdefer mcp_contract.freeEnvVars(alloc, owned_env);

    out.* = .{
        .name = owned_name,
        .source = .acp,
        .scope = .acp_session,
        .required = true,
        .always_loaded = alwaysLoadedPreference(object),
        .shared = sharedPreference(object),
        .command = owned_command,
        .args = owned_args,
        .env = owned_env,
    };
}

fn alwaysLoadedPreference(object: std.json.ObjectMap) bool {
    return acp_types.fxMetaBool(object, "alwaysLoaded") orelse true;
}

fn sharedPreference(object: std.json.ObjectMap) bool {
    return acp_types.fxMetaBool(object, "shared") orelse true;
}

fn parseAcpServerInto(
    out: *mcp_contract.McpServerConfig,
    alloc: Allocator,
    object: std.json.ObjectMap,
    name: []const u8,
) ParseError!void {
    const server_id_value = object.get("serverId") orelse return error.MissingServerId;
    if (server_id_value != .string or server_id_value.string.len == 0 or
        server_id_value.string.len > max_server_id_bytes)
    {
        return error.InvalidServerId;
    }
    const owned_name = try alloc.dupe(u8, name);
    errdefer alloc.free(owned_name);
    const owned_server_id = try alloc.dupe(u8, server_id_value.string);
    errdefer alloc.free(owned_server_id);
    const owned_url = try alloc.print("acp:{s}", .{server_id_value.string});

    out.* = .{
        .name = owned_name,
        .source = .acp,
        .scope = .acp_session,
        .required = false,
        .always_loaded = alwaysLoadedPreference(object),
        .shared = sharedPreference(object),
        .acp_server_id = owned_server_id,
        .transport = .http,
        .url = owned_url,
    };
}

fn parseRemoteServerInto(
    out: *mcp_contract.McpServerConfig,
    alloc: Allocator,
    object: std.json.ObjectMap,
    name: []const u8,
    transport: mcp_contract.McpTransport,
) ParseError!void {
    const url_value = object.get("url") orelse return error.MissingUrl;
    if (url_value != .string or url_value.string.len == 0) return error.InvalidUrl;
    http_config.validateEndpoint(url_value.string) catch return error.InvalidUrl;

    const headers_value = object.get("headers") orelse return error.MissingHeaders;
    const headers = try parseHttpHeaders(alloc, headers_value);
    errdefer mcp_contract.freeHttpHeaders(alloc, headers);

    const owned_name = try alloc.dupe(u8, name);
    errdefer alloc.free(owned_name);
    const owned_url = try alloc.dupe(u8, url_value.string);

    out.* = .{
        .name = owned_name,
        .source = .acp,
        .scope = .acp_session,
        .required = true,
        .always_loaded = alwaysLoadedPreference(object),
        .shared = sharedPreference(object),
        .transport = transport,
        .url = owned_url,
        .headers = headers,
    };
}

fn parseHttpHeaders(
    alloc: Allocator,
    headers_value: std.json.Value,
) ParseError![]mcp_contract.McpHttpHeader {
    if (headers_value != .array) return error.InvalidHeaders;
    if (headers_value.array.items.len == 0) return &.{};

    const headers = try alloc.alloc(
        mcp_contract.McpHttpHeader,
        headers_value.array.items.len,
    );
    var owned_count: usize = 0;
    errdefer {
        for (headers[0..owned_count]) |header| {
            alloc.free(header.name);
            alloc.free(header.value);
        }
        alloc.free(headers);
    }

    for (headers_value.array.items, 0..) |header_value, index| {
        if (header_value != .object) return error.InvalidHeaders;
        const name_value = header_value.object.get("name") orelse return error.InvalidHeaders;
        const value_value = header_value.object.get("value") orelse return error.InvalidHeaders;
        if (name_value != .string or value_value != .string) return error.InvalidHeaders;

        const owned_name = try alloc.dupe(u8, name_value.string);
        errdefer alloc.free(owned_name);
        const owned_value = try alloc.dupe(u8, value_value.string);
        headers[index] = .{ .name = owned_name, .value = owned_value };
        owned_count += 1;
    }

    http_config.validateStaticHeaders(headers) catch return error.InvalidHeaders;
    return headers;
}

fn parseArgs(alloc: Allocator, args_value: std.json.Value) ParseError![]const []const u8 {
    if (args_value != .array) return error.InvalidArgs;
    if (args_value.array.items.len == 0) return &.{};

    const args = try alloc.alloc([]const u8, args_value.array.items.len);
    var owned_count: usize = 0;
    errdefer {
        for (args[0..owned_count]) |arg| alloc.free(arg);
        alloc.free(args);
    }
    for (args_value.array.items, 0..) |arg_value, index| {
        if (arg_value != .string) return error.InvalidArgs;
        args[index] = try alloc.dupe(u8, arg_value.string);
        owned_count += 1;
    }
    return args;
}

fn parseEnv(alloc: Allocator, env_value: std.json.Value) ParseError![]mcp_contract.McpEnvVar {
    if (env_value != .array) return error.InvalidEnv;
    if (env_value.array.items.len == 0) return &.{};

    const env = try alloc.alloc(mcp_contract.McpEnvVar, env_value.array.items.len);
    var owned_count: usize = 0;
    errdefer {
        for (env[0..owned_count]) |entry| {
            alloc.free(entry.key);
            alloc.free(entry.value);
        }
        alloc.free(env);
    }
    for (env_value.array.items, 0..) |entry_value, index| {
        if (entry_value != .object) return error.InvalidEnv;
        const name_value = entry_value.object.get("name") orelse return error.InvalidEnv;
        const value_value = entry_value.object.get("value") orelse return error.InvalidEnv;
        if (name_value != .string or name_value.string.len == 0 or value_value != .string) {
            return error.InvalidEnv;
        }
        const key = try alloc.dupe(u8, name_value.string);
        errdefer alloc.free(key);
        const value = try alloc.dupe(u8, value_value.string);
        env[index] = .{ .key = key, .value = value };
        owned_count += 1;
    }
    return env;
}
