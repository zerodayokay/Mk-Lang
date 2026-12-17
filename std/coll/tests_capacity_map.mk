// Why: Reserve, WithCapacity, Cap, ShrinkToFit and Clear rehash or empty a
// hash table; each must keep every entry it does not remove, keep the map's
// allocation-failure contract and hash function, and leave the capacity it
// promises.
// What: tests of those calls on Map, Set, HeapMap and TextMap: the capacity
// a count asks for, inserts after a Reserve that ask the allocator nothing
// even through a table of deleted slots, OutOfMemory at either of the
// table's arrays with the map unchanged, the key copies a TextMap frees, the
// order of a NewKeyed map, and the panics of a negative count, a wrong
// allocator and a Clear that would drop a linear value.
// How: run by `mk test --std=std.coll` with the counting heap, so a leak
// fails with exit 102. A table of capacity c holds c - c / 8 entries (Cap)
// in a control array of c + 16 bytes and c slots, which CpTableBytes
// computes from Cap. Helper names start with Cp, because every file of
// std/coll is one module.

import std.mem

// CpTableBytes is the bytes of a table whose Cap is shown, with slots of
// slot bytes: Cap is c - c / 8 for a capacity c that is 0 or a power of two
// from 8.
CpTableBytes(shown: int, slot: int): int {
    if shown == 0 {
        return 0
    }
    c := shown * 8 / 7
    return c + 16 + c * slot
}

// CpSameOrder is whether a and b iterate the same keys in the same order.
CpSameOrder(a: &HeapMap[int, int], b: &HeapMap[int, int]): bool {
    var x := a.Iter()
    var y := b.Iter()
    for {
        p := x.Next()
        q := y.Next()
        if p.IsNone() || q.IsNone() {
            return p.IsNone() && q.IsNone()
        }
        if *p.Must().key != *q.Must().key {
            return false
        }
    }
}

// CpSetTok sets k to a token holding n and closes the token it replaces; on
// OutOfMemory it closes the new token.
CpSetTok(m: mut HeapMap[int, CpTok], a: &Alloc, k: int, n: int): OutOfMemory!void {
    t := CpOpen(n)
    onerr CpDrop(t)
    if old := try m.Replace(a, k, t) {
        CpDrop(old)
    }
}

// CpTextKeys mixes keys kept in the slot (up to 15 bytes) with copied ones.
const CpTextKeys = [
    "",
    "a",
    "short",
    "fifteen bytes!!",
    "sixteen bytes!!!",
    "a key long enough to be copied 1",
    "a key long enough to be copied 2",
    "k7",
    "a key long enough to be copied 3",
    "k9",
    "another key that the map copies",
    "k11",
]

test "Map.WithCapacity and Reserve hold that many new keys at one capacity, through a table of deleted slots" (sys: &System) {
    var m := try Map[int, int].WithCapacity(sys.arena, 100)
    Assert(m.Len() == 0 && m.Cap() == 112)
    for i in 0..100 {
        try m.Set(i, i * 2)
    }
    Assert(m.Cap() == 112)
    for i in 0..50 {
        k := i * 2
        _ = m.Remove(&k)
    }
    // 50 entries and 62 free places: Reserve(40) needs no larger table.
    try m.Reserve(40)
    Assert(m.Cap() == 112)
    for i in 200..240 {
        try m.Set(i, i)
    }
    Assert(m.Cap() == 112 && m.Len() == 90)
    try m.Reserve(1000)
    Assert(m.Cap() == 1792)
    for i in 1000..2000 {
        try m.Set(i, -i)
    }
    Assert(m.Cap() == 1792 && m.Len() == 1090)
    for i in 1000..2000 {
        k := i
        _ = m.Remove(&k)
    }
    m.ShrinkToFit()
    Assert(m.Cap() == 112 && m.Len() == 90)
    for i in 0..100 {
        k := i
        if i % 2 == 1 {
            Assert(*m.Get(&k).Must() == i * 2)
        } else {
            Assert(m.Get(&k).IsNone())
        }
    }
    for i in 200..240 {
        k := i
        Assert(*m.Get(&k).Must() == i)
    }
    var n := 0
    for e in m.Iter() {
        Assert(*e.key >= 0 && *e.key < 240)
        n += 1
    }
    Assert(n == 90)
    m.Clear()
    one := 1
    Assert(m.Len() == 0 && m.Cap() == 112 && !m.Has(&one) && m.Iter().Next().IsNone())
    // A cleared table takes its whole capacity again.
    for i in 0..112 {
        try m.Set(i, i)
    }
    Assert(m.Cap() == 112 && m.Len() == 112)
    m.Clear()
    m.ShrinkToFit()
    Assert(m.Cap() == 0 && m.Len() == 0)
    try m.Set(3, 4)
    three := 3
    Assert(m.Cap() == 7 && *m.Get(&three).Must() == 4)
    var e := try Map[int, int].WithCapacity(sys.arena, 0)
    Assert(e.Cap() == 0)
    var s := try Map[int, int].WithCapacity(sys.arena, 7)
    Assert(s.Cap() == 7)
    var t := try Map[int, int].WithCapacity(sys.arena, 8)
    Assert(t.Cap() == 14)
}

