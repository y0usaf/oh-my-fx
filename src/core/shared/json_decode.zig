const std = @import("std");

const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;
const json = std.json;
const Scanner = json.Scanner;
const Token = json.Token;

const Error = json.ParseError(Scanner);

pub fn parseFromSlice(
    comptime T: type,
    allocator: Allocator,
    s: []const u8,
    options: json.ParseOptions,
) Error!json.Parsed(T) {
    return parseSliceWith(T, allocator, s, .{ .std_options = options });
}

pub fn parseFromSliceLeaky(
    comptime T: type,
    allocator: Allocator,
    s: []const u8,
    options: json.ParseOptions,
) Error!T {
    return parseSliceLeakyWith(T, allocator, s, .{ .std_options = options });
}

pub fn innerParse(
    comptime T: type,
    allocator: Allocator,
    source: *Scanner,
    options: json.ParseOptions,
) Error!T {
    return innerParseWith(T, allocator, source, &.{ .std_options = options });
}

pub fn parseFromValue(
    comptime T: type,
    allocator: Allocator,
    source: json.Value,
    options: json.ParseOptions,
) json.ParseFromValueError!json.Parsed(T) {
    var parsed: json.Parsed(T) = .{
        .arena = try allocator.create(std.heap.ArenaAllocator),
        .value = undefined,
    };
    errdefer allocator.destroy(parsed.arena);
    parsed.arena.* = std.heap.ArenaAllocator.init(allocator);
    errdefer parsed.arena.deinit();

    parsed.value = try parseFromValueLeaky(T, parsed.arena.allocator(), source, options);
    return parsed;
}

pub fn parseFromValueLeaky(
    comptime T: type,
    allocator: Allocator,
    source: json.Value,
    options: json.ParseOptions,
) json.ParseFromValueError!T {
    var resolved = options;
    if (resolved.allocate == null) resolved.allocate = .alloc_if_needed;
    return innerParseFromValue(T, allocator, source, resolved);
}

fn innerParseFromValue(
    comptime T: type,
    allocator: Allocator,
    source: json.Value,
    options: json.ParseOptions,
) json.ParseFromValueError!T {
    switch (@typeInfo(T)) {
        .bool => return switch (source) {
            .bool => |b| b,
            else => error.UnexpectedToken,
        },
        .float, .comptime_float => return switch (source) {
            .float => |f| @as(T, @floatCast(f)),
            .integer => |i| @as(T, @floatFromInt(i)),
            .number_string, .string => |s| std.fmt.parseFloat(T, s),
            else => error.UnexpectedToken,
        },
        .int, .comptime_int => return switch (source) {
            .float => |f| floatToInt(T, f),
            .integer => |i| {
                if (i > std.math.maxInt(T)) return error.Overflow;
                if (i < std.math.minInt(T)) return error.Overflow;
                return @intCast(i);
            },
            .number_string, .string => |s| sliceToInt(T, s),
            else => error.UnexpectedToken,
        },
        .optional => |optional_info| return switch (source) {
            .null => null,
            else => try innerParseFromValue(optional_info.child, allocator, source, options),
        },
        .@"enum" => {
            if (std.meta.hasFn(T, "jsonParseFromValue")) {
                return T.jsonParseFromValue(allocator, source, options);
            }
            return switch (source) {
                .float => error.InvalidEnumTag,
                .integer => |i| std.enums.fromInt(T, i) orelse error.InvalidEnumTag,
                .number_string, .string => |s| sliceToEnum(T, s),
                else => error.UnexpectedToken,
            };
        },
        .@"struct" => |struct_info| {
            if (struct_info.is_tuple) {
                return json.innerParseFromValue(T, allocator, source, options);
            }
            if (std.meta.hasFn(T, "jsonParseFromValue")) {
                return T.jsonParseFromValue(allocator, source, options);
            }
            if (source != .object) return error.UnexpectedToken;
            var r: T = undefined;
            var fields_seen: [struct_info.field_names.len]bool = @splat(false);
            var it = source.object.iterator();
            while (it.next()) |kv| {
                const field_name = kv.key_ptr.*;
                var found = false;
                inline for (struct_info.field_names, struct_info.field_types, 0..) |name, FieldType, i| {
                    if (std.mem.eql(u8, name, field_name)) {
                        if (fields_seen[i]) {
                            switch (options.duplicate_field_behavior) {
                                .use_first => {
                                    found = true;
                                    break;
                                },
                                .@"error" => return error.DuplicateField,
                                .use_last => {},
                            }
                        }
                        @field(r, name) = try innerParseFromValue(FieldType, allocator, kv.value_ptr.*, options);
                        fields_seen[i] = true;
                        found = true;
                        break;
                    }
                }
                if (!found and !options.ignore_unknown_fields) return error.UnknownField;
            }
            inline for (struct_info.field_names, struct_info.field_types, struct_info.field_attrs, 0..) |name, FieldType, attrs, i| {
                if (!fields_seen[i]) {
                    if (attrs.defaultValue(FieldType)) |default| {
                        @field(r, name) = default;
                    } else {
                        return error.MissingField;
                    }
                }
            }
            return r;
        },
        .pointer => |ptr_info| switch (ptr_info.size) {
            .one => {
                const ptr = try allocator.create(ptr_info.child);
                ptr.* = try innerParseFromValue(ptr_info.child, allocator, source, options);
                return ptr;
            },
            .slice => {
                switch (source) {
                    .string => |s| {
                        if (ptr_info.child != u8) return error.UnexpectedToken;
                        if (ptr_info.sentinel_ptr != null) {
                            return json.innerParseFromValue(T, allocator, source, options);
                        }
                        if (options.allocate.? == .alloc_always or !ptr_info.attrs.@"const") {
                            return try allocator.dupe(u8, s);
                        }
                        return s;
                    },
                    .array => |arr| {
                        if (ptr_info.sentinel_ptr != null) {
                            return json.innerParseFromValue(T, allocator, source, options);
                        }
                        const items = try allocator.alloc(ptr_info.child, arr.items.len);
                        for (arr.items, 0..) |item, i| {
                            items[i] = try innerParseFromValue(ptr_info.child, allocator, item, options);
                        }
                        return items;
                    },
                    else => return error.UnexpectedToken,
                }
            },
            else => return json.innerParseFromValue(T, allocator, source, options),
        },
        else => return json.innerParseFromValue(T, allocator, source, options),
    }
}

