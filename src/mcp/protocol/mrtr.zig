const std = @import("std");
const wire = @import("wire.zig");

pub const max_requests = 16;

pub const Kind = enum { elicitation, sampling, roots };

pub const Request = struct {
    key: []const u8,
    kind: Kind,
    raw: []const u8,
    params: ?[]const u8,
};

pub const Round = struct {
    requests: [max_requests]Request = undefined,
    count: u8 = 0,
    state: ?[]const u8 = null,

    pub fn slice(r: *const Round) []const Request {
        return r.requests[0..r.count];
    }
};

pub fn parse(result: []const u8, round: *Round) error{Malformed}!void {
    round.* = .{};
    var found: [2]?[]const u8 = undefined;
    wire.objectFields(result, &.{ "inputRequests", "requestState" }, &found) catch return error.Malformed;
    if (found[1]) |state| {
        if (state[0] != '"') return error.Malformed;
        round.state = state;
    }
    if (found[0]) |requests| {
        var fields: wire.Fields = undefined;
        fields.init(requests) catch return error.Malformed;
        while (fields.next() catch return error.Malformed) |field| {
            if (round.count == max_requests) return error.Malformed;
            for (round.slice()) |other| if (wire.sameString(other.key, field.key)) return error.Malformed;
            var parts: [2]?[]const u8 = undefined;
            wire.objectFields(field.value, &.{ "method", "params" }, &parts) catch return error.Malformed;
            const method = wire.plainString(parts[0] orelse return error.Malformed) orelse return error.Malformed;
            const kind: Kind = if (std.mem.eql(u8, method, "elicitation/create"))
                .elicitation
            else if (std.mem.eql(u8, method, "sampling/createMessage"))
                .sampling
            else if (std.mem.eql(u8, method, "roots/list"))
                .roots
            else
                return error.Malformed;
            round.requests[round.count] = .{ .key = field.key, .kind = kind, .raw = field.value, .params = parts[1] };
            round.count += 1;
        }
    }
    if (round.count == 0 and round.state == null) return error.Malformed;
}

pub fn supported(capabilities: []const u8, request: Request) bool {
    var caps: [3]?[]const u8 = undefined;
    wire.objectFields(capabilities, &.{ "elicitation", "sampling", "roots" }, &caps) catch return false;
    switch (request.kind) {
        .sampling => return caps[1] != null,
        .roots => return caps[2] != null,
        .elicitation => {
            const elicitation = caps[0] orelse return false;
            var mode: [1]?[]const u8 = undefined;
            wire.objectFields(request.params orelse "{}", &.{"mode"}, &mode) catch return false;
            const url = if (mode[0]) |m| std.mem.eql(u8, m, "\"url\"") else false;
            var sub: [2]?[]const u8 = undefined;
            wire.objectFields(elicitation, &.{ "form", "url" }, &sub) catch return false;
            return if (url) sub[1] != null else sub[0] != null or sub[1] == null;
        },
    }
}

pub fn allSupported(capabilities: []const u8, round: *const Round) bool {
    for (round.slice()) |r| if (!supported(capabilities, r)) return false;
    return true;
}

pub const Retry = struct {
    requests: []const Request = &.{},
    values: []const []const u8 = &.{},
    state: ?[]const u8 = null,
};

pub fn writeRetry(w: *wire.Writer, retry: Retry) wire.EncodeError!void {
    std.debug.assert(retry.requests.len == retry.values.len);
    if (retry.requests.len > 0) {
        try w.field("inputResponses");
        try w.json.beginObject();
        for (retry.requests, retry.values) |r, value| {
            try w.json.objectFieldRaw(r.key);
            try w.raw(value);
        }
        try w.json.endObject();
    }
    if (retry.state) |state| {
        try w.field("requestState");
        try w.raw(state);
    }
}

const testing = std.testing;
