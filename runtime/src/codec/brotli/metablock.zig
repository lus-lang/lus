//! The choice of literal contexts and the greedy block splits of a
//! meta-block for the qualities 4 to 9 (brotli 1.1.0, enc/metablock.c,
//! enc/metablock_inc.h, the context decisions of enc/encode.c, and
//! enc/utf8_util.c).

const std = @import("std");
const common = @import("common.zig");
const cost = @import("cost.zig");
const entropy = @import("entropy.zig");

const Allocator = std.mem.Allocator;
const Command = common.Command;
const ContextType = common.ContextType;
const HistogramLiteral = common.HistogramLiteral;
const MetaBlockSplit = common.MetaBlockSplit;
const BlockSplit = common.BlockSplit;
const Params = common.Params;

const max_number_of_block_types = 256;
const max_static_contexts = 13;
const min_utf8_ratio = 0.75;

fn parseAsUtf8(symbol: *u32, input: []const u8, size: usize) usize {
    if ((input[0] & 0x80) == 0) {
        symbol.* = input[0];
        if (symbol.* > 0) return 1;
    }
    if (size > 1 and (input[0] & 0xE0) == 0xC0 and (input[1] & 0xC0) == 0x80) {
        symbol.* = (@as(u32, input[0] & 0x1F) << 6) | (input[1] & 0x3F);
        if (symbol.* > 0x7F) return 2;
    }
    if (size > 2 and (input[0] & 0xF0) == 0xE0 and (input[1] & 0xC0) == 0x80 and (input[2] & 0xC0) == 0x80) {
        symbol.* = (@as(u32, input[0] & 0x0F) << 12) | (@as(u32, input[1] & 0x3F) << 6) | (input[2] & 0x3F);
        if (symbol.* > 0x7FF) return 3;
    }
    if (size > 3 and (input[0] & 0xF8) == 0xF0 and (input[1] & 0xC0) == 0x80 and (input[2] & 0xC0) == 0x80 and (input[3] & 0xC0) == 0x80) {
        symbol.* = (@as(u32, input[0] & 0x07) << 18) | (@as(u32, input[1] & 0x3F) << 12) | (@as(u32, input[2] & 0x3F) << 6) | (input[3] & 0x3F);
        if (symbol.* > 0xFFFF and symbol.* <= 0x10FFFF) return 4;
    }
    symbol.* = 0x110000 | @as(u32, input[0]);
    return 1;
}

/// Whether more than `min_fraction` of the bytes are in UTF-8 sequences.
pub fn isMostlyUtf8(data: []const u8, pos: usize, mask: usize, length: usize, min_fraction: f64) bool {
    var size_utf8: usize = 0;
    var i: usize = 0;
    while (i < length) {
        var symbol: u32 = undefined;
        const bytes_read = parseAsUtf8(&symbol, data[(pos + i) & mask ..], length - i);
        i += bytes_read;
        if (symbol < 0x110000) size_utf8 += bytes_read;
    }
    return @as(f64, @floatFromInt(size_utf8)) > min_fraction * @as(f64, @floatFromInt(length));
}

pub fn chooseContextMode(params: *const Params, data: []const u8, pos: usize, mask: usize, length: usize) ContextType {
    if (params.quality >= 10 and !isMostlyUtf8(data, pos, mask, length, min_utf8_ratio)) return .signed;
    return .utf8;
}

const static_context_map_continuation = [64]u32{
    1, 1, 2, 2, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
};

const static_context_map_simple_utf8 = [64]u32{
    0, 0, 1, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
};

const static_context_map_complex_utf8 = [64]u32{
    11, 11, 12, 12, 0, 0, 0,  0, 1, 1, 9, 9, 2, 2, 2, 2,
    1,  1,  1,  1,  8, 3, 3,  3, 1, 1, 1, 1, 2, 2, 2, 2,
    8,  4,  4,  4,  8, 7, 4,  4, 8, 0, 0, 0, 3, 3, 3, 3,
    5,  5,  10, 5,  5, 5, 10, 5, 6, 6, 6, 6, 6, 6, 6, 6,
};

