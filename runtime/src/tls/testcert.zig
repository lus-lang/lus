//! A writer of X.509 certificates, for the tests of the TLS layer and for
//! the test identities that the unit tests and fuzz targets make when they
//! run. It writes the structures that `x509.zig` reads, with the options
//! that the tests of path validation vary.

const std = @import("std");
const wire = @import("wire.zig");
const cryptokey = @import("../lib/cryptokey.zig");
const x509 = @import("x509.zig");

pub const Options = struct {
    cn: []const u8,
    dns: []const []const u8 = &.{},
    ips: []const []const u8 = &.{},
    emails: []const []const u8 = &.{},
    is_ca: bool = false,
    basic_constraints: bool = true,
    path_len: ?u8 = null,
    /// Seconds since 1970.
    not_before: i64 = x509.daysFromCivil(2020, 1, 1) * 86400,
    not_after: i64 = x509.daysFromCivil(2099, 12, 31) * 86400 + 86399,
    key_usage: ?u16 = null,
    eku_server: bool = false,
    eku_client: bool = false,
    /// The DER of GeneralSubtrees for nameConstraints.
    permitted: ?[]const u8 = null,
    excluded: ?[]const u8 = null,
    serial: u64 = 1,
    /// An extension the tests mark critical without this verifier knowing
    /// it.
    unknown_critical: bool = false,
    version1: bool = false,
};

fn putOid(w: *wire.Writer, oid: []const u8) !void {
    try w.derElement(0x06, oid);
}

pub fn writeName(w: *wire.Writer, cn: []const u8) !void {
    const seq = try w.openDer(0x30);
    const set = try w.openDer(0x31);
    const atv = try w.openDer(0x30);
    try putOid(w, "\x55\x04\x03");
    try w.derElement(0x0c, cn);
    try w.closeDer(atv);
    try w.closeDer(set);
    try w.closeDer(seq);
}

fn writeTime(w: *wire.Writer, t: i64) !void {
    const days = @divFloor(t, 86400);
    const secs: u64 = @intCast(t - days * 86400);
    // Civil date from days, after Howard Hinnant's algorithm.
    const z = days + 719468;
    const era = @divFloor(z, 146097);
    const doe: u64 = @intCast(z - era * 146097);
    const yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365;
    var y: i64 = @as(i64, @intCast(yoe)) + era * 400;
    const doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    const mp = (5 * doy + 2) / 153;
    const d = doy - (153 * mp + 2) / 5 + 1;
    const m = if (mp < 10) mp + 3 else mp - 9;
    if (m <= 2) y += 1;
    var buf: [16]u8 = undefined;
    if (y >= 1950 and y < 2050) {
        const s = std.fmt.bufPrint(&buf, "{d:0>2}{d:0>2}{d:0>2}{d:0>2}{d:0>2}{d:0>2}Z", .{ @as(u64, @intCast(@mod(y, 100))), m, d, secs / 3600, secs / 60 % 60, secs % 60 }) catch unreachable;
        try w.derElement(0x17, s);
    } else {
        const s = std.fmt.bufPrint(&buf, "{d:0>4}{d:0>2}{d:0>2}{d:0>2}{d:0>2}{d:0>2}Z", .{ @as(u64, @intCast(y)), m, d, secs / 3600, secs / 60 % 60, secs % 60 }) catch unreachable;
        try w.derElement(0x18, s);
    }
}

fn sigAlgorithm(w: *wire.Writer, kind: cryptokey.Kind) !void {
    const seq = try w.openDer(0x30);
    switch (kind) {
        .p256 => try putOid(w, "\x2a\x86\x48\xce\x3d\x04\x03\x02"),
        .p384 => try putOid(w, "\x2a\x86\x48\xce\x3d\x04\x03\x03"),
        .ed25519 => try putOid(w, "\x2b\x65\x70"),
        .rsa => {
            try putOid(w, "\x2a\x86\x48\x86\xf7\x0d\x01\x01\x0b");
            try w.derElement(0x05, "");
        },
        else => return error.UnsupportedKey,
    }
    try w.closeDer(seq);
}

