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

fn refusalOfPage(store: *Store, result: []const u8) !?Refusal {
    const page = parsePage(result) catch |err| return refusalOf(err);
    _ = store.addPage(testing.allocator, page) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => |decode| return refusalOf(decode),
    };
    return null;
}

test "a page fx refuses has one of the fixed reasons, whatever the server wrote" {
    var store: Store = .{};
    defer store.deinit(testing.allocator);
    const cases = [_]struct { []const u8, Refusal }{
        .{ "{\"tools\":7}", .tools_not_a_list },
        .{ "{\"tools\":[],\"tools\":[]}", .repeated_field },
        .{ "{\"tools\":[],\"t\\u006fols\":[]}", .repeated_field },
        .{ "{\"nextCursor\":null}", .unreadable },
        .{ "not json", .unreadable },
        .{ "[]", .unreadable },
    };
    for (cases) |case| {
        const refusal = try refusalOfPage(&store, case[0]);
        try testing.expectEqual(case[1], refusal.?);
    }
    for (std.enums.values(Refusal)) |refusal| {
        const words = refusal.words();
        try testing.expect(words.len > 0 and words.len < 64);
        for (words) |byte| try testing.expect(byte >= ' ' and byte < 0x7f);
    }
    try testing.expectEqual(Refusal.unreadable, refusalOf(error.TooDeep));
}

test "an HTTP status goes into the words as a number, and nothing else does" {
    var buf: [text_max]u8 = undefined;
    try testing.expectEqualStrings("the server answered the list with HTTP 500", Refusal.http_status.text(500, &buf));
    try testing.expectEqualStrings("the server answered the list with HTTP 65535", Refusal.http_status.text(65535, &buf));
    try testing.expectEqualStrings(Refusal.http_status.words(), Refusal.http_status.text(0, &buf));
    for (std.enums.values(Refusal)) |refusal| {
        if (refusal == .http_status or refusal == .http_unavailable) continue;
        try testing.expectEqualStrings(refusal.words(), refusal.text(500, &buf));
    }
    const longest = Refusal.http_status.text(65535, &buf);
    try testing.expect(longest.len <= text_max);
    for (longest) |byte| try testing.expect(byte >= ' ' and byte < 0x7f);
}

test "429 and 503 are refused as temporary, with their number and no other words from the server" {
    var buf: [text_max]u8 = undefined;
    try testing.expectEqual(Refusal.http_unavailable, Refusal.ofStatus(429));
    try testing.expectEqual(Refusal.http_unavailable, Refusal.ofStatus(503));
    for ([_]u16{ 400, 401, 403, 404, 500, 502, 504, 301 }) |status| try testing.expectEqual(Refusal.http_status, Refusal.ofStatus(status));
    try testing.expectEqualStrings("the server answered the list with HTTP 503, which is temporary", Refusal.http_unavailable.text(503, &buf));
    try testing.expectEqualStrings(Refusal.http_unavailable.words(), Refusal.http_unavailable.text(0, &buf));
    const longest = Refusal.http_unavailable.text(65535, &buf);
    try testing.expect(longest.len <= text_max);
    for (longest) |byte| try testing.expect(byte >= ' ' and byte < 0x7f);
}

test "reads a page: tools, an opaque cursor, and the TTL" {
    const page = try parsePage("{\"tools\":[],\"nextCursor\":\"\",\"ttlMs\":300000}");
    try testing.expectEqualStrings("\"\"", page.next_cursor.?);
    try testing.expectEqual(@as(u32, 300000), page.ttl_ms);
    for ([_][]const u8{ "-5", "1.5", "3e5", "\"60\"", "99999999999999999999999" }) |ttl| {
        var buffer: [96]u8 = undefined;
        const result = try std.mem.print(&buffer, "{{\"tools\":[],\"ttlMs\":{s}}}", .{ttl});
        try testing.expectEqual(@as(u32, 0), (try parsePage(result)).ttl_ms);
    }
    try testing.expectEqual(max_ttl_ms, (try parsePage("{\"tools\":[],\"ttlMs\":999999999999}")).ttl_ms);
    try testing.expectEqual(@as(?[]const u8, null), (try parsePage("{\"tools\":[],\"nextCursor\":null}")).next_cursor);
    try testing.expectError(error.InvalidResult, parsePage("{\"nextCursor\":\"a\"}"));
    try testing.expectError(error.InvalidResult, parsePage("{\"tools\":[],\"nextCursor\":7}"));
}

