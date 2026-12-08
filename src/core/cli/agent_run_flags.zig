const std = @import("std");
const config_runtime = @import("../config/config_runtime.zig");
const model_provider = @import("../config/model_provider.zig");
const types = @import("../shared/types.zig");

const Allocator = std.mem.Allocator;

pub const Flag = enum {
    permission_mode,
    ask,
    auto,
    full_access,
    yolo,
    provider,
    model,
    effort,
    fast,
    no_fast,
    ultrafast,
    no_ultrafast,
    provider_order,
    provider_strict,
    no_provider_strict,
};

pub fn fromId(id: anytype) ?Flag {
    return std.meta.stringToEnum(Flag, @tagName(id));
}

pub const Overrides = struct {
    permission: ?types.PermissionMode = null,
    provider: ?model_provider.ProviderId = null,
    model: ?[]u8 = null,
    effort: ?types.ReasoningEffort = null,
    fast: ?bool = null,
    ultrafast: ?bool = null,
    provider_order: ?[][]const u8 = null,
    provider_strict: ?bool = null,

    pub fn deinit(self: *Overrides, alloc: Allocator) void {
        if (self.model) |model| alloc.free(model);
        if (self.provider_order) |order| freeOrder(alloc, order);
        self.* = .{};
    }

    pub fn apply(self: *Overrides, alloc: Allocator, flag: Flag, value: []const u8) !void {
        switch (flag) {
            .permission_mode => self.permission = types.PermissionMode.parse(value) orelse return error.InvalidAgentRunValue,
            .ask => self.permission = .ask,
            .auto => self.permission = .auto,
            .full_access, .yolo => self.permission = .yolo,
            .provider => self.provider = model_provider.parse(value) orelse return error.InvalidAgentRunValue,
            .model => {
                const model = std.mem.trim(u8, value, " \t\r\n");
                if (model.len == 0) return error.InvalidAgentRunValue;
                const owned = try alloc.dupe(u8, model);
                if (self.model) |old| alloc.free(old);
                self.model = owned;
            },
            .effort => self.effort = types.ReasoningEffort.parse(value) orelse return error.InvalidAgentRunValue,
            .fast => {
                self.fast = true;
                self.ultrafast = false;
            },
            .no_fast => self.fast = false,
            .ultrafast => {
                self.ultrafast = true;
                self.fast = false;
            },
            .no_ultrafast => self.ultrafast = false,
            .provider_order => {
                const order = switch (config_runtime.parseProviderOrderList(alloc, value)) {
                    .ok => |maybe| maybe orelse return error.InvalidAgentRunValue,
                    .invalid => return error.InvalidAgentRunValue,
                };
                if (self.provider_order) |old| freeOrder(alloc, old);
                self.provider_order = order;
            },
            .provider_strict => self.provider_strict = true,
            .no_provider_strict => self.provider_strict = false,
        }
    }
};

fn freeOrder(alloc: Allocator, order: [][]const u8) void {
    for (order) |slug| alloc.free(@constCast(slug));
    if (order.len > 0) alloc.free(order);
}
