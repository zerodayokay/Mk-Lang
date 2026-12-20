// Why: the last permitted byte does not establish EOF.
// What: Reader.ReadBounded limits, probe failures and cancellation.
// How: use the short-read and fault sources from tests_rw.mk. Compare the
// bytes returned and the position of the next read, even after an error.

// Boundaries at the stack buffer, a full scratch segment and a clipped
// segment. The port sometimes fetches past the probe into its own buffer.
test "Reader.ReadBounded checks EOF at the exact limit across short reads" (sys: &System) {
    var a := try Arena.New(sys.heap)
    defer a.Free()
    for total in [0, 1, 2, 17, 1023, 1024, 1025, 2047, 2048, 2049, 70001] {
        for limit in [-1, 0, total - 2, total - 1, total, total + 1, MaxBytes] {
            for cap in [0, 16] {
                var source := TrwSrc(next: 0, total, chunk: if cap == 0 { 13 } else { 5 })
                var ib: [16]u8 = [0; 16]
                var r := (&TrwSrcPort).Reader(sys.io, mut source, mut ib[..cap])
                got := try r.ReadBounded(&a, limit)
                var next: [1]u8 = [0]
                if limit >= total {
                    bytes := got.Must()
                    Assert(bytes.Len() == total && TrwFrom(bytes, 0))
                    Assert(try r.Read(mut next) == 0)
                } else {
                    Assert(got.IsNone())
                    consumed := if limit < 0 { 0 } else { limit + 1 }
                    if consumed < total {
                        Assert(try r.Read(mut next) == 1 && next[0] == Trunc[u8](consumed))
                    } else {
                        Assert(try r.Read(mut next) == 0)
                    }
                }
                a.Reset()
            }
        }
    }
}

TrwBoundedFails(r: mut Reader, a: &Arena, limit: int): bool {
    _ = r.ReadBounded(a, limit) else e {
        match e {
            ReadError { return true }
            OutOfMemory { return false }
        }
    }
    return false
}

test "Reader.ReadBounded propagates source and EOF probe failures" (sys: &System) {
    for at in [0, 2, 7] {
        var s := TrwUs(text: 1, chunk: 1, fail_at: at, ..zero)
        var ib: [0]u8 = []
        var r := (&TrwUsPort).Reader(sys.io, mut s, mut ib)
        Assert(TrwBoundedFails(mut r, sys.arena, 7))
        rest := (try r.ReadBounded(sys.arena, 70)).Must()
        Assert(rest.Len() == 70 - at && TrwFrom(rest, at))
    }
    var liar := TrwUs(text: 1, chunk: 7, fail_at: -1, lie: 1, ..zero)
    var buf: [8]u8 = [0; 8]
    var input := (&TrwUsPort).Reader(sys.io, mut liar, mut buf)
    Assert(TrwBoundedFails(mut input, sys.arena, 0))
    Assert(TrwBoundedFails(mut input, sys.arena, 1))
}

TrwBoundedCancel(s: mut TrwSrc, io: Io, dst: mut []u8): ReadError!int {
    if s.next >= 1025 {
        io.Yield() else fail ReadError
    }
    return try TrwSrcFill(s, io, dst)
}

const TrwBoundedPort = ReadPortMut[TrwSrc].New(TrwBoundedCancel)

test "Reader.ReadBounded releases spill storage on cancellation" (sys: &System) {
    var s := TrwSrc(next: 0, total: 2060, chunk: 1024)
    var buf: [0]u8 = []
    var r := (&TrwBoundedPort).Reader(sys.io, mut s, mut buf)
    var canceled := false
    scope group := sys.io.Scope() {
        group.Cancel()
        canceled = TrwBoundedFails(mut r, sys.arena, 2060)
    }
    Assert(canceled)
    rest := (try r.ReadBounded(sys.arena, 2060)).Must()
    Assert(rest.Len() == 1035 && TrwFrom(rest, 1025))
}
