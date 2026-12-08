//! Tests of whole connections in memory: every version, cipher suite,
//! group, and key type against each other, path validation over chains
//! the tests issue, transports that deliver a byte at a time, KeyUpdate,
//! closing, and damaged traffic, which must fail cleanly and never hang.

const std = @import("std");
const root = @import("root.zig");
const conn = @import("conn.zig");
const config = @import("config.zig");
const suites = @import("suites.zig");
const x509 = @import("x509.zig");
const pem = @import("pem.zig");
const testcert = @import("testcert.zig");
const cryptokey = @import("../lib/cryptokey.zig");

const gpa = std.testing.allocator;
const Config = config.Config;
const Pair = root.Pair;

/// Randomness for the tests that differs between runs only in its seed.
const TestRng = struct {
    var prng = std.Random.DefaultPrng.init(0x6c7573);
    fn fill(_: ?*anyopaque, buf: []u8) void {
        prng.random().bytes(buf);
    }
    const rng: suites.Rng = .{ .ctx = null, .fill = fill };
};

const io = std.testing.io;

fn newConfig(server: bool) !*Config {
    const cfg = try Config.create(gpa, io, server);
    cfg.rng_override = TestRng.rng;
    cfg.now_override = x509.daysFromCivil(2030, 6, 1) * 86400;
    return cfg;
}

const rsa_pem = @embedFile("testdata/rsa2048.pem");

/// A server identity of `kind` for "localhost" and its trust store, which
/// holds the self-signed certificate.
const Fixture = struct {
    server: *Config,
    client: *Config,

    fn init(kind: cryptokey.Kind) !Fixture {
        const scfg = try newConfig(true);
        errdefer scfg.release();
        const ccfg = try newConfig(false);
        errdefer ccfg.release();
        var id = try makeIdentity(kind, "localhost");
        defer id.deinit();
        try scfg.addIdentity(id.cert.items, id.key.items, null);
        const store = try gpa.create(x509.Store);
        store.* = x509.Store.init(gpa);
        _ = try config.addPemToStore(store, id.cert.items);
        ccfg.setCa(store, true);
        return .{ .server = scfg, .client = ccfg };
    }

    fn deinit(f: *Fixture) void {
        f.server.release();
        f.client.release();
    }
};

fn makeIdentity(kind: cryptokey.Kind, cn: []const u8) !root.TestIdentity {
    if (kind == .rsa) {
        const der = try pem.privateKeyDer(gpa, rsa_pem, null);
        defer gpa.free(der);
        const key = try cryptokey.fromDer(der);
        return root.TestIdentity.fromKey(gpa, &key, cn, &.{cn});
    }
    return root.TestIdentity.selfSigned(gpa, kind, cn, TestRng.rng);
}

fn exchange(p: *Pair) !void {
    try p.handshake();
    // Data both ways, larger than a record.
    var big: [40000]u8 = undefined;
    for (&big, 0..) |*b, i| b.* = @truncate(i * 7);
    var sent: usize = 0;
    while (sent < big.len) sent += try p.client.write(big[sent..@min(big.len, sent + 16384)]);
    var got: [40000]u8 = undefined;
    var n: usize = 0;
    while (n < big.len) {
        n += p.server.read(got[n..]) catch |e| switch (e) {
            error.WantRead => return error.TestUnexpectedResult,
            else => return e,
        };
    }
    try std.testing.expectEqualSlices(u8, &big, &got);
    _ = try p.server.write("pong");
    var small: [8]u8 = undefined;
    const k = try p.client.read(&small);
    try std.testing.expectEqualStrings("pong", small[0..k]);
}

test "handshakes across versions, key types, and suites" {
    const kinds = [_]cryptokey.Kind{ .p256, .p384, .ed25519, .rsa };
    for (kinds) |kind| {
        for ([_]suites.Version{ .tls12, .tls13 }) |v| {
            const list: []const suites.Suite = if (v == .tls13) suites.tls13_suites else suites.tls12_suites;
            for (list) |suite| {
                if (v == .tls12) {
                    const want: suites.Auth = if (kind == .rsa) .rsa else .ecdsa;
                    if (suite.auth() != want) continue;
                }
                var f = try Fixture.init(kind);
                defer f.deinit();
                f.client.max_version = v;
                f.server.max_version = v;
                if (v == .tls13) f.client.tls13_suites = &.{suite} else f.client.tls12_suites = &.{suite};
                var p: Pair = undefined;
                try p.init(gpa, f.client, f.server, "localhost");
                defer p.deinit();
                exchange(&p) catch |e| {
                    std.debug.print("{s} {s} {s}: client '{s}' server '{s}'\n", .{ @tagName(kind), @tagName(v), suite.name(), p.client.failureText(), p.server.failureText() });
                    return e;
                };
                try std.testing.expectEqual(v, p.client.version.?);
                try std.testing.expectEqual(suite, p.client.suite.?);
                try std.testing.expectEqual(suite, p.server.suite.?);
            }
        }
    }
}

