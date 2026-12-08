//! The shim of the BoGo test suite of BoringSSL for the native TLS layer
//! of `src/tls`. The runner of BoringSSL starts this program once for each
//! test with flags that describe the connection, and the program connects
//! to the runner, sends its shim ID, and runs the handshake as client or
//! server. Afterwards it echoes each piece of data it reads with every
//! byte inverted, until the runner closes the connection.
//!
//! A flag that names a feature the native layer lacks ends the program
//! with exit code 89, which the runner reports as unimplemented. A failure
//! prints its reason and exits with code 1. `tools/bogo.sh` builds the
//! runner at a pinned commit of BoringSSL and runs the suite against this
//! shim with the settings of `tests/bogo/config.json`.

const std = @import("std");
const tls = @import("tls/root.zig");
const suites = tls.suites;

const unimplemented: u8 = 89;

const Options = struct {
    port: u16 = 0,
    shim_id: u64 = 0,
    ipv6: bool = false,
    server: bool = false,
    cert_file: ?[]const u8 = null,
    key_file: ?[]const u8 = null,
    trust_cert: ?[]const u8 = null,
    verify_peer: bool = false,
    verify_fail: bool = false,
    host_name: ?[]const u8 = null,
    min_version: ?u16 = null,
    max_version: ?u16 = null,
    no_tls13: bool = false,
    no_tls12: bool = false,
    curves: std.ArrayList(suites.Group) = .empty,
    advertise_alpn: ?[]const u8 = null,
    select_alpn: ?[]const u8 = null,
    decline_alpn: bool = false,
    reject_alpn: bool = false,
    expect_alpn: ?[]const u8 = null,
    expect_version: ?u16 = null,
    expect_cipher: ?u16 = null,
    expect_curve_id: ?u16 = null,
    expect_hrr: bool = false,
    expect_no_hrr: bool = false,
    expect_ems: bool = false,
    expect_peer_sigalg: ?u16 = null,
    expect_server_name: ?[]const u8 = null,
    expect_no_server_name: bool = false,
    shim_writes_first: bool = false,
    shim_initial_write: []const u8 = "hello",
    shim_shuts_down: bool = false,
    check_close_notify: bool = false,
    enable_grease: bool = false,
    key_update: bool = false,
    key_update_before_read: bool = false,
    implicit_handshake: bool = false,
    read_size: usize = 512,
};

const Exit = error{ Unimplemented, Failed };

fn fail(comptime fmt: []const u8, args: anytype) Exit {
    std.debug.print(fmt ++ "\n", args);
    return error.Failed;
}

fn parseInt(comptime T: type, s: []const u8) Exit!T {
    return std.fmt.parseInt(T, s, 10) catch fail("bad number '{s}'", .{s});
}

fn groupOf(id: u16) ?suites.Group {
    for (suites.groups) |g| if (@backingInt(g) == id) return g;
    return null;
}

/// The flags that change nothing here: features the native layer always
/// has or never offers, and settings of the shim of BoringSSL itself.
const ignored_bool = [_][]const u8{
    "-async",
    "-no-ticket",
    "-expect-no-session",
    "-no-tls11",
    "-no-tls1",
    "-forbid-renegotiation-after-handshake",
    "-partial-write",
};

