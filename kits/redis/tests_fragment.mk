// Why: a packet boundary can split any header, payload or delimiter.
// Reading ahead must not consume even one byte of the following reply.
//
// What: generated RESP sequences checked with both decoders at every cut.
//
// How: a transport supplies two chunks and records delivered bytes. Subtract
// buffered lookahead to get the streaming cursor independently of its budget.

import std.atomic
import std.mem
import std.net

struct SplitTransport {
    data: []u8
    cut: int
    sent: &atomic.AtomicInt
}

impl net.Transport for SplitTransport {
    Read(&self, io: Io, buf: mut []u8): net.Error!int {
        pos := int(self.sent.Load())
        end := if pos < self.cut { self.cut } else { self.data.Len() }
        n := if buf.Len() < end - pos { buf.Len() } else { end - pos }
        (mut buf[..n]).CopyFrom(self.data[pos..pos + n])
        self.sent.Store(i64(pos + n))
        return n
    }

    WriteAll(&self, io: Io, data: []u8): net.Error!void {}
    Shutdown(&self, io: Io, how: net.Shutdown): net.Error!void {}
    PeerAddr(&self): ?net.Addr { return none }
    Close(&self, io: Io): net.Error!void {}
    Abandon(self) {}
}

SameBytes(x: []u8, y: []u8) {
    Assert(x.Len() == y.Len())
    for i, b in x {
        Assert(y[i] == b)
    }
}

SameFrame(x: Value, y: Value) {
    Assert(x.KindTag() == y.KindTag())
    match x {
        .Null {}
        .SimpleStr(..) | .BigNum(..) { Assert(x.AsStr().Must() == y.AsStr().Must()) }
        .Bulk(b) { SameBytes(b, y.AsBytes().Must()) }
        .Int(n) { Assert(y.AsInt().Must() == n) }
        .Bool(b) { Assert(y.AsBool().Must() == b) }
        .Double(f) { Assert(y.AsF64().Must().Bits() == f.Bits()) }
        .Verbatim(fmt, data) {
            match y {
                .Verbatim(fmt: other, data: text) {
                    SameBytes(&fmt, &other)
                    SameBytes(data, text)
                }
                _ { Assert(false) }
            }
        }
        .Array(..) | .Set(..) | .Push(..) {
            items := x.AsArray().Must()
            other := y.AsArray().Must()
            Assert(items.Len() == other.Len())
            for i, v in items {
                SameFrame(v, other[i])
            }
        }
        .Map(entries) {
            other := y.AsMap().Must()
            Assert(entries.Len() == other.Len())
            for i, e in entries {
                SameFrame(e.key, other[i].key)
                SameFrame(e.value, other[i].value)
            }
        }
        .ServerErr(kind, message) {
            match y {
                .ServerErr(kind: k, message: msg) { Assert(k == kind && msg == message) }
                _ { Assert(false) }
            }
        }
    }
}

CheckSplits(sys: &System, frame: str): int {
    var source := Arena.New(sys.heap).Must()
    defer source.Free()
    wire := source.Fmt("{frame}:73\r\n", (frame)).Must().AsBytes()
    first := DecodeResp(&source, wire, DefaultLimits()).Must()
    Assert(first.consumed == frame.Len())
    second := DecodeResp(&source, wire[first.consumed..], DefaultLimits()).Must()
    Assert(second.value.AsInt().Must() == 73 && first.consumed + second.consumed == wire.Len())
    alloc := sys.heap.Alloc()
    var scratch := Arena.New(sys.heap).Must()
    defer scratch.Free()
    for cut in 0..wire.Len() + 1 {
        scratch.Reset()
        sent := atomic.AtomicInt.New(0)
        box := SplitTransport(data: wire, cut, sent: &sent)
        conn := net.NewConn[SplitTransport](sys.heap, box).Must()
        defer conn.Abandon()
        tr := TransportRef.Plain(conn: &conn)
        var rx := RespReader.New(alloc, DefaultLimits()).Must()
        defer rx.Free(alloc)
        rx.left = frame.Len()
        v := rx.ReadValue(alloc, &scratch, sys.io, tr).Must()
        SameFrame(first.value, v)
        Assert(int(sent.Load()) - (rx.end - rx.pos) == first.consumed && rx.left == 0)
        rx.left = second.consumed
        next := rx.ReadValue(alloc, &scratch, sys.io, tr).Must()
        SameFrame(second.value, next)
        Assert(int(sent.Load()) == wire.Len() && rx.end == rx.pos && rx.left == 0)
    }
    return wire.Len() + 1
}

