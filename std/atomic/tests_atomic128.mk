// Why: a 16-byte word that tasks share (a pointer and its version count, a
// pair of indexes) must be read and written whole, never half from one
// write and half from another.
//
// What: tests of atomic.Atomic128: every operation and order on one task,
// the compare of both halves, its size and alignment in a field, an
// array, a Box on an arena and on the heap and an arena List, and tasks that store, swap and compare-exchange pairs while
// others check that no value they read is torn.
//
// How: run by `mk test --std=std.atomic -run "Atomic128 "`
// (std/std-atomic128_test.go: dev and release, 1 and 8 carriers, jitter
// seeds, the native back end). Every pair a task writes has hi ==
// A128Mix(lo), and lo changes in both of its 32-bit halves from write to
// write, so a value read half from one write and half from another breaks
// the relation. A `var` global Atomic128 is
// tests/programs/tasks/atomic128.mk's; that only New runs at compile time
// is TestAtomic128CompileTime's.

import std.raw

// A128Mix is the hi half every consistent pair of these tests holds for
// its lo half: an odd multiplier and an offset, so distinct lo values give
// distinct hi values.
A128Mix(lo: u64): u64 {
    return lo *% 0x9E3779B97F4A7C15 +% 0x632BE59BD9B4E019
}

// A128Is reports whether p holds lo and hi.
A128Is(p: (lo: u64, hi: u64), lo: u64, hi: u64): bool {
    return p.lo == lo && p.hi == hi
}

test "Atomic128 load and store keep both halves at every order" {
    x := Atomic128.New(1, 2)
    Assert(A128Is(x.Load(Relaxed), 1, 2))
    Assert(A128Is(x.Load(Acquire), 1, 2))
    Assert(A128Is(x.Load(SeqCst), 1, 2))
    Assert(A128Is(x.Load(Unordered), 1, 2))
    x.Store(3, 4, Relaxed)
    Assert(A128Is(x.Load(SeqCst), 3, 4))
    x.Store(18446744073709551615, 0, Release)
    Assert(A128Is(x.Load(Acquire), 18446744073709551615, 0))
    x.Store(0, 18446744073709551615, SeqCst)
    Assert(A128Is(x.Load(Relaxed), 0, 18446744073709551615))
    x.Store(5, 6, Unordered)
    Assert(A128Is(x.Load(Unordered), 5, 6))
    // A word of zeros reads as zeros and stays so.
    x.Store(0, 0, SeqCst)
    Assert(A128Is(x.Load(SeqCst), 0, 0))
    Assert(A128Is(x.Load(Relaxed), 0, 0))
    z := Atomic128.New(0, 0)
    Assert(A128Is(z.Load(Acquire), 0, 0))
}

test "Atomic128 swap returns the old pair at every order" {
    x := Atomic128.New(10, 11)
    Assert(A128Is(x.Swap(20, 21, Relaxed), 10, 11))
    Assert(A128Is(x.Swap(30, 31, Acquire), 20, 21))
    Assert(A128Is(x.Swap(40, 41, Release), 30, 31))
    Assert(A128Is(x.Swap(50, 51, AcqRel), 40, 41))
    Assert(A128Is(x.Swap(0, 0, SeqCst), 50, 51))
    Assert(A128Is(x.Swap(18446744073709551615, 18446744073709551615, SeqCst), 0, 0))
    Assert(A128Is(x.Load(SeqCst), 18446744073709551615, 18446744073709551615))
}

