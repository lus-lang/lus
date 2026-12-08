//! The native TLS layer of `src/tls` against Mbed TLS, which only this
//! test binary links. Each test joins a native connection and a
//! connection of Mbed TLS in memory, in both roles, and runs a handshake
//! and an exchange of data across every version, cipher suite, group, and
//! key type the two share, plus a HelloRetryRequest, client certificates,
//! ALPN, and the failures of verification.

const std = @import("std");
const tls = @import("tls/root.zig");
const x509 = tls.x509;
const suites = tls.suites;
const cryptokey = @import("lib/cryptokey.zig");

const gpa = std.testing.allocator;
const io = std.testing.io;

// ---------------------------------------------------------------------
// Mbed TLS through the C interface of src/tls/shim.c

const MChain = opaque {};
const MConfig = opaque {};
const MConn = opaque {};
const SendFn = *const fn (ctx: ?*anyopaque, buf: [*]const u8, len: usize) callconv(.c) c_int;
const RecvFn = *const fn (ctx: ?*anyopaque, buf: [*]u8, len: usize) callconv(.c) c_int;

extern fn lus_tls_init() c_int;
extern fn lus_tls_chain_new() ?*MChain;
extern fn lus_tls_chain_add_pem(c: *MChain, pem: [*]const u8, len: usize) c_int;
extern fn lus_tls_config_new(server: c_int) ?*MConfig;
extern fn lus_tls_config_free(cfg: ?*MConfig) void;
extern fn lus_tls_config_ca(cfg: *MConfig, ca: *MChain, owned: c_int) void;
extern fn lus_tls_config_verify(cfg: *MConfig, verify: c_int) void;
extern fn lus_tls_config_own(cfg: *MConfig, cert: [*]const u8, cert_len: usize, key: [*]const u8, key_len: usize, password: ?[*]const u8, password_len: usize, which: *c_int) c_int;
extern fn lus_tls_config_alpn(cfg: *MConfig, text: [*]const u8, len: usize, n: c_int) c_int;
extern fn lus_tls_new(cfg: *MConfig, servername: ?[*:0]const u8, io: ?*anyopaque, send: SendFn, recv: RecvFn, err: *c_int) ?*MConn;
extern fn lus_tls_free(t: ?*MConn) void;
extern fn lus_tls_handshake(t: *MConn) c_int;
extern fn lus_tls_read(t: *MConn, buf: [*]u8, len: usize) c_int;
extern fn lus_tls_write(t: *MConn, buf: [*]const u8, len: usize) c_int;
extern fn lus_tls_close_notify(t: *MConn) c_int;
extern fn lus_tls_version(t: *MConn) ?[*:0]const u8;
extern fn lus_tls_alpn(t: *MConn) ?[*:0]const u8;

const want_read: c_int = -0x6900;
const want_write: c_int = -0x6880;
const peer_close_notify: c_int = -0x7880;

/// The Mbed TLS end of a connection in memory.
const Mbed = struct {
    in: *tls.Pipe,
    out: *tls.Pipe,
    conn: *MConn = undefined,

    fn send(ctx: ?*anyopaque, buf: [*]const u8, len: usize) callconv(.c) c_int {
        const m: *Mbed = @ptrCast(@alignCast(ctx.?));
        m.out.data.appendSlice(gpa, buf[0..len]) catch return want_write;
        return @intCast(len);
    }

    fn recv(ctx: ?*anyopaque, buf: [*]u8, len: usize) callconv(.c) c_int {
        const m: *Mbed = @ptrCast(@alignCast(ctx.?));
        const rest = m.in.data.items.len - m.in.pos;
        if (rest == 0) return if (m.in.closed) 0 else want_read;
        const n = @min(len, rest);
        @memcpy(buf[0..n], m.in.data.items[m.in.pos..][0..n]);
        m.in.pos += n;
        return @intCast(n);
    }
};

