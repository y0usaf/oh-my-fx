const std = @import("std");
const toolbox = @import("../../tooling/toolbox.zig");
const skill_invocation = @import("../../skills/skill_invocation.zig");
const types = @import("../../shared/types.zig");
const tool_result_limits = @import("../../tooling/tool_result_limits.zig");
const session_child_store = @import("../../session/session_child_store.zig");
const command_replay_store = @import("../../session/command_replay_store.zig");
const context_limits = @import("../../config/context_limits.zig");
const model_capabilities = @import("../../config/model_capabilities.zig");
const compactor = @import("../../compactor/compactor.zig");
const workspace_access = @import("../../workspace/workspace_access.zig");
const provider_set = @import("../../gateway/provider_set.zig");
const model_tool_schema = @import("../../tooling/model_tool_schema.zig");
const stream_provider = @import("../stream_provider.zig");

const ReasoningEffort = types.ReasoningEffort;

pub const TurnOrigin = enum { root, subagent };

pub const Config = struct {
    pub const default_step_limit_notice = "Agent step limit reached; continue with a follow-up prompt if needed.";

    system_prompt: []const u8,
    model_prompt_overlay: ?[]const u8 = null,
    host_instructions: []const u8 = "",
    skill_catalog: skill_invocation.Catalog = .{ .skills = &.{} },
    toolbox_mcp_servers: []const []const u8 = &.{},
    toolbox_behind: []const []const u8 = &toolbox.default_behind,
    skill_bindings: []const skill_invocation.ExplicitBinding = &.{},
    gateway_retry_count: usize,
    gateway_chat_url: []const u8,
    advertised_tool_names: []const []const u8 = &.{},
    advertised_functions: []const model_tool_schema.FunctionSchema = &.{},
    initial_dynamic_tools: []const stream_provider.DynamicFunctionTool = &.{},
    provider_capabilities: provider_set.Bundle.Capabilities = .{
        .gateway_prompt_caching = true,
        .fx_search = true,
        .vision_fallback = true,
    },
    custom_tool_guidance: []const u8 = "",
    agent_step_limit: usize,
    max_tool_result_bytes: usize = tool_result_limits.default_max_tool_result_bytes,
    auto_compact_percent: u8 = compactor.default_percent,
    step_limit_notice: []const u8 = default_step_limit_notice,
    cancel_flag: *std.atomic.Value(bool),
    recovery_continue_flag: ?*std.atomic.Value(bool) = null,
    recovery_retry_budget_ms: ?u64 = null,
    recovery_retry_budget_exhausted: ?*bool = null,
    recovery_sign_in_closed_flag: ?*std.atomic.Value(bool) = null,
    yield_flag: ?*const std.atomic.Value(bool) = null,
    review_enabled: bool = false,
    fast_mode: bool = false,
    ultrafast_mode: bool = false,
    effort: ReasoningEffort = .auto,
    effort_if_unlisted: ?ReasoningEffort = null,
    provider_order: []const []const u8 = &.{},
    provider_strict: bool = false,
    first_call_tool_choice: types.ToolChoice = .auto,
    workspace_root: []const u8 = "",
    access_scope: ?workspace_access.AccessScope = null,
    origin: TurnOrigin = .root,
    root_user_intent_context: []const u8 = "",
    root_user_messages: []const []const u8 = &.{},
    root_user_evidence_complete: bool = false,
    enforce_response_language: bool = true,
    tool_result_dir: ?[]const u8 = null,
    session_child_capability: ?*session_child_store.SessionChildCapability = null,
    ephemeral_command_replay: ?*command_replay_store.EphemeralStore = null,
    subagent_id: u64 = 0,
    context_limits: context_limits.Values = .{},

    pub fn requestProviderOptions(self: *const Config, resolved: model_capabilities.ResolvedProviderOptions) model_capabilities.ResolvedProviderOptions {
        var options = resolved;
        options.prompt_caching = self.provider_capabilities.gateway_prompt_caching;
        const routing: model_capabilities.GatewayRouting = .{ .order = self.provider_order, .strict = self.provider_strict };
        return routing.apply(options, .agent);
    }
};

test "a request's provider options keep what its model takes and add the provider's caching and the turn's routing" {
    var cancel = std.atomic.Value(bool).init(false);
    const order = [_][]const u8{ "azure", "anthropic" };
    const config: Config = .{
        .system_prompt = "",
        .gateway_retry_count = 0,
        .gateway_chat_url = "",
        .agent_step_limit = 1,
        .cancel_flag = &cancel,
        .provider_capabilities = .{ .gateway_prompt_caching = false },
        .provider_order = &order,
        .provider_strict = true,
    };
    const options = config.requestProviderOptions(.{ .fast = true, .parallel_tool_calls = false, .prompt_caching = true });
    try std.testing.expect(options.fast);
    try std.testing.expectEqual(@as(?bool, false), options.parallel_tool_calls);
    try std.testing.expect(!options.prompt_caching);
    try std.testing.expectEqualDeep(@as([]const []const u8, &order), options.provider_order);
    try std.testing.expect(options.provider_strict);
}
