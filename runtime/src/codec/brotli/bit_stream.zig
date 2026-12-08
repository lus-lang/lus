//! The Brotli bit stream: meta-block headers, Huffman codes, context maps,
//! block switches, and the commands of a meta-block (brotli 1.1.0,
//! enc/brotli_bit_stream.c).

const std = @import("std");
const common = @import("common.zig");
const entropy = @import("entropy.zig");
const static_codes = @import("static_codes.zig");

const BitWriter = common.BitWriter;
const Command = common.Command;
const HuffmanTree = entropy.HuffmanTree;
const Allocator = std.mem.Allocator;

pub fn blockLengthPrefixCode(len: u32) u32 {
    var code: u32 = if (len >= 177) (if (len >= 753) 20 else 14) else (if (len >= 41) 7 else 0);
    while (code < common.num_block_len_symbols - 1 and len >= common.prefix_code_ranges[code + 1].offset) code += 1;
    return code;
}

const BlockTypeCodeCalculator = struct {
    last_type: usize = 1,
    second_last_type: usize = 0,

    fn next(self: *BlockTypeCodeCalculator, block_type: u8) usize {
        const type_code: usize = if (block_type == self.last_type + 1) 1 else if (block_type == self.second_last_type) 0 else @as(usize, block_type) + 2;
        self.second_last_type = self.last_type;
        self.last_type = block_type;
        return type_code;
    }
};

fn encodeMlen(length: usize, bits: *u64, numbits: *usize, nibblesbits: *u64) void {
    const lg: usize = if (length == 1) 1 else common.log2FloorNonZero(length - 1) + 1;
    const mnibbles = (if (lg < 16) 16 else lg + 3) / 4;
    nibblesbits.* = mnibbles - 4;
    numbits.* = mnibbles * 4;
    bits.* = length - 1;
}

inline fn storeCommandExtra(cmd: *const Command, w: *BitWriter) void {
    const copylen_code = cmd.copyLenCode();
    const inscode = common.insertLengthCode(cmd.insert_len);
    const copycode = common.copyLengthCode(copylen_code);
    const insnumextra = common.ins_extra[inscode];
    const insextraval: u64 = cmd.insert_len - common.ins_base[inscode];
    const copyextraval: u64 = copylen_code - common.copy_base[copycode];
    const bits = (copyextraval << @intCast(insnumextra)) | insextraval;
    w.writeBits(insnumextra + common.copy_extra[copycode], bits);
}

const BlockSplitCode = struct {
    type_code_calculator: BlockTypeCodeCalculator = .{},
    type_depths: [common.max_block_type_symbols]u8 = @splat(0),
    type_bits: [common.max_block_type_symbols]u16 = @splat(0),
    length_depths: [common.num_block_len_symbols]u8 = @splat(0),
    length_bits: [common.num_block_len_symbols]u16 = @splat(0),
};

pub fn storeVarLenUint8(n: usize, w: *BitWriter) void {
    if (n == 0) {
        w.writeBits(1, 0);
    } else {
        const nbits = common.log2FloorNonZero(n);
        w.writeBits(1, 1);
        w.writeBits(3, nbits);
        w.writeBits(nbits, n - (@as(usize, 1) << @intCast(nbits)));
    }
}

fn storeCompressedMetaBlockHeader(is_final_block: bool, length: usize, w: *BitWriter) void {
    var lenbits: u64 = undefined;
    var nlenbits: usize = undefined;
    var nibblesbits: u64 = undefined;
    w.writeBits(1, @intFromBool(is_final_block));
    if (is_final_block) w.writeBits(1, 0);
    encodeMlen(length, &lenbits, &nlenbits, &nibblesbits);
    w.writeBits(2, nibblesbits);
    w.writeBits(nlenbits, lenbits);
    if (!is_final_block) w.writeBits(1, 0);
}

fn storeUncompressedMetaBlockHeader(length: usize, w: *BitWriter) void {
    var lenbits: u64 = undefined;
    var nlenbits: usize = undefined;
    var nibblesbits: u64 = undefined;
    w.writeBits(1, 0);
    encodeMlen(length, &lenbits, &nlenbits, &nibblesbits);
    w.writeBits(2, nibblesbits);
    w.writeBits(nlenbits, lenbits);
    w.writeBits(1, 1);
}

const storage_order = [common.code_length_codes]u8{ 1, 2, 3, 4, 0, 5, 17, 6, 16, 7, 8, 9, 10, 11, 12, 13, 14, 15 };

