//! The sequence store and the entropy stage of a compressed block: the
//! literals section and the sequences section, with the choice of an
//! encoding type for each code table (Zstandard 1.5.7,
//! `zstd_compress_sequences.c` and `zstd_compress_literals.c`).

const std = @import("std");
const entropy = @import("entropy.zig");
const params = @import("params.zig");

const Strategy = params.Strategy;
const BitWriter = entropy.BitWriter;
const FseState = entropy.FseState;

pub const minmatch = 3;
pub const max_ll = 35;
pub const max_ml = 52;
pub const max_off = 31;
pub const default_max_off = 28;
pub const max_seq = 52;
pub const ll_fse_log = 9;
pub const ml_fse_log = 9;
pub const off_fse_log = 8;
pub const rep_num = 3;
pub const longnbseq = 0x7F00;
pub const block_size_max = 128 * 1024;
pub const wildcopy_overlength = 32;

pub const LlTable = entropy.FseCTable(ll_fse_log, max_ll);
pub const MlTable = entropy.FseCTable(ml_fse_log, max_ml);
pub const OffTable = entropy.FseCTable(off_fse_log, max_off);

pub const ll_bits = [max_ll + 1]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 3, 3, 4, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16 };
pub const ml_bits = [max_ml + 1]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 3, 3, 4, 4, 5, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16 };
pub const ll_default_norm = [max_ll + 1]i16{ 4, 3, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 1, 1, 1, 2, 2, 2, 2, 2, 2, 2, 2, 2, 3, 2, 1, 1, 1, 1, 1, -1, -1, -1, -1 };
pub const ml_default_norm = [max_ml + 1]i16{ 1, 4, 3, 2, 2, 2, 2, 2, 2, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, -1, -1, -1, -1, -1, -1, -1 };
pub const of_default_norm = [default_max_off + 1]i16{ 1, 1, 1, 1, 1, 1, 2, 2, 2, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, -1, -1, -1, -1, -1 };
pub const ll_default_norm_log = 6;
pub const ml_default_norm_log = 6;
pub const of_default_norm_log = 5;

const ll_code_table = [64]u8{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 16, 17, 17, 18, 18, 19, 19, 20, 20, 20, 20, 21, 21, 21, 21, 22, 22, 22, 22, 22, 22, 22, 22, 23, 23, 23, 23, 23, 23, 23, 23, 24, 24, 24, 24, 24, 24, 24, 24, 24, 24, 24, 24, 24, 24, 24, 24 };
const ml_code_table = [128]u8{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31, 32, 32, 33, 33, 34, 34, 35, 35, 36, 36, 36, 36, 37, 37, 37, 37, 38, 38, 38, 38, 38, 38, 38, 38, 39, 39, 39, 39, 39, 39, 39, 39, 40, 40, 40, 40, 40, 40, 40, 40, 40, 40, 40, 40, 40, 40, 40, 40, 41, 41, 41, 41, 41, 41, 41, 41, 41, 41, 41, 41, 41, 41, 41, 41, 42, 42, 42, 42, 42, 42, 42, 42, 42, 42, 42, 42, 42, 42, 42, 42, 42, 42, 42, 42, 42, 42, 42, 42, 42, 42, 42, 42, 42, 42, 42, 42 };

pub inline fn llCode(lit_length: u32) u32 {
    return if (lit_length > 63) entropy.highbit32(lit_length) + 19 else ll_code_table[lit_length];
}

pub inline fn mlCode(ml_base: u32) u32 {
    return if (ml_base > 127) entropy.highbit32(ml_base) + 36 else ml_code_table[ml_base];
}

pub const EncodingType = enum(u2) { basic = 0, rle = 1, compressed = 2, repeat = 3 };

pub const FseRepeat = enum { none, check, valid };

/// One sequence. `off_base` is the offset plus 3, or a repeat code 1 to 3.
pub const SeqDef = struct {
    off_base: u32,
    lit_length: u16,
    ml_base: u16,
};

pub const LongLengthType = enum { none, literal_length, match_length };

pub inline fn offsetToOffBase(o: u32) u32 {
    return o + rep_num;
}
pub inline fn offBaseIsOffset(o: u32) bool {
    return o > rep_num;
}

