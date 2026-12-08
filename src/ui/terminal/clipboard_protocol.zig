const std = @import("std");
const debug_trace = @import("../../core/shared/debug_trace.zig");
const io_mod = @import("../../core/shared/io.zig");

const Allocator = std.mem.Allocator;

const png_mime_base64 = "aW1hZ2UvcG5n";
const text_utf8_mime_base64 = "dGV4dC9wbGFpbjtjaGFyc2V0PXV0Zi04";
const text_mime_base64 = "dGV4dC9wbGFpbg==";
const listing_mime_base64 = "Lg==";
const paste_event_name_base64 = "UGFzdGUgZXZlbnQ=";
const mode_query = "\x1b[?5522$p";
const packet_prefix = "\x1b]5522;";
const mode_report_prefix = "\x1b[?5522;";

pub const max_paste_password_bytes: usize = 128;
pub const max_paste_mime_list_bytes: usize = 4096;

pub const image_read_request = mode_query ++ packet_prefix ++ "type=read;" ++ png_mime_base64 ++ "\x1b\\";

pub const mode_report_timeout_ms: i64 = 2_000;
pub const reply_timeout_ms: i64 = 60_000;
pub const transfer_idle_timeout_ms: i64 = 5_000;
pub const packet_idle_timeout_ms: i64 = 1_000;
const max_packet_bytes: usize = 8 * 1024;

pub const ModeSupport = enum { supported, unsupported };

const ReplyStart = union(enum) {
    none,
    pending,
    packet,
    mode: ModeSupport,
};

pub fn classifyReplyStart(candidate: []const u8) ReplyStart {
    if (std.mem.startsWith(u8, packet_prefix, candidate)) {
        return if (candidate.len == packet_prefix.len) .packet else .pending;
    }
    if (std.mem.startsWith(u8, mode_report_prefix, candidate)) return .pending;
    if (!std.mem.startsWith(u8, candidate, mode_report_prefix)) return .none;

    const rest = candidate[mode_report_prefix.len..];
    if (!std.ascii.isDigit(rest[0])) return .none;
    if (rest.len == 1) return .pending;
    if (rest[1] != '$') return .none;
    if (rest.len == 2) return .pending;
    if (rest.len != 3 or rest[2] != 'y') return .none;
    return .{ .mode = switch (rest[0]) {
        '1', '2', '3' => .supported,
        else => .unsupported,
    } };
}

pub fn replyStartIsCertain(candidate: []const u8) bool {
    if (candidate.len >= 4 and std.mem.startsWith(u8, packet_prefix, candidate[0..4])) return true;
    return candidate.len >= 5 and std.mem.startsWith(u8, mode_report_prefix, candidate[0..5]);
}

pub fn holdsReplyStart(candidate: []const u8, request_open: bool) bool {
    if (classifyReplyStart(candidate) != .pending) return false;
    if (replyStartIsCertain(candidate)) return true;
    return request_open and candidate.len >= 2 and !std.mem.eql(u8, candidate, "\x1b[");
}

pub const PasteLocation = enum {
    clipboard,
    primary,
};

pub const PasteMime = enum {
    png,
    text_utf8,
    text,
};

fn mimeBase64(mime: PasteMime) []const u8 {
    return switch (mime) {
        .png => png_mime_base64,
        .text_utf8 => text_utf8_mime_base64,
        .text => text_mime_base64,
    };
}

pub fn pickPasteMime(mimes: []const u8, image_allowed: bool) ?PasteMime {
    var has_png = false;
    var has_text_utf8 = false;
    var has_text = false;
    var index: usize = 0;
    while (index < mimes.len) {
        while (index < mimes.len and std.ascii.isWhitespace(mimes[index])) : (index += 1) {}
        if (index == mimes.len) break;
        const start = index;
        while (index < mimes.len and !std.ascii.isWhitespace(mimes[index])) : (index += 1) {}
        const token = mimes[start..index];
        if (std.mem.eql(u8, token, "text/plain;charset=utf-8")) {
            has_text_utf8 = true;
        } else if (std.mem.eql(u8, token, "text/plain")) {
            has_text = true;
        } else if (image_allowed and std.mem.eql(u8, token, "image/png")) {
            has_png = true;
        }
    }
    if (has_text_utf8) return .text_utf8;
    if (has_text) return .text;
    if (has_png) return .png;
    return null;
}

pub fn writePasteReadRequest(
    writer: *std.Io.Writer,
    password: []const u8,
    location: PasteLocation,
    mime: PasteMime,
) std.Io.Writer.Error!void {
    try writer.writeAll(packet_prefix);
    try writer.writeAll("type=read");
    if (location == .primary) try writer.writeAll(":loc=primary");
    if (password.len > 0) {
        try writer.writeAll(":pw=");
        const chunk_cap = 3 * 32;
        var b64_buf: [std.base64.Base64Encoder.init(std.base64.standard_alphabet_chars, '=').calcSize(chunk_cap)]u8 = undefined;
        defer std.crypto.secureZero(u8, &b64_buf);
        var raw_offset: usize = 0;
        while (raw_offset < password.len) {
            const chunk_len = @min(chunk_cap, password.len - raw_offset);
            const encoded = std.base64.Base64Encoder.init(std.base64.standard_alphabet_chars, '=').encode(
                &b64_buf,
                password[raw_offset .. raw_offset + chunk_len],
            );
            try writer.writeAll(encoded);
            raw_offset += chunk_len;
        }
    }
    try writer.writeAll(":name=");
    try writer.writeAll(paste_event_name_base64);
    try writer.writeByte(';');
    try writer.writeAll(mimeBase64(mime));
    try writer.writeAll("\x1b\\");
}

