//! Types the parts of the Brotli encoder share: the bit writer, commands,
//! distance parameters, histograms, and the encoder parameters (brotli
//! 1.1.0, enc/command.h, enc/prefix.h, enc/histogram_inc.h, enc/params.h).

const std = @import("std");
const tables = @import("tables.zig");

pub const num_literal_symbols = 256;
pub const num_command_symbols = 704;
pub const num_block_len_symbols = 26;
pub const num_distance_short_codes = 16;
pub const max_npostfix = 3;
pub const max_ndirect = 120;
pub const max_distance_bits = 24;
pub const large_max_distance_bits = 62;
pub const max_distance = 0x3FFFFFC;
pub const max_allowed_distance = 0x7FFFFFFC;
pub const window_gap = 16;
pub const num_histogram_distance_symbols = 544;
pub const max_block_type_symbols = 258;
pub const max_context_map_symbols = 272;
pub const code_length_codes = 18;
pub const literal_context_bits = 6;
pub const distance_context_bits = 2;
pub const min_window_bits = 10;
pub const max_window_bits = 24;
pub const large_max_window_bits = 30;
pub const min_input_block_bits = 16;
pub const max_input_block_bits = 24;
pub const max_huffman_tree_size = 2 * num_command_symbols + 1;
pub const max_simple_distance_alphabet_size = distanceAlphabetSize(0, 0, large_max_distance_bits);

pub fn distanceAlphabetSize(npostfix: u32, ndirect: u32, maxnbits: u32) u32 {
    return num_distance_short_codes + ndirect + (maxnbits << @intCast(npostfix + 1));
}

pub fn maxBackwardLimit(lgwin: u32) usize {
    return (@as(usize, 1) << @intCast(lgwin)) - window_gap;
}

pub inline fn log2FloorNonZero(n: usize) u32 {
    return @intCast(63 - @clz(@as(u64, n)));
}

