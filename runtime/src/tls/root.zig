//! The native TLS layer of Lus: TLS 1.3 and 1.2, client and server, with
//! X.509 path validation, modeled on BoringSSL. `conn.zig` holds the
//! record layer and the connection, `client.zig` and `server.zig` the
//! state machines of the handshake, `suites.zig` the cryptography,
//! `x509.zig` the certificates, and `config.zig` the shared settings.
//!
//! The tests here run whole handshakes between two connections in memory,
//! across every version, cipher suite, group, and key type, through
//! transports that deliver one byte at a time, and against damaged
//! records and messages.

const std = @import("std");
pub const conn = @import("conn.zig");
pub const config = @import("config.zig");
pub const suites = @import("suites.zig");
pub const x509 = @import("x509.zig");
pub const pem = @import("pem.zig");
pub const wire = @import("wire.zig");
pub const testcert = @import("testcert.zig");
const cryptokey = @import("../lib/cryptokey.zig");

pub const Conn = conn.Conn;
pub const Config = config.Config;
pub const Transport = conn.Transport;
pub const IoResult = conn.IoResult;
pub const Error = conn.Error;

// ---------------------------------------------------------------------
// Connections in memory

/// One direction of a connection in memory.
pub const Pipe = struct {
    data: std.ArrayList(u8) = .empty,
    pos: usize = 0,
    closed: bool = false,
};

/// An end of a connection in memory: it writes to `out` and reads from
/// `in`. `chunk` limits each read and write, so a test can deliver one
/// byte at a time.
pub const MemoryEnd = struct {
    gpa: std.mem.Allocator,
    in: *Pipe,
    out: *Pipe,
    chunk: usize = std.math.maxInt(usize),
    /// Called on each read with the bytes read, which it may damage.
    tamper: ?*const fn (ctx: ?*anyopaque, bytes: []u8) void = null,
    tamper_ctx: ?*anyopaque = null,

    fn send(ctx: ?*anyopaque, data: []const u8) IoResult {
        const m: *MemoryEnd = @ptrCast(@alignCast(ctx.?));
        const n = @min(data.len, m.chunk);
        m.out.data.appendSlice(m.gpa, data[0..n]) catch return .fail;
        return .{ .n = n };
    }

    fn recv(ctx: ?*anyopaque, buf: []u8) IoResult {
        const m: *MemoryEnd = @ptrCast(@alignCast(ctx.?));
        const rest = m.in.data.items.len - m.in.pos;
        if (rest == 0) return if (m.in.closed) .eof else .again;
        const n = @min(@min(buf.len, rest), m.chunk);
        @memcpy(buf[0..n], m.in.data.items[m.in.pos..][0..n]);
        m.in.pos += n;
        if (m.tamper) |t| t(m.tamper_ctx, buf[0..n]);
        return .{ .n = n };
    }

    pub fn transport(m: *MemoryEnd) Transport {
        return .{ .ctx = m, .send = send, .recv = recv };
    }
};

/// A client and a server joined in memory.
pub const Pair = struct {
    gpa: std.mem.Allocator,
    c2s: Pipe = .{},
    s2c: Pipe = .{},
    cend: MemoryEnd = undefined,
    send: MemoryEnd = undefined,
    client: *Conn = undefined,
    server: *Conn = undefined,

    pub fn init(p: *Pair, gpa: std.mem.Allocator, ccfg: *Config, scfg: *Config, servername: ?[]const u8) !void {
        p.* = .{ .gpa = gpa };
        p.cend = .{ .gpa = gpa, .in = &p.s2c, .out = &p.c2s };
        p.send = .{ .gpa = gpa, .in = &p.c2s, .out = &p.s2c };
        p.client = try Conn.create(gpa, ccfg, servername, p.cend.transport());
        p.server = try Conn.create(gpa, scfg, null, p.send.transport());
    }

    pub fn deinit(p: *Pair) void {
        p.client.destroy();
        p.server.destroy();
        p.c2s.data.deinit(p.gpa);
        p.s2c.data.deinit(p.gpa);
    }

    /// Runs both handshakes until both finish or one fails.
    pub fn handshake(p: *Pair) Error!void {
        var rounds: usize = 0;
        while (!p.client.handshakeDone() or !p.server.handshakeDone()) : (rounds += 1) {
            if (rounds > 100_000) return error.Protocol;
            const cr = p.client.handshake();
            const sr = p.server.handshake();
            settle(cr) catch |e| {
                p.drain();
                return e;
            };
            settle(sr) catch |e| {
                p.drain();
                return e;
            };
        }
    }

    /// Runs one more step on each side after a failure, so the side that
    /// did not fail reads the alert the other sent.
    pub fn drain(p: *Pair) void {
        _ = p.client.handshake() catch {};
        _ = p.server.handshake() catch {};
    }

    fn settle(r: Error!void) Error!void {
        r catch |e| switch (e) {
            error.WantRead, error.WantWrite => {},
            else => return e,
        };
    }
};

// ---------------------------------------------------------------------
// Test identities

pub const TestIdentity = struct {
    cert: std.ArrayList(u8) = .empty,
    key: std.ArrayList(u8) = .empty,
    gpa: std.mem.Allocator,

    pub fn deinit(id: *TestIdentity) void {
        id.cert.deinit(id.gpa);
        id.key.deinit(id.gpa);
    }

    /// A key of `kind` and a certificate for `cn` that it signs itself,
    /// valid from 2020 to 2099, as PEM text.
    pub fn selfSigned(gpa: std.mem.Allocator, kind: cryptokey.Kind, cn: []const u8, rng: suites.Rng) !TestIdentity {
        var seed: [48]u8 = undefined;
        rng.bytes(&seed);
        const key = switch (kind) {
            .ed25519 => try cryptokey.edPrivate(seed[0..32], null),
            .p256, .p384 => try cryptokey.ecGenerate(kind, &seed),
            else => return error.UnsupportedKey,
        };
        return fromKey(gpa, &key, cn, &.{cn});
    }

    pub fn fromKey(gpa: std.mem.Allocator, key: *const cryptokey.Key, cn: []const u8, dns: []const []const u8) !TestIdentity {
        var id: TestIdentity = .{ .gpa = gpa };
        errdefer id.deinit();
        const der = try testcert.issue(gpa, key, key, cn, .{ .cn = cn, .dns = dns });
        defer gpa.free(der);
        try testcert.appendPem(gpa, &id.cert, "CERTIFICATE", der);
        var kd: std.ArrayList(u8) = .empty;
        defer kd.deinit(gpa);
        try cryptokey.toDer(key, gpa, &kd);
        try testcert.appendPem(gpa, &id.key, "PRIVATE KEY", kd.items);
        return id;
    }
};

test {
    _ = wire;
    _ = x509;
    _ = pem;
    _ = suites;
    _ = @import("tests.zig");
    _ = @import("rfc8448.zig");
}
