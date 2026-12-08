//! The long distance match finder (Zstandard 1.5.7, `zstd_ldm.c`). A
//! rolling gear hash picks split points about every `2^hash_rate_log`
//! bytes, each split point indexes the `min_match_length` bytes before it
//! in a bucketed table, and the matches it finds there reach back across
//! the whole window. The block's own match finder then fills the gaps
//! between those matches, or, from btopt up, weighs them as candidates.

const std = @import("std");
const params = @import("params.zig");
const match = @import("match.zig");
const sequences = @import("sequences.zig");
const fast = @import("fast.zig");
const dfast = @import("dfast.zig");
const opt = @import("opt.zig");

const CParams = params.CParams;
const MatchState = match.MatchState;
const SeqStore = sequences.SeqStore;
const RawSeq = match.RawSeq;
const RawSeqStore = match.RawSeqStore;

const bucket_size_log_default = 4;
const min_match_length_default = 64;
const bucket_size_log_max = 8;
const hashlog_min = 6;
const hashlog_max = 30;
const batch_size = 64;
const max_chunk_size = 1 << 20;
pub const default_window_log = 27;

pub const Params = struct {
    hash_log: u32 = 0,
    bucket_size_log: u32 = 0,
    min_match_length: u32 = 0,
    hash_rate_log: u32 = 0,
    window_log: u32 = 0,

    /// `ZSTD_ldm_adjustParameters`: fills the parameters left at 0 from
    /// the compression parameters.
    pub fn adjust(p: *Params, cp: CParams) void {
        p.window_log = cp.window_log;
        const strat: u32 = @backingInt(cp.strategy);
        if (p.hash_rate_log == 0) {
            if (p.hash_log > 0) {
                if (p.window_log > p.hash_log) p.hash_rate_log = p.window_log - p.hash_log;
            } else {
                p.hash_rate_log = 7 - strat / 3;
            }
        }
        if (p.hash_log == 0) p.hash_log = std.math.clamp(p.window_log -| p.hash_rate_log, hashlog_min, hashlog_max);
        if (p.min_match_length == 0) {
            p.min_match_length = min_match_length_default;
            if (cp.strategy.atLeast(.btultra)) p.min_match_length /= 2;
        }
        if (p.bucket_size_log == 0) p.bucket_size_log = std.math.clamp(strat, bucket_size_log_default, bucket_size_log_max);
        p.bucket_size_log = @min(p.bucket_size_log, p.hash_log);
    }

    pub fn maxNbSeq(p: Params, max_chunk: usize) usize {
        return max_chunk / p.min_match_length;
    }
};

const Entry = struct { offset: u32 = 0, checksum: u32 = 0 };

const RollingHash = struct {
    rolling: u64,
    stop_mask: u64,

    fn init(p: *const Params) RollingHash {
        const max_bits_in_mask = @min(p.min_match_length, 64);
        const rate = p.hash_rate_log;
        var mask: u64 = (@as(u64, 1) << @intCast(rate)) - 1;
        // The split bits are the highest that still depend only on the
        // last `min_match_length` bytes.
        if (rate > 0 and rate <= max_bits_in_mask) mask <<= @intCast(max_bits_in_mask - rate);
        return .{ .rolling = ~@as(u32, 0), .stop_mask = mask };
    }

    /// Feeds `data` and records the positions just past each split point
    /// in `splits`, stopping after a full batch. Returns the bytes fed.
    fn feed(h: *RollingHash, data: []const u8, splits: *[batch_size]usize, num_splits: *usize) usize {
        var hash = h.rolling;
        const mask = h.stop_mask;
        var n: usize = 0;
        while (n < data.len) {
            hash = (hash << 1) +% gear_tab[data[n]];
            n += 1;
            if (hash & mask == 0) {
                splits[num_splits.*] = n;
                num_splits.* += 1;
                if (num_splits.* == batch_size) break;
            }
        }
        h.rolling = hash;
        return n;
    }
};

/// The window of the long distance match finder, which moves apart from
/// the block's window.
const Window = struct {
    base: [*]const u8,
    dict_limit: u32,
    low_limit: u32,

    fn enforceMaxDist(w: *Window, block_end_idx: u32, max_dist: u32) void {
        if (block_end_idx > max_dist) {
            const new_low = block_end_idx - max_dist;
            if (w.low_limit < new_low) w.low_limit = new_low;
            if (w.dict_limit < w.low_limit) w.dict_limit = w.low_limit;
        }
    }
};