/// Updates the repeat offsets after a sequence (`ZSTD_updateRep`).
pub inline fn updateRep(rep: *[3]u32, off_base: u32, ll0: bool) void {
    if (offBaseIsOffset(off_base)) {
        rep[2] = rep[1];
        rep[1] = rep[0];
        rep[0] = off_base - rep_num;
    } else {
        const rep_code = off_base - 1 + @intFromBool(ll0);
        if (rep_code > 0) {
            const current_offset = if (rep_code == rep_num) rep[0] - 1 else rep[rep_code];
            rep[2] = if (rep_code >= 2) rep[1] else rep[2];
            rep[1] = rep[0];
            rep[0] = current_offset;
        }
    }
}

pub inline fn newRep(rep: [3]u32, off_base: u32, ll0: bool) [3]u32 {
    var r = rep;
    updateRep(&r, off_base, ll0);
    return r;
}

pub const SeqStore = struct {
    sequences: []SeqDef,
    nb_seq: usize = 0,
    lit: []u8,
    nb_lit: usize = 0,
    ll_code: []u8,
    ml_code: []u8,
    of_code: []u8,
    long_length_type: LongLengthType = .none,
    long_length_pos: u32 = 0,

    pub fn init(gpa: std.mem.Allocator, max_nb_seq: usize, max_nb_lit: usize) !SeqStore {
        const seq_buf = try gpa.alloc(SeqDef, max_nb_seq);
        errdefer gpa.free(seq_buf);
        const lit = try gpa.alloc(u8, max_nb_lit + wildcopy_overlength);
        errdefer gpa.free(lit);
        const codes = try gpa.alloc(u8, max_nb_seq * 3);
        return .{
            .sequences = seq_buf,
            .lit = lit,
            .ll_code = codes[0..max_nb_seq],
            .ml_code = codes[max_nb_seq .. 2 * max_nb_seq],
            .of_code = codes[2 * max_nb_seq ..],
        };
    }

    pub fn deinit(s: *SeqStore, gpa: std.mem.Allocator) void {
        gpa.free(s.sequences);
        gpa.free(s.lit);
        gpa.free(s.ll_code.ptr[0 .. s.ll_code.len * 3]);
    }

    pub fn reset(s: *SeqStore) void {
        s.nb_seq = 0;
        s.nb_lit = 0;
        s.long_length_type = .none;
    }

    pub fn literals(s: *const SeqStore) []const u8 {
        return s.lit[0..s.nb_lit];
    }

    pub fn seqs(s: *const SeqStore) []const SeqDef {
        return s.sequences[0..s.nb_seq];
    }

    /// Stores a sequence without copying its literals.
    pub inline fn storeSeqOnly(s: *SeqStore, lit_length: usize, off_base: u32, match_length: usize) void {
        if (lit_length > 0xFFFF) {
            s.long_length_type = .literal_length;
            s.long_length_pos = @intCast(s.nb_seq);
        }
        const ml_base = match_length - minmatch;
        if (ml_base > 0xFFFF) {
            s.long_length_type = .match_length;
            s.long_length_pos = @intCast(s.nb_seq);
        }
        s.sequences[s.nb_seq] = .{
            .lit_length = @truncate(lit_length),
            .off_base = off_base,
            .ml_base = @truncate(ml_base),
        };
        s.nb_seq += 1;
    }

    /// Stores a sequence and copies its literals.
    pub inline fn storeSeq(s: *SeqStore, lits: []const u8, off_base: u32, match_length: usize) void {
        @memcpy(s.lit[s.nb_lit..][0..lits.len], lits);
        s.nb_lit += lits.len;
        s.storeSeqOnly(lits.len, off_base, match_length);
    }

    pub fn storeLastLiterals(s: *SeqStore, lits: []const u8) void {
        @memcpy(s.lit[s.nb_lit..][0..lits.len], lits);
        s.nb_lit += lits.len;
    }

    /// The literal and match lengths of sequence `i`, with the long
    /// length restored.
    pub fn lengths(s: *const SeqStore, i: usize) struct { lit: u32, match: u32 } {
        var ll: u32 = s.sequences[i].lit_length;
        var ml: u32 = @as(u32, s.sequences[i].ml_base) + minmatch;
        if (s.long_length_pos == i) {
            if (s.long_length_type == .literal_length) ll += 0x10000;
            if (s.long_length_type == .match_length) ml += 0x10000;
        }
        return .{ .lit = ll, .match = ml };
    }

    pub fn seqToCodes(s: *SeqStore) void {
        for (s.sequences[0..s.nb_seq], 0..) |sq, u| {
            s.ll_code[u] = @intCast(llCode(sq.lit_length));
            s.of_code[u] = @intCast(entropy.highbit32(sq.off_base));
            s.ml_code[u] = @intCast(mlCode(sq.ml_base));
        }
        if (s.long_length_type == .literal_length) s.ll_code[s.long_length_pos] = max_ll;
        if (s.long_length_type == .match_length) s.ml_code[s.long_length_pos] = max_ml;
    }
};