test "a tool result's isError written with an escape is still the server's isError" {
    const failed = classifyCall((try wire.decode("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"content\":[],\"i\\u0073Error\":true}}")).response.body);
    try testing.expect(failed.result.is_error);
    const fine = classifyCall((try wire.decode("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"content\":[],\"i\\u0073Error\":false}}")).response.body);
    try testing.expect(!fine.result.is_error);
    const absent = classifyCall((try wire.decode("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"content\":[]}}")).response.body);
    try testing.expect(!absent.result.is_error);
    const plain = classifyCall((try wire.decode("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"content\":[],\"isError\":true}}")).response.body);
    try testing.expect(plain.result.is_error);
}

test "a page's nextCursor and ttlMs written with escapes are read" {
    const page = try parsePage("{\"tools\":[],\"ne\\u0078tCursor\":\"c2\",\"tt\\u006cMs\":300000}");
    try testing.expectEqualStrings("\"c2\"", page.next_cursor orelse "(no cursor)");
    try testing.expectEqual(@as(u32, 300000), page.ttl_ms);
    try testing.expectEqualStrings("[]", (try parsePage("{\"too\\u006cs\":[]}")).tools);
}

test "gathers valid tools, skipping malformed ones and later duplicates" {
    var store: Store = .{};
    defer store.deinit(testing.allocator);
    const first = try store.addPage(testing.allocator, try parsePage(
        \\{"tools":[{"name":"a","inputSchema":{"type":"object"}},{"name":"","inputSchema":{}},
        \\{"name":"b"},{"name":"c","inputSchema":null},7,{"name":"\u0064","inputSchema":{}},
        \\{"name":"a","inputSchema":{}},{"name":"d","name":"e","inputSchema":{}}],"nextCursor":"p2"}
    ));
    try testing.expectEqual(Added{ .added = 1, .invalid = 3, .escaped_name = 1, .unreadable = 1, .repeated_field = 1, .duplicate = 1 }, first);
    try testing.expectEqualStrings("\"p2\"", store.nextCursor().?);
    const second = try store.addPage(testing.allocator, try parsePage("{\"tools\":[{\"description\":\"x\",\"name\":\"b\",\"inputSchema\":{}},{\"name\":\"a\",\"inputSchema\":{}}]}"));
    try testing.expectEqual(Added{ .added = 1, .duplicate = 1 }, second);
    try testing.expectEqual(@as(?[]const u8, null), store.nextCursor());
    try testing.expectEqual(@as(usize, 0), store.current.len());
    store.publish();
    try testing.expectEqual(@as(usize, 2), store.current.len());
    try testing.expectEqual(@as(usize, 0), store.gathering.len());
    try testing.expectEqualStrings("b", store.current.get(1).name);
    try testing.expectEqualStrings("{\"description\":\"x\",\"name\":\"b\",\"inputSchema\":{}}", store.current.find("b").?.raw);
    try testing.expectEqual(@as(?Tool, null), store.current.find("c"));
    _ = try store.addPage(testing.allocator, try parsePage("{\"tools\":[{\"name\":\"z\",\"inputSchema\":{}}],\"nextCursor\":\"q\"}"));
    store.discard();
    try testing.expectEqual(@as(usize, 0), store.gathering.len());
    try testing.expectEqual(@as(?[]const u8, null), store.nextCursor());
    try testing.expectEqual(@as(usize, 2), store.current.len());
    try testing.expectError(error.NotAnArray, store.addPage(testing.allocator, .{ .tools = "{}", .next_cursor = null, .ttl_ms = 0 }));
}

