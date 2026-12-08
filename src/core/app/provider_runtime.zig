const std = @import("std");
const agents = @import("../agents/agents.zig");
const session_codec = @import("../session/session_codec.zig");
const builtin = @import("builtin");
const model_provider = @import("../config/model_provider.zig");
const http_pool = @import("../shared/http_pool.zig");

const Allocator = std.mem.Allocator;

pub const Runtime = struct {
    const Self = @This();

    alloc: Allocator,
    active_provider: model_provider.ProviderId = .gateway,
    model: std.ArrayList(u8) = .empty,
    definitions: @import("../config/configured_provider.zig").Registry = .{},
    model_requests_blocked: bool = false,
    gateway_http_pool: ?*http_pool.HttpPool = null,

    pub fn init(alloc: Allocator) Self {
        return .{ .alloc = alloc };
    }

    pub fn ensureGatewayHttpPool(self: *Self) void {
        if (self.gateway_http_pool != null) return;
        const pool = self.alloc.create(http_pool.HttpPool) catch return;
        pool.* = http_pool.HttpPool.init(self.alloc);
        self.gateway_http_pool = pool;
    }

    pub fn deinit(self: *Self) void {
        if (self.gateway_http_pool) |pool| {
            if (pool.deinit() == .destroyed) self.alloc.destroy(pool);
        }
        self.model.deinit(self.alloc);
        self.definitions.deinit(self.alloc);
        self.* = undefined;
    }

    pub fn selection(self: *const Self) model_provider.ProviderSelection {
        return .{
            .provider = self.active_provider,
            .model = self.model.items,
        };
    }

    pub fn replaceModel(self: *Self, value: []const u8) !void {
        var owned = try self.alloc.dupe(u8, value);
        self.adoptOwned(self.active_provider, &owned);
    }

    pub fn replaceSelection(
        self: *Self,
        target_provider: model_provider.ProviderId,
        model_value: []const u8,
    ) !void {
        const bound = try target_provider.bind(self.definitions);
        var owned = try self.alloc.dupe(u8, model_value);
        self.adoptOwned(bound, &owned);
    }

    pub fn adoptOwned(
        self: *Self,
        target_provider: model_provider.ProviderId,
        owned_model: *[]u8,
    ) void {
        self.model.deinit(self.alloc);
        self.model = .fromOwnedSlice(owned_model.*);
        owned_model.* = &.{};
        self.active_provider = target_provider;
    }
};

pub fn supported(comptime App: type) bool {
    return @hasField(App, "provider_selection") or
        (builtin.is_test and @hasField(App, "selected_model"));
}

pub fn model(app: anytype) []const u8 {
    return modelOf(app, screenAgentIfTracked(app));
}

pub fn modelOf(app: anytype, agent: anytype) []const u8 {
    const App = @TypeOf(app.*);
    if (subagentPreferences(app, agent)) |preferences| return preferences.model;
    if (comptime @hasField(App, "provider_selection")) {
        return app.provider_selection.selection().model;
    }
    if (comptime builtin.is_test and @hasField(App, "selected_model")) {
        return app.selected_model.items;
    }
    @compileError("app must own provider_selection");
}

pub fn runsProcessModel(app: anytype, agent: anytype) bool {
    const App = @TypeOf(app.*);
    if (comptime !agents.hasAgentField(App, "session_persistence")) return false;
    if (comptime !@hasField(@FieldType(@FieldType(App, "main_agent"), "session_persistence"), "process_model_override")) return false;
    const override = agent.session_persistence.process_model_override orelse return false;
    return std.mem.eql(u8, modelOf(app, agent), override);
}

fn tracksSubagentPreferences(comptime App: type) bool {
    if (!@hasField(App, "main_agent") or !@hasField(App, "screen_owner")) return false;
    const Agent = @FieldType(App, "main_agent");
    if (!@hasField(Agent, "session_persistence")) return false;
    return @hasField(@FieldType(Agent, "session_persistence"), "session_preferences");
}

fn screenAgentIfTracked(app: anytype) if (tracksSubagentPreferences(@TypeOf(app.*))) @TypeOf(&app.main_agent) else void {
    if (comptime !tracksSubagentPreferences(@TypeOf(app.*))) return {};
    return agents.screenAgentOf(app);
}

