// Why: a Brotli stream comes from whoever sent it, so decoding one must end
// in a documented result whatever its bytes, hold no more memory than what
// the decoder keeps, and turn every allocation the arena refuses into
// OutOfMemory, never a wrong output.
//
// What: the fuzz target FuzzBrotliMem, the test that runs it over seeds
// built here (one block type over many commands, dictionary references
// that emit no bytes, tree sets and context maps that grow from one
// meta-block to the next, and stored streams), the memory of a decode of
// 2^24 + 1 commands, and a constructor whose arena could not give the
// input buffer, read through Read, through a Reader and through
// BrotliContent's wrap.
//
// How: every decode runs in an arena over a mem.Failing over a mem.Limit,
// once with no failure and then once per request number until a run makes
// no request with that number. Results are compared by kind, length and
// CRC-32; the bytes held are checked against what the decoder keeps.

import std.core
import std.hash
import std.mem
import std.testing

// BrFzOutMax is the output limit of each decode of the fuzz target.
const BrFzOutMax = 8192

// BrFzBudget is the mem.Limit each decode of the fuzz target runs under. A
// decode of at most BrFzOutMax bytes holds its input buffer, its output, a
// window of at most 16 KiB and one meta-block's prefix tables (768 trees at
// most), a few MiB in the worst case: no decode may reach this budget.
const BrFzBudget = 33554432

// BrFzSlack is the bytes an arena may hold over four times what the
// decoder keeps (every buffer doubles as it grows, and the arena's chunks
// at most double what they are asked for): the chunk records and the
// unused part of the newest chunk.
const BrFzSlack = 65536

// BrFzMaxTrees, BrFzMaxCmapL and BrFzMaxCmapD are the most prefix trees and
// context-map bytes one meta-block can declare: 256 literal trees, 256
// insert-and-copy block types and 256 distance trees; 64 literal and 4
// distance contexts for each of 256 block types.
const BrFzMaxTrees = 768
const BrFzMaxCmapL = 16384
const BrFzMaxCmapD = 1024

// BrFzRes is one decode's outcome: kind 0 for success, else BrErrKind's
// code; n and crc describe the output of a success.
struct BrFzRes {
    kind: int
    n: int
    crc: u32
}

const BrFzOom = BrFzRes(kind: 4, n: 0, crc: 0)

BrFzSame(x: BrFzRes, y: BrFzRes): bool {
    return x.kind == y.kind && x.n == y.n && x.crc == y.crc
}

// BrFzOneShot decodes data with Brotli in an arena over al.
BrFzOneShot(al: &Alloc, data: []u8): BrFzRes {
    var d := Arena.NewIn(al) else {
        return BrFzOom
    }
    var res := BrFzOom
    match Brotli(&d, data, BrFzOutMax) {
        ok(out) { res = BrFzRes(kind: 0, n: out.Len(), crc: hash.Crc32(out)) }
        err(e) { res = BrFzRes(kind: BrErrKind(e), n: 0, crc: 0) }
    }
    d.Free()
    return res
}

// BrFzDrain reads dec to its end one byte at a time into out: TooLarge
// when the stream has more than out.Len() bytes, as Brotli's limit.
BrFzDrain(dec: mut BrotliDecoder, r: mut Reader, out: mut []u8): BrFzRes {
    var n := 0
    var one: [1]u8 = [0]
    for {
        got := dec.Read(r, mut one) else {
            if err := dec.Cause() {
                return BrFzRes(kind: BrErrKind(err), n: 0, crc: 0)
            }
            return BrFzRes(kind: 2, n: 0, crc: 0)
        }
        if got == 0 {
            return BrFzRes(kind: 0, n: n, crc: hash.Crc32(out[0..n]))
        }
        if n == out.Len() {
            return BrFzRes(kind: 3, n: 0, crc: 0)
        }
        out[n] = one[0]
        n += 1
    }
}

// BrFzCheckHeld asserts that held, the bytes an arena holds for decoder
// state s, stays within four times what s keeps plus BrFzSlack, and that
// each buffer of s is within the most a stream can make it need.
BrFzCheckHeld(s: &BState, held: int) {
    var live := s.win_cap + 4 * s.pool_cap + core.SizeOfT[BTree]() * s.trees_cap + s.cmap_l_cap + s.cmap_d_cap
    if s.in_buf.IsSome() {
        live += BInBufCap
    }
    Assert(held <= 4 * live + BrFzSlack)
    Assert(s.trees_cap <= BrFzMaxTrees && s.cmap_l_cap <= BrFzMaxCmapL && s.cmap_d_cap <= BrFzMaxCmapD)
    // The window grows to the first power of two past the bytes written.
    Assert(s.win_cap <= 1024 || s.win_cap <= 2 * s.total_written)
}

