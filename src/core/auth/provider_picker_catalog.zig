const std = @import("std");
const experiments = @import("../config/experiments.zig");
const configured_provider = @import("../config/configured_provider.zig");
const host_target = @import("../hosts/target.zig");
const model_provider = @import("../config/model_provider.zig");
const provider_catalog = @import("provider_catalog.zig");
const types = @import("../shared/types.zig");

pub const Method = enum {
    oauth,
    plan,
    api_key,
};

pub const max_provider_options = provider_catalog.entries.len + configured_provider.max_providers;
const max_method_options = 2;
pub const max_team_options = 200;
pub const max_column_options = @max(max_team_options, @max(max_provider_options, max_method_options));

pub const key_field_prefix = "\u{2503} ";
pub const key_field_placeholder = "Paste or type a key";
const key_field_bullet = "\u{2022}";
pub const max_key_mask_glyphs: usize = 32;
pub const max_key_field_bytes =
    key_field_prefix.len + @max(key_field_placeholder.len, max_key_mask_glyphs * key_field_bullet.len);

pub fn writeKeyField(out: *[max_key_field_bytes]u8, mask_count: usize) []const u8 {
    @memcpy(out[0..key_field_prefix.len], key_field_prefix);
    var end = key_field_prefix.len;
    if (mask_count == 0) {
        @memcpy(out[end..][0..key_field_placeholder.len], key_field_placeholder);
        return out[0 .. end + key_field_placeholder.len];
    }
    for (0..@min(mask_count, max_key_mask_glyphs)) |_| {
        @memcpy(out[end..][0..key_field_bullet.len], key_field_bullet);
        end += key_field_bullet.len;
    }
    return out[0..end];
}

pub const KeySource = enum {
    env,
    saved,
    new,
};

pub fn keySourceSlug(source: KeySource) []const u8 {
    return switch (source) {
        .env => "env",
        .saved => "saved",
        .new => "new",
    };
}

pub fn keySourceAnnotation(source: KeySource, current: bool) []const u8 {
    return switch (source) {
        .env => if (current) "AI_GATEWAY_API_KEY · current" else "AI_GATEWAY_API_KEY",
        .saved => if (current) "saved by fx · current" else "saved by fx",
        .new => "paste a key",
    };
}

pub fn parseKeySource(value: []const u8) ?KeySource {
    inline for (@typeInfo(KeySource).@"enum".field_names) |field_name| {
        const source = @field(KeySource, field_name);
        if (std.ascii.eqlIgnoreCase(value, keySourceSlug(source))) return source;
    }
    return null;
}

pub fn keySourceCredential(source: KeySource) ?types.CredentialSource {
    return switch (source) {
        .env => .ai_gateway_api_key,
        .saved => .stored_key,
        .new => null,
    };
}

pub fn methodSlug(method: Method) []const u8 {
    return switch (method) {
        .oauth => "oauth",
        .plan => "plan",
        .api_key => "api-key",
    };
}

pub fn parseMethod(value: []const u8) ?Method {
    if (std.ascii.eqlIgnoreCase(value, methodSlug(.oauth))) return .oauth;
    if (std.ascii.eqlIgnoreCase(value, methodSlug(.plan))) return .plan;
    if (std.ascii.eqlIgnoreCase(value, methodSlug(.api_key))) return .api_key;
    return null;
}

fn providerVisible(id: model_provider.ProviderId) bool {
    if (comptime host_target.is_wasm) return id != .grok and id != .google;
    return true;
}

pub const visible_providers: []const model_provider.ProviderId = blk: {
    var ids: []const model_provider.ProviderId = &.{};
    for (provider_catalog.entries) |entry| {
        if (providerVisible(entry.id)) ids = ids ++ [_]model_provider.ProviderId{entry.id};
    }
    break :blk ids;
};

pub const visible_providers_without_google: []const model_provider.ProviderId = blk: {
    var ids: []const model_provider.ProviderId = &.{};
    for (visible_providers) |id| {
        if (id != .google) ids = ids ++ [_]model_provider.ProviderId{id};
    }
    break :blk ids;
};

pub fn offeredProviders() []const model_provider.ProviderId {
    return if (experiments.on(.google)) visible_providers else visible_providers_without_google;
}

pub fn providerOptions(out: *[max_provider_options][]const u8) usize {
    const offered = offeredProviders();
    for (offered, 0..) |id, index| out[index] = provider_catalog.find(id).slug;
    return offered.len;
}

pub fn providerMethods(id: model_provider.ProviderId) []const Method {
    return switch (id) {
        .gateway => &.{ .oauth, .api_key },
        .google => &.{ .plan, .api_key },
        .codex, .grok, .configured => &.{},
    };
}

pub fn methodMatchesSource(method: Method, source: types.CredentialSource) bool {
    return switch (method) {
        .oauth => source == .fx_login or source == .vercel_oidc_token,
        .plan => source == .google_subscription,
        .api_key => source == .ai_gateway_api_key or source == .stored_key or source == .gemini_api_key,
    };
}
