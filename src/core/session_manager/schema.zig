const std = @import("std");

pub const version: u32 = 1;

pub const Kind = enum {
    session_created,
    turn_started,
    item,
    compacted,
    turn_committed,
    turn_interrupted,
    set,
    child_spawned,
    child_finished,
    snapshot,
    closed,
    input_accepted,
    input_delivered,
    input_withdrawn,
    turn_cancelling,
};

pub const Header = struct {
    v: u32,
    seq: u64,
    ts_ms: u64,
    kind_name: []const u8,
    kind: ?Kind,
    len: usize,
};

const HeaderError = error{BadHeader};

const max_kind_name_bytes = 32;

pub fn appendHeader(
    gpa: std.mem.Allocator,
    out: *std.ArrayList(u8),
    seq: u64,
    ts_ms: u64,
    kind: Kind,
) error{OutOfMemory}!void {
    try out.print(gpa, "{{\"v\":{d},\"seq\":{d},\"ts\":{d},\"kind\":\"{s}\"", .{
        version, seq, ts_ms, @tagName(kind),
    });
}

pub fn parseHeader(line: []const u8) HeaderError!Header {
    var p: Cursor = .{ .bytes = line };
    try p.literal("{\"v\":");
    const v = try p.uint(u32);
    try p.literal(",\"seq\":");
    const seq = try p.uint(u64);
    try p.literal(",\"ts\":");
    const ts_ms = try p.uint(u64);
    try p.literal(",\"kind\":\"");
    const name_start = p.at;
    while (p.at < line.len and isKindChar(line[p.at])) p.at += 1;
    const name = line[name_start..p.at];
    try p.literal("\"");
    if (v == 0 or seq == 0) return error.BadHeader;
    if (name.len == 0 or name.len > max_kind_name_bytes) return error.BadHeader;
    return .{
        .v = v,
        .seq = seq,
        .ts_ms = ts_ms,
        .kind_name = name,
        .kind = std.meta.stringToEnum(Kind, name),
        .len = p.at,
    };
}

fn isKindChar(c: u8) bool {
    return (c >= 'a' and c <= 'z') or c == '_';
}

pub const Role = enum { root, child };
pub const Host = enum { app, ask, acp, sdk, child };
pub const Reason = enum { cancel, failed, closed, crash };
pub const Outcome = enum { ok, failed, cancelled, interrupted, lost };
pub const SetKey = enum { prefs, title, permissions, usage, workspace, language, client_prompt, tool_identities, moved_files, compaction_records, v1_source };

pub const ForkOrigin = struct { id: []const u8, seq: u64 };

pub const Body = union(Kind) {
    session_created: Created,
    turn_started: Turn,
    item: Piece,
    compacted: Compacted,
    turn_committed: Turn,
    turn_interrupted: Interrupted,
    set: Setting,
    child_spawned: WorkItem,
    child_finished: Finished,
    snapshot: Snapshot,
    closed: void,
    input_accepted: InputAccepted,
    input_delivered: InputRef,
    input_withdrawn: InputRef,
    turn_cancelling: Turn,

    pub const InputAcceptedImage = struct {
        id: u64,
        path: []const u8,
        media_type: []const u8,
        snapshot_path: []const u8,
        snapshot_sha256: []const u8,
    };

    pub const InputAccepted = struct {
        id: u64,
        text: []const u8,
        blobs: []const []const u8 = &.{},
        images: []const InputAcceptedImage = &.{},
    };
    pub const InputRef = struct { id: u64 };

    pub const Created = struct {
        id: []const u8,
        workspace: []const u8,
        role: Role,
        host: Host,
        parent: ?[]const u8 = null,
        forked_from: ?ForkOrigin = null,
    };
    const Turn = struct { turn: u64 };
    pub const Piece = struct {
        turn: u64,
        type: []const u8,
        data: []const u8,
        blobs: []const []const u8 = &.{},
    };
    const Compacted = struct { turn: ?u64, data: []const u8 };
    pub const Interrupted = struct { turn: u64, reason: Reason };
    pub const Setting = struct {
        key: SetKey,
        value: []const u8,
        blobs: []const []const u8 = &.{},
    };

    pub fn blobRefs(body: Body) []const []const u8 {
        return switch (body) {
            .item => |piece| piece.blobs,
            .set => |s| s.blobs,
            .input_accepted => |a| a.blobs,
            else => &.{},
        };
    }
    pub const WorkItem = struct { child: []const u8, work_id: []const u8, data: ?[]const u8 = null };
    pub const Finished = struct { child: []const u8, work_id: []const u8, outcome: Outcome, data: ?[]const u8 = null };
    const Snapshot = struct { covers_seq: u64, state: []const u8, compaction_offset: ?u64 };
};

