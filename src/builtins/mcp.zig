const std = @import("std");
const experiments = @import("../core/config/experiments.zig");

const debug_trace = @import("../core/shared/debug_trace.zig");
const io_mod = @import("../core/shared/io.zig");
const mcp_contract = @import("../core/mcp/mcp_contract.zig");
const mcp_health = @import("../core/mcp/health.zig");
const project_config = @import("../core/mcp/project_config.zig");
const workspace_config = @import("../core/mcp/workspace_config.zig");
const mcp_host = @import("../core/mcp_host/host.zig");
const config_file = @import("../core/mcp_host/config_file.zig");
const tool_dispatch = @import("../core/tooling/tool_dispatch.zig");
const build_options = @import("build_options");
const config_runtime = @import("../core/config/config_runtime.zig");
const profile_paths = @import("../core/shared/profile_paths.zig");
const text_utils = @import("../core/shared/text_utils.zig");
const mods_mod = if (build_options.libfx) struct {} else @import("../core/mods/mods.zig");

const Allocator = std.mem.Allocator;
const McpServerConfig = mcp_contract.McpServerConfig;
const McpTransport = mcp_contract.McpTransport;

pub fn configPathFromHome(alloc: Allocator, home: []const u8) ![]u8 {
    return profile_paths.mcpConfigPath(alloc, home);
}

pub const NativeConfigs = struct {
    configs: std.ArrayList(McpServerConfig) = .empty,
    diagnostics: std.ArrayList(project_config.WorkspaceDiagnostic) = .empty,
    mod_pins: if (build_options.libfx) struct {} else ?mods_mod.ModPins = if (build_options.libfx) .{} else null,
    mods_root: if (build_options.libfx) struct {} else ?[]u8 = if (build_options.libfx) .{} else null,

    pub fn deinit(self: *NativeConfigs, alloc: Allocator) void {
        freeConfigs(alloc, &self.configs);
        for (self.diagnostics.items) |*diagnostic| diagnostic.deinit(alloc);
        self.diagnostics.deinit(alloc);
        if (comptime !build_options.libfx) {
            if (self.mod_pins) |*pins| pins.deinit(alloc);
            if (self.mods_root) |root| alloc.free(root);
        }
        self.* = undefined;
    }
};

pub fn loadModServersForProfile(
    alloc: Allocator,
    home: []const u8,
    profile: []const McpServerConfig,
    diagnostics: ?*std.ArrayList(project_config.WorkspaceDiagnostic),
    out_pins: if (build_options.libfx) struct {} else *?mods_mod.ModPins,
    out_mods_root: if (build_options.libfx) struct {} else *?[]u8,
) error{OutOfMemory}!std.ArrayList(McpServerConfig) {
    if (comptime build_options.libfx) {
        _ = .{ home, profile, diagnostics, out_pins, out_mods_root };
        return .empty;
    }
    if (!experiments.on(.mods)) return .empty;
    const mods_dir = try profile_paths.modsDir(alloc, home);
    errdefer alloc.free(mods_dir);

    var pinned = mods_mod.loadModPins(alloc, mods_dir) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            debug_trace.logf("mcp", "mod MCP pins unavailable err={t}", .{err});
            alloc.free(mods_dir);
            return .empty;
        },
    };
    errdefer pinned.deinit(alloc);

    var loaded_mods = try mods_mod.loadModMcpServersFromPins(alloc, &pinned, profile);
    errdefer loaded_mods.deinit(alloc);

    if (diagnostics) |diag_list| {
        for (loaded_mods.clashes) |clash| {
            const server_name = try alloc.dupe(u8, clash.server);
            errdefer alloc.free(server_name);
            var mod_list: std.Io.Writer.Allocating = .init(alloc);
            defer mod_list.deinit();
            for (clash.mods, 0..) |mod_name, idx| {
                if (idx > 0) mod_list.writer.writeAll(", ") catch return error.OutOfMemory;
                mod_list.writer.writeAll(mod_name) catch return error.OutOfMemory;
            }
            const joined = mod_list.toOwnedSlice() catch return error.OutOfMemory;
            errdefer alloc.free(joined);
            try diag_list.append(alloc, .{
                .profile = true,
                .server_name = server_name,
                .mod_list = joined,
                .cause = .mod_clash,
            });
        }
    }
    for (loaded_mods.clashes) |*clash| clash.deinit(alloc);
    if (loaded_mods.clashes.len > 0) alloc.free(loaded_mods.clashes);
    loaded_mods.clashes = &.{};

    if (out_pins.*) |*old| old.deinit(alloc);
    out_pins.* = pinned;
    if (out_mods_root.*) |old| alloc.free(old);
    out_mods_root.* = mods_dir;
    return loaded_mods.configs;
}

