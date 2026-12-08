const std = @import("std");
const types = @import("../shared/types.zig");
const text_utils = @import("../shared/text_utils.zig");
const model_provider = @import("model_provider.zig");
const image_route = @import("../images/image_route.zig");

pub const CacheMarkers = enum { none, anthropic, openai, bedrock };

pub const ProviderCompaction = enum { anthropic, openai };

pub const ResolvedProviderOptions = struct {
    reasoning: ?types.ReasoningEffort = null,
    fast: bool = false,
    ultrafast: bool = false,
    parallel_tool_calls: ?bool = null,
    prompt_caching: bool = false,
    cache_markers: CacheMarkers = .none,
    skip_cache_writes: bool = false,
    single_system_message: bool = false,
    compaction: ?ProviderCompaction = null,
    provider_order: []const []const u8 = &.{},
    provider_strict: bool = false,
    effort_updates: ?EffortUpdates = null,
};

pub const GatewayRouting = struct {
    order: []const []const u8 = &.{},
    strict: bool = false,

    pub const Purpose = enum {
        agent,
        side,
    };

    pub fn on(provider: model_provider.ProviderId, order: []const []const u8, strict: bool) GatewayRouting {
        if (provider != .gateway) return .{};
        return .{ .order = order, .strict = strict };
    }

    pub fn apply(self: GatewayRouting, options: ResolvedProviderOptions, purpose: Purpose) ResolvedProviderOptions {
        var routed = options;
        const sends = purpose == .agent or self.strict;
        routed.provider_order = if (sends) self.order else &.{};
        routed.provider_strict = sends and self.strict;
        return routed;
    }
};

pub const EffortUpdates = struct {
    listed: ReasoningEffortOptions,

    pub fn sends(self: *const EffortUpdates, update: types.ReasoningEffort) bool {
        return listsEffort(self.listed.slice(), update);
    }
};

pub const ReasoningEffortOptions = struct {
    values: [types.ReasoningEffort.max_options]types.ReasoningEffort = undefined,
    len: usize = 0,

    pub fn fromSlice(source: []const types.ReasoningEffort) ReasoningEffortOptions {
        var result: ReasoningEffortOptions = .{};
        result.len = @min(source.len, result.values.len);
        for (source[0..result.len], 0..) |value, index| result.values[index] = value;
        return result;
    }

    pub fn slice(self: *const ReasoningEffortOptions) []const types.ReasoningEffort {
        return self.values[0..self.len];
    }
};

pub const ImageInputSupport = image_route.Support;

pub const GatewayMetadata = struct {
    supports_reasoning: bool = false,
    reasoning_efforts: ReasoningEffortOptions = .{},
    supports_fast_mode: bool = false,
    supports_ultrafast_mode: bool = false,
    supports_tool_use: bool = false,
    supports_vision: bool = false,
    supports_file_input: bool = false,
    supports_web_search: bool = false,
    supports_explicit_caching: bool = false,
    supports_implicit_caching: bool = false,
    context_window: ?u32 = null,
    max_output_tokens: ?u32 = null,
};

pub const Capabilities = struct {
    supports_reasoning: bool = false,
    reasoning_efforts: ReasoningEffortOptions = .{},
    supports_fast_mode: bool = false,
    supports_ultrafast_mode: bool = false,
    catalog_listed: bool = false,
    catalog_loading: bool = false,
    intrinsic_fast: bool = false,
    supports_tool_use: bool = false,
    supports_vision: bool = false,
    supports_file_input: bool = false,
    image_input_support: ImageInputSupport = .unknown,
    supports_web_search: bool = false,
    supports_explicit_caching: bool = false,
    supports_implicit_caching: bool = false,
    parallel_tool_calls: ?bool = null,
    context_window: ?u32 = null,
    max_output_tokens: ?u32 = null,
};

