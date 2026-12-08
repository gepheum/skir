const std = @import("std");

/// Decoded `(name, value)` HTTP/2 header field.
pub const HeaderField = struct {
    name: []const u8,
    value: []const u8,

    pub fn entrySize(self: HeaderField) usize {
        return self.name.len + self.value.len + 32;
    }
};

/// Owned `(name, value)` HTTP/2 header field allocated on an `Allocator`.
pub const OwnedHeaderField = struct {
    name: []u8,
    value: []u8,

    pub fn deinit(self: OwnedHeaderField, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        allocator.free(self.value);
    }

    pub fn entrySize(self: OwnedHeaderField) usize {
        return self.name.len + self.value.len + 32;
    }
};

/// RFC 7541 Appendix A: Static Table (indices `1..61`).
pub const STATIC_TABLE = [61]HeaderField{
    .{ .name = ":authority", .value = "" },
    .{ .name = ":method", .value = "GET" },
    .{ .name = ":method", .value = "POST" },
    .{ .name = ":path", .value = "/" },
    .{ .name = ":path", .value = "/index.html" },
    .{ .name = ":scheme", .value = "http" },
    .{ .name = ":scheme", .value = "https" },
    .{ .name = ":status", .value = "200" },
    .{ .name = ":status", .value = "204" },
    .{ .name = ":status", .value = "206" },
    .{ .name = ":status", .value = "304" },
    .{ .name = ":status", .value = "400" },
    .{ .name = ":status", .value = "404" },
    .{ .name = ":status", .value = "500" },
    .{ .name = "accept-charset", .value = "" },
    .{ .name = "accept-encoding", .value = "gzip, deflate" },
    .{ .name = "accept-language", .value = "" },
    .{ .name = "accept-ranges", .value = "" },
    .{ .name = "accept", .value = "" },
    .{ .name = "access-control-allow-origin", .value = "" },
    .{ .name = "age", .value = "" },
    .{ .name = "allow", .value = "" },
    .{ .name = "authorization", .value = "" },
    .{ .name = "cache-control", .value = "" },
    .{ .name = "content-disposition", .value = "" },
    .{ .name = "content-encoding", .value = "" },
    .{ .name = "content-language", .value = "" },
    .{ .name = "content-length", .value = "" },
    .{ .name = "content-location", .value = "" },
    .{ .name = "content-range", .value = "" },
    .{ .name = "content-type", .value = "" },
    .{ .name = "cookie", .value = "" },
    .{ .name = "date", .value = "" },
    .{ .name = "etag", .value = "" },
    .{ .name = "expect", .value = "" },
    .{ .name = "expires", .value = "" },
    .{ .name = "from", .value = "" },
    .{ .name = "host", .value = "" },
    .{ .name = "if-match", .value = "" },
    .{ .name = "if-modified-since", .value = "" },
    .{ .name = "if-none-match", .value = "" },
    .{ .name = "if-range", .value = "" },
    .{ .name = "if-unmodified-since", .value = "" },
    .{ .name = "last-modified", .value = "" },
    .{ .name = "link", .value = "" },
    .{ .name = "location", .value = "" },
    .{ .name = "max-forwards", .value = "" },
    .{ .name = "proxy-authenticate", .value = "" },
    .{ .name = "proxy-authorization", .value = "" },
    .{ .name = "range", .value = "" },
    .{ .name = "referer", .value = "" },
    .{ .name = "refresh", .value = "" },
    .{ .name = "retry-after", .value = "" },
    .{ .name = "server", .value = "" },
    .{ .name = "set-cookie", .value = "" },
    .{ .name = "strict-transport-security", .value = "" },
    .{ .name = "transfer-encoding", .value = "" },
    .{ .name = "user-agent", .value = "" },
    .{ .name = "vary", .value = "" },
    .{ .name = "via", .value = "" },
    .{ .name = "www-authenticate", .value = "" },
};

const HuffmanEntry = struct {
    code: u32,
    bits: u6,
};

