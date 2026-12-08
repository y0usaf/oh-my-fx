const std = @import("std");
const builtin = @import("builtin");
const clipboard_protocol = @import("clipboard_protocol.zig");
const debug_trace = @import("../../core/shared/debug_trace.zig");
const io_mod = @import("../../core/shared/io.zig");
const mode_rearm = @import("mode_rearm.zig");
const theme_protocol = @import("theme_protocol.zig");

pub const response_idle_timeout_ms: i64 = 75;
pub const background_response_timeout_ms: i64 = 200;
const clipboard_replies = builtin.target.os.tag != .wasi;

const max_candidate_bytes = 64;

pub const ThemeUpdate = struct {
    light: bool,
    rgb: ?theme_protocol.Rgb = null,
};

pub const ForwardBytes = struct {
    storage: [max_candidate_bytes + 1]u8 = undefined,
    len: u8 = 0,

    pub fn slice(self: *const ForwardBytes) []const u8 {
        return self.storage[0..self.len];
    }
};

pub const FeedResult = union(enum) {
    pending,
    consumed,
    forward: ForwardBytes,
    clipboard_packet,
    clipboard_mode: clipboard_protocol.ModeSupport,
};

pub const QueryRequest = enum {
    response_fence,
    background,
};

const BackgroundQuery = struct {
    deadline_ms: i64,
    background: ?ThemeUpdate = null,
};

const QueryState = union(enum) {
    idle,
    awaiting_response_fence: i64,
    background_ready,
    awaiting_background: BackgroundQuery,
};

