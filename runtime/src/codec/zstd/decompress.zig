//! The Zstandard decoder.
//!
//! It accepts exactly the frames that the reference library (Zstandard
//! 1.5.7, `ZSTD_decompress`) accepts and writes the same bytes for them,
//! with two checks of the format specification that the reference skips. A
//! block regenerates at most Block_Maximum_Size bytes, and a match reaches
//! back at most Window_Size bytes. A frame that breaks either fails with
//! `error.BlockTooLarge` or `error.WindowExceeded`. The differential tests
//! in `oracle_test.zig` hold the decoder to this on every frame the encoder
//! writes and on mutated frames.
//!
//! The Huffman decoders follow the reference's fast four stream loops,
//! which run whenever the table log is 11 and every stream is at least 8
//! bytes long, so a corrupt literals section that the reference accepts
//! decodes to the same bytes here.

const std = @import("std");
const sequences = @import("sequences.zig");

pub const Error = error{
    /// The input is not a valid frame.
    Corrupt,
    /// The input starts with neither a frame nor a skippable frame.
    UnknownFrame,
    /// The frame header sets a reserved bit.
    Unsupported,
    /// The frame header asks for a window larger than 2 GiB.
    WindowTooLarge,
    /// The frame names a dictionary.
    DictionaryRequired,
    /// The content checksum does not match the content.
    ChecksumMismatch,
    /// A block regenerates more than Block_Maximum_Size bytes.
    BlockTooLarge,
    /// A match reaches back further than the window.
    WindowExceeded,
    /// The content is larger than the output limit.
    OutputTooLarge,
    OutOfMemory,
};

const magic_number: u32 = 0xFD2FB528;
const skippable_magic: u32 = 0x184D2A50;
const skippable_mask: u32 = 0xFFFFFFF0;
const window_log_max = 31;
const window_log_min = 10;
const block_size_max = sequences.block_size_max;
const wildcopy = 32;

const ll_base = [36]u32{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 18, 20, 22, 24, 28, 32, 40, 48, 64, 0x80, 0x100, 0x200, 0x400, 0x800, 0x1000, 0x2000, 0x4000, 0x8000, 0x10000 };
const ml_base = [53]u32{ 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31, 32, 33, 34, 35, 37, 39, 41, 43, 47, 51, 59, 67, 83, 99, 0x83, 0x103, 0x203, 0x403, 0x803, 0x1003, 0x2003, 0x4003, 0x8003, 0x10003 };
const of_base = [32]u32{ 0, 1, 1, 5, 0xD, 0x1D, 0x3D, 0x7D, 0xFD, 0x1FD, 0x3FD, 0x7FD, 0xFFD, 0x1FFD, 0x3FFD, 0x7FFD, 0xFFFD, 0x1FFFD, 0x3FFFD, 0x7FFFD, 0xFFFFD, 0x1FFFFD, 0x3FFFFD, 0x7FFFFD, 0xFFFFFD, 0x1FFFFFD, 0x3FFFFFD, 0x7FFFFFD, 0xFFFFFFD, 0x1FFFFFFD, 0x3FFFFFFD, 0x7FFFFFFD };
const of_bits = blk: {
    var b: [32]u8 = undefined;
    for (&b, 0..) |*v, i| v.* = i;
    break :blk b;
};

inline fn highbit(v: u32) u32 {
    return 31 - @clz(v);
}

inline fn read16(b: []const u8, at: usize) u16 {
    return std.mem.readInt(u16, b[at..][0..2], .little);
}

inline fn read24(b: []const u8, at: usize) u32 {
    return std.mem.readInt(u24, b[at..][0..3], .little);
}

inline fn read32(b: []const u8, at: usize) u32 {
    return std.mem.readInt(u32, b[at..][0..4], .little);
}

inline fn read64(b: []const u8, at: usize) u64 {
    return std.mem.readInt(u64, b[at..][0..8], .little);
}

// The backward bit reader of `bitstream.h`. Positions are indices into
// `buf`, and the reads past the end of a stream reproduce the reference's
// shift arithmetic, which takes every shift count modulo 64.

const Status = enum { unfinished, end_of_buffer, completed, overflow };

const BitReader = struct {
    buf: []const u8,
    start: usize,
    ptr: usize,
    container: u64,
    consumed: u32,

    fn init(src: []const u8) error{Corrupt}!BitReader {
        if (src.len < 1) return error.Corrupt;
        const last = src[src.len - 1];
        if (last == 0) return error.Corrupt;
        var r: BitReader = .{ .buf = src, .start = 0, .ptr = 0, .container = 0, .consumed = 8 - highbit(last) };
        if (src.len >= 8) {
            r.ptr = src.len - 8;
            r.container = read64(src, r.ptr);
        } else {
            for (src, 0..) |byte, i| r.container |= @as(u64, byte) << @intCast(8 * i);
            r.consumed += @intCast((8 - src.len) * 8);
        }
        return r;
    }

    inline fn look(r: *const BitReader, nb: u32) u64 {
        const shift: u6 = @truncate(64 -% r.consumed -% nb);
        return (r.container >> shift) & ((@as(u64, 1) << @intCast(nb)) - 1);
    }

    inline fn lookFast(r: *const BitReader, nb: u32) u64 {
        return (r.container << @as(u6, @truncate(r.consumed))) >> @as(u6, @truncate(64 -% nb));
    }

    inline fn read(r: *BitReader, nb: u32) u64 {
        const v = r.look(nb);
        r.consumed +%= nb;
        return v;
    }

    inline fn readFast(r: *BitReader, nb: u32) u64 {
        const v = r.lookFast(nb);
        r.consumed +%= nb;
        return v;
    }

    inline fn refill(r: *BitReader) Status {
        r.ptr -= r.consumed >> 3;
        r.consumed &= 7;
        r.container = read64(r.buf, r.ptr);
        return .unfinished;
    }

    inline fn reloadFast(r: *BitReader) Status {
        if (r.ptr < r.start + 8) return .overflow;
        return r.refill();
    }

    inline fn reload(r: *BitReader) Status {
        if (r.consumed > 64) return .overflow;
        if (r.ptr >= r.start + 8) return r.refill();
        if (r.ptr == r.start) return if (r.consumed < 64) .end_of_buffer else .completed;
        var nb: usize = r.consumed >> 3;
        var result: Status = .unfinished;
        if (r.ptr - r.start < nb) {
            nb = r.ptr - r.start;
            result = .end_of_buffer;
        }
        r.ptr -= nb;
        r.consumed -= @intCast(nb * 8);
        r.container = read64(r.buf, r.ptr);
        return result;
    }

    inline fn finished(r: *const BitReader) bool {
        return r.ptr == r.start and r.consumed == 64;
    }
};

// Normalized counts (`FSE_readNCount`).

fn readNCount(norm: []i16, max_sv: *u32, table_log: *u32, header: []const u8) error{Corrupt}!usize {
    if (header.len < 8) {
        var padded: [8]u8 = @splat(0);
        @memcpy(padded[0..header.len], header);
        const n = try readNCount(norm, max_sv, table_log, &padded);
        if (n > header.len) return error.Corrupt;
        return n;
    }
    const hb = header;
    const iend: isize = @intCast(hb.len);
    var ip: isize = 0;
    const max_sv1 = max_sv.* + 1;
    @memset(norm[0..max_sv1], 0);
    var bits = read32(hb, 0);
    var nb_bits: i32 = @intCast((bits & 0xF) + 5);
    if (nb_bits > 15) return error.Corrupt;
    bits >>= 4;
    var bit_count: i32 = 4;
    table_log.* = @intCast(nb_bits);
    var remaining: i32 = (@as(i32, 1) << @intCast(nb_bits)) + 1;
    var threshold: i32 = @as(i32, 1) << @intCast(nb_bits);
    nb_bits += 1;
    var charnum: u32 = 0;
    var previous0 = false;
    while (true) {
        if (previous0) {
            var repeats: u32 = @ctz(~bits | 0x80000000) >> 1;
            while (repeats >= 12) {
                charnum += 3 * 12;
                if (ip <= iend - 7) {
                    ip += 3;
                } else {
                    bit_count -= @intCast(8 * (iend - 7 - ip));
                    bit_count &= 31;
                    ip = iend - 4;
                }
                bits = read32(hb, @intCast(ip)) >> @intCast(bit_count);
                repeats = @ctz(~bits | 0x80000000) >> 1;
            }
            charnum += 3 * repeats;
            bits >>= @intCast(2 * repeats);
            bit_count += @intCast(2 * repeats);
            charnum += bits & 3;
            bit_count += 2;
            if (charnum >= max_sv1) break;
            if (ip <= iend - 7 or ip + (bit_count >> 3) <= iend - 4) {
                ip += bit_count >> 3;
                bit_count &= 7;
            } else {
                bit_count -= @intCast(8 * (iend - 4 - ip));
                bit_count &= 31;
                ip = iend - 4;
            }
            bits = read32(hb, @intCast(ip)) >> @intCast(bit_count);
        }
        const max: i32 = (2 * threshold - 1) - remaining;
        var count: i32 = undefined;
        if ((bits & @as(u32, @intCast(threshold - 1))) < @as(u32, @bitCast(max))) {
            count = @intCast(bits & @as(u32, @intCast(threshold - 1)));
            bit_count += nb_bits - 1;
        } else {
            count = @intCast(bits & @as(u32, @intCast(2 * threshold - 1)));
            if (count >= threshold) count -= max;
            bit_count += nb_bits;
        }
        count -= 1;
        if (count >= 0) remaining -= count else remaining += count;
        norm[charnum] = @truncate(count);
        charnum += 1;
        previous0 = count == 0;
        if (remaining < threshold) {
            if (remaining <= 1) break;
            nb_bits = @intCast(highbit(@intCast(remaining)) + 1);
            threshold = @as(i32, 1) << @intCast(nb_bits - 1);
        }
        if (charnum >= max_sv1) break;
        if (ip <= iend - 7 or ip + (bit_count >> 3) <= iend - 4) {
            ip += bit_count >> 3;
            bit_count &= 7;
        } else {
            bit_count -= @intCast(8 * (iend - 4 - ip));
            bit_count &= 31;
            ip = iend - 4;
        }
        bits = read32(hb, @intCast(ip)) >> @intCast(bit_count);
    }
    if (remaining != 1) return error.Corrupt;
    if (charnum > max_sv1) return error.Corrupt;
    if (bit_count > 32) return error.Corrupt;
    max_sv.* = charnum - 1;
    ip += (bit_count + 7) >> 3;
    return @intCast(ip);
}

