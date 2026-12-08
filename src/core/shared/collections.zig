const std = @import("std");

const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;

pub fn freeStringList(alloc: std.mem.Allocator, list: *std.ArrayList([]u8)) void {
    for (list.items) |item| alloc.free(item);
    list.deinit(alloc);
}

const max_index_capacity: usize = (@as(usize, 1) << @min(32, @bitSizeOf(usize) - 4)) - 1;
const index_entry_bytes: usize = @sizeOf([]const u8) + @sizeOf(u32);
const max_raw_bytes: usize = std.math.maxInt(isize);

fn growRawCapacity(cap: usize, new_cap: usize) usize {
    var better = cap;
    while (better < new_cap) {
        better = better +| (better / 2 + 8);
    }
    return better;
}

noinline fn validateGrowth(
    index_cap: usize,
    vals_cap: usize,
    elem_size: usize,
    new_cap: usize,
) Allocator.Error!void {
    if (new_cap > index_cap) {
        if (new_cap > max_index_capacity) return error.OutOfMemory;
        const grown_index = std.array_hash_map.String(void).DataList.growCapacity(new_cap);
        _ = std.math.mul(usize, grown_index, index_entry_bytes) catch return error.OutOfMemory;
    }
    if (elem_size > 0 and new_cap > vals_cap) {
        const better = growRawCapacity(vals_cap, new_cap);
        const new_bytes = std.math.mul(usize, better, elem_size) catch return error.OutOfMemory;
        if (new_bytes > max_raw_bytes) return error.OutOfMemory;
    }
}

noinline fn ensureRawCapacity(
    ptr: *?[*]u8,
    cap: *usize,
    len: usize,
    elem_size: usize,
    alignment: Alignment,
    gpa: Allocator,
    new_cap: usize,
) Allocator.Error!void {
    if (new_cap <= cap.*) return;
    if (elem_size == 0) {
        cap.* = new_cap;
        return;
    }
    const better = growRawCapacity(cap.*, new_cap);
    const old_bytes = cap.* * elem_size;
    const new_bytes = std.math.mul(usize, better, elem_size) catch return error.OutOfMemory;
    if (new_bytes > max_raw_bytes) return error.OutOfMemory;
    if (ptr.*) |old_ptr| {
        const old_slice = old_ptr[0..old_bytes];
        if (gpa.rawRemap(old_slice, alignment, new_bytes, @returnAddress())) |remapped| {
            ptr.* = remapped;
            cap.* = better;
            return;
        }
        const fresh = gpa.rawAlloc(new_bytes, alignment, @returnAddress()) orelse return error.OutOfMemory;
        const used_bytes = len * elem_size;
        if (used_bytes > 0) @memcpy(fresh[0..used_bytes], old_ptr[0..used_bytes]);
        gpa.rawFree(old_slice, alignment, @returnAddress());
        ptr.* = fresh;
        cap.* = better;
    } else {
        const fresh = gpa.rawAlloc(new_bytes, alignment, @returnAddress()) orelse return error.OutOfMemory;
        ptr.* = fresh;
        cap.* = better;
    }
}

noinline fn freeRawBuf(ptr: *?[*]u8, cap: *usize, elem_size: usize, alignment: Alignment, gpa: Allocator) void {
    if (ptr.*) |old_ptr| {
        if (elem_size > 0 and cap.* > 0) {
            gpa.rawFree(old_ptr[0 .. cap.* * elem_size], alignment, @returnAddress());
        }
    }
    ptr.* = null;
    cap.* = 0;
}

const RawList = struct {
    ptr: [*]u8,
    len: usize,
    cap: usize,
};

fn packMeta(comptime elem_size: usize, comptime alignment: Alignment) usize {
    return (elem_size << 6) | @as(usize, @backingInt(alignment));
}

fn unpackElemSize(meta: usize) usize {
    return meta >> 6;
}

fn unpackAlignment(meta: usize) Alignment {
    return @fromBackingInt(@intCast(@as(u6, @truncate(meta & 0x3f))));
}

noinline fn ensureListRaw(
    raw: *RawList,
    meta: usize,
    gpa: Allocator,
    new_cap: usize,
) Allocator.Error!void {
    if (new_cap <= raw.cap) return;
    var p: ?[*]u8 = if (raw.cap == 0) null else raw.ptr;
    try ensureRawCapacity(&p, &raw.cap, raw.len, unpackElemSize(meta), unpackAlignment(meta), gpa, new_cap);
    if (p) |q| raw.ptr = q;
}

