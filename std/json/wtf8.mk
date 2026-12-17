// Why: ECMAScript's JSON.parse keeps a \u escape of a lone surrogate
// (U+D800..U+DFFF) as a code unit of its string, and its JSON.stringify
// writes one back as \uXXXX. A JavaScript engine, or a tool that reads what
// one writes, needs JSON with those semantics, which ParseDom's str strings
// cannot hold.
//
// What: the WTF-8 mode: ParseDomWtf8 into a DomValueWtf8 (with DomMemberWtf8), whose
// strings and keys are wtf8.Wtf8 views; DomValueWtf8's accessors Get, Int,
// Float and Str; its impl of Format; and WriteWtf8, one string.
//
// How: the grammar, the depth limit and the error offsets are ParseDom's
// (parse.mk), and a string with no lone surrogate escape decodes as ParseDom
// decodes it. An escape of a high surrogate right before an escape of a low
// one is one scalar; any other surrogate escape decodes to the surrogate's
// 3-byte WTF-8 form, so a decoded string never holds a high surrogate right
// before a low one, and is well-formed WTF-8. The first error is the one
// nearest the start, as in ParseDom; the escape after a lone high surrogate is
// checked on its own, so in "\ud800\uZZZZ" the fault is the second
// backslash. Writing, a lone surrogate (ED A0..BF xx) is \u and four
// lower-case hex digits, as the well-formed JSON.stringify writes it, and
// everything else is written as format.mk writes a str, so the output is
// UTF-8 and parses back to the same strings.

import std.raw
import std.simd
import std.simd.kernel
import std.text.wtf8

/// A JSON value parsed in the WTF-8 mode, a tree in the caller's arena: as
/// DomValue, but a string or a key is a Wtf8 view, which may hold lone
/// surrogates. A DomValueWtf8 formats as compact JSON with each lone surrogate
/// written as a \uXXXX escape; a Number whose text is not a JSON number
/// fails with WriteError.
export enum DomValueWtf8 {
    /// null.
    Null
    /// true or false.
    Bool(b: bool)
    /// A number, kept as its text.
    Number(text: str)
    /// A string, its escapes decoded; it may hold lone surrogates.
    Text(s: wtf8.Wtf8)
    /// An array of values.
    Array(items: List[DomValueWtf8])
    /// An object's members.
    Object(members: List[DomMemberWtf8])
}

/// One member of a DomValueWtf8 Object: its key and its value.
export struct DomMemberWtf8 {
    /// The member's key; it may hold lone surrogates.
    export key: wtf8.Wtf8
    /// The member's value.
    export value: DomValueWtf8
}

/// Parses RFC 8259 text into a DomValueWtf8 in a, the WTF-8 mode of ParseDom: a
/// \u escape of a surrogate that is not the high half of a high-low pair of
/// escapes is kept as that lone surrogate, in WTF-8, as ECMAScript's
/// JSON.parse keeps it. Everything else is ParseDom's: the same grammar, Syntax
/// at the first byte that cannot continue the text, Depth past 512 levels
/// of nesting, OutOfMemory from a, and a string without an escape a view of
/// text. A text ParseDom accepts parses to the same strings here. O(text);
/// allocates the List buffers of arrays and objects and the decoded copy of
/// each escaped string in a.
///
/// Each level of nesting is a recursive call, as in ParseDom: parse untrusted
/// text in a release build, or bound its depth first.
export ParseDomWtf8(a: &Arena, text: str into a): Error!DomValueWtf8 from a, text {
    b := text.AsBytes()
    var p := Cursor(i: SkipWs(b, 0), depth: 0)
    v := try ParseDomWtf8Value(a, text, mut p)
    i := SkipWs(b, p.i)
    if i != b.Len() {
        fail Syntax(offset: i)
    }
    return v
}

/// WriteWtf8 writes s as a JSON string, quotes included: each lone
/// surrogate as \u and four lower-case hex digits, '"' and '\' with a
/// backslash, the control characters below 0x20 as \b \f \n \r \t or
/// \u00XX, and everything else as is, so the output is UTF-8. O(s.Len());
/// allocates nothing.
export WriteWtf8(w: mut Writer, s: wtf8.Wtf8): WriteError!void {
    b := s.AsBytes()
    n := b.Len()
    try w.Str("\"")
    var start := 0
    var i := Wtf8NextSpecial(b, 0)
    for i < n {
        if start < i {
            try w.Bytes(b[start..i])
        }
        if b[i] == 0xED {
            var u := SurrogateEscape(b, i)
            try w.Bytes(&u)
            start = i +% 3
        } else {
            try WriteEscape(w, b[i])
            start = i +% 1
        }
        i = Wtf8NextSpecial(b, start)
    }
    if start < n {
        try w.Bytes(b[start..n])
    }
    try w.Str("\"")
}

