const std = @import("std");
const model_catalog = @import("../core/gateway/model_catalog.zig");
const http_decompress = @import("../core/shared/http_decompress.zig");

const cut_off_answer_errors = [_]anyerror{
    error.HttpChunkTruncated,
    error.HttpRequestTruncated,
    error.EndOfStream,
    error.HttpBodyCutOff,
};

const broken_answer_errors = [_]anyerror{
    error.HttpHeadersInvalid,
    error.HttpHeadersOversize,
    error.HttpConnectionHeaderUnsupported,
    error.HttpHeaderContinuationsUnsupported,
    error.HttpTransferEncodingUnsupported,
    error.InvalidContentLength,
    error.HttpContentEncodingUnsupported,
    error.UnsupportedCompressionMethod,
    error.HttpChunkInvalid,
};

const decoder_errors_not_broken = [_][]const u8{
    "ReadFailed",
    "EndOfStream",
    "OutputBufferUndersize",
    "InputBufferUndersize",
};

const decoder_error_sets = .{
    std.compress.flate.Decompress.Error,
    http_decompress.ZstdError,
};

pub fn classify(err: anyerror) model_catalog.Failure {
    if (err == error.Cancelled) return .{ .category = .cancellation };
    if (isCutOff(err)) return .{ .category = .malformed_response, .retryable = true };
    if (isBroken(err)) return .{ .category = .malformed_response };
    return .{ .category = .transport, .retryable = true };
}

const cut_off_retry_wait_ns: u64 = 250 * std.time.ns_per_ms;

pub fn retryWaitNs(err: anyerror, tries_made: u32) ?u64 {
    if (tries_made != 1) return null;
    const failure = classify(err);
    if (failure.category != .malformed_response or !failure.retryable) return null;
    return cut_off_retry_wait_ns;
}

fn isCutOff(err: anyerror) bool {
    for (cut_off_answer_errors) |cut_off| {
        if (err == cut_off) return true;
    }
    return false;
}

fn isBroken(err: anyerror) bool {
    for (broken_answer_errors) |broken| {
        if (err == broken) return true;
    }
    inline for (decoder_error_sets) |Set| {
        inline for (@typeInfo(Set).error_set.error_names.?) |name| {
            if (comptime !isExcludedDecoderError(name)) {
                if (err == @field(Set, name)) return true;
            }
        }
    }
    return false;
}

fn isExcludedDecoderError(comptime name: []const u8) bool {
    inline for (decoder_errors_not_broken) |excluded| {
        if (comptime std.mem.eql(u8, excluded, name)) return true;
    }
    return false;
}
