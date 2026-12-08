//! The block splitter that runs after the match finder at the strategies
//! from btopt up (Zstandard 1.5.7, `ZSTD_compressBlock_splitBlock`). It
//! estimates the compressed size of the sequences of a block and of its
//! two halves, recurses into the halves while they are smaller together,
//! and writes each partition as a block of its own.

const std = @import("std");
const entropy = @import("entropy.zig");
const sequences = @import("sequences.zig");
const params = @import("params.zig");

const SeqStore = sequences.SeqStore;
const EntropyTables = sequences.EntropyTables;
const HufTables = sequences.HufTables;
const FseTables = sequences.FseTables;
const EncodingType = sequences.EncodingType;
const Strategy = params.Strategy;

pub const min_sequences_block_splitting = 300;
pub const max_nb_block_splits = 196;
const max_huf_header_size = 128;
const max_fse_headers_size = ((sequences.max_ml + 1) * sequences.ml_fse_log + (sequences.max_ll + 1) * sequences.ll_fse_log + (sequences.max_off + 1) * sequences.off_fse_log + 7) / 8;

/// A Zstandard error code as the reference library returns it in a
/// `size_t`, for the comparisons that read one as a size.
fn errorCode(e: entropy.Error) usize {
    const code: usize = switch (e) {
        error.Generic => 1,
        error.TableLogTooLarge => 44,
        error.DstSizeTooSmall => 70,
    };
    return 0 -% code;
}

fn isError(v: usize) bool {
    return v > 0 -% @as(usize, 120);
}

/// The bytes of literals that the sequences of `ss` carry, without the
/// literals after the last sequence.
pub fn countLiterals(ss: *const SeqStore) usize {
    var n: usize = 0;
    for (ss.sequences[0..ss.nb_seq], 0..) |sq, i| {
        n += sq.lit_length;
        if (i == ss.long_length_pos and ss.long_length_type == .literal_length) n += 0x10000;
    }
    return n;
}

pub fn countMatches(ss: *const SeqStore) usize {
    var n: usize = 0;
    for (ss.sequences[0..ss.nb_seq], 0..) |sq, i| {
        n += @as(usize, sq.ml_base) + sequences.minmatch;
        if (i == ss.long_length_pos and ss.long_length_type == .match_length) n += 0x10000;
    }
    return n;
}

/// The sequences `[start, end)` of `orig` as a store of their own, sharing
/// its buffers (`ZSTD_deriveSeqStoreChunk`). A chunk that reaches the end
/// keeps the literals after the last sequence.
pub fn deriveChunk(orig: *const SeqStore, start: usize, end: usize) SeqStore {
    var r = orig.*;
    var lit_start: usize = 0;
    if (start > 0) {
        r.nb_seq = start;
        lit_start = countLiterals(&r);
    }
    if (orig.long_length_type != .none) {
        if (orig.long_length_pos < start or orig.long_length_pos > end) {
            r.long_length_type = .none;
        } else {
            r.long_length_pos -= @intCast(start);
        }
    }
    r.sequences = orig.sequences[start..];
    r.nb_seq = end - start;
    r.lit = orig.lit[lit_start..];
    r.nb_lit = if (end == orig.nb_seq) orig.nb_lit - lit_start else countLiterals(&r);
    r.ll_code = orig.ll_code[start..];
    r.ml_code = orig.ml_code[start..];
    r.of_code = orig.of_code[start..];
    return r;
}

pub const Env = struct {
    prev: *const EntropyTables,
    next: *EntropyTables,
    strategy: Strategy,
    disable_literal_compression: bool,
};

const HufMeta = struct { h_type: EncodingType, des_size: usize };