pub const text_only = struct {
    pub fn parseFromSlice(
        comptime T: type,
        allocator: Allocator,
        s: []const u8,
        options: json.ParseOptions,
    ) Error!json.Parsed(T) {
        return parseSliceWith(T, allocator, s, .{ .std_options = options, .text_only = true });
    }

    pub fn parseFromSliceLeaky(
        comptime T: type,
        allocator: Allocator,
        s: []const u8,
        options: json.ParseOptions,
    ) Error!T {
        return parseSliceLeakyWith(T, allocator, s, .{ .std_options = options, .text_only = true });
    }

    pub fn innerParse(
        comptime T: type,
        allocator: Allocator,
        source: *Scanner,
        options: json.ParseOptions,
    ) Error!T {
        return innerParseWith(T, allocator, source, &.{ .std_options = options, .text_only = true });
    }
};

const Options = struct {
    std_options: json.ParseOptions,
    text_only: bool = false,
};

fn parseSliceWith(
    comptime T: type,
    allocator: Allocator,
    s: []const u8,
    options: Options,
) Error!json.Parsed(T) {
    var scanner = Scanner.initCompleteInput(allocator, s);
    defer scanner.deinit();

    var parsed: json.Parsed(T) = .{
        .arena = try allocator.create(std.heap.ArenaAllocator),
        .value = undefined,
    };
    errdefer allocator.destroy(parsed.arena);
    parsed.arena.* = .init(allocator);
    errdefer parsed.arena.deinit();

    parsed.value = try parseFromScannerLeaky(T, parsed.arena.allocator(), &scanner, options);
    return parsed;
}

fn parseSliceLeakyWith(
    comptime T: type,
    allocator: Allocator,
    s: []const u8,
    options: Options,
) Error!T {
    var scanner = Scanner.initCompleteInput(allocator, s);
    defer scanner.deinit();

    return parseFromScannerLeaky(T, allocator, &scanner, options);
}

fn parseFromScannerLeaky(
    comptime T: type,
    allocator: Allocator,
    scanner: *Scanner,
    options: Options,
) Error!T {
    std.debug.assert(scanner.is_end_of_input);
    var resolved = options;
    if (resolved.std_options.max_value_len == null) resolved.std_options.max_value_len = scanner.input.len;
    if (resolved.std_options.allocate == null) resolved.std_options.allocate = .alloc_if_needed;

    const value = try innerParseWith(T, allocator, scanner, &resolved);

    std.debug.assert(.end_of_document == try scanner.next());
    return value;
}

