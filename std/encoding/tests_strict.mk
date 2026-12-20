// Why: a cut may split a mark, a single scalar or the first malformed unit.
// What: StrictDecoder results, bounds, retries and interrupted I/O.
// How: compare every pair of cuts with DecodeStrict and known answers,
// poison destination bytes and drive interruptible reads and writes.

import std.core
import std.simd

// TxStream compares against the expected text as it arrives. A malformed
// stream can already have returned earlier chunks, so only compare the
// final error in that case. The same cuts exercise the replacement path.
TxStream(a: &Arena, e: Encoding, b: []u8, i: int, j: int, want: str, bad: int, loose: str) {
    var strict := e.StrictDecoder()
    var replace := e.Decoder()
    var buf: [96]u8 = [0; 96]
    var pos := 0
    var plain := 0
    var got := -1
    for chunk in [b[..i], b"", b[i..j], b[j..], b""] {
        piece := replace.Push(a, chunk, false).Must()
        Assert(piece.Len() <= loose.Len() - plain)
        Assert(loose[plain..plain + piece.Len()] == piece)
        plain += piece.Len()
        if got >= 0 {
            continue
        }
        part := strict.Push(mut buf, chunk) else err {
            got = match err {
                BadInput(offset) { offset }
                TooLarge { Panic("the fixture's UTF-8 fits the buffer") }
            }
            continue
        }
        Assert(strict.decoder.npend <= 3)
        if bad < 0 {
            Assert(want[pos..pos + part.Len()] == part)
            pos += part.Len()
        }
    }
    Assert(replace.Push(a, b"", true).Must() == loose[plain..])
    if got == -1 {
        final := strict.Finish(mut buf) else err {
            Assert(match err {
                BadInput(offset) { bad >= 0 && offset == bad }
                TooLarge { false }
            })
            return
        }
        Assert(bad == -1 && final == want[pos..])
    }
    Assert(got == bad)
}

TxCuts(a: &Arena, e: Encoding, b: []u8, want: str, bad: int) {
    match e.DecodeStrict(a, b) {
        ok(s) { Assert(bad == -1 && s == want) }
        err(BadInput(offset)) { Assert(offset == bad) }
        err(OutOfMemory) { Assert(false) }
    }
    loose := e.Decode(a, b).Must()
    for i in 0..b.Len() + 1 {
        for j in i..b.Len() + 1 {
            TxStream(a, e, b, i, j, want, bad, loose)
        }
    }
}

test "StrictDecoder agrees with DecodeStrict at every pair of cuts including empty chunks" (sys: &System) {
    a := sys.arena
    TxCuts(a, Utf8, b"", "", -1)
    TxCuts(a, Utf8, b"\xef\xbb\xbf\xef\xbb\xbf", "\u{FEFF}", -1)
    TxCuts(a, Utf8, "\u{FEFF}¢水\u{1F600}z".AsBytes(), "¢水\u{1F600}z", -1)
    TxCuts(a, Utf8, b"\xef\xbb\xbe", "\u{FEFE}", -1)
    TxCuts(a, Utf8, b"\xef\xbb", "", 0)
    TxCuts(a, Utf8, b"\xef\xbb\xbfa\xf0\x9f\x98", "", 4)
    TxCuts(a, Utf8, b"ok\xf0\x9f\x98z", "", 2)
    TxCuts(a, Utf8, b"a\xe0\x80\x80\xff", "", 1)
    TxCuts(a, Utf8, b"a\xed\xa0\x80", "", 1)
    TxCuts(a, Utf8, b"a\xf4\x90\x80\x80", "", 1)
    TxCuts(a, Utf16Le, b"\xff\xfeA\x00=\xd8\x00\xde", "A\u{1F600}", -1)
    TxCuts(a, Utf16Be, b"\xfe\xff\x00A\xd8=\xde\x00", "A\u{1F600}", -1)
    TxCuts(a, Utf16Be, b"\xff\xfe\xfe\xff", "\u{FFFE}\u{FEFF}", -1)
    TxCuts(a, Utf16Le, b"\xff\xfeA\x00=\xd8\x00", "", 4)
    TxCuts(a, Utf16Le, b"A\x00=\xd8B\x00", "", 2)
    TxCuts(a, Utf16Be, b"\xfe\xff\xdc\x00", "", 2)
    TxCuts(a, Utf16Be, b"\x00A\xd8=", "", 2)
    TxCuts(a, Utf16Be, b"\x00A\x00", "", 2)
    TxCuts(a, Windows1252, b"a\x80\xe9", "a€é", -1)
    TxCuts(a, Iso88593, b"ab\xa5", "", 2)
    TxCuts(a, XUserDefined, b"\x80\xff", "\u{F780}\u{F7FF}", -1)
    TxCuts(a, Replacement, b"", "", -1)
    TxCuts(a, Replacement, b"ab", "", 0)
    TxCuts(a, TxToy, b"\x82a\x81\x15\x83\x82b", "A\u{415}xyb", -1)
    TxCuts(a, TxToy, b"a\x81\x15\x84", "", 3)
}

