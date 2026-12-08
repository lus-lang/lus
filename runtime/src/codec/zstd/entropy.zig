//! The entropy coders of the Zstandard encoder: the bit writer, the
//! histograms, finite state entropy (FSE), and Huffman.
//!
//! Every decision follows Zstandard 1.5.7 exactly, including the order in
//! which ties break, so a frame this encoder writes is byte for byte the
//! frame that the reference library writes for the same parameters. The
//! oracle tests in `oracle_test.zig` hold the two to that.

const std = @import("std");

pub const fse_max_tablelog = 12;
pub const fse_default_tablelog = 11;
pub const fse_min_tablelog = 5;
pub const huf_tablelog_max = 12;
pub const huf_tablelog_default = 11;
pub const huf_symbolvalue_max = 255;
pub const huf_blocksize_max = 128 * 1024;

pub const Error = error{ DstSizeTooSmall, Generic, TableLogTooLarge };

pub inline fn highbit32(v: u32) u32 {
    std.debug.assert(v != 0);
    return 31 - @as(u32, @clz(v));
}

// ---------------------------------------------------------------------
// Bit writer

/// Appends bits from the least significant end, as the Zstandard bit
/// streams require. The capacity rules match `BIT_CStream_t`: the stream
/// counts as overflowing once its whole bytes reach eight short of the end
/// of the buffer, and `close` then returns 0.
pub const BitWriter = struct {
    buf: []u8,
    pos: usize = 0,
    end: usize,
    container: u64 = 0,
    bit_pos: u32 = 0,

    pub fn init(dst: []u8) Error!BitWriter {
        if (dst.len <= 8) return error.DstSizeTooSmall;
        return .{ .buf = dst, .end = dst.len - 8 };
    }

    /// Adds the low `nb` bits of `value`. The caller flushes before the
    /// container holds more than 64 bits.
    pub inline fn addBits(w: *BitWriter, value: u64, nb: u32) void {
        std.debug.assert(nb <= 57 and w.bit_pos + nb <= 64);
        if (nb == 0) return;
        const mask: u64 = if (nb == 64) ~@as(u64, 0) else (@as(u64, 1) << @intCast(nb)) - 1;
        w.container |= (value & mask) << @intCast(w.bit_pos);
        w.bit_pos += nb;
    }

    /// Adds bits whose value is known to fit in `nb` bits.
    pub inline fn addBitsFast(w: *BitWriter, value: u64, nb: u32) void {
        std.debug.assert(value >> @intCast(nb) == 0 and w.bit_pos + nb <= 64);
        w.container |= value << @intCast(w.bit_pos);
        w.bit_pos += nb;
    }

    pub inline fn flush(w: *BitWriter) void {
        const nb_bytes = w.bit_pos >> 3;
        std.mem.writeInt(u64, w.buf[w.pos..][0..8], w.container, .little);
        w.pos += nb_bytes;
        if (w.pos > w.end) w.pos = w.end;
        w.bit_pos &= 7;
        w.container = if (nb_bytes == 8) 0 else w.container >> @intCast(nb_bytes * 8);
    }

    /// Adds bits, flushing first when the container would overflow.
    pub inline fn put(w: *BitWriter, value: u64, nb: u32) void {
        if (w.bit_pos + nb > 64) w.flush();
        w.addBits(value, nb);
    }

    /// Writes the end mark and returns the size of the stream, or 0 when
    /// it did not fit.
    pub fn close(w: *BitWriter) usize {
        w.put(1, 1);
        w.flush();
        if (w.pos >= w.end) return 0;
        return w.pos + @intFromBool(w.bit_pos > 0);
    }
};

// ---------------------------------------------------------------------
// Histograms

/// Counts the bytes of `src` into `count[0..max_symbol.*+1]` and lowers
/// `max_symbol.*` to the largest byte present. Returns the largest count.
pub fn histCount(count: []u32, max_symbol: *u32, src: []const u8) u32 {
    @memset(count[0 .. max_symbol.* + 1], 0);
    if (src.len == 0) {
        max_symbol.* = 0;
        return 0;
    }
    // Four tables break the dependency between equal neighbors.
    var c: [4][256]u32 = @splat(@splat(0));
    var i: usize = 0;
    while (i + 4 <= src.len) : (i += 4) {
        c[0][src[i]] += 1;
        c[1][src[i + 1]] += 1;
        c[2][src[i + 2]] += 1;
        c[3][src[i + 3]] += 1;
    }
    while (i < src.len) : (i += 1) c[0][src[i]] += 1;
    var max: u32 = 0;
    var top: u32 = 0;
    for (0..256) |s| {
        const n = c[0][s] + c[1][s] + c[2][s] + c[3][s];
        if (n != 0) top = @intCast(s);
        if (n > max) max = n;
        if (s <= max_symbol.*) count[s] = n;
    }
    std.debug.assert(top <= max_symbol.*);
    max_symbol.* = top;
    return max;
}

/// Counts small symbol values (below 256) given as a byte slice, for the
/// code tables of the sequences.
pub fn histCountSmall(count: []u32, max_symbol: *u32, src: []const u8) u32 {
    return histCount(count, max_symbol, src);
}

// ---------------------------------------------------------------------
// Finite state entropy

pub const SymbolTransform = struct {
    delta_find_state: i32 = 0,
    delta_nb_bits: u32 = 0,
};