/// `ZSTD_buildBlockEntropyStats_literals`. Returns null for an error.
fn literalsStats(src: []const u8, prev: *const HufTables, next: *HufTables, disabled: bool, flags: entropy.HufFlags) ?HufMeta {
    next.* = prev.*;
    if (disabled) return .{ .h_type = .basic, .des_size = 0 };
    const min_lit_size: usize = if (prev.repeat == .valid) 6 else 63;
    if (src.len <= min_lit_size) return .{ .h_type = .basic, .des_size = 0 };
    var count: [256]u32 = undefined;
    var max_symbol: u32 = 255;
    const largest = entropy.histCount(&count, &max_symbol, src);
    if (largest == src.len) return .{ .h_type = .rle, .des_size = 0 };
    if (largest <= (src.len >> 7) + 4) return .{ .h_type = .basic, .des_size = 0 };

    var repeat = prev.repeat;
    if (repeat == .check and !prev.ctable.validate(&count, max_symbol)) repeat = .none;
    next.ctable = .{};
    var huff_log = entropy.hufOptimalTableLog(11, src.len, max_symbol, &next.ctable, &count, flags);
    huff_log = entropy.hufBuildCTable(&next.ctable, &count, max_symbol, huff_log) catch return null;
    const new_size = next.ctable.estimateCompressedSize(&count, max_symbol);
    var buf: [max_huf_header_size]u8 = undefined;
    const h_size = entropy.hufWriteCTable(&buf, &next.ctable, max_symbol, huff_log) catch |e| errorCode(e);
    if (repeat != .none) {
        const old_size = prev.ctable.estimateCompressedSize(&count, max_symbol);
        if (old_size < src.len and (old_size <= h_size +% new_size or h_size +% 12 >= src.len)) {
            next.* = prev.*;
            return .{ .h_type = .repeat, .des_size = 0 };
        }
    }
    if (new_size +% h_size >= src.len) {
        next.* = prev.*;
        return .{ .h_type = .basic, .des_size = 0 };
    }
    next.repeat = .check;
    if (isError(h_size)) return null;
    return .{ .h_type = .compressed, .des_size = h_size };
}

fn estimateLiterals(lits: []const u8, huf: *const HufTables, meta: HufMeta, write_entropy: bool) usize {
    switch (meta.h_type) {
        .basic => return lits.len,
        .rle => return 1,
        .compressed, .repeat => {
            const header: usize = 3 + @as(usize, @intFromBool(lits.len >= 1024)) + @intFromBool(lits.len >= 16 * 1024);
            var count: [256]u32 = undefined;
            var max_symbol: u32 = 255;
            _ = entropy.histCount(&count, &max_symbol, lits);
            var est = huf.ctable.estimateCompressedSize(&count, max_symbol);
            if (write_entropy) est += meta.des_size;
            if (lits.len >= 256) est += 6;
            return est + header;
        },
    }
}

fn estimateSymbolType(comptime T: type, typ: EncodingType, codes: []const u8, max_code: u32, ct: *const T, additional_bits: ?[]const u8, default_norm: []const i16, default_norm_log: u32) usize {
    var count: [sequences.max_seq + 1]u32 = undefined;
    var max = max_code;
    _ = entropy.histCount(&count, &max, codes);
    var bits: usize = switch (typ) {
        .basic => sequences.crossEntropyCost(default_norm, default_norm_log, &count, max),
        .rle => 0,
        .compressed, .repeat => sequences.fseBitCost(T, ct, &count, max),
    };
    if (isError(bits)) return codes.len * 10;
    if (additional_bits) |ab| {
        for (codes) |c| bits += ab[c];
    } else {
        for (codes) |c| bits += c;
    }
    return bits >> 3;
}

/// `ZSTD_buildEntropyStatisticsAndEstimateSubBlockSize`: the estimated
/// size of `ss` as one block, or null when the estimate fails. It leaves
/// its tables in `env.next`, which the real compression overwrites.
pub fn estimateSubBlockSize(env: Env, ss: *SeqStore) ?usize {
    const flags: entropy.HufFlags = .{ .optimal_depth = @backingInt(env.strategy) >= @backingInt(Strategy.btultra) };
    const lits = ss.lit[0..ss.nb_lit];
    const huf = literalsStats(lits, &env.prev.huf, &env.next.huf, env.disable_literal_compression, flags) orelse return null;

    const nb_seq = ss.nb_seq;
    var ll_type: EncodingType = .basic;
    var of_type: EncodingType = .basic;
    var ml_type: EncodingType = .basic;
    var fse_tables_size: usize = 0;
    if (nb_seq != 0) {
        var buf: [max_fse_headers_size]u8 = undefined;
        const stats = sequences.buildSequencesStatistics(ss, &env.prev.fse, &env.next.fse, &buf, env.strategy) catch return null;
        ll_type = stats.ll_type;
        of_type = stats.of_type;
        ml_type = stats.ml_type;
        fse_tables_size = stats.size;
    } else {
        env.next.fse.ll_repeat = .none;
        env.next.fse.off_repeat = .none;
        env.next.fse.ml_repeat = .none;
    }

    const lit_size = estimateLiterals(lits, &env.next.huf, huf, huf.h_type == .compressed);
    const fse = &env.next.fse;
    var seq_size: usize = 1 + 1 + @as(usize, @intFromBool(nb_seq >= 128)) + @intFromBool(nb_seq >= sequences.longnbseq);
    seq_size += estimateSymbolType(sequences.OffTable, of_type, ss.of_code[0..nb_seq], sequences.max_off, &fse.off, null, &sequences.of_default_norm, sequences.of_default_norm_log);
    seq_size += estimateSymbolType(sequences.LlTable, ll_type, ss.ll_code[0..nb_seq], sequences.max_ll, &fse.ll, &sequences.ll_bits, &sequences.ll_default_norm, sequences.ll_default_norm_log);
    seq_size += estimateSymbolType(sequences.MlTable, ml_type, ss.ml_code[0..nb_seq], sequences.max_ml, &fse.ml, &sequences.ml_bits, &sequences.ml_default_norm, sequences.ml_default_norm_log);
    seq_size += fse_tables_size;
    const total = seq_size + lit_size + 3;
    if (isError(total)) return null;
    return total;
}

