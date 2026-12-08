//! Differential tests of the native codecs against the reference C
//! libraries, which this test binary alone links. Every frame the native
//! encoder writes must equal the reference frame byte for byte, at every
//! level, and must decode back to its input.

const std = @import("std");
const zstd = @import("zstd/compress.zig");
const zparams = @import("zstd/params.zig");
const zdec = @import("zstd/decompress.zig");
const datagen = @import("datagen.zig");

const c = struct {
    extern fn ZSTD_createCCtx() ?*anyopaque;
    extern fn ZSTD_freeCCtx(cctx: ?*anyopaque) usize;
    extern fn ZSTD_CCtx_setParameter(cctx: ?*anyopaque, param: c_int, value: c_int) usize;
    extern fn ZSTD_compress2(cctx: ?*anyopaque, dst: [*]u8, cap: usize, src: [*]const u8, size: usize) usize;
    extern fn ZSTD_compressBound(size: usize) usize;
    extern fn ZSTD_isError(code: usize) c_uint;
    extern fn ZSTD_getErrorName(code: usize) [*:0]const u8;
    extern fn ZSTD_decompress(dst: [*]u8, cap: usize, src: [*]const u8, size: usize) usize;
};

const zstd_c_compression_level = 100;
const zstd_c_checksum_flag = 201;
const zstd_c_window_log = 101;
const zstd_c_enable_long_distance_matching = 160;

fn referenceZstd(gpa: std.mem.Allocator, src: []const u8, opts: zstd.Options) ![]u8 {
    const cctx = c.ZSTD_createCCtx() orelse return error.OutOfMemory;
    defer _ = c.ZSTD_freeCCtx(cctx);
    _ = c.ZSTD_CCtx_setParameter(cctx, zstd_c_compression_level, opts.level);
    _ = c.ZSTD_CCtx_setParameter(cctx, zstd_c_checksum_flag, @intFromBool(opts.checksum));
    _ = c.ZSTD_CCtx_setParameter(cctx, zstd_c_enable_long_distance_matching, @backingInt(opts.long_distance));
    _ = c.ZSTD_CCtx_setParameter(cctx, zstd_c_window_log, opts.window_log);
    const cap = c.ZSTD_compressBound(src.len);
    const buf = try gpa.alloc(u8, cap);
    errdefer gpa.free(buf);
    const n = c.ZSTD_compress2(cctx, buf.ptr, cap, src.ptr, src.len);
    if (c.ZSTD_isError(n) != 0) {
        std.debug.print("reference zstd failed: {s}\n", .{c.ZSTD_getErrorName(n)});
        return error.ReferenceFailed;
    }
    return gpa.realloc(buf, n);
}

const Stats = struct {
    checked: usize = 0,
    unsupported: usize = 0,
};

fn checkZstd(gpa: std.mem.Allocator, name: []const u8, src: []const u8, opts: zstd.Options, stats: *Stats) !void {
    const want = try referenceZstd(gpa, src, opts);
    defer gpa.free(want);
    const got = zstd.compressAlloc(gpa, src, opts) catch |e| switch (e) {
        error.Unsupported => {
            stats.unsupported += 1;
            return;
        },
        else => return e,
    };
    defer gpa.free(got);
    stats.checked += 1;
    if (!std.mem.eql(u8, want, got)) {
        const first = std.mem.indexOfDiff(u8, want, got) orelse 0;
        std.debug.print("zstd level {d} ldm {t} window {d} on {s} ({d} bytes): frame differs at byte {d}, reference {d} bytes, native {d} bytes\n", .{ opts.level, opts.long_distance, opts.window_log, name, src.len, first, want.len, got.len });
        return error.FrameDiffers;
    }
    const back = try gpa.alloc(u8, src.len + 1);
    defer gpa.free(back);
    const n = c.ZSTD_decompress(back.ptr, back.len, got.ptr, got.len);
    if (c.ZSTD_isError(n) != 0 or !std.mem.eql(u8, back[0..n], src)) return error.RoundTripFailed;
    const mine = zdec.decompressAlloc(gpa, got, src.len) catch |e| {
        std.debug.print("native zstd decoder failed with {t} on level {d} {s} ({d} bytes)\n", .{ e, opts.level, name, src.len });
        return error.RoundTripFailed;
    };
    defer gpa.free(mine);
    if (!std.mem.eql(u8, mine, src)) return error.RoundTripFailed;
}

const Case = struct { name: []const u8, data: []u8 };

