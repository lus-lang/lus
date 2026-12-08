//! The shortest path search over the matches of H10 that turns a block
//! into commands for the qualities 10 and 11 (brotli 1.1.0,
//! enc/backward_references_hq.c and enc/literal_cost.c). The costs are
//! single precision floats added in the order of the reference, so every
//! comparison of two paths has the result of the reference.

const std = @import("std");
const common = @import("common.zig");
const hash = @import("hash.zig");
const metablock = @import("metablock.zig");

const Allocator = std.mem.Allocator;
const BackwardMatch = hash.BackwardMatch;
const Command = common.Command;
const Params = common.Params;
const fastLog2 = common.fastLog2;

const infinity: f32 = 1.7e38;
const long_copy_quick_step = 16384;
const max_zopfli_len_quality_10 = 150;
const max_zopfli_len_quality_11 = 325;

const distance_cache_index = [16]u32{ 0, 1, 2, 3, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 1, 1 };
const distance_cache_offset = [16]i32{ 0, 0, 0, 0, -1, 1, -2, 2, -3, 3, -1, 1, -2, 2, -3, 3 };

inline fn log2f(v: usize) f32 {
    return @floatCast(fastLog2(v));
}

fn maxZopfliLen(params: *const Params) usize {
    return if (params.quality <= 10) max_zopfli_len_quality_10 else max_zopfli_len_quality_11;
}

fn maxZopfliCandidates(params: *const Params) usize {
    return if (params.quality <= 10) 1 else 5;
}

// The literal costs.

fn utf8Position(last: usize, c: usize, clamp: usize) usize {
    if (c < 128) return 0;
    if (c >= 192) return @min(1, clamp);
    if (last < 0xE0) return 0;
    return @min(2, clamp);
}

fn decideMultiByteStatsLevel(pos: usize, len: usize, mask: usize, data: []const u8) usize {
    var counts: [3]usize = @splat(0);
    var max_utf8: usize = 1;
    var last_c: usize = 0;
    for (0..len) |i| {
        const c = data[(pos + i) & mask];
        counts[utf8Position(last_c, c, 2)] += 1;
        last_c = c;
    }
    if (counts[2] < 500) max_utf8 = 1;
    if (counts[1] + counts[2] < 25) max_utf8 = 0;
    return max_utf8;
}

fn estimateBitCostsForLiteralsUtf8(pos: usize, len: usize, mask: usize, data: []const u8, histogram: *[3 * 256]usize, cost: []f32) void {
    const max_utf8 = decideMultiByteStatsLevel(pos, len, mask, data);
    const window_half: usize = 495;
    const in_window = @min(window_half, len);
    var in_window_utf8: [3]usize = @splat(0);
    @memset(histogram, 0);
    {
        var last_c: usize = 0;
        var utf8_pos: usize = 0;
        for (0..in_window) |i| {
            const c = data[(pos + i) & mask];
            histogram[256 * utf8_pos + c] += 1;
            in_window_utf8[utf8_pos] += 1;
            utf8_pos = utf8Position(last_c, c, max_utf8);
            last_c = c;
        }
    }
    for (0..len) |i| {
        if (i >= window_half) {
            const c: usize = if (i < window_half + 1) 0 else data[(pos + i - window_half - 1) & mask];
            const last_c: usize = if (i < window_half + 2) 0 else data[(pos + i - window_half - 2) & mask];
            const utf8_pos2 = utf8Position(last_c, c, max_utf8);
            histogram[256 * utf8_pos2 + data[(pos + i - window_half) & mask]] -%= 1;
            in_window_utf8[utf8_pos2] -%= 1;
        }
        if (i + window_half < len) {
            const c: usize = data[(pos + i + window_half - 1) & mask];
            const last_c: usize = data[(pos + i + window_half - 2) & mask];
            const utf8_pos2 = utf8Position(last_c, c, max_utf8);
            histogram[256 * utf8_pos2 + data[(pos + i + window_half) & mask]] +%= 1;
            in_window_utf8[utf8_pos2] +%= 1;
        }
        const c: usize = if (i < 1) 0 else data[(pos + i - 1) & mask];
        const last_c: usize = if (i < 2) 0 else data[(pos + i - 2) & mask];
        const utf8_pos = utf8Position(last_c, c, max_utf8);
        const masked_pos = (pos + i) & mask;
        var histo = histogram[256 * utf8_pos + data[masked_pos]];
        if (histo == 0) histo = 1;
        var lit_cost = fastLog2(in_window_utf8[utf8_pos]) - fastLog2(histo);
        lit_cost += 0.02905;
        if (lit_cost < 1.0) {
            lit_cost *= 0.5;
            lit_cost += 0.5;
        }
        if (i < 2000) {
            lit_cost += 0.7 - (@as(f64, @floatFromInt(2000 - i)) / 2000.0 * 0.35);
        }
        cost[i] = @floatCast(lit_cost);
    }
}