/// An FSE compression table for symbols up to `max_symbol` with a table of
/// at most `1 << max_log` states.
pub fn FseCTable(comptime max_log: u32, comptime max_symbol: u32) type {
    return struct {
        const Self = @This();
        table_log: u32 = 0,
        max_symbol_value: u32 = 0,
        state_table: [1 << max_log]u16 = undefined,
        symbol_tt: [max_symbol + 1]SymbolTransform = @splat(.{}),

        pub fn build(ct: *Self, norm: []const i16, max_symbol_value: u32, table_log: u32) Error!void {
            if (table_log > max_log) return error.TableLogTooLarge;
            const table_size: u32 = @as(u32, 1) << @intCast(table_log);
            const table_mask = table_size - 1;
            const step = (table_size >> 1) + (table_size >> 3) + 3;
            const max_sv1 = max_symbol_value + 1;
            var cumul: [max_symbol + 2]u32 = undefined;
            var table_symbol: [1 << max_log]u8 = undefined;
            var high_threshold: u32 = table_size - 1;
            ct.table_log = table_log;
            ct.max_symbol_value = max_symbol_value;

            cumul[0] = 0;
            var u: u32 = 1;
            while (u <= max_sv1) : (u += 1) {
                if (norm[u - 1] == -1) {
                    cumul[u] = cumul[u - 1] + 1;
                    table_symbol[high_threshold] = @intCast(u - 1);
                    high_threshold -%= 1;
                } else {
                    cumul[u] = cumul[u - 1] + @as(u32, @intCast(norm[u - 1]));
                }
            }
            cumul[max_sv1] = table_size + 1;

            var position: u32 = 0;
            for (0..max_sv1) |s| {
                const freq = norm[s];
                var k: i32 = 0;
                while (k < freq) : (k += 1) {
                    table_symbol[position] = @intCast(s);
                    position = (position + step) & table_mask;
                    while (position > high_threshold) position = (position + step) & table_mask;
                }
            }
            std.debug.assert(position == 0);

            for (0..table_size) |i| {
                const s = table_symbol[i];
                ct.state_table[cumul[s]] = @intCast(table_size + i);
                cumul[s] += 1;
            }

            var total: u32 = 0;
            for (0..max_sv1) |s| {
                const n = norm[s];
                switch (n) {
                    0 => ct.symbol_tt[s].delta_nb_bits = ((table_log + 1) << 16) -% table_size,
                    -1, 1 => {
                        ct.symbol_tt[s].delta_nb_bits = (table_log << 16) -% table_size;
                        ct.symbol_tt[s].delta_find_state = @as(i32, @intCast(total)) - 1;
                        total += 1;
                    },
                    else => {
                        const nu: u32 = @intCast(n);
                        const max_bits_out = table_log - highbit32(nu - 1);
                        const min_state_plus = nu << @intCast(max_bits_out);
                        ct.symbol_tt[s].delta_nb_bits = (max_bits_out << 16) -% min_state_plus;
                        ct.symbol_tt[s].delta_find_state = @as(i32, @intCast(total)) - @as(i32, n);
                        total += nu;
                    },
                }
            }
        }

        /// A table that encodes one symbol with zero bits.
        pub fn buildRle(ct: *Self, symbol: u8) void {
            ct.table_log = 0;
            ct.max_symbol_value = symbol;
            ct.state_table[0] = 0;
            ct.state_table[1] = 0;
            ct.symbol_tt[symbol] = .{ .delta_nb_bits = 0, .delta_find_state = 0 };
        }

        /// The approximate cost of `symbol` in bits, with `accuracy_log`
        /// fractional bits (`FSE_bitCost`).
        pub fn bitCost(ct: *const Self, symbol: u32, accuracy_log: u5) u32 {
            const dnb = ct.symbol_tt[symbol].delta_nb_bits;
            const min_nb_bits = dnb >> 16;
            const threshold = (min_nb_bits + 1) << 16;
            const table_size: u32 = @as(u32, 1) << @intCast(ct.table_log);
            const delta = threshold -% (dnb +% table_size);
            const normalized = (delta << accuracy_log) >> @intCast(ct.table_log);
            const mul: u32 = @as(u32, 1) << accuracy_log;
            return (min_nb_bits + 1) * mul -% normalized;
        }

        pub fn maxNbBits(ct: *const Self, symbol: u32) u32 {
            return (ct.symbol_tt[symbol].delta_nb_bits + ((1 << 16) - 1)) >> 16;
        }
    };
}

pub const FseState = struct {
    value: u32,
    state_log: u32,

    pub fn init(comptime T: type, ct: *const T) FseState {
        return .{ .value = @as(u32, 1) << @intCast(ct.table_log), .state_log = ct.table_log };
    }

    /// Starts on the first symbol without writing any bits
    /// (`FSE_initCState2`).
    pub fn init2(comptime T: type, ct: *const T, symbol: u32) FseState {
        var st = init(T, ct);
        const tt = ct.symbol_tt[symbol];
        const nb_bits_out = (tt.delta_nb_bits +% (1 << 15)) >> 16;
        const v = (nb_bits_out << 16) -% tt.delta_nb_bits;
        st.value = ct.state_table[@intCast(@as(i64, v >> @intCast(nb_bits_out)) + tt.delta_find_state)];
        return st;
    }

    pub inline fn encode(st: *FseState, comptime T: type, ct: *const T, w: *BitWriter, symbol: u32) void {
        const tt = ct.symbol_tt[symbol];
        const nb_bits_out = (st.value +% tt.delta_nb_bits) >> 16;
        w.put(st.value, nb_bits_out);
        st.value = ct.state_table[@intCast(@as(i64, st.value >> @intCast(nb_bits_out)) + tt.delta_find_state)];
    }

    pub inline fn flushState(st: *const FseState, w: *BitWriter) void {
        w.put(st.value, st.state_log);
        w.flush();
    }
};