fn parse(args: []const []const u8, o: *Options, gpa: std.mem.Allocator) Exit!void {
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        const has_value = i + 1 < args.len;
        const v = if (has_value) args[i + 1] else "";
        if (std.mem.eql(u8, a, "-port")) {
            o.port = try parseInt(u16, v);
        } else if (std.mem.eql(u8, a, "-shim-id")) {
            o.shim_id = try parseInt(u64, v);
        } else if (std.mem.eql(u8, a, "-ipv6")) {
            o.ipv6 = true;
            continue;
        } else if (std.mem.eql(u8, a, "-server")) {
            o.server = true;
            continue;
        } else if (std.mem.eql(u8, a, "-cert-file")) {
            o.cert_file = v;
        } else if (std.mem.eql(u8, a, "-key-file")) {
            o.key_file = v;
        } else if (std.mem.eql(u8, a, "-trust-cert")) {
            o.trust_cert = v;
        } else if (std.mem.eql(u8, a, "-verify-peer")) {
            o.verify_peer = true;
            continue;
        } else if (std.mem.eql(u8, a, "-verify-fail")) {
            o.verify_fail = true;
            continue;
        } else if (std.mem.eql(u8, a, "-host-name")) {
            o.host_name = v;
        } else if (std.mem.eql(u8, a, "-min-version")) {
            o.min_version = try parseInt(u16, v);
        } else if (std.mem.eql(u8, a, "-max-version")) {
            o.max_version = try parseInt(u16, v);
        } else if (std.mem.eql(u8, a, "-no-tls13")) {
            o.no_tls13 = true;
            continue;
        } else if (std.mem.eql(u8, a, "-no-tls12")) {
            o.no_tls12 = true;
            continue;
        } else if (std.mem.eql(u8, a, "-curves")) {
            const g = groupOf(try parseInt(u16, v)) orelse return error.Unimplemented;
            o.curves.append(gpa, g) catch return error.Failed;
        } else if (std.mem.eql(u8, a, "-advertise-alpn")) {
            o.advertise_alpn = v;
        } else if (std.mem.eql(u8, a, "-select-alpn")) {
            o.select_alpn = v;
        } else if (std.mem.eql(u8, a, "-decline-alpn")) {
            o.decline_alpn = true;
            continue;
        } else if (std.mem.eql(u8, a, "-reject-alpn")) {
            o.reject_alpn = true;
            continue;
        } else if (std.mem.eql(u8, a, "-expect-alpn")) {
            o.expect_alpn = v;
        } else if (std.mem.eql(u8, a, "-expect-version")) {
            o.expect_version = try parseInt(u16, v);
        } else if (std.mem.eql(u8, a, "-expect-cipher")) {
            o.expect_cipher = try parseInt(u16, v);
        } else if (std.mem.eql(u8, a, "-expect-curve-id")) {
            o.expect_curve_id = try parseInt(u16, v);
        } else if (std.mem.eql(u8, a, "-expect-hrr")) {
            o.expect_hrr = true;
            continue;
        } else if (std.mem.eql(u8, a, "-expect-no-hrr")) {
            o.expect_no_hrr = true;
            continue;
        } else if (std.mem.eql(u8, a, "-expect-extended-master-secret")) {
            o.expect_ems = true;
            continue;
        } else if (std.mem.eql(u8, a, "-expect-peer-signature-algorithm")) {
            o.expect_peer_sigalg = try parseInt(u16, v);
        } else if (std.mem.eql(u8, a, "-expect-server-name")) {
            o.expect_server_name = v;
        } else if (std.mem.eql(u8, a, "-expect-no-server-name")) {
            o.expect_no_server_name = true;
            continue;
        } else if (std.mem.eql(u8, a, "-shim-writes-first")) {
            o.shim_writes_first = true;
            continue;
        } else if (std.mem.eql(u8, a, "-shim-initial-write")) {
            o.shim_initial_write = v;
        } else if (std.mem.eql(u8, a, "-shim-shuts-down")) {
            o.shim_shuts_down = true;
            continue;
        } else if (std.mem.eql(u8, a, "-check-close-notify")) {
            o.check_close_notify = true;
            continue;
        } else if (std.mem.eql(u8, a, "-enable-grease")) {
            o.enable_grease = true;
            continue;
        } else if (std.mem.eql(u8, a, "-key-update")) {
            o.key_update = true;
            continue;
        } else if (std.mem.eql(u8, a, "-key-update-before-read")) {
            o.key_update_before_read = true;
            continue;
        } else if (std.mem.eql(u8, a, "-implicit-handshake")) {
            o.implicit_handshake = true;
            continue;
        } else if (std.mem.eql(u8, a, "-read-size")) {
            o.read_size = try parseInt(usize, v);
            if (o.read_size == 0) return fail("bad read size", .{});
        } else if (std.mem.eql(u8, a, "-resume-count")) {
            if (try parseInt(u32, v) != 0) return error.Unimplemented;
        } else {
            for (ignored_bool) |name| {
                if (std.mem.eql(u8, a, name)) break;
            } else {
                std.debug.print("unimplemented flag: {s}\n", .{a});
                return error.Unimplemented;
            }
            continue;
        }
        // Every flag that reaches here takes a value.
        if (!has_value) return fail("flag {s} needs a value", .{a});
        i += 1;
    }
}