pub const State = struct {
    p: Params,
    window: Window,
    hash_table: []Entry,
    bucket_offsets: []u8,
    seq_buf: []RawSeq,
    splits: [batch_size]usize = undefined,

    pub fn init(gpa: std.mem.Allocator, p: Params, src: []const u8, block_size_max: usize) !State {
        const hash_table = try gpa.alloc(Entry, @as(usize, 1) << @intCast(p.hash_log));
        errdefer gpa.free(hash_table);
        @memset(hash_table, .{});
        const bucket_offsets = try gpa.alloc(u8, @as(usize, 1) << @intCast(p.hash_log - p.bucket_size_log));
        errdefer gpa.free(bucket_offsets);
        @memset(bucket_offsets, 0);
        const seq_buf = try gpa.alloc(RawSeq, p.maxNbSeq(block_size_max));
        return .{
            .p = p,
            .window = .{ .base = src.ptr - match.window_start_index, .dict_limit = match.window_start_index, .low_limit = match.window_start_index },
            .hash_table = hash_table,
            .bucket_offsets = bucket_offsets,
            .seq_buf = seq_buf,
        };
    }

    pub fn deinit(s: *State, gpa: std.mem.Allocator) void {
        gpa.free(s.hash_table);
        gpa.free(s.bucket_offsets);
        gpa.free(s.seq_buf);
    }

    fn bucket(s: *State, hash: usize) []Entry {
        const size = @as(usize, 1) << @intCast(s.p.bucket_size_log);
        return s.hash_table[hash << @intCast(s.p.bucket_size_log) ..][0..size];
    }

    fn insertEntry(s: *State, hash: usize, entry: Entry) void {
        const offset = s.bucket_offsets[hash];
        s.bucket(hash)[offset] = entry;
        s.bucket_offsets[hash] = @intCast((@as(u32, offset) + 1) & ((@as(u32, 1) << @intCast(s.p.bucket_size_log)) - 1));
    }

    fn idx(s: *const State, p: [*]const u8) u32 {
        return @intCast(@intFromPtr(p) - @intFromPtr(s.window.base));
    }

    fn correctOverflowIfNeeded(s: *State, chunk_start: [*]const u8, chunk_end: [*]const u8) void {
        if (s.idx(chunk_end) <= match.current_max) return;
        const max_dist: u32 = @as(u32, 1) << @intCast(s.p.window_log);
        const curr = s.idx(chunk_start);
        const new_current = match.window_start_index + max_dist;
        const correction = curr - new_current;
        s.window.base += correction;
        const w = &s.window;
        w.low_limit = if (w.low_limit < correction + match.window_start_index) match.window_start_index else w.low_limit - correction;
        w.dict_limit = if (w.dict_limit < correction + match.window_start_index) match.window_start_index else w.dict_limit - correction;
        for (s.hash_table) |*e| e.offset = if (e.offset < correction) 0 else e.offset - correction;
    }

    /// `ZSTD_ldm_generateSequences`: the long matches of `src`, in
    /// chunks of at most 1 MiB, into `rs`, which starts empty.
    pub fn generateSequences(s: *State, rs: *RawSeqStore, src: []const u8) error{DstSizeTooSmall}!void {
        const max_dist: u32 = @as(u32, 1) << @intCast(s.p.window_log);
        const nb_chunks = (src.len + max_chunk_size - 1) / max_chunk_size;
        var leftover: usize = 0;
        var chunk: usize = 0;
        while (chunk < nb_chunks and rs.size < rs.seq.len) : (chunk += 1) {
            const chunk_start = src.ptr + chunk * max_chunk_size;
            const chunk_size = @min(max_chunk_size, src.len - chunk * max_chunk_size);
            const prev_size = rs.size;
            s.correctOverflowIfNeeded(chunk_start, chunk_start + chunk_size);
            s.window.enforceMaxDist(s.idx(chunk_start + chunk_size), max_dist);
            const new_leftover = try s.generateSequencesInternal(rs, chunk_start[0..chunk_size]);
            if (prev_size < rs.size) {
                rs.seq[prev_size].lit_length += @intCast(leftover);
                leftover = new_leftover;
            } else {
                leftover += chunk_size;
            }
        }
    }

    fn generateSequencesInternal(s: *State, rs: *RawSeqStore, src: []const u8) error{DstSizeTooSmall}!usize {
        const min_match_length = s.p.min_match_length;
        const h_bits: u5 = @intCast(s.p.hash_log - s.p.bucket_size_log);
        const lowest_index = s.window.dict_limit;
        const base = s.window.base;
        const istart = s.idx(src.ptr);
        const iend: usize = istart + src.len;
        if (src.len < min_match_length) return src.len;
        const ilimit: usize = iend - match.hash_read_size;
        var anchor: usize = istart;
        var ip: usize = istart;

        // The reference library primes the rolling hash with the first
        // `min_match_length` bytes into a local it then drops, so the hash
        // starts from its initial value and the input skips those bytes.
        var hash_state = RollingHash.init(&s.p);
        ip += min_match_length;

        const Candidate = struct { split: usize, hash: u32, checksum: u32 };
        var candidates: [batch_size]Candidate = undefined;
        while (ip < ilimit) {
            var num_splits: usize = 0;
            const hashed = hash_state.feed(base[ip..ilimit], &s.splits, &num_splits);
            for (0..num_splits) |n| {
                const split = ip + s.splits[n] - min_match_length;
                const xxhash = std.hash.XxHash64.hash(0, base[split..][0..min_match_length]);
                candidates[n] = .{
                    .split = split,
                    .hash = @intCast(xxhash & ((@as(u64, 1) << h_bits) - 1)),
                    .checksum = @intCast(xxhash >> 32),
                };
            }
            for (candidates[0..num_splits]) |cand| {
                const new_entry: Entry = .{ .offset = @intCast(cand.split), .checksum = cand.checksum };
                if (cand.split < anchor) {
                    s.insertEntry(cand.hash, new_entry);
                    continue;
                }
                var best: ?Entry = null;
                var best_length: usize = 0;
                var forward_length: usize = 0;
                var backward_length: usize = 0;
                for (s.bucket(cand.hash)) |cur| {
                    if (cur.checksum != cand.checksum or cur.offset <= lowest_index) continue;
                    const cur_forward = match.count(base, cand.split, cur.offset, iend);
                    if (cur_forward < min_match_length) continue;
                    var cur_backward: usize = 0;
                    while (cand.split - cur_backward > anchor and cur.offset - cur_backward > lowest_index and
                        base[cand.split - cur_backward - 1] == base[cur.offset - cur_backward - 1]) cur_backward += 1;
                    const total = cur_forward + cur_backward;
                    if (total > best_length) {
                        best_length = total;
                        forward_length = cur_forward;
                        backward_length = cur_backward;
                        best = cur;
                    }
                }
                const best_entry = best orelse {
                    s.insertEntry(cand.hash, new_entry);
                    continue;
                };
                if (rs.size == rs.seq.len) return error.DstSizeTooSmall;
                rs.seq[rs.size] = .{
                    .lit_length = @intCast(cand.split - backward_length - anchor),
                    .match_length = @intCast(forward_length + backward_length),
                    .offset = @as(u32, @intCast(cand.split)) - best_entry.offset,
                };
                rs.size += 1;
                s.insertEntry(cand.hash, new_entry);
                anchor = cand.split + forward_length;
                // A match that runs past the hashed bytes is a repeating
                // pattern: hashing resumes after it.
                if (anchor > ip + hashed) {
                    ip = anchor - hashed;
                    break;
                }
            }
            ip += hashed;
        }
        return iend - anchor;
    }
};

