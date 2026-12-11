// Why: OS interfaces (Windows UTF-16 paths, environment values, CLI args)
// and ECMAScript strings can contain unpaired UTF-16 surrogates U+D800..U+DFFF
// that valid UTF-8 (str) rejects; WTF-8 represents them losslessly while keeping
// all valid UTF-8 unchanged and maintaining canonical surrogate-pair merging.
//
// What: Wtf8 view, CodePoints iterator, lossless FromUtf16 / ToUtf16
// conversions, adjacent surrogate-pair merging Concat / Join, and ECMA-262
// surrogate-preserving NormalizeWtf8 across Nfc, Nfd, Nfkc, and Nfkd.
//
// How: validates WTF-8 bytes with simd.ValidWtf8 and counts UTF-16 units with
// simd.Utf16LenBytes, stores borrowed byte slices in Wtf8, merges trailing
// high surrogates (ED A0..AF 80..BF) with leading low surrogates (ED B0..BF
// 80..BF) on concatenation, and normalizes maximal UTF-8 runs via text.Normalize.

import std.simd
import std.text

/// A borrowed view of well-formed WTF-8 bytes: valid UTF-8 scalars mixed with
/// unpaired UTF-16 surrogates (`U+D800..U+DFFF`), where a high surrogate never
/// immediately precedes a low surrogate (any adjacent pair must be merged into a
/// single 4-byte supplementary scalar per the WTF-8 specification).
export plain view struct Wtf8 {
    bytes: []u8
}

/// An iterator over the 21-bit code points of a `Wtf8` view (`u32`, including
/// unpaired surrogates `0xD800..0xDFFF`).
export view struct CodePoints {
    bytes: []u8
    pos: int
}

/// Validates `bytes` as well-formed WTF-8 (rejecting ill-formed UTF-8 and
/// adjacent high+low surrogate pairs) and returns a `Wtf8` view borrowing it.
/// Fails with `Utf8Error` if malformed. O(bytes.Len()); allocates nothing.
export Wtf8.From(bytes: []u8): Utf8Error!Wtf8 from bytes {
    if !simd.ValidWtf8(bytes) {
        fail Utf8Error
    }
    return Wtf8(bytes: bytes)
}

/// Wraps a valid `str` as a `Wtf8` view in O(1) with zero copying or validation,
/// since every valid UTF-8 sequence is valid WTF-8.
export nosuspend noalloc Wtf8.FromStr(s: str): Wtf8 from s {
    return Wtf8(bytes: s.AsBytes())
}

/// Returns the underlying WTF-8 bytes. O(1).
export nosuspend noalloc Wtf8.AsBytes(&self): []u8 from self.bytes {
    return self.bytes
}

/// Byte length of the WTF-8 view. O(1).
export nosuspend noalloc Wtf8.Len(&self): int {
    return self.bytes.Len()
}

/// Reports whether the view is empty. O(1).
export nosuspend noalloc Wtf8.IsEmpty(&self): bool {
    return self.bytes.Len() == 0
}

/// Returns a zero-copy `str` if `self` contains no unpaired surrogates (valid
/// UTF-8), or `none` if at least one lone surrogate is present. O(self.Len()).
export Wtf8.Str(&self): ?str from self.bytes {
    s := str.From(self.bytes) else {
        return none
    }
    return some(s)
}

/// Converts `self` to a valid `str` in `a`, replacing every unpaired surrogate
/// with U+FFFD (REPLACEMENT CHARACTER). O(self.Len()); allocates in `a`.
export Wtf8.ToUtf8Lossy(&self, a: &Arena): OutOfMemory!str from a {
    fast := self.Str()
    match fast {
        some(s) {
            var t := Text.New(a)
            try t.Push(s)
            return t.Done()
        }
        none {}
    }
    var t := Text.New(a)
    b := self.bytes
    n := b.Len()
    var run_start := 0
    var i := 0
    for i < n {
        if IsSurrogateAt(b, i) {
            if i > run_start {
                seg := str.From(b[run_start..i]) else { "" }
                try t.Push(seg)
            }
            try t.Push("\u{FFFD}")
            i += 3
            run_start = i
            continue
        }
        i += StepLen(b[i])
    }
    if run_start < n {
        seg := str.From(b[run_start..n]) else { "" }
        try t.Push(seg)
    }
    return t.Done()
}

