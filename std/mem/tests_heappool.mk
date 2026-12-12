// Why: Pool.IterMut, typed Handle[T], and HeapPool[T] must preserve handle
// safety, avoid leaking outgrown slot buffers, and support linear values cleanly
// across Take, Replace, FreeWith, GetPair, Sweep, SweepWith, FreeEmpty and FreeEach.
// What: unit tests for Pool.IterMut, phantom-typed Handle[T], and HeapPool[T].
// How: uses Counting allocators to verify zero leaks and immediate buffer freeing,
// Failing allocators for OOM safety, and linear structs for resource accounting.

linear struct HpToken {
    id: int
    closed: &Cell[int]
}

HpClose(t: HpToken) {
    HpToken(id, closed) := t
    _ = id
    closed.Store(closed.Load() + 1)
}

HpAddMust(hp: mut HeapPool[HpToken], a: &Alloc, id: int, closed: &Cell[int]): OutOfMemory!Handle[HpToken] {
    t := HpToken(id: id, closed: closed)
    onerr HpClose(t)
    return try hp.Add(a, t)
}

test "Pool.IterMut yields handles and disjoint mut values" (sys: &System) {
    var p := Pool[int].New(sys.arena)
    Assert(p.IterMut().Next().IsNone())

    var hs := List[Handle[int]].New(sys.arena)
    for i in 0..10 {
        try hs.Push(try p.Add(i * 10))
    }
    Assert(p.Free(hs[2]))
    Assert(p.Free(hs[5]))
    Assert(p.Free(hs[9]))

    var count := 0
    for (handle: h, value: v) in p.IterMut() {
        *v += int(h.idx) + 1
        count += 1
    }
    Assert(count == p.Len() && count == 7)
    Assert(*p.Get(hs[0]).Must() == 1)
    Assert(*p.Get(hs[3]).Must() == 34)
    Assert(p.Get(hs[5]).IsNone())

    // Disjoint mut values handed out across consecutive Next() calls can coexist.
    var it := p.IterMut()
    first := it.Next().Must()
    second := it.Next().Must()
    fh := first.handle
    *first.value += *second.value
    Assert(*p.Get(fh).Must() == 1 + 12)
}

test "HeapPool frees outgrown backing arrays immediately under Counting" (sys: &System) {
    var c := Counting.New(sys.heap.Alloc())
    a := c.Alloc()
    {
        var hp := HeapPool[i64].New(a)
        defer hp.Free(a)

        var hs := List[Handle[i64]].New(sys.arena)
        for i in 0..65 {
            try hs.Push(try hp.Add(a, i64(i)))
        }
        // Initial cap 8 -> 16 -> 32 -> 64 -> 128: live count must stay 1 buffer.
        bytes_now := c.Bytes()
        Assert(c.Live() == 1 && bytes_now > 0)

        // Pop half and grow with another batch: LIFO freelist reuses without growing past 128.
        for i in 0..40 {
            Assert(hp.Remove(hs[i]))
            Assert(hp.Get(hs[i]).IsNone())
        }
        for i in 0..40 {
            _ = try hp.Add(a, i64(1000 + i))
        }
        Assert(c.Live() == 1 && c.Bytes() == bytes_now)
        Assert(hp.Len() == 65)

        // One more growth from 128 -> 256 frees the 128-slot buffer immediately.
        for i in 65..130 {
            _ = try hp.Add(a, i64(i))
        }
        Assert(c.Live() == 1 && c.Bytes() == bytes_now * 2)
    }
    Assert(c.Live() == 0 && c.Bytes() == 0)
}

