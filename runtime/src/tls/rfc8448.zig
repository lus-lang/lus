//! The traces of RFC 8448, which records every message, secret, key, and
//! record of example TLS 1.3 handshakes. The tests rebuild the key
//! exchange, the transcript, the key schedule, and each encrypted record
//! of two of them with the code of the connections, and compare every
//! byte: the simple 1-RTT handshake of section 3, and the handshake of
//! section 5, whose HelloRetryRequest moves the key exchange from X25519
//! to P-256.

const std = @import("std");
const suites = @import("suites.zig");
const conn = @import("conn.zig");

const gpa = std.testing.allocator;
const expectEqualSlices = std.testing.expectEqualSlices;

fn hex(comptime s: []const u8) *const [s.len / 2]u8 {
    comptime {
        @setEvalBranchQuota(100_000);
        var out: [s.len / 2]u8 = undefined;
        _ = std.fmt.hexToBytes(&out, s) catch unreachable;
        const final = out;
        return &final;
    }
}

/// Randomness that returns fixed bytes, so a key share takes the private
/// key of the trace.
const Fixed = struct {
    bytes: []const u8,
    pos: usize = 0,

    fn fill(ctx: ?*anyopaque, buf: []u8) void {
        const f: *Fixed = @ptrCast(@alignCast(ctx.?));
        @memcpy(buf, f.bytes[f.pos..][0..buf.len]);
        f.pos += buf.len;
    }

    fn rng(f: *Fixed) suites.Rng {
        return .{ .ctx = f, .fill = fill };
    }
};

/// The body of a record after its five bytes of header.
fn body(record: []const u8) []const u8 {
    return record[5..];
}

/// Seals `plain` as one record of type `ctype` under `p` and checks it
/// against the record of the trace, then opens the record of the trace
/// under a fresh copy of the keys and checks the plain text.
fn checkRecord(p: suites.Protection, seq: u64, ctype: u8, plain: []const u8, record: []const u8) !void {
    var w = p;
    w.seq = seq;
    const out = try gpa.alloc(u8, plain.len + 5 + w.overhead());
    defer gpa.free(out);
    const n = w.seal(out, ctype, plain);
    try expectEqualSlices(u8, record, out[0..n]);

    var r = p;
    r.seq = seq;
    const copy = try gpa.dupe(u8, record);
    defer gpa.free(copy);
    const opened = r.open(copy[0..5], copy[5..]) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(ctype, opened.ctype);
    try expectEqualSlices(u8, plain, opened.data);
}

/// The handshake state of one side after the hellos: the transcript and
/// the secrets of the handshake.
fn afterHellos(hs: *conn.Handshake, messages: []const []const u8, shared: []const u8) !void {
    hs.suite = .tls13_aes_128_gcm_sha256;
    for (messages) |m| try hs.transcript.update(gpa, m);
    conn.handshakeSecrets13(hs, shared);
}

fn finishedOver(hs: *const conn.Handshake, base: []const u8) [32]u8 {
    var th: [suites.max_hash]u8 = undefined;
    var vd: [suites.max_hash]u8 = undefined;
    return suites.finishedVerify(.sha256, base, hs.transcriptHash(&th), &vd)[0..32].*;
}

fn derive(hs: *const conn.Handshake, secret: []const u8, label: []const u8) [32]u8 {
    var th: [suites.max_hash]u8 = undefined;
    var out: [suites.max_hash]u8 = undefined;
    return suites.deriveSecret(.sha256, secret, label, hs.transcriptHash(&th), &out)[0..32].*;
}

const suite: suites.Suite = .tls13_aes_128_gcm_sha256;

