//! Unix domain sockets for the `network` library: `network.unix`, the
//! fd handles that a message carries with SCM_RIGHTS, and
//! `network.fromfd`, which wraps an inherited descriptor.
//!
//! A stream socket is a socket of `network.zig` whose `unix` field holds
//! the descriptors it received, so it shares `send`, `receive`, and the
//! rest with TCP sockets. Its reads go through `recvmsg`, which collects
//! the descriptors that arrive with the bytes into a queue that `takefds`
//! empties. A datagram or seqpacket socket is a `Packet`, which sends and
//! receives whole messages. A listening stream or seqpacket socket is a
//! `Server`. Every socket is in non-blocking mode from its creation, so
//! each operation waits through the scheduler (`network.zig`).
//!
//! Every received descriptor is close-on-exec. Linux sets the flag as the
//! descriptor arrives, and macOS sets it right after `recvmsg` returns.
//! A descriptor lives in a queue or in an fd handle until a program takes
//! it, and closing the socket, discarding a message, or collecting the
//! handle closes it.
//!
//! Windows has AF_UNIX stream sockets through Winsock, which this file
//! opens, binds, and connects with its own calls. Their reads and writes
//! go through the same Winsock calls, and their waits through the AFD
//! poller of the scheduler. Datagram and seqpacket sockets, descriptors,
//! credentials, and `network.fromfd` raise an error there.

const std = @import("std");
const builtin = @import("builtin");
const value = @import("../vm/value.zig");
const object = @import("../vm/object.zig");
const state = @import("../vm/state.zig");
const table = @import("../vm/table.zig");
const gc = @import("../vm/gc.zig");
const pledge = @import("../vm/pledge.zig");
const sched = @import("../vm/sched.zig");
const aux = @import("auxlib.zig");
const vector = @import("vector.zig");
const io_lib = @import("io.zig");
const network = @import("network.zig");
const Value = value.Value;
const Thread = state.Thread;
const Error = state.Error;
const Table = object.Table;
const net = std.Io.net;
const posix = std.posix;
const c = std.c;
const is_windows = builtin.os.tag == .windows;
const is_linux = builtin.os.tag == .linux;
const Handle = net.Socket.Handle;

pub const socket_name = "network.unixsocket";
pub const server_name = "network.unixserver";
pub const packet_name = "network.unixpacket";
pub const fd_name = "network.fd";

/// The most descriptors one message carries, the SCM_MAX_FD of Linux.
const max_fds = 253;
/// How long a send or a connection waits before it tries again a queue
/// that the poller cannot watch, in milliseconds.
const retry_ms = 5;
const default_size = 8192;
const max_size = 1024 * 1024;

pub const Kind = enum { stream, seqpacket, datagram };

/// What a Unix stream socket keeps beside the fields of a TCP socket.
pub const Extra = struct {
    /// The descriptors that arrived with received bytes and that
    /// `takefds` has not taken yet, oldest first.
    fds: std.ArrayList(posix.fd_t) = .empty,
};

/// A listening Unix socket of type stream or seqpacket.
pub const Server = struct {
    handle: Handle,
    kind: Kind,
    timeout_ms: i32 = -1,
    closed: bool = false,
    /// The socket file that the bind created, which the close removes.
    path: ?[]u8 = null,
};

/// A Unix socket of type datagram or seqpacket, which carries messages.
pub const Packet = struct {
    handle: Handle,
    kind: Kind,
    timeout_ms: i32 = -1,
    closed: bool = false,
    /// Set for a datagram socket with a fixed peer, from `connect`,
    /// `pair`, or `network.fromfd`.
    connected: bool = false,
    /// The socket file that `network.unix.open` created, which the close
    /// removes.
    path: ?[]u8 = null,
};

/// A descriptor that arrived with a message, until the program takes it.
pub const FdHandle = struct {
    fd: posix.fd_t,
    closed: bool = false,
};

// ---------------------------------------------------------------------
// Registration

pub fn open(l: *Thread, net_table: *Table) Error!void {
    try network.makeMetatable(l, socket_name, &.{
        .{ .name = "send", .func = network.op(network.socketSend) },
        .{ .name = "receive", .func = network.op(network.socketReceive) },
        .{ .name = "close", .func = network.socketClose },
        .{ .name = "settimeout", .func = network.socketSettimeout },
        .{ .name = "getsockname", .func = network.socketGetsockname },
        .{ .name = "getpeername", .func = network.socketGetpeername },
        .{ .name = "reader", .func = @import("http.zig").socketReader },
        .{ .name = "sendfds", .func = network.op(socketSendfds) },
        .{ .name = "takefds", .func = socketTakefds },
        .{ .name = "getpeercred", .func = network.op(socketGetpeercred) },
    }, network.socketGc, network.socketTostring);
    try network.makeMetatable(l, server_name, &.{
        .{ .name = "accept", .func = network.op(serverAccept) },
        .{ .name = "close", .func = serverClose },
        .{ .name = "settimeout", .func = serverSettimeout },
        .{ .name = "getsockname", .func = serverGetsockname },
    }, serverGc, serverTostring);
    try network.makeMetatable(l, packet_name, &.{
        .{ .name = "send", .func = network.op(packetSend) },
        .{ .name = "sendto", .func = network.op(packetSendto) },
        .{ .name = "receive", .func = network.op(packetReceive) },
        .{ .name = "close", .func = packetClose },
        .{ .name = "settimeout", .func = packetSettimeout },
        .{ .name = "getsockname", .func = packetGetsockname },
        .{ .name = "getpeername", .func = packetGetpeername },
        .{ .name = "getpeercred", .func = network.op(packetGetpeercred) },
    }, packetGc, packetTostring);
    try network.makeMetatable(l, fd_name, &.{
        .{ .name = "fileno", .func = fdFileno },
        .{ .name = "close", .func = fdClose },
        .{ .name = "socket", .func = fdSocket },
        .{ .name = "file", .func = fdFile },
    }, fdGc, fdTostring);
    const unix = try aux.newLib(l, .fields, "network.unix", &.{
        .{ .name = "connect", .func = network.op(unixConnect) },
        .{ .name = "bind", .func = network.op(unixBind) },
        .{ .name = "open", .func = network.op(unixOpen) },
        .{ .name = "pair", .func = unixPair },
    });
    try aux.setField(l, net_table, "unix", Value.obj(.table, unix));
}

// ---------------------------------------------------------------------
// Platform calls

