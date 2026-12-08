const std = @import("std");
const fmt_rt = @import("../../shared/fmt_rt.zig");
const io_mod = @import("../../shared/io.zig");

pub const max_auth_file_bytes: usize = 64 * 1024;
pub const max_token_bytes: usize = 4 * 1024;
pub const expiry_margin_s: i64 = 60;

const max_cli_config_bytes: usize = max_auth_file_bytes;
const max_team_id_bytes: usize = 256;

const vercel_dir = "com.vercel.cli";
const auth_file = "auth.json";
const config_file = "config.json";

pub const Token = struct {
    value: []const u8,

    pub fn bytes(self: Token) []const u8 {
        return self.value;
    }

    pub fn format(self: Token, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        _ = self;
        try writer.writeAll("Token(redacted)");
    }
};

pub const AuthResult = union(enum) {
    token: Token,
    missing,
    expired,
};

pub const Env = struct {
    vercel_token: ?[]const u8 = null,
    home: ?[]const u8 = null,
    xdg_data_home: ?[]const u8 = null,
};

pub const FileRead = union(enum) {
    absent,
    unreadable,
    bytes: []const u8,
};

pub const Files = struct {
    context: ?*anyopaque,
    read: *const fn (context: ?*anyopaque, arena: std.mem.Allocator, path: []const u8) std.mem.Allocator.Error!FileRead,
};

pub const Trace = struct {
    context: ?*anyopaque,
    line: *const fn (context: ?*anyopaque, text: []const u8) void,

    pub fn write(self: Trace, text: []const u8) void {
        self.line(self.context, text);
    }
};

pub const discard_trace: Trace = .{ .context = null, .line = ignoreLine };

fn ignoreLine(context: ?*anyopaque, text: []const u8) void {
    _ = context;
    _ = text;
}

pub const disk: Files = .{ .context = null, .read = readDisk };

fn readDisk(context: ?*anyopaque, arena: std.mem.Allocator, path: []const u8) std.mem.Allocator.Error!FileRead {
    _ = context;
    if (!std.Io.Dir.path.isAbsolute(path)) return .unreadable;
    const io = io_mod.getIo();
    var file = io_mod.openExistingReadOnlyRegularFile(std.Io.Dir.cwd(), path, .follow) catch |err| switch (err) {
        error.FileNotFound => return .absent,
        else => return .unreadable,
    };
    defer file.close(io);
    const bytes = io_mod.readFileToEnd(arena, &file, max_auth_file_bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .unreadable,
    };
    return .{ .bytes = bytes };
}

pub fn parseAuthJson(arena: std.mem.Allocator, bytes: []const u8, now_unix_s: i64) std.mem.Allocator.Error!AuthResult {
    if (bytes.len > max_auth_file_bytes) return .missing;
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .missing,
    };
    const object = switch (root) {
        .object => |map| map,
        else => return .missing,
    };
    const token = switch (object.get("token") orelse return .missing) {
        .string => |text| text,
        else => return .missing,
    };
    if (!usableToken(token)) return .missing;
    const expires_at: ?i64 = switch (object.get("expiresAt") orelse .null) {
        .null => null,
        .integer => |value| value,
        else => return .missing,
    };
    if (expires_at) |value| {
        if (value <= now_unix_s +| expiry_margin_s) return .expired;
    }
    return .{ .token = .{ .value = token } };
}

fn usableToken(token: []const u8) bool {
    if (token.len == 0 or token.len > max_token_bytes) return false;
    for (token) |byte| {
        if (byte < 0x21 or byte > 0x7e) return false;
    }
    return true;
}

pub fn load(
    arena: std.mem.Allocator,
    env: Env,
    os: std.Target.Os.Tag,
    files: Files,
    trace: Trace,
    now_unix_s: i64,
) std.mem.Allocator.Error!AuthResult {
    if (env.vercel_token) |value| {
        if (value.len != 0) {
            const result: AuthResult = if (usableToken(value)) .{ .token = .{ .value = value } } else .missing;
            traceOutcome(trace, "env", result);
            return result;
        }
    }

    const chosen = try chooseAuthFile(arena, env, os, files);
    switch (chosen.read) {
        .absent => {
            traceOutcome(trace, "none", .missing);
            return .missing;
        },
        .unreadable => {
            traceOutcome(trace, "auth file", .missing);
            return .missing;
        },
        .bytes => |bytes| {
            const result = try parseAuthJson(arena, bytes, now_unix_s);
            traceOutcome(trace, "auth file", result);
            return result;
        },
    }
}

const ChosenAuth = struct {
    folder: []const u8,
    read: FileRead,
};

fn chooseAuthFile(arena: std.mem.Allocator, env: Env, os: std.Target.Os.Tag, files: Files) std.mem.Allocator.Error!ChosenAuth {
    for (try authFolders(arena, env, os)) |folder| {
        const path = try std.Io.Dir.path.join(arena, &.{ folder, auth_file });
        switch (try files.read(files.context, arena, path)) {
            .absent => continue,
            .unreadable => return .{ .folder = folder, .read = .unreadable },
            .bytes => |bytes| return .{ .folder = folder, .read = .{ .bytes = bytes } },
        }
    }
    return .{ .folder = "", .read = .absent };
}

