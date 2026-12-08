//! Quality 0: one pass over each fragment that emits every command as soon
//! as it finds the match, with the command code of the previous fragment
//! (brotli 1.1.0, enc/compress_fragment.c).

const std = @import("std");
const common = @import("common.zig");
const entropy = @import("entropy.zig");
const bit_stream = @import("bit_stream.zig");

const BitWriter = common.BitWriter;
const log2FloorNonZero = common.log2FloorNonZero;

const max_distance: usize = common.maxBackwardLimit(18);
const hash_mul32: u64 = 0x1E35A7BD;

pub const Arena = struct {
    lit_depth: [256]u8 = @splat(0),
    lit_bits: [256]u16 = @splat(0),
    /// The command and distance codes of the next fragment, 64 symbols
    /// each: 0 to 15 copy with the last distance, 16 to 39 copy without
    /// insert, 40 to 63 insert without copy.
    cmd_depth: [128]u8 = @splat(0),
    cmd_bits: [128]u16 = @splat(0),
    cmd_histo: [128]u32 = @splat(0),
    cmd_code: [512]u8 = @splat(0),
    cmd_code_numbits: usize = 0,
    tree: [2 * common.num_literal_symbols + 1]entropy.HuffmanTree = undefined,
    histogram: [256]u32 = @splat(0),
    tmp_depth: [common.num_command_symbols]u8 = @splat(0),
    tmp_bits: [64]u16 = @splat(0),

    /// The command and distance codes of the first fragment.
    pub fn initCommandPrefixCodes(s: *Arena) void {
        const depths = [128]u8{
            0,  4,  4,  5,  6,  6,  7,  7,  7,  7,  7,  8,  8,  8,  8,  8,
            0,  0,  0,  4,  4,  4,  4,  4,  5,  5,  6,  6,  6,  6,  7,  7,
            7,  7,  10, 10, 10, 10, 10, 10, 0,  4,  4,  5,  5,  5,  6,  6,
            7,  8,  8,  9,  10, 10, 10, 10, 10, 10, 10, 10, 10, 10, 10, 10,
            5,  0,  0,  0,  0,  0,  0,  0,  0,  0,  0,  0,  0,  0,  0,  0,
            6,  6,  6,  6,  6,  6,  5,  5,  5,  5,  5,  5,  4,  4,  4,  4,
            4,  4,  4,  5,  5,  5,  5,  5,  5,  6,  6,  7,  7,  7,  8,  10,
            12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 0,  0,  0,  0,
        };
        const bits = [128]u16{
            0,    0,    8,    9,    3,   35,   7,    71,
            39,   103,  23,   47,   175, 111,  239,  31,
            0,    0,    0,    4,    12,  2,    10,   6,
            13,   29,   11,   43,   27,  59,   87,   55,
            15,   79,   319,  831,  191, 703,  447,  959,
            0,    14,   1,    25,   5,   21,   19,   51,
            119,  159,  95,   223,  479, 991,  63,   575,
            127,  639,  383,  895,  255, 767,  511,  1023,
            14,   0,    0,    0,    0,   0,    0,    0,
            0,    0,    0,    0,    0,   0,    0,    0,
            27,   59,   7,    39,   23,  55,   30,   1,
            17,   9,    25,   5,    0,   8,    4,    12,
            2,    10,   6,    21,   13,  29,   3,    19,
            11,   15,   47,   31,   95,  63,   127,  255,
            767,  2815, 1791, 3839, 511, 2559, 1535, 3583,
            1023, 3071, 2047, 4095, 0,   0,    0,    0,
        };
        const code = [_]u8{
            0xff, 0x77, 0xd5, 0xbf, 0xe7, 0xde, 0xea, 0x9e, 0x51, 0x5d, 0xde, 0xc6,
            0x70, 0x57, 0xbc, 0x58, 0x58, 0x58, 0xd8, 0xd8, 0x58, 0xd5, 0xcb, 0x8c,
            0xea, 0xe0, 0xc3, 0x87, 0x1f, 0x83, 0xc1, 0x60, 0x1c, 0x67, 0xb2, 0xaa,
            0x06, 0x83, 0xc1, 0x60, 0x30, 0x18, 0xcc, 0xa1, 0xce, 0x88, 0x54, 0x94,
            0x46, 0xe1, 0xb0, 0xd0, 0x4e, 0xb2, 0xf7, 0x04, 0x00,
        };
        s.cmd_depth = depths;
        s.cmd_bits = bits;
        @memcpy(s.cmd_code[0..code.len], &code);
        s.cmd_code_numbits = 448;
    }
};

