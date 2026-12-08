//! The client side of the handshake, after `ssl/handshake_client.cc` and
//! `ssl/tls13_client.cc` of BoringSSL. The client offers TLS 1.3 and 1.2,
//! sends key shares for the hybrid X25519MLKEM768 and for X25519 by
//! default, and runs in the compatibility mode for middleboxes of RFC
//! 8446, appendix D.4. Each step returns `.read` when it needs a message that has not
//! arrived, and the driver in `conn.zig` reads and calls it again.

const std = @import("std");
const wire = @import("wire.zig");
const suites = @import("suites.zig");
const x509 = @import("x509.zig");
const config = @import("config.zig");
const conn = @import("conn.zig");

const Conn = conn.Conn;
const Handshake = conn.Handshake;
const Error = conn.Error;
const Step = conn.Step;
const Ext = conn.Ext;
const HT = conn.HandshakeType;
const Reader = wire.Reader;

const State = enum(u8) {
    start,
    read_server_hello,
    read_encrypted_extensions,
    read_certificate_request_13,
    read_certificate_13,
    read_certificate_verify_13,
    read_finished_13,
    read_certificate_12,
    read_server_key_exchange,
    read_certificate_request_12,
    read_server_hello_done,
    read_change_cipher_spec,
    read_finished_12,
};

pub fn step(c: *Conn, hs: *Handshake) Error!Step {
    const s: State = @fromBackingInt(@intCast(hs.state));
    return switch (s) {
        .start => start(c, hs),
        .read_server_hello => readServerHello(c, hs),
        .read_encrypted_extensions => readEncryptedExtensions(c, hs),
        .read_certificate_request_13 => readCertificateRequest13(c, hs),
        .read_certificate_13 => readCertificate13(c, hs),
        .read_certificate_verify_13 => readCertificateVerify13(c, hs),
        .read_finished_13 => readFinished13(c, hs),
        .read_certificate_12 => readCertificate12(c, hs),
        .read_server_key_exchange => readServerKeyExchange(c, hs),
        .read_certificate_request_12 => readCertificateRequest12(c, hs),
        .read_server_hello_done => readServerHelloDone(c, hs),
        .read_change_cipher_spec => readChangeCipherSpec(c, hs),
        .read_finished_12 => readFinished12(c, hs),
    };
}

fn goto(hs: *Handshake, s: State) Step {
    hs.state = @backingInt(s);
    return .next;
}

fn offers13(c: *const Conn) bool {
    return c.cfg.max_version == .tls13;
}

fn offers12(c: *const Conn) bool {
    return c.cfg.min_version == .tls12;
}

/// The name to send through SNI: the server name unless it is an address,
/// which RFC 6066 leaves out.
fn sniName(c: *const Conn) ?[]const u8 {
    const n = c.servername orelse return null;
    var ip: [16]u8 = undefined;
    if (x509.parseIp(n, &ip) != null) return null;
    if (n.len == 0) return null;
    return std.mem.trimEnd(u8, n, ".");
}

fn greaseValue(r: u8) u16 {
    const v: u16 = (r & 0xf0) | 0x0a;
    return (v << 8) | v;
}

// ---------------------------------------------------------------------
// ClientHello

fn start(c: *Conn, hs: *Handshake) Error!Step {
    const rng = c.cfg.rng();
    rng.bytes(&hs.client_random);
    rng.bytes(&hs.session_id);
    hs.session_id_len = if (offers13(c)) 32 else 0;
    var g: [8]u8 = undefined;
    rng.bytes(&g);
    for (&hs.grease, g) |*v, r| v.* = greaseValue(r);
    if (hs.grease[3] == hs.grease[2]) hs.grease[3] ^= 0x1010;
    if (offers13(c)) if (c.cfg.groups.len > 0) {
        // A share for the first group, and a second one that hedges it
        // across the post-quantum divide, as BoringSSL chooses: the first
        // classic group after a hybrid, or else the first hybrid.
        const first = c.cfg.groups[0];
        makeShare(c, hs, 0, first);
        for (c.cfg.groups[1..]) |grp| if (grp.classic() != first.classic()) {
            makeShare(c, hs, 1, grp);
            break;
        };
    };
    try sendClientHello(c, hs);
    return goto(hs, .read_server_hello);
}

fn makeShare(c: *Conn, hs: *Handshake, slot: usize, grp: suites.Group) void {
    if (hs.shares[slot]) |*old| old.wipe();
    const made = suites.generateShare(grp, c.cfg.rng(), &hs.share_public[slot]);
    hs.shares[slot] = made.share;
    hs.share_groups[slot] = grp;
    hs.share_public_len[slot] = @intCast(made.len);
}

fn ext(w: *wire.Writer, id: u16) error{OutOfMemory}!wire.Writer.Block(u16) {
    try w.int(u16, id);
    return w.open(u16);
}

