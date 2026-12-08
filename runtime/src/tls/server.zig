//! The server side of the handshake, after `ssl/handshake_server.cc` and
//! `ssl/tls13_server.cc` of BoringSSL. The server picks TLS 1.3 when the
//! client offers it, a key share the client already sent when one fits,
//! and otherwise asks for one with a HelloRetryRequest. It picks its
//! certificate by the name the client asks for through SNI and by the
//! signature schemes the client accepts.

const std = @import("std");
const wire = @import("wire.zig");
const suites = @import("suites.zig");
const x509 = @import("x509.zig");
const config = @import("config.zig");
const conn = @import("conn.zig");
const client = @import("client.zig");

const Conn = conn.Conn;
const Handshake = conn.Handshake;
const Error = conn.Error;
const Step = conn.Step;
const Ext = conn.Ext;
const HT = conn.HandshakeType;
const Reader = wire.Reader;

const State = enum(u8) {
    read_client_hello,
    read_finished_13,
    read_client_key_exchange,
    read_change_cipher_spec,
    read_finished_12,
};

pub fn step(c: *Conn, hs: *Handshake) Error!Step {
    const s: State = @fromBackingInt(@intCast(hs.state));
    return switch (s) {
        .read_client_hello => readClientHello(c, hs),
        .read_finished_13 => readFinished13(c, hs),
        .read_client_key_exchange => readClientKeyExchange(c, hs),
        .read_change_cipher_spec => readChangeCipherSpec(c, hs),
        .read_finished_12 => readFinished12(c, hs),
    };
}

fn goto(hs: *Handshake, s: State) Step {
    hs.state = @backingInt(s);
    return .next;
}

fn close(c: *Conn, w: *wire.Writer, b: anytype) Error!void {
    b.close(w) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Overflow => return c.fail(.internal_error, "a handshake message is too long", .{}),
    };
}

fn ext(w: *wire.Writer, id: u16) error{OutOfMemory}!wire.Writer.Block(u16) {
    try w.int(u16, id);
    return w.open(u16);
}

/// What the server reads from a ClientHello.
const Hello = struct {
    legacy_version: u16,
    random: [32]u8,
    session_id: []const u8,
    suites: []const u8,
    sni: ?[]const u8 = null,
    groups: ?[]const u8 = null,
    point_formats: ?[]const u8 = null,
    schemes: ?[]const u8 = null,
    alpn: ?[]const u8 = null,
    versions: ?[]const u8 = null,
    key_shares: ?[]const u8 = null,
    ems: bool = false,
    reneg: bool = false,
    early_data: bool = false,
    /// True when the compression methods are exactly the null method, as
    /// TLS 1.3 requires.
    null_compression_only: bool = false,
};