/// Get is the value of the last member whose key is key, when self is an
/// Object; none when there is no such member or self is not an Object. A
/// key holding a lone surrogate is no str, so only a walk of the members
/// finds it. O(members), a scan from the end; allocates nothing.
export DomValueWtf8.Get(&self, key: str): ?&DomValueWtf8 {
    match self {
        .Object(members) {
            k := wtf8.Wtf8.FromStr(key)
            ms := members.Items()
            var i := ms.Len()
            for i > 0 {
                i -= 1
                if ms[i].key.Eq(&k) {
                    return some(&ms[i].value)
                }
            }
            return none
        }
        _ {
            return none
        }
    }
}

/// Int is a Number whose text is an integer (no fraction or exponent) that
/// fits i64, as DomValue.Int. None for any other variant. O(text); allocates
/// nothing.
export DomValueWtf8.Int(&self): ?i64 {
    return match self {
        .Number(text) {
            n := text.ParseInt() else return none
            some(n)
        }
        _ { none }
    }
}

/// Float is a Number's value as the nearest f64, as DomValue.Float. None for
/// any other variant. O(text); allocates nothing.
export DomValueWtf8.Float(&self): ?f64 {
    return match self {
        .Number(text) {
            x := text.ParseFloat() else return none
            some(x)
        }
        _ { none }
    }
}

/// Str is a Text's string, a view of the parsed text or of the arena; none
/// for any other variant. Wtf8.Str gives it as a str when it holds no lone
/// surrogate. O(1); allocates nothing.
export DomValueWtf8.Str(&self): ?wtf8.Wtf8 {
    return match self {
        .Text(s) { some(*s) }
        _ { none }
    }
}

impl Format for DomValueWtf8 {
    Format(&self, w: mut Writer): WriteError!void {
        match self {
            .Null {
                try w.Str("null")
            }
            .Bool(b) {
                try w.Str(if *b { "true" } else { "false" })
            }
            .Number(text) {
                if !ValidNumber(*text) {
                    fail WriteError
                }
                try w.Str(*text)
            }
            .Text(s) {
                try WriteWtf8(w, *s)
            }
            _ {
                var o := Out(b: [0; 2048], n: 0)
                try Wtf8Emit(self, mut o, w)
                if o.n > 0 {
                    try w.Bytes(o.b[0..o.n])
                }
            }
        }
    }
}

// ParseDomWtf8Value parses the value at p.i, which follows any whitespace, and
// leaves p.i just after it.
ParseDomWtf8Value(a: &Arena, text: str into a, p: mut Cursor): Error!DomValueWtf8 from a, text {
    b := text.AsBytes()
    i := p.i
    if i >= b.Len() {
        fail Syntax(offset: i)
    }
    c := b[i]
    if c == 0x22 {
        p.i = i + 1
        s := try Wtf8ParseStr(a, text, p)
        return DomValueWtf8.Text(s)
    }
    if c == 0x7B {
        return try ParseDomWtf8Object(a, text, p)
    }
    if c == 0x5B {
        return try ParseDomWtf8Array(a, text, p)
    }
    if c == 0x2D || (c -% 0x30) < 10 {
        e := try ScanNumber(b, i)
        p.i = e
        return DomValueWtf8.Number(text: text[i..e])
    }
    if c == 0x74 {
        p.i = try Word(b, i, "true")
        return DomValueWtf8.Bool(b: true)
    }
    if c == 0x66 {
        p.i = try Word(b, i, "false")
        return DomValueWtf8.Bool(b: false)
    }
    if c == 0x6E {
        p.i = try Word(b, i, "null")
        return DomValueWtf8.Null
    }
    fail Syntax(offset: i)
}

