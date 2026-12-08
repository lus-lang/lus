//! One-shot Zstandard compression: the frame, its blocks, and the choice
//! of match finder for each level (Zstandard 1.5.7, `ZSTD_compress2` with
//! the content size and an optional checksum). The output is identical,
//! byte for byte, to the reference library with a fresh context.

const std = @import("std");
const params = @import("params.zig");
const match = @import("match.zig");
const sequences = @import("sequences.zig");
const presplit = @import("presplit.zig");
const fast = @import("fast.zig");
const dfast = @import("dfast.zig");
const lazy = @import("lazy.zig");
const opt = @import("opt.zig");
const split = @import("split.zig");
const ldm = @import("ldm.zig");

const CParams = params.CParams;
const Strategy = params.Strategy;
const MatchState = match.MatchState;
const SeqStore = sequences.SeqStore;
const BlockState = sequences.BlockState;

pub const magic_number: u32 = 0xFD2FB528;
const block_header_size = 3;
const min_cblock_size = 2;
const frame_header_size_max = 18;
const rle_max_length = 25;

pub const Error = error{ OutOfMemory, DstSizeTooSmall, Unsupported } || error{ Generic, TableLogTooLarge };

pub const Switch = enum { auto, enable, disable };

pub const Options = struct {
    level: i32 = params.default_clevel,
    checksum: bool = true,
    /// Long distance matching, which the levels turn on by themselves
    /// for windows of 128 MiB from btopt up. Turned on here, it raises
    /// the window to 128 MiB unless `window_log` sets it.
    long_distance: Switch = .auto,
    /// The base-2 logarithm of the window, from 10 to 31, or 0 for the
    /// level's own window. The window never grows past the input.
    window_log: u8 = 0,
};

/// The parameters for `opts` and a source of `src_size` bytes
/// (`ZSTD_getCParamsFromCCtxParams`).
pub fn cparamsFor(opts: Options, src_size: u64) error{Unsupported}!struct { cp: CParams, ldm: bool } {
    if (opts.window_log != 0 and (opts.window_log < params.windowlog_absolutemin or opts.window_log > 31)) return error.Unsupported;
    const level = std.math.clamp(opts.level, params.min_clevel, params.max_clevel);
    var cp = params.forLevelUnadjusted(level, src_size);
    if (opts.long_distance == .enable) cp.window_log = ldm.default_window_log;
    if (opts.window_log != 0) cp.window_log = opts.window_log;
    cp = params.adjust(cp, src_size);
    const use_ldm = switch (opts.long_distance) {
        .auto => params.useLdm(cp),
        .enable => true,
        .disable => false,
    };
    return .{ .cp = cp, .ldm = use_ldm };
}

/// `ZSTD_compressBound`: the largest frame that `src_size` bytes can
/// produce.
pub fn compressBound(src_size: usize) usize {
    const margin: usize = if (src_size < 128 * 1024) (128 * 1024 - src_size) >> 11 else 0;
    return src_size + (src_size >> 8) + margin;
}

const BlockType = enum(u2) { raw = 0, rle = 1, compressed = 2 };

inline fn writeLE24(dst: []u8, v: u32) void {
    dst[0] = @truncate(v);
    dst[1] = @truncate(v >> 8);
    dst[2] = @truncate(v >> 16);
}

fn blockHeader(last: bool, typ: BlockType, size: usize) u32 {
    return @as(u32, @intFromBool(last)) + (@as(u32, @backingInt(typ)) << 1) + @as(u32, @intCast(size << 3));
}

fn noCompressBlock(dst: []u8, src: []const u8, last: bool) Error!usize {
    if (src.len + block_header_size > dst.len) return error.DstSizeTooSmall;
    writeLE24(dst, blockHeader(last, .raw, src.len));
    @memcpy(dst[block_header_size..][0..src.len], src);
    return block_header_size + src.len;
}

fn isRle(src: []const u8) bool {
    for (src[1..]) |b| if (b != src[0]) return false;
    return true;
}

