const std = @import("std");
const command_lex = @import("../shell_command/command_lex.zig");
const command_specs = @import("command_specs.zig");

const SlashKind = command_specs.SlashKind;
const SlashRegistry = command_specs.SlashRegistry;

pub const ParsedCommand = union(enum) {
    quit,
    clear_screen,
    new_session,
    launch_instance: []const u8,
    close_instance,
    show_agents,
    reset_session,
    resume_session,
    rename_session: []const u8,
    fork_session,
    help,
    login,
    logout: []const u8,
    provider,
    status,
    image: []const u8,
    images: []const u8,
    model: []const u8,
    effort: []const u8,
    permissions: []const u8,
    allowlist: []const u8,
    stats,
    usage,
    undo,
    mcp: []const u8,
    hook: []const u8,
    trust: []const u8,
    mods: []const u8,
    skills: []const u8,
    copy: []const u8,
    feedback,
    trace,
    compact,
    settings: []const u8,
    credits,
    paste,
    fast: []const u8,
    ultrafast: []const u8,
    statusline: []const u8,
    notifications: []const u8,
    theme: []const u8,
    workspace: []const u8,
    shell: []const u8,
    sandbox: []const u8,
    version,
    unknown,
};

pub const ChordCommandRoute = enum { run_now, open_catalog, preview, refuse };

pub fn chordCommandRoute(parsed: ParsedCommand) ChordCommandRoute {
    return switch (parsed) {
        .fast, .version, .status, .stats, .usage, .help => .run_now,
        .effort => |level| if (blankArgs(level)) .preview else .run_now,
        .ultrafast => |rest| if (ultrafastReadOrToggle(rest)) .run_now else .preview,
        .model => |query| if (blankArgs(query)) .open_catalog else .preview,
        .credits, .statusline, .notifications => .preview,
        else => .refuse,
    };
}

fn blankArgs(rest: []const u8) bool {
    return std.mem.trim(u8, rest, " \t").len == 0;
}

fn ultrafastReadOrToggle(rest: []const u8) bool {
    const arg = std.mem.trim(u8, rest, " \t");
    return std.ascii.eqlIgnoreCase(arg, "") or std.ascii.eqlIgnoreCase(arg, "status") or
        std.ascii.eqlIgnoreCase(arg, "on") or std.ascii.eqlIgnoreCase(arg, "off");
}