// ParseDomWtf8Array: p.i is at '['.
ParseDomWtf8Array(a: &Arena, text: str into a, p: mut Cursor): Error!DomValueWtf8 from a, text {
    b := text.AsBytes()
    n := b.Len()
    if p.depth == MaxDepth {
        fail Depth(offset: p.i)
    }
    p.depth += 1
    var items := List[DomValueWtf8].New(a)
    var i := SkipWs(b, p.i + 1)
    if i < n && b[i] == 0x5D {
        p.i = i + 1
        p.depth -= 1
        return DomValueWtf8.Array(items)
    }
    for {
        p.i = i
        v := try ParseDomWtf8Value(a, text, p)
        try items.Push(v)
        i = SkipWs(b, p.i)
        if i >= n {
            fail Syntax(offset: n)
        }
        c := b[i]
        if c == 0x2C {
            i = SkipWs(b, i + 1)
            continue
        }
        if c == 0x5D {
            break
        }
        fail Syntax(offset: i)
    }
    p.i = i + 1
    p.depth -= 1
    return DomValueWtf8.Array(items)
}

// ParseDomWtf8Object: p.i is at '{'. Members keep their order and duplicates.
ParseDomWtf8Object(a: &Arena, text: str into a, p: mut Cursor): Error!DomValueWtf8 from a, text {
    b := text.AsBytes()
    n := b.Len()
    if p.depth == MaxDepth {
        fail Depth(offset: p.i)
    }
    p.depth += 1
    var members := List[DomMemberWtf8].New(a)
    var i := SkipWs(b, p.i + 1)
    if i < n && b[i] == 0x7D {
        p.i = i + 1
        p.depth -= 1
        return DomValueWtf8.Object(members)
    }
    for {
        if i >= n {
            fail Syntax(offset: n)
        }
        if b[i] != 0x22 {
            fail Syntax(offset: i)
        }
        p.i = i + 1
        key := try Wtf8ParseStr(a, text, p)
        i = SkipWs(b, p.i)
        if i >= n {
            fail Syntax(offset: n)
        }
        if b[i] != 0x3A {
            fail Syntax(offset: i)
        }
        p.i = SkipWs(b, i + 1)
        v := try ParseDomWtf8Value(a, text, p)
        try members.Push(DomMemberWtf8(key, value: v))
        i = SkipWs(b, p.i)
        if i >= n {
            fail Syntax(offset: n)
        }
        c := b[i]
        if c == 0x2C {
            i = SkipWs(b, i + 1)
            continue
        }
        if c == 0x7D {
            break
        }
        fail Syntax(offset: i)
    }
    p.i = i + 1
    p.depth -= 1
    return DomValueWtf8.Object(members)
}

// Wtf8ParseStr: p.i is just after the opening quote; on return it is just
// after the closing one. Without an escape the result is a view of text.
Wtf8ParseStr(a: &Arena, text: str, p: mut Cursor): Error!wtf8.Wtf8 from a, text {
    b := text.AsBytes()
    n := b.Len()
    start := p.i
    i := NextSpecial(text, start)
    if i >= n {
        fail Syntax(offset: n)
    }
    c := b[i]
    if c == 0x22 {
        p.i = i + 1
        return wtf8.Wtf8.FromStr(text[start..i])
    }
    if c == 0x5C {
        return try Wtf8Unescape(a, text, start, i, p)
    }
    fail Syntax(offset: i)
}

// Wtf8Unescape decodes the string that starts at start and has its first
// '\' at first. The first pass finds the closing quote and checks every
// byte on the way (Wtf8EscapeLen for the escapes), as Unescape's does, and
// notes whether a lone surrogate escape is among them. Without one the
// string is decoded as ParseDom decodes it (kernel.JsonUnescapeStr); with one,
// Wtf8Decode writes it, into one exact allocation of at most the raw
// length, since every escape is longer than what it decodes to.
Wtf8Unescape(
    a: &Arena,
    text: str,
    start: int,
    first: int,
    p: mut Cursor,
): Error!wtf8.Wtf8 from a, text {
    b := text.AsBytes()
    n := b.Len()
    var end := first
    var lone := false
    for {
        if end >= n {
            fail Syntax(offset: n)
        }
        c := b[end]
        if c == 0x22 {
            break
        }
        if c != 0x5C {
            // NextSpecial stops only at '"', '\' or a control byte.
            fail Syntax(offset: end)
        }
        e := try Wtf8EscapeLen(b, end)
        lone = lone || e.lone
        end = NextSpecial(text, end + e.n)
    }
    out := try a.Slice[u8](end - start)
    if !lone {
        dec := kernel.JsonUnescapeStr(out, text, start, first, end)
        if !dec.ok {
            fail Syntax(offset: dec.err_off)
        }
        p.i = end + 1
        return wtf8.Wtf8.FromStr(dec.s)
    }
    k := Wtf8Decode(out, text, start, end)
    // The first pass checked every escape and Wtf8Decode joins every high
    // escape right before a low one, so the bytes are well-formed WTF-8;
    // this check cannot fire.
    s := wtf8.Wtf8.From(out[0..k]) else fail Syntax(offset: start - 1)
    p.i = end + 1
    return s
}

