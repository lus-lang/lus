//! Readers and writers of the byte strings of the TLS wire format and of
//! DER, after the CBS and CBB of BoringSSL. A `Reader` walks a slice and
//! fails on any length that runs past its end. A `Writer` appends to a
//! growable buffer and fills in the length prefix of a nested block when
//! the block closes.

const std = @import("std");

pub const DecodeError = error{DecodeError};

pub const Reader = struct {
    s: []const u8,

    pub fn init(s: []const u8) Reader {
        return .{ .s = s };
    }

    pub fn empty(r: Reader) bool {
        return r.s.len == 0;
    }

    pub fn len(r: Reader) usize {
        return r.s.len;
    }

    pub fn bytes(r: *Reader, n: usize) DecodeError![]const u8 {
        if (r.s.len < n) return error.DecodeError;
        const out = r.s[0..n];
        r.s = r.s[n..];
        return out;
    }

    pub fn array(r: *Reader, comptime n: usize) DecodeError!*const [n]u8 {
        return (try r.bytes(n))[0..n];
    }

    pub fn int(r: *Reader, comptime T: type) DecodeError!T {
        const n = @divExact(@bitSizeOf(T), 8);
        return std.mem.readInt(T, try r.array(n), .big);
    }

    pub fn u8_(r: *Reader) DecodeError!u8 {
        return (try r.bytes(1))[0];
    }

    pub fn u16_(r: *Reader) DecodeError!u16 {
        return r.int(u16);
    }

    pub fn u24_(r: *Reader) DecodeError!u24 {
        return r.int(u24);
    }

    /// A block whose length comes first, in `T`.
    pub fn prefixed(r: *Reader, comptime T: type) DecodeError!Reader {
        const n = try r.int(T);
        return .{ .s = try r.bytes(n) };
    }

    /// A non-empty block whose length comes first, in `T`.
    pub fn prefixedNonEmpty(r: *Reader, comptime T: type) DecodeError!Reader {
        const sub = try r.prefixed(T);
        if (sub.s.len == 0) return error.DecodeError;
        return sub;
    }

    pub fn expectEnd(r: Reader) DecodeError!void {
        if (r.s.len != 0) return error.DecodeError;
    }

    // -----------------------------------------------------------------
    // DER

    /// One DER element: its tag and its contents. Only the short form of
    /// tags is read, and lengths are minimal, as DER requires.
    pub fn der(r: *Reader) DecodeError!struct { tag: u8, body: Reader, whole: []const u8 } {
        const start = r.s;
        const tag = try r.u8_();
        if (tag & 0x1f == 0x1f) return error.DecodeError;
        const first = try r.u8_();
        var n: usize = first;
        if (first & 0x80 != 0) {
            const k = first & 0x7f;
            // DER uses the long form only for lengths of 128 and more, in
            // as few bytes as they need. Four bytes are plenty.
            if (k == 0 or k > 4) return error.DecodeError;
            n = 0;
            for (0..k) |_| n = (n << 8) | try r.u8_();
            if (n < 128 or (k > 1 and n >> @intCast(8 * (k - 1)) == 0)) return error.DecodeError;
        }
        const body = try r.bytes(n);
        return .{ .tag = tag, .body = .{ .s = body }, .whole = start[0 .. start.len - r.s.len] };
    }

    /// The contents of the next element, which must carry `tag`.
    pub fn derExpect(r: *Reader, tag: u8) DecodeError!Reader {
        const e = try r.der();
        if (e.tag != tag) return error.DecodeError;
        return e.body;
    }

    /// The next element, whole, which must carry `tag`.
    pub fn derWhole(r: *Reader, tag: u8) DecodeError![]const u8 {
        const e = try r.der();
        if (e.tag != tag) return error.DecodeError;
        return e.whole;
    }

    pub fn peekTag(r: Reader) ?u8 {
        return if (r.s.len > 0) r.s[0] else null;
    }

    /// The contents of the next element when it carries `tag`, or null
    /// and nothing read when it does not.
    pub fn derOptional(r: *Reader, tag: u8) DecodeError!?Reader {
        if (r.peekTag() != tag) return null;
        return try r.derExpect(tag);
    }

    /// A DER INTEGER, as its minimal big-endian bytes. Negative numbers and
    /// non-minimal encodings fail.
    pub fn derUnsigned(r: *Reader) DecodeError![]const u8 {
        const b = (try r.derExpect(0x02)).s;
        if (b.len == 0) return error.DecodeError;
        if (b[0] & 0x80 != 0) return error.DecodeError;
        if (b.len > 1 and b[0] == 0 and b[1] & 0x80 == 0) return error.DecodeError;
        return if (b.len > 1 and b[0] == 0) b[1..] else b;
    }

    /// A DER BOOLEAN, which is 0x00 or 0xff.
    pub fn derBool(r: *Reader) DecodeError!bool {
        const b = (try r.derExpect(0x01)).s;
        if (b.len != 1) return error.DecodeError;
        return switch (b[0]) {
            0x00 => false,
            0xff => true,
            else => error.DecodeError,
        };
    }
};

