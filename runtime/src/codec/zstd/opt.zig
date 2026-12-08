//! The optimal parser behind btopt, btultra and btultra2, which prices
//! every path through the matches of a binary tree (Zstandard 1.5.7,
//! `zstd_opt.c`, the variant without a dictionary).

const std = @import("std");
const match = @import("match.zig");
const sequences = @import("sequences.zig");
const entropy = @import("entropy.zig");

const MatchState = match.MatchState;
const SeqStore = sequences.SeqStore;
const read32 = match.read32;
const hashPtr = match.hashPtr;

pub const opt_num = 1 << 12;
const opt_size = opt_num + 3;
const litfreq_add = 2;
const max_price: i32 = 1 << 30;
const predef_threshold = 8;
const bitcost_accuracy = 8;
const bitcost_multiplier: u32 = 1 << bitcost_accuracy;
const max_lit = 255;
const max_ll = sequences.max_ll;
const max_ml = sequences.max_ml;
const max_off = sequences.max_off;
const minmatch = sequences.minmatch;

pub const Match = struct { off: u32, len: u32 };

pub const Optimal = struct {
    price: i32 = 0,
    off: u32 = 0,
    mlen: u32 = 0,
    litlen: u32 = 0,
    rep: [3]u32 = .{ 0, 0, 0 },
};

const PriceType = enum { dynamic, predef };

/// The statistics and scratch tables of the parser. The statistics carry
/// over from one block to the next within a frame.
pub const OptState = struct {
    lit_freq: [max_lit + 1]u32 = @splat(0),
    lit_length_freq: [max_ll + 1]u32 = @splat(0),
    match_length_freq: [max_ml + 1]u32 = @splat(0),
    off_code_freq: [max_off + 1]u32 = @splat(0),
    match_table: [opt_size]Match = undefined,
    price_table: [opt_size]Optimal = undefined,
    lit_sum: u32 = 0,
    lit_length_sum: u32 = 0,
    match_length_sum: u32 = 0,
    off_code_sum: u32 = 0,
    lit_sum_base_price: u32 = 0,
    lit_length_sum_base_price: u32 = 0,
    match_length_sum_base_price: u32 = 0,
    off_code_sum_base_price: u32 = 0,
    price_type: PriceType = .dynamic,
};

inline fn highbit32(v: u32) u32 {
    return 31 - @as(u32, @clz(v));
}

inline fn bitWeight(stat: u32) u32 {
    return highbit32(stat + 1) * bitcost_multiplier;
}

inline fn fracWeight(raw_stat: u32) u32 {
    const stat = raw_stat + 1;
    const hb = highbit32(stat);
    const b_weight = hb * bitcost_multiplier;
    const f_weight = (stat << bitcost_accuracy) >> @intCast(hb);
    return b_weight + f_weight;
}

inline fn weight(stat: u32, comptime opt_level: u32) u32 {
    return if (opt_level != 0) fracWeight(stat) else bitWeight(stat);
}

fn setBasePrices(o: *OptState, comptime opt_level: u32) void {
    o.lit_sum_base_price = weight(o.lit_sum, opt_level);
    o.lit_length_sum_base_price = weight(o.lit_length_sum, opt_level);
    o.match_length_sum_base_price = weight(o.match_length_sum, opt_level);
    o.off_code_sum_base_price = weight(o.off_code_sum, opt_level);
}

fn sumU32(table: []const u32) u32 {
    var total: u32 = 0;
    for (table) |v| total +%= v;
    return total;
}

fn downscaleStats(table: []u32, shift: u32, base1: bool) u32 {
    var sum: u32 = 0;
    for (table) |*v| {
        const base: u32 = if (base1) 1 else @intFromBool(v.* > 0);
        const new_stat = base + (v.* >> @intCast(shift));
        sum +%= new_stat;
        v.* = new_stat;
    }
    return sum;
}

fn scaleStats(table: []u32, log_target: u32) u32 {
    const prevsum = sumU32(table);
    const factor = prevsum >> @intCast(log_target);
    if (factor <= 1) return prevsum;
    return downscaleStats(table, highbit32(factor), true);
}