// Wtf8EscapeLen checks the escape whose backslash is at b[j] and returns
// its length in the text, n: 2, 6 for \uXXXX, or 12 for a high-low pair of
// surrogate escapes; lone is true for a \uXXXX of a surrogate that is not
// the high half of such a pair. The text ending inside it is Syntax at
// b.Len(); a letter that is no escape or a byte that is not a hex digit is
// Syntax at the backslash.
Wtf8EscapeLen(b: []u8, j: int): Syntax!(n: int, lone: bool) {
    n := b.Len()
    if j + 1 >= n {
        fail Syntax(offset: n)
    }
    e := b[j + 1]
    if e == 0x22 || e == 0x5C || e == 0x2F || e == 0x62 || e == 0x66 || e == 0x6E || e == 0x72 || e == 0x74 {
        return (n: 2, lone: false)
    }
    if e != 0x75 {
        fail Syntax(offset: j)
    }
    cp := Hex4(b, j + 2, n)
    if cp == -2 {
        fail Syntax(offset: n)
    }
    if cp < 0 {
        fail Syntax(offset: j)
    }
    if cp < 0xD800 || cp > 0xDFFF {
        return (n: 6, lone: false)
    }
    if cp <= 0xDBFF && j + 7 < n && b[j + 6] == 0x5C && b[j + 7] == 0x75 {
        lo := Hex4(b, j + 8, n)
        if lo >= 0xDC00 && lo <= 0xDFFF {
            return (n: 12, lone: false)
        }
    }
    return (n: 6, lone: true)
}

// Wtf8Decode writes the string text[start..end], whose closing quote is at
// end and whose escapes Wtf8EscapeLen has checked, into out as WTF-8 and
// returns the byte count: each run up to the next backslash copied whole
// (NextSpecial finds it), a high-low pair of escapes as its 4-byte scalar,
// any other \uXXXX as its 1- to 3-byte form, lone surrogates included.
Wtf8Decode(out: mut []u8, text: str, start: int, end: int): int {
    b := text.AsBytes()
    var k := 0
    var j := start
    for j < end {
        r := NextSpecial(text, j)
        stop := if r > end { end } else { r }
        if stop > j {
            (mut out[k..k + stop - j]).CopyFrom(b[j..stop])
            k += stop - j
            j = stop
            continue
        }
        e := b[j + 1]
        if e != 0x75 {
            out[k] = EscapedByte(e)
            k += 1
            j += 2
            continue
        }
        cp := Hex4(b, j + 2, end)
        if cp >= 0xD800 && cp <= 0xDBFF && j + 12 <= end && b[j + 6] == 0x5C && b[j + 7] == 0x75 {
            lo := Hex4(b, j + 8, end)
            if lo >= 0xDC00 && lo <= 0xDFFF {
                k += PutUtf8(out, k, 0x10000 + ((cp - 0xD800) << 10) + (lo - 0xDC00))
                j += 12
                continue
            }
        }
        k += PutUtf8(out, k, cp)
        j += 6
    }
    return k
}

// EscapedByte is the byte the two-byte escape \e stands for: e is one of
// '"', '\', '/', b, f, n, r and t.
EscapedByte(e: u8): u8 {
    if e == 0x62 {
        return 0x08
    }
    if e == 0x66 {
        return 0x0C
    }
    if e == 0x6E {
        return 0x0A
    }
    if e == 0x72 {
        return 0x0D
    }
    if e == 0x74 {
        return 0x09
    }
    return e
}