pub const CommandHandlers = struct {
    ctx: *anyopaque,
    quit: *const fn (ctx: *anyopaque) anyerror!void,
    clear_screen: *const fn (ctx: *anyopaque) anyerror!void,
    new_session: *const fn (ctx: *anyopaque) anyerror!void,
    launch_instance: *const fn (ctx: *anyopaque, rest: []const u8) anyerror!void,
    close_instance: *const fn (ctx: *anyopaque) anyerror!void,
    show_agents: *const fn (ctx: *anyopaque) anyerror!void,
    reset_session: *const fn (ctx: *anyopaque) anyerror!void,
    resume_session: *const fn (ctx: *anyopaque) anyerror!void,
    fork_session: *const fn (ctx: *anyopaque) anyerror!void,
    show_help: *const fn (ctx: *anyopaque) anyerror!void,
    login: *const fn (ctx: *anyopaque) anyerror!void,
    logout: *const fn (ctx: *anyopaque, rest: []const u8) anyerror!void,
    provider: *const fn (ctx: *anyopaque) anyerror!void,
    show_status: *const fn (ctx: *anyopaque) anyerror!void,
    attach_image: *const fn (ctx: *anyopaque, path: []const u8) anyerror!void,
    manage_images: *const fn (ctx: *anyopaque, rest: []const u8) anyerror!void,
    handle_model: *const fn (ctx: *anyopaque, query: []const u8) anyerror!void,
    handle_effort: *const fn (ctx: *anyopaque, rest: []const u8) anyerror!void,
    handle_permissions: *const fn (ctx: *anyopaque, rest: []const u8) anyerror!void,
    handle_allowlist: *const fn (ctx: *anyopaque, rest: []const u8) anyerror!void,
    show_stats: *const fn (ctx: *anyopaque) anyerror!void,
    show_usage: *const fn (ctx: *anyopaque) anyerror!void,
    undo_last: *const fn (ctx: *anyopaque) anyerror!void,
    handle_mcp: *const fn (ctx: *anyopaque, rest: []const u8) anyerror!void,
    handle_hook: *const fn (ctx: *anyopaque, rest: []const u8) anyerror!void,
    trust: *const fn (ctx: *anyopaque, rest: []const u8) anyerror!void,
    handle_mods: *const fn (ctx: *anyopaque, rest: []const u8) anyerror!void,
    handle_skills: *const fn (ctx: *anyopaque, rest: []const u8) anyerror!void,
    copy_last: *const fn (ctx: *anyopaque, target: []const u8) anyerror!void,
    submit_feedback: *const fn (ctx: *anyopaque) anyerror!void,
    create_trace: *const fn (ctx: *anyopaque) anyerror!void,
    compact_history: *const fn (ctx: *anyopaque) anyerror!void,
    handle_settings: *const fn (ctx: *anyopaque, rest: []const u8) anyerror!void,
    show_credits: *const fn (ctx: *anyopaque) anyerror!void,
    paste_clipboard: *const fn (ctx: *anyopaque) anyerror!void,
    handle_fast: *const fn (ctx: *anyopaque, rest: []const u8) anyerror!void,
    handle_ultrafast: *const fn (ctx: *anyopaque, rest: []const u8) anyerror!void,
    handle_statusline: *const fn (ctx: *anyopaque, rest: []const u8) anyerror!void,
    rename_session: *const fn (ctx: *anyopaque, rest: []const u8) anyerror!void,
    handle_notifications: *const fn (ctx: *anyopaque, rest: []const u8) anyerror!void,
    handle_theme: *const fn (ctx: *anyopaque, rest: []const u8) anyerror!void,
    handle_workspace: *const fn (ctx: *anyopaque, rest: []const u8) anyerror!void,
    handle_shell: *const fn (ctx: *anyopaque, rest: []const u8) anyerror!void,
    handle_sandbox: *const fn (ctx: *anyopaque, rest: []const u8) anyerror!void,
    show_version: *const fn (ctx: *anyopaque) anyerror!void,
    unknown: *const fn (ctx: *anyopaque, cmd: []const u8) anyerror!void,
};

fn command_payload(kind: SlashKind, cmd: []const u8, prefix: []const u8) []const u8 {
    const text = cmd[prefix.len..];
    return switch (kind) {
        .mcp, .hook, .mods => command_lex.trimCommand(text),
        else => std.mem.trim(u8, text, " \t"),
    };
}

fn parsedCommand(kind: SlashKind, payload: []const u8) ParsedCommand {
    return switch (kind) {
        .quit => .quit,
        .clear_screen => .clear_screen,
        .new_session => .new_session,
        .launch_instance => .{ .launch_instance = payload },
        .close_instance => .close_instance,
        .show_agents => .show_agents,
        .reset_session => .reset_session,
        .resume_session => .resume_session,
        .rename_session => .{ .rename_session = payload },
        .fork_session => .fork_session,
        .help => .help,
        .login => .login,
        .logout => .{ .logout = payload },
        .provider => .provider,
        .status => .status,
        .images => .{ .images = payload },
        .image => .{ .image = payload },
        .model => .{ .model = payload },
        .effort => .{ .effort = payload },
        .permissions => .{ .permissions = payload },
        .allowlist => .{ .allowlist = payload },
        .stats => .stats,
        .usage => .usage,
        .undo => .undo,
        .mcp => .{ .mcp = payload },
        .hook => .{ .hook = payload },
        .trust => .{ .trust = payload },
        .mods => .{ .mods = payload },
        .skills => .{ .skills = payload },
        .copy => .{ .copy = payload },
        .feedback => .feedback,
        .trace => .trace,
        .compact => .compact,
        .settings => .{ .settings = payload },
        .credits => .credits,
        .paste => .paste,
        .fast => .{ .fast = payload },
        .ultrafast => .{ .ultrafast = payload },
        .statusline => .{ .statusline = payload },
        .notifications => .{ .notifications = payload },
        .theme => .{ .theme = payload },
        .workspace => .{ .workspace = payload },
        .shell => .{ .shell = payload },
        .sandbox => .{ .sandbox = payload },
        .version => .version,
    };
}

