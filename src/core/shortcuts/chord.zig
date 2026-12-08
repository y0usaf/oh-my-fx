const std = @import("std");

pub const Named = enum {
    enter,
    tab,
    backspace,
    space,
    left,
    right,
    up,
    down,
    home,
    end,
    page_up,
    page_down,
    delete,
    f1,
    f2,
    f3,
    f4,
    f5,
    f6,
    f7,
    f8,
    f9,
    f10,
    f11,
    f12,
};

pub const Key = union(enum) {
    char: u8,
    named: Named,
};

pub const Chord = struct {
    key: Key,
    ctrl: bool = false,
    alt: bool = false,
    shift: bool = false,
    super: bool = false,

    pub fn eql(self: Chord, other: Chord) bool {
        return std.meta.eql(self, other);
    }

    pub fn parse(text: []const u8) ?Chord {
        const chord = parseSyntax(text) orelse return null;
        if (chord.reservedReason() != null) return null;
        return chord;
    }

    pub fn parseChecked(text: []const u8) ParseError!Chord {
        const chord = parseSyntax(text) orelse return error.Malformed;
        if (chord.reservedReason() != null) return error.Reserved;
        return chord;
    }

    pub fn reservedReason(self: Chord) ?[]const u8 {
        for (reserved) |entry| {
            if (entry.chord.eql(self)) return entry.why;
        }
        return null;
    }

    pub fn reservedMessage(self: Chord, buf: []u8) ?[]const u8 {
        const why = self.reservedReason() orelse return null;
        const name = self.format(buf) orelse return null;
        var len = name.len;
        len = appendText(buf, len, " is reserved for fx: ") orelse return null;
        len = appendText(buf, len, why) orelse return null;
        return buf[0..len];
    }

    fn parseSyntax(text: []const u8) ?Chord {
        var modifier_text: []const u8 = "";
        var has_modifiers = false;
        var key: Key = undefined;
        if (std.mem.endsWith(u8, text, "++")) {
            key = .{ .char = '+' };
            modifier_text = text[0 .. text.len - 2];
            has_modifiers = true;
        } else if (std.mem.findScalarLast(u8, text, '+')) |separator| {
            key = parseKey(text[separator + 1 ..]) orelse return null;
            modifier_text = text[0..separator];
            has_modifiers = true;
        } else {
            key = parseKey(text) orelse return null;
        }
        var chord: Chord = .{ .key = key };
        if (has_modifiers) {
            var modifiers = std.mem.splitScalar(u8, modifier_text, '+');
            while (modifiers.next()) |name| {
                if (!setModifier(&chord, name)) return null;
            }
        }
        if (!chordIsAllowed(chord)) return null;
        return chord;
    }

    pub fn format(self: Chord, buf: []u8) ?[]const u8 {
        var len: usize = 0;
        if (self.ctrl) len = appendText(buf, len, "ctrl+") orelse return null;
        if (self.alt) len = appendText(buf, len, "alt+") orelse return null;
        if (self.shift) len = appendText(buf, len, "shift+") orelse return null;
        if (self.super) len = appendText(buf, len, "super+") orelse return null;
        len = switch (self.key) {
            .char => |char| appendText(buf, len, &[_]u8{char}) orelse return null,
            .named => |named| appendText(buf, len, @tagName(named)) orelse return null,
        };
        return buf[0..len];
    }
};

pub const ParseError = error{ Malformed, Reserved };

pub const Reserved = struct {
    chord: Chord,
    why: []const u8,
};

pub const reserved = [_]Reserved{
    .{ .chord = .{ .key = .{ .char = 'c' }, .ctrl = true }, .why = "interrupts a running turn and exits" },
    .{ .chord = .{ .key = .{ .char = 'd' }, .ctrl = true }, .why = "exits fx" },
    .{ .chord = .{ .key = .{ .char = 'g' }, .ctrl = true }, .why = "restarts for an update, or cancels the waiting restart" },
    .{ .chord = .{ .key = .{ .char = 'o' }, .ctrl = true }, .why = "opens the full transcript" },
    .{ .chord = .{ .key = .{ .char = 'p' }, .ctrl = true }, .why = "opens the model catalog" },
    .{ .chord = .{ .key = .{ .char = 't' }, .ctrl = true }, .why = "cycles the reasoning effort" },
    .{ .chord = .{ .key = .{ .char = 'x' }, .ctrl = true }, .why = "opens the agent list" },
    .{ .chord = .{ .key = .{ .named = .enter }, .ctrl = true }, .why = "submits the prompt" },
    .{ .chord = .{ .key = .{ .named = .enter }, .alt = true }, .why = "inserts a newline" },
};

fn chordIsAllowed(chord: Chord) bool {
    if (!needsTextModifier(chord.key)) return true;
    return chord.ctrl or chord.alt or chord.super;
}