test "a tool whose inputSchema is missing or no object is skipped and takes no name: a later tool of the name is kept" {
    const skipped = [_][]const u8{
        "{\"name\":\"a\"}",
        "{\"name\":\"a\",\"inputSchema\":null}",
        "{\"name\":\"a\",\"inputSchema\":[]}",
        "{\"name\":\"a\",\"inputSchema\":\"x\"}",
    };
    for (skipped) |bad| {
        var store: Store = .{};
        defer store.deinit(testing.allocator);
        var page: [192]u8 = undefined;
        const text = try std.mem.print(&page, "{{\"tools\":[{s},{{\"name\":\"a\",\"description\":\"the good one\",\"inputSchema\":{{\"type\":\"object\"}}}}]}}", .{bad});
        const added = try store.addPage(testing.allocator, try parsePage(text));
        try testing.expectEqual(Added{ .added = 1, .invalid = 1 }, added);
        store.publish();
        try testing.expect(std.mem.find(u8, store.current.find("a").?.raw, "the good one") != null);
    }
}

const good_echo = "{\"name\":\"echo\",\"description\":\"the good one\",\"inputSchema\":{\"type\":\"object\"}}";

test "a name written with an escape is left out as its own reason, and the tools beside it stay" {
    const cases = [_]struct { name: []const u8, tool: []const u8, escaped_name: u32, invalid: u32 }{
        .{ .name = "an escaped letter", .tool = "{\"name\":\"ec\\u0068o\",\"inputSchema\":{}}", .escaped_name = 1, .invalid = 0 },
        .{ .name = "only a non-ASCII escape", .tool = "{\"name\":\"\\u00e9\",\"inputSchema\":{}}", .escaped_name = 1, .invalid = 0 },
        .{ .name = "an escaped quote", .tool = "{\"name\":\"a\\\"b\",\"inputSchema\":{}}", .escaped_name = 1, .invalid = 0 },
        .{ .name = "an escaped slash", .tool = "{\"name\":\"a\\/b\",\"inputSchema\":{}}", .escaped_name = 1, .invalid = 0 },
        .{ .name = "an empty name", .tool = "{\"name\":\"\",\"inputSchema\":{}}", .escaped_name = 0, .invalid = 1 },
        .{ .name = "no name", .tool = "{\"inputSchema\":{}}", .escaped_name = 0, .invalid = 1 },
        .{ .name = "a name that is no string", .tool = "{\"name\":5,\"inputSchema\":{}}", .escaped_name = 0, .invalid = 1 },
        .{ .name = "a schema that is no object", .tool = "{\"name\":\"x\",\"inputSchema\":[]}", .escaped_name = 0, .invalid = 1 },
        .{ .name = "no schema", .tool = "{\"name\":\"x\"}", .escaped_name = 0, .invalid = 1 },
        .{ .name = "an escaped name and a schema that is no object", .tool = "{\"name\":\"ec\\u0068o\",\"inputSchema\":null}", .escaped_name = 0, .invalid = 1 },
    };
    for (cases) |case| {
        var store: Store = .{};
        defer store.deinit(testing.allocator);
        const page = try testing.allocator.print("{{\"tools\":[{s},{s}]}}", .{ case.tool, good_echo });
        defer testing.allocator.free(page);
        const added = try store.addPage(testing.allocator, try parsePage(page));
        try testing.expectEqual(Added{ .added = 1, .invalid = case.invalid, .escaped_name = case.escaped_name }, added);
        const left = added.dropped();
        try testing.expectEqual(case.escaped_name, left.counts[@backingInt(Drop.escaped_name)]);
        try testing.expectEqual(case.invalid, left.counts[@backingInt(Drop.unnamed)]);
        try testing.expectEqual(case.invalid + case.escaped_name, left.total());
        store.publish();
        try testing.expectEqual(@as(usize, 1), store.current.len());
        try testing.expectEqualStrings("echo", store.current.get(0).name);
        try testing.expectEqualStrings(good_echo, store.current.find("echo").?.raw);
    }
}