inline fn hash(p: [*]const u8, shift: u6) u32 {
    const h = (common.load64(p) << 24) *% hash_mul32;
    return @truncate(h >> shift);
}

inline fn hashBytesAtOffset(v: u64, comptime offset: u6, shift: u6) u32 {
    const h = ((v >> (8 * offset)) << 24) *% hash_mul32;
    return @truncate(h >> shift);
}

inline fn isMatch(p1: [*]const u8, p2: [*]const u8) bool {
    return common.load32(p1) == common.load32(p2) and p1[4] == p2[4];
}

fn buildAndStoreLiteralPrefixCode(s: *Arena, input: []const u8, w: *BitWriter) usize {
    const histogram = &s.histogram;
    @memset(histogram, 0);
    var histogram_total: usize = undefined;
    if (input.len < (1 << 15)) {
        for (input) |b| histogram[b] += 1;
        histogram_total = input.len;
        for (histogram) |*h| {
            const adjust = 2 * @as(u32, @min(h.*, 11));
            h.* += adjust;
            histogram_total += adjust;
        }
    } else {
        const sample_rate = 29;
        var i: usize = 0;
        while (i < input.len) : (i += sample_rate) histogram[input[i]] += 1;
        histogram_total = (input.len + sample_rate - 1) / sample_rate;
        for (histogram) |*h| {
            const adjust = 1 + 2 * @as(u32, @min(h.*, 11));
            h.* += adjust;
            histogram_total += adjust;
        }
    }
    bit_stream.buildAndStoreHuffmanTreeFast(&s.tree, histogram, histogram_total, 8, &s.lit_depth, &s.lit_bits, w);
    var literal_ratio: usize = 0;
    for (histogram, s.lit_depth) |h, d| {
        if (h != 0) literal_ratio += h * @as(usize, d);
    }
    return (literal_ratio * 125) / histogram_total;
}

fn buildAndStoreCommandPrefixCode(s: *Arena, w: *BitWriter) void {
    const histogram = &s.cmd_histo;
    const depth = &s.cmd_depth;
    const bits = &s.cmd_bits;
    const tmp_depth = &s.tmp_depth;
    const tmp_bits = &s.tmp_bits;
    @memset(tmp_depth, 0);
    entropy.createHuffmanTree(histogram[0..64], 15, &s.tree, depth[0..64]);
    entropy.createHuffmanTree(histogram[64..128], 14, &s.tree, depth[64..128]);
    @memcpy(tmp_depth[0..24], depth[0..24]);
    @memcpy(tmp_depth[24..32], depth[40..48]);
    @memcpy(tmp_depth[32..40], depth[24..32]);
    @memcpy(tmp_depth[40..48], depth[48..56]);
    @memcpy(tmp_depth[48..56], depth[32..40]);
    @memcpy(tmp_depth[56..64], depth[56..64]);
    entropy.convertBitDepthsToSymbols(tmp_depth[0..64], tmp_bits);
    @memcpy(bits[0..24], tmp_bits[0..24]);
    @memcpy(bits[24..32], tmp_bits[32..40]);
    @memcpy(bits[32..40], tmp_bits[48..56]);
    @memcpy(bits[40..48], tmp_bits[24..32]);
    @memcpy(bits[48..56], tmp_bits[40..48]);
    @memcpy(bits[56..64], tmp_bits[56..64]);
    entropy.convertBitDepthsToSymbols(depth[64..128], bits[64..128]);
    @memset(tmp_depth[0..64], 0);
    @memcpy(tmp_depth[0..8], depth[0..8]);
    @memcpy(tmp_depth[64..72], depth[8..16]);
    @memcpy(tmp_depth[128..136], depth[16..24]);
    @memcpy(tmp_depth[192..200], depth[24..32]);
    @memcpy(tmp_depth[384..392], depth[32..40]);
    for (0..8) |i| {
        tmp_depth[128 + 8 * i] = depth[40 + i];
        tmp_depth[256 + 8 * i] = depth[48 + i];
        tmp_depth[448 + 8 * i] = depth[56 + i];
    }
    bit_stream.storeHuffmanTree(tmp_depth, &s.tree, w);
    bit_stream.storeHuffmanTree(depth[64..128], &s.tree, w);
}