// BrFzStreamed decodes data with a BrotliDecoder in an arena over al,
// reading one input byte at a time, into out. Before it frees the arena it
// checks the bytes lim holds against the decoder's state.
BrFzStreamed(lim: &mem.Limit, al: &Alloc, io: Io, data: []u8, out: mut []u8): BrFzRes {
    var d := Arena.NewIn(al) else {
        return BrFzOom
    }
    var src := BrPieceSrc(data: data, off: 0, step: 1)
    var rbuf: [1]u8 = [0]
    var r := (&BrPiecePort).Reader(io, mut src, mut rbuf)
    var dec := BrotliDecoder.New(&d)
    res := BrFzDrain(mut dec, mut r, out)
    BrFzCheckHeld(dec.f.Ref(), lim.Bytes())
    d.Free()
    return res
}

// BrFzStoredStream is a Brotli stream of x (at most 65,536 bytes) as one
// uncompressed meta-block and an empty last one: the stream an encoder
// that does not compress writes.
BrFzStoredStream(a: &Arena, x: []u8): OutOfMemory![]u8 from a {
    var buf := List[u8].New(a)
    var w := BrFzAcc(acc: 0, n: 0)
    try BrFzPut(mut buf, mut w, 0, 1)
    if x.Len() > 0 {
        try BrFzPut(mut buf, mut w, 0, 1)
        try BrFzPut(mut buf, mut w, 0, 2)
        try BrFzPut(mut buf, mut w, x.Len() - 1, 16)
        try BrFzPut(mut buf, mut w, 1, 1)
        try BrFzFlush(mut buf, mut w)
        for b in x {
            try buf.Push(b)
        }
    }
    try BrFzPut(mut buf, mut w, 3, 2)
    try BrFzFlush(mut buf, mut w)
    return buf.Done()[..]
}

// FuzzBrotliMem decodes data with Brotli and with a BrotliDecoder fed one
// byte at a time, under a mem.Limit and then failing each allocation in
// turn. Each result is a documented one and the two agree; with a failure
// a result is OutOfMemory or the one without; OutOfMemory needs a failure;
// the arena's bytes stay within what the decoder keeps and all come back.
// It then checks that the stored stream of data's first bytes decodes to
// them.
FuzzBrotliMem(sys: &System, data: []u8) {
    h := sys.heap.Alloc()
    a := sys.arena
    out := a.Slice[u8](BrFzOutMax).Must()
    lim := mem.Limit.New(h, BrFzBudget)
    base1 := BrFzOneShot(lim.Alloc(), data)
    Assert(lim.Bytes() == 0)
    base2 := BrFzStreamed(&lim, lim.Alloc(), sys.io, data, mut out[..])
    Assert(lim.Bytes() == 0)
    Assert(base1.kind >= 0 && base1.kind <= 3)
    Assert(BrFzSame(base1, base2))
    var at := 0
    for {
        f := mem.Failing.New(lim.Alloc(), at)
        r1 := BrFzOneShot(f.Alloc(), data)
        failed1 := f.Failed()
        Assert(BrFzSame(r1, base1) || (r1.kind == 4 && failed1 > 0))
        Assert(lim.Bytes() == 0)
        r2 := BrFzStreamed(&lim, f.Alloc(), sys.io, data, mut out[..])
        Assert(BrFzSame(r2, base2) || (r2.kind == 4 && f.Failed() > failed1))
        Assert(lim.Bytes() == 0)
        if f.Failed() == 0 {
            break
        }
        at += 1
    }
    x := data[0.. if data.Len() < BrFzOutMax { data.Len() } else { BrFzOutMax }]
    got := Brotli(a, BrFzStoredStream(a, x).Must(), BrFzOutMax).Must()
    Assert(BrEq(got, x))
}

test "FuzzBrotliMem" (sys: &System) {
    testing.FuzzSys(sys, FuzzBrotliMem)
}

// BrFzAcc holds the bits not yet written as a byte, LSB first.
struct BrFzAcc {
    acc: int
    n: int
}

