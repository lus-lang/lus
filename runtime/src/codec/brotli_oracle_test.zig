//! Differential tests of the native Brotli codec against google/brotli,
//! which only the codec test binary links.

const std = @import("std");
const bdec = @import("brotli/decompress.zig");
const benc = @import("brotli/compress.zig");
const synth = @import("brotli_synth_cases.zig");
const datagen = @import("datagen.zig");

const c = struct {
    extern fn BrotliEncoderMaxCompressedSize(input_size: usize) usize;
    extern fn BrotliEncoderCompress(quality: c_int, lgwin: c_int, mode: c_int, input_size: usize, input: [*]const u8, encoded_size: *usize, encoded: [*]u8) c_int;
    extern fn BrotliDecoderCreateInstance(alloc: ?*const anyopaque, free: ?*const anyopaque, ctx: ?*anyopaque) ?*anyopaque;
    extern fn BrotliDecoderDestroyInstance(s: *anyopaque) void;
    extern fn BrotliDecoderSetParameter(s: *anyopaque, param: c_int, value: u32) c_int;
    extern fn BrotliDecoderDecompress(encoded_size: usize, encoded: [*]const u8, decoded_size: *usize, decoded: [*]u8) c_int;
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
                var checking: CheckingAllocator = .{ .child = gpa };
                const got = try benc.compressAlloc(checking.allocator(), cs.data, .{ .quality = q, .lgwin = lgwin });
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
            var checking: CheckingAllocator = .{ .child = gpa };
            const got = try benc.compressAlloc(checking.allocator(), data, .{ .quality = q, .lgwin = lgwin });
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

test "brotli native encoder matches the reference on random inputs" {
    const gpa = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(0xB20E);
    const r = prng.random();
    // Sizes around the window and block boundaries, where the encoder
    // splits its input.
    const edges = [_]usize{ 1008, 1024, 16 << 10, 64 << 10, 128 << 10 };
    var failed: usize = 0;
    const rounds = 400;
    for (0..rounds) |round| {
        const q: u4 = r.uintLessThan(u4, 12);
        const lgwin: u5 = 10 + r.uintLessThan(u5, 21);
        const cap: usize = if (q >= 10) 24 << 10 else 160 << 10;
        var size: usize = switch (r.uintLessThan(u8, 3)) {
            0 => r.uintLessThan(usize, 300),
            1 => edges[r.uintLessThan(usize, edges.len)] -% 2 +% r.uintLessThan(usize, 5),
            else => r.uintLessThan(usize, cap),
        };
        size = @min(size, cap);
        const data = try gpa.alloc(u8, size);
        defer gpa.free(data);
        datagen.genBuffer(data, r.float(f64), r.float(f64) * 0.5, r.int(u32));
        const want = try referenceEncode(gpa, data, q, lgwin);
        defer gpa.free(want);
        var checking: CheckingAllocator = .{ .child = gpa };
        const got = try benc.compressAlloc(checking.allocator(), data, .{ .quality = q, .lgwin = lgwin });
        defer gpa.free(got);
        if (!std.mem.eql(u8, got, want)) {
            std.debug.print("round {d}: {d} bytes q{d} lgwin {d}: native {d} bytes, reference {d}\n", .{ round, size, q, lgwin, got.len, want.len });
            failed += 1;
            continue;
        }
        const back = try bdec.decompressAlloc(gpa, got, size, .{ .large_window = lgwin > 24 });
        defer gpa.free(back);
        try std.testing.expectEqualSlices(u8, data, back);
    }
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

test "brotli synthetic streams of the reference test suite decode as expected" {
    const gpa = std.testing.allocator;
    for (synth.cases) |cs| {
        var want: std.ArrayList(u8) = .empty;
        defer want.deinit(gpa);
        for (cs.expected) |seg| for (0..seg.times) |_| try want.appendSlice(gpa, seg.text);
        const outcome = compareDecode(gpa, cs.compressed, 16 << 20, false) catch |e| {
            std.debug.print("{s}\n", .{cs.name});
            return e;
        };
        if (!cs.ok) {
            if (outcome != .both_failed) std.debug.print("{s} decoded where it should fail\n", .{cs.name});
            try std.testing.expectEqual(.both_failed, outcome);
            continue;
        }
        if (outcome != .both_ok) std.debug.print("{s} failed where it should decode\n", .{cs.name});
        try std.testing.expectEqual(.both_ok, outcome);
        const got = try bdec.decompressAlloc(gpa, cs.compressed, 16 << 20, .{});
        defer gpa.free(got);
        try std.testing.expectEqualSlices(u8, want.items, got);
    }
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

fn nowNs() u64 {
    return @intCast(std.Io.Clock.Timestamp.now(std.testing.io, .awake).raw.nanoseconds);
}

// Encode and decode throughput of both implementations, run with
// LUS_CODEC_BENCH=1 in the environment. It checks only that both encoders
// write the same bytes. LUS_CODEC_BENCH_QUALITY picks one quality, and
// LUS_CODEC_BENCH_PROFILE=encode or decode repeats one native operation
// for a sampling profiler.
test "brotli speed" {
    if (std.c.getenv("LUS_CODEC_BENCH") == null) return error.SkipZigTest;
    // Both sides allocate with the C library, as the reference does.
    const gpa = std.heap.c_allocator;
    // The Zig sources of the runtime, a text corpus with real structure.
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    {
        var dir = try std.Io.Dir.cwd().openDir(std.testing.io, "../../runtime/src", .{ .iterate = true });
        defer dir.close(std.testing.io);
        var walker = try dir.walk(gpa);
        defer walker.deinit();
        while (try walker.next(std.testing.io)) |entry| {
            if (entry.kind != .file or !std.mem.endsWith(u8, entry.basename, ".zig")) continue;
            const data = try entry.dir.readFileAlloc(std.testing.io, entry.basename, gpa, .limited(16 << 20));
            defer gpa.free(data);
            try text.appendSlice(gpa, data);
        }
    }
    const only = std.c.getenv("LUS_CODEC_BENCH_QUALITY");
    for (0..12) |qi| {
        const q: u4 = @intCast(qi);
        if (only) |o| if (q != std.fmt.parseInt(u4, std.mem.span(o), 10) catch 0) continue;
        // The slow qualities run over a smaller part of the corpus.
        const data = text.items[0..@min(text.items.len, if (q >= 10) @as(usize, 1 << 20) else if (q >= 5) @as(usize, 4 << 20) else @as(usize, 16 << 20))];
        if (std.c.getenv("LUS_CODEC_BENCH_PROFILE")) |what| {
            // Repeats one native operation for a profiler to sample.
            const frame = try referenceEncode(gpa, data, q, 22);
            defer gpa.free(frame);
            const decode = std.mem.eql(u8, std.mem.span(what), "decode");
            for (0..if (decode) @as(usize, 3000) else 300) |_| {
                const r = if (decode) try bdec.decompressAlloc(gpa, frame, data.len, .{}) else try benc.compressAlloc(gpa, data, .{ .quality = q, .lgwin = 22 });
                gpa.free(r);
            }
            continue;
        }
        const rounds: usize = if (q >= 10) @as(usize, 2) else 4;
        var best_c: u64 = std.math.maxInt(u64);
        var best_z: u64 = std.math.maxInt(u64);
        var best_dc: u64 = std.math.maxInt(u64);
        var best_dz: u64 = std.math.maxInt(u64);
        var size: usize = 0;
        for (0..rounds) |_| {
            const t0 = nowNs();
            const want = try referenceEncode(gpa, data, q, 22);
            const t1 = nowNs();
            defer gpa.free(want);
            const got = try benc.compressAlloc(gpa, data, .{ .quality = q, .lgwin = 22 });
            const t2 = nowNs();
            defer gpa.free(got);
            if (!std.mem.eql(u8, got, want)) return error.TestUnexpectedResult;
            best_c = @min(best_c, t1 - t0);
            best_z = @min(best_z, t2 - t1);
            size = got.len;
            var out_len = data.len;
            const out = try gpa.alloc(u8, data.len);
            defer gpa.free(out);
            const t3 = nowNs();
            if (c.BrotliDecoderDecompress(want.len, want.ptr, &out_len, out.ptr) != 1) return error.ReferenceFailed;
            const t4 = nowNs();
            const mine = try bdec.decompressAlloc(gpa, want, data.len, .{});
            const t5 = nowNs();
            defer gpa.free(mine);
            best_dc = @min(best_dc, t4 - t3);
            best_dz = @min(best_dz, t5 - t4);
        }
        const mb = @as(f64, @floatFromInt(data.len)) / (1 << 20);
        const f = struct {
            fn rate(m: f64, ns: u64) f64 {
                return m / (@as(f64, @floatFromInt(ns)) / 1e9);
            }
            fn ratio(a: u64, b: u64) f64 {
                return @as(f64, @floatFromInt(a)) / @as(f64, @floatFromInt(b));
            }
        };
        std.debug.print("q{d:>2} ratio {d:.2}: encode reference {d:>7.1} MiB/s, native {d:>7.1} MiB/s ({d:.2}x), decode reference {d:>6.0} MiB/s, native {d:>6.0} MiB/s ({d:.2}x)\n", .{
            q,                   f.ratio(data.len, size), f.rate(mb, best_c),        f.rate(mb, best_z), f.ratio(best_c, best_z),
            f.rate(mb, best_dc), f.rate(mb, best_dz),     f.ratio(best_dc, best_dz),
        });
    }
}

/// Counts the bytes in use and fills every new allocation with 0xA5, so
/// an encoder that reads memory it never wrote gives different output.
const CheckingAllocator = struct {
    child: std.mem.Allocator,
    cur: usize = 0,
    peak: usize = 0,
    fn allocator(self: *CheckingAllocator) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn alloc(ctx: *anyopaque, n: usize, a: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *CheckingAllocator = @ptrCast(@alignCast(ctx));
        const p = self.child.rawAlloc(n, a, ra) orelse return null;
        @memset(p[0..n], 0xA5);
        self.cur += n;
        self.peak = @max(self.peak, self.cur);
        return p;
    }
    fn resize(ctx: *anyopaque, m: []u8, a: std.mem.Alignment, n: usize, ra: usize) bool {
        const self: *CheckingAllocator = @ptrCast(@alignCast(ctx));
        if (!self.child.rawResize(m, a, n, ra)) return false;
        if (n > m.len) @memset(m.ptr[m.len..n], 0xA5);
        self.cur = self.cur - m.len + n;
        self.peak = @max(self.peak, self.cur);
        return true;
    }
    fn remap(ctx: *anyopaque, m: []u8, a: std.mem.Alignment, n: usize, ra: usize) ?[*]u8 {
        const self: *CheckingAllocator = @ptrCast(@alignCast(ctx));
        const p = self.child.rawRemap(m, a, n, ra) orelse return null;
        if (n > m.len) @memset(p[m.len..n], 0xA5);
        self.cur = self.cur - m.len + n;
        self.peak = @max(self.peak, self.cur);
        return p;
    }
    fn free(ctx: *anyopaque, m: []u8, a: std.mem.Alignment, ra: usize) void {
        const self: *CheckingAllocator = @ptrCast(@alignCast(ctx));
        self.child.rawFree(m, a, ra);
        self.cur -= m.len;
    }
};

test "brotli encoder memory follows the input and not the window" {
    const gpa = std.testing.allocator;
    const data = try gpa.alloc(u8, 100_000);
    defer gpa.free(data);
    datagen.genBuffer(data, 0.5, 0, 1);
    for (0..12) |q| {
        // Quality 3 uses the rolling hash of the reference for large
        // windows, with a table of fixed size.
        if (q == 3) continue;
        var peaks: [2]usize = undefined;
        for ([_]u5{ 22, 30 }, &peaks) |lgwin, *peak| {
            var checking: CheckingAllocator = .{ .child = gpa };
            const out = try benc.compressAlloc(checking.allocator(), data, .{ .quality = @intCast(q), .lgwin = lgwin });
            gpa.free(out);
            peak.* = checking.peak;
        }
        // The distance alphabet of a large window takes a few more bytes.
        const slack = 64 << 10;
        if (peaks[1] > peaks[0] + slack) std.debug.print("q{d}: {d} KiB with a window of 4 MiB, {d} KiB with 1 GiB\n", .{ q, peaks[0] >> 10, peaks[1] >> 10 });
        try std.testing.expect(peaks[1] <= peaks[0] + slack);
    }
}
