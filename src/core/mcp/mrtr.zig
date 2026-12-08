const std = @import("std");
const collections = @import("../shared/collections.zig");
const elicitation = @import("elicitation.zig");
const json_decode = @import("../shared/json_decode.zig");
const text_utils = @import("../shared/text_utils.zig");
const json_depth = @import("../shared/json_depth.zig");
const server_json_depth = @import("server_json_depth.zig");

const Allocator = std.mem.Allocator;

pub const Limits = struct {
    max_requests: usize = 32,
    max_name_bytes: usize = 256,
    max_json_bytes: usize = 128 * 1024,
    max_string_bytes: usize = 64 * 1024,
    max_collection_items: usize = 256,
    max_depth: usize = 32,
};

pub const Error = error{
    InvalidInputRequired,
    InvalidInputResponses,
    UnsupportedInputRequest,
    UnsupportedMode,
    MetadataLimitExceeded,
    InvalidUrl,
    InsecureUrl,
} || Allocator.Error || std.Io.Writer.Error;

const UnsupportedMethod = enum { sampling, roots };
const ElicitationRequest = elicitation.Request;

const RequestPayload = union(enum) {
    unsupported: UnsupportedMethod,
    elicitation_create: ElicitationRequest,

    fn deinit(self: *RequestPayload, alloc: Allocator) void {
        switch (self.*) {
            .unsupported => {},
            .elicitation_create => |*value| value.deinit(alloc),
        }
        self.* = undefined;
    }

    pub fn method(self: RequestPayload) []const u8 {
        return switch (self) {
            .unsupported => |method_name| switch (method_name) {
                .sampling => "sampling/createMessage",
                .roots => "roots/list",
            },
            .elicitation_create => "elicitation/create",
        };
    }
};

pub const InputRequest = struct {
    key: []u8,
    payload: RequestPayload,

    pub fn deinit(self: *InputRequest, alloc: Allocator) void {
        alloc.free(self.key);
        self.payload.deinit(alloc);
        self.* = undefined;
    }
};

pub const RawRequest = struct {
    pub const Kind = enum { elicitation, sampling, roots };

    key: []const u8,
    kind: Kind,
    raw: []const u8,
    params: ?[]const u8,
};

pub fn readRequests(
    alloc: Allocator,
    raw: []const RawRequest,
    json: []const u8,
    wire: elicitation.Wire,
    limits: Limits,
) Error![]InputRequest {
    if (raw.len == 0) return parseRequestJsonForWire(alloc, json, wire, limits);
    return readRawRequests(alloc, raw, wire, limits);
}

fn readRawRequests(
    alloc: Allocator,
    raw: []const RawRequest,
    wire: elicitation.Wire,
    limits: Limits,
) Error![]InputRequest {
    var bytes: usize = 2 + raw.len - 1;
    for (raw) |request| bytes += request.key.len + 1 + request.raw.len;
    if (bytes > limits.max_json_bytes) return error.MetadataLimitExceeded;
    var exceeded = false;
    for (raw) |request| {
        if (try keyLength(alloc, request.key) > limits.max_name_bytes) exceeded = true;
        if (try scanRequestBounds(alloc, request.raw, limits)) exceeded = true;
    }
    if (exceeded) return error.MetadataLimitExceeded;
    if (raw.len > limits.max_requests) return error.InvalidInputRequired;

    const requests = try alloc.alloc(InputRequest, raw.len);
    var parsed_count: usize = 0;
    errdefer {
        for (requests[0..parsed_count]) |*request| request.deinit(alloc);
        alloc.free(requests);
    }
    for (raw) |request| {
        if (try keyLength(alloc, request.key) == 0) return error.InvalidInputRequired;
        const key = try alloc.dupe(u8, request.key);
        errdefer alloc.free(key);
        const payload: RequestPayload = switch (request.kind) {
            .sampling => .{ .unsupported = .sampling },
            .roots => .{ .unsupported = .roots },
            .elicitation => try parseElicitationParams(alloc, request.params orelse return error.InvalidInputRequired, wire, limits),
        };
        requests[parsed_count] = .{ .key = key, .payload = payload };
        parsed_count += 1;
    }
    return requests;
}

fn keyLength(alloc: Allocator, token: []const u8) Error!usize {
    var scratch: std.heap.ArenaAllocator = .init(alloc);
    defer scratch.deinit();
    const name = json_decode.parseFromSliceLeaky([]const u8, scratch.allocator(), token, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidInputRequired,
    };
    return name.len;
}

