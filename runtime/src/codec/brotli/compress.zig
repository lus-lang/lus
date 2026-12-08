//! One-shot Brotli compression at every quality and window size (brotli
//! 1.1.0, `BrotliEncoderCompress` in generic mode, enc/encode.c). The
//! output is identical, byte for byte, to the reference encoder.

const std = @import("std");
const common = @import("common.zig");
const bit_stream = @import("bit_stream.zig");
const fragment = @import("fragment.zig");
const two_pass = @import("two_pass.zig");
const hash = @import("hash.zig");
const backward_references = @import("backward_references.zig");
const cost = @import("cost.zig");
const metablock = @import("metablock.zig");
const zopfli = @import("zopfli.zig");
const block_split = @import("block_split.zig");

const Allocator = std.mem.Allocator;
const BitWriter = common.BitWriter;
const Params = common.Params;
const Command = common.Command;

pub const Error = error{OutOfMemory};

pub const Options = struct {
    /// From 0, the fastest, to 11, the densest.
    quality: u4 = 11,
    /// The base 2 logarithm of the window size, from 10 to 24, or up to 30
    /// for a large window stream that only decoders with the large window
    /// option read.
    lgwin: u5 = 22,
};

/// The largest output of `compressAlloc` for an input of `input_size`
/// bytes.
pub fn maxCompressedSize(input_size: usize) usize {
    const num_large_blocks = input_size >> 14;
    const overhead = 2 + (4 * num_large_blocks) + 3 + 1;
    if (input_size == 0) return 2;
    return input_size + overhead;
}

fn makeUncompressedStream(input: []const u8, output: []u8) usize {
    var size = input.len;
    var result: usize = 0;
    var offset: usize = 0;
    if (input.len == 0) {
        output[0] = 6;
        return 1;
    }
    output[result] = 0x21;
    output[result + 1] = 0x03;
    result += 2;
    while (size > 0) {
        var nibbles: u32 = 0;
        const chunk_size: u32 = if (size > (1 << 24)) 1 << 24 else @intCast(size);
        if (chunk_size > (1 << 16)) nibbles = if (chunk_size > (1 << 20)) 2 else 1;
        const bits: u32 = (nibbles << 1) | ((chunk_size - 1) << 3) | (@as(u32, 1) << @intCast(19 + 4 * nibbles));
        output[result] = @truncate(bits);
        output[result + 1] = @truncate(bits >> 8);
        output[result + 2] = @truncate(bits >> 16);
        result += 3;
        if (nibbles == 2) {
            output[result] = @truncate(bits >> 24);
            result += 1;
        }
        @memcpy(output[result..][0..chunk_size], input[offset..][0..chunk_size]);
        result += chunk_size;
        offset += chunk_size;
        size -= chunk_size;
    }
    output[result] = 3;
    return result + 1;
}

fn sanitizeParams(p: *Params) void {
    p.quality = @min(11, @max(0, p.quality));
    if (p.quality <= 2) p.large_window = false;
    if (p.lgwin < common.min_window_bits) {
        p.lgwin = common.min_window_bits;
    } else {
        const max_lgwin: i32 = if (p.large_window) common.large_max_window_bits else common.max_window_bits;
        if (p.lgwin > max_lgwin) p.lgwin = max_lgwin;
    }
}

fn computeLgBlock(p: *const Params) i32 {
    var lgblock = p.lgblock;
    if (p.quality == 0 or p.quality == 1) {
        lgblock = p.lgwin;
    } else if (p.quality < 4) {
        lgblock = 14;
    } else if (lgblock == 0) {
        lgblock = 16;
        if (p.quality >= 9 and p.lgwin > lgblock) lgblock = @min(18, p.lgwin);
    } else {
        lgblock = @min(common.max_input_block_bits, @max(common.min_input_block_bits, lgblock));
    }
    return lgblock;
}

pub fn computeRbBits(p: *const Params) i32 {
    return 1 + @max(p.lgwin, p.lgblock);
}

pub fn maxMetablockSize(p: *const Params) usize {
    const bits = @min(computeRbBits(p), common.max_input_block_bits);
    return @as(usize, 1) << @intCast(bits);
}

