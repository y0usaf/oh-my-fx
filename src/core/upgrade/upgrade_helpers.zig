const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const builtin = @import("builtin");
const io_mod = @import("../shared/io.zig");
const process_group = @import("../shared/process_group.zig");
const tls_roots = @import("../shared/tls_roots.zig");
const net_proxy = @import("../shared/net_proxy.zig");
const testing_listener = @import("../shared/testing_listener.zig");
const update_target = @import("update_target.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;

const recv_timeout_sec: i64 = 30;
const checksum_max_bytes: usize = 4096;

const Channel = update_target.Channel;
const Target = update_target.Target;

const idle_timeout_ms: i64 = recv_timeout_sec * std.time.ms_per_s;

const IdleWatch = struct {
    slot: ?*TransferInterrupt = null,
    last_ms: std.atomic.Value(i64) = .init(0),
    idle_ms: i64 = idle_timeout_ms,
    stopped: std.atomic.Value(bool) = .init(false),
    fired: std.atomic.Value(bool) = .init(false),
    future: ?std.Io.Future(@typeInfo(@TypeOf(run)).@"fn".return_type.?) = null,

    const check_ms: u32 = 200;

    fn start(w: *IdleWatch, slot: ?*TransferInterrupt, idle: i64) void {
        const held = slot orelse return;
        w.* = .{ .slot = held, .idle_ms = idle, .last_ms = .init(io_mod.awakeMilliTimestamp()) };
        w.future = io_mod.getIo().concurrent(run, .{w}) catch null;
    }

    fn touch(w: *IdleWatch) void {
        if (w.slot == null) return;
        w.last_ms.store(io_mod.awakeMilliTimestamp(), .release);
    }

    fn stop(w: *IdleWatch) void {
        w.stopped.store(true, .release);
        if (w.future) |*f| f.cancel(io_mod.getIo()) catch {};
        w.future = null;
    }

    fn run(w: *IdleWatch) std.Io.Cancelable!void {
        const io = io_mod.getIo();
        while (!w.stopped.load(.acquire)) {
            try io.sleep(.{ .nanoseconds = @as(i96, check_ms) * std.time.ns_per_ms }, .awake);
            if (w.stopped.load(.acquire)) return;
            if (io_mod.awakeMilliTimestamp() - w.last_ms.load(.monotonic) < w.idle_ms) continue;
            const slot = w.slot orelse return;
            if (!slot.interruptMarking(&w.fired, &w.last_ms, w.idle_ms)) continue;
            return;
        }
    }
};

pub const cdn_base = "https://github.com/y0usaf/oh-my-fx/releases";

pub fn resolveCdnBase() []const u8 {
    if (io_mod.getenv("FX_TEST_UPGRADE_BASE_URL")) |url| {
        if (isLoopbackE2eUpgradeBase(url)) return url;
    }
    return cdn_base;
}

fn isLoopbackE2eUpgradeBase(url: []const u8) bool {
    const uri = std.Uri.parse(url) catch return false;
    if (!std.ascii.eqlIgnoreCase(uri.scheme, "http") or
        uri.user != null or
        uri.password != null or
        uri.port == null or
        !uri.path.isEmpty() or
        uri.query != null or
        uri.fragment != null)
    {
        return false;
    }

    const host_component = uri.host orelse return false;
    var host_buf: [std.Io.net.HostName.max_len]u8 = undefined;
    const host = host_component.toRaw(&host_buf) catch return false;
    return std.mem.eql(u8, host, "127.0.0.1");
}

pub const platform = platformFromTarget() orelse
    @compileError("unsupported platform for auto-upgrade (requires macOS or Linux, x86_64 or aarch64)");

fn platformFromTarget() ?[]const u8 {
    const os: ?[]const u8 = switch (builtin.target.os.tag) {
        .macos => "macos",
        .linux => "linux",
        else => null,
    };
    const arch: ?[]const u8 = switch (builtin.target.cpu.arch) {
        .x86_64 => "x86_64",
        .aarch64 => "aarch64",
        else => null,
    };
    if (os) |o| {
        if (arch) |a| {
            return o ++ "-" ++ a;
        }
    }
    return null;
}

pub fn fetchTarget(alloc: Allocator, channel: Channel, base_url: []const u8, control: TransferControl) !Target {
    return switch (channel) {
        .stable => blk: {
            const latest = try fetchLatestVersion(alloc, base_url, control);
            defer alloc.free(latest);
            break :blk Target.initStable(alloc, latest) catch return error.FetchFailed;
        },
        .dev => blk: {
            var client = net_proxy.newClient(alloc);
            defer client.deinit();
            const url = if (isLoopbackE2eUpgradeBase(base_url))
                try fmt_rt.allocPrint(alloc, "{s}/dev.json", .{base_url})
            else
                try fmt_rt.allocPrint(alloc, "{s}/download/dev/dev.json", .{base_url});
            defer alloc.free(url);
            const manifest = try fetchTextBounded(
                &client,
                alloc,
                url,
                update_target.max_manifest_bytes,
                control,
            );
            defer alloc.free(manifest);
            break :blk Target.parseDevManifest(alloc, manifest) catch return error.FetchFailed;
        },
    };
}

fn fetchLatestVersion(alloc: Allocator, base_url: []const u8, control: TransferControl) ![]u8 {
    var client = net_proxy.newClient(alloc);
    defer client.deinit();
    const url = if (isLoopbackE2eUpgradeBase(base_url))
        try fmt_rt.allocPrint(alloc, "{s}/latest.txt", .{base_url})
    else
        try fmt_rt.allocPrint(alloc, "{s}/latest/download/latest.txt", .{base_url});
    defer alloc.free(url);

    const raw = try fetchTextBounded(
        &client,
        alloc,
        url,
        update_target.max_latest_version_bytes,
        control,
    );
    return trimOwnedVersion(alloc, raw);
}

fn trimOwnedVersion(alloc: Allocator, raw: []u8) ![]u8 {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == raw.len) return raw;

    defer alloc.free(raw);
    return alloc.dupe(u8, trimmed);
}