fn authFolders(arena: std.mem.Allocator, env: Env, os: std.Target.Os.Tag) std.mem.Allocator.Error![]const []const u8 {
    var folders: std.ArrayList([]const u8) = .empty;
    if (os == .macos) {
        if (env.home) |home| {
            try folders.append(arena, try std.Io.Dir.path.join(arena, &.{ home, "Library", "Application Support", vercel_dir }));
        }
    }
    if (env.xdg_data_home) |xdg| {
        if (xdg.len != 0) {
            try folders.append(arena, try std.Io.Dir.path.join(arena, &.{ xdg, vercel_dir }));
        }
    }
    if (env.home) |home| {
        try folders.append(arena, try std.Io.Dir.path.join(arena, &.{ home, ".local", "share", vercel_dir }));
    }
    return folders.items;
}

pub fn loadCliTeamId(arena: std.mem.Allocator, env: Env, os: std.Target.Os.Tag, files: Files, trace: Trace) std.mem.Allocator.Error!?[]const u8 {
    if (env.vercel_token) |value| {
        if (value.len != 0) return null;
    }
    const chosen = try chooseAuthFile(arena, env, os, files);
    if (chosen.read == .absent) return null;

    const path = try std.Io.Dir.path.join(arena, &.{ chosen.folder, config_file });
    const bytes = switch (try files.read(files.context, arena, path)) {
        .absent => return null,
        .unreadable => {
            traceTeamRejection(trace, .unreadable);
            return null;
        },
        .bytes => |content| content,
    };
    switch (try parseCliConfig(arena, bytes)) {
        .team => |team| return team,
        .rejected => |reason| {
            traceTeamRejection(trace, reason);
            return null;
        },
    }
}

const TeamRejection = enum {
    unreadable,
    not_json,
    no_current_team,
    not_string,
    empty,
    too_long,
    control_character,
};

const TeamParse = union(enum) {
    team: []const u8,
    rejected: TeamRejection,
};

fn parseCliConfig(arena: std.mem.Allocator, bytes: []const u8) std.mem.Allocator.Error!TeamParse {
    if (bytes.len > max_cli_config_bytes) return .{ .rejected = .too_long };
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .rejected = .not_json },
    };
    const object = switch (root) {
        .object => |map| map,
        else => return .{ .rejected = .no_current_team },
    };
    const value = object.get("currentTeam") orelse return .{ .rejected = .no_current_team };
    const team = switch (value) {
        .string => |text| text,
        else => return .{ .rejected = .not_string },
    };
    if (team.len == 0) return .{ .rejected = .empty };
    if (team.len > max_team_id_bytes) return .{ .rejected = .too_long };
    for (team) |byte| {
        if (byte < 0x20 or byte == 0x7f) return .{ .rejected = .control_character };
    }
    return .{ .team = team };
}

fn traceTeamRejection(trace: Trace, reason: TeamRejection) void {
    var buffer: [128]u8 = undefined;
    const text = fmt_rt.bufPrint(&buffer, "vercel cli team: config.json rejected, reason {s}", .{@tagName(reason)}) catch return;
    trace.write(text);
}

fn traceOutcome(trace: Trace, source: []const u8, result: AuthResult) void {
    var buffer: [128]u8 = undefined;
    const text = fmt_rt.bufPrint(&buffer, "vercel login: source {s}, result {s}", .{ source, @tagName(result) }) catch return;
    trace.write(text);
}

const FakeFiles = struct {
    entries: []const Entry,
    requested: [4][]const u8 = undefined,
    requested_count: usize = 0,

    const Entry = struct { path: []const u8, read: FileRead };

    fn read(context: ?*anyopaque, arena: std.mem.Allocator, path: []const u8) std.mem.Allocator.Error!FileRead {
        _ = arena;
        const self: *FakeFiles = @ptrCast(@alignCast(context.?));
        self.requested[self.requested_count] = path;
        self.requested_count += 1;
        for (self.entries) |entry| {
            if (std.mem.eql(u8, entry.path, path)) return entry.read;
        }
        return .absent;
    }

    fn files(self: *FakeFiles) Files {
        return .{ .context = self, .read = read };
    }
};

pub const CaptureTrace = struct {
    buffer: [2048]u8 = undefined,
    len: usize = 0,
    overflow: bool = false,

    fn record(context: ?*anyopaque, text: []const u8) void {
        const self: *CaptureTrace = @ptrCast(@alignCast(context.?));
        if (self.len + text.len + 1 > self.buffer.len) {
            self.overflow = true;
            return;
        }
        @memcpy(self.buffer[self.len..][0..text.len], text);
        self.len += text.len;
        self.buffer[self.len] = '\n';
        self.len += 1;
    }

    pub fn trace(self: *CaptureTrace) Trace {
        return .{ .context = self, .line = record };
    }

    pub fn captured(self: *const CaptureTrace) []const u8 {
        return self.buffer[0..self.len];
    }
};
