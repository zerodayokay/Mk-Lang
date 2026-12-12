// Why: a caller-supplied Source must obey the same read, failure and EOF
// contracts as readers over files and strings.
// What: public Source construction, buffered and direct reads and errors.
// How: a source with a small payload fails or breaks the count contract
// once. A retry must start from the same byte without another allocation.

struct TrSource {
    next: int
    calls: int
    interrupt: int
}

TrFill(s: mut TrSource, io: Io, dst: mut []u8): ReadError!int {
    _ = io
    s.calls += 1
    if s.calls == 1 {
        match s.interrupt {
            1 { fail ReadError }
            2 { return dst.Len() + 1 }
            3 { return -1 }
            _ {}
        }
    }
    bytes := "abc\ndef".AsBytes()
    var n := bytes.Len() - s.next
    if n > dst.Len() {
        n = dst.Len()
    }
    (mut dst[..n]).CopyFrom(bytes[s.next..s.next + n])
    s.next += n
    return n
}

const TrPort = Source[TrSource].New(TrFill)

test "Source rejects invalid counts and allows a retry at the first byte" (sys: &System) {
    for cap in [0, 4] {
        for mode in [1, 2, 3] {
            var state := TrSource(next: 0, calls: 0, interrupt: mode)
            var buf: [4]u8 = [0; 4]
            var r := (&TrPort).Reader(sys.io, mut state, mut buf[..cap])
            var dst: [2]u8 = [0; 2]
            Assert((try r.Read(mut dst[..0])) == 0)
            n := r.Read(mut dst) else { -99 }
            Assert(n == -99)
            Assert((try r.Read(mut dst)) == 2)
            Assert(str.From(&dst).Must() == "ab")
            Assert((try r.Read(mut dst)) == 2)
            Assert(str.From(&dst).Must() == "c\n")
            Assert(state.next == 4)
            Assert(state.calls == (if cap == 0 { 3 } else { 2 }))
        }
    }
}

test "Source can supply complete lines with and without lookahead" (sys: &System) {
    for cap in [0, 3, 4] {
        var state := TrSource(next: 0, calls: 0, interrupt: 0)
        var buf: [4]u8 = [0; 4]
        var r := (&TrPort).Reader(sys.io, mut state, mut buf[..cap])
        Assert((try r.Line(sys.arena)).Must() == "abc")
        Assert((try r.Line(sys.arena)).Must() == "def")
        Assert((try r.Line(sys.arena)).IsNone())
        Assert(state.next == 7)
    }
}
