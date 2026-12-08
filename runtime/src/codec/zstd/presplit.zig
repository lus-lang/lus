//! The block pre-splitter, which picks where a full 128 KB block ends by
//! comparing byte statistics of its parts (Zstandard 1.5.7,
//! `zstd_preSplit.c`).

const std = @import("std");

const threshold_penalty_rate = 16;
const threshold_base = threshold_penalty_rate - 2;
const threshold_penalty = 3;
const hashlog_max = 10;
const hashtable_size = 1 << hashlog_max;
const knuth: u32 = 0x9e3779b9;
const chunk_size = 8 << 10;
const segment_size = 512;

const Fingerprint = struct {
    events: [hashtable_size]u32 = @splat(0),
    nb_events: usize = 0,
};

inline fn hash2(p: []const u8, hash_log: u5) u32 {
    if (hash_log == 8) return p[0];
    return (@as(u32, std.mem.readInt(u16, p[0..2], .little)) *% knuth) >> (31 - hash_log + 1);
}

fn recordFingerprint(fp: *Fingerprint, src: []const u8, sampling_rate: usize, hash_log: u5) void {
    @memset(fp.events[0 .. @as(usize, 1) << hash_log], 0);
    fp.nb_events = 0;
    const limit = src.len - 2 + 1;
    var n: usize = 0;
    while (n < limit) : (n += sampling_rate) fp.events[hash2(src[n..], hash_log)] += 1;
    fp.nb_events += limit / sampling_rate;
}

fn abs64(v: i64) u64 {
    return @abs(v);
}

fn fpDistance(a: *const Fingerprint, b: *const Fingerprint, hash_log: u5) u64 {
    var distance: u64 = 0;
    for (0..@as(usize, 1) << hash_log) |n| {
        const x = @as(i64, a.events[n]) * @as(i64, @intCast(b.nb_events)) - @as(i64, b.events[n]) * @as(i64, @intCast(a.nb_events));
        distance +%= abs64(x);
    }
    return distance;
}

fn compareFingerprints(ref: *const Fingerprint, new: *const Fingerprint, penalty: u32, hash_log: u5) bool {
    const p50 = @as(u64, ref.nb_events) * @as(u64, new.nb_events);
    const deviation = fpDistance(ref, new, hash_log);
    const threshold = p50 * (threshold_base + penalty) / threshold_penalty_rate;
    return deviation >= threshold;
}

fn mergeEvents(acc: *Fingerprint, new: *const Fingerprint) void {
    for (&acc.events, new.events) |*a, b| a.* +%= b;
    acc.nb_events += new.nb_events;
}

fn histAdd(events: []u32, src: []const u8) void {
    for (src) |b| events[b] += 1;
}

const Stats = struct {
    past: Fingerprint = .{},
    new: Fingerprint = .{},
    middle: Fingerprint = .{},
};

fn splitByChunks(block: []const u8, level: usize, stats: *Stats) usize {
    const rates = [4]usize{ 43, 11, 5, 1 };
    const hash_params = [4]u5{ 8, 9, 10, 10 };
    const rate = rates[level];
    const hl = hash_params[level];
    stats.* = .{};
    var penalty: u32 = threshold_penalty;
    recordFingerprint(&stats.past, block[0..chunk_size], rate, hl);
    var pos: usize = chunk_size;
    while (pos <= block.len - chunk_size) : (pos += chunk_size) {
        recordFingerprint(&stats.new, block[pos..][0..chunk_size], rate, hl);
        if (compareFingerprints(&stats.past, &stats.new, penalty, hl)) return pos;
        mergeEvents(&stats.past, &stats.new);
        if (penalty > 0) penalty -= 1;
    }
    return block.len;
}

fn splitFromBorders(block: []const u8, stats: *Stats) usize {
    stats.* = .{};
    histAdd(&stats.past.events, block[0..segment_size]);
    histAdd(&stats.new.events, block[block.len - segment_size ..]);
    stats.past.nb_events = segment_size;
    stats.new.nb_events = segment_size;
    if (!compareFingerprints(&stats.past, &stats.new, 0, 8)) return block.len;
    histAdd(&stats.middle.events, block[block.len / 2 - segment_size / 2 ..][0..segment_size]);
    stats.middle.nb_events = segment_size;
    const from_begin = fpDistance(&stats.past, &stats.middle, 8);
    const from_end = fpDistance(&stats.new, &stats.middle, 8);
    const min_distance = segment_size * segment_size / 3;
    if (abs64(@as(i64, @bitCast(from_begin)) -% @as(i64, @bitCast(from_end))) < min_distance) return 64 * 1024;
    return if (from_begin > from_end) 32 * 1024 else 96 * 1024;
}

/// `ZSTD_splitBlock`: the size of the first block to cut from `block`,
/// which holds at least 128 KB. Level 0 compares the borders, levels 1 to
/// 4 compare chunks of 8 KB with a finer sampling at each level.
pub fn splitBlock(block: []const u8, level: usize, stats: *Stats) usize {
    if (level == 0) return splitFromBorders(block, stats);
    return splitByChunks(block, level - 1, stats);
}

pub const Workspace = Stats;
