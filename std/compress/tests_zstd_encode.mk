// Why: verify RFC 8878 Zstandard compression round-trips identically through
// ZstdDecoder across edge inputs, RLE runs, compressible JSON/HTML, random
// incompressible bytes, multi-block payloads, levels, and streaming writes.
//
// What: unit tests for ZstdCompress, ZstdCompressLevel, and ZstdEncoder.
//
// How: builds deterministic test corpora in arenas, compresses with one-shot
// and streaming encoders, verifies compression ratios and non-expansion bounds,
// and decodes byte-for-byte with ZstdDecoder.New and ZstdDecoder.NewLazy.

import std.text

// ZteDecode decompresses frame with ZstdDecoder (lazy when use_lazy is true)
// and returns the decoded bytes in a.
ZteDecode(a: &Arena, frame: []u8, use_lazy: bool): Error|ReadError![]u8 from a {
    var src := Reader.Of(frame)
    var dec := if use_lazy { ZstdDecoder.NewLazy(a, 0) } else { ZstdDecoder.New(a, 0) }
    var out := try a.Slice[u8](256)
    var n := 0
    var chunk: [4096]u8 = [0; 4096]
    for {
        got := try dec.Read(mut src, mut chunk)
        if got == 0 {
            return out[0..n]
        }
        if n + got > out.Len() {
            var nc := out.Len() * 2
            for nc < n + got {
                nc = nc * 2
            }
            next := try a.Slice[u8](nc)
            (mut next[0..n]).CopyFrom(out[0..n])
            out = next
        }
        (mut out[n..n + got]).CopyFrom(chunk[0..got])
        n += got
    }
}

ZteEq(a: []u8, b: []u8): bool {
    if a.Len() != b.Len() {
        return false
    }
    for i in 0..a.Len() {
        if a[i] != b[i] {
            return false
        }
    }
    return true
}

ZteMakeJson(a: &Arena, target: int): OutOfMemory![]u8 from a {
    var t := Text.New(a)
    try t.Push("{\"items\":[")
    var idx := 0
    for t.Len() < target {
        if idx > 0 {
            try t.Push(",")
        }
        status := if idx % 3 == 0 { "active" } else if idx % 3 == 1 { "pending" } else { "completed" }
        region := if idx % 2 == 0 { "us-east-1" } else { "eu-west-1" }
        try t.Push("{\"id\":")
        s := try a.Fmt("{idx}", (idx))
        try t.Push(s)
        try t.Push(",\"name\":\"order-record-item\",\"status\":\"")
        try t.Push(status)
        try t.Push("\",\"region\":\"")
        try t.Push(region)
        try t.Push("\",\"tags\":[\"http\",\"json\",\"zstd\",\"compression\"],\"total\":1995}")
        idx += 1
    }
    try t.Push("]}")
    return t.Done().AsBytes()
}

ZteMakeHtml(a: &Arena, target: int): OutOfMemory![]u8 from a {
    var t := Text.New(a)
    try t.Push("<!DOCTYPE html><html><head><title>Catalog</title></head><body><ul class=\"list\">")
    var idx := 0
    for t.Len() < target {
        try t.Push("<li class=\"card\"><h2 class=\"title\">Product Item ")
        s := try a.Fmt("{idx}", (idx))
        try t.Push(s)
        try t.Push("</h2><p class=\"desc\">Fast streaming HTTP compression benchmark payload.</p><span class=\"price\">$24.99</span></li>\n")
        idx += 1
    }
    try t.Push("</ul></body></html>")
    return t.Done().AsBytes()
}

ZteMakeRandom(a: &Arena, n: int): OutOfMemory![]u8 from a {
    buf := try a.Slice[u8](n)
    var st: u64 = 0x9E3779B97F4A7C15
    for i in 0..n {
        st = st *% 6364136223846793005 +% 1442695040888963407
        buf[i] = Trunc[u8](st >> 56)
    }
    return buf[..]
}

test "ZstdCompress round-trips empty, 1-byte, tiny, and RLE 100 KiB payloads" (sys: &System) {
    a := sys.arena
    // Empty
    c_empty := try ZstdCompress(a, b"")
    d_empty := try ZteDecode(a, c_empty, true)
    Assert(d_empty.Len() == 0)

    // 1-byte
    c_one := try ZstdCompress(a, b"Z")
    d_one := try ZteDecode(a, c_one, true)
    Assert(ZteEq(d_one, b"Z"))

    // Tiny
    tiny := b"hello, zstd world! hello, zstd world!"
    c_tiny := try ZstdCompress(a, tiny)
    d_tiny := try ZteDecode(a, c_tiny, false)
    Assert(ZteEq(d_tiny, tiny))

    // 100 KiB RLE run
    rle_in := try a.Slice[u8](102400)
    rle_in.Fill(b'A')
    c_rle := try ZstdCompress(a, rle_in[..])
    Assert(c_rle.Len() < 64)
    d_rle := try ZteDecode(a, c_rle, true)
    Assert(ZteEq(d_rle, rle_in[..]))
}

