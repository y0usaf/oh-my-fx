const std = @import("std");
const http_headers = @import("http_headers.zig");
const wire = @import("wire.zig");
const mrtr = @import("mrtr.zig");

pub const max_ttl_ms: u32 = 24 * 60 * 60 * 1000;

pub const Page = struct {
    tools: []const u8,
    next_cursor: ?[]const u8,
    ttl_ms: u32,
};

pub fn parsePage(result: []const u8) wire.DecodeError!Page {
    var found: [3]?[]const u8 = undefined;
    try wire.objectFields(result, &.{ "tools", "nextCursor", "ttlMs" }, &found);
    const cursor = found[1];
    if (cursor) |c| if (c[0] != '"' and !std.mem.eql(u8, c, "null")) return error.InvalidResult;
    const ttl = wire.decimal(found[2] orelse "0") orelse 0;
    return .{
        .tools = found[0] orelse return error.InvalidResult,
        .next_cursor = if (cursor) |c| (if (c[0] == '"') c else null) else null,
        .ttl_ms = @intCast(@min(ttl, max_ttl_ms)),
    };
}

pub const Tool = struct {
    name: []const u8,
    raw: []const u8,
};

pub const List = struct {
    bytes: std.ArrayList(u8) = .empty,
    spans: std.ArrayList(Span) = .empty,
    slots: std.ArrayList(u32) = .empty,

    const Span = struct { raw_start: u32, raw_len: u32, name_start: u32, name_len: u32 };

    pub fn deinit(list: *List, gpa: std.mem.Allocator) void {
        list.bytes.deinit(gpa);
        list.spans.deinit(gpa);
        list.slots.deinit(gpa);
    }

    pub fn clear(list: *List) void {
        list.bytes.clearRetainingCapacity();
        list.spans.clearRetainingCapacity();
        list.slots.clearRetainingCapacity();
    }

    pub fn len(list: *const List) usize {
        return list.spans.items.len;
    }

    pub fn fingerprint(list: *const List) u64 {
        return std.hash.Wyhash.hash(list.spans.items.len, list.bytes.items);
    }

    pub fn get(list: *const List, index: usize) Tool {
        const s = list.spans.items[index];
        return .{
            .name = list.bytes.items[s.name_start..][0..s.name_len],
            .raw = list.bytes.items[s.raw_start..][0..s.raw_len],
        };
    }

    pub fn find(list: *const List, name: []const u8) ?Tool {
        const slots = list.slots.items;
        if (slots.len == 0) return null;
        var at = slotFor(name, slots.len);
        while (slots[at] != 0) : (at = (at + 1) & (slots.len - 1)) {
            const tool = list.get(slots[at] - 1);
            if (std.mem.eql(u8, tool.name, name)) return tool;
        }
        return null;
    }

    fn reserve(list: *List, gpa: std.mem.Allocator) std.mem.Allocator.Error!void {
        const n = list.len() + 1;
        if (n * 2 <= list.slots.items.len) return;
        const size = std.math.ceilPowerOfTwo(usize, @max(16, n * 2)) catch return error.OutOfMemory;
        try list.slots.resize(gpa, size);
        @memset(list.slots.items, 0);
        for (0..list.len()) |i| list.place(i);
    }

    fn place(list: *List, index: usize) void {
        const slots = list.slots.items;
        var at = slotFor(list.get(index).name, slots.len);
        while (slots[at] != 0) at = (at + 1) & (slots.len - 1);
        slots[at] = @intCast(index + 1);
    }

    fn slotFor(name: []const u8, slots: usize) usize {
        return @as(usize, @truncate(std.hash.Wyhash.hash(0, name))) & (slots - 1);
    }
};

pub const Added = struct {
    added: u32 = 0,
    invalid: u32 = 0,
    escaped_name: u32 = 0,
    refused: Dropped = .{},
    repeated_field: u32 = 0,
    unreadable: u32 = 0,
    duplicate: u32 = 0,
    bad_headers: u32 = 0,
    header_limit: u32 = 0,
    first_bad: ?struct { name: []const u8, reason: http_headers.Invalid } = null,

    pub fn dropped(a: Added) Dropped {
        var d: Dropped = .{};
        d.add(.unnamed, a.invalid);
        d.add(.escaped_name, a.escaped_name);
        d.add(.repeated_field, a.repeated_field);
        d.add(.over_limit, a.header_limit);
        d.add(.unusable, a.unreadable);
        d.add(.repeated_name, a.duplicate);
        d.add(.bad_header, a.bad_headers -| a.header_limit);
        d.merge(a.refused);
        return d;
    }
};