const simple = struct {
    const c_priv = hex("49af42ba7f7994852d713ef2784bcbcaa7911de26adc5642cb634540e7ea5005");
    const c_pub = hex("99381de560e4bd43d23d8e435a7dbafeb3c06e51c13cae4d5413691e529aaf2c");
    const ch = hex("010000c00303cb34ecb1e78163ba1c38c6dacb196a6dffa21a8d9912ec18a2ef6283024dece700000613011303130201" ++
        "0000910000000b0009000006736572766572ff01000100000a00140012001d0017001800190100010101020103010400" ++
        "230000003300260024001d002099381de560e4bd43d23d8e435a7dbafeb3c06e51c13cae4d5413691e529aaf2c002b00" ++
        "03020304000d0020001e040305030603020308040805080604010501060102010402050206020202002d00020101001c" ++
        "00024001");
    const s_priv = hex("b1580eeadf6dd589b8ef4f2d5652578cc810e9980191ec8d058308cea216a21e");
    const s_pub = hex("c9828876112095fe66762bdbf7c672e156d6cc253b833df1dd69b1b04e751f0f");
    const sh = hex("020000560303a6af06a4121860dc5e6e60249cd34c95930c8ac5cb1434dac155772ed3e2692800130100002e00330024" ++
        "001d0020c9828876112095fe66762bdbf7c672e156d6cc253b833df1dd69b1b04e751f0f002b00020304");
    const shared = hex("8bd4054fb55b9d63fdfbacf9f04b9f0d35e6d63f537563efd46272900f89492d");
    const hs_secret = hex("1dc826e93606aa6fdc0aadc12f741b01046aa6b99f691ed221a9f0ca043fbeac");
    const c_hs = hex("b3eddb126e067f35a780b3abf45e2d8f3b1a950738f52e9600746a0e27a55a21");
    const s_hs = hex("b67b7d690cc16c4e75e54213cb2d37b4e9c912bcded9105d42befd59d391ad38");
    const master = hex("18df06843d13a08bf2a449844c5f8a478001bc4d4c627984d5a41da8d0402919");
    const sh_record = hex("160303005a020000560303a6af06a4121860dc5e6e60249cd34c95930c8ac5cb1434dac155772ed3e269280013010000" ++
        "2e00330024001d0020c9828876112095fe66762bdbf7c672e156d6cc253b833df1dd69b1b04e751f0f002b00020304");
    const s_hs_key = hex("3fce516009c21727d0f2e4e86ee403bc");
    const s_hs_iv = hex("5d313eb2671276ee13000b30");
    const ee = hex("080000240022000a00140012001d00170018001901000101010201030104001c0002400100000000");
    const cert = hex("0b0001b9000001b50001b0308201ac30820115a003020102020102300d06092a864886f70d01010b0500300e310c300a" ++
        "06035504031303727361301e170d3136303733303031323335395a170d3236303733303031323335395a300e310c300a" ++
        "0603550403130372736130819f300d06092a864886f70d010101050003818d0030818902818100b4bb498f8279303d98" ++
        "0836399b36c6988c0c68de55e1bdb826d3901a2461eafd2de49a91d015abbc9a95137ace6c1af19eaa6af98c7ced4312" ++
        "0998e187a80ee0ccb0524b1b018c3e0b63264d449a6d38e22a5fda430846748030530ef0461c8ca9d9efbfae8ea6d1d0" ++
        "3e2bd193eff0ab9a8002c47428a6d35a8d88d79f7f1e3f0203010001a31a301830090603551d1304023000300b060355" ++
        "1d0f0404030205a0300d06092a864886f70d01010b05000381810085aad2a0e5b9276b908c65f73a7267170618a54c5f" ++
        "8a7b337d2df7a594365417f2eae8f8a58c8f8172f9319cf36b7fd6c55b80f21a03015156726096fd335e5e67f2dbf102" ++
        "702e608ccae6bec1fc63a42a99be5c3eb7107c3c54e9b9eb2bd5203b1c3b84e0a8b2f759409ba3eac9d91d402dcc0cc8" ++
        "f8961229ac9187b42b4de10000");
    const cv = hex("0f000084080400805a747c5d88fa9bd2e55ab085a61015b7211f824cd484145ab3ff52f1fda8477b0b7abc90db78e2d3" ++
        "3a5c141a078653fa6bef780c5ea248eeaaa785c4f394cab6d30bbe8d4859ee511f602957b15411ac027671459e46445c" ++
        "9ea58c181e818e95b8c3fb0bf3278409d3be152a3da5043e063dda65cdf5aea20d53dfacd42f74f3");
    const s_finished = hex("9b9b141d906337fbd2cbdce71df4deda4ab42c309572cb7fffee5454b78f0718");
    const s_fin_msg = hex("140000209b9b141d906337fbd2cbdce71df4deda4ab42c309572cb7fffee5454b78f0718");
    const s_flight = hex("080000240022000a00140012001d00170018001901000101010201030104001c00024001000000000b0001b9000001b5" ++
        "0001b0308201ac30820115a003020102020102300d06092a864886f70d01010b0500300e310c300a0603550403130372" ++
        "7361301e170d3136303733303031323335395a170d3236303733303031323335395a300e310c300a0603550403130372" ++
        "736130819f300d06092a864886f70d010101050003818d0030818902818100b4bb498f8279303d980836399b36c6988c" ++
        "0c68de55e1bdb826d3901a2461eafd2de49a91d015abbc9a95137ace6c1af19eaa6af98c7ced43120998e187a80ee0cc" ++
        "b0524b1b018c3e0b63264d449a6d38e22a5fda430846748030530ef0461c8ca9d9efbfae8ea6d1d03e2bd193eff0ab9a" ++
        "8002c47428a6d35a8d88d79f7f1e3f0203010001a31a301830090603551d1304023000300b0603551d0f0404030205a0" ++
        "300d06092a864886f70d01010b05000381810085aad2a0e5b9276b908c65f73a7267170618a54c5f8a7b337d2df7a594" ++
        "365417f2eae8f8a58c8f8172f9319cf36b7fd6c55b80f21a03015156726096fd335e5e67f2dbf102702e608ccae6bec1" ++
        "fc63a42a99be5c3eb7107c3c54e9b9eb2bd5203b1c3b84e0a8b2f759409ba3eac9d91d402dcc0cc8f8961229ac9187b4" ++
        "2b4de100000f000084080400805a747c5d88fa9bd2e55ab085a61015b7211f824cd484145ab3ff52f1fda8477b0b7abc" ++
        "90db78e2d33a5c141a078653fa6bef780c5ea248eeaaa785c4f394cab6d30bbe8d4859ee511f602957b15411ac027671" ++
        "459e46445c9ea58c181e818e95b8c3fb0bf3278409d3be152a3da5043e063dda65cdf5aea20d53dfacd42f74f3140000" ++
        "209b9b141d906337fbd2cbdce71df4deda4ab42c309572cb7fffee5454b78f0718");
    const s_flight_record = hex("17030302a2d1ff334a56f5bff6594a07cc87b580233f500f45e489e7f33af35edf7869fcf40aa40aa2b8ea73f848a7ca" ++
        "07612ef9f945cb960b4068905123ea78b111b429ba9191cd05d2a389280f526134aadc7fc78c4b729df828b5ecf7b13b" ++
        "d9aefb0e57f271585b8ea9bb355c7c79020716cfb9b1183ef3ab20e37d57a6b9d7477609aee6e122a4cf51427325250c" ++
        "7d0e509289444c9b3a648f1d71035d2ed65b0e3cdd0cbae8bf2d0b227812cbb360987255cc744110c453baa4fcd61092" ++
        "8d809810e4b7ed1a8fd991f06aa6248204797e36a6a73b70a2559c09ead686945ba246ab66e5edd8044b4c6de3fcf2a8" ++
        "9441ac66272fd8fb330ef8190579b3684596c960bd596eea520a56a8d650f563aad27409960dca63d3e688611ea5e22f" ++
        "4415cf9538d51a200c27034272968a264ed6540c84838d89f72c24461aad6d26f59ecaba9acbbb317b66d902f4f292a3" ++
        "6ac1b639c637ce343117b659622245317b49eeda0c6258f100d7d961ffb138647e92ea330faeea6dfa31c7a84dc3bd7e" ++
        "1b7a6c7178af36879018e3f252107f243d243dc7339d5684c8b0378bf30244da8c87c843f5e56eb4c5e8280a2b48052c" ++
        "f93b16499a66db7cca71e4599426f7d461e66f99882bd89fc50800becca62d6c74116dbd2972fda1fa80f85df881edbe" ++
        "5a37668936b335583b599186dc5c6918a396fa48a181d6b6fa4f9d62d513afbb992f2b992f67f8afe67f76913fa388cb" ++
        "5630c8ca01e0c65d11c66a1e2ac4c85977b7c7a6999bbf10dc35ae69f5515614636c0b9b68c19ed2e31c0b3b66763038" ++
        "ebba42f3b38edc0399f3a9f23faa63978c317fc9fa66a73f60f0504de93b5b845e275592c12335ee340bbc4fddd50278" ++
        "4016e4b3be7ef04dda49f4b440a30cb5d2af939828fd4ae3794e44f94df5a631ede42c1719bfdabf0253fe5175be898e" ++
        "750edc53370d2b");
    const c_ap = hex("9e40646ce79a7f9dc05af8889bce6552875afa0b06df0087f792ebb7c17504a5");
    const s_ap = hex("a11af9f05531f856ad47116b45a950328204b4f44bfb6b3a4b4f1f3fcb631643");
    const exp_master = hex("fe22f881176eda18eb8f44529e6792c50c9a3f89452f68d8ae311b4309d3cf50");
    const s_ap_key = hex("9f02283b6c9c07efc26bb9f2ac92e356");
    const s_ap_iv = hex("cf782b88dd83549aadf1e984");
    const c_hs_key = hex("dbfaa693d1762c5b666af5d950258d01");
    const c_hs_iv = hex("5bd3c71b836e0b76bb73265f");
    const c_finished = hex("a8ec436d677634ae525ac1fcebe11a039ec17694fac6e98527b642f2edd5ce61");
    const c_fin_msg = hex("14000020a8ec436d677634ae525ac1fcebe11a039ec17694fac6e98527b642f2edd5ce61");
    const c_fin_record = hex("170303003575ec4dc238cce60b298044a71e219c56cc77b0517fe9b93c7a4bfc44d87f38f80338ac98fc46deb384bd1c" ++
        "aeacab6867d726c40546");
    const c_ap_key = hex("17422dda596ed5d9acd890e3c63f5051");
    const c_ap_iv = hex("5b78923dee08579033e523d9");
    const res_master = hex("7df235f2031d2a051287d02b0241b0bfdaf86cc856231f2d5aba46c434ec196c");
    const nst = hex("040000c90000001efad6aac502000000b22c035d829359ee5ff7af4ec900000000262a6494dc486d2c8a34cb33fa90bf" ++
        "1b0070ad3c498883c9367c09a2be785abc55cd226097a3a982117283f82a03a143efd3ff5dd36d64e861be7fd61d2827" ++
        "db279cce145077d454a3664d4e6da4d29ee03725a6a4dafcd0fc67d2aea70529513e3da2677fa5906c5b3f7d8f92f228" ++
        "bda40dda721470f9fbf297b5aea617646fac5c03272e970727c621a79141ef5f7de6505e5bfbc388e93343694093934a" ++
        "e4d3570008002a000400000400");
    const nst_record = hex("17030300de3a6b8f90414a97d6959c3487680de5134a2b240e6cffac116e95d41d6af8f6b580dcf3d11d63c758db289a" ++
        "015940252f55713e061dc13e078891a38efbcf5753ad8ef170ad3c7353d16d9da773b9ca7f2b9fa1b6c0d4a3d03f75e0" ++
        "9c30ba1e62972ac46f75f7b981be63439b2999ce13064615139891d5e4c5b406f16e3fc181a77ca475840025db2f0a77" ++
        "f81b5ab05b94c01346755f69232c86519d86cbeeac87aac347d143f9605d64f650db4d023e70e952ca49fe5137121c74" ++
        "bc2697687e248746d6df353005f3bce18696129c8153556b3b6c6779b37bf15985684f");
    const c_data = hex("000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f202122232425262728292a2b2c2d2e2f" ++
        "3031");
    const c_data_record = hex("1703030043a23f7054b62c94d0affafe8228ba55cbefacea42f914aa66bcab3f2b9819a8a5b46b395bd54a9a20441e2b" ++
        "62974e1f5a6292a2977014bd1e3deae63aeebb21694915e4");
    const s_data = hex("000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f202122232425262728292a2b2c2d2e2f" ++
        "3031");
    const s_data_record = hex("17030300432e937e11ef4ac740e538ad36005fc4a46932fc3225d05f82aa1b36e30efaf97d90e6dffc602dcb501a59a8" ++
        "fcc49c4bf2e5f0a21c0047c2abf332540dd032e167c2955d");
    const c_alert = hex("0100");
    const c_alert_record = hex("1703030013c9872760655666b74d7ff1153efd6db6d0b0e3");
    const s_alert = hex("0100");
    const s_alert_record = hex("1703030013b58fd67166ebf599d24720cfbe7efa7a8864a9");
};