pub fn appendBody(gpa: std.mem.Allocator, out: *std.ArrayList(u8), body: Body) error{OutOfMemory}!void {
    var w: FieldWriter = .{ .gpa = gpa, .out = out };
    switch (body) {
        .session_created => |c| {
            try w.string("id", c.id);
            try w.string("workspace", c.workspace);
            try w.string("role", @tagName(c.role));
            try w.string("host", @tagName(c.host));
            if (c.parent) |parent| try w.string("parent", parent);
            if (c.forked_from) |origin| {
                try w.key("forked_from");
                try out.appendSlice(gpa, "{\"id\":");
                try appendJsonString(gpa, out, origin.id);
                try out.print(gpa, ",\"seq\":{d}}}", .{origin.seq});
            }
        },
        .turn_started, .turn_committed, .turn_cancelling => |t| try w.number("turn", t.turn),
        .item => |p| {
            try w.number("turn", p.turn);
            try w.string("type", p.type);
            try w.raw("data", p.data);
            try w.blobList(p.blobs);
        },
        .compacted => |c| {
            if (c.turn) |turn| try w.number("turn", turn);
            try w.raw("data", c.data);
        },
        .turn_interrupted => |i| {
            try w.number("turn", i.turn);
            try w.string("reason", @tagName(i.reason));
        },
        .set => |s| {
            try w.string("key", @tagName(s.key));
            try w.raw("value", s.value);
            try w.blobList(s.blobs);
        },
        .child_spawned => |c| {
            try w.string("child", c.child);
            try w.string("work_id", c.work_id);
            if (c.data) |data| try w.raw("data", data);
        },
        .child_finished => |c| {
            try w.string("child", c.child);
            try w.string("work_id", c.work_id);
            try w.string("outcome", @tagName(c.outcome));
            if (c.data) |data| try w.raw("data", data);
        },
        .snapshot => |s| {
            try w.number("covers_seq", s.covers_seq);
            try w.raw("state", s.state);
            if (s.compaction_offset) |offset| try w.number("compaction_offset", offset);
        },
        .closed => {},
        .input_accepted => |a| {
            try w.number("id", a.id);
            try w.string("text", a.text);
            try w.blobList(a.blobs);
            if (a.images.len > 0) {
                try w.key("images");
                try out.append(gpa, '[');
                for (a.images, 0..) |img, i| {
                    if (i > 0) try out.append(gpa, ',');
                    try out.appendSlice(gpa, "{\"id\":");
                    try out.print(gpa, "{d}", .{img.id});
                    try out.appendSlice(gpa, ",\"path\":");
                    try appendJsonString(gpa, out, img.path);
                    try out.appendSlice(gpa, ",\"media_type\":");
                    try appendJsonString(gpa, out, img.media_type);
                    try out.appendSlice(gpa, ",\"snapshot_path\":");
                    try appendJsonString(gpa, out, img.snapshot_path);
                    try out.appendSlice(gpa, ",\"snapshot_sha256\":");
                    try appendJsonString(gpa, out, img.snapshot_sha256);
                    try out.append(gpa, '}');
                }
                try out.append(gpa, ']');
            }
        },
        .input_delivered, .input_withdrawn => |r| try w.number("id", r.id),
    }
}

pub const BodyError = error{ BadBody, OutOfMemory };

noinline fn bodyError(err: anyerror) BodyError {
    return if (err == error.OutOfMemory) error.OutOfMemory else error.BadBody;
}

pub fn parseBody(arena: std.mem.Allocator, kind: Kind, fields: []const u8) BodyError!Body {
    return bodyOf(kind, try Fields.parse(arena, fields));
}

pub fn parseLineBody(arena: std.mem.Allocator, kind: Kind, line: []const u8) BodyError!Body {
    if (line.len == 0 or line[line.len - 1] != '\n') return error.BadBody;
    return bodyOf(kind, try Fields.parseObject(arena, line[0 .. line.len - 1]));
}

fn bodyOf(kind: Kind, f: Fields) BodyError!Body {
    return switch (kind) {
        .session_created => .{ .session_created = .{
            .id = try f.req([]const u8, "id"),
            .workspace = try f.req([]const u8, "workspace"),
            .role = try f.req(Role, "role"),
            .host = try f.req(Host, "host"),
            .parent = try f.opt([]const u8, "parent"),
            .forked_from = try f.opt(ForkOrigin, "forked_from"),
        } },
        .turn_started => .{ .turn_started = .{ .turn = try f.req(u64, "turn") } },
        .turn_committed => .{ .turn_committed = .{ .turn = try f.req(u64, "turn") } },
        .turn_cancelling => .{ .turn_cancelling = .{ .turn = try f.req(u64, "turn") } },
        .item => .{ .item = .{
            .turn = try f.req(u64, "turn"),
            .type = try f.req([]const u8, "type"),
            .data = try f.rawReq("data"),
            .blobs = try f.opt([]const []const u8, "blobs") orelse &.{},
        } },
        .compacted => .{ .compacted = .{ .turn = try f.opt(u64, "turn"), .data = try f.rawReq("data") } },
        .turn_interrupted => .{ .turn_interrupted = .{
            .turn = try f.req(u64, "turn"),
            .reason = try f.req(Reason, "reason"),
        } },
        .set => .{ .set = .{
            .key = try f.req(SetKey, "key"),
            .value = try f.rawReq("value"),
            .blobs = try f.opt([]const []const u8, "blobs") orelse &.{},
        } },
        .child_spawned => .{ .child_spawned = .{
            .child = try f.req([]const u8, "child"),
            .work_id = try f.req([]const u8, "work_id"),
            .data = f.raw("data"),
        } },
        .child_finished => .{ .child_finished = .{
            .child = try f.req([]const u8, "child"),
            .work_id = try f.req([]const u8, "work_id"),
            .outcome = try f.req(Outcome, "outcome"),
            .data = f.raw("data"),
        } },
        .snapshot => .{ .snapshot = .{
            .covers_seq = try f.req(u64, "covers_seq"),
            .state = try f.rawReq("state"),
            .compaction_offset = try f.opt(u64, "compaction_offset"),
        } },
        .closed => .closed,
        .input_accepted => .{ .input_accepted = .{
            .id = try f.req(u64, "id"),
            .text = try f.req([]const u8, "text"),
            .blobs = try f.opt([]const []const u8, "blobs") orelse &.{},
            .images = try f.opt([]const Body.InputAcceptedImage, "images") orelse &.{},
        } },
        .input_delivered => .{ .input_delivered = .{ .id = try f.req(u64, "id") } },
        .input_withdrawn => .{ .input_withdrawn = .{ .id = try f.req(u64, "id") } },
    };
}

