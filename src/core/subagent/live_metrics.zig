const std = @import("std");
const io_mod = @import("../shared/io.zig");
const text_utils = @import("../shared/text_utils.zig");

pub const max_label_bytes = 160;
const max_call_id_bytes = 128;
const max_raw_label_bytes = 512;
const max_masked_label_bytes = 2 * max_raw_label_bytes;
const ellipsis = "\u{2026}";

pub const LiveMetrics = struct {
    input_tokens: std.atomic.Value(u64) = .init(0),
    call_mutex: std.Io.Mutex = .init,
    call: Call = .{},

    pub fn snapshot(self: *const LiveMetrics) Snapshot {
        return .{ .input_tokens = self.input_tokens.load(.monotonic) };
    }

    pub fn reset(self: *LiveMetrics) void {
        self.input_tokens.store(0, .monotonic);
        self.call_mutex.lockUncancelable(io_mod.getIo());
        defer self.call_mutex.unlock(io_mod.getIo());
        self.call = .{};
    }

    pub fn callStarted(self: *LiveMetrics, call_id: []const u8, label: []const u8, now_ms: i64) void {
        var next: Call = .{ .active = true, .started_ms = now_ms };
        const id = text_utils.utf8PrefixByBytes(call_id, max_call_id_bytes);
        @memcpy(next.id_buf[0..id.len], id);
        next.id_len = @intCast(id.len);
        next.label_len = @intCast(storeLabel(&next.label_buf, label));
        self.call_mutex.lockUncancelable(io_mod.getIo());
        defer self.call_mutex.unlock(io_mod.getIo());
        self.call = next;
    }

    pub fn callEnded(self: *LiveMetrics, call_id: []const u8) void {
        self.call_mutex.lockUncancelable(io_mod.getIo());
        defer self.call_mutex.unlock(io_mod.getIo());
        const id = text_utils.utf8PrefixByBytes(call_id, max_call_id_bytes);
        if (self.call.active and std.mem.eql(u8, self.call.id(), id)) self.call = .{};
    }

    pub fn currentCall(self: *LiveMetrics) ?Call {
        self.call_mutex.lockUncancelable(io_mod.getIo());
        defer self.call_mutex.unlock(io_mod.getIo());
        return if (self.call.active) self.call else null;
    }
};

pub const Snapshot = struct {
    input_tokens: u64 = 0,
};

pub const Call = struct {
    active: bool = false,
    started_ms: i64 = 0,
    id_buf: [max_call_id_bytes]u8 = undefined,
    id_len: u8 = 0,
    label_buf: [max_label_bytes]u8 = undefined,
    label_len: u8 = 0,

    pub fn id(self: *const Call) []const u8 {
        return self.id_buf[0..self.id_len];
    }

    pub fn label(self: *const Call) []const u8 {
        return self.label_buf[0..self.label_len];
    }

    pub fn runningMs(self: *const Call, now_ms: i64) u64 {
        return if (now_ms > self.started_ms) @intCast(now_ms - self.started_ms) else 0;
    }
};

pub fn storeLabel(out: *[max_label_bytes]u8, raw: []const u8) usize {
    var scratch: [6 * max_masked_label_bytes]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&scratch);
    const alloc = fixed.allocator();
    const searched = text_utils.utf8PrefixByBytes(raw, max_masked_label_bytes);
    const masked = text_utils.maskSecrets(alloc, searched) catch return storeFallback(out);
    const head = text_utils.utf8PrefixByBytes(masked, max_raw_label_bytes);
    const encoded = text_utils.encodeTerminalSafeInline(alloc, head, max_label_bytes - ellipsis.len) catch return storeFallback(out);
    var len = encoded.bytes.len;
    @memcpy(out[0..len], encoded.bytes);
    if (encoded.truncated or head.len < masked.len or searched.len < raw.len) {
        @memcpy(out[len..][0..ellipsis.len], ellipsis);
        len += ellipsis.len;
    }
    return len;
}

fn storeFallback(out: *[max_label_bytes]u8) usize {
    const fallback = "tool call";
    @memcpy(out[0..fallback.len], fallback);
    return fallback.len;
}