fn fseMinTableLog(src_size: usize, max_symbol_value: u32) u32 {
    const min_bits_src = highbit32(@intCast(src_size)) + 1;
    const min_bits_symbols = highbit32(max_symbol_value) + 2;
    return @min(min_bits_src, min_bits_symbols);
}

pub fn fseOptimalTableLogInternal(max_table_log: u32, src_size: usize, max_symbol_value: u32, minus: u32) u32 {
    std.debug.assert(src_size > 1);
    const max_bits_src = highbit32(@intCast(src_size - 1)) -% minus;
    var table_log = max_table_log;
    const min_bits = fseMinTableLog(src_size, max_symbol_value);
    if (table_log == 0) table_log = fse_default_tablelog;
    if (max_bits_src < table_log) table_log = max_bits_src;
    if (min_bits > table_log) table_log = min_bits;
    if (table_log < fse_min_tablelog) table_log = fse_min_tablelog;
    if (table_log > fse_max_tablelog) table_log = fse_max_tablelog;
    return table_log;
}

pub fn fseOptimalTableLog(max_table_log: u32, src_size: usize, max_symbol_value: u32) u32 {
    return fseOptimalTableLogInternal(max_table_log, src_size, max_symbol_value, 2);
}

fn fseNormalizeM2(norm: []i16, table_log: u32, count: []const u32, total_in: usize, max_symbol_value: u32, low_prob_count: i16) Error!void {
    const not_yet_assigned: i16 = -2;
    var total = total_in;
    var distributed: u32 = 0;
    const low_threshold: u32 = @intCast(total >> @intCast(table_log));
    var low_one: u32 = @intCast((total * 3) >> @intCast(table_log + 1));

    for (0..max_symbol_value + 1) |s| {
        if (count[s] == 0) {
            norm[s] = 0;
            continue;
        }
        if (count[s] <= low_threshold) {
            norm[s] = low_prob_count;
            distributed += 1;
            total -= count[s];
            continue;
        }
        if (count[s] <= low_one) {
            norm[s] = 1;
            distributed += 1;
            total -= count[s];
            continue;
        }
        norm[s] = not_yet_assigned;
    }
    var to_distribute: u32 = (@as(u32, 1) << @intCast(table_log)) - distributed;
    if (to_distribute == 0) return;

    if ((total / to_distribute) > low_one) {
        low_one = @intCast((total * 3) / (to_distribute * 2));
        for (0..max_symbol_value + 1) |s| {
            if (norm[s] == not_yet_assigned and count[s] <= low_one) {
                norm[s] = 1;
                distributed += 1;
                total -= count[s];
            }
        }
        to_distribute = (@as(u32, 1) << @intCast(table_log)) - distributed;
    }

    if (distributed == max_symbol_value + 1) {
        var max_v: usize = 0;
        var max_c: u32 = 0;
        for (0..max_symbol_value + 1) |s| {
            if (count[s] > max_c) {
                max_v = s;
                max_c = count[s];
            }
        }
        norm[max_v] += @intCast(to_distribute);
        return;
    }

    if (total == 0) {
        var s: usize = 0;
        while (to_distribute > 0) : (s = (s + 1) % (max_symbol_value + 1)) {
            if (norm[s] > 0) {
                to_distribute -= 1;
                norm[s] += 1;
            }
        }
        return;
    }

    const v_step_log: u6 = @intCast(62 - table_log);
    const mid: u64 = (@as(u64, 1) << (v_step_log - 1)) - 1;
    const r_step: u64 = ((@as(u64, 1) << v_step_log) * to_distribute + mid) / @as(u32, @intCast(total));
    var tmp_total: u64 = mid;
    for (0..max_symbol_value + 1) |s| {
        if (norm[s] == not_yet_assigned) {
            const end = tmp_total + @as(u64, count[s]) * r_step;
            const s_start: u32 = @truncate(tmp_total >> v_step_log);
            const s_end: u32 = @truncate(end >> v_step_log);
            const weight = s_end -% s_start;
            if (weight < 1) return error.Generic;
            norm[s] = @intCast(weight);
            tmp_total = end;
        }
    }
}