pub const Fields = struct {
    arena: std.mem.Allocator,
    names: []const []const u8,
    values: []const []const u8,

    fn parse(arena: std.mem.Allocator, fields: []const u8) BodyError!Fields {
        if (fields.len == 0) return .{ .arena = arena, .names = &.{}, .values = &.{} };
        if (fields[0] != ',') return error.BadBody;
        const object = try arena.alloc(u8, fields.len + 1);
        object[0] = '{';
        @memcpy(object[1..fields.len], fields[1..]);
        object[fields.len] = '}';
        return parseObject(arena, object);
    }

    pub fn parseObject(arena: std.mem.Allocator, object: []const u8) BodyError!Fields {
        return splitObject(arena, object) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.Unusual => parseObjectStrict(arena, object),
        };
    }

    const max_split_fields = 24;

    fn splitObject(arena: std.mem.Allocator, object: []const u8) (error{ OutOfMemory, Unusual })!Fields {
        var names: [max_split_fields][]const u8 = undefined;
        var values: [max_split_fields][]const u8 = undefined;
        var n: usize = 0;
        if (object.len < 2 or object[0] != '{' or object[object.len - 1] != '}') return error.Unusual;
        var i: usize = 1;
        if (object.len == 2) return .{ .arena = arena, .names = &.{}, .values = &.{} };
        while (true) {
            if (n == max_split_fields or object[i] != '"') return error.Unusual;
            const name_end = std.mem.findScalarPos(u8, object, i + 1, '"') orelse return error.Unusual;
            const name = object[i + 1 .. name_end];
            if (std.mem.findScalar(u8, name, '\\') != null) return error.Unusual;
            i = name_end + 1;
            if (i >= object.len or object[i] != ':') return error.Unusual;
            i += 1;
            const value_end = valueEnd(object, i) orelse return error.Unusual;
            if (value_end == i) return error.Unusual;
            names[n] = name;
            values[n] = object[i..value_end];
            n += 1;
            i = value_end;
            if (i >= object.len) return error.Unusual;
            if (i == object.len - 1) break;
            if (object[i] != ',') return error.Unusual;
            i += 1;
        }
        return .{ .arena = arena, .names = try rawCopy([]const u8, arena, names[0..n]), .values = try rawCopy([]const u8, arena, values[0..n]) };
    }

    fn valueEnd(bytes: []const u8, i: usize) ?usize {
        if (i >= bytes.len) return null;
        switch (bytes[i]) {
            '"' => return stringEnd(bytes, i),
            '{', '[' => {
                const max_nesting = @bitSizeOf(u64);
                var arrays: u64 = 0;
                var depth: usize = 0;
                var j = i;
                while (j < bytes.len) {
                    switch (bytes[j]) {
                        '"' => {
                            j = stringEnd(bytes, j) orelse return null;
                            continue;
                        },
                        '{', '[' => {
                            if (depth == max_nesting) return null;
                            const bit = @as(u64, 1) << @intCast(depth);
                            arrays = if (bytes[j] == '[') arrays | bit else arrays & ~bit;
                            depth += 1;
                        },
                        '}', ']' => {
                            depth -= 1;
                            const opened_array = (arrays & (@as(u64, 1) << @intCast(depth))) != 0;
                            if (opened_array != (bytes[j] == ']')) return null;
                            if (depth == 0) return j + 1;
                        },
                        else => {},
                    }
                    j += 1;
                }
                return null;
            },
            else => {
                var j = i;
                while (j < bytes.len and bytes[j] != ',' and bytes[j] != '}') j += 1;
                if (j > i and (isJsonSpace(bytes[i]) or isJsonSpace(bytes[j - 1]))) return null;
                return if (j < bytes.len) j else null;
            },
        }
    }

    fn stringEnd(bytes: []const u8, open: usize) ?usize {
        var from = open + 1;
        while (true) {
            const quote = std.mem.findScalarPos(u8, bytes, from, '"') orelse return null;
            var run: usize = 0;
            while (quote - run > open + 1 and bytes[quote - run - 1] == '\\') run += 1;
            if (run % 2 == 0) return quote + 1;
            from = quote + 1;
        }
    }

    fn rawCopy(comptime T: type, arena: std.mem.Allocator, items: []const T) error{OutOfMemory}![]const T {
        if (items.len == 0) return &.{};
        const bytes = arena.rawAlloc(items.len * @sizeOf(T), .of(T), @returnAddress()) orelse return error.OutOfMemory;
        const copy: [*]T = @ptrCast(@alignCast(bytes));
        @memcpy(copy[0..items.len], items);
        return copy[0..items.len];
    }

    fn parseObjectStrict(arena: std.mem.Allocator, object: []const u8) BodyError!Fields {
        var names: std.ArrayList([]const u8) = .empty;
        var values: std.ArrayList([]const u8) = .empty;
        var scanner = std.json.Scanner.initCompleteInput(arena, object);
        if ((scanner.next() catch |err| return bodyError(err)) != .object_begin) return error.BadBody;
        while (true) {
            const token = scanner.nextAlloc(arena, .alloc_if_needed) catch |err| return bodyError(err);
            const field_name = switch (token) {
                .object_end => break,
                .string => |s| s,
                .allocated_string => |s| s,
                else => return error.BadBody,
            };
            const start = scanner.cursor;
            scanner.skipValue() catch |err| return bodyError(err);
            const value = std.mem.trimStart(u8, object[start..scanner.cursor], ":" ++ json_space);
            try names.append(arena, field_name);
            try values.append(arena, value);
        }
        return .{ .arena = arena, .names = names.items, .values = values.items };
    }

    pub fn raw(f: Fields, field_name: []const u8) ?[]const u8 {
        for (f.names, f.values) |n, v| {
            if (std.mem.eql(u8, n, field_name)) return v;
        }
        return null;
    }

    pub fn rawReq(f: Fields, field_name: []const u8) BodyError![]const u8 {
        return f.raw(field_name) orelse error.BadBody;
    }

    pub fn req(f: Fields, comptime T: type, field_name: []const u8) BodyError!T {
        return (try f.opt(T, field_name)) orelse error.BadBody;
    }

    pub fn opt(f: Fields, comptime T: type, field_name: []const u8) BodyError!?T {
        const value = f.raw(field_name) orelse return null;
        if (std.mem.eql(u8, value, "null")) return null;
        if (T == []const u8) return (try jsonText(f.arena, value)) orelse error.BadBody;
        if (fastValue(T, value)) |fast| return fast;
        if (comptime canParseNoF128(T)) {
            return try parseNoF128(T, f.arena, value);
        }
        const parsed = std.json.parseFromSliceLeaky(T, f.arena, value, .{}) catch |err| return bodyError(err);
        if (comptime holdsText(T)) {
            const tree = std.json.parseFromSliceLeaky(std.json.Value, f.arena, value, .{}) catch |err| return bodyError(err);
            if (!textFromStrings(T, tree)) return error.BadBody;
        }
        return parsed;
    }
};

