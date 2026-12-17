// Why: JSON parsing spends bulk string scanning and unescaping time looking
// for quotes, backslashes, and control bytes and decoding escaped strings
// without redundant UTF-8 re-validation.
//
// What: JsonNextSpecial and JsonUnescapeStr.
//
// How: JsonNextSpecial dispatches to 64-byte AVX-512BW and 32-byte AVX2 SIMD
// loops with 16-byte SIMD and SWAR fallbacks. JsonUnescapeStr validates every
// escape sequence and emits UTF-8 directly into out, returning str without a
// second validation scan.

import std.raw

// JsonSpecialWord marks bit 7 of each byte in w that is '"', '\', or < 0x20.
JsonSpecialWord(w: u64): u64 {
    q := w ^ 0x2222222222222222
    s := w ^ 0x5C5C5C5C5C5C5C5C
    hq := (q -% 0x0101010101010101) & ~q
    hs := (s -% 0x0101010101010101) & ~s
    hc := (w -% 0x2020202020202020) & ~w
    return (hq | hs | hc) & 0x8080808080808080
}

JsonSpecialAvx512(b: []u8, start: int): int cpu "avx512bw" {
    n := b.Len()
    vq := Vec[u8, 64].Splat(0x22)
    vb := Vec[u8, 64].Splat(0x5C)
    vc := Vec[u8, 64].Splat(0x20)
    var i := start
    unsafe "0 <= start <= n and loop guard ensures i + 64 <= n" {
        bp := raw.Data(b)
        for i +% 64 <= n {
            v := raw.Read(raw.PtrCast[u8, Vec[u8, 64]](raw.Offset(bp, i)))
            m := ((v == vq) | (v == vb) | (v < vc)).Bits()
            if m != 0 {
                return i +% raw.Ctz64(m)
            }
            i = i +% 64
        }
    }
    return i
}

JsonSpecialAvx2(b: []u8, start: int): int cpu "avx2" {
    n := b.Len()
    vq := Vec[u8, 32].Splat(0x22)
    vb := Vec[u8, 32].Splat(0x5C)
    vc := Vec[u8, 32].Splat(0x20)
    var i := start
    unsafe "0 <= start <= n and loop guard ensures i + 32 <= n" {
        bp := raw.Data(b)
        for i +% 32 <= n {
            v := raw.Read(raw.PtrCast[u8, Vec[u8, 32]](raw.Offset(bp, i)))
            m := ((v == vq) | (v == vb) | (v < vc)).Bits()
            if m != 0 {
                return i +% raw.Ctz64(m)
            }
            i = i +% 32
        }
    }
    return i
}

/// Returns the first offset >= from where b[i] is '"', '\', or < 0x20, or
/// b.Len() when none exists.
export JsonNextSpecial(b: []u8, from: int): int {
    n := b.Len()
    if from < 0 {
        return JsonNextSpecial(b, 0)
    }
    if from >= n {
        return n
    }
    var i := from
    if Target.os != Os.Freestanding {
        if n -% i >= 64 && Cpu().Has("avx512bw") {
            j := JsonSpecialAvx512(b, i)
            if j +% 64 <= n {
                return j
            }
            i = j
        } else if n -% i >= 32 && Cpu().Has("avx2") {
            j := JsonSpecialAvx2(b, i)
            if j +% 32 <= n {
                return j
            }
            i = j
        }
    }
    unsafe "0 <= i < n and every load is guarded against n" {
        bp := raw.Data(b)
        if Target.os != Os.Freestanding {
            vq := Vec[u8, 16].Splat(0x22)
            vb := Vec[u8, 16].Splat(0x5C)
            vc := Vec[u8, 16].Splat(0x20)
            for i +% 16 <= n {
                v := raw.Read(raw.PtrCast[u8, Vec[u8, 16]](raw.Offset(bp, i)))
                m := ((v == vq) | (v == vb) | (v < vc)).Bits()
                if m != 0 {
                    return i +% raw.Ctz64(m)
                }
                i = i +% 16
            }
        } else {
            for i +% 8 <= n {
                w := raw.ReadUnaligned(raw.PtrCast[u8, u64](raw.Offset(bp, i)))
                m := JsonSpecialWord(w)
                if m != 0 {
                    return i +% (raw.Ctz64(m) >> 3)
                }
                i = i +% 8
            }
        }
        if i +% 8 <= n {
            w := raw.ReadUnaligned(raw.PtrCast[u8, u64](raw.Offset(bp, i)))
            m := JsonSpecialWord(w)
            if m != 0 {
                return i +% (raw.Ctz64(m) >> 3)
            }
            i = i +% 8
        }
        for i < n {
            c := raw.Read(raw.Offset(bp, i))
            if c == 0x22 || c == 0x5C || c < 0x20 {
                return i
            }
            i = i +% 1
        }
    }
    return n
}

