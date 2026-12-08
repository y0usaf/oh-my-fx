const std = @import("std");
const auto_classifier = @import("auto_classifier.zig");
const command_effect = @import("../shell_command/command_effect.zig");
const command_environment = @import("../execution/command_environment.zig");
const file_mutation_contract = @import("../tooling/file_mutation_contract.zig");
const launch = @import("../runner/runner.zig");
const types = @import("../shared/types.zig");

pub const CommandExecutionMode = enum {
    captured,
    tty,
};

pub const CommandContext = struct {
    command: []const u8,
    resolved_cwd: []const u8,
    target_os: std.Target.Os.Tag,
    environment: command_environment.Environment = .legacy,
    execution_mode: CommandExecutionMode = .captured,
    placement: command_environment.Placement = .local,
    placement_profile: ?[]const u8 = null,
    sandbox: ?*const launch.Launch = null,
    timeout_ms: ?usize = null,
};

pub const AdmissionFingerprint = struct {
    command: []const u8,
    resolved_cwd: []const u8,
    target_os: std.Target.Os.Tag,
    environment: command_environment.Environment = .legacy,
    execution_mode: CommandExecutionMode = .captured,
    placement: command_environment.Placement = .local,
    placement_profile: ?[]const u8 = null,

    pub fn init(ctx: CommandContext) AdmissionFingerprint {
        return .{
            .command = ctx.command,
            .resolved_cwd = ctx.resolved_cwd,
            .target_os = ctx.target_os,
            .environment = ctx.environment,
            .execution_mode = ctx.execution_mode,
            .placement = ctx.placement,
            .placement_profile = ctx.placement_profile,
        };
    }

    pub fn matches(self: AdmissionFingerprint, ctx: CommandContext) bool {
        return std.mem.eql(u8, self.command, ctx.command) and
            std.mem.eql(u8, self.resolved_cwd, ctx.resolved_cwd) and
            self.target_os == ctx.target_os and
            self.environment.eql(ctx.environment) and
            self.execution_mode == ctx.execution_mode and
            self.placement == ctx.placement and
            sameProfile(self.placement_profile, ctx.placement_profile);
    }

    pub fn eql(self: AdmissionFingerprint, other: AdmissionFingerprint) bool {
        return self.matches(.{
            .command = other.command,
            .resolved_cwd = other.resolved_cwd,
            .target_os = other.target_os,
            .environment = other.environment,
            .execution_mode = other.execution_mode,
            .placement = other.placement,
            .placement_profile = other.placement_profile,
        });
    }
};

pub fn keepsPlacement(
    fingerprint: AdmissionFingerprint,
    placement: command_environment.Placement,
    profile: ?[]const u8,
) bool {
    return fingerprint.placement == placement and sameProfile(fingerprint.placement_profile, profile);
}

fn sameProfile(a: ?[]const u8, b: ?[]const u8) bool {
    return std.mem.eql(u8, a orelse "default", b orelse "default");
}

pub const ShellAuthorizationSource = enum {
    configured_rule,
    session_state,
    session_grant,
    interactive_once,
    interactive_always,
    auto_mode,
    auto_classifier,
    yolo,
    js_host,
    hook,
};

pub const CommandExecutionAuthority = union(enum) {
    direct_only: AdmissionFingerprint,
    shell_allowed: struct {
        fingerprint: AdmissionFingerprint,
        source: ShellAuthorizationSource,
        grant_epoch: ?u64 = null,
    },
};

pub const VisionPathExecutionTarget = struct {
    canonical_path: []const u8,
    identity: file_mutation_contract.FileIdentity,
};

pub const VisionPathExecutionAuthority = struct {
    targets: []const VisionPathExecutionTarget,
};

pub const ToolExecutionAuthority = union(enum) {
    ordinary,
    run_command: CommandExecutionAuthority,
    file_mutation: file_mutation_contract.FileExecutionAuthorization,
    vision_paths: VisionPathExecutionAuthority,
};

const HumanApprovalKind = enum {
    none,
    once,
    always,
};

pub const HumanApprovalProvenance = struct {
    kind: HumanApprovalKind,
    shell_epoch: u64,
};

pub const no_human_approval: HumanApprovalProvenance = .{ .kind = .none, .shell_epoch = 0 };

pub const PermissionOutcome = struct {
    decision: types.ToolPermissionDecision = .policy_denied,
    execution_authority: ?ToolExecutionAuthority = null,
    human_approval: HumanApprovalProvenance = no_human_approval,
    denial_reason: ?types.ToolPermissionDenialReason = null,
    requirement: ?PermissionRequirement = null,
    tool_failure: ?[]const u8 = null,
    display_output: ?[]const u8 = null,
    feedback: ?[]const u8 = null,
    auto_review_result: ?auto_classifier.Result = null,
    auto_review_failure: ?auto_classifier.InvalidReason = null,
    review_explanation: ?[]const u8 = null,
};

pub const PermissionRequirement = enum {
    configured_rule,
    approval_required,
};

pub const DefaultApproval = union(enum) {
    direct_only: AdmissionFingerprint,
    approval_required: command_effect.ApprovalReason,
};

pub fn defaultForRunCommand(
    alloc: std.mem.Allocator,
    command_ctx: CommandContext,
    permission_mode: types.PermissionMode,
) DefaultApproval {
    const requires_shell_authority = command_ctx.execution_mode == .tty or
        switch (command_ctx.environment) {
            .user => true,
            .clean => permission_mode != .auto,
            .legacy, .workspace_clean => false,
        };
    if (requires_shell_authority) {
        return .{ .approval_required = .dynamic_shell };
    }
    var admission = command_effect.plan(
        alloc,
        command_ctx.command,
        command_ctx.resolved_cwd,
        false,
        command_ctx.target_os,
    ) catch return .{ .approval_required = .planning_failure };
    defer admission.deinit(alloc);

    return switch (admission) {
        .direct_read_only => .{ .direct_only = .init(command_ctx) },
        .approval_required => |reason| .{ .approval_required = reason },
    };
}