pub const Monitor = struct {
    enabled: bool = false,
    candidate: [max_candidate_bytes]u8 = undefined,
    candidate_len: u8 = 0,
    candidate_deadline_ms: i64 = 0,
    deferred: [max_candidate_bytes]u8 = undefined,
    deferred_start: u8 = 0,
    deferred_len: u8 = 0,
    deferred_input_in_flight: bool = false,
    query_state: QueryState = .idle,
    theme_dirty: bool = false,
    notification_light: ?bool = null,
    settled_update: ?ThemeUpdate = null,
    settled_hold_traced: bool = false,
    rearm: mode_rearm.Schedule = .{},
    dropped_clipboard_start: bool = false,
    clipboard_reply_expected: bool = false,
    candidate_holds_clipboard: bool = false,

    pub fn start(self: *Monitor) void {
        self.enabled = true;
    }

    pub fn requestRearm(self: *Monitor) void {
        self.rearm.requestNow();
    }

    pub fn takeRearmRequest(self: *Monitor, now_ms: i64) bool {
        if (!self.enabled) return false;
        if (!self.rearm.due(now_ms)) return false;
        if (self.theme_dirty or self.query_state != .idle) return false;
        self.rearm.schedule(now_ms);
        return true;
    }

    pub fn hasPendingInput(self: *const Monitor) bool {
        return self.candidate_len > 0 or
            self.deferred_start < self.deferred_len or
            self.deferred_input_in_flight;
    }

    pub fn ownsInput(self: *const Monitor) bool {
        if (!self.enabled) return false;
        if (self.hasPendingInput()) return true;
        return switch (self.query_state) {
            .awaiting_response_fence, .awaiting_background => true,
            .idle, .background_ready => false,
        };
    }

    pub fn expectClipboardReply(self: *Monitor, expected: bool) void {
        self.clipboard_reply_expected = expected;
    }

    pub fn feed(self: *Monitor, byte: u8, now_ms: i64) FeedResult {
        if (!self.enabled) return forwardByte(byte);
        if (self.candidate_len == 0 and byte != 0x1b) return forwardByte(byte);
        if (self.candidate_len == 1 and byte == 0x1b) {
            self.candidate_deadline_ms = io_mod.addMillis(now_ms, response_idle_timeout_ms);
            return forwardByte(byte);
        }
        if (self.candidate_len == self.candidate.len) return self.forwardCandidateWith(byte);

        const clipboard_start = clipboard_replies and
            clipboard_protocol.replyStartIsCertain(self.candidate[0..self.candidate_len]);
        self.candidate[self.candidate_len] = byte;
        self.candidate_len += 1;
        const candidate = self.candidate[0..self.candidate_len];
        self.candidate_holds_clipboard = clipboard_replies and
            clipboard_protocol.holdsReplyStart(candidate, self.clipboard_reply_expected);
        self.candidate_deadline_ms = io_mod.addMillis(now_ms, if (self.candidate_holds_clipboard)
            clipboard_protocol.packet_idle_timeout_ms
        else
            response_idle_timeout_ms);
        if (std.mem.eql(u8, candidate, dark_response)) {
            self.candidate_len = 0;
            self.queueRefresh(false);
            return .consumed;
        }
        if (std.mem.eql(u8, candidate, light_response)) {
            self.candidate_len = 0;
            self.queueRefresh(true);
            return .consumed;
        }
        if (std.mem.startsWith(u8, dark_response, candidate) or
            std.mem.startsWith(u8, light_response, candidate))
        {
            return .pending;
        }

        if (comptime clipboard_replies) {
            switch (clipboard_protocol.classifyReplyStart(candidate)) {
                .none => if (clipboard_start) return self.dropBrokenClipboardStart(byte, now_ms),
                .pending => return .pending,
                .packet => {
                    self.candidate_len = 0;
                    self.candidate_deadline_ms = 0;
                    return .clipboard_packet;
                },
                .mode => |support| {
                    self.candidate_len = 0;
                    self.candidate_deadline_ms = 0;
                    return .{ .clipboard_mode = support };
                },
            }
        }

        switch (theme_protocol.classifyPrimaryDeviceAttributes(candidate)) {
            .pending => return .pending,
            .complete => {
                self.candidate_len = 0;
                self.candidate_deadline_ms = 0;
                self.finishResponseFence();
                return .consumed;
            },
            .invalid => {},
        }

        if (std.mem.startsWith(u8, osc11_prefix, candidate)) return .pending;
        if (std.mem.startsWith(u8, candidate, osc11_prefix)) {
            if (!std.mem.endsWith(u8, candidate, "\x07") and
                !std.mem.endsWith(u8, candidate, "\x1b\\"))
            {
                return .pending;
            }
            if (theme_protocol.parseOsc11Response(candidate)) |background| {
                self.candidate_len = 0;
                self.candidate_deadline_ms = 0;
                switch (self.query_state) {
                    .awaiting_background => |*query| {
                        query.background = .{
                            .light = background.light,
                            .rgb = background.rgb,
                        };
                    },
                    else => {},
                }
                return .consumed;
            }
        }
        return self.forwardCandidate();
    }

    pub fn due(self: *const Monitor, now_ms: i64) bool {
        if (self.candidate_len > 0 and now_ms >= self.candidate_deadline_ms) return true;
        return switch (self.query_state) {
            .awaiting_response_fence => |deadline_ms| now_ms >= deadline_ms,
            .awaiting_background => |query| now_ms >= query.deadline_ms,
            .idle, .background_ready => false,
        };
    }

    pub fn poll(self: *Monitor, now_ms: i64) void {
        if (!self.due(now_ms)) return;
        if (self.candidate_len > 0 and now_ms >= self.candidate_deadline_ms) {
            const candidate = self.candidate[0..self.candidate_len];
            if (std.mem.startsWith(u8, candidate, osc11_prefix)) {
                debug_trace.logf(
                    "theme",
                    "theme osc11 candidate dropped bytes={d} reason=osc11_idle_timeout",
                    .{self.candidate_len},
                );
                self.candidate_len = 0;
                self.candidate_deadline_ms = 0;
            } else if (self.candidate_holds_clipboard) {
                debug_trace.logf(
                    "theme",
                    "theme clipboard reply start dropped bytes={d} reason=idle_timeout",
                    .{self.candidate_len},
                );
                self.candidate_len = 0;
                self.candidate_deadline_ms = 0;
                self.dropped_clipboard_start = true;
            } else {
                self.deferCandidate();
            }
        }
        const query_deadline = switch (self.query_state) {
            .awaiting_response_fence => |deadline_ms| deadline_ms,
            .awaiting_background => |query| query.deadline_ms,
            .idle, .background_ready => return,
        };
        if (now_ms >= query_deadline) {
            debug_trace.logf("theme", "theme_query_timeout phase={s}", .{@tagName(self.query_state)});
            self.settleNotificationFallback();
        }
    }

    pub fn takeQueryRequest(self: *Monitor, now_ms: i64) ?QueryRequest {
        switch (self.query_state) {
            .idle => {
                if (!self.theme_dirty) return null;
                self.query_state = .{
                    .awaiting_response_fence = io_mod.addMillis(now_ms, background_response_timeout_ms),
                };
                return .response_fence;
            },
            .background_ready => {
                self.theme_dirty = false;
                self.query_state = .{ .awaiting_background = .{
                    .deadline_ms = io_mod.addMillis(now_ms, background_response_timeout_ms),
                } };
                return .background;
            },
            .awaiting_response_fence, .awaiting_background => return null,
        }
    }

    pub fn failQuery(self: *Monitor, now_ms: i64) void {
        _ = now_ms;
        if (self.query_state == .idle) return;
        self.settleNotificationFallback();
    }

    pub fn takeDroppedClipboardStart(self: *Monitor) bool {
        const dropped = self.dropped_clipboard_start;
        self.dropped_clipboard_start = false;
        return dropped;
    }

    pub fn takeSettledUpdate(self: *Monitor) ?ThemeUpdate {
        const update = self.settled_update;
        self.settled_update = null;
        self.settled_hold_traced = false;
        return update;
    }

    pub fn holdSettledUpdate(self: *Monitor, reason: []const u8) void {
        if (self.settled_update == null or self.settled_hold_traced) return;
        self.settled_hold_traced = true;
        debug_trace.logf("theme", "theme_update_held reason={s}", .{reason});
    }

    pub fn takeDeferredByte(self: *Monitor) ?u8 {
        std.debug.assert(!self.deferred_input_in_flight);
        if (self.deferred_start >= self.deferred_len) return null;
        const byte = self.deferred[self.deferred_start];
        self.deferred_start += 1;
        if (self.deferred_start == self.deferred_len) {
            self.deferred_start = 0;
            self.deferred_len = 0;
        }
        self.deferred_input_in_flight = true;
        return byte;
    }

    pub fn consumeDeferredInputDispatch(self: *Monitor) bool {
        const in_flight = self.deferred_input_in_flight;
        self.deferred_input_in_flight = false;
        return in_flight;
    }

    fn queueRefresh(self: *Monitor, light: bool) void {
        if (self.settled_update != null) {
            debug_trace.logf("theme", "theme_update_dropped reason=newer_notification", .{});
            self.settled_update = null;
            self.settled_hold_traced = false;
        }
        self.notification_light = light;
        self.theme_dirty = true;
    }

    fn finishResponseFence(self: *Monitor) void {
        switch (self.query_state) {
            .awaiting_response_fence => self.query_state = .background_ready,
            .awaiting_background => |query| {
                const update = query.background orelse return;
                self.query_state = .idle;
                if (self.theme_dirty) {
                    debug_trace.logf("theme", "theme_sample_dropped reason=newer_notification", .{});
                    return;
                }
                self.notification_light = null;
                self.settled_update = update;
            },
            .idle, .background_ready => {},
        }
    }

    fn settleNotificationFallback(self: *Monitor) void {
        self.query_state = .idle;
        self.theme_dirty = false;
        const light = self.notification_light orelse return;
        self.notification_light = null;
        self.settled_update = .{ .light = light };
    }

    fn dropBrokenClipboardStart(self: *Monitor, byte: u8, now_ms: i64) FeedResult {
        debug_trace.logf(
            "theme",
            "theme clipboard reply start dropped bytes={d} reason=broken_reply",
            .{self.candidate_len - 1},
        );
        self.candidate_len = 0;
        self.candidate_deadline_ms = 0;
        return self.feed(byte, now_ms);
    }

    fn deferCandidate(self: *Monitor) void {
        if (self.candidate_len == 0) return;
        std.debug.assert(self.deferred_start == self.deferred_len);
        @memcpy(self.deferred[0..self.candidate_len], self.candidate[0..self.candidate_len]);
        self.deferred_start = 0;
        self.deferred_len = self.candidate_len;
        self.candidate_len = 0;
        self.candidate_deadline_ms = 0;
    }

    fn forwardCandidate(self: *Monitor) FeedResult {
        var forwarded = ForwardBytes{};
        @memcpy(forwarded.storage[0..self.candidate_len], self.candidate[0..self.candidate_len]);
        forwarded.len = self.candidate_len;
        self.candidate_len = 0;
        self.candidate_deadline_ms = 0;
        return .{ .forward = forwarded };
    }

    fn forwardCandidateWith(self: *Monitor, byte: u8) FeedResult {
        var forwarded = self.forwardCandidate().forward;
        forwarded.storage[forwarded.len] = byte;
        forwarded.len += 1;
        return .{ .forward = forwarded };
    }
};

const dark_response = "\x1b[?997;1n";
const light_response = "\x1b[?997;2n";
const response_fence = "\x1b[?1;2c";
const osc11_prefix = "\x1b]11;rgb:";

fn forwardByte(byte: u8) FeedResult {
    var forwarded = ForwardBytes{};
    forwarded.storage[0] = byte;
    forwarded.len = 1;
    return .{ .forward = forwarded };
}