pub fn loadNativeConfigs(alloc: Allocator, workspace_root: []const u8) !NativeConfigs {
    var profile: std.ArrayList(McpServerConfig) = .empty;
    errdefer freeConfigs(alloc, &profile);
    var mod_configs: std.ArrayList(McpServerConfig) = .empty;
    errdefer freeConfigs(alloc, &mod_configs);
    var loaded: NativeConfigs = .{};
    errdefer loaded.deinit(alloc);
    if (io_mod.homeDir()) |home| {
        const config_path = try configPathFromHome(alloc, home);
        defer alloc.free(config_path);
        profile = try readProfile(alloc, config_path, &loaded.diagnostics);
        if (comptime !build_options.libfx) {
            mod_configs = try loadModServersForProfile(alloc, home, profile.items, &loaded.diagnostics, &loaded.mod_pins, &loaded.mods_root);
        }
    }

    var choice_load = config_runtime.loadProjectMcpChoices(alloc, workspace_root) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        debug_trace.logf("mcp", "workspace MCP choices unavailable err={s}", .{@errorName(err)});
        var empty_workspace: std.ArrayList(McpServerConfig) = .empty;
        loaded.configs = try project_config.mergeNativeWithMods(alloc, &profile, &mod_configs, &empty_workspace);
        try project_config.noteIgnoredKeys(alloc, &loaded.diagnostics, loaded.configs.items);
        return loaded;
    };
    defer choice_load.deinit(alloc);
    traceChoiceDiagnostics(choice_load.diagnostics.items);

    var workspace = try workspace_config.load(
        alloc,
        workspace_root,
        .workspace,
        choice_load.choices,
    );
    defer workspace.deinit(alloc);
    traceWorkspaceDiagnostics(workspace.diagnostics.items);
    try mergeNativeConfigsWithMods(alloc, &loaded, &profile, &mod_configs, &workspace);
    return loaded;
}

pub fn mergeNativeConfigs(
    alloc: Allocator,
    loaded: *NativeConfigs,
    profile: *std.ArrayList(McpServerConfig),
    workspace: *project_config.WorkspaceParseResult,
) !void {
    var empty_mods: std.ArrayList(McpServerConfig) = .empty;
    return mergeNativeConfigsWithMods(alloc, loaded, profile, &empty_mods, workspace);
}

pub fn mergeNativeConfigsWithMods(
    alloc: Allocator,
    loaded: *NativeConfigs,
    profile: *std.ArrayList(McpServerConfig),
    mod_configs: *std.ArrayList(McpServerConfig),
    workspace: *project_config.WorkspaceParseResult,
) !void {
    try loaded.diagnostics.appendSlice(alloc, workspace.diagnostics.items);
    workspace.diagnostics.clearRetainingCapacity();
    loaded.configs = try project_config.mergeNativeWithMods(alloc, profile, mod_configs, &workspace.configs);
    profile.deinit(alloc);
    profile.* = .empty;
    mod_configs.deinit(alloc);
    mod_configs.* = .empty;
    try project_config.noteIgnoredKeys(alloc, &loaded.diagnostics, loaded.configs.items);
}

pub fn composeHostConfigs(
    alloc: Allocator,
    loaded: *NativeConfigs,
    first: []const McpServerConfig,
    inherited: *const std.process.Environ.Map,
) Allocator.Error!void {
    var i: usize = 0;
    while (i < loaded.configs.items.len) {
        if (!project_config.configNamePresent(first, loaded.configs.items[i].name)) {
            i += 1;
            continue;
        }
        var removed = loaded.configs.orderedRemove(i);
        removed.deinit(alloc);
    }
    try project_config.expandProfileConfigs(alloc, &loaded.configs, &loaded.diagnostics, inherited);
    try skipUnprintableNames(alloc, loaded);
}

