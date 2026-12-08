//! Quality 1: each fragment is first turned into commands and literals,
//! which the second pass stores with Huffman codes built from their own
//! histograms (brotli 1.1.0, enc/compress_fragment_two_pass.c).

const std = @import("std");
const common = @import("common.zig");
const entropy = @import("entropy.zig");
const bit_stream = @import("bit_stream.zig");
const fragment = @import("fragment.zig");
const cost = @import("cost.zig");

const BitWriter = common.BitWriter;
const log2FloorNonZero = common.log2FloorNonZero;

pub const block_size_limit = 1 << 17;
const max_distance: usize = common.maxBackwardLimit(18);
const hash_mul32: u64 = 0x1E35A7BD;

pub const Arena = struct {
    lit_histo: [256]u32 = @splat(0),
    lit_depth: [256]u8 = @splat(0),
    lit_bits: [256]u16 = @splat(0),
    cmd_histo: [128]u32 = @splat(0),
    cmd_depth: [128]u8 = @splat(0),
    cmd_bits: [128]u16 = @splat(0),
    tmp_tree: [2 * common.num_literal_symbols + 1]entropy.HuffmanTree = undefined,
    tmp_depth: [common.num_command_symbols]u8 = @splat(0),
    tmp_bits: [64]u16 = @splat(0),
};

inline fn hash(p: [*]const u8, shift: u6, comptime length: u6) u32 {
    const h = (common.load64(p) << ((8 - length) * 8)) *% hash_mul32;
    return @truncate(h >> shift);
}

inline fn hashBytesAtOffset(v: u64, comptime offset: u6, shift: u6, comptime length: u6) u32 {
    const h = ((v >> (8 * offset)) << ((8 - length) * 8)) *% hash_mul32;
    return @truncate(h >> shift);
}

inline fn isMatch(p1: [*]const u8, p2: [*]const u8, comptime length: usize) bool {
    if (common.load32(p1) == common.load32(p2)) {
        if (length == 4) return true;
        return p1[4] == p2[4] and p1[5] == p2[5];
    }
    return false;
}

fn buildAndStoreCommandPrefixCode(s: *Arena, w: *BitWriter) void {
    const depth = &s.cmd_depth;
    const bits = &s.cmd_bits;
    const tmp_depth = &s.tmp_depth;
    const tmp_bits = &s.tmp_bits;
    @memset(tmp_depth, 0);
    entropy.createHuffmanTree(s.cmd_histo[0..64], 15, &s.tmp_tree, depth[0..64]);
    entropy.createHuffmanTree(s.cmd_histo[64..128], 14, &s.tmp_tree, depth[64..128]);
    @memcpy(tmp_depth[0..24], depth[24..48]);
    @memcpy(tmp_depth[24..32], depth[0..8]);
    @memcpy(tmp_depth[32..40], depth[48..56]);
    @memcpy(tmp_depth[40..48], depth[8..16]);
    @memcpy(tmp_depth[48..56], depth[56..64]);
    @memcpy(tmp_depth[56..64], depth[16..24]);
    entropy.convertBitDepthsToSymbols(tmp_depth[0..64], tmp_bits);
    @memcpy(bits[0..8], tmp_bits[24..32]);
    @memcpy(bits[8..16], tmp_bits[40..48]);
    @memcpy(bits[16..24], tmp_bits[56..64]);
    @memcpy(bits[24..48], tmp_bits[0..24]);
    @memcpy(bits[48..56], tmp_bits[32..40]);
    @memcpy(bits[56..64], tmp_bits[48..56]);
    entropy.convertBitDepthsToSymbols(depth[64..128], bits[64..128]);
    @memset(tmp_depth[0..64], 0);
    @memcpy(tmp_depth[0..8], depth[24..32]);
    @memcpy(tmp_depth[64..72], depth[32..40]);
    @memcpy(tmp_depth[128..136], depth[40..48]);
    @memcpy(tmp_depth[192..200], depth[48..56]);
    @memcpy(tmp_depth[384..392], depth[56..64]);
    for (0..8) |i| {
        tmp_depth[128 + 8 * i] = depth[i];
        tmp_depth[256 + 8 * i] = depth[8 + i];
        tmp_depth[448 + 8 * i] = depth[16 + i];
    }
    bit_stream.storeHuffmanTree(tmp_depth, &s.tmp_tree, w);
    bit_stream.storeHuffmanTree(depth[64..128], &s.tmp_tree, w);
}