const BoundsFrame = struct {
    object: bool,
    members: usize = 0,
    expect_key: bool = true,
    names: collections.StringArrayMap(void) = .empty,
};

fn scanRequestBounds(alloc: Allocator, text: []const u8, limits: Limits) Error!bool {
    var arena: std.heap.ArenaAllocator = .init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    var scanner: std.json.Scanner = .initCompleteInput(a, text);
    var frames: std.ArrayList(BoundsFrame) = .empty;
    var name: std.ArrayList(u8) = .empty;
    var exceeded = false;
    var scalar_bytes: usize = 0;
    while (true) {
        const token = scanner.next() catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidInputRequired,
        };
        const naming = frames.items.len > 0 and frames.items[frames.items.len - 1].object and
            frames.items[frames.items.len - 1].expect_key;
        switch (token) {
            .end_of_document => return exceeded,
            .object_begin, .array_begin => {
                if (startValue(frames.items, limits)) exceeded = true;
                try frames.append(a, .{ .object = token == .object_begin });
            },
            .object_end, .array_end => {
                const frame = frames.pop() orelse return error.InvalidInputRequired;
                if (frame.members > limits.max_collection_items) exceeded = true;
                endValue(frames.items);
            },
            .partial_string => |piece| {
                scalar_bytes +|= piece.len;
                if (naming) try name.appendSlice(a, piece);
            },
            .partial_string_escaped_1 => |piece| {
                scalar_bytes +|= piece.len;
                if (naming) try name.appendSlice(a, &piece);
            },
            .partial_string_escaped_2 => |piece| {
                scalar_bytes +|= piece.len;
                if (naming) try name.appendSlice(a, &piece);
            },
            .partial_string_escaped_3 => |piece| {
                scalar_bytes +|= piece.len;
                if (naming) try name.appendSlice(a, &piece);
            },
            .partial_string_escaped_4 => |piece| {
                scalar_bytes +|= piece.len;
                if (naming) try name.appendSlice(a, &piece);
            },
            .string => |piece| {
                scalar_bytes +|= piece.len;
                if (naming) {
                    if (frames.items.len == 0) return error.InvalidInputRequired;
                    try name.appendSlice(a, piece);
                    const frame = &frames.items[frames.items.len - 1];
                    if (name.items.len > limits.max_name_bytes) exceeded = true;
                    const added = try frame.names.getOrPut(a, try a.dupe(u8, name.items));
                    if (added.found_existing) return error.InvalidInputRequired;
                    frame.members += 1;
                    frame.expect_key = false;
                    name.clearRetainingCapacity();
                } else {
                    if (startValue(frames.items, limits) or scalar_bytes > limits.max_string_bytes) exceeded = true;
                    endValue(frames.items);
                }
                scalar_bytes = 0;
            },
            .partial_number => |piece| scalar_bytes +|= piece.len,
            .number => |piece| {
                scalar_bytes +|= piece.len;
                if (startValue(frames.items, limits) or scalar_bytes > limits.max_string_bytes) exceeded = true;
                endValue(frames.items);
                scalar_bytes = 0;
            },
            .true, .false, .null => {
                if (startValue(frames.items, limits)) exceeded = true;
                endValue(frames.items);
            },
            .allocated_number, .allocated_string => return error.InvalidInputRequired,
        }
    }
}

fn startValue(frames: []BoundsFrame, limits: Limits) bool {
    if (frames.len > 0 and !frames[frames.len - 1].object) frames[frames.len - 1].members += 1;
    return frames.len + 1 > limits.max_depth;
}

fn endValue(frames: []BoundsFrame) void {
    if (frames.len > 0 and frames[frames.len - 1].object) frames[frames.len - 1].expect_key = true;
}

pub fn parseRequestJsonForWire(
    alloc: Allocator,
    input_requests_json: []const u8,
    wire: elicitation.Wire,
    limits: Limits,
) Error![]InputRequest {
    if (input_requests_json.len > limits.max_json_bytes) return error.MetadataLimitExceeded;
    if (json_depth.exceedsDepth(input_requests_json, server_json_depth.max_server_json_depth)) return error.MetadataLimitExceeded;
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, input_requests_json, .{
        .parse_numbers = false,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidInputRequired,
    };
    defer parsed.deinit();
    try validateJsonBounds(parsed.value, limits, 0);
    return parseRequestMap(alloc, parsed.value, limits, wire);
}