const win = if (is_windows) struct {
    const w = std.os.windows;
    const SOCKET = usize;
    const invalid: SOCKET = ~@as(SOCKET, 0);
    const fionbio: i32 = @bitCast(@as(u32, 0x8004667E));
    const sockaddr_un = w.ws2_32.sockaddr.un;

    extern "ws2_32" fn WSAStartup(version: u16, data: *[512]u8) callconv(.winapi) i32;
    extern "ws2_32" fn WSAGetLastError() callconv(.winapi) i32;
    extern "ws2_32" fn socket(af: i32, kind: i32, protocol: i32) callconv(.winapi) SOCKET;
    extern "ws2_32" fn bind(s: SOCKET, addr: *const anyopaque, len: i32) callconv(.winapi) i32;
    extern "ws2_32" fn listen(s: SOCKET, backlog: i32) callconv(.winapi) i32;
    extern "ws2_32" fn accept(s: SOCKET, addr: ?*anyopaque, len: ?*i32) callconv(.winapi) SOCKET;
    extern "ws2_32" fn connect(s: SOCKET, addr: *const anyopaque, len: i32) callconv(.winapi) i32;
    extern "ws2_32" fn closesocket(s: SOCKET) callconv(.winapi) i32;
    extern "ws2_32" fn ioctlsocket(s: SOCKET, cmd: i32, arg: *u32) callconv(.winapi) i32;
    extern "ws2_32" fn recv(s: SOCKET, buf: [*]u8, len: i32, flags: i32) callconv(.winapi) i32;
    extern "ws2_32" fn send(s: SOCKET, buf: [*]const u8, len: i32, flags: i32) callconv(.winapi) i32;
    extern "ws2_32" fn getsockname(s: SOCKET, addr: *anyopaque, len: *i32) callconv(.winapi) i32;
    extern "ws2_32" fn getpeername(s: SOCKET, addr: *anyopaque, len: *i32) callconv(.winapi) i32;

    var started = std.atomic.Value(bool).init(false);

    /// Starts Winsock once for the process. The sockets of `std.Io` go
    /// through the AFD driver, which needs no start.
    fn start() void {
        if (started.swap(true, .acq_rel)) return;
        var data: [512]u8 = undefined;
        _ = WSAStartup(0x0202, &data);
    }

    fn toHandle(s: SOCKET) Handle {
        return @ptrFromInt(s);
    }

    fn of(h: Handle) SOCKET {
        return @intFromPtr(h);
    }

    /// The error of the last failed Winsock call.
    fn lastError() anyerror {
        return switch (WSAGetLastError()) {
            10061 => error.ConnectionRefused,
            10054 => error.ConnectionResetByPeer,
            10053 => error.ConnectionAborted,
            10048 => error.AddressInUse,
            10049 => error.AddressUnavailable,
            10047 => error.AddressFamilyUnsupported,
            10013 => error.AccessDenied,
            10057 => error.SocketUnconnected,
            10055 => error.SystemResources,
            10024 => error.ProcessFdQuotaExceeded,
            10060 => error.ConnectionTimedOut,
            2, 3 => error.FileNotFound,
            else => error.Unexpected,
        };
    }

    fn wouldBlock() bool {
        return WSAGetLastError() == 10035;
    }
} else struct {};

/// The address of a Unix socket and its length.
const Addr = struct {
    sa: SockaddrUn,
    len: u32,

    fn ptr(a: *const Addr) *const anyopaque {
        return @ptrCast(&a.sa);
    }
};

const SockaddrUn = if (is_windows) win.sockaddr_un else c.sockaddr.un;
const af_unix: u16 = 1;
const path_offset = @offsetOf(SockaddrUn, "path");

/// Builds the address of `path`. A path that starts with `@` names an
/// address in the abstract namespace of Linux.
fn makeAddr(l: *Thread, path: []const u8, argi: u32) Error!Addr {
    var a: Addr = .{ .sa = std.mem.zeroes(SockaddrUn), .len = 0 };
    a.sa.family = af_unix;
    if (path.len == 0) return aux.argError(l, argi, "the socket path is empty", .{});
    if (std.mem.indexOfScalar(u8, path, 0) != null) return aux.argError(l, argi, "the socket path contains a zero byte", .{});
    if (path[0] == '@') {
        if (!is_linux) return l.raiseFmt("abstract Unix socket addresses are only available on Linux", .{});
        const name = path[1..];
        if (name.len + 1 > a.sa.path.len) return aux.argError(l, argi, "the socket path is longer than {d} bytes", .{a.sa.path.len - 1});
        a.sa.path[0] = 0;
        @memcpy(a.sa.path[1..][0..name.len], name);
        a.len = @intCast(path_offset + 1 + name.len);
    } else {
        if (path.len >= a.sa.path.len) return aux.argError(l, argi, "the socket path is longer than {d} bytes", .{a.sa.path.len - 1});
        @memcpy(a.sa.path[0..path.len], path);
        a.len = @intCast(path_offset + path.len + 1);
    }
    if (comptime @hasField(SockaddrUn, "len")) a.sa.len = @intCast(a.len);
    return a;
}

/// The path that the address of `len` bytes names: `@` and the name for
/// an abstract address, or null for an unnamed socket.
fn addrPath(sa: *const SockaddrUn, len: usize, buf: []u8) ?[]const u8 {
    if (len <= path_offset) return null;
    const raw = sa.path[0..@min(len - path_offset, sa.path.len)];
    if (raw.len == 0) return null;
    if (raw[0] == 0) {
        // Only Linux has abstract addresses. Elsewhere a path that starts
        // with a zero byte is the address of an unnamed socket.
        if (!is_linux or raw.len == 1) return null;
        buf[0] = '@';
        @memcpy(buf[1..][0 .. raw.len - 1], raw[1..]);
        return buf[0..raw.len];
    }
    const end = std.mem.indexOfScalar(u8, raw, 0) orelse raw.len;
    if (end == 0) return null;
    return raw[0..end];
}

fn sockType(kind: Kind) u32 {
    return switch (kind) {
        .stream => posix.SOCK.STREAM,
        .datagram => posix.SOCK.DGRAM,
        .seqpacket => posix.SOCK.SEQPACKET,
    };
}

fn checkKind(l: *Thread, kind: Kind) Error!void {
    if (is_windows and kind != .stream) return l.raiseFmt("{s} Unix sockets are not available on Windows", .{@tagName(kind)});
    if (!is_linux and kind == .seqpacket) return l.raiseFmt("seqpacket Unix sockets are only available on Linux", .{});
}

/// Makes a descriptor close-on-exec and non-blocking, and keeps writes to
/// a closed peer from raising SIGPIPE where the send calls cannot.
fn prepare(fd: posix.fd_t) void {
    _ = posix.system.fcntl(fd, posix.F.SETFD, @as(c_int, posix.FD_CLOEXEC));
    network.setNonblocking(fd, true);
    network.noSigpipe(fd);
}

/// Opens a Unix socket of `kind`.
fn newSocket(kind: Kind) !Handle {
    if (comptime is_windows) {
        win.start();
        const s = win.socket(af_unix, posix.SOCK.STREAM, 0);
        if (s == win.invalid) return win.lastError();
        return win.toHandle(s);
    }
    const Threaded = std.Io.Threaded;
    const cloexec: u32 = if (Threaded.socket_flags_unsupported) 0 else posix.SOCK.CLOEXEC;
    const rc = posix.system.socket(posix.AF.UNIX, sockType(kind) | cloexec, 0);
    switch (posix.errno(rc)) {
        .SUCCESS => {},
        else => |e| return network.sockError(e),
    }
    const fd: posix.fd_t = @intCast(rc);
    prepare(fd);
    return fd;
}

pub fn closeHandle(h: Handle) void {
    if (comptime is_windows) {
        _ = win.closesocket(win.of(h));
        return;
    }
    _ = posix.system.close(h);
}

fn setNonblockingHandle(h: Handle) void {
    if (comptime is_windows) {
        var one: u32 = 1;
        _ = win.ioctlsocket(win.of(h), win.fionbio, &one);
        return;
    }
    network.setNonblocking(h, true);
}

fn errnoError(e: posix.E) anyerror {
    return switch (e) {
        .NOENT => error.FileNotFound,
        .ADDRINUSE => error.AddressInUse,
        .NOTDIR => error.NotDir,
        .ROFS => error.ReadOnlyFileSystem,
        .NAMETOOLONG => error.NameTooLong,
        .PROTOTYPE => error.ProtocolTypeMismatch,
        .NOTSOCK => error.NotASocket,
        .BADF => error.BadDescriptor,
        else => network.sockError(e),
    };
}

/// The message of an error of this file, as the C library writes it.
fn errText(err: anyerror) []const u8 {
    return switch (err) {
        error.FileNotFound => "No such file or directory",
        error.NotDir => "Not a directory",
        error.ReadOnlyFileSystem => "Read-only file system",
        error.ProtocolTypeMismatch => "Protocol wrong type for socket",
        error.NotASocket => "Socket operation on non-socket",
        error.BadDescriptor => "Bad file descriptor",
        error.NameTooLong => "File name too long",
        else => network.errText(err),
    };
}