/// The estimated cost in bits of each literal from its frequency in a
/// window around it (enc/literal_cost.c).
pub fn estimateBitCostsForLiterals(pos: usize, len: usize, mask: usize, data: []const u8, histogram: *[3 * 256]usize, cost: []f32) void {
    if (metablock.isMostlyUtf8(data, pos, mask, len, 0.75)) {
        estimateBitCostsForLiteralsUtf8(pos, len, mask, data, histogram, cost);
        return;
    }
    const window_half: usize = 2000;
    var in_window: usize = @min(window_half, len);
    @memset(histogram[0..256], 0);
    for (0..in_window) |i| histogram[data[(pos + i) & mask]] += 1;
    for (0..len) |i| {
        if (i >= window_half) {
            histogram[data[(pos + i - window_half) & mask]] -%= 1;
            in_window -= 1;
        }
        if (i + window_half < len) {
            histogram[data[(pos + i + window_half) & mask]] +%= 1;
            in_window += 1;
        }
        var histo = histogram[data[(pos + i) & mask]];
        if (histo == 0) histo = 1;
        var lit_cost = fastLog2(in_window) - fastLog2(histo);
        lit_cost += 0.029;
        if (lit_cost < 1.0) {
            lit_cost *= 0.5;
            lit_cost += 0.5;
        }
        cost[i] = @floatCast(lit_cost);
    }
}

// The nodes of the path.

const ZopfliNode = struct {
    /// The copy length in the low 25 bits and the difference from the
    /// length code plus nine in the high 7 bits.
    length: u32 = 1,
    distance: u32 = 0,
    /// The insert length in the low 27 bits and the distance short code
    /// plus one, or zero, in the high 5 bits.
    dcode_insert_length: u32 = 0,
    /// The cost while the search reaches the node, then the shortcut
    /// while it searches from the node, then the next node of the path.
    u: u32 = @bitCast(infinity),

    inline fn cost(self: *const ZopfliNode) f32 {
        return @bitCast(self.u);
    }

    inline fn copyLength(self: *const ZopfliNode) u32 {
        return self.length & 0x1FFFFFF;
    }

    inline fn lengthCode(self: *const ZopfliNode) u32 {
        const modifier = self.length >> 25;
        return self.copyLength() +% 9 -% modifier;
    }

    inline fn distanceCode(self: *const ZopfliNode) u32 {
        const short_code = self.dcode_insert_length >> 27;
        return if (short_code == 0) self.distance + common.num_distance_short_codes - 1 else short_code - 1;
    }

    inline fn commandLength(self: *const ZopfliNode) u32 {
        return self.copyLength() + (self.dcode_insert_length & 0x7FFFFFF);
    }
};

fn initZopfliNodes(nodes: []ZopfliNode) void {
    @memset(nodes, .{});
}