pub fn artifactUrl(alloc: Allocator, base_url: []const u8, target: Target, suffix: []const u8) ![]u8 {
    if (isLoopbackE2eUpgradeBase(base_url)) {
        return fmt_rt.allocPrint(alloc, "{s}/{s}/fx-{s}.tar.gz{s}", .{ base_url, target.artifactRef(), platform, suffix });
    }
    var owned_tag: ?[]u8 = null;
    defer if (owned_tag) |tag| alloc.free(tag);

    const release_tag = switch (target) {
        .stable => |stable| if (std.mem.startsWith(u8, stable.artifact_ref, "omyfx-v"))
            stable.artifact_ref
        else blk: {
            const formatted = try fmt_rt.allocPrint(alloc, "omyfx-v{s}", .{stable.version});
            owned_tag = formatted;
            break :blk formatted;
        },
        .dev => |dev| dev.artifact_ref,
    };

    return fmt_rt.allocPrint(alloc, "{s}/download/{s}/fx-{s}.tar.gz{s}", .{ base_url, release_tag, platform, suffix });
}

pub fn cancelRequested(cancel: ?*const std.atomic.Value(bool)) bool {
    return if (cancel) |flag| flag.load(.acquire) else false;
}

pub const TransferInterrupt = struct {
    mutex: std.Io.Mutex = .init,
    handle: ?std.Io.net.Socket.Handle = null,

    fn publish(self: *TransferInterrupt, handle: std.Io.net.Socket.Handle) void {
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        defer self.mutex.unlock(zio);
        self.handle = handle;
    }

    fn clear(self: *TransferInterrupt) void {
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        defer self.mutex.unlock(zio);
        self.handle = null;
    }

    pub fn interrupt(self: *TransferInterrupt) bool {
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        defer self.mutex.unlock(zio);
        const handle = self.handle orelse return false;
        zio.vtable.netShutdown(zio.userdata, handle, .both) catch {};
        return true;
    }

    fn interruptMarking(self: *TransferInterrupt, fired: *std.atomic.Value(bool), last_ms: *std.atomic.Value(i64), idle_ms: i64) bool {
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        defer self.mutex.unlock(zio);
        const handle = self.handle orelse return false;
        if (io_mod.awakeMilliTimestamp() - last_ms.load(.acquire) < idle_ms) return false;
        fired.store(true, .release);
        zio.vtable.netShutdown(zio.userdata, handle, .both) catch {};
        return true;
    }
};

pub const TransferControl = struct {
    cancel: ?*const std.atomic.Value(bool) = null,
    interrupt: ?*TransferInterrupt = null,
};

fn controlCancelled(control: TransferControl) bool {
    return cancelRequested(control.cancel);
}

const Stop = enum { none, cancelled, stalled };

fn stopReason(control: TransferControl, idle_fired: bool) Stop {
    if (controlCancelled(control)) return .cancelled;
    if (idle_fired) return .stalled;
    return .none;
}

