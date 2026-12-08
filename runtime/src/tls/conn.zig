//! A TLS connection: the record layer, alerts, and the driver of the
//! handshake state machines of `client.zig` and `server.zig`, after the
//! structure of BoringSSL (`ssl/s3_pkt.cc`, `ssl/tls_record.cc`, and
//! `ssl/handshake.cc`).
//!
//! The connection never waits. It reads and writes through a transport
//! whose calls return `again` when the socket is not ready, and every
//! function of the connection then fails with `error.WantRead` or
//! `error.WantWrite`. The caller waits for the socket and calls the same
//! function again, which continues where it stopped: the state machines
//! only consume a message once it has arrived whole, and what they write
//! waits in the output buffer until the transport takes it.

const std = @import("std");
const wire = @import("wire.zig");
const suites = @import("suites.zig");
const x509 = @import("x509.zig");
const config = @import("config.zig");
const client = @import("client.zig");
const server = @import("server.zig");

pub const Config = config.Config;
pub const Protection = suites.Protection;
pub const Version = suites.Version;

pub const IoResult = union(enum) {
    n: usize,
    again,
    eof,
    fail,
};

pub const Transport = struct {
    ctx: ?*anyopaque,
    send: *const fn (ctx: ?*anyopaque, data: []const u8) IoResult,
    recv: *const fn (ctx: ?*anyopaque, buf: []u8) IoResult,
};

pub const Error = error{
    /// The transport has no data yet. Wait until the socket is readable.
    WantRead,
    /// The transport takes no more data yet. Wait until it is writable.
    WantWrite,
    /// The peer closed the connection with a close_notify alert.
    Closed,
    /// The transport ended without a close_notify alert.
    Eof,
    /// The transport failed, as its callback reported.
    IoFailed,
    /// The protocol failed. `failureText` says why.
    Protocol,
    OutOfMemory,
};

// ---------------------------------------------------------------------
// Constants of the protocol

pub const ContentType = struct {
    pub const change_cipher_spec: u8 = 20;
    pub const alert: u8 = 21;
    pub const handshake: u8 = 22;
    pub const application_data: u8 = 23;
};

pub const HandshakeType = struct {
    pub const hello_request: u8 = 0;
    pub const client_hello: u8 = 1;
    pub const server_hello: u8 = 2;
    pub const new_session_ticket: u8 = 4;
    pub const end_of_early_data: u8 = 5;
    pub const encrypted_extensions: u8 = 8;
    pub const certificate: u8 = 11;
    pub const server_key_exchange: u8 = 12;
    pub const certificate_request: u8 = 13;
    pub const server_hello_done: u8 = 14;
    pub const certificate_verify: u8 = 15;
    pub const client_key_exchange: u8 = 16;
    pub const finished: u8 = 20;
    pub const key_update: u8 = 24;
    pub const message_hash: u8 = 254;
};

pub const Ext = struct {
    pub const server_name: u16 = 0;
    pub const status_request: u16 = 5;
    pub const supported_groups: u16 = 10;
    pub const ec_point_formats: u16 = 11;
    pub const signature_algorithms: u16 = 13;
    pub const alpn: u16 = 16;
    pub const sct: u16 = 18;
    pub const padding: u16 = 21;
    pub const extended_master_secret: u16 = 23;
    pub const session_ticket: u16 = 35;
    pub const pre_shared_key: u16 = 41;
    pub const early_data: u16 = 42;
    pub const supported_versions: u16 = 43;
    pub const cookie: u16 = 44;
    pub const psk_key_exchange_modes: u16 = 45;
    pub const certificate_authorities: u16 = 47;
    pub const post_handshake_auth: u16 = 49;
    pub const signature_algorithms_cert: u16 = 50;
    pub const key_share: u16 = 51;
    pub const ticket_flags: u16 = 62;
    pub const renegotiation_info: u16 = 0xff01;
};

pub const Alert = enum(u8) {
    close_notify = 0,
    unexpected_message = 10,
    bad_record_mac = 20,
    record_overflow = 22,
    handshake_failure = 40,
    bad_certificate = 42,
    unsupported_certificate = 43,
    certificate_revoked = 44,
    certificate_expired = 45,
    certificate_unknown = 46,
    illegal_parameter = 47,
    unknown_ca = 48,
    access_denied = 49,
    decode_error = 50,
    decrypt_error = 51,
    protocol_version = 70,
    insufficient_security = 71,
    internal_error = 80,
    inappropriate_fallback = 86,
    user_canceled = 90,
    no_renegotiation = 100,
    missing_extension = 109,
    unsupported_extension = 110,
    unrecognized_name = 112,
    bad_certificate_status_response = 113,
    unknown_psk_identity = 115,
    certificate_required = 116,
    no_application_protocol = 120,
    _,

    pub fn name(a: Alert) []const u8 {
        return switch (a) {
            _ => "unknown",
            else => @tagName(a),
        };
    }
};

/// The largest plain text of a record.
pub const max_plain = 16384;
const max_cipher_12 = max_plain + 2048;
const max_cipher_13 = max_plain + 256;
const max_record = 5 + max_cipher_12;
/// The largest handshake message this end reads, which bounds what a peer
/// can make it buffer. A chain of certificates is the largest message.
pub const max_message = 1 << 17;
/// The consecutive empty records, warning alerts, and key updates a peer
/// may send, as in BoringSSL.
const max_empty_records = 32;
const max_warning_alerts = 4;
const max_key_updates = 32;
const max_early_skipped = 16384;
/// The records a key of TLS 1.3 seals before this end replaces it, well
/// within the limits of RFC 8446, section 5.5.
const key_update_after: u64 = 1 << 23;

pub const downgrade_tls12 = "DOWNGRD\x01";
/// The random that JDK 11 sends in a ServerHello of TLS 1.2, which looks
/// like a downgrade and is refused as one, as BoringSSL refuses it.
pub const downgrade_jdk11 = "\xed\xbf\xb4\xa8\xc2\x47\x10\xff";
pub const hello_retry_random = [32]u8{
    0xcf, 0x21, 0xad, 0x74, 0xe5, 0x9a, 0x61, 0x11, 0xbe, 0x1d, 0x8c, 0x02, 0x1e, 0x65, 0xb8, 0x91,
    0xc2, 0xa2, 0x11, 0x16, 0x7a, 0xbb, 0x8c, 0x5e, 0x07, 0x9e, 0x09, 0xe2, 0xc8, 0xa8, 0x33, 0x9c,
};