fn innerParseWith(
    comptime T: type,
    allocator: Allocator,
    source: *Scanner,
    options: *const Options,
) Error!T {
    var value: T = undefined;
    try parseInto(allocator, source, options, describe(T), @ptrCast(&value));
    return value;
}

const max_fields = 256;

const scratch_bytes = 256;

pub const Text = struct {
    text: []const u8,

    pub fn jsonParse(allocator: Allocator, source: anytype, options: json.ParseOptions) !Text {
        return switch (try source.nextAllocMax(allocator, options.allocate.?, options.max_value_len.?)) {
            inline .string, .allocated_string => |text| .{ .text = text },
            else => error.UnexpectedToken,
        };
    }

    pub fn jsonStringify(self: Text, writer: anytype) !void {
        try writer.write(self.text);
    }
};

const ParseScalar = *const fn (slice: []const u8, out: *anyopaque) Error!void;
const ParseCustom = *const fn (Allocator, *Scanner, json.ParseOptions, *anyopaque) Error!void;
const SetSlice = *const fn (out: *anyopaque, ptr: [*]u8, len: usize) void;

const Desc = union(enum) {
    boolean,
    scalar: ParseScalar,
    optional: Optional,
    object: Object,
    slice: Sequence,
    array: Sequence,
    one: Sequence,
    tagged: Tagged,
    custom: ParseCustom,
};

const ParseChild = *const fn (Allocator, *Scanner, *const Options, *const Desc, *anyopaque) Error!void;

const Optional = struct {
    child: *const Desc,
    set_null: *const fn (out: *anyopaque) void,
    parse_some: ParseChild,
};

const Object = struct {
    fields: []const Field,
    names: [*]const u8,
};

const Field = struct {
    desc: *const Desc,
    default: ?*const anyopaque,
    layout: FieldLayout,

    fn name(field: *const Field, names: [*]const u8) []const u8 {
        return names[field.layout.name_offset..][0..field.layout.name_len];
    }

    fn alignment(field: *const Field) Alignment {
        return @fromBackingInt(field.layout.align_log2);
    }
};

const FieldLayout = packed struct(u64) {
    offset: u20,
    size: u20,
    name_offset: u12,
    name_len: u8,
    align_log2: u4,
};

fn fitsFieldLayout(comptime T: type) bool {
    const info = @typeInfo(T).@"struct";
    var names_len: usize = 0;
    for (info.field_names, info.field_types) |name, FieldType| {
        if (@offsetOf(T, name) >= 1 << 20 or @sizeOf(FieldType) >= 1 << 20) return false;
        if (name.len >= 1 << 8 or names_len >= 1 << 12) return false;
        if (@backingInt(Alignment.of(FieldType)) >= 1 << 4) return false;
        names_len += name.len;
    }
    return info.field_names.len <= max_fields;
}

const Sequence = struct {
    child: *const Desc,
    set: SetSlice = undefined,
    elem_size: u32,
    shape: SequenceShape,

    fn alignment(seq: Sequence) Alignment {
        return @fromBackingInt(@intCast(seq.shape.align_log2));
    }
};

const SequenceShape = packed struct(u32) {
    len: u24 = 0,
    align_log2: u6,
    bytes: bool = false,
    mutable: bool = false,
};

fn fitsSequence(comptime Child: type, comptime len: usize) bool {
    return @sizeOf(Child) < 1 << 32 and len < 1 << 24;
}

const Tagged = struct {
    variants: []const Variant,
    init: *const fn (out: *anyopaque, index: usize) *anyopaque,
};

const Variant = struct {
    name: []const u8,
    desc: ?*const Desc,
};

fn describe(comptime T: type) *const Desc {
    return &Described(T).desc;
}

fn Described(comptime T: type) type {
    return struct {
        const desc: Desc = build(T);
    };
}

