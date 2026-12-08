const std = @import("std");
const text_utils = @import("../core/shared/text_utils.zig");
const io_mod = @import("../core/shared/io.zig");
const host_target = @import("../core/hosts/target.zig");
const json_depth = @import("../core/shared/json_depth.zig");

const Allocator = std.mem.Allocator;

pub fn writeJsonStr(s: []const u8, w: *std.Io.Writer) !void {
    try w.writeByte('"');
    for (s) |c| {
        switch (c) {
            '"' => try w.writeAll("\\\""),
            '\\' => try w.writeAll("\\\\"),
            '\n' => try w.writeAll("\\n"),
            '\r' => try w.writeAll("\\r"),
            '\t' => try w.writeAll("\\t"),
            0x08 => try w.writeAll("\\b"),
            0x0c => try w.writeAll("\\f"),
            else => {
                if (c < 0x20) {
                    try w.print("\\u{x:0>4}", .{c});
                } else {
                    try w.writeByte(c);
                }
            },
        }
    }
    try w.writeByte('"');
}

fn writeOneLine(w: *std.Io.Writer, json: []const u8) !void {
    if (std.mem.findScalar(u8, json, '\n') == null and std.mem.findScalar(u8, json, '\r') == null) {
        return w.writeAll(json);
    }
    var rest = json;
    while (std.mem.findAny(u8, rest, "\r\n")) |index| {
        try w.writeAll(rest[0..index]);
        try w.writeByte(' ');
        rest = rest[index + 1 ..];
    }
    try w.writeAll(rest);
}

pub const ErrorCode = struct {
    pub const request_frame_too_large: i64 = -32000;
    pub const parse_error: i64 = -32700;
    pub const invalid_request: i64 = -32600;
    pub const method_not_found: i64 = -32601;
    pub const invalid_params: i64 = -32602;
    pub const crash_loop: i64 = -32001;
    pub const internal_error: i64 = -32603;
    pub const request_cancelled: i64 = -32800;
};

pub const RequestId = union(enum) {
    integer: i64,
    string: []const u8,
    null,

    pub fn fromJson(value: std.json.Value) ?RequestId {
        return switch (value) {
            .integer => |id| .{ .integer = id },
            .string => |id| .{ .string = id },
            .null => .null,
            else => null,
        };
    }

    pub fn eql(self: RequestId, other: RequestId) bool {
        return switch (self) {
            .integer => |value| other == .integer and other.integer == value,
            .string => |value| other == .string and std.mem.eql(u8, value, other.string),
            .null => other == .null,
        };
    }
};

pub const Message = struct {
    id: ?RequestId = null,
    method: []const u8 = "",
    params_raw: ?[]const u8 = null,
    result_raw: ?[]const u8 = null,
    error_raw: ?[]const u8 = null,

    pub fn isResponse(self: Message) bool {
        return self.method.len == 0 and self.id != null and
            (self.result_raw != null or self.error_raw != null);
    }
};

pub const RpcError = struct {
    code: i64,
    message: []const u8,
    data: ?struct {
        code: []const u8,
        model: ?[]const u8 = null,
        capability: ?[]const u8 = null,
    } = null,
    holder_pid: ?i64 = null,
};

pub const Frame = union(enum) {
    message: Message,
    too_deep: TooDeep,
};

pub const TooDeep = union(enum) {
    notification: []u8,
    answer: ?RequestId,
};

pub fn freeTooDeep(alloc: Allocator, too_deep: TooDeep) void {
    switch (too_deep) {
        .notification => |method| alloc.free(method),
        .answer => |id| if (id) |value| freeRequestId(alloc, value),
    }
}

pub fn parseMessage(alloc: Allocator, line: []const u8) !Message {
    return switch (try parseFrame(alloc, line)) {
        .message => |msg| msg,
        .too_deep => |too_deep| {
            freeTooDeep(alloc, too_deep);
            return error.NestingTooDeep;
        },
    };
}

pub fn parseFrame(alloc: Allocator, line: []const u8) !Frame {
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, line, .{}) catch
        return error.ParseError;
    defer parsed.deinit();

    const root = parsed.value;
    if (root != .object) return error.InvalidRequest;

    const msg = buildMessage(alloc, root) catch |err| switch (err) {
        error.NestingTooDeep => return .{ .too_deep = try classifyTooDeep(alloc, root.object) },
        else => return err,
    };
    return .{ .message = msg };
}