const Splits = struct {
    locations: *[max_nb_block_splits + 1]u32,
    idx: usize = 0,
};

fn deriveSplitsHelper(splits: *Splits, start: usize, end: usize, env: Env, orig: *const SeqStore) void {
    if (end - start < min_sequences_block_splitting or splits.idx >= max_nb_block_splits) return;
    const mid = (start + end) / 2;
    var full = deriveChunk(orig, start, end);
    var first = deriveChunk(orig, start, mid);
    var second = deriveChunk(orig, mid, end);
    const est_full = estimateSubBlockSize(env, &full);
    const est_first = estimateSubBlockSize(env, &first);
    const est_second = estimateSubBlockSize(env, &second);
    if (est_full == null or est_first == null or est_second == null) return;
    if (est_first.? + est_second.? < est_full.?) {
        deriveSplitsHelper(splits, start, mid, env, orig);
        splits.locations[splits.idx] = @intCast(mid);
        splits.idx += 1;
        deriveSplitsHelper(splits, mid, end, env, orig);
    }
}

/// Fills `partitions` with the indices where the block splits, ending
/// with `nb_seq`, and returns the number of splits.
pub fn deriveSplits(env: Env, orig: *const SeqStore, partitions: *[max_nb_block_splits + 1]u32) usize {
    const nb_seq = orig.nb_seq;
    if (nb_seq <= 4) return 0;
    var splits: Splits = .{ .locations = partitions };
    deriveSplitsHelper(&splits, 0, nb_seq, env, orig);
    partitions[splits.idx] = @intCast(nb_seq);
    return splits.idx;
}

fn resolveRepcodeToRawOffset(rep: *const [3]u32, off_base: u32, ll0: bool) u32 {
    const adjusted = off_base - 1 + @intFromBool(ll0);
    if (adjusted == sequences.rep_num) return rep[0] -% 1;
    return rep[adjusted];
}

/// `ZSTD_seqStore_resolveOffCodes`: replaces each repeat code that the
/// decoder would resolve differently, after a partition stored raw or as
/// one repeated byte, by the offset it stands for.
pub fn resolveOffCodes(d_rep: *[3]u32, c_rep: *[3]u32, ss: *SeqStore) void {
    const nb_seq = ss.nb_seq;
    const long_lit_idx = if (ss.long_length_type == .literal_length) ss.long_length_pos else nb_seq;
    for (ss.sequences[0..nb_seq], 0..) |*sq, idx| {
        const ll0 = sq.lit_length == 0 and idx != long_lit_idx;
        const off_base = sq.off_base;
        if (!sequences.offBaseIsOffset(off_base)) {
            const d_raw = resolveRepcodeToRawOffset(d_rep, off_base, ll0);
            const c_raw = resolveRepcodeToRawOffset(c_rep, off_base, ll0);
            if (d_raw != c_raw) sq.off_base = sequences.offsetToOffBase(c_raw);
        }
        sequences.updateRep(d_rep, sq.off_base, ll0);
        sequences.updateRep(c_rep, off_base, ll0);
    }
}
