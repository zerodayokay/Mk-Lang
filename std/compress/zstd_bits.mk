// Why: the Zstandard compressed block decoder and encoder both rely on the
// backward bitstream reader, FSE normalized-count decoding, and RFC 8878's
// predefined sequence distributions; keeping these primitives separate from
// block execution keeps both files small and focused.
//
// What: ZBits (ZBitsInit, ZLook, ZRead, ZReload, ZLeft, ZDone), ZFwd, ZNorm,
// ZBuild, sequence code tables (ZSeqEntry, ZSeqTable), and the compile-time
// predefined sequence decoding tables (ZLlDef, ZOfDef, ZMlDef).
//
// How: a 64-bit container read backward from the end of each stream (RFC 8878
// section 4.1), FSE count reading and table spreading (section 4.1.1), and
// compile-time construction of the predefined literal, offset and match length
// tables (section 3.1.1.3.2.2). Part of the zstd decoder (zstd*.mk).

import std.raw

// ZBits reads a stream backward (RFC 8878 section 4.1: the stream's last
// byte holds a 1 bit above its last bit, and bits are read from there
// down). c holds the 8 bytes src[p..p + 8] little-endian, of which the top
// used bits are consumed; s is the stream's first byte. The stream is
// read exactly when p == s and used == 64; used above 64 is an overrun.
struct ZBits {
    c: u64
    used: u64
    p: int
    s: int
}

// ZBitsInit starts b on the stream src[s..e]: false when it is empty or
// its last byte holds no marker bit.
ZBitsInit(b: mut ZBits, src: []u8, s: int, e: int): bool {
    if e <= s {
        return false
    }
    last := src[e - 1]
    if last == 0 {
        return false
    }
    hb := Trunc[u64](63 - raw.Clz64(u64(last)))
    b.s = s
    if e - s >= 8 {
        b.p = e - 8
        b.c = Le64(src, e - 8)
        b.used = 8 - hb
        return true
    }
    var c: u64 = 0
    for j in 0..e - s {
        c = c | (u64(src[s + j]) << Trunc[u64](8 * j))
    }
    b.p = s
    b.c = c
    b.used = Trunc[u64](8 - (e - s)) * 8 + 8 - hb
    return true
}

// ZLook is the next n bits (0 to 56) without consuming them: the bits
// past the stream's first bit read as 0, and after an overrun the value
// is garbage of n bits, which ZReload and ZDone then refuse.
ZLook(b: &ZBits, n: u64): u64 {
    return ((b.c << (b.used & 63)) >> 1) >> ((63 - n) & 63)
}

// ZRead consumes and returns the next n bits (0 to 56).
ZRead(b: mut ZBits, n: u64): u64 {
    v := ZLook(&b, n)
    b.used += n
    return v
}

// ZReload refills c so that at least 57 bits are held, or every bit left
// when fewer remain; false after an overrun.
ZReload(b: mut ZBits, src: []u8): bool {
    if b.used > 64 {
        return false
    }
    if b.p >= b.s + 8 {
        b.p -= Trunc[int](b.used >> 3)
        b.used = b.used & 7
        b.c = Le64(src, b.p)
        return true
    }
    if b.p == b.s {
        return true
    }
    var nb := Trunc[int](b.used >> 3)
    if b.p - nb < b.s {
        nb = b.p - b.s
    }
    b.p -= nb
    b.used -= Trunc[u64](nb) * 8
    b.c = Le64(src, b.p)
    return true
}

// ZLeft is the number of bits not yet consumed (used at most 64).
ZLeft(b: &ZBits): int {
    return (b.p - b.s) * 8 + 64 - Trunc[int](b.used)
}

// ZDone is whether the stream was read exactly to its first bit.
ZDone(b: &ZBits): bool {
    return b.p == b.s && b.used == 64
}

// ZFwd is the k bits (0 to 32) of src[0..end] that start at bit pos,
// least significant first, the bits at and past end reading as 0.
ZFwd(src: []u8, end: int, pos: int, k: int): int {
    i := pos >> 3
    var v: u64 = 0
    var j := 0
    for j < 6 && i + j < end {
        v = v | (u64(src[i + j]) << Trunc[u64](8 * j))
        j += 1
    }
    v = v >> Trunc[u64](pos & 7)
    return Trunc[int](v & ((u64(1) << Trunc[u64](k)) - 1))
}

