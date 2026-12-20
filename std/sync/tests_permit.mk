// Why: a weighted reservation must survive a move, a refused allocation
// or a cancellation race without losing or duplicating capacity.
// What: Permit tests for exact weights, refusal, handoff and cancellation.
// How: inspect the idle word after cleanup and reserve the full count again.
// The waiting tests use a Sim so no delay depends on a host clock.

import std.mem
import std.sim
import std.time

PermitIdle(s: &Semaphore, n: int) {
    Assert(s.w.Load() == n * SemOne)
    all := s.TryAcquirePermit(n).Must()
    Assert(!s.TryAcquire(1))
    all.Release()
    Assert(s.w.Load() == n * SemOne)
}

PermitRefused(s: &Semaphore, n: int) {
    if p := s.TryAcquirePermit(n) {
        p.Release()
        Assert(false)
    }
}

test "Permit returns its exact weight, including zero and the maximum" (sys: &System) {
    Assert(SizeOf[Permit]() == SizeOf[&Semaphore]() + SizeOf[int]())
    s := Semaphore.New(SemMax)
    PermitRefused(&s, SemMax + 1)
    all := try s.AcquirePermit(sys.io, SemMax)
    PermitRefused(&s, 1)
    zero := s.TryAcquirePermit(0).Must()
    zero.Release()
    PermitIdle(&s, 0)
    all.Release()
    PermitIdle(&s, SemMax)
    a := s.TryAcquirePermit(2).Must()
    b := s.AcquirePermit(sys.io, SemMax - 3).Must()
    PermitRefused(&s, 2)
    a.Release()
    PermitIdle(&s, 3)
    b.Release()
    PermitIdle(&s, SemMax)
}

// A failed Push leaves the caller responsible for the second permit.
// On success FreeEach releases it. Both paths also return the first one.
PermitQueue(a: &Alloc, s: &Semaphore): OutOfMemory!void {
    first := s.TryAcquirePermit(1).Must()
    defer first.Release()
    var queue := HeapList[Permit].New(a)
    defer queue.FreeEach(a, fn(p: Permit) { p.Release() })
    second := s.TryAcquirePermit(2).Must()
    queue.Push(a, second) else e {
        second.Release()
        Assert(queue.Len() == 0 && s.w.Load() == 2 * SemOne)
        fail e
    }
    Assert(queue.Len() == 1 && s.w.Load() == 0)
}

test "Permit survives refused queue storage, retry and persistent refusal" (sys: &System) {
    s := Semaphore.New(3)
    c := mem.Counting.New(sys.heap.Alloc())
    f := mem.Failing.New(c.Alloc(), 0)
    var refused := false
    PermitQueue(f.Alloc(), &s) else { refused = true }
    Assert(refused && f.Failed() == 1 && c.Live() == 0)
    PermitIdle(&s, 3)
    try PermitQueue(f.Alloc(), &s)
    Assert(f.Requests() == 2 && c.Live() == 0 && c.Bytes() == 0)
    PermitIdle(&s, 3)
    exhausted := mem.Failing.NewFrom(c.Alloc(), 0)
    for _ in 0..2 {
        refused = false
        PermitQueue(exhausted.Alloc(), &s) else { refused = true }
        Assert(refused && c.Live() == 0 && c.Bytes() == 0)
        PermitIdle(&s, 3)
    }
    Assert(exhausted.Failed() == 2)
}

test "Permit checks cancellation before taking even zero" (sys: &System) {
    s := Semaphore.New(3)
    scope sc := sys.io.Scope() {
        sc.Cancel()
        for n in 0..4 {
            p := s.AcquirePermit(sys.io, n) else continue
            p.Release()
            Assert(false)
        }
        p := s.AcquirePermit(sys.io.NoCancel(), 3).Must()
        p.Release()
        PermitIdle(&s, 3)
    }
}

// Report the grant even if cancellation immediately follows it.
PermitWait(io: Io, s: &Semaphore, n: int, order: &Chan[int]) {
    p := s.AcquirePermit(io, n) else {
        order.Send(io.NoCancel(), -n).Must()
        return
    }
    defer p.Release()
    order.Send(io.NoCancel(), n).Must()
    io.Sleep(time.Millis(5)) else return
}

test "Permit Sim cancellation before and after a weighted handoff" (sys: &System) {
    for cancel_first in [true, false] {
        sm := try sim.Sim.New(sys.arena, 17)
        defer sm.Free()
        io := sm.Io()
        s := Semaphore.New(3)
        order := try Chan[int].New(sys.heap.Alloc(), 2)
        defer order.Free(sys.heap.Alloc())
        one := try s.AcquirePermit(io, 1)
        two := s.TryAcquirePermit(2).Must()
        scope outer := io.Scope() {
            scope inner := io.Scope() {
                inner.go PermitWait(io, &s, 3, &order)
                io.Sleep(time.Millis(2)).Must()
                outer.go PermitWait(io, &s, 1, &order)
                io.Sleep(time.Millis(2)).Must()
                // The older waiter loses its retry after the 1 ms
                // threshold. Its partial grant cannot be taken by a barger.
                one.Release()
                io.Sleep(time.Millis(1)).Must()
                Assert((s.w.Load() & SemS) != 0)
                PermitRefused(&s, 1)
                Assert(!order.Ready())
                if cancel_first {
                    inner.Cancel()
                    io.NoCancel().Sleep(time.Millis(1)).Must()
                    // The small request now holds the returned one.
                    Assert(s.w.Load() == 0)
                }
                two.Release()
                if !cancel_first {
                    // The grant completed, but the waiter has yet to run.
                    inner.Cancel()
                }
            }
        }
        a := try order.Recv(io)
        b := try order.Recv(io)
        if cancel_first {
            Assert(a == -3 && b == 1 || a == 1 && b == -3)
        } else {
            Assert(a == 3 && b == 1)
        }
        PermitIdle(&s, 3)
    }
}

PermitReturn(io: Io, p: Permit) {
    defer p.Release()
    io.Yield() else return
}

PermitCancel(io: Io, s: &Semaphore, order: &Chan[int]) {
    scope sc := io.Scope() {
        sc.go PermitWait(io, s, 3, order)
        io.Yield().Must()
        io.Yield().Must()
        sc.Cancel()
    }
}

test "Permit Sim race two delayed workers against cancellation" (sys: &System) {
    sm := try sim.Sim.New(sys.arena, 73)
    defer sm.Free()
    io := sm.Io()
    s := Semaphore.New(3)
    order := try Chan[int].New(sys.heap.Alloc(), 1)
    defer order.Free(sys.heap.Alloc())
    scope sc := io.Scope() {
        sc.go PermitReturn(io, try s.AcquirePermit(io, 1))
        sc.go PermitReturn(io, try s.AcquirePermit(io, 2))
        sc.go PermitCancel(io, &s, &order)
    }
    outcome := try order.Recv(io)
    Assert(outcome == 3 || outcome == -3)
    PermitIdle(&s, 3)
}
