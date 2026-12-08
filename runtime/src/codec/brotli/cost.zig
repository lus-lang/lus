//! Entropy estimates of histograms (brotli 1.1.0, enc/bit_cost.h and
//! enc/bit_cost_inc.h). The floating point operations run in the order of
//! the reference, so every decision that depends on them matches.

const std = @import("std");
const common = @import("common.zig");

const fastLog2 = common.fastLog2;

pub fn shannonEntropy(population: []const u32, total: *usize) f64 {
    var sum: usize = 0;
    var retval: f64 = 0;
    for (population) |p| {
        sum += p;
        retval -= @as(f64, @floatFromInt(p)) * fastLog2(p);
    }
    if (sum != 0) retval += @as(f64, @floatFromInt(sum)) * fastLog2(sum);
    total.* = sum;
    return retval;
}

pub fn bitsEntropy(population: []const u32) f64 {
    var sum: usize = undefined;
    var retval = shannonEntropy(population, &sum);
    if (retval < @as(f64, @floatFromInt(sum))) retval = @floatFromInt(sum);
    return retval;
}

/// The estimated cost in bits of storing the symbols of `histogram`
/// together with its Huffman code.
pub fn populationCost(comptime H: type, histogram: *const H) f64 {
    const one_symbol_cost = 12;
    const two_symbol_cost = 20;
    const three_symbol_cost = 28;
    const four_symbol_cost = 37;
    const data_size = H.size;
    var count: usize = 0;
    var s: [5]usize = undefined;
    var bits: f64 = 0.0;
    if (histogram.total_count == 0) return one_symbol_cost;
    for (histogram.data, 0..) |d, i| {
        if (d > 0) {
            s[count] = i;
            count += 1;
            if (count > 4) break;
        }
    }
    if (count == 1) return one_symbol_cost;
    if (count == 2) return two_symbol_cost + @as(f64, @floatFromInt(histogram.total_count));
    if (count == 3) {
        const h0 = histogram.data[s[0]];
        const h1 = histogram.data[s[1]];
        const h2 = histogram.data[s[2]];
        const histomax = @max(h0, @max(h1, h2));
        return three_symbol_cost + @as(f64, @floatFromInt(2 *% (h0 +% h1 +% h2) -% histomax));
    }
    if (count == 4) {
        var histo: [4]u32 = undefined;
        for (0..4) |i| histo[i] = histogram.data[s[i]];
        for (0..4) |i| {
            var j = i + 1;
            while (j < 4) : (j += 1) {
                if (histo[j] > histo[i]) std.mem.swap(u32, &histo[j], &histo[i]);
            }
        }
        const h23 = histo[2] +% histo[3];
        const histomax = @max(h23, histo[0]);
        return four_symbol_cost + @as(f64, @floatFromInt(3 *% h23 +% 2 *% (histo[0] +% histo[1]) -% histomax));
    }
    var max_depth: usize = 1;
    var depth_histo: [common.code_length_codes]u32 = @splat(0);
    const log2total = fastLog2(histogram.total_count);
    var i: usize = 0;
    while (i < data_size) {
        if (histogram.data[i] > 0) {
            const log2p = log2total - fastLog2(histogram.data[i]);
            var depth: usize = @intFromFloat(log2p + 0.5);
            bits += @as(f64, @floatFromInt(histogram.data[i])) * log2p;
            if (depth > 15) depth = 15;
            if (depth > max_depth) max_depth = depth;
            depth_histo[depth] += 1;
            i += 1;
        } else {
            var reps: u32 = 1;
            var k = i + 1;
            while (k < data_size and histogram.data[k] == 0) : (k += 1) reps += 1;
            i += reps;
            if (i == data_size) break;
            if (reps < 3) {
                depth_histo[0] += reps;
            } else {
                reps -= 2;
                while (reps > 0) {
                    depth_histo[17] += 1;
                    bits += 3;
                    reps >>= 3;
                }
            }
        }
    }
    bits += @floatFromInt(18 + 2 * max_depth);
    bits += bitsEntropy(&depth_histo);
    return bits;
}
