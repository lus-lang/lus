//! The block splits, histogram clustering, and distance parameters of a
//! meta-block for the qualities 10 and 11 (brotli 1.1.0, enc/metablock.c,
//! enc/block_splitter.c, enc/block_splitter_inc.h, enc/cluster_inc.h, and
//! enc/histogram.c).

const std = @import("std");
const common = @import("common.zig");
const cost = @import("cost.zig");

const Allocator = std.mem.Allocator;
const BlockSplit = common.BlockSplit;
const Command = common.Command;
const ContextType = common.ContextType;
const HistogramCommand = common.HistogramCommand;
const HistogramDistance = common.HistogramDistance;
const HistogramLiteral = common.HistogramLiteral;
const MetaBlockSplit = common.MetaBlockSplit;
const Params = common.Params;
const fastLog2 = common.fastLog2;

const max_number_of_block_types = 256;
const invalid_index = std.math.maxInt(u32);

// Clustering.

const HistogramPair = struct {
    idx1: u32,
    idx2: u32,
    cost_combo: f64,
    cost_diff: f64,
};

fn histogramPairIsLess(p1: *const HistogramPair, p2: *const HistogramPair) bool {
    if (p1.cost_diff != p2.cost_diff) return p1.cost_diff > p2.cost_diff;
    return (p1.idx2 - p1.idx1) > (p2.idx2 - p2.idx1);
}

fn clusterCostDiff(size_a: usize, size_b: usize) f64 {
    const size_c = size_a + size_b;
    return @as(f64, @floatFromInt(size_a)) * fastLog2(size_a) +
        @as(f64, @floatFromInt(size_b)) * fastLog2(size_b) -
        @as(f64, @floatFromInt(size_c)) * fastLog2(size_c);
}