const retry = struct {
    const c_priv1 = hex("0ed02f8e8117efc75ca7ac32aa7e34eda64cdc0ddad154a5e85289f959f63204");
    const c_pub1 = hex("e8e8e3f3b93a25ed97a14a7dcacb8a272c6288e585c6484d05262fcad062ad1f");
    const ch1 = hex("010000b00303b0b1c5a5aa37c5919f2ed1d5c6fff7fcb7849716945a2b8cee9258a346677b6f00000613011303130201" ++
        "0000810000000b0009000006736572766572ff01000100000a00080006001d00170018003300260024001d0020e8e8e3" ++
        "f3b93a25ed97a14a7dcacb8a272c6288e585c6484d05262fcad062ad1f002b0003020304000d0020001e040305030603" ++
        "020308040805080604010501060102010402050206020202002d00020101001c00024001");
    const hrr = hex("020000ac0303cf21ad74e59a6111be1d8c021e65b891c2a211167abb8c5e079e09e2c8a8339c00130100008400330002" ++
        "0017002c0074007271dcd04bb88bc3189119398a00000000eefafc76c146b823b096f8aacad365dd0030953f4edf6256" ++
        "36e5f21bb2e23fcc654b1b5b40318d10d137abcbb87574e36e8a1f025f7dfa5d6e50781b5eda4aa15b0c8be778257d16" ++
        "aa3030e9e7841dd9e4c0342267e8ca0caf571fb2b7cff0f934b0002b00020304");
    const hrr_record = hex("16030300b0020000ac0303cf21ad74e59a6111be1d8c021e65b891c2a211167abb8c5e079e09e2c8a8339c0013010000" ++
        "84003300020017002c0074007271dcd04bb88bc3189119398a00000000eefafc76c146b823b096f8aacad365dd003095" ++
        "3f4edf625636e5f21bb2e23fcc654b1b5b40318d10d137abcbb87574e36e8a1f025f7dfa5d6e50781b5eda4aa15b0c8b" ++
        "e778257d16aa3030e9e7841dd9e4c0342267e8ca0caf571fb2b7cff0f934b0002b00020304");
    const c_priv2 = hex("ab5473467e19346ceb0a0414e41da21d4d2445bc3025afe97c4e8dc8d513da39");
    const c_pub2 = hex("04a6da7392ec591e17abfd535964b99894d13befb221b3def2ebe3830eac8f0151812677c4d6d2237e85cf01d6910cfb" ++
        "83954e76ba7352830534159897e8065780");
    const ch2 = hex("010001fc0303b0b1c5a5aa37c5919f2ed1d5c6fff7fcb7849716945a2b8cee9258a346677b6f00000613011303130201" ++
        "0001cd0000000b0009000006736572766572ff01000100000a00080006001d001700180033004700450017004104a6da" ++
        "7392ec591e17abfd535964b99894d13befb221b3def2ebe3830eac8f0151812677c4d6d2237e85cf01d6910cfb83954e" ++
        "76ba7352830534159897e8065780002b0003020304000d0020001e040305030603020308040805080604010501060102" ++
        "010402050206020202002c0074007271dcd04bb88bc3189119398a00000000eefafc76c146b823b096f8aacad365dd00" ++
        "30953f4edf625636e5f21bb2e23fcc654b1b5b40318d10d137abcbb87574e36e8a1f025f7dfa5d6e50781b5eda4aa15b" ++
        "0c8be778257d16aa3030e9e7841dd9e4c0342267e8ca0caf571fb2b7cff0f934b0002d00020101001c00024001001500" ++
        "af0000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000" ++
        "000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000" ++
        "000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000" ++
        "0000000000000000000000000000000000000000000000000000000000000000");
    const s_priv = hex("8c510601f9765bfb8ed693449a48989859b5cfa879cb9f5443c41c5ff10634ed");
    const s_pub = hex("04583e054b7a66672ae020ad9d2686fcc85b5ad41a134a0f03ee72b893052bd85b4c8de6776f5b04ac07d83540eab3e3" ++
        "d9c547bc6528c4317d294686093a6cad7d");
    const sh = hex("020000770303bb341d847fd789c47c387172dc0c9bf147fccacb5043d86ca4c598d3ff571b9800130100004f00330045" ++
        "0017004104583e054b7a66672ae020ad9d2686fcc85b5ad41a134a0f03ee72b893052bd85b4c8de6776f5b04ac07d835" ++
        "40eab3e3d9c547bc6528c4317d294686093a6cad7d002b00020304");
    const shared = hex("c142ce13ca11b5c2233652e63ad3d97844f1621fbfb9de69d547dc8fedeabeb4");
    const hs_secret = hex("ce022e5e6e81e50736d773f2d3adfce8220d049bf510f0dbfac927ef4243b148");
    const c_hs = hex("158aa7ab8855073582b41d674b4055cabcc534728f659314861b4e08e2011566");
    const s_hs = hex("3403e781e2af7b6508da28574f6e95a1abf162de83a97927c37672a4a0cef8a1");
    const master = hex("1131545d0baf79ddce9b87f06945781a57dd18ef378dcd2060f8f9a569027ed8");
    const ee = hex("080000180016000a0008000600170018001d001c0002400100000000");
    const cert = hex("0b0001b9000001b50001b0308201ac30820115a003020102020102300d06092a864886f70d01010b0500300e310c300a" ++
        "06035504031303727361301e170d3136303733303031323335395a170d3236303733303031323335395a300e310c300a" ++
        "0603550403130372736130819f300d06092a864886f70d010101050003818d0030818902818100b4bb498f8279303d98" ++
        "0836399b36c6988c0c68de55e1bdb826d3901a2461eafd2de49a91d015abbc9a95137ace6c1af19eaa6af98c7ced4312" ++
        "0998e187a80ee0ccb0524b1b018c3e0b63264d449a6d38e22a5fda430846748030530ef0461c8ca9d9efbfae8ea6d1d0" ++
        "3e2bd193eff0ab9a8002c47428a6d35a8d88d79f7f1e3f0203010001a31a301830090603551d1304023000300b060355" ++
        "1d0f0404030205a0300d06092a864886f70d01010b05000381810085aad2a0e5b9276b908c65f73a7267170618a54c5f" ++
        "8a7b337d2df7a594365417f2eae8f8a58c8f8172f9319cf36b7fd6c55b80f21a03015156726096fd335e5e67f2dbf102" ++
        "702e608ccae6bec1fc63a42a99be5c3eb7107c3c54e9b9eb2bd5203b1c3b84e0a8b2f759409ba3eac9d91d402dcc0cc8" ++
        "f8961229ac9187b42b4de10000");
    const cv = hex("0f0000840804008033ab13d4462707231b5dcae6c8190b63d1dabc74f28c395370da0b07e5b83066d0246a31acd95df4" ++
        "75bfd799a4a70d33ad93d3a317a9b2c0d237a5685b219e774112e391a247607d1aeff1bbd0a39f382ee1a5fe88ae99ec" ++
        "59228e6497e45d48ce275a6d5ef40d169fb6f9d33b052ed3dcdd6b5a48baafffbcb290128415bd38");
    const s_finished = hex("8863e6bfb0420a927fa27f34336a70ae426e968e3eb884945b96856dba3976d1");
    const s_flight = hex("080000180016000a0008000600170018001d001c00024001000000000b0001b9000001b50001b0308201ac30820115a0" ++
        "03020102020102300d06092a864886f70d01010b0500300e310c300a06035504031303727361301e170d313630373330" ++
        "3031323335395a170d3236303733303031323335395a300e310c300a0603550403130372736130819f300d06092a8648" ++
        "86f70d010101050003818d0030818902818100b4bb498f8279303d980836399b36c6988c0c68de55e1bdb826d3901a24" ++
        "61eafd2de49a91d015abbc9a95137ace6c1af19eaa6af98c7ced43120998e187a80ee0ccb0524b1b018c3e0b63264d44" ++
        "9a6d38e22a5fda430846748030530ef0461c8ca9d9efbfae8ea6d1d03e2bd193eff0ab9a8002c47428a6d35a8d88d79f" ++
        "7f1e3f0203010001a31a301830090603551d1304023000300b0603551d0f0404030205a0300d06092a864886f70d0101" ++
        "0b05000381810085aad2a0e5b9276b908c65f73a7267170618a54c5f8a7b337d2df7a594365417f2eae8f8a58c8f8172" ++
        "f9319cf36b7fd6c55b80f21a03015156726096fd335e5e67f2dbf102702e608ccae6bec1fc63a42a99be5c3eb7107c3c" ++
        "54e9b9eb2bd5203b1c3b84e0a8b2f759409ba3eac9d91d402dcc0cc8f8961229ac9187b42b4de100000f000084080400" ++
        "8033ab13d4462707231b5dcae6c8190b63d1dabc74f28c395370da0b07e5b83066d0246a31acd95df475bfd799a4a70d" ++
        "33ad93d3a317a9b2c0d237a5685b219e774112e391a247607d1aeff1bbd0a39f382ee1a5fe88ae99ec59228e6497e45d" ++
        "48ce275a6d5ef40d169fb6f9d33b052ed3dcdd6b5a48baafffbcb290128415bd38140000208863e6bfb0420a927fa27f" ++
        "34336a70ae426e968e3eb884945b96856dba3976d1");
    const s_flight_record = hex("170303029699bee20baf5b7fc727bfab6223928a381e6d0cf9c4da653f9d2a7b23f7de11cce842d5cf75631763450ffb" ++
        "8b0cc1d238e658af7a12adc86243114ab14a1da2fae42621ce483fb6242eabfaad52566b02b31d2eddedefeb80e66a99" ++
        "00d5f973b40c4fdf74719ecf1b68d7f9c3b6ceb903ca13dd1bb8f8187ae33417e1d152522c5822a1a03ad52c838c5595" ++
        "3d610222874cce8e1790b229a2aa0b53c8d377ee720182951dc6181dc5d90bd1f0105ed1e84aa5f75957c6661897079e" ++
        "5ea5007449e3197bdc7c9beeedddeafdd844afa5c315ecfe65e576afe909812880620ec7048b42d7f5c78d76f299d6d8" ++
        "2534bdd8f512febc0ed3814aca470cd8000d3e1cb9962b052fbb950df683a52c2ba77ed3713b122937a6e5170964e2ab" ++
        "7969dcd980b3db9b458da7603124d6dc005e4d6e04b4d0c4baf3275db827dbba0a6db09672171fc057b3851d7e026841" ++
        "e2978fbd2346bbefdd0376bb1108fe9acc92189f5650aa5e85d8e8c7b67ac510dba003d3d7e16350bb66d45013efd44c" ++
        "9b607c0d318c4c7d1a1f5cbc57e20611804e3787d7b4a4b5f08ed8fd70bdaeade02260b12ab842ef690b4a3ee7911e84" ++
        "1b374ecd5ebbbc2a54d047b600336dd7d0c88b4bc10e58ee6cb656de7247fa20d8e91deb84628608cf80615b62e96c14" ++
        "91c7ac3755eb6901405d3474fe1ac79d106a0cee56c2577fc88480f96cb6b8c681b7b68b53c146093908f350888175bd" ++
        "fb0b1e31ad61e30ba0adfe6d223aa03c0783b5001a57587c328a9afcfcfb978d1cd4328f7d9d60530e630befd96c0c81" ++
        "6ee20b0100768ae2a6df51fc68f172740a79af11398ee3be1252491fa9c693479e877f94ab7c5f8cad480203e6ab7b87" ++
        "dd71e8a0729113df17f5eee86ce108d1d72007ec1cd13c85a6c149621e77b7d78d805a30f0be030c315e54");
    const c_ap = hex("75ecf4b972525aa0dcd057c9944d4cd5d82671d8843141d7dc2a4ff15a21dc51");
    const s_ap = hex("5c74f87df04225db0f8209c9de6429e49435fdefa7cad61864874d12f31cfc8d");
    const c_finished = hex("23f52fdb0709a55bd7f79b991f25484087bcfd4d4380b12326a52a28b2e368e1");
    const c_fin_record = hex("1703030035d74f1923c662fd34137c6f502f3dd2b93d951d1b3bc97e42afe23c31abea92fe91b474999e85e3b791ce25" ++
        "2fe8c3e9f939a4120cb2");
    const res_master = hex("09170c6d472721566f9cf99b08699daff561ec8fb22d5a32c3f94ce009b69975");
    const c_alert = hex("0100");
    const c_alert_record = hex("17030300132ea6cdf749196023e2b3a49491695536426047");
};