/// The protocols of a list in the wire format of ALPN, each after its
/// length in one byte.
fn alpnList(wire_list: []const u8, out: *[16][]const u8) Exit![]const []const u8 {
    var n: usize = 0;
    var rest = wire_list;
    while (rest.len > 0) {
        const len = rest[0];
        if (len == 0 or rest.len < 1 + len or n == out.len) return fail("bad ALPN list", .{});
        out[n] = rest[1..][0..len];
        n += 1;
        rest = rest[1 + len ..];
    }
    return out[0..n];
}

// ---------------------------------------------------------------------
// The socket

const Socket = struct {
    fd: std.c.fd_t,

    fn connect(o: *const Options) Exit!Socket {
        const family: c_uint = if (o.ipv6) std.c.AF.INET6 else std.c.AF.INET;
        const fd = std.c.socket(family, std.c.SOCK.STREAM, 0);
        if (fd < 0) return fail("socket failed", .{});
        const rc = if (o.ipv6) blk: {
            var addr: std.c.sockaddr.in6 = .{ .port = std.mem.nativeToBig(u16, o.port), .flowinfo = 0, .addr = @splat(0), .scope_id = 0 };
            addr.addr[15] = 1;
            break :blk std.c.connect(fd, @ptrCast(&addr), @sizeOf(std.c.sockaddr.in6));
        } else blk: {
            const addr: std.c.sockaddr.in = .{ .port = std.mem.nativeToBig(u16, o.port), .addr = std.mem.nativeToBig(u32, 0x7f000001) };
            break :blk std.c.connect(fd, @ptrCast(&addr), @sizeOf(std.c.sockaddr.in));
        };
        if (rc != 0) return fail("connect failed", .{});
        const one: c_int = 1;
        _ = std.c.setsockopt(fd, std.c.IPPROTO.TCP, std.c.TCP.NODELAY, std.mem.asBytes(&one), @sizeOf(c_int));
        return .{ .fd = fd };
    }

    /// Closes the socket after the peer has read what the shim sent. A
    /// close with unread bytes in the receive buffer sends a reset, which
    /// can reach the runner before the last alert of the shim, so the shim
    /// ends its side of the stream first and reads until the runner closes
    /// or a second passes.
    fn close(s: Socket) void {
        _ = std.c.shutdown(s.fd, std.c.SHUT.WR);
        var fds = [1]std.c.pollfd{.{ .fd = s.fd, .events = std.c.POLL.IN, .revents = 0 }};
        var buf: [4096]u8 = undefined;
        while (std.c.poll(&fds, 1, 1000) > 0) {
            if (std.c.recv(s.fd, &buf, buf.len, 0) <= 0) break;
        }
        _ = std.c.close(s.fd);
    }

    fn writeAll(s: Socket, data: []const u8) Exit!void {
        var rest = data;
        while (rest.len > 0) {
            const n = std.c.send(s.fd, rest.ptr, rest.len, 0);
            if (n <= 0) return fail("send failed", .{});
            rest = rest[@intCast(n)..];
        }
    }

    fn send(ctx: ?*anyopaque, data: []const u8) tls.IoResult {
        const s: *Socket = @ptrCast(@alignCast(ctx.?));
        const n = std.c.send(s.fd, data.ptr, data.len, 0);
        if (n < 0) return .fail;
        return .{ .n = @intCast(n) };
    }

    fn recv(ctx: ?*anyopaque, buf: []u8) tls.IoResult {
        const s: *Socket = @ptrCast(@alignCast(ctx.?));
        const n = std.c.recv(s.fd, buf.ptr, buf.len, 0);
        if (n < 0) return .fail;
        if (n == 0) return .eof;
        return .{ .n = @intCast(n) };
    }

    fn transport(s: *Socket) tls.Transport {
        return .{ .ctx = s, .send = send, .recv = recv };
    }
};