fn chooseContextMap(quality: i32, bigram_histo: *const [9]u32, num_literal_contexts: *usize, literal_context_map: *?*const [64]u32) void {
    var monogram_histo: [3]u32 = @splat(0);
    var two_prefix_histo: [6]u32 = @splat(0);
    var dummy: usize = undefined;
    var ent: [4]f64 = undefined;
    for (0..9) |i| {
        monogram_histo[i % 3] += bigram_histo[i];
        two_prefix_histo[i % 6] += bigram_histo[i];
    }
    ent[1] = cost.shannonEntropy(&monogram_histo, &dummy);
    ent[2] = cost.shannonEntropy(two_prefix_histo[0..3], &dummy) + cost.shannonEntropy(two_prefix_histo[3..6], &dummy);
    ent[3] = 0;
    for (0..3) |i| ent[3] += cost.shannonEntropy(bigram_histo[3 * i ..][0..3], &dummy);
    const total: usize = @as(usize, monogram_histo[0]) + monogram_histo[1] + monogram_histo[2];
    ent[0] = 1.0 / @as(f64, @floatFromInt(total));
    ent[1] *= ent[0];
    ent[2] *= ent[0];
    ent[3] *= ent[0];
    if (quality < 7) ent[3] = ent[1] * 10;
    if (ent[1] - ent[2] < 0.2 and ent[1] - ent[3] < 0.2) {
        num_literal_contexts.* = 1;
    } else if (ent[2] - ent[3] < 0.02) {
        num_literal_contexts.* = 2;
        literal_context_map.* = &static_context_map_simple_utf8;
    } else {
        num_literal_contexts.* = 3;
        literal_context_map.* = &static_context_map_continuation;
    }
}

fn shouldUseComplexStaticContextMap(input: []const u8, start_pos_in: usize, length: usize, mask: usize, size_hint: usize, num_literal_contexts: *usize, literal_context_map: *?*const [64]u32) bool {
    if (size_hint < (1 << 20)) return false;
    var start_pos = start_pos_in;
    const end_pos = start_pos + length;
    var combined_histo: [32]u32 = @splat(0);
    var context_histo: [13 * 32]u32 = @splat(0);
    var total: u32 = 0;
    var dummy: usize = undefined;
    const utf8_lut = common.contextLut(.utf8);
    while (start_pos + 64 <= end_pos) : (start_pos += 4096) {
        const stride_end_pos = start_pos + 64;
        var prev2 = input[start_pos & mask];
        var prev1 = input[(start_pos + 1) & mask];
        var pos = start_pos + 2;
        while (pos < stride_end_pos) : (pos += 1) {
            const literal = input[pos & mask];
            const ctx: usize = static_context_map_complex_utf8[common.context(prev1, prev2, utf8_lut)];
            total += 1;
            combined_histo[literal >> 3] += 1;
            context_histo[(ctx << 5) + (literal >> 3)] += 1;
            prev2 = prev1;
            prev1 = literal;
        }
    }
    var ent: [3]f64 = undefined;
    ent[1] = cost.shannonEntropy(&combined_histo, &dummy);
    ent[2] = 0;
    for (0..13) |i| ent[2] += cost.shannonEntropy(context_histo[i << 5 ..][0..32], &dummy);
    ent[0] = 1.0 / @as(f64, @floatFromInt(total));
    ent[1] *= ent[0];
    ent[2] *= ent[0];
    if (ent[2] > 3.0 or ent[1] - ent[2] < 0.2) return false;
    num_literal_contexts.* = 13;
    literal_context_map.* = &static_context_map_complex_utf8;
    return true;
}

pub fn decideOverLiteralContextModeling(input: []const u8, start_pos_in: usize, length: usize, mask: usize, quality: i32, size_hint: usize, num_literal_contexts: *usize, literal_context_map: *?*const [64]u32) void {
    if (quality < 5 or length < 64) return;
    if (shouldUseComplexStaticContextMap(input, start_pos_in, length, mask, size_hint, num_literal_contexts, literal_context_map)) return;
    var start_pos = start_pos_in;
    const end_pos = start_pos + length;
    var bigram_prefix_histo: [9]u32 = @splat(0);
    const lut = [4]usize{ 0, 0, 1, 2 };
    while (start_pos + 64 <= end_pos) : (start_pos += 4096) {
        const stride_end_pos = start_pos + 64;
        var prev = lut[input[start_pos & mask] >> 6] * 3;
        var pos = start_pos + 1;
        while (pos < stride_end_pos) : (pos += 1) {
            const literal = input[pos & mask];
            bigram_prefix_histo[prev + lut[literal >> 6]] += 1;
            prev = lut[literal >> 6] * 3;
        }
    }
    chooseContextMap(quality, &bigram_prefix_histo, num_literal_contexts, literal_context_map);
}