fn storeHuffmanTreeOfHuffmanTreeToBitMask(num_codes: i32, code_length_bitdepth: []const u8, w: *BitWriter) void {
    const symbols = [6]u8{ 0, 7, 3, 2, 1, 15 };
    const lengths = [6]u8{ 2, 4, 3, 2, 2, 4 };
    var skip_some: usize = 0;
    var codes_to_store: usize = common.code_length_codes;
    if (num_codes > 1) {
        while (codes_to_store > 0) : (codes_to_store -= 1) {
            if (code_length_bitdepth[storage_order[codes_to_store - 1]] != 0) break;
        }
    }
    if (code_length_bitdepth[storage_order[0]] == 0 and code_length_bitdepth[storage_order[1]] == 0) {
        skip_some = 2;
        if (code_length_bitdepth[storage_order[2]] == 0) skip_some = 3;
    }
    w.writeBits(2, skip_some);
    var i = skip_some;
    while (i < codes_to_store) : (i += 1) {
        const l = code_length_bitdepth[storage_order[i]];
        w.writeBits(lengths[l], symbols[l]);
    }
}

fn storeHuffmanTreeToBitMask(tree: []const u8, extra: []const u8, depth: []const u8, symbols: []const u16, w: *BitWriter) void {
    for (tree, extra) |ix, e| {
        w.writeBits(depth[ix], symbols[ix]);
        switch (ix) {
            entropy.repeat_previous_code_length => w.writeBits(2, e),
            entropy.repeat_zero_code_length => w.writeBits(3, e),
            else => {},
        }
    }
}

fn storeSimpleHuffmanTree(depths: []const u8, symbols: *[4]usize, num_symbols: usize, max_bits: usize, w: *BitWriter) void {
    w.writeBits(2, 1);
    w.writeBits(2, num_symbols - 1);
    for (0..num_symbols) |i| {
        var j = i + 1;
        while (j < num_symbols) : (j += 1) {
            if (depths[symbols[j]] < depths[symbols[i]]) std.mem.swap(usize, &symbols[j], &symbols[i]);
        }
    }
    for (symbols[0..num_symbols]) |s| w.writeBits(max_bits, s);
    if (num_symbols == 4) w.writeBits(1, if (depths[symbols[0]] == 1) 1 else 0);
}

/// Stores the code lengths of a complex Huffman code.
pub fn storeHuffmanTree(depths: []const u8, tree: []HuffmanTree, w: *BitWriter) void {
    var huffman_tree: [common.num_command_symbols]u8 = undefined;
    var huffman_tree_extra_bits: [common.num_command_symbols]u8 = undefined;
    var huffman_tree_size: usize = 0;
    var code_length_bitdepth: [common.code_length_codes]u8 = @splat(0);
    var code_length_bitdepth_symbols: [common.code_length_codes]u16 = @splat(0);
    var huffman_tree_histogram: [common.code_length_codes]u32 = @splat(0);
    var num_codes: i32 = 0;
    var code: usize = 0;
    entropy.writeHuffmanTree(depths, &huffman_tree_size, &huffman_tree, &huffman_tree_extra_bits);
    for (huffman_tree[0..huffman_tree_size]) |t| huffman_tree_histogram[t] += 1;
    for (huffman_tree_histogram, 0..) |h, i| {
        if (h != 0) {
            if (num_codes == 0) {
                code = i;
                num_codes = 1;
            } else if (num_codes == 1) {
                num_codes = 2;
                break;
            }
        }
    }
    entropy.createHuffmanTree(&huffman_tree_histogram, 5, tree, &code_length_bitdepth);
    entropy.convertBitDepthsToSymbols(&code_length_bitdepth, &code_length_bitdepth_symbols);
    storeHuffmanTreeOfHuffmanTreeToBitMask(num_codes, &code_length_bitdepth, w);
    if (num_codes == 1) code_length_bitdepth[code] = 0;
    storeHuffmanTreeToBitMask(huffman_tree[0..huffman_tree_size], huffman_tree_extra_bits[0..huffman_tree_size], &code_length_bitdepth, &code_length_bitdepth_symbols, w);
}

/// Builds a Huffman code for `histogram` into `depth` and `bits` and
/// stores it.
pub fn buildAndStoreHuffmanTree(histogram: []const u32, alphabet_size: usize, tree: []HuffmanTree, depth: []u8, bits: []u16, w: *BitWriter) void {
    var count: usize = 0;
    var s4 = [4]usize{ 0, 0, 0, 0 };
    var max_bits: usize = 0;
    for (histogram, 0..) |h, i| {
        if (h != 0) {
            if (count < 4) {
                s4[count] = i;
            } else if (count > 4) {
                break;
            }
            count += 1;
        }
    }
    var max_bits_counter = alphabet_size - 1;
    while (max_bits_counter != 0) : (max_bits_counter >>= 1) max_bits += 1;
    if (count <= 1) {
        w.writeBits(4, 1);
        w.writeBits(max_bits, s4[0]);
        depth[s4[0]] = 0;
        bits[s4[0]] = 0;
        return;
    }
    @memset(depth[0..histogram.len], 0);
    entropy.createHuffmanTree(histogram, 15, tree, depth);
    entropy.convertBitDepthsToSymbols(depth[0..histogram.len], bits);
    if (count <= 4) {
        storeSimpleHuffmanTree(depth, &s4, count, max_bits, w);
    } else {
        storeHuffmanTree(depth[0..histogram.len], tree, w);
    }
}

