//! TLS over the sockets of the `network` library, for `network.tls`,
//! HTTPS in `network.fetch`, and `network.serve` with TLS. The protocol is
//! the native TLS layer of `src/tls`.
//!
//! A TLS socket is an ordinary socket whose `tls` field holds a
//! connection. The connection moves bytes through two callbacks that read
//! and write the socket without waiting. When the socket is not ready, the
//! callback says so, the connection returns from the call with an error
//! that asks for reading or writing, and the operation of the socket waits
//! through the scheduler for that direction, like the operations of a
//! plain socket. A native that runs again after a wait calls the
//! connection again, which continues where it stopped, so the handshake, a
//! receive, and a send are suspension points.
//!
//! The certificates of the system load once per process, the first time a
//! connection verifies a server without a certificate authority of its
//! own, and every connection shares them.

const std = @import("std");
const builtin = @import("builtin");
const value = @import("../vm/value.zig");
const object = @import("../vm/object.zig");
const state = @import("../vm/state.zig");
const table = @import("../vm/table.zig");
const sched = @import("../vm/sched.zig");
const aux = @import("auxlib.zig");
const net = @import("network.zig");
const faultio = @import("../vm/faultio.zig");
const native = @import("../tls/root.zig");
const x509 = native.x509;
const Value = value.Value;
const Thread = state.Thread;
const Error = state.Error;
const Table = object.Table;

pub const Config = native.Config;
pub const Conn = native.Conn;

/// The most plain text that one call hands the connection, which splits it
/// into records.
const max_write = 4 * native.conn.max_plain;

// ---------------------------------------------------------------------
// The process

var system_lock: std.atomic.Mutex = .unlocked;
var system_store: ?*x509.Store = null;

fn spinLock(m: *std.atomic.Mutex) void {
    while (!m.tryLock()) std.atomic.spinLoopHint();
}

/// The certificates of the system on FreeBSD. The bundle of the
/// ca_root_nss package is at /etc/ssl/cert.pem or under /usr/local. The
/// base system keeps its trusted certificates in /etc/ssl/certs, which
/// certctl fills. The first bundle found is read, or else the directory.
fn rescanFreebsd(cb: *std.crypto.Certificate.Bundle, gpa: std.mem.Allocator, io: std.Io, now: std.Io.Timestamp) !void {
    const files = [_][]const u8{ "/etc/ssl/cert.pem", "/usr/local/etc/ssl/cert.pem", "/usr/local/share/certs/ca-root-nss.crt" };
    cb.bytes.clearRetainingCapacity();
    cb.map.clearRetainingCapacity();
    for (files) |path| {
        if (cb.addCertsFromFilePathAbsolute(gpa, io, now, path)) |_| return else |err| switch (err) {
            error.FileNotFound => continue,
            else => |e| return e,
        }
    }
    try cb.addCertsFromDirPathAbsolute(gpa, io, now, "/etc/ssl/certs");
}

/// The certificates of the system, loaded on first use and kept for the
/// life of the process.
fn systemStore(l: *Thread) Error!*x509.Store {
    spinLock(&system_lock);
    defer system_lock.unlock();
    if (system_store) |st| return st;
    const gpa = std.heap.smp_allocator;
    var bundle: std.crypto.Certificate.Bundle = .empty;
    defer bundle.deinit(gpa);
    const io = l.g.io;
    const scan = if (builtin.os.tag == .freebsd) rescanFreebsd else std.crypto.Certificate.Bundle.rescan;
    scan(&bundle, gpa, io, std.Io.Clock.real.now(io)) catch |e|
        return l.raiseFmt("cannot load the certificates of the system: {s}", .{@errorName(e)});
    const store = gpa.create(x509.Store) catch return l.raiseMem();
    store.* = x509.Store.init(gpa);
    const bytes = bundle.bytes.items;
    var it = bundle.map.valueIterator();
    while (it.next()) |start| {
        const elem = std.crypto.Certificate.der.Element.parse(bytes, start.*) catch continue;
        // A certificate that the verifier cannot read is left out.
        store.addDer(bytes[start.*..elem.slice.end]) catch |e| switch (e) {
            error.OutOfMemory => return l.raiseMem(),
            else => {},
        };
    }
    system_store = store;
    return store;
}

// ---------------------------------------------------------------------
// Errors

