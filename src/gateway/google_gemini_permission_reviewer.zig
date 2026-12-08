const std = @import("std");
const permission_auto_classifier = @import("../core/permissions/auto_classifier.zig");
const stream_provider = @import("../core/agent/stream_provider.zig");
const types = @import("../core/shared/types.zig");
const google_gemini = @import("google_gemini.zig");
const google_gemini_models = @import("google_gemini_models.zig");
const responses_reviewer = @import("responses_permission_reviewer.zig");

const Allocator = std.mem.Allocator;

pub const provider = permission_auto_classifier.Provider{
    .review_fn = reviewGoogle,
};

fn reviewGoogle(
    _: ?*anyopaque,
    alloc: Allocator,
    input: permission_auto_classifier.ProviderInput,
    request: permission_auto_classifier.ReviewRequest,
) anyerror!permission_auto_classifier.ParseOutcome {
    return reviewWithSend(alloc, input, request, sendPrepared);
}

fn reviewWithSend(
    alloc: Allocator,
    input: permission_auto_classifier.ProviderInput,
    request: permission_auto_classifier.ReviewRequest,
    send_fn: responses_reviewer.SendFn,
) !permission_auto_classifier.ParseOutcome {
    const source: types.CredentialSource = switch (input.credential_source orelse .gemini_api_key) {
        .google_subscription => .google_subscription,
        else => .gemini_api_key,
    };
    return responses_reviewer.review(alloc, input, request, .{
        .provider = .google,
        .source = source,
        .model = reviewerModel(input, source),
        .validate_fn = validateCredential,
        .build_fn = google_gemini.buildRequest,
        .send_fn = send_fn,
    });
}

fn reviewerModel(input: permission_auto_classifier.ProviderInput, source: types.CredentialSource) []const u8 {
    if (input.reviewer_model.len > 0) return input.reviewer_model;
    return switch (source) {
        .google_subscription => google_gemini_models.plan_reviewer_model,
        else => google_gemini_models.api_key_reviewer_model,
    };
}

fn validateCredential(
    _: Allocator,
    input: permission_auto_classifier.ProviderInput,
) !void {
    const source = input.credential_source orelse return error.InvalidGeminiCredentialSource;
    if (source != .gemini_api_key and source != .google_subscription) {
        return error.InvalidGeminiCredentialSource;
    }
    if (!google_gemini.validApiKey(input.credential)) return error.InvalidGeminiApiKey;
}

fn sendPrepared(
    alloc: Allocator,
    request: stream_provider.ModelRequest,
    payload: []const u8,
) anyerror!stream_provider.Result {
    return google_gemini.streamPrepared(alloc, request, payload);
}