test "Atomic128 compare-exchange compares both halves" {
    x := Atomic128.New(7, 8)
    // lo matches, hi does not: nothing is written.
    var r := x.CompareExchange(7, 9, 100, 101, SeqCst, SeqCst)
    Assert(!r.ok && r.lo == 7 && r.hi == 8)
    Assert(A128Is(x.Load(SeqCst), 7, 8))
    // hi matches, lo does not.
    r = x.CompareExchange(6, 8, 100, 101, SeqCst, SeqCst)
    Assert(!r.ok && r.lo == 7 && r.hi == 8)
    Assert(A128Is(x.Load(SeqCst), 7, 8))
    // Neither matches.
    r = x.CompareExchange(0, 0, 100, 101, AcqRel, Acquire)
    Assert(!r.ok && r.lo == 7 && r.hi == 8)
    // Both match.
    r = x.CompareExchange(7, 8, 100, 101, AcqRel, Acquire)
    Assert(r.ok && r.lo == 7 && r.hi == 8)
    Assert(A128Is(x.Load(SeqCst), 100, 101))
    // Writing the pair the word holds succeeds and changes nothing.
    r = x.CompareExchange(100, 101, 100, 101, Relaxed, Relaxed)
    Assert(r.ok && r.lo == 100 && r.hi == 101)
    Assert(A128Is(x.Load(SeqCst), 100, 101))
    // Zero as the old pair, held and not held.
    r = x.CompareExchange(0, 0, 1, 1, SeqCst, Relaxed)
    Assert(!r.ok && r.lo == 100 && r.hi == 101)
    x.Store(0, 0, Release)
    r = x.CompareExchange(0, 0, 1, 1, SeqCst, Relaxed)
    Assert(r.ok && r.lo == 0 && r.hi == 0)
    Assert(A128Is(x.Load(Acquire), 1, 1))
}

// A128Cas runs one failing and one succeeding compare-exchange with the
// orders s and f, from the pair (n, n + 1) to (n + 2, n + 3).
A128Cas(x: &Atomic128, n: u64, const s: Order, const f: Order): bool
    requires s.CanModify()
    requires f.CanLoad() && f.CanModify() {
    x.Store(n, n + 1, SeqCst)
    bad := x.CompareExchange(n, n, n + 2, n + 3, s, f)
    good := x.CompareExchange(n, n + 1, n + 2, n + 3, s, f)
    return !bad.ok && bad.lo == n && bad.hi == n + 1 && good.ok && good.lo == n && good.hi == n + 1 &&
        A128Is(x.Load(SeqCst), n + 2, n + 3)
}

test "Atomic128 compare-exchange takes every pair of orders" {
    x := Atomic128.New(0, 0)
    Assert(A128Cas(
        &x,
        1,
        Relaxed,
        Relaxed,
    ) && A128Cas(&x, 2, Relaxed, Acquire) && A128Cas(&x, 3, Relaxed, SeqCst))
    Assert(A128Cas(
        &x,
        4,
        Acquire,
        Relaxed,
    ) && A128Cas(&x, 5, Acquire, Acquire) && A128Cas(&x, 6, Acquire, SeqCst))
    Assert(A128Cas(
        &x,
        7,
        Release,
        Relaxed,
    ) && A128Cas(&x, 8, Release, Acquire) && A128Cas(&x, 9, Release, SeqCst))
    Assert(A128Cas(
        &x,
        10,
        AcqRel,
        Relaxed,
    ) && A128Cas(&x, 11, AcqRel, Acquire) && A128Cas(&x, 12, AcqRel, SeqCst))
    Assert(A128Cas(
        &x,
        13,
        SeqCst,
        Relaxed,
    ) && A128Cas(&x, 14, SeqCst, Acquire) && A128Cas(&x, 15, SeqCst, SeqCst))
}

// A128Holder puts a byte before the word, which must still start on a
// 16-byte boundary.
struct A128Holder {
    tag: u8
    a: Atomic128
}

// A128Aligned reports whether a sits on a 16-byte boundary.
A128Aligned(a: &Atomic128): bool {
    return raw.Addr(raw.Of(a)) % 16 == 0
}

test "Atomic128 is 16 bytes on a 16-byte boundary" {
    Assert(SizeOf[Atomic128]() == 16)
    Assert(AlignOf[Atomic128]() == 16)
    Assert(SizeOf[A128Holder]() == 32)
    Assert(AlignOf[A128Holder]() == 16)
    h := A128Holder(tag: 1, a: Atomic128.New(3, 4))
    Assert(h.tag == 1 && A128Aligned(&h.a))
    Assert(A128Is(h.a.Swap(5, 6, SeqCst), 3, 4))
    xs := [Atomic128.New(1, 1), Atomic128.New(2, 2), Atomic128.New(3, 3)]
    for i in 0..3 {
        Assert(A128Aligned(&xs[i]))
        n: u64 = Cast[u64](i) + 1
        Assert(A128Is(xs[i].Load(Acquire), n, n))
    }
}