/// The text of the last TLS failure of this thread, which `errText` of
/// the network library reports for `error.TlsFailure`.
threadlocal var last_buf: [320]u8 = undefined;
threadlocal var last_len: usize = 0;
/// The `code` of the last TLS failure: "certificate" for a certificate
/// that did not verify, "tls" for anything else.
threadlocal var last_cert = false;

pub fn lastCode() []const u8 {
    return if (last_cert) "certificate" else "tls";
}

pub fn lastMessage() []const u8 {
    return if (last_len == 0) "TLS failure" else last_buf[0..last_len];
}

fn setMessage(comptime fmt: []const u8, args: anytype) void {
    last_cert = false;
    const s = std.fmt.bufPrint(&last_buf, fmt, args) catch &last_buf;
    last_len = s.len;
}

// ---------------------------------------------------------------------
// Connections

/// The TLS state of a socket.
pub const Tls = struct {
    conn: *Conn,
    /// The socket and the thread that the callbacks of the running call
    /// read and write through.
    sock: *net.Socket,
    thread: *Thread,
    /// The direction that the last call that could not finish waits for.
    want: sched.Dir = .read,
    /// The failure of the socket that ended the last call.
    io_err: ?anyerror = null,
    handshaken: bool = false,
    /// The name that a client checks the certificate of the server
    /// against, for its error messages.
    servername: [256]u8 = undefined,
    servername_len: usize = 0,
};

fn sendCb(ctx: ?*anyopaque, data: []const u8) native.IoResult {
    const t: *Tls = @ptrCast(@alignCast(ctx.?));
    switch (net.rawSend(t.thread, t.sock, data)) {
        .n => |got| return .{ .n = got },
        .again => {
            t.want = .write;
            return .again;
        },
        .fail => |e| {
            t.io_err = e;
            return .fail;
        },
    }
}

fn recvCb(ctx: ?*anyopaque, buf: []u8) native.IoResult {
    const t: *Tls = @ptrCast(@alignCast(ctx.?));
    switch (net.rawRecv(t.thread, t.sock, buf)) {
        .n => |got| {
            if (got == 0) return .eof;
            // The fault build damages one chunk of the record layer.
            if (faultio.netStep(&.{.tls_receive}) != null) buf[got / 2] ^= 0x10;
            return .{ .n = got };
        },
        .again => {
            t.want = .read;
            return .again;
        },
        .fail => |e| {
            t.io_err = e;
            return .fail;
        },
    }
}

fn transport(t: *Tls) native.Transport {
    return .{ .ctx = t, .send = sendCb, .recv = recvCb };
}

/// Points the callbacks of the connection of `s` at `l` and `s` for the
/// call that follows.
fn bind(l: *Thread, s: *net.Socket) *Tls {
    const t = s.tls.?;
    t.thread = l;
    t.sock = s;
    t.io_err = null;
    return t;
}

/// Starts TLS on `s` under `cfg`, which the connection keeps alive. A
/// client sends `servername` in SNI and checks the certificate against it.
pub fn attach(l: *Thread, s: *net.Socket, cfg: *Config, servername: ?[]const u8) Error!void {
    const gpa = l.g.gpa;
    const t = gpa.create(Tls) catch return l.raiseMem();
    t.* = .{ .conn = undefined, .sock = s, .thread = l };
    if (servername) |n| {
        if (n.len > 255 or std.mem.indexOfScalar(u8, n, 0) != null) {
            gpa.destroy(t);
            return l.raiseFmt("invalid server name", .{});
        }
        @memcpy(t.servername[0..n.len], n);
        t.servername_len = n.len;
    }
    t.conn = Conn.create(gpa, cfg, servername, transport(t)) catch {
        gpa.destroy(t);
        return l.raiseMem();
    };
    s.tls = t;
}

/// Frees the TLS state of `s`, after one attempt to tell the peer that
/// the connection closes.
pub fn detach(l: *Thread, s: *net.Socket) void {
    const t = s.tls orelse return;
    if (t.handshaken) {
        _ = bind(l, s);
        t.conn.closeNotify() catch {};
    }
    t.conn.destroy();
    l.g.gpa.destroy(t);
    s.tls = null;
}

/// Frees the TLS state of `s` without a word to the peer, for a socket
/// that closes abruptly.
pub fn drop(l: *Thread, s: *net.Socket) void {
    const t = s.tls orelse return;
    t.conn.destroy();
    l.g.gpa.destroy(t);
    s.tls = null;
}

