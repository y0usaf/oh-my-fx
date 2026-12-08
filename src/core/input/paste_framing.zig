const std = @import("std");
const debug_trace = @import("../shared/debug_trace.zig");

const Allocator = std.mem.Allocator;
const paste_start_marker = "\x1b[200~";
const paste_end_marker = "\x1b[201~";

pub const Owner = enum {
    none,
    composer,
    decision_prompt,
    question_freeform,
    approval_amendment,
    auth_code,
    auth_picker,
};

const paste_stall_ms: i64 = 1000;

fn holdsSecret(owner: Owner) bool {
    return owner == .auth_code or owner == .auth_picker;
}

fn endsWhenStalled(owner: Owner) bool {
    return holdsSecret(owner) or owner == .composer;
}

pub const InputLimits = struct {
    composer_bytes: usize = 8 * 1024 * 1024,
    decision_bytes: usize = 4096,

    pub fn single(max_bytes: usize) InputLimits {
        return .{
            .composer_bytes = max_bytes,
            .decision_bytes = max_bytes,
        };
    }

    pub fn forOwner(self: InputLimits, owner: Owner) usize {
        return switch (owner) {
            .composer => self.composer_bytes,
            .none, .decision_prompt, .question_freeform, .approval_amendment, .auth_code, .auth_picker => self.decision_bytes,
        };
    }
};

pub const default_input_limits: InputLimits = .{};

pub const FinalizeFailure = struct {
    owner: Owner,
    error_name: []const u8,
};

pub const ResetReason = union(enum) {
    decision_prompt_active,
    session_reset,
    shutdown,
    finalize_failed: FinalizeFailure,
    input_limit: Owner,
    invalid_utf8,
    unsupported_bytes: Owner,
    new_paste_stale_state,
    stalled,
};

pub const BoundaryState = enum {
    capturing,
    end_candidate,
};

pub const Settlement = union(enum) {
    none,
    finish: Finish,
};

const Finish = struct {
    dropped_suffix_bytes: usize,
};

fn acceptsPastedByte(owner: Owner, byte: u8) bool {
    const is_printable = byte >= 32 and byte != 127;
    return switch (owner) {
        .composer => byte == '\r' or byte == '\n' or byte == '\t' or is_printable,
        .question_freeform => byte == '\r' or byte == '\n' or is_printable,
        .approval_amendment => byte == '\r' or byte == '\n' or byte == '\t' or is_printable,
        .auth_code, .auth_picker => is_printable,
        .none, .decision_prompt => false,
    };
}