fn canParseNoF128(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .int, .bool => true,
        .@"enum" => !std.meta.hasFn(T, "jsonParse"),
        .optional => |opt| canParseNoF128(opt.child),
        .pointer => |ptr| ptr.size == .slice and ptr.sentinel_ptr == null and (ptr.child == u8 or canParseNoF128(ptr.child)),
        .@"struct" => |info| blk: {
            if (info.is_tuple or info.layout == .@"packed" or std.meta.hasFn(T, "jsonParse")) break :blk false;
            for (info.field_types) |FieldType| {
                if (!canParseNoF128(FieldType)) break :blk false;
            }
            break :blk true;
        },
        else => false,
    };
}

fn parseNoF128(comptime T: type, arena: std.mem.Allocator, raw: []const u8) BodyError!T {
    const value = std.mem.trim(u8, raw, json_space);
    switch (@typeInfo(T)) {
        .bool => {
            if (std.mem.eql(u8, value, "true")) return true;
            if (std.mem.eql(u8, value, "false")) return false;
            return error.BadBody;
        },
        .int => {
            var scanner = std.json.Scanner.initCompleteInput(arena, value);
            const tok = scanner.nextAlloc(arena, .alloc_if_needed) catch |err| return bodyError(err);
            const slice = switch (tok) {
                inline .number, .allocated_number, .string, .allocated_string => |s| s,
                else => return error.BadBody,
            };
            if ((scanner.next() catch |err| return bodyError(err)) != .end_of_document) return error.BadBody;
            return parseIntNoF128(T, slice) catch return error.BadBody;
        },
        .@"enum" => {
            var scanner = std.json.Scanner.initCompleteInput(arena, value);
            const tok = scanner.nextAlloc(arena, .alloc_if_needed) catch |err| return bodyError(err);
            const slice = switch (tok) {
                inline .number, .allocated_number, .string, .allocated_string => |s| s,
                else => return error.BadBody,
            };
            if ((scanner.next() catch |err| return bodyError(err)) != .end_of_document) return error.BadBody;
            if (std.meta.stringToEnum(T, slice)) |e| return e;
            if (!std.json.isNumberFormattedLikeAnInteger(slice)) return error.BadBody;
            const n = std.fmt.parseInt(@typeInfo(T).@"enum".tag_type, slice, 10) catch return error.BadBody;
            return std.enums.fromInt(T, n) orelse error.BadBody;
        },
        .optional => |opt| {
            if (std.mem.eql(u8, value, "null")) return null;
            return try parseNoF128(opt.child, arena, value);
        },
        .pointer => |ptr| {
            if (ptr.child == u8) {
                const text = (try jsonText(arena, value)) orelse return error.BadBody;
                if (!ptr.attrs.@"const") return try arena.dupe(u8, text);
                return text;
            }
            const elems = try rawElements(arena, value);
            const out = try arena.alloc(ptr.child, elems.len);
            for (elems, 0..) |elem, i| {
                out[i] = try parseNoF128(ptr.child, arena, elem);
            }
            return out;
        },
        .@"struct" => |info| {
            var scanner = std.json.Scanner.initCompleteInput(arena, value);
            if ((scanner.next() catch |err| return bodyError(err)) != .object_begin) return error.BadBody;
            var r: T = undefined;
            var seen: [info.field_names.len]bool = @splat(false);
            while (true) {
                const tok = scanner.nextAlloc(arena, .alloc_if_needed) catch |err| return bodyError(err);
                const key = switch (tok) {
                    .object_end => break,
                    .string => |s| s,
                    .allocated_string => |s| s,
                    else => return error.BadBody,
                };
                const start = scanner.cursor;
                scanner.skipValue() catch |err| return bodyError(err);
                const field_raw = std.mem.trimStart(u8, value[start..scanner.cursor], ":" ++ json_space);
                var matched = false;
                inline for (info.field_names, info.field_types, 0..) |name, FieldType, i| {
                    if (std.mem.eql(u8, name, key)) {
                        if (seen[i]) return error.BadBody;
                        @field(r, name) = try parseNoF128(FieldType, arena, field_raw);
                        seen[i] = true;
                        matched = true;
                        break;
                    }
                }
                if (!matched) return error.BadBody;
            }
            if ((scanner.next() catch |err| return bodyError(err)) != .end_of_document) return error.BadBody;
            inline for (info.field_names, info.field_types, info.field_attrs, 0..) |name, FieldType, attrs, i| {
                if (!seen[i]) {
                    if (attrs.defaultValue(FieldType)) |default| {
                        @field(r, name) = default;
                    } else {
                        return error.BadBody;
                    }
                }
            }
            return r;
        },
        else => unreachable,
    }
}