fn publishConnection(
    control: TransferControl,
    req: *std.http.Client.Request,
) void {
    const slot = control.interrupt orelse return;
    const conn = req.connection orelse return;
    slot.publish(conn.stream_writer.stream.socket.handle);
}

fn clearConnection(control: TransferControl) void {
    const slot = control.interrupt orelse return;
    slot.clear();
}

const InterruptedReadServer = struct {
    server: std.Io.net.Server = undefined,
    slot: TransferInterrupt = .{},
    serving: testing_listener.ServerThread = .{},
    published: std.atomic.Value(bool) = .init(false),
    woke_ms: std.atomic.Value(i64) = .init(0),
    woke: std.Io.Event = .unset,

    fn start(self: *InterruptedReadServer) !void {
        const zio = io_mod.getIo();
        const addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
        self.server = try addr.listen(zio, .{});
        errdefer self.server.deinit(zio);
        self.serving.thread = try std.Thread.spawn(.{}, run, .{self});
    }

    fn stop(self: *InterruptedReadServer, limit_ms: u32) !void {
        try self.serving.stop(&self.server, limit_ms);
    }

    fn deinit(self: *InterruptedReadServer) void {
        self.stop(5_000) catch {};
        self.server.deinit(io_mod.getIo());
    }

    fn connect(self: *InterruptedReadServer) !std.Io.net.Stream {
        return self.server.socket.address.connect(io_mod.getIo(), .{ .mode = .stream });
    }

    fn run(self: *InterruptedReadServer) void {
        defer self.serving.done.store(true, .seq_cst);
        const z = io_mod.getIo();
        const conn = (self.serving.accept(&self.server, z) catch return) orelse return;
        defer self.serving.close(z, conn);
        self.slot.publish(conn.socket.handle);
        defer self.slot.clear();
        self.published.store(true, .seq_cst);
        var buf: [16]u8 = undefined;
        var stream_reader = conn.reader(z, &buf);
        _ = stream_reader.interface.takeByte() catch {};
        self.woke_ms.store(io_mod.milliTimestamp(), .release);
        self.woke.set(z);
    }
};

fn bodyCutShort(content_length: ?u64, chunked: bool, received: u64) bool {
    if (chunked) return false;
    const expected = content_length orelse return false;
    return received < expected;
}

const any_encoding: @FieldType(std.http.Client.Request, "accept_encoding") = @splat(true);

fn fetchTextBounded(
    client: *std.http.Client,
    alloc: Allocator,
    url: []const u8,
    max_bytes: usize,
    control: TransferControl,
) ![]u8 {
    return fetchTextWithin(client, alloc, url, max_bytes, control, idle_timeout_ms);
}

fn fetchTextWithin(
    client: *std.http.Client,
    alloc: Allocator,
    url: []const u8,
    max_bytes: usize,
    control: TransferControl,
    idle_ms: i64,
) ![]u8 {
    var local_interrupt: TransferInterrupt = .{};
    const active: TransferControl = .{
        .cancel = control.cancel,
        .interrupt = control.interrupt orelse &local_interrupt,
    };
    var watch: IdleWatch = .{};
    watch.start(active.interrupt, idle_ms);
    defer watch.stop();
    var location_buf: [redirect_location_bytes]u8 = undefined;
    var req: std.http.Client.Request = undefined;
    var response = getFollowingRedirects(client, url, &location_buf, active, &watch, &req) catch |err| return switch (err) {
        error.Failed => error.FetchFailed,
        else => |e| e,
    };
    defer req.deinit();
    defer clearConnection(active);
    if (response.head.status != .ok) return error.FetchFailed;
    if (response.head.content_length) |content_length| {
        if (content_length > max_bytes) return error.FetchFailed;
    }

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();

    var transfer_buf: [4096]u8 = undefined;
    const body_reader = response.reader(&transfer_buf);
    var chunk: [1024]u8 = undefined;
    while (true) {
        if (controlCancelled(active)) return error.Cancelled;
        var bufs = [_][]u8{&chunk};
        const n = body_reader.readVec(&bufs) catch |err| switch (err) {
            error.EndOfStream => break,
            error.ReadFailed => {
                if (controlCancelled(active)) return error.Cancelled;
                return error.FetchFailed;
            },
        };
        switch (stopReason(active, watch.fired.load(.acquire))) {
            .none => {},
            .cancelled => return error.Cancelled,
            .stalled => return error.FetchFailed,
        }
        if (n == 0) continue;
        watch.touch();
        if (n > max_bytes -| out.writer.buffered().len) return error.FetchFailed;
        out.writer.writeAll(chunk[0..n]) catch return error.FetchFailed;
    }
    switch (stopReason(active, watch.fired.load(.acquire))) {
        .none => {},
        .cancelled => return error.Cancelled,
        .stalled => return error.FetchFailed,
    }
    const chunked = response.head.transfer_encoding != .none;
    if (bodyCutShort(response.head.content_length, chunked, out.writer.buffered().len)) return error.FetchFailed;
    return out.toOwnedSlice() catch return error.OutOfMemory;
}

