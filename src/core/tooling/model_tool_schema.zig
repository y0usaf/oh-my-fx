const std = @import("std");
const text_utils = @import("../shared/text_utils.zig");

pub const description_max_bytes: usize = 1024;
pub const truncation_marker = "... [truncated]";

pub const JsonType = enum {
    string,
    integer,
    boolean,
    object,
    array,
};

const no_u32_bound = std.math.maxInt(u32);
const no_u64_bound = std.math.maxInt(u64);
const no_index: u16 = std.math.maxInt(u16);

const PackedSpan = struct {
    off: u16 = 0,
    len: u16 = 0,

    fn slice(self: PackedSpan, blob: []const u8) []const u8 {
        if (self.len == 0) return "";
        return blob[self.off..][0..self.len];
    }
};

const PackedWordIter = struct {
    bytes: []const u8,
    offset: usize = 0,

    fn next(self: *PackedWordIter) ?[]const u8 {
        if (self.offset >= self.bytes.len) return null;
        const len = self.bytes[self.offset];
        self.offset += 1;
        const word = self.bytes[self.offset..][0..len];
        self.offset += len;
        return word;
    }
};

const PropertyShape = union(enum) {
    enum_values: []const []const u8,
    object: *const ObjectSchemaSpec,
    array_values: struct {
        json_type: JsonType,
        enum_values: []const []const u8 = &.{},
    },
    array_objects: *const ObjectSchemaSpec,
};

pub const PropertyBounds = struct {
    min_length: u32 = no_u32_bound,
    max_length: u32 = no_u32_bound,
    minimum: u64 = no_u64_bound,
    maximum: u64 = no_u64_bound,
    min_items: u32 = no_u32_bound,
    max_items: u32 = no_u32_bound,

    fn eql(a: PropertyBounds, b: PropertyBounds) bool {
        return a.min_length == b.min_length and
            a.max_length == b.max_length and
            a.minimum == b.minimum and
            a.maximum == b.maximum and
            a.min_items == b.min_items and
            a.max_items == b.max_items;
    }
};

const no_property_bounds = PropertyBounds{};

pub const Property = struct {
    name: []const u8,
    description: []const u8 = "",
    shape: ?*const PropertyShape = null,
    bounds: ?*const PropertyBounds = null,
    json_type: JsonType,
};

pub const ObjectSchemaSpec = struct {
    properties: []const Property = &.{},
    required: []const []const u8 = &.{},
    additional_properties: ?bool = null,
    min_properties: u32 = no_u32_bound,
    max_properties: u32 = no_u32_bound,
    one_of: []const ObjectSchemaSpec = &.{},
};

const PackedShapeKind = enum(u8) {
    none,
    enum_values,
    object,
    array_values,
    array_objects,
};

pub const PackedProperty = struct {
    name: PackedSpan,
    description: PackedSpan,
    shape_payload: PackedSpan = .{},
    shape_object_index: u16 = no_index,
    bounds_index: u16 = no_index,
    json_type: JsonType,
    shape_kind: PackedShapeKind = .none,
    array_item_type: JsonType = .string,

    fn eql(a: PackedProperty, b: PackedProperty) bool {
        return a.name.off == b.name.off and a.name.len == b.name.len and
            a.description.off == b.description.off and a.description.len == b.description.len and
            a.shape_payload.off == b.shape_payload.off and a.shape_payload.len == b.shape_payload.len and
            a.shape_object_index == b.shape_object_index and
            a.bounds_index == b.bounds_index and
            a.json_type == b.json_type and
            a.shape_kind == b.shape_kind and
            a.array_item_type == b.array_item_type;
    }
};

const AdditionalProps = enum(u8) {
    unset,
    false_val,
    true_val,

    fn fromOptional(v: ?bool) AdditionalProps {
        return if (v) |b| (if (b) .true_val else .false_val) else .unset;
    }

    fn toOptional(self: AdditionalProps) ?bool {
        return switch (self) {
            .unset => null,
            .false_val => false,
            .true_val => true,
        };
    }
};

