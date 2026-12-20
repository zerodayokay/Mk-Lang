// Why: users copy examples out of help and expect them to run.
// What: round trips for every documented operation and example.
// How: read the same typed entries the renderers receive, parse each
// sample and check the register state against independent expectations.

import std.sync

test "wordlab manual accepts exactly its listed instructions" {
    Assert(OpCount == 11 && Registers == 8)
    Assert(Command(-1).IsNone() && Command(OpCount).IsNone())
    Assert(Lookup("").IsNone() && Lookup("CAS").IsNone())
    for i in 0..OpCount {
        row := Command(i).Must()
        Assert(Lookup(row.name).Must() == row.op)
        Assert(row.number == i64(i))
    }
}

test "wordlab manual samples replay at byte width" (sys: &System) {
    expected := [u64(20), 7, 0]
    for i, sample in Examples {
        q := sync.SpinQueue[Step].New(sys.heap).Must()
        Parse(&q, 8, sample).Must()
        bank := Replay(sys, "local", 8, &q).Must()
        Assert(q.IsEmpty())
        q.Close()
        Assert(bank.Cells()[0] == expected[i])
    }
}
