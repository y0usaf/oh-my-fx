const std = @import("std");
const ledger = @import("ledger.zig");

const Allocator = std.mem.Allocator;

pub const TextSink = struct {
    context: *anyopaque,
    write_fn: *const fn (context: *anyopaque, chunk: []const u8) void,
    asked_fn: ?*const fn (context: *anyopaque) void = null,

    pub fn write(self: TextSink, chunk: []const u8) void {
        self.write_fn(self.context, chunk);
    }

    pub fn asked(self: TextSink) void {
        if (self.asked_fn) |tell| tell(self.context);
    }
};

pub const Sink = struct {
    context: *anyopaque,
    written_fn: *const fn (context: *anyopaque, percent: u8) void,
    asked_fn: ?*const fn (context: *anyopaque) void = null,
};

const section_count = @typeInfo(ledger.Section).@"enum".field_names.len;

const line_start_bytes = 64;

const call_weight = 3;

pub const Counter = struct {
    sink: ?Sink = null,
    total_tools: usize = 0,
    total_sections: usize = section_count - 1,
    tools_before: usize = 0,
    first_tool: usize = 0,
    covered: []bool = &.{},
    covered_count: usize = 0,
    sections_count: bool = false,
    seen: [section_count]bool = @splat(false),
    seen_count: usize = 0,
    line: [line_start_bytes]u8 = undefined,
    line_len: usize = 0,
    line_read: bool = false,
    reported: u8 = 0,

    pub fn begin(self: *Counter, tools: usize, folds: bool) void {
        self.total_tools = tools;
        self.total_sections = if (folds) section_count else section_count - 1;
    }

    pub fn startPart(self: *Counter, covered: []bool, first_tool: usize, last: bool) void {
        @memset(covered, false);
        self.covered = covered;
        self.covered_count = 0;
        self.first_tool = first_tool;
        self.sections_count = last;
        self.seen = @splat(false);
        self.seen_count = 0;
        self.total_tools = @max(self.total_tools, self.tools_before + covered.len);
        self.endLine();
    }

    pub fn endPart(self: *Counter) void {
        self.tools_before += self.covered.len;
        self.covered = &.{};
        self.covered_count = 0;
        self.endLine();
    }

    pub fn textSink(self: *Counter) TextSink {
        return .{ .context = self, .write_fn = writeChunk, .asked_fn = requestAsked };
    }

    fn writeChunk(context: *anyopaque, chunk: []const u8) void {
        const self: *Counter = @ptrCast(@alignCast(context));
        self.feed(chunk);
    }

    fn requestAsked(context: *anyopaque) void {
        const self: *Counter = @ptrCast(@alignCast(context));
        if (self.sink) |sink| if (sink.asked_fn) |tell| tell(sink.context);
    }

    pub fn feed(self: *Counter, chunk: []const u8) void {
        for (chunk) |byte| {
            if (byte == '\n') {
                self.endLine();
                continue;
            }
            if (self.line_read) continue;
            self.line[self.line_len] = byte;
            self.line_len += 1;
            if (self.line_len == self.line.len) {
                self.readLine(true);
            } else if (byte == ':') {
                self.readLine(false);
            }
        }
        const now = self.percent();
        if (now <= self.reported) return;
        self.reported = now;
        if (self.sink) |sink| sink.written_fn(sink.context, now);
    }

    pub fn percent(self: *const Counter) u8 {
        const calls = self.total_tools * call_weight;
        const sections = @max(self.total_sections * call_weight, self.total_tools);
        const done = (self.tools_before + self.covered_count) * call_weight + sections * self.seen_count / self.total_sections;
        return @intCast(done * 100 / (calls + sections));
    }

    fn endLine(self: *Counter) void {
        if (!self.line_read and self.line_len > 0) self.readLine(true);
        self.line_len = 0;
        self.line_read = false;
    }

    fn readLine(self: *Counter, last_try: bool) void {
        var buffer: [line_start_bytes]u8 = undefined;
        var arena: std.heap.FixedBufferAllocator = .init(&buffer);
        const start = ledger.lineStart(arena.allocator(), self.line[0..self.line_len]) catch null;
        if (start == null and !last_try) return;
        self.line_read = true;
        switch (start orelse return) {
            .tools => |tools| self.cover(tools.first, tools.last),
            .section => |section| self.see(section),
        }
    }

    fn see(self: *Counter, section: ledger.Section) void {
        if (!self.sections_count) return;
        if (section == .earlier and self.total_sections < section_count) return;
        const index = @backingInt(section);
        if (self.seen[index]) return;
        self.seen[index] = true;
        self.seen_count += 1;
    }

    fn cover(self: *Counter, first: usize, last: usize) void {
        const len = self.covered.len;
        if (len == 0 or last < self.first_tool) return;
        const from = @max(first, self.first_tool) - self.first_tool;
        if (from >= len) return;
        const to = @min(last - self.first_tool, len - 1);
        for (self.covered[from .. to + 1]) |*flag| {
            if (flag.*) continue;
            flag.* = true;
            self.covered_count += 1;
        }
    }
};

const testing = std.testing;

const Reports = struct {
    values: [128]u8 = undefined,
    len: usize = 0,

    fn sink(self: *Reports) Sink {
        return .{ .context = self, .written_fn = record };
    }

    fn record(context: *anyopaque, value: u8) void {
        const self: *Reports = @ptrCast(@alignCast(context));
        if (self.len < self.values.len) self.values[self.len] = value;
        self.len += 1;
    }
};