pub const PackedObject = struct {
    props_start: u16 = 0,
    one_of_start: u16 = 0,
    required: PackedSpan = .{},
    min_properties: u32 = no_u32_bound,
    max_properties: u32 = no_u32_bound,
    props_len: u8 = 0,
    one_of_len: u8 = 0,
    additional_properties: AdditionalProps = .unset,
};

pub const PackedSchemaPool = struct {
    blob: []const u8 = "",
    properties: []const PackedProperty = &.{},
    objects: []const PackedObject = &.{},
    bounds: []const PropertyBounds = &.{},
};

pub const ObjectSchema = struct {
    pool: ?*const PackedSchemaPool = null,
    object_index: u16 = 0,

    pub fn pack(comptime spec: ObjectSchemaSpec) ObjectSchema {
        return packMany(.{ .root = spec }).root;
    }

    pub fn propertyCount(self: ObjectSchema) usize {
        const p = self.pool orelse return 0;
        return p.objects[self.object_index].props_len;
    }

    pub fn propertyName(self: ObjectSchema, index: usize) []const u8 {
        const p = self.pool.?;
        const obj = p.objects[self.object_index];
        return p.properties[obj.props_start + index].name.slice(p.blob);
    }

    pub fn propertyDescription(self: ObjectSchema, index: usize) []const u8 {
        const p = self.pool.?;
        const obj = p.objects[self.object_index];
        return p.properties[obj.props_start + index].description.slice(p.blob);
    }

    pub fn propertyBounds(self: ObjectSchema, index: usize) ?PropertyBounds {
        const p = self.pool.?;
        const obj = p.objects[self.object_index];
        const idx = p.properties[obj.props_start + index].bounds_index;
        if (idx == no_index) return null;
        return p.bounds[idx];
    }

    pub fn propertyIndex(self: ObjectSchema, name: []const u8) ?usize {
        const count = self.propertyCount();
        for (0..count) |i| {
            if (std.mem.eql(u8, self.propertyName(i), name)) return i;
        }
        return null;
    }

    pub fn hasProperty(self: ObjectSchema, name: []const u8) bool {
        return self.propertyIndex(name) != null;
    }

    pub fn additionalProperties(self: ObjectSchema) ?bool {
        const p = self.pool orelse return null;
        return p.objects[self.object_index].additional_properties.toOptional();
    }
};

fn SchemaSetType(comptime Specs: type) type {
    const names = @typeInfo(Specs).@"struct".field_names;
    const types: [names.len]type = @splat(ObjectSchema);
    return @Struct(.auto, null, names, &types, &@splat(.{}));
}

fn specCapacity(comptime spec: ObjectSchemaSpec) struct { bytes: usize, props: usize, objs: usize, bounds: usize } {
    var bytes: usize = 0;
    var props: usize = spec.properties.len;
    var objs: usize = 1;
    var bounds: usize = 0;
    for (spec.required) |r| bytes += 1 + r.len;
    for (spec.properties) |prop| {
        bytes += prop.name.len + prop.description.len;
        if (prop.bounds != null) bounds += 1;
        if (prop.shape) |shape| switch (shape.*) {
            .enum_values => |vals| {
                for (vals) |v| bytes += 1 + v.len;
            },
            .array_values => |av| {
                for (av.enum_values) |v| bytes += 1 + v.len;
            },
            .object => |nested| {
                const sub = specCapacity(nested.*);
                bytes += sub.bytes;
                props += sub.props;
                objs += sub.objs;
                bounds += sub.bounds;
            },
            .array_objects => |nested| {
                const sub = specCapacity(nested.*);
                bytes += sub.bytes;
                props += sub.props;
                objs += sub.objs;
                bounds += sub.bounds;
            },
        };
    }
    for (spec.one_of) |alt| {
        const sub = specCapacity(alt);
        bytes += sub.bytes;
        props += sub.props;
        objs += sub.objs;
        bounds += sub.bounds;
    }
    return .{ .bytes = bytes, .props = props, .objs = objs, .bounds = bounds };
}

