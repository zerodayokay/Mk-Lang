// Why: Decoder is the public streaming reader that gen json.Codec emits
// calls to, and that hand-written DecodeJson implementations call
// directly, so its readers, cursors, offsets and limits need tests of
// their own, beside the codec's (std-json_decode_test.go).
//
// What: tests for Decoder.New, Decoder.With (and its clamping), Peek,
// Offset, the scalar readers, ReadNumber, ReadStr and ReadStrBorrowed,
// TryNull, BeginObject/NextKey, BeginArray/NextElem, SkipValue in both
// its modes, End, and DecodeOptions.Default.
//
// How: each block decodes one literal text by hand and checks every value
// and every error offset.

import std.mem

KindName(k: Kind): str {
    return match k {
        .Null { "null" }
        .Bool { "bool" }
        .Number { "number" }
        .String { "string" }
        .Array { "array" }
        .Object { "object" }
    }
}

// MismatchAt is the offset of a Mismatch, or -2 for any other result.
MismatchAt(r: Error!i64): int {
    return match r {
        ok(_) { -2 }
        err(Mismatch(offset)) { offset }
        err(_) { -2 }
    }
}

// UnsignedMismatchAt is MismatchAt for ReadU64.
UnsignedMismatchAt(r: Error!u64): int {
    return match r {
        ok(_) { -2 }
        err(Mismatch(offset)) { offset }
        err(_) { -2 }
    }
}

test "DecodeOptions.Default has the parser's depth and no other limit" (sys: &System) {
    o := DecodeOptions.Default()
    Assert(o.max_depth == MaxDepth)
    Assert(o.max_keys == 0)
    Assert(!o.reject_duplicate_keys && !o.reject_unknown_keys)
}

test "Peek names each kind at the value's first byte" (sys: &System) {
    texts: [6]str = ["  null", "\ttrue", "\n-0.5e1", " \"s\"", "[ ]", "{}"]
    names: [6]str = ["null", "bool", "number", "string", "array", "object"]
    starts: [6]int = [2, 1, 1, 1, 0, 0]
    for k in 0..6 {
        var d := Decoder.New(texts[k])
        kind := try d.Peek()
        Assert(KindName(kind) == names[k])
        Assert(d.Offset() == starts[k])
        try d.SkipValue(sys.arena)
        try d.End()
    }
    var bad := Decoder.New("  x")
    match bad.Peek() {
        ok(_) { Assert(false) }
        err(Syntax(offset)) { Assert(offset == 2) }
    }
}

test "the scalar readers read strict values and leave the decoder after them" (sys: &System) {
    text := "[-9223372036854775808, 18446744073709551615, 2.5, 1e-1, true, null, \"a\\u0062\\n\", 12.50]"
    var d := Decoder.New(text)
    var c := try d.BeginArray()
    Assert(try d.NextElem(mut c))
    lo := try d.ReadI64()
    Assert(lo == -9223372036854775807 - 1)
    Assert(try d.NextElem(mut c))
    hi := try d.ReadU64()
    Assert(hi == 18446744073709551615)
    Assert(try d.NextElem(mut c))
    f := try d.ReadF64()
    Assert(f == 2.5)
    Assert(try d.NextElem(mut c))
    g := try d.ReadF32()
    Assert(g == Cast[f32](0.1))
    Assert(try d.NextElem(mut c))
    Assert(try d.ReadBool())
    Assert(try d.NextElem(mut c))
    Assert(try d.TryNull())
    Assert(try d.NextElem(mut c))
    s := try d.ReadStr(sys.arena)
    Assert(s == "ab\n")
    Assert(try d.NextElem(mut c))
    num := try d.ReadNumber()
    Assert(num == "12.50")
    more := try d.NextElem(mut c)
    Assert(!more)
    Assert(c.Count() == 8)
    try d.End()
}

test "a Mismatch is at the value's first byte and leaves the decoder after it" (sys: &System) {
    text := "[ \"7\", {\"a\": [1]}, 1.0, -0, 256, 7]"
    var d := Decoder.New(text)
    var c := try d.BeginArray()
    Assert(try d.NextElem(mut c))
    Assert(MismatchAt(d.ReadI64()) == 2)
    Assert(try d.NextElem(mut c))
    Assert(MismatchAt(d.ReadI64()) == 7)
    Assert(try d.NextElem(mut c))
    Assert(MismatchAt(d.ReadI64()) == 19)
    Assert(try d.NextElem(mut c))
    Assert(UnsignedMismatchAt(d.ReadU64()) == 24)
    Assert(try d.NextElem(mut c))
    Assert(MismatchAt(d.ReadIntRange(0, 255)) == 28)
    Assert(try d.NextElem(mut c))
    seven := try d.ReadIntRange(0, 255)
    Assert(seven == 7)
    more := try d.NextElem(mut c)
    Assert(!more)
    try d.End()
}

