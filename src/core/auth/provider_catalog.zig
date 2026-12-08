const std = @import("std");
const experiments = @import("../config/experiments.zig");
const model_provider = @import("../config/model_provider.zig");
const types = @import("../shared/types.zig");

pub const Entry = struct {
    id: model_provider.ProviderId,
    slug: []const u8,
    aliases: []const []const u8 = &.{},
    name: []const u8,
    route_name: []const u8,
    description: []const u8,
    subscription: bool,
    login_source: types.CredentialSource,
};

pub const entries = [_]Entry{
    .{
        .id = .gateway,
        .slug = "vercel",
        .aliases = &.{ "gateway", "ai-gateway" },
        .name = "Vercel AI Gateway",
        .route_name = "Vercel AI Gateway",
        .description = "Vercel account or AI Gateway billing",
        .subscription = false,
        .login_source = .fx_login,
    },
    .{
        .id = .google,
        .slug = "google",
        .name = "Google",
        .route_name = "Google",
        .description = "Google AI Ultra plan or Gemini API key",
        .subscription = false,
        .login_source = .gemini_api_key,
    },
    .{
        .id = .codex,
        .slug = "codex",
        .name = "Codex",
        .route_name = "Codex subscription",
        .description = "ChatGPT Plus, Pro, Business, Enterprise, or Edu subscription",
        .subscription = true,
        .login_source = .chatgpt_subscription,
    },
    .{
        .id = .grok,
        .slug = "grok",
        .name = "Grok",
        .route_name = "Grok subscription",
        .description = "SuperGrok or X Premium subscription",
        .subscription = true,
        .login_source = .grok_subscription,
    },
};

pub const slug_choices: []const u8 = blk: {
    var text: []const u8 = "";
    for (entries, 0..) |entry, index| text = text ++ (if (index == 0) "" else "|") ++ entry.slug;
    break :blk text;
};

pub const provider_names: [entries.len][]const u8 = blk: {
    var names: [entries.len][]const u8 = undefined;
    for (&names, entries) |*name, entry| name.* = entry.id.label();
    break :blk names;
};

pub const provider_name_list: []const u8 = blk: {
    var text: []const u8 = "";
    for (provider_names, 0..) |name, index| text = text ++ (if (index == 0) "" else ", ") ++ name;
    break :blk text;
};

pub fn parse(value: []const u8) ?model_provider.ProviderId {
    for (&entries) |*entry| {
        if (entry.id == .google and !experiments.on(.google)) continue;
        if (std.ascii.eqlIgnoreCase(value, entry.slug)) return entry.id;
        for (entry.aliases) |alias| if (std.ascii.eqlIgnoreCase(value, alias)) return entry.id;
    }
    return null;
}

const configured_entry = Entry{
    .id = model_provider.parse("configured").?,
    .slug = "configured",
    .name = "Configured provider",
    .route_name = "Configured provider",
    .description = "Endpoint and authentication from profile settings",
    .subscription = false,
    .login_source = .configured,
};

pub fn find(id: model_provider.ProviderId) *const Entry {
    if (id == .configured) return &configured_entry;
    for (&entries) |*entry| if (entry.id.eql(id)) return entry;
    unreachable;
}

pub fn label(id: model_provider.ProviderId) []const u8 {
    return find(id).route_name;
}