fn buildMessage(alloc: Allocator, root: std.json.Value) !Message {
    var msg = Message{};
    errdefer freeMessage(alloc, &msg);

    if (root.object.get("id")) |id_val| {
        switch (id_val) {
            .integer => |n| msg.id = .{ .integer = n },
            .string => |s| msg.id = .{ .string = try alloc.dupe(u8, s) },
            .null => msg.id = .null,
            else => return error.InvalidRequest,
        }
    }

    if (root.object.get("method")) |method_val| {
        switch (method_val) {
            .string => |s| msg.method = try alloc.dupe(u8, s),
            else => return error.InvalidRequest,
        }
    }

    if (root.object.get("params")) |params_val| {
        msg.params_raw = try stringifyValueAlloc(alloc, params_val);
    }

    if (root.object.get("result")) |result_val| {
        msg.result_raw = try stringifyValueAlloc(alloc, result_val);
    }
    if (root.object.get("error")) |error_val| {
        msg.error_raw = try stringifyValueAlloc(alloc, error_val);
    }
    if (msg.result_raw != null and msg.error_raw != null) return error.InvalidRequest;
    if (msg.method.len > 0 and (msg.result_raw != null or msg.error_raw != null)) return error.InvalidRequest;
    if (msg.method.len == 0 and !msg.isResponse()) return error.InvalidRequest;

    return msg;
}

fn classifyTooDeep(alloc: Allocator, object: std.json.ObjectMap) !TooDeep {
    const method = object.get("method") orelse return .{ .answer = null };
    if (method != .string or method.string.len == 0) return .{ .answer = null };
    if (object.get("id") == null and object.get("result") == null and object.get("error") == null) {
        return .{ .notification = try alloc.dupe(u8, method.string) };
    }
    const id = object.get("id") orelse return .{ .answer = null };
    const answer_id: ?RequestId = switch (id) {
        .integer => |n| RequestId{ .integer = n },
        .string => |s| RequestId{ .string = try alloc.dupe(u8, s) },
        else => null,
    };
    return .{ .answer = answer_id };
}

pub const max_value_depth: usize = json_depth.stringify_max_depth;

pub fn exceedsValueDepth(value: std.json.Value) bool {
    return nestsBeyond(value, max_value_depth);
}

fn nestsBeyond(value: std.json.Value, levels: usize) bool {
    switch (value) {
        .array => |array| {
            if (levels == 0) return true;
            for (array.items) |item| {
                if (nestsBeyond(item, levels - 1)) return true;
            }
            return false;
        },
        .object => |object| {
            if (levels == 0) return true;
            for (object.values()) |item| {
                if (nestsBeyond(item, levels - 1)) return true;
            }
            return false;
        },
        else => return false,
    }
}

fn stringifyValueAlloc(alloc: Allocator, value: std.json.Value) ![]u8 {
    if (exceedsValueDepth(value)) return error.NestingTooDeep;
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try text_utils.writeJsonCompact(value, &out.writer);
    return try out.toOwnedSlice();
}

pub fn freeRequestId(alloc: Allocator, id: RequestId) void {
    switch (id) {
        .string => |s| alloc.free(s),
        else => {},
    }
}

pub fn freeMessage(alloc: Allocator, msg: *Message) void {
    if (msg.method.len > 0) alloc.free(msg.method);
    if (msg.params_raw) |p| alloc.free(p);
    if (msg.result_raw) |p| alloc.free(p);
    if (msg.error_raw) |p| alloc.free(p);
    if (msg.id) |id| freeRequestId(alloc, id);
    msg.* = .{};
}