fn chooseDistanceParams(p: *Params) void {
    var distance_postfix_bits: u32 = 0;
    var num_direct_distance_codes: u32 = 0;
    if (p.quality >= 4) {
        if (p.mode == .font) {
            distance_postfix_bits = 1;
            num_direct_distance_codes = 12;
        } else {
            distance_postfix_bits = p.dist.distance_postfix_bits;
            num_direct_distance_codes = p.dist.num_direct_distance_codes;
        }
        const ndirect_msb = (num_direct_distance_codes >> @intCast(distance_postfix_bits)) & 0x0F;
        if (distance_postfix_bits > common.max_npostfix or num_direct_distance_codes > common.max_ndirect or
            (ndirect_msb << @intCast(distance_postfix_bits)) != num_direct_distance_codes)
        {
            distance_postfix_bits = 0;
            num_direct_distance_codes = 0;
        }
    }
    p.dist = common.DistanceParams.init(distance_postfix_bits, num_direct_distance_codes, p.large_window);
}

fn encodeWindowBits(lgwin: i32, large_window: bool, last_bytes: *u16, last_bytes_bits: *u8) void {
    if (large_window) {
        last_bytes.* = @intCast(((lgwin & 0x3F) << 8) | 0x11);
        last_bytes_bits.* = 14;
    } else if (lgwin == 16) {
        last_bytes.* = 0;
        last_bytes_bits.* = 1;
    } else if (lgwin == 17) {
        last_bytes.* = 1;
        last_bytes_bits.* = 7;
    } else if (lgwin > 17) {
        last_bytes.* = @intCast(((lgwin - 17) << 1) | 0x01);
        last_bytes_bits.* = 4;
    } else {
        last_bytes.* = @intCast(((lgwin - 8) << 4) | 0x01);
        last_bytes_bits.* = 7;
    }
}

fn hashTableSize(max_table_size: usize, input_size: usize) usize {
    var htsize: usize = 256;
    while (htsize < max_table_size and htsize < input_size) htsize <<= 1;
    return htsize;
}

/// Compresses the fragments of the qualities 0 and 1, which the reference
/// encodes straight from the input without a ring buffer.
fn compressFast(gpa: Allocator, src: []const u8, p: *const Params, last_bytes_in: u16, last_bytes_bits_in: u8, out: *std.ArrayList(u8)) Error!void {
    var last_bytes = last_bytes_in;
    var last_bytes_bits = last_bytes_bits_in;
    const block_size_limit = @as(usize, 1) << @intCast(p.lgwin);
    const max_table_size: usize = if (p.quality == 0) 1 << 15 else 1 << 17;
    const table = try gpa.alloc(i32, max_table_size << 1);
    defer gpa.free(table);
    var one_pass: *fragment.Arena = undefined;
    var two: *two_pass.Arena = undefined;
    var command_buf: []u32 = &.{};
    var literal_buf: []u8 = &.{};
    defer gpa.free(command_buf);
    defer gpa.free(literal_buf);
    if (p.quality == 0) {
        one_pass = try gpa.create(fragment.Arena);
        one_pass.* = .{};
        one_pass.initCommandPrefixCodes();
    } else {
        two = try gpa.create(two_pass.Arena);
        two.* = .{};
        const buf_size = @min(two_pass.block_size_limit, @min(src.len, block_size_limit));
        command_buf = try gpa.alloc(u32, buf_size);
        literal_buf = try gpa.alloc(u8, buf_size);
    }
    defer if (p.quality == 0) gpa.destroy(one_pass) else gpa.destroy(two);
    var storage: std.ArrayList(u8) = .empty;
    defer storage.deinit(gpa);
    var next_in: usize = 0;
    while (true) {
        const available_in = src.len - next_in;
        const block_size = @min(block_size_limit, available_in);
        const is_last = available_in == block_size;
        const max_out_size = 2 * block_size + 503;
        try storage.resize(gpa, max_out_size + 8);
        var w: BitWriter = .{ .buf = storage.items, .pos = last_bytes_bits };
        storage.items[0] = @truncate(last_bytes);
        storage.items[1] = @truncate(last_bytes >> 8);
        var htsize = hashTableSize(max_table_size, block_size);
        if (p.quality == 0 and (htsize & 0xAAAAA) == 0) htsize <<= 1;
        const t = table[0..htsize];
        @memset(t, 0);
        const block = src[next_in..][0..block_size];
        if (p.quality == 0) {
            fragment.compressFragmentFast(one_pass, block, is_last, t, &w);
        } else {
            two_pass.compressFragmentTwoPass(two, block, is_last, command_buf, literal_buf, t, &w);
        }
        next_in += block_size;
        try out.appendSlice(gpa, storage.items[0 .. w.pos >> 3]);
        last_bytes = storage.items[w.pos >> 3];
        last_bytes_bits = @intCast(w.pos & 7);
        if (is_last) break;
    }
}