fn rescaleFreqs(o: *OptState, src: []const u8, comptime opt_level: u32) void {
    o.price_type = .dynamic;
    if (o.lit_length_sum == 0) {
        if (src.len <= predef_threshold) o.price_type = .predef;
        // The first block of a frame without a dictionary starts from
        // the bytes of the block and fixed guesses for the codes.
        {
            var lit: u32 = max_lit;
            @memset(&o.lit_freq, 0);
            _ = entropy.histCount(&o.lit_freq, &lit, src);
            o.lit_sum = downscaleStats(&o.lit_freq, 8, false);
        }
        o.lit_length_freq = .{ 4, 2, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1 };
        o.lit_length_sum = sumU32(&o.lit_length_freq);
        o.match_length_freq = @splat(1);
        o.match_length_sum = max_ml + 1;
        o.off_code_freq = .{ 6, 2, 1, 1, 2, 3, 4, 4, 4, 3, 2, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1 };
        o.off_code_sum = sumU32(&o.off_code_freq);
    } else {
        o.lit_sum = scaleStats(&o.lit_freq, 12);
        o.lit_length_sum = scaleStats(&o.lit_length_freq, 11);
        o.match_length_sum = scaleStats(&o.match_length_freq, 11);
        o.off_code_sum = scaleStats(&o.off_code_freq, 11);
    }
    setBasePrices(o, opt_level);
}

inline fn rawLiteralsCost(o: *const OptState, lits: []const u8, comptime opt_level: u32) u32 {
    if (lits.len == 0) return 0;
    if (o.price_type == .predef) return @as(u32, @intCast(lits.len * 6)) * bitcost_multiplier;
    var price = o.lit_sum_base_price *% @as(u32, @intCast(lits.len));
    const lit_price_max = o.lit_sum_base_price -% bitcost_multiplier;
    for (lits) |b| {
        var lit_price = weight(o.lit_freq[b], opt_level);
        if (lit_price > lit_price_max) lit_price = lit_price_max;
        price -%= lit_price;
    }
    return price;
}

fn litLengthPrice(o: *const OptState, lit_length: u32, comptime opt_level: u32) u32 {
    if (o.price_type == .predef) return weight(lit_length, opt_level);
    if (lit_length == sequences.block_size_max)
        return bitcost_multiplier + litLengthPrice(o, sequences.block_size_max - 1, opt_level);
    const ll_code = sequences.llCode(lit_length);
    return @as(u32, sequences.ll_bits[ll_code]) * bitcost_multiplier + o.lit_length_sum_base_price -% weight(o.lit_length_freq[ll_code], opt_level);
}

inline fn matchPrice(o: *const OptState, off_base: u32, match_length: u32, comptime opt_level: u32) u32 {
    const off_code = highbit32(off_base);
    const ml_base = match_length - minmatch;
    if (o.price_type == .predef) return weight(ml_base, opt_level) + (16 + off_code) * bitcost_multiplier;
    var price = off_code * bitcost_multiplier + (o.off_code_sum_base_price -% weight(o.off_code_freq[off_code], opt_level));
    if (opt_level < 2 and off_code >= 20) price +%= (off_code - 19) * 2 * bitcost_multiplier;
    const ml_code = sequences.mlCode(ml_base);
    price +%= @as(u32, sequences.ml_bits[ml_code]) * bitcost_multiplier + (o.match_length_sum_base_price -% weight(o.match_length_freq[ml_code], opt_level));
    price +%= bitcost_multiplier / 5;
    return price;
}

fn updateStats(o: *OptState, lits: []const u8, off_base: u32, match_length: u32) void {
    for (lits) |b| o.lit_freq[b] +%= litfreq_add;
    o.lit_sum +%= @as(u32, @intCast(lits.len)) * litfreq_add;
    o.lit_length_freq[sequences.llCode(@intCast(lits.len))] += 1;
    o.lit_length_sum +%= 1;
    o.off_code_freq[highbit32(off_base)] += 1;
    o.off_code_sum +%= 1;
    o.match_length_freq[sequences.mlCode(match_length - minmatch)] += 1;
    o.match_length_sum +%= 1;
}

inline fn readMinMatch(p: [*]const u8, comptime length: u32) u32 {
    return if (length == 3) read32(p) << 8 else read32(p);
}