test "HeapPool supports linear T via Take, Replace, FreeWith, SweepWith, FreeEach, FreeEmpty" (sys: &System) {
    closed := Cell[int].New(0)
    a := sys.heap.Alloc()
    var hp := HeapPool[HpToken].New(a)
    onerr hp.FreeEach(a, fn(t: HpToken) { HpClose(t) })

    h1 := try HpAddMust(mut hp, a, 1, &closed)
    h2 := try HpAddMust(mut hp, a, 2, &closed)
    h3 := try HpAddMust(mut hp, a, 3, &closed)
    Assert(hp.Len() == 3)

    // Mutate in place via GetMut and GetPair and IterMut.
    hp.GetMut(h1).Must().id = 10
    if pr := hp.GetPair(h1, h2) {
        pr.a.id += 100
        pr.b.id += 200
    }
    Assert(hp.GetPair(h1, h1).IsNone())
    for (handle: h, value: tok) in hp.IterMut() {
        _ = h
        tok.id += 1
    }
    Assert(hp.Get(h1).Must().id == 111)
    Assert(hp.Get(h2).Must().id == 203)
    Assert(hp.Get(h3).Must().id == 4)

    // Take removes and returns linear value cleanly.
    t2 := hp.Take(h2).Must()
    if stale := hp.Take(h2) {
        HpClose(stale)
        Assert(false)
    }
    Assert(t2.id == 203)
    HpClose(t2)
    Assert(closed.Load() == 1)

    // Replace on live handle returns old; on stale handle returns the input unchanged.
    (ok: ok1, value: old1) := hp.Replace(h1, HpToken(id: 99, closed: &closed))
    Assert(ok1 && old1.id == 111)
    HpClose(old1)
    (ok: ok_stale, value: ret_stale) := hp.Replace(h2, HpToken(id: 777, closed: &closed))
    Assert(!ok_stale && ret_stale.id == 777)
    HpClose(ret_stale)
    Assert(closed.Load() == 3)

    // FreeWith consumes a single slot via callback.
    Assert(hp.FreeWith(h3, fn(t: HpToken) { HpClose(t) }))
    Assert(!hp.FreeWith(h3, fn(t: HpToken) { HpClose(t) }))
    Assert(closed.Load() == 4)
    Assert(hp.Len() == 1)

    // SweepWith keeps matching handles and passes dropped ones to release.
    h4 := try HpAddMust(mut hp, a, 50, &closed)
    removed := hp.SweepWith(
        fn(h: Handle[HpToken], t: &HpToken): bool {
            _ = h
            return t.id > 60
        },
        fn(t: HpToken) { HpClose(t) },
    )
    Assert(removed == 1 && hp.Len() == 1 && hp.Get(h4).IsNone())
    Assert(closed.Load() == 5)

    // Foreign pool handle is refused.
    {
        var other := HeapPool[HpToken].New(a)
        defer other.FreeEmpty(a)
        Assert(other.Get(h1).IsNone())
    }

    // FreeEach drains remaining live slots.
    hp.FreeEach(a, fn(t: HpToken) { HpClose(t) })
    Assert(closed.Load() == 6)
}

test "HeapPool.GetManyMut3 lends live handles in order and rejects repeats" (sys: &System) {
    a := sys.heap.Alloc()
    var p := HeapPool[int].New(a)
    onerr p.Free(a)
    var hs := List[Handle[int]].New(sys.arena)
    for i in 0..5 {
        try hs.Push(try p.Add(a, i))
    }
    for i in 0..5 {
        for j in 0..5 {
            for k in 0..5 {
                if i == j || j == k || i == k {
                    Assert(p.GetManyMut3(hs[i], hs[j], hs[k]).IsNone())
                    continue
                }
                // These are three distinct live handles.
                r := p.GetManyMut3(hs[i], hs[j], hs[k]).Must()
                *r.a += 10
                *r.b += 20
                *r.c += 30
                for n in 0..5 {
                    delta := if n == i { 10 } else if n == j { 20 } else if n == k { 30 } else { 0 }
                    value := p.GetMut(hs[n]).Must()
                    Assert(*value == n + delta)
                    *value = n
                }
            }
        }
    }
    p.Free(a)
}

