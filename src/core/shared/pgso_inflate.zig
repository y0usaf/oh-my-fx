const std = @import("std");
const flate = std.compress.flate;

pub export fn __pgso_inflate_once(
    state_ptr: *u8,
    dst_ptr: [*]u8,
    dst_len: usize,
    src_ptr: [*]const u8,
    src_len: usize,
) callconv(.c) void {
    @branchHint(.cold);
    const state: *std.atomic.Value(u8) = @ptrCast(state_ptr);
    while (true) {
        switch (state.load(.acquire)) {
            2 => return,
            1 => std.atomic.spinLoopHint(),
            0 => {
                if (state.cmpxchgStrong(0, 1, .acquire, .acquire) != null) continue;
                inflateRaw(dst_ptr[0..dst_len], src_ptr[0..src_len]);
                state.store(2, .release);
                return;
            },
            else => @trap(),
        }
    }
}

noinline fn inflateRaw(dst: []u8, src: []const u8) void {
    @branchHint(.cold);
    var input = std.Io.Reader.fixed(src);
    var decompress = flate.Decompress.init(&input, .raw, &.{});
    var output = std.Io.Writer.fixed(dst);
    const written = decompress.reader.streamRemaining(&output) catch @trap();
    if (written != dst.len or output.end != dst.len) @trap();
}
