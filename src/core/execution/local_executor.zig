const std = @import("std");

const command_admission = @import("../permissions/command_admission.zig");
const direct_command = @import("../permissions/direct_command.zig");
const command_runner = @import("../execution/command_runner.zig");
const command_effect = @import("../shell_command/command_effect.zig");

pub const RouteKind = enum {
    direct_read_only,
    approved_shell,
};

pub const PreparedCommand = union(enum) {
    direct_read_only: command_effect.DirectReadOnlyPlan,
    approved_shell: struct {
        command_ctx: command_admission.CommandContext,
        reason: command_effect.ApprovalReason,
        source: ?command_admission.ShellAuthorizationSource = null,
        grant_epoch: ?u64 = null,
        run_command: ?[]const u8 = null,
        termination_grace_ms: ?i64 = null,
    },

    pub fn deinit(self: *PreparedCommand, alloc: std.mem.Allocator) void {
        switch (self.*) {
            .direct_read_only => |*plan| plan.deinit(alloc),
            .approved_shell => |shell| if (shell.run_command) |text| alloc.free(text),
        }
        self.* = undefined;
    }
};

pub const CommandResult = struct {
    route: RouteKind,
    result: command_runner.CommandExecutionResult,
};

pub fn foregroundResultComparisonLimit(
    command: PreparedCommand,
    approved_shell_limit: usize,
) usize {
    return switch (command) {
        .direct_read_only => direct_command.direct_output_limit_bytes,
        .approved_shell => approved_shell_limit,
    };
}

fn shellConfig(
    cfg: command_runner.Config,
    grant_epoch: ?u64,
    termination_grace_ms: ?i64,
) command_runner.Config {
    var bound = cfg;
    bound.shell_grant_epoch = grant_epoch;
    bound.termination_grace_ms = termination_grace_ms;
    return bound;
}

pub fn executePreparedCommand(
    cfg: command_runner.Config,
    alloc: std.mem.Allocator,
    command: PreparedCommand,
) !CommandResult {
    return switch (command) {
        .direct_read_only => |plan| .{
            .route = .direct_read_only,
            .result = try direct_command.executeDirectReadOnly(cfg, alloc, plan),
        },
        .approved_shell => |shell| blk: {
            var result = if (shell.run_command) |launch_text|
                try command_runner.executeRunnerLaunch(
                    shellConfig(cfg, shell.grant_epoch, shell.termination_grace_ms),
                    alloc,
                    launch_text,
                    shell.command_ctx.resolved_cwd,
                )
            else
                try command_runner.executeCommandInEnvironment(
                    shellConfig(cfg, shell.grant_epoch, shell.termination_grace_ms),
                    alloc,
                    shell.command_ctx.command,
                    shell.command_ctx.resolved_cwd,
                    shell.command_ctx.environment,
                );
            if (shell.run_command != null) {
                if (result.command_result) |*foreground| foreground.command = shell.command_ctx.command;
            }
            break :blk CommandResult{ .route = .approved_shell, .result = result };
        },
    };
}