fn errCode(err: anyerror) []const u8 {
    return switch (err) {
        error.FileNotFound => "refused",
        else => network.errCode(err),
    };
}

fn fail(l: *Thread, comptime fmt: []const u8, args: anytype, err: anyerror) Error {
    var buf: [300]u8 = undefined;
    const head = std.fmt.bufPrint(&buf, fmt, args) catch &buf;
    return network.raiseFail(l, errCode(err), 0, "{s}: {s}", .{ head, errText(err) });
}

fn connectHandle(h: Handle, a: *const Addr) ?anyerror {
    if (comptime is_windows) {
        // A blocking connect, since a Unix socket of Windows connects at
        // once or fails.
        if (win.connect(win.of(h), a.ptr(), @intCast(a.len)) != 0) return win.lastError();
        return null;
    }
    while (true) {
        switch (posix.errno(posix.system.connect(h, @ptrCast(&a.sa), @intCast(a.len)))) {
            .SUCCESS, .ISCONN => return null,
            .INTR => continue,
            // The queue of the server is full, or the connection finishes
            // later. The socket waits until it can write.
            .AGAIN, .INPROGRESS => return error.WouldBlock,
            else => |e| return errnoError(e),
        }
    }
}

fn bindHandle(h: Handle, a: *const Addr) ?anyerror {
    if (comptime is_windows) {
        if (win.bind(win.of(h), a.ptr(), @intCast(a.len)) != 0) return win.lastError();
        return null;
    }
    return switch (posix.errno(posix.system.bind(h, @ptrCast(&a.sa), @intCast(a.len)))) {
        .SUCCESS => null,
        else => |e| errnoError(e),
    };
}

fn listenHandle(h: Handle, backlog: u31) ?anyerror {
    if (comptime is_windows) {
        if (win.listen(win.of(h), backlog) != 0) return win.lastError();
        return null;
    }
    return switch (posix.errno(posix.system.listen(h, backlog))) {
        .SUCCESS => null,
        else => |e| errnoError(e),
    };
}

/// Pushes the path of the local or peer address of `h`, or nil for an
/// unnamed socket.
fn pushName(l: *Thread, h: Handle, peer: bool) Error!u32 {
    var sa: SockaddrUn = std.mem.zeroes(SockaddrUn);
    var ok = false;
    var n: usize = 0;
    if (comptime is_windows) {
        var len: i32 = @sizeOf(SockaddrUn);
        ok = (if (peer) win.getpeername(win.of(h), &sa, &len) else win.getsockname(win.of(h), &sa, &len)) == 0;
        n = @intCast(@max(len, 0));
    } else {
        var len: posix.socklen_t = @sizeOf(SockaddrUn);
        const rc = if (peer) posix.system.getpeername(h, @ptrCast(&sa), &len) else posix.system.getsockname(h, @ptrCast(&sa), &len);
        ok = posix.errno(rc) == .SUCCESS;
        n = len;
    }
    var buf: [@sizeOf(SockaddrUn) + 1]u8 = undefined;
    const p = if (ok) addrPath(&sa, n, &buf) else null;
    if (p) |s| return aux.retStr(l, s);
    return aux.retNil(l);
}

/// Pushes the path of the local or peer address of a Unix stream socket.
pub fn socketName(l: *Thread, s: *network.Socket, peer: bool) Error!u32 {
    return pushName(l, s.stream.socket.handle, peer);
}

// ---------------------------------------------------------------------
// Messages with descriptors

const Cmsg = c.cmsghdr;
const cmsg_align: usize = if (is_windows) 8 else c.cmsg_align;

fn alignUp(n: usize) usize {
    return (n + cmsg_align - 1) & ~(cmsg_align - 1);
}

const cmsg_head = if (is_windows) 0 else alignUp(@sizeOf(Cmsg));
const control_size = if (is_windows) 8 else cmsg_head + alignUp(max_fds * @sizeOf(c_int));

const send_flags: u32 = if (is_windows) 0 else posix.MSG.DONTWAIT | (if (@hasDecl(posix.MSG, "NOSIGNAL")) posix.MSG.NOSIGNAL else 0);
const cmsg_cloexec: u32 = if (is_linux) 0x40000000 else 0;

/// What one `recvmsg` returned: the byte count, or a failure.
const Received = struct {
    n: usize,
    /// The length of the address of the sender.
    namelen: usize = 0,
    truncated: bool = false,
};

/// Receives into `dst` once without waiting. The descriptors that arrive
/// go to `fds`, close-on-exec. A descriptor that finds no room in the
/// list closes, so none leaks.
fn recvOnce(gpa: std.mem.Allocator, h: Handle, dst: []u8, name: ?*SockaddrUn, fds: *std.ArrayList(posix.fd_t)) union(enum) { ok: Received, again, fail: anyerror } {
    if (comptime is_windows) {
        const rc = win.recv(win.of(h), dst.ptr, @intCast(@min(dst.len, std.math.maxInt(i32))), 0);
        if (rc < 0) return if (win.wouldBlock()) .again else .{ .fail = win.lastError() };
        return .{ .ok = .{ .n = @intCast(rc) } };
    }
    var control: [control_size]u8 align(@alignOf(Cmsg)) = undefined;
    var iov = [_]posix.iovec{.{ .base = dst.ptr, .len = dst.len }};
    var msg: c.msghdr = .{
        .name = if (name) |p| @ptrCast(p) else null,
        .namelen = if (name != null) @sizeOf(SockaddrUn) else 0,
        .iov = &iov,
        .iovlen = 1,
        .control = &control,
        .controllen = control.len,
        .flags = 0,
    };
    while (true) {
        const rc = c.recvmsg(h, &msg, posix.MSG.DONTWAIT | cmsg_cloexec);
        switch (posix.errno(rc)) {
            .SUCCESS => {},
            .INTR => continue,
            .AGAIN => return .again,
            else => |e| return .{ .fail = network.sockError(e) },
        }
        takeRights(gpa, control[0..@intCast(msg.controllen)], fds);
        return .{ .ok = .{ .n = @intCast(rc), .namelen = msg.namelen, .truncated = msg.flags & posix.MSG.TRUNC != 0 } };
    }
}

/// Moves the descriptors of the SCM_RIGHTS messages in `control` to
/// `fds`.
fn takeRights(gpa: std.mem.Allocator, control: []const u8, fds: *std.ArrayList(posix.fd_t)) void {
    if (comptime is_windows) return;
    var off: usize = 0;
    while (off + @sizeOf(Cmsg) <= control.len) {
        const hdr: *align(1) const Cmsg = @ptrCast(control[off..].ptr);
        const len: usize = @intCast(hdr.len);
        if (len < cmsg_head or off + len > control.len) break;
        if (hdr.level == posix.SOL.SOCKET and hdr.type == 1) {
            const data = control[off + cmsg_head .. off + len];
            const count = data.len / @sizeOf(c_int);
            for (0..count) |i| {
                const fd = std.mem.readInt(c_int, data[i * @sizeOf(c_int) ..][0..@sizeOf(c_int)], builtin.cpu.arch.endian());
                if (cmsg_cloexec == 0) _ = posix.system.fcntl(fd, posix.F.SETFD, @as(c_int, posix.FD_CLOEXEC));
                fds.append(gpa, fd) catch {
                    _ = posix.system.close(fd);
                };
            }
        }
        off += alignUp(len);
    }
}

