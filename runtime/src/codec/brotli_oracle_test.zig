//! Differential tests of the native Brotli codec against google/brotli,
//! which only the codec test binary links.

const std = @import("std");
const bdec = @import("brotli/decompress.zig");
const benc = @import("brotli/compress.zig");
const datagen = @import("datagen.zig");

const c = struct {
    extern fn BrotliEncoderMaxCompressedSize(input_size: usize) usize;
    extern fn BrotliEncoderCompress(quality: c_int, lgwin: c_int, mode: c_int, input_size: usize, input: [*]const u8, encoded_size: *usize, encoded: [*]u8) c_int;
    extern fn BrotliDecoderCreateInstance(alloc: ?*const anyopaque, free: ?*const anyopaque, ctx: ?*anyopaque) ?*anyopaque;
    extern fn BrotliDecoderDestroyInstance(s: *anyopaque) void;
    extern fn BrotliDecoderSetParameter(s: *anyopaque, param: c_int, value: u32) c_int;
    extern fn BrotliDecoderDecompressStream(s: *anyopaque, avail_in: *usize, next_in: *[*]const u8, avail_out: *usize, next_out: *[*]u8, total_out: ?*usize) c_int;
};

const decoder_param_large_window = 1;
const result_success = 1;
const result_needs_more_output = 3;

/// Compresses with the reference encoder.
pub fn referenceEncode(gpa: std.mem.Allocator, src: []const u8, quality: u32, lgwin: u32) ![]u8 {
    var size = c.BrotliEncoderMaxCompressedSize(src.len);
    if (size == 0) size = src.len + 1024;
    const buf = try gpa.alloc(u8, size);
    errdefer gpa.free(buf);
    if (c.BrotliEncoderCompress(@intCast(quality), @intCast(lgwin), 0, src.len, src.ptr, &size, buf.ptr) == 0) return error.ReferenceFailed;
    return gpa.realloc(buf, size);
}

/// Decompresses with the reference decoder the way `vector.archive` does:
/// all the input at once, into an output that grows up to `limit` bytes.
/// Returns null when the reference rejects the stream.
fn referenceDecode(gpa: std.mem.Allocator, src: []const u8, limit: usize, large_window: bool) !?[]u8 {
    const s = c.BrotliDecoderCreateInstance(null, null, null) orelse return error.OutOfMemory;
    defer c.BrotliDecoderDestroyInstance(s);
    if (large_window) _ = c.BrotliDecoderSetParameter(s, decoder_param_large_window, 1);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var next_in: [*]const u8 = src.ptr;
    var avail_in = src.len;
    while (true) {
        if (out.items.len >= limit) {
            out.deinit(gpa);
            return null;
        }
        try out.ensureUnusedCapacity(gpa, @min(64 << 10, limit - out.items.len));
        const room = @min(out.capacity, limit) - out.items.len;
        var next_out: [*]u8 = out.items.ptr + out.items.len;
        var avail_out = room;
        const r = c.BrotliDecoderDecompressStream(s, &avail_in, &next_in, &avail_out, &next_out, null);
        out.items.len += room - avail_out;
        if (r == result_needs_more_output) continue;
        if (r != result_success) {
            out.deinit(gpa);
            return null;
        }
        return try out.toOwnedSlice(gpa);
    }
}

pub const Outcome = enum { both_ok, both_failed, limit };

/// Decodes `input` with both decoders and fails unless they agree.
pub fn compareDecode(gpa: std.mem.Allocator, input: []const u8, limit: usize, large_window: bool) !Outcome {
    const want = try referenceDecode(gpa, input, limit + 1, large_window);
    defer if (want) |w| gpa.free(w);
    const mine = bdec.decompressAlloc(gpa, input, limit, .{ .large_window = large_window }) catch |e| switch (e) {
        error.OutOfMemory => return e,
        error.OutputTooLarge => {
            if (want != null and want.?.len <= limit) {
                std.debug.print("native decoder reported a large output where the reference wrote {d} bytes\n", .{want.?.len});
                return error.DecoderDisagrees;
            }
            return .limit;
        },
        else => {
            if (want) |w| {
                if (w.len > limit) return .limit;
                std.debug.print("native decoder failed with {t} where the reference wrote {d} bytes\n", .{ e, w.len });
                return error.DecoderDisagrees;
            }
            return .both_failed;
        },
    };
    defer gpa.free(mine);
    const w = want orelse {
        std.debug.print("native decoder wrote {d} bytes where the reference failed\n", .{mine.len});
        return error.DecoderDisagrees;
    };
    if (!std.mem.eql(u8, mine, w)) {
        std.debug.print("decoders wrote different bytes: native {d}, reference {d}, first difference at {d}\n", .{ mine.len, w.len, std.mem.indexOfDiff(u8, mine, w) orelse 0 });
        return error.DecoderDisagrees;
    }
    return .both_ok;
}

const Case = struct { name: []const u8, data: []u8 };