// Spreads the symbols of a normalized distribution over a table of
// `1 << table_log` cells and returns the symbol of each cell, plus whether
// every symbol has less than half the probability (the reference's
// "fast mode"). Low probability symbols take the last cells.
fn spreadSymbols(cells: []u8, next: []u16, norm: []const i16, max_sv: u32, table_log: u32) error{Corrupt}!bool {
    const size: u32 = @as(u32, 1) << @intCast(table_log);
    var high: u32 = size - 1;
    var fast = true;
    const large: i16 = @intCast(@as(u32, 1) << @intCast(table_log - 1));
    for (0..max_sv + 1) |s| {
        if (norm[s] == -1) {
            cells[high] = @intCast(s);
            high -%= 1;
            next[s] = 1;
        } else {
            if (norm[s] >= large) fast = false;
            next[s] = @intCast(norm[s]);
        }
    }
    const mask = size - 1;
    const step = (size >> 1) + (size >> 3) + 3;
    var pos: u32 = 0;
    for (0..max_sv + 1) |s| {
        var i: i32 = 0;
        while (i < norm[s]) : (i += 1) {
            cells[pos] = @intCast(s);
            pos = (pos + step) & mask;
            while (pos > high) pos = (pos + step) & mask;
        }
    }
    if (pos != 0) return error.Corrupt;
    return fast;
}

// Finite state entropy decoding of the Huffman weights
// (`FSE_decompress_wksp`, maximum table log 6).

const FseCell = struct { new_state: u16, symbol: u8, nb_bits: u8 };

const FseState = struct {
    state: usize,

    inline fn symbol(s: *FseState, bit: *BitReader, cells: []const FseCell, comptime fast: bool) u8 {
        const c = cells[s.state];
        const low = if (fast) bit.readFast(c.nb_bits) else bit.read(c.nb_bits);
        s.state = c.new_state + @as(usize, @intCast(low));
        return c.symbol;
    }
};

fn decodeWeights(dst: *[255]u8, src: []const u8) error{Corrupt}!usize {
    var norm: [256]i16 = undefined;
    var max_sv: u32 = 255;
    var log: u32 = undefined;
    const nc = try readNCount(&norm, &max_sv, &log, src);
    if (log > 6) return error.Corrupt;
    var symbols: [64]u8 = undefined;
    var next: [256]u16 = undefined;
    const fast = try spreadSymbols(&symbols, &next, &norm, max_sv, log);
    var cells: [64]FseCell = undefined;
    const size = @as(u32, 1) << @intCast(log);
    for (0..size) |u| {
        const sym = symbols[u];
        const ns: u32 = next[sym];
        next[sym] += 1;
        const nb: u32 = log - highbit(ns);
        cells[u] = .{ .symbol = sym, .nb_bits = @intCast(nb), .new_state = @intCast((ns << @intCast(nb)) - size) };
    }
    return if (fast) fseDecode(dst, src[nc..], &cells, log, true) else fseDecode(dst, src[nc..], &cells, log, false);
}

fn fseDecode(dst: *[255]u8, src: []const u8, cells: []const FseCell, log: u32, comptime fast: bool) error{Corrupt}!usize {
    var bit = try BitReader.init(src);
    var s1: FseState = .{ .state = @intCast(bit.read(log)) };
    _ = bit.reload();
    var s2: FseState = .{ .state = @intCast(bit.read(log)) };
    _ = bit.reload();
    if (bit.reload() == .overflow) return error.Corrupt;
    const omax: usize = 255;
    var op: usize = 0;
    while (true) {
        const st = bit.reload();
        if (!(st == .unfinished and op < omax - 3)) break;
        dst[op] = s1.symbol(&bit, cells, fast);
        dst[op + 1] = s2.symbol(&bit, cells, fast);
        dst[op + 2] = s1.symbol(&bit, cells, fast);
        dst[op + 3] = s2.symbol(&bit, cells, fast);
        op += 4;
    }
    while (true) {
        if (op > omax - 2) return error.Corrupt;
        dst[op] = s1.symbol(&bit, cells, fast);
        op += 1;
        if (bit.reload() == .overflow) {
            dst[op] = s2.symbol(&bit, cells, fast);
            op += 1;
            break;
        }
        if (op > omax - 2) return error.Corrupt;
        dst[op] = s2.symbol(&bit, cells, fast);
        op += 1;
        if (bit.reload() == .overflow) {
            dst[op] = s1.symbol(&bit, cells, fast);
            op += 1;
            break;
        }
    }
    return op;
}

// Huffman tables (`HUF_readStats`, `HUF_readDTableX1`, `HUF_readDTableX2`).

const huf_log_max = 12;
const huf_fast_log = 11;

const X1 = extern struct { nb_bits: u8, byte: u8 };
const X2 = extern struct { sequence: u16, nb_bits: u8, length: u8 };

const HufTable = struct {
    kind: enum { x1, x2 } = .x1,
    log: u32 = 0,
    x1: [1 << huf_log_max]X1 = undefined,
    // Eight cells of slack absorb the rounded writes of the level two fill.
    x2: [(1 << huf_log_max) + 8]X2 = undefined,
};

const Stats = struct {
    weights: [256]u8 = undefined,
    rank: [huf_log_max + 1]u32 = undefined,
    nb_symbols: u32 = 0,
    table_log: u32 = 0,
};

fn readStats(st: *Stats, src: []const u8) error{Corrupt}!usize {
    if (src.len == 0) return error.Corrupt;
    var hsize: usize = src[0];
    var osize: usize = undefined;
    if (hsize >= 128) {
        osize = hsize - 127;
        hsize = (osize + 1) / 2;
        if (hsize + 1 > src.len) return error.Corrupt;
        var n: usize = 0;
        while (n < osize) : (n += 2) {
            st.weights[n] = src[1 + n / 2] >> 4;
            st.weights[n + 1] = src[1 + n / 2] & 15;
        }
    } else {
        if (hsize + 1 > src.len) return error.Corrupt;
        osize = try decodeWeights(st.weights[0..255], src[1 .. 1 + hsize]);
    }
    @memset(&st.rank, 0);
    var total: u32 = 0;
    for (st.weights[0..osize]) |w| {
        if (w > huf_log_max) return error.Corrupt;
        st.rank[w] += 1;
        total += (@as(u32, 1) << @intCast(w)) >> 1;
    }
    if (total == 0) return error.Corrupt;
    const table_log = highbit(total) + 1;
    if (table_log > huf_log_max) return error.Corrupt;
    const rest = (@as(u32, 1) << @intCast(table_log)) - total;
    const last_weight = highbit(rest) + 1;
    if ((@as(u32, 1) << @intCast(highbit(rest))) != rest) return error.Corrupt;
    st.weights[osize] = @intCast(last_weight);
    st.rank[last_weight] += 1;
    if (st.rank[1] < 2 or (st.rank[1] & 1) != 0) return error.Corrupt;
    st.nb_symbols = @intCast(osize + 1);
    st.table_log = table_log;
    return hsize + 1;
}