/// Sends `data` with the descriptors `fds` once without waiting, to
/// `dest` when it is given.
fn sendOnce(h: Handle, data: []const u8, fds: []const posix.fd_t, dest: ?*const Addr) network.Try {
    if (comptime is_windows) {
        const rc = win.send(win.of(h), data.ptr, @intCast(@min(data.len, std.math.maxInt(i32))), 0);
        if (rc < 0) return if (win.wouldBlock()) .again else .{ .fail = win.lastError() };
        return .{ .n = @intCast(rc) };
    }
    var control: [control_size]u8 align(@alignOf(Cmsg)) = @splat(0);
    var clen: usize = 0;
    if (fds.len > 0) {
        const hdr: *Cmsg = @ptrCast(&control);
        hdr.len = @intCast(cmsg_head + fds.len * @sizeOf(c_int));
        hdr.level = posix.SOL.SOCKET;
        hdr.type = 1;
        for (fds, 0..) |fd, i| std.mem.writeInt(c_int, control[cmsg_head + i * @sizeOf(c_int) ..][0..@sizeOf(c_int)], fd, builtin.cpu.arch.endian());
        clen = alignUp(cmsg_head + fds.len * @sizeOf(c_int));
    }
    var iov = [_]posix.iovec_const{.{ .base = data.ptr, .len = data.len }};
    const msg: c.msghdr_const = .{
        .name = if (dest) |d| @ptrCast(&d.sa) else null,
        .namelen = if (dest) |d| @intCast(d.len) else 0,
        .iov = &iov,
        .iovlen = 1,
        .control = if (clen > 0) &control else null,
        .controllen = @intCast(clen),
        .flags = 0,
    };
    while (true) {
        const rc = c.sendmsg(h, &msg, send_flags);
        switch (posix.errno(rc)) {
            .SUCCESS => return .{ .n = @intCast(rc) },
            .INTR => continue,
            .AGAIN => return .again,
            else => |e| return .{ .fail = errnoError(e) },
        }
    }
}

/// Reads bytes of a Unix stream socket into `dst`. The descriptors that
/// arrive join the queue of the socket.
pub fn streamRecv(l: *Thread, s: *network.Socket, dst: []u8) network.Try {
    const extra = s.unix.?;
    return switch (recvOnce(l.g.gpa, s.stream.socket.handle, dst, null, &extra.fds)) {
        .ok => |r| .{ .n = r.n },
        .again => .again,
        .fail => |e| .{ .fail = e },
    };
}

/// Writes bytes of a Unix stream socket.
pub fn streamSend(s: *network.Socket, data: []const u8) network.Try {
    return sendOnce(s.stream.socket.handle, data, &.{}, null);
}

/// Frees what a Unix stream socket keeps and closes the descriptors that
/// nothing took.
pub fn freeExtra(g: *state.Global, s: *network.Socket) void {
    const extra = s.unix orelse return;
    for (extra.fds.items) |fd| closeFd(fd);
    extra.fds.deinit(g.gpa);
    g.gpa.destroy(extra);
    s.unix = null;
}

fn closeFd(fd: posix.fd_t) void {
    if (comptime is_windows) return;
    _ = posix.system.close(fd);
}

// ---------------------------------------------------------------------
// Arguments

const Options = struct {
    kind: Kind = .stream,
    mode: ?u32 = null,
    backlog: u31 = 128,
    timeout_ms: i32 = -1,
};

/// Reads the options table in argument `i`. `allowed` lists the names it
/// accepts.
fn readOptions(l: *Thread, i: u32, comptime allowed: []const []const u8) Error!Options {
    var o: Options = .{};
    if (!l.hasArg(i) or l.arg(i).isNil()) return o;
    const t = try aux.checkTable(l, i);
    var k: Value = .nil;
    while (table.next(t, k) catch null) |e| : (k = e.key) {
        const name = if (e.key.tag == .string) e.key.as(object.String).bytes() else return aux.argError(l, i, "option names must be strings", .{});
        var known = false;
        inline for (allowed) |a| {
            if (std.mem.eql(u8, name, a)) known = true;
        }
        if (!known) return aux.argError(l, i, "unknown option '{s}'", .{name});
        if (std.mem.eql(u8, name, "type")) {
            if (e.val.tag != .string) return aux.argError(l, i, "option 'type' must be a string", .{});
            const v = e.val.as(object.String).bytes();
            o.kind = std.meta.stringToEnum(Kind, v) orelse return aux.argError(l, i, "invalid socket type '{s}'", .{v});
        } else if (std.mem.eql(u8, name, "mode")) {
            if (e.val.tag != .integer) return aux.argError(l, i, "option 'mode' must be an integer", .{});
            const m = e.val.asInt();
            if (m < 0 or m > 4095) return aux.argError(l, i, "mode out of range", .{});
            o.mode = @intCast(m);
        } else if (std.mem.eql(u8, name, "backlog")) {
            if (e.val.tag != .integer) return aux.argError(l, i, "option 'backlog' must be an integer", .{});
            o.backlog = @intCast(std.math.clamp(e.val.asInt(), 0, std.math.maxInt(u31)));
        } else if (std.mem.eql(u8, name, "timeout")) {
            const secs: f64 = switch (e.val.tag) {
                .integer => @floatFromInt(e.val.asInt()),
                .float => e.val.asFloat(),
                else => return aux.argError(l, i, "timeout must be a number of seconds", .{}),
            };
            if (std.math.isNan(secs)) return aux.argError(l, i, "timeout must be a number of seconds", .{});
            const ms = @ceil(secs * 1000);
            o.timeout_ms = if (secs < 0) -1 else if (ms >= std.math.maxInt(i32)) std.math.maxInt(i32) else @intFromFloat(ms);
        }
    }
    return o;
}

/// The descriptor of a value that a message or a child can carry: an fd
/// handle, a socket or server of the network library, or an open file. A
/// socket that hands its descriptor on closes without a shutdown from then
/// on.
pub fn fdOf(l: *Thread, v: Value) ?posix.fd_t {
    if (comptime is_windows) return null;
    if (network.toObject(l, FdHandle, fd_name, v)) |h| return if (h.closed) null else h.fd;
    if (network.toObject(l, network.Socket, network.socket_name, v)) |s| {
        if (s.closed) return null;
        s.passed = true;
        return s.stream.socket.handle;
    }
    if (network.toObject(l, network.Server, network.server_name, v)) |s| return if (s.closed) null else s.server.socket.handle;
    if (network.udpHandle(l, v)) |h| return h;
    if (network.toObject(l, Server, server_name, v)) |s| return if (s.closed) null else s.handle;
    if (network.toObject(l, Packet, packet_name, v)) |s| return if (s.closed) null else s.handle;
    if (io_lib.fileOf(l, v)) |f| return f.handle;
    return null;
}

/// Reads the list of descriptors in argument `i` into `out` and returns
/// how many it holds.
fn checkFds(l: *Thread, i: u32, out: *[max_fds]posix.fd_t) Error!usize {
    if (!l.hasArg(i) or l.arg(i).isNil()) return 0;
    const t = try aux.checkTable(l, i);
    var n: usize = 0;
    var k: i64 = 1;
    while (true) : (k += 1) {
        const v = table.getInt(t, k);
        if (v.isNil()) break;
        if (n == max_fds) return aux.argError(l, i, "a message carries at most {d} descriptors", .{max_fds});
        out[n] = fdOf(l, v) orelse return aux.argError(l, i, "element {d} is not an open file, socket, or fd handle", .{k});
        n += 1;
    }
    return n;
}

