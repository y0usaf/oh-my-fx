const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const builtin = @import("builtin");
const io_mod = @import("../shared/io.zig");
const json_depth = @import("../shared/json_depth.zig");
const server_json_depth = @import("../mcp/server_json_depth.zig");
const text_utils = @import("../shared/text_utils.zig");
const terminal_hangup = @import("../shared/terminal_hangup.zig");
const capability_mod = @import("../tooling/mcp_call_capability.zig");
const mcp_call = @import("mcp_call.zig");
const wire = @import("mcp_call_wire.zig");

const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

pub const exit = struct {
    pub const ok: u8 = 0;
    pub const failed: u8 = 1;
    pub const usage: u8 = 2;
    pub const unavailable: u8 = 3;
    pub const busy: u8 = 4;
    pub const denied: u8 = 5;
    pub const tool_error: u8 = 6;
};

pub const Reply = struct {
    header: wire.Header,
    bytes: []const u8,
};

pub const CallError = error{ MalformedReply, UnsupportedReply, ConnectionLost, OutOfMemory, FxBusy };

pub const Command = union(enum) {
    call: struct { tool: []const u8, arguments: ?[]const u8 },
    list: []const u8,
    search: []const u8,
    help: []const u8,
};

pub fn call(
    arena: Allocator,
    io: std.Io,
    socket_path: []const u8,
    token: mcp_call.Token,
    operation: wire.Operation,
) (CallError || std.Io.net.UnixAddress.ConnectError || std.Io.net.UnixAddress.InitError)!Reply {
    const stream = try connect(io, socket_path, capability_mod.roomWaitMs());
    defer stream.close(io);
    var write_buffer: [4096]u8 = undefined;
    var writer = stream.writer(io, &write_buffer);
    wire.writeRequest(&writer.interface, token, operation) catch return error.ConnectionLost;
    writer.interface.flush() catch return error.ConnectionLost;
    var read_buffer: [wire.max_header_bytes]u8 = undefined;
    var reader = stream.reader(io, &read_buffer);
    const line = (reader.interface.takeDelimiter('\n') catch |err| switch (err) {
        error.StreamTooLong => return error.MalformedReply,
        error.ReadFailed => return error.ConnectionLost,
    }) orelse return error.ConnectionLost;
    const header = try wire.parseHeader(arena, line);
    if (header.bytes > capability_mod.max_result_bytes + 64 * 1024) return error.MalformedReply;
    const bytes = reader.interface.readAllocAll(arena, @intCast(header.bytes)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.EndOfStream, error.ReadFailed => return error.ConnectionLost,
    };
    return .{ .header = header, .bytes = bytes };
}

const full_queue_refuses = builtin.target.os.tag.isDarwin();

const connect_pause_ms: u64 = 20;
const max_connect_pause_ms: u64 = 500;

fn connect(io: std.Io, socket_path: []const u8, wait_ms: u32) (std.Io.net.UnixAddress.ConnectError || std.Io.net.UnixAddress.InitError || error{FxBusy})!std.Io.net.Stream {
    const address = try std.Io.net.UnixAddress.init(socket_path);
    if (comptime !full_queue_refuses) return address.connect(io);
    const started_ms = io_mod.awakeMilliTimestamp();
    var pause_ms = connect_pause_ms;
    while (true) {
        return address.connect(io) catch |err| {
            if (err != error.ConnectionRefused) return err;
            if (!bridgeRuns(io, socket_path)) return err;
            const waited_ms = io_mod.awakeMilliTimestamp() - started_ms;
            if (waited_ms >= wait_ms) return error.FxBusy;
            io_mod.sleep(@min(pause_ms, @as(u64, @intCast(@as(i64, wait_ms) - waited_ms))) * std.time.ns_per_ms);
            pause_ms = @min(pause_ms * 2, max_connect_pause_ms);
            continue;
        };
    }
}

fn bridgeRuns(io: std.Io, socket_path: []const u8) bool {
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const live_path = wire.livePath(&buffer, socket_path) orelse return true;
    const live = std.Io.Dir.cwd().openFile(io, live_path, .{}) catch |err| return err != error.FileNotFound;
    defer live.close(io);
    return !(live.tryLock(io, .shared) catch return true);
}

fn readStdinArguments(arena: Allocator, file: std.Io.File) ![]const u8 {
    var stdin_file = file;
    var reader_err: ?anyerror = null;
    const text = io_mod.readFileToEndWithReaderErr(arena, &stdin_file, wire.max_request_bytes + 1, &reader_err) catch |e| switch (e) {
        error.StreamTooLong => return e,
        else => {
            if (terminal_hangup.lineReadGone(file.handle, e, reader_err)) return error.TerminalHungUp;
            return e;
        },
    };
    if (text.len == 0 and terminal_hangup.terminalInputGone(file.handle)) return error.TerminalHungUp;
    return text;
}