// ---------------------------------------------------------------------
// The state of a handshake

pub const Message = struct {
    typ: u8,
    body: []const u8,
    raw: []const u8,
};

/// What one step of a state machine did.
pub const Step = enum {
    /// It moved on, and the next step runs.
    next,
    /// It waits for a message or a record that has not arrived.
    read,
    /// The handshake is complete.
    done,
};

pub const max_schemes = 32;

/// The state that only a handshake needs, freed when it completes.
pub const Handshake = struct {
    state: u8 = 0,
    transcript: suites.Transcript = .{},
    client_random: [32]u8 = undefined,
    server_random: [32]u8 = undefined,
    session_id: [32]u8 = undefined,
    session_id_len: u8 = 0,
    suite: ?suites.Suite = null,
    version: ?Version = null,
    group: ?suites.Group = null,
    shares: [2]?suites.KeyShare = .{ null, null },
    share_groups: [2]?suites.Group = .{ null, null },
    share_public: [2][suites.max_share]u8 = undefined,
    share_public_len: [2]u16 = .{ 0, 0 },
    /// The premaster secret of TLS 1.2, kept until the transcript that the
    /// extended master secret covers is complete.
    pms: [suites.max_shared_secret]u8 = undefined,
    pms_len: u8 = 0,
    retried: bool = false,
    /// Set when the HelloRetryRequest named a group for the second share.
    retry_group: bool = false,
    cookie: ?[]u8 = null,
    ems: bool = false,
    /// The signature scheme the peer signed the handshake with.
    peer_scheme: ?u16 = null,
    ccs_sent: bool = false,
    expect_ccs: bool = false,
    got_ccs: bool = false,
    /// The secrets of TLS 1.3.
    handshake_secret: [suites.max_hash]u8 = undefined,
    client_hs: [suites.max_hash]u8 = undefined,
    server_hs: [suites.max_hash]u8 = undefined,
    master: [suites.max_hash]u8 = undefined,
    /// The master secret of TLS 1.2.
    master12: [48]u8 = undefined,
    /// The Certificate message of the peer, which `peer_certs` points into.
    peer_cert_msg: ?[]u8 = null,
    peer_certs: std.ArrayList(x509.Cert) = .empty,
    /// What the peer asked of a certificate of this end.
    cert_requested: bool = false,
    /// The certificate types of a CertificateRequest of TLS 1.2, as bits:
    /// 1 for rsa_sign and 2 for ecdsa_sign.
    cert_types: u8 = 3,
    cert_context: [255]u8 = undefined,
    cert_context_len: u8 = 0,
    peer_schemes: [max_schemes]u16 = undefined,
    peer_schemes_len: u8 = 0,
    identity: ?*config.Identity = null,
    scheme: ?suites.Scheme = null,
    /// The key share of a server in TLS 1.2.
    server_share: ?suites.KeyShare = null,
    /// The GREASE values of a client (RFC 8701), drawn once.
    grease: [8]u16 = undefined,
    /// The protocols of ALPN that a client offered, for a server.
    client_alpn: ?[]const u8 = null,
    offered_sni: bool = false,
    sni_acked: bool = false,
    /// A server answered with ALPN, a client asked for it.
    want_alpn: bool = false,
    /// The protection a server of TLS 1.3 reads the client Finished with.
    pending_read: ?Protection = null,

    pub fn deinit(hs: *Handshake, gpa: std.mem.Allocator) void {
        hs.transcript.deinit(gpa);
        if (hs.cookie) |ck| gpa.free(ck);
        if (hs.peer_cert_msg) |m| gpa.free(m);
        hs.peer_certs.deinit(gpa);
        for (&hs.shares) |*s| if (s.*) |*k| k.wipe();
        if (hs.server_share) |*k| k.wipe();
        if (hs.client_alpn) |a| gpa.free(a);
        std.crypto.secureZero(u8, &hs.handshake_secret);
        std.crypto.secureZero(u8, &hs.client_hs);
        std.crypto.secureZero(u8, &hs.server_hs);
        std.crypto.secureZero(u8, &hs.master);
        std.crypto.secureZero(u8, &hs.master12);
        std.crypto.secureZero(u8, &hs.pms);
    }

    pub fn hash(hs: *const Handshake) suites.HashKind {
        return hs.suite.?.hash();
    }

    pub fn transcriptHash(hs: *const Handshake, out: *[suites.max_hash]u8) []const u8 {
        return hs.transcript.current(hs.hash(), out);
    }

    pub fn peerSchemes(hs: *const Handshake) []const u16 {
        return hs.peer_schemes[0..hs.peer_schemes_len];
    }
};

// ---------------------------------------------------------------------
// The connection

pub const State = enum { handshake, open, failed };