// CpArenaMapRequests is the number of requests an arena on a makes for its
// first chunk and a Map[u8, u8] of capacity 256: its control bytes are
// 16-byte aligned, which takes an aligned chunk of its own.
CpArenaMapRequests(a: &Alloc): OutOfMemory!int {
    var probe := mem.Failing.New(a, -1)
    var ar := try Arena.NewIn(probe.Alloc())
    defer ar.Free()
    _ = try Map[u8, u8].WithCapacity(&ar, 200)
    return probe.Requests()
}

test "Map.Reserve, WithCapacity and ShrinkToFit out of memory leave the map as it was" (sys: &System) {
    // The arena's chunks for the first table come first; every later
    // request fails.
    var f := mem.Failing.NewFrom(sys.heap.Alloc(), try CpArenaMapRequests(sys.heap.Alloc()))
    var ar := try Arena.NewIn(f.Alloc())
    defer ar.Free()
    var m := try Map[u8, u8].WithCapacity(&ar, 200)
    Assert(m.Cap() == 224)
    for i in 0..10 {
        try m.Set(Trunc[u8](i), Trunc[u8](i + 1))
    }
    var failed := false
    m.Reserve(1 << 20) else {
        failed = true
    }
    Assert(failed && m.Cap() == 224 && m.Len() == 10)
    failed = false
    m.Reserve(0x7FFFFFFFFFFFFFFF) else {
        failed = true
    }
    Assert(failed && m.Cap() == 224)
    failed = false
    big := Map[int, int].WithCapacity(&ar, 1 << 20) else {
        failed = true
        Map[int, int].New(&ar)
    }
    Assert(failed && big.Cap() == 0)
    // Fill the chunk: the fitted table's slots then have no room, and the
    // map keeps its own.
    for {
        _ = ar.Slice[u8](64) else break
    }
    for {
        _ = ar.Slice[u8](1) else break
    }
    m.ShrinkToFit()
    Assert(m.Cap() == 224 && m.Len() == 10)
    for i in 0..10 {
        k := Trunc[u8](i)
        Assert(*m.Get(&k).Must() == Trunc[u8](i + 1))
    }
}

test "Map.Reserve of a negative count panics [exit 101: Map.Reserve: negative count]" (sys: &System) {
    var m := Map[int, int].New(sys.arena)
    try m.Reserve(-1)
}

test "Set.WithCapacity, Reserve, ShrinkToFit and Clear keep its members" (sys: &System) {
    var s := try Set[int].WithCapacity(sys.arena, 20)
    Assert(s.Cap() == 28)
    for i in 0..28 {
        Assert(try s.Add(i))
    }
    Assert(s.Cap() == 28)
    try s.Reserve(84)
    Assert(s.Cap() == 112)
    for i in 0..20 {
        k := i
        Assert(s.Remove(&k))
    }
    s.ShrinkToFit()
    Assert(s.Cap() == 14)
    for i in 0..28 {
        k := i
        Assert(s.Has(&k) == (i >= 20))
    }
    s.Clear()
    eight := 8
    Assert(s.Cap() == 14 && !s.Has(&eight))
    s.ShrinkToFit()
    Assert(s.Cap() == 0)
    Assert(try s.Add(8))
    Assert(s.Has(&eight))
}

