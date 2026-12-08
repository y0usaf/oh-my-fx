const std = @import("std");
const base64_decode = @import("../shared/base64_decode.zig");

const b64 = struct {
    const Encoder = std.base64.Base64Encoder.init(std.base64.url_safe_alphabet_chars, null);
    const Decoder = base64_decode.url_safe_no_pad;
};
const Sha256 = std.crypto.hash.sha2.Sha256;

pub const Scheme = std.crypto.sign.ecdsa.EcdsaP256Sha256;
pub const KeyPair = Scheme.KeyPair;

pub const seed_bytes = KeyPair.seed_length;
pub const jti_entropy_bytes = 24;

pub const Error = error{ InvalidDpopKey, InvalidDpopUrl, OutOfMemory };

pub const Claims = struct {
    htu: []const u8,
    iat_s: i64,
    jti: []const u8,
    nonce: ?[]const u8 = null,
};

const http_method = "POST";
const dpop_type = "dpop+jwt";
const jws_alg = "ES256";
const jwk_kty = "EC";
const jwk_crv = "P-256";
const url_forbidden_chars = "?#";
const coordinate_bytes = 32;
const coordinate_text_len = b64.Encoder.calcSize(coordinate_bytes);
const secret_key_bytes = Scheme.SecretKey.encoded_length;
const secret_key_text_len = b64.Encoder.calcSize(secret_key_bytes);
const digest_bytes = Sha256.digest_length;

const Jwk = struct {
    kty: []const u8,
    crv: []const u8,
    x: []const u8,
    y: []const u8,
};

const Header = struct {
    typ: []const u8,
    alg: []const u8,
    jwk: Jwk,
};

const Payload = struct {
    jti: []const u8,
    htm: []const u8,
    htu: []const u8,
    iat: i64,
    nonce: ?[]const u8,
};

pub fn keyPairFromSeed(seed: [seed_bytes]u8) Error!KeyPair {
    return KeyPair.generateDeterministic(seed) catch error.InvalidDpopKey;
}

pub fn encodeSecretKeyAlloc(alloc: std.mem.Allocator, key_pair: KeyPair) Error![]u8 {
    var secret = key_pair.secret_key.toBytes();
    defer std.crypto.secureZero(u8, &secret);
    return base64UrlAlloc(alloc, &secret);
}

pub fn decodeSecretKey(text: []const u8) Error!KeyPair {
    if (text.len != secret_key_text_len) return error.InvalidDpopKey;
    var secret: [secret_key_bytes]u8 = undefined;
    defer std.crypto.secureZero(u8, &secret);
    b64.Decoder.decode(&secret, text) catch return error.InvalidDpopKey;
    var canonical: [secret_key_text_len]u8 = undefined;
    defer std.crypto.secureZero(u8, &canonical);
    if (!std.mem.eql(u8, b64.Encoder.encode(&canonical, &secret), text)) return error.InvalidDpopKey;
    _ = Scheme.Curve.scalar.Scalar.fromBytes(secret, .big) catch return error.InvalidDpopKey;
    const secret_key = try Scheme.SecretKey.fromBytes(secret);
    return Scheme.KeyPair.fromSecretKey(secret_key) catch error.InvalidDpopKey;
}

pub fn codeExchangeJtiAlloc(alloc: std.mem.Allocator, code: []const u8) Error![]u8 {
    var digest: [digest_bytes]u8 = undefined;
    Sha256.hash(code, &digest, .{});
    return base64UrlAlloc(alloc, &digest);
}

pub fn randomJtiAlloc(alloc: std.mem.Allocator, entropy: [jti_entropy_bytes]u8) Error![]u8 {
    return base64UrlAlloc(alloc, &entropy);
}

pub fn proofAlloc(
    alloc: std.mem.Allocator,
    key_pair: KeyPair,
    claims: Claims,
    noise: ?[Scheme.noise_length]u8,
) Error![]u8 {
    if (std.mem.findAny(u8, claims.htu, url_forbidden_chars) != null) return error.InvalidDpopUrl;

    const signing_input = try signingInputAlloc(alloc, key_pair, claims);
    defer alloc.free(signing_input);

    const signature = key_pair.sign(signing_input, noise) catch return error.InvalidDpopKey;
    const signature_bytes = signature.toBytes();
    const signature_b64 = try base64UrlAlloc(alloc, &signature_bytes);
    defer alloc.free(signature_b64);
    return std.mem.join(alloc, ".", &.{ signing_input, signature_b64 });
}

fn signingInputAlloc(alloc: std.mem.Allocator, key_pair: KeyPair, claims: Claims) Error![]u8 {
    const header_json = try headerJsonAlloc(alloc, key_pair);
    defer alloc.free(header_json);
    const payload_json = try payloadJsonAlloc(alloc, claims);
    defer alloc.free(payload_json);

    const header_b64 = try base64UrlAlloc(alloc, header_json);
    defer alloc.free(header_b64);
    const payload_b64 = try base64UrlAlloc(alloc, payload_json);
    defer alloc.free(payload_b64);
    return std.mem.join(alloc, ".", &.{ header_b64, payload_b64 });
}

fn headerJsonAlloc(alloc: std.mem.Allocator, key_pair: KeyPair) Error![]u8 {
    const sec1 = key_pair.public_key.toUncompressedSec1();
    var x_text: [coordinate_text_len]u8 = undefined;
    var y_text: [coordinate_text_len]u8 = undefined;
    const header: Header = .{
        .typ = dpop_type,
        .alg = jws_alg,
        .jwk = .{
            .kty = jwk_kty,
            .crv = jwk_crv,
            .x = b64.Encoder.encode(&x_text, sec1[1 .. 1 + coordinate_bytes]),
            .y = b64.Encoder.encode(&y_text, sec1[1 + coordinate_bytes ..]),
        },
    };
    return jsonAlloc(alloc, header);
}

fn payloadJsonAlloc(alloc: std.mem.Allocator, claims: Claims) Error![]u8 {
    const payload: Payload = .{
        .jti = claims.jti,
        .htm = http_method,
        .htu = claims.htu,
        .iat = claims.iat_s,
        .nonce = claims.nonce,
    };
    return jsonAlloc(alloc, payload);
}

fn jsonAlloc(alloc: std.mem.Allocator, value: anytype) Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    const options: std.json.Stringify.Options = .{ .emit_null_optional_fields = false };
    std.json.Stringify.value(value, options, &out.writer) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

fn base64UrlAlloc(alloc: std.mem.Allocator, bytes: []const u8) Error![]u8 {
    const text = try alloc.alloc(u8, b64.Encoder.calcSize(bytes.len));
    _ = b64.Encoder.encode(text, bytes);
    return text;
}
