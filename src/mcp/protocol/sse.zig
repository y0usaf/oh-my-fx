const std = @import("std");

pub const Error = error{OutOfMemory};

pub const Event = struct {
    data: ?[]const u8,
    id: ?[]const u8,
    retry_ms: ?u32,
};

pub const Parser = struct {
    last_id: std.ArrayList(u8) = .empty,
    has_data: bool = false,
    set_id: bool = false,
    retry_ms: ?u32 = null,

    pub fn deinit(p: *Parser, gpa: std.mem.Allocator) void {
        p.last_id.deinit(gpa);
    }

    pub fn line(p: *Parser, gpa: std.mem.Allocator, buf: *std.ArrayList(u8), mark: usize) Error!?Event {
        const text = buf.items[mark..];
        if (text.len == 0) {
            if (!p.has_data and !p.set_id and p.retry_ms == null) return null;
            const event: Event = .{
                .data = if (p.has_data) buf.items else null,
                .id = if (p.set_id) p.last_id.items else null,
                .retry_ms = p.retry_ms,
            };
            p.has_data = false;
            p.set_id = false;
            p.retry_ms = null;
            return event;
        }
        const colon = std.mem.findScalar(u8, text, ':');
        const field = text[0 .. colon orelse text.len];
        var start = if (colon) |c| c + 1 else text.len;
        if (start < text.len and text[start] == ' ') start += 1;
        if (text[0] != ':' and std.mem.eql(u8, field, "data")) {
            const len = text.len - start;
            const at = mark + @intFromBool(p.has_data);
            if (p.has_data) buf.items[mark] = '\n';
            @memmove(buf.items[at..][0..len], buf.items[mark + start ..][0..len]);
            buf.shrinkRetainingCapacity(at + len);
            p.has_data = true;
            return null;
        }
        defer buf.shrinkRetainingCapacity(mark);
        if (text[0] == ':') return null;
        const value = text[start..];
        if (std.mem.eql(u8, field, "id")) {
            if (std.mem.findScalar(u8, value, 0) != null) return null;
            p.last_id.clearRetainingCapacity();
            try p.last_id.appendSlice(gpa, value);
            p.set_id = true;
        } else if (std.mem.eql(u8, field, "retry")) {
            if (value.len == 0) return null;
            var ms: u32 = 0;
            for (value) |c| {
                if (c < '0' or c > '9') return null;
                ms = std.math.mul(u32, ms, 10) catch std.math.maxInt(u32);
                ms = std.math.add(u32, ms, c - '0') catch std.math.maxInt(u32);
            }
            p.retry_ms = ms;
        }
        return null;
    }
};

const testing = std.testing;