pub fn packMany(comptime specs: anytype) SchemaSetType(@TypeOf(specs)) {
    const Specs = @TypeOf(specs);
    const Result = SchemaSetType(Specs);
    const names = @typeInfo(Specs).@"struct".field_names;

    const Storage = comptime blk: {
        @setEvalBranchQuota(10_000_000);
        var cap_bytes: usize = 1;
        var cap_props: usize = 1;
        var cap_objs: usize = 1;
        var cap_bounds: usize = 1;
        for (names) |field_name| {
            const c = specCapacity(@field(specs, field_name));
            cap_bytes += c.bytes;
            cap_props += c.props;
            cap_objs += c.objs;
            cap_bounds += c.bounds;
        }

        var blob_buf: [cap_bytes]u8 = undefined;
        var blob_len: usize = 0;
        var prop_buf: [cap_props]PackedProperty = undefined;
        var prop_len: usize = 0;
        var obj_buf: [cap_objs]PackedObject = undefined;
        var obj_len: usize = 0;
        var bounds_buf: [cap_bounds]PropertyBounds = undefined;
        var bounds_len: usize = 0;

        const helper = struct {
            fn internBytes(b: []u8, bl: *usize, bytes: []const u8) PackedSpan {
                if (bytes.len == 0) return .{ .off = 0, .len = 0 };
                if (bytes.len > std.math.maxInt(u16)) @compileError("tool schema string exceeds u16");
                if (std.mem.find(u8, b[0..bl.*], bytes)) |existing| {
                    return .{ .off = @intCast(existing), .len = @intCast(bytes.len) };
                }
                const off = bl.*;
                if (off + bytes.len >= std.math.maxInt(u16)) @compileError("tool schema blob exceeds u16");
                @memcpy(b[off..][0..bytes.len], bytes);
                bl.* = off + bytes.len;
                return .{ .off = @intCast(off), .len = @intCast(bytes.len) };
            }

            fn internWords(b: []u8, bl: *usize, words: []const []const u8) PackedSpan {
                if (words.len == 0) return .{ .off = 0, .len = 0 };
                var tmp: [2048]u8 = undefined;
                var pos: usize = 0;
                for (words) |w| {
                    if (w.len > std.math.maxInt(u8)) @compileError("tool schema word exceeds u8");
                    tmp[pos] = @intCast(w.len);
                    pos += 1;
                    @memcpy(tmp[pos..][0..w.len], w);
                    pos += w.len;
                }
                return internBytes(b, bl, tmp[0..pos]);
            }

            fn internBounds(bb: []PropertyBounds, bbl: *usize, value: PropertyBounds) u16 {
                for (bb[0..bbl.*], 0..) |existing, i| {
                    if (existing.eql(value)) return @intCast(i);
                }
                const idx = bbl.*;
                bb[idx] = value;
                bbl.* = idx + 1;
                return @intCast(idx);
            }

            fn internObject(
                b: []u8,
                bl: *usize,
                p: []PackedProperty,
                pl: *usize,
                o: []PackedObject,
                ol: *usize,
                bb: []PropertyBounds,
                bbl: *usize,
                spec: ObjectSchemaSpec,
                slot: usize,
            ) void {
                var tmp_props: [64]PackedProperty = undefined;
                if (spec.properties.len > tmp_props.len) @compileError("tool schema property count exceeds staging buffer");
                for (spec.properties, 0..) |prop, i| {
                    var packed_prop: PackedProperty = .{
                        .name = internBytes(b, bl, prop.name),
                        .description = internBytes(b, bl, prop.description),
                        .json_type = prop.json_type,
                        .bounds_index = if (prop.bounds) |bnd| internBounds(bb, bbl, bnd.*) else no_index,
                    };
                    if (prop.shape) |shape| switch (shape.*) {
                        .enum_values => |vals| {
                            packed_prop.shape_kind = .enum_values;
                            packed_prop.shape_payload = internWords(b, bl, vals);
                        },
                        .array_values => |av| {
                            packed_prop.shape_kind = .array_values;
                            packed_prop.array_item_type = av.json_type;
                            packed_prop.shape_payload = internWords(b, bl, av.enum_values);
                        },
                        .object => |nested| {
                            const nested_idx = ol.*;
                            ol.* += 1;
                            internObject(b, bl, p, pl, o, ol, bb, bbl, nested.*, nested_idx);
                            packed_prop.shape_kind = .object;
                            packed_prop.shape_object_index = @intCast(nested_idx);
                        },
                        .array_objects => |nested| {
                            const nested_idx = ol.*;
                            ol.* += 1;
                            internObject(b, bl, p, pl, o, ol, bb, bbl, nested.*, nested_idx);
                            packed_prop.shape_kind = .array_objects;
                            packed_prop.shape_object_index = @intCast(nested_idx);
                        },
                    };
                    tmp_props[i] = packed_prop;
                }

                var props_start: usize = 0;
                if (spec.properties.len > 0) {
                    var found: ?usize = null;
                    if (pl.* >= spec.properties.len) {
                        var start: usize = 0;
                        while (start + spec.properties.len <= pl.*) : (start += 1) {
                            var all_eq = true;
                            for (0..spec.properties.len) |j| {
                                if (!p[start + j].eql(tmp_props[j])) {
                                    all_eq = false;
                                    break;
                                }
                            }
                            if (all_eq) {
                                found = start;
                                break;
                            }
                        }
                    }
                    if (found) |start| {
                        props_start = start;
                    } else {
                        props_start = pl.*;
                        for (0..spec.properties.len) |j| p[props_start + j] = tmp_props[j];
                        pl.* = props_start + spec.properties.len;
                    }
                }

                var one_of_start: usize = 0;
                if (spec.one_of.len > 0) {
                    one_of_start = ol.*;
                    ol.* += spec.one_of.len;
                    for (spec.one_of, 0..) |alt, i| {
                        internObject(b, bl, p, pl, o, ol, bb, bbl, alt, one_of_start + i);
                    }
                }

                o[slot] = .{
                    .props_start = @intCast(props_start),
                    .props_len = @intCast(spec.properties.len),
                    .one_of_start = @intCast(one_of_start),
                    .one_of_len = @intCast(spec.one_of.len),
                    .required = internWords(b, bl, spec.required),
                    .min_properties = spec.min_properties,
                    .max_properties = spec.max_properties,
                    .additional_properties = AdditionalProps.fromOptional(spec.additional_properties),
                };
            }
        };

        var root_indices: [names.len]u16 = undefined;
        for (names, 0..) |field_name, i| {
            const idx = obj_len;
            obj_len += 1;
            helper.internObject(
                &blob_buf,
                &blob_len,
                &prop_buf,
                &prop_len,
                &obj_buf,
                &obj_len,
                &bounds_buf,
                &bounds_len,
                @field(specs, field_name),
                idx,
            );
            root_indices[i] = @intCast(idx);
        }

        const final_blob = blob_buf[0..blob_len].*;
        const final_props = prop_buf[0..prop_len].*;
        const final_objs = obj_buf[0..obj_len].*;
        const final_bounds = bounds_buf[0..bounds_len].*;
        const final_roots = root_indices;
        break :blk struct {
            const blob = final_blob;
            const properties = final_props;
            const objects = final_objs;
            const bounds = final_bounds;
            const pool: PackedSchemaPool = .{
                .blob = &blob,
                .properties = &properties,
                .objects = &objects,
                .bounds = &bounds,
            };
            const roots = final_roots;
        };
    };

    var result: Result = undefined;
    inline for (names, 0..) |field_name, i| {
        @field(result, field_name) = .{ .pool = &Storage.pool, .object_index = Storage.roots[i] };
    }
    return result;
}