/// log2 of the integers below 256, rounded to single precision like the
/// reference table (enc/fast_log.c).
pub const log2_table: [256]f64 = blk: {
    const v = [256]f32{
        0.0000000000000000, 0.0000000000000000, 1.0000000000000000, 1.5849625007211563,
        2.0000000000000000, 2.3219280948873622, 2.5849625007211561, 2.8073549220576042,
        3.0000000000000000, 3.1699250014423126, 3.3219280948873626, 3.4594316186372978,
        3.5849625007211565, 3.7004397181410922, 3.8073549220576037, 3.9068905956085187,
        4.0000000000000000, 4.0874628412503400, 4.1699250014423122, 4.2479275134435852,
        4.3219280948873626, 4.3923174227787607, 4.4594316186372973, 4.5235619560570131,
        4.5849625007211570, 4.6438561897747244, 4.7004397181410926, 4.7548875021634691,
        4.8073549220576037, 4.8579809951275728, 4.9068905956085187, 4.9541963103868758,
        5.0000000000000000, 5.0443941193584534, 5.0874628412503400, 5.1292830169449664,
        5.1699250014423122, 5.2094533656289501, 5.2479275134435852, 5.2854022188622487,
        5.3219280948873626, 5.3575520046180838, 5.3923174227787607, 5.4262647547020979,
        5.4594316186372973, 5.4918530963296748, 5.5235619560570131, 5.5545888516776376,
        5.5849625007211570, 5.6147098441152083, 5.6438561897747244, 5.6724253419714961,
        5.7004397181410926, 5.7279204545631996, 5.7548875021634691, 5.7813597135246599,
        5.8073549220576046, 5.8328900141647422, 5.8579809951275719, 5.8826430493618416,
        5.9068905956085187, 5.9307373375628867, 5.9541963103868758, 5.9772799234999168,
        6.0000000000000000, 6.0223678130284544, 6.0443941193584534, 6.0660891904577721,
        6.0874628412503400, 6.1085244567781700, 6.1292830169449672, 6.1497471195046822,
        6.1699250014423122, 6.1898245588800176, 6.2094533656289510, 6.2288186904958804,
        6.2479275134435861, 6.2667865406949019, 6.2854022188622487, 6.3037807481771031,
        6.3219280948873617, 6.3398500028846252, 6.3575520046180847, 6.3750394313469254,
        6.3923174227787598, 6.4093909361377026, 6.4262647547020979, 6.4429434958487288,
        6.4594316186372982, 6.4757334309663976, 6.4918530963296748, 6.5077946401986964,
        6.5235619560570131, 6.5391588111080319, 6.5545888516776376, 6.5698556083309478,
        6.5849625007211561, 6.5999128421871278, 6.6147098441152092, 6.6293566200796095,
        6.6438561897747253, 6.6582114827517955, 6.6724253419714952, 6.6865005271832185,
        6.7004397181410917, 6.7142455176661224, 6.7279204545631988, 6.7414669864011465,
        6.7548875021634691, 6.7681843247769260, 6.7813597135246599, 6.7944158663501062,
        6.8073549220576037, 6.8201789624151887, 6.8328900141647422, 6.8454900509443757,
        6.8579809951275719, 6.8703647195834048, 6.8826430493618416, 6.8948177633079437,
        6.9068905956085187, 6.9188632372745955, 6.9307373375628867, 6.9425145053392399,
        6.9541963103868758, 6.9657842846620879, 6.9772799234999168, 6.9886846867721664,
        7.0000000000000000, 7.0112272554232540, 7.0223678130284544, 7.0334230015374501,
        7.0443941193584534, 7.0552824355011898, 7.0660891904577721, 7.0768155970508317,
        7.0874628412503400, 7.0980320829605272, 7.1085244567781700, 7.1189410727235076,
        7.1292830169449664, 7.1395513523987937, 7.1497471195046822, 7.1598713367783891,
        7.1699250014423130, 7.1799090900149345, 7.1898245588800176, 7.1996723448363644,
        7.2094533656289492, 7.2191685204621621, 7.2288186904958804, 7.2384047393250794,
        7.2479275134435861, 7.2573878426926521, 7.2667865406949019, 7.2761244052742384,
        7.2854022188622487, 7.2946207488916270, 7.3037807481771031, 7.3128829552843557,
        7.3219280948873617, 7.3309168781146177, 7.3398500028846243, 7.3487281542310781,
        7.3575520046180847, 7.3663222142458151, 7.3750394313469254, 7.3837042924740528,
        7.3923174227787607, 7.4008794362821844, 7.4093909361377026, 7.4178525148858991,
        7.4262647547020979, 7.4346282276367255, 7.4429434958487288, 7.4512111118323299,
        7.4594316186372973, 7.4676055500829976, 7.4757334309663976, 7.4838157772642564,
        7.4918530963296748, 7.4998458870832057, 7.5077946401986964, 7.5156998382840436,
        7.5235619560570131, 7.5313814605163119, 7.5391588111080319, 7.5468944598876373,
        7.5545888516776376, 7.5622424242210728, 7.5698556083309478, 7.5774288280357487,
        7.5849625007211561, 7.5924570372680806, 7.5999128421871278, 7.6073303137496113,
        7.6147098441152075, 7.6220518194563764, 7.6293566200796095, 7.6366246205436488,
        7.6438561897747244, 7.6510516911789290, 7.6582114827517955, 7.6653359171851765,
        7.6724253419714952, 7.6794800995054464, 7.6865005271832185, 7.6934869574993252,
        7.7004397181410926, 7.7073591320808825, 7.7142455176661224, 7.7210991887071856,
        7.7279204545631996, 7.7347096202258392, 7.7414669864011465, 7.7481928495894596,
        7.7548875021634691, 7.7615512324444795, 7.7681843247769260, 7.7747870596011737,
        7.7813597135246608, 7.7879025593914317, 7.7944158663501062, 7.8008998999203047,
        7.8073549220576037, 7.8137811912170374, 7.8201789624151887, 7.8265484872909159,
        7.8328900141647422, 7.8392037880969445, 7.8454900509443757, 7.8517490414160571,
        7.8579809951275719, 7.8641861446542798, 7.8703647195834048, 7.8765169465650002,
        7.8826430493618425, 7.8887432488982601, 7.8948177633079446, 7.9008668079807496,
        7.9068905956085187, 7.9128893362299619, 7.9188632372745955, 7.9248125036057813,
        7.9307373375628867, 7.9366379390025719, 7.9425145053392399, 7.9483672315846778,
        7.9541963103868758, 7.9600019320680806, 7.9657842846620870, 7.9715435539507720,
        7.9772799234999168, 7.9829935746943104, 7.9886846867721664, 7.9943534368588578,
    };
    var t: [256]f64 = undefined;
    for (&t, v) |*d, s| d.* = s;
    break :blk t;
};

