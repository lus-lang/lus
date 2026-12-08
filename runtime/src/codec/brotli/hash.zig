//! The hash tables that find backward references for the qualities 2 to 9
//! (brotli 1.1.0, enc/hash.h and the hash_*_inc.h templates). Each hasher
//! keeps the probing order, the replacement policy, and the scoring of the
//! reference, so the matches it reports are the matches of the reference.

const std = @import("std");
const common = @import("common.zig");
const decompress = @import("decompress.zig");
const static_dict = @import("static_dict.zig");

const Allocator = std.mem.Allocator;
const Params = common.Params;
const findMatchLengthWithLimit = common.findMatchLengthWithLimit;
const load32 = common.load32;
const load64 = common.load64;
const window_gap = common.window_gap;

pub const hash_mul32: u32 = 0x1E35A7BD;
pub const hash_mul64: u64 = 0x1FE35A7BD3579BD3;

pub const literal_byte_score = 135;
pub const distance_bit_penalty = 30;
pub const score_base = distance_bit_penalty * 8 * @sizeOf(usize);

/// The static dictionary hash: two candidate words for each 14 bit hash
/// of the next four bytes (enc/dictionary_hash.c, little endian).
const dict_hash_words: *const [32768 * 2]u8 = @embedFile("dict_hash_words.bin");
const dict_hash_lengths: *const [32768]u8 = @embedFile("dict_hash_lengths.bin");

const cutoff_transforms_count = 10;
const cutoff_transforms: u64 = 0x071B520ADA2D3200;

pub const SearchResult = struct {
    len: usize = 0,
    distance: usize = 0,
    score: usize = 0,
    len_code_delta: i32 = 0,
};

/// The counters that switch off the static dictionary search when it
/// keeps failing.
pub const Common = struct {
    dict_num_lookups: usize = 0,
    dict_num_matches: usize = 0,
};

pub inline fn cacheDistance(d: i32) usize {
    return @bitCast(@as(isize, d));
}

pub inline fn backwardReferenceScore(copy_length: usize, backward_reference_offset: usize) usize {
    return score_base +% literal_byte_score *% copy_length -% distance_bit_penalty *% @as(usize, common.log2FloorNonZero(backward_reference_offset));
}

pub inline fn backwardReferenceScoreUsingLastDistance(copy_length: usize) usize {
    return literal_byte_score * copy_length + score_base + 15;
}

pub inline fn backwardReferencePenaltyUsingLastDistance(distance_short_code: usize) usize {
    return 39 + ((@as(usize, 0x1CA10) >> @intCast(distance_short_code & 0xE)) & 0xE);
}

pub inline fn hash14(data: [*]const u8) u32 {
    return (load32(data) *% hash_mul32) >> (32 - 14);
}

pub inline fn extendDistanceCache(distance_cache: *[16]i32, num_distances: usize) void {
    if (num_distances > 4) {
        const last_distance = distance_cache[0];
        distance_cache[4] = last_distance -% 1;
        distance_cache[5] = last_distance +% 1;
        distance_cache[6] = last_distance -% 2;
        distance_cache[7] = last_distance +% 2;
        distance_cache[8] = last_distance -% 3;
        distance_cache[9] = last_distance +% 3;
        if (num_distances > 10) {
            const next_last_distance = distance_cache[1];
            distance_cache[10] = next_last_distance -% 1;
            distance_cache[11] = next_last_distance +% 1;
            distance_cache[12] = next_last_distance -% 2;
            distance_cache[13] = next_last_distance +% 2;
            distance_cache[14] = next_last_distance -% 3;
            distance_cache[15] = next_last_distance +% 3;
        }
    }
}

inline fn testStaticDictionaryItem(len: usize, word_idx: usize, data: [*]const u8, max_length: usize, max_backward: usize, max_distance: usize, out: *SearchResult) bool {
    const offset = decompress.dict_offsets[len] + len * word_idx;
    if (len > max_length) return false;
    const matchlen = findMatchLengthWithLimit(data, decompress.dictionary[offset..].ptr, len);
    if (matchlen + cutoff_transforms_count <= len or matchlen == 0) return false;
    const cut = len - matchlen;
    const transform_id = (cut << 2) + @as(usize, @intCast((cutoff_transforms >> @intCast(cut * 6)) & 0x3F));
    const backward = max_backward + 1 + word_idx + (transform_id << decompress.dict_size_bits[len]);
    if (backward > max_distance) return false;
    const score = backwardReferenceScore(matchlen, backward);
    if (score < out.score) return false;
    out.len = matchlen;
    out.len_code_delta = @as(i32, @intCast(len)) - @as(i32, @intCast(matchlen));
    out.distance = backward;
    out.score = score;
    return true;
}

pub inline fn searchInStaticDictionary(c: *Common, data: [*]const u8, max_length: usize, max_backward: usize, max_distance: usize, out: *SearchResult, shallow: bool) void {
    if (c.dict_num_matches < (c.dict_num_lookups >> 7)) return;
    var key: usize = @as(usize, hash14(data)) << 1;
    const n: usize = if (shallow) 1 else 2;
    for (0..n) |_| {
        c.dict_num_lookups += 1;
        const len = dict_hash_lengths[key];
        if (len != 0) {
            const word = std.mem.readInt(u16, dict_hash_words[key * 2 ..][0..2], .little);
            if (testStaticDictionaryItem(len, word, data, max_length, max_backward, max_distance, out)) {
                c.dict_num_matches += 1;
            }
        }
        key += 1;
    }
}

/// The arguments of a search, shared by every hasher.
pub const Search = struct {
    data: [*]const u8,
    ring_buffer_mask: usize,
    distance_cache: *const [16]i32,
    cur_ix: usize,
    max_length: usize,
    max_backward: usize,
    dictionary_distance: usize,
    max_distance: usize,
};