fn subagentPreferences(app: anytype, agent: anytype) ?*const session_codec.DurableSessionPreferences {
    if (comptime !tracksSubagentPreferences(@TypeOf(app.*))) return null;
    if (agent == &app.main_agent) return null;
    if (agent.session_persistence.session_preferences) |*preferences| return preferences;
    return null;
}

fn subagentPreferencesMut(app: anytype, agent: anytype) ?*session_codec.DurableSessionPreferences {
    if (comptime !tracksSubagentPreferences(@TypeOf(app.*))) return null;
    if (agent == &app.main_agent) return null;
    if (agent.session_persistence.session_preferences) |*preferences| return preferences;
    return null;
}

pub fn provider(app: anytype) model_provider.ProviderId {
    return providerOf(app, screenAgentIfTracked(app));
}

pub fn providerOf(app: anytype, agent: anytype) model_provider.ProviderId {
    const App = @TypeOf(app.*);
    if (subagentPreferences(app, agent)) |preferences| return preferences.provider;
    if (comptime @hasField(App, "provider_selection")) {
        return app.provider_selection.selection().provider;
    }
    if (comptime builtin.is_test and @hasField(App, "selected_provider")) {
        return app.selected_provider;
    }
    if (comptime builtin.is_test and @hasField(App, "selected_model")) {
        return .gateway;
    }
    @compileError("app must own provider_selection");
}

pub fn replaceModelFor(app: anytype, agent: anytype, value: []const u8) !void {
    const App = @TypeOf(app.*);
    if (comptime tracksSubagentPreferences(App) and @hasField(App, "main_agent")) {
        if (agent != &app.main_agent) {
            const preferences = subagentPreferencesMut(app, agent) orelse return;
            const owned = try app.alloc.dupe(u8, value);
            app.alloc.free(preferences.model);
            preferences.model = owned;
            return;
        }
    }
    return replaceAppModel(app, value);
}

pub fn replaceSelectionFor(
    app: anytype,
    agent: anytype,
    selected_provider: model_provider.ProviderId,
    value: []const u8,
) !void {
    const App = @TypeOf(app.*);
    if (comptime tracksSubagentPreferences(App) and @hasField(App, "main_agent")) {
        if (agent != &app.main_agent) {
            const preferences = subagentPreferencesMut(app, agent) orelse return;
            try replaceModelFor(app, agent, value);
            preferences.provider = selected_provider;
            return;
        }
    }
    return replaceAppSelection(app, selected_provider, value);
}

pub fn replaceModel(app: anytype, value: []const u8) !void {
    if (subagentPreferencesMut(app, screenAgentIfTracked(app))) |preferences| {
        const owned = try app.alloc.dupe(u8, value);
        app.alloc.free(preferences.model);
        preferences.model = owned;
        return;
    }
    return replaceAppModel(app, value);
}

fn replaceAppModel(app: anytype, value: []const u8) !void {
    const App = @TypeOf(app.*);
    if (comptime @hasField(App, "provider_selection")) {
        return app.provider_selection.replaceModel(value);
    }
    if (comptime builtin.is_test and @hasField(App, "selected_model")) {
        const stable = try app.alloc.dupe(u8, value);
        defer app.alloc.free(stable);
        try app.selected_model.ensureTotalCapacity(app.alloc, stable.len);
        app.selected_model.clearRetainingCapacity();
        app.selected_model.appendSliceAssumeCapacity(stable);
        return;
    }
    @compileError("app must own provider_selection");
}

pub fn replaceSelection(
    app: anytype,
    selected_provider: model_provider.ProviderId,
    value: []const u8,
) !void {
    if (subagentPreferencesMut(app, screenAgentIfTracked(app))) |preferences| {
        try replaceModel(app, value);
        preferences.provider = selected_provider;
        return;
    }
    return replaceAppSelection(app, selected_provider, value);
}

fn replaceAppSelection(
    app: anytype,
    selected_provider: model_provider.ProviderId,
    value: []const u8,
) !void {
    const App = @TypeOf(app.*);
    if (comptime @hasField(App, "provider_selection")) {
        return app.provider_selection.replaceSelection(selected_provider, value);
    }
    if (comptime builtin.is_test and @hasField(App, "selected_model")) {
        if (@hasField(App, "selected_provider")) app.selected_provider = selected_provider;
        return replaceAppModel(app, value);
    }
    @compileError("app must own provider_selection");
}