test "RFC 8448 simple 1-RTT: the key exchange of both sides" {
    const v = simple;
    var public: [suites.max_share]u8 = undefined;
    var cf: Fixed = .{ .bytes = v.c_priv };
    var share = suites.generateShare(.x25519, cf.rng(), &public);
    try expectEqualSlices(u8, v.c_pub, public[0..share.len]);
    var secret: [suites.max_shared_secret]u8 = undefined;
    try expectEqualSlices(u8, v.shared, try suites.finishShare(&share.share, v.s_pub, &secret));

    var sf: Fixed = .{ .bytes = v.s_priv };
    const resp = try suites.respondShare(.x25519, v.c_pub, sf.rng(), &public, &secret);
    try expectEqualSlices(u8, v.s_pub, resp.public);
    try expectEqualSlices(u8, v.shared, resp.secret);
}

test "RFC 8448 simple 1-RTT: the key schedule, the Finished messages, and every record" {
    const v = simple;
    var hs: conn.Handshake = .{};
    defer hs.deinit(gpa);
    try afterHellos(&hs, &.{ v.ch, v.sh }, v.shared);
    try expectEqualSlices(u8, v.hs_secret, hs.handshake_secret[0..32]);
    try expectEqualSlices(u8, v.c_hs, hs.client_hs[0..32]);
    try expectEqualSlices(u8, v.s_hs, hs.server_hs[0..32]);
    try expectEqualSlices(u8, v.master, hs.master[0..32]);

    const s_hs = suites.trafficProtection(suite, v.s_hs);
    try expectEqualSlices(u8, v.s_hs_key, s_hs.key[0..16]);
    try expectEqualSlices(u8, v.s_hs_iv, &s_hs.iv);
    const c_hs = suites.trafficProtection(suite, v.c_hs);
    try expectEqualSlices(u8, v.c_hs_key, c_hs.key[0..16]);
    try expectEqualSlices(u8, v.c_hs_iv, &c_hs.iv);

    // The flight of the server, one record of four messages.
    try hs.transcript.update(gpa, v.ee);
    try hs.transcript.update(gpa, v.cert);
    try hs.transcript.update(gpa, v.cv);
    try expectEqualSlices(u8, v.s_finished, &finishedOver(&hs, v.s_hs));
    try expectEqualSlices(u8, v.s_fin_msg[4..], v.s_finished);
    try hs.transcript.update(gpa, v.s_fin_msg);
    try expectEqualSlices(u8, v.ee ++ v.cert ++ v.cv ++ v.s_fin_msg, v.s_flight);
    try checkRecord(s_hs, 0, conn.ContentType.handshake, v.s_flight, v.s_flight_record);

    // The application secrets cover the transcript through the Finished
    // of the server.
    try expectEqualSlices(u8, v.c_ap, &derive(&hs, &hs.master, "c ap traffic"));
    try expectEqualSlices(u8, v.s_ap, &derive(&hs, &hs.master, "s ap traffic"));
    try expectEqualSlices(u8, v.exp_master, &derive(&hs, &hs.master, "exp master"));

    try expectEqualSlices(u8, v.c_finished, &finishedOver(&hs, v.c_hs));
    try checkRecord(c_hs, 0, conn.ContentType.handshake, v.c_fin_msg, v.c_fin_record);
    try hs.transcript.update(gpa, v.c_fin_msg);
    try expectEqualSlices(u8, v.res_master, &derive(&hs, &hs.master, "res master"));

    const s_ap = suites.trafficProtection(suite, v.s_ap);
    try expectEqualSlices(u8, v.s_ap_key, s_ap.key[0..16]);
    try expectEqualSlices(u8, v.s_ap_iv, &s_ap.iv);
    const c_ap = suites.trafficProtection(suite, v.c_ap);
    try expectEqualSlices(u8, v.c_ap_key, c_ap.key[0..16]);
    try expectEqualSlices(u8, v.c_ap_iv, &c_ap.iv);

    // The ticket, the data both ways, and the closing alerts, each at its
    // place in the sequence of its direction.
    try checkRecord(s_ap, 0, conn.ContentType.handshake, v.nst, v.nst_record);
    try checkRecord(c_ap, 0, conn.ContentType.application_data, v.c_data, v.c_data_record);
    try checkRecord(s_ap, 1, conn.ContentType.application_data, v.s_data, v.s_data_record);
    try checkRecord(c_ap, 1, conn.ContentType.alert, v.c_alert, v.c_alert_record);
    try checkRecord(s_ap, 2, conn.ContentType.alert, v.s_alert, v.s_alert_record);
}