/// Compresses `src` into a new allocation.
pub fn compressAlloc(gpa: Allocator, src: []const u8, opts: Options) Error![]u8 {
    if (src.len == 0) {
        const r = try gpa.alloc(u8, 1);
        r[0] = 6;
        return r;
    }
    var p: Params = .{
        .quality = opts.quality,
        .lgwin = opts.lgwin,
        .size_hint = @as(u32, @truncate(src.len)),
        .large_window = opts.lgwin > common.max_window_bits,
    };
    sanitizeParams(&p);
    p.lgblock = computeLgBlock(&p);
    chooseDistanceParams(&p);
    var last_bytes: u16 = 0;
    var last_bytes_bits: u8 = 0;
    {
        var lgwin = p.lgwin;
        if (p.quality == 0 or p.quality == 1) lgwin = @max(lgwin, 18);
        encodeWindowBits(lgwin, p.large_window, &last_bytes, &last_bytes_bits);
    }
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    const max_out_size = maxCompressedSize(src.len);
    try out.ensureTotalCapacity(gpa, max_out_size);
    if (p.quality == 0 or p.quality == 1) {
        try compressFast(gpa, src, &p, last_bytes, last_bytes_bits, &out);
    } else {
        var e: Encoder = try .init(gpa, &p, last_bytes, last_bytes_bits);
        defer e.deinit();
        try e.compress(src, &out);
    }
    if (out.items.len > max_out_size) {
        out.clearRetainingCapacity();
        try out.resize(gpa, max_out_size);
        out.items.len = makeUncompressedStream(src, out.items);
    }
    return out.toOwnedSlice(gpa);
}

fn wrapPosition(position: u64) u32 {
    var result: u32 = @truncate(position);
    const gb = position >> 30;
    if (gb > 2) {
        result = (result & ((1 << 30) - 1)) | (@as(u32, @intCast((gb - 1) & 1)) + 1) << 30;
    }
    return result;
}