fn corpus(gpa: std.mem.Allocator) !std.ArrayList(Case) {
    var cases: std.ArrayList(Case) = .empty;
    const sizes = [_]usize{ 0, 1, 2, 7, 8, 9, 31, 100, 1000, 4096, 16 * 1024, 16 * 1024 + 1, 100_000, 128 * 1024, 128 * 1024 + 1, 256 * 1024 + 1, 700_000 };
    const probas = [_]f64{ 0.0, 0.05, 0.3, 0.5, 0.8, 0.95, 1.0 };
    var seed: u32 = 1;
    for (sizes) |size| {
        for (probas) |p| {
            const buf = try gpa.alloc(u8, size);
            datagen.genBuffer(buf, p, 0, seed);
            seed +%= 0x9E3779B9;
            try cases.append(gpa, .{ .name = try std.fmt.allocPrint(gpa, "datagen p={d} size={d}", .{ p, size }), .data = buf });
        }
    }
    {
        // A run of one byte, which the encoder stores as RLE blocks
        // after the first block.
        const buf = try gpa.alloc(u8, 300_000);
        @memset(buf, 'z');
        try cases.append(gpa, .{ .name = try gpa.dupe(u8, "one byte repeated"), .data = buf });
    }
    const io = std.testing.io;
    const goldens = [_][]const u8{ "PR-3517-block-splitter-corruption-test", "http", "huffman-compressed-larger", "large-literal-and-match-lengths" };
    for (goldens) |name| {
        const path = try std.fmt.allocPrint(gpa, "zstd/golden-compression/{s}", .{name});
        const data = try std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(1 << 24));
        try cases.append(gpa, .{ .name = try std.fmt.allocPrint(gpa, "golden {s}", .{name}), .data = data });
    }
    return cases;
}

test "zstd frames equal the reference at every level" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const gpa = std.testing.allocator;
    var cases = try corpus(arena);
    _ = &cases;
    var stats: Stats = .{};
    const levels = [_]i32{ -131072, -1000, -50, -5, -1, 0 } ++ blk: {
        var l: [zparams.max_clevel]i32 = undefined;
        for (&l, 1..) |*x, i| x.* = @intCast(i);
        break :blk l;
    };
    for (levels) |level| {
        for (cases.items) |case| try checkZstd(gpa, case.name, case.data, .{ .level = level }, &stats);
    }
    std.debug.print("zstd oracle: {d} frames equal, {d} not yet native\n", .{ stats.checked, stats.unsupported });
}

/// Data whose matches lie far apart: random blocks that recur after
/// other random blocks, so only a long window or long distance matching
/// finds them.
fn farRepeats(gpa: std.mem.Allocator, block: usize, blocks: usize, seed: u64) ![]u8 {
    var prng = std.Random.DefaultPrng.init(seed);
    const random = prng.random();
    const distinct = try gpa.alloc(u8, block * 3);
    defer gpa.free(distinct);
    random.bytes(distinct);
    const buf = try gpa.alloc(u8, block * blocks);
    for (0..blocks) |i| {
        const pick = random.uintLessThan(usize, 3);
        @memcpy(buf[i * block ..][0..block], distinct[pick * block ..][0..block]);
        // A few changed bytes cut the long matches short.
        for (0..4) |_| buf[i * block + random.uintLessThan(usize, block)] = random.int(u8);
    }
    return buf;
}

test "zstd frames equal the reference with long distance matching and set windows" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const gpa = std.testing.allocator;
    var cases: std.ArrayList(Case) = .empty;
    const shapes = [_]struct { block: usize, blocks: usize }{ .{ .block = 1000, .blocks = 40 }, .{ .block = 70_000, .blocks = 9 }, .{ .block = 300_000, .blocks = 7 } };
    for (shapes, 0..) |shape, i| {
        try cases.append(arena, .{ .name = try std.fmt.allocPrint(arena, "far repeats {d}x{d}", .{ shape.blocks, shape.block }), .data = try farRepeats(arena, shape.block, shape.blocks, i + 1) });
    }
    for ([_]f64{ 0.3, 0.8 }) |p| {
        const buf = try arena.alloc(u8, 1_500_000);
        datagen.genBuffer(buf, p, 0, 77);
        try cases.append(arena, .{ .name = try std.fmt.allocPrint(arena, "datagen p={d} size={d}", .{ p, buf.len }), .data = buf });
    }
    {
        const buf = try arena.alloc(u8, 2_500_000);
        @memset(buf, 'q');
        try cases.append(arena, .{ .name = "one byte repeated", .data = buf });
    }
    var stats: Stats = .{};
    const levels = [_]i32{ -5, 1, 2, 3, 4, 5, 6, 7, 8, 9, 12, 13, 15, 16, 17, 18, 19, 20, 21, 22 };
    for (levels) |level| {
        for (cases.items) |case| {
            try checkZstd(gpa, case.name, case.data, .{ .level = level, .long_distance = .enable }, &stats);
            try checkZstd(gpa, case.name, case.data, .{ .level = level, .long_distance = .enable, .window_log = 17 }, &stats);
            try checkZstd(gpa, case.name, case.data, .{ .level = level, .window_log = 10 }, &stats);
        }
    }
    std.debug.print("zstd long distance oracle: {d} frames equal\n", .{stats.checked});
}