fn close(c: *Conn, w: *wire.Writer, b: anytype) Error!void {
    b.close(w) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Overflow => return c.fail(.internal_error, "a handshake message is too long", .{}),
    };
}

fn sendClientHello(c: *Conn, hs: *Handshake) Error!void {
    const cfg = c.cfg;
    var w = wire.Writer.init(c.gpa);
    defer w.deinit();
    const m = try conn.beginMessage(&w, HT.client_hello);
    try w.int(u16, 0x0303);
    try w.put(&hs.client_random);
    try w.byte(hs.session_id_len);
    try w.put(hs.session_id[0..hs.session_id_len]);

    const cs = try w.open(u16);
    if (cfg.grease) try w.int(u16, hs.grease[0]);
    if (offers13(c)) for (cfg.tls13_suites) |s| try w.int(u16, @backingInt(s));
    if (offers12(c)) for (cfg.tls12_suites) |s| try w.int(u16, @backingInt(s));
    try close(c, &w, cs);
    try w.put(&.{ 1, 0 });

    const exts = try w.open(u16);
    if (cfg.grease) {
        const e = try ext(&w, hs.grease[2]);
        try close(c, &w, e);
    }
    if (sniName(c)) |name| {
        const e = try ext(&w, Ext.server_name);
        const list = try w.open(u16);
        try w.byte(0);
        w.prefixed(u16, name) catch return c.fail(.internal_error, "the server name is too long", .{});
        try close(c, &w, list);
        try close(c, &w, e);
        hs.offered_sni = true;
    }
    if (offers12(c)) {
        const e1 = try ext(&w, Ext.extended_master_secret);
        try close(c, &w, e1);
        const e2 = try ext(&w, Ext.renegotiation_info);
        try w.byte(0);
        try close(c, &w, e2);
    }
    {
        const e = try ext(&w, Ext.supported_groups);
        const list = try w.open(u16);
        if (cfg.grease) try w.int(u16, hs.grease[1]);
        for (cfg.groups) |grp| {
            if (!offers13(c) and !grp.classic()) continue;
            try w.int(u16, @backingInt(grp));
        }
        try close(c, &w, list);
        try close(c, &w, e);
    }
    if (offers12(c)) {
        const e = try ext(&w, Ext.ec_point_formats);
        try w.put(&.{ 1, 0 });
        try close(c, &w, e);
    }
    if (cfg.alpn.items.len > 0) {
        const e = try ext(&w, Ext.alpn);
        const list = try w.open(u16);
        for (cfg.alpn.items) |p| {
            try w.byte(@intCast(p.len));
            try w.put(p);
        }
        try close(c, &w, list);
        try close(c, &w, e);
        hs.want_alpn = true;
    }
    {
        const e = try ext(&w, Ext.signature_algorithms);
        const list = try w.open(u16);
        if (cfg.grease) try w.int(u16, hs.grease[5]);
        for (suites.verify_schemes) |s| try w.int(u16, @backingInt(s));
        try close(c, &w, list);
        try close(c, &w, e);
    }
    if (offers13(c)) {
        const e = try ext(&w, Ext.key_share);
        const list = try w.open(u16);
        // The share of GREASE stays in a second ClientHello unless the
        // HelloRetryRequest named a group.
        if (cfg.grease and !hs.retry_group) {
            try w.int(u16, hs.grease[1]);
            try w.put(&.{ 0, 1, 0 });
        }
        for (hs.shares, 0..) |sh, i| if (sh) |*k| {
            try w.int(u16, @backingInt(std.meta.activeTag(k.*)));
            try w.prefixedFit(u16, hs.share_public[i][0..hs.share_public_len[i]]);
        };
        try close(c, &w, list);
        try close(c, &w, e);

        const v = try ext(&w, Ext.supported_versions);
        const vl = try w.open(u8);
        if (cfg.grease) try w.int(u16, hs.grease[4]);
        try w.int(u16, 0x0304);
        if (offers12(c)) try w.int(u16, 0x0303);
        try close(c, &w, vl);
        try close(c, &w, v);
        if (hs.cookie) |ck| {
            const ce = try ext(&w, Ext.cookie);
            try w.prefixedFit(u16, ck);
            try close(c, &w, ce);
        }
    }
    if (cfg.grease) {
        const e = try ext(&w, hs.grease[3]);
        try w.byte(0);
        try close(c, &w, e);
    }
    try close(c, &w, exts);
    try conn.finishMessage(c, &w, m);
    try c.sendMessage(hs, w.items());
}

// ---------------------------------------------------------------------
// ServerHello

const Extensions = struct {
    supported_version: ?u16 = null,
    key_share: ?[]const u8 = null,
    cookie: ?[]const u8 = null,
    alpn: ?[]const u8 = null,
    ems: bool = false,
    reneg: ?[]const u8 = null,
    point_formats: ?[]const u8 = null,
    server_name: bool = false,
};