test "StrictDecoder rejects a whole chunk without changing output, mark handling or offsets" (sys: &System) {
    var d := Utf8.StrictDecoder()
    var dst: [6]u8 = [0x11; 6]
    var mark: [2]u8 = [0xEF, 0xBB]
    Assert(d.Push(mut dst[..0], &mark).Must() == "")
    mark[1] = 0
    match d.Push(mut dst[..1], b"\xbfok\xf0\x9f") {
        err(TooLarge) {}
        _ { Assert(false) }
    }
    Assert(simd.Equal(&dst, b"\x11\x11\x11\x11\x11\x11"))
    Assert(d.Push(mut dst[..2], b"\xbfok\xf0\x9f").Must() == "ok")
    match d.Push(mut dst, b"\x98x") {
        err(BadInput(offset)) { Assert(offset == 5) }
        _ { Assert(false) }
    }
    // A failure after completing the pending unit must also be atomic.
    match d.Push(mut dst, b"\x98\x80!\xff") {
        err(BadInput(offset)) { Assert(offset == 10) }
        _ { Assert(false) }
    }
    match d.Push(mut dst[..4], b"\x98\x80!") {
        err(TooLarge) {}
        _ { Assert(false) }
    }
    Assert(simd.Equal(&dst, b"ok\x11\x11\x11\x11"))
    Assert(d.Push(mut dst, b"\x98\x80!").Must() == "\u{1F600}!")
    Assert(dst[5] == 0x11)
    Assert(d.Finish(mut dst[..0]).Must() == "")
    Assert(d.Push(mut dst, b"\xef\xbb\xbfz").Must() == "z")
}

test "StrictDecoder Finish rejects a pending unit and allows completion and reuse" (sys: &System) {
    var d := Utf16Le.StrictDecoder()
    var dst: [4]u8 = [0; 4]
    Assert(d.Push(mut dst, b"\xff\xfeA\x00=\xd8\x00").Must() == "A")
    for _ in 0..2 {
        match d.Finish(mut dst) {
            err(BadInput(offset)) { Assert(offset == 4) }
            _ { Assert(false) }
        }
        Assert(simd.Equal(&dst, b"A\x00\x00\x00"))
    }
    Assert(d.Push(mut dst, b"\xde").Must() == "\u{1F600}")
    Assert(d.Finish(mut dst).Must() == "")
    Assert(d.Finish(mut dst).Must() == "")
    match d.Push(mut dst, b"\x00\xdc") {
        err(BadInput(offset)) { Assert(offset == 0) }
        _ { Assert(false) }
    }
}

// A Codec can defer a one-byte unit until it learns that the stream ends.
TxFinal(b: []u8, i: int, last: bool, state: u8): (n: int, c: u32, c2: u32, state: u8) {
    n := if last || i + 1 < b.Len() { 1 } else { 0 }
    return (n, c: u32(b[i]), c2: u32(b'!'), state)
}