noinline fn freeListRaw(raw: *RawList, meta: usize, gpa: Allocator) void {
    var p: ?[*]u8 = if (raw.cap == 0) null else raw.ptr;
    freeRawBuf(&p, &raw.cap, unpackElemSize(meta), unpackAlignment(meta), gpa);
    raw.len = 0;
}

noinline fn appendListRaw(
    raw: *RawList,
    meta: usize,
    gpa: Allocator,
    src: *const anyopaque,
) Allocator.Error!void {
    const next_len = std.math.add(usize, raw.len, 1) catch return error.OutOfMemory;
    if (next_len > raw.cap) {
        try ensureListRaw(raw, meta, gpa, next_len);
    }
    const elem_size = unpackElemSize(meta);
    if (elem_size > 0) {
        const off = raw.len * elem_size;
        @memcpy(raw.ptr[off .. off + elem_size], @as([*]const u8, @ptrCast(src))[0..elem_size]);
    }
    raw.len = next_len;
}

noinline fn appendSliceListRaw(
    raw: *RawList,
    meta: usize,
    gpa: Allocator,
    src: [*]const u8,
    count: usize,
) Allocator.Error!void {
    if (count == 0) return;
    const next_len = std.math.add(usize, raw.len, count) catch return error.OutOfMemory;
    if (next_len > raw.cap) {
        try ensureListRaw(raw, meta, gpa, next_len);
    }
    const elem_size = unpackElemSize(meta);
    if (elem_size > 0) {
        const off = raw.len * elem_size;
        const nbytes = count * elem_size;
        @memcpy(raw.ptr[off .. off + nbytes], src[0..nbytes]);
    }
    raw.len = next_len;
}

noinline fn toOwnedSliceListRaw(
    raw: *RawList,
    meta: usize,
    gpa: Allocator,
) Allocator.Error!?[*]u8 {
    const elem_size = unpackElemSize(meta);
    if (raw.len == 0 or elem_size == 0) {
        freeListRaw(raw, meta, gpa);
        return null;
    }
    const alignment = unpackAlignment(meta);
    const old_ptr = raw.ptr;
    const old_bytes = raw.cap * elem_size;
    const new_bytes = raw.len * elem_size;
    const old_slice = old_ptr[0..old_bytes];
    if (gpa.rawResize(old_slice, alignment, new_bytes, @returnAddress())) {
        raw.cap = 0;
        raw.len = 0;
        return old_ptr;
    }
    const fresh = gpa.rawAlloc(new_bytes, alignment, @returnAddress()) orelse return error.OutOfMemory;
    @memcpy(fresh[0..new_bytes], old_ptr[0..new_bytes]);
    gpa.rawFree(old_slice, alignment, @returnAddress());
    raw.cap = 0;
    raw.len = 0;
    return fresh;
}

noinline fn orderedRemoveRaw(
    ptr: [*]u8,
    len: *usize,
    elem_size: usize,
    index: usize,
    dst: *anyopaque,
) void {
    const old_len = len.*;
    const off = index * elem_size;
    if (elem_size > 0) {
        @memcpy(@as([*]u8, @ptrCast(dst))[0..elem_size], ptr[off .. off + elem_size]);
        const tail_bytes = (old_len - index - 1) * elem_size;
        if (tail_bytes > 0) {
            @memmove(ptr[off .. off + tail_bytes], ptr[off + elem_size .. off + elem_size + tail_bytes]);
        }
    }
    len.* = old_len - 1;
}