pub const Writer = struct {
    buf: std.ArrayList(u8) = .empty,
    gpa: std.mem.Allocator,

    pub fn init(gpa: std.mem.Allocator) Writer {
        return .{ .gpa = gpa };
    }

    pub fn deinit(w: *Writer) void {
        w.buf.deinit(w.gpa);
    }

    pub fn items(w: *const Writer) []const u8 {
        return w.buf.items;
    }

    pub fn put(w: *Writer, b: []const u8) error{OutOfMemory}!void {
        try w.buf.appendSlice(w.gpa, b);
    }

    pub fn byte(w: *Writer, b: u8) error{OutOfMemory}!void {
        try w.buf.append(w.gpa, b);
    }

    pub fn int(w: *Writer, comptime T: type, v: T) error{OutOfMemory}!void {
        var tmp: [@divExact(@bitSizeOf(T), 8)]u8 = undefined;
        std.mem.writeInt(T, &tmp, v, .big);
        try w.put(&tmp);
    }

    /// Opens a block with a length prefix of `T`, which `close` fills in.
    pub fn open(w: *Writer, comptime T: type) error{OutOfMemory}!Block(T) {
        const at = w.buf.items.len;
        try w.buf.appendNTimes(w.gpa, 0, @divExact(@bitSizeOf(T), 8));
        return .{ .at = at };
    }

    pub fn Block(comptime T: type) type {
        return struct {
            at: usize,
            pub fn close(b: @This(), w: *Writer) error{ OutOfMemory, Overflow }!void {
                const n = @divExact(@bitSizeOf(T), 8);
                const size = w.buf.items.len - b.at - n;
                if (size > std.math.maxInt(T)) return error.Overflow;
                std.mem.writeInt(T, w.buf.items[b.at..][0..n], @intCast(size), .big);
            }
        };
    }

    /// Appends a block with a length prefix of `T` holding `b`.
    pub fn prefixed(w: *Writer, comptime T: type, b: []const u8) error{ OutOfMemory, Overflow }!void {
        if (b.len > std.math.maxInt(T)) return error.Overflow;
        try w.int(T, @intCast(b.len));
        try w.put(b);
    }

    /// Appends a block with a length prefix of `T` holding `b`, whose
    /// length the caller knows to fit.
    pub fn prefixedFit(w: *Writer, comptime T: type, b: []const u8) error{OutOfMemory}!void {
        std.debug.assert(b.len <= std.math.maxInt(T));
        try w.int(T, @intCast(b.len));
        try w.put(b);
    }

    // -----------------------------------------------------------------
    // DER

    /// Opens a DER element with `tag`. Its length is written in the long
    /// form of the right size when `closeDer` runs.
    pub fn openDer(w: *Writer, tag: u8) error{OutOfMemory}!usize {
        try w.byte(tag);
        const at = w.buf.items.len;
        try w.byte(0);
        return at;
    }

    pub fn closeDer(w: *Writer, at: usize) error{OutOfMemory}!void {
        const size = w.buf.items.len - at - 1;
        if (size < 128) {
            w.buf.items[at] = @intCast(size);
            return;
        }
        var k: usize = 0;
        var s = size;
        while (s > 0) : (s >>= 8) k += 1;
        const zeros: [8]u8 = @splat(0);
        try w.buf.insertSlice(w.gpa, at + 1, zeros[0..k]);
        w.buf.items[at] = @intCast(0x80 | k);
        var i: usize = 0;
        while (i < k) : (i += 1) w.buf.items[at + 1 + i] = @truncate(size >> @intCast(8 * (k - 1 - i)));
    }

    pub fn derElement(w: *Writer, tag: u8, body: []const u8) error{OutOfMemory}!void {
        const at = try w.openDer(tag);
        try w.put(body);
        try w.closeDer(at);
    }

    /// A DER INTEGER from unsigned big-endian bytes.
    pub fn derUnsigned(w: *Writer, b: []const u8) error{OutOfMemory}!void {
        var s = b;
        while (s.len > 1 and s[0] == 0) s = s[1..];
        const at = try w.openDer(0x02);
        if (s.len == 0 or s[0] & 0x80 != 0) try w.byte(0);
        try w.put(s);
        try w.closeDer(at);
    }
};