const Allowed = struct {
    supported_versions: bool = false,
    key_share: bool = false,
    cookie: bool = false,
    alpn: bool = false,
    ems: bool = false,
    reneg: bool = false,
    point_formats: bool = false,
    server_name: bool = false,
    supported_groups: bool = false,
    /// The alert for an extension that appears twice.
    duplicate: conn.Alert = .decode_error,
};

fn readExtensions(c: *Conn, hs: *Handshake, data: []const u8, allowed: Allowed) Error!Extensions {
    var out: Extensions = .{};
    if (try conn.duplicateExtension(c, data)) return c.fail(allowed.duplicate, "the server sent an extension twice", .{});
    var r = Reader.init(data);
    while (!r.empty()) {
        const id = r.u16_() catch return c.decodeError();
        const body = (r.prefixed(u16) catch return c.decodeError()).s;
        var b = Reader.init(body);
        switch (id) {
            Ext.supported_versions => {
                if (!allowed.supported_versions) return unsolicited(c);
                out.supported_version = b.u16_() catch return c.decodeError();
                b.expectEnd() catch return c.decodeError();
            },
            Ext.key_share => {
                if (!allowed.key_share) return unsolicited(c);
                out.key_share = body;
            },
            Ext.cookie => {
                if (!allowed.cookie) return unsolicited(c);
                const ck = b.prefixedNonEmpty(u16) catch return c.decodeError();
                b.expectEnd() catch return c.decodeError();
                out.cookie = ck.s;
            },
            Ext.alpn => {
                if (!allowed.alpn or !hs.want_alpn) return unsolicited(c);
                var list = b.prefixed(u16) catch return c.decodeError();
                b.expectEnd() catch return c.decodeError();
                const name = list.prefixedNonEmpty(u8) catch return c.decodeError();
                list.expectEnd() catch return c.decodeError();
                out.alpn = name.s;
            },
            Ext.extended_master_secret => {
                if (!allowed.ems) return unsolicited(c);
                b.expectEnd() catch return c.decodeError();
                out.ems = true;
            },
            Ext.renegotiation_info => {
                if (!allowed.reneg) return unsolicited(c);
                const ri = b.prefixed(u8) catch return c.decodeError();
                b.expectEnd() catch return c.decodeError();
                out.reneg = ri.s;
            },
            Ext.ec_point_formats => {
                if (!allowed.point_formats) return unsolicited(c);
                const pf = b.prefixedNonEmpty(u8) catch return c.decodeError();
                b.expectEnd() catch return c.decodeError();
                out.point_formats = pf.s;
            },
            Ext.server_name => {
                if (!allowed.server_name or !hs.offered_sni) return unsolicited(c);
                b.expectEnd() catch return c.decodeError();
                out.server_name = true;
            },
            Ext.supported_groups => {
                if (!allowed.supported_groups) return unsolicited(c);
            },
            else => return unsolicited(c),
        }
    }
    return out;
}

fn unsolicited(c: *Conn) Error {
    return c.fail(.unsupported_extension, "the server sent an extension the client did not offer", .{});
}