fn mbedConfig(server: bool) !*MConfig {
    if (lus_tls_init() != 0) return error.MbedUnavailable;
    return lus_tls_config_new(@intFromBool(server)) orelse error.OutOfMemory;
}

fn mbedTrust(cfg: *MConfig, pem: []const u8) !void {
    const chain = lus_tls_chain_new() orelse return error.OutOfMemory;
    if (lus_tls_chain_add_pem(chain, pem.ptr, pem.len) < 0) return error.BadCertificate;
    lus_tls_config_ca(cfg, chain, 1);
}

fn mbedOwn(cfg: *MConfig, id: *const tls.TestIdentity) !void {
    var which: c_int = 0;
    if (lus_tls_config_own(cfg, id.cert.items.ptr, id.cert.items.len, id.key.items.ptr, id.key.items.len, null, 0, &which) != 0)
        return error.BadIdentity;
}

fn mbedAlpn(cfg: *MConfig, comptime names: []const []const u8) !void {
    comptime var text: []const u8 = "";
    inline for (names) |n| text = text ++ n ++ "\x00";
    if (lus_tls_config_alpn(cfg, text.ptr, text.len, names.len) != 0) return error.OutOfMemory;
}

// ---------------------------------------------------------------------
// Identities

const TestRng = struct {
    var prng = std.Random.DefaultPrng.init(0x6f7261636c65);
    fn fill(_: ?*anyopaque, buf: []u8) void {
        prng.random().bytes(buf);
    }
    const rng: suites.Rng = .{ .ctx = null, .fill = fill };
};

const KeyKind = enum { p256, p384, rsa };

fn identity(kind: KeyKind, cn: []const u8) !tls.TestIdentity {
    return switch (kind) {
        .p256 => tls.TestIdentity.selfSigned(gpa, .p256, cn, TestRng.rng),
        .p384 => tls.TestIdentity.selfSigned(gpa, .p384, cn, TestRng.rng),
        .rsa => blk: {
            const der = try tls.pem.privateKeyDer(gpa, @embedFile("tls/testdata/rsa2048.pem"), null);
            defer gpa.free(der);
            const key = try cryptokey.fromDer(der);
            break :blk tls.TestIdentity.fromKey(gpa, &key, cn, &.{cn});
        },
    };
}

fn nativeConfig(server: bool) !*tls.Config {
    const cfg = try tls.Config.create(gpa, io, server);
    cfg.rng_override = TestRng.rng;
    cfg.now_override = x509.daysFromCivil(2030, 6, 1) * 86400;
    return cfg;
}

fn nativeTrust(cfg: *tls.Config, pem: []const u8) !void {
    const store = try gpa.create(x509.Store);
    store.* = x509.Store.init(gpa);
    _ = tls.config.addPemToStore(store, pem) catch |e| {
        store.deinit();
        gpa.destroy(store);
        return e;
    };
    cfg.setCa(store, true);
}

// ---------------------------------------------------------------------
// One connection

const Role = enum { native_client, native_server };