fn build(comptime T: type) Desc {
    switch (@typeInfo(T)) {
        .bool => return .boolean,
        .int => return .{ .scalar = Helpers(T).parseInt },
        .float => return .{ .scalar = Helpers(T).parseFloat },
        .optional => |info| return .{ .optional = .{
            .child = describe(info.child),
            .set_null = Helpers(T).setNull,
            .parse_some = Helpers(T).parseSome,
        } },
        .@"enum" => {
            if (std.meta.hasFn(T, "jsonParse")) return .{ .custom = Helpers(T).parseCustom };
            return .{ .scalar = Helpers(T).parseEnum };
        },
        .@"union" => |info| {
            if (std.meta.hasFn(T, "jsonParse")) return .{ .custom = Helpers(T).parseCustom };
            if (info.tag_type == null) @compileError("Unable to parse into untagged union '" ++ @typeName(T) ++ "'");
            const variants = comptime variants: {
                var list: [info.field_names.len]Variant = undefined;
                for (info.field_names, info.field_types, 0..) |name, FieldType, i| {
                    list[i] = .{ .name = name, .desc = if (FieldType == void) null else describe(FieldType) };
                }
                const final = list;
                break :variants &final;
            };
            return .{ .tagged = .{ .variants = variants, .init = Helpers(T).initVariant } };
        },
        .@"struct" => |info| {
            if (info.is_tuple) return .{ .custom = Helpers(T).parseWithStd };
            if (std.meta.hasFn(T, "jsonParse")) return .{ .custom = Helpers(T).parseCustom };
            if (info.layout == .@"packed" or !fitsFieldLayout(T)) return .{ .custom = Helpers(T).parseWithStd };
            const object = comptime object: {
                var list: [info.field_names.len]Field = undefined;
                var names: []const u8 = "";
                for (info.field_names, info.field_types, info.field_attrs, 0..) |name, FieldType, attrs, i| {
                    if (attrs.@"comptime") @compileError("comptime fields are not supported: " ++ @typeName(T) ++ "." ++ name);
                    list[i] = .{
                        .desc = describe(FieldType),
                        .default = attrs.default_value_ptr,
                        .layout = .{
                            .offset = @offsetOf(T, name),
                            .size = @sizeOf(FieldType),
                            .name_offset = names.len,
                            .name_len = name.len,
                            .align_log2 = @backingInt(Alignment.of(FieldType)),
                        },
                    };
                    names = names ++ name;
                }
                const final_fields = list;
                const final_names = names[0..names.len].*;
                break :object Object{ .fields = &final_fields, .names = &final_names };
            };
            return .{ .object = object };
        },
        .array => |info| {
            if (info.sentinel_ptr != null or !fitsSequence(info.child, info.len)) return .{ .custom = Helpers(T).parseWithStd };
            return .{ .array = .{
                .child = describe(info.child),
                .elem_size = @sizeOf(info.child),
                .shape = .{
                    .len = info.len,
                    .align_log2 = @backingInt(Alignment.of(info.child)),
                    .bytes = info.child == u8,
                },
            } };
        },
        .pointer => |info| {
            if (@sizeOf(info.child) == 0) @compileError("json_decode does not parse pointers to zero-size types: " ++ @typeName(T));
            if (!fitsSequence(info.child, 0)) return .{ .custom = Helpers(T).parseWithStd };
            switch (info.size) {
                .one => return .{ .one = .{
                    .child = describe(info.child),
                    .set = Helpers(T).setOne,
                    .elem_size = @sizeOf(info.child),
                    .shape = .{ .align_log2 = @backingInt(Alignment.of(info.child)) },
                } },
                .slice => {
                    if (info.sentinel_ptr != null) return .{ .custom = Helpers(T).parseWithStd };
                    return .{ .slice = .{
                        .child = describe(info.child),
                        .set = Helpers(T).setSlice,
                        .elem_size = @sizeOf(info.child),
                        .shape = .{
                            .align_log2 = @backingInt(Alignment.of(info.child)),
                            .bytes = info.child == u8,
                            .mutable = !info.attrs.@"const",
                        },
                    } };
                },
                else => @compileError("Unable to parse into type '" ++ @typeName(T) ++ "'"),
            }
        },
        else => @compileError("Unable to parse into type '" ++ @typeName(T) ++ "'"),
    }
}

