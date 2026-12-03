//! The `io` library. File handles are userdata. Regular files and block
//! devices use positional reads and writes with a position kept in the
//! handle, so seeking is exact. Every other handle is a stream: pipes,
//! character devices such as terminals, FIFOs, sockets, and the standard
//! files read and write in order on their descriptor and cannot seek.
//!
//! Text mode reads strings and validates them as WTF-8 (counts in `read`
//! are characters). Binary mode ("b" in the mode string) reads vectors
//! and counts bytes (spec/design/strings.md).

const std = @import("std");
const builtin = @import("builtin");
const value = @import("../vm/value.zig");
const object = @import("../vm/object.zig");
const state = @import("../vm/state.zig");
const gc = @import("../vm/gc.zig");
const ops = @import("../vm/ops.zig");
const wtf8 = @import("../vm/wtf8.zig");
const aux = @import("auxlib.zig");
const shell = @import("shell.zig");
const sched = @import("../vm/sched.zig");
const out = @import("out.zig");
const term = @import("term.zig");
const vector = @import("vector.zig");
const lexer = @import("../syntax/lexer.zig");
const Value = value.Value;
const Thread = state.Thread;
const Error = state.Error;
const Userdata = object.Userdata;
const String = object.String;
const Table = object.Table;

/// `file` reads and writes at the position of the handle. `stream` reads
/// and writes in order, for pipes, devices, and FIFOs.
const Kind = enum { file, stream, stdin, stdout, stderr };

pub const Handle = struct {
    file: std.Io.File,
    kind: Kind,
    closed: bool = false,
    readable: bool,
    writable: bool,
    append: bool = false,
    binary: bool = false,
    lossy: bool = false,
    pos: u64 = 0,
    /// Read-ahead buffer for streaming inputs and line reads.
    rbuf: std.ArrayList(u8) = .empty,
    rstart: usize = 0,
    eof: bool = false,
    /// The error of the read that the system last refused, which
    /// `file:read` returns as a result while the lines iterators raise it.
    read_err: ?anyerror = null,
    child: ?std.process.Child = null,
    /// A pipe end of `os.spawn` in non-blocking mode, whose reads and
    /// writes wait through the scheduler.
    nonblock: bool = false,
    /// The buffering mode that `setvbuf` sets. A handle starts writing
    /// each call through at once, and the standard output keeps its own
    /// buffer in `out.zig`.
    wmode: out.Out.Mode = .no,
    /// The size of the write buffer.
    wlimit: usize = 1 << 16,
    /// Output that waits for a flush, and the position in a file where it
    /// starts.
    wbuf: std.ArrayList(u8) = .empty,
    wstart: u64 = 0,
    /// The error of a flush that no call has reported yet.
    werr: ?anyerror = null,
};

const handle_name = "FILE*";

pub fn open(l: *Thread) Error!void {
    const io_t = try l.newTable(0, 16);
    try aux.setFuncs(l, io_t, .fields, "io", &.{
        .{ .name = "open", .func = ioOpen },
        .{ .name = "close", .func = ioClose },
        .{ .name = "read", .func = ioRead },
        .{ .name = "write", .func = ioWrite },
        .{ .name = "flush", .func = ioFlush },
        .{ .name = "lines", .func = ioLines },
        .{ .name = "input", .func = ioInput },
        .{ .name = "output", .func = ioOutput },
        .{ .name = "type", .func = ioType },
        .{ .name = "popen", .func = ioPopen },
        .{ .name = "tmpfile", .func = ioTmpfile },
    });
    const mt = try l.newTable(0, 8);
    const methods = try aux.newLib(l, .methods, ":io.file", &.{
        .{ .name = "close", .func = fClose },
        .{ .name = "flush", .func = fFlush },
        .{ .name = "isatty", .func = fIsatty },
        .{ .name = "lines", .func = fLines },
        .{ .name = "read", .func = fRead },
        .{ .name = "readbytes", .func = fReadBytes },
        .{ .name = "seek", .func = fSeek },
        .{ .name = "setraw", .func = fSetraw },
        .{ .name = "setvbuf", .func = fSetvbuf },
        .{ .name = "sync", .func = fSync },
        .{ .name = "write", .func = fWrite },
    });
    try aux.setField(l, mt, "__index", Value.obj(.table, methods));
    try aux.setField(l, mt, "__name", try l.newStringValue(handle_name));
    try aux.setField(l, mt, "__tostring", try aux.native(l, fToString, "tostring"));
    try aux.setField(l, mt, "__gc", try aux.native(l, fGc, "gc"));
    try aux.setField(l, mt, "__close", try aux.native(l, fGc, "close"));
    try aux.lockMetatable(l, mt);
    aux.freeze(methods);
    // The registry roots the metatable, and the extension map records it
    // for fast lookup.
    const g = l.g;
    try aux.setField(l, g.registry.as(Table), "io.mt", Value.obj(.table, mt));
    g.ext.put(g.gpa, "io.mt", mt) catch return l.raiseMem();
    const stdin = try newHandle(l, .{ .file = std.Io.File.stdin(), .kind = .stdin, .readable = true, .writable = false });
    const stdout = try newHandle(l, .{ .file = std.Io.File.stdout(), .kind = .stdout, .readable = false, .writable = true });
    const stderr = try newHandle(l, .{ .file = std.Io.File.stderr(), .kind = .stderr, .readable = false, .writable = true });
    try aux.setField(l, io_t, "stdin", stdin);
    try aux.setField(l, io_t, "stdout", stdout);
    try aux.setField(l, io_t, "stderr", stderr);
    try setDefault(l, "io.input", stdin);
    try setDefault(l, "io.output", stdout);
    if (@import("build_options").sqlite) try @import("sqlite.zig").register(l, io_t);
    try aux.setGlobal(l, "io", Value.obj(.table, io_t));
    out.flush_pending = flushPending;
}

fn setDefault(l: *Thread, key: []const u8, v: Value) Error!void {
    try aux.setField(l, l.g.registry.as(Table), key, v);
}