/// `ZSTD_ldm_skipSequences`.
fn skipSequences(rs: *RawSeqStore, src_size_in: usize, min_match: u32) void {
    var src_size = src_size_in;
    while (src_size > 0 and rs.pos < rs.size) {
        const seq = &rs.seq[rs.pos];
        if (src_size <= seq.lit_length) {
            seq.lit_length -= @intCast(src_size);
            return;
        }
        src_size -= seq.lit_length;
        seq.lit_length = 0;
        if (src_size < seq.match_length) {
            seq.match_length -= @intCast(src_size);
            if (seq.match_length < min_match) {
                if (rs.pos + 1 < rs.size) rs.seq[rs.pos + 1].lit_length += seq.match_length;
                rs.pos += 1;
            }
            return;
        }
        src_size -= seq.match_length;
        seq.match_length = 0;
        rs.pos += 1;
    }
}

fn maybeSplitSequence(rs: *RawSeqStore, remaining: u32, min_match: u32) RawSeq {
    var sequence = rs.seq[rs.pos];
    if (remaining >= sequence.lit_length + sequence.match_length) {
        rs.pos += 1;
        return sequence;
    }
    if (remaining <= sequence.lit_length) {
        sequence.offset = 0;
    } else if (remaining < sequence.lit_length + sequence.match_length) {
        sequence.match_length = remaining - sequence.lit_length;
        if (sequence.match_length < min_match) sequence.offset = 0;
    }
    skipSequences(rs, remaining, min_match);
    return sequence;
}

