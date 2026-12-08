const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const capability_mod = @import("../tooling/mcp_call_capability.zig");
const mcp_call = @import("mcp_call.zig");
const json_depth = @import("../shared/json_depth.zig");
const server_json_depth = @import("../mcp/server_json_depth.zig");
const text_utils = @import("../shared/text_utils.zig");

const Allocator = std.mem.Allocator;

pub const socket_env = "FX_MCP_CALL_SOCKET";
pub const token_env = "FX_MCP_CALL_TOKEN";
pub const live_file = "live";

pub fn livePath(buffer: []u8, socket_path: []const u8) ?[]const u8 {
    const dir = std.Io.Dir.path.dirname(socket_path) orelse return null;
    var writer: std.Io.Writer = .fixed(buffer);
    fmt_rt.print(&writer, "{s}/{s}", .{ dir, live_file }) catch return null;
    return writer.buffered();
}

pub const max_request_bytes: usize = 1024 * 1024;
pub const max_header_bytes: usize = 4 * 1024;
pub const max_arguments_depth: usize = server_json_depth.max_server_json_depth;
pub const max_request_depth: usize = max_arguments_depth + 1;

pub const token_hex_len = 2 * @sizeOf(mcp_call.Token);

pub fn tokenHex(token: mcp_call.Token) [token_hex_len]u8 {
    return std.fmt.bytesToHex(token, .lower);
}

pub fn parseToken(hex: []const u8) ?mcp_call.Token {
    if (hex.len != token_hex_len) return null;
    var token: mcp_call.Token = undefined;
    _ = std.fmt.hexToBytes(&token, hex) catch return null;
    return token;
}

pub const Operation = union(enum) {
    call: struct { tool: []const u8, arguments_json: []const u8, cwd: ?[]const u8 = null },
    list: []const u8,
    search: []const u8,
    help: []const u8,

    pub fn lookup(self: Operation) ?capability_mod.Lookup {
        return switch (self) {
            .call => null,
            .list => |server| .{ .list = server },
            .search => |query| .{ .search = query },
            .help => |tool| .{ .help = tool },
        };
    }

    pub fn subject(self: Operation) []const u8 {
        return switch (self) {
            .call => |value| value.tool,
            .list, .search, .help => |text| text,
        };
    }
};

pub const Request = struct {
    version: u32,
    token: ?mcp_call.Token,
    operation: Operation,
};

pub const RequestError = error{ MalformedRequest, OutOfMemory };

pub fn parseRequest(arena: Allocator, line: []const u8) RequestError!Request {
    if (json_depth.exceedsDepth(line, max_request_depth)) return error.MalformedRequest;
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena, line, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.MalformedRequest,
    };
    if (value != .object) return error.MalformedRequest;
    const object = value.object;
    const version = object.get("v") orelse return error.MalformedRequest;
    if (version != .integer or version.integer < 0 or version.integer > std.math.maxInt(u32)) return error.MalformedRequest;
    const token = object.get("token") orelse return error.MalformedRequest;
    if (token != .string) return error.MalformedRequest;
    const op = object.get("op") orelse return error.MalformedRequest;
    if (op != .string) return error.MalformedRequest;
    const kind = std.meta.stringToEnum(std.meta.Tag(Operation), op.string) orelse return error.MalformedRequest;
    const operation: Operation = switch (kind) {
        .call => blk: {
            const arguments = object.get("arguments") orelse return error.MalformedRequest;
            if (arguments != .object) return error.MalformedRequest;
            var out: std.Io.Writer.Allocating = .init(arena);
            text_utils.writeJsonCompact(arguments, &out.writer) catch return error.OutOfMemory;
            const cwd: ?[]const u8 = if (object.get("cwd")) |cwd_value| switch (cwd_value) {
                .string => |text| if (text.len > 0) text else return error.MalformedRequest,
                else => return error.MalformedRequest,
            } else null;
            break :blk .{ .call = .{ .tool = try nonEmptyString(object, "tool"), .arguments_json = out.written(), .cwd = cwd } };
        },
        .list => .{ .list = try nonEmptyString(object, "server") },
        .search => .{ .search = try nonEmptyString(object, "query") },
        .help => .{ .help = try nonEmptyString(object, "tool") },
    };
    return .{
        .version = @intCast(version.integer),
        .token = parseToken(token.string),
        .operation = operation,
    };
}

