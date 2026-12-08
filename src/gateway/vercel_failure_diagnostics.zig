const std = @import("std");
const vercel_protocol = @import("vercel_protocol.zig");
const gateway_error_format = @import("../core/shared/gateway_error_format.zig");

const Allocator = std.mem.Allocator;

pub const FailureDiagnostics = struct {
    schema: ?[]u8 = null,
    request_shape: ?[]u8 = null,

    pub fn deinit(self: *FailureDiagnostics, alloc: Allocator) void {
        if (self.schema) |owned| alloc.free(owned);
        if (self.request_shape) |owned| alloc.free(owned);
        self.* = .{};
    }

    pub fn schemaText(self: FailureDiagnostics) []const u8 {
        return self.schema orelse "";
    }

    pub fn requestShapeText(self: FailureDiagnostics) []const u8 {
        return self.request_shape orelse "";
    }
};

const max_error_body_bytes: usize = 64 * 1024;

pub fn providerRejectedRequestSize(alloc: Allocator, err_body: []const u8) bool {
    if (err_body.len > max_error_body_bytes) return false;
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, err_body, .{}) catch return false;
    defer parsed.deinit();
    const routing = objectPath(parsed.value, &.{ "providerMetadata", "gateway", "routing" }) orelse return false;
    const model_attempts = routing.object.get("modelAttempts") orelse return false;
    if (model_attempts != .array) return false;
    for (model_attempts.array.items) |model_attempt| {
        if (model_attempt != .object) continue;
        const provider_attempts = model_attempt.object.get("providerAttempts") orelse continue;
        if (provider_attempts != .array) continue;
        for (provider_attempts.array.items) |attempt| {
            if (attempt != .object) continue;
            const status = attempt.object.get("statusCode") orelse continue;
            if (status == .integer and status.integer == 413) return true;
        }
    }
    return false;
}

fn objectPath(root: std.json.Value, keys: []const []const u8) ?std.json.Value {
    var value = root;
    for (keys) |key| {
        if (value != .object) return null;
        value = value.object.get(key) orelse return null;
    }
    return if (value == .object) value else null;
}

pub fn collect(alloc: Allocator, payload: []const u8, err_body: ?[]const u8) FailureDiagnostics {
    return .{
        .schema = if (err_body) |body| gateway_error_format.formatSchemaDiagnostic(alloc, body) catch null else null,
        .request_shape = vercel_protocol.formatGatewayRequestShapeSummary(alloc, payload) catch null,
    };
}