test "HeapMap.WithCapacity, Reserve and ShrinkToFit ask nothing for the inserts they promise, and the live bytes follow the capacity" (sys: &System) {
    var c := mem.Counting.New(sys.heap.Alloc())
    var f := mem.Failing.New(c.Alloc(), -1)
    a := f.Alloc()
    var m := try HeapMap[int, int].WithCapacity(a, 100)
    onerr m.Free(a)
    Assert(m.Cap() == 112 && c.Bytes() == CpTableBytes(112, 16) && c.Live() == 2)
    r0 := f.Requests()
    for i in 0..100 {
        try m.Set(a, i, i)
    }
    for i in 0..50 {
        k := i * 2
        _ = m.Remove(&k)
    }
    try m.Reserve(a, 40)
    for i in 200..240 {
        try m.Set(a, i, i)
    }
    Assert(f.Requests() == r0 && m.Cap() == 112 && m.Len() == 90)
    try m.Reserve(a, 1000)
    Assert(m.Cap() == 1792 && c.Bytes() == CpTableBytes(1792, 16) && c.Live() == 2)
    r1 := f.Requests()
    for i in 1000..2000 {
        try m.Set(a, i, -i)
    }
    Assert(f.Requests() == r1 && m.Cap() == 1792)
    for i in 1000..2000 {
        k := i
        _ = m.Remove(&k)
    }
    m.ShrinkToFit(a)
    Assert(m.Cap() == 112 && m.Len() == 90 && c.Bytes() == CpTableBytes(112, 16) && c.Live() == 2)
    for i in 0..100 {
        k := i
        if i % 2 == 1 {
            Assert(*m.Get(&k).Must() == i)
        } else {
            Assert(m.Get(&k).IsNone())
        }
    }
    for i in 200..240 {
        k := i
        Assert(*m.Get(&k).Must() == i)
    }
    // At its fitted capacity with deleted slots, ShrinkToFit rehashes in
    // place and asks nothing.
    for i in 0..30 {
        k := 200 + i
        _ = m.Remove(&k)
    }
    r2 := f.Requests()
    m.ShrinkToFit(a)
    Assert(f.Requests() == r2 && m.Cap() == 112 && m.Len() == 60)
    for i in 230..240 {
        k := i
        Assert(*m.Get(&k).Must() == i)
    }
    for i in 0..50 {
        k := 2 * i + 1
        Assert(*m.Get(&k).Must() == k)
    }
    m.Clear()
    one := 1
    Assert(m.Len() == 0 && m.Get(&one).IsNone() && c.Live() == 2)
    shown := m.Cap()
    for i in 0..shown {
        try m.Set(a, i, i)
    }
    Assert(m.Cap() == shown)
    m.Clear()
    m.ShrinkToFit(a)
    Assert(m.Cap() == 0 && c.Bytes() == 0 && c.Live() == 0)
    try m.Set(a, 1, 2)
    Assert(*m.Get(&one).Must() == 2 && m.Cap() == 7)
    m.Free(a)
    Assert(c.Live() == 0)
}