pub const FunctionSchema = struct {
    name: []const u8,
    description: []const u8,
    input_schema: ObjectSchema = .{},
};

fn typeContainsPointer(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .pointer => true,
        .optional => |opt| typeContainsPointer(opt.child),
        .array => |arr| typeContainsPointer(arr.child),
        .@"struct" => |s| {
            inline for (s.field_types) |ft| {
                if (typeContainsPointer(ft)) return true;
            }
            return false;
        },
        .@"union" => |u| {
            inline for (u.field_types) |ft| {
                if (typeContainsPointer(ft)) return true;
            }
            return false;
        },
        else => false,
    };
}

fn cappedDescriptionAlloc(alloc: std.mem.Allocator, text: []const u8) ![]u8 {
    if (text.len <= description_max_bytes) return alloc.dupe(u8, text);

    const prefix_len = description_max_bytes - truncation_marker.len;
    var out = try alloc.alloc(u8, description_max_bytes);
    @memcpy(out[0..prefix_len], text[0..prefix_len]);
    @memcpy(out[prefix_len..], truncation_marker);
    return out;
}

pub fn writeCappedDescriptionJsonString(
    alloc: std.mem.Allocator,
    writer: *std.Io.Writer,
    text: []const u8,
) !void {
    const capped_description = try cappedDescriptionAlloc(alloc, text);
    defer alloc.free(capped_description);
    try text_utils.writeJsonCompact(capped_description, writer);
}

