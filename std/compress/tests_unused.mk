// Why: a following record can begin inside the inflater's input buffer.
// What: clean completion, short reads, truncation and framing boundaries.
// How: place a sentinel after each stream at every input cut and recover
// it from the borrowed suffix followed by whatever the reader still owns.

test "Inflater Unused is the first part of the next field" (sys: &System) {
    a := sys.arena
    body := "blackbird, blackbird, blackbird".AsBytes()
    suffix := "PK\x07\x08data".AsBytes()
    for zlib in [false, true] {
        encoded := if zlib { try Zlib(a, body) } else { try Deflate(a, body) }
        n := encoded.Len()
        src := try a.Slice[u8](n + suffix.Len())
        (mut src[..n]).CopyFrom(encoded)
        (mut src[n..]).CopyFrom(suffix)
        for cut in 1..src.Len() + 1 {
            var scratch := try a.Sub()
            defer scratch.Free()
            var z := if zlib { Inflater.NewZlib(&scratch) } else { Inflater.New(&scratch) }
            var r := Reader.Of(src[..cut])
            var out: [64]u8 = [0; 64]
            Assert(z.Unused().IsNone())
            Assert(try z.Read(mut r, mut out[..0]) == 0)
            Assert(z.Unused().IsNone())
            if cut < n {
                match z.Read(mut r, mut out) {
                    ok(_) {
                        match z.Read(mut r, mut out) {
                            ok(_) { Assert(false) }
                            err(Truncated) {}
                            err(_) { Assert(false) }
                        }
                    }
                    err(Truncated) {}
                    err(_) { Assert(false) }
                }
                Assert(z.Unused().IsNone())
                continue
            }
            Assert(try z.Read(mut r, mut out) == body.Len())
            for i in 0..body.Len() {
                Assert(out[i] == body[i])
            }
            Assert(z.Unused().IsNone())
            Assert(try z.Read(mut r, mut out) == 0)
            Assert(try z.Read(mut r, mut out) == 0)
            rest := z.Unused().Must()
            Assert(rest.Len() == cut - n)
            for i in 0..rest.Len() {
                Assert(rest[i] == suffix[i])
            }
        }
    }
}

test "Inflater Unused through a Reader spans the refill boundary" (sys: &System) {
    a := sys.arena
    for count in [0, 1, 16377, 16378, 16379, 16380, 16384, 32762, 32768, 65535] {
        var scratch := try a.Sub()
        defer scratch.Free()
        // One stored final block. A long following field occupies at least
        // one refill so the borrowed suffix and the source both matter.
        pos := count + 5
        src := try scratch.Slice[u8](pos + 20000)
        src[0] = 1
        src[1] = Trunc[u8](count)
        src[2] = Trunc[u8](count >> 8)
        src[3] = 255 - src[1]
        src[4] = 255 - src[2]
        for i in pos..src.Len() {
            src[i] = Trunc[u8](i - pos)
        }
        var r := Reader.Of(src[..])
        var z := Inflater.New(&scratch)
        var out: [101]u8 = [0; 101]
        {
            var b: [7]u8 = [0; 7]
            var decoded := z.Reader(mut r, mut b)
            var total := 0
            for {
                got := try decoded.Read(mut out)
                if got == 0 { break }
                total += got
            }
            Assert(total == count)
        }
        rest := z.Unused().Must()
        Assert(rest.Len() == (16384 - pos % 16384) % 16384)
        for i in 0..rest.Len() {
            Assert(rest[i] == Trunc[u8](i))
        }
        var next := rest.Len()
        for {
            got := try r.Read(mut out)
            if got == 0 { break }
            for i in 0..got {
                Assert(out[i] == Trunc[u8](next + i))
            }
            next += got
        }
        Assert(next == 20000)
    }
}

test "Inflater Unused follows all gzip members" (sys: &System) {
    encoded := try Gzip(sys.arena, "end".AsBytes())
    var r := Reader.Of(encoded)
    var z := Inflater.NewGzip(sys.arena)
    var out: [4]u8 = [0; 4]
    Assert(try z.Read(mut r, mut out) == 3)
    Assert(z.Unused().IsNone())
    Assert(try z.Read(mut r, mut out) == 0)
    Assert(z.Unused().Must().Len() == 0)
}