fn Helpers(comptime T: type) type {
    return struct {
        fn parseInt(slice: []const u8, out: *anyopaque) Error!void {
            const value: *T = @ptrCast(@alignCast(out));
            value.* = try sliceToInt(T, slice);
        }

        fn parseFloat(slice: []const u8, out: *anyopaque) Error!void {
            const value: *T = @ptrCast(@alignCast(out));
            value.* = try std.fmt.parseFloat(T, slice);
        }

        fn parseEnum(slice: []const u8, out: *anyopaque) Error!void {
            const value: *T = @ptrCast(@alignCast(out));
            value.* = try sliceToEnum(T, slice);
        }

        fn parseCustom(allocator: Allocator, source: *Scanner, options: json.ParseOptions, out: *anyopaque) Error!void {
            const value: *T = @ptrCast(@alignCast(out));
            value.* = try T.jsonParse(allocator, source, options);
        }

        fn parseWithStd(allocator: Allocator, source: *Scanner, options: json.ParseOptions, out: *anyopaque) Error!void {
            const value: *T = @ptrCast(@alignCast(out));
            value.* = try json.innerParse(T, allocator, source, options);
        }

        fn setNull(out: *anyopaque) void {
            const value: *T = @ptrCast(@alignCast(out));
            value.* = null;
        }

        fn parseSome(
            allocator: Allocator,
            source: *Scanner,
            options: *const Options,
            child: *const Desc,
            out: *anyopaque,
        ) Error!void {
            const Child = @typeInfo(T).optional.child;
            var payload: Child = undefined;
            if (comptime isLeaf(Child)) {
                try parseLeaf(allocator, source, options, child, @ptrCast(&payload));
            } else {
                try parseInto(allocator, source, options, child, @ptrCast(&payload));
            }
            const value: *T = @ptrCast(@alignCast(out));
            value.* = payload;
        }

        fn setSlice(out: *anyopaque, ptr: [*]u8, len: usize) void {
            const Elem = @typeInfo(T).pointer.child;
            const value: *T = @ptrCast(@alignCast(out));
            const items: [*]Elem = @ptrCast(@alignCast(ptr));
            value.* = items[0..len];
        }

        fn setOne(out: *anyopaque, ptr: [*]u8, len: usize) void {
            std.debug.assert(len == 1);
            const value: *T = @ptrCast(@alignCast(out));
            value.* = @ptrCast(@alignCast(ptr));
        }

        fn initVariant(out: *anyopaque, index: usize) *anyopaque {
            const info = @typeInfo(T).@"union";
            const value: *T = @ptrCast(@alignCast(out));
            switch (index) {
                inline 0...info.field_names.len - 1 => |i| {
                    const name = info.field_names[i];
                    if (info.field_types[i] == void) {
                        value.* = @unionInit(T, name, {});
                        return out;
                    }
                    value.* = @unionInit(T, name, undefined);
                    return @ptrCast(&@field(value.*, name));
                },
                else => unreachable,
            }
        }
    };
}

fn parseInto(
    allocator: Allocator,
    source: *Scanner,
    options: *const Options,
    desc: *const Desc,
    out: *anyopaque,
) Error!void {
    switch (desc.*) {
        .boolean => {
            const value: *bool = @ptrCast(out);
            value.* = switch (try source.next()) {
                .true => true,
                .false => false,
                else => return error.UnexpectedToken,
            };
        },
        .scalar => |parse| {
            const token = try source.nextAllocMax(allocator, .alloc_if_needed, options.std_options.max_value_len.?);
            defer freeAllocated(allocator, token);
            const slice = switch (token) {
                inline .number, .allocated_number, .string, .allocated_string => |slice| slice,
                else => return error.UnexpectedToken,
            };
            try parse(slice, out);
        },
        .optional => |optional| switch (try source.peekNextTokenType()) {
            .null => {
                _ = try source.next();
                optional.set_null(out);
            },
            else => try optional.parse_some(allocator, source, options, optional.child, out),
        },
        .object => |object| try parseObject(allocator, source, options, object, @ptrCast(out)),
        .slice => |seq| try parseSlice(allocator, source, options, seq, out),
        .array => |seq| try parseArray(allocator, source, options, seq, @ptrCast(out)),
        .one => |seq| {
            const item = allocator.rawAlloc(seq.elem_size, seq.alignment(), @returnAddress()) orelse return error.OutOfMemory;
            try parseInto(allocator, source, options, seq.child, item);
            seq.set(out, item, 1);
        },
        .tagged => |tagged| try parseTagged(allocator, source, options, tagged, out),
        .custom => |parse| try parse(allocator, source, options.std_options, out),
    }
}

