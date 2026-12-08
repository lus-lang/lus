//! X.509 certificates for TLS: a strict DER parser, a trust store indexed
//! by subject, and path building and validation after the certificate
//! verifier of BoringSSL (`pki/`, which Chromium shares).
//!
//! A path runs from the leaf through the intermediates the peer sent, in
//! any order, to a certificate of the trust store. The builder tries every
//! issuer whose subject matches, so a chain with extra or misordered
//! certificates still verifies, and a cross-signed intermediate finds the
//! root the store holds. Each step checks the signature, the validity
//! period, the basic constraints and path length, the key usage, the
//! extended key usage of the intermediates, and at the end the name
//! constraints of every authority over the names below it.
//!
//! The parser keeps slices into the DER it reads and copies nothing. A
//! `Cert` lives as long as its bytes.

const std = @import("std");
const wire = @import("wire.zig");
const Reader = wire.Reader;

const Sha256 = std.crypto.hash.sha2.Sha256;
const Sha384 = std.crypto.hash.sha2.Sha384;
const Sha512 = std.crypto.hash.sha2.Sha512;
const rsa = std.crypto.Certificate.rsa;
const ecdsa = std.crypto.sign.ecdsa;
const Ed25519 = std.crypto.sign.Ed25519;

pub const ParseError = error{ BadCertificate, UnsupportedCertificate };

pub const KeyType = enum { rsa, p256, p384, ed25519 };

pub const PublicKey = union(KeyType) {
    rsa: struct { n: []const u8, e: []const u8 },
    p256: []const u8,
    p384: []const u8,
    ed25519: *const [32]u8,

    /// The size of an RSA modulus in bytes, or 0 for other keys.
    pub fn rsaLen(k: PublicKey) usize {
        return switch (k) {
            .rsa => |r| r.n.len,
            else => 0,
        };
    }
};

/// The signature algorithms of certificates and of the handshake. The
/// names follow the SignatureScheme of TLS 1.3.
pub const SigAlg = enum {
    rsa_pkcs1_sha256,
    rsa_pkcs1_sha384,
    rsa_pkcs1_sha512,
    rsa_pss_sha256,
    rsa_pss_sha384,
    rsa_pss_sha512,
    ecdsa_sha256,
    ecdsa_sha384,
    ecdsa_sha512,
    ed25519,
};

pub const KeyUsage = struct {
    pub const digital_signature: u16 = 1 << 0;
    pub const key_encipherment: u16 = 1 << 2;
    pub const key_cert_sign: u16 = 1 << 5;
};

pub const Eku = packed struct {
    server: bool = false,
    client: bool = false,
    any: bool = false,
};

pub const Cert = struct {
    der: []const u8,
    tbs: []const u8,
    sig_alg: SigAlg,
    signature: []const u8,
    version: u8,
    serial: []const u8,
    /// The issuer and subject Names, as whole DER elements.
    issuer: []const u8,
    subject: []const u8,
    not_before: i64,
    not_after: i64,
    spki: []const u8,
    key: PublicKey,
    has_basic_constraints: bool = false,
    is_ca: bool = false,
    path_len: ?u32 = null,
    key_usage: ?u16 = null,
    eku: ?Eku = null,
    /// The contents of the GeneralNames of subjectAltName.
    san: ?[]const u8 = null,
    permitted: ?[]const u8 = null,
    excluded: ?[]const u8 = null,
    ski: ?[]const u8 = null,
    aki: ?[]const u8 = null,

    pub fn selfIssued(c: *const Cert) bool {
        return std.mem.eql(u8, c.issuer, c.subject);
    }
};

// ---------------------------------------------------------------------
// Object identifiers

const oid = struct {
    const rsa_encryption = "\x2a\x86\x48\x86\xf7\x0d\x01\x01\x01";
    const rsa_pss = "\x2a\x86\x48\x86\xf7\x0d\x01\x01\x0a";
    const sha256_rsa = "\x2a\x86\x48\x86\xf7\x0d\x01\x01\x0b";
    const sha384_rsa = "\x2a\x86\x48\x86\xf7\x0d\x01\x01\x0c";
    const sha512_rsa = "\x2a\x86\x48\x86\xf7\x0d\x01\x01\x0d";
    const mgf1 = "\x2a\x86\x48\x86\xf7\x0d\x01\x01\x08";
    const ec_public_key = "\x2a\x86\x48\xce\x3d\x02\x01";
    const p256 = "\x2a\x86\x48\xce\x3d\x03\x01\x07";
    const p384 = "\x2b\x81\x04\x00\x22";
    const ecdsa_sha256 = "\x2a\x86\x48\xce\x3d\x04\x03\x02";
    const ecdsa_sha384 = "\x2a\x86\x48\xce\x3d\x04\x03\x03";
    const ecdsa_sha512 = "\x2a\x86\x48\xce\x3d\x04\x03\x04";
    const ed25519 = "\x2b\x65\x70";
    const sha256 = "\x60\x86\x48\x01\x65\x03\x04\x02\x01";
    const sha384 = "\x60\x86\x48\x01\x65\x03\x04\x02\x02";
    const sha512 = "\x60\x86\x48\x01\x65\x03\x04\x02\x03";
    const common_name = "\x55\x04\x03";
    // Extensions, under 2.5.29.
    const ext_prefix = "\x55\x1d";
    const ext_ski = 14;
    const ext_key_usage = 15;
    const ext_san = 17;
    const ext_basic_constraints = 19;
    const ext_name_constraints = 30;
    const ext_policies = 32;
    const ext_policy_mappings = 33;
    const ext_aki = 35;
    const ext_policy_constraints = 36;
    const ext_eku = 37;
    const ext_inhibit_any_policy = 54;
    const eku_server = "\x2b\x06\x01\x05\x05\x07\x03\x01";
    const eku_client = "\x2b\x06\x01\x05\x05\x07\x03\x02";
    const eku_any = "\x55\x1d\x25\x00";
};

const tag = struct {
    const boolean = 0x01;
    const integer = 0x02;
    const bit_string = 0x03;
    const octet_string = 0x04;
    const null_ = 0x05;
    const oid = 0x06;
    const utf8_string = 0x0c;
    const printable_string = 0x13;
    const ia5_string = 0x16;
    const utc_time = 0x17;
    const generalized_time = 0x18;
    const sequence = 0x30;
    const set = 0x31;
    const ctx0 = 0xa0;
    const ctx1 = 0xa1;
    const ctx2 = 0xa2;
    const ctx3 = 0xa3;
};

// ---------------------------------------------------------------------
// Parsing

fn bad(_: anyerror) ParseError {
    return error.BadCertificate;
}