test "a tool whose escaped name decodes to the name of a good tool takes no name: the good tool is kept, whatever the order" {
    const escaped_echo = "{\"name\":\"ec\\u0068o\",\"description\":\"the escaped one\",\"inputSchema\":{\"type\":\"object\"}}";
    const orders = [_][]const u8{
        escaped_echo ++ "," ++ good_echo,
        good_echo ++ "," ++ escaped_echo,
    };
    for (orders) |tools_text| {
        var store: Store = .{};
        defer store.deinit(testing.allocator);
        const added = try gatherJudged(&store, tools_text);
        try testing.expectEqual(Added{ .added = 1, .escaped_name = 1 }, added);
        store.publish();
        try testing.expectEqual(@as(usize, 1), store.current.len());
        try testing.expectEqualStrings(good_echo, store.current.find("echo").?.raw);
    }
}

test "an escaped name is left out before the host's reading is asked, and by its own reason when the reading would refuse it" {
    var store: Store = .{ .judge = test_judge };
    defer store.deinit(testing.allocator);
    const added = try gatherJudged(&store, "{\"name\":\"n\\u006fpe\",\"description\":\"nope\",\"inputSchema\":{}}," ++ good_echo);
    try testing.expectEqual(@as(u32, 1), added.added);
    try testing.expectEqual(@as(u32, 1), added.escaped_name);
    try testing.expectEqual(@as(u32, 0), added.refused.total());
}

test "a large list over pages: each tool is found as first listed, and a later one of the same name is skipped" {
    const gpa = testing.allocator;
    var store: Store = .{};
    defer store.deinit(gpa);
    var page: std.Io.Writer.Allocating = .init(gpa);
    defer page.deinit();
    for (0..2) |round| {
        for (0..3) |p| {
            page.clearRetainingCapacity();
            try page.writer.writeAll("{\"tools\":[");
            for (0..3000) |i| {
                const n = if (p == 1 and i % 2 == 0) i else p * 3000 + i;
                if (i > 0) try page.writer.writeByte(',');
                try page.writer.print("{{\"name\":\"t{d}\",\"inputSchema\":{{}},\"page\":{d}}}", .{ n, p });
            }
            try page.writer.writeAll("]}");
            const added = try store.addPage(gpa, try parsePage(page.written()));
            try testing.expectEqual(Added{ .added = if (p == 1) 1500 else 3000, .duplicate = if (p == 1) 1500 else 0 }, added);
        }
        if (round == 0) store.discard() else store.publish();
    }
    try testing.expectEqual(@as(usize, 7500), store.current.len());
    var name: [16]u8 = undefined;
    for (0..9000) |n| {
        const tool = store.current.find(try std.mem.print(&name, "t{d}", .{n}));
        if (n >= 3000 and n < 6000 and n % 2 == 0) {
            try testing.expectEqual(@as(?Tool, null), tool);
            continue;
        }
        const first: u8 = if (n < 3000) '0' else if (n < 6000) '1' else '2';
        try testing.expectEqualStrings(&.{ '"', 'p', 'a', 'g', 'e', '"', ':', first, '}' }, tool.?.raw[tool.?.raw.len - 9 ..]);
    }
    try testing.expectEqual(@as(?Tool, null), store.current.find("t9000"));
    try testing.expectEqual(@as(?Tool, null), store.gathering.find("t0"));
}

test "over HTTP, tools with an invalid x-mcp-header are dropped; the others stay" {
    var store: Store = .{ .check_headers = true };
    defer store.deinit(testing.allocator);
    const page = try parsePage(
        \\{"tools":[{"name":"valid_tool","inputSchema":{"type":"object","properties":{"region":{"type":"string","x-mcp-header":"Region"}}}},
        \\{"name":"invalid_space","inputSchema":{"properties":{"v":{"type":"string","x-mcp-header":"My Region"}}}},
        \\{"name":"invalid_object","inputSchema":{"properties":{"d":{"type":"object","x-mcp-header":"Data"}}}}]}
    );
    const added = try store.addPage(testing.allocator, page);
    try testing.expectEqual(@as(u32, 1), added.added);
    try testing.expectEqual(@as(u32, 2), added.bad_headers);
    try testing.expectEqualStrings("invalid_space", added.first_bad.?.name);
    try testing.expectEqual(error.NotToken, added.first_bad.?.reason);
    var stdio: Store = .{};
    defer stdio.deinit(testing.allocator);
    try testing.expectEqual(@as(u32, 3), (try stdio.addPage(testing.allocator, page)).added);
}