/// The direction that an operation on `s` waits for after it could not
/// finish: what TLS asked for, or `default` for a plain socket.
pub fn waitDir(s: *net.Socket, default: sched.Dir) sched.Dir {
    return if (s.tls) |t| t.want else default;
}

/// Describes a failed call of the connection for `error.TlsFailure`.
fn fail(t: *Tls, e: native.Error) net.Try {
    if (t.io_err) |ie| return .{ .fail = ie };
    if (e == error.OutOfMemory) return .{ .fail = error.OutOfMemory };
    setMessage("TLS: {s}", .{t.conn.failureText()});
    return .{ .fail = error.TlsFailure };
}

/// Reads plain text into `dst` without waiting. Returns 0 at the end of
/// the stream, which a close_notify of the peer or the end of the TCP
/// stream marks.
pub fn recv(l: *Thread, s: *net.Socket, dst: []u8) net.Try {
    const t = bind(l, s);
    if (t.conn.read(dst)) |n| {
        t.handshaken = true;
        return .{ .n = n };
    } else |e| switch (e) {
        error.Closed => return .{ .n = 0 },
        error.WantRead => {
            t.want = .read;
            return .again;
        },
        error.WantWrite => {
            t.want = .write;
            return .again;
        },
        // The TCP stream ended and the peer sent no close notification.
        // The reader of a message that runs to the end of the connection
        // cannot tell this from a message cut short.
        error.Eof => if (t.conn.handshakeDone()) {
            if (dst.len > 0) s.cut = true;
            return .{ .n = 0 };
        } else return handshakeFail(t, e),
        else => {
            if (t.io_err) |ie| {
                if (ie == error.ConnectionResetByPeer and t.conn.handshakeDone()) {
                    s.cut = true;
                    return .{ .n = 0 };
                }
            }
            return handshakeFail(t, e);
        },
    }
}

/// Writes plain text from `data` without waiting. A call that returned
/// `again` must run again with the same data, since TLS may already hold
/// a part of it.
pub fn send(l: *Thread, s: *net.Socket, data: []const u8) net.Try {
    const t = bind(l, s);
    const n = @min(data.len, max_write);
    if (t.conn.write(data[0..n])) |got| {
        t.handshaken = true;
        return .{ .n = got };
    } else |e| switch (e) {
        error.WantRead => {
            t.want = .read;
            return .again;
        },
        error.WantWrite => {
            t.want = .write;
            return .again;
        },
        else => return handshakeFail(t, e),
    }
}

/// A failure that may come from the handshake: a certificate that did not
/// verify names the reason.
fn handshakeFail(t: *Tls, e: native.Error) net.Try {
    if (t.io_err == null and e != error.OutOfMemory and !t.conn.handshakeDone()) {
        if (t.conn.verify_failure) |f| {
            setMessage("certificate verification failed for {s}: {s}", .{ t.servername[0..t.servername_len], f.text() });
            last_cert = true;
            return .{ .fail = error.TlsFailure };
        }
        const why = t.conn.failureText();
        setMessage("TLS handshake failed: {s}", .{if (why.len > 0) why else "the connection ended"});
        return .{ .fail = error.TlsFailure };
    }
    return fail(t, e);
}

/// Runs the handshake of `s` to its end, waiting through the scheduler.
/// A native that runs again after a wait calls it again, and it continues.
/// Each wait lasts at most the timeout of the socket, or, when `deadline`
/// is not zero, until that time on the clock of `sched.now`. Returns false
/// when a wait runs out.
pub fn handshake(l: *Thread, s: *net.Socket, deadline: u64) Error!bool {
    while (true) {
        const t = bind(l, s);
        if (t.handshaken) return true;
        const r = t.conn.handshake();
        if (r) |_| {
            t.handshaken = true;
            sched.opDone(l);
            return true;
        } else |e| switch (e) {
            error.WantRead, error.WantWrite => {
                t.want = if (e == error.WantRead) .read else .write;
                var wait = s.timeout_ms;
                if (deadline != 0) {
                    const now = sched.now(l.g);
                    if (now >= deadline) return false;
                    wait = @intCast(@min((deadline - now + std.time.ns_per_ms - 1) / std.time.ns_per_ms, std.math.maxInt(i32)));
                }
                if (!try sched.waitIo(l, s.stream.socket.handle, t.want, wait)) return false;
                try net.stillOpen(l, s);
                continue;
            },
            else => {
                switch (handshakeFail(t, e)) {
                    // A failure of the socket itself names its reason.
                    .fail => |fe| {
                        if (fe == error.OutOfMemory) return l.raiseMem();
                        if (fe != error.TlsFailure) return net.raiseFail(l, net.errCode(fe), 0, "TLS handshake failed: {s}", .{net.errText(fe)});
                    },
                    else => {},
                }
                return net.raiseFail(l, lastCode(), 0, "{s}", .{lastMessage()});
            },
        }
    }
}