test "RFC 8448 simple 1-RTT: the records in the clear" {
    const v = simple;
    try expectEqualSlices(u8, v.sh, body(v.sh_record));
    try std.testing.expectEqual(conn.ContentType.handshake, v.sh_record[0]);
}

test "RFC 8448 HelloRetryRequest: the retry, the P-256 exchange, and the key schedule" {
    const v = retry;
    // The HelloRetryRequest is a ServerHello with the fixed random.
    try expectEqualSlices(u8, v.hrr, body(v.hrr_record));
    try expectEqualSlices(u8, &conn.hello_retry_random, v.hrr[6..38]);

    var public: [suites.max_share]u8 = undefined;
    var secret: [suites.max_shared_secret]u8 = undefined;
    var cf1: Fixed = .{ .bytes = v.c_priv1 };
    const first = suites.generateShare(.x25519, cf1.rng(), &public);
    try expectEqualSlices(u8, v.c_pub1, public[0..first.len]);

    var cf2: Fixed = .{ .bytes = v.c_priv2 };
    var second = suites.generateShare(.secp256r1, cf2.rng(), &public);
    try expectEqualSlices(u8, v.c_pub2, public[0..second.len]);
    try expectEqualSlices(u8, v.shared, try suites.finishShare(&second.share, v.s_pub, &secret));
    var sf: Fixed = .{ .bytes = v.s_priv };
    const resp = try suites.respondShare(.secp256r1, v.c_pub2, sf.rng(), &public, &secret);
    try expectEqualSlices(u8, v.s_pub, resp.public);
    try expectEqualSlices(u8, v.shared, resp.secret);

    // The first ClientHello enters the transcript as its hash.
    var hs: conn.Handshake = .{};
    defer hs.deinit(gpa);
    hs.suite = suite;
    try hs.transcript.update(gpa, v.ch1);
    try hs.transcript.restartAfterRetry(gpa, .sha256);
    try afterHellos(&hs, &.{ v.hrr, v.ch2, v.sh }, v.shared);
    try expectEqualSlices(u8, v.hs_secret, hs.handshake_secret[0..32]);
    try expectEqualSlices(u8, v.c_hs, hs.client_hs[0..32]);
    try expectEqualSlices(u8, v.s_hs, hs.server_hs[0..32]);
    try expectEqualSlices(u8, v.master, hs.master[0..32]);

    try hs.transcript.update(gpa, v.ee);
    try hs.transcript.update(gpa, v.cert);
    try hs.transcript.update(gpa, v.cv);
    try expectEqualSlices(u8, v.s_finished, &finishedOver(&hs, v.s_hs));
    var fin: [36]u8 = undefined;
    fin[0..4].* = .{ conn.HandshakeType.finished, 0, 0, 32 };
    fin[4..].* = v.s_finished.*;
    try hs.transcript.update(gpa, &fin);
    try expectEqualSlices(u8, v.ee ++ v.cert ++ v.cv ++ fin, v.s_flight);
    try checkRecord(suites.trafficProtection(suite, v.s_hs), 0, conn.ContentType.handshake, v.s_flight, v.s_flight_record);

    try expectEqualSlices(u8, v.c_ap, &derive(&hs, &hs.master, "c ap traffic"));
    try expectEqualSlices(u8, v.s_ap, &derive(&hs, &hs.master, "s ap traffic"));
    try expectEqualSlices(u8, v.c_finished, &finishedOver(&hs, v.c_hs));
    fin[4..].* = v.c_finished.*;
    try checkRecord(suites.trafficProtection(suite, v.c_hs), 0, conn.ContentType.handshake, &fin, v.c_fin_record);
    try hs.transcript.update(gpa, &fin);
    try expectEqualSlices(u8, v.res_master, &derive(&hs, &hs.master, "res master"));
    try checkRecord(suites.trafficProtection(suite, v.c_ap), 0, conn.ContentType.alert, v.c_alert, v.c_alert_record);
}
