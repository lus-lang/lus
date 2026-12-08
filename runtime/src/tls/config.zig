//! The settings that the connections of one end share: the trust store,
//! whether to verify the peer, the certificates and keys of this end, and
//! the protocols of ALPN. A configuration is reference counted, and every
//! connection keeps its configuration alive.

const std = @import("std");
const x509 = @import("x509.zig");
const pem = @import("pem.zig");
const suites = @import("suites.zig");
const cryptokey = @import("../lib/cryptokey.zig");

pub const max_identities = 16;
pub const max_alpn = 16;

/// A certificate chain of this end and its private key.
pub const Identity = struct {
    /// The DER of each certificate, the leaf first.
    chain: [][]u8,
    leaf: x509.Cert,
    key: cryptokey.Key,

    pub fn keyType(id: *const Identity) x509.KeyType {
        return std.meta.activeTag(id.leaf.key);
    }

    fn deinit(id: *Identity, gpa: std.mem.Allocator) void {
        for (id.chain) |c| gpa.free(c);
        gpa.free(id.chain);
        std.crypto.secureZero(u8, std.mem.asBytes(&id.key));
    }
};

pub const OwnError = error{
    /// The certificate text holds no certificate, or one that does not
    /// parse.
    BadCertificate,
    /// The key does not parse, is of a kind TLS cannot use, or does not
    /// match the certificate.
    BadKey,
    PasswordRequired,
    WrongPassword,
    UnsupportedEncryption,
    TooMany,
    OutOfMemory,
};