// Writes the code of `code` and its `nbits` extra bits in one store. A
// code takes at most 15 bits and its extra bits at most 24.
inline fn writeCode(w: *BitWriter, depth: []const u8, bits: []const u16, code: usize, nbits: usize, extra: usize) void {
    const d = depth[code];
    w.writeBits(d + nbits, bits[code] | (@as(u64, extra) << @intCast(d)));
}

inline fn emitInsertLen(insertlen: usize, depth: []const u8, bits: []const u16, histo: []u32, w: *BitWriter) void {
    if (insertlen < 6) {
        const code = insertlen + 40;
        w.writeBits(depth[code], bits[code]);
        histo[code] += 1;
    } else if (insertlen < 130) {
        const tail = insertlen - 2;
        const nbits = log2FloorNonZero(tail) - 1;
        const prefix = tail >> @intCast(nbits);
        const inscode = (nbits << 1) + prefix + 42;
        writeCode(w, depth, bits, inscode, nbits, tail - (prefix << @intCast(nbits)));
        histo[inscode] += 1;
    } else if (insertlen < 2114) {
        const tail = insertlen - 66;
        const nbits = log2FloorNonZero(tail);
        const code = nbits + 50;
        writeCode(w, depth, bits, code, nbits, tail - (@as(usize, 1) << @intCast(nbits)));
        histo[code] += 1;
    } else {
        writeCode(w, depth, bits, 61, 12, insertlen - 2114);
        histo[61] += 1;
    }
}

inline fn emitLongInsertLen(insertlen: usize, depth: []const u8, bits: []const u16, histo: []u32, w: *BitWriter) void {
    if (insertlen < 22594) {
        writeCode(w, depth, bits, 62, 14, insertlen - 6210);
        histo[62] += 1;
    } else {
        writeCode(w, depth, bits, 63, 24, insertlen - 22594);
        histo[63] += 1;
    }
}

inline fn emitCopyLen(copylen: usize, depth: []const u8, bits: []const u16, histo: []u32, w: *BitWriter) void {
    if (copylen < 10) {
        w.writeBits(depth[copylen + 14], bits[copylen + 14]);
        histo[copylen + 14] += 1;
    } else if (copylen < 134) {
        const tail = copylen - 6;
        const nbits = log2FloorNonZero(tail) - 1;
        const prefix = tail >> @intCast(nbits);
        const code = (nbits << 1) + prefix + 20;
        writeCode(w, depth, bits, code, nbits, tail - (prefix << @intCast(nbits)));
        histo[code] += 1;
    } else if (copylen < 2118) {
        const tail = copylen - 70;
        const nbits = log2FloorNonZero(tail);
        const code = nbits + 28;
        writeCode(w, depth, bits, code, nbits, tail - (@as(usize, 1) << @intCast(nbits)));
        histo[code] += 1;
    } else {
        writeCode(w, depth, bits, 39, 24, copylen - 2118);
        histo[39] += 1;
    }
}

