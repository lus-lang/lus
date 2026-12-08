//! The greedy search with one step of lazy matching that turns a block of
//! the ring buffer into commands for the qualities 2 to 9 (brotli 1.1.0,
//! enc/backward_references.c and enc/backward_references_inc.h).

const std = @import("std");
const common = @import("common.zig");
const hash = @import("hash.zig");

const Command = common.Command;
const Params = common.Params;

/// The distance code of `distance`, which is one of the short codes when
/// the distance is close to one of the last distances.
pub inline fn computeDistanceCode(distance: usize, max_distance: usize, dist_cache: *const [16]i32) usize {
    if (distance <= max_distance) {
        const distance_plus_3 = distance + 3;
        const d0 = hash.cacheDistance(dist_cache[0]);
        const d1 = hash.cacheDistance(dist_cache[1]);
        const offset0 = distance_plus_3 -% d0;
        const offset1 = distance_plus_3 -% d1;
        if (distance == d0) {
            return 0;
        } else if (distance == d1) {
            return 1;
        } else if (offset0 < 7) {
            return (@as(usize, 0x9750468) >> @intCast(4 * offset0)) & 0xF;
        } else if (offset1 < 7) {
            return (@as(usize, 0xFDB1ACE) >> @intCast(4 * offset1)) & 0xF;
        } else if (distance == hash.cacheDistance(dist_cache[2])) {
            return 2;
        } else if (distance == hash.cacheDistance(dist_cache[3])) {
            return 3;
        }
    }
    return distance + common.num_distance_short_codes - 1;
}

pub const State = struct {
    dist_cache: *[16]i32,
    last_insert_len: *usize,
    commands: []Command,
    num_commands: *usize,
    num_literals: *usize,
};

pub fn createBackwardReferences(
    hasher: *hash.Hasher,
    num_bytes: usize,
    position: usize,
    ringbuffer: [*]const u8,
    ringbuffer_mask: usize,
    params: *const Params,
    st: State,
) void {
    switch (hasher.*) {
        .h10 => unreachable,
        inline else => |*h| createImpl(@TypeOf(h.*), h, num_bytes, position, ringbuffer, ringbuffer_mask, params, st),
    }
}

fn createImpl(
    comptime H: type,
    h_out: *H,
    num_bytes: usize,
    position_in: usize,
    ringbuffer: [*]const u8,
    ringbuffer_mask: usize,
    params: *const Params,
    st: State,
) void {
    // The hasher and the distance cache live in locals, which the stores
    // to the hash table and the commands cannot alias.
    var h_local = h_out.*;
    defer h_out.* = h_local;
    const h = &h_local;
    var dist_cache_local = st.dist_cache.*;
    defer st.dist_cache.* = dist_cache_local;
    const dist_cache = &dist_cache_local;
    var position = position_in;
    const max_backward_limit = common.maxBackwardLimit(@intCast(params.lgwin));
    var n: usize = 0;
    var insert_length = st.last_insert_len.*;
    const pos_end = position + num_bytes;
    const store_end = if (num_bytes >= H.store_lookahead) position + num_bytes - H.store_lookahead + 1 else position;
    const random_heuristics_window_size: usize = if (params.quality < 9) 64 else 512;
    var apply_random_heuristics = position + random_heuristics_window_size;
    const min_score = hash.score_base + 100;
    const max_distance_limit: usize = params.dist.max_distance;
    h.prepareDistanceCache(dist_cache);
    while (position + H.hash_type_length < pos_end) {
        // The lazy search looks at the next position right after this one,
        // so its bucket loads while this one is searched.
        h.prefetch(ringbuffer, ringbuffer_mask, position + 1);
        var max_length = pos_end - position;
        var max_distance = @min(position, max_backward_limit);
        var dictionary_start = @min(position, max_backward_limit);
        var sr: hash.SearchResult = .{ .score = min_score };
        h.findLongestMatch(.{
            .data = ringbuffer,
            .ring_buffer_mask = ringbuffer_mask,
            .distance_cache = dist_cache,
            .cur_ix = position,
            .max_length = max_length,
            .max_backward = max_distance,
            .dictionary_distance = dictionary_start,
            .max_distance = max_distance_limit,
        }, &sr);
        if (sr.score > min_score) {
            var delayed_backward_references_in_row: u32 = 0;
            max_length -= 1;
            while (true) : (max_length -= 1) {
                const cost_diff_lazy = 175;
                var sr2: hash.SearchResult = .{
                    .len = if (params.quality < 5) @min(sr.len - 1, max_length) else 0,
                    .score = min_score,
                };
                max_distance = @min(position + 1, max_backward_limit);
                dictionary_start = @min(position + 1, max_backward_limit);
                h.findLongestMatch(.{
                    .data = ringbuffer,
                    .ring_buffer_mask = ringbuffer_mask,
                    .distance_cache = dist_cache,
                    .cur_ix = position + 1,
                    .max_length = max_length,
                    .max_backward = max_distance,
                    .dictionary_distance = dictionary_start,
                    .max_distance = max_distance_limit,
                }, &sr2);
                if (sr2.score >= sr.score + cost_diff_lazy) {
                    position += 1;
                    insert_length += 1;
                    sr = sr2;
                    delayed_backward_references_in_row += 1;
                    if (delayed_backward_references_in_row < 4 and position + H.hash_type_length < pos_end) continue;
                }
                break;
            }
            apply_random_heuristics = position + 2 * sr.len + random_heuristics_window_size;
            dictionary_start = @min(position, max_backward_limit);
            {
                const distance_code = computeDistanceCode(sr.distance, dictionary_start, dist_cache);
                if (sr.distance <= dictionary_start and distance_code > 0) {
                    dist_cache[3] = dist_cache[2];
                    dist_cache[2] = dist_cache[1];
                    dist_cache[1] = dist_cache[0];
                    dist_cache[0] = @truncate(@as(isize, @bitCast(sr.distance)));
                    h.prepareDistanceCache(dist_cache);
                }
                st.commands[n] = Command.init(&params.dist, insert_length, sr.len, sr.len_code_delta, distance_code);
                n += 1;
            }
            st.num_literals.* += insert_length;
            insert_length = 0;
            {
                var range_start = position + 2;
                const range_end = @min(position + sr.len, store_end);
                if (sr.distance < (sr.len >> 2)) {
                    range_start = @min(range_end, @max(range_start, position + sr.len - (sr.distance << 2)));
                }
                h.storeRange(ringbuffer, ringbuffer_mask, range_start, range_end);
            }
            position += sr.len;
        } else {
            insert_length += 1;
            position += 1;
            if (position > apply_random_heuristics) {
                if (position > apply_random_heuristics + 4 * random_heuristics_window_size) {
                    const margin: usize = @max(H.store_lookahead - 1, 4);
                    const pos_jump = @min(position + 16, pos_end - margin);
                    while (position < pos_jump) : (position += 4) {
                        h.store(ringbuffer, ringbuffer_mask, position);
                        insert_length += 4;
                    }
                } else {
                    const margin: usize = @max(H.store_lookahead - 1, 2);
                    const pos_jump = @min(position + 8, pos_end - margin);
                    while (position < pos_jump) : (position += 2) {
                        h.store(ringbuffer, ringbuffer_mask, position);
                        insert_length += 2;
                    }
                }
            }
        }
    }
    insert_length += pos_end - position;
    st.last_insert_len.* = insert_length;
    st.num_commands.* += n;
}