pub fn parse(registry: SlashRegistry, cmd: []const u8) ParsedCommand {
    for (registry.commands) |spec| {
        if (spec.accepts_payload) {
            if (command_specs.matchedSlashPrefix(registry, cmd, spec.kind)) |prefix| {
                return parsedCommand(spec.kind, command_payload(spec.kind, cmd, prefix));
            }
        } else if (command_specs.matchesSlashExact(registry, cmd, spec.kind)) {
            return parsedCommand(spec.kind, "");
        }
    }
    return .unknown;
}

pub fn removedSlashNotice(cmd: []const u8) ?[]const u8 {
    const end = std.mem.findScalar(u8, cmd, ' ') orelse cmd.len;
    if (std.mem.eql(u8, cmd[0..end], "/setup")) return "/setup was removed; use /provider";
    return null;
}

pub fn route(registry: SlashRegistry, handlers: *const CommandHandlers, cmd: []const u8) !void {
    switch (parse(registry, cmd)) {
        .quit => try handlers.quit(handlers.ctx),
        .clear_screen => try handlers.clear_screen(handlers.ctx),
        .new_session => try handlers.new_session(handlers.ctx),
        .launch_instance => |rest| try handlers.launch_instance(handlers.ctx, rest),
        .close_instance => try handlers.close_instance(handlers.ctx),
        .show_agents => try handlers.show_agents(handlers.ctx),
        .reset_session => try handlers.reset_session(handlers.ctx),
        .resume_session => try handlers.resume_session(handlers.ctx),
        .rename_session => |rest| try handlers.rename_session(handlers.ctx, rest),
        .fork_session => try handlers.fork_session(handlers.ctx),
        .help => try handlers.show_help(handlers.ctx),
        .login => try handlers.login(handlers.ctx),
        .logout => |rest| try handlers.logout(handlers.ctx, rest),
        .provider => try handlers.provider(handlers.ctx),
        .status => try handlers.show_status(handlers.ctx),
        .image => |path| try handlers.attach_image(handlers.ctx, path),
        .images => |rest| try handlers.manage_images(handlers.ctx, rest),
        .model => |query| try handlers.handle_model(handlers.ctx, query),
        .effort => |rest| try handlers.handle_effort(handlers.ctx, rest),
        .permissions => |rest| try handlers.handle_permissions(handlers.ctx, rest),
        .allowlist => |rest| try handlers.handle_allowlist(handlers.ctx, rest),
        .stats => try handlers.show_stats(handlers.ctx),
        .usage => try handlers.show_usage(handlers.ctx),
        .undo => try handlers.undo_last(handlers.ctx),
        .mcp => |rest| try handlers.handle_mcp(handlers.ctx, rest),
        .hook => |rest| try handlers.handle_hook(handlers.ctx, rest),
        .trust => |rest| try handlers.trust(handlers.ctx, rest),
        .mods => |rest| try handlers.handle_mods(handlers.ctx, rest),
        .skills => |rest| try handlers.handle_skills(handlers.ctx, rest),
        .copy => |target| try handlers.copy_last(handlers.ctx, target),
        .feedback => try handlers.submit_feedback(handlers.ctx),
        .trace => try handlers.create_trace(handlers.ctx),
        .compact => try handlers.compact_history(handlers.ctx),
        .settings => |rest| try handlers.handle_settings(handlers.ctx, rest),
        .credits => try handlers.show_credits(handlers.ctx),
        .paste => try handlers.paste_clipboard(handlers.ctx),
        .fast => |rest| try handlers.handle_fast(handlers.ctx, rest),
        .ultrafast => |rest| try handlers.handle_ultrafast(handlers.ctx, rest),
        .statusline => |rest| try handlers.handle_statusline(handlers.ctx, rest),
        .notifications => |rest| try handlers.handle_notifications(handlers.ctx, rest),
        .theme => |rest| try handlers.handle_theme(handlers.ctx, rest),
        .workspace => |rest| try handlers.handle_workspace(handlers.ctx, rest),
        .shell => |rest| try handlers.handle_shell(handlers.ctx, rest),
        .sandbox => |rest| try handlers.handle_sandbox(handlers.ctx, rest),
        .version => try handlers.show_version(handlers.ctx),
        .unknown => try handlers.unknown(handlers.ctx, cmd),
    }
}