/// RFC 7541 Appendix B: Huffman Code (`0..255` + `256` EOS).
const HUFFMAN_TABLE = [257]HuffmanEntry{
    .{ .code = 0x00001ff8, .bits = 13 }, // 0
    .{ .code = 0x007fffd8, .bits = 23 }, // 1
    .{ .code = 0x0fffffe2, .bits = 28 }, // 2
    .{ .code = 0x0fffffe3, .bits = 28 }, // 3
    .{ .code = 0x0fffffe4, .bits = 28 }, // 4
    .{ .code = 0x0fffffe5, .bits = 28 }, // 5
    .{ .code = 0x0fffffe6, .bits = 28 }, // 6
    .{ .code = 0x0fffffe7, .bits = 28 }, // 7
    .{ .code = 0x0fffffe8, .bits = 28 }, // 8
    .{ .code = 0x00ffffea, .bits = 24 }, // 9
    .{ .code = 0x3ffffffc, .bits = 30 }, // 10
    .{ .code = 0x0fffffe9, .bits = 28 }, // 11
    .{ .code = 0x0fffffea, .bits = 28 }, // 12
    .{ .code = 0x3ffffffd, .bits = 30 }, // 13
    .{ .code = 0x0fffffeb, .bits = 28 }, // 14
    .{ .code = 0x0fffffec, .bits = 28 }, // 15
    .{ .code = 0x0fffffed, .bits = 28 }, // 16
    .{ .code = 0x0fffffee, .bits = 28 }, // 17
    .{ .code = 0x0fffffef, .bits = 28 }, // 18
    .{ .code = 0x0ffffff0, .bits = 28 }, // 19
    .{ .code = 0x0ffffff1, .bits = 28 }, // 20
    .{ .code = 0x0ffffff2, .bits = 28 }, // 21
    .{ .code = 0x3ffffffe, .bits = 30 }, // 22
    .{ .code = 0x0ffffff3, .bits = 28 }, // 23
    .{ .code = 0x0ffffff4, .bits = 28 }, // 24
    .{ .code = 0x0ffffff5, .bits = 28 }, // 25
    .{ .code = 0x0ffffff6, .bits = 28 }, // 26
    .{ .code = 0x0ffffff7, .bits = 28 }, // 27
    .{ .code = 0x0ffffff8, .bits = 28 }, // 28
    .{ .code = 0x0ffffff9, .bits = 28 }, // 29
    .{ .code = 0x0ffffffa, .bits = 28 }, // 30
    .{ .code = 0x0ffffffb, .bits = 28 }, // 31
    .{ .code = 0x00000014, .bits = 6 }, // 32
    .{ .code = 0x000003f8, .bits = 10 }, // 33
    .{ .code = 0x000003f9, .bits = 10 }, // 34
    .{ .code = 0x00000ffa, .bits = 12 }, // 35
    .{ .code = 0x00001ff9, .bits = 13 }, // 36
    .{ .code = 0x00000015, .bits = 6 }, // 37
    .{ .code = 0x000000f8, .bits = 8 }, // 38
    .{ .code = 0x000007fa, .bits = 11 }, // 39
    .{ .code = 0x000003fa, .bits = 10 }, // 40
    .{ .code = 0x000003fb, .bits = 10 }, // 41
    .{ .code = 0x000000f9, .bits = 8 }, // 42
    .{ .code = 0x000007fb, .bits = 11 }, // 43
    .{ .code = 0x000000fa, .bits = 8 }, // 44
    .{ .code = 0x00000016, .bits = 6 }, // 45
    .{ .code = 0x00000017, .bits = 6 }, // 46
    .{ .code = 0x00000018, .bits = 6 }, // 47
    .{ .code = 0x00000000, .bits = 5 }, // 48
    .{ .code = 0x00000001, .bits = 5 }, // 49
    .{ .code = 0x00000002, .bits = 5 }, // 50
    .{ .code = 0x00000019, .bits = 6 }, // 51
    .{ .code = 0x0000001a, .bits = 6 }, // 52
    .{ .code = 0x0000001b, .bits = 6 }, // 53
    .{ .code = 0x0000001c, .bits = 6 }, // 54
    .{ .code = 0x0000001d, .bits = 6 }, // 55
    .{ .code = 0x0000001e, .bits = 6 }, // 56
    .{ .code = 0x0000001f, .bits = 6 }, // 57
    .{ .code = 0x0000005c, .bits = 7 }, // 58
    .{ .code = 0x000000fb, .bits = 8 }, // 59
    .{ .code = 0x00007ffc, .bits = 15 }, // 60
    .{ .code = 0x00000020, .bits = 6 }, // 61
    .{ .code = 0x00000ffb, .bits = 12 }, // 62
    .{ .code = 0x000003fc, .bits = 10 }, // 63
    .{ .code = 0x00001ffa, .bits = 13 }, // 64
    .{ .code = 0x00000021, .bits = 6 }, // 65
    .{ .code = 0x0000005d, .bits = 7 }, // 66
    .{ .code = 0x0000005e, .bits = 7 }, // 67
    .{ .code = 0x0000005f, .bits = 7 }, // 68
    .{ .code = 0x00000060, .bits = 7 }, // 69
    .{ .code = 0x00000061, .bits = 7 }, // 70
    .{ .code = 0x00000062, .bits = 7 }, // 71
    .{ .code = 0x00000063, .bits = 7 }, // 72
    .{ .code = 0x00000064, .bits = 7 }, // 73
    .{ .code = 0x00000065, .bits = 7 }, // 74
    .{ .code = 0x00000066, .bits = 7 }, // 75
    .{ .code = 0x00000067, .bits = 7 }, // 76
    .{ .code = 0x00000068, .bits = 7 }, // 77
    .{ .code = 0x00000069, .bits = 7 }, // 78
    .{ .code = 0x0000006a, .bits = 7 }, // 79
    .{ .code = 0x0000006b, .bits = 7 }, // 80
    .{ .code = 0x0000006c, .bits = 7 }, // 81
    .{ .code = 0x0000006d, .bits = 7 }, // 82
    .{ .code = 0x0000006e, .bits = 7 }, // 83
    .{ .code = 0x0000006f, .bits = 7 }, // 84
    .{ .code = 0x00000070, .bits = 7 }, // 85
    .{ .code = 0x00000071, .bits = 7 }, // 86
    .{ .code = 0x00000072, .bits = 7 }, // 87
    .{ .code = 0x000000fc, .bits = 8 }, // 88
    .{ .code = 0x00000073, .bits = 7 }, // 89
    .{ .code = 0x000000fd, .bits = 8 }, // 90
    .{ .code = 0x00001ffb, .bits = 13 }, // 91
    .{ .code = 0x0007fff0, .bits = 19 }, // 92
    .{ .code = 0x00001ffc, .bits = 13 }, // 93
    .{ .code = 0x00003ffc, .bits = 14 }, // 94
    .{ .code = 0x00000022, .bits = 6 }, // 95
    .{ .code = 0x00007ffd, .bits = 15 }, // 96
    .{ .code = 0x00000003, .bits = 5 }, // 97
    .{ .code = 0x00000023, .bits = 6 }, // 98
    .{ .code = 0x00000004, .bits = 5 }, // 99
    .{ .code = 0x00000024, .bits = 6 }, // 100
    .{ .code = 0x00000005, .bits = 5 }, // 101
    .{ .code = 0x00000025, .bits = 6 }, // 102
    .{ .code = 0x00000026, .bits = 6 }, // 103
    .{ .code = 0x00000027, .bits = 6 }, // 104
    .{ .code = 0x00000006, .bits = 5 }, // 105
    .{ .code = 0x00000074, .bits = 7 }, // 106
    .{ .code = 0x00000075, .bits = 7 }, // 107
    .{ .code = 0x00000028, .bits = 6 }, // 108
    .{ .code = 0x00000029, .bits = 6 }, // 109
    .{ .code = 0x0000002a, .bits = 6 }, // 110
    .{ .code = 0x00000007, .bits = 5 }, // 111
    .{ .code = 0x0000002b, .bits = 6 }, // 112
    .{ .code = 0x00000076, .bits = 7 }, // 113
    .{ .code = 0x0000002c, .bits = 6 }, // 114
    .{ .code = 0x00000008, .bits = 5 }, // 115
    .{ .code = 0x00000009, .bits = 5 }, // 116
    .{ .code = 0x0000002d, .bits = 6 }, // 117
    .{ .code = 0x00000077, .bits = 7 }, // 118
    .{ .code = 0x00000078, .bits = 7 }, // 119
    .{ .code = 0x00000079, .bits = 7 }, // 120
    .{ .code = 0x0000007a, .bits = 7 }, // 121
    .{ .code = 0x0000007b, .bits = 7 }, // 122
    .{ .code = 0x00007ffe, .bits = 15 }, // 123
    .{ .code = 0x000007fc, .bits = 11 }, // 124
    .{ .code = 0x00003ffd, .bits = 14 }, // 125
    .{ .code = 0x00001ffd, .bits = 13 }, // 126
    .{ .code = 0x0ffffffc, .bits = 28 }, // 127
    .{ .code = 0x000fffe6, .bits = 20 }, // 128
    .{ .code = 0x003fffd2, .bits = 22 }, // 129
    .{ .code = 0x000fffe7, .bits = 20 }, // 130
    .{ .code = 0x000fffe8, .bits = 20 }, // 131
    .{ .code = 0x003fffd3, .bits = 22 }, // 132
    .{ .code = 0x003fffd4, .bits = 22 }, // 133
    .{ .code = 0x003fffd5, .bits = 22 }, // 134
    .{ .code = 0x007fffd9, .bits = 23 }, // 135
    .{ .code = 0x003fffd6, .bits = 22 }, // 136
    .{ .code = 0x007fffda, .bits = 23 }, // 137
    .{ .code = 0x007fffdb, .bits = 23 }, // 138
    .{ .code = 0x007fffdc, .bits = 23 }, // 139
    .{ .code = 0x007fffdd, .bits = 23 }, // 140
    .{ .code = 0x007fffde, .bits = 23 }, // 141
    .{ .code = 0x00ffffeb, .bits = 24 }, // 142
    .{ .code = 0x007fffdf, .bits = 23 }, // 143
    .{ .code = 0x00ffffec, .bits = 24 }, // 144
    .{ .code = 0x00ffffed, .bits = 24 }, // 145
    .{ .code = 0x003fffd7, .bits = 22 }, // 146
    .{ .code = 0x007fffe0, .bits = 23 }, // 147
    .{ .code = 0x00ffffee, .bits = 24 }, // 148
    .{ .code = 0x007fffe1, .bits = 23 }, // 149
    .{ .code = 0x007fffe2, .bits = 23 }, // 150
    .{ .code = 0x007fffe3, .bits = 23 }, // 151
    .{ .code = 0x007fffe4, .bits = 23 }, // 152
    .{ .code = 0x001fffdc, .bits = 21 }, // 153
    .{ .code = 0x003fffd8, .bits = 22 }, // 154
    .{ .code = 0x007fffe5, .bits = 23 }, // 155
    .{ .code = 0x003fffd9, .bits = 22 }, // 156
    .{ .code = 0x007fffe6, .bits = 23 }, // 157
    .{ .code = 0x007fffe7, .bits = 23 }, // 158
    .{ .code = 0x00ffffef, .bits = 24 }, // 159
    .{ .code = 0x003fffda, .bits = 22 }, // 160
    .{ .code = 0x001fffdd, .bits = 21 }, // 161
    .{ .code = 0x000fffe9, .bits = 20 }, // 162
    .{ .code = 0x003fffdb, .bits = 22 }, // 163
    .{ .code = 0x003fffdc, .bits = 22 }, // 164
    .{ .code = 0x007fffe8, .bits = 23 }, // 165
    .{ .code = 0x007fffe9, .bits = 23 }, // 166
    .{ .code = 0x001fffde, .bits = 21 }, // 167
    .{ .code = 0x007fffea, .bits = 23 }, // 168
    .{ .code = 0x003fffdd, .bits = 22 }, // 169
    .{ .code = 0x003fffde, .bits = 22 }, // 170
    .{ .code = 0x00fffff0, .bits = 24 }, // 171
    .{ .code = 0x001fffdf, .bits = 21 }, // 172
    .{ .code = 0x003fffdf, .bits = 22 }, // 173
    .{ .code = 0x007fffeb, .bits = 23 }, // 174
    .{ .code = 0x007fffec, .bits = 23 }, // 175
    .{ .code = 0x001fffe0, .bits = 21 }, // 176
    .{ .code = 0x001fffe1, .bits = 21 }, // 177
    .{ .code = 0x003fffe0, .bits = 22 }, // 178
    .{ .code = 0x001fffe2, .bits = 21 }, // 179
    .{ .code = 0x007fffed, .bits = 23 }, // 180
    .{ .code = 0x003fffe1, .bits = 22 }, // 181
    .{ .code = 0x007fffee, .bits = 23 }, // 182
    .{ .code = 0x007fffef, .bits = 23 }, // 183
    .{ .code = 0x000fffea, .bits = 20 }, // 184
    .{ .code = 0x003fffe2, .bits = 22 }, // 185
    .{ .code = 0x003fffe3, .bits = 22 }, // 186
    .{ .code = 0x003fffe4, .bits = 22 }, // 187
    .{ .code = 0x007ffff0, .bits = 23 }, // 188
    .{ .code = 0x003fffe5, .bits = 22 }, // 189
    .{ .code = 0x003fffe6, .bits = 22 }, // 190
    .{ .code = 0x007ffff1, .bits = 23 }, // 191
    .{ .code = 0x03ffffe0, .bits = 26 }, // 192
    .{ .code = 0x03ffffe1, .bits = 26 }, // 193
    .{ .code = 0x000fffeb, .bits = 20 }, // 194
    .{ .code = 0x0007fff1, .bits = 19 }, // 195
    .{ .code = 0x003fffe7, .bits = 22 }, // 196
    .{ .code = 0x007ffff2, .bits = 23 }, // 197
    .{ .code = 0x003fffe8, .bits = 22 }, // 198
    .{ .code = 0x01ffffec, .bits = 25 }, // 199
    .{ .code = 0x03ffffe2, .bits = 26 }, // 200
    .{ .code = 0x03ffffe3, .bits = 26 }, // 201
    .{ .code = 0x03ffffe4, .bits = 26 }, // 202
    .{ .code = 0x07ffffde, .bits = 27 }, // 203
    .{ .code = 0x07ffffdf, .bits = 27 }, // 204
    .{ .code = 0x03ffffe5, .bits = 26 }, // 205
    .{ .code = 0x00fffff1, .bits = 24 }, // 206
    .{ .code = 0x01ffffed, .bits = 25 }, // 207
    .{ .code = 0x0007fff2, .bits = 19 }, // 208
    .{ .code = 0x001fffe3, .bits = 21 }, // 209
    .{ .code = 0x03ffffe6, .bits = 26 }, // 210
    .{ .code = 0x07ffffe0, .bits = 27 }, // 211
    .{ .code = 0x07ffffe1, .bits = 27 }, // 212
    .{ .code = 0x03ffffe7, .bits = 26 }, // 213
    .{ .code = 0x07ffffe2, .bits = 27 }, // 214
    .{ .code = 0x00fffff2, .bits = 24 }, // 215
    .{ .code = 0x001fffe4, .bits = 21 }, // 216
    .{ .code = 0x001fffe5, .bits = 21 }, // 217
    .{ .code = 0x03ffffe8, .bits = 26 }, // 218
    .{ .code = 0x03ffffe9, .bits = 26 }, // 219
    .{ .code = 0x0ffffffd, .bits = 28 }, // 220
    .{ .code = 0x07ffffe3, .bits = 27 }, // 221
    .{ .code = 0x07ffffe4, .bits = 27 }, // 222
    .{ .code = 0x07ffffe5, .bits = 27 }, // 223
    .{ .code = 0x000fffec, .bits = 20 }, // 224
    .{ .code = 0x00fffff3, .bits = 24 }, // 225
    .{ .code = 0x000fffed, .bits = 20 }, // 226
    .{ .code = 0x001fffe6, .bits = 21 }, // 227
    .{ .code = 0x003fffe9, .bits = 22 }, // 228
    .{ .code = 0x001fffe7, .bits = 21 }, // 229
    .{ .code = 0x001fffe8, .bits = 21 }, // 230
    .{ .code = 0x007ffff3, .bits = 23 }, // 231
    .{ .code = 0x003fffea, .bits = 22 }, // 232
    .{ .code = 0x003fffeb, .bits = 22 }, // 233
    .{ .code = 0x01ffffee, .bits = 25 }, // 234
    .{ .code = 0x01ffffef, .bits = 25 }, // 235
    .{ .code = 0x00fffff4, .bits = 24 }, // 236
    .{ .code = 0x00fffff5, .bits = 24 }, // 237
    .{ .code = 0x03ffffea, .bits = 26 }, // 238
    .{ .code = 0x007ffff4, .bits = 23 }, // 239
    .{ .code = 0x03ffffeb, .bits = 26 }, // 240
    .{ .code = 0x07ffffe6, .bits = 27 }, // 241
    .{ .code = 0x03ffffec, .bits = 26 }, // 242
    .{ .code = 0x03ffffed, .bits = 26 }, // 243
    .{ .code = 0x07ffffe7, .bits = 27 }, // 244
    .{ .code = 0x07ffffe8, .bits = 27 }, // 245
    .{ .code = 0x07ffffe9, .bits = 27 }, // 246
    .{ .code = 0x07ffffea, .bits = 27 }, // 247
    .{ .code = 0x07ffffeb, .bits = 27 }, // 248
    .{ .code = 0x0ffffffe, .bits = 28 }, // 249
    .{ .code = 0x07ffffec, .bits = 27 }, // 250
    .{ .code = 0x07ffffed, .bits = 27 }, // 251
    .{ .code = 0x07ffffee, .bits = 27 }, // 252
    .{ .code = 0x07ffffef, .bits = 27 }, // 253
    .{ .code = 0x07fffff0, .bits = 27 }, // 254
    .{ .code = 0x03ffffee, .bits = 26 }, // 255
    .{ .code = 0x3fffffff, .bits = 30 }, // 256 (EOS)
};