fn extension(w: *wire.Writer, id: u8, critical: bool, value: []const u8) !void {
    const seq = try w.openDer(0x30);
    try putOid(w, &.{ 0x55, 0x1d, id });
    if (critical) try w.derElement(0x01, "\xff");
    try w.derElement(0x04, value);
    try w.closeDer(seq);
}

/// Writes a certificate for `subject` with the name and options of
/// `opts`, signed by `issuer` under the name `issuer_cn`. The caller frees
/// the DER.
pub fn issue(gpa: std.mem.Allocator, subject: *const cryptokey.Key, issuer: *const cryptokey.Key, issuer_cn: []const u8, opts: Options) ![]u8 {
    var tbs = wire.Writer.init(gpa);
    defer tbs.deinit();
    const t = try tbs.openDer(0x30);
    if (!opts.version1) {
        const v = try tbs.openDer(0xa0);
        try tbs.derElement(0x02, "\x02");
        try tbs.closeDer(v);
    }
    var serial: [8]u8 = undefined;
    std.mem.writeInt(u64, &serial, opts.serial, .big);
    try tbs.derUnsigned(&serial);
    try sigAlgorithm(&tbs, issuer.kind);
    try writeName(&tbs, issuer_cn);
    const val = try tbs.openDer(0x30);
    try writeTime(&tbs, opts.not_before);
    try writeTime(&tbs, opts.not_after);
    try tbs.closeDer(val);
    try writeName(&tbs, opts.cn);
    var spki: std.ArrayList(u8) = .empty;
    defer spki.deinit(gpa);
    const pub_key = subject.toPublic();
    try cryptokey.toDer(&pub_key, gpa, &spki);
    try tbs.put(spki.items);

    if (!opts.version1) {
        var exts = wire.Writer.init(gpa);
        defer exts.deinit();
        if (opts.basic_constraints) {
            var bc = wire.Writer.init(gpa);
            defer bc.deinit();
            const s = try bc.openDer(0x30);
            if (opts.is_ca) try bc.derElement(0x01, "\xff");
            if (opts.path_len) |pl| try bc.derUnsigned(&.{pl});
            try bc.closeDer(s);
            try extension(&exts, 19, true, bc.items());
        }
        if (opts.key_usage) |ku| {
            var b = wire.Writer.init(gpa);
            defer b.deinit();
            const lo: u8 = @bitReverse(@as(u8, @truncate(ku)));
            const hi: u8 = @bitReverse(@as(u8, @truncate(ku >> 8)));
            if (hi != 0) {
                try b.derElement(0x03, &.{ @intCast(@ctz(hi)), lo, hi });
            } else {
                try b.derElement(0x03, &.{ @intCast(@ctz(lo)), lo });
            }
            try extension(&exts, 15, true, b.items());
        }
        if (opts.eku_server or opts.eku_client) {
            var b = wire.Writer.init(gpa);
            defer b.deinit();
            const s = try b.openDer(0x30);
            if (opts.eku_server) try putOid(&b, "\x2b\x06\x01\x05\x05\x07\x03\x01");
            if (opts.eku_client) try putOid(&b, "\x2b\x06\x01\x05\x05\x07\x03\x02");
            try b.closeDer(s);
            try extension(&exts, 37, false, b.items());
        }
        if (opts.dns.len + opts.ips.len + opts.emails.len > 0) {
            var b = wire.Writer.init(gpa);
            defer b.deinit();
            const s = try b.openDer(0x30);
            for (opts.dns) |d| try b.derElement(0x82, d);
            for (opts.emails) |d| try b.derElement(0x81, d);
            for (opts.ips) |ip_text| {
                var ip: [16]u8 = undefined;
                const n = x509.parseIp(ip_text, &ip) orelse return error.BadAddress;
                try b.derElement(0x87, ip[0..n]);
            }
            try b.closeDer(s);
            try extension(&exts, 17, false, b.items());
        }
        if (opts.permitted != null or opts.excluded != null) {
            var b = wire.Writer.init(gpa);
            defer b.deinit();
            const s = try b.openDer(0x30);
            if (opts.permitted) |p| try b.derElement(0xa0, p);
            if (opts.excluded) |x| try b.derElement(0xa1, x);
            try b.closeDer(s);
            try extension(&exts, 30, true, b.items());
        }
        if (opts.unknown_critical) {
            const seq = try exts.openDer(0x30);
            try putOid(&exts, "\x2b\x06\x01\x04\x01\x82\x37\x15\x0a");
            try exts.derElement(0x01, "\xff");
            try exts.derElement(0x04, "\x05\x00");
            try exts.closeDer(seq);
        }
        if (exts.items().len > 0) {
            const wrap = try tbs.openDer(0xa3);
            try tbs.derElement(0x30, exts.items());
            try tbs.closeDer(wrap);
        }
    }
    try tbs.closeDer(t);

    var sig_buf: [cryptokey.max_signature]u8 = undefined;
    const sig: []const u8 = switch (issuer.kind) {
        inline .p256, .p384 => |k| blk: {
            const S = if (k == .p256) std.crypto.sign.ecdsa.EcdsaP256Sha256 else std.crypto.sign.ecdsa.EcdsaP384Sha384;
            const sk = try S.SecretKey.fromBytes(issuer.secret[0..S.SecretKey.encoded_length].*);
            const kp = try S.KeyPair.fromSecretKey(sk);
            const s = try kp.sign(tbs.items(), null);
            var der_buf: [S.Signature.der_encoded_length_max]u8 = undefined;
            const der = s.toDer(&der_buf);
            @memcpy(sig_buf[0..der.len], der);
            break :blk sig_buf[0..der.len];
        },
        .ed25519 => try cryptokey.sign(issuer, .eddsa, tbs.items(), null, &sig_buf),
        .rsa => try cryptokey.sign(issuer, .rs256, tbs.items(), null, &sig_buf),
        else => return error.UnsupportedKey,
    };

    var out = wire.Writer.init(gpa);
    errdefer out.deinit();
    const top = try out.openDer(0x30);
    try out.put(tbs.items());
    try sigAlgorithm(&out, issuer.kind);
    const bits = try out.openDer(0x03);
    try out.byte(0);
    try out.put(sig);
    try out.closeDer(bits);
    try out.closeDer(top);
    return out.buf.toOwnedSlice(gpa);
}

/// Appends `der` as a PEM block with `label`.
pub fn appendPem(gpa: std.mem.Allocator, out: *std.ArrayList(u8), label: []const u8, der: []const u8) !void {
    try out.print(gpa, "-----BEGIN {s}-----\n", .{label});
    const enc = std.base64.standard.Encoder;
    var line: [64]u8 = undefined;
    var i: usize = 0;
    while (i < der.len) : (i += 48) {
        const chunk = der[i..@min(i + 48, der.len)];
        const s = enc.encode(&line, chunk);
        try out.appendSlice(gpa, s);
        try out.append(gpa, '\n');
    }
    try out.print(gpa, "-----END {s}-----\n", .{label});
}

/// A fresh key of `kind` from `seed`, for tests that make their keys.
pub fn makeKey(kind: cryptokey.Kind, seed: u8) !cryptokey.Key {
    var s: [48]u8 = @splat(seed);
    s[0] = 1;
    return switch (kind) {
        .ed25519 => cryptokey.edPrivate(s[0..32], null),
        .p256, .p384 => cryptokey.ecGenerate(kind, &s),
        else => error.UnsupportedKey,
    };
}