const CostModel = struct {
    cost_cmd: [common.num_command_symbols]f32,
    cost_dist: []f32,
    distance_histogram_size: u32,
    literal_costs: []f32,
    min_cost_cmd: f32,
    num_bytes: usize,
    literal_histograms: [3 * 256]usize,
    histogram_literal: [256]u32,
    histogram_cmd: [common.num_command_symbols]u32,
    histogram_dist: [common.num_histogram_distance_symbols]u32,
    cost_literal: [256]f32,

    fn init(self: *CostModel, gpa: Allocator, dist: *const common.DistanceParams, num_bytes: usize) Allocator.Error!void {
        self.num_bytes = num_bytes;
        self.literal_costs = try gpa.alloc(f32, num_bytes + 2);
        errdefer gpa.free(self.literal_costs);
        self.cost_dist = try gpa.alloc(f32, dist.alphabet_size_limit);
        self.distance_histogram_size = dist.alphabet_size_limit;
    }

    fn deinit(self: *CostModel, gpa: Allocator) void {
        gpa.free(self.literal_costs);
        gpa.free(self.cost_dist);
    }

    fn setCost(histogram: []const u32, literal_histogram: bool, cost: []f32) void {
        var sum: usize = 0;
        for (histogram) |h| sum += h;
        const log2sum = log2f(sum);
        var missing_symbol_sum = sum;
        if (!literal_histogram) {
            for (histogram) |h| {
                if (h == 0) missing_symbol_sum += 1;
            }
        }
        const missing_symbol_cost = log2f(missing_symbol_sum) + 2;
        for (histogram, 0..) |h, i| {
            if (h == 0) {
                cost[i] = missing_symbol_cost;
                continue;
            }
            cost[i] = log2sum - log2f(h);
            if (cost[i] < 1) cost[i] = 1;
        }
    }

    fn setFromCommands(self: *CostModel, position: usize, ringbuffer: []const u8, ringbuffer_mask: usize, commands: []const Command, last_insert_len: usize) void {
        var pos = position - last_insert_len;
        var min_cost_cmd = infinity;
        @memset(&self.histogram_literal, 0);
        @memset(&self.histogram_cmd, 0);
        @memset(&self.histogram_dist, 0);
        for (commands) |*c| {
            const inslength: usize = c.insert_len;
            const copylength: usize = c.copyLen();
            const distcode: usize = c.dist_prefix & 0x3FF;
            const cmdcode: usize = c.cmd_prefix;
            self.histogram_cmd[cmdcode] += 1;
            if (cmdcode >= 128) self.histogram_dist[distcode] += 1;
            for (0..inslength) |j| self.histogram_literal[ringbuffer[(pos + j) & ringbuffer_mask]] += 1;
            pos += inslength + copylength;
        }
        setCost(&self.histogram_literal, true, &self.cost_literal);
        setCost(&self.histogram_cmd, false, &self.cost_cmd);
        setCost(self.histogram_dist[0..self.distance_histogram_size], false, self.cost_dist);
        for (self.cost_cmd) |c| min_cost_cmd = @min(min_cost_cmd, c);
        self.min_cost_cmd = min_cost_cmd;
        const literal_costs = self.literal_costs;
        var literal_carry: f32 = 0.0;
        literal_costs[0] = 0.0;
        for (0..self.num_bytes) |i| {
            literal_carry += self.cost_literal[ringbuffer[(position + i) & ringbuffer_mask]];
            literal_costs[i + 1] = literal_costs[i] + literal_carry;
            literal_carry -= literal_costs[i + 1] - literal_costs[i];
        }
    }

    fn setFromLiteralCosts(self: *CostModel, position: usize, ringbuffer: []const u8, ringbuffer_mask: usize) void {
        const literal_costs = self.literal_costs;
        var literal_carry: f32 = 0.0;
        const num_bytes = self.num_bytes;
        estimateBitCostsForLiterals(position, num_bytes, ringbuffer_mask, ringbuffer, &self.literal_histograms, literal_costs[1..][0..num_bytes]);
        literal_costs[0] = 0.0;
        for (0..num_bytes) |i| {
            literal_carry += literal_costs[i + 1];
            literal_costs[i + 1] = literal_costs[i] + literal_carry;
            literal_carry -= literal_costs[i + 1] - literal_costs[i];
        }
        for (0..common.num_command_symbols) |i| self.cost_cmd[i] = log2f(11 + i);
        for (0..self.distance_histogram_size) |i| self.cost_dist[i] = log2f(20 + i);
        self.min_cost_cmd = log2f(11);
    }

    inline fn literalCosts(self: *const CostModel, from: usize, to: usize) f32 {
        return self.literal_costs[to] - self.literal_costs[from];
    }
};