fn readX1(t: *HufTable, src: []const u8) error{Corrupt}!usize {
    var st: Stats = .{};
    const hsize = try readStats(&st, src);
    var log = st.table_log;
    const target = huf_fast_log;
    if (log < target) {
        const scale = target - log;
        for (st.weights[0..st.nb_symbols]) |*w| {
            if (w.* != 0) w.* += @intCast(scale);
        }
        var s: u32 = target;
        while (s > scale) : (s -= 1) st.rank[s] = st.rank[s - scale];
        s = scale;
        while (s > 0) : (s -= 1) st.rank[s] = 0;
        log = target;
    }
    t.kind = .x1;
    t.log = log;
    var rank_start: [huf_log_max + 1]u32 = undefined;
    var next: u32 = 0;
    for (0..log + 1) |n| {
        rank_start[n] = next;
        next += st.rank[n];
    }
    var symbols: [256]u8 = undefined;
    for (0..st.nb_symbols) |n| {
        const w = st.weights[n];
        symbols[rank_start[w]] = @intCast(n);
        rank_start[w] += 1;
    }
    var symbol: usize = st.rank[0];
    var u: usize = 0;
    for (1..log + 1) |w| {
        const count = st.rank[w];
        const length = (@as(usize, 1) << @intCast(w)) >> 1;
        const nb: u8 = @intCast(log + 1 - w);
        for (0..count) |s| {
            @memset(t.x1[u..][0..length], .{ .nb_bits = nb, .byte = symbols[symbol + s] });
            u += length;
        }
        symbol += count;
    }
    return hsize;
}

inline fn x2Cell(symbol: u32, nb_bits: u32, base_seq: u32, level: u8) X2 {
    const seq: u32 = if (level == 1) symbol else base_seq + (symbol << 8);
    return .{ .sequence = @truncate(seq), .nb_bits = @intCast(nb_bits), .length = level };
}

fn fillX2ForWeight(dt: []X2, at: usize, sorted: []const u8, nb_bits: u32, table_log: u32, base_seq: u32, level: u8) void {
    const length = @as(usize, 1) << @intCast((table_log - nb_bits) & 0x1F);
    var p = at;
    for (sorted) |sym| {
        @memset(dt[p..][0..length], x2Cell(sym, nb_bits, base_seq, level));
        p += length;
    }
}

const RankVal = [huf_log_max][huf_log_max + 1]u32;

fn fillX2Level2(dt: []X2, at: usize, target_log: u32, consumed: u32, rank_val: *const [huf_log_max + 1]u32, min_weight: u32, max_weight1: u32, sorted: []const u8, rank_start: []const u32, baseline: u32, base_seq: u32) void {
    if (min_weight > 1) {
        const length = @as(usize, 1) << @intCast((target_log - consumed) & 0x1F);
        const cell = x2Cell(base_seq, consumed, 0, 1);
        const skip = rank_val[min_weight];
        const n: usize = switch (length) {
            2 => 2,
            4 => 4,
            else => (skip + 7) / 8 * 8,
        };
        @memset(dt[at..][0..n], cell);
    }
    var w = min_weight;
    while (w < max_weight1) : (w += 1) {
        const nb = baseline - w;
        fillX2ForWeight(dt, at + rank_val[w], sorted[rank_start[w]..rank_start[w + 1]], nb + consumed, target_log, base_seq, 2);
    }
}

fn readX2(t: *HufTable, src: []const u8) error{Corrupt}!usize {
    var st: Stats = .{};
    const hsize = try readStats(&st, src);
    const table_log = st.table_log;
    var max_log: u32 = huf_log_max;
    if (table_log <= huf_fast_log) max_log = huf_fast_log;
    var max_w = table_log;
    while (st.rank[max_w] == 0) max_w -= 1;

    // rank_start0[w + 1] is the start of weight w while sorting, and
    // rank_start0[w] is its start once sorting is done.
    var rank_start0: [huf_log_max + 3]u32 = @splat(0);
    const rank_start = rank_start0[1..];
    var next: u32 = 0;
    for (1..max_w + 1) |w| {
        rank_start[w] = next;
        next += st.rank[w];
    }
    rank_start[0] = next;
    rank_start[max_w + 1] = next;
    var sorted: [256]u8 = undefined;
    for (0..st.nb_symbols) |s| {
        const w = st.weights[s];
        sorted[rank_start[w]] = @intCast(s);
        rank_start[w] += 1;
    }
    rank_start[0] = 0;

    var rank_val: RankVal = undefined;
    const rescale: i32 = @as(i32, @intCast(max_log - table_log)) - 1;
    var next_val: u32 = 0;
    for (1..max_w + 1) |w| {
        rank_val[0][w] = next_val;
        next_val += st.rank[w] << @intCast(@as(i32, @intCast(w)) + rescale);
    }
    const min_bits = table_log + 1 - max_w;
    var consumed = min_bits;
    while (consumed < max_log - min_bits + 1) : (consumed += 1) {
        for (1..max_w + 1) |w| rank_val[consumed][w] = rank_val[0][w] >> @intCast(consumed);
    }

    const baseline = table_log + 1;
    const scale_log: i32 = @as(i32, @intCast(baseline)) - @as(i32, @intCast(max_log));
    const w_end = max_w + 1;
    for (1..w_end) |wi| {
        const w: u32 = @intCast(wi);
        const begin = rank_start0[w];
        const end = rank_start0[w + 1];
        const nb = baseline - w;
        if (max_log - nb >= min_bits) {
            var start: usize = rank_val[0][w];
            const length = @as(usize, 1) << @intCast((max_log - nb) & 0x1F);
            var min_weight: i32 = @as(i32, @intCast(nb)) + scale_log;
            if (min_weight < 1) min_weight = 1;
            for (begin..end) |s| {
                fillX2Level2(&t.x2, start, max_log, nb, &rank_val[nb], @intCast(min_weight), w_end, &sorted, &rank_start0, baseline, sorted[s]);
                start += length;
            }
        } else {
            fillX2ForWeight(&t.x2, rank_val[0][w], sorted[begin..end], nb, max_log, 0, 1);
        }
    }
    t.kind = .x2;
    t.log = max_log;
    return hsize;
}

// Huffman stream decoding.

inline fn decodeX1(out: []u8, p: usize, bit: *BitReader, dt: []const X1, log: u32) void {
    const c = dt[@intCast(bit.lookFast(log))];
    out[p] = c.byte;
    bit.consumed +%= c.nb_bits;
}

fn streamX1(out: []u8, start: usize, bit: *BitReader, end: usize, dt: []const X1, log: u32) void {
    var p = start;
    if (end - p > 3) {
        while (true) {
            const st = bit.reload();
            if (!(st == .unfinished and p < end - 3)) break;
            inline for (0..4) |k| decodeX1(out, p + k, bit, dt, log);
            p += 4;
        }
    } else {
        _ = bit.reload();
    }
    while (p < end) : (p += 1) decodeX1(out, p, bit, dt, log);
}

inline fn decodeX2(out: []u8, p: usize, bit: *BitReader, dt: []const X2, log: u32) usize {
    const c = dt[@intCast(bit.lookFast(log))];
    std.mem.writeInt(u16, out[p..][0..2], c.sequence, .little);
    bit.consumed +%= c.nb_bits;
    return c.length;
}

inline fn decodeLastX2(out: []u8, p: usize, bit: *BitReader, dt: []const X2, log: u32) void {
    const c = dt[@intCast(bit.lookFast(log))];
    out[p] = @truncate(c.sequence);
    if (c.length == 1) {
        bit.consumed +%= c.nb_bits;
    } else if (bit.consumed < 64) {
        bit.consumed += c.nb_bits;
        if (bit.consumed > 64) bit.consumed = 64;
    }
}

fn streamX2(out: []u8, start: usize, bit: *BitReader, end: usize, dt: []const X2, log: u32) void {
    var p = start;
    if (end - p >= 8) {
        if (log <= 11) {
            while (true) {
                const st = bit.reload();
                if (!(st == .unfinished and p + 9 < end)) break;
                inline for (0..5) |_| p += decodeX2(out, p, bit, dt, log);
            }
        } else {
            while (true) {
                const st = bit.reload();
                if (!(st == .unfinished and p < end - 7)) break;
                inline for (0..4) |_| p += decodeX2(out, p, bit, dt, log);
            }
        }
    } else {
        _ = bit.reload();
    }
    if (end - p >= 2) {
        while (true) {
            const st = bit.reload();
            if (!(st == .unfinished and p <= end - 2)) break;
            p += decodeX2(out, p, bit, dt, log);
        }
        while (p <= end - 2) p += decodeX2(out, p, bit, dt, log);
    }
    if (p < end) decodeLastX2(out, p, bit, dt, log);
}