fn parseHello(c: *Conn, body: []const u8) Error!Hello {
    var r = Reader.init(body);
    var h: Hello = .{
        .legacy_version = r.u16_() catch return c.decodeError(),
        .random = (r.array(32) catch return c.decodeError()).*,
        .session_id = (r.prefixed(u8) catch return c.decodeError()).s,
        .suites = (r.prefixedNonEmpty(u16) catch return c.decodeError()).s,
    };
    if (h.session_id.len > 32 or h.suites.len % 2 != 0) return c.decodeError();
    const comps = (r.prefixedNonEmpty(u8) catch return c.decodeError()).s;
    if (std.mem.indexOfScalar(u8, comps, 0) == null) return c.fail(.illegal_parameter, "the client offers no null compression", .{});
    h.null_compression_only = comps.len == 1;
    if (r.empty()) return h;
    var exts = r.prefixed(u16) catch return c.decodeError();
    r.expectEnd() catch return c.decodeError();
    if (try conn.duplicateExtension(c, exts.s)) return c.fail(.decode_error, "the client sent an extension twice", .{});
    while (!exts.empty()) {
        const id = exts.u16_() catch return c.decodeError();
        const data = (exts.prefixed(u16) catch return c.decodeError()).s;
        var b = Reader.init(data);
        switch (id) {
            Ext.server_name => {
                var list = b.prefixedNonEmpty(u16) catch return c.decodeError();
                b.expectEnd() catch return c.decodeError();
                while (!list.empty()) {
                    const t = list.u8_() catch return c.decodeError();
                    const name = (list.prefixed(u16) catch return c.decodeError()).s;
                    if (t != 0 or h.sni != null) continue;
                    if (name.len == 0 or name.len > 255 or std.mem.indexOfScalar(u8, name, 0) != null)
                        return c.fail(.decode_error, "the client sent an invalid server name", .{});
                    h.sni = name;
                }
            },
            Ext.supported_groups => {
                const g = b.prefixedNonEmpty(u16) catch return c.decodeError();
                b.expectEnd() catch return c.decodeError();
                if (g.len() % 2 != 0) return c.decodeError();
                h.groups = g.s;
            },
            Ext.ec_point_formats => {
                const pf = b.prefixedNonEmpty(u8) catch return c.decodeError();
                b.expectEnd() catch return c.decodeError();
                h.point_formats = pf.s;
            },
            Ext.signature_algorithms => {
                const s = b.prefixedNonEmpty(u16) catch return c.decodeError();
                b.expectEnd() catch return c.decodeError();
                if (s.len() % 2 != 0) return c.decodeError();
                h.schemes = s.s;
            },
            Ext.alpn => {
                const list = b.prefixedNonEmpty(u16) catch return c.decodeError();
                b.expectEnd() catch return c.decodeError();
                var check = list;
                while (!check.empty()) _ = check.prefixedNonEmpty(u8) catch return c.decodeError();
                h.alpn = list.s;
            },
            Ext.supported_versions => {
                const v = b.prefixedNonEmpty(u8) catch return c.decodeError();
                b.expectEnd() catch return c.decodeError();
                if (v.len() % 2 != 0) return c.decodeError();
                h.versions = v.s;
            },
            Ext.key_share => {
                const list = b.prefixed(u16) catch return c.decodeError();
                b.expectEnd() catch return c.decodeError();
                var check = list;
                var groups: [16]u16 = undefined;
                var ngroups: usize = 0;
                while (!check.empty()) {
                    const g = check.u16_() catch return c.decodeError();
                    _ = check.prefixedNonEmpty(u16) catch return c.decodeError();
                    for (groups[0..ngroups]) |prev| if (prev == g) return c.fail(.illegal_parameter, "the client sent two shares for one group", .{});
                    if (ngroups == groups.len) return c.fail(.illegal_parameter, "the client sent too many key shares", .{});
                    groups[ngroups] = g;
                    ngroups += 1;
                }
                h.key_shares = list.s;
            },
            Ext.extended_master_secret => {
                b.expectEnd() catch return c.decodeError();
                h.ems = true;
            },
            Ext.renegotiation_info => {
                const ri = b.prefixed(u8) catch return c.decodeError();
                b.expectEnd() catch return c.decodeError();
                if (ri.len() != 0) return c.fail(.handshake_failure, "the client sent a renegotiation binding for a new connection", .{});
                h.reneg = true;
            },
            Ext.certificate_authorities => try conn.checkAuthorities(c, data),
            Ext.early_data => {
                b.expectEnd() catch return c.decodeError();
                h.early_data = true;
            },
            Ext.pre_shared_key => {
                // A PSK offer comes last (RFC 8446, section 4.2.11). This
                // server holds no PSK and reads past it.
                if (!exts.empty()) return c.fail(.illegal_parameter, "the pre_shared_key extension is not the last", .{});
            },
            else => {},
        }
    }
    return h;
}

fn hasU16(list: []const u8, v: u16) bool {
    var i: usize = 0;
    while (i + 1 < list.len) : (i += 2) {
        if (std.mem.readInt(u16, list[i..][0..2], .big) == v) return true;
    }
    return false;
}

fn u16s(list: []const u8, out: []u16) []const u16 {
    var n: usize = 0;
    var i: usize = 0;
    while (i + 1 < list.len and n < out.len) : (i += 2) {
        out[n] = std.mem.readInt(u16, list[i..][0..2], .big);
        n += 1;
    }
    return out[0..n];
}