const TrieNode = struct {
    children: [2]u16 = .{ 0, 0 },
    symbol: i16 = -1,
};

const HUFFMAN_TRIE = blk: {
    @setEvalBranchQuota(100_000);
    // 257 leaves -> 513 total binary trie nodes.
    var nodes: [515]TrieNode = [_]TrieNode{.{}} ** 515;
    var next_idx: u16 = 1;
    for (HUFFMAN_TABLE, 0..) |entry, sym| {
        var cur: u16 = 0;
        var b: u6 = entry.bits;
        while (b > 0) {
            b -= 1;
            const shift: u5 = @intCast(b);
            const bit: u1 = @intCast((entry.code >> shift) & 1);
            if (nodes[cur].children[bit] == 0) {
                nodes[cur].children[bit] = next_idx;
                next_idx += 1;
            }
            cur = nodes[cur].children[bit];
        }
        nodes[cur].symbol = @intCast(sym);
    }
    break :blk nodes;
};

/// Returns the exact byte length of `input` when encoded with RFC 7541 Huffman coding.
pub fn huffmanEncodedLen(input: []const u8) usize {
    var total_bits: usize = 0;
    for (input) |b| {
        total_bits += HUFFMAN_TABLE[b].bits;
    }
    return (total_bits + 7) / 8;
}

