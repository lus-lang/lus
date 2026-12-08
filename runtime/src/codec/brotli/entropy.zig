//! Huffman code construction for the Brotli encoder: length-limited trees,
//! the run-length form of code lengths, and canonical codes (brotli 1.1.0,
//! enc/entropy_encode.c).

const std = @import("std");

pub const repeat_previous_code_length = 16;
pub const repeat_zero_code_length = 17;
pub const initial_repeated_code_length = 8;

pub const HuffmanTree = struct {
    total_count: u32,
    index_left: i16,
    index_right_or_value: i16,

    fn init(count: u32, left: i16, right: i16) HuffmanTree {
        return .{ .total_count = count, .index_left = left, .index_right_or_value = right };
    }
};

const shell_gaps = [_]usize{ 132, 57, 23, 10, 4, 1 };

/// Sorts with insertion sort below 13 items and with a Shell sort above,
/// in the reference's exact order of comparisons, so equal keys land where
/// the reference puts them.
pub fn sortItems(comptime T: type, items: []T, comptime less: fn (*const T, *const T) bool) void {
    const n = items.len;
    if (n < 13) {
        var i: usize = 1;
        while (i < n) : (i += 1) {
            const tmp = items[i];
            var k = i;
            var j = i - 1;
            while (less(&tmp, &items[j])) {
                items[k] = items[j];
                k = j;
                if (j == 0) break;
                j -= 1;
            }
            items[k] = tmp;
        }
        return;
    }
    var g: usize = if (n < 57) 2 else 0;
    while (g < 6) : (g += 1) {
        const gap = shell_gaps[g];
        var i = gap;
        while (i < n) : (i += 1) {
            var j = i;
            const tmp = items[i];
            while (j >= gap and less(&tmp, &items[j - gap])) : (j -= gap) items[j] = items[j - gap];
            items[j] = tmp;
        }
    }
}

pub fn setDepth(p0: i32, pool: []const HuffmanTree, depth: []u8, max_depth: i32) bool {
    var stack: [16]i32 = undefined;
    var level: i32 = 0;
    var p = p0;
    stack[0] = -1;
    while (true) {
        const node = pool[@intCast(p)];
        if (node.index_left >= 0) {
            level += 1;
            if (level > max_depth) return false;
            stack[@intCast(level)] = node.index_right_or_value;
            p = node.index_left;
            continue;
        } else {
            depth[@intCast(node.index_right_or_value)] = @intCast(level);
        }
        while (level >= 0 and stack[@intCast(level)] == -1) level -= 1;
        if (level < 0) return true;
        p = stack[@intCast(level)];
        stack[@intCast(level)] = -1;
    }
}

fn sortHuffmanTree(v0: *const HuffmanTree, v1: *const HuffmanTree) bool {
    if (v0.total_count != v1.total_count) return v0.total_count < v1.total_count;
    return v0.index_right_or_value > v1.index_right_or_value;
}

/// Builds a Huffman code of at most `tree_limit` bits for the counts in
/// `data`. `tree` holds at least `2 * data.len + 1` nodes.
pub fn createHuffmanTree(data: []const u32, tree_limit: i32, tree: []HuffmanTree, depth: []u8) void {
    const sentinel = HuffmanTree.init(std.math.maxInt(u32), -1, -1);
    var count_limit: u32 = 1;
    while (true) : (count_limit *%= 2) {
        var n: usize = 0;
        var i: usize = data.len;
        while (i != 0) {
            i -= 1;
            if (data[i] != 0) {
                const count = @max(data[i], count_limit);
                tree[n] = HuffmanTree.init(count, -1, @intCast(i));
                n += 1;
            }
        }
        if (n == 1) {
            depth[@intCast(tree[0].index_right_or_value)] = 1;
            break;
        }
        sortItems(HuffmanTree, tree[0..n], sortHuffmanTree);
        tree[n] = sentinel;
        tree[n + 1] = sentinel;
        i = 0;
        var j: usize = n + 1;
        var k: usize = n - 1;
        while (k != 0) : (k -= 1) {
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
            const j_end = 2 * n - k;
            tree[j_end].total_count = tree[left].total_count +% tree[right].total_count;
            tree[j_end].index_left = @intCast(left);
            tree[j_end].index_right_or_value = @intCast(right);
            tree[j_end + 1] = sentinel;
        }
        if (setDepth(@intCast(2 * n - 1), tree, depth, tree_limit)) break;
    }
}

fn reverse(v: []u8, start_in: usize, end_in: usize) void {
    var start = start_in;
    var end = end_in -% 1;
    while (start < end and end != std.math.maxInt(usize)) {
        std.mem.swap(u8, &v[start], &v[end]);
        start += 1;
        end -= 1;
    }
}

