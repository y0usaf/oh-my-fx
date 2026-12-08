const std = @import("std");
const io_mod = @import("../shared/io.zig");

pub const server_url = "https://mcp.slack.com/mcp";

pub const client_id = "12364000946.12017137861236";

pub const callback_port: u16 = 3118;

pub const scopes = "channels:history channels:read channels:write chat:write emoji:read files:write groups:history groups:read im:history im:read mpim:history mpim:read search:read.im search:read.mpim search:read.private search:read.public search:read.users users:read";

pub fn isSlack(url: ?[]const u8) bool {
    const u = url orelse return false;
    return std.mem.eql(u8, u, "https://mcp.slack.com") or std.mem.startsWith(u8, u, "https://mcp.slack.com/");
}

fn standIn() ?[]const u8 {
    const configured = io_mod.getenv("FX_TEST_SLACK_ORIGIN") orelse return null;
    return if (loopbackOrigin(configured)) configured else null;
}

pub fn appServer(url: ?[]const u8) bool {
    return appServerAt(url orelse return false, standIn());
}

fn appServerAt(url: []const u8, stand_in: ?[]const u8) bool {
    if (isSlack(url)) return true;
    const o = stand_in orelse return false;
    return std.mem.startsWith(u8, url, o) and std.mem.eql(u8, url[o.len..], "/mcp");
}

fn loopbackOrigin(o: []const u8) bool {
    const prefix = "http://127.0.0.1:";
    if (!std.mem.startsWith(u8, o, prefix)) return false;
    const digits = o[prefix.len..];
    for (digits) |byte| if (!std.ascii.isDigit(byte)) return false;
    const port = std.fmt.parseInt(u16, digits, 10) catch return false;
    return port >= 1024;
}

const testing = std.testing;