inline fn emitCopyLenLastDistance(copylen: usize, depth: []const u8, bits: []const u16, histo: []u32, w: *BitWriter) void {
    if (copylen < 12) {
        w.writeBits(depth[copylen - 4], bits[copylen - 4]);
        histo[copylen - 4] += 1;
    } else if (copylen < 72) {
        const tail = copylen - 8;
        const nbits = log2FloorNonZero(tail) - 1;
        const prefix = tail >> @intCast(nbits);
        const code = (nbits << 1) + prefix + 4;
        writeCode(w, depth, bits, code, nbits, tail - (prefix << @intCast(nbits)));
        histo[code] += 1;
    } else if (copylen < 136) {
        const tail = copylen - 8;
        const code = (tail >> 5) + 30;
        writeCode(w, depth, bits, code, 5, tail & 31);
        w.writeBits(depth[64], bits[64]);
        histo[code] += 1;
        histo[64] += 1;
    } else if (copylen < 2120) {
        const tail = copylen - 72;
        const nbits = log2FloorNonZero(tail);
        const code = nbits + 28;
        writeCode(w, depth, bits, code, nbits, tail - (@as(usize, 1) << @intCast(nbits)));
        w.writeBits(depth[64], bits[64]);
        histo[code] += 1;
        histo[64] += 1;
    } else {
        writeCode(w, depth, bits, 39, 24, copylen - 2120);
        w.writeBits(depth[64], bits[64]);
        histo[39] += 1;
        histo[64] += 1;
    }
}

inline fn emitDistance(distance: usize, depth: []const u8, bits: []const u16, histo: []u32, w: *BitWriter) void {
    const d = distance + 3;
    const nbits = log2FloorNonZero(d) - 1;
    const prefix = (d >> @intCast(nbits)) & 1;
    const offset = (2 + prefix) << @intCast(nbits);
    const distcode = 2 * (nbits - 1) + prefix + 80;
    writeCode(w, depth, bits, distcode, nbits, d - offset);
    histo[distcode] += 1;
}

inline fn emitLiterals(input: []const u8, depth: []const u8, bits: []const u16, w: *BitWriter) void {
    w.writeSymbols(input, depth, bits);
}

pub fn storeMetaBlockHeader(len: usize, is_uncompressed: bool, w: *BitWriter) void {
    var nibbles: usize = 6;
    w.writeBits(1, 0);
    if (len <= (1 << 16)) {
        nibbles = 4;
    } else if (len <= (1 << 20)) {
        nibbles = 5;
    }
    w.writeBits(2, nibbles - 4);
    w.writeBits(nibbles * 4, len - 1);
    w.writeBits(1, @intFromBool(is_uncompressed));
}

pub fn updateBits(n_bits_in: usize, bits_in: u32, pos_in: usize, array: []u8) void {
    var n_bits = n_bits_in;
    var bits = bits_in;
    var pos = pos_in;
    while (n_bits > 0) {
        const byte_pos = pos >> 3;
        const n_unchanged_bits = pos & 7;
        const n_changed_bits = @min(n_bits, 8 - n_unchanged_bits);
        const total_bits = n_unchanged_bits + n_changed_bits;
        const mask: u32 = (~((@as(u32, 1) << @intCast(total_bits)) - 1)) | ((@as(u32, 1) << @intCast(n_unchanged_bits)) - 1);
        const unchanged_bits = array[byte_pos] & mask;
        const changed_bits = bits & ((@as(u32, 1) << @intCast(n_changed_bits)) - 1);
        array[byte_pos] = @truncate((changed_bits << @intCast(n_unchanged_bits)) | unchanged_bits);
        n_bits -= n_changed_bits;
        bits >>= @intCast(n_changed_bits);
        pos += n_changed_bits;
    }
}

pub fn rewindBitPosition(new_storage_ix: usize, w: *BitWriter) void {
    const bitpos = new_storage_ix & 7;
    const mask = (@as(usize, 1) << @intCast(bitpos)) - 1;
    w.buf[new_storage_ix >> 3] &= @truncate(mask);
    w.pos = new_storage_ix;
}