// ---------------------------------------------------------------------
// The binary tree

fn insertAndFindFirstIndexHash3(ms: *MatchState, next_to_update3: *u32, ip: usize) u32 {
    const hash_table3 = ms.hash_table3;
    const hash_log3 = ms.hash_log3;
    const base = ms.base;
    var idx = next_to_update3.*;
    const target: u32 = @intCast(ip);
    const h3 = match.hash3Ptr(base + ip, hash_log3);
    while (idx < target) : (idx += 1) hash_table3[match.hash3Ptr(base + idx, hash_log3)] = idx;
    next_to_update3.* = target;
    return hash_table3[h3];
}

fn insertBt1(ms: *MatchState, ip: usize, iend: usize, target: u32, comptime mls: u32) u32 {
    const hash_table = ms.hash_table;
    const h = hashPtr(ms.base + ip, ms.cp.hash_log, mls);
    const bt = ms.chain_table;
    const bt_log = ms.cp.chain_log - 1;
    const bt_mask: u32 = (@as(u32, 1) << @intCast(bt_log)) - 1;
    var match_index = hash_table[h];
    var common_smaller: usize = 0;
    var common_larger: usize = 0;
    const base = ms.base;
    const curr: u32 = @intCast(ip);
    const bt_low: u32 = if (bt_mask >= curr) 0 else curr - bt_mask;
    var dummy32: u32 = 0;
    var smaller_ptr: *u32 = &bt[2 * (curr & bt_mask)];
    var larger_ptr: *u32 = &bt[2 * (curr & bt_mask) + 1];
    const window_low = ms.lowestMatchIndex(target);
    var match_end_idx: u32 = curr + 8 + 1;
    var best_length: usize = 8;
    var nb_compares: u32 = @as(u32, 1) << @intCast(ms.cp.search_log);
    hash_table[h] = curr;
    while (nb_compares > 0 and match_index >= window_low) : (nb_compares -= 1) {
        const next_at = 2 * (match_index & bt_mask);
        var match_length = @min(common_smaller, common_larger);
        const m: usize = match_index;
        match_length += match.count(base, ip + match_length, m + match_length, iend);
        if (match_length > best_length) {
            best_length = match_length;
            if (match_length > match_end_idx - match_index) match_end_idx = match_index + @as(u32, @intCast(match_length));
        }
        if (ip + match_length == iend) break;
        if (base[m + match_length] < base[ip + match_length]) {
            smaller_ptr.* = match_index;
            common_smaller = match_length;
            if (match_index <= bt_low) {
                smaller_ptr = &dummy32;
                break;
            }
            smaller_ptr = &bt[next_at + 1];
            match_index = bt[next_at + 1];
        } else {
            larger_ptr.* = match_index;
            common_larger = match_length;
            if (match_index <= bt_low) {
                larger_ptr = &dummy32;
                break;
            }
            larger_ptr = &bt[next_at];
            match_index = bt[next_at];
        }
    }
    smaller_ptr.* = 0;
    larger_ptr.* = 0;
    var positions: u32 = 0;
    if (best_length > 384) positions = @min(192, @as(u32, @intCast(best_length - 384)));
    return @max(positions, match_end_idx - (curr + 8));
}

fn updateTree(ms: *MatchState, ip: usize, iend: usize, comptime mls: u32) void {
    const target: u32 = @intCast(ip);
    var idx = ms.next_to_update;
    while (idx < target) idx += insertBt1(ms, idx, iend, target, mls);
    ms.next_to_update = target;
}