fn writeFrameHeader(dst: []u8, cp: CParams, checksum: bool, pledged: u64) usize {
    const window_size: u64 = @as(u64, 1) << @intCast(cp.window_log);
    const single_segment = window_size >= pledged;
    const window_log_byte: u8 = @intCast((cp.window_log - params.windowlog_absolutemin) << 3);
    const fcs_code: u8 = @as(u8, @intFromBool(pledged >= 256)) + @intFromBool(pledged >= 65536 + 256) + @intFromBool(pledged >= 0xFFFFFFFF);
    const fhd: u8 = (@as(u8, @intFromBool(checksum)) << 2) + (@as(u8, @intFromBool(single_segment)) << 5) + (fcs_code << 6);
    std.mem.writeInt(u32, dst[0..4], magic_number, .little);
    var pos: usize = 4;
    dst[pos] = fhd;
    pos += 1;
    if (!single_segment) {
        dst[pos] = window_log_byte;
        pos += 1;
    }
    switch (fcs_code) {
        0 => if (single_segment) {
            dst[pos] = @truncate(pledged);
            pos += 1;
        },
        1 => {
            std.mem.writeInt(u16, dst[pos..][0..2], @intCast(pledged - 256), .little);
            pos += 2;
        },
        2 => {
            std.mem.writeInt(u32, dst[pos..][0..4], @intCast(pledged), .little);
            pos += 4;
        },
        else => {
            std.mem.writeInt(u64, dst[pos..][0..8], pledged, .little);
            pos += 8;
        },
    }
    return pos;
}

const BlockCompressor = *const fn (ms: *MatchState, ss: *SeqStore, rep: *[3]u32, istart: usize, src_size: usize) usize;

fn selectBlockCompressor(cp: CParams) BlockCompressor {
    return switch (cp.strategy) {
        .fast => fast.compressBlock,
        .dfast => dfast.compressBlock,
        .greedy => if (params.useRowMatchFinder(cp)) lazy.greedyRow else lazy.greedy,
        .lazy => if (params.useRowMatchFinder(cp)) lazy.lazyRow else lazy.lazy,
        .lazy2 => if (params.useRowMatchFinder(cp)) lazy.lazy2Row else lazy.lazy2,
        .btlazy2 => lazy.btlazy2,
        .btopt => opt.btopt,
        .btultra => opt.btultra,
        .btultra2 => opt.btultra2,
    };
}