fn Cluster(comptime H: type) type {
    return struct {
        fn compareAndPushToQueue(out: []const H, tmp: *H, cluster_size: []const u32, idx1_in: u32, idx2_in: u32, max_num_pairs: usize, pairs: []HistogramPair, num_pairs: *usize) void {
            var is_good_pair = false;
            var idx1 = idx1_in;
            var idx2 = idx2_in;
            if (idx1 == idx2) return;
            if (idx2 < idx1) std.mem.swap(u32, &idx1, &idx2);
            var p: HistogramPair = .{ .idx1 = idx1, .idx2 = idx2, .cost_diff = 0, .cost_combo = 0 };
            p.cost_diff = 0.5 * clusterCostDiff(cluster_size[idx1], cluster_size[idx2]);
            p.cost_diff -= out[idx1].bit_cost;
            p.cost_diff -= out[idx2].bit_cost;
            if (out[idx1].total_count == 0) {
                p.cost_combo = out[idx2].bit_cost;
                is_good_pair = true;
            } else if (out[idx2].total_count == 0) {
                p.cost_combo = out[idx1].bit_cost;
                is_good_pair = true;
            } else {
                const threshold: f64 = if (num_pairs.* == 0) 1e99 else @max(0.0, pairs[0].cost_diff);
                tmp.* = out[idx1];
                tmp.addHistogram(&out[idx2]);
                const cost_combo = cost.populationCost(H, tmp);
                if (cost_combo < threshold - p.cost_diff) {
                    p.cost_combo = cost_combo;
                    is_good_pair = true;
                }
            }
            if (is_good_pair) {
                p.cost_diff += p.cost_combo;
                if (num_pairs.* > 0 and histogramPairIsLess(&pairs[0], &p)) {
                    if (num_pairs.* < max_num_pairs) {
                        pairs[num_pairs.*] = pairs[0];
                        num_pairs.* += 1;
                    }
                    pairs[0] = p;
                } else if (num_pairs.* < max_num_pairs) {
                    pairs[num_pairs.*] = p;
                    num_pairs.* += 1;
                }
            }
        }

        fn histogramCombine(out: []H, tmp: *H, cluster_size: []u32, symbols: []u32, clusters: []u32, pairs: []HistogramPair, num_clusters_in: usize, symbols_size: usize, max_clusters: usize, max_num_pairs: usize) usize {
            var num_clusters = num_clusters_in;
            var cost_diff_threshold: f64 = 0.0;
            var min_cluster_size: usize = 1;
            var num_pairs: usize = 0;
            for (0..num_clusters) |idx1| {
                for (idx1 + 1..num_clusters) |idx2| {
                    compareAndPushToQueue(out, tmp, cluster_size, clusters[idx1], clusters[idx2], max_num_pairs, pairs, &num_pairs);
                }
            }
            while (num_clusters > min_cluster_size) {
                if (pairs[0].cost_diff >= cost_diff_threshold) {
                    cost_diff_threshold = 1e99;
                    min_cluster_size = max_clusters;
                    continue;
                }
                const best_idx1 = pairs[0].idx1;
                const best_idx2 = pairs[0].idx2;
                out[best_idx1].addHistogram(&out[best_idx2]);
                out[best_idx1].bit_cost = pairs[0].cost_combo;
                cluster_size[best_idx1] += cluster_size[best_idx2];
                for (symbols[0..symbols_size]) |*s| {
                    if (s.* == best_idx2) s.* = best_idx1;
                }
                for (0..num_clusters) |i| {
                    if (clusters[i] == best_idx2) {
                        std.mem.copyForwards(u32, clusters[i .. num_clusters - 1], clusters[i + 1 .. num_clusters]);
                        break;
                    }
                }
                num_clusters -= 1;
                var copy_to_idx: usize = 0;
                for (0..num_pairs) |i| {
                    const p = pairs[i];
                    if (p.idx1 == best_idx1 or p.idx2 == best_idx1 or p.idx1 == best_idx2 or p.idx2 == best_idx2) continue;
                    if (histogramPairIsLess(&pairs[0], &p)) {
                        const front = pairs[0];
                        pairs[0] = p;
                        pairs[copy_to_idx] = front;
                    } else {
                        pairs[copy_to_idx] = p;
                    }
                    copy_to_idx += 1;
                }
                num_pairs = copy_to_idx;
                for (0..num_clusters) |i| {
                    compareAndPushToQueue(out, tmp, cluster_size, best_idx1, clusters[i], max_num_pairs, pairs, &num_pairs);
                }
            }
            return num_clusters;
        }

        fn bitCostDistance(histogram: *const H, candidate: *const H, tmp: *H) f64 {
            if (histogram.total_count == 0) return 0.0;
            tmp.* = histogram.*;
            tmp.addHistogram(candidate);
            return cost.populationCost(H, tmp) - candidate.bit_cost;
        }

        fn remap(in: []const H, clusters: []const u32, out: []H, tmp: *H, symbols: []u32) void {
            for (0..in.len) |i| {
                var best_out = if (i == 0) symbols[0] else symbols[i - 1];
                var best_bits = bitCostDistance(&in[i], &out[best_out], tmp);
                for (clusters) |c| {
                    const cur_bits = bitCostDistance(&in[i], &out[c], tmp);
                    if (cur_bits < best_bits) {
                        best_bits = cur_bits;
                        best_out = c;
                    }
                }
                symbols[i] = best_out;
            }
            for (clusters) |c| out[c].clear();
            for (0..in.len) |i| out[symbols[i]].addHistogram(&in[i]);
        }

        fn reindex(gpa: Allocator, out: []H, symbols: []u32) Allocator.Error!usize {
            const length = symbols.len;
            const new_index = try gpa.alloc(u32, length);
            defer gpa.free(new_index);
            @memset(new_index, invalid_index);
            var next_index: u32 = 0;
            for (symbols) |s| {
                if (new_index[s] == invalid_index) {
                    new_index[s] = next_index;
                    next_index += 1;
                }
            }
            const tmp = try gpa.alloc(H, next_index);
            defer gpa.free(tmp);
            next_index = 0;
            for (symbols) |*s| {
                if (new_index[s.*] == next_index) {
                    tmp[next_index] = out[s.*];
                    next_index += 1;
                }
                s.* = new_index[s.*];
            }
            @memcpy(out[0..next_index], tmp[0..next_index]);
            return next_index;
        }

        /// Clusters `in` into at most `max_histograms` histograms, written
        /// to `out`, and returns their number. `histogram_symbols[i]` is
        /// the cluster of `in[i]`.
        fn clusterHistograms(gpa: Allocator, in: []const H, max_histograms: usize, out: []H, histogram_symbols: []u32) Allocator.Error!usize {
            const in_size = in.len;
            const cluster_size = try gpa.alloc(u32, in_size);
            defer gpa.free(cluster_size);
            const clusters = try gpa.alloc(u32, in_size);
            defer gpa.free(clusters);
            var num_clusters: usize = 0;
            const max_input_histograms = 64;
            var pairs_capacity: usize = max_input_histograms * max_input_histograms / 2;
            var pairs = try gpa.alloc(HistogramPair, pairs_capacity + 1);
            defer gpa.free(pairs);
            const tmp = try gpa.create(H);
            defer gpa.destroy(tmp);
            @memset(cluster_size, 1);
            for (0..in_size) |i| {
                out[i] = in[i];
                out[i].bit_cost = cost.populationCost(H, &in[i]);
                histogram_symbols[i] = @intCast(i);
            }
            var i: usize = 0;
            while (i < in_size) : (i += max_input_histograms) {
                const num_to_combine = @min(in_size - i, max_input_histograms);
                for (0..num_to_combine) |j| clusters[num_clusters + j] = @intCast(i + j);
                const num_new_clusters = histogramCombine(out, tmp, cluster_size, histogram_symbols[i..], clusters[num_clusters..], pairs, num_to_combine, num_to_combine, max_histograms, pairs_capacity);
                num_clusters += num_new_clusters;
            }
            {
                const max_num_pairs = @min(64 * num_clusters, (num_clusters / 2) * num_clusters);
                if (pairs_capacity < max_num_pairs + 1) {
                    var new_size = if (pairs_capacity == 0) max_num_pairs + 1 else pairs_capacity;
                    while (new_size < max_num_pairs + 1) new_size *= 2;
                    pairs = try gpa.realloc(pairs, new_size);
                    pairs_capacity = new_size;
                }
                num_clusters = histogramCombine(out, tmp, cluster_size, histogram_symbols, clusters, pairs, num_clusters, in_size, max_histograms, max_num_pairs);
            }
            remap(in, clusters[0..num_clusters], out, tmp, histogram_symbols);
            return reindex(gpa, out, histogram_symbols[0..in_size]);
        }
    };
}

