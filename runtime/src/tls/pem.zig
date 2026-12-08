//! PEM text for TLS: the blocks of certificates and private keys, and the
//! two encrypted forms of a private key that OpenSSL writes. These are the
//! EncryptedPrivateKeyInfo of PKCS#8 under PBES2 with PBKDF2 and AES-CBC
//! (RFC 8018), and the older PEM encryption of `Proc-Type: 4,ENCRYPTED`
//! with AES-CBC and the key derivation of `EVP_BytesToKey`.

const std = @import("std");
const wire = @import("wire.zig");
const Reader = wire.Reader;

pub const Block = struct {
    label: []const u8,
    /// The text between the BEGIN and END lines, headers included.
    body: []const u8,
};

/// Walks the PEM blocks of a text, skipping any text between them.
pub const Iterator = struct {
    rest: []const u8,

    pub fn next(it: *Iterator) error{BadPem}!?Block {
        const b = std.mem.indexOf(u8, it.rest, "-----BEGIN ") orelse return null;
        const after = it.rest[b + 11 ..];
        const label_end = std.mem.indexOf(u8, after, "-----") orelse return error.BadPem;
        const label = after[0..label_end];
        if (std.mem.indexOfAny(u8, label, "\r\n") != null) return error.BadPem;
        const body_start = after[label_end + 5 ..];
        var end_buf: [96]u8 = undefined;
        const end_marker = std.fmt.bufPrint(&end_buf, "-----END {s}-----", .{label}) catch return error.BadPem;
        const e = std.mem.indexOf(u8, body_start, end_marker) orelse return error.BadPem;
        it.rest = body_start[e + end_marker.len ..];
        return .{ .label = label, .body = body_start[0..e] };
    }
};

pub fn iterate(text: []const u8) Iterator {
    return .{ .rest = text };
}

/// True when the text holds a PEM block at all.
pub fn looksLikePem(text: []const u8) bool {
    return std.mem.indexOf(u8, text, "-----BEGIN ") != null;
}

/// Decodes the base64 of a block body, skipping white space. The caller
/// frees the result.
pub fn decodeBody(gpa: std.mem.Allocator, body: []const u8) error{ BadPem, OutOfMemory }![]u8 {
    var clean = try std.ArrayList(u8).initCapacity(gpa, body.len);
    defer clean.deinit(gpa);
    for (body) |ch| switch (ch) {
        ' ', '\t', '\r', '\n' => {},
        else => clean.appendAssumeCapacity(ch),
    };
    const dec = std.base64.standard.Decoder;
    const n = dec.calcSizeForSlice(clean.items) catch return error.BadPem;
    const out = try gpa.alloc(u8, n);
    errdefer gpa.free(out);
    dec.decode(out, clean.items) catch return error.BadPem;
    return out;
}

// ---------------------------------------------------------------------
// Encrypted private keys

pub const KeyError = error{
    BadPem,
    /// The key is encrypted and no password was given.
    PasswordRequired,
    /// The password does not decrypt the key.
    WrongPassword,
    /// The key is encrypted with a scheme other than AES-128-CBC or
    /// AES-256-CBC under PBES2 or the PEM encryption of OpenSSL.
    UnsupportedEncryption,
    OutOfMemory,
};

/// The DER of the first private key of a PEM text, decrypted with
/// `password` when it is encrypted. `label` receives the label of the
/// block whose DER it is. The caller frees the result, which it should
/// zero first.
pub fn privateKeyDer(gpa: std.mem.Allocator, text: []const u8, password: ?[]const u8) KeyError![]u8 {
    var it = iterate(text);
    while (try it.next()) |blk| {
        if (std.mem.eql(u8, blk.label, "EC PARAMETERS")) continue;
        if (std.mem.eql(u8, blk.label, "ENCRYPTED PRIVATE KEY")) {
            const der = try decodeBody(gpa, blk.body);
            defer gpa.free(der);
            const pw = password orelse return error.PasswordRequired;
            return decryptPkcs8(gpa, der, pw);
        }
        if (!std.mem.endsWith(u8, blk.label, "PRIVATE KEY")) continue;
        if (std.mem.indexOf(u8, blk.body, "Proc-Type:") != null) {
            const pw = password orelse return error.PasswordRequired;
            return decryptLegacy(gpa, blk.body, pw);
        }
        return decodeBody(gpa, blk.body);
    }
    return error.BadPem;
}

