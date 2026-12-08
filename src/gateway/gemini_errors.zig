const std = @import("std");
const json_decode = @import("../core/shared/json_decode.zig");

pub const Classification = union(enum) {
    rate_limited: struct { retry_after_s: u32 },
    daily_limit: struct { model: ?[]const u8, reset_after_s: ?u32 },
    model_unavailable: struct { model: ?[]const u8 },
    not_entitled: struct { upgrade_url: []const u8 },
    api_key_invalid,
    scope_missing,
    client_not_authorized,
    plan_setup_pending,
    service_disabled,
    project_not_allowlisted,
    unsupported_location,
    stateless_required,
    unauthenticated,
    server_error,
    other: struct { status: u16 },
};

const body_max_bytes: usize = 8 * 1024;
const parse_buffer_bytes: usize = 32 * 1024;
const json_max_nesting_levels: usize = 32;
const default_retry_after_s: u32 = 15;
const max_wait_s: u32 = std.math.maxInt(u32);

const status_bad_request: u16 = 400;
const status_unauthorized: u16 = 401;
const status_payment_required: u16 = 402;
const status_forbidden: u16 = 403;
const status_not_found: u16 = 404;
const status_too_many_requests: u16 = 429;
const status_server_error_min: u16 = 500;
const status_server_error_max: u16 = 599;

pub const google_ai_plans_url = "https://one.google.com/settings?expand=upgrade&g1_last_touchpoint=64&g1_landing_page=75&utm_source=ai_studio&utm_campaign=ais_gemini_api_upsell&utm_medium=web";
const plan_url_prefix = "https://one.google.com/";
const plan_url_trailing_punctuation = ".,)";

const google_rpc_type_prefix = "type.googleapis.com/google.rpc.";
const retry_info_type = google_rpc_type_prefix ++ "RetryInfo";
const quota_failure_type = google_rpc_type_prefix ++ "QuotaFailure";
const error_info_type = google_rpc_type_prefix ++ "ErrorInfo";
const per_day_quota_marker = "PerDay";
const scope_insufficient_reason = "ACCESS_TOKEN_SCOPE_INSUFFICIENT";
const service_disabled_reason = "SERVICE_DISABLED";
const api_key_invalid_reason = "API_KEY_INVALID";

const daily_limit_start = "reached today's ";
const daily_limit_end = " limit";
const daily_model_prefix = " for ";
const sanitized_start = "rate limit exceeded";
const sanitized_model_prefix = " for model ";
const sanitized_quota_prefix = " (limit: ";
const sanitized_quota_suffix = " per day)";
const quota_unit_tokens = "tokens";
const quota_unit_requests = "requests";
const location_phrases = [_][]const u8{ "location is not supported", "not available in your current location" };
const stateless_phrases = [_][]const u8{ "stored interactions", "previous_interaction_id" };
const per_user_quota_phrase = "not supported for per-user quota";
const scope_message_phrase = "insufficient authentication scopes";
const oauth_client_phrase = "oauth client is not authorized";
const plan_setup_phrase = "serviceusage.services.use";
const api_key_invalid_phrase = "API key not valid";

const ErrorBody = struct {
    @"error": ?ErrorObject = null,
};

const ErrorObject = struct {
    message: ?[]const u8 = null,
    details: []const ErrorDetail = &.{},
};

const ErrorDetail = struct {
    @"@type": ?[]const u8 = null,
    reason: ?[]const u8 = null,
    retryDelay: ?[]const u8 = null,
    violations: []const QuotaViolation = &.{},
};

const QuotaViolation = struct {
    quotaId: ?[]const u8 = null,
    quotaValue: ?std.json.Value = null,
    quotaDimensions: ?QuotaDimensions = null,
};

const QuotaDimensions = struct {
    model: ?[]const u8 = null,
};

pub fn classify(status: u16, body: []const u8, retry_after_header: ?[]const u8) Classification {
    var parse_buffer: [parse_buffer_bytes]u8 = undefined;
    const root = parseErrorBody(body, &parse_buffer) orelse ErrorBody{};
    const err = root.@"error" orelse ErrorObject{};
    const message = err.message orelse "";
    if (status == status_too_many_requests) return classifyTooManyRequests(body, err.details, message, retry_after_header);
    if (status == status_bad_request) return classifyBadRequest(err.details, message);
    if (status == status_forbidden) return classifyForbidden(body, err.details, message);
    if (status == status_payment_required) return notEntitled(body, message);
    if (status == status_unauthorized) return .unauthenticated;
    if (status == status_not_found) return .project_not_allowlisted;
    if (status >= status_server_error_min and status <= status_server_error_max) return .server_error;
    return .{ .other = .{ .status = status } };
}