fn parseRequestMap(
    alloc: Allocator,
    value: std.json.Value,
    limits: Limits,
    wire: elicitation.Wire,
) Error![]InputRequest {
    if (value != .object or value.object.count() > limits.max_requests) {
        return error.InvalidInputRequired;
    }
    const requests = try alloc.alloc(InputRequest, value.object.count());
    var parsed_count: usize = 0;
    errdefer {
        for (requests[0..parsed_count]) |*request| request.deinit(alloc);
        alloc.free(requests);
    }

    var iterator = value.object.iterator();
    while (iterator.next()) |entry| {
        if (entry.key_ptr.len == 0 or entry.key_ptr.len > limits.max_name_bytes) {
            return error.InvalidInputRequired;
        }
        const request = entry.value_ptr.*;
        if (request != .object) return error.InvalidInputRequired;
        const method = request.object.get("method") orelse return error.InvalidInputRequired;
        if (method != .string) return error.InvalidInputRequired;

        const key = try std.json.Stringify.valueAlloc(alloc, entry.key_ptr.*, .{});
        errdefer alloc.free(key);
        const payload: RequestPayload = if (std.mem.eql(u8, method.string, "sampling/createMessage"))
            .{ .unsupported = .sampling }
        else if (std.mem.eql(u8, method.string, "roots/list"))
            .{ .unsupported = .roots }
        else if (std.mem.eql(u8, method.string, "elicitation/create"))
            try parseElicitationRequest(alloc, request, limits, wire)
        else
            return error.InvalidInputRequired;
        requests[parsed_count] = .{ .key = key, .payload = payload };
        parsed_count += 1;
    }
    return requests;
}

fn parseElicitationRequest(
    alloc: Allocator,
    request: std.json.Value,
    limits: Limits,
    wire: elicitation.Wire,
) Error!RequestPayload {
    const params = request.object.get("params") orelse return error.InvalidInputRequired;
    if (params != .object) return error.InvalidInputRequired;
    const params_json = try stringifyBounded(alloc, params, limits.max_json_bytes);
    defer alloc.free(params_json);
    return parseElicitationParams(alloc, params_json, wire, limits);
}

fn parseElicitationParams(
    alloc: Allocator,
    params_json: []const u8,
    wire: elicitation.Wire,
    limits: Limits,
) Error!RequestPayload {
    return .{ .elicitation_create = elicitation.parseRequest(
        alloc,
        wire,
        params_json,
        .{
            .max_request_bytes = limits.max_json_bytes,
            .max_response_bytes = limits.max_json_bytes,
            .max_message_bytes = limits.max_string_bytes,
            .max_schema_bytes = limits.max_json_bytes,
            .max_fields = limits.max_collection_items,
            .max_options = limits.max_collection_items,
            .max_name_bytes = limits.max_name_bytes,
            .max_label_bytes = limits.max_string_bytes,
            .max_string_bytes = limits.max_string_bytes,
        },
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.LimitExceeded => return error.MetadataLimitExceeded,
        error.InvalidUrl => return error.InvalidUrl,
        error.InsecureUrl => return error.InsecureUrl,
        error.UnsupportedMode => return error.UnsupportedMode,
        else => return error.InvalidInputRequired,
    } };
}

fn validateJsonBounds(value: std.json.Value, limits: Limits, depth: usize) Error!void {
    if (depth > limits.max_depth) return error.MetadataLimitExceeded;
    switch (value) {
        .string, .number_string => |text| {
            if (text.len > limits.max_string_bytes) return error.MetadataLimitExceeded;
        },
        .array => |array| {
            if (array.items.len > limits.max_collection_items) return error.MetadataLimitExceeded;
            for (array.items) |item| try validateJsonBounds(item, limits, depth + 1);
        },
        .object => |object| {
            if (object.count() > limits.max_collection_items) return error.MetadataLimitExceeded;
            var iterator = object.iterator();
            while (iterator.next()) |entry| {
                if (entry.key_ptr.len > limits.max_name_bytes) return error.MetadataLimitExceeded;
                try validateJsonBounds(entry.value_ptr.*, limits, depth + 1);
            }
        },
        else => {},
    }
}

fn stringifyBounded(
    alloc: Allocator,
    value: std.json.Value,
    max_bytes: usize,
) Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    text_utils.writeJsonCompact(value, &out.writer) catch
        return error.OutOfMemory;
    if (out.written().len > max_bytes) return error.MetadataLimitExceeded;
    return try out.toOwnedSlice();
}