fn parseIntNoF128(comptime T: type, slice: []const u8) error{ InvalidCharacter, InvalidNumber, Overflow }!T {
    if (std.json.isNumberFormattedLikeAnInteger(slice)) {
        return std.fmt.parseInt(T, slice, 10);
    }
    const info = @typeInfo(T).int;
    const max_pos: u128 = @intCast(std.math.maxInt(T));
    const max_neg: u128 = if (info.signedness == .unsigned or info.bits == 0)
        0
    else
        @as(u128, 1) << @intCast(info.bits - 1);
    const parsed = try parseDecimalIntNoF128(slice, max_pos, max_neg);
    if (info.bits == 0) {
        if (parsed.magnitude != 0) return error.Overflow;
        return 0;
    }
    if (info.signedness == .unsigned) return @intCast(parsed.magnitude);
    if (!parsed.negative) return @intCast(parsed.magnitude);
    if (parsed.magnitude == max_neg) return std.math.minInt(T);
    return -@as(T, @intCast(parsed.magnitude));
}

fn parseDecimalIntNoF128(slice: []const u8, max_pos: u128, max_neg: u128) error{ InvalidCharacter, InvalidNumber, Overflow }!struct { negative: bool, magnitude: u128 } {
    if (slice.len == 0) return error.InvalidCharacter;
    var i: usize = 0;
    var negative = false;
    if (slice[0] == '-') {
        negative = true;
        i = 1;
    } else if (slice[0] == '+') {
        i = 1;
    }
    if (i >= slice.len) return error.InvalidCharacter;
    var saw_digit = false;
    var saw_dot = false;
    var just_saw_dot = false;
    var prev_underscore = false;
    var seen_nonzero = false;
    var mag: u128 = 0;
    var mag_overflow = false;
    var frac_digits: i64 = 0;
    var trailing_zeros: i64 = 0;
    while (i < slice.len) : (i += 1) {
        const b = slice[i];
        if (b == 'e' or b == 'E') break;
        if (b == '.') {
            if (saw_dot or prev_underscore) return error.InvalidCharacter;
            saw_dot = true;
            just_saw_dot = true;
            continue;
        }
        if (b == '_') {
            if (!saw_digit or prev_underscore or just_saw_dot) return error.InvalidCharacter;
            prev_underscore = true;
            continue;
        }
        if (b < '0' or b > '9') return error.InvalidCharacter;
        prev_underscore = false;
        just_saw_dot = false;
        saw_digit = true;
        if (saw_dot and frac_digits < 1_000_000_000) frac_digits += 1;
        if (b == '0') {
            if (seen_nonzero and trailing_zeros < 1_000_000_000) trailing_zeros += 1;
        } else {
            if (seen_nonzero and trailing_zeros > 0) {
                if (!mag_overflow) {
                    if (trailing_zeros > 39) {
                        mag_overflow = true;
                    } else {
                        var z: i64 = 0;
                        while (z < trailing_zeros) : (z += 1) {
                            mag = std.math.mul(u128, mag, 10) catch {
                                mag_overflow = true;
                                break;
                            };
                        }
                    }
                }
                trailing_zeros = 0;
            }
            seen_nonzero = true;
            if (!mag_overflow) {
                const shifted = std.math.mul(u128, mag, 10) catch {
                    mag_overflow = true;
                    continue;
                };
                mag = std.math.add(u128, shifted, b - '0') catch {
                    mag_overflow = true;
                    continue;
                };
            }
        }
    }
    if (!saw_digit or prev_underscore) return error.InvalidCharacter;
    var exp: i64 = 0;
    if (i < slice.len) {
        i += 1;
        if (i >= slice.len) return error.InvalidCharacter;
        var exp_neg = false;
        if (slice[i] == '-') {
            exp_neg = true;
            i += 1;
        } else if (slice[i] == '+') {
            i += 1;
        }
        if (i >= slice.len) return error.InvalidCharacter;
        var exp_digits = false;
        var exp_prev_underscore = false;
        var exp_mag: i64 = 0;
        const exp_cap: i64 = 1_000_000_000;
        while (i < slice.len) : (i += 1) {
            const b = slice[i];
            if (b == '_') {
                if (!exp_digits or exp_prev_underscore) return error.InvalidCharacter;
                exp_prev_underscore = true;
                continue;
            }
            if (b < '0' or b > '9') return error.InvalidCharacter;
            exp_prev_underscore = false;
            exp_digits = true;
            if (exp_mag < exp_cap) exp_mag = @min(exp_cap, exp_mag * 10 + (b - '0'));
        }
        if (!exp_digits or exp_prev_underscore) return error.InvalidCharacter;
        exp = if (exp_neg) -exp_mag else exp_mag;
    }
    if (!seen_nonzero) return .{ .negative = false, .magnitude = 0 };
    const scale: i128 = @as(i128, trailing_zeros) - @as(i128, frac_digits) + @as(i128, exp);
    if (scale < 0) return error.InvalidNumber;
    if (negative and max_neg == 0) return error.Overflow;
    if (mag_overflow) return error.Overflow;
    const limit: u128 = if (negative) max_neg else max_pos;
    if (mag > limit) return error.Overflow;
    if (scale > 39) return error.Overflow;
    var s: i128 = 0;
    while (s < scale) : (s += 1) {
        mag = std.math.mul(u128, mag, 10) catch return error.Overflow;
        if (mag > limit) return error.Overflow;
    }
    return .{ .negative = negative, .magnitude = mag };
}