fn classifyTooManyRequests(
    body: []const u8,
    details: []const ErrorDetail,
    message: []const u8,
    retry_after_header: ?[]const u8,
) Classification {
    const violations = quotaViolations(details);
    const per_day = perDayViolation(violations);
    const violation = per_day orelse firstViolation(violations);
    const daily = matchDailyMessage(message);
    const sanitized = matchSanitizedMessage(message);
    const wait_s = retryInfoSeconds(details) orelse retryAfterSeconds(retry_after_header);
    if (per_day == null and daily == null and sanitized == null) {
        return .{ .rate_limited = .{ .retry_after_s = wait_s orelse default_retry_after_s } };
    }
    const model = borrowedFromBody(body, firstModel(violation, daily, sanitized));
    const per_day_zero = if (per_day) |day| dailyQuotaIsZero(day) else false;
    const sanitized_zero = if (sanitized) |found| found.limit_is_zero else false;
    if (per_day_zero or sanitized_zero) {
        return .{ .model_unavailable = .{ .model = model } };
    }
    return .{ .daily_limit = .{ .model = model, .reset_after_s = wait_s } };
}

fn classifyBadRequest(details: []const ErrorDetail, message: []const u8) Classification {
    if (isApiKeyInvalid(details, message)) return .api_key_invalid;
    if (containsAny(message, &location_phrases)) return .unsupported_location;
    if (containsAny(message, &stateless_phrases)) return .stateless_required;
    if (containsIgnoreCase(message, per_user_quota_phrase)) return .{ .model_unavailable = .{ .model = null } };
    return .{ .other = .{ .status = status_bad_request } };
}

fn isApiKeyInvalid(details: []const ErrorDetail, message: []const u8) bool {
    return reasonIs(errorInfoReason(details), api_key_invalid_reason) or containsIgnoreCase(message, api_key_invalid_phrase);
}

fn classifyForbidden(body: []const u8, details: []const ErrorDetail, message: []const u8) Classification {
    const reason = errorInfoReason(details);
    if (reasonIs(reason, scope_insufficient_reason) or containsIgnoreCase(message, scope_message_phrase)) {
        return .scope_missing;
    }
    if (reasonIs(reason, service_disabled_reason)) return .service_disabled;
    if (containsIgnoreCase(message, oauth_client_phrase)) return .client_not_authorized;
    if (containsIgnoreCase(message, plan_setup_phrase)) return .plan_setup_pending;
    return notEntitled(body, message);
}

fn notEntitled(body: []const u8, message: []const u8) Classification {
    return .{ .not_entitled = .{ .upgrade_url = upgradeUrl(body, message) } };
}

fn upgradeUrl(body: []const u8, message: []const u8) []const u8 {
    const url = planUrlInMessage(message) orelse return google_ai_plans_url;
    return if (isWithin(body, url)) url else google_ai_plans_url;
}

fn parseErrorBody(body: []const u8, buffer: []u8) ?ErrorBody {
    if (body.len > body_max_bytes or !nestingWithinLimit(body)) return null;
    var fixed = std.heap.FixedBufferAllocator.init(buffer);
    const options: std.json.ParseOptions = .{
        .ignore_unknown_fields = true,
        .duplicate_field_behavior = .use_last,
    };
    return json_decode.parseFromSliceLeaky(ErrorBody, fixed.allocator(), body, options) catch null;
}

fn nestingWithinLimit(body: []const u8) bool {
    var depth: usize = 0;
    var in_string = false;
    var escaped = false;
    for (body) |byte| {
        if (in_string) {
            if (escaped) {
                escaped = false;
            } else if (byte == '\\') {
                escaped = true;
            } else if (byte == '"') {
                in_string = false;
            }
        } else switch (byte) {
            '"' => in_string = true,
            '[', '{' => {
                depth += 1;
                if (depth > json_max_nesting_levels) return false;
            },
            ']', '}' => depth -|= 1,
            else => {},
        }
    }
    return true;
}