/// Encodes `input` using RFC 7541 Appendix B Huffman coding, padding trailing bits with `1`s.
pub fn huffmanEncode(allocator: std.mem.Allocator, input: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try huffmanEncodeAppend(&out, allocator, input);
    return try out.toOwnedSlice(allocator);
}

pub fn huffmanEncodeAppend(out: *std.ArrayList(u8), allocator: std.mem.Allocator, input: []const u8) !void {
    const out_len = huffmanEncodedLen(input);
    try out.ensureUnusedCapacity(allocator, out_len);

    var acc: u64 = 0;
    var acc_bits: u7 = 0;
    for (input) |b| {
        const entry = HUFFMAN_TABLE[b];
        acc = (acc << entry.bits) | entry.code;
        acc_bits += entry.bits;
        while (acc_bits >= 8) {
            acc_bits -= 8;
            const shift: u6 = @intCast(acc_bits);
            const byte_val: u8 = @intCast((acc >> shift) & 0xFF);
            out.appendAssumeCapacity(byte_val);
        }
    }
    if (acc_bits > 0) {
        const pad_bits: u6 = @intCast(8 - acc_bits);
        const pad_mask: u64 = (@as(u64, 1) << pad_bits) - 1;
        const byte_val: u8 = @intCast(((acc << pad_bits) | pad_mask) & 0xFF);
        out.appendAssumeCapacity(byte_val);
    }
}