test "every group, with and without a HelloRetryRequest" {
    for (suites.groups) |g| {
        // The client offers a share for the group itself.
        {
            var f = try Fixture.init(.p256);
            defer f.deinit();
            f.client.groups = &.{g};
            f.server.groups = &.{g};
            var p: Pair = undefined;
            try p.init(gpa, f.client, f.server, "localhost");
            defer p.deinit();
            try exchange(&p);
            try std.testing.expectEqual(g, p.client.group.?);
        }
        // The client sends shares for two other groups, and the server
        // asks for this one.
        {
            var f = try Fixture.init(.p256);
            defer f.deinit();
            const all = suites.groups;
            var others: [4]suites.Group = undefined;
            var n: usize = 0;
            for (all) |o| if (o != g) {
                others[n] = o;
                n += 1;
            };
            others[n] = g;
            const client_groups = try gpa.dupe(suites.Group, others[0 .. n + 1]);
            defer gpa.free(client_groups);
            f.client.groups = client_groups;
            const server_groups = try gpa.dupe(suites.Group, &.{g});
            defer gpa.free(server_groups);
            f.server.groups = server_groups;
            var p: Pair = undefined;
            try p.init(gpa, f.client, f.server, "localhost");
            defer p.deinit();
            exchange(&p) catch |e| {
                std.debug.print("HRR {s}: client '{s}' server '{s}'\n", .{ g.name(), p.client.failureText(), p.server.failureText() });
                return e;
            };
            try std.testing.expectEqual(g, p.client.group.?);
        }
    }
}

test "one byte at a time" {
    for ([_]suites.Version{ .tls12, .tls13 }) |v| {
        var f = try Fixture.init(.p256);
        defer f.deinit();
        f.client.max_version = v;
        var p: Pair = undefined;
        try p.init(gpa, f.client, f.server, "localhost");
        defer p.deinit();
        p.cend.chunk = 1;
        p.send.chunk = 1;
        try exchange(&p);
    }
}

test "ALPN picks the first protocol of the server that the client offers" {
    var f = try Fixture.init(.p256);
    defer f.deinit();
    try f.client.setAlpn(&.{ "h2", "http/1.1" });
    try f.server.setAlpn(&.{ "http/1.1", "h2" });
    var p: Pair = undefined;
    try p.init(gpa, f.client, f.server, "localhost");
    defer p.deinit();
    try p.handshake();
    try std.testing.expectEqualStrings("http/1.1", p.client.alpn.?);
    try std.testing.expectEqualStrings("http/1.1", p.server.alpn.?);
}

test "ALPN without a common protocol fails" {
    var f = try Fixture.init(.p256);
    defer f.deinit();
    try f.client.setAlpn(&.{"h2"});
    try f.server.setAlpn(&.{"http/1.1"});
    var p: Pair = undefined;
    try p.init(gpa, f.client, f.server, "localhost");
    defer p.deinit();
    try std.testing.expectError(error.Protocol, p.handshake());
    try std.testing.expect(std.mem.indexOf(u8, p.server.failureText(), "ALPN") != null);
}

test "a client refuses a certificate for another name and an untrusted one" {
    {
        var f = try Fixture.init(.p256);
        defer f.deinit();
        var p: Pair = undefined;
        try p.init(gpa, f.client, f.server, "example.test");
        defer p.deinit();
        try std.testing.expectError(error.Protocol, p.handshake());
        try std.testing.expectEqual(x509.Failure.name_mismatch, p.client.verify_failure.?);
        try std.testing.expectEqual(conn.Alert.bad_certificate, p.server.peer_alert.?);
    }
    {
        var f = try Fixture.init(.p256);
        defer f.deinit();
        const empty = try gpa.create(x509.Store);
        empty.* = x509.Store.init(gpa);
        f.client.setCa(empty, true);
        var p: Pair = undefined;
        try p.init(gpa, f.client, f.server, "localhost");
        defer p.deinit();
        try std.testing.expectError(error.Protocol, p.handshake());
        try std.testing.expectEqual(x509.Failure.untrusted, p.client.verify_failure.?);
        try std.testing.expectEqual(conn.Alert.unknown_ca, p.server.peer_alert.?);
    }
    {
        // Without verification, the same handshake succeeds.
        var f = try Fixture.init(.p256);
        defer f.deinit();
        f.client.verify = false;
        var p: Pair = undefined;
        try p.init(gpa, f.client, f.server, "elsewhere.test");
        defer p.deinit();
        try exchange(&p);
    }
}