/// H2, H3, H4, and H54: one or a few slots per bucket, written in turn.
pub fn Quickly(comptime bucket_bits: u5, comptime sweep_bits: u2, comptime hash_len: u4, comptime use_dictionary: bool) type {
    return struct {
        const Self = @This();
        const bucket_size: usize = 1 << bucket_bits;
        const bucket_mask: usize = bucket_size - 1;
        const sweep: usize = 1 << sweep_bits;
        const sweep_mask: usize = (sweep - 1) << 3;
        pub const hash_type_length = 8;
        pub const store_lookahead = 8;

        common: Common = .{},
        buckets: []u32,

        inline fn hashBytes(data: [*]const u8) u32 {
            const shl: u6 = 64 - 8 * @as(u32, hash_len);
            const shr: u6 = 64 - @as(u32, bucket_bits);
            const h = (load64(data) << shl) *% hash_mul64;
            return @intCast(h >> shr);
        }

        pub fn init(gpa: Allocator) Allocator.Error!Self {
            return .{ .buckets = try gpa.alloc(u32, bucket_size) };
        }

        pub fn deinit(self: *Self, gpa: Allocator) void {
            gpa.free(self.buckets);
        }

        pub fn prepare(self: *Self, one_shot: bool, input_size: usize, data: [*]const u8) void {
            const partial_prepare_threshold = bucket_size >> 5;
            if (one_shot and input_size <= partial_prepare_threshold) {
                for (0..input_size) |i| {
                    const key = hashBytes(data + i);
                    if (sweep == 1) {
                        self.buckets[key] = 0;
                    } else {
                        for (0..sweep) |j| self.buckets[(key + (j << 3)) & bucket_mask] = 0;
                    }
                }
            } else {
                @memset(self.buckets, 0);
            }
        }

        pub inline fn store(self: *Self, data: [*]const u8, mask: usize, ix: usize) void {
            const key = hashBytes(data + (ix & mask));
            if (sweep == 1) {
                self.buckets[key] = @truncate(ix);
            } else {
                const off = ix & sweep_mask;
                self.buckets[(key + off) & bucket_mask] = @truncate(ix);
            }
        }

        pub inline fn storeRange(self: *Self, data: [*]const u8, mask: usize, ix_start: usize, ix_end: usize) void {
            var i = ix_start;
            while (i < ix_end) : (i += 1) self.store(data, mask, i);
        }

        pub fn stitchToPreviousBlock(self: *Self, num_bytes: usize, position: usize, ringbuffer: [*]const u8, mask: usize) void {
            if (num_bytes >= hash_type_length - 1 and position >= 3) {
                self.store(ringbuffer, mask, position - 3);
                self.store(ringbuffer, mask, position - 2);
                self.store(ringbuffer, mask, position - 1);
            }
        }

        pub inline fn prefetch(self: *Self, data: [*]const u8, mask: usize, ix: usize) void {
            @prefetch(&self.buckets[hashBytes(data + (ix & mask))], .{});
        }

        pub inline fn prepareDistanceCache(_: *Self, _: *[16]i32) void {}

        pub inline fn findLongestMatch(self: *Self, s: Search, out: *SearchResult) void {
            const data = s.data;
            const buckets = self.buckets;
            const best_len_in = out.len;
            const cur_ix = s.cur_ix;
            const cur_ix_masked = cur_ix & s.ring_buffer_mask;
            var compare_char = data[cur_ix_masked + best_len_in];
            const key: usize = hashBytes(data + cur_ix_masked);
            const min_score = out.score;
            var best_score = out.score;
            var best_len = best_len_in;
            const cached_backward = cacheDistance(s.distance_cache[0]);
            var prev_ix = cur_ix -% cached_backward;
            const mask32: usize = @as(u32, @truncate(s.ring_buffer_mask));
            out.len_code_delta = 0;
            if (prev_ix < cur_ix) {
                prev_ix &= mask32;
                if (compare_char == data[prev_ix + best_len]) {
                    const len = findMatchLengthWithLimit(data + prev_ix, data + cur_ix_masked, s.max_length);
                    if (len >= 4) {
                        const score = backwardReferenceScoreUsingLastDistance(len);
                        if (best_score < score) {
                            out.len = len;
                            out.distance = cached_backward;
                            out.score = score;
                            if (sweep == 1) {
                                buckets[key] = @truncate(cur_ix);
                                return;
                            } else {
                                best_len = len;
                                best_score = score;
                                compare_char = data[cur_ix_masked + len];
                            }
                        }
                    }
                }
            }
            var key_out: usize = undefined;
            if (sweep == 1) {
                prev_ix = buckets[key];
                buckets[key] = @truncate(cur_ix);
                const backward = cur_ix -% prev_ix;
                prev_ix &= mask32;
                if (compare_char != data[prev_ix + best_len_in]) return;
                if (backward == 0 or backward > s.max_backward) return;
                const len = findMatchLengthWithLimit(data + prev_ix, data + cur_ix_masked, s.max_length);
                if (len >= 4) {
                    const score = backwardReferenceScore(len, backward);
                    if (best_score < score) {
                        out.len = len;
                        out.distance = backward;
                        out.score = score;
                        return;
                    }
                }
            } else {
                var keys: [sweep]usize = undefined;
                for (0..sweep) |i| keys[i] = (key + (i << 3)) & bucket_mask;
                key_out = keys[(cur_ix & sweep_mask) >> 3];
                for (0..sweep) |i| {
                    prev_ix = buckets[keys[i]];
                    const backward = cur_ix -% prev_ix;
                    prev_ix &= mask32;
                    if (compare_char != data[prev_ix + best_len]) continue;
                    if (backward == 0 or backward > s.max_backward) continue;
                    const len = findMatchLengthWithLimit(data + prev_ix, data + cur_ix_masked, s.max_length);
                    if (len >= 4) {
                        const score = backwardReferenceScore(len, backward);
                        if (best_score < score) {
                            best_len = len;
                            out.len = len;
                            compare_char = data[cur_ix_masked + len];
                            best_score = score;
                            out.score = score;
                            out.distance = backward;
                        }
                    }
                }
            }
            if (use_dictionary and min_score == out.score) {
                searchInStaticDictionary(&self.common, data + cur_ix_masked, s.max_length, s.dictionary_distance, s.max_distance, out, true);
            }
            if (sweep != 1) buckets[key_out] = @truncate(cur_ix);
        }
    };
}