const Context = struct {
    gpa: std.mem.Allocator,
    cp: CParams,
    ms: MatchState,
    ss: SeqStore,
    states: [2]BlockState = .{ .{}, .{} },
    prev: u1 = 0,
    is_first_block: bool = true,
    block_size_max: usize,
    compressor: BlockCompressor,
    split_ws: presplit.Workspace = .{},
    ldm_state: ?*ldm.State = null,

    fn prevState(c: *Context) *BlockState {
        return &c.states[c.prev];
    }
    fn nextState(c: *Context) *BlockState {
        return &c.states[c.prev ^ 1];
    }
    fn confirm(c: *Context) void {
        c.prev ^= 1;
    }

    fn disableLiteralCompression(c: *const Context) bool {
        return c.cp.strategy == .fast and c.cp.target_length > 0;
    }

    /// `ZSTD_buildSeqStore`. Returns false when the block is too small to
    /// try.
    fn buildSeqStore(c: *Context, src: []const u8) Error!bool {
        if (src.len < min_cblock_size + block_header_size + 1 + 1) return false;
        c.ss.reset();
        const ms = &c.ms;
        const curr: u32 = @intCast(c.windowIndex(src.ptr));
        if (curr > ms.next_to_update + 384) ms.next_to_update = curr - @min(192, curr - ms.next_to_update - 384);
        c.nextState().rep = c.prevState().rep;
        const last_ll = if (c.ldm_state) |ls| blk: {
            var rs: match.RawSeqStore = .{ .seq = ls.seq_buf };
            ls.generateSequences(&rs, src) catch return error.DstSizeTooSmall;
            break :blk ldm.blockCompress(&rs, ms, &c.ss, &c.nextState().rep, c.compressor, curr, src.len);
        } else c.compressor(ms, &c.ss, &c.nextState().rep, curr, src.len);
        c.ss.storeLastLiterals(src[src.len - last_ll ..]);
        return true;
    }

    fn entropyOptions(c: *const Context) sequences.EntropyOptions {
        return .{ .strategy = c.cp.strategy, .disable_literal_compression = c.disableLiteralCompression() };
    }

    /// `ZSTD_compressBlock_internal` for a frame. Returns 0 for a block to
    /// store raw and 1 for a block of one repeated byte.
    fn compressBlockInternal(c: *Context, dst: []u8, src: []const u8) Error!usize {
        var c_size: usize = 0;
        if (try c.buildSeqStore(src)) {
            c_size = try sequences.entropyCompressSeqStore(&c.ss, &c.prevState().entropy, &c.nextState().entropy, c.entropyOptions(), dst, src.len);
            if (!c.is_first_block and c_size < rle_max_length and isRle(src)) {
                c_size = 1;
                dst[0] = src[0];
            }
        }
        if (c_size > 1) c.confirm();
        return c_size;
    }

    fn splitEnv(c: *Context) split.Env {
        return .{
            .prev = &c.prevState().entropy,
            .next = &c.nextState().entropy,
            .strategy = c.cp.strategy,
            .disable_literal_compression = c.disableLiteralCompression(),
        };
    }

    /// `ZSTD_compressSeqStore_singleBlock`: one block with its header.
    fn compressSeqStoreSingle(c: *Context, ss: *SeqStore, d_rep: *[3]u32, c_rep: *[3]u32, dst: []u8, src: []const u8, last: bool, is_partition: bool) Error!usize {
        const d_rep_original = d_rep.*;
        if (is_partition) split.resolveOffCodes(d_rep, c_rep, ss);
        if (dst.len < block_header_size) return error.DstSizeTooSmall;
        var c_seqs = try sequences.entropyCompressSeqStore(ss, &c.prevState().entropy, &c.nextState().entropy, c.entropyOptions(), dst[block_header_size..], src.len);
        if (!c.is_first_block and c_seqs < rle_max_length and isRle(src)) c_seqs = 1;
        if (c_seqs == 0) {
            d_rep.* = d_rep_original;
            return noCompressBlock(dst, src, last);
        }
        if (c_seqs == 1) {
            d_rep.* = d_rep_original;
            if (dst.len < block_header_size + 1) return error.DstSizeTooSmall;
            writeLE24(dst, blockHeader(last, .rle, src.len));
            dst[block_header_size] = src[0];
            return block_header_size + 1;
        }
        c.confirm();
        writeLE24(dst, blockHeader(last, .compressed, c_seqs));
        return block_header_size + c_seqs;
    }

    /// `ZSTD_compressBlock_splitBlock`: the block and its header, as one
    /// block or as several.
    fn compressBlockSplit(c: *Context, dst: []u8, src: []const u8, last: bool) Error!usize {
        if (!try c.buildSeqStore(src)) return noCompressBlock(dst, src, last);
        var partitions: [split.max_nb_block_splits + 1]u32 = undefined;
        const num_splits = split.deriveSplits(c.splitEnv(), &c.ss, &partitions);
        var d_rep = c.prevState().rep;
        var c_rep = c.prevState().rep;
        if (num_splits == 0) return c.compressSeqStoreSingle(&c.ss, &d_rep, &c_rep, dst, src, last, false);

        var curr = split.deriveChunk(&c.ss, 0, partitions[0]);
        var next = curr;
        var ip: usize = 0;
        var op: usize = 0;
        var src_total: usize = 0;
        for (0..num_splits + 1) |i| {
            const last_partition = i == num_splits;
            var src_bytes = split.countLiterals(&curr) + split.countMatches(&curr);
            src_total += src_bytes;
            var last_block = false;
            if (last_partition) {
                src_bytes += src.len - src_total;
                last_block = last;
            } else {
                next = split.deriveChunk(&c.ss, partitions[i], partitions[i + 1]);
            }
            op += try c.compressSeqStoreSingle(&curr, &d_rep, &c_rep, dst[op..], src[ip..][0..src_bytes], last_block, true);
            ip += src_bytes;
            curr = next;
        }
        c.prevState().rep = d_rep;
        return op;
    }

    fn optimalBlockSize(c: *Context, src: []const u8, savings: i64) usize {
        const split_levels = [_]usize{ 0, 0, 1, 2, 2, 3, 3, 4, 4, 4 };
        if (src.len < 128 * 1024 or c.block_size_max < 128 * 1024) return @min(src.len, c.block_size_max);
        if (savings < 3) return 128 * 1024;
        return presplit.splitBlock(src[0..c.block_size_max], split_levels[@backingInt(c.cp.strategy)], &c.split_ws);
    }

    fn compressFrameChunk(c: *Context, dst: []u8, src: []const u8) Error!usize {
        var remaining = src.len;
        var ip: [*]const u8 = src.ptr;
        var op: usize = 0;
        var savings: i64 = 0;
        const use_splitter = params.useBlockSplitter(c.cp);
        while (remaining > 0) {
            const block_size = c.optimalBlockSize(ip[0..remaining], savings);
            const last = block_size == remaining;
            if (dst.len - op < block_header_size + min_cblock_size + 1) return error.DstSizeTooSmall;
            c.ms.overflowCorrectIfNeeded(@intCast(c.windowIndex(ip)), @intCast(c.windowIndex(ip) + block_size));
            c.ms.enforceMaxDist(@intCast(c.windowIndex(ip)));
            if (c.ms.next_to_update < c.ms.low_limit) c.ms.next_to_update = c.ms.low_limit;

            const block = ip[0..block_size];
            const out = dst[op..];
            var c_size: usize = undefined;
            if (use_splitter) {
                c_size = try c.compressBlockSplit(out, block, last);
            } else {
                c_size = try c.compressBlockInternal(out[block_header_size..], block);
                if (c_size == 0) {
                    c_size = try noCompressBlock(out, block, last);
                } else {
                    const header = if (c_size == 1) blockHeader(last, .rle, block_size) else blockHeader(last, .compressed, c_size);
                    writeLE24(out, header);
                    c_size += block_header_size;
                }
            }
            savings += @as(i64, @intCast(block_size)) - @as(i64, @intCast(c_size));
            ip += block_size;
            remaining -= block_size;
            op += c_size;
            c.is_first_block = false;
        }
        return op;
    }

    fn windowIndex(c: *const Context, p: [*]const u8) usize {
        return @intFromPtr(p) - @intFromPtr(c.ms.base);
    }
};

