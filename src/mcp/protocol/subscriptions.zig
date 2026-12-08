const std = @import("std");
const wire = @import("wire.zig");
const core = @import("../core/subscription.zig");

const id_key = "io.modelcontextprotocol/subscriptionId";
const filter_fields = [_][]const u8{ "toolsListChanged", "promptsListChanged", "resourcesListChanged" };

pub fn writeListen(out: *std.Io.Writer, id: wire.RequestId, meta: wire.Meta, filter: core.Filter) wire.EncodeError!void {
    var w: wire.Writer = try .request(out, id, "subscriptions/listen", meta);
    try w.field("notifications");
    var buffer: [96]u8 = undefined;
    var object: std.Io.Writer = .fixed(&buffer);
    try object.writeByte('{');
    var first = true;
    for (filter_fields, 0..) |name, i| if (filter & (@as(core.Filter, 1) << @intCast(i)) != 0) {
        try object.print("{s}\"{s}\":true", .{ if (first) "" else ",", name });
        first = false;
    };
    try object.writeByte('}');
    try w.raw(object.buffered());
    try w.end();
}

pub fn subscriptionId(params: ?[]const u8) ?wire.RequestId {
    var meta: [1]?[]const u8 = undefined;
    wire.objectFields(params orelse return null, &.{"_meta"}, &meta) catch return null;
    var id: [1]?[]const u8 = undefined;
    wire.objectFields(meta[0] orelse return null, &.{id_key}, &id) catch return null;
    return wire.decimal(id[0] orelse return null);
}

pub const Notice = union(enum) {
    acknowledged: core.Filter,
    changed: core.Kind,
    other,
};

pub fn notice(method: []const u8, params: ?[]const u8) Notice {
    if (std.mem.eql(u8, method, "notifications/subscriptions/acknowledged")) return .{ .acknowledged = ackFilter(params) };
    const changed = [_]struct { []const u8, core.Kind }{
        .{ "notifications/tools/list_changed", .tools },
        .{ "notifications/prompts/list_changed", .prompts },
        .{ "notifications/resources/list_changed", .resources },
    };
    for (changed) |c| if (std.mem.eql(u8, method, c[0])) return .{ .changed = c[1] };
    return .other;
}

fn ackFilter(params: ?[]const u8) core.Filter {
    var notifications: [1]?[]const u8 = undefined;
    wire.objectFields(params orelse return 0, &.{"notifications"}, &notifications) catch return 0;
    var flags: [filter_fields.len]?[]const u8 = undefined;
    wire.objectFields(notifications[0] orelse return 0, &filter_fields, &flags) catch return 0;
    var filter: core.Filter = 0;
    for (flags, 0..) |flag, i| if (flag) |v| if (std.mem.eql(u8, v, "true")) {
        filter |= @as(core.Filter, 1) << @intCast(i);
    };
    return filter;
}

pub fn cancelledId(params: ?[]const u8) ?wire.RequestId {
    var found: [1]?[]const u8 = undefined;
    wire.objectFields(params orelse return null, &.{"requestId"}, &found) catch return null;
    return wire.decimal(found[0] orelse return null);
}

const testing = std.testing;