pub const DownloadProgress = struct {
    ctx: *anyopaque,
    start: *const fn (*anyopaque, ?u64) void,
    update: *const fn (*anyopaque, u64, ?u64) void,
};

const upgrade_request_options: std.http.Client.RequestOptions = .{
    .headers = .{ .accept_encoding = .{ .override = "identity" } },
    .keep_alive = false,
    .redirect_behavior = .unhandled,
};

const max_upgrade_redirects = 3;

const redirect_location_bytes = 8192;

const GetError = error{ Failed, Cancelled, SslCertFileUnusable };

fn openFailure(err: anyerror) GetError {
    return if (err == error.Canceled) error.Cancelled else error.Failed;
}

fn isRedirect(status: std.http.Status) bool {
    return switch (status) {
        .moved_permanently, .found, .see_other, .temporary_redirect, .permanent_redirect => true,
        else => false,
    };
}

fn getFollowingRedirects(
    client: *std.http.Client,
    url: []const u8,
    location_buf: []u8,
    control: TransferControl,
    watch: *IdleWatch,
    req: *std.http.Client.Request,
) GetError!std.http.Client.Response {
    var uri = std.Uri.parse(url) catch return error.Failed;
    var unused = location_buf;
    var redirects: usize = 0;
    while (true) {
        if (controlCancelled(control)) return error.Cancelled;
        tls_roots.prepareClient(client, uri) catch |err| return switch (err) {
            error.Canceled => error.Cancelled,
            error.SslCertFileUnusable => error.SslCertFileUnusable,
            else => error.Failed,
        };
        req.* = net_proxy.open(client, .GET, uri, upgrade_request_options) catch |err| {
            if (controlCancelled(control)) return error.Cancelled;
            return openFailure(err);
        };
        req.accept_encoding = any_encoding;
        watch.touch();
        publishConnection(control, req);
        if (controlCancelled(control)) {
            abandon(control, req);
            return error.Cancelled;
        }
        const response = sendAndReceiveHead(req) catch {
            abandon(control, req);
            if (controlCancelled(control)) return error.Cancelled;
            return error.Failed;
        };
        if (!isRedirect(response.head.status) or redirects == max_upgrade_redirects) {
            if (response.head.content_encoding != .identity) {
                abandon(control, req);
                return error.Failed;
            }
            return response;
        }
        const location = response.head.location orelse return response;
        const copied = location.len <= unused.len;
        if (copied) @memcpy(unused[0..location.len], location);
        clearConnection(control);
        req.deinit();
        if (!copied) return error.Failed;
        uri = uri.resolveInPlace(location.len, &unused) catch return error.Failed;
        redirects += 1;
    }
}

fn abandon(control: TransferControl, req: *std.http.Client.Request) void {
    clearConnection(control);
    req.deinit();
}

fn sendAndReceiveHead(req: *std.http.Client.Request) !std.http.Client.Response {
    try req.sendBodiless();
    return req.receiveHead(&.{});
}

pub fn downloadFileStreaming(client: *std.http.Client, url: []const u8, dest_path: []const u8, control: TransferControl) !void {
    return downloadFileStreamingWithProgress(client, url, dest_path, null, control);
}

pub fn downloadFileStreamingWithProgress(client: *std.http.Client, url: []const u8, dest_path: []const u8, progress: ?DownloadProgress, control: TransferControl) !void {
    return downloadFileWithin(client, url, dest_path, progress, control, idle_timeout_ms);
}