fn parseObject(
    allocator: Allocator,
    source: *Scanner,
    options: *const Options,
    object: Object,
    base: [*]u8,
) Error!void {
    const fields = object.fields;
    if (.object_begin != try source.next()) return error.UnexpectedToken;

    var seen: std.bit_set.Static(max_fields) = .empty;
    var expected: usize = 0;
    while (true) {
        var name_token: ?Token = try source.nextAllocMax(allocator, .alloc_if_needed, options.std_options.max_value_len.?);
        const field_name = switch (name_token.?) {
            inline .string, .allocated_string => |slice| slice,
            .object_end => break,
            else => return error.UnexpectedToken,
        };

        const hit = expected < fields.len and nameEql(fields[expected].name(object.names), field_name);
        const start = if (hit) expected else 0;
        for (fields[start..], start..) |*field, i| {
            if (!(hit and i == start) and !nameEql(field.name(object.names), field_name)) continue;
            expected = i + 1;
            freeAllocated(allocator, name_token.?);
            name_token = null;
            if (seen.isSet(i)) switch (options.std_options.duplicate_field_behavior) {
                .use_first => {
                    var scratch: [scratch_bytes]u8 align(16) = undefined;
                    const size = field.layout.size;
                    const into: *anyopaque = if (size <= scratch.len and field.alignment().toByteUnits() <= 16)
                        &scratch
                    else
                        allocator.rawAlloc(size, field.alignment(), @returnAddress()) orelse return error.OutOfMemory;
                    try parseInto(allocator, source, options, field.desc, into);
                    break;
                },
                .@"error" => return error.DuplicateField,
                .use_last => {},
            };
            try parseLeaf(allocator, source, options, field.desc, base + field.layout.offset);
            seen.set(i);
            break;
        } else {
            freeAllocated(allocator, name_token.?);
            if (options.std_options.ignore_unknown_fields) {
                try source.skipValue();
            } else {
                return error.UnknownField;
            }
        }
    }

    for (fields, 0..) |*field, i| {
        if (seen.isSet(i)) continue;
        const default = field.default orelse return error.MissingField;
        const bytes: [*]const u8 = @ptrCast(default);
        const size = field.layout.size;
        @memcpy((base + field.layout.offset)[0..size], bytes[0..size]);
    }
}

inline fn parseLeaf(
    allocator: Allocator,
    source: *Scanner,
    options: *const Options,
    desc: *const Desc,
    out: *anyopaque,
) Error!void {
    switch (desc.*) {
        .scalar => |parse| {
            const token = try source.nextAllocMax(allocator, .alloc_if_needed, options.std_options.max_value_len.?);
            defer freeAllocated(allocator, token);
            const slice = switch (token) {
                inline .number, .allocated_number, .string, .allocated_string => |slice| slice,
                else => return error.UnexpectedToken,
            };
            try parse(slice, out);
        },
        .slice => |seq| {
            if (seq.shape.bytes and try source.peekNextTokenType() == .string) {
                const when: json.AllocWhen = if (seq.shape.mutable) .alloc_always else options.std_options.allocate.?;
                const slice = switch (try source.nextAllocMax(allocator, when, options.std_options.max_value_len.?)) {
                    inline .string, .allocated_string => |slice| slice,
                    else => unreachable,
                };
                const value: *[]const u8 = @ptrCast(@alignCast(out));
                value.* = slice;
                return;
            }
            try parseSlice(allocator, source, options, seq, out);
        },
        .optional => |optional| switch (try source.peekNextTokenType()) {
            .null => {
                _ = try source.next();
                optional.set_null(out);
            },
            else => try optional.parse_some(allocator, source, options, optional.child, out),
        },
        else => try parseInto(allocator, source, options, desc, out),
    }
}

fn isLeaf(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .int, .float => true,
        .@"enum" => !std.meta.hasFn(T, "jsonParse"),
        .pointer => |info| info.size == .slice and info.child == u8 and info.sentinel_ptr == null,
        else => false,
    };
}

inline fn nameEql(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    const len = a.len;
    if (len >= 8 and len <= 16) {
        return std.mem.readInt(u64, a[0..8], .little) == std.mem.readInt(u64, b[0..8], .little) and
            std.mem.readInt(u64, a[len - 8 ..][0..8], .little) == std.mem.readInt(u64, b[len - 8 ..][0..8], .little);
    }
    if (len >= 4 and len < 8) {
        return std.mem.readInt(u32, a[0..4], .little) == std.mem.readInt(u32, b[0..4], .little) and
            std.mem.readInt(u32, a[len - 4 ..][0..4], .little) == std.mem.readInt(u32, b[len - 4 ..][0..4], .little);
    }
    return std.mem.eql(u8, a, b);
}