/// tlsinfo(): the version, the cipher suite, the protocol that ALPN
/// chose, and the server name of a TLS socket, or nil for a plain one.
pub fn pushInfo(l: *Thread, s: *net.Socket) Error!u32 {
    const t = s.tls orelse return aux.retNil(l);
    const info = try l.newTable(0, 4);
    try l.push(Value.obj(.table, info));
    if (t.handshaken) {
        if (t.conn.versionName()) |v| try aux.setField(l, info, "version", try l.newStringValue(v));
        if (t.conn.suiteName()) |v| try aux.setField(l, info, "cipher", try l.newStringValue(v));
        if (t.conn.alpn) |v| try aux.setField(l, info, "alpn", try l.newStringValue(v));
    }
    if (t.conn.servername) |v| try aux.setField(l, info, "servername", try l.newStringValue(v));
    return 1;
}

// ---------------------------------------------------------------------
// Configurations

/// What the options of a client connection set besides its configuration.
pub const ClientOptions = struct {
    servername: ?[]const u8 = null,
    timeout_ms: ?i32 = null,
};

fn fieldString(l: *Thread, i: u32, name: []const u8, v: Value) Error![]const u8 {
    return switch (v.tag) {
        .string => v.as(object.String).bytes(),
        .vector => v.as(object.Vector).bytes.items,
        else => aux.argError(l, i, "{s} must be a string", .{name}),
    };
}

/// Reads the list of ALPN protocols in `v` into the configuration.
fn setAlpn(l: *Thread, i: u32, cfg: *Config, v: Value) Error!void {
    if (v.tag != .table) return aux.argError(l, i, "alpn must be a list of strings", .{});
    const list = v.as(Table);
    const n = table.length(list);
    if (n < 1 or n > 16) return aux.argError(l, i, "alpn must list between 1 and 16 protocols", .{});
    var names: [16][]const u8 = undefined;
    var k: i64 = 1;
    while (k <= n) : (k += 1) {
        const p = table.getInt(list, k);
        if (p.tag != .string) return aux.argError(l, i, "alpn must be a list of strings", .{});
        const b = p.as(object.String).bytes();
        if (b.len == 0 or b.len > 255 or std.mem.indexOfScalar(u8, b, 0) != null) return aux.argError(l, i, "invalid ALPN protocol name", .{});
        names[@intCast(k - 1)] = b;
    }
    cfg.setAlpn(names[0..@intCast(n)]) catch |e| switch (e) {
        error.OutOfMemory => return l.raiseMem(),
        else => return aux.argError(l, i, "invalid ALPN protocol name", .{}),
    };
}

/// Trusts the certificates of the PEM text `pem`.
fn setCa(l: *Thread, i: u32, cfg: *Config, pem_text: []const u8) Error!void {
    const gpa = cfg.gpa;
    const store = gpa.create(x509.Store) catch return l.raiseMem();
    store.* = x509.Store.init(gpa);
    _ = native.config.addPemToStore(store, pem_text) catch |e| {
        store.deinit();
        gpa.destroy(store);
        return switch (e) {
            error.OutOfMemory => l.raiseMem(),
            error.BadCertificate => aux.argError(l, i, "ca holds no certificate that parses", .{}),
        };
    };
    cfg.setCa(store, true);
}

/// Adds a certificate of this end with its key.
fn addOwn(l: *Thread, i: u32, cfg: *Config, cert: []const u8, key: []const u8, password: ?[]const u8) Error!void {
    cfg.addIdentity(cert, key, password) catch |e| return switch (e) {
        error.OutOfMemory => l.raiseMem(),
        error.BadCertificate => aux.argError(l, i, "invalid certificate: no certificate parses", .{}),
        error.BadKey => aux.argError(l, i, "invalid private key: the key does not parse or does not match the certificate", .{}),
        error.PasswordRequired => aux.argError(l, i, "invalid private key: the key is encrypted and needs a password", .{}),
        error.WrongPassword => aux.argError(l, i, "invalid private key: the password is wrong", .{}),
        error.UnsupportedEncryption => aux.argError(l, i, "invalid private key: the key is encrypted with an unsupported scheme", .{}),
        error.TooMany => aux.argError(l, i, "too many certificates", .{}),
    };
}