fn downloadFileWithin(client: *std.http.Client, url: []const u8, dest_path: []const u8, progress: ?DownloadProgress, control: TransferControl, idle_ms: i64) !void {
    if (controlCancelled(control)) return error.Cancelled;
    var local_interrupt: TransferInterrupt = .{};
    const active: TransferControl = .{
        .cancel = control.cancel,
        .interrupt = control.interrupt orelse &local_interrupt,
    };
    var watch: IdleWatch = .{};
    watch.start(active.interrupt, idle_ms);
    defer watch.stop();
    var file = std.Io.Dir.createFileAbsolute(io_mod.getIo(), dest_path, .{}) catch return error.DownloadFailed;
    defer file.close(io_mod.getIo());

    var write_buf: [64 * 1024]u8 = undefined;
    var file_writer: std.Io.File.Writer = .initStreaming(file, io_mod.getIo(), &write_buf);

    var location_buf: [redirect_location_bytes]u8 = undefined;
    var req: std.http.Client.Request = undefined;
    var response = getFollowingRedirects(client, url, &location_buf, active, &watch, &req) catch |err| return switch (err) {
        error.Failed => error.DownloadFailed,
        else => |e| e,
    };
    defer req.deinit();
    defer clearConnection(active);
    if (response.head.status != .ok) return error.DownloadFailed;

    const total = response.head.content_length;
    const chunked = response.head.transfer_encoding != .none;
    if (progress) |p| p.start(p.ctx, total);

    var transfer_buf: [4096]u8 = undefined;
    const body_reader = response.reader(&transfer_buf);
    var copy_buf: [64 * 1024]u8 = undefined;
    var downloaded: u64 = 0;
    while (true) {
        if (controlCancelled(active)) return error.Cancelled;
        var bufs = [_][]u8{&copy_buf};
        const n = body_reader.readVec(&bufs) catch |err| switch (err) {
            error.EndOfStream => break,
            error.ReadFailed => {
                if (controlCancelled(active)) return error.Cancelled;
                return error.DownloadFailed;
            },
        };
        switch (stopReason(active, watch.fired.load(.acquire))) {
            .none => {},
            .cancelled => return error.Cancelled,
            .stalled => return error.DownloadFailed,
        }
        if (n == 0) continue;
        watch.touch();
        file_writer.interface.writeAll(copy_buf[0..n]) catch return error.DownloadFailed;
        downloaded += n;
        if (progress) |p| p.update(p.ctx, downloaded, total);
    }

    switch (stopReason(active, watch.fired.load(.acquire))) {
        .none => {},
        .cancelled => return error.Cancelled,
        .stalled => return error.DownloadFailed,
    }
    if (bodyCutShort(total, chunked, downloaded)) return error.DownloadFailed;
    file_writer.interface.flush() catch return error.DownloadFailed;
}

pub fn verifyChecksum(client: *std.http.Client, file_path: []const u8, checksum_url: []const u8, control: TransferControl) !void {
    const raw = fetchTextBounded(
        client,
        client.allocator,
        checksum_url,
        checksum_max_bytes,
        control,
    ) catch |err| return switch (err) {
        error.Cancelled => error.Cancelled,
        else => error.ChecksumFetchFailed,
    };
    defer client.allocator.free(raw);

    const expected_hex = extractChecksumHex(raw) orelse return error.ChecksumMismatch;
    if (expected_hex.len != 64) return error.ChecksumMismatch;

    var file = std.Io.Dir.openFileAbsolute(io_mod.getIo(), file_path, .{}) catch return error.ChecksumMismatch;
    defer file.close(io_mod.getIo());

    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    var rbuf: [8192]u8 = undefined;
    var r = file.readerStreaming(io_mod.getIo(), &rbuf);
    var buf: [64 * 1024]u8 = undefined;
    while (true) {
        const n = r.interface.readSliceShort(&buf) catch return error.ChecksumMismatch;
        hasher.update(buf[0..n]);
        if (n < buf.len) break;
    }
    const digest = hasher.finalResult();
    const actual_hex = bytesToHex(&digest);

    if (!std.mem.eql(u8, &actual_hex, expected_hex)) return error.ChecksumMismatch;
}

fn bytesToHex(bytes: *const [32]u8) [64]u8 {
    const charset = "0123456789abcdef";
    var out: [64]u8 = undefined;
    for (bytes, 0..) |b, i| {
        out[i * 2] = charset[b >> 4];
        out[i * 2 + 1] = charset[b & 0x0f];
    }
    return out;
}

fn extractChecksumHex(raw: []const u8) ?[]const u8 {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (std.mem.findScalar(u8, trimmed, ' ')) |space_idx| {
        return trimmed[0..space_idx];
    }
    return if (trimmed.len >= 64) trimmed[0..64] else null;
}

pub fn extractTarGz(alloc: Allocator, archive_path: []const u8, dest_dir: []const u8) !void {
    const result = process_group.runChild(alloc, io_mod.getIo(), .{
        .argv = &.{ "tar", "-xzf", archive_path, "-C", dest_dir },
    }) catch return error.ExtractionFailed;
    defer alloc.free(result.stdout);
    defer alloc.free(result.stderr);

    switch (result.term) {
        .exited => |code| if (code != 0) return error.ExtractionFailed,
        else => return error.ExtractionFailed,
    }
}