fn sortByCount(v0: *const HuffmanTree, v1: *const HuffmanTree) bool {
    return v0.total_count < v1.total_count;
}

fn storeStaticCodeLengthCode(w: *BitWriter) void {
    w.writeBits(40, 0x0000FF_55555554);
}

pub fn storeStaticCommandHuffmanTree(w: *BitWriter) void {
    w.writeBits(56, 0x926244_16307003);
    w.writeBits(3, 0);
}

pub fn storeStaticDistanceHuffmanTree(w: *BitWriter) void {
    w.writeBits(28, 0x0369DC03);
}

/// Builds a Huffman code of at most 14 bits from a histogram whose counts
/// sum to `histogram_total` and stores it with the static code of code
/// lengths.
pub fn buildAndStoreHuffmanTreeFast(tree: []HuffmanTree, histogram: []const u32, histogram_total: usize, max_bits: usize, depth: []u8, bits: []u16, w: *BitWriter) void {
    var count: usize = 0;
    var symbols = [4]usize{ 0, 0, 0, 0 };
    var length: usize = 0;
    var total = histogram_total;
    while (total != 0) {
        if (histogram[length] != 0) {
            if (count < 4) symbols[count] = length;
            count += 1;
            total -= histogram[length];
        }
        length += 1;
    }
    if (count <= 1) {
        w.writeBits(4, 1);
        w.writeBits(max_bits, symbols[0]);
        depth[symbols[0]] = 0;
        bits[symbols[0]] = 0;
        return;
    }
    @memset(depth[0..length], 0);
    var count_limit: u32 = 1;
    while (true) : (count_limit *%= 2) {
        var node: usize = 0;
        var l = length;
        while (l != 0) {
            l -= 1;
            if (histogram[l] != 0) {
                tree[node] = .{ .total_count = @max(histogram[l], count_limit), .index_left = -1, .index_right_or_value = @intCast(l) };
                node += 1;
            }
        }
        const n = node;
        const sentinel: HuffmanTree = .{ .total_count = std.math.maxInt(u32), .index_left = -1, .index_right_or_value = -1 };
        var i: usize = 0;
        var j: usize = n + 1;
        entropy.sortItems(HuffmanTree, tree[0..n], sortByCount);
        tree[node] = sentinel;
        tree[node + 1] = sentinel;
        node += 2;
        var k: usize = n - 1;
        while (k > 0) : (k -= 1) {
            var left: usize = undefined;
            var right: usize = undefined;
            if (tree[i].total_count <= tree[j].total_count) {
                left = i;
                i += 1;
            } else {
                left = j;
                j += 1;
            }
            if (tree[i].total_count <= tree[j].total_count) {
                right = i;
                i += 1;
            } else {
                right = j;
                j += 1;
            }
            tree[node - 1].total_count = tree[left].total_count +% tree[right].total_count;
            tree[node - 1].index_left = @intCast(left);
            tree[node - 1].index_right_or_value = @intCast(right);
            tree[node] = sentinel;
            node += 1;
        }
        if (entropy.setDepth(@intCast(2 * n - 1), tree, depth, 14)) break;
    }
    entropy.convertBitDepthsToSymbols(depth[0..length], bits);
    if (count <= 4) {
        w.writeBits(2, 1);
        w.writeBits(2, count - 1);
        for (0..count) |a| {
            var b = a + 1;
            while (b < count) : (b += 1) {
                if (depth[symbols[b]] < depth[symbols[a]]) std.mem.swap(usize, &symbols[b], &symbols[a]);
            }
        }
        for (symbols[0..count]) |s| w.writeBits(max_bits, s);
        if (count == 4) w.writeBits(1, if (depth[symbols[0]] == 1) 1 else 0);
    } else {
        var previous_value: u8 = 8;
        storeStaticCodeLengthCode(w);
        var i: usize = 0;
        while (i < length) {
            const value = depth[i];
            var reps: usize = 1;
            var k = i + 1;
            while (k < length and depth[k] == value) : (k += 1) reps += 1;
            i += reps;
            if (value == 0) {
                w.writeBits(static_codes.zero_reps_depth[reps], static_codes.zero_reps_bits[reps]);
            } else {
                if (previous_value != value) {
                    w.writeBits(static_codes.code_length_depth[value], static_codes.code_length_bits[value]);
                    reps -= 1;
                }
                if (reps < 3) {
                    while (reps != 0) : (reps -= 1) {
                        w.writeBits(static_codes.code_length_depth[value], static_codes.code_length_bits[value]);
                    }
                } else {
                    reps -= 3;
                    w.writeBits(static_codes.non_zero_reps_depth[reps], static_codes.non_zero_reps_bits[reps]);
                }
                previous_value = value;
            }
        }
    }
}

