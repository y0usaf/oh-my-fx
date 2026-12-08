const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const io_mod = @import("../shared/io.zig");
const local_time = @import("../shared/local_time.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const text_utils = @import("../shared/text_utils.zig");
const trace_report = @import("trace_report.zig");
const writeJsonStr = @import("../../acp/jsonrpc.zig").writeJsonStr;

const max_message_bytes = 512;
const masked_buf_bytes = max_message_bytes + 1;
const record_buf_bytes = 8192;
const path_max_bytes = 1024;
const not_utf8_note = "panic message is not valid UTF-8";

var fx_dir_buf: [path_max_bytes:0]u8 = undefined;
var dir_buf: [path_max_bytes:0]u8 = undefined;
var path_buf: [path_max_bytes:0]u8 = undefined;
var tmp_path_buf: [path_max_bytes:0]u8 = undefined;
var tmp_name_offset: usize = 0;
var path_len: usize = 0;
var handling: std.atomic.Value(bool) = .init(false);
var record_buf: [record_buf_bytes]u8 = undefined;

pub fn prepare(home: []const u8) void {
    path_len = 0;
    const fx_len = printPath(&fx_dir_buf, "{s}/{s}", .{
        profile_paths.rootParent(home),
        profile_paths.rootName(),
    }) orelse return;
    const dir_len = printPath(&dir_buf, "{s}/{s}", .{
        fx_dir_buf[0..fx_len],
        profile_paths.diagnostics_dir_name,
    }) orelse return;
    const dir = dir_buf[0..dir_len];
    const file_len = printPath(&path_buf, "{s}/{s}", .{ dir, profile_paths.last_crash_report_file_name }) orelse return;
    _ = printPath(&tmp_path_buf, "{s}/{s}.{d}.tmp", .{
        dir,
        profile_paths.last_crash_report_file_name,
        std.c.getpid(),
    }) orelse return;
    tmp_name_offset = dir.len + 1;
    if (computeImageRange()) |range| {
        cached_image_base.store(range.base, .monotonic);
        cached_image_extent.store(range.extent, .release);
    }
    path_len = file_len;
}

fn printPath(buf: *[path_max_bytes:0]u8, comptime fmt: []const u8, args: anytype) ?usize {
    const text = std.mem.print(buf[0 .. path_max_bytes - 1], fmt, args) catch return null;
    buf[text.len] = 0;
    return text.len;
}

pub fn noteReportSaved() void {
    handling.store(true, .seq_cst);
}

fn claimSave() bool {
    return !handling.swap(true, .seq_cst);
}

const ImageRange = struct {
    base: usize,
    extent: usize,
};

extern const __ehdr_start: u8;

var cached_image_base: std.atomic.Value(usize) = .init(0);
var cached_image_extent: std.atomic.Value(usize) = .init(0);

fn computeImageRange() ?ImageRange {
    if (comptime builtin.output_mode != .Exe) return null;
    return switch (comptime builtin.target.ofmt) {
        .macho => computeMachoImageRange(),
        .elf => computeElfImageRange(),
        else => null,
    };
}

fn computeMachoImageRange() ?ImageRange {
    const header = std.c._dyld_get_image_header(0) orelse return null;
    if (header.magic != std.macho.MH_MAGIC_64) return null;
    const base = @intFromPtr(header);
    const cmds_ptr: [*]const u8 = @ptrFromInt(base + @sizeOf(std.macho.mach_header_64));
    const total: usize = header.sizeofcmds;
    var offset: usize = 0;
    for (0..header.ncmds) |_| {
        if (offset + @sizeOf(std.macho.load_command) > total) break;
        const lc = std.mem.bytesToValue(
            std.macho.load_command,
            cmds_ptr[offset..][0..@sizeOf(std.macho.load_command)],
        );
        if (lc.cmdsize < @sizeOf(std.macho.load_command) or offset + lc.cmdsize > total) break;
        if (lc.cmd == .SEGMENT_64 and lc.cmdsize >= @sizeOf(std.macho.segment_command_64)) {
            const seg = std.mem.bytesToValue(
                std.macho.segment_command_64,
                cmds_ptr[offset..][0..@sizeOf(std.macho.segment_command_64)],
            );
            if (std.mem.eql(u8, std.mem.sliceTo(&seg.segname, 0), "__TEXT")) {
                const extent = std.math.cast(usize, seg.vmsize) orelse return null;
                if (extent == 0) return null;
                return .{ .base = base, .extent = extent };
            }
        }
        offset += lc.cmdsize;
    }
    return null;
}

fn computeElfImageRange() ?ImageRange {
    const base = @intFromPtr(&__ehdr_start);
    const base_bytes: [*]const u8 = @ptrFromInt(base);
    const ehdr = std.mem.bytesToValue(std.elf.ElfN.Ehdr, base_bytes[0..@sizeOf(std.elf.ElfN.Ehdr)]);
    if (!std.mem.eql(u8, &ehdr.ident.magic, std.elf.MAGIC)) return null;
    if (ehdr.phentsize < @sizeOf(std.elf.ElfN.Phdr) or ehdr.phnum == 0 or ehdr.phoff == 0) return null;
    const phoff = std.math.cast(usize, ehdr.phoff) orelse return null;
    const phentsize: usize = ehdr.phentsize;
    const phnum: usize = ehdr.phnum;

    var base_vaddr: ?std.elf.ElfN.Addr = null;
    for (0..phnum) |i| {
        const entry_off = std.math.add(usize, phoff, std.math.mul(usize, i, phentsize) catch return null) catch return null;
        const phdr = std.mem.bytesToValue(std.elf.ElfN.Phdr, base_bytes[entry_off..][0..@sizeOf(std.elf.ElfN.Phdr)]);
        if (phdr.type == .LOAD and phdr.offset == 0) {
            base_vaddr = phdr.vaddr;
            break;
        }
    }
    const load_vaddr = base_vaddr orelse return null;

    var max_exec_end: usize = 0;
    for (0..phnum) |i| {
        const entry_off = std.math.add(usize, phoff, std.math.mul(usize, i, phentsize) catch return null) catch return null;
        const phdr = std.mem.bytesToValue(std.elf.ElfN.Phdr, base_bytes[entry_off..][0..@sizeOf(std.elf.ElfN.Phdr)]);
        if (phdr.type != .LOAD or !phdr.flags.X) continue;
        if (phdr.vaddr < load_vaddr) continue;
        const rel_start = std.math.cast(usize, phdr.vaddr - load_vaddr) orelse return null;
        const memsz = std.math.cast(usize, phdr.memsz) orelse return null;
        const seg_end = std.math.add(usize, rel_start, memsz) catch return null;
        if (seg_end > max_exec_end) max_exec_end = seg_end;
    }
    if (max_exec_end == 0) return null;
    return .{ .base = base, .extent = max_exec_end };
}

fn imageRange() ?ImageRange {
    if (comptime builtin.output_mode != .Exe) return null;
    const extent = cached_image_extent.load(.acquire);
    if (extent == 0) return null;
    const base = cached_image_base.load(.monotonic);
    if (base == 0) return null;
    return .{ .base = base, .extent = extent };
}

fn pcOffsetFromBase(pc: ?usize, range: ?ImageRange) ?usize {
    const addr = pc orelse return null;
    const image = range orelse return null;
    if (addr < image.base) return null;
    const offset = addr - image.base;
    if (offset >= image.extent) return null;
    return offset;
}

fn saveOnceWithPcOffset(error_name: []const u8, msg: []const u8, pc_offset: ?usize) void {
    if (claimSave()) saveRecordWithPcOffset(error_name, msg, pc_offset);
}

pub fn handle(msg: []const u8, first_trace_addr: ?usize) noreturn {
    const pc = first_trace_addr orelse @returnAddress();
    saveOnceWithPcOffset("panic", msg, pcOffsetFromBase(pc, imageRange()));
    std.debug.defaultPanic(msg, first_trace_addr);
}

pub fn SimplePanic(comptime panicFn: fn ([]const u8, ?usize) noreturn) type {
    return struct {
        pub const call = panicFn;
        pub fn sentinelMismatch(expected: anytype, found: @TypeOf(expected)) noreturn {
            @branchHint(.cold);
            _ = found;
            call("sentinel mismatch", @returnAddress());
        }
        pub fn unwrapError(err: anyerror) noreturn {
            @branchHint(.cold);
            _ = &err;
            call("attempt to unwrap error", @returnAddress());
        }
        pub fn outOfBounds(index: usize, len: usize) noreturn {
            @branchHint(.cold);
            _ = index;
            _ = len;
            call("index out of bounds", @returnAddress());
        }
        pub fn startGreaterThanEnd(start: usize, end: usize) noreturn {
            @branchHint(.cold);
            _ = start;
            _ = end;
            call("start index is larger than end index", @returnAddress());
        }
        pub fn inactiveUnionField(active: anytype, accessed: @TypeOf(active)) noreturn {
            @branchHint(.cold);
            _ = accessed;
            call("access of inactive union field", @returnAddress());
        }
        pub fn sliceCastLenRemainder(src_len: usize) noreturn {
            @branchHint(.cold);
            _ = src_len;
            call("slice length does not divide exactly into destination elements", @returnAddress());
        }
        pub fn reachedUnreachable() noreturn {
            @branchHint(.cold);
            call("reached unreachable code", @returnAddress());
        }
        pub fn unwrapNull() noreturn {
            @branchHint(.cold);
            call("attempt to use null value", @returnAddress());
        }
        pub fn castToNull() noreturn {
            @branchHint(.cold);
            call("cast causes pointer to be null", @returnAddress());
        }
        pub fn incorrectAlignment() noreturn {
            @branchHint(.cold);
            call("incorrect alignment", @returnAddress());
        }
        pub fn invalidErrorCode() noreturn {
            @branchHint(.cold);
            call("invalid error code", @returnAddress());
        }
        pub fn unexpectedErrorCode(err: anyerror) noreturn {
            @branchHint(.cold);
            _ = &err;
            call("unexpected error code", @returnAddress());
        }
        pub fn integerOutOfBounds() noreturn {
            @branchHint(.cold);
            call("integer does not fit in destination type", @returnAddress());
        }
        pub fn integerOverflow() noreturn {
            @branchHint(.cold);
            call("integer overflow", @returnAddress());
        }
        pub fn shlOverflow() noreturn {
            @branchHint(.cold);
            call("left shift overflowed bits", @returnAddress());
        }
        pub fn shrOverflow() noreturn {
            @branchHint(.cold);
            call("right shift overflowed bits", @returnAddress());
        }
        pub fn divideByZero() noreturn {
            @branchHint(.cold);
            call("division by zero", @returnAddress());
        }
        pub fn exactDivisionRemainder() noreturn {
            @branchHint(.cold);
            call("exact division produced remainder", @returnAddress());
        }
        pub fn integerPartOutOfBounds() noreturn {
            @branchHint(.cold);
            call("integer part of floating point value out of bounds", @returnAddress());
        }
        pub fn corruptSwitch() noreturn {
            @branchHint(.cold);
            call("switch on corrupt value", @returnAddress());
        }
        pub fn shiftRhsTooBig() noreturn {
            @branchHint(.cold);
            call("shift amount is greater than the type size", @returnAddress());
        }
        pub fn invalidEnumValue() noreturn {
            @branchHint(.cold);
            call("invalid enum value", @returnAddress());
        }
        pub fn forLenMismatch() noreturn {
            @branchHint(.cold);
            call("for loop over objects with non-equal lengths", @returnAddress());
        }
        pub fn copyLenMismatch() noreturn {
            @branchHint(.cold);
            call("source and destination arguments have non-equal lengths", @returnAddress());
        }
        pub fn memcpyAlias() noreturn {
            @branchHint(.cold);
            call("@memcpy arguments alias", @returnAddress());
        }
        pub fn noreturnReturned() noreturn {
            @branchHint(.cold);
            call("'noreturn' function returned", @returnAddress());
        }
        pub fn loadUninstantiableType() noreturn {
            @branchHint(.cold);
            call("attempt to load uninstantiable type", @returnAddress());
        }
    };
}

pub fn handleSegfault(addr: ?usize, name: []const u8, opt_ctx: ?std.debug.CpuContextPtr) noreturn {
    const pc = contextPc(opt_ctx);
    saveOnceWithPcOffset("signal", segfaultMessageForPc(&segfault_msg_buf, addr, name, pc), pcOffsetFromBase(pc, imageRange()));
    std.debug.defaultHandleSegfault(addr, name, opt_ctx);
}

fn segfaultMessageForPc(buf: []u8, addr: ?usize, name: []const u8, pc: ?usize) []const u8 {
    return formatSegfault(buf, addr, name, pc) catch name;
}

const has_cpu_context = std.debug.CpuContextPtr != noreturn;

fn contextPc(opt_ctx: ?std.debug.CpuContextPtr) ?usize {
    if (comptime !has_cpu_context) return null;
    const ctx = opt_ctx orelse return null;
    return ctx.getPc();
}

fn formatSegfault(buf: []u8, addr: ?usize, name: []const u8, pc: ?usize) ![]const u8 {
    const base = @intFromPtr(&handleSegfault);
    if (pc) |p| {
        const forward = p >= base;
        const distance = if (forward) p - base else base - p;
        const sign: []const u8 = if (forward) "+" else "-";
        if (addr) |a| return std.mem.print(buf, "{s} at address 0x{x} (pc 0x{x}, handleSegfault{s}0x{x})", .{ name, a, p, sign, distance });
        return std.mem.print(buf, "{s} (no address available, pc 0x{x}, handleSegfault{s}0x{x})", .{ name, p, sign, distance });
    }
    if (addr) |a| return std.mem.print(buf, "{s} at address 0x{x}", .{ name, a });
    return std.mem.print(buf, "{s} (no address available)", .{name});
}

const segfault_msg_bytes = 128;
var segfault_msg_buf: [segfault_msg_bytes]u8 = undefined;

fn saveRecordWithPcOffset(error_name: []const u8, msg: []const u8, pc_offset: ?usize) void {
    if (path_len == 0) return;
    _ = std.c.mkdir(&fx_dir_buf, 0o700);
    const fx_fd = std.c.open(&fx_dir_buf, folder_open_flags);
    if (fx_fd < 0) return noteRefused(std.mem.sliceTo(&fx_dir_buf, 0));
    defer _ = std.c.close(fx_fd);
    _ = std.c.mkdirat(fx_fd, profile_paths.diagnostics_dir_name, 0o700);
    const dir_fd = std.c.openat(fx_fd, profile_paths.diagnostics_dir_name, folder_open_flags);
    if (dir_fd < 0) return noteRefused(std.mem.sliceTo(&dir_buf, 0));
    defer _ = std.c.close(dir_fd);
    const record = formatRecordWithPcOffset(
        &record_buf,
        build_options.app_version,
        build_options.git_commit,
        io_mod.milliTimestamp(),
        error_name,
        msg,
        pc_offset,
    );
    if (record.len == 0) return noteNotSaved();
    const tmp_name: [*:0]const u8 = tmp_path_buf[tmp_name_offset..].ptr;
    _ = std.c.unlinkat(dir_fd, tmp_name, 0);
    const fd = std.c.openat(dir_fd, tmp_name, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .NOFOLLOW = true, .NONBLOCK = true }, @as(c_uint, 0o600));
    if (fd < 0) return noteNotSaved();
    const written = writeAll(fd, record);
    if (written) _ = std.c.fsync(fd);
    _ = std.c.close(fd);
    if (!written or std.c.renameat(dir_fd, tmp_name, dir_fd, profile_paths.last_crash_report_file_name) != 0) {
        _ = std.c.unlinkat(dir_fd, tmp_name, 0);
        return noteNotSaved();
    }
    writeNotice("fx: crash report saved to ", std.mem.sliceTo(&path_buf, 0), "\n");
}