test "StrictDecoder Finish retries delayed codec output after a short destination" (sys: &System) {
    e := Encoding.Of(Codec(name: TxToyName, decode: TxFinal, encode: TxToyEncode))
    TxCuts(sys.arena, e, b"abc", "a!b!c!", -1)
    var d := e.StrictDecoder()
    var dst: [2]u8 = [0; 2]
    Assert(d.Push(mut dst, b"ab").Must() == "a!")
    match d.Finish(mut dst[..1]) {
        err(TooLarge) {}
        _ { Assert(false) }
    }
    Assert(simd.Equal(&dst, b"a!"))
    Assert(d.Finish(mut dst).Must() == "b!")
}

test "StrictDecoder holds one unfinished unit over a long stream and checks absolute length" (sys: &System) {
    var d := Utf8.StrictDecoder()
    var dst: [4]u8 = [0; 4]
    for _ in 0..16385 {
        Assert(d.Push(mut dst, b"\xf0\x9f\x98").Must() == "")
        Assert(d.decoder.npend == 3)
        Assert(d.Push(mut dst, b"\x80").Must() == "\u{1F600}")
        Assert(d.decoder.npend == 0)
    }
    match d.Push(mut dst, b"\xff") {
        err(BadInput(offset)) { Assert(offset == 65540) }
        _ { Assert(false) }
    }
    d.bytes = 9223372036854775806
    Assert(d.Push(mut dst, b"x").Must() == "x")
    match d.Push(mut dst, b"y") {
        err(TooLarge) {}
        _ { Assert(false) }
    }
    Assert(dst[0] == b'x' && d.bytes == 9223372036854775807)
    Assert(d.Finish(mut dst).Must() == "")
    Assert(d.Push(mut dst, b"y").Must() == "y")
}

TxReadPart(at: mut int, io: Io, buf: mut []u8): ReadError!int {
    io.Yield() else fail ReadError
    if *at == 2 {
        return 0
    }
    buf[0] = if *at == 0 { 0xC2 } else { 0xA2 }
    *at += 1
    return 1
}

struct TxOutput {
    io: Io
    writes: int
}

TxWritePart(out: mut TxOutput, bytes: []u8): WriteError!void {
    out.io.Yield() else fail WriteError
    Assert(simd.Equal(bytes, b"\xc2\xa2"))
    out.writes += 1
}

const TxInput = core.ReadPortMut[int].New(TxReadPart)
const TxSink = core.Sink[TxOutput].New(TxWritePart)

test "StrictDecoder resumes a cancelled refill and retries only the interrupted write" (sys: &System) {
    var at := 0
    var sink := TxOutput(io: sys.io, writes: 0)
    var src: [1]u8 = [0]
    var dst: [2]u8 = [0; 2]
    var rb: [0]u8 = []
    var wb: [0]u8 = []
    var r := (&TxInput).Reader(sys.io, mut at, mut rb)
    var w := (&TxSink).Writer(mut sink, mut wb)
    var d := Utf8.StrictDecoder()
    Assert(try r.Read(mut src) == 1)
    Assert(d.Push(mut dst, &src).Must() == "")
    scope sc := sys.io.Scope() {
        sc.Cancel()
        match r.Read(mut src) {
            err(ReadError) {}
            ok(_) { Assert(false) }
        }
    }
    Assert(try r.Read(mut src) == 1)
    piece := d.Push(mut dst, &src).Must()
    scope sc := sys.io.Scope() {
        sc.Cancel()
        match w.Str(piece) {
            err(WriteError) {}
            ok(_) { Assert(false) }
        }
    }
    try w.Str(piece)
    Assert(sink.writes == 1)
    Assert(try r.Read(mut src) == 0)
    Assert(d.Finish(mut dst).Must() == "")
}