fn limitTableUpdate(ms: *MatchState, anchor: u32) void {
    if (anchor > ms.next_to_update + 1024) ms.next_to_update = anchor - @min(512, anchor - ms.next_to_update - 1024);
}

fn fillFastTables(ms: *MatchState, end_idx: usize) void {
    switch (ms.cp.strategy) {
        .fast => fast.fillHashTable(ms, end_idx),
        .dfast => dfast.fillDoubleHashTable(ms, end_idx),
        else => {},
    }
}

pub const BlockCompressor = *const fn (ms: *MatchState, ss: *SeqStore, rep: *[3]u32, istart: usize, src_size: usize) usize;

/// `ZSTD_ldm_blockCompress`: compresses the block at `istart` with the
/// long matches of `rs` and the block's own match finder. Returns the
/// number of literals left after the last sequence.
pub fn blockCompress(rs: *RawSeqStore, ms: *MatchState, ss: *SeqStore, rep: *[3]u32, compressor: BlockCompressor, istart: usize, src_size: usize) usize {
    const min_match = ms.cp.min_match;
    if (ms.cp.strategy.atLeast(.btopt)) {
        ms.ldm_seq_store = rs;
        defer ms.ldm_seq_store = null;
        const last_ll = compressor(ms, ss, rep, istart, src_size);
        opt.skipRawSeqStoreBytes(rs, src_size);
        return last_ll;
    }
    const iend = istart + src_size;
    var ip = istart;
    while (rs.pos < rs.size and ip < iend) {
        const sequence = maybeSplitSequence(rs, @intCast(iend - ip), min_match);
        if (sequence.offset == 0) break;
        limitTableUpdate(ms, @intCast(ip));
        fillFastTables(ms, ip);
        const new_lit_length = compressor(ms, ss, rep, ip, sequence.lit_length);
        ip += sequence.lit_length;
        rep[2] = rep[1];
        rep[1] = rep[0];
        rep[0] = sequence.offset;
        ss.storeSeq(ms.base[ip - new_lit_length .. ip], sequences.offsetToOffBase(sequence.offset), sequence.match_length);
        ip += sequence.match_length;
    }
    limitTableUpdate(ms, @intCast(ip));
    fillFastTables(ms, ip);
    return compressor(ms, ss, rep, ip, iend - ip);
}