fn bitsEntropyOf(comptime H: type, h: *const H, alphabet_size: usize) f64 {
    return cost.bitsEntropy(h.data[0..alphabet_size]);
}

/// Splits one stream of symbols into blocks greedily, merging a new block
/// into one of the last two block types when that costs fewer bits.
fn BlockSplitter(comptime H: type) type {
    return struct {
        const Self = @This();

        alphabet_size: usize,
        min_block_size: usize,
        split_threshold: f64,
        num_blocks: usize = 0,
        split: *BlockSplit,
        histograms: []H,
        histograms_size: usize,
        combined_histo: [2]H = undefined,
        target_block_size: usize,
        block_size: usize = 0,
        curr_histogram_ix: usize = 0,
        last_histogram_ix: [2]usize = .{ 0, 0 },
        last_entropy: [2]f64 = undefined,
        merge_last_count: usize = 0,

        fn init(gpa: Allocator, alphabet_size: usize, min_block_size: usize, split_threshold: f64, num_symbols: usize, split: *BlockSplit) Allocator.Error!Self {
            const max_num_blocks = num_symbols / min_block_size + 1;
            const max_num_types = @min(max_num_blocks, max_number_of_block_types + 1);
            try split.types.resize(gpa, max_num_blocks);
            try split.lengths.resize(gpa, max_num_blocks);
            split.num_blocks = max_num_blocks;
            const histograms = try gpa.alloc(H, max_num_types);
            histograms[0].clear();
            return .{
                .alphabet_size = alphabet_size,
                .min_block_size = min_block_size,
                .split_threshold = split_threshold,
                .split = split,
                .histograms = histograms,
                .histograms_size = max_num_types,
                .target_block_size = min_block_size,
            };
        }

        fn finishBlock(self: *Self, is_final: bool) void {
            const split = self.split;
            const histograms = self.histograms;
            const types = split.types.items;
            const lengths = split.lengths.items;
            self.block_size = @max(self.block_size, self.min_block_size);
            if (self.num_blocks == 0) {
                lengths[0] = @intCast(self.block_size);
                types[0] = 0;
                self.last_entropy[0] = bitsEntropyOf(H, &histograms[0], self.alphabet_size);
                self.last_entropy[1] = self.last_entropy[0];
                self.num_blocks += 1;
                split.num_types += 1;
                self.curr_histogram_ix += 1;
                if (self.curr_histogram_ix < self.histograms_size) histograms[self.curr_histogram_ix].clear();
                self.block_size = 0;
            } else if (self.block_size > 0) {
                const ent = bitsEntropyOf(H, &histograms[self.curr_histogram_ix], self.alphabet_size);
                var combined_entropy: [2]f64 = undefined;
                var diff: [2]f64 = undefined;
                for (0..2) |j| {
                    const last_histogram_ix = self.last_histogram_ix[j];
                    self.combined_histo[j] = histograms[self.curr_histogram_ix];
                    self.combined_histo[j].addHistogram(&histograms[last_histogram_ix]);
                    combined_entropy[j] = bitsEntropyOf(H, &self.combined_histo[j], self.alphabet_size);
                    diff[j] = combined_entropy[j] - ent - self.last_entropy[j];
                }
                if (split.num_types < max_number_of_block_types and diff[0] > self.split_threshold and diff[1] > self.split_threshold) {
                    lengths[self.num_blocks] = @intCast(self.block_size);
                    types[self.num_blocks] = @intCast(split.num_types);
                    self.last_histogram_ix[1] = self.last_histogram_ix[0];
                    self.last_histogram_ix[0] = @as(u8, @truncate(split.num_types));
                    self.last_entropy[1] = self.last_entropy[0];
                    self.last_entropy[0] = ent;
                    self.num_blocks += 1;
                    split.num_types += 1;
                    self.curr_histogram_ix += 1;
                    if (self.curr_histogram_ix < self.histograms_size) histograms[self.curr_histogram_ix].clear();
                    self.block_size = 0;
                    self.merge_last_count = 0;
                    self.target_block_size = self.min_block_size;
                } else if (diff[1] < diff[0] - 20.0) {
                    lengths[self.num_blocks] = @intCast(self.block_size);
                    types[self.num_blocks] = types[self.num_blocks - 2];
                    std.mem.swap(usize, &self.last_histogram_ix[0], &self.last_histogram_ix[1]);
                    histograms[self.last_histogram_ix[0]] = self.combined_histo[1];
                    self.last_entropy[1] = self.last_entropy[0];
                    self.last_entropy[0] = combined_entropy[1];
                    self.num_blocks += 1;
                    self.block_size = 0;
                    histograms[self.curr_histogram_ix].clear();
                    self.merge_last_count = 0;
                    self.target_block_size = self.min_block_size;
                } else {
                    lengths[self.num_blocks - 1] += @intCast(self.block_size);
                    histograms[self.last_histogram_ix[0]] = self.combined_histo[0];
                    self.last_entropy[0] = combined_entropy[0];
                    if (split.num_types == 1) self.last_entropy[1] = self.last_entropy[0];
                    self.block_size = 0;
                    histograms[self.curr_histogram_ix].clear();
                    self.merge_last_count += 1;
                    if (self.merge_last_count > 1) self.target_block_size += self.min_block_size;
                }
            }
            if (is_final) {
                self.histograms_size = split.num_types;
                split.num_blocks = self.num_blocks;
            }
        }

        inline fn addSymbol(self: *Self, symbol: usize) void {
            self.histograms[self.curr_histogram_ix].add(symbol);
            self.block_size += 1;
            if (self.block_size == self.target_block_size) self.finishBlock(false);
        }

        /// The histograms of the block types, shrunk to their number.
        fn finish(self: *Self, gpa: Allocator) Allocator.Error![]H {
            return gpa.realloc(self.histograms, self.histograms_size);
        }
    };
}