pub const Writer = struct {
    pub const WriteFn = *const fn (?*anyopaque, []const u8) anyerror!void;

    const Callback = struct {
        context: ?*anyopaque,
        write_fn: WriteFn,
    };

    mutex: std.Io.Mutex = .init,
    stdout: std.Io.File,
    callback: ?Callback = null,

    const Frame = union(enum) {
        response: struct {
            id: ?RequestId,
            result_json: []const u8,
        },
        error_response: struct {
            id: ?RequestId,
            err: RpcError,
        },
        notification: struct {
            method: []const u8,
            params_json: []const u8,
        },
        request: struct {
            id: RequestId,
            method: []const u8,
            params_json: []const u8,
        },

        fn write(self: Writer.Frame, w: *std.Io.Writer) !void {
            switch (self) {
                .response => |response| {
                    try w.writeAll("{\"jsonrpc\":\"2.0\",\"id\":");
                    try writeId(w, response.id);
                    try w.writeAll(",\"result\":");
                    try writeOneLine(w, response.result_json);
                    try w.writeAll("}\n");
                },
                .error_response => |response| {
                    try w.writeAll("{\"jsonrpc\":\"2.0\",\"id\":");
                    try writeId(w, response.id);
                    try w.writeAll(",\"error\":{\"code\":");
                    try w.print("{d}", .{response.err.code});
                    try w.writeAll(",\"message\":");
                    try writeJsonStr(response.err.message, w);
                    if (response.err.data != null or response.err.holder_pid != null) {
                        try w.writeAll(",\"data\":{");
                        if (response.err.data) |data| {
                            try w.writeAll("\"code\":");
                            try writeJsonStr(data.code, w);
                            if (data.model) |model| {
                                try w.writeAll(",\"model\":");
                                try writeJsonStr(model, w);
                            }
                            if (data.capability) |capability| {
                                try w.writeAll(",\"capability\":");
                                try writeJsonStr(capability, w);
                            }
                        }
                        if (response.err.holder_pid) |pid| {
                            if (response.err.data != null) try w.writeByte(',');
                            try w.print("\"_meta\":{{\"fx\":{{\"holderPid\":{d}}}}}", .{pid});
                        }
                        try w.writeByte('}');
                    }
                    try w.writeAll("}}\n");
                },
                .notification => |notification| {
                    try w.writeAll("{\"jsonrpc\":\"2.0\",\"method\":");
                    try writeJsonStr(notification.method, w);
                    try w.writeAll(",\"params\":");
                    try writeOneLine(w, notification.params_json);
                    try w.writeAll("}\n");
                },
                .request => |request| {
                    try w.writeAll("{\"jsonrpc\":\"2.0\",\"id\":");
                    try writeId(w, request.id);
                    try w.writeAll(",\"method\":");
                    try writeJsonStr(request.method, w);
                    try w.writeAll(",\"params\":");
                    try writeOneLine(w, request.params_json);
                    try w.writeAll("}\n");
                },
            }
        }
    };

    pub fn init() Writer {
        return .{ .stdout = std.Io.File.stdout() };
    }

    pub fn initCallback(context: ?*anyopaque, write_fn: WriteFn) Writer {
        return .{
            .stdout = std.Io.File.stdout(),
            .callback = .{
                .context = context,
                .write_fn = write_fn,
            },
        };
    }

    pub fn writeResponse(self: *Writer, alloc: Allocator, id: ?RequestId, result_json: []const u8) !void {
        try self.writeFrame(alloc, .{ .response = .{
            .id = id,
            .result_json = result_json,
        } });
    }

    pub fn writeError(self: *Writer, alloc: Allocator, id: ?RequestId, err: RpcError) !void {
        try self.writeFrame(alloc, .{ .error_response = .{
            .id = id,
            .err = err,
        } });
    }

    pub fn writeNotification(self: *Writer, alloc: Allocator, method: []const u8, params_json: []const u8) !void {
        try self.writeFrame(alloc, .{ .notification = .{
            .method = method,
            .params_json = params_json,
        } });
    }

    pub fn writeRequest(self: *Writer, alloc: Allocator, id: RequestId, method: []const u8, params_json: []const u8) !void {
        try self.writeFrame(alloc, .{ .request = .{
            .id = id,
            .method = method,
            .params_json = params_json,
        } });
    }

    fn writeFrame(self: *Writer, alloc: Allocator, frame: Writer.Frame) !void {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();

        try frame.write(&out.writer);

        const slice = try out.toOwnedSlice();
        defer alloc.free(slice);

        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.callback) |callback| {
            try callback.write_fn(callback.context, slice);
        } else {
            try self.stdout.writeStreamingAll(io, slice);
        }
    }

    pub fn writeId(w: *std.Io.Writer, id: ?RequestId) !void {
        if (id) |rid| {
            switch (rid) {
                .integer => |n| try w.print("{d}", .{n}),
                .string => |s| try writeJsonStr(s, w),
                .null => try w.writeAll("null"),
            }
        } else {
            try w.writeAll("null");
        }
    }
};