pub fn expectCapabilitiesEqualForTest(expected: Capabilities, actual: Capabilities) !void {
    var defined = [2]Capabilities{ expected, actual };
    for (&defined) |*capabilities| {
        const efforts = &capabilities.reasoning_efforts;
        @memset(efforts.values[efforts.len..], .auto);
    }
    try std.testing.expectEqualDeep(defined[0], defined[1]);
}

pub const ResolveError = error{Cancelled};

pub const Resolver = struct {
    ctx: *anyopaque,
    resolve_fn: *const fn (
        ctx: *anyopaque,
        arena: std.mem.Allocator,
        model: []const u8,
    ) ResolveError!Capabilities,

    pub fn resolve(self: Resolver, arena: std.mem.Allocator, model: []const u8) ResolveError!Capabilities {
        return self.resolve_fn(self.ctx, arena, model);
    }
};

pub fn mergeCapabilities(capabilities_value: Capabilities, gateway_metadata: ?GatewayMetadata) Capabilities {
    var capabilities = capabilities_value;
    if (gateway_metadata) |metadata| {
        capabilities.catalog_listed = true;
        capabilities.supports_reasoning = metadata.supports_reasoning or metadata.reasoning_efforts.len > 0;
        capabilities.reasoning_efforts = metadata.reasoning_efforts;
        capabilities.supports_fast_mode = metadata.supports_fast_mode;
        capabilities.supports_ultrafast_mode = metadata.supports_ultrafast_mode;
        capabilities.supports_tool_use = metadata.supports_tool_use;
        capabilities.supports_vision = metadata.supports_vision;
        capabilities.supports_file_input = metadata.supports_file_input;
        capabilities.image_input_support = image_route.supportFromCatalog(.{ .listed = .{
            .vision = metadata.supports_vision,
            .file_input = metadata.supports_file_input,
        } });
        capabilities.supports_web_search = metadata.supports_web_search;
        capabilities.supports_explicit_caching = metadata.supports_explicit_caching;
        capabilities.supports_implicit_caching = metadata.supports_implicit_caching;
        if (metadata.context_window) |window| capabilities.context_window = window;
        if (metadata.max_output_tokens) |tokens| capabilities.max_output_tokens = tokens;
    }
    return capabilities;
}

pub fn resolveCapabilities(model: []const u8, gateway_metadata: ?GatewayMetadata) Capabilities {
    return mergeCapabilities(capabilitiesForModel(model), gateway_metadata);
}

pub fn capabilitiesForModel(model: []const u8) Capabilities {
    return .{ .intrinsic_fast = std.mem.endsWith(u8, model, "-fast") };
}

pub fn resolveForApp(comptime App: type, app: *App, model: []const u8) Capabilities {
    const generic = capabilitiesForModel(model);
    var capabilities = if (comptime @hasDecl(App, "resolvedModelCapabilities"))
        app.resolvedModelCapabilities(model)
    else
        generic;
    capabilities.intrinsic_fast = capabilities.intrinsic_fast or generic.intrinsic_fast;
    return capabilities;
}

const full_window_output_tokens: u32 = 32_768;
const full_window_output_divisor: u32 = 8;

pub fn emptyLengthRetryOutputTokens(capabilities: Capabilities) ?u32 {
    const window = capabilities.context_window orelse return full_window_output_tokens;
    const bounded = @min(full_window_output_tokens, window / full_window_output_divisor);
    return if (bounded == 0) null else bounded;
}

const cut_reply_output_tokens: u32 = 65_536;

pub fn cutReplyOutputTokens(capabilities: Capabilities) ?u32 {
    const advertised = capabilities.max_output_tokens orelse return emptyLengthRetryOutputTokens(capabilities);
    const window = capabilities.context_window orelse return null;
    if (advertised < window) return null;
    const bound = @min(full_window_output_tokens, window / full_window_output_divisor);
    const raised = @min(@min(cut_reply_output_tokens, window / full_window_output_divisor), advertised);
    return if (raised > bound) raised else null;
}