/// The suite of `ours` to use. The order of the server counts, except
/// that a client whose first choice among them is ChaCha20 gets it, which
/// a client without AES hardware asks for (BoringSSL's
/// `SSL_OP_CHACHA20_POLY1305_PRIORITY`).
fn chooseSuite(offered: []const u8, ours: []const suites.Suite, auth: ?suites.Auth) ?suites.Suite {
    var first_client: ?suites.Suite = null;
    var i: usize = 0;
    while (i + 1 < offered.len) : (i += 2) {
        const s = suites.Suite.fromInt(std.mem.readInt(u16, offered[i..][0..2], .big)) orelse continue;
        if (std.mem.indexOfScalar(suites.Suite, ours, s) == null) continue;
        if (auth) |a| if (s.auth() != a) continue;
        first_client = s;
        break;
    }
    const fc = first_client orelse return null;
    if (fc.aead() == .chacha20) return fc;
    for (ours) |s| {
        if (auth) |a| if (s.auth() != a) continue;
        if (hasU16(offered, @backingInt(s))) return s;
    }
    return null;
}

fn readClientHello(c: *Conn, hs: *Handshake) Error!Step {
    const m = (try c.peekMessage()) orelse return .read;
    if (m.typ != HT.client_hello) return c.fail(.unexpected_message, "the client sent an unexpected message", .{});
    const h = try parseHello(c, m.body);
    const cfg = c.cfg;

    // The version.
    var version: suites.Version = undefined;
    if (h.versions) |vs| {
        if (cfg.max_version == .tls13 and hasU16(vs, 0x0304)) {
            version = .tls13;
        } else if (cfg.min_version == .tls12 and hasU16(vs, 0x0303)) {
            version = .tls12;
        } else return c.fail(.protocol_version, "the client offers no version of TLS this server supports", .{});
    } else {
        if (h.legacy_version < 0x0303 or cfg.min_version != .tls12)
            return c.fail(.protocol_version, "the client offers no version of TLS this server supports", .{});
        version = .tls12;
    }
    // A client that falls back to an older version after a failure says
    // so, and a server that supports a newer one refuses (RFC 7507).
    if (hasU16(h.suites, 0x5600) and version == .tls12 and cfg.max_version == .tls13)
        return c.fail(.inappropriate_fallback, "the client fell back to an older version of TLS", .{});
    if (hs.retried and version != .tls13) return c.fail(.illegal_parameter, "the client changed its version after HelloRetryRequest", .{});

    // The certificate, by the name the client asks for.
    if (h.sni) |n| if (c.servername == null) {
        c.servername = try c.gpa.dupe(u8, n);
    };
    var schemes_buf: [conn.max_schemes]u16 = undefined;
    const schemes = if (h.schemes) |s| u16s(s, &schemes_buf) else &[_]u16{};
    if (version == .tls13 and h.schemes == null) return c.fail(.missing_extension, "the client sent no signature schemes", .{});
    const id = cfg.pickIdentity(h.sni, schemes, version) orelse
        return c.fail(.handshake_failure, "no certificate of the server fits the signature schemes of the client", .{});
    const scheme = config.pickScheme(id, schemes, version).?;
    hs.identity = id;
    hs.scheme = scheme;

    // The protocol of ALPN.
    if (h.alpn) |offered| if (cfg.alpn.items.len > 0 and c.alpn == null) {
        outer: for (cfg.alpn.items) |p| {
            var list = Reader.init(offered);
            while (!list.empty()) {
                const name = (list.prefixedNonEmpty(u8) catch unreachable).s;
                if (std.mem.eql(u8, name, p)) {
                    c.alpn = try c.gpa.dupe(u8, p);
                    break :outer;
                }
            }
        }
        if (c.alpn == null) return c.fail(.no_application_protocol, "the client offers no protocol of ALPN that the server speaks", .{});
    };

    if (version == .tls13) return hello13(c, hs, m, h);
    return hello12(c, hs, m, h);
}

