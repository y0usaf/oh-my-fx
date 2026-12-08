const std = @import("std");
const debug_trace = @import("../shared/debug_trace.zig");
const io_mod = @import("../shared/io.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const token_pass = @import("token_pass.zig");

const Allocator = std.mem.Allocator;

const file_name = "token-pass.json";
const max_file_bytes: usize = 16 * 1024;
const max_teams: usize = 16;

pub fn load(alloc: Allocator, home: []const u8, id: []const u8) ?token_pass.Answer {
    const path = profile_paths.rootPath(alloc, home, &.{file_name}) catch return null;
    defer alloc.free(path);
    const bytes = readFile(alloc, path) orelse return null;
    defer alloc.free(bytes);
    return answerIn(alloc, bytes, id);
}

pub fn save(alloc: Allocator, home: []const u8, id: []const u8, answer: token_pass.Answer) !void {
    const path = try profile_paths.rootPath(alloc, home, &.{file_name});
    defer alloc.free(path);
    const existing = readFile(alloc, path);
    defer if (existing) |bytes| alloc.free(bytes);
    if (existing) |bytes| {
        if (answerIn(alloc, bytes, id) == answer) return;
    }
    const text = try encodeWith(alloc, existing, id, answer);
    defer alloc.free(text);
    const root = try profile_paths.rootDir(alloc, home);
    defer alloc.free(root);
    try std.Io.Dir.cwd().createDirPath(io_mod.getIo(), root);
    try io_mod.writeFileAtomic(alloc, path, text);
}

fn readFile(alloc: Allocator, path: []const u8) ?[]u8 {
    var file = io_mod.openExistingReadOnlyRegularFile(std.Io.Dir.cwd(), path, .no_follow) catch |err| {
        if (err != error.FileNotFound) debug_trace.logf("token_pass", "saved answers unreadable err={s}", .{@errorName(err)});
        return null;
    };
    defer file.close(io_mod.getIo());
    return io_mod.readFileToEnd(alloc, &file, max_file_bytes) catch |err| {
        debug_trace.logf("token_pass", "saved answers unreadable err={s}", .{@errorName(err)});
        return null;
    };
}

fn parseAnswer(text: []const u8) ?token_pass.Answer {
    return std.meta.stringToEnum(token_pass.Answer, text);
}

fn answerIn(alloc: Allocator, bytes: []const u8, id: []const u8) ?token_pass.Answer {
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, bytes, .{}) catch {
        debug_trace.logf("token_pass", "saved answers ignored reason=malformed", .{});
        return null;
    };
    defer parsed.deinit();
    const teams = teamsOf(parsed.value) orelse return null;
    const value = teams.get(id) orelse return null;
    if (value != .string) return null;
    return parseAnswer(value.string);
}

fn teamsOf(value: std.json.Value) ?std.json.ObjectMap {
    if (value != .object) return null;
    const teams = value.object.get("teams") orelse return null;
    if (teams != .object) return null;
    return teams.object;
}

fn encodeWith(alloc: Allocator, existing: ?[]const u8, id: []const u8, answer: token_pass.Answer) ![]u8 {
    var kept: std.ArrayList(struct { id: []const u8, answer: token_pass.Answer }) = .empty;
    defer kept.deinit(alloc);
    var parsed: ?std.json.Parsed(std.json.Value) = if (existing) |bytes|
        std.json.parseFromSlice(std.json.Value, alloc, bytes, .{}) catch null
    else
        null;
    defer if (parsed) |*value| value.deinit();
    if (parsed) |value| if (teamsOf(value.value)) |teams| {
        var it = teams.iterator();
        while (it.next()) |entry| {
            if (std.mem.eql(u8, entry.key_ptr.*, id)) continue;
            if (entry.key_ptr.len != token_pass.identity_len) continue;
            if (entry.value_ptr.* != .string) continue;
            const saved = parseAnswer(entry.value_ptr.string) orelse continue;
            try kept.append(alloc, .{ .id = entry.key_ptr.*, .answer = saved });
        }
    };
    const drop = (kept.items.len + 1) -| max_teams;

    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    var json: std.json.Stringify = .{ .writer = &out.writer, .options = .{ .whitespace = .indent_2 } };
    try json.beginObject();
    try json.objectField("teams");
    try json.beginObject();
    for (kept.items[drop..]) |entry| {
        try json.objectField(entry.id);
        try json.write(@tagName(entry.answer));
    }
    try json.objectField(id);
    try json.write(@tagName(answer));
    try json.endObject();
    try json.endObject();
    try out.writer.writeByte('\n');
    return out.toOwnedSlice();
}

extern "c" fn mkfifo(path: [*:0]const u8, mode: std.c.mode_t) c_int;
