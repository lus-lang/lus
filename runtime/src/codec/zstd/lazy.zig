//! The lazy match finders: greedy, lazy, lazy2 and btlazy2, each over a
//! hash chain, a row of tags, or a binary tree (Zstandard 1.5.7,
//! `zstd_lazy.c`, the variants without a dictionary).

const std = @import("std");
const match = @import("match.zig");
const sequences = @import("sequences.zig");

const MatchState = match.MatchState;
const SeqStore = sequences.SeqStore;
const read32 = match.read32;
const hashPtr = match.hashPtr;

const repcode1_to_offbase = 1;
const lazy_skipping_step = 8;
const row_hash_cache_size = 8;
const row_hash_cache_mask = row_hash_cache_size - 1;
const row_hash_tag_bits = 8;
const row_hash_tag_mask = (1 << row_hash_tag_bits) - 1;
const row_hash_max_entries = 64;

pub const SearchMethod = enum { hash_chain, binary_tree, row_hash };

inline fn highbit(v: u32) i32 {
    return @intCast(31 - @as(u32, @clz(v)));
}

// ---------------------------------------------------------------------
// Hash chain

fn insertAndFindFirstIndex(ms: *MatchState, ip: usize, comptime mls: u32, lazy_skipping: bool) u32 {
    const hash_table = ms.hash_table;
    const hash_log = ms.cp.hash_log;
    const chain_table = ms.chain_table;
    const chain_mask: u32 = (@as(u32, 1) << @intCast(ms.cp.chain_log)) - 1;
    const base = ms.base;
    const target: u32 = @intCast(ip);
    var idx = ms.next_to_update;
    while (idx < target) {
        const h = hashPtr(base + idx, hash_log, mls);
        chain_table[idx & chain_mask] = hash_table[h];
        hash_table[h] = idx;
        idx += 1;
        if (lazy_skipping) break;
    }
    ms.next_to_update = target;
    return hash_table[hashPtr(base + ip, hash_log, mls)];
}

fn hcFindBestMatch(ms: *MatchState, ip: usize, i_limit: usize, offset_ptr: *usize, comptime mls: u32) usize {
    const chain_table = ms.chain_table;
    const chain_size: u32 = @as(u32, 1) << @intCast(ms.cp.chain_log);
    const chain_mask = chain_size - 1;
    const base = ms.base;
    const curr: u32 = @intCast(ip);
    const low_limit = ms.lowestMatchIndex(curr);
    const min_chain: u32 = if (curr > chain_size) curr - chain_size else 0;
    var nb_attempts: u32 = @as(u32, 1) << @intCast(ms.cp.search_log);
    var ml: usize = 4 - 1;
    var match_index = insertAndFindFirstIndex(ms, ip, mls, ms.lazy_skipping);
    while (match_index >= low_limit and nb_attempts > 0) : (nb_attempts -= 1) {
        var current_ml: usize = 0;
        if (read32(base + match_index + ml - 3) == read32(base + ip + ml - 3))
            current_ml = match.count(base, ip, match_index, i_limit);
        if (current_ml > ml) {
            ml = current_ml;
            offset_ptr.* = sequences.offsetToOffBase(curr - match_index);
            if (ip + current_ml == i_limit) break;
        }
        if (match_index <= min_chain) break;
        match_index = chain_table[match_index & chain_mask];
    }
    return ml;
}

// ---------------------------------------------------------------------
// Rows of tags

inline fn rowNextIndex(tag_row: []u8, row_mask: u32) u32 {
    var next = (tag_row[0] -% 1) & row_mask;
    if (next == 0) next += row_mask;
    tag_row[0] = @intCast(next);
    return next;
}

inline fn rowHash(ms: *const MatchState, p: [*]const u8, comptime mls: u32) u32 {
    return @truncate(match.hashPtrSalted(p, ms.row_hash_log + row_hash_tag_bits, mls, ms.hash_salt));
}