/// Returns the number of UTF-16 code units `ToUtf16` will produce.
/// O(self.Len()); allocates nothing.
export Wtf8.Utf16Len(&self): int {
    return simd.Utf16LenBytes(self.bytes)
}

/// Returns an iterator over every code point (`u32`, including unpaired
/// surrogates) in `self`. O(1).
export nosuspend noalloc Wtf8.CodePoints(&self): CodePoints from self.bytes {
    return CodePoints(bytes: self.bytes, pos: 0)
}

/// Advances the iterator and returns the next code point (`0..0x10FFFF`), or
/// `none` at the end. O(1).
export CodePoints.Next(mut self): ?u32 {
    if self.pos >= self.bytes.Len() {
        return none
    }
    d := DecodeWtf8(self.bytes, self.pos)
    self.pos += d.n
    return some(d.c)
}

impl Eq for Wtf8 {
    Eq(&self, other: &Wtf8): bool {
        return simd.Equal(self.bytes, other.bytes)
    }
}

impl Hash for Wtf8 {
    Hash(&self, h: mut Hasher) {
        h.Bytes(self.bytes)
        h.U64(Cast[u64](self.bytes.Len()))
    }
}

impl Format for Wtf8 {
    Format(&self, w: mut Writer): WriteError!void {
        b := self.bytes
        n := b.Len()
        var run_start := 0
        var i := 0
        for i < n {
            if IsSurrogateAt(b, i) {
                if i > run_start {
                    seg := str.From(b[run_start..i]) else { "" }
                    if seg.Len() > 0 {
                        try w.Str(seg)
                    }
                }
                try w.Str("\u{FFFD}")
                i += 3
                run_start = i
                continue
            }
            i += StepLen(b[i])
        }
        if run_start < n {
            seg := str.From(b[run_start..n]) else { "" }
            if seg.Len() > 0 {
                try w.Str(seg)
            }
        }
    }
}

/// Losslessly encodes UTF-16 code units into WTF-8 in `a`, combining well-formed
/// surrogate pairs into 4-byte supplementary scalars and encoding unpaired
/// surrogates as 3-byte sequences. Always succeeds for any `[]u16`.
/// O(units.Len()); allocates in `a`.
export FromUtf16(a: &Arena, units: []u16): OutOfMemory!Wtf8 from a {
    var buf := List[u8].New(a)
    n := units.Len()
    var i := 0
    for i < n {
        u := units[i]
        if u < u16(0x80) {
            try buf.Push(Trunc[u8](u))
            i += 1
        } else if u < u16(0x800) {
            c := Cast[u32](u)
            try buf.Push(Trunc[u8](u32(0xC0) | (c >> u32(6))))
            try buf.Push(Trunc[u8](u32(0x80) | (c & u32(0x3F))))
            i += 1
        } else if u >= u16(0xD800) && u <= u16(0xDBFF) && i + 1 < n {
            lo := units[i + 1]
            if lo >= u16(0xDC00) && lo <= u16(0xDFFF) {
                hi_bits := Cast[u32](u - u16(0xD800))
                lo_bits := Cast[u32](lo - u16(0xDC00))
                cp := u32(0x10000) + (hi_bits << u32(10)) + lo_bits
                try PushWtf8Scalar4(mut buf, cp)
                i += 2
                continue
            }
            try PushWtf8Scalar3(mut buf, Cast[u32](u))
            i += 1
        } else {
            try PushWtf8Scalar3(mut buf, Cast[u32](u))
            i += 1
        }
    }
    return Wtf8(bytes: buf.Done()[..])
}