// ---------------------------------------------------------------------
// TLS 1.3

fn hello13(c: *Conn, hs: *Handshake, m: conn.Message, h: Hello) Error!Step {
    const cfg = c.cfg;
    if (!h.null_compression_only) return c.fail(.illegal_parameter, "the client offers compression methods in TLS 1.3", .{});
    // This server takes no early data, so the records of a client that
    // sends some anyway are skipped (RFC 8446, section 4.2.10).
    if (h.early_data and !hs.retried) c.skip_early_data = true;
    const suite = if (hs.retried) blk: {
        if (!hasU16(h.suites, @backingInt(hs.suite.?))) return c.fail(.illegal_parameter, "the client changed its cipher suites after HelloRetryRequest", .{});
        break :blk hs.suite.?;
    } else chooseSuite(h.suites, cfg.tls13_suites, null) orelse
        return c.fail(.handshake_failure, "no cipher suite in common with the client", .{});
    hs.suite = suite;
    hs.version = .tls13;

    // A share the client sent, in the order of the server, or else a
    // group both support, which a HelloRetryRequest asks for.
    const shares = h.key_shares orelse return c.fail(.missing_extension, "the client sent no key shares", .{});
    var chosen: ?struct { grp: suites.Group, public: []const u8 } = null;
    outer: for (cfg.groups) |grp| {
        if (hs.retried and grp != hs.group.?) continue;
        var list = Reader.init(shares);
        while (!list.empty()) {
            const g = list.u16_() catch unreachable;
            const public = (list.prefixedNonEmpty(u16) catch unreachable).s;
            if (g == @backingInt(grp)) {
                chosen = .{ .grp = grp, .public = public };
                break :outer;
            }
        }
    }
    const pick = chosen orelse {
        if (hs.retried) return c.fail(.illegal_parameter, "the client sent no share for the group the server asked for", .{});
        const groups = h.groups orelse return c.fail(.missing_extension, "the client sent no supported groups", .{});
        for (cfg.groups) |grp| {
            if (hasU16(groups, @backingInt(grp))) return sendHelloRetry(c, hs, m, h, grp);
        }
        return c.fail(.handshake_failure, "no group in common with the client", .{});
    };
    hs.group = pick.grp;

    try c.consume(hs, m);
    hs.transcript.keep_raw = false;
    hs.server_random = undefined;
    cfg.rng().bytes(&hs.server_random);
    var public: [suites.max_share]u8 = undefined;
    var secret: [suites.max_shared_secret]u8 = undefined;
    defer std.crypto.secureZero(u8, &secret);
    const resp = suites.respondShare(pick.grp, pick.public, cfg.rng(), &public, &secret) catch
        return c.fail(.illegal_parameter, "the key share of the client is invalid", .{});

    {
        var w = wire.Writer.init(c.gpa);
        defer w.deinit();
        const sm = try conn.beginMessage(&w, HT.server_hello);
        try w.int(u16, 0x0303);
        try w.put(&hs.server_random);
        try w.prefixedFit(u8, h.session_id);
        try w.int(u16, @backingInt(suite));
        try w.byte(0);
        const exts = try w.open(u16);
        const v = try ext(&w, Ext.supported_versions);
        try w.int(u16, 0x0304);
        try close(c, &w, v);
        const ks = try ext(&w, Ext.key_share);
        try w.int(u16, @backingInt(pick.grp));
        try w.prefixedFit(u16, resp.public);
        try close(c, &w, ks);
        try close(c, &w, exts);
        try conn.finishMessage(c, &w, sm);
        try c.sendMessage(hs, w.items());
    }
    c.version = .tls13;
    // The ChangeCipherSpec of the compatibility mode goes out whatever
    // session ID the client sent, as BoringSSL sends it.
    if (!hs.ccs_sent) {
        hs.ccs_sent = true;
        try c.queueRecord(conn.ContentType.change_cipher_spec, &.{1});
    }
    conn.handshakeSecrets13(hs, resp.secret);
    const n = suites.hashLen(suite.hash());
    c.setWriteProtection(suites.trafficProtection(suite, hs.server_hs[0..n]));
    try c.setReadProtection(suites.trafficProtection(suite, hs.client_hs[0..n]));
    c.plain_alerts = true;

    // EncryptedExtensions.
    {
        var w = wire.Writer.init(c.gpa);
        defer w.deinit();
        const em = try conn.beginMessage(&w, HT.encrypted_extensions);
        const exts = try w.open(u16);
        if (c.alpn) |p| {
            const e = try ext(&w, Ext.alpn);
            const list = try w.open(u16);
            try w.prefixedFit(u8, p);
            try close(c, &w, list);
            try close(c, &w, e);
        }
        try close(c, &w, exts);
        try conn.finishMessage(c, &w, em);
        try c.sendMessage(hs, w.items());
    }
    // Certificate.
    {
        var w = wire.Writer.init(c.gpa);
        defer w.deinit();
        const cm = try conn.beginMessage(&w, HT.certificate);
        try w.byte(0);
        const list = try w.open(u24);
        for (hs.identity.?.chain) |der| {
            w.prefixed(u24, der) catch return c.fail(.internal_error, "a certificate is too long", .{});
            try w.int(u16, 0);
        }
        try close(c, &w, list);
        try conn.finishMessage(c, &w, cm);
        try c.sendMessage(hs, w.items());
    }
    try client.sendCertificateVerify13(c, hs, hs.identity.?, hs.scheme.?, true);
    // Finished.
    {
        var th: [suites.max_hash]u8 = undefined;
        var vd: [suites.max_hash]u8 = undefined;
        const verify = suites.finishedVerify(suite.hash(), hs.server_hs[0..n], hs.transcriptHash(&th), &vd);
        var msg: [4 + suites.max_hash]u8 = undefined;
        msg[0] = HT.finished;
        std.mem.writeInt(u24, msg[1..4], @intCast(n), .big);
        @memcpy(msg[4..][0..n], verify);
        try c.sendMessage(hs, msg[0 .. 4 + n]);
    }
    const app = conn.applicationSecrets13(c, hs);
    c.read_secret = app.client;
    c.write_secret = app.server;
    c.setWriteProtection(suites.trafficProtection(suite, app.server[0..n]));
    return goto(hs, .read_finished_13);
}

