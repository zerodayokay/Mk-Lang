// Why: the sum of a sequence is easy to verify even when the terms are
// partitioned differently across workers.
// What: sum FIRST + i * STEP, modulo 2^64. The high half of the published
// result counts terms, so losing a zero is visible too.
// How: split odd and even positions. Merge each partial result atomically
// and check the aggregate with the triangular-number identity.

import std.atomic
import std.runtime

struct Work {
    first: u64
    step: u64
    count: u64
}

struct Total {
    sum: u64
    terms: u64
}

Half(w: Work, parity: u64): Total {
    var i := parity
    var sum: u64 = 0
    var terms: u64 = 0
    for i < w.count {
        sum +%= w.first +% (w.step *% i)
        terms += 1
        i += 2
    }
    return Total(sum, terms)
}

Publish(dst: &atomic.Atomic128, value: Total) {
    var prev := dst.Load(atomic.Acquire)
    for {
        change := dst.CompareExchange(
            prev.lo, prev.hi,
            prev.lo +% value.sum, prev.hi + value.terms,
            atomic.AcqRel, atomic.Acquire,
        )
        if runtime.Likely(change.ok) {
            return
        }
        atomic.Pause()
        prev = (lo: change.lo, hi: change.hi)
    }
}

// Thread callbacks take only Io. This single-command process owns one
// mailbox and resets it before launch. The worker never holds a pointer
// to a caller's stack or arena.
var Params: atomic.Atomic128 = atomic.Atomic128.New(0, 0)
var Count: atomic.Atomic[u32] = atomic.Atomic[u32].New(0)
var Done: atomic.Atomic[u32] = atomic.Atomic[u32].New(0)
var Overall: atomic.Atomic128 = atomic.Atomic128.New(0, 0)

ReadInput(): Work {
    n := Count.Load(atomic.Acquire)
    pair := Params.Load(atomic.Relaxed)
    return Work(first: pair.lo, step: pair.hi, count: u64(n))
}

Odd(io: Io) {
    _ = io
    Publish(&Overall, Half(ReadInput(), 1))
    Done.Store(1, atomic.Release)
    Done.Wake(true)
}

JoinWorker(j: runtime.Joined, io: Io) {
    j.Join(io.NoCancel()) else { Panic("uncancellable worker join") }
}

Launch(io: Io, required: bool): runtime.ThreadUnavailable!runtime.Joined {
    if required {
        return runtime.Thread(io, Odd)
    }
    return try runtime.TryThread(io, Odd)
}

ThreadSum(io: Io, w: Work, required: bool): Total {
    Overall.Store(0, 0, atomic.Release)
    Done.Store(0, atomic.Release)
    worker := Launch(io, required) else {
        // TryThread guarantees that no callback ran and no join is due.
        // Reuse the same algorithm on the current task.
        Odd(io)
        Publish(&Overall, Half(w, 0))
        return Take(&Overall)
    }
    defer JoinWorker(worker, io)
    Publish(&Overall, Half(w, 0))
    for Done.Load(atomic.Acquire) == 0 {
        Done.Wait(io.NoCancel(), 0) else { Panic("uncancellable worker wait") }
    }
    return Take(&Overall)
}

Take(slot: &atomic.Atomic128): Total {
    value := slot.Swap(0, 0, atomic.AcqRel)
    return Total(sum: value.lo, terms: value.hi)
}

struct Pair {
    w: Work
    total: atomic.Atomic128
    thread: atomic.Atomic[u64]
}

Outside(pair: &Pair) {
    pair.thread.Store(runtime.ThreadId(), atomic.Release)
    Publish(&pair.total, Half(pair.w, 1))
}

Inside(pair: &Pair, parity: u64) {
    Publish(&pair.total, Half(pair.w, parity))
}

ForeignSum(w: Work): Problem!Total {
    pair := Pair(w, total: atomic.Atomic128.New(0, 0), thread: atomic.Atomic[u64].New(0))
    // The two bodies may complete in either order. Join is implicit.
    if !runtime.WithForeignThread(&pair, u64(0), Outside, Inside) {
        fail Unavailable
    }
    if pair.thread.Load(atomic.Acquire) == 0 {
        fail Disagree
    }
    return Take(&pair.total)
}

PoolSum(io: Io, w: Work): Problem!Total {
    // Blocking returns a value of the same type that it receives. Pass a
    // small record by value so a pool job cannot outlive a borrowed buffer.
    job := Part(w, result: Zero[Total]())
    even := try runtime.Blocking(io, job, PoolEven)
    odd := try runtime.BlockingStop(io, fn(stop: &runtime.Stop): Total {
        if stop.Stopped() {
            return Zero[Total]()
        }
        return Half(ReadInput(), 1)
    })
    if odd.terms != w.count / 2 {
        fail Canceled
    }
    return Total(sum: even.result.sum +% odd.sum, terms: even.result.terms + odd.terms)
}

struct Part {
    w: Work
    result: Total
}

PoolEven(job: Part): Part {
    return Part(w: job.w, result: Half(job.w, 0))
}

Relay(io: Io, q: &Chan[Total], signal: &runtime.Waker, w: Work) {
    _ = io
    left := q.TrySend(Half(w, 1)) else { Panic("closed result channel") }
    Assert(left.IsNone())
    signal.Wake()
}

ChannelSum(sys: &System, w: Work): Problem!Total {
    a := sys.heap.Alloc()
    q := try Chan[Total].New(a, 1)
    defer q.FreeEach(a, fn(rest: Total) { _ = rest })
    signal := runtime.Waker.New()
    io := runtime.Dedicated(sys.io)
    var result := Zero[Total]()
    scope run := io.Scope() {
        run.go Relay(io, &q, &signal, w)
        even := Half(w, 0)
        try signal.Wait(sys.io)
        odd := q.Recv(sys.io) else fail Canceled
        result = Total(sum: even.sum +% odd.sum, terms: even.terms + odd.terms)
    }
    q.Close()
    return result
}

Sum(sys: &System): Problem!void {
    args := sys.args
    if args.Len() != 6 {
        fail Invalid
    }
    w := Work(first: try Number(args[3]), step: try Number(args[4]), count: try Number(args[5]))
    if runtime.Unlikely(w.count > 65536) {
        runtime.Cold()
        fail Invalid
    }
    Params.Store(w.first, w.step, atomic.Relaxed)
    Count.Store(Cast[u32](w.count), atomic.Release)
    var result := Zero[Total]()
    match args[2] {
        "try" { result = ThreadSum(sys.io, w, false) }
        "thread" { result = ThreadSum(sys.io, w, true) }
        "foreign" { result = try ForeignSum(w) }
        "pool" { result = try PoolSum(sys.io, w) }
        "inline" { result = try Inline(w) }
        "channel" { result = try ChannelSum(sys, w) }
        _ { fail Invalid }
    }
    triangle := if w.count == 0 { u64(0) } else { w.count * (w.count - 1) / 2 }
    want := (w.first *% w.count) +% (w.step *% triangle)
    if want != result.sum || result.terms != w.count {
        fail Disagree
    }
    try sys.Print("terms {n} sum {value}\n", (n: result.terms, value: result.sum))
}