/// Parses one certificate, which must fill `der` exactly.
pub fn parse(der: []const u8) ParseError!Cert {
    var top = Reader.init(der);
    var cert_seq = top.derExpect(tag.sequence) catch |e| return bad(e);
    top.expectEnd() catch |e| return bad(e);
    const tbs = cert_seq.derWhole(tag.sequence) catch |e| return bad(e);
    const outer_alg = cert_seq.derWhole(tag.sequence) catch |e| return bad(e);
    const sig_bits = bitString(&cert_seq) catch |e| return bad(e);
    cert_seq.expectEnd() catch |e| return bad(e);

    var t = Reader.init(tbs);
    var body = t.derExpect(tag.sequence) catch |e| return bad(e);
    var version: u8 = 1;
    if (body.derOptional(tag.ctx0) catch |e| return bad(e)) |v_wrap| {
        var vw = v_wrap;
        const v = vw.derUnsigned() catch |e| return bad(e);
        vw.expectEnd() catch |e| return bad(e);
        // DER leaves out the default version 1.
        if (v.len != 1 or v[0] == 0 or v[0] > 2) return error.BadCertificate;
        version = v[0] + 1;
    }
    // Serial numbers are positive, but many authorities once issued
    // negative ones, so the raw contents are kept.
    var serial_r = body.derExpect(tag.integer) catch |e| return bad(e);
    const serial = serial_r.bytes(serial_r.len()) catch unreachable;
    if (serial.len == 0 or serial.len > 21) return error.BadCertificate;
    const inner_alg = body.derWhole(tag.sequence) catch |e| return bad(e);
    if (!std.mem.eql(u8, inner_alg, outer_alg)) return error.BadCertificate;
    const issuer = body.derWhole(tag.sequence) catch |e| return bad(e);
    var validity = body.derExpect(tag.sequence) catch |e| return bad(e);
    const not_before = try parseTime(&validity);
    const not_after = try parseTime(&validity);
    validity.expectEnd() catch |e| return bad(e);
    const subject = body.derWhole(tag.sequence) catch |e| return bad(e);
    const spki = body.derWhole(tag.sequence) catch |e| return bad(e);

    var c: Cert = .{
        .der = der,
        .tbs = tbs,
        .sig_alg = try parseSigAlg(outer_alg),
        .signature = sig_bits,
        .version = version,
        .serial = serial,
        .issuer = issuer,
        .subject = subject,
        .not_before = not_before,
        .not_after = not_after,
        .spki = spki,
        .key = try parseSpki(spki),
    };
    // The unique identifiers of version 2 are read past.
    _ = body.derOptional(0x81) catch |e| return bad(e);
    _ = body.derOptional(0x82) catch |e| return bad(e);
    if (body.derOptional(tag.ctx3) catch |e| return bad(e)) |ext_wrap| {
        if (version != 3) return error.BadCertificate;
        var ew = ext_wrap;
        var exts = ew.derExpect(tag.sequence) catch |e| return bad(e);
        ew.expectEnd() catch |e| return bad(e);
        if (exts.empty()) return error.BadCertificate;
        try parseExtensions(&c, &exts);
    }
    body.expectEnd() catch |e| return bad(e);
    return c;
}

/// The contents of a BIT STRING with no unused bits.
fn bitString(r: *Reader) wire.DecodeError![]const u8 {
    var b = try r.derExpect(tag.bit_string);
    const unused = try b.u8_();
    if (unused != 0) return error.DecodeError;
    return b.s;
}

fn digits(s: []const u8) ParseError!u32 {
    var v: u32 = 0;
    for (s) |ch| {
        if (ch < '0' or ch > '9') return error.BadCertificate;
        v = v * 10 + (ch - '0');
    }
    return v;
}

/// Days from 1970-01-01 to a date of the proleptic Gregorian calendar.
pub fn daysFromCivil(y_in: i64, m: u32, d: u32) i64 {
    const y = if (m <= 2) y_in - 1 else y_in;
    const era = @divFloor(y, 400);
    const yoe = y - era * 400;
    const mp: i64 = @intCast((m + 9) % 12);
    const doy = @divFloor(153 * mp + 2, 5) + @as(i64, d) - 1;
    const doe = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
    return era * 146097 + doe - 719468;
}

/// A UTCTime or GeneralizedTime in seconds since 1970. Both must end in Z
/// and carry seconds, as RFC 5280 requires.
fn parseTime(r: *Reader) ParseError!i64 {
    const e = r.der() catch |err| return bad(err);
    const s = e.body.s;
    var year: i64 = undefined;
    var rest: []const u8 = undefined;
    switch (e.tag) {
        tag.utc_time => {
            if (s.len != 13) return error.BadCertificate;
            const yy = try digits(s[0..2]);
            year = if (yy >= 50) 1900 + @as(i64, yy) else 2000 + @as(i64, yy);
            rest = s[2..];
        },
        tag.generalized_time => {
            if (s.len != 15) return error.BadCertificate;
            year = try digits(s[0..4]);
            rest = s[4..];
        },
        else => return error.BadCertificate,
    }
    if (rest[10] != 'Z') return error.BadCertificate;
    const month = try digits(rest[0..2]);
    const day = try digits(rest[2..4]);
    const hour = try digits(rest[4..6]);
    const minute = try digits(rest[6..8]);
    const second = try digits(rest[8..10]);
    if (month < 1 or month > 12 or day < 1 or hour > 23 or minute > 59 or second > 59) return error.BadCertificate;
    const leap = @mod(year, 4) == 0 and (@mod(year, 100) != 0 or @mod(year, 400) == 0);
    const mdays = [_]u32{ 31, if (leap) 29 else 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 };
    if (day > mdays[month - 1]) return error.BadCertificate;
    return daysFromCivil(year, month, day) * 86400 + @as(i64, hour) * 3600 + @as(i64, minute) * 60 + second;
}

/// An AlgorithmIdentifier whose parameters are absent or NULL.
fn optionalNull(r: *Reader) ParseError!void {
    if (r.empty()) return;
    const n = r.derExpect(tag.null_) catch |e| return bad(e);
    if (!n.empty()) return error.BadCertificate;
    r.expectEnd() catch |e| return bad(e);
}

fn hashOid(r: *Reader) ParseError![]const u8 {
    var alg = r.derExpect(tag.sequence) catch |e| return bad(e);
    const o = (alg.derExpect(tag.oid) catch |e| return bad(e)).s;
    try optionalNull(&alg);
    return o;
}