fn moveToFrontTransform(v_in: []const u32, v_out: []u32) void {
    if (v_in.len == 0) return;
    var mtf: [256]u8 = undefined;
    var max_value = v_in[0];
    for (v_in[1..]) |v| {
        if (v > max_value) max_value = v;
    }
    for (0..max_value + 1) |i| mtf[i] = @intCast(i);
    const mtf_size = max_value + 1;
    for (v_in, 0..) |v, i| {
        const index = std.mem.indexOfScalar(u8, mtf[0..mtf_size], @intCast(v)).?;
        v_out[i] = @intCast(index);
        const value = mtf[index];
        var k = index;
        while (k != 0) : (k -= 1) mtf[k] = mtf[k - 1];
        mtf[0] = value;
    }
}

fn runLengthCodeZeros(in_size: usize, v: []u32, out_size: *usize, max_run_length_prefix: *u32) void {
    var max_reps: u32 = 0;
    var i: usize = 0;
    while (i < in_size) {
        var reps: u32 = 0;
        while (i < in_size and v[i] != 0) : (i += 1) {}
        while (i < in_size and v[i] == 0) : (i += 1) reps += 1;
        max_reps = @max(reps, max_reps);
    }
    var max_prefix: u32 = if (max_reps > 0) common.log2FloorNonZero(max_reps) else 0;
    max_prefix = @min(max_prefix, max_run_length_prefix.*);
    max_run_length_prefix.* = max_prefix;
    out_size.* = 0;
    i = 0;
    while (i < in_size) {
        if (v[i] != 0) {
            v[out_size.*] = v[i] + max_run_length_prefix.*;
            i += 1;
            out_size.* += 1;
        } else {
            var reps: u32 = 1;
            var k = i + 1;
            while (k < in_size and v[k] == 0) : (k += 1) reps += 1;
            i += reps;
            while (reps != 0) {
                if (reps < (@as(u32, 2) << @intCast(max_prefix))) {
                    const run_length_prefix = common.log2FloorNonZero(reps);
                    const extra_bits = reps - (@as(u32, 1) << @intCast(run_length_prefix));
                    v[out_size.*] = run_length_prefix + (extra_bits << 9);
                    out_size.* += 1;
                    break;
                } else {
                    const extra_bits = (@as(u32, 1) << @intCast(max_prefix)) - 1;
                    v[out_size.*] = max_prefix + (extra_bits << 9);
                    reps -= (@as(u32, 2) << @intCast(max_prefix)) - 1;
                    out_size.* += 1;
                }
            }
        }
    }
}

const EncodeContextMapArena = struct {
    histogram: [common.max_context_map_symbols]u32 = @splat(0),
    depths: [common.max_context_map_symbols]u8 = @splat(0),
    bits: [common.max_context_map_symbols]u16 = @splat(0),
};

fn encodeContextMap(gpa: Allocator, arena: *EncodeContextMapArena, context_map: []const u32, num_clusters: usize, tree: []HuffmanTree, w: *BitWriter) Allocator.Error!void {
    var max_run_length_prefix: u32 = 6;
    var num_rle_symbols: usize = 0;
    const symbol_mask: u32 = (1 << 9) - 1;
    storeVarLenUint8(num_clusters - 1, w);
    if (num_clusters == 1) return;
    const rle_symbols = try gpa.alloc(u32, context_map.len);
    defer gpa.free(rle_symbols);
    moveToFrontTransform(context_map, rle_symbols);
    runLengthCodeZeros(context_map.len, rle_symbols, &num_rle_symbols, &max_run_length_prefix);
    @memset(&arena.histogram, 0);
    for (rle_symbols[0..num_rle_symbols]) |s| arena.histogram[s & symbol_mask] += 1;
    const use_rle = max_run_length_prefix > 0;
    w.writeBits(1, @intFromBool(use_rle));
    if (use_rle) w.writeBits(4, max_run_length_prefix - 1);
    const n = num_clusters + max_run_length_prefix;
    buildAndStoreHuffmanTree(arena.histogram[0..n], n, tree, &arena.depths, &arena.bits, w);
    for (rle_symbols[0..num_rle_symbols]) |s| {
        const rle_symbol = s & symbol_mask;
        const extra_bits_val = s >> 9;
        w.writeBits(arena.depths[rle_symbol], arena.bits[rle_symbol]);
        if (rle_symbol > 0 and rle_symbol <= max_run_length_prefix) w.writeBits(rle_symbol, extra_bits_val);
    }
    w.writeBits(1, 1);
}