fn parseSlice(
    allocator: Allocator,
    source: *Scanner,
    options: *const Options,
    seq: Sequence,
    out: *anyopaque,
) Error!void {
    switch (try source.peekNextTokenType()) {
        .array_begin => {
            if (seq.shape.bytes and options.text_only) return error.UnexpectedToken;
            _ = try source.next();
            var list: RawList = .{ .elem_size = seq.elem_size, .alignment = seq.alignment() };
            while (true) {
                switch (try source.peekNextTokenType()) {
                    .array_end => {
                        _ = try source.next();
                        break;
                    },
                    else => {},
                }
                const item = try list.addOne(allocator);
                try parseLeaf(allocator, source, options, seq.child, item);
            }
            const items = try list.toOwnedSlice(allocator);
            seq.set(out, items.ptr, list.len);
        },
        .string => {
            if (!seq.shape.bytes) return error.UnexpectedToken;
            const when: json.AllocWhen = if (seq.shape.mutable) .alloc_always else options.std_options.allocate.?;
            const slice = switch (try source.nextAllocMax(allocator, when, options.std_options.max_value_len.?)) {
                inline .string, .allocated_string => |slice| slice,
                else => unreachable,
            };
            seq.set(out, @constCast(slice.ptr), slice.len);
        },
        else => return error.UnexpectedToken,
    }
}

fn parseArray(
    allocator: Allocator,
    source: *Scanner,
    options: *const Options,
    seq: Sequence,
    base: [*]u8,
) Error!void {
    switch (try source.peekNextTokenType()) {
        .array_begin => {
            if (seq.shape.bytes and options.text_only) return error.UnexpectedToken;
            std.debug.assert(.array_begin == try source.next());
            for (0..seq.shape.len) |i| {
                try parseInto(allocator, source, options, seq.child, base + i * seq.elem_size);
            }
            if (.array_end != try source.next()) return error.UnexpectedToken;
        },
        .string => {
            if (!seq.shape.bytes) return error.UnexpectedToken;
            const len = seq.shape.len;
            var i: usize = 0;
            while (true) {
                switch (try source.next()) {
                    .string => |slice| {
                        if (i + slice.len != len) return error.LengthMismatch;
                        @memcpy(base[i..][0..slice.len], slice);
                        break;
                    },
                    .partial_string => |slice| {
                        if (i + slice.len > len) return error.LengthMismatch;
                        @memcpy(base[i..][0..slice.len], slice);
                        i += slice.len;
                    },
                    inline .partial_string_escaped_1,
                    .partial_string_escaped_2,
                    .partial_string_escaped_3,
                    .partial_string_escaped_4,
                    => |arr| {
                        if (i + arr.len > len) return error.LengthMismatch;
                        @memcpy(base[i..][0..arr.len], arr[0..]);
                        i += arr.len;
                    },
                    else => unreachable,
                }
            }
        },
        else => return error.UnexpectedToken,
    }
}

fn parseTagged(
    allocator: Allocator,
    source: *Scanner,
    options: *const Options,
    tagged: Tagged,
    out: *anyopaque,
) Error!void {
    if (.object_begin != try source.next()) return error.UnexpectedToken;

    var name_token: ?Token = try source.nextAllocMax(allocator, .alloc_if_needed, options.std_options.max_value_len.?);
    const field_name = switch (name_token.?) {
        inline .string, .allocated_string => |slice| slice,
        else => return error.UnexpectedToken,
    };

    for (tagged.variants, 0..) |variant, i| {
        if (!std.mem.eql(u8, variant.name, field_name)) continue;
        freeAllocated(allocator, name_token.?);
        name_token = null;
        const payload = tagged.init(out, i);
        if (variant.desc) |desc| {
            try parseInto(allocator, source, options, desc, payload);
        } else {
            if (.object_begin != try source.next()) return error.UnexpectedToken;
            if (.object_end != try source.next()) return error.UnexpectedToken;
        }
        break;
    } else {
        return error.UnknownField;
    }

    if (.object_end != try source.next()) return error.UnexpectedToken;
}

const RawList = struct {
    elem_size: usize,
    alignment: Alignment,
    items: [*]u8 = undefined,
    len: usize = 0,
    capacity: usize = 0,

    fn addOne(list: *RawList, allocator: Allocator) Allocator.Error!*anyopaque {
        if (list.len == list.capacity) {
            const capacity = list.capacity +| list.capacity / 2 +| 8;
            const bytes = std.math.mul(usize, capacity, list.elem_size) catch return error.OutOfMemory;
            const grown = allocator.rawAlloc(bytes, list.alignment, @returnAddress()) orelse return error.OutOfMemory;
            if (list.capacity != 0) {
                @memcpy(grown[0 .. list.len * list.elem_size], list.items[0 .. list.len * list.elem_size]);
                allocator.rawFree(list.items[0 .. list.capacity * list.elem_size], list.alignment, @returnAddress());
            }
            list.items = grown;
            list.capacity = capacity;
        }
        const item = list.items + list.len * list.elem_size;
        list.len += 1;
        return item;
    }

    fn toOwnedSlice(list: *RawList, allocator: Allocator) Allocator.Error![]u8 {
        const len = list.len * list.elem_size;
        if (list.capacity == 0) {
            const empty: [*]u8 = @ptrFromInt(list.alignment.toByteUnits());
            return empty[0..0];
        }
        const old = list.items[0 .. list.capacity * list.elem_size];
        if (allocator.rawRemap(old, list.alignment, len, @returnAddress())) |items| {
            return items[0..len];
        }
        const items = allocator.rawAlloc(len, list.alignment, @returnAddress()) orelse return error.OutOfMemory;
        @memcpy(items[0..len], list.items[0..len]);
        allocator.rawFree(old, list.alignment, @returnAddress());
        return items[0..len];
    }
};