fn isWithin(outer: []const u8, inner: []const u8) bool {
    const outer_start = @intFromPtr(outer.ptr);
    const inner_start = @intFromPtr(inner.ptr);
    return inner.len > 0 and inner_start >= outer_start and inner_start + inner.len <= outer_start + outer.len;
}

fn borrowedFromBody(body: []const u8, text: ?[]const u8) ?[]const u8 {
    const value = text orelse return null;
    return if (isWithin(body, value)) value else null;
}

fn detailOfType(details: []const ErrorDetail, type_name: []const u8) ?ErrorDetail {
    for (details) |detail| {
        const detail_type = detail.@"@type" orelse continue;
        if (std.mem.eql(u8, detail_type, type_name)) return detail;
    }
    return null;
}

fn errorInfoReason(details: []const ErrorDetail) ?[]const u8 {
    const info = detailOfType(details, error_info_type) orelse return null;
    return info.reason;
}

fn reasonIs(reason: ?[]const u8, expected: []const u8) bool {
    const actual = reason orelse return false;
    return std.mem.eql(u8, actual, expected);
}

fn retryInfoSeconds(details: []const ErrorDetail) ?u32 {
    const info = detailOfType(details, retry_info_type) orelse return null;
    const delay = info.retryDelay orelse return null;
    return protoDurationSeconds(delay);
}

fn quotaViolations(details: []const ErrorDetail) []const QuotaViolation {
    const failure = detailOfType(details, quota_failure_type) orelse return &.{};
    return failure.violations;
}

fn isPerDay(violation: QuotaViolation) bool {
    const quota_id = violation.quotaId orelse return false;
    return std.mem.find(u8, quota_id, per_day_quota_marker) != null;
}

fn perDayViolation(violations: []const QuotaViolation) ?QuotaViolation {
    for (violations) |violation| {
        if (isPerDay(violation)) return violation;
    }
    return null;
}

fn firstViolation(violations: []const QuotaViolation) ?QuotaViolation {
    if (violations.len == 0) return null;
    return violations[0];
}

fn dailyQuotaIsZero(violation: QuotaViolation) bool {
    const value = violation.quotaValue orelse return true;
    return switch (value) {
        .null => true,
        .integer => |number| number == 0,
        .float => |number| number == 0,
        .string, .number_string => |text| allZeroDigits(text),
        else => false,
    };
}

fn quotaDimensionModel(violation: ?QuotaViolation) ?[]const u8 {
    const dimensions = (violation orelse return null).quotaDimensions orelse return null;
    return nonEmpty(dimensions.model);
}

fn firstModel(
    violation: ?QuotaViolation,
    daily: ?DailyMessage,
    sanitized: ?SanitizedMessage,
) ?[]const u8 {
    if (quotaDimensionModel(violation)) |model| return model;
    if (daily) |found| {
        if (found.model) |model| return model;
    }
    if (sanitized) |found| {
        if (found.model) |model| return model;
    }
    return null;
}

const Run = struct { text: []const u8, end: usize };

const DailyMessage = struct { model: ?[]const u8 };

fn matchDailyMessage(message: []const u8) ?DailyMessage {
    const start = findIgnoreCase(message, 0, daily_limit_start) orelse return null;
    const limit_at = findIgnoreCase(message, start + daily_limit_start.len, daily_limit_end) orelse return null;
    const after_limit = limit_at + daily_limit_end.len;
    if (!startsWithIgnoreCaseAt(message, after_limit, daily_model_prefix)) return .{ .model = null };
    const run = nonSpaceRunAt(message, after_limit + daily_model_prefix.len) orelse return .{ .model = null };
    return .{ .model = run.text };
}

const SanitizedMessage = struct { model: ?[]const u8, limit_is_zero: bool };

fn matchSanitizedMessage(message: []const u8) ?SanitizedMessage {
    var start: usize = 0;
    while (findIgnoreCase(message, start, sanitized_start)) |found| {
        if (sanitizedTail(message, found + sanitized_start.len)) |matched| return matched;
        start = found + 1;
    }
    return null;
}

fn sanitizedTail(message: []const u8, at: usize) ?SanitizedMessage {
    if (startsWithIgnoreCaseAt(message, at, sanitized_model_prefix)) {
        if (nonSpaceRunAt(message, at + sanitized_model_prefix.len)) |run| {
            if (sanitizedQuotaAt(message, run.end)) |limit_is_zero| {
                return .{ .model = run.text, .limit_is_zero = limit_is_zero };
            }
        }
    }
    const limit_is_zero = sanitizedQuotaAt(message, at) orelse return null;
    return .{ .model = null, .limit_is_zero = limit_is_zero };
}

