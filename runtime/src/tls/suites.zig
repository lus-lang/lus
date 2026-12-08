//! The cryptography of the protocol: the cipher suites and their record
//! protection, the transcript hash, the key schedules of TLS 1.2 and 1.3,
//! the key exchange groups, and the signature schemes. Every primitive
//! comes from `std.crypto`.

const std = @import("std");
const builtin = @import("builtin");
const x509 = @import("x509.zig");

const Sha256 = std.crypto.hash.sha2.Sha256;
const Sha384 = std.crypto.hash.sha2.Sha384;
const Aes128Gcm = std.crypto.aead.aes_gcm.Aes128Gcm;
const Aes256Gcm = std.crypto.aead.aes_gcm.Aes256Gcm;
const ChaCha20Poly1305 = std.crypto.aead.chacha_poly.ChaCha20Poly1305;
const X25519 = std.crypto.dh.X25519;
const P256 = std.crypto.ecc.P256;
const P384 = std.crypto.ecc.P384;
const MlKem768 = std.crypto.kem.ml_kem.MLKem768;

pub const Version = enum(u16) {
    tls12 = 0x0303,
    tls13 = 0x0304,

    pub fn name(v: Version) []const u8 {
        return switch (v) {
            .tls12 => "TLSv1.2",
            .tls13 => "TLSv1.3",
        };
    }
};

// ---------------------------------------------------------------------
// Cipher suites

pub const Aead = enum { aes128gcm, aes256gcm, chacha20 };
pub const HashKind = enum { sha256, sha384 };
pub const Auth = enum { any, ecdsa, rsa };

pub const Suite = enum(u16) {
    tls13_aes_128_gcm_sha256 = 0x1301,
    tls13_aes_256_gcm_sha384 = 0x1302,
    tls13_chacha20_poly1305_sha256 = 0x1303,
    ecdhe_ecdsa_aes_128_gcm_sha256 = 0xc02b,
    ecdhe_ecdsa_aes_256_gcm_sha384 = 0xc02c,
    ecdhe_rsa_aes_128_gcm_sha256 = 0xc02f,
    ecdhe_rsa_aes_256_gcm_sha384 = 0xc030,
    ecdhe_rsa_chacha20_poly1305_sha256 = 0xcca8,
    ecdhe_ecdsa_chacha20_poly1305_sha256 = 0xcca9,

    pub fn fromInt(v: u16) ?Suite {
        return std.enums.fromInt(Suite, v);
    }

    pub fn aead(s: Suite) Aead {
        return switch (s) {
            .tls13_aes_128_gcm_sha256, .ecdhe_ecdsa_aes_128_gcm_sha256, .ecdhe_rsa_aes_128_gcm_sha256 => .aes128gcm,
            .tls13_aes_256_gcm_sha384, .ecdhe_ecdsa_aes_256_gcm_sha384, .ecdhe_rsa_aes_256_gcm_sha384 => .aes256gcm,
            .tls13_chacha20_poly1305_sha256, .ecdhe_rsa_chacha20_poly1305_sha256, .ecdhe_ecdsa_chacha20_poly1305_sha256 => .chacha20,
        };
    }

    pub fn hash(s: Suite) HashKind {
        return switch (s) {
            .tls13_aes_256_gcm_sha384, .ecdhe_ecdsa_aes_256_gcm_sha384, .ecdhe_rsa_aes_256_gcm_sha384 => .sha384,
            else => .sha256,
        };
    }

    pub fn version(s: Suite) Version {
        return if (@backingInt(s) >> 8 == 0x13) .tls13 else .tls12;
    }

    pub fn auth(s: Suite) Auth {
        return switch (s) {
            .ecdhe_ecdsa_aes_128_gcm_sha256, .ecdhe_ecdsa_aes_256_gcm_sha384, .ecdhe_ecdsa_chacha20_poly1305_sha256 => .ecdsa,
            .ecdhe_rsa_aes_128_gcm_sha256, .ecdhe_rsa_aes_256_gcm_sha384, .ecdhe_rsa_chacha20_poly1305_sha256 => .rsa,
            else => .any,
        };
    }

    /// The standard name of RFC 8446 and the IANA registry, as
    /// `SSL_CIPHER_standard_name` of BoringSSL gives it.
    pub fn name(s: Suite) []const u8 {
        return switch (s) {
            .tls13_aes_128_gcm_sha256 => "TLS_AES_128_GCM_SHA256",
            .tls13_aes_256_gcm_sha384 => "TLS_AES_256_GCM_SHA384",
            .tls13_chacha20_poly1305_sha256 => "TLS_CHACHA20_POLY1305_SHA256",
            .ecdhe_ecdsa_aes_128_gcm_sha256 => "TLS_ECDHE_ECDSA_WITH_AES_128_GCM_SHA256",
            .ecdhe_ecdsa_aes_256_gcm_sha384 => "TLS_ECDHE_ECDSA_WITH_AES_256_GCM_SHA384",
            .ecdhe_rsa_aes_128_gcm_sha256 => "TLS_ECDHE_RSA_WITH_AES_128_GCM_SHA256",
            .ecdhe_rsa_aes_256_gcm_sha384 => "TLS_ECDHE_RSA_WITH_AES_256_GCM_SHA384",
            .ecdhe_rsa_chacha20_poly1305_sha256 => "TLS_ECDHE_RSA_WITH_CHACHA20_POLY1305_SHA256",
            .ecdhe_ecdsa_chacha20_poly1305_sha256 => "TLS_ECDHE_ECDSA_WITH_CHACHA20_POLY1305_SHA256",
        };
    }
};