// Wtf8Emit writes v into o, recursively, as Emit writes a DomValue.
Wtf8Emit(v: &DomValueWtf8, o: mut Out, w: mut Writer): WriteError!void {
    match v {
        .Null {
            try Put(o, w, "null")
        }
        .Bool(b) {
            try Put(o, w, if *b { "true" } else { "false" })
        }
        .Number(text) {
            if !ValidNumber(*text) {
                fail WriteError
            }
            try Put(o, w, *text)
        }
        .Text(s) {
            try PutWtf8(o, w, *s)
        }
        .Array(items) {
            try PutByte(o, w, 0x5B)
            vs := items.Items()
            for k in 0..vs.Len() {
                if k > 0 {
                    try PutByte(o, w, 0x2C)
                }
                try Wtf8Emit(&vs[k], o, w)
            }
            try PutByte(o, w, 0x5D)
        }
        .Object(members) {
            try PutByte(o, w, 0x7B)
            ms := members.Items()
            for k in 0..ms.Len() {
                if k > 0 {
                    try PutByte(o, w, 0x2C)
                }
                try PutWtf8(o, w, ms[k].key)
                try PutByte(o, w, 0x3A)
                try Wtf8Emit(&ms[k].value, o, w)
            }
            try PutByte(o, w, 0x7D)
        }
    }
}

// PutWtf8 appends s as a JSON string, quotes included, as WriteWtf8 writes
// it.
PutWtf8(o: mut Out, w: mut Writer, s: wtf8.Wtf8): WriteError!void {
    b := s.AsBytes()
    n := b.Len()
    try PutByte(o, w, 0x22)
    var start := 0
    var i := Wtf8NextSpecial(b, 0)
    for i < n {
        if start < i {
            try PutRaw(o, w, b[start..i])
        }
        if b[i] == 0xED {
            var u := SurrogateEscape(b, i)
            try PutRaw(o, w, &u)
            start = i +% 3
        } else {
            try PutEscape(o, w, b[i])
            start = i +% 1
        }
        i = Wtf8NextSpecial(b, start)
    }
    if start < n {
        try PutRaw(o, w, b[start..n])
    }
    try PutByte(o, w, 0x22)
}

// PutRaw appends bytes whole, as Put appends a str: bytes are whole
// scalars, so a flush never splits one.
PutRaw(o: mut Out, w: mut Writer, bytes: []u8): WriteError!void {
    k := bytes.Len()
    if o.n +% k > OutCap {
        if o.n > 0 {
            try w.Bytes(o.b[0..o.n])
            o.n = 0
        }
        if k > OutCap {
            try w.Bytes(bytes)
            return
        }
    }
    (mut o.b[o.n..o.n +% k]).CopyFrom(bytes)
    o.n = o.n +% k
}

// SurrogateEscape is \u and the four lower-case hex digits of the lone
// surrogate whose 3-byte form (ED A0..BF 80..BF) starts at b[i].
SurrogateEscape(b: []u8, i: int): [6]u8 {
    cp := ((Cast[int](b[i + 1]) & 0x3F) << 6) | (Cast[int](b[i + 2]) & 0x3F)
    return [
        0x5C,
        0x75,
        0x64,
        HexDigit(Trunc[u8](cp >> 8)),
        HexDigit(Trunc[u8]((cp >> 4) & 0xF)),
        HexDigit(Trunc[u8](cp & 0xF)),
    ]
}

// Wtf8NextSpecial is the index of the first byte of the WTF-8 bytes b at or
// after i0 that is '"', '\', below 0x20 or the first of a surrogate's three
// (ED followed by A0..BF), or b.Len(): 16 bytes per step with one vector,
// then bytes. An ED before 80..9F starts a scalar (U+D000..U+D7FF) and is
// passed over.
Wtf8NextSpecial(b: []u8, i0: int): int {
    n := b.Len()
    var i := i0
    for i +% 16 <= n {
        v := simd.Vec[u8, 16].FromSlice(b, i)
        var m := ((v == simd.Vec[
            u8,
            16,
        ].Splat(0x22)) | (v == simd.Vec[
            u8,
            16,
        ].Splat(0x5C)) | (v < simd.Vec[
            u8,
            16,
        ].Splat(0x20)) | (v == simd.Vec[u8, 16].Splat(0xED))).Bits()
        for m != 0 {
            j := i +% raw.Ctz64(m)
            if b[j] != 0xED || b[j +% 1] >= 0xA0 {
                return j
            }
            m = m & (m -% 1)
        }
        i = i +% 16
    }
    for i < n {
        c := b[i]
        if c == 0x22 || c == 0x5C || c < 0x20 || (c == 0xED && b[i +% 1] >= 0xA0) {
            return i
        }
        i = i +% 1
    }
    return n
}