fn readServerHello(c: *Conn, hs: *Handshake) Error!Step {
    const m = (try c.peekMessage()) orelse return .read;
    if (m.typ != HT.server_hello) return c.fail(.unexpected_message, "the server sent an unexpected message", .{});
    var r = Reader.init(m.body);
    const legacy = r.u16_() catch return c.decodeError();
    const random = (r.array(32) catch return c.decodeError()).*;
    const sid = (r.prefixed(u8) catch return c.decodeError()).s;
    const suite_v = r.u16_() catch return c.decodeError();
    const comp = r.u8_() catch return c.decodeError();
    const ext_data: []const u8 = if (r.empty()) "" else blk: {
        const e = r.prefixed(u16) catch return c.decodeError();
        r.expectEnd() catch return c.decodeError();
        break :blk e.s;
    };
    if (sid.len > 32) return c.decodeError();
    const is_retry = std.mem.eql(u8, &random, &conn.hello_retry_random);
    if (comp != 0) return c.fail(if (is_retry) .decode_error else .illegal_parameter, "the server chose a compression method", .{});

    // The version: supported_versions in TLS 1.3, the legacy field below.
    var probe = Reader.init(ext_data);
    var supported: ?u16 = null;
    while (!probe.empty()) {
        const id = probe.u16_() catch return c.decodeError();
        var b = probe.prefixed(u16) catch return c.decodeError();
        if (id == Ext.supported_versions) supported = b.u16_() catch return c.decodeError();
    }
    const version: suites.Version = if (supported) |v| blk: {
        if (v != 0x0304 or !offers13(c) or legacy != 0x0303)
            return c.fail(.illegal_parameter, "the server chose a version the client did not offer", .{});
        break :blk .tls13;
    } else blk: {
        if (legacy != 0x0303 or !offers12(c) or is_retry) {
            if (legacy < 0x0303 or (legacy == 0x0303 and !offers12(c) and !is_retry))
                return c.fail(.protocol_version, "the server does not support the versions the client offers", .{});
            return c.fail(.illegal_parameter, "the server chose a version the client did not offer", .{});
        }
        break :blk .tls12;
    };
    if (hs.retried and (version != .tls13 or is_retry))
        return c.fail(.unexpected_message, "the server sent a second HelloRetryRequest", .{});

    const suite = suites.Suite.fromInt(suite_v) orelse return c.fail(.illegal_parameter, "the server chose a cipher suite the client did not offer", .{});
    const offered = if (version == .tls13) c.cfg.tls13_suites else c.cfg.tls12_suites;
    if (std.mem.indexOfScalar(suites.Suite, offered, suite) == null or suite.version() != version)
        return c.fail(.illegal_parameter, "the server chose a cipher suite the client did not offer", .{});
    if (hs.retried and hs.suite != suite) return c.fail(.illegal_parameter, "the server changed its cipher suite after HelloRetryRequest", .{});

    if (version == .tls13) {
        if (!std.mem.eql(u8, sid, hs.session_id[0..hs.session_id_len]))
            return c.fail(.illegal_parameter, "the server did not echo the session ID", .{});
    } else {
        if (offers13(c) and (std.mem.eql(u8, random[24..32], conn.downgrade_tls12) or std.mem.eql(u8, random[24..32], conn.downgrade_jdk11)))
            return c.fail(.illegal_parameter, "the server signals a downgrade from TLS 1.3", .{});
        if (sid.len > 0 and std.mem.eql(u8, sid, hs.session_id[0..hs.session_id_len]))
            return c.fail(.illegal_parameter, "the server resumed a session the client did not offer", .{});
    }
    hs.suite = suite;
    hs.version = version;

    if (is_retry) return helloRetry(c, hs, m, ext_data);

    hs.server_random = random;
    if (version == .tls13) {
        const e = try readExtensions(c, hs, ext_data, .{ .supported_versions = true, .key_share = true, .duplicate = .illegal_parameter });
        const ks = e.key_share orelse return c.fail(.missing_extension, "the server sent no key share", .{});
        var kr = Reader.init(ks);
        const grp_v = kr.u16_() catch return c.decodeError();
        const public = (kr.prefixedNonEmpty(u16) catch return c.decodeError()).s;
        kr.expectEnd() catch return c.decodeError();
        var share: ?*suites.KeyShare = null;
        for (&hs.shares, hs.share_groups) |*s, sg| if (sg) |grp| if (@backingInt(grp) == grp_v) {
            share = &s.*.?;
        };
        const k = share orelse return c.fail(.illegal_parameter, "the server chose a group the client sent no share for", .{});
        var secret: [suites.max_shared_secret]u8 = undefined;
        defer std.crypto.secureZero(u8, &secret);
        const shared = suites.finishShare(k, public, &secret) catch return c.fail(.illegal_parameter, "the key share of the server is invalid", .{});
        hs.group = std.meta.activeTag(k.*);
        try c.consume(hs, m);
        hs.transcript.keep_raw = false;
        c.version = .tls13;
        conn.handshakeSecrets13(hs, shared);
        const n = suites.hashLen(hs.hash());
        try c.setReadProtection(suites.trafficProtection(suite, hs.server_hs[0..n]));
        // From here the client writes under its handshake keys, as
        // BoringSSL does, so an alert about the flight of the server
        // travels encrypted.
        try sendCompatCcs(c, hs);
        c.setWriteProtection(suites.trafficProtection(suite, hs.client_hs[0..n]));
        return goto(hs, .read_encrypted_extensions);
    }

    const e = try readExtensions(c, hs, ext_data, .{ .alpn = true, .ems = true, .reneg = true, .point_formats = true, .server_name = true, .supported_groups = true });
    if (e.reneg) |ri| if (ri.len != 0) return c.fail(.handshake_failure, "the server sent a renegotiation binding for a new connection", .{});
    if (e.point_formats) |pf| if (std.mem.indexOfScalar(u8, pf, 0) == null)
        return c.fail(.illegal_parameter, "the server does not accept uncompressed points", .{});
    hs.ems = e.ems;
    try setAlpn(c, e.alpn);
    try c.consume(hs, m);
    c.version = .tls12;
    return goto(hs, .read_certificate_12);
}

fn setAlpn(c: *Conn, chosen: ?[]const u8) Error!void {
    const name = chosen orelse return;
    for (c.cfg.alpn.items) |p| {
        if (std.mem.eql(u8, p, name)) {
            c.alpn = try c.gpa.dupe(u8, name);
            return;
        }
    }
    return c.fail(.illegal_parameter, "the server chose a protocol the client did not offer", .{});
}