pub const Conn = struct {
    gpa: std.mem.Allocator,
    cfg: *Config,
    transport: Transport,
    is_server: bool,
    state: State = .handshake,

    // The record layer.
    rbuf: []u8,
    /// The raw bytes the transport delivered are `rbuf[rpos..rlen]`.
    rpos: usize = 0,
    rlen: usize = 0,
    /// Application data of the last record that a read has not returned.
    app: []u8 = &.{},
    wbuf: std.ArrayList(u8) = .empty,
    wpos: usize = 0,
    /// The plain text of a write that waits in `wbuf`.
    pending_write: usize = 0,
    read_prot: ?Protection = null,
    write_prot: ?Protection = null,
    /// The traffic secrets of TLS 1.3, for KeyUpdate.
    read_secret: [suites.max_hash]u8 = undefined,
    write_secret: [suites.max_hash]u8 = undefined,

    hs: ?*Handshake = null,
    hs_buf: std.ArrayList(u8) = .empty,
    hs_pos: usize = 0,

    version: ?Version = null,
    suite: ?suites.Suite = null,
    group: ?suites.Group = null,
    alpn: ?[]u8 = null,
    servername: ?[]u8 = null,
    /// What the handshake settled besides the version, the suite, and the
    /// group: whether a HelloRetryRequest came first, whether TLS 1.2 used
    /// the extended master secret, and the signature scheme of the peer.
    retried: bool = false,
    ems: bool = false,
    peer_scheme: ?u16 = null,

    received_close: bool = false,
    /// Whether an alert in the clear is still taken, from the hello of a
    /// TLS 1.3 server to the first encrypted record of its client.
    plain_alerts: bool = false,
    /// Set while the records of early data that a server refused may
    /// arrive: they fail to open, or come before the keys of the second
    /// ClientHello, and are skipped up to `max_early_skipped` bytes.
    skip_early_data: bool = false,
    early_skipped: usize = 0,
    sent_close: bool = false,
    sent_first_record: bool = false,
    empty_records: u8 = 0,
    warning_alerts: u8 = 0,
    key_updates: u8 = 0,
    /// Set from the KeyUpdate this end sent in reply to a request until
    /// application data follows it, so a run of requests gets one reply
    /// (RFC 8446, section 4.6.3).
    key_update_pending: bool = false,
    handshake_finished: bool = false,

    failure_buf: [200]u8 = undefined,
    failure_len: usize = 0,
    /// Why the certificate of the peer did not verify, when that ended the
    /// handshake.
    verify_failure: ?x509.Failure = null,
    /// The alert the peer sent that ended the connection.
    peer_alert: ?Alert = null,

    /// Starts a connection under `cfg`, which it keeps alive. A client
    /// sends `servername` through SNI and checks the certificate of the
    /// server against it.
    pub fn create(gpa: std.mem.Allocator, cfg: *Config, servername: ?[]const u8, transport: Transport) error{OutOfMemory}!*Conn {
        const c = try gpa.create(Conn);
        errdefer gpa.destroy(c);
        const rbuf = try gpa.alloc(u8, 2 * max_record);
        errdefer gpa.free(rbuf);
        c.* = .{ .gpa = gpa, .cfg = cfg, .transport = transport, .is_server = cfg.server, .rbuf = rbuf };
        if (servername) |n| if (!cfg.server) {
            c.servername = try gpa.dupe(u8, n);
        };
        errdefer if (c.servername) |n| gpa.free(n);
        const hs = try gpa.create(Handshake);
        hs.* = .{};
        c.hs = hs;
        cfg.retain();
        return c;
    }

    pub fn destroy(c: *Conn) void {
        const gpa = c.gpa;
        if (c.hs) |hs| {
            hs.deinit(gpa);
            gpa.destroy(hs);
        }
        c.hs_buf.deinit(gpa);
        std.crypto.secureZero(u8, c.wbuf.items);
        c.wbuf.deinit(gpa);
        std.crypto.secureZero(u8, c.rbuf);
        gpa.free(c.rbuf);
        if (c.read_prot) |*p| p.wipe();
        if (c.write_prot) |*p| p.wipe();
        std.crypto.secureZero(u8, &c.read_secret);
        std.crypto.secureZero(u8, &c.write_secret);
        if (c.alpn) |a| gpa.free(a);
        if (c.servername) |n| gpa.free(n);
        c.cfg.release();
        gpa.destroy(c);
    }

    pub fn setTransport(c: *Conn, t: Transport) void {
        c.transport = t;
    }

    /// True once the handshake finished, also after a later failure, so a
    /// failure of the traffic that follows never reads as one of the
    /// handshake.
    pub fn handshakeDone(c: *const Conn) bool {
        return c.handshake_finished;
    }

    pub fn failureText(c: *const Conn) []const u8 {
        return c.failure_buf[0..c.failure_len];
    }

    pub fn versionName(c: *const Conn) ?[]const u8 {
        return if (c.version) |v| v.name() else null;
    }

    pub fn suiteName(c: *const Conn) ?[]const u8 {
        return if (c.suite) |s| s.name() else null;
    }

    /// The bytes of plain text that a read returns without the transport.
    pub fn pending(c: *const Conn) usize {
        return c.app.len;
    }

    // -----------------------------------------------------------------
    // Failures

    /// Ends the connection: records why, sends `alert` when it is not
    /// null, and fails every later call.
    pub fn fail(c: *Conn, alert: ?Alert, comptime fmt: []const u8, args: anytype) Error {
        c.noteFailure(alert, fmt, args);
        return error.Protocol;
    }

    /// The work of `fail`, for a caller that returns another error.
    pub fn noteFailure(c: *Conn, alert: ?Alert, comptime fmt: []const u8, args: anytype) void {
        if (c.state != .failed) {
            if (c.failure_len == 0) {
                const s = std.fmt.bufPrint(&c.failure_buf, fmt, args) catch c.failure_buf[0..];
                c.failure_len = s.len;
            }
            c.state = .failed;
            if (alert) |a| if (!c.sent_close) {
                c.queueAlert(2, a) catch {};
                c.sent_close = true;
                c.flush() catch {};
            };
        }
    }

    pub fn decodeError(c: *Conn) Error {
        return c.fail(.decode_error, "the peer sent a malformed message", .{});
    }

    fn failed(c: *Conn) Error {
        if (c.failure_len == 0) return c.fail(null, "the connection failed", .{});
        return error.Protocol;
    }

    // -----------------------------------------------------------------
    // Output

    /// Seals `data` in records of `ctype` and queues them.
    pub fn queueRecord(c: *Conn, ctype: u8, data: []const u8) Error!void {
        var rest = data;
        while (true) {
            const n = @min(rest.len, max_plain);
            try c.queueOne(ctype, rest[0..n]);
            rest = rest[n..];
            if (rest.len == 0) break;
        }
    }

    fn queueOne(c: *Conn, ctype: u8, frag: []const u8) Error!void {
        const gpa = c.gpa;
        if (c.write_prot) |*p| {
            const start = c.wbuf.items.len;
            const room = 5 + frag.len + p.overhead();
            try c.wbuf.ensureUnusedCapacity(gpa, room);
            c.wbuf.items.len += room;
            const out = c.wbuf.items[start..];
            const n = p.seal(out, ctype, frag);
            c.wbuf.items.len = start + n;
        } else {
            var hdr: [5]u8 = undefined;
            hdr[0] = ctype;
            // The first ClientHello carries the version of TLS 1.0 in its
            // record, as BoringSSL sends it, for old servers.
            const legacy: u16 = if (!c.is_server and !c.sent_first_record) 0x0301 else 0x0303;
            std.mem.writeInt(u16, hdr[1..3], legacy, .big);
            std.mem.writeInt(u16, hdr[3..5], @intCast(frag.len), .big);
            try c.wbuf.appendSlice(gpa, &hdr);
            try c.wbuf.appendSlice(gpa, frag);
        }
        c.sent_first_record = true;
    }

    pub fn queueAlert(c: *Conn, level: u8, a: Alert) Error!void {
        try c.queueRecord(ContentType.alert, &.{ level, @backingInt(a) });
    }

    /// Queues a handshake message, the four bytes of its header included,
    /// and adds it to the transcript.
    pub fn sendMessage(c: *Conn, hs: *Handshake, msg: []const u8) Error!void {
        try hs.transcript.update(c.gpa, msg);
        try c.queueRecord(ContentType.handshake, msg);
    }

    /// Hands the output buffer to the transport.
    pub fn flush(c: *Conn) Error!void {
        while (c.wpos < c.wbuf.items.len) {
            switch (c.transport.send(c.transport.ctx, c.wbuf.items[c.wpos..])) {
                .n => |n| c.wpos += n,
                .again => return error.WantWrite,
                .eof, .fail => return error.IoFailed,
            }
        }
        c.wbuf.clearRetainingCapacity();
        c.wpos = 0;
        // A burst of large writes leaves a large buffer, which goes back.
        if (c.wbuf.capacity > 4 * max_record) c.wbuf.clearAndFree(c.gpa);
    }

    // -----------------------------------------------------------------
    // Input

    fn headerLimit(c: *const Conn) usize {
        if (c.read_prot == null) return max_plain;
        return if (c.version == .tls13) max_cipher_13 else max_cipher_12;
    }

    /// Checks the header of the next record as soon as its five bytes are
    /// in, which catches a peer that speaks another protocol early.
    fn checkHeader(c: *Conn, hdr: *const [5]u8) Error!usize {
        const t = hdr[0];
        if (t < 20 or t > 23) {
            if (c.state == .handshake and c.version == null and std.ascii.isUpper(t) and std.ascii.isUpper(hdr[1]))
                return c.fail(null, "the peer does not speak TLS", .{});
            return c.fail(.unexpected_message, "the peer sent a record of an unknown type", .{});
        }
        const ver = std.mem.readInt(u16, hdr[1..3], .big);
        if (c.version != null) {
            if (ver != 0x0303) return c.fail(.protocol_version, "the peer sent a record of the wrong version", .{});
        } else if (ver >> 8 != 3) {
            return c.fail(.protocol_version, "the peer does not speak TLS", .{});
        }
        const len = std.mem.readInt(u16, hdr[3..5], .big);
        if (len > c.headerLimit()) return c.fail(.record_overflow, "the peer sent a record that is too long", .{});
        return len;
    }

    /// Reads until `rbuf` holds one whole record.
    fn fillRecord(c: *Conn) Error!void {
        while (true) {
            const avail = c.rlen - c.rpos;
            var need: usize = 5;
            if (avail >= 5) {
                need = 5 + try c.checkHeader(c.rbuf[c.rpos..][0..5]);
                if (avail >= need) return;
            }
            if (c.rpos + need > c.rbuf.len) {
                std.mem.copyForwards(u8, c.rbuf[0..avail], c.rbuf[c.rpos..c.rlen]);
                c.rpos = 0;
                c.rlen = avail;
            } else if (avail == 0) {
                c.rpos = 0;
                c.rlen = 0;
            }
            switch (c.transport.recv(c.transport.ctx, c.rbuf[c.rlen..])) {
                .n => |n| {
                    if (n == 0) return c.atEof();
                    c.rlen += n;
                },
                .again => return error.WantRead,
                .eof => return c.atEof(),
                .fail => return error.IoFailed,
            }
        }
    }

    fn atEof(c: *Conn) Error {
        if (c.state == .handshake) {
            c.noteFailure(null, "the peer closed the connection during the handshake", .{});
        }
        return error.Eof;
    }

    /// Reads one record and handles what it carries: handshake bytes go to
    /// the reassembly buffer, application data to `app`, and alerts and
    /// ChangeCipherSpec messages are handled here.
    pub fn readRecord(c: *Conn) Error!void {
        try c.fillRecord();
        const hdr = c.rbuf[c.rpos..][0..5];
        const len = std.mem.readInt(u16, hdr[3..5], .big);
        const body = c.rbuf[c.rpos + 5 ..][0..len];
        c.rpos += 5 + len;
        var ctype = hdr[0];
        var data: []u8 = body;

        const tls13 = c.version == .tls13;
        // In TLS 1.3 a peer in the compatibility mode of middleboxes sends
        // a ChangeCipherSpec in the clear, which carries nothing.
        if (ctype == ContentType.change_cipher_spec and (tls13 or (c.hs != null and c.hs.?.version == .tls13)) and c.state == .handshake) {
            if (len != 1 or body[0] != 1) return c.fail(.unexpected_message, "the peer sent a malformed ChangeCipherSpec", .{});
            return c.countEmpty();
        }
        if (c.read_prot) |*p| {
            // A client that rejects the flight of a TLS 1.3 server before
            // it has keys of its own may send its alert in the clear, as
            // Mbed TLS does. OpenSSL takes such an alert until the first
            // encrypted record of the client, and so does this server.
            if (tls13 and ctype == ContentType.alert and c.plain_alerts) return c.handleAlert(body);
            // The header is part of the authenticated data in TLS 1.3, so a
            // record whose outer type is not application_data fails to open.
            c.plain_alerts = false;
            const opened = p.open(hdr, body) orelse {
                if (c.skip_early_data) return c.skipEarly(len);
                return c.fail(.bad_record_mac, "a record from the peer did not authenticate", .{});
            };
            c.skip_early_data = false;
            // A peer that authenticates a wrong outer type with its keys
            // still breaks the form of TLS 1.3.
            if (tls13 and ctype != ContentType.application_data)
                return c.fail(.decode_error, "the peer sent an encrypted record whose outer type is not application_data", .{});
            ctype = opened.ctype;
            data = opened.data;
            // The inner plain text of TLS 1.3 may hold one byte of type past
            // the limit, and its padding counts toward the limit.
            const inner = if (tls13) body.len - suites.tag_len else data.len;
            if (inner > @as(usize, max_plain) + @intFromBool(tls13))
                return c.fail(.record_overflow, "the peer sent a record that is too long", .{});
            if (tls13 and ctype == 0) return c.fail(.decrypt_error, "the peer sent a record without a content type", .{});
        } else if (ctype == ContentType.application_data) {
            if (c.skip_early_data) return c.skipEarly(len);
            return c.fail(.unexpected_message, "the peer sent application data before the handshake finished", .{});
        }

        // A record that carries bytes ends a run of empty records and
        // warning alerts.
        if (data.len > 0 and ctype != ContentType.alert) {
            c.empty_records = 0;
            c.warning_alerts = 0;
        }
        switch (ctype) {
            ContentType.alert => return c.handleAlert(data),
            ContentType.handshake => {
                if (data.len == 0) return c.fail(.unexpected_message, "the peer sent an empty handshake record", .{});
                if (c.hs_buf.items.len - c.hs_pos + data.len > max_message + 4)
                    return c.fail(.unexpected_message, "the peer sent a handshake message that is too long", .{});
                c.compactMessages();
                try c.hs_buf.appendSlice(c.gpa, data);
                if (c.state == .open) try c.postHandshake();
            },
            ContentType.application_data => {
                if (c.state != .open) return c.fail(.unexpected_message, "the peer sent application data before the handshake finished", .{});
                if (data.len == 0) return c.countEmpty();
                c.key_updates = 0;
                c.app = data;
            },
            ContentType.change_cipher_spec => {
                if (data.len != 1 or data[0] != 1) return c.fail(.unexpected_message, "the peer sent a malformed ChangeCipherSpec", .{});
                const hs = c.hs orelse return c.fail(.unexpected_message, "the peer sent an unexpected ChangeCipherSpec", .{});
                if (!hs.expect_ccs or hs.got_ccs) return c.fail(.unexpected_message, "the peer sent an unexpected ChangeCipherSpec", .{});
                // A message may not straddle the change of keys.
                if (c.hs_pos != c.hs_buf.items.len) return c.fail(.unexpected_message, "the peer sent a message across a change of keys", .{});
                hs.got_ccs = true;
            },
            else => return c.fail(.unexpected_message, "the peer sent a record of an unknown type", .{}),
        }
    }

    fn skipEarly(c: *Conn, len: usize) Error!void {
        c.early_skipped += len;
        if (c.early_skipped > max_early_skipped) return c.fail(.unexpected_message, "the peer sent too much early data", .{});
    }

    fn countEmpty(c: *Conn) Error!void {
        c.empty_records += 1;
        if (c.empty_records > max_empty_records) return c.fail(.unexpected_message, "the peer sent too many empty records", .{});
    }

    fn handleAlert(c: *Conn, data: []const u8) Error!void {
        if (data.len != 2) return c.fail(.decode_error, "the peer sent a malformed alert", .{});
        const level = data[0];
        const a: Alert = @fromBackingInt(@intCast(data[1]));
        if (level != 1 and level != 2) return c.fail(.illegal_parameter, "the peer sent an alert of an unknown level", .{});
        if (level == 1 and a == .close_notify) {
            c.received_close = true;
            if (c.state == .handshake) {
                c.noteFailure(null, "the peer closed the connection during the handshake", .{});
            }
            return error.Closed;
        }
        const tls13 = c.version == .tls13;
        // TLS 1.3 has no warning alerts apart from close_notify, and
        // user_canceled, which some peers send as a warning.
        if (level == 1 and tls13 and a != .user_canceled)
            return c.fail(.decode_error, "the peer sent a warning alert in TLS 1.3", .{});
        if (level == 1) {
            c.warning_alerts += 1;
            if (c.warning_alerts > max_warning_alerts) return c.fail(.unexpected_message, "the peer sent too many warning alerts", .{});
            return;
        }
        c.peer_alert = a;
        c.sent_close = true;
        return c.fail(null, "the peer sent the alert {s}", .{a.name()});
    }

    /// The next whole handshake message, or null when it has not arrived.
    pub fn peekMessage(c: *Conn) Error!?Message {
        const avail = c.hs_buf.items[c.hs_pos..];
        if (avail.len < 4) return null;
        const len = std.mem.readInt(u24, avail[1..4], .big);
        if (len > max_message) return c.fail(.unexpected_message, "the peer sent a handshake message that is too long", .{});
        if (avail.len < 4 + len) return null;
        return .{ .typ = avail[0], .body = avail[4..][0..len], .raw = avail[0 .. 4 + len] };
    }

    /// Marks `m`, the message `peekMessage` returned, as read, and adds it
    /// to the transcript of `hs` when there is one.
    pub fn consume(c: *Conn, hs: ?*Handshake, m: Message) Error!void {
        if (hs) |h| try h.transcript.update(c.gpa, m.raw);
        // The bytes stay in place until the next record arrives, so the
        // slices of a parsed message outlive its consumption.
        c.hs_pos += m.raw.len;
    }

    /// Drops the messages already consumed, before more bytes arrive.
    fn compactMessages(c: *Conn) void {
        if (c.hs_pos == 0) return;
        const rest = c.hs_buf.items.len - c.hs_pos;
        std.mem.copyForwards(u8, c.hs_buf.items[0..rest], c.hs_buf.items[c.hs_pos..]);
        c.hs_buf.shrinkRetainingCapacity(rest);
        c.hs_pos = 0;
        if (rest == 0 and c.hs_buf.capacity > 4 * max_plain) c.hs_buf.clearAndFree(c.gpa);
    }

    /// True when no part of a message waits, as must hold when the keys of
    /// the peer change.
    pub fn atMessageBoundary(c: *const Conn) bool {
        return c.hs_pos == c.hs_buf.items.len;
    }

    pub fn setReadProtection(c: *Conn, p: Protection) Error!void {
        if (!c.atMessageBoundary()) return c.fail(.unexpected_message, "the peer sent a message across a change of keys", .{});
        if (c.read_prot) |*old| old.wipe();
        c.read_prot = p;
    }

    pub fn setWriteProtection(c: *Conn, p: Protection) void {
        if (c.write_prot) |*old| old.wipe();
        c.write_prot = p;
    }

    // -----------------------------------------------------------------
    // The handshake

    /// Runs the handshake as far as the transport allows.
    pub fn handshake(c: *Conn) Error!void {
        switch (c.state) {
            .failed => return c.failed(),
            .open => return c.flush(),
            .handshake => {},
        }
        while (c.hs) |hs| {
            const r = (if (c.is_server) server.step(c, hs) else client.step(c, hs)) catch |e| {
                if (e == error.Protocol or e == error.OutOfMemory) {
                    if (e == error.OutOfMemory) c.noteFailure(.internal_error, "out of memory", .{});
                }
                return e;
            };
            switch (r) {
                .next => {},
                .read => {
                    try c.flush();
                    try c.readRecord();
                },
                .done => {
                    c.version = hs.version;
                    c.suite = hs.suite;
                    c.group = hs.group;
                    c.retried = hs.retried;
                    c.ems = hs.ems;
                    c.peer_scheme = hs.peer_scheme;
                    hs.deinit(c.gpa);
                    c.gpa.destroy(hs);
                    c.hs = null;
                    c.state = .open;
                    c.handshake_finished = true;
                    // Post-handshake messages may have come with the last
                    // flight.
                    try c.postHandshake();
                    return c.flush();
                },
            }
        }
    }

    // -----------------------------------------------------------------
    // After the handshake

    fn postHandshake(c: *Conn) Error!void {
        while (try c.peekMessage()) |m| {
            const tls13 = c.version == .tls13;
            switch (m.typ) {
                HandshakeType.new_session_ticket => {
                    if (!tls13 or c.is_server) return c.fail(.unexpected_message, "the peer sent an unexpected message", .{});
                    // Tickets are read past: this end does not resume.
                    try checkTicket(c, m.body);
                    try c.consume(null, m);
                },
                HandshakeType.key_update => {
                    if (!tls13) return c.fail(.unexpected_message, "the peer sent an unexpected message", .{});
                    if (m.body.len != 1 or m.body[0] > 1) return c.fail(.decode_error, "the peer sent a malformed KeyUpdate", .{});
                    const requested = m.body[0] == 1;
                    try c.consume(null, m);
                    c.key_updates += 1;
                    if (c.key_updates > max_key_updates) return c.fail(.unexpected_message, "the peer sent too many KeyUpdate messages", .{});
                    const h = c.suite.?.hash();
                    const n = suites.hashLen(h);
                    var next: [suites.max_hash]u8 = undefined;
                    suites.expandLabel(h, c.read_secret[0..n], "traffic upd", "", next[0..n]);
                    c.read_secret = next;
                    try c.setReadProtection(suites.trafficProtection(c.suite.?, next[0..n]));
                    std.crypto.secureZero(u8, &next);
                    if (requested and !c.key_update_pending) {
                        try c.sendKeyUpdate(false);
                        c.key_update_pending = true;
                    }
                },
                HandshakeType.hello_request => {
                    if (tls13 or c.is_server or m.body.len != 0) return c.fail(.unexpected_message, "the peer sent an unexpected message", .{});
                    return c.fail(.no_renegotiation, "the peer asked to renegotiate, which this end refuses", .{});
                },
                HandshakeType.client_hello => {
                    if (tls13 or !c.is_server) return c.fail(.unexpected_message, "the peer sent an unexpected message", .{});
                    return c.fail(.no_renegotiation, "the peer asked to renegotiate, which this end refuses", .{});
                },
                else => return c.fail(.unexpected_message, "the peer sent an unexpected message after the handshake", .{}),
            }
        }
    }

    /// Queues a KeyUpdate under the current keys of this end, then moves
    /// to the next keys.
    pub fn sendKeyUpdate(c: *Conn, request: bool) Error!void {
        const msg = [_]u8{ HandshakeType.key_update, 0, 0, 1, @intFromBool(request) };
        try c.queueRecord(ContentType.handshake, &msg);
        const h = c.suite.?.hash();
        const n = suites.hashLen(h);
        var next: [suites.max_hash]u8 = undefined;
        suites.expandLabel(h, c.write_secret[0..n], "traffic upd", "", next[0..n]);
        c.write_secret = next;
        c.setWriteProtection(suites.trafficProtection(c.suite.?, next[0..n]));
        std.crypto.secureZero(u8, &next);
    }

    /// Reads plain text into `buf`. Runs the handshake first when it is not
    /// complete. Fails with `error.Closed` once the peer closed the
    /// connection, and with `error.Eof` when the transport ended without
    /// a close_notify alert.
    pub fn read(c: *Conn, buf: []u8) Error!usize {
        if (c.state != .open) try c.handshake();
        while (true) {
            if (c.app.len > 0) {
                const n = @min(buf.len, c.app.len);
                @memcpy(buf[0..n], c.app[0..n]);
                c.app = c.app[n..];
                return n;
            }
            if (c.received_close) return error.Closed;
            if (c.state == .failed) return c.failed();
            if (buf.len == 0) return 0;
            try c.flush();
            try c.readRecord();
        }
    }

    /// Writes `data`, which a record or several carry. A call that fails
    /// with `error.WantWrite` must run again with the same data, which then
    /// returns once the transport took all of it.
    pub fn write(c: *Conn, data: []const u8) Error!usize {
        if (c.state != .open) try c.handshake();
        if (c.state == .failed) return c.failed();
        if (c.pending_write > 0) {
            try c.flush();
            const n = c.pending_write;
            c.pending_write = 0;
            return n;
        }
        if (c.sent_close) return c.fail(null, "the connection was closed", .{});
        if (data.len == 0) return 0;
        if (c.version == .tls13) if (c.write_prot) |p| if (p.seq >= key_update_after) try c.sendKeyUpdate(false);
        try c.queueRecord(ContentType.application_data, data);
        c.key_update_pending = false;
        c.pending_write = data.len;
        try c.flush();
        c.pending_write = 0;
        return data.len;
    }

    /// Sends a close_notify alert, once.
    pub fn closeNotify(c: *Conn) Error!void {
        if (c.state == .failed) return c.failed();
        if (!c.sent_close) {
            try c.queueAlert(1, .close_notify);
            c.sent_close = true;
        }
        try c.flush();
    }
};