fn insertBtAndGetAllMatches(matches: []Match, ms: *MatchState, next_to_update3: *u32, ip: usize, i_limit: usize, rep: *const [3]u32, ll0: u32, length_to_beat: u32, comptime mls: u32) u32 {
    const sufficient_len = @min(ms.cp.target_length, opt_num - 1);
    const base = ms.base;
    const curr: u32 = @intCast(ip);
    const min_match: u32 = if (mls == 3) 3 else 4;
    const hash_table = ms.hash_table;
    const h = hashPtr(base + ip, ms.cp.hash_log, mls);
    var match_index = hash_table[h];
    const bt = ms.chain_table;
    const bt_log = ms.cp.chain_log - 1;
    const bt_mask: u32 = (@as(u32, 1) << @intCast(bt_log)) - 1;
    var common_smaller: usize = 0;
    var common_larger: usize = 0;
    const dict_limit = ms.dict_limit;
    const bt_low: u32 = if (bt_mask >= curr) 0 else curr - bt_mask;
    const window_low = ms.lowestMatchIndex(curr);
    const match_low: u32 = if (window_low != 0) window_low else 1;
    var dummy32: u32 = 0;
    var smaller_ptr: *u32 = &bt[2 * (curr & bt_mask)];
    var larger_ptr: *u32 = &bt[2 * (curr & bt_mask) + 1];
    var match_end_idx: u32 = curr + 8 + 1;
    var mnum: u32 = 0;
    var nb_compares: u32 = @as(u32, 1) << @intCast(ms.cp.search_log);
    var best_length: usize = length_to_beat - 1;

    {
        const last_r = sequences.rep_num + ll0;
        var rep_code = ll0;
        while (rep_code < last_r) : (rep_code += 1) {
            const rep_offset = if (rep_code == sequences.rep_num) rep[0] -% 1 else rep[rep_code];
            const rep_index = curr -% rep_offset;
            var rep_len: u32 = 0;
            if (rep_offset -% 1 < curr - dict_limit) {
                if (rep_index >= window_low and readMinMatch(base + ip, min_match) == readMinMatch(base + ip - rep_offset, min_match)) {
                    rep_len = @intCast(match.count(base, ip + min_match, ip + min_match - rep_offset, i_limit) + min_match);
                }
            }
            if (rep_len > best_length) {
                best_length = rep_len;
                matches[mnum] = .{ .off = rep_code - ll0 + 1, .len = rep_len };
                mnum += 1;
                if (rep_len > sufficient_len or ip + rep_len == i_limit) return mnum;
            }
        }
    }

    if (mls == 3 and best_length < mls) {
        const match_index3 = insertAndFindFirstIndexHash3(ms, next_to_update3, ip);
        if (match_index3 >= match_low and curr - match_index3 < (1 << 18)) {
            const mlen = match.count(base, ip, match_index3, i_limit);
            if (mlen >= mls) {
                best_length = mlen;
                matches[0] = .{ .off = sequences.offsetToOffBase(curr - match_index3), .len = @intCast(mlen) };
                mnum = 1;
                if (mlen > sufficient_len or ip + mlen == i_limit) {
                    ms.next_to_update = curr + 1;
                    return 1;
                }
            }
        }
    }

    hash_table[h] = curr;
    while (nb_compares > 0 and match_index >= match_low) : (nb_compares -= 1) {
        const next_at = 2 * (match_index & bt_mask);
        var match_length = @min(common_smaller, common_larger);
        const m: usize = match_index;
        match_length += match.count(base, ip + match_length, m + match_length, i_limit);
        if (match_length > best_length) {
            if (match_length > match_end_idx - match_index) match_end_idx = match_index + @as(u32, @intCast(match_length));
            best_length = match_length;
            matches[mnum] = .{ .off = sequences.offsetToOffBase(curr - match_index), .len = @intCast(match_length) };
            mnum += 1;
            if (match_length > opt_num or ip + match_length == i_limit) break;
        }
        if (base[m + match_length] < base[ip + match_length]) {
            smaller_ptr.* = match_index;
            common_smaller = match_length;
            if (match_index <= bt_low) {
                smaller_ptr = &dummy32;
                break;
            }
            smaller_ptr = &bt[next_at + 1];
            match_index = bt[next_at + 1];
        } else {
            larger_ptr.* = match_index;
            common_larger = match_length;
            if (match_index <= bt_low) {
                larger_ptr = &dummy32;
                break;
            }
            larger_ptr = &bt[next_at];
            match_index = bt[next_at];
        }
    }
    smaller_ptr.* = 0;
    larger_ptr.* = 0;
    ms.next_to_update = match_end_idx - 8;
    return mnum;
}