/// `ZSTD_row_fillHashCache`.
pub fn rowFillHashCache(ms: *MatchState, comptime mls: u32, idx_in: u32, i_limit: usize) void {
    var idx = idx_in;
    const max_elems: u32 = if (idx > i_limit) 0 else @intCast(i_limit - idx + 1);
    const lim = idx + @min(row_hash_cache_size, max_elems);
    while (idx < lim) : (idx += 1) {
        ms.hash_cache[idx & row_hash_cache_mask] = rowHash(ms, ms.base + idx, mls);
    }
}

inline fn rowNextCachedHash(ms: *MatchState, idx: u32, comptime mls: u32) u32 {
    const new_hash = rowHash(ms, ms.base + idx + row_hash_cache_size, mls);
    const hash = ms.hash_cache[idx & row_hash_cache_mask];
    ms.hash_cache[idx & row_hash_cache_mask] = new_hash;
    return hash;
}

fn rowUpdateImpl(ms: *MatchState, start: u32, end: u32, comptime mls: u32, comptime row_log: u32, comptime use_cache: bool) void {
    const row_mask: u32 = (1 << row_log) - 1;
    var idx = start;
    while (idx < end) : (idx += 1) {
        const hash = if (use_cache) rowNextCachedHash(ms, idx, mls) else rowHash(ms, ms.base + idx, mls);
        const rel_row: usize = @as(usize, hash >> row_hash_tag_bits) << row_log;
        const tag_row = ms.tag_table[rel_row..][0 .. 1 << row_log];
        const pos = rowNextIndex(tag_row, row_mask);
        tag_row[pos] = @truncate(hash & row_hash_tag_mask);
        ms.hash_table[rel_row + pos] = idx;
    }
}

fn rowUpdate(ms: *MatchState, ip: usize, comptime mls: u32, comptime row_log: u32) void {
    var idx = ms.next_to_update;
    const target: u32 = @intCast(ip);
    const skip_threshold = 384;
    const max_match_start_positions = 96;
    const max_match_end_positions = 32;
    if (target - idx > skip_threshold) {
        const bound = idx + max_match_start_positions;
        rowUpdateImpl(ms, idx, bound, mls, row_log, true);
        idx = target - max_match_end_positions;
        rowFillHashCache(ms, mls, idx, ip + 1);
    }
    rowUpdateImpl(ms, idx, target, mls, row_log, true);
    ms.next_to_update = target;
}

inline fn rowMatchMask(tag_row: []const u8, tag: u8, head: u32, comptime row_log: u32) u64 {
    const entries = 1 << row_log;
    const V = @Vector(entries, u8);
    const row: V = tag_row[0..entries].*;
    const eq = row == @as(V, @splat(tag));
    const Bits = @Int(.unsigned, entries);
    const bits: Bits = @bitCast(eq);
    return std.math.rotr(Bits, bits, head);
}

fn rowFindBestMatch(ms: *MatchState, ip: usize, i_limit: usize, offset_ptr: *usize, comptime mls: u32, comptime row_log: u32) usize {
    const base = ms.base;
    const curr: u32 = @intCast(ip);
    const low_limit = ms.lowestMatchIndex(curr);
    const row_entries: u32 = 1 << row_log;
    const row_mask = row_entries - 1;
    const capped_search_log = @min(ms.cp.search_log, row_log);
    var nb_attempts: u32 = @as(u32, 1) << @intCast(capped_search_log);
    var ml: usize = 4 - 1;
    var hash: u32 = undefined;
    if (!ms.lazy_skipping) {
        rowUpdate(ms, ip, mls, row_log);
        hash = rowNextCachedHash(ms, curr, mls);
    } else {
        hash = rowHash(ms, base + ip, mls);
        ms.next_to_update = curr;
    }
    const rel_row: usize = @as(usize, hash >> row_hash_tag_bits) << row_log;
    const tag: u8 = @truncate(hash & row_hash_tag_mask);
    const row = ms.hash_table[rel_row..][0..row_entries];
    const tag_row = ms.tag_table[rel_row..][0..row_entries];
    const head = tag_row[0] & row_mask;
    var match_buffer: [row_hash_max_entries]u32 = undefined;
    var num_matches: usize = 0;
    var matches = rowMatchMask(tag_row, tag, head, row_log);
    while (matches > 0 and nb_attempts > 0) : (matches &= matches - 1) {
        const match_pos = (head + @as(u32, @ctz(matches))) & row_mask;
        const match_index = row[match_pos];
        if (match_pos == 0) continue;
        if (match_index < low_limit) break;
        match_buffer[num_matches] = match_index;
        num_matches += 1;
        nb_attempts -= 1;
    }
    {
        const pos = rowNextIndex(tag_row, row_mask);
        tag_row[pos] = tag;
        row[pos] = ms.next_to_update;
        ms.next_to_update += 1;
    }
    for (match_buffer[0..num_matches]) |match_index| {
        var current_ml: usize = 0;
        if (read32(base + match_index + ml - 3) == read32(base + ip + ml - 3))
            current_ml = match.count(base, ip, match_index, i_limit);
        if (current_ml > ml) {
            ml = current_ml;
            offset_ptr.* = sequences.offsetToOffBase(curr - match_index);
            if (ip + current_ml == i_limit) break;
        }
    }
    return ml;
}

