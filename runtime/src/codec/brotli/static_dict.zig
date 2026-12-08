//! The search of the static dictionary for every length of match at a
//! position, with the transforms that the qualities 10 and 11 consider
//! (brotli 1.1.0, enc/static_dict.c).

const std = @import("std");
const common = @import("common.zig");
const decompress = @import("decompress.zig");

pub const max_static_dictionary_match_len = 37;
pub const invalid_match: u32 = 0xFFFFFFF;

const dict_num_bits = 15;
const dict_hash_mul32: u32 = 0x1E35A7BD;
const cutoff_transforms: u64 = 0x071B520ADA2D3200;
const uppercase_first = 10;

/// The tables of enc/static_dict_lut.h, little endian. The first word of
/// each hash bucket, or zero for an empty bucket.
const dict_buckets: *const [32768 * 2]u8 = @embedFile("dict_buckets.bin");
/// The words of the buckets: length with an end of bucket flag in the high
/// bit, transform, and index, four bytes each.
const dict_words: *const [31705 * 4]u8 = @embedFile("dict_words.bin");

const DictWord = struct { len: u8, transform: u8, idx: u16 };

inline fn hash(data: [*]const u8) u32 {
    return (common.load32(data) *% dict_hash_mul32) >> (32 - dict_num_bits);
}

inline fn bucket(data: [*]const u8) usize {
    return std.mem.readInt(u16, dict_buckets[hash(data) * 2 ..][0..2], .little);
}

inline fn dictWord(i: usize) DictWord {
    const b = dict_words[i * 4 ..][0..4];
    return .{ .len = b[0], .transform = b[1], .idx = std.mem.readInt(u16, b[2..4], .little) };
}

inline fn addMatch(distance: usize, len: usize, len_code: usize, matches: *[max_static_dictionary_match_len + 1]u32) void {
    const match: u32 = @truncate((distance << 5) + len_code);
    matches[len] = @min(matches[len], match);
}

inline fn wordData(len: usize, id: usize) [*]const u8 {
    return decompress.dictionary[decompress.dict_offsets[len] + len * id ..].ptr;
}

fn dictMatchLength(data: [*]const u8, id: usize, len: usize, maxlen: usize) usize {
    return common.findMatchLengthWithLimit(wordData(len, id), data, @min(len, maxlen));
}

fn isMatch(w: DictWord, data: [*]const u8, max_length: usize) bool {
    if (w.len > max_length) return false;
    const dict = wordData(w.len, w.idx);
    if (w.transform == 0) {
        return common.findMatchLengthWithLimit(dict, data, w.len) == w.len;
    } else if (w.transform == 10) {
        return dict[0] >= 'a' and dict[0] <= 'z' and (dict[0] ^ 32) == data[0] and
            common.findMatchLengthWithLimit(dict + 1, data + 1, w.len - 1) == w.len - 1;
    } else {
        for (0..w.len) |i| {
            if (dict[i] >= 'a' and dict[i] <= 'z') {
                if ((dict[i] ^ 32) != data[i]) return false;
            } else {
                if (dict[i] != data[i]) return false;
            }
        }
        return true;
    }
}