fn storeBlockSwitch(code: *BlockSplitCode, block_len: u32, block_type: u8, is_first_block: bool, w: *BitWriter) void {
    const typecode = code.type_code_calculator.next(block_type);
    if (!is_first_block) w.writeBits(code.type_depths[typecode], code.type_bits[typecode]);
    const lencode = blockLengthPrefixCode(block_len);
    const len_nextra = common.prefix_code_ranges[lencode].nbits;
    const len_extra = block_len - common.prefix_code_ranges[lencode].offset;
    w.writeBits(code.length_depths[lencode], code.length_bits[lencode]);
    w.writeBits(len_nextra, len_extra);
}

fn buildAndStoreBlockSplitCode(types: []const u8, lengths: []const u32, num_types: usize, tree: []HuffmanTree, code: *BlockSplitCode, w: *BitWriter) void {
    var type_histo: [common.max_block_type_symbols]u32 = @splat(0);
    var length_histo: [common.num_block_len_symbols]u32 = @splat(0);
    var calc: BlockTypeCodeCalculator = .{};
    for (types, lengths, 0..) |t, l, i| {
        const type_code = calc.next(t);
        if (i != 0) type_histo[type_code] += 1;
        length_histo[blockLengthPrefixCode(l)] += 1;
    }
    storeVarLenUint8(num_types - 1, w);
    if (num_types > 1) {
        buildAndStoreHuffmanTree(type_histo[0 .. num_types + 2], num_types + 2, tree, &code.type_depths, &code.type_bits, w);
        buildAndStoreHuffmanTree(&length_histo, common.num_block_len_symbols, tree, &code.length_depths, &code.length_bits, w);
        storeBlockSwitch(code, lengths[0], types[0], true, w);
    }
}

fn storeTrivialContextMap(arena: *EncodeContextMapArena, num_types: usize, context_bits: usize, tree: []HuffmanTree, w: *BitWriter) void {
    storeVarLenUint8(num_types - 1, w);
    if (num_types > 1) {
        const repeat_code = context_bits - 1;
        const repeat_bits = (@as(usize, 1) << @intCast(repeat_code)) - 1;
        const alphabet_size = num_types + repeat_code;
        @memset(arena.histogram[0..alphabet_size], 0);
        w.writeBits(1, 1);
        w.writeBits(4, repeat_code - 1);
        arena.histogram[repeat_code] = @intCast(num_types);
        arena.histogram[0] = 1;
        var i = context_bits;
        while (i < alphabet_size) : (i += 1) arena.histogram[i] = 1;
        buildAndStoreHuffmanTree(arena.histogram[0..alphabet_size], alphabet_size, tree, &arena.depths, &arena.bits, w);
        for (0..num_types) |t| {
            const code = if (t == 0) 0 else t + context_bits - 1;
            w.writeBits(arena.depths[code], arena.bits[code]);
            w.writeBits(arena.depths[repeat_code], arena.bits[repeat_code]);
            w.writeBits(repeat_code, repeat_bits);
        }
        w.writeBits(1, 1);
    }
}

const BlockEncoder = struct {
    histogram_length: usize,
    num_block_types: usize,
    block_types: []const u8,
    block_lengths: []const u32,
    block_split_code: BlockSplitCode = .{},
    block_ix: usize = 0,
    block_len: usize,
    entropy_ix: usize = 0,
    depths: []u8 = &.{},
    bits: []u16 = &.{},

    fn init(histogram_length: usize, num_block_types: usize, split: *const common.BlockSplit) BlockEncoder {
        const lengths = split.lengthSlice();
        return .{
            .histogram_length = histogram_length,
            .num_block_types = num_block_types,
            .block_types = split.typeSlice(),
            .block_lengths = lengths,
            .block_len = if (lengths.len == 0) 0 else lengths[0],
        };
    }

    fn deinit(self: *BlockEncoder, gpa: Allocator) void {
        gpa.free(self.depths);
        gpa.free(self.bits);
    }

    fn buildAndStoreBlockSwitchEntropyCodes(self: *BlockEncoder, tree: []HuffmanTree, w: *BitWriter) void {
        buildAndStoreBlockSplitCode(self.block_types, self.block_lengths, self.num_block_types, tree, &self.block_split_code, w);
    }

    fn buildAndStoreEntropyCodes(self: *BlockEncoder, gpa: Allocator, comptime H: type, histograms: []const H, alphabet_size: usize, tree: []HuffmanTree, w: *BitWriter) Allocator.Error!void {
        const table_size = histograms.len * self.histogram_length;
        self.depths = try gpa.alloc(u8, table_size);
        @memset(self.depths, 0);
        self.bits = try gpa.alloc(u16, table_size);
        @memset(self.bits, 0);
        for (histograms, 0..) |*h, i| {
            const ix = i * self.histogram_length;
            buildAndStoreHuffmanTree(h.data[0..self.histogram_length], alphabet_size, tree, self.depths[ix..], self.bits[ix..], w);
        }
    }

    fn storeSymbol(self: *BlockEncoder, symbol: usize, w: *BitWriter) void {
        if (self.block_len == 0) {
            self.block_ix += 1;
            const block_len = self.block_lengths[self.block_ix];
            const block_type = self.block_types[self.block_ix];
            self.block_len = block_len;
            self.entropy_ix = @as(usize, block_type) * self.histogram_length;
            storeBlockSwitch(&self.block_split_code, block_len, block_type, false, w);
        }
        self.block_len -= 1;
        const ix = self.entropy_ix + symbol;
        w.writeBits(self.depths[ix], self.bits[ix]);
    }

    fn storeSymbolWithContext(self: *BlockEncoder, symbol: usize, ctx: usize, context_map: []const u32, w: *BitWriter, comptime context_bits: u6) void {
        if (self.block_len == 0) {
            self.block_ix += 1;
            const block_len = self.block_lengths[self.block_ix];
            const block_type = self.block_types[self.block_ix];
            self.block_len = block_len;
            self.entropy_ix = @as(usize, block_type) << context_bits;
            storeBlockSwitch(&self.block_split_code, block_len, block_type, false, w);
        }
        self.block_len -= 1;
        const histo_ix = context_map[self.entropy_ix + ctx];
        const ix = histo_ix * self.histogram_length + symbol;
        w.writeBits(self.depths[ix], self.bits[ix]);
    }
};