pub const AddError = wire.DecodeError || std.mem.Allocator.Error;

fn isEscapedString(raw: []const u8) bool {
    return raw.len >= 2 and raw[0] == '"' and wire.plainString(raw) == null;
}

pub const Drop = enum {
    unnamed,
    escaped_name,
    repeated_field,
    repeated_name,
    bad_header,
    over_limit,
    unusable,

    pub fn words(why: Drop) []const u8 {
        return switch (why) {
            .unnamed => "a name or schema is missing",
            .escaped_name => "a name is written with an escape",
            .repeated_field => "a field is written twice",
            .repeated_name => "a name is used by two tools",
            .bad_header => "an x-mcp-header is not valid",
            .over_limit => "a limit on size or nesting is passed",
            .unusable => "a definition can't be used",
        };
    }
};

pub const Dropped = struct {
    counts: [drop_reasons]u32 = @splat(0),

    const drop_reasons = std.enums.values(Drop).len;

    pub fn add(d: *Dropped, why: Drop, n: u32) void {
        d.counts[@backingInt(why)] +|= n;
    }

    pub fn merge(d: *Dropped, other: Dropped) void {
        for (&d.counts, other.counts) |*mine, theirs| mine.* +|= theirs;
    }

    pub fn total(d: Dropped) u32 {
        var sum: u32 = 0;
        for (d.counts) |n| sum +|= n;
        return sum;
    }

    pub fn single(d: Dropped) ?Drop {
        var found: ?Drop = null;
        for (d.counts, 0..) |n, k| {
            if (n == 0) continue;
            if (found != null) return null;
            found = @fromBackingInt(@intCast(k));
        }
        return found;
    }
};

pub const Refusal = enum {
    error_reply,
    not_complete,
    repeated_field,
    tools_not_a_list,
    unreadable,
    http_status,
    http_unavailable,
    not_json,

    pub fn words(refusal: Refusal) []const u8 {
        return switch (refusal) {
            .error_reply => "the server answered the list with an error",
            .not_complete => "the server's answer was not a finished list",
            .repeated_field => "a field is written twice",
            .tools_not_a_list => "\"tools\" is not a list",
            .unreadable => "the answer is not a readable tool list",
            .http_status, .http_unavailable => "the server answered the list with an HTTP error",
            .not_json => "the list is not valid JSON",
        };
    }

    pub fn text(refusal: Refusal, status: u16, buf: *[text_max]u8) []const u8 {
        if (status == 0) return refusal.words();
        const temporary: []const u8 = switch (refusal) {
            .http_status => "",
            .http_unavailable => ", which is temporary",
            else => return refusal.words(),
        };
        return std.mem.print(buf, "the server answered the list with HTTP {d}{s}", .{ status, temporary }) catch refusal.words();
    }

    pub fn ofStatus(status: u16) Refusal {
        return if (temporaryStatus(status)) .http_unavailable else .http_status;
    }
};

pub const temporary_statuses = [_]u16{ 429, 503 };

fn temporaryStatus(status: u16) bool {
    return std.mem.findScalar(u16, &temporary_statuses, status) != null;
}

pub const text_max = 64;

pub fn refusalOf(err: wire.DecodeError) Refusal {
    return switch (err) {
        error.DuplicateField => .repeated_field,
        error.NotAnArray => .tools_not_a_list,
        else => .unreadable,
    };
}

pub const Judge = struct {
    context: *const anyopaque,
    refuses: *const fn (context: *const anyopaque, raw: []const u8) std.mem.Allocator.Error!?Drop,
};

