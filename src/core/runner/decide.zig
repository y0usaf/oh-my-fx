const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const config = @import("config.zig");
const wildcard = @import("../shared/wildcard.zig");

const parse = config.parse;
const Diagnostic = config.Diagnostic;

pub const Request = enum { local, remote };

pub const Reason = union(enum) {
    floor: []const u8,
    rule: []const u8,
};

pub const Decision = struct {
    target: config.Target,
    reason: ?Reason = null,
};

pub fn reasonLine(arena: std.mem.Allocator, reason: ?Reason, placement: []const u8) std.mem.Allocator.Error!?[]u8 {
    const value = reason orelse return null;
    return switch (value) {
        .floor => |folder| try fmt_rt.allocPrint(arena, "fx: ran isolated because of your folder rule for {s}", .{folder}),
        .rule => |pattern| try fmt_rt.allocPrint(arena, "fx: ran on {s} because of your rule for {s}", .{ placement, pattern }),
    };
}

pub fn timeoutLine(arena: std.mem.Allocator, timeout_ms: usize) std.mem.Allocator.Error![]u8 {
    return fmt_rt.allocPrint(arena, "fx: timed out after {d} ms", .{timeout_ms});
}

pub fn forceStopLine(arena: std.mem.Allocator) std.mem.Allocator.Error![]u8 {
    return arena.dupe(u8, "fx: force stop: the remote command may still run in the sandbox");
}

pub fn decide(cfg: *const config.Config, workspace_root: []const u8, command: []const u8, request: ?Request) Decision {
    const trimmed = std.mem.trim(u8, command, &std.ascii.whitespace);
    const folder = config.longestCovering(cfg.workspaces, workspace_root);
    if (folder) |index| {
        const workspace = cfg.workspaces[index];
        if (workspace.target.placement == .isolated) {
            return floorDecision(cfg, workspace.folder, workspace.target, trimmed, request);
        }
    }
    if (firstMatch(cfg, trimmed, false)) |index| {
        const rule = cfg.rules[index];
        return .{ .target = rule.target, .reason = ruleReason(request, rule.pattern, rule.target) };
    }
    if (request) |asked| return .{ .target = requested(asked) };
    if (folder) |index| return .{ .target = cfg.workspaces[index].target };
    return .{ .target = .{ .placement = .local } };
}

fn floorDecision(
    cfg: *const config.Config,
    folder: []const u8,
    folder_target: config.Target,
    trimmed: []const u8,
    request: ?Request,
) Decision {
    const reason: ?Reason = if (request) |_| Reason{ .floor = folder } else null;
    if (firstMatch(cfg, trimmed, true)) |index| {
        return .{ .target = cfg.rules[index].target, .reason = reason };
    }
    return .{ .target = folder_target, .reason = reason };
}

fn firstMatch(cfg: *const config.Config, trimmed: []const u8, isolated_only: bool) ?usize {
    for (cfg.rules, 0..) |rule, index| {
        if (isolated_only and rule.target.placement != .isolated) continue;
        if (wildcard.match(rule.pattern, trimmed)) return index;
    }
    return null;
}

fn ruleReason(request: ?Request, pattern: []const u8, target: config.Target) ?Reason {
    const asked = request orelse return null;
    if (!differs(asked, target)) return null;
    return Reason{ .rule = pattern };
}

fn requested(asked: Request) config.Target {
    return switch (asked) {
        .local => .{ .placement = .local },
        .remote => .{ .placement = .remote },
    };
}

fn differs(asked: Request, target: config.Target) bool {
    return switch (asked) {
        .local => target.placement != .local,
        .remote => target.placement != .remote,
    };
}