inline fn btGetAllMatches(matches: []Match, ms: *MatchState, next_to_update3: *u32, ip: usize, i_high_limit: usize, rep: *const [3]u32, ll0: u32, length_to_beat: u32, comptime mls: u32) u32 {
    if (ip < ms.next_to_update) return 0;
    updateTree(ms, ip, i_high_limit, mls);
    return insertBtAndGetAllMatches(matches, ms, next_to_update3, ip, i_high_limit, rep, ll0, length_to_beat, mls);
}

// ---------------------------------------------------------------------
// Long distance matches offered to the parser

pub const RawSeq = match.RawSeq;
pub const RawSeqStore = match.RawSeqStore;

const OptLdm = struct {
    seq_store: RawSeqStore,
    start_pos_in_block: u32 = 0,
    end_pos_in_block: u32 = 0,
    offset: u32 = 0,
};

/// `ZSTD_optLdm_skipRawSeqStoreBytes`.
pub fn skipRawSeqStoreBytes(rs: *RawSeqStore, nb_bytes: usize) void {
    var curr_pos: u32 = @intCast(rs.pos_in_sequence + nb_bytes);
    while (curr_pos != 0 and rs.pos < rs.size) {
        const curr_seq = rs.seq[rs.pos];
        if (curr_pos >= curr_seq.lit_length + curr_seq.match_length) {
            curr_pos -= curr_seq.lit_length + curr_seq.match_length;
            rs.pos += 1;
        } else {
            rs.pos_in_sequence = curr_pos;
            break;
        }
    }
    if (curr_pos == 0 or rs.pos == rs.size) rs.pos_in_sequence = 0;
}

fn optLdmGetNextMatchAndUpdateSeqStore(o: *OptLdm, curr_pos_in_block: u32, block_bytes_remaining: u32) void {
    if (o.seq_store.size == 0 or o.seq_store.pos >= o.seq_store.size) {
        o.start_pos_in_block = std.math.maxInt(u32);
        o.end_pos_in_block = std.math.maxInt(u32);
        return;
    }
    const curr_seq = o.seq_store.seq[o.seq_store.pos];
    const curr_block_end_pos = curr_pos_in_block + block_bytes_remaining;
    const literals_bytes_remaining: u32 = if (o.seq_store.pos_in_sequence < curr_seq.lit_length) curr_seq.lit_length - @as(u32, @intCast(o.seq_store.pos_in_sequence)) else 0;
    const match_bytes_remaining: u32 = if (literals_bytes_remaining == 0) curr_seq.match_length - (@as(u32, @intCast(o.seq_store.pos_in_sequence)) - curr_seq.lit_length) else curr_seq.match_length;
    if (literals_bytes_remaining >= block_bytes_remaining) {
        o.start_pos_in_block = std.math.maxInt(u32);
        o.end_pos_in_block = std.math.maxInt(u32);
        skipRawSeqStoreBytes(&o.seq_store, block_bytes_remaining);
        return;
    }
    o.start_pos_in_block = curr_pos_in_block + literals_bytes_remaining;
    o.end_pos_in_block = o.start_pos_in_block + match_bytes_remaining;
    o.offset = curr_seq.offset;
    if (o.end_pos_in_block > curr_block_end_pos) {
        o.end_pos_in_block = curr_block_end_pos;
        skipRawSeqStoreBytes(&o.seq_store, curr_block_end_pos - curr_pos_in_block);
    } else {
        skipRawSeqStoreBytes(&o.seq_store, literals_bytes_remaining + match_bytes_remaining);
    }
}

fn optLdmMaybeAddMatch(matches: []Match, nb_matches: *u32, o: *const OptLdm, curr_pos_in_block: u32, min_match: u32) void {
    const pos_diff = curr_pos_in_block -% o.start_pos_in_block;
    const candidate_match_length = o.end_pos_in_block -% o.start_pos_in_block -% pos_diff;
    if (curr_pos_in_block < o.start_pos_in_block or curr_pos_in_block >= o.end_pos_in_block or candidate_match_length < min_match) return;
    if (nb_matches.* == 0 or (candidate_match_length > matches[nb_matches.* - 1].len and nb_matches.* < opt_num)) {
        const candidate_off_base = sequences.offsetToOffBase(o.offset);
        matches[nb_matches.*] = .{ .len = candidate_match_length, .off = candidate_off_base };
        nb_matches.* += 1;
    }
}