fn writeFunctionSchemaOpen(
    writer: *std.Io.Writer,
    name: []const u8,
    description: []const u8,
) !void {
    try writer.writeAll("{\"type\":\"function\",\"name\":");
    try text_utils.writeJsonCompact(name, writer);
    try writer.writeAll(",\"description\":");
    try text_utils.writeJsonCompact(description, writer);
    try writer.writeAll(",\"inputSchema\":");
}

pub fn writeBuiltinFunctionSchema(
    alloc: std.mem.Allocator,
    writer: *std.Io.Writer,
    schema: FunctionSchema,
) !void {
    const description = try cappedDescriptionAlloc(alloc, schema.description);
    defer alloc.free(description);
    try writeFunctionSchemaOpen(writer, schema.name, description);
    try writeObjectSchema(alloc, writer, schema.input_schema);
    try writer.writeByte('}');
}

pub fn builtinFunctionSchemaJsonAlloc(alloc: std.mem.Allocator, schema: FunctionSchema) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try writeBuiltinFunctionSchema(alloc, &out.writer, schema);
    return try out.toOwnedSlice();
}

pub fn dynamicFunctionSchemaJsonAlloc(
    alloc: std.mem.Allocator,
    name: []const u8,
    description: []const u8,
    input_schema_json: []const u8,
) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try writeFunctionSchemaOpen(&out.writer, name, description);
    try out.writer.writeAll(input_schema_json);
    try out.writer.writeByte('}');
    return try out.toOwnedSlice();
}

pub fn writeObjectSchema(
    alloc: std.mem.Allocator,
    writer: *std.Io.Writer,
    schema: ObjectSchema,
) anyerror!void {
    return writeDescribedObjectSchema(alloc, writer, schema, "");
}

fn writeDescribedObjectSchema(
    alloc: std.mem.Allocator,
    writer: *std.Io.Writer,
    schema: ObjectSchema,
    description: []const u8,
) anyerror!void {
    const pool = schema.pool orelse {
        try writer.writeAll("{\"type\":\"object\",\"properties\":{}");
        try writeDescriptionMember(alloc, writer, description);
        try writer.writeByte('}');
        return;
    };
    const obj = pool.objects[schema.object_index];
    if (obj.one_of_len > 0) {
        if (obj.props_len > 0 or
            obj.required.len > 0 or
            obj.additional_properties != .unset or
            obj.min_properties != no_u32_bound or
            obj.max_properties != no_u32_bound)
        {
            return error.InvalidObjectSchema;
        }
        try writer.writeAll("{\"oneOf\":[");
        for (0..obj.one_of_len) |index| {
            if (index > 0) try writer.writeByte(',');
            try writeObjectSchema(alloc, writer, .{
                .pool = pool,
                .object_index = obj.one_of_start + @as(u16, @intCast(index)),
            });
        }
        try writer.writeByte(']');
        try writeDescriptionMember(alloc, writer, description);
        try writer.writeByte('}');
        return;
    }

    try writer.writeAll("{\"type\":\"object\",\"properties\":{");
    for (0..obj.props_len) |index| {
        const property = pool.properties[obj.props_start + index];
        if (index > 0) try writer.writeByte(',');
        try text_utils.writeJsonCompact(property.name.slice(pool.blob), writer);
        try writer.writeByte(':');
        try writePropertySchema(alloc, writer, pool, property);
    }
    try writer.writeByte('}');
    if (obj.additional_properties.toOptional()) |value| {
        try writer.writeAll(",\"additionalProperties\":");
        try writer.writeAll(if (value) "true" else "false");
    }
    if (obj.min_properties != no_u32_bound) try writer.print(",\"minProperties\":{d}", .{obj.min_properties});
    if (obj.max_properties != no_u32_bound) try writer.print(",\"maxProperties\":{d}", .{obj.max_properties});
    if (obj.required.len > 0) {
        try writer.writeAll(",\"required\":[");
        var req_iter: PackedWordIter = .{ .bytes = obj.required.slice(pool.blob) };
        var index: usize = 0;
        while (req_iter.next()) |name| : (index += 1) {
            if (index > 0) try writer.writeByte(',');
            try text_utils.writeJsonCompact(name, writer);
        }
        try writer.writeByte(']');
    }
    try writeDescriptionMember(alloc, writer, description);
    try writer.writeByte('}');
}