fn readArguments(arena: Allocator, err: *Writer, arguments: ?[]const u8) !?[]const u8 {
    const arguments_json = blk: {
        const raw = arguments orelse break :blk "{}";
        if (!std.mem.eql(u8, raw, "-")) break :blk raw;
        break :blk readStdinArguments(arena, std.Io.File.stdin()) catch |e| switch (e) {
            error.StreamTooLong => {
                try fmt_rt.print(err, "fx mcp call: the arguments on stdin are larger than {d} bytes.\n", .{wire.max_request_bytes});
                return null;
            },
            else => return e,
        };
    };
    if (json_depth.exceedsDepth(arguments_json, wire.max_arguments_depth)) {
        try fmt_rt.print(err, "fx mcp call: the arguments nest deeper than {d} levels.\n", .{wire.max_arguments_depth});
        return null;
    }
    if (!(try isJsonObject(arena, arguments_json))) {
        try err.writeAll("fx mcp call: the arguments must be one JSON object, such as '{\"team\":\"ENG\"}'.\n");
        return null;
    }
    return arguments_json;
}

pub fn run(arena: Allocator, io: std.Io, out: *Writer, err: *Writer, command: Command) !u8 {
    const operation: wire.Operation = switch (command) {
        .call => |value| .{ .call = .{
            .tool = value.tool,
            .arguments_json = (try readArguments(arena, err, value.arguments)) orelse return exit.usage,
            .cwd = io_mod.realpathAlloc(arena, ".") catch null,
        } },
        .list => |server| .{ .list = server },
        .search => |query| .{ .search = query },
        .help => |tool| .{ .help = tool },
    };
    const socket_path = io_mod.getenv(wire.socket_env) orelse return unavailable(err);
    const token = wire.parseToken(io_mod.getenv(wire.token_env) orelse "") orelse return unavailable(err);

    const reply = call(arena, io, socket_path, token, operation) catch |e| switch (e) {
        error.OutOfMemory => return e,
        error.UnsupportedReply => {
            try err.writeAll("fx mcp call: the running fx session is another fx version. Run the fx that started the session, or restart the session with this one.\n");
            return exit.unavailable;
        },
        error.FxBusy => {
            try err.writeAll("fx mcp call: fx did not take this call within ");
            try capability_mod.formatWait(capability_mod.roomWaitMs(), err);
            try err.print(": it already had {d} fx mcp call requests open in this process and a full queue, or it stopped answering. Nothing ran; run it again when its calls finish.\n", .{mcp_call.max_entries});
            return exit.busy;
        },
        error.ConnectionLost, error.MalformedReply => {
            try err.print("fx mcp call: the connection to fx was lost ({s}). The call may have run; check its effect before running it again.\n", .{@errorName(e)});
            return exit.failed;
        },
        else => return commandEndedOrExited(err, e),
    };
    return printReply(arena, io, out, err, operation, reply);
}

fn printReply(arena: Allocator, io: std.Io, out: *Writer, err: *Writer, operation: wire.Operation, reply: Reply) !u8 {
    const tool = operation.subject();
    switch (reply.header.status) {
        .ok => {
            try out.writeAll(reply.bytes);
            if (operation == .call and !stdoutIsTerminal(io)) {
                try err.print("fx mcp call: {s}\n", .{try shapeSummary(arena, reply.bytes)});
            }
            return exit.ok;
        },
        .tool_error => {
            try err.print("fx mcp call: {f} returned an error:\n", .{text_utils.terminalSafe(tool)});
            try writeTerminalSafeLine(arena, err, reply.bytes);
            return exit.tool_error;
        },
        .failed => {
            try err.writeAll("fx mcp call: ");
            try writeTerminalSafeLine(arena, err, reply.bytes);
            return exit.failed;
        },
        .denied => {
            try err.print("fx mcp call: {f} did not run. ", .{text_utils.terminalSafe(tool)});
            try writeTerminalSafeLine(arena, err, reply.bytes);
            return exit.denied;
        },
        .refused => {
            try err.writeAll("fx mcp call: ");
            try writeTerminalSafeLine(arena, err, reply.bytes);
            return if (reply.header.reason == .busy) exit.busy else if (reply.header.reason == .malformed or reply.header.reason == .too_large) exit.usage else exit.unavailable;
        },
    }
}

fn stdoutIsTerminal(io: std.Io) bool {
    return std.Io.File.stdout().isTty(io) catch false;
}

const max_summary_chars = 1500;
const max_shape_depth = 8;
const max_hint_values = 8;
const max_hint_value_bytes = 32;

pub fn shapeSummary(arena: Allocator, bytes: []const u8) Allocator.Error![]const u8 {
    if (bytes.len == 0) return "wrote 0 bytes";
    if (json_depth.exceedsDepth(bytes, server_json_depth.max_server_json_depth)) {
        return arena.print("wrote {d} bytes, nested more than {d} levels deep", .{ bytes.len, server_json_depth.max_server_json_depth });
    }
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{}) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            const lines = std.mem.countScalar(u8, bytes, '\n') + @intFromBool(bytes[bytes.len - 1] != '\n');
            return arena.print("wrote {d} bytes of text in {d} lines", .{ bytes.len, lines });
        },
    };
    var buffer: [max_summary_chars]u8 = undefined;
    var shape: Writer = .fixed(&buffer);
    const whole = if (describeShape(&shape, value, 0, &.{})) |_| true else |_| false;
    var text = shape.buffered();
    while (!std.unicode.utf8ValidateSlice(text)) text = text[0 .. text.len - 1];
    return arena.print("wrote {d} bytes of JSON: {s}{s}", .{ bytes.len, text, if (whole) "" else "…" });
}