/// log2 with log2(0) == 0, exact to the reference for every input.
pub inline fn fastLog2(v: usize) f64 {
    if (v < 256) return log2_table[v];
    return @log2(@as(f64, @floatFromInt(v)));
}

/// The length of the common prefix of `s1` and `s2`, at most `limit`.
pub inline fn findMatchLengthWithLimit(s1: [*]const u8, s2: [*]const u8, limit_in: usize) usize {
    var limit = limit_in;
    var i: usize = 0;
    while (limit >= 8) : (limit -= 8) {
        const x = std.mem.readInt(u64, s2[i..][0..8], .little) ^ std.mem.readInt(u64, s1[i..][0..8], .little);
        if (x != 0) return i + (@ctz(x) >> 3);
        i += 8;
    }
    while (limit != 0 and s1[i] == s2[i]) {
        limit -= 1;
        i += 1;
    }
    return i;
}

pub inline fn load64(p: [*]const u8) u64 {
    return std.mem.readInt(u64, p[0..8], .little);
}

pub inline fn load32(p: [*]const u8) u32 {
    return std.mem.readInt(u32, p[0..4], .little);
}

/// Writes bits LSB first, storing eight bytes at a time like the
/// reference, so the bytes past the write position read as zero.
pub const BitWriter = struct {
    buf: []u8,
    pos: usize = 0,

    pub inline fn writeBits(w: *BitWriter, n_bits: usize, bits: u64) void {
        std.debug.assert(n_bits <= 56);
        std.debug.assert(n_bits == 64 or bits >> @intCast(n_bits) == 0);
        const p = w.buf[w.pos >> 3 ..][0..8];
        var v: u64 = p[0];
        v |= bits << @intCast(w.pos & 7);
        std.mem.writeInt(u64, p, v, .little);
        w.pos += n_bits;
    }

    /// Writes the codes of `symbols`, three to a store. A prefix code
    /// takes at most 15 bits, so three fit in one write.
    pub inline fn writeSymbols(w: *BitWriter, symbols: []const u8, depth: []const u8, bits: []const u16) void {
        var i: usize = 0;
        while (i + 3 <= symbols.len) : (i += 3) {
            const a = symbols[i];
            const b = symbols[i + 1];
            const c = symbols[i + 2];
            const da: u6 = @intCast(depth[a]);
            const db: u6 = @intCast(depth[b]);
            const v = @as(u64, bits[a]) | (@as(u64, bits[b]) << da) | (@as(u64, bits[c]) << (da + db));
            w.writeBits(@as(usize, da) + db + depth[c], v);
        }
        while (i < symbols.len) : (i += 1) w.writeBits(depth[symbols[i]], bits[symbols[i]]);
    }

    pub fn prepareStorage(w: *BitWriter) void {
        w.buf[w.pos >> 3] = 0;
    }

    pub fn jumpToByteBoundary(w: *BitWriter) void {
        w.pos = (w.pos + 7) & ~@as(usize, 7);
        w.buf[w.pos >> 3] = 0;
    }
};

