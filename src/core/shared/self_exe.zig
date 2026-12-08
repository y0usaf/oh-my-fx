const std = @import("std");
const builtin = @import("builtin");
const io_mod = @import("io.zig");
const debug_trace = @import("debug_trace.zig");

const Allocator = std.mem.Allocator;

const linux_self_exe = "/proc/self/exe";

pub fn pathForReexec(alloc: Allocator) ![]u8 {
    if (try testProductExe(alloc)) |path| return path;
    return productionPathForReexec(alloc);
}

fn productionPathForReexec(alloc: Allocator) ![]u8 {
    if (comptime builtin.target.os.tag == .linux) return alloc.dupe(u8, linux_self_exe);
    return std.process.executablePathAlloc(io_mod.getIo(), alloc);
}

pub fn pathForPeerReexec(alloc: Allocator) ![]u8 {
    if (try testProductExe(alloc)) |path| return path;
    return productionPathForPeerReexec(alloc);
}

pub fn programPath() ?[]const u8 {
    if (comptime builtin.target.os.tag == .wasi) return null;
    const io = io_mod.getIo();
    program_path.mutex.lockUncancelable(io);
    defer program_path.mutex.unlock(io);
    if (!program_path.resolved) {
        program_path.resolved = true;
        var fixed = std.heap.FixedBufferAllocator.init(&program_path.buffer);
        if (pathForPeerReexec(fixed.allocator())) |path| {
            program_path.path = path;
        } else |err| {
            debug_trace.logf("self_exe", "no path for programs reason={s}", .{@errorName(err)});
        }
    }
    return program_path.path;
}

var program_path: struct {
    mutex: std.Io.Mutex = .init,
    resolved: bool = false,
    path: ?[]const u8 = null,
    buffer: [2 * std.Io.Dir.max_path_bytes]u8 = undefined,
} = .{};

fn productionPathForPeerReexec(alloc: Allocator) ![]u8 {
    if (comptime builtin.target.os.tag == .linux) {
        const pid = std.c.getpid();
        if (std.process.executablePathAlloc(io_mod.getIo(), alloc)) |resolved| {
            defer alloc.free(resolved);
            if (onDiskPathIsExecutable(resolved)) return alloc.dupe(u8, resolved);
            debug_trace.logf(
                "self_exe",
                "peer re-exec falling back to /proc/{d}/exe on-disk={s}",
                .{ pid, resolved },
            );
        } else |err| {
            debug_trace.logf(
                "self_exe",
                "peer re-exec falling back to /proc/{d}/exe reason={s}",
                .{ pid, @errorName(err) },
            );
        }
        return alloc.print("/proc/{d}/exe", .{pid});
    }
    const path_z = try std.process.executablePathAlloc(io_mod.getIo(), alloc);
    defer alloc.free(path_z);
    return alloc.dupe(u8, path_z);
}

fn onDiskPathIsExecutable(path: []const u8) bool {
    if (!std.Io.Dir.path.isAbsolute(path)) return false;
    var file = std.Io.Dir.cwd().openFile(io_mod.getIo(), path, .{}) catch return false;
    file.close(io_mod.getIo());
    return true;
}

pub fn requireInstalledForTest() !void {
    if (comptime !builtin.is_test) return;
    const path = @import("test_paths").product_exe;
    var file = std.Io.Dir.cwd().openFile(io_mod.getIo(), path, .{}) catch |err| {
        std.debug.print("build fx first: run `zig build` (no fx binary at {s}: {s})\n", .{ path, @errorName(err) });
        return err;
    };
    file.close(io_mod.getIo());
}

fn testProductExe(alloc: Allocator) !?[]u8 {
    if (comptime !builtin.is_test) return null;
    return try io_mod.realpathAlloc(alloc, @import("test_paths").product_exe);
}