/// Checks the form of a NewSessionTicket of TLS 1.3: a ticket that is
/// not empty, extensions that each appear once, and an early_data
/// extension of four bytes.
fn checkTicket(c: *Conn, body: []const u8) Error!void {
    var r = wire.Reader.init(body);
    _ = r.int(u32) catch return c.decodeError();
    _ = r.int(u32) catch return c.decodeError();
    _ = r.prefixed(u8) catch return c.decodeError();
    _ = r.prefixedNonEmpty(u16) catch return c.decodeError();
    var exts = r.prefixed(u16) catch return c.decodeError();
    r.expectEnd() catch return c.decodeError();
    if (try duplicateExtension(c, exts.s)) return c.fail(.illegal_parameter, "the peer sent an extension twice", .{});
    while (!exts.empty()) {
        const id = exts.u16_() catch unreachable;
        const e = (exts.prefixed(u16) catch unreachable).s;
        switch (id) {
            Ext.early_data => if (e.len != 4) return c.decodeError(),
            Ext.ticket_flags => {
                // A list of flags as a bit field, which must be minimal.
                var b = wire.Reader.init(e);
                const flags = b.prefixedNonEmpty(u8) catch return c.decodeError();
                b.expectEnd() catch return c.decodeError();
                if (flags.s[flags.s.len - 1] == 0) return c.fail(.illegal_parameter, "the peer sent ticket flags that are not minimal", .{});
            },
            else => {},
        }
    }
}