fn helloRetry(c: *Conn, hs: *Handshake, m: conn.Message, ext_data: []const u8) Error!Step {
    const e = try readExtensions(c, hs, ext_data, .{ .supported_versions = true, .key_share = true, .cookie = true, .duplicate = .illegal_parameter });
    if (e.key_share == null and e.cookie == null)
        return c.fail(.illegal_parameter, "the HelloRetryRequest of the server changes nothing", .{});
    if (e.key_share) |ks| {
        var kr = Reader.init(ks);
        const grp_v = kr.u16_() catch return c.decodeError();
        kr.expectEnd() catch return c.decodeError();
        const grp = suites.Group.fromInt(grp_v) orelse return c.fail(.illegal_parameter, "the server asked for a group the client did not offer", .{});
        if (std.mem.indexOfScalar(suites.Group, c.cfg.groups, grp) == null)
            return c.fail(.illegal_parameter, "the server asked for a group the client did not offer", .{});
        for (hs.share_groups) |sg| if (sg == grp) return c.fail(.illegal_parameter, "the server asked for a group the client already sent a share for", .{});
        for (&hs.shares) |*s| if (s.*) |*k| {
            k.wipe();
            s.* = null;
        };
        hs.share_groups = .{ null, null };
        makeShare(c, hs, 0, grp);
        hs.retry_group = true;
    }
    if (e.cookie) |ck| hs.cookie = try c.gpa.dupe(u8, ck);
    try hs.transcript.restartAfterRetry(c.gpa, hs.hash());
    try c.consume(hs, m);
    try conn.endOfFlight(c);
    hs.retried = true;
    try sendCompatCcs(c, hs);
    try sendClientHello(c, hs);
    return goto(hs, .read_server_hello);
}

/// Sends the ChangeCipherSpec of the compatibility mode, once, before the
/// second ClientHello or the second flight.
fn sendCompatCcs(c: *Conn, hs: *Handshake) Error!void {
    if (hs.ccs_sent or hs.session_id_len == 0) return;
    hs.ccs_sent = true;
    try c.queueRecord(conn.ContentType.change_cipher_spec, &.{1});
}

// ---------------------------------------------------------------------
// TLS 1.3

fn readEncryptedExtensions(c: *Conn, hs: *Handshake) Error!Step {
    const m = (try c.peekMessage()) orelse return .read;
    if (m.typ != HT.encrypted_extensions) return c.fail(.unexpected_message, "the server sent an unexpected message", .{});
    var r = Reader.init(m.body);
    const exts = r.prefixed(u16) catch return c.decodeError();
    r.expectEnd() catch return c.decodeError();
    const e = try readExtensions(c, hs, exts.s, .{ .alpn = true, .server_name = true, .supported_groups = true });
    try setAlpn(c, e.alpn);
    try c.consume(hs, m);
    return goto(hs, .read_certificate_request_13);
}

fn readCertificateRequest13(c: *Conn, hs: *Handshake) Error!Step {
    const m = (try c.peekMessage()) orelse return .read;
    if (m.typ != HT.certificate_request) return goto(hs, .read_certificate_13);
    var r = Reader.init(m.body);
    const ctx = r.prefixed(u8) catch return c.decodeError();
    var exts = r.prefixed(u16) catch return c.decodeError();
    r.expectEnd() catch return c.decodeError();
    // A request during the handshake carries no context.
    if (ctx.s.len != 0) return c.decodeError();
    hs.cert_context_len = 0;
    if (try conn.duplicateExtension(c, exts.s)) return c.fail(.decode_error, "the server sent an extension twice", .{});
    var have_schemes = false;
    while (!exts.empty()) {
        const id = exts.u16_() catch return c.decodeError();
        const body = (exts.prefixed(u16) catch return c.decodeError()).s;
        switch (id) {
            Ext.signature_algorithms => {
                try conn.readSchemes(c, hs, body);
                have_schemes = true;
            },
            Ext.certificate_authorities => try conn.checkAuthorities(c, body),
            else => {},
        }
    }
    if (!have_schemes) return c.fail(.missing_extension, "the certificate request of the server lists no signature schemes", .{});
    hs.cert_requested = true;
    try c.consume(hs, m);
    return goto(hs, .read_certificate_13);
}

fn readCertificate13(c: *Conn, hs: *Handshake) Error!Step {
    const m = (try c.peekMessage()) orelse return .read;
    if (m.typ != HT.certificate) return c.fail(.unexpected_message, "the server sent an unexpected message", .{});
    try conn.readCertificates(c, hs, m.body, true);
    try conn.verifyPeer(c, hs);
    try c.consume(hs, m);
    return goto(hs, .read_certificate_verify_13);
}