test "zstd level 22 turns long distance matching on past 64 MiB" {
    const gpa = std.testing.allocator;
    // Far repeats of 1 MiB blocks keep the input compressible, so the
    // slowest level finishes in seconds.
    const data = try farRepeats(gpa, 1 << 20, 65, 9);
    defer gpa.free(data);
    try std.testing.expect((try zstd.cparamsFor(.{ .level = 22 }, data.len)).ldm);
    var stats: Stats = .{};
    try checkZstd(gpa, "far repeats 65x1MiB", data, .{ .level = 22 }, &stats);
    try checkZstd(gpa, "far repeats 65x1MiB", data, .{ .level = 19, .long_distance = .enable }, &stats);
}

// Decodes `input` with both decoders and fails unless they agree: the
// native decoder succeeds only where the reference succeeds, with the same
// bytes, and fails wherever the reference fails. The checks of the format
// specification that the reference skips, and the output limit, are the
// only places where the native decoder may fail alone.
const Allowed = enum { block, window, limit };
var allowed_ref_ok = [3]usize{ 0, 0, 0 };

fn compareDecode(gpa: std.mem.Allocator, input: []const u8, scratch: []u8) !enum { both_ok, both_failed, allowed } {
    const limit = scratch.len - (1 << 20);
    const n = c.ZSTD_decompress(scratch.ptr, scratch.len, input.ptr, input.len);
    const ref_ok = c.ZSTD_isError(n) == 0;
    const mine = zdec.decompressAlloc(gpa, input, limit) catch |e| switch (e) {
        error.BlockTooLarge, error.WindowExceeded, error.OutputTooLarge => {
            if (ref_ok) allowed_ref_ok[
                @backingInt(@as(Allowed, switch (e) {
                    error.BlockTooLarge => .block,
                    error.WindowExceeded => .window,
                    else => .limit,
                }))
            ] += 1;
            return .allowed;
        },
        error.OutOfMemory => return e,
        else => {
            if (ref_ok) {
                std.debug.print("native decoder failed with {t} where the reference wrote {d} bytes\n", .{ e, n });
                return error.DecoderDisagrees;
            }
            return .both_failed;
        },
    };
    defer gpa.free(mine);
    if (!ref_ok) {
        std.debug.print("native decoder wrote {d} bytes where the reference failed with {s}\n", .{ mine.len, c.ZSTD_getErrorName(n) });
        return error.DecoderDisagrees;
    }
    if (!std.mem.eql(u8, mine, scratch[0..n])) {
        std.debug.print("decoders wrote different bytes: native {d}, reference {d}, first difference at {d}\n", .{ mine.len, n, std.mem.indexOfDiff(u8, mine, scratch[0..n]) orelse 0 });
        return error.DecoderDisagrees;
    }
    return .both_ok;
}

fn readTestFile(gpa: std.mem.Allocator, path: []const u8) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, gpa, .limited(64 << 20));
}

test "zstd golden frames decode like the reference" {
    const gpa = std.testing.allocator;
    const scratch = try gpa.alloc(u8, 8 << 20);
    defer gpa.free(scratch);
    const ok = [_][]const u8{ "block-128k.zst", "empty-block.zst", "rle-first-block.zst", "zeroSeq_2B.zst" };
    for (ok) |name| {
        const path = try std.fmt.allocPrint(gpa, "zstd/golden-decompression/{s}", .{name});
        defer gpa.free(path);
        const data = try readTestFile(gpa, path);
        defer gpa.free(data);
        try std.testing.expectEqual(.both_ok, try compareDecode(gpa, data, scratch));
    }
    const bad = [_][]const u8{ "off0.bin.zst", "truncated_huff_state.zst", "zeroSeq_extraneous.zst" };
    for (bad) |name| {
        const path = try std.fmt.allocPrint(gpa, "zstd/golden-decompression-errors/{s}", .{name});
        defer gpa.free(path);
        const data = try readTestFile(gpa, path);
        defer gpa.free(data);
        try std.testing.expectEqual(.both_failed, try compareDecode(gpa, data, scratch));
    }
}

// Seed frames for the mutation tests: every literals and sequences mode
// the encoder reaches, from small inputs so that a mutation lands in an
// interesting place often.
fn seedFrames(gpa: std.mem.Allocator) !std.ArrayList([]u8) {
    var frames: std.ArrayList([]u8) = .empty;
    const sizes = [_]usize{ 1, 20, 300, 1500, 5000, 20_000, 70_000, 140_000 };
    const probas = [_]f64{ 0.0, 0.1, 0.5, 0.9 };
    const levels = [_]i32{ -3, 1, 3, 9, 19 };
    var seed: u32 = 7;
    for (sizes) |size| {
        for (probas) |p| {
            const buf = try gpa.alloc(u8, size);
            defer gpa.free(buf);
            datagen.genBuffer(buf, p, 0, seed);
            seed +%= 0x9E3779B9;
            for (levels) |level| {
                try frames.append(gpa, try zstd.compressAlloc(gpa, buf, .{ .level = level, .checksum = level == 19 }));
            }
        }
    }
    return frames;
}