fn getDefault(l: *Thread, key: []const u8) Error!Value {
    return aux.getField(l, l.g.registry.as(Table), key);
}

fn newHandle(l: *Thread, h: Handle) Error!Value {
    const g = l.g;
    const u = gc.alloc(g, Userdata, .userdata, Userdata.allocSize(@sizeOf(Handle), 0)) catch return l.raiseMem();
    u.size = @sizeOf(Handle);
    u.nuser = 0;
    const mt: *Table = @ptrCast(@alignCast(g.ext.get("io.mt").?));
    u.metatable = mt;
    const hp: *Handle = @ptrCast(@alignCast(u.data()));
    hp.* = h;
    // The collector closes files and pipes, and frees the read buffer of
    // every handle, the standard ones included.
    try @import("base.zig").registerFinalizer(l, &u.hdr, mt);
    return Value.obj(.userdata, u);
}

pub fn toHandle(l: *Thread, v: Value) ?*Handle {
    if (v.tag != .userdata) return null;
    const u = v.as(Userdata);
    const mt: *Table = @ptrCast(@alignCast(l.g.ext.get("io.mt").?));
    if (u.metatable != mt) return null;
    return @ptrCast(@alignCast(u.data()));
}

fn checkHandle(l: *Thread, i: u32) Error!*Handle {
    const h = toHandle(l, l.arg(i)) orelse return aux.typeError(l, i, handle_name);
    if (h.closed) return l.raiseFmt("attempt to use a closed file", .{});
    return h;
}

// ---------------------------------------------------------------------
// Low-level reading

/// Ensures at least `n` unread bytes are buffered, or EOF. Returns the
/// number available.
fn fill(l: *Thread, h: *Handle, n: usize) Error!usize {
    const gpa = l.g.gpa;
    if (h.kind == .stdin) out.flushAll(l.g);
    if (h.wbuf.items.len > 0) if (flushHandle(l.g, h)) |e| return readError(l, h, e);
    while (h.rbuf.items.len - h.rstart < n and !h.eof) {
        if (h.rstart > 0 and h.rstart == h.rbuf.items.len) {
            h.rbuf.clearRetainingCapacity();
            h.rstart = 0;
        }
        const old = h.rbuf.items.len;
        h.rbuf.ensureUnusedCapacity(gpa, 64 * 1024) catch return l.raiseMem();
        var dst = h.rbuf.unusedCapacitySlice();
        if (comptime builtin.os.tag == .windows) if (h.nonblock) {
            // Windows pipes cannot be polled, so a pipe of `os.spawn` looks
            // at what it holds and lets the other coroutines run while it
            // is empty.
            switch (winpipe.available(h.file.handle)) {
                .bytes => |ready| dst = dst[0..@min(dst.len, ready)],
                .ended => {
                    h.eof = true;
                    break;
                },
                .empty => {
                    try sched.waitNotifyFor(l, winpipe.poll_ms);
                    // Another coroutine ran during the wait.
                    if (h.closed) return l.raiseFmt("attempt to use a closed file", .{});
                    continue;
                },
            }
        };
        var bufs = [_][]u8{dst};
        const got = switch (h.kind) {
            .file => h.file.readPositional(l.g.io, &bufs, h.pos + (old - h.rstart)) catch |e| return readError(l, h, e),
            else => h.file.readStreaming(l.g.io, &bufs) catch |e| switch (e) {
                error.EndOfStream => 0,
                error.WouldBlock => {
                    // The bytes read so far stay in the buffer, so the
                    // native that runs again after the wait finds them.
                    _ = try sched.waitIo(l, h.file.handle, .read, -1);
                    // Another coroutine ran during the wait, and a close
                    // there frees the buffers.
                    if (h.closed) return l.raiseFmt("attempt to use a closed file", .{});
                    continue;
                },
                else => |x| return readError(l, h, x),
            },
        };
        if (got == 0) h.eof = true;
        h.rbuf.items.len = old + got;
    }
    return h.rbuf.items.len - h.rstart;
}

fn consume(h: *Handle, n: usize) void {
    h.rstart += n;
    if (h.kind == .file) h.pos += n;
}

fn pending(h: *Handle) []const u8 {
    return h.rbuf.items[h.rstart..];
}

/// Raises the error of a read that the system refused, and records it on
/// the handle for `doRead`.
fn readError(l: *Thread, h: *Handle, e: anyerror) Error {
    h.read_err = e;
    return ioError(l, e);
}

fn ioError(l: *Thread, e: anyerror) Error {
    return l.raiseFmt("{s}", .{@import("os.zig").errnoOf(e).msg});
}

/// Returns `nil`, the message, and the error number of a write, a flush,
/// or a sync that the system refused, as Lua does.
fn ioFail(l: *Thread, e: anyerror) Error!u32 {
    const info = @import("os.zig").errnoOf(e);
    try l.push(.nil);
    try l.push(try l.newStringValue(info.msg));
    try l.push(Value.int(info.errno));
    return 3;
}

/// Wraps read bytes as a string (text mode, validated) or vector.
fn wrap(l: *Thread, h: *Handle, bytes: []const u8) Error!Value {
    if (h.binary) return Value.obj(.vector, try vector.newVector(l, bytes));
    const a = wtf8.analyze(bytes);
    if (a.valid) return Value.obj(.string, state.newStringKnown(l.g, bytes, a.ascii, a.chars) catch return l.raiseMem());
    if (!h.lossy) return l.raiseFmt("invalid UTF-8 in input at byte {d} (open the file with {{ lossy = true }} or in binary mode)", .{a.error_offset + 1});
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(l.g.gpa);
    wtf8.appendLossy(l.g.gpa, &buf, bytes) catch return l.raiseMem();
    return l.newStringValue(buf.items);
}

