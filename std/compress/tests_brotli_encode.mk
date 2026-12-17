// Why: verify RFC 7932 Brotli compression round-trips identically through
// Brotli and BrotliDecoder across edge inputs, repetitive 100 KiB payloads,
// compressible JSON/HTML, incompressible random bytes, multi-metablock
// payloads, levels, and streaming writes.
//
// What: unit tests for BrotliCompress, BrotliCompressLevel, and BrotliEncoder.
//
// How: reuses the deterministic corpus builders from tests_zstd_encode.mk,
// asserts compression ratio and non-expansion guarantees, and verifies
// byte-for-byte decoding via Brotli and BrotliDecoder.

import std.text

BreDecodeStream(a: &Arena, comp: []u8): Error|ReadError![]u8 from a {
    var src := Reader.Of(comp)
    var dec := BrotliDecoder.New(a)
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

test "BrotliCompress round-trips empty, 1-byte, tiny, and repetitive 100 KiB payloads" (sys: &System) {
    a := sys.arena
    // Empty (canonical 1-byte stream 0x06)
    c_empty := try BrotliCompress(a, b"")
    Assert(c_empty.Len() == 1 && c_empty[0] == 0x06)
    d_empty := try Brotli(a, c_empty, 1024)
    Assert(d_empty.Len() == 0)

    // 1-byte
    c_one := try BrotliCompress(a, b"B")
    d_one := try Brotli(a, c_one, 1024)
    Assert(ZteEq(d_one, b"B"))

    // Tiny
    tiny := b"hello, brotli world! hello, brotli world!"
    c_tiny := try BrotliCompress(a, tiny)
    d_tiny := try Brotli(a, c_tiny, 1024)
    Assert(ZteEq(d_tiny, tiny))

    // 100 KiB repetitive run
    rep_in := try a.Slice[u8](102400)
    rep_in.Fill(b'A')
    c_rep := try BrotliCompress(a, rep_in[..])
    Assert(c_rep.Len() < 128)
    d_rep := try Brotli(a, c_rep, 131072)
    Assert(ZteEq(d_rep, rep_in[..]))
}

test "BrotliCompress achieves strong compression on 64 KiB JSON and HTML and no blowup on random" (sys: &System) {
    a := sys.arena
    json_raw := try ZteMakeJson(a, 65536)
    for lvl in [0, 1, 2, 3, 4] {
        comp := try BrotliCompressLevel(a, json_raw, lvl)
        dec := try Brotli(a, comp, 131072)
        Assert(ZteEq(dec, json_raw))
        if lvl >= 1 {
            Assert(comp.Len() * 100 < json_raw.Len() * 35)
        }
    }

    html_raw := try ZteMakeHtml(a, 65536)
    html_comp := try BrotliCompress(a, html_raw)
    Assert(html_comp.Len() * 100 < html_raw.Len() * 35)
    html_dec := try Brotli(a, html_comp, 131072)
    Assert(ZteEq(html_dec, html_raw))

    rnd_raw := try ZteMakeRandom(a, 65536)
    rnd_comp := try BrotliCompress(a, rnd_raw)
    Assert(rnd_comp.Len() <= rnd_raw.Len() + 64)
    rnd_dec := try Brotli(a, rnd_comp, 131072)
    Assert(ZteEq(rnd_dec, rnd_raw))

    json_comp := try BrotliCompress(a, json_raw)
    try sys.Print("brotli ratios: json={jc}/{jr} ({jp}%) html={hc}/{hr} ({hp}%) rnd={rc}/{rr}\n", (
        jc: json_comp.Len(), jr: json_raw.Len(), jp: json_comp.Len() * 100 / json_raw.Len(),
        hc: html_comp.Len(), hr: html_raw.Len(), hp: html_comp.Len() * 100 / html_raw.Len(),
        rc: rnd_comp.Len(), rr: rnd_raw.Len(),
    ))
}

test "BrotliCompress handles boundary lengths, UTF-8, and multi-metablock > 256 KiB payloads" (sys: &System) {
    a := sys.arena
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
        1024,
        65519,
        65520,
        65535,
        65536,
        65537,
        131072,
    ] {
        slice := base[0..sz]
        c := try BrotliCompress(a, slice)
        d := try Brotli(a, c, 262144)
        Assert(ZteEq(d, slice))
    }

    // 320 KiB mixed payload across 5+ meta-blocks (> 256 KiB)
    j1 := try ZteMakeJson(a, 130000)
    r1 := try ZteMakeRandom(a, 65536)
    h1 := try ZteMakeHtml(a, 130000)
    total := j1.Len() + r1.Len() + 16384 + h1.Len()
    mix := try a.Slice[u8](total)
    var off := 0
    (mut mix[off..off + j1.Len()]).CopyFrom(j1)
    off += j1.Len()
    (mut mix[off..off + r1.Len()]).CopyFrom(r1)
    off += r1.Len()
    (mut mix[off..off + 16384]).Fill(b'X')
    off += 16384
    (mut mix[off..off + h1.Len()]).CopyFrom(h1)

    comp := try BrotliCompress(a, mix[..])
    Assert(comp.Len() * 100 < total * 45)
    dec := try BreDecodeStream(a, comp)
    Assert(ZteEq(dec, mix[..]))
}

test "BrotliEncoder streams chunked writes, Flush, Finish, and empty streams" (sys: &System) {
    a := sys.arena
    src := try ZteMakeJson(a, 280000)
    out_buf := try a.Slice[u8](src.Len() + 4096)
    var sink := text.Capped.New(out_buf)
    var w := sink.Writer()
    var enc := try BrotliEncoder.New(a, 4)
    onerr enc.Abandon()
    var p := 0
    var step := 6113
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
    dec := try BreDecodeStream(a, packed)
    Assert(ZteEq(dec, src))

    // Empty streaming Brotli
    var ebuf: [64]u8 = [0; 64]
    var esink := text.Capped.New(mut ebuf)
    var ew := esink.Writer()
    var eenc := try BrotliEncoder.New(a, 4)
    onerr eenc.Abandon()
    try eenc.Finish(mut ew)
    edec := try Brotli(a, esink.Bytes(), 64)
    Assert(edec.Len() == 0)
}
