//! The synthetic data generator of the Zstandard test suite
//! (`programs/datagen.c`). The same seed and probabilities give the same
//! bytes as the reference, so a failing case can be replayed with the
//! reference `datagen` tool.

const std = @import("std");

const lt_log = 13;
const lt_size = 1 << lt_log;
const lt_mask = lt_size - 1;

fn rand(seed: *u32) u32 {
    const prime1: u32 = 2654435761;
    const prime2: u32 = 2246822519;
    var r = seed.*;
    r *%= prime1;
    r ^= prime2;
    r = std.math.rotl(u32, r, 13);
    seed.* = r;
    return r >> 5;
}

fn rand15(seed: *u32) u32 {
    return rand(seed) & 0x7FFF;
}

fn randLength(seed: *u32) u32 {
    if (rand(seed) & 7 != 0) return rand(seed) & 0xF;
    return (rand(seed) & 0x1FF) + 0xF;
}

fn fillLiteralDistrib(ldt: *[lt_size]u8, ld_in: u32) void {
    const first: u8 = if (ld_in == 0) 0 else '(';
    const last: u8 = if (ld_in == 0) 255 else '}';
    var character: u8 = if (ld_in == 0) 0 else '0';
    const ld = ld_in;
    var u: u32 = 0;
    while (u < lt_size) {
        const weight = (((lt_size - u) * ld) >> 8) + 1;
        const end = @min(u + weight, lt_size);
        while (u < end) : (u += 1) ldt[u] = character;
        if (character == last) character = first else character += 1;
    }
}

fn genChar(seed: *u32, ldt: *const [lt_size]u8) u8 {
    return ldt[rand(seed) & lt_mask];
}

/// `RDG_genBuffer`: fills `buf` with data in which a share `match_proba`
/// of the bytes repeat earlier bytes and the literals follow a skewed
/// distribution set by `lit_proba` (`match_proba / 4.5` when zero).
pub fn genBuffer(buf: []u8, match_proba: f64, lit_proba_in: f64, seed_in: u32) void {
    var seed = seed_in;
    var ldt: [lt_size]u8 = @splat('0');
    const lit_proba = if (lit_proba_in <= 0.0) match_proba / 4.5 else lit_proba_in;
    fillLiteralDistrib(&ldt, @intFromFloat(lit_proba * 256 + 0.001));
    genBlock(buf, 0, match_proba, &ldt, &seed);
}

fn genBlock(buf: []u8, prefix_size: usize, match_proba: f64, ldt: *const [lt_size]u8, seed: *u32) void {
    const match_proba32: u32 = @intFromFloat(32768 * match_proba);
    var pos = prefix_size;
    var prev_offset: u32 = 1;
    if (match_proba >= 1.0) {
        while (true) {
            var size0: usize = rand(seed) & 3;
            size0 = @as(usize, 1) << @intCast(16 + size0 * 2);
            size0 += rand(seed) & (size0 - 1);
            if (buf.len < pos + size0) {
                @memset(buf[pos..], 0);
                return;
            }
            @memset(buf[pos..][0..size0], 0);
            pos += size0;
            buf[pos - 1] = genChar(seed, ldt);
        }
    }
    if (pos == 0 and buf.len > 0) {
        buf[0] = genChar(seed, ldt);
        pos = 1;
    }
    while (pos < buf.len) {
        if (rand15(seed) < match_proba32) {
            const length = randLength(seed) + 4;
            const d = @min(pos + length, buf.len);
            const repeat_offset = (rand(seed) & 15) == 2;
            const rand_offset = rand15(seed) + 1;
            const offset: u32 = if (repeat_offset) prev_offset else @intCast(@min(rand_offset, pos));
            var m = pos - offset;
            while (pos < d) {
                buf[pos] = buf[m];
                pos += 1;
                m += 1;
            }
            prev_offset = offset;
        } else {
            const length = randLength(seed);
            const d = @min(pos + length, buf.len);
            while (pos < d) : (pos += 1) buf[pos] = genChar(seed, ldt);
        }
    }
}