fn readLine(l: *Thread, h: *Handle, keep_nl: bool) Error!?Value {
    var scanned: usize = 0;
    while (true) {
        const avail = pending(h);
        if (std.mem.indexOfScalarPos(u8, avail, scanned, '\n')) |nl| {
            const line = avail[0..if (keep_nl) nl + 1 else nl];
            const v = try wrap(l, h, line);
            consume(h, nl + 1);
            return v;
        }
        scanned = avail.len;
        if (h.eof) break;
        _ = try fill(l, h, avail.len + 1);
        if (pending(h).len == avail.len) break;
    }
    const rest = pending(h);
    if (rest.len == 0) return null;
    const v = try wrap(l, h, rest);
    consume(h, rest.len);
    return v;
}

fn readAll(l: *Thread, h: *Handle) Error!Value {
    while (!h.eof) _ = try fill(l, h, pending(h).len + 64 * 1024);
    const rest = pending(h);
    const v = try wrap(l, h, rest);
    consume(h, rest.len);
    return v;
}

/// Reads `n` characters (text) or bytes (binary).
fn readCount(l: *Thread, h: *Handle, n: usize) Error!?Value {
    if (n == 0) {
        if (try fill(l, h, 1) == 0) return null;
        return try wrap(l, h, "");
    }
    if (h.binary) {
        const got = try fill(l, h, n);
        if (got == 0) return null;
        const take = @min(got, n);
        const v = try wrap(l, h, pending(h)[0..take]);
        consume(h, take);
        return v;
    }
    // Text: count whole characters.
    var bytes: usize = 0;
    var chars: usize = 0;
    // Each character waits only for its own bytes, so a terminal or a
    // pipe returns a character as soon as it arrives.
    while (chars < n) {
        if (try fill(l, h, bytes + 1) <= bytes) break;
        const len = wtf8.seqLen(pending(h)[bytes]);
        const got = try fill(l, h, bytes + len);
        if (bytes + len > got) {
            bytes = got;
            break;
        }
        bytes += len;
        chars += 1;
    }
    if (bytes == 0) return null;
    const v = try wrap(l, h, pending(h)[0..bytes]);
    consume(h, bytes);
    return v;
}

fn readNumber(l: *Thread, h: *Handle) Error!?Value {
    // Skip whitespace, then take the longest numeral prefix.
    while (true) {
        if (try fill(l, h, 1) == 0) return null;
        const c = pending(h)[0];
        if (c == ' ' or c == '\t' or c == '\n' or c == '\r' or c == 0x0b or c == 0x0c) consume(h, 1) else break;
    }
    var n: usize = 0;
    while (n < 200) {
        if (try fill(l, h, n + 1) <= n) break;
        const c = pending(h)[n];
        if (std.ascii.isAlphanumeric(c) or c == '.' or c == '+' or c == '-' or c == '_') n += 1 else break;
    }
    const text = pending(h)[0..n];
    const num = lexer.parseNumber(text);
    consume(h, n);
    if (num) |x| return switch (x) {
        .integer => |i| Value.int(i),
        .float => |f| Value.float(f),
    };
    return null;
}

/// Reads the formats from argument `first` on. A read that the system
/// refuses returns `nil`, the message, and the number of the error, as in
/// Lua, in place of every result.
fn doRead(l: *Thread, h: *Handle, first: u32) Error!u32 {
    h.read_err = null;
    return readFormats(l, h, first) catch |e| {
        if (h.read_err) |re| {
            h.read_err = null;
            return ioFail(l, re);
        }
        return e;
    };
}

fn readFormats(l: *Thread, h: *Handle, first: u32) Error!u32 {
    if (!h.readable) return failResult(l, "file not opened for reading");
    const nargs = l.argCount();
    if (nargs < first) {
        const v = (try readLine(l, h, false)) orelse return aux.retNil(l);
        return aux.ret(l, v);
    }
    var i = first;
    var count: u32 = 0;
    while (i <= nargs) : (i += 1) {
        const fmt = l.arg(i);
        var v: ?Value = null;
        if (fmt.tag == .integer or fmt.tag == .float) {
            const n = try aux.checkInt(l, i);
            v = try readCount(l, h, @intCast(@max(n, 0)));
        } else {
            var f = try aux.checkBytes(l, i);
            if (f.len > 0 and f[0] == '*') f = f[1..];
            if (f.len == 0) return aux.argError(l, i, "invalid format", .{});
            v = switch (f[0]) {
                'n' => try readNumber(l, h),
                'l' => try readLine(l, h, false),
                'L' => try readLine(l, h, true),
                'a' => try readAll(l, h),
                else => return aux.argError(l, i, "invalid format", .{}),
            };
        }
        if (v) |x| {
            try l.push(x);
            count += 1;
        } else {
            try l.push(.nil);
            return count + 1;
        }
    }
    return count;
}

fn failResult(l: *Thread, msg: []const u8) Error!u32 {
    try l.push(.nil);
    try l.push(try l.newStringValue(msg));
    try l.push(Value.int(0));
    return 3;
}

// ---------------------------------------------------------------------
// Writing

fn doWrite(l: *Thread, h: *Handle, first: u32, self: Value) Error!u32 {
    if (!h.writable) return failResult(l, "file not opened for writing");
    const nargs = l.argCount();
    var i = first;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(l.g.gpa);
    while (i <= nargs) : (i += 1) {
        const v = l.arg(i);
        if (v.tag == .vector) {
            buf.appendSlice(l.g.gpa, v.as(object.Vector).bytes.items) catch return l.raiseMem();
        } else if (v.tag == .string) {
            buf.appendSlice(l.g.gpa, v.as(String).bytes()) catch return l.raiseMem();
        } else if (v.isNumber()) {
            ops.numberToBuf(l.g.gpa, &buf, v) catch |err| return ops.raiseText(l, err);
        } else return aux.typeError(l, i, "string");
    }
    if (h.nonblock) {
        if (try writeWaiting(l, h, buf.items)) |e| return ioFail(l, e);
    } else if (writeBytes(l, h, buf.items)) |e| return ioFail(l, e);
    return aux.ret(l, self);
}

