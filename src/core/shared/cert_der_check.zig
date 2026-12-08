const std = @import("std");

const Certificate = std.crypto.Certificate;
const Element = Certificate.der.Element;
const Identifier = Certificate.der.Identifier;

const Walk = error{
    Overrun,
    StdStops,
};

pub fn certificateFits(der: []const u8) bool {
    if (der.len > std.math.maxInt(u32)) return false;
    walk(der) catch |err| return switch (err) {
        error.Overrun => false,
        error.StdStops => true,
    };
    return true;
}

fn walk(full: []const u8) Walk!void {
    const outer = try element(full, 0);
    const bytes = full[0..outer.slice.end];
    const cert: Certificate = .{ .buffer = bytes, .index = 0 };
    const certificate = try element(bytes, 0);
    const tbs_certificate = try element(bytes, certificate.slice.start);
    const version_elem = try element(bytes, tbs_certificate.slice.start);
    const version = Certificate.parseVersion(bytes, version_elem) catch return error.StdStops;
    const serial_number = if (@as(u8, @bitCast(version_elem.identifier)) == 0xa0)
        try element(bytes, version_elem.slice.end)
    else
        version_elem;
    const tbs_signature = try element(bytes, serial_number.slice.end);
    const issuer = try element(bytes, tbs_signature.slice.end);
    const validity = try element(bytes, issuer.slice.end);
    const not_before = try element(bytes, validity.slice.start);
    _ = cert.parseTime(not_before) catch return error.StdStops;
    const not_after = try element(bytes, not_before.slice.end);
    _ = cert.parseTime(not_after) catch return error.StdStops;
    const subject = try element(bytes, validity.slice.end);

    const pub_key_info = try element(bytes, subject.slice.end);
    const pub_key_signature_algorithm = try element(bytes, pub_key_info.slice.start);
    const pub_key_algo_elem = try element(bytes, pub_key_signature_algorithm.slice.start);
    const category = Certificate.parseAlgorithmCategory(bytes, pub_key_algo_elem) catch return error.StdStops;
    if (category == .X9_62_id_ecPublicKey) {
        const params_elem = try element(bytes, pub_key_algo_elem.slice.end);
        _ = Certificate.parseNamedCurve(bytes, params_elem) catch return error.StdStops;
    }
    const pub_key_elem = try element(bytes, pub_key_signature_algorithm.slice.end);
    try bitString(cert, pub_key_elem);
    if (category == .rsaEncryption) {
        try rsaKeyFits(bytes[pub_key_elem.slice.start + 1 .. pub_key_elem.slice.end]);
    }

    var name_i = subject.slice.start;
    while (name_i < subject.slice.end) {
        const rdn = try element(bytes, name_i);
        var rdn_i = rdn.slice.start;
        while (rdn_i < rdn.slice.end) {
            const atav = try element(bytes, rdn_i);
            var atav_i = atav.slice.start;
            while (atav_i < atav.slice.end) {
                const ty_elem = try element(bytes, atav_i);
                const val = try element(bytes, ty_elem.slice.end);
                atav_i = val.slice.end;
                _ = Certificate.parseAttribute(bytes, ty_elem) catch |err| switch (err) {
                    error.CertificateHasUnrecognizedObjectId => continue,
                    else => return error.StdStops,
                };
            }
            rdn_i = atav.slice.end;
        }
        name_i = rdn.slice.end;
    }

    const sig_algo = try element(bytes, tbs_certificate.slice.end);
    const algo_elem = try element(bytes, sig_algo.slice.start);
    _ = Certificate.parseAlgorithm(bytes, algo_elem) catch return error.StdStops;
    const sig_elem = try element(bytes, sig_algo.slice.end);
    try bitString(cert, sig_elem);

    if (version == .v1) return;
    if (pub_key_info.slice.end >= tbs_certificate.slice.end) return;
    const outer_extensions = try element(bytes, pub_key_info.slice.end);
    if (outer_extensions.identifier.tag != .bitstring) return;
    const extensions = try element(bytes, outer_extensions.slice.start);

    var ext_i = extensions.slice.start;
    while (ext_i < extensions.slice.end) {
        const extension = try element(bytes, ext_i);
        ext_i = extension.slice.end;
        const oid_elem = try element(bytes, extension.slice.start);
        _ = Certificate.parseExtensionId(bytes, oid_elem) catch |err| switch (err) {
            error.CertificateHasUnrecognizedObjectId => continue,
            else => return error.StdStops,
        };
        const critical_elem = try element(bytes, oid_elem.slice.end);
        if (critical_elem.identifier.tag == .boolean) _ = try element(bytes, critical_elem.slice.end);
    }
}

fn element(bytes: []const u8, index: u32) Walk!Element {
    var i: usize = index;
    if (i + 2 > bytes.len) return error.Overrun;
    const identifier: Identifier = @bitCast(bytes[i]);
    const size_byte = bytes[i + 1];
    i += 2;
    if (size_byte >> 7 == 0) return sized(bytes, identifier, i, size_byte);

    const len_size: u7 = @truncate(size_byte);
    if (len_size > @sizeOf(u32)) return error.StdStops;
    if (len_size > bytes.len - i) return error.Overrun;
    var length: u64 = 0;
    for (bytes[i..][0..len_size]) |byte| length = (length << 8) | byte;
    i += len_size;
    return sized(bytes, identifier, i, length);
}

fn sized(bytes: []const u8, identifier: Identifier, start: usize, length: u64) Walk!Element {
    if (length > bytes.len - start) return error.Overrun;
    const end = start + @as(usize, @intCast(length));
    return .{
        .identifier = identifier,
        .slice = .{ .start = @intCast(start), .end = @intCast(end) },
    };
}

fn bitString(cert: Certificate, elem: Element) Walk!void {
    if (elem.identifier.tag == .bitstring) {
        if (elem.slice.start >= cert.buffer.len or elem.slice.end == elem.slice.start) return error.Overrun;
    }
    _ = Certificate.parseBitString(cert, elem) catch return error.StdStops;
}

fn rsaKeyFits(key: []const u8) Walk!void {
    rsaKeyReads(key) catch |err| switch (err) {
        error.Overrun => return error.Overrun,
        error.StdStops => return,
    };
}

fn rsaKeyReads(key: []const u8) Walk!void {
    const seq = try element(key, 0);
    if (seq.identifier.tag != .sequence) return error.StdStops;
    const modulus = try element(key, seq.slice.start);
    if (modulus.identifier.tag != .integer) return error.StdStops;
    _ = try element(key, modulus.slice.end);
}