/// Decodes an RFC 7541 Huffman-encoded byte slice, strictly validating EOS padding rules.
pub fn huffmanDecode(allocator: std.mem.Allocator, encoded: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var cur: u16 = 0;
    var pending_bits: u8 = 0;
    var all_ones_since_boundary: bool = true;

    for (encoded) |byte| {
        var bit_idx: u4 = 8;
        while (bit_idx > 0) {
            bit_idx -= 1;
            const shift: u3 = @intCast(bit_idx);
            const bit: u1 = @intCast((byte >> shift) & 1);
            if (bit == 0) all_ones_since_boundary = false;
            pending_bits += 1;

            const next = HUFFMAN_TRIE[cur].children[bit];
            if (next == 0) return error.InvalidHuffmanCode;
            const sym = HUFFMAN_TRIE[next].symbol;
            if (sym >= 0) {
                if (sym == 256) return error.InvalidHuffmanEos;
                try out.append(allocator, @intCast(sym));
                cur = 0;
                pending_bits = 0;
                all_ones_since_boundary = true;
            } else {
                cur = next;
            }
        }
    }

    if (pending_bits > 7 or !all_ones_since_boundary) {
        return error.InvalidHuffmanPadding;
    }
    return try out.toOwnedSlice(allocator);
}

/// Encodes an HPACK prefix integer (`1 <= prefix_bits <= 8`), OR'ing `first_byte_mask`
/// into the high bits of the leading byte.
pub fn encodeInt(
    out: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    value: usize,
    comptime prefix_bits: u4,
    first_byte_mask: u8,
) !void {
    comptime {
        std.debug.assert(prefix_bits >= 1 and prefix_bits <= 8);
    }
    const max_prefix: usize = (@as(usize, 1) << prefix_bits) - 1;
    if (value < max_prefix) {
        try out.append(allocator, first_byte_mask | @as(u8, @intCast(value)));
        return;
    }
    try out.append(allocator, first_byte_mask | @as(u8, @intCast(max_prefix)));
    var rem = value - max_prefix;
    while (rem >= 128) {
        try out.append(allocator, @as(u8, @intCast((rem & 0x7F) | 0x80)));
        rem >>= 7;
    }
    try out.append(allocator, @as(u8, @intCast(rem)));
}

/// Decodes an HPACK prefix integer starting at `buf[offset.*]` and advances `offset.*`.
pub fn decodeInt(buf: []const u8, offset: *usize, comptime prefix_bits: u4) !usize {
    comptime {
        std.debug.assert(prefix_bits >= 1 and prefix_bits <= 8);
    }
    if (offset.* >= buf.len) return error.UnexpectedEndOfHpack;
    const max_prefix: usize = (@as(usize, 1) << prefix_bits) - 1;
    const first = buf[offset.*] & @as(u8, @intCast(max_prefix));
    offset.* += 1;
    if (first < max_prefix) return first;

    var result: usize = max_prefix;
    var shift: u6 = 0;
    while (true) {
        if (offset.* >= buf.len) return error.UnexpectedEndOfHpack;
        const b = buf[offset.*];
        offset.* += 1;
        if (shift >= 56) return error.HpackIntegerOverflow;
        const addend = std.math.shlExact(usize, @as(usize, b & 0x7F), shift) catch return error.HpackIntegerOverflow;
        result = std.math.add(usize, result, addend) catch return error.HpackIntegerOverflow;
        if ((b & 0x80) == 0) return result;
        shift += 7;
    }
}

