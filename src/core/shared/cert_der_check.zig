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

const test_ca_base64 =
    \\MIIBmjCCAUGgAwIBAgIUKkG0GxvngvVvda2TSJMJ6MYpsvswCgYIKoZIzj0EAwIw
    \\GjEYMBYGA1UEAwwPZnggdW5pdCB0ZXN0IENBMCAXDTI2MTEyODIzMjExM1oYDzIx
    \\MjYxMTA0MjMyMTEzWjAaMRgwFgYDVQQDDA9meCB1bml0IHRlc3QgQ0EwWTATBgcq
    \\hkjOPQIBBggqhkjOPQMBBwNCAARZZx/cXDSxUILs/br6W1Wvrx3IbCtNb8qy3eIC
    \\Hv7L2Jgav2dX+C6Vt70L9KWFLvFeJN1UezUExktV6OFb7cruo2MwYTAdBgNVHQ4E
    \\FgQUrGm2MnbtPqb1Jys6bhAKWW0j8t4wHwYDVR0jBBgwFoAUrGm2MnbtPqb1Jys6
    \\bhAKWW0j8t4wDwYDVR0TAQH/BAUwAwEB/zAOBgNVHQ8BAf8EBAMCAQYwCgYIKoZI
    \\zj0EAwIDRwAwRAIgaK9x8JN+LF+/b1zV30Xn5mS7wjd639ezPWhUETbtfp4CIANt
    \\Mb0GhjYJ6qWS5jSZaIUmEkcM2w3ktNZiv6IReQa0
;

const test_rsa_ca_base64 =
    \\MIIDHzCCAgegAwIBAgIUN10SDc5x6hxm7sdXM+aV09O+foYwDQYJKoZIhvcNAQEL
    \\BQAwHjEcMBoGA1UEAwwTZnggdW5pdCB0ZXN0IFJTQSBDQTAgFw0yNjExMzAyMTQw
    \\NDVaGA8yMTI2MTEwNjIxNDA0NVowHjEcMBoGA1UEAwwTZnggdW5pdCB0ZXN0IFJT
    \\QSBDQTCCASIwDQYJKoZIhvcNAQEBBQADggEPADCCAQoCggEBAKojvzT78j19/YKZ
    \\Xqw5Hm8brktesyBmhvzDNFG6tLUEaFZH/B8Gry69wGfg+QhQe8XrufC5hSPQ38c/
    \\cT+O+uo/81wSimIofDDkHT0fwVojcgDGFjtg6O53HlUjkMJfabesVweTnUJRDiVG
    \\zHWWXSd6JBh6++CLYjVWRifl/m0wsdE8LTGXTsZiGRUmyLDkO9D4t8cSw50J0Ayc
    \\1qpkooofkpJMfHMvmCVlSQQ0HOFjLuUE2dODgFIH2jZnX0p6hDrbDi/Re9D2QfGD
    \\quulRMMJk4JeOgtDdwfLnzxu8k56jugt4w3a5xxluk+v+i/44/gfSerPa2dg5S6q
    \\IjOvwj8CAwEAAaNTMFEwHQYDVR0OBBYEFMJZ5Vh/EuSCUj3CM0mIqvwr9EK0MB8G
    \\A1UdIwQYMBaAFMJZ5Vh/EuSCUj3CM0mIqvwr9EK0MA8GA1UdEwEB/wQFMAMBAf8w
    \\DQYJKoZIhvcNAQELBQADggEBACs8g+NkgmMWz+18nig/Ko70xhCyUEefQ1jB9YtH
    \\kR93clPcw0sntmImrJXbO9bjeI6LQDjQLGqaE29ulQ4qxln5iKuG4iBRXQ81/Pwb
    \\+CRqoAV5dr3dEjTyYuQxTLxgMSE9du2ulJWWCdTgRMIwlpmxlbMnCrfjo/8vFsB3
    \\zrX6UB3Slp9FXmNG5FERv14N1yRu7nTgZ2XYOVivsuuNug/42YQyUdWpyURSakGd
    \\ijwcNL+WuMs1AWjTqS+Z2PNddhri4Z36EOgJSrgBFSVDe/zSm9NhxoOeR2u+rTVm
    \\0hJ8zrIp/L9ZlsyXH0RI7DxkMnRS7itwP3oMJBqB9uFA8kM=
;

fn decodeBase64(gpa: std.mem.Allocator, text: []const u8) ![]u8 {
    const decoder = std.base64.standard.decoderWithIgnore(" \t\r\n");
    const buffer = try gpa.alloc(u8, decoder.calcSizeUpperBound(text.len));
    defer gpa.free(buffer);
    const len = try decoder.decode(buffer, text);
    return gpa.dupe(u8, buffer[0..len]);
}

fn testCaDer(gpa: std.mem.Allocator) ![]u8 {
    return decodeBase64(gpa, test_ca_base64);
}

fn testRsaCaDer(gpa: std.mem.Allocator) ![]u8 {
    return decodeBase64(gpa, test_rsa_ca_base64);
}

fn expectParsesWhenFits(bytes: []const u8) !void {
    if (!certificateFits(bytes)) return;
    const outer = element(bytes, 0) catch return;
    const exact = try std.testing.allocator.dupe(u8, bytes[0..outer.slice.end]);
    defer std.testing.allocator.free(exact);
    const parsed = Certificate.parse(.{ .buffer = exact, .index = 0 }) catch return;
    _ = parsed.pubKey();
    if (parsed.pub_key_algo == .rsaEncryption) {
        _ = Certificate.rsa.PublicKey.parseDer(parsed.pubKey()) catch {};
    }
}