/// Stores a meta-block with block splits and context maps.
pub fn storeMetaBlock(
    gpa: Allocator,
    input: []const u8,
    start_pos: usize,
    length: usize,
    mask: usize,
    prev_byte_in: u8,
    prev_byte2_in: u8,
    is_last: bool,
    params: *const common.Params,
    literal_context_mode: common.ContextType,
    commands: []const Command,
    mb: *const common.MetaBlockSplit,
    w: *BitWriter,
) Allocator.Error!void {
    var pos = start_pos;
    var prev_byte = prev_byte_in;
    var prev_byte2 = prev_byte2_in;
    const num_distance_symbols = params.dist.alphabet_size_max;
    const num_effective_distance_symbols = params.dist.alphabet_size_limit;
    const lut = common.contextLut(literal_context_mode);
    const dist = &params.dist;
    storeCompressedMetaBlockHeader(is_last, length, w);
    const tree = try gpa.alloc(HuffmanTree, common.max_huffman_tree_size);
    defer gpa.free(tree);
    var arena: EncodeContextMapArena = .{};
    var literal_enc = BlockEncoder.init(common.num_literal_symbols, mb.literal_split.num_types, &mb.literal_split);
    defer literal_enc.deinit(gpa);
    var command_enc = BlockEncoder.init(common.num_command_symbols, mb.command_split.num_types, &mb.command_split);
    defer command_enc.deinit(gpa);
    var distance_enc = BlockEncoder.init(num_effective_distance_symbols, mb.distance_split.num_types, &mb.distance_split);
    defer distance_enc.deinit(gpa);
    literal_enc.buildAndStoreBlockSwitchEntropyCodes(tree, w);
    command_enc.buildAndStoreBlockSwitchEntropyCodes(tree, w);
    distance_enc.buildAndStoreBlockSwitchEntropyCodes(tree, w);
    w.writeBits(2, dist.distance_postfix_bits);
    w.writeBits(4, dist.num_direct_distance_codes >> @intCast(dist.distance_postfix_bits));
    for (0..mb.literal_split.num_types) |_| w.writeBits(2, @backingInt(literal_context_mode));
    if (mb.literal_context_map.len == 0) {
        storeTrivialContextMap(&arena, mb.literal_histograms.len, common.literal_context_bits, tree, w);
    } else {
        try encodeContextMap(gpa, &arena, mb.literal_context_map, mb.literal_histograms.len, tree, w);
    }
    if (mb.distance_context_map.len == 0) {
        storeTrivialContextMap(&arena, mb.distance_histograms.len, common.distance_context_bits, tree, w);
    } else {
        try encodeContextMap(gpa, &arena, mb.distance_context_map, mb.distance_histograms.len, tree, w);
    }
    try literal_enc.buildAndStoreEntropyCodes(gpa, common.HistogramLiteral, mb.literal_histograms, common.num_literal_symbols, tree, w);
    try command_enc.buildAndStoreEntropyCodes(gpa, common.HistogramCommand, mb.command_histograms, common.num_command_symbols, tree, w);
    try distance_enc.buildAndStoreEntropyCodes(gpa, common.HistogramDistance, mb.distance_histograms, num_distance_symbols, tree, w);
    for (commands) |*cmd| {
        command_enc.storeSymbol(cmd.cmd_prefix, w);
        storeCommandExtra(cmd, w);
        if (mb.literal_context_map.len == 0) {
            var j = cmd.insert_len;
            while (j != 0) : (j -= 1) {
                literal_enc.storeSymbol(input[pos & mask], w);
                pos += 1;
            }
        } else {
            var j = cmd.insert_len;
            while (j != 0) : (j -= 1) {
                const ctx = common.context(prev_byte, prev_byte2, lut);
                const literal = input[pos & mask];
                literal_enc.storeSymbolWithContext(literal, ctx, mb.literal_context_map, w, common.literal_context_bits);
                prev_byte2 = prev_byte;
                prev_byte = literal;
                pos += 1;
            }
        }
        pos += cmd.copyLen();
        if (cmd.copyLen() != 0) {
            prev_byte2 = input[(pos - 2) & mask];
            prev_byte = input[(pos - 1) & mask];
            if (cmd.cmd_prefix >= 128) {
                const dist_code = cmd.dist_prefix & 0x3FF;
                const distnumextra = cmd.dist_prefix >> 10;
                const distextra: u64 = cmd.dist_extra;
                if (mb.distance_context_map.len == 0) {
                    distance_enc.storeSymbol(dist_code, w);
                } else {
                    distance_enc.storeSymbolWithContext(dist_code, cmd.distanceContext(), mb.distance_context_map, w, common.distance_context_bits);
                }
                w.writeBits(distnumextra, distextra);
            }
        }
    }
    if (is_last) w.jumpToByteBoundary();
}