const Link = struct {
    c2s: tls.Pipe = .{},
    s2c: tls.Pipe = .{},
    nend: tls.MemoryEnd = undefined,
    mbed: Mbed = undefined,
    native: *tls.Conn = undefined,
    role: Role,

    fn init(l: *Link, role: Role, ncfg: *tls.Config, mcfg: *MConfig, servername: [:0]const u8) !void {
        l.* = .{ .role = role };
        const n_in, const n_out = if (role == .native_client) .{ &l.s2c, &l.c2s } else .{ &l.c2s, &l.s2c };
        l.nend = .{ .gpa = gpa, .in = n_in, .out = n_out };
        l.mbed = .{ .in = n_out, .out = n_in };
        l.native = try tls.Conn.create(gpa, ncfg, if (role == .native_client) servername else null, l.nend.transport());
        errdefer l.native.destroy();
        var err: c_int = 0;
        l.mbed.conn = lus_tls_new(mcfg, if (role == .native_server) servername.ptr else null, &l.mbed, Mbed.send, Mbed.recv, &err) orelse return error.MbedFailed;
    }

    fn deinit(l: *Link) void {
        l.native.destroy();
        lus_tls_free(l.mbed.conn);
        l.c2s.data.deinit(gpa);
        l.s2c.data.deinit(gpa);
    }

    /// Runs both handshakes to their end. Fails with the side that failed.
    fn handshake(l: *Link) !void {
        var native_done = false;
        var mbed_done = false;
        var rounds: usize = 0;
        while (!native_done or !mbed_done) : (rounds += 1) {
            if (rounds > 200) return error.HandshakeStuck;
            if (!native_done) {
                if (l.native.handshake()) |_| {
                    native_done = true;
                } else |e| switch (e) {
                    error.WantRead, error.WantWrite => {},
                    else => {
                        _ = lus_tls_handshake(l.mbed.conn);
                        return error.NativeFailed;
                    },
                }
            }
            if (!mbed_done) {
                const r = lus_tls_handshake(l.mbed.conn);
                if (r == 0) {
                    mbed_done = true;
                } else if (r != want_read and r != want_write) {
                    _ = l.native.handshake() catch {};
                    return error.MbedFailed;
                }
            }
        }
    }

    /// Sends data larger than a record each way and checks it arrives.
    fn exchange(l: *Link) !void {
        var big: [40000]u8 = undefined;
        for (&big, 0..) |*b, i| b.* = @truncate(i *% 31 +% 7);
        // Native to Mbed TLS.
        try std.testing.expectEqual(big.len, try l.native.write(&big));
        var got: std.ArrayList(u8) = .empty;
        defer got.deinit(gpa);
        var buf: [8192]u8 = undefined;
        var rounds: usize = 0;
        while (got.items.len < big.len) : (rounds += 1) {
            if (rounds > 1000) return error.ExchangeStuck;
            const r = lus_tls_read(l.mbed.conn, &buf, buf.len);
            if (r > 0) try got.appendSlice(gpa, buf[0..@intCast(r)]) else if (r != want_read) return error.MbedReadFailed;
        }
        try std.testing.expectEqualSlices(u8, &big, got.items);
        // Mbed TLS to native.
        var sent: usize = 0;
        while (sent < big.len) {
            const r = lus_tls_write(l.mbed.conn, big[sent..].ptr, big.len - sent);
            if (r < 0) return error.MbedWriteFailed;
            sent += @intCast(r);
        }
        got.clearRetainingCapacity();
        while (got.items.len < big.len) {
            const n = try l.native.read(&buf);
            try got.appendSlice(gpa, buf[0..n]);
        }
        try std.testing.expectEqualSlices(u8, &big, got.items);
    }

    /// Closes from the native side, then from Mbed TLS, and checks that
    /// each side sees the close_notify of the other.
    fn close(l: *Link) !void {
        try l.native.closeNotify();
        var buf: [16]u8 = undefined;
        try std.testing.expectEqual(peer_close_notify, lus_tls_read(l.mbed.conn, &buf, buf.len));
        _ = lus_tls_close_notify(l.mbed.conn);
        try std.testing.expectError(error.Closed, l.native.read(&buf));
    }

    fn mbedVersion(l: *Link) []const u8 {
        return std.mem.span(lus_tls_version(l.mbed.conn) orelse return "");
    }
};

fn keyFits(kind: KeyKind, s: suites.Suite) bool {
    if (s.version() == .tls13) return true;
    const ecdsa = s.auth() == .ecdsa;
    return ecdsa == (kind != .rsa);
}

