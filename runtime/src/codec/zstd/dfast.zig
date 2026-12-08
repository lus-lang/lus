//! The double fast match finder, which looks up a long hash of 8 bytes
//! before a short one (Zstandard 1.5.7, `zstd_double_fast.c`, the variant
//! without a dictionary).

const std = @import("std");
const match = @import("match.zig");
const sequences = @import("sequences.zig");

const MatchState = match.MatchState;
const SeqStore = sequences.SeqStore;
const read32 = match.read32;
const read64 = match.read64;
const hashPtr = match.hashPtr;

const repcode1_to_offbase = 1;

/// `ZSTD_fillDoubleHashTableForCCtx` with the fast fill: every third
/// position from `next_to_update` up to `end` goes into both tables.
pub fn fillDoubleHashTable(ms: *MatchState, end_idx: usize) void {
    const h_bits_l = ms.cp.hash_log;
    const h_bits_s = ms.cp.chain_log;
    const mls = ms.cp.min_match;
    const base = ms.base;
    const step = 3;
    var ip: usize = ms.next_to_update;
    while (ip + step - 1 + match.hash_read_size <= end_idx) : (ip += step) {
        ms.chain_table[hashPtr(base + ip, h_bits_s, mls)] = @intCast(ip);
        ms.hash_table[hashPtr(base + ip, h_bits_l, 8)] = @intCast(ip);
    }
}

pub fn compressBlock(ms: *MatchState, ss: *SeqStore, rep: *[3]u32, istart: usize, src_size: usize) usize {
    return switch (ms.cp.min_match) {
        5 => compressBlockGeneric(ms, ss, rep, istart, src_size, 5),
        6 => compressBlockGeneric(ms, ss, rep, istart, src_size, 6),
        7 => compressBlockGeneric(ms, ss, rep, istart, src_size, 7),
        else => compressBlockGeneric(ms, ss, rep, istart, src_size, 4),
    };
}

