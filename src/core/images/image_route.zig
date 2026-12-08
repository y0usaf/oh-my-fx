const std = @import("std");

pub const Support = enum {
    unknown,
    non_native,
    native,
};

pub const CatalogView = union(enum) {
    down,
    missing,
    listed: Tags,

    pub const Tags = struct {
        vision: bool,
        file_input: bool,
    };
};

pub fn supportFromCatalog(view: CatalogView) Support {
    return switch (view) {
        .down, .missing => .unknown,
        .listed => |tags| if (tags.vision) .native else .non_native,
    };
}

pub const Route = enum {
    native,
    fallback,
    unavailable,
};

pub const VisionMode = enum {
    unavailable,
    optional,
    required,
};

pub const ToolImages = enum {
    none,
    attached,
    withheld_fallback,
    withheld_dead_end,
    withheld_unknown,
};

pub const FailReason = enum {
    capability_unknown,
    no_native_image,
};

pub const Request = struct {
    user_images: bool,
    earlier_images: bool,
    pending_images: bool,
    tool_images: bool,
    fallback: bool,
    catalog_down: bool,
};

pub const State = struct {
    support: Support = .unknown,
    resolved: bool = false,
    notified: bool = false,
    pending: ?Request = null,
};

pub const Event = union(enum) {
    turn_started: Support,
    request_ready: Request,
    capabilities_resolved: Support,
};

pub const Decision = struct {
    route: Route,
    mode: VisionMode,
    tool_images: ToolImages,
    earlier_images: ToolImages,
};

pub const Effect = union(enum) {
    resolve_capabilities,
    notify_catalog_down,
    send: Decision,
    fail: FailReason,
};

pub const max_effects = 2;

pub const Output = struct {
    state: State,
    buffer: [max_effects]Effect = undefined,
    len: usize = 0,

    pub fn effects(self: *const Output) []const Effect {
        return self.buffer[0..self.len];
    }
};

pub fn step(state: State, event: Event) Output {
    return switch (event) {
        .turn_started => |support| .{ .state = .{ .support = support } },
        .request_ready => |request| onRequest(state, request),
        .capabilities_resolved => |support| onResolved(state, support),
    };
}

fn onRequest(state: State, request: Request) Output {
    if (state.pending != null) {
        var next = state;
        next.pending = request;
        return .{ .state = next };
    }
    if (state.support == .unknown and !state.resolved and hasImages(request)) {
        var next = state;
        next.resolved = true;
        next.pending = request;
        return withEffects(next, &.{.resolve_capabilities});
    }
    return decide(state, request);
}

fn onResolved(state: State, support: Support) Output {
    const request = state.pending orelse return .{ .state = state };
    var next = state;
    next.support = support;
    next.pending = null;
    return decide(next, request);
}

fn decide(state: State, request: Request) Output {
    const chosen = decision(state.support, request);
    if (request.user_images and chosen.route == .unavailable) {
        const reason: FailReason = if (state.support == .unknown) .capability_unknown else .no_native_image;
        return withEffects(state, &.{.{ .fail = reason }});
    }
    if (withholdsUnknown(chosen) and request.catalog_down and !state.notified) {
        var next = state;
        next.notified = true;
        return withEffects(next, &.{ .notify_catalog_down, .{ .send = chosen } });
    }
    return withEffects(state, &.{.{ .send = chosen }});
}

fn hasImages(request: Request) bool {
    return request.user_images or request.earlier_images or request.tool_images;
}

fn withholdsUnknown(chosen: Decision) bool {
    return chosen.tool_images == .withheld_unknown or chosen.earlier_images == .withheld_unknown;
}

pub fn decision(support: Support, request: Request) Decision {
    const route: Route = switch (support) {
        .native => .native,
        .unknown => .unavailable,
        .non_native => if (request.fallback) .fallback else .unavailable,
    };
    const mode: VisionMode = if (route != .fallback)
        .unavailable
    else if (request.pending_images)
        .required
    else
        .optional;
    return .{
        .route = route,
        .mode = mode,
        .tool_images = held(request.tool_images, support, route),
        .earlier_images = held(request.earlier_images, support, route),
    };
}

fn held(present: bool, support: Support, route: Route) ToolImages {
    if (!present) return .none;
    return switch (support) {
        .native => .attached,
        .unknown => .withheld_unknown,
        .non_native => if (route == .fallback) .withheld_fallback else .withheld_dead_end,
    };
}

fn withEffects(state: State, list: []const Effect) Output {
    var out: Output = .{ .state = state, .len = list.len };
    @memcpy(out.buffer[0..list.len], list);
    return out;
}

pub const Abstract = struct {
    support: Support,
    resolved: bool,
    notified: bool,
    pending: []const Request,
};

pub fn abstract(state: *const State) Abstract {
    return .{
        .support = state.support,
        .resolved = state.resolved,
        .notified = state.notified,
        .pending = if (state.pending) |*request| request[0..1] else &.{},
    };
}

const FuzzDraws = struct {
    smith: *std.testing.Smith,

    fn below(self: FuzzDraws, n: usize, site: u32) usize {
        return self.smith.indexWithHash(n, site);
    }

    fn flag(self: FuzzDraws, site: u32) bool {
        return self.smith.valueWithHash(bool, site);
    }
};

const SeededDraws = struct {
    random: std.Random,

    fn below(self: SeededDraws, n: usize, _: u32) usize {
        return self.random.uintLessThan(usize, n);
    }

    fn flag(self: SeededDraws, _: u32) bool {
        return self.random.boolean();
    }
};
