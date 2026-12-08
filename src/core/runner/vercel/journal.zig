const std = @import("std");
const text_utils = @import("../../shared/text_utils.zig");
const io_mod = @import("../../shared/io.zig");

const Allocator = std.mem.Allocator;

pub const file_name = "manifest.journal";
pub const damaged_file_name = "manifest.journal.damaged";
pub const max_bytes: usize = 16 * 1024 * 1024;
const max_repo_path_bytes: usize = 1024;
const sha256_hex_len: usize = 64;

pub const Error = error{ BadJournal, OutOfMemory };

pub const Kind = enum { files, brought };

pub const Record = struct {
    kind: Kind,
    rel: []const u8,
    size: u64,
    mtime_ns: i64,
    sha256: []const u8,
};

pub const Parsed = struct {
    records: []const Record,
    torn: bool,
};

const Wire = struct {
    k: []const u8,
    p: []const u8,
    s: u64,
    m: i64,
    h: []const u8,
};

pub fn encodeLine(alloc: Allocator, record: Record) Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    const wire: Wire = .{
        .k = switch (record.kind) {
            .files => "f",
            .brought => "b",
        },
        .p = record.rel,
        .s = record.size,
        .m = record.mtime_ns,
        .h = record.sha256,
    };
    text_utils.writeJsonCompact(wire, &out.writer) catch return error.OutOfMemory;
    out.writer.writeByte('\n') catch return error.OutOfMemory;
    return out.written();
}

pub fn parse(arena: Allocator, bytes: []const u8) Error!Parsed {
    var records: std.ArrayList(Record) = .empty;
    var rest = bytes;
    while (rest.len > 0) {
        const end = std.mem.findScalar(u8, rest, '\n') orelse return .{ .records = records.items, .torn = true };
        try records.append(arena, try parseLine(arena, rest[0..end]));
        rest = rest[end + 1 ..];
    }
    return .{ .records = records.items, .torn = false };
}

fn parseLine(arena: Allocator, line: []const u8) Error!Record {
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena, line, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.BadJournal,
    };
    if (value != .object) return error.BadJournal;
    const object = value.object;

    const kind_text = stringField(object, "k") orelse return error.BadJournal;
    const kind: Kind = if (std.mem.eql(u8, kind_text, "f"))
        .files
    else if (std.mem.eql(u8, kind_text, "b"))
        .brought
    else
        return error.BadJournal;
    const rel = stringField(object, "p") orelse return error.BadJournal;
    if (!validRel(rel)) return error.BadJournal;
    const size = integerField(object, "s") orelse return error.BadJournal;
    if (size < 0) return error.BadJournal;
    const mtime_ns = integerField(object, "m") orelse return error.BadJournal;
    const sha256 = stringField(object, "h") orelse return error.BadJournal;
    if (!validSha256(sha256)) return error.BadJournal;

    return .{
        .kind = kind,
        .rel = rel,
        .size = @intCast(size),
        .mtime_ns = mtime_ns,
        .sha256 = sha256,
    };
}

fn stringField(object: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const value = object.get(key) orelse return null;
    return if (value == .string) value.string else null;
}

fn integerField(object: std.json.ObjectMap, key: []const u8) ?i64 {
    const value = object.get(key) orelse return null;
    return if (value == .integer) value.integer else null;
}

fn validRel(rel: []const u8) bool {
    if (rel.len == 0 or rel.len > max_repo_path_bytes) return false;
    if (rel[0] == '/') return false;
    for (rel) |byte| {
        if (byte == 0 or byte == '\n') return false;
    }
    var parts = std.mem.splitScalar(u8, rel, '/');
    while (parts.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return false;
        if (std.ascii.eqlIgnoreCase(part, ".git")) return false;
    }
    return true;
}

fn validSha256(text: []const u8) bool {
    if (text.len != sha256_hex_len) return false;
    for (text) |byte| {
        const hex = (byte >= '0' and byte <= '9') or (byte >= 'a' and byte <= 'f');
        if (!hex) return false;
    }
    return true;
}

pub fn append(alloc: Allocator, dir: *io_mod.VerifiedDir, record: Record) !void {
    const io = io_mod.getIo();
    const line = try encodeLine(alloc, record);
    const existed = try exists(dir.dir, file_name);
    var file = try io_mod.openAppendNoFollow(dir.dir, file_name);
    defer file.close(io);
    try file.writeStreamingAll(io, line);
    try file.sync(io);
    if (!existed) try io_mod.syncVerifiedDir(dir.dir);
}

fn exists(dir: std.Io.Dir, name: []const u8) !bool {
    const stat = dir.statFile(io_mod.getIo(), name, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    if (stat.kind != .file) return error.BadJournal;
    return true;
}

pub fn remove(dir: *io_mod.VerifiedDir) !void {
    dir.dir.deleteFile(io_mod.getIo(), file_name) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
}