const oid_pbes2 = "\x2a\x86\x48\x86\xf7\x0d\x01\x05\x0d";
const oid_pbkdf2 = "\x2a\x86\x48\x86\xf7\x0d\x01\x05\x0c";
const oid_hmac_sha1 = "\x2a\x86\x48\x86\xf7\x0d\x02\x07";
const oid_hmac_sha256 = "\x2a\x86\x48\x86\xf7\x0d\x02\x09";
const oid_hmac_sha384 = "\x2a\x86\x48\x86\xf7\x0d\x02\x0a";
const oid_hmac_sha512 = "\x2a\x86\x48\x86\xf7\x0d\x02\x0b";
const oid_aes128_cbc = "\x60\x86\x48\x01\x65\x03\x04\x01\x02";
const oid_aes256_cbc = "\x60\x86\x48\x01\x65\x03\x04\x01\x2a";

/// The largest iteration count of PBKDF2 that a key may ask for, which
/// bounds the work a hostile key file can cause.
const max_iterations = 10_000_000;

fn badPem(_: anyerror) KeyError {
    return error.BadPem;
}

const Prf = enum { sha1, sha256, sha384, sha512 };

fn decryptPkcs8(gpa: std.mem.Allocator, der: []const u8, password: []const u8) KeyError![]u8 {
    var top = Reader.init(der);
    var epki = top.derExpect(0x30) catch |e| return badPem(e);
    var alg = epki.derExpect(0x30) catch |e| return badPem(e);
    const data = (epki.derExpect(0x04) catch |e| return badPem(e)).s;
    const scheme = (alg.derExpect(0x06) catch |e| return badPem(e)).s;
    if (!std.mem.eql(u8, scheme, oid_pbes2)) return error.UnsupportedEncryption;
    var params = alg.derExpect(0x30) catch |e| return badPem(e);
    var kdf = params.derExpect(0x30) catch |e| return badPem(e);
    var enc = params.derExpect(0x30) catch |e| return badPem(e);
    if (!std.mem.eql(u8, (kdf.derExpect(0x06) catch |e| return badPem(e)).s, oid_pbkdf2)) return error.UnsupportedEncryption;
    var kp = kdf.derExpect(0x30) catch |e| return badPem(e);
    const salt = (kp.derExpect(0x04) catch |e| return badPem(e)).s;
    const iter_bytes = kp.derUnsigned() catch |e| return badPem(e);
    if (iter_bytes.len > 4) return error.UnsupportedEncryption;
    var iterations: u32 = 0;
    for (iter_bytes) |b| iterations = (iterations << 8) | b;
    if (iterations == 0 or iterations > max_iterations) return error.UnsupportedEncryption;
    var key_len: ?usize = null;
    if (kp.peekTag() == 0x02) {
        const kl = kp.derUnsigned() catch |e| return badPem(e);
        if (kl.len != 1) return error.UnsupportedEncryption;
        key_len = kl[0];
    }
    var prf: Prf = .sha1;
    if (kp.peekTag() == 0x30) {
        var pa = kp.derExpect(0x30) catch |e| return badPem(e);
        const po = (pa.derExpect(0x06) catch |e| return badPem(e)).s;
        prf = if (std.mem.eql(u8, po, oid_hmac_sha1))
            .sha1
        else if (std.mem.eql(u8, po, oid_hmac_sha256))
            .sha256
        else if (std.mem.eql(u8, po, oid_hmac_sha384))
            .sha384
        else if (std.mem.eql(u8, po, oid_hmac_sha512))
            .sha512
        else
            return error.UnsupportedEncryption;
    }
    const eo = (enc.derExpect(0x06) catch |e| return badPem(e)).s;
    const aes_len: usize = if (std.mem.eql(u8, eo, oid_aes128_cbc))
        16
    else if (std.mem.eql(u8, eo, oid_aes256_cbc))
        32
    else
        return error.UnsupportedEncryption;
    if (key_len) |kl| if (kl != aes_len) return error.BadPem;
    const iv = (enc.derExpect(0x04) catch |e| return badPem(e)).s;
    if (iv.len != 16) return error.BadPem;

    var key: [32]u8 = undefined;
    defer std.crypto.secureZero(u8, &key);
    const k = key[0..aes_len];
    switch (prf) {
        inline else => |p| {
            const H = switch (p) {
                .sha1 => std.crypto.hash.Sha1,
                .sha256 => std.crypto.hash.sha2.Sha256,
                .sha384 => std.crypto.hash.sha2.Sha384,
                .sha512 => std.crypto.hash.sha2.Sha512,
            };
            std.crypto.pwhash.pbkdf2(k, password, salt, iterations, std.crypto.auth.hmac.Hmac(H)) catch return error.UnsupportedEncryption;
        },
    }
    return cbcDecrypt(gpa, k, iv[0..16], data);
}

