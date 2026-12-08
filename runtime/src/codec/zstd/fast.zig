//! The fast match finder, used by the negative levels and the first
//! levels (Zstandard 1.5.7, `zstd_fast.c`, the variant without a
//! dictionary).

const std = @import("std");
const match = @import("match.zig");
const sequences = @import("sequences.zig");

const MatchState = match.MatchState;
const SeqStore = sequences.SeqStore;
const read32 = match.read32;
const hashPtr = match.hashPtr;

const repcode1_to_offbase = 1;

/// `ZSTD_fillHashTableForCCtx` with the fast fill: every third position
/// from `next_to_update` up to `end`.
pub fn fillHashTable(ms: *MatchState, end_idx: usize) void {
    const h_bits = ms.cp.hash_log;
    const mls = ms.cp.min_match;
    const base = ms.base;
    const iend = end_idx - match.hash_read_size;
    const step = 3;
    var ip: usize = ms.next_to_update;
    while (ip + step < iend + 2) : (ip += step) {
        ms.hash_table[hashPtr(base + ip, h_bits, mls)] = @intCast(ip);
    }
}

/// `ZSTD_compressBlock_fast`. Returns the number of literals left after
/// the last sequence.
pub fn compressBlock(ms: *MatchState, ss: *SeqStore, rep: *[3]u32, istart: usize, src_size: usize) usize {
    return switch (ms.cp.min_match) {
        5 => compressBlockGeneric(ms, ss, rep, istart, src_size, 5),
        6 => compressBlockGeneric(ms, ss, rep, istart, src_size, 6),
        7 => compressBlockGeneric(ms, ss, rep, istart, src_size, 7),
        else => compressBlockGeneric(ms, ss, rep, istart, src_size, 4),
    };
}

inline fn match4Found(base: [*]const u8, current: usize, match_idx: u32, low_limit: u32) bool {
    return match_idx >= low_limit and read32(base + current) == read32(base + match_idx);
}