pub fn rawElements(arena: std.mem.Allocator, array: []const u8) BodyError![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var scanner = std.json.Scanner.initCompleteInput(arena, array);
    if ((scanner.next() catch |err| return bodyError(err)) != .array_begin) return error.BadBody;
    while (true) {
        switch (scanner.peekNextTokenType() catch |err| return bodyError(err)) {
            .array_end => break,
            .object_end, .end_of_document => return error.BadBody,
            else => {},
        }
        const start = scanner.cursor;
        scanner.skipValue() catch |err| return bodyError(err);
        try out.append(arena, std.mem.trimStart(u8, array[start..scanner.cursor], "," ++ json_space));
    }
    return out.items;
}

fn fastValue(comptime T: type, value: []const u8) ?T {
    switch (@typeInfo(T)) {
        .int => |int| {
            if (int.signedness != .unsigned or value.len == 0 or value.len > 19) return null;
            for (value) |c| if (c < '0' or c > '9') return null;
            if (value.len > 1 and value[0] == '0') return null;
            return std.fmt.parseInt(T, value, 10) catch null;
        },
        .bool => return if (std.mem.eql(u8, value, "true")) true else if (std.mem.eql(u8, value, "false")) false else null,
        .@"enum" => return std.meta.stringToEnum(T, plainString(value) orelse return null),
        else => return null,
    }
}

fn plainString(value: []const u8) ?[]const u8 {
    if (value.len < 2 or value[0] != '"' or value[value.len - 1] != '"') return null;
    const inner = value[1 .. value.len - 1];
    if (std.mem.findAny(u8, inner, "\\\"") != null) return null;
    for (inner) |c| if (c < 0x20) return null;
    if (!std.unicode.utf8ValidateSlice(inner)) return null;
    return inner;
}

pub fn jsonText(arena: std.mem.Allocator, raw: []const u8) error{OutOfMemory}!?[]const u8 {
    const value = std.mem.trim(u8, raw, json_space);
    if (value.len == 0 or value[0] != '"') return null;
    if (plainString(value)) |plain| return plain;
    var scanner = std.json.Scanner.initCompleteInput(arena, value);
    const token = scanner.nextAlloc(arena, .alloc_if_needed) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => null,
    };
    const text = switch (token) {
        .string, .allocated_string => |s| s,
        else => return null,
    };
    const trailing = scanner.next() catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => null,
    };
    if (trailing != .end_of_document) return null;
    return text;
}

fn holdsText(comptime T: type) bool {
    const walk = comptime walk: {
        @setEvalBranchQuota(100_000);
        break :walk walkText(T, &.{});
    };
    if (walk.self_parser) |parser| @compileError(@typeName(parser) ++ " parses itself, so Fields.opt can't check that its text came from JSON strings");
    return walk.text;
}

const TextWalk = struct { text: bool = false, self_parser: ?type = null };

fn walkText(comptime T: type, comptime outer: []const type) TextWalk {
    inline for (outer) |seen| if (seen == T) return .{};
    switch (@typeInfo(T)) {
        .@"struct", .@"union", .@"enum" => if (@hasDecl(T, "jsonParse")) return .{ .self_parser = T },
        else => {},
    }
    const path: []const type = outer ++ &[1]type{T};
    switch (@typeInfo(T)) {
        .pointer => |ptr| switch (ptr.size) {
            .slice => return if (ptr.child == u8) .{ .text = true } else walkText(ptr.child, path),
            .one => return walkText(ptr.child, path),
            else => return .{},
        },
        .array => |array| return if (array.child == u8) .{ .text = true } else walkText(array.child, path),
        .vector => |vector| return walkText(vector.child, path),
        .optional => |optional| return walkText(optional.child, path),
        .@"struct" => |info| return walkFields(info.field_types, path),
        .@"union" => |info| return walkFields(info.field_types, path),
        else => return .{},
    }
}

fn walkFields(comptime field_types: []const type, comptime path: []const type) TextWalk {
    comptime var joined: TextWalk = .{};
    inline for (field_types) |field_type| {
        const walk = comptime walkText(field_type, path);
        joined.text = joined.text or walk.text;
        joined.self_parser = joined.self_parser orelse walk.self_parser;
    }
    return joined;
}

fn textFromStrings(comptime T: type, tree: std.json.Value) bool {
    switch (@typeInfo(T)) {
        .pointer => |ptr| switch (ptr.size) {
            .slice => return itemsFromStrings(ptr.child, tree),
            .one => return textFromStrings(ptr.child, tree),
            else => return true,
        },
        .array => |array| return itemsFromStrings(array.child, tree),
        .optional => |optional| return tree == .null or textFromStrings(optional.child, tree),
        .vector => |vector| {
            if (tree != .array) return false;
            for (tree.array.items) |item| if (!textFromStrings(vector.child, item)) return false;
            return true;
        },
        .@"struct" => |info| {
            if (info.is_tuple) {
                if (tree != .array or tree.array.items.len != info.field_types.len) return false;
                inline for (info.field_types, 0..) |field_type, i| if (!textFromStrings(field_type, tree.array.items[i])) return false;
                return true;
            }
            if (tree != .object) return false;
            inline for (info.field_names, info.field_types) |name, field_type| {
                if (tree.object.get(name)) |field| if (!textFromStrings(field_type, field)) return false;
            }
            return true;
        },
        .@"union" => |info| {
            if (tree != .object or tree.object.count() != 1) return false;
            const name = tree.object.keys()[0];
            const field = tree.object.values()[0];
            inline for (info.field_names, info.field_types) |field_name, field_type| {
                if (std.mem.eql(u8, name, field_name)) return textFromStrings(field_type, field);
            }
            return false;
        },
        else => return true,
    }
}

fn itemsFromStrings(comptime Child: type, tree: std.json.Value) bool {
    if (Child == u8) return tree == .string;
    if (tree != .array) return false;
    for (tree.array.items) |item| if (!textFromStrings(Child, item)) return false;
    return true;
}