/// Losslessly decodes `w` back into its exact sequence of UTF-16 code units in
/// `a` (splitting supplementary scalars into surrogate pairs and emitting lone
/// surrogates verbatim). O(w.Len()); allocates in `a`.
export ToUtf16(a: &Arena, w: Wtf8): OutOfMemory![]u16 from a {
    var units := List[u16].New(a)
    b := w.bytes
    n := b.Len()
    var i := 0
    for i < n {
        d := DecodeWtf8(b, i)
        if d.c < u32(0x10000) {
            try units.Push(Trunc[u16](d.c))
        } else {
            v := d.c - u32(0x10000)
            try units.Push(Trunc[u16](u32(0xD800) + (v >> u32(10))))
            try units.Push(Trunc[u16](u32(0xDC00) + (v & u32(0x3FF))))
        }
        i += d.n
    }
    return units.Done()[..]
}

/// Concatenates `left` and `right` in `a` per WTF-8 Section 5: if `left` ends
/// with an unpaired high surrogate (`U+D800..U+DBFF`) and `right` starts with an
/// unpaired low surrogate (`U+DC00..U+DFFF`), merges them into a single 4-byte
/// supplementary scalar so the result remains valid WTF-8.
export Concat(a: &Arena, left: Wtf8, right: Wtf8): OutOfMemory!Wtf8 from a {
    var buf := List[u8].New(a)
    try PushWtf8Merged(mut buf, left.bytes)
    try PushWtf8Merged(mut buf, right.bytes)
    return Wtf8(bytes: buf.Done()[..])
}

/// Joins `parts` with `sep` in `a`, merging any adjacent trailing high
/// surrogate and leading low surrogate across part/separator boundaries per
/// WTF-8 Section 5 (including across empty parts or an empty `sep`).
export Join(a: &Arena, parts: []Wtf8, sep: Wtf8): OutOfMemory!Wtf8 from a {
    var buf := List[u8].New(a)
    for idx, p in parts {
        if idx > 0 {
            try PushWtf8Merged(mut buf, sep.bytes)
        }
        try PushWtf8Merged(mut buf, p.bytes)
    }
    return Wtf8(bytes: buf.Done()[..])
}

/// Normalizes `w` according to `form` (`Nfc`, `Nfd`, `Nfkc`, `Nfkd`) while
/// preserving every unpaired surrogate verbatim as an isolated barrier per
/// ECMA-262 `String.prototype.normalize`. O(w.Len()); allocates in `a`.
export NormalizeWtf8(a: &Arena, w: Wtf8, form: text.Form): OutOfMemory!Wtf8 from a {
    match w.Str() {
        some(s) {
            norm := try text.Normalize(a, s, form)
            return Wtf8(bytes: norm.AsBytes())
        }
        none {}
    }
    var buf := List[u8].New(a)
    b := w.bytes
    n := b.Len()
    var run_start := 0
    var i := 0
    for i < n {
        if IsSurrogateAt(b, i) {
            try PushNormalizedRun(a, mut buf, b[run_start..i], form)
            try buf.Extend(b[i..i + 3])
            i += 3
            run_start = i
            continue
        }
        i += StepLen(b[i])
    }
    try PushNormalizedRun(a, mut buf, b[run_start..n], form)
    return Wtf8(bytes: buf.Done()[..])
}

// --- Internal helpers ---

PushNormalizedRun(a: &Arena, buf: mut List[u8], raw_run: []u8, form: text.Form): OutOfMemory!void {
    if raw_run.Len() == 0 {
        return
    }
    seg := str.From(raw_run) else {
        try buf.Extend(raw_run)
        return
    }
    norm := try text.Normalize(a, seg, form)
    try buf.Extend(norm.AsBytes())
}