const Out = struct {
    commands: []u32,
    num_commands: usize = 0,
    literals: []u8,
    num_literals: usize = 0,

    inline fn cmd(o: *Out, v: u32) void {
        o.commands[o.num_commands] = v;
        o.num_commands += 1;
    }

    inline fn lits(o: *Out, src: []const u8) void {
        @memcpy(o.literals[o.num_literals..][0..src.len], src);
        o.num_literals += src.len;
    }
};

inline fn emitInsertLen(insertlen: u32, o: *Out) void {
    if (insertlen < 6) {
        o.cmd(insertlen);
    } else if (insertlen < 130) {
        const tail = insertlen - 2;
        const nbits = log2FloorNonZero(tail) - 1;
        const prefix = tail >> @intCast(nbits);
        const inscode = (nbits << 1) + prefix + 2;
        const extra = tail - (prefix << @intCast(nbits));
        o.cmd(inscode | (extra << 8));
    } else if (insertlen < 2114) {
        const tail = insertlen - 66;
        const nbits = log2FloorNonZero(tail);
        const code = nbits + 10;
        const extra = tail - (@as(u32, 1) << @intCast(nbits));
        o.cmd(code | (extra << 8));
    } else if (insertlen < 6210) {
        o.cmd(21 | ((insertlen - 2114) << 8));
    } else if (insertlen < 22594) {
        o.cmd(22 | ((insertlen - 6210) << 8));
    } else {
        o.cmd(23 | ((insertlen - 22594) << 8));
    }
}

inline fn emitCopyLen(copylen: usize, o: *Out) void {
    if (copylen < 10) {
        o.cmd(@intCast(copylen + 38));
    } else if (copylen < 134) {
        const tail = copylen - 6;
        const nbits = log2FloorNonZero(tail) - 1;
        const prefix = tail >> @intCast(nbits);
        const code = (nbits << 1) + prefix + 44;
        const extra = tail - (prefix << @intCast(nbits));
        o.cmd(@truncate(code | (extra << 8)));
    } else if (copylen < 2118) {
        const tail = copylen - 70;
        const nbits = log2FloorNonZero(tail);
        const code = nbits + 52;
        const extra = tail - (@as(usize, 1) << @intCast(nbits));
        o.cmd(@truncate(code | (extra << 8)));
    } else {
        o.cmd(@truncate(63 | ((copylen - 2118) << 8)));
    }
}

inline fn emitCopyLenLastDistance(copylen: usize, o: *Out) void {
    if (copylen < 12) {
        o.cmd(@intCast(copylen + 20));
    } else if (copylen < 72) {
        const tail = copylen - 8;
        const nbits = log2FloorNonZero(tail) - 1;
        const prefix = tail >> @intCast(nbits);
        const code = (nbits << 1) + prefix + 28;
        const extra = tail - (prefix << @intCast(nbits));
        o.cmd(@truncate(code | (extra << 8)));
    } else if (copylen < 136) {
        const tail = copylen - 8;
        const code = (tail >> 5) + 54;
        const extra = tail & 31;
        o.cmd(@truncate(code | (extra << 8)));
        o.cmd(64);
    } else if (copylen < 2120) {
        const tail = copylen - 72;
        const nbits = log2FloorNonZero(tail);
        const code = nbits + 52;
        const extra = tail - (@as(usize, 1) << @intCast(nbits));
        o.cmd(@truncate(code | (extra << 8)));
        o.cmd(64);
    } else {
        o.cmd(@truncate(63 | ((copylen - 2120) << 8)));
        o.cmd(64);
    }
}

inline fn emitDistance(distance: u32, o: *Out) void {
    const d = distance + 3;
    const nbits = log2FloorNonZero(d) - 1;
    const prefix = (d >> @intCast(nbits)) & 1;
    const offset = (2 + prefix) << @intCast(nbits);
    const distcode = 2 * (nbits - 1) + prefix + 80;
    const extra = d - offset;
    o.cmd(distcode | (extra << 8));
}