fn decompress1X(t: *const HufTable, out: []u8, n: usize, src: []const u8) error{Corrupt}!void {
    var bit = try BitReader.init(src);
    switch (t.kind) {
        .x1 => streamX1(out, 0, &bit, n, &t.x1, t.log),
        .x2 => streamX2(out, 0, &bit, n, &t.x2, t.log),
    }
    if (!bit.finished()) return error.Corrupt;
}

fn decompress4XGeneric(t: *const HufTable, out: []u8, n: usize, src: []const u8) error{Corrupt}!void {
    if (src.len < 10) return error.Corrupt;
    if (n < 6) return error.Corrupt;
    const l1: usize = read16(src, 0);
    const l2: usize = read16(src, 2);
    const l3: usize = read16(src, 4);
    const l4 = src.len -% (l1 + l2 + l3 + 6);
    if (l4 > src.len) return error.Corrupt;
    const seg = (n + 3) / 4;
    const starts = [4]usize{ 0, seg, 2 * seg, 3 * seg };
    if (starts[3] > n) return error.Corrupt;
    const s1 = 6;
    const s2 = s1 + l1;
    const s3 = s2 + l2;
    const s4 = s3 + l3;
    var bits = [4]BitReader{
        try BitReader.init(src[s1..s2]),
        try BitReader.init(src[s2..s3]),
        try BitReader.init(src[s3..s4]),
        try BitReader.init(src[s4..]),
    };
    var op = starts;
    switch (t.kind) {
        .x1 => {
            const dt: []const X1 = &t.x1;
            if (n - op[3] >= 8) {
                var go = true;
                while (go and op[3] < n - 3) {
                    inline for (0..4) |_| {
                        inline for (0..4) |s| {
                            decodeX1(out, op[s], &bits[s], dt, t.log);
                            op[s] += 1;
                        }
                    }
                    var all = true;
                    inline for (0..4) |s| all = (bits[s].reloadFast() == .unfinished) and all;
                    go = all;
                }
            }
            if (op[0] > starts[1] or op[1] > starts[2] or op[2] > starts[3]) return error.Corrupt;
            inline for (0..4) |s| streamX1(out, op[s], &bits[s], if (s == 3) n else starts[s + 1], dt, t.log);
        },
        .x2 => {
            const dt: []const X2 = &t.x2;
            if (n - op[3] >= 8) {
                var go = true;
                while (go and op[3] < n - 7) {
                    inline for (0..4) |_| {
                        inline for (0..4) |s| op[s] += decodeX2(out, op[s], &bits[s], dt, t.log);
                    }
                    var all = true;
                    inline for (0..4) |s| all = (bits[s].reloadFast() == .unfinished) and all;
                    go = all;
                }
            }
            if (op[0] > starts[1] or op[1] > starts[2] or op[2] > starts[3]) return error.Corrupt;
            inline for (0..4) |s| streamX2(out, op[s], &bits[s], if (s == 3) n else starts[s + 1], dt, t.log);
        },
    }
    for (bits) |b| if (!b.finished()) return error.Corrupt;
}

const FastArgs = struct {
    ip: [4]usize,
    op: [4]usize,
    bits: [4]u64,
    iend: [4]usize,
};

fn initFastStream(src: []const u8, ip: usize) u64 {
    const last = src[ip + 7];
    const consumed: u6 = if (last != 0) @intCast(8 - highbit(last)) else 0;
    return (read64(src, ip) | 1) << consumed;
}

// `HUF_DecompressFastArgs_init`: null when the fast loop does not apply.
fn initFast(t: *const HufTable, n: usize, src: []const u8) error{Corrupt}!?FastArgs {
    if (n == 0) return null;
    if (src.len < 10) return error.Corrupt;
    if (t.log != huf_fast_log) return null;
    const l1: usize = read16(src, 0);
    const l2: usize = read16(src, 2);
    const l3: usize = read16(src, 4);
    const l4 = src.len -% (l1 + l2 + l3 + 6);
    var a: FastArgs = undefined;
    a.iend = .{ 6, 6 + l1, 6 + l1 + l2, 6 + l1 + l2 + l3 };
    if (l1 < 8 or l2 < 8 or l3 < 8 or l4 < 8) return null;
    if (l4 > src.len) return error.Corrupt;
    a.ip = .{ a.iend[1] - 8, a.iend[2] - 8, a.iend[3] - 8, src.len - 8 };
    const seg = (n + 3) / 4;
    a.op = .{ 0, seg, 2 * seg, 3 * seg };
    if (a.op[3] >= n) return null;
    for (0..4) |s| a.bits[s] = initFastStream(src, a.ip[s]);
    return a;
}

inline fn reloadFastStream(src: []const u8, ip: *usize, bits: *u64) void {
    const ctz: u32 = @ctz(bits.*);
    ip.* -= ctz >> 3;
    bits.* = (read64(src, ip.*) | 1) << @intCast(ctz & 7);
}

fn fastLoopX1(a: *FastArgs, dt: *const [1 << huf_log_max]X1, out: []u8, oend: usize, src: []const u8) void {
    while (true) {
        const oiters = (oend - a.op[3]) / 5;
        const iiters = a.ip[0] / 7;
        const iters = @min(oiters, iiters);
        const olimit = a.op[3] + iters * 5;
        if (a.op[3] == olimit) return;
        for (1..4) |s| if (a.ip[s] < a.ip[s - 1]) return;
        while (true) {
            var bytes: [4][5]u8 = undefined;
            inline for (0..5) |k| {
                inline for (0..4) |s| {
                    const c = dt[@intCast(a.bits[s] >> 53)];
                    a.bits[s] <<= @intCast(c.nb_bits & 0x3F);
                    bytes[s][k] = c.byte;
                }
            }
            // Every stream writes 5 bytes per round and the rounds stop
            // before the last stream reaches `oend`, so the writes are in
            // bounds.
            inline for (0..4) |s| {
                out.ptr[a.op[s]..][0..5].* = bytes[s];
                a.op[s] += 5;
                reloadFastStream(src, &a.ip[s], &a.bits[s]);
            }
            if (!(a.op[3] < olimit)) break;
        }
    }
}

fn fastLoopX2(a: *FastArgs, dt: *const [(1 << huf_log_max) + 8]X2, out: []u8, oend: usize, src: []const u8) void {
    const ends = [4]usize{ a.op[1], a.op[2], a.op[3], oend };
    while (true) {
        var iters = a.ip[0] / 7;
        for (0..4) |s| iters = @min(iters, (ends[s] - a.op[s]) / 10);
        const olimit = a.op[3] + iters * 5;
        if (a.op[3] == olimit) return;
        for (1..4) |s| if (a.ip[s] < a.ip[s - 1]) return;
        // A round writes at most 10 bytes to each stream, and the rounds
        // stop before any stream reaches its end, so the writes are in
        // bounds.
        while (true) {
            inline for (0..5) |_| {
                inline for (0..4) |s| {
                    const c = dt[@intCast(a.bits[s] >> 53)];
                    std.mem.writeInt(u16, out.ptr[a.op[s]..][0..2], c.sequence, .little);
                    a.bits[s] <<= @intCast(c.nb_bits & 0x3F);
                    a.op[s] += c.length;
                }
            }
            inline for (0..4) |s| reloadFastStream(src, &a.ip[s], &a.bits[s]);
            if (!(a.op[3] < olimit)) break;
        }
    }
}

// The fast four stream path. Returns false when it does not apply.
fn decompress4XFast(t: *const HufTable, out: []u8, n: usize, src: []const u8) error{Corrupt}!bool {
    var a = (try initFast(t, n, src)) orelse return false;
    switch (t.kind) {
        .x1 => fastLoopX1(&a, &t.x1, out, n, src),
        .x2 => fastLoopX2(&a, &t.x2, out, n, src),
    }
    const seg = (n + 3) / 4;
    var seg_end: usize = 0;
    for (0..4) |s| {
        if (seg <= n - seg_end) seg_end += seg else seg_end = n;
        if (a.op[s] > seg_end) return error.Corrupt;
        if (a.ip[s] + 8 < a.iend[s]) return error.Corrupt;
        var bit: BitReader = .{
            .buf = src,
            .start = 0,
            .ptr = a.ip[s],
            .container = read64(src, a.ip[s]),
            .consumed = @ctz(a.bits[s]),
        };
        switch (t.kind) {
            .x1 => streamX1(out, a.op[s], &bit, seg_end, &t.x1, huf_fast_log),
            .x2 => streamX2(out, a.op[s], &bit, seg_end, &t.x2, huf_fast_log),
        }
    }
    return true;
}

fn decompress4X(t: *const HufTable, out: []u8, n: usize, src: []const u8) error{Corrupt}!void {
    if (try decompress4XFast(t, out, n, src)) return;
    return decompress4XGeneric(t, out, n, src);
}