// Block splitting.

const literal_block_switch_cost = 28.1;
const command_block_switch_cost = 13.5;
const distance_block_switch_cost = 14.6;
const min_length_for_block_splitting = 128;
const iter_mul_for_refining = 2;
const min_iters_for_refining = 100;
const histograms_per_batch = 64;
const clusters_per_batch = 16;

inline fn myRand(seed: *u32) u32 {
    seed.* *%= 16807;
    return seed.*;
}

inline fn bitCost(count: usize) f64 {
    return if (count == 0) -2.0 else fastLog2(count);
}

fn Splitter(comptime H: type, comptime T: type) type {
    return struct {
        const C = Cluster(H);

        fn initialEntropyCodes(data: []const T, stride: usize, histograms: []H) void {
            const length = data.len;
            const num_histograms = histograms.len;
            var seed: u32 = 7;
            const block_length = length / num_histograms;
            H.clearAll(histograms);
            for (0..num_histograms) |i| {
                var pos = length * i / num_histograms;
                if (i != 0) pos += myRand(&seed) % block_length;
                if (pos + stride >= length) pos = length - stride - 1;
                histograms[i].addVector(T, data[pos..][0..stride]);
            }
        }

        fn randomSample(seed: *u32, data: []const T, stride_in: usize, sample: *H) void {
            var pos: usize = 0;
            var stride = stride_in;
            if (stride >= data.len) {
                stride = data.len;
            } else {
                pos = myRand(seed) % (data.len - stride + 1);
            }
            sample.addVector(T, data[pos..][0..stride]);
        }

        fn refineEntropyCodes(data: []const T, stride: usize, histograms: []H, tmp: *H) void {
            const num_histograms = histograms.len;
            var iters = iter_mul_for_refining * data.len / stride + min_iters_for_refining;
            var seed: u32 = 7;
            iters = ((iters + num_histograms - 1) / num_histograms) * num_histograms;
            for (0..iters) |iter| {
                tmp.clear();
                randomSample(&seed, data, stride, tmp);
                histograms[iter % num_histograms].addHistogram(tmp);
            }
        }

        fn findBlocks(data: []const T, block_switch_bitcost: f64, histograms: []const H, insert_cost: []f64, cost_: []f64, switch_signal: []u8, block_id: []u8) usize {
            const length = data.len;
            const num_histograms = histograms.len;
            const alphabet_size = H.size;
            const bitmap_len = (num_histograms + 7) >> 3;
            var num_blocks: usize = 1;
            if (num_histograms <= 1) {
                @memset(block_id[0..length], 0);
                return 1;
            }
            @memset(insert_cost[0 .. alphabet_size * num_histograms], 0);
            for (0..num_histograms) |i| insert_cost[i] = fastLog2(@as(u32, @truncate(histograms[i].total_count)));
            var i: usize = alphabet_size;
            while (i != 0) {
                i -= 1;
                for (0..num_histograms) |j| {
                    insert_cost[i * num_histograms + j] = insert_cost[j] - bitCost(histograms[j].data[i]);
                }
            }
            @memset(cost_[0..num_histograms], 0);
            @memset(switch_signal[0 .. length * bitmap_len], 0);
            for (0..length) |byte_ix| {
                const ix = byte_ix * bitmap_len;
                const symbol: usize = data[byte_ix];
                const insert_cost_ix = symbol * num_histograms;
                var min_cost: f64 = 1e99;
                var block_switch_cost = block_switch_bitcost;
                for (0..num_histograms) |k| {
                    cost_[k] += insert_cost[insert_cost_ix + k];
                    if (cost_[k] < min_cost) {
                        min_cost = cost_[k];
                        block_id[byte_ix] = @intCast(k);
                    }
                }
                if (byte_ix < 2000) {
                    block_switch_cost *= 0.77 + 0.07 * @as(f64, @floatFromInt(byte_ix)) / 2000;
                }
                for (0..num_histograms) |k| {
                    cost_[k] -= min_cost;
                    if (cost_[k] >= block_switch_cost) {
                        const mask: u8 = @as(u8, 1) << @intCast(k & 7);
                        cost_[k] = block_switch_cost;
                        switch_signal[ix + (k >> 3)] |= mask;
                    }
                }
            }
            var byte_ix = length - 1;
            var ix = byte_ix * bitmap_len;
            var cur_id = block_id[byte_ix];
            while (byte_ix > 0) {
                const mask: u8 = @as(u8, 1) << @intCast(cur_id & 7);
                byte_ix -= 1;
                ix -= bitmap_len;
                if (switch_signal[ix + (cur_id >> 3)] & mask != 0) {
                    if (cur_id != block_id[byte_ix]) {
                        cur_id = block_id[byte_ix];
                        num_blocks += 1;
                    }
                }
                block_id[byte_ix] = cur_id;
            }
            return num_blocks;
        }

        fn remapBlockIds(block_ids: []u8, new_id: []u16, num_histograms: usize) usize {
            const invalid_id = 256;
            var next_id: u16 = 0;
            @memset(new_id[0..num_histograms], invalid_id);
            for (block_ids) |b| {
                if (new_id[b] == invalid_id) {
                    new_id[b] = next_id;
                    next_id += 1;
                }
            }
            for (block_ids) |*b| b.* = @intCast(new_id[b.*]);
            return next_id;
        }

        fn buildBlockHistograms(data: []const T, block_ids: []const u8, histograms: []H) void {
            H.clearAll(histograms);
            for (data, block_ids) |d, b| histograms[b].add(d);
        }

        fn clusterBlocks(gpa: Allocator, data: []const T, num_blocks: usize, block_ids: []const u8, split: *BlockSplit) Allocator.Error!void {
            const length = data.len;
            const histogram_symbols = try gpa.alloc(u32, num_blocks);
            defer gpa.free(histogram_symbols);
            const u32s = try gpa.alloc(u32, num_blocks + 4 * histograms_per_batch);
            defer gpa.free(u32s);
            const expected_num_clusters = clusters_per_batch * (num_blocks + histograms_per_batch - 1) / histograms_per_batch;
            var all_histograms: std.ArrayList(H) = .empty;
            defer all_histograms.deinit(gpa);
            try all_histograms.ensureTotalCapacityPrecise(gpa, expected_num_clusters);
            var cluster_size: std.ArrayList(u32) = .empty;
            defer cluster_size.deinit(gpa);
            try cluster_size.ensureTotalCapacityPrecise(gpa, expected_num_clusters);
            var num_clusters: usize = 0;
            const histograms = try gpa.alloc(H, @min(num_blocks, histograms_per_batch));
            defer gpa.free(histograms);
            var max_num_pairs: usize = histograms_per_batch * histograms_per_batch / 2;
            var pairs = try gpa.alloc(HistogramPair, max_num_pairs + 1);
            defer gpa.free(pairs);
            var pos: usize = 0;
            const sizes = u32s[0 * histograms_per_batch ..];
            const new_clusters = u32s[1 * histograms_per_batch ..];
            const symbols = u32s[2 * histograms_per_batch ..];
            const remap_ = u32s[3 * histograms_per_batch ..];
            const block_lengths = u32s[4 * histograms_per_batch ..];
            const tmp = try gpa.alloc(H, 2);
            defer gpa.free(tmp);
            @memset(u32s, 0);
            {
                var block_idx: usize = 0;
                for (0..length) |i| {
                    block_lengths[block_idx] += 1;
                    if (i + 1 == length or block_ids[i] != block_ids[i + 1]) block_idx += 1;
                }
            }
            var i: usize = 0;
            while (i < num_blocks) : (i += histograms_per_batch) {
                const num_to_combine = @min(num_blocks - i, histograms_per_batch);
                for (0..num_to_combine) |j| {
                    const block_length = block_lengths[i + j];
                    histograms[j].clear();
                    for (0..block_length) |_| {
                        histograms[j].add(data[pos]);
                        pos += 1;
                    }
                    histograms[j].bit_cost = cost.populationCost(H, &histograms[j]);
                    new_clusters[j] = @intCast(j);
                    symbols[j] = @intCast(j);
                    sizes[j] = 1;
                }
                const num_new_clusters = C.histogramCombine(histograms, &tmp[0], sizes, symbols, new_clusters, pairs, num_to_combine, num_to_combine, histograms_per_batch, max_num_pairs);
                try ensureCapacity(H, gpa, &all_histograms, all_histograms.items.len + num_new_clusters);
                try ensureCapacity(u32, gpa, &cluster_size, cluster_size.items.len + num_new_clusters);
                for (0..num_new_clusters) |j| {
                    all_histograms.appendAssumeCapacity(histograms[new_clusters[j]]);
                    cluster_size.appendAssumeCapacity(sizes[new_clusters[j]]);
                    remap_[new_clusters[j]] = @intCast(j);
                }
                for (0..num_to_combine) |j| histogram_symbols[i + j] = @as(u32, @intCast(num_clusters)) + remap_[symbols[j]];
                num_clusters += num_new_clusters;
            }
            max_num_pairs = @min(64 * num_clusters, (num_clusters / 2) * num_clusters);
            if (pairs.len < max_num_pairs + 1) {
                gpa.free(pairs);
                pairs = try gpa.alloc(HistogramPair, max_num_pairs + 1);
            }
            const clusters = try gpa.alloc(u32, num_clusters);
            defer gpa.free(clusters);
            for (clusters, 0..) |*c, k| c.* = @intCast(k);
            const num_final_clusters = C.histogramCombine(all_histograms.items, &tmp[0], cluster_size.items, histogram_symbols, clusters, pairs, num_clusters, num_blocks, max_number_of_block_types, max_num_pairs);
            const new_index = try gpa.alloc(u32, num_clusters);
            defer gpa.free(new_index);
            @memset(new_index, invalid_index);
            pos = 0;
            {
                var next_index: u32 = 0;
                for (0..num_blocks) |b| {
                    tmp[0].clear();
                    for (0..block_lengths[b]) |_| {
                        tmp[0].add(data[pos]);
                        pos += 1;
                    }
                    var best_out = if (b == 0) histogram_symbols[0] else histogram_symbols[b - 1];
                    var best_bits = C.bitCostDistance(&tmp[0], &all_histograms.items[best_out], &tmp[1]);
                    for (clusters[0..num_final_clusters]) |c| {
                        const cur_bits = C.bitCostDistance(&tmp[0], &all_histograms.items[c], &tmp[1]);
                        if (cur_bits < best_bits) {
                            best_bits = cur_bits;
                            best_out = c;
                        }
                    }
                    histogram_symbols[b] = best_out;
                    if (new_index[best_out] == invalid_index) {
                        new_index[best_out] = next_index;
                        next_index += 1;
                    }
                }
            }
            try ensureCapacity(u8, gpa, &split.types, num_blocks);
            try ensureCapacity(u32, gpa, &split.lengths, num_blocks);
            try split.types.resize(gpa, @max(split.types.items.len, num_blocks));
            try split.lengths.resize(gpa, @max(split.lengths.items.len, num_blocks));
            {
                var cur_length: u32 = 0;
                var block_idx: usize = 0;
                var max_type: u8 = 0;
                for (0..num_blocks) |b| {
                    cur_length += block_lengths[b];
                    if (b + 1 == num_blocks or histogram_symbols[b] != histogram_symbols[b + 1]) {
                        const id: u8 = @intCast(new_index[histogram_symbols[b]]);
                        split.types.items[block_idx] = id;
                        split.lengths.items[block_idx] = cur_length;
                        max_type = @max(max_type, id);
                        cur_length = 0;
                        block_idx += 1;
                    }
                }
                split.num_blocks = block_idx;
                split.num_types = @as(usize, max_type) + 1;
            }
        }

        fn splitByteVector(gpa: Allocator, data: []const T, symbols_per_histogram: usize, max_histograms: usize, sampling_stride_length: usize, block_switch_cost: f64, params: *const Params, split: *BlockSplit) Allocator.Error!void {
            const length = data.len;
            const data_size = H.size;
            var num_histograms = length / symbols_per_histogram + 1;
            if (num_histograms > max_histograms) num_histograms = max_histograms;
            if (length == 0) {
                split.num_types = 1;
                return;
            }
            if (length < min_length_for_block_splitting) {
                try split.types.resize(gpa, @max(split.types.items.len, split.num_blocks + 1));
                try split.lengths.resize(gpa, @max(split.lengths.items.len, split.num_blocks + 1));
                split.num_types = 1;
                split.types.items[split.num_blocks] = 0;
                split.lengths.items[split.num_blocks] = @intCast(length);
                split.num_blocks += 1;
                return;
            }
            const histograms = try gpa.alloc(H, num_histograms + 1);
            defer gpa.free(histograms);
            const tmp = &histograms[num_histograms];
            initialEntropyCodes(data, sampling_stride_length, histograms[0..num_histograms]);
            refineEntropyCodes(data, sampling_stride_length, histograms[0..num_histograms], tmp);
            const block_ids = try gpa.alloc(u8, length);
            defer gpa.free(block_ids);
            var num_blocks: usize = 0;
            const bitmaplen = (num_histograms + 7) >> 3;
            const insert_cost = try gpa.alloc(f64, data_size * num_histograms);
            defer gpa.free(insert_cost);
            const cost_ = try gpa.alloc(f64, num_histograms);
            defer gpa.free(cost_);
            const switch_signal = try gpa.alloc(u8, length * bitmaplen);
            defer gpa.free(switch_signal);
            const new_id = try gpa.alloc(u16, num_histograms);
            defer gpa.free(new_id);
            const iters: usize = if (params.quality < 11) 3 else 10;
            for (0..iters) |_| {
                num_blocks = findBlocks(data, block_switch_cost, histograms[0..num_histograms], insert_cost, cost_, switch_signal, block_ids);
                num_histograms = remapBlockIds(block_ids, new_id, num_histograms);
                buildBlockHistograms(data, block_ids, histograms[0..num_histograms]);
            }
            try clusterBlocks(gpa, data, num_blocks, block_ids, split);
        }
    };
}

