// Why: legacy PostgreSQL servers may request AuthenticationMD5Password (code 5)
// even though modern servers default to SCRAM-SHA-256; std.hash intentionally
// omits MD5, so pg implements a compact, pure-Mk RFC 1321 MD5 for auth only.
//
// What: Md5Sum (RFC 1321) and PgMd5Password formatting
// `"md5" + hex(md5(hex(md5(password + user)) + salt4))`.
//
// How: single-pass 64-byte block compression with compile-time shift and sine
// constant tables, zero unsafe, zero heap allocation for digest computation.

import std.crypto
import std.encoding

const Md5S: [64]u32 = [
    7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22,
    5, 9, 14, 20, 5, 9, 14, 20, 5, 9, 14, 20, 5, 9, 14, 20,
    4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23,
    6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21,
]

const Md5K: [64]u32 = [
    0xd76aa478, 0xe8c7b756, 0x242070db, 0xc1bdceee,
    0xf57c0faf, 0x4787c62a, 0xa8304613, 0xfd469501,
    0x698098d8, 0x8b44f7af, 0xffff5bb1, 0x895cd7be,
    0x6b901122, 0xfd987193, 0xa679438e, 0x49b40821,
    0xf61e2562, 0xc040b340, 0x265e5a51, 0xe9b6c7aa,
    0xd62f105d, 0x02441453, 0xd8a1e681, 0xe7d3fbc8,
    0x21e1cde6, 0xc33707d6, 0xf4d50d87, 0x455a14ed,
    0xa9e3e905, 0xfcefa3f8, 0x676f02d9, 0x8d2a4c8a,
    0xfffa3942, 0x8771f681, 0x6d9d6122, 0xfde5380c,
    0xa4beea44, 0x4bdecfa9, 0xf6bb4b60, 0xbebfbc70,
    0x289b7ec6, 0xeaa127fa, 0xd4ef3085, 0x04881d05,
    0xd9d4d039, 0xe6db99e5, 0x1fa27cf8, 0xc4ac5665,
    0xf4292244, 0x432aff97, 0xab9423a7, 0xfc93a039,
    0x655b59c3, 0x8f0ccc92, 0xffeff47d, 0x85845dd1,
    0x6fa87e4f, 0xfe2ce6e0, 0xa3014314, 0x4e0811a1,
    0xf7537e82, 0xbd3af235, 0x2ad7d2bb, 0xeb86d391,
]

// Md5Rotl rotates x left by c bits (0 < c < 32).
Md5Rotl(x: u32, c: u32): u32 {
    return (x << c) | (x >> (32 - c))
}

// Md5GetLe32 decodes a little-endian u32 from b[off..off+4].
Md5GetLe32(b: []u8, off: int): u32 {
    return u32(b[off]) | (u32(b[off + 1]) << 8) | (u32(b[off + 2]) << 16) | (u32(b[off + 3]) << 24)
}

// Md5PutLe32 encodes v as little-endian at out[off..off+4].
Md5PutLe32(out: mut []u8, off: int, v: u32) {
    out[off] = Trunc[u8](v)
    out[off + 1] = Trunc[u8](v >> 8)
    out[off + 2] = Trunc[u8](v >> 16)
    out[off + 3] = Trunc[u8](v >> 24)
}

// Md5Block compresses one 64-byte block into the 4-word state h.
Md5Block(h: mut [4]u32, blk: []u8) {
    var m: [16]u32 = [0; 16]
    for i in 0..16 {
        m[i] = Md5GetLe32(blk, i * 4)
    }
    var a := h[0]
    var b := h[1]
    var c := h[2]
    var d := h[3]
    for i in 0..64 {
        var f: u32 = 0
        var g := 0
        if i < 16 {
            f = (b & c) | ((~b) & d)
            g = i
        } else if i < 32 {
            f = (d & b) | ((~d) & c)
            g = (5 * i + 1) & 15
        } else if i < 48 {
            f = b ^ c ^ d
            g = (3 * i + 5) & 15
        } else {
            f = c ^ (b | (~d))
            g = (7 * i) & 15
        }
        tmp := d
        d = c
        c = b
        b = b +% Md5Rotl(a +% f +% Md5K[i] +% m[g], Md5S[i])
        a = tmp
    }
    h[0] = h[0] +% a
    h[1] = h[1] +% b
    h[2] = h[2] +% c
    h[3] = h[3] +% d
}

// Md5Sum computes the 16-byte RFC 1321 MD5 digest of data.
Md5Sum(data: []u8): [16]u8 {
    var h: [4]u32 = [0x67452301, 0xefcdab89, 0x98badcfe, 0x10325476]
    n := data.Len()
    var i := 0
    for n - i >= 64 {
        Md5Block(mut h, data[i..i + 64])
        i += 64
    }
    var tail: [128]u8 = [0; 128]
    defer crypto.Wipe(mut tail[..])
    rem := n - i
    if rem > 0 {
        (mut tail[0..rem]).CopyFrom(data[i..n])
    }
    tail[rem] = 0x80
    total := if rem < 56 { 64 } else { 128 }
    bits := Trunc[u64](n) *% 8
    Md5PutLe32(mut tail[..], total - 8, Trunc[u32](bits))
    Md5PutLe32(mut tail[..], total - 4, Trunc[u32](bits >> 32))
    Md5Block(mut h, tail[0..64])
    if total == 128 {
        Md5Block(mut h, tail[64..128])
    }
    var out: [16]u8 = [0; 16]
    Md5PutLe32(mut out[..], 0, h[0])
    Md5PutLe32(mut out[..], 4, h[1])
    Md5PutLe32(mut out[..], 8, h[2])
    Md5PutLe32(mut out[..], 12, h[3])
    return out
}

// Md5HexBytes formats a 16-byte digest into 32 lowercase ASCII hex bytes in dst.
Md5HexBytes(digest: &[16]u8, dst: mut [32]u8) {
    hex := b"0123456789abcdef"
    for i in 0..16 {
        b := digest[i]
        dst[i * 2] = hex[int(b >> 4)]
        dst[i * 2 + 1] = hex[int(b & 0x0F)]
    }
}

// PgMd5Password computes PostgreSQL's MD5 password response:
// `"md5" + hex(md5(hex(md5(password + user)) + salt4))`.
PgMd5Password(a: &Arena, user: str, password: str, salt: []u8): OutOfMemory!str from a {
    var scratch := try a.Sub()
    defer scratch.Free()
    pb := password.AsBytes()
    ub := user.AsBytes()
    first_in := try scratch.BytesUninit(pb.Len() + ub.Len())
    defer crypto.Wipe(first_in)
    (mut first_in[0..pb.Len()]).CopyFrom(pb)
    (mut first_in[pb.Len()..]).CopyFrom(ub)
    var d1 := Md5Sum(first_in[..])
    defer crypto.Wipe(mut d1[..])
    var h1_buf: [32]u8 = [0; 32]
    defer crypto.Wipe(mut h1_buf[..])
    Md5HexBytes(&d1, mut h1_buf)

    second_in := try scratch.BytesUninit(32 + salt.Len())
    defer crypto.Wipe(second_in)
    (mut second_in[0..32]).CopyFrom(&h1_buf)
    (mut second_in[32..]).CopyFrom(salt)
    var d2 := Md5Sum(second_in[..])
    defer crypto.Wipe(mut d2[..])
    h2 := try encoding.HexEncode(&scratch, &d2)

    var out := Text.New(a)
    try out.Push("md5")
    try out.Push(h2)
    return out.Done()
}
