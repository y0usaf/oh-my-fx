const std = @import("std");
const testing = std.testing;
const format = @import("format.zig");
const reader = @import("reader.zig");
const segment = @import("segment.zig");

pub const file_name = "gaps.json";
const tmp_file_name = "gaps.json.tmp";
pub const version: u16 = 1;
pub const reserve_bytes: usize = 4096;
pub const max_instances: usize = 32;
const max_read_bytes: usize = 64 * 1024;

pub const Counts = struct {
    events: u64 = 0,
    frames: u64 = 0,
    dropped: u64 = 0,
    missing: u64 = 0,
    torn: u64 = 0,
};

const InstanceEntry = struct {
    id: u64,
    evicted_through: u64,
};

pub const Summary = struct {
    segments: u64 = 0,
    unreadable: u64 = 0,
    unreadable_summaries: u64 = 0,
    totals: Counts = .{},
    instances: std.ArrayList(InstanceEntry) = .empty,

    pub fn deinit(self: *Summary, gpa: std.mem.Allocator) void {
        self.instances.deinit(gpa);
    }

    pub fn skips(self: *const Summary, instance: u64, index: u64) bool {
        for (self.instances.items) |entry| {
            if (entry.id == instance) return index <= entry.evicted_through;
        }
        return false;
    }

    pub fn hasInstance(self: *const Summary, instance: u64) bool {
        for (self.instances.items) |entry| {
            if (entry.id == instance) return true;
        }
        return false;
    }

    pub fn addEvicted(self: *Summary, gpa: std.mem.Allocator, instance: u64, index: u64, counts: ?Counts) !void {
        try self.raiseWatermark(gpa, instance, index);

        self.segments +|= 1;
        if (counts) |c| {
            self.totals.events +|= c.events;
            self.totals.frames +|= c.frames;
            self.totals.dropped +|= c.dropped;
            self.totals.missing +|= c.missing;
            self.totals.torn +|= c.torn;
        } else {
            self.unreadable +|= 1;
        }
    }

    fn raiseWatermark(self: *Summary, gpa: std.mem.Allocator, instance: u64, index: u64) !void {
        for (self.instances.items) |*entry| {
            if (entry.id != instance) continue;
            entry.evicted_through = @max(entry.evicted_through, index);
            return;
        }
        try self.instances.append(gpa, .{ .id = instance, .evicted_through = index });
    }

    pub fn load(gpa: std.mem.Allocator, dir: std.Io.Dir, io: std.Io) !Summary {
        const bytes = segment.readFileBounded(gpa, dir, io, file_name, max_read_bytes) catch |err| switch (err) {
            error.FileNotFound => return .{},
            error.FileTooLarge, error.UnexpectedEndOfFile, error.NotRegularFile => return error.UnreadableSummary,
            else => return err,
        };
        defer gpa.free(bytes);
        return parse(gpa, bytes);
    }

    pub fn parse(gpa: std.mem.Allocator, bytes: []const u8) !Summary {
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const probe = std.json.parseFromSliceLeaky(Probe, arena.allocator(), bytes, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return error.UnreadableSummary,
        };
        const named = probe.version orelse return error.UnreadableSummary;
        if (try isNewer(named)) return error.SummaryFormatNewer;
        const json = std.json.parseFromSliceLeaky(Json, arena.allocator(), bytes, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return error.UnreadableSummary,
        };
        if (json.version != version) return error.UnreadableSummary;
        if (json.instances.len > max_instances) return error.UnreadableSummary;

        var summary: Summary = .{
            .segments = json.segments,
            .unreadable = json.unreadable,
            .unreadable_summaries = json.unreadable_summaries,
            .totals = .{
                .events = json.events,
                .frames = json.frames,
                .dropped = json.dropped,
                .missing = json.missing,
                .torn = json.torn,
            },
        };
        errdefer summary.deinit(gpa);
        for (json.instances) |entry| {
            try summary.raiseWatermark(gpa, entry.instance, entry.evicted_through);
        }
        return summary;
    }

    pub fn loadOrFresh(gpa: std.mem.Allocator, dir: std.Io.Dir, io: std.Io) !Summary {
        return load(gpa, dir, io) catch |err| switch (err) {
            error.UnreadableSummary => Summary{ .unreadable_summaries = 1 },
            else => |e| return e,
        };
    }

    pub fn render(self: *const Summary, gpa: std.mem.Allocator) ![]u8 {
        const instances = try gpa.alloc(InstanceJson, self.instances.items.len);
        defer gpa.free(instances);
        for (self.instances.items, instances) |entry, *out| {
            out.* = .{ .instance = entry.id, .evicted_through = entry.evicted_through };
        }

        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        try std.json.Stringify.value(Json{
            .version = version,
            .segments = self.segments,
            .unreadable = self.unreadable,
            .unreadable_summaries = self.unreadable_summaries,
            .events = self.totals.events,
            .frames = self.totals.frames,
            .dropped = self.totals.dropped,
            .missing = self.totals.missing,
            .torn = self.totals.torn,
            .instances = instances,
        }, .{}, &out.writer);
        return gpa.dupe(u8, out.written());
    }

    pub fn write(self: *const Summary, gpa: std.mem.Allocator, dir: std.Io.Dir, io: std.Io) !void {
        const bytes = try self.render(gpa);
        defer gpa.free(bytes);
        if (bytes.len > reserve_bytes) return error.SummaryTooLarge;

        dir.deleteFile(io, tmp_file_name) catch |err| switch (err) {
            error.FileNotFound => {},
            else => |e| return e,
        };
        var file = try segment.createNewFile(dir, tmp_file_name, 0o600);
        var renamed = false;
        defer if (!renamed) dir.deleteFile(io, tmp_file_name) catch {};
        defer file.close(io);

        try file.writeStreamingAll(io, bytes);
        try file.sync(io);
        const removed_dir = try removeEmptyDir(dir, io);
        dir.rename(tmp_file_name, dir, file_name, io) catch |err| {
            if (removed_dir) dir.createDir(io, file_name, .default_dir) catch {};
            return err;
        };
        renamed = true;
        try segment.syncDir(dir, io);
    }
};