pub const State = struct {
    owner: Owner = .none,
    boundary: BoundaryState = .capturing,
    unsafe_suffix_bytes: usize = 0,
    continuation_match_len: usize = 0,
    end_match_len: usize = 0,
    end_candidate_buffer_len: usize = 0,
    end_candidate_overflow_bytes: usize = 0,
    overflow_bytes: usize = 0,
    buffer_limit: usize = std.math.maxInt(usize),
    decision_bytes: usize = 0,
    carried_bytes: usize = 0,
    last_bytes_ms: i64 = 0,
    seen_bytes_at_last: usize = 0,
    seen_bytes: usize = 0,
    buffer: std.ArrayList(u8) = .empty,

    pub fn deinit(self: *State, alloc: Allocator) void {
        self.resetWithTrace(.shutdown);
        self.buffer.deinit(alloc);
    }

    pub fn active(self: *const State) bool {
        return self.owner != .none;
    }

    pub fn begin(self: *State, owner: Owner, max_buffer_len: usize) void {
        self.resetWithTrace(.new_paste_stale_state);
        self.owner = owner;
        self.buffer_limit = max_buffer_len;
    }

    pub fn noteStarted(self: *State, now_ms: i64) void {
        self.last_bytes_ms = now_ms;
        self.seen_bytes_at_last = self.seen_bytes;
    }

    pub fn stalled(self: *State, now_ms: i64) bool {
        if (!self.active() or !endsWhenStalled(self.owner)) return false;
        if (self.boundary == .end_candidate) return false;
        return self.quietFor(now_ms, paste_stall_ms);
    }

    pub fn continuationStalled(self: *State, now_ms: i64) bool {
        if (!self.active() or self.boundary != .end_candidate or !self.awaitsContinuation()) return false;
        return self.quietFor(now_ms, paste_stall_ms);
    }

    pub fn stopAwaitingContinuation(self: *State) bool {
        if (self.boundary != .end_candidate or !self.awaitsContinuation()) return false;
        self.continuation_match_len = 0;
        return true;
    }

    fn quietFor(self: *State, now_ms: i64, quiet_ms: i64) bool {
        if (self.seen_bytes != self.seen_bytes_at_last) {
            self.noteStarted(now_ms);
            return false;
        }
        return now_ms - self.last_bytes_ms >= quiet_ms;
    }

    pub fn ingestDecodedSlice(
        self: *State,
        alloc: Allocator,
        bytes: []const u8,
    ) Allocator.Error!void {
        std.debug.assert(self.boundary == .capturing);
        if (self.owner == .none) return;
        self.seen_bytes +|= bytes.len;
        for (bytes, 0..) |byte, index| {
            self.captureByte(alloc, byte) catch |err| {
                self.carried_bytes +|= bytes.len - index - 1;
                return err;
            };
        }
    }

    pub fn consumeByte(
        self: *State,
        alloc: Allocator,
        byte: u8,
    ) Allocator.Error!void {
        self.seen_bytes +|= 1;
        switch (self.boundary) {
            .capturing => {},
            .end_candidate => {
                if (self.advanceContinuationMatcher(byte)) self.continueAfterEndMarker();
                return;
            },
        }

        switch (self.owner) {
            .none => return,
            .decision_prompt => {},
            .composer, .question_freeform, .approval_amendment, .auth_code, .auth_picker => {
                if (byte == 0x1b) {
                    self.end_candidate_buffer_len = self.buffer.items.len;
                    self.end_candidate_overflow_bytes = self.overflow_bytes;
                }
            },
        }
        try self.captureByte(alloc, byte);

        if (!self.advanceEndMatcher(byte)) return;

        switch (self.owner) {
            .none => {},
            .decision_prompt => self.decision_bytes -|= paste_end_marker.len,
            .composer, .question_freeform, .approval_amendment, .auth_code, .auth_picker => {
                self.buffer.items.len = @min(
                    self.buffer.items.len,
                    self.end_candidate_buffer_len,
                );
                self.overflow_bytes = self.end_candidate_overflow_bytes;
                self.carried_bytes -|= paste_end_marker.len;
            },
        }
        self.end_match_len = 0;
        self.end_candidate_buffer_len = 0;
        self.end_candidate_overflow_bytes = 0;
        self.boundary = .end_candidate;
    }

    pub fn settleDeliveryEpoch(self: *const State) Settlement {
        if (!self.active()) return .none;
        return switch (self.boundary) {
            .capturing => .none,
            .end_candidate => if (self.awaitsContinuation())
                .none
            else
                .{ .finish = .{ .dropped_suffix_bytes = self.unsafe_suffix_bytes } },
        };
    }

    fn awaitsContinuation(self: *const State) bool {
        return self.continuation_match_len > 0;
    }

    pub fn byteCount(self: *const State) usize {
        return switch (self.owner) {
            .none => 0,
            .decision_prompt => self.decision_bytes,
            .composer, .question_freeform, .approval_amendment, .auth_code, .auth_picker => self.buffer.items.len,
        };
    }

    pub fn attemptedBytes(self: *const State) usize {
        return self.buffer.items.len +| self.overflow_bytes;
    }

    pub fn beginHandling(self: *State) void {
        self.owner = .none;
        self.boundary = .capturing;
        self.continuation_match_len = 0;
        self.end_match_len = 0;
        self.end_candidate_buffer_len = 0;
        self.end_candidate_overflow_bytes = 0;
    }

    fn continueDiscarding(self: *State) void {
        self.owner = .decision_prompt;
        self.decision_bytes = 0;
    }

    pub fn finishHandled(self: *State) void {
        self.clearRetainingCapacity();
    }

    pub fn finishSecretHandled(self: *State) void {
        self.clearRetainingCapacity();
        if (self.buffer.capacity > 0) std.crypto.secureZero(u8, self.buffer.allocatedSlice());
    }

    pub fn resetSecretWithTrace(self: *State, reason: ResetReason) void {
        std.debug.assert(holdsSecret(self.owner));
        self.resetWithTrace(reason);
    }

    pub fn resetWithTrace(self: *State, reason: ResetReason) void {
        const clear_secret = holdsSecret(self.owner);
        switch (reason) {
            .finalize_failed => |failure| {
                if (self.carried_bytes > 0) {
                    debug_trace.logf(
                        "input",
                        "{s} paste dropped bytes={d} reason=finalize_failed error={s}",
                        .{ ownerLabel(failure.owner), self.carried_bytes, failure.error_name },
                    );
                }
            },
            .input_limit => |owner| {
                debug_trace.logf(
                    "input",
                    "{s} paste dropped bytes={d} reason=input_limit",
                    .{ ownerLabel(owner), self.carried_bytes },
                );
            },
            .invalid_utf8 => {
                if (self.carried_bytes > 0) {
                    debug_trace.logf(
                        "input",
                        "{s} paste dropped bytes={d} reason=invalid_utf8",
                        .{ ownerLabel(self.owner), self.carried_bytes },
                    );
                }
            },
            .unsupported_bytes => |owner| debug_trace.logf(
                "input",
                "{s} paste dropped bytes={d} reason=unsupported_bytes",
                .{ ownerLabel(owner), self.carried_bytes },
            ),
            .stalled => debug_trace.logf(
                "input",
                "{s} paste dropped bytes={d} reason=stalled",
                .{ ownerLabel(self.owner), self.carried_bytes },
            ),
            .new_paste_stale_state => {
                if (self.decision_bytes > 0) {
                    debug_trace.logf(
                        "input",
                        "decision prompt paste dropped bytes={d} reason=new_paste_stale_state",
                        .{self.decision_bytes},
                    );
                }
                if (self.carried_bytes > 0) {
                    debug_trace.logf(
                        "input",
                        "{s} paste dropped bytes={d} reason=new_paste_stale_state",
                        .{ ownerLabel(self.owner), self.carried_bytes },
                    );
                }
            },
            .decision_prompt_active, .session_reset, .shutdown => {
                switch (self.owner) {
                    .decision_prompt => debug_trace.logf(
                        "input",
                        "decision prompt paste dropped bytes={d} reason={s}",
                        .{ self.decision_bytes, resetReasonName(reason) },
                    ),
                    .composer, .question_freeform, .approval_amendment, .auth_code, .auth_picker => {
                        if (self.carried_bytes > 0) {
                            debug_trace.logf(
                                "input",
                                "{s} paste dropped bytes={d} reason={s}",
                                .{ ownerLabel(self.owner), self.carried_bytes, resetReasonName(reason) },
                            );
                        }
                    },
                    .none => {},
                }
            },
        }

        self.clearRetainingCapacity();
        if (clear_secret and self.buffer.capacity > 0) {
            std.crypto.secureZero(u8, self.buffer.allocatedSlice());
        }
    }

    fn clearRetainingCapacity(self: *State) void {
        self.owner = .none;
        self.boundary = .capturing;
        self.unsafe_suffix_bytes = 0;
        self.continuation_match_len = 0;
        self.end_match_len = 0;
        self.end_candidate_buffer_len = 0;
        self.end_candidate_overflow_bytes = 0;
        self.overflow_bytes = 0;
        self.buffer_limit = std.math.maxInt(usize);
        self.decision_bytes = 0;
        self.carried_bytes = 0;
        self.last_bytes_ms = 0;
        self.seen_bytes_at_last = 0;
        self.seen_bytes = 0;
        self.buffer.clearRetainingCapacity();
    }

    fn captureByte(
        self: *State,
        alloc: Allocator,
        byte: u8,
    ) Allocator.Error!void {
        switch (self.owner) {
            .none => return,
            .decision_prompt => self.decision_bytes +|= 1,
            .composer, .question_freeform, .approval_amendment, .auth_code, .auth_picker => {
                self.carried_bytes +|= 1;
                const captured_byte: u8 = if (self.owner == .question_freeform and byte == '\t')
                    ' '
                else
                    byte;
                if (acceptsPastedByte(self.owner, captured_byte)) try self.keepByte(alloc, captured_byte);
            },
        }
    }

    fn keepByte(self: *State, alloc: Allocator, byte: u8) Allocator.Error!void {
        if (self.buffer.items.len >= self.buffer_limit) {
            self.overflow_bytes +|= 1;
            return;
        }
        if (holdsSecret(self.owner) and self.buffer.capacity < self.buffer_limit) {
            try self.buffer.ensureTotalCapacityPrecise(alloc, self.buffer_limit);
        }
        try self.buffer.append(alloc, byte);
    }

    fn advanceContinuationMatcher(self: *State, byte: u8) bool {
        const opens_suffix = self.unsafe_suffix_bytes == self.continuation_match_len;
        self.unsafe_suffix_bytes +|= 1;
        if (!opens_suffix or byte != paste_start_marker[self.continuation_match_len]) {
            self.continuation_match_len = 0;
            return false;
        }
        self.continuation_match_len += 1;
        return self.continuation_match_len == paste_start_marker.len;
    }

    fn continueAfterEndMarker(self: *State) void {
        debug_trace.logf(
            "input",
            "paste continued owner={s} bytes={d} reason=start_marker_after_end_marker",
            .{ @tagName(self.owner), self.byteCount() },
        );
        self.boundary = .capturing;
        self.unsafe_suffix_bytes = 0;
        self.continuation_match_len = 0;
    }

    fn advanceEndMatcher(self: *State, byte: u8) bool {
        if (byte == 0x1b) {
            self.end_match_len = 1;
            return false;
        }
        if (self.end_match_len == 0) return false;
        if (byte != paste_end_marker[self.end_match_len]) {
            self.end_match_len = 0;
            return false;
        }

        self.end_match_len += 1;
        return self.end_match_len == paste_end_marker.len;
    }
};

fn resetReasonName(reason: ResetReason) []const u8 {
    return switch (reason) {
        .decision_prompt_active => "decision_prompt_active",
        .session_reset => "session_reset",
        .shutdown => "shutdown",
        .finalize_failed => "finalize_failed",
        .input_limit => "input_limit",
        .invalid_utf8 => "invalid_utf8",
        .unsupported_bytes => "unsupported_bytes",
        .new_paste_stale_state => "new_paste_stale_state",
        .stalled => "stalled",
    };
}

fn ownerLabel(owner: Owner) []const u8 {
    return switch (owner) {
        .none, .composer => "composer",
        .decision_prompt => "decision prompt",
        .question_freeform => "question freeform",
        .approval_amendment => "approval amendment",
        .auth_code => "authorization code",
        .auth_picker => "sign-in",
    };
}