const FieldWriter = struct {
    gpa: std.mem.Allocator,
    out: *std.ArrayList(u8),

    fn key(w: FieldWriter, name: []const u8) error{OutOfMemory}!void {
        try w.out.append(w.gpa, ',');
        try appendJsonString(w.gpa, w.out, name);
        try w.out.append(w.gpa, ':');
    }

    fn string(w: FieldWriter, name: []const u8, value: []const u8) error{OutOfMemory}!void {
        try w.key(name);
        try appendJsonString(w.gpa, w.out, value);
    }

    fn number(w: FieldWriter, name: []const u8, value: u64) error{OutOfMemory}!void {
        try w.key(name);
        try w.out.print(w.gpa, "{d}", .{value});
    }

    fn blobList(w: FieldWriter, hashes: []const []const u8) error{OutOfMemory}!void {
        if (hashes.len == 0) return;
        try w.key("blobs");
        try w.out.append(w.gpa, '[');
        for (hashes, 0..) |hash, i| {
            if (i > 0) try w.out.append(w.gpa, ',');
            try appendJsonString(w.gpa, w.out, hash);
        }
        try w.out.append(w.gpa, ']');
    }

    fn raw(w: FieldWriter, name: []const u8, value: []const u8) error{OutOfMemory}!void {
        try w.key(name);
        try w.out.appendSlice(w.gpa, value);
    }
};

pub fn appendJsonString(gpa: std.mem.Allocator, out: *std.ArrayList(u8), s: []const u8) error{OutOfMemory}!void {
    std.debug.assert(std.unicode.utf8ValidateSlice(s));
    try out.append(gpa, '"');
    var start: usize = 0;
    for (s, 0..) |c, i| {
        const escape: ?[]const u8 = switch (c) {
            '"' => "\\\"",
            '\\' => "\\\\",
            '\n' => "\\n",
            '\r' => "\\r",
            '\t' => "\\t",
            else => null,
        };
        if (escape == null and c >= 0x20) continue;
        try out.appendSlice(gpa, s[start..i]);
        if (escape) |e| {
            try out.appendSlice(gpa, e);
        } else {
            try out.print(gpa, "\\u{x:0>4}", .{c});
        }
        start = i + 1;
    }
    try out.appendSlice(gpa, s[start..]);
    try out.append(gpa, '"');
}

pub const json_space = " \t\r\n";

pub fn isJsonSpace(byte: u8) bool {
    return std.mem.findScalar(u8, json_space, byte) != null;
}

pub fn validId(id: []const u8) bool {
    if (id.len == 0 or id.len > 255 or id[0] == '.') return false;
    if (std.mem.eql(u8, id, "index.jsonl") or std.mem.eql(u8, id, "index.lock")) return false;
    for (id) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '.' and c != '_' and c != '-') return false;
    }
    return true;
}

pub const new_id_len = 12;

pub const blob_hash_len = 64;

pub fn validItemType(name: []const u8) bool {
    if (name.len == 0 or name.len > max_item_type_len) return false;
    for (name) |c| switch (c) {
        'a'...'z', '0'...'9', '_' => {},
        else => return false,
    };
    return true;
}

const max_item_type_len = 32;

pub fn validBlobHash(hash: []const u8) bool {
    if (hash.len != blob_hash_len) return false;
    for (hash) |c| {
        if (!((c >= '0' and c <= '9') or (c >= 'a' and c <= 'f'))) return false;
    }
    return true;
}

pub fn blobHash(bytes: []const u8) [blob_hash_len]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

pub fn newId(io: std.Io, out: *[new_id_len]u8) void {
    var random_bytes: [9]u8 = undefined;
    while (true) {
        io.random(&random_bytes);
        _ = std.base64.Base64Encoder.init(std.base64.url_safe_alphabet_chars, null).encode(out, &random_bytes);
        if (out[0] != '-') return;
    }
}

const Cursor = struct {
    bytes: []const u8,
    at: usize = 0,

    fn literal(c: *Cursor, expected: []const u8) HeaderError!void {
        if (!std.mem.startsWith(u8, c.bytes[c.at..], expected)) return error.BadHeader;
        c.at += expected.len;
    }

    fn uint(c: *Cursor, comptime T: type) HeaderError!T {
        const start = c.at;
        var value: T = 0;
        while (c.at < c.bytes.len and std.ascii.isDigit(c.bytes[c.at])) : (c.at += 1) {
            const digit: T = c.bytes[c.at] - '0';
            value = std.math.mul(T, value, 10) catch return error.BadHeader;
            value = std.math.add(T, value, digit) catch return error.BadHeader;
        }
        const digits = c.at - start;
        if (digits == 0) return error.BadHeader;
        if (digits > 1 and c.bytes[start] == '0') return error.BadHeader;
        return value;
    }
};

const testing = std.testing;

const fields_fuzz_max_levels = 70;
const fields_fuzz_max_shallow = 3;