/// True when the processor encrypts AES in hardware. Without it ChaCha20
/// is faster and safer from timing leaks, so both ends then prefer it, as
/// BoringSSL does.
pub const has_aes_hardware = switch (builtin.cpu.arch) {
    .x86_64, .x86 => std.Target.x86.featureSetHas(builtin.cpu.features, .aes) and std.Target.x86.featureSetHas(builtin.cpu.features, .pclmul),
    .aarch64, .aarch64_be => std.Target.aarch64.featureSetHas(builtin.cpu.features, .aes),
    else => false,
};

/// The suites of TLS 1.3 in order of preference.
pub const tls13_suites: []const Suite = if (has_aes_hardware)
    &.{ .tls13_aes_128_gcm_sha256, .tls13_aes_256_gcm_sha384, .tls13_chacha20_poly1305_sha256 }
else
    &.{ .tls13_chacha20_poly1305_sha256, .tls13_aes_128_gcm_sha256, .tls13_aes_256_gcm_sha384 };

/// The suites of TLS 1.2 in order of preference. Each uses ECDHE and an
/// AEAD, which RFC 9325 recommends.
pub const tls12_suites: []const Suite = if (has_aes_hardware) &.{
    .ecdhe_ecdsa_aes_128_gcm_sha256,
    .ecdhe_rsa_aes_128_gcm_sha256,
    .ecdhe_ecdsa_aes_256_gcm_sha384,
    .ecdhe_rsa_aes_256_gcm_sha384,
    .ecdhe_ecdsa_chacha20_poly1305_sha256,
    .ecdhe_rsa_chacha20_poly1305_sha256,
} else &.{
    .ecdhe_ecdsa_chacha20_poly1305_sha256,
    .ecdhe_rsa_chacha20_poly1305_sha256,
    .ecdhe_ecdsa_aes_128_gcm_sha256,
    .ecdhe_rsa_aes_128_gcm_sha256,
    .ecdhe_ecdsa_aes_256_gcm_sha384,
    .ecdhe_rsa_aes_256_gcm_sha384,
};

pub fn keyLen(a: Aead) usize {
    return switch (a) {
        .aes128gcm => 16,
        .aes256gcm, .chacha20 => 32,
    };
}

pub const tag_len = 16;
/// The explicit nonce that AES-GCM carries in each record of TLS 1.2.
pub const explicit_nonce_len = 8;