test "DER lengths round trip in short and long form" {
    const gpa = std.testing.allocator;
    for ([_]usize{ 0, 1, 127, 128, 255, 256, 70000 }) |n| {
        var w = Writer.init(gpa);
        defer w.deinit();
        const body = try gpa.alloc(u8, n);
        defer gpa.free(body);
        @memset(body, 0xab);
        try w.derElement(0x04, body);
        var r = Reader.init(w.items());
        const got = try r.derExpect(0x04);
        try std.testing.expectEqual(n, got.len());
        try r.expectEnd();
    }
}

test "DER rejects lengths in more bytes than they need" {
    var r = Reader.init(&.{ 0x04, 0x81, 0x05, 1, 2, 3, 4, 5 });
    try std.testing.expectError(error.DecodeError, r.der());
    const long: [132]u8 = .{ 0x04, 0x82, 0x00, 0x80 } ++ @as([128]u8, @splat(0));
    var r2 = Reader.init(&long);
    try std.testing.expectError(error.DecodeError, r2.der());
    var r3 = Reader.init(&.{ 0x04, 0x80 });
    try std.testing.expectError(error.DecodeError, r3.der());
}

test "DER integers must be minimal and not negative" {
    var a = Reader.init(&.{ 0x02, 0x02, 0x00, 0x7f });
    try std.testing.expectError(error.DecodeError, a.derUnsigned());
    var b = Reader.init(&.{ 0x02, 0x01, 0x80 });
    try std.testing.expectError(error.DecodeError, b.derUnsigned());
    var c = Reader.init(&.{ 0x02, 0x02, 0x00, 0x80 });
    try std.testing.expectEqualSlices(u8, &.{0x80}, try c.derUnsigned());
}

test "nested blocks fill in their lengths" {
    const gpa = std.testing.allocator;
    var w = Writer.init(gpa);
    defer w.deinit();
    const outer = try w.open(u16);
    const inner = try w.open(u8);
    try w.put("abc");
    try inner.close(&w);
    try outer.close(&w);
    try std.testing.expectEqualSlices(u8, &.{ 0, 4, 3, 'a', 'b', 'c' }, w.items());
    var r = Reader.init(w.items());
    var o = try r.prefixed(u16);
    var i = try o.prefixed(u8);
    try std.testing.expectEqualSlices(u8, "abc", try i.bytes(3));
}
