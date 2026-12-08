const std = @import("std");

pub fn lessThanBytes(_: void, lhs: []const u8, rhs: []const u8) bool {
    return std.mem.lessThan(u8, lhs, rhs);
}

pub fn lessThanOwnedBytes(_: void, lhs: []u8, rhs: []u8) bool {
    return std.mem.lessThan(u8, lhs, rhs);
}

pub fn sort(
    comptime T: type,
    items: []T,
    context: anytype,
    comptime lessThanFn: fn (@TypeOf(context), lhs: T, rhs: T) bool,
) void {
    if (@sizeOf(T) == 0) return;
    if (items.len < 2) return;
    const Ctx = @TypeOf(context);
    const thunks = struct {
        fn userCtx(user_ctx: *const anyopaque) Ctx {
            if (comptime @sizeOf(Ctx) == 0) return zeroBitValue(Ctx);
            return @as(*const Ctx, @ptrCast(@alignCast(user_ctx))).*;
        }

        fn less(user_ctx: *const anyopaque, lhs: *const anyopaque, rhs: *const anyopaque) bool {
            const lhs_elem: *const T = @ptrCast(@alignCast(lhs));
            const rhs_elem: *const T = @ptrCast(@alignCast(rhs));
            return lessThanFn(userCtx(user_ctx), lhs_elem.*, rhs_elem.*);
        }
    };
    const view = ErasedView{
        .base = @ptrCast(items.ptr),
        .elem_size = @sizeOf(T),
        .user_ctx = if (comptime @sizeOf(Ctx) == 0) @ptrCast(&zero_bit_sentinel) else @ptrCast(&context),
        .less = thunks.less,
    };
    sortView(items.len, &view, @alignOf(T) <= buffer_align);
}

const zero_bit_sentinel: u8 = 0;

fn zeroBitValue(comptime Ctx: type) Ctx {
    comptime std.debug.assert(@sizeOf(Ctx) == 0);
    if (Ctx == void) return;
    return std.mem.zeroes(Ctx);
}

const run_length = 16;
const buffer_bytes = 8192;
const buffer_align = 16;

const LessFn = *const fn (user_ctx: *const anyopaque, lhs: *const anyopaque, rhs: *const anyopaque) bool;

const ErasedView = struct {
    base: [*]u8,
    elem_size: usize,
    user_ctx: *const anyopaque,
    less: LessFn,

    fn at(view: *const ErasedView, index: usize) [*]u8 {
        return view.base + index * view.elem_size;
    }

    fn lessThan(view: *const ErasedView, a: usize, b: usize) bool {
        return view.lessPtr(view.at(a), view.at(b));
    }

    fn lessPtr(view: *const ErasedView, lhs: [*]const u8, rhs: [*]const u8) bool {
        return view.less(view.user_ctx, @ptrCast(lhs), @ptrCast(rhs));
    }

    fn swapPtrs(view: *const ErasedView, lhs: [*]u8, rhs: [*]u8) void {
        var tmp: [64]u8 = undefined;
        var offset: usize = 0;
        while (offset < view.elem_size) {
            const n = @min(tmp.len, view.elem_size - offset);
            @memcpy(tmp[0..n], lhs[offset..][0..n]);
            @memcpy(lhs[offset..][0..n], rhs[offset..][0..n]);
            @memcpy(rhs[offset..][0..n], tmp[0..n]);
            offset += n;
        }
    }

    fn swap(view: *const ErasedView, a: usize, b: usize) void {
        view.swapPtrs(view.at(a), view.at(b));
    }
};

fn insertionSort(view: *const ErasedView, base: [*]u8, len: usize, scratch: ?[]u8) void {
    const size = view.elem_size;
    if (scratch) |buf| {
        if (size <= buf.len) {
            const item_buf = buf[0..size];
            var i: usize = 1;
            while (i < len) : (i += 1) {
                @memcpy(item_buf, (base + i * size)[0..size]);
                var j = i;
                while (j > 0 and view.lessPtr(item_buf.ptr, base + (j - 1) * size)) : (j -= 1) {
                    @memcpy((base + j * size)[0..size], (base + (j - 1) * size)[0..size]);
                }
                if (j != i) @memcpy((base + j * size)[0..size], item_buf);
            }
            return;
        }
    }
    var i: usize = 1;
    while (i < len) : (i += 1) {
        var j = i;
        while (j > 0 and view.lessPtr(base + j * size, base + (j - 1) * size)) : (j -= 1) {
            view.swapPtrs(base + j * size, base + (j - 1) * size);
        }
    }
}