test "a server picks its certificate by SNI" {
    const scfg = try newConfig(true);
    defer scfg.release();
    var a = try makeIdentity(.p256, "a.test");
    defer a.deinit();
    var b = try makeIdentity(.ed25519, "b.test");
    defer b.deinit();
    try scfg.addIdentity(a.cert.items, a.key.items, null);
    try scfg.addIdentity(b.cert.items, b.key.items, null);
    for ([_][]const u8{ "a.test", "b.test" }) |name| {
        const ccfg = try newConfig(false);
        defer ccfg.release();
        const store = try gpa.create(x509.Store);
        store.* = x509.Store.init(gpa);
        _ = try config.addPemToStore(store, a.cert.items);
        _ = try config.addPemToStore(store, b.cert.items);
        ccfg.setCa(store, true);
        var p: Pair = undefined;
        try p.init(gpa, ccfg, scfg, name);
        defer p.deinit();
        try exchange(&p);
        try std.testing.expectEqualStrings(name, p.server.servername.?);
    }
}

test "KeyUpdate in both directions keeps the connection working" {
    var f = try Fixture.init(.p256);
    defer f.deinit();
    var p: Pair = undefined;
    try p.init(gpa, f.client, f.server, "localhost");
    defer p.deinit();
    try p.handshake();
    for (0..5) |_| {
        try p.client.sendKeyUpdate(true);
        _ = try p.client.write("after update");
        var buf: [64]u8 = undefined;
        const n = try p.server.read(&buf);
        try std.testing.expectEqualStrings("after update", buf[0..n]);
        // The server answered the request with its own KeyUpdate.
        _ = try p.server.write("reply");
        const k = try p.client.read(&buf);
        try std.testing.expectEqualStrings("reply", buf[0..k]);
    }
}

test "close_notify ends reads, and a cut stream reads as Eof" {
    var f = try Fixture.init(.p256);
    defer f.deinit();
    var p: Pair = undefined;
    try p.init(gpa, f.client, f.server, "localhost");
    defer p.deinit();
    try p.handshake();
    try p.server.closeNotify();
    var buf: [16]u8 = undefined;
    try std.testing.expectError(error.Closed, p.client.read(&buf));

    var p2: Pair = undefined;
    try p2.init(gpa, f.client, f.server, "localhost");
    defer p2.deinit();
    try p2.handshake();
    p2.s2c.closed = true;
    try std.testing.expectError(error.Eof, p2.client.read(&buf));
}

test "a plain text peer is not TLS" {
    var f = try Fixture.init(.p256);
    defer f.deinit();
    var p: Pair = undefined;
    try p.init(gpa, f.client, f.server, "localhost");
    defer p.deinit();
    try p.c2s.data.appendSlice(gpa, "GET / HTTP/1.1\r\nHost: x\r\n\r\n");
    try std.testing.expectError(error.Protocol, p.server.handshake());
    try std.testing.expectEqualStrings("the peer does not speak TLS", p.server.failureText());
}

const Damage = struct {
    at: usize,
    seen: usize = 0,
    fn apply(ctx: ?*anyopaque, bytes: []u8) void {
        const d: *Damage = @ptrCast(@alignCast(ctx.?));
        for (bytes) |*b| {
            if (d.seen == d.at) b.* ^= 0x41;
            d.seen += 1;
        }
    }
};