/// H5 and H6: a ring of the newest positions in each bucket. H6 hashes
/// five bytes into 15 bits and compares four bytes before it measures a
/// match.
pub fn LongestMatch(comptime wide: bool) type {
    return struct {
        const Self = @This();
        pub const hash_type_length = if (wide) 8 else 4;
        pub const store_lookahead = if (wide) 8 else 4;

        common: Common = .{},
        bucket_size: usize,
        block_size: usize,
        hash_shift: u5,
        block_mask: u32,
        block_bits: u5,
        num_last_distances_to_check: usize,
        num: []u16,
        buckets: []u32,

        inline fn hashBytes(self: *const Self, data: [*]const u8) usize {
            if (wide) {
                const h = load64(data) *% (hash_mul64 << (64 - 5 * 8));
                return @intCast(h >> (64 - 15));
            } else {
                return (load32(data) *% hash_mul32) >> self.hash_shift;
            }
        }

        pub fn init(gpa: Allocator, hp: common.HasherParams) Allocator.Error!Self {
            const bucket_size = @as(usize, 1) << @intCast(hp.bucket_bits);
            const block_size = @as(usize, 1) << @intCast(hp.block_bits);
            const num = try gpa.alloc(u16, bucket_size);
            errdefer gpa.free(num);
            // `prepare` zeroes the counts, and a search reads only the
            // entries of a bucket that its count says are written.
            const buckets = try gpa.alloc(u32, bucket_size * block_size);
            return .{
                .bucket_size = bucket_size,
                .block_size = block_size,
                .hash_shift = @intCast(32 - hp.bucket_bits),
                .block_mask = @intCast(block_size - 1),
                .block_bits = @intCast(hp.block_bits),
                .num_last_distances_to_check = @intCast(hp.num_last_distances_to_check),
                .num = num,
                .buckets = buckets,
            };
        }

        pub fn deinit(self: *Self, gpa: Allocator) void {
            gpa.free(self.num);
            gpa.free(self.buckets);
        }

        pub fn prepare(self: *Self, one_shot: bool, input_size: usize, data: [*]const u8) void {
            const partial_prepare_threshold = self.bucket_size >> 6;
            if (one_shot and input_size <= partial_prepare_threshold) {
                for (0..input_size) |i| self.num[self.hashBytes(data + i)] = 0;
            } else {
                @memset(self.num, 0);
            }
        }

        pub inline fn store(self: *Self, data: [*]const u8, mask: usize, ix: usize) void {
            const key = self.hashBytes(data + (ix & mask));
            const minor_ix = self.num[key] & self.block_mask;
            const offset = minor_ix + (key << self.block_bits);
            self.buckets[offset] = @truncate(ix);
            self.num[key] +%= 1;
        }

        pub inline fn storeRange(self: *Self, data: [*]const u8, mask: usize, ix_start: usize, ix_end: usize) void {
            var i = ix_start;
            while (i < ix_end) : (i += 1) self.store(data, mask, i);
        }

        pub fn stitchToPreviousBlock(self: *Self, num_bytes: usize, position: usize, ringbuffer: [*]const u8, mask: usize) void {
            if (num_bytes >= hash_type_length - 1 and position >= 3) {
                self.store(ringbuffer, mask, position - 3);
                self.store(ringbuffer, mask, position - 2);
                self.store(ringbuffer, mask, position - 1);
            }
        }

        pub inline fn prefetch(self: *Self, data: [*]const u8, mask: usize, ix: usize) void {
            const key = self.hashBytes(data + (ix & mask));
            @prefetch(&self.num[key], .{});
            @prefetch(&self.buckets[key << self.block_bits], .{});
        }

        pub inline fn prepareDistanceCache(self: *Self, distance_cache: *[16]i32) void {
            extendDistanceCache(distance_cache, self.num_last_distances_to_check);
        }

        pub inline fn findLongestMatch(self: *Self, s: Search, out: *SearchResult) void {
            const data = s.data;
            const mask = s.ring_buffer_mask;
            const cur_ix = s.cur_ix;
            const cur_ix_masked = cur_ix & mask;
            const min_score = out.score;
            var best_score = out.score;
            var best_len = out.len;
            out.len = 0;
            out.len_code_delta = 0;
            for (0..self.num_last_distances_to_check) |i| {
                const backward = cacheDistance(s.distance_cache[i]);
                var prev_ix = cur_ix -% backward;
                if (prev_ix >= cur_ix) continue;
                if (backward > s.max_backward) continue;
                prev_ix &= mask;
                if (cur_ix_masked + best_len > mask or prev_ix + best_len > mask or
                    data[cur_ix_masked + best_len] != data[prev_ix + best_len]) continue;
                const len = findMatchLengthWithLimit(data + prev_ix, data + cur_ix_masked, s.max_length);
                if (len >= 3 or (len == 2 and i < 2)) {
                    var score = backwardReferenceScoreUsingLastDistance(len);
                    if (best_score < score) {
                        if (i != 0) score -= backwardReferencePenaltyUsingLastDistance(i);
                        if (best_score < score) {
                            best_score = score;
                            best_len = len;
                            out.len = best_len;
                            out.distance = backward;
                            out.score = best_score;
                        }
                    }
                }
            }
            {
                const key = self.hashBytes(data + cur_ix_masked);
                const bucket = self.buckets[key << self.block_bits ..];
                const n: usize = self.num[key];
                const down: usize = if (n > self.block_size) n - self.block_size else 0;
                const first4 = load32(data + cur_ix_masked);
                var i = n;
                while (i > down) {
                    i -= 1;
                    var prev_ix: usize = bucket[i & self.block_mask];
                    const backward = cur_ix -% prev_ix;
                    if (backward > s.max_backward) break;
                    prev_ix &= mask;
                    if (cur_ix_masked + best_len > mask or prev_ix + best_len > mask or
                        data[cur_ix_masked + best_len] != data[prev_ix + best_len]) continue;
                    if (wide) {
                        if (first4 != load32(data + prev_ix)) continue;
                        const len = findMatchLengthWithLimit(data + prev_ix + 4, data + cur_ix_masked + 4, s.max_length -% 4) + 4;
                        const score = backwardReferenceScore(len, backward);
                        if (best_score < score) {
                            best_score = score;
                            best_len = len;
                            out.len = best_len;
                            out.distance = backward;
                            out.score = best_score;
                        }
                    } else {
                        const len = findMatchLengthWithLimit(data + prev_ix, data + cur_ix_masked, s.max_length);
                        if (len >= 4) {
                            const score = backwardReferenceScore(len, backward);
                            if (best_score < score) {
                                best_score = score;
                                best_len = len;
                                out.len = best_len;
                                out.distance = backward;
                                out.score = best_score;
                            }
                        }
                    }
                }
                bucket[n & self.block_mask] = @truncate(cur_ix);
                self.num[key] +%= 1;
            }
            if (min_score == out.score) {
                searchInStaticDictionary(&self.common, data + cur_ix_masked, s.max_length, s.dictionary_distance, s.max_distance, out, false);
            }
        }
    };
}