pub const Outcome = union(enum) {
    image: std.ArrayList(u8),
    no_image,
    unsupported,
    denied,
    busy,
    timed_out,
    too_large,
    malformed,

    pub fn deinit(self: *Outcome, alloc: Allocator) void {
        switch (self.*) {
            .image => |*bytes| bytes.deinit(alloc),
            else => {},
        }
        self.* = undefined;
    }
};

pub const PasteEvent = struct {
    password: std.ArrayList(u8),
    location: PasteLocation,
    mimes: std.ArrayList(u8),

    pub fn deinit(self: *PasteEvent, alloc: Allocator) void {
        if (self.password.capacity > 0) {
            std.crypto.secureZero(u8, self.password.allocatedSlice());
        }
        self.password.deinit(alloc);
        self.mimes.deinit(alloc);
        self.* = undefined;
    }
};

pub const PasteEventOutcome = union(enum) {
    paste_event: PasteEvent,
    busy,
    timed_out,
    malformed,

    pub fn deinit(self: *PasteEventOutcome, alloc: Allocator) void {
        switch (self.*) {
            .paste_event => |*event| event.deinit(alloc),
            else => {},
        }
        self.* = undefined;
    }
};

pub const TextOutcome = union(enum) {
    text: std.ArrayList(u8),
    no_text,
    unsupported,
    denied,
    busy,
    timed_out,
    too_large,
    malformed,

    pub fn deinit(self: *TextOutcome, alloc: Allocator) void {
        switch (self.*) {
            .text => |*bytes| {
                if (bytes.capacity > 0) {
                    std.crypto.secureZero(u8, bytes.allocatedSlice());
                }
                bytes.deinit(alloc);
            },
            else => {},
        }
        self.* = undefined;
    }
};

const RequestKind = enum {
    image,
    text,
};

const RequestError = enum {
    unsupported,
    denied,
    busy,
    timed_out,
    too_large,
    malformed,

    fn toImageOutcome(self: RequestError) Outcome {
        return switch (self) {
            .unsupported => .unsupported,
            .denied => .denied,
            .busy => .busy,
            .timed_out => .timed_out,
            .too_large => .too_large,
            .malformed => .malformed,
        };
    }

    fn toTextOutcome(self: RequestError) TextOutcome {
        return switch (self) {
            .unsupported => .unsupported,
            .denied => .denied,
            .busy => .busy,
            .timed_out => .timed_out,
            .too_large => .too_large,
            .malformed => .malformed,
        };
    }
};

const Phase = union(enum) {
    idle,
    awaiting_mode: i64,
    awaiting_reply: i64,
    receiving: i64,
    listing: i64,
    discarding: i64,
};

const BusyListing = union(enum) {
    none,
    tentative: i64,
    confirmed: i64,
};

const InputOwner = enum {
    none,
    packet,
    resync,
};

const Packet = struct {
    kind: []const u8,
    status: []const u8,
    mime: ?[]const u8,
    loc: ?[]const u8,
    pw: ?[]const u8,
    payload: []const u8,
};