/// The literal block splitter for several static contexts, which keeps a
/// histogram per context in each block type.
const ContextBlockSplitter = struct {
    const Self = @This();

    alphabet_size: usize,
    num_contexts: usize,
    max_block_types: usize,
    min_block_size: usize,
    split_threshold: f64,
    num_blocks: usize = 0,
    split: *BlockSplit,
    histograms: []HistogramLiteral,
    histograms_size: usize,
    target_block_size: usize,
    block_size: usize = 0,
    curr_histogram_ix: usize = 0,
    last_histogram_ix: [2]usize = .{ 0, 0 },
    last_entropy: [2 * max_static_contexts]f64 = undefined,
    merge_last_count: usize = 0,
    combined_histo: [2 * max_static_contexts]HistogramLiteral = undefined,

    fn init(self: *Self, gpa: Allocator, alphabet_size: usize, num_contexts: usize, min_block_size: usize, split_threshold: f64, num_symbols: usize, split: *BlockSplit) Allocator.Error!void {
        const max_num_blocks = num_symbols / min_block_size + 1;
        const max_block_types = max_number_of_block_types / num_contexts;
        const max_num_types = @min(max_num_blocks, max_block_types + 1);
        try split.types.resize(gpa, max_num_blocks);
        try split.lengths.resize(gpa, max_num_blocks);
        split.num_blocks = max_num_blocks;
        const histograms_size = max_num_types * num_contexts;
        const histograms = try gpa.alloc(HistogramLiteral, histograms_size);
        HistogramLiteral.clearAll(histograms[0..num_contexts]);
        self.* = .{
            .alphabet_size = alphabet_size,
            .num_contexts = num_contexts,
            .max_block_types = max_block_types,
            .min_block_size = min_block_size,
            .split_threshold = split_threshold,
            .split = split,
            .histograms = histograms,
            .histograms_size = histograms_size,
            .target_block_size = min_block_size,
        };
    }

    fn finishBlock(self: *Self, is_final: bool) void {
        const split = self.split;
        const num_contexts = self.num_contexts;
        const last_entropy = &self.last_entropy;
        const histograms = self.histograms;
        const types = split.types.items;
        const lengths = split.lengths.items;
        if (self.block_size < self.min_block_size) self.block_size = self.min_block_size;
        if (self.num_blocks == 0) {
            lengths[0] = @intCast(self.block_size);
            types[0] = 0;
            for (0..num_contexts) |i| {
                last_entropy[i] = bitsEntropyOf(HistogramLiteral, &histograms[i], self.alphabet_size);
                last_entropy[num_contexts + i] = last_entropy[i];
            }
            self.num_blocks += 1;
            split.num_types += 1;
            self.curr_histogram_ix += num_contexts;
            if (self.curr_histogram_ix < self.histograms_size) {
                HistogramLiteral.clearAll(histograms[self.curr_histogram_ix..][0..num_contexts]);
            }
            self.block_size = 0;
        } else if (self.block_size > 0) {
            var ent: [max_static_contexts]f64 = undefined;
            const combined_histo = &self.combined_histo;
            var combined_entropy: [2 * max_static_contexts]f64 = undefined;
            var diff: [2]f64 = .{ 0.0, 0.0 };
            for (0..num_contexts) |i| {
                const curr_histo_ix = self.curr_histogram_ix + i;
                ent[i] = bitsEntropyOf(HistogramLiteral, &histograms[curr_histo_ix], self.alphabet_size);
                for (0..2) |j| {
                    const jx = j * num_contexts + i;
                    const last_histogram_ix = self.last_histogram_ix[j] + i;
                    combined_histo[jx] = histograms[curr_histo_ix];
                    combined_histo[jx].addHistogram(&histograms[last_histogram_ix]);
                    combined_entropy[jx] = bitsEntropyOf(HistogramLiteral, &combined_histo[jx], self.alphabet_size);
                    diff[j] += combined_entropy[jx] - ent[i] - last_entropy[jx];
                }
            }
            if (split.num_types < self.max_block_types and diff[0] > self.split_threshold and diff[1] > self.split_threshold) {
                lengths[self.num_blocks] = @intCast(self.block_size);
                types[self.num_blocks] = @intCast(split.num_types);
                self.last_histogram_ix[1] = self.last_histogram_ix[0];
                self.last_histogram_ix[0] = split.num_types * num_contexts;
                for (0..num_contexts) |i| {
                    last_entropy[num_contexts + i] = last_entropy[i];
                    last_entropy[i] = ent[i];
                }
                self.num_blocks += 1;
                split.num_types += 1;
                self.curr_histogram_ix += num_contexts;
                if (self.curr_histogram_ix < self.histograms_size) {
                    HistogramLiteral.clearAll(histograms[self.curr_histogram_ix..][0..num_contexts]);
                }
                self.block_size = 0;
                self.merge_last_count = 0;
                self.target_block_size = self.min_block_size;
            } else if (diff[1] < diff[0] - 20.0) {
                lengths[self.num_blocks] = @intCast(self.block_size);
                types[self.num_blocks] = types[self.num_blocks - 2];
                std.mem.swap(usize, &self.last_histogram_ix[0], &self.last_histogram_ix[1]);
                for (0..num_contexts) |i| {
                    histograms[self.last_histogram_ix[0] + i] = combined_histo[num_contexts + i];
                    last_entropy[num_contexts + i] = last_entropy[i];
                    last_entropy[i] = combined_entropy[num_contexts + i];
                    histograms[self.curr_histogram_ix + i].clear();
                }
                self.num_blocks += 1;
                self.block_size = 0;
                self.merge_last_count = 0;
                self.target_block_size = self.min_block_size;
            } else {
                lengths[self.num_blocks - 1] += @intCast(self.block_size);
                for (0..num_contexts) |i| {
                    histograms[self.last_histogram_ix[0] + i] = combined_histo[i];
                    last_entropy[i] = combined_entropy[i];
                    if (split.num_types == 1) last_entropy[num_contexts + i] = last_entropy[i];
                    histograms[self.curr_histogram_ix + i].clear();
                }
                self.block_size = 0;
                self.merge_last_count += 1;
                if (self.merge_last_count > 1) self.target_block_size += self.min_block_size;
            }
        }
        if (is_final) {
            self.histograms_size = split.num_types * num_contexts;
            split.num_blocks = self.num_blocks;
        }
    }

    inline fn addSymbol(self: *Self, symbol: usize, ctx: usize) void {
        self.histograms[self.curr_histogram_ix + ctx].add(symbol);
        self.block_size += 1;
        if (self.block_size == self.target_block_size) self.finishBlock(false);
    }
};