test "ReadStrBorrowed decodes only a string with an escape" (sys: &System) {
    var d := Decoder.New("[\"plain\", \"t\\tab\", \"\\ud83d\\ude00\"]")
    var c := try d.BeginArray()
    Assert(try d.NextElem(mut c))
    plain := try d.ReadStrBorrowed(sys.arena)
    Assert(plain == "plain")
    Assert(try d.NextElem(mut c))
    tab := try d.ReadStrBorrowed(sys.arena)
    Assert(tab == "t\tab")
    Assert(try d.NextElem(mut c))
    pair := try d.ReadStrBorrowed(sys.arena)
    Assert(pair == "\u{1F600}")
    more := try d.NextElem(mut c)
    Assert(!more)
}

test "NextKey gives each key, its quote's offset and the count" (sys: &System) {
    text := "{ \"a\" : 1 , \"b\\u0063\":{\"x\":[]} }"
    var d := Decoder.New(text)
    var o := try d.BeginObject(sys.arena)
    Assert(o.Open() == 0)
    k1 := (try d.NextKey(sys.arena, mut o)).Must()
    Assert(k1 == "a" && o.Key() == 2)
    one := try d.ReadI64()
    Assert(one == 1)
    k2 := (try d.NextKey(sys.arena, mut o)).Must()
    Assert(k2 == "bc" && o.Key() == 12)
    try d.SkipValue(sys.arena)
    end := try d.NextKey(sys.arena, mut o)
    Assert(end.IsNone())
    Assert(o.Count() == 2)
    try d.End()
}

test "End refuses text after the value" (sys: &System) {
    var d := Decoder.New("1 2")
    one := try d.ReadI64()
    Assert(one == 1)
    match d.End() {
        ok(_) { Assert(false) }
        err(Syntax(offset)) { Assert(offset == 2) }
    }
}

test "With clamps max_depth to 0..MaxDepth" (sys: &System) {
    var o := DecodeOptions.Default()
    o.max_depth = -1
    var flat := Decoder.With("[]", o)
    match flat.SkipValue(sys.arena) {
        ok(_) { Assert(false) }
        err(Depth(offset)) { Assert(offset == 0) }
        err(_) { Assert(false) }
    }
    var scalar := Decoder.With("7", o)
    seven := try scalar.ReadI64()
    Assert(seven == 7)
    o.max_depth = 1000000
    buf := try sys.arena.Slice[u8](2 * (MaxDepth + 1))
    for k in 0..MaxDepth + 1 {
        buf[k] = 0x5B
        buf[MaxDepth + 1 + k] = 0x5D
    }
    deep := try str.From(buf[..])
    var d := Decoder.With(deep, o)
    match d.SkipValue(sys.arena) {
        ok(_) { Assert(false) }
        err(Depth(offset)) { Assert(offset == MaxDepth) }
        err(_) { Assert(false) }
    }
    var fits := Decoder.With(deep[1..deep.Len() - 1], o)
    try fits.SkipValue(sys.arena)
    try fits.End()
}

// KeyFaultAt is the offset of a DuplicateKey (dup) or a TooManyKeys (not
// dup), or -2 for any other result.
KeyFaultAt(r: Error!void, dup: bool): int {
    return match r {
        ok(_) { -2 }
        err(DuplicateKey(offset)) { if dup { offset } else { -2 } }
        err(TooManyKeys(offset)) { if dup { -2 } else { offset } }
        err(_) { -2 }
    }
}