pub const HufTables = struct {
    ctable: entropy.HufCTable = .{},
    repeat: entropy.HufRepeat = .none,
};

pub const FseTables = struct {
    off: OffTable = .{},
    ml: MlTable = .{},
    ll: LlTable = .{},
    off_repeat: FseRepeat = .none,
    ml_repeat: FseRepeat = .none,
    ll_repeat: FseRepeat = .none,
};

pub const EntropyTables = struct {
    huf: HufTables = .{},
    fse: FseTables = .{},
};

pub const BlockState = struct {
    entropy: EntropyTables = .{},
    rep: [3]u32 = .{ 1, 4, 8 },
};

// ---------------------------------------------------------------------
// Literals

pub fn minGain(src_size: usize, strat: Strategy) usize {
    const s = @backingInt(strat);
    const minlog: std.math.Log2Int(usize) = if (s >= @backingInt(Strategy.btultra)) @intCast(s - 1) else 6;
    return (src_size >> minlog) + 2;
}

pub fn noCompressLiterals(dst: []u8, src: []const u8) error{ DstSizeTooSmall, Generic, TableLogTooLarge }!usize {
    const fl_size: usize = 1 + @as(usize, @intFromBool(src.len > 31)) + @intFromBool(src.len > 4095);
    if (src.len + fl_size > dst.len) return error.DstSizeTooSmall;
    const n: u32 = @intCast(src.len);
    switch (fl_size) {
        1 => dst[0] = @truncate(n << 3),
        2 => std.mem.writeInt(u16, dst[0..2], @truncate((1 << 2) + (n << 4)), .little),
        else => {
            std.mem.writeInt(u24, dst[0..3], @truncate((3 << 2) + (n << 4)), .little);
        },
    }
    @memcpy(dst[fl_size..][0..src.len], src);
    return src.len + fl_size;
}

fn compressRleLiteralsBlock(dst: []u8, src: []const u8) usize {
    const fl_size: usize = 1 + @as(usize, @intFromBool(src.len > 31)) + @intFromBool(src.len > 4095);
    const n: u32 = @intCast(src.len);
    switch (fl_size) {
        1 => dst[0] = @truncate(1 + (n << 3)),
        2 => std.mem.writeInt(u16, dst[0..2], @truncate(1 + (1 << 2) + (n << 4)), .little),
        else => std.mem.writeInt(u24, dst[0..3], @truncate(1 + (3 << 2) + (n << 4)), .little),
    }
    dst[fl_size] = src[0];
    return fl_size + 1;
}

fn allBytesIdentical(src: []const u8) bool {
    for (src[1..]) |b| if (b != src[0]) return false;
    return true;
}

fn minLiteralsToCompress(strat: Strategy, repeat: entropy.HufRepeat) usize {
    const shift: std.math.Log2Int(usize) = @intCast(@min(9 - @as(u32, @backingInt(strat)), 3));
    return if (repeat == .valid) 6 else @as(usize, 8) << shift;
}