/// Puts positions of the last copy into the table. After a copy that
/// follows literals, the reference hashes the bytes at offset 0 a second
/// time where the copy loop hashes offset 2, which `third` reproduces.
inline fn updateTable(table: []i32, data: [*]const u8, ip: usize, shift: u6, comptime min_match: u6, comptime third: u6) u32 {
    var cur_hash: u32 = undefined;
    if (min_match == 4) {
        const input_bytes = common.load64(data + ip - 3);
        cur_hash = hashBytesAtOffset(input_bytes, 3, shift, min_match);
        table[hashBytesAtOffset(input_bytes, 0, shift, min_match)] = @intCast(ip - 3);
        table[hashBytesAtOffset(input_bytes, 1, shift, min_match)] = @intCast(ip - 2);
        table[hashBytesAtOffset(input_bytes, third, shift, min_match)] = @intCast(ip - 1);
    } else {
        var input_bytes = common.load64(data + ip - 5);
        table[hashBytesAtOffset(input_bytes, 0, shift, min_match)] = @intCast(ip - 5);
        table[hashBytesAtOffset(input_bytes, 1, shift, min_match)] = @intCast(ip - 4);
        table[hashBytesAtOffset(input_bytes, 2, shift, min_match)] = @intCast(ip - 3);
        input_bytes = common.load64(data + ip - 2);
        cur_hash = hashBytesAtOffset(input_bytes, 2, shift, min_match);
        table[hashBytesAtOffset(input_bytes, 0, shift, min_match)] = @intCast(ip - 2);
        table[hashBytesAtOffset(input_bytes, 1, shift, min_match)] = @intCast(ip - 1);
    }
    return cur_hash;
}

/// Finds the commands of the block at `input` of `all`, whose positions
/// count from the start of `all`.
fn createCommands(all: []const u8, input: usize, block_size: usize, input_size: usize, table: []i32, comptime table_bits: u6, comptime min_match: u6, o: *Out) void {
    const data = all.ptr;
    var ip = input;
    const shift: u6 = @intCast(64 - @as(u32, table_bits));
    const ip_end = input + block_size;
    var next_emit = input;
    var last_distance: isize = -1;
    const input_margin_bytes = common.window_gap;
    if (block_size >= input_margin_bytes) {
        const len_limit = @min(block_size - min_match, input_size - input_margin_bytes);
        const ip_limit = input + len_limit;
        ip += 1;
        var next_hash = hash(data + ip, shift, min_match);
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
                    next_hash = hash(data + next_ip, shift, min_match);
                    candidate = @intCast(@as(isize, @intCast(ip)) - last_distance);
                    if (isMatch(data + ip, data + candidate, min_match)) {
                        if (candidate < ip) {
                            table[h] = @intCast(ip);
                            break;
                        }
                    }
                    candidate = @intCast(table[h]);
                    table[h] = @intCast(ip);
                    if (isMatch(data + ip, data + candidate, min_match)) break;
                }
                if (ip - candidate > max_distance) continue :trawl;
                break;
            }
            {
                const base = ip;
                const matched = min_match + common.findMatchLengthWithLimit(data + candidate + min_match, data + ip + min_match, ip_end - ip - min_match);
                const distance: isize = @intCast(base - candidate);
                const insert = base - next_emit;
                ip += matched;
                emitInsertLen(@intCast(insert), o);
                o.lits(all[next_emit..][0..insert]);
                if (distance == last_distance) {
                    o.cmd(64);
                } else {
                    emitDistance(@intCast(distance), o);
                    last_distance = distance;
                }
                emitCopyLenLastDistance(matched, o);
                next_emit = ip;
                if (ip >= ip_limit) break :search;
                const cur_hash = updateTable(table, data, ip, shift, min_match, 0);
                candidate = @intCast(table[cur_hash]);
                table[cur_hash] = @intCast(ip);
            }
            while (ip - candidate <= max_distance and isMatch(data + ip, data + candidate, min_match)) {
                const base = ip;
                const matched = min_match + common.findMatchLengthWithLimit(data + candidate + min_match, data + ip + min_match, ip_end - ip - min_match);
                ip += matched;
                last_distance = @intCast(base - candidate);
                emitCopyLen(matched, o);
                emitDistance(@intCast(last_distance), o);
                next_emit = ip;
                if (ip >= ip_limit) break :search;
                const cur_hash = updateTable(table, data, ip, shift, min_match, 2);
                candidate = @intCast(table[cur_hash]);
                table[cur_hash] = @intCast(ip);
            }
            ip += 1;
            next_hash = hash(data + ip, shift, min_match);
        }
    }
    if (next_emit < ip_end) {
        const insert: u32 = @intCast(ip_end - next_emit);
        emitInsertLen(insert, o);
        o.lits(all[next_emit..][0..insert]);
    }
}

const num_extra_bits = [128]u32{
    0,  0,  0,  0,  0,  0,  1,  1,  2,  2,  3,  3,  4,  4,  5,  5,
    6,  7,  8,  9,  10, 12, 14, 24, 0,  0,  0,  0,  0,  0,  0,  0,
    1,  1,  2,  2,  3,  3,  4,  4,  0,  0,  0,  0,  0,  0,  0,  0,
    1,  1,  2,  2,  3,  3,  4,  4,  5,  5,  6,  7,  8,  9,  10, 24,
    0,  0,  0,  0,  0,  0,  0,  0,  0,  0,  0,  0,  0,  0,  0,  0,
    1,  1,  2,  2,  3,  3,  4,  4,  5,  5,  6,  6,  7,  7,  8,  8,
    9,  9,  10, 10, 11, 11, 12, 12, 13, 13, 14, 14, 15, 15, 16, 16,
    17, 17, 18, 18, 19, 19, 20, 20, 21, 21, 22, 22, 23, 23, 24, 24,
};

