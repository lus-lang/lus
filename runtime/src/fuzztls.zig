//! Fuzz targets for the native TLS layer of `src/tls`. The fuzz targets
//! feed bytes to a client that waits for the flight of a server, to a
//! server that waits for the hello of a client, to a connection after its
//! handshake, and to the parsers of certificates and keys. Their seeds are
//! the bytes of a real handshake, recorded when the target starts.

const std = @import("std");
const tls = @import("tls/root.zig");
const x509 = tls.x509;

const Smith = std.testing.Smith;
const gpa = std.testing.allocator;
const io = std.testing.io;

fn newConfig(server: bool) !*tls.Config {
    const cfg = try tls.Config.create(gpa, io, server);
    cfg.verify = false;
    return cfg;
}

const Identity = struct {
    var id: ?tls.TestIdentity = null;

    fn get() !*const tls.TestIdentity {
        if (id == null) id = try tls.TestIdentity.selfSigned(std.heap.page_allocator, .p256, "localhost", tls.suites.Rng.fromIo(&io));
        return &id.?;
    }
};

fn serverConfig() !*tls.Config {
    const cfg = try newConfig(true);
    errdefer cfg.release();
    const id = try Identity.get();
    try cfg.addIdentity(id.cert.items, id.key.items, null);
    return cfg;
}

test "a client and a server finish a handshake and exchange data" {
    const ccfg = try newConfig(false);
    defer ccfg.release();
    const scfg = try serverConfig();
    defer scfg.release();
    var p: tls.Pair = undefined;
    try p.init(gpa, ccfg, scfg, "localhost");
    defer p.deinit();
    try p.handshake();
    try std.testing.expectEqual(4, try p.client.write("ping"));
    var buf: [64]u8 = undefined;
    const n = try p.server.read(&buf);
    try std.testing.expectEqualStrings("ping", buf[0..n]);
}

/// The flights of one real handshake, for seeds. The seeds live as long as
/// the process, since every target reads them.
const seeds = struct {
    var client: std.ArrayList(u8) = .empty;
    var server: std.ArrayList(u8) = .empty;
    var recorded = false;

    fn get() ![2][]const u8 {
        if (!recorded) {
            const ccfg = try newConfig(false);
            defer ccfg.release();
            const scfg = try serverConfig();
            defer scfg.release();
            var p: tls.Pair = undefined;
            try p.init(gpa, ccfg, scfg, "localhost");
            defer p.deinit();
            try p.handshake();
            try client.appendSlice(std.heap.page_allocator, p.c2s.data.items);
            try server.appendSlice(std.heap.page_allocator, p.s2c.data.items);
            recorded = true;
        }
        return .{ client.items, server.items };
    }
};

/// Runs the handshake of a connection under `cfg` over `input`, which ends
/// the stream once it runs out, until it finishes or fails, then reads
/// what follows.
fn drive(cfg: *tls.Config, servername: ?[]const u8, input: []const u8) !void {
    var in: tls.Pipe = .{ .closed = true };
    defer in.data.deinit(gpa);
    try in.data.appendSlice(gpa, input);
    var out: tls.Pipe = .{};
    defer out.data.deinit(gpa);
    var end: tls.MemoryEnd = .{ .gpa = gpa, .in = &in, .out = &out };
    const c = try tls.Conn.create(gpa, cfg, servername, end.transport());
    defer c.destroy();
    var rounds: usize = 0;
    while (rounds < 64) : (rounds += 1) {
        c.handshake() catch |e| switch (e) {
            error.WantRead, error.WantWrite => continue,
            else => break,
        };
        break;
    }
    var buf: [256]u8 = undefined;
    rounds = 0;
    while (rounds < 64) : (rounds += 1) {
        _ = c.read(&buf) catch break;
    }
}

fn sliceInput(smith: *Smith, buf: []u8) []u8 {
    const n = smith.slice(buf);
    return buf[0..n];
}

test "fuzz: a client parses any flight of a server" {
    const s = try seeds.get();
    try std.testing.fuzz({}, struct {
        fn one(_: void, smith: *Smith) anyerror!void {
            var buf: [8192]u8 = undefined;
            const cfg = try newConfig(false);
            defer cfg.release();
            try drive(cfg, "localhost", sliceInput(smith, &buf));
        }
    }.one, .{ .corpus = &.{ s[1], s[1][0..@min(s[1].len, 128)] } });
}

test "fuzz: a server parses any hello of a client" {
    const s = try seeds.get();
    try std.testing.fuzz({}, struct {
        fn one(_: void, smith: *Smith) anyerror!void {
            var buf: [8192]u8 = undefined;
            const cfg = try serverConfig();
            defer cfg.release();
            try drive(cfg, null, sliceInput(smith, &buf));
        }
    }.one, .{ .corpus = &.{ s[0], s[0][0..@min(s[0].len, 64)] } });
}

test "fuzz: a connection parses any record after its handshake" {
    try std.testing.fuzz({}, struct {
        fn one(_: void, smith: *Smith) anyerror!void {
            const ccfg = try newConfig(false);
            defer ccfg.release();
            const scfg = try serverConfig();
            defer scfg.release();
            var p: tls.Pair = undefined;
            try p.init(gpa, ccfg, scfg, "localhost");
            defer p.deinit();
            try p.handshake();
            // The server writes real records, and the fuzzer changes their
            // bytes before the client reads them.
            const before = p.s2c.data.items.len;
            _ = try p.server.write("first record of data");
            _ = try p.server.write("second");
            const records = p.s2c.data.items[before..];
            const edits = smith.valueRangeAtMost(u8, 0, 8);
            for (0..edits) |_| {
                if (records.len == 0) break;
                records[smith.index(records.len)] = smith.value(u8);
            }
            if (smith.value(bool)) p.s2c.data.shrinkRetainingCapacity(before + smith.index(records.len + 1));
            p.s2c.closed = true;
            var buf: [256]u8 = undefined;
            var rounds: usize = 0;
            while (rounds < 16) : (rounds += 1) {
                _ = p.client.read(&buf) catch break;
            }
        }
    }.one, .{});
}

/// Parses `bytes` as PEM certificates, a DER certificate, and a private
/// key. Each parse may fail.
fn parseAll(bytes: []const u8) !void {
    var store = x509.Store.init(gpa);
    defer store.deinit();
    _ = tls.config.addPemToStore(&store, bytes) catch {};
    _ = x509.parse(bytes) catch {};
    if (tls.pem.privateKeyDer(gpa, bytes, null)) |der| gpa.free(der) else |_| {}
    if (tls.pem.privateKeyDer(gpa, bytes, "lus-test")) |der| gpa.free(der) else |_| {}
    const cfg = try newConfig(true);
    defer cfg.release();
    const half = bytes.len / 2;
    cfg.addIdentity(bytes[0..half], bytes[half..], null) catch {};
}

test "fuzz: certificates and keys parse or fail" {
    const id = try Identity.get();
    try std.testing.fuzz({}, struct {
        fn one(_: void, smith: *Smith) anyerror!void {
            var buf: [8192]u8 = undefined;
            try parseAll(sliceInput(smith, &buf));
        }
    }.one, .{ .corpus = &.{ id.cert.items, id.key.items } });
}