inline fn updateZopfliNode(nodes: []ZopfliNode, pos: usize, start_pos: usize, len: usize, len_code: usize, dist: usize, short_code: usize, cost: f32) void {
    const next = &nodes[pos + len];
    next.length = @truncate(len | ((len +% 9 -% len_code) << 25));
    next.distance = @truncate(dist);
    next.dcode_insert_length = @truncate((short_code << 27) | (pos - start_pos));
    next.u = @bitCast(cost);
}

const PosData = struct {
    pos: usize,
    distance_cache: [4]i32,
    costdiff: f32,
    cost: f32,
};

/// The eight cheapest positions to start a command from, sorted by the
/// cost over the cost of literals only.
const StartPosQueue = struct {
    q: [8]PosData = undefined,
    idx: usize = 0,

    fn size(self: *const StartPosQueue) usize {
        return @min(self.idx, 8);
    }

    fn push(self: *StartPosQueue, posdata: *const PosData) void {
        var offset = ~self.idx & 7;
        self.idx += 1;
        const len = self.size();
        const q = &self.q;
        q[offset] = posdata.*;
        for (1..len) |_| {
            if (q[offset & 7].costdiff > q[(offset + 1) & 7].costdiff) {
                std.mem.swap(PosData, &q[offset & 7], &q[(offset + 1) & 7]);
            }
            offset += 1;
        }
    }

    fn at(self: *const StartPosQueue, k: usize) *const PosData {
        return &self.q[(k -% self.idx) & 7];
    }
};

fn computeMinimumCopyLength(start_cost: f32, nodes: []const ZopfliNode, num_bytes: usize, pos: usize) usize {
    var min_cost = start_cost;
    var len: usize = 2;
    var next_len_bucket: usize = 4;
    var next_len_offset: usize = 10;
    while (pos + len <= num_bytes and nodes[pos + len].cost() <= min_cost) {
        len += 1;
        if (len == next_len_offset) {
            min_cost += 1.0;
            next_len_offset += next_len_bucket;
            next_len_bucket *= 2;
        }
    }
    return len;
}

fn computeDistanceShortcut(block_start: usize, pos: usize, max_backward_limit: usize, gap: usize, nodes: []const ZopfliNode) u32 {
    const clen: usize = nodes[pos].copyLength();
    const ilen: usize = nodes[pos].dcode_insert_length & 0x7FFFFFF;
    const dist: usize = nodes[pos].distance;
    if (pos == 0) {
        return 0;
    } else if (dist + clen <= block_start + pos + gap and dist <= max_backward_limit + gap and nodes[pos].distanceCode() > 0) {
        return @intCast(pos);
    } else {
        return nodes[pos - clen - ilen].u;
    }
}

fn computeDistanceCache(pos: usize, starting_dist_cache: *const [16]i32, nodes: []const ZopfliNode, dist_cache: *[4]i32) void {
    var idx: usize = 0;
    var p: usize = nodes[pos].u;
    while (idx < 4 and p > 0) {
        const ilen: usize = nodes[p].dcode_insert_length & 0x7FFFFFF;
        const clen: usize = nodes[p].copyLength();
        const dist = nodes[p].distance;
        dist_cache[idx] = @bitCast(dist);
        idx += 1;
        p = nodes[p - clen - ilen].u;
    }
    var k: usize = 0;
    while (idx < 4) : (idx += 1) {
        dist_cache[idx] = starting_dist_cache[k];
        k += 1;
    }
}

fn evaluateNode(block_start: usize, pos: usize, max_backward_limit: usize, gap: usize, starting_dist_cache: *const [16]i32, model: *const CostModel, queue: *StartPosQueue, nodes: []ZopfliNode) void {
    const node_cost = nodes[pos].cost();
    nodes[pos].u = computeDistanceShortcut(block_start, pos, max_backward_limit, gap, nodes);
    if (node_cost <= model.literalCosts(0, pos)) {
        var posdata: PosData = .{
            .pos = pos,
            .cost = node_cost,
            .costdiff = node_cost - model.literalCosts(0, pos),
            .distance_cache = undefined,
        };
        computeDistanceCache(pos, starting_dist_cache, nodes, &posdata.distance_cache);
        queue.push(&posdata);
    }
}