/// One handshake and exchange with `suite` and `group` between a native
/// end in `role` and Mbed TLS, with a server identity of `kind`.
fn interop(role: Role, kind: KeyKind, suite: suites.Suite, group: ?suites.Group) !void {
    var id = try identity(kind, "localhost");
    defer id.deinit();
    const ncfg = try nativeConfig(role == .native_server);
    defer ncfg.release();
    const mcfg = try mbedConfig(role == .native_client);
    defer lus_tls_config_free(mcfg);

    const one = [_]suites.Suite{suite};
    if (suite.version() == .tls13) ncfg.tls13_suites = &one else ncfg.tls12_suites = &one;
    ncfg.min_version = suite.version();
    ncfg.max_version = suite.version();
    const g = [_]suites.Group{group orelse .x25519};
    if (group != null) ncfg.groups = &g;

    if (role == .native_client) {
        try mbedOwn(mcfg, &id);
        try nativeTrust(ncfg, id.cert.items);
    } else {
        try ncfg.addIdentity(id.cert.items, id.key.items, null);
        try mbedTrust(mcfg, id.cert.items);
    }
    var l: Link = undefined;
    try l.init(role, ncfg, mcfg, "localhost");
    defer l.deinit();
    l.handshake() catch |e| {
        std.debug.print("{s} {s} {s} {s}: native '{s}'\n", .{ @tagName(role), @tagName(kind), suite.name(), if (group) |gr| gr.name() else "default", l.native.failureText() });
        return e;
    };
    try std.testing.expectEqualStrings(l.native.versionName().?, l.mbedVersion());
    try std.testing.expectEqual(suite, l.native.suite.?);
    if (group) |gr| try std.testing.expectEqual(gr, l.native.group.?);
    try l.exchange();
    try l.close();
}

/// The groups that Mbed TLS implements.
const shared_groups = [_]suites.Group{ .x25519, .secp256r1, .secp384r1 };

test "every suite of both versions against Mbed TLS, in both roles" {
    for ([_]Role{ .native_client, .native_server }) |role| {
        for ([_]KeyKind{ .p256, .p384, .rsa }) |kind| {
            for (suites.tls13_suites ++ suites.tls12_suites) |suite| {
                if (!keyFits(kind, suite)) continue;
                try interop(role, kind, suite, null);
            }
        }
    }
}

test "every group Mbed TLS knows, in both versions and both roles" {
    for ([_]Role{ .native_client, .native_server }) |role| {
        // In TLS 1.2 the groups of the client also bound the curve of an
        // ECDSA certificate (RFC 8422, section 5.1), so that version runs
        // with an RSA certificate. A native server that accepts only a
        // group the client sent no share for answers with a
        // HelloRetryRequest.
        for (shared_groups) |g| {
            try interop(role, .p256, .tls13_aes_128_gcm_sha256, g);
            try interop(role, .rsa, .ecdhe_rsa_aes_128_gcm_sha256, g);
        }
    }
}

test "a native client presents its certificate to an Mbed TLS server that asks" {
    for ([_]suites.Suite{ .tls13_aes_128_gcm_sha256, .ecdhe_ecdsa_aes_256_gcm_sha384, .ecdhe_rsa_aes_128_gcm_sha256 }) |suite| {
        for ([_]KeyKind{ .p256, .p384, .rsa }) |ckind| {
            const skind: KeyKind = if (suite.version() == .tls12 and suite.auth() == .rsa) .rsa else .p256;
            var sid = try identity(skind, "localhost");
            defer sid.deinit();
            var cid = try identity(ckind, "client");
            defer cid.deinit();
            const ncfg = try nativeConfig(false);
            defer ncfg.release();
            const one = [_]suites.Suite{suite};
            if (suite.version() == .tls13) ncfg.tls13_suites = &one else ncfg.tls12_suites = &one;
            ncfg.min_version = suite.version();
            ncfg.max_version = suite.version();
            try nativeTrust(ncfg, sid.cert.items);
            try ncfg.addIdentity(cid.cert.items, cid.key.items, null);
            const mcfg = try mbedConfig(true);
            defer lus_tls_config_free(mcfg);
            try mbedOwn(mcfg, &sid);
            try mbedTrust(mcfg, cid.cert.items);
            lus_tls_config_verify(mcfg, 1);
            var l: Link = undefined;
            try l.init(.native_client, ncfg, mcfg, "localhost");
            defer l.deinit();
            l.handshake() catch |e| {
                std.debug.print("client cert {s} {s}: native '{s}'\n", .{ suite.name(), @tagName(ckind), l.native.failureText() });
                return e;
            };
            try l.exchange();
            try l.close();
        }
    }
}

