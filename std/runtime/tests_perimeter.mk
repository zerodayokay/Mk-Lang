// Why: std.runtime's MonotonicNanos, ThreadId, WordRootScope, and
// WithForeignThread must work safely without unsafe blocks.
//
// What: unit tests for MonotonicNanos, ThreadId, WordRootScope/WordRoot, and
// WithForeignThread.
//
// How: exercises monotonic clock progression, distinct foreign OS thread IDs,
// and safe WordRootScope.Visit mutation across slab growth.

import std.atomic

test "runtime MonotonicNanos and ThreadId" {
    t0 := MonotonicNanos()
    tid := ThreadId()
    Assert(tid != 0)
    t1 := MonotonicNanos()
    Assert(t1 >= t0)
}

test "runtime WordRootScope safe Visit across slabs" {
    var rs := WordRootScope.NewWithSlab(2)
    defer rs.Free()
    var r0 := rs.Push(10)
    defer r0.Pop()
    var r1 := rs.Push(20)
    defer r1.Pop()
    var r2 := rs.Push(30)
    defer r2.Pop()
    Assert(rs.Len() == 3)
    Assert(rs.Slabs() >= 2)
    rs.Visit(fn(slot: mut u64) {
        *slot = *slot + 100
    })
    Assert(r0.Get() == 110)
    Assert(r1.Get() == 120)
    Assert(r2.Get() == 130)
    r1.Set(999)
    Assert(r1.Get() == 999)
}

struct ForeignTidProbe {
    foreign_tid: atomic.Atomic[u64]
    main_tid: atomic.Atomic[u64]
}

ForeignTidWorker(p: &ForeignTidProbe) {
    p.foreign_tid.Store(ThreadId(), atomic.Release)
}

ForeignTidMain(p: &ForeignTidProbe, unused: int) {
    _ = unused
    p.main_tid.Store(ThreadId(), atomic.Release)
}

test "runtime WithForeignThread runs on distinct OS thread" {
    probe := ForeignTidProbe(
        foreign_tid: atomic.Atomic[u64].New(0),
        main_tid: atomic.Atomic[u64].New(0),
    )
    ok := WithForeignThread(&probe, 0, ForeignTidWorker, ForeignTidMain)
    Assert(ok)
    ft := probe.foreign_tid.Load(atomic.Acquire)
    mt := probe.main_tid.Load(atomic.Acquire)
    Assert(ft != 0 && mt != 0 && ft != mt)
}