test "while keys are checked a Mismatch leaves the decoder at the value for SkipValue" (sys: &System) {
    // The object repeats "a" (the second at 8) and has two keys; 7 is at 15.
    text := "[{\"a\":1,\"a\":2},7]"
    for k in 0..2 {
        dup := k == 0
        var o := DecodeOptions.Default()
        if dup {
            o.reject_duplicate_keys = true
        } else {
            o.max_keys = 1
        }
        var d := Decoder.With(text, o)
        var c := try d.BeginArray()
        Assert(try d.NextElem(mut c))
        Assert(MismatchAt(d.ReadI64()) == 1)
        Assert(d.Offset() == 1)
        Assert(KeyFaultAt(d.SkipValue(sys.arena), dup) == 8)
        // Reading on without SkipValue finds the object, never the 7.
        var on := Decoder.With(text, o)
        var oc := try on.BeginArray()
        Assert(try on.NextElem(mut oc))
        Assert(MismatchAt(on.ReadI64()) == 1)
        match on.NextElem(mut oc) {
            ok(_) { Assert(false) }
            err(Syntax(offset)) { Assert(offset == 1) }
        }
        // A number of the wrong range is left in place too, and skipped.
        var n := Decoder.With("[1.0, 256, -1, 7]", o)
        var nc := try n.BeginArray()
        Assert(try n.NextElem(mut nc))
        Assert(MismatchAt(n.ReadI64()) == 1)
        Assert(n.Offset() == 1)
        try n.SkipValue(sys.arena)
        Assert(try n.NextElem(mut nc))
        Assert(MismatchAt(n.ReadIntRange(0, 255)) == 6)
        Assert(n.Offset() == 6)
        try n.SkipValue(sys.arena)
        Assert(try n.NextElem(mut nc))
        Assert(UnsignedMismatchAt(n.ReadU64()) == 11)
        Assert(n.Offset() == 11)
        try n.SkipValue(sys.arena)
        Assert(try n.NextElem(mut nc))
        seven := try n.ReadI64()
        Assert(seven == 7)
        Assert(!(try n.NextElem(mut nc)))
        try n.End()
    }
    // With the default options the decoder is past the value, as before.
    var lax := Decoder.New(text)
    var lc := try lax.BeginArray()
    Assert(try lax.NextElem(mut lc))
    Assert(MismatchAt(lax.ReadI64()) == 1)
    Assert(lax.Offset() == 14)
    Assert(try lax.NextElem(mut lc))
    seven := try lax.ReadI64()
    Assert(seven == 7)
    Assert(!(try lax.NextElem(mut lc)))
    try lax.End()
}

test "SkipValue checks keys inside the value only while asked to" (sys: &System) {
    var t := Text.New(sys.arena)
    try t.Push("[{")
    for k in 0..100 {
        if k > 0 {
            try t.Push(",")
        }
        key := try sys.arena.Fmt("\"k{k}\"", (k))
        num := try sys.arena.Fmt("{k}", (k))
        try {
            t.Push(key)
            t.Push(":{")
            t.Push(key)
            t.Push(":")
            t.Push(num)
            t.Push("}")
        }
    }
    at := t.Len() + 1
    try t.Push(",\"k\\u0035\":0}]")
    text := t.Done()
    var lax := Decoder.New(text)
    try lax.SkipValue(sys.arena)
    try lax.End()
    var o := DecodeOptions.Default()
    o.reject_duplicate_keys = true
    var strict := Decoder.With(text, o)
    match strict.SkipValue(sys.arena) {
        ok(_) { Assert(false) }
        err(DuplicateKey(offset)) { Assert(offset == at) }
        err(_) { Assert(false) }
    }
    o.reject_duplicate_keys = false
    o.max_keys = 99
    var keys := Decoder.With(text, o)
    match keys.SkipValue(sys.arena) {
        ok(_) { Assert(false) }
        err(TooManyKeys(offset)) { Assert(text[offset..offset + 5] == "\"k99\"") }
        err(_) { Assert(false) }
    }
}

test "key limits on skipped objects do not retain decoded keys" (sys: &System) {
    var text := Text.New(sys.arena)
    try text.Push("[")
    for i in 0..4096 {
        if i > 0 {
            try text.Push(",")
        }
        try text.Push("{\"\\u0061\\u0062\\u0063\":1,\"b\":[{\"b\":true}]}")
    }
    try text.Push("]")
    // A single arena chunk fits. The decoded keys together would need
    // three times its capacity if a skip kept them until the end.
    fixed := mem.Fixed.New(try sys.arena.Slice[u8](8192))
    var scratch := try Arena.NewIn(fixed.Alloc())
    defer scratch.Free()
    var opts := DecodeOptions.Default()
    opts.max_keys = 2
    var d := Decoder.With(text.Str(), opts)
    try d.SkipValue(&scratch)
    try d.End()
}

test "a skip counts keys independently per object and validates skipped escapes" (sys: &System) {
    var opts := DecodeOptions.Default()
    opts.max_keys = 1
    for dup in [false, true] {
        opts.reject_duplicate_keys = dup
        var d := Decoder.With("[{\"a\":{\"a\":1}},{\"a\":2,\"b\":3}]", opts)
        Assert(KeyFaultAt(d.SkipValue(sys.arena), false) == 22)
        var bad := Decoder.With("{\"\\ud800\":0}", opts)
        match bad.SkipValue(sys.arena) {
            err(Syntax(offset)) { Assert(offset == 2) }
            _ { Assert(false) }
        }
        var trailing := Decoder.With("{\"a\":1,}", opts)
        match trailing.SkipValue(sys.arena) {
            err(Syntax(offset)) { Assert(offset == 7) }
            _ { Assert(false) }
        }
    }
}