const folder_open_flags: std.c.O = .{ .DIRECTORY = true, .NOFOLLOW = true };

fn noteRefused(path: []const u8) void {
    writeNotice("fx: crash report not saved: ", path, " could not be opened as a folder.\n");
}

fn noteNotSaved() void {
    _ = writeAll(2, "fx: crash report not saved\n");
}

const notice_bytes = path_max_bytes + 96;
var notice_buf: [notice_bytes]u8 = undefined;

fn noticeText(buf: []u8, prefix: []const u8, path: []const u8, suffix: []const u8) ?[]const u8 {
    const len = prefix.len + path.len + suffix.len;
    if (len > buf.len) return null;
    @memcpy(buf[0..prefix.len], prefix);
    @memcpy(buf[prefix.len..][0..path.len], path);
    @memcpy(buf[prefix.len + path.len ..][0..suffix.len], suffix);
    return buf[0..len];
}

fn writeNotice(prefix: []const u8, path: []const u8, suffix: []const u8) void {
    const line = noticeText(&notice_buf, prefix, path, suffix) orelse return;
    _ = writeAll(2, line);
}

fn writeAll(fd: c_int, bytes: []const u8) bool {
    var written: usize = 0;
    while (written < bytes.len) {
        const n = std.c.write(fd, bytes[written..].ptr, bytes.len - written);
        if (n <= 0) return false;
        written += @intCast(n);
    }
    return true;
}