/// The protection of one direction of the record layer: an AEAD key, the
/// static IV, and the sequence number.
pub const Protection = struct {
    aead: Aead,
    version: Version,
    key: [32]u8,
    /// The IV of TLS 1.3 and ChaCha20 in TLS 1.2, or the 4-byte salt of
    /// AES-GCM in TLS 1.2 in its first bytes.
    iv: [12]u8,
    seq: u64 = 0,

    pub fn wipe(p: *Protection) void {
        std.crypto.secureZero(u8, std.mem.asBytes(p));
    }

    /// The bytes a record adds to its plain text: the explicit nonce, the
    /// tag, and in TLS 1.3 the inner content type.
    pub fn overhead(p: *const Protection) usize {
        return switch (p.version) {
            .tls13 => tag_len + 1,
            .tls12 => tag_len + @as(usize, if (p.aead == .chacha20) 0 else explicit_nonce_len),
        };
    }

    fn nonce(p: *const Protection) [12]u8 {
        var n = p.iv;
        if (p.version == .tls12 and p.aead != .chacha20) {
            std.mem.writeInt(u64, n[4..12], p.seq, .big);
            return n;
        }
        var s: [8]u8 = undefined;
        std.mem.writeInt(u64, &s, p.seq, .big);
        for (n[4..], s) |*b, v| b.* ^= v;
        return n;
    }

    /// Seals one record into `out`, which holds the five bytes of the
    /// header and room for the body. `inner` is the plain text, which may
    /// overlap `out` at the offset of the plain text in the body. Returns
    /// the length of the whole record.
    pub fn seal(p: *Protection, out: []u8, ctype: u8, inner_in: []const u8) usize {
        const n = p.nonce();
        var plain_len = inner_in.len;
        var body_start: usize = 5;
        var outer_type = ctype;
        if (p.version == .tls12 and p.aead != .chacha20) {
            @memcpy(out[5..][0..8], n[4..12]);
            body_start += 8;
        }
        const body = out[body_start..];
        // The plain text moves to its place before the in-place encryption.
        if (inner_in.ptr != body.ptr) std.mem.copyForwards(u8, body[0..inner_in.len], inner_in);
        if (p.version == .tls13) {
            body[plain_len] = ctype;
            plain_len += 1;
            outer_type = 23;
        }
        const record_len = body_start - 5 + plain_len + tag_len;
        out[0] = outer_type;
        std.mem.writeInt(u16, out[1..3], 0x0303, .big);
        std.mem.writeInt(u16, out[3..5], @intCast(record_len), .big);
        var ad_buf: [13]u8 = undefined;
        const ad: []const u8 = switch (p.version) {
            .tls13 => out[0..5],
            .tls12 => blk: {
                std.mem.writeInt(u64, ad_buf[0..8], p.seq, .big);
                ad_buf[8] = ctype;
                std.mem.writeInt(u16, ad_buf[9..11], 0x0303, .big);
                std.mem.writeInt(u16, ad_buf[11..13], @intCast(plain_len), .big);
                break :blk &ad_buf;
            },
        };
        const m = body[0..plain_len];
        const tag = body[plain_len..][0..tag_len];
        switch (p.aead) {
            .aes128gcm => Aes128Gcm.encrypt(m, tag, m, ad, n, p.key[0..16].*),
            .aes256gcm => Aes256Gcm.encrypt(m, tag, m, ad, n, p.key),
            .chacha20 => ChaCha20Poly1305.encrypt(m, tag, m, ad, n, p.key),
        }
        p.seq +%= 1;
        return 5 + record_len;
    }

    /// Opens the record whose header is `hdr` and whose body is `body`, in
    /// place. Returns the plain text and its content type, or null when
    /// the record does not authenticate.
    pub fn open(p: *Protection, hdr: *const [5]u8, body: []u8) ?struct { ctype: u8, data: []u8 } {
        const n = blk: {
            if (p.version == .tls12 and p.aead != .chacha20) {
                if (body.len < explicit_nonce_len + tag_len) return null;
                var nn = p.iv;
                @memcpy(nn[4..12], body[0..8]);
                break :blk nn;
            }
            if (body.len < tag_len) return null;
            break :blk p.nonce();
        };
        const start: usize = if (p.version == .tls12 and p.aead != .chacha20) explicit_nonce_len else 0;
        const c = body[start .. body.len - tag_len];
        const tag = body[body.len - tag_len ..][0..tag_len].*;
        var ad_buf: [13]u8 = undefined;
        const ad: []const u8 = switch (p.version) {
            .tls13 => hdr,
            .tls12 => blk: {
                std.mem.writeInt(u64, ad_buf[0..8], p.seq, .big);
                ad_buf[8] = hdr[0];
                std.mem.writeInt(u16, ad_buf[9..11], 0x0303, .big);
                std.mem.writeInt(u16, ad_buf[11..13], @intCast(c.len), .big);
                break :blk &ad_buf;
            },
        };
        (switch (p.aead) {
            .aes128gcm => Aes128Gcm.decrypt(c, c, tag, ad, n, p.key[0..16].*),
            .aes256gcm => Aes256Gcm.decrypt(c, c, tag, ad, n, p.key),
            .chacha20 => ChaCha20Poly1305.decrypt(c, c, tag, ad, n, p.key),
        }) catch return null;
        p.seq +%= 1;
        if (p.version == .tls12) return .{ .ctype = hdr[0], .data = c };
        // The inner plain text ends with its type, then zeros of padding.
        var end = c.len;
        while (end > 0 and c[end - 1] == 0) end -= 1;
        if (end == 0) return .{ .ctype = 0, .data = c[0..0] };
        return .{ .ctype = c[end - 1], .data = c[0 .. end - 1] };
    }
};

// ---------------------------------------------------------------------
// Hashes and the key schedule

pub const max_hash = 48;

pub fn hashLen(h: HashKind) usize {
    return switch (h) {
        .sha256 => 32,
        .sha384 => 48,
    };
}