PushWtf8Merged(buf: mut List[u8], chunk: []u8): OutOfMemory!void {
    cn := chunk.Len()
    if cn == 0 {
        return
    }
    bn := buf.Len()
    if bn >= 3 && cn >= 3 && IsHighSurrogate3(buf.Items()[bn - 3..bn]) && IsLowSurrogate3(chunk[0..3]) {
        cur := buf.Items()
        hi_bits := (Cast[u32](cur[bn - 2] & u8(0x0F)) << u32(6)) | Cast[u32](cur[bn - 1] & u8(0x3F))
        lo_bits := (Cast[u32](chunk[1] & u8(0x0F)) << u32(6)) | Cast[u32](chunk[2] & u8(0x3F))
        cp := u32(0x10000) + (hi_bits << u32(10)) + lo_bits
        buf.Truncate(bn - 3)
        try PushWtf8Scalar4(buf, cp)
        if cn > 3 {
            try buf.Extend(chunk[3..cn])
        }
        return
    }
    try buf.Extend(chunk)
}

IsSurrogateAt(b: []u8, i: int): bool {
    return i + 2 < b.Len() && b[i] == u8(0xED) && b[i + 1] >= u8(0xA0)
}

IsHighSurrogate3(b: []u8): bool {
    return b.Len() == 3 && b[0] == u8(0xED) && b[1] >= u8(0xA0) && b[1] <= u8(0xAF)
}

IsLowSurrogate3(b: []u8): bool {
    return b.Len() == 3 && b[0] == u8(0xED) && b[1] >= u8(0xB0) && b[1] <= u8(0xBF)
}

StepLen(b0: u8): int {
    if b0 < u8(0x80) {
        return 1
    }
    if b0 < u8(0xE0) {
        return 2
    }
    if b0 < u8(0xF0) {
        return 3
    }
    return 4
}

PushWtf8Scalar3(buf: mut List[u8], c: u32): OutOfMemory!void {
    try buf.Push(Trunc[u8](u32(0xE0) | (c >> u32(12))))
    try buf.Push(Trunc[u8](u32(0x80) | ((c >> u32(6)) & u32(0x3F))))
    try buf.Push(Trunc[u8](u32(0x80) | (c & u32(0x3F))))
}

PushWtf8Scalar4(buf: mut List[u8], c: u32): OutOfMemory!void {
    try buf.Push(Trunc[u8](u32(0xF0) | (c >> u32(18))))
    try buf.Push(Trunc[u8](u32(0x80) | ((c >> u32(12)) & u32(0x3F))))
    try buf.Push(Trunc[u8](u32(0x80) | ((c >> u32(6)) & u32(0x3F))))
    try buf.Push(Trunc[u8](u32(0x80) | (c & u32(0x3F))))
}

DecodeWtf8(b: []u8, i: int): (c: u32, n: int) {
    b0 := Cast[u32](b[i])
    if b0 < u32(0x80) {
        return (c: b0, n: 1)
    }
    if b0 < u32(0xE0) {
        c1 := Cast[u32](b[i + 1] & u8(0x3F))
        return (c: ((b0 & u32(0x1F)) << u32(6)) | c1, n: 2)
    }
    if b0 < u32(0xF0) {
        c1 := Cast[u32](b[i + 1] & u8(0x3F))
        c2 := Cast[u32](b[i + 2] & u8(0x3F))
        return (c: ((b0 & u32(0x0F)) << u32(12)) | (c1 << u32(6)) | c2, n: 3)
    }
    c1 := Cast[u32](b[i + 1] & u8(0x3F))
    c2 := Cast[u32](b[i + 2] & u8(0x3F))
    c3 := Cast[u32](b[i + 3] & u8(0x3F))
    return (c: ((b0 & u32(0x07)) << u32(18)) | (c1 << u32(12)) | (c2 << u32(6)) | c3, n: 4)
}