fn optLdmProcessMatchCandidate(o: *OptLdm, matches: []Match, nb_matches: *u32, curr_pos_in_block: u32, remaining_bytes: u32, min_match: u32) void {
    if (o.seq_store.size == 0 or o.seq_store.pos >= o.seq_store.size) return;
    if (curr_pos_in_block >= o.end_pos_in_block) {
        if (curr_pos_in_block > o.end_pos_in_block) {
            const pos_overshoot = curr_pos_in_block - o.end_pos_in_block;
            skipRawSeqStoreBytes(&o.seq_store, pos_overshoot);
        }
        optLdmGetNextMatchAndUpdateSeqStore(o, curr_pos_in_block, remaining_bytes);
    }
    optLdmMaybeAddMatch(matches, nb_matches, o, curr_pos_in_block, min_match);
}

// ---------------------------------------------------------------------
// The parser

fn compressBlockOptGeneric(ms: *MatchState, ss: *SeqStore, rep: *[3]u32, istart: usize, src_size: usize, comptime opt_level: u32, comptime mls: u32) usize {
    const o: *OptState = @ptrCast(@alignCast(ms.opt.?));
    var ip = istart;
    var anchor = istart;
    const iend = istart + src_size;
    const ilimit = iend - 8;
    const base = ms.base;
    const prefix_start: usize = ms.dict_limit;
    const sufficient_len: u32 = @min(ms.cp.target_length, opt_num - 1);
    const min_match: u32 = if (ms.cp.min_match == 3) 3 else 4;
    var next_to_update3 = ms.next_to_update;
    const opt = &o.price_table;
    const matches = &o.match_table;
    var last_stretch: Optimal = .{};
    var opt_ldm: OptLdm = .{ .seq_store = if (ms.ldm_seq_store) |s| s.* else .{} };
    optLdmGetNextMatchAndUpdateSeqStore(&opt_ldm, @intCast(ip - istart), @intCast(iend - ip));

    rescaleFreqs(o, base[istart..iend], opt_level);
    ip += @intFromBool(ip == prefix_start);

    const S = struct {
        inline fn litPrice(os: *const OptState, b: [*]const u8) i32 {
            return @bitCast(rawLiteralsCost(os, b[0..1], opt_level));
        }
        inline fn llPrice(os: *const OptState, l: u32) i32 {
            return @bitCast(litLengthPrice(os, l, opt_level));
        }
        inline fn llIncPrice(os: *const OptState, l: u32) i32 {
            return llPrice(os, l) -% llPrice(os, l - 1);
        }
    };

    while (ip < ilimit) {
        var cur: u32 = undefined;
        var last_pos: u32 = 0;
        shortest: {
            {
                const litlen: u32 = @intCast(ip - anchor);
                const ll0: u32 = @intFromBool(litlen == 0);
                var nb_matches = btGetAllMatches(matches, ms, &next_to_update3, ip, iend, rep, ll0, min_match, mls);
                optLdmProcessMatchCandidate(&opt_ldm, matches, &nb_matches, @intCast(ip - istart), @intCast(iend - ip), min_match);
                if (nb_matches == 0) {
                    ip += 1;
                    continue;
                }
                opt[0].mlen = 0;
                opt[0].litlen = litlen;
                opt[0].price = S.llPrice(o, litlen);
                opt[0].rep = rep.*;
                {
                    const longest_ml = matches[nb_matches - 1].len;
                    const max_off_base = matches[nb_matches - 1].off;
                    if (longest_ml > sufficient_len) {
                        last_stretch.litlen = 0;
                        last_stretch.mlen = longest_ml;
                        last_stretch.off = max_off_base;
                        cur = 0;
                        last_pos = longest_ml;
                        break :shortest;
                    }
                }
                var pos: u32 = 1;
                while (pos < min_match) : (pos += 1) {
                    opt[pos].price = max_price;
                    opt[pos].mlen = 0;
                    opt[pos].litlen = litlen + pos;
                }
                for (matches[0..nb_matches]) |mt| {
                    const off_base = mt.off;
                    const end = mt.len;
                    while (pos <= end) : (pos += 1) {
                        const mp: i32 = @bitCast(matchPrice(o, off_base, pos, opt_level));
                        const sequence_price = opt[0].price +% mp;
                        opt[pos].mlen = pos;
                        opt[pos].off = off_base;
                        opt[pos].litlen = 0;
                        opt[pos].price = sequence_price +% S.llPrice(o, 0);
                    }
                }
                last_pos = pos - 1;
                opt[pos].price = max_price;
            }

            cur = 1;
            while (cur <= last_pos) : (cur += 1) {
                const inr = ip + cur;
                {
                    const litlen = opt[cur - 1].litlen + 1;
                    const price = opt[cur - 1].price +% S.litPrice(o, base + ip + cur - 1) +% S.llIncPrice(o, litlen);
                    if (price <= opt[cur].price) {
                        const prev_match = opt[cur];
                        opt[cur] = opt[cur - 1];
                        opt[cur].litlen = litlen;
                        opt[cur].price = price;
                        if (opt_level >= 1 and prev_match.litlen == 0 and S.llIncPrice(o, 1) < 0 and ip + cur < iend) {
                            const with1literal = prev_match.price +% S.litPrice(o, base + ip + cur) +% S.llIncPrice(o, 1);
                            const with_more_literals = price +% S.litPrice(o, base + ip + cur) +% S.llIncPrice(o, litlen + 1);
                            if (with1literal < with_more_literals and with1literal < opt[cur + 1].price) {
                                const prev = cur - prev_match.mlen;
                                const new_reps = sequences.newRep(opt[prev].rep, prev_match.off, opt[prev].litlen == 0);
                                opt[cur + 1] = prev_match;
                                opt[cur + 1].rep = new_reps;
                                opt[cur + 1].litlen = 1;
                                opt[cur + 1].price = with1literal;
                                if (last_pos < cur + 1) last_pos = cur + 1;
                            }
                        }
                    }
                }
                if (opt[cur].litlen == 0) {
                    const prev = cur - opt[cur].mlen;
                    opt[cur].rep = sequences.newRep(opt[prev].rep, opt[cur].off, opt[prev].litlen == 0);
                }
                if (inr > ilimit) continue;
                if (cur == last_pos) break;
                if (opt_level == 0 and opt[cur + 1].price <= opt[cur].price +% @as(i32, bitcost_multiplier / 2)) continue;
                {
                    const ll0: u32 = @intFromBool(opt[cur].litlen == 0);
                    const previous_price = opt[cur].price;
                    const base_price = previous_price +% S.llPrice(o, 0);
                    var nb_matches = btGetAllMatches(matches, ms, &next_to_update3, inr, iend, &opt[cur].rep, ll0, min_match, mls);
                    optLdmProcessMatchCandidate(&opt_ldm, matches, &nb_matches, @intCast(inr - istart), @intCast(iend - inr), min_match);
                    if (nb_matches == 0) continue;
                    {
                        const longest_ml = matches[nb_matches - 1].len;
                        if (longest_ml > sufficient_len or cur + longest_ml >= opt_num or ip + cur + longest_ml >= iend) {
                            last_stretch.mlen = longest_ml;
                            last_stretch.off = matches[nb_matches - 1].off;
                            last_stretch.litlen = 0;
                            last_pos = cur + longest_ml;
                            break :shortest;
                        }
                    }
                    for (matches[0..nb_matches], 0..) |mt, match_nb| {
                        const offset = mt.off;
                        const last_ml = mt.len;
                        const start_ml: u32 = if (match_nb > 0) matches[match_nb - 1].len + 1 else min_match;
                        var mlen = last_ml;
                        while (mlen >= start_ml) : (mlen -= 1) {
                            const pos = cur + mlen;
                            const price = base_price +% @as(i32, @bitCast(matchPrice(o, offset, mlen, opt_level)));
                            if (pos > last_pos or price < opt[pos].price) {
                                while (last_pos < pos) {
                                    last_pos += 1;
                                    opt[last_pos].price = max_price;
                                    opt[last_pos].litlen = 1;
                                }
                                opt[pos].mlen = mlen;
                                opt[pos].off = offset;
                                opt[pos].litlen = 0;
                                opt[pos].price = price;
                            } else if (opt_level == 0) break;
                        }
                    }
                }
                opt[last_pos + 1].price = max_price;
            }
            last_stretch = opt[last_pos];
            cur = last_pos - last_stretch.mlen;
        }

        // The shortest path back from the last position.
        if (last_stretch.mlen == 0) {
            ip += last_pos;
            continue;
        }
        if (last_stretch.litlen == 0) {
            rep.* = sequences.newRep(opt[cur].rep, last_stretch.off, opt[cur].litlen == 0);
        } else {
            rep.* = last_stretch.rep;
            cur -= last_stretch.litlen;
        }
        {
            const store_end = cur + 2;
            var store_start = store_end;
            var stretch_pos = cur;
            if (last_stretch.litlen > 0) {
                opt[store_end].litlen = last_stretch.litlen;
                opt[store_end].mlen = 0;
                store_start = store_end - 1;
                opt[store_start] = last_stretch;
            }
            // The reference follows the block above with an unconditional
            // block, which the output depends on.
            opt[store_end] = last_stretch;
            store_start = store_end;
            while (true) {
                const next_stretch = opt[stretch_pos];
                opt[store_start].litlen = next_stretch.litlen;
                if (next_stretch.mlen == 0) break;
                store_start -= 1;
                opt[store_start] = next_stretch;
                stretch_pos -= next_stretch.litlen + next_stretch.mlen;
            }
            var store_pos = store_start;
            while (store_pos <= store_end) : (store_pos += 1) {
                const llen = opt[store_pos].litlen;
                const mlen = opt[store_pos].mlen;
                const off_base = opt[store_pos].off;
                const advance = llen + mlen;
                if (mlen == 0) {
                    ip = anchor + llen;
                    continue;
                }
                updateStats(o, base[anchor..][0..llen], off_base, mlen);
                ss.storeSeq(base[anchor..][0..llen], off_base, mlen);
                anchor += advance;
                ip = anchor;
            }
            setBasePrices(o, opt_level);
        }
    }
    return iend - anchor;
}