// ZNorm reads an FSE table description (RFC 8878 section 4.1.1) from
// src[off..end] for the symbols 0 to max_sym with an accuracy log of at
// most max_log: the normalized counts into norm (-1 for "less than 1"),
// the log into lg. Returns the bytes it took, or -1 when the description
// is corrupt. O(max_sym + bytes); allocates nothing. As the reference's
// FSE_readNCount and Go's readFSE.
ZNorm(
    src: []u8,
    off: int,
    end: int,
    max_sym: int,
    max_log: int,
    norm: mut [256]int,
    lg: mut int,
): int {
    limit := end * 8
    var pos := off * 8
    if pos + 4 > limit {
        return -1
    }
    log := ZFwd(src, end, pos, 4) + 5
    pos += 4
    if log > max_log {
        return -1
    }
    var remaining := (1 << log) + 1
    var threshold := 1 << log
    var nbits := log + 1
    var sym := 0
    var prev0 := false
    for remaining > 1 && sym <= max_sym {
        if prev0 {
            var z := sym
            for {
                if pos + 2 > limit {
                    return -1
                }
                r := ZFwd(src, end, pos, 2)
                pos += 2
                z += r
                if r != 3 {
                    break
                }
            }
            if z > max_sym {
                return -1
            }
            for sym < z {
                norm[sym] = 0
                sym += 1
            }
            prev0 = false
            continue
        }
        max := 2 * threshold - 1 - remaining
        v := ZFwd(src, end, pos, nbits)
        var count := 0
        if v & (threshold - 1) < max {
            count = v & (threshold - 1)
            pos += nbits - 1
        } else {
            count = v & (2 * threshold - 1)
            if count >= threshold {
                count -= max
            }
            pos += nbits
        }
        if pos > limit {
            return -1
        }
        count -= 1
        remaining -= if count >= 0 { count } else { 1 }
        norm[sym] = count
        sym += 1
        prev0 = count == 0
        if remaining < 1 {
            return -1
        }
        for remaining < threshold {
            nbits -= 1
            threshold = threshold >> 1
        }
    }
    if remaining != 1 {
        return -1
    }
    for sym <= max_sym {
        norm[sym] = 0
        sym += 1
    }
    *lg = log
    return (pos + 7) / 8 - off
}

// ZBuild builds the FSE decoding table of the normalized counts
// norm[0..n] with log lg into t[0..1 << lg]: each entry is its symbol, its
// bit count << 8 and its next state's base << 16 (RFC 8878 section
// 4.1.1, the reference's FSE_buildDTable). False when the spread does not
// come back to 0, which counts that sum to the table size always do.
ZBuild(norm: &[256]int, n: int, lg: int, t: mut []u32): bool {
    size := 1 << lg
    var high := size - 1
    var next: [256]int = [0; 256]
    for s in 0..n {
        if norm[s] == -1 {
            t[high] = Trunc[u32](s)
            high -= 1
            next[s] = 1
        } else {
            next[s] = norm[s]
        }
    }
    step := (size >> 1) + (size >> 3) + 3
    mask := size - 1
    var pos := 0
    for s in 0..n {
        var c := norm[s]
        for c > 0 {
            c -= 1
            t[pos] = Trunc[u32](s)
            pos = (pos + step) & mask
            for pos > high {
                pos = (pos + step) & mask
            }
        }
    }
    if pos != 0 {
        return false
    }
    for u in 0..size {
        s := Trunc[int](t[u] & 0xFF)
        ns := next[s]
        next[s] = ns + 1
        if ns < 1 {
            return false
        }
        nb := lg - (63 - raw.Clz64(Trunc[u64](ns)))
        base := (ns << nb) - size
        t[u] = Trunc[u32](s | (nb << 8) | (base << 16))
    }
    return true
}

// Literal length codes 16 to 35 and match length codes 32 to 52: their
// baselines and extra bits (RFC 8878 section 3.1.1.3.2.1.1).
const ZLlBase: [20]u64 = [
    16,
    18,
    20,
    22,
    24,
    28,
    32,
    40,
    48,
    64,
    128,
    256,
    512,
    1024,
    2048,
    4096,
    8192,
    16384,
    32768,
    65536,
]
const ZLlBits: [20]u64 = [1, 1, 1, 1, 2, 2, 3, 3, 4, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16]
const ZMlBase: [21]u64 = [
    35,
    37,
    39,
    41,
    43,
    47,
    51,
    59,
    67,
    83,
    99,
    131,
    259,
    515,
    1027,
    2051,
    4099,
    8195,
    16387,
    32771,
    65539,
]
const ZMlBits: [21]u64 = [1, 1, 1, 1, 2, 2, 3, 3, 4, 4, 5, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16]

