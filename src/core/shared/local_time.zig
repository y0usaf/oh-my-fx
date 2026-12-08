const builtin = @import("builtin");
const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");

pub const max_timestamp_ms: i64 = 253_402_300_799_999;

const max_zone_name_len = 10;

pub const Zone = struct {
    offset_s: i32,
    name: []const u8,

    pub const utc: Zone = .{ .offset_s = 0, .name = "UTC" };
};

pub var test_zone: if (builtin.is_test) Zone else void = if (builtin.is_test) Zone.utc else {};

pub const Reading = struct {
    year: std.time.epoch.Year,
    month: std.time.epoch.Month,
    day: u5,
    hour: u5,
    minute: u6,
    second: u6,
    millisecond: u10,
    zone_name_buf: [max_zone_name_len]u8,
    zone_name_len: u8,

    pub fn zoneName(self: *const Reading) []const u8 {
        return self.zone_name_buf[0..self.zone_name_len];
    }

    pub fn format(self: Reading, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try fmt_rt.print(writer, "{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}:{d:0>2}.{d:0>3} {s}", .{
            self.year,
            self.month.numeric(),
            self.day,
            self.hour,
            self.minute,
            self.second,
            self.millisecond,
            self.zoneName(),
        });
    }
};

pub fn local(timestamp_ms: i64) ?Reading {
    if (timestamp_ms < 0 or timestamp_ms > max_timestamp_ms) return null;
    return inZone(timestamp_ms, localZoneAt(@divFloor(timestamp_ms, std.time.ms_per_s)));
}

fn inZone(timestamp_ms: i64, requested: Zone) ?Reading {
    if (timestamp_ms < 0 or timestamp_ms > max_timestamp_ms) return null;
    var zone = requested;
    var local_ms = timestamp_ms + @as(i64, zone.offset_s) * std.time.ms_per_s;
    if (@abs(zone.offset_s) >= std.time.s_per_day or local_ms < 0 or local_ms > max_timestamp_ms) {
        zone = .utc;
        local_ms = timestamp_ms;
    }
    const epoch_seconds: std.time.epoch.EpochSeconds = .{
        .secs = @intCast(@divFloor(local_ms, std.time.ms_per_s)),
    };
    const day = epoch_seconds.getDaySeconds();
    const year_day = epoch_seconds.getEpochDay().calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    var reading: Reading = .{
        .year = year_day.year,
        .month = month_day.month,
        .day = month_day.day_index + 1,
        .hour = day.getHoursIntoDay(),
        .minute = day.getMinutesIntoHour(),
        .second = day.getSecondsIntoMinute(),
        .millisecond = @intCast(@mod(local_ms, std.time.ms_per_s)),
        .zone_name_buf = undefined,
        .zone_name_len = 0,
    };
    reading.zone_name_len = @intCast(writeZoneName(zone, &reading.zone_name_buf).len);
    return reading;
}

fn writeZoneName(zone: Zone, buf: *[max_zone_name_len]u8) []const u8 {
    if (isPlainZoneName(zone.name)) {
        @memcpy(buf[0..zone.name.len], zone.name);
        return buf[0..zone.name.len];
    }
    const minutes = @abs(zone.offset_s) / std.time.s_per_min;
    buf[0] = if (zone.offset_s < 0) '-' else '+';
    buf[1..3].* = std.fmt.digits2(@intCast(minutes / 60));
    buf[3..5].* = std.fmt.digits2(@intCast(minutes % 60));
    return buf[0..5];
}

fn isPlainZoneName(name: []const u8) bool {
    if (name.len == 0 or name.len > max_zone_name_len) return false;
    for (name) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '+' and byte != '-') return false;
    }
    return true;
}

const Tm = extern struct {
    sec: c_int,
    min: c_int,
    hour: c_int,
    mday: c_int,
    mon: c_int,
    year: c_int,
    wday: c_int,
    yday: c_int,
    isdst: c_int,
    gmtoff: c_long,
    zone: ?[*:0]const u8,
};

extern "c" fn localtime_r(timer: *const std.c.time_t, result: *Tm) ?*Tm;

fn localZoneAt(epoch_s: i64) Zone {
    if (builtin.is_test) return test_zone;
    if (!builtin.link_libc or builtin.target.os.tag == .wasi) return .utc;
    const timer = std.math.cast(std.c.time_t, epoch_s) orelse return .utc;
    var tm: Tm = undefined;
    if (localtime_r(&timer, &tm) == null) return .utc;
    const offset_s = std.math.cast(i32, tm.gmtoff) orelse return .utc;
    return .{
        .offset_s = offset_s,
        .name = if (tm.zone) |name| std.mem.span(name) else "",
    };
}