fn updateNodes(
    num_bytes: usize,
    block_start: usize,
    pos: usize,
    ringbuffer: [*]const u8,
    ringbuffer_mask: usize,
    params: *const Params,
    max_backward_limit: usize,
    starting_dist_cache: *const [16]i32,
    matches: []const BackwardMatch,
    model: *const CostModel,
    queue: *StartPosQueue,
    nodes: []ZopfliNode,
) usize {
    const cur_ix = block_start + pos;
    const cur_ix_masked = cur_ix & ringbuffer_mask;
    const max_distance = @min(cur_ix, max_backward_limit);
    const dictionary_start = @min(cur_ix, max_backward_limit);
    const max_len = num_bytes - pos;
    const max_zopfli_len = maxZopfliLen(params);
    const max_iters = maxZopfliCandidates(params);
    var result: usize = 0;
    const gap: usize = 0;
    evaluateNode(block_start, pos, max_backward_limit, gap, starting_dist_cache, model, queue, nodes);
    const min_len = blk: {
        const posdata = queue.at(0);
        const min_cost = posdata.cost + model.min_cost_cmd + model.literalCosts(posdata.pos, pos);
        break :blk computeMinimumCopyLength(min_cost, nodes, num_bytes, pos);
    };
    var k: usize = 0;
    while (k < max_iters and k < queue.size()) : (k += 1) {
        const posdata = queue.at(k);
        const start = posdata.pos;
        const inscode = common.insertLengthCode(pos - start);
        const start_costdiff = posdata.costdiff;
        const base_cost = start_costdiff + @as(f32, @floatFromInt(common.ins_extra[inscode])) + model.literalCosts(0, pos);
        var best_len = min_len - 1;
        var j: usize = 0;
        while (j < common.num_distance_short_codes and best_len < max_len) : (j += 1) {
            const idx = distance_cache_index[j];
            const backward: usize = @bitCast(@as(isize, posdata.distance_cache[idx] +% distance_cache_offset[j]));
            var prev_ix = cur_ix -% backward;
            const continuation = ringbuffer[cur_ix_masked + best_len];
            if (cur_ix_masked + best_len > ringbuffer_mask) break;
            if (backward > dictionary_start + gap) continue;
            if (backward > max_distance) continue;
            if (prev_ix >= cur_ix) continue;
            prev_ix &= ringbuffer_mask;
            if (prev_ix + best_len > ringbuffer_mask or continuation != ringbuffer[prev_ix + best_len]) continue;
            const len = common.findMatchLengthWithLimit(ringbuffer + prev_ix, ringbuffer + cur_ix_masked, max_len);
            const dist_cost = base_cost + model.cost_dist[j];
            var l = best_len + 1;
            while (l <= len) : (l += 1) {
                const copycode = common.copyLengthCode(l);
                const cmdcode = common.combineLengthCodes(inscode, copycode, j == 0);
                const cost = (if (cmdcode < 128) base_cost else dist_cost) + @as(f32, @floatFromInt(common.copy_extra[copycode])) + model.cost_cmd[cmdcode];
                if (cost < nodes[pos + l].cost()) {
                    updateZopfliNode(nodes, pos, start, l, l, backward, j + 1, cost);
                    result = @max(result, l);
                }
                best_len = l;
            }
        }
        if (k >= 2) continue;
        var len = min_len;
        for (matches) |match| {
            const dist: usize = match.distance;
            const is_dictionary_match = dist > dictionary_start + gap;
            const dist_code = dist + common.num_distance_short_codes - 1;
            var dist_symbol: u16 = undefined;
            var distextra: u32 = undefined;
            common.prefixEncodeCopyDistance(dist_code, params.dist.num_direct_distance_codes, params.dist.distance_postfix_bits, &dist_symbol, &distextra);
            const distnumextra: u32 = dist_symbol >> 10;
            const dist_cost = base_cost + @as(f32, @floatFromInt(distnumextra)) + model.cost_dist[dist_symbol & 0x3FF];
            const max_match_len = match.length();
            if (len < max_match_len and (is_dictionary_match or max_match_len > max_zopfli_len)) len = max_match_len;
            while (len <= max_match_len) : (len += 1) {
                const len_code = if (is_dictionary_match) match.lengthCode() else len;
                const copycode = common.copyLengthCode(len_code);
                const cmdcode = common.combineLengthCodes(inscode, copycode, false);
                const cost = dist_cost + @as(f32, @floatFromInt(common.copy_extra[copycode])) + model.cost_cmd[cmdcode];
                if (cost < nodes[pos + len].cost()) {
                    updateZopfliNode(nodes, pos, start, len, len_code, dist, 0, cost);
                    result = @max(result, len);
                }
            }
        }
    }
    return result;
}