pub const Reader = struct {
    pub const ReadFn = *const fn (?*anyopaque, []u8) usize;

    pub const frame_resource_byte_limit: usize = 8 * 1024 * 1024;
    pub const LineRead = union(enum) {
        line: []u8,
        overflow,
    };

    read_context: ?*anyopaque = null,
    read_fn: ReadFn,
    buf: [64 * 1024]u8 = undefined,
    grown: ?Grown = null,
    read_ahead_limit: usize = frame_resource_byte_limit,
    pos: usize = 0,
    len: usize = 0,
    fd: ?std.posix.fd_t = null,
    ended: bool = false,

    const Grown = struct { bytes: []u8, alloc: Allocator };

    pub fn init() Reader {
        if (comptime host_target.is_wasm) return .{ .read_fn = readStdin };
        return .{ .read_fn = readStdin, .fd = std.posix.STDIN_FILENO };
    }

    pub fn deinit(self: *Reader) void {
        self.freeGrown();
    }

    pub fn initCallback(context: ?*anyopaque, read_fn: ReadFn) Reader {
        return .{
            .read_context = context,
            .read_fn = read_fn,
        };
    }

    fn initForTesting(context: *anyopaque, read_fn: ReadFn) Reader {
        return initCallback(context, read_fn);
    }

    fn readStdin(_: ?*anyopaque, destination: []u8) usize {
        if (comptime host_target.is_wasm) {
            return std.Io.File.stdin().readStreaming(
                io_mod.getIo(),
                &.{destination},
            ) catch return 0;
        }
        return std.posix.read(std.posix.STDIN_FILENO, destination) catch return 0;
    }

    fn buffer(self: *Reader) []u8 {
        return if (self.grown) |grown| grown.bytes else &self.buf;
    }

    fn freeGrown(self: *Reader) void {
        const grown = self.grown orelse return;
        grown.alloc.free(grown.bytes);
        self.grown = null;
    }

    fn readFromSource(self: *Reader) usize {
        if (self.ended) return 0;
        const count = self.read_fn(self.read_context, self.buffer());
        if (count == 0) self.ended = true;
        return count;
    }

    pub fn unread(self: *const Reader) []const u8 {
        const all: []const u8 = if (self.grown) |grown| grown.bytes else &self.buf;
        return all[self.pos..self.len];
    }

    pub const ReadAhead = enum { read, ended, full };

    pub fn readAhead(self: *Reader, alloc: Allocator) ReadAhead {
        if (self.ended) return .ended;
        if (self.pos > 0) {
            const kept = self.len - self.pos;
            const all = self.buffer();
            @memmove(all[0..kept], all[self.pos..self.len]);
            self.pos = 0;
            self.len = kept;
        }
        if (self.len == self.buffer().len) self.grow(alloc) catch return .full;
        const count = self.read_fn(self.read_context, self.buffer()[self.len..]);
        if (count == 0) {
            self.ended = true;
            return .ended;
        }
        self.len += count;
        return .read;
    }

    fn grow(self: *Reader, alloc: Allocator) error{ OutOfMemory, ReadAheadFull }!void {
        const old = self.buffer();
        if (old.len >= self.read_ahead_limit) return error.ReadAheadFull;
        const bigger = try alloc.alloc(u8, @min(old.len * 2, self.read_ahead_limit));
        @memcpy(bigger[0..self.len], old[0..self.len]);
        self.freeGrown();
        self.grown = .{ .bytes = bigger, .alloc = alloc };
    }

    pub fn readLine(self: *Reader, alloc: Allocator) !?LineRead {
        return self.readLineWithLimit(alloc, frame_resource_byte_limit);
    }

    fn readLineWithLimit(
        self: *Reader,
        alloc: Allocator,
        resource_byte_limit: usize,
    ) !?LineRead {
        var line_buf: std.ArrayList(u8) = .empty;
        defer line_buf.deinit(alloc);
        var overflow = false;

        while (true) {
            if (self.findNewline()) |nl_pos| {
                if (!overflow and !try appendFrameChunk(
                    alloc,
                    &line_buf,
                    self.buffer()[self.pos .. self.pos + nl_pos],
                    resource_byte_limit,
                )) {
                    overflow = true;
                    line_buf.clearAndFree(alloc);
                }
                self.pos += nl_pos + 1;
                if (overflow) return .overflow;
                if (line_buf.items.len == 0) continue;
                return .{ .line = try line_buf.toOwnedSlice(alloc) };
            }

            if (!overflow and self.pos < self.len and !try appendFrameChunk(
                alloc,
                &line_buf,
                self.buffer()[self.pos..self.len],
                resource_byte_limit,
            )) {
                overflow = true;
                line_buf.clearAndFree(alloc);
            }
            self.pos = 0;
            self.freeGrown();
            self.len = self.readFromSource();
            if (self.len == 0) return if (overflow) .overflow else null;
        }
    }

    fn appendFrameChunk(
        alloc: Allocator,
        line_buf: *std.ArrayList(u8),
        chunk: []const u8,
        resource_byte_limit: usize,
    ) !bool {
        const next_len = std.math.add(usize, line_buf.items.len, chunk.len) catch
            return false;
        if (next_len > resource_byte_limit) return false;
        try line_buf.appendSlice(alloc, chunk);
        return true;
    }

    fn findNewline(self: *Reader) ?usize {
        for (self.buffer()[self.pos..self.len], 0..) |c, i| {
            if (c == '\n') return i;
        }
        return null;
    }
};