/// The window of the input that the encoder searches, with a copy of its
/// first `tail_size` bytes after its end so a match can run past the end
/// (enc/ringbuffer.h).
const RingBuffer = struct {
    const slack = 7;

    size: u32,
    mask: u32,
    tail_size: u32,
    total_size: u32,
    cur_size: u32 = 0,
    pos: u32 = 0,
    /// The size the buffer grows to after the first block. A stream that
    /// never fills the window needs only room for itself, because the
    /// copy of the start after the end and the byte past it are read only
    /// once the position wraps.
    full_size: u32 = 0,
    /// Two bytes before the buffer, the buffer, and the slack after it.
    data: []u8 = &.{},

    fn init(p: *const Params) RingBuffer {
        const window_bits: u5 = @intCast(computeRbBits(p));
        const tail_bits: u5 = @intCast(p.lgblock);
        const size = @as(u32, 1) << window_bits;
        const tail_size = @as(u32, 1) << tail_bits;
        return .{ .size = size, .mask = size - 1, .tail_size = tail_size, .total_size = size + tail_size, .full_size = size + tail_size };
    }

    /// Sizes the buffer for a stream of `len` bytes in all.
    fn fitTo(rb: *RingBuffer, len: usize) void {
        if (len + 64 < rb.size) rb.full_size = @intCast(len + 64);
    }

    fn deinit(rb: *RingBuffer, gpa: Allocator) void {
        gpa.free(rb.data);
    }

    inline fn buffer(rb: *const RingBuffer) [*]u8 {
        return rb.data.ptr + 2;
    }

    /// The buffer as a slice, for the functions that index it with the
    /// mask.
    fn slice(rb: *const RingBuffer) []const u8 {
        return rb.data[2..][0 .. rb.cur_size + slack];
    }

    fn initBuffer(rb: *RingBuffer, gpa: Allocator, buflen: u32) Allocator.Error!void {
        // Eight more bytes than the reference, all zero, so a wide load at
        // the end never leaves the allocation. Like the reference, the rest
        // stays as the allocator returns it, so the pages of a large window
        // that the stream never reaches are never touched.
        const new_data = try gpa.alloc(u8, 2 + buflen + slack + 8);
        @memset(new_data[2 + buflen + slack ..], 0);
        if (rb.data.len != 0) {
            @memcpy(new_data[0 .. 2 + rb.cur_size + slack], rb.data[0 .. 2 + rb.cur_size + slack]);
            gpa.free(rb.data);
        }
        rb.data = new_data;
        rb.cur_size = buflen;
        rb.data[0] = 0;
        rb.data[1] = 0;
        @memset(rb.data[2 + buflen ..][0..slack], 0);
    }

    fn writeTail(rb: *RingBuffer, bytes: []const u8) void {
        const masked_pos = rb.pos & rb.mask;
        if (masked_pos < rb.tail_size) {
            const p = rb.size + masked_pos;
            const n = @min(bytes.len, rb.tail_size - masked_pos);
            @memcpy(rb.buffer()[p..][0..n], bytes[0..n]);
        }
    }

    fn write(rb: *RingBuffer, gpa: Allocator, bytes: []const u8) Allocator.Error!void {
        const n = bytes.len;
        if (rb.pos == 0 and n < rb.tail_size) {
            rb.pos = @intCast(n);
            try rb.initBuffer(gpa, rb.pos);
            @memcpy(rb.buffer()[0..n], bytes);
            return;
        }
        const full = rb.full_size == rb.total_size;
        if (rb.cur_size < rb.full_size) {
            try rb.initBuffer(gpa, rb.full_size);
            if (full) {
                rb.buffer()[rb.size - 2] = 0;
                rb.buffer()[rb.size - 1] = 0;
                rb.buffer()[rb.size] = 241;
            }
        }
        const buf = rb.buffer();
        const masked_pos: usize = rb.pos & rb.mask;
        if (full) rb.writeTail(bytes);
        if (masked_pos + n <= rb.size) {
            @memcpy(buf[masked_pos..][0..n], bytes);
        } else {
            const first = @min(n, rb.total_size - masked_pos);
            @memcpy(buf[masked_pos..][0..first], bytes[0..first]);
            const split = rb.size - masked_pos;
            @memcpy(buf[0 .. n - split], bytes[split..]);
        }
        const not_first_lap = (rb.pos & (@as(u32, 1) << 31)) != 0;
        const rb_pos_mask: u32 = (1 << 31) - 1;
        // The two bytes before the buffer, which a fitted buffer keeps at
        // zero as the full one does until the position wraps.
        if (full) {
            rb.data[0] = buf[rb.size - 2];
            rb.data[1] = buf[rb.size - 1];
        }
        rb.pos = (rb.pos & rb_pos_mask) +% @as(u32, @truncate(n & rb_pos_mask));
        if (not_first_lap) rb.pos |= @as(u32, 1) << 31;
    }
};

/// Decides whether a meta-block is worth compressing: a block of almost
/// only literals with a high entropy is stored.
fn shouldCompress(data: []const u8, mask: usize, last_flush_pos: u64, bytes: usize, num_literals: usize, num_commands: usize) bool {
    if (bytes <= 2) return false;
    if (num_commands < (bytes >> 8) + 2) {
        if (@as(f64, @floatFromInt(num_literals)) > 0.99 * @as(f64, @floatFromInt(bytes))) {
            var literal_histo: [256]u32 = @splat(0);
            const sample_rate = 13;
            const min_entropy = 7.92;
            const bit_cost_threshold = @as(f64, @floatFromInt(bytes)) * min_entropy / sample_rate;
            const t = (bytes + sample_rate - 1) / sample_rate;
            var pos: u32 = @truncate(last_flush_pos);
            for (0..t) |_| {
                literal_histo[data[pos & mask]] += 1;
                pos +%= sample_rate;
            }
            if (cost.bitsEntropy(&literal_histo) > bit_cost_threshold) return false;
        }
    }
    return true;
}