pub const Reader = struct {
    phase: Phase = .idle,
    request_kind: RequestKind = .image,
    request_mime: PasteMime = .png,
    max_payload_bytes: usize = 0,
    payload: std.ArrayList(u8) = .empty,
    saved_awaiting_phase: ?Phase = null,
    listing_has_pw: bool = false,
    listing_location: PasteLocation = .clipboard,
    listing_loc_invalid: bool = false,
    listing_saw_mime_list: bool = false,
    listing_password: std.ArrayList(u8) = .empty,
    listing_mimes: std.ArrayList(u8) = .empty,
    busy_listing: BusyListing = .none,
    packet: std.ArrayList(u8) = .empty,
    owner: InputOwner = .none,
    owner_deadline_ms: i64 = 0,
    packet_escape: bool = false,
    packet_invalid: bool = false,
    resync_dropped_bytes: usize = 0,
    outcome: ?Outcome = null,
    text_outcome: ?TextOutcome = null,
    paste_event_outcome: ?PasteEventOutcome = null,
    queued_busy_paste_event: bool = false,

    pub fn deinit(self: *Reader, alloc: Allocator) void {
        if (self.payload.items.len > 0) {
            debug_trace.logf(
                "clipboard",
                "clipboard payload dropped bytes={d} kind={s} reason=shutdown",
                .{ self.payload.items.len, @tagName(self.request_kind) },
            );
        }
        zeroAndDeinitList(&self.payload, alloc);
        zeroAndDeinitList(&self.listing_password, alloc);
        self.listing_mimes.deinit(alloc);
        zeroAndDeinitList(&self.packet, alloc);
        if (self.outcome) |*outcome| outcome.deinit(alloc);
        if (self.text_outcome) |*outcome| outcome.deinit(alloc);
        if (self.paste_event_outcome) |*outcome| outcome.deinit(alloc);
        self.* = .{};
    }

    pub fn pending(self: *const Reader) bool {
        return self.requestOrListingActive() or self.queued_busy_paste_event;
    }

    fn requestOrListingActive(self: *const Reader) bool {
        return self.phase != .idle or
            self.outcome != null or
            self.text_outcome != null or
            self.paste_event_outcome != null or
            self.busy_listing != .none;
    }

    pub fn begin(self: *Reader, now_ms: i64, max_image_bytes: usize) error{RequestPending}!void {
        if (self.requestOrListingActive()) return error.RequestPending;
        self.request_kind = .image;
        self.request_mime = .png;
        self.max_payload_bytes = max_image_bytes;
        self.saved_awaiting_phase = null;
        self.phase = .{ .awaiting_mode = io_mod.addMillis(now_ms, mode_report_timeout_ms) };
    }

    pub fn beginPasteImage(self: *Reader, now_ms: i64, max_image_bytes: usize) error{RequestPending}!void {
        if (self.requestOrListingActive()) return error.RequestPending;
        self.request_kind = .image;
        self.request_mime = .png;
        self.max_payload_bytes = max_image_bytes;
        self.saved_awaiting_phase = null;
        self.phase = .{ .awaiting_reply = io_mod.addMillis(now_ms, reply_timeout_ms) };
    }

    pub fn beginText(self: *Reader, now_ms: i64, max_text_bytes: usize, mime: PasteMime) error{RequestPending}!void {
        std.debug.assert(mime != .png);
        if (self.requestOrListingActive()) return error.RequestPending;
        self.request_kind = .text;
        self.request_mime = mime;
        self.max_payload_bytes = max_text_bytes;
        self.saved_awaiting_phase = null;
        self.phase = .{ .awaiting_reply = io_mod.addMillis(now_ms, reply_timeout_ms) };
    }

    pub fn cancel(self: *Reader) void {
        std.debug.assert(self.phase == .awaiting_mode or self.phase == .awaiting_reply);
        self.phase = .idle;
        self.saved_awaiting_phase = null;
        self.request_kind = .image;
        self.request_mime = .png;
        self.max_payload_bytes = 0;
    }

    pub fn noteModeReport(self: *Reader, alloc: Allocator, support: ModeSupport, now_ms: i64) void {
        switch (self.phase) {
            .awaiting_mode => switch (support) {
                .supported => self.phase = .{ .awaiting_reply = io_mod.addMillis(now_ms, reply_timeout_ms) },
                .unsupported => self.finishRequestError(alloc, .unsupported),
            },
            else => debug_trace.logf(
                "clipboard",
                "clipboard mode report ignored support={s} phase={s}",
                .{ @tagName(support), @tagName(self.phase) },
            ),
        }
    }

    pub fn ownsInput(self: *const Reader) bool {
        return self.owner != .none;
    }

    pub fn dropReplyStart(self: *Reader, alloc: Allocator, now_ms: i64) void {
        if (self.owner != .none) return;
        self.owner = .resync;
        self.resync_dropped_bytes = 0;
        self.failCurrent(alloc, .timed_out, now_ms);
    }

    pub fn beginPacket(self: *Reader, alloc: Allocator, now_ms: i64) void {
        std.debug.assert(self.owner == .none);
        self.owner = .packet;
        self.packet_escape = false;
        self.packet_invalid = false;
        zeroAndClearList(&self.packet);
        self.packet.ensureTotalCapacity(alloc, max_packet_bytes) catch {
            debug_trace.logf("clipboard", "clipboard packet buffer unavailable reason=out_of_memory", .{});
            self.packet_invalid = true;
        };
        self.owner_deadline_ms = io_mod.addMillis(now_ms, packet_idle_timeout_ms);
    }

    pub fn feedOwnedByte(self: *Reader, alloc: Allocator, byte: u8, now_ms: i64) bool {
        switch (self.owner) {
            .none => unreachable,
            .packet => {
                self.feedPacketByte(alloc, byte, now_ms);
                return true;
            },
            .resync => return self.feedResyncByte(byte),
        }
    }

    pub fn due(self: *const Reader, now_ms: i64) bool {
        switch (self.owner) {
            .none, .resync => {},
            .packet => return now_ms >= self.owner_deadline_ms,
        }
        const busy_due = switch (self.busy_listing) {
            .none => false,
            .tentative, .confirmed => |deadline_ms| now_ms >= deadline_ms,
        };
        if (busy_due) return true;
        return switch (self.phase) {
            .idle => false,
            .awaiting_mode, .awaiting_reply, .receiving, .listing, .discarding => |deadline_ms| now_ms >= deadline_ms,
        };
    }

    pub fn poll(self: *Reader, alloc: Allocator, now_ms: i64) void {
        if (!self.due(now_ms)) return;
        switch (self.owner) {
            .none => {},
            .packet => {
                if (now_ms < self.owner_deadline_ms) return;
                debug_trace.logf(
                    "clipboard",
                    "clipboard packet dropped bytes={d} reason=idle_timeout",
                    .{self.packet.items.len},
                );
                zeroAndClearList(&self.packet);
                self.owner = .resync;
                self.resync_dropped_bytes = 0;
                self.failCurrent(alloc, .timed_out, now_ms);
                return;
            },
            .resync => {},
        }
        switch (self.busy_listing) {
            .none => {},
            .tentative => |deadline_ms| if (now_ms >= deadline_ms) {
                self.busy_listing = .none;
            },
            .confirmed => |deadline_ms| if (now_ms >= deadline_ms) {
                self.busy_listing = .none;
                self.finishPasteEvent(alloc, .busy);
            },
        }
        switch (self.phase) {
            .idle => {},
            .awaiting_mode => |deadline_ms| if (now_ms >= deadline_ms) {
                debug_trace.logf("clipboard", "clipboard mode report missing", .{});
                self.finishRequestError(alloc, .unsupported);
            },
            .awaiting_reply => |deadline_ms| if (now_ms >= deadline_ms) {
                self.finishRequestError(alloc, .timed_out);
            },
            .receiving => |deadline_ms| if (now_ms >= deadline_ms) {
                self.failRequest(alloc, .timed_out, now_ms);
            },
            .listing => |deadline_ms| if (now_ms >= deadline_ms) {
                self.settleConfirmedBusy(alloc);
                if (self.listing_has_pw or self.listing_saw_mime_list) {
                    self.failListing(alloc, .timed_out, now_ms);
                } else {
                    debug_trace.logf("clipboard", "clipboard packet dropped status=OK reason=no_request", .{});
                    self.resetListingState(alloc);
                    self.phase = .idle;
                }
            },
            .discarding => |deadline_ms| if (now_ms >= deadline_ms) {
                self.phase = .idle;
            },
        }
    }

    pub fn takeOutcome(self: *Reader) ?Outcome {
        const outcome = self.outcome orelse return null;
        self.outcome = null;
        return outcome;
    }

    pub fn takeTextOutcome(self: *Reader) ?TextOutcome {
        const outcome = self.text_outcome orelse return null;
        self.text_outcome = null;
        return outcome;
    }

    pub fn takePasteEventOutcome(self: *Reader) ?PasteEventOutcome {
        if (self.paste_event_outcome) |outcome| {
            self.paste_event_outcome = null;
            return outcome;
        }
        if (self.queued_busy_paste_event) {
            self.queued_busy_paste_event = false;
            return .busy;
        }
        return null;
    }

    fn feedPacketByte(self: *Reader, alloc: Allocator, byte: u8, now_ms: i64) void {
        self.owner_deadline_ms = io_mod.addMillis(now_ms, packet_idle_timeout_ms);
        if (self.packet_escape) {
            self.packet_escape = false;
            if (byte != '\\') {
                debug_trace.logf(
                    "clipboard",
                    "clipboard packet ended byte=0x{x:0>2} reason=escape_inside_packet",
                    .{byte},
                );
                self.packet_invalid = true;
            }
            return self.endPacket(alloc, now_ms);
        }
        switch (byte) {
            0x1b => self.packet_escape = true,
            0x07 => self.endPacket(alloc, now_ms),
            else => {
                if (self.packet_invalid) return;
                if (self.packet.items.len == max_packet_bytes) {
                    debug_trace.logf("clipboard", "clipboard packet too long limit={d}", .{max_packet_bytes});
                    self.packet_invalid = true;
                    return;
                }
                self.packet.appendAssumeCapacity(byte);
            },
        }
    }

    fn feedResyncByte(self: *Reader, byte: u8) bool {
        if (byte == 0x07) {
            self.resync_dropped_bytes += 1;
            self.endResync("terminator");
            return true;
        }
        if (!isReplyTextByte(byte)) {
            self.endResync("other_byte");
            return false;
        }
        self.resync_dropped_bytes += 1;
        if (self.resync_dropped_bytes == max_packet_bytes) self.endResync("packet_size");
        return true;
    }

    fn endResync(self: *Reader, reason: []const u8) void {
        std.debug.assert(self.owner == .resync);
        debug_trace.logf(
            "clipboard",
            "clipboard resync ended dropped_bytes={d} reason={s}",
            .{ self.resync_dropped_bytes, reason },
        );
        self.owner = .none;
        self.resync_dropped_bytes = 0;
    }

    fn endPacket(self: *Reader, alloc: Allocator, now_ms: i64) void {
        self.owner = .none;
        defer zeroAndClearList(&self.packet);
        if (self.packet_invalid) return self.failCurrent(alloc, .malformed, now_ms);
        const packet = parsePacket(self.packet.items) orelse {
            debug_trace.logf("clipboard", "clipboard packet unreadable bytes={d}", .{self.packet.items.len});
            return self.failCurrent(alloc, .malformed, now_ms);
        };
        if (!std.mem.eql(u8, packet.kind, "read")) {
            debug_trace.logf("clipboard", "clipboard packet ignored reason=not_a_read_reply", .{});
            return;
        }
        self.applyReadPacket(alloc, packet, now_ms);
    }

    fn applyReadPacket(self: *Reader, alloc: Allocator, packet: Packet, now_ms: i64) void {
        const status = packet.status;
        if (self.consumeBusyListingPacket(alloc, packet, now_ms)) return;

        const continues = std.mem.eql(u8, status, "OK") or std.mem.eql(u8, status, "DATA");
        switch (self.phase) {
            .idle => {
                if (std.mem.eql(u8, status, "OK")) {
                    self.startListingFromIdle(alloc, packet, now_ms);
                    return;
                }
                debug_trace.logf(
                    "clipboard",
                    "clipboard packet dropped status={s} reason=no_request",
                    .{traceStatus(status)},
                );
                return;
            },
            .listing => {
                self.applyListingPacket(alloc, packet, continues, now_ms);
                return;
            },
            .discarding => {
                if (std.mem.eql(u8, status, "OK") and isExplicitListingStart(packet)) {
                    self.busy_listing = .{ .confirmed = io_mod.addMillis(now_ms, transfer_idle_timeout_ms) };
                    return;
                }
                self.phase = if (continues) .{ .discarding = io_mod.addMillis(now_ms, transfer_idle_timeout_ms) } else .idle;
                return;
            },
            .awaiting_mode, .awaiting_reply, .receiving => {},
        }

        if (std.mem.eql(u8, status, "OK")) {
            if (isExplicitListingStart(packet)) {
                self.busy_listing = .{ .confirmed = io_mod.addMillis(now_ms, transfer_idle_timeout_ms) };
                return;
            }
            if (self.phase == .receiving) {
                self.busy_listing = .{ .tentative = io_mod.addMillis(now_ms, transfer_idle_timeout_ms) };
                return;
            }
            self.saved_awaiting_phase = self.phase;
            self.phase = .{ .receiving = io_mod.addMillis(now_ms, transfer_idle_timeout_ms) };
        } else if (std.mem.eql(u8, status, "DATA")) {
            if (self.phase != .receiving) {
                self.saved_awaiting_phase = null;
                return self.failRequest(alloc, .malformed, now_ms);
            }
            if (isListingData(packet) and self.saved_awaiting_phase != null and self.payload.items.len == 0) {
                self.phase = self.saved_awaiting_phase.?;
                self.saved_awaiting_phase = null;
                self.busy_listing = .{ .confirmed = io_mod.addMillis(now_ms, transfer_idle_timeout_ms) };
                return;
            }
            self.saved_awaiting_phase = null;
            self.phase = .{ .receiving = io_mod.addMillis(now_ms, transfer_idle_timeout_ms) };
            const mime = packet.mime orelse return;
            if (!std.mem.eql(u8, mime, mimeBase64(self.request_mime))) return;
            self.appendData(alloc, packet.payload, now_ms);
        } else if (std.mem.eql(u8, status, "DONE")) {
            self.saved_awaiting_phase = null;
            self.finishRequestDone(alloc);
        } else if (std.mem.eql(u8, status, "EPERM")) {
            self.finishRequestError(alloc, .denied);
        } else if (std.mem.eql(u8, status, "EBUSY")) {
            self.finishRequestError(alloc, .busy);
        } else if (std.mem.eql(u8, status, "ENOSYS")) {
            self.finishRequestError(alloc, .unsupported);
        } else {
            debug_trace.logf("clipboard", "clipboard packet unknown status_bytes={d}", .{status.len});
            self.failRequest(alloc, .malformed, now_ms);
        }
    }

    fn consumeBusyListingPacket(self: *Reader, alloc: Allocator, packet: Packet, now_ms: i64) bool {
        switch (self.busy_listing) {
            .none => return false,
            .tentative => {
                if (isListingData(packet)) {
                    self.busy_listing = .{ .confirmed = io_mod.addMillis(now_ms, transfer_idle_timeout_ms) };
                    return true;
                }
                self.busy_listing = .none;
                self.failRequest(alloc, .malformed, now_ms);
                return true;
            },
            .confirmed => {
                if (isListingData(packet)) {
                    self.busy_listing = .{ .confirmed = io_mod.addMillis(now_ms, transfer_idle_timeout_ms) };
                    return true;
                }
                if (std.mem.eql(u8, packet.status, "DONE")) {
                    self.busy_listing = .none;
                    self.finishPasteEvent(alloc, .busy);
                    return true;
                }
                return false;
            },
        }
    }

    fn startListingFromIdle(self: *Reader, alloc: Allocator, packet: Packet, now_ms: i64) void {
        self.resetListingState(alloc);
        const location = parsePasteLocation(packet.loc);
        if (packet.pw) |pw_b64| {
            self.listing_has_pw = true;
            const loc = location orelse {
                self.failListing(alloc, .malformed, now_ms);
                return;
            };
            self.listing_location = loc;
            var pw_buf: [max_paste_password_bytes]u8 = undefined;
            defer std.crypto.secureZero(u8, &pw_buf);
            const pw_len = decodeBoundedBase64(&pw_buf, pw_b64) orelse {
                self.failListing(alloc, .malformed, now_ms);
                return;
            };
            self.listing_password.appendSlice(alloc, pw_buf[0..pw_len]) catch {
                debug_trace.logf("clipboard", "paste password buffer unavailable reason=out_of_memory", .{});
                self.failListing(alloc, .malformed, now_ms);
                return;
            };
        } else {
            self.listing_has_pw = false;
            if (location) |loc| {
                self.listing_location = loc;
            } else {
                self.listing_loc_invalid = true;
            }
        }
        self.phase = .{ .listing = io_mod.addMillis(now_ms, transfer_idle_timeout_ms) };
    }

    fn applyListingOk(self: *Reader, alloc: Allocator, packet: Packet, now_ms: i64) void {
        if (self.listing_has_pw) {
            const repeats_listing = if (packet.pw) |pw_b64| self.listingMatchesPassword(pw_b64) else false;
            if (repeats_listing) {
                self.failListing(alloc, .malformed, now_ms);
            } else {
                self.busy_listing = .{ .confirmed = io_mod.addMillis(now_ms, transfer_idle_timeout_ms) };
            }
            return;
        }
        if (!self.listing_saw_mime_list) {
            debug_trace.logf("clipboard", "clipboard packet dropped status=OK reason=no_request", .{});
            self.phase = .idle;
            self.startListingFromIdle(alloc, packet, now_ms);
            return;
        }
        if (isExplicitListingStart(packet)) {
            self.busy_listing = .{ .confirmed = io_mod.addMillis(now_ms, transfer_idle_timeout_ms) };
            return;
        }
        self.failListing(alloc, .malformed, now_ms);
    }

    fn applyListingPacket(self: *Reader, alloc: Allocator, packet: Packet, continues: bool, now_ms: i64) void {
        const status = packet.status;
        if (std.mem.eql(u8, status, "OK")) {
            self.applyListingOk(alloc, packet, now_ms);
            return;
        }
        if (packet.pw) |pw_b64| {
            if (!self.listingMatchesPassword(pw_b64)) {
                if (continues) {
                    self.failListing(alloc, .malformed, now_ms);
                } else {
                    self.finishListing(alloc, .malformed);
                }
                return;
            }
        }

        if (std.mem.eql(u8, status, "DATA")) {
            if (!isListingData(packet)) {
                if (!self.listing_has_pw and !self.listing_saw_mime_list) {
                    debug_trace.logf("clipboard", "clipboard packet dropped status=OK reason=no_request", .{});
                    debug_trace.logf("clipboard", "clipboard packet dropped status=DATA reason=no_request", .{});
                    self.resetListingState(alloc);
                    self.phase = .idle;
                    return;
                }
                self.phase = .{ .listing = io_mod.addMillis(now_ms, transfer_idle_timeout_ms) };
                return;
            }
            if (self.listing_loc_invalid) {
                self.failListing(alloc, .malformed, now_ms);
                return;
            }
            self.listing_saw_mime_list = true;
            self.phase = .{ .listing = io_mod.addMillis(now_ms, transfer_idle_timeout_ms) };
            self.appendListingMimeData(alloc, packet.payload, now_ms);
            return;
        }

        if (std.mem.eql(u8, status, "DONE")) {
            if (!self.listing_has_pw and !self.listing_saw_mime_list) {
                debug_trace.logf("clipboard", "clipboard packet dropped status=OK reason=no_request", .{});
                debug_trace.logf("clipboard", "clipboard packet dropped status=DONE reason=no_request", .{});
                self.resetListingState(alloc);
                self.phase = .idle;
                return;
            }
            if (!self.listing_saw_mime_list) {
                self.finishListing(alloc, .malformed);
                return;
            }
            const password = self.listing_password;
            self.listing_password = .empty;
            const mimes = self.listing_mimes;
            self.listing_mimes = .empty;
            const location = self.listing_location;
            self.finishListing(alloc, .{ .paste_event = .{
                .password = password,
                .location = location,
                .mimes = mimes,
            } });
            return;
        }

        if (!self.listing_has_pw and !self.listing_saw_mime_list) {
            debug_trace.logf("clipboard", "clipboard packet dropped status=OK reason=no_request", .{});
            debug_trace.logf(
                "clipboard",
                "clipboard packet dropped status={s} reason=no_request",
                .{traceStatus(status)},
            );
            self.resetListingState(alloc);
            self.phase = .idle;
            return;
        }
        self.finishListing(alloc, .malformed);
    }

    fn listingMatchesPassword(self: *const Reader, pw_b64: []const u8) bool {
        if (!self.listing_has_pw) return false;
        var pw_buf: [max_paste_password_bytes]u8 = undefined;
        defer std.crypto.secureZero(u8, &pw_buf);
        const pw_len = decodeBoundedBase64(&pw_buf, pw_b64) orelse return false;
        return std.mem.eql(u8, pw_buf[0..pw_len], self.listing_password.items);
    }

    fn appendListingMimeData(self: *Reader, alloc: Allocator, payload: []const u8, now_ms: i64) void {
        const decoder = @import("../../core/shared/base64_decode.zig").standard;
        const size = decoder.calcSizeForSlice(payload) catch return self.failListing(alloc, .malformed, now_ms);
        if (size > max_paste_mime_list_bytes - self.listing_mimes.items.len) {
            return self.failListing(alloc, .malformed, now_ms);
        }
        self.listing_mimes.ensureUnusedCapacity(alloc, size) catch {
            debug_trace.logf("clipboard", "paste mime list buffer unavailable bytes={d} reason=out_of_memory", .{size});
            return self.failListing(alloc, .malformed, now_ms);
        };
        const start = self.listing_mimes.items.len;
        decoder.decode(self.listing_mimes.unusedCapacitySlice()[0..size], payload) catch {
            return self.failListing(alloc, .malformed, now_ms);
        };
        self.listing_mimes.items.len = start + size;
    }

    fn appendData(self: *Reader, alloc: Allocator, payload: []const u8, now_ms: i64) void {
        const decoder = @import("../../core/shared/base64_decode.zig").standard;
        const size = decoder.calcSizeForSlice(payload) catch return self.failRequest(alloc, .malformed, now_ms);
        if (size > self.max_payload_bytes - self.payload.items.len) return self.failRequest(alloc, .too_large, now_ms);
        self.payload.ensureUnusedCapacity(alloc, size) catch {
            debug_trace.logf(
                "clipboard",
                "clipboard payload buffer unavailable bytes={d} kind={s} reason=out_of_memory",
                .{ size, @tagName(self.request_kind) },
            );
            return self.failRequest(alloc, .too_large, now_ms);
        };
        const start = self.payload.items.len;
        decoder.decode(self.payload.unusedCapacitySlice()[0..size], payload) catch {
            return self.failRequest(alloc, .malformed, now_ms);
        };
        self.payload.items.len = start + size;
    }

    fn finishRequestDone(self: *Reader, alloc: Allocator) void {
        if (self.payload.items.len == 0) {
            self.phase = .idle;
            self.saved_awaiting_phase = null;
            zeroAndFreeList(&self.payload, alloc);
            zeroAndFreeList(&self.packet, alloc);
            switch (self.request_kind) {
                .image => self.storeImageOutcome(alloc, .no_image),
                .text => self.storeTextOutcome(alloc, .no_text),
            }
            return;
        }
        const data = self.payload;
        self.payload = .empty;
        self.phase = .idle;
        self.saved_awaiting_phase = null;
        zeroAndFreeList(&self.packet, alloc);
        switch (self.request_kind) {
            .image => self.storeImageOutcome(alloc, .{ .image = data }),
            .text => self.storeTextOutcome(alloc, .{ .text = data }),
        }
    }

    fn finishRequestError(self: *Reader, alloc: Allocator, err: RequestError) void {
        self.phase = .idle;
        self.saved_awaiting_phase = null;
        zeroAndFreeList(&self.payload, alloc);
        zeroAndFreeList(&self.packet, alloc);
        switch (self.request_kind) {
            .image => self.storeImageOutcome(alloc, err.toImageOutcome()),
            .text => self.storeTextOutcome(alloc, err.toTextOutcome()),
        }
    }

    fn storeImageOutcome(self: *Reader, alloc: Allocator, outcome: Outcome) void {
        if (self.outcome != null) {
            var dropped = outcome;
            dropped.deinit(alloc);
            debug_trace.logf("clipboard", "clipboard outcome dropped reason=outcome_pending", .{});
            return;
        }
        self.outcome = outcome;
    }

    fn storeTextOutcome(self: *Reader, alloc: Allocator, outcome: TextOutcome) void {
        if (self.text_outcome != null) {
            var dropped = outcome;
            dropped.deinit(alloc);
            debug_trace.logf("clipboard", "clipboard text outcome dropped reason=outcome_pending", .{});
            return;
        }
        self.text_outcome = outcome;
    }

    fn failRequest(self: *Reader, alloc: Allocator, err: RequestError, now_ms: i64) void {
        switch (self.phase) {
            .idle, .discarding, .listing => return,
            .awaiting_mode, .awaiting_reply, .receiving => {},
        }
        if (self.payload.items.len > 0) {
            debug_trace.logf(
                "clipboard",
                "clipboard payload dropped bytes={d} kind={s} reason={s}",
                .{ self.payload.items.len, @tagName(self.request_kind), @tagName(err) },
            );
        }
        self.finishRequestError(alloc, err);
        self.phase = .{ .discarding = io_mod.addMillis(now_ms, transfer_idle_timeout_ms) };
    }

    fn resetListingState(self: *Reader, alloc: Allocator) void {
        self.listing_has_pw = false;
        self.listing_location = .clipboard;
        self.listing_loc_invalid = false;
        self.listing_saw_mime_list = false;
        zeroAndFreeList(&self.listing_password, alloc);
        self.listing_mimes.clearAndFree(alloc);
    }

    fn finishPasteEvent(self: *Reader, alloc: Allocator, outcome: PasteEventOutcome) void {
        if (self.paste_event_outcome) |*existing| {
            if (existing.* == .busy and outcome != .busy) {
                existing.* = outcome;
                self.queued_busy_paste_event = true;
                debug_trace.logf("clipboard", "busy notice queued reason=outcome_pending", .{});
                return;
            }
            var dropped = outcome;
            dropped.deinit(alloc);
            self.queued_busy_paste_event = true;
            debug_trace.logf("clipboard", "paste event queued as busy reason=outcome_pending", .{});
            return;
        }
        self.paste_event_outcome = outcome;
    }

    fn finishListing(self: *Reader, alloc: Allocator, outcome: PasteEventOutcome) void {
        self.phase = .idle;
        self.resetListingState(alloc);
        zeroAndFreeList(&self.packet, alloc);
        self.finishPasteEvent(alloc, outcome);
    }

    fn failListing(self: *Reader, alloc: Allocator, outcome: PasteEventOutcome, now_ms: i64) void {
        if (self.listing_mimes.items.len > 0) {
            debug_trace.logf(
                "clipboard",
                "paste listing dropped bytes={d} reason={s}",
                .{ self.listing_mimes.items.len, @tagName(outcome) },
            );
        }
        self.finishListing(alloc, outcome);
        self.phase = .{ .discarding = io_mod.addMillis(now_ms, transfer_idle_timeout_ms) };
    }

    fn settleConfirmedBusy(self: *Reader, alloc: Allocator) void {
        const confirmed = self.busy_listing == .confirmed;
        self.busy_listing = .none;
        if (confirmed) self.finishPasteEvent(alloc, .busy);
    }

    fn failCurrent(self: *Reader, alloc: Allocator, err: RequestError, now_ms: i64) void {
        switch (self.phase) {
            .idle, .discarding => {},
            .awaiting_mode, .awaiting_reply, .receiving => {
                if (self.busy_listing == .confirmed) {
                    self.busy_listing = .none;
                    self.finishPasteEvent(alloc, .busy);
                } else {
                    self.busy_listing = .none;
                }
                self.failRequest(alloc, err, now_ms);
            },
            .listing => {
                self.settleConfirmedBusy(alloc);
                if (self.listing_has_pw or self.listing_saw_mime_list) {
                    const paste_err: PasteEventOutcome = switch (err) {
                        .timed_out => .timed_out,
                        else => .malformed,
                    };
                    self.failListing(alloc, paste_err, now_ms);
                } else {
                    debug_trace.logf("clipboard", "clipboard packet dropped status=OK reason=no_request", .{});
                    self.resetListingState(alloc);
                    self.phase = .idle;
                }
            },
        }
    }
};