fn needsTextModifier(key: Key) bool {
    return switch (key) {
        .char => true,
        .named => |named| switch (named) {
            .enter, .tab, .backspace, .space => true,
            else => false,
        },
    };
}

fn setModifier(chord: *Chord, name: []const u8) bool {
    const flag: *bool = if (std.ascii.eqlIgnoreCase(name, "ctrl"))
        &chord.ctrl
    else if (std.ascii.eqlIgnoreCase(name, "alt"))
        &chord.alt
    else if (std.ascii.eqlIgnoreCase(name, "shift"))
        &chord.shift
    else if (std.ascii.eqlIgnoreCase(name, "super"))
        &chord.super
    else
        return false;
    if (flag.*) return false;
    flag.* = true;
    return true;
}

fn parseKey(text: []const u8) ?Key {
    if (text.len == 1 and isGraphic(text[0])) {
        return .{ .char = std.ascii.toLower(text[0]) };
    }
    for (std.meta.tags(Named)) |named| {
        if (std.ascii.eqlIgnoreCase(text, @tagName(named))) return .{ .named = named };
    }
    return null;
}

fn isGraphic(byte: u8) bool {
    return byte >= 0x21 and byte <= 0x7e;
}

fn appendText(buf: []u8, len: usize, text: []const u8) ?usize {
    if (buf.len - len < text.len) return null;
    @memcpy(buf[len..][0..text.len], text);
    return len + text.len;
}

pub fn fromControlByte(byte: u8) ?Chord {
    if (byte == 8 or byte == 9 or byte == 10 or byte == 13) return null;
    if (byte < 1 or byte > 26) return null;
    return .{ .key = .{ .char = byte + ('a' - 1) }, .ctrl = true };
}

pub fn fromLegacyAlt(byte: u8) ?Chord {
    if (byte == ' ') return .{ .key = .{ .named = .space }, .alt = true };
    if (byte == '[' or byte == 'O') return null;
    if (!isGraphic(byte)) return null;
    return .{
        .key = .{ .char = std.ascii.toLower(byte) },
        .alt = true,
        .shift = std.ascii.isUpper(byte),
    };
}

pub fn fromKitty(keycode: u16, modifiers: u16, meta_prefixed: bool) ?Chord {
    if (meta_prefixed) return null;
    const key = keyFromKeycode(keycode) orelse return null;
    return withModifiers(key, modifiers);
}

pub fn fromNavigationFinal(final: u8, modifiers: u16, meta_prefixed: bool) ?Chord {
    if (meta_prefixed) return null;
    const named: Named = switch (final) {
        'A' => .up,
        'B' => .down,
        'C' => .right,
        'D' => .left,
        'H' => .home,
        'F' => .end,
        else => return null,
    };
    return withModifiers(.{ .named = named }, modifiers);
}

pub fn fromSs3Final(final: u8, meta_prefixed: bool) ?Chord {
    if (meta_prefixed) return null;
    const function: ?Named = switch (final) {
        'P' => .f1,
        'Q' => .f2,
        'R' => .f3,
        'S' => .f4,
        else => null,
    };
    if (function) |named| return withModifiers(.{ .named = named }, 0);
    return fromNavigationFinal(final, 0, false);
}

pub fn fromTildeCode(code: u16, modifiers: u16, meta_prefixed: bool) ?Chord {
    if (meta_prefixed) return null;
    const named: Named = switch (code) {
        1, 7 => .home,
        3 => .delete,
        4, 8 => .end,
        5 => .page_up,
        6 => .page_down,
        11 => .f1,
        12 => .f2,
        13 => .f3,
        14 => .f4,
        15 => .f5,
        17 => .f6,
        18 => .f7,
        19 => .f8,
        20 => .f9,
        21 => .f10,
        23 => .f11,
        24 => .f12,
        else => return null,
    };
    return withModifiers(.{ .named = named }, modifiers);
}

fn keyFromKeycode(keycode: u16) ?Key {
    if (keycode >= 0x80) return null;
    const byte: u8 = @intCast(keycode);
    if (isGraphic(byte)) return .{ .char = std.ascii.toLower(byte) };
    return switch (byte) {
        13 => .{ .named = .enter },
        9 => .{ .named = .tab },
        127 => .{ .named = .backspace },
        ' ' => .{ .named = .space },
        else => null,
    };
}

fn withModifiers(key: Key, modifiers: u16) ?Chord {
    const bits = modifiers & 0x3F;
    if ((bits & 0x30) != 0) return null;
    const chord: Chord = .{
        .key = key,
        .shift = (bits & 1) != 0,
        .alt = (bits & 2) != 0,
        .ctrl = (bits & 4) != 0,
        .super = (bits & 8) != 0,
    };
    if (!chordIsAllowed(chord)) return null;
    return chord;
}