const AlgoTime = struct { table: u32, decode256: u32 };
const algo_time = [16][2]AlgoTime{
    .{ .{ .table = 0, .decode256 = 0 }, .{ .table = 1, .decode256 = 1 } },
    .{ .{ .table = 0, .decode256 = 0 }, .{ .table = 1, .decode256 = 1 } },
    .{ .{ .table = 150, .decode256 = 216 }, .{ .table = 381, .decode256 = 119 } },
    .{ .{ .table = 170, .decode256 = 205 }, .{ .table = 514, .decode256 = 112 } },
    .{ .{ .table = 177, .decode256 = 199 }, .{ .table = 539, .decode256 = 110 } },
    .{ .{ .table = 197, .decode256 = 194 }, .{ .table = 644, .decode256 = 107 } },
    .{ .{ .table = 221, .decode256 = 192 }, .{ .table = 735, .decode256 = 107 } },
    .{ .{ .table = 256, .decode256 = 189 }, .{ .table = 881, .decode256 = 106 } },
    .{ .{ .table = 359, .decode256 = 188 }, .{ .table = 1167, .decode256 = 109 } },
    .{ .{ .table = 582, .decode256 = 187 }, .{ .table = 1570, .decode256 = 114 } },
    .{ .{ .table = 688, .decode256 = 187 }, .{ .table = 1712, .decode256 = 122 } },
    .{ .{ .table = 825, .decode256 = 186 }, .{ .table = 1965, .decode256 = 136 } },
    .{ .{ .table = 976, .decode256 = 185 }, .{ .table = 2131, .decode256 = 150 } },
    .{ .{ .table = 1180, .decode256 = 186 }, .{ .table = 2070, .decode256 = 175 } },
    .{ .{ .table = 1377, .decode256 = 185 }, .{ .table = 1731, .decode256 = 202 } },
    .{ .{ .table = 1412, .decode256 = 185 }, .{ .table = 1695, .decode256 = 202 } },
};

// `HUF_selectDecoder`: true picks the double symbol decoder.
fn selectX2(dst_size: usize, src_size: usize) bool {
    const q: usize = if (src_size >= dst_size) 15 else src_size * 16 / dst_size;
    const d256: u32 = @intCast(dst_size >> 8);
    const t0 = algo_time[q][0].table + algo_time[q][0].decode256 * d256;
    var t1 = algo_time[q][1].table + algo_time[q][1].decode256 * d256;
    t1 += t1 >> 5;
    return t1 < t0;
}

// Sequence decoding tables (`ZSTD_buildFSETable`).

const SeqSymbol = struct { next_state: u16, add_bits: u8, nb_bits: u8, base: u32 };

const SeqTable = struct {
    log: u32,
    cells: []const SeqSymbol,
};

fn buildSeqTable(cells: []SeqSymbol, norm: []const i16, max_sv: u32, base: []const u32, add_bits: []const u8, table_log: u32) void {
    var symbols: [512]u8 = undefined;
    var next: [53]u16 = undefined;
    _ = spreadSymbols(&symbols, &next, norm, max_sv, table_log) catch {};
    const size = @as(u32, 1) << @intCast(table_log);
    for (0..size) |u| {
        const sym = symbols[u];
        const ns: u32 = next[sym];
        next[sym] += 1;
        const nb: u32 = table_log - highbit(ns);
        cells[u] = .{
            .nb_bits = @intCast(nb),
            .next_state = @intCast((ns << @intCast(nb)) - size),
            .add_bits = add_bits[sym],
            .base = base[sym],
        };
    }
}

// A default table fills the first `1 << log` cells of an array as large as
// the store of its kind, so the decoder indexes every table of one kind
// with the same mask.
fn defaultTable(comptime norm: []const i16, comptime log: u32, comptime base: []const u32, comptime add_bits: []const u8, comptime store_log: u32) [1 << store_log]SeqSymbol {
    @setEvalBranchQuota(100_000);
    var cells: [1 << store_log]SeqSymbol = @splat(.{ .next_state = 0, .add_bits = 0, .nb_bits = 0, .base = 0 });
    buildSeqTable(cells[0 .. 1 << log], norm, norm.len - 1, base, add_bits, log);
    return cells;
}

const ll_default = defaultTable(&sequences.ll_default_norm, sequences.ll_default_norm_log, &ll_base, &sequences.ll_bits, sequences.ll_fse_log);
const ml_default = defaultTable(&sequences.ml_default_norm, sequences.ml_default_norm_log, &ml_base, &sequences.ml_bits, sequences.ml_fse_log);
const of_default = defaultTable(&sequences.of_default_norm, sequences.of_default_norm_log, &of_base, &of_bits, sequences.off_fse_log);

// The decoding state of one frame.
const Context = struct {
    huf: HufTable,
    ll_store: [1 << sequences.ll_fse_log]SeqSymbol = undefined,
    ml_store: [1 << sequences.ml_fse_log]SeqSymbol = undefined,
    of_store: [1 << sequences.off_fse_log]SeqSymbol = undefined,
    ll: SeqTable = undefined,
    ml: SeqTable = undefined,
    of: SeqTable = undefined,
    rep: [3]u32 = undefined,
    lit_entropy: bool = false,
    fse_entropy: bool = false,
    lit_buf: [block_size_max + wildcopy]u8 = undefined,

    // Literals of the current block: `lits[0..lit_size]`, followed by at
    // least `wildcopy` readable bytes.
    lits: []const u8 = &.{},
    lit_size: usize = 0,

    window_size: u64 = 0,
    block_max: usize = 0,

    // Sets the fields that outlive a frame, leaving the tables unwritten.
    fn init(c: *Context) void {
        c.huf.kind = .x1;
        c.huf.log = 0;
        c.lits = &.{};
        c.lit_size = 0;
    }

    fn resetFrame(c: *Context) void {
        c.rep = .{ 1, 4, 8 };
        c.lit_entropy = false;
        c.fse_entropy = false;
        c.ll = .{ .log = sequences.ll_default_norm_log, .cells = &ll_default };
        c.ml = .{ .log = sequences.ml_default_norm_log, .cells = &ml_default };
        c.of = .{ .log = sequences.of_default_norm_log, .cells = &of_default };
    }
};

// `ZSTD_decodeLiteralsBlock`. Returns the size of the literals section.
fn decodeLiterals(c: *Context, src: []const u8) error{Corrupt}!usize {
    if (src.len < 2) return error.Corrupt;
    const kind = src[0] & 3;
    const lhl = (src[0] >> 2) & 3;
    switch (kind) {
        3, 2 => {
            if (kind == 3 and !c.lit_entropy) return error.Corrupt;
            if (src.len < 5) return error.Corrupt;
            const lhc = read32(src, 0);
            var lh_size: usize = undefined;
            var lit_size: usize = undefined;
            var lit_csize: usize = undefined;
            const single = lhl == 0;
            switch (lhl) {
                0, 1 => {
                    lh_size = 3;
                    lit_size = (lhc >> 4) & 0x3FF;
                    lit_csize = (lhc >> 14) & 0x3FF;
                },
                2 => {
                    lh_size = 4;
                    lit_size = (lhc >> 4) & 0x3FFF;
                    lit_csize = lhc >> 18;
                },
                else => {
                    lh_size = 5;
                    lit_size = (lhc >> 4) & 0x3FFFF;
                    lit_csize = (lhc >> 22) + (@as(usize, src[4]) << 10);
                },
            }
            if (lit_size > c.block_max) return error.Corrupt;
            if (!single and lit_size < 6) return error.Corrupt;
            if (lit_csize + lh_size > src.len) return error.Corrupt;
            const csrc = src[lh_size..][0..lit_csize];
            const out: []u8 = &c.lit_buf;
            if (kind == 3) {
                if (single) try decompress1X(&c.huf, out, lit_size, csrc) else try decompress4X(&c.huf, out, lit_size, csrc);
            } else if (single) {
                const h = try readX1(&c.huf, csrc);
                if (h >= csrc.len) return error.Corrupt;
                try decompress1X(&c.huf, out, lit_size, csrc[h..]);
            } else {
                if (lit_size == 0) return error.Corrupt;
                if (csrc.len == 0) return error.Corrupt;
                const h = if (selectX2(lit_size, csrc.len)) try readX2(&c.huf, csrc) else try readX1(&c.huf, csrc);
                if (h >= csrc.len) return error.Corrupt;
                try decompress4X(&c.huf, out, lit_size, csrc[h..]);
            }
            c.lits = &c.lit_buf;
            c.lit_size = lit_size;
            c.lit_entropy = true;
            return lit_csize + lh_size;
        },
        0 => {
            var lh_size: usize = undefined;
            var lit_size: usize = undefined;
            switch (lhl) {
                0, 2 => {
                    lh_size = 1;
                    lit_size = src[0] >> 3;
                },
                1 => {
                    lh_size = 2;
                    lit_size = read16(src, 0) >> 4;
                },
                else => {
                    lh_size = 3;
                    if (src.len < 3) return error.Corrupt;
                    lit_size = read24(src, 0) >> 4;
                },
            }
            if (lit_size > c.block_max) return error.Corrupt;
            if (lh_size + lit_size + wildcopy > src.len) {
                if (lit_size + lh_size > src.len) return error.Corrupt;
                @memcpy(c.lit_buf[0..lit_size], src[lh_size..][0..lit_size]);
                c.lits = &c.lit_buf;
            } else {
                c.lits = src[lh_size..];
            }
            c.lit_size = lit_size;
            return lh_size + lit_size;
        },
        else => {
            var lh_size: usize = undefined;
            var lit_size: usize = undefined;
            switch (lhl) {
                0, 2 => {
                    lh_size = 1;
                    lit_size = src[0] >> 3;
                },
                1 => {
                    lh_size = 2;
                    if (src.len < 3) return error.Corrupt;
                    lit_size = read16(src, 0) >> 4;
                },
                else => {
                    lh_size = 3;
                    if (src.len < 4) return error.Corrupt;
                    lit_size = read24(src, 0) >> 4;
                },
            }
            if (lit_size > c.block_max) return error.Corrupt;
            @memset(c.lit_buf[0..lit_size], src[lh_size]);
            c.lits = &c.lit_buf;
            c.lit_size = lit_size;
            return lh_size + 1;
        },
    }
}