/// Writes `bytes` to the handle, or keeps them in its buffer as its mode
/// asks. Returns the error of a write that the system refused.
fn writeBytes(l: *Thread, h: *Handle, bytes: []const u8) ?anyerror {
    const g = l.g;
    if (h.kind == .stdout) {
        const o = out.stdout(g);
        o.write(g, bytes);
        return o.takeError();
    }
    if (h.werr) |e| {
        h.werr = null;
        return e;
    }
    // A device answers a write with new input, as a TPM answers a command,
    // so the end of the input it reported before no longer holds.
    if (h.kind == .stream) h.eof = false;
    if (h.wmode == .no or h.nonblock) {
        if (h.wbuf.items.len > 0) if (flushHandle(g, h)) |e| return e;
        return writeThrough(g, h, bytes);
    }
    if (h.wbuf.items.len + bytes.len > h.wlimit) if (flushHandle(g, h)) |e| return e;
    if (bytes.len >= h.wlimit) return writeThrough(g, h, bytes);
    if (h.wbuf.items.len == 0) {
        h.wstart = h.pos;
        out.stdout(g).pending.append(g.gpa, h) catch return error.OutOfMemory;
    }
    h.wbuf.appendSlice(g.gpa, bytes) catch {
        untrack(g, h);
        return error.OutOfMemory;
    };
    if (h.kind == .file) {
        h.pos += bytes.len;
        dropReadAhead(h);
    }
    if (h.wmode == .line and std.mem.indexOfScalar(u8, bytes, '\n') != null) return flushHandle(g, h);
    return null;
}

/// Writes `bytes` to the system at once.
fn writeThrough(g: *state.Global, h: *Handle, bytes: []const u8) ?anyerror {
    switch (h.kind) {
        .stdout => unreachable,
        .stderr => out.stderr(g, bytes),
        .file => {
            if (h.append) h.pos = h.file.length(g.io) catch h.pos;
            h.file.writePositionalAll(g.io, bytes, h.pos) catch |e| return e;
            h.pos += bytes.len;
            dropReadAhead(h);
        },
        else => h.file.writeStreamingAll(g.io, bytes) catch |e| return e,
    }
    return null;
}

/// Buffered read-ahead is stale after a write.
fn dropReadAhead(h: *Handle) void {
    h.rbuf.clearRetainingCapacity();
    h.rstart = 0;
    h.eof = false;
}

/// Writes the buffered output of a handle. Returns the error of a write
/// that the system refused, or the one an earlier flush recorded.
fn flushHandle(g: *state.Global, h: *Handle) ?anyerror {
    if (h.wbuf.items.len == 0) {
        defer h.werr = null;
        return h.werr;
    }
    untrack(g, h);
    defer h.wbuf.clearRetainingCapacity();
    const bytes = h.wbuf.items;
    switch (h.kind) {
        .stdout, .stdin => unreachable,
        .stderr => {
            out.flushStdout(g);
            out.writeStderr(g, bytes);
        },
        .file => {
            const at = if (h.append) h.file.length(g.io) catch h.wstart else h.wstart;
            h.file.writePositionalAll(g.io, bytes, at) catch |e| return e;
            if (h.append) h.pos = at + bytes.len;
        },
        .stream => h.file.writeStreamingAll(g.io, bytes) catch |e| return e,
    }
    return null;
}

/// Removes a handle from the list of handles with buffered output.
fn untrack(g: *state.Global, h: *Handle) void {
    const p = g.ext.get("out.stdout") orelse return;
    const o: *out.Out = @ptrCast(@alignCast(p));
    for (o.pending.items, 0..) |x, i| {
        if (x == @as(*anyopaque, h)) {
            _ = o.pending.swapRemove(i);
            return;
        }
    }
}

/// Flushes every handle with buffered output, for `out.flushAll`. A
/// refused write stays on its handle until a call on it reports it.
fn flushPending(g: *state.Global) void {
    const p = g.ext.get("out.stdout") orelse return;
    const o: *out.Out = @ptrCast(@alignCast(p));
    while (o.pending.items.len > 0) {
        const h: *Handle = @ptrCast(@alignCast(o.pending.items[o.pending.items.len - 1]));
        if (flushHandle(g, h)) |e| {
            if (h.werr == null) h.werr = e;
        }
    }
}

/// Writes all of `bytes` to a non-blocking pipe, waiting through the
/// scheduler while the pipe is full. The count already written survives a
/// suspension in the scheduler record of the thread.
fn writeWaiting(l: *Thread, h: *Handle, bytes: []const u8) Error!?anyerror {
    var done = sched.progress(l);
    while (done < bytes.len) {
        var chunk = bytes[done..];
        if (comptime builtin.os.tag == .windows) {
            const room = winpipe.room(h.file.handle);
            if (room == 0) {
                try sched.saveProgress(l, done);
                try sched.waitNotifyFor(l, winpipe.poll_ms);
                if (h.closed) return l.raiseFmt("attempt to use a closed file", .{});
                continue;
            }
            chunk = chunk[0..@min(chunk.len, room)];
        }
        const n = h.file.writeStreaming(l.g.io, &.{}, &.{chunk}, 1) catch |e| switch (e) {
            error.WouldBlock => {
                try sched.saveProgress(l, done);
                _ = try sched.waitIo(l, h.file.handle, .write, -1);
                if (h.closed) return l.raiseFmt("attempt to use a closed file", .{});
                continue;
            },
            else => |x| {
                if (l.task) |t| t.progress = 0;
                return @as(?anyerror, x);
            },
        };
        done += n;
    }
    if (l.task) |t| t.progress = 0;
    return null;
}