/// Records in `matches[len]` the smallest distance code of a dictionary
/// word, with a transform, that matches `len` bytes at `data`, for every
/// `len` from `min_length` to `max_length`.
pub fn findAllStaticDictionaryMatches(data: [*]const u8, min_length: usize, max_length: usize, matches: *[max_static_dictionary_match_len + 1]u32) bool {
    var has_found_match = false;
    {
        var offset: usize = bucket(data);
        var end = offset == 0;
        while (!end) {
            var w = dictWord(offset);
            offset += 1;
            const l: usize = w.len & 0x1F;
            const n: usize = @as(usize, 1) << decompress.dict_size_bits[l];
            const id: usize = w.idx;
            end = (w.len & 0x80) != 0;
            w.len = @intCast(l);
            if (w.transform == 0) {
                const matchlen = dictMatchLength(data, id, l, max_length);
                if (matchlen == l) {
                    addMatch(id, l, l, matches);
                    has_found_match = true;
                }
                if (matchlen >= l - 1) {
                    addMatch(id + 12 * n, l - 1, l, matches);
                    if (l + 2 < max_length and
                        data[l - 1] == 'i' and data[l] == 'n' and data[l + 1] == 'g' and
                        data[l + 2] == ' ')
                    {
                        addMatch(id + 49 * n, l + 3, l, matches);
                    }
                    has_found_match = true;
                }
                var minlen = min_length;
                if (l > 9) minlen = @max(minlen, l - 9);
                const maxlen = @min(matchlen, l - 2);
                var len = minlen;
                while (len <= maxlen) : (len += 1) {
                    const cut = l - len;
                    const transform_id = (cut << 2) + @as(usize, @intCast((cutoff_transforms >> @intCast(cut * 6)) & 0x3F));
                    addMatch(id + transform_id * n, len, l, matches);
                    has_found_match = true;
                }
                if (matchlen < l or l + 6 >= max_length) {
                    continue;
                }
                const s = data + l;
                if (s[0] == ' ') {
                    addMatch(id + n, l + 1, l, matches);
                    if (s[1] == 'a') {
                        if (s[2] == ' ') {
                            addMatch(id + 28 * n, l + 3, l, matches);
                        } else if (s[2] == 's') {
                            if (s[3] == ' ') addMatch(id + 46 * n, l + 4, l, matches);
                        } else if (s[2] == 't') {
                            if (s[3] == ' ') addMatch(id + 60 * n, l + 4, l, matches);
                        } else if (s[2] == 'n') {
                            if (s[3] == 'd' and s[4] == ' ') {
                                addMatch(id + 10 * n, l + 5, l, matches);
                            }
                        }
                    } else if (s[1] == 'b') {
                        if (s[2] == 'y' and s[3] == ' ') {
                            addMatch(id + 38 * n, l + 4, l, matches);
                        }
                    } else if (s[1] == 'i') {
                        if (s[2] == 'n') {
                            if (s[3] == ' ') addMatch(id + 16 * n, l + 4, l, matches);
                        } else if (s[2] == 's') {
                            if (s[3] == ' ') addMatch(id + 47 * n, l + 4, l, matches);
                        }
                    } else if (s[1] == 'f') {
                        if (s[2] == 'o') {
                            if (s[3] == 'r' and s[4] == ' ') {
                                addMatch(id + 25 * n, l + 5, l, matches);
                            }
                        } else if (s[2] == 'r') {
                            if (s[3] == 'o' and s[4] == 'm' and s[5] == ' ') {
                                addMatch(id + 37 * n, l + 6, l, matches);
                            }
                        }
                    } else if (s[1] == 'o') {
                        if (s[2] == 'f') {
                            if (s[3] == ' ') addMatch(id + 8 * n, l + 4, l, matches);
                        } else if (s[2] == 'n') {
                            if (s[3] == ' ') addMatch(id + 45 * n, l + 4, l, matches);
                        }
                    } else if (s[1] == 'n') {
                        if (s[2] == 'o' and s[3] == 't' and s[4] == ' ') {
                            addMatch(id + 80 * n, l + 5, l, matches);
                        }
                    } else if (s[1] == 't') {
                        if (s[2] == 'h') {
                            if (s[3] == 'e') {
                                if (s[4] == ' ') addMatch(id + 5 * n, l + 5, l, matches);
                            } else if (s[3] == 'a') {
                                if (s[4] == 't' and s[5] == ' ') {
                                    addMatch(id + 29 * n, l + 6, l, matches);
                                }
                            }
                        } else if (s[2] == 'o') {
                            if (s[3] == ' ') addMatch(id + 17 * n, l + 4, l, matches);
                        }
                    } else if (s[1] == 'w') {
                        if (s[2] == 'i' and s[3] == 't' and s[4] == 'h' and s[5] == ' ') {
                            addMatch(id + 35 * n, l + 6, l, matches);
                        }
                    }
                } else if (s[0] == '"') {
                    addMatch(id + 19 * n, l + 1, l, matches);
                    if (s[1] == '>') {
                        addMatch(id + 21 * n, l + 2, l, matches);
                    }
                } else if (s[0] == '.') {
                    addMatch(id + 20 * n, l + 1, l, matches);
                    if (s[1] == ' ') {
                        addMatch(id + 31 * n, l + 2, l, matches);
                        if (s[2] == 'T' and s[3] == 'h') {
                            if (s[4] == 'e') {
                                if (s[5] == ' ') addMatch(id + 43 * n, l + 6, l, matches);
                            } else if (s[4] == 'i') {
                                if (s[5] == 's' and s[6] == ' ') {
                                    addMatch(id + 75 * n, l + 7, l, matches);
                                }
                            }
                        }
                    }
                } else if (s[0] == ',') {
                    addMatch(id + 76 * n, l + 1, l, matches);
                    if (s[1] == ' ') {
                        addMatch(id + 14 * n, l + 2, l, matches);
                    }
                } else if (s[0] == '\n') {
                    addMatch(id + 22 * n, l + 1, l, matches);
                    if (s[1] == '\t') {
                        addMatch(id + 50 * n, l + 2, l, matches);
                    }
                } else if (s[0] == ']') {
                    addMatch(id + 24 * n, l + 1, l, matches);
                } else if (s[0] == '\'') {
                    addMatch(id + 36 * n, l + 1, l, matches);
                } else if (s[0] == ':') {
                    addMatch(id + 51 * n, l + 1, l, matches);
                } else if (s[0] == '(') {
                    addMatch(id + 57 * n, l + 1, l, matches);
                } else if (s[0] == '=') {
                    if (s[1] == '"') {
                        addMatch(id + 70 * n, l + 2, l, matches);
                    } else if (s[1] == '\'') {
                        addMatch(id + 86 * n, l + 2, l, matches);
                    }
                } else if (s[0] == 'a') {
                    if (s[1] == 'l' and s[2] == ' ') {
                        addMatch(id + 84 * n, l + 3, l, matches);
                    }
                } else if (s[0] == 'e') {
                    if (s[1] == 'd') {
                        if (s[2] == ' ') addMatch(id + 53 * n, l + 3, l, matches);
                    } else if (s[1] == 'r') {
                        if (s[2] == ' ') addMatch(id + 82 * n, l + 3, l, matches);
                    } else if (s[1] == 's') {
                        if (s[2] == 't' and s[3] == ' ') {
                            addMatch(id + 95 * n, l + 4, l, matches);
                        }
                    }
                } else if (s[0] == 'f') {
                    if (s[1] == 'u' and s[2] == 'l' and s[3] == ' ') {
                        addMatch(id + 90 * n, l + 4, l, matches);
                    }
                } else if (s[0] == 'i') {
                    if (s[1] == 'v') {
                        if (s[2] == 'e' and s[3] == ' ') {
                            addMatch(id + 92 * n, l + 4, l, matches);
                        }
                    } else if (s[1] == 'z') {
                        if (s[2] == 'e' and s[3] == ' ') {
                            addMatch(id + 100 * n, l + 4, l, matches);
                        }
                    }
                } else if (s[0] == 'l') {
                    if (s[1] == 'e') {
                        if (s[2] == 's' and s[3] == 's' and s[4] == ' ') {
                            addMatch(id + 93 * n, l + 5, l, matches);
                        }
                    } else if (s[1] == 'y') {
                        if (s[2] == ' ') addMatch(id + 61 * n, l + 3, l, matches);
                    }
                } else if (s[0] == 'o') {
                    if (s[1] == 'u' and s[2] == 's' and s[3] == ' ') {
                        addMatch(id + 106 * n, l + 4, l, matches);
                    }
                }
            } else {
                const is_all_caps = w.transform != uppercase_first;
                if (!isMatch(w, data, max_length)) {
                    continue;
                }
                addMatch(id + (if (is_all_caps) @as(usize, 44) else 9) * n, l, l, matches);
                has_found_match = true;
                if (l + 1 >= max_length) {
                    continue;
                }
                const s = data + l;
                if (s[0] == ' ') {
                    addMatch(id + (if (is_all_caps) @as(usize, 68) else 4) * n, l + 1, l, matches);
                } else if (s[0] == '"') {
                    addMatch(id + (if (is_all_caps) @as(usize, 87) else 66) * n, l + 1, l, matches);
                    if (s[1] == '>') {
                        addMatch(id + (if (is_all_caps) @as(usize, 97) else 69) * n, l + 2, l, matches);
                    }
                } else if (s[0] == '.') {
                    addMatch(id + (if (is_all_caps) @as(usize, 101) else 79) * n, l + 1, l, matches);
                    if (s[1] == ' ') {
                        addMatch(id + (if (is_all_caps) @as(usize, 114) else 88) * n, l + 2, l, matches);
                    }
                } else if (s[0] == ',') {
                    addMatch(id + (if (is_all_caps) @as(usize, 112) else 99) * n, l + 1, l, matches);
                    if (s[1] == ' ') {
                        addMatch(id + (if (is_all_caps) @as(usize, 107) else 58) * n, l + 2, l, matches);
                    }
                } else if (s[0] == '\'') {
                    addMatch(id + (if (is_all_caps) @as(usize, 94) else 74) * n, l + 1, l, matches);
                } else if (s[0] == '(') {
                    addMatch(id + (if (is_all_caps) @as(usize, 113) else 78) * n, l + 1, l, matches);
                } else if (s[0] == '=') {
                    if (s[1] == '"') {
                        addMatch(id + (if (is_all_caps) @as(usize, 105) else 104) * n, l + 2, l, matches);
                    } else if (s[1] == '\'') {
                        addMatch(id + (if (is_all_caps) @as(usize, 116) else 108) * n, l + 2, l, matches);
                    }
                }
            }
        }
    }
    if (max_length >= 5 and (data[0] == ' ' or data[0] == '.')) {
        const is_space = data[0] == ' ';
        var offset: usize = bucket(data + 1);
        var end = offset == 0;
        while (!end) {
            var w = dictWord(offset);
            offset += 1;
            const l: usize = w.len & 0x1F;
            const n: usize = @as(usize, 1) << decompress.dict_size_bits[l];
            const id: usize = w.idx;
            end = (w.len & 0x80) != 0;
            w.len = @intCast(l);
            if (w.transform == 0) {
                if (!isMatch(w, data + 1, max_length - 1)) {
                    continue;
                }
                addMatch(id + (if (is_space) @as(usize, 6) else 32) * n, l + 1, l, matches);
                has_found_match = true;
                if (l + 2 >= max_length) {
                    continue;
                }
                const s = data + l + 1;
                if (s[0] == ' ') {
                    addMatch(id + (if (is_space) @as(usize, 2) else 77) * n, l + 2, l, matches);
                } else if (s[0] == '(') {
                    addMatch(id + (if (is_space) @as(usize, 89) else 67) * n, l + 2, l, matches);
                } else if (is_space) {
                    if (s[0] == ',') {
                        addMatch(id + 103 * n, l + 2, l, matches);
                        if (s[1] == ' ') {
                            addMatch(id + 33 * n, l + 3, l, matches);
                        }
                    } else if (s[0] == '.') {
                        addMatch(id + 71 * n, l + 2, l, matches);
                        if (s[1] == ' ') {
                            addMatch(id + 52 * n, l + 3, l, matches);
                        }
                    } else if (s[0] == '=') {
                        if (s[1] == '"') {
                            addMatch(id + 81 * n, l + 3, l, matches);
                        } else if (s[1] == '\'') {
                            addMatch(id + 98 * n, l + 3, l, matches);
                        }
                    }
                }
            } else if (is_space) {
                const is_all_caps = w.transform != uppercase_first;
                if (!isMatch(w, data + 1, max_length - 1)) {
                    continue;
                }
                addMatch(id + (if (is_all_caps) @as(usize, 85) else 30) * n, l + 1, l, matches);
                has_found_match = true;
                if (l + 2 >= max_length) {
                    continue;
                }
                const s = data + l + 1;
                if (s[0] == ' ') {
                    addMatch(id + (if (is_all_caps) @as(usize, 83) else 15) * n, l + 2, l, matches);
                } else if (s[0] == ',') {
                    if (!is_all_caps) {
                        addMatch(id + 109 * n, l + 2, l, matches);
                    }
                    if (s[1] == ' ') {
                        addMatch(id + (if (is_all_caps) @as(usize, 111) else 65) * n, l + 3, l, matches);
                    }
                } else if (s[0] == '.') {
                    addMatch(id + (if (is_all_caps) @as(usize, 115) else 96) * n, l + 2, l, matches);
                    if (s[1] == ' ') {
                        addMatch(id + (if (is_all_caps) @as(usize, 117) else 91) * n, l + 3, l, matches);
                    }
                } else if (s[0] == '=') {
                    if (s[1] == '"') {
                        addMatch(id + (if (is_all_caps) @as(usize, 110) else 118) * n, l + 3, l, matches);
                    } else if (s[1] == '\'') {
                        addMatch(id + (if (is_all_caps) @as(usize, 119) else 120) * n, l + 3, l, matches);
                    }
                }
            }
        }
    }
    if (max_length >= 6) {
        if ((data[1] == ' ' and
            (data[0] == 'e' or data[0] == 's' or data[0] == ',')) or
            (data[0] == 0xC2 and data[1] == 0xA0))
        {
            var offset: usize = bucket(data + 2);
            var end = offset == 0;
            while (!end) {
                var w = dictWord(offset);
                offset += 1;
                const l: usize = w.len & 0x1F;
                const n: usize = @as(usize, 1) << decompress.dict_size_bits[l];
                const id: usize = w.idx;
                end = (w.len & 0x80) != 0;
                w.len = @intCast(l);
                if (w.transform == 0 and
                    isMatch(w, data + 2, max_length - 2))
                {
                    if (data[0] == 0xC2) {
                        addMatch(id + 102 * n, l + 2, l, matches);
                        has_found_match = true;
                    } else if (l + 2 < max_length and data[l + 2] == ' ') {
                        const t: usize = if (data[0] == 'e') 18 else if (data[0] == 's') 7 else 13;
                        addMatch(id + t * n, l + 3, l, matches);
                        has_found_match = true;
                    }
                }
            }
        }
    }
    if (max_length >= 9) {
        if ((data[0] == ' ' and data[1] == 't' and data[2] == 'h' and
            data[3] == 'e' and data[4] == ' ') or
            (data[0] == '.' and data[1] == 'c' and data[2] == 'o' and
                data[3] == 'm' and data[4] == '/'))
        {
            var offset: usize = bucket(data + 5);
            var end = offset == 0;
            while (!end) {
                var w = dictWord(offset);
                offset += 1;
                const l: usize = w.len & 0x1F;
                const n: usize = @as(usize, 1) << decompress.dict_size_bits[l];
                const id: usize = w.idx;
                end = (w.len & 0x80) != 0;
                w.len = @intCast(l);
                if (w.transform == 0 and
                    isMatch(w, data + 5, max_length - 5))
                {
                    addMatch(id + (if (data[0] == ' ') @as(usize, 41) else 72) * n, l + 5, l, matches);
                    has_found_match = true;
                    if (l + 5 < max_length) {
                        const s = data + l + 5;
                        if (data[0] == ' ') {
                            if (l + 8 < max_length and
                                s[0] == ' ' and s[1] == 'o' and s[2] == 'f' and s[3] == ' ')
                            {
                                addMatch(id + 62 * n, l + 9, l, matches);
                                if (l + 12 < max_length and
                                    s[4] == 't' and s[5] == 'h' and s[6] == 'e' and s[7] == ' ')
                                {
                                    addMatch(id + 73 * n, l + 13, l, matches);
                                }
                            }
                        }
                    }
                }
            }
        }
    }
    return has_found_match;
}