test "a page whose memory runs out leaves the store usable" {
    var failing: std.testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = 1 });
    var store: Store = .{};
    defer store.deinit(failing.allocator());
    try testing.expectError(error.OutOfMemory, store.addPage(failing.allocator(), try parsePage("{\"tools\":[{\"name\":\"a\",\"inputSchema\":{}},{\"name\":\"b\",\"inputSchema\":{}}]}")));
    store.discard();
    try testing.expectEqual(@as(usize, 0), store.gathering.len());
}

test "writes tools/list and tools/call, cursor sent back unchanged" {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try writeList(&out.writer, 4, .{}, "\"a\\\"b\"");
    try out.writer.writeByte('\n');
    try writeCall(&out.writer, 5, .{}, "get_weather", "{\"location\":\"New York\"}", .{});
    try out.writer.writeByte('\n');
    try writeCall(&out.writer, 6, .{}, "noargs", null, .{});
    try testing.expectEqualStrings(
        "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"tools/list\",\"params\":{\"cursor\":\"a\\\"b\"}}\n" ++
            "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"tools/call\",\"params\":{\"name\":\"get_weather\",\"arguments\":{\"location\":\"New York\"}}}\n" ++
            "{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"tools/call\",\"params\":{\"name\":\"noargs\",\"arguments\":{}}}",
        out.written(),
    );
}

test "reads tool call answers" {
    const Case = struct { []const u8, std.meta.Tag(Call), bool };
    const cases = [_]Case{
        .{ "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"ok\"}]}}", .result, false },
        .{ "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"resultType\":\"input_required\",\"inputRequests\":{}}}", .input_required, false },
        .{ "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"resultType\":\"task\"}}", .invalid, false },
        .{ "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"structuredContent\":{}}}", .invalid, false },
        .{ "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"content\":[],\"isError\":\"yes\"}}", .invalid, false },
        .{ "{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-32602,\"message\":\"Unknown tool: x\"}}", .failure, true },
        .{ "{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-32601,\"message\":\"Method not found\"}}", .failure, true },
        .{ "{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-32603,\"message\":\"Internal error\"}}", .failure, false },
    };
    for (cases) |case| {
        const call = classifyCall((try wire.decode(case[0])).response.body);
        try testing.expectEqual(case[1], std.meta.activeTag(call));
        try testing.expectEqual(case[2], suggestsChangedList(call));
    }
    const failed = classifyCall((try wire.decode("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"content\":[],\"structuredContent\":[1,2],\"isError\":true}}")).response.body);
    try testing.expect(failed.result.is_error);
    try testing.expectEqualStrings("[1,2]", failed.result.structured.?);
}

test "what a list leaves out is counted by reason, and every reason has words fx wrote" {
    var d: Dropped = .{};
    try testing.expectEqual(@as(u32, 0), d.total());
    try testing.expectEqual(@as(?Drop, null), d.single());
    d.add(.repeated_name, 2);
    try testing.expectEqual(@as(?Drop, .repeated_name), d.single());
    var more: Dropped = .{};
    more.add(.unnamed, 1);
    d.merge(more);
    try testing.expectEqual(@as(u32, 3), d.total());
    try testing.expectEqual(@as(?Drop, null), d.single());

    const page = (Added{ .invalid = 1, .escaped_name = 16, .repeated_field = 8, .duplicate = 2, .bad_headers = 5, .header_limit = 1, .unreadable = 32 }).dropped();
    try testing.expectEqual(@as(u32, 1), page.counts[@backingInt(Drop.unnamed)]);
    try testing.expectEqual(@as(u32, 16), page.counts[@backingInt(Drop.escaped_name)]);
    try testing.expectEqual(@as(u32, 8), page.counts[@backingInt(Drop.repeated_field)]);
    try testing.expectEqual(@as(u32, 2), page.counts[@backingInt(Drop.repeated_name)]);
    try testing.expectEqual(@as(u32, 4), page.counts[@backingInt(Drop.bad_header)]);
    try testing.expectEqual(@as(u32, 1), page.counts[@backingInt(Drop.over_limit)]);
    try testing.expectEqual(@as(u32, 32), page.counts[@backingInt(Drop.unusable)]);
    try testing.expectEqual(@as(u32, 64), page.total());

    try testing.expectEqualStrings("a field is written twice", Drop.repeated_field.words());
    try testing.expectEqualStrings("a name is used by two tools", Drop.repeated_name.words());
    try testing.expectEqualStrings("a name is written with an escape", Drop.escaped_name.words());
    for (std.enums.values(Drop)) |why| try testing.expect(why.words().len > 0);
}