fn nonEmptyString(object: std.json.ObjectMap, key: []const u8) RequestError![]const u8 {
    const value = object.get(key) orelse return error.MalformedRequest;
    if (value != .string or value.string.len == 0) return error.MalformedRequest;
    return value.string;
}

pub fn writeRequest(writer: *std.Io.Writer, token: mcp_call.Token, operation: Operation) std.Io.Writer.Error!void {
    const hex = tokenHex(token);
    try fmt_rt.print(writer, "{{\"v\":{d},\"token\":\"{s}\",\"op\":\"{s}\"", .{ mcp_call.protocol_version, &hex, @tagName(operation) });
    switch (operation) {
        .call => |value| {
            try writer.writeAll(",\"tool\":");
            try text_utils.writeJsonCompact(value.tool, writer);
            try writer.writeAll(",\"arguments\":");
            try writer.writeAll(value.arguments_json);
            if (value.cwd) |cwd| try writeField(writer, "cwd", cwd);
        },
        .list => |server| try writeField(writer, "server", server),
        .search => |query| try writeField(writer, "query", query),
        .help => |tool| try writeField(writer, "tool", tool),
    }
    try writer.writeAll("}\n");
}

fn writeField(writer: *std.Io.Writer, comptime key: []const u8, text: []const u8) std.Io.Writer.Error!void {
    try writer.writeAll(",\"" ++ key ++ "\":");
    try text_utils.writeJsonCompact(text, writer);
}

pub const Status = enum { ok, tool_error, failed, denied, refused };

pub const Reason = enum {
    closed,
    unauthorized,
    unsupported_version,
    busy,
    malformed,
    too_large,

    pub fn fromRefusal(refusal: mcp_call.Refusal) Reason {
        return switch (refusal) {
            .closed => .closed,
            .unauthorized => .unauthorized,
            .unsupported_version => .unsupported_version,
            .busy => .busy,
        };
    }
};

pub const Header = struct {
    status: Status,
    reason: ?Reason = null,
    bytes: u64,
};

pub fn writeHeader(writer: *std.Io.Writer, header: Header) std.Io.Writer.Error!void {
    try fmt_rt.print(writer, "{{\"v\":{d},\"status\":\"{s}\"", .{ mcp_call.protocol_version, @tagName(header.status) });
    if (header.reason) |reason| try fmt_rt.print(writer, ",\"reason\":\"{s}\"", .{@tagName(reason)});
    try fmt_rt.print(writer, ",\"bytes\":{d}}}\n", .{header.bytes});
}

pub const HeaderError = error{ MalformedReply, UnsupportedReply, OutOfMemory };

pub fn parseHeader(arena: Allocator, line: []const u8) HeaderError!Header {
    if (json_depth.exceeds(line)) return error.MalformedReply;
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena, line, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.MalformedReply,
    };
    if (value != .object) return error.MalformedReply;
    const version = value.object.get("v") orelse return error.MalformedReply;
    if (version != .integer) return error.MalformedReply;
    if (version.integer != mcp_call.protocol_version) return error.UnsupportedReply;
    const status = value.object.get("status") orelse return error.MalformedReply;
    if (status != .string) return error.MalformedReply;
    const bytes = value.object.get("bytes") orelse return error.MalformedReply;
    if (bytes != .integer or bytes.integer < 0) return error.MalformedReply;
    const reason: ?Reason = if (value.object.get("reason")) |raw| blk: {
        if (raw != .string) return error.MalformedReply;
        break :blk std.meta.stringToEnum(Reason, raw.string) orelse return error.MalformedReply;
    } else null;
    return .{
        .status = std.meta.stringToEnum(Status, status.string) orelse return error.MalformedReply,
        .reason = reason,
        .bytes = @intCast(bytes.integer),
    };
}