fn dispatch(ms: *MatchState, ss: *SeqStore, rep: *[3]u32, istart: usize, n: usize, comptime opt_level: u32) usize {
    return switch (std.math.clamp(ms.cp.min_match, 3, 6)) {
        3 => compressBlockOptGeneric(ms, ss, rep, istart, n, opt_level, 3),
        4 => compressBlockOptGeneric(ms, ss, rep, istart, n, opt_level, 4),
        5 => compressBlockOptGeneric(ms, ss, rep, istart, n, opt_level, 5),
        else => compressBlockOptGeneric(ms, ss, rep, istart, n, opt_level, 6),
    };
}

pub fn btopt(ms: *MatchState, ss: *SeqStore, rep: *[3]u32, istart: usize, n: usize) usize {
    return dispatch(ms, ss, rep, istart, n, 0);
}

pub fn btultra(ms: *MatchState, ss: *SeqStore, rep: *[3]u32, istart: usize, n: usize) usize {
    return dispatch(ms, ss, rep, istart, n, 2);
}

/// btultra2 parses the first block of a frame twice: the first pass only
/// gathers statistics, and the window then moves past that pass so the
/// second pass sees none of its matches. The block's index rises by
/// `n`, which the caller reads back from the match state's base.
pub fn btultra2(ms: *MatchState, ss: *SeqStore, rep: *[3]u32, istart_in: usize, n: usize) usize {
    var istart = istart_in;
    const o: *OptState = @ptrCast(@alignCast(ms.opt.?));
    const curr: u32 = @intCast(istart);
    if (o.lit_length_sum == 0 and ss.nb_seq == 0 and ms.dict_limit == ms.low_limit and curr == ms.dict_limit and n > predef_threshold) {
        var tmp_rep = rep.*;
        _ = dispatch(ms, ss, &tmp_rep, istart, n, 2);
        ss.reset();
        ms.base -= n;
        ms.dict_limit += @intCast(n);
        ms.low_limit = ms.dict_limit;
        ms.next_to_update = ms.dict_limit;
        istart += n;
    }
    return dispatch(ms, ss, rep, istart, n, 2);
}