// BrFzPut appends the low nbits (0..24) bits of v, LSB first.
BrFzPut(buf: mut List[u8], w: mut BrFzAcc, v: int, nbits: int): OutOfMemory!void {
    w.acc = w.acc | ((v & ((1 << nbits) - 1)) << w.n)
    w.n += nbits
    for w.n >= 8 {
        try buf.Push(Trunc[u8](w.acc & 0xFF))
        w.acc = w.acc >> 8
        w.n -= 8
    }
}

// BrFzFlush pads the bits written to a whole byte with zeros.
BrFzFlush(buf: mut List[u8], w: mut BrFzAcc): OutOfMemory!void {
    if w.n > 0 {
        try BrFzPut(buf, w, 0, 8 - w.n)
    }
}

// BrFzPutVlc writes v (1..256) as RFC 7932's variable-length code.
BrFzPutVlc(buf: mut List[u8], w: mut BrFzAcc, v: int): OutOfMemory!void {
    if v == 1 {
        try BrFzPut(buf, w, 0, 1)
        return
    }
    var k := 0
    for (1 << (k + 1)) <= v - 1 {
        k += 1
    }
    try BrFzPut(buf, w, 1, 1)
    try BrFzPut(buf, w, k, 3)
    try BrFzPut(buf, w, v - 1 - (1 << k), k)
}

// BrFzPutTree1 writes a simple prefix code of the one symbol sym over an
// alphabet of alpha symbols: it reads no bits per symbol.
BrFzPutTree1(buf: mut List[u8], w: mut BrFzAcc, sym: int, alpha: int): OutOfMemory!void {
    try BrFzPut(buf, w, 1, 2)
    try BrFzPut(buf, w, 0, 2)
    try BrFzPut(buf, w, sym, BAlphaBits(alpha))
}

// BrFzPutCat writes the block types of one category: nb types, and when
// nb > 1 single-symbol type and length codes and a first block of 1.
BrFzPutCat(buf: mut List[u8], w: mut BrFzAcc, nb: int): OutOfMemory!void {
    try BrFzPutVlc(buf, w, nb)
    if nb > 1 {
        try BrFzPutTree1(buf, w, 0, nb + 2)
        try BrFzPutTree1(buf, w, 0, 26)
        try BrFzPut(buf, w, 0, int(BrBlkExtra[0]))
    }
}

// BrFzPutCmap writes NTREES = nt and, when nt > 1, a context map with no
// run lengths and every context on tree 0.
BrFzPutCmap(buf: mut List[u8], w: mut BrFzAcc, nt: int): OutOfMemory!void {
    try BrFzPutVlc(buf, w, nt)
    if nt > 1 {
        try BrFzPut(buf, w, 0, 1)
        try BrFzPutTree1(buf, w, 0, nt)
        try BrFzPut(buf, w, 0, 1)
    }
}

// BrFzGrowSeed is a stream of rounds meta-blocks of one literal 'A' each.
// Meta-block m (1..rounds) declares m of one thing: with what 0, m literal
// and m distance trees; with 1, m literal block types; with 2, m distance
// block types. Each has one insert-and-copy command (insert 1, copy 2,
// last distance) and no distance code is read.
BrFzGrowSeed(a: &Arena, what: int, rounds: int): OutOfMemory![]u8 from a {
    var buf := List[u8].New(a)
    var w := BrFzAcc(acc: 0, n: 0)
    try BrFzPut(mut buf, mut w, 0, 1)
    for m in 1..rounds + 1 {
        last := m == rounds
        nl := if what == 1 { m } else { 1 }
        nd := if what == 2 { m } else { 1 }
        nt := if what == 0 { m } else { 1 }
        try BrFzPut(mut buf, mut w, if last { 1 } else { 0 }, 1)
        if last {
            try BrFzPut(mut buf, mut w, 0, 1)
        }
        try BrFzPut(mut buf, mut w, 0, 2)
        try BrFzPut(mut buf, mut w, 0, 16)
        if !last {
            try BrFzPut(mut buf, mut w, 0, 1)
        }
        try BrFzPutCat(mut buf, mut w, nl)
        try BrFzPutCat(mut buf, mut w, 1)
        try BrFzPutCat(mut buf, mut w, nd)
        try BrFzPut(mut buf, mut w, 0, 6)
        for _ in 0..nl {
            try BrFzPut(mut buf, mut w, 0, 2)
        }
        try BrFzPutCmap(mut buf, mut w, nt)
        try BrFzPutCmap(mut buf, mut w, nt)
        for _ in 0..nt {
            try BrFzPutTree1(mut buf, mut w, 0x41, 256)
        }
        try BrFzPutTree1(mut buf, mut w, 8, 704)
        for _ in 0..nt {
            try BrFzPutTree1(mut buf, mut w, 0, 64)
        }
    }
    try BrFzFlush(mut buf, mut w)
    return buf.Done()[..]
}

