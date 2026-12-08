const std = @import("std");
const model_capabilities = @import("../core/config/model_capabilities.zig");
const ascii_case = @import("../core/shared/ascii_case.zig");

pub fn capabilitiesForModel(model: []const u8) model_capabilities.Capabilities {
    var capabilities = model_capabilities.capabilitiesForModel(model);
    if (std.mem.startsWith(u8, model, "xai/")) {
        capabilities.parallel_tool_calls = true;
    }
    capabilities.context_window = contextWindowSize(model);
    return capabilities;
}

pub fn cacheMarkers(model: []const u8) model_capabilities.CacheMarkers {
    if (std.mem.startsWith(u8, model, "anthropic/")) return .anthropic;
    if (takesPromptCacheOptions(model)) return .openai;
    if (takesBedrockCachePoints(model)) return .bedrock;
    return .none;
}

fn takesBedrockCachePoints(model: []const u8) bool {
    for ([_][]const u8{ "amazon/nova-micro", "amazon/nova-lite", "amazon/nova-pro", "amazon/nova-2-lite" }) |candidate| {
        if (std.mem.eql(u8, model, candidate)) return true;
    }
    return false;
}

pub fn singleSystemMessage(model: []const u8) bool {
    return std.mem.startsWith(u8, model, "alibaba/");
}

pub const ProviderCompaction = model_capabilities.ProviderCompaction;

pub fn providerCompaction(model: []const u8) ?ProviderCompaction {
    if (claudeVersion(model)) |version| {
        if (version.atLeast(first_claude_compaction)) return .anthropic;
    }
    if (gptVersion(model)) |version| {
        if (version.atLeast(first_gpt_compaction)) return .openai;
    }
    return null;
}

pub fn bindsReasoningAnyForm(model: []const u8) bool {
    const bare = withoutVendor(model);
    if (std.mem.startsWith(u8, bare, "claude-")) {
        const version = claudeVersionAnyForm(bare["claude-".len..]) orelse return false;
        return version.atLeast(first_claude_compaction);
    }
    if (std.mem.startsWith(u8, bare, "gpt-")) {
        const version = leadingVersion(bare["gpt-".len..]) orelse return false;
        return version.atLeast(first_gpt_compaction);
    }
    return false;
}

pub fn fromOpenAIOrAnthropic(model: []const u8) bool {
    for (openai_anthropic_vendors) |vendor| {
        if (std.ascii.startsWithIgnoreCase(model, vendor)) return true;
    }
    const last_slash = std.mem.findScalarLast(u8, model, '/');
    const name = if (last_slash) |slash| model[slash + 1 ..] else model;
    if (ascii_case.containsIgnoreCase(name, bedrock_anthropic_vendor)) return true;
    for (openai_anthropic_families) |family| {
        if (std.ascii.startsWithIgnoreCase(name, family)) return true;
    }
    return isOpenAIReasoningSeries(name);
}

const openai_anthropic_vendors = [_][]const u8{ "anthropic/", "openai/" };
const bedrock_anthropic_vendor = "anthropic.";
const openai_anthropic_families = [_][]const u8{ "claude", "gpt-", "chatgpt-", "codex-" };

fn isOpenAIReasoningSeries(name: []const u8) bool {
    return name.len >= 2 and std.ascii.toLower(name[0]) == 'o' and std.ascii.isDigit(name[1]);
}

fn withoutVendor(model: []const u8) []const u8 {
    for ([_][2][]const u8{ .{ "anthropic/", "claude-" }, .{ "openai/", "gpt-" } }) |vendor| {
        const prefix = vendor[0];
        const family = vendor[1];
        if (std.mem.startsWith(u8, model, prefix) and std.mem.startsWith(u8, model[prefix.len..], family)) return model[prefix.len..];
    }
    return model;
}

const max_minor_digits = 2;

fn claudeVersionAnyForm(rest: []const u8) ?ModelVersion {
    var parts = std.mem.splitScalar(u8, rest, '-');
    while (parts.next()) |part| {
        if (part.len == 0 or !std.ascii.isDigit(part[0])) continue;
        if (leadingDigits(part) < part.len) return leadingVersion(part);
        const major = std.fmt.parseUnsigned(u32, part, 10) catch return null;
        const next = parts.peek() orelse return .{ .major = major, .minor = 0 };
        const minor_end = leadingDigits(next);
        if (minor_end == 0 or minor_end > max_minor_digits) return .{ .major = major, .minor = 0 };
        const minor = std.fmt.parseUnsigned(u32, next[0..minor_end], 10) catch return null;
        return .{ .major = major, .minor = minor };
    }
    return null;
}

