const std = @import("std");
const collections = @import("../shared/collections.zig");
const manifest = @import("manifest.zig");
const mod_pins = @import("mod_pins.zig");
const store = @import("store.zig");
const mcp_contract = @import("../mcp/mcp_contract.zig");
const project_config = @import("../mcp/project_config.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const mod_program = @import("../shared/mod_program.zig");
const text_utils = @import("../shared/text_utils.zig");

const Allocator = std.mem.Allocator;
pub const McpServerConfig = mcp_contract.McpServerConfig;
pub const McpAuthConfig = mcp_contract.McpAuthConfig;

pub const ModMcpClash = struct {
    server: []u8,
    mods: [][]u8,

    pub fn deinit(self: *ModMcpClash, alloc: Allocator) void {
        alloc.free(self.server);
        for (self.mods) |m| alloc.free(m);
        alloc.free(self.mods);
        self.* = undefined;
    }
};

pub const LoadedModServers = struct {
    configs: std.ArrayList(McpServerConfig) = .empty,
    clashes: []ModMcpClash = &.{},

    pub fn deinit(self: *LoadedModServers, alloc: Allocator) void {
        deinitConfigs(alloc, &self.configs);
        for (self.clashes) |*clash| clash.deinit(alloc);
        if (self.clashes.len > 0) alloc.free(self.clashes);
        self.* = .{};
    }
};

pub const ModSource = struct {
    name: []const u8,
    dir: []const u8,
};

pub const Failure = struct {
    server: []const u8,
    reason: []const u8,

    pub fn deinit(self: *Failure, alloc: Allocator) void {
        alloc.free(self.server);
        alloc.free(self.reason);
        self.* = undefined;
    }
};

pub const ParseResult = union(enum) {
    ok: std.ArrayList(McpServerConfig),
    invalid: Failure,
};

pub fn deinitConfigs(alloc: Allocator, configs: *std.ArrayList(McpServerConfig)) void {
    project_config.deinitConfigs(alloc, configs);
}

pub fn writtenCommand(config: *const McpServerConfig) ?[]const u8 {
    const command = config.command orelse return null;
    const dir = std.mem.trimEnd(u8, config.cwd orelse return command, "/");
    if (command.len <= dir.len + 1 or command[dir.len] != '/') return command;
    if (!std.mem.eql(u8, command[0..dir.len], dir)) return command;
    return command[dir.len + 1 ..];
}

pub fn variableNames(alloc: Allocator, config: *const McpServerConfig) Allocator.Error![]const []const u8 {
    var names: collections.List([]const u8) = .empty;
    if (writtenCommand(config)) |command| try templateNames(alloc, &names, command);
    for (config.args) |argument| try templateNames(alloc, &names, argument);
    for (config.env) |entry| try templateNames(alloc, &names, entry.value);
    for (config.headers) |header| try templateNames(alloc, &names, header.value);
    for (config.header_env) |header| try addName(alloc, &names, header.env);
    if (config.bearer_token_env) |name| try addName(alloc, &names, name);
    if (config.auth) |auth| if (auth.client_secret_env) |name| try addName(alloc, &names, name);
    return names.items;
}

fn templateNames(alloc: Allocator, names: *collections.List([]const u8), input: []const u8) Allocator.Error!void {
    var cursor: usize = 0;
    while (cursor < input.len) {
        const relative_start = std.mem.find(u8, input[cursor..], "${") orelse return;
        const start = cursor + relative_start;
        if (start > cursor and input[start - 1] == '$') {
            cursor = start + 2;
            continue;
        }
        const expression_start = start + 2;
        const relative_end = std.mem.findScalar(u8, input[expression_start..], '}') orelse return;
        const expression = input[expression_start .. expression_start + relative_end];
        const name = if (std.mem.find(u8, expression, ":-")) |marker| expression[0..marker] else expression;
        try addName(alloc, names, name);
        cursor = expression_start + relative_end + 1;
    }
}

fn addName(alloc: Allocator, names: *collections.List([]const u8), name: []const u8) Allocator.Error!void {
    for (names.items) |existing| {
        if (std.mem.eql(u8, existing, name)) return;
    }
    try names.append(alloc, name);
}

pub fn parse(alloc: Allocator, mcp_val: std.json.Value, mod_source: ModSource) !ParseResult {
    if (mcp_val != .object) {
        return .{ .invalid = .{
            .server = try alloc.dupe(u8, ""),
            .reason = try alloc.dupe(u8, "must hold one JSON object"),
        } };
    }
    if (mcp_val.object.count() > manifest.max_mods) {
        return .{ .invalid = .{
            .server = try alloc.dupe(u8, ""),
            .reason = try alloc.print("must have at most {d} entries", .{manifest.max_mods}),
        } };
    }

    var skipped: std.ArrayList(project_config.WorkspaceDiagnostic) = .empty;
    defer {
        for (skipped.items) |*diag| diag.deinit(alloc);
        skipped.deinit(alloc);
    }

    var configs = try project_config.parseProfileServerMap(alloc, mcp_val, .{
        .source = .mod,
        .scope = .profile,
        .allow_stored_credentials = true,
        .allow_authorization_header = false,
        .force_optional = false,
    }, &skipped);
    errdefer deinitConfigs(alloc, &configs);

    if (skipped.items.len > 0) {
        const first = skipped.items[0];
        const server = try alloc.dupe(u8, first.server_name orelse "");
        errdefer alloc.free(server);
        const reason = try alloc.dupe(u8, project_config.entryProblemWords(first.problem orelse .other));
        deinitConfigs(alloc, &configs);
        return .{ .invalid = .{ .server = server, .reason = reason } };
    }

    for (configs.items) |*cfg| {
        if (cfg.name.len == 0) {
            const server = try alloc.dupe(u8, "");
            errdefer alloc.free(server);
            const reason = try alloc.dupe(u8, "its name cannot be empty");
            deinitConfigs(alloc, &configs);
            return .{ .invalid = .{ .server = server, .reason = reason } };
        }
        if (!text_utils.isTerminalSafe(cfg.name)) {
            const server = try alloc.dupe(u8, cfg.name);
            errdefer alloc.free(server);
            const reason = try alloc.dupe(u8, project_config.entryProblemWords(.name));
            deinitConfigs(alloc, &configs);
            return .{ .invalid = .{ .server = server, .reason = reason } };
        }
        if (!project_config.hasValidEnvTemplates(cfg)) {
            const server = try alloc.dupe(u8, cfg.name);
            errdefer alloc.free(server);
            const reason = try alloc.dupe(u8, project_config.entryProblemWords(.variable));
            deinitConfigs(alloc, &configs);
            return .{ .invalid = .{ .server = server, .reason = reason } };
        }
        if (cfg.transport == .stdio) {
            const raw_cmd = cfg.command orelse {
                const server = try alloc.dupe(u8, cfg.name);
                errdefer alloc.free(server);
                const reason = try alloc.dupe(u8, project_config.entryProblemWords(.command));
                deinitConfigs(alloc, &configs);
                return .{ .invalid = .{ .server = server, .reason = reason } };
            };
            const resolved_cmd = mod_program.resolve(alloc, raw_cmd, mod_source.dir) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.InvalidProgram => {
                    const server = try alloc.dupe(u8, cfg.name);
                    errdefer alloc.free(server);
                    const reason = try alloc.dupe(u8, "its \"command\" must stay inside the mod");
                    deinitConfigs(alloc, &configs);
                    return .{ .invalid = .{ .server = server, .reason = reason } };
                },
                error.PathTooLong => {
                    const server = try alloc.dupe(u8, cfg.name);
                    errdefer alloc.free(server);
                    const reason = try alloc.dupe(u8, "its \"command\" is too long");
                    deinitConfigs(alloc, &configs);
                    return .{ .invalid = .{ .server = server, .reason = reason } };
                },
            };
            alloc.free(raw_cmd);
            cfg.command = resolved_cmd;
            cfg.cwd = try alloc.dupe(u8, mod_source.dir);
        }
        cfg.mod_name = try alloc.dupe(u8, mod_source.name);
    }

    return .{ .ok = configs };
}