/// Normalizes `count` to a total of `1 << table_log`. Returns the table
/// log, or 0 when one symbol holds every count.
pub fn fseNormalizeCount(norm: []i16, table_log_in: u32, count: []const u32, total: usize, max_symbol_value: u32, use_low_prob_count: bool) Error!u32 {
    var table_log = table_log_in;
    if (table_log == 0) table_log = fse_default_tablelog;
    if (table_log < fse_min_tablelog) return error.Generic;
    if (table_log > fse_max_tablelog) return error.TableLogTooLarge;
    if (table_log < fseMinTableLog(total, max_symbol_value)) return error.Generic;

    const rtb_table = [_]u32{ 0, 473195, 504333, 520860, 550000, 700000, 750000, 830000 };
    const low_prob_count: i16 = if (use_low_prob_count) -1 else 1;
    const scale: u6 = @intCast(62 - table_log);
    const step: u64 = (@as(u64, 1) << 62) / @as(u32, @intCast(total));
    const v_step: u64 = @as(u64, 1) << (scale - 20);
    var still_to_distribute: i32 = @as(i32, 1) << @intCast(table_log);
    var largest: usize = 0;
    var largest_p: i16 = 0;
    const low_threshold: u32 = @intCast(total >> @intCast(table_log));

    for (0..max_symbol_value + 1) |s| {
        if (count[s] == total) return 0;
        if (count[s] == 0) {
            norm[s] = 0;
            continue;
        }
        if (count[s] <= low_threshold) {
            norm[s] = low_prob_count;
            still_to_distribute -= 1;
        } else {
            const cs = @as(u64, count[s]) * step;
            var proba: i16 = @intCast(cs >> scale);
            if (proba < 8) {
                const rest_to_beat = v_step * rtb_table[@intCast(proba)];
                if (cs - (@as(u64, @intCast(proba)) << scale) > rest_to_beat) proba += 1;
            }
            if (proba > largest_p) {
                largest_p = proba;
                largest = s;
            }
            norm[s] = proba;
            still_to_distribute -= proba;
        }
    }
    if (-still_to_distribute >= (norm[largest] >> 1)) {
        try fseNormalizeM2(norm, table_log, count, total, max_symbol_value, low_prob_count);
    } else {
        norm[largest] += @intCast(still_to_distribute);
    }
    return table_log;
}

pub fn fseNCountWriteBound(max_symbol_value: u32, table_log: u32) usize {
    const max_header = (((max_symbol_value + 1) * table_log + 4 + 2) / 8) + 1 + 2;
    return if (max_symbol_value != 0) max_header else 512;
}

/// Writes the normalized counts as an FSE table description.
pub fn fseWriteNCount(dst: []u8, norm: []const i16, max_symbol_value: u32, table_log: u32) Error!usize {
    if (table_log > fse_max_tablelog) return error.TableLogTooLarge;
    if (table_log < fse_min_tablelog) return error.Generic;
    const safe = dst.len >= fseNCountWriteBound(max_symbol_value, table_log);
    var out: usize = 0;
    const table_size: i32 = @as(i32, 1) << @intCast(table_log);
    var bit_stream: u32 = 0;
    var bit_count: u32 = 0;
    var symbol: u32 = 0;
    const alphabet_size = max_symbol_value + 1;
    var previous_is0 = false;

    bit_stream += (table_log - fse_min_tablelog) << @intCast(bit_count);
    bit_count += 4;
    var remaining: i32 = table_size + 1;
    var threshold: i32 = table_size;
    var nb_bits: i32 = @intCast(table_log + 1);

    while (symbol < alphabet_size and remaining > 1) {
        if (previous_is0) {
            var start = symbol;
            while (symbol < alphabet_size and norm[symbol] == 0) symbol += 1;
            if (symbol == alphabet_size) break;
            while (symbol >= start + 24) {
                start += 24;
                bit_stream +%= @as(u32, 0xFFFF) << @intCast(bit_count);
                if (!safe and out + 2 > dst.len) return error.DstSizeTooSmall;
                dst[out] = @truncate(bit_stream);
                dst[out + 1] = @truncate(bit_stream >> 8);
                out += 2;
                bit_stream >>= 16;
            }
            while (symbol >= start + 3) {
                start += 3;
                bit_stream +%= @as(u32, 3) << @intCast(bit_count);
                bit_count += 2;
            }
            bit_stream +%= (symbol - start) << @intCast(bit_count);
            bit_count += 2;
            if (bit_count > 16) {
                if (!safe and out + 2 > dst.len) return error.DstSizeTooSmall;
                dst[out] = @truncate(bit_stream);
                dst[out + 1] = @truncate(bit_stream >> 8);
                out += 2;
                bit_stream >>= 16;
                bit_count -= 16;
            }
        }
        {
            var count: i32 = norm[symbol];
            symbol += 1;
            const max = (2 * threshold - 1) - remaining;
            remaining -= if (count < 0) -count else count;
            count += 1;
            if (count >= threshold) count += max;
            bit_stream +%= @as(u32, @bitCast(count)) << @intCast(bit_count);
            var bc: i32 = @as(i32, @intCast(bit_count)) + nb_bits;
            if (count < max) bc -= 1;
            bit_count = @intCast(bc);
            previous_is0 = count == 1;
            if (remaining < 1) return error.Generic;
            while (remaining < threshold) {
                nb_bits -= 1;
                threshold >>= 1;
            }
        }
        if (bit_count > 16) {
            if (!safe and out + 2 > dst.len) return error.DstSizeTooSmall;
            dst[out] = @truncate(bit_stream);
            dst[out + 1] = @truncate(bit_stream >> 8);
            out += 2;
            bit_stream >>= 16;
            bit_count -= 16;
        }
    }
    if (remaining != 1) return error.Generic;
    if (!safe and out + 2 > dst.len) return error.DstSizeTooSmall;
    dst[out] = @truncate(bit_stream);
    dst[out + 1] = @truncate(bit_stream >> 8);
    out += (@as(usize, bit_count) + 7) / 8;
    return out;
}

