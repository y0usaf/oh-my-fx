const types = @import("../shared/types.zig");
const model_capabilities = @import("../config/model_capabilities.zig");

pub const Refusal = enum {
    provider_mismatch,
    model_not_in_catalog,
    effort_unsupported,
    fast_unsupported,
};

pub const Facts = struct {
    same_provider: bool,
    model_in_catalog: bool,
    effort: types.ReasoningEffort,
    fast_mode: bool,
};

pub fn check(facts: Facts, capabilities: model_capabilities.Capabilities) ?Refusal {
    if (!facts.same_provider) return .provider_mismatch;
    if (!facts.model_in_catalog) return .model_not_in_catalog;
    if (!model_capabilities.reasoningEffortSupported(capabilities, facts.effort)) return .effort_unsupported;
    if (facts.fast_mode and !capabilities.supports_fast_mode) return .fast_unsupported;
    return null;
}