fn storeCommands(s: *Arena, literals: []const u8, commands: []const u32, w: *BitWriter) void {
    @memset(&s.lit_histo, 0);
    @memset(&s.cmd_depth, 0);
    @memset(&s.cmd_bits, 0);
    @memset(&s.cmd_histo, 0);
    for (literals) |l| s.lit_histo[l] += 1;
    bit_stream.buildAndStoreHuffmanTreeFast(&s.tmp_tree, &s.lit_histo, literals.len, 8, &s.lit_depth, &s.lit_bits, w);
    for (commands) |c| s.cmd_histo[c & 0xFF] += 1;
    s.cmd_histo[1] += 1;
    s.cmd_histo[2] += 1;
    s.cmd_histo[64] += 1;
    s.cmd_histo[84] += 1;
    buildAndStoreCommandPrefixCode(s, w);
    var lit: usize = 0;
    for (commands) |c| {
        const code = c & 0xFF;
        const extra = c >> 8;
        w.writeBits(s.cmd_depth[code], s.cmd_bits[code]);
        w.writeBits(num_extra_bits[code], extra);
        if (code < 24) {
            const insert = common.ins_base[code] + extra;
            for (literals[lit..][0..insert]) |l| w.writeBits(s.lit_depth[l], s.lit_bits[l]);
            lit += insert;
        }
    }
}

fn shouldCompress(s: *Arena, input: []const u8, num_literals: usize) bool {
    const corpus_size: f64 = @floatFromInt(input.len);
    if (@as(f64, @floatFromInt(num_literals)) < 0.98 * corpus_size) return true;
    const max_total_bit_cost = corpus_size * 8 * 0.98 / 43;
    @memset(&s.lit_histo, 0);
    var i: usize = 0;
    while (i < input.len) : (i += 43) s.lit_histo[input[i]] += 1;
    return cost.bitsEntropy(&s.lit_histo) < max_total_bit_cost;
}

fn emitUncompressedMetaBlock(input: []const u8, w: *BitWriter) void {
    fragment.storeMetaBlockHeader(input.len, true, w);
    w.pos = (w.pos + 7) & ~@as(usize, 7);
    @memcpy(w.buf[w.pos >> 3 ..][0..input.len], input);
    w.pos += input.len << 3;
    w.buf[w.pos >> 3] = 0;
}

fn impl(s: *Arena, all: []const u8, command_buf: []u32, literal_buf: []u8, table: []i32, comptime table_bits: u6, w: *BitWriter) void {
    const min_match: u6 = if (table_bits <= 15) 4 else 6;
    var input: usize = 0;
    var input_size = all.len;
    while (input_size > 0) {
        const block_size: usize = @min(input_size, block_size_limit);
        var o: Out = .{ .commands = command_buf, .literals = literal_buf };
        createCommands(all, input, block_size, input_size, table, table_bits, min_match, &o);
        const block = all[input..][0..block_size];
        if (shouldCompress(s, block, o.num_literals)) {
            fragment.storeMetaBlockHeader(block_size, false, w);
            w.writeBits(13, 0);
            storeCommands(s, literal_buf[0..o.num_literals], command_buf[0..o.num_commands], w);
        } else {
            emitUncompressedMetaBlock(block, w);
        }
        input += block_size;
        input_size -= block_size;
    }
}

/// Compresses `input` as one or more complete meta-blocks. The table holds
/// a power of two from 2^8 to 2^17 of zeroed entries.
pub fn compressFragmentTwoPass(s: *Arena, input: []const u8, is_last: bool, command_buf: []u32, literal_buf: []u8, table: []i32, w: *BitWriter) void {
    const initial_storage_ix = w.pos;
    const table_bits = log2FloorNonZero(table.len);
    switch (table_bits) {
        inline 8...17 => |b| impl(s, input, command_buf, literal_buf, table, b, w),
        else => unreachable,
    }
    if (w.pos - initial_storage_ix > 31 + (input.len << 3)) {
        fragment.rewindBitPosition(initial_storage_ix, w);
        emitUncompressedMetaBlock(input, w);
    }
    if (is_last) {
        w.writeBits(1, 1);
        w.writeBits(1, 1);
        w.pos = (w.pos + 7) & ~@as(usize, 7);
    }
}
