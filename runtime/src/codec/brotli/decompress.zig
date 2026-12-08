//! A Brotli decoder for the format of RFC 7932, including the large window
//! extension.
//!
//! The decoder accepts exactly the streams that the one-shot decoder of
//! google/brotli accepts, and it produces the same output. Bytes after the
//! end of the stream are ignored, as the reference ignores them. The oracle
//! tests in `oracle_test.zig` compare the two decoders on encoder output,
//! the reference test files, and mutated streams.

const std = @import("std");
const tables = @import("tables.zig");

/// `Truncated` means the stream ends before its last meta-block, and
/// `Corrupt` that its structure is invalid.
pub const Error = error{ Corrupt, Truncated, OutputTooLarge, OutOfMemory };

pub const Options = struct {
    /// Accept the large window extension, with windows of up to 1 GiB.
    large_window: bool = false,
};

/// The static dictionary of RFC 7932, appendix A.
pub const dictionary: *const [122784]u8 = @embedFile("dictionary.bin");

/// The offset in `dictionary` of the words of each length.
pub const dict_offsets = [25]u32{
    0,      0,      0,      0,      0,      4096,   9216,   21504,  35840,
    44032,  53248,  63488,  74752,  87040,  93696,  100864, 104704, 106752,
    108928, 113536, 115968, 118528, 119872, 121280, 122016,
};

/// The base two logarithm of the number of words of each length.
pub const dict_size_bits = [25]u5{ 0, 0, 0, 0, 10, 10, 11, 11, 10, 10, 10, 10, 10, 9, 9, 8, 7, 7, 8, 7, 7, 6, 6, 5, 5 };

const num_transforms = 121;
const window_gap = 16;
const max_allowed_distance = 0x7FFFFFFC;
const max_distance_bits = 24;
const large_max_distance_bits = 62;
const literal_context_bits = 6;
const distance_context_bits = 2;
const root_bits = 8;
const max_code_length = 15;
const block_size_cap = 1 << 24;

// Room past the end of a write for the wide copies and the dictionary
// transforms, which may write up to three bytes past a word.
const slack = 64;

const code_length_order = [18]u8{ 1, 2, 3, 4, 0, 5, 17, 6, 16, 7, 8, 9, 10, 11, 12, 13, 14, 15 };
const code_length_prefix_length = [16]u8{ 2, 2, 2, 3, 2, 2, 2, 4, 2, 2, 2, 3, 2, 2, 2, 4 };
const code_length_prefix_value = [16]u8{ 0, 4, 3, 2, 0, 4, 3, 1, 0, 4, 3, 2, 0, 4, 3, 5 };