// BrFzOneTypeSeed is BrOneTypeNew's stream with cmds commands, each a
// dictionary reference that emits no bytes, before the final one: one
// literal and one distance block type (and iac_types insert-and-copy
// types) over the whole meta-block.
BrFzOneTypeSeed(a: &Arena, iac_types: int, cmds: int): OutOfMemory![]u8 from a {
    var hw := BrBitBuf(buf: [0; 32], pos: 0)
    BrOneTypeHeader(mut hw, iac_types)
    var buf := List[u8].New(a)
    var w := BrFzAcc(acc: 0, n: 0)
    for i in 0..hw.pos {
        try BrFzPut(mut buf, mut w, int(hw.buf[i >> 3] >> Trunc[u8](i & 7)) & 1, 1)
    }
    for _ in 0..cmds {
        try BrFzPut(mut buf, mut w, 0, BrOneTypeCmdBits)
    }
    try BrFzPut(mut buf, mut w, 1 << 8, BrOneTypeCmdBits)
    try BrFzFlush(mut buf, mut w)
    return buf.Done()[..]
}

test "FuzzBrotliMem passes on its seeds" (sys: &System) {
    a := sys.arena
    want := BrOneTypeWant(a)
    for cmds in [0, 3, 1000] {
        for iac_types in [1, 2] {
            s := try BrFzOneTypeSeed(a, iac_types, cmds)
            Assert(BrEq(try Brotli(a, s, 64), want))
            FuzzBrotliMem(sys, s)
        }
    }
    for what in 0..3 {
        s := try BrFzGrowSeed(a, what, 128)
        got := try Brotli(a, s, 1024)
        Assert(got.Len() == 128 && got[0] == 0x41 && got[127] == 0x41)
        FuzzBrotliMem(sys, s)
    }
    for s in [BtSimpleUnsorted3, BtDictXforms, BtDeep15, BtBadDistNonpos, BtEmptyW24, BtBadWbits] {
        FuzzBrotliMem(sys, s)
    }
    FuzzBrotliMem(sys, b"")
    FuzzBrotliMem(sys, b"stored as it is")
}

test "Brotli: tree sets and context maps that grow each meta-block keep the decoder's memory to what it holds" (sys: &System) {
    a := sys.arena
    h := sys.heap.Alloc()
    out := try a.Slice[u8](1024)
    for what in 0..3 {
        s := try BrFzGrowSeed(a, what, 256)
        lim := mem.Limit.New(h, BrFzBudget)
        r := BrFzStreamed(&lim, lim.Alloc(), sys.io, s, mut out[..])
        Assert(r.kind == 0 && r.n == 256)
        Assert(lim.Bytes() == 0)
    }
}

test "Brotli: a BrotliDecoder whose arena could not give its input buffer takes it at the next Read" (sys: &System) {
    a := sys.arena
    h := sys.heap.Alloc()
    out := try a.Slice[u8](64)
    var retried := 0
    for at in 0..8 {
        // One failure: the next Read takes the buffer and decodes it all.
        f := mem.Failing.New(h, at)
        var d := Arena.NewIn(f.Alloc()) else {
            continue
        }
        var dec := BrotliDecoder.New(&d)
        if f.Failed() == 1 {
            Assert(dec.Cause().IsSome())
            var src := BrPieceSrc(data: BtSimpleUnsorted3, off: 0, step: 1)
            var rbuf: [1]u8 = [0]
            var r := (&BrPiecePort).Reader(sys.io, mut src, mut rbuf)
            res := BrFzDrain(mut dec, mut r, mut out[..])
            Assert(res.kind == 0 && BrEq(out[0..res.n], BtSimpleUnsorted3Exp))
            Assert(dec.Cause().IsNone())
            retried += 1
        }
        d.Free()
    }
    Assert(retried == 1)
    // Every later request fails: each Read asks again and fails with
    // OutOfMemory.
    for at in 0..8 {
        f := mem.Failing.NewFrom(h, at)
        var d := Arena.NewIn(f.Alloc()) else {
            continue
        }
        var dec := BrotliDecoder.New(&d)
        if dec.Cause().IsSome() {
            var src := BrPieceSrc(data: BtSimpleUnsorted3, off: 0, step: 1)
            var rbuf: [1]u8 = [0]
            var r := (&BrPiecePort).Reader(sys.io, mut src, mut rbuf)
            var one: [1]u8 = [0]
            for _ in 0..3 {
                before := f.Requests()
                _ = dec.Read(mut r, mut one) else {
                    Assert(BrErrKind(dec.Cause().Must()) == 4)
                    Assert(f.Requests() > before)
                    continue
                }
                Assert(false)
            }
        }
        d.Free()
    }
}