test "ZstdCompress achieves strong compression on 64 KiB JSON and HTML and no blowup on random" (sys: &System) {
    a := sys.arena
    // 64 KiB JSON across levels 0..3
    json_raw := try ZteMakeJson(a, 65536)
    for lvl in [0, 1, 2, 3] {
        comp := try ZstdCompressLevel(a, json_raw, lvl)
        dec := try ZteDecode(a, comp, true)
        Assert(ZteEq(dec, json_raw))
        if lvl >= 1 {
            // Must compress below 35% of raw size.
            Assert(comp.Len() * 100 < json_raw.Len() * 35)
        }
    }

    // 64 KiB HTML
    html_raw := try ZteMakeHtml(a, 65536)
    html_comp := try ZstdCompress(a, html_raw)
    Assert(html_comp.Len() * 100 < html_raw.Len() * 35)
    html_dec := try ZteDecode(a, html_comp, false)
    Assert(ZteEq(html_dec, html_raw))

    // 64 KiB incompressible random bytes: must not blow up
    rnd_raw := try ZteMakeRandom(a, 65536)
    rnd_comp := try ZstdCompress(a, rnd_raw)
    Assert(rnd_comp.Len() <= rnd_raw.Len() + 64)
    rnd_dec := try ZteDecode(a, rnd_comp, true)
    Assert(ZteEq(rnd_dec, rnd_raw))

    json_comp := try ZstdCompress(a, json_raw)
    try sys.Print("zstd ratios: json={jc}/{jr} ({jp}%) html={hc}/{hr} ({hp}%) rnd={rc}/{rr}\n", (
        jc: json_comp.Len(), jr: json_raw.Len(), jp: json_comp.Len() * 100 / json_raw.Len(),
        hc: html_comp.Len(), hr: html_raw.Len(), hp: html_comp.Len() * 100 / html_raw.Len(),
        rc: rnd_comp.Len(), rr: rnd_raw.Len(),
    ))
}

test "ZstdCompress handles FCS/block boundaries and high-byte UTF-8 payloads" (sys: &System) {
    a := sys.arena
    // FCS and block-size boundaries
    base := try ZteMakeJson(a, 140000)
    for sz in [
        0,
        1,
        2,
        3,
        4,
        15,
        16,
        31,
        32,
        63,
        255,
        256,
        1023,
        1024,
        4096,
        65791,
        65792,
        131071,
        131072,
        131073,
    ] {
        slice := base[0..sz]
        c := try ZstdCompress(a, slice)
        d := try ZteDecode(a, c, true)
        Assert(ZteEq(d, slice))
    }
    // UTF-8 high bytes (>= 0x80) mixed with ASCII
    var t := Text.New(a)
    for i in 0..400 {
        try t.Push("{\"city\":\"München — 東京 — São Paulo\",\"id\":")
        s := try a.Fmt("{i}", (i))
        try t.Push(s)
        try t.Push("}\n")
    }
    utf8_raw := t.Done().AsBytes()
    utf8_comp := try ZstdCompress(a, utf8_raw)
    Assert(utf8_comp.Len() * 100 < utf8_raw.Len() * 35)
    utf8_dec := try ZteDecode(a, utf8_comp, true)
    Assert(ZteEq(utf8_dec, utf8_raw))
}

test "ZstdCompress handles multi-block > 256 KiB mixed payloads" (sys: &System) {
    a := sys.arena
    // 320 KiB: JSON + random + RLE + JSON (spans 3 blocks > 256 KiB)
    j1 := try ZteMakeJson(a, 140000)
    r1 := try ZteMakeRandom(a, 50000)
    h1 := try ZteMakeHtml(a, 140000)
    total := j1.Len() + r1.Len() + 16384 + h1.Len()
    mix := try a.Slice[u8](total)
    var off := 0
    (mut mix[off..off + j1.Len()]).CopyFrom(j1)
    off += j1.Len()
    (mut mix[off..off + r1.Len()]).CopyFrom(r1)
    off += r1.Len()
    (mut mix[off..off + 16384]).Fill(b'Q')
    off += 16384
    (mut mix[off..off + h1.Len()]).CopyFrom(h1)

    comp := try ZstdCompress(a, mix[..])
    Assert(comp.Len() * 100 < total * 45)
    dec := try ZteDecode(a, comp, true)
    Assert(ZteEq(dec, mix[..]))
}

test "ZstdEncoder streams chunked writes, Flush, Finish, and empty frames" (sys: &System) {
    a := sys.arena
    src := try ZteMakeJson(a, 280000)
    out_buf := try a.Slice[u8](src.Len() + 4096)
    var sink := text.Capped.New(out_buf)
    var w := sink.Writer()
    var enc := try ZstdEncoder.New(a, 3)
    onerr enc.Abandon()
    var p := 0
    var step := 7777
    for p < src.Len() {
        k := if src.Len() - p < step { src.Len() - p } else { step }
        try enc.Write(mut w, src[p..p + k])
        if p == step * 3 {
            try enc.Flush(mut w)
        }
        p += k
    }
    try enc.Finish(mut w)
    packed := sink.Bytes()
    Assert(packed.Len() * 100 < src.Len() * 35)
    dec := try ZteDecode(a, packed, true)
    Assert(ZteEq(dec, src))

    // Empty streaming frame
    var ebuf: [64]u8 = [0; 64]
    var esink := text.Capped.New(mut ebuf)
    var ew := esink.Writer()
    var eenc := try ZstdEncoder.New(a, 3)
    onerr eenc.Abandon()
    try eenc.Finish(mut ew)
    edec := try ZteDecode(a, esink.Bytes(), true)
    Assert(edec.Len() == 0)
}