/// The transcript of the handshake. Both hashes run until the cipher
/// suite settles which one counts, and the messages themselves are kept
/// for the CertificateVerify of a client in TLS 1.2, whose hash the
/// signature scheme chooses.
pub const Transcript = struct {
    sha256: Sha256 = Sha256.init(.{}),
    sha384: Sha384 = Sha384.init(.{}),
    raw: std.ArrayList(u8) = .empty,
    keep_raw: bool = true,

    pub fn deinit(t: *Transcript, gpa: std.mem.Allocator) void {
        t.raw.deinit(gpa);
    }

    pub fn update(t: *Transcript, gpa: std.mem.Allocator, msg: []const u8) error{OutOfMemory}!void {
        t.sha256.update(msg);
        t.sha384.update(msg);
        if (t.keep_raw) try t.raw.appendSlice(gpa, msg);
    }

    /// The hash of the messages so far, in `out`. Returns its length.
    pub fn current(t: *const Transcript, h: HashKind, out: *[max_hash]u8) []const u8 {
        switch (h) {
            .sha256 => {
                var c = t.sha256;
                c.final(out[0..32]);
                return out[0..32];
            },
            .sha384 => {
                var c = t.sha384;
                c.final(out[0..48]);
                return out[0..48];
            },
        }
    }

    /// Replaces the transcript of a first ClientHello with the synthetic
    /// message_hash message of RFC 8446, section 4.4.1, after a
    /// HelloRetryRequest.
    pub fn restartAfterRetry(t: *Transcript, gpa: std.mem.Allocator, h: HashKind) error{OutOfMemory}!void {
        var d: [max_hash]u8 = undefined;
        const digest = t.current(h, &d);
        t.sha256 = Sha256.init(.{});
        t.sha384 = Sha384.init(.{});
        t.raw.clearRetainingCapacity();
        const hdr = [4]u8{ 254, 0, 0, @intCast(digest.len) };
        try t.update(gpa, &hdr);
        try t.update(gpa, digest);
    }
};

pub fn hmac(h: HashKind, key: []const u8, parts: []const []const u8, out: *[max_hash]u8) []const u8 {
    switch (h) {
        inline else => |k| {
            const H = if (k == .sha256) Sha256 else Sha384;
            const M = std.crypto.auth.hmac.Hmac(H);
            var m = M.init(key);
            for (parts) |p| m.update(p);
            m.final(out[0..H.digest_length]);
            return out[0..H.digest_length];
        },
    }
}

pub fn hkdfExtract(h: HashKind, salt: []const u8, ikm: []const u8, out: *[max_hash]u8) []const u8 {
    const zeros: [max_hash]u8 = @splat(0);
    const s = if (salt.len == 0) zeros[0..hashLen(h)] else salt;
    return hmac(h, s, &.{ikm}, out);
}

/// HKDF-Expand-Label of RFC 8446, section 7.1.
pub fn expandLabel(h: HashKind, secret: []const u8, label: []const u8, context: []const u8, out: []u8) void {
    var info_buf: [2 + 1 + 6 + 255 + 1 + 255]u8 = undefined;
    std.mem.writeInt(u16, info_buf[0..2], @intCast(out.len), .big);
    info_buf[2] = @intCast(6 + label.len);
    @memcpy(info_buf[3..9], "tls13 ");
    @memcpy(info_buf[9..][0..label.len], label);
    var pos = 9 + label.len;
    info_buf[pos] = @intCast(context.len);
    pos += 1;
    @memcpy(info_buf[pos..][0..context.len], context);
    pos += context.len;
    const info = info_buf[0..pos];
    // HKDF-Expand: T(i) = HMAC(PRK, T(i-1) | info | i).
    var prev: [max_hash]u8 = undefined;
    var prev_len: usize = 0;
    var done: usize = 0;
    var i: u8 = 1;
    while (done < out.len) : (i += 1) {
        var t: [max_hash]u8 = undefined;
        const r = hmac(h, secret, &.{ prev[0..prev_len], info, &.{i} }, &t);
        const n = @min(r.len, out.len - done);
        @memcpy(out[done..][0..n], r[0..n]);
        @memcpy(prev[0..r.len], r);
        prev_len = r.len;
        done += n;
    }
}

/// Derive-Secret of RFC 8446, section 7.1, over a transcript hash.
pub fn deriveSecret(h: HashKind, secret: []const u8, label: []const u8, transcript_hash: []const u8, out: *[max_hash]u8) []const u8 {
    const n = hashLen(h);
    expandLabel(h, secret, label, transcript_hash, out[0..n]);
    return out[0..n];
}

pub fn emptyHash(h: HashKind, out: *[max_hash]u8) []const u8 {
    switch (h) {
        .sha256 => {
            Sha256.hash("", out[0..32], .{});
            return out[0..32];
        },
        .sha384 => {
            Sha384.hash("", out[0..48], .{});
            return out[0..48];
        },
    }
}

