const std = @import("std");

pub const all_notes: u8 = 99;
const top_hundredths: u64 = @as(u64, all_notes) * 100;
const wait_share: u64 = 5_000;
const share_scale: u64 = 10_000;
const wait_half_ms: u64 = 60_000;
const longest_wait_ms: u64 = 24 * std.time.ms_per_hour;
const longest_step_ms: u64 = 60 * std.time.ms_per_s;

pub const Progress = struct {
    floor: u16 = 0,
    base: u8 = 0,
    notes: u8 = 0,
    waiting: bool = false,
    waited_ms: u32 = 0,
    seen_ms: i64 = 0,

    pub fn observed(self: *Progress, now_ms: i64) void {
        if (self.waiting and now_ms > self.seen_ms) {
            const passed: u64 = @intCast(now_ms -| self.seen_ms);
            if (passed <= longest_step_ms) {
                self.waited_ms = @intCast(@min(self.waited_ms + passed, longest_wait_ms));
            }
        }
        self.seen_ms = now_ms;
    }

    pub fn asked(self: *Progress, now_ms: i64) void {
        self.observed(now_ms);
        self.floor = self.value();
        self.base = self.notes;
        self.waited_ms = 0;
        self.waiting = true;
    }

    pub fn written(self: *Progress, percent: u8, now_ms: i64) bool {
        const count = @min(percent, all_notes);
        if (count <= self.notes) return false;
        self.observed(now_ms);
        self.notes = count;
        self.waiting = false;
        return true;
    }

    pub fn shown(self: Progress) u8 {
        return @intCast(self.value() / 100);
    }

    fn value(self: Progress) u16 {
        const floor: u64 = self.floor;
        const room = top_hundredths - floor;
        const head = self.waitShare();
        const span: u64 = all_notes - self.base;
        if (span == 0) return @intCast(floor + room * head / share_scale);
        const fresh: u64 = self.notes - self.base;
        return @intCast(floor + room * (head * span + (share_scale - head) * fresh) / (share_scale * span));
    }

    fn waitShare(self: Progress) u64 {
        const waited: u64 = self.waited_ms;
        return wait_share * waited / (waited + wait_half_ms);
    }
};