const EncodingType = enum(u2) { basic = 0, rle = 1, compressed = 2, repeat = 3 };

// `ZSTD_buildSeqTable`. Returns the size of the table description.
fn readSeqTable(c: *Context, t: *SeqTable, store: []SeqSymbol, kind: EncodingType, max: u32, max_log: u32, src: []const u8, base: []const u32, add_bits: []const u8, default: []const SeqSymbol, default_log: u32) error{Corrupt}!usize {
    switch (kind) {
        .rle => {
            if (src.len == 0) return error.Corrupt;
            const sym = src[0];
            if (sym > max) return error.Corrupt;
            store[0] = .{ .nb_bits = 0, .next_state = 0, .add_bits = add_bits[sym], .base = base[sym] };
            t.* = .{ .log = 0, .cells = store };
            return 1;
        },
        .basic => {
            t.* = .{ .log = default_log, .cells = default };
            return 0;
        },
        .repeat => {
            if (!c.fse_entropy) return error.Corrupt;
            return 0;
        },
        .compressed => {
            var norm: [sequences.max_seq + 1]i16 = undefined;
            var max_sv = max;
            var log: u32 = undefined;
            const n = try readNCount(&norm, &max_sv, &log, src);
            if (log > max_log) return error.Corrupt;
            buildSeqTable(store, &norm, max_sv, base, add_bits, log);
            t.* = .{ .log = log, .cells = store };
            return n;
        },
    }
}

// `ZSTD_decodeSeqHeaders`. Returns the size of the header and the number
// of sequences.
fn decodeSeqHeaders(c: *Context, src: []const u8) error{Corrupt}!struct { size: usize, nb_seq: usize } {
    if (src.len < 1) return error.Corrupt;
    var ip: usize = 1;
    var nb_seq: usize = src[0];
    if (nb_seq > 0x7F) {
        if (nb_seq == 0xFF) {
            if (ip + 2 > src.len) return error.Corrupt;
            nb_seq = @as(usize, read16(src, ip)) + sequences.longnbseq;
            ip += 2;
        } else {
            if (ip >= src.len) return error.Corrupt;
            nb_seq = ((nb_seq - 0x80) << 8) + src[ip];
            ip += 1;
        }
    }
    if (nb_seq == 0) {
        if (ip != src.len) return error.Corrupt;
        return .{ .size = ip, .nb_seq = 0 };
    }
    if (ip + 1 > src.len) return error.Corrupt;
    const types = src[ip];
    if (types & 3 != 0) return error.Corrupt;
    ip += 1;
    ip += try readSeqTable(c, &c.ll, &c.ll_store, @fromBackingInt(@intCast(types >> 6)), sequences.max_ll, sequences.ll_fse_log, src[ip..], &ll_base, &sequences.ll_bits, &ll_default, sequences.ll_default_norm_log);
    ip += try readSeqTable(c, &c.of, &c.of_store, @fromBackingInt(@intCast((types >> 4) & 3)), sequences.max_off, sequences.off_fse_log, src[ip..], &of_base, &of_bits, &of_default, sequences.of_default_norm_log);
    ip += try readSeqTable(c, &c.ml, &c.ml_store, @fromBackingInt(@intCast((types >> 2) & 3)), sequences.max_ml, sequences.ml_fse_log, src[ip..], &ml_base, &sequences.ml_bits, &ml_default, sequences.ml_default_norm_log);
    return .{ .size = ip, .nb_seq = nb_seq };
}

const SeqState = struct {
    bit: BitReader,
    ll: usize,
    ml: usize,
    of: usize,
    prev: [3]u64,
};

const Seq = struct { lit: usize, match: usize, offset: u64 };

// The decoding tables of a block, copied out of the context so the
// compiler keeps them in registers across the writes to the output.
// Every table of a kind lives in an array of the size of its store, so a
// masked index is always in bounds.
const Tables = struct {
    ll: *const [1 << sequences.ll_fse_log]SeqSymbol,
    ml: *const [1 << sequences.ml_fse_log]SeqSymbol,
    of: *const [1 << sequences.off_fse_log]SeqSymbol,
};

// `ZSTD_decodeSequence` on a 64 bit target.
inline fn decodeSequence(t: *const Tables, st: *SeqState, last: bool) Seq {
    const lld = t.ll[@as(u9, @truncate(st.ll))];
    const mld = t.ml[@as(u9, @truncate(st.ml))];
    const ofd = t.of[@as(u8, @truncate(st.of))];
    var seq: Seq = .{ .lit = lld.base, .match = mld.base, .offset = 0 };
    const of_bits_n = ofd.add_bits;
    const total: u32 = @as(u32, lld.add_bits) + mld.add_bits + of_bits_n;
    var offset: u64 = undefined;
    if (of_bits_n > 1) {
        offset = ofd.base +% st.bit.readFast(of_bits_n);
        st.prev[2] = st.prev[1];
        st.prev[1] = st.prev[0];
        st.prev[0] = offset;
    } else {
        const ll0: usize = @intFromBool(lld.base == 0);
        if (of_bits_n == 0) {
            offset = st.prev[ll0];
            st.prev[1] = st.prev[ll0 ^ 1];
            st.prev[0] = offset;
        } else {
            offset = ofd.base +% ll0 +% st.bit.readFast(1);
            var temp: u64 = if (offset == 3) st.prev[0] -% 1 else st.prev[@intCast(offset)];
            temp -%= @intFromBool(temp == 0);
            if (offset != 1) st.prev[2] = st.prev[1];
            st.prev[1] = st.prev[0];
            st.prev[0] = temp;
            offset = temp;
        }
    }
    seq.offset = offset;
    if (mld.add_bits > 0) seq.match += @intCast(st.bit.readFast(mld.add_bits));
    if (total >= 64 - (sequences.ll_fse_log + sequences.ml_fse_log + sequences.off_fse_log)) _ = st.bit.reload();
    if (lld.add_bits > 0) seq.lit += @intCast(st.bit.readFast(lld.add_bits));
    if (!last) {
        st.ll = lld.next_state + @as(usize, @intCast(st.bit.read(lld.nb_bits)));
        st.ml = mld.next_state + @as(usize, @intCast(st.bit.read(mld.nb_bits)));
        st.of = ofd.next_state + @as(usize, @intCast(st.bit.read(ofd.nb_bits)));
        _ = st.bit.reload();
    }
    return seq;
}

// The output of a decompression call: `buf[0..len]` is written, and the
// content may grow to `limit` bytes. A growable output keeps `wildcopy`
// bytes of capacity past what a block can write.
const Out = struct {
    gpa: ?std.mem.Allocator,
    buf: []u8,
    len: usize,
    limit: usize,

    fn reserve(o: *Out, need: usize) Error!void {
        const gpa = o.gpa orelse return;
        const want = @min(o.len + need, o.limit) + wildcopy;
        if (o.buf.len >= want) return;
        const cap = @max(want, @min(o.buf.len * 2, o.limit + wildcopy));
        o.buf = try gpa.realloc(o.buf, cap);
    }
};

// What bounds the output of the current block, for the error that
// reaching the bound raises.
const Bound = enum { block, frame, limit };

fn boundError(b: Bound) Error {
    return switch (b) {
        .block => error.BlockTooLarge,
        .frame => error.Corrupt,
        .limit => error.OutputTooLarge,
    };
}

