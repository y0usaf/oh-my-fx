const std = @import("std");
const io_mod = @import("../shared/io.zig");
const text_utils = @import("../shared/text_utils.zig");
const types = @import("../shared/types.zig");

pub const max_model_len: usize = 64;
pub const max_error_len: usize = 48;
pub const max_stop_reason_len: usize = 48;
pub const max_gateway_schema_diagnostic_len: usize = 160;
pub const max_gateway_request_shape_len: usize = 512;
pub const max_gateway_error_message_len: usize = 200;
pub const max_generation_id_len: usize = types.model_call_text_max_bytes;
pub const max_served_by_len: usize = types.model_call_text_max_bytes;
pub const max_effort_len: usize = types.ReasoningEffort.max_name_bytes;
pub const max_provider_len: usize = 64;
pub const ring_capacity: usize = 32;
pub const failure_ring_capacity: usize = 32;

pub const NetworkCallKind = enum {
    gateway,
    web_search,
    web_fetch_target,
};

pub const NetworkCall = struct {
    kind: NetworkCallKind = .gateway,
    started_at_ms: i64 = 0,
    duration_ms: u32 = 0,
    status: u16 = 0,
    response_bytes: u32 = 0,
    input_tokens: u32 = 0,
    output_tokens: u32 = 0,
    cache_read_tokens: ?u32 = null,
    cache_write_tokens: ?u32 = null,
    first_output_ms: ?u32 = null,
    is_web_search: bool = false,
    web_search_requests: u32 = 0,
    turn_id: u64 = 0,
    step_id: u64 = 0,
    subagent_id: u64 = 0,
    model_buf: [max_model_len]u8 = @splat(0),
    model_len: u8 = 0,
    error_buf: [max_error_len]u8 = @splat(0),
    error_len: u8 = 0,
    stop_reason_buf: [max_stop_reason_len]u8 = @splat(0),
    stop_reason_len: u8 = 0,
    provider_stop_reason_buf: [max_stop_reason_len]u8 = @splat(0),
    provider_stop_reason_len: u8 = 0,
    gateway_schema_diagnostic_buf: [max_gateway_schema_diagnostic_len]u8 = @splat(0),
    gateway_schema_diagnostic_len: u16 = 0,
    gateway_request_shape_buf: [max_gateway_request_shape_len]u8 = @splat(0),
    gateway_request_shape_len: u16 = 0,
    gateway_error_message_buf: [max_gateway_error_message_len]u8 = @splat(0),
    gateway_error_message_len: u16 = 0,
    generation_id_buf: [max_generation_id_len]u8 = @splat(0),
    generation_id_len: u16 = 0,
    served_by_buf: [max_served_by_len]u8 = @splat(0),
    served_by_len: u16 = 0,
    effort_buf: [max_effort_len]u8 = @splat(0),
    effort_len: u8 = 0,
    provider_buf: [max_provider_len]u8 = @splat(0),
    provider_len: u8 = 0,

    pub fn model(self: *const NetworkCall) []const u8 {
        return self.model_buf[0..self.model_len];
    }

    pub fn errorName(self: *const NetworkCall) []const u8 {
        return self.error_buf[0..self.error_len];
    }

    pub fn terminalStopReason(self: *const NetworkCall) []const u8 {
        return self.stop_reason_buf[0..self.stop_reason_len];
    }

    pub fn providerStopReason(self: *const NetworkCall) []const u8 {
        return self.provider_stop_reason_buf[0..self.provider_stop_reason_len];
    }

    pub fn gatewaySchemaDiagnostic(self: *const NetworkCall) []const u8 {
        return self.gateway_schema_diagnostic_buf[0..self.gateway_schema_diagnostic_len];
    }

    pub fn gatewayRequestShape(self: *const NetworkCall) []const u8 {
        return self.gateway_request_shape_buf[0..self.gateway_request_shape_len];
    }

    pub fn gatewayErrorMessage(self: *const NetworkCall) []const u8 {
        return self.gateway_error_message_buf[0..self.gateway_error_message_len];
    }

    pub fn generationId(self: *const NetworkCall) []const u8 {
        return self.generation_id_buf[0..self.generation_id_len];
    }

    pub fn servedBy(self: *const NetworkCall) []const u8 {
        return self.served_by_buf[0..self.served_by_len];
    }

    pub fn effort(self: *const NetworkCall) []const u8 {
        return self.effort_buf[0..self.effort_len];
    }

    pub fn setModel(self: *NetworkCall, name: []const u8) void {
        self.model_len = @intCast(keepPrefix(&self.model_buf, name));
    }

    pub fn setError(self: *NetworkCall, name: []const u8) void {
        self.error_len = @intCast(keepPrefix(&self.error_buf, name));
    }

    pub fn setTerminalStopReason(self: *NetworkCall, reason: []const u8) void {
        self.stop_reason_len = @intCast(keepPrefix(&self.stop_reason_buf, reason));
    }

    pub fn setProviderStopReason(self: *NetworkCall, reason: []const u8) void {
        self.provider_stop_reason_len = @intCast(keepPrefix(&self.provider_stop_reason_buf, reason));
    }

    pub fn setGatewaySchemaDiagnostic(self: *NetworkCall, diagnostic: []const u8) void {
        self.gateway_schema_diagnostic_len = @intCast(keepPrefix(&self.gateway_schema_diagnostic_buf, diagnostic));
    }

    pub fn setGatewayRequestShape(self: *NetworkCall, shape: []const u8) void {
        self.gateway_request_shape_len = @intCast(keepPrefix(&self.gateway_request_shape_buf, shape));
    }

    pub fn setGenerationId(self: *NetworkCall, id: []const u8) void {
        self.generation_id_len = @intCast(keepPrefix(&self.generation_id_buf, id));
    }

    pub fn setServedBy(self: *NetworkCall, provider: []const u8) void {
        self.served_by_len = @intCast(keepPrefix(&self.served_by_buf, provider));
    }

    pub fn setEffort(self: *NetworkCall, name: []const u8) void {
        self.effort_len = @intCast(keepPrefix(&self.effort_buf, name));
    }

    pub fn providerName(self: *const NetworkCall) []const u8 {
        return self.provider_buf[0..self.provider_len];
    }

    pub fn setProvider(self: *NetworkCall, name: []const u8) void {
        self.provider_len = @intCast(keepPrefix(&self.provider_buf, name));
    }

    pub fn setGatewayErrorMessage(self: *NetworkCall, message: []const u8) void {
        const kept = message[0..text_utils.secretSafePrefixLen(message, max_gateway_error_message_len)];
        var out: usize = 0;
        var at: usize = 0;
        while (at < kept.len) {
            const byte = kept[at];
            const width: usize = std.unicode.utf8ByteSequenceLength(byte) catch 0;
            const valid = width > 0 and at + width <= kept.len and
                (width == 1 or std.unicode.utf8ValidateSlice(kept[at .. at + width]));
            if (!valid) {
                if (out + 1 > max_gateway_error_message_len) break;
                self.gateway_error_message_buf[out] = '?';
                out += 1;
                at += 1;
                continue;
            }
            if (out + width > max_gateway_error_message_len) break;
            if (width == 1) {
                self.gateway_error_message_buf[out] = switch (byte) {
                    0...0x1f, 0x7f => ' ',
                    '"' => '\'',
                    else => byte,
                };
            } else {
                @memcpy(self.gateway_error_message_buf[out .. out + width], kept[at .. at + width]);
            }
            out += width;
            at += width;
        }
        self.gateway_error_message_len = @intCast(out);
    }

    pub fn isError(self: *const NetworkCall) bool {
        return self.error_len > 0 or (self.status != 0 and self.status >= 400);
    }
};