pub fn lengthResendEffort(capabilities: Capabilities, current: types.ReasoningEffort) ?types.ReasoningEffort {
    const low = types.ReasoningEffort.literal("low");
    if (!listsEffort(capabilities.reasoning_efforts.slice(), low)) return null;
    const low_index = reasoningEffortIndex(capabilities, low);
    const current_index = reasoningEffortIndex(capabilities, current);
    return if (current_index == 0 or low_index < current_index) low else null;
}

pub fn requestOutputTokens(capabilities: Capabilities) ?u32 {
    const advertised = capabilities.max_output_tokens orelse return null;
    const window = capabilities.context_window orelse return advertised;
    if (advertised < window) return advertised;
    return @min(full_window_output_tokens, window / full_window_output_divisor);
}

pub fn reasoningEffortSupported(capabilities: Capabilities, effort: types.ReasoningEffort) bool {
    if (effort.isDefault()) return true;
    for (capabilities.reasoning_efforts.slice()) |option| {
        if (option.eql(effort)) return true;
    }
    return false;
}

const effort_ladder = [_][]const u8{ "none", "minimal", "low", "medium", "high", "xhigh", "max" };

fn ladderRank(effort: types.ReasoningEffort) ?usize {
    for (effort_ladder, 0..) |name, rank| {
        if (std.mem.eql(u8, name, effort.label())) return rank;
    }
    return null;
}

pub fn effectiveEffortIn(listed: []const types.ReasoningEffort, wish: types.ReasoningEffort) types.ReasoningEffort {
    if (wish.isDefault() or listsEffort(listed, wish)) return wish;
    const wish_rank = ladderRank(wish) orelse return .auto;
    var below: ?types.ReasoningEffort = null;
    var below_rank: usize = 0;
    var lowest: ?types.ReasoningEffort = null;
    var lowest_rank: usize = 0;
    for (listed) |option| {
        const rank = ladderRank(option) orelse continue;
        if (rank <= wish_rank and (below == null or rank > below_rank)) {
            below = option;
            below_rank = rank;
        }
        if (lowest == null or rank < lowest_rank) {
            lowest = option;
            lowest_rank = rank;
        }
    }
    return below orelse lowest orelse .auto;
}

fn chosenEffortRejection(
    alloc: std.mem.Allocator,
    capabilities: Capabilities,
    effort: types.ReasoningEffort,
    model: []const u8,
) std.mem.Allocator.Error!?[]u8 {
    if (reasoningEffortSupported(capabilities, effort)) return null;
    if (capabilities.reasoning_efforts.len == 0) {
        return try alloc.dupe(u8, "Reasoning effort is unavailable for the active model");
    }
    var set: std.ArrayList(u8) = .empty;
    defer set.deinit(alloc);
    for (capabilities.reasoning_efforts.slice(), 0..) |option, index| {
        if (index > 0) try set.appendSlice(alloc, ", ");
        try set.appendSlice(alloc, option.label());
    }
    return try alloc.print(
        "Reasoning effort \"{s}\" is not available for model \"{f}\" (available: {s})",
        .{ effort.label(), text_utils.terminalSafe(model), set.items },
    );
}

pub const EffortVerdict = union(enum) {
    listed,
    catalog_unread,
    unlisted: []u8,

    pub fn deinit(self: EffortVerdict, alloc: std.mem.Allocator) void {
        switch (self) {
            .unlisted => |reason| alloc.free(reason),
            .listed, .catalog_unread => {},
        }
    }
};

pub const CatalogRead = struct {
    capabilities: Capabilities,
    catalog_read: bool,
};

pub fn effortVerdict(
    alloc: std.mem.Allocator,
    capabilities: Capabilities,
    catalog_read: bool,
    effort: types.ReasoningEffort,
    model: []const u8,
) std.mem.Allocator.Error!EffortVerdict {
    if (reasoningEffortSupported(capabilities, effort)) return .listed;
    if (!catalog_read) return .catalog_unread;
    return .{ .unlisted = (try chosenEffortRejection(alloc, capabilities, effort, model)).? };
}