/// H40, H41, and H42: chains of positions in banks that recycle their
/// oldest nodes, for windows of up to 64 KiB.
pub fn ForgetfulChain(comptime bucket_bits: u5, comptime num_banks: usize, comptime bank_bits: u5, comptime num_last_distances_to_check: usize) type {
    return struct {
        const Self = @This();
        const bank_size: usize = 1 << bank_bits;
        const bucket_size: usize = 1 << bucket_bits;
        pub const hash_type_length = 4;
        pub const store_lookahead = 4;
        const Slot = struct { delta: u16, next: u16 };

        common: Common = .{},
        free_slot_idx: [num_banks]u16 = @splat(0),
        max_hops: usize,
        addr: []u32,
        head: []u16,
        tiny_hash: []u8,
        banks: [][bank_size]Slot,

        inline fn hashBytes(data: [*]const u8) usize {
            const shr: u5 = 32 - @as(u32, bucket_bits);
            return (load32(data) *% hash_mul32) >> shr;
        }

        pub fn init(gpa: Allocator, quality: i32) Allocator.Error!Self {
            const addr = try gpa.alloc(u32, bucket_size);
            errdefer gpa.free(addr);
            const head = try gpa.alloc(u16, bucket_size);
            errdefer gpa.free(head);
            const tiny_hash = try gpa.alloc(u8, 65536);
            errdefer gpa.free(tiny_hash);
            const banks = try gpa.alloc([bank_size]Slot, num_banks);
            for (banks) |*b| @memset(b, .{ .delta = 0, .next = 0 });
            const base: usize = if (quality > 6) 7 else 8;
            return .{
                .max_hops = base << @intCast(quality - 4),
                .addr = addr,
                .head = head,
                .tiny_hash = tiny_hash,
                .banks = banks,
            };
        }

        pub fn deinit(self: *Self, gpa: Allocator) void {
            gpa.free(self.addr);
            gpa.free(self.head);
            gpa.free(self.tiny_hash);
            gpa.free(self.banks);
        }

        pub fn prepare(self: *Self, one_shot: bool, input_size: usize, data: [*]const u8) void {
            const partial_prepare_threshold = bucket_size >> 6;
            if (one_shot and input_size <= partial_prepare_threshold) {
                for (0..input_size) |i| {
                    const bucket = hashBytes(data + i);
                    self.addr[bucket] = 0xCCCCCCCC;
                    self.head[bucket] = 0xCCCC;
                }
            } else {
                @memset(self.addr, 0xCCCCCCCC);
                @memset(self.head, 0);
            }
            @memset(self.tiny_hash, 0);
            self.free_slot_idx = @splat(0);
        }

        pub inline fn store(self: *Self, data: [*]const u8, mask: usize, ix: usize) void {
            const key = hashBytes(data + (ix & mask));
            const bank = key & (num_banks - 1);
            const idx = self.free_slot_idx[bank] & (bank_size - 1);
            self.free_slot_idx[bank] +%= 1;
            var delta = ix -% self.addr[key];
            self.tiny_hash[@as(u16, @truncate(ix))] = @truncate(key);
            if (delta > 0xFFFF) delta = 0xFFFF;
            self.banks[bank][idx] = .{ .delta = @intCast(delta), .next = self.head[key] };
            self.addr[key] = @truncate(ix);
            self.head[key] = @intCast(idx);
        }

        pub inline fn storeRange(self: *Self, data: [*]const u8, mask: usize, ix_start: usize, ix_end: usize) void {
            var i = ix_start;
            while (i < ix_end) : (i += 1) self.store(data, mask, i);
        }

        pub fn stitchToPreviousBlock(self: *Self, num_bytes: usize, position: usize, ringbuffer: [*]const u8, mask: usize) void {
            if (num_bytes >= hash_type_length - 1 and position >= 3) {
                self.store(ringbuffer, mask, position - 3);
                self.store(ringbuffer, mask, position - 2);
                self.store(ringbuffer, mask, position - 1);
            }
        }

        pub inline fn prefetch(self: *Self, data: [*]const u8, mask: usize, ix: usize) void {
            const key = hashBytes(data + (ix & mask));
            @prefetch(&self.addr[key], .{});
            @prefetch(&self.head[key], .{});
        }

        pub inline fn prepareDistanceCache(_: *Self, distance_cache: *[16]i32) void {
            extendDistanceCache(distance_cache, num_last_distances_to_check);
        }

        pub inline fn findLongestMatch(self: *Self, s: Search, out: *SearchResult) void {
            const data = s.data;
            const mask = s.ring_buffer_mask;
            const cur_ix = s.cur_ix;
            const cur_ix_masked = cur_ix & mask;
            const min_score = out.score;
            var best_score = out.score;
            var best_len = out.len;
            const key = hashBytes(data + cur_ix_masked);
            const tiny_hash: u8 = @truncate(key);
            out.len = 0;
            out.len_code_delta = 0;
            for (0..num_last_distances_to_check) |i| {
                const backward = cacheDistance(s.distance_cache[i]);
                var prev_ix = cur_ix -% backward;
                if (i > 0 and self.tiny_hash[@as(u16, @truncate(prev_ix))] != tiny_hash) continue;
                if (prev_ix >= cur_ix or backward > s.max_backward) continue;
                prev_ix &= mask;
                const len = findMatchLengthWithLimit(data + prev_ix, data + cur_ix_masked, s.max_length);
                if (len >= 2) {
                    var score = backwardReferenceScoreUsingLastDistance(len);
                    if (best_score < score) {
                        if (i != 0) score -= backwardReferencePenaltyUsingLastDistance(i);
                        if (best_score < score) {
                            best_score = score;
                            best_len = len;
                            out.len = best_len;
                            out.distance = backward;
                            out.score = best_score;
                        }
                    }
                }
            }
            {
                const bank = key & (num_banks - 1);
                var backward: usize = 0;
                var hops = self.max_hops;
                var delta = cur_ix -% self.addr[key];
                var slot: usize = self.head[key];
                while (hops > 0) {
                    hops -= 1;
                    const last = slot;
                    backward +%= delta;
                    if (backward > s.max_backward) break;
                    const prev_ix = (cur_ix -% backward) & mask;
                    slot = self.banks[bank][last].next;
                    delta = self.banks[bank][last].delta;
                    if (cur_ix_masked + best_len > mask or prev_ix + best_len > mask or
                        data[cur_ix_masked + best_len] != data[prev_ix + best_len]) continue;
                    const len = findMatchLengthWithLimit(data + prev_ix, data + cur_ix_masked, s.max_length);
                    if (len >= 4) {
                        const score = backwardReferenceScore(len, backward);
                        if (best_score < score) {
                            best_score = score;
                            best_len = len;
                            out.len = best_len;
                            out.distance = backward;
                            out.score = best_score;
                        }
                    }
                }
                self.store(data, mask, cur_ix);
            }
            if (out.score == min_score) {
                searchInStaticDictionary(&self.common, data + cur_ix_masked, s.max_length, s.dictionary_distance, s.max_distance, out, false);
            }
        }
    };
}