fn readCertificateVerify13(c: *Conn, hs: *Handshake) Error!Step {
    const m = (try c.peekMessage()) orelse return .read;
    if (m.typ != HT.certificate_verify) return c.fail(.unexpected_message, "the server sent an unexpected message", .{});
    var r = Reader.init(m.body);
    const scheme_v = r.u16_() catch return c.decodeError();
    const sig = (r.prefixed(u16) catch return c.decodeError()).s;
    r.expectEnd() catch return c.decodeError();
    const key = hs.peer_certs.items[0].key;
    const scheme = conn.acceptableScheme(scheme_v, key, .tls13) orelse
        return c.fail(.illegal_parameter, "the server signed with a scheme the client did not offer", .{});
    hs.peer_scheme = scheme_v;
    var th: [suites.max_hash]u8 = undefined;
    var content: [64 + 34 + suites.max_hash]u8 = undefined;
    const msg = conn.certificateVerifyContent(true, hs.transcriptHash(&th), &content);
    if (!x509.verifySignature(key, scheme.alg(), msg, sig))
        return c.fail(.decrypt_error, "the signature of the server is invalid", .{});
    try c.consume(hs, m);
    return goto(hs, .read_finished_13);
}

fn readFinished13(c: *Conn, hs: *Handshake) Error!Step {
    const m = (try c.peekMessage()) orelse return .read;
    if (m.typ != HT.finished) return c.fail(.unexpected_message, "the server sent an unexpected message", .{});
    const n = suites.hashLen(hs.hash());
    try conn.checkFinished13(c, hs, m.body, hs.server_hs[0..n]);
    try c.consume(hs, m);
    const app = conn.applicationSecrets13(c, hs);
    c.read_secret = app.server;
    c.write_secret = app.client;
    try c.setReadProtection(suites.trafficProtection(hs.suite.?, app.server[0..n]));

    // The second flight, under the handshake keys of the client.
    if (hs.cert_requested) try sendCertificate13(c, hs);
    var th: [suites.max_hash]u8 = undefined;
    var vd: [suites.max_hash]u8 = undefined;
    const verify = suites.finishedVerify(hs.hash(), hs.client_hs[0..n], hs.transcriptHash(&th), &vd);
    var msg: [4 + suites.max_hash]u8 = undefined;
    msg[0] = HT.finished;
    std.mem.writeInt(u24, msg[1..4], @intCast(n), .big);
    @memcpy(msg[4..][0..n], verify);
    try c.sendMessage(hs, msg[0 .. 4 + n]);
    c.setWriteProtection(suites.trafficProtection(hs.suite.?, app.client[0..n]));
    return .done;
}

/// The certificate of the client in TLS 1.3: the first identity with a
/// scheme the server accepts, or an empty list, which lets the server
/// decide whether to go on.
fn sendCertificate13(c: *Conn, hs: *Handshake) Error!void {
    var id: ?*config.Identity = null;
    var scheme: ?suites.Scheme = null;
    for (c.cfg.identities.items) |cand| {
        if (config.pickScheme(cand, hs.peerSchemes(), .tls13)) |s| {
            id = cand;
            scheme = s;
            break;
        }
    }
    if (id == null and c.cfg.identities.items.len > 0) return noIdentityFits(c);
    var w = wire.Writer.init(c.gpa);
    defer w.deinit();
    const m = try conn.beginMessage(&w, HT.certificate);
    try w.byte(hs.cert_context_len);
    try w.put(hs.cert_context[0..hs.cert_context_len]);
    const list = try w.open(u24);
    if (id) |ident| for (ident.chain) |der| {
        w.prefixed(u24, der) catch return c.fail(.internal_error, "a certificate is too long", .{});
        try w.int(u16, 0);
    };
    try close(c, &w, list);
    try conn.finishMessage(c, &w, m);
    try c.sendMessage(hs, w.items());
    const ident = id orelse return;
    try sendCertificateVerify13(c, hs, ident, scheme.?, false);
}

/// Fails the handshake when the client holds certificates and none fits
/// the request of the server, as BoringSSL does, so that a client that
/// means to authenticate never goes on without it.
fn noIdentityFits(c: *Conn) Error {
    return c.fail(.handshake_failure, "no certificate of the client fits the request of the server", .{});
}

pub fn sendCertificateVerify13(c: *Conn, hs: *Handshake, id: *const config.Identity, scheme: suites.Scheme, server_side: bool) Error!void {
    var th: [suites.max_hash]u8 = undefined;
    var content: [64 + 34 + suites.max_hash]u8 = undefined;
    const msg = conn.certificateVerifyContent(server_side, hs.transcriptHash(&th), &content);
    var sig_buf: [config.max_signature]u8 = undefined;
    const sig = config.sign(id, scheme, msg, c.cfg.rng(), &sig_buf) catch return c.fail(.internal_error, "signing failed", .{});
    var w = wire.Writer.init(c.gpa);
    defer w.deinit();
    const m = try conn.beginMessage(&w, HT.certificate_verify);
    try w.int(u16, @backingInt(scheme));
    w.prefixed(u16, sig) catch unreachable;
    try conn.finishMessage(c, &w, m);
    try c.sendMessage(hs, w.items());
}