test "an Mbed TLS server refuses a native client without a certificate" {
    var sid = try identity(.p256, "localhost");
    defer sid.deinit();
    var other = try identity(.p256, "client");
    defer other.deinit();
    const ncfg = try nativeConfig(false);
    defer ncfg.release();
    try nativeTrust(ncfg, sid.cert.items);
    const mcfg = try mbedConfig(true);
    defer lus_tls_config_free(mcfg);
    try mbedOwn(mcfg, &sid);
    try mbedTrust(mcfg, other.cert.items);
    lus_tls_config_verify(mcfg, 1);
    var l: Link = undefined;
    try l.init(.native_client, ncfg, mcfg, "localhost");
    defer l.deinit();
    try std.testing.expectError(error.MbedFailed, l.handshake());
}

test "ALPN agrees with Mbed TLS in both roles" {
    for ([_]Role{ .native_client, .native_server }) |role| {
        var id = try identity(.p256, "localhost");
        defer id.deinit();
        const ncfg = try nativeConfig(role == .native_server);
        defer ncfg.release();
        const mcfg = try mbedConfig(role == .native_client);
        defer lus_tls_config_free(mcfg);
        if (role == .native_client) {
            try mbedOwn(mcfg, &id);
            try nativeTrust(ncfg, id.cert.items);
            try ncfg.setAlpn(&.{ "h2", "http/1.1" });
            try mbedAlpn(mcfg, &.{"http/1.1"});
        } else {
            try ncfg.addIdentity(id.cert.items, id.key.items, null);
            try mbedTrust(mcfg, id.cert.items);
            try ncfg.setAlpn(&.{"http/1.1"});
            try mbedAlpn(mcfg, &.{ "h2", "http/1.1" });
        }
        var l: Link = undefined;
        try l.init(role, ncfg, mcfg, "localhost");
        defer l.deinit();
        try l.handshake();
        try std.testing.expectEqualStrings("http/1.1", l.native.alpn.?);
        try std.testing.expectEqualStrings("http/1.1", std.mem.span(lus_tls_alpn(l.mbed.conn).?));
    }
}

test "each side refuses the certificate of the other for a wrong name or an unknown issuer" {
    var id = try identity(.p256, "localhost");
    defer id.deinit();
    var stranger = try identity(.p256, "localhost");
    defer stranger.deinit();
    {
        // A native client that expects another name.
        const ncfg = try nativeConfig(false);
        defer ncfg.release();
        try nativeTrust(ncfg, id.cert.items);
        const mcfg = try mbedConfig(true);
        defer lus_tls_config_free(mcfg);
        try mbedOwn(mcfg, &id);
        var l: Link = undefined;
        try l.init(.native_client, ncfg, mcfg, "elsewhere.test");
        defer l.deinit();
        try std.testing.expectError(error.NativeFailed, l.handshake());
        try std.testing.expectEqual(x509.Failure.name_mismatch, l.native.verify_failure.?);
    }
    {
        // An Mbed TLS client that trusts another certificate.
        const ncfg = try nativeConfig(true);
        defer ncfg.release();
        try ncfg.addIdentity(id.cert.items, id.key.items, null);
        const mcfg = try mbedConfig(false);
        defer lus_tls_config_free(mcfg);
        try mbedTrust(mcfg, stranger.cert.items);
        var l: Link = undefined;
        try l.init(.native_server, ncfg, mcfg, "localhost");
        defer l.deinit();
        try std.testing.expectError(error.MbedFailed, l.handshake());
        try std.testing.expect(l.native.peer_alert != null);
    }
}
