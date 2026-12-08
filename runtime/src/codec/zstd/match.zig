//! The match state shared by the match finders: the window over the input,
//! the hash and chain tables, and the helpers that hash and compare bytes
//! (Zstandard 1.5.7, `zstd_compress_internal.h`).
//!
//! Every position is an index from `base`, a pointer that sits
//! `window_start_index` bytes before the first byte of the input, so the
//! index of the first byte is 2 and index 0 always means an empty slot.

const std = @import("std");
const params = @import("params.zig");

const CParams = params.CParams;
const Strategy = params.Strategy;

pub const window_start_index = 2;
pub const hash_read_size = 8;
pub const current_max: u32 = 3500 * (1 << 20);
pub const search_strength = 8;
pub const dubt_unsorted_mark = 1;

pub const prime3bytes: u32 = 506832829;
pub const prime4bytes: u32 = 2654435761;
pub const prime5bytes: u64 = 889523592379;
pub const prime6bytes: u64 = 227718039650203;
pub const prime7bytes: u64 = 58295818150454627;
pub const prime8bytes: u64 = 0xCF1BBCDCB7A56463;

pub inline fn read16(p: [*]const u8) u16 {
    return std.mem.readInt(u16, p[0..2], .little);
}
pub inline fn read32(p: [*]const u8) u32 {
    return std.mem.readInt(u32, p[0..4], .little);
}
pub inline fn read64(p: [*]const u8) u64 {
    return std.mem.readInt(u64, p[0..8], .little);
}

pub inline fn hash3(u: u32, h: u32, s: u32) u32 {
    return ((u << 8) *% prime3bytes ^ s) >> @intCast(32 - h);
}
pub inline fn hash4(u: u32, h: u32, s: u32) u32 {
    return (u *% prime4bytes ^ s) >> @intCast(32 - h);
}
pub inline fn hash5(u: u64, h: u32, s: u64) usize {
    return @intCast(((u << 24) *% prime5bytes ^ s) >> @intCast(64 - h));
}
pub inline fn hash6(u: u64, h: u32, s: u64) usize {
    return @intCast(((u << 16) *% prime6bytes ^ s) >> @intCast(64 - h));
}
pub inline fn hash7(u: u64, h: u32, s: u64) usize {
    return @intCast(((u << 8) *% prime7bytes ^ s) >> @intCast(64 - h));
}
pub inline fn hash8(u: u64, h: u32, s: u64) usize {
    return @intCast((u *% prime8bytes ^ s) >> @intCast(64 - h));
}

pub inline fn hash3Ptr(p: [*]const u8, h: u32) usize {
    return hash3(read32(p), h, 0);
}

/// `ZSTD_hashPtr`: the hash of the `mls` bytes at `p`. A length below 4
/// or above 8 hashes as 4.
pub inline fn hashPtr(p: [*]const u8, h_bits: u32, mls: u32) usize {
    return hashPtrSalted(p, h_bits, mls, 0);
}

pub inline fn hashPtrSalted(p: [*]const u8, h_bits: u32, mls: u32, salt: u64) usize {
    return switch (mls) {
        5 => hash5(read64(p), h_bits, salt),
        6 => hash6(read64(p), h_bits, salt),
        7 => hash7(read64(p), h_bits, salt),
        8 => hash8(read64(p), h_bits, salt),
        else => hash4(read32(p), h_bits, @truncate(salt)),
    };
}

/// The number of bytes that `p_in` and `p_match` have in common, reading
/// no further than `in_limit` on the `p_in` side.
pub inline fn count(base: [*]const u8, in_start: usize, match_start: usize, in_limit: usize) usize {
    var i = in_start;
    var m = match_start;
    if (in_limit >= 7) {
        const loop_limit = in_limit - 7;
        while (i < loop_limit) {
            const diff = read64(base + m) ^ read64(base + i);
            if (diff != 0) return i - in_start + (@ctz(diff) >> 3);
            i += 8;
            m += 8;
        }
    }
    if (i + 3 < in_limit and read32(base + m) == read32(base + i)) {
        i += 4;
        m += 4;
    }
    if (i + 1 < in_limit and read16(base + m) == read16(base + i)) {
        i += 2;
        m += 2;
    }
    if (i < in_limit and base[m] == base[i]) i += 1;
    return i - in_start;
}