// ---------------------------------------------------------------------
// TLS 1.2

fn readCertificate12(c: *Conn, hs: *Handshake) Error!Step {
    const m = (try c.peekMessage()) orelse return .read;
    if (m.typ != HT.certificate) return c.fail(.unexpected_message, "the server sent an unexpected message", .{});
    try conn.readCertificates(c, hs, m.body, false);
    try conn.verifyPeer(c, hs);
    const kt = std.meta.activeTag(hs.peer_certs.items[0].key);
    const fits = switch (hs.suite.?.auth()) {
        .rsa => kt == .rsa,
        .ecdsa => kt != .rsa,
        .any => true,
    };
    if (!fits) return c.fail(.illegal_parameter, "the certificate of the server does not fit its cipher suite", .{});
    // TLS 1.2 ties the curve of an ECDSA key to the groups the client
    // offers (RFC 8422, section 5.1).
    const curve: ?suites.Group = switch (kt) {
        .p256 => .secp256r1,
        .p384 => .secp384r1,
        else => null,
    };
    if (curve) |g| if (std.mem.indexOfScalar(suites.Group, c.cfg.groups, g) == null)
        return c.fail(.illegal_parameter, "the certificate of the server has a curve the client did not offer", .{});
    try c.consume(hs, m);
    return goto(hs, .read_server_key_exchange);
}

fn readServerKeyExchange(c: *Conn, hs: *Handshake) Error!Step {
    const m = (try c.peekMessage()) orelse return .read;
    if (m.typ != HT.server_key_exchange) return c.fail(.unexpected_message, "the server sent an unexpected message", .{});
    var r = Reader.init(m.body);
    const curve_type = r.u8_() catch return c.decodeError();
    const grp_v = r.u16_() catch return c.decodeError();
    const public = (r.prefixedNonEmpty(u8) catch return c.decodeError()).s;
    const params = m.body[0 .. m.body.len - r.len()];
    const scheme_v = r.u16_() catch return c.decodeError();
    const sig = (r.prefixed(u16) catch return c.decodeError()).s;
    r.expectEnd() catch return c.decodeError();
    if (curve_type != 3) return c.fail(.illegal_parameter, "the server chose a curve type other than named curves", .{});
    const grp = suites.Group.fromInt(grp_v) orelse return c.fail(.illegal_parameter, "the server chose a group the client did not offer", .{});
    if (!grp.classic() or std.mem.indexOfScalar(suites.Group, c.cfg.groups, grp) == null)
        return c.fail(.illegal_parameter, "the server chose a group the client did not offer", .{});
    const key = hs.peer_certs.items[0].key;
    const scheme = conn.acceptableScheme(scheme_v, key, .tls12) orelse
        return c.fail(.illegal_parameter, "the server signed with a scheme the client did not offer", .{});
    hs.peer_scheme = scheme_v;
    var signed: std.ArrayList(u8) = .empty;
    defer signed.deinit(c.gpa);
    try signed.appendSlice(c.gpa, &hs.client_random);
    try signed.appendSlice(c.gpa, &hs.server_random);
    try signed.appendSlice(c.gpa, params);
    if (!x509.verifySignature(key, scheme.alg(), signed.items, sig))
        return c.fail(.decrypt_error, "the signature of the server is invalid", .{});

    // The share of the client, and the premaster secret.
    var pub_c: [suites.max_share]u8 = undefined;
    var made = suites.generateShare(grp, c.cfg.rng(), &pub_c);
    defer made.share.wipe();
    var secret: [suites.max_shared_secret]u8 = undefined;
    defer std.crypto.secureZero(u8, &secret);
    const pms = suites.finishShare(&made.share, public, &secret) catch return c.fail(.illegal_parameter, "the key share of the server is invalid", .{});
    hs.group = grp;
    // The master secret waits for the transcript through the
    // ClientKeyExchange, so the premaster secret and the public share of
    // the client stay until then.
    @memcpy(hs.pms[0..pms.len], pms);
    hs.pms_len = @intCast(pms.len);
    @memcpy(hs.share_public[0][0..made.len], pub_c[0..made.len]);
    hs.share_public_len[0] = @intCast(made.len);
    try c.consume(hs, m);
    return goto(hs, .read_certificate_request_12);
}

fn readCertificateRequest12(c: *Conn, hs: *Handshake) Error!Step {
    const m = (try c.peekMessage()) orelse return .read;
    if (m.typ != HT.certificate_request) return goto(hs, .read_server_hello_done);
    var r = Reader.init(m.body);
    const types = (r.prefixedNonEmpty(u8) catch return c.decodeError()).s;
    hs.cert_types = 0;
    for (types) |t| switch (t) {
        1 => hs.cert_types |= 1,
        64 => hs.cert_types |= 2,
        else => {},
    };
    const schemes = r.bytes(r.len()) catch unreachable;
    var sr = Reader.init(schemes);
    const list = sr.prefixedNonEmpty(u16) catch return c.decodeError();
    _ = sr.prefixed(u16) catch return c.decodeError();
    sr.expectEnd() catch return c.decodeError();
    var lw = wire.Writer.init(c.gpa);
    defer lw.deinit();
    try lw.prefixedFit(u16, list.s);
    try conn.readSchemes(c, hs, lw.items());
    hs.cert_requested = true;
    try c.consume(hs, m);
    return goto(hs, .read_server_hello_done);
}