fn zeroAndClearList(list: *std.ArrayList(u8)) void {
    if (list.items.len > 0) std.crypto.secureZero(u8, list.items);
    list.clearRetainingCapacity();
}

fn zeroAndFreeList(list: *std.ArrayList(u8), alloc: Allocator) void {
    if (list.capacity > 0) std.crypto.secureZero(u8, list.allocatedSlice());
    list.clearAndFree(alloc);
}

fn zeroAndDeinitList(list: *std.ArrayList(u8), alloc: Allocator) void {
    if (list.capacity > 0) std.crypto.secureZero(u8, list.allocatedSlice());
    list.deinit(alloc);
}

fn parsePasteLocation(loc: ?[]const u8) ?PasteLocation {
    const value = loc orelse return .clipboard;
    if (std.mem.eql(u8, value, "primary")) return .primary;
    return null;
}

fn decodeBoundedBase64(out: []u8, encoded: []const u8) ?usize {
    const decoder = @import("../../core/shared/base64_decode.zig").standard;
    const size = decoder.calcSizeForSlice(encoded) catch return null;
    if (size > out.len) return null;
    decoder.decode(out[0..size], encoded) catch return null;
    return size;
}

fn isExplicitListingStart(packet: Packet) bool {
    return packet.pw != null or packet.loc != null;
}