fn writeRepetitions(previous_value: u8, value: u8, reps_in: usize, tree_size: *usize, tree: []u8, extra: []u8) void {
    var repetitions = reps_in;
    if (previous_value != value) {
        tree[tree_size.*] = value;
        extra[tree_size.*] = 0;
        tree_size.* += 1;
        repetitions -= 1;
    }
    if (repetitions == 7) {
        tree[tree_size.*] = value;
        extra[tree_size.*] = 0;
        tree_size.* += 1;
        repetitions -= 1;
    }
    if (repetitions < 3) {
        for (0..repetitions) |_| {
            tree[tree_size.*] = value;
            extra[tree_size.*] = 0;
            tree_size.* += 1;
        }
    } else {
        const start = tree_size.*;
        repetitions -= 3;
        while (true) {
            tree[tree_size.*] = repeat_previous_code_length;
            extra[tree_size.*] = @intCast(repetitions & 0x3);
            tree_size.* += 1;
            repetitions >>= 2;
            if (repetitions == 0) break;
            repetitions -= 1;
        }
        reverse(tree, start, tree_size.*);
        reverse(extra, start, tree_size.*);
    }
}

fn writeRepetitionsZeros(reps_in: usize, tree_size: *usize, tree: []u8, extra: []u8) void {
    var repetitions = reps_in;
    if (repetitions == 11) {
        tree[tree_size.*] = 0;
        extra[tree_size.*] = 0;
        tree_size.* += 1;
        repetitions -= 1;
    }
    if (repetitions < 3) {
        for (0..repetitions) |_| {
            tree[tree_size.*] = 0;
            extra[tree_size.*] = 0;
            tree_size.* += 1;
        }
    } else {
        const start = tree_size.*;
        repetitions -= 3;
        while (true) {
            tree[tree_size.*] = repeat_zero_code_length;
            extra[tree_size.*] = @intCast(repetitions & 0x7);
            tree_size.* += 1;
            repetitions >>= 3;
            if (repetitions == 0) break;
            repetitions -= 1;
        }
        reverse(tree, start, tree_size.*);
        reverse(extra, start, tree_size.*);
    }
}

/// Smooths the counts so the code lengths of the result compress better
/// with the run-length codes of the code length alphabet.
pub fn optimizeHuffmanCountsForRle(length_in: usize, counts: []u32, good_for_rle: []u8) void {
    var length = length_in;
    const streak_limit: usize = 1240;
    var nonzero_count: usize = 0;
    for (counts[0..length]) |c| {
        if (c != 0) nonzero_count += 1;
    }
    if (nonzero_count < 16) return;
    while (length != 0 and counts[length - 1] == 0) length -= 1;
    if (length == 0) return;
    {
        var nonzeros: usize = 0;
        var smallest_nonzero: u32 = 1 << 30;
        for (counts[0..length]) |c| {
            if (c != 0) {
                nonzeros += 1;
                if (smallest_nonzero > c) smallest_nonzero = c;
            }
        }
        if (nonzeros < 5) return;
        if (smallest_nonzero < 4) {
            const zeros = length - nonzeros;
            if (zeros < 6) {
                var i: usize = 1;
                while (i + 1 < length) : (i += 1) {
                    if (counts[i - 1] != 0 and counts[i] == 0 and counts[i + 1] != 0) counts[i] = 1;
                }
            }
        }
        if (nonzeros < 28) return;
    }
    @memset(good_for_rle[0..length], 0);
    {
        var symbol = counts[0];
        var step: usize = 0;
        var i: usize = 0;
        while (i <= length) : (i += 1) {
            if (i == length or counts[i] != symbol) {
                if ((symbol == 0 and step >= 5) or (symbol != 0 and step >= 7)) {
                    for (0..step) |k| good_for_rle[i - k - 1] = 1;
                }
                step = 1;
                if (i != length) symbol = counts[i];
            } else {
                step += 1;
            }
        }
    }
    var stride: usize = 0;
    var limit: usize = (256 *% (counts[0] +% counts[1] +% counts[2])) / 3 + 420;
    var sum: usize = 0;
    var i: usize = 0;
    while (i <= length) : (i += 1) {
        if (i == length or good_for_rle[i] != 0 or (i != 0 and good_for_rle[i - 1] != 0) or
            (@as(usize, 256 *% counts[i]) -% limit +% streak_limit) >= 2 * streak_limit)
        {
            if (stride >= 4 or (stride >= 3 and sum == 0)) {
                var count = (sum + stride / 2) / stride;
                if (count == 0) count = 1;
                if (sum == 0) count = 0;
                for (0..stride) |k| counts[i - k - 1] = @truncate(count);
            }
            stride = 0;
            sum = 0;
            if (i + 2 < length) {
                limit = (256 *% (counts[i] +% counts[i + 1] +% counts[i + 2])) / 3 + 420;
            } else if (i < length) {
                limit = 256 *% counts[i];
            } else {
                limit = 0;
            }
        }
        stride += 1;
        if (i != length) {
            sum += counts[i];
            if (stride >= 4) limit = (256 * sum + stride / 2) / stride;
            if (stride == 4) limit += 120;
        }
    }
}