fn skipUnprintableNames(alloc: Allocator, loaded: *NativeConfigs) Allocator.Error!void {
    var i: usize = 0;
    while (i < loaded.configs.items.len) {
        const c = &loaded.configs.items[i];
        if (text_utils.isTerminalSafe(c.name)) {
            i += 1;
            continue;
        }
        try loaded.diagnostics.ensureUnusedCapacity(alloc, 1);
        const name = try alloc.dupe(u8, c.name);
        errdefer alloc.free(name);
        const mod_name = if (c.mod_name) |m| try alloc.dupe(u8, m) else null;
        loaded.diagnostics.appendAssumeCapacity(.{ .profile = c.source != .workspace, .mod_name = mod_name, .server_name = name, .cause = .invalid_entry, .problem = .name });
        var removed = loaded.configs.orderedRemove(i);
        removed.deinit(alloc);
    }
}

pub fn loadHost(
    alloc: Allocator,
    workspace_root: []const u8,
    builtins: tool_dispatch.Registry,
    extras: mcp_host.Extras,
) !?*mcp_host.Host {
    var loaded = try loadNativeConfigs(alloc, workspace_root);
    defer loaded.deinit(alloc);
    const home = io_mod.homeDir() orelse return null;
    var inherited = try io_mod.cloneEnvironMap(alloc);
    defer inherited.deinit();
    try composeHostConfigs(alloc, &loaded, &.{}, &inherited);
    if (loaded.configs.items.len == 0 and loaded.diagnostics.items.len == 0) return null;
    if (extras.reuse) |h| reuse: {
        var cloned_pins: if (build_options.libfx) struct {} else ?mods_mod.ModPins = if (build_options.libfx) .{} else null;
        defer if (comptime !build_options.libfx) if (cloned_pins) |*p| p.deinit(h.gpa);
        if (comptime !build_options.libfx) {
            if (loaded.mod_pins) |*p| cloned_pins = p.clone(h.gpa, mods_mod.realModPinsOps()) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {
                    debug_trace.logf("mcp", "MCP host not reloaded in place, starting a new one err={s} reason=mod pins not copied", .{@errorName(err)});
                    break :reuse;
                },
            };
        }
        if (h.reloadWithPins(
            loaded.configs.items,
            &inherited,
            try renderNotes(alloc, loaded.diagnostics.items),
            if (build_options.libfx) .{} else if (cloned_pins != null) &cloned_pins.? else null,
            if (build_options.libfx) .{} else loaded.mods_root,
        )) |_| return h else |err| {
            debug_trace.logf("mcp", "MCP host not reloaded in place, starting a new one err={s}", .{@errorName(err)});
        }
    }
    const notes = try renderNotes(alloc, loaded.diagnostics.items);
    errdefer {
        for (notes) |note| alloc.free(note);
        alloc.free(notes);
    }
    const fx_home: ?[]u8 = profile_paths.rootDir(alloc, home) catch |err| blk: {
        debug_trace.logf("mcp", "MCP servers run in this session reason=no fx home err={s}", .{@errorName(err)});
        if (err == error.OutOfMemory) return error.OutOfMemory;
        break :blk null;
    };
    defer if (fx_home) |path| alloc.free(path);
    const h = try mcp_host.Host.create(alloc, io_mod.getIo(), loaded.configs.items, &inherited, .{
        .client_version = build_options.app_version,
        .credentials = .{ .detect = home },
        .workspace_root = workspace_root,
        .questions = extras.questions,
        .notify = extras.notify,
        .slash_commands = extras.slash_commands,
        .idle_ms = mcp_host.idleMs(),
        .share = if (fx_home) |path| .{ .fx_home = path } else null,
        .mod_pins = if (build_options.libfx) .{} else if (loaded.mod_pins != null) &loaded.mod_pins.? else null,
        .mods_root = if (build_options.libfx) .{} else loaded.mods_root,
    }, builtins);
    h.notes = notes;
    return h;
}