// BrFzReaderDrain reads rd to its end into out, step bytes per Read, or
// with one ReadAll when step is 0, and returns the count.
BrFzReaderDrain(rd: mut Reader, out: mut []u8, step: int): ReadError!int {
    if step == 0 {
        return try rd.ReadAll(out)
    }
    var n := 0
    for n < out.Len() {
        end := if n + step < out.Len() { n + step } else { out.Len() }
        got := try rd.Read(mut out[n..end])
        if got == 0 {
            break
        }
        n += got
    }
    return n
}

// BrFzNewDec is a BrotliDecoder in a: from New, or from NewWithLimit with
// a 64 KiB window when limited.
BrFzNewDec(a: &Arena, limited: bool): BrotliDecoder from a {
    if limited {
        return BrotliDecoder.NewWithLimit(a, 65536)
    }
    return BrotliDecoder.New(a)
}

test "Brotli: a BrotliDecoder whose arena could not give its input buffer takes it at the first read through its Reader" (sys: &System) {
    a := sys.arena
    h := sys.heap.Alloc()
    out := try a.Slice[u8](64)
    var retried := 0
    for limited in [false, true] {
        for step in [0, 1, 4] {
            for at in 0..8 {
                // One failure: the Reader's first fill takes the buffer and
                // decodes it all.
                f := mem.Failing.New(h, at)
                var d := Arena.NewIn(f.Alloc()) else {
                    continue
                }
                var dec := BrFzNewDec(&d, limited)
                if f.Failed() == 1 {
                    Assert(BrErrKind(dec.Cause().Must()) == 4)
                    var src := BrPieceSrc(data: BtSimpleUnsorted3, off: 0, step: 1)
                    var rbuf: [1]u8 = [0]
                    var r := (&BrPiecePort).Reader(sys.io, mut src, mut rbuf)
                    var dbuf: [2]u8 = [0; 2]
                    var rd := dec.Reader(mut r, mut dbuf)
                    n := BrFzReaderDrain(mut rd, mut out[..], step).Must()
                    Assert(BrEq(out[0..n], BtSimpleUnsorted3Exp))
                    Assert(dec.Cause().IsNone())
                    retried += 1
                }
                d.Free()
            }
        }
    }
    Assert(retried == 6)
    // Every later request fails: each read through the Reader asks again
    // and fails with ReadError, and Cause is OutOfMemory.
    var refused := 0
    for at in 0..8 {
        f := mem.Failing.NewFrom(h, at)
        var d := Arena.NewIn(f.Alloc()) else {
            continue
        }
        var dec := BrotliDecoder.New(&d)
        if dec.Cause().IsSome() {
            var src := BrPieceSrc(data: BtSimpleUnsorted3, off: 0, step: 1)
            var rbuf: [1]u8 = [0]
            var r := (&BrPiecePort).Reader(sys.io, mut src, mut rbuf)
            var dbuf: [2]u8 = [0; 2]
            var rd := dec.Reader(mut r, mut dbuf)
            var one: [1]u8 = [0]
            for _ in 0..3 {
                before := f.Requests()
                _ = rd.Read(mut one) else {
                    Assert(f.Requests() > before)
                    continue
                }
                Assert(false)
            }
            Assert(BrErrKind(dec.Cause().Must()) == 4)
            refused += 1
        }
        d.Free()
    }
    Assert(refused > 0)
}

// BrFzContent decodes BtSimpleUnsorted3 through BrotliContent's wrap in an
// arena over al, into out, calling wrap up to tries times while it fails.
// It counts in wraps_failed the calls that failed.
BrFzContent(al: &Alloc, io: Io, out: mut []u8, tries: int, wraps_failed: mut int): BrFzRes {
    var d := Arena.NewIn(al) else {
        return BrFzOom
    }
    res := BrFzContentIn(&d, io, out, tries, wraps_failed)
    d.Free()
    return res
}