test "HeapPool.GetManyMut3 refuses stale, vacant, foreign and out-of-range handles" (sys: &System) {
    a := sys.heap.Alloc()
    var p := HeapPool[int].New(a)
    onerr p.Free(a)
    h1 := try p.Add(a, 1)
    h2 := try p.Add(a, 2)
    stale := try p.Add(a, 3)
    {
        var other := HeapPool[int].New(a)
        defer other.Free(a)
        _ = try other.Add(a, 4)
        _ = try other.Add(a, 5)
        foreign := try other.Add(a, 6)
        Assert(p.Remove(stale))
        vacant := Handle[int](idx: stale.idx, ver: stale.ver +% 1)
        past_end := Handle[int](idx: 3, ver: h1.ver)
        far := Handle[int](idx: 0xFFFFFFFF, ver: h1.ver)
        Assert(HeapPoolMatch(&p, vacant))
        for bad in [stale, vacant, foreign, past_end, far] {
            Assert(p.GetManyMut3(bad, h1, h2).IsNone())
            Assert(p.GetManyMut3(h1, bad, h2).IsNone())
            Assert(p.GetManyMut3(h1, h2, bad).IsNone())
        }
        reused := try p.Add(a, 7)
        Assert(reused.Eq(&vacant))
        Assert(p.GetManyMut3(stale, h1, h2).IsNone())
        Assert(p.GetManyMut3(h1, stale, h2).IsNone())
        Assert(p.GetManyMut3(h1, h2, stale).IsNone())
        Assert(p.GetManyMut3(h1, h2, reused).IsSome())
    }
    p.Free(a)
}

test "HeapPool.GetManyMut3 writes fields of three linear values without consuming them" (sys: &System) {
    closed := Cell[int].New(0)
    a := sys.heap.Alloc()
    var p := HeapPool[HpToken].New(a)
    onerr p.FreeEach(a, fn(t: HpToken) { HpClose(t) })
    h1 := try HpAddMust(mut p, a, 1, &closed)
    h2 := try HpAddMust(mut p, a, 2, &closed)
    h3 := try HpAddMust(mut p, a, 3, &closed)
    // The three token handles are distinct and live.
    r := p.GetManyMut3(h2, h3, h1).Must()
    r.a.id += 10
    r.b.id += 20
    r.c.id += 30
    Assert(p.Get(h1).Must().id == 31)
    Assert(p.Get(h2).Must().id == 12)
    Assert(p.Get(h3).Must().id == 23)
    p.FreeEach(a, fn(t: HpToken) { HpClose(t) })
    Assert(closed.Load() == 3)
}

test "HeapPool GetManyMut writes linear values without consuming them" (sys: &System) {
    closed := Cell[int].New(0)
    a := sys.heap.Alloc()
    var p := HeapPool[HpToken].New(a)
    onerr p.FreeEach(a, fn(t: HpToken) { HpClose(t) })
    empty: [0]Handle[HpToken] = []
    Assert(p.GetManyMut(empty).IsSome())
    h0 := try HpAddMust(mut p, a, 1, &closed)
    h1 := try HpAddMust(mut p, a, 2, &closed)
    h2 := try HpAddMust(mut p, a, 3, &closed)
    h3 := try HpAddMust(mut p, a, 4, &closed)
    // These four handles name distinct live tokens.
    refs := p.GetManyMut([h3, h1, h0, h2]).Must()
    for i in 0..4 {
        (*refs[i]).id += (i + 1) * 10
    }
    Assert(p.Get(h0).Must().id == 31 && p.Get(h1).Must().id == 22)
    Assert(p.Get(h2).Must().id == 43 && p.Get(h3).Must().id == 14)
    // h3 is still live after those writes.
    one := p.GetManyMut[1]([h3]).Must()
    (*one[0]).id = 99
    Assert(p.Get(h3).Must().id == 99 && closed.Load() == 0)
    p.FreeEach(a, fn(t: HpToken) { HpClose(t) })
    Assert(closed.Load() == 4)
}