fn keepPrefix(buf: []u8, value: []const u8) usize {
    const kept = text_utils.utf8PrefixByBytes(value, buf.len);
    @memcpy(buf[0..kept.len], kept);
    return kept.len;
}

var mutex: std.Io.Mutex = .init;
var ring: [ring_capacity]NetworkCall = @splat(.{});
var head: usize = 0;
var stored: usize = 0;
var failures: [failure_ring_capacity]NetworkCall = std.mem.zeroes([failure_ring_capacity]NetworkCall);
var failures_head: usize = 0;
var failures_stored: usize = 0;

pub const LifetimeStats = struct {
    total_calls: u64 = 0,
    ok_calls: u64 = 0,
    error_calls: u64 = 0,
    total_duration_ms: u64 = 0,
    evicted_turns: u64 = 0,
};

pub const turn_rollup_capacity: usize = 16;

pub const TurnRollup = struct {
    turn_id: u64 = 0,
    calls: u32 = 0,
    error_calls: u32 = 0,
    subagent_calls: u32 = 0,
    total_duration_ms: u64 = 0,
    first_started_at_ms: i64 = 0,
};

var lifetime: LifetimeStats = .{};
var turn_rollups: [turn_rollup_capacity]TurnRollup = @splat(.{});
var turn_rollup_count: usize = 0;