fn decodeString(allocator: std.mem.Allocator, buf: []const u8, offset: *usize) ![]u8 {
    if (offset.* >= buf.len) return error.UnexpectedEndOfHpack;
    const is_huffman = (buf[offset.*] & 0x80) != 0;
    const str_len = try decodeInt(buf, offset, 7);
    if (str_len > buf.len - offset.*) return error.UnexpectedEndOfHpack;
    const raw = buf[offset.* .. offset.* + str_len];
    offset.* += str_len;
    if (is_huffman) {
        return try huffmanDecode(allocator, raw);
    }
    return try allocator.dupe(u8, raw);
}

fn encodeString(
    out: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    str: []const u8,
    use_huffman: bool,
) !void {
    if (use_huffman and str.len > 0) {
        const huff_len = huffmanEncodedLen(str);
        if (huff_len < str.len) {
            try encodeInt(out, allocator, huff_len, 7, 0x80);
            try huffmanEncodeAppend(out, allocator, str);
            return;
        }
    }
    try encodeInt(out, allocator, str.len, 7, 0x00);
    try out.appendSlice(allocator, str);
}

/// RFC 7541 Dynamic Table shared structure (`entries[entries.len - 1]` is newest = index `62`).
const DynamicTable = struct {
    allocator: std.mem.Allocator,
    entries: std.ArrayList(OwnedHeaderField) = .empty,
    current_size: usize = 0,
    max_size: usize = 4096,
    protocol_max_size: usize = 4096,

    fn init(allocator: std.mem.Allocator, max_size: usize) DynamicTable {
        return .{
            .allocator = allocator,
            .max_size = max_size,
            .protocol_max_size = max_size,
        };
    }

    fn deinit(self: *DynamicTable) void {
        for (self.entries.items) |e| e.deinit(self.allocator);
        self.entries.deinit(self.allocator);
        self.current_size = 0;
    }

    fn clear(self: *DynamicTable) void {
        for (self.entries.items) |e| e.deinit(self.allocator);
        self.entries.clearRetainingCapacity();
        self.current_size = 0;
    }

    fn evictToFit(self: *DynamicTable, target_size: usize) void {
        while (self.current_size > target_size and self.entries.items.len > 0) {
            const oldest = self.entries.orderedRemove(0);
            self.current_size -= oldest.entrySize();
            oldest.deinit(self.allocator);
        }
    }

    fn setMaxSize(self: *DynamicTable, new_max: usize) !void {
        if (new_max > self.protocol_max_size) return error.InvalidDynamicTableSizeUpdate;
        self.max_size = new_max;
        self.evictToFit(new_max);
    }

    fn setProtocolMaxSize(self: *DynamicTable, proto_max: usize) void {
        self.protocol_max_size = proto_max;
        if (self.max_size > proto_max) {
            self.max_size = proto_max;
            self.evictToFit(proto_max);
        }
    }

    fn insert(self: *DynamicTable, name: []const u8, value: []const u8) !void {
        const entry_sz = name.len + value.len + 32;
        if (entry_sz > self.max_size) {
            self.clear();
            return;
        }
        self.evictToFit(self.max_size - entry_sz);
        const n = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(n);
        const v = try self.allocator.dupe(u8, value);
        errdefer self.allocator.free(v);
        try self.entries.append(self.allocator, .{ .name = n, .value = v });
        self.current_size += entry_sz;
    }

    fn getByHpackIndex(self: *const DynamicTable, hpack_idx: usize) ?HeaderField {
        if (hpack_idx == 0) return null;
        if (hpack_idx <= STATIC_TABLE.len) {
            return STATIC_TABLE[hpack_idx - 1];
        }
        const dyn_offset = hpack_idx - STATIC_TABLE.len - 1;
        if (dyn_offset >= self.entries.items.len) return null;
        const item = self.entries.items[self.entries.items.len - 1 - dyn_offset];
        return .{ .name = item.name, .value = item.value };
    }
};