fn decideOverRleUse(depth: []const u8, use_non_zero: *bool, use_zero: *bool) void {
    var total_reps_zero: usize = 0;
    var total_reps_non_zero: usize = 0;
    var count_reps_zero: usize = 1;
    var count_reps_non_zero: usize = 1;
    var i: usize = 0;
    while (i < depth.len) {
        const value = depth[i];
        var reps: usize = 1;
        var k = i + 1;
        while (k < depth.len and depth[k] == value) : (k += 1) reps += 1;
        if (reps >= 3 and value == 0) {
            total_reps_zero += reps;
            count_reps_zero += 1;
        }
        if (reps >= 4 and value != 0) {
            total_reps_non_zero += reps;
            count_reps_non_zero += 1;
        }
        i += reps;
    }
    use_non_zero.* = total_reps_non_zero > count_reps_non_zero * 2;
    use_zero.* = total_reps_zero > count_reps_zero * 2;
}

/// Writes the code lengths in `depth` as symbols of the code length
/// alphabet, with their extra bits.
pub fn writeHuffmanTree(depth: []const u8, tree_size: *usize, tree: []u8, extra: []u8) void {
    const length = depth.len;
    var previous_value: u8 = initial_repeated_code_length;
    var use_rle_for_non_zero = false;
    var use_rle_for_zero = false;
    var new_length = length;
    for (0..length) |i| {
        if (depth[length - i - 1] == 0) new_length -= 1 else break;
    }
    if (length > 50) decideOverRleUse(depth[0..new_length], &use_rle_for_non_zero, &use_rle_for_zero);
    var i: usize = 0;
    while (i < new_length) {
        const value = depth[i];
        var reps: usize = 1;
        if ((value != 0 and use_rle_for_non_zero) or (value == 0 and use_rle_for_zero)) {
            var k = i + 1;
            while (k < new_length and depth[k] == value) : (k += 1) reps += 1;
        }
        if (value == 0) {
            writeRepetitionsZeros(reps, tree_size, tree, extra);
        } else {
            writeRepetitions(previous_value, value, reps, tree_size, tree, extra);
            previous_value = value;
        }
        i += reps;
    }
}

fn reverseBits(num_bits: usize, bits_in: u16) u16 {
    const lut = [16]usize{ 0x00, 0x08, 0x04, 0x0C, 0x02, 0x0A, 0x06, 0x0E, 0x01, 0x09, 0x05, 0x0D, 0x03, 0x0B, 0x07, 0x0F };
    var bits = bits_in;
    var retval = lut[bits & 0x0F];
    var i: usize = 4;
    while (i < num_bits) : (i += 4) {
        retval <<= 4;
        bits >>= 4;
        retval |= lut[bits & 0x0F];
    }
    retval >>= @intCast((0 -% num_bits) & 0x03);
    return @truncate(retval);
}

/// Assigns the canonical codes, bit-reversed for the LSB-first writer.
pub fn convertBitDepthsToSymbols(depth: []const u8, bits: []u16) void {
    var bl_count: [16]u16 = @splat(0);
    var next_code: [16]u16 = undefined;
    for (depth) |d| bl_count[d] += 1;
    bl_count[0] = 0;
    next_code[0] = 0;
    var code: u32 = 0;
    for (1..16) |i| {
        code = (code + bl_count[i - 1]) << 1;
        next_code[i] = @truncate(code);
    }
    for (depth, 0..) |d, i| {
        if (d != 0) {
            bits[i] = reverseBits(d, next_code[d]);
            next_code[d] +%= 1;
        }
    }
}

test "canonical codes of a small alphabet" {
    var tree: [2 * 4 + 1]HuffmanTree = undefined;
    var depth: [4]u8 = @splat(0);
    createHuffmanTree(&.{ 5, 1, 1, 3 }, 15, &tree, &depth);
    try std.testing.expectEqualSlices(u8, &.{ 1, 3, 3, 2 }, &depth);
    var bits: [4]u16 = undefined;
    convertBitDepthsToSymbols(&depth, &bits);
    try std.testing.expectEqual(@as(u16, 0), bits[0]);
}