test "zstd mutated frames decode like the reference" {
    const gpa = std.testing.allocator;
    var frames = try seedFrames(gpa);
    defer {
        for (frames.items) |f| gpa.free(f);
        frames.deinit(gpa);
    }
    const scratch = try gpa.alloc(u8, 5 << 20);
    defer gpa.free(scratch);
    var prng = std.Random.DefaultPrng.init(0x5EED);
    const r = prng.random();
    var counts = [3]usize{ 0, 0, 0 };
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    const rounds = 120_000;
    for (0..rounds) |round| {
        const frame = frames.items[r.uintLessThan(usize, frames.items.len)];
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
        const outcome = compareDecode(gpa, buf.items, scratch) catch |e| {
            std.debug.print("round {d}: input of {d} bytes\n", .{ round, buf.items.len });
            return e;
        };
        counts[@backingInt(outcome)] += 1;
    }
    std.debug.print("zstd mutation rounds: {d} decoded, {d} rejected by both, {d} rejected by the native checks ({d} block, {d} window, {d} limit where the reference decoded)\n", .{ counts[0], counts[1], counts[2], allowed_ref_ok[0], allowed_ref_ok[1], allowed_ref_ok[2] });
}

fn nowNs() u64 {
    return @intCast(std.Io.Clock.Timestamp.now(std.testing.io, .awake).raw.nanoseconds);
}

// Decode throughput of both decoders, run with LUS_CODEC_BENCH=1 in the
// environment. It prints and checks nothing.
test "zstd decode speed" {
    if (std.c.getenv("LUS_CODEC_BENCH") == null) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    var inputs: std.ArrayList(Case) = .empty;
    defer {
        for (inputs.items) |case| gpa.free(case.data);
        inputs.deinit(gpa);
    }
    {
        // The Zig sources of the runtime, a text corpus with real structure.
        var text: std.ArrayList(u8) = .empty;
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
        try inputs.append(gpa, .{ .name = "runtime sources", .data = try text.toOwnedSlice(gpa) });
    }
    for ([_]f64{ 0.3, 0.7 }) |p| {
        const buf = try gpa.alloc(u8, 16 << 20);
        datagen.genBuffer(buf, p, 0, 42);
        try inputs.append(gpa, .{ .name = if (p < 0.5) "datagen p=0.3" else "datagen p=0.7", .data = buf });
    }
    for (inputs.items) |case| {
        for ([_]i32{ 1, 3, 9, 19 }) |level| {
            const frame = try zstd.compressAlloc(gpa, case.data, .{ .level = level, .checksum = std.c.getenv("LUS_CODEC_BENCH_CHECKSUM") != null });
            defer gpa.free(frame);
            const out = try gpa.alloc(u8, case.data.len);
            defer gpa.free(out);
            const rounds: usize = @max(3, (if (std.c.getenv("LUS_CODEC_BENCH_LONG") != null) @as(usize, 4096 << 20) else 256 << 20) / case.data.len);
            var best_c: u64 = std.math.maxInt(u64);
            var best_z: u64 = std.math.maxInt(u64);
            for (0..rounds) |_| {
                const t0 = nowNs();
                const n = c.ZSTD_decompress(out.ptr, out.len, frame.ptr, frame.len);
                const t1 = nowNs();
                if (c.ZSTD_isError(n) != 0) return error.ReferenceFailed;
                best_c = @min(best_c, t1 - t0);
                const t2 = nowNs();
                _ = try zdec.decompress(gpa, out, frame);
                const t3 = nowNs();
                best_z = @min(best_z, t3 - t2);
            }
            const mb = @as(f64, @floatFromInt(case.data.len)) / (1 << 20);
            std.debug.print("{s:<16} level {d:>2} ratio {d:.2}: reference {d:>6.0} MiB/s, native {d:>6.0} MiB/s ({d:.2}x)\n", .{
                case.name,                                                                   level,
                @as(f64, @floatFromInt(case.data.len)) / @as(f64, @floatFromInt(frame.len)), mb / (@as(f64, @floatFromInt(best_c)) / 1e9),
                mb / (@as(f64, @floatFromInt(best_z)) / 1e9),                                @as(f64, @floatFromInt(best_c)) / @as(f64, @floatFromInt(best_z)),
            });
        }
    }
}

test {
    _ = zdec;
    _ = @import("brotli_oracle_test.zig");
}