/// Pushes the descriptors in `fds` as a table of fd handles and empties
/// the list. Each descriptor is in a handle before the next allocation,
/// so none leaks when an allocation fails.
fn pushFdTable(l: *Thread, fds: *std.ArrayList(posix.fd_t), count: usize) Error!void {
    const n = @min(count, fds.items.len);
    const first = l.top;
    // The handles wait on the stack, which keeps them alive, until the
    // table that holds them exists.
    l.ensure(n + 1) catch |e| {
        for (fds.items[0..n]) |fd| closeFd(fd);
        fds.replaceRangeAssumeCapacity(0, n, &.{});
        return e;
    };
    for (fds.items[0..n], 0..) |fd, i| {
        // A handle that cannot be made closes its descriptor, and the
        // descriptors after it close with the list.
        _ = newFdHandle(l, fd) catch |e| {
            for (fds.items[i + 1 .. n]) |rest| closeFd(rest);
            fds.replaceRangeAssumeCapacity(0, n, &.{});
            return e;
        };
    }
    fds.replaceRangeAssumeCapacity(0, n, &.{});
    const t = state.newListIn(l.g, l.stack[first..l.top]) catch return l.raiseMem();
    gc.barrierBack(l.g, &t.hdr);
    l.top = first;
    try l.push(Value.obj(.table, t));
}

// ---------------------------------------------------------------------
// Objects

fn newUnixSocket(l: *Thread, h: Handle) Error!*network.Socket {
    const gpa = l.g.gpa;
    const extra = gpa.create(Extra) catch {
        closeHandle(h);
        return l.raiseMem();
    };
    extra.* = .{};
    const dummy: net.IpAddress = .{ .ip4 = net.Ip4Address.unspecified(0) };
    const s = network.newObject(l, network.Socket, socket_name, .{
        .stream = .{ .socket = .{ .handle = h, .address = dummy } },
        .local = dummy,
        .peer = dummy,
        .nonblocking = true,
        .unix = extra,
    }) catch |e| {
        gpa.destroy(extra);
        closeHandle(h);
        return e;
    };
    return s;
}

fn newPacket(l: *Thread, init: Packet) Error!*Packet {
    return network.newObject(l, Packet, packet_name, init) catch |e| {
        closeHandle(init.handle);
        if (init.path) |p| l.g.gpa.free(p);
        return e;
    };
}

fn newServer(l: *Thread, init: Server) Error!*Server {
    return network.newObject(l, Server, server_name, init) catch |e| {
        closeHandle(init.handle);
        if (init.path) |p| l.g.gpa.free(p);
        return e;
    };
}

fn newFdHandle(l: *Thread, fd: posix.fd_t) Error!*FdHandle {
    return network.newObject(l, FdHandle, fd_name, .{ .fd = fd }) catch |e| {
        closeFd(fd);
        return e;
    };
}

/// Wraps a connected or listening socket `h` of the Unix family and pushes
/// it, from its type and from whether it listens.
fn wrapUnix(l: *Thread, h: posix.fd_t, kind: Kind, listening: bool) Error!void {
    if (listening) {
        _ = try newServer(l, .{ .handle = h, .kind = kind });
        return;
    }
    switch (kind) {
        .stream => _ = try newUnixSocket(l, h),
        .datagram, .seqpacket => _ = try newPacket(l, .{ .handle = h, .kind = kind, .connected = kind == .seqpacket or hasPeer(h) }),
    }
}

fn hasPeer(h: posix.fd_t) bool {
    var sa: SockaddrUn = undefined;
    var len: posix.socklen_t = @sizeOf(SockaddrUn);
    return posix.errno(posix.system.getpeername(h, @ptrCast(&sa), &len)) == .SUCCESS;
}

// ---------------------------------------------------------------------
// network.unix

/// Sets the permission bits of the socket file at `path` after a bind.
/// Linux takes the mode of the socket itself before the bind, so the file
/// never has more permission than `mode` gives.
fn chmodPath(gpa: std.mem.Allocator, path: []const u8, mode: u32) ?anyerror {
    if (comptime is_windows) return null;
    const z = gpa.dupeSentinel(u8, path, 0) catch return error.SystemResources;
    defer gpa.free(z);
    return switch (posix.errno(c.chmod(z, @intCast(mode)))) {
        .SUCCESS => null,
        else => |e| errnoError(e),
    };
}

fn unlinkPath(g: *state.Global, path: []const u8) void {
    std.Io.Dir.cwd().deleteFile(g.io, path) catch {};
}

/// Binds `h` to `a`, with the mode `mode` for a socket file. Returns the
/// path to remove on close, or null for an abstract address.
fn bindTo(l: *Thread, h: Handle, path: []const u8, a: *const Addr, mode: ?u32) Error!?[]u8 {
    const gpa = l.g.gpa;
    if (mode) |m| if (!is_windows) {
        _ = c.fchmod(h, @intCast(m));
    };
    if (bindHandle(h, a)) |e| {
        closeHandle(h);
        return fail(l, "cannot bind to {s}", .{path}, e);
    }
    if (path[0] == '@') return null;
    if (mode) |m| if (chmodPath(gpa, path, m)) |e| {
        closeHandle(h);
        unlinkPath(l.g, path);
        return fail(l, "cannot set the mode of {s}", .{path}, e);
    };
    return gpa.dupe(u8, path) catch {
        closeHandle(h);
        unlinkPath(l.g, path);
        return l.raiseMem();
    };
}

/// network.unix.connect(path, options): a connected socket of the type
/// that `options.type` names, stream by default.
fn unixConnect(l: *Thread) Error!u32 {
    const path = try aux.checkBytes(l, 1);
    const o = try readOptions(l, 2, &.{ "type", "timeout" });
    try checkKind(l, o.kind);
    const a = try makeAddr(l, path, 1);
    try pledge.require(l, "network:unix", path);
    var h: Handle = undefined;
    while (true) {
        h = newSocket(o.kind) catch |e| return fail(l, "cannot connect to {s}", .{path}, e);
        const e = connectHandle(h, &a) orelse break;
        closeHandle(h);
        if (e != error.WouldBlock) return fail(l, "cannot connect to {s}", .{path}, e);
        // The queue of the server is full. The poller reports nothing
        // about it, so the attempt starts again every few milliseconds
        // until the timeout runs out.
        const tries = sched.progress(l) + 1;
        if (o.timeout_ms == 0 or (o.timeout_ms > 0 and tries * retry_ms > o.timeout_ms))
            return network.raiseFail(l, "timeout", 0, "timeout while connecting to {s}", .{path});
        try sched.saveProgress(l, tries);
        try sched.waitNotifyFor(l, retry_ms);
    }
    if (comptime is_windows) setNonblockingHandle(h);
    switch (o.kind) {
        .stream => {
            const s = try newUnixSocket(l, h);
            s.timeout_ms = o.timeout_ms;
        },
        .datagram, .seqpacket => {
            const p = try newPacket(l, .{ .handle = h, .kind = o.kind, .connected = true });
            p.timeout_ms = o.timeout_ms;
        },
    }
    return 1;
}

/// network.unix.bind(path, options): a listening socket of type stream or
/// seqpacket.
fn unixBind(l: *Thread) Error!u32 {
    const path = try aux.checkBytes(l, 1);
    const o = try readOptions(l, 2, &.{ "type", "mode", "backlog" });
    if (o.kind == .datagram) return aux.argError(l, 2, "a datagram socket binds with network.unix.open", .{});
    try checkKind(l, o.kind);
    const a = try makeAddr(l, path, 1);
    if (o.mode != null and path[0] == '@') return aux.argError(l, 2, "option 'mode' needs a socket file, and an abstract address has none", .{});
    try pledge.require(l, "network:unix", path);
    const h = newSocket(o.kind) catch |e| return fail(l, "cannot bind to {s}", .{path}, e);
    const owned = try bindTo(l, h, path, &a, o.mode);
    if (listenHandle(h, o.backlog)) |e| {
        closeHandle(h);
        if (owned) |p| {
            unlinkPath(l.g, p);
            l.g.gpa.free(p);
        }
        return fail(l, "cannot listen on {s}", .{path}, e);
    }
    if (comptime is_windows) setNonblockingHandle(h);
    _ = try newServer(l, .{ .handle = h, .kind = o.kind, .path = owned });
    return 1;
}

