const std = @import("std");
const io_mod = @import("../shared/io.zig");
const child_env = @import("../child_env/child_env.zig");

const Allocator = std.mem.Allocator;
const session_id_random_bytes: usize = 9;
const session_id_encoded_bytes = std.base64.Base64Encoder.init(std.base64.url_safe_alphabet_chars, null).calcSize(session_id_random_bytes);
const terminal_session_id_prefix = "shell-";
const terminal_session_id_random_bytes: usize = 16;

pub fn sessionDirPath(alloc: Allocator, sessions_dir: []const u8, session_id: []const u8) ![]u8 {
    try validateSessionId(session_id);
    return std.Io.Dir.path.join(alloc, &.{ sessions_dir, session_id });
}

pub const sessions_v2_dir = "v2";

pub fn validateSessionId(session_id: []const u8) !void {
    if (session_id.len == 0 or session_id.len > 255 or
        std.mem.eql(u8, session_id, ".") or std.mem.eql(u8, session_id, "..") or
        std.ascii.eqlIgnoreCase(session_id, sessions_v2_dir))
    {
        return error.InvalidSessionId;
    }
    for (session_id) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '.' and byte != '_' and byte != '-') {
            return error.InvalidSessionId;
        }
    }
}

pub fn outerChat() ?[]const u8 {
    const id = io_mod.getenv(child_env.session_id_name) orelse return null;
    validateSessionId(id) catch return null;
    return id;
}

pub fn sessionIdFromFolder(alloc: Allocator, sessions_v2_root: []const u8, folder: []const u8) error{ NotSessionFolder, OutOfMemory }![]u8 {
    const root = io_mod.realpathAlloc(alloc, sessions_v2_root) catch |err| return mapRealpathError(err);
    defer alloc.free(root);
    const real = io_mod.realpathAlloc(alloc, folder) catch |err| return mapRealpathError(err);
    defer alloc.free(real);
    const parent = std.Io.Dir.path.dirname(real) orelse return error.NotSessionFolder;
    if (!std.mem.eql(u8, parent, root)) return error.NotSessionFolder;
    const id = std.Io.Dir.path.basename(real);
    validateSessionId(id) catch return error.NotSessionFolder;
    return alloc.dupe(u8, id);
}

fn mapRealpathError(err: anyerror) error{ NotSessionFolder, OutOfMemory } {
    return if (err == error.OutOfMemory) error.OutOfMemory else error.NotSessionFolder;
}

pub fn generateSessionId(alloc: Allocator) ![]u8 {
    var random_bytes: [session_id_random_bytes]u8 = undefined;
    const id = try alloc.alloc(u8, session_id_encoded_bytes);
    while (true) {
        io_mod.getIo().random(&random_bytes);
        _ = std.base64.Base64Encoder.init(std.base64.url_safe_alphabet_chars, null).encode(id, &random_bytes);
        if (id[0] != '-') return id;
    }
}

pub fn generateTerminalSessionId(alloc: Allocator) ![]u8 {
    var random_bytes: [terminal_session_id_random_bytes]u8 = undefined;
    io_mod.getIo().random(&random_bytes);
    const encoded_len = std.base64.Base64Encoder.init(std.base64.url_safe_alphabet_chars, null).calcSize(random_bytes.len);
    const id = try alloc.alloc(u8, terminal_session_id_prefix.len + encoded_len);
    @memcpy(id[0..terminal_session_id_prefix.len], terminal_session_id_prefix);
    _ = std.base64.Base64Encoder.init(std.base64.url_safe_alphabet_chars, null).encode(
        id[terminal_session_id_prefix.len..],
        &random_bytes,
    );
    return id;
}