/// Reads the parameters of RSASSA-PSS. Only the forms that TLS 1.3 also
/// uses verify: SHA-256, SHA-384, or SHA-512, MGF1 with the same hash, and
/// a salt as long as the hash, as the verifier of Chromium accepts.
fn parsePssParams(r: *Reader) ParseError!SigAlg {
    var p = r.derExpect(tag.sequence) catch |e| return bad(e);
    r.expectEnd() catch |e| return bad(e);
    var hw = (p.derOptional(tag.ctx0) catch |e| return bad(e)) orelse return error.UnsupportedCertificate;
    const h = try hashOid(&hw);
    hw.expectEnd() catch |e| return bad(e);
    var mw = (p.derOptional(tag.ctx1) catch |e| return bad(e)) orelse return error.UnsupportedCertificate;
    var mgf = mw.derExpect(tag.sequence) catch |e| return bad(e);
    mw.expectEnd() catch |e| return bad(e);
    const mo = (mgf.derExpect(tag.oid) catch |e| return bad(e)).s;
    if (!std.mem.eql(u8, mo, oid.mgf1)) return error.UnsupportedCertificate;
    const mh = try hashOid(&mgf);
    mgf.expectEnd() catch |e| return bad(e);
    if (!std.mem.eql(u8, h, mh)) return error.UnsupportedCertificate;
    var sw = (p.derOptional(tag.ctx2) catch |e| return bad(e)) orelse return error.UnsupportedCertificate;
    const salt = sw.derUnsigned() catch |e| return bad(e);
    sw.expectEnd() catch |e| return bad(e);
    if (p.derOptional(0xa3) catch |e| return bad(e)) |tw| {
        var t = tw;
        const tr = t.derUnsigned() catch |e| return bad(e);
        if (tr.len != 1 or tr[0] != 1) return error.UnsupportedCertificate;
    }
    p.expectEnd() catch |e| return bad(e);
    if (salt.len != 1) return error.UnsupportedCertificate;
    if (std.mem.eql(u8, h, oid.sha256) and salt[0] == 32) return .rsa_pss_sha256;
    if (std.mem.eql(u8, h, oid.sha384) and salt[0] == 48) return .rsa_pss_sha384;
    if (std.mem.eql(u8, h, oid.sha512) and salt[0] == 64) return .rsa_pss_sha512;
    return error.UnsupportedCertificate;
}

fn parseSigAlg(alg_der: []const u8) ParseError!SigAlg {
    var r = Reader.init(alg_der);
    var a = r.derExpect(tag.sequence) catch |e| return bad(e);
    const o = (a.derExpect(tag.oid) catch |e| return bad(e)).s;
    if (std.mem.eql(u8, o, oid.rsa_pss)) return parsePssParams(&a);
    const alg: SigAlg = if (std.mem.eql(u8, o, oid.sha256_rsa))
        .rsa_pkcs1_sha256
    else if (std.mem.eql(u8, o, oid.sha384_rsa))
        .rsa_pkcs1_sha384
    else if (std.mem.eql(u8, o, oid.sha512_rsa))
        .rsa_pkcs1_sha512
    else if (std.mem.eql(u8, o, oid.ecdsa_sha256))
        .ecdsa_sha256
    else if (std.mem.eql(u8, o, oid.ecdsa_sha384))
        .ecdsa_sha384
    else if (std.mem.eql(u8, o, oid.ecdsa_sha512))
        .ecdsa_sha512
    else if (std.mem.eql(u8, o, oid.ed25519))
        .ed25519
    else
        return error.UnsupportedCertificate;
    switch (alg) {
        // RFC 4055 asks for NULL parameters, and many issuers leave them
        // out, which BoringSSL accepts too.
        .rsa_pkcs1_sha256, .rsa_pkcs1_sha384, .rsa_pkcs1_sha512 => try optionalNull(&a),
        else => a.expectEnd() catch |e| return bad(e),
    }
    return alg;
}

/// The public key of a SubjectPublicKeyInfo.
pub fn parseSpki(spki: []const u8) ParseError!PublicKey {
    var r = Reader.init(spki);
    var s = r.derExpect(tag.sequence) catch |e| return bad(e);
    var alg = s.derExpect(tag.sequence) catch |e| return bad(e);
    const bits = bitString(&s) catch |e| return bad(e);
    s.expectEnd() catch |e| return bad(e);
    const o = (alg.derExpect(tag.oid) catch |e| return bad(e)).s;
    if (std.mem.eql(u8, o, oid.rsa_encryption)) {
        try optionalNull(&alg);
        var k = Reader.init(bits);
        var seq = k.derExpect(tag.sequence) catch |e| return bad(e);
        k.expectEnd() catch |e| return bad(e);
        const n = seq.derUnsigned() catch |e| return bad(e);
        const e = seq.derUnsigned() catch |err| return bad(err);
        seq.expectEnd() catch |err| return bad(err);
        if (n.len != 256 and n.len != 384 and n.len != 512) return error.UnsupportedCertificate;
        _ = rsa.PublicKey.fromBytes(e, n) catch return error.BadCertificate;
        return .{ .rsa = .{ .n = n, .e = e } };
    }
    if (std.mem.eql(u8, o, oid.ec_public_key)) {
        const curve = (alg.derExpect(tag.oid) catch |e| return bad(e)).s;
        alg.expectEnd() catch |e| return bad(e);
        if (std.mem.eql(u8, curve, oid.p256)) {
            if (bits.len != 65 or bits[0] != 4) return error.UnsupportedCertificate;
            return .{ .p256 = bits };
        }
        if (std.mem.eql(u8, curve, oid.p384)) {
            if (bits.len != 97 or bits[0] != 4) return error.UnsupportedCertificate;
            return .{ .p384 = bits };
        }
        return error.UnsupportedCertificate;
    }
    if (std.mem.eql(u8, o, oid.ed25519)) {
        alg.expectEnd() catch |e| return bad(e);
        if (bits.len != 32) return error.BadCertificate;
        return .{ .ed25519 = bits[0..32] };
    }
    return error.UnsupportedCertificate;
}

