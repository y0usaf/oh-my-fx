const std = @import("std");
const collections = @import("../shared/collections.zig");
const types = @import("../shared/types.zig");

const Allocator = std.mem.Allocator;

pub const ContentHash = types.ContentHash;

pub const Record = struct {
    mtime_ns: i128,
    content_hash: ContentHash,
    model_view_covers_full_file: bool,
    snapshot_covers_full_file: bool,
};

pub const ReadTracker = struct {
    alloc: Allocator,
    entries: collections.StringArrayMap(Record),

    pub fn init(alloc: Allocator) ReadTracker {
        return .{
            .alloc = alloc,
            .entries = .empty,
        };
    }

    pub fn record(self: *ReadTracker, path: []const u8, value: Record) Allocator.Error!void {
        const owned_path = try self.alloc.dupe(u8, path);
        errdefer self.alloc.free(owned_path);

        const entry = try self.entries.getOrPut(self.alloc, owned_path);
        if (entry.found_existing) {
            self.alloc.free(owned_path);
        }
        entry.value_ptr.* = value;
    }

    pub fn lookup(self: *const ReadTracker, path: []const u8) ?Record {
        return self.entries.get(path);
    }

    pub fn deinit(self: *ReadTracker) void {
        var keys = self.entries.keyIterator();
        while (keys.next()) |key| self.alloc.free(key.*);
        self.entries.deinit(self.alloc);
        self.* = undefined;
    }
};

pub fn contentHash(bytes: []const u8) ContentHash {
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update(bytes);
    return hasher.finalResult();
}