fn mapStaticContexts(gpa: Allocator, num_contexts: usize, static_context_map: *const [64]u32, mb: *MetaBlockSplit) Allocator.Error!void {
    const map = try gpa.alloc(u32, mb.literal_split.num_types << common.literal_context_bits);
    for (0..mb.literal_split.num_types) |i| {
        const offset: u32 = @intCast(i * num_contexts);
        for (0..64) |j| map[(i << common.literal_context_bits) + j] = offset + static_context_map[j];
    }
    mb.literal_context_map = map;
}

pub fn buildMetaBlockGreedy(
    gpa: Allocator,
    ringbuffer: []const u8,
    pos_in: usize,
    mask: usize,
    prev_byte_in: u8,
    prev_byte2_in: u8,
    literal_context_lut: *const [512]u8,
    num_contexts: usize,
    static_context_map: ?*const [64]u32,
    commands: []const Command,
    mb: *MetaBlockSplit,
) Allocator.Error!void {
    var pos = pos_in;
    var prev_byte = prev_byte_in;
    var prev_byte2 = prev_byte2_in;
    var num_literals: usize = 0;
    for (commands) |*c| num_literals += c.insert_len;
    var plain: BlockSplitter(HistogramLiteral) = undefined;
    const ctx = try gpa.create(ContextBlockSplitter);
    defer gpa.destroy(ctx);
    if (num_contexts == 1) {
        plain = try .init(gpa, 256, 512, 400.0, num_literals, &mb.literal_split);
    } else {
        try ctx.init(gpa, 256, num_contexts, 512, 400.0, num_literals, &mb.literal_split);
    }
    var cmd_blocks: BlockSplitter(common.HistogramCommand) = try .init(gpa, common.num_command_symbols, 1024, 500.0, commands.len, &mb.command_split);
    var dist_blocks: BlockSplitter(common.HistogramDistance) = try .init(gpa, 64, 512, 100.0, commands.len, &mb.distance_split);
    for (commands) |cmd| {
        cmd_blocks.addSymbol(cmd.cmd_prefix);
        var j = cmd.insert_len;
        while (j != 0) : (j -= 1) {
            const literal = ringbuffer[pos & mask];
            if (num_contexts == 1) {
                plain.addSymbol(literal);
            } else {
                const c = common.context(prev_byte, prev_byte2, literal_context_lut);
                ctx.addSymbol(literal, static_context_map.?[c]);
            }
            prev_byte2 = prev_byte;
            prev_byte = literal;
            pos += 1;
        }
        pos += cmd.copyLen();
        if (cmd.copyLen() != 0) {
            prev_byte2 = ringbuffer[(pos - 2) & mask];
            prev_byte = ringbuffer[(pos - 1) & mask];
            if (cmd.cmd_prefix >= 128) dist_blocks.addSymbol(cmd.dist_prefix & 0x3FF);
        }
    }
    if (num_contexts == 1) {
        plain.finishBlock(true);
        mb.literal_histograms = try plain.finish(gpa);
    } else {
        ctx.finishBlock(true);
        mb.literal_histograms = try gpa.realloc(ctx.histograms, ctx.histograms_size);
    }
    cmd_blocks.finishBlock(true);
    mb.command_histograms = try cmd_blocks.finish(gpa);
    dist_blocks.finishBlock(true);
    mb.distance_histograms = try dist_blocks.finish(gpa);
    if (num_contexts > 1) try mapStaticContexts(gpa, num_contexts, static_context_map.?, mb);
}

pub fn optimizeHistograms(num_distance_codes: u32, mb: *MetaBlockSplit) void {
    var good_for_rle: [common.num_command_symbols]u8 = undefined;
    for (mb.literal_histograms) |*h| entropy.optimizeHuffmanCountsForRle(256, &h.data, &good_for_rle);
    for (mb.command_histograms) |*h| entropy.optimizeHuffmanCountsForRle(common.num_command_symbols, &h.data, &good_for_rle);
    for (mb.distance_histograms) |*h| entropy.optimizeHuffmanCountsForRle(num_distance_codes, &h.data, &good_for_rle);
}