fn computeShortestPathFromNodes(num_bytes: usize, nodes: []ZopfliNode) usize {
    var index = num_bytes;
    var num_commands: usize = 0;
    while ((nodes[index].dcode_insert_length & 0x7FFFFFF) == 0 and nodes[index].length == 1) index -= 1;
    nodes[index].u = std.math.maxInt(u32);
    while (index != 0) {
        const len = nodes[index].commandLength();
        index -= len;
        nodes[index].u = len;
        num_commands += 1;
    }
    return num_commands;
}

fn zopfliCreateCommands(num_bytes: usize, block_start: usize, nodes: []const ZopfliNode, dist_cache: *[16]i32, last_insert_len: *usize, params: *const Params, commands: []Command, num_literals: *usize) void {
    const max_backward_limit = common.maxBackwardLimit(@intCast(params.lgwin));
    var pos: usize = 0;
    var offset: u32 = nodes[0].u;
    var i: usize = 0;
    const gap: usize = 0;
    while (offset != std.math.maxInt(u32)) : (i += 1) {
        const next = &nodes[pos + offset];
        const copy_length: usize = next.copyLength();
        var insert_length: usize = next.dcode_insert_length & 0x7FFFFFF;
        pos += insert_length;
        offset = next.u;
        if (i == 0) {
            insert_length += last_insert_len.*;
            last_insert_len.* = 0;
        }
        const distance: usize = next.distance;
        const len_code: usize = next.lengthCode();
        const dictionary_start = @min(block_start + pos, max_backward_limit);
        const is_dictionary = distance > dictionary_start + gap;
        const dist_code: usize = next.distanceCode();
        commands[i] = Command.init(&params.dist, insert_length, copy_length, @as(i32, @intCast(len_code)) - @as(i32, @intCast(copy_length)), dist_code);
        if (!is_dictionary and dist_code > 0) {
            dist_cache[3] = dist_cache[2];
            dist_cache[2] = dist_cache[1];
            dist_cache[1] = dist_cache[0];
            dist_cache[0] = @truncate(@as(isize, @bitCast(distance)));
        }
        num_literals.* += insert_length;
        pos += copy_length;
    }
    last_insert_len.* += num_bytes - pos;
}

fn zopfliIterate(num_bytes: usize, position: usize, ringbuffer: [*]const u8, ringbuffer_mask: usize, params: *const Params, gap: usize, dist_cache: *const [16]i32, model: *const CostModel, num_matches: []const u32, matches: []const BackwardMatch, nodes: []ZopfliNode) usize {
    const max_backward_limit = common.maxBackwardLimit(@intCast(params.lgwin));
    const max_zopfli_len = maxZopfliLen(params);
    var queue: StartPosQueue = .{};
    var cur_match_pos: usize = 0;
    nodes[0].length = 0;
    nodes[0].u = @bitCast(@as(f32, 0));
    var i: usize = 0;
    while (i + 3 < num_bytes) : (i += 1) {
        var skip = updateNodes(num_bytes, position, i, ringbuffer, ringbuffer_mask, params, max_backward_limit, dist_cache, matches[cur_match_pos..][0..num_matches[i]], model, &queue, nodes);
        if (skip < long_copy_quick_step) skip = 0;
        cur_match_pos += num_matches[i];
        if (num_matches[i] == 1 and matches[cur_match_pos - 1].length() > max_zopfli_len) {
            skip = @max(matches[cur_match_pos - 1].length(), skip);
        }
        if (skip > 1) {
            skip -= 1;
            while (skip != 0) {
                i += 1;
                if (i + 3 >= num_bytes) break;
                evaluateNode(position, i, max_backward_limit, gap, dist_cache, model, &queue, nodes);
                cur_match_pos += num_matches[i];
                skip -= 1;
            }
        }
    }
    return computeShortestPathFromNodes(num_bytes, nodes);
}