pub fn loadFromPinned(
    alloc: Allocator,
    io: std.Io,
    pinned: *const mod_pins.ModPins,
    profile_configs: []const McpServerConfig,
) error{OutOfMemory}!LoadedModServers {
    for (pinned.problems) |problem| {
        debug_trace.logf("mcp", "mod MCP pin problem reason={s}", .{problem});
    }

    var candidates: std.ArrayList(McpServerConfig) = .empty;
    var ownership_transferred = false;
    errdefer if (!ownership_transferred) deinitConfigs(alloc, &candidates);

    var scratch_state = std.heap.ArenaAllocator.init(alloc);
    defer scratch_state.deinit();

    for (pinned.pins) |pin_entry| {
        _ = scratch_state.reset(.retain_capacity);
        const scratch = scratch_state.allocator();

        const read_res = try store.readManifestAt(scratch, std.Io.Dir.cwd(), io, pin_entry.path, pin_entry.name);
        const decoded = switch (read_res) {
            .ok => |m| m,
            .problem => |p| {
                debug_trace.logf("mcp", "mod MCP manifest skipped mod={s} problem={s}", .{ pin_entry.name, @tagName(p) });
                continue;
            },
        };
        const mcp_val = decoded.mcp orelse continue;

        const parsed = parse(alloc, mcp_val, .{ .name = pin_entry.name, .dir = pin_entry.path }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                debug_trace.logf("mcp", "mod MCP parse skipped mod={s} err={s}", .{ pin_entry.name, @errorName(err) });
                continue;
            },
        };
        switch (parsed) {
            .ok => |list| {
                var mut = list;
                defer mut.deinit(alloc);
                errdefer for (mut.items) |*item| item.deinit(alloc);
                try candidates.appendSlice(alloc, mut.items);
                mut.clearRetainingCapacity();
            },
            .invalid => |bad| {
                var mut_bad = bad;
                defer mut_bad.deinit(alloc);
                debug_trace.logf("mcp", "mod MCP entry skipped mod={s} server={s} reason={s}", .{ pin_entry.name, mut_bad.server, mut_bad.reason });
            },
        }
    }

    const items = candidates.items;
    const keep = try alloc.alloc(bool, items.len);
    defer alloc.free(keep);
    @memset(keep, false);

    var clashes: collections.List(ModMcpClash) = .empty;
    errdefer {
        for (clashes.items) |*clash| clash.deinit(alloc);
        clashes.deinit(alloc);
    }

    var kept_count: usize = 0;
    for (items, 0..) |cand, idx| {
        const name = cand.name;
        if (project_config.configNamePresent(profile_configs, name)) continue;
        var seen_earlier = false;
        for (items[0..idx]) |earlier| {
            if (std.mem.eql(u8, earlier.name, name)) {
                seen_earlier = true;
                break;
            }
        }
        if (seen_earlier) continue;

        var clash_count: usize = 1;
        for (items[idx + 1 ..]) |later| {
            if (std.mem.eql(u8, later.name, name)) clash_count += 1;
        }
        if (clash_count > 1) {
            var mods_list: collections.List([]u8) = .empty;
            errdefer {
                for (mods_list.items) |m| alloc.free(m);
                mods_list.deinit(alloc);
            }
            for (items[idx..]) |entry| {
                if (!std.mem.eql(u8, entry.name, name)) continue;
                const mod_name = entry.mod_name orelse continue;
                var already = false;
                for (mods_list.items) |prev| if (std.mem.eql(u8, prev, mod_name)) {
                    already = true;
                    break;
                };
                if (!already) {
                    const duped = try alloc.dupe(u8, mod_name);
                    errdefer alloc.free(duped);
                    try mods_list.append(alloc, duped);
                }
            }
            const clash_server = try alloc.dupe(u8, name);
            errdefer alloc.free(clash_server);
            const clash_mods = try mods_list.toOwnedSlice(alloc);
            errdefer {
                for (clash_mods) |m| alloc.free(m);
                alloc.free(clash_mods);
            }
            try clashes.append(alloc, .{ .server = clash_server, .mods = clash_mods });
            continue;
        }

        keep[idx] = true;
        kept_count += 1;
    }

    var kept: std.ArrayList(McpServerConfig) = .empty;
    errdefer deinitConfigs(alloc, &kept);
    try kept.ensureTotalCapacity(alloc, kept_count);
    const clashes_slice = try clashes.toOwnedSlice(alloc);

    ownership_transferred = true;
    for (items, 0..) |*cand, idx| {
        if (keep[idx]) {
            kept.appendAssumeCapacity(cand.*);
        } else {
            cand.deinit(alloc);
        }
    }
    candidates.deinit(alloc);

    return .{
        .configs = kept,
        .clashes = clashes_slice,
    };
}