test "Atomic128 in a Box on an arena and on the heap, and in an arena list, stays aligned" (sys: &System) {
    var ar := try Arena.New(sys.heap)
    defer ar.Free()
    // An odd-sized allocation first, so the next one is not on a 16-byte
    // boundary by luck.
    _ = try ar.Slice[u8](7)
    b := try Box[Atomic128].New(ar.Alloc(), Atomic128.New(1, 2))
    Assert(A128Aligned(b.Ref()))
    Assert(A128Is(b.Ref().Swap(3, 4, SeqCst), 1, 2))
    Assert(A128Is(b.Take(ar.Alloc()).Load(SeqCst), 3, 4))
    // The general heap.
    hb := try Box[Atomic128].New(sys.heap.Alloc(), Atomic128.New(5, 6))
    Assert(A128Aligned(hb.Ref()))
    Assert(A128Is(hb.Ref().Swap(7, 8, AcqRel), 5, 6))
    Assert(A128Is(hb.Take(sys.heap.Alloc()).Load(Relaxed), 7, 8))
    var xs := List[Atomic128].New(&ar)
    for i in 0..5 {
        _ = try ar.Slice[u8](3)
        n: u64 = Cast[u64](i)
        try xs.Push(Atomic128.New(n, n + 1))
    }
    Assert(xs.Len() == 5)
    for i in 0..5 {
        n: u64 = Cast[u64](i)
        Assert(A128Aligned(&xs[i]))
        r := xs[i].CompareExchange(n, n + 1, n + 7, n + 8, AcqRel, Acquire)
        Assert(r.ok && r.lo == n && r.hi == n + 1)
        Assert(A128Is(xs[i].Load(Acquire), n + 7, n + 8))
    }
}
// A128Writer stores, swaps and compare-exchanges consistent pairs whose lo
// halves start at k << 32. A pair a swap or a compare-exchange returns was
// read whole, so it must be consistent too. It starts once the 4 readers
// have, so every write races a read.
A128Writer(
    io: Io,
    x: &Atomic128,
    bad: &Atomic[i64],
    ready: &Atomic[i64],
    done: &Atomic[i64],
    k: u64,
    rounds: u64,
) {
    for ready.Load(Acquire) != 4 {
        io.Yield() else {}
    }
    for i in 0..rounds {
        lo := (k << 32) | (i *% 0x10001)
        if i % 3 == 0 {
            x.Store(lo, A128Mix(lo), Release)
        } else if i % 3 == 1 {
            old := x.Swap(lo, A128Mix(lo), AcqRel)
            if old.hi != A128Mix(old.lo) {
                _ = bad.FetchAdd(1, Relaxed)
            }
        } else {
            cur := x.Load(Relaxed)
            r := x.CompareExchange(cur.lo, cur.hi, lo, A128Mix(lo), SeqCst, Acquire)
            if r.hi != A128Mix(r.lo) || (r.ok && (r.lo != cur.lo || r.hi != cur.hi)) {
                _ = bad.FetchAdd(1, Relaxed)
            }
        }
        if i % 4093 == 0 {
            io.Yield() else {}
        }
    }
    _ = done.FetchAdd(1, Release)
}

