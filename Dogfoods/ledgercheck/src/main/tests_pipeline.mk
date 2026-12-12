// Why: a change to a writer can silently break a downstream reader even
// when the cases for those commands pass in isolation.
// What: round trips through both sample encodings, all account cells and
// the allocation, input and output boundaries.
// How: independently generate the same transfers one byte at a time.
// Compare their parsed journals to the sample exports.

import std.mem
import std.text

test "sampled JSON and zlib transfers agree with one-byte reads" (sys: &System) {
    budget := mem.Limit.New(sys.heap.Alloc(), MemoryBudget)
    var arena := try Arena.NewIn(budget.Alloc())
    defer arena.Free()
    expected := try Stress(sys.io, &arena, 64, 1)
    for packed in [false, true] {
        var scratch := try arena.Sub()
        defer scratch.Free()
        var data := Text.New(&scratch)
        var w := data.Writer()
        try Sample(mut w, &scratch, 64, packed)
        try w.Flush()
        var reader := Reader.Of(data.Str().AsBytes())
        actual := try Reconcile(&scratch, mut reader)
        Assert(actual.count == expected.count && actual.active == expected.active)
        Assert(try actual.Digest(&scratch) == try expected.Digest(&scratch))
        for i in 0..actual.cells.Len() {
            a := actual.cells[i]
            b := expected.cells[i]
            Assert(a.sent == b.sent && a.received == b.received)
            Assert(a.postings == b.postings && a.last_reference == b.last_reference)
        }
    }
}

test "an overlong field fails before its malformed tail" (sys: &System) {
    var t := Text.New(sys.arena)
    try t.Push("sequence,account,currency,cents,details\n1,AC123,USD,-5,")
    for _ in 0..FieldBudget + 1 {
        try t.Push("a")
    }
    try t.Push("\"\n")
    var reader := Reader.Of(t.Str().AsBytes())
    match Reconcile(sys.arena, mut reader) {
        err(Rejected(line, reason)) { Assert(line == 2 && reason == "record limit") }
        _ { Assert(false) }
    }
}

test "a tiny allocator reports exhaustion without losing a chunk" (sys: &System) {
    budget := mem.Limit.New(sys.heap.Alloc(), 32 * 1024)
    var arena := try Arena.NewIn(budget.Alloc())
    match Stress(sys.io, &arena, 1, 32) {
        err(OutOfMemory) {}
        _ { Assert(false) }
    }
    arena.Free()
    Assert(budget.Bytes() == 0)
}

struct BrokenInput {
    calls: int
}

BrokenRead(s: mut BrokenInput, io: Io, buf: mut []u8): ReadError!int {
    if s.calls == 0 {
        b := "sequence,account,currency,cents,details\n".AsBytes()
        if buf.Len() < b.Len() {
            fail ReadError
        }
        (mut buf[..b.Len()]).CopyFrom(b)
        s.calls += 1
        return b.Len()
    }
    fail ReadError
}

struct BrokenOutput {
    count: int
}

BrokenWrite(sent: mut BrokenOutput, buf: []u8): WriteError!void {
    if sent.count > 0 {
        fail WriteError
    }
    sent.count += buf.Len()
}

const BrokenSource = text.Source[BrokenInput].New(BrokenRead)
const BrokenSink = text.Sink[BrokenOutput].New(BrokenWrite)

test "a failed read is distinct from EOF and exporters propagate write failures" (sys: &System) {
    var state := BrokenInput(calls: 0)
    var empty: [0]u8 = []
    var r := (&BrokenSource).Reader(sys.io, mut state, mut empty)
    match Reconcile(sys.arena, mut r) {
        err(ReadError) {}
        _ { Assert(false) }
    }
    var sent := BrokenOutput(count: 0)
    var w := (&BrokenSink).Writer(mut sent, mut empty)
    match Sample(mut w, sys.arena, 1, false) {
        err(WriteError) {}
        _ { Assert(false) }
    }
    Assert(sent.count > 0)
}