test "a tool nested past what the header check handles is over a limit, not wrong" {
    const gpa = testing.allocator;
    var schema: std.ArrayList(u8) = .empty;
    defer schema.deinit(gpa);
    try schema.appendSlice(gpa, "{\"tools\":[{\"name\":\"headers\",\"inputSchema\":");
    for (0..70) |_| try schema.appendSlice(gpa, "{\"properties\":{\"a\":");
    try schema.appendSlice(gpa, "{\"type\":\"string\"}");
    for (0..70) |_| try schema.appendSlice(gpa, "}}");
    try schema.appendSlice(gpa, "}]}");
    var store: Store = .{ .check_headers = true };
    defer store.deinit(gpa);
    const added = try store.addPage(gpa, try parsePage(schema.items));
    try testing.expectEqual(@as(u32, 1), added.bad_headers);
    try testing.expectEqual(@as(u32, 1), added.header_limit);
    try testing.expectEqual(@as(u32, 1), added.dropped().counts[@backingInt(Drop.over_limit)]);
    try testing.expectEqual(@as(u32, 0), added.dropped().counts[@backingInt(Drop.bad_header)]);
}

const test_judge: Judge = .{ .context = &test_judge_context, .refuses = refusesNope };
const test_judge_context: u8 = 0;

fn refusesNope(_: *const anyopaque, raw: []const u8) std.mem.Allocator.Error!?Drop {
    if (std.mem.find(u8, raw, "oom") != null) return error.OutOfMemory;
    if (std.mem.find(u8, raw, "nope") != null) return .unusable;
    if (std.mem.find(u8, raw, "huge") != null) return .over_limit;
    return null;
}

const nope_a = "{\"name\":\"a\",\"description\":\"nope\",\"inputSchema\":{}}";
const good_a = "{\"name\":\"a\",\"description\":\"first\",\"inputSchema\":{\"type\":\"object\"}}";
const other_a = "{\"name\":\"a\",\"description\":\"second\",\"inputSchema\":{\"type\":\"object\"}}";

fn gatherJudged(store: *Store, tools_text: []const u8) !Added {
    const gpa = testing.allocator;
    const wrapped = try gpa.print("{{\"tools\":[{s}]}}", .{tools_text});
    defer gpa.free(wrapped);
    return store.addPage(gpa, try parsePage(wrapped));
}

fn expectKept(store: *const Store, description: []const u8, count: usize) !void {
    try testing.expectEqual(count, store.gathering.len());
    try testing.expect(std.mem.find(u8, store.gathering.find("a").?.raw, description) != null);
}