pub fn List(comptime T: type) type {
    return struct {
        const Self = @This();
        const is_zero_sized = @sizeOf(T) == 0;
        const elem_align: Alignment = if (is_zero_sized) .@"1" else .fromByteUnits(@alignOf(T));
        const elem_meta: usize = packMeta(@sizeOf(T), elem_align);

        fn emptySlice() []T {
            return @as([*]T, @ptrFromInt(@alignOf(T)))[0..0];
        }

        items: []T = emptySlice(),
        capacity: usize = 0,

        pub const empty: Self = .{};

        fn toRaw(self: Self) RawList {
            return .{
                .ptr = if (comptime is_zero_sized) @ptrFromInt(1) else @ptrCast(self.items.ptr),
                .len = self.items.len,
                .cap = self.capacity,
            };
        }

        fn applyRaw(self: *Self, raw: RawList) void {
            const typed: [*]T = if (comptime is_zero_sized)
                @ptrFromInt(@alignOf(T))
            else
                @ptrCast(@alignCast(raw.ptr));
            self.items = typed[0..raw.len];
            self.capacity = raw.cap;
        }

        fn zeroValue() T {
            const z: T = undefined;
            return z;
        }

        pub fn deinit(self: *Self, gpa: Allocator) void {
            if (comptime !is_zero_sized) {
                var raw = self.toRaw();
                freeListRaw(&raw, elem_meta, gpa);
            }
            self.items = emptySlice();
            self.capacity = 0;
        }

        pub fn clearRetainingCapacity(self: *Self) void {
            self.items.len = 0;
        }

        pub fn ensureTotalCapacity(self: *Self, gpa: Allocator, new_capacity: usize) Allocator.Error!void {
            if (new_capacity <= self.capacity) return;
            if (comptime is_zero_sized) {
                self.capacity = new_capacity;
                return;
            }
            var raw = self.toRaw();
            try ensureListRaw(&raw, elem_meta, gpa, new_capacity);
            self.applyRaw(raw);
        }

        pub fn ensureUnusedCapacity(self: *Self, gpa: Allocator, additional_count: usize) Allocator.Error!void {
            const total = std.math.add(usize, self.items.len, additional_count) catch return error.OutOfMemory;
            try self.ensureTotalCapacity(gpa, total);
        }

        pub fn append(self: *Self, gpa: Allocator, item: T) Allocator.Error!void {
            if (comptime is_zero_sized) {
                const next_len = std.math.add(usize, self.items.len, 1) catch return error.OutOfMemory;
                self.items.len = next_len;
                if (next_len > self.capacity) self.capacity = next_len;
                return;
            }
            var raw = self.toRaw();
            const copy = item;
            try appendListRaw(&raw, elem_meta, gpa, @ptrCast(&copy));
            self.applyRaw(raw);
        }

        pub fn appendAssumeCapacity(self: *Self, item: T) void {
            std.debug.assert(self.items.len < self.capacity);
            const idx = self.items.len;
            self.items.len = idx + 1;
            if (comptime !is_zero_sized) {
                self.items[idx] = item;
            }
        }

        pub fn appendSlice(self: *Self, gpa: Allocator, slice: []const T) Allocator.Error!void {
            if (slice.len == 0) return;
            if (comptime is_zero_sized) {
                const next_len = std.math.add(usize, self.items.len, slice.len) catch return error.OutOfMemory;
                self.items.len = next_len;
                if (next_len > self.capacity) self.capacity = next_len;
                return;
            }
            var raw = self.toRaw();
            try appendSliceListRaw(&raw, elem_meta, gpa, @ptrCast(slice.ptr), slice.len);
            self.applyRaw(raw);
        }

        pub fn toOwnedSlice(self: *Self, gpa: Allocator) Allocator.Error![]T {
            const old_len = self.items.len;
            if (comptime is_zero_sized) {
                self.items = emptySlice();
                self.capacity = 0;
                return @as([*]T, @ptrFromInt(@alignOf(T)))[0..old_len];
            }
            var raw = self.toRaw();
            const owned = try toOwnedSliceListRaw(&raw, elem_meta, gpa);
            self.items = emptySlice();
            self.capacity = 0;
            const typed: [*]T = if (owned) |p| @ptrCast(@alignCast(p)) else @ptrFromInt(@alignOf(T));
            return typed[0..old_len];
        }

        pub fn orderedRemove(self: *Self, index: usize) T {
            _ = self.items[index];
            if (comptime is_zero_sized) {
                self.items.len -= 1;
                return zeroValue();
            }
            var out: T = undefined;
            var len = self.items.len;
            orderedRemoveRaw(@ptrCast(self.items.ptr), &len, @sizeOf(T), index, @ptrCast(&out));
            self.items.len = len;
            return out;
        }

        pub fn swapRemove(self: *Self, index: usize) T {
            const val = self.items[index];
            const last = self.items.len - 1;
            if (comptime !is_zero_sized) {
                if (index != last) self.items[index] = self.items[last];
            }
            self.items.len = last;
            return val;
        }
    };
}