test "HeapPool GetManyMut rejects duplicate, stale, vacant, foreign and out-of-range handles" (sys: &System) {
    a := sys.heap.Alloc()
    var p := HeapPool[int].New(a)
    onerr p.Free(a)
    h0 := try p.Add(a, 1)
    h1 := try p.Add(a, 2)
    h2 := try p.Add(a, 3)
    stale := try p.Add(a, 4)
    var other := HeapPool[int].New(a)
    defer other.Free(a)
    foreign := try other.Add(a, 5)
    Assert(p.Remove(stale))
    vacant := Handle[int](idx: stale.idx, ver: stale.ver +% 1)
    past_end := Handle[int](idx: 4, ver: h0.ver)
    far := Handle[int](idx: 0xFFFFFFFF, ver: h0.ver)
    Assert(HeapPoolMatch(&p, vacant))
    Assert(p.GetManyMut([foreign, h1, h2]).IsNone())
    for bad in [stale, vacant, past_end, far] {
        for i in 0..4 {
            var hs := [h0, h1, h2, bad]
            hs.Swap(i, 3)
            Assert(p.GetManyMut(hs).IsNone())
        }
    }
    reused := try p.Add(a, 5)
    Assert(reused.Eq(&vacant))
    live := [h0, h1, h2, reused]
    for i in 0..4 {
        for j in i + 1..4 {
            var hs := live
            hs[j] = hs[i]
            Assert(p.GetManyMut(hs).IsNone())
        }
    }
    Assert(p.GetManyMut([h0, h1, h2, stale]).IsNone())
    Assert(p.GetManyMut([h0, h1, stale, reused]).IsNone())
    Assert(p.GetManyMut(live).IsSome())
    p.Free(a)
}

test "HeapPool deep Free and OOM preserve resources" (sys: &System) {
    var c := Counting.New(sys.heap.Alloc())
    a := c.Alloc()
    var hp := HeapPool[HeapText].New(a)
    onerr hp.Free(a)
    for _ in 0..12 {
        var t := HeapText.New(a)
        onerr t.Free(a)
        try t.Set(a, "hello")
        _ = try hp.Add(a, t)
    }
    Assert(hp.Len() == 12 && c.Live() > 0)
    hp.Free(a)
    Assert(c.Live() == 0)

    // OOM leaves linear value unconsumed and pool intact.
    closed := Cell[int].New(0)
    var f := Failing.NewFrom(a, 1)
    var hp2 := HeapPool[HpToken].New(f.Alloc())
    onerr hp2.FreeEach(f.Alloc(), fn(t: HpToken) { HpClose(t) })
    for _ in 0..8 {
        _ = try HpAddMust(mut hp2, f.Alloc(), 1, &closed)
    }
    tok := HpToken(id: 99, closed: &closed)
    var failed := false
    _ = hp2.Add(f.Alloc(), tok) else {
        failed = true
        HpClose(tok)
        Handle[HpToken](idx: 0, ver: 0)
    }
    Assert(failed && closed.Load() == 1 && hp2.Len() == 8)
    hp2.FreeEach(f.Alloc(), fn(t: HpToken) { HpClose(t) })
    Assert(closed.Load() == 9 && c.Live() == 0)
}

test "HeapPool Sweep drops non-linear values and frees slots" (sys: &System) {
    a := sys.heap.Alloc()
    var hp := HeapPool[int].New(a)
    onerr hp.Free(a)
    var hs := List[Handle[int]].New(sys.arena)
    for i in 0..30 {
        try hs.Push(try hp.Add(a, i))
    }
    dropped := hp.Sweep(fn(h: Handle[int], v: &int): bool {
        _ = h
        return *v % 2 == 0
    })
    Assert(dropped == 15 && hp.Len() == 15)
    for i in 0..30 {
        Assert(hp.Get(hs[i]).IsSome() == (i % 2 == 0))
    }
    var sum := 0
    for (handle: h, value: v) in hp.Iter() {
        _ = h
        sum += *v
    }
    hp.Free(a)
    Assert(sum == 15 * 14)
}