/// The rolling hash of 32 bytes that finds the long distant matches of a
/// large window.
pub fn Rolling(comptime jump: usize) type {
    return struct {
        const Self = @This();
        const chunk_len = 32;
        const num_buckets = 16777216;
        const hash_mask: u32 = num_buckets * 64 - 1;
        const invalid_pos: u32 = 0xffffffff;
        const factor: u32 = 69069;
        pub const hash_type_length = 4;
        pub const store_lookahead = 4;

        state: u32 = 0,
        table: []u32,
        next_ix: usize = 0,
        factor_remove: u32,

        inline fn hashByte(byte: u8) u32 {
            return @as(u32, byte) + 1;
        }

        pub fn init(gpa: Allocator) Allocator.Error!Self {
            const table = try gpa.alloc(u32, num_buckets);
            @memset(table, invalid_pos);
            var factor_remove: u32 = 1;
            var i: usize = 0;
            while (i < chunk_len) : (i += jump) factor_remove *%= factor;
            return .{ .table = table, .factor_remove = factor_remove };
        }

        pub fn deinit(self: *Self, gpa: Allocator) void {
            gpa.free(self.table);
        }

        pub fn prepare(self: *Self, _: bool, input_size: usize, data: [*]const u8) void {
            if (input_size < chunk_len) return;
            self.state = 0;
            var i: usize = 0;
            while (i < chunk_len) : (i += jump) self.state = factor *% self.state +% hashByte(data[i]);
        }

        pub inline fn store(_: *Self, _: [*]const u8, _: usize, _: usize) void {}

        pub inline fn storeRange(_: *Self, _: [*]const u8, _: usize, _: usize, _: usize) void {}

        pub fn stitchToPreviousBlock(self: *Self, num_bytes: usize, position_in: usize, ringbuffer: [*]const u8, mask: usize) void {
            var position = position_in;
            var available = num_bytes;
            if ((position & (jump - 1)) != 0) {
                const diff = jump - (position & (jump - 1));
                available = if (diff > available) 0 else available - diff;
                position += diff;
            }
            const position_masked = position & mask;
            if (available > mask - position_masked) available = mask - position_masked;
            self.prepare(false, available, ringbuffer + (position & mask));
            self.next_ix = position;
        }

        pub inline fn prefetch(_: *Self, _: [*]const u8, _: usize, _: usize) void {}

        pub inline fn prepareDistanceCache(_: *Self, _: *[16]i32) void {}

        pub inline fn findLongestMatch(self: *Self, s: Search, out: *SearchResult) void {
            const data = s.data;
            const mask = s.ring_buffer_mask;
            const cur_ix = s.cur_ix;
            const cur_ix_masked = cur_ix & mask;
            if ((cur_ix & (jump - 1)) != 0) return;
            if (s.max_length < chunk_len) return;
            var pos = self.next_ix;
            while (pos <= cur_ix) : (pos += jump) {
                const code = self.state & hash_mask;
                const rem = data[pos & mask];
                const add = data[(pos + chunk_len) & mask];
                self.state = factor *% self.state +% hashByte(add) -% self.factor_remove *% hashByte(rem);
                if (code < num_buckets) {
                    const found_ix: usize = self.table[code];
                    self.table[code] = @truncate(pos);
                    if (pos == cur_ix and found_ix != invalid_pos) {
                        const backward: usize = @as(u32, @truncate(cur_ix -% found_ix));
                        if (backward <= s.max_backward) {
                            const found_ix_masked = found_ix & mask;
                            const len = findMatchLengthWithLimit(data + found_ix_masked, data + cur_ix_masked, s.max_length);
                            if (len >= 4 and len > out.len) {
                                const score = backwardReferenceScore(len, backward);
                                if (score > out.score) {
                                    out.len = len;
                                    out.distance = backward;
                                    out.score = score;
                                    out.len_code_delta = 0;
                                }
                            }
                        }
                    }
                }
            }
            self.next_ix = cur_ix + jump;
        }
    };
}

