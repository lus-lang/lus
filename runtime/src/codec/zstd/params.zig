//! Compression parameters: the table of levels and the adjustment of the
//! parameters to the size of the input (Zstandard 1.5.7, `clevels.h` and
//! `ZSTD_adjustCParams_internal`).

const std = @import("std");

pub const Strategy = enum(u4) {
    fast = 1,
    dfast = 2,
    greedy = 3,
    lazy = 4,
    lazy2 = 5,
    btlazy2 = 6,
    btopt = 7,
    btultra = 8,
    btultra2 = 9,

    pub fn atLeast(s: Strategy, other: Strategy) bool {
        return @backingInt(s) >= @backingInt(other);
    }
};

pub const CParams = struct {
    window_log: u32,
    chain_log: u32,
    hash_log: u32,
    search_log: u32,
    min_match: u32,
    target_length: u32,
    strategy: Strategy,
};

pub const max_clevel = 22;
pub const default_clevel = 3;
pub const block_size_max = 128 * 1024;
pub const target_length_max = block_size_max;
/// The most negative level, the one that still makes progress.
pub const min_clevel = -target_length_max;
pub const windowlog_max = 31;
pub const windowlog_absolutemin = 10;
pub const hashlog_min = 6;
pub const hashlog3_max = 17;
pub const row_hash_tag_bits = 8;
pub const ldm_default_window_log = 27;

fn p(w: u32, c: u32, h: u32, s: u32, l: u32, t: u32, st: Strategy) CParams {
    return .{ .window_log = w, .chain_log = c, .hash_log = h, .search_log = s, .min_match = l, .target_length = t, .strategy = st };
}

pub const default_cparameters = [4][max_clevel + 1]CParams{
    .{ // srcSize > 256 KB
        p(19, 12, 13, 1, 6, 1, .fast),       p(19, 13, 14, 1, 7, 0, .fast),
        p(20, 15, 16, 1, 6, 0, .fast),       p(21, 16, 17, 1, 5, 0, .dfast),
        p(21, 18, 18, 1, 5, 0, .dfast),      p(21, 18, 19, 3, 5, 2, .greedy),
        p(21, 18, 19, 3, 5, 4, .lazy),       p(21, 19, 20, 4, 5, 8, .lazy),
        p(21, 19, 20, 4, 5, 16, .lazy2),     p(22, 20, 21, 4, 5, 16, .lazy2),
        p(22, 21, 22, 5, 5, 16, .lazy2),     p(22, 21, 22, 6, 5, 16, .lazy2),
        p(22, 22, 23, 6, 5, 32, .lazy2),     p(22, 22, 22, 4, 5, 32, .btlazy2),
        p(22, 22, 23, 5, 5, 32, .btlazy2),   p(22, 23, 23, 6, 5, 32, .btlazy2),
        p(22, 22, 22, 5, 5, 48, .btopt),     p(23, 23, 22, 5, 4, 64, .btopt),
        p(23, 23, 22, 6, 3, 64, .btultra),   p(23, 24, 22, 7, 3, 256, .btultra2),
        p(25, 25, 23, 7, 3, 256, .btultra2), p(26, 26, 24, 7, 3, 512, .btultra2),
        p(27, 27, 25, 9, 3, 999, .btultra2),
    },
    .{ // srcSize <= 256 KB
        p(18, 12, 13, 1, 5, 1, .fast),        p(18, 13, 14, 1, 6, 0, .fast),
        p(18, 14, 14, 1, 5, 0, .dfast),       p(18, 16, 16, 1, 4, 0, .dfast),
        p(18, 16, 17, 3, 5, 2, .greedy),      p(18, 17, 18, 5, 5, 2, .greedy),
        p(18, 18, 19, 3, 5, 4, .lazy),        p(18, 18, 19, 4, 4, 4, .lazy),
        p(18, 18, 19, 4, 4, 8, .lazy2),       p(18, 18, 19, 5, 4, 8, .lazy2),
        p(18, 18, 19, 6, 4, 8, .lazy2),       p(18, 18, 19, 5, 4, 12, .btlazy2),
        p(18, 19, 19, 7, 4, 12, .btlazy2),    p(18, 18, 19, 4, 4, 16, .btopt),
        p(18, 18, 19, 4, 3, 32, .btopt),      p(18, 18, 19, 6, 3, 128, .btopt),
        p(18, 19, 19, 6, 3, 128, .btultra),   p(18, 19, 19, 8, 3, 256, .btultra),
        p(18, 19, 19, 6, 3, 128, .btultra2),  p(18, 19, 19, 8, 3, 256, .btultra2),
        p(18, 19, 19, 10, 3, 512, .btultra2), p(18, 19, 19, 12, 3, 512, .btultra2),
        p(18, 19, 19, 13, 3, 999, .btultra2),
    },
    .{ // srcSize <= 128 KB
        p(17, 12, 12, 1, 5, 1, .fast),        p(17, 12, 13, 1, 6, 0, .fast),
        p(17, 13, 15, 1, 5, 0, .fast),        p(17, 15, 16, 2, 5, 0, .dfast),
        p(17, 17, 17, 2, 4, 0, .dfast),       p(17, 16, 17, 3, 4, 2, .greedy),
        p(17, 16, 17, 3, 4, 4, .lazy),        p(17, 16, 17, 3, 4, 8, .lazy2),
        p(17, 16, 17, 4, 4, 8, .lazy2),       p(17, 16, 17, 5, 4, 8, .lazy2),
        p(17, 16, 17, 6, 4, 8, .lazy2),       p(17, 17, 17, 5, 4, 8, .btlazy2),
        p(17, 18, 17, 7, 4, 12, .btlazy2),    p(17, 18, 17, 3, 4, 12, .btopt),
        p(17, 18, 17, 4, 3, 32, .btopt),      p(17, 18, 17, 6, 3, 256, .btopt),
        p(17, 18, 17, 6, 3, 128, .btultra),   p(17, 18, 17, 8, 3, 256, .btultra),
        p(17, 18, 17, 10, 3, 512, .btultra),  p(17, 18, 17, 5, 3, 256, .btultra2),
        p(17, 18, 17, 7, 3, 512, .btultra2),  p(17, 18, 17, 9, 3, 512, .btultra2),
        p(17, 18, 17, 11, 3, 999, .btultra2),
    },
    .{ // srcSize <= 16 KB
        p(14, 12, 13, 1, 5, 1, .fast),        p(14, 14, 15, 1, 5, 0, .fast),
        p(14, 14, 15, 1, 4, 0, .fast),        p(14, 14, 15, 2, 4, 0, .dfast),
        p(14, 14, 14, 4, 4, 2, .greedy),      p(14, 14, 14, 3, 4, 4, .lazy),
        p(14, 14, 14, 4, 4, 8, .lazy2),       p(14, 14, 14, 6, 4, 8, .lazy2),
        p(14, 14, 14, 8, 4, 8, .lazy2),       p(14, 15, 14, 5, 4, 8, .btlazy2),
        p(14, 15, 14, 9, 4, 8, .btlazy2),     p(14, 15, 14, 3, 4, 12, .btopt),
        p(14, 15, 14, 4, 3, 24, .btopt),      p(14, 15, 14, 5, 3, 32, .btultra),
        p(14, 15, 15, 6, 3, 64, .btultra),    p(14, 15, 15, 7, 3, 256, .btultra),
        p(14, 15, 15, 5, 3, 48, .btultra2),   p(14, 15, 15, 6, 3, 128, .btultra2),
        p(14, 15, 15, 7, 3, 256, .btultra2),  p(14, 15, 15, 8, 3, 256, .btultra2),
        p(14, 15, 15, 8, 3, 512, .btultra2),  p(14, 15, 15, 9, 3, 512, .btultra2),
        p(14, 15, 15, 10, 3, 999, .btultra2),
    },
};