test "Redis-Fragments nested RESP2 and RESP3 agree at every cut and preserve the next reply" (sys: &System) {
    atoms := [
        "+PONG\r\n", "$-1\r\n", "*-1\r\n", "$0\r\n\r\n", "$5\r\nx\0\r\nz\r\n",
        ":-9223372036854775808\r\n", "#t\r\n", "#f\r\n", ",-inf\r\n", ",0.125\r\n",
        "(1234567890123456789012345\r\n", "=8\r\ntxt:word\r\n", "_\r\n",
        "-WRONGTYPE use a string\r\n", "!9\r\nERR wrong\r\n", "+🍓\r\n",
    ]
    var comparisons := 0
    for i, atom in atoms {
        comparisons += CheckSplits(sys, atom)
        for j in 0..4 {
            other := atoms[(i + j * 5 + 1) % atoms.Len()]
            nested := sys.arena.Fmt("*2\r\n{atom}{other}", (atom, other)).Must()
            comparisons += CheckSplits(sys, nested)
            full := sys.arena.Fmt(
                "|1\r\n+meta\r\n:1\r\n%2\r\n+k\r\n~1\r\n{nested}+p\r\n>2\r\n+tag\r\n{other}",
                (nested, other),
            ).Must()
            comparisons += CheckSplits(sys, full)
        }
    }
    sys.Print("checked {comparisons} splits and following replies\n", (comparisons)).Must()
}

test "Redis-Fragments budget includes skipped pushes, attributes and payload terminators" (sys: &System) {
    wire := b"|1\r\n+k\r\n+v\r\n>2\r\n+note\r\n:0\r\n|1\r\n+i\r\n:2\r\n$4\r\nPONG\r\n:9\r\n"
    need := wire.Len() - 4
    alloc := sys.heap.Alloc()
    for limit in 0..need + 1 {
        sent := atomic.AtomicInt.New(0)
        box := SplitTransport(data: wire, cut: limit, sent: &sent)
        conn := net.NewConn[SplitTransport](sys.heap, box).Must()
        defer conn.Abandon()
        tr := TransportRef.Plain(conn: &conn)
        var rx := RespReader.New(alloc, DefaultLimits()).Must()
        defer rx.Free(alloc)
        rx.left = limit
        reply := ReadNonPushOverRef(alloc, sys.arena, sys.io, tr, mut rx) else e {
            Assert(limit < need)
            match rx.ReplyFailure(e) {
                ReplyLimit {}
                _ { Assert(false) }
            }
            continue
        }
        Assert(limit == need && rx.left == 0 && reply.AsStr().Must() == "PONG")
        rx.left = 4
        Assert(rx.ReadValue(alloc, sys.arena, sys.io, tr).Must().AsInt().Must() == 9)
    }
}

test "Redis-Fragments exhausted allowance stops before fetching another reply" (sys: &System) {
    alloc := sys.heap.Alloc()
    sent := atomic.AtomicInt.New(0)
    box := SplitTransport(data: b"+PONG\r\n", cut: 4, sent: &sent)
    conn := net.NewConn[SplitTransport](sys.heap, box).Must()
    defer conn.Abandon()
    tr := TransportRef.Plain(conn: &conn)
    var rx := RespReader.New(alloc, DefaultLimits()).Must()
    defer rx.Free(alloc)
    rx.left = 0
    _ = ReadNonPushOverRef(alloc, sys.arena, sys.io, tr, mut rx) else e {
        match rx.ReplyFailure(e) {
            ReplyLimit {
                Assert(sent.Load() == 0)
                return
            }
            _ { Assert(false) }
        }
    }
    Assert(false)
}