fn parseExtensions(c: *Cert, exts: *Reader) ParseError!void {
    var seen: u64 = 0;
    while (!exts.empty()) {
        var ext = exts.derExpect(tag.sequence) catch |e| return bad(e);
        const id = (ext.derExpect(tag.oid) catch |e| return bad(e)).s;
        var critical = false;
        if (ext.peekTag() == tag.boolean) {
            critical = ext.derBool() catch |e| return bad(e);
            // DER leaves out the default value FALSE.
            if (!critical) return error.BadCertificate;
        }
        var value = ext.derExpect(tag.octet_string) catch |e| return bad(e);
        ext.expectEnd() catch |e| return bad(e);
        const known = id.len == 3 and std.mem.eql(u8, id[0..2], oid.ext_prefix);
        if (!known) {
            if (critical) return error.UnsupportedCertificate;
            continue;
        }
        const n = id[2];
        if (n < 64) {
            const bit = @as(u64, 1) << @intCast(n);
            if (seen & bit != 0) return error.BadCertificate;
            seen |= bit;
        }
        switch (n) {
            oid.ext_basic_constraints => {
                var bc = value.derExpect(tag.sequence) catch |e| return bad(e);
                value.expectEnd() catch |e| return bad(e);
                c.has_basic_constraints = true;
                if (bc.peekTag() == tag.boolean) {
                    c.is_ca = bc.derBool() catch |e| return bad(e);
                    if (!c.is_ca) return error.BadCertificate;
                }
                if (!bc.empty()) {
                    const pl = bc.derUnsigned() catch |e| return bad(e);
                    if (pl.len > 1) return error.UnsupportedCertificate;
                    c.path_len = pl[0];
                }
                bc.expectEnd() catch |e| return bad(e);
            },
            oid.ext_key_usage => {
                var b = value.derExpect(tag.bit_string) catch |e| return bad(e);
                value.expectEnd() catch |e| return bad(e);
                const unused = b.u8_() catch |e| return bad(e);
                if (unused > 7 or b.empty()) return error.BadCertificate;
                var ku: u16 = 0;
                for (b.s, 0..) |byte, i| {
                    if (i >= 2) {
                        if (byte != 0) return error.UnsupportedCertificate;
                        continue;
                    }
                    // Bit 0 of the ASN.1 string is the high bit of its
                    // first byte.
                    const rev = @bitReverse(byte);
                    ku |= @as(u16, rev) << @intCast(8 * i);
                }
                if (ku == 0) return error.BadCertificate;
                c.key_usage = ku;
            },
            oid.ext_eku => {
                var seq = value.derExpect(tag.sequence) catch |e| return bad(e);
                value.expectEnd() catch |e| return bad(e);
                if (seq.empty()) return error.BadCertificate;
                var eku: Eku = .{};
                while (!seq.empty()) {
                    const p = (seq.derExpect(tag.oid) catch |e| return bad(e)).s;
                    if (std.mem.eql(u8, p, oid.eku_server)) eku.server = true;
                    if (std.mem.eql(u8, p, oid.eku_client)) eku.client = true;
                    if (std.mem.eql(u8, p, oid.eku_any)) eku.any = true;
                }
                c.eku = eku;
            },
            oid.ext_san => {
                const gn = value.derExpect(tag.sequence) catch |e| return bad(e);
                value.expectEnd() catch |e| return bad(e);
                if (gn.empty()) return error.BadCertificate;
                try checkGeneralNames(gn.s);
                c.san = gn.s;
            },
            oid.ext_name_constraints => {
                var nc = value.derExpect(tag.sequence) catch |e| return bad(e);
                value.expectEnd() catch |e| return bad(e);
                if (nc.derOptional(0xa0) catch |e| return bad(e)) |p| c.permitted = p.s;
                if (nc.derOptional(0xa1) catch |e| return bad(e)) |x| c.excluded = x.s;
                nc.expectEnd() catch |e| return bad(e);
                if (c.permitted == null and c.excluded == null) return error.BadCertificate;
            },
            oid.ext_ski => {
                const k = value.derExpect(tag.octet_string) catch |e| return bad(e);
                value.expectEnd() catch |e| return bad(e);
                c.ski = k.s;
            },
            oid.ext_aki => {
                var a = value.derExpect(tag.sequence) catch |e| return bad(e);
                value.expectEnd() catch |e| return bad(e);
                if (a.derOptional(0x80) catch |e| return bad(e)) |k| c.aki = k.s;
            },
            // Policies are read past. A path is valid under any policy,
            // which is what the verifier of a TLS client asks for.
            oid.ext_policies, oid.ext_policy_mappings, oid.ext_policy_constraints, oid.ext_inhibit_any_policy => {},
            else => if (critical) return error.UnsupportedCertificate,
        }
    }
}

/// A GeneralName of a subjectAltName or a name constraint.
pub const GeneralName = struct {
    kind: Kind,
    value: []const u8,

    pub const Kind = enum { other, email, dns, directory, uri, ip, unknown };
};

fn generalNameKind(t: u8) GeneralName.Kind {
    return switch (t) {
        0xa0 => .other,
        0x81 => .email,
        0x82 => .dns,
        0xa4 => .directory,
        0x86 => .uri,
        0x87 => .ip,
        else => .unknown,
    };
}

pub const NameIter = struct {
    r: Reader,

    pub fn next(it: *NameIter) ?GeneralName {
        if (it.r.empty()) return null;
        const e = it.r.der() catch return null;
        return .{ .kind = generalNameKind(e.tag), .value = e.body.s };
    }
};

pub fn names(seq_contents: []const u8) NameIter {
    return .{ .r = Reader.init(seq_contents) };
}

fn checkGeneralNames(s: []const u8) ParseError!void {
    var r = Reader.init(s);
    while (!r.empty()) {
        const e = r.der() catch |err| return bad(err);
        switch (generalNameKind(e.tag)) {
            .dns, .email, .uri => for (e.body.s) |ch| if (ch < 0x20 or ch > 0x7e) return error.BadCertificate,
            .ip => if (e.body.s.len != 4 and e.body.s.len != 16) return error.BadCertificate,
            else => {},
        }
    }
}

/// The value of the most specific common name of a subject, when it is a
/// string type that a host name can be.
pub fn commonName(subject: []const u8) ?[]const u8 {
    var r = Reader.init(subject);
    var seq = r.derExpect(tag.sequence) catch return null;
    var found: ?[]const u8 = null;
    while (!seq.empty()) {
        var set = seq.derExpect(tag.set) catch return null;
        while (!set.empty()) {
            var atv = set.derExpect(tag.sequence) catch return null;
            const t = (atv.derExpect(tag.oid) catch return null).s;
            const v = atv.der() catch return null;
            if (!std.mem.eql(u8, t, oid.common_name)) continue;
            switch (v.tag) {
                tag.utf8_string, tag.printable_string, tag.ia5_string => found = v.body.s,
                else => {},
            }
        }
    }
    return found;
}

// ---------------------------------------------------------------------
// Signatures

pub fn hashLen(alg: SigAlg) usize {
    return switch (alg) {
        .rsa_pkcs1_sha256, .rsa_pss_sha256, .ecdsa_sha256 => 32,
        .rsa_pkcs1_sha384, .rsa_pss_sha384, .ecdsa_sha384 => 48,
        .rsa_pkcs1_sha512, .rsa_pss_sha512, .ecdsa_sha512 => 64,
        .ed25519 => 0,
    };
}