fn mergeFromLeft(view: *const ErasedView, a: usize, m: usize, b: usize, buf: [*]u8) void {
    const size = view.elem_size;
    const left_len = m - a;
    @memcpy(buf[0 .. left_len * size], view.at(a)[0 .. left_len * size]);
    var left: usize = 0;
    var right = m;
    var out = a;
    while (left < left_len and right < b) : (out += 1) {
        const right_ptr = view.at(right);
        const left_ptr = buf + left * size;
        if (view.lessPtr(right_ptr, left_ptr)) {
            @memcpy(view.at(out)[0..size], right_ptr[0..size]);
            right += 1;
        } else {
            @memcpy(view.at(out)[0..size], left_ptr[0..size]);
            left += 1;
        }
    }
    if (left < left_len) {
        @memcpy(view.at(out)[0 .. (left_len - left) * size], (buf + left * size)[0 .. (left_len - left) * size]);
    }
}

fn mergePass(view: *const ErasedView, source: [*]u8, dest: [*]u8, len: usize, width: usize) void {
    const size = view.elem_size;
    var start: usize = 0;
    while (start < len) : (start += 2 * width) {
        const m = @min(start + width, len);
        const b = @min(start + 2 * width, len);
        var left = start;
        var right = m;
        var out = start;
        while (left < m and right < b) : (out += 1) {
            const right_ptr = source + right * size;
            const left_ptr = source + left * size;
            if (view.lessPtr(right_ptr, left_ptr)) {
                @memcpy((dest + out * size)[0..size], right_ptr[0..size]);
                right += 1;
            } else {
                @memcpy((dest + out * size)[0..size], left_ptr[0..size]);
                left += 1;
            }
        }
        if (left < m) {
            const rem = (m - left) * size;
            @memcpy((dest + out * size)[0..rem], (source + left * size)[0..rem]);
            out += m - left;
        }
        if (right < b) {
            const rem = (b - right) * size;
            @memcpy((dest + out * size)[0..rem], (source + right * size)[0..rem]);
        }
    }
}

fn sortView(len: usize, view: *const ErasedView, buffer_fits_alignment: bool) void {
    if (len <= run_length) {
        var small_buf: [256]u8 align(buffer_align) = undefined;
        const scratch: ?[]u8 = if (buffer_fits_alignment and view.elem_size <= small_buf.len) &small_buf else null;
        return insertionSort(view, view.base, len, scratch);
    }
    var storage: [buffer_bytes]u8 align(buffer_align) = undefined;
    const buffer: ?[]u8 = if (buffer_fits_alignment and view.elem_size <= buffer_bytes) &storage else null;
    var lo: usize = 0;
    while (lo < len) : (lo += run_length) {
        insertionSort(view, view.at(lo), @min(run_length, len - lo), buffer);
    }
    var width: usize = run_length;
    if (buffer) |buf| {
        const bytes = len * view.elem_size;
        if (bytes <= buf.len) {
            var source = view.base;
            var dest = buf.ptr;
            while (width < len) : (width *= 2) {
                mergePass(view, source, dest, len, width);
                std.mem.swap([*]u8, &source, &dest);
            }
            if (source != view.base) @memcpy(view.base[0..bytes], source[0..bytes]);
            return;
        }
    }
    while (width < len) : (width *= 2) {
        var start: usize = 0;
        while (start + width < len) : (start += 2 * width) {
            merge(view, start, start + width, @min(start + 2 * width, len), buffer);
        }
    }
}

fn merge(view: *const ErasedView, a: usize, m: usize, b: usize, buffer: ?[]u8) void {
    if (!view.lessThan(m, m - 1)) return;
    const size = view.elem_size;
    if (buffer) |buf| {
        if ((m - a) * size <= buf.len) return mergeFromLeft(view, a, m, b, buf.ptr);
    }
    symMerge(view, a, m, b, buffer);
}