// Copies `len` bytes from `dst - offset` to `dst` with the semantics of a
// byte by byte copy, so a match may overlap its own output. The fast paths
// write up to 32 bytes past the end of the match, so they run only when
// the output has that much room.
inline fn matchCopy(out: []u8, dst: usize, offset: usize, len: usize) void {
    const end = dst + len;
    if (end + 32 <= out.len) {
        if (offset >= 16) {
            var d = dst;
            while (d < end) : (d += 16) out[d..][0..16].* = out[d - offset ..][0..16].*;
            return;
        }
        if (offset > 0) return patternCopy(out, dst, offset, end);
    }
    if (offset >= len) {
        @memcpy(out[dst..end], out[dst - offset ..][0..len]);
        return;
    }
    var d = dst;
    while (d < end) : (d += 1) out[d] = out[d - offset];
}

fn patternMask(comptime period: usize, comptime start: usize) @Vector(16, i32) {
    comptime {
        @setEvalBranchQuota(10_000);
    }
    var m: [16]i32 = undefined;
    for (&m, 0..) |*v, i| v.* = @intCast((start + i) % period);
    return m;
}

// A match closer than 16 bytes repeats its first `offset` bytes. Two
// shuffles write the first 32 bytes of the pattern, and the rest copies
// from the smallest multiple of the period that is at least 16 bytes back.
fn patternCopy(out: []u8, dst: usize, offset: usize, end: usize) void {
    switch (offset) {
        inline 1...15 => |o| {
            const stride = comptime o * ((16 + o - 1) / o);
            const base: @Vector(16, u8) = out[dst - o ..][0..16].*;
            out[dst..][0..16].* = @shuffle(u8, base, undefined, patternMask(o, 0));
            out[dst + 16 ..][0..16].* = @shuffle(u8, base, undefined, patternMask(o, 16));
            var d = dst + 32;
            while (d < end) : (d += 16) out[d..][0..16].* = out[d - stride ..][0..16].*;
        },
        // A match offset is never zero, since the repeat offsets start
        // nonzero and the decoder replaces a zero with an invalid offset.
        else => {
            var d = dst;
            while (d < end) : (d += 1) out[d] = out[d - offset];
        },
    }
}

// `patternCopy` on an output whose bounds the caller has checked.
inline fn patternCopyRaw(o: [*]u8, dst: usize, offset: usize, end: usize) void {
    switch (offset) {
        inline 1...15 => |p| {
            const stride = comptime p * ((16 + p - 1) / p);
            const base: @Vector(16, u8) = o[dst -% p ..][0..16].*;
            o[dst..][0..16].* = @shuffle(u8, base, undefined, patternMask(p, 0));
            o[dst +% 16 ..][0..16].* = @shuffle(u8, base, undefined, patternMask(p, 16));
            var d = dst +% 32;
            while (d < end) : (d +%= 16) o[d..][0..16].* = o[d -% stride ..][0..16].*;
        },
        else => {
            var d = dst;
            while (d < end) : (d +%= 1) o[d] = o[d -% offset];
        },
    }
}

// What executing a sequence needs besides the sequence itself.
const Exec = struct {
    out: []u8,
    lits: []const u8,
    lit_end: usize,
    oend: usize,
    fast_end: usize,
    frame_start: usize,
    window: u64,
    bound: Bound,
};

// Copies the literals and the match of a sequence to the output.
inline fn execSequence(x: *const Exec, op_ptr: *usize, lit_ptr: *usize, seq: Seq) Error!void {
    const op = op_ptr.*;
    const lit = lit_ptr.*;
    const lit_op_end = op + seq.lit;
    const seq_len = seq.lit + seq.match;
    if (lit +% seq.lit <= x.lit_end and op +% seq_len <= x.fast_end and seq.offset <= @min(lit_op_end -% x.frame_start, x.window)) {
        // The guard above proves every access below in bounds: the
        // literals carry `wildcopy` readable bytes past their end, and the
        // output has 32 bytes of room past `fast_end`.
        const o = x.out.ptr;
        const l = x.lits.ptr;
        o[op..][0..16].* = l[lit..][0..16].*;
        if (seq.lit > 16) {
            var k: usize = 16;
            while (true) {
                o[op +% k ..][0..16].* = l[lit +% k ..][0..16].*;
                o[op +% k +% 16 ..][0..16].* = l[lit +% k +% 16 ..][0..16].*;
                k +%= 32;
                if (k >= seq.lit) break;
            }
        }
        const offset: usize = @intCast(seq.offset);
        const end = op +% seq_len;
        if (offset >= 16) {
            var d = lit_op_end;
            o[d..][0..16].* = o[d -% offset ..][0..16].*;
            d +%= 16;
            while (d < end) : (d +%= 16) o[d..][0..16].* = o[d -% offset ..][0..16].*;
        } else {
            patternCopyRaw(o, lit_op_end, offset, end);
        }
    } else {
        try execSequenceSlow(x, op, lit, seq);
    }
    lit_ptr.* = lit + seq.lit;
    op_ptr.* = op + seq_len;
}

// A sequence near the end of the output or of the literals, or one that
// is invalid.
noinline fn execSequenceSlow(x: *const Exec, op: usize, lit: usize, seq: Seq) Error!void {
    @branchHint(.cold);
    const lit_op_end = op + seq.lit;
    if (seq.lit > x.lit_end - lit) return error.Corrupt;
    if (seq.lit + seq.match > x.oend - op) return boundError(x.bound);
    if (seq.offset > lit_op_end - x.frame_start) return error.Corrupt;
    if (seq.offset > x.window) return error.WindowExceeded;
    @memcpy(x.out[op..lit_op_end], x.lits[lit..][0..seq.lit]);
    matchCopy(x.out, lit_op_end, @intCast(seq.offset), seq.match);
}

// Decodes and executes the sequences of a block. Returns the size of its
// output.
fn decompressSequences(c: *Context, out: []u8, ostart: usize, oend: usize, bound: Bound, frame_start: usize, src: []const u8, nb_seq: usize) Error!usize {
    var op = ostart;
    var lit: usize = 0;
    const lits = c.lits;
    const lit_end = c.lit_size;
    if (nb_seq > 0) {
        c.fse_entropy = true;
        var st: SeqState = .{
            .bit = BitReader.init(src) catch return error.Corrupt,
            .ll = 0,
            .ml = 0,
            .of = 0,
            .prev = .{ c.rep[0], c.rep[1], c.rep[2] },
        };
        st.ll = @intCast(st.bit.read(c.ll.log));
        _ = st.bit.reload();
        st.of = @intCast(st.bit.read(c.of.log));
        _ = st.bit.reload();
        st.ml = @intCast(st.bit.read(c.ml.log));
        _ = st.bit.reload();
        const tables: Tables = .{ .ll = c.ll.cells.ptr[0 .. 1 << sequences.ll_fse_log], .ml = c.ml.cells.ptr[0 .. 1 << sequences.ml_fse_log], .of = c.of.cells.ptr[0 .. 1 << sequences.off_fse_log] };
        const window = c.window_size;
        // Sequences that end this far before the bound, with room for the
        // wide copies, take the fast path.
        const fast_end = @min(oend, out.len -| 32);
        const x: Exec = .{ .out = out, .lits = lits, .lit_end = lit_end, .oend = oend, .fast_end = fast_end, .frame_start = frame_start, .window = window, .bound = bound };
        var left = nb_seq;
        while (left > 1) : (left -= 1) {
            const seq = decodeSequence(&tables, &st, false);
            try execSequence(&x, &op, &lit, seq);
        }
        try execSequence(&x, &op, &lit, decodeSequence(&tables, &st, true));
        if (!st.bit.finished()) return error.Corrupt;
        for (0..3) |i| c.rep[i] = @truncate(st.prev[i]);
    }
    const last = lit_end - lit;
    if (last > oend - op) return boundError(bound);
    @memcpy(out[op..][0..last], lits[lit..][0..last]);
    op += last;
    return op - ostart;
}

// `ZSTD_decompressBlock_internal`.
fn decompressBlock(c: *Context, o: *Out, oend: usize, bound: Bound, frame_start: usize, src: []const u8) Error!usize {
    if (src.len > c.block_max) return error.Corrupt;
    const lit_csize = try decodeLiterals(c, src);
    const rest = src[lit_csize..];
    const h = try decodeSeqHeaders(c, rest);
    return decompressSequences(c, o.buf, o.len, oend, bound, frame_start, rest[h.size..], h.nb_seq);
}

const FrameHeader = struct {
    size: usize,
    window_size: u64,
    content_size: ?u64,
    dict_id: u32,
    checksum: bool,
};