fn timeoutMs(l: *Thread, i: u32, v: Value) Error!i32 {
    const secs: f64 = switch (v.tag) {
        .integer => @floatFromInt(v.asInt()),
        .float => v.asFloat(),
        else => return aux.argError(l, i, "timeout must be a number of seconds", .{}),
    };
    if (std.math.isNan(secs)) return aux.argError(l, i, "timeout must be a number of seconds", .{});
    if (secs < 0) return -1;
    const ms = @ceil(secs * 1000);
    return if (ms >= std.math.maxInt(i32)) std.math.maxInt(i32) else @intFromFloat(ms);
}

/// Builds the configuration of a client from the options table in
/// argument `i`, when there is one. `default_name` is the host it
/// connects to. With `allow_timeout`, the options may also set `timeout`.
pub fn clientConfig(l: *Thread, i: u32, default_name: ?[]const u8, allow_timeout: bool, out: *ClientOptions) Error!*Config {
    const v: Value = if (l.hasArg(i)) l.arg(i) else .nil;
    if (!v.isNil() and v.tag != .table) _ = try aux.checkTable(l, i);
    return clientConfigFrom(l, i, v, default_name, allow_timeout, out);
}

/// Builds the configuration of a client from the options table `v`, nil
/// for none, which came in argument `i`.
pub fn clientConfigFrom(l: *Thread, i: u32, v: Value, default_name: ?[]const u8, allow_timeout: bool, out: *ClientOptions) Error!*Config {
    const cfg = Config.create(l.g.gpa, l.g.io, false) catch return l.raiseMem();
    errdefer cfg.release();
    out.servername = default_name;
    var verify = true;
    var has_ca = false;
    var cert: ?[]const u8 = null;
    var key: ?[]const u8 = null;
    var password: ?[]const u8 = null;
    if (!v.isNil()) {
        if (v.tag != .table) return aux.argError(l, i, "tls must be a table", .{});
        const t = v.as(Table);
        var k: Value = .nil;
        while (table.next(t, k) catch null) |e| : (k = e.key) {
            const name = if (e.key.tag == .string) e.key.as(object.String).bytes() else "";
            if (std.mem.eql(u8, name, "servername")) {
                out.servername = try fieldString(l, i, name, e.val);
            } else if (std.mem.eql(u8, name, "alpn")) {
                try setAlpn(l, i, cfg, e.val);
            } else if (std.mem.eql(u8, name, "ca")) {
                try setCa(l, i, cfg, try fieldString(l, i, name, e.val));
                has_ca = true;
            } else if (std.mem.eql(u8, name, "cert")) {
                cert = try fieldString(l, i, name, e.val);
            } else if (std.mem.eql(u8, name, "key")) {
                key = try fieldString(l, i, name, e.val);
            } else if (std.mem.eql(u8, name, "password")) {
                password = try fieldString(l, i, name, e.val);
            } else if (std.mem.eql(u8, name, "verify")) {
                if (e.val.tag != .true and e.val.tag != .false) return aux.argError(l, i, "verify must be a boolean", .{});
                verify = e.val.tag == .true;
            } else if (allow_timeout and std.mem.eql(u8, name, "timeout")) {
                out.timeout_ms = try timeoutMs(l, i, e.val);
            } else {
                return aux.argError(l, i, "unknown option '{s}'", .{name});
            }
        }
    }
    if ((cert == null) != (key == null)) return aux.argError(l, i, "cert and key go together", .{});
    if (cert) |c| try addOwn(l, i, cfg, c, key.?, password);
    // A certificate is checked against a name, so a connection that
    // verifies needs one.
    if (verify and out.servername == null) return aux.argError(l, i, "servername is required", .{});
    cfg.verify = verify;
    if (verify and !has_ca) cfg.setCa(try systemStore(l), false);
    return cfg;
}