pub fn unlistedEffortNotice(alloc: std.mem.Allocator, reason: []const u8, used: types.ReasoningEffort) std.mem.Allocator.Error![]u8 {
    if (used.isDefault()) return alloc.print("{s}. fx uses the model's default effort instead.", .{reason});
    return alloc.print("{s}. fx uses {s} instead.", .{ reason, used.displayLabel() });
}

pub fn effectiveEffort(capabilities: Capabilities, wish: types.ReasoningEffort) types.ReasoningEffort {
    return effectiveEffortIn(capabilities.reasoning_efforts.slice(), wish);
}

pub fn effectiveEffortLabel(capabilities: Capabilities, wish: *const types.ReasoningEffort) []const u8 {
    const runs_at = effectiveEffort(capabilities, wish.*);
    if (runs_at.isDefault()) return "";
    if (runs_at.eql(wish.*)) return wish.displayLabel();
    const rank = ladderRank(runs_at) orelse return "";
    return effort_ladder[rank];
}

pub fn reasoningEffortIndex(capabilities: Capabilities, effort: types.ReasoningEffort) usize {
    const runs_at = effectiveEffort(capabilities, effort);
    if (runs_at.isDefault()) return 0;
    for (capabilities.reasoning_efforts.slice(), 0..) |option, i| {
        if (option.eql(runs_at)) return i + 1;
    }
    return 0;
}

pub fn reasoningEffortAtIndex(capabilities: Capabilities, index: usize) types.ReasoningEffort {
    if (index == 0 or capabilities.reasoning_efforts.len == 0) return .auto;
    return capabilities.reasoning_efforts.values[(index - 1) % capabilities.reasoning_efforts.len];
}

pub fn reasoningEffortLabelAtIndex(capabilities: *const Capabilities, index: usize) []const u8 {
    if (index == 0 or capabilities.reasoning_efforts.len == 0) return "default";
    return capabilities.reasoning_efforts.values[(index - 1) % capabilities.reasoning_efforts.len].displayLabel();
}

pub fn reasoningEffortOptionCount(capabilities: Capabilities) usize {
    return if (capabilities.reasoning_efforts.len == 0) 0 else capabilities.reasoning_efforts.len + 1;
}

pub fn nextReasoningEffort(capabilities: Capabilities, current: types.ReasoningEffort) ?types.ReasoningEffort {
    const count = reasoningEffortOptionCount(capabilities);
    if (count == 0) return null;
    return reasoningEffortAtIndex(capabilities, (reasoningEffortIndex(capabilities, current) + 1) % count);
}

pub fn resolveProviderOptionsForCapabilities(
    capabilities: Capabilities,
    effort: types.ReasoningEffort,
    fast_mode: bool,
) ResolvedProviderOptions {
    var resolved: ResolvedProviderOptions = .{
        .parallel_tool_calls = capabilities.parallel_tool_calls,
    };
    const runs_at = effectiveEffort(capabilities, effort);
    if (!runs_at.isDefault()) resolved.reasoning = runs_at;
    resolved.fast = fast_mode and capabilities.supports_fast_mode;
    return resolved;
}

const default_update_effort = types.ReasoningEffort.literal("medium");

pub fn listsEffort(listed: []const types.ReasoningEffort, effort: types.ReasoningEffort) bool {
    for (listed) |option| {
        if (option.eql(effort)) return true;
    }
    return false;
}

pub fn sentEffortUpdates(options: ResolvedProviderOptions, messages: []const types.ChatMessage, labels: *std.Io.Writer) usize {
    const updates = options.effort_updates orelse return 0;
    var count: usize = 0;
    var listed_all = true;
    for (messages) |message| {
        const update = message.effort_update orelse continue;
        if (!updates.sends(update)) continue;
        if (listed_all) listed_all = writeEffortLabel(labels, if (count > 0) "," else "", update.label());
        count += 1;
    }
    return count;
}