fn shouldMergeBlock(s: *Arena, data: []const u8, depths: []const u8) bool {
    const histo = &s.histogram;
    const sample_rate = 43;
    @memset(histo, 0);
    var i: usize = 0;
    while (i < data.len) : (i += sample_rate) histo[data[i]] += 1;
    const total = (data.len + sample_rate - 1) / sample_rate;
    var r: f64 = (common.fastLog2(total) + 0.5) * @as(f64, @floatFromInt(total)) + 200;
    for (histo, 0..) |h, k| {
        r -= @as(f64, @floatFromInt(h)) * (@as(f64, @floatFromInt(depths[k])) + common.fastLog2(h));
    }
    return r >= 0.0;
}

fn shouldUseUncompressedMode(metablock_start: usize, next_emit: usize, insertlen: usize, literal_ratio: usize) bool {
    const compressed = next_emit - metablock_start;
    if (compressed * 50 > insertlen) return false;
    return literal_ratio > 980;
}

pub fn emitUncompressedMetaBlock(block: []const u8, storage_ix_start: usize, w: *BitWriter) void {
    rewindBitPosition(storage_ix_start, w);
    storeMetaBlockHeader(block.len, true, w);
    w.pos = (w.pos + 7) & ~@as(usize, 7);
    @memcpy(w.buf[w.pos >> 3 ..][0..block.len], block);
    w.pos += block.len << 3;
    w.buf[w.pos >> 3] = 0;
}

const cmd_histo_seed = [128]u32{
    0, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 0, 0, 0, 1, 1, 1, 1, 1,
    1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 0, 1, 1, 1, 1, 1, 1, 1,
    1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 0, 0, 0, 0, 0, 0, 0,
    0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1,
    1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1,
    1, 1, 1, 1, 0, 0, 0, 0,
};