/// True when an extension appears twice in the extension block `data`,
/// which must be well formed or the call fails with decode_error.
pub fn duplicateExtension(c: *Conn, data: []const u8) Error!bool {
    var r = wire.Reader.init(data);
    var ids: [64]u16 = undefined;
    var n: usize = 0;
    while (!r.empty()) {
        const id = r.u16_() catch return c.decodeError();
        _ = r.prefixed(u16) catch return c.decodeError();
        for (ids[0..n]) |seen| if (seen == id) return true;
        if (n == ids.len) return c.decodeError();
        ids[n] = id;
        n += 1;
    }
    return false;
}

/// Checks the form of a certificate_authorities extension: a list of
/// distinguished names that is not empty and holds no empty name.
pub fn checkAuthorities(c: *Conn, data: []const u8) Error!void {
    var r = wire.Reader.init(data);
    var list = r.prefixedNonEmpty(u16) catch return c.decodeError();
    r.expectEnd() catch return c.decodeError();
    while (!list.empty()) _ = list.prefixedNonEmpty(u16) catch return c.decodeError();
}

/// Fails when handshake bytes follow the last message of a flight.
pub fn endOfFlight(c: *Conn) Error!void {
    if (!c.atMessageBoundary()) return c.fail(.unexpected_message, "the peer sent handshake data past the end of its flight", .{});
}