pub const PrefixCodeRange = struct { offset: u32, nbits: u32 };
pub const prefix_code_ranges = [num_block_len_symbols]PrefixCodeRange{
    .{ .offset = 1, .nbits = 2 },     .{ .offset = 5, .nbits = 2 },      .{ .offset = 9, .nbits = 2 },
    .{ .offset = 13, .nbits = 2 },    .{ .offset = 17, .nbits = 3 },     .{ .offset = 25, .nbits = 3 },
    .{ .offset = 33, .nbits = 3 },    .{ .offset = 41, .nbits = 3 },     .{ .offset = 49, .nbits = 4 },
    .{ .offset = 65, .nbits = 4 },    .{ .offset = 81, .nbits = 4 },     .{ .offset = 97, .nbits = 4 },
    .{ .offset = 113, .nbits = 5 },   .{ .offset = 145, .nbits = 5 },    .{ .offset = 177, .nbits = 5 },
    .{ .offset = 209, .nbits = 5 },   .{ .offset = 241, .nbits = 6 },    .{ .offset = 305, .nbits = 6 },
    .{ .offset = 369, .nbits = 7 },   .{ .offset = 497, .nbits = 8 },    .{ .offset = 753, .nbits = 9 },
    .{ .offset = 1265, .nbits = 10 }, .{ .offset = 2289, .nbits = 11 },  .{ .offset = 4337, .nbits = 12 },
    .{ .offset = 8433, .nbits = 13 }, .{ .offset = 16625, .nbits = 24 },
};

pub const ins_base = [24]u32{ 0, 1, 2, 3, 4, 5, 6, 8, 10, 14, 18, 26, 34, 50, 66, 98, 130, 194, 322, 578, 1090, 2114, 6210, 22594 };
pub const ins_extra = [24]u32{ 0, 0, 0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 7, 8, 9, 10, 12, 14, 24 };
pub const copy_base = [24]u32{ 2, 3, 4, 5, 6, 7, 8, 9, 10, 12, 14, 18, 22, 30, 38, 54, 70, 102, 134, 198, 326, 582, 1094, 2118 };
pub const copy_extra = [24]u32{ 0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 7, 8, 9, 10, 24 };

pub inline fn insertLengthCode(insertlen: usize) u16 {
    if (insertlen < 6) return @intCast(insertlen);
    if (insertlen < 130) {
        const nbits = log2FloorNonZero(insertlen - 2) - 1;
        return @intCast((nbits << 1) + ((insertlen - 2) >> @intCast(nbits)) + 2);
    }
    if (insertlen < 2114) return @intCast(log2FloorNonZero(insertlen - 66) + 10);
    if (insertlen < 6210) return 21;
    if (insertlen < 22594) return 22;
    return 23;
}

pub inline fn copyLengthCode(copylen: usize) u16 {
    if (copylen < 10) return @intCast(copylen - 2);
    if (copylen < 134) {
        const nbits = log2FloorNonZero(copylen - 6) - 1;
        return @intCast((nbits << 1) + ((copylen - 6) >> @intCast(nbits)) + 4);
    }
    if (copylen < 2118) return @intCast(log2FloorNonZero(copylen - 70) + 12);
    return 23;
}

pub inline fn combineLengthCodes(inscode: u16, copycode: u16, use_last_distance: bool) u16 {
    const bits64: u16 = (copycode & 0x7) | ((inscode & 0x7) << 3);
    if (use_last_distance and inscode < 8 and copycode < 16) {
        return if (copycode < 8) bits64 else bits64 | 64;
    }
    var offset: u32 = 2 * ((copycode >> 3) + 3 * (inscode >> 3));
    offset = (offset << 5) + 0x40 + ((@as(u32, 0x520D40) >> @intCast(offset)) & 0xC0);
    return @intCast(offset | bits64);
}