/// The state of the encoder of the qualities 2 to 11 between blocks
/// (the part of `BrotliEncoderState` that a one-shot compression uses).
const Encoder = struct {
    gpa: Allocator,
    params: Params,
    rb: RingBuffer,
    hasher: ?hash.Hasher = null,
    hasher_prepared: bool = false,
    input_pos: u64 = 0,
    last_processed_pos: u64 = 0,
    last_flush_pos: u64 = 0,
    commands: []Command = &.{},
    num_commands: usize = 0,
    num_literals: usize = 0,
    last_insert_len: usize = 0,
    dist_cache: [16]i32 = .{ 4, 11, 15, 16, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 },
    saved_dist_cache: [4]i32 = .{ 4, 11, 15, 16 },
    prev_byte: u8 = 0,
    prev_byte2: u8 = 0,
    last_bytes: u16,
    last_bytes_bits: u8,
    storage: std.ArrayList(u8) = .empty,
    input_len: usize = 0,

    fn init(gpa: Allocator, p: *const Params, last_bytes: u16, last_bytes_bits: u8) Allocator.Error!Encoder {
        return .{
            .gpa = gpa,
            .params = p.*,
            .rb = .init(p),
            .last_bytes = last_bytes,
            .last_bytes_bits = last_bytes_bits,
        };
    }

    fn deinit(e: *Encoder) void {
        e.rb.deinit(e.gpa);
        if (e.hasher) |*h| h.deinit(e.gpa);
        e.gpa.free(e.commands);
        e.storage.deinit(e.gpa);
    }

    fn inputBlockSize(e: *const Encoder) usize {
        return @as(usize, 1) << @intCast(e.params.lgblock);
    }

    fn remainingInputBlockSize(e: *const Encoder) usize {
        const delta = e.input_pos - e.last_processed_pos;
        const block_size = e.inputBlockSize();
        if (delta >= block_size) return 0;
        return block_size - @as(usize, @intCast(delta));
    }

    fn copyInputToRingBuffer(e: *Encoder, input: []const u8) Allocator.Error!void {
        try e.rb.write(e.gpa, input);
        e.input_pos += input.len;
        if (e.rb.pos <= e.rb.mask) @memset(e.rb.buffer()[e.rb.pos..][0..7], 0);
    }

    fn updateLastProcessedPos(e: *Encoder) bool {
        const wrapped_last_processed_pos = wrapPosition(e.last_processed_pos);
        const wrapped_input_pos = wrapPosition(e.input_pos);
        e.last_processed_pos = e.input_pos;
        return wrapped_input_pos < wrapped_last_processed_pos;
    }

    fn compress(e: *Encoder, src: []const u8, out: *std.ArrayList(u8)) Error!void {
        var next_in: usize = 0;
        e.input_len = src.len;
        e.rb.fitTo(src.len);
        while (true) {
            const remaining_block_size = e.remainingInputBlockSize();
            const available_in = src.len - next_in;
            if (remaining_block_size != 0 and available_in != 0) {
                const copy_input_size = @min(remaining_block_size, available_in);
                try e.copyInputToRingBuffer(src[next_in..][0..copy_input_size]);
                next_in += copy_input_size;
                continue;
            }
            const is_last = available_in == 0;
            try e.encodeData(is_last, out);
            if (is_last) break;
        }
    }

    fn extendLastCommand(e: *Encoder, bytes: *u32, wrapped_last_processed_pos: *u32) void {
        const last_command = &e.commands[e.num_commands - 1];
        const data = e.rb.buffer();
        const mask = e.rb.mask;
        const max_backward_distance: u64 = (@as(u64, 1) << @intCast(e.params.lgwin)) - common.window_gap;
        const last_copy_len: u64 = last_command.copy_len & 0x1FFFFFF;
        const last_processed_pos = e.last_processed_pos - last_copy_len;
        const max_distance = @min(last_processed_pos, max_backward_distance);
        const cmd_dist: u64 = @bitCast(@as(i64, e.dist_cache[0]));
        const distance_code = last_command.restoreDistanceCode(&e.params.dist);
        if (distance_code < common.num_distance_short_codes or
            distance_code - (common.num_distance_short_codes - 1) == cmd_dist)
        {
            if (cmd_dist <= max_distance) {
                while (bytes.* != 0 and data[wrapped_last_processed_pos.* & mask] ==
                    data[@as(u32, @truncate(wrapped_last_processed_pos.* -% cmd_dist)) & mask])
                {
                    last_command.copy_len += 1;
                    bytes.* -= 1;
                    wrapped_last_processed_pos.* +%= 1;
                }
            }
            const copylen = (last_command.copy_len & 0x1FFFFFF) +% (last_command.copy_len >> 25);
            last_command.cmd_prefix = common.lengthCode(last_command.insert_len, copylen, (last_command.dist_prefix & 0x3FF) == 0);
        }
    }

    fn setupHasher(e: *Encoder, position: usize, input_size: usize, is_last: bool) Allocator.Error!void {
        const one_shot = position == 0 and is_last;
        const data = e.rb.buffer();
        if (e.hasher == null) {
            e.params.hasher = hash.chooseHasher(&e.params);
            e.hasher = try hash.Hasher.init(e.gpa, &e.params, e.input_len);
            e.hasher_prepared = false;
        }
        const h = &e.hasher.?;
        if (!e.hasher_prepared) {
            switch (h.*) {
                inline else => |*x| x.prepare(one_shot, input_size, data),
            }
            e.hasher_prepared = true;
        }
        switch (h.*) {
            inline else => |*x| x.stitchToPreviousBlock(input_size, position, data, e.rb.mask),
        }
    }

    fn encodeData(e: *Encoder, is_last: bool, out: *std.ArrayList(u8)) Error!void {
        const gpa = e.gpa;
        const delta = e.input_pos - e.last_processed_pos;
        var bytes: u32 = @intCast(delta);
        var wrapped_last_processed_pos = wrapPosition(e.last_processed_pos);
        const mask = e.rb.mask;
        if (delta == 0 and !is_last) return;
        {
            const newsize = e.num_commands + bytes / 2 + 1;
            if (newsize > e.commands.len) {
                const alloc_size = newsize + (bytes / 4) + 16;
                const new_commands = try gpa.alloc(Command, alloc_size);
                @memcpy(new_commands[0..e.num_commands], e.commands[0..e.num_commands]);
                gpa.free(e.commands);
                e.commands = new_commands;
            }
        }
        try e.setupHasher(wrapped_last_processed_pos, bytes, is_last);
        const data = e.rb.buffer();
        const literal_context_mode = metablock.chooseContextMode(&e.params, e.rb.slice(), wrapPosition(e.last_flush_pos), mask, @intCast(e.input_pos - e.last_flush_pos));
        if (e.num_commands != 0 and e.last_insert_len == 0) {
            e.extendLastCommand(&bytes, &wrapped_last_processed_pos);
        }
        const st: backward_references.State = .{
            .dist_cache = &e.dist_cache,
            .last_insert_len = &e.last_insert_len,
            .commands = e.commands[e.num_commands..],
            .num_commands = &e.num_commands,
            .num_literals = &e.num_literals,
        };
        if (e.params.quality >= 10) {
            const h10 = &e.hasher.?.h10;
            if (e.params.quality == 10) {
                try zopfli.createZopfliBackwardReferences(gpa, bytes, wrapped_last_processed_pos, data, e.rb.slice(), mask, &e.params, h10, st);
            } else {
                try zopfli.createHqZopfliBackwardReferences(gpa, bytes, wrapped_last_processed_pos, data, e.rb.slice(), mask, &e.params, h10, st);
            }
        } else {
            backward_references.createBackwardReferences(&e.hasher.?, bytes, wrapped_last_processed_pos, data, mask, &e.params, st);
        }
        {
            const max_length = maxMetablockSize(&e.params);
            const max_literals = max_length / 8;
            const max_commands = max_length / 8;
            const processed_bytes: usize = @intCast(e.input_pos - e.last_flush_pos);
            const next_input_fits_metablock = processed_bytes + e.inputBlockSize() <= max_length;
            const should_flush = e.params.quality < 4 and e.num_literals + e.num_commands >= 0x2FFF;
            if (!is_last and !should_flush and next_input_fits_metablock and
                e.num_literals < max_literals and e.num_commands < max_commands)
            {
                if (e.updateLastProcessedPos()) e.hasher_prepared = false;
                return;
            }
        }
        if (e.last_insert_len > 0) {
            e.commands[e.num_commands] = Command.initInsert(e.last_insert_len);
            e.num_commands += 1;
            e.num_literals += e.last_insert_len;
            e.last_insert_len = 0;
        }
        if (!is_last and e.input_pos == e.last_flush_pos) return;
        const metablock_size: u32 = @intCast(e.input_pos - e.last_flush_pos);
        try e.storage.resize(gpa, 2 * @as(usize, metablock_size) + 503 + 8);
        var w: BitWriter = .{ .buf = e.storage.items, .pos = e.last_bytes_bits };
        e.storage.items[0] = @truncate(e.last_bytes);
        e.storage.items[1] = @truncate(e.last_bytes >> 8);
        try e.writeMetaBlockInternal(metablock_size, is_last, literal_context_mode, &w);
        try out.appendSlice(gpa, e.storage.items[0 .. w.pos >> 3]);
        e.last_bytes = e.storage.items[w.pos >> 3];
        e.last_bytes_bits = @intCast(w.pos & 7);
        e.last_flush_pos = e.input_pos;
        if (e.updateLastProcessedPos()) e.hasher_prepared = false;
        if (e.last_flush_pos > 0) e.prev_byte = data[(@as(u32, @truncate(e.last_flush_pos)) -% 1) & mask];
        if (e.last_flush_pos > 1) e.prev_byte2 = data[@as(u32, @truncate(e.last_flush_pos - 2)) & mask];
        e.num_commands = 0;
        e.num_literals = 0;
        e.saved_dist_cache = e.dist_cache[0..4].*;
    }

    fn writeMetaBlockInternal(e: *Encoder, bytes: usize, is_last: bool, literal_context_mode: common.ContextType, w: *BitWriter) Error!void {
        const gpa = e.gpa;
        const data = e.rb.slice();
        const mask = e.rb.mask;
        const params = &e.params;
        const last_flush_pos = e.last_flush_pos;
        const wrapped_last_flush_pos = wrapPosition(last_flush_pos);
        const commands = e.commands[0..e.num_commands];
        if (bytes == 0) {
            w.writeBits(2, 3);
            w.pos = (w.pos + 7) & ~@as(usize, 7);
            return;
        }
        if (!shouldCompress(data, mask, last_flush_pos, bytes, e.num_literals, e.num_commands)) {
            e.dist_cache[0..4].* = e.saved_dist_cache;
            bit_stream.storeUncompressedMetaBlock(is_last, data, wrapped_last_flush_pos, mask, bytes, w);
            return;
        }
        const last_bytes0 = w.buf[0];
        const last_bytes1 = w.buf[1];
        const last_bytes_bits = w.pos;
        if (params.quality <= 2) {
            try bit_stream.storeMetaBlockFast(gpa, data, wrapped_last_flush_pos, bytes, mask, is_last, params, commands, w);
        } else if (params.quality < 4) {
            try bit_stream.storeMetaBlockTrivial(gpa, data, wrapped_last_flush_pos, bytes, mask, is_last, params, commands, w);
        } else {
            var mb: common.MetaBlockSplit = .{};
            defer mb.deinit(gpa);
            var block_params = params.*;
            if (params.quality < 10) {
                var num_literal_contexts: usize = 1;
                var literal_context_map: ?*const [64]u32 = null;
                if (!params.disable_literal_context_modeling) {
                    metablock.decideOverLiteralContextModeling(data, wrapped_last_flush_pos, bytes, mask, params.quality, params.size_hint, &num_literal_contexts, &literal_context_map);
                }
                try metablock.buildMetaBlockGreedy(gpa, data, wrapped_last_flush_pos, mask, e.prev_byte, e.prev_byte2, common.contextLut(literal_context_mode), num_literal_contexts, literal_context_map, commands, &mb);
            } else {
                try block_split.buildMetaBlock(gpa, data, wrapped_last_flush_pos, mask, &block_params, e.prev_byte, e.prev_byte2, commands, literal_context_mode, &mb);
            }
            metablock.optimizeHistograms(block_params.dist.alphabet_size_limit, &mb);
            try bit_stream.storeMetaBlock(gpa, data, wrapped_last_flush_pos, bytes, mask, e.prev_byte, e.prev_byte2, is_last, &block_params, literal_context_mode, commands, &mb, w);
        }
        if (bytes + 4 < (w.pos >> 3)) {
            e.dist_cache[0..4].* = e.saved_dist_cache;
            w.buf[0] = last_bytes0;
            w.buf[1] = last_bytes1;
            w.pos = last_bytes_bits;
            bit_stream.storeUncompressedMetaBlock(is_last, data, wrapped_last_flush_pos, mask, bytes, w);
        }
    }
};