/// The key and IV of a traffic secret of TLS 1.3.
pub fn trafficProtection(s: Suite, secret: []const u8) Protection {
    var p: Protection = .{ .aead = s.aead(), .version = .tls13, .key = @splat(0), .iv = undefined };
    expandLabel(s.hash(), secret, "key", "", p.key[0..keyLen(p.aead)]);
    expandLabel(s.hash(), secret, "iv", "", &p.iv);
    return p;
}

/// The verify_data of a Finished message of TLS 1.3.
pub fn finishedVerify(h: HashKind, base_secret: []const u8, transcript_hash: []const u8, out: *[max_hash]u8) []const u8 {
    var fk: [max_hash]u8 = undefined;
    const n = hashLen(h);
    expandLabel(h, base_secret, "finished", "", fk[0..n]);
    defer std.crypto.secureZero(u8, &fk);
    return hmac(h, fk[0..n], &.{transcript_hash}, out);
}

/// The PRF of TLS 1.2 (RFC 5246, section 5): P_hash over the label and
/// the seeds.
pub fn prf12(h: HashKind, secret: []const u8, label: []const u8, seeds: []const []const u8, out: []u8) void {
    var a: [max_hash]u8 = undefined;
    var parts: [6][]const u8 = undefined;
    parts[0] = label;
    for (seeds, 0..) |s, i| parts[1 + i] = s;
    const seed_parts = parts[0 .. 1 + seeds.len];
    var a_len = hmac(h, secret, seed_parts, &a).len;
    var done: usize = 0;
    while (done < out.len) {
        var p: [7][]const u8 = undefined;
        p[0] = a[0..a_len];
        for (seed_parts, 0..) |s, i| p[1 + i] = s;
        var block: [max_hash]u8 = undefined;
        const r = hmac(h, secret, p[0 .. 1 + seed_parts.len], &block);
        const n = @min(r.len, out.len - done);
        @memcpy(out[done..][0..n], r[0..n]);
        done += n;
        var next: [max_hash]u8 = undefined;
        a_len = hmac(h, secret, &.{a[0..a_len]}, &next).len;
        a = next;
    }
}

/// The two protections of TLS 1.2 from a master secret, client first.
pub fn keyBlock12(s: Suite, master: *const [48]u8, client_random: *const [32]u8, server_random: *const [32]u8) [2]Protection {
    const a = s.aead();
    const kl = keyLen(a);
    const ivl: usize = if (a == .chacha20) 12 else 4;
    var block: [2 * (32 + 12)]u8 = undefined;
    defer std.crypto.secureZero(u8, &block);
    const need = 2 * (kl + ivl);
    prf12(s.hash(), master, "key expansion", &.{ server_random, client_random }, block[0..need]);
    var out: [2]Protection = undefined;
    for (&out, 0..) |*p, i| {
        p.* = .{ .aead = a, .version = .tls12, .key = @splat(0), .iv = @splat(0) };
        @memcpy(p.key[0..kl], block[i * kl ..][0..kl]);
        @memcpy(p.iv[0..ivl], block[2 * kl + i * ivl ..][0..ivl]);
    }
    return out;
}

// ---------------------------------------------------------------------
// Key exchange

pub const Group = enum(u16) {
    secp256r1 = 0x0017,
    secp384r1 = 0x0018,
    x25519 = 0x001d,
    x25519mlkem768 = 0x11ec,

    pub fn fromInt(v: u16) ?Group {
        return std.enums.fromInt(Group, v);
    }

    pub fn name(g: Group) []const u8 {
        return switch (g) {
            .secp256r1 => "P-256",
            .secp384r1 => "P-384",
            .x25519 => "X25519",
            .x25519mlkem768 => "X25519MLKEM768",
        };
    }

    /// True for the groups that TLS 1.2 may use.
    pub fn classic(g: Group) bool {
        return g != .x25519mlkem768;
    }
};

/// The groups in order of preference: the hybrid of X25519 and ML-KEM-768
/// that resists a quantum computer, as Chrome and BoringSSL send it, then
/// the classic curves.
pub const groups: []const Group = &.{ .x25519mlkem768, .x25519, .secp256r1, .secp384r1 };

pub const max_share = MlKem768.PublicKey.encoded_length + 32;
pub const max_shared_secret = 64;

/// The private half of a key share that this end sent.
pub const KeyShare = union(Group) {
    secp256r1: [32]u8,
    secp384r1: [48]u8,
    x25519: [32]u8,
    x25519mlkem768: struct { kem: MlKem768.SecretKey, x: [32]u8 },

    pub fn wipe(k: *KeyShare) void {
        std.crypto.secureZero(u8, std.mem.asBytes(k));
    }
};