pub inline fn lengthCode(insertlen: usize, copylen: usize, use_last_distance: bool) u16 {
    return combineLengthCodes(insertLengthCode(insertlen), copyLengthCode(copylen), use_last_distance);
}

pub const DistanceParams = struct {
    distance_postfix_bits: u32 = 0,
    num_direct_distance_codes: u32 = 0,
    alphabet_size_max: u32 = distanceAlphabetSize(0, 0, max_distance_bits),
    alphabet_size_limit: u32 = distanceAlphabetSize(0, 0, max_distance_bits),
    max_distance: usize = max_distance,

    pub fn init(npostfix: u32, ndirect: u32, large_window: bool) DistanceParams {
        var d: DistanceParams = .{ .distance_postfix_bits = npostfix, .num_direct_distance_codes = ndirect };
        d.alphabet_size_max = distanceAlphabetSize(npostfix, ndirect, max_distance_bits);
        d.alphabet_size_limit = d.alphabet_size_max;
        d.max_distance = ndirect + (@as(u32, 1) << @intCast(max_distance_bits + npostfix + 2)) - (@as(u32, 1) << @intCast(npostfix + 2));
        if (large_window) {
            const limit = distanceCodeLimit(max_allowed_distance, npostfix, ndirect);
            d.alphabet_size_max = distanceAlphabetSize(npostfix, ndirect, large_max_distance_bits);
            d.alphabet_size_limit = limit.max_alphabet_size;
            d.max_distance = limit.max_distance;
        }
        return d;
    }
};

pub const DistanceCodeLimit = struct { max_alphabet_size: u32, max_distance: u32 };

pub fn distanceCodeLimit(max_dist: u32, npostfix: u32, ndirect: u32) DistanceCodeLimit {
    if (max_dist <= ndirect) return .{ .max_alphabet_size = max_dist + num_distance_short_codes, .max_distance = max_dist };
    const forbidden = max_dist + 1;
    var offset = forbidden - ndirect - 1;
    const postfix = (@as(u32, 1) << @intCast(npostfix)) - 1;
    offset = (offset >> @intCast(npostfix)) + 4;
    var ndistbits: u32 = 0;
    var tmp = offset / 2;
    while (tmp != 0) : (tmp >>= 1) ndistbits += 1;
    ndistbits -= 1;
    const half = (offset >> @intCast(ndistbits)) & 1;
    var group = ((ndistbits - 1) << 1) | half;
    if (group == 0) return .{ .max_alphabet_size = ndirect + num_distance_short_codes, .max_distance = ndirect };
    group -= 1;
    ndistbits = (group >> 1) + 1;
    const extra = (@as(u32, 1) << @intCast(ndistbits)) - 1;
    var start = (@as(u32, 1) << @intCast(ndistbits + 1)) - 4;
    start += (group & 1) << @intCast(ndistbits);
    return .{
        .max_alphabet_size = ((group << @intCast(npostfix)) | postfix) + ndirect + num_distance_short_codes + 1,
        .max_distance = ((start + extra) << @intCast(npostfix)) + postfix + ndirect + 1,
    };
}

pub inline fn prefixEncodeCopyDistance(distance_code: usize, num_direct_codes: usize, postfix_bits: usize, code: *u16, extra_bits: *u32) void {
    if (distance_code < num_distance_short_codes + num_direct_codes) {
        code.* = @intCast(distance_code);
        extra_bits.* = 0;
        return;
    }
    const dist = (@as(usize, 1) << @intCast(postfix_bits + 2)) + (distance_code - num_distance_short_codes - num_direct_codes);
    const bucket = log2FloorNonZero(dist) - 1;
    const postfix_mask = (@as(usize, 1) << @intCast(postfix_bits)) - 1;
    const postfix = dist & postfix_mask;
    const prefix = (dist >> @intCast(bucket)) & 1;
    const offset = (2 + prefix) << @intCast(bucket);
    const nbits = bucket - postfix_bits;
    code.* = @intCast((nbits << 10) | (num_distance_short_codes + num_direct_codes + ((2 * (nbits - 1) + prefix) << @intCast(postfix_bits)) + postfix));
    extra_bits.* = @intCast((dist - offset) >> @intCast(postfix_bits));
}