/// Grows `list` the way `BROTLI_ENSURE_CAPACITY` does. Only the capacity
/// matters, so the growth is free to differ.
fn ensureCapacity(comptime T: type, gpa: Allocator, list: *std.ArrayList(T), n: usize) Allocator.Error!void {
    try list.ensureTotalCapacity(gpa, n);
}

fn splitBlock(gpa: Allocator, cmds: []const Command, data: []const u8, pos: usize, mask: usize, params: *const Params, literal_split: *BlockSplit, insert_and_copy_split: *BlockSplit, dist_split: *BlockSplit) Allocator.Error!void {
    {
        var literals_count: usize = 0;
        for (cmds) |*c| literals_count += c.insert_len;
        const literals = try gpa.alloc(u8, literals_count);
        defer gpa.free(literals);
        var lpos: usize = 0;
        var from_pos = pos & mask;
        for (cmds) |*c| {
            var insert_len: usize = c.insert_len;
            if (from_pos + insert_len > mask) {
                const head_size = mask + 1 - from_pos;
                @memcpy(literals[lpos..][0..head_size], data[from_pos..][0..head_size]);
                from_pos = 0;
                lpos += head_size;
                insert_len -= head_size;
            }
            if (insert_len > 0) {
                @memcpy(literals[lpos..][0..insert_len], data[from_pos..][0..insert_len]);
                lpos += insert_len;
            }
            from_pos = (from_pos + insert_len + c.copyLen()) & mask;
        }
        try Splitter(HistogramLiteral, u8).splitByteVector(gpa, literals, 544, 100, 70, literal_block_switch_cost, params, literal_split);
    }
    {
        const codes = try gpa.alloc(u16, cmds.len);
        defer gpa.free(codes);
        for (cmds, codes) |*c, *code| code.* = c.cmd_prefix;
        try Splitter(HistogramCommand, u16).splitByteVector(gpa, codes, 530, 50, 40, command_block_switch_cost, params, insert_and_copy_split);
    }
    {
        const distance_prefixes = try gpa.alloc(u16, cmds.len);
        defer gpa.free(distance_prefixes);
        var j: usize = 0;
        for (cmds) |*c| {
            if (c.copyLen() != 0 and c.cmd_prefix >= 128) {
                distance_prefixes[j] = c.dist_prefix & 0x3FF;
                j += 1;
            }
        }
        try Splitter(HistogramDistance, u16).splitByteVector(gpa, distance_prefixes[0..j], 544, 50, 40, distance_block_switch_cost, params, dist_split);
    }
}