/// Compresses `src` into one frame in `dst`, which must hold at least
/// `compressBound(src.len)` bytes, and returns the size of the frame.
pub fn compress(gpa: std.mem.Allocator, dst: []u8, src: []const u8, opts: Options) Error!usize {
    const sel = try cparamsFor(opts, src.len);
    const cp = sel.cp;
    if (dst.len < frame_header_size_max) return error.DstSizeTooSmall;
    var op = writeFrameHeader(dst, cp, opts.checksum, src.len);
    if (src.len > 0) {
        const compressor = selectBlockCompressor(cp);
        const window_size = @as(usize, 1) << @intCast(cp.window_log);
        const block_size_max = @min(params.block_size_max, @max(1, @min(window_size, src.len)));
        const divider: usize = if (cp.min_match == 3) 3 else 4;
        var ms = try MatchState.init(gpa, cp, src);
        defer ms.deinit(gpa);
        var opt_state: ?*opt.OptState = null;
        defer if (opt_state) |o| gpa.destroy(o);
        if (@backingInt(cp.strategy) >= @backingInt(Strategy.btopt)) {
            const o = try gpa.create(opt.OptState);
            o.* = .{};
            opt_state = o;
            ms.opt = o;
        }
        var ss = try SeqStore.init(gpa, block_size_max / divider + 1, block_size_max);
        defer ss.deinit(gpa);
        var ldm_state: ?ldm.State = null;
        defer if (ldm_state) |*ls| ls.deinit(gpa);
        if (sel.ldm) {
            var lp: ldm.Params = .{};
            lp.adjust(cp);
            ldm_state = try ldm.State.init(gpa, lp, src, block_size_max);
        }
        const c = try gpa.create(Context);
        defer gpa.destroy(c);
        c.* = .{
            .gpa = gpa,
            .cp = cp,
            .ms = ms,
            .ss = ss,
            .block_size_max = block_size_max,
            .compressor = compressor,
            .ldm_state = if (ldm_state) |*ls| ls else null,
        };
        op += try c.compressFrameChunk(dst[op..], src);
        ms = c.ms;
    } else {
        if (dst.len - op < block_header_size) return error.DstSizeTooSmall;
        writeLE24(dst[op..], blockHeader(true, .raw, 0));
        op += block_header_size;
    }
    if (opts.checksum) {
        if (dst.len - op < 4) return error.DstSizeTooSmall;
        const digest: u32 = @truncate(std.hash.XxHash64.hash(0, src));
        std.mem.writeInt(u32, dst[op..][0..4], digest, .little);
        op += 4;
    }
    return op;
}

/// Compresses `src` into a new allocation of exactly the frame's size.
pub fn compressAlloc(gpa: std.mem.Allocator, src: []const u8, opts: Options) Error![]u8 {
    const buf = try gpa.alloc(u8, compressBound(src.len) + frame_header_size_max);
    errdefer gpa.free(buf);
    const n = try compress(gpa, buf, src, opts);
    return gpa.realloc(buf, n);
}
