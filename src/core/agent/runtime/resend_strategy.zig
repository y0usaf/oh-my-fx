pub const Delivery = enum {
    definitely_unsent,
    possibly_sent,
};

pub const ToolEvidence = enum {
    none,
    proven_unexecuted,
    confirmed,
    repeatable,
    uncertain,
};

pub const Strategy = enum {
    retry_request,
    regenerate_tool,
    continue_after_confirmed_tool,
    repeat_read_only_tool,
    reconcile_tool,
};

pub fn select(delivery: Delivery, tool: ToolEvidence) Strategy {
    if (delivery == .definitely_unsent) return .retry_request;
    return switch (tool) {
        .proven_unexecuted => .regenerate_tool,
        .confirmed => .continue_after_confirmed_tool,
        .repeatable => .repeat_read_only_tool,
        .uncertain => .reconcile_tool,
        .none => .retry_request,
    };
}

pub const regenerate_tool_prompt =
    "The previous response ended during an incomplete tool call. fx did not execute that call. Recreate it only if it is still needed.";
pub const continue_after_confirmed_tool_prompt =
    "Continue from the confirmed tool result above without repeating the tool.";
pub const repeat_read_only_tool_prompt =
    "The previous response ended while a search was running at the provider, and fx did not run any other call from it. Use a search result shown above, or search again if you still need one.";
pub const reconcile_tool_prompt =
    "Reconcile the available tool evidence above before continuing. Do not repeat the tool unless the evidence proves it is safe.";

pub fn prompt(strategy: Strategy) ?[]const u8 {
    return switch (strategy) {
        .retry_request => null,
        .regenerate_tool => regenerate_tool_prompt,
        .continue_after_confirmed_tool => continue_after_confirmed_tool_prompt,
        .repeat_read_only_tool => repeat_read_only_tool_prompt,
        .reconcile_tool => reconcile_tool_prompt,
    };
}