/// The configuration of an HTTPS client for `host`, as `network.fetch`
/// uses it: the `tls` option of fetch in `v`, nil for none, which came in
/// argument `i`, and HTTP/1.1 through ALPN.
pub fn httpsConfig(l: *Thread, i: u32, v: Value, host: []const u8, out: *ClientOptions) Error!*Config {
    const cfg = try clientConfigFrom(l, i, v, host, false, out);
    errdefer cfg.release();
    cfg.setAlpn(&.{"http/1.1"}) catch return l.raiseMem();
    return cfg;
}

/// Builds the configuration of a server from the `tls` option of
/// `network.serve` in `v`: a table with `cert`, `key`, and `password`, or
/// a list of such tables, one for each name that SNI may ask for.
pub fn serverConfig(l: *Thread, i: u32, v: Value) Error!*Config {
    if (v.tag != .table) return aux.argError(l, i, "tls must be a table", .{});
    const cfg = Config.create(l.g.gpa, l.g.io, true) catch return l.raiseMem();
    errdefer cfg.release();
    const t = v.as(Table);
    const n = table.length(t);
    if (n == 0) {
        try serverEntry(l, i, cfg, t);
    } else {
        var k: i64 = 1;
        while (k <= n) : (k += 1) {
            const e = table.getInt(t, k);
            if (e.tag != .table) return aux.argError(l, i, "tls must list tables with cert and key", .{});
            try serverEntry(l, i, cfg, e.as(Table));
        }
    }
    cfg.setAlpn(&.{"http/1.1"}) catch return l.raiseMem();
    return cfg;
}

fn serverEntry(l: *Thread, i: u32, cfg: *Config, t: *Table) Error!void {
    var cert: ?[]const u8 = null;
    var key: ?[]const u8 = null;
    var password: ?[]const u8 = null;
    var k: Value = .nil;
    while (table.next(t, k) catch null) |e| : (k = e.key) {
        const name = if (e.key.tag == .string) e.key.as(object.String).bytes() else "";
        if (std.mem.eql(u8, name, "cert")) {
            cert = try fieldString(l, i, "tls.cert", e.val);
        } else if (std.mem.eql(u8, name, "key")) {
            key = try fieldString(l, i, "tls.key", e.val);
        } else if (std.mem.eql(u8, name, "password")) {
            password = try fieldString(l, i, "tls.password", e.val);
        } else {
            return aux.argError(l, i, "unknown tls option '{s}'", .{name});
        }
    }
    if (cert == null or key == null) return aux.argError(l, i, "tls needs cert and key", .{});
    try addOwn(l, i, cfg, cert.?, key.?, password);
}

/// Drops the reference of the caller to `cfg`. The connections that use
/// it keep it alive.
pub fn freeConfig(cfg: *Config) void {
    cfg.release();
}

/// Builds the configuration of a server from the options of
/// `sock:starttls` in `t`: `cert`, `key`, and `password` for one
/// certificate, or `certs`, a list of such tables, one for each name that
/// SNI may ask for, and `alpn`, the protocols the server accepts.
fn rawServerConfig(l: *Thread, i: u32, t: *Table) Error!*Config {
    const cfg = Config.create(l.g.gpa, l.g.io, true) catch return l.raiseMem();
    errdefer cfg.release();
    var cert: ?[]const u8 = null;
    var key: ?[]const u8 = null;
    var password: ?[]const u8 = null;
    var list: ?*Table = null;
    var k: Value = .nil;
    while (table.next(t, k) catch null) |e| : (k = e.key) {
        const name = if (e.key.tag == .string) e.key.as(object.String).bytes() else "";
        if (std.mem.eql(u8, name, "server")) {
            continue;
        } else if (std.mem.eql(u8, name, "cert")) {
            cert = try fieldString(l, i, name, e.val);
        } else if (std.mem.eql(u8, name, "key")) {
            key = try fieldString(l, i, name, e.val);
        } else if (std.mem.eql(u8, name, "password")) {
            password = try fieldString(l, i, name, e.val);
        } else if (std.mem.eql(u8, name, "certs")) {
            if (e.val.tag != .table) return aux.argError(l, i, "certs must be a list of tables with cert and key", .{});
            list = e.val.as(Table);
        } else if (std.mem.eql(u8, name, "alpn")) {
            try setAlpn(l, i, cfg, e.val);
        } else {
            return aux.argError(l, i, "unknown option '{s}'", .{name});
        }
    }
    if ((cert == null) != (key == null)) return aux.argError(l, i, "cert and key go together", .{});
    if (cert) |c| try addOwn(l, i, cfg, c, key.?, password);
    if (list) |lt| {
        const n = table.length(lt);
        var j: i64 = 1;
        while (j <= n) : (j += 1) {
            const e = table.getInt(lt, j);
            if (e.tag != .table) return aux.argError(l, i, "certs must be a list of tables with cert and key", .{});
            try serverEntry(l, i, cfg, e.as(Table));
        }
    }
    if (cert == null and list == null) return aux.argError(l, i, "a server needs cert and key, or certs", .{});
    return cfg;
}