const FieldsFuzzer = struct {
    buf: []u8,
    len: usize = 0,
    full: bool = false,
    smith: *testing.Smith,
    spaced: bool,

    fn put(f: *FieldsFuzzer, bytes: []const u8) void {
        if (f.full) return;
        if (bytes.len > f.buf.len - f.len) {
            f.full = true;
            return;
        }
        @memcpy(f.buf[f.len..][0..bytes.len], bytes);
        f.len += bytes.len;
    }

    fn byte(f: *FieldsFuzzer, b: u8) void {
        f.put(&.{b});
    }

    fn gap(f: *FieldsFuzzer) void {
        if (!f.spaced or !f.smith.boolWeighted(2, 1)) return;
        const spaces = json_space;
        f.byte(spaces[f.smith.index(spaces.len)]);
    }

    fn object(f: *FieldsFuzzer, count: usize, depth: usize) void {
        f.byte('{');
        f.gap();
        f.members(count, depth);
        f.gap();
        f.byte('}');
    }

    fn members(f: *FieldsFuzzer, count: usize, depth: usize) void {
        for (0..count) |i| {
            if (i > 0) {
                f.gap();
                f.byte(',');
                f.gap();
            }
            f.name();
            f.gap();
            f.byte(':');
            f.gap();
            f.value(depth);
        }
    }

    fn name(f: *FieldsFuzzer) void {
        const plain = [_][]const u8{ "a", "b", "c", "ab", "bc", "cc", "abc" };
        const escaped = [_][]const u8{ "\\u0061", "a\\\"b", "\\\"" };
        const names: []const []const u8 = if (f.smith.boolWeighted(15, 1)) &plain else &escaped;
        f.byte('"');
        f.put(names[f.smith.index(names.len)]);
        f.byte('"');
    }

    fn value(f: *FieldsFuzzer, depth: usize) void {
        if (depth >= fields_fuzz_max_shallow) return f.scalar();
        switch (f.smith.valueRangeAtMost(u8, 0, 9)) {
            0...5 => f.scalar(),
            6, 7 => f.array(depth),
            8 => f.object(f.smith.valueRangeAtMost(u8, 0, 3), depth + 1),
            else => f.deep(),
        }
    }

    fn array(f: *FieldsFuzzer, depth: usize) void {
        f.byte('[');
        const count = f.smith.valueRangeAtMost(u8, 0, 3);
        for (0..count) |i| {
            if (i > 0) f.byte(',');
            f.value(depth + 1);
        }
        f.byte(']');
    }

    fn scalar(f: *FieldsFuzzer) void {
        switch (f.smith.valueRangeAtMost(u8, 0, 9)) {
            0 => f.integer(),
            1 => {
                f.byte('-');
                f.integer();
            },
            2 => {
                f.integer();
                f.byte('.');
                f.digits(f.smith.valueRangeAtMost(u8, 1, 3));
            },
            3 => {
                f.integer();
                f.byte(if (f.smith.boolWeighted(1, 1)) 'e' else 'E');
                if (f.smith.boolWeighted(1, 1)) f.byte("+-"[f.smith.index(2)]);
                f.digits(f.smith.valueRangeAtMost(u8, 1, 2));
            },
            4 => f.put("true"),
            5 => f.put("false"),
            6 => f.put("null"),
            else => f.string(),
        }
    }

    fn integer(f: *FieldsFuzzer) void {
        if (!f.smith.boolWeighted(9, 1)) return f.byte('0');
        f.byte("123456789"[f.smith.index(9)]);
        f.digits(f.smith.valueRangeAtMost(u8, 0, 3));
    }

    fn digits(f: *FieldsFuzzer, count: u8) void {
        for (0..count) |_| f.byte("0123456789"[f.smith.index(10)]);
    }

    fn string(f: *FieldsFuzzer) void {
        const tokens = [_][]const u8{ "a", "b c", "\\\"", "\\\\", "\\n", "\\u00e9", "\xc3\xa9", "[", "]", "{", "}", ",", ":" };
        f.byte('"');
        for (0..f.smith.valueRangeAtMost(u8, 0, 6)) |_| f.put(tokens[f.smith.index(tokens.len)]);
        f.byte('"');
    }

    fn deep(f: *FieldsFuzzer) void {
        const levels = f.smith.valueRangeAtMost(u8, 1, fields_fuzz_max_levels);
        var arrays: [fields_fuzz_max_levels]bool = undefined;
        for (0..levels) |level| {
            arrays[level] = f.smith.boolWeighted(1, 1);
            if (arrays[level]) f.byte('[') else f.put("{\"a\":");
        }
        f.scalar();
        var level = levels;
        while (level > 0) {
            level -= 1;
            f.byte(if (arrays[level]) ']' else '}');
        }
    }

    fn damage(f: *FieldsFuzzer) void {
        switch (f.smith.index(4)) {
            0 => f.swapCloser(),
            1 => f.deleteByte(),
            2 => f.insertByte(),
            else => f.cut(),
        }
    }

    fn swapCloser(f: *FieldsFuzzer) void {
        var closers: usize = 0;
        for (f.buf[0..f.len]) |ch| {
            if (ch == ']' or ch == '}') closers += 1;
        }
        if (closers == 0) return;
        var pick = f.smith.index(closers);
        for (f.buf[0..f.len]) |*ch| {
            if (ch.* != ']' and ch.* != '}') continue;
            if (pick == 0) {
                ch.* = if (ch.* == ']') '}' else ']';
                return;
            }
            pick -= 1;
        }
    }

    fn deleteByte(f: *FieldsFuzzer) void {
        if (f.len == 0) return;
        const at = f.smith.index(f.len);
        for (f.buf[at .. f.len - 1], f.buf[at + 1 .. f.len]) |*dst, src| dst.* = src;
        f.len -= 1;
    }

    fn insertByte(f: *FieldsFuzzer) void {
        const table = "[]{}\",:abz";
        if (f.len == f.buf.len) return;
        const at = f.smith.index(f.len + 1);
        var i = f.len;
        while (i > at) : (i -= 1) f.buf[i] = f.buf[i - 1];
        f.buf[at] = table[f.smith.index(table.len)];
        f.len += 1;
    }

    fn cut(f: *FieldsFuzzer) void {
        if (f.len > 0) f.len = f.smith.index(f.len);
    }
};

fn DeepText(comptime depth: usize, comptime shape: enum { text_first, text_last, text_at_leaf }) type {
    if (depth == 0) return struct { name: []const u8 };
    const Child = DeepText(depth - 1, shape);
    return switch (shape) {
        .text_first => struct { name: []const u8, child: Child },
        .text_last => struct { child: Child, name: []const u8 },
        .text_at_leaf => struct { child: Child },
    };
}