pub fn StringArrayMap(comptime V: type) type {
    return struct {
        const Self = @This();
        const is_zero_sized = @sizeOf(V) == 0;
        const elem_align: Alignment = if (is_zero_sized) .@"1" else .fromByteUnits(@alignOf(V));

        index: std.array_hash_map.String(void) = .empty,
        vals_ptr: if (is_zero_sized) void else ?[*]u8 = if (is_zero_sized) {} else null,
        vals_cap: if (is_zero_sized) void else usize = if (is_zero_sized) {} else 0,

        pub const empty: Self = .{};

        pub const KV = struct {
            key: []const u8,
            value: V,
        };

        pub const Entry = struct {
            key_ptr: *[]const u8,
            value_ptr: *V,
        };

        pub const GetOrPutResult = struct {
            key_ptr: *[]const u8,
            value_ptr: *V,
            found_existing: bool,
            index: usize,
        };

        pub const Iterator = struct {
            keys_slice: [][]const u8,
            vals_slice: []V,
            idx: usize = 0,

            pub fn next(it: *Iterator) ?Entry {
                if (it.idx >= it.keys_slice.len) return null;
                const i = it.idx;
                it.idx += 1;
                return .{
                    .key_ptr = &it.keys_slice[i],
                    .value_ptr = if (comptime is_zero_sized) &zero_val else &it.vals_slice[i],
                };
            }
        };

        pub const KeyIterator = struct {
            keys_slice: [][]const u8,
            idx: usize = 0,

            pub fn next(it: *KeyIterator) ?*[]const u8 {
                if (it.idx >= it.keys_slice.len) return null;
                const i = it.idx;
                it.idx += 1;
                return &it.keys_slice[i];
            }
        };

        pub const ValueIterator = struct {
            vals_slice: []V,
            idx: usize = 0,

            pub fn next(it: *ValueIterator) ?*V {
                if (it.idx >= it.vals_slice.len) return null;
                const i = it.idx;
                it.idx += 1;
                return if (comptime is_zero_sized) &zero_val else &it.vals_slice[i];
            }
        };

        var zero_val: V = undefined;

        fn valsBase(self: Self) [*]V {
            if (comptime is_zero_sized) return @ptrFromInt(@alignOf(V));
            const raw = self.vals_ptr orelse return @ptrFromInt(@alignOf(V));
            return @ptrCast(@alignCast(raw));
        }

        pub fn deinit(self: *Self, gpa: Allocator) void {
            self.index.deinit(gpa);
            if (comptime !is_zero_sized) {
                freeRawBuf(&self.vals_ptr, &self.vals_cap, @sizeOf(V), elem_align, gpa);
            }
        }

        pub fn clearRetainingCapacity(self: *Self) void {
            self.index.clearRetainingCapacity();
        }

        pub fn count(self: Self) usize {
            return self.index.count();
        }

        pub fn keys(self: Self) [][]const u8 {
            return self.index.keys();
        }

        pub fn values(self: Self) []V {
            return self.valsBase()[0..self.index.count()];
        }

        pub fn contains(self: Self, key: []const u8) bool {
            return self.index.contains(key);
        }

        pub fn get(self: Self, key: []const u8) ?V {
            const idx = self.index.getIndex(key) orelse return null;
            if (comptime is_zero_sized) return zeroValue();
            return self.valsBase()[idx];
        }

        pub fn getPtr(self: Self, key: []const u8) ?*V {
            const idx = self.index.getIndex(key) orelse return null;
            if (comptime is_zero_sized) return &zero_val;
            return &self.valsBase()[idx];
        }

        pub fn getKeyPtr(self: Self, key: []const u8) ?*[]const u8 {
            const idx = self.index.getIndex(key) orelse return null;
            return &self.index.keys()[idx];
        }

        pub fn getEntry(self: Self, key: []const u8) ?Entry {
            const idx = self.index.getIndex(key) orelse return null;
            return .{
                .key_ptr = &self.index.keys()[idx],
                .value_ptr = if (comptime is_zero_sized) &zero_val else &self.valsBase()[idx],
            };
        }

        pub fn ensureTotalCapacity(self: *Self, gpa: Allocator, new_capacity: usize) Allocator.Error!void {
            try validateGrowth(
                self.index.capacity(),
                if (comptime is_zero_sized) 0 else self.vals_cap,
                @sizeOf(V),
                new_capacity,
            );
            try self.index.ensureTotalCapacity(gpa, new_capacity);
            if (comptime !is_zero_sized) {
                try ensureRawCapacity(&self.vals_ptr, &self.vals_cap, self.index.count(), @sizeOf(V), elem_align, gpa, new_capacity);
            }
        }

        pub fn ensureUnusedCapacity(self: *Self, gpa: Allocator, additional_count: usize) Allocator.Error!void {
            const total = std.math.add(usize, self.index.count(), additional_count) catch return error.OutOfMemory;
            try self.ensureTotalCapacity(gpa, total);
        }

        pub fn getOrPut(self: *Self, gpa: Allocator, key: []const u8) Allocator.Error!GetOrPutResult {
            const old_len = self.index.count();
            const gop = try self.index.getOrPut(gpa, key);
            if (!gop.found_existing) {
                if (comptime !is_zero_sized) {
                    errdefer _ = self.index.pop();
                    try ensureRawCapacity(&self.vals_ptr, &self.vals_cap, old_len, @sizeOf(V), elem_align, gpa, old_len + 1);
                }
            }
            return .{
                .key_ptr = gop.key_ptr,
                .value_ptr = if (comptime is_zero_sized) &zero_val else &self.valsBase()[gop.index],
                .found_existing = gop.found_existing,
                .index = gop.index,
            };
        }

        pub fn getOrPutAssumeCapacity(self: *Self, key: []const u8) GetOrPutResult {
            const gop = self.index.getOrPutAssumeCapacity(key);
            return .{
                .key_ptr = gop.key_ptr,
                .value_ptr = if (comptime is_zero_sized) &zero_val else &self.valsBase()[gop.index],
                .found_existing = gop.found_existing,
                .index = gop.index,
            };
        }

        pub fn put(self: *Self, gpa: Allocator, key: []const u8, value: V) Allocator.Error!void {
            const gop = try self.getOrPut(gpa, key);
            if (comptime !is_zero_sized) gop.value_ptr.* = value;
        }

        pub fn putAssumeCapacity(self: *Self, key: []const u8, value: V) void {
            const gop = self.index.getOrPutAssumeCapacity(key);
            if (comptime !is_zero_sized) self.valsBase()[gop.index] = value;
        }

        pub fn putAssumeCapacityNoClobber(self: *Self, key: []const u8, value: V) void {
            const gop = self.index.getOrPutAssumeCapacity(key);
            std.debug.assert(!gop.found_existing);
            if (comptime !is_zero_sized) self.valsBase()[gop.index] = value;
        }

        pub fn swapRemoveAt(self: *Self, idx: usize) void {
            const last = self.index.count() - 1;
            self.index.swapRemoveAt(idx);
            if (comptime !is_zero_sized) {
                if (idx != last) {
                    self.valsBase()[idx] = self.valsBase()[last];
                }
            }
        }

        pub fn orderedRemoveAt(self: *Self, idx: usize) void {
            const len = self.index.count();
            self.index.orderedRemoveAt(idx);
            if (comptime !is_zero_sized) {
                if (idx + 1 < len) {
                    const base = self.valsBase();
                    @memmove(base[idx .. len - 1], base[idx + 1 .. len]);
                }
            }
        }

        pub fn swapRemove(self: *Self, key: []const u8) bool {
            const idx = self.index.getIndex(key) orelse return false;
            self.swapRemoveAt(idx);
            return true;
        }

        pub fn remove(self: *Self, key: []const u8) bool {
            return self.swapRemove(key);
        }

        pub fn fetchSwapRemove(self: *Self, key: []const u8) ?KV {
            const idx = self.index.getIndex(key) orelse return null;
            const removed_key = self.index.keys()[idx];
            const removed_val = if (comptime is_zero_sized) zeroValue() else self.valsBase()[idx];
            self.swapRemoveAt(idx);
            return .{ .key = removed_key, .value = removed_val };
        }

        pub fn fetchRemove(self: *Self, key: []const u8) ?KV {
            return self.fetchSwapRemove(key);
        }

        pub fn fetchOrderedRemove(self: *Self, key: []const u8) ?KV {
            const idx = self.index.getIndex(key) orelse return null;
            const removed_key = self.index.keys()[idx];
            const removed_val = if (comptime is_zero_sized) zeroValue() else self.valsBase()[idx];
            self.orderedRemoveAt(idx);
            return .{ .key = removed_key, .value = removed_val };
        }

        pub fn iterator(self: Self) Iterator {
            return .{
                .keys_slice = self.keys(),
                .vals_slice = self.values(),
            };
        }

        pub fn keyIterator(self: Self) KeyIterator {
            return .{ .keys_slice = self.keys() };
        }

        pub fn valueIterator(self: Self) ValueIterator {
            return .{ .vals_slice = self.values() };
        }

        pub fn jsonStringify(self: Self, jws: anytype) !void {
            try jws.beginObject();
            var it = self.iterator();
            while (it.next()) |entry| {
                try jws.objectField(entry.key_ptr.*);
                try jws.write(entry.value_ptr.*);
            }
            try jws.endObject();
        }

        fn zeroValue() V {
            const z: V = undefined;
            return z;
        }
    };
}
