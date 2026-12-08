const std = @import("std");
const text_utils = @import("../shared/text_utils.zig");

const ChildStatus = struct {
    status: []const u8,
    err: ?[]const u8 = null,
    tools: usize = 0,
};

pub const ChildStatusReader = struct {
    const max_depth = 32;
    const nesting_bytes = 256;
    const name_capacity = 8;
    const status_capacity = 64;
    const error_capacity = 1024;
    const in_object = 1;
    const in_member = 2;
    const in_element = 3;

    const Member = enum { other, status, err, tools };
    const Part = enum { middle, last };

    nesting: [nesting_bytes]u8 = undefined,
    nesting_alloc: std.heap.FixedBufferAllocator = undefined,
    scanner: std.json.Scanner = undefined,
    unreadable: bool = false,
    ended: bool = false,
    complete: bool = false,
    began: bool = false,
    want_name: bool = false,
    member: Member = .other,
    name: Text(name_capacity) = .{},
    status: Text(status_capacity) = .{},
    status_is_string: bool = false,
    err: Text(error_capacity) = .{},
    err_is_string: bool = false,
    in_tools: bool = false,
    tools: usize = 0,

    pub fn init(self: *ChildStatusReader) void {
        self.* = .{};
        self.nesting_alloc = .init(&self.nesting);
        self.scanner = .initStreaming(self.nesting_alloc.allocator());
    }

    pub fn feed(self: *ChildStatusReader, bytes: []const u8) void {
        if (self.unreadable or self.ended) return;
        self.scanner.feedInput(bytes);
        self.drain();
    }

    pub fn end(self: *ChildStatusReader) void {
        if (self.ended) return;
        self.ended = true;
        if (self.unreadable) return;
        self.scanner.endInput();
        self.drain();
    }

    pub fn result(self: *const ChildStatusReader) error{Unreadable}!ChildStatus {
        if (self.unreadable or !self.complete or !self.status_is_string) return error.Unreadable;
        return .{
            .status = self.status.slice(),
            .err = if (self.err_is_string) self.err.slice() else null,
            .tools = self.tools,
        };
    }

    fn drain(self: *ChildStatusReader) void {
        while (true) {
            const token = self.scanner.next() catch |err| {
                if (err != error.BufferUnderrun) self.unreadable = true;
                return;
            };
            if (token == .end_of_document) {
                self.complete = true;
                return;
            }
            if (!self.take(token, self.scanner.stackHeight())) {
                self.unreadable = true;
                return;
            }
        }
    }

    fn take(self: *ChildStatusReader, token: std.json.Token, height: usize) bool {
        if (height > max_depth) return false;
        if (!self.began) {
            if (token != .object_begin) return false;
            self.began = true;
            self.want_name = true;
            return true;
        }
        switch (token) {
            .object_begin, .array_begin => {
                if (height == in_member) {
                    self.in_tools = self.member == .tools and token == .array_begin;
                } else if (height == in_element and self.in_tools) {
                    self.tools += 1;
                }
            },
            .object_end, .array_end => if (height == in_object) {
                self.in_tools = false;
                self.want_name = true;
            },
            .partial_string => |bytes| self.piece(bytes, height, .middle),
            .partial_string_escaped_1 => |bytes| self.piece(&bytes, height, .middle),
            .partial_string_escaped_2 => |bytes| self.piece(&bytes, height, .middle),
            .partial_string_escaped_3 => |bytes| self.piece(&bytes, height, .middle),
            .partial_string_escaped_4 => |bytes| self.piece(&bytes, height, .middle),
            .string => |bytes| self.piece(bytes, height, .last),
            .number, .true, .false, .null => {
                if (height == in_object) {
                    self.want_name = true;
                } else if (height == in_member and self.in_tools) {
                    self.tools += 1;
                }
            },
            else => {},
        }
        return true;
    }

    fn piece(self: *ChildStatusReader, bytes: []const u8, height: usize, part: Part) void {
        if (height == in_object and self.want_name) {
            self.name.append(bytes);
            if (part == .middle) return;
            self.member = memberNamed(&self.name);
            self.name = .{};
            self.want_name = false;
            switch (self.member) {
                .status => {
                    self.status = .{};
                    self.status_is_string = false;
                },
                .err => {
                    self.err = .{};
                    self.err_is_string = false;
                },
                .tools => {
                    self.tools = 0;
                    self.in_tools = false;
                },
                .other => {},
            }
            return;
        }
        if (height == in_object) {
            switch (self.member) {
                .status => self.status.append(bytes),
                .err => self.err.append(bytes),
                .tools, .other => {},
            }
            if (part == .middle) return;
            if (self.member == .status) self.status_is_string = true;
            if (self.member == .err) self.err_is_string = true;
            self.want_name = true;
            return;
        }
        if (part == .last and height == in_member and self.in_tools) self.tools += 1;
    }

    fn memberNamed(name: *const Text(name_capacity)) Member {
        if (name.full) return .other;
        const text = name.slice();
        if (std.mem.eql(u8, text, "status")) return .status;
        if (std.mem.eql(u8, text, "error")) return .err;
        if (std.mem.eql(u8, text, "tools")) return .tools;
        return .other;
    }
};

fn Text(comptime capacity: usize) type {
    return struct {
        bytes: [capacity + 1]u8 = undefined,
        len: usize = 0,
        full: bool = false,

        fn append(self: *@This(), part: []const u8) void {
            if (self.full) return;
            const n = @min(self.bytes.len - self.len, part.len);
            @memcpy(self.bytes[self.len..][0..n], part[0..n]);
            self.len += n;
            if (self.len <= capacity) return;
            self.full = true;
            self.len = text_utils.utf8BackwardBoundary(&self.bytes, capacity);
        }

        fn slice(self: *const @This()) []const u8 {
            return self.bytes[0..self.len];
        }
    };
}