fn freeAllocated(allocator: Allocator, token: Token) void {
    switch (token) {
        .allocated_number, .allocated_string => |slice| allocator.free(slice),
        else => {},
    }
}

const IntParseError = error{
    InvalidCharacter,
    InvalidNumber,
    Overflow,
};

const ParsedDecimalInt = struct {
    negative: bool,
    magnitude: u128,
};

fn parseDecimalInt(slice: []const u8, max_pos: u128, max_neg: u128) IntParseError!ParsedDecimalInt {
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
        if (saw_dot and frac_digits < 1_000_000_000) {
            frac_digits += 1;
        }
        if (b == '0') {
            if (seen_nonzero and trailing_zeros < 1_000_000_000) {
                trailing_zeros += 1;
            }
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
            if (exp_mag < exp_cap) {
                exp_mag = @min(exp_cap, exp_mag * 10 + (b - '0'));
            }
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

fn floatToInt(comptime T: type, f: f64) error{ InvalidNumber, Overflow }!T {
    if (std.math.isNan(f)) return error.InvalidNumber;
    if (std.math.isInf(f)) return error.Overflow;
    if (@round(f) != f) return error.InvalidNumber;
    const info = @typeInfo(T).int;
    if (info.bits == 0) {
        return if (f == 0) 0 else error.Overflow;
    }
    const max_exclusive: f64 = comptime if (info.signedness == .unsigned)
        std.math.ldexp(@as(f64, 1.0), info.bits)
    else
        std.math.ldexp(@as(f64, 1.0), info.bits - 1);
    const min_inclusive: f64 = comptime if (info.signedness == .unsigned)
        0.0
    else
        -std.math.ldexp(@as(f64, 1.0), info.bits - 1);
    if (f < min_inclusive or f >= max_exclusive) return error.Overflow;
    return @intFromFloat(f);
}

fn sliceToInt(comptime T: type, slice: []const u8) IntParseError!T {
    if (json.isNumberFormattedLikeAnInteger(slice))
        return std.fmt.parseInt(T, slice, 10);
    const info = @typeInfo(T).int;
    const max_pos: u128 = @intCast(std.math.maxInt(T));
    const max_neg: u128 = if (info.signedness == .unsigned or info.bits == 0)
        0
    else
        @as(u128, 1) << @intCast(info.bits - 1);
    const parsed = parseDecimalInt(slice, max_pos, max_neg) catch |err| switch (err) {
        error.InvalidCharacter => {
            const float = std.fmt.parseFloat(f64, slice) catch return error.InvalidCharacter;
            return floatToInt(T, float);
        },
        else => return err,
    };
    if (info.bits == 0) {
        if (parsed.magnitude != 0) return error.Overflow;
        return 0;
    }
    if (info.signedness == .unsigned) return @intCast(parsed.magnitude);
    if (!parsed.negative) return @intCast(parsed.magnitude);
    if (parsed.magnitude == max_neg) return std.math.minInt(T);
    return -@as(T, @intCast(parsed.magnitude));
}

fn sliceToEnum(comptime T: type, slice: []const u8) !T {
    if (std.meta.stringToEnum(T, slice)) |value| return value;
    if (!json.isNumberFormattedLikeAnInteger(slice)) return error.InvalidEnumTag;
    const n = std.fmt.parseInt(@typeInfo(T).@"enum".tag_type, slice, 10) catch return error.InvalidEnumTag;
    return std.enums.fromInt(T, n) orelse return error.InvalidEnumTag;
}

const testing = std.testing;

const TestCustom = struct {
    doubled: i64,

    pub fn jsonParse(allocator: Allocator, source: anytype, options: json.ParseOptions) !TestCustom {
        const raw = try json.innerParse(i64, allocator, source, options);
        return .{ .doubled = raw * 2 };
    }
};