fn describeShape(w: *Writer, value: std.json.Value, depth: u8, siblings: []const std.json.Value) Writer.Error!void {
    if (depth >= max_shape_depth) return w.writeAll("…");
    switch (value) {
        .null => try w.writeAll("null"),
        .bool => try w.writeAll("boolean"),
        .integer, .float, .number_string => try w.writeAll("number"),
        .string => try w.writeAll("string"),
        .array => |items| {
            if (items.items.len == 0) return w.writeAll("[]");
            try w.print("[{d} × ", .{items.items.len});
            try describeShape(w, items.items[0], depth + 1, items.items);
            try w.writeAll("]");
        },
        .object => |object| {
            try w.writeAll("{");
            var it = object.iterator();
            var index: usize = 0;
            while (it.next()) |entry| : (index += 1) {
                if (index > 0) try w.writeAll(", ");
                try writeKey(w, entry.key_ptr.*);
                var hint_buffer: [max_hint_values][]const u8 = undefined;
                if (repeatedValues(siblings, entry.key_ptr.*, &hint_buffer)) |values| {
                    try w.writeAll(": ");
                    for (values, 0..) |hint, hint_index| {
                        if (hint_index > 0) try w.writeAll("|");
                        try text_utils.writeJsonCompact(hint, w);
                    }
                } else if (depth < 2) {
                    try w.writeAll(": ");
                    try describeShape(w, entry.value_ptr.*, depth + 1, &.{});
                }
            }
            try w.writeAll("}");
        },
    }
}

fn writeKey(w: *Writer, key: []const u8) Writer.Error!void {
    const plain = key.len > 0 and for (key) |byte| {
        if (byte < 0x20 or byte == 0x7f or std.mem.findScalar(u8, "\"\\,:{}[]|", byte) != null) break false;
    } else true;
    if (plain) return w.writeAll(key);
    return text_utils.writeJsonCompact(key, w);
}

fn repeatedValues(items: []const std.json.Value, key: []const u8, out: *[max_hint_values][]const u8) ?[]const []const u8 {
    var distinct: usize = 0;
    var seen: usize = 0;
    for (items) |item| {
        if (item != .object) continue;
        const field = item.object.get(key) orelse continue;
        switch (field) {
            .null => continue,
            .string => |text| {
                if (text.len > max_hint_value_bytes) return null;
                seen += 1;
                for (out[0..distinct]) |known| {
                    if (std.mem.eql(u8, known, text)) break;
                } else {
                    if (distinct == max_hint_values) return null;
                    out[distinct] = text;
                    distinct += 1;
                }
            },
            else => return null,
        }
    }
    if (distinct == 0 or distinct >= seen) return null;
    return out[0..distinct];
}

fn unavailable(err: *Writer) !u8 {
    try err.writeAll("fx mcp call: no running fx shell command to reach. It works only in a command that fx's shell tool runs, until that command ends.\n");
    return exit.unavailable;
}

fn commandEndedOrExited(err: *Writer, cause: anyerror) !u8 {
    try err.print("fx mcp call: cannot reach fx ({s}). The command that ran this call has ended, or fx has exited.\n", .{@errorName(cause)});
    return exit.unavailable;
}

fn writeLine(w: *Writer, text: []const u8) !void {
    try w.writeAll(text);
    if (!std.mem.endsWith(u8, text, "\n")) try w.writeByte('\n');
}

fn writeTerminalSafeLine(arena: Allocator, w: *Writer, text: []const u8) !void {
    var safe: std.ArrayList(u8) = .empty;
    try text_utils.appendTerminalSafeText(arena, &safe, text);
    try writeLine(w, safe.items);
}

fn isJsonObject(arena: Allocator, text: []const u8) Allocator.Error!bool {
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    return value == .object;
}

const TestBridgeDir = struct {
    dir: []u8,
    socket: []u8,
    live: []u8,

    fn make(io: std.Io) !TestBridgeDir {
        var suffix: [8]u8 = undefined;
        io.random(&suffix);
        const dir = try std.testing.allocator.print("/tmp/fxmc-{s}", .{std.fmt.bytesToHex(suffix, .lower)});
        errdefer std.testing.allocator.free(dir);
        try std.Io.Dir.cwd().createDir(io, dir, .fromMode(0o700));
        const socket = try std.testing.allocator.print("{s}/s", .{dir});
        errdefer std.testing.allocator.free(socket);
        const live = try std.testing.allocator.print("{s}/{s}", .{ dir, wire.live_file });
        return .{ .dir = dir, .socket = socket, .live = live };
    }

    fn remove(self: TestBridgeDir, io: std.Io) void {
        std.Io.Dir.cwd().deleteTree(io, self.dir) catch {};
        std.testing.allocator.free(self.live);
        std.testing.allocator.free(self.socket);
        std.testing.allocator.free(self.dir);
    }
};
