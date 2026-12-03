const network_metrics = @import("network_metrics.zig");
const tool_call_metrics = @import("tool_call_metrics.zig");
const subagent_turn_metrics = @import("subagent_turn_metrics.zig");
const render_metrics = @import("render_metrics.zig");
const auto_review_metrics = @import("auto_review_metrics.zig");
const compactor = @import("../compactor/compactor.zig");
const model_catalog_metrics = @import("model_catalog_metrics.zig");
const output_limit_metrics = @import("output_limit_metrics.zig");
const sign_in_trace = @import("../auth/sign_in_trace.zig");
const io_mod = @import("../shared/io.zig");
const os_errors = @import("../shared/os_errors.zig");

pub const NetworkCall = network_metrics.NetworkCall;
pub const NetworkCallKind = network_metrics.NetworkCallKind;
pub const NetworkLifetimeStats = network_metrics.LifetimeStats;
pub const NetworkTurnRollup = network_metrics.TurnRollup;
pub const network_turn_rollup_capacity = network_metrics.turn_rollup_capacity;
pub const ToolCallMetric = tool_call_metrics.ToolCallMetric;
pub const ToolCallRecord = tool_call_metrics.ToolCallRecord;
pub const ToolCallOutcome = tool_call_metrics.ToolCallOutcome;
pub const ToolCallLifetimeStats = tool_call_metrics.LifetimeStats;
pub const network_ring_capacity = network_metrics.ring_capacity;
pub const tool_call_ring_capacity = tool_call_metrics.ring_capacity;
pub const FailedToolCall = tool_call_metrics.FailedToolCall;
pub const KeptText = tool_call_metrics.KeptText;
pub const failed_tool_call_capacity = tool_call_metrics.failure_ring_capacity;
pub const RenderEvent = render_metrics.Event;
pub const render_ring_capacity = render_metrics.ring_capacity;
pub const SubagentTurn = subagent_turn_metrics.Turn;
pub const SubagentTurnStart = subagent_turn_metrics.Start;
pub const subagent_turn_capacity = subagent_turn_metrics.ring_capacity;
pub const CompactionEvent = compactor.TraceEvent;
pub const compaction_ring_capacity = compactor.trace_ring_capacity;
pub const ModelCatalogEvent = model_catalog_metrics.Event;
pub const SignInEvent = sign_in_trace.Event;
pub const sign_in_ring_capacity = sign_in_trace.ring_capacity;
pub const failed_sign_in_event_capacity = sign_in_trace.failure_ring_capacity;
pub const model_catalog_ring_capacity = model_catalog_metrics.ring_capacity;
pub const AutoReview = auto_review_metrics.Review;
pub const AutoReviewRecord = auto_review_metrics.Record;
pub const AutoReviewCounts = auto_review_metrics.Counts;
pub const AutoReviewOutcome = auto_review_metrics.Outcome;
pub const AutoReviewRisk = auto_review_metrics.Risk;
pub const AutoReviewOrigin = auto_review_metrics.Origin;
pub const AutoReviewAttempt = auto_review_metrics.Attempt;
pub const AutoReviewAttemptResult = auto_review_metrics.AttemptResult;
pub const auto_review_recent_capacity = auto_review_metrics.recent_capacity;
pub const auto_review_held_capacity = auto_review_metrics.held_capacity;
pub const OutputLimitStop = output_limit_metrics.Stop;
pub const OutputLimitRecord = output_limit_metrics.Record;
pub const OutputLimitAction = output_limit_metrics.Action;
pub const output_limit_stop_capacity = output_limit_metrics.ring_capacity;

pub fn recordOutputLimitStop(stop: OutputLimitRecord) void {
    output_limit_metrics.record(stop);
}

pub fn snapshotOutputLimitStops(out: []OutputLimitStop) usize {
    return output_limit_metrics.snapshot(out);
}

pub fn snapshotCompactionEvents(out: []CompactionEvent) usize {
    return compactor.snapshotTrace(out);
}

pub const failed_compaction_event_capacity = compactor.trace_failure_capacity;

pub fn snapshotFailedCompactionEvents(out: []CompactionEvent) usize {
    return compactor.snapshotTraceFailures(out);
}

pub fn compactionFailureCount() u64 {
    return compactor.traceFailureCount();
}

pub fn recordRenderEvent(kind: render_metrics.Kind, comptime fmt: []const u8, args: anytype) void {
    render_metrics.record(kind, fmt, args);
}

