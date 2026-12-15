// Why: SpinQueue must preserve FIFO order across growth/wraparound, drain
// linear elements cleanly on CloseEach, and stay thread-safe across foreign
// OS threads.
//
// What: unit tests for std.sync.SpinQueue[T].
//
// How: single-threaded FIFO/wraparound/drain tests plus a concurrent foreign
// thread producer pushing items while the main thread pops them.

import std.runtime

SpinQueueDropInt(x: int) {
    _ = x
}

test "SpinQueue FIFO, wraparound, and CloseEach" (sys: &System) {
    var q := try SpinQueue[int].New(sys.heap)
    onerr q.CloseEach(SpinQueueDropInt)
    Assert(q.IsEmpty())
    Assert(q.Pop().IsNone())
    for i in 0..64 {
        try q.Push(i)
    }
    Assert(q.Len() == 64)
    for i in 0..32 {
        v := q.Pop() else { -1 }
        Assert(v == i)
    }
    for i in 64..128 {
        try q.Push(i)
    }
    Assert(q.Len() == 96)
    for i in 32..100 {
        v := q.Pop() else { -1 }
        Assert(v == i)
    }
    var drained := 0
    q.CloseEach(fn(x: int) {
        drained += x
    })
    // Sum 100..127 = 28 * 227 / 2 = 3178
    Assert(drained == 3178)
}

SpinQueueProducer(q: &SpinQueue[int]) {
    for i in 1..201 {
        q.Push(i) else {
            return
        }
    }
}

SpinQueueConsumer(q: &SpinQueue[int], target: int) {
    var sum := 0
    var count := 0
    for count < target {
        if v := q.Pop() {
            sum += v
            count += 1
        }
    }
    Assert(sum == target * (target + 1) / 2)
}

test "SpinQueue across foreign OS thread" (sys: &System) {
    var q := try SpinQueue[int].New(sys.heap)
    ok := runtime.WithForeignThread(&q, 200, SpinQueueProducer, SpinQueueConsumer)
    Assert(ok)
    Assert(q.IsEmpty())
    q.Close()
}