pub fn replaceBinary(alloc: Allocator, new_path: []const u8, target_path: []const u8) !void {
    std.Io.Dir.renameAbsolute(new_path, target_path, io_mod.getIo()) catch {
        io_mod.copyFileAtomic(alloc, new_path, target_path) catch return error.ReplaceFailed;
        return;
    };
}

pub const ExecutablePathError = error{
    SelfExeNotFound,
    PathTooLong,
};

pub fn currentExecutablePath(out: []u8) ExecutablePathError![]const u8 {
    const n = std.process.executablePath(io_mod.getIo(), out) catch |err| switch (err) {
        error.NameTooLong => return error.PathTooLong,
        else => return error.SelfExeNotFound,
    };
    const path = out[0..n];
    const linux_deleted_suffix = " (deleted)";
    if (builtin.target.os.tag == .linux and std.mem.endsWith(u8, path, linux_deleted_suffix)) {
        return path[0 .. path.len - linux_deleted_suffix.len];
    }
    return path;
}

const OneAnswerServer = struct {
    server: std.Io.net.Server = undefined,
    serving: testing_listener.ServerThread = .{},
    answer: []const u8 = "",
    head: [4096]u8 = undefined,
    head_len: usize = 0,
    hold_ms: ?u32 = null,
    client_closed: std.atomic.Value(bool) = .init(false),

    fn start(self: *OneAnswerServer, answer: []const u8) !void {
        const zio = io_mod.getIo();
        const addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
        self.server = try addr.listen(zio, .{});
        errdefer self.server.deinit(zio);
        self.answer = answer;
        self.serving.thread = try std.Thread.spawn(.{}, run, .{self});
    }

    fn url(self: *const OneAnswerServer, alloc: Allocator) ![]u8 {
        return alloc.print("http://127.0.0.1:{d}", .{self.server.socket.address.getPort()});
    }

    fn deinit(self: *OneAnswerServer) void {
        self.serving.stop(&self.server, 5_000) catch {};
        self.server.deinit(io_mod.getIo());
    }

    fn run(self: *OneAnswerServer) void {
        defer self.serving.done.store(true, .seq_cst);
        const z = io_mod.getIo();
        const conn = (self.serving.accept(&self.server, z) catch return) orelse return;
        defer self.serving.close(z, conn);
        self.readRequestHead(z, conn) catch return;
        var write_buffer: [4096]u8 = undefined;
        var writer = conn.writer(z, &write_buffer);
        writer.interface.writeAll(self.answer) catch return;
        writer.interface.flush() catch return;
        if (self.hold_ms) |limit_ms| self.holdOpen(conn, limit_ms);
    }

    fn holdOpen(self: *OneAnswerServer, conn: std.Io.net.Stream, limit_ms: u32) void {
        const z = io_mod.getIo();
        const started = std.Io.Clock.Timestamp.now(z, .awake);
        var buf: [64]u8 = undefined;
        var reader = conn.reader(z, &buf);
        var fds = [_]std.posix.pollfd{.{ .fd = conn.socket.handle, .events = std.posix.POLL.IN, .revents = 0 }};
        while (true) {
            const waited_ms = started.durationTo(std.Io.Clock.Timestamp.now(z, .awake)).raw.toMilliseconds();
            if (waited_ms >= limit_ms) return;
            fds[0].revents = 0;
            const ready = std.posix.poll(&fds, @intCast(@as(i64, limit_ms) - waited_ms)) catch return;
            if (ready == 0) return;
            _ = reader.interface.takeByte() catch |err| {
                if (err == error.EndOfStream) self.client_closed.store(true, .seq_cst);
                return;
            };
        }
    }

    fn readRequestHead(self: *OneAnswerServer, zio: std.Io, conn: std.Io.net.Stream) !void {
        var read_buffer: [1024]u8 = undefined;
        var reader = conn.reader(zio, &read_buffer);
        while (self.head_len < self.head.len) {
            self.head[self.head_len] = try reader.interface.takeByte();
            self.head_len += 1;
            if (std.mem.endsWith(u8, self.head[0..self.head_len], "\r\n\r\n")) return;
        }
        return error.TestRequestTooLarge;
    }

    fn requestHead(self: *OneAnswerServer) ![]const u8 {
        try self.serving.stop(&self.server, 5_000);
        return self.head[0..self.head_len];
    }
};