/// Polling the pipes of `os.spawn` on Windows, where the poller of the
/// scheduler takes sockets only.
const winpipe = if (builtin.os.tag == .windows) struct {
    const w = std.os.windows;
    const poll_ms = 5;
    extern "kernel32" fn PeekNamedPipe(pipe: w.HANDLE, buf: ?*anyopaque, size: w.DWORD, read: ?*w.DWORD, avail: ?*w.DWORD, left: ?*w.DWORD) callconv(.winapi) w.BOOL;
    const LocalInfo = extern struct {
        pipe_type: u32,
        configuration: u32,
        max_instances: u32,
        cur_instances: u32,
        inbound_quota: u32,
        read_available: u32,
        outbound_quota: u32,
        write_quota_available: u32,
        state: u32,
        end: u32,
    };
    extern "ntdll" fn NtQueryInformationFile(file: w.HANDLE, iosb: *w.IO_STATUS_BLOCK, info: *anyopaque, len: u32, class: u32) callconv(.winapi) w.NTSTATUS;

    fn available(h: w.HANDLE) union(enum) { bytes: usize, ended, empty } {
        var n: w.DWORD = 0;
        if (!PeekNamedPipe(h, null, 0, null, &n, null).toBool()) return .ended;
        return if (n > 0) .{ .bytes = n } else .empty;
    }

    /// The bytes a write can put in the pipe without blocking. A pipe
    /// whose state cannot be read reports room for one write, which then
    /// reports its own error. The quota that Windows reports shrinks by the
    /// size of a read pending on the other end, which `room` corrects.
    fn room(h: w.HANDLE) usize {
        var iosb: w.IO_STATUS_BLOCK = undefined;
        var info: LocalInfo = undefined;
        if (NtQueryInformationFile(h, &iosb, &info, @sizeOf(LocalInfo), 24) != .SUCCESS) return std.math.maxInt(usize);
        if (info.write_quota_available > 0) return info.write_quota_available;
        // A read that waits on the other end takes its size from the quota,
        // so an empty pipe without quota has a reader waiting in it, and a
        // write of at most the size of the buffer goes straight to it.
        if (info.read_available == 0) return @max(info.outbound_quota, 1);
        return 0;
    }
} else struct {};

/// A handle for one end of a pipe of `os.spawn`. The collector closes it.
pub fn newPipeHandle(l: *Thread, file: std.Io.File, readable: bool, nonblock: bool) Error!Value {
    return newHandle(l, .{ .file = file, .kind = .stream, .readable = readable, .writable = !readable, .nonblock = nonblock });
}

/// The file of an open io handle, or null for any other value.
pub fn fileOf(l: *Thread, v: Value) ?std.Io.File {
    const h = toHandle(l, v) orelse return null;
    if (h.closed) return null;
    if (h.wbuf.items.len > 0) if (flushHandle(l.g, h)) |e| {
        h.werr = e;
    };
    return h.file;
}

/// Closes an io handle of `os.spawn`, ignoring any other value.
pub fn closePipe(l: *Thread, v: Value) void {
    const h = toHandle(l, v) orelse return;
    if (h.closed) return;
    _ = flushHandle(l.g, h);
    h.closed = true;
    if (h.nonblock) sched.forget(l.g, h.file.handle);
    h.file.close(l.g.io);
    h.rbuf.deinit(l.g.gpa);
    h.wbuf.deinit(l.g.gpa);
}

// ---------------------------------------------------------------------
// Opening and closing

const ModeInfo = struct { read: bool, write: bool, append: bool, truncate: bool, create: bool, binary: bool };

fn parseMode(m: []const u8) ?ModeInfo {
    if (m.len == 0) return null;
    var mi: ModeInfo = .{ .read = false, .write = false, .append = false, .truncate = false, .create = false, .binary = false };
    switch (m[0]) {
        'r' => mi.read = true,
        'w' => {
            mi.write = true;
            mi.truncate = true;
            mi.create = true;
        },
        'a' => {
            mi.write = true;
            mi.append = true;
            mi.create = true;
        },
        else => return null,
    }
    var rest = m[1..];
    if (rest.len > 0 and rest[0] == '+') {
        mi.read = true;
        mi.write = true;
        rest = rest[1..];
    }
    if (rest.len > 0 and rest[0] == 'b') {
        mi.binary = true;
        rest = rest[1..];
    }
    if (rest.len != 0) return null;
    return mi;
}

pub fn openFile(l: *Thread, path: []const u8, mode: []const u8, lossy: bool) Error!?Value {
    const mi = parseMode(mode) orelse return l.raiseFmt("bad argument #2 to 'open' (invalid mode '{s}')", .{mode});
    const io = l.g.io;
    const cwd = std.Io.Dir.cwd();
    const file = blk: {
        if (mi.create) {
            break :blk cwd.createFile(io, path, .{ .read = mi.read, .truncate = mi.truncate }) catch |e| {
                const t = try errText(l, path, e);
                defer l.g.gpa.free(t);
                l.err = try l.newStringValue(t);
                return null;
            };
        }
        break :blk cwd.openFile(io, path, .{ .mode = if (mi.write) .read_write else .read_only }) catch |e| {
            const t = try errText(l, path, e);
            defer l.g.gpa.free(t);
            l.err = try l.newStringValue(t);
            return null;
        };
    };
    // Positional reads and writes need a file that seeks. A character
    // device, a FIFO, or a socket refuses them, so it reads and writes in
    // order as a pipe does.
    const kind: Kind = if (file.stat(io)) |st| switch (st.kind) {
        .file, .block_device => .file,
        else => .stream,
    } else |_| .file;
    var h: Handle = .{ .file = file, .kind = kind, .readable = mi.read, .writable = mi.write, .append = mi.append, .binary = mi.binary, .lossy = lossy };
    if (mi.append and kind == .file) h.pos = file.length(io) catch 0;
    return try newHandle(l, h);
}

fn errText(l: *Thread, path: []const u8, e: anyerror) Error![]const u8 {
    const what = switch (e) {
        error.FileNotFound => "No such file or directory",
        error.AccessDenied, error.PermissionDenied => "Permission denied",
        error.IsDir => "Is a directory",
        error.NotDir => "Not a directory",
        else => @errorName(e),
    };
    return std.fmt.allocPrint(l.g.gpa, "{s}: {s}", .{ path, what }) catch l.raiseMem();
}