test "damage anywhere in the server's flight fails cleanly" {
    for ([_]suites.Version{ .tls12, .tls13 }) |v| {
        var at: usize = 0;
        var tried: usize = 0;
        while (tried < 400) : ({
            at += 7;
            tried += 1;
        }) {
            var f = try Fixture.init(.p256);
            defer f.deinit();
            f.client.max_version = v;
            f.client.groups = &.{.x25519};
            var p: Pair = undefined;
            try p.init(gpa, f.client, f.server, "localhost");
            defer p.deinit();
            var d: Damage = .{ .at = at };
            p.cend.tamper = Damage.apply;
            p.cend.tamper_ctx = &d;
            const r = p.handshake();
            if (d.seen <= at) break; // past the end of the flight
            if (r) |_| {
                // A flipped bit in a field nobody checks, such as an
                // ignored extension, can pass. The keys then agree only
                // when the transcript does, which Finished proves.
                continue;
            } else |e| switch (e) {
                error.Protocol, error.Closed => {},
                else => return e,
            }
        }
    }
}

test "chains: intermediates in any order, expiry, CA flags, path length, EKU" {
    const now = x509.daysFromCivil(2030, 6, 1) * 86400;
    const root_key = try testcert.makeKey(.p256, 1);
    const int_key = try testcert.makeKey(.p384, 2);
    const leaf_key = try testcert.makeKey(.ed25519, 3);
    const root_der = try testcert.issue(gpa, &root_key, &root_key, "Root", .{ .cn = "Root", .is_ca = true, .key_usage = x509.KeyUsage.key_cert_sign });
    defer gpa.free(root_der);
    const int_der = try testcert.issue(gpa, &int_key, &root_key, "Root", .{ .cn = "Int", .is_ca = true, .path_len = 0 });
    defer gpa.free(int_der);
    const leaf_der = try testcert.issue(gpa, &leaf_key, &int_key, "Int", .{ .cn = "leaf", .dns = &.{"*.example.com"}, .eku_server = true });
    defer gpa.free(leaf_der);
    var store = x509.Store.init(gpa);
    defer store.deinit();
    try store.addDer(root_der);
    const leaf = try x509.parse(leaf_der);
    const int = try x509.parse(int_der);
    const rootc = try x509.parse(root_der);
    const opts: x509.Options = .{ .now = now, .host = "www.example.com" };
    try std.testing.expectEqual(@as(?x509.Failure, null), x509.verify(&.{ leaf, int }, &store, opts));
    // The root and an unrelated extra may come along, in any order.
    const stray_key = try testcert.makeKey(.p256, 9);
    const stray = try testcert.issue(gpa, &stray_key, &stray_key, "Stray", .{ .cn = "Stray", .is_ca = true });
    defer gpa.free(stray);
    try std.testing.expectEqual(@as(?x509.Failure, null), x509.verify(&.{ leaf, try x509.parse(stray), rootc, int }, &store, opts));
    // Without the intermediate there is no path.
    try std.testing.expectEqual(@as(?x509.Failure, .untrusted), x509.verify(&.{leaf}, &store, opts));
    // The wrong name, and a time outside the validity.
    try std.testing.expectEqual(@as(?x509.Failure, .name_mismatch), x509.verify(&.{ leaf, int }, &store, .{ .now = now, .host = "example.com" }));
    try std.testing.expectEqual(@as(?x509.Failure, .expired), x509.verify(&.{ leaf, int }, &store, .{ .now = x509.daysFromCivil(2100, 1, 2) * 86400 }));
    // A client purpose fails on a leaf for servers.
    try std.testing.expectEqual(@as(?x509.Failure, .extended_key_usage), x509.verify(&.{ leaf, int }, &store, .{ .now = now, .purpose = .client }));

    // An intermediate that is not a CA.
    const nca = try testcert.issue(gpa, &int_key, &root_key, "Root", .{ .cn = "Int", .is_ca = false });
    defer gpa.free(nca);
    try std.testing.expectEqual(@as(?x509.Failure, .not_ca), x509.verify(&.{ leaf, try x509.parse(nca) }, &store, opts));

    // A path longer than the length the intermediate allows.
    const sub_key = try testcert.makeKey(.p256, 4);
    const sub = try testcert.issue(gpa, &sub_key, &int_key, "Int", .{ .cn = "Sub", .is_ca = true });
    defer gpa.free(sub);
    const leaf2 = try testcert.issue(gpa, &leaf_key, &sub_key, "Sub", .{ .cn = "leaf", .dns = &.{"www.example.com"} });
    defer gpa.free(leaf2);
    try std.testing.expectEqual(@as(?x509.Failure, .path_length), x509.verify(&.{ try x509.parse(leaf2), try x509.parse(sub), int }, &store, opts));

    // An unknown critical extension makes a certificate unusable.
    const crit = testcert.issue(gpa, &leaf_key, &int_key, "Int", .{ .cn = "leaf", .unknown_critical = true }) catch unreachable;
    defer gpa.free(crit);
    try std.testing.expectError(error.UnsupportedCertificate, x509.parse(crit));
}