fn isListingData(packet: Packet) bool {
    if (!std.mem.eql(u8, packet.status, "DATA")) return false;
    const mime = packet.mime orelse return false;
    return std.mem.eql(u8, mime, listing_mime_base64);
}

fn parsePacket(body: []const u8) ?Packet {
    const split = std.mem.findScalar(u8, body, ';');
    const metadata = if (split) |index| body[0..index] else body;
    var kind: ?[]const u8 = null;
    var status: []const u8 = "";
    var mime: ?[]const u8 = null;
    var loc: ?[]const u8 = null;
    var pw: ?[]const u8 = null;
    var fields = std.mem.splitScalar(u8, metadata, ':');
    while (fields.next()) |field| {
        const equals = std.mem.findScalar(u8, field, '=') orelse return null;
        const key = field[0..equals];
        const value = field[equals + 1 ..];
        if (std.mem.eql(u8, key, "type")) {
            kind = value;
        } else if (std.mem.eql(u8, key, "status")) {
            status = value;
        } else if (std.mem.eql(u8, key, "mime")) {
            mime = value;
        } else if (std.mem.eql(u8, key, "loc")) {
            loc = value;
        } else if (std.mem.eql(u8, key, "pw")) {
            pw = value;
        }
    }
    return .{
        .kind = kind orelse return null,
        .status = status,
        .mime = mime,
        .loc = loc,
        .pw = pw,
        .payload = if (split) |index| body[index + 1 ..] else "",
    };
}