fn ioOpen(l: *Thread) Error!u32 {
    const path = try aux.checkBytes(l, 1);
    const mode = (try aux.optString(l, 2, "r")).?;
    var lossy = false;
    if (l.arg(3).tag == .table) {
        lossy = (try aux.getField(l, l.arg(3).as(Table), "lossy")).truthy();
    }
    try checkOpen(l, path, mode);
    const r = try openFile(l, path, mode, lossy);
    if (r) |v| return aux.ret(l, v);
    const msg = l.err;
    try l.push(.nil);
    try l.push(msg);
    try l.push(Value.int(2));
    return 3;
}

fn closeHandle(l: *Thread, h: *Handle) Error!u32 {
    switch (h.kind) {
        .stdin, .stdout, .stderr => {
            try l.push(.nil);
            try l.push(try l.newStringValue("cannot close standard file"));
            return 2;
        },
        .stream => {
            // A refused flush still closes the pipe, and the close reports
            // it.
            const flushed = flushHandle(l.g, h);
            h.wbuf.deinit(l.g.gpa);
            h.closed = true;
            if (h.child == null) {
                // A coroutine that waits on the pipe finds it closed.
                if (h.nonblock) sched.forget(l.g, h.file.handle);
                h.file.close(l.g.io);
                h.rbuf.deinit(l.g.gpa);
                if (flushed) |e| return ioFail(l, e);
                return aux.retBool(l, true);
            }
            var status: shell.Status = .{ .exited = 0 };
            if (h.child) |*c| {
                // Both ends close before the wait, as with pclose. A child
                // that reads sees the end of its input and can exit, and a
                // child that still writes gets SIGPIPE on POSIX systems or
                // a broken pipe on Windows instead of blocking forever.
                if (c.stdin) |f| {
                    f.close(l.g.io);
                    c.stdin = null;
                }
                if (c.stdout) |f| {
                    f.close(l.g.io);
                    c.stdout = null;
                }
                status = shell.wait(l.g.io, c) catch return aux.retNil(l);
            }
            h.rbuf.deinit(l.g.gpa);
            if (flushed) |e| return ioFail(l, e);
            return pushStatus(l, status);
        },
        .file => {
            const flushed = flushHandle(l.g, h);
            h.wbuf.deinit(l.g.gpa);
            h.closed = true;
            h.file.close(l.g.io);
            h.rbuf.deinit(l.g.gpa);
            if (flushed) |e| return ioFail(l, e);
            return aux.retBool(l, true);
        },
    }
}

/// Pushes the results of `os.execute` and of closing a pipe: true or nil,
/// then "exit" and the exit code or "signal" and the signal number.
pub fn pushStatus(l: *Thread, status: shell.Status) Error!u32 {
    try l.push(if (status.success()) .true else .nil);
    switch (status) {
        .exited => |code| {
            try l.push(try l.newStringValue("exit"));
            try l.push(Value.int(code));
        },
        .signal => |sig| {
            try l.push(try l.newStringValue("signal"));
            try l.push(Value.int(sig));
        },
    }
    return 3;
}

fn ioClose(l: *Thread) Error!u32 {
    if (!l.hasArg(1)) {
        const h = toHandle(l, try getDefault(l, "io.output")) orelse return l.raiseFmt("default output file is closed", .{});
        return closeHandle(l, h);
    }
    return closeHandle(l, try checkHandle(l, 1));
}

fn fClose(l: *Thread) Error!u32 {
    return closeHandle(l, try checkHandle(l, 1));
}

fn fGc(l: *Thread) Error!u32 {
    const h = toHandle(l, l.arg(1)) orelse return 0;
    if (!h.closed and (h.kind == .file or h.kind == .stream)) _ = try closeHandle(l, h);
    // A standard handle never closes, but its buffers go with it.
    if (h.kind == .stdin or h.kind == .stdout or h.kind == .stderr) {
        _ = flushHandle(l.g, h);
        h.rbuf.deinit(l.g.gpa);
        h.rbuf = .empty;
        h.rstart = 0;
        h.wbuf.deinit(l.g.gpa);
        h.wbuf = .empty;
    }
    return 0;
}

fn fToString(l: *Thread) Error!u32 {
    const h = toHandle(l, l.arg(1)) orelse return aux.typeError(l, 1, "file");
    if (h.closed) return aux.retStr(l, "file (closed)");
    var buf: [64]u8 = undefined;
    return aux.retStr(l, std.fmt.bufPrint(&buf, "file (0x{x})", .{l.arg(1).payload}) catch "file");
}

fn ioType(l: *Thread) Error!u32 {
    _ = try aux.checkAny(l, 1);
    const h = toHandle(l, l.arg(1)) orelse return aux.retNil(l);
    return aux.retStr(l, if (h.closed) "closed file" else "file");
}

fn ioRead(l: *Thread) Error!u32 {
    const v = try getDefault(l, "io.input");
    const h = toHandle(l, v) orelse return l.raiseFmt("default input file is closed", .{});
    if (h.closed) return l.raiseFmt("default input file is closed", .{});
    return doRead(l, h, 1);
}

fn fRead(l: *Thread) Error!u32 {
    return doRead(l, try checkHandle(l, 1), 2);
}

/// `file:readbytes(n)` reads up to `n` bytes as a vector, whatever the
/// mode of the handle, and returns nil at the end of the file. A protocol
/// that frames its messages by a count of bytes reads them this way from
/// a text handle such as the standard input.
fn fReadBytes(l: *Thread) Error!u32 {
    const h = try checkHandle(l, 1);
    const n = try aux.checkInt(l, 2);
    if (n < 0) return aux.argError(l, 2, "the count must not be negative", .{});
    h.read_err = null;
    const want: usize = std.math.cast(usize, n) orelse std.math.maxInt(usize);
    const got = fill(l, h, @max(want, 1)) catch |e| {
        if (h.read_err) |re| {
            h.read_err = null;
            return ioFail(l, re);
        }
        return e;
    };
    if (got == 0) return aux.retNil(l);
    const take = @min(got, want);
    const v = Value.obj(.vector, try vector.newVector(l, pending(h)[0..take]));
    consume(h, take);
    return aux.ret(l, v);
}