/// True when `sig` is a valid signature of `msg` by `key` under `alg`.
/// An ECDSA signature is DER, as X.509 and TLS carry it.
pub fn verifySignature(key: PublicKey, alg: SigAlg, msg: []const u8, sig: []const u8) bool {
    switch (alg) {
        inline .rsa_pkcs1_sha256, .rsa_pkcs1_sha384, .rsa_pkcs1_sha512, .rsa_pss_sha256, .rsa_pss_sha384, .rsa_pss_sha512 => |a| {
            const k = switch (key) {
                .rsa => |r| r,
                else => return false,
            };
            const H = comptime hashOf(a);
            const pss = comptime std.mem.startsWith(u8, @tagName(a), "rsa_pss");
            const pk = rsa.PublicKey.fromBytes(k.e, k.n) catch return false;
            return switch (k.n.len) {
                inline 256, 384, 512 => |len| blk: {
                    if (sig.len != len) break :blk false;
                    if (pss) {
                        rsa.PSSSignature.verify(len, sig[0..len], msg, pk, H) catch break :blk false;
                    } else {
                        rsa.PKCS1v1_5Signature.verify(len, sig[0..len], msg, pk, H) catch break :blk false;
                    }
                    break :blk true;
                },
                else => false,
            };
        },
        inline .ecdsa_sha256, .ecdsa_sha384, .ecdsa_sha512 => |a| {
            const H = comptime hashOf(a);
            switch (key) {
                inline .p256, .p384 => |point, curve| {
                    const C = if (curve == .p256) std.crypto.ecc.P256 else std.crypto.ecc.P384;
                    const S = ecdsa.Ecdsa(C, H);
                    const pk = S.PublicKey.fromSec1(point) catch return false;
                    const s = S.Signature.fromDer(sig) catch return false;
                    s.verify(msg, pk) catch return false;
                    return true;
                },
                else => return false,
            }
        },
        .ed25519 => {
            const k = switch (key) {
                .ed25519 => |k| k,
                else => return false,
            };
            if (sig.len != 64) return false;
            const pk = Ed25519.PublicKey.fromBytes(k.*) catch return false;
            Ed25519.Signature.fromBytes(sig[0..64].*).verifyStrict(msg, pk) catch return false;
            return true;
        },
    }
}

fn hashOf(comptime a: SigAlg) type {
    return switch (hashLen(a)) {
        32 => Sha256,
        48 => Sha384,
        64 => Sha512,
        else => unreachable,
    };
}

/// A process-wide cache of signatures that verified, keyed by a hash of
/// the key, the algorithm, the message, and the signature. A client that
/// connects again to a server sees the same chain, whose signatures then
/// cost one hash each. Only successes are kept, so the cache never turns
/// a bad signature into a good one, and a collision of SHA-256 would be
/// needed to fool it.
const SigCache = struct {
    const slots = 512;
    keys: [slots][32]u8 = undefined,
    used: [slots]bool = @splat(false),
    lock: std.atomic.Mutex = .unlocked,

    fn digest(c: *const Cert, issuer_spki: []const u8) [32]u8 {
        var h = Sha256.init(.{});
        var len: [8]u8 = undefined;
        for ([_][]const u8{ issuer_spki, c.tbs, c.signature }) |part| {
            std.mem.writeInt(u64, &len, part.len, .little);
            h.update(&len);
            h.update(part);
        }
        h.update(&.{@backingInt(c.sig_alg)});
        return h.finalResult();
    }

    fn acquire(s: *SigCache) void {
        while (!s.lock.tryLock()) std.atomic.spinLoopHint();
    }

    fn has(s: *SigCache, d: *const [32]u8) bool {
        const i = std.mem.readInt(u32, d[0..4], .little) % slots;
        s.acquire();
        defer s.lock.unlock();
        return s.used[i] and std.mem.eql(u8, &s.keys[i], d);
    }

    fn put(s: *SigCache, d: *const [32]u8) void {
        const i = std.mem.readInt(u32, d[0..4], .little) % slots;
        s.acquire();
        defer s.lock.unlock();
        s.keys[i] = d.*;
        s.used[i] = true;
    }
};

var sig_cache: SigCache = .{};

/// True when the certificate `c` carries a valid signature by `issuer`.
pub fn signedBy(c: *const Cert, issuer: *const Cert) bool {
    const d = SigCache.digest(c, issuer.spki);
    if (sig_cache.has(&d)) return true;
    if (!verifySignature(issuer.key, c.sig_alg, c.tbs, c.signature)) return false;
    sig_cache.put(&d);
    return true;
}

// ---------------------------------------------------------------------
// The trust store

/// A set of trusted certificates, indexed by the hash of their subject so
/// that finding the issuers of a certificate costs one lookup. Each
/// certificate keeps its own copy of its DER.
pub const Store = struct {
    gpa: std.mem.Allocator,
    certs: std.ArrayList(Cert) = .empty,
    by_subject: std.AutoHashMapUnmanaged(u64, std.ArrayList(u32)) = .empty,

    pub fn init(gpa: std.mem.Allocator) Store {
        return .{ .gpa = gpa };
    }

    pub fn deinit(s: *Store) void {
        for (s.certs.items) |c| s.gpa.free(c.der);
        s.certs.deinit(s.gpa);
        var it = s.by_subject.valueIterator();
        while (it.next()) |l| l.deinit(s.gpa);
        s.by_subject.deinit(s.gpa);
    }

    pub fn count(s: *const Store) usize {
        return s.certs.items.len;
    }

    /// Adds the certificate `der`. A certificate already in the store is
    /// not added twice.
    pub fn addDer(s: *Store, der: []const u8) (ParseError || error{OutOfMemory})!void {
        _ = try parse(der);
        if (s.find(der) != null) return;
        const copy = try s.gpa.dupe(u8, der);
        errdefer s.gpa.free(copy);
        const c = parse(copy) catch unreachable;
        const gop = try s.by_subject.getOrPut(s.gpa, nameHash(c.subject));
        if (!gop.found_existing) gop.value_ptr.* = .empty;
        try gop.value_ptr.append(s.gpa, @intCast(s.certs.items.len));
        try s.certs.append(s.gpa, c);
    }

    /// The certificates whose subject is `name`.
    pub fn bySubject(s: *const Store, name: []const u8) []const u32 {
        const l = s.by_subject.getPtr(nameHash(name)) orelse return &.{};
        return l.items;
    }

    /// The index of the certificate with exactly the bytes `der`.
    pub fn find(s: *const Store, der: []const u8) ?u32 {
        const c = parse(der) catch return null;
        for (s.bySubject(c.subject)) |i| {
            if (std.mem.eql(u8, s.certs.items[i].der, der)) return i;
        }
        return null;
    }
};

fn nameHash(name: []const u8) u64 {
    return std.hash.Wyhash.hash(0x6c75732d78353039, name);
}

// ---------------------------------------------------------------------
// Path validation

pub const Purpose = enum { server, client };

pub const Options = struct {
    /// The time to check validity periods at, in seconds since 1970.
    now: i64,
    /// The name of the peer: a DNS name or an IP address literal. Null
    /// skips the check of the name.
    host: ?[]const u8 = null,
    purpose: Purpose = .server,
};

/// Why a chain did not verify, from the least to the most specific, so
/// that the most specific reason of all the paths tried is the one shown.
pub const Failure = enum(u8) {
    untrusted,
    malformed,
    unsupported,
    bad_signature,
    expired,
    not_yet_valid,
    not_ca,
    path_length,
    key_usage,
    extended_key_usage,
    name_constraints,
    too_many_certificates,
    name_mismatch,

    pub fn text(f: Failure) []const u8 {
        return switch (f) {
            .untrusted => "the certificate is not issued by a trusted authority",
            .malformed => "the certificate is malformed",
            .unsupported => "the certificate uses an unsupported algorithm or extension",
            .bad_signature => "a signature of the chain is invalid",
            .expired => "the certificate has expired",
            .not_yet_valid => "the certificate is not yet valid",
            .not_ca => "an issuer of the chain is not a certificate authority",
            .path_length => "the chain is longer than an issuer allows",
            .key_usage => "the key usage of a certificate does not allow its use",
            .extended_key_usage => "the extended key usage of a certificate does not allow its use",
            .name_constraints => "a name of the chain is outside the constraints of an issuer",
            .too_many_certificates => "the chain has too many certificates",
            .name_mismatch => "the certificate is not valid for this name",
        };
    }
};