// The predefined distributions (RFC 8878 section 3.1.1.3.2.2).
const ZLlNorm: [36]int = [
    4,
    3,
    2,
    2,
    2,
    2,
    2,
    2,
    2,
    2,
    2,
    2,
    2,
    1,
    1,
    1,
    2,
    2,
    2,
    2,
    2,
    2,
    2,
    2,
    2,
    3,
    2,
    1,
    1,
    1,
    1,
    1,
    -1,
    -1,
    -1,
    -1,
]
const ZMlNorm: [53]int = [
    1,
    4,
    3,
    2,
    2,
    2,
    2,
    2,
    2,
    1,
    1,
    1,
    1,
    1,
    1,
    1,
    1,
    1,
    1,
    1,
    1,
    1,
    1,
    1,
    1,
    1,
    1,
    1,
    1,
    1,
    1,
    1,
    1,
    1,
    1,
    1,
    1,
    1,
    1,
    1,
    1,
    1,
    1,
    1,
    1,
    1,
    -1,
    -1,
    -1,
    -1,
    -1,
    -1,
    -1,
]
const ZOfNorm: [29]int = [
    1,
    1,
    1,
    1,
    1,
    1,
    2,
    2,
    2,
    1,
    1,
    1,
    1,
    1,
    1,
    1,
    1,
    1,
    1,
    1,
    1,
    1,
    1,
    1,
    -1,
    -1,
    -1,
    -1,
    -1,
]

// Sequence code kinds, and each one's largest symbol and accuracy log.
const ZKLl = 0
const ZKOf = 1
const ZKMl = 2

// ZSeqEntry is a sequence decoding table entry: the code's baseline in
// bits 0 to 31, its extra bits in 32 to 39, the state's bit count in 40
// to 47 and the next state's base in 48 to 63.
ZSeqEntry(kind: int, sym: int, nb: int, next: int): u64 {
    var base: u64 = 0
    var add: u64 = 0
    s := Trunc[u64](sym)
    if kind == ZKLl {
        if sym < 16 {
            base = s
        } else {
            base = ZLlBase[sym - 16]
            add = ZLlBits[sym - 16]
        }
    } else if kind == ZKMl {
        if sym < 32 {
            base = s + 3
        } else {
            base = ZMlBase[sym - 32]
            add = ZMlBits[sym - 32]
        }
    } else {
        base = u64(1) << s
        add = s
    }
    return base | (add << 32) | (Trunc[u64](nb) << 40) | (Trunc[u64](next) << 48)
}

// ZSeqTable turns the FSE table t[0..1 << lg] of sequence codes of kind
// into the sequence decoding table out.
ZSeqTable(kind: int, t: []u32, lg: int, out: mut [512]u64) {
    for u in 0..1 << lg {
        e := t[u]
        out[u] = ZSeqEntry(
            kind,
            Trunc[int](e & 0xFF),
            Trunc[int]((e >> 8) & 0xFF),
            Trunc[int](e >> 16),
        )
    }
}

// ZDefSeq is the decoding table of kind's predefined distribution,
// computed at compile time.
ZDefSeq(kind: int): [512]u64 {
    var norm: [256]int = [0; 256]
    var n := 0
    var lg := 0
    if kind == ZKLl {
        n = 36
        lg = 6
        for i in 0..n {
            norm[i] = ZLlNorm[i]
        }
    } else if kind == ZKMl {
        n = 53
        lg = 6
        for i in 0..n {
            norm[i] = ZMlNorm[i]
        }
    } else {
        n = 29
        lg = 5
        for i in 0..n {
            norm[i] = ZOfNorm[i]
        }
    }
    var t: [512]u32 = [0; 512]
    _ = ZBuild(&norm, n, lg, mut t)
    var out: [512]u64 = [0; 512]
    ZSeqTable(kind, &t, lg, mut out)
    return out
}

// ZDef64 and ZDef32 keep the used part of a predefined table (2^6 or
// 2^5 entries), so the binary holds 1,280 bytes of them, not 12 KiB.
ZDef64(kind: int): [64]u64 {
    full := ZDefSeq(kind)
    var o: [64]u64 = [0; 64]
    for u in 0..64 {
        o[u] = full[u]
    }
    return o
}

ZDef32(kind: int): [32]u64 {
    full := ZDefSeq(kind)
    var o: [32]u64 = [0; 32]
    for u in 0..32 {
        o[u] = full[u]
    }
    return o
}

const ZLlDef: [64]u64 = ZDef64(ZKLl)
const ZOfDef: [32]u64 = ZDef32(ZKOf)
const ZMlDef: [64]u64 = ZDef64(ZKMl)