fn sendHelloRetry(c: *Conn, hs: *Handshake, m: conn.Message, h: Hello, grp: suites.Group) Error!Step {
    hs.group = grp;
    try c.consume(hs, m);
    try conn.endOfFlight(c);
    try hs.transcript.restartAfterRetry(c.gpa, hs.suite.?.hash());
    var w = wire.Writer.init(c.gpa);
    defer w.deinit();
    const sm = try conn.beginMessage(&w, HT.server_hello);
    try w.int(u16, 0x0303);
    try w.put(&conn.hello_retry_random);
    try w.prefixedFit(u8, h.session_id);
    try w.int(u16, @backingInt(hs.suite.?));
    try w.byte(0);
    const exts = try w.open(u16);
    const v = try ext(&w, Ext.supported_versions);
    try w.int(u16, 0x0304);
    try close(c, &w, v);
    const ks = try ext(&w, Ext.key_share);
    try w.int(u16, @backingInt(grp));
    try close(c, &w, ks);
    try close(c, &w, exts);
    try conn.finishMessage(c, &w, sm);
    try c.sendMessage(hs, w.items());
    hs.ccs_sent = true;
    try c.queueRecord(conn.ContentType.change_cipher_spec, &.{1});
    hs.retried = true;
    // The second ClientHello comes in the clear, like the first, but the
    // version is now known.
    c.version = .tls13;
    return goto(hs, .read_client_hello);
}

fn readFinished13(c: *Conn, hs: *Handshake) Error!Step {
    const m = (try c.peekMessage()) orelse return .read;
    if (m.typ != HT.finished) return c.fail(.unexpected_message, "the client sent an unexpected message", .{});
    const n = suites.hashLen(hs.hash());
    try conn.checkFinished13(c, hs, m.body, hs.client_hs[0..n]);
    try c.consume(hs, m);
    try c.setReadProtection(suites.trafficProtection(hs.suite.?, c.read_secret[0..n]));
    return .done;
}