pub const Rng = struct {
    ctx: ?*anyopaque,
    fill: *const fn (ctx: ?*anyopaque, buf: []u8) void,

    pub fn bytes(r: Rng, buf: []u8) void {
        r.fill(r.ctx, buf);
    }

    pub fn fromIo(io: *const std.Io) Rng {
        return .{ .ctx = @constCast(io), .fill = ioFill };
    }

    fn ioFill(ctx: ?*anyopaque, buf: []u8) void {
        const io: *const std.Io = @ptrCast(@alignCast(ctx.?));
        io.randomSecure(buf) catch @panic("the secure random source of the system failed");
    }
};

pub const ExchangeError = error{ IllegalParameter, OutOfMemory };

fn ecScalar(comptime C: type, rng: Rng) [C.scalar.encoded_length]u8 {
    while (true) {
        var s: [C.scalar.encoded_length]u8 = undefined;
        rng.bytes(&s);
        // A scalar in the range of the group order is uniform, and the
        // rare value outside it is drawn again.
        if (C.scalar.Scalar.fromBytes(s, .big)) |sc| {
            if (!sc.isZero()) return s;
        } else |_| {}
    }
}

/// Makes a key share for `g`, writing its public half to `public`.
/// Returns the private half and the length of the public half.
pub fn generateShare(g: Group, rng: Rng, public: *[max_share]u8) struct { share: KeyShare, len: usize } {
    switch (g) {
        .x25519 => {
            var s: [32]u8 = undefined;
            rng.bytes(&s);
            public[0..32].* = X25519.recoverPublicKey(s);
            return .{ .share = .{ .x25519 = s }, .len = 32 };
        },
        inline .secp256r1, .secp384r1 => |c| {
            const C = if (c == .secp256r1) P256 else P384;
            const s = ecScalar(C, rng);
            const p = C.basePoint.mul(s, .big) catch unreachable;
            const enc = p.toUncompressedSec1();
            @memcpy(public[0..enc.len], &enc);
            return .{ .share = @unionInit(KeyShare, @tagName(c), s), .len = enc.len };
        },
        .x25519mlkem768 => {
            var seed: [MlKem768.seed_length]u8 = undefined;
            rng.bytes(&seed);
            defer std.crypto.secureZero(u8, &seed);
            const kp = MlKem768.KeyPair.generateDeterministic(seed) catch unreachable;
            var x: [32]u8 = undefined;
            rng.bytes(&x);
            const ek = kp.public_key.toBytes();
            @memcpy(public[0..ek.len], &ek);
            public[ek.len..][0..32].* = X25519.recoverPublicKey(x);
            return .{ .share = .{ .x25519mlkem768 = .{ .kem = kp.secret_key, .x = x } }, .len = ek.len + 32 };
        },
    }
}

fn ecShared(comptime C: type, scalar: [C.scalar.encoded_length]u8, peer: []const u8, out: []u8) ExchangeError!usize {
    const n = C.Fe.encoded_length;
    // TLS sends uncompressed points only (RFC 8422, section 5.4.1).
    if (peer.len != 1 + 2 * n or peer[0] != 4) return error.IllegalParameter;
    const p = C.fromSec1(peer) catch return error.IllegalParameter;
    const q = p.mul(scalar, .big) catch return error.IllegalParameter;
    const x = q.affineCoordinates().x.toBytes(.big);
    @memcpy(out[0..n], &x);
    return n;
}

/// The shared secret of a share this end made and the public half of the
/// peer, as a client computes it from the share of a server.
pub fn finishShare(share: *const KeyShare, peer: []const u8, out: *[max_shared_secret]u8) ExchangeError![]const u8 {
    switch (share.*) {
        .x25519 => |s| {
            if (peer.len != 32) return error.IllegalParameter;
            out[0..32].* = X25519.scalarmult(s, peer[0..32].*) catch return error.IllegalParameter;
            return out[0..32];
        },
        .secp256r1 => |s| return out[0..try ecShared(P256, s, peer, out)],
        .secp384r1 => |s| return out[0..try ecShared(P384, s, peer, out)],
        .x25519mlkem768 => |h| {
            const ct_len = MlKem768.ciphertext_length;
            if (peer.len != ct_len + 32) return error.IllegalParameter;
            // The secret of ML-KEM comes first, then that of X25519
            // (draft-ietf-tls-ecdhe-mlkem, section 3).
            out[0..32].* = h.kem.decaps(peer[0..ct_len]) catch return error.IllegalParameter;
            out[32..64].* = X25519.scalarmult(h.x, peer[ct_len..][0..32].*) catch return error.IllegalParameter;
            return out[0..64];
        },
    }
}