/// network.unix.open(path, options): a datagram socket, bound to `path`
/// when it is given.
fn unixOpen(l: *Thread) Error!u32 {
    const path = try aux.optString(l, 1, null);
    const o = try readOptions(l, 2, &.{"mode"});
    try checkKind(l, .datagram);
    var a: Addr = undefined;
    if (path) |p| {
        a = try makeAddr(l, p, 1);
        if (o.mode != null and p[0] == '@') return aux.argError(l, 2, "option 'mode' needs a socket file, and an abstract address has none", .{});
        try pledge.require(l, "network:unix", p);
    } else {
        if (o.mode != null) return aux.argError(l, 2, "option 'mode' needs a path", .{});
        try pledge.require(l, "network:unix", null);
    }
    const h = newSocket(.datagram) catch |e| return fail(l, "cannot create a Unix datagram socket", .{}, e);
    var owned: ?[]u8 = null;
    if (path) |p| owned = try bindTo(l, h, p, &a, o.mode);
    _ = try newPacket(l, .{ .handle = h, .kind = .datagram, .path = owned });
    return 1;
}

/// network.unix.pair(type): two sockets connected to each other.
fn unixPair(l: *Thread) Error!u32 {
    const name = (try aux.optString(l, 1, "stream")).?;
    const kind = std.meta.stringToEnum(Kind, name) orelse return aux.argError(l, 1, "invalid socket type '{s}'", .{name});
    if (comptime is_windows) return l.raiseFmt("network.unix.pair is not available on Windows", .{});
    try checkKind(l, kind);
    try pledge.require(l, "network:unix", null);
    var fds: [2]posix.fd_t = undefined;
    if (c.socketpair(posix.AF.UNIX, sockType(kind), 0, &fds) != 0) return fail(l, "cannot create a socket pair", .{}, network.sockError(posix.errno(-1)));
    prepare(fds[0]);
    prepare(fds[1]);
    // The second descriptor closes if the first object cannot be made.
    wrapUnix(l, fds[0], kind, false) catch |e| {
        closeFd(fds[1]);
        return e;
    };
    try wrapUnix(l, fds[1], kind, false);
    return 2;
}

// ---------------------------------------------------------------------
// Stream sockets

fn checkUnixSocket(l: *Thread, i: u32) Error!*network.Socket {
    const s = try network.checkSocket(l, i);
    if (s.unix == null) return aux.typeError(l, i, socket_name);
    return s;
}

/// sock:sendfds(data, fds): sends `data` with the descriptors `fds`
/// attached to its first byte, and returns the number of bytes sent.
fn socketSendfds(l: *Thread) Error!u32 {
    const s = try checkUnixSocket(l, 1);
    const data_v = l.arg(2);
    if (data_v.tag != .string and data_v.tag != .vector) return aux.typeError(l, 2, "string or vector");
    if (comptime is_windows) return l.raiseFmt("sendfds is not available on Windows", .{});
    var fds: [max_fds]posix.fd_t = undefined;
    const n = try checkFds(l, 3, &fds);
    var data = try network.checkData(l, 2);
    if (data.len == 0) return aux.argError(l, 2, "a stream carries descriptors with at least one byte", .{});
    const h = s.stream.socket.handle;
    // The descriptors go with the first part. A send that waited after it
    // continues with the bytes that remain.
    var total: usize = sched.progress(l);
    while (total < data.len) {
        const r = if (total == 0) sendOnce(h, data, fds[0..n], null) else network.trySend(l, s, data[total..]);
        switch (r) {
            .n => |got| {
                total += got;
                sched.opDone(l);
            },
            .again => {
                try sched.saveProgress(l, total);
                try network.awaitIo(l, h, .write, s.timeout_ms, "send");
                try network.stillOpen(l, s);
                data = try network.checkData(l, 2);
                if (total > data.len) return l.raiseFmt("the vector shrank while it was being sent", .{});
            },
            .fail => |e| return fail(l, "send", .{}, e),
        }
    }
    return aux.retInt(l, @intCast(data.len));
}

/// sock:takefds(n): takes at most `n` of the received descriptors, all of
/// them by default, as a table of fd handles.
fn socketTakefds(l: *Thread) Error!u32 {
    const s = try checkUnixSocket(l, 1);
    const extra = s.unix.?;
    var n: usize = extra.fds.items.len;
    if (l.hasArg(2) and !l.arg(2).isNil()) {
        const want = try aux.checkInt(l, 2);
        if (want < 0) return aux.argError(l, 2, "count must not be negative", .{});
        n = @min(n, @as(usize, @intCast(want)));
    }
    try pushFdTable(l, &extra.fds, n);
    return 1;
}

fn socketGetpeercred(l: *Thread) Error!u32 {
    const s = try checkUnixSocket(l, 1);
    return pushPeercred(l, s.stream.socket.handle);
}

const ucred = extern struct { pid: i32, uid: u32, gid: u32 };

/// The `struct xucred` that LOCAL_PEERCRED fills on FreeBSD. The first
/// group is the effective group, and `cr_pid` holds the process.
const xucred = extern struct {
    version: c_uint,
    uid: u32,
    ngroups: c_short,
    groups: [16]u32,
    pid: extern union { unused: ?*anyopaque, pid: i32 },
};
extern "c" fn getpeereid(fd: c_int, uid: *u32, gid: *u32) c_int;

/// Pushes the process, user, and group of the peer of `h`.
fn pushPeercred(l: *Thread, h: Handle) Error!u32 {
    if (comptime is_windows) return l.raiseFmt("getpeercred is not available on Windows", .{});
    var pid: i64 = 0;
    var uid: i64 = 0;
    var gid: i64 = 0;
    if (comptime is_linux) {
        var cred: ucred = undefined;
        var len: posix.socklen_t = @sizeOf(ucred);
        switch (posix.errno(posix.system.getsockopt(h, posix.SOL.SOCKET, posix.SO.PEERCRED, std.mem.asBytes(&cred), &len))) {
            .SUCCESS => {},
            else => |e| return fail(l, "getpeercred", .{}, errnoError(e)),
        }
        pid = cred.pid;
        uid = cred.uid;
        gid = cred.gid;
    } else if (comptime builtin.os.tag == .freebsd) {
        var cred: xucred = undefined;
        var len: posix.socklen_t = @sizeOf(xucred);
        // LOCAL_PEERCRED of the level SOL_LOCAL.
        switch (posix.errno(posix.system.getsockopt(h, 0, 1, std.mem.asBytes(&cred), &len))) {
            .SUCCESS => {},
            else => |e| return fail(l, "getpeercred", .{}, errnoError(e)),
        }
        pid = cred.pid.pid;
        uid = cred.uid;
        gid = cred.groups[0];
    } else {
        var u: u32 = 0;
        var g: u32 = 0;
        if (getpeereid(h, &u, &g) != 0) return fail(l, "getpeercred", .{}, errnoError(posix.errno(-1)));
        uid = u;
        gid = g;
        // LOCAL_PEERPID of the level SOL_LOCAL on macOS.
        var p: c_int = 0;
        var len: posix.socklen_t = @sizeOf(c_int);
        if (posix.errno(posix.system.getsockopt(h, 0, 2, std.mem.asBytes(&p), &len)) == .SUCCESS) pid = p;
    }
    try l.push(Value.int(pid));
    try l.push(Value.int(uid));
    try l.push(Value.int(gid));
    return 3;
}

// ---------------------------------------------------------------------
// Servers

fn checkServer(l: *Thread, i: u32) Error!*Server {
    const s = network.toObject(l, Server, server_name, l.arg(i)) orelse return aux.typeError(l, i, server_name);
    if (s.closed) return l.raiseFmt("attempt to use a closed server", .{});
    return s;
}

