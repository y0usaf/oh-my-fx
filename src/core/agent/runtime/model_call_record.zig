const std = @import("std");
const types = @import("../../shared/types.zig");
const agent_stream_provider = @import("../stream_provider.zig");
const served_model = @import("../../config/served_model.zig");

pub const Sink = struct {
    context: *anyopaque,
    record_fn: *const fn (context: *anyopaque, record: types.ModelCallRecord) void,
    provider: []const u8,
    custom_connection: bool = false,

    pub fn record(self: Sink, value: types.ModelCallRecord) void {
        self.record_fn(self.context, value);
    }
};

pub fn gateServedModel(record: *types.ModelCallRecord, custom_connection: bool) void {
    if (!custom_connection) record.served_model = null;
}

pub fn ofSinkResult(
    sink: Sink,
    model: []const u8,
    purpose: types.ModelCallPurpose,
    started_ms: i64,
    settled_ms: i64,
    result: *const agent_stream_provider.Result,
    stop_requested: bool,
) types.ModelCallRecord {
    var record = ofResult(sink.provider, model, purpose, started_ms, settled_ms, result, stop_requested);
    gateServedModel(&record, sink.custom_connection);
    return record;
}

pub fn ofResult(
    provider: []const u8,
    model: []const u8,
    purpose: types.ModelCallPurpose,
    started_ms: i64,
    settled_ms: i64,
    result: *const agent_stream_provider.Result,
    stop_requested: bool,
) types.ModelCallRecord {
    var record: types.ModelCallRecord = .{
        .at_ms = settled_ms,
        .elapsed_ms = elapsed(started_ms, settled_ms),
        .purpose = purpose,
        .provider = provider,
        .model = model,
    };
    switch (result.*) {
        .completed => |*completed| {
            const completion = completed.completion;
            record.generation_id = checked(completion.generation_id);
            record.served_by = checked(completion.resolved_provider);
            record.served_model = servedAnswer(model, completion.served_model);
            if (completion.finish_reason) |reason| record.finish = @tagName(reason);
            record.input_tokens = completion.usage.input_tokens;
            record.output_tokens = completion.usage.output_tokens;
            if (stop_requested) record.outcome = .cancelled;
        },
        .failed => |*failure| {
            record.outcome = .failed;
            record.failure = @tagName(failure.kind);
            if (failure.retry_after_seconds) |seconds| record.retry_after_s = std.math.cast(u32, seconds);
        },
    }
    return record;
}

pub fn ofError(
    provider: []const u8,
    model: []const u8,
    purpose: types.ModelCallPurpose,
    started_ms: i64,
    settled_ms: i64,
    cancelled: bool,
    err: anyerror,
) types.ModelCallRecord {
    return .{
        .at_ms = settled_ms,
        .elapsed_ms = elapsed(started_ms, settled_ms),
        .purpose = purpose,
        .outcome = if (cancelled) .cancelled else .failed,
        .provider = provider,
        .model = model,
        .failure = if (cancelled) null else @errorName(err),
    };
}

fn elapsed(started_ms: i64, settled_ms: i64) u64 {
    return @intCast(@max(settled_ms - started_ms, 0));
}

fn checked(text: ?[]const u8) ?[]const u8 {
    const value = text orelse return null;
    return if (types.validModelCallText(value)) value else null;
}

fn servedAnswer(requested: []const u8, reply: ?[]const u8) ?[]const u8 {
    const served = checked(reply) orelse return null;
    return if (served_model.differs(requested, served)) served else null;
}