fn symMerge(view: *const ErasedView, a: usize, m: usize, b: usize, buffer: ?[]u8) void {
    std.debug.assert(a < m and m < b);
    if (m - a == 1) {
        var lo = m;
        var hi = b;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (view.lessThan(mid, a)) lo = mid + 1 else hi = mid;
        }
        rotate(view, a, a + 1, lo, buffer);
        return;
    }
    if (b - m == 1) {
        var lo = a;
        var hi = m;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (view.lessThan(m, mid)) hi = mid else lo = mid + 1;
        }
        rotate(view, lo, m, b, buffer);
        return;
    }
    const mid = a + (b - a) / 2;
    const n = mid + m;
    var start: usize = undefined;
    var r: usize = undefined;
    if (m > mid) {
        start = n - b;
        r = mid;
    } else {
        start = a;
        r = m;
    }
    const p = n - 1;
    while (start < r) {
        const c = start + (r - start) / 2;
        if (!view.lessThan(p - c, c)) start = c + 1 else r = c;
    }
    const end = n - start;
    if (start < m and m < end) rotate(view, start, m, end, buffer);
    if (a < start and start < mid) merge(view, a, start, mid, buffer);
    if (mid < end and end < b) merge(view, mid, end, b, buffer);
}

fn rotate(view: *const ErasedView, a: usize, m: usize, b: usize, buffer: ?[]u8) void {
    if (a == m or m == b) return;
    const size = view.elem_size;
    const left_bytes = (m - a) * size;
    const right_bytes = (b - m) * size;
    if (buffer) |buf| {
        if (left_bytes <= buf.len) {
            @memcpy(buf[0..left_bytes], view.at(a)[0..left_bytes]);
            @memmove(view.at(a)[0..right_bytes], view.at(m)[0..right_bytes]);
            @memcpy((view.at(a) + right_bytes)[0..left_bytes], buf[0..left_bytes]);
            return;
        }
        if (right_bytes <= buf.len) {
            @memcpy(buf[0..right_bytes], view.at(m)[0..right_bytes]);
            @memmove((view.at(a) + right_bytes)[0..left_bytes], view.at(a)[0..left_bytes]);
            @memcpy(view.at(a)[0..right_bytes], buf[0..right_bytes]);
            return;
        }
    }
    var i = m - a;
    var j = b - m;
    while (i != j) {
        if (i > j) {
            swapRange(view, m - i, m, j, buffer);
            i -= j;
        } else {
            swapRange(view, m - i, m + j - i, i, buffer);
            j -= i;
        }
    }
    swapRange(view, m - i, m, i, buffer);
}

fn swapRange(view: *const ErasedView, a: usize, b: usize, n: usize, buffer: ?[]u8) void {
    const buf = buffer orelse {
        for (0..n) |i| view.swap(a + i, b + i);
        return;
    };
    const bytes = n * view.elem_size;
    const lhs = view.at(a);
    const rhs = view.at(b);
    var offset: usize = 0;
    while (offset < bytes) {
        const chunk = @min(buf.len, bytes - offset);
        @memcpy(buf[0..chunk], lhs[offset..][0..chunk]);
        @memcpy(lhs[offset..][0..chunk], rhs[offset..][0..chunk]);
        @memcpy(rhs[offset..][0..chunk], buf[0..chunk]);
        offset += chunk;
    }
}

const testing = std.testing;

const TestElem = struct { key: u16, seq: u16 };

fn testElemKeyLess(_: void, lhs: TestElem, rhs: TestElem) bool {
    return lhs.key < rhs.key;
}

fn expectMatchesStd(alloc: std.mem.Allocator, items: []const TestElem) !void {
    const expected = try alloc.dupe(TestElem, items);
    defer alloc.free(expected);
    const actual = try alloc.dupe(TestElem, items);
    defer alloc.free(actual);
    std.mem.sort(TestElem, expected, {}, testElemKeyLess);
    sort(TestElem, actual, {}, testElemKeyLess);
    try testing.expectEqualSlices(TestElem, expected, actual);
}

fn permuteAndCheck(alloc: std.mem.Allocator, items: []TestElem, k: usize) !void {
    if (k <= 1) {
        try expectMatchesStd(alloc, items);
        return;
    }
    for (0..k) |i| {
        try permuteAndCheck(alloc, items, k - 1);
        if (k % 2 == 0) {
            std.mem.swap(TestElem, &items[i], &items[k - 1]);
        } else {
            std.mem.swap(TestElem, &items[0], &items[k - 1]);
        }
    }
}