fn sanitizedQuotaAt(message: []const u8, at: usize) ?bool {
    if (!startsWithIgnoreCaseAt(message, at, sanitized_quota_prefix)) return null;
    const digits_start = at + sanitized_quota_prefix.len;
    var digits_end = digits_start;
    while (digits_end < message.len and std.ascii.isDigit(message[digits_end])) : (digits_end += 1) {}
    if (digits_end == digits_start or digits_end >= message.len or message[digits_end] != ' ') return null;
    const unit_at = digits_end + 1;
    const after_unit = if (startsWithIgnoreCaseAt(message, unit_at, quota_unit_tokens))
        unit_at + quota_unit_tokens.len
    else if (startsWithIgnoreCaseAt(message, unit_at, quota_unit_requests))
        unit_at + quota_unit_requests.len
    else
        return null;
    if (!startsWithIgnoreCaseAt(message, after_unit, sanitized_quota_suffix)) return null;
    return allZeroDigits(message[digits_start..digits_end]);
}

fn planUrlInMessage(message: []const u8) ?[]const u8 {
    var start: usize = 0;
    while (std.mem.findPos(u8, message, start, plan_url_prefix)) |found| {
        if (nonSpaceRunAt(message, found + plan_url_prefix.len)) |run| {
            return std.mem.trimEnd(u8, message[found..run.end], plan_url_trailing_punctuation);
        }
        start = found + 1;
    }
    return null;
}

fn protoDurationSeconds(text: []const u8) ?u32 {
    if (text.len == 0 or text[text.len - 1] != 's') return null;
    const number = text[0 .. text.len - 1];
    const dot = std.mem.findScalar(u8, number, '.') orelse number.len;
    const whole = number[0..dot];
    if (!isDigits(whole)) return null;
    var seconds = saturatingSeconds(whole);
    if (dot == number.len) return seconds;
    const fraction = number[dot + 1 ..];
    if (!isDigits(fraction)) return null;
    if (!allZeroDigits(fraction)) seconds = std.math.add(u32, seconds, 1) catch max_wait_s;
    return seconds;
}

fn retryAfterSeconds(header: ?[]const u8) ?u32 {
    const text = header orelse return null;
    if (!isDigits(text)) return null;
    return saturatingSeconds(text);
}

fn saturatingSeconds(digits: []const u8) u32 {
    var total: u32 = 0;
    for (digits) |digit| {
        total = std.math.mul(u32, total, 10) catch return max_wait_s;
        total = std.math.add(u32, total, digit - '0') catch return max_wait_s;
    }
    return total;
}

fn isDigits(text: []const u8) bool {
    if (text.len == 0) return false;
    for (text) |char| {
        if (!std.ascii.isDigit(char)) return false;
    }
    return true;
}

fn allZeroDigits(text: []const u8) bool {
    for (text) |char| {
        if (char != '0') return false;
    }
    return true;
}

fn nonEmpty(text: ?[]const u8) ?[]const u8 {
    const value = text orelse return null;
    return if (value.len > 0) value else null;
}

fn containsAny(haystack: []const u8, needles: []const []const u8) bool {
    for (needles) |needle| {
        if (containsIgnoreCase(haystack, needle)) return true;
    }
    return false;
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    return findIgnoreCase(haystack, 0, needle) != null;
}

fn findIgnoreCase(haystack: []const u8, start: usize, needle: []const u8) ?usize {
    var index = start;
    while (index + needle.len <= haystack.len) : (index += 1) {
        if (std.ascii.startsWithIgnoreCase(haystack[index..], needle)) return index;
    }
    return null;
}

fn startsWithIgnoreCaseAt(haystack: []const u8, at: usize, needle: []const u8) bool {
    return at <= haystack.len and std.ascii.startsWithIgnoreCase(haystack[at..], needle);
}

fn nonSpaceRunAt(text: []const u8, at: usize) ?Run {
    var end = at;
    while (end < text.len and !std.ascii.isWhitespace(text[end])) : (end += 1) {}
    if (end == at) return null;
    return .{ .text = text[at..end], .end = end };
}