pub fn formatRecord(buf: []u8, fx_version: []const u8, git_commit: []const u8, now_ms: i64, error_name: []const u8, msg: []const u8) []const u8 {
    return formatRecordWithPcOffset(buf, fx_version, git_commit, now_ms, error_name, msg, null);
}

pub fn formatRecordWithPcOffset(buf: []u8, fx_version: []const u8, git_commit: []const u8, now_ms: i64, error_name: []const u8, msg: []const u8, pc_offset: ?usize) []const u8 {
    var writer: std.Io.Writer = .fixed(buf);
    writeLines(&writer, fx_version, git_commit, now_ms, error_name, msg, pc_offset) catch return buf[0..0];
    return writer.buffered();
}

fn writeLines(w: *std.Io.Writer, fx_version: []const u8, git_commit: []const u8, now_ms: i64, error_name: []const u8, msg: []const u8, pc_offset: ?usize) !void {
    var utc_buf: [40]u8 = undefined;
    const utc: ?[]const u8 = if (now_ms > 0 and now_ms <= local_time.max_timestamp_ms)
        try trace_report.formatUtc(&utc_buf, now_ms)
    else
        null;

    try w.writeAll("{\"type\":\"fx_trace\",\"format_version\":");
    try w.print("{d}", .{trace_report.format_version});
    try w.writeAll(",\"fx_version\":");
    try writeJsonStr(fx_version, w);
    try w.writeAll(",\"git_commit\":");
    try writeJsonStr(git_commit, w);
    try w.writeAll(",\"update_channel\":");
    try writeJsonStr(build_options.update_channel, w);
    if (utc) |text| try writeTime(w, "written_at", text, now_ms);
    try w.writeAll(",\"notice\":");
    try writeJsonStr(trace_report.notice_text, w);
    try w.writeAll("}\n");

    try w.writeAll("{\"type\":\"fatal_error\",\"error\":");
    try writeJsonStr(error_name, w);
    try w.writeAll(",\"message\":");
    var masked_buf: [masked_buf_bytes]u8 = undefined;
    try writeJsonStr(keptMessage(text_utils.maskSecretsInto(&masked_buf, msg)), w);
    if (pc_offset) |offset| try w.print(",\"pc_offset\":\"0x{x}\"", .{offset});
    if (utc) |text| try writeTime(w, "at", text, now_ms);
    try w.writeAll("}\n");
}

fn writeTime(w: *std.Io.Writer, name: []const u8, utc: []const u8, now_ms: i64) !void {
    try w.print(",\"{s}\":", .{name});
    try writeJsonStr(utc, w);
    try w.print(",\"{s}_ms\":{d}", .{ name, now_ms });
}

fn keptMessage(masked: []const u8) []const u8 {
    const kept = text_utils.utf8PrefixByBytes(masked, max_message_bytes);
    if (!std.unicode.utf8ValidateSlice(kept)) return not_utf8_note;
    return kept;
}