test "HeapMap.WithCapacity, Reserve and ShrinkToFit out of memory leave the map as it was, at either array" (sys: &System) {
    var c := mem.Counting.New(sys.heap.Alloc())
    // WithCapacity asks for the control bytes (request 0), then the slots.
    for at in 0..2 {
        var f := mem.Failing.New(c.Alloc(), at)
        var failed := false
        m := HeapMap[int, int].WithCapacity(f.Alloc(), 100) else {
            failed = true
            HeapMap[int, int].New(f.Alloc())
        }
        Assert(failed && f.Failed() == 1 && m.Cap() == 0 && c.Live() == 0)
        m.FreeEmpty(f.Alloc())
    }
    // Reserve's new table asks for requests 2 and 3.
    for at in 2..4 {
        var f := mem.Failing.New(c.Alloc(), at)
        a := f.Alloc()
        var m := try HeapMap[int, int].WithCapacity(a, 100)
        onerr m.Free(a)
        for i in 0..100 {
            try m.Set(a, i, i + 1)
        }
        bytes := c.Bytes()
        var failed := false
        m.Reserve(a, 500) else {
            failed = true
        }
        Assert(failed && f.Failed() == 1 && m.Cap() == 112 && m.Len() == 100 && c.Bytes() == bytes && c.Live() == 2)
        for i in 0..100 {
            k := i
            Assert(*m.Get(&k).Must() == i + 1)
        }
        try m.Reserve(a, 500)
        Assert(m.Cap() == 896)
        failed = false
        m.Reserve(a, 0x7FFFFFFFFFFFFFFF) else {
            failed = true
        }
        Assert(failed && m.Cap() == 896)
        m.Free(a)
    }
    // ShrinkToFit's fitted table asks for requests 2 and 3.
    for at in 2..4 {
        var f := mem.Failing.New(c.Alloc(), at)
        a := f.Alloc()
        var m := try HeapMap[int, int].WithCapacity(a, 1000)
        onerr m.Free(a)
        for i in 0..10 {
            try m.Set(a, i, -i)
        }
        bytes := c.Bytes()
        m.ShrinkToFit(a)
        Assert(f.Failed() == 1 && m.Cap() == 1792 && c.Bytes() == bytes && c.Live() == 2)
        m.ShrinkToFit(a)
        Assert(m.Cap() == 14 && c.Bytes() == CpTableBytes(14, 16))
        for i in 0..10 {
            k := i
            Assert(*m.Get(&k).Must() == -i)
        }
        m.Free(a)
    }
    Assert(c.Live() == 0)
}

test "HeapMap.Clear, ShrinkToFit and Reserve keep a NewKeyed map's key" (sys: &System) {
    a := sys.heap.Alloc()
    key := HashKey.Of(0x1234, 0x5678)
    var m := HeapMap[int, int].NewKeyed(a, key)
    onerr m.Free(a)
    for i in 0..300 {
        try m.Set(a, i, i)
    }
    m.Clear()
    var r := HeapMap[int, int].NewKeyed(a, key)
    onerr r.Free(a)
    try r.Reserve(a, m.Cap())
    var u := try HeapMap[int, int].WithCapacity(a, m.Cap())
    onerr u.Free(a)
    Assert(r.Cap() == m.Cap() && u.Cap() == m.Cap())
    for i in 0..100 {
        k := i * 7919 % 1009
        try m.Set(a, k, i)
        try r.Set(a, k, i)
        try u.Set(a, k, i)
    }
    Assert(CpSameOrder(&m, &r) && !CpSameOrder(&m, &u))
    m.ShrinkToFit(a)
    r.ShrinkToFit(a)
    u.ShrinkToFit(a)
    Assert(m.Cap() == 112 && CpSameOrder(&m, &r) && !CpSameOrder(&m, &u))
    // Emptied to nothing, the map still hashes under its key.
    m.Clear()
    m.ShrinkToFit(a)
    Assert(m.Cap() == 0)
    var s := HeapMap[int, int].NewKeyed(a, key)
    onerr s.Free(a)
    var v := HeapMap[int, int].New(a)
    onerr v.Free(a)
    for i in 0..100 {
        k := i * 7919 % 1009
        try m.Set(a, k, i)
        try s.Set(a, k, i)
        try v.Set(a, k, i)
    }
    Assert(CpSameOrder(&m, &s) && !CpSameOrder(&m, &v))
    m.Free(a)
    r.Free(a)
    u.Free(a)
    s.Free(a)
    v.Free(a)
}