pub const Config = struct {
    gpa: std.mem.Allocator,
    refs: std.atomic.Value(u32) = .init(1),
    server: bool,
    verify: bool,
    /// The trusted certificates, which the configuration frees when it
    /// owns them.
    ca: ?*x509.Store = null,
    owns_ca: bool = false,
    identities: std.ArrayList(*Identity) = .empty,
    alpn: std.ArrayList([]u8) = .empty,
    io: std.Io,
    /// Overrides of the defaults, for tests and the BoGo shim.
    min_version: suites.Version = .tls12,
    max_version: suites.Version = .tls13,
    groups: []const suites.Group = suites.groups,
    tls13_suites: []const suites.Suite = suites.tls13_suites,
    tls12_suites: []const suites.Suite = suites.tls12_suites,
    /// The randomness of every connection, the system's unless a test
    /// replaces it.
    rng_override: ?suites.Rng = null,
    /// The time of certificate checks, in seconds since 1970, when a test
    /// fixes it.
    now_override: ?i64 = null,
    /// Whether a client sends GREASE values (RFC 8701), which keep servers
    /// tolerant of values they do not know.
    grease: bool = true,

    pub fn create(gpa: std.mem.Allocator, io: std.Io, server: bool) error{OutOfMemory}!*Config {
        const cfg = try gpa.create(Config);
        // A client verifies the server by default, and a server asks no
        // certificate of its clients.
        cfg.* = .{ .gpa = gpa, .server = server, .verify = !server, .io = io };
        return cfg;
    }

    pub fn retain(cfg: *Config) void {
        _ = cfg.refs.fetchAdd(1, .monotonic);
    }

    pub fn release(cfg: *Config) void {
        if (cfg.refs.fetchSub(1, .acq_rel) != 1) return;
        const gpa = cfg.gpa;
        if (cfg.owns_ca) if (cfg.ca) |s| {
            s.deinit();
            gpa.destroy(s);
        };
        for (cfg.identities.items) |id| {
            id.deinit(gpa);
            gpa.destroy(id);
        }
        cfg.identities.deinit(gpa);
        for (cfg.alpn.items) |p| gpa.free(p);
        cfg.alpn.deinit(gpa);
        gpa.destroy(cfg);
    }

    pub fn rng(cfg: *const Config) suites.Rng {
        return cfg.rng_override orelse suites.Rng.fromIo(&cfg.io);
    }

    pub fn now(cfg: *const Config) i64 {
        return cfg.now_override orelse std.Io.Clock.real.now(cfg.io).toSeconds();
    }

    /// Trusts the certificates of `store`. With `owned`, the configuration
    /// frees the store.
    pub fn setCa(cfg: *Config, store: *x509.Store, owned: bool) void {
        if (cfg.owns_ca) if (cfg.ca) |s| {
            s.deinit();
            cfg.gpa.destroy(s);
        };
        cfg.ca = store;
        cfg.owns_ca = owned;
    }

    /// Sets the protocols of ALPN, in order of preference.
    pub fn setAlpn(cfg: *Config, protocols: []const []const u8) error{ OutOfMemory, TooMany, BadName }!void {
        if (protocols.len > max_alpn) return error.TooMany;
        for (protocols) |p| if (p.len == 0 or p.len > 255) return error.BadName;
        var list: std.ArrayList([]u8) = .empty;
        errdefer {
            for (list.items) |p| cfg.gpa.free(p);
            list.deinit(cfg.gpa);
        }
        for (protocols) |p| try list.append(cfg.gpa, try cfg.gpa.dupe(u8, p));
        for (cfg.alpn.items) |p| cfg.gpa.free(p);
        cfg.alpn.deinit(cfg.gpa);
        cfg.alpn = list;
    }

    /// Adds a certificate chain of this end, as PEM text, with its private
    /// key, as PEM text that `password` decrypts when it is encrypted.
    pub fn addIdentity(cfg: *Config, cert_text: []const u8, key_text: []const u8, password: ?[]const u8) OwnError!void {
        if (cfg.identities.items.len >= max_identities) return error.TooMany;
        const gpa = cfg.gpa;
        var chain: std.ArrayList([]u8) = .empty;
        errdefer {
            for (chain.items) |c| gpa.free(c);
            chain.deinit(gpa);
        }
        try readCertificates(gpa, cert_text, &chain);
        if (chain.items.len == 0) return error.BadCertificate;

        const der = pem.privateKeyDer(gpa, key_text, password) catch |e| return switch (e) {
            error.BadPem => error.BadKey,
            error.PasswordRequired => error.PasswordRequired,
            error.WrongPassword => error.WrongPassword,
            error.UnsupportedEncryption => error.UnsupportedEncryption,
            error.OutOfMemory => error.OutOfMemory,
        };
        defer {
            std.crypto.secureZero(u8, der);
            gpa.free(der);
        }
        const key = cryptokey.fromDer(der) catch return error.BadKey;
        if (!key.private) return error.BadKey;

        const id = try gpa.create(Identity);
        errdefer gpa.destroy(id);
        id.* = .{ .chain = undefined, .leaf = undefined, .key = key };
        id.chain = try chain.toOwnedSlice(gpa);
        id.leaf = x509.parse(id.chain[0]) catch unreachable;
        errdefer {
            for (id.chain) |c| gpa.free(c);
            gpa.free(id.chain);
        }
        if (!keyMatches(&id.key, id.leaf.key)) return error.BadKey;
        try cfg.identities.append(gpa, id);
    }

    /// The identity a server presents to a client that asked for `name`
    /// through SNI and accepts the schemes `peer_schemes`. A name that no
    /// certificate carries gets the first identity that fits, and the
    /// client decides whether to accept it.
    pub fn pickIdentity(cfg: *const Config, name: ?[]const u8, peer_schemes: []const u16, v: suites.Version) ?*Identity {
        var first: ?*Identity = null;
        for (cfg.identities.items) |id| {
            if (pickScheme(id, peer_schemes, v) == null) continue;
            if (first == null) first = id;
            if (name) |n| if (x509.matchesHost(&id.leaf, n)) return id;
        }
        return first;
    }
};

/// Reads every certificate of a PEM text, or of DER bytes. Any block that
/// does not parse fails the whole text, so a typing error in a chain does
/// not go unseen.
pub fn readCertificates(gpa: std.mem.Allocator, text: []const u8, out: *std.ArrayList([]u8)) OwnError!void {
    if (!pem.looksLikePem(text)) {
        _ = x509.parse(text) catch return error.BadCertificate;
        try out.append(gpa, try gpa.dupe(u8, text));
        return;
    }
    var it = pem.iterate(text);
    while (it.next() catch return error.BadCertificate) |b| {
        if (!std.mem.eql(u8, b.label, "CERTIFICATE")) continue;
        const der = pem.decodeBody(gpa, b.body) catch |e| return switch (e) {
            error.BadPem => error.BadCertificate,
            error.OutOfMemory => error.OutOfMemory,
        };
        errdefer gpa.free(der);
        _ = x509.parse(der) catch return error.BadCertificate;
        try out.append(gpa, der);
    }
}