pub fn compressLiterals(dst: []u8, src: []const u8, prev: *const HufTables, next: *HufTables, strat: Strategy, disable_compression: bool, suspect_uncompressible: bool) error{ DstSizeTooSmall, Generic, TableLogTooLarge }!usize {
    const lh_size: usize = 3 + @as(usize, @intFromBool(src.len >= 1024)) + @intFromBool(src.len >= 16 * 1024);
    var single_stream = src.len < 256;
    var h_type: EncodingType = .compressed;
    next.* = prev.*;
    if (disable_compression) return noCompressLiterals(dst, src);
    if (src.len < minLiteralsToCompress(strat, prev.repeat)) return noCompressLiterals(dst, src);
    if (dst.len < lh_size + 1) return error.DstSizeTooSmall;

    var c_lit_size: usize = undefined;
    {
        var repeat = prev.repeat;
        const flags: entropy.HufFlags = .{
            .prefer_repeat = @backingInt(strat) < @backingInt(Strategy.lazy) and src.len <= 1024,
            .optimal_depth = @backingInt(strat) >= @backingInt(Strategy.btultra),
            .suspect_uncompressible = suspect_uncompressible,
        };
        if (repeat == .valid and lh_size == 3) single_stream = true;
        c_lit_size = entropy.hufCompress(dst[lh_size..], src, 255, 11, !single_stream, &next.ctable, &repeat, flags) catch 0;
        if (repeat != .none) h_type = .repeat;
    }
    {
        const min_gain = minGain(src.len, strat);
        if (c_lit_size == 0 or c_lit_size >= src.len - min_gain) {
            next.* = prev.*;
            return noCompressLiterals(dst, src);
        }
    }
    if (c_lit_size == 1) {
        if (src.len >= 8 or allBytesIdentical(src)) {
            next.* = prev.*;
            return compressRleLiteralsBlock(dst, src);
        }
    }
    if (h_type == .compressed) next.repeat = .check;

    const t: u32 = @backingInt(h_type);
    const n: u32 = @intCast(src.len);
    const c: u32 = @intCast(c_lit_size);
    switch (lh_size) {
        3 => std.mem.writeInt(u24, dst[0..3], @truncate(t + (@as(u32, @intFromBool(!single_stream)) << 2) + (n << 4) + (c << 14)), .little),
        4 => std.mem.writeInt(u32, dst[0..4], t + (2 << 2) + (n << 4) + (c << 18), .little),
        else => {
            std.mem.writeInt(u32, dst[0..4], t + (3 << 2) + (n << 4) + (c << 22), .little);
            dst[4] = @truncate(c >> 10);
        },
    }
    return lh_size + c_lit_size;
}

// ---------------------------------------------------------------------
// Encoding type selection

const k_inverse_probability_log256 = [256]u32{
    0,    2048, 1792, 1642, 1536, 1453, 1386, 1329, 1280, 1236, 1197, 1162,
    1130, 1100, 1073, 1047, 1024, 1001, 980,  960,  941,  923,  906,  889,
    874,  859,  844,  830,  817,  804,  791,  779,  768,  756,  745,  734,
    724,  714,  704,  694,  685,  676,  667,  658,  650,  642,  633,  626,
    618,  610,  603,  595,  588,  581,  574,  567,  561,  554,  548,  542,
    535,  529,  523,  517,  512,  506,  500,  495,  489,  484,  478,  473,
    468,  463,  458,  453,  448,  443,  438,  434,  429,  424,  420,  415,
    411,  407,  402,  398,  394,  390,  386,  382,  377,  373,  370,  366,
    362,  358,  354,  350,  347,  343,  339,  336,  332,  329,  325,  322,
    318,  315,  311,  308,  305,  302,  298,  295,  292,  289,  286,  282,
    279,  276,  273,  270,  267,  264,  261,  258,  256,  253,  250,  247,
    244,  241,  239,  236,  233,  230,  228,  225,  222,  220,  217,  215,
    212,  209,  207,  204,  202,  199,  197,  194,  192,  190,  187,  185,
    182,  180,  178,  175,  173,  171,  168,  166,  164,  162,  159,  157,
    155,  153,  151,  149,  146,  144,  142,  140,  138,  136,  134,  132,
    130,  128,  126,  123,  121,  119,  117,  115,  114,  112,  110,  108,
    106,  104,  102,  100,  98,   96,   94,   93,   91,   89,   87,   85,
    83,   82,   80,   78,   76,   74,   73,   71,   69,   67,   66,   64,
    62,   61,   59,   57,   55,   54,   52,   50,   49,   47,   46,   44,
    42,   41,   39,   37,   36,   34,   33,   31,   30,   28,   26,   25,
    23,   22,   20,   19,   17,   16,   14,   13,   11,   10,   8,    7,
    5,    4,    2,    1,
};

/// The cost a failed estimate reports, which compares above every real
/// cost, like the error codes of the reference.
const no_cost: usize = std.math.maxInt(usize);

fn useLowProbCount(nb_seq: usize) bool {
    return nb_seq >= 2048;
}