/// H35, H55, and H65: a short distance hasher and a rolling hasher that
/// search one after the other.
pub fn Composite(comptime A: type, comptime B: type) type {
    return struct {
        const Self = @This();
        pub const hash_type_length = @max(A.hash_type_length, B.hash_type_length);
        pub const store_lookahead = @max(A.store_lookahead, B.store_lookahead);

        a: A,
        b: B,

        pub fn deinit(self: *Self, gpa: Allocator) void {
            self.a.deinit(gpa);
            self.b.deinit(gpa);
        }

        pub fn prepare(self: *Self, one_shot: bool, input_size: usize, data: [*]const u8) void {
            self.a.prepare(one_shot, input_size, data);
            self.b.prepare(one_shot, input_size, data);
        }

        pub inline fn store(self: *Self, data: [*]const u8, mask: usize, ix: usize) void {
            self.a.store(data, mask, ix);
            self.b.store(data, mask, ix);
        }

        pub inline fn storeRange(self: *Self, data: [*]const u8, mask: usize, ix_start: usize, ix_end: usize) void {
            self.a.storeRange(data, mask, ix_start, ix_end);
            self.b.storeRange(data, mask, ix_start, ix_end);
        }

        pub fn stitchToPreviousBlock(self: *Self, num_bytes: usize, position: usize, ringbuffer: [*]const u8, mask: usize) void {
            self.a.stitchToPreviousBlock(num_bytes, position, ringbuffer, mask);
            self.b.stitchToPreviousBlock(num_bytes, position, ringbuffer, mask);
        }

        pub inline fn prefetch(self: *Self, data: [*]const u8, mask: usize, ix: usize) void {
            self.a.prefetch(data, mask, ix);
            self.b.prefetch(data, mask, ix);
        }

        pub inline fn prepareDistanceCache(self: *Self, distance_cache: *[16]i32) void {
            self.a.prepareDistanceCache(distance_cache);
            self.b.prepareDistanceCache(distance_cache);
        }

        pub inline fn findLongestMatch(self: *Self, s: Search, out: *SearchResult) void {
            self.a.findLongestMatch(s, out);
            self.b.findLongestMatch(s, out);
        }
    };
}

pub const H2 = Quickly(16, 0, 5, true);
pub const H3 = Quickly(16, 1, 5, false);
pub const H4 = Quickly(17, 2, 5, true);
pub const H54 = Quickly(20, 2, 7, false);
pub const H5 = LongestMatch(false);
pub const H6 = LongestMatch(true);
pub const H40 = ForgetfulChain(15, 1, 16, 4);
pub const H41 = ForgetfulChain(15, 1, 16, 10);
pub const H42 = ForgetfulChain(15, 512, 9, 16);
pub const HRollingFast = Rolling(4);
pub const HRolling = Rolling(1);
pub const H35 = Composite(H3, HRollingFast);
pub const H55 = Composite(H54, HRollingFast);
pub const H65 = Composite(H6, HRolling);

/// The hasher that `chooseHasher` picks for the parameters.
pub const Hasher = union(enum) {
    h2: H2,
    h3: H3,
    h4: H4,
    h5: H5,
    h6: H6,
    h40: H40,
    h41: H41,
    h42: H42,
    h54: H54,
    h35: H35,
    h55: H55,
    h65: H65,
    h10: H10,

    /// `input_len` is the length of the whole input of a one-shot
    /// compression, which bounds the nodes of H10.
    pub fn init(gpa: Allocator, p: *const Params, input_len: usize) Allocator.Error!Hasher {
        const hp = p.hasher;
        return switch (hp.type) {
            2 => .{ .h2 = try H2.init(gpa) },
            3 => .{ .h3 = try H3.init(gpa) },
            4 => .{ .h4 = try H4.init(gpa) },
            5 => .{ .h5 = try H5.init(gpa, hp) },
            6 => .{ .h6 = try H6.init(gpa, hp) },
            40 => .{ .h40 = try H40.init(gpa, p.quality) },
            41 => .{ .h41 = try H41.init(gpa, p.quality) },
            42 => .{ .h42 = try H42.init(gpa, p.quality) },
            54 => .{ .h54 = try H54.init(gpa) },
            35 => blk: {
                var a = try H3.init(gpa);
                errdefer a.deinit(gpa);
                break :blk .{ .h35 = .{ .a = a, .b = try HRollingFast.init(gpa) } };
            },
            55 => blk: {
                var a = try H54.init(gpa);
                errdefer a.deinit(gpa);
                break :blk .{ .h55 = .{ .a = a, .b = try HRollingFast.init(gpa) } };
            },
            65 => blk: {
                var a = try H6.init(gpa, hp);
                errdefer a.deinit(gpa);
                break :blk .{ .h65 = .{ .a = a, .b = try HRolling.init(gpa) } };
            },
            10 => .{ .h10 = try H10.init(gpa, p.lgwin, @min(@as(usize, 1) << @intCast(p.lgwin), input_len)) },
            else => unreachable,
        };
    }

    pub fn deinit(self: *Hasher, gpa: Allocator) void {
        switch (self.*) {
            inline else => |*h| h.deinit(gpa),
        }
    }
};