// A128Reader loads the word until every writer is done, counting the
// values whose halves do not belong together, after counting itself into
// ready. A compare-exchange that cannot succeed is a read too.
A128Reader(
    io: Io,
    x: &Atomic128,
    bad: &Atomic[i64],
    reads: &Atomic[i64],
    ready: &Atomic[i64],
    done: &Atomic[i64],
    writers: i64,
) {
    _ = ready.FetchAdd(1, Release)
    var n: i64 = 0
    for done.Load(Acquire) != writers {
        var p := x.Load(Relaxed)
        if n % 4 == 1 {
            p = x.Load(Acquire)
        } else if n % 4 == 2 {
            p = x.Load(SeqCst)
        } else if n % 4 == 3 {
            r := x.CompareExchange(1, 1, 2, 2, Relaxed, Relaxed)
            p = (lo: r.lo, hi: r.hi)
        }
        if p.hi != A128Mix(p.lo) {
            _ = bad.FetchAdd(1, Relaxed)
        }
        n += 1
        if n % 4093 == 0 {
            io.Yield() else {}
        }
    }
    _ = reads.FetchAdd(n, Relaxed)
}

test "Atomic128 no task reads a torn pair while 4 tasks write" (sys: &System) {
    x := Atomic128.New(0, A128Mix(0))
    bad := Atomic[i64].New(0)
    reads := Atomic[i64].New(0)
    ready := Atomic[i64].New(0)
    done := Atomic[i64].New(0)
    scope s := sys.io.Scope() {
        for k in 0..4 {
            s.go A128Writer(sys.io, &x, &bad, &ready, &done, Cast[u64](k) + 1, 200000)
        }
        for _ in 0..4 {
            s.go A128Reader(sys.io, &x, &bad, &reads, &ready, &done, 4)
        }
    }
    Assert(bad.Load(Relaxed) == 0)
    Assert(reads.Load(Relaxed) > 0)
    p := x.Load(SeqCst)
    Assert(p.hi == A128Mix(p.lo))
}

// A128Inc adds 1 to a 128-bit count rounds times, each a compare-exchange
// loop that carries from lo into hi.
A128Inc(io: Io, x: &Atomic128, rounds: int) {
    for i in 0..rounds {
        var cur := x.Load(Relaxed)
        for {
            lo := cur.lo +% 1
            hi := if lo == 0 { cur.hi + 1 } else { cur.hi }
            r := x.CompareExchange(cur.lo, cur.hi, lo, hi, AcqRel, Relaxed)
            if r.ok {
                break
            }
            cur = (lo: r.lo, hi: r.hi)
        }
        if i % 97 == 0 {
            io.Yield() else {}
        }
    }
}

test "Atomic128 8 tasks count across the carry from lo into hi" (sys: &System) {
    // 3000 below the carry: the 24000 increments cross it once.
    x := Atomic128.New(18446744073709548616, 41)
    scope s := sys.io.Scope() {
        for _ in 0..8 {
            s.go A128Inc(sys.io, &x, 3000)
        }
    }
    Assert(A128Is(x.Load(SeqCst), 21000, 42))
}

// A128Swapper swaps its own consistent pair into one slot rounds times,
// keeping what it gets back, and adds the lo half it ends with to sum.
A128Swapper(io: Io, slot: &Atomic128, bad: &Atomic[i64], sum: &Atomic[u64], k: u64) {
    var hold := (lo: k, hi: A128Mix(k))
    for i in 0..3000 {
        hold = slot.Swap(hold.lo, hold.hi, AcqRel)
        if hold.hi != A128Mix(hold.lo) {
            _ = bad.FetchAdd(1, Relaxed)
        }
        if i % 31 == 0 {
            io.Yield() else {}
        }
    }
    _ = sum.FetchAdd(hold.lo, Relaxed)
}

test "Atomic128 pairs swapped by 8 tasks are conserved" (sys: &System) {
    first: u64 = 0x5555_0000_0000_0009
    slot := Atomic128.New(first, A128Mix(first))
    bad := Atomic[i64].New(0)
    sum := Atomic[u64].New(0)
    var want: u64 = first
    scope s := sys.io.Scope() {
        for k in 0..8 {
            token: u64 = (Cast[u64](k) + 1) << 40 | Cast[u64](k)
            want = want +% token
            s.go A128Swapper(sys.io, &slot, &bad, &sum, token)
        }
    }
    last := slot.Load(Acquire)
    Assert(bad.Load(Relaxed) == 0)
    Assert(last.hi == A128Mix(last.lo))
    Assert(sum.Load(Relaxed) +% last.lo == want)
}