const BlockSplitIterator = struct {
    split: *const BlockSplit,
    idx: usize = 0,
    type_: usize = 0,
    length: usize,

    fn init(split: *const BlockSplit) BlockSplitIterator {
        return .{ .split = split, .length = if (split.num_blocks != 0) split.lengths.items[0] else 0 };
    }

    fn next(self: *BlockSplitIterator) void {
        if (self.length == 0) {
            self.idx += 1;
            self.type_ = self.split.types.items[self.idx];
            self.length = self.split.lengths.items[self.idx];
        }
        self.length -= 1;
    }
};

fn buildHistogramsWithContext(cmds: []const Command, literal_split: *const BlockSplit, insert_and_copy_split: *const BlockSplit, dist_split: *const BlockSplit, ringbuffer: []const u8, start_pos: usize, mask: usize, prev_byte_in: u8, prev_byte2_in: u8, context_mode: ?ContextType, literal_histograms: []HistogramLiteral, insert_and_copy_histograms: []HistogramCommand, copy_dist_histograms: []HistogramDistance) void {
    var pos = start_pos;
    var prev_byte = prev_byte_in;
    var prev_byte2 = prev_byte2_in;
    var literal_it: BlockSplitIterator = .init(literal_split);
    var insert_and_copy_it: BlockSplitIterator = .init(insert_and_copy_split);
    var dist_it: BlockSplitIterator = .init(dist_split);
    for (cmds) |*cmd| {
        insert_and_copy_it.next();
        insert_and_copy_histograms[insert_and_copy_it.type_].add(cmd.cmd_prefix);
        var j = cmd.insert_len;
        while (j != 0) : (j -= 1) {
            literal_it.next();
            var ctx = literal_it.type_;
            if (context_mode) |mode| {
                ctx = (ctx << common.literal_context_bits) + common.context(prev_byte, prev_byte2, common.contextLut(mode));
            }
            literal_histograms[ctx].add(ringbuffer[pos & mask]);
            prev_byte2 = prev_byte;
            prev_byte = ringbuffer[pos & mask];
            pos += 1;
        }
        pos += cmd.copyLen();
        if (cmd.copyLen() != 0) {
            prev_byte2 = ringbuffer[(pos - 2) & mask];
            prev_byte = ringbuffer[(pos - 1) & mask];
            if (cmd.cmd_prefix >= 128) {
                dist_it.next();
                const ctx = (dist_it.type_ << common.distance_context_bits) + cmd.distanceContext();
                copy_dist_histograms[ctx].add(cmd.dist_prefix & 0x3FF);
            }
        }
    }
}