/// Compresses `src` with one FSE table (`FSE_compress_usingCTable`), as
/// the Huffman weights use it. Returns 0 when the result does not fit.
pub fn fseCompressUsingCTable(comptime T: type, dst: []u8, src: []const u8, ct: *const T) usize {
    if (src.len <= 2) return 0;
    var w = BitWriter.init(dst) catch return 0;
    var ip = src.len;
    var s1: FseState = undefined;
    var s2: FseState = undefined;
    if (src.len & 1 != 0) {
        ip -= 1;
        s1 = FseState.init2(T, ct, src[ip]);
        ip -= 1;
        s2 = FseState.init2(T, ct, src[ip]);
        ip -= 1;
        s1.encode(T, ct, &w, src[ip]);
    } else {
        ip -= 1;
        s2 = FseState.init2(T, ct, src[ip]);
        ip -= 1;
        s1 = FseState.init2(T, ct, src[ip]);
    }
    while (ip > 0) {
        ip -= 1;
        s2.encode(T, ct, &w, src[ip]);
        ip -= 1;
        s1.encode(T, ct, &w, src[ip]);
    }
    s2.flushState(&w);
    s1.flushState(&w);
    return w.close();
}

// ---------------------------------------------------------------------
// Huffman

pub const HufCTable = struct {
    table_log: u32 = 0,
    max_symbol_value: u32 = 0,
    nb_bits: [256]u8 = @splat(0),
    value: [256]u16 = @splat(0),

    pub fn estimateCompressedSize(ct: *const HufCTable, count: []const u32, max_symbol_value: u32) usize {
        var nb: usize = 0;
        for (0..max_symbol_value + 1) |s| nb += @as(usize, ct.nb_bits[s]) * count[s];
        return nb >> 3;
    }

    pub fn validate(ct: *const HufCTable, count: []const u32, max_symbol_value: u32) bool {
        if (ct.max_symbol_value < max_symbol_value) return false;
        for (0..max_symbol_value + 1) |s| {
            if (count[s] != 0 and ct.nb_bits[s] == 0) return false;
        }
        return true;
    }

    pub fn nbBitsOf(ct: *const HufCTable, symbol: u32) u32 {
        if (symbol > ct.max_symbol_value) return 0;
        return ct.nb_bits[symbol];
    }
};

const NodeElt = struct {
    count: u32 = 0,
    parent: u16 = 0,
    byte: u8 = 0,
    nb_bits: u8 = 0,
};

const rank_position_table_size = 192;
const rank_position_max_count_log = 32;
const rank_position_log_buckets_begin = (rank_position_table_size - 1) - rank_position_max_count_log - 1;
const rank_position_distinct_count_cutoff = rank_position_log_buckets_begin + 7; // highbit32(158) == 7

fn hufGetIndex(count: u32) u32 {
    return if (count < rank_position_distinct_count_cutoff) count else highbit32(count) + rank_position_log_buckets_begin;
}

fn hufInsertionSort(nodes: []NodeElt) void {
    var i: usize = 1;
    while (i < nodes.len) : (i += 1) {
        const key = nodes[i];
        var j: isize = @as(isize, @intCast(i)) - 1;
        while (j >= 0 and nodes[@intCast(j)].count < key.count) : (j -= 1) {
            nodes[@intCast(j + 1)] = nodes[@intCast(j)];
        }
        nodes[@intCast(j + 1)] = key;
    }
}

fn hufPartition(arr: []NodeElt, low: isize, high: isize) isize {
    const pivot = arr[@intCast(high)].count;
    var i = low - 1;
    var j = low;
    while (j < high) : (j += 1) {
        if (arr[@intCast(j)].count > pivot) {
            i += 1;
            std.mem.swap(NodeElt, &arr[@intCast(i)], &arr[@intCast(j)]);
        }
    }
    std.mem.swap(NodeElt, &arr[@intCast(i + 1)], &arr[@intCast(high)]);
    return i + 1;
}

fn hufQuickSort(arr: []NodeElt, low_in: isize, high_in: isize) void {
    var low = low_in;
    var high = high_in;
    if (high - low < 8) {
        hufInsertionSort(arr[@intCast(low)..@intCast(high + 1)]);
        return;
    }
    while (low < high) {
        const idx = hufPartition(arr, low, high);
        if (idx - low < high - idx) {
            hufQuickSort(arr, low, idx - 1);
            low = idx + 1;
        } else {
            hufQuickSort(arr, idx + 1, high);
            high = idx - 1;
        }
    }
}

const RankPos = struct { base: u16 = 0, curr: u16 = 0 };

fn hufSort(huff_node: []NodeElt, count: []const u32, max_symbol_value: u32) void {
    var rank: [rank_position_table_size]RankPos = @splat(.{});
    const max_sv1 = max_symbol_value + 1;
    for (0..max_sv1) |n| rank[hufGetIndex(count[n])].base += 1;
    var n: usize = rank_position_table_size - 1;
    while (n > 0) : (n -= 1) {
        rank[n - 1].base += rank[n].base;
        rank[n - 1].curr = rank[n - 1].base;
    }
    for (0..max_sv1) |s| {
        const c = count[s];
        const r = hufGetIndex(c) + 1;
        const pos = rank[r].curr;
        rank[r].curr += 1;
        huff_node[pos].count = c;
        huff_node[pos].byte = @intCast(s);
    }
    var b: usize = rank_position_distinct_count_cutoff;
    while (b < rank_position_table_size - 1) : (b += 1) {
        const bucket_size: isize = @as(isize, rank[b].curr) - @as(isize, rank[b].base);
        const start: usize = rank[b].base;
        if (bucket_size > 1) hufQuickSort(huff_node[start..], 0, bucket_size - 1);
    }
}

const startnode = huf_symbolvalue_max + 1;