fn nCountCost(count: []const u32, max: u32, nb_seq: usize, fse_log: u32) usize {
    var wksp: [512]u8 = undefined;
    var norm: [max_seq + 1]i16 = undefined;
    const table_log = entropy.fseOptimalTableLog(fse_log, nb_seq, max);
    _ = entropy.fseNormalizeCount(&norm, table_log, count, nb_seq, max, useLowProbCount(nb_seq)) catch return no_cost;
    return entropy.fseWriteNCount(&wksp, &norm, max, table_log) catch no_cost;
}

fn entropyCost(count: []const u32, max: u32, total: usize) usize {
    var cost: u32 = 0;
    for (0..max + 1) |s| {
        var norm: u32 = @intCast((256 * @as(usize, count[s])) / total);
        if (count[s] != 0 and norm == 0) norm = 1;
        cost +%= count[s] *% k_inverse_probability_log256[norm];
    }
    return cost >> 8;
}

pub fn fseBitCost(comptime T: type, ct: *const T, count: []const u32, max: u32) usize {
    const accuracy_log = 8;
    var cost: usize = 0;
    if (ct.max_symbol_value < max) return no_cost;
    const table_log = ct.table_log;
    const bad_cost = (table_log + 1) << accuracy_log;
    for (0..max + 1) |s| {
        if (count[s] == 0) continue;
        const bit_cost = ct.bitCost(@intCast(s), accuracy_log);
        if (bit_cost >= bad_cost) return no_cost;
        cost += @as(usize, count[s]) * bit_cost;
    }
    return cost >> accuracy_log;
}

pub fn crossEntropyCost(norm: []const i16, accuracy_log: u32, count: []const u32, max: u32) usize {
    const shift: u5 = @intCast(8 - accuracy_log);
    var cost: usize = 0;
    for (0..max + 1) |s| {
        const norm_acc: u32 = if (norm[s] != -1) @intCast(norm[s]) else 1;
        const norm256 = norm_acc << shift;
        cost += @as(usize, count[s]) * k_inverse_probability_log256[norm256];
    }
    return cost >> 8;
}

fn selectEncodingType(comptime T: type, repeat: *FseRepeat, count: []const u32, max: u32, most_frequent: usize, nb_seq: usize, fse_log: u32, prev: *const T, default_norm: []const i16, default_norm_log: u32, default_allowed: bool, strat: Strategy) EncodingType {
    if (most_frequent == nb_seq) {
        repeat.* = .none;
        if (default_allowed and nb_seq <= 2) return .basic;
        return .rle;
    }
    const s = @backingInt(strat);
    if (s < @backingInt(Strategy.lazy)) {
        if (default_allowed) {
            const static_fse_nb_seq_max = 1000;
            const mult: usize = 10 - s;
            const dynamic_fse_nb_seq_min = ((@as(usize, 1) << @intCast(default_norm_log)) * mult) >> 3;
            if (repeat.* == .valid and nb_seq < static_fse_nb_seq_max) return .repeat;
            if (nb_seq < dynamic_fse_nb_seq_min or most_frequent < (nb_seq >> @intCast(default_norm_log - 1))) {
                repeat.* = .none;
                return .basic;
            }
        }
    } else {
        const basic_cost = if (default_allowed) crossEntropyCost(default_norm, default_norm_log, count, max) else no_cost;
        const repeat_cost = if (repeat.* != .none) fseBitCost(T, prev, count, max) else no_cost;
        const ncount_cost = nCountCost(count, max, nb_seq, fse_log);
        const compressed_cost = (ncount_cost << 3) + entropyCost(count, max, nb_seq);
        if (basic_cost <= repeat_cost and basic_cost <= compressed_cost) {
            repeat.* = .none;
            return .basic;
        }
        if (repeat_cost <= compressed_cost) return .repeat;
    }
    repeat.* = .check;
    return .compressed;
}