test "name constraints of an intermediate bind the leaf" {
    const now = x509.daysFromCivil(2030, 6, 1) * 86400;
    const root_key = try testcert.makeKey(.p256, 11);
    const int_key = try testcert.makeKey(.p256, 12);
    const leaf_key = try testcert.makeKey(.p256, 13);
    const root_der = try testcert.issue(gpa, &root_key, &root_key, "Root", .{ .cn = "Root", .is_ca = true });
    defer gpa.free(root_der);
    // Permitted: example.com and below. Excluded: bad.example.com.
    const permitted = "\x30\x0d\x82\x0bexample.com";
    const excluded = "\x30\x11\x82\x0fbad.example.com";
    const int_der = try testcert.issue(gpa, &int_key, &root_key, "Root", .{ .cn = "Int", .is_ca = true, .permitted = permitted, .excluded = excluded });
    defer gpa.free(int_der);
    var store = x509.Store.init(gpa);
    defer store.deinit();
    try store.addDer(root_der);
    const int = try x509.parse(int_der);
    const cases = [_]struct { name: []const u8, ok: bool }{
        .{ .name = "www.example.com", .ok = true },
        .{ .name = "example.com", .ok = true },
        .{ .name = "x.bad.example.com", .ok = false },
        .{ .name = "example.org", .ok = false },
        .{ .name = "notexample.com", .ok = false },
    };
    for (cases, 0..) |cs, i| {
        const leaf_der = try testcert.issue(gpa, &leaf_key, &int_key, "Int", .{ .cn = "leaf", .dns = &.{cs.name}, .serial = i + 2 });
        defer gpa.free(leaf_der);
        const r = x509.verify(&.{ try x509.parse(leaf_der), int }, &store, .{ .now = now, .host = cs.name });
        if (cs.ok) {
            try std.testing.expectEqual(@as(?x509.Failure, null), r);
        } else {
            try std.testing.expectEqual(@as(?x509.Failure, .name_constraints), r);
        }
    }
}

test "encrypted private keys decrypt with the right password only" {
    const plain = try pem.privateKeyDer(gpa, @embedFile("testdata/p256.pem"), null);
    defer gpa.free(plain);
    for ([_][]const u8{ @embedFile("testdata/p256_pbes2.pem"), @embedFile("testdata/p256_pbes2_sha1.pem") }) |text| {
        const der = try pem.privateKeyDer(gpa, text, "lus-test");
        defer gpa.free(der);
        try std.testing.expectEqualSlices(u8, plain, der);
        try std.testing.expectError(error.PasswordRequired, pem.privateKeyDer(gpa, text, null));
        try std.testing.expectError(error.WrongPassword, pem.privateKeyDer(gpa, text, "wrong"));
    }
    // The legacy form holds the SEC1 key, which parses to the same key.
    const legacy = try pem.privateKeyDer(gpa, @embedFile("testdata/p256_legacy.pem"), "lus-test");
    defer gpa.free(legacy);
    const a = try cryptokey.fromDer(plain);
    const b = try cryptokey.fromDer(legacy);
    try std.testing.expectEqualSlices(u8, a.secretBytes(), b.secretBytes());
    try std.testing.expectError(error.WrongPassword, pem.privateKeyDer(gpa, @embedFile("testdata/p256_legacy.pem"), "wrong"));
    try std.testing.expectError(error.UnsupportedEncryption, pem.privateKeyDer(gpa, @embedFile("testdata/p256_des3.pem"), "lus-test"));
}

test "a key that does not match its certificate is refused" {
    const cfg = try newConfig(true);
    defer cfg.release();
    var a = try makeIdentity(.p256, "a.test");
    defer a.deinit();
    var b = try makeIdentity(.p256, "b.test");
    defer b.deinit();
    try std.testing.expectError(error.BadKey, cfg.addIdentity(a.cert.items, b.key.items, null));
    try std.testing.expectError(error.BadCertificate, cfg.addIdentity("junk", a.key.items, null));
    try std.testing.expectError(error.BadKey, cfg.addIdentity(a.cert.items, "junk", null));
}