test "a tool the host's reading leaves out takes no name: the first tool that both checks keep is kept, whatever the order" {
    const orders = [_]struct { tools: []const u8, refused: u32, duplicate: u32 }{
        .{ .tools = nope_a ++ "," ++ good_a, .refused = 1, .duplicate = 0 },
        .{ .tools = good_a ++ "," ++ nope_a, .refused = 1, .duplicate = 0 },
        .{ .tools = nope_a ++ "," ++ good_a ++ "," ++ other_a, .refused = 1, .duplicate = 1 },
        .{ .tools = good_a ++ "," ++ nope_a ++ "," ++ other_a, .refused = 1, .duplicate = 1 },
        .{ .tools = good_a ++ "," ++ other_a ++ "," ++ nope_a, .refused = 1, .duplicate = 1 },
        .{ .tools = nope_a ++ "," ++ nope_a ++ "," ++ good_a, .refused = 2, .duplicate = 0 },
    };
    for (orders) |order| {
        var store: Store = .{ .judge = test_judge };
        defer store.deinit(testing.allocator);
        const added = try gatherJudged(&store, order.tools);
        try testing.expectEqual(@as(u32, 1), added.added);
        try testing.expectEqual(@as(u32, order.duplicate), added.duplicate);
        try testing.expectEqual(@as(u32, order.refused), added.refused.counts[@backingInt(Drop.unusable)]);
        try expectKept(&store, "first", 1);
        const left = added.dropped();
        try testing.expectEqual(@as(u32, order.refused), left.counts[@backingInt(Drop.unusable)]);
        try testing.expectEqual(@as(u32, order.duplicate), left.counts[@backingInt(Drop.repeated_name)]);
        try testing.expectEqual(@as(u32, order.refused + order.duplicate), left.total());
    }
}

test "tools the host's reading leaves out on one page leave the name to a good tool of a later page" {
    var store: Store = .{ .judge = test_judge };
    defer store.deinit(testing.allocator);
    const first = try gatherJudged(&store, nope_a);
    try testing.expectEqual(@as(u32, 0), first.added);
    try testing.expectEqual(@as(usize, 0), store.gathering.len());
    const second = try gatherJudged(&store, good_a ++ "," ++ other_a);
    try testing.expectEqual(@as(u32, 1), second.added);
    try testing.expectEqual(@as(u32, 1), second.duplicate);
    try expectKept(&store, "first", 1);
}

test "a store with no judge keeps the first tool of a name that passes the structure check, as before" {
    var store: Store = .{};
    defer store.deinit(testing.allocator);
    const added = try gatherJudged(&store, nope_a ++ "," ++ good_a);
    try testing.expectEqual(@as(u32, 1), added.added);
    try testing.expectEqual(@as(u32, 1), added.duplicate);
    try testing.expectEqual(@as(u32, 0), added.refused.total());
    try expectKept(&store, "nope", 1);
}

test "a tool that fails the structure check keeps its structure reason: the reading is not asked" {
    var store: Store = .{ .judge = test_judge };
    defer store.deinit(testing.allocator);
    const added = try gatherJudged(&store, "{\"name\":\"a\",\"description\":\"nope\"}," ++ "{\"name\":\"a\",\"description\":\"huge\",\"inputSchema\":[]}");
    try testing.expectEqual(@as(u32, 2), added.invalid);
    try testing.expectEqual(@as(u32, 0), added.refused.total());
    try testing.expectEqual(@as(u32, 2), added.dropped().counts[@backingInt(Drop.unnamed)]);
}

test "a reason the host gives is the reason a tool is counted by, over any limit too" {
    var store: Store = .{ .judge = test_judge };
    defer store.deinit(testing.allocator);
    const huge = "{\"name\":\"b\",\"description\":\"huge\",\"inputSchema\":{}}";
    const added = try gatherJudged(&store, huge ++ "," ++ nope_a);
    try testing.expectEqual(@as(u32, 0), added.added);
    try testing.expectEqual(@as(u32, 1), added.dropped().counts[@backingInt(Drop.over_limit)]);
    try testing.expectEqual(@as(u32, 1), added.dropped().counts[@backingInt(Drop.unusable)]);
}

test "a reading that runs out of memory fails the page, as any allocation of the store does" {
    var store: Store = .{ .judge = test_judge };
    defer store.deinit(testing.allocator);
    try testing.expectError(error.OutOfMemory, gatherJudged(&store, good_a ++ ",{\"name\":\"b\",\"description\":\"oom\",\"inputSchema\":{}}"));
}