pub const content_size_unknown: u64 = std.math.maxInt(u64);

fn highbit32(v: u32) u32 {
    return 31 - @as(u32, @clz(v));
}

pub fn cycleLog(hash_log: u32, strat: Strategy) u32 {
    const bt_scale: u32 = @intFromBool(strat.atLeast(.btlazy2));
    return hash_log - bt_scale;
}

pub fn rowMatchFinderSupported(strat: Strategy) bool {
    return strat.atLeast(.greedy) and !strat.atLeast(.btlazy2);
}

/// Whether the row-based match finder serves these parameters
/// (`ZSTD_resolveRowMatchFinderMode` with the automatic choice).
pub fn useRowMatchFinder(cp: CParams) bool {
    return rowMatchFinderSupported(cp.strategy) and cp.window_log > 14;
}

pub fn useBlockSplitter(cp: CParams) bool {
    return cp.strategy.atLeast(.btopt) and cp.window_log >= 17;
}

pub fn useLdm(cp: CParams) bool {
    return cp.strategy.atLeast(.btopt) and cp.window_log >= 27;
}

/// Shrinks the parameters for a source of `src_size` bytes, or of unknown
/// size, without a dictionary.
pub fn adjust(cp_in: CParams, src_size: u64) CParams {
    var cp = cp_in;
    const max_window_resize: u64 = @as(u64, 1) << (windowlog_max - 1);
    if (src_size <= max_window_resize) {
        const t_size: u32 = @intCast(src_size);
        const hash_size_min: u32 = 1 << hashlog_min;
        const src_log: u32 = if (t_size < hash_size_min) hashlog_min else highbit32(t_size - 1) + 1;
        if (cp.window_log > src_log) cp.window_log = src_log;
    }
    if (src_size != content_size_unknown) {
        const dict_and_window_log = cp.window_log;
        const cl = cycleLog(cp.chain_log, cp.strategy);
        if (cp.hash_log > dict_and_window_log + 1) cp.hash_log = dict_and_window_log + 1;
        if (cl > dict_and_window_log) cp.chain_log -= (cl - dict_and_window_log);
    }
    if (cp.window_log < windowlog_absolutemin) cp.window_log = windowlog_absolutemin;
    if (rowMatchFinderSupported(cp.strategy)) {
        const row_log = std.math.clamp(cp.search_log, 4, 6);
        const max_hash_log = (32 - row_hash_tag_bits) + row_log;
        if (cp.hash_log > max_hash_log) cp.hash_log = max_hash_log;
    }
    return cp;
}

/// The parameters of a level for a source of `src_size` bytes
/// (`ZSTD_getCParams_internal` followed by the adjustment of
/// `ZSTD_getCParamsFromCCtxParams`).
pub fn forLevel(level: i32, src_size: u64) CParams {
    return adjust(forLevelUnadjusted(level, src_size), src_size);
}

/// The parameters of a level after the adjustment that reading the table
/// applies (`ZSTD_getCParams_internal`).
pub fn forLevelUnadjusted(level: i32, src_size: u64) CParams {
    const r_size = src_size;
    const kb: u64 = 1024;
    const table_id: usize = @as(usize, @intFromBool(r_size <= 256 * kb)) + @intFromBool(r_size <= 128 * kb) + @intFromBool(r_size <= 16 * kb);
    const row: usize = if (level == 0) default_clevel else if (level < 0) 0 else if (level > max_clevel) max_clevel else @intCast(level);
    var cp = default_cparameters[table_id][row];
    if (level < 0) {
        const clamped = @max(min_clevel, level);
        cp.target_length = @intCast(-clamped);
    }
    return adjust(cp, src_size);
}