fn corpus(gpa: std.mem.Allocator) !std.ArrayList(Case) {
    var cases: std.ArrayList(Case) = .empty;
    const sizes = [_]usize{ 0, 1, 2, 3, 7, 16, 100, 1000, 4096, 20_000, 65_536, 65_537, 300_000 };
    const probas = [_]f64{ 0.0, 0.1, 0.5, 0.9, 1.0 };
    var seed: u32 = 3;
    for (sizes) |size| {
        for (probas) |p| {
            const buf = try gpa.alloc(u8, size);
            datagen.genBuffer(buf, p, 0, seed);
            seed +%= 0x9E3779B9;
            try cases.append(gpa, .{ .name = try std.fmt.allocPrint(gpa, "datagen p={d} size={d}", .{ p, size }), .data = buf });
        }
    }
    // English text, which the static dictionary covers.
    const text = "The quick brown fox jumps over the lazy dog. This is a test of the dictionary, with words such as information, international, and development. ";
    const buf = try gpa.alloc(u8, text.len * 40);
    for (0..40) |i| @memcpy(buf[i * text.len ..][0..text.len], text);
    try cases.append(gpa, .{ .name = try gpa.dupe(u8, "english text"), .data = buf });
    return cases;
}

fn freeCases(gpa: std.mem.Allocator, cases: *std.ArrayList(Case)) void {
    for (cases.items) |cs| {
        gpa.free(cs.name);
        gpa.free(cs.data);
    }
    cases.deinit(gpa);
}

test "brotli streams of the reference encoder decode natively" {
    const gpa = std.testing.allocator;
    var cases = try corpus(gpa);
    defer freeCases(gpa, &cases);
    var checked: usize = 0;
    const windows = [_]u32{ 10, 16, 22, 24, 25, 30 };
    for (cases.items) |cs| {
        for (0..12) |q| {
            for (windows) |lgwin| {
                // The larger inputs run through a subset of the windows.
                if (cs.data.len > 100_000 and lgwin != 22 and lgwin != 30) continue;
                const frame = try referenceEncode(gpa, cs.data, @intCast(q), lgwin);
                defer gpa.free(frame);
                const large = lgwin > 24;
                const mine = bdec.decompressAlloc(gpa, frame, cs.data.len, .{ .large_window = large }) catch |e| {
                    std.debug.print("{s} q{d} lgwin {d}: {t}\n", .{ cs.name, q, lgwin, e });
                    return e;
                };
                defer gpa.free(mine);
                if (!std.mem.eql(u8, mine, cs.data)) {
                    std.debug.print("{s} q{d} lgwin {d}: decoded {d} bytes, first difference at {d}\n", .{ cs.name, q, lgwin, mine.len, std.mem.indexOfDiff(u8, mine, cs.data) orelse 0 });
                    return error.TestUnexpectedResult;
                }
                checked += 1;
            }
        }
    }
    std.debug.print("brotli: {d} reference streams decoded\n", .{checked});
}

/// Every quality of the encoder.
const encoder_qualities = [_]u4{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11 };

test "brotli native encoder writes the bytes of the reference" {
    const gpa = std.testing.allocator;
    var cases = try corpus(gpa);
    defer freeCases(gpa, &cases);
    var checked: usize = 0;
    var failed: usize = 0;
    const windows = [_]u5{ 10, 16, 18, 22, 24, 25, 30 };
    for (encoder_qualities) |q| {
        var first = true;
        for (cases.items) |cs| {
            for (windows) |lgwin| {
                const want = try referenceEncode(gpa, cs.data, q, lgwin);
                defer gpa.free(want);
                const got = try benc.compressAlloc(gpa, cs.data, .{ .quality = q, .lgwin = lgwin });
                defer gpa.free(got);
                if (!std.mem.eql(u8, got, want)) {
                    if (first) std.debug.print("{s} q{d} lgwin {d}: native {d} bytes, reference {d}, first difference at {d}\n", .{ cs.name, q, lgwin, got.len, want.len, std.mem.indexOfDiff(u8, got, want) orelse 0 });
                    first = false;
                    failed += 1;
                } else checked += 1;
            }
        }
    }
    std.debug.print("brotli: {d} streams encoded like the reference, {d} differ\n", .{ checked, failed });
    try std.testing.expectEqual(@as(usize, 0), failed);
}

/// Encodes `data` at every quality and each of `windows`, natively and with
/// the reference, and returns the number of streams that differ.
fn encodeAgainstReference(gpa: std.mem.Allocator, name: []const u8, data: []const u8, windows: []const u5) !usize {
    var failed: usize = 0;
    for (encoder_qualities) |q| {
        for (windows) |lgwin| {
            const want = try referenceEncode(gpa, data, q, lgwin);
            defer gpa.free(want);
            const got = try benc.compressAlloc(gpa, data, .{ .quality = q, .lgwin = lgwin });
            defer gpa.free(got);
            if (!std.mem.eql(u8, got, want)) {
                std.debug.print("{s} q{d} lgwin {d}: native {d} bytes, reference {d}, first difference at {d}\n", .{ name, q, lgwin, got.len, want.len, std.mem.indexOfDiff(u8, got, want) orelse 0 });
                failed += 1;
            }
        }
    }
    return failed;
}