// ---------------------------------------------------------------------
// TLS 1.2

fn hello12(c: *Conn, hs: *Handshake, m: conn.Message, h: Hello) Error!Step {
    const cfg = c.cfg;
    const id = hs.identity.?;
    const auth: suites.Auth = if (id.keyType() == .rsa) .rsa else .ecdsa;
    const suite = chooseSuite(h.suites, cfg.tls12_suites, auth) orelse
        return c.fail(.handshake_failure, "no cipher suite in common with the client", .{});
    hs.suite = suite;
    hs.version = .tls12;
    if (h.point_formats) |pf| if (std.mem.indexOfScalar(u8, pf, 0) == null)
        return c.fail(.illegal_parameter, "the client does not accept uncompressed points", .{});
    // Every suite of this server is ECDHE, which a client without
    // supported groups does not offer, as BoringSSL reads it.
    const groups = h.groups orelse return c.fail(.handshake_failure, "no cipher suite in common with the client", .{});
    // The curve of an ECDSA certificate must be a group of the client
    // (RFC 8422, section 5.1).
    const curve: ?suites.Group = switch (id.keyType()) {
        .p256 => .secp256r1,
        .p384 => .secp384r1,
        else => null,
    };
    if (curve) |g| if (!hasU16(groups, @backingInt(g)))
        return c.fail(.handshake_failure, "the certificate of the server has a curve the client does not support", .{});
    // The group: the first classic group of the server that the client
    // supports.
    var grp: ?suites.Group = null;
    for (cfg.groups) |g| {
        if (!g.classic() or !hasU16(groups, @backingInt(g))) continue;
        grp = g;
        break;
    }
    hs.group = grp orelse return c.fail(.handshake_failure, "no group in common with the client", .{});
    hs.ems = h.ems;
    hs.client_random = h.random;
    try c.consume(hs, m);
    try conn.endOfFlight(c);
    hs.transcript.keep_raw = false;

    cfg.rng().bytes(&hs.server_random);
    // A server that also speaks TLS 1.3 marks a handshake of TLS 1.2 so
    // that a client of TLS 1.3 detects a downgrade (RFC 8446, 4.1.3).
    if (cfg.max_version == .tls13) @memcpy(hs.server_random[24..32], conn.downgrade_tls12);
    {
        var w = wire.Writer.init(c.gpa);
        defer w.deinit();
        const sm = try conn.beginMessage(&w, HT.server_hello);
        try w.int(u16, 0x0303);
        try w.put(&hs.server_random);
        try w.byte(0);
        try w.int(u16, @backingInt(suite));
        try w.byte(0);
        const exts = try w.open(u16);
        if (h.reneg or hasU16(h.suites, 0x00ff)) {
            const e = try ext(&w, Ext.renegotiation_info);
            try w.byte(0);
            try close(c, &w, e);
        }
        if (hs.ems) {
            const e = try ext(&w, Ext.extended_master_secret);
            try close(c, &w, e);
        }
        if (c.alpn) |p| {
            const e = try ext(&w, Ext.alpn);
            const list = try w.open(u16);
            try w.prefixedFit(u8, p);
            try close(c, &w, list);
            try close(c, &w, e);
        }
        if (h.point_formats != null) {
            const e = try ext(&w, Ext.ec_point_formats);
            try w.put(&.{ 1, 0 });
            try close(c, &w, e);
        }
        try close(c, &w, exts);
        try conn.finishMessage(c, &w, sm);
        try c.sendMessage(hs, w.items());
    }
    c.version = .tls12;
    {
        var w = wire.Writer.init(c.gpa);
        defer w.deinit();
        const cm = try conn.beginMessage(&w, HT.certificate);
        const list = try w.open(u24);
        for (id.chain) |der| w.prefixed(u24, der) catch return c.fail(.internal_error, "a certificate is too long", .{});
        try close(c, &w, list);
        try conn.finishMessage(c, &w, cm);
        try c.sendMessage(hs, w.items());
    }
    {
        var public: [suites.max_share]u8 = undefined;
        const made = suites.generateShare(hs.group.?, cfg.rng(), &public);
        hs.server_share = made.share;
        var params: [4 + 97]u8 = undefined;
        params[0] = 3;
        std.mem.writeInt(u16, params[1..3], @backingInt(hs.group.?), .big);
        params[3] = @intCast(made.len);
        @memcpy(params[4..][0..made.len], public[0..made.len]);
        const p = params[0 .. 4 + made.len];
        var signed: [64 + 4 + 97]u8 = undefined;
        @memcpy(signed[0..32], &hs.client_random);
        @memcpy(signed[32..64], &hs.server_random);
        @memcpy(signed[64..][0..p.len], p);
        var sig_buf: [config.max_signature]u8 = undefined;
        const sig = config.sign(id, hs.scheme.?, signed[0 .. 64 + p.len], cfg.rng(), &sig_buf) catch
            return c.fail(.internal_error, "signing failed", .{});
        var w = wire.Writer.init(c.gpa);
        defer w.deinit();
        const km = try conn.beginMessage(&w, HT.server_key_exchange);
        try w.put(p);
        try w.int(u16, @backingInt(hs.scheme.?));
        w.prefixed(u16, sig) catch unreachable;
        try conn.finishMessage(c, &w, km);
        try c.sendMessage(hs, w.items());
    }
    try c.sendMessage(hs, &.{ HT.server_hello_done, 0, 0, 0 });
    return goto(hs, .read_client_key_exchange);
}