pub fn chooseHasher(p: *const Params) common.HasherParams {
    var hp: common.HasherParams = .{};
    if (p.quality > 9) {
        hp.type = 10;
    } else if (p.quality == 4 and p.size_hint >= (1 << 20)) {
        hp.type = 54;
    } else if (p.quality < 5) {
        hp.type = p.quality;
    } else if (p.lgwin <= 16) {
        hp.type = if (p.quality < 7) 40 else if (p.quality < 9) 41 else 42;
    } else if (p.size_hint >= (1 << 20) and p.lgwin >= 19) {
        hp.type = 6;
        hp.block_bits = p.quality - 1;
        hp.bucket_bits = 15;
        hp.num_last_distances_to_check = if (p.quality < 7) 4 else if (p.quality < 9) 10 else 16;
    } else {
        hp.type = 5;
        hp.block_bits = p.quality - 1;
        hp.bucket_bits = if (p.quality < 7) 14 else 15;
        hp.num_last_distances_to_check = if (p.quality < 7) 4 else if (p.quality < 9) 10 else 16;
    }
    if (p.lgwin > 24) {
        if (hp.type == 3) hp.type = 35;
        if (hp.type == 54) hp.type = 55;
        if (hp.type == 6) hp.type = 65;
    }
    return hp;
}

pub const BackwardMatch = struct {
    distance: u32,
    length_and_code: u32,

    pub fn init(dist: usize, len: usize) BackwardMatch {
        return .{ .distance = @truncate(dist), .length_and_code = @truncate(len << 5) };
    }

    pub fn initDictionary(dist: usize, len: usize, len_code: usize) BackwardMatch {
        return .{ .distance = @truncate(dist), .length_and_code = @truncate((len << 5) | (if (len == len_code) 0 else len_code)) };
    }

    pub inline fn length(self: BackwardMatch) usize {
        return self.length_and_code >> 5;
    }

    pub inline fn lengthCode(self: BackwardMatch) usize {
        const code = self.length_and_code & 31;
        return if (code != 0) code else self.length();
    }
};

/// The largest number of matches that `H10.findAllMatches` reports.
pub const max_num_matches_h10 = 128;