const config_name = "network.tlsconfig";
const cache_key = "network.tls.servers";

fn configGc(l: *Thread) Error!u32 {
    const v = l.arg(1);
    if (v.tag != .userdata) return 0;
    const u = v.as(object.Userdata);
    // Only a configuration holds this state behind this metatable.
    const own: ?*Table = if (l.g.ext.get(config_name)) |p| @ptrCast(@alignCast(p)) else null;
    if (own == null or u.metatable != own or u.size != @sizeOf(?*Config)) return 0;
    const slot: *?*Config = @ptrCast(@alignCast(u.data()));
    if (slot.*) |cfg| cfg.release();
    slot.* = null;
    return 0;
}

/// The table that maps the options tables of `sock:starttls` to the server
/// configurations built from them. Its keys are weak, so a configuration
/// lives as long as its options table.
fn serverCache(l: *Thread) Error!*Table {
    const g = l.g;
    if (g.ext.get(cache_key)) |p| return @ptrCast(@alignCast(p));
    const cache = try l.newTable(0, 4);
    try l.push(Value.obj(.table, cache));
    defer l.top -= 1;
    const mode = try l.newTable(0, 1);
    try l.push(Value.obj(.table, mode));
    try aux.setField(l, mode, "__mode", try l.newStringValue("k"));
    l.top -= 1;
    cache.metatable = mode;
    @import("../vm/gc.zig").barrierBack(g, &cache.hdr);
    const mt = try l.newTable(0, 2);
    try l.push(Value.obj(.table, mt));
    try aux.setField(l, mt, "__gc", try aux.native(l, configGc, "gc"));
    try aux.setField(l, mt, "__name", try l.newStringValue(config_name));
    try aux.lockMetatable(l, mt);
    try aux.setField(l, g.registry.as(Table), config_name, Value.obj(.table, mt));
    g.ext.put(g.gpa, config_name, mt) catch return l.raiseMem();
    l.top -= 1;
    try aux.setField(l, g.registry.as(Table), cache_key, Value.obj(.table, cache));
    g.ext.put(g.gpa, cache_key, cache) catch return l.raiseMem();
    return cache;
}

/// The server configuration of the options table in argument `i` of
/// `sock:starttls`. The certificates load once for each options table, so
/// a server that passes one table to every connection parses them once,
/// and a new table loads new certificates.
pub fn serverConfigOf(l: *Thread, i: u32) Error!*Config {
    const t = try aux.checkTable(l, i);
    const cache = try serverCache(l);
    const found = table.get(cache, Value.obj(.table, t));
    if (found.tag == .userdata) {
        const slot: *?*Config = @ptrCast(@alignCast(found.as(object.Userdata).data()));
        if (slot.*) |cfg| return cfg;
    }
    const cfg = try rawServerConfig(l, i, t);
    const g = l.g;
    const mt: *Table = @ptrCast(@alignCast(g.ext.get(config_name).?));
    const gcm = @import("../vm/gc.zig");
    gcm.maybeCollect(g);
    const u = gcm.alloc(g, object.Userdata, .userdata, object.Userdata.allocSize(@sizeOf(?*Config), 0)) catch {
        cfg.release();
        return l.raiseMem();
    };
    u.size = @sizeOf(?*Config);
    u.nuser = 0;
    u.metatable = mt;
    const slot: *?*Config = @ptrCast(@alignCast(u.data()));
    slot.* = cfg;
    try l.push(Value.obj(.userdata, u));
    defer l.top -= 1;
    try @import("base.zig").registerFinalizer(l, &u.hdr, mt);
    try @import("../vm/ops.zig").rawSet(l, cache, Value.obj(.table, t), Value.obj(.userdata, u));
    return cfg;
}