/// The longest path: the leaf, at most 8 intermediates, and the root.
const max_depth = 10;
/// How many issuers the builder may try, which bounds the work of a chain
/// built to make path building slow.
const max_steps = 200;

const Builder = struct {
    peer: []const Cert,
    store: *const Store,
    opts: Options,
    path: [max_depth]*const Cert = undefined,
    used: [max_depth]usize = undefined,
    steps: usize = 0,
    worst: Failure = .untrusted,

    fn note(b: *Builder, f: Failure) void {
        if (@backingInt(f) > @backingInt(b.worst)) b.worst = f;
    }

    fn timeOk(b: *Builder, c: *const Cert) bool {
        if (b.opts.now < c.not_before) {
            b.note(.not_yet_valid);
            return false;
        }
        if (b.opts.now > c.not_after) {
            b.note(.expired);
            return false;
        }
        return true;
    }

    /// The checks of an issuer at `depth`, which signs `depth - 1`
    /// certificates below it, of which `below_ca` are intermediates that
    /// are not self-issued.
    fn issuerOk(b: *Builder, c: *const Cert, below_ca: usize, anchor: bool) bool {
        if (!b.timeOk(c)) return false;
        // A root of version 1 has no extensions, and only a trust anchor
        // may be one.
        if (!(anchor and c.version < 3)) {
            if (!c.is_ca) {
                b.note(.not_ca);
                return false;
            }
        }
        if (c.key_usage) |ku| if (ku & KeyUsage.key_cert_sign == 0) {
            b.note(.key_usage);
            return false;
        };
        if (c.path_len) |pl| if (below_ca > pl) {
            b.note(.path_length);
            return false;
        };
        // The verifier of Chromium also asks an intermediate that lists
        // extended key usages to list the one of the leaf. A root is left
        // alone, as its trust is the store's to decide.
        if (!anchor) if (c.eku) |e| if (!ekuAllows(e, b.opts.purpose)) {
            b.note(.extended_key_usage);
            return false;
        };
        return true;
    }

    fn inPath(b: *Builder, depth: usize, c: *const Cert) bool {
        for (b.path[0 .. depth + 1]) |p| {
            if (std.mem.eql(u8, p.subject, c.subject) and std.mem.eql(u8, p.spki, c.spki)) return true;
        }
        return false;
    }

    /// Extends the path whose last certificate sits at `depth` until it
    /// reaches a trust anchor. Returns true for a complete valid path.
    fn extend(b: *Builder, depth: usize) bool {
        const cur = b.path[depth];
        // A certificate of the peer that the store holds is an anchor. A
        // leaf counts as one only when it signs itself, the rule of
        // mbedTLS for a certificate trusted locally, so a store can hold
        // the self-signed certificate of one server.
        if (b.store.find(cur.der) != null) {
            if (depth > 0) return b.finish(depth);
            if (cur.selfIssued() and signedBy(cur, cur)) return b.finish(depth);
        }
        if (depth + 1 >= max_depth) {
            b.note(.too_many_certificates);
            return false;
        }
        var below_ca: usize = 0;
        for (b.path[1 .. depth + 1]) |p| {
            if (!p.selfIssued()) below_ca += 1;
        }
        // The roots come first: a path that ends at a root of the store
        // is the shortest that can verify.
        for (b.store.bySubject(cur.issuer)) |i| {
            const cand = &b.store.certs.items[i];
            if (!std.mem.eql(u8, cand.subject, cur.issuer)) continue;
            if (!b.step()) return false;
            if (!akiMatches(cur, cand)) continue;
            if (!signedBy(cur, cand)) {
                b.note(.bad_signature);
                continue;
            }
            if (!b.issuerOk(cand, below_ca, true)) continue;
            b.path[depth + 1] = cand;
            if (b.finish(depth + 1)) return true;
        }
        for (b.peer[1..]) |*cand| {
            if (!std.mem.eql(u8, cand.subject, cur.issuer)) continue;
            if (b.inPath(depth, cand)) continue;
            if (!b.step()) return false;
            if (!akiMatches(cur, cand)) continue;
            if (!signedBy(cur, cand)) {
                b.note(.bad_signature);
                continue;
            }
            const anchor = b.store.find(cand.der) != null;
            if (!b.issuerOk(cand, below_ca, anchor)) continue;
            b.path[depth + 1] = cand;
            if (anchor) {
                if (b.finish(depth + 1)) return true;
                continue;
            }
            if (b.extend(depth + 1)) return true;
        }
        return false;
    }

    fn step(b: *Builder) bool {
        b.steps += 1;
        if (b.steps > max_steps) {
            b.note(.too_many_certificates);
            return false;
        }
        return true;
    }

    /// The checks of a whole path that ends in an anchor at `top`: the
    /// name constraints of each authority over the names below it.
    fn finish(b: *Builder, top: usize) bool {
        var i: usize = 1;
        while (i <= top) : (i += 1) {
            const ca = b.path[i];
            if (ca.permitted == null and ca.excluded == null) continue;
            var j: usize = 0;
            while (j < i) : (j += 1) {
                const sub = b.path[j];
                // A self-issued intermediate is outside the constraints
                // of RFC 5280, section 6.1.3, but the leaf never is.
                if (j > 0 and sub.selfIssued()) continue;
                if (!constraintsAllow(ca, sub, j == 0)) {
                    b.note(.name_constraints);
                    return false;
                }
            }
        }
        return true;
    }
};

fn ekuAllows(e: Eku, purpose: Purpose) bool {
    return e.any or switch (purpose) {
        .server => e.server,
        .client => e.client,
    };
}

/// False when the authority key identifier of `c` names another key than
/// the subject key identifier of `issuer`. Either may be missing.
fn akiMatches(c: *const Cert, issuer: *const Cert) bool {
    const a = c.aki orelse return true;
    const s = issuer.ski orelse return true;
    return std.mem.eql(u8, a, s);
}