const BlockLenRange = struct { offset: u16, nbits: u8 };
const block_len_ranges = [26]BlockLenRange{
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

// Reads the stream from the least significant bit of each byte. Bytes past
// the end of the input read as zero, and `overrun` tells whether a read
// went past the end. The decoder checks it before it reports success and
// once per command, so a stream that runs out fails where the reference
// asks for more input.
const BitReader = struct {
    src: []const u8,
    next: usize,
    val: u64,
    avail: u32,

    fn init(src: []const u8) BitReader {
        var r: BitReader = .{ .src = src, .next = 0, .val = 0, .avail = 0 };
        r.refill();
        return r;
    }

    // Leaves at least 56 bits in `val`.
    inline fn refill(r: *BitReader) void {
        if (r.next + 8 <= r.src.len) {
            r.val |= std.mem.readInt(u64, r.src[r.next..][0..8], .little) << @intCast(r.avail);
            r.next += (63 - r.avail) >> 3;
            r.avail |= 56;
        } else r.refillSlow();
    }

    fn refillSlow(r: *BitReader) void {
        while (r.avail <= 56) {
            const b: u64 = if (r.next < r.src.len) r.src[r.next] else 0;
            r.val |= b << @intCast(r.avail);
            r.next += 1;
            r.avail += 8;
        }
    }

    inline fn peek(r: *const BitReader, n: u32) u64 {
        return r.val & ((@as(u64, 1) << @intCast(n)) - 1);
    }

    inline fn drop(r: *BitReader, n: u32) void {
        r.val >>= @intCast(n);
        r.avail -= n;
    }

    // Reads up to 56 bits.
    inline fn read(r: *BitReader, n: u32) u64 {
        r.refill();
        const v = r.peek(n);
        r.drop(n);
        return v;
    }

    // Reads up to 62 bits.
    inline fn readWide(r: *BitReader, n: u32) u64 {
        if (n <= 32) return r.read(n);
        const lo = r.read(32);
        return lo | (r.read(n - 32) << 32);
    }

    fn consumed(r: *const BitReader) usize {
        return r.next * 8 - r.avail;
    }

    fn overrun(r: *const BitReader) bool {
        return r.consumed() > r.src.len * 8;
    }

    // Skips to the next byte boundary. Returns whether the skipped bits are
    // zero.
    fn alignByte(r: *BitReader) bool {
        const pad = r.avail & 7;
        if (pad == 0) return true;
        return r.read(pad) == 0;
    }

    // The offset of the next byte, at a byte boundary.
    fn bytePos(r: *const BitReader) usize {
        return r.consumed() / 8;
    }

    fn seekByte(r: *BitReader, pos: usize) void {
        r.next = pos;
        r.val = 0;
        r.avail = 0;
    }
};

// A decoding table entry: a symbol and the bits it takes, or in a root
// table, a link to a second level table of `bits - root_bits` index bits.
const Entry = packed struct(u32) { value: u16, bits: u8, _: u8 = 0 };

inline fn reverseBits(x: u32, n: u5) u32 {
    return @bitReverse(x) >> @intCast(@as(u6, 32) - n);
}

fn replicate(table: []Entry, first: usize, step: usize, e: Entry) void {
    var i = first;
    while (i < table.len) : (i += step) table[i] = e;
}

// The index bits of the second level table that starts at a code of
// length `len`, from the counts of the codes not yet placed.
fn nextTableBits(count: []const u16, len_in: u32) u32 {
    var len = len_in;
    var left: i32 = @as(i32, 1) << @intCast(len - root_bits);
    while (len < max_code_length) {
        left -= count[len];
        if (left <= 0) break;
        len += 1;
        left <<= 1;
    }
    return len - root_bits;
}

// Builds the table of a complete canonical code from its code lengths and
// appends it to `codes`. Returns the offset of the table.
fn buildTable(gpa: std.mem.Allocator, codes: *std.ArrayList(Entry), lengths: []const u8) Error!u32 {
    var count: [max_code_length + 1]u16 = @splat(0);
    for (lengths) |l| count[l] += 1;
    count[0] = 0;
    var offs: [max_code_length + 2]u16 = @splat(0);
    for (1..max_code_length + 1) |l| offs[l + 1] = offs[l] + count[l];
    var sorted: [1128]u16 = undefined;
    var n: usize = 0;
    for (lengths, 0..) |l, s| if (l != 0) {
        sorted[offs[l]] = @intCast(s);
        offs[l] += 1;
        n += 1;
    };
    var next_code: [max_code_length + 1]u32 = @splat(0);
    var code: u32 = 0;
    for (1..max_code_length + 1) |l| {
        code = (code + count[l - 1]) << 1;
        next_code[l] = code;
    }
    const start = codes.items.len;
    const root_size: usize = 1 << root_bits;
    try codes.appendNTimes(gpa, .{ .value = 0, .bits = 0 }, root_size);
    var remaining = count;
    var prefix_open: ?u32 = null;
    var sub_start: usize = 0;
    var sub_size: usize = 0;
    for (sorted[0..n]) |s| {
        const len: u32 = lengths[s];
        const c = next_code[len];
        next_code[len] += 1;
        const table = codes.items[start..];
        if (len <= root_bits) {
            replicate(table[0..root_size], reverseBits(c, @intCast(len)), @as(usize, 1) << @intCast(len), .{ .value = s, .bits = @intCast(len) });
        } else {
            const l = len - root_bits;
            const prefix = c >> @intCast(l);
            if (prefix_open != prefix) {
                const sub_bits = nextTableBits(&remaining, len);
                sub_start = codes.items.len - start;
                sub_size = @as(usize, 1) << @intCast(sub_bits);
                try codes.appendNTimes(gpa, .{ .value = 0, .bits = 0 }, sub_size);
                const ri = reverseBits(prefix, root_bits);
                codes.items[start + ri] = .{ .value = @intCast(sub_start - ri), .bits = @intCast(sub_bits + root_bits) };
                prefix_open = prefix;
            }
            const low = c & ((@as(u32, 1) << @intCast(l)) - 1);
            replicate(codes.items[start + sub_start ..][0..sub_size], reverseBits(low, @intCast(l)), @as(usize, 1) << @intCast(l), .{ .value = s, .bits = @intCast(l) });
        }
        remaining[len] -= 1;
    }
    return @intCast(start);
}

// A table whose every entry is one symbol that takes no bits.
fn buildSingle(gpa: std.mem.Allocator, codes: *std.ArrayList(Entry), sym: u16) Error!u32 {
    const start = codes.items.len;
    try codes.appendNTimes(gpa, .{ .value = sym, .bits = 0 }, 1 << root_bits);
    return @intCast(start);
}

inline fn readSymbol(table: []const Entry, r: *BitReader) u16 {
    r.refill();
    const idx: usize = @intCast(r.peek(root_bits));
    const e = table[idx];
    if (e.bits <= root_bits) {
        r.drop(e.bits);
        return e.value;
    }
    r.drop(root_bits);
    const e2 = table[idx + e.value + @as(usize, @intCast(r.peek(e.bits - root_bits)))];
    r.drop(e2.bits);
    return e2.value;
}

// `readSymbol` without the refill, for a caller that has refilled for
// this symbol.
inline fn readSymbolFast(table: [*]const Entry, r: *BitReader) u16 {
    const idx: usize = @intCast(r.peek(root_bits));
    const e = table[idx];
    if (e.bits <= root_bits) {
        r.drop(e.bits);
        return e.value;
    }
    r.drop(root_bits);
    const e2 = table[idx + e.value + @as(usize, @intCast(r.peek(e.bits - root_bits)))];
    r.drop(e2.bits);
    return e2.value;
}

// The number of bits of `x`, which the reference calls `Log2Floor`.
fn bitLength(x: u32) u32 {
    return 32 - @clz(x);
}

// The alphabet sizes of a tree group: symbols at or above `limit` never
// occur, and `max` sets the width of the symbols of a simple code.
const Alphabet = struct { max: u32, limit: u32 };

const Decoder = struct {
    gpa: std.mem.Allocator,
    br: BitReader,
    out: []u8,
    pos: usize,
    max_size: usize,
    window_bits: u32,
    large_window: bool,
    max_backward: i64,
    dist_rb: [4]i64 = .{ 16, 15, 11, 4 },
    dist_rb_idx: u32 = 0,
    codes: std.ArrayList(Entry) = .empty,
    // The state of one meta-block.
    remaining: i64 = 0,
    num_types: [3]u32 = undefined,
    type_trees: [3]u32 = undefined,
    len_trees: [3]u32 = undefined,
    block_length: [3]u32 = undefined,
    block_type_rb: [6]u32 = undefined,
    context_modes: [256]u8 = undefined,
    context_map: []u8 = &.{},
    dist_context_map: []u8 = &.{},
    literal_trees: []u32 = &.{},
    command_trees: []u32 = &.{},
    distance_trees: []u32 = &.{},
    postfix_bits: u32 = 0,
    ndirect: u32 = 0,
    dist_extra: [1128]u8 = undefined,
    dist_offset: [1128]u32 = undefined,

    fn deinit(d: *Decoder) void {
        d.codes.deinit(d.gpa);
        d.freeMetaBlock();
        d.gpa.free(d.out);
    }

    fn freeMetaBlock(d: *Decoder) void {
        d.gpa.free(d.context_map);
        d.gpa.free(d.dist_context_map);
        d.gpa.free(d.literal_trees);
        d.gpa.free(d.command_trees);
        d.gpa.free(d.distance_trees);
        d.context_map = &.{};
        d.dist_context_map = &.{};
        d.literal_trees = &.{};
        d.command_trees = &.{};
        d.distance_trees = &.{};
    }

    fn tree(d: *const Decoder, off: u32) []const Entry {
        return d.codes.items[off..];
    }

    // Grows the output so `n` more bytes and the slack fit.
    fn reserve(d: *Decoder, n: usize) Error!void {
        if (d.pos + n > d.max_size) return error.OutputTooLarge;
        const want = d.pos + n + slack;
        if (want <= d.out.len) return;
        const cap = @max(want, @min(d.out.len * 2, d.max_size + slack));
        d.out = try d.gpa.realloc(d.out, cap);
    }

    // `DecodeWindowBits`, for the first bits of the stream.
    fn readWindowBits(d: *Decoder) Error!void {
        const br = &d.br;
        const allow_large = d.large_window;
        d.large_window = false;
        if (br.read(1) == 0) {
            d.window_bits = 16;
            return;
        }
        var n = br.read(3);
        if (n != 0) {
            d.window_bits = @intCast(17 + n);
            return;
        }
        n = br.read(3);
        if (n == 1) {
            if (!allow_large) return error.Corrupt;
            if (br.read(1) == 1) return error.Corrupt;
            const bits: u32 = @intCast(br.read(6));
            if (bits < 10 or bits > 30) return error.Corrupt;
            d.large_window = true;
            d.window_bits = bits;
            return;
        }
        d.window_bits = if (n != 0) @intCast(8 + n) else 17;
    }

    // `DecodeVarLenUint8`: a number in 0..255.
    fn readVarLenUint8(d: *Decoder) u32 {
        const br = &d.br;
        if (br.read(1) == 0) return 0;
        const n: u32 = @intCast(br.read(3));
        if (n == 0) return 1;
        return (@as(u32, 1) << @intCast(n)) + @as(u32, @intCast(br.read(n)));
    }

    // `ReadHuffmanCode`. Appends the table to `codes` and returns its
    // offset.
    fn readHuffmanCode(d: *Decoder, alphabet: Alphabet) Error!u32 {
        const br = &d.br;
        const kind = br.read(2);
        if (kind == 1) {
            const max_bits = bitLength(alphabet.max - 1);
            const num: usize = @intCast(br.read(2));
            var syms: [4]u16 = undefined;
            for (0..num + 1) |i| {
                const v = br.read(max_bits);
                if (v >= alphabet.limit) return error.Corrupt;
                syms[i] = @intCast(v);
            }
            for (0..num) |i| for (i + 1..num + 1) |k| if (syms[i] == syms[k]) return error.Corrupt;
            var lengths: [1128]u8 = undefined;
            const width = alphabet.limit;
            @memset(lengths[0..width], 0);
            switch (num) {
                0 => return buildSingle(d.gpa, &d.codes, syms[0]),
                1 => {
                    lengths[syms[0]] = 1;
                    lengths[syms[1]] = 1;
                },
                2 => {
                    lengths[syms[0]] = 1;
                    lengths[syms[1]] = 2;
                    lengths[syms[2]] = 2;
                },
                else => {
                    if (br.read(1) == 0) {
                        for (syms) |s| lengths[s] = 2;
                    } else {
                        lengths[syms[0]] = 1;
                        lengths[syms[1]] = 2;
                        lengths[syms[2]] = 3;
                        lengths[syms[3]] = 3;
                    }
                },
            }
            return buildTable(d.gpa, &d.codes, lengths[0..width]);
        }
        // A complex code: the code lengths of the code length code, then
        // the code lengths of the symbols.
        var cl_lengths: [18]u8 = @splat(0);
        var space: u32 = 32;
        var num_codes: u32 = 0;
        var i: usize = @intCast(kind);
        while (i < 18) : (i += 1) {
            br.refill();
            const ix: usize = @intCast(br.peek(4));
            br.drop(code_length_prefix_length[ix]);
            const v = code_length_prefix_value[ix];
            cl_lengths[code_length_order[i]] = v;
            if (v != 0) {
                space -%= @as(u32, 32) >> @intCast(v);
                num_codes += 1;
                if (space -% 1 >= 32) break;
            }
        }
        if (!(num_codes == 1 or space == 0)) return error.Corrupt;
        // The code length code, with 5 bit codes at most.
        var cl_table: [32]Entry = undefined;
        buildCodeLengthTable(&cl_table, &cl_lengths);
        var lengths: [1128]u8 = undefined;
        const limit = alphabet.limit;
        @memset(lengths[0..limit], 0);
        var symbol: u32 = 0;
        var repeat: u32 = 0;
        var sym_space: u32 = 32768;
        var prev_len: u32 = 8;
        var repeat_len: u32 = 0;
        while (symbol < limit and sym_space > 0) {
            br.refill();
            const e = cl_table[@intCast(br.peek(5))];
            br.drop(e.bits);
            const code_len: u32 = e.value;
            if (code_len < 16) {
                repeat = 0;
                if (code_len != 0) {
                    lengths[symbol] = @intCast(code_len);
                    prev_len = code_len;
                    sym_space -%= @as(u32, 32768) >> @intCast(code_len);
                }
                symbol += 1;
            } else {
                const extra: u32 = if (code_len == 16) 2 else 3;
                const delta_bits: u32 = @intCast(br.read(extra));
                const new_len: u32 = if (code_len == 16) prev_len else 0;
                if (repeat_len != new_len) {
                    repeat = 0;
                    repeat_len = new_len;
                }
                const old = repeat;
                if (repeat > 0) {
                    repeat -= 2;
                    repeat <<= @intCast(extra);
                }
                repeat += delta_bits + 3;
                const delta = repeat - old;
                if (symbol + delta > limit) return error.Corrupt;
                if (repeat_len != 0) {
                    @memset(lengths[symbol..][0..delta], @intCast(repeat_len));
                    sym_space -%= delta << @intCast(15 - repeat_len);
                }
                symbol += delta;
            }
        }
        if (sym_space != 0) return error.Corrupt;
        return buildTable(d.gpa, &d.codes, lengths[0..limit]);
    }

    // `ReadBlockLength`.
    fn readBlockLength(d: *Decoder, table: []const Entry) u32 {
        const code = readSymbol(table, &d.br);
        const range = block_len_ranges[code];
        return range.offset + @as(u32, @intCast(d.br.read(range.nbits)));
    }

    // `DecodeContextMap`. Returns the number of trees.
    fn readContextMap(d: *Decoder, size: usize, map: *[]u8) Error!u32 {
        const br = &d.br;
        const num_trees = d.readVarLenUint8() + 1;
        map.* = try d.gpa.alloc(u8, size);
        const m = map.*;
        if (num_trees <= 1) {
            @memset(m, 0);
            return num_trees;
        }
        var max_rle: u32 = 0;
        br.refill();
        if (br.peek(5) & 1 != 0) {
            max_rle = @as(u32, @intCast(br.peek(5) >> 1)) + 1;
            br.drop(5);
        } else br.drop(1);
        const alphabet_size = num_trees + max_rle;
        const mark = d.codes.items.len;
        defer d.codes.shrinkRetainingCapacity(mark);
        const t = try d.readHuffmanCode(.{ .max = alphabet_size, .limit = alphabet_size });
        var i: usize = 0;
        while (i < size) {
            if (br.overrun()) return error.Truncated;
            const code = readSymbol(d.tree(t), br);
            if (code == 0) {
                m[i] = 0;
                i += 1;
            } else if (code > max_rle) {
                m[i] = @intCast(code - max_rle);
                i += 1;
            } else {
                const reps: usize = (@as(usize, 1) << @intCast(code)) + @as(usize, @intCast(br.read(code)));
                if (i + reps > size) return error.Corrupt;
                @memset(m[i..][0..reps], 0);
                i += reps;
            }
        }
        if (br.read(1) != 0) inverseMoveToFront(m);
        return num_trees;
    }

    fn readTreeGroup(d: *Decoder, alphabet: Alphabet, n: u32) Error![]u32 {
        const trees = try d.gpa.alloc(u32, n);
        errdefer d.gpa.free(trees);
        for (trees) |*t| {
            if (d.br.overrun()) return error.Truncated;
            t.* = try d.readHuffmanCode(alphabet);
        }
        return trees;
    }

    // Points `trees` at the literal tree of each context of block type
    // `literal_type`. Returns whether every context uses the same tree.
    fn literalTrees(d: *const Decoder, literal_type: u32, trees: *[64][*]const Entry) bool {
        const slice = d.context_map[@as(usize, literal_type) << literal_context_bits ..][0..64];
        const base = d.codes.items.ptr;
        for (trees, slice) |*t, m| t.* = base + d.literal_trees[m];
        const first: @Vector(64, u8) = @splat(slice[0]);
        return @reduce(.And, @as(@Vector(64, u8), slice.*) == first);
    }

    // `DecodeBlockTypeAndLength` for tree type `t`.
    fn switchBlock(d: *Decoder, t: usize) Error!void {
        if (d.num_types[t] <= 1) return error.Corrupt;
        var block_type: u32 = readSymbol(d.tree(d.type_trees[t]), &d.br);
        d.block_length[t] = d.readBlockLength(d.tree(d.len_trees[t]));
        const rb = d.block_type_rb[t * 2 ..][0..2];
        if (block_type == 1) {
            block_type = rb[1] + 1;
        } else if (block_type == 0) {
            block_type = rb[0];
        } else block_type -= 2;
        if (block_type >= d.num_types[t]) block_type -= d.num_types[t];
        rb[0] = rb[1];
        rb[1] = block_type;
    }

    fn calculateDistanceLut(d: *Decoder, limit: u32) void {
        const postfix = @as(u32, 1) << @intCast(d.postfix_bits);
        var i: u32 = 16;
        var j: u32 = 0;
        while (j < d.ndirect) : (j += 1) {
            d.dist_extra[i] = 0;
            d.dist_offset[i] = j + 1;
            i += 1;
        }
        var bits: u32 = 1;
        var half: u32 = 0;
        while (i < limit) {
            const base = d.ndirect + ((((2 + half) << @intCast(bits)) - 4) << @intCast(d.postfix_bits)) + 1;
            j = 0;
            while (j < postfix) : (j += 1) {
                d.dist_extra[i] = @intCast(bits);
                d.dist_offset[i] = base + j;
                i += 1;
            }
            bits += half;
            half ^= 1;
        }
    }

    // Decodes one meta-block. Returns whether it was the last.
    fn metaBlock(d: *Decoder) Error!bool {
        const br = &d.br;
        if (br.overrun()) return error.Truncated;
        const is_last = br.read(1) == 1;
        if (is_last and br.read(1) == 1) return true;
        const nibbles_code = br.read(2);
        var is_uncompressed = false;
        if (nibbles_code == 3) {
            // Metadata: skipped.
            if (br.read(1) != 0) return error.Corrupt;
            const nbytes: u32 = @intCast(br.read(2));
            var len: usize = 0;
            for (0..nbytes) |i| {
                const b = br.read(8);
                if (i + 1 == nbytes and nbytes > 1 and b == 0) return error.Corrupt;
                len |= @as(usize, @intCast(b)) << @intCast(i * 8);
            }
            if (nbytes != 0) len += 1;
            if (!br.alignByte()) return error.Corrupt;
            if (br.overrun()) return error.Truncated;
            const at = br.bytePos();
            if (len > br.src.len - at) return error.Corrupt;
            br.seekByte(at + len);
            return is_last;
        }
        const nibbles: u32 = @intCast(nibbles_code + 4);
        var mlen: usize = 0;
        for (0..nibbles) |i| {
            const b = br.read(4);
            if (i + 1 == nibbles and nibbles > 4 and b == 0) return error.Corrupt;
            mlen |= @as(usize, @intCast(b)) << @intCast(i * 4);
        }
        mlen += 1;
        if (!is_last) is_uncompressed = br.read(1) == 1;
        if (is_uncompressed) {
            if (!br.alignByte()) return error.Corrupt;
            if (br.overrun()) return error.Truncated;
            const at = br.bytePos();
            if (mlen > br.src.len - at) return error.Corrupt;
            try d.reserve(mlen);
            @memcpy(d.out[d.pos..][0..mlen], br.src[at..][0..mlen]);
            d.pos += mlen;
            br.seekByte(at + mlen);
            return is_last;
        }
        try d.reserve(mlen);
        d.remaining = @intCast(mlen);
        try d.compressedHeader();
        try d.commands();
        d.freeMetaBlock();
        if (d.remaining < 0) return error.Corrupt;
        return is_last;
    }

    fn compressedHeader(d: *Decoder) Error!void {
        const br = &d.br;
        d.codes.clearRetainingCapacity();
        for (0..3) |t| {
            d.block_length[t] = block_size_cap;
            d.block_type_rb[t * 2] = 1;
            d.block_type_rb[t * 2 + 1] = 0;
            d.num_types[t] = d.readVarLenUint8() + 1;
            if (d.num_types[t] < 2) continue;
            const alphabet = d.num_types[t] + 2;
            d.type_trees[t] = try d.readHuffmanCode(.{ .max = alphabet, .limit = alphabet });
            d.len_trees[t] = try d.readHuffmanCode(.{ .max = 26, .limit = 26 });
            d.block_length[t] = d.readBlockLength(d.tree(d.len_trees[t]));
        }
        const bits: u32 = @intCast(br.read(6));
        d.postfix_bits = bits & 3;
        d.ndirect = (bits >> 2) << @intCast(d.postfix_bits);
        for (0..d.num_types[0]) |i| d.context_modes[i] = @intCast(br.read(2));
        const num_literal_trees = try d.readContextMap(@as(usize, d.num_types[0]) << literal_context_bits, &d.context_map);
        var alphabet_max = 16 + d.ndirect + (@as(u32, max_distance_bits) << @intCast(d.postfix_bits + 1));
        var alphabet_limit = alphabet_max;
        if (d.large_window) {
            alphabet_max = 16 + d.ndirect + (@as(u32, large_max_distance_bits) << @intCast(d.postfix_bits + 1));
            alphabet_limit = distanceCodeLimit(max_allowed_distance, d.postfix_bits, d.ndirect);
        }
        const num_dist_trees = try d.readContextMap(@as(usize, d.num_types[2]) << distance_context_bits, &d.dist_context_map);
        d.literal_trees = try d.readTreeGroup(.{ .max = 256, .limit = 256 }, num_literal_trees);
        d.command_trees = try d.readTreeGroup(.{ .max = 704, .limit = 704 }, d.num_types[1]);
        d.distance_trees = try d.readTreeGroup(.{ .max = alphabet_max, .limit = alphabet_limit }, num_dist_trees);
        d.calculateDistanceLut(alphabet_limit);
    }

    // `ProcessCommandsInternal` on a flat output.
    fn commands(d: *Decoder) Error!void {
        // The bit reader lives in a local, which the stores to the output
        // cannot alias, and goes back to `d` around the block switches.
        var br_local = d.br;
        const br = &br_local;
        defer d.br = br_local;
        var literal_type = d.block_type_rb[1];
        var lit_trees: [64][*]const Entry = undefined;
        var trivial = d.literalTrees(literal_type, &lit_trees);
        var context_lut: []const u8 = tables.context_lookup[@as(usize, d.context_modes[literal_type] & 3) << 9 ..][0..512];
        var dist_slice = d.dist_context_map;
        var command_tree = d.tree(d.command_trees[0]);
        const out = d.out;
        var pos = d.pos;
        defer d.pos = pos;
        while (true) {
            if (br.next > br.src.len + 16) return error.Corrupt;
            if (d.block_length[1] == 0) {
                d.br = br_local;
                try d.switchBlock(1);
                br_local = d.br;
                command_tree = d.tree(d.command_trees[d.block_type_rb[3]]);
            }
            const cmd = tables.cmd_lut[readSymbol(command_tree, br)];
            var distance_code: i64 = cmd.distance_code;
            var distance_context: u32 = cmd.context;
            var dist_tree_index: u32 = dist_slice[distance_context];
            // The extra bits of both lengths take at most 48 bits.
            br.refill();
            const insert: usize = cmd.insert_offset + @as(usize, @intCast(br.peek(cmd.insert_extra)));
            br.drop(cmd.insert_extra);
            const copy: usize = cmd.copy_offset + @as(usize, @intCast(br.peek(cmd.copy_extra)));
            br.drop(cmd.copy_extra);
            d.block_length[1] -%= 1;
            if (insert != 0) {
                d.remaining -= @intCast(insert);
                if (d.remaining < 0) return error.Corrupt;
                var left = insert;
                var p1: u8 = if (pos >= 1) out[pos - 1] else 0;
                var p2: u8 = if (pos >= 2) out[pos - 2] else 0;
                while (true) {
                    if (d.block_length[0] == 0) {
                        d.br = br_local;
                        try d.switchBlock(0);
                        br_local = d.br;
                        literal_type = d.block_type_rb[1];
                        trivial = d.literalTrees(literal_type, &lit_trees);
                        context_lut = tables.context_lookup[@as(usize, d.context_modes[literal_type] & 3) << 9 ..][0..512];
                    }
                    const n = @min(left, d.block_length[0]);
                    d.block_length[0] -= @intCast(n);
                    left -= n;
                    const end = pos + n;
                    // A symbol takes at most 15 bits, so one refill
                    // covers three literals.
                    if (trivial) {
                        const t = lit_trees[0];
                        while (end - pos >= 3) : (pos += 3) {
                            br.refill();
                            out[pos] = @truncate(readSymbolFast(t, br));
                            out[pos + 1] = @truncate(readSymbolFast(t, br));
                            out[pos + 2] = @truncate(readSymbolFast(t, br));
                        }
                        while (pos < end) : (pos += 1) {
                            br.refill();
                            out[pos] = @truncate(readSymbolFast(t, br));
                        }
                        p1 = if (pos >= 1) out[pos - 1] else 0;
                        p2 = if (pos >= 2) out[pos - 2] else 0;
                    } else {
                        while (end - pos >= 3) : (pos += 3) {
                            br.refill();
                            inline for (0..3) |k| {
                                const b: u8 = @truncate(readSymbolFast(lit_trees[context_lut[p1] | context_lut[256 + @as(usize, p2)]], br));
                                out[pos + k] = b;
                                p2 = p1;
                                p1 = b;
                            }
                        }
                        while (pos < end) : (pos += 1) {
                            br.refill();
                            const b: u8 = @truncate(readSymbolFast(lit_trees[context_lut[p1] | context_lut[256 + @as(usize, p2)]], br));
                            out[pos] = b;
                            p2 = p1;
                            p1 = b;
                        }
                    }
                    if (left == 0) break;
                }
                if (d.remaining <= 0) return;
            }
            // The distance.
            var distance: i64 = undefined;
            if (distance_code >= 0) {
                distance_context = 1;
                d.dist_rb_idx -%= 1;
                distance = d.dist_rb[d.dist_rb_idx & 3];
            } else {
                if (d.block_length[2] == 0) {
                    d.br = br_local;
                    try d.switchBlock(2);
                    br_local = d.br;
                    dist_slice = d.dist_context_map[d.block_type_rb[5] << distance_context_bits ..];
                    dist_tree_index = dist_slice[distance_context];
                }
                const code = readSymbol(d.tree(d.distance_trees[dist_tree_index]), br);
                d.block_length[2] -%= 1;
                distance_context = 0;
                if (code < 16) {
                    distance_code = code;
                    if (code <= 3) {
                        distance_context = @as(u32, 1) >> @intCast(code);
                        distance = d.dist_rb[(d.dist_rb_idx +% 3 -% code) & 3];
                        d.dist_rb_idx -%= distance_context;
                    } else {
                        const index_delta: u32 = if (code < 10) 3 else 2;
                        const base: u32 = if (code < 10) code - 4 else code - 10;
                        const delta: i64 = @as(i64, (@as(u32, 0x605142) >> @intCast(4 * base)) & 0xF) - 3;
                        distance = d.dist_rb[(d.dist_rb_idx +% index_delta) & 3] + delta;
                        if (distance <= 0) distance = 0x7FFFFFFF;
                    }
                } else {
                    const extra = d.dist_extra[code];
                    const bits = br.readWide(extra);
                    distance = @as(i64, d.dist_offset[code]) + @as(i64, @intCast(bits << @intCast(d.postfix_bits)));
                }
            }
            const max_distance: i64 = @min(@as(i64, @intCast(pos)), d.max_backward);
            if (distance > max_distance) {
                if (distance > max_allowed_distance) return error.Corrupt;
                if (copy < 4 or copy > 24) return error.Corrupt;
                const shift = dict_size_bits[copy];
                const address: u64 = @intCast(distance - max_distance - 1);
                const word_idx = address & ((@as(u64, 1) << shift) - 1);
                const transform_idx = address >> shift;
                d.dist_rb_idx +%= distance_context;
                if (transform_idx >= num_transforms) return error.Corrupt;
                const word = dictionary[dict_offsets[copy] + @as(usize, @intCast(word_idx)) * copy ..][0..copy];
                const len = transformWord(out[pos..], word, @intCast(transform_idx));
                if (len == 0 and distance <= 120) return error.Corrupt;
                if (@as(i64, @intCast(len)) > d.remaining) return error.Corrupt;
                pos += len;
                d.remaining -= @intCast(len);
            } else {
                d.dist_rb[d.dist_rb_idx & 3] = distance;
                d.dist_rb_idx +%= 1;
                if (@as(i64, @intCast(copy)) > d.remaining) return error.Corrupt;
                d.remaining -= @intCast(copy);
                copyMatch(out, pos, @intCast(distance), copy);
                pos += copy;
            }
            if (d.remaining <= 0) return;
        }
    }
};

// Copies `len` bytes from `distance` bytes back with the semantics of a
// byte by byte copy. The output has `slack` bytes of room past the end.
inline fn copyMatch(out: []u8, pos: usize, distance: usize, len: usize) void {
    const src = pos - distance;
    if (distance >= 16) {
        var i: usize = 0;
        while (i < len) : (i += 16) out[pos + i ..][0..16].* = out[src + i ..][0..16].*;
        return;
    }
    if (distance >= 8) {
        var i: usize = 0;
        while (i < len) : (i += 8) out[pos + i ..][0..8].* = out[src + i ..][0..8].*;
        return;
    }
    if (distance == 1) {
        @memset(out[pos..][0..len], out[src]);
        return;
    }
    // A short period: the first bytes one at a time up to a multiple of
    // the period of at least eight, then eight bytes at a time from that
    // far back.
    const period = distance * ((8 + distance - 1) / distance);
    const head = @min(len, period);
    for (0..head) |i| out[pos + i] = out[src + i];
    var i: usize = head;
    while (i < len) : (i += 8) out[pos + i ..][0..8].* = out[pos + i - period ..][0..8].*;
}

fn toUpperCase(p: []u8) usize {
    if (p[0] < 0xC0) {
        if (p[0] >= 'a' and p[0] <= 'z') p[0] ^= 32;
        return 1;
    }
    if (p[0] < 0xE0) {
        p[1] ^= 32;
        return 2;
    }
    p[2] ^= 5;
    return 3;
}

/// `BrotliTransformDictionaryWord` with the transforms of RFC 7932. Writes
/// the transformed word to `dst`, which has room for three bytes past it,
/// and returns its length.
pub fn transformWord(dst: []u8, word_in: []const u8, idx: usize) usize {
    const prefix = tables.prefix_suffix[tables.prefix_suffix_map[tables.transforms[idx * 3]]..];
    const t = tables.transforms[idx * 3 + 1];
    const suffix = tables.prefix_suffix[tables.prefix_suffix_map[tables.transforms[idx * 3 + 2]]..];
    var n: usize = 0;
    const plen = prefix[0];
    @memcpy(dst[0..plen], prefix[1..][0..plen]);
    n += plen;
    var word = word_in;
    var len: isize = @intCast(word.len);
    if (t <= 9) {
        len -= t;
    } else if (t >= 12 and t <= 20) {
        const skip = t - 11;
        len -= skip;
        if (len > 0) word = word[skip..];
    }
    if (len > 0) {
        const l: usize = @intCast(len);
        @memcpy(dst[n..][0..l], word[0..l]);
        n += l;
        if (t == 10) {
            _ = toUpperCase(dst[n - l ..]);
        } else if (t == 11) {
            var k: usize = n - l;
            var left: isize = len;
            while (left > 0) {
                const step = toUpperCase(dst[k..]);
                k += step;
                left -= @intCast(step);
            }
        }
    }
    const slen = suffix[0];
    @memcpy(dst[n..][0..slen], suffix[1..][0..slen]);
    return n + slen;
}

fn buildCodeLengthTable(table: *[32]Entry, lengths: *const [18]u8) void {
    var count: [6]u16 = @splat(0);
    var nonzero: usize = 0;
    var only: u16 = 0;
    for (lengths, 0..) |l, s| {
        count[l] += 1;
        if (l != 0) {
            nonzero += 1;
            only = @intCast(s);
        }
    }
    if (nonzero == 1) {
        @memset(table, .{ .value = only, .bits = 0 });
        return;
    }
    count[0] = 0;
    var next_code: [6]u32 = @splat(0);
    var code: u32 = 0;
    for (1..6) |l| {
        code = (code + count[l - 1]) << 1;
        next_code[l] = code;
    }
    for (1..6) |l| for (lengths, 0..) |cl, s| if (cl == l) {
        const c = next_code[l];
        next_code[l] += 1;
        replicate(table, reverseBits(c, @intCast(l)), @as(usize, 1) << @intCast(l), .{ .value = @intCast(s), .bits = @intCast(l) });
    };
}

fn inverseMoveToFront(v: []u8) void {
    var mtf: [256]u8 = undefined;
    for (&mtf, 0..) |*m, i| m.* = @intCast(i);
    for (v) |*x| {
        const index = x.*;
        const value = mtf[index];
        x.* = value;
        std.mem.copyBackwards(u8, mtf[1 .. @as(usize, index) + 1], mtf[0..index]);
        mtf[0] = value;
    }
}

// `BrotliCalculateDistanceCodeLimit`: the size of the distance alphabet
// whose distances stay at or below `max_distance`.
fn distanceCodeLimit(max_distance: u32, npostfix: u32, ndirect: u32) u32 {
    if (max_distance <= ndirect) return max_distance + 16;
    const forbidden = max_distance + 1;
    var offset = forbidden - ndirect - 1;
    const postfix = (@as(u32, 1) << @intCast(npostfix)) - 1;
    offset = (offset >> @intCast(npostfix)) + 4;
    var ndistbits: u32 = 0;
    var tmp = offset / 2;
    while (tmp != 0) : (tmp >>= 1) ndistbits += 1;
    ndistbits -= 1;
    const half = (offset >> @intCast(ndistbits)) & 1;
    var group = ((ndistbits - 1) << 1) | half;
    if (group == 0) return ndirect + 16;
    group -= 1;
    return ((group << @intCast(npostfix)) | postfix) + ndirect + 16 + 1;
}

/// Decompresses a Brotli stream whose output is at most `max_size` bytes.
pub fn decompressAlloc(gpa: std.mem.Allocator, src: []const u8, max_size: usize, opts: Options) Error![]u8 {
    var d: Decoder = .{
        .gpa = gpa,
        .br = BitReader.init(src),
        .out = &.{},
        .pos = 0,
        .max_size = max_size,
        .window_bits = 0,
        .large_window = opts.large_window,
        .max_backward = 0,
    };
    defer d.deinit();
    if (src.len == 0) return error.Truncated;
    // Most streams decode to a few times their size, so the output
    // usually needs no second allocation.
    d.out = try gpa.alloc(u8, @min(max_size, @max(src.len *| 4, 64 << 10)) + slack);
    try d.readWindowBits();
    d.max_backward = (@as(i64, 1) << @intCast(d.window_bits)) - window_gap;
    while (true) {
        const last = try d.metaBlock();
        if (last) break;
    }
    if (!d.br.alignByte()) return error.Corrupt;
    if (d.br.overrun()) return error.Truncated;
    const result = try gpa.realloc(d.out, d.pos);
    d.out = &.{};
    return result;
}

test "the static dictionary is the one of RFC 7932" {
    var h: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(dictionary, &h, .{});
    try std.testing.expectEqualSlices(u8, &.{ 0x20, 0xe4, 0x2e, 0xb1, 0xb5, 0x11, 0xc2, 0x18, 0x06, 0xd4, 0xd2, 0x27, 0xd0, 0x7e, 0x5d, 0xd0, 0x68, 0x77, 0xd8, 0xce, 0x7b, 0x3a, 0x81, 0x7f, 0x37, 0x8f, 0x31, 0x36, 0x53, 0xf3, 0x5c, 0x70 }, &h);
}

test "an empty stream decodes to nothing" {
    const out = try decompressAlloc(std.testing.allocator, &.{6}, 100, .{});
    defer std.testing.allocator.free(out);
    try std.testing.expectEqual(@as(usize, 0), out.len);
}