fn ioWrite(l: *Thread) Error!u32 {
    const v = try getDefault(l, "io.output");
    const h = toHandle(l, v) orelse return l.raiseFmt("default output file is closed", .{});
    if (h.closed) return l.raiseFmt("default output file is closed", .{});
    return doWrite(l, h, 1, v);
}

fn fWrite(l: *Thread) Error!u32 {
    return doWrite(l, try checkHandle(l, 1), 2, l.arg(1));
}

fn fFlush(l: *Thread) Error!u32 {
    const h = try checkHandle(l, 1);
    if (flush(l.g, h)) |e| return ioFail(l, e);
    return aux.ret(l, l.arg(1));
}

/// Flushes any handle, the standard output included.
fn flush(g: *state.Global, h: *Handle) ?anyerror {
    if (h.kind == .stdout) {
        const o = out.stdout(g);
        o.flush(g);
        return o.takeError();
    }
    return flushHandle(g, h);
}

/// f:sync(): writes the data and the size of a file through to its
/// storage device, so they survive a crash of the system. A stream that is
/// not a file has nothing to keep and is only flushed.
fn fSync(l: *Thread) Error!u32 {
    const h = try checkHandle(l, 1);
    if (flush(l.g, h)) |e| return ioFail(l, e);
    switch (h.kind) {
        .file => {
            // Windows flushes only through a handle with write access, and a
            // handle opened for reading has written nothing to flush.
            if (builtin.os.tag != .windows or h.writable) {
                syncFile(l.g.io, h.file) catch |e| return ioFail(l, e);
            }
        },
        .stdout, .stream, .stdin, .stderr => {},
    }
    return aux.ret(l, l.arg(1));
}

/// Syncs an open file or directory. On macOS, `fsync` leaves the data in
/// the cache of the drive, and `F_FULLFSYNC` asks the drive to write it.
pub fn syncFile(io: std.Io, file: std.Io.File) !void {
    try file.sync(io);
    if (builtin.os.tag.isDarwin()) _ = std.c.fcntl(file.handle, std.c.F.FULLFSYNC);
}

/// io.flush(): flushes the default output file and returns true.
fn ioFlush(l: *Thread) Error!u32 {
    const v = try getDefault(l, "io.output");
    const h = toHandle(l, v) orelse return l.raiseFmt("default output file is closed", .{});
    if (h.closed) return l.raiseFmt("default output file is closed", .{});
    if (flush(l.g, h)) |e| return ioFail(l, e);
    return aux.retBool(l, true);
}

/// f:isatty(): whether the handle is a terminal.
fn fIsatty(l: *Thread) Error!u32 {
    const h = try checkHandle(l, 1);
    return aux.retBool(l, term.isatty(l.g.io, h.file));
}

/// f:setraw(on): switches the terminal of the handle to raw input, or back
/// when `on` is false. Returns the handle, or nil and a message.
fn fSetraw(l: *Thread) Error!u32 {
    const h = try checkHandle(l, 1);
    const on = l.arg(2).isNil() or l.arg(2).truthy();
    term.setRaw(l.g.io, h.file, on) catch |e| return failResult(l, switch (e) {
        error.NotATerminal => "not a terminal",
        error.Unsupported => "raw mode is not supported",
    });
    return aux.ret(l, l.arg(1));
}

/// f:setvbuf(mode [, size]): sets the buffering of the output of a
/// handle and the size of its buffer. Returns true, or nil, the message,
/// and the error number of the flush that a change of mode makes.
fn fSetvbuf(l: *Thread) Error!u32 {
    const h = try checkHandle(l, 1);
    const mode: out.Out.Mode = switch (try aux.checkOption(l, 2, null, &.{ "no", "full", "line" })) {
        0 => .no,
        1 => .full,
        else => .line,
    };
    const size = try aux.optInt(l, 3, 1 << 16);
    if (size < 1) return aux.argError(l, 3, "size must be positive", .{});
    const limit: usize = @intCast(@min(size, 1 << 30));
    // The output buffered under the old mode goes out first.
    if (flush(l.g, h)) |e| return ioFail(l, e);
    if (h.kind == .stdout) {
        const o = out.stdout(l.g);
        o.mode = mode;
        o.limit = limit;
    } else {
        h.wmode = mode;
        h.wlimit = limit;
    }
    return aux.retBool(l, true);
}

fn fSeek(l: *Thread) Error!u32 {
    const h = try checkHandle(l, 1);
    const whence = try aux.checkOption(l, 2, "cur", &.{ "set", "cur", "end" });
    const off = try aux.optInt(l, 3, 0);
    if (h.kind != .file) return failResult(l, "Illegal seek");
    if (flushHandle(l.g, h)) |e| return ioFail(l, e);
    const base: i64 = switch (whence) {
        0 => 0,
        1 => @intCast(h.pos),
        else => @intCast(h.file.length(l.g.io) catch |e| return ioError(l, e)),
    };
    const np = base + off;
    if (np < 0) return failResult(l, "Invalid argument");
    h.pos = @intCast(np);
    h.rbuf.clearRetainingCapacity();
    h.rstart = 0;
    h.eof = false;
    return aux.retInt(l, np);
}

fn ioInput(l: *Thread) Error!u32 {
    return setDefaultFile(l, "io.input", "r");
}

fn ioOutput(l: *Thread) Error!u32 {
    return setDefaultFile(l, "io.output", "w");
}

fn setDefaultFile(l: *Thread, key: []const u8, mode: []const u8) Error!u32 {
    const a = l.arg(1);
    if (!a.isNil()) {
        if (a.tag == .string) {
            try checkOpen(l, a.as(String).bytes(), mode);
            const v = (try openFile(l, a.as(String).bytes(), mode, false)) orelse return l.raise(l.err);
            try setDefault(l, key, v);
        } else {
            _ = try checkHandle(l, 1);
            try setDefault(l, key, a);
        }
    }
    return aux.ret(l, try getDefault(l, key));
}