fn compressBlockGeneric(ms: *MatchState, ss: *SeqStore, rep: *[3]u32, istart: usize, src_size: usize, comptime mls: u32) usize {
    const hash_long = ms.hash_table;
    const h_bits_l = ms.cp.hash_log;
    const hash_small = ms.chain_table;
    const h_bits_s = ms.cp.chain_log;
    const base = ms.base;
    var anchor = istart;
    const end_index: u32 = @intCast(istart + src_size);
    const prefix_lowest_index = ms.lowestPrefixIndex(end_index);
    const prefix_lowest: usize = prefix_lowest_index;
    const iend = istart + src_size;
    const ilimit = iend - match.hash_read_size;
    var offset_1 = rep[0];
    var offset_2 = rep[1];
    var offset_saved1: u32 = 0;
    var offset_saved2: u32 = 0;
    const k_step_incr: usize = 1 << match.search_strength;
    var ip = istart;

    ip += @intFromBool(ip == prefix_lowest);
    {
        const current: u32 = @intCast(ip);
        const window_low = ms.lowestPrefixIndex(current);
        const max_rep = current - window_low;
        if (offset_2 > max_rep) {
            offset_saved2 = offset_2;
            offset_2 = 0;
        }
        if (offset_1 > max_rep) {
            offset_saved1 = offset_1;
            offset_1 = 0;
        }
    }

    outer: while (true) {
        var step: usize = 1;
        var next_step = ip + k_step_incr;
        var ip1 = ip + step;
        if (ip1 > ilimit) break :outer;
        var hl0 = hashPtr(base + ip, h_bits_l, 8);
        var idxl0 = hash_long[hl0];
        var hl1: usize = undefined;
        var idxl1: u32 = undefined;
        var curr: u32 = undefined;
        var m_length: usize = undefined;
        var offset: u32 = undefined;

        const Found = enum { none, repeat, long, short };
        var found: Found = .none;
        var matchs0: usize = undefined;
        search: while (true) {
            const hs0 = hashPtr(base + ip, h_bits_s, mls);
            const idxs0 = hash_small[hs0];
            curr = @intCast(ip);
            matchs0 = idxs0;
            hash_long[hl0] = curr;
            hash_small[hs0] = curr;
            if (offset_1 > 0 and read32(base + ip + 1 - offset_1) == read32(base + ip + 1)) {
                m_length = match.count(base, ip + 1 + 4, ip + 1 + 4 - offset_1, iend) + 4;
                ip += 1;
                ss.storeSeq(base[anchor..ip], repcode1_to_offbase, m_length);
                found = .repeat;
                break :search;
            }
            hl1 = hashPtr(base + ip1, h_bits_l, 8);
            if (idxl0 >= prefix_lowest_index and read64(base + idxl0) == read64(base + ip)) {
                var matchl0: usize = idxl0;
                m_length = match.count(base, ip + 8, matchl0 + 8, iend) + 8;
                offset = @intCast(ip - matchl0);
                while (ip > anchor and matchl0 > prefix_lowest and base[ip - 1] == base[matchl0 - 1]) {
                    ip -= 1;
                    matchl0 -= 1;
                    m_length += 1;
                }
                found = .long;
                break :search;
            }
            idxl1 = hash_long[hl1];
            if (idxs0 >= prefix_lowest_index and read32(base + idxs0) == read32(base + ip)) {
                found = .short;
                break :search;
            }
            if (ip1 >= next_step) {
                step += 1;
                next_step += k_step_incr;
            }
            ip = ip1;
            ip1 += step;
            hl0 = hl1;
            idxl0 = idxl1;
            if (ip1 > ilimit) break :search;
        }
        if (found == .none) break :outer;

        if (found == .short) {
            m_length = match.count(base, ip + 4, matchs0 + 4, iend) + 4;
            offset = @intCast(ip - matchs0);
            if (idxl1 > prefix_lowest_index and read64(base + idxl1) == read64(base + ip1)) {
                const l1len = match.count(base, ip1 + 8, idxl1 + 8, iend) + 8;
                if (l1len > m_length) {
                    ip = ip1;
                    m_length = l1len;
                    offset = @intCast(ip - idxl1);
                    matchs0 = idxl1;
                }
            }
            while (ip > anchor and matchs0 > prefix_lowest and base[ip - 1] == base[matchs0 - 1]) {
                ip -= 1;
                matchs0 -= 1;
                m_length += 1;
            }
        }
        if (found != .repeat) {
            offset_2 = offset_1;
            offset_1 = offset;
            if (step < 4) hash_long[hl1] = @intCast(ip1);
            ss.storeSeq(base[anchor..ip], sequences.offsetToOffBase(offset), m_length);
        }

        ip += m_length;
        anchor = ip;
        if (ip <= ilimit) {
            const index_to_insert = curr + 2;
            hash_long[hashPtr(base + index_to_insert, h_bits_l, 8)] = index_to_insert;
            hash_long[hashPtr(base + ip - 2, h_bits_l, 8)] = @intCast(ip - 2);
            hash_small[hashPtr(base + index_to_insert, h_bits_s, mls)] = index_to_insert;
            hash_small[hashPtr(base + ip - 1, h_bits_s, mls)] = @intCast(ip - 1);
            while (ip <= ilimit and offset_2 > 0 and read32(base + ip) == read32(base + ip - offset_2)) {
                const r_length = match.count(base, ip + 4, ip + 4 - offset_2, iend) + 4;
                std.mem.swap(u32, &offset_1, &offset_2);
                hash_small[hashPtr(base + ip, h_bits_s, mls)] = @intCast(ip);
                hash_long[hashPtr(base + ip, h_bits_l, 8)] = @intCast(ip);
                ss.storeSeq(base[anchor..anchor], repcode1_to_offbase, r_length);
                ip += r_length;
                anchor = ip;
            }
        }
    }

    offset_saved2 = if (offset_saved1 != 0 and offset_1 != 0) offset_saved1 else offset_saved2;
    rep[0] = if (offset_1 != 0) offset_1 else offset_saved1;
    rep[1] = if (offset_2 != 0) offset_2 else offset_saved2;
    return iend - anchor;
}