pub fn renderNotes(alloc: Allocator, diagnostics: []const project_config.WorkspaceDiagnostic) ![]const []const u8 {
    const notes = try alloc.alloc([]const u8, diagnostics.len);
    var rendered: usize = 0;
    errdefer {
        for (notes[0..rendered]) |note| alloc.free(note);
        alloc.free(notes);
    }
    for (diagnostics, notes) |diagnostic, *note| {
        note.* = try project_config.renderWorkspaceDiagnostic(alloc, diagnostic);
        rendered += 1;
    }
    return notes;
}

fn traceChoiceDiagnostics(diagnostics: []const project_config.WorkspaceDiagnostic) void {
    if (!debug_trace.isScopeEnabled("mcp")) return;
    for (diagnostics) |diagnostic| {
        var name_buf: [256]u8 = undefined;
        debug_trace.logf(
            "mcp",
            "workspace MCP choice diagnostic cause={s} server={s}",
            .{
                @tagName(diagnostic.cause),
                if (diagnostic.server_name) |name|
                    debug_trace.terminalPreview(name_buf[0..], name)
                else
                    "none",
            },
        );
    }
}

fn traceWorkspaceDiagnostics(diagnostics: []const project_config.WorkspaceDiagnostic) void {
    if (!debug_trace.isScopeEnabled("mcp")) return;
    for (diagnostics) |diagnostic| {
        var name_buf: [256]u8 = undefined;
        var variable_buf: [160]u8 = undefined;
        debug_trace.logf(
            "mcp",
            "workspace MCP config skipped cause={s} server={s} field={s} variable={s}",
            .{
                @tagName(diagnostic.cause),
                if (diagnostic.server_name) |name|
                    debug_trace.terminalPreview(name_buf[0..], name)
                else
                    "none",
                if (diagnostic.environment_field) |field| @tagName(field) else "none",
                if (diagnostic.environment_variable) |name|
                    debug_trace.terminalPreview(variable_buf[0..], name)
                else
                    "none",
            },
        );
    }
}

pub fn inspectProfileConfig(
    alloc: Allocator,
) error{OutOfMemory}!mcp_contract.ProfileConfigDiagnostic {
    const home = io_mod.homeDir() orelse return .clear;
    const config_path = try configPathFromHome(alloc, home);
    defer alloc.free(config_path);

    var skipped: std.ArrayList(project_config.WorkspaceDiagnostic) = .empty;
    defer freeDiagnostics(alloc, &skipped);
    var document = loadProfileDocumentFromPath(alloc, config_path, &skipped) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return .{ .failed = err };
    };
    defer document.deinit(alloc);
    return if (document.diagnostic) |warning|
        .{ .warning = warning }
    else
        .clear;
}