JsonHex4Raw(bp: *u8, i: int, end: int): int {
    unsafe "caller guarantees end <= b.Len() and i >= 0" {
        if i +% 4 > end {
            return -2
        }
        var v := 0
        for k in 0..4 {
            c := raw.Read(raw.Offset(bp, i +% k))
            d := if c -% 0x30 < 10 {
                int(c -% 0x30)
            } else if ((c | 0x20) -% 0x61) < 6 {
                int((c | 0x20) -% 0x61) +% 10
            } else {
                return -1
            }
            v = (v << 4) | d
        }
        return v
    }
}

JsonPutUtf8Raw(op: *u8, k: int, cp: int): int {
    unsafe "caller guarantees op[k..k+4] lies inside out and cp is a valid Unicode scalar" {
        if cp < 0x80 {
            raw.Write(raw.Offset(op, k), Trunc[u8](cp))
            return 1
        }
        if cp < 0x800 {
            raw.Write(raw.Offset(op, k), Trunc[u8](0xC0 | (cp >> 6)))
            raw.Write(raw.Offset(op, k +% 1), Trunc[u8](0x80 | (cp & 0x3F)))
            return 2
        }
        if cp < 0x10000 {
            raw.Write(raw.Offset(op, k), Trunc[u8](0xE0 | (cp >> 12)))
            raw.Write(raw.Offset(op, k +% 1), Trunc[u8](0x80 | ((cp >> 6) & 0x3F)))
            raw.Write(raw.Offset(op, k +% 2), Trunc[u8](0x80 | (cp & 0x3F)))
            return 3
        }
        raw.Write(raw.Offset(op, k), Trunc[u8](0xF0 | (cp >> 18)))
        raw.Write(raw.Offset(op, k +% 1), Trunc[u8](0x80 | ((cp >> 12) & 0x3F)))
        raw.Write(raw.Offset(op, k +% 2), Trunc[u8](0x80 | ((cp >> 6) & 0x3F)))
        raw.Write(raw.Offset(op, k +% 3), Trunc[u8](0x80 | (cp & 0x3F)))
        return 4
    }
}

/// Decodes a JSON string with escapes from text[start..end] (first '\' at first)
/// into out (must hold at least end - start bytes) and returns the decoded str
/// directly without a second UTF-8 validation pass.
export JsonUnescapeStr(
    out: mut []u8,
    text: str,
    start: int,
    first: int,
    end: int,
): (ok: bool, err_off: int, s: str) from out {
    b := StrBytes(text)
    n := b.Len()
    if start < 1 || first < start || end < first || end >= n || b[start - 1] != 0x22 || b[end] != 0x22 || out.Len() < end - start {
        return (ok: false, err_off: if start < 0 { 0 } else { start }, s: "")
    }
    unsafe "every plain run is delimited by ASCII '\"' or '\\' (valid UTF-8 boundaries in text), every escape is validated and encoded as valid UTF-8, and decoded length k <= j - start <= end - start <= out.Len()" {
        bp := raw.Data(b)
        op := raw.DataMut(out)
        var k := first -% start
        if k > 0 {
            raw.Copy(op, raw.Offset(bp, start), k)
        }
        var j := first
        for j < end {
            c := raw.Read(raw.Offset(bp, j))
            if c != 0x5C {
                if c < 0x20 || c == 0x22 {
                    return (ok: false, err_off: j, s: "")
                }
                var r := JsonNextSpecial(b, j +% 1)
                if r > end {
                    r = end
                }
                run := r -% j
                raw.Copy(raw.Offset(op, k), raw.Offset(bp, j), run)
                k = k +% run
                j = r
                continue
            }
            if j +% 1 >= end {
                return (ok: false, err_off: j, s: "")
            }
            e := raw.Read(raw.Offset(bp, j +% 1))
            d: u8 = if e == 0x22 || e == 0x5C || e == 0x2F {
                e
            } else if e == 0x62 {
                0x08
            } else if e == 0x66 {
                0x0C
            } else if e == 0x6E {
                0x0A
            } else if e == 0x72 {
                0x0D
            } else if e == 0x74 {
                0x09
            } else if e == 0x75 {
                var cp := JsonHex4Raw(bp, j +% 2, end)
                if cp < 0 || (cp >= 0xDC00 && cp <= 0xDFFF) {
                    return (ok: false, err_off: j, s: "")
                }
                var step := 6
                if cp >= 0xD800 && cp <= 0xDBFF {
                    if j +% 12 > end || raw.Read(raw.Offset(
                        bp,
                        j +% 6,
                    )) != 0x5C || raw.Read(raw.Offset(bp, j +% 7)) != 0x75 {
                        return (ok: false, err_off: j, s: "")
                    }
                    lo := JsonHex4Raw(bp, j +% 8, end)
                    if lo < 0xDC00 || lo > 0xDFFF {
                        return (ok: false, err_off: j, s: "")
                    }
                    cp = 0x10000 +% ((cp -% 0xD800) << 10) +% (lo -% 0xDC00)
                    step = 12
                }
                k = k +% JsonPutUtf8Raw(op, k, cp)
                j = j +% step
                continue
            } else {
                return (ok: false, err_off: j, s: "")
            }
            raw.Write(raw.Offset(op, k), d)
            k = k +% 1
            j = j +% 2
        }
        return (ok: true, err_off: 0, s: raw.Str(op, k))
    }
}