test "certificateFits accepts the test CA certificate, which std parses" {
    const der = try testCaDer(std.testing.allocator);
    defer std.testing.allocator.free(der);
    try std.testing.expect(certificateFits(der));
    _ = try Certificate.parse(.{ .buffer = der, .index = 0 });
}

fn sweepCertificate(der: []const u8) !usize {
    const values = [_]u8{ 0x00, 0x01, 0x7f, 0x80, 0x81, 0x82, 0x84, 0xff };
    var cases: usize = 0;

    var prefix_len: usize = 0;
    while (prefix_len < der.len) : (prefix_len += 1) {
        try expectParsesWhenFits(der[0..prefix_len]);
        cases += 1;
    }

    const changed = try std.testing.allocator.dupe(u8, der);
    defer std.testing.allocator.free(changed);
    for (0..der.len) |at| {
        const original = changed[at];
        for (values) |value| {
            changed[at] = value;
            try expectParsesWhenFits(changed);
            cases += 1;
        }
        changed[at] = original;
    }
    return cases;
}

test "every prefix and one-byte change of the test CA passes std without a panic when it fits" {
    const der = try testCaDer(std.testing.allocator);
    defer std.testing.allocator.free(der);
    _ = try sweepCertificate(der);
}

test "every prefix and one-byte change of the RSA test CA passes std and its key read without a panic" {
    const der = try testRsaCaDer(std.testing.allocator);
    defer std.testing.allocator.free(der);
    _ = try sweepCertificate(der);
}

test "certificateFits accepts the RSA test CA, and std reads its RSA key" {
    const der = try testRsaCaDer(std.testing.allocator);
    defer std.testing.allocator.free(der);
    try std.testing.expect(certificateFits(der));
    const parsed = try Certificate.parse(.{ .buffer = der, .index = 0 });
    try std.testing.expect(parsed.pub_key_algo == .rsaEncryption);
    _ = try Certificate.rsa.PublicKey.parseDer(parsed.pubKey());
}

test "certificateFits refuses the RSA test CA when its modulus passes the end of its key" {
    const der = try testRsaCaDer(std.testing.allocator);
    defer std.testing.allocator.free(der);
    const modulus_header = "\x02\x82\x01\x01\x00";
    const at = std.mem.find(u8, der, modulus_header) orelse return error.TestUnexpectedResult;
    der[at + 2] = 0x02;
    der[at + 3] = 0x00;
    try std.testing.expect(!certificateFits(der));
}

test "certificateFits refuses a certificate whose public key bit string is empty" {
    const der = try testRsaCaDer(std.testing.allocator);
    defer std.testing.allocator.free(der);
    const bit_string_header = "\x03\x82\x01\x0f\x00";
    const at = std.mem.find(u8, der, bit_string_header) orelse return error.TestUnexpectedResult;
    der[at + 2] = 0x00;
    der[at + 3] = 0x00;
    try std.testing.expect(!certificateFits(der));
}

test "certificateFits refuses the test CA when its outer length is one byte short" {
    const der = try testCaDer(std.testing.allocator);
    defer std.testing.allocator.free(der);
    try std.testing.expectEqualSlices(u8, "\x30\x82\x01\x9a", der[0..4]);
    der[3] -= 1;
    try std.testing.expect(!certificateFits(der));
}

test "certificateFits refuses the test CA when its outer length is zero" {
    const der = try testCaDer(std.testing.allocator);
    defer std.testing.allocator.free(der);
    try std.testing.expectEqualSlices(u8, "\x30\x82\x01\x9a", der[0..4]);
    der[2] = 0x00;
    der[3] = 0x00;
    try std.testing.expect(!certificateFits(der));
}

test "certificateFits refuses a certificate whose signature bit string is empty" {
    const der = try testRsaCaDer(std.testing.allocator);
    defer std.testing.allocator.free(der);
    const signature_header = "\x03\x82\x01\x01\x00";
    const at = std.mem.find(u8, der, signature_header) orelse return error.TestUnexpectedResult;
    der[at + 2] = 0x00;
    der[at + 3] = 0x00;
    try std.testing.expect(!certificateFits(der));
}

test "certificateFits refuses an RSA key whose exponent length passes the end of the key" {
    const der = try testRsaCaDer(std.testing.allocator);
    defer std.testing.allocator.free(der);
    const exponent_header = "\x02\x03\x01\x00\x01";
    const at = std.mem.find(u8, der, exponent_header) orelse return error.TestUnexpectedResult;
    der[at + 1] = 0x7f;
    try std.testing.expect(!certificateFits(der));
}

test "rsaKeyFits lets std's parseDer error on a five-byte length stop only the key read" {
    try rsaKeyFits("\x30\x05\x02\x85\x01\x00\x00\x00\x00");
}

test "certificateFits accepts only DER that std parses without a panic, for fuzzed bytes" {
    try std.testing.fuzz({}, fuzzCertificate, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "\x30",
            "\x30\x05\x30\x03\x02\x01\x01",
            "\x30\x80",
            "\x30\x84\xff\xff\xff\xff",
        }) ++ @import("fuzz_corpus").cert_der_check.*),
    });
}

test "every saved input of the cert_der_check fuzz target starts with the length of the bytes it holds" {
    try @import("fuzz_seed").expectSavedSlices(@import("fuzz_corpus").cert_der_check);
}

fn fuzzCertificate(_: void, smith: *std.testing.Smith) anyerror!void {
    var buffer: [4096]u8 = undefined;
    const bytes = buffer[0..@intCast(smith.slice(&buffer))];
    try expectParsesWhenFits(bytes);
}