pub const Store = struct {
    current: List = .{},
    gathering: List = .{},
    cursor: std.ArrayList(u8) = .empty,
    has_cursor: bool = false,
    check_headers: bool = false,
    judge: ?Judge = null,

    pub fn deinit(store: *Store, gpa: std.mem.Allocator) void {
        store.current.deinit(gpa);
        store.gathering.deinit(gpa);
        store.cursor.deinit(gpa);
    }

    pub fn addPage(store: *Store, gpa: std.mem.Allocator, page: Page) AddError!Added {
        var added: Added = .{};
        var elements: wire.Elements = undefined;
        try elements.init(page.tools);
        while (try elements.next()) |raw| {
            var found: [2]?[]const u8 = undefined;
            wire.objectFields(raw, &.{ "name", "inputSchema" }, &found) catch |err| {
                switch (err) {
                    error.DuplicateField => added.repeated_field += 1,
                    else => added.unreadable += 1,
                }
                continue;
            };
            const name_raw = found[0] orelse "";
            const name = wire.plainString(name_raw) orelse "";
            const schema = found[1] orelse "";
            if (schema.len == 0 or schema[0] != '{') {
                added.invalid += 1;
                continue;
            }
            if (name.len == 0) {
                if (isEscapedString(name_raw)) added.escaped_name += 1 else added.invalid += 1;
                continue;
            }
            if (store.judge) |judge| if (try judge.refuses(judge.context, raw)) |why| {
                added.refused.add(why, 1);
                continue;
            };
            if (store.gathering.find(name) != null) {
                added.duplicate += 1;
                continue;
            }
            if (store.check_headers) {
                var annotations: [http_headers.max_annotations]http_headers.Annotation = undefined;
                if (http_headers.annotations(schema, &annotations)) |_| {} else |reason| {
                    added.bad_headers += 1;
                    if (reason == error.TooMany or reason == error.Malformed) added.header_limit += 1;
                    if (added.first_bad == null) added.first_bad = .{ .name = name, .reason = reason };
                    continue;
                }
            }
            const list = &store.gathering;
            const start = list.bytes.items.len;
            if (start + raw.len > std.math.maxInt(u32)) return error.OutOfMemory;
            try list.reserve(gpa);
            try list.spans.ensureUnusedCapacity(gpa, 1);
            try list.bytes.appendSlice(gpa, raw);
            const name_offset = @intFromPtr(name.ptr) - @intFromPtr(raw.ptr);
            list.spans.appendAssumeCapacity(.{
                .raw_start = @intCast(start),
                .raw_len = @intCast(raw.len),
                .name_start = @intCast(start + name_offset),
                .name_len = @intCast(name.len),
            });
            list.place(list.len() - 1);
            added.added += 1;
        }
        store.cursor.clearRetainingCapacity();
        store.has_cursor = page.next_cursor != null;
        if (page.next_cursor) |c| try store.cursor.appendSlice(gpa, c);
        return added;
    }

    pub fn nextCursor(store: *const Store) ?[]const u8 {
        return if (store.has_cursor) store.cursor.items else null;
    }

    pub fn discard(store: *Store) void {
        store.gathering.clear();
        store.has_cursor = false;
    }

    pub fn publish(store: *Store) void {
        std.mem.swap(List, &store.current, &store.gathering);
        store.discard();
    }
};

pub fn writeList(out: *std.Io.Writer, id: wire.RequestId, meta: wire.Meta, cursor: ?[]const u8) wire.EncodeError!void {
    var w: wire.Writer = try .request(out, id, "tools/list", meta);
    if (cursor) |c| {
        try w.field("cursor");
        try w.raw(c);
    }
    try w.end();
}

pub fn writeCall(out: *std.Io.Writer, id: wire.RequestId, meta: wire.Meta, name: []const u8, arguments: ?[]const u8, retry: mrtr.Retry) wire.EncodeError!void {
    var w: wire.Writer = try .request(out, id, "tools/call", meta);
    try w.field("name");
    try w.string(name);
    try w.field("arguments");
    try w.raw(arguments orelse "{}");
    try mrtr.writeRetry(&w, retry);
    try w.end();
}

pub const Call = union(enum) {
    result: struct { content: []const u8, structured: ?[]const u8, is_error: bool },
    input_required: []const u8,
    failure: wire.Failure,
    invalid,
};

pub fn classifyCall(body: @FieldType(wire.Response, "body")) Call {
    switch (body) {
        .failure => |failure| return .{ .failure = failure },
        .result => |result| {
            switch (result.kind) {
                .input_required => return .{ .input_required = result.raw },
                .unrecognized => return .invalid,
                .complete => {},
            }
            var found: [3]?[]const u8 = undefined;
            wire.objectFields(result.raw, &.{ "content", "structuredContent", "isError" }, &found) catch return .invalid;
            const content = found[0] orelse return .invalid;
            const is_error = found[2] orelse "false";
            if (content[0] != '[') return .invalid;
            if (!std.mem.eql(u8, is_error, "true") and !std.mem.eql(u8, is_error, "false")) return .invalid;
            return .{ .result = .{ .content = content, .structured = found[1], .is_error = is_error[0] == 't' } };
        },
    }
}

pub fn suggestsChangedList(call: Call) bool {
    return call == .failure and (call.failure.code == wire.code.method_not_found or call.failure.code == wire.code.invalid_params);
}

const testing = std.testing;