/// RFC 7541 HPACK Decoder.
pub const HpackDecoder = struct {
    dynamic: DynamicTable,

    pub fn init(allocator: std.mem.Allocator, max_dynamic_size: usize) HpackDecoder {
        return .{ .dynamic = DynamicTable.init(allocator, max_dynamic_size) };
    }

    pub fn deinit(self: *HpackDecoder) void {
        self.dynamic.deinit();
    }

    pub fn setProtocolMaxTableSize(self: *HpackDecoder, proto_max: usize) void {
        self.dynamic.setProtocolMaxSize(proto_max);
    }

    /// Decodes a complete HTTP/2 header block (after reassembling any `CONTINUATION` frames)
    /// into an owned slice of `OwnedHeaderField` allocated with `allocator`.
    pub fn decode(self: *HpackDecoder, allocator: std.mem.Allocator, block: []const u8) ![]OwnedHeaderField {
        var out: std.ArrayList(OwnedHeaderField) = .empty;
        errdefer {
            for (out.items) |e| e.deinit(allocator);
            out.deinit(allocator);
        }

        var offset: usize = 0;
        var allow_size_update = true;

        while (offset < block.len) {
            const b = block[offset];
            if ((b & 0x80) != 0) {
                // 6.1 Indexed Header Field Representation (1xxxxxxx)
                allow_size_update = false;
                const idx = try decodeInt(block, &offset, 7);
                const entry = self.dynamic.getByHpackIndex(idx) orelse return error.InvalidHpackIndex;
                const n = try allocator.dupe(u8, entry.name);
                errdefer allocator.free(n);
                const v = try allocator.dupe(u8, entry.value);
                errdefer allocator.free(v);
                try out.append(allocator, .{ .name = n, .value = v });
            } else if ((b & 0x40) != 0) {
                // 6.2.1 Literal Header Field with Incremental Indexing (01xxxxxx)
                allow_size_update = false;
                const name_idx = try decodeInt(block, &offset, 6);
                // Duplicate `name` BEFORE inserting into dynamic table in case `insert` evicts `name_idx`!
                const name_owned: []u8 = if (name_idx > 0) blk: {
                    const entry = self.dynamic.getByHpackIndex(name_idx) orelse return error.InvalidHpackIndex;
                    break :blk try allocator.dupe(u8, entry.name);
                } else try decodeString(allocator, block, &offset);
                errdefer allocator.free(name_owned);

                const val_owned = try decodeString(allocator, block, &offset);
                errdefer allocator.free(val_owned);

                try self.dynamic.insert(name_owned, val_owned);
                try out.append(allocator, .{ .name = name_owned, .value = val_owned });
            } else if ((b & 0x20) != 0) {
                // 6.3 Dynamic Table Size Update (001xxxxx)
                if (!allow_size_update) return error.UnexpectedDynamicTableSizeUpdate;
                const new_size = try decodeInt(block, &offset, 5);
                try self.dynamic.setMaxSize(new_size);
            } else {
                // 6.2.2 / 6.2.3 Literal Header Field without Indexing (0000xxxx) or Never Indexed (0001xxxx)
                allow_size_update = false;
                const name_idx = try decodeInt(block, &offset, 4);
                const name_owned: []u8 = if (name_idx > 0) blk: {
                    const entry = self.dynamic.getByHpackIndex(name_idx) orelse return error.InvalidHpackIndex;
                    break :blk try allocator.dupe(u8, entry.name);
                } else try decodeString(allocator, block, &offset);
                errdefer allocator.free(name_owned);

                const val_owned = try decodeString(allocator, block, &offset);
                errdefer allocator.free(val_owned);

                try out.append(allocator, .{ .name = name_owned, .value = val_owned });
            }
        }

        return try out.toOwnedSlice(allocator);
    }
};

/// RFC 7541 HPACK Encoder supporting static + dynamic table indexing and Huffman coding.
pub const HpackEncoder = struct {
    dynamic: DynamicTable,
    use_huffman: bool = true,
    pending_min_size_update: ?usize = null,
    pending_final_size_update: ?usize = null,

    pub fn init(allocator: std.mem.Allocator, max_dynamic_size: usize) HpackEncoder {
        return .{ .dynamic = DynamicTable.init(allocator, max_dynamic_size) };
    }

    pub fn deinit(self: *HpackEncoder) void {
        self.dynamic.deinit();
    }

    /// Updates the encoder's dynamic table size after receiving peer `SETTINGS_HEADER_TABLE_SIZE`.
    pub fn updateMaxTableSize(self: *HpackEncoder, peer_max_size: usize) void {
        const capped = @min(peer_max_size, 4096);
        self.dynamic.setProtocolMaxSize(peer_max_size);
        self.dynamic.setMaxSize(capped) catch {};
        if (self.pending_min_size_update) |prev_min| {
            self.pending_min_size_update = @min(prev_min, capped);
        } else {
            self.pending_min_size_update = capped;
        }
        self.pending_final_size_update = capped;
    }

    const MatchResult = struct {
        exact_index: ?usize = null,
        name_index: ?usize = null,
    };

    fn findMatch(self: *const HpackEncoder, name: []const u8, value: []const u8) MatchResult {
        var name_idx: ?usize = null;
        for (STATIC_TABLE, 1..) |entry, idx| {
            if (std.mem.eql(u8, entry.name, name)) {
                if (name_idx == null) name_idx = idx;
                if (std.mem.eql(u8, entry.value, value)) {
                    return .{ .exact_index = idx, .name_index = idx };
                }
            }
        }
        // Dynamic table: newest is at `entries.len - 1` -> HPACK index `62`.
        var i: usize = self.dynamic.entries.items.len;
        var dyn_offset: usize = 0;
        while (i > 0) : (dyn_offset += 1) {
            i -= 1;
            const entry = self.dynamic.entries.items[i];
            const hpack_idx = STATIC_TABLE.len + 1 + dyn_offset;
            if (std.mem.eql(u8, entry.name, name)) {
                if (name_idx == null) name_idx = hpack_idx;
                if (std.mem.eql(u8, entry.value, value)) {
                    return .{ .exact_index = hpack_idx, .name_index = hpack_idx };
                }
            }
        }
        return .{ .exact_index = null, .name_index = name_idx };
    }

    fn shouldNeverIndex(name: []const u8) bool {
        return std.ascii.eqlIgnoreCase(name, "authorization") or
            std.ascii.eqlIgnoreCase(name, "cookie") or
            std.ascii.eqlIgnoreCase(name, "set-cookie") or
            std.ascii.eqlIgnoreCase(name, "proxy-authorization");
    }

    /// Encodes `headers` into a newly allocated HPACK header block.
    pub fn encode(self: *HpackEncoder, allocator: std.mem.Allocator, headers: []const HeaderField) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);

        if (self.pending_final_size_update) |final_sz| {
            if (self.pending_min_size_update) |min_sz| {
                if (min_sz < final_sz) {
                    try encodeInt(&out, allocator, min_sz, 5, 0x20);
                }
            }
            try encodeInt(&out, allocator, final_sz, 5, 0x20);
            self.pending_min_size_update = null;
            self.pending_final_size_update = null;
        }

        for (headers) |h| {
            var lower_stack: [128]u8 = undefined;
            var lower_heap: ?[]u8 = null;
            defer if (lower_heap) |lh| allocator.free(lh);

            const lower_name: []const u8 = if (h.name.len <= lower_stack.len) blk: {
                for (h.name, 0..) |ch, idx| lower_stack[idx] = std.ascii.toLower(ch);
                break :blk lower_stack[0..h.name.len];
            } else blk: {
                const lh = try allocator.alloc(u8, h.name.len);
                for (h.name, 0..) |ch, idx| lh[idx] = std.ascii.toLower(ch);
                lower_heap = lh;
                break :blk lh;
            };

            const match = self.findMatch(lower_name, h.value);
            if (match.exact_index) |exact_idx| {
                try encodeInt(&out, allocator, exact_idx, 7, 0x80);
                continue;
            }

            if (shouldNeverIndex(lower_name)) {
                // Never indexed (`0001xxxx`)
                try encodeInt(&out, allocator, match.name_index orelse 0, 4, 0x10);
                if (match.name_index == null) {
                    try encodeString(&out, allocator, lower_name, self.use_huffman);
                }
                try encodeString(&out, allocator, h.value, self.use_huffman);
            } else if (lower_name.len + h.value.len + 32 <= self.dynamic.max_size / 2) {
                // Incremental indexing (`01xxxxxx`)
                try encodeInt(&out, allocator, match.name_index orelse 0, 6, 0x40);
                if (match.name_index == null) {
                    try encodeString(&out, allocator, lower_name, self.use_huffman);
                }
                try encodeString(&out, allocator, h.value, self.use_huffman);
                try self.dynamic.insert(lower_name, h.value);
            } else {
                // Without indexing (`0000xxxx`) for large one-off values like skir-timeout / large payloads
                try encodeInt(&out, allocator, match.name_index orelse 0, 4, 0x00);
                if (match.name_index == null) {
                    try encodeString(&out, allocator, lower_name, self.use_huffman);
                }
                try encodeString(&out, allocator, h.value, self.use_huffman);
            }
        }

        return try out.toOwnedSlice(allocator);
    }
};