// Distance parameters.

fn recomputeDistancePrefixes(cmds: []Command, orig_params: *const common.DistanceParams, new_params: *const common.DistanceParams) void {
    if (orig_params.distance_postfix_bits == new_params.distance_postfix_bits and
        orig_params.num_direct_distance_codes == new_params.num_direct_distance_codes) return;
    for (cmds) |*cmd| {
        if (cmd.copyLen() != 0 and cmd.cmd_prefix >= 128) {
            common.prefixEncodeCopyDistance(cmd.restoreDistanceCode(orig_params), new_params.num_direct_distance_codes, new_params.distance_postfix_bits, &cmd.dist_prefix, &cmd.dist_extra);
        }
    }
}

fn computeDistanceCost(cmds: []const Command, orig_params: *const common.DistanceParams, new_params: *const common.DistanceParams, cost_out: *f64, tmp: *HistogramDistance) bool {
    var equal_params = false;
    var dist_prefix: u16 = undefined;
    var dist_extra: u32 = undefined;
    var extra_bits: f64 = 0.0;
    tmp.clear();
    if (orig_params.distance_postfix_bits == new_params.distance_postfix_bits and
        orig_params.num_direct_distance_codes == new_params.num_direct_distance_codes) equal_params = true;
    for (cmds) |*cmd| {
        if (cmd.copyLen() != 0 and cmd.cmd_prefix >= 128) {
            if (equal_params) {
                dist_prefix = cmd.dist_prefix;
            } else {
                const distance = cmd.restoreDistanceCode(orig_params);
                if (distance > new_params.max_distance) return false;
                common.prefixEncodeCopyDistance(distance, new_params.num_direct_distance_codes, new_params.distance_postfix_bits, &dist_prefix, &dist_extra);
            }
            tmp.add(dist_prefix & 0x3FF);
            extra_bits += @floatFromInt(dist_prefix >> 10);
        }
    }
    cost_out.* = cost.populationCost(HistogramDistance, tmp) + extra_bits;
    return true;
}