/// The answer of a server to the public share `peer` of a client: its own
/// public half in `public` and the shared secret in `secret`.
pub fn respondShare(g: Group, peer: []const u8, rng: Rng, public: *[max_share]u8, secret: *[max_shared_secret]u8) ExchangeError!struct { public: []const u8, secret: []const u8 } {
    switch (g) {
        .x25519mlkem768 => {
            const ek_len = MlKem768.PublicKey.encoded_length;
            if (peer.len != ek_len + 32) return error.IllegalParameter;
            const pk = MlKem768.PublicKey.fromBytes(peer[0..ek_len]) catch return error.IllegalParameter;
            var seed: [MlKem768.encaps_seed_length]u8 = undefined;
            rng.bytes(&seed);
            defer std.crypto.secureZero(u8, &seed);
            const enc = pk.encapsDeterministic(&seed);
            var x: [32]u8 = undefined;
            rng.bytes(&x);
            defer std.crypto.secureZero(u8, &x);
            @memcpy(public[0..enc.ciphertext.len], &enc.ciphertext);
            public[enc.ciphertext.len..][0..32].* = X25519.recoverPublicKey(x);
            secret[0..32].* = enc.shared_secret;
            secret[32..64].* = X25519.scalarmult(x, peer[ek_len..][0..32].*) catch return error.IllegalParameter;
            return .{ .public = public[0 .. enc.ciphertext.len + 32], .secret = secret[0..64] };
        },
        else => {
            var made = generateShare(g, rng, public);
            defer made.share.wipe();
            const s = try finishShare(&made.share, peer, secret);
            return .{ .public = public[0..made.len], .secret = s };
        },
    }
}

// ---------------------------------------------------------------------
// Signature schemes

pub const Scheme = enum(u16) {
    rsa_pkcs1_sha256 = 0x0401,
    rsa_pkcs1_sha384 = 0x0501,
    rsa_pkcs1_sha512 = 0x0601,
    ecdsa_secp256r1_sha256 = 0x0403,
    ecdsa_secp384r1_sha384 = 0x0503,
    ecdsa_secp521r1_sha512 = 0x0603,
    rsa_pss_rsae_sha256 = 0x0804,
    rsa_pss_rsae_sha384 = 0x0805,
    rsa_pss_rsae_sha512 = 0x0806,
    ed25519 = 0x0807,

    pub fn fromInt(v: u16) ?Scheme {
        return std.enums.fromInt(Scheme, v);
    }

    pub fn alg(s: Scheme) x509.SigAlg {
        return switch (s) {
            .rsa_pkcs1_sha256 => .rsa_pkcs1_sha256,
            .rsa_pkcs1_sha384 => .rsa_pkcs1_sha384,
            .rsa_pkcs1_sha512 => .rsa_pkcs1_sha512,
            .ecdsa_secp256r1_sha256 => .ecdsa_sha256,
            .ecdsa_secp384r1_sha384 => .ecdsa_sha384,
            .ecdsa_secp521r1_sha512 => .ecdsa_sha512,
            .rsa_pss_rsae_sha256 => .rsa_pss_sha256,
            .rsa_pss_rsae_sha384 => .rsa_pss_sha384,
            .rsa_pss_rsae_sha512 => .rsa_pss_sha512,
            .ed25519 => .ed25519,
        };
    }

    /// True when the scheme fits a key of type `k` in version `v`. TLS 1.3
    /// ties each ECDSA scheme to its curve and drops PKCS#1 v1.5.
    pub fn fits(s: Scheme, k: x509.KeyType, v: Version) bool {
        return switch (s) {
            .rsa_pkcs1_sha256, .rsa_pkcs1_sha384, .rsa_pkcs1_sha512 => k == .rsa and v == .tls12,
            .rsa_pss_rsae_sha256, .rsa_pss_rsae_sha384, .rsa_pss_rsae_sha512 => k == .rsa,
            .ecdsa_secp256r1_sha256 => k == .p256 or (v == .tls12 and k == .p384),
            .ecdsa_secp384r1_sha384 => k == .p384 or (v == .tls12 and k == .p256),
            .ecdsa_secp521r1_sha512 => v == .tls12 and (k == .p256 or k == .p384),
            .ed25519 => k == .ed25519,
        };
    }
};

/// The schemes this end verifies, in the order of the list that BoringSSL
/// sends, with Ed25519 at the end.
pub const verify_schemes: []const Scheme = &.{
    .ecdsa_secp256r1_sha256,
    .rsa_pss_rsae_sha256,
    .rsa_pkcs1_sha256,
    .ecdsa_secp384r1_sha384,
    .rsa_pss_rsae_sha384,
    .rsa_pkcs1_sha384,
    .rsa_pss_rsae_sha512,
    .rsa_pkcs1_sha512,
    .ed25519,
};