const ChunkedTestSource = struct {
    bytes: []const u8,
    offset: usize = 0,
    max_chunk: usize,

    fn read(raw: ?*anyopaque, destination: []u8) usize {
        const self: *ChunkedTestSource = @ptrCast(@alignCast(raw.?));
        if (self.offset == self.bytes.len) return 0;
        const remaining = self.bytes.len - self.offset;
        const count = @min(@min(remaining, destination.len), self.max_chunk);
        @memcpy(destination[0..count], self.bytes[self.offset .. self.offset + count]);
        self.offset += count;
        return count;
    }
};

const AfterEndSource = struct {
    chunks: []const []const u8,
    next: usize = 0,

    fn read(raw: ?*anyopaque, destination: []u8) usize {
        const self: *AfterEndSource = @ptrCast(@alignCast(raw.?));
        if (self.next == self.chunks.len) return 0;
        const chunk = self.chunks[self.next];
        self.next += 1;
        @memcpy(destination[0..chunk.len], chunk);
        return chunk.len;
    }
};

const fuzz_text_pieces = [_][]const u8{
    "a",      "Z",        " ",         "\"",       "\\", "\n", "\r", "\t", "\x00", "\x08", "\x1f", "\x7f", "/", "{", "]",
    "\u{e9}", "\u{754c}", "\u{1f600}", "\u{2028}",
};

const FuzzFrameSink = struct {
    alloc: Allocator,
    out: std.ArrayList(u8) = .empty,

    fn write(raw: ?*anyopaque, bytes: []const u8) anyerror!void {
        const self: *FuzzFrameSink = @ptrCast(@alignCast(raw.?));
        try self.out.appendSlice(self.alloc, bytes);
    }
};

fn appendFuzzText(smith: *std.testing.Smith, w: *std.Io.Writer) !void {
    for (0..smith.valueRangeAtMost(u8, 0, 12)) |_| try w.writeAll(fuzz_text_pieces[smith.index(fuzz_text_pieces.len)]);
}

fn appendFuzzJson(alloc: Allocator, smith: *std.testing.Smith, w: *std.Io.Writer, depth: u8) !void {
    const spaces = [_][]const u8{ "", " ", "\n", "\r\n", "\t" };
    try w.writeAll(spaces[smith.index(spaces.len)]);
    switch (smith.valueRangeAtMost(u8, 0, if (depth >= 3) 4 else 6)) {
        0 => try w.writeAll("null"),
        1 => try w.writeAll(if (smith.value(bool)) "true" else "false"),
        2 => try w.print("{d}", .{smith.value(i32)}),
        3, 4 => {
            var text: std.Io.Writer.Allocating = .init(alloc);
            defer text.deinit();
            try appendFuzzText(smith, &text.writer);
            try writeJsonStr(text.written(), w);
        },
        5 => {
            try w.writeByte('[');
            for (0..smith.valueRangeAtMost(u8, 0, 3)) |index| {
                if (index > 0) try w.writeByte(',');
                try appendFuzzJson(alloc, smith, w, depth + 1);
            }
            try w.writeByte(']');
        },
        else => {
            try w.writeByte('{');
            for (0..smith.valueRangeAtMost(u8, 0, 3)) |index| {
                if (index > 0) try w.writeByte(',');
                try w.print("\"k{d}\":", .{index});
                try appendFuzzJson(alloc, smith, w, depth + 1);
            }
            try w.writeByte('}');
        },
    }
    try w.writeAll(spaces[smith.index(spaces.len)]);
}