pub fn snapshotRenderEvents(out: []RenderEvent) usize {
    return render_metrics.snapshot(out);
}

pub fn recordNetworkCall(call: NetworkCall) void {
    network_metrics.record(call);
}

pub fn snapshotNetworkCalls(out: []NetworkCall) usize {
    return network_metrics.snapshot(out);
}

pub const failed_network_call_capacity = network_metrics.failure_ring_capacity;

pub fn snapshotFailedNetworkCalls(out: []NetworkCall) usize {
    return network_metrics.snapshotFailures(out);
}

pub fn networkLifetimeStats() NetworkLifetimeStats {
    return network_metrics.lifetimeStats();
}

pub const OsError = os_errors.Note;
pub const os_error_capacity = os_errors.capacity;
pub const os_errors_kept = os_errors.supported;

pub fn snapshotOsErrors(out: []OsError) usize {
    return os_errors.snapshot(io_mod.getIo(), out);
}

pub fn osErrorCount() u64 {
    return os_errors.count(io_mod.getIo());
}

pub fn snapshotNetworkTurnRollups(out: []NetworkTurnRollup) usize {
    return network_metrics.snapshotTurnRollups(out);
}

pub fn recordAutoReview(review: AutoReviewRecord) void {
    auto_review_metrics.record(review);
}

pub fn snapshotAutoReviews(out: []AutoReview) usize {
    return auto_review_metrics.snapshotRecent(out);
}

pub fn snapshotHeldAutoReviews(out: []AutoReview) usize {
    return auto_review_metrics.snapshotHeld(out);
}

pub fn autoReviewCounts() AutoReviewCounts {
    return auto_review_metrics.totals();
}

pub fn recordToolCall(call: ToolCallMetric) void {
    tool_call_metrics.record(call);
}

pub fn recordModelCatalogEvent(failed: bool, kind: model_catalog_metrics.Kind, comptime fmt: []const u8, args: anytype) void {
    model_catalog_metrics.record(kind, failed, fmt, args);
}

pub fn snapshotModelCatalogEvents(out: []ModelCatalogEvent) usize {
    return model_catalog_metrics.snapshot(out);
}

pub const failed_model_catalog_event_capacity = model_catalog_metrics.failure_ring_capacity;

pub fn snapshotFailedModelCatalogEvents(out: []ModelCatalogEvent) usize {
    return model_catalog_metrics.snapshotFailures(out);
}

pub fn modelCatalogFailureCount() u64 {
    return model_catalog_metrics.failureCount();
}

pub fn snapshotSignInEvents(out: []SignInEvent) usize {
    return sign_in_trace.snapshot(out);
}

pub fn snapshotFailedSignInEvents(out: []SignInEvent) usize {
    return sign_in_trace.snapshotFailures(out);
}

pub fn signInEventCount() u64 {
    return sign_in_trace.total();
}

pub fn signInFailureCount() u64 {
    return sign_in_trace.failureCount();
}

pub fn recordToolCallResult(input: ToolCallRecord) void {
    tool_call_metrics.recordResult(input);
}

pub fn snapshotToolCalls(out: []ToolCallMetric) usize {
    return tool_call_metrics.snapshot(out);
}

pub fn snapshotFailedToolCalls(out: []FailedToolCall) usize {
    return tool_call_metrics.snapshotFailures(out);
}

pub fn toolCallLifetimeStats() ToolCallLifetimeStats {
    return tool_call_metrics.lifetimeStats();
}

pub fn recordSubagentTurnStart(start: SubagentTurnStart) void {
    subagent_turn_metrics.recordStart(start);
}

pub fn recordSubagentTurnEnd(subagent_id: u64, outcome: []const u8) void {
    subagent_turn_metrics.recordEnd(subagent_id, outcome, io_mod.milliTimestamp());
}

pub fn snapshotSubagentTurns(out: []SubagentTurn) usize {
    return subagent_turn_metrics.snapshot(out);
}

pub fn subagentTurnTotal() u64 {
    return subagent_turn_metrics.totalTurns();
}

pub fn resetSession() void {
    network_metrics.reset();
    tool_call_metrics.reset();
    subagent_turn_metrics.reset();
    render_metrics.reset();
    compactor.resetTrace();
    model_catalog_metrics.reset();
    sign_in_trace.reset();
    auto_review_metrics.reset();
    os_errors.reset(io_mod.getIo());
    output_limit_metrics.reset();
}

pub fn resetForTest() void {
    resetSession();
}