fn removeEmptyDir(dir: std.Io.Dir, io: std.Io) !bool {
    dir.deleteDir(io, file_name) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return false,
        else => |e| return e,
    };
    return true;
}

const Probe = struct {
    version: ?std.json.Value = null,
};

fn isNewer(named: std.json.Value) !bool {
    switch (named) {
        .integer => |n| {
            if (n < 0) return error.UnreadableSummary;
            return n > version;
        },
        .number_string => |digits| {
            if (!isDigits(digits)) return error.UnreadableSummary;
            return true;
        },
        else => return error.UnreadableSummary,
    }
}

fn isDigits(text: []const u8) bool {
    if (text.len == 0) return false;
    for (text) |c| {
        if (!std.ascii.isDigit(c)) return false;
    }
    return true;
}

const Json = struct {
    version: u16,
    segments: u64 = 0,
    unreadable: u64 = 0,
    unreadable_summaries: u64 = 0,
    events: u64 = 0,
    frames: u64 = 0,
    dropped: u64 = 0,
    missing: u64 = 0,
    torn: u64 = 0,
    instances: []const InstanceJson = &.{},
};

const InstanceJson = struct {
    instance: u64,
    evicted_through: u64,
};

pub fn countSegment(
    gpa: std.mem.Allocator,
    dir: std.Io.Dir,
    io: std.Io,
    name: []const u8,
    max_bytes: usize,
    is_open: bool,
) ?Counts {
    const bytes = segment.readFileBounded(gpa, dir, io, name, max_bytes) catch return null;
    defer gpa.free(bytes);
    if (is_open) {
        _ = format.decodeSegmentHeader(bytes) catch return .{};
    }
    return countBytes(gpa, bytes);
}

fn countBytes(gpa: std.mem.Allocator, bytes: []const u8) ?Counts {
    var res = reader.read(gpa, bytes) catch return null;
    defer res.deinit(gpa);
    if (res.version_status == .newer) return null;
    var events: u64 = 0;
    for (res.frames.items) |frame| {
        if ((frame.flags & format.flag_continues) == 0) events += 1;
    }
    return .{
        .events = events,
        .frames = res.frames.items.len,
        .dropped = res.dropped,
        .missing = res.missing,
        .torn = res.torn.items.len,
    };
}