test "HPACK RFC 7541 Huffman, integer coder, static/dynamic table, eviction, and RFC C.4 test vectors" {
    const alloc = std.testing.allocator;

    // 1. RFC 7541 C.4.1 Huffman vector: "www.example.com" -> f1e3 c2e5 f23a 6ba0 ab90 f4ff
    const huff_www = try huffmanEncode(alloc, "www.example.com");
    defer alloc.free(huff_www);
    try std.testing.expectEqualSlices(
        u8,
        &[_]u8{ 0xf1, 0xe3, 0xc2, 0xe5, 0xf2, 0x3a, 0x6b, 0xa0, 0xab, 0x90, 0xf4, 0xff },
        huff_www,
    );
    const unhuff_www = try huffmanDecode(alloc, huff_www);
    defer alloc.free(unhuff_www);
    try std.testing.expectEqualStrings("www.example.com", unhuff_www);

    // All 256 byte values round-trip through Huffman encoder/decoder:
    var all_bytes: [256]u8 = undefined;
    for (0..256) |i| all_bytes[i] = @intCast(i);
    const enc_all = try huffmanEncode(alloc, &all_bytes);
    defer alloc.free(enc_all);
    const dec_all = try huffmanDecode(alloc, enc_all);
    defer alloc.free(dec_all);
    try std.testing.expectEqualSlices(u8, &all_bytes, dec_all);

    // Invalid Huffman zero-padding rejected:
    try std.testing.expectError(error.InvalidHuffmanPadding, huffmanDecode(alloc, &[_]u8{0x00})); // '0' (5 bits) + 000 padding!

    // 2. Full encoder <-> decoder round-trip with small dynamic table forcing eviction + size update
    var enc = HpackEncoder.init(alloc, 256);
    defer enc.deinit();
    var dec = HpackDecoder.init(alloc, 256);
    defer dec.deinit();

    enc.updateMaxTableSize(128);

    for (0..6) |round| {
        const dyn_val = try std.fmt.allocPrint(alloc, "val-{d}-padding-to-evict", .{round});
        defer alloc.free(dyn_val);

        const req_hdrs = [_]HeaderField{
            .{ .name = ":method", .value = "POST" },
            .{ .name = ":scheme", .value = "http" },
            .{ .name = ":path", .value = "/myapi/Echo:500" },
            .{ .name = "content-type", .value = "application/skir" },
            .{ .name = "authorization", .value = "Bearer top-secret" },
            .{ .name = "x-round", .value = dyn_val },
        };

        const block = try enc.encode(alloc, &req_hdrs);
        defer alloc.free(block);

        const decoded = try dec.decode(alloc, block);
        defer {
            for (decoded) |d| d.deinit(alloc);
            alloc.free(decoded);
        }

        try std.testing.expectEqual(req_hdrs.len, decoded.len);
        for (req_hdrs, decoded) |expected, actual| {
            try std.testing.expectEqualStrings(expected.name, actual.name);
            try std.testing.expectEqualStrings(expected.value, actual.value);
        }
    }
}