pub fn record(call: NetworkCall) void {
    const zio = io_mod.getIo();
    mutex.lockUncancelable(zio);
    defer mutex.unlock(zio);
    ring[head] = call;
    head = (head + 1) % ring_capacity;
    if (stored < ring_capacity) stored += 1;
    if (call.isError()) {
        failures[failures_head] = call;
        failures_head = (failures_head + 1) % failure_ring_capacity;
        if (failures_stored < failure_ring_capacity) failures_stored += 1;
    }
    recordLifetime(call);
}

fn recordLifetime(call: NetworkCall) void {
    lifetime.total_calls += 1;
    if (call.isError()) lifetime.error_calls += 1 else lifetime.ok_calls += 1;
    lifetime.total_duration_ms += call.duration_ms;
    if (call.turn_id == 0) return;
    const rollup = turnRollupFor(call.turn_id);
    rollup.calls += 1;
    if (call.isError()) rollup.error_calls += 1;
    if (call.subagent_id != 0) rollup.subagent_calls += 1;
    rollup.total_duration_ms += call.duration_ms;
    if (call.started_at_ms > 0 and
        (rollup.first_started_at_ms == 0 or call.started_at_ms < rollup.first_started_at_ms))
    {
        rollup.first_started_at_ms = call.started_at_ms;
    }
}

fn turnRollupFor(turn_id: u64) *TurnRollup {
    var oldest: usize = 0;
    var i: usize = 0;
    while (i < turn_rollup_count) : (i += 1) {
        if (turn_rollups[i].turn_id == turn_id) return &turn_rollups[i];
        if (turn_rollups[i].turn_id < turn_rollups[oldest].turn_id) oldest = i;
    }
    if (turn_rollup_count < turn_rollup_capacity) {
        defer turn_rollup_count += 1;
        turn_rollups[turn_rollup_count] = .{ .turn_id = turn_id };
        return &turn_rollups[turn_rollup_count];
    }
    lifetime.evicted_turns += 1;
    turn_rollups[oldest] = .{ .turn_id = turn_id };
    return &turn_rollups[oldest];
}

pub fn lifetimeStats() LifetimeStats {
    const zio = io_mod.getIo();
    mutex.lockUncancelable(zio);
    defer mutex.unlock(zio);
    return lifetime;
}

pub fn snapshotTurnRollups(out: []TurnRollup) usize {
    const zio = io_mod.getIo();
    mutex.lockUncancelable(zio);
    defer mutex.unlock(zio);
    var all: [turn_rollup_capacity]TurnRollup = turn_rollups;
    const count = turn_rollup_count;
    var index: usize = 1;
    while (index < count) : (index += 1) {
        const candidate = all[index];
        var insertion = index;
        while (insertion > 0 and candidate.turn_id < all[insertion - 1].turn_id) : (insertion -= 1) {
            all[insertion] = all[insertion - 1];
        }
        all[insertion] = candidate;
    }
    const n = @min(count, out.len);
    @memcpy(out[0..n], all[count - n .. count]);
    return n;
}

pub fn snapshot(out: []NetworkCall) usize {
    const zio = io_mod.getIo();
    mutex.lockUncancelable(zio);
    defer mutex.unlock(zio);
    const n = @min(stored, out.len);
    var i: usize = 0;
    while (i < n) : (i += 1) {
        const idx = (head + ring_capacity - n + i) % ring_capacity;
        out[i] = ring[idx];
    }
    return n;
}

pub fn snapshotFailures(out: []NetworkCall) usize {
    const zio = io_mod.getIo();
    mutex.lockUncancelable(zio);
    defer mutex.unlock(zio);
    const n = @min(failures_stored, out.len);
    var i: usize = 0;
    while (i < n) : (i += 1) {
        const idx = (failures_head + failure_ring_capacity - n + i) % failure_ring_capacity;
        out[i] = failures[idx];
    }
    return n;
}

pub fn reset() void {
    const zio = io_mod.getIo();
    mutex.lockUncancelable(zio);
    defer mutex.unlock(zio);
    head = 0;
    stored = 0;
    failures_head = 0;
    failures_stored = 0;
    lifetime = .{};
    turn_rollups = @as([turn_rollup_capacity]TurnRollup, @splat(.{}));
    turn_rollup_count = 0;
}

pub fn resetForTest() void {
    reset();
}