// ---------------------------------------------------------------------
// Binary tree with deferred sorting

fn updateDubt(ms: *MatchState, ip: usize, comptime mls: u32) void {
    const hash_table = ms.hash_table;
    const hash_log = ms.cp.hash_log;
    const bt = ms.chain_table;
    const bt_log = ms.cp.chain_log - 1;
    const bt_mask: u32 = (@as(u32, 1) << @intCast(bt_log)) - 1;
    const target: u32 = @intCast(ip);
    var idx = ms.next_to_update;
    while (idx < target) : (idx += 1) {
        const h = hashPtr(ms.base + idx, hash_log, mls);
        const match_index = hash_table[h];
        const at = 2 * (idx & bt_mask);
        hash_table[h] = idx;
        bt[at] = match_index;
        bt[at + 1] = match.dubt_unsorted_mark;
    }
    ms.next_to_update = target;
}

fn insertDubt1(ms: *MatchState, curr: u32, input_end: usize, nb_compares_in: u32, bt_low: u32) void {
    const bt = ms.chain_table;
    const bt_log = ms.cp.chain_log - 1;
    const bt_mask: u32 = (@as(u32, 1) << @intCast(bt_log)) - 1;
    var common_smaller: usize = 0;
    var common_larger: usize = 0;
    const base = ms.base;
    const ip: usize = curr;
    const iend = input_end;
    var dummy32: u32 = 0;
    var smaller_ptr: *u32 = &bt[2 * (curr & bt_mask)];
    var larger_ptr: *u32 = &bt[2 * (curr & bt_mask) + 1];
    var match_index = smaller_ptr.*;
    const window_low = ms.lowestMatchIndex(curr);
    var nb_compares = nb_compares_in;
    while (nb_compares > 0 and match_index > window_low) : (nb_compares -= 1) {
        const next_at = 2 * (match_index & bt_mask);
        var match_length = @min(common_smaller, common_larger);
        const m: usize = match_index;
        match_length += match.count(base, ip + match_length, m + match_length, iend);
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
}

fn dubtFindBestMatch(ms: *MatchState, ip: usize, iend: usize, off_base_ptr: *usize, comptime mls: u32) usize {
    const hash_table = ms.hash_table;
    const hash_log = ms.cp.hash_log;
    const h = hashPtr(ms.base + ip, hash_log, mls);
    var match_index = hash_table[h];
    const base = ms.base;
    const curr: u32 = @intCast(ip);
    const window_low = ms.lowestMatchIndex(curr);
    const bt = ms.chain_table;
    const bt_log = ms.cp.chain_log - 1;
    const bt_mask: u32 = (@as(u32, 1) << @intCast(bt_log)) - 1;
    const bt_low: u32 = if (bt_mask >= curr) 0 else curr - bt_mask;
    const unsort_limit = @max(bt_low, window_low);
    var next_candidate: usize = 2 * (match_index & bt_mask);
    var unsorted_mark: usize = next_candidate + 1;
    var nb_compares: u32 = @as(u32, 1) << @intCast(ms.cp.search_log);
    var nb_candidates = nb_compares;
    var previous_candidate: u32 = 0;

    while (match_index > unsort_limit and bt[unsorted_mark] == match.dubt_unsorted_mark and nb_candidates > 1) {
        bt[unsorted_mark] = previous_candidate;
        previous_candidate = match_index;
        match_index = bt[next_candidate];
        next_candidate = 2 * (match_index & bt_mask);
        unsorted_mark = next_candidate + 1;
        nb_candidates -= 1;
    }
    if (match_index > unsort_limit and bt[unsorted_mark] == match.dubt_unsorted_mark) {
        bt[next_candidate] = 0;
        bt[unsorted_mark] = 0;
    }
    match_index = previous_candidate;
    while (match_index != 0) {
        const next_idx = bt[2 * (match_index & bt_mask) + 1];
        insertDubt1(ms, match_index, iend, nb_candidates, unsort_limit);
        match_index = next_idx;
        nb_candidates += 1;
    }

    var common_smaller: usize = 0;
    var common_larger: usize = 0;
    var dummy32: u32 = 0;
    var smaller_ptr: *u32 = &bt[2 * (curr & bt_mask)];
    var larger_ptr: *u32 = &bt[2 * (curr & bt_mask) + 1];
    var match_end_idx: u32 = curr + 8 + 1;
    var best_length: usize = 0;
    match_index = hash_table[h];
    hash_table[h] = curr;
    while (nb_compares > 0 and match_index > window_low) : (nb_compares -= 1) {
        const next_at = 2 * (match_index & bt_mask);
        var match_length = @min(common_smaller, common_larger);
        const m: usize = match_index;
        match_length += match.count(base, ip + match_length, m + match_length, iend);
        if (match_length > best_length) {
            if (match_length > match_end_idx - match_index) match_end_idx = match_index + @as(u32, @intCast(match_length));
            const gain_l: i64 = 4 * @as(i64, @intCast(match_length - best_length));
            const gain_r: i64 = highbit(curr - match_index + 1) - highbit(@truncate(off_base_ptr.*));
            if (gain_l > gain_r) {
                best_length = match_length;
                off_base_ptr.* = sequences.offsetToOffBase(curr - match_index);
            }
            if (ip + match_length == iend) break;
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
    return best_length;
}

fn btFindBestMatch(ms: *MatchState, ip: usize, i_limit: usize, off_base_ptr: *usize, comptime mls: u32) usize {
    if (ip < ms.next_to_update) return 0;
    updateDubt(ms, ip, mls);
    return dubtFindBestMatch(ms, ip, i_limit, off_base_ptr, mls);
}

// ---------------------------------------------------------------------
// The parser

inline fn searchMax(ms: *MatchState, ip: usize, iend: usize, offset_ptr: *usize, comptime mls: u32, comptime row_log: u32, comptime method: SearchMethod) usize {
    return switch (method) {
        .hash_chain => hcFindBestMatch(ms, ip, iend, offset_ptr, mls),
        .binary_tree => btFindBestMatch(ms, ip, iend, offset_ptr, mls),
        .row_hash => rowFindBestMatch(ms, ip, iend, offset_ptr, mls, row_log),
    };
}

fn lazyGeneric(ms: *MatchState, ss: *SeqStore, rep: *[3]u32, istart: usize, src_size: usize, comptime method: SearchMethod, comptime depth: u32, comptime mls: u32, comptime row_log: u32) usize {
    var ip = istart;
    var anchor = istart;
    const iend = istart + src_size;
    const ilimit = if (method == .row_hash) iend - 8 - row_hash_cache_size else iend - 8;
    const base = ms.base;
    const prefix_lowest_index = ms.dict_limit;
    const prefix_lowest: usize = prefix_lowest_index;
    var offset_1 = rep[0];
    var offset_2 = rep[1];
    var offset_saved1: u32 = 0;
    var offset_saved2: u32 = 0;

    ip += @intFromBool(ip == prefix_lowest);
    {
        const curr: u32 = @intCast(ip);
        const window_low = ms.lowestPrefixIndex(curr);
        const max_rep = curr - window_low;
        if (offset_2 > max_rep) {
            offset_saved2 = offset_2;
            offset_2 = 0;
        }
        if (offset_1 > max_rep) {
            offset_saved1 = offset_1;
            offset_1 = 0;
        }
    }
    ms.lazy_skipping = false;
    if (method == .row_hash) rowFillHashCache(ms, mls, ms.next_to_update, ilimit);

    while (ip < ilimit) {
        var match_length: usize = 0;
        var off_base: usize = repcode1_to_offbase;
        var start = ip + 1;
        var store_now = false;

        if (offset_1 > 0 and read32(base + ip + 1 - offset_1) == read32(base + ip + 1)) {
            match_length = match.count(base, ip + 1 + 4, ip + 1 + 4 - offset_1, iend) + 4;
            if (depth == 0) store_now = true;
        }
        if (!store_now) {
            {
                var offbase_found: usize = 999999999;
                const ml2 = searchMax(ms, ip, iend, &offbase_found, mls, row_log, method);
                if (ml2 > match_length) {
                    match_length = ml2;
                    start = ip;
                    off_base = offbase_found;
                }
            }
            if (match_length < 4) {
                const step = ((ip - anchor) >> match.search_strength) + 1;
                ip += step;
                ms.lazy_skipping = step > lazy_skipping_step;
                continue;
            }
            if (depth >= 1) {
                while (ip < ilimit) {
                    ip += 1;
                    if (offset_1 > 0 and read32(base + ip) == read32(base + ip - offset_1)) {
                        const ml_rep = match.count(base, ip + 4, ip + 4 - offset_1, iend) + 4;
                        const gain2: i64 = @intCast(ml_rep * 3);
                        const gain1: i64 = @as(i64, @intCast(match_length * 3)) - highbit(@truncate(off_base)) + 1;
                        if (ml_rep >= 4 and gain2 > gain1) {
                            match_length = ml_rep;
                            off_base = repcode1_to_offbase;
                            start = ip;
                        }
                    }
                    {
                        var ofb_candidate: usize = 999999999;
                        const ml2 = searchMax(ms, ip, iend, &ofb_candidate, mls, row_log, method);
                        const gain2: i64 = @as(i64, @intCast(ml2 * 4)) - highbit(@truncate(ofb_candidate));
                        const gain1: i64 = @as(i64, @intCast(match_length * 4)) - highbit(@truncate(off_base)) + 4;
                        if (ml2 >= 4 and gain2 > gain1) {
                            match_length = ml2;
                            off_base = ofb_candidate;
                            start = ip;
                            continue;
                        }
                    }
                    if (depth == 2 and ip < ilimit) {
                        ip += 1;
                        if (offset_1 > 0 and read32(base + ip) == read32(base + ip - offset_1)) {
                            const ml_rep = match.count(base, ip + 4, ip + 4 - offset_1, iend) + 4;
                            const gain2: i64 = @intCast(ml_rep * 4);
                            const gain1: i64 = @as(i64, @intCast(match_length * 4)) - highbit(@truncate(off_base)) + 1;
                            if (ml_rep >= 4 and gain2 > gain1) {
                                match_length = ml_rep;
                                off_base = repcode1_to_offbase;
                                start = ip;
                            }
                        }
                        {
                            var ofb_candidate: usize = 999999999;
                            const ml2 = searchMax(ms, ip, iend, &ofb_candidate, mls, row_log, method);
                            const gain2: i64 = @as(i64, @intCast(ml2 * 4)) - highbit(@truncate(ofb_candidate));
                            const gain1: i64 = @as(i64, @intCast(match_length * 4)) - highbit(@truncate(off_base)) + 7;
                            if (ml2 >= 4 and gain2 > gain1) {
                                match_length = ml2;
                                off_base = ofb_candidate;
                                start = ip;
                                continue;
                            }
                        }
                    }
                    break;
                }
            }
            if (sequences.offBaseIsOffset(@intCast(off_base))) {
                const off: usize = off_base - sequences.rep_num;
                while (start > anchor and start - off > prefix_lowest and base[start - 1] == base[start - off - 1]) {
                    start -= 1;
                    match_length += 1;
                }
                offset_2 = offset_1;
                offset_1 = @intCast(off);
            }
        }

        ss.storeSeq(base[anchor..start], @intCast(off_base), match_length);
        ip = start + match_length;
        anchor = ip;

        if (ms.lazy_skipping) {
            if (method == .row_hash) rowFillHashCache(ms, mls, ms.next_to_update, ilimit);
            ms.lazy_skipping = false;
        }
        while (ip <= ilimit and offset_2 > 0 and read32(base + ip) == read32(base + ip - offset_2)) {
            match_length = match.count(base, ip + 4, ip + 4 - offset_2, iend) + 4;
            std.mem.swap(u32, &offset_1, &offset_2);
            ss.storeSeq(base[anchor..anchor], repcode1_to_offbase, match_length);
            ip += match_length;
            anchor = ip;
        }
    }

    offset_saved2 = if (offset_saved1 != 0 and offset_1 != 0) offset_saved1 else offset_saved2;
    rep[0] = if (offset_1 != 0) offset_1 else offset_saved1;
    rep[1] = if (offset_2 != 0) offset_2 else offset_saved2;
    return iend - anchor;
}

fn dispatch(ms: *MatchState, ss: *SeqStore, rep: *[3]u32, istart: usize, src_size: usize, comptime method: SearchMethod, comptime depth: u32) usize {
    const mls = std.math.clamp(ms.cp.min_match, 4, 6);
    if (method == .row_hash) {
        const row_log = std.math.clamp(ms.cp.search_log, 4, 6);
        inline for (.{ 4, 5, 6 }) |m| {
            if (mls == m) {
                inline for (.{ 4, 5, 6 }) |r| {
                    if (row_log == r) return lazyGeneric(ms, ss, rep, istart, src_size, method, depth, m, r);
                }
            }
        }
        unreachable;
    }
    inline for (.{ 4, 5, 6 }) |m| {
        if (mls == m) return lazyGeneric(ms, ss, rep, istart, src_size, method, depth, m, 4);
    }
    unreachable;
}

pub fn greedy(ms: *MatchState, ss: *SeqStore, rep: *[3]u32, istart: usize, n: usize) usize {
    return dispatch(ms, ss, rep, istart, n, .hash_chain, 0);
}
pub fn lazy(ms: *MatchState, ss: *SeqStore, rep: *[3]u32, istart: usize, n: usize) usize {
    return dispatch(ms, ss, rep, istart, n, .hash_chain, 1);
}
pub fn lazy2(ms: *MatchState, ss: *SeqStore, rep: *[3]u32, istart: usize, n: usize) usize {
    return dispatch(ms, ss, rep, istart, n, .hash_chain, 2);
}
pub fn greedyRow(ms: *MatchState, ss: *SeqStore, rep: *[3]u32, istart: usize, n: usize) usize {
    return dispatch(ms, ss, rep, istart, n, .row_hash, 0);
}
pub fn lazyRow(ms: *MatchState, ss: *SeqStore, rep: *[3]u32, istart: usize, n: usize) usize {
    return dispatch(ms, ss, rep, istart, n, .row_hash, 1);
}
pub fn lazy2Row(ms: *MatchState, ss: *SeqStore, rep: *[3]u32, istart: usize, n: usize) usize {
    return dispatch(ms, ss, rep, istart, n, .row_hash, 2);
}
pub fn btlazy2(ms: *MatchState, ss: *SeqStore, rep: *[3]u32, istart: usize, n: usize) usize {
    return dispatch(ms, ss, rep, istart, n, .binary_tree, 2);
}