test "HeapMap.Reserve and ShrinkToFit that allocate nothing do not look at the allocator" (sys: &System) {
    a := sys.heap.Alloc()
    w := sys.arena.Alloc()
    var m := try HeapMap[int, int].WithCapacity(a, 100)
    onerr m.Free(a)
    for i in 0..100 {
        try m.Set(a, i, i)
    }
    for i in 0..40 {
        k := i
        _ = m.Remove(&k)
    }
    // 60 entries in a table that holds 112: both rehash in place at most.
    try m.Reserve(w, 50)
    m.ShrinkToFit(w)
    Assert(m.Cap() == 112 && m.Len() == 60)
    m.Free(a)
}

test "HeapMap.Clear of a map of linear values panics [exit 101: HeapMap.Clear of linear entries]" (sys: &System) {
    a := sys.heap.Alloc()
    var m := HeapMap[int, CpTok].New(a)
    onerr m.FreeEach(a, fn(k: int, t: CpTok) { _ = CpClose(t) })
    // Empty, it has nothing to drop.
    m.Clear()
    try CpSetTok(mut m, a, 1, 1)
    m.Clear()
    m.FreeEach(a, fn(k: int, t: CpTok) { _ = CpClose(t) })
}

test "HeapMap.Reserve that grows with another allocator panics [exit 101: wrong allocator: HeapMap.Reserve]" (sys: &System) {
    a := sys.heap.Alloc()
    var m := HeapMap[int, int].New(a)
    m.Reserve(sys.arena.Alloc(), 1) else {
    }
    m.Free(a)
}

test "HeapMap.ShrinkToFit with another allocator panics [exit 101: wrong allocator: HeapMap.ShrinkToFit]" (sys: &System) {
    a := sys.heap.Alloc()
    var m := HeapMap[int, int].New(a)
    m.Set(a, 1, 1) else {
    }
    one := 1
    _ = m.Remove(&one)
    m.ShrinkToFit(sys.arena.Alloc())
    m.Free(a)
}

test "HeapMap.WithCapacity of a negative count panics [exit 101: HeapMap.WithCapacity: negative count]" (sys: &System) {
    a := sys.heap.Alloc()
    m := HeapMap[int, int].WithCapacity(a, -1) else {
        HeapMap[int, int].New(a)
    }
    m.Free(a)
}

test "TextMap.Reserve, ShrinkToFit and Clear keep or free the key copies, and the live bytes follow the capacity" (sys: &System) {
    var c := mem.Counting.New(sys.heap.Alloc())
    var f := mem.Failing.New(c.Alloc(), -1)
    a := f.Alloc()
    n := CpTextKeys.Len()
    var copied := 0
    var copies := 0
    for k in CpTextKeys {
        if k.Len() > 15 {
            copied += k.Len()
            copies += 1
        }
    }
    {
        var m := try TextMap[int].WithCapacity(a, 100)
        defer m.Free(a)
        Assert(m.Cap() == 112 && c.Bytes() == CpTableBytes(112, 24))
        r0 := f.Requests()
        for i in 0..n {
            try m.Set(a, CpTextKeys[i], i)
        }
        // Only the copies ask the allocator.
        Assert(f.Requests() == r0 + copies && m.Cap() == 112 && c.Bytes() == CpTableBytes(
            112,
            24,
        ) + copied)
        m.ShrinkToFit(a)
        Assert(m.Cap() == 14 && c.Bytes() == CpTableBytes(
            14,
            24,
        ) + copied && c.Live() == 2 + copies)
        for i in 0..n {
            Assert(*m.Get(CpTextKeys[i]).Must() == i)
        }
        var seen := 0
        for e in m.Iter() {
            Assert(CpTextKeys[*e.value] == e.key)
            seen += 1
        }
        Assert(seen == n)
        try m.Reserve(a, 50)
        Assert(m.Cap() == 112 && c.Bytes() == CpTableBytes(112, 24) + copied)
        for i in 0..n {
            Assert(*m.Get(CpTextKeys[i]).Must() == i)
        }
        m.Clear(a)
        Assert(m.Len() == 0 && m.Cap() == 112 && c.Bytes() == CpTableBytes(
            112,
            24,
        ) && c.Live() == 2)
        Assert(m.Get("short").IsNone() && m.Get("a key long enough to be copied 1").IsNone())
        for i in 0..n {
            try m.Set(a, CpTextKeys[i], -i)
        }
        Assert(*m.Get("another key that the map copies").Must() == -10)
        m.Clear(a)
        m.ShrinkToFit(a)
        Assert(m.Cap() == 0 && c.Bytes() == 0 && c.Live() == 0)
        try m.Set(a, "sixteen bytes!!!", 16)
        Assert(*m.Get("sixteen bytes!!!").Must() == 16)
    }
    Assert(c.Live() == 0)
}

