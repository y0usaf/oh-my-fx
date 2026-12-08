const std = @import("std");

fn field(value: std.json.Value, name: []const u8) ?std.json.Value {
    if (value != .object) return null;
    return value.object.get(name);
}

fn isKeyName(name: []const u8) bool {
    const rest = std.mem.cutPrefix(u8, name, "sh.fx/") orelse return false;
    if (rest.len == 0 or !std.ascii.isLower(rest[0])) return false;
    for (rest[1..]) |c| {
        if (!std.ascii.isAlphanumeric(c)) return false;
    }
    return true;
}

fn localDef(defs: std.json.Value, ref: []const u8) ?std.json.Value {
    const name = std.mem.cutPrefix(u8, ref, "#/$defs/") orelse return null;
    return field(defs, name);
}

fn checkRefs(
    value: std.json.Value,
    fx_defs: std.json.Value,
    acp_defs: std.json.Value,
    refs: *usize,
) error{TestUnexpectedResult}!void {
    switch (value) {
        .object => |object| for (object.keys(), object.values()) |key, child| {
            if (!std.mem.eql(u8, key, "$ref")) {
                try checkRefs(child, fx_defs, acp_defs, refs);
                continue;
            }
            const ref = if (child == .string) child.string else "";
            const found = if (std.mem.cutPrefix(u8, ref, "acp/v1/schema.json#/$defs/")) |name|
                field(acp_defs, name)
            else
                localDef(fx_defs, ref);
            if (found == null) {
                std.debug.print("sh-fx.schema.json refers to \"{s}\", which names no type\n", .{ref});
                return error.TestUnexpectedResult;
            }
            refs.* += 1;
        },
        .array => |array| for (array.items) |child| try checkRefs(child, fx_defs, acp_defs, refs),
        else => {},
    }
}

fn expectMetaKeyNames(value: std.json.Value) !void {
    switch (value) {
        .object => |object| {
            for (object.keys(), object.values()) |key, child| {
                if (std.mem.eql(u8, key, "_meta")) try expectMetaObjectKeys(child);
                try expectMetaKeyNames(child);
            }
        },
        .array => |array| for (array.items) |child| try expectMetaKeyNames(child),
        else => {},
    }
}

fn expectMetaObjectKeys(meta: std.json.Value) !void {
    if (meta != .object) {
        std.debug.print("sh-fx.md has a _meta value that is not a JSON object\n", .{});
        return error.TestUnexpectedResult;
    }
    for (meta.object.keys()) |key| {
        if (!isKeyName(key)) {
            std.debug.print("sh-fx.md has the _meta key {s}, which is not an sh.fx key name\n", .{key});
            return error.TestUnexpectedResult;
        }
    }
}