fn buildCTable(comptime T: type, dst: []u8, next: *T, fse_log: u32, typ: EncodingType, count: []u32, max: u32, code_table: []const u8, nb_seq: usize, default_norm: []const i16, default_norm_log: u32, default_max: u32, prev: *const T) error{ DstSizeTooSmall, Generic, TableLogTooLarge }!usize {
    switch (typ) {
        .rle => {
            next.buildRle(@intCast(max));
            if (dst.len == 0) return error.DstSizeTooSmall;
            dst[0] = code_table[0];
            return 1;
        },
        .repeat => {
            next.* = prev.*;
            return 0;
        },
        .basic => {
            try next.build(default_norm, default_max, default_norm_log);
            return 0;
        },
        .compressed => {
            var norm: [max_seq + 1]i16 = undefined;
            var nb_seq_1 = nb_seq;
            const table_log = entropy.fseOptimalTableLog(fse_log, nb_seq, max);
            if (count[code_table[nb_seq - 1]] > 1) {
                count[code_table[nb_seq - 1]] -= 1;
                nb_seq_1 -= 1;
            }
            _ = try entropy.fseNormalizeCount(&norm, table_log, count, nb_seq_1, max, useLowProbCount(nb_seq_1));
            const ncount_size = try entropy.fseWriteNCount(dst, &norm, max, table_log);
            try next.build(&norm, max, table_log);
            return ncount_size;
        },
    }
}

fn encodeSequences(dst: []u8, ml_t: *const MlTable, ml_codes: []const u8, of_t: *const OffTable, of_codes: []const u8, ll_t: *const LlTable, ll_codes: []const u8, seqs: []const SeqDef) error{ DstSizeTooSmall, Generic, TableLogTooLarge }!usize {
    var w = try BitWriter.init(dst);
    const last = seqs.len - 1;
    var s_ml = FseState.init2(MlTable, ml_t, ml_codes[last]);
    var s_of = FseState.init2(OffTable, of_t, of_codes[last]);
    var s_ll = FseState.init2(LlTable, ll_t, ll_codes[last]);
    w.put(seqs[last].lit_length, ll_bits[ll_codes[last]]);
    w.put(seqs[last].ml_base, ml_bits[ml_codes[last]]);
    w.put(seqs[last].off_base, of_codes[last]);
    w.flush();
    var n = last;
    while (n > 0) {
        n -= 1;
        const ll_c = ll_codes[n];
        const of_c = of_codes[n];
        const ml_c = ml_codes[n];
        s_of.encode(OffTable, of_t, &w, of_c);
        s_ml.encode(MlTable, ml_t, &w, ml_c);
        s_ll.encode(LlTable, ll_t, &w, ll_c);
        w.put(seqs[n].lit_length, ll_bits[ll_c]);
        w.put(seqs[n].ml_base, ml_bits[ml_c]);
        w.put(seqs[n].off_base, of_c);
    }
    s_ml.flushState(&w);
    s_of.flushState(&w);
    s_ll.flushState(&w);
    const size = w.close();
    if (size == 0) return error.DstSizeTooSmall;
    return size;
}

pub const SeqStats = struct {
    ll_type: EncodingType,
    of_type: EncodingType,
    ml_type: EncodingType,
    size: usize,
    last_count_size: usize,
};

pub fn buildSequencesStatistics(ss: *SeqStore, prev: *const FseTables, next: *FseTables, dst: []u8, strat: Strategy) error{ DstSizeTooSmall, Generic, TableLogTooLarge }!SeqStats {
    const nb_seq = ss.nb_seq;
    var count: [max_seq + 1]u32 = undefined;
    var op: usize = 0;
    var stats: SeqStats = .{ .ll_type = .basic, .of_type = .basic, .ml_type = .basic, .size = 0, .last_count_size = 0 };
    ss.seqToCodes();
    {
        var max: u32 = max_ll;
        const most_frequent = entropy.histCount(&count, &max, ss.ll_code[0..nb_seq]);
        next.ll_repeat = prev.ll_repeat;
        stats.ll_type = selectEncodingType(LlTable, &next.ll_repeat, &count, max, most_frequent, nb_seq, ll_fse_log, &prev.ll, &ll_default_norm, ll_default_norm_log, true, strat);
        const n = try buildCTable(LlTable, dst[op..], &next.ll, ll_fse_log, stats.ll_type, &count, max, ss.ll_code[0..nb_seq], nb_seq, &ll_default_norm, ll_default_norm_log, max_ll, &prev.ll);
        if (stats.ll_type == .compressed) stats.last_count_size = n;
        op += n;
    }
    {
        var max: u32 = max_off;
        const most_frequent = entropy.histCount(&count, &max, ss.of_code[0..nb_seq]);
        const default_allowed = max <= default_max_off;
        next.off_repeat = prev.off_repeat;
        stats.of_type = selectEncodingType(OffTable, &next.off_repeat, &count, max, most_frequent, nb_seq, off_fse_log, &prev.off, &of_default_norm, of_default_norm_log, default_allowed, strat);
        const n = try buildCTable(OffTable, dst[op..], &next.off, off_fse_log, stats.of_type, &count, max, ss.of_code[0..nb_seq], nb_seq, &of_default_norm, of_default_norm_log, default_max_off, &prev.off);
        if (stats.of_type == .compressed) stats.last_count_size = n;
        op += n;
    }
    {
        var max: u32 = max_ml;
        const most_frequent = entropy.histCount(&count, &max, ss.ml_code[0..nb_seq]);
        next.ml_repeat = prev.ml_repeat;
        stats.ml_type = selectEncodingType(MlTable, &next.ml_repeat, &count, max, most_frequent, nb_seq, ml_fse_log, &prev.ml, &ml_default_norm, ml_default_norm_log, true, strat);
        const n = try buildCTable(MlTable, dst[op..], &next.ml, ml_fse_log, stats.ml_type, &count, max, ss.ml_code[0..nb_seq], nb_seq, &ml_default_norm, ml_default_norm_log, max_ml, &prev.ml);
        if (stats.ml_type == .compressed) stats.last_count_size = n;
        op += n;
    }
    stats.size = op;
    return stats;
}