// ---------------------------------------------------------------------
// Shared pieces of the state machines

/// Writes the header of a handshake message and opens its body.
pub fn beginMessage(w: *wire.Writer, typ: u8) error{OutOfMemory}!wire.Writer.Block(u24) {
    try w.byte(typ);
    return w.open(u24);
}

pub fn finishMessage(c: *Conn, w: *wire.Writer, b: wire.Writer.Block(u24)) Error!void {
    b.close(w) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Overflow => return c.fail(.internal_error, "a handshake message is too long", .{}),
    };
}

/// Reads the certificate list of a Certificate message: the chain of
/// TLS 1.2, or the entries of TLS 1.3 with their extensions. The message
/// is copied, and the certificates point into the copy.
pub fn readCertificates(c: *Conn, hs: *Handshake, body: []const u8, tls13: bool) Error!void {
    const gpa = c.gpa;
    const copy = try gpa.dupe(u8, body);
    if (hs.peer_cert_msg) |old| gpa.free(old);
    hs.peer_cert_msg = copy;
    hs.peer_certs.clearRetainingCapacity();
    var r = wire.Reader.init(copy);
    if (tls13) {
        const ctx = r.prefixed(u8) catch return c.decodeError();
        // A server sends no context, and a client echoes the one of the
        // request.
        if (!std.mem.eql(u8, ctx.s, hs.cert_context[0..if (c.is_server) hs.cert_context_len else 0]))
            return c.fail(.illegal_parameter, "the peer sent a certificate for another request", .{});
    }
    var list = r.prefixed(u24) catch return c.decodeError();
    r.expectEnd() catch return c.decodeError();
    while (!list.empty()) {
        const der = (list.prefixedNonEmpty(u24) catch return c.decodeError()).s;
        if (tls13) {
            // This end asks for no OCSP response or timestamps, so each
            // certificate comes without extensions.
            const exts = list.prefixed(u16) catch return c.decodeError();
            if (exts.s.len != 0) return c.fail(.unsupported_extension, "the peer sent an extension with a certificate", .{});
        }
        const cert = x509.parse(der) catch |e| {
            if (hs.peer_certs.items.len == 0) {
                c.verify_failure = if (e == error.UnsupportedCertificate) .unsupported else .malformed;
                return c.fail(if (e == error.UnsupportedCertificate) .unsupported_certificate else .decode_error, "certificate verification failed: {s}", .{c.verify_failure.?.text()});
            }
            // An extra certificate that does not parse cannot help build a
            // path and is left out, as a store that holds it would too.
            continue;
        };
        try hs.peer_certs.append(gpa, cert);
    }
}