fn compressBlockGeneric(ms: *MatchState, ss: *SeqStore, rep: *[3]u32, istart: usize, src_size: usize, comptime mls: u32) usize {
    const hash_table = ms.hash_table;
    const hlog = ms.cp.hash_log;
    const step_size: usize = ms.cp.target_length + @intFromBool(ms.cp.target_length == 0) + 1;
    const base = ms.base;
    const end_index: u32 = @intCast(istart + src_size);
    const prefix_start_index = ms.lowestPrefixIndex(end_index);
    const prefix_start: usize = prefix_start_index;
    const iend = istart + src_size;
    const ilimit = iend - match.hash_read_size;
    var anchor = istart;
    var ip0 = istart;
    var ip1: usize = undefined;
    var ip2: usize = undefined;
    var ip3: usize = undefined;
    var current0: u32 = undefined;
    var rep_offset1 = rep[0];
    var rep_offset2 = rep[1];
    var offset_saved1: u32 = 0;
    var offset_saved2: u32 = 0;
    var hash0: usize = undefined;
    var hash1: usize = undefined;
    var match_idx: u32 = undefined;
    var offcode: u32 = undefined;
    var match0: usize = undefined;
    var m_length: usize = undefined;
    var step: usize = undefined;
    var next_step: usize = undefined;
    const k_step_incr: usize = 1 << (match.search_strength - 1);

    ip0 += @intFromBool(ip0 == prefix_start);
    {
        const curr: u32 = @intCast(ip0);
        const window_low = ms.lowestPrefixIndex(curr);
        const max_rep = curr - window_low;
        if (rep_offset2 > max_rep) {
            offset_saved2 = rep_offset2;
            rep_offset2 = 0;
        }
        if (rep_offset1 > max_rep) {
            offset_saved1 = rep_offset1;
            rep_offset1 = 0;
        }
    }

    start: while (true) {
        step = step_size;
        next_step = ip0 + k_step_incr;
        ip1 = ip0 + 1;
        ip2 = ip0 + step;
        ip3 = ip2 + 1;
        if (ip3 >= ilimit) break :start;
        hash0 = hashPtr(base + ip0, hlog, mls);
        hash1 = hashPtr(base + ip1, hlog, mls);
        match_idx = hash_table[hash0];

        // Each pass of this loop either finds a match, which falls through
        // to the `found` block below with `kind` set, or advances.
        const Kind = enum { none, repeat, offset };
        var kind: Kind = .none;
        search: while (true) {
            const rval = read32(base + ip2 - rep_offset1);
            current0 = @intCast(ip0);
            hash_table[hash0] = current0;
            if (read32(base + ip2) == rval and rep_offset1 > 0) {
                ip0 = ip2;
                match0 = ip0 - rep_offset1;
                m_length = @intFromBool(base[ip0 - 1] == base[match0 - 1]);
                ip0 -= m_length;
                match0 -= m_length;
                offcode = repcode1_to_offbase;
                m_length += 4;
                hash_table[hash1] = @intCast(ip1);
                kind = .repeat;
                break :search;
            }
            if (match4Found(base, ip0, match_idx, prefix_start_index)) {
                hash_table[hash1] = @intCast(ip1);
                kind = .offset;
                break :search;
            }
            match_idx = hash_table[hash1];
            hash0 = hash1;
            hash1 = hashPtr(base + ip2, hlog, mls);
            ip0 = ip1;
            ip1 = ip2;
            ip2 = ip3;
            current0 = @intCast(ip0);
            hash_table[hash0] = current0;
            if (match4Found(base, ip0, match_idx, prefix_start_index)) {
                if (step <= 4) hash_table[hash1] = @intCast(ip1);
                kind = .offset;
                break :search;
            }
            match_idx = hash_table[hash1];
            hash0 = hash1;
            hash1 = hashPtr(base + ip2, hlog, mls);
            ip0 = ip1;
            ip1 = ip2;
            ip2 = ip0 + step;
            ip3 = ip1 + step;
            if (ip2 >= next_step) {
                step += 1;
                next_step += k_step_incr;
            }
            if (ip3 >= ilimit) break :search;
        }
        if (kind == .none) break :start;

        if (kind == .offset) {
            match0 = match_idx;
            rep_offset2 = rep_offset1;
            rep_offset1 = @intCast(ip0 - match0);
            offcode = sequences.offsetToOffBase(rep_offset1);
            m_length = 4;
            while (ip0 > anchor and match0 > prefix_start and base[ip0 - 1] == base[match0 - 1]) {
                ip0 -= 1;
                match0 -= 1;
                m_length += 1;
            }
        }

        m_length += match.count(base, ip0 + m_length, match0 + m_length, iend);
        ss.storeSeq(base[anchor..ip0], offcode, m_length);
        ip0 += m_length;
        anchor = ip0;
        if (ip0 <= ilimit) {
            hash_table[hashPtr(base + current0 + 2, hlog, mls)] = current0 + 2;
            hash_table[hashPtr(base + ip0 - 2, hlog, mls)] = @intCast(ip0 - 2);
            if (rep_offset2 > 0) {
                while (ip0 <= ilimit and read32(base + ip0) == read32(base + ip0 - rep_offset2)) {
                    const r_length = match.count(base, ip0 + 4, ip0 + 4 - rep_offset2, iend) + 4;
                    std.mem.swap(u32, &rep_offset1, &rep_offset2);
                    hash_table[hashPtr(base + ip0, hlog, mls)] = @intCast(ip0);
                    ip0 += r_length;
                    ss.storeSeq(base[anchor..anchor], repcode1_to_offbase, r_length);
                    anchor = ip0;
                }
            }
        }
    }

    offset_saved2 = if (offset_saved1 != 0 and rep_offset1 != 0) offset_saved1 else offset_saved2;
    rep[0] = if (rep_offset1 != 0) rep_offset1 else offset_saved1;
    rep[1] = if (rep_offset2 != 0) rep_offset2 else offset_saved2;
    return iend - anchor;
}