const Chain = struct {
    alloc: Allocator,
    servers: []OneAnswerServer,
    answers: []?[]u8,
    started: usize = 0,

    fn start(alloc: Allocator, redirects: usize) !Chain {
        const servers = try alloc.alloc(OneAnswerServer, redirects + 1);
        const answers = alloc.alloc(?[]u8, redirects + 1) catch |err| {
            alloc.free(servers);
            return err;
        };
        for (servers) |*server| server.* = .{};
        for (answers) |*answer| answer.* = null;
        var chain: Chain = .{ .alloc = alloc, .servers = servers, .answers = answers };
        errdefer chain.deinit();
        var index = servers.len;
        while (index > 0) {
            index -= 1;
            if (index == servers.len - 1) {
                try servers[index].start("HTTP/1.1 200 OK\r\nContent-Length: 7\r\nConnection: close\r\n\r\n0.4.10\n");
                chain.started += 1;
                continue;
            }
            answers[index] = try alloc.print(
                "HTTP/1.1 302 Found\r\nLocation: http://127.0.0.1:{d}/latest.txt\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
                .{servers[index + 1].server.socket.address.getPort()},
            );
            try servers[index].start(answers[index].?);
            chain.started += 1;
        }
        return chain;
    }

    fn url(c: *Chain, alloc: Allocator) ![]u8 {
        return alloc.print("http://127.0.0.1:{d}/latest.txt", .{c.servers[0].server.socket.address.getPort()});
    }

    fn deinit(c: *Chain) void {
        for (c.servers[c.servers.len - c.started ..]) |*server| server.deinit();
        for (c.answers) |answer| if (answer) |a| c.alloc.free(a);
        c.alloc.free(c.answers);
        c.alloc.free(c.servers);
        c.* = undefined;
    }
};

fn serveStalledBody(server: *Io.net.Server, head: []const u8, first: []const u8, answered: *std.Io.Event, released: *std.Io.Event, published: *std.atomic.Value(bool)) !void {
    const stream = try server.accept(std.testing.io);
    defer stream.close(std.testing.io);
    var in: [2048]u8 = undefined;
    var r = stream.reader(std.testing.io, &in);
    readRequestHeadAll(&r.interface);
    var out: [4096]u8 = undefined;
    var w = stream.writer(std.testing.io, &out);
    try w.interface.writeAll(head);
    try w.interface.writeAll(first);
    try w.interface.flush();
    answered.set(std.testing.io);
    published.store(true, .release);
    released.wait(std.testing.io) catch {};
}

fn readRequestHeadAll(r: *Io.Reader) void {
    while (true) {
        const line = r.takeDelimiterInclusive('\n') catch return;
        if (std.mem.eql(u8, line, "\r\n")) return;
    }
}

const StalledBody = struct {
    server: Io.net.Server,
    answered: std.Io.Event = .unset,
    released: std.Io.Event = .unset,
    serving: ?Io.Future(@typeInfo(@TypeOf(serveStalledBody)).@"fn".return_type.?) = null,
    head: []const u8 = "",
    first: []const u8 = "",
    url_buffer: [64]u8 = undefined,
    url: []const u8 = "",

    published: std.atomic.Value(bool) = .init(false),

    fn start(b: *StalledBody, head: []const u8, first_body: []const u8) !void {
        var address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        b.* = .{ .server = try address.listen(std.testing.io, .{ .reuse_address = true }), .head = head, .first = first_body };
        b.url = try std.mem.print(&b.url_buffer, "http://{f}/latest.txt", .{b.server.socket.address});
        b.serving = try std.testing.io.concurrent(serveStalledBody, .{ &b.server, head, first_body, &b.answered, &b.released, &b.published });
    }

    fn stop(b: *StalledBody) void {
        b.released.set(std.testing.io);
        if (b.serving) |*f| f.cancel(std.testing.io) catch {};
        b.server.deinit(std.testing.io);
    }
};

const DripBody = struct {
    server: Io.net.Server,
    released: std.Io.Event = .unset,
    serving: ?Io.Future(@typeInfo(@TypeOf(serveDripBody)).@"fn".return_type.?) = null,
    url_buffer: [64]u8 = undefined,
    url: []const u8 = "",

    fn start(b: *DripBody, chunk: usize, drip_ms: u32, times: u32) !void {
        var address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        b.* = .{ .server = try address.listen(std.testing.io, .{ .reuse_address = true }) };
        b.url = try std.mem.print(&b.url_buffer, "http://{f}/latest.txt", .{b.server.socket.address});
        b.serving = try std.testing.io.concurrent(serveDripBody, .{ &b.server, chunk, drip_ms, times, &b.released });
    }

    fn stop(b: *DripBody) void {
        b.released.set(std.testing.io);
        if (b.serving) |*f| f.cancel(std.testing.io) catch {};
        b.server.deinit(std.testing.io);
    }
};