fn compressFragmentFastImpl(s: *Arena, all: []const u8, is_last: bool, table: []i32, comptime table_bits: u6, w_out: *BitWriter) void {
    // The writer lives in a local, which the stores to the output and the
    // table cannot alias. The calls that are not inlined get a copy.
    var w_local = w_out.*;
    const w = &w_local;
    defer w_out.* = w_local;
    const cmd_depth = &s.cmd_depth;
    const cmd_bits = &s.cmd_bits;
    const cmd_histo = &s.cmd_histo;
    const lit_depth = &s.lit_depth;
    const lit_bits = &s.lit_bits;
    const data = all.ptr;
    // Indices into `all`: the start of the current input, the first byte
    // no copy covers yet, and the start of the meta-block.
    var input: usize = 0;
    var input_size = all.len;
    var next_emit: usize = 0;
    const first_block_size = 3 << 15;
    const merge_block_size = 1 << 16;
    const input_margin_bytes = common.window_gap;
    const min_match_len = 5;
    var metablock_start: usize = 0;
    var block_size: usize = @min(input_size, first_block_size);
    var total_block_size = block_size;
    var mlen_storage_ix = w.pos + 3;
    var literal_ratio: usize = undefined;
    var ip: usize = undefined;
    var ip_end: usize = undefined;
    var last_distance: isize = undefined;
    const shift: u6 = @intCast(64 - @as(u32, table_bits));

    {
        var t = w_local;
        storeMetaBlockHeader(block_size, false, &t);
        w_local = t;
    }
    w.writeBits(13, 0);
    {
        var t = w_local;
        literal_ratio = buildAndStoreLiteralPrefixCode(s, all[input..][0..block_size], &t);
        w_local = t;
    }
    {
        var i: usize = 0;
        while (i + 7 < s.cmd_code_numbits) : (i += 8) w.writeBits(8, s.cmd_code[i >> 3]);
    }
    w.writeBits(s.cmd_code_numbits & 7, s.cmd_code[s.cmd_code_numbits >> 3]);

    outer: while (true) {
        // emit_commands
        cmd_histo.* = cmd_histo_seed;
        ip = input;
        last_distance = -1;
        ip_end = input + block_size;
        var next_block = false;
        if (block_size >= input_margin_bytes) {
            const len_limit = @min(block_size - min_match_len, input_size - input_margin_bytes);
            const ip_limit = input + len_limit;
            ip += 1;
            var next_hash = hash(data + ip, shift);
            search: while (true) {
                var skip: u32 = 32;
                var next_ip = ip;
                var candidate: usize = undefined;
                trawl: while (true) {
                    while (true) {
                        const h = next_hash;
                        const bytes_between_hash_lookups = skip >> 5;
                        skip += 1;
                        ip = next_ip;
                        next_ip = ip + bytes_between_hash_lookups;
                        if (next_ip > ip_limit) break :search;
                        next_hash = hash(data + next_ip, shift);
                        candidate = @intCast(@as(isize, @intCast(ip)) - last_distance);
                        if (isMatch(data + ip, data + candidate)) {
                            if (candidate < ip) {
                                table[h] = @intCast(ip);
                                break;
                            }
                        }
                        candidate = @intCast(table[h]);
                        table[h] = @intCast(ip);
                        if (isMatch(data + ip, data + candidate)) break;
                    }
                    if (ip - candidate > max_distance) continue :trawl;
                    break;
                }
                {
                    const base = ip;
                    const matched = 5 + common.findMatchLengthWithLimit(data + candidate + 5, data + ip + 5, ip_end - ip - 5);
                    const distance: isize = @intCast(base - candidate);
                    const insert = base - next_emit;
                    ip += matched;
                    if (insert < 6210) {
                        emitInsertLen(insert, cmd_depth, cmd_bits, cmd_histo, w);
                    } else if (shouldUseUncompressedMode(metablock_start, next_emit, insert, literal_ratio)) {
                        {
                            var t = w_local;
                            emitUncompressedMetaBlock(all[metablock_start..base], mlen_storage_ix - 3, &t);
                            w_local = t;
                        }
                        input_size -= base - input;
                        input = base;
                        next_emit = input;
                        next_block = true;
                        break :search;
                    } else {
                        emitLongInsertLen(insert, cmd_depth, cmd_bits, cmd_histo, w);
                    }
                    emitLiterals(all[next_emit..][0..insert], lit_depth, lit_bits, w);
                    if (distance == last_distance) {
                        w.writeBits(cmd_depth[64], cmd_bits[64]);
                        cmd_histo[64] += 1;
                    } else {
                        emitDistance(@intCast(distance), cmd_depth, cmd_bits, cmd_histo, w);
                        last_distance = distance;
                    }
                    emitCopyLenLastDistance(matched, cmd_depth, cmd_bits, cmd_histo, w);
                    next_emit = ip;
                    if (ip >= ip_limit) break :search;
                    const input_bytes = common.load64(data + ip - 3);
                    var prev_hash = hashBytesAtOffset(input_bytes, 0, shift);
                    const cur_hash = hashBytesAtOffset(input_bytes, 3, shift);
                    table[prev_hash] = @intCast(ip - 3);
                    prev_hash = hashBytesAtOffset(input_bytes, 1, shift);
                    table[prev_hash] = @intCast(ip - 2);
                    prev_hash = hashBytesAtOffset(input_bytes, 2, shift);
                    table[prev_hash] = @intCast(ip - 1);
                    candidate = @intCast(table[cur_hash]);
                    table[cur_hash] = @intCast(ip);
                }
                while (isMatch(data + ip, data + candidate)) {
                    const base = ip;
                    const matched = 5 + common.findMatchLengthWithLimit(data + candidate + 5, data + ip + 5, ip_end - ip - 5);
                    if (ip - candidate > max_distance) break;
                    ip += matched;
                    last_distance = @intCast(base - candidate);
                    emitCopyLen(matched, cmd_depth, cmd_bits, cmd_histo, w);
                    emitDistance(@intCast(last_distance), cmd_depth, cmd_bits, cmd_histo, w);
                    next_emit = ip;
                    if (ip >= ip_limit) break :search;
                    const input_bytes = common.load64(data + ip - 3);
                    var prev_hash = hashBytesAtOffset(input_bytes, 0, shift);
                    const cur_hash = hashBytesAtOffset(input_bytes, 3, shift);
                    table[prev_hash] = @intCast(ip - 3);
                    prev_hash = hashBytesAtOffset(input_bytes, 1, shift);
                    table[prev_hash] = @intCast(ip - 2);
                    prev_hash = hashBytesAtOffset(input_bytes, 2, shift);
                    table[prev_hash] = @intCast(ip - 1);
                    candidate = @intCast(table[cur_hash]);
                    table[cur_hash] = @intCast(ip);
                }
                ip += 1;
                next_hash = hash(data + ip, shift);
            }
        }
        if (!next_block) {
            // emit_remainder
            input += block_size;
            input_size -= block_size;
            block_size = @min(input_size, merge_block_size);
            if (input_size > 0 and total_block_size + block_size <= (1 << 20) and shouldMergeBlock(s, all[input..][0..block_size], lit_depth)) {
                total_block_size += block_size;
                updateBits(20, @intCast(total_block_size - 1), mlen_storage_ix, w.buf);
                continue :outer;
            }
            if (next_emit < ip_end) {
                const insert = ip_end - next_emit;
                if (insert < 6210) {
                    emitInsertLen(insert, cmd_depth, cmd_bits, cmd_histo, w);
                    emitLiterals(all[next_emit..][0..insert], lit_depth, lit_bits, w);
                } else if (shouldUseUncompressedMode(metablock_start, next_emit, insert, literal_ratio)) {
                    {
                        var t = w_local;
                        emitUncompressedMetaBlock(all[metablock_start..ip_end], mlen_storage_ix - 3, &t);
                        w_local = t;
                    }
                } else {
                    emitLongInsertLen(insert, cmd_depth, cmd_bits, cmd_histo, w);
                    emitLiterals(all[next_emit..][0..insert], lit_depth, lit_bits, w);
                }
            }
            next_emit = ip_end;
        }
        // next_block
        if (input_size > 0) {
            metablock_start = input;
            block_size = @min(input_size, first_block_size);
            total_block_size = block_size;
            mlen_storage_ix = w.pos + 3;
            {
                var t = w_local;
                storeMetaBlockHeader(block_size, false, &t);
                w_local = t;
            }
            w.writeBits(13, 0);
            {
                var t = w_local;
                literal_ratio = buildAndStoreLiteralPrefixCode(s, all[input..][0..block_size], &t);
                w_local = t;
            }
            {
                var t = w_local;
                buildAndStoreCommandPrefixCode(s, &t);
                w_local = t;
            }
            continue :outer;
        }
        break;
    }
    if (!is_last) {
        s.cmd_code[0] = 0;
        var cw: BitWriter = .{ .buf = &s.cmd_code };
        buildAndStoreCommandPrefixCode(s, &cw);
        s.cmd_code_numbits = cw.pos;
    }
}

/// Compresses `input` as one or more complete meta-blocks. The table holds
/// a power of two with an odd exponent from 9 to 15 of zeroed entries.
pub fn compressFragmentFast(s: *Arena, input: []const u8, is_last: bool, table: []i32, w: *BitWriter) void {
    const initial_storage_ix = w.pos;
    const table_bits = log2FloorNonZero(table.len);
    if (input.len == 0) {
        w.writeBits(1, 1);
        w.writeBits(1, 1);
        w.pos = (w.pos + 7) & ~@as(usize, 7);
        return;
    }
    switch (table_bits) {
        inline 9, 11, 13, 15 => |b| compressFragmentFastImpl(s, input, is_last, table, b, w),
        else => unreachable,
    }
    if (w.pos - initial_storage_ix > 31 + (input.len << 3)) {
        emitUncompressedMetaBlock(input, initial_storage_ix, w);
    }
    if (is_last) {
        w.writeBits(1, 1);
        w.writeBits(1, 1);
        w.pos = (w.pos + 7) & ~@as(usize, 7);
    }
}
