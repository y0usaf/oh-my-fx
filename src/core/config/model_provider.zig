const std = @import("std");
const types = @import("../shared/types.zig");
const experiments = @import("experiments.zig");

const configured_provider = @import("configured_provider.zig");

pub const ProviderId = union(enum) {
    gateway,
    codex,
    grok,
    google,
    configured: struct {
        bytes: [configured_provider.max_id_bytes]u8 = @splat(0),
        len: u8,
        binding: ?[32]u8 = null,
    },

    pub fn label(self: *const ProviderId) []const u8 {
        return switch (self.*) {
            .gateway => "gateway",
            .codex => "codex",
            .grok => "grok",
            .google => "google",
            .configured => |*value| value.bytes[0..value.len],
        };
    }

    pub fn jsonParse(alloc: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !ProviderId {
        const value = try std.json.innerParse(std.json.Value, alloc, source, options);
        return parse_saved(value) catch return error.UnexpectedToken;
    }

    pub fn jsonParseFromValue(_: std.mem.Allocator, value: std.json.Value, _: std.json.ParseOptions) !ProviderId {
        return parse_saved(value) catch return error.UnexpectedToken;
    }

    pub fn jsonStringify(self: ProviderId, writer: anytype) !void {
        if (self == .configured) {
            const binding = self.configured.binding orelse return error.WriteFailed;
            const encoded = std.fmt.bytesToHex(binding, .lower);
            try writer.write(.{ .name = self.label(), .binding = encoded[0..] });
        } else try writer.write(self.label());
    }

    pub fn eql(self: ProviderId, other: ProviderId) bool {
        if (std.meta.activeTag(self) != std.meta.activeTag(other)) return false;
        if (self != .configured) return true;
        return std.mem.eql(
            u8,
            self.configured.bytes[0..self.configured.len],
            other.configured.bytes[0..other.configured.len],
        );
    }

    pub fn bind(self: ProviderId, registry: configured_provider.Registry) error{ UnknownConfiguredProvider, ConfiguredProviderChanged, ConfiguredProviderRemoved }!ProviderId {
        if (self != .configured) return self;
        const definition = registry.get(self.label()) orelse
            return if (self.configured.binding != null) error.ConfiguredProviderRemoved else error.UnknownConfiguredProvider;
        const binding = definition.binding_identity();
        if (self.configured.binding) |expected| {
            if (!std.mem.eql(u8, &binding, &expected)) return error.ConfiguredProviderChanged;
        }
        var bound = self;
        bound.configured.binding = binding;
        return bound;
    }

    pub fn same_authority(self: ProviderId, other: ProviderId) bool {
        if (!self.eql(other)) return false;
        if (self != .configured) return true;
        const first = self.configured.binding orelse return false;
        const second = other.configured.binding orelse return false;
        return std.mem.eql(u8, &first, &second);
    }
};

pub const NameKey = struct {
    bytes: [configured_provider.max_id_bytes]u8 = @splat(0),
    len: u8 = 0,

    pub fn fromProvider(provider: ProviderId) NameKey {
        var key: NameKey = .{};
        const name = provider.label();
        key.len = @intCast(name.len);
        @memcpy(key.bytes[0..name.len], name);
        return key;
    }

    pub fn label(self: *const NameKey) []const u8 {
        return self.bytes[0..self.len];
    }

    pub fn eqlName(self: *const NameKey, name: []const u8) bool {
        return self.len == name.len and std.mem.eql(u8, self.bytes[0..self.len], name);
    }

    pub fn eqlProvider(self: *const NameKey, provider: ProviderId) bool {
        return self.eqlName(provider.label());
    }
};

pub const ProviderSelection = struct {
    provider: ProviderId,
    model: []const u8,
};

fn configured_with_name(value: []const u8) ProviderId {
    var result: ProviderId = .{ .configured = .{ .len = @intCast(value.len) } };
    @memcpy(result.configured.bytes[0..value.len], value);
    return result;
}

pub fn parse(value: []const u8) ?ProviderId {
    if (std.ascii.eqlIgnoreCase(value, "gateway")) return .gateway;
    if (std.ascii.eqlIgnoreCase(value, "codex")) return .codex;
    if (std.ascii.eqlIgnoreCase(value, "grok")) return .grok;
    if (std.ascii.eqlIgnoreCase(value, "google") and experiments.on(.google)) return .google;
    configured_provider.validate_id(value) catch return null;
    return configured_with_name(value);
}

pub fn parse_saved(value: std.json.Value) error{InvalidProviderBinding}!ProviderId {
    if (value == .string) {
        if (std.ascii.eqlIgnoreCase(value.string, "google")) return .google;
        const provider = parse(value.string) orelse return error.InvalidProviderBinding;
        if (provider == .configured) return error.InvalidProviderBinding;
        return provider;
    }
    if (value != .object or value.object.count() != 2) return error.InvalidProviderBinding;
    const name = value.object.get("name") orelse return error.InvalidProviderBinding;
    const encoded = value.object.get("binding") orelse return error.InvalidProviderBinding;
    if (name != .string or encoded != .string or encoded.string.len != 64) return error.InvalidProviderBinding;
    var provider = if (configured_provider.is_late_reserved_id(name.string)) blk: {
        configured_provider.validate_id(name.string) catch return error.InvalidProviderBinding;
        break :blk configured_with_name(name.string);
    } else blk: {
        const parsed = parse(name.string) orelse return error.InvalidProviderBinding;
        if (parsed != .configured) return error.InvalidProviderBinding;
        break :blk parsed;
    };
    var binding: [32]u8 = undefined;
    _ = std.fmt.hexToBytes(&binding, encoded.string) catch return error.InvalidProviderBinding;
    provider.configured.binding = binding;
    return provider;
}

pub fn authorizesCredential(provider: ProviderId, source: ?types.CredentialSource) bool {
    const selected = source orelse return false;
    if (selected == .host_managed) return true;
    return switch (provider) {
        .gateway => selected != .chatgpt_subscription and selected != .grok_subscription and selected != .gemini_api_key and selected != .google_subscription and selected != .configured,
        .configured => selected == .configured,
        .codex => selected == .chatgpt_subscription,
        .grok => selected == .grok_subscription,
        .google => selected == .gemini_api_key or selected == .google_subscription,
    };
}
