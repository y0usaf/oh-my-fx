const std = @import("std");
const toolbox = @import("../tooling/toolbox.zig");

pub const Placement = enum {
    toolbox,
    direct,

    pub fn parse(text: []const u8) ?Placement {
        inline for (@typeInfo(Placement).@"enum".field_names) |name| {
            if (std.ascii.eqlIgnoreCase(text, name)) return @field(Placement, name);
        }
        return null;
    }
};

pub const Tool = enum {
    glob_files,
    grep_files,
    read_file,
    write_file,
    edit_file,
    web_fetch,
    web_search,
    shell,
    monitor,
    install_skill,
    subagent,
    ask_user_question,
    read_tool_result,

    pub fn parse(name: []const u8) ?Tool {
        return std.meta.stringToEnum(Tool, name);
    }
};

pub const tool_count = @typeInfo(Tool).@"enum".field_names.len;

pub const movable_list = blk: {
    var out: []const u8 = "";
    for (@typeInfo(Tool).@"enum".field_names, 0..) |name, index| {
        out = out ++ (if (index > 0) ", " else "") ++ name;
    }
    break :blk out;
};

pub const setting_keys = blk: {
    var keys: [tool_count][]const u8 = undefined;
    for (@typeInfo(Tool).@"enum".field_names, 0..) |name, index| keys[index] = "tool_placement." ++ name;
    break :blk keys;
};

pub fn toolOfKey(key: []const u8) ?Tool {
    const prefix = "tool_placement.";
    if (!std.mem.startsWith(u8, key, prefix)) return null;
    return Tool.parse(key[prefix.len..]);
}

pub fn placementOf(settings: Overrides, tool: Tool) Placement {
    if (settings.get(tool)) |placement| return placement;
    for (toolbox.default_behind) |name| {
        if (std.mem.eql(u8, name, @tagName(tool))) return .toolbox;
    }
    return .direct;
}

pub const Override = struct {
    tool: Tool,
    placement: Placement,
};

pub const Overrides = struct {
    placements: [tool_count]?Placement = @splat(null),

    pub fn set(self: *Overrides, tool: Tool, placement: Placement) void {
        self.placements[@backingInt(tool)] = placement;
    }

    pub fn get(self: Overrides, tool: Tool) ?Placement {
        return self.placements[@backingInt(tool)];
    }

    pub fn merge(self: *Overrides, incoming: Overrides) void {
        for (&self.placements, incoming.placements) |*current, value| {
            if (value) |placement| current.* = placement;
        }
    }
};

pub const ParseError = error{
    InvalidToolPlacementOverride,
    UnknownToolPlacementTool,
    InvalidToolPlacementValue,
    InvalidToolPlacementType,
};

pub fn parseOverride(raw: []const u8) ParseError!Override {
    const separator = std.mem.findScalar(u8, raw, '=') orelse return error.InvalidToolPlacementOverride;
    const name = std.mem.trim(u8, raw[0..separator], " \t\r\n");
    const value = std.mem.trim(u8, raw[separator + 1 ..], " \t\r\n");
    if (name.len == 0 or value.len == 0) return error.InvalidToolPlacementOverride;
    return .{
        .tool = Tool.parse(name) orelse return error.UnknownToolPlacementTool,
        .placement = Placement.parse(value) orelse return error.InvalidToolPlacementValue,
    };
}

pub fn parseJsonObject(value: std.json.Value) ParseError!Overrides {
    if (value != .object) return error.InvalidToolPlacementType;
    var result: Overrides = .{};
    var iterator = value.object.iterator();
    while (iterator.next()) |entry| {
        const tool = Tool.parse(entry.key_ptr.*) orelse return error.UnknownToolPlacementTool;
        if (entry.value_ptr.* != .string) return error.InvalidToolPlacementValue;
        result.set(tool, Placement.parse(entry.value_ptr.string) orelse return error.InvalidToolPlacementValue);
    }
    return result;
}

pub const Behind = struct {
    names: [tool_count][]const u8 = undefined,
    len: usize = 0,

    pub fn slice(self: *const Behind) []const []const u8 {
        return self.names[0..self.len];
    }
};

pub fn behindToolbox(settings: Overrides, command_line: []const Override) Behind {
    var placements = settings;
    for (command_line) |override| placements.set(override.tool, override.placement);
    var behind: Behind = .{};
    inline for (@typeInfo(Tool).@"enum".field_names) |name| {
        if (placementOf(placements, @field(Tool, name)) == .toolbox) {
            behind.names[behind.len] = name;
            behind.len += 1;
        }
    }
    return behind;
}