fn serveDripBody(server: *Io.net.Server, chunk: usize, drip_ms: u32, times: u32, released: *std.Io.Event) !void {
    const stream = try server.accept(std.testing.io);
    defer stream.close(std.testing.io);
    var in: [2048]u8 = undefined;
    var r = stream.reader(std.testing.io, &in);
    readRequestHeadAll(&r.interface);
    var out: [4096]u8 = undefined;
    var w = stream.writer(std.testing.io, &out);
    try w.interface.print("HTTP/1.1 200 OK\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{chunk * times});
    var body: [64]u8 = @splat('a');
    for (0..times) |_| {
        w.interface.writeAll(body[0..@min(chunk, body.len)]) catch return;
        w.interface.flush() catch return;
        try std.testing.io.sleep(.fromMilliseconds(drip_ms), .awake);
        if (released.isSet()) return;
    }
}

const DelayedRedirect = struct {
    server: Io.net.Server,
    released: std.Io.Event = .unset,
    serving: ?Io.Future(@typeInfo(@TypeOf(serveDelayedRedirect)).@"fn".return_type.?) = null,
    url_buffer: [64]u8 = undefined,
    url: []const u8 = "",

    fn start(r: *DelayedRedirect, redirects: u32, delay_ms: u32) !void {
        var address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        r.* = .{ .server = try address.listen(std.testing.io, .{ .reuse_address = true }) };
        r.url = try std.mem.print(&r.url_buffer, "http://{f}/latest.txt", .{r.server.socket.address});
        r.serving = try std.testing.io.concurrent(serveDelayedRedirect, .{ &r.server, redirects, delay_ms, &r.released });
    }

    fn stop(r: *DelayedRedirect) void {
        r.released.set(std.testing.io);
        if (r.serving) |*f| f.cancel(std.testing.io) catch {};
        r.server.deinit(std.testing.io);
    }
};

fn serveDelayedRedirect(server: *Io.net.Server, redirects: u32, delay_ms: u32, released: *std.Io.Event) !void {
    for (0..redirects + 1) |hop| {
        const stream = try server.accept(std.testing.io);
        defer stream.close(std.testing.io);
        var in: [2048]u8 = undefined;
        var r = stream.reader(std.testing.io, &in);
        readRequestHeadAll(&r.interface);
        try std.testing.io.sleep(.fromMilliseconds(delay_ms), .awake);
        if (released.isSet()) return;
        var out: [1024]u8 = undefined;
        var w = stream.writer(std.testing.io, &out);
        if (hop < redirects) {
            try w.interface.writeAll("HTTP/1.1 302 Found\r\nLocation: /latest.txt\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
        } else {
            try w.interface.writeAll("HTTP/1.1 200 OK\r\nContent-Length: 7\r\nConnection: close\r\n\r\n0.4.10\n");
        }
        try w.interface.flush();
    }
}

const HandshakeHangup = struct {
    server: std.Io.net.Server = undefined,
    serving: testing_listener.ServerThread = .{},
    greeted: std.atomic.Value(bool) = .init(false),
    released: std.Io.Event = .unset,
    port_buffer: [8]u8 = undefined,
    port: []const u8 = "",

    fn start(self: *HandshakeHangup) !void {
        const zio = io_mod.getIo();
        const addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
        self.server = try addr.listen(zio, .{});
        errdefer self.server.deinit(zio);
        self.port = try std.mem.print(&self.port_buffer, "{d}", .{self.server.socket.address.getPort()});
        self.serving.thread = try std.Thread.spawn(.{}, run, .{self});
    }

    fn deinit(self: *HandshakeHangup) void {
        self.released.set(io_mod.getIo());
        self.serving.stop(&self.server, 5_000) catch {};
        self.server.deinit(io_mod.getIo());
    }

    fn run(self: *HandshakeHangup) void {
        defer self.serving.done.store(true, .seq_cst);
        const z = io_mod.getIo();
        const conn = (self.serving.accept(&self.server, z) catch return) orelse return;
        defer self.serving.close(z, conn);
        var buf: [1]u8 = undefined;
        var reader = conn.reader(z, &buf);
        _ = reader.interface.takeByte() catch return;
        self.greeted.store(true, .seq_cst);
        self.released.wait(z) catch {};
    }
};