// BrFzContentIn is BrFzContent in the arena d: kind 4 when every wrap
// failed, 5 when the Reader failed.
BrFzContentIn(d: &Arena, io: Io, out: mut []u8, tries: int, wraps_failed: mut int): BrFzRes {
    var src := BrPieceSrc(data: BtSimpleUnsorted3, off: 0, step: 1)
    var rbuf: [1]u8 = [0]
    var r := (&BrPiecePort).Reader(io, mut src, mut rbuf)
    var wbuf: [2]u8 = [0; 2]
    wrap := BrotliContent.wrap
    for _ in 0..tries {
        var cr := wrap(d, mut r, mut wbuf) else {
            *wraps_failed += 1
            continue
        }
        n := cr.ReadAll(out) else {
            return BrFzRes(kind: 5, n: 0, crc: 0)
        }
        return BrFzRes(kind: 0, n: n, crc: hash.Crc32(out[0..n]))
    }
    return BrFzOom
}

test "Brotli: BrotliContent's wrap fails with OutOfMemory when its arena cannot give the decoder's buffers, and a second wrap decodes it all" (sys: &System) {
    a := sys.arena
    h := sys.heap.Alloc()
    out := try a.Slice[u8](64)
    want := BrFzRes(kind: 0, n: BtSimpleUnsorted3Exp.Len(), crc: hash.Crc32(BtSimpleUnsorted3Exp))
    var at := 0
    var wrap_refused := 0
    for {
        // One wrap: a failed request fails wrap or the Reader, nothing else.
        f := mem.Failing.New(h, at)
        var failed1 := 0
        r1 := BrFzContent(f.Alloc(), sys.io, mut out[..], 1, mut failed1)
        if f.Failed() == 0 {
            Assert(BrFzSame(r1, want) && failed1 == 0)
            break
        }
        Assert((r1.kind == 4 && failed1 <= 1) || (r1.kind == 5 && failed1 == 0))
        // Two wraps: when the first failed, the second takes the buffers
        // the first could not and decodes the whole body.
        g := mem.Failing.New(h, at)
        var failed2 := 0
        r2 := BrFzContent(g.Alloc(), sys.io, mut out[..], 2, mut failed2)
        if failed2 == 1 {
            Assert(BrFzSame(r2, want))
            wrap_refused += 1
        }
        at += 1
    }
    Assert(wrap_refused > 0)
}

test "Brotli: 2^24 + 1 commands under one block type decode in a fixed arena budget, and each failed allocation is OutOfMemory" (sys: &System) {
    a := sys.arena
    h := sys.heap.Alloc()
    want := BrOneTypeWant(a)
    for iac_types in [1, 2] {
        lim := mem.Limit.New(h, 65536)
        var base := BrFzOom
        var at := -1
        for {
            f := mem.Failing.New(lim.Alloc(), at)
            r := BrFzOneTypeBig(&lim, f.Alloc(), sys.io, iac_types)
            if at < 0 {
                base = r
                Assert(r.kind == 0 && r.n == want.Len() && r.crc == hash.Crc32(want))
            } else {
                Assert(BrFzSame(r, base) || (r.kind == 4 && f.Failed() > 0))
            }
            Assert(lim.Bytes() == 0)
            if at >= 0 && f.Failed() == 0 {
                break
            }
            at += 1
        }
    }
}

// BrFzOneTypeBig decodes BrOneTypeNew(iac_types)'s 23 MB stream with a
// BrotliDecoder in an arena over al, 4 KiB of input at a time.
BrFzOneTypeBig(lim: &mem.Limit, al: &Alloc, io: Io, iac_types: int): BrFzRes {
    var d := Arena.NewIn(al) else {
        return BrFzOom
    }
    var src := BrOneTypeNew(iac_types)
    var rbuf: [4096]u8 = [0; 4096]
    var r := (&BrOneTypePort).Reader(io, mut src, mut rbuf)
    var dec := BrotliDecoder.New(&d)
    var out: [64]u8 = [0; 64]
    res := BrFzDrain(mut dec, mut r, mut out)
    BrFzCheckHeld(dec.f.Ref(), lim.Bytes())
    d.Free()
    return res
}