/// Verifies the chain of the peer under the configuration, failing the
/// handshake when it does not verify.
pub fn verifyPeer(c: *Conn, hs: *Handshake) Error!void {
    if (hs.peer_certs.items.len == 0) return c.fail(.bad_certificate, "the peer sent no certificate", .{});
    // The key of a server signs the handshake, so a key usage extension
    // on its leaf must allow signatures, whether or not the chain is
    // verified.
    if (!c.is_server) if (hs.peer_certs.items[0].key_usage) |ku| if (ku & x509.KeyUsage.digital_signature == 0) {
        c.verify_failure = .key_usage;
        return c.fail(.bad_certificate, "certificate verification failed: {s}", .{x509.Failure.key_usage.text()});
    };
    if (!c.cfg.verify) return;
    const store = c.cfg.ca orelse {
        c.verify_failure = .untrusted;
        return c.fail(.unknown_ca, "certificate verification failed: no trusted authority", .{});
    };
    const host: ?[]const u8 = if (c.is_server) null else c.servername;
    if (x509.verify(hs.peer_certs.items, store, .{
        .now = c.cfg.now(),
        .host = host,
        .purpose = if (c.is_server) .client else .server,
    })) |f| {
        c.verify_failure = f;
        const alert: Alert = switch (f) {
            .untrusted, .not_ca, .path_length, .too_many_certificates => .unknown_ca,
            .expired, .not_yet_valid => .certificate_expired,
            .unsupported => .unsupported_certificate,
            else => .bad_certificate,
        };
        return c.fail(alert, "certificate verification failed: {s}", .{f.text()});
    }
}