pub const State = @import("backward_references.zig").State;

fn zopfliComputeShortestPath(gpa: Allocator, num_bytes: usize, position: usize, ringbuffer: [*]const u8, rb_slice: []const u8, ringbuffer_mask: usize, params: *const Params, dist_cache: *const [16]i32, hasher: *hash.H10, nodes: []ZopfliNode) Allocator.Error!usize {
    const max_backward_limit = common.maxBackwardLimit(@intCast(params.lgwin));
    const max_zopfli_len = maxZopfliLen(params);
    var queue: StartPosQueue = .{};
    const matches = try gpa.alloc(BackwardMatch, 2 * (hash.max_num_matches_h10 + 64));
    defer gpa.free(matches);
    const store_end = if (num_bytes >= hash.H10.store_lookahead) position + num_bytes - hash.H10.store_lookahead + 1 else position;
    const gap: usize = 0;
    const model = try gpa.create(CostModel);
    defer gpa.destroy(model);
    nodes[0].length = 0;
    nodes[0].u = @bitCast(@as(f32, 0));
    try model.init(gpa, &params.dist, num_bytes);
    defer model.deinit(gpa);
    model.setFromLiteralCosts(position, rb_slice, ringbuffer_mask);
    var i: usize = 0;
    while (i + hash.H10.hash_type_length - 1 < num_bytes) : (i += 1) {
        const pos = position + i;
        const max_distance = @min(pos, max_backward_limit);
        const dictionary_start = @min(pos, max_backward_limit);
        var num_matches = hasher.findAllMatches(ringbuffer, ringbuffer_mask, pos, num_bytes - i, max_distance, dictionary_start + gap, params, matches.ptr);
        if (num_matches > 0 and matches[num_matches - 1].length() > max_zopfli_len) {
            matches[0] = matches[num_matches - 1];
            num_matches = 1;
        }
        var skip = updateNodes(num_bytes, position, i, ringbuffer, ringbuffer_mask, params, max_backward_limit, dist_cache, matches[0..num_matches], model, &queue, nodes);
        if (skip < long_copy_quick_step) skip = 0;
        if (num_matches == 1 and matches[0].length() > max_zopfli_len) skip = @max(matches[0].length(), skip);
        if (skip > 1) {
            hasher.storeRange(ringbuffer, ringbuffer_mask, pos + 1, @min(pos + skip, store_end));
            skip -= 1;
            while (skip != 0) {
                i += 1;
                if (i + hash.H10.hash_type_length - 1 >= num_bytes) break;
                evaluateNode(position, i, max_backward_limit, gap, dist_cache, model, &queue, nodes);
                skip -= 1;
            }
        }
    }
    return computeShortestPathFromNodes(num_bytes, nodes);
}

/// The commands of the quality 10: one shortest path search with costs
/// estimated from the literals.
pub fn createZopfliBackwardReferences(gpa: Allocator, num_bytes: usize, position: usize, ringbuffer: [*]const u8, rb_slice: []const u8, ringbuffer_mask: usize, params: *const Params, hasher: *hash.H10, st: State) Allocator.Error!void {
    const nodes = try gpa.alloc(ZopfliNode, num_bytes + 1);
    defer gpa.free(nodes);
    initZopfliNodes(nodes);
    st.num_commands.* += try zopfliComputeShortestPath(gpa, num_bytes, position, ringbuffer, rb_slice, ringbuffer_mask, params, st.dist_cache, hasher, nodes);
    zopfliCreateCommands(num_bytes, position, nodes, st.dist_cache, st.last_insert_len, params, st.commands, st.num_literals);
}