/// Builds the tree over the sorted leaves in `nodes[1..]`, whose element
/// 0 is the sentinel. Returns the index of the last leaf with a count.
fn hufBuildTree(nodes0: []NodeElt, max_symbol_value: u32) usize {
    const node = nodes0[1..];
    var non_null_rank: usize = max_symbol_value;
    while (node[non_null_rank].count == 0) non_null_rank -= 1;
    var low_s: isize = @intCast(non_null_rank);
    var node_nb: usize = startnode;
    const node_root: usize = node_nb + @as(usize, @intCast(low_s)) - 1;
    var low_n: isize = @intCast(node_nb);
    node[node_nb].count = node[@intCast(low_s)].count + node[@intCast(low_s - 1)].count;
    node[@intCast(low_s)].parent = @intCast(node_nb);
    node[@intCast(low_s - 1)].parent = @intCast(node_nb);
    node_nb += 1;
    low_s -= 2;
    var k = node_nb;
    while (k <= node_root) : (k += 1) node[k].count = 1 << 30;
    nodes0[0].count = 1 << 31;

    while (node_nb <= node_root) {
        // Index -1 is the sentinel at nodes0[0].
        const n1 = if (nodeAt(nodes0, low_s).count < nodeAt(nodes0, low_n).count) blk: {
            low_s -= 1;
            break :blk low_s + 1;
        } else blk: {
            low_n += 1;
            break :blk low_n - 1;
        };
        const n2 = if (nodeAt(nodes0, low_s).count < nodeAt(nodes0, low_n).count) blk: {
            low_s -= 1;
            break :blk low_s + 1;
        } else blk: {
            low_n += 1;
            break :blk low_n - 1;
        };
        node[node_nb].count = nodeAt(nodes0, n1).count + nodeAt(nodes0, n2).count;
        nodeAt(nodes0, n1).parent = @intCast(node_nb);
        nodeAt(nodes0, n2).parent = @intCast(node_nb);
        node_nb += 1;
    }
    node[node_root].nb_bits = 0;
    var n: usize = node_root - 1;
    while (n >= startnode) : (n -= 1) node[n].nb_bits = node[node[n].parent].nb_bits + 1;
    for (0..non_null_rank + 1) |i| node[i].nb_bits = node[node[i].parent].nb_bits + 1;
    return non_null_rank;
}

inline fn nodeAt(nodes0: []NodeElt, i: isize) *NodeElt {
    return &nodes0[@intCast(i + 1)];
}

fn hufSetMaxHeight(node: []NodeElt, last_non_null: usize, target_nb_bits: u32) u32 {
    const largest_bits: u32 = node[last_non_null].nb_bits;
    if (largest_bits <= target_nb_bits) return largest_bits;

    var total_cost: i32 = 0;
    const base_cost: i32 = @as(i32, 1) << @intCast(largest_bits - target_nb_bits);
    var n: isize = @intCast(last_non_null);
    while (node[@intCast(n)].nb_bits > target_nb_bits) : (n -= 1) {
        total_cost += base_cost - (@as(i32, 1) << @intCast(largest_bits - node[@intCast(n)].nb_bits));
        node[@intCast(n)].nb_bits = @intCast(target_nb_bits);
    }
    while (node[@intCast(n)].nb_bits == target_nb_bits) n -= 1;
    total_cost >>= @intCast(largest_bits - target_nb_bits);

    const no_symbol: u32 = 0xF0F0F0F0;
    var rank_last: [huf_tablelog_max + 2]u32 = @splat(no_symbol);
    {
        var current_nb_bits = target_nb_bits;
        var pos = n;
        while (pos >= 0) : (pos -= 1) {
            if (node[@intCast(pos)].nb_bits >= current_nb_bits) continue;
            current_nb_bits = node[@intCast(pos)].nb_bits;
            rank_last[target_nb_bits - current_nb_bits] = @intCast(pos);
        }
    }
    while (total_cost > 0) {
        var nb_to_decrease: u32 = highbit32(@intCast(total_cost)) + 1;
        while (nb_to_decrease > 1) : (nb_to_decrease -= 1) {
            const high_pos = rank_last[nb_to_decrease];
            const low_pos = rank_last[nb_to_decrease - 1];
            if (high_pos == no_symbol) continue;
            if (low_pos == no_symbol) break;
            const high_total = node[high_pos].count;
            const low_total = 2 * node[low_pos].count;
            if (high_total <= low_total) break;
        }
        while (nb_to_decrease <= huf_tablelog_max and rank_last[nb_to_decrease] == no_symbol) nb_to_decrease += 1;
        total_cost -= @as(i32, 1) << @intCast(nb_to_decrease - 1);
        node[rank_last[nb_to_decrease]].nb_bits += 1;
        if (rank_last[nb_to_decrease - 1] == no_symbol) rank_last[nb_to_decrease - 1] = rank_last[nb_to_decrease];
        if (rank_last[nb_to_decrease] == 0) {
            rank_last[nb_to_decrease] = no_symbol;
        } else {
            rank_last[nb_to_decrease] -= 1;
            if (node[rank_last[nb_to_decrease]].nb_bits != target_nb_bits - nb_to_decrease)
                rank_last[nb_to_decrease] = no_symbol;
        }
    }
    while (total_cost < 0) {
        if (rank_last[1] == no_symbol) {
            while (node[@intCast(n)].nb_bits == target_nb_bits) n -= 1;
            node[@intCast(n + 1)].nb_bits -= 1;
            rank_last[1] = @intCast(n + 1);
            total_cost += 1;
            continue;
        }
        node[rank_last[1] + 1].nb_bits -= 1;
        rank_last[1] += 1;
        total_cost += 1;
    }
    return target_nb_bits;
}