fn leadingDigits(text: []const u8) usize {
    var end: usize = 0;
    while (end < text.len and std.ascii.isDigit(text[end])) end += 1;
    return end;
}

const first_claude_compaction: ModelVersion = .{ .major = 4, .minor = 6 };
const first_gpt_compaction: ModelVersion = .{ .major = 6, .minor = 0 };

pub fn effortUpdates(model: []const u8) bool {
    const version = gptVersion(model) orelse return false;
    return version.atLeast(first_gpt_effort_updates);
}

const first_gpt_effort_updates: ModelVersion = .{ .major = 6, .minor = 0 };

const ModelVersion = struct {
    major: u32,
    minor: u32,

    fn atLeast(self: ModelVersion, first: ModelVersion) bool {
        return self.major > first.major or (self.major == first.major and self.minor >= first.minor);
    }
};

fn claudeVersion(model: []const u8) ?ModelVersion {
    const prefix = "anthropic/claude-";
    if (!std.mem.startsWith(u8, model, prefix)) return null;
    const rest = model[prefix.len..];
    const dash = std.mem.findScalar(u8, rest, '-') orelse return null;
    return leadingVersion(rest[dash + 1 ..]);
}

fn gptVersion(model: []const u8) ?ModelVersion {
    const prefix = "openai/gpt-";
    if (!std.mem.startsWith(u8, model, prefix)) return null;
    return leadingVersion(model[prefix.len..]);
}

fn leadingVersion(rest: []const u8) ?ModelVersion {
    var end: usize = 0;
    while (end < rest.len and std.ascii.isDigit(rest[end])) end += 1;
    const major = std.fmt.parseUnsigned(u32, rest[0..end], 10) catch return null;
    if (end >= rest.len or rest[end] != '.') return .{ .major = major, .minor = 0 };
    var minor_end = end + 1;
    while (minor_end < rest.len and std.ascii.isDigit(rest[minor_end])) minor_end += 1;
    const minor = std.fmt.parseUnsigned(u32, rest[end + 1 .. minor_end], 10) catch return null;
    return .{ .major = major, .minor = minor };
}

pub fn takesPromptCacheOptions(model: []const u8) bool {
    const prefix = "openai/gpt-";
    if (!std.mem.startsWith(u8, model, prefix)) return false;
    const version = model[prefix.len..];
    var end: usize = 0;
    while (end < version.len and std.ascii.isDigit(version[end])) end += 1;
    const major = std.fmt.parseUnsigned(u32, version[0..end], 10) catch return false;
    if (major != 5) return major > 5;
    if (end >= version.len or version[end] != '.') return false;
    var minor_end = end + 1;
    while (minor_end < version.len and std.ascii.isDigit(version[minor_end])) minor_end += 1;
    const minor = std.fmt.parseUnsigned(u32, version[end + 1 .. minor_end], 10) catch return false;
    return minor >= 6;
}

pub fn contextWindowSize(model: []const u8) ?u32 {
    if (std.mem.startsWith(u8, model, "anthropic/")) {
        const million_context_models = [_][]const u8{
            "anthropic/claude-fable-5",
            "anthropic/claude-opus-4.6",
            "anthropic/claude-opus-4-6",
            "anthropic/claude-opus-4.7",
            "anthropic/claude-opus-4-7",
            "anthropic/claude-opus-4.8",
            "anthropic/claude-opus-4-8",
            "anthropic/claude-sonnet-5",
            "anthropic/claude-sonnet-4.6",
            "anthropic/claude-sonnet-4-6",
        };
        for (million_context_models) |candidate| {
            if (std.mem.eql(u8, model, candidate)) return 1_000_000;
        }
        return 200_000;
    }
    if (std.mem.startsWith(u8, model, "openai/")) {
        if (ascii_case.hasMajorVersionAtLeast(model, "gpt-", 5)) return 256_000;
        if (ascii_case.hasWordIgnoreCase(model, "o3") or
            ascii_case.hasWordIgnoreCase(model, "o4") or
            ascii_case.hasWordIgnoreCase(model, "o1")) return 200_000;
        return 128_000;
    }
    if (std.mem.startsWith(u8, model, "xai/")) return 131_072;
    if (std.mem.startsWith(u8, model, "google/")) return 1_000_000;
    return null;
}