test "TextMap.WithCapacity, Reserve and ShrinkToFit out of memory leave the map as it was" (sys: &System) {
    var c := mem.Counting.New(sys.heap.Alloc())
    for at in 0..2 {
        var f := mem.Failing.New(c.Alloc(), at)
        var failed := false
        m := TextMap[int].WithCapacity(f.Alloc(), 10) else {
            failed = true
            TextMap[int].New(f.Alloc())
        }
        Assert(failed && m.Cap() == 0 && c.Live() == 0)
        m.FreeEmpty(f.Alloc())
    }
    // WithCapacity asks requests 0 and 1, the four copies 2 to 5, and the
    // new table 6 and 7.
    for at in 6..8 {
        var f := mem.Failing.New(c.Alloc(), at)
        a := f.Alloc()
        var m := try TextMap[int].WithCapacity(a, 6)
        onerr m.Free(a)
        for i in 0..6 {
            try m.Set(a, CpTextKeys[i + 3], i)
        }
        bytes := c.Bytes()
        var failed := false
        m.Reserve(a, 100) else {
            failed = true
        }
        Assert(failed && m.Cap() == 7 && c.Bytes() == bytes)
        m.ShrinkToFit(a)
        Assert(m.Cap() == 7 && c.Bytes() == bytes)
        try m.Reserve(a, 100)
        m.ShrinkToFit(a)
        Assert(m.Cap() == 7)
        for i in 0..6 {
            Assert(*m.Get(CpTextKeys[i + 3]).Must() == i)
        }
        m.Free(a)
    }
    Assert(c.Live() == 0)
}

test "TextMap.Clear, ShrinkToFit and Reserve keep a NewKeyed map's key" (sys: &System) {
    a := sys.heap.Alloc()
    key := HashKey.Of(7, 11)
    var m := TextMap[int].NewKeyed(a, key)
    onerr m.Free(a)
    var s := TextMap[int].NewKeyed(a, key)
    onerr s.Free(a)
    for i in 0..CpTextKeys.Len() {
        try m.Set(a, CpTextKeys[i], i)
    }
    m.Clear(a)
    m.ShrinkToFit(a)
    for i in 0..CpTextKeys.Len() {
        try m.Set(a, CpTextKeys[i], i)
        try s.Set(a, CpTextKeys[i], i)
    }
    var x := m.Iter()
    for e in s.Iter() {
        Assert(x.Next().Must().key == e.key)
    }
    m.Free(a)
    s.Free(a)
}

test "TextMap.Clear of an empty map does not look at the allocator" (sys: &System) {
    a := sys.heap.Alloc()
    var m := TextMap[int].New(a)
    m.Clear(sys.arena.Alloc())
    m.Free(a)
}

test "TextMap.Clear with another allocator panics [exit 101: wrong allocator: TextMap.Clear]" (sys: &System) {
    a := sys.heap.Alloc()
    var m := TextMap[int].New(a)
    m.Set(a, "a key long enough to be copied", 1) else {
    }
    m.Clear(sys.arena.Alloc())
    m.Free(a)
}

test "TextMap.Clear of a map of linear values panics [exit 101: TextMap.Clear of linear values]" (sys: &System) {
    a := sys.heap.Alloc()
    var m := TextMap[CpTok].New(a)
    onerr m.FreeEach(a, fn(t: CpTok) { _ = CpClose(t) })
    m.Clear(a)
    tok := CpOpen(1)
    onerr CpDrop(tok)
    if old := try m.Replace(a, "k", tok) {
        CpDrop(old)
    }
    m.Clear(a)
    m.FreeEach(a, fn(t: CpTok) { CpDrop(t) })
}
