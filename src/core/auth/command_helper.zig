const std = @import("std");
const configured_provider = @import("../config/configured_provider.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const io_mod = @import("../shared/io.zig");
const bounded_process = @import("../shared/bounded_process.zig");
const secret = @import("secret.zig");
const text_utils = @import("../shared/text_utils.zig");

pub const max_output_bytes: usize = 16 * 1024;
pub const max_stderr_bytes: usize = 4 * 1024;
pub const max_token_bytes: usize = 16 * 1024;
pub const max_headers: usize = 16;
pub const max_header_value_bytes: usize = 4 * 1024;
pub const run_timeout_ms: u32 = 30_000;

const expires_at_limit_s: i64 = 1 << 40;
const max_message_bytes: usize = 300;

pub const Header = struct { name: []const u8, value: []u8 };

pub const Output = struct {
    token: []u8,
    expires_at_s: ?i64,
    headers: []Header,

    pub fn deinit(self: *Output, alloc: std.mem.Allocator) void {
        secret.zeroAndFree(alloc, self.token);
        freeHeaders(alloc, self.headers);
        alloc.free(self.headers);
    }
};

pub const DecodeError = error{ OutOfMemory, NotJson, NotAnObject, MissingToken, BadToken, BadExpiry, BadHeaders };

pub fn decode(alloc: std.mem.Allocator, bytes: []const u8) DecodeError!Output {
    var wiping: secret.Wiping = .init(alloc);
    var parsed = std.json.parseFromSlice(std.json.Value, wiping.allocator(), bytes, .{
        .duplicate_field_behavior = .@"error",
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.NotJson,
    };
    defer parsed.deinit();
    if (parsed.value != .object) return error.NotAnObject;
    const fields = parsed.value.object;
    const token = try decodeToken(alloc, fields);
    errdefer secret.zeroAndFree(alloc, token);
    const expires_at_s = try decodeExpiry(fields);
    const headers = try decodeHeaders(alloc, fields);
    return .{ .token = token, .expires_at_s = expires_at_s, .headers = headers };
}

fn decodeToken(alloc: std.mem.Allocator, fields: std.json.ObjectMap) DecodeError![]u8 {
    const value = fields.get("token") orelse return error.MissingToken;
    if (value != .string) return error.MissingToken;
    if (!isTokenText(value.string)) return error.BadToken;
    return alloc.dupe(u8, value.string);
}

fn isTokenText(token: []const u8) bool {
    if (token.len == 0 or token.len > max_token_bytes) return false;
    for (token) |byte| {
        if (byte < 0x21 or byte > 0x7e) return false;
    }
    return true;
}

fn decodeExpiry(fields: std.json.ObjectMap) DecodeError!?i64 {
    const value = fields.get("expires_at") orelse return null;
    if (value != .integer) return error.BadExpiry;
    if (value.integer <= 0 or value.integer >= expires_at_limit_s) return error.BadExpiry;
    return value.integer;
}

fn decodeHeaders(alloc: std.mem.Allocator, fields: std.json.ObjectMap) DecodeError![]Header {
    const value = fields.get("headers") orelse return alloc.alloc(Header, 0);
    if (value != .object) return error.BadHeaders;
    const object = value.object;
    if (object.count() > max_headers) return error.BadHeaders;
    const headers = try alloc.alloc(Header, object.count());
    var filled: usize = 0;
    errdefer {
        freeHeaders(alloc, headers[0..filled]);
        alloc.free(headers);
    }
    var entries = object.iterator();
    while (entries.next()) |entry| {
        headers[filled] = try decodeHeader(alloc, entry.key_ptr.*, entry.value_ptr.*, headers[0..filled]);
        filled += 1;
    }
    return headers;
}

fn decodeHeader(alloc: std.mem.Allocator, name: []const u8, value: std.json.Value, earlier: []const Header) DecodeError!Header {
    if (!isHeaderName(name) or hasHeaderNamed(earlier, name)) return error.BadHeaders;
    if (value != .string or !isHeaderValue(value.string)) return error.BadHeaders;
    const owned_name = try alloc.dupe(u8, name);
    errdefer alloc.free(owned_name);
    const owned_value = try alloc.dupe(u8, value.string);
    return .{ .name = owned_name, .value = owned_value };
}

fn isHeaderName(name: []const u8) bool {
    if (name.len == 0 or name.len > configured_provider.max_header_name_bytes) return false;
    for (name) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '-') return false;
    }
    return !configured_provider.is_reserved_header(name);
}

fn hasHeaderNamed(headers: []const Header, name: []const u8) bool {
    for (headers) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, name)) return true;
    }
    return false;
}