test "a run of KeyUpdate requests gets one reply" {
    var f = try Fixture.init(.p256);
    defer f.deinit();
    var p: Pair = undefined;
    try p.init(gpa, f.client, f.server, "localhost");
    defer p.deinit();
    try p.handshake();
    for (0..5) |_| try p.client.sendKeyUpdate(true);
    _ = try p.client.write("after updates");
    const before = p.s2c.data.items.len;
    var buf: [64]u8 = undefined;
    const n = try p.server.read(&buf);
    try std.testing.expectEqualStrings("after updates", buf[0..n]);
    try p.server.flush();
    // One record: its header, the KeyUpdate message, its type, and a tag.
    try std.testing.expectEqual(5 + 5 + 1 + suites.tag_len, p.s2c.data.items.len - before);
    _ = try p.server.write("reply");
    const k = try p.client.read(&buf);
    try std.testing.expectEqualStrings("reply", buf[0..k]);
}

/// Sends the alert of `level` from the client after the handshake and
/// returns the alert the server answers with.
fn alertReply(level: u8) !?conn.Alert {
    var f = try Fixture.init(.p256);
    defer f.deinit();
    var p: Pair = undefined;
    try p.init(gpa, f.client, f.server, "localhost");
    defer p.deinit();
    try p.handshake();
    try p.client.queueAlert(level, .handshake_failure);
    try p.client.flush();
    var buf: [16]u8 = undefined;
    try std.testing.expectError(error.Protocol, p.server.read(&buf));
    try std.testing.expectError(error.Protocol, p.client.read(&buf));
    return p.client.peer_alert;
}

test "TLS 1.3 refuses warning alerts and alerts of unknown level" {
    try std.testing.expectEqual(conn.Alert.decode_error, (try alertReply(1)).?);
    try std.testing.expectEqual(conn.Alert.illegal_parameter, (try alertReply(3)).?);
}

test "32 empty records in a row pass and the 33rd fails" {
    var f = try Fixture.init(.p256);
    defer f.deinit();
    for ([_]usize{ 32, 33 }) |count| {
        var p: Pair = undefined;
        try p.init(gpa, f.client, f.server, "localhost");
        defer p.deinit();
        try p.handshake();
        for (0..count) |_| try p.client.queueRecord(conn.ContentType.application_data, "");
        _ = try p.client.write("x");
        var buf: [16]u8 = undefined;
        if (count == 32) {
            const n = try p.server.read(&buf);
            try std.testing.expectEqualStrings("x", buf[0..n]);
        } else {
            try std.testing.expectError(error.Protocol, p.server.read(&buf));
            try std.testing.expectEqualStrings("the peer sent too many empty records", p.server.failureText());
        }
    }
}

/// Sends a NewSessionTicket with `body` from the server after the
/// handshake and returns the alert the client answers with.
fn ticketReply(body: []const u8) !?conn.Alert {
    var f = try Fixture.init(.p256);
    defer f.deinit();
    var p: Pair = undefined;
    try p.init(gpa, f.client, f.server, "localhost");
    defer p.deinit();
    try p.handshake();
    var msg: [64]u8 = undefined;
    msg[0] = conn.HandshakeType.new_session_ticket;
    std.mem.writeInt(u24, msg[1..4], @intCast(body.len), .big);
    @memcpy(msg[4..][0..body.len], body);
    try p.server.queueRecord(conn.ContentType.handshake, msg[0 .. 4 + body.len]);
    try p.server.flush();
    var buf: [16]u8 = undefined;
    try std.testing.expectError(error.Protocol, p.client.read(&buf));
    try std.testing.expectError(error.Protocol, p.server.read(&buf));
    return p.server.peer_alert;
}

test "a malformed NewSessionTicket fails the client" {
    const head = "\x00\x00\x0e\x10" ++ "\x01\x02\x03\x04" ++ "\x00";
    // An empty ticket.
    try std.testing.expectEqual(conn.Alert.decode_error, (try ticketReply(head ++ "\x00\x00" ++ "\x00\x00")).?);
    // early_data twice.
    const twice = "\x00\x10" ++ "\x00\x2a\x00\x04\x00\x00\x40\x00" ++ "\x00\x2a\x00\x04\x00\x00\x40\x00";
    try std.testing.expectEqual(conn.Alert.illegal_parameter, (try ticketReply(head ++ "\x00\x01\x07" ++ twice)).?);
    // early_data of the wrong length.
    try std.testing.expectEqual(conn.Alert.decode_error, (try ticketReply(head ++ "\x00\x01\x07" ++ "\x00\x06\x00\x2a\x00\x02\x00\x00")).?);
}
