const std = @import("std");
const experiments = @import("../config/experiments.zig");
const stream_provider = @import("../agent/stream_provider.zig");
const model_provider = @import("../config/model_provider.zig");
const model_capabilities = @import("../config/model_capabilities.zig");
const provider_catalog = @import("../auth/provider_catalog.zig");
const gateway_provider = @import("gateway_provider.zig");
const web_search_provider = @import("../tooling/web_search_provider.zig");
const auto_classifier = @import("../permissions/auto_classifier.zig");
const model_catalog = @import("model_catalog.zig");
const http_pool = @import("../shared/http_pool.zig");

const Allocator = std.mem.Allocator;

pub const Bundle = struct {
    pub const AuthStrategy = enum {
        vercel,
        chatgpt,
        grok,
    };
    pub const Capabilities = struct {
        gateway_prompt_caching: bool = false,
        fx_search: bool = false,
        vision_fallback: bool = false,
        vision_model: ?[]const u8 = null,
        sends_output_limit: bool = true,
        authoritative_model_catalog: bool = false,
    };

    capabilities: Capabilities = .{},
    presentation: ?*const provider_catalog.Entry = null,
    auth_strategy: ?AuthStrategy = null,
    title_model: ?[]const u8 = null,
    fallback_model_capabilities_fn: *const fn ([]const u8) model_capabilities.Capabilities = emptyModelCapabilities,
    agent_stream: ?stream_provider.Provider = null,
    cli_model_catalog: ?gateway_provider.CliModelCatalogProvider = null,
    model_catalog: ?model_catalog.Provider = null,
    permission_reviewer: ?auto_classifier.Provider = null,
    credits: ?gateway_provider.CreditsProvider = null,
    fx_search: ?web_search_provider.Provider = null,

    pub fn agent_stream_or_unavailable(self: Bundle) stream_provider.Provider {
        return self.agent_stream orelse stream_provider.unavailable_provider;
    }

    pub fn fallbackModelCapabilities(self: Bundle, model: []const u8) model_capabilities.Capabilities {
        return self.fallback_model_capabilities_fn(model);
    }
};

fn emptyModelCapabilities(_: []const u8) model_capabilities.Capabilities {
    return .{};
}

pub const Set = struct {
    gateway: Bundle,
    codex: Bundle,
    grok: Bundle,
    google: Bundle,
    definitions: []const @import("../config/configured_provider.zig").Definition = &.{},
    configured_fn: ?*const fn (?*anyopaque, *const @import("../config/configured_provider.zig").Definition) Bundle = null,
    configured_context: ?*anyopaque = null,

    pub fn select(self: Set, provider: model_provider.ProviderId) Bundle {
        return switch (provider) {
            .gateway => named(self.gateway, provider.label()),
            .codex => named(self.codex, provider.label()),
            .grok => named(self.grok, provider.label()),
            .google => named(if (experiments.on(.google)) self.google else .{}, provider.label()),
            .configured => blk: {
                const factory = self.configured_fn orelse break :blk .{};
                const registry = @import("../config/configured_provider.zig").Registry{ .definitions = self.definitions };
                const bound = provider.bind(registry) catch break :blk .{};
                const definition = registry.get(bound.label()).?;
                break :blk named(factory(self.configured_context, definition), definition.id);
            },
        };
    }

    pub fn useGatewayHttpPool(self: *Set, pool: *http_pool.HttpPool) void {
        if (self.gateway.agent_stream) |*stream| stream.context = pool;
    }
};

fn named(bundle: Bundle, trace_name: []const u8) Bundle {
    var out = bundle;
    if (out.agent_stream) |*stream| stream.trace_name = trace_name;
    return out;
}

pub fn gateway_only(gateway: Bundle) Set {
    return .{
        .gateway = gateway,
        .codex = .{},
        .grok = .{},
        .google = .{},
    };
}
