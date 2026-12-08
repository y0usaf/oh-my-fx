const std = @import("std");
const io_mod = @import("io.zig");

const Bundle = std.crypto.Certificate.Bundle;
const base64_decode = @import("base64_decode.zig");
const cert_der_check = @import("cert_der_check.zig");

pub const cert_file_env = "SSL_CERT_FILE";

pub const LoadError = Bundle.RescanError || error{SslCertFileUnusable};

pub const PrepareError = error{ Canceled, CertificateBundleLoadFailure, SslCertFileUnusable };

pub const unusable_file_text = "SSL_CERT_FILE is set but could not be read or has no certificate";

pub const load_failed_text = "couldn't load trusted certificates";

pub const Scan = *const fn (*Bundle, std.mem.Allocator, std.Io, std.Io.Timestamp) Bundle.RescanError!void;

pub fn load(gpa: std.mem.Allocator, io: std.Io, now: std.Io.Timestamp, bundle: *Bundle) LoadError!void {
    return loadFrom(gpa, io, now, bundle, io_mod.getenv(cert_file_env), Bundle.rescan);
}

pub fn loadFrom(
    gpa: std.mem.Allocator,
    io: std.Io,
    now: std.Io.Timestamp,
    bundle: *Bundle,
    cert_file: ?[]const u8,
    scan: Scan,
) LoadError!void {
    const path = nonEmpty(cert_file) orelse return scan(bundle, gpa, io, now);
    var file_roots: Bundle = .empty;
    defer file_roots.deinit(gpa);
    try addFile(gpa, io, now, &file_roots, path);
    if (file_roots.bytes.items.len == 0) return error.SslCertFileUnusable;
    scan(bundle, gpa, io, now) catch |err| switch (err) {
        error.Canceled, error.OutOfMemory => return err,
        else => {
            bundle.deinit(gpa);
            bundle.* = .empty;
            std.mem.swap(Bundle, bundle, &file_roots);
            return;
        },
    };
    try addRoots(gpa, bundle, &file_roots, now.toSeconds());
}

fn addRoots(gpa: std.mem.Allocator, into: *Bundle, from: *const Bundle, now_sec: i64) LoadError!void {
    var starts = from.map.valueIterator();
    while (starts.next()) |start| {
        const cert = std.crypto.Certificate.der.Element.parse(from.bytes.items, start.*) catch
            return error.SslCertFileUnusable;
        if (cert.slice.end > from.bytes.items.len) return error.SslCertFileUnusable;
        const decoded_start = std.math.cast(u32, into.bytes.items.len) orelse return error.SslCertFileUnusable;
        try into.bytes.appendSlice(gpa, from.bytes.items[start.*..cert.slice.end]);
        if (!cert_der_check.certificateFits(into.bytes.items[decoded_start..])) {
            into.bytes.items.len = decoded_start;
            return error.SslCertFileUnusable;
        }
        into.parseCert(gpa, decoded_start, now_sec) catch |err| return fileError(err);
    }
}

pub fn prepareClient(client: *std.http.Client, uri: std.Uri) PrepareError!void {
    if (std.http.Client.Protocol.fromUri(uri) != .tls) return;
    const io = client.io;
    {
        try client.ca_bundle_lock.lockShared(io);
        defer client.ca_bundle_lock.unlockShared(io);
        if (client.now != null) return;
    }
    var bundle: Bundle = .empty;
    defer bundle.deinit(client.allocator);
    const now = std.Io.Clock.real.now(io);
    load(client.allocator, io, now, &bundle) catch |err| return switch (err) {
        error.Canceled => error.Canceled,
        error.SslCertFileUnusable => error.SslCertFileUnusable,
        else => error.CertificateBundleLoadFailure,
    };
    try client.ca_bundle_lock.lock(io);
    defer client.ca_bundle_lock.unlock(io);
    if (client.now != null) return;
    client.now = now;
    std.mem.swap(Bundle, &client.ca_bundle, &bundle);
}

pub fn prepareAnyClient(client: *std.http.Client, uri: std.Uri) anyerror!void {
    return prepareClient(client, uri);
}

fn addFile(gpa: std.mem.Allocator, io: std.Io, now: std.Io.Timestamp, bundle: *Bundle, path: []const u8) LoadError!void {
    var file = std.Io.Dir.cwd().openFile(io, path, .{}) catch |err| return fileError(err);
    defer file.close(io);
    var file_reader = file.reader(io, &.{});
    addPemCertificates(gpa, bundle, &file_reader, now.toSeconds()) catch |err| return fileError(err);
}

fn addPemCertificates(gpa: std.mem.Allocator, bundle: *Bundle, file_reader: *std.Io.File.Reader, now_sec: i64) !void {
    const size = try file_reader.getSize();

    const size_u32 = std.math.cast(u32, size) orelse
        return error.CertificateAuthorityBundleTooBig;
    const decoded_size_upper_bound: u64 = base64_decode.calcSizeUpperBoundIgnoringWs(size_u32);
    const needed_capacity = std.math.cast(u32, decoded_size_upper_bound + size) orelse
        return error.CertificateAuthorityBundleTooBig;
    try bundle.bytes.ensureUnusedCapacity(gpa, needed_capacity);
    const end_reserved: u32 = @intCast(bundle.bytes.items.len + decoded_size_upper_bound);
    const buffer = bundle.bytes.allocatedSlice()[end_reserved..][0..@intCast(size)];
    const end_index = file_reader.interface.readSliceShort(buffer) catch |err| switch (err) {
        error.ReadFailed => return file_reader.err.?,
    };
    const encoded_bytes = buffer[0..end_index];

    const begin_marker = "-----BEGIN CERTIFICATE-----";
    const end_marker = "-----END CERTIFICATE-----";

    var start_index: usize = 0;
    while (std.mem.findPos(u8, encoded_bytes, start_index, begin_marker)) |begin_marker_start| {
        const cert_start = begin_marker_start + begin_marker.len;
        const cert_end = std.mem.findPos(u8, encoded_bytes, cert_start, end_marker) orelse
            return error.MissingEndCertificateMarker;
        start_index = cert_end + end_marker.len;
        const encoded_cert = std.mem.trim(u8, encoded_bytes[cert_start..cert_end], " \t\r\n");
        const decoded_start: u32 = @intCast(bundle.bytes.items.len);
        const dest_buf = bundle.bytes.allocatedSlice()[decoded_start..];
        bundle.bytes.items.len += try base64_decode.decodeIgnoringWs(dest_buf, encoded_cert);
        if (!cert_der_check.certificateFits(bundle.bytes.items[decoded_start..])) return error.SslCertFileUnusable;
        try bundle.parseCert(gpa, decoded_start, now_sec);
    }
}

fn fileError(err: anyerror) LoadError {
    return switch (err) {
        error.Canceled => error.Canceled,
        error.OutOfMemory => error.OutOfMemory,
        else => error.SslCertFileUnusable,
    };
}

fn nonEmpty(value: ?[]const u8) ?[]const u8 {
    const text = value orelse return null;
    return if (text.len == 0) null else text;
}