/// A sequence found by the long distance match finder.
pub const RawSeq = struct { offset: u32, lit_length: u32, match_length: u32 };

/// The sequences the long distance match finder found for a block, which
/// the block's match finder consumes.
pub const RawSeqStore = struct {
    seq: []RawSeq = &.{},
    pos: usize = 0,
    pos_in_sequence: usize = 0,
    size: usize = 0,
};

pub const MatchState = struct {
    base: [*]const u8,
    low_limit: u32,
    dict_limit: u32,
    next_to_update: u32,
    nb_overflow_corrections: u32 = 0,
    cp: CParams,
    use_row: bool,
    hash_log3: u32,
    hash_table: []u32,
    chain_table: []u32,
    hash_table3: []u32,
    tag_table: []u8,
    hash_salt: u64,
    row_hash_log: u32 = 0,
    hash_cache: [8]u32 = @splat(0),
    lazy_skipping: bool = false,
    /// Statistics and scratch of the optimal parser, owned by `opt.zig`.
    opt: ?*anyopaque = null,
    /// The long distance matches of the current block, for the optimal
    /// parser.
    ldm_seq_store: ?*const RawSeqStore = null,

    pub fn usesChainTable(cp: CParams, use_row: bool) bool {
        return cp.strategy != .fast and !use_row;
    }

    pub fn init(gpa: std.mem.Allocator, cp: CParams, src: []const u8) !MatchState {
        const use_row = params.useRowMatchFinder(cp);
        const hash_log3: u32 = if (cp.min_match == 3) @min(params.hashlog3_max, cp.window_log) else 0;
        const h_size = @as(usize, 1) << @intCast(cp.hash_log);
        const c_size: usize = if (usesChainTable(cp, use_row)) @as(usize, 1) << @intCast(cp.chain_log) else 0;
        const h3_size: usize = if (hash_log3 != 0) @as(usize, 1) << @intCast(hash_log3) else 0;
        const hash_table = try gpa.alloc(u32, h_size);
        errdefer gpa.free(hash_table);
        const chain_table = try gpa.alloc(u32, c_size);
        errdefer gpa.free(chain_table);
        const hash_table3 = try gpa.alloc(u32, h3_size);
        errdefer gpa.free(hash_table3);
        const tag_table = try gpa.alloc(u8, if (use_row) h_size else 0);
        @memset(hash_table, 0);
        @memset(chain_table, 0);
        @memset(hash_table3, 0);
        @memset(tag_table, 0);
        var ms: MatchState = .{
            .base = src.ptr - window_start_index,
            .low_limit = window_start_index,
            .dict_limit = window_start_index,
            .next_to_update = window_start_index,
            .cp = cp,
            .use_row = use_row,
            .hash_log3 = hash_log3,
            .hash_table = hash_table,
            .chain_table = chain_table,
            .hash_table3 = hash_table3,
            .tag_table = tag_table,
            .hash_salt = 0,
        };
        if (use_row) {
            // A fresh context advances the salt once from its zero
            // entropy, the way `ZSTD_reset_matchState` does.
            ms.hash_salt = bitmix(0, 8) ^ bitmix(0, 4);
            ms.row_hash_log = cp.hash_log - std.math.clamp(cp.search_log, 4, 6);
        }
        return ms;
    }

    pub fn deinit(ms: *MatchState, gpa: std.mem.Allocator) void {
        gpa.free(ms.hash_table);
        gpa.free(ms.chain_table);
        gpa.free(ms.hash_table3);
        gpa.free(ms.tag_table);
    }

    /// `ZSTD_getLowestPrefixIndex` without a dictionary.
    pub inline fn lowestPrefixIndex(ms: *const MatchState, curr: u32) u32 {
        const max_distance: u32 = @as(u32, 1) << @intCast(ms.cp.window_log);
        const lowest = ms.dict_limit;
        return if (curr - lowest > max_distance) curr - max_distance else lowest;
    }

    /// `ZSTD_getLowestMatchIndex` without a dictionary.
    pub inline fn lowestMatchIndex(ms: *const MatchState, curr: u32) u32 {
        const max_distance: u32 = @as(u32, 1) << @intCast(ms.cp.window_log);
        const lowest = ms.low_limit;
        return if (curr - lowest > max_distance) curr - max_distance else lowest;
    }

    /// `ZSTD_window_enforceMaxDist` without a dictionary.
    pub fn enforceMaxDist(ms: *MatchState, block_end_idx: u32) void {
        const max_dist: u32 = @as(u32, 1) << @intCast(ms.cp.window_log);
        if (block_end_idx > max_dist) {
            const new_low = block_end_idx - max_dist;
            if (ms.low_limit < new_low) ms.low_limit = new_low;
            if (ms.dict_limit < ms.low_limit) ms.dict_limit = ms.low_limit;
        }
    }

    /// `ZSTD_overflowCorrectIfNeeded`: rebases every index once the end of
    /// the block would pass `current_max`.
    pub fn overflowCorrectIfNeeded(ms: *MatchState, ip_idx: u32, iend_idx: u32) void {
        if (iend_idx <= current_max) return;
        const cycle_log = params.cycleLog(ms.cp.chain_log, ms.cp.strategy);
        const max_dist: u32 = @as(u32, 1) << @intCast(ms.cp.window_log);
        const cycle_size: u32 = @as(u32, 1) << @intCast(cycle_log);
        const cycle_mask = cycle_size - 1;
        const current_cycle = ip_idx & cycle_mask;
        const cycle_correction: u32 = if (current_cycle < window_start_index) @max(cycle_size, window_start_index) else 0;
        const new_current = current_cycle + cycle_correction + @max(max_dist, cycle_size);
        const correction = ip_idx - new_current;
        ms.base += correction;
        ms.low_limit = if (ms.low_limit < correction + window_start_index) window_start_index else ms.low_limit - correction;
        ms.dict_limit = if (ms.dict_limit < correction + window_start_index) window_start_index else ms.dict_limit - correction;
        ms.nb_overflow_corrections += 1;
        reduceTable(ms.hash_table, correction, false);
        reduceTable(ms.chain_table, correction, ms.cp.strategy == .btlazy2);
        reduceTable(ms.hash_table3, correction, false);
        ms.next_to_update = if (ms.next_to_update < correction) 0 else ms.next_to_update - correction;
    }
};

fn reduceTable(table: []u32, reducer: u32, preserve_mark: bool) void {
    const threshold = reducer + window_start_index;
    for (table) |*v| {
        if (preserve_mark and v.* == dubt_unsorted_mark) continue;
        v.* = if (v.* < threshold) 0 else v.* - reducer;
    }
}

/// `ZSTD_bitmix`, the mixer behind the salt of the row match finder.
pub fn bitmix(val_in: u64, len: u64) u64 {
    var val = val_in;
    val ^= std.math.rotr(u64, val, 49) ^ std.math.rotr(u64, val, 24);
    val *%= 0x9FB21C651E98DF25;
    val ^= (val >> 35) +% len;
    val *%= 0x9FB21C651E98DF25;
    return val ^ (val >> 28);
}

test "count stops at the first difference and at the limit" {
    const buf = "abcdefghijabcdefghijXYZ";
    const base: [*]const u8 = buf;
    try std.testing.expectEqual(@as(usize, 10), count(base, 10, 0, buf.len));
    try std.testing.expectEqual(@as(usize, 5), count(base, 10, 0, 15));
    try std.testing.expectEqual(@as(usize, 0), count(base, 20, 0, buf.len));
}