fn isHeaderValue(value: []const u8) bool {
    if (value.len > max_header_value_bytes) return false;
    for (value) |byte| {
        if (byte < 0x20 or byte > 0x7e) return false;
    }
    return true;
}

fn freeHeaders(alloc: std.mem.Allocator, headers: []Header) void {
    for (headers) |header| {
        alloc.free(header.name);
        secret.zeroAndFree(alloc, header.value);
    }
}

pub const Failure = enum { spawn_failed, timed_out, cancelled, exited, output_too_large, unreadable_output };

pub const Result = union(enum) {
    ok: Output,
    failed: struct { failure: Failure, message: []u8 },

    pub fn deinit(self: *Result, alloc: std.mem.Allocator) void {
        switch (self.*) {
            .ok => |*output| output.deinit(alloc),
            .failed => |failed| alloc.free(failed.message),
        }
    }
};

pub fn run(
    alloc: std.mem.Allocator,
    argv: []const []const u8,
    cwd: ?[]const u8,
    cancel_flag: ?*const std.atomic.Value(bool),
    timeout_ms: u32,
) std.mem.Allocator.Error!Result {
    var wiping: secret.Wiping = .init(alloc);
    const outcome = bounded_process.run(wiping.allocator(), io_mod.getIo(), .{
        .argv = argv,
        .cwd = cwd,
        .stdout_limit = max_output_bytes,
        .stderr_limit = max_stderr_bytes,
        .timeout_ms = timeout_ms,
        .cancel = cancel_flag,
        .scrub_abandoned_stdout = true,
    });
    return switch (outcome) {
        .finished => |result| finishRun(alloc, timeout_ms, result),
        .cancelled => failedWith(alloc, .cancelled, "the helper was cancelled", .{}),
        .unavailable => |err| failedWith(alloc, .spawn_failed, "the helper could not be run: {s}", .{@errorName(err)}),
    };
}

fn finishRun(
    alloc: std.mem.Allocator,
    timeout_ms: u32,
    result: std.process.RunError!std.process.RunResult,
) std.mem.Allocator.Error!Result {
    const process = result catch |err| return runError(alloc, timeout_ms, err);
    defer secret.zeroAndFree(alloc, process.stderr);
    defer secret.zeroAndFree(alloc, process.stdout);
    return switch (process.term) {
        .exited => |status| if (status == 0)
            decodeStdout(alloc, process.stdout)
        else
            exitFailure(alloc, status, process.stderr),
        .signal, .stopped => |signal| failedWith(alloc, .exited, "the helper was stopped by signal {d}", .{@backingInt(signal)}),
        .unknown => failedWith(alloc, .exited, "the helper ended abnormally", .{}),
    };
}

fn decodeStdout(alloc: std.mem.Allocator, stdout: []const u8) std.mem.Allocator.Error!Result {
    const output = decode(alloc, stdout) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return failedWith(alloc, .unreadable_output, "the helper did not print a valid token: {s}", .{@errorName(err)}),
    };
    return .{ .ok = output };
}

fn exitFailure(alloc: std.mem.Allocator, status: u8, stderr: []const u8) std.mem.Allocator.Error!Result {
    debug_trace.logf("command_helper", "helper exited status={d}", .{status});
    const line = firstLine(stderr);
    if (line.len == 0) return failedWith(alloc, .exited, "the helper exited with status {d}", .{status});
    return failedWith(alloc, .exited, "the helper exited with status {d}: {f}", .{ status, text_utils.terminalSafe(line) });
}

fn firstLine(stderr: []const u8) []const u8 {
    const end = std.mem.findScalar(u8, stderr, '\n') orelse stderr.len;
    return std.mem.trim(u8, stderr[0..end], " \t\r");
}

fn runError(alloc: std.mem.Allocator, timeout_ms: u32, err: std.process.RunError) std.mem.Allocator.Error!Result {
    return switch (err) {
        error.StreamTooLong => failedWith(alloc, .output_too_large, "the helper printed more output than fx reads", .{}),
        error.Timeout => failedWith(alloc, .timed_out, "the helper did not finish within {d} ms", .{timeout_ms}),
        error.OutOfMemory => error.OutOfMemory,
        else => failedWith(alloc, .spawn_failed, "the helper could not be run: {s}", .{@errorName(err)}),
    };
}

fn failedWith(alloc: std.mem.Allocator, failure: Failure, comptime fmt: []const u8, args: anytype) std.mem.Allocator.Error!Result {
    debug_trace.logf("command_helper", "run failed kind={s}", .{@tagName(failure)});
    const full = try alloc.print(fmt, args);
    defer alloc.free(full);
    const message = try alloc.dupe(u8, text_utils.utf8PrefixByBytes(full, max_message_bytes));
    return .{ .failed = .{ .failure = failure, .message = message } };
}