/// Builds a Huffman table whose codes are at most `max_nb_bits` long.
/// Returns the longest code length.
pub fn hufBuildCTable(ct: *HufCTable, count: []const u32, max_symbol_value: u32, max_nb_bits_in: u32) Error!u32 {
    var max_nb_bits = max_nb_bits_in;
    if (max_nb_bits == 0) max_nb_bits = huf_tablelog_default;
    var nodes0: [2 * (huf_symbolvalue_max + 1)]NodeElt = @splat(.{});
    const node = nodes0[1..];
    hufSort(node, count, max_symbol_value);
    const non_null_rank = hufBuildTree(&nodes0, max_symbol_value);
    max_nb_bits = hufSetMaxHeight(node, non_null_rank, max_nb_bits);
    if (max_nb_bits > huf_tablelog_max) return error.Generic;

    var nb_per_rank: [huf_tablelog_max + 1]u16 = @splat(0);
    var val_per_rank: [huf_tablelog_max + 1]u16 = @splat(0);
    for (0..non_null_rank + 1) |n| nb_per_rank[node[n].nb_bits] += 1;
    {
        var min: u16 = 0;
        var n: usize = max_nb_bits;
        while (n > 0) : (n -= 1) {
            val_per_rank[n] = min;
            min += nb_per_rank[n];
            min >>= 1;
        }
    }
    const alphabet = max_symbol_value + 1;
    for (0..alphabet) |n| ct.nb_bits[node[n].byte] = node[n].nb_bits;
    for (0..alphabet) |n| {
        const nb = ct.nb_bits[n];
        if (nb > 0) {
            ct.value[n] = val_per_rank[nb];
        }
        val_per_rank[nb] +%= 1;
    }
    ct.table_log = max_nb_bits;
    ct.max_symbol_value = max_symbol_value;
    return max_nb_bits;
}

const max_fse_tablelog_for_huff_header = 6;
const WeightTable = FseCTable(max_fse_tablelog_for_huff_header, huf_tablelog_max);

fn hufCompressWeights(dst: []u8, weights: []const u8) Error!usize {
    var count: [huf_tablelog_max + 1]u32 = undefined;
    var norm: [huf_tablelog_max + 1]i16 = undefined;
    var max_symbol: u32 = huf_tablelog_max;
    if (weights.len <= 1) return 0;
    {
        const max_count = histCount(&count, &max_symbol, weights);
        if (max_count == weights.len) return 1;
        if (max_count == 1) return 0;
    }
    const table_log = fseOptimalTableLog(max_fse_tablelog_for_huff_header, weights.len, max_symbol);
    _ = try fseNormalizeCount(&norm, table_log, &count, weights.len, max_symbol, false);
    var op: usize = 0;
    op += try fseWriteNCount(dst, &norm, max_symbol, table_log);
    var ct: WeightTable = .{};
    try ct.build(&norm, max_symbol, table_log);
    const c_size = fseCompressUsingCTable(WeightTable, dst[op..], weights, &ct);
    if (c_size == 0) return 0;
    return op + c_size;
}

/// Writes the description of a Huffman table.
pub fn hufWriteCTable(dst: []u8, ct: *const HufCTable, max_symbol_value: u32, huff_log: u32) Error!usize {
    var bits_to_weight: [huf_tablelog_max + 1]u8 = undefined;
    var weight: [huf_symbolvalue_max + 1]u8 = undefined;
    bits_to_weight[0] = 0;
    var n: u32 = 1;
    while (n < huff_log + 1) : (n += 1) bits_to_weight[n] = @intCast(huff_log + 1 - n);
    for (0..max_symbol_value) |s| weight[s] = bits_to_weight[ct.nb_bits[s]];

    if (dst.len < 1) return error.DstSizeTooSmall;
    {
        const h_size = try hufCompressWeights(dst[1..], weight[0..max_symbol_value]);
        if (h_size > 1 and h_size < max_symbol_value / 2) {
            dst[0] = @intCast(h_size);
            return h_size + 1;
        }
    }
    if (max_symbol_value > 256 - 128) return error.Generic;
    if (((max_symbol_value + 1) / 2) + 1 > dst.len) return error.DstSizeTooSmall;
    dst[0] = @intCast(128 + (max_symbol_value - 1));
    weight[max_symbol_value] = 0;
    var s: usize = 0;
    while (s < max_symbol_value) : (s += 2) dst[s / 2 + 1] = (weight[s] << 4) + weight[s + 1];
    return ((max_symbol_value + 1) / 2) + 1;
}

/// Encodes `src` from its last byte to its first into one stream.
/// Returns 0 when the stream does not fit.
pub fn hufCompress1X(dst: []u8, src: []const u8, ct: *const HufCTable) usize {
    if (dst.len < 8) return 0;
    var w = BitWriter.init(dst) catch return 0;
    var n = src.len;
    while (n > 0) {
        n -= 1;
        const s = src[n];
        w.put(ct.value[s], ct.nb_bits[s]);
    }
    return w.close();
}