fn acceptHandle(h: Handle) union(enum) { ok: Handle, again, fail: anyerror } {
    if (comptime is_windows) {
        const s = win.accept(win.of(h), null, null);
        if (s == win.invalid) return if (win.wouldBlock()) .again else .{ .fail = win.lastError() };
        const nh = win.toHandle(s);
        setNonblockingHandle(nh);
        return .{ .ok = nh };
    }
    while (true) {
        const rc = if (comptime is_linux)
            c.accept4(h, null, null, posix.SOCK.CLOEXEC)
        else
            posix.system.accept(h, null, null);
        switch (posix.errno(rc)) {
            .SUCCESS => {
                const fd: posix.fd_t = @intCast(rc);
                prepare(fd);
                return .{ .ok = fd };
            },
            .INTR, .CONNABORTED => continue,
            .AGAIN => return .again,
            else => |e| return .{ .fail = errnoError(e) },
        }
    }
}

fn serverAccept(l: *Thread) Error!u32 {
    const s = try checkServer(l, 1);
    while (true) {
        switch (acceptHandle(s.handle)) {
            .ok => |h| {
                sched.opDone(l);
                switch (s.kind) {
                    .stream => _ = try newUnixSocket(l, h),
                    else => _ = try newPacket(l, .{ .handle = h, .kind = s.kind, .connected = true }),
                }
                return 1;
            },
            .again => {
                try network.awaitIo(l, s.handle, .read, s.timeout_ms, "accept");
                if (s.closed) return l.raiseFmt("attempt to use a closed server", .{});
            },
            .fail => |e| return fail(l, "accept", .{}, e),
        }
    }
}

fn closeServer(g: *state.Global, s: *Server) void {
    if (s.closed) return;
    sched.forget(g, s.handle);
    closeHandle(s.handle);
    s.closed = true;
    if (s.path) |p| {
        unlinkPath(g, p);
        g.gpa.free(p);
        s.path = null;
    }
}

fn serverClose(l: *Thread) Error!u32 {
    const s = network.toObject(l, Server, server_name, l.arg(1)) orelse return aux.typeError(l, 1, server_name);
    closeServer(l.g, s);
    return 0;
}

fn serverGc(l: *Thread) Error!u32 {
    if (network.toObject(l, Server, server_name, l.arg(1))) |s| closeServer(l.g, s);
    return 0;
}

fn serverSettimeout(l: *Thread) Error!u32 {
    const s = try checkServer(l, 1);
    s.timeout_ms = try network.timeoutArg(l, 2);
    return 0;
}

fn serverGetsockname(l: *Thread) Error!u32 {
    const s = try checkServer(l, 1);
    return pushName(l, s.handle, false);
}

fn serverTostring(l: *Thread) Error!u32 {
    const s = network.toObject(l, Server, server_name, l.arg(1)) orelse return aux.typeError(l, 1, server_name);
    return network.objectTostring(l, "unixserver", s.closed);
}

// ---------------------------------------------------------------------
// Datagram and seqpacket sockets

fn checkPacket(l: *Thread, i: u32) Error!*Packet {
    const s = network.toObject(l, Packet, packet_name, l.arg(i)) orelse return aux.typeError(l, i, packet_name);
    if (s.closed) return l.raiseFmt("attempt to use a closed socket", .{});
    return s;
}

/// Sends one message, waiting while the socket cannot take it. A
/// datagram socket without a peer learns nothing from the poller about
/// the queue of its destination, so it retries a full queue every few
/// milliseconds until its timeout runs out.
fn sendMessage(l: *Thread, s: *Packet, data_arg: u32, fds: []const posix.fd_t, dest: ?*const Addr, comptime what: []const u8) Error!u32 {
    while (true) {
        const data = try network.checkData(l, data_arg);
        switch (sendOnce(s.handle, data, fds, dest)) {
            .n => {
                sched.opDone(l);
                return aux.retInt(l, @intCast(data.len));
            },
            .again => {
                if (s.timeout_ms == 0) return network.raiseFail(l, "timeout", 0, what ++ " timeout", .{});
                if (dest != null) {
                    const tries = sched.progress(l) + 1;
                    if (s.timeout_ms > 0 and tries * retry_ms > s.timeout_ms) return network.raiseFail(l, "timeout", 0, what ++ " timeout", .{});
                    try sched.saveProgress(l, tries);
                    try sched.waitNotifyFor(l, retry_ms);
                } else try network.awaitIo(l, s.handle, .write, s.timeout_ms, what);
                if (s.closed) return l.raiseFmt("attempt to use a closed socket", .{});
            },
            .fail => |e| return fail(l, what, .{}, e),
        }
    }
}

/// sock:send(data, fds): sends one message to the peer of the socket.
fn packetSend(l: *Thread) Error!u32 {
    const s = try checkPacket(l, 1);
    _ = try network.checkData(l, 2);
    var fds: [max_fds]posix.fd_t = undefined;
    const n = try checkFds(l, 3, &fds);
    if (!s.connected) return l.raiseFmt("send: the socket has no peer, so it sends with sendto", .{});
    return sendMessage(l, s, 2, fds[0..n], null, "send");
}

/// sock:sendto(data, path, fds): sends one datagram to `path`.
fn packetSendto(l: *Thread) Error!u32 {
    const s = try checkPacket(l, 1);
    _ = try network.checkData(l, 2);
    const path = try aux.checkBytes(l, 3);
    var fds: [max_fds]posix.fd_t = undefined;
    const n = try checkFds(l, 4, &fds);
    if (s.kind != .datagram) return l.raiseFmt("sendto: a seqpacket socket sends to its peer with send", .{});
    const a = try makeAddr(l, path, 3);
    try pledge.require(l, "network:unix", path);
    return sendMessage(l, s, 2, fds[0..n], &a, "sendto");
}

/// sock:receive(size): one message as a vector, the path of its sender or
/// nil, and the table of the descriptors that came with it or nil.
fn packetReceive(l: *Thread) Error!u32 {
    const s = try checkPacket(l, 1);
    const size = try aux.optInt(l, 2, default_size);
    if (size <= 0 or size > max_size) return l.raiseFmt("invalid receive size: {d}", .{size});
    const gpa = l.g.gpa;
    const buf = gpa.alloc(u8, @intCast(size)) catch return l.raiseMem();
    defer gpa.free(buf);
    var fds: std.ArrayList(posix.fd_t) = .empty;
    // Descriptors of a message that the call does not return close here,
    // so a message that an error discards leaks none.
    defer {
        for (fds.items) |fd| closeFd(fd);
        fds.deinit(gpa);
    }
    var sa: SockaddrUn = std.mem.zeroes(SockaddrUn);
    while (true) {
        switch (recvOnce(gpa, s.handle, buf, &sa, &fds)) {
            .ok => |r| {
                sched.opDone(l);
                // A message whose descriptors do not fit in memory leaves
                // none of them open.
                try l.ensure(3);
                try l.push(Value.obj(.vector, try vector.newVector(l, buf[0..@min(r.n, buf.len)])));
                var name_buf: [@sizeOf(SockaddrUn) + 1]u8 = undefined;
                if (addrPath(&sa, r.namelen, &name_buf)) |p| try l.push(try l.newStringValue(p)) else try l.push(.nil);
                if (fds.items.len > 0) try pushFdTable(l, &fds, fds.items.len) else try l.push(.nil);
                return 3;
            },
            .again => {
                try network.awaitIo(l, s.handle, .read, s.timeout_ms, "receive");
                if (s.closed) return l.raiseFmt("attempt to use a closed socket", .{});
            },
            .fail => |e| return fail(l, "receive", .{}, e),
        }
    }
}