fn buildHistograms(input: []const u8, start_pos: usize, mask: usize, commands: []const Command, lit: *common.HistogramLiteral, cmd_histo: *common.HistogramCommand, dist_histo: *common.HistogramDistance) void {
    var pos = start_pos;
    for (commands) |*cmd| {
        cmd_histo.add(cmd.cmd_prefix);
        var j = cmd.insert_len;
        while (j != 0) : (j -= 1) {
            lit.add(input[pos & mask]);
            pos += 1;
        }
        pos += cmd.copyLen();
        if (cmd.copyLen() != 0 and cmd.cmd_prefix >= 128) dist_histo.add(cmd.dist_prefix & 0x3FF);
    }
}

fn storeDataWithHuffmanCodes(input: []const u8, start_pos: usize, mask: usize, commands: []const Command, lit_depth: []const u8, lit_bits: []const u16, cmd_depth: []const u8, cmd_bits: []const u16, dist_depth: []const u8, dist_bits: []const u16, w: *BitWriter) void {
    var pos = start_pos;
    for (commands) |*cmd| {
        const cmd_code = cmd.cmd_prefix;
        w.writeBits(cmd_depth[cmd_code], cmd_bits[cmd_code]);
        storeCommandExtra(cmd, w);
        // The literals, in at most two runs where the ring buffer wraps.
        const insert: usize = cmd.insert_len;
        const from = pos & mask;
        const head = @min(insert, mask + 1 - from);
        w.writeSymbols(input[from..][0..head], lit_depth, lit_bits);
        w.writeSymbols(input[0 .. insert - head], lit_depth, lit_bits);
        pos += insert;
        pos += cmd.copyLen();
        if (cmd.copyLen() != 0 and cmd.cmd_prefix >= 128) {
            const dist_code = cmd.dist_prefix & 0x3FF;
            const distnumextra = cmd.dist_prefix >> 10;
            w.writeBits(dist_depth[dist_code], dist_bits[dist_code]);
            w.writeBits(distnumextra, cmd.dist_extra);
        }
    }
}

const MetablockArena = struct {
    lit_histo: common.HistogramLiteral,
    cmd_histo: common.HistogramCommand,
    dist_histo: common.HistogramDistance,
    lit_depth: [common.num_literal_symbols]u8,
    lit_bits: [common.num_literal_symbols]u16,
    cmd_depth: [common.num_command_symbols]u8,
    cmd_bits: [common.num_command_symbols]u16,
    dist_depth: [common.max_simple_distance_alphabet_size]u8,
    dist_bits: [common.max_simple_distance_alphabet_size]u16,
    tree: [common.max_huffman_tree_size]HuffmanTree,

    fn create(gpa: Allocator) Allocator.Error!*MetablockArena {
        const a = try gpa.create(MetablockArena);
        @memset(&a.lit_depth, 0);
        @memset(&a.lit_bits, 0);
        @memset(&a.cmd_depth, 0);
        @memset(&a.cmd_bits, 0);
        @memset(&a.dist_depth, 0);
        @memset(&a.dist_bits, 0);
        a.lit_histo.clear();
        a.cmd_histo.clear();
        a.dist_histo.clear();
        return a;
    }
};