pub fn inspectLocalConfig(
    alloc: Allocator,
    workspace_root: []const u8,
) error{OutOfMemory}!mcp_health.LocalConfigInspection {
    var profile: std.ArrayList(McpServerConfig) = .empty;
    defer freeConfigs(alloc, &profile);
    var mod_configs: std.ArrayList(McpServerConfig) = .empty;
    defer freeConfigs(alloc, &mod_configs);
    var mod_pins: if (build_options.libfx) struct {} else ?mods_mod.ModPins = if (build_options.libfx) .{} else null;
    defer if (comptime !build_options.libfx) if (mod_pins) |*p| p.deinit(alloc);
    var mods_root: if (build_options.libfx) struct {} else ?[]u8 = if (build_options.libfx) .{} else null;
    defer if (comptime !build_options.libfx) if (mods_root) |root| alloc.free(root);

    var profile_notes: std.ArrayList(project_config.WorkspaceDiagnostic) = .empty;
    defer freeDiagnostics(alloc, &profile_notes);
    var profile_diagnostic: mcp_contract.ProfileConfigDiagnostic = .clear;
    if (io_mod.homeDir()) |home| {
        const config_path = try configPathFromHome(alloc, home);
        defer alloc.free(config_path);
        var document = loadProfileDocumentFromPath(alloc, config_path, &profile_notes) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            return emptyLocalInspection(alloc, .{ .failed = err }, @errorName(err));
        };
        defer document.deinit(alloc);
        profile_diagnostic = if (document.diagnostic) |warning|
            .{ .warning = warning }
        else
            .clear;
        profile = document.configs;
        document.configs = .empty;
        if (comptime !build_options.libfx) {
            mod_configs = try loadModServersForProfile(alloc, home, profile.items, null, &mod_pins, &mods_root);
        }
    }

    var choice_load = config_runtime.loadProjectMcpChoices(alloc, workspace_root) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        var empty_workspace: std.ArrayList(McpServerConfig) = .empty;
        var fallback = project_config.mergeNativeWithMods(alloc, &profile, &mod_configs, &empty_workspace) catch return error.OutOfMemory;
        defer freeConfigs(alloc, &fallback);
        return localInspectionFromConfigs(
            alloc,
            fallback.items,
            profile_notes.items,
            profile_diagnostic,
            null,
        );
    };
    defer choice_load.deinit(alloc);
    var workspace = workspace_config.load(
        alloc,
        workspace_root,
        .workspace,
        choice_load.choices,
    ) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return emptyLocalInspection(
            alloc,
            profile_diagnostic,
            @errorName(err),
        );
    };
    defer workspace.deinit(alloc);
    var configs = project_config.mergeNativeWithMods(
        alloc,
        &profile,
        &mod_configs,
        &workspace.configs,
    ) catch return error.OutOfMemory;
    defer freeConfigs(alloc, &configs);
    const notes = try alloc.alloc(project_config.WorkspaceDiagnostic, profile_notes.items.len + workspace.diagnostics.items.len);
    defer alloc.free(notes);
    @memcpy(notes[0..profile_notes.items.len], profile_notes.items);
    @memcpy(notes[profile_notes.items.len..], workspace.diagnostics.items);
    return localInspectionFromConfigs(
        alloc,
        configs.items,
        notes,
        profile_diagnostic,
        null,
    );
}

fn freeDiagnostics(alloc: Allocator, notes: *std.ArrayList(project_config.WorkspaceDiagnostic)) void {
    for (notes.items) |*note| note.deinit(alloc);
    notes.deinit(alloc);
}

fn emptyLocalInspection(
    alloc: Allocator,
    profile_diagnostic: mcp_contract.ProfileConfigDiagnostic,
    inspection_error: ?[]const u8,
) error{OutOfMemory}!mcp_health.LocalConfigInspection {
    return localInspectionFromConfigs(
        alloc,
        &.{},
        &.{},
        profile_diagnostic,
        inspection_error,
    );
}

fn localInspectionFromConfigs(
    alloc: Allocator,
    configs: []const McpServerConfig,
    diagnostics: []const project_config.WorkspaceDiagnostic,
    profile_diagnostic: mcp_contract.ProfileConfigDiagnostic,
    inspection_error: ?[]const u8,
) error{OutOfMemory}!mcp_health.LocalConfigInspection {
    const servers = try alloc.alloc(mcp_health.ConfiguredServerSnapshot, configs.len);
    var servers_initialized: usize = 0;
    errdefer {
        for (servers[0..servers_initialized]) |*server| server.deinit(alloc);
        alloc.free(servers);
    }
    for (configs, 0..) |config, index| {
        var encoded_name = try text_utils.encodeTerminalSafe(alloc, config.name, 256);
        errdefer encoded_name.deinit(alloc);
        const mod_name = if (config.mod_name) |m| try alloc.dupe(u8, m) else null;
        servers[index] = .{
            .configured_name = encoded_name.bytes,
            .source = config.source,
            .scope = config.scope,
            .mod_name = mod_name,
            .workspace_admission = config.workspace_admission,
            .required = config.required,
            .transport = config.transport,
        };
        encoded_name = undefined;
        servers_initialized += 1;
    }

    const issues = try alloc.alloc(mcp_health.ConfigurationIssue, diagnostics.len);
    var issues_initialized: usize = 0;
    errdefer {
        for (issues[0..issues_initialized]) |*issue| issue.deinit(alloc);
        alloc.free(issues);
    }
    for (diagnostics, 0..) |diagnostic, index| {
        const message = try project_config.renderWorkspaceDiagnostic(alloc, diagnostic);
        errdefer alloc.free(message);
        const mod_name = if (diagnostic.mod_name) |m| try alloc.dupe(u8, m) else null;
        issues[index] = .{
            .message = message,
            .profile = diagnostic.profile,
            .mod_name = mod_name,
        };
        issues_initialized += 1;
    }
    return .{
        .profile_diagnostic = profile_diagnostic,
        .snapshot = .{
            .servers = servers,
            .configuration_issues = issues,
        },
        .inspection_error = inspection_error,
    };
}