/// Decrypts AES-CBC with PKCS#7 padding. A padding that does not check
/// out means a wrong password, which is all the format can tell.
fn cbcDecrypt(gpa: std.mem.Allocator, key: []const u8, iv: *const [16]u8, data: []const u8) KeyError![]u8 {
    if (data.len == 0 or data.len % 16 != 0) return error.BadPem;
    const out = try gpa.alloc(u8, data.len);
    errdefer {
        std.crypto.secureZero(u8, out);
        gpa.free(out);
    }
    switch (key.len) {
        inline 16, 32 => |n| {
            const Aes = if (n == 16) std.crypto.core.aes.Aes128 else std.crypto.core.aes.Aes256;
            const ctx = Aes.initDec(key[0..n].*);
            var prev = iv.*;
            var i: usize = 0;
            while (i < data.len) : (i += 16) {
                const c = data[i..][0..16];
                var p: [16]u8 = undefined;
                ctx.decrypt(&p, c);
                for (&p, prev) |*b, v| b.* ^= v;
                out[i..][0..16].* = p;
                prev = c.*;
            }
        },
        else => unreachable,
    }
    const pad = out[out.len - 1];
    if (pad == 0 or pad > 16) return error.WrongPassword;
    for (out[out.len - pad ..]) |b| if (b != pad) return error.WrongPassword;
    const len = out.len - pad;
    // The plain text of a key is DER, whose outer length must fit.
    var r = Reader.init(out[0..len]);
    _ = r.der() catch return error.WrongPassword;
    if (!r.empty()) return error.WrongPassword;
    return gpa.realloc(out, len) catch out[0..len];
}

/// The PEM encryption of OpenSSL: headers, then the base64 of the key
/// encrypted under a key that one round of MD5 derives from the password
/// and the first eight bytes of the IV.
fn decryptLegacy(gpa: std.mem.Allocator, body: []const u8, password: []const u8) KeyError![]u8 {
    var lines = std.mem.splitScalar(u8, body, '\n');
    var dek: ?[]const u8 = null;
    var b64_start: usize = 0;
    var pos: usize = 0;
    var in_headers = true;
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        pos += raw.len + 1;
        if (!in_headers) continue;
        if (line.len == 0) {
            if (dek != null) {
                in_headers = false;
                b64_start = pos;
            }
            continue;
        }
        if (std.mem.startsWith(u8, line, "DEK-Info:")) {
            dek = std.mem.trim(u8, line["DEK-Info:".len..], " \t");
        } else if (std.mem.indexOfScalar(u8, line, ':') == null) {
            // OpenSSL ends the headers with an empty line, and a body
            // that starts right away is read the same.
            in_headers = false;
            b64_start = pos - raw.len - 1;
        }
    }
    const info = dek orelse return error.BadPem;
    const comma = std.mem.indexOfScalar(u8, info, ',') orelse return error.BadPem;
    const cipher = info[0..comma];
    const iv_hex = info[comma + 1 ..];
    const key_len: usize = if (std.ascii.eqlIgnoreCase(cipher, "AES-128-CBC"))
        16
    else if (std.ascii.eqlIgnoreCase(cipher, "AES-256-CBC"))
        32
    else
        return error.UnsupportedEncryption;
    var iv: [16]u8 = undefined;
    if (iv_hex.len != 32) return error.BadPem;
    _ = std.fmt.hexToBytes(&iv, iv_hex) catch return error.BadPem;
    if (b64_start > body.len) return error.BadPem;
    const data = try decodeBody(gpa, body[b64_start..]);
    defer gpa.free(data);

    var key: [48]u8 = undefined;
    defer std.crypto.secureZero(u8, &key);
    var filled: usize = 0;
    var prev: [16]u8 = undefined;
    while (filled < key_len) {
        var h = std.crypto.hash.Md5.init(.{});
        if (filled > 0) h.update(&prev);
        h.update(password);
        h.update(iv[0..8]);
        h.final(&prev);
        @memcpy(key[filled..][0..16], &prev);
        filled += 16;
    }
    return cbcDecrypt(gpa, key[0..key_len], &iv, data);
}

test "PEM blocks iterate with text around them" {
    const text = "junk\n-----BEGIN A-----\nQUJD\n-----END A-----\nmid\n-----BEGIN B C-----\nREVG\n-----END B C-----\n";
    var it = iterate(text);
    const a = (try it.next()).?;
    try std.testing.expectEqualStrings("A", a.label);
    const b = (try it.next()).?;
    try std.testing.expectEqualStrings("B C", b.label);
    const gpa = std.testing.allocator;
    const d = try decodeBody(gpa, b.body);
    defer gpa.free(d);
    try std.testing.expectEqualStrings("DEF", d);
    try std.testing.expect((try it.next()) == null);
}

test "a PEM block without its end line fails" {
    var it = iterate("-----BEGIN A-----\nQUJD\n");
    try std.testing.expectError(error.BadPem, it.next());
}