/// Stores a meta-block with one Huffman code for each alphabet.
pub fn storeMetaBlockTrivial(gpa: Allocator, input: []const u8, start_pos: usize, length: usize, mask: usize, is_last: bool, params: *const common.Params, commands: []const Command, w: *BitWriter) Allocator.Error!void {
    const a = try MetablockArena.create(gpa);
    defer gpa.destroy(a);
    const num_distance_symbols = params.dist.alphabet_size_max;
    storeCompressedMetaBlockHeader(is_last, length, w);
    buildHistograms(input, start_pos, mask, commands, &a.lit_histo, &a.cmd_histo, &a.dist_histo);
    w.writeBits(13, 0);
    buildAndStoreHuffmanTree(&a.lit_histo.data, common.num_literal_symbols, &a.tree, &a.lit_depth, &a.lit_bits, w);
    buildAndStoreHuffmanTree(&a.cmd_histo.data, common.num_command_symbols, &a.tree, &a.cmd_depth, &a.cmd_bits, w);
    buildAndStoreHuffmanTree(a.dist_histo.data[0..common.max_simple_distance_alphabet_size], num_distance_symbols, &a.tree, &a.dist_depth, &a.dist_bits, w);
    storeDataWithHuffmanCodes(input, start_pos, mask, commands, &a.lit_depth, &a.lit_bits, &a.cmd_depth, &a.cmd_bits, &a.dist_depth, &a.dist_bits, w);
    if (is_last) w.jumpToByteBoundary();
}

/// Stores a meta-block with fast Huffman codes, or the static command and
/// distance codes when it has at most 128 commands.
pub fn storeMetaBlockFast(gpa: Allocator, input: []const u8, start_pos: usize, length: usize, mask: usize, is_last: bool, params: *const common.Params, commands: []const Command, w: *BitWriter) Allocator.Error!void {
    const a = try MetablockArena.create(gpa);
    defer gpa.destroy(a);
    const num_distance_symbols = params.dist.alphabet_size_max;
    const distance_alphabet_bits = common.log2FloorNonZero(num_distance_symbols - 1) + 1;
    storeCompressedMetaBlockHeader(is_last, length, w);
    w.writeBits(13, 0);
    if (commands.len <= 128) {
        var histogram: [common.num_literal_symbols]u32 = @splat(0);
        var pos = start_pos;
        var num_literals: usize = 0;
        for (commands) |*cmd| {
            var j = cmd.insert_len;
            while (j != 0) : (j -= 1) {
                histogram[input[pos & mask]] += 1;
                pos += 1;
            }
            num_literals += cmd.insert_len;
            pos += cmd.copyLen();
        }
        buildAndStoreHuffmanTreeFast(&a.tree, &histogram, num_literals, 8, &a.lit_depth, &a.lit_bits, w);
        storeStaticCommandHuffmanTree(w);
        storeStaticDistanceHuffmanTree(w);
        storeDataWithHuffmanCodes(input, start_pos, mask, commands, &a.lit_depth, &a.lit_bits, &static_codes.static_command_code_depth, &static_codes.static_command_code_bits, &static_codes.static_distance_code_depth, &static_codes.static_distance_code_bits, w);
    } else {
        buildHistograms(input, start_pos, mask, commands, &a.lit_histo, &a.cmd_histo, &a.dist_histo);
        buildAndStoreHuffmanTreeFast(&a.tree, &a.lit_histo.data, a.lit_histo.total_count, 8, &a.lit_depth, &a.lit_bits, w);
        buildAndStoreHuffmanTreeFast(&a.tree, &a.cmd_histo.data, a.cmd_histo.total_count, 10, &a.cmd_depth, &a.cmd_bits, w);
        buildAndStoreHuffmanTreeFast(&a.tree, &a.dist_histo.data, a.dist_histo.total_count, distance_alphabet_bits, &a.dist_depth, &a.dist_bits, w);
        storeDataWithHuffmanCodes(input, start_pos, mask, commands, &a.lit_depth, &a.lit_bits, &a.cmd_depth, &a.cmd_bits, &a.dist_depth, &a.dist_bits, w);
    }
    if (is_last) w.jumpToByteBoundary();
}

/// Stores `len` bytes of the ring buffer at `position` uncompressed.
pub fn storeUncompressedMetaBlock(is_final_block: bool, input: []const u8, position: usize, mask: usize, len_in: usize, w: *BitWriter) void {
    var len = len_in;
    var masked_pos = position & mask;
    storeUncompressedMetaBlockHeader(len, w);
    w.jumpToByteBoundary();
    if (masked_pos + len > mask + 1) {
        const len1 = mask + 1 - masked_pos;
        @memcpy(w.buf[w.pos >> 3 ..][0..len1], input[masked_pos..][0..len1]);
        w.pos += len1 << 3;
        len -= len1;
        masked_pos = 0;
    }
    @memcpy(w.buf[w.pos >> 3 ..][0..len], input[masked_pos..][0..len]);
    w.pos += len << 3;
    w.prepareStorage();
    if (is_final_block) {
        w.writeBits(1, 1);
        w.writeBits(1, 1);
        w.jumpToByteBoundary();
    }
}