pub fn readProfile(alloc: Allocator, path: []const u8, skipped: ?*std.ArrayList(project_config.WorkspaceDiagnostic)) !std.ArrayList(McpServerConfig) {
    const json_text = (config_file.read(alloc, path) catch |err| {
        logConfigFailure("read", path, err);
        return switch (err) {
            error.SymLinkLoop => error.McpConfigLinkLoop,
            error.StreamTooLong => error.McpConfigTooLarge,
            error.DurablePathUnsafe => error.McpConfigNotPlainFile,
            else => err,
        };
    }) orelse return .empty;
    defer alloc.free(json_text);

    return project_config.parseProfileServers(alloc, json_text, skipped) catch |err| {
        logConfigFailure("load", path, err);
        return err;
    };
}

fn loadProfileDocumentFromPath(
    alloc: Allocator,
    path: []const u8,
    skipped: *std.ArrayList(project_config.WorkspaceDiagnostic),
) !project_config.ProfileParseResult {
    const json_text = (try config_file.read(alloc, path)) orelse return .{};
    defer alloc.free(json_text);
    var notes: std.ArrayList(project_config.WorkspaceDiagnostic) = .empty;
    defer freeDiagnostics(alloc, &notes);
    const document = try project_config.parseProfileDocument(alloc, json_text, &notes);
    errdefer {
        var unused = document;
        unused.deinit(alloc);
    }
    try skipped.ensureUnusedCapacity(alloc, notes.items.len);
    var rest: usize = 0;
    for (notes.items) |note| {
        if (note.cause == .invalid_entry) {
            skipped.appendAssumeCapacity(note);
        } else {
            notes.items[rest] = note;
            rest += 1;
        }
    }
    notes.shrinkRetainingCapacity(rest);
    return document;
}

fn freeConfigs(alloc: Allocator, configs: *std.ArrayList(McpServerConfig)) void {
    for (configs.items) |config| {
        var mutable = config;
        mutable.deinit(alloc);
    }
    configs.deinit(alloc);
}

noinline fn logConfigFailure(action: []const u8, path: []const u8, err: anyerror) void {
    debug_trace.logf(
        "mcp",
        "failed to {s} config {s}: {s}",
        .{ action, path, @errorName(err) },
    );
}

const TestHome = struct {
    alloc: Allocator,
    map: std.process.Environ.Map,

    fn install(alloc: Allocator, home: ?[]const u8) !*TestHome {
        const self = try alloc.create(TestHome);
        errdefer alloc.destroy(self);

        self.* = .{
            .alloc = alloc,
            .map = std.process.Environ.Map.init(alloc),
        };
        errdefer self.map.deinit();

        if (home) |value| {
            try self.map.put("HOME", value);
        }

        io_mod.setEnvironMap(&self.map);
        return self;
    }

    fn deinit(self: *TestHome) void {
        io_mod.resetEnvironForTest();
        self.map.deinit();
        const alloc = self.alloc;
        alloc.destroy(self);
    }
};

const ListFixture = struct {
    text: []const u8,
    calls: usize = 0,
    summary_calls: usize = 0,

    fn list(raw_ctx: *anyopaque, alloc: Allocator) ![]u8 {
        const self: *ListFixture = @ptrCast(@alignCast(raw_ctx));
        self.calls += 1;
        return alloc.dupe(u8, self.text);
    }

    fn summary(raw_ctx: *anyopaque, alloc: Allocator) ![]u8 {
        const self: *ListFixture = @ptrCast(@alignCast(raw_ctx));
        self.summary_calls += 1;
        return alloc.dupe(u8, "MCP: no servers configured. Use /mcp add <name> <command> [args...].");
    }
};