/// The commands of the quality 11: two shortest path searches, the second
/// with costs from the statistics of the commands of the first.
pub fn createHqZopfliBackwardReferences(gpa: Allocator, num_bytes: usize, position: usize, ringbuffer: [*]const u8, rb_slice: []const u8, ringbuffer_mask: usize, params: *const Params, hasher: *hash.H10, st: State) Allocator.Error!void {
    const max_backward_limit = common.maxBackwardLimit(@intCast(params.lgwin));
    const num_matches = try gpa.alloc(u32, num_bytes);
    defer gpa.free(num_matches);
    var matches: std.ArrayList(BackwardMatch) = .empty;
    defer matches.deinit(gpa);
    try matches.resize(gpa, 4 * num_bytes);
    const store_end = if (num_bytes >= hash.H10.store_lookahead) position + num_bytes - hash.H10.store_lookahead + 1 else position;
    var cur_match_pos: usize = 0;
    const gap: usize = 0;
    const model = try gpa.create(CostModel);
    defer gpa.destroy(model);
    var i: usize = 0;
    while (i + hash.H10.hash_type_length - 1 < num_bytes) : (i += 1) {
        const pos = position + i;
        const max_distance = @min(pos, max_backward_limit);
        const dictionary_start = @min(pos, max_backward_limit);
        const max_length = num_bytes - i;
        // The reference grows the array to at least the needed size, to
        // twice its size when that is larger.
        const needed = cur_match_pos + hash.max_num_matches_h10;
        if (matches.items.len < needed) {
            var new_size = if (matches.items.len == 0) needed else matches.items.len;
            while (new_size < needed) new_size *= 2;
            try matches.resize(gpa, new_size);
        }
        const num_found_matches = hasher.findAllMatches(ringbuffer, ringbuffer_mask, pos, max_length, max_distance, dictionary_start + gap, params, matches.items[cur_match_pos..].ptr);
        const cur_match_end = cur_match_pos + num_found_matches;
        num_matches[i] = @intCast(num_found_matches);
        if (num_found_matches > 0) {
            const match_len = matches.items[cur_match_end - 1].length();
            if (match_len > max_zopfli_len_quality_11) {
                const skip = match_len - 1;
                matches.items[cur_match_pos] = matches.items[cur_match_end - 1];
                cur_match_pos += 1;
                num_matches[i] = 1;
                hasher.storeRange(ringbuffer, ringbuffer_mask, pos + 1, @min(pos + match_len, store_end));
                @memset(num_matches[i + 1 ..][0..skip], 0);
                i += skip;
            } else {
                cur_match_pos = cur_match_end;
            }
        }
    }
    const orig_num_literals = st.num_literals.*;
    const orig_last_insert_len = st.last_insert_len.*;
    const orig_dist_cache = st.dist_cache[0..4].*;
    const orig_num_commands = st.num_commands.*;
    const nodes = try gpa.alloc(ZopfliNode, num_bytes + 1);
    defer gpa.free(nodes);
    try model.init(gpa, &params.dist, num_bytes);
    defer model.deinit(gpa);
    for (0..2) |pass| {
        initZopfliNodes(nodes);
        if (pass == 0) {
            model.setFromLiteralCosts(position, rb_slice, ringbuffer_mask);
        } else {
            model.setFromCommands(position, rb_slice, ringbuffer_mask, st.commands[0 .. st.num_commands.* - orig_num_commands], orig_last_insert_len);
        }
        st.num_commands.* = orig_num_commands;
        st.num_literals.* = orig_num_literals;
        st.last_insert_len.* = orig_last_insert_len;
        st.dist_cache[0..4].* = orig_dist_cache;
        st.num_commands.* += zopfliIterate(num_bytes, position, ringbuffer, ringbuffer_mask, params, gap, st.dist_cache, model, num_matches, matches.items, nodes);
        zopfliCreateCommands(num_bytes, position, nodes, st.dist_cache, st.last_insert_len, params, st.commands, st.num_literals);
    }
}