/// Builds the block splits, context maps, and clustered histograms of a
/// meta-block, choosing the distance parameters that cost the fewest
/// bits.
pub fn buildMetaBlock(gpa: Allocator, ringbuffer: []const u8, pos: usize, mask: usize, params: *Params, prev_byte: u8, prev_byte2: u8, cmds: []Command, literal_context_mode: ContextType, mb: *MetaBlockSplit) Allocator.Error!void {
    const max_number_of_histograms = 256;
    var check_orig = true;
    var best_dist_cost: f64 = 1e99;
    const orig_params = params.dist;
    var new_params = params.dist;
    const tmp = try gpa.create(HistogramDistance);
    {
        defer gpa.destroy(tmp);
        var ndirect_msb: u32 = 0;
        var npostfix: u32 = 0;
        while (npostfix <= common.max_npostfix) : (npostfix += 1) {
            while (ndirect_msb < 16) : (ndirect_msb += 1) {
                const ndirect = ndirect_msb << @intCast(npostfix);
                new_params = .init(npostfix, ndirect, params.large_window);
                if (npostfix == orig_params.distance_postfix_bits and ndirect == orig_params.num_direct_distance_codes) check_orig = false;
                var dist_cost: f64 = undefined;
                const skip = !computeDistanceCost(cmds, &orig_params, &new_params, &dist_cost, tmp);
                if (skip or dist_cost > best_dist_cost) break;
                best_dist_cost = dist_cost;
                params.dist = new_params;
            }
            if (ndirect_msb > 0) ndirect_msb -= 1;
            ndirect_msb /= 2;
        }
        if (check_orig) {
            var dist_cost: f64 = undefined;
            _ = computeDistanceCost(cmds, &orig_params, &orig_params, &dist_cost, tmp);
            if (dist_cost < best_dist_cost) params.dist = orig_params;
        }
    }
    recomputeDistancePrefixes(cmds, &orig_params, &params.dist);
    try splitBlock(gpa, cmds, ringbuffer, pos, mask, params, &mb.literal_split, &mb.command_split, &mb.distance_split);
    const literal_context_multiplier: usize = if (params.disable_literal_context_modeling) 1 else 1 << common.literal_context_bits;
    const context_mode: ?ContextType = if (params.disable_literal_context_modeling) null else literal_context_mode;
    const literal_histograms = try gpa.alloc(HistogramLiteral, mb.literal_split.num_types * literal_context_multiplier);
    defer gpa.free(literal_histograms);
    HistogramLiteral.clearAll(literal_histograms);
    const distance_histograms = try gpa.alloc(HistogramDistance, mb.distance_split.num_types << common.distance_context_bits);
    defer gpa.free(distance_histograms);
    HistogramDistance.clearAll(distance_histograms);
    mb.command_histograms = try gpa.alloc(HistogramCommand, mb.command_split.num_types);
    HistogramCommand.clearAll(mb.command_histograms);
    buildHistogramsWithContext(cmds, &mb.literal_split, &mb.command_split, &mb.distance_split, ringbuffer, pos, mask, prev_byte, prev_byte2, context_mode, literal_histograms, mb.command_histograms, distance_histograms);
    mb.literal_context_map = try gpa.alloc(u32, mb.literal_split.num_types << common.literal_context_bits);
    {
        const out = try gpa.alloc(HistogramLiteral, mb.literal_context_map.len);
        errdefer gpa.free(out);
        const n = try Cluster(HistogramLiteral).clusterHistograms(gpa, literal_histograms, max_number_of_histograms, out, mb.literal_context_map);
        mb.literal_histograms = try gpa.realloc(out, n);
    }
    if (params.disable_literal_context_modeling) {
        var i = mb.literal_split.num_types;
        while (i != 0) {
            i -= 1;
            for (0..1 << common.literal_context_bits) |j| {
                mb.literal_context_map[(i << common.literal_context_bits) + j] = mb.literal_context_map[i];
            }
        }
    }
    mb.distance_context_map = try gpa.alloc(u32, mb.distance_split.num_types << common.distance_context_bits);
    {
        const out = try gpa.alloc(HistogramDistance, mb.distance_context_map.len);
        errdefer gpa.free(out);
        const n = try Cluster(HistogramDistance).clusterHistograms(gpa, distance_histograms, max_number_of_histograms, out, mb.distance_context_map);
        mb.distance_histograms = try gpa.realloc(out, n);
    }
}