const suspect_uncompressible_literal_ratio = 20;

pub const EntropyOptions = struct {
    strategy: Strategy,
    disable_literal_compression: bool,
};

/// Writes the literals and sequences sections of a block. Returns 0 when
/// the block must be stored raw.
pub fn entropyCompressSeqStore(ss: *SeqStore, prev: *const EntropyTables, next: *EntropyTables, opts: EntropyOptions, dst: []u8, src_size: usize) error{ DstSizeTooSmall, Generic, TableLogTooLarge }!usize {
    const c_size = entropyCompressSeqStoreInternal(ss, prev, next, opts, dst) catch |e| switch (e) {
        error.DstSizeTooSmall => if (src_size <= dst.len) return 0 else return e,
        else => return e,
    };
    if (c_size == 0) return 0;
    const max_c_size = src_size - minGain(src_size, opts.strategy);
    if (c_size >= max_c_size) return 0;
    return c_size;
}

fn entropyCompressSeqStoreInternal(ss: *SeqStore, prev: *const EntropyTables, next: *EntropyTables, opts: EntropyOptions, dst: []u8) error{ DstSizeTooSmall, Generic, TableLogTooLarge }!usize {
    const nb_seq = ss.nb_seq;
    const lit_size = ss.nb_lit;
    var op: usize = 0;
    {
        const suspect = nb_seq == 0 or lit_size / nb_seq >= suspect_uncompressible_literal_ratio;
        op += try compressLiterals(dst, ss.literals(), &prev.huf, &next.huf, opts.strategy, opts.disable_literal_compression, suspect);
    }
    if (dst.len - op < 3 + 1) return error.DstSizeTooSmall;
    if (nb_seq < 128) {
        dst[op] = @intCast(nb_seq);
        op += 1;
    } else if (nb_seq < longnbseq) {
        dst[op] = @intCast((nb_seq >> 8) + 0x80);
        dst[op + 1] = @truncate(nb_seq);
        op += 2;
    } else {
        dst[op] = 0xFF;
        std.mem.writeInt(u16, dst[op + 1 ..][0..2], @intCast(nb_seq - longnbseq), .little);
        op += 3;
    }
    if (nb_seq == 0) {
        next.fse = prev.fse;
        return op;
    }
    const seq_head = op;
    op += 1;
    const stats = try buildSequencesStatistics(ss, &prev.fse, &next.fse, dst[op..], opts.strategy);
    dst[seq_head] = (@as(u8, @backingInt(stats.ll_type)) << 6) + (@as(u8, @backingInt(stats.of_type)) << 4) + (@as(u8, @backingInt(stats.ml_type)) << 2);
    op += stats.size;
    const bitstream_size = try encodeSequences(dst[op..], &next.fse.ml, ss.ml_code, &next.fse.off, ss.of_code, &next.fse.ll, ss.ll_code, ss.seqs());
    op += bitstream_size;
    // Decoders up to 1.3.4 reject a last table description and bit
    // stream shorter than 4 bytes together, so such a block is stored raw.
    if (stats.last_count_size != 0 and stats.last_count_size + bitstream_size < 4) return 0;
    return op;
}
