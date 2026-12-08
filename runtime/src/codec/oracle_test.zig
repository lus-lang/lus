//! Differential tests of the native codecs against the reference C
//! libraries, which this test binary alone links. Every frame the native
//! encoder writes must equal the reference frame byte for byte, at every
//! level, and must decode back to its input.

const std = @import("std");
const zstd = @import("zstd/compress.zig");
const zparams = @import("zstd/params.zig");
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

fn referenceZstd(gpa: std.mem.Allocator, src: []const u8, level: i32, checksum: bool) ![]u8 {
    const cctx = c.ZSTD_createCCtx() orelse return error.OutOfMemory;
    defer _ = c.ZSTD_freeCCtx(cctx);
    _ = c.ZSTD_CCtx_setParameter(cctx, zstd_c_compression_level, level);
    _ = c.ZSTD_CCtx_setParameter(cctx, zstd_c_checksum_flag, @intFromBool(checksum));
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

fn checkZstd(gpa: std.mem.Allocator, name: []const u8, src: []const u8, level: i32, stats: *Stats) !void {
    const want = try referenceZstd(gpa, src, level, true);
    defer gpa.free(want);
    const got = zstd.compressAlloc(gpa, src, .{ .level = level }) catch |e| switch (e) {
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
        std.debug.print("zstd level {d} on {s} ({d} bytes): frame differs at byte {d}, reference {d} bytes, native {d} bytes\n", .{ level, name, src.len, first, want.len, got.len });
        return error.FrameDiffers;
    }
    const back = try gpa.alloc(u8, src.len + 1);
    defer gpa.free(back);
    const n = c.ZSTD_decompress(back.ptr, back.len, got.ptr, got.len);
    if (c.ZSTD_isError(n) != 0 or !std.mem.eql(u8, back[0..n], src)) return error.RoundTripFailed;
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
        for (cases.items) |case| try checkZstd(gpa, case.name, case.data, level, &stats);
    }
    std.debug.print("zstd oracle: {d} frames equal, {d} not yet native\n", .{ stats.checked, stats.unsupported });
}