const more_labels = ",…";

fn writeEffortLabel(labels: *std.Io.Writer, separator: []const u8, label: []const u8) bool {
    const fits = labels.unusedCapacityLen() >= separator.len + label.len + more_labels.len;
    const text = if (fits) label else "…";
    labels.print("{s}{s}", .{ separator, text }) catch {};
    return fits;
}

pub fn requestEffort(listed: []const types.ReasoningEffort, named: types.ReasoningEffort) types.ReasoningEffort {
    const runs_at = effectiveEffortIn(listed, named);
    if (!runs_at.isDefault()) return runs_at;
    return default_update_effort;
}

pub fn effortUpdate(listed: []const types.ReasoningEffort, runs_at: types.ReasoningEffort, asked: types.ReasoningEffort) ?types.ReasoningEffort {
    const sent = if (asked.isDefault()) default_update_effort else effectiveEffortIn(listed, asked);
    if (sent.isDefault() or sent.eql(runs_at) or !listsEffort(listed, sent)) return null;
    return sent;
}

pub fn withEffortUpdates(capabilities: Capabilities, options: ResolvedProviderOptions, anchor: types.ReasoningEffort) ResolvedProviderOptions {
    var anchored = options;
    anchored.reasoning = resolveProviderOptionsForCapabilities(capabilities, anchor, false).reasoning;
    anchored.effort_updates = .{ .listed = capabilities.reasoning_efforts };
    return anchored;
}

pub fn requestsFastMode(fast_mode: bool, ultrafast_mode: bool) bool {
    return fast_mode and !ultrafast_mode;
}

pub fn resolveUltrafastProviderOptions(
    capabilities: Capabilities,
    provider: model_provider.ProviderId,
    model: []const u8,
    effort: types.ReasoningEffort,
    fast_mode: bool,
    ultrafast_mode: bool,
) error{UltrafastUnavailable}!ResolvedProviderOptions {
    var options = resolveProviderOptionsForCapabilities(capabilities, effort, fast_mode);
    if (!ultrafast_mode) return options;
    if (!ultrafastSupported(capabilities, provider, model)) return error.UltrafastUnavailable;
    options.fast = false;
    options.ultrafast = true;
    return options;
}

fn ultrafastRoute(provider: model_provider.ProviderId, model: []const u8) bool {
    return provider == .gateway and std.mem.startsWith(u8, model, "openai/");
}

pub fn ultrafastSupported(capabilities: Capabilities, provider: model_provider.ProviderId, model: []const u8) bool {
    return ultrafastRoute(provider, model) and capabilities.supports_ultrafast_mode;
}

pub fn withUltrafastRule(capabilities: Capabilities, provider: model_provider.ProviderId, model: []const u8) Capabilities {
    var ruled = capabilities;
    ruled.supports_ultrafast_mode = ultrafastSupported(capabilities, provider, model);
    return ruled;
}

pub const UltrafastAvailability = enum { available, missing, loading, unconfirmed };

pub fn ultrafastAvailability(
    capabilities: Capabilities,
    provider: model_provider.ProviderId,
    model: []const u8,
) UltrafastAvailability {
    if (ultrafastSupported(capabilities, provider, model)) return .available;
    if (!ultrafastRoute(provider, model) or capabilities.catalog_listed) return .missing;
    return if (capabilities.catalog_loading) .loading else .unconfirmed;
}

pub const FastAvailability = enum { available, missing, loading, unconfirmed };

pub fn fastAvailability(capabilities: Capabilities, provider: model_provider.ProviderId) FastAvailability {
    if (capabilities.supports_fast_mode) return .available;
    if (!catalogDecidesFast(provider) or capabilities.catalog_listed) return .missing;
    return if (capabilities.catalog_loading) .loading else .unconfirmed;
}

fn catalogDecidesFast(provider: model_provider.ProviderId) bool {
    return provider == .gateway or provider == .codex or provider == .grok;
}