/// H10: a binary tree of the positions with the same hash, sorted by the
/// bytes that follow them, which finds every match length of the
/// qualities 10 and 11.
pub const H10 = struct {
    const bucket_bits = 17;
    const bucket_size = 1 << bucket_bits;
    const max_tree_search_depth = 64;
    const max_tree_comp_length = 128;
    pub const hash_type_length = 4;
    pub const store_lookahead = max_tree_comp_length;

    window_mask: usize,
    buckets: []u32,
    invalid_pos: u32,
    forest: []u32,

    inline fn hashBytes(data: [*]const u8) u32 {
        return (load32(data) *% hash_mul32) >> (32 - bucket_bits);
    }

    /// The reference allocates a node pair for every position of the
    /// window. A position never exceeds the length of the input, so
    /// `num_nodes` is the smaller of the two, which indexes the same nodes.
    pub fn init(gpa: Allocator, lgwin: i32, num_nodes: usize) Allocator.Error!H10 {
        const window_mask = (@as(usize, 1) << @intCast(lgwin)) - 1;
        const buckets = try gpa.alloc(u32, bucket_size);
        errdefer gpa.free(buckets);
        const forest = try gpa.alloc(u32, 2 * @max(num_nodes, 1));
        @memset(forest, 0);
        return .{
            .window_mask = window_mask,
            .buckets = buckets,
            .invalid_pos = @truncate(0 -% window_mask),
            .forest = forest,
        };
    }

    pub fn deinit(self: *H10, gpa: Allocator) void {
        gpa.free(self.buckets);
        gpa.free(self.forest);
    }

    pub fn prepare(self: *H10, _: bool, _: usize, _: [*]const u8) void {
        @memset(self.buckets, self.invalid_pos);
    }

    inline fn leftChildIndex(self: *const H10, pos: usize) usize {
        return 2 * (pos & self.window_mask);
    }

    inline fn rightChildIndex(self: *const H10, pos: usize) usize {
        return 2 * (pos & self.window_mask) + 1;
    }

    fn storeAndFindMatches(self: *H10, data: [*]const u8, cur_ix: usize, ring_buffer_mask: usize, max_length: usize, max_backward: usize, best_len: ?*usize, matches_in: ?[*]BackwardMatch) ?[*]BackwardMatch {
        var matches = matches_in;
        const cur_ix_masked = cur_ix & ring_buffer_mask;
        const max_comp_len = @min(max_length, max_tree_comp_length);
        const should_reroot_tree = max_length >= max_tree_comp_length;
        const key = hashBytes(data + cur_ix_masked);
        const buckets = self.buckets;
        const forest = self.forest;
        var prev_ix: usize = buckets[key];
        var node_left = self.leftChildIndex(cur_ix);
        var node_right = self.rightChildIndex(cur_ix);
        var best_len_left: usize = 0;
        var best_len_right: usize = 0;
        if (should_reroot_tree) buckets[key] = @truncate(cur_ix);
        var depth_remaining: usize = max_tree_search_depth;
        while (true) : (depth_remaining -= 1) {
            const backward = cur_ix -% prev_ix;
            const prev_ix_masked = prev_ix & ring_buffer_mask;
            if (backward == 0 or backward > max_backward or depth_remaining == 0) {
                if (should_reroot_tree) {
                    forest[node_left] = self.invalid_pos;
                    forest[node_right] = self.invalid_pos;
                }
                break;
            }
            const cur_len = @min(best_len_left, best_len_right);
            const len = cur_len + findMatchLengthWithLimit(data + cur_ix_masked + cur_len, data + prev_ix_masked + cur_len, max_length - cur_len);
            if (matches) |m| {
                if (len > best_len.?.*) {
                    best_len.?.* = len;
                    m[0] = .init(backward, len);
                    matches = m + 1;
                }
            }
            if (len >= max_comp_len) {
                if (should_reroot_tree) {
                    forest[node_left] = forest[self.leftChildIndex(prev_ix)];
                    forest[node_right] = forest[self.rightChildIndex(prev_ix)];
                }
                break;
            }
            if (data[cur_ix_masked + len] > data[prev_ix_masked + len]) {
                best_len_left = len;
                if (should_reroot_tree) forest[node_left] = @truncate(prev_ix);
                node_left = self.rightChildIndex(prev_ix);
                prev_ix = forest[node_left];
            } else {
                best_len_right = len;
                if (should_reroot_tree) forest[node_right] = @truncate(prev_ix);
                node_right = self.leftChildIndex(prev_ix);
                prev_ix = forest[node_right];
            }
        }
        return matches;
    }

    /// Writes the matches at `cur_ix` in order of increasing length and
    /// returns their number.
    pub fn findAllMatches(self: *H10, data: [*]const u8, ring_buffer_mask: usize, cur_ix: usize, max_length: usize, max_backward: usize, dictionary_distance: usize, params: *const Params, matches_in: [*]BackwardMatch) usize {
        var matches = matches_in;
        const cur_ix_masked = cur_ix & ring_buffer_mask;
        var best_len: usize = 1;
        const short_match_max_backward: usize = if (params.quality != 11) 16 else 64;
        var stop = cur_ix -% short_match_max_backward;
        var dict_matches: [static_dict.max_static_dictionary_match_len + 1]u32 = undefined;
        if (cur_ix < short_match_max_backward) stop = 0;
        var i = cur_ix -% 1;
        while (i > stop and best_len <= 2) : (i -%= 1) {
            var prev_ix = i;
            const backward = cur_ix -% prev_ix;
            if (backward > max_backward) break;
            prev_ix &= ring_buffer_mask;
            if (data[cur_ix_masked] != data[prev_ix] or data[cur_ix_masked + 1] != data[prev_ix + 1]) continue;
            const len = findMatchLengthWithLimit(data + prev_ix, data + cur_ix_masked, max_length);
            if (len > best_len) {
                best_len = len;
                matches[0] = .init(backward, len);
                matches += 1;
            }
        }
        if (best_len < max_length) {
            matches = self.storeAndFindMatches(data, cur_ix, ring_buffer_mask, max_length, max_backward, &best_len, matches).?;
        }
        @memset(&dict_matches, static_dict.invalid_match);
        const minlen = @max(4, best_len + 1);
        if (static_dict.findAllStaticDictionaryMatches(data + cur_ix_masked, minlen, max_length, &dict_matches)) {
            const maxlen = @min(static_dict.max_static_dictionary_match_len, max_length);
            var l = minlen;
            while (l <= maxlen) : (l += 1) {
                const dict_id = dict_matches[l];
                if (dict_id < static_dict.invalid_match) {
                    const distance = dictionary_distance + (dict_id >> 5) + 1;
                    if (distance <= params.dist.max_distance) {
                        matches[0] = .initDictionary(distance, l, dict_id & 31);
                        matches += 1;
                    }
                }
            }
        }
        return @intCast(matches - matches_in);
    }

    pub inline fn store(self: *H10, data: [*]const u8, mask: usize, ix: usize) void {
        const max_backward = self.window_mask - window_gap + 1;
        _ = self.storeAndFindMatches(data, ix, mask, max_tree_comp_length, max_backward, null, null);
    }

    pub fn storeRange(self: *H10, data: [*]const u8, mask: usize, ix_start: usize, ix_end: usize) void {
        var i = ix_start;
        var j = ix_start;
        if (ix_start + 63 <= ix_end) i = ix_end - 63;
        if (ix_start + 512 <= i) {
            while (j < i) : (j += 8) self.store(data, mask, j);
        }
        while (i < ix_end) : (i += 1) self.store(data, mask, i);
    }

    pub fn stitchToPreviousBlock(self: *H10, num_bytes: usize, position: usize, ringbuffer: [*]const u8, mask: usize) void {
        if (num_bytes >= hash_type_length - 1 and position >= max_tree_comp_length) {
            const i_start = position - max_tree_comp_length + 1;
            const i_end = @min(position, i_start + num_bytes);
            var i = i_start;
            while (i < i_end) : (i += 1) {
                const max_backward = self.window_mask - @max(window_gap - 1, position - i);
                _ = self.storeAndFindMatches(ringbuffer, i, mask, max_tree_comp_length, max_backward, null, null);
            }
        }
    }

    pub inline fn prefetch(_: *H10, _: [*]const u8, _: usize, _: usize) void {}

    pub fn prepareDistanceCache(_: *H10, _: *[16]i32) void {}
};