fn isReplyTextByte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or switch (byte) {
        '+', '/', '=', ':', ';', '_', '-', '$' => true,
        else => false,
    };
}

const known_statuses = [_][]const u8{ "OK", "DATA", "DONE", "EPERM", "EBUSY", "ENOSYS" };

fn traceStatus(status: []const u8) []const u8 {
    for (known_statuses) |known| {
        if (std.mem.eql(u8, status, known)) return known;
    }
    return "unknown";
}

const testing = std.testing;

const FuzzDrive = struct {
    reader: Reader = .{},
    max_image_bytes: usize,
    max_text_bytes: usize = 128,
    now_ms: i64 = 0,
    requests: usize = 0,
    outcomes: usize = 0,
    text_requests: usize = 0,
    text_outcomes: usize = 0,
    candidate: [16]u8 = undefined,
    candidate_len: usize = 0,
    candidate_held: bool = false,

    fn route(self: *FuzzDrive, byte: u8) !void {
        if (self.reader.ownsInput() and self.reader.feedOwnedByte(testing.allocator, byte, self.now_ms)) return;
        if (self.candidate_len == 0 and byte != 0x1b) return self.typed(byte);
        const clipboard_start = replyStartIsCertain(self.candidate[0..self.candidate_len]);
        self.candidate[self.candidate_len] = byte;
        self.candidate_len += 1;
        self.candidate_held = holdsReplyStart(self.candidate[0..self.candidate_len], self.reader.pending());
        switch (classifyReplyStart(self.candidate[0..self.candidate_len])) {
            .pending => if (self.candidate_len == self.candidate.len) self.flushCandidate(),
            .packet => {
                self.candidate_len = 0;
                self.reader.beginPacket(testing.allocator, self.now_ms);
            },
            .mode => |support| {
                self.candidate_len = 0;
                self.reader.noteModeReport(testing.allocator, support, self.now_ms);
            },
            .none => {
                self.flushCandidate();
                if (!clipboard_start) return;
                if (byte != 0x1b) return self.typed(byte);
                self.candidate[0] = byte;
                self.candidate_len = 1;
                self.candidate_held = false;
            },
        }
    }

    fn typed(self: *FuzzDrive, byte: u8) !void {
        if (byte != 0x16 or self.reader.pending()) return;
        try self.reader.begin(self.now_ms, self.max_image_bytes);
        self.requests += 1;
    }

    fn flushCandidate(self: *FuzzDrive) void {
        self.candidate_len = 0;
    }

    fn pause(self: *FuzzDrive) void {
        if (self.candidate_len > 0 and self.candidate_held) {
            self.reader.dropReplyStart(testing.allocator, self.now_ms + packet_idle_timeout_ms);
        }
        self.candidate_len = 0;
    }

    fn settle(self: *FuzzDrive) !void {
        self.reader.poll(testing.allocator, self.now_ms);
        if (self.reader.takeOutcome()) |taken| {
            var outcome = taken;
            defer outcome.deinit(testing.allocator);
            if (outcome == .image) {
                try testing.expect(outcome.image.items.len <= self.max_image_bytes);
            }
            self.outcomes += 1;
        }
        if (self.reader.takeTextOutcome()) |taken| {
            var outcome = taken;
            defer outcome.deinit(testing.allocator);
            if (outcome == .text) {
                try testing.expect(outcome.text.items.len <= self.max_text_bytes);
            }
            self.text_outcomes += 1;
        }
        while (self.reader.takePasteEventOutcome()) |taken| {
            var outcome = taken;
            defer outcome.deinit(testing.allocator);
            if (outcome == .paste_event) {
                const pe = &outcome.paste_event;
                try testing.expect(pe.password.items.len <= max_paste_password_bytes);
                try testing.expect(pe.mimes.items.len <= max_paste_mime_list_bytes);
                if (pickPasteMime(pe.mimes.items, true)) |mime| {
                    var req_buf: [512]u8 = undefined;
                    var w: std.Io.Writer = .fixed(&req_buf);
                    try writePasteReadRequest(&w, pe.password.items, pe.location, mime);
                    if (!self.reader.pending() and mime != .png) {
                        try self.reader.beginText(self.now_ms, self.max_text_bytes, mime);
                        self.text_requests += 1;
                    }
                }
            }
        }
        try testing.expect(self.outcomes <= self.requests);
        try testing.expect(self.requests <= self.outcomes + 1);
        try testing.expect(self.text_outcomes <= self.text_requests);
        try testing.expect(self.text_requests <= self.text_outcomes + 1);
        const max_payload = @max(self.max_image_bytes, self.max_text_bytes);
        try testing.expect(self.reader.payload.items.len <= max_payload);
        try testing.expect(self.reader.listing_mimes.items.len <= max_paste_mime_list_bytes);
        try testing.expect(self.reader.listing_password.items.len <= max_paste_password_bytes);
        try testing.expect(self.reader.packet.items.len <= max_packet_bytes);
        try testing.expect(self.reader.resync_dropped_bytes < max_packet_bytes);
    }
};