fn readClientKeyExchange(c: *Conn, hs: *Handshake) Error!Step {
    const m = (try c.peekMessage()) orelse return .read;
    if (m.typ != HT.client_key_exchange) return c.fail(.unexpected_message, "the client sent an unexpected message", .{});
    var r = Reader.init(m.body);
    const public = (r.prefixedNonEmpty(u8) catch return c.decodeError()).s;
    r.expectEnd() catch return c.decodeError();
    var secret: [suites.max_shared_secret]u8 = undefined;
    defer std.crypto.secureZero(u8, &secret);
    const pms = suites.finishShare(&hs.server_share.?, public, &secret) catch
        return c.fail(.illegal_parameter, "the key share of the client is invalid", .{});
    try c.consume(hs, m);
    conn.masterSecret12(hs, pms);
    hs.expect_ccs = true;
    return goto(hs, .read_change_cipher_spec);
}

fn readChangeCipherSpec(c: *Conn, hs: *Handshake) Error!Step {
    if (!hs.got_ccs) {
        if (try c.peekMessage()) |_| return c.fail(.unexpected_message, "the client sent an unexpected message", .{});
        return .read;
    }
    hs.expect_ccs = false;
    const keys = suites.keyBlock12(hs.suite.?, &hs.master12, &hs.client_random, &hs.server_random);
    try c.setReadProtection(keys[0]);
    hs.pending_read = keys[1];
    return goto(hs, .read_finished_12);
}

fn readFinished12(c: *Conn, hs: *Handshake) Error!Step {
    const m = (try c.peekMessage()) orelse return .read;
    if (m.typ != HT.finished) return c.fail(.unexpected_message, "the client sent an unexpected message", .{});
    try conn.checkFinished12(c, hs, m.body, true);
    try c.consume(hs, m);
    try conn.endOfFlight(c);
    try c.queueRecord(conn.ContentType.change_cipher_spec, &.{1});
    c.setWriteProtection(hs.pending_read.?);
    hs.pending_read.?.wipe();
    hs.pending_read = null;
    var vd: [12]u8 = undefined;
    conn.finished12(hs, false, &vd);
    var msg: [16]u8 = undefined;
    msg[0] = HT.finished;
    std.mem.writeInt(u24, msg[1..4], 12, .big);
    @memcpy(msg[4..16], &vd);
    try c.sendMessage(hs, &msg);
    return .done;
}