test "Redis-Fragments attributed push storage ends before the next push" (sys: &System) {
    alloc := sys.heap.Alloc()
    var data := Text.New(sys.arena)
    for _ in 0..64 {
        try data.Push("|1\r\n+note\r\n:2\r\n>1\r\n$1024\r\n")
        for _ in 0..64 {
            try data.Push("0123456789abcdef")
        }
        try data.Push("\r\n")
    }
    try data.Push("+PONG\r\n")
    wire := data.Done().AsBytes()
    sent := atomic.AtomicInt.New(0)
    box := SplitTransport(data: wire, cut: 37, sent: &sent)
    conn := net.NewConn[SplitTransport](sys.heap, box).Must()
    defer conn.Abandon()
    tr := TransportRef.Plain(conn: &conn)
    var rx := RespReader.New(alloc, DefaultLimits()).Must()
    defer rx.Free(alloc)
    rx.left = wire.Len()
    counted := mem.Counting.New(alloc)
    var a := Arena.NewIn(counted.Alloc()).Must()
    v := ReadNonPushOverRef(alloc, &a, sys.io, tr, mut rx).Must()
    Assert(v.AsStr().Must() == "PONG" && rx.left == 0)
    a.Free()
    sys.Print("64 attributed pushes peak={n}\n", (n: counted.Peak())).Must()
    Assert(counted.Peak() < 32768 && counted.Live() == 0)
}

FrameClass(e: Error): int {
    return match e {
        ProtocolError(..) { 1 }
        FrameTooLarge { 2 }
        NestingTooDeep { 3 }
        Closed { 4 }
        _ { 0 }
    }
}

test "Redis-Fragments malformed frames give consistent failures at each split" (sys: &System) {
    limits := Limits(max_bulk_bytes: 8, max_depth: 2, max_line_bytes: 30, max_collection_len: 5)
    alloc := sys.heap.Alloc()
    var comparisons := 0
    for wire in ["$-2\r\n", "$9\r\n", "$2\r\nabX\n", "#x\r\n", "_x\r\n", "!-1\r\n",
        "=3\r\nabc\r\n", "=5\r\nhtmlx\r\n", "*-9\r\n", ":not-int\r\n",
        "*1\r\n*1\r\n*1\r\n:1\r\n", "%6\r\n", "+bad\n", "|-1\r\n", "(12a\r\n"] {
        var want := 0
        _ = DecodeResp(sys.arena, wire.AsBytes(), limits) else e {
            want = FrameClass(e)
        }
        Assert(want >= 1 && want <= 3)
        for cut in 0..wire.Len() + 1 {
            sent := atomic.AtomicInt.New(0)
            box := SplitTransport(data: wire.AsBytes(), cut, sent: &sent)
            conn := net.NewConn[SplitTransport](sys.heap, box).Must()
            defer conn.Abandon()
            var rx := RespReader.New(alloc, limits).Must()
            defer rx.Free(alloc)
            var got := 0
            _ = rx.ReadValue(alloc, sys.arena, sys.io, TransportRef.Plain(conn: &conn)) else e {
                got = FrameClass(e)
            }
            Assert(got == want)
            comparisons += 1
        }
    }
    // An incomplete in-memory value is malformed. A transport ending
    // between fragments has a different observable outcome, Closed.
    full := "*2\r\n:42\r\n$3\r\nabc\r\n"
    for n in 0..full.Len() {
        part := full.AsBytes()[..n]
        var slice_err := 0
        _ = DecodeResp(sys.arena, part, limits) else e {
            slice_err = FrameClass(e)
        }
        sent := atomic.AtomicInt.New(0)
        box := SplitTransport(data: part, cut: n / 2, sent: &sent)
        conn := net.NewConn[SplitTransport](sys.heap, box).Must()
        defer conn.Abandon()
        var rx := RespReader.New(alloc, limits).Must()
        defer rx.Free(alloc)
        var stream_err := 0
        _ = rx.ReadValue(alloc, sys.arena, sys.io, TransportRef.Plain(conn: &conn)) else e {
            stream_err = FrameClass(e)
        }
        Assert(slice_err == 1 && stream_err == 4)
    }
    sys.Print(
        "checked {comparisons} malformed splits and {n} prefixes\n",
        (comparisons, n: full.Len()),
    ).Must()
}