pub const Command = struct {
    insert_len: u32,
    /// The copy length in the low 25 bits and the difference between the
    /// copy length code and the copy length in the high 7 bits.
    copy_len: u32,
    dist_extra: u32,
    cmd_prefix: u16,
    /// The distance code in the low 10 bits and the number of extra bits
    /// in the high 6 bits.
    dist_prefix: u16,

    pub inline fn init(dist: *const DistanceParams, insertlen: usize, copylen: usize, copylen_code_delta: i32, distance_code: usize) Command {
        const delta: u32 = @as(u8, @bitCast(@as(i8, @truncate(copylen_code_delta))));
        var c: Command = .{
            .insert_len = @intCast(insertlen),
            .copy_len = @intCast(copylen | (delta << 25)),
            .dist_extra = 0,
            .cmd_prefix = 0,
            .dist_prefix = 0,
        };
        prefixEncodeCopyDistance(distance_code, dist.num_direct_distance_codes, dist.distance_postfix_bits, &c.dist_prefix, &c.dist_extra);
        c.cmd_prefix = lengthCode(insertlen, @intCast(@as(i64, @intCast(copylen)) + copylen_code_delta), (c.dist_prefix & 0x3FF) == 0);
        return c;
    }

    pub fn initInsert(insertlen: usize) Command {
        return .{
            .insert_len = @intCast(insertlen),
            .copy_len = 4 << 25,
            .dist_extra = 0,
            .dist_prefix = num_distance_short_codes,
            .cmd_prefix = lengthCode(insertlen, 4, false),
        };
    }

    pub fn restoreDistanceCode(self: *const Command, dist: *const DistanceParams) u32 {
        const dcode: u32 = self.dist_prefix & 0x3FF;
        if (dcode < num_distance_short_codes + dist.num_direct_distance_codes) return dcode;
        const nbits: u32 = self.dist_prefix >> 10;
        const extra = self.dist_extra;
        const postfix_mask = (@as(u32, 1) << @intCast(dist.distance_postfix_bits)) - 1;
        const hcode = (dcode - dist.num_direct_distance_codes - num_distance_short_codes) >> @intCast(dist.distance_postfix_bits);
        const lcode = (dcode - dist.num_direct_distance_codes - num_distance_short_codes) & postfix_mask;
        const offset = ((2 + (hcode & 1)) << @intCast(nbits)) - 4;
        return ((offset + extra) << @intCast(dist.distance_postfix_bits)) + lcode + dist.num_direct_distance_codes + num_distance_short_codes;
    }

    pub inline fn distanceContext(self: *const Command) u32 {
        const r: u32 = self.cmd_prefix >> 6;
        const c: u32 = self.cmd_prefix & 7;
        if ((r == 0 or r == 2 or r == 4 or r == 7) and c <= 2) return c;
        return 3;
    }

    pub inline fn copyLen(self: *const Command) u32 {
        return self.copy_len & 0x1FFFFFF;
    }

    pub inline fn copyLenCode(self: *const Command) u32 {
        const modifier = self.copy_len >> 25;
        const delta: i32 = @as(i8, @bitCast(@as(u8, @truncate(modifier | ((modifier & 0x40) << 1)))));
        return @bitCast(@as(i32, @intCast(self.copy_len & 0x1FFFFFF)) + delta);
    }
};