fn writeDescriptionMember(
    alloc: std.mem.Allocator,
    writer: *std.Io.Writer,
    description: []const u8,
) anyerror!void {
    if (description.len == 0) return;
    try writer.writeAll(",\"description\":");
    try writeCappedDescriptionJsonString(alloc, writer, description);
}

fn writePropertySchema(
    alloc: std.mem.Allocator,
    writer: *std.Io.Writer,
    pool: *const PackedSchemaPool,
    property: PackedProperty,
) anyerror!void {
    const desc = property.description.slice(pool.blob);
    if (property.shape_kind == .object) {
        try writeDescribedObjectSchema(alloc, writer, .{
            .pool = pool,
            .object_index = property.shape_object_index,
        }, desc);
        return;
    }
    try writer.writeAll("{\"type\":");
    try text_utils.writeJsonCompact(@tagName(property.json_type), writer);
    if (property.shape_kind == .enum_values) {
        try writer.writeAll(",\"enum\":[");
        var val_iter: PackedWordIter = .{ .bytes = property.shape_payload.slice(pool.blob) };
        var index: usize = 0;
        while (val_iter.next()) |value| : (index += 1) {
            if (index > 0) try writer.writeByte(',');
            try text_utils.writeJsonCompact(value, writer);
        }
        try writer.writeByte(']');
    }
    const bounds = if (property.bounds_index != no_index) &pool.bounds[property.bounds_index] else &no_property_bounds;
    if (bounds.min_length != no_u32_bound) try writer.print(",\"minLength\":{d}", .{bounds.min_length});
    if (bounds.max_length != no_u32_bound) try writer.print(",\"maxLength\":{d}", .{bounds.max_length});
    if (bounds.minimum != no_u64_bound) try writer.print(",\"minimum\":{d}", .{bounds.minimum});
    if (bounds.maximum != no_u64_bound) try writer.print(",\"maximum\":{d}", .{bounds.maximum});
    try writeDescriptionMember(alloc, writer, desc);
    if (bounds.min_items != no_u32_bound) try writer.print(",\"minItems\":{d}", .{bounds.min_items});
    if (bounds.max_items != no_u32_bound) try writer.print(",\"maxItems\":{d}", .{bounds.max_items});
    switch (property.shape_kind) {
        .array_values => {
            try writer.writeAll(",\"items\":{\"type\":");
            try text_utils.writeJsonCompact(@tagName(property.array_item_type), writer);
            if (property.shape_payload.len > 0) {
                try writer.writeAll(",\"enum\":[");
                var val_iter: PackedWordIter = .{ .bytes = property.shape_payload.slice(pool.blob) };
                var index: usize = 0;
                while (val_iter.next()) |value| : (index += 1) {
                    if (index > 0) try writer.writeByte(',');
                    try text_utils.writeJsonCompact(value, writer);
                }
                try writer.writeByte(']');
            }
            try writer.writeByte('}');
        },
        .array_objects => {
            try writer.writeAll(",\"items\":");
            try writeObjectSchema(alloc, writer, .{
                .pool = pool,
                .object_index = property.shape_object_index,
            });
        },
        else => {},
    }
    try writer.writeByte('}');
}