/// Adds the certificates of a PEM text to `store`. Returns how many did
/// not parse. A text whose every block fails, or that holds none, fails.
pub fn addPemToStore(store: *x509.Store, text: []const u8) error{ BadCertificate, OutOfMemory }!usize {
    var it = pem.iterate(text);
    var added: usize = 0;
    var failed: usize = 0;
    while (it.next() catch return error.BadCertificate) |b| {
        if (!std.mem.eql(u8, b.label, "CERTIFICATE") and !std.mem.eql(u8, b.label, "TRUSTED CERTIFICATE")) continue;
        const der = pem.decodeBody(store.gpa, b.body) catch |e| switch (e) {
            error.BadPem => {
                failed += 1;
                continue;
            },
            error.OutOfMemory => return error.OutOfMemory,
        };
        defer store.gpa.free(der);
        store.addDer(der) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                failed += 1;
                continue;
            },
        };
        added += 1;
    }
    if (added == 0) return error.BadCertificate;
    return failed;
}

fn keyMatches(k: *const cryptokey.Key, cert_key: x509.PublicKey) bool {
    return switch (cert_key) {
        .rsa => |r| k.kind == .rsa and std.mem.eql(u8, k.n.slice(), r.n) and std.mem.eql(u8, k.e.slice(), trimZeros(r.e)),
        .p256 => |p| k.kind == .p256 and std.mem.eql(u8, k.publicBytes(), p),
        .p384 => |p| k.kind == .p384 and std.mem.eql(u8, k.publicBytes(), p),
        .ed25519 => |p| k.kind == .ed25519 and std.mem.eql(u8, k.publicBytes(), p),
    };
}

fn trimZeros(b: []const u8) []const u8 {
    var s = b;
    while (s.len > 0 and s[0] == 0) s = s[1..];
    return s;
}

/// The scheme this end signs with for `id`: the first of its preferences
/// that the peer lists and that fits the key in version `v`.
pub fn pickScheme(id: *const Identity, peer_schemes: []const u16, v: suites.Version) ?suites.Scheme {
    const kt = id.keyType();
    for (suites.sign_schemes) |s| {
        if (!s.fits(kt, v)) continue;
        // In TLS 1.3 an ECDSA key signs with the scheme of its own curve.
        for (peer_schemes) |p| if (p == @backingInt(s)) return s;
    }
    return null;
}

pub const max_signature = 512;

/// Signs `msg` with the key of `id` under `scheme`.
pub fn sign(id: *const Identity, scheme: suites.Scheme, msg: []const u8, rng: suites.Rng, out: *[max_signature]u8) error{SignFailed}![]const u8 {
    var noise: [64]u8 = undefined;
    rng.bytes(&noise);
    defer std.crypto.secureZero(u8, &noise);
    switch (scheme) {
        inline .ecdsa_secp256r1_sha256, .ecdsa_secp384r1_sha384, .ecdsa_secp521r1_sha512 => |s| {
            const H = switch (s) {
                .ecdsa_secp256r1_sha256 => std.crypto.hash.sha2.Sha256,
                .ecdsa_secp384r1_sha384 => std.crypto.hash.sha2.Sha384,
                else => std.crypto.hash.sha2.Sha512,
            };
            switch (id.key.kind) {
                inline .p256, .p384 => |kind| {
                    const C = if (kind == .p256) std.crypto.ecc.P256 else std.crypto.ecc.P384;
                    const S = std.crypto.sign.ecdsa.Ecdsa(C, H);
                    const sk = S.SecretKey.fromBytes(id.key.secret[0..S.SecretKey.encoded_length].*) catch return error.SignFailed;
                    const kp = S.KeyPair.fromSecretKey(sk) catch return error.SignFailed;
                    const sig = kp.sign(msg, noise[0..S.noise_length].*) catch return error.SignFailed;
                    var der_buf: [S.Signature.der_encoded_length_max]u8 = undefined;
                    const der = sig.toDer(&der_buf);
                    @memcpy(out[0..der.len], der);
                    return out[0..der.len];
                },
                else => return error.SignFailed,
            }
        },
        else => {
            const alg: cryptokey.Algorithm = switch (scheme) {
                .rsa_pkcs1_sha256 => .rs256,
                .rsa_pkcs1_sha384 => .rs384,
                .rsa_pkcs1_sha512 => .rs512,
                .rsa_pss_rsae_sha256 => .ps256,
                .rsa_pss_rsae_sha384 => .ps384,
                .rsa_pss_rsae_sha512 => .ps512,
                .ed25519 => .eddsa,
                else => unreachable,
            };
            var buf: [cryptokey.max_signature]u8 = undefined;
            const sig = cryptokey.sign(&id.key, alg, msg, &noise, &buf) catch return error.SignFailed;
            if (sig.len > out.len) return error.SignFailed;
            @memcpy(out[0..sig.len], sig);
            return out[0..sig.len];
        },
    }
}