pub fn Histogram(comptime n: usize) type {
    return struct {
        data: [n]u32,
        total_count: usize,
        bit_cost: f64,

        pub const size = n;
        const Self = @This();

        pub fn clear(self: *Self) void {
            @memset(&self.data, 0);
            self.total_count = 0;
            self.bit_cost = std.math.inf(f64);
        }

        pub fn clearAll(array: []Self) void {
            for (array) |*h| h.clear();
        }

        pub inline fn add(self: *Self, val: usize) void {
            self.data[val] += 1;
            self.total_count += 1;
        }

        pub fn addVector(self: *Self, comptime T: type, p: []const T) void {
            self.total_count += p.len;
            for (p) |v| self.data[v] += 1;
        }

        pub fn addHistogram(self: *Self, v: *const Self) void {
            self.total_count += v.total_count;
            for (&self.data, v.data) |*d, s| d.* +%= s;
        }
    };
}

pub const HistogramLiteral = Histogram(num_literal_symbols);
pub const HistogramCommand = Histogram(num_command_symbols);
pub const HistogramDistance = Histogram(num_histogram_distance_symbols);

pub const ContextType = enum(u2) { lsb6 = 0, msb6 = 1, utf8 = 2, signed = 3 };

/// The row of the context lookup table for a literal context mode.
pub fn contextLut(mode: ContextType) *const [512]u8 {
    return tables.context_lookup[@as(usize, @backingInt(mode)) << 9 ..][0..512];
}

pub inline fn context(p1: u8, p2: u8, lut: *const [512]u8) u8 {
    return lut[p1] | lut[256 + @as(usize, p2)];
}

pub const Mode = enum(u2) { generic = 0, text = 1, font = 2 };

pub const HasherParams = struct {
    type: i32 = 0,
    bucket_bits: i32 = 0,
    block_bits: i32 = 0,
    num_last_distances_to_check: i32 = 0,
};

pub const Params = struct {
    mode: Mode = .generic,
    quality: i32 = 11,
    lgwin: i32 = 22,
    lgblock: i32 = 0,
    size_hint: usize = 0,
    disable_literal_context_modeling: bool = false,
    large_window: bool = false,
    hasher: HasherParams = .{},
    dist: DistanceParams = .{},
};

pub const BlockSplit = struct {
    num_types: usize = 0,
    num_blocks: usize = 0,
    types: std.ArrayList(u8) = .empty,
    lengths: std.ArrayList(u32) = .empty,

    pub fn deinit(self: *BlockSplit, gpa: std.mem.Allocator) void {
        self.types.deinit(gpa);
        self.lengths.deinit(gpa);
    }

    pub fn typeSlice(self: *const BlockSplit) []const u8 {
        return self.types.items[0..self.num_blocks];
    }

    pub fn lengthSlice(self: *const BlockSplit) []const u32 {
        return self.lengths.items[0..self.num_blocks];
    }
};

pub const MetaBlockSplit = struct {
    literal_split: BlockSplit = .{},
    command_split: BlockSplit = .{},
    distance_split: BlockSplit = .{},
    literal_context_map: []u32 = &.{},
    distance_context_map: []u32 = &.{},
    literal_histograms: []HistogramLiteral = &.{},
    command_histograms: []HistogramCommand = &.{},
    distance_histograms: []HistogramDistance = &.{},

    pub fn deinit(mb: *MetaBlockSplit, gpa: std.mem.Allocator) void {
        mb.literal_split.deinit(gpa);
        mb.command_split.deinit(gpa);
        mb.distance_split.deinit(gpa);
        gpa.free(mb.literal_context_map);
        gpa.free(mb.distance_context_map);
        gpa.free(mb.literal_histograms);
        gpa.free(mb.command_histograms);
        gpa.free(mb.distance_histograms);
    }
};

test "length codes" {
    try std.testing.expectEqual(@as(u16, 2), insertLengthCode(2));
    try std.testing.expectEqual(@as(u16, 23), copyLengthCode(5000));
    const c = Command.initInsert(10);
    try std.testing.expectEqual(@as(u32, 4), c.copyLenCode());
}