/// Verifies the chain `peer`, the leaf first and the certificates that may
/// help build a path after it, against the trust anchors of `store`.
/// Returns null when it verifies, or the most specific reason it does not.
pub fn verify(peer: []const Cert, store: *const Store, opts: Options) ?Failure {
    if (peer.len == 0) return .untrusted;
    if (peer.len > 32) return .too_many_certificates;
    const leaf = &peer[0];
    var b: Builder = .{ .peer = peer, .store = store, .opts = opts };
    if (!b.timeOk(leaf)) return b.worst;
    if (leaf.key_usage) |ku| if (ku & KeyUsage.digital_signature == 0) return .key_usage;
    if (leaf.eku) |e| if (!ekuAllows(e, opts.purpose)) return .extended_key_usage;
    b.path[0] = leaf;
    if (!b.extend(0)) return b.worst;
    if (opts.host) |h| if (!matchesHost(leaf, h)) return .name_mismatch;
    return null;
}

// ---------------------------------------------------------------------
// Names

fn lower(ch: u8) u8 {
    return std.ascii.toLower(ch);
}

fn eqlNoCase(a: []const u8, b: []const u8) bool {
    return std.ascii.eqlIgnoreCase(a, b);
}

/// Parses an IPv4 or IPv6 literal into `out`, returning its length.
pub fn parseIp(s: []const u8, out: *[16]u8) ?usize {
    if (std.Io.net.IpAddress.parse(s, 0)) |a| switch (a) {
        .ip4 => |v| {
            out[0..4].* = v.bytes;
            return 4;
        },
        .ip6 => |v| {
            out.* = v.bytes;
            return 16;
        },
    } else |_| return null;
}

/// True when the DNS name `pattern` of a certificate matches `host`. A
/// wildcard stands for the whole leftmost label of a name with at least
/// three labels, as the verifiers of browsers require.
pub fn dnsMatches(pattern_in: []const u8, host_in: []const u8) bool {
    var pattern = pattern_in;
    var host = host_in;
    // One trailing dot marks an absolute name and changes nothing.
    if (host.len > 0 and host[host.len - 1] == '.') host = host[0 .. host.len - 1];
    if (pattern.len > 0 and pattern[pattern.len - 1] == '.') pattern = pattern[0 .. pattern.len - 1];
    if (pattern.len == 0 or host.len == 0) return false;
    if (std.mem.startsWith(u8, pattern, "*.")) {
        const rest = pattern[1..];
        // The rest must hold at least two labels.
        if (std.mem.indexOfScalar(u8, rest[1..], '.') == null) return false;
        if (std.mem.indexOfScalar(u8, rest, '*') != null) return false;
        const dot = std.mem.indexOfScalar(u8, host, '.') orelse return false;
        if (dot == 0) return false;
        return eqlNoCase(host[dot..], rest);
    }
    if (std.mem.indexOfScalar(u8, pattern, '*') != null) return false;
    return eqlNoCase(pattern, host);
}

/// True when the leaf `c` is valid for `host`, a DNS name or an IP
/// literal. A certificate whose subjectAltName holds no DNS name and no
/// address falls back to its common name, as OpenSSL and BoringSSL do.
pub fn matchesHost(c: *const Cert, host: []const u8) bool {
    var ip: [16]u8 = undefined;
    const ip_len = parseIp(host, &ip);
    var had_names = false;
    if (c.san) |san| {
        var it = names(san);
        while (it.next()) |n| switch (n.kind) {
            .dns => {
                had_names = true;
                if (ip_len == null and dnsMatches(n.value, host)) return true;
            },
            .ip => {
                had_names = true;
                if (ip_len) |l| if (std.mem.eql(u8, n.value, ip[0..l])) return true;
            },
            else => {},
        };
    }
    if (had_names or ip_len != null) return false;
    const cn = commonName(c.subject) orelse return false;
    return dnsMatches(cn, host);
}

/// True when the DNS name `name` lies in the subtree `base` of a name
/// constraint. A base with a leading dot names only the names below it.
/// For a wildcard name, `whole` asks that every name it covers lies in
/// the subtree, and otherwise that one may.
fn dnsInSubtree(name_in: []const u8, base_in: []const u8, whole: bool) bool {
    var name = name_in;
    var base = base_in;
    if (base.len == 0) return true;
    if (name.len > 0 and name[name.len - 1] == '.') name = name[0 .. name.len - 1];
    if (base[base.len - 1] == '.') base = base[0 .. base.len - 1];
    const below_only = base.len > 0 and base[0] == '.';
    if (below_only) base = base[1..];
    if (std.mem.startsWith(u8, name, "*.")) {
        const rest = name[2..];
        // The names the wildcard covers lie below `rest`.
        if (suffixLabel(rest, base) or eqlNoCase(rest, base)) return true;
        // Some of them may lie inside a base that is below `rest`.
        if (!whole and suffixLabel(base, rest)) {
            const label_end = base.len - rest.len - 1;
            return std.mem.indexOfScalar(u8, base[0..label_end], '.') == null;
        }
        return false;
    }
    if (eqlNoCase(name, base)) return !below_only;
    return suffixLabel(name, base);
}

/// True when `name` ends with `.` followed by `base`.
fn suffixLabel(name: []const u8, base: []const u8) bool {
    if (name.len <= base.len) return false;
    if (name[name.len - base.len - 1] != '.') return false;
    return eqlNoCase(name[name.len - base.len ..], base);
}

fn ipInSubtree(ip: []const u8, base: []const u8) bool {
    if (base.len != ip.len * 2) return false;
    const addr = base[0..ip.len];
    const mask = base[ip.len..];
    for (ip, addr, mask) |a, b, m| if (a & m != b & m) return false;
    return true;
}

/// True when the mailbox `name` lies in the subtree `base`: a whole
/// mailbox, the mailboxes of one host, or those of every host below a
/// domain with a leading dot.
fn emailInSubtree(name: []const u8, base: []const u8) bool {
    const at = std.mem.lastIndexOfScalar(u8, name, '@') orelse return false;
    if (std.mem.indexOfScalar(u8, base, '@') != null) {
        const bat = std.mem.lastIndexOfScalar(u8, base, '@').?;
        return std.mem.eql(u8, name[0..at], base[0..bat]) and eqlNoCase(name[at + 1 ..], base[bat + 1 ..]);
    }
    const host = name[at + 1 ..];
    if (base.len > 0 and base[0] == '.') return suffixLabel(host, base[1..]);
    return eqlNoCase(host, base);
}

const SubtreeKinds = packed struct { dns: bool = false, ip: bool = false, email: bool = false, other: bool = false };

/// The kinds of names that a list of GeneralSubtrees constrains. A kind
/// this verifier does not check sets `other`.
fn subtreeKinds(trees: []const u8) ?SubtreeKinds {
    var out: SubtreeKinds = .{};
    var r = Reader.init(trees);
    while (!r.empty()) {
        var st = r.derExpect(tag.sequence) catch return null;
        const e = st.der() catch return null;
        // A minimum other than the default and any maximum are not used
        // by RFC 5280, and a constraint with them is refused.
        if (!st.empty()) return null;
        switch (generalNameKind(e.tag)) {
            .dns => out.dns = true,
            .ip => {
                if (e.body.s.len != 8 and e.body.s.len != 32) return null;
                out.ip = true;
            },
            .email => out.email = true,
            // Directory names are left to the issuer, as in Go.
            .directory => {},
            else => out.other = true,
        }
    }
    return out;
}