fn readServerHelloDone(c: *Conn, hs: *Handshake) Error!Step {
    const m = (try c.peekMessage()) orelse return .read;
    if (m.typ != HT.server_hello_done) return c.fail(.unexpected_message, "the server sent an unexpected message", .{});
    if (m.body.len != 0) return c.decodeError();
    try c.consume(hs, m);
    try conn.endOfFlight(c);

    // The certificate of the client, when the server asked for one.
    var id: ?*config.Identity = null;
    var scheme: ?suites.Scheme = null;
    if (hs.cert_requested) {
        for (c.cfg.identities.items) |cand| {
            const type_bit: u8 = if (cand.keyType() == .rsa) 1 else 2;
            if (hs.cert_types & type_bit == 0) continue;
            if (config.pickScheme(cand, hs.peerSchemes(), .tls12)) |s| {
                id = cand;
                scheme = s;
                break;
            }
        }
        if (id == null and c.cfg.identities.items.len > 0) return noIdentityFits(c);
        var w = wire.Writer.init(c.gpa);
        defer w.deinit();
        const cm = try conn.beginMessage(&w, HT.certificate);
        const list = try w.open(u24);
        if (id) |ident| for (ident.chain) |der| {
            w.prefixed(u24, der) catch return c.fail(.internal_error, "a certificate is too long", .{});
        };
        try close(c, &w, list);
        try conn.finishMessage(c, &w, cm);
        try c.sendMessage(hs, w.items());
    }

    // ClientKeyExchange.
    {
        var w = wire.Writer.init(c.gpa);
        defer w.deinit();
        const km = try conn.beginMessage(&w, HT.client_key_exchange);
        try w.prefixedFit(u8, hs.share_public[0][0..hs.share_public_len[0]]);
        try conn.finishMessage(c, &w, km);
        try c.sendMessage(hs, w.items());
    }
    conn.masterSecret12(hs, hs.pms[0..hs.pms_len]);
    std.crypto.secureZero(u8, &hs.pms);

    if (id) |ident| {
        var sig_buf: [config.max_signature]u8 = undefined;
        const sig = config.sign(ident, scheme.?, hs.transcript.raw.items, c.cfg.rng(), &sig_buf) catch
            return c.fail(.internal_error, "signing failed", .{});
        var w = wire.Writer.init(c.gpa);
        defer w.deinit();
        const vm = try conn.beginMessage(&w, HT.certificate_verify);
        try w.int(u16, @backingInt(scheme.?));
        w.prefixed(u16, sig) catch unreachable;
        try conn.finishMessage(c, &w, vm);
        try c.sendMessage(hs, w.items());
    }
    hs.transcript.keep_raw = false;

    const keys = suites.keyBlock12(hs.suite.?, &hs.master12, &hs.client_random, &hs.server_random);
    try c.queueRecord(conn.ContentType.change_cipher_spec, &.{1});
    c.setWriteProtection(keys[0]);
    hs.pending_read = keys[1];
    var vd: [12]u8 = undefined;
    conn.finished12(hs, true, &vd);
    var msg: [16]u8 = undefined;
    msg[0] = HT.finished;
    std.mem.writeInt(u24, msg[1..4], 12, .big);
    @memcpy(msg[4..16], &vd);
    try c.sendMessage(hs, &msg);
    hs.expect_ccs = true;
    return goto(hs, .read_change_cipher_spec);
}

fn readChangeCipherSpec(c: *Conn, hs: *Handshake) Error!Step {
    if (!hs.got_ccs) {
        if (try c.peekMessage()) |_| return c.fail(.unexpected_message, "the server sent an unexpected message", .{});
        return .read;
    }
    hs.expect_ccs = false;
    try c.setReadProtection(hs.pending_read.?);
    hs.pending_read.?.wipe();
    hs.pending_read = null;
    return goto(hs, .read_finished_12);
}

fn readFinished12(c: *Conn, hs: *Handshake) Error!Step {
    const m = (try c.peekMessage()) orelse return .read;
    if (m.typ != HT.finished) return c.fail(.unexpected_message, "the server sent an unexpected message", .{});
    try conn.checkFinished12(c, hs, m.body, false);
    try c.consume(hs, m);
    try conn.endOfFlight(c);
    return .done;
}

// Probe: plans the codec, TLS, and BoGo checks on every system.