/// The content that a CertificateVerify of TLS 1.3 signs (RFC 8446,
/// section 4.4.3).
pub fn certificateVerifyContent(server_side: bool, transcript_hash: []const u8, out: *[64 + 34 + suites.max_hash]u8) []const u8 {
    @memset(out[0..64], 0x20);
    const ctx = if (server_side) "TLS 1.3, server CertificateVerify\x00" else "TLS 1.3, client CertificateVerify\x00";
    @memcpy(out[64..][0..ctx.len], ctx);
    @memcpy(out[64 + ctx.len ..][0..transcript_hash.len], transcript_hash);
    return out[0 .. 64 + ctx.len + transcript_hash.len];
}

/// Reads a list of signature schemes into the handshake.
pub fn readSchemes(c: *Conn, hs: *Handshake, data: []const u8) Error!void {
    var r = wire.Reader.init(data);
    var list = r.prefixedNonEmpty(u16) catch return c.decodeError();
    r.expectEnd() catch return c.decodeError();
    if (list.len() % 2 != 0) return c.decodeError();
    hs.peer_schemes_len = 0;
    while (!list.empty()) {
        const s = list.u16_() catch unreachable;
        if (hs.peer_schemes_len < max_schemes) {
            hs.peer_schemes[hs.peer_schemes_len] = s;
            hs.peer_schemes_len += 1;
        }
    }
}

/// True when `s` is a scheme this end verifies and that fits the key of
/// the peer's leaf in version `v`.
pub fn acceptableScheme(s: u16, key: x509.PublicKey, v: Version) ?suites.Scheme {
    const scheme = suites.Scheme.fromInt(s) orelse return null;
    for (suites.verify_schemes) |ok| {
        if (ok == scheme) return if (scheme.fits(std.meta.activeTag(key), v)) scheme else null;
    }
    return null;
}

/// Checks the Finished of the peer in TLS 1.3 against `base_secret`.
pub fn checkFinished13(c: *Conn, hs: *Handshake, body: []const u8, base_secret: []const u8) Error!void {
    var th: [suites.max_hash]u8 = undefined;
    var expect: [suites.max_hash]u8 = undefined;
    const want = suites.finishedVerify(hs.hash(), base_secret, hs.transcriptHash(&th), &expect);
    if (body.len != want.len) return c.fail(.decrypt_error, "the Finished message of the peer is wrong", .{});
    if (!std.crypto.timing_safe.eql([suites.max_hash]u8, padHash(body), padHash(want)))
        return c.fail(.decrypt_error, "the Finished message of the peer is wrong", .{});
}

fn padHash(s: []const u8) [suites.max_hash]u8 {
    var out: [suites.max_hash]u8 = @splat(0);
    @memcpy(out[0..s.len], s);
    return out;
}

/// The verify_data of a Finished of TLS 1.2.
pub fn finished12(hs: *const Handshake, client_side: bool, out: *[12]u8) void {
    var th: [suites.max_hash]u8 = undefined;
    const label = if (client_side) "client finished" else "server finished";
    suites.prf12(hs.hash(), &hs.master12, label, &.{hs.transcriptHash(&th)}, out);
}

pub fn checkFinished12(c: *Conn, hs: *Handshake, body: []const u8, client_side: bool) Error!void {
    var want: [12]u8 = undefined;
    finished12(hs, client_side, &want);
    if (body.len != 12) return c.fail(.decrypt_error, "the Finished message of the peer is wrong", .{});
    if (!std.crypto.timing_safe.eql([12]u8, body[0..12].*, want))
        return c.fail(.decrypt_error, "the Finished message of the peer is wrong", .{});
}

/// The master secret of TLS 1.2 from the premaster secret, with the
/// extended master secret of RFC 7627 when both ends agreed to it.
pub fn masterSecret12(hs: *Handshake, pms: []const u8) void {
    if (hs.ems) {
        var th: [suites.max_hash]u8 = undefined;
        suites.prf12(hs.hash(), pms, "extended master secret", &.{hs.transcriptHash(&th)}, &hs.master12);
    } else {
        suites.prf12(hs.hash(), pms, "master secret", &.{ &hs.client_random, &hs.server_random }, &hs.master12);
    }
}

/// The handshake secret of TLS 1.3 and the two handshake traffic secrets,
/// from the shared secret of the key exchange, over the transcript
/// through the ServerHello.
pub fn handshakeSecrets13(hs: *Handshake, shared: []const u8) void {
    const h = hs.hash();
    const n = suites.hashLen(h);
    const zeros: [suites.max_hash]u8 = @splat(0);
    var early: [suites.max_hash]u8 = undefined;
    _ = suites.hkdfExtract(h, "", zeros[0..n], &early);
    var eh: [suites.max_hash]u8 = undefined;
    var derived: [suites.max_hash]u8 = undefined;
    _ = suites.deriveSecret(h, early[0..n], "derived", suites.emptyHash(h, &eh), &derived);
    _ = suites.hkdfExtract(h, derived[0..n], shared, &hs.handshake_secret);
    var th: [suites.max_hash]u8 = undefined;
    const t = hs.transcriptHash(&th);
    _ = suites.deriveSecret(h, hs.handshake_secret[0..n], "c hs traffic", t, &hs.client_hs);
    _ = suites.deriveSecret(h, hs.handshake_secret[0..n], "s hs traffic", t, &hs.server_hs);
    _ = suites.deriveSecret(h, hs.handshake_secret[0..n], "derived", suites.emptyHash(h, &eh), &derived);
    _ = suites.hkdfExtract(h, derived[0..n], zeros[0..n], &hs.master);
    std.crypto.secureZero(u8, &early);
    std.crypto.secureZero(u8, &derived);
}

/// The application traffic secrets of TLS 1.3, over the transcript
/// through the server Finished, into the connection.
pub fn applicationSecrets13(c: *Conn, hs: *Handshake) struct { client: [suites.max_hash]u8, server: [suites.max_hash]u8 } {
    const h = hs.hash();
    const n = suites.hashLen(h);
    var th: [suites.max_hash]u8 = undefined;
    const t = hs.transcriptHash(&th);
    var cs: [suites.max_hash]u8 = undefined;
    var ss: [suites.max_hash]u8 = undefined;
    _ = suites.deriveSecret(h, hs.master[0..n], "c ap traffic", t, &cs);
    _ = suites.deriveSecret(h, hs.master[0..n], "s ap traffic", t, &ss);
    _ = c;
    return .{ .client = cs, .server = ss };
}