// ---------------------------------------------------------------------
// The test

fn readFile(io: std.Io, gpa: std.mem.Allocator, path: []const u8) Exit![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(1 << 20)) catch fail("cannot read {s}", .{path});
}

fn check(ok: bool, comptime fmt: []const u8, args: anytype) Exit!void {
    if (!ok) return fail(fmt, args);
}

fn connFailed(c: *tls.Conn, e: tls.Error) Exit {
    if (c.failureText().len > 0) return fail("{s}", .{c.failureText()});
    return fail("{s}", .{@errorName(e)});
}

fn run(io: std.Io, gpa: std.mem.Allocator, o: *Options) Exit!void {
    const cfg = tls.Config.create(gpa, io, o.server) catch return error.Failed;
    defer cfg.release();
    cfg.verify = false;
    // BoringSSL sends GREASE only when asked, and its tests count the
    // values a ClientHello holds.
    cfg.grease = o.enable_grease;

    // Versions.
    var lo: u16 = o.min_version orelse 0x0303;
    var hi: u16 = o.max_version orelse 0x0304;
    if (o.no_tls13) hi = @min(hi, 0x0303);
    if (o.no_tls12) lo = @max(lo, 0x0304);
    if (hi < 0x0303) return error.Unimplemented;
    lo = @max(lo, 0x0303);
    if (hi > 0x0304) hi = 0x0304;
    if (lo > hi) return error.Unimplemented;
    cfg.min_version = if (lo == 0x0304) .tls13 else .tls12;
    cfg.max_version = if (hi == 0x0304) .tls13 else .tls12;
    if (o.curves.items.len > 0) cfg.groups = o.curves.items;

    // The identity of this end.
    if (o.cert_file != null and o.key_file != null) {
        const cert = try readFile(io, gpa, o.cert_file.?);
        defer gpa.free(cert);
        const key = try readFile(io, gpa, o.key_file.?);
        defer gpa.free(key);
        cfg.addIdentity(cert, key, null) catch |e| switch (e) {
            error.BadKey, error.BadCertificate => return error.Unimplemented,
            else => return fail("cannot load the identity: {s}", .{@errorName(e)}),
        };
    } else if (o.server) {
        return fail("a server needs -cert-file and -key-file", .{});
    }

    // Verification of the peer.
    if (o.verify_peer or o.verify_fail) {
        if (o.server) return error.Unimplemented;
        cfg.verify = true;
        const store = gpa.create(tls.x509.Store) catch return error.Failed;
        store.* = tls.x509.Store.init(gpa);
        if (!o.verify_fail) if (o.trust_cert) |path| {
            const pem = try readFile(io, gpa, path);
            defer gpa.free(pem);
            _ = tls.config.addPemToStore(store, pem) catch return fail("bad -trust-cert", .{});
        };
        cfg.setCa(store, true);
    }

    // ALPN.
    var names: [16][]const u8 = undefined;
    if (o.server) {
        if (o.reject_alpn) {
            cfg.setAlpn(&.{"lus-bogo-no-protocol"}) catch return error.Failed;
        } else if (o.select_alpn) |p| {
            if (p.len == 0) return error.Unimplemented;
            cfg.setAlpn(&.{p}) catch return error.Failed;
        }
    } else if (o.advertise_alpn) |l| {
        cfg.setAlpn(try alpnList(l, &names)) catch return error.Failed;
    }

    var sock = try Socket.connect(o);
    defer sock.close();
    var id: [8]u8 = undefined;
    std.mem.writeInt(u64, &id, o.shim_id, .little);
    try sock.writeAll(&id);

    // A client checks the name only when it verifies, so without
    // verification the name goes out in SNI alone.
    const c = tls.Conn.create(gpa, cfg, o.host_name, sock.transport()) catch return error.Failed;
    defer c.destroy();
    if (!o.implicit_handshake) {
        c.handshake() catch |e| return connFailed(c, e);
        try checkResults(c, o);
    }

    if (o.shim_writes_first) _ = c.write(o.shim_initial_write) catch |e| return connFailed(c, e);
    if (o.implicit_handshake and o.shim_writes_first) try checkResults(c, o);

    if (o.shim_shuts_down) {
        c.closeNotify() catch |e| return connFailed(c, e);
        if (o.check_close_notify) {
            var buf: [256]u8 = undefined;
            while (true) {
                const n = c.read(&buf) catch |e| switch (e) {
                    error.Closed => break,
                    else => return connFailed(c, e),
                };
                if (n > 0) return fail("the peer sent application data after the close_notify of the shim", .{});
            }
        }
        return;
    }

    const buf = gpa.alloc(u8, o.read_size) catch return error.Failed;
    defer gpa.free(buf);
    var checked = !o.implicit_handshake or o.shim_writes_first;
    while (true) {
        if (o.key_update_before_read and c.version == .tls13) c.sendKeyUpdate(false) catch |e| return connFailed(c, e);
        const n = c.read(buf) catch |e| switch (e) {
            error.Closed => break,
            error.Eof => {
                if (o.check_close_notify) return fail("the peer closed the connection without close_notify", .{});
                break;
            },
            else => return connFailed(c, e),
        };
        if (!checked) {
            try checkResults(c, o);
            checked = true;
        }
        if (o.key_update and c.version == .tls13) c.sendKeyUpdate(false) catch |e| return connFailed(c, e);
        for (buf[0..n]) |*b| b.* ^= 0xff;
        _ = c.write(buf[0..n]) catch |e| return connFailed(c, e);
    }
    c.closeNotify() catch {};
}