pub fn hufCompress4X(dst: []u8, src: []const u8, ct: *const HufCTable) usize {
    const segment = (src.len + 3) / 4;
    if (dst.len < 6 + 1 + 1 + 1 + 8) return 0;
    if (src.len < 12) return 0;
    var op: usize = 6;
    var ip: usize = 0;
    for (0..4) |i| {
        const len = if (i < 3) segment else src.len - ip;
        const c_size = hufCompress1X(dst[op..], src[ip..][0..len], ct);
        if (c_size == 0 or c_size > 65535) return 0;
        if (i < 3) std.mem.writeInt(u16, dst[i * 2 ..][0..2], @intCast(c_size), .little);
        op += c_size;
        ip += len;
    }
    return op;
}

pub const HufRepeat = enum { none, check, valid };

pub const HufFlags = struct {
    prefer_repeat: bool = false,
    optimal_depth: bool = false,
    suspect_uncompressible: bool = false,
};

fn hufCompressCTable(dst: []u8, op: usize, src: []const u8, four: bool, ct: *const HufCTable) usize {
    const c_size = if (four) hufCompress4X(dst[op..], src, ct) else hufCompress1X(dst[op..], src, ct);
    if (c_size == 0) return 0;
    const total = op + c_size;
    if (total >= src.len - 1) return 0;
    return total;
}

fn hufCardinality(count: []const u32, max_symbol_value: u32) u32 {
    var c: u32 = 0;
    for (0..max_symbol_value + 1) |i| {
        if (count[i] != 0) c += 1;
    }
    return c;
}

pub fn hufOptimalTableLog(max_table_log: u32, src_size: usize, max_symbol_value: u32, table: *HufCTable, count: []const u32, flags: HufFlags) u32 {
    if (!flags.optimal_depth) return fseOptimalTableLogInternal(max_table_log, src_size, max_symbol_value, 1);
    var dst: [512]u8 = undefined;
    const cardinality = hufCardinality(count, max_symbol_value);
    const min_table_log = highbit32(cardinality) + 1;
    var opt_size: usize = std.math.maxInt(usize) - 1;
    var opt_log = max_table_log;
    var guess = min_table_log;
    while (guess <= max_table_log) : (guess += 1) {
        const max_bits = hufBuildCTable(table, count, max_symbol_value, guess) catch continue;
        if (max_bits < guess and guess > min_table_log) break;
        const h_size = hufWriteCTable(&dst, table, max_symbol_value, max_bits) catch continue;
        const new_size = table.estimateCompressedSize(count, max_symbol_value) + h_size;
        if (new_size > opt_size + 1) break;
        if (new_size < opt_size) {
            opt_size = new_size;
            opt_log = guess;
        }
    }
    return opt_log;
}

const suspect_incompressible_sample_size = 4096;
const suspect_incompressible_sample_ratio = 10;

/// Compresses literals with Huffman (`HUF_compress_internal`). Returns
/// the size written, 1 when the input is one repeated byte (written to
/// `dst[0]`), or 0 when it does not compress.
pub fn hufCompress(dst: []u8, src: []const u8, max_symbol_value_in: u32, huff_log_in: u32, four: bool, old: *HufCTable, repeat: *HufRepeat, flags: HufFlags) Error!usize {
    var max_symbol_value = max_symbol_value_in;
    var huff_log = huff_log_in;
    var count: [huf_symbolvalue_max + 1]u32 = undefined;
    if (src.len == 0) return 0;
    if (dst.len == 0) return 0;
    if (huff_log > huf_tablelog_max) return error.TableLogTooLarge;
    if (max_symbol_value == 0) max_symbol_value = huf_symbolvalue_max;
    if (huff_log == 0) huff_log = huf_tablelog_default;

    if (flags.prefer_repeat and repeat.* == .valid)
        return hufCompressCTable(dst, 0, src, four, old);

    if (flags.suspect_uncompressible and src.len >= suspect_incompressible_sample_size * suspect_incompressible_sample_ratio) {
        var largest_total: usize = 0;
        var msv_begin = max_symbol_value;
        largest_total += histCount(&count, &msv_begin, src[0..suspect_incompressible_sample_size]);
        var msv_end = max_symbol_value;
        largest_total += histCount(&count, &msv_end, src[src.len - suspect_incompressible_sample_size ..]);
        if (largest_total <= ((2 * suspect_incompressible_sample_size) >> 7) + 4) return 0;
    }

    {
        const largest = histCount(&count, &max_symbol_value, src);
        if (largest == src.len) {
            dst[0] = src[0];
            return 1;
        }
        if (largest <= (src.len >> 7) + 4) return 0;
    }

    if (repeat.* == .check and !old.validate(&count, max_symbol_value)) repeat.* = .none;
    if (flags.prefer_repeat and repeat.* != .none)
        return hufCompressCTable(dst, 0, src, four, old);

    var table: HufCTable = .{};
    huff_log = hufOptimalTableLog(huff_log, src.len, max_symbol_value, &table, &count, flags);
    huff_log = try hufBuildCTable(&table, &count, max_symbol_value, huff_log);
    const h_size = try hufWriteCTable(dst, &table, max_symbol_value, huff_log);
    if (repeat.* != .none) {
        const old_size = old.estimateCompressedSize(&count, max_symbol_value);
        const new_size = table.estimateCompressedSize(&count, max_symbol_value);
        if (old_size <= h_size + new_size or h_size + 12 >= src.len)
            return hufCompressCTable(dst, 0, src, four, old);
    }
    if (h_size + 12 >= src.len) return 0;
    repeat.* = .none;
    old.* = table;
    return hufCompressCTable(dst, h_size, src, four, &table);
}