fn anyInSubtrees(trees: []const u8, kind: GeneralName.Kind, value: []const u8, whole: bool) bool {
    var r = Reader.init(trees);
    while (!r.empty()) {
        var st = r.derExpect(tag.sequence) catch return false;
        const e = st.der() catch return false;
        if (generalNameKind(e.tag) != kind) continue;
        const hit = switch (kind) {
            .dns => dnsInSubtree(value, e.body.s, whole),
            .ip => ipInSubtree(value, e.body.s),
            .email => emailInSubtree(value, e.body.s),
            else => false,
        };
        if (hit) return true;
    }
    return false;
}

/// Checks one name against the constraints of `ca`.
fn nameAllowed(ca: *const Cert, kind: GeneralName.Kind, value: []const u8, permitted_kinds: SubtreeKinds) bool {
    if (ca.excluded) |x| if (anyInSubtrees(x, kind, value, false)) return false;
    if (ca.permitted) |p| {
        const constrained = switch (kind) {
            .dns => permitted_kinds.dns,
            .ip => permitted_kinds.ip,
            .email => permitted_kinds.email,
            else => false,
        };
        if (constrained and !anyInSubtrees(p, kind, value, true)) return false;
    }
    return true;
}

/// True when the names of `sub` lie within the name constraints of `ca`.
fn constraintsAllow(ca: *const Cert, sub: *const Cert, leaf: bool) bool {
    const pk: SubtreeKinds = if (ca.permitted) |p| subtreeKinds(p) orelse return false else .{};
    const xk: SubtreeKinds = if (ca.excluded) |x| subtreeKinds(x) orelse return false else .{};
    var had_dns = false;
    var had_ip = false;
    if (sub.san) |san| {
        var it = names(san);
        while (it.next()) |n| switch (n.kind) {
            .dns, .ip, .email => {
                if (n.kind == .dns) had_dns = true;
                if (n.kind == .ip) had_ip = true;
                if (!nameAllowed(ca, n.kind, n.value, pk)) return false;
            },
            .directory => {},
            // A name of a kind this verifier cannot check under a
            // constraint of an unchecked kind fails closed.
            else => if (pk.other or xk.other) return false,
        };
    }
    // A leaf without names in its subjectAltName is matched by its common
    // name, which the DNS constraints then cover too.
    if (leaf and !had_dns and !had_ip and (pk.dns or xk.dns)) {
        if (commonName(sub.subject)) |cn| {
            var ip: [16]u8 = undefined;
            if (parseIp(cn, &ip) == null and std.mem.indexOfScalar(u8, cn, '.') != null) {
                if (!nameAllowed(ca, .dns, cn, pk)) return false;
            }
        }
    }
    return true;
}

// ---------------------------------------------------------------------
// Tests

test "times convert to seconds since 1970" {
    try std.testing.expectEqual(@as(i64, 0), daysFromCivil(1970, 1, 1));
    try std.testing.expectEqual(@as(i64, 11016), daysFromCivil(2000, 2, 29));
    try std.testing.expectEqual(@as(i64, -1), daysFromCivil(1969, 12, 31));
    var r = Reader.init("\x17\x0d991231235959Z");
    try std.testing.expectEqual(@as(i64, 946684799), try parseTime(&r));
    var g = Reader.init("\x18\x0f20500101000000Z");
    try std.testing.expectEqual(daysFromCivil(2050, 1, 1) * 86400, try parseTime(&g));
    var bad_day = Reader.init("\x17\x0d230230000000Z");
    try std.testing.expectError(error.BadCertificate, parseTime(&bad_day));
    var no_z = Reader.init("\x17\x0d2302010000000");
    try std.testing.expectError(error.BadCertificate, parseTime(&no_z));
}

test "wildcards match one whole leftmost label" {
    try std.testing.expect(dnsMatches("*.example.com", "www.example.com"));
    try std.testing.expect(dnsMatches("*.example.com", "WWW.Example.COM."));
    try std.testing.expect(!dnsMatches("*.example.com", "example.com"));
    try std.testing.expect(!dnsMatches("*.example.com", "a.b.example.com"));
    try std.testing.expect(!dnsMatches("*.com", "example.com"));
    try std.testing.expect(!dnsMatches("w*.example.com", "www.example.com"));
    try std.testing.expect(!dnsMatches("*.*.example.com", "a.b.example.com"));
    try std.testing.expect(dnsMatches("localhost", "LOCALHOST"));
    try std.testing.expect(!dnsMatches("", "x"));
}

test "DNS name constraints follow RFC 5280 and the wildcard rules of Chromium" {
    try std.testing.expect(dnsInSubtree("a.example.com", "example.com", true));
    try std.testing.expect(dnsInSubtree("example.com", "example.com", true));
    try std.testing.expect(!dnsInSubtree("example.com", ".example.com", true));
    try std.testing.expect(dnsInSubtree("a.example.com", ".example.com", true));
    try std.testing.expect(!dnsInSubtree("badexample.com", "example.com", true));
    try std.testing.expect(dnsInSubtree("*.example.com", "example.com", true));
    try std.testing.expect(!dnsInSubtree("*.example.com", "a.example.com", true));
    try std.testing.expect(dnsInSubtree("*.example.com", "a.example.com", false));
    try std.testing.expect(!dnsInSubtree("*.example.com", "b.a.example.com", false));
    try std.testing.expect(dnsInSubtree("anything", "", true));
}

test "IP and mail constraints" {
    try std.testing.expect(ipInSubtree(&.{ 10, 1, 2, 3 }, &.{ 10, 0, 0, 0, 255, 0, 0, 0 }));
    try std.testing.expect(!ipInSubtree(&.{ 11, 1, 2, 3 }, &.{ 10, 0, 0, 0, 255, 0, 0, 0 }));
    try std.testing.expect(!ipInSubtree(&.{ 10, 1, 2, 3 }, &@as([32]u8, @splat(0))));
    try std.testing.expect(emailInSubtree("a@example.com", "example.com"));
    try std.testing.expect(!emailInSubtree("a@x.example.com", "example.com"));
    try std.testing.expect(emailInSubtree("a@x.example.com", ".example.com"));
    try std.testing.expect(emailInSubtree("a@EXAMPLE.com", "a@example.com"));
    try std.testing.expect(!emailInSubtree("b@example.com", "a@example.com"));
}

test "IP literals parse in both families" {
    var ip: [16]u8 = undefined;
    try std.testing.expectEqual(@as(?usize, 4), parseIp("127.0.0.1", &ip));
    try std.testing.expectEqualSlices(u8, &.{ 127, 0, 0, 1 }, ip[0..4]);
    try std.testing.expectEqual(@as(?usize, 16), parseIp("::1", &ip));
    try std.testing.expectEqual(@as(?usize, null), parseIp("localhost", &ip));
}