// --- lines ------------------------------------------------------------

fn linesAux(l: *Thread) Error!u32 {
    const nat = l.frame().native.?;
    const ups = nat.upvalues();
    const h = toHandle(l, ups[0]).?;
    if (h.closed) return l.raiseFmt("file is already closed", .{});
    // Formats are stored after the handle and the close flag.
    const n_formats = nat.nupvals - 2;
    var count: u32 = 0;
    var eof = false;
    if (n_formats == 0) {
        if (try readLine(l, h, false)) |v| {
            try l.push(v);
            count = 1;
        } else eof = true;
    } else {
        var i: u32 = 0;
        while (i < n_formats) : (i += 1) {
            const fmt = ups[2 + i];
            var v: ?Value = null;
            if (fmt.tag == .integer) {
                v = try readCount(l, h, @intCast(@max(fmt.asInt(), 0)));
            } else {
                var f = fmt.as(String).bytes();
                if (f.len > 0 and f[0] == '*') f = f[1..];
                v = switch (if (f.len > 0) f[0] else 'l') {
                    'n' => try readNumber(l, h),
                    'L' => try readLine(l, h, true),
                    'a' => try readAll(l, h),
                    else => try readLine(l, h, false),
                };
            }
            if (v) |x| {
                try l.push(x);
                count += 1;
            } else {
                if (i == 0) eof = true;
                break;
            }
        }
    }
    if (eof) {
        if (ups[1].truthy()) _ = try closeHandle(l, h);
        try l.push(.nil);
        return 1;
    }
    return count;
}

/// Pushes the iterator of a `lines` call. `io.lines` also returns the file
/// as the closing value of a generic `for`, which closes it when the loop
/// ends. `file:lines()` returns only the iterator, since the program that
/// opened the file closes it, as in Lua.
fn makeLines(l: *Thread, hv: Value, close_at_eof: bool, closing: bool, first_fmt: u32) Error!u32 {
    const nargs = l.argCount();
    const nf: u32 = if (nargs >= first_fmt) nargs - first_fmt + 1 else 0;
    const n = state.newNative(l.g, linesAux, "lines", 2 + nf) catch return l.raiseMem();
    n.upvalues()[0] = hv;
    n.upvalues()[1] = Value.boolean(close_at_eof);
    var i: u32 = 0;
    while (i < nf) : (i += 1) n.upvalues()[2 + i] = l.arg(first_fmt + i);
    try l.push(Value.obj(.native, n));
    if (!closing) return 1;
    try l.push(.nil);
    try l.push(.nil);
    try l.push(hv);
    return 4;
}

fn fLines(l: *Thread) Error!u32 {
    _ = try checkHandle(l, 1);
    return makeLines(l, l.arg(1), false, false, 2);
}

fn ioLines(l: *Thread) Error!u32 {
    if (l.arg(1).isNil()) {
        const v = try getDefault(l, "io.input");
        return makeLines(l, v, false, true, 2);
    }
    const path = try aux.checkBytes(l, 1);
    try checkOpen(l, path, "r");
    const v = (try openFile(l, path, "r", false)) orelse return l.raise(l.err);
    return makeLines(l, v, true, true, 2);
}

// --- processes and temporary files ------------------------------------

fn ioPopen(l: *Thread) Error!u32 {
    if (comptime !aux.can_spawn) return aux.unavailable(l, "io.popen");
    return popen(l);
}

fn popen(l: *Thread) Error!u32 {
    const cmd = try aux.checkBytes(l, 1);
    const mode = (try aux.optString(l, 2, "r")).?;
    const reading = std.mem.eql(u8, mode, "r");
    if (!reading and !std.mem.eql(u8, mode, "w")) return aux.argError(l, 2, "invalid mode", .{});
    out.flushAll(l.g);
    if (!@import("../vm/pledge.zig").allowedUnrestricted(l, "exec")) return l.raiseFmt("permission \"exec\" denied for popen", .{});
    const child = shell.spawn(l.g.io, l.g.gpa, cmd, if (reading) .stdout else .stdin, @import("os.zig").ownedEnviron(l.g)) catch return failResult(l, "cannot run command");
    const f = if (reading) child.stdout.? else child.stdin.?;
    const hv = try newHandle(l, .{ .file = f, .kind = .stream, .readable = reading, .writable = !reading, .child = child });
    return aux.ret(l, hv);
}

fn ioTmpfile(l: *Thread) Error!u32 {
    if (!@import("../vm/pledge.zig").allowed(l, "fs:write", null)) return l.raiseFmt("permission \"fs:write\" denied for io.tmpfile", .{});
    var rnd: [8]u8 = undefined;
    l.g.io.random(&rnd);
    const os_lib = @import("os.zig");
    const path = std.fmt.allocPrint(l.g.gpa, "{s}{s}lus_{x}", .{ os_lib.tempDir(l), os_lib.path_separator, std.mem.readInt(u64, &rnd, .little) }) catch return l.raiseMem();
    defer l.g.gpa.free(path);
    // A grant limited to some paths must cover the file. The message
    // leaves the directory out, which comes from the environment.
    if (!@import("../vm/pledge.zig").allowed(l, "fs:write", path)) return l.raiseFmt("permission \"fs:write\" denied for the directory of temporary files", .{});
    const v = (try openFile(l, path, "w+", false)) orelse return l.raise(l.err);
    // The file is removed right away and lives until closed.
    std.Io.Dir.cwd().deleteFile(l.g.io, path) catch {};
    return aux.ret(l, v);
}

fn checkOpen(l: *Thread, path: []const u8, mode: []const u8) Error!void {
    const pledge = @import("../vm/pledge.zig");
    const writes = std.mem.indexOfAny(u8, mode, "wa+") != null;
    const reads = mode.len > 0 and (mode[0] == 'r' or std.mem.indexOfScalar(u8, mode, '+') != null);
    if (reads) try pledge.require(l, "fs:read", path);
    if (writes) try pledge.require(l, "fs:write", path);
}