const gear_tab = [256]u64{
    0xf5b8f72c5f77775c, 0x84935f266b7ac412, 0xb647ada9ca730ccc, 0xb065bb4b114fb1de,
    0x34584e7e8c3a9fd0, 0x4e97e17c6ae26b05, 0x3a03d743bc99a604, 0xcecd042422c4044f,
    0x76de76c58524259e, 0x9c8528f65badeaca, 0x86563706e2097529, 0x2902475fa375d889,
    0xafb32a9739a5ebe6, 0xce2714da3883e639, 0x021eaf821722e69e, 0x00037b628620b628,
    0x049a8d455d88caf5, 0x8556d711e6958140, 0x04f7ae74fc605c1f, 0x829f0c3468bd3a20,
    0x4ffdc885c625179e, 0x8473de048a3daf1b, 0x51008822b05646b2, 0x69d75d12b2d1cc5f,
    0x8c9d4a19159154bc, 0xc3cc10f4abbd4003, 0xd06ddc1cecb97391, 0xbe48e6e7ed80302e,
    0x3481db31cee03547, 0xacc3f67cdaa1d210, 0x65cb771d8c7f96cc, 0x8eb27177055723dd,
    0xc789950d44cd94be, 0x934feadc3700b12b, 0x5e485f11edbdf182, 0x1e2e2a46fd64767a,
    0x2969ca71d82efa7c, 0x9d46e9935ebbba2e, 0xe056b67e05e6822b, 0x94d73f55739d03a0,
    0xcd7010bdb69b5a03, 0x455ef9fcd79b82f4, 0x869cb54a8749c161, 0x38d1a4fa6185d225,
    0xb475166f94bbe9bb, 0xa4143548720959f1, 0x7aed4780ba6b26ba, 0xd0ce264439e02312,
    0x84366d746078d508, 0xa8ce973c72ed17be, 0x21c323a29a430b01, 0x9962d617e3af80ee,
    0xab0ce91d9c8cf75b, 0x530e8ee6d19a4dbc, 0x2ef68c0cf53f5d72, 0xc03a681640a85506,
    0x496e4e9f9c310967, 0x78580472b59b14a0, 0x273824c23b388577, 0x66bf923ad45cb553,
    0x47ae1a5a2492ba86, 0x35e304569e229659, 0x4765182a46870b6f, 0x6cbab625e9099412,
    0xddac9a2e598522c1, 0x7172086e666624f2, 0xdf5003ca503b7837, 0x88c0c1db78563d09,
    0x58d51865acfc289d, 0x177671aec65224f1, 0xfb79d8a241e967d7, 0x2be1e101cad9a49a,
    0x6625682f6e29186b, 0x399553457ac06e50, 0x035dffb4c23abb74, 0x429db2591f54aade,
    0xc52802a8037d1009, 0x6acb27381f0b25f3, 0xf45e2551ee4f823b, 0x8b0ea2d99580c2f7,
    0x3bed519cbcb4e1e1, 0x0ff452823dbb010a, 0x9d42ed614f3dd267, 0x5b9313c06257c57b,
    0xa114b8008b5e1442, 0xc1fe311c11c13d4b, 0x66e8763ea34c5568, 0x8b982af1c262f05d,
    0xee8876faaa75fbb7, 0x8a62a4d0d172bb2a, 0xc13d94a3b7449a97, 0x6dbbba9dc15d037c,
    0xc786101f1d92e0f1, 0xd78681a907a0b79b, 0xf61aaf2962c9abb9, 0x2cfd16fcd3cb7ad9,
    0x868c5b6744624d21, 0x25e650899c74ddd7, 0xba042af4a7c37463, 0x4eb1a539465a3eca,
    0xbe09dbf03b05d5ca, 0x774e5a362b5472ba, 0x47a1221229d183cd, 0x504b0ca18ef5a2df,
    0xdffbdfbde2456eb9, 0x46cd2b2fbee34634, 0xf2aef8fe819d98c3, 0x357f5276d4599d61,
    0x24a5483879c453e3, 0x088026889192b4b9, 0x28da96671782dbec, 0x4ef37c40588e9aaa,
    0x8837b90651bc9fb3, 0xc164f741d3f0e5d6, 0xbc135a0a704b70ba, 0x069cd868f7622ada,
    0xbc37ba89e0b9c0ab, 0x47c14a01323552f6, 0x4f00794bacee98bb, 0x7107de7d637a69d5,
    0x88af793bb6f2255e, 0xf3c6466b8799b598, 0xc288c616aa7f3b59, 0x81ca63cf42fca3fd,
    0x88d85ace36a2674b, 0x0d056bd3792389e7, 0xe55c396c4e9dd32d, 0xbefb504571e6c0a6,
    0x96ab32115e91e8cc, 0xbf8acb18de8f38d1, 0x66dae58801672606, 0x833b6017872317fb,
    0xb87c16f2d1c92864, 0xdb766a74e58b669c, 0x89659f85c61417be, 0xc8daad856011ea0c,
    0x76a4b565b6fe7eae, 0xa469d085f6237312, 0xaaf0365683a3e96c, 0x4dbb746f8424f7b8,
    0x0638755af4e4acc1, 0x3d7807f5bde64486, 0x17be6d8f5bbb7639, 0x0903f0cd44dc35dc,
    0x67b672eafdf1196c, 0xa676ff93ed4c82f1, 0x521d1004c5053d9d, 0x37ba9ad09ccc9202,
    0x84e54d297aacfb51, 0x0a0b4b776a143445, 0x0820d471e20b348e, 0x1874383cb83d46dc,
    0x97edeec7a1efe11c, 0xb330e50b1bdc42aa, 0x1dd91955ce70e032, 0xa514cdb88f2939d5,
    0x2791233fd90db9d3, 0x7b670a4cc50f7a9b, 0x77c07d2a05c6dfa5, 0xe3778b6646d0a6fa,
    0xb39c8eda47b56749, 0x933ed448addbef28, 0xaf846af6ab7d0bf4, 0x0e5af208eb666e49,
    0x5e6622f73534cd6a, 0x297daeca42ef5b6e, 0x862daef3d35539a6, 0xe68722498f8e1ea9,
    0x981c53093dc0d572, 0xfa09b0bfbf86fbf5, 0x30b1e96166219f15, 0x70e7d466bdc4fb83,
    0x5a66736e35f2a8e9, 0xcddb59d2b7c1baef, 0xd6c7d247d26d8996, 0xea4e39eac8de1ba3,
    0x539c8bb19fa3aff2, 0x09f90e4c5fd508d8, 0xa34e5956fbaf3385, 0x2e2f8e151d3ef375,
    0x173691e9b83faec1, 0xb85a8d56bf016379, 0x8382381267408ae3, 0xb90f901bbdc0096d,
    0x7c6ad32933bcec65, 0x76bb5e2f2c8ad595, 0x390f851a6cf46d28, 0xc3e6064da1c2da72,
    0xc52a0c101cfa5389, 0xd78eaf84a3fbc530, 0x3781b9e2288b997e, 0x73c2f6dea83d05c4,
    0x04228e364c5b5ed7, 0x9d7a3edf0da43911, 0x8edcfeda24686756, 0x5e7667a7b7a9b3a1,
    0x4c4f389fa143791d, 0xb08bc1023da7cddc, 0x7ab4be3ae529b1cc, 0x754e6132dbe74ff9,
    0x71635442a839df45, 0x2f6fb1643fbe52de, 0x961e0a42cf7a8177, 0xf3b45d83d89ef2ea,
    0xee3de4cf4a6e3e9b, 0xcd6848542c3295e7, 0xe4cee1664c78662f, 0x9947548b474c68c4,
    0x25d73777a5ed8b0b, 0x00c915b1d636b7fc, 0x21c2ba75d9b0d2da, 0x5f6b5dcf608a64a1,
    0xdcf333255ff9570c, 0x633b922418ced4ee, 0xc136dde0b004b34a, 0x58cc83b05d4b2f5a,
    0x5eb424dda28e42d2, 0x62df47369739cd98, 0xb4e0b42485e4ce17, 0x16e1f0c1f9a8d1e7,
    0x8ec3916707560ebf, 0x62ba6e2df2cc9db3, 0xcbf9f4ff77d83a16, 0x78d9d7d07d2bbcc4,
    0xef554ce1e02c41f4, 0x8d7581127eccf94d, 0xa9b53336cb3c8a05, 0x38c42c0bf45c4f91,
    0x640893cdf4488863, 0x80ec34bc575ea568, 0x39f324f5b48eaa40, 0xe9d9ed1f8eff527f,
    0x9224fc058cc5a214, 0xbaba00b04cfe7741, 0x309a9f120fcf52af, 0xa558f3ec65626212,
    0x424bec8b7adabe2f, 0x41622513a6aea433, 0xb88da2d5324ca798, 0xd287733b245528a4,
    0x9a44697e6d68aec3, 0x7b1093be2f49bb28, 0x50bbec632e3d8aad, 0x6cd90723e1ea8283,
    0x897b9e7431b02bf3, 0x219efdcb338a7047, 0x3b0311f0a27c0656, 0xdb17bf91c0db96e7,
    0x8cd4fd6b4e85a5b2, 0xfab071054ba6409d, 0x40d6fe831fa9dfd9, 0xaf358debad7d791e,
    0xeb8d0e25a65e3e58, 0xbbcbd3df14e08580, 0x0cf751f27ecdab2b, 0x2b4da14f2613d8f4,
};