/// The schemes this end signs with, in order of preference.
pub const sign_schemes: []const Scheme = &.{
    .ed25519,
    .ecdsa_secp256r1_sha256,
    .ecdsa_secp384r1_sha384,
    .rsa_pss_rsae_sha256,
    .rsa_pss_rsae_sha384,
    .rsa_pss_rsae_sha512,
    .rsa_pkcs1_sha256,
    .rsa_pkcs1_sha384,
    .rsa_pkcs1_sha512,
};

test "HKDF-Expand-Label matches RFC 8448" {
    // The early secret of the simple 1-RTT handshake of RFC 8448, and the
    // derived secret it expands to.
    var out: [max_hash]u8 = undefined;
    const zeros: [32]u8 = @splat(0);
    const early = hkdfExtract(.sha256, "", &zeros, &out);
    var expect: [32]u8 = undefined;
    _ = try std.fmt.hexToBytes(&expect, "33ad0a1c607ec03b09e6cd9893680ce210adf300aa1f2660e1b22e10f170f92a");
    try std.testing.expectEqualSlices(u8, &expect, early);
    var eh: [max_hash]u8 = undefined;
    var derived: [max_hash]u8 = undefined;
    _ = deriveSecret(.sha256, early, "derived", emptyHash(.sha256, &eh), &derived);
    _ = try std.fmt.hexToBytes(&expect, "6f2615a108c702c5678f54fc9dbab69716c076189c48250cebeac3576c3611ba");
    try std.testing.expectEqualSlices(u8, &expect, derived[0..32]);
}

test "records round trip under every AEAD in both versions" {
    inline for (.{ Aead.aes128gcm, Aead.aes256gcm, Aead.chacha20 }) |a| {
        inline for (.{ Version.tls12, Version.tls13 }) |v| {
            var w: Protection = .{ .aead = a, .version = v, .key = @splat(3), .iv = @splat(5) };
            var r = w;
            var buf: [256]u8 = undefined;
            const msg = "hello, record layer";
            const off: usize = 5 + @as(usize, if (v == .tls12 and a != .chacha20) 8 else 0);
            const n = w.seal(&buf, 23, msg);
            try std.testing.expectEqual(n, 5 + msg.len + w.overhead());
            const got = r.open(buf[0..5], buf[5..n]) orelse return error.TestUnexpectedResult;
            try std.testing.expectEqualStrings(msg, got.data);
            try std.testing.expectEqual(@as(u8, 23), got.ctype);
            _ = off;
            // A flipped bit fails to authenticate.
            var w2 = w;
            const n2 = w2.seal(&buf, 23, msg);
            buf[n2 - 1] ^= 1;
            try std.testing.expect(r.open(buf[0..5], buf[5..n2]) == null);
        }
    }
}

test "every group agrees on a secret" {
    const S = struct {
        var counter: u8 = 0;
        fn fill(_: ?*anyopaque, buf: []u8) void {
            for (buf) |*b| {
                counter +%= 37;
                b.* = counter;
            }
        }
    };
    const rng: Rng = .{ .ctx = null, .fill = S.fill };
    for (groups) |g| {
        var pub_c: [max_share]u8 = undefined;
        var made = generateShare(g, rng, &pub_c);
        var pub_s: [max_share]u8 = undefined;
        var sec_s: [max_shared_secret]u8 = undefined;
        const resp = try respondShare(g, pub_c[0..made.len], rng, &pub_s, &sec_s);
        var sec_c: [max_shared_secret]u8 = undefined;
        const got = try finishShare(&made.share, resp.public, &sec_c);
        try std.testing.expectEqualSlices(u8, resp.secret, got);
    }
}

test "the TLS 1.2 PRF matches a known vector" {
    // The SHA-256 PRF vector of the IETF TLS working group mailing list,
    // which several implementations test against.
    var secret: [16]u8 = undefined;
    _ = try std.fmt.hexToBytes(&secret, "9bbe436ba940f017b17652849a71db35");
    var seed: [16]u8 = undefined;
    _ = try std.fmt.hexToBytes(&seed, "a0ba9f936cda311827a6f796ffd5198c");
    var out: [100]u8 = undefined;
    prf12(.sha256, &secret, "test label", &.{&seed}, &out);
    var expect: [100]u8 = undefined;
    _ = try std.fmt.hexToBytes(&expect, "e3f229ba727be17b8d122620557cd453c2aab21d07c3d495329b52d4e61edb5a6b301791e90d35c9c9a46b4e14baf9af0fa022f7077def17abfd3797c0564bab4fbc91666e9def9b97fce34f796789baa48082d122ee42c5a72e5a5110fff70187347b66");
    try std.testing.expectEqualSlices(u8, &expect, &out);
}