fn frameHeaderSize(src: []const u8) usize {
    const fhd = src[4];
    const did = fhd & 3;
    const single = (fhd >> 5) & 1;
    const fcs = fhd >> 6;
    const did_size = [4]usize{ 0, 1, 2, 4 };
    const fcs_size = [4]usize{ 0, 2, 4, 8 };
    return 5 + @as(usize, 1 - single) + did_size[did] + fcs_size[fcs] + @intFromBool(single == 1 and fcs == 0);
}

fn parseFrameHeader(src: []const u8) Error!FrameHeader {
    const size = frameHeaderSize(src);
    const fhd = src[4];
    var pos: usize = 5;
    const single = (fhd >> 5) & 1 == 1;
    if (fhd & 0x08 != 0) return error.Unsupported;
    var window: u64 = 0;
    if (!single) {
        const wl_byte = src[pos];
        pos += 1;
        const window_log: u32 = (wl_byte >> 3) + window_log_min;
        if (window_log > window_log_max) return error.WindowTooLarge;
        window = @as(u64, 1) << @intCast(window_log);
        window += (window >> 3) * (wl_byte & 7);
    }
    var dict_id: u32 = 0;
    switch (fhd & 3) {
        0 => {},
        1 => {
            dict_id = src[pos];
            pos += 1;
        },
        2 => {
            dict_id = read16(src, pos);
            pos += 2;
        },
        else => {
            dict_id = read32(src, pos);
            pos += 4;
        },
    }
    var content: ?u64 = null;
    switch (fhd >> 6) {
        0 => if (single) {
            content = src[pos];
        },
        1 => content = @as(u64, read16(src, pos)) + 256,
        2 => content = read32(src, pos),
        else => content = read64(src, pos),
    }
    if (single) window = content.?;
    return .{ .size = size, .window_size = window, .content_size = content, .dict_id = dict_id, .checksum = (fhd >> 2) & 1 == 1 };
}

// `ZSTD_decompressFrame`. Returns the number of input bytes it read.
fn decompressFrame(c: *Context, o: *Out, src: []const u8) Error!usize {
    if (src.len < 6 + 3) return error.Corrupt;
    const fh_size = frameHeaderSize(src);
    if (src.len < fh_size + 3) return error.Corrupt;
    if (read32(src, 0) != magic_number) return error.UnknownFrame;
    const fh = try parseFrameHeader(src);
    if (fh.dict_id != 0) return error.DictionaryRequired;
    c.resetFrame();
    c.window_size = fh.window_size;
    c.block_max = @intCast(@min(fh.window_size, block_size_max));
    const frame_start = o.len;
    var frame_end: usize = o.limit;
    var frame_bound: Bound = .limit;
    if (fh.content_size) |fcs| {
        if (fcs > o.limit - o.len) return error.OutputTooLarge;
        frame_end = o.len + @as(usize, @intCast(fcs));
        frame_bound = .frame;
    }
    var ip = fh.size;
    while (true) {
        if (src.len - ip < 3) return error.Corrupt;
        const bh = read24(src, ip);
        const last = bh & 1 == 1;
        const kind = (bh >> 1) & 3;
        const csize: usize = bh >> 3;
        ip += 3;
        if (kind == 3) return error.Corrupt;
        const in_size: usize = if (kind == 1) 1 else csize;
        if (in_size > src.len - ip) return error.Corrupt;
        var oend = o.len + c.block_max;
        var bound: Bound = .block;
        if (frame_end <= oend) {
            oend = frame_end;
            bound = frame_bound;
        }
        try o.reserve(oend - o.len);
        const block = src[ip..][0..in_size];
        const produced: usize = switch (kind) {
            0, 1 => blk: {
                if (csize > oend - o.len) return boundError(if (csize > c.block_max) .block else bound);
                if (kind == 0) @memcpy(o.buf[o.len..][0..csize], block) else @memset(o.buf[o.len..][0..csize], block[0]);
                break :blk csize;
            },
            else => try decompressBlock(c, o, oend, bound, frame_start, block),
        };
        o.len += produced;
        ip += in_size;
        if (last) break;
    }
    if (fh.content_size) |fcs| {
        if (o.len - frame_start != fcs) return error.Corrupt;
    }
    if (fh.checksum) {
        if (src.len - ip < 4) return error.ChecksumMismatch;
        const want: u32 = @truncate(std.hash.XxHash64.hash(0, o.buf[frame_start..o.len]));
        if (read32(src, ip) != want) return error.ChecksumMismatch;
        ip += 4;
    }
    return ip;
}

// `ZSTD_decompressMultiFrame` without dictionaries.
fn decompressFrames(c: *Context, o: *Out, input: []const u8) Error!void {
    var src = input;
    var more_than_one = false;
    while (src.len >= 5) {
        const magic = read32(src, 0);
        if (magic & skippable_mask == skippable_magic) {
            if (src.len < 8) return error.Corrupt;
            const size = read32(src, 4);
            if (size +% 8 < size) return error.Unsupported;
            const total = @as(usize, size) + 8;
            if (total > src.len) return error.Corrupt;
            src = src[total..];
            continue;
        }
        const n = decompressFrame(c, o, src) catch |e| {
            if (e == error.UnknownFrame and more_than_one) return error.Corrupt;
            return e;
        };
        src = src[n..];
        more_than_one = true;
    }
    if (src.len != 0) return error.Corrupt;
}

/// Decompresses every frame of `src` into `dst` and returns the number of
/// bytes written. Fails with `error.OutputTooLarge` when the content does
/// not fit.
pub fn decompress(gpa: std.mem.Allocator, dst: []u8, src: []const u8) Error!usize {
    const c = try gpa.create(Context);
    defer gpa.destroy(c);
    c.init();
    var o: Out = .{ .gpa = null, .buf = dst, .len = 0, .limit = dst.len };
    try decompressFrames(c, &o, src);
    return o.len;
}

/// The declared content size that `decompressAlloc` reserves whatever the
/// input, and the ratio of content to input up to which it reserves more.
const prealloc_floor = 1 << 20;
const prealloc_ratio = 256;

/// Decompresses every frame of `src` into a new buffer that the caller
/// owns. Fails with `error.OutputTooLarge` when the content is larger than
/// `max_size` bytes.
pub fn decompressAlloc(gpa: std.mem.Allocator, src: []const u8, max_size: usize) Error![]u8 {
    const c = try gpa.create(Context);
    defer gpa.destroy(c);
    c.init();
    var o: Out = .{ .gpa = gpa, .buf = &.{}, .len = 0, .limit = max_size };
    // The declared size is a claim of a few bytes of input, so it sizes
    // the buffer only while the input could plausibly hold that much, and
    // the buffer of a larger claim grows with the data the frames hold.
    if (contentSize(src)) |n| {
        if (n > max_size) return error.OutputTooLarge;
        const plausible = @max(prealloc_floor, src.len *| prealloc_ratio);
        if (n <= plausible) o.buf = try gpa.alloc(u8, @as(usize, @intCast(n)) + wildcopy);
    }
    errdefer gpa.free(o.buf);
    try decompressFrames(c, &o, src);
    return gpa.realloc(o.buf, o.len);
}

/// The content size that the header of the first frame of `src` declares,
/// or null when the header leaves it out or `src` does not start with a
/// valid frame header.
pub fn contentSize(src: []const u8) ?u64 {
    if (src.len < 5 or read32(src, 0) != magic_number) return null;
    if (src.len < frameHeaderSize(src)) return null;
    const fh = parseFrameHeader(src) catch return null;
    return fh.content_size;
}

test "default sequence tables equal the reference tables" {
    // Spot checks against LL_defaultDTable, ML_defaultDTable and
    // OF_defaultDTable of zstd_decompress_block.c.
    try std.testing.expectEqual(SeqSymbol{ .next_state = 0, .add_bits = 0, .nb_bits = 4, .base = 0 }, ll_default[0]);
    try std.testing.expectEqual(SeqSymbol{ .next_state = 32, .add_bits = 0, .nb_bits = 5, .base = 1 }, ll_default[2]);
    try std.testing.expectEqual(SeqSymbol{ .next_state = 0, .add_bits = 13, .nb_bits = 6, .base = 8192 }, ll_default[63]);
    try std.testing.expectEqual(SeqSymbol{ .next_state = 0, .add_bits = 0, .nb_bits = 6, .base = 3 }, ml_default[0]);
    try std.testing.expectEqual(SeqSymbol{ .next_state = 0, .add_bits = 10, .nb_bits = 6, .base = 1027 }, ml_default[63]);
    try std.testing.expectEqual(SeqSymbol{ .next_state = 16, .add_bits = 7, .nb_bits = 4, .base = 125 }, of_default[15]);
    try std.testing.expectEqual(SeqSymbol{ .next_state = 0, .add_bits = 24, .nb_bits = 5, .base = 16777213 }, of_default[31]);
}

// Probe: plans the codec, TLS, and BoGo checks on every system.