fn checkResults(c: *tls.Conn, o: *const Options) Exit!void {
    const version: u16 = if (c.version.? == .tls13) 0x0304 else 0x0303;
    if (o.expect_version) |v| try check(v == version, "version {x}, expected {x}", .{ version, v });
    if (o.expect_cipher) |v| try check(v == @backingInt(c.suite.?), "cipher {x}, expected {x}", .{ @backingInt(c.suite.?), v });
    if (o.expect_curve_id) |v| {
        const got: u16 = if (c.group) |g| @backingInt(g) else 0;
        try check(v == got, "group {d}, expected {d}", .{ got, v });
    }
    if (o.expect_hrr) try check(c.retried, "no HelloRetryRequest, expected one", .{});
    if (o.expect_no_hrr) try check(!c.retried, "a HelloRetryRequest, expected none", .{});
    if (o.expect_ems) try check(c.ems or version == 0x0304, "no extended master secret", .{});
    if (o.expect_peer_sigalg) |v| try check(c.peer_scheme == v, "peer signature scheme {?x}, expected {x}", .{ c.peer_scheme, v });
    if (o.expect_alpn) |v| {
        const got = c.alpn orelse "";
        try check(std.mem.eql(u8, got, v), "ALPN '{s}', expected '{s}'", .{ got, v });
    }
    if (o.expect_server_name) |v| {
        const got = c.servername orelse "";
        try check(std.mem.eql(u8, got, v), "server name '{s}', expected '{s}'", .{ got, v });
    }
    if (o.expect_no_server_name) try check(c.servername == null, "a server name, expected none", .{});
}

pub fn main(init: std.process.Init) u8 {
    const gpa = init.gpa;
    var list: std.ArrayList([]const u8) = .empty;
    defer list.deinit(gpa);
    var it = init.minimal.args.iterateAllocator(gpa) catch return 1;
    defer it.deinit();
    while (it.next()) |a| list.append(gpa, a) catch return 1;
    const args = list.items;
    for (args) |a| if (std.mem.eql(u8, a, "-is-handshaker-supported")) {
        std.Io.File.stdout().writeStreamingAll(init.io, "No\n") catch return 1;
        return 0;
    };
    var o: Options = .{};
    defer o.curves.deinit(gpa);
    parse(args, &o, gpa) catch |e| return if (e == error.Unimplemented) unimplemented else 1;
    run(init.io, gpa, &o) catch |e| return if (e == error.Unimplemented) unimplemented else 1;
    return 0;
}