fn closePacket(g: *state.Global, s: *Packet) void {
    if (s.closed) return;
    sched.forget(g, s.handle);
    closeHandle(s.handle);
    s.closed = true;
    if (s.path) |p| {
        unlinkPath(g, p);
        g.gpa.free(p);
        s.path = null;
    }
}

fn packetClose(l: *Thread) Error!u32 {
    const s = network.toObject(l, Packet, packet_name, l.arg(1)) orelse return aux.typeError(l, 1, packet_name);
    closePacket(l.g, s);
    return 0;
}

fn packetGc(l: *Thread) Error!u32 {
    if (network.toObject(l, Packet, packet_name, l.arg(1))) |s| closePacket(l.g, s);
    return 0;
}

fn packetSettimeout(l: *Thread) Error!u32 {
    const s = try checkPacket(l, 1);
    s.timeout_ms = try network.timeoutArg(l, 2);
    return 0;
}

fn packetGetsockname(l: *Thread) Error!u32 {
    const s = try checkPacket(l, 1);
    return pushName(l, s.handle, false);
}

fn packetGetpeername(l: *Thread) Error!u32 {
    const s = try checkPacket(l, 1);
    return pushName(l, s.handle, true);
}

fn packetGetpeercred(l: *Thread) Error!u32 {
    const s = try checkPacket(l, 1);
    return pushPeercred(l, s.handle);
}

fn packetTostring(l: *Thread) Error!u32 {
    const s = network.toObject(l, Packet, packet_name, l.arg(1)) orelse return aux.typeError(l, 1, packet_name);
    return network.objectTostring(l, "unixpacket", s.closed);
}

// ---------------------------------------------------------------------
// fd handles

fn checkFdHandle(l: *Thread, i: u32) Error!*FdHandle {
    const h = network.toObject(l, FdHandle, fd_name, l.arg(i)) orelse return aux.typeError(l, i, fd_name);
    if (h.closed) return l.raiseFmt("attempt to use a closed fd handle", .{});
    return h;
}

fn fdFileno(l: *Thread) Error!u32 {
    const h = try checkFdHandle(l, 1);
    if (comptime is_windows) return l.raiseFmt("fd handles are not available on Windows", .{});
    return aux.retInt(l, h.fd);
}

fn fdClose(l: *Thread) Error!u32 {
    const h = network.toObject(l, FdHandle, fd_name, l.arg(1)) orelse return aux.typeError(l, 1, fd_name);
    if (!h.closed) {
        closeFd(h.fd);
        h.closed = true;
    }
    return 0;
}

fn fdGc(l: *Thread) Error!u32 {
    return fdClose(l);
}

/// h:socket(): the socket that the descriptor holds, which takes it over
/// from the handle.
fn fdSocket(l: *Thread) Error!u32 {
    const h = try checkFdHandle(l, 1);
    var taken = false;
    wrapFd(l, h.fd, "socket", &taken) catch |e| {
        if (taken) h.closed = true;
        return e;
    };
    h.closed = true;
    return 1;
}

/// h:file(mode): an open file over the descriptor, which takes it over
/// from the handle.
fn fdFile(l: *Thread) Error!u32 {
    const h = try checkFdHandle(l, 1);
    const mode = (try aux.optString(l, 2, "r")).?;
    const readable = if (std.mem.eql(u8, mode, "r")) true else if (std.mem.eql(u8, mode, "w")) false else return aux.argError(l, 2, "invalid mode '{s}'", .{mode});
    const file: std.Io.File = .{ .handle = h.fd, .flags = .{ .nonblocking = false } };
    try l.push(try io_lib.newPipeHandle(l, file, readable, false));
    h.closed = true;
    return 1;
}

fn fdTostring(l: *Thread) Error!u32 {
    const h = network.toObject(l, FdHandle, fd_name, l.arg(1)) orelse return aux.typeError(l, 1, fd_name);
    if (h.closed) return aux.retStr(l, "fd (closed)");
    if (comptime is_windows) return aux.retStr(l, "fd");
    var buf: [32]u8 = undefined;
    return aux.retStr(l, std.fmt.bufPrint(&buf, "fd {d}", .{h.fd}) catch "fd");
}

// ---------------------------------------------------------------------
// network.fromfd

/// Wraps the socket descriptor `fd` and pushes the object of its family
/// and type. Every failure leaves the descriptor open.
fn wrapFd(l: *Thread, fd: posix.fd_t, comptime what: []const u8, taken: *bool) Error!void {
    if (comptime is_windows) return l.raiseFmt(what ++ " is not available on Windows", .{});
    var stype: c_int = 0;
    var len: posix.socklen_t = @sizeOf(c_int);
    switch (posix.errno(posix.system.getsockopt(fd, posix.SOL.SOCKET, posix.SO.TYPE, std.mem.asBytes(&stype), &len))) {
        .SUCCESS => {},
        .NOTSOCK => return l.raiseFmt(what ++ ": descriptor {d} is not a socket", .{fd}),
        .BADF => return l.raiseFmt(what ++ ": descriptor {d} is not open", .{fd}),
        else => |e| return l.raiseFmt(what ++ ": descriptor {d}: {s}", .{ fd, errText(errnoError(e)) }),
    }
    var listening: c_int = 0;
    len = @sizeOf(c_int);
    _ = posix.system.getsockopt(fd, posix.SOL.SOCKET, posix.SO.ACCEPTCONN, std.mem.asBytes(&listening), &len);
    var storage: std.Io.Threaded.PosixAddress = undefined;
    var alen: posix.socklen_t = @sizeOf(std.Io.Threaded.PosixAddress);
    if (posix.errno(posix.system.getsockname(fd, &storage.any, &alen)) != .SUCCESS) return l.raiseFmt(what ++ ": descriptor {d} has no address", .{fd});
    const st: u32 = @intCast(stype);
    // The object owns the descriptor from now on, and closes it when it
    // cannot be made. No child that the program starts inherits it.
    taken.* = true;
    _ = posix.system.fcntl(fd, posix.F.SETFD, @as(c_int, posix.FD_CLOEXEC));
    switch (storage.any.family) {
        posix.AF.UNIX => {
            const kind: Kind = if (st == posix.SOCK.STREAM) .stream else if (st == posix.SOCK.DGRAM) .datagram else if (st == posix.SOCK.SEQPACKET) .seqpacket else {
                taken.* = false;
                return l.raiseFmt(what ++ ": descriptor {d} has an unknown socket type", .{fd});
            };
            network.setNonblocking(fd, true);
            network.noSigpipe(fd);
            return wrapUnix(l, fd, kind, listening != 0);
        },
        posix.AF.INET, posix.AF.INET6 => {
            if (st != posix.SOCK.STREAM and st != posix.SOCK.DGRAM) {
                taken.* = false;
                return l.raiseFmt(what ++ ": descriptor {d} has an unknown socket type", .{fd});
            }
            return network.wrapIp(l, fd, std.Io.Threaded.addressFromPosix(&storage), st == posix.SOCK.STREAM, listening != 0);
        },
        else => {
            taken.* = false;
            return l.raiseFmt(what ++ ": descriptor {d} is a socket of an unknown family", .{fd});
        },
    }
}

/// network.fromfd(n): the socket that descriptor `n` holds, such as one
/// that a service manager passed with LISTEN_FDS.
pub fn fromfd(l: *Thread) Error!u32 {
    const n = try aux.checkInt(l, 1);
    if (n < 0 or n > std.math.maxInt(i32)) return aux.argError(l, 1, "descriptor out of range", .{});
    var buf: [24]u8 = undefined;
    try pledge.require(l, "network:fd", std.fmt.bufPrint(&buf, "{d}", .{n}) catch unreachable);
    if (comptime is_windows) return l.raiseFmt("fromfd is not available on Windows", .{});
    var taken = false;
    try wrapFd(l, @intCast(n), "fromfd", &taken);
    return 1;
}
