const std = @import("std");
const builtin = @import("builtin");
const host_target = @import("../hosts/target.zig");
const command_admission = @import("../permissions/command_admission.zig");
const command_effect = @import("../shell_command/command_effect.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const local_executor = @import("local_executor.zig");
const command_runner = @import("../execution/command_runner.zig");
const launch = @import("../runner/runner.zig");

pub const RouteKind = local_executor.RouteKind;
pub const PreparedCommandRoute = local_executor.PreparedCommand;
pub const RoutedCommandResult = local_executor.CommandResult;

pub fn foregroundResultComparisonLimit(
    route: PreparedCommandRoute,
    approved_shell_limit: usize,
) usize {
    return local_executor.foregroundResultComparisonLimit(route, approved_shell_limit);
}

pub fn prepareAuthorizedRoute(
    alloc: std.mem.Allocator,
    command_ctx: command_admission.CommandContext,
    authority: command_admission.CommandExecutionAuthority,
) !PreparedCommandRoute {
    if (command_ctx.target_os != builtin.target.os.tag) return error.CommandTargetMismatch;
    return switch (authority) {
        .direct_only => |fingerprint| blk: {
            if (!fingerprint.matches(command_ctx)) return error.CommandAdmissionChanged;
            if (!host_target.is_wasm and command_ctx.placement != .local) break :blk try placedRoute(alloc, command_ctx, null, null);
            var admission = command_effect.plan(
                alloc,
                command_ctx.command,
                command_ctx.resolved_cwd,
                false,
                command_ctx.target_os,
            ) catch return error.CommandAdmissionChanged;
            switch (admission) {
                .direct_read_only => |plan| {
                    debug_trace.logf("core", "shell.run authority=direct_only route=direct_read_only", .{});
                    break :blk .{ .direct_read_only = plan };
                },
                .approval_required => {
                    admission.deinit(alloc);
                    return error.CommandAdmissionChanged;
                },
            }
        },
        .shell_allowed => |shell| blk: {
            if (!shell.fingerprint.matches(command_ctx)) {
                return error.CommandAuthorityContextMismatch;
            }
            if (!host_target.is_wasm and command_ctx.placement != .local) {
                break :blk try placedRoute(alloc, command_ctx, shell.source, shell.grant_epoch);
            }
            if (command_ctx.environment.requiresShellRoute()) {
                debug_trace.logf(
                    "core",
                    "shell.run authority=shell_allowed source={s} route=approved_shell environment={s}",
                    .{
                        @tagName(shell.source),
                        @tagName(std.meta.activeTag(command_ctx.environment)),
                    },
                );
                break :blk .{ .approved_shell = .{
                    .command_ctx = command_ctx,
                    .reason = .dynamic_shell,
                    .source = shell.source,
                    .grant_epoch = shell.grant_epoch,
                } };
            }
            const admission = command_effect.plan(
                alloc,
                command_ctx.command,
                command_ctx.resolved_cwd,
                false,
                command_ctx.target_os,
            ) catch break :blk .{ .approved_shell = .{
                .command_ctx = command_ctx,
                .reason = .planning_failure,
                .source = shell.source,
                .grant_epoch = shell.grant_epoch,
            } };
            switch (admission) {
                .direct_read_only => |plan| {
                    debug_trace.logf("core", "shell.run authority=shell_allowed source={s} route=direct_read_only", .{@tagName(shell.source)});
                    break :blk .{ .direct_read_only = plan };
                },
                .approval_required => |reason| {
                    debug_trace.logf("core", "shell.run authority=shell_allowed source={s} route=approved_shell reason={s}", .{ @tagName(shell.source), @tagName(reason) });
                    break :blk .{ .approved_shell = .{
                        .command_ctx = command_ctx,
                        .reason = reason,
                        .source = shell.source,
                        .grant_epoch = shell.grant_epoch,
                    } };
                },
            }
        },
    };
}

fn placedRoute(
    alloc: std.mem.Allocator,
    command_ctx: command_admission.CommandContext,
    source: ?command_admission.ShellAuthorizationSource,
    grant_epoch: ?u64,
) !PreparedCommandRoute {
    if (comptime host_target.is_wasm) return error.SandboxUnavailable;
    const sandbox = command_ctx.sandbox orelse return error.SandboxUnavailable;
    const run_command = try launch.invocation(
        alloc,
        sandbox,
        command_ctx.command,
        command_ctx.resolved_cwd,
        command_ctx.placement,
        command_ctx.placement_profile,
        command_ctx.timeout_ms,
    );
    debug_trace.logf(
        "core",
        "shell.run placement={s} route=approved_shell provider",
        .{@tagName(command_ctx.placement)},
    );
    return .{ .approved_shell = .{
        .command_ctx = command_ctx,
        .reason = .dynamic_shell,
        .source = source,
        .grant_epoch = grant_epoch,
        .run_command = run_command,
        .termination_grace_ms = @as(i64, sandbox.grace_ms),
    } };
}

pub fn executePreparedRoute(
    cfg: command_runner.Config,
    alloc: std.mem.Allocator,
    route: PreparedCommandRoute,
) !RoutedCommandResult {
    return local_executor.executePreparedCommand(cfg, alloc, route);
}

pub fn executePlannedCommand(
    cfg: command_runner.Config,
    alloc: std.mem.Allocator,
    command_ctx: command_admission.CommandContext,
    authority: command_admission.CommandExecutionAuthority,
) !RoutedCommandResult {
    try validateConfigContext(cfg, command_ctx);
    const route = try prepareAuthorizedRoute(alloc, command_ctx, authority);
    return executePreparedRoute(cfg, alloc, route);
}

pub fn validateConfigContext(
    cfg: command_runner.Config,
    command_ctx: command_admission.CommandContext,
) !void {
    _ = cfg;
    if (command_ctx.target_os != builtin.target.os.tag) return error.CommandTargetMismatch;
}