test "brotli native encoder writes the bytes of the reference for the test files" {
    const gpa = std.testing.allocator;
    var dir = try std.Io.Dir.cwd().openDir(std.testing.io, "brotli", .{ .iterate = true });
    defer dir.close(std.testing.io);
    var it = dir.iterate();
    var all: std.ArrayList(u8) = .empty;
    defer all.deinit(gpa);
    var failed: usize = 0;
    var n: usize = 0;
    while (try it.next(std.testing.io)) |entry| {
        if (entry.kind != .file) continue;
        if (std.mem.indexOf(u8, entry.name, ".compressed") != null) continue;
        const data = try dir.readFileAlloc(std.testing.io, entry.name, gpa, .limited(64 << 20));
        defer gpa.free(data);
        failed += try encodeAgainstReference(gpa, entry.name, data, &.{ 10, 16, 22, 24, 30 });
        try all.appendSlice(gpa, data);
        n += 1;
    }
    try std.testing.expect(n > 0);
    // All the files together span several meta-blocks and wrap the ring
    // buffer of the smaller windows.
    failed += try encodeAgainstReference(gpa, "all test files", all.items, &.{ 16, 22, 24 });
    try std.testing.expectEqual(@as(usize, 0), failed);
}

test "brotli reference test files decode like the reference" {
    const gpa = std.testing.allocator;
    var dir = try std.Io.Dir.cwd().openDir(std.testing.io, "brotli", .{ .iterate = true });
    defer dir.close(std.testing.io);
    var it = dir.iterate();
    var n: usize = 0;
    while (try it.next(std.testing.io)) |entry| {
        if (entry.kind != .file) continue;
        if (std.mem.indexOf(u8, entry.name, ".compressed") == null) continue;
        const data = try dir.readFileAlloc(std.testing.io, entry.name, gpa, .limited(64 << 20));
        defer gpa.free(data);
        const outcome = compareDecode(gpa, data, 64 << 20, false) catch |e| {
            std.debug.print("{s}\n", .{entry.name});
            return e;
        };
        try std.testing.expectEqual(.both_ok, outcome);
        // Each stream decodes to the file named before `.compressed`.
        const base = entry.name[0..std.mem.indexOf(u8, entry.name, ".compressed").?];
        const want = try dir.readFileAlloc(std.testing.io, base, gpa, .limited(64 << 20));
        defer gpa.free(want);
        const got = try bdec.decompressAlloc(gpa, data, want.len, .{});
        defer gpa.free(got);
        try std.testing.expectEqualSlices(u8, want, got);
        n += 1;
    }
    try std.testing.expect(n > 0);
}

test "brotli mutated streams decode like the reference" {
    const gpa = std.testing.allocator;
    var seeds: std.ArrayList([]u8) = .empty;
    defer {
        for (seeds.items) |s| gpa.free(s);
        seeds.deinit(gpa);
    }
    const sizes = [_]usize{ 1, 30, 400, 3000, 20_000, 90_000 };
    const probas = [_]f64{ 0.0, 0.3, 0.8 };
    var seed: u32 = 11;
    for (sizes) |size| {
        for (probas) |p| {
            const buf = try gpa.alloc(u8, size);
            defer gpa.free(buf);
            datagen.genBuffer(buf, p, 0, seed);
            seed +%= 0x9E3779B9;
            for ([_]u32{ 0, 1, 2, 4, 5, 9, 10, 11 }) |q| {
                try seeds.append(gpa, try referenceEncode(gpa, buf, q, if (q % 2 == 0) 22 else 16));
            }
        }
    }
    var prng = std.Random.DefaultPrng.init(0xB207);
    const r = prng.random();
    var counts = [3]usize{ 0, 0, 0 };
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    const rounds = 60_000;
    for (0..rounds) |round| {
        const frame = seeds.items[r.uintLessThan(usize, seeds.items.len)];
        buf.clearRetainingCapacity();
        try buf.appendSlice(gpa, frame);
        const edits = 1 + r.uintLessThan(usize, 4);
        for (0..edits) |_| {
            if (buf.items.len == 0) break;
            const at = r.uintLessThan(usize, buf.items.len);
            switch (r.uintLessThan(u8, 6)) {
                0, 1 => buf.items[at] ^= @as(u8, 1) << r.int(u3),
                2 => buf.items[at] = r.int(u8),
                3 => _ = buf.orderedRemove(at),
                4 => try buf.insert(gpa, at, r.int(u8)),
                else => buf.shrinkRetainingCapacity(at),
            }
        }
        const outcome = compareDecode(gpa, buf.items, 4 << 20, round % 7 == 0) catch |e| {
            std.debug.print("round {d}: input of {d} bytes\n", .{ round, buf.items.len });
            return e;
        };
        counts[@backingInt(outcome)] += 1;
    }
    std.debug.print("brotli mutation rounds: {d} decoded, {d} rejected by both, {d} over the limit\n", .{ counts[0], counts[1], counts[2] });
}

test {
    _ = bdec;
    _ = benc;
}
